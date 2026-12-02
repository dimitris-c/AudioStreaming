//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

struct ContentView: View {

    @Environment(AppModel.self) var appModel
    @Environment(AudioPlayerModel.self) var player
    @Environment(\.prefersStackNavigation) private var prefersStackNavigation

    @State private var selection: NavigationContent?

    var body: some View {
        @Bindable var player = player
        navigation
            .sheet(isPresented: $player.isNowPlayingPresented) {
                NowPlayingView()
                #if os(iOS)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                #elseif os(macOS)
                    .frame(minWidth: 460, idealWidth: 520, minHeight: 640, idealHeight: 760)
                #endif
            }
            .alert(
                "Playback Error",
                isPresented: Binding(
                    get: { player.error != nil },
                    set: { if !$0 { player.error = nil } }
                ),
                presenting: player.error
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { error in
                if let title = error.trackTitle {
                    Text("\(title): \(error.message)")
                } else {
                    Text(error.message)
                }
            }
    }

    @ViewBuilder
    private var navigation: some View {
        if prefersStackNavigation {
            NavigationStack {
                AudioPlayerView()
            }
        } else {
            NavigationSplitView {
                ContentSidebar(selection: $selection)
            } detail: {
                if let selection {
                    DetailView(selection: selection)
                }
            }
            .onAppear {
                selection = .audioPlayer
            }
        }
    }
}
