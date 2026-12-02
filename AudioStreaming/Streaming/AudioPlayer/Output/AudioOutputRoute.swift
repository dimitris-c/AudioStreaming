//
//  AudioOutputRoute.swift
//  AudioStreaming
//

import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// Tells whether the audio currently plays on an AirPlay device, and when that changes.
final class AudioOutputRoute {
    /// Called when the output route changes, on an arbitrary thread
    var onChange: (() -> Void)?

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

    /// Replaces the detected route, for tests
    var isAirPlayOverride: Bool? {
        didSet { onChange?() }
    }

    /// Whether the audio plays on an AirPlay device
    var isAirPlay: Bool {
        if let isAirPlayOverride { return isAirPlayOverride }
        #if os(macOS)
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
        #else
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #endif
    }
}
