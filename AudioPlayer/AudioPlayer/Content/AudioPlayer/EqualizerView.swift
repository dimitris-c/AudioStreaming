//
//  Created by Dimitris C.
//  Copyright © 2024 Decimal. All rights reserved.
//

import SwiftUI

struct EqualizerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(EqualizerService.self) private var equalizer

    var body: some View {
        @Bindable var equalizer = equalizer
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    EqualizerGraph()
                        .frame(height: 220)
                        .opacity(equalizer.isEnabled ? 1 : 0.45)
                        .saturation(equalizer.isEnabled ? 1 : 0)
                        .animation(.easeInOut(duration: 0.2), value: equalizer.isEnabled)

                    LevelMeterView()

                    presets

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Preamp")
                            Spacer()
                            Text(equalizer.preamp.decibels)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                        Slider(value: $equalizer.preamp, in: EqualizerService.gainRange, step: 0.5)
                    }
                    .disabled(!equalizer.isEnabled)

                    Text("An `AVAudioUnitEQ` attached with `AudioPlayer.attach(node:)`. The spectrum and the levels come from a frame filter, a tap on the player's main mixer, so they show the effect of the equalizer. Drag on the graph to change a band, double tap to reset it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("Equalizer")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Toggle("Enabled", isOn: $equalizer.isEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Equalizer enabled")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: dismiss.callAsFunction)
                }
            }
        }
    }

    private var presets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if equalizer.preset == nil {
                    PresetChip(title: "Custom", isSelected: true) {}
                }
                ForEach(EQPreset.all) { preset in
                    PresetChip(title: preset.name, isSelected: equalizer.preset == preset) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            if !equalizer.isEnabled { equalizer.isEnabled = true }
                            equalizer.apply(preset)
                        }
                    }
                }
                Button("Reset") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        equalizer.reset()
                    }
                }
                .font(.subheadline)
                .padding(.leading, 4)
            }
        }
    }
}

private struct PresetChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(isSelected ? Color.white : .primary)
                .background(
                    Capsule().fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.15))
                )
        }
        .buttonStyle(.plain)
    }
}

/// The equalizer curve over the live spectrum. Frequencies are on a log scale from 20 Hz to 20 kHz.
private struct EqualizerGraph: View {
    @Environment(EqualizerService.self) private var equalizer

    @State private var draggedBand: Int?

    private let range = EqualizerService.gainRange
    private let frequencies = EqualizerService.frequencies

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                gainLabels
                GeometryReader { proxy in
                    let size = proxy.size
                    let points = frequencies.indices.map { point(for: $0, in: size) }
                    ZStack {
                        SpectrumView(color: Color.accentColor.opacity(0.18), spacing: 1, cornerRadius: 1, minimumHeight: 0)

                        grid(in: size)

                        CurveShape(points: points, baseline: y(for: 0, in: size), closed: true)
                            .fill(LinearGradient(
                                colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.05)],
                                startPoint: .top, endPoint: .bottom
                            ))
                        CurveShape(points: points, baseline: y(for: 0, in: size), closed: false)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

