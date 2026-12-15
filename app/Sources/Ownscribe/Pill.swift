import AppKit
import SwiftUI
import os

/// What the floating pill shows.
@MainActor
final class PillModel: ObservableObject {
    enum Mode: Equatable { case hidden, starting, recording, handsFree, working, done(String), copied(String), cancelled, message(String), hint(String), progress(String, Double?) }
    @Published var mode: Mode = .hidden
    @Published var levels: [Float] = []
    @Published var elapsed: TimeInterval = 0
    /// Hanging from the top edge; notch = the camera notch of that screen (width 0 if none) or the menu bar height.
    @Published var top = false
    @Published var notch = CGSize.zero
    /// The black island around the notch: only while recording, at the top of a screen with a notch.
    var island: Bool { top && notch.width > 0 && mode.isRecording }
    /// Set while the pill comes up: it shows its content at once, without the swap fade.
    var appearing = false
    /// The capsule is still tucked under the notch island it replaces; it drops into place from there.
    @Published var tucked = false
    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}
    /// Dragging the pill anywhere but its buttons moves it.
    var onDrag: (_ ended: Bool) -> Void = { _ in }
}

/// Drag the pill by its body; the buttons still take clicks.
struct DragsPill: ViewModifier {
    let model: PillModel
    func body(content: Content) -> some View {
        content.gesture(DragGesture(minimumDistance: 3)
            .onChanged { _ in model.onDrag(false) }
            .onEnded { _ in model.onDrag(true) })
    }
}

/// Accent colours. The UI itself follows the system light/dark appearance; coral marks recording.
enum Brand {
    static let coral = Color(red: 255 / 255, green: 111 / 255, blue: 89 / 255)

    enum MarkState { case idle, loading(Double?), recording, working }

