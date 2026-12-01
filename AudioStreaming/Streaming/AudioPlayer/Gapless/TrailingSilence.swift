//
//  Created by Dimitrios Chatzieleftheriou on 01/12/2026.
//  Copyright © 2026 Decimal. All rights reserved.
//

/// Finds the padding at the end of a stream whose gapless info is assumed: the encoder padded the
/// last packet with silence, which decodes to near silence after the audio ends.
enum TrailingSilence {
    /// A frame is silent below this share of the loudest frame looked at
    static let relativeThreshold: Float = 0.2
    /// A frame is always silent below this level, for streams that end quietly
    static let absoluteThreshold: Float = 0.001

    /// Counts the silent frames at the end.
    ///
    /// - parameter peaks: The peak level of each frame, the last frame of the stream last. They should
    ///   reach back before the padding, so the loudest of them is audio.
    /// - parameter limit: The most frames to count: the padding is at most a packet and the encoder delay.
    static func count(peaks: [Float], limit: Int) -> Int {
        guard let loudest = peaks.max() else { return 0 }
        let threshold = max(absoluteThreshold, loudest * relativeThreshold)
        var count = 0
        for peak in peaks.reversed() {
            guard count < limit, peak < threshold else { break }
            count += 1
        }
        return count
    }
}
