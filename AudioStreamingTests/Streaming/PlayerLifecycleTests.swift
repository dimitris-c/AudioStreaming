import AVFoundation
import XCTest
@testable import AudioStreaming

/// Drives the real `AudioPlayer` (engine, render thread and file source) through
/// play/stop/queue sequences that depend on the ordering between the caller and `sourceQueue`.
final class PlayerLifecycleTests: XCTestCase {
    private var createdFiles: [URL] = []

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

    // MARK: Helpers

    private func makePlayer() -> (AudioPlayer, PlayerEventRecorder) {
        let player = AudioPlayer()
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        return (player, recorder)
    }

    private func makeToneFile(seconds: Double) throws -> URL {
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
    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

private final class PlayerEventRecorder: AudioPlayerDelegate {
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
