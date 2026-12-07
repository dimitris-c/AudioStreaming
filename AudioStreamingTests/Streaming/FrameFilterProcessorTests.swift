import AVFoundation
import XCTest
@testable import AudioStreaming

final class FrameFilterProcessorTests: XCTestCase {
    /// `AVAudioMixerNode.removeTap` waits for a tap block in progress (on the engine's messenger
    /// thread), and the tap block reads the filters. Removing the last filter held the filters' lock
    /// while removing the tap: the main thread hung (seen on device, removing the demo's spectrum filter).
    func testRemovingTheLastFilterDoesNotWaitOnTheTapBlockWhileLocked() {
        let mixer = TapBlockingMixerNode()
        let processor = FrameFilterProcessor(mixerNodeProvider: { mixer })
        processor.add(entry: "spectrum") { _, _ in }

        let removed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            processor.remove(entry: "spectrum")
            removed.signal()
        }
        guard removed.wait(timeout: .now() + 3) == .success else {
            // the lock stays held: checking anything else would hang too
            return XCTFail("removing the filter deadlocked with the tap block")
        }
        XCTAssertFalse(processor.hasEntries)
    }
}

/// Runs the tap block on another thread while removing the tap and waits for it to finish, like the engine.
private final class TapBlockingMixerNode: AVAudioMixerNode, @unchecked Sendable {
    private var tapBlock: AVAudioNodeTapBlock?

    override func installTap(onBus _: AVAudioNodeBus, bufferSize _: AVAudioFrameCount, format _: AVAudioFormat?,
                             block tapBlock: @escaping AVAudioNodeTapBlock)
    {
        self.tapBlock = tapBlock
    }

    override func removeTap(onBus _: AVAudioNodeBus) {
        guard let tapBlock else { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16)!
        let finished = DispatchSemaphore(value: 0)
        let tapThread = Thread {
            tapBlock(buffer, AVAudioTime(sampleTime: 0, atRate: 44100))
            finished.signal()
        }
        // waited on: same priority as the caller
        tapThread.qualityOfService = .userInteractive
        tapThread.start()
        finished.wait()
        self.tapBlock = nil
    }

    override func outputFormat(forBus _: AVAudioNodeBus) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    }
}
