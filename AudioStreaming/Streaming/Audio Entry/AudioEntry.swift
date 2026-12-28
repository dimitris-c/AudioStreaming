//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation

public struct AudioEntryId: Equatable {
    var unique = UUID()
    public var id: String
}

/// What a remote item is requested with besides its URL, needed to request it again when it loops
struct AudioEntryRequest: Equatable {
    var httpMethod: String?
    var httpBody: Data?
    var headers: [String: String] = [:]
}

class AudioEntry {
    private let estimationMinPackets = 2
    private let estimationMinPacketsPreferred = 64

    let lock = UnfairLock()

    weak var delegate: AudioStreamSourceDelegate?

    let id: AudioEntryId

    /// The request details the entry was created with; empty for a custom source
    let request: AudioEntryRequest

    /// The sample rate from the `audioStreamFormat`
    var sampleRate: Float

    var audioFileHint: AudioFileTypeID {
        source.audioFileHint
    }

    var length: Int {
        source.length
    }

    var progress: Double {
        lock.lock(); defer { lock.unlock() }
        return seekTime + (Double(framesState.played) / outputAudioFormat.sampleRate)
    }

    var framesPlayed: Int {
        lock.lock(); defer { lock.unlock() }
        return framesState.played
    }

    var audioStreamFormat = AudioStreamBasicDescription()

    /// Hold the seek time, if a seek was requested
    var seekTime: Double

    private(set) var seekRequest: SeekRequest
    private(set) var audioStreamState: AudioStreamState
    private(set) var framesState: EntryFramesState
    private(set) var processedPacketsState: ProcessedPacketsState

    var packetDuration: Double

    private var averagePacketByteSize: Double {
        let packets = processedPacketsState
        guard !packets.isEmpty else { return 0 }
        return Double(packets.sizeTotal / packets.count)
    }

    private let source: CoreAudioStreamSource
    private let outputAudioFormat: AVAudioFormat

    init(source: CoreAudioStreamSource, entryId: AudioEntryId, outputAudioFormat: AVAudioFormat, request: AudioEntryRequest = .init()) {
        self.source = source
        self.outputAudioFormat = outputAudioFormat
        id = entryId
        self.request = request

        seekTime = 0.0
        seekRequest = SeekRequest()
        processedPacketsState = ProcessedPacketsState()
        framesState = EntryFramesState()
        audioStreamState = AudioStreamState()
        sampleRate = 0
        packetDuration = 0
    }

    func close() {
        source.delegate = nil
        source.close()
    }

    func suspend() {
        source.suspend()
    }

    func resume() {
        source.resume()
    }

    func seek(at offset: Int) {
        source.delegate = self
        source.seek(at: offset)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        framesState.played = 0
        framesState.queued = 0
        framesState.lastFrameQueued = -1
    }

    func has(same source: CoreAudioStreamSource) -> Bool {
        source === self.source
    }

    func calculatedBitrate() -> Double {
        lock.lock(); defer { lock.unlock() }
        if let explicitBitRate = audioStreamState.bitRate, explicitBitRate > 0 {
            return explicitBitRate
        }
        let packets = processedPacketsState
        if packetDuration > 0 {
            let packetsCount = packets.count
            if packetsCount > estimationMinPacketsPreferred ||
                (audioStreamFormat.mBytesPerFrame == 0 && packetsCount > estimationMinPackets)
            {
                return averagePacketByteSize / packetDuration * 8
            }
        }
        return (Double(audioStreamFormat.mBytesPerFrame) * audioStreamFormat.mSampleRate) * 8
    }

    func duration() -> Double {
        lock.lock()
        guard sampleRate > 0 else {
            lock.unlock()
            return 0
        }

        if let validFrames = audioStreamState.gaplessInfo?.validFrames, audioStreamFormat.mSampleRate > 0 {
            let duration = Double(validFrames) / audioStreamFormat.mSampleRate
            lock.unlock()
            return duration
        }

        if let audioDataPacketOffset = audioStreamState.dataPacketOffset {
            let framesPerPacket = UInt64(audioStreamFormat.mFramesPerPacket)
            if audioDataPacketOffset > 0, framesPerPacket > 0 {
                let duration = Double(audioDataPacketOffset * framesPerPacket) / audioStreamFormat.mSampleRate
                lock.unlock()
                return duration
            }
        }
        lock.unlock()
        let calculatedBitrate = self.calculatedBitrate()
        if calculatedBitrate < 1.0 || source.length == 0 {
            return 0
        }
        return Double(audioDataLengthBytes()) / (calculatedBitrate / 8)
    }

    func audioDataLengthBytes() -> UInt {
        if let byteCount = audioStreamState.dataByteCount {
            return UInt(byteCount)
        }
        let length = UInt64(max(source.length, 0))
        let dataOffset = audioStreamState.dataOffset
        // A live stream can report a length smaller than the parsed header offset;
        // an unsigned subtraction would trap there.
        guard length > dataOffset else { return 0 }
        return UInt(length - dataOffset)
    }
}

extension AudioEntry: AudioStreamSourceDelegate {
    func dataAvailable(source: CoreAudioStreamSource, data: Data) {
        delegate?.dataAvailable(source: source, data: data)
    }

    func errorOccurred(source: CoreAudioStreamSource, error: Error) {
        delegate?.errorOccurred(source: source, error: error)
    }

    func endOfFileOccurred(source: CoreAudioStreamSource) {
        delegate?.endOfFileOccurred(source: source)
    }

    func metadataReceived(data: [String: String]) {
        delegate?.metadataReceived(data: data)
    }
}

extension AudioEntry: Equatable {
    public static func == (lhs: AudioEntry, rhs: AudioEntry) -> Bool {
        lhs.id == rhs.id
    }
}

extension AudioEntry: CustomDebugStringConvertible {
    public var debugDescription: String {
        "[AudioEntry: \(id)]"
    }
}
