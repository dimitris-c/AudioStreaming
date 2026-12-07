//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AudioStreaming
import AVFoundation
import Foundation

struct AudioPlaylist: Equatable, Identifiable {
    var id: String { title }
    let title: String
    var tracks: [AudioTrack]
}

enum LoopKind: String, CaseIterable, Identifiable {
    case off, single, all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .single: return "Repeat Track"
        case .all: return "Repeat Queue"
        }
    }

    var symbol: String {
        switch self {
        case .off, .all: return "repeat"
        case .single: return "repeat.1"
        }
    }
}

struct PlaybackError: Identifiable, Equatable {
    let id = UUID()
    let trackTitle: String?
    let message: String
}

/// Owns the playlists and the playback state of the app, for the lifetime of the app.
@Observable
final class AudioPlayerModel {
    @ObservationIgnored
    let service: AudioPlayerService
    @ObservationIgnored
    private let settingsStore: SettingsStore
    @ObservationIgnored
    private let nowPlayingCenter = NowPlayingCenter()

    // MARK: Content

    var playlists: [AudioPlaylist]
    private(set) var currentTrack: AudioTrack?
    /// Tracks queued after the current one, in play order
    private(set) var upNext: [AudioTrack] = []

    // MARK: Playback state

    private(set) var playerState: AudioPlayerState = .ready
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var isSeekable: Bool = false
    private(set) var liveMetadata: String?
    private(set) var stopReason: AudioPlayerStopReason = .none
    private(set) var isEngineRunning: Bool = false
    var error: PlaybackError?
    /// Whether the full player sheet is shown
    var isNowPlayingPresented = false

    /// Set while the user drags the progress slider, the slider shows `scrubTime` then
    var isScrubbing: Bool = false
    var scrubTime: Double = 0

    var volume: Float {
        didSet { service.volume = volume }
    }

    var isMuted: Bool {
        didSet { service.isMuted = isMuted }
    }

    var rate: Float {
        didSet {
            service.rate = rate
            publishNowPlaying()
        }
    }

    var loopKind: LoopKind = .off {
        didSet { applyLoopMode() }
    }

    /// `nil` loops forever
    var loopTimes: Int? {
        didSet { applyLoopMode() }
    }

    static let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    static let loopTimesOptions: [Int?] = [nil, 1, 2, 3, 5, 10]

    var settings: PlayerSettings { settingsStore.settings }

    var isPlaying: Bool { playerState == .playing }
    var isBuffering: Bool { playerState == .bufferring || (playerState == .running && currentTrack != nil) }
    /// Live streams report no duration
    var isLive: Bool { currentTrack != nil && duration == 0 && (playerState == .playing || playerState == .paused) }
    var canSkipToNext: Bool { !upNext.isEmpty }
    var displayedTime: Double { isScrubbing ? scrubTime : currentTime }

    /// The parts of the current track, and anything queued meanwhile, still to queue
    @ObservationIgnored
    private var pendingQueue: [URL] = []
    /// Ticks are ignored until then, as the player can report the time before a seek for a moment
    @ObservationIgnored
    private var ignoreProgressUntil: Date = .distantPast
    @ObservationIgnored
    private var progressTask: Task<Void, Never>?

    init(
        service: AudioPlayerService,
        settingsStore: SettingsStore,
        playlists: [AudioPlaylist] = audioTracksProvider()
    ) {
        self.service = service
        self.settingsStore = settingsStore
        self.playlists = playlists
        volume = service.volume
        isMuted = service.isMuted
        rate = service.rate
        registerObservations()
        registerRemoteCommands()
    }

    // MARK: Library

    func addNewAudioTrack(url: URL) -> AudioTrack {
        let audioTrack = AudioTrack(from: .custom(url.absoluteString))
        if let index = playlists.firstIndex(where: { $0.id == "Custom" }) {
            if let existing = playlists[index].tracks.first(where: { $0 == audioTrack }) {
                return existing
            }
            playlists[index].tracks.append(audioTrack)
        } else {
            playlists.append(AudioPlaylist(title: "Custom", tracks: [audioTrack]))
        }
        return audioTrack
    }

    func addRecording(url: URL) {
        let track = AudioTrack(from: .recording(url))
        if let index = playlists.firstIndex(where: { $0.id == Self.recordingsPlaylist }) {
            guard !playlists[index].tracks.contains(track) else { return }
            playlists[index].tracks.append(track)
        } else {
            playlists.append(AudioPlaylist(title: Self.recordingsPlaylist, tracks: [track]))
        }
    }

    /// Removes a track the user added, deleting the file of a recording
    func removeCustomTrack(_ track: AudioTrack) {
        guard let index = playlists.firstIndex(where: { $0.tracks.contains(track) }) else { return }
        if track == currentTrack { stop() }
        removeFromQueue(track)
        playlists[index].tracks.removeAll { $0 == track }
        if playlists[index].tracks.isEmpty {
            playlists.remove(at: index)
        }
        if track.isRecording {
            try? FileManager.default.removeItem(at: track.url)
        }
    }

    static let recordingsPlaylist = "Recordings"

    // MARK: Transport

