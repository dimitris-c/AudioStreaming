import AudioToolbox
import XCTest
@testable import AudioStreaming

final class SeekPlanTests: XCTestCase {
    private func format(_ formatID: AudioFormatID, framesPerPacket: UInt32, sampleRate: Double = 44100) -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        format.mFormatID = formatID
        format.mFramesPerPacket = framesPerPacket
        format.mSampleRate = sampleRate
        return format
    }

    private func assertPlan(_ plan: SeekPlan, packet: Int64, packetStartFrame: Int, targetFrame: Int,
                            file: StaticString = #filePath, line: UInt = #line)
    {
        XCTAssertEqual(plan.packet, packet, "packet", file: file, line: line)
        XCTAssertEqual(plan.packetStartFrame, packetStartFrame, "packet start", file: file, line: line)
        XCTAssertEqual(plan.targetFrame, targetFrame, "target", file: file, line: line)
    }

    func testResumesAPacketEarlyForAac() throws {
        // 0.5 s after 2112 priming frames: frame 24162, in packet 23; resume from 22
        let plan = try XCTUnwrap(SeekPlan(time: 0.5, format: format(kAudioFormatMPEG4AAC, framesPerPacket: 1024), primingFrames: 2112))
        assertPlan(plan, packet: 22, packetStartFrame: 22528, targetFrame: 24162)
    }

    func testResumesThreePacketsEarlyForMp3() throws {
        let plan = try XCTUnwrap(SeekPlan(time: 0.5, format: format(kAudioFormatMPEGLayer3, framesPerPacket: 1152), primingFrames: 576))
        // frame 22626, in packet 19
        assertPlan(plan, packet: 16, packetStartFrame: 18432, targetFrame: 22626)
    }

    func testResumesAtTheTargetPacketWhenNoPrerollIsNeeded() throws {
        let plan = try XCTUnwrap(SeekPlan(time: 0.5, format: format(kAudioFormatAppleLossless, framesPerPacket: 4096), primingFrames: 0))
        assertPlan(plan, packet: 5, packetStartFrame: 20480, targetFrame: 22050)
    }

    func testNeverResumesBeforeTheFirstPacket() throws {
        let plan = try XCTUnwrap(SeekPlan(time: 0.01, format: format(kAudioFormatMPEGLayer3, framesPerPacket: 1152), primingFrames: 576))
        XCTAssertEqual(plan.packet, 0)
        XCTAssertEqual(plan.packetStartFrame, 0)
        XCTAssertEqual(plan.targetFrame, 576 + 441)
    }

    func testCountsInTheStreamsSampleRate() throws {
        let plan = try XCTUnwrap(SeekPlan(time: 0.5, format: format(kAudioFormatMPEG4AAC, framesPerPacket: 1024, sampleRate: 48000), primingFrames: 2112))
        XCTAssertEqual(plan.targetFrame, 2112 + 24000)
    }

    func testNeedsFramesPerPacketAndASampleRate() {
        XCTAssertNil(SeekPlan(time: 0.5, format: format(kAudioFormatMPEG4AAC, framesPerPacket: 0), primingFrames: 0))
        XCTAssertNil(SeekPlan(time: 0.5, format: format(kAudioFormatMPEG4AAC, framesPerPacket: 1024, sampleRate: 0), primingFrames: 0))
    }

    func testTrimmerKeepsFromTheTargetAfterASeek() throws {
        let info = GaplessInfo(primingFrames: 2112, remainderFrames: 892, validFrames: 44100, origin: .packetTable)
        var trimmer = GaplessTrimmer(info: info, sourceSampleRate: 44100, outputSampleRate: 44100)
        _ = trimmer.admit(5000)
        let plan = try XCTUnwrap(SeekPlan(time: 0.5, format: format(kAudioFormatMPEG4AAC, framesPerPacket: 1024), primingFrames: 2112))
        trimmer.seek(to: plan)
        // resumes at 22528: drops up to the target, keeps up to the window's end at 46212
        XCTAssertEqual(trimmer.admit(1000).keep, 0)
        let split = trimmer.admit(1000)
        XCTAssertEqual(split.drop, 634)
        XCTAssertEqual(split.keep, 366)
        XCTAssertEqual(trimmer.admit(30000).keep, 46212 - 24528)
    }
}
