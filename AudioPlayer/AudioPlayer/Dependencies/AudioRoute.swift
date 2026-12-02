//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AVFoundation
import AVKit
import SwiftUI

/// Where the audio is currently playing
struct AudioOutput: Equatable {
    var name: String
    var systemImage: String
    /// Not the device's own speaker or receiver
    var isExternal: Bool
    var isAirPlay: Bool

    static let deviceSpeaker = AudioOutput(name: "This Device", systemImage: "speaker.wave.2.fill", isExternal: false, isAirPlay: false)
}

/// Follows the audio session's output route, for AirPlay, Bluetooth, headphones, CarPlay etc.
///
/// AudioStreaming renders through its own output unit, which follows the session route,
/// so routing needs nothing from the player itself. The `.longFormAudio` policy set by
/// `AudioPlayerService` is what makes AirPlay 2 available.
@Observable
final class AudioRouteMonitor {
    private(set) var output: AudioOutput = .deviceSpeaker

    /// Called when the output in use goes away, like unplugged headphones or a Bluetooth
    /// speaker that disconnected. Apple's guidelines say playback should pause then.
    @ObservationIgnored
    var onOutputUnavailable: (() -> Void)?

    @ObservationIgnored
    private var observer: NSObjectProtocol?

    init() {
#if os(iOS)
        output = Self.currentOutput()
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.routeChanged(notification)
        }
#endif
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

#if os(iOS)
    private func routeChanged(_ notification: Notification) {
        output = Self.currentOutput()
        guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable
        else { return }
        onOutputUnavailable?()
    }

    private static func currentOutput() -> AudioOutput {
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
            return .deviceSpeaker
        }
        switch port.portType {
        case .builtInSpeaker:
            return .deviceSpeaker
        case .builtInReceiver:
            return AudioOutput(name: "Receiver", systemImage: "iphone", isExternal: false, isAirPlay: false)
        case .airPlay:
            return AudioOutput(name: port.portName, systemImage: "airplayaudio", isExternal: true, isAirPlay: true)
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP:
            return AudioOutput(name: port.portName, systemImage: bluetoothImage(for: port.portName), isExternal: true, isAirPlay: false)
        case .headphones, .usbAudio:
            return AudioOutput(name: port.portName, systemImage: "headphones", isExternal: true, isAirPlay: false)
        case .carAudio:
            return AudioOutput(name: port.portName, systemImage: "car.fill", isExternal: true, isAirPlay: false)
        case .HDMI, .displayPort:
            return AudioOutput(name: port.portName, systemImage: "tv", isExternal: true, isAirPlay: false)
        default:
            return AudioOutput(name: port.portName, systemImage: "hifispeaker.fill", isExternal: true, isAirPlay: false)
        }
    }

    private static func bluetoothImage(for name: String) -> String {
        let name = name.lowercased()
        if name.contains("airpods max") { return "airpodsmax" }
        if name.contains("airpods pro") { return "airpodspro" }
        if name.contains("airpods") { return "airpods" }
        if name.contains("beats") { return "beats.headphones" }
        return "hifispeaker.fill"
    }
#endif
}

/// The system AirPlay button. Tapping it shows the list of outputs to pick from.
struct RoutePickerButton: View {
    var size: CGFloat = 28

    var body: some View {
#if os(iOS)
        RoutePickerRepresentable()
            .frame(width: size, height: size)
            .accessibilityLabel("AirPlay")
#else
        // `AVRoutePickerView` on macOS only routes an `AVPlayer`; the Mac's output is picked in Control Center
        EmptyView()
#endif
    }
}

#if os(iOS)
private struct RoutePickerRepresentable: UIViewRepresentable {
    func makeUIView(context _: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context _: Context) {
        view.tintColor = .secondaryLabel
        view.activeTintColor = UIColor(Color.mint) // the app's tint
    }
}
#endif
