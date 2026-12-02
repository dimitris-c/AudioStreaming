//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AudioStreaming
#if os(iOS)
import MediaPlayer
#endif
import SwiftUI

/// The full player: transport, scrubbing, volume, rate, loop, queue and diagnostics.
struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var appModel
    @Environment(AudioPlayerModel.self) private var model
    @Environment(EqualizerService.self) private var equalizer
    @Environment(OutputRecorder.self) private var recorder

    @State private var panel: Panel = .upNext
    @State private var eqIsShown = false

    enum Panel: String, CaseIterable, Identifiable {
        case upNext = "Up Next"
        case details = "Details"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    if let track = model.currentTrack {
                        header(for: track)
                        ProgressScrubber()
                        TransportControls()
                        VStack(spacing: 10) {
                            VolumeControl()
                            OutputRouteRow()
                        }
                        optionsRow
                        Picker("Panel", selection: $panel) {
                            ForEach(Panel.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        switch panel {
                        case .upNext: UpNextList()
                        case .details: PlaybackDetails()
                        }
                    } else {
                        ContentUnavailableView(
                            "Nothing Playing",
                            systemImage: "music.note",
                            description: Text("Pick a track or a stream from the list.")
                        )
                        .padding(.top, 80)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Now Playing")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: dismiss.callAsFunction)
                }
            }
            .sheet(isPresented: $eqIsShown) {
                EqualizerView()
                #if os(iOS)
                    .presentationDetents([.large])
                #elseif os(macOS)
                    .frame(minWidth: 520, minHeight: 400)
                #endif
            }
        }
    }

    private func header(for track: AudioTrack) -> some View {
        VStack(spacing: 16) {
            ArtworkView(track: track, size: 240, cornerRadius: 24)
                .overlay(alignment: .bottom) {
                    // the live spectrum, from a frame filter on the player's main mixer
                    SpectrumView(color: .white.opacity(0.55), spacing: 3, cornerRadius: 2)
                        .frame(height: 52)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                }
                .shadow(color: .black.opacity(model.isPlaying ? 0.25 : 0.1), radius: model.isPlaying ? 20 : 8, y: 8)
                .scaleEffect(model.isPlaying ? 1 : 0.85)
                .animation(.spring(response: 0.4, dampingFraction: 0.7), value: model.isPlaying)
                .padding(.top, 8)

            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    if model.isLive {
                        LiveBadge()
                    }
                    Text(track.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                if let metadata = model.liveMetadata {
                    Label(metadata, systemImage: "music.quarternote.3")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .contentTransition(.opacity)
                }
                if let subtitle = track.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }

    private var optionsRow: some View {
        @Bindable var model = model
        return HStack {
            Menu {
                Picker("Playback Rate", selection: $model.rate) {
                    ForEach(AudioPlayerModel.rates, id: \.self) { rate in
                        Text(rate.formattedRate).tag(rate)
                    }
                }
                if model.isLive && model.rate > 1 {
                    Text("Rates above 1× drain a live stream faster than it arrives")
                }
            } label: {
                OptionLabel(title: model.rate.formattedRate, systemImage: "gauge.with.dots.needle.33percent", isActive: model.rate != 1)
            }

            Menu {
                Picker("Repeat", selection: $model.loopKind) {
                    ForEach(LoopKind.allCases) { kind in
                        Label(kind.title, systemImage: kind.symbol).tag(kind)
                    }
                }
                if model.loopKind != .off {
                    Picker("Times", selection: $model.loopTimes) {
                        ForEach(AudioPlayerModel.loopTimesOptions, id: \.self) { times in
                            Text(times.map { "\($0)×" } ?? "Forever").tag(times)
                        }
                    }
                }
            } label: {
                OptionLabel(title: loopTitle, systemImage: model.loopKind.symbol, isActive: model.loopKind != .off)
            }

            Button {
                eqIsShown = true
            } label: {
                OptionLabel(
                    title: equalizer.isEnabled ? (equalizer.preset?.name ?? "Custom") : "EQ",
                    systemImage: "slider.vertical.3",
                    isActive: equalizer.isEnabled
                )
            }
            .buttonStyle(.plain)

            Button(action: recorder.toggle) {
                if let start = recorder.startDate {
                    OptionLabel(
                        title: start,
                        systemImage: "record.circle.fill",
                        isActive: true,
                        tint: .red
                    )
                } else {
                    OptionLabel(title: "Record", systemImage: "record.circle", isActive: false)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Record the output")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
    }

    private var loopTitle: String {
        switch model.loopKind {
        case .off: return "Repeat"
        case .single, .all:
            let times = model.loopTimes.map { " \($0)×" } ?? ""
            return (model.loopKind == .single ? "Track" : "Queue") + times
        }
    }
}

private struct OptionLabel<Title: View>: View {
    let title: Title
    let systemImage: String
    let isActive: Bool
    var tint: Color = .accentColor

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 18))
                .symbolEffect(.pulse, options: .repeating, isActive: tint == .red && isActive)
            title
                .font(.caption2.weight(.medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? tint : .secondary)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isActive ? tint.opacity(0.15) : Color.secondary.opacity(0.1))
        )
        .contentShape(Rectangle())
    }
}

