//
//  SampleBufferAudioOutput.swift
//  AudioStreaming
//

import AVFoundation
import CoreMedia
import OSLog

/// Plays the engine's output through an `AVSampleBufferAudioRenderer` and an
/// `AVSampleBufferRenderSynchronizer`, for AirPlay 2 and CarPlay enhanced buffering.
///
/// - The renderer pulls audio when it wants more (`requestMediaDataWhenReady`).
/// - The synchronizer is the clock of what is heard. Player events are placed on it with boundary
///   observers (`notifyWhenHeard`).
/// - If audio doesn't arrive in time, the clock stops (a stall) instead of playing silence.
///
/// Threading: state lives on `queue`, where the engine also renders. A render can call into
/// `AudioPlayer` synchronously, so control methods never wait on `queue`.
final class SampleBufferAudioOutput: AudioOutput {
    /// Renders `frameCount` frames into `ioData`. Returns the frames rendered and how many are real audio.
    typealias RenderFunction = (_ frameCount: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>)
        -> (rendered: UInt32, content: UInt32)

    /// The decoded audio ready to render. `playingEntryFramesLeft` is `nil` until the playing item is fully decoded.
    typealias RenderableAudio = () -> (availableFrames: UInt32, hasPlayingEntry: Bool, playingEntryFramesLeft: Int?)

    /// Called on the output queue when the clock stalls and when it resumes.
    var onStall: (() -> Void)?
    var onResume: (() -> Void)?
    /// Called on the output queue when the renderer fails and can't be recovered. The output stops playing.
    var onFailure: ((Error?) -> Void)?

