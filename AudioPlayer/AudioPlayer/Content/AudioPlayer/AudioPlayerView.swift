//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

/// The library of sample tracks and streams
struct AudioPlayerView: View {
    @Environment(AppModel.self) private var appModel
    @Environment(AudioPlayerModel.self) private var model

    @State private var searchText = ""
    @State private var eqSheetIsShown = false
    @State private var addNewAudioIsShown = false
    @State private var settingsIsShown = false

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(filteredPlaylists) { section in
                    Section(section.title) {
                        ForEach(section.tracks) { track in
                            row(for: track)
                                .id(track.id)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MiniPlayerView()
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.currentTrack?.id)
            .overlay {
                if filteredPlaylists.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .onChange(of: model.playlists) { _, newValue in
                if let lastId = newValue.last?.tracks.last?.id {
                    withAnimation {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: "Search tracks and streams")
        .navigationTitle("Audio Player")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    addNewAudioIsShown = true
                } label: {
                    Label("Add URL", systemImage: "plus")
                }
                Button {
                    eqSheetIsShown = true
                } label: {
                    Label("Equalizer", systemImage: "slider.vertical.3")
                }
                Button {
                    settingsIsShown = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .sheet(isPresented: $eqSheetIsShown) {
            EqualizerView()
            #if os(iOS)
                .presentationDetents([.large])
            #elseif os(macOS)
                .frame(minWidth: 520, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
            #endif
        }
        .sheet(isPresented: $settingsIsShown) {
            SettingsView()
            #if os(macOS)
                .frame(minWidth: 480, minHeight: 560)
            #endif
        }
        .sheet(isPresented: $addNewAudioIsShown) {
            AddNewAudioURLView { url, playNow in
                let track = model.addNewAudioTrack(url: url)
                if playNow {
                    model.play(track)
                }
            }
            #if os(iOS)
            .presentationDetents([.height(260)])
            #elseif os(macOS)
            .frame(minWidth: 380, minHeight: 220)
            #endif
        }
    }

    private var filteredPlaylists: [AudioPlaylist] {
        guard !searchText.isEmpty else { return model.playlists }
        return model.playlists.compactMap { playlist in
            let tracks = playlist.tracks.filter { $0.matches(searchText) }
            return tracks.isEmpty ? nil : AudioPlaylist(title: playlist.title, tracks: tracks)
        }
    }

    private func row(for track: AudioTrack) -> some View {
        Button {
            model.play(track)
        } label: {
            AudioTrackRow(track: track)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading) {
            if model.canQueue(track) {
                Button {
                    model.addToQueue(track)
                } label: {
                    Label("Add to Queue", systemImage: "text.badge.plus")
                }
                .tint(.indigo)
            }
        }
        .swipeActions(edge: .trailing) {
            if track.isCustom {
                Button(role: .destructive) {
                    model.removeCustomTrack(track)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .contextMenu {
            Button {
                model.play(track)
            } label: {
                Label(track == model.currentTrack ? "Play / Pause" : "Play", systemImage: "play.fill")
            }
            if model.canQueue(track) {
                Button {
                    model.addToQueue(track)
                } label: {
                    Label("Add to Queue", systemImage: "text.badge.plus")
                }
            } else if model.upNext.contains(track) {
                Button {
                    model.removeFromQueue(track)
                } label: {
                    Label("Remove from Queue", systemImage: "text.badge.minus")
                }
            }
            if !track.isGenerated {
                Button {
                    copyToPasteboard(track.url.absoluteString)
                } label: {
                    Label("Copy URL", systemImage: "doc.on.doc")
                }
            }
            if track.isCustom {
                Button(role: .destructive) {
                    model.removeCustomTrack(track)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private func copyToPasteboard(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }
}

#Preview {
    NavigationStack {
        AudioPlayerView()
    }
    .appEnvironment(AppModel())
}
