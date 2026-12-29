import Network
import XCTest
@testable import AudioStreaming

/// Playing an MP4 from a server that only answers requests with the caller's custom header
final class RemoteAudioSourceMp4HeadersTests: XCTestCase {
    private let headers = ["X-Access-Key": "test-key"]
    private var server: HeaderCheckingRangeServer!
    private var source: RemoteAudioSource!

    override func tearDown() {
        source?.close()
        source = nil
        server?.stop()
        server = nil
        super.tearDown()
    }

    func testOptimizedMp4SendsCustomHeadersWithEveryRequest() throws {
        let file = ftyp + moov(chunkOffset: 0) + mdat

        let received = try readStream(of: file)

        XCTAssertEqual(server.requests, [
            .init(range: "bytes=0-1", hasHeaders: true),
            .init(range: "bytes=0-", hasHeaders: true),
            .init(range: nil, hasHeaders: true)
        ])
        XCTAssertEqual(received, file)
    }

    func testNonOptimizedMp4SendsCustomHeadersWithEveryRequest() throws {
        let chunkOffset = UInt32(ftyp.count + 8)
        let moov = moov(chunkOffset: chunkOffset)

        let received = try readStream(of: ftyp + mdat + moov)

        XCTAssertEqual(server.requests, [
            .init(range: "bytes=0-1", hasHeaders: true),
            .init(range: "bytes=0-", hasHeaders: true),
            .init(range: "bytes=\(ftyp.count + mdat.count)-", hasHeaders: true),
            .init(range: "bytes=\(ftyp.count)-", hasHeaders: true)
        ])
        // The last request reads to the end of the file, so the original moov follows mdat
        XCTAssertEqual(received, ftyp + self.moov(chunkOffset: chunkOffset + UInt32(moov.count)) + mdat + moov)
    }

    // MARK: - Helpers

    private func readStream(of file: Data) throws -> Data {
        server = try HeaderCheckingRangeServer(body: file, requiredHeaders: headers)
        try server.start()
        let queue = DispatchQueue(label: "remote.audio.source.mp4.headers.tests")
        let source = RemoteAudioSource(networking: NetworkingClient(),
                                       metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
                                       icycastHeadersProcessor: IcycastHeadersProcessor(),
                                       netStatusProvider: ConnectedNetStatusProvider(),
                                       retrier: Retrier(interval: .milliseconds(100), maxInterval: 1, underlyingQueue: nil),
                                       url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/song.m4a")),
                                       httpMethod: nil,
                                       httpBody: nil,
                                       underlyingQueue: queue,
                                       httpHeaders: headers)
        self.source = source
        let delegate = CollectingSourceDelegate(finished: expectation(description: "end of file"))
        source.delegate = delegate
        queue.async { source.seek(at: 0) }
        wait(for: [delegate.finished], timeout: 5)
        return delegate.data
    }

    private func atom(_ type: String, payload: Data) -> Data {
        uint32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    private func uint32(_ value: UInt32) -> Data {
        Data(withUnsafeBytes(of: value.bigEndian, Array.init))
    }

    private var ftyp: Data { atom("ftyp", payload: Data("M4A \0\0\u{2}\0M4A isom".utf8)) }

    private var mdat: Data { atom("mdat", payload: Data(repeating: 0xAB, count: 4096)) }

    private func moov(chunkOffset: UInt32) -> Data {
        let stco = Data([0, 0, 0, 0]) + uint32(1) + uint32(chunkOffset)
        return atom("moov", payload: atom("trak", payload: atom("stco", payload: stco)))
    }
}

private final class ConnectedNetStatusProvider: NetStatusProvider {
    var isConnected: Bool { true }
    var connectionType: NetConnectionType { .wifi(connected: true) }
    func start(connectionChange _: @escaping (NetConnectionType) -> Void) {}
    func stop() {}
}

private final class CollectingSourceDelegate: AudioStreamSourceDelegate {
    let finished: XCTestExpectation
    private let lock = UnfairLock()
    private var _data = Data()

    var data: Data { lock.withLock { _data } }

    init(finished: XCTestExpectation) {
        self.finished = finished
    }

    func dataAvailable(source _: CoreAudioStreamSource, data: Data) {
        lock.withLock { _data.append(data) }
    }

    func errorOccurred(source _: CoreAudioStreamSource, error: Error) {
        XCTFail("unexpected error: \(error)")
    }

    func endOfFileOccurred(source _: CoreAudioStreamSource) {
        finished.fulfill()
    }

    func metadataReceived(data _: [String: String]) {}
}

/// Serves a file with `Range` support, like an authenticating proxy: a request without the
/// required headers is answered with 403 Forbidden.
private final class HeaderCheckingRangeServer {
    struct Request: Equatable {
        let range: String?
        let hasHeaders: Bool
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "header.checking.range.server")
    private let body: Data
    private let requiredHeaders: [String: String]
    private var _requests: [Request] = []
    private(set) var port: UInt16 = 0

    var requests: [Request] { queue.sync { _requests } }

    init(body: Data, requiredHeaders: [String: String]) throws {
        self.body = body
        self.requiredHeaders = requiredHeaders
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

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data else { return }
            let response = self.response(to: String(decoding: data, as: UTF8.self))
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func response(to request: String) -> Data {
        var fields: [String: String] = [:]
        for line in request.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let range = fields["range"]
        let hasHeaders = requiredHeaders.allSatisfy { fields[$0.key.lowercased()] == $0.value }
        _requests.append(Request(range: range, hasHeaders: hasHeaders))

        guard hasHeaders else {
            return Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        var status = "200 OK"
        var contentRange = ""
        var content = body
        if let range {
            let bounds = range.replacingOccurrences(of: "bytes=", with: "").components(separatedBy: "-")
            let first = Int(bounds[0]) ?? 0
            let last = Int(bounds[1]) ?? body.count - 1
            content = Data(body[first ... last])
            status = "206 Partial Content"
            contentRange = "Content-Range: bytes \(first)-\(last)/\(body.count)\r\n"
        }
        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: audio/mp4\r\n"
            + "Accept-Ranges: bytes\r\n"
            + contentRange
            + "Content-Length: \(content.count)\r\n"
            + "Connection: close\r\n\r\n"
        return Data(header.utf8) + content
    }
}
