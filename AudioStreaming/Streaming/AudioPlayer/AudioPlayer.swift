//
//  Created by Dimitrios Chatzieleftheriou on 01/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AVFoundation
import CoreAudio
import OSLog

open class AudioPlayer {
    public weak var delegate: AudioPlayerDelegate?

    public var muted: Bool {
        get { sampleBufferOutput?.isMuted ?? playerContext.muted.value }
        set {
            if let sampleBufferOutput {
                // muting the renderer applies at once
                sampleBufferOutput.isMuted = newValue
            } else {
                playerContext.muted.write { $0 = newValue }
            }
        }
    }

    /// The volume of the audio
    ///
    /// Defaults to 1.0. Valid ranges are 0.0 to 1.0
    /// The value is restricted from 0.0 to 1.0
    public var volume: Float {
        get { sampleBufferOutput?.volume ?? audioEngine.mainMixerNode.outputVolume }
        set {
            let volume = min(1.0, max(0.0, newValue))
            if let sampleBufferOutput {
                sampleBufferOutput.volume = volume
            } else {
                audioEngine.mainMixerNode.outputVolume = volume
            }
        }
    }

    /// The playback rate of the player.
    ///
    /// The default value is 1.0. Valid ranges are 1/32 to 32.0
    ///
    /// **NOTE:** Setting this to a value of more than `1.0` while playing a live broadcast stream would
    /// result in the audio being exhausted before it could fetch new data.
    public var rate: Float {
        get { sampleBufferOutput?.rate ?? rateNode.rate }
        set {
            if let sampleBufferOutput {
                // the clock applies the rate at once; the rate node stays bypassed
                sampleBufferOutput.rate = newValue
            } else {
                rateNode.rate = newValue
                rateNode.bypass = (newValue == 1.0)
            }
        }
    }

    /// The player's current state.
    public var state: AudioPlayerState {
        playerContext.state.value
    }

    /// Indicates the reason that the player stopped.
    public var stopReason: AudioPlayerStopReason {
        playerContext.stopReason.value
    }

    /// The duration of the audio, in seconds.
    ///
    /// **NOTE** In live audio playback this will be `0.0`
    ///
    /// - Returns: A `Double` value indicating the total duration.
    public var duration: Double {
        guard playerContext.internalState != .pendingNext else { return 0 }
        guard let (entry, progress) = heardPosition() else { return 0 }

        let entryDuration = entry.duration()
        if entryDuration < progress, entryDuration > 0 {
            return progress
        }
        return entryDuration
    }

    /// The progress of the audio playback, in seconds.
    public var progress: Double {
        guard playerContext.internalState != .pendingNext else { return 0 }
        return heardPosition()?.progress ?? 0
    }

    /// The entry heard right now and its progress. With the renderer output this can be an item
    /// that already finished rendering.
    private func heardPosition() -> (entry: AudioEntry, progress: Double)? {
        let (playingEntry, transition) = playerContext.entriesLock.withLock {
            (playerContext.audioPlayingEntry, firstUnheardTransition())
        }
        if let sampleBufferOutput, let transition {
            let unheard = sampleBufferOutput.unheardContentSeconds(upTo: transition.frame)
            return (transition.previous, max(0, transition.previousProgress - unheard))
        }
        guard let entry = playingEntry else { return nil }
        entry.seekRequest.lock.lock()
        let seekRequested = entry.seekRequest.requested
        let seekTime = entry.seekRequest.time
        entry.seekRequest.lock.unlock()
        if seekRequested {
            return (entry, seekTime)
        }
        let unheard = sampleBufferOutput?.unheardContentSeconds() ?? 0
        return (entry, max(0, entry.progress - unheard))
    }

    /// The number of audio frames that have been played
    public var framesPlayed: Int {
        guard playerContext.internalState != .pendingNext else { return 0 }
        playerContext.entriesLock.lock()
        let playingEntry = playerContext.audioPlayingEntry
        playerContext.entriesLock.unlock()
        if let sampleBufferOutput, let transition = playerContext.entriesLock.withLock(body: { firstUnheardTransition() }) {
            // an item that finished rendering is still heard
            let unheardFrames = Int(sampleBufferOutput.unheardContentSeconds(upTo: transition.frame) * outputAudioFormat.sampleRate)
            return max(0, transition.previous.framesPlayed - unheardFrames)
        }
        guard let entry = playingEntry else { return 0 }
        let unheardFrames = Int((sampleBufferOutput?.unheardContentSeconds() ?? 0) * outputAudioFormat.sampleRate)
        return max(0, entry.framesPlayed - unheardFrames)
    }
    
    /// Indicates whether seeking is supported for the currently playing audio
    ///
    /// Returns `false` if:
    /// - The audio format doesn't support seeking (e.g., Ogg Vorbis streams)
    /// - The stream has no valid duration (e.g., live radio streams)
    ///
    /// Use this property to enable/disable seek controls in your UI
    public var isSeekable: Bool {
        guard playerContext.internalState != .pendingNext else { return true }
        
        playerContext.entriesLock.lock()
        let playingEntry = playerContext.audioPlayingEntry
        playerContext.entriesLock.unlock()
        guard let entry = playingEntry else { return true }
        
        // Check if format supports seeking (Ogg Vorbis doesn't)
        if entry.audioFileHint == kAudioFileOggType {
            return false
        }
        
        // Check if stream has a valid duration (live streams don't)
        let entryDuration = entry.duration()
        return entryDuration > 0
    }

    public private(set) var customAttachedNodes = [AVAudioNode]()

    /// The current configuration of the player.
    public let configuration: AudioPlayerConfiguration

    /// The loop mode for the audio player
    /// Defaults to `.off`. 
    /// - Use `.single(times:)` to loop the current track
    /// - Use `.all(times:)` to loop the entire queue
    /// - Pass `nil` for times to loop infinitely, or a positive integer to loop that many times
    public var loopMode: AudioPlayerLoopMode = .off

    /// The output in use: `configuration.outputMode`, or `.remoteIO` if the renderer couldn't be created.
    public var outputMode: AudioPlayerOutputMode {
        sampleBufferOutput == nil ? .remoteIO : .renderer
    }

    /// A Boolean value that indicates whether the audio engine is running.
    /// `true` if the engine is running, otherwise, `false`
    ///
    /// With the renderer output the engine keeps running when paused or stopped, so this reports
    /// whether the output plays.
    public var isEngineRunning: Bool { sampleBufferOutput?.isRunning ?? audioEngine.isRunning }

    /// The `AVAudioMixerNode` as created by the underlying audio engine
    public var mainMixerNode: AVAudioMixerNode {
        audioEngine.mainMixerNode
    }

    public var frameFiltering: FrameFiltering {
        frameFilterProcessor
    }

    /// An `AVAudioFormat` object for the canonical audio stream.
    /// Built from `configuration.outputSampleRate` in `init` and fixed for the player's lifetime.
    private let outputAudioFormat: AVAudioFormat

    /// Keeps track of the player's state before being paused.
    private var stateBeforePaused: InternalState = .initial

    /// The underlying `AVAudioEngine` object
    private let audioEngine: AVAudioEngine
    /// Plays the audio rendered by `audioEngine`
    private let output: AudioOutput
    /// Set with the `.renderer` output mode. Progress and item changes follow its clock.
    private let sampleBufferOutput: SampleBufferAudioOutput?