    /// Menu bar mark: a small wave that ends in a text cursor, like the app icon. Always a template image,
    /// so it follows the menu bar's own colours: recording fills a rounded tile behind the mark (the way
    /// macOS marks an active item), loading dims the mark and draws progress under it, transcribing
    /// shows the tile with the wave flattened.
    static func menuBarImage(_ state: MarkState) -> NSImage {
        let size = NSSize(width: 25, height: 16)
        let img = NSImage(size: size, flipped: false) { _ in
            let ctx = NSGraphicsContext.current!
            func mark(heights: [CGFloat], alpha: CGFloat) {
                NSColor.black.withAlphaComponent(alpha).setFill()
                var x: CGFloat = 4
                for h in heights {
                    NSBezierPath(roundedRect: NSRect(x: x, y: 8 - h / 2, width: 1.2, height: h), xRadius: 0.6, yRadius: 0.6).fill()
                    x += 2.4
                }
                let cx = x + 1.5
                NSBezierPath(rect: NSRect(x: cx - 0.5, y: 2.5, width: 1, height: 11)).fill()
                NSBezierPath(rect: NSRect(x: cx - 2, y: 12.5, width: 4, height: 1)).fill()
                NSBezierPath(rect: NSRect(x: cx - 2, y: 2.5, width: 4, height: 1)).fill()
            }
            let wave: [CGFloat] = [3, 7, 12, 8, 4, 2]
            switch state {
            case .idle:
                mark(heights: wave, alpha: 1)
            case .loading(let fraction):
                mark(heights: wave, alpha: 0.4)
                if let fraction {
                    NSColor.black.withAlphaComponent(0.25).setFill()
                    NSBezierPath(roundedRect: NSRect(x: 4, y: 0, width: 17.5, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
                    NSColor.black.setFill()
                    NSBezierPath(roundedRect: NSRect(x: 4, y: 0, width: 17.5 * max(0.08, min(1, fraction)), height: 1.5),
                                 xRadius: 0.75, yRadius: 0.75).fill()
                }
            case .recording, .working:
                // A filled tile with the mark cut out of it.
                NSColor.black.setFill()
                NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 4, yRadius: 4).fill()
                ctx.compositingOperation = .destinationOut
                if case .working = state { mark(heights: [2, 2, 2, 2, 2, 2], alpha: 1) } else { mark(heights: wave, alpha: 1) }
                ctx.compositingOperation = .sourceOver
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

/// OWNSCRIBE_REDUCE_MOTION=1: behave as if Reduce Motion were on, to check that look without the system setting.
private let forceReduceMotion = ProcessInfo.processInfo.environment["OWNSCRIBE_REDUCE_MOTION"] == "1"

/// Reduce Motion, for AppKit animations: read when animating, so a change in Settings applies at once.
var reduceMotionNow: Bool { forceReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

/// Shown when the pill floats near the bottom, or hangs from the top edge.
struct PillRoot: View {
    @ObservedObject var model: PillModel
    var body: some View {
        // Only recording on a real notch gets the black island. Anywhere else a black block at the top edge
        // would just look like a fake notch, and text hanging below the notch looks like a growth on it:
        // results, notes and progress use the small capsule under the menu bar, as on a screen without one.
        if model.island { TopPillView(model: model) } else { PillView(model: model, compact: model.top) }
    }
}

/// Between states the old content fades out before the new fades in: no two texts on top of each other.
/// Only opacity, so it stays with Reduce Motion on: a dissolve is what Apple suggests in place of motion.
@MainActor
let pillSwap = AnyTransition.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.1).delay(0.05)),
                                        removal: .opacity.animation(.easeOut(duration: 0.05)))

/// The recording controls, split in two so the top pill can put them either side of the notch.
struct RecordingLead: View {
    @ObservedObject var model: PillModel
    let bars: Int
    var tallest: CGFloat = 19
    var body: some View {
        // One layout from the key press to the end: holding, hands-free and a microphone still
        // waking up all look the same, so nothing moves. Only the dot says which: it breathes
        // grey until sound arrives, then turns coral.
        let live = model.mode != .starting
        HStack(spacing: tallest < 19 ? 7 : 10) {
            RecordDot(live: live)
            Waveform(levels: live ? model.levels : [], count: bars, tallest: tallest)
        }
    }
}

struct RecordingTrail: View {
    @ObservedObject var model: PillModel
    var button: CGFloat = 20
    var body: some View {
        let live = model.mode != .starting
        HStack(spacing: button < 20 ? 6 : 10) {
            Text(timeString(live ? model.elapsed : 0)).monospacedDigit()
                .foregroundStyle(live ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            Button(action: model.onCancel) { Image(systemName: "xmark") }.accessibilityLabel("Cancel")
                .buttonStyle(PillButton(size: button)).help("Cancel (Esc)")
            Button(action: model.onStop) { Image(systemName: "stop.fill") }.accessibilityLabel("Stop and paste")
                .buttonStyle(PillButton(size: button)).help("Paste the text (Return)")
        }
    }

    private func timeString(_ t: TimeInterval) -> String {
        String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }
}

/// Everything after recording: transcribing, the result, notes and progress.
struct PillStatus: View {
    let mode: PillModel.Mode
    /// Longer notes wrap at this width instead of stretching the pill across the screen.
    var messageWidth: CGFloat = 300
    var body: some View {
        HStack(spacing: 10) {
            switch mode {
            case .working:
                ProgressView().controlSize(.mini)
                Text("Transcribing…").foregroundStyle(.secondary)
            case .done(let text):
                Image(systemName: "checkmark").foregroundStyle(.secondary)
                Text(text).lineLimit(1).truncationMode(.tail).frame(maxWidth: 320, alignment: .leading)
            case .copied(let text):
                // No Accessibility, so no paste: the text waits on the clipboard.
                Image(systemName: "doc.on.clipboard").foregroundStyle(.secondary)
                Text(text).lineLimit(1).truncationMode(.tail).frame(maxWidth: 220, alignment: .leading)
                Text("⌘V to paste").foregroundStyle(.secondary).fixedSize()
            case .hint(let text):
                Image(systemName: "keyboard").foregroundStyle(.secondary)
                WrapToWidth(maxWidth: messageWidth) { Text(text).lineLimit(3) }.padding(.vertical, 5)
            case .cancelled:
                Image(systemName: "xmark").foregroundStyle(.secondary)
                Text("Cancelled").foregroundStyle(.secondary)
            case .progress(let text, let fraction):
                if let fraction {
                    ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small)
                    Text("\(text) · \(Int(fraction * 100))%").monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text(text)
                }
            case .message(let text):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Brand.coral)
                WrapToWidth(maxWidth: messageWidth) { Text(text).lineLimit(3) }.padding(.vertical, 5)
            default:
                EmptyView()
            }
        }
    }
}

/// Its natural single-line size when that fits in `maxWidth`, else wrapped at `maxWidth`. Works under
/// `.fixedSize()`, where a plain `.frame(maxWidth:)` would lay the text out on one line and truncate it.
struct WrapToWidth: Layout {
    let maxWidth: CGFloat

    private func proposal(for child: LayoutSubview, _ p: ProposedViewSize) -> ProposedViewSize {
        let limit = min(maxWidth, p.width ?? .infinity)
        return child.sizeThatFits(.unspecified).width > limit ? ProposedViewSize(width: limit, height: nil) : .unspecified
    }

    func sizeThatFits(proposal p: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        return child.sizeThatFits(proposal(for: child, p))
    }

    func placeSubviews(in bounds: CGRect, proposal p: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: proposal(for: child, p))
    }
}

private extension PillModel.Mode {
    var isRecording: Bool {
        switch self { case .starting, .recording, .handsFree: true; default: false }
    }
}

/// The floating capsule near the bottom of the screen.
struct PillView: View {
    @ObservedObject var model: PillModel
    // The system value follows changes in Settings by itself; on macOS it cannot be overridden from outside.
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || forceReduceMotion }
    /// Smaller, for the top of a screen without a notch.
    var compact = false
    static let bars = 28
    static let shadowRoom: CGFloat = 24
    static let compactShadowRoom: CGFloat = 12
    static func height(_ compact: Bool) -> CGFloat { compact ? 26 : 34 }
    static func button(_ compact: Bool) -> CGFloat { compact ? 16 : 20 }

