import XCTest
@testable import AudioStreaming

/// Streams with gapless info decode to exactly their audio, lined up with the source,
/// and streams that follow each other join without a gap.
final class GaplessTrimTests: XCTestCase {
    private let reference = GaplessFixture.reference()

    private func assertTrimmed(_ fixture: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode([fixture])
        XCTAssertEqual(frames.frameCount, 44100, "frames decoded from \(fixture)", file: file, line: line)
        XCTAssertEqual(GaplessFixture.lag(of: frames, at: 2000, search: 64), 0, "lag at the start of \(fixture)", file: file, line: line)
        XCTAssertEqual(GaplessFixture.lag(of: frames, at: 38000), 0, "lag at the end of \(fixture)", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    func testAppleAacIsTrimmed() throws {
        try assertTrimmed("aac.m4a")
    }

    func testFfmpegAacIsTrimmed() throws {
        try assertTrimmed("aac-ffmpeg.m4a")
    }

    func testHighEfficiencyAacIsTrimmed() throws {
        try assertTrimmed("he-aac.m4a")
    }

    func testResampledAacIsTrimmed() throws {
        try assertTrimmed("aac-48k.m4a")
    }

    func testMp3WithALameTagIsTrimmed() throws {
        try assertTrimmed("mp3-tagged.mp3")
    }

    func testAlacKeepsItsAudio() throws {
        try assertTrimmed("alac.m4a")
    }

    /// Without gapless info nothing is trimmed: guessing is opt-in
    func testStreamsWithoutGaplessInfoAreNotTrimmed() throws {
        XCTAssertEqual(try DecodeHarness(bufferSeconds: 10).decode(["mp3-untagged.mp3"]).frameCount, 46080)
        XCTAssertEqual(try DecodeHarness(bufferSeconds: 10).decode(["aac-adts.aac"]).frameCount, 46080)
        XCTAssertEqual(try DecodeHarness(bufferSeconds: 10).decode(["flac.flac"]).frameCount, 44100)
    }

    /// The trimmed duration is the audio's, not the packets'
    func testDurationIsTheValidFrames() throws {
        for fixture in ["aac.m4a", "he-aac.m4a", "aac-48k.m4a", "mp3-tagged.mp3"] {
            let harness = DecodeHarness(bufferSeconds: 10)
            _ = try harness.decode([fixture])
            let duration = try XCTUnwrap(harness.lastEntry).duration()
            XCTAssertEqual(duration, 1, accuracy: 0.0001, fixture)
        }
    }

    private func assertJoins(_ first: String, _ second: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode([first, second])
        XCTAssertEqual(frames.frameCount, 44100, "frames decoded from \(first) and \(second)", file: file, line: line)
        // the second stream continues where the first ends: 0.6 s
        XCTAssertEqual(GaplessFixture.lag(of: frames, at: 2000, search: 64), 0, "lag at the start", file: file, line: line)
        for at in [24000, 26000, 27000, 38000] {
            XCTAssertEqual(GaplessFixture.lag(of: frames, at: at), 0, "lag at \(at)", file: file, line: line)
        }
        let joinError = GaplessFixture.rmsError(of: frames, against: reference, frames: 26460 - 512 ..< 26460 + 512)
        let bodyError = GaplessFixture.rmsError(of: frames, against: reference, frames: 10000 ..< 11024)
        XCTAssertLessThan(joinError, max(0.01, bodyError * 3), "error at the join (body \(bodyError))", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    func testAacStreamsJoinWithoutAGap() throws {
        try assertJoins("join-a.m4a", "join-b.m4a")
    }

    func testMp3StreamsJoinWithoutAGap() throws {
        try assertJoins("join-a.mp3", "join-b.mp3")
    }
}
