import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import CoreML
import SwiftUI

let env = ProcessInfo.processInfo.environment
let args = CommandLine.arguments
AppPaths.migrate()

func makeInstaller() throws -> ModelInstaller {
    let recipes = env["OWNSCRIBE_RECIPES"].map { URL(fileURLWithPath: $0) }
        ?? Bundle.main.resourceURL!.appendingPathComponent("Recipes")
    return try ModelInstaller(recipeDir: recipes.appendingPathComponent("gigaam-v4-rnnt"))
}

func modelDirectory() throws -> URL {
    if let dir = env["OWNSCRIBE_MODELS"] { return URL(fileURLWithPath: dir) }
    return try makeInstaller().installDir
}

// CLI: Ownscribe --install-model [--source DIR]   (DIR = folder with the official files, skips the download)
if args.contains("--install-model") {
    let source = args.firstIndex(of: "--source").map { URL(fileURLWithPath: args[$0 + 1]) }
    let installer = try makeInstaller()
    let t = Date()
    var last = ""
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    Task {
        do {
            try await installer.install(sourceDir: source) { what, f in
                let line = f.map { "\(what) \(Int($0 * 100))%" } ?? what
                if line != last { last = line; print(line) }
            }
        } catch { failure = error }
        done.signal()
    }
    done.wait()
    if let failure { print("error: \(failure.localizedDescription)"); exit(1) }
    print(String(format: "installed to %@ in %.1fs", installer.installDir.path, Date().timeIntervalSince(t)))
    exit(0)
}

func runBlocking<T>(_ work: @escaping () async throws -> T) throws -> T {
    var result: Result<T, Error>!
    let done = DispatchSemaphore(value: 0)
    Task.detached { do { result = .success(try await work()) } catch { result = .failure(error) }; done.signal() }
    done.wait()
    return try result.get()
}

// CLI: Ownscribe --transcribe a.wav b.wav ...   [--model gigaam|parakeet] [--units ane|gpu|cpu]
if let i = args.firstIndex(of: "--transcribe") {
    var units = MLComputeUnits.cpuAndNeuralEngine
    if let u = args.firstIndex(of: "--units"), u + 1 < args.count {
        units = ["gpu": .cpuAndGPU, "cpu": .cpuOnly][args[u + 1]] ?? .cpuAndNeuralEngine
    }
    let files = args[(i + 1)...].prefix { !$0.hasPrefix("--") }
    var t = Date()
    let model = args.firstIndex(of: "--model").flatMap { ModelID(rawValue: args[$0 + 1]) } ?? .parakeet
    let tr: SpeechEngine = model == .gigaam
        ? try Transcriber(modelDir: try modelDirectory(), computeUnits: units)
        : try runBlocking { try await ParakeetEngine.load { what, _ in print(what) } }
    print(String(format: "load %.2fs", Date().timeIntervalSince(t)))
    for f in files {
        let audio = try loadAudioFile(URL(fileURLWithPath: f))
        t = Date()
        let text = try tr.transcribe(audio)
        print(String(format: "%@ %.1fs audio -> %.0f ms\n  %@", (f as NSString).lastPathComponent,
                     Double(audio.count) / 16000, Date().timeIntervalSince(t) * 1000, text))
    }
    exit(0)
}

