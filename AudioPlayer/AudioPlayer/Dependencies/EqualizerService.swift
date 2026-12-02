//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AVFoundation

struct EQPreset: Identifiable, Equatable {
    let name: String
    let gains: [Float]
    var id: String { name }

    static let flat = EQPreset(name: "Flat", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    static let all: [EQPreset] = [
        .flat,
        EQPreset(name: "Bass Boost", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
        EQPreset(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
        EQPreset(name: "Vocal", gains: [-2, -2, -1, 1, 3, 4, 3, 1, 0, -1]),
        EQPreset(name: "Rock", gains: [5, 4, 2, -1, -2, -1, 1, 3, 4, 5]),
        EQPreset(name: "Jazz", gains: [3, 2, 1, 2, -1, -1, 0, 1, 2, 3]),
        EQPreset(name: "Electronic", gains: [5, 4, 1, 0, -2, 1, 0, 1, 4, 5]),
        EQPreset(name: "Loudness", gains: [5, 3, 0, 0, -1, 0, 0, 1, 3, 4]),
        EQPreset(name: "Small Speakers", gains: [-6, -4, -2, 1, 3, 3, 2, 1, 0, 0]),
    ]
}

/// A 10-band graphic equalizer: an `AVAudioUnitEQ` attached to the player with `AudioPlayer.attach(node:)`.
/// The node stays attached, turning the equalizer off bypasses it, which doesn't reconnect the engine.
@Observable
final class EqualizerService {
    static let frequencies: [Float] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let gainRange: ClosedRange<Float> = -12 ... 12

    private(set) var gains: [Float]

    var isEnabled: Bool {
        didSet {
            eqUnit.bypass = !isEnabled
            save()
        }
    }

    /// Gain applied before the bands, in dB. Lower it when boosting to avoid clipping.
    var preamp: Float {
        didSet {
            eqUnit.globalGain = preamp
            save()
        }
    }

    /// The preset matching the gains, `nil` when they were edited
    var preset: EQPreset? {
        EQPreset.all.first { $0.gains == gains }
    }

    @ObservationIgnored
    private let eqUnit: AVAudioUnitEQ
    @ObservationIgnored
    private let defaults: UserDefaults
    private static let key = "equalizer-settings"

    private struct Stored: Codable {
        var gains: [Float]
        var preamp: Float
        var isEnabled: Bool
    }

    init(playerService: AudioPlayerService, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let frequencies = Self.frequencies
        let stored = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
            .flatMap { $0.gains.count == frequencies.count ? $0 : nil }

        gains = stored?.gains ?? EQPreset.flat.gains
        preamp = stored?.preamp ?? 0
        isEnabled = stored?.isEnabled ?? false

        eqUnit = AVAudioUnitEQ(numberOfBands: frequencies.count)
        for (index, band) in eqUnit.bands.enumerated() {
            band.frequency = frequencies[index]
            band.bypass = false
            switch index {
            case 0:
                band.filterType = .lowShelf
            case frequencies.count - 1:
                band.filterType = .highShelf
            default:
                band.filterType = .parametric
                band.bandwidth = 1.0 // octaves
            }
            band.gain = gains[index]
        }
        eqUnit.globalGain = preamp
        eqUnit.bypass = !isEnabled
        playerService.add(eqUnit)
    }

    func setGain(_ gain: Float, at index: Int) {
        let clamped = min(max(gain, Self.gainRange.lowerBound), Self.gainRange.upperBound)
        gains[index] = clamped
        eqUnit.bands[index].gain = clamped
        save()
    }

    func apply(_ preset: EQPreset) {
        for (index, gain) in preset.gains.enumerated() {
            setGain(gain, at: index)
        }
    }

    func reset() {
        apply(.flat)
        preamp = 0
    }

    private func save() {
        let stored = Stored(gains: gains, preamp: preamp, isEnabled: isEnabled)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

extension Float {
    /// "32", "1K", "16K"
    var frequencyLabel: String {
        self >= 1000 ? "\((self / 1000).formatted())K" : "\(Int(self))"
    }
}
