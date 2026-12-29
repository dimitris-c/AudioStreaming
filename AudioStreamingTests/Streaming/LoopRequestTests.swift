import AVFoundation
import Network
import XCTest
@testable import AudioStreaming

/// Loops items of a server that rejects requests without the header they were played or queued with.
final class LoopRequestTests: XCTestCase {
    private var server: AuthorizedAudioServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "fixtures/join-a.mp3", withExtension: nil))
        server = try AuthorizedAudioServer(audio: Data(contentsOf: fixture))
        try server.start()
    }

    override func tearDown() {
        server.stop()
        server = nil
        super.tearDown()
    }

    func testSingleLoopKeepsTheHeaders() {
        let (player, recorder) = makePlayer(loopMode: .single(times: 2))
        defer { player.stop() }

        player.play(url: server.url("a.mp3"), headers: ["Authorization": "token-a"])

        // twice, as the copy of the item is looped too
        assertRequests([.get("/a.mp3", "token-a"), .get("/a.mp3", "token-a"), .get("/a.mp3", "token-a")], recorder)
    }

    func testAllLoopKeepsTheHeadersOfEachItem() {
        let (player, recorder) = makePlayer(loopMode: .all(times: 2))
        defer { player.stop() }

        player.play(url: server.url("a.mp3"), headers: ["Authorization": "token-a"])
        player.queue(url: server.url("b.mp3"), headers: ["Authorization": "token-b"])

        let iteration: [AuthorizedAudioServer.Request] = [.get("/a.mp3", "token-a"), .get("/b.mp3", "token-b")]
        assertRequests(iteration + iteration + iteration, recorder)
    }

    func testSingleLoopKeepsTheMethodAndBody() {
        assertLoopKeepsTheMethodAndBody(.single(times: 1))
    }

    func testAllLoopKeepsTheMethodAndBody() {
        assertLoopKeepsTheMethodAndBody(.all(times: 1))
    }

    // MARK: Helpers

    private func assertLoopKeepsTheMethodAndBody(_ loopMode: AudioPlayerLoopMode, line: UInt = #line) {
        let (player, recorder) = makePlayer(loopMode: loopMode)
        defer { player.stop() }

        player.play(url: server.url("a.mp3"), httpMethod: "POST", httpBody: Data("text=hello".utf8),
                    headers: ["Authorization": "token-a"])

        let request = AuthorizedAudioServer.Request(method: "POST", path: "/a.mp3", authorization: "token-a", body: "text=hello")
        assertRequests([request, request], recorder, line: line)
    }

    private func assertRequests(_ expected: [AuthorizedAudioServer.Request], _ recorder: PlayerEventRecorder,
                                line: UInt = #line)
    {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, server.requests.count < expected.count, recorder.errors.isEmpty {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(server.requests, expected, "events \(recorder.events)", line: line)
        XCTAssertTrue(recorder.errors.isEmpty, "\(recorder.errors)", line: line)
    }

    private func makePlayer(loopMode: AudioPlayerLoopMode) -> (AudioPlayer, PlayerEventRecorder) {
        let player = AudioPlayer()
        player.volume = 0
        player.loopMode = loopMode
        let recorder = PlayerEventRecorder()
        player.delegate = recorder
        return (player, recorder)
    }
}

/// Answers with the audio, or with 403 if the request has no `Authorization` header. Records the requests
/// that open the audio stream, not the `Range` probe the source sends before each.
private final class AuthorizedAudioServer {
    struct Request: Equatable {
        let method: String
        let path: String
        let authorization: String?
        let body: String

        static func get(_ path: String, _ authorization: String) -> Request {
            Request(method: "GET", path: path, authorization: authorization, body: "")
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "authorized.audio.server")
    private let audio: Data
    private var port: UInt16 = 0
    private var _requests: [Request] = []

    var requests: [Request] { queue.sync { _requests } }

    init(audio: Data) throws {
        self.audio = audio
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
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(from: connection, received: Data())
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = try XCTUnwrap(listener.port?.rawValue)
    }

    func stop() {
        listener.cancel()
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(path)")!
    }

    /// The body can arrive after the headers, so reads until the request is complete.
    private func receive(from connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let received = received + data
            guard let request = self.parse(received) else {
                return self.receive(from: connection, received: received)
            }
            if !String(decoding: received, as: UTF8.self).lowercased().contains("\r\nrange:") {
                self._requests.append(request)
            }
            let isAuthorized = request.authorization != nil
            let body = isAuthorized ? self.audio : Data()
            let header = "HTTP/1.1 \(isAuthorized ? "200 OK" : "403 Forbidden")\r\n"
                + "Content-Type: audio/mpeg\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Connection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    /// - Returns: `nil` while the request is incomplete
    private func parse(_ data: Data) -> Request? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines[0].components(separatedBy: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[headerEnd.upperBound...]
        guard body.count >= Int(headers["content-length"] ?? "0") ?? 0 else { return nil }
        return Request(method: requestLine[0],
                       path: requestLine[1],
                       authorization: headers["authorization"],
                       body: String(decoding: body, as: UTF8.self))
    }
}