    var body: some View {
        HStack(spacing: 10) {
          Group {
            if model.mode.isRecording {
                RecordingLead(model: model, bars: compact ? 14 : Self.bars, tallest: compact ? 13 : 19)
                RecordingTrail(model: model, button: Self.button(compact))
            } else {
                PillStatus(mode: model.mode)
            }
          }
          .transition(model.appearing ? .identity : pillSwap)
        }
        .font(.system(size: compact ? 11.5 : 12.5, weight: .regular))
        .controlSize(compact ? .mini : .regular)
        .padding(.leading, compact ? 11 : 16)
        // Ending in a round button: the room above and below it, plus a little. Exactly concentric with the
        // capsule's end the button looks pressed into it; a circle against a curve wants slightly more air.
        .padding(.trailing, model.mode.isRecording ? (Self.height(compact) - Self.button(compact)) / 2 + (compact ? 2 : 3) : (compact ? 11 : 16))
        .frame(minHeight: Self.height(compact))
        .foregroundStyle(.primary.opacity(0.85))
        // Readable on any background: glass, a light inner hairline (lifts it off dark),
        // a dark outer hairline (edges it on white), and a wide soft shadow.
        .background(.thinMaterial, in: Capsule())
        .overlay(Capsule().inset(by: 0.5).strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
        .overlay(Capsule().strokeBorder(.black.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: compact ? 6 : 12, y: compact ? 3 : 8)
        .contentShape(Capsule())
        .modifier(DragsPill(model: model))
        // Reduce Motion: no drop from under the island, only the fade in.
        .offset(y: model.tucked && !reduceMotion ? -Self.compactShadowRoom : 0)
        .opacity(model.tucked ? 0 : 1)
        .padding(compact ? Self.compactShadowRoom : Self.shadowRoom)
        // Reduce Motion: the capsule takes its new size at once; the content still cross-fades (pillSwap).
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.mode)
        .fixedSize()
    }
}

/// Black, hanging from the top edge of the screen like the camera housing, while recording on a Mac
/// with a notch: the controls sit either side of the notch.
struct TopPillView: View {
    @ObservedObject var model: PillModel
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || forceReduceMotion }
    static let ear: CGFloat = 6       // concave corners where it meets the top edge
    static let side: CGFloat = 78     // each side of the notch, so the notch stays centred

    var body: some View {
        let notch = model.notch.width
        let bar = max(model.notch.height, 24)   // as tall as the notch
        HStack(spacing: 0) {
            RecordingLead(model: model, bars: 10, tallest: (bar * 0.5).rounded()).frame(width: Self.side, alignment: .leading)
            Color.clear.frame(width: notch)
            RecordingTrail(model: model, button: min(16, bar - 8)).frame(width: Self.side, alignment: .trailing)
        }
        .frame(height: bar)
        .font(.system(size: 11.5, weight: .regular))
        .controlSize(.mini)
        .padding(.horizontal, 10 + Self.ear)
        .foregroundStyle(.primary.opacity(0.9))
        .background(IslandShape(ear: Self.ear, radius: 9).fill(.black))
        .contentShape(Rectangle())
        .modifier(DragsPill(model: model))
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.mode)
        .fixedSize()
    }
}

