//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import AudioStreaming
import SwiftUI

@main
struct AudioPlayerApp: App {

    @State var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .appEnvironment(model)
        }
    }
}

@Observable
class AppModel {
    @ObservationIgnored
    let settingsStore: SettingsStore
    @ObservationIgnored
    let audioPlayerService: AudioPlayerService
    @ObservationIgnored
    let equalizerService: EqualizerService
    @ObservationIgnored
    let player: AudioPlayerModel
    @ObservationIgnored
    let spectrumAnalyzer: SpectrumAnalyzer
    @ObservationIgnored
    let recorder: OutputRecorder
    @ObservationIgnored
    let routeMonitor: AudioRouteMonitor

    init(settingsStore: SettingsStore = SettingsStore()) {
        self.settingsStore = settingsStore
        // reads the settings each time, so a recreated player picks up the new configuration
        audioPlayerService = AudioPlayerService(
            audioPlayerProvider: {
                AudioPlayer(configuration: settingsStore.settings.engine.configuration)
            },
            preferredIOBufferDuration: settingsStore.settings.preferredIOBufferDuration
        )
        equalizerService = EqualizerService(playerService: audioPlayerService)
        player = AudioPlayerModel(service: audioPlayerService, settingsStore: settingsStore)
        spectrumAnalyzer = SpectrumAnalyzer(service: audioPlayerService)
        recorder = OutputRecorder(service: audioPlayerService)
        recorder.onFinish = { [player] url in
            player.addRecording(url: url)
        }
        routeMonitor = AudioRouteMonitor()
        routeMonitor.onOutputUnavailable = { [player] in
            player.pause()
        }
        OutputRecorder.existingRecordings().forEach { player.addRecording(url: $0) }
    }
}

extension View {
    /// Everything the views of the app read from the environment
    func appEnvironment(_ model: AppModel) -> some View {
        environment(model)
            .environment(model.player)
            .environment(model.equalizerService)
            .environment(model.spectrumAnalyzer)
            .environment(model.recorder)
            .environment(model.routeMonitor)
            .tint(.mint)
    }
}
