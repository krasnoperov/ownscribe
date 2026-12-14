import AppKit
import AVFoundation
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let controller = AppController()

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.mainMenu = StatusMenu.mainMenu()
        controller.launch()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller.openSettings()
        return false
    }
}

/// Puts the parts together and decides what a key press means: the trigger keys (`ShortcutInput`,
/// read by the `Trigger` rules) start, finish and cancel a `Dictation`; its outcome goes to
/// `TextOutput` and is shown in the pill, the menu (`StatusMenu`) and with a sound. Main thread.
@MainActor
final class AppController: DictationDelegate {
    /// Where dictation is, for the trigger rules and the menu. A dictation exists from `holding` to `processing`.
    enum Phase { case idle, holding, maybeTap, handsFree, finishing, processing }

    private var phase = Phase.idle { didSet { phaseChanged() } }
    private var dictation: Dictation?
    private var trigger = Trigger()
    private var pressedAt = Date()
    private var announced = false
    private var keyWatch: Timer?
    private var waitedForModel = false   // the shortcut was pressed before the model was ready

    private let models = ModelLoader()
    private let shortcut = ShortcutInput()
    private let output = TextOutput()
    private let recorder = Recorder()
    private let pill = PillWindow()
    private let menu = StatusMenu()
    private let windows = WindowOpener()
    private var bag = Set<AnyCancellable>()

