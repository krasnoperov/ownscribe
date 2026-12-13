import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// What starts dictation: the ⌥ Space chord, or a modifier key on its own.
enum TriggerKey: String, CaseIterable, Identifiable {
    case optionSpace, rightOption, rightCommand, fn
    var id: String { rawValue }
    /// ⌥ Space starts at once (a bare Option press is too common to wait on).
    var isChord: Bool { self == .optionSpace }
    var title: String {
        switch self {
        case .optionSpace: "⌥ Option + Space"
        case .rightOption: "Right ⌥ Option"
        case .rightCommand: "Right ⌘ Command"
        case .fn: "Fn / 🌐"
        }
    }
    var symbol: String {
        switch self {
        case .optionSpace: "⌥ Space"
        case .rightOption: "right ⌥"
        case .rightCommand: "right ⌘"
        case .fn: "Fn"
        }
    }
    var keyCode: Int64 {
        switch self {
        case .optionSpace: Int64(kVK_Space)
        case .rightOption: Int64(kVK_RightOption)
        case .rightCommand: Int64(kVK_RightCommand)
        case .fn: Int64(kVK_Function)
        }
    }
    var flag: CGEventFlags {
        switch self {
        case .optionSpace, .rightOption: .maskAlternate
        case .rightCommand: .maskCommand
        case .fn: .maskSecondaryFn
        }
    }
}

/// Global keyboard tap. Sees the trigger key go down/up and every key pressed meanwhile;
/// the handler decides whether a key press is swallowed (Space/Esc while dictating).
final class KeyTap {
    enum Event { case down, up, key(Int64) }

    var trigger: TriggerKey = .optionSpace {
        didSet { isDown = false }
    }
    /// Return true to swallow the event.
    var handler: (Event) -> Bool = { _ in false }

    /// How long the trigger was held, from the key events' own timestamps: the main thread
    /// may be busy starting the microphone when the release arrives, so wall-clock time lies.
    private(set) var heldFor: TimeInterval = 0
    private var downStamp: CGEventTimestamp = 0

    private var tap: CFMachPort?
    private var isDown = false

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, info in
                let me = Unmanaged<KeyTap>.fromOpaque(info!).takeUnretainedValue()
                return me.handle(type, event)
            },
            userInfo: me)
        else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    var isRunning: Bool { tap != nil }

    /// Forget a press whose release never arrived.
    func reset() { isDown = false }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case _ where trigger.isChord:
            return handleChord(type, event)
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == trigger.keyCode {
                let pressed = event.flags.contains(trigger.flag)
                if pressed != isDown {
                    isDown = pressed
                    mark(event, down: pressed)
                    _ = handler(pressed ? .down : .up)
                }
            } else if isDown {
                _ = handler(.key(code))  // another modifier joined: a shortcut
            }
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { break }
            if handler(.key(event.getIntegerValueField(.keyboardEventKeycode))) { return nil }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    private func mark(_ event: CGEvent, down: Bool) {
        if down { downStamp = event.timestamp; heldFor = 0 }
        else { heldFor = Double(event.timestamp &- downStamp) / 1e9 }
    }

    /// ⌥ Space: down on the Space press, up when either key is let go.
    private func handleChord(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let isSpace = code == Int64(kVK_Space)
        switch type {
        case .flagsChanged:
            if isDown && !event.flags.contains(.maskAlternate) {
                isDown = false
                mark(event, down: false)
                _ = handler(.up)
            } else if isDown {
                _ = handler(.key(code))  // another modifier joined: a shortcut
            }
        case .keyDown where isSpace:
            if isDown { return nil }  // autorepeat while held
            let flags = event.flags
            let chord = flags.contains(.maskAlternate)
                && flags.isDisjoint(with: [.maskCommand, .maskControl, .maskShift])
            if chord, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                isDown = true
                mark(event, down: true)
                if handler(.down) { return nil }
                isDown = false
            }
        case .keyUp where isSpace:
            if isDown {
                isDown = false
                mark(event, down: false)
                _ = handler(.up)
                return nil
            }
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { break }
            if handler(.key(code)) { return nil }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}

enum Paster {
    /// Put text on the pasteboard, press Cmd+V, then restore the previous clipboard.
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = pb.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let d = item.data(forType: type) { copy.setData(d, forType: type) } }
            return copy
        } ?? []
        pb.clearContents()
        pb.setString(text, forType: .string)
        let changeCount = pb.changeCount

        let src = CGEventSource(stateID: .combinedSessionState)
        let v = CGKeyCode(kVK_ANSI_V)
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard pb.changeCount == changeCount, !saved.isEmpty else { return }
            pb.clearContents()
            pb.writeObjects(saved)
        }
    }

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }
}
