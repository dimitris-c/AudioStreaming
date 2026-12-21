import Network
import XCTest
@testable import AudioStreaming

/// Resuming a stream from a server without range support after the connection broke
final class RemoteAudioSourceResumeTests: XCTestCase {
    private var server: NoRangeHTTPServer!
    private var networking: NetworkingClient!

    override func tearDown() {
        server?.stop()
        server = nil
        networking = nil
        super.tearDown()
    }

    func testResumeDropsAlreadyReadBytesOfSameContent() throws {
        let payload = Self.randomData(count: 100_000)
        server = try NoRangeHTTPServer { _ in payload }
        server.cutFirstStreamAfter = 40000

        let received = try readStream()

        XCTAssertEqual(server.streamRequestCount, 2)
        XCTAssertEqual(received.count, payload.count)
        XCTAssertEqual(received, payload)
    }

    func testResumePlaysDifferentContentFromItsStart() throws {
        let first = Self.randomData(count: 100_000)
        let second = Self.randomData(count: 60000)
        server = try NoRangeHTTPServer { index in index == 0 ? first : second }
        server.cutFirstStreamAfter = 40000

        let received = try readStream()

        XCTAssertEqual(server.streamRequestCount, 2)
        XCTAssertEqual(received, first.prefix(40000) + second)
    }

    func testResumeNoticesContentThatDiffersOnlyAfterItsStart() throws {
        // Like a file with a large ID3 tag converted again: the same start and length, then different audio
        let first = Self.randomData(count: 100_000)
        let second = first.prefix(30000) + Self.randomData(count: 70000)
        server = try NoRangeHTTPServer { index in index == 0 ? first : second }
        server.cutFirstStreamAfter = 40000
        // The start of the reopened stream arrives, and is dropped, before the part that differs
        server.pauseStreamsAfter = 10000

        let received = try readStream()

        // The resume is given up and the new content requested again from its start
        XCTAssertEqual(server.streamRequestCount, 3)
        XCTAssertEqual(received, first.prefix(40000) + second)
    }

    func testResumeNoticesADifferentContentLength() throws {
        // A file that changed on the server: the same bytes up to the read position, a different length
        let first = Self.randomData(count: 100_000)
        let second = first.prefix(50000) + Self.randomData(count: 60000)
        server = try NoRangeHTTPServer { index in index == 0 ? first : second }
        server.cutFirstStreamAfter = 40000

        let received = try readStream()

        XCTAssertEqual(server.streamRequestCount, 2)
        XCTAssertEqual(received, first.prefix(40000) + second)
    }

    func testRetriedResumeKeepsTheLengthOfTheStreamThatWasRead() throws {
        // The file changed on the server, and the first reconnect fails after its probe parsed the new length
        let first = Self.randomData(count: 100_000)
        let second = first.prefix(50000) + Self.randomData(count: 60000)
        server = try NoRangeHTTPServer { index in index == 0 ? first : second }
        server.cutFirstStreamAfter = 40000
        server.dropStreamRequests = [2]

        let received = try readStream()

        XCTAssertEqual(server.streamRequestCount, 3)
        XCTAssertEqual(received, first.prefix(40000) + second)
    }

    func testLiveStreamWithARepeatedHeaderPlaysFromTheStartOfTheReconnect() throws {
        // Like Ogg Vorbis from Icecast: every connection starts with the same header, longer than the
        // checked head, then live data; no `Content-Length`
        let header = Self.randomData(count: 6000)
        let bodies = (0 ..< 3).map { _ in header + Self.randomData(count: 60000) }
        server = try NoRangeHTTPServer { index in bodies[min(index, bodies.count - 1)] }
        server.sendsContentLength = false
        // Without a length the end of a cut connection is the end of the stream: let it stall instead
        server.stallFirstStreamAfter = 40000
        // Live data arrives bit by bit: the header and a little after it come first
        server.pauseStreamsAfter = 10000

        let received = try readStream(dataGapTimeout: 0.5)

        // Not resumed: dropping up to the read position would wait for live data
        XCTAssertEqual(server.streamRequestCount, 2)
        XCTAssertEqual(received, bodies[0].prefix(40000) + bodies[1])
    }

