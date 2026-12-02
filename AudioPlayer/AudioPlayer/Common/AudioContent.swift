//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import Foundation

enum AudioContent {
    case offradio
    case enlefko
    case pepper966
    case kosmos
    case kosmosJazz
    case radiox
    case khruangbin
    case piano
    case optimized
    case nonOptimized
    case remoteWave
    case local
    case localWave
    case loopBeatFlac
    case oggVorbis
    case oggVorbisLocal
    case gapless(GaplessSample, remote: Bool)
    case custom(String)
    case recording(URL)

    var title: String {
        switch self {
        case .offradio:
            return "Offradio"
        case .enlefko:
            return "Enlefko"
        case .pepper966:
            return "Pepper 96.6"
        case .kosmos:
            return "Kosmos 93.6"
        case .kosmosJazz:
            return "Kosmos Jazz"
        case .radiox:
            return "Radio X"
        case .khruangbin:
            return "Khruangbin"
        case .piano:
            return "Piano"
        case .remoteWave:
            return "Sample remote"
        case .local:
            return "Jazzy Frenchy"
        case .localWave:
            return "Hip Jazz"
        case .optimized:
            return "Jazzy Frenchy"
        case .nonOptimized:
            return "Jazzy Frenchy"
        case .loopBeatFlac:
            return "Beat loop"
        case .oggVorbis:
            return "Jazzy Fetchy"
        case .oggVorbisLocal:
            return "Hip Jazz"
        case .gapless(let sample, _):
            return sample.title
        case .recording(let url):
            return url.deletingPathExtension().lastPathComponent
        case .custom(let url):
            if url.hasPrefix("custom://") { return "Sine Wave" }
            return URL(string: url)?.lastPathComponent.removingPercentEncoding.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 } ?? url
        }
    }

    var subtitle: String? {
        switch self {
        case .offradio:
            return "Stream • offradio.gr"
        case .enlefko:
            return "Stream • enlefko.fm"
        case .pepper966:
            return "Stream • pepper966.gr"
        case .kosmos:
            return "Stream • ertecho.gr"
        case .kosmosJazz:
            return "Stream • ertecho.gr"
        case .radiox:
            return "Stream • globalplayer.com"
        case .khruangbin:
            return "Remote mp3"
        case .piano:
            return "Remote mp3"
        case .remoteWave:
            return "Local wav"
        case .local:
            return "Music by: bensound.com"
        case .localWave:
            return "Music by: bensound.com"
        case .optimized:
            return "Music by: bensound.com - m4a optimized"
        case .nonOptimized:
            return "Music by: bensound.com - m4a non-optimized"
        case .loopBeatFlac:
            return "Remote flac"
        case .oggVorbis:
            return "Remote Ogg Vorbis"
        case .oggVorbisLocal:
            return "Local Ogg Vorbis"
        case .gapless(let sample, let remote):
            return "Queued \(remote ? "remote" : "local") mp3s • \(sample.expectation)"
        case .recording:
            return "Recorded from the player's output • AAC"
        case .custom(let url):
            if url.hasPrefix("custom://") { return "Sine wave from a custom stream source" }
            return URL(string: url)?.host() ?? "Custom URL"
        }
    }

    var streamUrl: URL {
        switch self {
        case .enlefko:
            return URL(string: "https://stream.radiojar.com/srzwv225e3quv")!
        case .offradio:
            return URL(string: "https://s3.yesstreaming.net:17062/stream")!
        case .pepper966:
            return URL(string: "https://n04.radiojar.com/pepper.m4a?1662039818=&rj-tok=AAABgvlUaioALhdOXDt0mgajoA&rj-ttl=5")!
        case .kosmos:
            return URL(string: "https://radiostreaming.ert.gr/ert-kosmos")!
        case .kosmosJazz:
            return URL(string: "https://radiostreaming.ert.gr/ert-webjazz")!
        case .radiox:
            return URL(string: "https://media-ssl.musicradio.com/RadioXLondon")!
        case .khruangbin:
            return URL(string: "https://p.scdn.co/mp3-preview/cab4b09c23ffc11774d879977131df9d150fcef4?cid=d8a5ed958d274c2e8ee717e6a4b0971d")!
        case .piano:
            return URL(string: "https://www.kozco.com/tech/piano2-CoolEdit.mp3")!
        case .optimized:
            return URL(string: "https://github.com/dimitris-c/sample-audio/raw/main/bensound-jazzyfrenchy-optimized.m4a")!
        case .nonOptimized:
            return URL(string: "https://github.com/dimitris-c/sample-audio/raw/main/bensound-jazzyfrenchy.m4a")!
        case .local:
            let path = Bundle.main.path(forResource: "bensound-jazzyfrenchy", ofType: "mp3")!
            return URL(fileURLWithPath: path)
        case .localWave:
            let path = Bundle.main.path(forResource: "hipjazz", ofType: "wav")!
            return URL(fileURLWithPath: path)
        case .remoteWave:
            return URL(string: "https://github.com/dimitris-c/sample-audio/raw/main/5-MB-WAV.wav")!
        case .loopBeatFlac:
            return URL(string: "https://github.com/dimitris-c/sample-audio/raw/main/drumbeat-loop.flac")!
        case .oggVorbis:
            return URL(string: "https://github.com/dimitris-c/sample-audio/raw/refs/heads/main/bensound-jazzyfrenchy.ogg")!
        case .oggVorbisLocal:
            let path = Bundle.main.path(forResource: "hipjazz", ofType: "ogg")!
            return URL(fileURLWithPath: path)
        case .gapless(let sample, let remote):
            return sample.parts(remote: remote)[0]
        case .recording(let url):
            return url
        case .custom(let url):
            return URL(string: url)!
        }
    }

    var symbolName: String {
        switch self {
        case .offradio, .enlefko, .pepper966, .kosmos, .kosmosJazz, .radiox:
            return "dot.radiowaves.left.and.right"
        case .gapless:
            return "rectangle.split.3x1"
        case .recording:
            return "record.circle"
        case .custom(let url):
            return url.hasPrefix("custom://") ? "waveform.path" : "link"
        case .local, .localWave, .oggVorbisLocal:
            return "internaldrive"
        default:
            return "music.note"
        }
    }

    /// The parts to queue after `streamUrl`, for content split into parts that should play
    /// back to back without a gap.
    var queuedUrls: [URL] {
        guard case let .gapless(sample, remote) = self else { return [] }
        return Array(sample.parts(remote: remote).dropFirst())
    }
}

