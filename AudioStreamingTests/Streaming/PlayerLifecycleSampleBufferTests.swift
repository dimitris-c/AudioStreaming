import AVFoundation
#if os(macOS)
import CoreAudio
#endif
import XCTest
@testable import AudioStreaming

/// Runs `PlayerLifecycleTests` with the sample buffer output, plus what is specific to it: the renderer
/// is fed ahead of what is heard, so the player reports item changes, progress and the end of the queue
/// on the renderer's clock.
final class PlayerLifecycleSampleBufferTests: PlayerLifecycleTests {
    override var outputMode: AudioPlayerOutputMode { .renderer }

    /// As on AirPlay: renders as far ahead as the renderer takes (a whole short item), which is what
    /// these tests are about. `testRendersOnlyALittleAheadOnLocalOutputs` covers the local limit.
    override func makePlayer() -> (AudioPlayer, PlayerEventRecorder) {
        let (player, recorder) = super.makePlayer()
        sampleBufferOutput(of: player)?.route.leadLimitOverride = .some(nil)
        return (player, recorder)
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        // the renderer's clock runs only with an output device: none on some CI machines
        try XCTSkipUnless(hasAudioOutputDevice(), "no audio output device")
    }

    func testEndOfQueueIsReportedOnceItIsHeard() throws {
        let url = try makeToneFile(seconds: 1.5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        let started = Date()

        XCTAssertTrue(waitUntil(5) { recorder.finished.contains { $0.reason == .eof } }, "events \(recorder.events)")
        // the file renders ahead of what is heard, but the end is reported when heard
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 1.2, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(1) { player.state == .stopped })
        XCTAssertEqual(player.stopReason, .eof)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testStopWhileTheEndOfTheQueueIsStillPlaying() throws {
        let url = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { recorder.events.contains { $0.hasPrefix("buffered") } && player.progress > 0.3 })
        XCTAssertNotEqual(player.state, .stopped)

        player.stop()

        XCTAssertEqual(player.state, .stopped)
        XCTAssertTrue(waitUntil(2) { !recorder.finished.isEmpty })
        waitUntil(0.5) { false }
        XCTAssertEqual(recorder.finished.map(\.reason), [.userAction], "events \(recorder.events)")
        XCTAssertEqual(player.stopReason, .userAction)
    }

