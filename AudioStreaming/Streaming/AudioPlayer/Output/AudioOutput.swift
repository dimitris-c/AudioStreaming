//
//  AudioOutput.swift
//  AudioStreaming
//

import Foundation

/// Plays the audio rendered by the player's engine.
///
/// The output pulls rendered audio from `AudioPlayerRenderProcessor` and owns everything
/// downstream of the engine (the hardware unit, its lifecycle). The decode pipeline and the
/// engine graph stay in `AudioPlayer`.
protocol AudioOutput: AnyObject {
    /// Creates the underlying output. `onFailure` is called if it can't be created.
    func prepare(onFailure: @escaping (AudioPlayerError) -> Void)

    /// Starts or resumes playing.
    func start() throws

    /// Pauses playing.
    func pause()

    /// Stops playing.
    func stop()

    /// Stops before the player frees its render buffers.
    func shutdown()
}
