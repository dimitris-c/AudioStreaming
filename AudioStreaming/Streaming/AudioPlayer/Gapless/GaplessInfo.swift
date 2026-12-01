//
//  Created by Dimitrios Chatzieleftheriou on 01/12/2026.
//  Copyright © 2026 Decimal. All rights reserved.
//

import AudioToolbox

/// Where the decodable audio of a stream starts and ends, in frames at the stream's sample rate.
///
/// Encoders add frames at both ends: priming frames before the audio (the encoder delay) and
/// remainder frames after it, to fill the last packet. Decoders output them as audio, so they
/// have to be dropped for tracks to join without a gap.
struct GaplessInfo: Equatable {
    enum Origin: Equatable {
        /// Read from the file (MP4 edit list or iTunSMPB, the LAME tag of an MP3, ALAC's last packet)
        case packetTable
    }

    let primingFrames: Int
    let remainderFrames: Int
    /// The frames of audio after the priming frames, `nil` when the file doesn't say
    let validFrames: Int?
    let origin: Origin
}

enum GaplessInfoResolver {
    /// Resolves the gapless info of a stream.
    ///
    /// - parameter format: The format packets are decoded from; for HE-AAC the one with SBR,
    ///   at the output rate of the decoder.
    /// - parameter packetCount: The number of packets in the stream, when known.
    /// - parameter packetTable: `kAudioFileStreamProperty_PacketTableInfo`, when the file has one.
    /// - Returns: `nil` when the stream carries no gapless info.
    static func resolve(format: AudioStreamBasicDescription,
                        packetCount: UInt64?,
                        packetTable: AudioFilePacketTableInfo?) -> GaplessInfo?
    {
        guard let table = packetTable else { return nil }
        let priming = Int(table.mPrimingFrames)
        let remainder = Int(table.mRemainderFrames)
        let valid = Int(table.mNumberValidFrames)
        guard priming >= 0, remainder >= 0, valid >= 0, priming + remainder + valid > 0 else { return nil }

        let scale = coreRateScale(format: format, packetCount: packetCount, tableFrames: priming + valid + remainder)
        return GaplessInfo(primingFrames: priming * scale,
                           remainderFrames: remainder * scale,
                           validFrames: valid > 0 ? valid * scale : nil,
                           origin: .packetTable)
    }

    /// HE-AAC files count the packet table at the core AAC rate, half the rate SBR decodes to.
    ///
    /// - Returns: 2 when the table is counted at the core rate, otherwise 1.
    private static func coreRateScale(format: AudioStreamBasicDescription, packetCount: UInt64?, tableFrames: Int) -> Int {
        let isHighEfficiency = format.mFormatID == kAudioFormatMPEG4AAC_HE || format.mFormatID == kAudioFormatMPEG4AAC_HE_V2
        guard isHighEfficiency else { return 1 }
        // with the packet count known, the table must account for every decoded frame
        if let packets = packetCount, packets > 0, format.mFramesPerPacket > 0 {
            let decodedFrames = Int(packets) * Int(format.mFramesPerPacket)
            return tableFrames * 2 == decodedFrames ? 2 : 1
        }
        return 2
    }
}
