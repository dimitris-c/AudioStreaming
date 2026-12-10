import AVFoundation
import XCTest
@testable import AudioStreaming

/// `stop()` followed right away by `play(url:)`, as a player does when the user skips to another
/// item. The new item must start.
final class StopThenPlayTests: XCTestCase {
    private func makeToneFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stop-then-play-\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ])
        let frames = AVAudioFrameCount(44100 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0 ..< 2 {
            let samples = buffer.floatChannelData![channel]
            for frame in 0 ..< Int(frames) {
                samples[frame] = 0.01 * sin(Float(frame) * 2 * .pi * 440 / 44100)
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    private final class StartRecorder: AudioPlayerDelegate {
        var started: [String] = []

        func audioPlayerDidStartPlaying(player _: AudioPlayer, with entryId: AudioEntryId) {
            started.append(entryId.id)
        }

        func audioPlayerDidFinishBuffering(player _: AudioPlayer, with _: AudioEntryId) {}
        func audioPlayerStateChanged(player _: AudioPlayer, with _: AudioPlayerState, previous _: AudioPlayerState) {}
        func audioPlayerDidFinishPlaying(player _: AudioPlayer, entryId _: AudioEntryId, stopReason _: AudioPlayerStopReason, progress _: Double, duration _: Double) {}
        func audioPlayerUnexpectedError(player _: AudioPlayer, error _: AudioPlayerError) {}
        func audioPlayerDidCancel(player _: AudioPlayer, queuedItems _: [AudioEntryId]) {}
        func audioPlayerDidReadMetadata(player _: AudioPlayer, metadata _: [String: String]) {}
    }

    func testPlayRightAfterStopStartsTheNewItem() throws {
        let first = try makeToneFile(seconds: 20)
        let second = try makeToneFile(seconds: 20)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let player = AudioPlayer()
        let recorder = StartRecorder()
        player.delegate = recorder
        defer { player.stop() }

        // The race depends on timing: skip back and forth a few times.
        var current = first
        for round in 0 ..< 6 {
            player.play(url: current)
            XCTAssertTrue(waitUntil(timeout: 5) { player.state == .playing && player.progress > 0.5 },
                          "round \(round): did not play, state \(player.state)")
            current = current == first ? second : first
            player.stop()
            player.play(url: current)
            XCTAssertTrue(waitUntil(timeout: 3) { recorder.started.last == current.absoluteString },
                          "round \(round): the item played after stop() did not start, state \(player.state)")
            XCTAssertTrue(waitUntil(timeout: 3) { player.state == .playing && player.progress > 0.5 },
                          "round \(round): the item played after stop() is stuck, state \(player.state)")
        }
    }

    /// A source pass that was queued before `stop()` (e.g. for incoming stream data) runs before
    /// the stop's cleanup and already starts the new item; the cleanup must leave it alone.
    func testPlayAfterStopWithASourcePassQueuedBefore() throws {
        let first = try makeToneFile(seconds: 20)
        let second = try makeToneFile(seconds: 20)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let player = AudioPlayer()
        let recorder = StartRecorder()
        player.delegate = recorder
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(timeout: 5) { player.state == .playing && player.progress > 0.5 })

        // Hold the source queue so the order of the blocks queued below is fixed.
        let hold = DispatchSemaphore(value: 0)
        player.sourceQueue.async { hold.wait() }
        player.playNextInQueue() // queues a source pass, the queue being empty changes nothing else
        player.stop()
        player.play(url: second)
        hold.signal()

        XCTAssertTrue(waitUntil(timeout: 3) { recorder.started.last == second.absoluteString },
                      "the item played after stop() did not start, state \(player.state)")
        XCTAssertTrue(waitUntil(timeout: 3) { player.state == .playing && player.progress > 0.5 },
                      "the item played after stop() is stuck, state \(player.state)")
    }

    /// Skips around gapless transitions of short items, so the render callback finishes items while
    /// `stop()` and `play(url:)` run (run with the thread sanitizer, too). Every new item must start.
    func testSkipsAroundGaplessTransitions() throws {
        let files = try (0 ..< 3).map { _ in try makeToneFile(seconds: 1.2) }
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        let player = AudioPlayer()
        let recorder = StartRecorder()
        player.delegate = recorder
        defer { player.stop() }

        for round in 0 ..< 12 {
            player.play(url: files[0])
            player.queue(url: files[1])
            // Around the transition from the first to the second item.
            _ = waitUntil(timeout: 0.9 + Double(round % 4) * 0.15) { false }
            player.stop()
            player.play(url: files[2])
            XCTAssertTrue(waitUntil(timeout: 3) { recorder.started.last == files[2].absoluteString },
                          "round \(round): the item played after stop() did not start, state \(player.state)")
            XCTAssertTrue(waitUntil(timeout: 3) { player.progress > 0.3 },
                          "round \(round): the item played after stop() is stuck, state \(player.state)")
        }
    }

    /// Two skips in quick succession: the second `stop()` and `play(url:)` run while the source
    /// queue starts the first new item. The item of the second skip must start.
    func testTwoQuickSkips() throws {
        let files = try (0 ..< 3).map { _ in try makeToneFile(seconds: 20) }
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        let player = AudioPlayer()
        let recorder = StartRecorder()
        player.delegate = recorder
        defer { player.stop() }

        for round in 0 ..< 20 {
            player.play(url: files[0])
            XCTAssertTrue(waitUntil(timeout: 5) { player.state == .playing && player.progress > 0.2 },
                          "round \(round): did not play, state \(player.state)")
            player.stop()
            player.play(url: files[1])
            // From at once to a few milliseconds: into the start of the first new item.
            if round % 4 != 0 { usleep(UInt32(round % 4) * 1500) }
            player.stop()
            player.play(url: files[2])
            XCTAssertTrue(waitUntil(timeout: 3) { recorder.started.last == files[2].absoluteString },
                          "round \(round): the item of the second skip did not start, state \(player.state)")
            XCTAssertTrue(waitUntil(timeout: 3) { player.state == .playing && player.progress > 0.3 },
                          "round \(round): the item of the second skip is stuck, state \(player.state)")
        }
    }

    /// `stop()` without a new item: nothing plays afterwards, also not an item queued before.
    func testStopAloneDropsTheQueue() throws {
        let first = try makeToneFile(seconds: 20)
        let second = try makeToneFile(seconds: 20)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let player = AudioPlayer()
        let recorder = StartRecorder()
        player.delegate = recorder

        player.play(url: first)
        player.queue(url: second)
        XCTAssertTrue(waitUntil(timeout: 5) { player.state == .playing && player.progress > 0.5 })
        player.stop()
        _ = waitUntil(timeout: 1.5) { false }

        XCTAssertEqual(player.state, .stopped)
        XCTAssertFalse(recorder.started.contains(second.absoluteString))
    }
}
