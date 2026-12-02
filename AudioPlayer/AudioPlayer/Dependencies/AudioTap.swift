//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import Accelerate
import AudioStreaming
import AVFoundation

// Both types below observe the audio through the player's frame filters (`AudioPlayer.frameFiltering`):
// the player installs one tap on its main mixer and calls every filter with the rendered buffers,
// so they see the audio after the equalizer, volume and rate.

/// Computes a live spectrum and the channel levels of what's playing.
@Observable
final class SpectrumAnalyzer {
    static let bandCount = 32
    /// The range the bands cover, spaced logarithmically, as on the equalizer
    static let frequencyRange: ClosedRange<Float> = 20 ... 20000

    /// Band magnitudes, 0...1, low to high frequencies
    private(set) var bands = [Float](repeating: 0, count: bandCount)
    /// RMS level of the left and right channels, 0...1
    private(set) var levels: [Float] = [0, 0]

    @ObservationIgnored
    private let service: AudioPlayerService
    @ObservationIgnored
    private var observers = 0
    private static let filterName = "spectrum-analyzer"

    init(service: AudioPlayerService) {
        self.service = service
    }

    /// Starts the analysis; balance each call with `stop()`. The tap only runs while something observes it.
    func start() {
        observers += 1
        guard observers == 1 else { return }
        let processor = FFTProcessor(bandCount: Self.bandCount, frequencyRange: Self.frequencyRange)
        service.add(filter: FilterEntry(name: Self.filterName) { [weak self] buffer, _ in
            // called on the tap's thread
            guard let result = processor.process(buffer) else { return }
            DispatchQueue.main.async {
                self?.apply(result)
            }
        })
    }

    func stop() {
        observers = max(0, observers - 1)
        guard observers == 0 else { return }
        service.removeFilter(named: Self.filterName)
        bands = bands.map { _ in 0 }
        levels = [0, 0]
    }

    private func apply(_ result: FFTProcessor.Result) {
        // rise at once, fall slowly, as a meter does
        bands = zip(bands, result.bands).map { old, new in max(new, old * 0.82) }
        levels = zip(levels, result.levels).map { old, new in max(new, old * 0.85) }
    }
}

/// Runs on the tap's thread only
private final class FFTProcessor {
    struct Result {
        let bands: [Float]
        let levels: [Float]
    }

    private let size = 1024
    private let log2Size = vDSP_Length(10)
    private let setup: FFTSetup
    private let window: [Float]
    private let bandCount: Int
    private let frequencyRange: ClosedRange<Float>
    private var samples: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var magnitudes: [Float]