    func testPathChangeReopensAStalledStream() throws {
        let payload = Self.randomData(count: 100_000)
        server = try NoRangeHTTPServer { _ in payload }
        server.stallFirstStreamAfter = 40000
        let netStatus = ConnectedNetStatusProvider()
        // Two changes in a row reopen the stream once
        DispatchQueue.global().asyncAfter(deadline: .now() + RemoteAudioSource.stallIntervalForPathChange + 1) {
            netStatus.connectionChange?(.wifi(connected: true))
            netStatus.connectionChange?(.wifi(connected: true))
        }

        let received = try readStream(netStatus: netStatus)

        XCTAssertEqual(server.streamRequestCount, 2)
        XCTAssertEqual(received, payload)
    }

    func testSlowFirstResponseIsNotAGap() throws {
        // A server converting the file answers late; the gap timeout must not apply before data arrived
        let payload = Self.randomData(count: 100_000)
        server = try NoRangeHTTPServer { _ in payload }
        server.responseDelay = 1.5

        var timeouts: (before: TimeInterval, after: TimeInterval) = (0, 0)
        let received = try readStream(dataGapTimeout: 0.5) { source, phase in
            if phase == .beforeOpen { timeouts.before = source.requestTimeout } else { timeouts.after = source.requestTimeout }
        }

        XCTAssertEqual(server.streamRequestCount, 1)
        XCTAssertEqual(received, payload)
        // Without range support a reconnect makes the server start over: it keeps the long timeout
        XCTAssertEqual(timeouts.before, RemoteAudioSource.requestTimeoutInterval)
        XCTAssertEqual(timeouts.after, RemoteAudioSource.requestTimeoutInterval)
    }

    func testGapAfterFirstDataReopensTheStream() throws {
        let payload = Self.randomData(count: 100_000)
        server = try NoRangeHTTPServer { _ in payload }
        server.stallFirstStreamAfter = 40000

        let received = try readStream(dataGapTimeout: 0.5)

        XCTAssertEqual(server.streamRequestCount, 2)
        XCTAssertEqual(received, payload)
    }

    // MARK: - Helpers

    private enum Phase { case beforeOpen, afterEnd }

    private func readStream(dataGapTimeout: TimeInterval = RemoteAudioSource.dataGapTimeoutInterval,
                            netStatus: ConnectedNetStatusProvider = ConnectedNetStatusProvider(),
                            inspect: (RemoteAudioSource, Phase) -> Void = { _, _ in }) throws -> Data {
        try server.start()
        networking = NetworkingClient()
        let queue = DispatchQueue(label: "remote.audio.source.test")
        let url = URL(string: "http://127.0.0.1:\(server.port)/song.mp3")!
        let source = RemoteAudioSource(networking: networking,
                                       metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
                                       icycastHeadersProcessor: IcycastHeadersProcessor(),
                                       netStatusProvider: netStatus,
                                       retrier: Retrier(interval: .milliseconds(100), maxInterval: 1, underlyingQueue: nil),
                                       url: url,
                                       httpMethod: nil,
                                       httpBody: nil,
                                       underlyingQueue: queue,
                                       httpHeaders: [:],
                                       dataGapTimeout: dataGapTimeout)
        let delegate = CollectingSourceDelegate()
        delegate.finished = expectation(description: "end of file")
        delegate.onData = { [server] receivedCount in
            if let server, let cut = server.cutFirstStreamAfter, receivedCount >= cut { server.cutHeldConnections() }
        }
        source.delegate = delegate
        inspect(source, .beforeOpen)
        queue.async { source.seek(at: 0) }
        wait(for: [delegate.finished!], timeout: 10)
        inspect(source, .afterEnd)
        source.close()
        return delegate.data
    }

    private static func randomData(count: Int) -> Data {
        Data((0 ..< count).map { _ in UInt8.random(in: 0 ... 255) })
    }
}

private final class ConnectedNetStatusProvider: NetStatusProvider {
    var isConnected: Bool { true }
    var connectionType: NetConnectionType { .wifi(connected: true) }
    private(set) var connectionChange: ((NetConnectionType) -> Void)?
    func start(connectionChange: @escaping (NetConnectionType) -> Void) { self.connectionChange = connectionChange }
    func stop() {}
}