extension OptionLabel where Title == Text {
    init(title: String, systemImage: String, isActive: Bool, tint: Color = .accentColor) {
        self.init(title: Text(title), systemImage: systemImage, isActive: isActive, tint: tint)
    }

    /// Shows the time elapsed since `start`, updating live
    init(title start: Date, systemImage: String, isActive: Bool, tint: Color = .accentColor) {
        self.init(title: Text(start, style: .timer), systemImage: systemImage, isActive: isActive, tint: tint)
    }
}

struct LiveBadge: View {
    var body: some View {
        Text("LIVE")
            .font(.caption2.weight(.heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(.red))
    }
}

private struct ProgressScrubber: View {
    @Environment(AudioPlayerModel.self) private var model

    var body: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { model.displayedTime },
                    set: { model.scrubTime = $0 }
                ),
                in: 0 ... max(model.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        model.beginScrubbing()
                    } else {
                        model.endScrubbing()
                    }
                }
            )
            .disabled(!model.isSeekable)
            .opacity(model.duration > 0 ? 1 : 0.4)

            HStack {
                Text(formatTime(model.displayedTime))
                Spacer()
                if model.isLive {
                    LiveBadge()
                } else if model.duration > 0 {
                    Text("-" + formatTime(model.duration - model.displayedTime))
                } else {
                    Text("--:--")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            if model.duration > 0 && !model.isSeekable {
                Text("This stream doesn't support seeking")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct TransportControls: View {
    @Environment(AudioPlayerModel.self) private var model

    var body: some View {
        let interval = model.settings.skipInterval
        HStack {
            Button(action: model.stop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 20))
            }
            .accessibilityLabel("Stop")
            Spacer()
            Button {
                model.skip(by: -Double(interval))
            } label: {
                Image(systemName: "gobackward.\(interval)")
                    .font(.system(size: 28))
            }
            .disabled(!model.isSeekable)
            .accessibilityLabel("Back \(interval) seconds")
            Spacer()
            PlayPauseButton(size: 64, filledCircle: true)
                .foregroundStyle(Color.accentColor)
            Spacer()
            Button {
                model.skip(by: Double(interval))
            } label: {
                Image(systemName: "goforward.\(interval)")
                    .font(.system(size: 28))
            }
            .disabled(!model.isSeekable)
            .accessibilityLabel("Forward \(interval) seconds")
            Spacer()
            Button(action: model.skipToNext) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 20))
            }
            .disabled(!model.canSkipToNext)
            .accessibilityLabel("Next")
        }
        .buttonStyle(.plain)
        .overlay {
            if model.isBuffering {
                ProgressView()
                    .controlSize(.large)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct VolumeControl: View {
    @Environment(AudioPlayerModel.self) private var model
    @Environment(AudioRouteMonitor.self) private var routes

    var body: some View {
#if os(iOS)
        // With the sample buffer output an AirPlay speaker ignores the player's volume:
        // the volume there is the speaker's, the system volume of the route.
        if routes.output.isAirPlay, model.settings.engine.useSampleBufferOutput {
            SpeakerVolumeControl()
        } else {
            playerVolume
        }
#else
        playerVolume
#endif
    }

    private var playerVolume: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            Button(action: model.toggleMute) {
                Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.fill")
                    .frame(width: 24)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.isMuted ? Color.red : .secondary)
            .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
            Slider(value: $model.volume, in: 0 ... 1)
                .disabled(model.isMuted)
            Image(systemName: "speaker.wave.3.fill")
                .foregroundStyle(.secondary)
        }
    }
}

#if os(iOS)
/// The volume of the AirPlay speaker: the system volume slider, and a mute that turns it down to 0
private struct SpeakerVolumeControl: View {
    @State private var speakerVolume = SpeakerVolume()

    var body: some View {
        HStack(spacing: 12) {
            Button(action: speakerVolume.toggleMute) {
                Image(systemName: speakerVolume.isMuted ? "speaker.slash.fill" : "speaker.fill")
                    .frame(width: 24)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .foregroundStyle(speakerVolume.isMuted ? Color.red : .secondary)
            .accessibilityLabel(speakerVolume.isMuted ? "Unmute" : "Mute")
            SystemVolumeSlider(speakerVolume: speakerVolume)
                .frame(height: 34)
            Image(systemName: "speaker.wave.3.fill")
                .foregroundStyle(.secondary)
        }
    }
}

/// Drives the system volume slider of `MPVolumeView`, which sets the volume of the current route
@Observable
private final class SpeakerVolume {
    @ObservationIgnored
    weak var volumeView: MPVolumeView?
    /// The speaker's volume before muting
    private var volumeBeforeMute: Float?

