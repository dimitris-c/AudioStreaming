//
//  Created by Dimitrios Chatzieleftheriou on 18/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation
import OSLog

final class AudioPlayerRenderProcessor: NSObject {
    /// The AVAudioEngine's `AVAudioEngineManualRenderingBlock` render block from manual rendering
    var renderBlock: AVAudioEngineManualRenderingBlock?

    /// A block that notifies if the audio entry has finished playing
    var audioFinishedPlaying: ((_ entry: AudioEntry?) -> Void)?

    /// Whether running out of audio while rendering sets `.rebuffering`, and waits to refill after it.
    /// The renderer output handles underruns itself, when they're heard.
    var reportsUnderruns = true

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription

    // Render thread only. Used by the renderer output to place events on its timeline.
    /// Frames of real audio copied (not silence)
    private var copiedFramesCount: Int64 = 0
    /// Input frames provided so far in the current `render` call
    private var inputFramesInCurrentRender: Int64 = 0
    /// Where, in the current render, the entry reported by `audioFinishedPlaying` ends
    private(set) var finishedEntryFrameOffset: Int64 = 0

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
    }

    /// Provides data to the audio engine
    ///
    /// - parameter inNumberFrames: An `AVAudioFrameCount` provided by the `AudioEngine` instance
    /// - returns An optional `UnsafePointer` of `AudioBufferList`
    func inRender(inNumberFrames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList>? {
        let renderFrameBase = inputFramesInCurrentRender
        defer { inputFramesInCurrentRender += Int64(inNumberFrames) }
        playerContext.entriesLock.lock()
        let playingEntry = playerContext.audioPlayingEntry
        let readingEntry = playerContext.audioReadingEntry
        playerContext.entriesLock.unlock()
        let isMuted = playerContext.muted.value
        let state = playerContext.internalState

        rendererContext.lock.lock()
        var waitForBuffer = false
        let audioBuffer = rendererContext.audioBuffer
        var bufferList = rendererContext.inOutAudioBufferList[0]
        let bufferContext = rendererContext.bufferContext
        let frameSizeInBytes = bufferContext.sizeInBytes
        let used = bufferContext.frameUsedCount
        let start = bufferContext.frameStartIndex
        #if DEBUG
        assert(start < bufferContext.totalFrameCount,
               "frameStartIndex (\(start)) >= totalFrameCount (\(bufferContext.totalFrameCount)) - logic error!")
        assert(used <= bufferContext.totalFrameCount,
               "frameUsedCount (\(used)) > totalFrameCount (\(bufferContext.totalFrameCount)) - logic error!")
        #endif
        let end = (bufferContext.frameStartIndex + bufferContext.frameUsedCount) % bufferContext.totalFrameCount
        let signal = rendererContext.waiting.value && used < bufferContext.totalFrameCount / 2

        if let playingEntry = playingEntry {
            playingEntry.lock.lock()
            let framesState = playingEntry.framesState
            playingEntry.lock.unlock()

            if state == .waitingForData {
                var requiredFramesToStart = rendererContext.framesRequiredToStartPlaying
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(playingEntry.framesState.lastFrameQueued))
                }

                if readingEntry === playingEntry, framesState.queued < Int(requiredFramesToStart)
                {
                    waitForBuffer = true
                }
            } else if state == .rebuffering, reportsUnderruns {
                // (the renderer output decides itself when to resume after a stall)
                var requiredFramesToStart = rendererContext.framesRequiredAfterRebuffering
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, Double(framesState.lastFrameQueued - framesState.queued))
                }
                if used < Int(requiredFramesToStart) {
                    waitForBuffer = true
                }
            } else if state == .waitingForDataAfterSeek {
                var requiredFramesToStart = 1024
                if framesState.lastFrameQueued >= 0 {
                    requiredFramesToStart = min(requiredFramesToStart, framesState.lastFrameQueued - framesState.queued)
                }
                if used < requiredFramesToStart {
                    waitForBuffer = true
                }
            }
        }
        rendererContext.lock.unlock()

        var totalFramesCopied: UInt32 = 0
        if used > 0 && !waitForBuffer && playingEntry != nil && state.contains(.running) && state != .paused {
            if end > start {
                let framesToCopy = min(inNumberFrames, used)
                bufferList.mBuffers.mNumberChannels = 2
                bufferList.mBuffers.mDataByteSize = frameSizeInBytes * framesToCopy

                if isMuted {
                    if let mData = bufferList.mBuffers.mData {
                        memset(mData, 0, Int(bufferList.mBuffers.mDataByteSize))
                    }
                } else {
                    if let mDataBuffer = audioBuffer.mData {
                        memcpy(bufferList.mBuffers.mData, mDataBuffer + Int(start * frameSizeInBytes), Int(bufferList.mBuffers.mDataByteSize))
                    }
                }
                totalFramesCopied = framesToCopy

                rendererContext.lock.lock()
                #if DEBUG
                if totalFramesCopied > bufferContext.frameUsedCount {
                    Logger.debug("Buffer race: tried to consume %d frames but only %d available (reset likely occurred)",
                                 category: .audioRendering,
                                 args: totalFramesCopied, bufferContext.frameUsedCount)
                }
                #endif
                bufferContext.frameStartIndex = (bufferContext.frameStartIndex + totalFramesCopied) % bufferContext.totalFrameCount
                if totalFramesCopied <= bufferContext.frameUsedCount {
                    bufferContext.frameUsedCount -= totalFramesCopied
                } else {
                    bufferContext.frameUsedCount = 0
                }
                rendererContext.lock.unlock()

            } else {
                let frameToCopy: UInt32
                if start < bufferContext.totalFrameCount {
                    frameToCopy = min(inNumberFrames, bufferContext.totalFrameCount - start)
                } else {
                    #if DEBUG
                    Logger.debug("Buffer race: start index %d >= totalFrameCount %d (reset likely occurred)",
                                 category: .audioRendering,
                                 args: start, bufferContext.totalFrameCount)
                    #endif
                    frameToCopy = 0
                }
                bufferList.mBuffers.mNumberChannels = 2
                bufferList.mBuffers.mDataByteSize = frameSizeInBytes * frameToCopy

                if isMuted {
                    if let mData = bufferList.mBuffers.mData {
                        memset(mData, 0, Int(bufferList.mBuffers.mDataByteSize))
                    }
                } else {
                    if let mDataBuffer = audioBuffer.mData {
                        memcpy(bufferList.mBuffers.mData, mDataBuffer + Int(start * frameSizeInBytes), Int(bufferList.mBuffers.mDataByteSize))
                    }
                }

                var moreFramesToCopy: UInt32 = 0
                let delta = inNumberFrames - frameToCopy
                if delta > 0 {
                    moreFramesToCopy = min(delta, end)
                    bufferList.mBuffers.mNumberChannels = 2
                    bufferList.mBuffers.mDataByteSize += frameSizeInBytes * moreFramesToCopy
                    if let ioBufferData = bufferList.mBuffers.mData {
                        if isMuted {
                            memset(ioBufferData + Int(frameToCopy * frameSizeInBytes), 0, Int(frameSizeInBytes * moreFramesToCopy))
                        } else {
                            if let mDataBuffer = audioBuffer.mData {
                                memcpy(ioBufferData + Int(frameToCopy * frameSizeInBytes), mDataBuffer, Int(frameSizeInBytes * moreFramesToCopy))
                            }
                        }
                    }
                }
                totalFramesCopied = frameToCopy + moreFramesToCopy

                rendererContext.lock.lock()
                #if DEBUG
                if totalFramesCopied > bufferContext.frameUsedCount {
                    Logger.debug("Buffer race: tried to consume %d frames but only %d available (reset likely occurred)",
                                 category: .audioRendering,
                                 args: totalFramesCopied, bufferContext.frameUsedCount)
                }
                #endif
                bufferContext.frameStartIndex = (bufferContext.frameStartIndex + totalFramesCopied) % bufferContext.totalFrameCount
                if totalFramesCopied <= bufferContext.frameUsedCount {
                    bufferContext.frameUsedCount -= totalFramesCopied
                } else {
                    bufferContext.frameUsedCount = 0
                }
                rendererContext.lock.unlock()
            }

            if playerContext.internalState != .playing {
                playerContext.setInternalState(to: .playing, when: { state -> Bool in
                    state.contains(.running) && state != .paused
                })
            }
        }

        copiedFramesCount += Int64(totalFramesCopied)

        if totalFramesCopied < inNumberFrames {
            let delta = inNumberFrames - totalFramesCopied
            if let mData = bufferList.mBuffers.mData {
                memset(mData + Int(totalFramesCopied * frameSizeInBytes), 0, Int(delta * frameSizeInBytes))
            }

            if reportsUnderruns,
               !(playingEntry == nil || state == .waitingForDataAfterSeek || state == .waitingForData || state == .rebuffering)
            {
                if playerContext.internalState != .rebuffering {
                    playerContext.setInternalState(to: .rebuffering, when: { state -> Bool in
                        state.contains(.running) && state != .paused
                    })
                }
            } else if state == .waitingForDataAfterSeek {
                if totalFramesCopied == 0 {
                    rendererContext.waitingForDataAfterSeekFrameCount.write { $0 += Int32(inNumberFrames - totalFramesCopied) }
                    if rendererContext.waitingForDataAfterSeekFrameCount.value > Int(rendererContext.framesRequiredForDataAfterSeekPlaying) {
                        if playerContext.internalState != .playing {
                            playerContext.setInternalState(to: .playing) { state -> Bool in
                                state.contains(.running) && state != .playing
                            }
                        }
                    }
                } else {
                    rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
                }
            }
        }

        guard let currentPlayingEntry = playingEntry else {
            return nil
        }
        currentPlayingEntry.lock.lock()

        var extraFramesPlayedNotAssigned = 0
        var framesPlayedForCurrent = Int(totalFramesCopied)

        if currentPlayingEntry.framesState.lastFrameQueued >= 0 {
            let playedFrames = currentPlayingEntry.framesState.lastFrameQueued - currentPlayingEntry.framesState.played
            framesPlayedForCurrent = min(playedFrames, framesPlayedForCurrent)
        }

        currentPlayingEntry.framesState.played += Int(framesPlayedForCurrent)
        extraFramesPlayedNotAssigned = Int(totalFramesCopied) - framesPlayedForCurrent

        let lastFramePlayed = currentPlayingEntry.framesState.played == currentPlayingEntry.framesState.lastFrameQueued

        currentPlayingEntry.lock.unlock()
        if signal || lastFramePlayed {
            playerContext.entriesLock.lock()
            let entry = playerContext.audioPlayingEntry
            playerContext.entriesLock.unlock()
            if lastFramePlayed, playingEntry === entry {
                var assignedFrames = Int64(framesPlayedForCurrent)
                finishedEntryFrameOffset = renderFrameBase + assignedFrames
                audioFinishedPlaying?(playingEntry)

                while extraFramesPlayedNotAssigned > 0 {
                    playerContext.entriesLock.lock()
                    let newEntry = playerContext.audioPlayingEntry
                    playerContext.entriesLock.unlock()
                    if let newEntry = newEntry {
                        var framesPlayedForCurrent = extraFramesPlayedNotAssigned

                        newEntry.lock.lock()
                        let framesState = newEntry.framesState
                        if newEntry.framesState.lastFrameQueued > 0 {
                            framesPlayedForCurrent = min(framesState.lastFrameQueued - framesState.played, framesPlayedForCurrent)
                        }

                        newEntry.framesState.played += framesPlayedForCurrent
                        assignedFrames += Int64(framesPlayedForCurrent)

                        if framesState.played == framesState.lastFrameQueued {
                            newEntry.lock.unlock()
                            finishedEntryFrameOffset = renderFrameBase + assignedFrames
                            audioFinishedPlaying?(newEntry)
                        } else {
                            newEntry.lock.unlock()
                        }

                        extraFramesPlayedNotAssigned -= framesPlayedForCurrent

                    } else {
                        break
                    }
                }
            }
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
        }

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = bufferList.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = bufferList.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        return UnsafePointer(rendererContext.inOutAudioBufferList)
    }

    func render(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        flags _: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    ) -> OSStatus {
        var status = noErr
        inputFramesInCurrentRender = 0

        rendererContext.inOutAudioBufferList[0].mBuffers.mData = ioData.pointee.mBuffers.mData
        rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize = ioData.pointee.mBuffers.mDataByteSize
        rendererContext.inOutAudioBufferList[0].mBuffers.mNumberChannels = outputAudioFormat.mChannelsPerFrame

        let renderStatus = renderBlock?(inNumberFrames, rendererContext.inOutAudioBufferList, &status)

        // Regardless of the returned status code, the output buffer's
        // `mDataByteSize` field will indicate the amount of PCM data bytes
        // rendered by the engine
        let bytesTotal = rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize

        if bytesTotal == 0 {
            guard let renderStatus = renderStatus else { return noErr }
            switch renderStatus {
            case .success:
                return noErr
            case .insufficientDataFromInputNode:
                return noErr
            case .cannotDoInCurrentContext:
                Logger.error("cannotDoInCurrentContext", category: .audioRendering)
                return 0
            case .error:
                Logger.error("generic error", category: .audioRendering)
                return 0
            @unknown default:
                Logger.error("unknown error", category: .audioRendering)
                return 0
            }
        }
        return status
    }

    /// Renders the engine's output into `ioData`, for the renderer output.
    /// Returns the frames rendered and how many are real audio (not silence).
    func renderOutput(
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>
    ) -> (rendered: UInt32, content: UInt32) {
        let copiedBefore = copiedFramesCount
        var flags = AudioUnitRenderActionFlags()
        _ = render(inNumberFrames: inNumberFrames, ioData: ioData, flags: &flags)
        let content = UInt32(clamping: copiedFramesCount - copiedBefore)
        let bytesRendered = rendererContext.inOutAudioBufferList[0].mBuffers.mDataByteSize
        guard outputAudioFormat.mBytesPerFrame > 0 else { return (0, content) }
        return (min(inNumberFrames, bytesRendered / outputAudioFormat.mBytesPerFrame), content)
    }

    /// The decoded audio ready to render, so the renderer output renders only full buffers.
    /// `playingEntryFramesLeft` is `nil` until the playing entry is fully decoded.
    func renderableAudio() -> (availableFrames: UInt32, hasPlayingEntry: Bool, playingEntryFramesLeft: Int?) {
        let playingEntry = playerContext.entriesLock.withLock { playerContext.audioPlayingEntry }
        let available = rendererContext.lock.withLock { rendererContext.bufferContext.frameUsedCount }
        guard let playingEntry else { return (available, false, nil) }
        let framesLeft: Int? = playingEntry.lock.withLock {
            let state = playingEntry.framesState
            return state.lastFrameQueued >= 0 ? state.lastFrameQueued - state.played : nil
        }
        return (available, true, framesLeft)
    }
}
