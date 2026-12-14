import Carbon.HIToolbox
import CoreGraphics
import Testing
@testable import Ownscribe

/// Plays key events through Trigger the way the app does, keeping the phase the app would be in.
private struct Session {
    var trigger: Trigger
    var phase = Trigger.Phase.idle
    var actions: [Trigger.Action] = []

    init(chord: Bool, mode: DictationMode) {
        trigger = Trigger(chord: chord, mode: mode, tapLength: 0.35)
    }

    @discardableResult
    mutating func send(_ e: Trigger.Event) -> Bool {
        let (action, swallow) = trigger.handle(e, in: phase)
        if action != .none { actions.append(action) }
        switch action {
        case .start(let handsFree): phase = handsFree ? .handsFree : .holding
        case .handsFree: phase = .handsFree
        case .finish: phase = .busy
        case .cancel, .drop: phase = .idle
        case .awaitSecondTap: phase = .maybeTap
        case .none: break
        }
        return swallow
    }

    mutating func tap() { send(.down); send(.up(held: 0.1)) }
    mutating func hold() { send(.down); send(.up(held: 1.2)) }
}

private let esc = Int64(kVK_Escape)
private let space = Int64(kVK_Space)
private let letterA = Int64(kVK_ANSI_A)

@Suite("⌥ Space")
struct ChordTests {
    @Test func autoHoldPastesOnRelease() {
        var s = Session(chord: true, mode: .auto)
        s.hold()
        #expect(s.actions == [.start(handsFree: false), .finish])
    }

    @Test func autoTapKeepsListeningAndTheNextTapPastes() {
        var s = Session(chord: true, mode: .auto)
        s.tap()
        #expect(s.phase == .handsFree)
        s.tap()
        #expect(s.actions == [.start(handsFree: false), .handsFree, .finish])
    }

    @Test func holdModeTreatsATapAsAShortRecording() {
        var s = Session(chord: true, mode: .hold)
        s.tap()
        #expect(s.actions == [.start(handsFree: false), .finish])
    }

    @Test func toggleStartsHandsFreeAndIgnoresTheRelease() {
        var s = Session(chord: true, mode: .toggle)
        s.hold()
        #expect(s.phase == .handsFree)
        s.tap()
        #expect(s.actions == [.start(handsFree: true), .finish])
    }

    @Test func theChordIsSwallowedSoNoSpaceIsTyped() {
        var s = Session(chord: true, mode: .auto)
        let r1 = s.send(.down)
        #expect(r1)
        s.send(.up(held: 1))
        let again = s.send(.down)  // pressed again while transcribing
        #expect(again)
        #expect(s.actions == [.start(handsFree: false), .finish])
    }

    @Test func escCancelsWhileHoldingOrHandsFree() {
        var s = Session(chord: true, mode: .auto)
        s.send(.down)
        let r2 = s.send(.key(esc))
        #expect(r2)
        #expect(s.actions.last == .cancel)

        var h = Session(chord: true, mode: .auto)
        h.tap()
        let r3 = h.send(.key(esc))
        #expect(r3)
        #expect(h.actions.last == .cancel)
    }

    @Test func returnPastesWhenHandsFreeOnly() {
        var h = Session(chord: true, mode: .auto)
        h.tap()
        let swallowed = h.send(.key(Int64(kVK_Return)))
        #expect(swallowed)
        #expect(h.actions.last == .finish)

        var k = Session(chord: false, mode: .toggle)
        k.tap(); k.tap()
        #expect(k.phase == .handsFree)
        let pad = k.send(.key(Int64(kVK_ANSI_KeypadEnter)))
        #expect(pad)
        #expect(k.actions.last == .finish)

        var held = Session(chord: true, mode: .auto)
        held.send(.down)
        let r = held.send(.key(Int64(kVK_Return)))   // while holding, Return is just another key
        #expect(!r)
        #expect(held.actions.last != .finish)
    }

    @Test func escapeGivesUpATranscription() {
        var s = Session(chord: true, mode: .hold)
        s.send(.down)
        s.send(.up(held: 1))
        #expect(s.phase == .busy)
        let swallowed = s.send(.key(Int64(kVK_Escape)))
        #expect(swallowed)
        #expect(s.actions.last == .cancel)
    }

    @Test func commandVPastesWhenHandsFreeOnly() {
        var h = Session(chord: true, mode: .auto)
        h.tap()
        let swallowed = h.send(.paste)
        #expect(swallowed)
        #expect(h.actions.last == .finish)

        var idle = Session(chord: true, mode: .auto)
        let passed = idle.send(.paste)   // an ordinary ⌘V: none of ours
        #expect(!passed)
        #expect(idle.actions.isEmpty || idle.actions.last == Trigger.Action.none)
    }

    @Test func typingWhileHandsFreeDoesNotStopIt() {
        var s = Session(chord: true, mode: .auto)
        s.tap()
        let r4 = s.send(.key(letterA))
        #expect(!r4)
        #expect(s.phase == .handsFree)
    }