    /// Renderer output only: item changes rendered but maybe not heard yet, in order.
    /// Guarded by `playerContext.entriesLock`.
    private var heardTransitions: [HeardTransition] = []
    private struct HeardTransition {
        /// The item heard until `frame`
        let previous: AudioEntry
        /// Its progress at its last frame
        let previousProgress: Double
        /// Where the next item starts on the output timeline
        let frame: Int64
    }

    /// Renderer output only: the queue ended, stop once the end is heard. Guarded by `playerContext.entriesLock`.
    private var isFinishingQueue = false
    private var finishQueueToken = 0

    /// Renderer output only: finish reports waiting to be heard. Guarded by `playerContext.entriesLock`.
    private var unheardFinishReports: [FinishReport] = []
    /// A finished item's stop reason, fixed when the player stops or drops the audio before the end is
    /// heard (the player's `stopReason` may have changed by the time the report is delivered).
    private final class FinishReport {
        var stopReason: AudioPlayerStopReason?
        init(stopReason: AudioPlayerStopReason?) { self.stopReason = stopReason }
    }
    /// An `AVAudioUnitTimePitch` that controls the playback rate of the audio engine
    private let rateNode = AVAudioUnitTimePitch()

    /// An object representing the context of the audio render.
    /// Holds the audio buffer and in/out lists as required by the audio rendering
    private let rendererContext: AudioRendererContext
    /// An object representing the context of the player.
    /// Holds the player's state, current playing and reading entries.
    private let playerContext: AudioPlayerContext

    private let fileStreamProcessor: AudioFileStreamProcessor
    private let playerRenderProcessor: AudioPlayerRenderProcessor
    private let frameFilterProcessor: FrameFilterProcessor

    private let serializationQueue: DispatchQueue
    public let sourceQueue: DispatchQueue

    private let entryProvider: AudioEntryProviding

    var entriesQueue: PlayerQueueEntries
    
    /// Counts the calls that add or start items (`play`, `queue`, `playNextInQueue`). Changed and read
    /// on the serialization queue only: a source pass that starts an item clears the queue only when
    /// nothing was added since it chose that item.
    private var enqueueGeneration = 0
    /// Tracks played entries and the current loop iteration for loop functionality. Changed on the
    /// source queue and on the serialization queue, so it has its own lock.
    private let loopTracking = Atomic(LoopTracking())

    public init(configuration: AudioPlayerConfiguration = .default,
                clientCertificateProvider: ClientCertificateProvider? = nil) {
        let normalizedConfiguration = configuration.normalizeValues()
        self.configuration = normalizedConfiguration
        // `normalizeValues` guarantees a positive rate, so this cannot fail.
        outputAudioFormat = .init(commonFormat: .pcmFormatFloat32,
                                  sampleRate: normalizedConfiguration.outputSampleRate,
                                  channels: 2,
                                  interleaved: true)!
        let engine = AVAudioEngine()
        audioEngine = engine
        rendererContext = AudioRendererContext(configuration: configuration, outputAudioFormat: outputAudioFormat)
        playerContext = AudioPlayerContext()
        entriesQueue = PlayerQueueEntries()

        serializationQueue = DispatchQueue(label: "streaming.core.queue", qos: .userInitiated)
        sourceQueue = DispatchQueue(label: "source.queue", qos: .default)

        entryProvider = AudioEntryProvider(
            networkingClient: NetworkingClient(clientCertificateProvider: clientCertificateProvider),
            underlyingQueue: sourceQueue,
            outputAudioFormat: outputAudioFormat
        )

        fileStreamProcessor = AudioFileStreamProcessor(
            playerContext: playerContext,
            rendererContext: rendererContext,
            outputAudioFormat: outputAudioFormat.basicStreamDescription,
            assumeEncoderDelay: self.configuration.assumeEncoderDelay
        )

        playerRenderProcessor = AudioPlayerRenderProcessor(
            playerContext: playerContext,
            rendererContext: rendererContext,
            outputAudioFormat: outputAudioFormat.basicStreamDescription
        )

        let renderProcessor = playerRenderProcessor
        if normalizedConfiguration.outputMode == .renderer,
           let sampleBufferOutput = SampleBufferAudioOutput(
               format: outputAudioFormat,
               framesRequiredAfterStall: UInt32(rendererContext.framesRequiredAfterRebuffering),
               bufferFrameCount: rendererContext.bufferContext.totalFrameCount,
               render: { frameCount, ioData in
                   renderProcessor.renderOutput(inNumberFrames: frameCount, ioData: ioData)
               },
               renderableAudio: {
                   renderProcessor.renderableAudio()
               }
           )
        {
            self.sampleBufferOutput = sampleBufferOutput
            output = sampleBufferOutput
            playerRenderProcessor.reportsUnderruns = false
        } else {
            if normalizedConfiguration.outputMode == .renderer {
                Logger.error("the sample buffer output can't play \(outputAudioFormat): playing through the RemoteIO output",
                             category: .audioRendering)
            }
            sampleBufferOutput = nil
            output = RemoteIOAudioOutput(renderProcessor: playerRenderProcessor, audioFormat: outputAudioFormat)
        }

        frameFilterProcessor = FrameFilterProcessor(
            mixerNodeProvider: {
                engine.mainMixerNode
            }
        )
        if let sampleBufferOutput {
            // filters get the audio as it is heard
            frameFilterProcessor.heardAudioSource = sampleBufferOutput
        }
        configPlayerContext()
        configOutput()
        configureRateNode()
        setupEngine()
    }

    deinit {
        // The IO thread keeps pulling from the render callback until the hardware is stopped,
        // so stop it before the buffers it renders into are freed.
        output.shutdown()
        audioEngine.stop()
        playerContext.audioPlayingEntry?.close()
        clearQueue()
        rendererContext.clean()
    }

    // MARK: Public

    /// Starts the audio playback for the given URL
    ///
    /// - parameter url: A `URL` specifying the audio context to be played
    public func play(url: URL) {
        play(url: url, headers: [:])
    }

    /// Starts the audio playback for the given URL
    ///
    /// - parameter url: A `URL` specifying the audio context to be played.
    /// - parameter headers: A `Dictionary` specifying any additional headers to be pass to the network request.
    public func play(url: URL, headers: [String: String]) {
        let audioEntry = entryProvider.provideAudioEntry(url: url, headers: headers)
        play(audioEntry: audioEntry)
    }
    
    /// Starts the audio playback for the given URL
    ///
    /// - parameter url: A `URL` specifying the audio context to be played.
    /// - parameter httpMethod: A `String` specifying the HTTP method to use (e.g. "GET", "POST").
    /// - parameter httpBody: A "Data" specifying the HTTP request body, if any.
    /// - parameter headers: A `Dictionary` specifying any additional headers to be pass to the network request.
    public func play(url: URL, httpMethod: String?, httpBody: Data?, headers: [String: String]) {
        let audioEntry = entryProvider.provideAudioEntry(url: url, httpMethod: httpMethod, httpBody: httpBody, headers: headers)
        play(audioEntry: audioEntry)
    }

    /// Starts the audio playback for the supplied stream
    ///
    /// - parameter source: A `CoreAudioStreamSource` that will providing streaming data
    /// - parameter entryId: A `String` that provides a unique id for this item
    /// - parameter format: Unused: the source is decoded to the player's output format, see `AudioPlayerConfiguration.outputSampleRate`
    public func play(source: CoreAudioStreamSource, entryId: String, format _: AVAudioFormat) {
        let audioEntry = AudioEntry(source: source, entryId: AudioEntryId(id: entryId), outputAudioFormat: outputAudioFormat)
        play(audioEntry: audioEntry)
    }

