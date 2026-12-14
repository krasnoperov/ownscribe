import AVFoundation
import CoreAudio
import Synchronization

/// Input devices, through Core Audio. A device is remembered by its UID, which survives reconnects.
enum Microphones {
    struct Device: Identifiable, Hashable { let id: AudioDeviceID; let uid: String; let name: String }

    static func all() -> [Device] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasInput(id), let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            // Core Audio's private aggregate for this process's own audio I/O
            // ("CADefaultDeviceAggregate-<pid>-0"), not a microphone anyone would pick.
            if uid.hasPrefix("CADefaultDeviceAggregate") || name.hasPrefix("CADefaultDeviceAggregate") { return nil }
            return Device(id: id, uid: uid, name: name)
        }
    }

    /// The input macOS uses when no microphone is chosen here.
    static var systemDefault: Device? {
        guard let id = defaultInputID else { return nil }
        return all().first { $0.id == id }
    }

    static func device(uid: String) -> Device? { all().first { $0.uid == uid } }

    /// The system's default input, without walking every device.
    static var defaultInputID: AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// What a dictation needs from the microphone: 16 kHz mono samples, gathered from `start` until `stop`.
@MainActor
protocol AudioSource: AnyObject {
    /// Samples so far.
    var count: Int { get }
    /// Records from the microphone with this UID, or the system's default input if nil. On the main
    /// thread: `onLive` with the first sound, `onError` if the microphone can't start, `onLost` if it
    /// went away mid-recording and none could take its place.
    func start(microphone uid: String?, onLive: @escaping @MainActor @Sendable () -> Void,
               onError: @escaping @MainActor @Sendable (Error) -> Void, onLost: @escaping @MainActor @Sendable () -> Void)
    /// Everything recorded since `start`.
    func stop() -> [Float]
    func discard()
    func slice(_ range: Range<Int>) -> [Float]
    func recentLevels(_ n: Int) -> [Float]
}

enum RecorderError: LocalizedError {
    case noInput
    var errorDescription: String? { "no microphone is available" }
}

/// Microphone capture to 16 kHz mono Float32. The engine runs only while recording.
///
/// Three threads take part, each with its own piece: the main thread decides when to record
/// (`Recorder`), the audio queue runs the engine (`AudioCapture`), and the audio tap fills the
/// buffer (`CaptureBuffer`, behind a lock).
@MainActor
final class Recorder: AudioSource {
    private let buffer: CaptureBuffer
    private let capture: AudioCapture
    private(set) var isRecording = false
    /// Bumps on every start, so a late failure of an earlier start leaves a later one alone.
    private var generation = 0

    init() {
        let buffer = CaptureBuffer()
        self.buffer = buffer
        capture = AudioCapture(buffer: buffer)
    }

    /// Starts capture in the background (see `AudioSource`).
    func start(microphone uid: String?, onLive: @escaping @MainActor @Sendable () -> Void,
               onError: @escaping @MainActor @Sendable (Error) -> Void, onLost: @escaping @MainActor @Sendable () -> Void) {
        guard !isRecording else { return }
        isRecording = true
        generation += 1
        let gen = generation
        buffer.reset()
        let failed: @MainActor @Sendable (Error) -> Void = { [weak self] error in
            guard let self, self.generation == gen else { return }   // a later start owns the flag now
            self.isRecording = false
            onError(error)
        }
        capture.run { c in
            do { try c.start(uid: uid, onLive: onLive, onLost: onLost) } catch {
                DispatchQueue.main.async { failed(error) }
            }
        }
    }

    /// Stops capture and returns everything recorded since `start`. Doesn't wait: the audio is already
    /// in the buffer, and the engine stops on its queue after any start or restart still in progress
    /// (a Bluetooth microphone can take seconds), so the microphone is never left running.
    func stop() -> [Float] {
        guard isRecording else { return [] }
        isRecording = false
        let all = buffer.take()
        capture.run { $0.stop() }
        return all
    }

    /// Stops capture and throws the audio away.
    func discard() { _ = stop() }

    var count: Int { buffer.count }
    func slice(_ range: Range<Int>) -> [Float] { buffer.slice(range) }
    /// Recent loudness values (0…1), one per ~64 ms buffer.
    func recentLevels(_ n: Int) -> [Float] { buffer.recentLevels(n) }
}

/// The recording so far, written by the audio tap and read by the main thread.
final class CaptureBuffer: Sendable {
    private struct State {
        var samples: [Float] = []
        var levels: [Float] = []
        /// Waiting for the first buffer of a recording.
        var pendingLive: (@MainActor @Sendable () -> Void)?
    }
    private let state = Mutex(State())

    func reset() { state.withLock { $0.samples = []; $0.levels = [] } }   // not keepingCapacity: one long session would pin its peak
    func take() -> [Float] { state.withLock { s in defer { s.samples = [] }; return s.samples } }
    var count: Int { state.withLock { $0.samples.count } }
    func slice(_ range: Range<Int>) -> [Float] { state.withLock { Array($0.samples[range]) } }
    func recentLevels(_ n: Int) -> [Float] { state.withLock { Array($0.levels.suffix(n)) } }

    func awaitLive(_ live: @escaping @MainActor @Sendable () -> Void) { state.withLock { $0.pendingLive = live } }

    /// From the tap: adds a piece, and says it is live if this is the first.
    func append(_ chunk: UnsafeBufferPointer<Float>, level: Float) {
        let live = state.withLock { s in
            s.samples.append(contentsOf: chunk)
            s.levels.append(level)
            defer { s.pendingLive = nil }
            return s.pendingLive
        }
        if let live { DispatchQueue.main.async(execute: live) }
    }
}

