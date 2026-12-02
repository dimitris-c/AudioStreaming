//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

/// The bar shown at the bottom while a track is loaded. Tap it to open the full player,
/// drag along its progress bar to seek.
struct MiniPlayerView: View {
    @Environment(AudioPlayerModel.self) private var model
    @Environment(AudioRouteMonitor.self) private var routes

    var body: some View {
        if let track = model.currentTrack {
            VStack(spacing: 6) {
                HStack(spacing: 12) {
                    // only the artwork and titles open the player, a tap gesture over the
                    // whole row would also fire for the AirPlay button, a UIKit view
                    HStack(spacing: 12) {
                        ArtworkView(track: track, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                if model.isLive { LiveBadge() }
                                Text(track.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            }
                            Text(subtitle(for: track))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .contentTransition(.opacity)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { model.isNowPlayingPresented = true }
                    RoutePickerButton(size: 32)
                    PlayPauseButton(size: 22)
                        .frame(width: 36, height: 36)
                    if model.canSkipToNext {
                        Button(action: model.skipToNext) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 18))
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Next")
                    } else {
                        Button(action: model.stop) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 18))
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Stop")
                    }
                }
                .accessibilityAction(named: "Open player") { model.isNowPlayingPresented = true }

                if model.duration > 0 {
                    MiniScrubber()
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func subtitle(for track: AudioTrack) -> String {
        let text = playbackSubtitle(for: track)
        guard routes.output.isExternal else { return text }
        return text.isEmpty ? routes.output.name : "\(routes.output.name) · \(text)"
    }

    private func playbackSubtitle(for track: AudioTrack) -> String {
        if track.status == .error { return "Couldn't play this track" }
        if model.isBuffering { return "Buffering…" }
        if let metadata = model.liveMetadata { return metadata }
        if model.isLive { return "Listening for \(formatTime(model.currentTime))" }
        return track.subtitle ?? ""
    }
}

/// A thin progress bar that grows while dragged, and seeks on release
private struct MiniScrubber: View {
    @Environment(AudioPlayerModel.self) private var model

    var body: some View {
        let progress = model.duration > 0 ? min(1, model.displayedTime / model.duration) : 0
        VStack(spacing: 2) {
            GeometryReader { proxy in
                let height: CGFloat = model.isScrubbing ? 8 : 4
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(height, proxy.size.width * progress))
                }
                .frame(height: height)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard model.isSeekable else { return }
                            if !model.isScrubbing { model.beginScrubbing() }
                            let fraction = min(max(0, value.location.x / proxy.size.width), 1)
                            model.scrubTime = fraction * model.duration
                        }
                        .onEnded { _ in
                            guard model.isScrubbing else { return }
                            model.endScrubbing()
                        }
                )
            }
            .frame(height: 16)
            .animation(.easeOut(duration: 0.15), value: model.isScrubbing)
            .opacity(model.isSeekable ? 1 : 0.5)
            .accessibilityElement()
            .accessibilityLabel("Playback position")
            .accessibilityValue(formatTime(model.displayedTime))
            .accessibilityAdjustableAction { direction in
                let step = Double(model.settings.skipInterval)
                model.skip(by: direction == .increment ? step : -step)
            }

            HStack {
                Text(formatTime(model.displayedTime))
                Spacer()
                Text("-" + formatTime(model.duration - model.displayedTime))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(model.isScrubbing ? Color.accentColor : .secondary)
        }
    }
}

/// Play/pause that shows a spinner while buffering
struct PlayPauseButton: View {
    @Environment(AudioPlayerModel.self) private var model
    var size: CGFloat
    var filledCircle: Bool = false

    var body: some View {
        Button(action: model.togglePlayPause) {
            ZStack {
                if model.isBuffering && !filledCircle {
                    ProgressView()
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: size))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(minWidth: size, minHeight: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.isPlaying ? "Pause" : "Play")
    }

    private var symbol: String {
        let base = model.isPlaying || model.isBuffering ? "pause" : "play"
        return filledCircle ? "\(base).circle.fill" : "\(base).fill"
    }
}
