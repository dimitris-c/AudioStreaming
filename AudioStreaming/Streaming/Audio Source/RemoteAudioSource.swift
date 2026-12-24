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

    /// Detects a dead connection from a gap in the data of the open stream request
    private let dataGapWatch: StreamDataGapWatch
    /// Resumes a stream without range support at the read position; only used on `underlyingQueue`
    private var resumeVerifier = StreamResumeVerifier()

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
        dataGapWatch = StreamDataGapWatch(timeout: dataGapTimeout, queue: networking.networkQueue)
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
        mp4Restructure = RemoteMp4Restructure(url: url, networking: networkingClient, httpHeaders: httpHeaders)
        dataGapWatch.onGap = { [weak self] in
            // As a URLSession timeout would: retry (or wait for the network). The reopen closes the
            // stalled request; cancelling it here would race `close()` on another queue.
            self?.handleFailedStreamEvent(error: URLError(.timedOut))
        }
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
        dataGapWatch.stop()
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

        resumeVerifier.reopen(at: offset, skipping: bytesToSkip, length: length)
        relativePosition = bytesToSkip
        seekOffset = offset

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
            } else if self.dataGapWatch.isStalled(for: Self.stallIntervalForPathChange) {
                // The path changed (new cell, interface or address) while no data arrived:
                // the open connection is most likely dead, so reopen it instead of waiting for the timeout
                self.scheduleReopenAtCurrentPosition()
            }
        }
    }

    /// URLSession's timeout for a new request: short for a reconnect to a server with range
    /// support (it sends a file, so a dead path must not hold the reconnect for long), long
    /// otherwise: without range support a reconnect makes a converting server start over.
    var requestTimeout: TimeInterval {
        dataGapWatch.hasReceivedAnyData && supportsSeek ? dataGapWatch.timeout : Self.requestTimeoutInterval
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
        let generation = dataGapWatch.start()
        let request = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self else { return }
                self.dataGapWatch.record(event, generation: generation)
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
            let unreadData: Data
            switch self.resumeVerifier.process(audioData, length: self.length) {
            case let .read(data):
                unreadData = data
            case .dropped:
                return
            case let .differs(data):
                // Different content (e.g. a live stream): play the new stream from its start
                self.relativePosition = 0
                unreadData = data
            case .differsAfterDropping:
                // Its start was dropped already: request it again
                self.seek(at: 0)
                return
            }
            if !self.supportsSeek, self.seekOffset == 0 {
                // Kept to verify a later resume without range support
                self.resumeVerifier.record(unreadData, at: self.relativePosition)
            }
            let audioCount = self.processAudio(data: unreadData)
            self.relativePosition += audioCount
        }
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
        let generation = dataGapWatch.currentGeneration
        underlyingQueue.async { [weak self] in
            guard let self, self.dataGapWatch.currentGeneration == generation else { return }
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
            && resumeVerifier.canVerify(resumeAt: position)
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
