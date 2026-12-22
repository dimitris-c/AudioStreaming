import AVFoundation
import XCTest
@testable import AudioStreaming

/// Stubs HTTP responses at the URLProtocol layer so tests inspect real URLSessionTask states
/// without external network. Main stream responses deliver an initial chunk and stay open until
/// cancelled or explicitly finished/failed by the test.
private final class HeldOpenStreamProtocol: URLProtocol {
    fileprivate let instanceID = UUID()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasPrefix("pause-suspend-") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let host = url.host ?? ""
        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        let isProbe = rangeHeader == "bytes=0-1"
        let chunkLength = StreamStubRegistry.shared.register(
            instance: self, id: instanceID, host: host, isProbe: isProbe, rangeHeader: rangeHeader
        )

        var startByte = 0
        if let rangeHeader, let dashIndex = rangeHeader.firstIndex(of: "-") {
            let valueStart = rangeHeader.index(rangeHeader.startIndex, offsetBy: 6) // drop "bytes="
            if let parsed = Int(rangeHeader[valueStart ..< dashIndex]) {
                startByte = parsed
            }
        }

        let snapshot = StreamStubRegistry.shared.snapshot()
        var headerFields = [
            "Content-Type": "audio/mpeg",
            "Accept-Ranges": snapshot.acceptRanges ? "bytes" : "none",
            "Connection": "keep-alive"
        ]
        var chunk = Data()
        if isProbe {
            headerFields["Content-Length"] = "2"
            headerFields["Content-Range"] = "bytes 0-1/\(snapshot.body.count)"
        } else if snapshot.statusCode == 206 {
            let remaining = max(0, snapshot.body.count - startByte)
            headerFields["Content-Length"] = "\(remaining)"
            headerFields["Content-Range"] = "bytes \(startByte)-\(max(startByte, snapshot.body.count - 1))/\(snapshot.body.count)"
            let sendCount = min(remaining, chunkLength)
            if sendCount > 0 {
                chunk = snapshot.body.subdata(in: startByte ..< (startByte + sendCount))
            }
        } else {
            headerFields["Content-Length"] = "\(snapshot.body.count)"
            let sendCount = min(snapshot.body.count, chunkLength)
            if sendCount > 0 {
                chunk = snapshot.body.subdata(in: 0 ..< sendCount)
            }
        }

