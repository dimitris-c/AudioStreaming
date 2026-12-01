//
//  Created by Dimitris Chatzieleftheriou on 26/04/2024.
//

import AVFoundation
import SwiftUI
import AudioStreaming

struct AudioPlayerControls: View {
    @State var model: Model
    @Binding var currentTrack: AudioTrack?

    init(appModel: AppModel, currentTrack: Binding<AudioTrack?>) {
        self._model = State(wrappedValue: Model(audioPlayerService: appModel.audioPlayerService))
        self._currentTrack = currentTrack
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Button(action: { model.playPause() }) {
                    Image(systemName: model.isPlaying ? "pause" : "play")
                        .symbolVariant(.fill)
                        .font(.title)
                        .imageScale(.small)
                }
                .buttonStyle(.plain)
                .contentTransition(.symbolEffect(.replace))
                Button(action: {
                    model.stop()
                    currentTrack = nil
                }) {
                    Image(systemName: "stop")
                        .symbolVariant(.fill)
                        .font(.title)
                        .imageScale(.small)
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
                Button(action: {
                    model.cycleLoopMode()
                }) {
                    Image(systemName: model.iconForLoopMode)
                        .symbolVariant(model.isLoopActive ? .circle.fill : .none)
                        .font(.title)
                        .imageScale(.small)
                        .foregroundStyle(model.isLoopActive ? .mint : .gray)
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
                .help(model.loopModeDescription)
                Spacer()
                HStack {
                    Slider(value: $model.volume)
                        .frame(width: 80)
                        .onChange(of: model.volume) { _, newValue in
                            model.update(volume: newValue)
                        }
                    Button(action: { model.mute() }) {
                        Image(systemName: model.iconForVolume)
                            .symbolVariant(model.isMuted || model.volume == 0 ? .slash.fill : .fill)
                            .foregroundStyle(.teal, .gray)
                            .font(.title.monospaced())
                            .imageScale(.small)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 20, height: 20)
                }
            }
            .tint(.mint)
            .padding(16)
            if let audioMetadata = model.liveAudioMetadata, model.isLiveAudioStreaming {
                Text("Now Playing: \(audioMetadata)")
                    .font(.caption)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
            }
            Divider()
            VStack {
                Slider(
                    value: $model.currentTime,
                    in: 0...(model.totalTime ?? 1.0),
                    onEditingChanged: { scrubStarted in
                        if scrubStarted {
                            model.scrubState = .started
                        } else {
                            model.scrubState = .ended(model.currentTime)
                        }
                    }
                )
                .disabled(model.totalTime == nil)
                HStack {
                    Text(model.formattedCurrentTime ?? "--:--")
                    Spacer()
                    Text(model.formattedTotalTime ?? "")
                }
                .foregroundStyle(.black)
                .font(.caption)
                .fontWeight(.medium)
            }
            .padding(.bottom, 8)
            .padding(.horizontal, 16)
            Divider()
            VStack(alignment: .leading) {
                Text("Playback Rate: \(String(format: "%0.1f", model.playbackRate))")
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundStyle(.black)
                Slider(value: $model.playbackRate, in: 1.0...4.0, step: 0.2)
                    .onChange(of: model.playbackRate) { _, new in
                        model.update(rate: Float(new))
                    }
            }
            .padding(.bottom, 8)
            .padding(.horizontal, 16)
            
            if model.isLoopActive {
                Divider()
                VStack(alignment: .leading) {
                    Text("Loop Times: \(model.loopTimes == 0 ? "∞" : "\(Int(model.loopTimes))")")
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(.black)
                    HStack {
                        Text("1")
                            .font(.caption)
                        Slider(value: $model.loopTimes, in: 0...10, step: 1)
                            .onChange(of: model.loopTimes) { _, new in
                                model.updateLoopTimes(new)
                            }
                        Text("∞")
                            .font(.caption)
                    }
                    Text(model.loopTimes == 0 ? "Loop infinitely" : "Loop \(Int(model.loopTimes)) time\(Int(model.loopTimes) == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.bottom, 8)
                .padding(.horizontal, 16)
            }
        }
        .onChange(of: currentTrack) { oldValue, newValue in
            if let track = newValue {
                model.play(track)
            }
        }
    }
}

enum ScrubState: Equatable {
    case idle
    case started
    case ended(Double)
}

extension AudioPlayerControls {
    @Observable
    final class Model {
        @ObservationIgnored
        private(set) var audioPlayerService: AudioPlayerService
        @ObservationIgnored
        private var displayLink: DisplayLink?

        var isLiveAudioStreaming: Bool {
            totalTime == 0
        }

        var liveAudioMetadata: String?

        var isPlaying: Bool = false
        var isMuted: Bool = false
        
        var loopMode: AudioPlayerLoopMode = .off
        var loopTimes: Double = 0  // 0 means infinite

        var volume: Float = 0.5

        var playbackRate: Double = 0.0

        var currentTime: Double = 0
        var totalTime: Double?

        var scrubState: ScrubState = .idle

        var formattedCurrentTime: String?
        var formattedTotalTime: String?

        var currentTrack: AudioTrack?

        /// The parts of the current track still to queue
        @ObservationIgnored
        private var pendingQueue: [URL] = []

        var iconForVolume: String {
            if isMuted || volume == 0 {
                return "speaker"
            }
            if volume < 0.4 {
                return "speaker.wave.1"
            } else if volume < 0.8 {
                return "speaker.wave.2"
            } else {
                return "speaker.wave.3"
            }
        }
        
        var iconForLoopMode: String {
            switch loopMode {
            case .off:
                return "repeat"
            case .single:
                return "repeat.1"
            case .all:
                return "repeat"
            }
        }
        
        var loopModeDescription: String {
            switch loopMode {
            case .off:
                return "Loop: Off"
            case .single(let times):
                if let times = times, times > 0 {
                    return "Loop: Single (\(times)x)"
                }
                return "Loop: Single (∞)"
            case .all(let times):
                if let times = times, times > 0 {
                    return "Loop: All (\(times)x)"
                }
                return "Loop: All (∞)"
            }
        }
        
        var isLoopActive: Bool {
            if case .off = loopMode {
                return false
            }
            return true
        }
        
        var currentLoopTimes: Int? {
            switch loopMode {
            case .off:
                return nil
            case .single(let times):
                return times
            case .all(let times):
                return times
            }
        }

        init(audioPlayerService: AudioPlayerService) {
            self.audioPlayerService = audioPlayerService

            registerObservations()
        }

        deinit {
            displayLink?.deactivate()
            displayLink = nil
        }

        func registerObservations() {
            Task { @MainActor in
                for await _ in await audioPlayerService.statusChangedNotifier.values() {
                    // each event is sent from its own task, so they can arrive out of order:
                    // follow the player's current state instead of the event's
                    let status = audioPlayerService.state
                    isPlaying = status == .playing
                    displayLink?.isPaused = !isPlaying
                    switch status {
                    case .bufferring:
                        currentTrack?.status = .buffering
                    case .error:
                        currentTrack?.status = .error
                        currentTrack = nil
                    case .playing:
                        currentTrack?.status = .playing
                    case .paused:
                        currentTrack?.status = .paused
                    case .stopped:
                        currentTrack?.status = .idle
                    default:
                        currentTrack?.status = .idle
                    }
                }
            }

            Task { @MainActor in
                for await metadata in await audioPlayerService.metadataReceivedNotifier.values() {
                    guard !metadata.isEmpty else { break }
                    if let title = metadata["StreamTitle"] {
                        liveAudioMetadata = title.isEmpty ? "-" : title
                    } else {
                        liveAudioMetadata = nil
                    }
                }
            }

            Task { @MainActor in
                for await startStopped in await audioPlayerService.playingStartedStopped.values() {
                    if startStopped.started {
                        self.queuePendingParts()
                    }
                    self.syncPlaybackDisplay()
                }
            }
        }

        func mute() {
            isMuted.toggle()
            audioPlayerService.toggleMute()
        }
        
        func cycleLoopMode() {
            audioPlayerService.cycleLoopMode()
            loopMode = audioPlayerService.loopMode
            // Update loopTimes to match the current mode's times
            loopTimes = Double(currentLoopTimes ?? 0)
        }
        
        func updateLoopTimes(_ times: Double) {
            let timesValue = times == 0 ? nil : Int(times)
            audioPlayerService.setLoopTimes(timesValue)
            loopMode = audioPlayerService.loopMode
        }

        func playPause() {
            if audioPlayerService.state == .playing {
                audioPlayerService.pause()
            } else {
                audioPlayerService.resume()
            }
        }

        func update(rate: Float) {
            let rate = round(rate / 0.2) * 0.2
            audioPlayerService.update(rate: rate)
        }

        func update(volume: Float) {
            audioPlayerService.update(volume: volume)
        }

        func stop() {
            isPlaying = false
            pendingQueue = []
            audioPlayerService.stop()
            currentTrack?.status = .idle
            currentTrack = nil
        }

        func play(_ track: AudioTrack) {
            if track != currentTrack {
                currentTrack?.status = .idle
                pendingQueue = track.queuedUrls
                if track.url.scheme == "custom" {
                    let source = createStreamSource()
                    let audioFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false
                    )!
                    audioPlayerService.play(source: source, entryId: track.url.absoluteString, format: audioFormat)
                    currentTrack = track
                } else {
                    audioPlayerService.play(url: track.url)
                }
            }
        }

        func createStreamSource() -> CoreAudioStreamSource {
            return CustomStreamAudioSource(underlyingQueue: audioPlayerService.player.sourceQueue)
        }

        func onTick() {
            let duration = audioPlayerService.duration
            let progress = audioPlayerService.progress
            if duration > 0 {
                let elapsed = Int(progress)
                let remaining = Int(duration - progress)
                totalTime = duration
                switch scrubState {
                case .idle:
                    currentTime = progress
                case .started:
                    break
                case .ended(let seekTime):
                    currentTime = seekTime
                    if audioPlayerService.duration > 0 {
                        audioPlayerService.seek(at: seekTime)
                    }
                    scrubState = .idle
                }
                formattedCurrentTime = timeFrom(seconds: Int(elapsed))
                formattedTotalTime = timeFrom(seconds: remaining)
            } else {
                let elapsed = Int(progress)
                formattedCurrentTime = timeFrom(seconds: Int(elapsed))
                if formattedTotalTime != nil {
                    formattedTotalTime = nil
                }
            }
        }

        func resetLabels() {
            currentTime = 0
            totalTime = 0
            formattedCurrentTime = nil
            formattedTotalTime = nil
        }

        private func timeFrom(seconds: Int) -> String {
            let correctSeconds = seconds % 60
            let minutes = (seconds / 60) % 60
            let hours = seconds / 3600

            if hours > 0 {
                return String(format: "%02d:%02d:%02d", hours, minutes, correctSeconds)
            }
            return String(format: "%02d:%02d", minutes, correctSeconds)
        }

        /// Queues the remaining parts once the first one plays: entries queued before `play(url:)` has
        /// started its entry are cleared with the queue.
        private func queuePendingParts() {
            let parts = pendingQueue
            pendingQueue = []
            parts.forEach { audioPlayerService.queue(url: $0) }
        }

        /// Keeps the time display running while an entry plays. Start and stop events are each sent
        /// from their own task, so they can arrive out of order: after a stop and a new play, the
        /// stopped entry's event can come after the new one started. The player's current state decides.
        private func syncPlaybackDisplay() {
            switch audioPlayerService.state {
            case .running, .playing, .bufferring, .paused:
                didStartPlaying()
            case .ready, .stopped, .error, .disposed:
                didStopPlaying()
            }
        }

        private func didStartPlaying() {
            guard displayLink == nil else { return }
            displayLink = DisplayLink(onTick: { [weak self] _ in
                self?.onTick()
            })
            displayLink?.activate()
        }

        private func didStopPlaying() {
            resetLabels()
            liveAudioMetadata = nil
            playbackRate = 1.0
            displayLink?.deactivate()
            displayLink = nil
        }
    }

}
