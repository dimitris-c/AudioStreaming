//
//  Created by Dimitrios Chatzieleftheriou on 22/11/2025.
//  Copyright © 2025 Decimal. All rights reserved.
//

import Foundation

/// Defines the loop/repeat mode for the audio player
public enum AudioPlayerLoopMode: Equatable {
    /// No looping - plays through the queue once
    case off
    /// Loop the current track
    /// - Parameter times: Number of times to loop (nil = infinite)
    case single(times: Int?)
    /// Loop the entire queue
    /// - Parameter times: Number of times to loop (nil = infinite)
    case all(times: Int?)
}

/// Stores information needed to recreate an audio entry for looping
internal struct LoopEntryInfo: Equatable {
    let url: URL
    let request: AudioEntryRequest
}

/// The entries played so far and the loop iteration, for the loop modes.
internal struct LoopTracking {
    var played: [LoopEntryInfo] = []
    var iteration = 0

    /// Records an entry once per URL.
    mutating func record(_ url: URL, request: AudioEntryRequest) {
        guard !played.contains(where: { $0.url == url }) else { return }
        played.append(LoopEntryInfo(url: url, request: request))
    }
}

