//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AudioStreaming
import Foundation

/// The values passed to `AudioPlayerConfiguration`. Changing them recreates the player.
struct EngineSettings: Codable, Equatable {
    var flushQueueOnSeek: Bool = false
    var bufferSizeInSeconds: Double = 10
    var secondsRequiredToStartPlaying: Double = 1
    var gracePeriodAfterSeekInSeconds: Double = 0.5
    var secondsRequiredToStartPlayingAfterBufferUnderrun: Int = 1
    var enableLogs: Bool = true
    var assumeEncoderDelay: Bool = false
    /// Plays through `AudioPlayerOutputMode.sampleBufferRenderer` (AirPlay 2 enhanced buffering)
    var useSampleBufferOutput: Bool = false

    var configuration: AudioPlayerConfiguration {
        AudioPlayerConfiguration(
            flushQueueOnSeek: flushQueueOnSeek,
            bufferSizeInSeconds: bufferSizeInSeconds,
            secondsRequiredToStartPlaying: secondsRequiredToStartPlaying,
            gracePeriodAfterSeekInSeconds: gracePeriodAfterSeekInSeconds,
            secondsRequiredToStartPlayingAfterBufferUnderrun: secondsRequiredToStartPlayingAfterBufferUnderrun,
            enableLogs: enableLogs,
            assumeEncoderDelay: assumeEncoderDelay,
            outputMode: useSampleBufferOutput ? .sampleBufferRenderer : .audioUnit
        )
    }
}

extension EngineSettings {
    /// Settings stored before a setting existed keep their values, the new one takes its default
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = EngineSettings()
        flushQueueOnSeek = try container.decodeIfPresent(Bool.self, forKey: .flushQueueOnSeek) ?? defaults.flushQueueOnSeek
        bufferSizeInSeconds = try container.decodeIfPresent(Double.self, forKey: .bufferSizeInSeconds) ?? defaults.bufferSizeInSeconds
        secondsRequiredToStartPlaying = try container.decodeIfPresent(Double.self, forKey: .secondsRequiredToStartPlaying)
            ?? defaults.secondsRequiredToStartPlaying
        gracePeriodAfterSeekInSeconds = try container.decodeIfPresent(Double.self, forKey: .gracePeriodAfterSeekInSeconds)
            ?? defaults.gracePeriodAfterSeekInSeconds
        secondsRequiredToStartPlayingAfterBufferUnderrun = try container.decodeIfPresent(
            Int.self, forKey: .secondsRequiredToStartPlayingAfterBufferUnderrun
        ) ?? defaults.secondsRequiredToStartPlayingAfterBufferUnderrun
        enableLogs = try container.decodeIfPresent(Bool.self, forKey: .enableLogs) ?? defaults.enableLogs
        assumeEncoderDelay = try container.decodeIfPresent(Bool.self, forKey: .assumeEncoderDelay) ?? defaults.assumeEncoderDelay
        useSampleBufferOutput = try container.decodeIfPresent(Bool.self, forKey: .useSampleBufferOutput) ?? defaults.useSampleBufferOutput
    }
}

/// Settings of the sample app, persisted in `UserDefaults`.
struct PlayerSettings: Codable, Equatable {
    var engine = EngineSettings()
    /// Seconds the skip back and forward buttons move by
    var skipInterval: Int = 15
    /// The preferred I/O buffer duration of the audio session, iOS only
    var preferredIOBufferDuration: Double = 0.1

    static let skipIntervals = [5, 10, 15, 30]
    static let ioBufferDurations: [Double] = [0.005, 0.01, 0.023, 0.05, 0.1, 0.2]
}

@Observable
final class SettingsStore {
    var settings: PlayerSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
        }
    }

    @ObservationIgnored
    private let defaults: UserDefaults
    private static let key = "audio-player-settings"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let stored = try? JSONDecoder().decode(PlayerSettings.self, from: data)
        {
            settings = stored
        } else {
            settings = PlayerSettings()
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
