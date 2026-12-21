//
//  StreamResumeVerifier.swift
//  AudioStreaming
//

import Foundation

/// Resumes a stream from a server without range support at the read position.
///
/// Such a stream can only be reopened from its start, so the bytes the player has already read are
/// dropped. To make sure the reopened stream delivers the same content, the verifier keeps the first
/// and the last bytes read, and the reopened stream must match them and report the same length.
/// If it doesn't (a live stream, a file that changed), the new stream plays from its start.
///
/// Not thread-safe: used on the queue the source processes its data on.
struct StreamResumeVerifier {
    /// Length of the stream start kept to check that a reopened stream delivers the same content
    static let headLength = 4096
    /// Length of the data before the read position kept for the same check: a file with a large tag
    /// at its start (cover art) can have the same head and different audio after it
    static let tailLength = 16 * 1024

    /// What to do with a chunk of the stream
    enum Outcome: Equatable {
        /// Process this data: nothing is being skipped, or the rest of the chunk after the skipped part
        case read(Data)
        /// The whole chunk was read already
        case dropped
        /// The reopened stream has different content: play this chunk as the start of a new stream
        case differs(Data)
        /// The reopened stream has different content and its start was dropped already: request it
        /// again from its start
        case differsAfterDropping
    }

    /// The first bytes of the stream
    private var head = Data()
    /// The last bytes read before the read position
    private var tail = Data()
    /// Progress of dropping the already read bytes of a reopened stream
    private var pending: Pending?

    private struct Pending {
        let bytesToSkip: Int
        /// The `Content-Length` of the stream that was read; the reopened stream must report the same
        let expectedLength: Int
        var received = 0
    }

    /// Whether the bytes read so far are still being dropped
    var isResuming: Bool { pending != nil }

    /// Whether enough of the stream was kept to verify a resume at `position`
    func canVerify(resumeAt position: Int) -> Bool {
        head.count >= min(position, Self.headLength) && tail.count >= min(position, Self.tailLength)
    }

    /// Prepares for a stream that is reopened at `offset`.
    /// - Parameters:
    ///   - bytesToSkip: Bytes at the start of the stream the player has already read; 0 for a plain
    ///     open or seek, which forgets what was kept
    ///   - length: The `Content-Length` of the stream that was read
    mutating func reopen(at offset: Int, skipping bytesToSkip: Int, length: Int) {
        // A retry of a resume that is still pending keeps the length of the stream that was read:
        // the failed attempt may already have parsed the new response's length
        let expectedLength = pending?.expectedLength ?? length
        pending = bytesToSkip > 0 ? Pending(bytesToSkip: bytesToSkip, expectedLength: expectedLength) : nil
        if bytesToSkip == 0 {
            tail = Data()
            if offset == 0 { head = Data() }
        }
    }

    /// Checks a chunk of the stream while resuming, dropping the bytes already read as long as the
    /// reopened stream delivers the same content.
    /// - Parameter length: The `Content-Length` the reopened stream reported
    mutating func process(_ data: Data, length: Int) -> Outcome {
        guard var skip = pending else { return .read(data) }
        let unread = data.prefix(skip.bytesToSkip - skip.received)
        // A different length means different content, e.g. a file that changed on the server
        guard length == skip.expectedLength,
              Self.matches(unread, at: skip.received, known: head, at: 0),
              Self.matches(unread, at: skip.received, known: tail, at: skip.bytesToSkip - tail.count)
        else {
            guard skip.received == 0 else { return .differsAfterDropping }
            // Different content (e.g. a live stream): play the new stream from its start
            pending = nil
            head = Data()
            tail = Data()
            return .differs(data)
        }
        let dropCount = min(skip.bytesToSkip - skip.received, data.count)
        skip.received += dropCount
        pending = skip.received < skip.bytesToSkip ? skip : nil
        return dropCount < data.count ? .read(Data(data.dropFirst(dropCount))) : .dropped
    }

    /// Keeps the first and the last bytes read.
    /// - Parameter position: The position of `data` in the stream
    mutating func record(_ data: Data, at position: Int) {
        guard pending == nil else { return }
        if head.count == position, head.count < Self.headLength {
            head.append(data.prefix(Self.headLength - head.count))
        }
        tail = Data((tail + data.suffix(Self.tailLength)).suffix(Self.tailLength))
    }

    /// Whether two pieces of a stream, each given with its offset, agree where they overlap
    private static func matches(_ data: Data, at dataOffset: Int, known: Data, at knownOffset: Int) -> Bool {
        let start = max(dataOffset, knownOffset)
        let end = min(dataOffset + data.count, knownOffset + known.count)
        guard start < end else { return true }
        return data.dropFirst(start - dataOffset).prefix(end - start)
            .elementsEqual(known.dropFirst(start - knownOffset).prefix(end - start))
    }
}
