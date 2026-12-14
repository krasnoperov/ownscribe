import AppKit
import AVFoundation
import Combine
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = Settings.shared
    @ObservedObject var status = AppStatus.shared
    @State private var micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var axOK = Paster.isTrusted(prompt: false)
    @State private var installed: Set<ModelID> = Set(ModelID.allCases.filter(ModelStore.isInstalled))
    @State private var removeError: String?
    @State private var more = false
    @State private var memory = AppStatus.memoryFootprint.bytes   // as shown: changes far less often than the bytes
    @State private var sizes: [ModelID: Int64] = [:]
    /// Permissions granted in System Settings should show up within a second.
    private let poll = Timer.publish(every: 1, tolerance: 0.3, on: .main, in: .common).autoconnect()
    /// Memory and models installed elsewhere (the CLI) can wait.
    private let slowPoll = Timer.publish(every: 5, tolerance: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            Label("Audio and text never leave this Mac. No telemetry, no account.", systemImage: "lock")
                .font(.caption).foregroundStyle(.secondary)
            if !micOK || !axOK { permissions.transition(Self.bannerFade) }

            VStack(spacing: 0) {
                row("Shortcut") {
                    Menu {
                        Picker("Shortcut", selection: $settings.trigger) {
                            ForEach(TriggerKey.allCases) { key in
                                Text(key.isChord || axOK ? key.title : "\(key.title) (needs Accessibility)").tag(key)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: { KeyCaps(trigger: settings.activeTrigger) }
                    .menuStyle(.button).buttonStyle(.plain).fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    row("Mode", divider: false) {
                        Picker("Mode", selection: $settings.mode) {
                            ForEach(DictationMode.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    Text(settings.hint + ". Esc cancels.").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.bottom, 12)
                }
                Divider().opacity(0.6)
                VStack(alignment: .leading, spacing: 6) {
                    row("Model", divider: false) {
                        // A menu of toggles: a checkmark on the current model, a second line telling them apart.
                        Menu {
                            ForEach(ModelID.allCases) { id in
                                Toggle(isOn: Binding(get: { settings.model == id }, set: { if $0 { settings.model = id } })) {
                                    Text(id.title)
                                    Text(id.tagline)
                                }
                            }
                        } label: { Text(settings.model.title) }
                        .fixedSize()
                    }
                    Text(settings.model.facts).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3, reservesSpace: true)   // same height for every model: nothing below jumps
                        .padding(.bottom, 12)
                }
                Divider().opacity(0.6)
                row("Sounds") { Toggle("Sounds", isOn: $settings.sounds).labelsHidden().toggleStyle(.switch).controlSize(.small) }
                row("Open at login", divider: false) {
                    Toggle("Open at login", isOn: $settings.launchAtLogin).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
            .overlay(alignment: .top) { Divider().opacity(0.6) }

            HStack {
                Button(more ? "Less" : "More…") { withAnimation(.easeOut(duration: 0.15)) { more.toggle() } }
                    .buttonStyle(.link).foregroundStyle(.secondary)
                    .animation(nil, value: more)   // swap the label at once, no cross-fade
                Spacer()
            }

            if more { advanced }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 22)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.easeInOut(duration: 0.2), value: micOK)   // banners slide in step with the window
        .animation(.easeInOut(duration: 0.2), value: axOK)
        // Assign only what changed, so an idle window does not redraw every tick.
        .onReceive(poll) { _ in
            let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            if mic != micOK { micOK = mic }
            let ax = Paster.isTrusted(prompt: false)
            if ax != axOK { axOK = ax }
        }
        .onReceive(slowPoll) { _ in
            refreshInstalled()
            let m = AppStatus.memoryFootprint.bytes
            if m != memory { memory = m }
        }
        .onAppear { refreshSizes() }
        .onChange(of: status.loading) { refreshInstalled() }   // a download started here has finished
        .onChange(of: installed) { refreshSizes() }
    }

    private func refreshInstalled() {
        let now = Set(ModelID.allCases.filter(ModelStore.isInstalled))
        if now != installed { installed = now }
    }

    private func refreshSizes() {
        sizes = Dictionary(uniqueKeysWithValues: ModelID.allCases.compactMap { id in ModelStore.diskSize(id).map { (id, $0) } })
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                .padding(-4)  // the icon has its own transparent margin: line its edge up with the rows
            VStack(alignment: .leading, spacing: 2) {
                Text("Ownscribe").font(.system(size: 15, weight: .semibold))
                if let loading = status.loading {
                    HStack(spacing: 6) {
                        if let f = status.fraction {
                            // The ring ignores .mini (16 pt): scale it to the spinner's 10 pt so the line does not shift.
                            ProgressView(value: f).progressViewStyle(.circular)
                                .scaleEffect(10 / 16).frame(width: 10, height: 10)
                        } else {
                            ProgressView().controlSize(.mini)
                        }
                        Text(loading).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.tail).help(loading)
                    }
                } else {
                    Text("\(settings.model.title) · ready · ≈\(memory) in memory").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    /// Shown only while something is missing.
    private var permissions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !axOK {
                banner("Dictation works now: press ⌘V to paste. To paste by itself and use any shortcut, allow Ownscribe in Accessibility.",
                       button: "Allow…", warning: false) { Permissions.requestAccessibility() }
            }
            if !micOK {
                banner("Allow the microphone.") {
                    AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { micOK = ok } }
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }
            }
        }
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Show the recording pill") { Toggle("", isOn: $settings.showPill).labelsHidden().toggleStyle(.switch).controlSize(.small) }
            if settings.showPill {
                row("Pill position") {
                    Picker("", selection: $settings.pillPosition) {
                        Text("Top").tag(PillPosition.top)
                        Text("Bottom").tag(PillPosition.bottom)
                        if settings.pillPosition == .moved { Text("Where dragged").tag(PillPosition.moved) }
                    }
                    .labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                }
            }
            row("Keep history on this Mac") { Toggle("", isOn: $settings.keepHistory).labelsHidden().toggleStyle(.switch).controlSize(.small) }
            if settings.mode != .hold || !settings.trigger.isChord {
                row("Tap is shorter than") {
                    HStack(spacing: 8) {
                        Slider(value: $settings.tapLength, in: 0.2...0.8, step: 0.05).frame(width: 120).controlSize(.small)
                        Text(String(format: "%.2f s", settings.tapLength)).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
            if settings.trigger == .fn {
                Text("So that 🌐 does not open the emoji picker: System Settings → Keyboard → “Press 🌐 key to” → “Do Nothing”.")
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(ModelID.allCases) { id in modelRow(id) }
            if let removeError { Text(removeError).font(.caption).foregroundStyle(.red).padding(.top, 6) }
        }
        .overlay(alignment: .top) { Divider().opacity(0.6) }
        .animation(.easeInOut(duration: 0.2), value: settings.mode)      // the tap row comes and goes
        .animation(.easeInOut(duration: 0.2), value: settings.trigger)
        .transition(.opacity)
    }

    private func modelRow(_ id: ModelID) -> some View {
        let active = settings.model == id
        let have = installed.contains(id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(id.title).fontWeight(.medium)
                Text(active ? "In use" : have ? "Downloaded" : "Not downloaded")
                    .font(.caption).foregroundStyle(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                Spacer()
                if !active {
                    if have {
                        Button("Delete") {
                            do { try ModelStore.remove(id); removeError = nil } catch { removeError = error.localizedDescription }
                            refreshInstalled()
                        }
                        .controlSize(.small)
                    }
                    Button(have ? "Use" : "Download") { settings.model = id }.controlSize(.small)
                }
            }
            Text("\(id.tagline) · \(sizes[id].map { "\($0.bytes) on disk" } ?? "\(ModelStore.downloadSize(id)) to download")")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Link(id.source, destination: id.sourceURL)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
    }

    private func row<C: View>(_ title: String, divider: Bool = true, @ViewBuilder content: () -> C) -> some View {
        HStack {
            Text(title)
            Spacer()
            content()
        }
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { if divider { Divider().opacity(0.6) } }
    }

    /// A missing permission. `warning: false` for one that only makes things nicer.
    private func banner(_ text: String, button: String = "Open Settings", warning: Bool = true, fix: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Circle().fill(warning ? Brand.coral : Color.secondary).frame(width: 6, height: 6)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(button, action: fix).controlSize(.small)
        }
        .padding(12)
        .background((warning ? Brand.coral : Color.secondary).opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .transition(Self.bannerFade)
    }

    /// A banner going away fades out before the rows below slide over it.
    private static let bannerFade = AnyTransition.asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.08)))
}

/// The shortcut drawn as keyboard keys.
struct KeyCaps: View {
    let trigger: TriggerKey
    private var keys: [String] {
        switch trigger {
        case .optionSpace: ["⌥", "Space"]
        case .rightOption: ["right ⌥"]
        case .rightCommand: ["right ⌘"]
        case .fn: ["fn"]
        }
    }
    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { k in
                Text(k).font(.system(size: 12))
                    .padding(.horizontal, k.count > 1 ? 12 : 8).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.background))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.08), radius: 0, y: 1)
            }
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