                        ForEach(frequencies.indices, id: \.self) { index in
                            knob(index: index)
                                .position(points[index])
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(dragGesture(in: size))
                    .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { value in
                        let index = nearestBand(to: value.location.x, in: size)
                        withAnimation(.spring(response: 0.3)) {
                            equalizer.setGain(0, at: index)
                        }
                    })
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                }
            }
            // frequency labels, under the knobs
            GeometryReader { proxy in
                ForEach(frequencies.indices, id: \.self) { index in
                    Text(frequencies[index].frequencyLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(draggedBand == index ? Color.accentColor : .secondary)
                        .position(x: x(for: frequencies[index], width: proxy.size.width), y: 8)
                }
            }
            .frame(height: 16)
            .padding(.leading, 34)
        }
    }

    private var gainLabels: some View {
        VStack {
            Text("+\(Int(range.upperBound))")
            Spacer()
            Text("0")
            Spacer()
            Text("\(Int(range.lowerBound))")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: 28, alignment: .trailing)
        .padding(.vertical, 2)
    }

    private func grid(in size: CGSize) -> some View {
        Path { path in
            for gain in stride(from: range.lowerBound, through: range.upperBound, by: 6) {
                let y = y(for: gain, in: size)
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            for frequency in frequencies {
                let x = x(for: frequency, width: size.width)
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
        }
        .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
    }

    private func knob(index: Int) -> some View {
        let isDragged = draggedBand == index
        return ZStack {
            Circle()
                .fill(Color.accentColor)
                .frame(width: isDragged ? 22 : 14, height: isDragged ? 22 : 14)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
            if isDragged {
                Text(equalizer.gains[index].decibels)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(.regularMaterial))
                    .offset(y: -26)
                    .fixedSize()
            }
        }
        .animation(.spring(response: 0.25), value: isDragged)
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let index = draggedBand ?? nearestBand(to: value.startLocation.x, in: size)
                draggedBand = index
                equalizer.setGain(gain(for: value.location.y, in: size), at: index)
            }
            .onEnded { _ in
                draggedBand = nil
            }
    }

    // MARK: Geometry

    private static let logRange = (min: log10(Float(20)), max: log10(Float(20000)))

    private func x(for frequency: Float, width: CGFloat) -> CGFloat {
        let position = (log10(frequency) - Self.logRange.min) / (Self.logRange.max - Self.logRange.min)
        return CGFloat(position) * width
    }

    private func y(for gain: Float, in size: CGSize) -> CGFloat {
        let inset: CGFloat = 12
        let fraction = (range.upperBound - gain) / (range.upperBound - range.lowerBound)
        return inset + CGFloat(fraction) * (size.height - inset * 2)
    }

    private func gain(for y: CGFloat, in size: CGSize) -> Float {
        let inset: CGFloat = 12
        let fraction = Float((y - inset) / (size.height - inset * 2))
        let gain = range.upperBound - fraction * (range.upperBound - range.lowerBound)
        return (gain * 2).rounded() / 2 // half dB steps
    }

    private func point(for index: Int, in size: CGSize) -> CGPoint {
        CGPoint(x: x(for: frequencies[index], width: size.width), y: y(for: equalizer.gains[index], in: size))
    }

    private func nearestBand(to x: CGFloat, in size: CGSize) -> Int {
        frequencies.indices.min { abs(self.x(for: frequencies[$0], width: size.width) - x) < abs(self.x(for: frequencies[$1], width: size.width) - x) } ?? 0
    }
}

/// A smooth curve through the points, extended flat to both edges. Closed, it fills down to `baseline`.
private struct CurveShape: Shape {
    var points: [CGPoint]
    var baseline: CGFloat
    var closed: Bool

    var animatableData: AnimatablePoints {
        get { AnimatablePoints(values: points.flatMap { [Double($0.x), Double($0.y)] }) }
        set {
            points = stride(from: 0, to: newValue.values.count - 1, by: 2).map {
                CGPoint(x: newValue.values[$0], y: newValue.values[$0 + 1])
            }
        }
    }

    func path(in rect: CGRect) -> Path {
        guard let first = points.first, let last = points.last else { return Path() }
        let all = [CGPoint(x: rect.minX, y: first.y)] + points + [CGPoint(x: rect.maxX, y: last.y)]
        var path = Path()
        path.move(to: all[0])
        // Catmull-Rom to cubic Bézier
        for i in 0 ..< all.count - 1 {
            let p0 = all[max(i - 1, 0)]
            let p1 = all[i]
            let p2 = all[i + 1]
            let p3 = all[min(i + 2, all.count - 1)]
            let control1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let control2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: control1, control2: control2)
        }
        if closed {
            path.addLine(to: CGPoint(x: rect.maxX, y: baseline))
            path.addLine(to: CGPoint(x: rect.minX, y: baseline))
            path.closeSubpath()
        }
        return path
    }
}

struct AnimatablePoints: VectorArithmetic {
    var values: [Double]

    static var zero: AnimatablePoints { AnimatablePoints(values: []) }

    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }

    mutating func scale(by rhs: Double) {
        values = values.map { $0 * rhs }
    }

    private static func combine(_ lhs: AnimatablePoints, _ rhs: AnimatablePoints, _ op: (Double, Double) -> Double) -> AnimatablePoints {
        // `zero` is empty: treat missing values as 0
        let count = max(lhs.values.count, rhs.values.count)
        return AnimatablePoints(values: (0 ..< count).map { index in
            op(index < lhs.values.count ? lhs.values[index] : 0, index < rhs.values.count ? rhs.values[index] : 0)
        })
    }

    static func + (lhs: AnimatablePoints, rhs: AnimatablePoints) -> AnimatablePoints { combine(lhs, rhs, +) }
    static func - (lhs: AnimatablePoints, rhs: AnimatablePoints) -> AnimatablePoints { combine(lhs, rhs, -) }
    static func += (lhs: inout AnimatablePoints, rhs: AnimatablePoints) { lhs = lhs + rhs }
    static func -= (lhs: inout AnimatablePoints, rhs: AnimatablePoints) { lhs = lhs - rhs }
}

extension Float {
    var decibels: String {
        let value = formatted(.number.precision(.fractionLength(0 ... 1)))
        return self > 0 ? "+\(value) dB" : "\(value) dB"
    }
}

#Preview {
    EqualizerView()
        .appEnvironment(AppModel())
}
