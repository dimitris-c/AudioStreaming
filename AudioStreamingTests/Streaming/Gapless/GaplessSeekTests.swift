import XCTest
@testable import AudioStreaming

/// A seek in a stream with exact packet offsets resumes on the requested frame.
final class GaplessSeekTests: XCTestCase {
    private func assertSeek(_ fixture: String, to time: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode([fixture], seek: (time: time, afterBytes: 8192))
        let target = Int((time * GaplessFixture.sampleRate).rounded())
        XCTAssertEqual(frames.frameCount, 44100 - target, "frames after the seek in \(fixture)", file: file, line: line)
        XCTAssertEqual(GaplessFixture.lag(of: frames, startingAt: target, at: 1000, search: 64), 0,
                       "lag after the seek in \(fixture)", file: file, line: line)
        // the frames at the seek are already right: the decoder's pre-roll was dropped
        let reference = Array(GaplessFixture.reference()[(target * 2)...])
        let firstError = GaplessFixture.rmsError(of: frames, against: reference, frames: 0 ..< 512)
        let laterError = GaplessFixture.rmsError(of: frames, against: reference, frames: 4096 ..< 4608)
        XCTAssertLessThan(firstError, max(0.01, laterError * 3), "error at the seek (later \(laterError))", file: file, line: line)
        let entry = try XCTUnwrap(harness.lastEntry)
        XCTAssertEqual(entry.progress, time, accuracy: 0.0001, "progress after the seek", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    func testAppleAacSeeksToTheFrame() throws {
        try assertSeek("aac.m4a", to: 0.5)
        try assertSeek("aac.m4a", to: 0.25)
    }

    func testFfmpegAacSeeksToTheFrame() throws {
        try assertSeek("aac-ffmpeg.m4a", to: 0.5)
    }

    func testHighEfficiencyAacSeeksToTheFrame() throws {
        try assertSeek("he-aac.m4a", to: 0.5)
    }

    func testResampledAacSeeksToTheFrame() throws {
        try assertSeek("aac-48k.m4a", to: 0.5)
    }

    func testAlacSeeksToTheFrame() throws {
        try assertSeek("alac.m4a", to: 0.5)
    }
}
