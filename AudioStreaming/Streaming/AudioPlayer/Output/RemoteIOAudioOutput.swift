//
//  RemoteIOAudioOutput.swift
//  AudioStreaming
//

import AVFoundation
import OSLog

final class RemoteIOAudioOutput: AudioOutput {
    typealias UnitFactory = (AudioComponentDescription, @escaping (Result<AVAudioUnit, Error>) -> Void) -> Void

    /// The output unit, `nil` until `prepare` has created it, which happens asynchronously.
    private var unit: AVAudioUnit?
    /// `start` was called before the unit existed: it starts once it's created.
    private var startsWhenCreated = false
    /// Guards `unit` and `startsWhenCreated`, and keeps starts and stops in order.
    private let lock = NSLock()

    private let renderProcessor: AudioPlayerRenderProcessor
    private let audioFormat: AVAudioFormat
    private let createUnit: UnitFactory

    init(renderProcessor: AudioPlayerRenderProcessor,
         audioFormat: AVAudioFormat,
         createUnit: @escaping UnitFactory = { AVAudioUnit.createAudioUnit(with: $0, completion: $1) })
    {
        self.renderProcessor = renderProcessor
        self.audioFormat = audioFormat
        self.createUnit = createUnit
    }

    func prepare(onFailure: @escaping (AudioPlayerError) -> Void) {
        createUnit(UnitDescriptions.output) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case let .success(unit):
                self.attachRenderCallback(on: unit)
                do {
                    try self.lock.withLock {
                        self.unit = unit
                        guard self.startsWhenCreated else { return }
                        self.startsWhenCreated = false
                        try Self.start(unit)
                    }
                } catch {
                    onFailure(.audioSystemError(.playerStartError))
                }
            case let .failure(error):
                assertionFailure("couldn't create player unit: \(error)")
                onFailure(.audioSystemError(.playerNotFound))
            }
        }
    }

    /// Starts the unit, or lets it start as soon as it's created. A failure then goes to the
    /// `onFailure` of `prepare`. Never waits: the creation may need the calling thread.
    func start() throws {
        try lock.withLock {
            guard let unit else {
                startsWhenCreated = true
                return
            }
            try Self.start(unit)
        }
    }

    func pause() {
        stopHardware()
    }

    func stop() {
        stopHardware()
    }

    func flush() {
        // nothing to drop: audio is heard as soon as it's rendered
    }

    func notifyWhenHeard(_ block: @escaping () -> Void) {
        asyncOnMain(block)
    }

    func shutdown() {
        stopHardware()
    }

    private static func start(_ unit: AVAudioUnit) throws {
        try unit.auAudioUnit.allocateRenderResources()
        try unit.auAudioUnit.startHardware()
    }

    private func stopHardware() {
        lock.withLock {
            startsWhenCreated = false
            unit?.auAudioUnit.stopHardware()
        }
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
