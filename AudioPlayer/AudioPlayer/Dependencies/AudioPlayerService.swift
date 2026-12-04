//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AudioStreaming
import AVFoundation

final class AudioPlayerService {
    private(set) var player: AudioPlayer
    private var audioSystemResetObserver: Any?

    var duration: Double { player.duration }
    var progress: Double { player.progress }
    var isSeekable: Bool { player.isSeekable }
    var isEngineRunning: Bool { player.isEngineRunning }
    var state: AudioPlayerState { player.state }
    var stopReason: AudioPlayerStopReason { player.stopReason }

    var isMuted: Bool {
        get { player.muted }
        set { player.muted = newValue }
    }

    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }

    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }

    var loopMode: AudioPlayerLoopMode {
        get { player.loopMode }
        set { player.loopMode = newValue }
    }

    let statusChangedNotifier = Notifier<AudioPlayerState>()
    let metadataReceivedNotifier = Notifier<[String: String]>()
    let playingStartedStopped = Notifier<(started: Bool, AudioEntryId, AudioPlayerStopReason?)>()
    let errorNotifier = Notifier<AudioPlayerError>()

    /// Nodes attached by the app (e.g. the equalizer), re-attached whenever the player is recreated
    private var attachedNodes: [AVAudioNode] = []
    /// Frame filters (the tap on the main mixer) added by the app, re-added whenever the player is recreated
    private var frameFilters: [FilterEntry] = []
    private let audioPlayerProvider: () -> AudioPlayer
    /// Audio session calls can block for a while: they run here, in order, instead of on the main thread
    private let sessionQueue = DispatchQueue(label: "audio.session", qos: .userInitiated)

    init(audioPlayerProvider: @escaping () -> AudioPlayer, preferredIOBufferDuration: Double = 0.1) {
        self.audioPlayerProvider = audioPlayerProvider
        player = audioPlayerProvider()
        player.delegate = self

        configureAudioSession(preferredIOBufferDuration: preferredIOBufferDuration)
        registerSessionEvents()
    }

    func play(url: URL) {
        activateAudioSession()
        player.play(url: url)
    }

    func play(source: CoreAudioStreamSource, entryId: String, format: AVAudioFormat) {
        activateAudioSession()
        player.play(source: source, entryId: entryId, format: format)
    }

    func queue(urls: [URL]) {
        activateAudioSession()
        player.queue(urls: urls)
    }

    func removeFromQueue(url: URL) {
        player.removeFromQueue(url: url)
    }

    func playNextInQueue() {
        player.playNextInQueue()
    }

    func stop() {
        player.stop()
        deactivateAudioSession()
    }

    func pause() {
        player.pause()
    }

    func resume() {
        player.resume()
    }

    func seek(to time: Double) {
        player.seek(to: time)
    }

    func add(_ node: AVAudioNode) {
        guard !attachedNodes.contains(node) else { return }
        attachedNodes.append(node)
        player.attach(node: node)
    }

    func remove(_ node: AVAudioNode) {
        attachedNodes.removeAll { $0 == node }
        player.detach(node: node)
    }

    /// Adds a frame filter, called with every buffer the main mixer renders, off the main thread.
    /// The player installs a single tap on its main mixer for all the filters.
    func add(filter: FilterEntry) {
        guard !frameFilters.contains(filter) else { return }
        frameFilters.append(filter)
        player.frameFiltering.add(entry: filter)
    }

    func removeFilter(named name: String) {
        frameFilters.removeAll { $0.name == name }
        player.frameFiltering.remove(entry: name)
    }

    /// The format of the buffers passed to the frame filters
    var mixerOutputFormat: AVAudioFormat {
        player.mainMixerNode.outputFormat(forBus: 0)
    }

    /// Replaces the player with a new one from the provider, e.g. to apply a new configuration.
    /// Volume, mute, rate, loop mode and the attached nodes carry over. Playback stops.
    func reloadPlayer() {
        let volume = player.volume
        let muted = player.muted
        let rate = player.rate
        let loopMode = player.loopMode

        player.delegate = nil
        player.stop()
        attachedNodes.forEach { player.detach(node: $0) }
        player.frameFiltering.removeAll()

        player = audioPlayerProvider()
        player.delegate = self
        player.volume = volume
        player.muted = muted
        player.rate = rate
        player.loopMode = loopMode
        player.attach(nodes: attachedNodes)
        frameFilters.forEach { player.frameFiltering.add(entry: $0) }
        deactivateAudioSession()
        // the old player's delegate was removed before it stopped: report the new state
        let state = player.state
        Task { await statusChangedNotifier.send(state) }
    }

    func setPreferredIOBufferDuration(_ duration: Double) {
#if os(iOS)
        sessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setPreferredIOBufferDuration(duration)
            } catch {
                print("Couldn't set the preferred IO buffer duration: \(error.localizedDescription)")
            }
        }
#endif
    }

    private func registerSessionEvents() {
        // Note that a real app might need to observe other AVAudioSession notifications as well
#if os(iOS)
        audioSystemResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [unowned self] _ in
            self.configureAudioSession()
            if self.player.outputMode == .renderer, self.player.state != .error {
                // the renderer output recovers by itself and keeps playing
                self.activateAudioSession()
            } else {
                self.reloadPlayer()
            }
        }
#endif
    }

    /// - parameter preferredIOBufferDuration: `nil` keeps the current one
    private func configureAudioSession(preferredIOBufferDuration: Double? = nil) {
#if os(iOS)
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                try session.setPreferredIOBufferDuration(preferredIOBufferDuration ?? session.preferredIOBufferDuration)
            } catch let error as NSError {
                print("Couldn't setup audio session category to Playback \(error.localizedDescription)")
            }
        }
#endif
    }

    private func activateAudioSession() {
#if os(iOS)
        sessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(true, options: [])
            } catch let error as NSError {
                print("Couldn't set audio session to active: \(error.localizedDescription)")
            }
        }
#endif
    }

    private func deactivateAudioSession() {
#if os(iOS)
        sessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch let error as NSError {
                print("Couldn't deactivate audio session: \(error.localizedDescription)")
            }
        }
#endif
    }
}

extension AudioPlayerService: AudioPlayerDelegate {
    func audioPlayerDidStartPlaying(player _: AudioPlayer, with id: AudioEntryId) {
        Task { await playingStartedStopped.send((true, id, nil)) }
    }

    func audioPlayerDidFinishBuffering(player _: AudioPlayer, with _: AudioEntryId) {}

    func audioPlayerStateChanged(player _: AudioPlayer, with newState: AudioPlayerState, previous _: AudioPlayerState) {
        Task { await statusChangedNotifier.send(newState) }
    }

    func audioPlayerDidFinishPlaying(player _: AudioPlayer,
                                     entryId id: AudioEntryId,
                                     stopReason reason: AudioPlayerStopReason,
                                     progress _: Double,
                                     duration _: Double)
    {
        Task { await playingStartedStopped.send((false, id, reason)) }
    }

    func audioPlayerUnexpectedError(player _: AudioPlayer, error: AudioPlayerError) {
        Task { await errorNotifier.send(error) }
    }

    func audioPlayerDidCancel(player _: AudioPlayer, queuedItems _: [AudioEntryId]) {}

    func audioPlayerDidReadMetadata(player _: AudioPlayer, metadata: [String: String]) {
        Task { await metadataReceivedNotifier.send(metadata) }
    }
}
