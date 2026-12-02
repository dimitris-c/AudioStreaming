//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import MediaPlayer

/// Publishes the playing track to the system (lock screen, Control Center, the menu bar on macOS)
/// and routes the remote commands, such as headphone buttons, back to the app.
final class NowPlayingCenter {
    struct Handlers {
        var play: () -> Void
        var pause: () -> Void
        var togglePlayPause: () -> Void
        var stop: () -> Void
        var next: () -> Void
        var skipForward: () -> Void
        var skipBackward: () -> Void
        var seek: (Double) -> Void
    }

    struct Info: Equatable {
        var title: String
        var artist: String?
        var duration: Double
        var elapsed: Double
        var rate: Float
        var isLive: Bool
        var isPlaying: Bool
    }

    private let commandCenter = MPRemoteCommandCenter.shared()
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private var lastInfo: Info?

    func register(_ handlers: Handlers) {
        func add(_ command: MPRemoteCommand, _ action: @escaping () -> Void) {
            command.addTarget { _ in
                action()
                return .success
            }
        }
        add(commandCenter.playCommand, handlers.play)
        add(commandCenter.pauseCommand, handlers.pause)
        add(commandCenter.togglePlayPauseCommand, handlers.togglePlayPause)
        add(commandCenter.stopCommand, handlers.stop)
        add(commandCenter.nextTrackCommand, handlers.next)
        add(commandCenter.skipForwardCommand, handlers.skipForward)
        add(commandCenter.skipBackwardCommand, handlers.skipBackward)
        commandCenter.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            handlers.seek(event.positionTime)
            return .success
        }
        commandCenter.previousTrackCommand.isEnabled = false
    }

    func update(skipInterval: Int, canSkipToNext: Bool, isSeekable: Bool) {
        commandCenter.skipForwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        commandCenter.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        commandCenter.skipForwardCommand.isEnabled = isSeekable
        commandCenter.skipBackwardCommand.isEnabled = isSeekable
        commandCenter.changePlaybackPositionCommand.isEnabled = isSeekable
        commandCenter.nextTrackCommand.isEnabled = canSkipToNext
    }

    func update(_ info: Info) {
        guard info != lastInfo else { return }
        lastInfo = info
        var nowPlaying: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: info.isPlaying ? Double(info.rate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: info.isLive,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artist = info.artist, !artist.isEmpty {
            nowPlaying[MPMediaItemPropertyArtist] = artist
        }
        if info.duration > 0 {
            nowPlaying[MPMediaItemPropertyPlaybackDuration] = info.duration
        }
        infoCenter.nowPlayingInfo = nowPlaying
#if os(macOS)
        infoCenter.playbackState = info.isPlaying ? .playing : .paused
#endif
    }

    func clear() {
        lastInfo = nil
        infoCenter.nowPlayingInfo = nil
#if os(macOS)
        infoCenter.playbackState = .stopped
#endif
    }
}
