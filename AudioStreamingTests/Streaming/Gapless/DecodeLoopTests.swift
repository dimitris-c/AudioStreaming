import XCTest
@testable import AudioStreaming

/// The decode loop must commit every frame the converter writes, also when the ring buffer is
/// nearly full and the converter fills the free space before it has used up its input.
final class DecodeLoopTests: XCTestCase {
    private func assertNoFramesLost(_ fixture: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let roomy = try DecodeHarness(bufferSeconds: 10).decode([fixture])
        // about 46 ms of buffer: every packets callback decodes more than fits, and wraps around
        let tight = DecodeHarness(bufferSeconds: 0.05, consumeFramesPerPass: 300, consumerPause: 100)
        let squeezed = try tight.decode([fixture])

        XCTAssertGreaterThan(roomy.frameCount, 40000, "roomy decode of \(fixture) produced too little", file: file, line: line)
        XCTAssertEqual(squeezed.frameCount, roomy.frameCount, "frames lost for \(fixture)", file: file, line: line)
        XCTAssertTrue(squeezed == roomy, "decoded audio differs for \(fixture)", file: file, line: line)
        XCTAssertTrue(tight.raisedErrors.isEmpty, "errors: \(tight.raisedErrors)", file: file, line: line)
    }

    func testMp3FramesAreNotLostWhenTheBufferIsNearlyFull() throws {
        try assertNoFramesLost("mp3-untagged.mp3")
    }

    func testAacFramesAreNotLostWhenTheBufferIsNearlyFull() throws {
        try assertNoFramesLost("aac.m4a")
    }

    func testResampledFramesAreNotLostWhenTheBufferIsNearlyFull() throws {
        try assertNoFramesLost("aac-48k.m4a")
    }
}