    private func play(audioEntry: AudioEntry) {
        audioEntry.delegate = self

        checkRenderWaitingAndNotifyIfNeeded()
        serializationQueue.sync {
            clearQueue()
            // Reset loop tracking when starting new playback
            loopTracking.write { $0 = LoopTracking() }
            enqueueGeneration += 1
            entriesQueue.enqueue(item: audioEntry, type: .upcoming)
            playerContext.setInternalState(to: .pendingNext)
            do {
                try self.startEngineIfNeeded()
            } catch {
                self.raiseUnexpected(error: .audioSystemError(.engineFailure))
            }
        }

        sourceQueue.async { [weak self] in
            guard let self = self else { return }
            self.processSource()
        }
    }

    public func playNextInQueue() {
        checkRenderWaitingAndNotifyIfNeeded()
        serializationQueue.sync {
            enqueueGeneration += 1
            if entriesQueue.count(for: .upcoming) > 0 {
                playerContext.setInternalState(to: .pendingNext)
            }
            do {
                try self.startEngineIfNeeded()
            } catch {
                self.raiseUnexpected(error: .audioSystemError(.engineFailure))
            }
        }

        sourceQueue.async { [weak self] in
            guard let self = self else { return }
            self.processSource()
        }
    }

    /// Queues the specified URL
    ///
    /// - Parameter url: A `URL` specifying the audio content to be played.
    public func queue(url: URL) {
        queue(url: url, headers: [:])
    }

    /// Queues the specified URLs
    ///
    /// - Parameter url: A `URL` specifying the audio content to be played.
    public func queue(urls: [URL]) {
        queue(urls: urls, headers: [:])
    }

    public func queue(url: URL, after afterUrl: URL) {
        queue(url: url, headers: [:], after: afterUrl)
    }

    /// Queues the specified audio stream
    ///
    /// - parameter source: A `CoreAudioStreamSource` that will providing streaming data
    /// - parameter entryId: A `String` that provides a unique id for this item
    /// - parameter format: Unused: the source is decoded to the player's output format, see `AudioPlayerConfiguration.outputSampleRate`
    public func queue(source: CoreAudioStreamSource, entryId: String, format _: AVAudioFormat) {
        let audioEntry = AudioEntry(source: source, entryId: AudioEntryId(id: entryId), outputAudioFormat: outputAudioFormat)
        queue(audioEntry: audioEntry)
    }

    public func removeFromQueue(url: URL) {
        serializationQueue.sync {
            if let item = entriesQueue.items(type: .upcoming).first(where: { $0.id.id == url.absoluteString }) {
                entriesQueue.remove(item: item, type: .upcoming)

                if playerContext.audioPlayingEntry?.id.id == item.id.id {
                    stop(clearQueue: false)
                }
            } else if let index = renderedAheadIndex(of: url) {
                // already rendered ahead: render again without it
                rerenderQueue(fromRenderedAhead: index) { entries in
                    entries.filter { $0.id.id != url.absoluteString }
                }
            }
        }
        checkRenderWaitingAndNotifyIfNeeded()
        sourceQueue.async { [weak self] in
            self?.processSource()
        }
    }

    /// Queues the specified URL
    ///
    /// - Parameter url: A `URL` specifying the audio content to be played.
    /// - parameter headers: A `Dictionary` specifying any additional headers to be pass to the network request.
    public func queue(url: URL, headers: [String: String], after afterUrl: URL? = nil) {
        let audioEntry = entryProvider.provideAudioEntry(url: url, headers: headers)
        queue(audioEntry: audioEntry, after: afterUrl)
    }

    /// Queues the specified URLs
    ///
    /// - Parameter url: A array of `URL`s specifying the audio content to be played.
    /// - parameter headers: A `Dictionary` specifying any additional headers to be pass to the network request.
    public func queue(urls: [URL], headers: [String: String]) {
        serializationQueue.sync {
            enqueueGeneration += 1
            for url in urls {
                let audioEntry = entryProvider.provideAudioEntry(url: url, headers: headers)
                audioEntry.delegate = self
                entriesQueue.enqueue(item: audioEntry, type: .upcoming)
            }
        }
        checkRenderWaitingAndNotifyIfNeeded()
        sourceQueue.async { [weak self] in
            self?.processSource()
        }
    }

    private func queue(audioEntry: AudioEntry, after afterUrl: URL? = nil) {
        serializationQueue.sync {
            enqueueGeneration += 1
            audioEntry.delegate = self
            if let afterUrl = afterUrl {
                if let afterUrlEntry = entriesQueue.items(type: .upcoming).first(where: { $0.id.id == afterUrl.absoluteString }) {
                    entriesQueue.insert(item: audioEntry, type: .upcoming, after: afterUrlEntry)
                } else if let index = renderedAheadIndex(of: afterUrl), index + 1 < renderedAheadCount() {
                    // after an item rendered ahead: render the following items again, after the new one
                    rerenderQueue(fromRenderedAhead: index + 1) { entries in [audioEntry] + entries }
                }
            } else {
                entriesQueue.enqueue(item: audioEntry, type: .upcoming)
            }
        }
        checkRenderWaitingAndNotifyIfNeeded()
        sourceQueue.async { [weak self] in
            self?.processSource()
        }
    }

    /// Stops the audio playback
    public func stop(clearQueue: Bool = true) {
        guard playerContext.internalState != .stopped else { return }

        // Capture what is being stopped now: the teardown below runs later on `sourceQueue`, and a
        // `play` or `queue` call made in the meantime must not be undone by it.
        let stoppedEntries = serializationQueue.sync { () -> (reading: AudioEntry?, playing: AudioEntry?) in
            stopEngine(reason: .userAction)
            if clearQueue {
                self.clearQueue()
            }
            return playerContext.entriesLock.withLock {
                (playerContext.audioReadingEntry, playerContext.audioPlayingEntry)
            }
        }
        checkRenderWaitingAndNotifyIfNeeded()
        sourceQueue.async { [weak self] in
            guard let self = self else { return }
            if let readingEntry = stoppedEntries.reading {
                readingEntry.delegate = nil
                readingEntry.close()
            }
            if let playingEntry = stoppedEntries.playing {
                self.processFinishPlaying(entry: playingEntry, with: nil, stopReason: .userAction)
            }

            self.playerContext.entriesLock.lock()
            if self.playerContext.audioReadingEntry === stoppedEntries.reading {
                self.playerContext.audioReadingEntry = nil
            }
            if self.playerContext.audioPlayingEntry === stoppedEntries.playing {
                self.playerContext.audioPlayingEntry = nil
            }
            self.playerContext.entriesLock.unlock()

            self.processSource()
        }
    }

    /// Pauses the audio playback
    public func pause() {
        if playerContext.internalState != .paused, playerContext.internalState.contains(.running) {
            stateBeforePaused = playerContext.internalState
            playerContext.setInternalState(to: .paused)
            serializationQueue.sync {
                pauseEngine()
            }
            playerContext.audioPlayingEntry?.suspend()
            sourceQueue.async { [weak self] in
                self?.processSource()
            }
        }
    }

