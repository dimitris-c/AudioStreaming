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

    var configuration: AudioPlayerConfiguration {
        AudioPlayerConfiguration(
            flushQueueOnSeek: flushQueueOnSeek,
            bufferSizeInSeconds: bufferSizeInSeconds,
            secondsRequiredToStartPlaying: secondsRequiredToStartPlaying,
            gracePeriodAfterSeekInSeconds: gracePeriodAfterSeekInSeconds,
            secondsRequiredToStartPlayingAfterBufferUnderrun: secondsRequiredToStartPlayingAfterBufferUnderrun,
            enableLogs: enableLogs,
            assumeEncoderDelay: assumeEncoderDelay
        )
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