/// Flat top with concave "ears", rounded bottom corners.
struct IslandShape: Shape {
    let ear: CGFloat
    let radius: CGFloat
    func path(in r: CGRect) -> Path {
        var p = Path()
        let rad = min(radius, (r.height - ear) / 2)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + ear, y: r.minY + ear), control: CGPoint(x: r.minX + ear, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + ear, y: r.maxY - rad))
        p.addQuadCurve(to: CGPoint(x: r.minX + ear + rad, y: r.maxY), control: CGPoint(x: r.minX + ear, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - ear - rad, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - ear, y: r.maxY - rad), control: CGPoint(x: r.maxX - ear, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - ear, y: r.minY + ear))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - ear, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// Grey and breathing while the microphone wakes up, coral once it hears.
struct RecordDot: View {
    let live: Bool
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || forceReduceMotion }

    var body: some View {
        Circle()
            .fill(live ? AnyShapeStyle(Brand.coral) : AnyShapeStyle(.secondary))
            .frame(width: 6, height: 6)
            .opacity(!live && dim ? 0.35 : 1)
            .animation(live || reduceMotion ? .default : .easeInOut(duration: 0.6).repeatForever(), value: dim)
            .onAppear { dim = true }
            .onChange(of: live) { _, isLive in if isLive { dim = false } }
    }
}

struct Waveform: View {
    let levels: [Float]
    let count: Int
    var tallest: CGFloat = 19
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || forceReduceMotion }
    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(0..<count, id: \.self) { i in
                let idx = levels.count - count + i
                let v = idx >= 0 ? CGFloat(levels[idx]) : 0
                Capsule().fill(.primary.opacity(0.55))
                    // Only the bar heights: a view-wide animation would also hurry the bars' position
                    // ahead of the rest of the pill while it resizes. Reduce Motion: the levels still show,
                    // each bar just steps to its height instead of gliding there.
                    .animation(reduceMotion ? nil : .linear(duration: 0.06)) { $0.frame(width: 1.5, height: 2 + v * (tallest - 2)) }
            }
        }
        .frame(height: tallest + 3)
    }
}

struct PillButton: ButtonStyle {
    var size: CGFloat = 20
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.475, weight: .semibold))
            .frame(width: size, height: size)
            .background(Circle().fill(.primary.opacity(configuration.isPressed ? 0.16 : 0.07)))
    }
}

/// A panel that may cover the menu bar: AppKit would otherwise push it below.
enum Log {
    static let pill = Logger(subsystem: "me.krasnoperov.ownscribe", category: "pill")
}

private final class EdgePanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The camera notch of a screen: its width (0 if there is none) and the height of the strip it sits in.
func notchSize(of screen: NSScreen) -> CGSize {
    if let fake = ProcessInfo.processInfo.environment["OWNSCRIBE_FAKE_NOTCH"] {   // "200x32": try the notch layout on any display
        let n = fake.split(separator: "x").compactMap { Double($0) }
        if n.count == 2 { return CGSize(width: n[0], height: n[1]) }
    }
    if screen.safeAreaInsets.top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
        return CGSize(width: r.minX - l.maxX, height: screen.safeAreaInsets.top)
    }
    return CGSize(width: 0, height: screen.frame.maxY - screen.visibleFrame.maxY)
}

/// Borderless, non-activating panel at the top or bottom centre of the active screen.
@MainActor
final class PillWindow {
    let model = PillModel()
    /// Set by --demo-pill: the position to use, ignoring (and not touching) the user's settings.
    var demoPosition: PillPosition?
    private var drag: (mouse: NSPoint, origin: NSPoint)?
    private var panel: NSPanel
    private var checkWork: DispatchWorkItem?
    private var timer: Timer?
    private var hideWork: DispatchWorkItem?
    private var shrinkWork: DispatchWorkItem?

