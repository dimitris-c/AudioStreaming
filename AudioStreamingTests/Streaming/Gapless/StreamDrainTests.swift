import XCTest
@testable import AudioStreaming

/// At the end of a stream the converter still holds frames (decoder delay, resampler latency).
/// They are released only by an end-of-input drain, and the entry must queue them.
final class StreamDrainTests: XCTestCase {
    private func assertFrameCount(_ fixture: String, _ expected: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode([fixture])
        XCTAssertEqual(frames.frameCount, expected, "frames decoded from \(fixture)", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    /// The MP3 decoder holds back 529 frames until end of input: 45551 + 529 = 40 packets of 1152
    func testMp3ReleasesTheDecoderDelay() throws {
        try assertFrameCount("mp3-untagged.mp3", 46080)
    }

    /// HE-AAC holds back 962 frames: 50238 + 962 = 25 packets of 2048
    func testHeAacReleasesTheDecoderDelay() throws {
        try assertFrameCount("he-aac.m4a", 51200)
    }

    /// The 48 kHz to 44.1 kHz resampler holds back its tail: 46084 + 16
    func testResamplerReleasesItsTail() throws {
        try assertFrameCount("aac-48k.m4a", 46100)
    }

    /// Formats the converter holds nothing back for keep their count
    func testAacWithoutDelayKeepsItsFrames() throws {
        try assertFrameCount("aac.m4a", 47104)
        try assertFrameCount("flac.flac", 44100)
    }

    /// The converter can be used for the next entry after a drain
    func testConverterDecodesTheNextEntryAfterADrain() throws {
        let harness = DecodeHarness(bufferSeconds: 10)
        let frames = try harness.decode(["mp3-untagged.mp3", "mp3-untagged.mp3"])
        XCTAssertEqual(frames.frameCount, 2 * 46080)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
    }
}
