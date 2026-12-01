import XCTest
@testable import AudioStreaming

/// At the end of a stream the converter still holds frames (decoder delay, resampler latency).
/// They are released only by an end-of-input drain, and the entry must queue them.
///
/// Streams with a packet table end their audio before the frames held back, so the drain shows in
/// streams without one.
final class StreamDrainTests: XCTestCase {
    private func assertFrameCount(_ fixtures: [String], _ expected: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode(fixtures)
        XCTAssertEqual(frames.frameCount, expected, "frames decoded from \(fixtures)", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    /// The MP3 decoder holds back 529 frames until end of input: 45551 + 529 = 40 packets of 1152
    func testMp3ReleasesTheDecoderDelay() throws {
        try assertFrameCount(["mp3-untagged.mp3"], 46080)
    }

    /// Formats the converter holds nothing back for keep their count
    func testStreamsWithoutDelayKeepTheirFrames() throws {
        try assertFrameCount(["aac-adts.aac"], 46080)
        try assertFrameCount(["flac.flac"], 44100)
    }

    /// The converter decodes the next entry after a drain
    func testConverterDecodesTheNextEntryAfterADrain() throws {
        try assertFrameCount(["mp3-untagged.mp3", "mp3-untagged.mp3"], 2 * 46080)
    }
}
