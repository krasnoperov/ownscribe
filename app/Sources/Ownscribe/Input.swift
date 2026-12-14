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
    enum Event { case down, up, key(Int64), paste }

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

    /// Accessibility was turned off: the tap no longer sees keys, so it gives way to the hot key.
    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        self.tap = nil
        isDown = false
    }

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
            if handler(Self.keyEvent(event)) { return nil }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// A key press, or ⌘V, which also ends a hands-free dictation.
    private static func keyEvent(_ event: CGEvent) -> Event {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        return code == Int64(kVK_ANSI_V) && mods == .maskCommand ? .paste : .key(code)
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
            if handler(Self.keyEvent(event)) { return nil }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }
}

/// ⌥ Space as a system hot key: works with no permission at all, so dictation can start on first
/// launch. It sees only its own keys, so while dictating Esc (and Return, hands-free) are hot keys
/// too. Shortcuts made of a modifier alone, and pasting, need the event tap and Accessibility.
final class HotKey {
    var handler: (KeyTap.Event) -> Bool = { _ in false }
    private(set) var heldFor: TimeInterval = 0
    private var downAt: Double = 0
    private var isDown = false
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private static let signature: OSType = 0x4F574E53   // 'OWNS'
    private static let keys: [UInt32: (code: Int, modifiers: Int)] = [
        1: (kVK_Space, optionKey), 2: (kVK_Escape, 0), 3: (kVK_Return, 0), 4: (kVK_ANSI_KeypadEnter, 0),
    ]

    var isRunning: Bool { refs[1] != nil }

    @discardableResult
    func start() -> Bool {
        if eventHandler == nil {
            var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                         EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            let me = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(GetApplicationEventTarget(), { _, event, info in
                guard let event, let info else { return OSStatus(eventNotHandledErr) }
                Unmanaged<HotKey>.fromOpaque(info).takeUnretainedValue().handle(event)
                return noErr
            }, 2, &types, me, &eventHandler)
        }
        register(1)
        return isRunning
    }

    func stop() {
        for id in Array(refs.keys) { unregister(id) }
        isDown = false
    }

    /// Esc while dictating, Return and Enter while hands-free: only then, so they type as usual otherwise.
    func listen(escape: Bool, enter: Bool) {
        guard isRunning else { return }
        escape ? register(2) : unregister(2)
        enter ? register(3) : unregister(3)
        enter ? register(4) : unregister(4)
    }

    func reset() { isDown = false }

    private func register(_ id: UInt32) {
        guard refs[id] == nil, let key = Self.keys[id] else { return }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key.code), UInt32(key.modifiers), EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref { refs[id] = ref }
    }

    private func unregister(_ id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
    }

    private func handle(_ event: EventRef) {
        var hk = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                MemoryLayout<EventHotKeyID>.size, nil, &hk) == noErr, hk.signature == Self.signature else { return }
        let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        let time = GetEventTime(event)
        switch (hk.id, pressed) {
        case (1, true):
            guard !isDown else { return }   // autorepeat
            isDown = true
            downAt = time
            heldFor = 0
            _ = handler(.down)
        case (1, false):
            guard isDown else { return }
            isDown = false
            heldFor = time - downAt
            _ = handler(.up)
        case (let id, true):
            if let key = Self.keys[id] { _ = handler(.key(Int64(key.code))) }
        default:
            break
        }
    }
}

@MainActor
enum Permissions {
    private static let askedKey = "askedForAccessibility"

    /// Asks for Accessibility the native way the first time (the system's own dialog), then opens
    /// the list in System Settings, as the dialog shows only once.
    static func requestAccessibility() {
        if !UserDefaults.standard.bool(forKey: askedKey) {
            UserDefaults.standard.set(true, forKey: askedKey)
            if !Paster.isTrusted(prompt: true) { return }
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Calls `changed` with the new state whenever Accessibility is turned on or off. The system
    /// announces changes to the list with a distributed notification, so nothing polls.
    static func watchAccessibility(_ changed: @escaping @MainActor @Sendable (Bool) -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main) { _ in
            // The notification comes just before the change takes effect.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { changed(Paster.isTrusted(prompt: false)) }
            }
        }
    }
}

