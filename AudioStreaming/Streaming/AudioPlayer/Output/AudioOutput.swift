//
//  AudioOutput.swift
//  AudioStreaming
//

import Foundation

/// Plays the audio rendered by the player's engine (RemoteIO or the sample buffer renderer).
protocol AudioOutput: AnyObject {
    /// Creates the underlying output. `onFailure` is called if it can't be created.
    func prepare(onFailure: @escaping (AudioPlayerError) -> Void)

    /// Starts or resumes playing.
    func start() throws

    /// Pauses playing.
    func pause()

    /// Stops playing.
    func stop()

    /// Drops audio rendered but not heard yet (seek, new item).
    func flush()

    /// Calls `block` on the main queue once everything rendered so far is heard.
    func notifyWhenHeard(_ block: @escaping () -> Void)

    /// Stops before the player frees its render buffers.
    func shutdown()
}
