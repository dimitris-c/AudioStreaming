//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

/// Bars of the live spectrum from `SpectrumAnalyzer`. Starts and stops the analysis with its lifetime.
struct SpectrumView: View {
    @Environment(SpectrumAnalyzer.self) private var analyzer
    @Environment(AudioPlayerModel.self) private var player

    var color: Color = .accentColor
    var spacing: CGFloat = 2
    var cornerRadius: CGFloat = 2
    var minimumHeight: CGFloat = 2

    var body: some View {
        let bands = player.isPlaying ? analyzer.bands : analyzer.bands.map { _ in 0 }
        GeometryReader { proxy in
            HStack(alignment: .bottom, spacing: spacing) {
                ForEach(bands.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(color)
                        .frame(height: max(minimumHeight, proxy.size.height * CGFloat(bands[index])))
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .animation(.linear(duration: 0.1), value: bands)
        }
        .onAppear(perform: analyzer.start)
        .onDisappear(perform: analyzer.stop)
        .accessibilityHidden(true)
    }
}

/// Left and right channel levels from `SpectrumAnalyzer`. Needs a `SpectrumView` on screen to run the analysis.
struct LevelMeterView: View {
    @Environment(SpectrumAnalyzer.self) private var analyzer
    @Environment(AudioPlayerModel.self) private var player

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Array(["L", "R"].enumerated()), id: \.offset) { index, label in
                HStack(spacing: 6) {
                    Text(label)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    GeometryReader { proxy in
                        let level = player.isPlaying ? CGFloat(analyzer.levels[index]) : 0
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.15))
                            Capsule()
                                .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                                .mask(alignment: .leading) {
                                    Capsule().frame(width: proxy.size.width * level)
                                }
                        }
                    }
                    .frame(height: 6)
                }
            }
        }
        .animation(.linear(duration: 0.08), value: analyzer.levels)
        .accessibilityHidden(true)
    }
}
