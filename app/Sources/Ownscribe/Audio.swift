import AVFoundation
import CoreAudio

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
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr else { return nil }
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

/// Microphone capture to 16 kHz mono Float32. The engine runs only while recording.
/// What a dictation needs from the microphone: 16 kHz mono samples, gathered from `start` until `stop`.
protocol AudioSource: AnyObject {
    var preferredUID: String? { get set }
    var isRecording: Bool { get }
    /// Samples so far.
    var count: Int { get }
    /// `onLive` with the first sound, `onError` if the microphone can't start; both on the main thread.
    func start(onLive: @escaping () -> Void, onError: @escaping (Error) -> Void)
    /// Everything recorded since `start`.
    func stop() -> [Float]
    func discard()
    func slice(_ range: Range<Int>) -> [Float]
    func recentLevels(_ n: Int) -> [Float]
}

extension Recorder: AudioSource {}

enum RecorderError: LocalizedError {
    case noInput
    var errorDescription: String? { "no microphone is available" }
}

final class Recorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var levels: [Float] = []
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Transcriber.sampleRate), channels: 1, interleaved: false)!
    /// Main thread only.
    private(set) var isRecording = false
    /// Main thread only: bumps on every start, so a late failure of an earlier start leaves a later one alone.
    private var generation = 0
    /// Device changes come in bursts (Bluetooth): only the latest one restarts the input. Behind `lock`.
    private var restarts = 0

    /// Engine work runs here, off the main thread: starting the input takes about half a second.
    private let queue = DispatchQueue(label: "ownscribe.audio", qos: .userInteractive)

    /// `queue`'s own view of the session, so a device change never reads the main thread's flag.
    private var running = false
    /// The microphone this session started with, kept for restarts; `queue` only.
    private var runningUID: String?

    /// Waiting for the first buffer; guarded by `lock`.
    private var pendingLive: (() -> Void)?

    /// UID of the microphone to use; nil follows the system's default input. Set on the main thread, read when recording starts.
    var preferredUID: String?

    /// Called on the main thread when the input changed and could not be restarted.
    var onLost: () -> Void = {}

    init() {
        // Headsets come and go, and a Bluetooth mic switches profile when opened: the engine stops
        // on any such change. Pick the new input up and keep recording into the same buffer.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            let mine = self.lock.withLock { self.restarts += 1; return self.restarts }
            self.queue.async {
                guard self.running, mine == self.lock.withLock({ self.restarts }) else { return }
                do { try self.begin(uid: self.runningUID, onLive: nil) } catch {
                    DispatchQueue.main.async { self.onLost() }
                }
            }
        }
    }

    /// Starts capture in the background. `onLive` fires on the main thread with the first audio buffer,
    /// `onError` if the microphone can't start.
    func start(onLive: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        guard !isRecording else { return }
        isRecording = true
        generation += 1
        let gen = generation
        lock.withLock { samples = []; levels.removeAll() }   // not keepingCapacity: one long session would pin its peak
        let uid = preferredUID   // read here: the property belongs to the main thread
        queue.async { [self] in
            running = true
            runningUID = uid
            do { try begin(uid: uid, onLive: onLive) } catch {
                stopEngine()
                DispatchQueue.main.async {
                    guard self.generation == gen else { return }   // a later start owns the flag now
                    self.isRecording = false
                    onError(error)
                }
            }
        }
    }

    /// On `queue`: tap the current input and run the engine.
    private func begin(uid: String?, onLive: (() -> Void)?) throws {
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
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInput }
        // Captured by this tap alone: a restart builds a new one for the new tap, so nothing is shared.
        let converter = AVAudioConverter(from: format, to: target)
        if let onLive { lock.withLock { pendingLive = onLive } }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, let converter else { return }
            self.append(buffer, converter)
            // The first buffer, even if a restart replaced the tap before it came.
            if let live = self.lock.withLock({ () -> (() -> Void)? in defer { self.pendingLive = nil }; return self.pendingLive }) {
                DispatchQueue.main.async(execute: live)
            }
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops capture and returns everything recorded since `start`. Doesn't wait: the audio is already
    /// in the buffer, and the engine stops on `queue` after any start or restart still in progress
    /// (a Bluetooth microphone can take seconds), so the microphone is never left running.
    func stop() -> [Float] {
        guard isRecording else { return [] }
        isRecording = false
        let all = lock.withLock { defer { samples = [] }; return samples }
        queue.async { [self] in stopEngine() }
        return all
    }

    /// Stops capture and throws the audio away.
    func discard() { _ = stop() }

    /// On `queue`.
    private func stopEngine() {
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    var count: Int { lock.withLock { samples.count } }

    func slice(_ range: Range<Int>) -> [Float] { lock.withLock { Array(samples[range]) } }

    /// Recent loudness values (0…1), one per ~64 ms buffer.
    func recentLevels(_ n: Int) -> [Float] {
        lock.withLock { Array(levels.suffix(n)) }
    }

    private func append(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter) {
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
        lock.withLock {
            samples.append(contentsOf: chunk)
            levels.append(level)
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