    func testItemChangesAreNotReportedWhilePaused() throws {
        let first = try makeToneFile(seconds: 1.5)
        let second = try makeToneFile(seconds: 1.5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second)
        XCTAssertTrue(waitUntil(2) { player.progress > 0.3 })
        player.pause()

        waitUntil(2.5) { false }
        XCTAssertEqual(recorder.started.count, 1, "events \(recorder.events)")
        XCTAssertTrue(recorder.finished.isEmpty, "events \(recorder.events)")

        player.resume()
        XCTAssertTrue(waitUntil(4) { recorder.started.count == 2 }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testProgressFollowsWhatIsHeard() throws {
        let url = try makeToneFile(seconds: 5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        let startProgress = player.progress
        let start = Date()
        waitUntil(1.5) { false }

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(player.progress - startProgress, elapsed, accuracy: 0.3, "events \(recorder.events)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    func testItemQueuedWhileTheEndOfTheQueueIsHeardPlaysAfterIt() throws {
        let first = try makeToneFile(seconds: 1.5)
        let second = try makeToneFile(seconds: 1)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first)
        // the first item renders to its end well before it is heard
        XCTAssertTrue(waitUntil(5) { recorder.events.contains { $0.hasPrefix("buffered") } && player.progress > 0.2 })
        waitUntil(0.2) { false }
        player.queue(url: second)

        XCTAssertTrue(waitUntil(5) { recorder.started.count == 2 }, "events \(recorder.events)")
        // the first item was not cut: it finished playing
        XCTAssertEqual(recorder.finished.first?.reason, .eof, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(4) { recorder.finished.count == 2 }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testStallStopsTheClockAndResumesWithoutSilenceAhead() throws {
        let url = try makeToneFile(seconds: 5)
        let data = try Data(contentsOf: url)
        let (player, recorder) = makePlayer()
        defer { player.stop() }
        // about 2 seconds of audio, then nothing for 4 seconds, then the rest
        let source = ScriptedStreamSource(data: data, queue: player.sourceQueue, chunks: [
            (bytes: 44 + 2 * 44100 * 4, delay: 0),
            (bytes: data.count, delay: 4),
        ])

        player.play(source: source, entryId: "scripted", format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!)
        XCTAssertTrue(waitUntil(5) { player.state == .bufferring && player.progress > 1.5 }, "events \(recorder.events)")
        let stalledProgress = player.progress
        waitUntil(1) { false }
        // the clock stopped at the end of the audio: nothing is played (or counted) meanwhile
        XCTAssertEqual(player.progress, stalledProgress, accuracy: 0.05)
        XCTAssertLessThan(stalledProgress, 2.1)

        XCTAssertTrue(waitUntil(5) { player.state == .playing }, "events \(recorder.events)")
        let resumedProgress = player.progress
        XCTAssertEqual(resumedProgress, stalledProgress, accuracy: 0.3)
        XCTAssertTrue(waitUntil(5) { recorder.finished.contains { $0.reason == .eof } }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }
}

/// Delivers `data` in scripted chunks: each chunk up to `bytes`, after `delay` seconds.
private final class ScriptedStreamSource: CoreAudioStreamSource {
    weak var delegate: AudioStreamSourceDelegate?
    let underlyingQueue: DispatchQueue
    let audioFileHint: AudioFileTypeID = kAudioFileWAVEType
    var position: Int = 0
    var length: Int { data.count }

    private let data: Data
    private let chunks: [(bytes: Int, delay: TimeInterval)]
    private var isClosed = false

    init(data: Data, queue: DispatchQueue, chunks: [(bytes: Int, delay: TimeInterval)]) {
        self.data = data
        self.underlyingQueue = queue
        self.chunks = chunks
    }

    func close() { isClosed = true }
    private var isStarted = false

    func suspend() {}
    func resume() {}

    /// The player starts reading with `seek(at: 0)`
    func seek(at _: Int) {
        guard !isStarted else { return }
        isStarted = true
        deliver(chunkAt: 0, from: 0)
    }

    private func deliver(chunkAt index: Int, from start: Int) {
        guard index < chunks.count else { return }
        let chunk = chunks[index]
        underlyingQueue.asyncAfter(deadline: .now() + chunk.delay) { [weak self] in
            guard let self, !self.isClosed else { return }
            let end = min(chunk.bytes, self.data.count)
            var offset = start
            while offset < end {
                let next = min(offset + 16384, end)
                self.position = next
                self.delegate?.dataAvailable(source: self, data: self.data.subdata(in: offset ..< next))
                offset = next
            }
            if end >= self.data.count {
                self.delegate?.endOfFileOccurred(source: self)
            } else {
                self.deliver(chunkAt: index + 1, from: end)
            }
        }
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// Item boundaries render while the controls are used: no call may block on a render (the PR 158
    /// review found pause/stop waiting up to 250 ms there).
    func testControlsDoNotBlockAroundItemBoundaries() throws {
        let urls = try (0 ..< 6).map { _ in try makeToneFile(seconds: 0.3) }
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        var slowest: TimeInterval = 0
        func timed(_ action: () -> Void) {
            let start = Date()
            action()
            slowest = max(slowest, Date().timeIntervalSince(start))
        }

        for round in 0 ..< 4 {
            timed { player.play(url: urls[0]) }
            urls.dropFirst().forEach { url in timed { player.queue(url: url) } }
            for _ in 0 ..< 8 {
                waitUntil(0.07) { false }
                timed { player.pause() }
                waitUntil(0.03) { false }
                timed { player.resume() }
            }
            if round % 2 == 0 {
                timed { player.stop() }
            }
        }
        timed { player.stop() }

        // a render-bound wait was 250 ms (PR 158 review): leave room for a loaded machine
        XCTAssertLessThan(slowest, 0.15, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    func testFrameFiltersReceiveAudioWhenItIsHeard() throws {
        let url = try makeToneFile(seconds: 4)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        let lock = NSLock()
        // the filter's position against what was heard when it was called
        var deliveries: [(position: Double, heard: Double)] = []
        player.frameFiltering.add(entry: "probe") { _, when in
            let heard = player.progress
            lock.withLock { deliveries.append((Double(when.sampleTime) / when.sampleRate, heard)) }
        }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        waitUntil(2) { false }
        let heardAtEnd = player.progress
        player.stop()

        let received = lock.withLock { deliveries }
        XCTAssertFalse(received.isEmpty)
        // no filter call ahead of what is heard (by more than a tap buffer)
        for delivery in received {
            XCTAssertLessThan(delivery.position - delivery.heard, 0.15, "\(delivery), events \(recorder.events)")
        }
        // and the filters kept up with it
        let lastPosition = try XCTUnwrap(received.map(\.position).max())
        XCTAssertEqual(lastPosition, heardAtEnd, accuracy: 0.3)
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// The renderer buffers ahead, so the end of an item renders while it is still heard: seeking then
    /// seeks in the item heard.
    func testSeekAfterTheItemFinishedRendering() throws {
        let url = try makeToneFile(seconds: 4)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(6) { player.state == .playing && player.progress > 2.8 })
        player.seek(to: 0.5)

        waitUntil(0.6) { false }
        XCTAssertGreaterThan(player.progress, 0.5, "events \(recorder.events)")
        XCTAssertLessThan(player.progress, 1.5, "events \(recorder.events)")
        XCTAssertTrue(recorder.finished.isEmpty, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(6) { recorder.finished.contains { $0.reason == .eof } }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testSeekBackWhileTheNextItemIsRendering() throws {
        let first = try makeToneFile(seconds: 2)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.1 })
        player.queue(url: second)
        XCTAssertTrue(waitUntil(4) { player.progress > 1.6 })
        XCTAssertEqual(recorder.started, [first.absoluteString], "events \(recorder.events)")

        player.seek(to: 0.3)
        waitUntil(0.6) { false }
        // still the first item, from the seek position, and the change to the next one was not reported
        XCTAssertGreaterThan(player.progress, 0.3, "events \(recorder.events)")
        XCTAssertLessThan(player.progress, 1.3, "events \(recorder.events)")
        XCTAssertEqual(recorder.started, [first.absoluteString], "events \(recorder.events)")
        XCTAssertTrue(recorder.finished.isEmpty, "events \(recorder.events)")

        // then the next item plays
        XCTAssertTrue(waitUntil(5) { recorder.started == [first.absoluteString, second.absoluteString] },
                      "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// The engine keeps running with the sample buffer output: `isEngineRunning` reports the output.
    func testIsEngineRunningFollowsTheOutput() throws {
        let url = try makeToneFile(seconds: 3)
        let (player, _) = makePlayer()
        defer { player.stop() }

        XCTAssertEqual(player.outputMode, .renderer)
        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing })
        XCTAssertTrue(player.isEngineRunning)
        player.pause()
        XCTAssertFalse(player.isEngineRunning)
        player.resume()
        XCTAssertTrue(player.isEngineRunning)
        player.stop()
        XCTAssertFalse(player.isEngineRunning)
    }
}

/// The player's sample buffer output (a private property)
func sampleBufferOutput(of player: AudioPlayer) -> SampleBufferAudioOutput? {
    Mirror(reflecting: player).children.first { $0.label == "sampleBufferOutput" }?.value as? SampleBufferAudioOutput
}

/// Whether the machine has an audio output device (the renderer's clock depends on it)
func hasAudioOutputDevice() -> Bool {
    #if os(macOS)
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
    return status == noErr && deviceID != kAudioObjectUnknown
    #else
    return true
    #endif
}

extension PlayerLifecycleSampleBufferTests {
    /// The renderer takes several items ahead (an AirPlay speaker can take whole tracks): the progress
    /// follows the item heard through every change, not only the last one rendered.
    func testProgressFollowsEachOfSeveralItemsRenderedAhead() throws {
        let parts = try (0 ..< 3).map { _ in try makeToneFile(seconds: 0.8) }
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: parts[0])
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        parts.dropFirst().forEach { player.queue(url: $0) }

        var samples: [(started: Int, progress: Double)] = []
        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline, recorder.finished.count < 3 {
            samples.append((recorder.started.count, player.progress))
            waitUntil(0.05) { false }
        }
        XCTAssertEqual(recorder.started, parts.map(\.absoluteString), "events \(recorder.events)")
        // within each item, the progress moves on from 0 to its length
        for item in 1 ... 3 {
            let progress = samples.filter { $0.started == item }.map(\.progress)
            XCTAssertGreaterThan(progress.max() ?? 0, 0.4, "item \(item): \(progress)")
            XCTAssertLessThanOrEqual(progress.max() ?? 0, 0.85, "item \(item): \(progress)")
        }
    }

    /// The next item's audio arrives after the end of the current one rendered: the output waits for
    /// it instead of padding the end with silence, so the two play gapless.
    func testNoSilenceBetweenItemsWhenTheNextOneArrivesLate() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let first = try Data(contentsOf: makeToneFile(seconds: 1.5))
        let second = try Data(contentsOf: makeToneFile(seconds: 1.5))
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        let lock = NSLock()
        var longestSilence = 0
        var silence = 0
        var heardAudio = false
        player.frameFiltering.add(entry: "silence") { buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            lock.withLock {
                for index in 0 ..< Int(buffer.frameLength) {
                    if samples[index] == 0 {
                        silence += 1
                    } else {
                        if heardAudio { longestSilence = max(longestSilence, silence) }
                        heardAudio = true
                        silence = 0
                    }
                }
            }
        }

        player.play(source: ScriptedStreamSource(data: first, queue: player.sourceQueue, chunks: [(first.count, 0.3)]),
                    entryId: "first", format: format)
        // queued before the first item's audio arrives (`play` clears the queue until it starts)
        XCTAssertTrue(waitUntil(5) { recorder.started == ["first"] })
        // like a remote stream: its audio arrives after the end of the first one rendered
        player.queue(source: ScriptedStreamSource(data: second, queue: player.sourceQueue, chunks: [(second.count, 1.0)]),
                     entryId: "second", format: format)
        XCTAssertTrue(waitUntil(8) { recorder.finished.count == 2 }, "events \(recorder.events)")
        // a zero sample in a 440 Hz tone is a crossing, not a gap
        XCTAssertLessThan(lock.withLock { longestSilence }, 10, "events \(recorder.events)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// On the device's own outputs the output renders only a little ahead (engine changes are heard
    /// quickly); without a limit (AirPlay, CarPlay) it renders as far ahead as the renderer takes.
    func testRendersOnlyALittleAheadOnLocalOutputs() throws {
        let url = try makeToneFile(seconds: 8)
        let (player, _) = makePlayer()
        defer { player.stop() }
        let output = try XCTUnwrap(sampleBufferOutput(of: player))

        output.route.leadLimitOverride = .some(0.3)
        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.5 })
        waitUntil(1) { false }
        // the limit, plus at most one 4096-frame render
        XCTAssertLessThan(output.unheardContentSeconds(), 0.3 + 0.1)
        XCTAssertGreaterThan(output.unheardContentSeconds(), 0.1, "still ahead enough to play")

        output.route.leadLimitOverride = .some(nil)
        waitUntil(1) { false }
        XCTAssertGreaterThan(output.unheardContentSeconds(), 0.5, "the renderer takes more without a limit")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// Items are rendered ahead of what is heard (as on AirPlay): removing one of them from the queue
    /// still keeps it from playing, and the item heard plays on.
    func testRemovingAnItemAlreadyRenderedAheadSkipsIt() throws {
        let urls = try (0 ..< 3).map { _ in try makeToneFile(seconds: 0.6) }
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: urls[0])
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        urls.dropFirst().forEach { player.queue(url: $0) }
        // the next items render ahead while the first one plays
        waitUntil(0.2) { false }
        XCTAssertLessThan(player.progress, 0.5, "still the first item")
        player.removeFromQueue(url: urls[1])

        XCTAssertTrue(waitUntil(5) { recorder.finished.count == 2 }, "events \(recorder.events)")
        waitUntil(0.3) { false }
        XCTAssertEqual(recorder.started, [urls[0], urls[2]].map(\.absoluteString), "events \(recorder.events)")
        XCTAssertEqual(recorder.finished.map(\.id), [urls[0], urls[2]].map(\.absoluteString), "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// Inserting after an item rendered ahead of what is heard plays the new item right after it.
    func testInsertingAfterAnItemAlreadyRenderedAhead() throws {
        let urls = try (0 ..< 3).map { _ in try makeToneFile(seconds: 0.5) }
        let inserted = try makeToneFile(seconds: 0.5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: urls[0])
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        urls.dropFirst().forEach { player.queue(url: $0) }
        waitUntil(0.2) { false }
        XCTAssertLessThan(player.progress, 0.45, "still the first item")
        player.queue(url: inserted, after: urls[1])

        XCTAssertTrue(waitUntil(6) { recorder.finished.count == 4 }, "events \(recorder.events)")
        XCTAssertEqual(recorder.started, [urls[0], urls[1], inserted, urls[2]].map(\.absoluteString), "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// A failed renderer (e.g. after a media services reset) stops the player in `.error` and reports it,
    /// instead of leaving it silent in `.playing`.
    func testRendererFailureStopsAndReportsAnError() throws {
        let url = try makeToneFile(seconds: 5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        try XCTUnwrap(sampleBufferOutput(of: player)).simulateRendererFailure()

        XCTAssertTrue(waitUntil(2) { recorder.errors.contains(.audioSystemError(.playerStartError)) }, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(1) { player.state == .error }, "state \(player.state)")
        XCTAssertFalse(player.isEngineRunning)
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// The audio required to resume after a stall can't exceed what the buffer holds: with a 3 s
    /// buffer and 7 s required after an underrun, a live stream must still resume.
    func testStallResumesWhenTheBufferIsSmallerThanTheResumeThreshold() throws {
        let url = try makeToneFile(seconds: 12)
        let data = try Data(contentsOf: url)
        let player = AudioPlayer(configuration: AudioPlayerConfiguration(
            bufferSizeInSeconds: 3,
            secondsRequiredToStartPlaying: 1,
            secondsRequiredToStartPlayingAfterBufferUnderrun: 7,
            enableLogs: false,
            outputMode: .renderer
        ))
        player.volume = 0
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        defer { player.stop() }
        // like a live stream: 2 s, nothing for 3 s, then 6 s more, and no end
        let source = ScriptedStreamSource(data: data, queue: player.sourceQueue, chunks: [
            (bytes: 44 + 2 * 44100 * 4, delay: 0),
            (bytes: 44 + 8 * 44100 * 4, delay: 3),
        ])

        player.play(source: source, entryId: "live", format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!)
        XCTAssertTrue(waitUntil(6) { player.state == .bufferring && player.progress > 1.5 }, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(8) { player.state == .playing && player.progress > 2.5 }, "never resumed, events \(recorder.events)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// A frame filter can drop the last reference to the player: it is then freed on the queue that
    /// delivers the filters, which must not wait on itself.
    func testReleasingThePlayerFromAFrameFilter() throws {
        final class Holder { var player: AudioPlayer? }
        let url = try makeToneFile(seconds: 4)
        let holder = Holder()
        let released = DispatchSemaphore(value: 0)
        do {
            let (player, _) = makePlayer()
            holder.player = player
            player.frameFiltering.add(entry: "release") { _, _ in
                guard holder.player != nil else { return }
                holder.player = nil
                released.signal()
            }
            player.play(url: url)
        }
        let deadline = Date().addingTimeInterval(8)
        var done = false
        while !done, Date() < deadline {
            done = released.wait(timeout: .now()) == .success
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(done, "the filter never ran or releasing the player hung")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// On AirPlay the renderer takes the audio far ahead, so a filter added mid-track (opening a
    /// spectrum screen) must still get the audio being heard, not wait for the next render.
    func testFrameFilterAddedMidTrackGetsTheAudioHeardRightAway() throws {
        let url = try makeToneFile(seconds: 6)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        // the whole item renders ahead (no lead limit, as on AirPlay)
        XCTAssertTrue(waitUntil(5) { recorder.events.contains { $0.hasPrefix("buffered") } && player.progress > 0.5 })
        waitUntil(0.5) { false }

        let lock = NSLock()
        var positions: [Double] = []
        player.frameFiltering.add(entry: "spectrum") { _, when in
            lock.withLock { positions.append(Double(when.sampleTime) / when.sampleRate) }
        }
        let heardWhenAdded = player.progress
        XCTAssertTrue(waitUntil(0.5) { !lock.withLock { positions.isEmpty } }, "the filter got nothing")
        let first = try XCTUnwrap(lock.withLock { positions.first })
        XCTAssertEqual(first, heardWhenAdded, accuracy: 0.25, "the filter starts with what is heard")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// After a media services reset the output continues from what was heard, with the audio it had
    /// rendered ahead, and the events still to come (the next item) arrive.
    func testContinuesAfterAMediaServicesReset() throws {
        let first = try makeToneFile(seconds: 3)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        player.queue(url: second)
        XCTAssertTrue(waitUntil(5) { player.progress > 1 })
        let heardBefore = player.progress
        let output = try XCTUnwrap(sampleBufferOutput(of: player))
        output.simulateMediaServicesReset()

        // it keeps going from where it was
        var lowest = Double.infinity
        waitUntil(0.6) {
            lowest = min(lowest, player.progress)
            return false
        }
        XCTAssertGreaterThan(lowest, heardBefore - 0.2, "went back")
        XCTAssertGreaterThan(player.progress, heardBefore + 0.3, "didn't continue")
        // (a short stall right after is possible on a busy machine, e.g. CI running tests in parallel)
        XCTAssertTrue(waitUntil(2) { player.state == .playing }, "state \(player.state), events \(recorder.events)")

        XCTAssertTrue(waitUntil(6) { recorder.finished.count == 2 }, "events \(recorder.events)")
        XCTAssertEqual(recorder.started, [first, second].map(\.absoluteString))
        XCTAssertEqual(recorder.finished.last?.reason, .eof)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// A reset while paused stays paused, and resumes from the same place.
    func testStaysPausedAfterAMediaServicesReset() throws {
        let url = try makeToneFile(seconds: 3)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.5 })
        player.pause()
        waitUntil(0.2) { false }
        let pausedAt = player.progress
        try XCTUnwrap(sampleBufferOutput(of: player)).simulateMediaServicesReset()
        waitUntil(0.5) { false }
        XCTAssertEqual(player.progress, pausedAt, accuracy: 0.05)
        XCTAssertEqual(player.state, .paused)

        player.resume()
        XCTAssertTrue(waitUntil(2) { player.progress > pausedAt + 0.3 }, "progress \(player.progress)")
        XCTAssertTrue(waitUntil(4) { recorder.finished.last?.reason == .eof }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// A reset right after recovering from one is reported instead of looping.
    func testAMediaServicesResetRightAfterRecoveringReportsAnError() throws {
        let url = try makeToneFile(seconds: 5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        let output = try XCTUnwrap(sampleBufferOutput(of: player))
        output.simulateMediaServicesReset()
        waitUntil(0.2) { false }
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
        output.simulateMediaServicesReset()

        XCTAssertTrue(waitUntil(2) { recorder.errors.contains(.audioSystemError(.playerStartError)) }, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(1) { player.state == .error }, "state \(player.state)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// A partial flush can fail (too close to what is heard), leaving everything enqueued: the output
    /// flushes it all and enqueues again up to the edit, so the removed item still doesn't play.
    func testRemovingAnItemRenderedAheadWhenThePartialFlushFails() throws {
        let urls = try (0 ..< 3).map { _ in try makeToneFile(seconds: 0.6) }
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: urls[0])
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        urls.dropFirst().forEach { player.queue(url: $0) }
        waitUntil(0.2) { false }
        XCTAssertLessThan(player.progress, 0.5, "still the first item")
        try XCTUnwrap(sampleBufferOutput(of: player)).failsNextPartialFlush = true
        player.removeFromQueue(url: urls[1])

        XCTAssertTrue(waitUntil(5) { recorder.finished.count == 2 }, "events \(recorder.events)")
        waitUntil(0.3) { false }
        XCTAssertEqual(recorder.started, [urls[0], urls[2]].map(\.absoluteString), "events \(recorder.events)")
        XCTAssertEqual(recorder.finished.last?.reason, .eof)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    func testInsertingAfterAnItemRenderedAheadWhenThePartialFlushFails() throws {
        let urls = try (0 ..< 3).map { _ in try makeToneFile(seconds: 0.5) }
        let inserted = try makeToneFile(seconds: 0.5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: urls[0])
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0 })
        urls.dropFirst().forEach { player.queue(url: $0) }
        waitUntil(0.2) { false }
        XCTAssertLessThan(player.progress, 0.45, "still the first item")
        try XCTUnwrap(sampleBufferOutput(of: player)).failsNextPartialFlush = true
        player.queue(url: inserted, after: urls[1])

        XCTAssertTrue(waitUntil(6) { recorder.finished.count == 4 }, "events \(recorder.events)")
        XCTAssertEqual(recorder.started, [urls[0], urls[1], inserted, urls[2]].map(\.absoluteString), "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }

    /// A renderer failure while paused is reported when playback resumes, instead of resuming silently.
    func testRendererFailureWhilePausedIsReportedOnResume() throws {
        let url = try makeToneFile(seconds: 5)
        let (player, recorder) = makePlayer()
        defer { player.stop() }

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        player.pause()
        waitUntil(0.2) { false }
        try XCTUnwrap(sampleBufferOutput(of: player)).simulateRendererFailure()
        waitUntil(0.3) { false }
        XCTAssertTrue(recorder.errors.isEmpty, "nothing to report while paused")

        player.resume()
        XCTAssertTrue(waitUntil(2) { recorder.errors.contains(.audioSystemError(.playerStartError)) }, "events \(recorder.events)")
        XCTAssertTrue(waitUntil(1) { player.state == .error }, "state \(player.state)")

        // the next playback gets a working renderer
        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.3 }, "state \(player.state)")
    }

    /// With no lead limit (AirPlay), it renders ahead only as far as the audio kept to enqueue again.
    func testRendersAheadAtMostWhatTheHistoryHolds() throws {
        let url = try makeToneFile(seconds: 4)
        let (player, recorder) = makePlayer()
        defer { player.stop() }
        let output = try XCTUnwrap(sampleBufferOutput(of: player))
        output.maxHistoryFrames = 44100

        player.play(url: url)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.5 })
        var mostAhead = 0.0
        waitUntil(1) {
            mostAhead = max(mostAhead, output.unheardContentSeconds())
            return false
        }
        XCTAssertLessThanOrEqual(mostAhead, 1.05)
        XCTAssertGreaterThan(mostAhead, 0.5, "still renders ahead")

        XCTAssertTrue(waitUntil(6) { recorder.finished.last?.reason == .eof }, "events \(recorder.events)")
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)")
    }
}

extension PlayerLifecycleSampleBufferTests {
    /// Reading the next item while one plays isn't buffering: the state stays `.playing` even while
    /// the output renders nothing for a while (here, rendered as far ahead as the history holds).
    func testStaysPlayingWhileTheNextItemIsRead() throws {
        let first = try makeToneFile(seconds: 3)
        let second = try makeToneFile(seconds: 2)
        let (player, recorder) = makePlayer()
        defer { player.stop() }
        try XCTUnwrap(sampleBufferOutput(of: player)).maxHistoryFrames = 44100

        player.play(url: first)
        XCTAssertTrue(waitUntil(5) { player.state == .playing && player.progress > 0.2 })
        player.queue(url: second)
        var states = Set<AudioPlayerState>()
        waitUntil(1) {
            states.insert(player.state)
            return false
        }
        XCTAssertEqual(states, [.playing], "events \(recorder.events)")
    }
}
