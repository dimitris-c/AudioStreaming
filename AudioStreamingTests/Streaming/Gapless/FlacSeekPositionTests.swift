import XCTest
@testable import AudioStreaming

/// A FLAC seek lands on a proportional guess of the byte offset; the position reported afterwards
/// must be where the audio actually resumes.
final class FlacSeekPositionTests: XCTestCase {
    func testSeekReportsTheFrameReached() throws {
        for time in [0.3, 0.5, 0.7] {
            let harness = DecodeHarness(bufferSeconds: 10)
            let frames = try harness.decode(["flac.flac"], seek: (time: time, afterBytes: 4096))
            let resumedAt = 44100 - frames.frameCount
            // the audio really starts at the frame the decoder reached
            XCTAssertEqual(GaplessFixture.lag(of: frames, startingAt: resumedAt, at: 1000), 0, "lag after a seek to \(time)")
            let entry = try XCTUnwrap(harness.lastEntry)
            XCTAssertEqual(entry.seekTime, Double(resumedAt) / 44100, accuracy: 0.0001, "seekTime after a seek to \(time)")
            XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
        }
    }
}