/// One continuous piece cut into 3 MP3 parts, see Resources/make-gapless-samples.sh.
/// The remote copies are in https://github.com/dimitris-c/sample-audio/tree/main/gapless
enum GaplessSample {
    case jazz
    case beat
    case beatNoTag

    var title: String {
        switch self {
        case .jazz:
            return "Hip Jazz in 3 parts"
        case .beat:
            return "Beat in 3 parts"
        case .beatNoTag:
            return "Beat in 3 parts, no LAME tag"
        }
    }

    var expectation: String {
        switch self {
        case .jazz:
            return "should play without a break"
        case .beat:
            return "a gap is heard as a stumble"
        case .beatNoTag:
            return "gaps at the cuts unless assumeEncoderDelay is on"
        }
    }

    func parts(remote: Bool) -> [URL] {
        let name: String
        switch self {
        case .jazz:
            name = "jazz"
        case .beat:
            name = "beat"
        case .beatNoTag:
            name = "beat-notag"
        }
        return (1 ... 3).map { part in
            if remote {
                return URL(string: "https://github.com/dimitris-c/sample-audio/raw/main/gapless/\(name)-\(part).mp3")!
            }
            return Bundle.main.url(forResource: "\(name)-\(part)", withExtension: "mp3", subdirectory: "Gapless")!
        }
    }
}
