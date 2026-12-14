import Carbon.HIToolbox
import Foundation

/// What the trigger key means, given where dictation is. Pure, so every key, mode and phase can be tested.
struct Trigger {
    enum Phase { case idle, holding, maybeTap, handsFree, busy }   // busy: finishing or transcribing
    enum Event: Equatable { case down, up(held: TimeInterval), key(Int64), paste }   // paste: ⌘V
    enum Action: Equatable {
        case none
        case start(handsFree: Bool)   // begin recording; hands-free at once for ⌥ Space in Toggle
        case handsFree                // keep listening after the key is released
        case finish                   // stop and paste (the trigger again, or Return when hands-free)
        case cancel                   // Esc: stop, discard, say so
        case drop                     // stop and discard quietly: it was not dictation
        case awaitSecondTap           // a bare modifier was tapped: wait for the second tap
    }

    var chord: Bool
    var mode: DictationMode
    var tapLength: Double

    init(chord: Bool = true, mode: DictationMode = .auto, tapLength: Double = 0.35) {
        self.chord = chord
        self.mode = mode
        self.tapLength = tapLength
    }

    /// The release that ends a press which already did its job (a second tap, a switch to hands-free).
    private(set) var ignoreNextUp = false

    /// The action, and whether to swallow the key event so it doesn't reach the focused app.
    mutating func handle(_ e: Event, in phase: Phase) -> (Action, swallow: Bool) {
        switch (phase, e) {
        case (.idle, .down):
            let handsFree = chord && mode == .toggle
            if handsFree { ignoreNextUp = true }
            return (.start(handsFree: handsFree), chord)
        case (.busy, .down):
            return (.none, chord)  // don't type a stray non-breaking space
        case (.busy, .key(let code)) where code == Int64(kVK_Escape):
            return (.cancel, true)   // a transcription that takes too long can be given up
        case (.handsFree, .down):
            ignoreNextUp = true
            return (.finish, chord)
        case (.maybeTap, .down):
            ignoreNextUp = true
            return (.handsFree, false)
        case (.holding, .up(let held)):
            if ignoreNextUp { ignoreNextUp = false; return (.none, false) }
            let tap = held < tapLength
            if chord {
                // ⌥ Space never fires by accident: a tap in Auto keeps listening, anything else pastes.
                return (tap && mode == .auto ? .handsFree : .finish, false)
            }
            if tap {
                // A bare modifier is pressed all the time: one tap is never dictation.
                return (mode == .hold ? .drop : .awaitSecondTap, false)
            }
            return (mode == .toggle ? .drop : .finish, false)  // Toggle ignores holds
        case (_, .up):
            ignoreNextUp = false
            return (.none, false)
        case (.handsFree, .paste):
            return (.finish, true)   // ⌘V while listening hands-free: stop and paste the dictation
        case (_, .paste):
            return (.none, false)
        case (.holding, .key(let code)) where !chord && mode == .auto && code == Int64(kVK_Space):
            ignoreNextUp = true
            return (.handsFree, true)
        case (.holding, .key(let code)), (.maybeTap, .key(let code)), (.handsFree, .key(let code)):
            if code == Int64(kVK_Escape) { return (.cancel, true) }
            if phase == .handsFree {
                // Return pastes, as if the trigger was pressed again; other typing is fine.
                let enter = code == Int64(kVK_Return) || code == Int64(kVK_ANSI_KeypadEnter)
                return enter ? (.finish, true) : (.none, false)
            }
            ignoreNextUp = phase == .holding
            return (.drop, false)  // a shortcut with the trigger key, not dictation
        default:
            return (.none, false)
        }
    }
}
