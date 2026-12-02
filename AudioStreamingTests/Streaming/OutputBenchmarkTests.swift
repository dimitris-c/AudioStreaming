import AVFoundation
import XCTest
@testable import AudioStreaming

/// Compares the audio unit and the sample buffer outputs: CPU while playing, time to first audio, and
/// how far ahead of what is heard the renderer buffers.
///
/// Skipped unless `AUDIO_BENCHMARK` is set: `AUDIO_BENCHMARK=1 swift test --filter OutputBenchmarkTests`
final class OutputBenchmarkTests: XCTestCase {
    private var createdFiles: [URL] = []

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["AUDIO_BENCHMARK"] == nil, "set AUDIO_BENCHMARK to run")
        try XCTSkipUnless(hasAudioOutputDevice(), "no audio output device")
    }

    override func tearDown() {
        createdFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    func testCompareOutputs() throws {
        let file = try makeAacFile(seconds: 40)
        let liveData = try Data(contentsOf: makeWavFile(seconds: 40))
        var lines = ["", "output           source  first audio  CPU (1 core)  ahead of heard"]

        // idle baseline of the test process
        let idle = cpuPercent(over: 5)
        lines.append(String(format: "idle             -       -            %5.2f %%       -", idle))

        for mode in [AudioPlayerOutputMode.audioUnit, .sampleBufferRenderer] {
            for source in ["file"] { // "live": the real-time source below doesn't start yet
                let player = AudioPlayer(configuration: .default.with(outputMode: mode))
                player.volume = 0
                let start = Date()
                if source == "file" {
                    player.play(url: file)
                } else {
                    // a live stream: the audio arrives in real time, 1 s ahead to start
                    let stream = RealTimeStreamSource(data: liveData, queue: player.sourceQueue, bytesPerSecond: 44100 * 4,
                                                      initialSeconds: 1)
                    player.play(source: stream, entryId: "live", format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!)
                }
                let played = wait(10) { player.progress > 0 }
                if !played, ProcessInfo.processInfo.environment["AUDIO_BENCHMARK_DEBUG"] != nil {
                    print("BENCHDBG state \(player.state) duration \(player.duration) frames \(player.framesPlayed)")
                }
                XCTAssertTrue(played, "\(mode) \(source) never played")
                let firstAudio = Date().timeIntervalSince(start)
                wait(3) { false } // settle
                let cpu = cpuPercent(over: 10)
                let ahead = unheardSeconds(of: player)
                player.stop()
                wait(0.5) { false }
                let name = mode == .audioUnit ? "audioUnit       " : "sampleBuffer    "
                lines.append(String(format: "%@ %@    %6.0f ms    %5.2f %%       %@", name, source, firstAudio * 1000, cpu,
                                    ahead.map { String(format: "%.2f s", $0) } ?? "-"))
            }
        }
        print(lines.joined(separator: "\n"))
    }

    // MARK: Helpers

    /// CPU time used by this process over `seconds`, in % of one core
    private func cpuPercent(over seconds: TimeInterval) -> Double {
        let startCPU = processCPUTime()
        let start = Date()
        wait(seconds) { false }
        return (processCPUTime() - startCPU) / Date().timeIntervalSince(start) * 100
    }

    private func processCPUTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// The renderer's lead over what is heard (`nil` for the audio unit output)
    private func unheardSeconds(of player: AudioPlayer) -> Double? {
        let output = Mirror(reflecting: player).children.first { $0.label == "sampleBufferOutput" }?.value
        return (output as? SampleBufferAudioOutput)?.unheardContentSeconds()
    }

    @discardableResult
    private func wait(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeAacFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("benchmark-\(UUID().uuidString).m4a")
        try write(seconds: seconds, to: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000,
        ])
        return url
    }

    private func makeWavFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("benchmark-\(UUID().uuidString).wav")
        try write(seconds: seconds, to: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
        return url
    }

    private func write(seconds: Double, to url: URL, settings: [String: Any]) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let frames = AVAudioFrameCount(44100 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0 ..< 2 {
            let samples = buffer.floatChannelData![channel]
            for frame in 0 ..< Int(frames) {
                samples[frame] = 0.1 * sin(Float(frame) * 2 * .pi * 440 / 44100)
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
        createdFiles.append(url)
    }
}

/// Delivers `data` at `bytesPerSecond`, after `initialSeconds` of it at once, like a live stream.
private final class RealTimeStreamSource: CoreAudioStreamSource {
    weak var delegate: AudioStreamSourceDelegate?
    let underlyingQueue: DispatchQueue
    let audioFileHint: AudioFileTypeID = kAudioFileWAVEType
    var position: Int = 0
    /// unknown, as for a live stream
    var length: Int { 0 }

    private let data: Data
    private let bytesPerSecond: Int
    private let initialSeconds: Double
    private var timer: DispatchSourceTimer?

    init(data: Data, queue: DispatchQueue, bytesPerSecond: Int, initialSeconds: Double) {
        self.data = data
        self.underlyingQueue = queue
        self.bytesPerSecond = bytesPerSecond
        self.initialSeconds = initialSeconds
    }

    func close() {
        timer?.cancel()
        timer = nil
    }

    func suspend() {}
    func resume() {}

    func seek(at _: Int) {
        guard timer == nil else { return }
        deliver(bytes: Int(Double(bytesPerSecond) * initialSeconds))
        let timer = DispatchSource.makeTimerSource(queue: underlyingQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.deliver(bytes: self.bytesPerSecond / 10)
        }
        self.timer = timer
        timer.resume()
    }

    private func deliver(bytes: Int) {
        if ProcessInfo.processInfo.environment["AUDIO_BENCHMARK_DEBUG"] != nil, position < 400_000 {
            print("BENCHDBG deliver \(bytes) at \(position), delegate \(delegate != nil)")
        }
        let end = min(position + bytes, data.count)
        guard end > position else { return }
        while position < end {
            let next = min(position + 16384, end)
            let chunk = data.subdata(in: position ..< next)
            position = next
            delegate?.dataAvailable(source: self, data: chunk)
        }
    }
}
