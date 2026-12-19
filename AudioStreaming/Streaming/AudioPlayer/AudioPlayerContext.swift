//
//  Created by Dimitrios Chatzieleftheriou on 16/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class AudioPlayerContext {
    var stopReason: Atomic<AudioPlayerStopReason>

    var state: Atomic<AudioPlayerState>
    var stateChanged: ((_ oldState: AudioPlayerState, _ newState: AudioPlayerState) -> Void)?

    var muted: Atomic<Bool>

    var internalState: AudioPlayer.InternalState {
        playerInternalState.value
    }

    let entriesLock: UnfairLock
    var audioReadingEntry: AudioEntry?
    var audioPlayingEntry: AudioEntry?

    /// This is the player's internal state to use
    /// - NOTE: Do not use directly instead use the `internalState` to set and get the property
    /// or the `setInternalState(to:when:)`method
    private var playerInternalState = Atomic<AudioPlayer.InternalState>(.initial)

    init() {
        stopReason = Atomic<AudioPlayerStopReason>(.none)
        state = Atomic<AudioPlayerState>(.ready)
        muted = Atomic<Bool>(false)
        entriesLock = UnfairLock()
    }

    /// Sets the internal state if given the `inState` will be evaluated before assignment occurs.
    /// This also convenvienlty sets the `stopReason` as well
    /// - parameter state: The new `PlayerInternalState`
    /// - parameter inState: If the `inState` expression is not nil, the internalState will be set if the evaluated expression is `true`.
    /// It is evaluated while the state is locked: use only the state passed to it, don't read `internalState`.
    /// - NOTE: This sets the underlying `__playerInternalState` variable
    func setInternalState(to state: AudioPlayer.InternalState,
                          when inState: ((AudioPlayer.InternalState) -> Bool)? = nil)
    {
        let newValues = playerStateAndStopReason(for: state)
        if let stopReason = newValues.stopReason {
            self.stopReason.write { $0 = stopReason }
        }
        // Checked and set in one step, so a state set by another thread isn't overwritten after the check.
        var previousPlayerState: AudioPlayerState?
        playerInternalState.write { current in
            guard state != current, inState?(current) ?? true else { return }
            current = state
            self.state.write { playerState in
                guard playerState != newValues.state else { return }
                previousPlayerState = playerState
                playerState = newValues.state
            }
        }
        if let previousPlayerState {
            stateChanged?(previousPlayerState, newValues.state)
        }
    }
}
