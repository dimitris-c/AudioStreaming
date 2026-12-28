//
//  RemoteIOAudioOutputTests.swift
//  AudioStreamingTests
//

import AVFoundation
@testable import AudioStreaming
import XCTest

/// The output unit is created asynchronously: a start before that must not be lost or reach a
/// placeholder unit.
final class RemoteIOAudioOutputTests: XCTestCase {
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    private var created: ((Result<AVAudioUnit, Error>) -> Void)?
    private var errors = [AudioPlayerError]()

    private func makeOutput() -> RemoteIOAudioOutput {
        let context = AudioPlayerContext()
        let rendererContext = AudioRendererContext(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 10).normalizeValues(),
                                                   outputAudioFormat: format)
        let processor = AudioPlayerRenderProcessor(playerContext: context, rendererContext: rendererContext,
                                                   outputAudioFormat: format.basicStreamDescription)
        let output = RemoteIOAudioOutput(renderProcessor: processor, audioFormat: format) { [unowned self] _, completion in
            self.created = completion
        }
        output.prepare { [unowned self] in self.errors.append($0) }
        return output
    }

    private func makeUnit() throws -> AVAudioUnit {
        let expectation = expectation(description: "unit")
        var result: Result<AVAudioUnit, Error>?
        AVAudioUnit.createAudioUnit(with: UnitDescriptions.output) {
            result = $0
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 10)
        return try XCTUnwrap(result).get()
    }

    func test_startBeforeTheUnitExists_startsItOnceCreated() throws {
        let unit = try makeUnit()
        let output = makeOutput()
        try output.start()
        XCTAssertFalse(unit.auAudioUnit.isRunning)
        created?(.success(unit))
        XCTAssertTrue(unit.auAudioUnit.isRunning)
        XCTAssertTrue(errors.isEmpty)
        output.stop()
        XCTAssertFalse(unit.auAudioUnit.isRunning)
    }

    func test_pauseOrStopBeforeTheUnitExists_cancelsTheStart() throws {
        for cancel in [RemoteIOAudioOutput.pause, RemoteIOAudioOutput.stop, RemoteIOAudioOutput.shutdown] {
            let unit = try makeUnit()
            let output = makeOutput()
            try output.start()
            cancel(output)()
            created?(.success(unit))
            XCTAssertFalse(unit.auAudioUnit.isRunning)
            // a later start still works
            try output.start()
            XCTAssertTrue(unit.auAudioUnit.isRunning)
            output.stop()
        }
        XCTAssertTrue(errors.isEmpty)
    }

    func test_withoutAStart_theCreatedUnitStaysStopped() throws {
        let unit = try makeUnit()
        let output = makeOutput()
        created?(.success(unit))
        XCTAssertFalse(unit.auAudioUnit.isRunning)
        output.stop()
    }
}