    @Test func anotherKeyWhileHoldingDropsTheRecording() {
        var s = Session(chord: true, mode: .auto)
        s.send(.down)
        s.send(.key(letterA))
        #expect(s.actions.last == .drop)
        s.send(.up(held: 0.5))  // the release that follows does nothing
        #expect(s.actions.count == 2)
    }
}

@Suite("A bare modifier (right ⌥, right ⌘, Fn)")
struct ModifierTests {
    @Test func aSingleTapIsNeverDictation() {
        for mode in DictationMode.allCases {
            var s = Session(chord: false, mode: mode)
            s.tap()
            #expect(s.phase != .holding && s.phase != .handsFree, "mode \(mode)")
        }
    }

    @Test func autoDoubleTapGoesHandsFreeAndATapPastes() {
        var s = Session(chord: false, mode: .auto)
        s.tap()
        #expect(s.phase == .maybeTap)
        s.send(.down)
        #expect(s.phase == .handsFree)
        s.send(.up(held: 0.1))  // release of the second tap: ignored
        #expect(s.phase == .handsFree)
        s.tap()
        #expect(s.actions == [.start(handsFree: false), .awaitSecondTap, .handsFree, .finish])
    }

    @Test func autoHoldPastes() {
        var s = Session(chord: false, mode: .auto)
        s.hold()
        #expect(s.actions == [.start(handsFree: false), .finish])
    }

    @Test func autoHoldPlusSpaceGoesHandsFree() {
        var s = Session(chord: false, mode: .auto)
        s.send(.down)
        let r5 = s.send(.key(space))
        #expect(r5)
        s.send(.up(held: 1))
        #expect(s.phase == .handsFree)
    }

    @Test func holdModeDropsTaps() {
        var s = Session(chord: false, mode: .hold)
        s.tap()
        #expect(s.actions == [.start(handsFree: false), .drop])
    }

    @Test func toggleModeIgnoresHolds() {
        var s = Session(chord: false, mode: .toggle)
        s.hold()
        #expect(s.actions == [.start(handsFree: false), .drop])
    }

    @Test func aShortcutWithTheModifierIsNotDictation() {
        var s = Session(chord: false, mode: .auto)
        s.send(.down)
        s.send(.key(letterA))  // e.g. ⌥A
        #expect(s.actions.last == .drop)
        #expect(s.phase == .idle)
    }

    @Test func modifierKeysAreNeverSwallowed() {
        var s = Session(chord: false, mode: .auto)
        let r6 = s.send(.down)
        #expect(!r6)
        let r7 = s.send(.up(held: 1))
        #expect(!r7)
    }
}

@Suite("Key tap: tap or hold is measured from event timestamps")
struct KeyTapTests {
    private func event(_ key: Int, down: Bool, at seconds: Double, option: Bool = true) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down)!
        e.flags = option ? .maskAlternate : []
        e.timestamp = CGEventTimestamp(seconds * 1e9)
        return e
    }

    @Test func aQuickTapStaysQuickEvenIfHandledLate() {
        let tap = KeyTap()
        tap.trigger = .optionSpace
        var seen: [KeyTap.Event] = []
        tap.handler = { seen.append($0); return true }
        // The release is handled long after it happened (the main thread was busy): only timestamps count.
        _ = tap.handle(.keyDown, event(kVK_Space, down: true, at: 10.00))
        _ = tap.handle(.keyUp, event(kVK_Space, down: false, at: 10.12))
        #expect(seen.count == 2)
        #expect(abs(tap.heldFor - 0.12) < 0.001)
    }

    @Test func spaceWithoutOptionIsLeftAlone() {
        let tap = KeyTap()
        tap.trigger = .optionSpace
        var seen = 0
        tap.handler = { _ in seen += 1; return true }
        let out = tap.handle(.keyDown, event(kVK_Space, down: true, at: 1, option: false))
        #expect(out != nil)  // passed through to the app
        #expect(seen == 0)   // not a trigger press
    }

    @Test func autorepeatWhileHeldIsSwallowed() {
        let tap = KeyTap()
        tap.trigger = .optionSpace
        tap.handler = { _ in true }
        _ = tap.handle(.keyDown, event(kVK_Space, down: true, at: 1))
        let again = event(kVK_Space, down: true, at: 1.5)
        again.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(tap.handle(.keyDown, again) == nil)
    }
}

@MainActor
@Suite("Hints")
struct HintTests {
    @Test func everyKeyAndModeHasAHint() {
        let settings = Settings.shared
        let m = settings.mode
        defer { settings.mode = m }
        for key in TriggerKey.allCases {
            for mode in DictationMode.allCases {
                settings.mode = mode
                #expect(settings.hint(for: key).contains(key.symbol))
            }
        }
    }
}