    /// Resumes the audio playback, if previous paused
    public func resume() {
        guard playerContext.internalState == .paused else { return }
        playerContext.setInternalState(to: stateBeforePaused)
        serializationQueue.sync {
            do {
                try startEngine()
            } catch {
                Logger.debug("resuming audio engine failed: \(error.localizedDescription)", category: .generic)
            }
            if let playingEntry = playerContext.audioReadingEntry {
                if playingEntry.seekRequest.requested {
                    rendererContext.resetBuffers()
                }
                playingEntry.resume()
            }
            startPlayer(resetBuffers: false)
        }
        // A seek requested while paused was skipped by processSource; pick it up now.
        sourceQueue.async { [weak self] in
            self?.processSource()
        }
    }

    /// Seeks the audio to the specified time.
    /// - Parameter time: A `Double` value specifying the time of the requested seek in seconds
    public func seek(to time: Double) {
        if sampleBufferOutput != nil {
            serializationQueue.sync { reclaimHeardEntryForSeek() }
        }
        guard let playingEntry = playerContext.audioPlayingEntry else {
            return
        }
        playingEntry.seekRequest.lock.lock()
        let alreadyRequestedToSeek = playingEntry.seekRequest.requested
        playingEntry.seekRequest.requested = true
        playingEntry.seekRequest.time = time
        playingEntry.seekRequest.lock.unlock()

        if !alreadyRequestedToSeek {
            playingEntry.seekRequest.version.write { version in
                version += 1
            }
            playingEntry.suspend()
            checkRenderWaitingAndNotifyIfNeeded()
            sourceQueue.async { [weak self] in
                self?.processSource()
            }
        }
    }

    /// Attaches the given `AVAudioNode` to the engine
    /// - Note: The node will be added after the default rate node
    /// - Parameter node: An instance of `AVAudioNode`
    public func attach(node: AVAudioNode) {
        attach(nodes: [node])
    }

    /// Attaches the given `AVAudioNode`s to the engine
    /// - Note: The nodes will be added after the default rate node
    /// - Parameter node: An array of `AVAudioNode` instances
    public func attach(nodes: [AVAudioNode]) {
        for node in nodes {
            customAttachedNodes.append(node)
        }
        nodes.forEach(audioEngine.attach)

        reattachCustomNodes()
    }

    /// Detaches the given `AVAudioNode` from the engine
    /// - Parameter node: An instance of `AVAudioNode`
    public func detach(node: AVAudioNode) {
        guard customAttachedNodes.contains(node) else {
            return
        }
        customAttachedNodes.removeAll(where: { $0 == node })
        audioEngine.detach(node)
        reattachCustomNodes()
    }

    /// Detaches the given `AVAudioNode`s from the engine
    /// - Parameter node: An array of `AVAudioNode` instances
    public func detachCustomAttachedNodes() {
        for node in customAttachedNodes {
            audioEngine.detach(node)
        }
        attachAndConnectDefaultNodes()
    }

    // MARK: Private

    /// Setups the audio engine with manual rendering mode.
    private func setupEngine() {
        do {
            // audio engine must be stop before enabling manualRendering mode.
            audioEngine.stop()
            playerRenderProcessor.renderBlock = audioEngine.manualRenderingBlock

            try audioEngine.enableManualRenderingMode(.realtime,
                                                      format: outputAudioFormat,
                                                      maximumFrameCount: maxFramesPerSlice)

            let inputBlock = { [playerRenderProcessor] frameCount -> UnsafePointer<AudioBufferList>? in
                playerRenderProcessor.inRender(inNumberFrames: frameCount)
            }

            let success = audioEngine.inputNode.setManualRenderingInputPCMFormat(outputAudioFormat,
                                                                                 inputBlock: inputBlock)
            guard success else {
                assertionFailure("failure setting manual rendering mode")
                return
            }
            attachAndConnectDefaultNodes()

            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            Logger.error("⚠️ error setting up audio engine: \(error.localizedDescription)", category: .generic)
        }
    }

    // Add this new method
    private func configureRateNode() {
        // Set overlap to a lower value for faster transitions (default is 8.0)
        rateNode.overlap = 4.0
        // Ensure pitch is not shifted
        rateNode.pitch = 0
        // Bypass by default since rate starts at 1.0
        rateNode.bypass = true
    }

    /// Creates the underlying output that plays the engine's audio.
    private func configOutput() {
        output.prepare { [weak self] error in
            self?.raiseUnexpected(error: error)
        }
    }

    /// Attaches callbacks to the `playerContext` and `renderProcessor`.
    private func configPlayerContext() {
        playerContext.stateChanged = { [weak self] oldValue, newValue in
            guard let self = self else { return }
            asyncOnMain {
                self.delegate?.audioPlayerStateChanged(player: self, with: newValue, previous: oldValue)
            }
        }

        sampleBufferOutput?.onStall = { [weak self] in
            self?.playerContext.setInternalState(to: .rebuffering) { state in
                state.contains(.running) && state != .paused
            }
        }
        sampleBufferOutput?.onFailure = { [weak self] _ in
            guard let self else { return }
            self.serializationQueue.async {
                self.stopEngine(reason: .error)
                // an existing case: a new one would break exhaustive switches in apps
                self.raiseUnexpected(error: .audioSystemError(.playerStartError))
            }
        }
        sampleBufferOutput?.onResume = { [weak self] in
            self?.playerContext.setInternalState(to: .playing) { state in
                state.contains(.running) && state != .paused
            }
        }

        playerRenderProcessor.audioFinishedPlaying = { [weak self] entry in
            guard let self = self else { return }
            // where the entry ends on the renderer output's timeline
            let position = self.sampleBufferOutput?.positionInCurrentRender(
                offset: self.playerRenderProcessor.finishedEntryFrameOffset
            )
            self.serializationQueue.sync {
                // The playing entry may have changed since this render started (a queue edit, a seek):
                // don't take the next entry off the queue for an entry that no longer plays.
                let (playing, reading) = self.playerContext.entriesLock.withLock {
                    (self.playerContext.audioPlayingEntry, self.playerContext.audioReadingEntry)
                }
                guard entry === playing else {
                    return
                }
                // A seek of the entry, read to its end, is pending: the source pass it queued reads the
                // entry again from the seek time, so it hasn't finished.
                if let entry, entry !== reading, entry.seekRequest.lock.withLock(body: { entry.seekRequest.requested }) {
                    return
                }
                let nextEntry = self.entriesQueue.dequeue(type: .buffering)
                
                if nextEntry == nil {
                    if let entry = entry {
                        self.handleLoopingIfNeeded(for: entry, heardAt: position)
                    }
                } else {
                    self.processFinishPlaying(entry: entry, with: nextEntry, heardAt: position)
                }
            }
            self.sourceQueue.async {
                self.processSource()
            }
        }

        fileStreamProcessor.fileStreamCallback = { [weak self] effect in
            guard let self = self else { return }
            switch effect {
            case .processSource:
                self.sourceQueue.async {
                    self.processSource()
                }
            case let .raiseError(error):
                self.raiseUnexpected(error: error)
            }
        }
    }

    /// Attaches and connect nodes to the `AudioEngine`.
    private func attachAndConnectDefaultNodes() {
        audioEngine.attach(rateNode)

        audioEngine.connect(audioEngine.inputNode, to: rateNode, format: nil)
        audioEngine.connect(rateNode, to: audioEngine.mainMixerNode, format: nil)
    }

