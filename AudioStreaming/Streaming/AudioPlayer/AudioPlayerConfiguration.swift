//
//  Created by Dimitrios Chatzieleftheriou on 09/07/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation
import OSLog

/// Where the player plays its audio.
public enum AudioPlayerOutputMode: Equatable, Sendable {
    /// An output audio unit (RemoteIO, or the default output on macOS).
    ///
    /// Lowest latency. Plays over AirPlay, but without AirPlay 2 enhanced buffering.
    case audioUnit

    /// An `AVSampleBufferAudioRenderer`, for AirPlay 2 and CarPlay enhanced buffering (multi-room).
    /// Set the audio session's route sharing policy to `.longFormAudio`.
    ///
    /// Takes part in AirPlay 2 enhanced buffering (multi-room, extended buffering) and CarPlay
    /// enhanced buffering. To use it, set the audio session's route sharing policy to `.longFormAudio`.
    ///
    /// The renderer asks for audio ahead of what is heard (a little on the device's speaker, seconds
    /// on AirPlay 2). Progress, item changes, metadata and the end of the queue are reported when they
    /// are heard, and so are `frameFiltering` filters: they receive each buffer when it is heard, with
    /// `when` on the output's timeline (a buffer dropped by a seek or a stop is not delivered).
    /// Changes made in the engine (nodes attached with `attach(node:)`) are heard later by that amount;
    /// `rate` and pausing act at once.
    ///
    /// `volume` and `muted` act at once on the device's own output (filters still receive the audio).
    /// An AirPlay speaker ignores them: there they apply to the audio sent to it, heard once the
    /// speaker plays what is sent after the change (seconds later, up to the end of what it buffered).
    /// The speaker's own volume (Control Center, the route picker, the volume buttons) acts at once.
    /// AirPlay is detected from the audio session route on iOS, iPadOS and tvOS, and from the default
    /// output device on macOS. An iOS app running on a Mac can't tell that the renderer plays on
    /// AirPlay: there only the speaker's volume changes it.
    case sampleBufferRenderer
}

public struct AudioPlayerConfiguration: Equatable {
    /// All pending items will be flushed when seeking a track if this is set to `true`
    let flushQueueOnSeek: Bool
    /// The size of the decompressed buffer.
    let bufferSizeInSeconds: Double
    /// Number of seconds of audio required to before playback first starts.
    /// - note: Must be larger that `bufferSizeInSeconds`
    let secondsRequiredToStartPlaying: Double
    /// Number of seconds of audio required after seek occurs.
    let gracePeriodAfterSeekInSeconds: Double
    /// Number of seconds of audio required to before playback resumes after a buffer underrun
    /// - note: Must be larger that `bufferSizeInSeconds`
    let secondsRequiredToStartPlayingAfterBufferUnderrun: Int

    /// The sample rate, in hertz, of the player's output format.
    ///
    /// Decoded audio is converted to this rate before it reaches the engine, so it should match
    /// the rate the output hardware is actually running at — on iOS,
    /// `AVAudioSession.sharedInstance().sampleRate`. Leaving it at the 44100 default on hardware
    /// running at another rate makes the system resample a second time: a 48 kHz source is
    /// converted down to 44100 here and back up to 48000 by the output unit.
    let outputSampleRate: Double

    /// Enables the internal logs
    let enableLogs: Bool
    /// Trims the encoder delay and padding of streams that carry no gapless info, by assuming them.
    /// - note: Streams with gapless info (MP4, ALAC, MP3 with a LAME tag) are always trimmed exactly.
    let assumeEncoderDelay: Bool
    /// Where the audio plays, see `AudioPlayerOutputMode`
    let outputMode: AudioPlayerOutputMode

