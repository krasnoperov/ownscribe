import Foundation
import Synchronization

/// Timing rules for dictation.
enum Timing {
    static let doubleTapWindow = 0.35   // second press must come this soon after the first release
    static let tail = 0.20              // keep recording after release so the last word is not clipped
    static let shortest = 0.4           // less than this is a stray press, not speech
    static let chunk = 25.0             // in long sessions, recognise finished pieces of about this length
    static let maxSession = 20 * 60.0
    static let micStartLimit = 6.0      // Bluetooth headsets can take a few seconds to switch to their microphone
    static let silenceLimit = 4.0       // no sound at all for this long: the microphone has gone quiet
    static let warmUpLimit = 120.0      // a fresh model's first second of silence: milliseconds, or a minute if Core ML is still compiling
    static let recognitionLimit = 20.0  // far longer than recognising a 25 s piece ever takes
    static let pasteLimit = 4.0         // a paste waits on the main thread, and the keyboard with it
    static let keyCheck = 0.25          // how often a held trigger is checked, once held for `keyCheckAfter`
    static let keyCheckAfter = 0.5
}

/// The speech model and the queue it runs on, one recognition at a time, in order. A new one comes
/// with every model load, so a recognition that never returns is left behind on a queue nobody uses.
final class Recognizer: Sendable {
    private let engine: SpeechEngine
    private let queue = DispatchQueue(label: "ownscribe.asr", qos: .userInitiated)
    init(engine: SpeechEngine) { self.engine = engine }

    /// Recognises after everything asked for before; `done` runs on the recognizer's queue.
    func recognise(_ audio: [Float], then done: @escaping @Sendable (Result<String, Error>) -> Void) {
        queue.async { [engine] in
            let glossary = GlossaryFile.shared.current()
            done(Result { glossary.apply(to: try engine.transcribe(audio, glossary: glossary)) })
        }
    }
}

/// What one dictation's recognitions leave: the pieces of a long session as they come, then the
/// whole text. Written on the recognizer's queue, read on the main thread.
private final class Transcript: Sendable {
    private let state = Mutex<(pieces: [String], whole: Result<String, Error>?)>(([], nil))
    /// Entered while the last piece is being recognised: a paste waits on it.
    let pending = DispatchGroup()

    func add(_ piece: String) { state.withLock { $0.pieces.append(piece) } }

    /// The last piece: joined to the others, it is the text.
    func finish(with last: Result<String, Error>) {
        state.withLock { s in s.whole = last.map { (s.pieces + [$0]).filter { !$0.isEmpty }.joined(separator: " ") } }
    }

    var whole: Result<String, Error>? { state.withLock { $0.whole } }
}

@MainActor
protocol DictationDelegate: AnyObject {
    /// The first sound arrived.
    func dictationIsLive(_ dictation: Dictation)
    /// It wants to end, for a reason of its own: the app finishes it as if the user had.
    func dictation(_ dictation: Dictation, needsToEndBecause reason: Dictation.EndReason)
    /// The microphone is off; `recognising` says whether there is speech to recognise.
    func dictationStopped(_ dictation: Dictation, recognising: Bool)
    /// It is over. Called once, on the main thread; never after `cancel()` or a `finishNow()` that returned.
    func dictation(_ dictation: Dictation, endedWith outcome: Dictation.Outcome)
}

/// One dictation, from the press to its text: records, recognises long sessions piece by piece as
/// they go, and recognises the rest at the end. All its state and timers are its own, so giving it
/// up is dropping it: nothing it started can act on the next one. Main thread, except where noted.
@MainActor
final class Dictation {
    enum Outcome {
        case text(String, audio: [Float], seconds: Double)
        case tooShort                // a stray press
        case noWords
        case failed(Error)           // recognition failed
        case micFailed(Error)
        case micNeverStarted
        case stuck                   // recognition never came back
    }
    /// Why a recording must end now: the session cap, a microphone gone quiet, or one gone away.
    enum EndReason { case timeLimit, silence, micLost }

    weak var delegate: DictationDelegate?
    /// When the sound began (until then, the press).
    private(set) var startedAt = Date()
    private(set) var isLive = false

    private enum Stage { case recording, finishing, recognising, ended }
    private var stage = Stage.recording
    private let recorder: AudioSource
    private let recognizer: Recognizer
    private var ticker: Timer?
    private var consumed = 0                  // samples already sent for recognition
    private var lastCount = 0
    private var lastSound = Date()
    private var audio: (all: [Float], seconds: Double) = ([], 0)

    private let transcript = Transcript()

    init(recorder: AudioSource, recognizer: Recognizer) {
        self.recorder = recorder
        self.recognizer = recognizer
    }

