//
//  RemoteIOAudioOutput.swift
//  AudioStreaming
//

import AVFoundation
import OSLog

final class RemoteIOAudioOutput: AudioOutput {
    /// The output unit, replaced once `prepare` has created it.
    private(set) var unit = AVAudioUnit()

    private let renderProcessor: AudioPlayerRenderProcessor
    private let audioFormat: AVAudioFormat

    init(renderProcessor: AudioPlayerRenderProcessor, audioFormat: AVAudioFormat) {
        self.renderProcessor = renderProcessor
        self.audioFormat = audioFormat
    }

    func prepare(onFailure: @escaping (AudioPlayerError) -> Void) {
        AVAudioUnit.createAudioUnit(with: UnitDescriptions.output) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case let .success(unit):
                self.unit = unit
                self.attachRenderCallback(on: unit)
            case let .failure(error):
                assertionFailure("couldn't create player unit: \(error)")
                onFailure(.audioSystemError(.playerNotFound))
            }
        }
    }

    func start() throws {
        try unit.auAudioUnit.allocateRenderResources()
        try unit.auAudioUnit.startHardware()
    }

    func pause() {
        unit.auAudioUnit.stopHardware()
    }

    func stop() {
        unit.auAudioUnit.stopHardware()
    }

    func flush() {
        // nothing to drop: audio is heard as soon as it's rendered
    }

    func notifyWhenHeard(_ block: @escaping () -> Void) {
        asyncOnMain(block)
    }

    func shutdown() {
        unit.auAudioUnit.stopHardware()
    }

    private func attachRenderCallback(on unit: AVAudioUnit) {
        if unit.auAudioUnit.inputBusses.count > 0 {
            do {
                try unit.auAudioUnit.inputBusses[0].setFormat(audioFormat)
            } catch {
                Logger.error("Player auAudioUnit inputbus failure %@",
                             category: .audioRendering,
                             args: error.localizedDescription)
            }
        }
        // set the max frames to render
        unit.auAudioUnit.maximumFramesToRender = maxFramesPerSlice

        // sets the render provider callback
        let renderProcessor = self.renderProcessor
        unit.auAudioUnit.outputProvider = { flags, _, inNumberFrames, inputBusNumber, inputData in
            guard inputBusNumber == 0 else { return noErr }
            return renderProcessor.render(inNumberFrames: inNumberFrames, ioData: inputData, flags: flags)
        }
    }
}
