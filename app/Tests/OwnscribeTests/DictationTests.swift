import Foundation
import Testing
@testable import Ownscribe

/// A microphone that hands over whatever the test puts in it.
private final class FakeMic: AudioSource {
    var preferredUID: String?
    private(set) var isRecording = false
    var samples: [Float] = []
    var live = true
    private(set) var discarded = false

    var count: Int { samples.count }
    func start(onLive: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        isRecording = true
        if live { DispatchQueue.main.async(execute: onLive) }
    }
    func stop() -> [Float] { isRecording = false; return samples }
    func discard() { isRecording = false; discarded = true }
    func slice(_ range: Range<Int>) -> [Float] { Array(samples[range]) }
    func recentLevels(_ n: Int) -> [Float] { [] }
}

/// Recognises a recording as the words it was told to, one call after another.
private final class FakeEngine: @unchecked Sendable, SpeechEngine {
    var replies: [Result<String, Error>]
    private(set) var calls = 0
    init(_ replies: [Result<String, Error>]) { self.replies = replies }
    func transcribe(_ samples: [Float]) throws -> String {
        defer { calls += 1 }
        return try replies[min(calls, replies.count - 1)].get()
    }
}

private struct Broken: Error {}

/// Writes down what the dictation tells its delegate.
@MainActor
private final class Listener: DictationDelegate {
    var events: [String] = []
    var outcome: Dictation.Outcome?
    func dictationIsLive(_ d: Dictation) { events.append("live") }
    func dictation(_ d: Dictation, needsToEndBecause reason: Dictation.EndReason) { events.append("needsToEnd") }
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
        let (d, _, listener) = make(FakeEngine([.success("already on its way")]))
        d.start(microphone: nil)
        d.finish()
        await settle { listener.events.contains("stopped") }
        let outcome = d.finishNow()
        guard case .text(let text, _, _) = outcome else { Issue.record("no text"); return }
        #expect(text == "already on its way")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(listener.outcome == nil)
    }
}
