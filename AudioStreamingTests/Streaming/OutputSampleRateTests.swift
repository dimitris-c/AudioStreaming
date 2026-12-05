import AVFoundation
import XCTest
@testable import AudioStreaming

/// Progress counts the frames played at the player's output rate, whatever the rate of the source.
final class OutputSampleRateTests: XCTestCase {
    private let format44k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!

    func testANonPositiveRateFallsBackToTheDefault() {
        XCTAssertEqual(AudioPlayerConfiguration(outputSampleRate: 0).normalizeValues().outputSampleRate, 44100)
        XCTAssertEqual(AudioPlayerConfiguration(outputSampleRate: -1).normalizeValues().outputSampleRate, 44100)
        XCTAssertEqual(AudioPlayerConfiguration(outputSampleRate: 48000).normalizeValues().outputSampleRate, 48000)
    }

    /// A custom source entry uses the player's output rate, not the format passed in
    func testSourceEntriesCountProgressAtTheOutputRate() throws {
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(outputSampleRate: 48000))
        // the source queue would take the entry off the queue to start reading it
        player.sourceQueue.suspend()
        defer { player.sourceQueue.resume() }
        player.queue(source: StubAudioSource(length: 1000, audioFileHint: kAudioFileMP3Type), entryId: "custom", format: format44k)
        let entry = try XCTUnwrap(player.entriesQueue.items(type: .upcoming).first)
        entry.lock.withLock { entry.framesState.played = 48000 }
        XCTAssertEqual(entry.progress, 1, accuracy: 0.0001)
    }

    /// After a seek in a 44.1 kHz stream played at 48 kHz, the progress adds the output frames to the seek time
    func testProgressAfterASeekMixesNoRates() {
        let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true)!
        let entry = AudioEntry(source: StubAudioSource(length: 1000, audioFileHint: kAudioFileMP3Type),
                               entryId: AudioEntryId(id: "entry"), outputAudioFormat: output)
        entry.lock.withLock {
            entry.audioStreamFormat.mSampleRate = 44100
            entry.seekTime = 10
            entry.framesState.played = 48000
        }
        XCTAssertEqual(entry.progress, 11, accuracy: 0.0001)
    }
}
