//
//  Created by Dimitrios Chatzieleftheriou on 16/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation
import CoreAudio
import OSLog

enum AudioConvertStatus: Int32 {
    case done = 100
    case processed = 0
}

struct AudioConvertInfo {
    var done: Bool
    let numberOfPackets: UInt32
    var audioBuffer = AudioBuffer()
    let packDescription: UnsafeMutablePointer<AudioStreamPacketDescription>?
    /// Reports the end of input to the converter, so it releases the frames it still holds
    var endOfInput = false
}

enum FileStreamProcessorEffect {
    case processSource
    case raiseError(AudioPlayerError)
}

/// An object that handles the processing of AudioFileStream, its packets etc.
final class AudioFileStreamProcessor {
    private let maxCompressedPacketForBitrate = 4096

    var fileStreamCallback: ((FileStreamProcessorEffect) -> Void)?

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription
    
    // Add Ogg Vorbis processor
    private lazy var oggVorbisProcessor = OggVorbisStreamProcessor(
        playerContext: playerContext,
        rendererContext: rendererContext,
        outputAudioFormat: outputAudioFormat
    )

    var audioFileStream: AudioFileStreamID?
    var audioConverter: AudioConverterRef?
    var discontinuous: Bool = false
    var inputFormat = AudioStreamBasicDescription()

    var currentFileFormat: String = ""
    let fileFormatsForDelayedConverterCreation: Set = ["fa4m", "f4pm"]
    
    // Track if we're processing Ogg Vorbis
    private var isProcessingOggVorbis: Bool = false

    /// Set by `processSeek()` for FLAC streams; the first packet received afterwards is used to
    /// replace the estimated seek time with the position actually reached.
    private var correctSeekTimeFromNextFlacFrame = false

    /// The packet table of the reading entry's stream, reported before it is ready to produce packets
    private var packetTable: AudioFilePacketTableInfo?
    /// Drops the priming and remainder frames of the reading entry's stream, and the frames before a seek's target
    private var trimmer: GaplessTrimmer?
    /// Assume the usual encoder delay for streams that carry no gapless info
    private let assumeEncoderDelay: Bool
    /// The type of the reading entry's file, `kAudioFileStreamProperty_FileFormat`
    private var fileType: AudioFileTypeID = 0
    /// How the padding at the end of the reading entry's stream is left out when the trimmer doesn't
    private var tailTrim = TailTrim.none

    /// The trimmer drops the padding at the end of a stream while it knows the position of the decoded
    /// frames in the stream. When it can't, the last decoded frames are held back from the renderer
    /// until more follow, and at the end of the stream the padding among them is left out.
    private enum TailTrim {
        /// The trimmer drops the padding, or there is none: nothing is held back
        case none
        /// Assumed gapless info: the padding is the silence at the end, up to `limit` frames
        case silence(limit: Int)
        /// After a seek to an estimated offset: the padding is the last `frames` frames, as the packet table counts it
        case frames(Int)
    }

    /// The decoded frames kept from the renderer until more follow
    private var holdbackFrames: UInt32 {
        let total = rendererContext.bufferContext.totalFrameCount
        switch tailTrim {
        case .none:
            return 0
        case let .silence(limit):
            // twice the padding, so the frames held back reach into the audio before it
            return min(UInt32(2 * limit), total / 2)
        case let .frames(count):
            return min(UInt32(count), total / 2)
        }
    }

    private var fileHint: AudioFileTypeID = 0
    /// The stream byte offset of the next data passed to the parser
    private var parserByteOffset: Int64 = 0
    /// Set once the parser rejected the trailing data after the audio of an MP4 stream
    private var ignoresTrailingData: Bool = false