    public static let `default` = AudioPlayerConfiguration(flushQueueOnSeek: false,
                                                           bufferSizeInSeconds: 10,
                                                           secondsRequiredToStartPlaying: 1,
                                                           gracePeriodAfterSeekInSeconds: 0.5,
                                                           secondsRequiredToStartPlayingAfterBufferUnderrun: 7,
                                                           outputSampleRate: 44100,
                                                           enableLogs: false,
                                                           assumeEncoderDelay: false,
                                                           outputMode: .audioUnit)
    /// Initializes the configuration for the `AudioPlayer`
    ///
    /// Parameters are pre set for convenience
    ///
    /// - parameter flushQueueOnSeek: All pending items will be flushed when seeking a track if this is set to `true`
    /// - parameter bufferSizeInSeconds: The size of the decompressed buffer.
    /// - parameter secondsRequiredToStartPlaying: Number of seconds of audio required to before playback first starts.
    /// - parameter gracePeriodAfterSeekInSeconds: Number of seconds of audio required after seek occurs.
    /// - parameter secondsRequiredToStartPlayingAfterBufferUnderrun: Number of seconds of audio required to before playback resumes after a buffer underrun
    /// - parameter outputSampleRate: Sample rate, in hertz, of the player's output format
    /// - parameter enableLogs: Enables the internal logs
    /// - parameter assumeEncoderDelay: Trims streams that carry no gapless info, assuming the encoder delay
    ///   of the common encoders: 576 frames for MP3 (LAME) and 1024 for AAC in ADTS (ffmpeg), and dropping
    ///   the silence their padding decodes to at the end. Enable it to play tracks gapless from servers that
    ///   transcode on the fly (Navidrome, Subsonic and the like) or from continuous mixes split into files.
    ///   A stream from another encoder can lose a few milliseconds at its start.
    /// - parameter outputMode: Where the audio plays, see `AudioPlayerOutputMode`
    ///
    public init(flushQueueOnSeek: Bool = true,
                bufferSizeInSeconds: Double = 10,
                secondsRequiredToStartPlaying: Double = 1,
                gracePeriodAfterSeekInSeconds: Double = 0.5,
                secondsRequiredToStartPlayingAfterBufferUnderrun: Int = 1,
                outputSampleRate: Double = 44100,
                enableLogs: Bool = true,
                assumeEncoderDelay: Bool = false,
                outputMode: AudioPlayerOutputMode = .audioUnit)
    {
        self.flushQueueOnSeek = flushQueueOnSeek
        self.bufferSizeInSeconds = bufferSizeInSeconds
        self.secondsRequiredToStartPlaying = secondsRequiredToStartPlaying
        self.gracePeriodAfterSeekInSeconds = gracePeriodAfterSeekInSeconds
        self.secondsRequiredToStartPlayingAfterBufferUnderrun = secondsRequiredToStartPlayingAfterBufferUnderrun
        self.outputSampleRate = outputSampleRate
        self.enableLogs = enableLogs
        self.assumeEncoderDelay = assumeEncoderDelay
        self.outputMode = outputMode
        Logger.isEnabled = enableLogs
    }

    /// Normalize values on any zero values passed
    func normalizeValues() -> AudioPlayerConfiguration {
        let defaults = AudioPlayerConfiguration.default

        let bufferSizeInSeconds = self.bufferSizeInSeconds == 0
            ? defaults.bufferSizeInSeconds
            : self.bufferSizeInSeconds

        let secondsRequiredToStartPlaying = self.secondsRequiredToStartPlaying == 0
            ? defaults.secondsRequiredToStartPlaying
            : self.secondsRequiredToStartPlaying

        let gracePeriodAfterSeekInSeconds = self.gracePeriodAfterSeekInSeconds == 0
            ? defaults.gracePeriodAfterSeekInSeconds
            : self.gracePeriodAfterSeekInSeconds

        let secondsRequiredToStartPlayingAfterBufferUnderrun = self.secondsRequiredToStartPlayingAfterBufferUnderrun == 0
            ? defaults.secondsRequiredToStartPlayingAfterBufferUnderrun
            : self.secondsRequiredToStartPlayingAfterBufferUnderrun

        // A non-positive rate would make `AVAudioFormat` fail to initialise.
        let outputSampleRate = self.outputSampleRate > 0
            ? self.outputSampleRate
            : defaults.outputSampleRate

        return AudioPlayerConfiguration(flushQueueOnSeek: flushQueueOnSeek,
                                        bufferSizeInSeconds: bufferSizeInSeconds,
                                        secondsRequiredToStartPlaying: secondsRequiredToStartPlaying,
                                        gracePeriodAfterSeekInSeconds: gracePeriodAfterSeekInSeconds,
                                        secondsRequiredToStartPlayingAfterBufferUnderrun: secondsRequiredToStartPlayingAfterBufferUnderrun,
                                        outputSampleRate: outputSampleRate,
                                        enableLogs: enableLogs,
                                        assumeEncoderDelay: assumeEncoderDelay,
                                        outputMode: outputMode)
    }
}
