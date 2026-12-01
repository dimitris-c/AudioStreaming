import AudioToolbox
import XCTest
@testable import AudioStreaming

final class GaplessTrimmerTests: XCTestCase {
    private func info(priming: Int, valid: Int?, remainder: Int = 0) -> GaplessInfo {
        GaplessInfo(primingFrames: priming, remainderFrames: remainder, validFrames: valid, origin: .packetTable)
    }

    /// Admits `chunks` in turn and returns the kept frame indices, as ranges merged in order.
    private func kept(_ trimmer: inout GaplessTrimmer, chunks: [Int]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var position = 0
        for chunk in chunks {
            let split = trimmer.admit(chunk)
            XCTAssertGreaterThanOrEqual(split.drop, 0)
            XCTAssertGreaterThanOrEqual(split.keep, 0)
            XCTAssertLessThanOrEqual(split.drop + split.keep, chunk)
            let range = (position + split.drop) ..< (position + split.drop + split.keep)
            if !range.isEmpty {
                if let last = ranges.last, last.upperBound == range.lowerBound {
                    ranges[ranges.count - 1] = last.lowerBound ..< range.upperBound
                } else {
                    ranges.append(range)
                }
            }
            position += chunk
        }
        return ranges
    }

    func testKeepsTheWindowWhateverTheChunks() {
        for chunks in [[47104], [1024, 1024, 45056], [2000, 200, 44000, 904], Array(repeating: 1, count: 47104)] {
            var trimmer = GaplessTrimmer(info: info(priming: 2112, valid: 44100, remainder: 892),
                                         sourceSampleRate: 44100, outputSampleRate: 44100)
            XCTAssertEqual(kept(&trimmer, chunks: chunks), [2112 ..< 46212], "chunks \(chunks.prefix(4))")
        }
    }

    func testConvertsTheWindowToTheOutputRateOnce() {
        // 48 kHz to 44.1 kHz: 2112 → 1940.4, 50112 → 46040.4
        for chunks in [[46100], Array(repeating: 7, count: 46100 / 7 + 1)] {
            var trimmer = GaplessTrimmer(info: info(priming: 2112, valid: 48000, remainder: 64),
                                         sourceSampleRate: 48000, outputSampleRate: 44100)
            XCTAssertEqual(kept(&trimmer, chunks: chunks), [1940 ..< 46040])
        }
    }

    func testKeepsEverythingAfterThePrimingWithoutValidFrames() {
        var trimmer = GaplessTrimmer(info: info(priming: 576, valid: nil), sourceSampleRate: 44100, outputSampleRate: 44100)
        XCTAssertEqual(kept(&trimmer, chunks: [1152, 1152, 1152]), [576 ..< 3456])
    }

    func testKeepsEverythingOnceThePositionIsLost() {
        var trimmer = GaplessTrimmer(info: info(priming: 2112, valid: 1000), sourceSampleRate: 44100, outputSampleRate: 44100)
        _ = trimmer.admit(1024)
        trimmer.lose()
        XCTAssertNil(trimmer.position)
        XCTAssertEqual(trimmer.admit(5000).keep, 5000)
    }

    func testResolverUsesThePacketTable() {
        var format = AudioStreamBasicDescription()
        format.mFormatID = kAudioFormatMPEGLayer3
        format.mFramesPerPacket = 1152
        let table = AudioFilePacketTableInfo(mNumberValidFrames: 44100, mPrimingFrames: 576, mRemainderFrames: 1404)
        XCTAssertEqual(GaplessInfoResolver.resolve(format: format, packetCount: 40, packetTable: table),
                       info(priming: 576, valid: 44100, remainder: 1404))
        XCTAssertNil(GaplessInfoResolver.resolve(format: format, packetCount: 40, packetTable: nil))
    }

    func testResolverScalesHighEfficiencyTablesCountedAtTheCoreRate() {
        var format = AudioStreamBasicDescription()
        format.mFormatID = kAudioFormatMPEG4AAC_HE
        format.mFramesPerPacket = 2048
        // 25 packets: 25600 frames at the core rate, 51200 decoded
        let coreRate = AudioFilePacketTableInfo(mNumberValidFrames: 22050, mPrimingFrames: 2112, mRemainderFrames: 1438)
        XCTAssertEqual(GaplessInfoResolver.resolve(format: format, packetCount: 25, packetTable: coreRate),
                       info(priming: 4224, valid: 44100, remainder: 2876))
        // a table counted at the output rate is used as it is
        let outputRate = AudioFilePacketTableInfo(mNumberValidFrames: 44100, mPrimingFrames: 4224, mRemainderFrames: 2876)
        XCTAssertEqual(GaplessInfoResolver.resolve(format: format, packetCount: 25, packetTable: outputRate),
                       info(priming: 4224, valid: 44100, remainder: 2876))
    }

    func testResolverIgnoresAnEmptyTable() {
        var format = AudioStreamBasicDescription()
        format.mFormatID = kAudioFormatMPEG4AAC
        XCTAssertNil(GaplessInfoResolver.resolve(format: format, packetCount: nil, packetTable: AudioFilePacketTableInfo()))
    }
}