    var isFileStreamOpen: Bool {
        audioFileStream != nil || isProcessingOggVorbis
    }

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription,
         assumeEncoderDelay: Bool = false)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
        self.assumeEncoderDelay = assumeEncoderDelay
        
        // Set up Ogg Vorbis processor callback
        oggVorbisProcessor.processorCallback = { [weak self] effect in
            self?.fileStreamCallback?(effect)
        }
    }

    /// Opens the `AudioFileStream`
    ///
    /// - parameter fileHint: An `AudioFileTypeID` value indicating the file type.
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.

    func openFileStream(with fileHint: AudioFileTypeID) -> OSStatus {
        // Check if this is an Ogg Vorbis file
        if fileHint == kAudioFileOggType {
            isProcessingOggVorbis = true
            return noErr
        } else {
            isProcessingOggVorbis = false
            packetTable = nil
            trimmer = nil
            fileType = 0
            tailTrim = .none
            self.fileHint = fileHint
            parserByteOffset = 0
            ignoresTrailingData = false
            let data = UnsafeMutableRawPointer.from(object: self)
            return AudioFileStreamOpen(data, _propertyListenerProc, _propertyPacketsProc, fileHint, &audioFileStream)
        }
    }

    /// Closes the currently open `AudioFileStream` instance, if opened.
    func closeFileStreamIfNeeded() {
        if isProcessingOggVorbis {
            isProcessingOggVorbis = false
            oggVorbisProcessor.cleanup()
            return
        }
        
        guard let fileStream = audioFileStream else {
            Logger.debug("audio file stream not opened", category: .generic)
            return
        }
        AudioFileStreamClose(fileStream)
        audioFileStream = nil
        // a stream closed before its end leaves the frames it held back
        rendererContext.lock.withLock { rendererContext.bufferContext.framePendingCount = 0 }
    }

    /// Parses the given data using `AudioFileStreamParseBytes`
    ///
    /// - parameter data: A `Data` object containing the audio data to be parsed.
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.
    func parseFileStreamBytes(data: Data) -> OSStatus {
        guard !data.isEmpty else { return 0 }
        
        // Check if we're processing Ogg Vorbis
        if isProcessingOggVorbis {
            return oggVorbisProcessor.parseOggVorbisData(data: data)
        }
        
        guard let stream = audioFileStream else { return 0 }
        guard !ignoresTrailingData else { return noErr }
        parserByteOffset += Int64(data.count)
        let flags: AudioFileStreamParseFlags = discontinuous ? .discontinuity : .init()
        let status = data.withUnsafeBytes { buffer -> OSStatus in
            AudioFileStreamParseBytes(stream, UInt32(buffer.count), buffer.baseAddress, flags)
        }
        if status != noErr, isParsedDataPastMp4AudioData() {
            // Some files carry trailing padding after the mdat atom (e.g. zero bytes left by tag editors),
            // which the parser rejects although all audio packets have been parsed already.
            Logger.debug("Ignoring data after the end of the mp4 audio data: \(status)", category: .generic)
            ignoresTrailingData = true
            return noErr
        }
        return status
    }

    private func isParsedDataPastMp4AudioData() -> Bool {
        guard fileHint == kAudioFileM4AType || fileHint == kAudioFileMPEG4Type,
              let readingEntry = playerContext.audioReadingEntry
        else { return false }
        readingEntry.lock.lock()
        let streamState = readingEntry.audioStreamState
        let dataOffset = streamState.dataOffset
        let dataByteCount = streamState.dataByteCount
        readingEntry.lock.unlock()
        return Self.isPastMp4AudioData(byteOffset: parserByteOffset, dataOffset: dataOffset, dataByteCount: dataByteCount)
    }

    /// Whether the stream reached the end of the audio data of an MP4 stream
    ///
    /// - parameter byteOffset: The stream byte offset up to which data has been passed to the parser
    /// - parameter dataOffset: The stream byte offset of the audio data
    /// - parameter dataByteCount: The size of the audio data, if known
    static func isPastMp4AudioData(byteOffset: Int64, dataOffset: UInt64, dataByteCount: UInt64?) -> Bool {
        guard dataOffset > 0, let dataByteCount, dataByteCount > 0 else { return false }
        return byteOffset > Int64(dataOffset + dataByteCount)
    }
    
    /// Flushes any remaining packets from the AudioFileStream parser.
    ///
    /// This must be called at the end of a stream to ensure the final packet is delivered,
    /// particularly important for formats like FLAC that use sync words to determine packet boundaries.
    ///
    /// As documented in AudioFileStream.h:
    /// "At the end of the stream, this function must be called once with null data pointer
    /// and zero data byte size to flush any remaining packets out of the parser."
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.
    func flushRemainingPackets() -> OSStatus {
        // Ogg Vorbis doesn't need flushing (handled internally)
        if isProcessingOggVorbis || ignoresTrailingData {
            return noErr
        }
        
        guard let stream = audioFileStream else { return noErr }
        
        // Call AudioFileStreamParseBytes with 0 bytes and nil data to flush the final packet
        let status = AudioFileStreamParseBytes(stream, 0, nil, [])
        
        if status != noErr {
            Logger.debug("Failed to flush AudioFileStream packets: \(status)", category: .generic)
        }
        
        return status
    }

    /// Ends the stream of the reading entry: delivers the parser's last packets and the frames the
    /// converter still holds (decoder delay, resampler latency), releases the frames held back but the
    /// padding, and counts them to the entry.
    ///
    /// Call it before the entry's last queued frame is set.
    func finishStream() {
        if isProcessingOggVorbis { return }
        let flushStatus = flushRemainingPackets()
        if flushStatus != noErr {
            Logger.debug("Failed to flush remaining packets at EOF: \(flushStatus)", category: .generic)
        }
        guard let converter = audioConverter,
              playerContext.audioReadingEntry?.audioStreamState.processedDataFormat == true
        else { return }
        drain(converter)
        releaseHeldBackFrames()
        AudioConverterReset(converter)
    }

    /// Decodes what the converter holds after its last input.
    private func drain(_ converter: AudioConverterRef) {
        var convertInfo = AudioConvertInfo(done: false, numberOfPackets: 0, packDescription: nil, endOfInput: true)
        var drained = false
        while !drained, let space = waitForFreeSpace() {
            let result = decode(with: converter, convertInfo: &convertInfo, into: space)
            guard result.status == noErr else {
                Logger.debug("Failed to drain the audio converter: \(result.status)", category: .generic)
                return
            }
            // the converter is empty once it fills less than it was given
            drained = result.frames < space.count
        }
    }

    func processSeek() {
        guard let readingEntry = playerContext.audioReadingEntry else {
            return
        }
        
        // If processing Ogg Vorbis, use the Ogg Vorbis processor
        if isProcessingOggVorbis {
            oggVorbisProcessor.processSeek()
            return
        }
        
        guard let stream = audioFileStream else { return }

        guard readingEntry.calculatedBitrate() > 0.0 || (playerContext.audioPlayingEntry?.length ?? 0) > 0 else {
            return
        }

        let dataOffset = Double(readingEntry.audioStreamState.dataOffset)
        let dataLengthInBytes = Double(readingEntry.audioDataLengthBytes())
        let entryDuration = readingEntry.duration()
        let duration = entryDuration < readingEntry.progress && entryDuration > 0 ? readingEntry.progress : entryDuration
      
        guard duration > 0.0 else { return }

        var seekByteOffset = Int64(dataOffset + (readingEntry.seekRequest.time / duration) * dataLengthInBytes)

        if seekByteOffset > readingEntry.length - (2 * Int(readingEntry.processedPacketsState.bufferSize)) {
            seekByteOffset = Int64(readingEntry.length - (2 * Int(readingEntry.processedPacketsState.bufferSize)))
        }

        readingEntry.lock.lock()
        readingEntry.seekTime = readingEntry.seekRequest.time
        readingEntry.lock.unlock()

        let bitrate = readingEntry.calculatedBitrate()
        let exactByteOffset = seekToExactFrame(stream: stream, entry: readingEntry)
        // An exact seek lands on the requested time. Otherwise a FLAC offset is a proportional guess,
        // and the frame reached there tells the actual position.
        correctSeekTimeFromNextFlacFrame = exactByteOffset == nil
            && readingEntry.audioStreamFormat.mFormatID == kAudioFormatFLAC
        if let exactByteOffset {
            seekByteOffset = exactByteOffset
        } else if readingEntry.packetDuration > 0, bitrate > 0 {
            var ioFlags = AudioFileStreamSeekFlags(rawValue: 0)
            var packetsAlignedByteOffset: Int64 = 0
            let seekPacket = Int64(floor(readingEntry.seekRequest.time / readingEntry.packetDuration))

            let seekStatus = AudioFileStreamSeek(stream, seekPacket, &packetsAlignedByteOffset, &ioFlags)
            let dataOffset = Int64(readingEntry.audioStreamState.dataOffset)
            if seekStatus == noErr, !ioFlags.contains(.offsetIsEstimated) {
                let delta = Double((seekByteOffset - dataOffset) - packetsAlignedByteOffset) / (bitrate * 8)
                readingEntry.lock.lock()
                readingEntry.seekTime -= delta
                readingEntry.lock.unlock()
                seekByteOffset = packetsAlignedByteOffset + dataOffset
            }
        }

        if let converted = audioConverter {
            AudioConverterReset(converted)
        }

        readingEntry.reset()
        readingEntry.seek(at: Int(seekByteOffset))
        parserByteOffset = seekByteOffset
        ignoresTrailingData = false
        rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
        playerContext.setInternalState(to: .waitingForDataAfterSeek)
        rendererContext.resetBuffers()
    }

    /// Seeks the parser to the packet a `SeekPlan` resumes from, when the stream maps packets to
    /// exact byte offsets, and has the trimmer drop the frames before the requested time, so that
    /// playback resumes on the requested frame and the entry's `seekTime` is exact.
    ///
    /// Otherwise the position after the seek is not known exactly, and trimming stops.
    ///
    /// - Returns: The byte offset to read from, or `nil` when the offset would only be estimated.
    private func seekToExactFrame(stream: AudioFileStreamID, entry: AudioEntry) -> Int64? {
        guard trimmer != nil,
              let plan = SeekPlan(time: entry.seekRequest.time,
                                  format: entry.audioStreamFormat,
                                  primingFrames: entry.audioStreamState.gaplessInfo?.primingFrames ?? 0)
        else {
            trimmer?.lose()
            return nil
        }
        var flags = AudioFileStreamSeekFlags(rawValue: 0)
        var byteOffset: Int64 = 0
        let status = AudioFileStreamSeek(stream, plan.packet, &byteOffset, &flags)
        if plan.packet == 0 {
            // the first packet starts the audio data, however the parser flags its offset
            byteOffset = 0
        } else if status != noErr || flags.contains(.offsetIsEstimated) {
            trimmer?.lose()
            updateTailTrim(entry: entry)
            return nil
        }
        trimmer?.seek(to: plan)
        updateTailTrim(entry: entry)
        return byteOffset + Int64(entry.audioStreamState.dataOffset)
    }

    /// Picks how the padding at the end of the stream is left out, from its gapless info and whether
    /// the trimmer knows the position of the decoded frames.
    private func updateTailTrim(entry: AudioEntry) {
        let format = entry.audioStreamFormat
        guard let info = entry.audioStreamState.gaplessInfo, format.mSampleRate > 0 else {
            tailTrim = .none
            return
        }
        let ratio = outputAudioFormat.mSampleRate / format.mSampleRate
        if info.origin == .assumed {
            // the padding fills up the last packet and covers the encoder delay
            tailTrim = .silence(limit: Int((Double(Int(format.mFramesPerPacket) + info.primingFrames) * ratio).rounded()))
        } else if trimmer?.position == nil, info.remainderFrames > 0 {
            tailTrim = .frames(Int((Double(info.remainderFrames) * ratio).rounded()))
        } else {
            tailTrim = .none
        }
    }

    /// Creates an `AudioConverter` instance to be used for converting the remote audio data to the canonical audio format
    ///
    /// - parameter fromFormat: An `AudioStreamBasicDescription` indicating the format of the remote audio
    /// - parameter toFormat: An `AudioStreamBasicDescription` indicating the local format in which the fromFormat will be converted to.
    func createAudioConverter(from fromFormat: AudioStreamBasicDescription, to toFormat: AudioStreamBasicDescription) {
        var inputFormat = fromFormat
        if let converter = audioConverter {
            if memcmp(&inputFormat, &self.inputFormat, MemoryLayout<AudioStreamBasicDescription>.size) == 0 {
                AudioConverterReset(converter)
                return
            }
        }
        disposeAudioConverter()

        var classDesc = AudioClassDescription()
        var outputFormat = toFormat
        if getHardwareCodecClassDescription(formatId: inputFormat.mFormatID, classDesc: &classDesc) {
            AudioConverterNewSpecific(&inputFormat, &outputFormat, 1, &classDesc, &audioConverter)
        }

        if audioConverter == nil {
            let audioConverterStatus = AudioConverterNew(&inputFormat, &outputFormat, &audioConverter)
            guard audioConverterStatus == noErr else {
                let audioConverterError = AudioConverterError(osstatus: audioConverterStatus)
                fileStreamCallback?(.raiseError(.audioSystemError(.converterError(audioConverterError))))
                return
            }
        }
        self.inputFormat = inputFormat
        assignMagicCookieToConverterIfNeeded()
    }

    private func assignMagicCookieToConverterIfNeeded() {
        // magic cookie info
        if let fileStream = audioFileStream {
            var cookieSize: UInt32 = 0
            guard AudioFileStreamGetPropertyInfo(fileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, nil) == noErr else {
                return
            }
            var cookie: [UInt8] = Array(repeating: 0, count: Int(cookieSize))
            guard AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &cookie) == noErr else {
                return
            }
            guard let converter = audioConverter else {
                fileStreamCallback?(.raiseError(.audioSystemError(.fileStreamError(.unknownError))))
                return
            }
            guard AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, cookieSize, cookie) == noErr else {
                fileStreamCallback?(.raiseError(.audioSystemError(.fileStreamError(.unknownError))))
                return
            }
        }
    }

    /// Disposes the `AudioConverter` instance, if any.
    private func disposeAudioConverter() {
        guard let converter = audioConverter else { return }
        AudioConverterDispose(converter)
        audioConverter = nil
    }

    /// Parses any relevant properties as received by the opened `AudioFileStream`
    ///
    /// - parameter fileStream: An instance of `AudioFileStreamID` that is used to get information from.
    /// - parameter propertyId: A value of `AudioFileStreamPropertyID` indicating the file stream property.
    /// - parameter flags: A value of `UnsafeMutablePointer<AudioFileStreamPropertyFlags>`

    func propertyListenerProc(fileStream: AudioFileStreamID,
                              propertyId: AudioFileStreamPropertyID,
                              flags _: UnsafeMutablePointer<AudioFileStreamPropertyFlags>)
    {
        guard let entry = playerContext.audioReadingEntry else { return }
        switch propertyId {
        case kAudioFileStreamProperty_DataOffset:
            processDataOffset(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_FileFormat:
            processFileFormat(fileStream: fileStream)
        case kAudioFileStreamProperty_DataFormat:
            processDataFormat(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_AudioDataByteCount:
            processDataByteCount(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_AudioDataPacketCount:
            processAudioDataPacketCount(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_BitRate:
            processBitRate(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_ReadyToProducePackets:
            // check converter for discontinuous stream
            assignMagicCookieToConverterIfNeeded()
            processPacketUpperBoundAndMaxPacketSize(entry: entry, fileStream: fileStream)
            processReadyToProducePackets(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_FormatList:
            processFormatList(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_PacketTableInfo:
            processPacketTableInfo(entry: entry, fileStream: fileStream)
        default:
            break
        }
    }

    // MARK: AudioFileStream properties Processing

    private func processDataOffset(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var offset: UInt64 = 0
        fileStreamGetProperty(value: &offset, fileStream: fileStream, propertyId: kAudioFileStreamProperty_DataOffset)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.processedDataFormat = true
        entry.audioStreamState.dataOffset = offset
    }

    private func processReadyToProducePackets(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var packetCount: UInt64 = 0
        var packetCountSize = UInt32(MemoryLayout.size(ofValue: packetCount))
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_AudioDataPacketCount, &packetCountSize, &packetCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataPacketCount = Double(packetCount)
        resolveGaplessInfo(entry: entry, packetCount: packetCount)
        let entryFormatID = entry.audioStreamFormat.mFormatID
        let isFLAC = entryFormatID == kAudioFormatFLAC
        if entryFormatID != kAudioFormatLinearPCM && !isFLAC {
            discontinuous = true
        }
    }

    /// Resolves the gapless info once the stream's format and packet table are known, and starts trimming.
    /// Called with the entry locked.
    private func resolveGaplessInfo(entry: AudioEntry, packetCount: UInt64) {
        let format = entry.audioStreamFormat
        let info = GaplessInfoResolver.resolve(format: format,
                                               packetCount: packetCount > 0 ? packetCount : nil,
                                               packetTable: packetTable,
                                               fileType: fileType,
                                               assumeEncoderDelay: assumeEncoderDelay)
        entry.audioStreamState.gaplessInfo = info
        trimmer = GaplessTrimmer(info: info, sourceSampleRate: format.mSampleRate, outputSampleRate: outputAudioFormat.mSampleRate)
        updateTailTrim(entry: entry)
    }

    private func processFileFormat(fileStream: AudioFileStreamID) {
        var fileFormat: [UInt8] = Array(repeating: 0, count: 4)
        var size = UInt32(4)
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_FileFormat, &size, &fileFormat)
        if let stringFileFormat = String(data: Data(fileFormat), encoding: .utf8) {
            currentFileFormat = stringFileFormat
        }
        fileType = fileFormat.withUnsafeBytes { $0.load(as: AudioFileTypeID.self) }
    }

    private func processDataFormat(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioStreamFormat = AudioStreamBasicDescription()
        entry.lock.lock(); defer { entry.lock.unlock() }
        if !entry.audioStreamState.processedDataFormat {
            fileStreamGetProperty(value: &audioStreamFormat, fileStream: fileStream, propertyId: kAudioFileStreamProperty_DataFormat)

            if entry.audioStreamFormat.mFormatID == 0 {
                entry.audioStreamFormat = audioStreamFormat
            }

            entry.sampleRate = Float(audioStreamFormat.mSampleRate)
            entry.packetDuration = Double(audioStreamFormat.mFramesPerPacket) / Double(entry.sampleRate)

            var packetBufferSize: UInt32 = 0
            var status = fileStreamGetProperty(value: &packetBufferSize,
                                               fileStream: fileStream,
                                               propertyId: kAudioFileStreamProperty_PacketSizeUpperBound)
            if status != 0 || packetBufferSize == 0 {
                status = fileStreamGetProperty(value: &packetBufferSize,
                                               fileStream: fileStream,
                                               propertyId: kAudioFileStreamProperty_MaximumPacketSize)
                if status != 0 || packetBufferSize == 0 {
                    packetBufferSize = 2048 // default value
                }
            }

            entry.processedPacketsState.bufferSize = packetBufferSize

            if !fileFormatsForDelayedConverterCreation.contains(currentFileFormat) {
                createAudioConverter(from: entry.audioStreamFormat, to: outputAudioFormat)
            }
        }
    }

    private func processPacketUpperBoundAndMaxPacketSize(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var packetBufferSize: UInt32 = 0
        var status = fileStreamGetProperty(value: &packetBufferSize,
                                           fileStream: fileStream,
                                           propertyId: kAudioFileStreamProperty_PacketSizeUpperBound)
        if status != 0 || packetBufferSize == 0 {
            status = fileStreamGetProperty(value: &packetBufferSize,
                                           fileStream: fileStream,
                                           propertyId: kAudioFileStreamProperty_MaximumPacketSize)
            if status != 0 || packetBufferSize == 0 {
                packetBufferSize = 2048 // default value
            }
        }
        entry.lock.withLock {
            entry.processedPacketsState.bufferSize = packetBufferSize
        }
    }

    private func processDataByteCount(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioDataByteCount: UInt64 = 0
        fileStreamGetProperty(value: &audioDataByteCount, fileStream: fileStream, propertyId: kAudioFileStreamProperty_AudioDataByteCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataByteCount = audioDataByteCount
    }

    private func processAudioDataPacketCount(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioDataPacketCount: UInt64 = 0
        fileStreamGetProperty(value: &audioDataPacketCount, fileStream: fileStream, propertyId: kAudioFileStreamProperty_AudioDataPacketCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataPacketOffset = audioDataPacketCount
    }

    private func processBitRate(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var bitRate: UInt32 = 0
        let status = fileStreamGetProperty(value: &bitRate, fileStream: fileStream, propertyId: kAudioFileStreamProperty_BitRate)
        guard status == noErr else { return }
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.bitRate = Double(bitRate)
    }

    private func processPacketTableInfo(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var pti = AudioFilePacketTableInfo(mNumberValidFrames: 0,
                                           mPrimingFrames: 0,
                                           mRemainderFrames: 0)
        let status = fileStreamGetProperty(value: &pti, fileStream: fileStream, propertyId: kAudioFileStreamProperty_PacketTableInfo)
        guard status == noErr else { return }
        // used once the stream is ready to produce packets, when its format is final
        packetTable = pti
    }

    private func processFormatList(entry: AudioEntry, fileStream: AudioFileStreamID) {
        let info = fileStreamGetPropertyInfo(fileStream: fileStream, propertyId: kAudioFileStreamProperty_FormatList)
        guard info.status == noErr, info.size > 0 else { return }

        let itemStride = MemoryLayout<AudioFormatListItem>.stride
        let itemCount = Int(info.size) / itemStride
        guard itemCount > 0 else { return }

        var list = [AudioFormatListItem](repeating: AudioFormatListItem(), count: itemCount)
        var size = UInt32(itemCount * itemStride)
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_FormatList, &size, &list)

        var chosenASBD: AudioStreamBasicDescription?
        for i in 0..<itemCount {
            let asbd = list[i].mASBD
            let formatId = asbd.mFormatID
            if formatId == kAudioFormatMPEG4AAC_HE || formatId == kAudioFormatMPEG4AAC_HE_V2 {
                chosenASBD = asbd
                break
            }
            if chosenASBD == nil {
                chosenASBD = asbd
            }
        }

        if let asbd = chosenASBD {
            entry.lock.withLock { entry.audioStreamFormat = asbd }
            if fileFormatsForDelayedConverterCreation.contains(currentFileFormat) {
                createAudioConverter(from: asbd, to: outputAudioFormat)
            }
        }
    }

    // MARK: Packets Proc

    func propertyPacketsProc(
        inNumberBytes: UInt32,
        inNumberPackets: UInt32,
        inInputData: UnsafeRawPointer,
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard let entry = playerContext.audioReadingEntry else { return }
        guard entry.audioStreamState.processedDataFormat else { return }

        guard let converter = audioConverter else {
            Logger.error("Couldn't find audio converter", category: .audioRendering)
            return
        }

        if let playingEntry = playerContext.audioPlayingEntry,
           playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0
        {
            fileStreamCallback?(.processSource)
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
            return
        }

        // reset discontinuity
        discontinuous = false

        if correctSeekTimeFromNextFlacFrame {
            correctSeekTimeFromFlacFrame(
                entry: entry,
                inInputData: inInputData,
                inNumberBytes: inNumberBytes,
                inPacketDescriptions: inPacketDescriptions
            )
        }

        var convertInfo = AudioConvertInfo(
            done: false,
            numberOfPackets: inNumberPackets,
            packDescription: inPacketDescriptions
        )
        convertInfo.audioBuffer.mData = UnsafeMutableRawPointer(mutating: inInputData)
        convertInfo.audioBuffer.mDataByteSize = inNumberBytes
        if let playingAudioStreamFormat = playerContext.audioPlayingEntry?.audioStreamFormat {
            convertInfo.audioBuffer.mNumberChannels = playingAudioStreamFormat.mChannelsPerFrame
        }

        updateProcessedPackets(
            inPacketDescriptions: inPacketDescriptions,
            inNumberPackets: inNumberPackets
        )

        // `.processed`: the free space is full and packets are left, so wait for the renderer and go on.
        // `.done`: all packets of this callback are decoded.
        var status = AudioConvertStatus.processed.rawValue
        while status == AudioConvertStatus.processed.rawValue, let space = waitForFreeSpace() {
            status = decode(with: converter, convertInfo: &convertInfo, into: space).status
        }
        if status != AudioConvertStatus.processed.rawValue, status != AudioConvertStatus.done.rawValue {
            raiseCodecError(resetting: converter)
        }
    }

    /// A contiguous run of free frames in the renderer buffer
    private struct FreeSpace {
        let start: UInt32
        let count: UInt32
    }

    /// Returns the free frames that follow the used ones, up to the end of the buffer or, when the used
    /// frames wrap around, up to their start. Waits for the renderer while the buffer is full.
    ///
    /// - Returns: `nil` when decoding has to stop: the player is stopping or a seek is pending.
    private func waitForFreeSpace() -> FreeSpace? {
        var space = freeSpace()
        while space == nil, !mustStopDecoding() {
            rendererContext.waiting.write { $0 = true }
            rendererContext.packetsSemaphore.wait()
            rendererContext.waiting.write { $0 = false }
            space = freeSpace()
        }
        return space
    }

    /// The free frames that follow the used ones, or `nil` when the buffer is full.
    private func freeSpace() -> FreeSpace? {
        rendererContext.lock.lock()
        let bufferContext = rendererContext.bufferContext
        // frames held back are written: free space starts after them
        let used = bufferContext.frameUsedCount + bufferContext.framePendingCount
        let start = bufferContext.frameStartIndex
        let total = bufferContext.totalFrameCount
        rendererContext.lock.unlock()

        guard used < total else { return nil }
        let end = (start + used) % total
        return FreeSpace(start: end, count: end >= start ? total - end : start - end)
    }

    /// Whether decoding has to stop instead of waiting for the renderer: the player is stopping, or
    /// a seek is pending, which is then handed to the source queue.
    private func mustStopDecoding() -> Bool {
        if playerContext.internalState == .disposed
            || playerContext.internalState == .pendingNext
            || playerContext.internalState == .stopped
        {
            return true
        }

        if let playingEntry = playerContext.audioPlayingEntry,
           playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0
        {
            fileStreamCallback?(.processSource)
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
            return true
        }
        return false
    }

    /// Decodes into the given free frames and commits the frames the converter wrote that are
    /// inside the stream's audio.
    ///
    /// - Returns: The status of `AudioConverterFillComplexBuffer`: `.done` when the input is used up,
    ///   `.processed` when the free frames are full and input is left (or, while draining, when the
    ///   converter has nothing more to give), anything else is an error. And the frames the
    ///   converter wrote, before trimming.
    private func decode(with converter: AudioConverterRef,
                        convertInfo: inout AudioConvertInfo,
                        into space: FreeSpace) -> (status: OSStatus, frames: UInt32)
    {
        let bufferList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { bufferList.unsafeMutablePointer.deallocate() }
        var framesDecoded = space.count
        prefillLocalBufferList(bufferList: bufferList,
                               dataOffset: Int(space.start * rendererContext.bufferContext.sizeInBytes),
                               framesToDecode: framesDecoded)
        let status = AudioConverterFillComplexBuffer(converter,
                                                     _converterCallback,
                                                     &convertInfo,
                                                     &framesDecoded,
                                                     bufferList.unsafeMutablePointer,
                                                     nil)
        if status == AudioConvertStatus.done.rawValue || status == AudioConvertStatus.processed.rawValue {
            commit(trim(framesDecoded, at: space.start))
            return (status, framesDecoded)
        }
        return (status, 0)
    }

    /// Drops the decoded frames outside the stream's audio, moving the kept ones to `start`.
    /// The frames are not committed yet, so the renderer doesn't read them while they move.
    ///
    /// - Returns: The number of frames kept.
    private func trim(_ frames: UInt32, at start: UInt32) -> UInt32 {
        guard let split = trimmer?.admit(Int(frames)) else { return frames }
        if split.drop > 0, split.keep > 0, let mData = rendererContext.audioBuffer.mData {
            let frameSize = Int(rendererContext.bufferContext.sizeInBytes)
            let kept = mData + Int(start) * frameSize
            memmove(kept, kept + split.drop * frameSize, split.keep * frameSize)
        }
        return UInt32(split.keep)
    }

    /// Resets the converter and raises `.codecError`.
    ///
    /// A failed fill can leave the converter holding a span of `inInputData`, which is freed once the
    /// packets proc returns; resetting drops it, as `processSeek()` does.
    ///
    /// - parameter converter: The `AudioConverterRef` that failed.
    private func raiseCodecError(resetting converter: AudioConverterRef) {
        AudioConverterReset(converter)
        fileStreamCallback?(.raiseError(.codecError))
    }

    /// Replaces the seek time with the start time of the first frame received after a FLAC seek.
    ///
    /// `processSeek()` jumps to a byte offset proportional to the requested time, but FLAC is variable
    /// bitrate: the frame found there can be seconds away from that time, and the error would carry
    /// on into `progress` until the end of the track.
    private func correctSeekTimeFromFlacFrame(
        entry: AudioEntry,
        inInputData: UnsafeRawPointer,
        inNumberBytes: UInt32,
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        correctSeekTimeFromNextFlacFrame = false
        let packetStart = Int(inPacketDescriptions?.pointee.mStartOffset ?? 0)
        guard packetStart < Int(inNumberBytes) else { return }
        let packet = UnsafeRawBufferPointer(start: inInputData + packetStart, count: Int(inNumberBytes) - packetStart)

        entry.lock.lock(); defer { entry.lock.unlock() }
        let format = entry.audioStreamFormat
        guard format.mSampleRate > 0,
              let sampleNumber = FlacFrameHeader.firstSampleNumber(in: packet, nominalBlockSize: format.mFramesPerPacket)
        else { return }
        entry.seekTime = Double(sampleNumber) / format.mSampleRate
    }

    /// Fills the `AudioBuffer` with data as required
    ///
    /// - parameter list: An `UnsafeMutableAudioBufferListPointer` object representing the buffer list be filled with data
    /// - parameter dataOffset: An `Int` value indicating any offset to be applied to the buffer data
    /// - parameter framesToDecode: An `UInt32` value indicating the frames to be decoded, used in calculating the data size of the buffer.
    @inline(__always)
    private func prefillLocalBufferList(
        bufferList: UnsafeMutableAudioBufferListPointer,
        dataOffset: Int,
        framesToDecode: UInt32
    ) {
        if let mData = rendererContext.audioBuffer.mData {
            bufferList[0].mData = dataOffset > 0 ? mData + dataOffset : mData
        }
        bufferList[0].mDataByteSize = framesToDecode * rendererContext.bufferContext.sizeInBytes
        bufferList[0].mNumberChannels = rendererContext.audioBuffer.mNumberChannels
    }

    /// Hands the frames written after the used ones to the renderer and the reading entry, all but the
    /// last `holdbackFrames` of them.
    ///
    /// - parameter frames: The frames written after those already written.
    private func commit(_ frames: UInt32) {
        rendererContext.lock.lock()
        let bufferContext = rendererContext.bufferContext
        let pending = bufferContext.framePendingCount + frames
        let released = pending > holdbackFrames ? pending - holdbackFrames : 0
        bufferContext.framePendingCount = pending - released
        bufferContext.frameUsedCount += released
        rendererContext.lock.unlock()
        addQueuedFrames(released)
    }

    /// At the end of a stream: hands the frames held back to the renderer, leaving out the padding.
    /// Frames are never taken back from the renderer, which may be reading them.
    private func releaseHeldBackFrames() {
        rendererContext.lock.lock()
        let bufferContext = rendererContext.bufferContext
        let pending = bufferContext.framePendingCount
        var padding: UInt32 = 0
        switch tailTrim {
        case .none:
            break
        case let .frames(count):
            padding = min(pending, UInt32(count))
        case let .silence(limit):
            if pending > 0, let mData = rendererContext.audioBuffer.mData {
                let first = (bufferContext.frameStartIndex + bufferContext.frameUsedCount) % bufferContext.totalFrameCount
                let samplesPerFrame = Int(bufferContext.sizeInBytes) / MemoryLayout<Float>.size
                let samples = mData.assumingMemoryBound(to: Float.self)
                let peaks = (0 ..< Int(pending)).map { offset -> Float in
                    let frame = (Int(first) + offset) % Int(bufferContext.totalFrameCount)
                    return (0 ..< samplesPerFrame).reduce(Float(0)) { max($0, abs(samples[frame * samplesPerFrame + $1])) }
                }
                padding = UInt32(TrailingSilence.count(peaks: peaks, limit: limit))
            }
        }
        let released = pending - padding
        bufferContext.frameUsedCount += released
        bufferContext.framePendingCount = 0
        rendererContext.lock.unlock()
        addQueuedFrames(released)
    }

    private func addQueuedFrames(_ frames: UInt32) {
        guard frames > 0, let entry = playerContext.audioReadingEntry else { return }
        entry.lock.withLock { entry.framesState.queued += Int(frames) }
    }

    @inline(__always)
    private func updateProcessedPackets(
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?,
        inNumberPackets: UInt32
    ) {
        guard let inPacketDescriptions = inPacketDescriptions else { return }
        guard let readingEntry = playerContext.audioReadingEntry else { return }
        let processedPackCount = readingEntry.processedPacketsState.count
        if processedPackCount < maxCompressedPacketForBitrate {
            let count = min(Int(inNumberPackets), maxCompressedPacketForBitrate - Int(processedPackCount))
            for i in 0 ..< count {
                let packet = inPacketDescriptions[i]
                let packetSize: UInt32 = packet.mDataByteSize
                readingEntry.lock.lock()
                readingEntry.processedPacketsState.sizeTotal += packetSize
                readingEntry.processedPacketsState.count += 1
                readingEntry.lock.unlock()
            }
        }
    }
}

// MARK: - AudioFileStream proc method

private func _propertyListenerProc(
    clientData: UnsafeMutableRawPointer,
    fileStream: AudioFileStreamID,
    propertyId: AudioFileStreamPropertyID,
    flags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>
) {
    let processor = clientData.to(type: AudioFileStreamProcessor.self)
    processor.propertyListenerProc(fileStream: fileStream,
                                   propertyId: propertyId,
                                   flags: flags)
}

private func _propertyPacketsProc(
    clientData: UnsafeMutableRawPointer,
    inNumberBytes: UInt32,
    inNumberPackets: UInt32,
    inInputData: UnsafeRawPointer,
    inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
) {
    let processor = clientData.to(type: AudioFileStreamProcessor.self)
    processor.propertyPacketsProc(inNumberBytes: inNumberBytes,
                                  inNumberPackets: inNumberPackets,
                                  inInputData: inInputData,
                                  inPacketDescriptions: inPacketDescriptions)
}

// MARK: - AudioConverterFillComplexBuffer callback method

private func _converterCallback(
    inAudioConverter _: AudioConverterRef,
    ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    ioData: UnsafeMutablePointer<AudioBufferList>,
    outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let convertInfo = inUserData?.assumingMemoryBound(to: AudioConvertInfo.self) else { return 0 }

    // no packets and no error is the end of input: the converter outputs what it holds
    if convertInfo.pointee.endOfInput {
        ioNumberDataPackets.pointee = 0
        ioData.pointee.mBuffers.mDataByteSize = 0
        return noErr
    }

    // we need to tell the converter to stop converting after it should stop converting
    if convertInfo.pointee.done {
        ioNumberDataPackets.pointee = 0
        return AudioConvertStatus.done.rawValue
    }
    // calculate the input buffer
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers = convertInfo.pointee.audioBuffer

    // output the packet descriptions
    if outDataPacketDescription != nil {
        outDataPacketDescription?.pointee = convertInfo.pointee.packDescription
    }

    ioNumberDataPackets.pointee = convertInfo.pointee.numberOfPackets
    convertInfo.pointee.done = true

    return AudioConvertStatus.processed.rawValue
}

// MARK: HardwareCodedClass method

private func getHardwareCodecClassDescription(formatId: UInt32, classDesc: UnsafeMutablePointer<AudioClassDescription>) -> Bool {
    #if os(iOS)
        var size: UInt32 = 0
        let formatIdSize = UInt32(MemoryLayout.size(ofValue: formatId))
        var id = formatId
        if AudioFormatGetPropertyInfo(kAudioFormatProperty_Decoders, formatIdSize, &id, &size) != noErr {
            return false
        }
        let count = Int(size) / MemoryLayout<AudioClassDescription>.size
        var encoderDescriptions = Array(repeating: AudioClassDescription(), count: count)
        if AudioFormatGetProperty(kAudioFormatProperty_Decoders, formatIdSize, &id, &size, &encoderDescriptions) != noErr {
            return false
        }

        for item in encoderDescriptions where item.mManufacturer == kAppleHardwareAudioCodecManufacturer {
            classDesc.pointee = item
            return true
        }
    #endif
    return false
}