    private func reattachCustomNodes() {
        audioEngine.connect(audioEngine.inputNode, to: rateNode, format: nil)

        if !customAttachedNodes.isEmpty {
            if let first = customAttachedNodes.first {
                audioEngine.connect(rateNode, to: first, format: nil)
            }
            for index in 0 ..< customAttachedNodes.count - 1 {
                let current = customAttachedNodes[index]
                let next = customAttachedNodes[index + 1]
                let format = current.inputFormat(forBus: 0)
                audioEngine.connect(current, to: next, format: format)
            }
            if let last = customAttachedNodes.last {
                audioEngine.connect(last, to: audioEngine.mainMixerNode, format: nil)
            }
        } else {
            audioEngine.connect(rateNode, to: audioEngine.mainMixerNode, format: nil)
        }
    }

    /// Starts the engine, if not already running.
    ///
    /// - Throws: An `Error` when failed to start the engine.
    private func startEngineIfNeeded() throws {
        guard !audioEngine.isRunning else {
            Logger.debug("engine already running 🛵", category: .generic)
            return
        }
        try startEngine()
    }

    /// Force starts the engine
    ///
    /// - Throws: An `Error` when failed to start the engine.
    private func startEngine() throws {
        try audioEngine.start()
        Logger.debug("engine started 🛵", category: .generic)
    }

    /// Pauses the audio engine and stops the player's hardware
    private func pauseEngine() {
        guard isEngineRunning else { return }
        if sampleBufferOutput != nil {
            // Pausing the output is enough. Resetting the engine here would race a render.
            output.pause()
            Logger.debug("output paused ⏸", category: .generic)
            return
        }
        audioEngine.reset()
        audioEngine.pause()
        output.pause()
        Logger.debug("engine paused ⏸", category: .generic)
    }

    /// Stops the audio engine and the player's hardware
    ///
    /// - parameter reason: A value of `AudioPlayerStopReason` indicating the reason the engine stopped.
    private func stopEngine(reason: AudioPlayerStopReason) {
        playerContext.entriesLock.withLock {
            isFinishingQueue = false
            heardTransitions.removeAll()
            settleUnheardFinishReports(with: reason)
        }
        if sampleBufferOutput == nil {
            audioEngine.stop()
        }
        // (the renderer output keeps the engine running, see `pauseEngine`)
        output.stop()
        rendererContext.resetBuffers()
        playerContext.setInternalState(to: .stopped)
        playerContext.stopReason.write { $0 = reason }
        Logger.debug("engine stopped 🛑", category: .generic)
    }

    /// Starts the audio player, resetting the buffers if requested
    ///
    /// - parameter resetBuffers: A `Bool` value indicating if the buffers should be reset, prior starting the player.
    private func startPlayer(resetBuffers: Bool) {
        if resetBuffers {
            rendererContext.resetBuffers()
        }
        do {
            try startEngineIfNeeded()
            try output.start()
        } catch {
            stopEngine(reason: .error)
            raiseUnexpected(error: .audioSystemError(.playerStartError))
        }
    }

    /// Processing the `playerContext` state to ensure correct behavior of playing/stop/seek
    private func processSource() {
        dispatchPrecondition(condition: .onQueue(sourceQueue))

        guard playerContext.internalState != .paused else { return }

        let snapshot = playerContext.entriesLock.withLock {
            (reading: playerContext.audioReadingEntry, playing: playerContext.audioPlayingEntry)
        }

        // The state is checked and the entry taken under the serialization queue, where `play` queues
        // its item and sets `.pendingNext`: a `stop` and `play` in between keep their item and state.
        // This runs for every chunk of data, so the queue is only entered when an item is pending; a
        // `play` right after the first check queues a source pass of its own.
        var pending: (entry: AudioEntry?, generation: Int)?
        if playerContext.internalState == .pendingNext {
            pending = serializationQueue.sync {
                guard playerContext.internalState == .pendingNext else { return nil }
                playerContext.setInternalState(to: .waitingForData)
                return (entriesQueue.dequeue(type: .upcoming), enqueueGeneration)
            }
        }

        if let pending {
            setCurrentReading(entry: pending.entry, startPlaying: true, clearingQueueUnlessAddedSince: pending.generation)
            rendererContext.resetBuffers()
        } else if let playingEntry = snapshot.playing,
                  playingEntry.seekRequest.requested,
                  playingEntry != snapshot.reading
        {
            let generation: Int? = serializationQueue.sync {
                guard playerContext.internalState != .pendingNext else { return nil }
                // the entry finished playing before the seek was seen: nothing is left to seek in
                guard playerContext.entriesLock.withLock(body: { playerContext.audioPlayingEntry }) === playingEntry else {
                    return nil
                }
                return enqueueGeneration
            }
            // a `play` since the check above: the source pass it queued starts its item; or the entry
            // finished meanwhile
            guard let generation else { return }
            playingEntry.audioStreamState.processedDataFormat = false
            playingEntry.reset()
            if let readingEntry = snapshot.reading {
                readingEntry.delegate = nil
                readingEntry.close()
            }
            if configuration.flushQueueOnSeek {
                // not over a `.pendingNext` a `play` set meanwhile: the source pass it queued starts its item
                playerContext.setInternalState(to: .waitingForDataAfterSeek) { $0 != .pendingNext }
                setCurrentReading(entry: playingEntry, startPlaying: true, clearingQueueUnlessAddedSince: generation)
            } else {
                entriesQueue.requeueBufferingEntries { audioEntry in
                    audioEntry.reset()
                }
                playerContext.setInternalState(to: .waitingForDataAfterSeek) { $0 != .pendingNext }
                setCurrentReading(entry: playingEntry, startPlaying: true, clearingQueueUnlessAddedSince: nil)
            }

        } else if snapshot.reading == nil {
            enum Next { case entry(AudioEntry?), pendingMeanwhile, empty }
            let shouldStartPlaying = snapshot.playing == nil
            let next: Next = serializationQueue.sync {
                // a `play` since the check above: the source pass it queued starts its item
                guard playerContext.internalState != .pendingNext else { return .pendingMeanwhile }
                guard entriesQueue.count(for: .upcoming) > 0 else { return .empty }
                // (renderer output: reading the next item while one plays isn't buffering, and the
                // output may not render, which would end that state, for a while)
                if shouldStartPlaying || sampleBufferOutput == nil {
                    playerContext.setInternalState(to: .waitingForData)
                }
                return .entry(entriesQueue.dequeue(type: .upcoming))
            }
            if case let .entry(entry) = next {
                // queued while the end of the queue is still heard: play it after
                let continuesQueueEnd = shouldStartPlaying && continueFinishingQueue()
                setCurrentReading(entry: entry,
                                  startPlaying: shouldStartPlaying,
                                  clearingQueueUnlessAddedSince: nil,
                                  discardUnheardAudio: !continuesQueueEnd)
            } else if case .empty = next, snapshot.playing == nil {
                if playerContext.internalState != .stopped {
                    finishQueue()
                }
            }
        }

        if let playingEntry = snapshot.playing,
           playingEntry.audioStreamState.processedDataFormat,
           playingEntry.calculatedBitrate() > 0.0
        {
            let currSeekVersion = playingEntry.seekRequest.version.value
            playingEntry.seekRequest.lock.lock()
            let originalSeekToTimeRequested = playingEntry.seekRequest.requested
            playingEntry.seekRequest.lock.unlock()

            if originalSeekToTimeRequested, playerContext.audioReadingEntry === playingEntry {
                processSeekTime()

                let version = playingEntry.seekRequest.version.value
                if currSeekVersion == version {
                    playingEntry.seekRequest.lock.lock()
                    playingEntry.seekRequest.requested = false
                    playingEntry.seekRequest.lock.unlock()
                }
            }
        }
    }