private final class CollectingSourceDelegate: AudioStreamSourceDelegate {
    private let lock = UnfairLock()
    private var _data = Data()
    var finished: XCTestExpectation?
    /// Called with the number of bytes received so far
    var onData: ((Int) -> Void)?

    var data: Data { lock.withLock { _data } }

    func dataAvailable(source _: CoreAudioStreamSource, data: Data) {
        let count = lock.withLock { () -> Int in
            _data.append(data)
            return _data.count
        }
        onData?(count)
    }

    func errorOccurred(source _: CoreAudioStreamSource, error: Error) {
        XCTFail("unexpected error: \(error)")
    }

    func endOfFileOccurred(source _: CoreAudioStreamSource) {
        finished?.fulfill()
    }

    func metadataReceived(data _: [String: String]) {}
}

/// Answers every request with 200 OK and the full body, ignoring `Range` headers.
/// The first request without a `Range` header (the audio stream) can be cut off after a number of bytes.
private final class NoRangeHTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "no.range.http.server")
    private let bodyForStreamRequest: (Int) -> Data
    private(set) var port: UInt16 = 0
    private(set) var streamRequestCount = 0
    /// The first audio stream sends this many bytes; the test then cuts it with `cutHeldConnections()`
    /// once they arrived (cutting it right after sending can drop bytes the client hasn't read)
    var cutFirstStreamAfter: Int?
    /// The first audio stream sends this many bytes, then nothing more, without closing
    var stallFirstStreamAfter: Int?
    /// Every audio stream sends this many bytes, then the rest a moment later
    var pauseStreamsAfter: Int?
    /// Seconds every response waits before it is sent
    var responseDelay: TimeInterval = 0
    /// Whether responses carry a `Content-Length` header; a live stream has none
    var sendsContentLength = true
    /// Audio streams, counted from 1, whose connection is closed right after the response header
    var dropStreamRequests: Set<Int> = []
    /// Connections kept open on purpose
    private var heldConnections = [NWConnection]()

    init(bodyForStreamRequest: @escaping (Int) -> Data) throws {
        self.bodyForStreamRequest = bodyForStreamRequest
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: .any)
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }

    func cutHeldConnections() {
        queue.async {
            self.heldConnections.forEach { $0.cancel() }
            self.heldConnections = []
        }
    }

    func stop() {
        listener.cancel()
        queue.sync {
            heldConnections.forEach { $0.cancel() }
            heldConnections = []
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] request, _, _, _ in
            guard let self, let request else { return }
            let isRangeRequest = String(decoding: request, as: UTF8.self).lowercased().contains("\r\nrange:")
            var body = self.bodyForStreamRequest(self.streamRequestCount)
            if !isRangeRequest {
                self.streamRequestCount += 1
            }
            let header = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: audio/mpeg\r\n"
                + (self.sendsContentLength ? "Content-Length: \(body.count)\r\n" : "")
                + "Cache-Control: no-cache\r\n"
                + "Connection: close\r\n\r\n"
            if !isRangeRequest, self.dropStreamRequests.contains(self.streamRequestCount) {
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let stalls = !isRangeRequest && self.streamRequestCount == 1 && (self.cutFirstStreamAfter ?? self.stallFirstStreamAfter) != nil
            if stalls, let stall = self.cutFirstStreamAfter ?? self.stallFirstStreamAfter {
                body = body.prefix(stall)
                self.heldConnections.append(connection)
            }
            let pause = isRangeRequest ? nil : self.pauseStreamsAfter
            let firstPart = Data(body.prefix(pause ?? body.count))
            let rest = Data(body.dropFirst(firstPart.count))
            self.queue.asyncAfter(deadline: .now() + self.responseDelay) { [queue = self.queue] in
                connection.send(content: Data(header.utf8) + firstPart, completion: .contentProcessed { _ in
                    if !rest.isEmpty {
                        queue.asyncAfter(deadline: .now() + 0.3) {
                            connection.send(content: rest, completion: .contentProcessed { _ in if !stalls { connection.cancel() } })
                        }
                    } else if !stalls {
                        connection.cancel()
                    }
                })
            }
        }
    }
}
