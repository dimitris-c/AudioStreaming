//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AudioPlayerModel.self) private var model

    /// Edited copy of the configuration, applied by recreating the player
    @State private var draft = EngineSettings()
    @State private var confirmApply = false

    private var applied: EngineSettings { model.settings.engine }
    private var hasChanges: Bool { draft != applied }

    var body: some View {
        NavigationStack {
            Form {
                bufferingSection
                behaviourSection
                applySection
                controlsSection
                #if os(iOS)
                audioSessionSection
                #endif
                aboutSection
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: dismiss.callAsFunction)
                }
            }
            .onAppear { draft = applied }
            .onChange(of: draft.bufferSizeInSeconds) { _, size in
                // both must fit in the buffer
                draft.secondsRequiredToStartPlaying = min(draft.secondsRequiredToStartPlaying, size)
                draft.secondsRequiredToStartPlayingAfterBufferUnderrun = min(
                    draft.secondsRequiredToStartPlayingAfterBufferUnderrun, Int(size)
                )
            }
            .confirmationDialog(
                "Apply the new configuration?",
                isPresented: $confirmApply,
                titleVisibility: .visible
            ) {
                Button("Stop Playback and Apply", role: .destructive, action: apply)
            } message: {
                Text("The player is recreated with the new configuration, which stops what's playing.")
            }
        }
    }

    // MARK: Sections

    private var bufferingSection: some View {
        Section {
            ValueStepper(
                title: "Buffer size",
                value: $draft.bufferSizeInSeconds,
                range: 2 ... 60,
                step: 1,
                isChanged: draft.bufferSizeInSeconds != applied.bufferSizeInSeconds
            )
            ValueStepper(
                title: "Start playing after",
                value: $draft.secondsRequiredToStartPlaying,
                range: 0.5 ... draft.bufferSizeInSeconds,
                step: 0.5,
                isChanged: draft.secondsRequiredToStartPlaying != applied.secondsRequiredToStartPlaying
            )
            ValueStepper(
                title: "Resume after underrun",
                value: Binding(
                    get: { Double(draft.secondsRequiredToStartPlayingAfterBufferUnderrun) },
                    set: { draft.secondsRequiredToStartPlayingAfterBufferUnderrun = Int($0) }
                ),
                range: 1 ... draft.bufferSizeInSeconds,
                step: 1,
                isChanged: draft.secondsRequiredToStartPlayingAfterBufferUnderrun != applied.secondsRequiredToStartPlayingAfterBufferUnderrun
            )
            ValueStepper(
                title: "Grace period after seek",
                value: $draft.gracePeriodAfterSeekInSeconds,
                range: 0.1 ... 5,
                step: 0.1,
                isChanged: draft.gracePeriodAfterSeekInSeconds != applied.gracePeriodAfterSeekInSeconds
            )
        } header: {
            Text("Buffering")
        } footer: {
            Text("How much decoded audio the player keeps, and how much it needs before playback starts, resumes after running out of data, or continues after a seek.")
        }
    }

    private var behaviourSection: some View {
        Section {
            Toggle(isOn: $draft.useSampleBufferOutput) {
                SettingLabel(
                    title: "AirPlay 2 output",
                    detail: "Plays through a sample buffer renderer, for AirPlay 2 and CarPlay enhanced buffering (multi-room). Audio is rendered ahead of what is heard.",
                    isChanged: draft.useSampleBufferOutput != applied.useSampleBufferOutput
                )
            }
            Toggle(isOn: $draft.assumeEncoderDelay) {
                SettingLabel(
                    title: "Assume encoder delay",
                    detail: "Trims the encoder delay and padding of MP3 and AAC streams without gapless info, for gapless playback of transcoded or split files.",
                    isChanged: draft.assumeEncoderDelay != applied.assumeEncoderDelay
                )
            }
            Toggle(isOn: $draft.flushQueueOnSeek) {
                SettingLabel(
                    title: "Flush queue on seek",
                    detail: "Clears the queued tracks when seeking.",
                    isChanged: draft.flushQueueOnSeek != applied.flushQueueOnSeek
                )
            }
            Toggle(isOn: $draft.enableLogs) {
                SettingLabel(
                    title: "Enable logs",
                    detail: "Prints the player's internal logs to the console.",
                    isChanged: draft.enableLogs != applied.enableLogs
                )
            }
        } header: {
            Text("Player")
        }
    }

    private var applySection: some View {
        Section {
            Button {
                if model.currentTrack != nil {
                    confirmApply = true
                } else {
                    apply()
                }
            } label: {
                Text("Apply Configuration")
                    .fontWeight(.semibold)
            }
            .disabled(!hasChanges)

            Button("Revert Changes") { draft = applied }
                .disabled(!hasChanges)

            Button("Restore Defaults", role: .destructive) { draft = EngineSettings() }
                .disabled(draft == EngineSettings())
        } footer: {
            Text("The settings above make up the `AudioPlayerConfiguration`. Applying them recreates the player, the equalizer, volume and rate carry over.")
        }
    }

    private var controlsSection: some View {
        Section {
            Picker("Skip interval", selection: Binding(
                get: { model.settings.skipInterval },
                set: { model.update(skipInterval: $0) }
            )) {
                ForEach(PlayerSettings.skipIntervals, id: \.self) { seconds in
                    Text("\(seconds) seconds").tag(seconds)
                }
            }
        } header: {
            Text("Controls")
        } footer: {
            Text("Used by the skip buttons, and the lock screen and headphone controls. Applies immediately.")
        }
    }

    #if os(iOS)
    private var audioSessionSection: some View {
        Section {
            Picker("I/O buffer duration", selection: Binding(
                get: { model.settings.preferredIOBufferDuration },
                set: { model.update(ioBufferDuration: $0) }
            )) {
                ForEach(PlayerSettings.ioBufferDurations, id: \.self) { duration in
                    Text("\((duration * 1000).formatted(.number.precision(.fractionLength(0)))) ms").tag(duration)
                }
            }
        } header: {
            Text("Audio Session")
        } footer: {
            Text("The preferred I/O buffer duration of the AVAudioSession. Shorter durations lower the latency and use more power. Applies immediately.")
        }
    }
    #endif

    private var aboutSection: some View {
        Section {
            Link(destination: URL(string: "https://github.com/dimitris-c/AudioStreaming")!) {
                Label("AudioStreaming on GitHub", systemImage: "arrow.up.right.square")
            }
        }
    }

    private func apply() {
        model.apply(engineSettings: draft)
    }
}

private struct SettingLabel: View {
    let title: String
    let detail: String
    let isChanged: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                if isChanged { ChangedDot() }
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ValueStepper: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let isChanged: Bool

    var body: some View {
        Stepper(value: $value, in: range, step: step) {
            HStack(spacing: 6) {
                Text(title)
                if isChanged { ChangedDot() }
                Spacer()
                Text("\(value.formatted(.number.precision(.fractionLength(0 ... 1)))) s")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Marks a value that differs from the applied configuration
private struct ChangedDot: View {
    var body: some View {
        Circle()
            .fill(Color.orange)
            .frame(width: 6, height: 6)
            .accessibilityLabel("Not applied")
    }
}