struct HistoryView: View {
    @ObservedObject var history = History.shared
    @State private var query = ""
    @State private var copied: UUID?

    private var filtered: [Entry] {
        query.isEmpty ? history.entries : history.entries.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if history.entries.isEmpty {
                ContentUnavailableView("Nothing yet", systemImage: "waveform",
                                       description: Text(Settings.shared.hint + "."))
            } else {
                List(filtered) { e in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(e.text).textSelection(.enabled)
                            Text("\(e.date.formatted(date: .abbreviated, time: .shortened)) · \(Int(e.seconds.rounded())) s")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(e.text, forType: .string)
                            copied = e.id
                        } label: {
                            Image(systemName: copied == e.id ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copy")
                    }
                    .padding(.vertical, 4)
                }
                .searchable(text: $query, placement: .toolbar, prompt: "Search")
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .toolbar {
            Button("Clear") { history.clear() }.disabled(history.entries.isEmpty)
        }
    }
}

/// Opens (or focuses) a regular window hosting a SwiftUI view.
@MainActor
final class WindowOpener {
    private var windows: [String: NSWindow] = [:]
    private var closing: [String: NSObjectProtocol] = [:]   // each window's close observer, removed when it closes

    /// `fitsContent`: the window takes the view's size and follows it with an animation, top edge fixed.
    func open<V: View>(_ id: String, title: String, fitsContent: Bool = false, @ViewBuilder content: () -> V) {
        NSApp.setActivationPolicy(.regular)
        if let w = windows[id] {
            w.makeKeyAndOrderFront(nil)
        } else {
            let w = fitsContent ? Self.fittingWindow(content()) : NSWindow(contentViewController: NSHostingController(rootView: content()))
            w.title = title
            if !fitsContent { w.styleMask.insert(.resizable) }
            w.isReleasedWhenClosed = false
            w.layoutIfNeeded()   // take the content's size first, so it is centred at that size
            w.center()
            closing[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let token = self.closing.removeValue(forKey: id) { NotificationCenter.default.removeObserver(token) }
                    self.windows[id] = nil
                    if self.windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
                }
            }
            windows[id] = w
            w.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
    }

    /// Left to Auto Layout, the window would snap to the new size and SwiftUI would then slide
    /// the content into it, so it jumps. Instead the content stays pinned to the top and the
    /// window follows its size with a short animation, top edge fixed.
    private static func fittingWindow<V: View>(_ content: V) -> NSWindow {
        weak var window: NSWindow?
        var first = CGSize.zero   // reported while the window is still being made
        let host = NSHostingController(rootView: FittingRoot(content: content) { size in
            if let window { window.fit(contentSize: size) } else { first = size }
        })
        host.sizingOptions = []
        let w = NSWindow(contentViewController: host)
        window = w
        w.fit(contentSize: first)
        return w
    }
}

private struct FittingRoot<Content: View>: View {
    let content: Content
    let resize: (CGSize) -> Void
    var body: some View {
        content
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { resize($0) }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }
}

private extension NSWindow {
    func fit(contentSize size: CGSize) {
        var f = frameRect(forContentRect: NSRect(origin: .zero, size: size))
        f.origin = NSPoint(x: frame.minX, y: frame.maxY - f.height)
        guard f != frame else { return }
        guard isVisible else { setFrame(f, display: false); return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().setFrame(f, display: true)
        }
    }
}
