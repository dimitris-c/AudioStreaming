//
//  AudioOutputRoute.swift
//  AudioStreaming
//

import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// How far ahead the renderer output may render, from the current route.
///
/// - Device outputs (speaker, headphones, Bluetooth, USB): the route latency plus a margin, so EQ
///   changes are heard quickly.
/// - AirPlay and CarPlay: no limit, they need to buffer far ahead.
/// - Unknown route (iOS app on a Mac, Mac Catalyst): no limit, so AirPlay keeps working.
final class AudioOutputRoute {
    /// Called when the route may have changed, on an arbitrary thread
    var onChange: (() -> Void)?

    /// Overrides the limit, for tests. `.some(nil)` means no limit.
    var leadLimitOverride: TimeInterval?? {
        didSet { onChange?() }
    }

    /// Added to the route's latency
    private let margin: TimeInterval = 0.25

    private var observer: NSObjectProtocol?
    #if os(macOS)
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    #endif

    init() {
        #if os(macOS)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onChange?() }
        listenerBlock = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, nil, block)
        #else
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.onChange?()
        }
        #endif
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        #if os(macOS)
        if let listenerBlock {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, nil, listenerBlock)
        }
        #endif
    }

    /// The most audio to render ahead, in seconds. `nil` means no limit. Reads the route, so cache it.
    func leadLimit() -> TimeInterval? {
        if let leadLimitOverride { return leadLimitOverride }
        #if os(macOS)
        return defaultOutputIsAirPlay() ? nil : 0.25 + margin
        #else
        let processInfo = ProcessInfo.processInfo
        if processInfo.isMacCatalystApp || processInfo.isiOSAppOnMac {
            return nil
        }
        let session = AVAudioSession.sharedInstance()
        let remotePorts: Set<AVAudioSession.Port> = [.airPlay, .carAudio]
        let outputs = session.currentRoute.outputs
        guard !outputs.isEmpty, !outputs.contains(where: { remotePorts.contains($0.portType) }) else { return nil }
        return session.outputLatency + margin
        #endif
    }

    #if os(macOS)
    private func defaultOutputIsAirPlay() -> Bool {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = defaultOutputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr
        else { return false }
        var transportType = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        var transportAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &transportAddress, 0, nil, &size, &transportType) == noErr
        else { return false }
        return transportType == kAudioDeviceTransportTypeAirPlay
    }
    #endif
}