    private func processSeekTime() {
        assert(playerContext.audioReadingEntry === playerContext.audioPlayingEntry,
               "reading and playing entry must be the same")
        fileStreamProcessor.processSeek()
        // drop the audio of the old position
        discardUnheardAudio()
    }

    /// - parameter generation: When set, the queue is cleared, unless items were added since
    ///   `enqueueGeneration` had this value: a `play` after `entry` was chosen keeps its item.
    /// - parameter discardUnheardAudio: Drop audio not heard yet when starting (renderer output).
    ///   `false` plays `entry` after it.
    private func setCurrentReading(entry: AudioEntry?, startPlaying: Bool, clearingQueueUnlessAddedSince generation: Int?,
                                   discardUnheardAudio shouldDiscardUnheardAudio: Bool = true)
    {
        guard let entry = entry else { return }
        Logger.debug("Setting current reading entry to: \(entry.debugDescription)", category: .generic)
        if startPlaying {
            rendererContext.fillSilenceAudioBuffer()
            if shouldDiscardUnheardAudio {
                // new item or seek: drop audio not heard yet
                discardUnheardAudio()
            }
        }

        fileStreamProcessor.closeFileStreamIfNeeded()

        if let readingEntry = playerContext.audioReadingEntry {
            readingEntry.delegate = nil
            readingEntry.close()
        }

        entry.delegate = self
        entry.seek(at: 0)
        playerContext.entriesLock.lock()
        playerContext.audioReadingEntry = entry
        playerContext.entriesLock.unlock()

        if startPlaying {
            if let generation {
                // checked and cleared in one step under the serialization queue, where `play` adds its item
                serializationQueue.sync {
                    if enqueueGeneration == generation {
                        clearQueue()
                    }
                }
            }
            processFinishPlaying(entry: playerContext.audioPlayingEntry, with: entry)
            startPlayer(resetBuffers: true)
        } else {
            entriesQueue.enqueue(item: entry, type: .buffering)
        }
    }

    /// - parameter stopReason: The reason reported to the delegate for `entry`. When `nil`, the player's
    /// `stopReason` at the time the delegate is called is used.
    /// - parameter heardAt: Renderer output only: where the change is heard. `nil` is the end of the rendered audio.
    private func processFinishPlaying(entry: AudioEntry?, with nextEntry: AudioEntry?, stopReason: AudioPlayerStopReason? = nil,
                                      heardAt position: SampleBufferAudioOutput.TimelinePosition? = nil)
    {
        let playingEntry = playerContext.entriesLock.withLock { playerContext.audioPlayingEntry }
        guard entry == playingEntry else { 
            return 
        }

        let isPlayingSameItemProbablySeek = playerContext.audioPlayingEntry === nextEntry

        if let nextEntry = nextEntry {
            if !isPlayingSameItemProbablySeek {
                nextEntry.lock.withLock {
                    nextEntry.seekTime = 0
                }
                nextEntry.seekRequest.lock.withLock {
                    nextEntry.seekRequest.requested = false
                }
            }
            
            // Track entries as they transition (NOT for .all mode - handled separately to preserve order)
            if let entry = entry, !isPlayingSameItemProbablySeek, let url = URL(string: entry.id.id) {
                if case .all = loopMode {
                    // Skip tracking for .all mode - it's handled in handleLoopingIfNeeded to preserve order
                } else {
                    loopTracking.write { $0.record(url, request: entry.request) }
                }
            }
            
            playerContext.entriesLock.lock()
            recordHeardTransition(from: entry, isSeek: isPlayingSameItemProbablySeek, at: position)
            playerContext.audioPlayingEntry = nextEntry
            let playingQueueEntryId = playerContext.audioPlayingEntry?.id ?? AudioEntryId(id: "")
            playerContext.entriesLock.unlock()

            if let entry = entry, !isPlayingSameItemProbablySeek {
                let entryId = entry.id
                let progress = entry.progress
                let duration = entry.duration()
                let report = makeFinishReport(stopReason: stopReason)
                notifyWhenHeard(at: position) { [weak self] in
                    guard let self else { return }
                    self.forgetFinishReport(report)
                    self.delegate?.audioPlayerDidFinishPlaying(
                        player: self,
                        entryId: entryId,
                        stopReason: report.stopReason ?? self.stopReason,
                        progress: progress,
                        duration: duration
                    )
                }
            }
            if !isPlayingSameItemProbablySeek {
                // not over a `.pendingNext` a `play` set meanwhile: its item must still start
                playerContext.setInternalState(to: .waitingForData) { $0 != .pendingNext }
                
                // For .all mode, track the STARTING entry to preserve queue order
                if case .all = loopMode, let url = URL(string: nextEntry.id.id) {
                    loopTracking.write { $0.record(url, request: nextEntry.request) }
                }

                notifyWhenHeard(at: position, startsAtPosition: true) { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.audioPlayerDidStartPlaying(player: self, with: playingQueueEntryId)
                }
            }
        } else {
            // Track the LAST entry (NOT for .all mode - handled in handleLoopingIfNeeded to preserve order)
            if let entry = entry, !isPlayingSameItemProbablySeek, let url = URL(string: entry.id.id) {
                if case .all = loopMode {
                    // Skip tracking for .all mode - it's handled in handleLoopingIfNeeded to preserve order
                } else {
                    loopTracking.write { $0.record(url, request: entry.request) }
                }
            }
            
            playerContext.entriesLock.lock()
            recordHeardTransition(from: entry, isSeek: isPlayingSameItemProbablySeek, at: position)
            playerContext.audioPlayingEntry = nil
            playerContext.entriesLock.unlock()
            if let entry = entry, !isPlayingSameItemProbablySeek {
                let entryId = entry.id
                let progress = entry.progress
                let duration = entry.duration()
                let report = makeFinishReport(stopReason: stopReason)

                sourceQueue.async { [weak self] in
                    guard let self else { return }
                    self.processSource()
                    self.notifyWhenHeard(at: position) {
                        self.forgetFinishReport(report)
                        self.delegate?.audioPlayerDidFinishPlaying(
                            player: self,
                            entryId: entryId,
                            stopReason: report.stopReason ?? self.stopReason,
                            progress: progress,
                            duration: duration
                        )
                    }
                }
            }
        }
        sourceQueue.async { [weak self] in
            self?.processSource()
        }
        checkRenderWaitingAndNotifyIfNeeded()
    }

    /// Renderer output only: records that `entry` is heard until `position`. Call with `playerContext.entriesLock` held.
    private func recordHeardTransition(from entry: AudioEntry?, isSeek: Bool,
                                       at position: SampleBufferAudioOutput.TimelinePosition?)
    {
        guard let sampleBufferOutput, let entry, !isSeek else { return }
        heardTransitions.append(HeardTransition(previous: entry,
                                                previousProgress: entry.progress,
                                                frame: sampleBufferOutput.currentFrame(of: position)))
    }

