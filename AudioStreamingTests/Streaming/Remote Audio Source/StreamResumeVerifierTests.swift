import XCTest
@testable import AudioStreaming

final class StreamResumeVerifierTests: XCTestCase {
    private let stream = Data((0 ..< 50000).map { _ in UInt8.random(in: 0 ... 255) })

    /// A verifier that has read the first `count` bytes of `stream` in chunks of `chunk`
    private func verifier(read count: Int, chunk: Int = 1000) -> StreamResumeVerifier {
        var verifier = StreamResumeVerifier()
        verifier.reopen(at: 0, skipping: 0, length: stream.count)
        var position = 0
        while position < count {
            let data = stream.subdata(in: position ..< min(position + chunk, count))
            XCTAssertEqual(verifier.process(data, length: stream.count), .read(data))
            verifier.record(data, at: position)
            position += data.count
        }
        return verifier
    }

    func testDropsTheReadBytesOfTheSameContent() {
        var verifier = verifier(read: 30000)
        XCTAssertTrue(verifier.canVerify(resumeAt: 30000))
        verifier.reopen(at: 0, skipping: 30000, length: stream.count)

        XCTAssertEqual(verifier.process(stream.subdata(in: 0 ..< 20000), length: stream.count), .dropped)
        XCTAssertTrue(verifier.isResuming)
        XCTAssertEqual(verifier.process(stream.subdata(in: 20000 ..< 35000), length: stream.count),
                       .read(stream.subdata(in: 30000 ..< 35000)))
        XCTAssertFalse(verifier.isResuming)
    }

    func testDifferentStartPlaysTheNewStream() {
        var verifier = verifier(read: 30000)
        verifier.reopen(at: 0, skipping: 30000, length: stream.count)

        let other = Data(repeating: 7, count: 1000)
        XCTAssertEqual(verifier.process(other, length: stream.count), .differs(other))
        XCTAssertFalse(verifier.isResuming)
    }

    func testDifferenceBeforeTheReadPositionRequestsTheStartAgain() {
        // Same start (e.g. a large tag), different data later
        var verifier = verifier(read: 30000)
        verifier.reopen(at: 0, skipping: 30000, length: stream.count)

        XCTAssertEqual(verifier.process(stream.subdata(in: 0 ..< 20000), length: stream.count), .dropped)
        XCTAssertEqual(verifier.process(Data(repeating: 7, count: 5000), length: stream.count), .differsAfterDropping)
    }

    func testDifferentLengthPlaysTheNewStream() {
        var verifier = verifier(read: 30000)
        verifier.reopen(at: 0, skipping: 30000, length: stream.count)

        let data = stream.subdata(in: 0 ..< 1000)
        XCTAssertEqual(verifier.process(data, length: stream.count + 1), .differs(data))
    }

    func testRetryKeepsTheLengthOfTheStreamThatWasRead() {
        var verifier = verifier(read: 30000)
        verifier.reopen(at: 0, skipping: 30000, length: stream.count)
        // The failed attempt parsed another length before the retry
        verifier.reopen(at: 0, skipping: 30000, length: stream.count + 1)

        let data = stream.subdata(in: 0 ..< 1000)
        XCTAssertEqual(verifier.process(data, length: stream.count + 1), .differs(data))
    }

    func testCannotVerifyWithoutTheKeptBytes() {
        let verifier = StreamResumeVerifier()
        XCTAssertFalse(verifier.canVerify(resumeAt: 1000))
        XCTAssertTrue(self.verifier(read: 1000).canVerify(resumeAt: 1000))
    }

    func testPlainReopenForgetsWhatWasKept() {
        var verifier = verifier(read: 30000)
        verifier.reopen(at: 0, skipping: 0, length: stream.count)
        XCTAssertFalse(verifier.canVerify(resumeAt: 30000))
    }
}
