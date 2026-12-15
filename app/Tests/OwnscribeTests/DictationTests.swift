import Foundation
import Synchronization
import Testing
@testable import Ownscribe

/// A microphone that hands over whatever the test puts in it.
@MainActor
private final class FakeMic: AudioSource {
    var samples: [Float] = []
    var live = true
    private(set) var discarded = false
    private(set) var lose: (@MainActor @Sendable () -> Void)?

    var count: Int { samples.count }
    func start(microphone uid: String?, onLive: @escaping @MainActor @Sendable () -> Void,
               onError: @escaping @MainActor @Sendable (Error) -> Void, onLost: @escaping @MainActor @Sendable () -> Void) {
        lose = onLost
        if live { DispatchQueue.main.async(execute: onLive) }
    }
    func stop() -> [Float] { samples }
    func discard() { discarded = true }
    func slice(_ range: Range<Int>) -> [Float] { Array(samples[range]) }
    func recentLevels(_ n: Int) -> [Float] { [] }
}

/// Recognises a recording as the words it was told to, one call after another.
private final class FakeEngine: SpeechEngine {
    let replies: [Result<String, Error>]
    private let calls = Mutex(0)
    /// If set, each recognition waits for it: the test decides when an answer comes.
    let gate: DispatchSemaphore?
    init(_ replies: [Result<String, Error>], gate: DispatchSemaphore? = nil) { self.replies = replies; self.gate = gate }
    func transcribe(_ samples: [Float], glossary: Glossary) throws -> String {
        gate?.wait()
        let n = calls.withLock { n in defer { n += 1 }; return n }
        return try replies[min(n, replies.count - 1)].get()
    }
}

private struct Broken: Error, Sendable {}

/// Writes down what the dictation tells its delegate.
@MainActor
private final class Listener: DictationDelegate {
    var events: [String] = []
    var outcome: Dictation.Outcome?
    func dictationIsLive(_ d: Dictation) { events.append("live") }
    func dictation(_ d: Dictation, needsToEndBecause reason: Dictation.EndReason) { events.append("needsToEnd(\(reason))") }
    func dictationStopped(_ d: Dictation, recognising: Bool) { events.append(recognising ? "stopped" : "stopped-short") }
    func dictation(_ d: Dictation, endedWith outcome: Dictation.Outcome) { events.append("ended"); self.outcome = outcome }
}

@MainActor
@Suite("Dictation")
struct DictationTests {
    private let second = Array(repeating: Float(0.1), count: Transcriber.sampleRate)

    private func make(_ engine: FakeEngine, seconds: Int = 2) -> (Dictation, FakeMic, Listener) {
        let mic = FakeMic()
        mic.samples = Array([[Float]](repeating: second, count: seconds).joined())
        let d = Dictation(recorder: mic, recognizer: Recognizer(engine: engine))
        let listener = Listener()
        d.delegate = listener
        return (d, mic, listener)
    }

    /// Lets the main queue and the recognition queue run until `done`, or a couple of seconds.
    private func settle(until done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func finishRecognisesAndEndsOnce() async {
        let (d, _, listener) = make(FakeEngine([.success("hello there")]))
        d.start(microphone: nil)
        await settle { d.isLive }
        d.finish()
        await settle { listener.outcome != nil }
        #expect(listener.events == ["live", "stopped", "ended"])
        guard case .text(let text, _, let seconds) = listener.outcome else { Issue.record("no text"); return }
        #expect(text == "hello there")
        #expect(seconds == 2)
    }

    @Test func aStrayPressIsTooShort() async {
        let (d, _, listener) = make(FakeEngine([.success("never asked")]), seconds: 0)
        d.start(microphone: nil)
        d.finish()
        await settle { listener.outcome != nil }
        #expect(listener.events.suffix(2) == ["stopped-short", "ended"])
        guard case .tooShort = listener.outcome else { Issue.record("expected tooShort"); return }
    }

    @Test func emptyRecognitionHasNoWords() async {
        let (d, _, listener) = make(FakeEngine([.success("")]))
        d.start(microphone: nil)
        d.finish()
        await settle { listener.outcome != nil }
        guard case .noWords = listener.outcome else { Issue.record("expected noWords"); return }
    }

    @Test func aRecognitionErrorIsReported() async {
        let (d, _, listener) = make(FakeEngine([.failure(Broken())]))
        d.start(microphone: nil)
        d.finish()
        await settle { listener.outcome != nil }
        guard case .failed = listener.outcome else { Issue.record("expected failed"); return }
    }

    @Test func cancelledItSaysNothingMore() async {
        let (d, mic, listener) = make(FakeEngine([.success("unwanted")]))
        d.start(microphone: nil)
        d.finish()
        d.cancel()
        try? await Task.sleep(for: .milliseconds(500))   // past the tail and any recognition
        #expect(listener.outcome == nil)
        #expect(!listener.events.contains("ended"))
        #expect(mic.discarded)
    }

    @Test func aMicrophoneGoneAwayAsksToEnd() async {
        let (d, mic, listener) = make(FakeEngine([.success("what was said")]))
        d.start(microphone: nil)
        await settle { d.isLive }
        mic.lose?()
        #expect(listener.events == ["live", "needsToEnd(micLost)"])
        d.finish()   // what the controller does
        await settle { listener.outcome != nil }
        guard case .text(let text, _, _) = listener.outcome else { Issue.record("no text"); return }
        #expect(text == "what was said")
    }

    @Test func finishNowHandsTheTextOverWithoutTheDelegate() async {
        let (d, _, listener) = make(FakeEngine([.success("pasted at once")]))
        d.start(microphone: nil)
        await settle { d.isLive }
        let outcome = d.finishNow()
        guard case .text(let text, _, _) = outcome else { Issue.record("no text"); return }
        #expect(text == "pasted at once")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(listener.outcome == nil)   // the paste had it; nobody else does
        #expect(listener.events == ["live", "stopped"])
    }

    @Test func finishNowWhileRecognisingTakesThatResult() async {
        let gate = DispatchSemaphore(value: 0)
        let (d, _, listener) = make(FakeEngine([.success("already on its way")], gate: gate))
        d.start(microphone: nil)
        d.finish()
        await settle { listener.events.contains("stopped") }
        // The recognition is under way and has not answered: let it, while the paste waits.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { gate.signal() }
        let outcome = d.finishNow()
        guard case .text(let text, _, _) = outcome else { Issue.record("no text"); return }
        #expect(text == "already on its way")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(listener.outcome == nil)
    }
}