    /// The first item change not heard yet (its `previous` is the item heard). Drops heard ones.
    /// Call with `playerContext.entriesLock` held.
    private func firstUnheardTransition() -> HeardTransition? {
        guard let sampleBufferOutput, !heardTransitions.isEmpty else { return nil }
        let heardFrame = sampleBufferOutput.currentFrame
        let heard = heardTransitions.prefix { $0.frame <= heardFrame }.count
        heardTransitions.removeFirst(heard)
        return heardTransitions.first
    }

    /// Calls `block` on the main queue once `position` is heard (renderer), or right away (RemoteIO).
    private func notifyWhenHeard(at position: SampleBufferAudioOutput.TimelinePosition?, startsAtPosition: Bool = false,
                                 _ block: @escaping () -> Void)
    {
        if let sampleBufferOutput {
            sampleBufferOutput.notifyWhenHeard(at: position, startsAtPosition: startsAtPosition, block)
        } else {
            output.notifyWhenHeard(block)
        }
    }

    /// A finish report. With the renderer output its stop reason stays open until the end is heard or dropped.
    private func makeFinishReport(stopReason: AudioPlayerStopReason?) -> FinishReport {
        let report = FinishReport(stopReason: stopReason)
        if sampleBufferOutput != nil, stopReason == nil {
            playerContext.entriesLock.withLock { unheardFinishReports.append(report) }
        }
        return report
    }

    private func forgetFinishReport(_ report: FinishReport) {
        guard sampleBufferOutput != nil else { return }
        playerContext.entriesLock.withLock { unheardFinishReports.removeAll { $0 === report } }
    }

    /// Call with `playerContext.entriesLock` held.
    private func settleUnheardFinishReports(with stopReason: AudioPlayerStopReason) {
        unheardFinishReports.forEach { $0.stopReason = $0.stopReason ?? stopReason }
        unheardFinishReports.removeAll()
    }

    /// Drops the audio rendered but not heard yet (seek, new item).
    private func discardUnheardAudio() {
        guard sampleBufferOutput != nil else { return }
        let stopReason = playerContext.stopReason.value
        playerContext.entriesLock.withLock {
            heardTransitions.removeAll()
            isFinishingQueue = false
            settleUnheardFinishReports(with: stopReason)
        }
        output.flush()
    }

    /// The queue has nothing more to play. With the renderer output, the player stops (`.eof`) once
    /// the end is heard.
    private func finishQueue() {
        guard let sampleBufferOutput else {
            stopEngine(reason: .eof)
            return
        }
        let token: Int? = playerContext.entriesLock.withLock {
            guard !isFinishingQueue else { return nil }
            isFinishingQueue = true
            finishQueueToken += 1
            return finishQueueToken
        }
        guard let token else { return }
        sampleBufferOutput.endOfStream()
        // on the output queue, so the stop comes before the item callbacks (as with RemoteIO)
        sampleBufferOutput.notifyWhenHeard(at: nil, onOutputQueue: true) { [weak self] in
            guard let self else { return }
            self.serializationQueue.sync {
                let stillFinishing = self.playerContext.entriesLock.withLock {
                    self.isFinishingQueue && self.finishQueueToken == token
                }
                guard stillFinishing, self.playerContext.internalState != .stopped else { return }
                self.stopEngine(reason: .eof)
            }
        }
    }

    /// Renderer output only: an item was queued while the queue's end is still heard, so keep playing.
    /// Returns `true` if the queue was finishing.
    private func continueFinishingQueue() -> Bool {
        guard let sampleBufferOutput else { return false }
        let wasFinishing = playerContext.entriesLock.withLock { () -> Bool in
            guard isFinishingQueue else { return false }
            isFinishingQueue = false
            // the previous item played to its end
            settleUnheardFinishReports(with: .eof)
            return true
        }
        if wasFinishing {
            sampleBufferOutput.continueStream()
        }
        return wasFinishing
    }

    /// Renderer output only: items rendered after the one heard, with where each starts.
    /// Call with `playerContext.entriesLock` held.
    private func itemsRenderedAhead() -> [(entry: AudioEntry, start: Int64)] {
        guard firstUnheardTransition() != nil else { return [] }
        return heardTransitions.indices.compactMap { index in
            let entry = index + 1 < heardTransitions.count
                ? heardTransitions[index + 1].previous
                : playerContext.audioPlayingEntry
            return entry.map { ($0, heardTransitions[index].frame) }
        }
    }

    private func renderedAheadIndex(of url: URL) -> Int? {
        guard sampleBufferOutput != nil else { return nil }
        return playerContext.entriesLock.withLock {
            itemsRenderedAhead().firstIndex { $0.entry.id.id == url.absoluteString }
        }
    }

    private func renderedAheadCount() -> Int {
        playerContext.entriesLock.withLock { itemsRenderedAhead().count }
    }

    /// Renderer output only: renders the items ahead again from the `index`th, in `reorder`'s order
    /// (e.g. one removed or inserted). The item heard plays on. Call on `serializationQueue`.
    private func rerenderQueue(fromRenderedAhead index: Int, reorder: @escaping ([AudioEntry]) -> [AudioEntry]) {
        guard let sampleBufferOutput else { return }
        let plan = playerContext.entriesLock.withLock { () -> (start: Int64, entries: [AudioEntry])? in
            let ahead = itemsRenderedAhead()
            guard ahead.indices.contains(index) else { return nil }
            // the item before ends at `start`; the queue continues from there
            heardTransitions = Array(heardTransitions.prefix(index + 1))
            playerContext.audioPlayingEntry = nil
            isFinishingQueue = true
            finishQueueToken += 1
            return (ahead[index].start, reorder(ahead[index...].map(\.entry)))
        }
        guard let plan else { return }
        Logger.debug("rendering the queue again from \(plan.start)", category: .generic)
        sampleBufferOutput.truncate(from: plan.start) { [weak self] truncated in
            self?.sourceQueue.async {
                guard let self else { return }
                if !truncated {
                    // already heard: start the first item over
                    self.playerContext.entriesLock.withLock {
                        self.heardTransitions.removeAll()
                        self.isFinishingQueue = false
                    }
                }
                if let reading = self.playerContext.audioReadingEntry {
                    reading.delegate = nil
                    reading.close()
                    self.playerContext.entriesLock.withLock { self.playerContext.audioReadingEntry = nil }
                }
                let buffering = self.entriesQueue.items(type: .buffering)
                self.entriesQueue.removeAll(for: .buffering)
                let requeued = plan.entries + buffering.reversed() // front first
                requeued.forEach { entry in
                    entry.audioStreamState.processedDataFormat = false
                    entry.reset()
                }
                self.entriesQueue.skip(items: requeued.reversed(), type: .upcoming)
                self.processSource()
            }
        }
    }

    /// Renderer output only: the item heard may have finished rendering. To seek in it, make it the
    /// playing item again and requeue the items rendered after it.
    private func reclaimHeardEntryForSeek() {
        guard let sampleBufferOutput else { return }
        let reclaimed = playerContext.entriesLock.withLock { () -> (heard: AudioEntry, renderedAfter: [AudioEntry])? in
            guard let transition = firstUnheardTransition() else { return nil }
            // items rendered after the heard one, in order
            let renderedAfter = heardTransitions.dropFirst().map(\.previous)
                + [playerContext.audioPlayingEntry].compactMap { $0 }
            heardTransitions.removeAll()
            isFinishingQueue = false
            // their item changes won't be heard: drop the callbacks
            unheardFinishReports.removeAll()
            playerContext.audioPlayingEntry = transition.previous
            return (transition.previous, renderedAfter)
        }
        guard let reclaimed else { return }
        Logger.debug("seeking in \(reclaimed.heard.debugDescription), which finished rendering", category: .generic)
        // drop the audio and callbacks after the heard item
        sampleBufferOutput.flush(deliveringPendingEvents: false)

        // requeue them in order; the seek in `processSource` resets them on `sourceQueue`
        for entry in reclaimed.renderedAfter.reversed() {
            entriesQueue.skip(item: entry, type: .buffering)
        }
    }

