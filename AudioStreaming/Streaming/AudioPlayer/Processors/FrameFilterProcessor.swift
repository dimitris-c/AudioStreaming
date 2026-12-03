//
//  Created by Dimitrios C on 19/05/2021.
//  Copyright © 2021 Decimal. All rights reserved.
//

import AVFoundation

///
/// - parameter buffer: A buffer of audio captured from the output of an AVAudioNode.
/// - parameter when: The time the buffer was captured.
///
public typealias FilterCallback = (_ buffer: AVAudioPCMBuffer,
                                   _ when: AVAudioTime) -> Void

/// A value type whose instances are used for frame filter
/// - Note:
/// The filter block will be called from a thread other than the main thread
public struct FilterEntry: Equatable {
    /// A string value indicating the name of the filter
    public let name: String

    /// A block in which you apply any filtering
    public let filter: FilterCallback

    public init(name: String, filter: @escaping FilterCallback) {
        self.name = name
        self.filter = filter
    }

    public static func == (lhs: FilterEntry, rhs: FilterEntry) -> Bool {
        lhs.name == rhs.name
    }
}

public protocol FrameFiltering {
    /// A Boolean value indicating whether there are filter entries
    var hasEntries: Bool { get }

    /// Adds a filter entry at the end of the queue
    /// - Parameter entry: An instance of `FilterEntry`
    func add(entry: FilterEntry)

    /// Adds a filter entry after the specified name of another entry
    /// - Parameters:
    ///   - entry: An instance of `FilterEntry`
    ///   - named: The name of a previously added filter
    func add(entry: FilterEntry, afterEntry named: String)

    /// Adds a filter entry with the given parameters
    /// - Parameters:
    ///   - named: The name of the entry to be added
    ///   - filter: The block for the filter handling
    func add(entry named: String, filter: @escaping FilterCallback)

    /// Adds a filter entry with the given parameters
    /// - Parameters:
    ///   - name: The name for the new entry
    ///   - filterName: The name of a previously added filters
    ///   - filter: The block for the filter handling
    func add(entry named: String, after filterName: String, filter: @escaping FilterCallback)

    /// Removes a filter entry
    /// - Parameter entry: An instance of `FilterEntry` to be removed
    func remove(entry: FilterEntry)

    /// Attempts to remove a filter entry by its name
    /// - Parameter named: A `String` representing the name of the filter entry
    func remove(entry named: String)

    /// Removes all filter entries
    func removeAll()
}

final class FrameFilterProcessor: NSObject, FrameFiltering {
    public var hasEntries: Bool {
        lock.withLock { !_entries.isEmpty }
    }

    /// Guards `entries`. Never held while installing or removing the tap: `removeTap` waits for a
    /// running tap block, which reads `entries` (this deadlocked).
    private let lock = UnfairLock()
    /// Serializes installing and removing the tap. The tap block never takes it.
    private let tapLock = NSLock()
    private let mixerNodeProvider: () -> AVAudioMixerNode
    private lazy var mixerNode: AVAudioMixerNode = mixerNodeProvider()

    private var _entries: [FilterEntry] = []
    var entries: [FilterEntry] {
        lock.withLock { _entries }
    }

    private var hasInstalledTap: Bool = false

    /// Set with the renderer output: delays each tapped buffer (a copy) until it's heard.
    var scheduleDelivery: ((_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime,
                            _ deliver: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) -> Void)?

    init(mixerNodeProvider: @escaping (() -> AVAudioMixerNode)) {
        self.mixerNodeProvider = mixerNodeProvider
    }

    public func add(entry: FilterEntry) {
        lock.withLock { _entries.append(entry) }
        updateTap()
    }

    public func add(entry: FilterEntry, afterEntry named: String) {
        let added = lock.withLock { () -> Bool in
            guard let entryIndex = _entries.firstIndex(where: { $0.name == named }) else {
                return false
            }
            if entryIndex.advanced(by: 1) > _entries.count {
                _entries.append(entry)
            } else {
                _entries.insert(entry, at: entryIndex + 1)
            }
            return true
        }
        if added {
            updateTap()
        }
    }

    public func add(entry named: String, filter: @escaping FilterCallback) {
        add(entry: FilterEntry(name: named, filter: filter))
    }

    func add(entry named: String, after filterName: String, filter: @escaping FilterCallback) {
        let entry = FilterEntry(name: named, filter: filter)
        add(entry: entry, afterEntry: filterName)
    }

    public func remove(entry: FilterEntry) {
        lock.withLock { _entries.removeAll { $0 == entry } }
        updateTap()
    }

    public func remove(entry named: String) {
        lock.withLock { _entries.removeAll { $0.name == named } }
        updateTap()
    }

    public func removeAll() {
        lock.withLock { _entries.removeAll() }
        updateTap()
    }

    private func process(buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        // outside the lock: a filter may add or remove filters
        let entries = self.entries
        for entry in entries {
            entry.filter(buffer, when)
        }
    }

    /// Installs the tap when there are entries, removes it when there are none
    private func updateTap() {
        tapLock.withLock {
            let needsTap = hasEntries
            if needsTap, !hasInstalledTap {
                hasInstalledTap = true
                installTap()
            } else if !needsTap, hasInstalledTap {
                hasInstalledTap = false
                mixerNode.removeTap(onBus: 0)
            }
        }
    }

    private func installTap() {
        let format = mixerNode.outputFormat(forBus: 0)
        mixerNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, when in
            guard let self = self else { return }
            guard self.hasEntries else { return }
            if let scheduleDelivery = self.scheduleDelivery {
                guard let copy = buffer.copied() else { return }
                scheduleDelivery(copy, when) { [weak self] buffer, when in
                    self?.process(buffer: buffer, when: when)
                }
                return
            }
            self.process(
                buffer: buffer,
                when: when
            )
        }
    }
}

private extension AVAudioPCMBuffer {
    /// A copy of the buffer's audio
    func copied() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            guard let fromData = from.mData, let toData = to.mData else { continue }
            memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }
}