// Demo: Ownscribe --demo-pill [recording|working|done|cancelled|message|finish] [--bottom] [--snapshot FILE.png]
// Shows the pill with a made-up voice, for screenshots and videos, and quits after 30 s.
if let i = args.firstIndex(of: "--demo-pill") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let pill = PillWindow()
    let what = i + 1 < args.count ? args[i + 1] : "recording"
    pill.demoPosition = args.contains("--bottom") ? .bottom : .top
    var levels = [Float](repeating: 0, count: 64)
    var phase = 0.0
    func voice() -> [Float] {
        phase += 1
        let syllable = max(0, sin(phase * 0.55)) * (0.55 + 0.45 * sin(phase * 0.07))
        levels.removeFirst()
        levels.append(Float(min(1, syllable * Double.random(in: 0.7...1.0))))
        return levels
    }
    switch what {
    case "working": pill.show(.working)
    case "done": pill.show(.done("Let's meet by the fountain at six."))
    case "cancelled": pill.show(.cancelled)
    case "message": pill.show(.message("The microphone didn’t start. Check it in the menu bar under Microphone."))
    case "copied": pill.show(.copied("Let's meet by the fountain at six."))
    case "hint": pill.show(.hint(Settings.shared.hint))
    case "finish":   // recording, then the hand-over to the result, over and over
        func cycle() {
            pill.show(.recording, levels: voice, started: Date())
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { pill.show(.working) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { pill.show(.done("Let's meet by the fountain at six.")) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { pill.hide() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.6) { cycle() }
        }
        cycle()
    default: pill.show(.recording, levels: voice, started: Date().addingTimeInterval(-7))
    }
    if let o = args.firstIndex(of: "--snapshot"), o + 1 < args.count {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            pill.snapshot(to: URL(fileURLWithPath: args[o + 1]))
            exit(0)
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(0) }
    app.run()
}

/// Timing rules for the trigger key.
enum Timing {
    static let doubleTapWindow = 0.35 // second press must come this soon after the first release
    static let tail = 0.20            // keep recording after release so the last word is not clipped
    static let chunk = 25.0           // in long sessions, recognise finished pieces of about this length
    static let maxSession = 20 * 60.0
    static let recognitionLimit = 20.0  // far longer than recognising a 25 s piece ever takes
    static let pasteLimit = 4.0         // a paste waits on the main thread, the keyboard with it
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum Phase { case loading, idle, holding, maybeTap, handsFree, finishing, processing }

    private var status: NSStatusItem!
    private let recorder = Recorder()
    private let keys = KeyTap()
    private let hotKey = HotKey()        // ⌥ Space until Accessibility is on
    private let pill = PillWindow()
    private let windows = WindowOpener()
    /// Recognition, one piece at a time. Replaced if a recognition never comes back (see `recognitionStuck`).
    private var asr = DispatchQueue(label: "ownscribe.asr", qos: .userInitiated)
    private var lastSound = Date()   // when the recording last grew: a microphone can go quiet without an error
    private var lastCount = 0
    private var engine: SpeechEngine?
    private var loadTask: Task<Void, Never>?
    private var bag = Set<AnyCancellable>()

    private var phase = Phase.loading { didSet { refreshIcon(); syncHotKeys() } }
    private var pressedAt = Date()
    private var startedAt = Date()
    private var trigger = Trigger()
    private var session = 0               // bumps on every start/cancel so stale callbacks are dropped
    private var consumed = 0              // samples already sent to background recognition
    private var partials: [Int: [String]] = [:]   // per session; behind `results`
    private let promise = ClipboardPromise()      // ⌘V without Accessibility
    private var job: (all: [Float], seconds: Double)?   // the recording being transcribed
    private let results = NSLock()
    private var finished: [Int: Result<String, Error>] = [:]   // per session; behind `results`
    private var chunkTimer: Timer?
    private var keyWatch: Timer?
    private var menuOpen = false
    private var missedChecks = 0
    private var loadError: String?
    private var loadingText = "Loading the model…"
    private var micLive = false
    private var announced = false
    private var waitedForModel = false    // the shortcut was pressed before the model was ready

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.mainMenu = Self.mainMenu()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refreshIcon()
        rebuildMenu()

        pill.model.onStop = { [weak self] in self?.finish() }
        pill.model.onCancel = { [weak self] in self?.cancel() }

        keys.trigger = Settings.shared.trigger
        keys.handler = { [weak self] e in self?.handle(e) ?? false }
        hotKey.handler = keys.handler
        Settings.shared.$trigger.sink { [weak self] in self?.keys.trigger = $0; self?.rebuildMenu() }.store(in: &bag)
        Settings.shared.$mode.sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &bag)
        History.shared.$entries.sink { [weak self] _ in DispatchQueue.main.async { self?.rebuildMenu() } }.store(in: &bag)

        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        // The microphone could not be brought back (see Recorder) or the Mac is going to sleep:
        // end the recording with what we have rather than leave it running silently.
        recorder.onLost = { [weak self] in self?.finish() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.finish()
        }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.finish()
        }
        // Dictation works from the first launch: ⌥ Space needs no permission, and without Accessibility
        // the text waits on the clipboard. Accessibility is asked for once it is worth something.
        if !(Paster.isTrusted(prompt: false) && keys.start()) {
            hotKey.start()
        }
        AppStatus.shared.autoPaste = keys.isRunning
        Permissions.watchAccessibility { [weak self] on in
            guard let self else { return }
            if on && !self.keys.isRunning { self.accessibilityGranted() }
            if !on && self.keys.isRunning { self.accessibilityRevoked() }
        }
        if !Onboarding.done {
            pill.show(.hint("Getting ready…"), autoHide: 4)
        }

        Settings.shared.$model.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.reloadModel() }
        }.store(in: &bag)
    }

    /// Load (installing first if needed) the model chosen in Settings. Re-run when the choice changes.
    private func reloadModel() {
        // A model chosen mid-dictation: drop the dictation rather than leave the microphone running.
        if phase != .idle && phase != .loading { cancel(silent: true) }
        loadTask?.cancel()
        engine = nil
        loadError = nil
        if phase != .loading { phase = .loading }
        let id = Settings.shared.model
        loadingText = "Loading \(id.title)…"
        AppStatus.shared.loading = loadingText
        AppStatus.shared.fraction = nil
        waitedForModel = false
        let began = Date()
        rebuildMenu()
        loadTask = Task { @MainActor in
            do {
                // Progress goes to the menu and Settings, not the pill: loading is usually a second,
                // and a pill nobody asked for looks stuck.
                let engine = try await ModelStore.load(id) { what, f in
                    DispatchQueue.main.async {
                        guard Settings.shared.model == id else { return }
                        // A download reports every few kilobytes: act only when the visible percent changes.
                        let text = f.map { "\(what) · \(Int($0 * 100))%" } ?? what
                        guard text != self.loadingText else { return }
                        self.loadingText = text
                        AppStatus.shared.loading = what
                        AppStatus.shared.fraction = f
                        self.refreshIcon()   // also refreshes the menu
                    }
                }
                guard Settings.shared.model == id, !Task.isCancelled else { return }
                self.engine = engine
                self.phase = .idle
                AppStatus.shared.loading = nil
                AppStatus.shared.fraction = nil
                if !Onboarding.done {
                    let k = Settings.shared.activeTrigger.symbol
                    self.pill.show(.hint(AppStatus.shared.autoPaste ? "\(k) to talk" : "\(k) to talk, ⌘V to paste"), autoHide: 6)
                } else if self.waitedForModel || Date().timeIntervalSince(began) > 5 {
                    // Say "ready" only to someone who waited for it.
                    self.pill.show(.done("\(id.title) is ready: \(Settings.shared.hint.lowercasedFirst)"), autoHide: 2.5)
                }
            } catch {
                guard Settings.shared.model == id else { return }
                AppStatus.shared.loading = "Failed to load: \(error.localizedDescription)"
                self.loadError = error.localizedDescription
                self.refreshIcon()
                self.pill.show(.message("\(id.title) failed to load: \(error.localizedDescription)"), autoHide: 8)
                self.rebuildMenu()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openSettings()
        return false
    }

    /// Accessibility was turned on: the event tap takes over from the hot key, and pastes from now on.
    private func accessibilityGranted() {
        if phase == .idle || phase == .loading {
            hotKey.stop()
            if !keys.start() { hotKey.start(); return }   // never left with no shortcut at all
            AppStatus.shared.autoPaste = true
        } else {
            // Not under a recording that the hot key started: its release must still arrive.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.accessibilityGranted() }
            return
        }
        rebuildMenu()
        pill.show(.hint("Auto-paste is on."), autoHide: 2)
    }

    /// Accessibility was turned off while running: back to the hot key, and the clipboard for the text.
    private func accessibilityRevoked() {
        AppStatus.shared.autoPaste = false
        keys.stop()
        hotKey.start()
        syncHotKeys()
        if phase == .holding || phase == .handsFree || phase == .maybeTap { finish() }   // its keys can't end it now
        rebuildMenu()
    }

    /// The hot key sees only its own keys: Esc while dictating, Return while hands-free.
    private func syncHotKeys() {
        let recording = phase == .holding || phase == .handsFree || phase == .maybeTap
        hotKey.listen(escape: recording || phase == .processing, enter: phase == .handsFree)
    }

    // MARK: - Trigger key state machine

    /// Returns true when the key press should be swallowed.
    private func handle(_ e: KeyTap.Event) -> Bool {
        trigger.chord = Settings.shared.activeTrigger.isChord
        trigger.mode = Settings.shared.mode
        trigger.tapLength = Settings.shared.tapLength
        let event: Trigger.Event = switch e {
        case .down: .down
        case .up: .up(held: keys.isRunning ? keys.heldFor : hotKey.heldFor)
        case .key(let code): .key(code)
        case .paste: .paste
        }
        let (action, swallow) = trigger.handle(event, in: triggerPhase)
        switch action {
        case .none: break
        case .start(let handsFree):
            pressedAt = Date()
            start()
            guard phase == .holding else { return false }  // no model yet, or no microphone
            if handsFree { enterHandsFree() }
        case .handsFree: enterHandsFree()
        case .finish: finish()
        case .cancel: cancel()
        case .drop: cancel(silent: true)
        case .awaitSecondTap:
            phase = .maybeTap
            let s = session
            DispatchQueue.main.asyncAfter(deadline: .now() + Timing.doubleTapWindow) { [weak self] in
                guard let self, self.session == s, self.phase == .maybeTap else { return }
                self.cancel(silent: true)
            }
        }
        return swallow
    }

    private var triggerPhase: Trigger.Phase {
        switch phase {
        case .loading, .idle: .idle
        case .holding: .holding
        case .maybeTap: .maybeTap
        case .handsFree: .handsFree
        case .finishing, .processing: .busy
        }
    }

    private func start() {
        guard engine != nil else {
            // Pressed while loading: now the progress is worth showing.
            waitedForModel = true
            pill.show(loadError.map { .message("Model failed to load: \($0)") } ?? .progress(AppStatus.shared.loading ?? loadingText, AppStatus.shared.fraction),
                      autoHide: loadError == nil ? 4 : 6)
            return
        }
        // Denied, macOS hands over silence: say why instead of an empty "Cancelled".
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic == .denied || mic == .restricted {
            pill.show(.message("Ownscribe can’t hear you. Allow the microphone in System Settings → Privacy & Security → Microphone."), autoHide: 6)
            return
        }
        session += 1
        consumed = 0
        results.withLock { partials = [:]; finished = [:] }   // left by a dictation given up mid-recognition
        phase = .holding
        micLive = false
        announced = false
        lastCount = 0
        startedAt = Date()   // until the first sound: a slow microphone must not look like a 20-minute session
        let s = session
        // ⌥ Space is never accidental: show the pill at once, while the microphone wakes up.
        // A bare modifier waits for the tap length, so ordinary ⌥ presses don't flash it.
        if Settings.shared.activeTrigger.isChord { pill.show(.starting) }
        // A microphone that never delivers sound must not leave a grey pill on screen.
        // Bluetooth headsets can take a few seconds to switch to their microphone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.session == s, !self.micLive, self.phase != .idle else { return }
            self.cancel(silent: true)
            self.pill.show(.message("The microphone didn’t start. Check it in the menu bar under Microphone."), autoHide: 5)
        }
        recorder.preferredUID = Settings.shared.micUID
        recorder.start(onLive: { [weak self] in
            guard let self, self.session == s, self.recorder.isRecording else { return }
            self.micLive = true
            self.startedAt = Date()
            let wait = Settings.shared.activeTrigger.isChord ? 0
                : max(0, Settings.shared.tapLength - Date().timeIntervalSince(self.pressedAt))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, self.session == s, self.phase == .holding || self.phase == .handsFree else { return }
                self.announce()
            }
        }, onError: { [weak self] error in
            guard let self, self.session == s else { return }
            self.session += 1
            self.chunkTimer?.invalidate()
            self.phase = .idle
            self.pill.show(.message("Microphone unavailable: \(error.localizedDescription)"), autoHide: 4)
        })
        chunkTimer = Timer.every(1) { [weak self] _ in self?.tick() }
        keyWatch?.invalidate()
        missedChecks = 0
        keyWatch = Timer.every(0.25) { [weak self] _ in self?.checkKeyStillDown() }
    }

    /// A release can go missing (a password field turns on secure input, the tap is paused):
    /// while holding, check the keys themselves so a recording never sticks on.
    private func checkKeyStillDown() {
        guard phase == .holding else {
            if phase != .maybeTap { keyWatch?.invalidate() }
            return
        }
        guard Date().timeIntervalSince(pressedAt) > 0.5 else { return }
        let trigger = Settings.shared.activeTrigger
        // The hot key's release comes with Space only: letting go of ⌥ first is seen here.
        if !keys.isRunning {
            if !NSEvent.modifierFlags.contains(.option) { hotKey.reset(); finish() }
            return
        }
        // The hardware's state: the session state never sees the Space press we swallow.
        let flags = CGEventSource.flagsState(.hidSystemState)
        let held = trigger.isChord
            ? flags.contains(.maskAlternate) && CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Space))
            : flags.contains(trigger.flag)
        missedChecks = held ? 0 : missedChecks + 1
        if missedChecks >= 2 {  // half a second without the keys: the release went missing
            keys.reset()
            finish()
        }
    }

    private func enterHandsFree() {
        phase = .handsFree
        if announced { showRecording() } else if micLive { announce() }
    }

    /// Mic is live and this is a real dictation: tell the user to speak.
    private func announce() {
        guard !announced else { return }
        announced = true
        play("Tink")
        if !AppStatus.shared.autoPaste {
            promise.arm { [weak self] in self?.finishForPaste() }
        }
        showRecording()
    }

    private func showRecording() {
        pill.show(phase == .handsFree ? .handsFree : .recording,
                  levels: { [weak self] in self?.recorder.recentLevels(PillView.bars) ?? [] },
                  started: startedAt)
    }

    /// Every second: recognise finished pieces of long sessions in the background, enforce the cap.
    private func tick() {
        guard phase == .holding || phase == .handsFree, let tr = engine else { return }
        if Date().timeIntervalSince(startedAt) > Timing.maxSession { finish(); return }
        let rate = Transcriber.sampleRate
        let total = recorder.count
        // Sound stopped coming with no error (a device switch gone wrong): end with what there is,
        // rather than record silence until the 20-minute cap.
        if total != lastCount || !micLive { lastCount = total; lastSound = Date() }
        else if Date().timeIntervalSince(lastSound) > 4 {
            finish()
            pill.show(.message("The microphone stopped sending sound."), autoHide: 4)
            return
        }
        guard total - consumed > Int(Timing.chunk) * rate else { return }
        let piece = recorder.slice(consumed..<total)
        let cut = Transcriber.quietCut(piece, in: (15 * rate)..<(Int(Timing.chunk) * rate))
        let audio = Array(piece[..<cut])
        consumed += cut
        let s = session
        asr.async { [weak self] in
            let text = (try? tr.transcribe(audio)) ?? ""
            guard let self, !text.isEmpty else { return }
            self.results.withLock { self.partials[s, default: []].append(text) }
        }
    }

    private func finish() {
        guard phase == .holding || phase == .handsFree || phase == .maybeTap else { return }
        phase = .finishing
        let s = session
        DispatchQueue.main.asyncAfter(deadline: .now() + Timing.tail) { [weak self] in
            guard let self, self.session == s, let (rest, tr) = self.stopRecording() else { return }
            self.phase = .processing
            self.pill.show(.working)
            // Recognition takes well under a second a minute of speech: this long means it is stuck.
            DispatchQueue.main.asyncAfter(deadline: .now() + Timing.recognitionLimit) { [weak self] in
                guard let self, self.session == s, self.phase == .processing else { return }
                self.recognitionStuck()
            }
            self.asr.async {
                // runs after any background pieces already queued on the same serial queue
                self.recognise(rest, with: tr, session: s)
                DispatchQueue.main.async {
                    guard self.session == s, let result = self.takeResult(s) else { return }
                    self.complete(result, pasted: false)
                }
            }
        }
    }

    /// Ends the recording: the audio not yet recognised, or nil when there was nothing to recognise.
    private func stopRecording() -> ([Float], SpeechEngine)? {
        chunkTimer?.invalidate()
        keyWatch?.invalidate()
        let all = recorder.stop()
        let seconds = Double(all.count) / Double(Transcriber.sampleRate)
        play("Pop")
        guard seconds > 0.4, let tr = engine else { cancel(silent: true); return nil }
        job = (all, seconds)
        return (Array(all[min(consumed, all.count)...]), tr)
    }

    /// On `asr`: the last piece, joined to the pieces recognised during the session.
    private func recognise(_ rest: [Float], with tr: SpeechEngine, session s: Int) {
        let result = Result { try tr.transcribe(rest) }
        results.withLock {
            let parts = partials.removeValue(forKey: s) ?? []
            finished[s] = result.map { (parts + [$0]).filter { !$0.isEmpty }.joined(separator: " ") }
        }
    }

    private func takeResult(_ s: Int) -> Result<String, Error>? {
        results.withLock { finished.removeValue(forKey: s) }
    }

    /// ⌘V into another app, with no Accessibility: it asks for the promised text, and waits while
    /// this ends the recording and recognises it here and now.
    private func finishForPaste() -> String? {
        let s = session
        switch phase {
        case .holding, .handsFree, .maybeTap, .finishing:
            session += 1   // a release on its way, or finish()'s own steps, stand down
            guard let (rest, tr) = stopRecording() else { return nil }
            let queue = asr
            guard wait({ done in queue.async { self.recognise(rest, with: tr, session: s); done() } }) else { return nil }
        case .processing:
            session += 1
            let queue = asr
            guard wait({ done in queue.async { done() } }) else { return nil }   // the recognition under way
        default:
            return nil
        }
        guard let result = takeResult(s) else { return nil }
        return complete(result, pasted: true)
    }

    /// Runs `work` and waits for it to call back, at most `Timing.pasteLimit`: the app pasting waits
    /// with us, and the keyboard with both, so a recognition that never ends must not freeze anything.
    private func wait(_ work: (@escaping () -> Void) -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        work { done.signal() }
        if done.wait(timeout: .now() + Timing.pasteLimit) == .success { return true }
        recognitionStuck()
        return false
    }

    /// A recognition has not come back in far longer than it ever takes: give it up, and recognise
    /// on a fresh queue with a fresh model, as the stuck call can't be stopped.
    private func recognitionStuck() {
        session += 1
        phase = .idle
        job = nil
        let g = promise.generation
        DispatchQueue.main.async { [weak self] in self?.promise.restore(of: g) }
        pill.show(.message("Recognition got stuck and was given up. Reloading the model…"), autoHide: 5)
        asr = DispatchQueue(label: "ownscribe.asr", qos: .userInitiated)
        reloadModel()
    }

    /// The text is ready: paste it, or leave it on the clipboard, and say so.
    @discardableResult
    private func complete(_ result: Result<String, Error>, pasted: Bool) -> String? {
        phase = .idle
        let (all, seconds) = job ?? ([], 0)
        job = nil
        switch result {
        case .success(let text):
            let g = promise.generation
            if text.isEmpty {
                DispatchQueue.main.async { self.promise.restore(of: g) }
                pill.show(.cancelled, autoHide: 0.8)
                return nil
            }
            History.shared.add(text, seconds: seconds)
            RecordingArchive.save(all, text: text)
            Onboarding.dictated()
            if pasted {
                // Pasted through the promise: the user's own clipboard comes back once the app has the text.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.promise.restore(of: g) }
                pill.show(.done(text), autoHide: 1.4)
            } else if Paster.isTrusted(prompt: false) {
                if promise.isArmed { promise.restore() }   // Accessibility came on mid-dictation
                Paster.paste(text)
                pill.show(.done(text), autoHide: 1.4)
            } else {
                promise.drop()
                Paster.copy(text)
                if Onboarding.showPasteHint() {
                    pill.show(.hint("Copied. Press ⌘V to paste it. To paste by itself, choose Paste Automatically… in the menu bar."), autoHide: 7)
                } else {
                    pill.show(.copied(text), autoHide: 2.5)
                }
            }
            return text
        case .failure(let error):
            let g = promise.generation
            DispatchQueue.main.async { self.promise.restore(of: g) }
            pill.show(.message("Recognition failed: \(error.localizedDescription)"), autoHide: 4)
            return nil
        }
    }

    private func cancel(silent: Bool = false) {
        session += 1
        chunkTimer?.invalidate()
        keyWatch?.invalidate()
        recorder.discard()
        job = nil
        let s = session - 1
        results.withLock { partials[s] = nil; finished[s] = nil }
        // Not from inside a paste request (finishForPaste): the clipboard is being read just then.
        let g = promise.generation
        DispatchQueue.main.async { [weak self] in self?.promise.restore(of: g) }
        phase = .idle
        if silent { pill.hide() } else { play("Funk"); pill.show(.cancelled, autoHide: 0.8) }
    }

    private func play(_ name: String) {
        guard Settings.shared.sounds, let s = NSSound(named: name) else { return }
        s.volume = 0.25
        s.play()
    }

    // MARK: - Menu bar

    private func refreshIcon() {
        let image: NSImage? = switch phase {
        case .loading where loadError != nil: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Ownscribe")
        case .loading: Brand.menuBarImage(.loading(AppStatus.shared.fraction))
        case .holding, .handsFree, .finishing: Brand.menuBarImage(.recording)
        case .processing: Brand.menuBarImage(.working)
        case .idle, .maybeTap: Brand.menuBarImage(.idle)
        }
        status.button?.image = image
        status.button?.contentTintColor = nil
        let spoken: String = switch phase {
            case .loading where loadError != nil: "Ownscribe: the model failed to load"
            case .loading: "Ownscribe: loading"
            case .holding, .handsFree, .finishing: "Ownscribe: recording"
            case .processing: "Ownscribe: transcribing"
            case .idle, .maybeTap: "Ownscribe"
        }
        status.button?.setAccessibilityLabel(spoken)
        rebuildMenu()
    }

    /// The menu is filled each time it opens, so the microphone list is current.
    private func rebuildMenu() {
        guard status != nil else { return }
        if status.menu == nil {
            let menu = NSMenu()
            menu.delegate = self
            status.menu = menu
        }
        // A closed menu is filled when it opens (menuNeedsUpdate): filling it on every key press would
        // walk Core Audio's devices inside the keyboard tap. An open one changes its status in place:
        // a switch or segment rebuilt under the pointer would vanish mid-click.
        if menuOpen { refreshHeader(status.menu!) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { fill(menu) }

    private func header() -> NSMenuItem {
        let (status, dot) = headerStatus()
        // Loading reports changing steps and percentages: keep the row's height the same throughout.
        return MenuRows.header(status: status, dot: dot, twoLines: phase == .loading && loadError == nil)
    }

    private func headerStatus() -> (String, NSColor) {
        let settings = Settings.shared
        return switch phase {
        case .loading where loadError != nil: ("Error: \(loadError!)", .systemOrange)
        case .loading: (loadingText, .systemYellow)
        case .holding, .handsFree, .finishing: ("Recording", .controlAccentColor)
        case .processing: ("Transcribing", .controlAccentColor)
        case .idle, .maybeTap: ("Ready · \(settings.activeTrigger.symbol)", .systemGreen)
        }
    }

    /// While the menu is open only the status changes, in place: recording and transcribing go on behind it.
    private func refreshHeader(_ menu: NSMenu) {
        guard let first = menu.items.first, let view = first.view as? MenuRows.HeaderView else { return }
        let (status, dot) = headerStatus()
        view.update(status: status, dot: dot)
    }
    func menuWillOpen(_ menu: NSMenu) { menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = Settings.shared
        menu.addItem(header())
        if loadError != nil { menu.addItem(item("Try Again", #selector(retryLoad))) }

        // Microphone, inline: the system's default, or one chosen for Ownscribe only.
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Microphone"))
        let devices = Microphones.all()
        let system = Microphones.systemDefault
        let auto = item(system.map { "System Default · \($0.name)" } ?? "System Default", #selector(pickMic(_:)))
        auto.image = NSImage(systemSymbolName: "mic", accessibilityDescription: nil)
        auto.state = settings.micUID == nil ? .on : .off
        menu.addItem(auto)
        for d in devices {
            let it = item(d.name, #selector(pickMic(_:)))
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
        let copy = item("Copy Last Transcript", #selector(copyLast), "c")
        copy.isEnabled = History.shared.entries.first != nil
        menu.addItem(copy)
        if !AppStatus.shared.autoPaste {
            // Not an error: dictation works, the text waits for ⌘V. This makes it paste by itself.
            menu.addItem(item("Paste Automatically…", #selector(allowPaste)))
        }
        menu.addItem(item("History…", #selector(openHistory), "y"))
        menu.addItem(item("Settings…", #selector(openSettings), ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Ownscribe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func pickMic(_ sender: NSMenuItem) { Settings.shared.micUID = sender.representedObject as? String }

    @objc private func modeSegment(_ sender: NSSegmentedControl) {
        Settings.shared.mode = DictationMode.allCases[sender.selectedSegment]
    }

    @objc private func soundsSwitch(_ sender: NSSwitch) { Settings.shared.sounds = sender.state == .on }



    @objc private func copyLast() {
        guard let text = History.shared.entries.first?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        return it
    }

    @objc private func retryLoad() { reloadModel() }

    /// Settings and History come forward as a regular app: without a main menu ⌘C, ⌘V, ⌘A and ⌘W
    /// would do nothing in their fields.
    private static func mainMenu() -> NSMenu {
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

    @objc private func allowPaste() { Permissions.requestAccessibility() }

    @objc private func openSettings() {
        windows.open("settings", title: "Ownscribe Settings", fitsContent: true) { SettingsView() }
    }

    @objc private func openHistory() {
        windows.open("history", title: "Ownscribe History") { HistoryView() }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
