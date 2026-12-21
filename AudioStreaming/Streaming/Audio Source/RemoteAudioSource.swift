//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network

enum RemoteAudioSourceError: Error {
    case mp4NotSeekable
}

public class RemoteAudioSource: AudioStreamSource {
    /// URLSession's timeout for the requests until the source has received audio data. Long,
    /// because a server that converts the file may need a while before it sends anything.
    static let requestTimeoutInterval: TimeInterval = 60
    /// Time without data, once the open request delivered data, after which it is given up and
    /// retried; also URLSession's timeout for reconnects, once the source has received audio data.
    /// Short enough to detect a dead connection (e.g. after a cell handover) while the buffer still plays.
    static let dataGapTimeoutInterval: TimeInterval = 15
    /// A stream that has not received data for this long is reopened when the network path changes.
    static let stallIntervalForPathChange: TimeInterval = 2

    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        return parsedHeader.fileLength
    }

    private let url: URL
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    private var streamRequest: NetworkDataStream?

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: HTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: Retrier

    private let receiveStateLock = UnfairLock()
    /// The time data was last received; `nil` while no stream request is open
    private var lastDataReceivedAt: DispatchTime?
    /// Counts the stream requests opened and closed: events and gap checks of an older request
    /// leave the watch of the current one alone
    private var requestGeneration = 0
    /// The current stream request has delivered data: from then on `dataGapTimeout` applies
    private var hasReceivedData = false
    /// The source has received audio data: later requests are reconnects and get `dataGapTimeout`
    private var hasReceivedAnyData = false
    /// Checks the current stream request for a gap in its data
    private var dataGapTimer: DispatchSourceTimer?
    /// See `dataGapTimeoutInterval`
    private let dataGapTimeout: TimeInterval

    /// Length of the stream start kept to check that a reopened stream delivers the same content
    static let streamHeadLength = 4096
    /// Length of the data before the read position kept for the same check: a file with a large tag
    /// at its start (cover art) can have the same head and different audio after it
    static let streamTailLength = 16 * 1024
    // The state of a resume without range support is only used on `underlyingQueue`.
    /// The first bytes of the stream, to verify a resume without range support
    private var streamHead = Data()
    /// The last bytes read before `position`, to verify a resume without range support
    private var streamTail = Data()
    /// Progress of dropping the already read bytes after reopening a stream without range support
    private var resumeSkip: ResumeSkip?

    private struct ResumeSkip {
        let bytesToSkip: Int
        /// The `Content-Length` of the stream that was read; the reopened stream must report the same
        let expectedLength: Int
        var received = 0
    }

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String],
         dataGapTimeout: TimeInterval = RemoteAudioSource.dataGapTimeoutInterval)
    {
        networkingClient = networking
        self.dataGapTimeout = dataGapTimeout
        metadataStreamProcessor = metadataStreamSource
        self.url = url
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        additionalRequestHeaders = httpHeaders
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        mp4Restructure = RemoteMp4Restructure(url: url, networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        let retrierTimeout = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        stopDataGapWatch()
        retrierTimeout.cancel()
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        if let streamTask = streamRequest {
            streamTask.cancel()
            networkingClient.remove(task: streamTask)
        }
        streamRequest = nil
    }

    public func seek(at offset: Int) {
        reopen(at: offset, skipping: 0)
    }

    /// - Parameter bytesToSkip: Bytes at the start of the stream the player has already read
    private func reopen(at offset: Int, skipping bytesToSkip: Int) {
        close()

        // A retry of a resume that is still pending keeps the length of the stream that was read:
        // the failed attempt may already have parsed the new response's length
        let expectedLength = resumeSkip?.expectedLength ?? length
        relativePosition = bytesToSkip
        seekOffset = offset
        resumeSkip = bytesToSkip > 0 ? ResumeSkip(bytesToSkip: bytesToSkip, expectedLength: expectedLength) : nil
        if bytesToSkip == 0 {
            streamTail = Data()
            if offset == 0 { streamHead = Data() }
        }

        if !supportsSeek, offset != 0 {
            return
        }

        mp4Restructure.clear()
        retrierTimeout.cancel()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            guard let self = self else { return }
            guard connection.isConnected else { return }
            if self.waitingForNetwork {
                self.waitingForNetwork = false
                self.scheduleReopenAtCurrentPosition()
            } else if self.isStreamStalled {
                // The path changed (new cell, interface or address) while no data arrived:
                // the open connection is most likely dead, so reopen it instead of waiting for the timeout
                self.scheduleReopenAtCurrentPosition()
            }
        }
    }

    private var isStreamStalled: Bool {
        receiveStateLock.withLock { () -> Bool in
            // A request still waiting for its first data (a server converting the file) is not stalled
            guard hasReceivedData, let lastDataReceivedAt else { return false }
            let elapsed = DispatchTime.now().uptimeNanoseconds - lastDataReceivedAt.uptimeNanoseconds
            return Double(elapsed) / Double(NSEC_PER_SEC) >= Self.stallIntervalForPathChange
        }
    }

    /// URLSession's timeout for a new request: short for a reconnect to a server with range
    /// support (it sends a file, so a dead path must not hold the reconnect for long), long
    /// otherwise: without range support a reconnect makes a converting server start over.
    var requestTimeout: TimeInterval {
        receiveStateLock.withLock { hasReceivedAnyData } && supportsSeek ? dataGapTimeout : Self.requestTimeoutInterval
    }

    /// Starts watching a new stream request: once it has delivered data, a gap of `dataGapTimeout`
    /// counts as a failed request. Before its first data only URLSession's timeout applies. The
    /// timer runs on the network queue, where the request's own failures are handled too. It is a
    /// one-shot timer: arriving data only moves `lastDataReceivedAt`, and the timer, when it fires
    /// early, is scheduled again for the rest of the gap, so during playback it wakes up about once
    /// per `dataGapTimeout`.
    /// - Returns: The request's generation, which its events carry
    private func startDataGapWatch() -> Int {
        let timer = DispatchSource.makeTimerSource(queue: networkingClient.networkQueue)
        let (generation, previous) = receiveStateLock.withLock { () -> (Int, DispatchSourceTimer?) in
            requestGeneration += 1
            let previous = dataGapTimer
            dataGapTimer = timer
            hasReceivedData = false
            lastDataReceivedAt = .now()
            return (requestGeneration, previous)
        }
        previous?.cancel()
        timer.schedule(deadline: .now() + dataGapTimeout)
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, let timer else { return }
            self.checkDataGap(generation: generation, timer: timer)
        }
        timer.resume()
        return generation
    }

    /// Stops the watch; events of the request it watched no longer change it. With a
    /// `generation`, only if that request is still the current one, checked in the same locked
    /// step, so a request opened meanwhile keeps its watch.
    /// - Returns: Whether the watch was stopped
    @discardableResult
    private func stopDataGapWatch(ifCurrent generation: Int? = nil) -> Bool {
        let stopped = receiveStateLock.withLock { () -> (Bool, DispatchSourceTimer?) in
            if let generation, generation != requestGeneration { return (false, nil) }
            requestGeneration += 1
            let timer = dataGapTimer
            dataGapTimer = nil
            hasReceivedData = false
            lastDataReceivedAt = nil
            return (true, timer)
        }
        stopped.1?.cancel()
        return stopped.0
    }

    private func checkDataGap(generation: Int, timer: DispatchSourceTimer) {
        let remaining = receiveStateLock.withLock { () -> TimeInterval? in
            guard generation == requestGeneration, let lastDataReceivedAt else { return nil }
            // Before its first data only URLSession's timeout applies: look again later
            guard hasReceivedData else { return dataGapTimeout }
            let elapsed = DispatchTime.now().uptimeNanoseconds - lastDataReceivedAt.uptimeNanoseconds
            return dataGapTimeout - Double(elapsed) / Double(NSEC_PER_SEC)
        }
        guard let remaining else { return }
        if remaining > 0 {
            // Data arrived since the timer was scheduled
            timer.schedule(deadline: .now() + remaining)
            return
        }
        // A request opened meanwhile keeps its watch and is not retried
        guard stopDataGapWatch(ifCurrent: generation) else { return }
        // As a URLSession timeout would: retry (or wait for the network). The reopen closes the
        // stalled request; cancelling it here would race `close()` on another queue.
        handleFailedStreamEvent(error: URLError(.timedOut))
    }

    /// Updates the watch for an event of the request of `generation`, if it is still the current one
    private func watchEvent(_ event: NetworkDataStream.ResponseEvent, generation: Int) {
        var ended = false
        receiveStateLock.withLock {
            guard generation == requestGeneration else { return }
            switch event {
            case .response:
                lastDataReceivedAt = .now()
            case .stream(.success):
                lastDataReceivedAt = .now()
                hasReceivedData = true
                hasReceivedAnyData = true
            case .stream(.failure), .complete:
                ended = true
            }
        }
        if ended { stopDataGapWatch(ifCurrent: generation) }
    }

    private func performOpen(seek seekOffset: Int) {
        if seekOffset == 0 {
            initialRequest { [weak self] in
                guard let self else { return }
                if self.parsedHeaderOutput?.isMp4 == true {
                    self.handleMp4Files()
                } else {
                    self.doPerfomOpen(seek: 0)
                }
            }
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                doPerfomOpen(seek: adjustedOffset)
            } else {
                doPerfomOpen(seek: seekOffset)
            }
        }
    }

    private func doPerfomOpen(seek seekOffset: Int) {
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
        let generation = startDataGapWatch()
        let request = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self else { return }
                self.watchEvent(event, generation: generation)
                self.handleResponse(event: event)
            }
        streamRequest = request
        request.resume()

        metadataStreamProcessor.delegate = self
    }

    private func initialRequest(completion: @escaping () -> Void) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
        task.responseStream { [weak self] event in
            switch event {
            case let .response(urlResponse):
                self?.parseResponseHeader(response: urlResponse)
                task.cancel()
                completion()
            case let .stream(.failure(error)):
                // Every reconnect starts with this request, so its failure must reach the retry path.
                self?.handleFailedStreamEvent(error: error)
            default:
                break
            }
        }.resume()
    }

    private func handleMp4Files() {
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(value):
                if let value {
                    self.addStreamOperation {
                        let audioCount = self.processAudio(data: value.initialData)
                        self.relativePosition += audioCount
                    }
                    self.doPerfomOpen(seek: value.mdatOffset)
                } else {
                    self.doPerfomOpen(seek: 0)
                }
            case let .failure(failure):
                self.delegate?.errorOccurred(source: self, error: failure)
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent) {
        switch event {
        case let .response(urlResponse):
            parseResponseHeader(response: urlResponse)
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error)
        case let .complete(event):
            if let error = event.error {
                delegate?.errorOccurred(source: self, error: error)
            } else {
                addCompletionOperation { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response) {
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: NetworkError.missingData)
            return
        }
        addStreamOperation { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = IcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            guard let unreadData = self.dropAlreadyReadBytes(of: audioData) else { return }
            self.recordStream(unreadData)
            let audioCount = self.processAudio(data: unreadData)
            self.relativePosition += audioCount
        }
    }

    /// While resuming a stream without range support, drops the bytes the player has already read,
    /// as long as the reopened stream starts with the same content.
    /// - Returns: The data to process, or `nil` if the whole chunk was dropped
    private func dropAlreadyReadBytes(of data: Data) -> Data? {
        guard var skip = resumeSkip else { return data }
        let unread = data.prefix(skip.bytesToSkip - skip.received)
        // A different length means different content, e.g. a file that changed on the server
        guard length == skip.expectedLength,
              Self.matches(unread, at: skip.received, known: streamHead, at: 0),
              Self.matches(unread, at: skip.received, known: streamTail, at: skip.bytesToSkip - streamTail.count)
        else {
            // Different content (e.g. a live stream): play the new stream from its start
            guard skip.received == 0 else {
                // Its start was dropped already: request it again
                seek(at: 0)
                return nil
            }
            resumeSkip = nil
            relativePosition = 0
            streamHead = Data()
            streamTail = Data()
            return data
        }
        let dropCount = min(skip.bytesToSkip - skip.received, data.count)
        skip.received += dropCount
        resumeSkip = skip.received < skip.bytesToSkip ? skip : nil
        return dropCount < data.count ? Data(data.dropFirst(dropCount)) : nil
    }

    /// Whether two pieces of a stream, each given with its offset, agree where they overlap
    private static func matches(_ data: Data, at dataOffset: Int, known: Data, at knownOffset: Int) -> Bool {
        let start = max(dataOffset, knownOffset)
        let end = min(dataOffset + data.count, knownOffset + known.count)
        guard start < end else { return true }
        return data.dropFirst(start - dataOffset).prefix(end - start)
            .elementsEqual(known.dropFirst(start - knownOffset).prefix(end - start))
    }

    /// Keeps the first and the last bytes read, to verify a resume without range support
    private func recordStream(_ data: Data) {
        guard !supportsSeek, resumeSkip == nil, seekOffset == 0 else { return }
        if streamHead.count == relativePosition, streamHead.count < Self.streamHeadLength {
            streamHead.append(data.prefix(Self.streamHeadLength - streamHead.count))
        }
        streamTail = Data((streamTail + data.suffix(Self.streamTailLength)).suffix(Self.streamTailLength))
    }

    private func handleFailedStreamEvent(error _: Error) {
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        retryOnError()
    }

    /// Processing audio data, extracting metadata if needed.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of audio data bytes.
    private func processAudio(data: Data) -> Int {
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    private func parseResponseHeader(response: HTTPURLResponse?) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.serverError
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = requestTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = requestTimeout
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError() {
        retrierTimeout.retry { [weak self] in
            self?.scheduleReopenAtCurrentPosition()
        }
    }

    /// Reopens the stream on `underlyingQueue`, where the player reads and seeks it too, so the read
    /// position doesn't change meanwhile. Does nothing if the source was closed or reopened by then.
    private func scheduleReopenAtCurrentPosition() {
        let generation = receiveStateLock.withLock { requestGeneration }
        underlyingQueue.async { [weak self] in
            guard let self, self.receiveStateLock.withLock(body: { self.requestGeneration }) == generation else { return }
            self.reopenAtCurrentPosition()
        }
    }

    /// Reopens the stream after a network failure or stall, continuing where the player stopped reading
    private func reopenAtCurrentPosition() {
        if supportsSeek {
            seek(at: position)
        } else if canResumeBySkipping {
            // Without range support the stream starts over: drop the bytes already read.
            // The trade-off: everything played so far is downloaded again, which far into a long file
            // on a weak connection can take longer than the buffer lasts. The alternative is to feed
            // the start of the file to the parser in the middle of playback.
            reopen(at: 0, skipping: position)
        } else {
            seek(at: 0)
        }
    }

    private var canResumeBySkipping: Bool {
        position > 0
            // Only a file, not a live stream (no `Content-Length`): a live stream that repeats the same
            // header on every connection (Ogg Vorbis, FLAC) would pass the head check, and dropping
            // up to the read position would wait in real time for as long as it had been played
            && length > 0
            && !metadataStreamProcessor.canProcessMetadata
            && !shouldTryParsingIcycastHeaders
            && !mp4Restructure.dataOptimized
            && streamHead.count >= min(position, Self.streamHeadLength)
            && streamTail.count >= min(position, Self.streamTailLength)
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    private func addStreamOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
