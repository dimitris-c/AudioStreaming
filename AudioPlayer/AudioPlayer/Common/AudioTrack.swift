//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

enum AudioTrackStatus {
    case playing
    case paused
    case buffering
    case queued
    case error
    case idle

    var isActive: Bool {
        self == .playing || self == .paused || self == .buffering
    }
}

@Observable
public class AudioTrack: Identifiable, Equatable {
    public static func == (lhs: AudioTrack, rhs: AudioTrack) -> Bool {
        lhs.id == rhs.id
    }

    public var id: String {
        url.absoluteString
    }

    let title: String
    let subtitle: String?
    let url: URL
    /// Played after `url`, without a gap
    let queuedUrls: [URL]
    let symbolName: String

    var status: AudioTrackStatus

    /// Generated audio from a `CoreAudioStreamSource`, not a URL
    var isGenerated: Bool { url.scheme == "custom" }
    /// Added by the user, can be deleted
    var isCustom: Bool {
        switch content {
        case .custom: return !isGenerated
        case .recording: return true
        default: return false
        }
    }

    var isRecording: Bool {
        if case .recording = content { return true }
        return false
    }

    private let content: AudioContent

    init(from content: AudioContent, status: AudioTrackStatus = .idle) {
        self.title = content.title
        self.subtitle = content.subtitle
        self.status = status
        self.url = content.streamUrl
        self.queuedUrls = content.queuedUrls
        self.symbolName = content.symbolName
        self.content = content
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return title.localizedCaseInsensitiveContains(query)
            || (subtitle?.localizedCaseInsensitiveContains(query) ?? false)
    }
}

/// A placeholder artwork, with colors derived from the track title
struct ArtworkView: View {
    let track: AudioTrack?
    var size: CGFloat = 44
    var cornerRadius: CGFloat? = nil

    var body: some View {
        let colors = Self.colors(for: track?.title ?? "")
        RoundedRectangle(cornerRadius: cornerRadius ?? size * 0.2, style: .continuous)
            .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Image(systemName: track?.symbolName ?? "music.note")
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private static let palette: [[Color]] = [
        [.mint, .teal],
        [.teal, .blue],
        [.indigo, .purple],
        [.orange, .pink],
        [.pink, .purple],
        [.cyan, .indigo],
        [.green, .mint],
        [.red, .orange],
    ]

    static func colors(for title: String) -> [Color] {
        // a stable hash, `hashValue` changes on every launch
        let hash = title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[hash % palette.count]
    }
}

struct AudioTrackRow: View {
    let track: AudioTrack

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(track: track, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body)
                    .fontWeight(track.status.isActive ? .semibold : .regular)
                    .foregroundStyle(track.status.isActive ? Color.accentColor : .primary)
                    .lineLimit(1)
                if let subtitle = track.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            TrackStatusIndicator(status: track.status)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct TrackStatusIndicator: View {
    let status: AudioTrackStatus

    var body: some View {
        Group {
            switch status {
            case .playing:
                Image(systemName: "waveform")
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                    .foregroundStyle(Color.accentColor)
            case .paused:
                Image(systemName: "pause.fill")
                    .foregroundStyle(Color.accentColor)
            case .buffering:
                ProgressView()
                    .controlSize(.small)
            case .queued:
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .foregroundStyle(.secondary)
            case .error:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            case .idle:
                EmptyView()
            }
        }
        .font(.subheadline)
        .frame(width: 24)
    }
}

#Preview {
    List {
        AudioTrackRow(track: AudioTrack(from: .enlefko))
        AudioTrackRow(track: AudioTrack(from: .enlefko, status: .playing))
        AudioTrackRow(track: AudioTrack(from: .piano, status: .paused))
        AudioTrackRow(track: AudioTrack(from: .local, status: .buffering))
        AudioTrackRow(track: AudioTrack(from: .kosmos, status: .error))
    }
}
