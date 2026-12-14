import Foundation
import ServiceManagement
import SwiftUI

/// How the trigger behaves.
enum DictationMode: String, CaseIterable, Identifiable {
    case hold, toggle, auto
    var id: String { rawValue }
    var title: String {
        switch self { case .hold: "Hold"; case .toggle: "Toggle"; case .auto: "Auto" }
    }
}

enum PillPosition: String { case top, bottom, moved }

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    @Published var trigger: TriggerKey { didSet { d.set(trigger.rawValue, forKey: "trigger") } }
    @Published var mode: DictationMode { didSet { d.set(mode.rawValue, forKey: "mode") } }
    /// A press shorter than this counts as a tap.
    @Published var tapLength: Double { didSet { d.set(tapLength, forKey: "tapLength") } }
    /// Core Audio UID of the chosen microphone; nil = the system's default input.
    @Published var micUID: String? { didSet { d.set(micUID, forKey: "micUID") } }
    @Published var model: ModelID { didSet { d.set(model.rawValue, forKey: "model") } }
    @Published var sounds: Bool { didSet { d.set(sounds, forKey: "sounds") } }
    @Published var showPill: Bool { didSet { d.set(showPill, forKey: "showPill") } }
    /// Where the pill shows: at the top (around the camera notch, if any), near the bottom, or where it was dragged.
    @Published var pillPosition: PillPosition { didSet { d.set(pillPosition.rawValue, forKey: "pillPosition") } }
    /// The dragged pill's centre, as fractions of its screen (x from the left, y from the bottom).
    @Published var pillPlace: CGPoint? {
        didSet { d.set(pillPlace.map { [$0.x, $0.y] }, forKey: "pillPlace") }
    }
    @Published var keepHistory: Bool { didSet { d.set(keepHistory, forKey: "keepHistory") } }
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("login item: \(error)")
                // Show what is true: the switch goes back (didSet stops here, the states now agree).
                DispatchQueue.main.async { self.launchAtLogin = SMAppService.mainApp.status == .enabled }
            }
        }
    }

    private init() {
        d.register(defaults: ["trigger": TriggerKey.optionSpace.rawValue, "mode": DictationMode.auto.rawValue, "tapLength": 0.35, "sounds": true, "showPill": true, "pillPosition": PillPosition.top.rawValue, "keepHistory": true])
        trigger = TriggerKey(rawValue: d.string(forKey: "trigger") ?? "") ?? .optionSpace
        mode = DictationMode(rawValue: d.string(forKey: "mode") ?? "") ?? .auto
        tapLength = d.double(forKey: "tapLength")
        micUID = d.string(forKey: "micUID")
        model = ModelID(rawValue: d.string(forKey: "model") ?? "") ?? .parakeet
        sounds = d.bool(forKey: "sounds")
        showPill = d.bool(forKey: "showPill")
        pillPosition = PillPosition(rawValue: d.string(forKey: "pillPosition") ?? "") ?? .top
        pillPlace = (d.array(forKey: "pillPlace") as? [Double]).flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        keepHistory = d.bool(forKey: "keepHistory")
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

extension Settings {
    /// The shortcut in use: one made of a modifier alone needs Accessibility, ⌥ Space works without.
    var activeTrigger: TriggerKey { AppStatus.shared.autoPaste ? trigger : .optionSpace }

    /// One line that says how to dictate with the current key and mode.
    var hint: String { hint(for: activeTrigger) }

    func hint(for key: TriggerKey) -> String {
        let k = key.symbol
        return switch (mode, key.isChord) {
        case (.hold, _): "Hold \(k) and speak, release to paste"
        case (.toggle, true): "Press \(k) to start, again or Return to paste"
        case (.toggle, false): "Double-tap \(k) to start, tap again or Return to paste"
        case (.auto, true): "Hold \(k) to talk; a quick tap keeps listening"
        case (.auto, false): "Hold \(k) to talk; double-tap keeps listening"
        }
    }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

/// What the model is doing, for the menu and Settings (the pill stays quiet while loading).
@MainActor
final class AppStatus: ObservableObject {
    static let shared = AppStatus()
    /// nil once the model is ready.
    @Published var loading: String?
    @Published var fraction: Double?
    /// The keyboard tap is running (Accessibility is on): text is pasted by itself, and any shortcut
    /// can start dictation. Set by the app only, as it switches between the tap and the hot key.
    @Published var autoPaste = false

    /// What this app takes in memory now, as Activity Monitor counts it. The model's weights sit mostly
    /// with the Neural Engine and Core ML, so they are only partly in this number.
    static var memoryFootprint: Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }
}

extension Int64 {
    var bytes: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}

/// Saved in history.json: a field added later must be optional, or older files won't decode.
struct Entry: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var text: String
    var seconds: Double
}

/// Transcription history, kept locally in ~/Library/Application Support/Ownscribe/history.json.
@MainActor
final class History: ObservableObject {
    static let shared = History()
    @Published private(set) var entries: [Entry] = []
    private let url: URL = {
        let dir = AppPaths.root
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }()

    /// The file could not be read: it is set aside, and nothing is written over it.
    private var unreadable = false

    private init() {
        guard let data = try? Data(contentsOf: url) else { return }
        do {
            entries = try JSONDecoder().decode([Entry].self, from: data)
        } catch {
            // A damaged file, or one from a newer version: keep it for the user rather than save over it.
            unreadable = true
            let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            if (try? FileManager.default.moveItem(at: url, to: aside)) != nil { unreadable = false }
            NSLog("history: could not read \(url.path), set aside: \(error)")
        }
    }

    func add(_ text: String, seconds: Double) {
        guard Settings.shared.keepHistory else { return }
        entries.insert(Entry(date: Date(), text: text, seconds: seconds), at: 0)
        if entries.count > 500 { entries.removeLast(entries.count - 500) }
        save()
    }

    func clear() { entries = []; save() }

    private func save() {
        guard !unreadable else { return }
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: url, options: .atomic) }
    }
}

/// ~/Library/Application Support/Ownscribe: models, history.
enum AppPaths {
    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Ownscribe", isDirectory: true)

    /// The app used to be called Glagol: move its data over once, so the model is not fetched again.
    static func migrate() {
        let fm = FileManager.default
        let old = root.deletingLastPathComponent().appendingPathComponent("Glagol", isDirectory: true)
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: root.path) else { return }
        try? fm.moveItem(at: old, to: root)
    }
}

/// First steps, told once each in the pill: how to start, and, without Accessibility, how to paste.
@MainActor
enum Onboarding {
    private static let d = UserDefaults.standard
    /// Someone has dictated at least once: they know the shortcut.
    static var done: Bool { d.bool(forKey: "dictatedOnce") }
    static func dictated() { d.set(true, forKey: "dictatedOnce") }
    /// True the first time only: the long "press ⌘V" note, after that a short one.
    static func showPasteHint() -> Bool {
        defer { d.set(true, forKey: "pasteHintShown") }
        return !d.bool(forKey: "pasteHintShown")
    }
}
