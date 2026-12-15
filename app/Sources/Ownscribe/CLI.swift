import AppKit
import CoreML
import Synchronization

/// The command-line modes, for development: installing a model, transcribing files, showing the pill.
/// Each runs to the end and exits; with none asked for, the app starts as usual.
@MainActor
enum CLI {
    static func runIfRequested() throws {
        let args = CommandLine.arguments
        // CLI: Ownscribe --install-model [--source DIR]   (DIR = folder with the official files, skips the download)
        if args.contains("--install-model") {
            let source = args.firstIndex(of: "--source").map { URL(fileURLWithPath: args[$0 + 1]) }
            let installer = try GigaAMModel.makeInstaller()
            let t = Date()
            let last = Mutex("")
            var failure: Error?
            do {
                try runBlocking {
                    try await installer.install(sourceDir: source) { what, f in
                        let line = f.map { "\(what) \(Int($0 * 100))%" } ?? what
                        if last.withLock({ old in defer { old = line }; return old != line }) { print(line) }
                    }
                }
            } catch { failure = error }
            if let failure { print("error: \(failure.localizedDescription)"); exit(1) }
            print(String(format: "installed to %@ in %.1fs", installer.installDir.path, Date().timeIntervalSince(t)))
            exit(0)
        }


        // CLI: Ownscribe --transcribe a.wav b.wav ...   [--model gigaam|parakeet] [--units ane|gpu|cpu]
        //      [--glossary FILE | --no-glossary]   (default: the app's glossary.txt)
        if let i = args.firstIndex(of: "--transcribe") {
            var units = MLComputeUnits.cpuAndNeuralEngine
            if let u = args.firstIndex(of: "--units"), u + 1 < args.count {
                units = ["gpu": .cpuAndGPU, "cpu": .cpuOnly][args[u + 1]] ?? .cpuAndNeuralEngine
            }
            let files = args[(i + 1)...].prefix { !$0.hasPrefix("--") }
            var t = Date()
            let model = args.firstIndex(of: "--model").flatMap { ModelID(rawValue: args[$0 + 1]) } ?? .parakeet
            let tr: SpeechEngine = model == .gigaam
                ? try Transcriber(modelDir: try GigaAMModel.modelFiles(), computeUnits: units)
                : try runBlocking { try await ParakeetEngine.load { what, _ in print(what) } }
            print(String(format: "load %.2fs", Date().timeIntervalSince(t)))
            let glossary = args.contains("--no-glossary") ? .empty
                : args.firstIndex(of: "--glossary").map { GlossaryFile(url: URL(fileURLWithPath: args[$0 + 1])).current() }
                ?? GlossaryFile.shared.current()
            print("glossary: \(glossary.terms.count) terms")
            for f in files {
                let audio = try loadAudioFile(URL(fileURLWithPath: f))
                t = Date()
                let text = glossary.apply(to: try tr.transcribe(audio, glossary: glossary))
                print(String(format: "%@ %.1fs audio -> %.0f ms\n  %@", (f as NSString).lastPathComponent,
                             Double(audio.count) / Double(Transcriber.sampleRate), Date().timeIntervalSince(t) * 1000, text))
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
    }

    /// Runs async work to the end from the main thread, which it blocks: fine for a command, never in
    /// the app. The work must not need the main actor, or it would wait on the thread waiting for it.
    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let result = Mutex<Result<T, Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let r: Result<T, Error>
            do { r = .success(try await work()) } catch { r = .failure(error) }
            result.withLock { $0 = r }
            done.signal()
        }
        done.wait()
        return try result.withLock { $0! }.get()
    }
}