    /// Clears pending queues and informs the delegate
    private func clearQueue() {
        let pendingItems = entriesQueue.pendingEntriesId()
        entriesQueue.removeAll()
        loopTracking.write { $0 = LoopTracking() }
        if !pendingItems.isEmpty {
            asyncOnMain { [weak self] in
                guard let self = self else { return }
                self.delegate?.audioPlayerDidCancel(player: self, queuedItems: pendingItems)
            }
        }
    }

    /// Signals the packet process
    private func checkRenderWaitingAndNotifyIfNeeded() {
        if rendererContext.waiting.value {
            rendererContext.packetsSemaphore.signal()
        }
    }

    private func raiseUnexpected(error: AudioPlayerError) {
        playerContext.setInternalState(to: .error)
        asyncOnMain { [weak self] in
            guard let self = self else { return }
            self.delegate?.audioPlayerUnexpectedError(player: self, error: error)
        }
        Logger.error("Error: \(error.localizedDescription)", category: .generic)
    }
    
    /// Handles looping based on the current loop mode
    /// - Parameter entry: The audio entry that just finished playing
    ///
    /// Call on `serializationQueue`: the loop iteration is read and then incremented in separate
    /// steps, which `loopTracking`'s lock alone doesn't make atomic.
    private func handleLoopingIfNeeded(for entry: AudioEntry, heardAt position: SampleBufferAudioOutput.TimelinePosition?) {
        // For .all mode, track the last entry before checking if we should loop
        // This ensures the complete queue is captured for re-queueing
        if case .all = loopMode, let url = URL(string: entry.id.id) {
            loopTracking.write { $0.record(url, request: entry.request) }
        }
        
        switch loopMode {
        case .off:
            processFinishPlaying(entry: entry, with: nil, heardAt: position)
            
        case .single(let times):
            // Check if we've reached the loop count limit
            if let maxLoops = times, maxLoops > 0, loopTracking.value.iteration >= maxLoops {
                processFinishPlaying(entry: entry, with: nil, heardAt: position)
                return
            }

            guard let url = URL(string: entry.id.id) else {
                processFinishPlaying(entry: entry, with: nil, heardAt: position)
                return
            }
            
            // Increment loop iteration
            loopTracking.write { $0.iteration += 1 }
            
            // Re-create the entry and enqueue for playback
            let newEntry = provideLoopedEntry(url: url, request: entry.request)
            newEntry.delegate = self
            entriesQueue.enqueue(item: newEntry, type: .upcoming)
            
        case .all(let times):
            // Check if we're at the end of all entries (nothing in queue)
            if entriesQueue.count(for: .upcoming) == 0 && entriesQueue.count(for: .buffering) == 0 {
                // Check if we've reached the loop count limit
                if let maxLoops = times, maxLoops > 0, loopTracking.value.iteration >= maxLoops {
                    processFinishPlaying(entry: entry, with: nil, heardAt: position)
                    return
                }
                
                // Increment loop iteration
                loopTracking.write { $0.iteration += 1 }

                // Take the played entries to re-queue, clearing them BEFORE re-queueing to prevent
                // duplicate tracking
                var entriesToRequeue: [LoopEntryInfo] = []
                loopTracking.write {
                    entriesToRequeue = $0.played
                    $0.played.removeAll()
                }
                
                // Re-create all played entries and enqueue as upcoming
                for entryInfo in entriesToRequeue {
                    let newEntry = provideLoopedEntry(url: entryInfo.url, request: entryInfo.request)
                    newEntry.delegate = self
                    entriesQueue.enqueue(item: newEntry, type: .upcoming)
                }
            }
        }
    }

    /// Re-creates an entry that loops, with the request details of the original
    private func provideLoopedEntry(url: URL, request: AudioEntryRequest) -> AudioEntry {
        entryProvider.provideAudioEntry(url: url, httpMethod: request.httpMethod, httpBody: request.httpBody, headers: request.headers)
    }
}

extension AudioPlayer: AudioStreamSourceDelegate {
    public func dataAvailable(source: CoreAudioStreamSource, data: Data) {
        guard let readingEntry = playerContext.audioReadingEntry, readingEntry.has(same: source) else {
            return
        }

        if !fileStreamProcessor.isFileStreamOpen {
            let openFileStreamStatus = fileStreamProcessor.openFileStream(with: source.audioFileHint)
            guard openFileStreamStatus == noErr else {
                let streamError = AudioFileStreamError(status: openFileStreamStatus)
                raiseUnexpected(error: .audioSystemError(.fileStreamError(streamError)))
                return
            }
        }

        if fileStreamProcessor.isFileStreamOpen {
            let streamBytesStatus = fileStreamProcessor.parseFileStreamBytes(data: data)
            guard streamBytesStatus == noErr else {
                if let playingEntry = playerContext.audioPlayingEntry, playingEntry.has(same: source) {
                    let streamBytesError = AudioFileStreamError(status: streamBytesStatus)
                    raiseUnexpected(error: .streamParseBytesFailure(streamBytesError))
                }
                return
            }

            if playerContext.audioReadingEntry == nil {
                source.close()
            }
        }
    }

    public func errorOccurred(source: CoreAudioStreamSource, error: Error) {
        guard let entry = playerContext.audioReadingEntry, entry.has(same: source) else { return }
        raiseUnexpected(error: .networkError(.failure(error)))
    }

    public func endOfFileOccurred(source: CoreAudioStreamSource) {
        let hasSameSource = playerContext.audioReadingEntry?.has(same: source) ?? false
        guard playerContext.audioReadingEntry == nil || hasSameSource else {
            source.delegate = nil
            source.close()
            return
        }
        let queuedItemId = playerContext.audioReadingEntry?.id
        asyncOnMain { [weak self] in
            guard let self = self else { return }
            guard let itemId = queuedItemId else { return }
            self.delegate?.audioPlayerDidFinishBuffering(player: self, with: itemId)
        }

        guard let readingEntry = playerContext.audioReadingEntry else {
            source.delegate = nil
            source.close()
            return
        }

        // Deliver the last packets (FLAC finds packet boundaries by sync words, so the final one waits
        // for the flush) and the frames the converter still holds, before the last frame is marked
        fileStreamProcessor.finishStream()

        readingEntry.lock.lock()
        readingEntry.framesState.lastFrameQueued = readingEntry.framesState.queued
        readingEntry.lock.unlock()

        readingEntry.delegate = nil
        readingEntry.close()

        playerContext.entriesLock.lock()
        playerContext.audioReadingEntry = nil
        playerContext.entriesLock.unlock()

        sourceQueue.async { [weak self] in
            guard let self = self else { return }
            self.processSource()
        }
    }

    public func metadataReceived(data: [String: String]) {
        output.notifyWhenHeard { [weak self] in
            guard let self = self else { return }
            self.delegate?.audioPlayerDidReadMetadata(player: self, metadata: data)
        }
    }
}