    init() {
        panel = PillWindow.makePanel()
        attach()
        // A display plugged in or out, or its resolution changed: a long hands-free pill follows.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return }
                self.layout()
            }
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = EdgePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false   // the capsule draws its own soft shadow
        panel.level = .statusBar   // above the menu bar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        return panel
    }

    private func attach() {
        let host = NSHostingView(rootView: PillRoot(model: model))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        model.onDrag = { [weak self] ended in self?.dragged(ended: ended) }
    }

    /// Whether the window server really has the pill on screen, not only whether AppKit thinks so.
    private var onScreen: Bool {
        guard panel.windowNumber > 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(panel.windowNumber)) as? [[String: Any]],
              let mine = info.first(where: { ($0[kCGWindowNumber as String] as? Int) == panel.windowNumber })
        else { return false }
        return mine[kCGWindowIsOnscreen as String] as? Bool ?? false
    }

    /// After a long run the panel has been seen to stop reaching the screen (ordered front, yet never drawn)
    /// until the app restarted. A moment after showing, check; if it isn't there, log it and build a new panel.
    private func checkShown() {
        checkWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model.mode != .hidden, self.drag == nil, !self.onScreen else { return }
            let old = self.panel
            Log.pill.error("pill not on screen: visible \(old.isVisible), frame \(NSStringFromRect(old.frame)), window \(old.windowNumber), occlusion \(old.occlusionState.rawValue), screen \(old.screen.map { NSStringFromRect($0.frame) } ?? "none"), on active space \(old.isOnActiveSpace); rebuilding")
            old.orderOut(nil)
            old.contentView = nil
            self.panel = PillWindow.makePanel()
            self.attach()
            self.layout()
            self.panel.orderFrontRegardless()
        }
        checkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Follow the pointer; on release remember the spot (as fractions of the screen) and restyle there.
    private func dragged(ended: Bool) {
        let mouse = NSEvent.mouseLocation
        if drag == nil { shrinkWork?.cancel(); drag = (mouse, panel.frame.origin) }
        guard let start = drag else { return }
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
        guard ended else { return }
        drag = nil
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let f = screen.frame
        Settings.shared.pillPlace = CGPoint(x: (panel.frame.midX - f.minX) / f.width, y: (panel.frame.midY - f.minY) / f.height)
        Settings.shared.pillPosition = .moved
        layout(on: screen)
    }

    func show(_ mode: PillModel.Mode, autoHide: TimeInterval? = nil, levels: (() -> [Float])? = nil, started: Date? = nil) {
        hideWork?.cancel()
        timer?.invalidate()
        if let levels {
            // Publish only what changed: levels come with each ~64 ms audio buffer, the time once a second,
            // and every publish has SwiftUI look the whole pill over again.
            var first = true
            let tick = { [weak self] in
                guard let self, first || panel.isVisible else { return }   // the pill is turned off in Settings
                defer { first = false }
                let fresh = levels()
                if first || fresh != model.levels { model.levels = fresh }
                guard let started else { return }
                let now = Date().timeIntervalSince(started)
                guard first || Int(now) != Int(model.elapsed) else { return }
                let before = Int(model.elapsed) >= 600
                model.elapsed = now
                if before != (Int(model.elapsed) >= 600), panel.isVisible { layout() }  // 10:00 is a digit wider
            }
            tick()   // fresh levels and time from the first frame, not the last session's
            timer = Timer.every(1.0 / 30) { tick() }
            timer?.tolerance = 0.005
        }
        // Recording around the notch has ended: the island goes back into the notch while the capsule
        // drops out from under it, instead of one swapping for the other.
        let leavingIsland = panel.isVisible && model.island && !(model.top && model.notch.width > 0 && mode.isRecording)
        let island = leavingIsland ? image() : nil
        let islandFrame = panel.frame
        model.appearing = !panel.isVisible || leavingIsland
        if leavingIsland { model.tucked = true }
        if model.appearing {
            // Show the final shape at once instead of growing out of the empty capsule.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { model.mode = mode }
        } else {
            model.mode = mode
        }
        guard Settings.shared.showPill || mode.isAlert || demoPosition != nil else { panel.orderOut(nil); return }
        layout()
        panel.orderFrontRegardless()
        checkShown()
        if leavingIsland {
            if let island { retract(island, from: islandFrame) }
            DispatchQueue.main.async { [weak self] in
                withAnimation(.easeOut(duration: 0.28)) { self?.model.tucked = false }
            }
        }
        if let autoHide {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHide, execute: work)
        }
    }

    /// The pill as currently drawn.
    private func image() -> NSImage? {
        guard let view = panel.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let img = NSImage(size: view.bounds.size)
        img.addRepresentation(rep)
        return img
    }

    /// A picture of the island, in a window of its own, that narrows into the notch and fades.
    private func retract(_ island: NSImage, from frame: NSRect) {
        let ghost = EdgePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        ghost.isOpaque = false
        ghost.backgroundColor = .clear
        ghost.hasShadow = true
        ghost.level = panel.level
        ghost.collectionBehavior = panel.collectionBehavior
        ghost.ignoresMouseEvents = true
        ghost.isReleasedWhenClosed = false
        let view = NSImageView(image: island)
        view.imageScaling = .scaleAxesIndependently
        ghost.contentView = view
        ghost.setFrame(frame, display: false)
        ghost.orderFrontRegardless()
        let w = max(model.notch.width, 40)
        let still = reduceMotionNow   // Reduce Motion: the island just fades where it is
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            if !still {
                ghost.animator().setFrame(NSRect(x: frame.midX - w / 2, y: frame.minY, width: w, height: frame.height), display: true)
            }
            ghost.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { ghost.orderOut(nil) } })
    }

    /// For --demo-pill --snapshot: the pill as drawn, and where it sits on its screen.
    func snapshot(to url: URL) {
        guard let rep = image()?.representations.first as? NSBitmapImageRep else { return }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        let s = panel.screen?.frame ?? .zero
        print("pill \(panel.frame) on screen \(s), notch \(model.notch)")
    }

    func hide() {
        timer?.invalidate()
        shrinkWork?.cancel()
        model.tucked = false
        checkWork?.cancel()
        drag = nil   // a drag cut short by hiding must not keep the next pill from being placed
        model.mode = .hidden
        panel.orderOut(nil)
    }

    private func layout(on chosen: NSScreen? = nil) {
        shrinkWork?.cancel()
        guard drag == nil else { return }
        let mouse = NSEvent.mouseLocation
        // While shown, stay on the same screen; a new pill goes where the pointer is.
        let screen = chosen ?? (panel.isVisible ? panel.screen : nil) ?? NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return }   // no display attached (a closed laptop, say)
        var position = demoPosition ?? Settings.shared.pillPosition
        let place = Settings.shared.pillPlace
        if position == .moved && place == nil { position = .top }
        // Moved: the small capsule, wherever it was put. Top: around the notch, or under the menu bar.
        let top = position != .bottom
        let notch = position == .top ? notchSize(of: screen) : .zero
        if model.top != top || model.notch != notch {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { model.top = top; model.notch = notch }
        }
        let island = model.island
        panel.hasShadow = island   // the black island gets the system's tight shadow; the capsule draws its own
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? CGSize(width: 240, height: 38)
        let width = max(size.width, 120)
        // Under the menu bar: the capsule's top edge 6 pt below it (the panel adds room for the shadow).
        let underMenuBar = screen.visibleFrame.maxY - 6 + PillView.compactShadowRoom - size.height
        let target = island
            ? NSRect(x: screen.frame.midX - width / 2, y: screen.frame.maxY - size.height, width: width, height: size.height)
            : position == .moved ? movedFrame(place!, size: CGSize(width: width, height: size.height), on: screen)
            : top ? NSRect(x: screen.frame.midX - width / 2, y: underMenuBar, width: width, height: size.height)
            : NSRect(x: screen.visibleFrame.midX - width / 2, y: screen.visibleFrame.minY + 48, width: width, height: size.height)
        // The capsule eases to its new width inside the panel (centred). When it gets narrower,
        // keep the panel wide until it has, or the panel's edges would clip it.
        // With Reduce Motion it jumps to its width, so the panel can too.
        if panel.isVisible, !reduceMotionNow, panel.frame.width > width, abs(panel.frame.midX - target.midX) < 1 {
            panel.setFrame(target.insetBy(dx: (width - panel.frame.width) / 2, dy: 0), display: true)
            let work = DispatchWorkItem { [weak self] in self?.panel.setFrame(target, display: true) }
            shrinkWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
        } else {
            panel.setFrame(target, display: true)
        }
    }
}

/// The panel centred on the remembered spot, kept inside the screen's usable area.
@MainActor
private func movedFrame(_ place: CGPoint, size: CGSize, on screen: NSScreen) -> NSRect {
    let f = screen.frame, v = screen.visibleFrame
    let x = min(max(f.minX + place.x * f.width - size.width / 2, v.minX), v.maxX - size.width)
    let y = min(max(f.minY + place.y * f.height - size.height / 2, v.minY), v.maxY - size.height + PillView.compactShadowRoom)
    return NSRect(x: x, y: y, width: size.width, height: size.height)
}

private extension PillModel.Mode {
    var isAlert: Bool {
        switch self { case .message, .hint, .progress: true; default: false }
    }
}