/// Where dictation's keys come from. With Accessibility, the keyboard tap: it sees every key, so any
/// shortcut works and ⌘V can be caught. Without it, ⌥ Space as a system hot key, plus Esc and Return
/// while they mean something. Switches as Accessibility is turned on and off, and is the one that
/// says so (`AppStatus.autoPaste`).
@MainActor
final class ShortcutInput {
    /// A key event; return true to swallow it.
    var onEvent: (Trigger.Event) -> Bool = { _ in false }
    /// The tap took over (true), or gave way to the hot key (false).
    var onSwitch: (Bool) -> Void = { _ in }
    /// Whether it may switch now: not under a dictation the other source started, whose release must still come.
    var canSwitch: () -> Bool = { true }

    private let tap = KeyTap()
    private let hotKey = HotKey()
    private var missedChecks = 0

    /// The tap is running: text is pasted by itself, and any shortcut works.
    var autoPaste: Bool { tap.isRunning }

    func start() {
        tap.trigger = Settings.shared.trigger
        tap.handler = { [weak self] in self?.handle($0) ?? false }
        hotKey.handler = tap.handler
        // Dictation works from the first launch: ⌥ Space needs no permission, and without Accessibility
        // the text waits on the clipboard. Accessibility is asked for once it is worth something.
        if !(Paster.isTrusted(prompt: false) && tap.start()) { hotKey.start() }
        AppStatus.shared.autoPaste = tap.isRunning
        Permissions.watchAccessibility { [weak self] on in self?.accessibilityChanged(on) }
    }

    func setTrigger(_ key: TriggerKey) { tap.trigger = key }

    /// The hot key sees only its own keys: which others matter now.
    func listen(escape: Bool, enter: Bool) { hotKey.listen(escape: escape, enter: enter) }

    /// Called while the trigger is held: true once its release has gone missing (a password field
    /// turns on secure input, the tap is paused), so a recording never sticks on.
    func releaseWentMissing() -> Bool {
        guard tap.isRunning else {
            // The hot key's release comes with Space only: letting go of ⌥ first is seen here.
            if NSEvent.modifierFlags.contains(.option) { return false }
            hotKey.reset()
            return true
        }
        let trigger = Settings.shared.activeTrigger
        // The hardware's state: the session state never sees the Space press we swallow.
        let flags = CGEventSource.flagsState(.hidSystemState)
        let held = trigger.isChord
            ? flags.contains(.maskAlternate) && CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Space))
            : flags.contains(trigger.flag)
        missedChecks = held ? 0 : missedChecks + 1
        guard missedChecks >= 2 else { return false }   // half a second without the keys
        missedChecks = 0
        tap.reset()
        return true
    }

    func resetReleaseCheck() { missedChecks = 0 }

    private func handle(_ e: KeyTap.Event) -> Bool {
        let event: Trigger.Event = switch e {
        case .down: .down
        case .up: .up(held: tap.isRunning ? tap.heldFor : hotKey.heldFor)
        case .key(let code): .key(code)
        case .paste: .paste
        }
        return onEvent(event)
    }

    private func accessibilityChanged(_ on: Bool) {
        if on == tap.isRunning { return }
        // Turned off, the tap sees nothing more: switch at once (the app ends a dictation it can't
        // hear the end of). Turned on, wait for a hot-key dictation's release.
        guard !on || canSwitch() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.accessibilityChanged(Paster.isTrusted(prompt: false))
            }
            return
        }
        if on {
            hotKey.stop()
            guard tap.start() else { hotKey.start(); return }   // never left with no shortcut at all
        } else {
            tap.stop()
            hotKey.start()
        }
        AppStatus.shared.autoPaste = tap.isRunning
        onSwitch(tap.isRunning)
    }
}