    /// Replaced after a media services reset: set on `queue` with `lock` held, read elsewhere with `lock` held
    private var renderer = AVSampleBufferAudioRenderer()
    private var synchronizer = AVSampleBufferRenderSynchronizer()
    /// When the output last recovered from a media services reset
    private var lastRecovery: Date?
    private let queue = DispatchQueue(label: "streaming.output.sample-buffer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private let render: RenderFunction
    private let renderableAudio: RenderableAudio
    /// The engine's render time, as reported by its taps
    private let formatDescription: CMAudioFormatDescription
    private let sampleRate: Int32
    private let bytesPerFrame: UInt32
    private let framesPerBuffer: AVAudioFrameCount = 4096
    private let renderBuffer: AVAudioPCMBuffer
    /// Audio enqueued before the clock starts (after a flush or a stall).
    private let prerollFrames: Int64
    /// Audio needed before resuming after a stall.
    private let framesRequiredAfterStall: UInt32


    // Guarded by `lock`.
    private let lock = NSLock()
    private var generation = 0
    /// The latest flush applied on `queue`. Renders wait until it matches `generation`.
    private var appliedGeneration = 0
    /// Incremented by `truncate(from:)`. Drops a render already in progress.
    private var truncation = 0
    /// The latest truncation applied on `queue`. Renders wait until it matches `truncation`.
    private var appliedTruncation = 0
    private var enqueuedEndFrame: Int64 = 0
    private var renderBaseFrame: Int64?
    private var renderGeneration = 0
    private var renderTruncation = 0
    private var desiredRate: Float = 1
    /// How far ahead to render, from the route. `nil` means no limit.
    private var leadLimitFrames: Int64?
    private var isStarted = false
    private var requestedVolume: Float = 1
    private var requestedMute = false
    private var isShutDown = false
    let route = AudioOutputRoute()
    /// Enqueued renders not heard yet, for `unheardContentSeconds`
    private var contentSpans = [ContentSpan]()
    /// Audio frames enqueued since the last flush
    private var contentTotal: Int64 = 0

    private struct ContentSpan {
        let start: Int64
        let end: Int64
        /// Audio frames enqueued before this render
        let contentBefore: Int64
        let content: Int64
    }
    /// Delivers frame filter buffers, off the output queue
    private let tapQueue = DispatchQueue(label: "streaming.output.sample-buffer.taps", qos: .userInitiated)
    private let format: AVAudioFormat

    // Only accessed on `queue`.
    private var wantsRunning = false
    private var isRequestingData = false
    private var retryTimer: DispatchSourceTimer?
    private var clockStarted = false
    private var isStalled = false
    /// Frame filters: called with the audio as it is heard, from `history`
    private var filterDelivery: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
    /// The next timeline frame to deliver to the filters
    private var nextFilterFrame: Int64 = 0
    private var filterTimer: DispatchSourceTimer?
    private var stallFrame: Int64 = 0
    private var stallObserver: Any?
    private var isEndOfStream = false
    /// Enqueued buffers not heard yet, re-enqueued after an automatic flush. Capped at `maxHistoryFrames`.
    private var history = [CMSampleBuffer]()
    private var historyFrames: Int64 = 0
    /// 60 s, about 21 MB at 44.1 kHz stereo
    /// Also how far ahead it renders at most, so all of it can be enqueued again. Settable for tests.
    var maxHistoryFrames: Int64
    /// A failure while not playing, reported on the next `start()`
    private var pendingFailure: Error??
    /// Makes the next partial flush fail, for tests
    var failsNextPartialFlush = false
    private var pendingEvents = [PendingEvent]()
    private var notificationObservers = [NSObjectProtocol]()
    private var sessionObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    private final class PendingEvent {
        let frame: Int64
        let onOutputQueue: Bool
        /// Belongs to the audio starting at `frame` (an item's start)
        let startsAtFrame: Bool
        let block: () -> Void
        var observer: Any?

        init(frame: Int64, onOutputQueue: Bool, startsAtFrame: Bool, block: @escaping () -> Void) {
            self.frame = frame
            self.onOutputQueue = onOutputQueue
            self.startsAtFrame = startsAtFrame
            self.block = block
        }
    }

    /// - parameter bufferFrameCount: The size of the player's decoded audio buffer
    init?(format: AVAudioFormat,
          framesRequiredAfterStall: UInt32,
          bufferFrameCount: UInt32,
          render: @escaping RenderFunction,
          renderableAudio: @escaping RenderableAudio)
    {
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: format.streamDescription,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description,
              let renderBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerBuffer)
        else {
            Logger.error("sample buffer output: cannot create the format description (\(status))", category: .audioRendering)
            return nil
        }
        self.formatDescription = description
        self.renderBuffer = renderBuffer
        self.sampleRate = Int32(format.sampleRate)
        self.bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        self.prerollFrames = Int64(format.sampleRate * 0.1)
        self.maxHistoryFrames = Int64(format.sampleRate * 60)
        // never more than the buffer can hold, or a stall would never end
        self.framesRequiredAfterStall = max(framesPerBuffer, min(framesRequiredAfterStall, bufferFrameCount - min(bufferFrameCount, framesPerBuffer)))
        self.render = render
        self.renderableAudio = renderableAudio
        self.format = format

        updateLeadLimit()
        route.onChange = { [weak self] in
            guard let self else { return }
            self.updateLeadLimit()
            // the lead limit may have grown
            self.queue.async { self.requestData() }
        }
        queue.setSpecific(key: queueKey, value: ())
        setUpRenderer()
        #if !os(macOS)
        sessionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.recoverAfterTheAppHandledTheReset()
        }
        #endif
    }

    deinit {
        shutdown()
    }

    // MARK: Controls

    /// The renderer's volume. AirPlay speakers ignore it and use the system volume.
    var volume: Float {
        get { lock.withLock { requestedVolume } }
        set {
            lock.withLock { requestedVolume = newValue }
            applyVolume()
        }
    }

    var isMuted: Bool {
        get { lock.withLock { requestedMute } }
        set {
            lock.withLock { requestedMute = newValue }
            applyVolume()
        }
    }

    private func applyVolume() {
        let (volume, isMuted) = lock.withLock { (requestedVolume, requestedMute) }
        let renderer = lock.withLock { self.renderer }
        renderer.volume = volume
        renderer.isMuted = isMuted
    }

    /// The playback rate, applied by the clock. The renderer keeps the pitch.
    var rate: Float {
        get { lock.withLock { desiredRate } }
        set {
            lock.withLock { desiredRate = newValue }
            applyRate()
        }
    }

    /// The rate of the clock while it runs
    private var clockRate: Float {
        lock.withLock { desiredRate }
    }

    private func applyRate() {
        Logger.debug("sample buffer output: rate \(clockRate)", category: .audioRendering)
        queue.async { [weak self] in
            guard let self, self.clockStarted, self.wantsRunning, !self.isStalled else { return }
            self.synchronizer.rate = self.clockRate
        }
    }

    func prepare(onFailure _: @escaping (AudioPlayerError) -> Void) {}

    /// Whether the output is playing
    var isRunning: Bool {
        lock.withLock { isStarted }
    }

    func start() throws {
        lock.withLock { isStarted = true }
        queue.async { [weak self] in
            guard let self, !self.lock.withLock({ self.isShutDown }) else { return }
            self.wantsRunning = true
            if let failure = self.pendingFailure {
                self.pendingFailure = nil
                self.handleRendererFailure(failure)
                return
            }
            if self.clockStarted, !self.isStalled {
                self.synchronizer.rate = self.clockRate
            }
            self.updateFilterTimer()
            self.requestData()
        }
    }

    func pause() {
        lock.withLock { isStarted = false }
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsRunning = false
            self.stopRequestingData()
            if self.clockStarted, !self.isStalled {
                self.synchronizer.rate = 0
            }
            self.updateFilterTimer()
        }
    }

    func stop() {
        flush()
        pause()
    }

    func flush() {
        flush(deliveringPendingEvents: true)
    }

    /// Drops the audio rendered but not heard yet.
    ///
    /// - parameter deliveringPendingEvents: Call the pending `notifyWhenHeard` blocks now, or drop them.
    func flush(deliveringPendingEvents: Bool) {
        let flushGeneration = lock.withLock { () -> Int in
            generation += 1
            enqueuedEndFrame = 0
            contentSpans.removeAll()
            contentTotal = 0
            return generation
        }
        queue.async { [weak self] in
            self?.applyFlush(generation: flushGeneration, deliveringPendingEvents: deliveringPendingEvents)
        }
    }

    /// Drops the audio rendered from `frame` on and keeps what comes before. Rendering continues from `frame`.
    ///
    /// Events after `frame`, or starting at `frame`, are dropped. `completion` runs on the output queue
    /// with `false` if `frame` was already heard (nothing is dropped then).
    func truncate(from frame: Int64, completion: @escaping (_ truncated: Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard frame > self.currentFrame, frame <= self.lock.withLock({ self.enqueuedEndFrame }) else {
                completion(false)
                return
            }
            let renderedAfter = self.lock.withLock { self.enqueuedEndFrame > frame }
            let version = self.lock.withLock { () -> Int in
                self.truncation += 1
                self.enqueuedEndFrame = frame
                self.contentSpans.removeAll { $0.start >= frame }
                self.contentTotal = self.contentSpans.last.map { $0.contentBefore + $0.content } ?? self.contentTotal
                return self.truncation
            }
            self.stopRequestingData()
            guard renderedAfter else {
                self.applyTruncation(version: version, from: frame)
                completion(true)
                self.requestData()
                return
            }
            let finish = { [weak self] (succeeded: Bool) in
                guard let self else { return }
                self.applyTruncation(version: version, from: frame)
                if !succeeded {
                    // the renderer kept everything (too close to what is heard): flush all of it and
                    // enqueue the audio before `frame` again
                    Logger.debug("sample buffer output: flushing from \(frame) failed, enqueuing again up to it",
                                 category: .audioRendering)
                    self.renderer.flush()
                    self.enqueueHistory(from: self.synchronizer.currentTime())
                }
                completion(true)
                self.requestData()
            }
            if self.failsNextPartialFlush {
                self.failsNextPartialFlush = false
                finish(false)
                return
            }
            self.renderer.flush(fromSourceTime: CMTime(value: frame, timescale: self.sampleRate)) { [weak self] succeeded in
                self?.queue.async { finish(succeeded) }
            }
        }
    }

    private func applyTruncation(version: Int, from frame: Int64) {
        dispatchPrecondition(condition: .onQueue(queue))
        let start = CMTime(value: frame, timescale: sampleRate)
        while let last = history.last, CMSampleBufferGetPresentationTimeStamp(last) >= start {
            history.removeLast()
            historyFrames -= Int64(CMSampleBufferGetNumSamples(last))
        }
        // keep only the part before `frame` of a buffer across it
        if let last = history.last, CMSampleBufferGetPresentationTimeStamp(last) + CMSampleBufferGetDuration(last) > start,
           let head = Self.trimmed(last, before: start, sampleRate: sampleRate)
        {
            historyFrames -= Int64(CMSampleBufferGetNumSamples(last) - CMSampleBufferGetNumSamples(head))
            history[history.count - 1] = head
        }
        let (dropped, kept) = (pendingEvents.filter { $0.frame > frame || ($0.frame == frame && $0.startsAtFrame) },
                               pendingEvents.filter { !($0.frame > frame || ($0.frame == frame && $0.startsAtFrame)) })
        dropped.forEach { event in event.observer.map { synchronizer.removeTimeObserver($0) } }
        pendingEvents = kept
        removeStallObserver()
        isEndOfStream = false
        lock.withLock {
            appliedTruncation = max(appliedTruncation, version)
        }
        nextFilterFrame = min(nextFilterFrame, frame)
    }

    /// No more audio is coming: let the clock run past the end instead of stalling.
    func endOfStream() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isEndOfStream = true
            self.removeStallObserver()
        }
    }

    /// Undoes `endOfStream()`.
    func continueStream() {
        queue.async { [weak self] in
            self?.isEndOfStream = false
            self?.requestData()
        }
    }

    func shutdown() {
        let alreadyShutDown = lock.withLock {
            let value = isShutDown
            isShutDown = true
            return value
        }
        guard !alreadyShutDown else { return }
        let stopOnQueue = { [self] in
            stopObservingRenderer()
            sessionObserver.map { NotificationCenter.default.removeObserver($0) }
            sessionObserver = nil
            filterDelivery = nil
            updateFilterTimer()
            wantsRunning = false
            stopRequestingData()
            removeStallObserver()
            pendingEvents.forEach { event in event.observer.map { synchronizer.removeTimeObserver($0) } }
            pendingEvents.removeAll()
            synchronizer.setRate(0, time: .zero)
            renderer.flush()
        }
        // (may be called from a filter delivery on `tapQueue`: no waiting on it here)
        // wait for a render in progress: the player frees its buffers right after
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync(execute: stopOnQueue)
        }
    }

    // MARK: Timeline

    /// The timeline frame heard right now.
    var currentFrame: Int64 {
        let time = lock.withLock { synchronizer }.currentTime()
        guard time.isValid, time.isNumeric else { return 0 }
        return max(0, CMTimeConvertScale(time, timescale: sampleRate, method: .default).value)
    }

    /// Seconds of audio rendered but not heard yet, up to frame `limit`. O(log n).
    func unheardContentSeconds(upTo limit: Int64? = nil) -> Double {
        let now = currentFrame
        let frames: Double = lock.withLock {
            let end = limit.map(contentRendered(upTo:)) ?? Double(contentTotal)
            return max(0, end - contentRendered(upTo: now))
        }
        return frames / Double(sampleRate)
    }

    /// Audio frames rendered before `frame`. Call with `lock` held.
    private func contentRendered(upTo frame: Int64) -> Double {
        // the last span starting at or before `frame`
        var low = 0, high = contentSpans.count
        while low < high {
            let middle = (low + high) / 2
            if contentSpans[middle].start <= frame { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return Double(contentSpans.first?.contentBefore ?? contentTotal) }
        let span = contentSpans[low - 1]
        guard frame < span.end else { return Double(span.contentBefore + span.content) }
        return Double(span.contentBefore) + Double(span.content) * Double(frame - span.start) / Double(span.end - span.start)
    }

    /// A frame on the output timeline. `generation` changes with each flush.
    struct TimelinePosition {
        let frame: Int64
        let generation: Int
    }

    /// The position `offset` frames into the current render. Call from within the render.
    func positionInCurrentRender(offset: Int64) -> TimelinePosition? {
        lock.withLock {
            renderBaseFrame.map { TimelinePosition(frame: $0 + offset, generation: renderGeneration) }
        }
    }

    /// The end of the audio rendered so far
    func endPosition() -> TimelinePosition {
        lock.withLock { TimelinePosition(frame: enqueuedEndFrame, generation: generation) }
    }

    /// `position`'s frame, or the end of the rendered audio if it belongs to a flushed timeline.
    func currentFrame(of position: TimelinePosition?) -> Int64 {
        lock.withLock {
            guard let position, position.generation == generation else { return enqueuedEndFrame }
            return position.frame
        }
    }

    func notifyWhenHeard(_ block: @escaping () -> Void) {
        notifyWhenHeard(at: nil, block)
    }

    /// Calls `block` once `position` is heard (default: the end of the rendered audio). Calls keep
    /// their order. A flush counts as heard.
    ///
    /// - parameter onOutputQueue: Call `block` on the output queue instead of the main queue.
    /// - parameter startsAtPosition: The event starts at `position`, so `truncate(from: position)` drops it.
    func notifyWhenHeard(at position: TimelinePosition?, onOutputQueue: Bool = false, startsAtPosition: Bool = false,
                         _ block: @escaping () -> Void)
    {
        let position = position ?? endPosition()
        let frame = position.frame
        let event = PendingEvent(frame: frame, onOutputQueue: onOutputQueue, startsAtFrame: startsAtPosition, block: block)
        queue.async { [weak self] in
            guard let self else { return }
            guard position.generation == self.lock.withLock({ self.generation }) else {
                self.deliver(event)
                return
            }
            self.pendingEvents.append(event)
            if event.frame > self.currentFrame {
                event.observer = self.addBoundaryObserver(at: event.frame) { [weak self] in
                    self?.deliverDueEvents(upTo: frame)
                }
            }
            self.deliverDueEvents(upTo: nil)
        }
    }

    private func deliverDueEvents(upTo firedFrame: Int64?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = max(currentFrame, firedFrame ?? 0)
        // keep the order: a later event waits for earlier ones
        while let first = pendingEvents.first, first.frame <= now {
            pendingEvents.removeFirst()
            deliver(first)
        }
    }

    private func deliverAllPendingEvents() {
        dispatchPrecondition(condition: .onQueue(queue))
        let events = pendingEvents
        pendingEvents.removeAll()
        events.forEach(deliver)
    }

    private func deliver(_ event: PendingEvent) {
        if let observer = event.observer {
            synchronizer.removeTimeObserver(observer)
            event.observer = nil
        }
        if event.onOutputQueue {
            if DispatchQueue.getSpecific(key: queueKey) != nil {
                event.block()
            } else {
                queue.async(execute: event.block)
            }
        } else {
            DispatchQueue.main.async(execute: event.block)
        }
    }

    private func addBoundaryObserver(at frame: Int64, _ block: @escaping () -> Void) -> Any {
        let time = NSValue(time: CMTime(value: frame, timescale: sampleRate))
        return synchronizer.addBoundaryTimeObserver(forTimes: [time], queue: queue, using: block)
    }

    // MARK: Frame filters

    /// Delivers the audio sent to the renderer to `deliver` as it is heard, from what is heard now:
    /// it works even when the audio was rendered long before (AirPlay takes it far ahead).
    /// Buffers are called on a serial queue, in order, with `when` on the output timeline.
    func startDeliveringHeardAudio(_ deliver: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.filterDelivery = deliver
            self.nextFilterFrame = self.currentFrame
            self.updateFilterTimer()
        }
    }

    func stopDeliveringHeardAudio() {
        queue.async { [weak self] in
            guard let self else { return }
            self.filterDelivery = nil
            self.updateFilterTimer()
        }
    }

    /// Runs the delivery timer only while the clock runs and filters are attached
    private func updateFilterTimer() {
        dispatchPrecondition(condition: .onQueue(queue))
        let shouldRun = filterDelivery != nil && wantsRunning && clockStarted && !isStalled
        if shouldRun, filterTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.deliverHeardAudio() }
            filterTimer = timer
            timer.resume()
        } else if !shouldRun, let timer = filterTimer {
            timer.cancel()
            filterTimer = nil
        }
    }

    private func deliverHeardAudio() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let deliver = filterDelivery else { return }
        let heard = currentFrame
        for sampleBuffer in history {
            let start = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), timescale: sampleRate,
                                           method: .default).value
            let end = start + Int64(CMSampleBufferGetNumSamples(sampleBuffer))
            guard end > nextFilterFrame else { continue }
            guard start <= heard else { break }
            nextFilterFrame = end
            let format = self.format
            let rate = Double(sampleRate)
            tapQueue.async {
                guard let buffer = Self.pcmBuffer(from: sampleBuffer, format: format) else { return }
                deliver(buffer, AVAudioTime(sampleTime: start, atRate: rate))
            }
        }
        // the renderer may not ask for more for a while (AirPlay): drop what's delivered and heard here too
        pruneHistory()
    }

    /// A PCM buffer with a copy of `sampleBuffer`'s audio
    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                                  into: buffer.mutableAudioBufferList)
        return status == noErr ? buffer : nil
    }

    // MARK: Applying requests (on queue)

    private func applyFlush(generation flushGeneration: Int, deliveringPendingEvents: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        lock.withLock { appliedGeneration = max(appliedGeneration, flushGeneration) }
        stopRequestingData()
        synchronizer.setRate(0, time: .zero)
        renderer.flush()
        history.removeAll()
        historyFrames = 0
        clockStarted = false
        isStalled = false
        isEndOfStream = false
        removeStallObserver()
        lock.withLock { enqueuedEndFrame = 0 }
        nextFilterFrame = 0
        updateFilterTimer()
        if deliveringPendingEvents {
            deliverAllPendingEvents()
        } else {
            pendingEvents.forEach { event in event.observer.map { synchronizer.removeTimeObserver($0) } }
            pendingEvents.removeAll()
        }
        requestData()
    }

    private func requestData() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard wantsRunning, !isRequestingData, !lock.withLock({ isShutDown }) else { return }
        cancelRetry()
        isRequestingData = true
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            self?.feed()
        }
    }

    private func stopRequestingData() {
        cancelRetry()
        guard isRequestingData else { return }
        isRequestingData = false
        renderer.stopRequestingMediaData()
    }

    // MARK: Feeding (on queue)

    private func feed() {
        dispatchPrecondition(condition: .onQueue(queue))
        while renderer.isReadyForMoreMediaData {
            guard wantsRunning, !lock.withLock({ isShutDown }) else {
                stopRequestingData()
                return
            }
            // a flush or truncation is pending: wait for it, it requests data again
            guard lock.withLock({ generation == appliedGeneration && truncation == appliedTruncation }) else {
                stopRequestingData()
                return
            }
            // locally, stay a little ahead so engine changes (EQ) are heard quickly
            if !isStalled, let limit = lock.withLock({ leadLimitFrames }),
               lock.withLock({ enqueuedEndFrame }) - currentFrame >= limit
            {
                stopRequestingData()
                scheduleRetry()
                return
            }
            // never ahead of what the history can hold: all of it can be enqueued again
            if historyFrames + Int64(framesPerBuffer) > maxHistoryFrames {
                pruneHistory()
                if historyFrames + Int64(framesPerBuffer) > maxHistoryFrames {
                    stopRequestingData()
                    scheduleRetry()
                    return
                }
            }
            let audio = renderableAudio()
            // End renders exactly at the item's end: the next item starts its own render (gapless,
            // and a flush from its start keeps all of the item before).
            let framesLeft = audio.playingEntryFramesLeft.map { max(0, $0) }
            let endsItem = framesLeft.map { $0 > 0 && $0 < Int(framesPerBuffer) } ?? false
            let frameCount = endsItem ? AVAudioFrameCount(framesLeft!) : framesPerBuffer
            // Otherwise render full buffers only. After a stall, wait for enough audio.
            let required = isStalled && framesLeft == nil ? framesRequiredAfterStall : frameCount
            // an item with nothing left still needs a render to report its end
            guard audio.hasPlayingEntry, audio.availableFrames >= required || framesLeft == 0 else {
                starve()
                return
            }
            switch renderNextSampleBuffer(frameCount: frameCount) {
            case let .rendered(sampleBuffer, _):
                renderer.enqueue(sampleBuffer)
                appendToHistory(sampleBuffer)
                didEnqueue()
            case .noContent:
                starve()
                return
            case .flushed:
                // the pending flush requests data again
                stopRequestingData()
                return
            case .failed:
                stopRequestingData()
                return
            }
        }
        pruneHistory()
    }

    private enum RenderResult {
        case rendered(CMSampleBuffer, contentFrames: UInt32)
        case noContent
        case flushed
        case failed
    }

    private func renderNextSampleBuffer(frameCount: AVAudioFrameCount) -> RenderResult {
        let heardFrame = currentFrame
        let (startGeneration, baseFrame) = lock.withLock { () -> (Int, Int64) in
            // drop what's already heard
            let heardSpans = contentSpans.prefix { $0.end <= heardFrame }.count
            contentSpans.removeFirst(heardSpans)
            renderBaseFrame = enqueuedEndFrame
            renderGeneration = generation
            renderTruncation = truncation
            return (generation, enqueuedEndFrame)
        }
        let result = renderSampleBuffer(frameCount: frameCount, generation: startGeneration, baseFrame: baseFrame)
        lock.withLock {
            if case let .rendered(_, contentFrames) = result {
                contentSpans.append(ContentSpan(start: baseFrame,
                                                end: baseFrame + Int64(frameCount),
                                                contentBefore: contentTotal,
                                                content: Int64(contentFrames)))
                contentTotal += Int64(contentFrames)
            }
        }
        return result
    }

    private func renderSampleBuffer(frameCount: AVAudioFrameCount, generation renderGeneration: Int, baseFrame: Int64) -> RenderResult {
        renderBuffer.frameLength = frameCount
        let audioBufferList = renderBuffer.mutableAudioBufferList
        audioBufferList.pointee.mBuffers.mDataByteSize = frameCount * bytesPerFrame
        let (rendered, contentFrames) = render(frameCount, audioBufferList)
        let flushed = lock.withLock { () -> Bool in
            renderBaseFrame = nil
            return generation != renderGeneration || truncation != renderTruncation
        }
        guard !flushed else { return .flushed }
        // nothing decoded: don't enqueue silence
        guard contentFrames > 0 else { return .noContent }

        if rendered < frameCount, let data = audioBufferList.pointee.mBuffers.mData {
            // pad with silence to keep the timeline contiguous
            let offset = Int(rendered * bytesPerFrame)
            memset(data + offset, 0, Int((frameCount - rendered) * bytesPerFrame))
        }
        audioBufferList.pointee.mBuffers.mDataByteSize = frameCount * bytesPerFrame

        guard let sampleBuffer = Self.makeSampleBuffer(audioBufferList: audioBufferList,
                                                       frameCount: frameCount,
                                                       startFrame: baseFrame,
                                                       formatDescription: formatDescription,
                                                       sampleRate: sampleRate,
                                                       bytesPerFrame: bytesPerFrame)
        else { return .failed }
        lock.withLock { enqueuedEndFrame = baseFrame + Int64(frameCount) }
        return .rendered(sampleBuffer, contentFrames: contentFrames)
    }

    private func didEnqueue() {
        removeStallObserver()
        let end = lock.withLock { enqueuedEndFrame }
        if !clockStarted, end >= prerollFrames {
            clockStarted = true
            synchronizer.setRate(wantsRunning ? clockRate : 0, time: .zero)
            updateFilterTimer()
        }
        if isStalled, end - stallFrame >= prerollFrames {
            isStalled = false
            if wantsRunning {
                synchronizer.setRate(clockRate, time: CMTime(value: stallFrame, timescale: sampleRate))
            }
            Logger.debug("sample buffer output: resumed after a stall", category: .audioRendering)
            updateFilterTimer()
            onResume?()
        }
    }

    /// Nothing to render: stop pulling, retry shortly, and stall the clock if it reaches the end.
    private func starve() {
        stopRequestingData()
        if clockStarted, !isStalled, !isEndOfStream, stallObserver == nil {
            let end = lock.withLock { enqueuedEndFrame }
            if end <= currentFrame {
                stall(at: end)
            } else {
                stallObserver = addBoundaryObserver(at: end) { [weak self] in
                    self?.stall(at: end)
                }
            }
        }
        scheduleRetry()
    }

    private func stall(at frame: Int64) {
        dispatchPrecondition(condition: .onQueue(queue))
        removeStallObserver()
        guard clockStarted, !isStalled, !isEndOfStream, lock.withLock({ enqueuedEndFrame }) == frame else { return }
        isStalled = true
        stallFrame = frame
        synchronizer.setRate(0, time: CMTime(value: frame, timescale: sampleRate))
        Logger.debug("sample buffer output: stalled at \(Double(frame) / Double(sampleRate)) s, waiting for audio", category: .audioRendering)
        updateFilterTimer()
        onStall?()
    }

    private func removeStallObserver() {
        guard let stallObserver else { return }
        synchronizer.removeTimeObserver(stallObserver)
        self.stallObserver = nil
    }

    private func updateLeadLimit() {
        let limit = route.leadLimit()
        lock.withLock { leadLimitFrames = limit.map { Int64($0 * Double(sampleRate)) } }
        Logger.debug("sample buffer output: rendering ahead \(limit.map { "up to \($0) s" } ?? "as far as the renderer takes")",
                     category: .audioRendering)
    }

    private func scheduleRetry() {
        // nothing more comes after the end of the stream
        guard wantsRunning, !isEndOfStream, retryTimer == nil else { return }
        // retry sooner when little is enqueued
        let ahead = Double(max(0, lock.withLock { enqueuedEndFrame } - currentFrame)) / Double(sampleRate)
        let delay = min(0.25, max(0.02, ahead / 4))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.retryTimer = nil
            self.requestData()
        }
        retryTimer = timer
        timer.resume()
    }

    private func cancelRetry() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func appendToHistory(_ sampleBuffer: CMSampleBuffer) {
        // Past the cap, keep the oldest: it's heard first (filters, re-enqueuing after an automatic flush)
        let frames = Int64(CMSampleBufferGetNumSamples(sampleBuffer))
        guard historyFrames + frames <= maxHistoryFrames else { return }
        history.append(sampleBuffer)
        historyFrames += frames
    }

    private func pruneHistory() {
        var current = synchronizer.currentTime()
        guard current.isValid else { return }
        if filterDelivery != nil {
            // keep what the filters haven't received yet
            current = CMTimeMinimum(current, CMTime(value: nextFilterFrame, timescale: sampleRate))
        }
        while let first = history.first {
            let end = CMSampleBufferGetPresentationTimeStamp(first) + CMSampleBufferGetDuration(first)
            guard end <= current else { break }
            history.removeFirst()
            historyFrames -= Int64(CMSampleBufferGetNumSamples(first))
        }
    }

    // MARK: Renderer notifications

    /// Configures `renderer` and `synchronizer` and observes them
    private func setUpRenderer() {
        renderer.audioTimePitchAlgorithm = .timeDomain
        let (volume, isMuted) = lock.withLock { (requestedVolume, requestedMute) }
        renderer.volume = volume
        renderer.isMuted = isMuted
        synchronizer.addRenderer(renderer)
        observeRenderer()
    }

    private func observeRenderer() {
        statusObservation = renderer.observe(\.status, options: [.new]) { [weak self] renderer, _ in
            guard renderer.status == .failed else { return }
            let error = renderer.error
            if Self.isMediaServicesReset(error) {
                self?.recoverAfterTheAppHandledTheReset(of: renderer)
            } else {
                self?.queue.async { self?.handleRendererFailure(error) }
            }
        }
        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer,
            queue: nil
        ) { [weak self] notification in
            let flushTime = (notification.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue
            self?.queue.async { self?.reenqueueAfterAutomaticFlush(at: flushTime) }
        })
        notificationObservers.append(center.addObserver(
            forName: AVSampleBufferRenderSynchronizer.rateDidChangeNotification,
            object: synchronizer,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { self?.handleRateChange() }
        })
    }

    /// `AVError.mediaServicesWereReset`, which the macOS SDK doesn't name
    private static let mediaServicesWereResetCode = -11819

    private static func isMediaServicesReset(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == AVFoundationErrorDomain && error.code == mediaServicesWereResetCode
    }

    private func stopObservingRenderer() {
        notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        notificationObservers.removeAll()
        statusObservation?.invalidate()
        statusObservation = nil
    }

    /// Recovers from a media services reset once the app had its turn: apps set up their audio session
    /// again on the main queue when it's reset, and the new renderer needs it.
    ///
    /// - parameter failedRenderer: The renderer that failed. Nothing is done if it was replaced already.
    private func recoverAfterTheAppHandledTheReset(of failedRenderer: AVSampleBufferAudioRenderer? = nil) {
        DispatchQueue.main.async { [weak self] in
            self?.queue.async {
                guard let self else { return }
                if let failedRenderer, failedRenderer !== self.renderer { return }
                self.recoverFromMediaServicesReset()
            }
        }
    }

    /// Media services were reset, which ends the renderer and the synchronizer: makes new ones and
    /// continues from what is heard, with the audio already rendered (the history). Reports a failure
    /// instead if the last recovery was moments ago.
    private func recoverFromMediaServicesReset() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !lock.withLock({ isShutDown }) else { return }
        if let lastRecovery, Date().timeIntervalSince(lastRecovery) < 2 {
            Logger.error("sample buffer output: media services were reset again right after recovering", category: .audioRendering)
            handleRendererFailure(NSError(domain: AVFoundationErrorDomain, code: Self.mediaServicesWereResetCode))
            return
        }
        lastRecovery = Date()

        // where to continue: the old clock may be gone, so no earlier than the audio kept
        let enqueuedEnd = lock.withLock { enqueuedEndFrame }
        let historyStart = history.first.map {
            CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp($0), timescale: sampleRate, method: .default).value
        }
        var heard = max(min(currentFrame, enqueuedEnd), historyStart ?? 0)
        if isStalled { heard = stallFrame }

        let start = CMTime(value: heard, timescale: sampleRate)
        replaceRenderer(clockAt: start)
        pendingFailure = nil

        // the audio rendered but not heard yet, on the same timeline
        var enqueuedFrom: Int64?
        for sampleBuffer in history {
            let bufferStart = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard bufferStart + CMSampleBufferGetDuration(sampleBuffer) > start else { continue }
            renderer.enqueue(bufferStart < start ? trimmed(sampleBuffer, from: start) ?? sampleBuffer : sampleBuffer)
            if enqueuedFrom == nil {
                enqueuedFrom = CMTimeConvertScale(bufferStart, timescale: sampleRate, method: .default).value
            }
        }
        if let lastBuffer = history.last {
            let historyEnd = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(lastBuffer), timescale: sampleRate,
                                                method: .default).value + Int64(CMSampleBufferGetNumSamples(lastBuffer))
            if historyEnd < enqueuedEnd {
                Logger.error("sample buffer output: \(Double(enqueuedEnd - historyEnd) / Double(sampleRate)) s rendered ahead were not kept and are skipped",
                             category: .audioRendering)
            }
        }
        if clockStarted {
            let running = wantsRunning && !isStalled
            synchronizer.setRate(running ? clockRate : 0, time: start)
        }
        // the events still to come, on the new clock
        for event in pendingEvents where event.frame > heard {
            let frame = event.frame
            event.observer = addBoundaryObserver(at: frame) { [weak self] in
                self?.deliverDueEvents(upTo: frame)
            }
        }
        deliverDueEvents(upTo: heard)
        Logger.debug("sample buffer output: recovered from a media services reset at \(Double(heard) / Double(sampleRate)) s",
                     category: .audioRendering)
        requestData()
    }

    /// Lets go of the renderer and the synchronizer and makes new, empty ones. The new clock is
    /// stopped at `time`. Pending events keep waiting, without time observers.
    private func replaceRenderer(clockAt time: CMTime) {
        dispatchPrecondition(condition: .onQueue(queue))
        stopRequestingData()
        removeStallObserver()
        pendingEvents.forEach { event in
            event.observer.map { synchronizer.removeTimeObserver($0) }
            event.observer = nil
        }
        stopObservingRenderer()
        synchronizer.setRate(0, time: time)
        renderer.flush()

        let newRenderer = AVSampleBufferAudioRenderer()
        let newSynchronizer = AVSampleBufferRenderSynchronizer()
        // at `time` before anyone reads it
        newSynchronizer.setRate(0, time: time)
        lock.withLock {
            renderer = newRenderer
            synchronizer = newSynchronizer
        }
        setUpRenderer()
    }

    /// The renderer failed: stop and report it, instead of going silent. A failure while not playing
    /// is reported when playback starts again.
    func handleRendererFailure(_ error: Error?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !lock.withLock({ isShutDown }) else { return }
        guard wantsRunning || isRequestingData else {
            pendingFailure = .some(error)
            return
        }
        Logger.error("sample buffer output: the renderer failed: \(String(describing: error))", category: .audioRendering)
        wantsRunning = false
        lock.withLock { isStarted = false }
        stopRequestingData()
        // a new renderer for the next playback: this one won't play again
        replaceRenderer(clockAt: .zero)
        clockStarted = false
        onFailure?(error)
    }

    /// Fails the renderer, for tests
    func simulateRendererFailure() {
        queue.async { [weak self] in self?.handleRendererFailure(nil) }
    }

    /// Recovers as after a media services reset, for tests
    func simulateMediaServicesReset() {
        recoverAfterTheAppHandledTheReset()
    }

    /// The renderer dropped its audio (e.g. a route change): enqueue it again from the history.
    private func reenqueueAfterAutomaticFlush(at flushTime: CMTime?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let time = flushTime ?? synchronizer.currentTime()
        let count = enqueueHistory(from: time)
        Logger.debug("sample buffer output: flushed automatically at \(time.seconds) s (clock \(synchronizer.currentTime().seconds) s), enqueued \(count) buffers again",
                     category: .audioRendering)
    }

    /// Enqueues the audio kept from `time` on, starting exactly at `time`. Returns the buffers enqueued.
    @discardableResult
    private func enqueueHistory(from time: CMTime) -> Int {
        dispatchPrecondition(condition: .onQueue(queue))
        if let first = history.first, CMSampleBufferGetPresentationTimeStamp(first) > time {
            Logger.error("sample buffer output: the audio kept starts after \(time.seconds) s", category: .audioRendering)
        }
        var count = 0
        for sampleBuffer in history {
            let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard start + CMSampleBufferGetDuration(sampleBuffer) > time else { continue }
            renderer.enqueue(start < time ? trimmed(sampleBuffer, from: time) ?? sampleBuffer : sampleBuffer)
            count += 1
        }
        return count
    }

    /// A sample buffer of the PCM in `audioBufferList` at `startFrame`. Has sample sizes, so it can be trimmed.
    static func makeSampleBuffer(audioBufferList: UnsafeMutablePointer<AudioBufferList>,
                                 frameCount: AVAudioFrameCount,
                                 startFrame: Int64,
                                 formatDescription: CMAudioFormatDescription,
                                 sampleRate: Int32,
                                 bytesPerFrame: UInt32) -> CMSampleBuffer?
    {
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: sampleRate),
            presentationTimeStamp: CMTime(value: startFrame, timescale: sampleRate),
            decodeTimeStamp: .invalid
        )
        var sampleSize = Int(bytesPerFrame)
        var sampleBuffer: CMSampleBuffer?
        var status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: CMItemCount(frameCount),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            Logger.error("sample buffer output: CMSampleBufferCreate failed (\(status))", category: .audioRendering)
            return nil
        }
        status = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            bufferList: audioBufferList
        )
        guard status == noErr else {
            Logger.error("sample buffer output: setting the sample data failed (\(status))", category: .audioRendering)
            return nil
        }
        return sampleBuffer
    }

    private func trimmed(_ sampleBuffer: CMSampleBuffer, from time: CMTime) -> CMSampleBuffer? {
        Self.trimmed(sampleBuffer, from: time, sampleRate: sampleRate)
    }

    /// The part of `sampleBuffer` before `time`.
    static func trimmed(_ sampleBuffer: CMSampleBuffer, before time: CMTime, sampleRate: Int32) -> CMSampleBuffer? {
        let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        let length = CMTimeConvertScale(time - start, timescale: sampleRate, method: .roundTowardZero).value
        guard length > 0, length < count else { return nil }
        var trimmed: CMSampleBuffer?
        let status = CMSampleBufferCopySampleBufferForRange(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleRange: CFRange(location: 0, length: CFIndex(length)),
            sampleBufferOut: &trimmed
        )
        guard status == noErr else {
            Logger.error("sample buffer output: trimming failed (\(status))", category: .audioRendering)
            return nil
        }
        return trimmed
    }

    /// The part of `sampleBuffer` from `time` on.
    static func trimmed(_ sampleBuffer: CMSampleBuffer, from time: CMTime, sampleRate: Int32) -> CMSampleBuffer? {
        let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        let offset = CMTimeConvertScale(time - start, timescale: sampleRate, method: .roundTowardZero).value
        guard offset > 0, offset < count else { return nil }
        var trimmed: CMSampleBuffer?
        let status = CMSampleBufferCopySampleBufferForRange(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleRange: CFRange(location: CFIndex(offset), length: count - CFIndex(offset)),
            sampleBufferOut: &trimmed
        )
        guard status == noErr else {
            Logger.error("sample buffer output: trimming failed (\(status))", category: .audioRendering)
            return nil
        }
        return trimmed
    }

    /// The system can change the clock's rate itself (e.g. AirPlay refilling). Don't fight it.
    private func handleRateChange() {
        dispatchPrecondition(condition: .onQueue(queue))
        Logger.debug("sample buffer output: clock rate \(synchronizer.rate) at \(synchronizer.currentTime().seconds) s, enqueued until \(Double(lock.withLock { enqueuedEndFrame }) / Double(sampleRate)) s",
                     category: .audioRendering)
    }
}