        if let response = HTTPURLResponse(url: url, statusCode: snapshot.statusCode, httpVersion: "HTTP/1.1", headerFields: headerFields) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        if !chunk.isEmpty {
            client?.urlProtocol(self, didLoad: chunk)
        }
    }

    override func stopLoading() {
        StreamStubRegistry.shared.unregister(id: instanceID)
    }

    fileprivate func sendFailure(_ error: Error) {
        client?.urlProtocol(self, didFailWithError: error)
    }

    fileprivate func sendFinish() {
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class StreamStubRegistry {
    static let shared = StreamStubRegistry()

    struct Snapshot {
        let body: Data
        let statusCode: Int
        let acceptRanges: Bool
        let mainChunkLength: Int
    }

    private let lock = UnfairLock()
    private var body = Data(repeating: 0x5A, count: 1_000_000)
    private var statusCode = 206
    private var acceptRanges = true
    private var mainChunkLength = 16_384
    private var chunkLengthForMainRequest: [String: (Int) -> Int] = [:]
    private var mainStartCounts: [String: Int] = [:]
    private var rangeHeadersByHost: [String: [String?]] = [:]
    private var rangeStartCounts: [String: [String: Int]] = [:]
    private var activeMainInstances: [String: [UUID: HeldOpenStreamProtocol]] = [:]
    private var hostByInstanceID: [UUID: String] = [:]
    private var finishedIDs: Set<UUID> = []

    private init() {}

    func configure(host: String, body: Data? = nil, statusCode: Int = 206, acceptRanges: Bool = true,
                   mainChunkLength: Int = 16_384, chunkLengthForMainRequest: ((Int) -> Int)? = nil)
    {
        lock.withLock {
            self.body = body ?? Data(repeating: 0x5A, count: 1_000_000)
            self.statusCode = statusCode
            self.acceptRanges = acceptRanges
            self.mainChunkLength = mainChunkLength
            self.chunkLengthForMainRequest[host] = chunkLengthForMainRequest
            mainStartCounts[host] = 0
            rangeHeadersByHost[host] = []
            rangeStartCounts[host] = [:]
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(body: body, statusCode: statusCode, acceptRanges: acceptRanges, mainChunkLength: mainChunkLength)
        }
    }

    func register(instance: HeldOpenStreamProtocol, id: UUID, host: String, isProbe: Bool, rangeHeader: String?) -> Int {
        lock.withLock {
            hostByInstanceID[id] = host
            if isProbe {
                return 0
            }
            let index = (mainStartCounts[host] ?? 0) + 1
            mainStartCounts[host] = index
            rangeHeadersByHost[host, default: []].append(rangeHeader)
            if let rangeHeader {
                rangeStartCounts[host, default: [:]][rangeHeader, default: 0] += 1
            }
            activeMainInstances[host, default: [:]][id] = instance
            return chunkLengthForMainRequest[host]?(index) ?? mainChunkLength
        }
    }

    func unregister(id: UUID) {
        lock.withLock {
            guard let host = hostByInstanceID.removeValue(forKey: id) else { return }
            activeMainInstances[host]?[id] = nil
        }
    }

    func mainRequestCount(host: String) -> Int {
        lock.withLock { mainStartCounts[host] ?? 0 }
    }

    func mainStartCount(host: String, range: String) -> Int {
        lock.withLock { rangeStartCounts[host]?[range] ?? 0 }
    }

    func rangeHeaders(host: String) -> [String?] {
        lock.withLock { rangeHeadersByHost[host] ?? [] }
    }

    func failActiveMainStreams(host: String, error: Error) {
        let toFail: [HeldOpenStreamProtocol] = lock.withLock {
            var result: [HeldOpenStreamProtocol] = []
            for (id, instance) in activeMainInstances[host] ?? [:] where !finishedIDs.contains(id) {
                finishedIDs.insert(id)
                result.append(instance)
            }
            return result
        }
        for instance in toFail {
            instance.sendFailure(error)
        }
    }

    func finishActiveMainStreams(host: String) {
        let toFinish: [HeldOpenStreamProtocol] = lock.withLock {
            var result: [HeldOpenStreamProtocol] = []
            for (id, instance) in activeMainInstances[host] ?? [:] where !finishedIDs.contains(id) {
                finishedIDs.insert(id)
                result.append(instance)
            }
            return result
        }
        for instance in toFinish {
            instance.sendFinish()
        }
    }
}

private final class StubNetStatusProvider: NetStatusProvider {
    private let lock = UnfairLock()
    private var _isConnected = true
    private var _didReadDisconnected = false

    var isConnected: Bool {
        get {
            lock.withLock {
                if !_isConnected { _didReadDisconnected = true }
                return _isConnected
            }
        }
        set { lock.withLock { _isConnected = newValue } }
    }

    var didReadDisconnected: Bool { lock.withLock { _didReadDisconnected } }

    var connectionType: NetConnectionType { .wifi(connected: isConnected) }
    private(set) var connectionChange: ((NetConnectionType) -> Void)?

    func start(connectionChange: @escaping (NetConnectionType) -> Void) {
        self.connectionChange = connectionChange
    }

    func stop() {}

    func triggerConnectedChange() {
        connectionChange?(.wifi(connected: true))
    }
}

private final class SourceEventSpy: AudioStreamSourceDelegate {
    private let lock = UnfairLock()
    private var _data = Data()
    private var _errors: [Error] = []
    private var _eofCount = 0

    var data: Data { lock.withLock { _data } }
    var byteCount: Int { lock.withLock { _data.count } }
    var errorCount: Int { lock.withLock { _errors.count } }
    var eofCount: Int { lock.withLock { _eofCount } }

    func dataAvailable(source _: CoreAudioStreamSource, data: Data) {
        lock.withLock { _data.append(data) }
    }

    func errorOccurred(source _: CoreAudioStreamSource, error: Error) {
        lock.withLock { _errors.append(error) }
    }

    func endOfFileOccurred(source _: CoreAudioStreamSource) {
        lock.withLock { _eofCount += 1 }
    }

    func metadataReceived(data _: [String: String]) {}
}

final class RemoteAudioSourceSuspendTests: XCTestCase {
    private var sources: [RemoteAudioSource] = []
    private var clients: [NetworkingClient] = []
    private var players: [AudioPlayer] = []

    override func tearDown() {
        for player in players { player.stop() }
        players = []
        for source in sources { source.close() }
        sources = []
        for client in clients { client.session.invalidateAndCancel() }
        clients = []
        super.tearDown()
    }

    // MARK: - 1. Normal pause/resume suspends/resumes URLSessionTask

    func testSuspendSuspendsURLSessionTaskAndResumeRestoresIt() async {
        let (source, networking, url) = makeSource()
        source.seek(at: 0)

        let runningTask = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(runningTask)

        source.suspend()
        let suspendedState = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspendedState, .suspended)
        XCTAssertTrue(source.streamOperationQueue.isSuspended)

        let pausedRequestCount = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        source.resume()
        let resumedState = await waitForMainTaskState(networking: networking, host: url.host!, expected: .running)
        XCTAssertEqual(resumedState, .running)
        XCTAssertFalse(source.streamOperationQueue.isSuspended)

        let resumedTask = await mainStreamTask(networking: networking, host: url.host!)
        let resumedID = resumedTask?.taskIdentifier
        let originalID = runningTask?.taskIdentifier
        XCTAssertEqual(resumedID, originalID, "resume should resume the suspended task, not reopen")
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), pausedRequestCount)
    }

    func testRepeatedPauseResumeCyclesReuseSameTask() async {
        let (source, networking, url) = makeSource()
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        let originalID = running?.taskIdentifier
        XCTAssertNotNil(originalID)

        for _ in 0 ..< 5 {
            source.suspend()
            let s = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
            XCTAssertEqual(s, .suspended)
            source.resume()
            let r = await waitForMainTaskState(networking: networking, host: url.host!, expected: .running)
            XCTAssertEqual(r, .running)
        }
        let finalTask = await mainStreamTask(networking: networking, host: url.host!)
        XCTAssertEqual(finalTask?.taskIdentifier, originalID)
    }

    // MARK: - 2. Seek suspension regression (seek trap) and AudioPlayer seek wiring

    func testSeekForSuspensionFollowedBySeekReopensRunningWithoutResume() async {
        let (source, networking, url) = makeSource()
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)
        let firstBytesReceived = await waitUntil { spy.byteCount > 0 }
        XCTAssertTrue(firstBytesReceived)

        // Exact sequence AudioPlayer.seek triggers on the source: suspendForSeek(), later seek(at:), NO resume().
        source.suspendForSeek()
        source.seek(at: 50_000)

        let reopenedTask = await waitForMainTask(networking: networking, host: url.host!, state: .running, range: "bytes=50000-")
        XCTAssertNotNil(reopenedTask)
        let queueUnsuspended = await waitUntil { !source.streamOperationQueue.isSuspended }
        XCTAssertTrue(queueUnsuspended)
        let oldTask = running
        if let oldTask {
            let oldCancelled = await waitUntil { oldTask.state == .completed || oldTask.state == .canceling }
            XCTAssertTrue(oldCancelled)
        }

        let bytesBefore = spy.byteCount
        let moreDataArrived = await waitUntil { spy.byteCount > bytesBefore }
        XCTAssertTrue(moreDataArrived, "decode queue must deliver data to the delegate after seek-while-playing reopen")
        let activeTasks = await mainStreamTasks(networking: networking, host: url.host!)
        XCTAssertEqual(activeTasks.count, 1)
    }

    func testAudioPlayerSeekUsesSuspendForSeekInsteadOfUserPause() async throws {
        let spy = SeekTrackingSource(underlyingQueue: DispatchQueue(label: "player.seek.tracking.source"))
        let player = AudioPlayer()
        player.volume = 0
        players.append(player)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        player.play(source: spy, entryId: "track-1", format: format)

        // Wait until `setCurrentReading` on `sourceQueue` opened the source and set `audioPlayingEntry`
        // (assigned later in the same `setCurrentReading` call), then drain `sourceQueue` so its initial
        // source passes have run before calling `seek(to:)` once.
        let opened = await waitUntil { spy.seekCount > 0 }
        XCTAssertTrue(opened)
        for _ in 0 ..< 2 {
            await withCheckedContinuation { continuation in
                player.sourceQueue.async { continuation.resume() }
            }
        }
        player.seek(to: 5.0)
        await withCheckedContinuation { continuation in
            player.sourceQueue.async { continuation.resume() }
        }

        let seekSuspends = spy.suspendForSeekCount
        let userSuspends = spy.suspendCount
        XCTAssertEqual(seekSuspends, 1, "AudioPlayer.seek(to:) must suspend for seek, not user-pause")
        XCTAssertEqual(userSuspends, 0, "AudioPlayer.seek(to:) must not mark the source user-paused")
    }

    func testDefaultSuspendForSeekForwardsToSuspend() {
        let source = PlainSource()
        source.suspendForSeek()
        XCTAssertEqual(source.suspendCount, 1)
    }

    // MARK: - 3. Pause longer than dataGapWatch timeout

    func testPauseLongerThanDataGapTimeoutDoesNotReopenOrTriggerGap() async {
        let (source, networking, url) = makeSource(dataGapTimeout: 0.25)
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        let originalID = running?.taskIdentifier
        XCTAssertNotNil(originalID)
        // Stream delivered its initial chunk and now goes silent: without pause, dataGapWatch (0.25s)
        // would declare a stall and reopen.
        let receivedData = await waitUntil { spy.byteCount > 0 }
        XCTAssertTrue(receivedData)

        source.suspend()
        let suspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspended, .suspended)

        let requestCountAtPause = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        let stayedQuiet = await staysFlatAndSuspended(networking: networking, host: url.host!,
                                                       expectedTaskID: originalID,
                                                       requestCount: requestCountAtPause,
                                                       duration: 1.0)
        XCTAssertTrue(stayedQuiet, "paused stream must not open new requests or lose task suspension past gap timeout")
        XCTAssertTrue(source.streamOperationQueue.isSuspended)

        source.resume()
        let resumed = await waitForMainTaskState(networking: networking, host: url.host!, expected: .running)
        XCTAssertEqual(resumed, .running)
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), requestCountAtPause)
    }

    // MARK: - 4. Retry / network path change while paused

    func testPendingRetryAndFailuresAtPauseDoNotReopenUntilResume() async {
        let (source, networking, url) = makeSource(
            dataGapTimeout: 10,
            retryInterval: .milliseconds(150)
        )
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)

        // Fail the task and pause right away: whether the retry timer was already scheduled or the
        // failure arrives after suspend(), neither may reopen while paused.
        StreamStubRegistry.shared.failActiveMainStreams(host: url.host!, error: URLError(.networkConnectionLost))
        source.suspend()

        let countAtPause = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        // Trigger another failure while paused too.
        StreamStubRegistry.shared.failActiveMainStreams(host: url.host!, error: URLError(.timedOut))
        let flat = await waitForDurationChecking(0.6) { [networking, host = url.host!] in
            await self.mainStreamSnapshots(networking: networking, host: host).allSatisfy { $0.state == .suspended }
        }
        XCTAssertTrue(flat, "all stream tasks must stay suspended while paused despite pending retry/failures")
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), countAtPause, "retry must not open requests while paused")

        source.resume()
        let settled = await waitUntil {
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: url.host!)
            return snapshot.count == 1 && snapshot.first?.state == .running
        }
        XCTAssertTrue(settled, "resume must result in at most one clean running stream")
        // Over the next window (after any reopen's `startLoading` would have landed), at most one new
        // main stream start may occur and exactly one active running task may remain.
        let stayedSingle = await waitForDurationChecking(0.4) { [networking, host = url.host!] in
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: host)
            let started = StreamStubRegistry.shared.mainRequestCount(host: host)
            return snapshot.count == 1 && snapshot.first?.state == .running && started <= countAtPause + 1
        }
        XCTAssertTrue(stayedSingle, "resume must produce at most one clean running stream and no extra reopens")
        let finalCount = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        XCTAssertLessThanOrEqual(finalCount, countAtPause + 1)
    }

    func testNetworkPathChangeWhilePausedDoesNotReopenUntilResume() async {
        let netStatus = StubNetStatusProvider()
        let (source, networking, url) = makeSource(dataGapTimeout: 5, retryInterval: .milliseconds(150), netStatus: netStatus)
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)

        netStatus.isConnected = false
        StreamStubRegistry.shared.failActiveMainStreams(host: url.host!, error: URLError(.notConnectedToInternet))
        let readDisconnected = await waitUntil { netStatus.didReadDisconnected }
        XCTAssertTrue(readDisconnected, "precondition: failure handler saw network offline before pause")
        // `handleFailedStreamEvent` runs on `networkQueue`; a barrier block after it returns guarantees
        // `waitingForNetwork` was set before we continue, without reading it unlocked from this thread.
        await withCheckedContinuation { continuation in
            networking.networkQueue.async { continuation.resume() }
        }

        source.suspend()
        netStatus.isConnected = true
        netStatus.triggerConnectedChange()
        netStatus.triggerConnectedChange()

        let countAtPause = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        let stayedSuspended = await waitForDurationChecking(0.5) { [networking, host = url.host!] in
            await self.mainStreamSnapshots(networking: networking, host: host).allSatisfy { $0.state == .suspended }
        }
        XCTAssertTrue(stayedSuspended)
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), countAtPause, "path change while paused must not reopen")

        source.resume()
        let singleRunning = await waitUntil {
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: url.host!)
            return snapshot.count == 1 && snapshot.first?.state == .running
        }
        XCTAssertTrue(singleRunning, "resume after deferred path-change recovery must produce one clean running stream")
    }

    // MARK: - 5. Seek while user-paused

    func testSeekWhileUserPausedStaysPausedUntilResumeThenRunsOnceAtNewPosition() async {
        let (source, networking, url) = makeSource()
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)

        source.suspend()
        let initiallySuspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(initiallySuspended, .suspended)

        source.seek(at: 120_000)
        let targetTask = await waitForMainTaskObject(networking: networking, host: url.host!, range: "bytes=120000-")
        let targetID = targetTask?.taskIdentifier
        XCTAssertNotNil(targetID)

        // Probe requests are allowed; main stream for the new position must not even start loading while paused.
        XCTAssertEqual(StreamStubRegistry.shared.mainStartCount(host: url.host!, range: "bytes=120000-"), 0)
        XCTAssertTrue(source.streamOperationQueue.isSuspended)

        let stayedPaused = await waitForDurationChecking(0.4) { [networking, host = url.host!] in
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: host)
            return snapshot.allSatisfy { $0.state == .suspended }
        }
        XCTAssertTrue(stayedPaused)
        XCTAssertTrue(source.streamOperationQueue.isSuspended)

        let bytesBeforeResume = spy.byteCount
        source.resume()
        let targetRunning = await waitForMainTaskState(networking: networking, host: url.host!, expected: .running, range: "bytes=120000-")
        XCTAssertEqual(targetRunning, .running)
        let taskAfterResume = await mainStreamTask(networking: networking, host: url.host!, range: "bytes=120000-")
        XCTAssertEqual(taskAfterResume?.taskIdentifier, targetID, "resume should run the seek's task, not reopen again")

        let gotNewData = await waitUntil { spy.byteCount > bytesBeforeResume }
        XCTAssertTrue(gotNewData, "resumed seek stream must deliver new bytes to the delegate")
        let activeMain = await mainStreamTasks(networking: networking, host: url.host!)
        XCTAssertEqual(activeMain.count, 1)
        let startedOnceAndStaysOnce = await waitForDurationChecking(0.2) {
            StreamStubRegistry.shared.mainStartCount(host: url.host!, range: "bytes=120000-") == 1
        }
        XCTAssertTrue(startedOnceAndStaysOnce, "seek task must start loading exactly once on resume")
    }

    // MARK: - 6. close() while suspended

    func testCloseWhileSuspendedCancelsTaskRemovesFromMapAndNeverReopens() async {
        let (source, networking, url) = makeSource(dataGapTimeout: 0.2, retryInterval: .milliseconds(100))
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)
        guard let task = running else { return }
        let stream = networking.dataStream(for: task)
        XCTAssertNotNil(stream)

        source.suspend()
        let suspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspended, .suspended)

        source.close()
        XCTAssertNil(networking.dataStream(for: task), "task must be removed from NetworkingClient's map")
        if let stream {
            XCTAssertNil(networking.sessionTask(for: stream), "stream's task lookup in NetworkingClient must be cleared")
        }
        let cancelled = await waitUntil { task.state == .canceling || task.state == .completed }
        XCTAssertTrue(cancelled)

        let countAfterClose = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        _ = await waitForDurationChecking(0.5) { true }
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), countAfterClose)
        let activeTasks = await mainStreamTasks(networking: networking, host: url.host!)
        XCTAssertTrue(activeTasks.isEmpty)

        // A later resume after an explicit close must not resurrect a closed stream.
        source.resume()
        _ = await waitForDurationChecking(0.3) { true }
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), countAfterClose)
    }

    // MARK: - Recovery of streams that die or close while paused (long-pause idle timeout)

    func testCleanCompletionWhilePausedReconnectsAtPositionOnResumeWithoutEOF() async {
        let (source, networking, url) = makeSource(dataGapTimeout: 5)
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)
        let gotInitialData = await waitUntil { spy.byteCount > 0 }
        XCTAssertTrue(gotInitialData)

        source.suspend()
        let suspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspended, .suspended)

        // Server/proxy closes an idle connection during a long pause (clean FIN).
        StreamStubRegistry.shared.finishActiveMainStreams(host: url.host!)
        let countAtPause = StreamStubRegistry.shared.mainRequestCount(host: url.host!)
        _ = await waitForDurationChecking(0.3) { true }
        XCTAssertEqual(spy.eofCount, 0, "completion while paused must not be reported as track EOF")
        XCTAssertEqual(spy.errorCount, 0)
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), countAtPause, "must not reconnect while paused")

        source.resume()
        let reopened = await waitUntil { [networking, host = url.host!] in
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: host)
            return snapshot.count == 1 && snapshot.first?.state == .running && snapshot.first?.task.taskIdentifier != running?.taskIdentifier
        }
        XCTAssertTrue(reopened, "resume after connection closed while paused must reopen one running stream")
        XCTAssertEqual(spy.eofCount, 0)
        XCTAssertEqual(spy.errorCount, 0)
        let reachedReopenCount = await waitUntil {
            StreamStubRegistry.shared.mainRequestCount(host: url.host!) == countAtPause + 1
        }
        XCTAssertTrue(reachedReopenCount)
        let stayedAtReopenCount = await waitForDurationChecking(0.3) {
            StreamStubRegistry.shared.mainRequestCount(host: url.host!) == countAtPause + 1
        }
        XCTAssertTrue(stayedAtReopenCount, "expected exactly one reopened main request on resume")
    }

    func testTimeoutFailureWhilePausedReopensOnceOnResume() async {
        let (source, networking, url) = makeSource(dataGapTimeout: 5)
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)
        let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
        XCTAssertNotNil(running)
        let initialData = await waitUntil { spy.byteCount > 0 }
        XCTAssertTrue(initialData)

        source.suspend()
        let suspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspended, .suspended)

        StreamStubRegistry.shared.failActiveMainStreams(host: url.host!, error: URLError(.timedOut))
        let stayedOneWhilePaused = await waitForDurationChecking(0.3) {
            StreamStubRegistry.shared.mainRequestCount(host: url.host!) == 1
        }
        XCTAssertTrue(stayedOneWhilePaused)

        source.resume()
        let singleRunning = await waitUntil { [networking, host = url.host!] in
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: host)
            return snapshot.count == 1 && snapshot.first?.state == .running
        }
        XCTAssertTrue(singleRunning)
        let reachedSecondRequest = await waitUntil {
            StreamStubRegistry.shared.mainRequestCount(host: url.host!) == 2
        }
        XCTAssertTrue(reachedSecondRequest)
        let stayedAtTwoRequests = await waitForDurationChecking(0.3) {
            StreamStubRegistry.shared.mainRequestCount(host: url.host!) == 2
        }
        XCTAssertTrue(stayedAtTwoRequests, "timeout while paused must trigger exactly one reopen on resume")
    }

    func testStartupPauseBeforeOpenKeepsMainStreamSuspendedUntilResume() async {
        let (source, networking, url) = makeSource(dataGapTimeout: 0.25)
        source.suspend()
        source.seek(at: 0)

        let task = await waitForMainTaskObject(networking: networking, host: url.host!)
        let taskID = task?.taskIdentifier
        XCTAssertNotNil(taskID)
        let suspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspended, .suspended)
        XCTAssertTrue(source.streamOperationQueue.isSuspended)

        let stayedSuspended = await waitForDurationChecking(0.6) { [networking, host = url.host!] in
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: host)
            return snapshot.count == 1 && snapshot.first?.state == .suspended
        }
        XCTAssertTrue(stayedSuspended)
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), 0, "main request must not start loading while paused at startup")

        source.resume()
        let running = await waitForMainTaskState(networking: networking, host: url.host!, expected: .running)
        XCTAssertEqual(running, .running)
        let resumedTask = await mainStreamTask(networking: networking, host: url.host!)
        XCTAssertEqual(resumedTask?.taskIdentifier, taskID)
        let mainStartedOnce = await waitUntil { StreamStubRegistry.shared.mainRequestCount(host: url.host!) == 1 }
        XCTAssertTrue(mainStartedOnce, "main stream should start loading once after resume")
    }

    func testNonRangeStreamReconnectAfterPauseResumesBySkippingAlreadyReadBytes() async throws {
        let payload = Data((0 ..< 60_000).map { UInt8(($0 * 13 + 7) % 240) + 1 })
        let (source, networking, url) = makeSource(
            dataGapTimeout: 5,
            configureStub: { host in
                StreamStubRegistry.shared.configure(
                    host: host,
                    body: payload,
                    statusCode: 200,
                    acceptRanges: false,
                    chunkLengthForMainRequest: { index in index == 1 ? 20_000 : payload.count }
                )
            }
        )
        let spy = SourceEventSpy()
        source.delegate = spy
        source.seek(at: 0)

        let firstChunkRead = await waitUntil { spy.byteCount == 20_000 }
        XCTAssertTrue(firstChunkRead)
        // Give the decode queue a moment to record resume-verifier tail bytes: decode runs on underlyingQueue.
        await withCheckedContinuation { continuation in
            source.underlyingQueue.async { continuation.resume() }
        }

        source.suspend()
        let suspended = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
        XCTAssertEqual(suspended, .suspended)

        StreamStubRegistry.shared.finishActiveMainStreams(host: url.host!)
        _ = await waitForDurationChecking(0.2) { true }
        XCTAssertEqual(spy.eofCount, 0)
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), 1)

        source.resume()
        let resumedAll = await waitUntil { spy.data == payload }
        XCTAssertTrue(resumedAll, "non-range resume after pause must drop already-read bytes and deliver the remainder")
        XCTAssertEqual(spy.errorCount, 0)
        XCTAssertEqual(spy.eofCount, 0)
        // Second main request must start from byte 0 (no Range header), because the server ignores ranges.
        XCTAssertEqual(StreamStubRegistry.shared.mainRequestCount(host: url.host!), 2)
        XCTAssertEqual(StreamStubRegistry.shared.rangeHeaders(host: url.host!).last ?? nil, nil)
    }

    // MARK: - Concurrency stress (also run under TSan)

    func testConcurrentSuspendResumeSeekAndCloseLeaveConsistentState() async {
        for round in 0 ..< 3 {
            let (source, networking, url) = makeSource(dataGapTimeout: 0.3, retryInterval: .milliseconds(50))
            source.seek(at: 0)
            let running = await waitForMainTask(networking: networking, host: url.host!, state: .running)
            XCTAssertNotNil(running, "round \(round): stream should start")

            // Mirror production threading: seeks run serialized on `underlyingQueue` (sourceQueue),
            // while pause/resume and close arrive concurrently from player/caller threads.
            await withTaskGroup(of: Void.self) { group in
                for i in 0 ..< 8 {
                    group.addTask {
                        for step in 0 ..< 20 {
                            switch (i + step) % 4 {
                            case 0: source.suspend()
                            case 1: source.resume()
                            case 2: source.suspendForSeek()
                            default: source.suspendForSeek()
                            }
                        }
                    }
                }
                group.addTask {
                    for step in 0 ..< 20 {
                        source.underlyingQueue.async {
                            source.seek(at: 10_000 * (step + 1))
                        }
                    }
                }
            }
            // Drain the source queue's serialized seeks before applying the final deterministic state.
            await withCheckedContinuation { continuation in
                source.underlyingQueue.async { continuation.resume() }
            }

            // Final deterministic user pause must win over any in-flight work from the stress group.
            source.suspend()
            let pausedState = await waitForMainTaskState(networking: networking, host: url.host!, expected: .suspended)
            XCTAssertEqual(pausedState, .suspended)
            XCTAssertTrue(source.streamOperationQueue.isSuspended)

            source.close()
            let activeAfterClose = await mainStreamTasks(networking: networking, host: url.host!)
            XCTAssertTrue(activeAfterClose.isEmpty)
        }
    }

    // MARK: - Helpers

    private func makeSource(
        dataGapTimeout: TimeInterval = RemoteAudioSource.dataGapTimeoutInterval,
        retryInterval: DispatchTimeInterval = .milliseconds(100),
        netStatus: NetStatusProvider? = nil,
        configureStub: ((String) -> Void)? = nil
    ) -> (RemoteAudioSource, NetworkingClient, URL) {
        let host = "pause-suspend-\(UUID().uuidString).invalid"
        if let configureStub {
            configureStub(host)
        } else {
            StreamStubRegistry.shared.configure(host: host)
        }
        let config = URLSessionConfiguration.default
        config.protocolClasses = [HeldOpenStreamProtocol.self]
        config.timeoutIntervalForRequest = 10
        let networking = NetworkingClient(configuration: config)
        clients.append(networking)
        let url = URL(string: "https://\(host)/stream.mp3")!
        let status = netStatus ?? StubNetStatusProvider()
        let source = RemoteAudioSource(
            networking: networking,
            metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
            icycastHeadersProcessor: IcycastHeadersProcessor(),
            netStatusProvider: status,
            retrier: Retrier(interval: retryInterval, maxInterval: 1, underlyingQueue: nil),
            url: url,
            httpMethod: nil,
            httpBody: nil,
            underlyingQueue: DispatchQueue(label: "test.source.suspend.\(UUID().uuidString)"),
            httpHeaders: [:],
            dataGapTimeout: dataGapTimeout
        )
        sources.append(source)
        return (source, networking, url)
    }

    private func allTasks(_ networking: NetworkingClient) async -> [URLSessionTask] {
        // `getAllTasks` on Darwin omits tasks created suspended that have never been resumed once;
        // union with the client's registered tasks so pre-resume suspended tasks are visible too.
        let sessionTasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            networking.session.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }
        let registeredTasks: [URLSessionTask] = networking.tasksLock.withLock { networking.tasks.leftValues }
        var byID: [Int: URLSessionTask] = [:]
        for task in sessionTasks + registeredTasks {
            byID[task.taskIdentifier] = task
        }
        return Array(byID.values)
    }

    /// Captures each task's `state` once so filters and assertions never observe two different reads.
    private func mainStreamSnapshots(networking: NetworkingClient, host: String,
                                     range: String? = nil) async -> [(task: URLSessionTask, state: URLSessionTask.State)]
    {
        let tasks = await allTasks(networking)
        var result: [(task: URLSessionTask, state: URLSessionTask.State)] = []
        for task in tasks {
            guard task.originalRequest?.url?.host == host else { continue }
            guard task.originalRequest?.value(forHTTPHeaderField: "Range") != "bytes=0-1" else { continue }
            if let range, task.originalRequest?.value(forHTTPHeaderField: "Range") != range { continue }
            let state = task.state
            if state == .completed || state == .canceling { continue }
            result.append((task: task, state: state))
        }
        return result
    }

    private func mainStreamTasks(networking: NetworkingClient, host: String) async -> [URLSessionTask] {
        await mainStreamSnapshots(networking: networking, host: host).map(\.task)
    }

    private func mainStreamTask(networking: NetworkingClient, host: String, range: String? = nil) async -> URLSessionTask? {
        await mainStreamSnapshots(networking: networking, host: host, range: range).first?.task
    }

    private func mainStreamTaskObject(networking: NetworkingClient, host: String, range: String? = nil) async -> URLSessionTask? {
        await mainStreamTask(networking: networking, host: host, range: range)
    }

    private func waitForMainTaskObject(networking: NetworkingClient, host: String, range: String? = nil) async -> URLSessionTask? {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let found = await mainStreamTask(networking: networking, host: host, range: range) {
                return found
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await mainStreamTask(networking: networking, host: host, range: range)
    }

    private func waitForMainTask(networking: NetworkingClient, host: String, state: URLSessionTask.State,
                                 range: String? = nil) async -> URLSessionTask?
    {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let snapshot = await mainStreamSnapshots(networking: networking, host: host, range: range)
            if let match = snapshot.first(where: { $0.state == state }) {
                return match.task
            }
            if Date() >= deadline { return snapshot.first?.task }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForMainTaskState(networking: NetworkingClient, host: String, expected: URLSessionTask.State,
                                      range: String? = nil) async -> URLSessionTask.State?
    {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let snapshot = await mainStreamSnapshots(networking: networking, host: host, range: range)
            if let match = snapshot.first(where: { $0.state == expected }) {
                return match.state
            }
            if Date() >= deadline { return snapshot.first?.state }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func staysFlatAndSuspended(networking: NetworkingClient, host: String, expectedTaskID: Int?,
                                       requestCount: Int, duration: TimeInterval) async -> Bool
    {
        await waitForDurationChecking(duration) { [self] in
            let snapshot = await self.mainStreamSnapshots(networking: networking, host: host)
            let requestCountNow = StreamStubRegistry.shared.mainRequestCount(host: host)
            guard requestCountNow == requestCount, snapshot.count == 1, let only = snapshot.first else { return false }
            if let expectedTaskID, only.task.taskIdentifier != expectedTaskID { return false }
            return only.state == .suspended
        }
    }

    private func waitForDurationChecking(_ duration: TimeInterval, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            if !(await condition()) { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

private final class SeekTrackingSource: CoreAudioStreamSource {
    let position = 0
    let length = 10_000_000
    weak var delegate: AudioStreamSourceDelegate?
    let audioFileHint: AudioFileTypeID = kAudioFileMP3Type
    let underlyingQueue: DispatchQueue

    private let lock = UnfairLock()
    private var _suspendCount = 0
    private var _suspendForSeekCount = 0
    private var _seekCount = 0

    var suspendCount: Int { lock.withLock { _suspendCount } }
    var suspendForSeekCount: Int { lock.withLock { _suspendForSeekCount } }
    var seekCount: Int { lock.withLock { _seekCount } }

    init(underlyingQueue: DispatchQueue) {
        self.underlyingQueue = underlyingQueue
    }

    func close() {}
    func suspend() { lock.withLock { _suspendCount += 1 } }
    func suspendForSeek() { lock.withLock { _suspendForSeekCount += 1 } }
    func resume() {}
    func seek(at _: Int) { lock.withLock { _seekCount += 1 } }
}

/// Does not override `suspendForSeek`: exercises the protocol extension's default forwarding.
private final class PlainSource: CoreAudioStreamSource {
    let position = 0
    let length = 0
    weak var delegate: AudioStreamSourceDelegate?
    let audioFileHint: AudioFileTypeID = kAudioFileMP3Type
    let underlyingQueue = DispatchQueue(label: "plain.source")
    private(set) var suspendCount = 0

    func close() {}
    func suspend() { suspendCount += 1 }
    func resume() {}
    func seek(at _: Int) {}
}
