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
    /// Called on the output queue when the renderer fails. The output stops playing.
    var onFailure: ((Error?) -> Void)?

    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "streaming.output.sample-buffer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private let tapQueueKey = DispatchSpecificKey<Void>()

    private let render: RenderFunction
    private let renderableAudio: RenderableAudio
    /// The engine's render time, as reported by its taps
    private let engineSampleTime: () -> Int64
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
    /// Recent renders, used to place tap buffers on the timeline
    private var renderRecords = [RenderRecord]()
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
    /// Tap buffers waiting to be heard, in order. Capped at `maxPendingTapFrames` (AirPlay can buffer a lot).
    private var pendingTaps = [PendingTap]()
    /// 30 s, about 10 MB at 44.1 kHz stereo
    private let maxPendingTapFrames: Int64

    // Tap delivery, on `tapQueue`
    private let tapQueue = DispatchQueue(label: "streaming.output.sample-buffer.taps", qos: .userInitiated)
    private var tapTimer: DispatchSourceTimer?

    private final class RenderRecord {
        let engineStart: Int64
        let frames: Int64
        let baseFrame: Int64
        let generation: Int
        /// `nil` while rendering, then whether it was enqueued
        var isEnqueued: Bool?

        init(engineStart: Int64, frames: Int64, baseFrame: Int64, generation: Int) {
            self.engineStart = engineStart
            self.frames = frames
            self.baseFrame = baseFrame
            self.generation = generation
        }
    }

    private struct PendingTap {
        let record: RenderRecord
        let frame: Int64
        let deliver: (_ frame: Int64) -> Void
    }

    // Only accessed on `queue`.
    private var wantsRunning = false
    private var isRequestingData = false
    private var retryTimer: DispatchSourceTimer?
    private var clockStarted = false
    private var isStalled = false
    private var stallFrame: Int64 = 0
    private var stallObserver: Any?
    private var isEndOfStream = false
    /// Enqueued buffers not heard yet, re-enqueued after an automatic flush. Capped at `maxHistoryFrames`.
    private var history = [CMSampleBuffer]()
    private var historyFrames: Int64 = 0
    /// 60 s, about 21 MB at 44.1 kHz stereo
    private let maxHistoryFrames: Int64
    private var pendingEvents = [PendingEvent]()
    private var notificationObservers = [NSObjectProtocol]()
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
          renderableAudio: @escaping RenderableAudio,
          engineSampleTime: @escaping () -> Int64)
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
        self.maxPendingTapFrames = Int64(format.sampleRate * 30)
        // never more than the buffer can hold, or a stall would never end
        self.framesRequiredAfterStall = max(framesPerBuffer, min(framesRequiredAfterStall, bufferFrameCount - min(bufferFrameCount, framesPerBuffer)))
        self.render = render
        self.renderableAudio = renderableAudio
        self.engineSampleTime = engineSampleTime

        renderer.audioTimePitchAlgorithm = .timeDomain
        updateLeadLimit()
        route.onChange = { [weak self] in
            guard let self else { return }
            self.updateLeadLimit()
            // the lead limit may have grown
            self.queue.async { self.requestData() }
        }
        queue.setSpecific(key: queueKey, value: ())
        tapQueue.setSpecific(key: tapQueueKey, value: ())
        synchronizer.addRenderer(renderer)
        observeRenderer()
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
            if self.clockStarted, !self.isStalled {
                self.synchronizer.rate = self.clockRate
            }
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
                self.renderRecords.filter { $0.baseFrame >= frame }.forEach { $0.isEnqueued = false }
                return self.truncation
            }
            self.stopRequestingData()
            guard renderedAfter else {
                self.applyTruncation(version: version, from: frame)
                completion(true)
                self.requestData()
                return
            }
            self.renderer.flush(fromSourceTime: CMTime(value: frame, timescale: self.sampleRate)) { [weak self] succeeded in
                self?.queue.async {
                    guard let self else { return }
                    self.applyTruncation(version: version, from: frame)
                    if !succeeded {
                        Logger.error("sample buffer output: flushing from \(frame) failed", category: .audioRendering)
                    }
                    completion(true)
                    self.requestData()
                }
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
        let (dropped, kept) = (pendingEvents.filter { $0.frame > frame || ($0.frame == frame && $0.startsAtFrame) },
                               pendingEvents.filter { !($0.frame > frame || ($0.frame == frame && $0.startsAtFrame)) })
        dropped.forEach { event in event.observer.map { synchronizer.removeTimeObserver($0) } }
        pendingEvents = kept
        removeStallObserver()
        isEndOfStream = false
        lock.withLock {
            appliedTruncation = max(appliedTruncation, version)
            pendingTaps.removeAll { $0.frame >= frame }
        }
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
            notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
            notificationObservers.removeAll()
            statusObservation?.invalidate()
            statusObservation = nil
            wantsRunning = false
            stopRequestingData()
            removeStallObserver()
            pendingEvents.forEach { event in event.observer.map { synchronizer.removeTimeObserver($0) } }
            pendingEvents.removeAll()
            synchronizer.setRate(0, time: .zero)
            renderer.flush()
        }
        lock.withLock { pendingTaps.removeAll() }
        let stopTaps = { [self] in
            tapTimer?.cancel()
            tapTimer = nil
        }
        // can be called from a tap delivery, e.g. a frame filter releasing the player
        if DispatchQueue.getSpecific(key: tapQueueKey) != nil {
            stopTaps()
        } else {
            tapQueue.sync(execute: stopTaps)
        }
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
        let time = synchronizer.currentTime()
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

    // MARK: Engine taps

    /// Calls `deliver` with the timeline frame once the tap buffer at `sampleTime` is heard.
    /// Buffers that won't be heard are dropped. Called in order, on a serial queue.
    func scheduleTap(sampleTime: Int64, _ deliver: @escaping (_ frame: Int64) -> Void) {
        let scheduled = lock.withLock { () -> Bool in
            guard !isShutDown,
                  let record = renderRecords.last(where: { $0.engineStart <= sampleTime }),
                  sampleTime < record.engineStart + record.frames,
                  record.isEnqueued != false
            else { return false }
            let frame = record.baseFrame + (sampleTime - record.engineStart)
            // too far ahead: dropped
            if let first = pendingTaps.first, frame - first.frame > maxPendingTapFrames {
                return false
            }
            pendingTaps.append(PendingTap(record: record, frame: frame, deliver: deliver))
            return true
        }
        guard scheduled else { return }
        tapQueue.async { [weak self] in self?.startTapTimerIfNeeded() }
    }

    private func startTapTimerIfNeeded() {
        dispatchPrecondition(condition: .onQueue(tapQueue))
        guard tapTimer == nil, !lock.withLock({ isShutDown }) else { return }
        let timer = DispatchSource.makeTimerSource(queue: tapQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.deliverHeardTaps() }
        tapTimer = timer
        timer.resume()
    }

    private func deliverHeardTaps() {
        dispatchPrecondition(condition: .onQueue(tapQueue))
        let heardFrame = currentFrame
        let (due, isEmpty) = lock.withLock { () -> ([PendingTap], Bool) in
            var due = [PendingTap]()
            while let first = pendingTaps.first {
                let isStale = first.record.generation != generation || first.record.isEnqueued == false
                guard isStale || (first.record.isEnqueued == true && first.frame <= heardFrame) else { break }
                pendingTaps.removeFirst()
                if !isStale {
                    due.append(first)
                }
            }
            return (due, pendingTaps.isEmpty)
        }
        due.forEach { $0.deliver($0.frame) }
        if isEmpty {
            tapTimer?.cancel()
            tapTimer = nil
        }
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
        let engineStart = engineSampleTime()
        let heardFrame = currentFrame
        let (renderGeneration, baseFrame, record) = lock.withLock { () -> (Int, Int64, RenderRecord) in
            // drop what's already heard
            let stale = renderRecords.prefix { $0.generation != generation || $0.baseFrame + $0.frames <= heardFrame }.count
            renderRecords.removeFirst(stale)
            let heardSpans = contentSpans.prefix { $0.end <= heardFrame }.count
            contentSpans.removeFirst(heardSpans)
            renderBaseFrame = enqueuedEndFrame
            renderGeneration = generation
            renderTruncation = truncation
            let record = RenderRecord(engineStart: engineStart,
                                      frames: Int64(frameCount),
                                      baseFrame: enqueuedEndFrame,
                                      generation: generation)
            renderRecords.append(record)
            return (generation, enqueuedEndFrame, record)
        }
        let result = renderSampleBuffer(frameCount: frameCount, generation: renderGeneration, baseFrame: baseFrame)
        lock.withLock {
            if case let .rendered(_, contentFrames) = result {
                record.isEnqueued = true
                contentSpans.append(ContentSpan(start: baseFrame,
                                                end: baseFrame + Int64(frameCount),
                                                contentBefore: contentTotal,
                                                content: Int64(contentFrames)))
                contentTotal += Int64(contentFrames)
            } else {
                record.isEnqueued = false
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
        }
        if isStalled, end - stallFrame >= prerollFrames {
            isStalled = false
            if wantsRunning {
                synchronizer.setRate(clockRate, time: CMTime(value: stallFrame, timescale: sampleRate))
            }
            Logger.debug("sample buffer output: resumed after a stall", category: .audioRendering)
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
        history.append(sampleBuffer)
        historyFrames += Int64(CMSampleBufferGetNumSamples(sampleBuffer))
        // past the cap, an automatic flush can't be fully recovered
        while historyFrames > maxHistoryFrames, let first = history.first {
            history.removeFirst()
            historyFrames -= Int64(CMSampleBufferGetNumSamples(first))
        }
    }

    private func pruneHistory() {
        let current = synchronizer.currentTime()
        guard current.isValid else { return }
        while let first = history.first {
            let end = CMSampleBufferGetPresentationTimeStamp(first) + CMSampleBufferGetDuration(first)
            guard end < current else { break }
            history.removeFirst()
            historyFrames -= Int64(CMSampleBufferGetNumSamples(first))
        }
    }

    // MARK: Renderer notifications

    private func observeRenderer() {
        statusObservation = renderer.observe(\.status, options: [.new]) { [weak self] renderer, _ in
            guard renderer.status == .failed else { return }
            let error = renderer.error
            self?.queue.async { self?.handleRendererFailure(error) }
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

    /// The renderer failed (e.g. media services were reset): stop and report it, instead of going silent.
    func handleRendererFailure(_ error: Error?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard wantsRunning || isRequestingData else { return }
        Logger.error("sample buffer output: the renderer failed: \(String(describing: error))", category: .audioRendering)
        wantsRunning = false
        lock.withLock { isStarted = false }
        stopRequestingData()
        onFailure?(error)
    }

    /// Fails the renderer, for tests
    func simulateRendererFailure() {
        queue.async { [weak self] in self?.handleRendererFailure(nil) }
    }

    /// The renderer dropped its audio (e.g. a route change): enqueue it again from the history.
    private func reenqueueAfterAutomaticFlush(at flushTime: CMTime?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let time = flushTime ?? synchronizer.currentTime()
        if let first = history.first, CMSampleBufferGetPresentationTimeStamp(first) > time {
            Logger.error("sample buffer output: flushed automatically before the audio kept to enqueue again", category: .audioRendering)
        }
        var count = 0
        for sampleBuffer in history {
            let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let end = start + CMSampleBufferGetDuration(sampleBuffer)
            guard end > time else { continue }
            // start exactly at the flush time
            renderer.enqueue(start < time ? trimmed(sampleBuffer, from: time) ?? sampleBuffer : sampleBuffer)
            count += 1
        }
        Logger.debug("sample buffer output: flushed automatically at \(time.seconds) s (clock \(synchronizer.currentTime().seconds) s), enqueued \(count) buffers again",
                     category: .audioRendering)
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