    var isMuted: Bool { volumeBeforeMute != nil }

    func toggleMute() {
        // MPVolumeView has no API to set the volume: set its slider, as the user would
        guard let slider = volumeView?.subviews.lazy.compactMap({ $0 as? UISlider }).first else { return }
        if let volumeBeforeMute {
            slider.setValue(volumeBeforeMute, animated: false)
            self.volumeBeforeMute = nil
        } else {
            volumeBeforeMute = slider.value
            slider.setValue(0, animated: false)
        }
        slider.sendActions(for: .valueChanged)
    }
}

private struct SystemVolumeSlider: UIViewRepresentable {
    let speakerVolume: SpeakerVolume

    func makeUIView(context _: Context) -> MPVolumeView {
        let view = MPVolumeView()
        speakerVolume.volumeView = view
        return view
    }

    func updateUIView(_: MPVolumeView, context _: Context) {}
}
#endif

/// Where the audio is playing, with the AirPlay picker to change it
private struct OutputRouteRow: View {
    @Environment(AudioRouteMonitor.self) private var routes

    var body: some View {
        HStack(spacing: 8) {
            Label {
                Text("Playing on \(routes.output.name)")
                    .lineLimit(1)
            } icon: {
                Image(systemName: routes.output.systemImage)
                    .contentTransition(.symbolEffect(.replace))
            }
            .font(.footnote.weight(routes.output.isExternal ? .semibold : .regular))
            .foregroundStyle(routes.output.isExternal ? Color.accentColor : .secondary)
            .animation(.default, value: routes.output)
            Spacer()
            RoutePickerButton(size: 32)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct UpNextList: View {
    @Environment(AudioPlayerModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.upNext.isEmpty {
                Text("The queue is empty. Swipe a track in the list, or long press it, to add it to the queue. Queued tracks play back to back, without a gap.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(model.upNext) { track in
                    HStack(spacing: 12) {
                        ArtworkView(track: track, size: 36)
                        VStack(alignment: .leading) {
                            Text(track.title).font(.subheadline).lineLimit(1)
                            if let subtitle = track.subtitle {
                                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Button {
                            withAnimation { model.removeFromQueue(track) }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove from queue")
                    }
                }
            }
        }
    }
}

private struct PlaybackDetails: View {
    @Environment(AudioPlayerModel.self) private var model

    var body: some View {
        let engine = model.settings.engine
        VStack(spacing: 0) {
            DetailRow("State", model.playerState.title)
            DetailRow("Stop reason", model.stopReason.title)
            DetailRow("Engine running", model.isEngineRunning ? "Yes" : "No")
            DetailRow("Duration", model.duration > 0 ? formatTime(model.duration) : "Unknown / live")
            DetailRow("Seekable", model.isSeekable ? "Yes" : "No")
            DetailRow("Volume", model.isMuted ? "Muted" : "\(Int(model.volume * 100))%")
            DetailRow("Rate", model.rate.formattedRate)
            DetailRow("Buffer size", "\(engine.bufferSizeInSeconds.formatted()) s")
            DetailRow("Start after", "\(engine.secondsRequiredToStartPlaying.formatted()) s")
            DetailRow("Resume after underrun", "\(engine.secondsRequiredToStartPlayingAfterBufferUnderrun) s")
            DetailRow("Assume encoder delay", engine.assumeEncoderDelay ? "On" : "Off")
            DetailRow("Output", engine.useSampleBufferOutput ? "Sample buffer (AirPlay 2)" : "Audio unit")
            if let url = model.currentTrack?.url {
                DetailRow("URL", url.isFileURL ? url.lastPathComponent : url.absoluteString)
            }
        }
        .font(.footnote)
    }
}

private struct DetailRow: View {
    let title: String
    let value: String

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 16)
                Text(value)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 8)
            Divider()
        }
    }
}

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "--:--" }
    let total = max(0, Int(seconds))
    let hours = total / 3600
    let minutes = (total / 60) % 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
}

extension Float {
    var formattedRate: String {
        "\(Double(self).formatted(.number.precision(.fractionLength(0 ... 2))))×"
    }
}

extension AudioPlayerState {
    var title: String {
        switch self {
        case .ready: return "Ready"
        case .running: return "Running"
        case .playing: return "Playing"
        case .bufferring: return "Buffering"
        case .paused: return "Paused"
        case .stopped: return "Stopped"
        case .error: return "Error"
        case .disposed: return "Disposed"
        }
    }
}

extension AudioPlayerStopReason {
    var title: String {
        switch self {
        case .none: return "None"
        case .eof: return "End of file"
        case .userAction: return "User action"
        case .error: return "Error"
        case .disposed: return "Disposed"
        }
    }
}
