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

enum Paster {
    /// A copy of what the clipboard holds now, to put back later.
    static func snapshot() -> [NSPasteboardItem] {
        NSPasteboard.general.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let d = item.data(forType: type) { copy.setData(d, forType: type) } }
            return copy
        } ?? []
    }

    static let transientTypes = ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"].map { NSPasteboard.PasteboardType($0) }

    /// Put text on the pasteboard, press Cmd+V, then restore the previous clipboard.
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = snapshot()
        // Only there for the ⌘V: clipboard managers (Maccy, Raycast, Paste) are told not to keep it.
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for marker in transientTypes { item.setData(Data(), forType: marker) }
        pb.clearContents()
        pb.writeObjects([item])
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

    /// Without Accessibility there is no ⌘V to press: the text stays on the clipboard for the user's own.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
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
    static func watchAccessibility(_ changed: @escaping (Bool) -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main) { _ in
            // The notification comes just before the change takes effect.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { changed(Paster.isTrusted(prompt: false)) }
        }
    }
}

/// ⌘V that pastes the dictation, with no Accessibility: while dictating, the clipboard holds a
/// promise of text instead of text. The app the user pastes into asks for it, and that request is
/// the signal: the recording ends there and then and its text is handed over. The previous
/// clipboard comes back afterwards, or when the dictation is cancelled.
final class ClipboardPromise: NSObject, NSPasteboardItemDataProvider {
    private var onPaste: (() -> String?)?
    private var saved: [NSPasteboardItem] = []
    private var owned = -1   // the clipboard's change count while the promise is on it
    /// Bumps on every arm: a restore meant for one dictation must not undo the next one's promise.
    private(set) var generation = 0

    var isArmed: Bool { owned == NSPasteboard.general.changeCount }

    func arm(_ onPaste: @escaping () -> String?) {
        generation += 1
        let pb = NSPasteboard.general
        saved = Paster.snapshot()
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.string])
        // Clipboard managers skip transient items, and so don't ask for the text (and end the dictation).
        for marker in Paster.transientTypes { item.setData(Data(), forType: marker) }
        pb.clearContents()
        pb.writeObjects([item])
        owned = pb.changeCount
        self.onPaste = onPaste
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        // Only a paste ends the dictation. Something else reading the clipboard (a clipboard tool, another
        // device's Universal Clipboard) gets nothing, and the promise stays for the real ⌘V.
        guard let onPaste, NSEvent.modifierFlags.contains(.command) else { return }
        self.onPaste = nil
        if let text = onPaste() { item.setString(text, forType: type) }
    }

    /// Puts the previous clipboard back, if the promise (or the text it became) is still there.
    /// `of` names the dictation it is for; a later one has armed a promise of its own.
    func restore(of gen: Int? = nil) {
        if let gen, gen != generation { return }
        onPaste = nil
        defer { owned = -1; saved = [] }
        guard isArmed else { return }
        NSPasteboard.general.clearContents()
        if !saved.isEmpty { NSPasteboard.general.writeObjects(saved) }
    }

    /// Forgets the promise, leaving the clipboard as it is.
    func drop() { onPaste = nil; owned = -1; saved = [] }
}