    init(bandCount: Int, frequencyRange: ClosedRange<Float>) {
        self.bandCount = bandCount
        self.frequencyRange = frequencyRange
        setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2))!
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        self.window = window
        samples = [Float](repeating: 0, count: size)
        real = [Float](repeating: 0, count: size / 2)
        imaginary = [Float](repeating: 0, count: size / 2)
        magnitudes = [Float](repeating: 0, count: size / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    func process(_ buffer: AVAudioPCMBuffer) -> Result? {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let interleaved = buffer.format.isInterleaved
        let stride = buffer.stride

        func channel(_ index: Int) -> UnsafeMutablePointer<Float> {
            interleaved ? data[0] + index : data[index]
        }

        // levels
        var levels: [Float] = []
        for index in 0 ..< min(channels, 2) {
            var rms: Float = 0
            vDSP_rmsqv(channel(index), stride, &rms, vDSP_Length(frames))
            // -48 dBFS...0 dBFS
            let decibels = 20 * log10(rms + 1e-9)
            levels.append(min(1, max(0, (decibels + 48) / 48)))
        }
        if levels.count == 1 { levels.append(levels[0]) }

        // the mono mix of the last `size` frames, windowed
        let count = min(frames, size)
        let offset = frames - count
        for i in 0 ..< size {
            guard i < count else {
                samples[i] = 0
                continue
            }
            var sum: Float = 0
            for index in 0 ..< channels {
                sum += channel(index)[(offset + i) * stride]
            }
            samples[i] = sum / Float(channels) * window[i]
        }

        // real FFT
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                samples.withUnsafeBufferPointer { samplesPointer in
                    samplesPointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: size / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(size / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(size / 2))
            }
        }

        // average the bins of each band, logarithmically spaced
        let sampleRate = Float(buffer.format.sampleRate)
        let binWidth = sampleRate / Float(size)
        let lower = frequencyRange.lowerBound
        let upper = min(frequencyRange.upperBound, sampleRate / 2)
        let ratio = upper / lower
        // a full scale sine reads 0 dB: the windowed real FFT scales its amplitude by size / 2
        let scale = 4 / Float(size * size)
        var bands = [Float](repeating: 0, count: bandCount)
        for band in 0 ..< bandCount {
            let low = lower * pow(ratio, Float(band) / Float(bandCount))
            let high = lower * pow(ratio, Float(band + 1) / Float(bandCount))
            let first = max(1, Int(low / binWidth))
            let last = min(size / 2 - 1, max(first, Int(high / binWidth)))
            var sum: Float = 0
            for bin in first ... last { sum += magnitudes[bin] }
            let power = sum / Float(last - first + 1) * scale
            var decibels = 10 * log10(power + 1e-12)
            // music has less energy up high: tilt by 3 dB per octave around 1 kHz, so the bars read evenly
            let center = sqrt(low * high)
            decibels += 3 * log2(center / 1000)
            bands[band] = min(1, max(0, (decibels + 60) / 56))
        }
        return Result(bands: bands, levels: levels)
    }
}

/// Records what the player outputs to an AAC file in Documents/Recordings.
@Observable
final class OutputRecorder {
    private(set) var isRecording = false
    private(set) var startDate: Date?

    /// Called on the main thread with the file of a finished recording
    @ObservationIgnored
    var onFinish: ((URL) -> Void)?

    @ObservationIgnored
    private let service: AudioPlayerService
    @ObservationIgnored
    private var writer: RecordingWriter?
    private static let filterName = "output-recorder"

    static var directory: URL {
        URL.documentsDirectory.appending(path: "Recordings", directoryHint: .isDirectory)
    }

    static func existingRecordings() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey]
        )) ?? []
        return files
            .filter { $0.pathExtension == "m4a" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    init(service: AudioPlayerService) {
        self.service = service
    }

    func toggle() {
        isRecording ? stop() : start()
    }

    func start() {
        guard !isRecording else { return }
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = Self.directory.appending(path: "Recording \(formatter.string(from: Date())).m4a")
        let writer = RecordingWriter(url: url)
        self.writer = writer
        service.add(filter: FilterEntry(name: Self.filterName) { buffer, _ in
            writer.write(buffer)
        })
        isRecording = true
        startDate = Date()
    }

    func stop() {
        guard isRecording else { return }
        service.removeFilter(named: Self.filterName)
        isRecording = false
        startDate = nil
        if let url = writer?.close() {
            onFinish?(url)
        }
        writer = nil
    }
}

private final class RecordingWriter {
    private let url: URL
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var isClosed = false

    init(url: URL) {
        self.url = url
    }

    /// Called on the tap's thread
    func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        if file == nil {
            let format = buffer.format
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 192_000,
            ]
            file = try? AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
        }
        // the player can be recreated with another output format while recording
        guard let file, file.processingFormat == buffer.format else { return }
        try? file.write(from: buffer)
    }

    /// Closes the file, returns it if anything was recorded
    func close() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        isClosed = true
        let recorded = file != nil && (file?.length ?? 0) > 0
        file = nil
        if !recorded {
            try? FileManager.default.removeItem(at: url)
        }
        return recorded ? url : nil
    }
}