    func launch() {
        menu.look = { [weak self] in self?.look() ?? .ready("") }
        menu.onRetry = { [weak self] in self?.reloadModel() }
        menu.onAllowPaste = { Permissions.requestAccessibility() }
        menu.onSettings = { [weak self] in self?.openSettings() }
        menu.onHistory = { [weak self] in self?.openHistory() }
        menu.install()

        pill.model.onStop = { [weak self] in self?.finish() }
        pill.model.onCancel = { [weak self] in self?.cancel() }

        models.onChange = { [weak self] in self?.menu.refresh() }
        models.onReady = { [weak self] id, slow in self?.modelReady(id, slow: slow) }
        models.onFailed = { [weak self] id, message in
            self?.pill.show(.message("\(id.title) failed to load: \(message)"), autoHide: 8)
        }

        shortcut.onEvent = { [weak self] in self?.handle($0) ?? false }
        shortcut.canSwitch = { [weak self] in self?.phase == .idle }
        shortcut.onSwitch = { [weak self] on in self?.autoPasteChanged(on) }
        shortcut.start()

        Settings.shared.$trigger.sink { [weak self] in self?.shortcut.setTrigger($0); self?.menu.refresh() }.store(in: &bag)
        Settings.shared.$model.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.reloadModel() }
        }.store(in: &bag)

        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        // The microphone could not be brought back (see Recorder), the Mac is going to sleep, the screen
        // locks: end the recording with what there is rather than leave it running unattended.
        recorder.onLost = { [weak self] in self?.finish() }
        // (Observers on the main queue: on the main actor.)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }

        if !Onboarding.done { pill.show(.hint("Getting ready…"), autoHide: 4) }
    }

    func openSettings() { windows.open("settings", title: "Ownscribe Settings", fitsContent: true) { SettingsView() } }
    private func openHistory() { windows.open("history", title: "Ownscribe History") { HistoryView() } }

    // MARK: - Model

    private func reloadModel() {
        // A model chosen mid-dictation: drop the dictation rather than leave the microphone running.
        if dictation != nil { cancel(silent: true) }
        waitedForModel = false
        models.load()
    }

    private func modelReady(_ id: ModelID, slow: Bool) {
        if !Onboarding.done {
            let k = Settings.shared.activeTrigger.symbol
            pill.show(.hint(AppStatus.shared.autoPaste ? "\(k) to talk" : "\(k) to talk, ⌘V to paste"), autoHide: 6)
        } else if waitedForModel || slow {
            // Say "ready" only to someone who may be waiting for it.
            pill.show(.done("\(id.title) is ready: \(Settings.shared.hint.lowercasedFirst)"), autoHide: 2.5)
        }
    }

    // MARK: - Keys

    /// Returns true when the key press should be swallowed.
    private func handle(_ event: Trigger.Event) -> Bool {
        trigger.chord = Settings.shared.activeTrigger.isChord
        trigger.mode = Settings.shared.mode
        trigger.tapLength = Settings.shared.tapLength
        let (action, swallow) = trigger.handle(event, in: triggerPhase)
        switch action {
        case .none: break
        case .start(let handsFree):
            start()
            guard phase == .holding else { return false }  // no model yet, or no microphone
            if handsFree { enterHandsFree() }
        case .handsFree: enterHandsFree()
        case .finish: finish()
        case .cancel: cancel()
        case .drop: cancel(silent: true)
        case .awaitSecondTap:
            phase = .maybeTap
            let d = dictation
            DispatchQueue.main.asyncAfter(deadline: .now() + Timing.doubleTapWindow) { [weak self] in
                guard let self, self.dictation === d, self.phase == .maybeTap else { return }
                self.cancel(silent: true)
            }
        }
        return swallow
    }

    private var triggerPhase: Trigger.Phase {
        switch phase {
        case .idle: .idle
        case .holding: .holding
        case .maybeTap: .maybeTap
        case .handsFree: .handsFree
        case .finishing, .processing: .busy
        }
    }

    private var isRecording: Bool { phase == .holding || phase == .handsFree || phase == .maybeTap }

    private func phaseChanged() {
        menu.refresh()
        shortcut.listen(escape: isRecording || phase == .processing, enter: phase == .handsFree)
    }

    private func autoPasteChanged(_ on: Bool) {
        phaseChanged()
        if on {
            pill.show(.hint("Auto-paste is on."), autoHide: 2)
        } else if isRecording {
            finish()   // its keys can't end it now
        }
    }

    /// While holding, check the keys themselves: a release can go missing.
    private func watchKeys() {
        keyWatch?.invalidate()
        shortcut.resetReleaseCheck()
        keyWatch = Timer.every(Timing.keyCheck) { [weak self] _ in
            guard let self else { return }
            guard self.phase == .holding else {
                if self.phase != .maybeTap { self.keyWatch?.invalidate() }
                return
            }
            guard Date().timeIntervalSince(self.pressedAt) > Timing.keyCheckAfter else { return }
            if self.shortcut.releaseWentMissing() { self.finish() }
        }
    }

    // MARK: - Dictation

    private func start() {
        guard let recognizer = models.recognizer else {
            // Pressed while loading: now the progress is worth showing.
            waitedForModel = true
            switch models.state {
            case .failed(let message): pill.show(.message("Model failed to load: \(message)"), autoHide: 6)
            case .loading(let text): pill.show(.progress(AppStatus.shared.loading ?? text, AppStatus.shared.fraction), autoHide: 4)
            case .ready: break
            }
            return
        }
        // Denied, macOS hands over silence: say why instead of an empty "Cancelled".
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic == .denied || mic == .restricted {
            pill.show(.message("Ownscribe can’t hear you. Allow the microphone in System Settings → Privacy & Security → Microphone."), autoHide: 6)
            return
        }
        let d = Dictation(recorder: recorder, recognizer: recognizer)
        d.delegate = self
        dictation = d
        pressedAt = Date()
        announced = false
        phase = .holding
        // ⌥ Space is never accidental: show the pill at once, while the microphone wakes up.
        // A bare modifier waits for the tap length, so ordinary ⌥ presses don't flash it.
        if Settings.shared.activeTrigger.isChord { pill.show(.starting) }
        d.start(microphone: Settings.shared.micUID)
        watchKeys()
    }

    private func enterHandsFree() {
        phase = .handsFree
        if announced { showRecording() } else if dictation?.isLive == true { announce() }
    }

    /// The microphone is live and this is a real dictation: tell the user to speak.
    private func announce() {
        guard !announced, dictation != nil else { return }
        announced = true
        play("Tink")
        if !AppStatus.shared.autoPaste {
            output.offer { [weak self] in self?.pasteRequested() }
        }
        showRecording()
    }

    private func showRecording() {
        guard let d = dictation else { return }
        pill.show(phase == .handsFree ? .handsFree : .recording, levels: { [weak d] in d?.levels(PillView.bars) ?? [] }, started: d.startedAt)
    }

    private func finish() {
        guard isRecording, let d = dictation else { return }
        phase = .finishing
        d.finish()
    }

    private func cancel(silent: Bool = false) {
        dictation?.cancel()
        dictation = nil
        keyWatch?.invalidate()
        output.withdraw()
        phase = .idle
        if silent { pill.hide() } else { play("Funk"); pill.show(.cancelled, autoHide: 0.8) }
    }

    /// ⌘V into another app, with no Accessibility: it asks for the promised text, and waits while the
    /// dictation ends here and now (a bounded wait: the keyboard waits with it).
    private func pasteRequested() -> String? {
        guard let d = dictation, let outcome = d.finishNow() else { return nil }
        return conclude(d, outcome, pasted: true)
    }

    func dictationIsLive(_ d: Dictation) {
        guard d === dictation else { return }
        let wait = Settings.shared.activeTrigger.isChord ? 0 : max(0, Settings.shared.tapLength - Date().timeIntervalSince(pressedAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.dictation === d, self.phase == .holding || self.phase == .handsFree else { return }
            self.announce()
        }
    }

    func dictation(_ d: Dictation, needsToEndBecause reason: Dictation.EndReason) {
        guard d === dictation else { return }
        finish()
        if reason == .silence { pill.show(.message("The microphone stopped sending sound."), autoHide: 4) }
    }

    func dictationStopped(_ d: Dictation, recognising: Bool) {
        guard d === dictation else { return }
        keyWatch?.invalidate()
        play("Pop")
        if recognising {
            phase = .processing
            pill.show(.working)
        }
    }

    func dictation(_ d: Dictation, endedWith outcome: Dictation.Outcome) {
        guard d === dictation else { return }
        conclude(d, outcome, pasted: false)
    }

    /// The dictation is over: its text goes out, and the pill says how it went.
    @discardableResult
    private func conclude(_ d: Dictation, _ outcome: Dictation.Outcome, pasted: Bool) -> String? {
        dictation = nil
        keyWatch?.invalidate()
        phase = .idle
        guard case .text(let text, let audio, let seconds) = outcome else {
            output.withdraw()
            switch outcome {
            case .tooShort: pill.hide()
            case .noWords: pill.show(.cancelled, autoHide: 0.8)
            case .failed(let error): pill.show(.message("Recognition failed: \(error.localizedDescription)"), autoHide: 4)
            case .micFailed(let error): pill.show(.message("Microphone unavailable: \(error.localizedDescription)"), autoHide: 4)
            case .micNeverStarted: pill.show(.message("The microphone didn’t start. Check it in the menu bar under Microphone."), autoHide: 5)
            case .stuck:
                pill.show(.message("Recognition got stuck and was given up. Reloading the model…"), autoHide: 5)
                reloadModel()   // a fresh model on a fresh queue: the stuck call can't be stopped
            case .text: break
            }
            return nil
        }
        History.shared.add(text, seconds: seconds)
        RecordingArchive.save(audio, text: text)
        Onboarding.dictated()
        if pasted {
            output.handedOver()
            pill.show(.done(text), autoHide: 1.4)
            return text
        }
        switch output.deliver(text) {
        case .pasted:
            pill.show(.done(text), autoHide: 1.4)
        case .copied:
            if Onboarding.showPasteHint() {
                pill.show(.hint("Copied. Press ⌘V to paste it. To paste by itself, choose Paste Automatically… in the menu bar."), autoHide: 7)
            } else {
                pill.show(.copied(text), autoHide: 2.5)
            }
        }
        return text
    }

    private func play(_ name: String) {
        guard Settings.shared.sounds, let s = NSSound(named: name) else { return }
        s.volume = 0.25
        s.play()
    }

    // MARK: - Menu

    private func look() -> StatusMenu.Look {
        switch phase {
        case .holding, .handsFree, .finishing: return .recording
        case .processing: return .working
        case .idle, .maybeTap: break
        }
        switch models.state {
        case .failed(let message): return .failed(message)
        case .loading(let text): return .loading(text, AppStatus.shared.fraction)
        case .ready: return .ready(Settings.shared.activeTrigger.symbol)
        }
    }
}
