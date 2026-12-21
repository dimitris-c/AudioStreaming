//
//  StreamDataGapWatch.swift
//  AudioStreaming
//

import Foundation

/// Watches the data of the open stream request of a `RemoteAudioSource` for gaps: once the request
/// has delivered data, a gap of `timeout` counts as a dead connection and `onGap` is called.
///
/// Each request gets a generation when its watch starts. Its events and its gap checks carry that
/// generation, so those of an older request leave the watch of the current one alone. All state is
/// guarded by a lock: events arrive on the network queue, while the source opens and closes requests
/// on other queues.
final class StreamDataGapWatch {
    /// Time without data, once a request has delivered data, after which it counts as a dead connection
    let timeout: TimeInterval

    /// Called on `queue` when the current request had a gap of `timeout`. The watch is stopped by then.
    var onGap: (() -> Void)?

    private let queue: DispatchQueue
    private let lock = UnfairLock()
    /// The time data was last received; `nil` while no request is watched
    private var lastDataReceivedAt: DispatchTime?
    /// Counts the requests watched and stopped
    private var generation = 0
    /// The current request has delivered data: from then on `timeout` applies
    private var hasReceivedData = false
    /// Any request has delivered data: later requests are reconnects
    private var _hasReceivedAnyData = false
    /// Checks the current request for a gap in its data
    private var timer: DispatchSourceTimer?

    /// - Parameter queue: Where the gap checks and `onGap` run; the queue that delivers the request's events
    init(timeout: TimeInterval, queue: DispatchQueue) {
        self.timeout = timeout
        self.queue = queue
    }

    deinit {
        timer?.cancel()
    }

    /// The generation of the current request, or of the last stop
    var currentGeneration: Int {
        lock.withLock { generation }
    }

    /// Whether any request has delivered data: later requests are reconnects
    var hasReceivedAnyData: Bool {
        lock.withLock { _hasReceivedAnyData }
    }

    /// Whether the current request delivered data and then none for at least `interval`. A request
    /// still waiting for its first data (a server converting the file) is not stalled.
    func isStalled(for interval: TimeInterval) -> Bool {
        lock.withLock {
            guard hasReceivedData, let lastDataReceivedAt else { return false }
            return Self.seconds(since: lastDataReceivedAt) >= interval
        }
    }

    /// Starts watching a new request. Before its first data only URLSession's timeout applies.
    ///
    /// The timer fires once: arriving data only moves `lastDataReceivedAt`, and the timer, when it
    /// fires early, is scheduled again for the rest of the gap, so during playback it wakes up about
    /// once per `timeout`.
    /// - Returns: The request's generation, to pass with its events
    func start() -> Int {
        let newTimer = DispatchSource.makeTimerSource(queue: queue)
        let (current, previous) = lock.withLock { () -> (Int, DispatchSourceTimer?) in
            generation += 1
            let previous = timer
            timer = newTimer
            hasReceivedData = false
            lastDataReceivedAt = .now()
            return (generation, previous)
        }
        previous?.cancel()
        newTimer.schedule(deadline: .now() + timeout)
        newTimer.setEventHandler { [weak self, weak newTimer] in
            guard let self, let newTimer else { return }
            self.check(generation: current, timer: newTimer)
        }
        newTimer.resume()
        return current
    }

    /// Stops the watch; events of the request it watched no longer change it. With a `generation`,
    /// only if that request is still the current one, checked in the same locked step, so a request
    /// opened meanwhile keeps its watch.
    /// - Returns: Whether the watch was stopped
    @discardableResult
    func stop(ifCurrent requestGeneration: Int? = nil) -> Bool {
        let (stopped, stoppedTimer) = lock.withLock { () -> (Bool, DispatchSourceTimer?) in
            if let requestGeneration, requestGeneration != generation { return (false, nil) }
            generation += 1
            let stoppedTimer = timer
            timer = nil
            hasReceivedData = false
            lastDataReceivedAt = nil
            return (true, stoppedTimer)
        }
        stoppedTimer?.cancel()
        return stopped
    }

    /// Updates the watch for an event of the request of `generation`, if it is still the current one
    func record(_ event: NetworkDataStream.ResponseEvent, generation requestGeneration: Int) {
        var ended = false
        lock.withLock {
            guard requestGeneration == generation else { return }
            switch event {
            case .response:
                lastDataReceivedAt = .now()
            case .stream(.success):
                lastDataReceivedAt = .now()
                hasReceivedData = true
                _hasReceivedAnyData = true
            case .stream(.failure), .complete:
                ended = true
            }
        }
        if ended { stop(ifCurrent: requestGeneration) }
    }

    private func check(generation requestGeneration: Int, timer: DispatchSourceTimer) {
        let remaining = lock.withLock { () -> TimeInterval? in
            guard requestGeneration == generation, let lastDataReceivedAt else { return nil }
            // Before its first data only URLSession's timeout applies: look again later
            guard hasReceivedData else { return timeout }
            return timeout - Self.seconds(since: lastDataReceivedAt)
        }
        guard let remaining else { return }
        if remaining > 0 {
            // Data arrived since the timer was scheduled
            timer.schedule(deadline: .now() + remaining)
            return
        }
        // A request opened meanwhile keeps its watch and is not reported
        guard stop(ifCurrent: requestGeneration) else { return }
        onGap?()
    }

    private static func seconds(since time: DispatchTime) -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds - time.uptimeNanoseconds) / Double(NSEC_PER_SEC)
    }
}
