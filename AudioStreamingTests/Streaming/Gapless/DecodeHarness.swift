import AVFoundation
import XCTest
@testable import AudioStreaming

/// A source that never delivers data on its own: the harness feeds the processor directly.
final class StubAudioSource: CoreAudioStreamSource {
    var position = 0
    let length: Int
    weak var delegate: AudioStreamSourceDelegate?
    let audioFileHint: AudioFileTypeID
    let underlyingQueue = DispatchQueue(label: "gapless.tests.stub-source")

    init(length: Int, audioFileHint: AudioFileTypeID) {
        self.length = length
        self.audioFileHint = audioFileHint
    }

    func close() {}
    func suspend() {}
    func resume() {}
    func seek(at offset: Int) { position = offset }
}

/// The fixtures in `Streaming/Gapless/fixtures`, see `make-fixtures.sh` there.
enum GaplessFixture {
    static let sampleRate = 44100.0

    static func data(_ name: String) throws -> Data {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let url = try XCTUnwrap(Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "fixtures"),
                                "missing fixture \(name)")
        return try Data(contentsOf: url)
    }

    static func hint(for name: String) -> AudioFileTypeID {
        switch (name as NSString).pathExtension {
        case "m4a": return kAudioFileM4AType
        case "mp3": return kAudioFileMP3Type
        case "aac": return kAudioFileAAC_ADTSType
        case "flac": return kAudioFileFLACType
        default: return 0
        }
    }

    /// The chirp every fixture encodes, as interleaved stereo frames at 44.1 kHz.
    static func reference(start: Double = 0, duration: Double = 1) -> [Float] {
        let frames = Int((duration * sampleRate).rounded())
        var samples = [Float](repeating: 0, count: frames * 2)
        for frame in 0 ..< frames {
            let t = start + Double(frame) / sampleRate
            samples[frame * 2] = Float(0.5 * sin(2 * .pi * (200 + 900 * t) * t))
            samples[frame * 2 + 1] = Float(0.5 * sin(2 * .pi * (300 + 700 * t) * t))
        }
        return samples
    }
}

/// Drives `AudioFileStreamProcessor` the way `AudioPlayer` does, with a consumer thread standing in
/// for the render callback: it drains the ring buffer and wakes the decoder when it waits for space.
final class DecodeHarness {
    let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: true)!
    let playerContext = AudioPlayerContext()
    let rendererContext: AudioRendererContext
    let processor: AudioFileStreamProcessor

    private let consumeFramesPerPass: UInt32
    private let consumerPause: useconds_t
    private let collectedLock = NSLock()
    private var collected: [Float] = []
    private var errors: [AudioPlayerError] = []

    /// - parameter bufferSeconds: Size of the ring buffer; a small one makes the decoder wait for space often.
    /// - parameter consumeFramesPerPass: Frames the consumer takes per pass, like one render slice.
    /// - parameter consumerPause: Pause between passes, in microseconds.
    init(bufferSeconds: Double, consumeFramesPerPass: UInt32 = 512, consumerPause: useconds_t = 0) {
        let configuration = AudioPlayerConfiguration(bufferSizeInSeconds: bufferSeconds).normalizeValues()
        rendererContext = AudioRendererContext(configuration: configuration, outputAudioFormat: outputFormat)
        processor = AudioFileStreamProcessor(playerContext: playerContext,
                                             rendererContext: rendererContext,
                                             outputAudioFormat: outputFormat.basicStreamDescription)
        self.consumeFramesPerPass = consumeFramesPerPass
        self.consumerPause = consumerPause
        processor.fileStreamCallback = { [weak self] effect in
            if case let .raiseError(error) = effect {
                self?.collectedLock.withLock { self?.errors.append(error) }
            }
        }
        playerContext.setInternalState(to: .playing)
    }

    deinit {
        rendererContext.clean()
    }

    /// Decodes the fixtures back to back, as queued entries, and returns every frame the decoder committed.
    func decode(_ names: [String], chunkSize: Int = 4096) throws -> [Float] {
        let fixtures = try names.map { (name: $0, data: try GaplessFixture.data($0)) }
        let decoderFinished = Atomic<Bool>(false)
        let consumerDone = DispatchSemaphore(value: 0)

        Thread.detachNewThread { [self] in
            consume(until: { decoderFinished.value })
            consumerDone.signal()
        }

        for fixture in fixtures {
            let source = StubAudioSource(length: fixture.data.count, audioFileHint: GaplessFixture.hint(for: fixture.name))
            let entry = AudioEntry(source: source, entryId: AudioEntryId(id: fixture.name), outputAudioFormat: outputFormat)
            playerContext.entriesLock.withLock {
                playerContext.audioReadingEntry = entry
                if playerContext.audioPlayingEntry == nil { playerContext.audioPlayingEntry = entry }
            }
            processor.closeFileStreamIfNeeded()
            XCTAssertEqual(processor.openFileStream(with: source.audioFileHint), noErr)

            var offset = 0
            while offset < fixture.data.count {
                let chunk = fixture.data.subdata(in: offset ..< min(offset + chunkSize, fixture.data.count))
                let status = processor.parseFileStreamBytes(data: chunk)
                XCTAssertEqual(status, noErr, "parse failed for \(fixture.name) at \(offset)")
                offset += chunkSize
            }
            endOfStream()
        }
        processor.closeFileStreamIfNeeded()

        decoderFinished.write { $0 = true }
        consumerDone.wait()
        return collectedLock.withLock { collected }
    }

    var raisedErrors: [AudioPlayerError] {
        collectedLock.withLock { errors }
    }

    /// What `AudioPlayer.endOfFileOccurred` does with the processor at the end of an entry.
    private func endOfStream() {
        _ = processor.flushRemainingPackets()
    }

    private func consume(until finished: () -> Bool) {
        let frameSize = Int(rendererContext.bufferContext.sizeInBytes)
        let floatsPerFrame = frameSize / MemoryLayout<Float>.size
        var drained = false
        while !drained {
            rendererContext.lock.lock()
            let context = rendererContext.bufferContext
            let used = context.frameUsedCount
            let start = context.frameStartIndex
            let take = min(used, consumeFramesPerPass)
            if take > 0, let mData = rendererContext.audioBuffer.mData {
                let samples = mData.assumingMemoryBound(to: Float.self)
                let firstPart = min(take, context.totalFrameCount - start)
                var chunk = Array(UnsafeBufferPointer(start: samples + Int(start) * floatsPerFrame, count: Int(firstPart) * floatsPerFrame))
                if firstPart < take {
                    chunk += UnsafeBufferPointer(start: samples, count: Int(take - firstPart) * floatsPerFrame)
                }
                context.frameStartIndex = (start + take) % context.totalFrameCount
                context.frameUsedCount -= take
                collectedLock.withLock { collected += chunk }
            }
            rendererContext.lock.unlock()

            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
            if take == 0 {
                drained = finished()
                if !drained { usleep(50) }
            } else if consumerPause > 0 {
                usleep(consumerPause)
            }
        }
    }
}

extension Array where Element == Float {
    var frameCount: Int { count / 2 }
}
