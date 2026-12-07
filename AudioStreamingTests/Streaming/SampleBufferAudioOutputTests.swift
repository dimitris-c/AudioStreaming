import AVFoundation
import CoreMedia
import XCTest
@testable import AudioStreaming

final class SampleBufferAudioOutputTests: XCTestCase {
    /// After an automatic flush the output enqueues its audio again from the flush time: a buffer
    /// that straddles it is trimmed (it failed with -12735 when the buffers had no sample sizes).
    func testRenderedBuffersCanBeTrimmedFromAFlushTime() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        buffer.frameLength = 4096
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: format.streamDescription, layoutSize: 0, layout: nil,
                                                      magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                      formatDescriptionOut: &description), noErr)
        let sampleBuffer = try XCTUnwrap(SampleBufferAudioOutput.makeSampleBuffer(
            audioBufferList: buffer.mutableAudioBufferList,
            frameCount: 4096,
            startFrame: 44100,
            formatDescription: try XCTUnwrap(description),
            sampleRate: 44100,
            bytesPerFrame: format.streamDescription.pointee.mBytesPerFrame
        ))

        let flushTime = CMTime(value: 44100 + 1000, timescale: 44100)
        let trimmed = try XCTUnwrap(SampleBufferAudioOutput.trimmed(sampleBuffer, from: flushTime, sampleRate: 44100))

        XCTAssertEqual(CMSampleBufferGetNumSamples(trimmed), 3096)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(trimmed), flushTime)
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(trimmed), 3096 * 8)
    }
}