    /// Plays the track, or toggles play/pause if it is the current one
    func play(_ track: AudioTrack) {
        // the player's own state: the cached one can lag (and `togglePlayPause` calls back here)
        let state = service.state
        if track == currentTrack, state != .stopped, state != .error, state != .ready {
            togglePlayPause()
            return
        }
        currentTrack?.status = .idle
        error = nil
        liveMetadata = nil
        upNext.forEach { $0.status = .idle }
        upNext = []
        currentTrack = track
        track.status = .buffering
        pendingQueue = track.queuedUrls
        resetProgress()

        if track.isGenerated {
            let source = CustomStreamAudioSource(underlyingQueue: service.player.sourceQueue)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
            service.play(source: source, entryId: track.url.absoluteString, format: format)
        } else {
            service.play(url: track.url)
        }
        startProgressUpdates()
        publishNowPlaying()
    }

    func togglePlayPause() {
        switch service.state {
        case .playing, .bufferring, .running:
            service.pause()
        case .paused:
            service.resume()
        case .ready, .stopped, .error, .disposed:
            if let currentTrack {
                play(currentTrack)
            }
        }
    }

    func pause() {
        switch service.state {
        case .playing, .bufferring, .running:
            service.pause()
        default:
            break
        }
    }

    func stop() {
        pendingQueue = []
        upNext.forEach { $0.status = .idle }
        upNext = []
        service.stop()
        currentTrack?.status = .idle
        currentTrack = nil
        liveMetadata = nil
        stopProgressUpdates()
        resetProgress()
        nowPlayingCenter.clear()
    }

    func skipToNext() {
        guard canSkipToNext else { return }
        service.playNextInQueue()
    }

    func seek(to time: Double) {
        guard isSeekable else { return }
        let target = min(max(0, time), duration)
        currentTime = target
        ignoreProgressUntil = Date().addingTimeInterval(0.6)
        service.seek(to: target)
        publishNowPlaying()
    }

    func skip(by seconds: Double) {
        seek(to: currentTime + seconds)
    }

    func beginScrubbing() {
        scrubTime = currentTime
        isScrubbing = true
    }

    func endScrubbing() {
        isScrubbing = false
        seek(to: scrubTime)
    }

    func toggleMute() {
        isMuted.toggle()
    }

    // MARK: Queue

    func canQueue(_ track: AudioTrack) -> Bool {
        !track.isGenerated && currentTrack != nil && track != currentTrack && !upNext.contains(track)
    }

    func addToQueue(_ track: AudioTrack) {
        guard canQueue(track) else { return }
        upNext.append(track)
        track.status = .queued
        let urls = [track.url] + track.queuedUrls
        if pendingQueue.isEmpty {
            service.queue(urls: urls)
        } else {
            // the current track hasn't started yet: queue after its parts
            pendingQueue.append(contentsOf: urls)
        }
        updateRemoteCommands()
    }

    func removeFromQueue(_ track: AudioTrack) {
        guard let index = upNext.firstIndex(of: track) else { return }
        upNext.remove(at: index)
        track.status = .idle
        let urls = [track.url] + track.queuedUrls
        pendingQueue.removeAll { urls.contains($0) }
        urls.forEach { service.removeFromQueue(url: $0) }
        updateRemoteCommands()
    }

    // MARK: Settings

    /// Recreates the player with the new configuration. Stops playback.
    func apply(engineSettings: EngineSettings) {
        stop()
        settingsStore.settings.engine = engineSettings
        service.reloadPlayer()
        playerState = service.state
    }

    func update(skipInterval: Int) {
        settingsStore.settings.skipInterval = skipInterval
        updateRemoteCommands()
    }

    func update(ioBufferDuration: Double) {
        settingsStore.settings.preferredIOBufferDuration = ioBufferDuration
        service.setPreferredIOBufferDuration(ioBufferDuration)
    }

    // MARK: Private

    private func applyLoopMode() {
        switch loopKind {
        case .off: service.loopMode = .off
        case .single: service.loopMode = .single(times: loopTimes)
        case .all: service.loopMode = .all(times: loopTimes)
        }
    }

    private func registerObservations() {
        Task { @MainActor [weak self] in
            guard let stream = await self?.service.statusChangedNotifier.values() else { return }
            for await _ in stream {
                // each event is sent from its own task, so they can arrive out of order:
                // follow the player's current state instead of the event's
                self?.stateChanged()
            }
        }

        Task { @MainActor [weak self] in
            guard let stream = await self?.service.metadataReceivedNotifier.values() else { return }
            for await metadata in stream {
                guard let self else { return }
                if let title = metadata["StreamTitle"], !title.isEmpty {
                    liveMetadata = title
                } else {
                    liveMetadata = nil
                }
                publishNowPlaying()
            }
        }

        Task { @MainActor [weak self] in
            guard let stream = await self?.service.playingStartedStopped.values(bufferingPolicy: .unbounded) else { return }
            for await event in stream {
                guard let self else { return }
                if event.started {
                    entryStarted(id: event.1.id)
                }
                stateChanged()
            }
        }

        Task { @MainActor [weak self] in
            guard let stream = await self?.service.errorNotifier.values(bufferingPolicy: .unbounded) else { return }
            for await error in stream {
                guard let self else { return }
                self.error = PlaybackError(
                    trackTitle: currentTrack?.title,
                    message: error.errorDescription ?? "Unknown error"
                )
                currentTrack?.status = .error
            }
        }
    }

