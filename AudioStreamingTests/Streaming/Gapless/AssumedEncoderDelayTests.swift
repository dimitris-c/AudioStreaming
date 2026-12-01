import AudioToolbox
import XCTest
@testable import AudioStreaming

/// Streams without gapless info are trimmed by assuming the encoder delay, only when enabled.
final class AssumedEncoderDelayTests: XCTestCase {
    private func format(_ formatID: AudioFormatID, framesPerPacket: UInt32) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        format.mFormatID = formatID
        format.mFramesPerPacket = framesPerPacket
        format.mSampleRate = 44100
        return format
    }

    func testIsOffByDefault() {
        XCTAssertFalse(AudioPlayerConfiguration.default.assumeEncoderDelay)
        XCTAssertFalse(AudioPlayerConfiguration().assumeEncoderDelay)
        XCTAssertTrue(AudioPlayerConfiguration(assumeEncoderDelay: true).normalizeValues().assumeEncoderDelay)
    }

    func testResolverAssumesTheDelayOfCommonEncoders() {
        let mp3 = GaplessInfoResolver.resolve(format: format(kAudioFormatMPEGLayer3, framesPerPacket: 1152), packetCount: nil,
                                              packetTable: nil, fileType: kAudioFileMP3Type, assumeEncoderDelay: true)
        XCTAssertEqual(mp3, GaplessInfo(primingFrames: 576, remainderFrames: 0, validFrames: nil, origin: .assumed))
        let adts = GaplessInfoResolver.resolve(format: format(kAudioFormatMPEG4AAC, framesPerPacket: 1024), packetCount: nil,
                                               packetTable: nil, fileType: kAudioFileAAC_ADTSType, assumeEncoderDelay: true)
        XCTAssertEqual(adts, GaplessInfo(primingFrames: 1024, remainderFrames: 0, validFrames: nil, origin: .assumed))
    }

    func testResolverAssumesNothingWhenDisabledOrUnsure() {
        let mp3 = format(kAudioFormatMPEGLayer3, framesPerPacket: 1152)
        XCTAssertNil(GaplessInfoResolver.resolve(format: mp3, packetCount: nil, packetTable: nil,
                                                 fileType: kAudioFileMP3Type, assumeEncoderDelay: false))
        // AAC in MP4 without a packet table, HE-AAC and FLAC: no common delay to assume
        XCTAssertNil(GaplessInfoResolver.resolve(format: format(kAudioFormatMPEG4AAC, framesPerPacket: 1024), packetCount: nil,
                                                 packetTable: nil, fileType: kAudioFileM4AType, assumeEncoderDelay: true))
        XCTAssertNil(GaplessInfoResolver.resolve(format: format(kAudioFormatMPEG4AAC_HE, framesPerPacket: 2048), packetCount: nil,
                                                 packetTable: nil, fileType: kAudioFileAAC_ADTSType, assumeEncoderDelay: true))
        XCTAssertNil(GaplessInfoResolver.resolve(format: format(kAudioFormatFLAC, framesPerPacket: 4608), packetCount: nil,
                                                 packetTable: nil, fileType: kAudioFileFLACType, assumeEncoderDelay: true))
    }

    func testResolverPrefersThePacketTable() {
        let table = AudioFilePacketTableInfo(mNumberValidFrames: 44100, mPrimingFrames: 576, mRemainderFrames: 1404)
        let info = GaplessInfoResolver.resolve(format: format(kAudioFormatMPEGLayer3, framesPerPacket: 1152), packetCount: 40,
                                               packetTable: table, fileType: kAudioFileMP3Type, assumeEncoderDelay: true)
        XCTAssertEqual(info?.origin, .packetTable)
    }

    func testTrailingSilenceCountsTheQuietEnd() {
        let audio = [Float](repeating: 0.5, count: 100)
        XCTAssertEqual(TrailingSilence.count(peaks: audio + [0.02, 0.01, 0.0, 0.0], limit: 10), 4)
        // up to the limit
        XCTAssertEqual(TrailingSilence.count(peaks: audio + [Float](repeating: 0, count: 20), limit: 10), 10)
        // audio up to the end
        XCTAssertEqual(TrailingSilence.count(peaks: audio, limit: 10), 0)
        // a quiet stream keeps what is above the floor
        XCTAssertEqual(TrailingSilence.count(peaks: [0.004, 0.003, 0.002, 0.0005], limit: 10), 1)
        XCTAssertEqual(TrailingSilence.count(peaks: [], limit: 10), 0)
    }

    private func assertTrimmed(_ fixture: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = DecodeHarness(bufferSeconds: 10, assumeEncoderDelay: true)
        let frames = try harness.decode([fixture])
        // the end is found as silence: the last frames of the audio can be as quiet, near a zero crossing
        XCTAssertEqual(frames.frameCount, 44100, accuracy: 8, "frames decoded from \(fixture)", file: file, line: line)
        XCTAssertEqual(GaplessFixture.lag(of: frames, at: 2000, search: 64), 0, "lag at the start of \(fixture)", file: file, line: line)
        XCTAssertEqual(GaplessFixture.lag(of: frames, at: 38000), 0, "lag at the end of \(fixture)", file: file, line: line)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)", file: file, line: line)
    }

    func testMp3WithoutATagIsTrimmed() throws {
        try assertTrimmed("mp3-untagged.mp3")
    }

    func testAdtsIsTrimmed() throws {
        try assertTrimmed("aac-adts.aac")
    }

    func testStreamsWithGaplessInfoStayExact() throws {
        let frames = try DecodeHarness(bufferSeconds: 10, assumeEncoderDelay: true).decode(["mp3-tagged.mp3", "aac.m4a"])
        XCTAssertEqual(frames.frameCount, 2 * 44100)
    }

    /// Frames are held back while decoding: a small buffer must still be filled and drained
    func testSmallBufferDecodesEverything() throws {
        let harness = DecodeHarness(bufferSeconds: 0.05, consumeFramesPerPass: 300, consumerPause: 100, assumeEncoderDelay: true)
        let frames = try harness.decode(["mp3-untagged.mp3", "aac-adts.aac"])
        XCTAssertEqual(frames.frameCount, 2 * 44100, accuracy: 1500)
        XCTAssertTrue(harness.raisedErrors.isEmpty, "errors: \(harness.raisedErrors)")
    }
}
