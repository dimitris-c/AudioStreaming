//
//  Created by Dimitrios Chatzieleftheriou on 01/12/2026.
//  Copyright © 2026 Decimal. All rights reserved.
//

/// Keeps the decoded frames that fall inside the stream's audio and drops the priming and
/// remainder frames around it, and after a seek the frames before the requested one.
///
/// Counts in output frames: the window `[priming, priming + valid)` is converted to the output
/// rate once, with each edge rounded once, so the way the decoder splits its output into chunks
/// never moves the edges.
struct GaplessTrimmer {
    /// The output frames decoded since the start of the stream; `nil` when unknown, after a seek
    /// to an estimated position, and then nothing is trimmed.
    private(set) var position: Int?

    private let ratio: Double
    private let windowStart: Int
    private let windowEnd: Int?
    /// The first frame to keep: the window's start, or after a seek the requested frame
    private var keepFrom: Int

    /// - parameter info: The stream's gapless info, in frames at `sourceSampleRate`; `nil` when it
    ///   has none, and then frames are dropped only after a seek.
    /// - parameter sourceSampleRate: The sample rate of the stream.
    /// - parameter outputSampleRate: The sample rate frames are decoded to.
    init(info: GaplessInfo?, sourceSampleRate: Double, outputSampleRate: Double) {
        let ratio = sourceSampleRate > 0 ? outputSampleRate / sourceSampleRate : 1
        self.ratio = ratio
        windowStart = info.map { Int((Double($0.primingFrames) * ratio).rounded()) } ?? 0
        windowEnd = info.flatMap { info in
            info.validFrames.map { Int((Double(info.primingFrames + $0) * ratio).rounded()) }
        }
        keepFrom = windowStart
        position = 0
    }

    /// Splits the next decoded frames: the first `drop` are before the window, the `keep` after
    /// them are inside it, and any left after those are past its end.
    mutating func admit(_ frames: Int) -> (drop: Int, keep: Int) {
        guard let start = position else { return (0, frames) }
        let end = start + frames
        position = end
        let keepStart = min(max(start, keepFrom), end)
        let keepEnd = windowEnd.map { max(keepStart, min(end, $0)) } ?? end
        return (keepStart - start, keepEnd - keepStart)
    }

    /// Decoding resumes from the plan's packet: drop the frames before its target.
    mutating func seek(to plan: SeekPlan) {
        position = Int((Double(plan.packetStartFrame) * ratio).rounded())
        keepFrom = max(windowStart, Int((Double(plan.targetFrame) * ratio).rounded()))
    }

    /// Decoding resumes from a position that is not known exactly: stop trimming.
    mutating func lose() {
        position = nil
    }
}