    private func entryStarted(id: String) {
        // a queued track started: it becomes the current one
        if let index = upNext.firstIndex(where: { $0.url.absoluteString == id }) {
            let track = upNext[index]
            upNext.prefix(upTo: index).forEach { $0.status = .idle }
            upNext.removeSubrange(...index)
            currentTrack?.status = .idle
            currentTrack = track
            liveMetadata = nil
            resetProgress()
        }
        // entries queued before `play(url:)` started its entry are cleared with the queue,
        // so the parts are queued once the first one plays
        if !pendingQueue.isEmpty {
            let urls = pendingQueue
            pendingQueue = []
            service.queue(urls: urls)
        }
        updateRemoteCommands()
        publishNowPlaying()
    }

    private func stateChanged() {
        let state = service.state
        playerState = state
        stopReason = service.stopReason
        isEngineRunning = service.isEngineRunning
        guard let currentTrack else { return }
        switch state {
        case .bufferring, .running:
            currentTrack.status = .buffering
        case .playing:
            currentTrack.status = .playing
        case .paused:
            currentTrack.status = .paused
        case .error:
            currentTrack.status = .error
            stopProgressUpdates()
        case .stopped, .ready, .disposed:
            if currentTrack.status != .error {
                currentTrack.status = .idle
            }
            upNext.forEach { $0.status = .idle }
            upNext = []
            stopProgressUpdates()
            resetProgress()
        }
        publishNowPlaying()
    }

    private func startProgressUpdates() {
        guard progressTask == nil else { return }
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func stopProgressUpdates() {
        progressTask?.cancel()
        progressTask = nil
    }

    private func tick() {
        let newDuration = service.duration
        let durationChanged = newDuration != duration
        duration = newDuration
        isSeekable = service.isSeekable && newDuration > 0
        isEngineRunning = service.isEngineRunning
        if Date() >= ignoreProgressUntil {
            currentTime = newDuration > 0 ? min(service.progress, newDuration) : service.progress
        }
        if durationChanged {
            updateRemoteCommands()
            publishNowPlaying()
        }
    }

    private func resetProgress() {
        currentTime = 0
        duration = 0
        isSeekable = false
        isScrubbing = false
    }

    // MARK: Now playing

    private func registerRemoteCommands() {
        nowPlayingCenter.register(.init(
            play: { [weak self] in
                guard let self else { return }
                if playerState != .playing { togglePlayPause() }
            },
            pause: { [weak self] in self?.service.pause() },
            togglePlayPause: { [weak self] in self?.togglePlayPause() },
            stop: { [weak self] in self?.stop() },
            next: { [weak self] in self?.skipToNext() },
            skipForward: { [weak self] in
                guard let self else { return }
                skip(by: Double(settings.skipInterval))
            },
            skipBackward: { [weak self] in
                guard let self else { return }
                skip(by: -Double(settings.skipInterval))
            },
            seek: { [weak self] in self?.seek(to: $0) }
        ))
        updateRemoteCommands()
    }

    private func updateRemoteCommands() {
        nowPlayingCenter.update(
            skipInterval: settings.skipInterval,
            canSkipToNext: canSkipToNext,
            isSeekable: isSeekable
        )
    }

    private func publishNowPlaying() {
        guard let currentTrack else {
            nowPlayingCenter.clear()
            return
        }
        nowPlayingCenter.update(.init(
            title: liveMetadata ?? currentTrack.title,
            artist: liveMetadata != nil ? currentTrack.title : currentTrack.subtitle,
            duration: duration,
            elapsed: currentTime,
            rate: rate,
            isLive: isLive,
            isPlaying: isPlaying
        ))
    }
}

private let radioTracks: [AudioContent] = [.offradio, .enlefko, .pepper966, .kosmos, .kosmosJazz, .radiox]
private let audioTracks: [AudioContent] = [.khruangbin, .piano, .optimized, .nonOptimized, .remoteWave, .local, .localWave, .loopBeatFlac, .oggVorbis, .oggVorbisLocal]
private let customStreams: [AudioContent] = [.custom("custom://sinwave")]
private let gaplessTracks: [AudioContent] = [false, true].flatMap { remote in
    [GaplessSample.jazz, .beat, .beatNoTag].map { AudioContent.gapless($0, remote: remote) }
}

func audioTracksProvider() -> [AudioPlaylist] {
    [
        AudioPlaylist(title: "Radio", tracks: radioTracks.map { AudioTrack(from: $0) }),
        AudioPlaylist(title: "Tracks", tracks: audioTracks.map { AudioTrack(from: $0) }),
        AudioPlaylist(title: "Gapless", tracks: gaplessTracks.map { AudioTrack(from: $0) }),
        AudioPlaylist(title: "Generated", tracks: customStreams.map { AudioTrack(from: $0) }),
    ]
}
