import AppKit

/// The menu bar item and its menu. Shows what it is given (`look`), and passes the user's choices on:
/// settings changed here go straight to `Settings`, everything else to the callbacks. Main thread.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    enum Look: Equatable {
        case loading(String, Double?)
        case failed(String)
        case recording
        case working
        case ready(String)   // the shortcut
    }

    var look: () -> Look = { .loading("Loading the model…", nil) }
    var onRetry: () -> Void = {}
    var onAllowPaste: () -> Void = {}
    var onSettings: () -> Void = {}
    var onHistory: () -> Void = {}

    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var isOpen = false

    func install() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        item.menu = menu
        refresh()
    }

    /// The icon, and an open menu's status line. A closed menu is filled when it opens: filling it on every
    /// key press would walk Core Audio's devices inside the keyboard tap. An open one changes only its
    /// status, in place: a switch or segment rebuilt under the pointer would vanish mid-click.
    func refresh() {
        guard let item else { return }
        let look = look()
        let (image, spoken): (NSImage?, String) = switch look {
        case .failed: (NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Ownscribe"), "Ownscribe: the model failed to load")
        case .loading(_, let f): (Brand.menuBarImage(.loading(f)), "Ownscribe: loading")
        case .recording: (Brand.menuBarImage(.recording), "Ownscribe: recording")
        case .working: (Brand.menuBarImage(.working), "Ownscribe: transcribing")
        case .ready: (Brand.menuBarImage(.idle), "Ownscribe")
        }
        item.button?.image = image
        item.button?.contentTintColor = nil
        item.button?.setAccessibilityLabel(spoken)
        if isOpen, let view = menu.items.first?.view as? MenuRows.HeaderView {
            let (status, dot) = Self.status(look)
            view.update(status: status, dot: dot)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { fill() }
    func menuWillOpen(_ menu: NSMenu) { isOpen = true }
    func menuDidClose(_ menu: NSMenu) { isOpen = false }

    private static func status(_ look: Look) -> (String, NSColor) {
        switch look {
        case .failed(let message): ("Error: \(message)", .systemOrange)
        case .loading(let text, _): (text, .systemYellow)
        case .recording: ("Recording", .controlAccentColor)
        case .working: ("Transcribing", .controlAccentColor)
        case .ready(let key): ("Ready · \(key)", .systemGreen)
        }
    }

    private func fill() {
        menu.removeAllItems()
        let settings = Settings.shared
        let look = look()
        let (status, dot) = Self.status(look)
        // Loading reports changing steps and percentages: keep the row's height the same throughout.
        if case .loading = look {
            menu.addItem(MenuRows.header(status: status, dot: dot, twoLines: true))
        } else {
            menu.addItem(MenuRows.header(status: status, dot: dot))
        }
        if case .failed = look { menu.addItem(action("Try Again", #selector(retry))) }

        // Microphone, inline: the system's default, or one chosen for Ownscribe only.
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Microphone"))
        let devices = Microphones.all()
        let system = Microphones.systemDefault
        let auto = action(system.map { "System Default · \($0.name)" } ?? "System Default", #selector(pickMic(_:)))
        auto.image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
        auto.state = settings.micUID == nil ? .on : .off
        menu.addItem(auto)
        for d in devices {
            let it = action(d.name, #selector(pickMic(_:)))
            it.image = MenuRows.micSymbol(d.name)
            it.representedObject = d.uid
            it.state = settings.micUID == d.uid ? .on : .off
            menu.addItem(it)
        }
        if let uid = settings.micUID, !devices.contains(where: { $0.uid == uid }) {
            let gone = NSMenuItem(title: "Chosen microphone not connected: using the default", action: nil, keyEquivalent: "")
            gone.isEnabled = false
            menu.addItem(gone)
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Mode"))
        menu.addItem(MenuRows.segments(DictationMode.allCases.map(\.title),
                                       selected: DictationMode.allCases.firstIndex(of: settings.mode) ?? 0,
                                       target: self, action: #selector(modeSegment(_:))))
        menu.addItem(MenuRows.toggle("Sounds", on: settings.sounds, target: self, action: #selector(soundsSwitch(_:))))

        menu.addItem(.separator())
        let copy = action("Copy Last Transcript", #selector(copyLast), "c")
        copy.isEnabled = History.shared.entries.first != nil
        menu.addItem(copy)
        if !AppStatus.shared.autoPaste {
            // Not an error: dictation works, the text waits for ⌘V. This makes it paste by itself.
            menu.addItem(action("Paste Automatically…", #selector(allowPaste)))
        }
        menu.addItem(action("History…", #selector(history), "y"))
        menu.addItem(action("Settings…", #selector(settingsWindow), ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Ownscribe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func action(_ title: String, _ selector: Selector, _ key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        it.target = self
        return it
    }

    @objc private func pickMic(_ sender: NSMenuItem) { Settings.shared.micUID = sender.representedObject as? String }
    @objc private func modeSegment(_ sender: NSSegmentedControl) { Settings.shared.mode = DictationMode.allCases[sender.selectedSegment] }
    @objc private func soundsSwitch(_ sender: NSSwitch) { Settings.shared.sounds = sender.state == .on }
    @objc private func copyLast() {
        guard let text = History.shared.entries.first?.text else { return }
        Paster.copy(text)
    }
    @objc private func retry() { onRetry() }
    @objc private func allowPaste() { onAllowPaste() }
    @objc private func history() { onHistory() }
    @objc private func settingsWindow() { onSettings() }

    /// The app's own menu bar, for when Settings or History is in front: without it ⌘C, ⌘V, ⌘A and ⌘W
    /// would do nothing in their fields.
    static func mainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
        }
        func it(_ title: String, _ action: String, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: Selector(action), keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        add("Ownscribe", [it("Hide Ownscribe", "hide:", "h"), .separator(), it("Quit Ownscribe", "terminate:", "q")])
        add("Edit", [it("Undo", "undo:", "z"), it("Redo", "redo:", "z", [.command, .shift]), .separator(),
                     it("Cut", "cut:", "x"), it("Copy", "copy:", "c"), it("Paste", "paste:", "v"), it("Select All", "selectAll:", "a")])
        add("Window", [it("Minimize", "performMiniaturize:", "m"), it("Close", "performClose:", "w")])
        return main
    }
}
