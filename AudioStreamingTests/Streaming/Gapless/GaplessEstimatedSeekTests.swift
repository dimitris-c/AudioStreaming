import XCTest
@testable import AudioStreaming

/// MP3 and ADTS streams only get estimated offsets for a seek, so the frame playback resumes on
/// isn't known exactly. A seek to the start is still exact, and the padding at the end, which the
/// packet table counts, is still dropped.
final class GaplessEstimatedSeekTests: XCTestCase {
    /// A seek to the first packets decodes from the start of the stream, which is exact
    func testSeekToTheStartKeepsTrimming() throws {
        for time in [0, 0.02] {
            let harness = DecodeHarness(bufferSeconds: 10)
            let frames = try harness.decode(["mp3-tagged.mp3"], seek: (time: time, afterBytes: 8192))
            let target = Int((time * GaplessFixture.sampleRate).rounded())
            XCTAssertEqual(frames.frameCount, 44100 - target, "frames after a seek to \(time)")
            XCTAssertEqual(GaplessFixture.lag(of: frames, startingAt: target, at: 1000, search: 64), 0, "lag after a seek to \(time)")
            XCTAssertEqual(try XCTUnwrap(harness.lastEntry).progress, time, accuracy: 0.0001, "progress after a seek to \(time)")
            XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
        }
    }

    /// With an assumed encoder delay, a seek to the start keeps it too
    func testSeekToTheStartKeepsTheAssumedDelay() throws {
        let harness = DecodeHarness(bufferSeconds: 10, assumeEncoderDelay: true)
        let frames = try harness.decode(["aac-adts.aac"], seek: (time: 0, afterBytes: 8192))
        XCTAssertEqual(frames.frameCount, 44100)
        XCTAssertEqual(GaplessFixture.lag(of: frames, at: 2000, search: 64), 0)
    }

    /// After a seek to an estimated offset, the stream still ends on its last frame of audio
    func testSeekDropsThePaddingAtTheEnd() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode(["mp3-tagged.mp3"], seek: (time: 0.5, afterBytes: 8192))
        // line the output up with the source by its end
        let start = 44100 - frames.frameCount
        XCTAssertEqual(GaplessFixture.lag(of: frames, startingAt: start, at: frames.frameCount - 3000, search: 64), 0,
                       "lag at the end (\(frames.frameCount) frames after the seek)")
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
    }

    /// An MP3 seeked into still joins the next one without a gap
    func testSeekedStreamJoinsTheNextOne() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode(["join-a.mp3", "join-b.mp3"], seek: (time: 0.3, afterBytes: 4096))
        let start = 44100 - frames.frameCount
        let join = 26460 - start
        for at in [join - 2000, join + 500, frames.frameCount - 3000] {
            XCTAssertEqual(GaplessFixture.lag(of: frames, startingAt: start, at: at, search: 64), 0, "lag at \(at) (join at \(join))")
        }
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
    }
}