    func start(microphone uid: String?) {
        recorder.start(microphone: uid, onLive: { [weak self] in
            guard let self, self.stage == .recording || self.stage == .finishing else { return }
            self.isLive = true
            self.startedAt = Date()
            self.delegate?.dictationIsLive(self)
        }, onError: { [weak self] error in
            guard let self, self.stage == .recording || self.stage == .finishing else { return }
            self.end(.micFailed(error))
        }, onLost: { [weak self] in
            guard let self, self.stage == .recording || self.stage == .finishing else { return }
            self.delegate?.dictation(self, needsToEndBecause: .micLost)
        })
        ticker = Timer.every(1) { [weak self] in self?.tick() }
        after(Timing.micStartLimit) { d in
            // A microphone that never delivers sound must not leave a grey pill on screen.
            guard d.stage == .recording, !d.isLive else { return }
            d.recorder.discard()
            d.end(.micNeverStarted)
        }
    }

    /// Loudness of the last few buffers, for the pill.
    func levels(_ n: Int) -> [Float] { recorder.recentLevels(n) }

    /// Keeps recording a moment for the last word, then recognises; the delegate hears the outcome.
    func finish() {
        guard stage == .recording else { return }
        stage = .finishing
        after(Timing.tail) { d in
            guard d.stage == .finishing else { return }
            d.stopAndRecognise()
        }
    }

    /// For a paste that waits on the text: ends here and now and returns the outcome, if it comes within
    /// `Timing.pasteLimit`. Otherwise nil, and the dictation goes on to end through the delegate.
    func finishNow() -> Outcome? {
        switch stage {
        case .recording, .finishing:
            stopAndRecognise()
            guard stage == .recognising else { return nil }   // too short: already ended
        case .recognising:
            break
        case .ended:
            return nil
        }
        guard transcript.pending.wait(timeout: .now() + Timing.pasteLimit) == .success, let outcome = takeOutcome() else { return nil }
        stage = .ended
        return outcome
    }

    /// Gives it up: the microphone stops, the audio is dropped, and the delegate hears nothing more.
    func cancel() {
        guard stage != .ended else { return }
        stage = .ended
        ticker?.invalidate()
        recorder.discard()
    }

    // MARK: -

    /// Every second: the session cap, a microphone gone quiet, and long sessions recognised piece by piece.
    private func tick() {
        guard stage == .recording else { return }
        if Date().timeIntervalSince(startedAt) > Timing.maxSession {
            delegate?.dictation(self, needsToEndBecause: .timeLimit)
            return
        }
        // Sound stopped coming with no error (a device switch gone wrong): end with what there is,
        // rather than record silence until the cap.
        let total = recorder.count
        if total != lastCount || !isLive {
            lastCount = total
            lastSound = Date()
        } else if Date().timeIntervalSince(lastSound) > Timing.silenceLimit {
            delegate?.dictation(self, needsToEndBecause: .silence)
            return
        }
        let rate = Transcriber.sampleRate
        guard total - consumed > Int(Timing.chunk) * rate else { return }
        let piece = recorder.slice(consumed..<total)
        let cut = Transcriber.quietCut(piece, in: (15 * rate)..<(Int(Timing.chunk) * rate))
        let audio = Array(piece[..<cut])
        consumed += cut
        recognizer.recognise(audio) { [transcript] result in
            if case .success(let text) = result, !text.isEmpty { transcript.add(text) }
        }
    }

    private func stopAndRecognise() {
        ticker?.invalidate()
        let all = recorder.stop()
        let seconds = Double(all.count) / Double(Transcriber.sampleRate)
        guard seconds > Timing.shortest else {
            delegate?.dictationStopped(self, recognising: false)
            end(.tooShort)
            return
        }
        audio = (all, seconds)
        stage = .recognising
        delegate?.dictationStopped(self, recognising: true)
        let rest = Array(all[min(consumed, all.count)...])
        let recognised: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.stage == .recognising, let outcome = self.takeOutcome() else { return }
            self.end(outcome)
        }
        transcript.pending.enter()
        // After any pieces still queued: the recognizer takes them in order.
        recognizer.recognise(rest) { [transcript] last in
            transcript.finish(with: last)
            transcript.pending.leave()
            DispatchQueue.main.async(execute: recognised)
        }
        // Recognition takes well under a second a minute of speech: this long means it is stuck.
        after(Timing.recognitionLimit) { d in
            guard d.stage == .recognising else { return }
            d.end(.stuck)
        }
    }

    private func takeOutcome() -> Outcome? {
        guard let result = transcript.whole else { return nil }
        switch result {
        case .success(let text): return text.isEmpty ? .noWords : .text(text, audio: audio.all, seconds: audio.seconds)
        case .failure(let error): return .failed(error)
        }
    }

    private func end(_ outcome: Outcome) {
        guard stage != .ended else { return }
        stage = .ended
        ticker?.invalidate()
        delegate?.dictation(self, endedWith: outcome)
    }

    private func after(_ seconds: TimeInterval, _ work: @escaping (Dictation) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let self { work(self) }
        }
    }
}
