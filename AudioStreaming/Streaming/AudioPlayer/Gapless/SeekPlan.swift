//
//  Created by Dimitrios Chatzieleftheriou on 01/12/2026.
//  Copyright © 2026 Decimal. All rights reserved.
//

import AudioToolbox

/// Where to resume decoding for a seek to land on the requested frame.
///
/// Frames are counted on the decoded timeline, at the stream's sample rate: packet `n` decodes
/// to frames `[n * framesPerPacket, (n + 1) * framesPerPacket)`, priming frames included.
/// After a reset the decoder needs a few packets before its output is right (the overlap of
/// AAC's transform, MP3's bit reservoir), so decoding resumes that many packets early and the
/// frames before the target are dropped.
struct SeekPlan: Equatable {
    /// The packet to resume decoding from
    let packet: Int64
    /// The first decoded frame of `packet`
    let packetStartFrame: Int
    /// The decoded frame of the requested time
    let targetFrame: Int

    /// - parameter time: The requested time, in seconds of audio, priming excluded.
    /// - parameter format: The format packets are decoded from.
    /// - parameter primingFrames: The stream's priming frames, 0 when it has none or doesn't say.
    /// - Returns: `nil` when the format has no fixed number of frames per packet or no sample rate.
    init?(time: Double, format: AudioStreamBasicDescription, primingFrames: Int) {
        let framesPerPacket = Int(format.mFramesPerPacket)
        guard framesPerPacket > 0, format.mSampleRate > 0, time >= 0 else { return nil }
        targetFrame = primingFrames + Int((time * format.mSampleRate).rounded())
        let packet = max(0, targetFrame / framesPerPacket - SeekPlan.prerollPackets(for: format.mFormatID))
        self.packet = Int64(packet)
        packetStartFrame = packet * framesPerPacket
    }

    /// The packets a decoder needs after a reset before its output is right, as measured with
    /// Apple's decoders: AAC one, HE-AAC two (SBR), MP3 three (bit reservoir and its own delay).
    static func prerollPackets(for formatID: AudioFormatID) -> Int {
        switch formatID {
        case kAudioFormatLinearPCM, kAudioFormatAppleLossless, kAudioFormatFLAC:
            return 0
        case kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
            return 2
        case kAudioFormatMPEGLayer3:
            return 3
        default:
            return 1
        }
    }
}
