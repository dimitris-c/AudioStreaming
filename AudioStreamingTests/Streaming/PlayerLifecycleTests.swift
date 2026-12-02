import AVFoundation
import XCTest
@testable import AudioStreaming

/// Drives the real `AudioPlayer` (engine, render thread and file source) through
/// play/stop/queue sequences that depend on the ordering between the caller and `sourceQueue`.
///
/// Runs with the audio unit output; `PlayerLifecycleSampleBufferTests` runs the same tests with the
/// sample buffer output.
class PlayerLifecycleTests: XCTestCase {
    private var createdFiles: [URL] = []

    /// The output the tests' players use
    var outputMode: AudioPlayerOutputMode { .audioUnit }

    override func tearDown() {
        createdFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        createdFiles = []
        super.tearDown()
    }

    func testPlayRightAfterStopStartsPlaying() throws {
        let url = try makeToneFile(seconds: 3)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.duration > 0 })
        // Seek close to the end so the whole file has been read and only the playing entry is left.
        player.seek(to: player.duration - 0.4)
        waitUntil(0.3) { false }

        player.stop()
        XCTAssertEqual(player.state, .stopped)
        player.play(url: url)

        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 },
                      "state \(player.state), events \(recorder.events)")
        XCTAssertTrue(waitUntil(2) { !recorder.finished.isEmpty })
        XCTAssertEqual(recorder.finished.first?.reason, .userAction)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testStopReportsUserAction() throws {
        let url = try makeToneFile(seconds: 3)
        let (player, recorder) = makePlayer()

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        player.stop()

        XCTAssertTrue(waitUntil(2) { !recorder.finished.isEmpty })
        XCTAssertEqual(recorder.finished.map(\.reason), [.userAction])
        XCTAssertEqual(player.state, .stopped)
    }

    func testSecondSeekNearTheEndOfANonFaststartM4aPlays() throws {
        let url = try makeNonFaststartAacFile(seconds: 3)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.duration > 0 })
        let duration = player.duration
        // The first seek lets the source read to the end of the file, so the second one has to
        // read it again from the start.
        player.seek(to: duration - 0.4)
        XCTAssertTrue(waitUntil(2) { abs(player.progress - (duration - 0.4)) < 0.2 }, "progress \(player.progress)")
        waitUntil(0.35) { false }
        player.seek(to: duration - 0.2)

        XCTAssertTrue(waitUntil(3) { recorder.finished.contains { $0.reason == .eof } }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    // MARK: Helpers

    func makePlayer() -> (AudioPlayer, PlayerEventRecorder) {
        let player = AudioPlayer(configuration: .default.with(outputMode: outputMode))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        return (player, recorder)
    }

    func makeToneFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("player-lifecycle-\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ])
        try file.write(from: toneBuffer(format: format, seconds: seconds))
        createdFiles.append(url)
        return url
    }

    /// Writes an AAC .m4a with its moov atom after the mdat, the layout the player has to restructure.
    /// Core Audio writes the moov first, so move it to the end and shift the chunk offsets to match.
    private func makeNonFaststartAacFile(seconds: Double) throws -> URL {
        let written = FileManager.default.temporaryDirectory
            .appendingPathComponent("player-lifecycle-\(UUID().uuidString)-faststart.m4a")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        do {
            let file = try AVAudioFile(forWriting: written, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
            try file.write(from: toneBuffer(format: format, seconds: seconds))
        }
        createdFiles.append(written)

        let data = try Data(contentsOf: written)
        let atoms = topLevelAtoms(in: data)
        let moov = try XCTUnwrap(atoms.first { $0.type == "moov" })
        let mdat = try XCTUnwrap(atoms.first { $0.type == "mdat" })
        XCTAssertLessThan(moov.range.lowerBound, mdat.range.lowerBound)
        var moovData = Data(data[moov.range])
        var stco = try XCTUnwrap(moovData.range(of: Data("stco".utf8))).upperBound
        let count = readUInt32(moovData, at: stco + 4)
        stco += 8
        for index in 0 ..< Int(count) {
            let offset = stco + index * 4
            let shifted = readUInt32(moovData, at: offset) - UInt32(moovData.count)
            withUnsafeBytes(of: shifted.bigEndian) { moovData.replaceSubrange(offset ..< offset + 4, with: $0) }
        }
        var reordered = data
        reordered.removeSubrange(moov.range)
        reordered.append(moovData)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("player-lifecycle-\(UUID().uuidString).m4a")
        try reordered.write(to: url)
        createdFiles.append(url)
        return url
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private func topLevelAtoms(in data: Data) -> [(type: String, range: Range<Int>)] {
        var atoms: [(type: String, range: Range<Int>)] = []
        var offset = 0
        while offset + 8 <= data.count {
            let size = Int(readUInt32(data, at: offset))
            guard size >= 8, offset + size <= data.count else { break }
            atoms.append((String(decoding: data[offset + 4 ..< offset + 8], as: UTF8.self), offset ..< offset + size))
            offset += size
        }
        return atoms
    }

    private func toneBuffer(format: AVAudioFormat, seconds: Double) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0 ..< Int(format.channelCount) {
            let samples = buffer.floatChannelData![channel]
            for frame in 0 ..< Int(frames) {
                samples[frame] = 0.1 * sin(Float(frame) * 2 * .pi * 440 / Float(format.sampleRate))
            }
        }
        return buffer
    }

    @discardableResult
    func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

final class PlayerEventRecorder: AudioPlayerDelegate {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _finished: [(id: String, reason: AudioPlayerStopReason)] = []
    private var _errors: [AudioPlayerError] = []
    private var _started: [String] = []
    private var _cancelled: [AudioEntryId] = []

    var events: [String] { lock.withLock { _events } }
    var finished: [(id: String, reason: AudioPlayerStopReason)] { lock.withLock { _finished } }
    var errors: [AudioPlayerError] { lock.withLock { _errors } }
    var started: [String] { lock.withLock { _started } }
    var cancelled: [AudioEntryId] { lock.withLock { _cancelled } }

    private func log(_ event: String) { lock.withLock { _events.append(event) } }

    func audioPlayerDidStartPlaying(player _: AudioPlayer, with entryId: AudioEntryId) {
        lock.withLock { _started.append(entryId.id) }
        log("start \(entryId.id)")
    }

    func audioPlayerDidFinishBuffering(player _: AudioPlayer, with entryId: AudioEntryId) {
        log("buffered \(entryId.id)")
    }

    func audioPlayerStateChanged(player _: AudioPlayer, with newState: AudioPlayerState, previous: AudioPlayerState) {
        log("state \(previous) -> \(newState)")
    }

    func audioPlayerDidFinishPlaying(player _: AudioPlayer, entryId: AudioEntryId, stopReason: AudioPlayerStopReason,
                                     progress _: Double, duration _: Double)
    {
        lock.withLock { _finished.append((entryId.id, stopReason)) }
        log("finish \(entryId.id) \(stopReason)")
    }

    func audioPlayerUnexpectedError(player _: AudioPlayer, error: AudioPlayerError) {
        lock.withLock { _errors.append(error) }
        log("error \(error)")
    }

    func audioPlayerDidCancel(player _: AudioPlayer, queuedItems: [AudioEntryId]) {
        lock.withLock { _cancelled.append(contentsOf: queuedItems) }
        log("cancel \(queuedItems.map(\.id))")
    }

    func audioPlayerDidReadMetadata(player _: AudioPlayer, metadata _: [String: String]) {}
}

extension AudioPlayerConfiguration {
    /// The configuration with another output mode
    func with(outputMode: AudioPlayerOutputMode) -> AudioPlayerConfiguration {
        AudioPlayerConfiguration(flushQueueOnSeek: flushQueueOnSeek,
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