/// The audio engine and everything about the running session, on a queue of its own: starting the
/// input takes about half a second, and a Bluetooth microphone can take seconds.
actor AudioCapture {
    private let engine = AVAudioEngine()
    private let queue = DispatchSerialQueue(label: "ownscribe.audio", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let buffer: CaptureBuffer
    /// Device changes come in bursts (Bluetooth): only the latest one restarts the input.
    private let restarts = Mutex(0)

    /// Recording, from which microphone (kept for restarts), and whom to tell if it is gone.
    private var running = false
    private var runningUID: String?
    private var lost: (@MainActor @Sendable () -> Void)?

    init(buffer: CaptureBuffer) {
        self.buffer = buffer
        // Headsets come and go, and a Bluetooth mic switches profile when opened: the engine stops
        // on any such change. Pick the new input up and keep recording into the same buffer.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            let mine = self.restarts.withLock { $0 += 1; return $0 }
            self.run { c in
                guard mine == c.restarts.withLock({ $0 }) else { return }
                c.restart()
            }
        }
    }

    /// Runs `work` on the capture's queue after everything asked for before, in order (a `Task`
    /// would not keep that order between a start and the stop that follows it).
    nonisolated func run(_ work: @escaping @Sendable (isolated AudioCapture) -> Void) {
        queue.async { self.assumeIsolated { work($0) } }
    }

    func start(uid: String?, onLive: @escaping @MainActor @Sendable () -> Void,
               onLost: @escaping @MainActor @Sendable () -> Void) throws {
        running = true
        runningUID = uid
        lost = onLost
        buffer.awaitLive(onLive)
        do { try begin(uid: uid) } catch { stop(); throw error }
    }

    /// After a device change: the same microphone, or the default if it is gone; if none, says so.
    private func restart() {
        guard running else { return }
        do { try begin(uid: runningUID) } catch {
            if let lost { DispatchQueue.main.async(execute: lost) }
        }
    }

    func stop() {
        running = false
        lost = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Tap the current input and run the engine.
    private func begin(uid: String?) throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)   // a tap left by a start that failed late: installing over it raises
        // The microphone chosen in the menu, else the system's default now. The engine lives as long as
        // the app and keeps the last device it was given, so it is set each time: back to the default
        // too, and away from a device that was unplugged. Only when it differs, as switching restarts
        // the engine through a configuration change.
        let wanted = uid.flatMap(Microphones.device(uid:))?.id ?? Microphones.defaultInputID
        if var id = wanted, let unit = input.audioUnit {
            var current = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &current, &size)
            if current != id {
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                     &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            }
        }
        let format = input.outputFormat(forBus: 0)
        // A device gone mid-switch reports 0 Hz: installing a tap with that format raises, which Swift can't catch.
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = Converter(from: format) else { throw RecorderError.noInput }
        let buffer = self.buffer
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { pcm, _ in
            converter.convert(pcm) { chunk, level in buffer.append(chunk, level: level) }
        }
        engine.prepare()
        try engine.start()
    }
}

/// Turns the input's buffers into 16 kHz mono and measures their loudness. One per tap: a restart
/// builds a new one, and only that tap's thread uses it.
private final class Converter: Sendable {
    private let converter: Mutex<AVAudioConverter>   // uncontended: it is here to say who owns it

    init?(from format: AVAudioFormat) {
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Transcriber.sampleRate), channels: 1, interleaved: false)!
        guard let c = AVAudioConverter(from: format, to: target) else { return nil }
        converter = Mutex(c)
    }

    func convert(_ buffer: AVAudioPCMBuffer, _ deliver: (UnsafeBufferPointer<Float>, Float) -> Void) {
        converter.withLock { converter in
            let target = converter.outputFormat
            let ratio = target.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var fed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let ch = out.floatChannelData else { return }
            let chunk = UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength))
            var sum: Float = 0
            for x in chunk { sum += x * x }
            let rms = sqrt(sum / Float(max(chunk.count, 1)))
            let level = min(1, max(0, (20 * log10(max(rms, 1e-6)) + 55) / 45))  // -55…-10 dBFS -> 0…1
            deliver(chunk, level)
        }
    }
}

/// Decode any audio file to 16 kHz mono Float32 (used by the `--transcribe` CLI mode).
func loadAudioFile(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Transcriber.sampleRate), channels: 1, interleaved: false)!
    let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: src)
    let converter = AVAudioConverter(from: file.processingFormat, to: target)!
    let capacity = AVAudioFrameCount(Double(file.length) * Double(Transcriber.sampleRate) / file.processingFormat.sampleRate) + 1024
    let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
    var fed = false
    var error: NSError?
    converter.convert(to: out, error: &error) { _, status in
        if fed { status.pointee = .endOfStream; return nil }
        fed = true
        status.pointee = .haveData
        return src
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
}

/// Debugging aid, off unless turned on by hand:
///   defaults write me.krasnoperov.ownscribe saveRecordings -bool true
/// Each dictation is kept as Application Support/Ownscribe/Recordings/<time>.wav (16 kHz mono) with its text beside it.
enum RecordingArchive {
    static var isOn: Bool { UserDefaults.standard.bool(forKey: "saveRecordings") }
    static let dir = AppPaths.root.appendingPathComponent("Recordings", isDirectory: true)

    static func save(_ samples: [Float], text: String) {
        guard isOn, !samples.isEmpty else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = dir.appendingPathComponent(f.string(from: Date()))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Transcriber.sampleRate), channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            let file = try AVAudioFile(forWriting: base.appendingPathExtension("wav"), settings: format.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
            try text.write(to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        } catch {
            NSLog("saveRecordings: \(error)")
        }
    }
}
