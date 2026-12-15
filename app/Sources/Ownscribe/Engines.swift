import CoreML
import FluidAudio
import Foundation
import Synchronization

/// Anything that turns 16 kHz mono samples into text. Called on one serial background queue (a
/// `Recognizer`'s), never two calls at once: that is what makes passing one between threads safe.
protocol SpeechEngine: AnyObject, Sendable {
    /// `glossary`: terms to steer the decoding toward. The text still goes through `Glossary.apply`.
    func transcribe(_ samples: [Float], glossary: Glossary) throws -> String
}

extension Transcriber: SpeechEngine {}

/// The speech models the app can use, by the name Settings keeps. Everything else about a model
/// is in its `SpeechModel`: adding one is a case here, a line in `model`, and its own type.
enum ModelID: String, CaseIterable, Identifiable {
    case parakeet, gigaam  // the first is the default
    var id: String { rawValue }

    var model: SpeechModel {
        switch self {
        case .parakeet: ParakeetModel()
        case .gigaam: GigaAMModel()
        }
    }

    var title: String { model.title }
    var tagline: String { model.tagline }
    var facts: String { model.facts }
    var source: String { model.source }
    var sourceURL: URL { model.sourceURL }
}

/// One speech model: what to tell the user about it, where its files live, and how to get it running.
protocol SpeechModel {
    var title: String { get }
    /// One line that tells the models apart, for the menu.
    var tagline: String { get }
    /// What the developers state, for under the picker.
    var facts: String { get }
    var source: String { get }
    var sourceURL: URL { get }
    /// Roughly what a download costs before it is on disk.
    var downloadSize: String { get }
    /// Its folder: removing it removes the model.
    func directory() throws -> URL
    var isInstalled: Bool { get }
    /// Downloads or assembles it if needed, and loads it. Progress: what it is doing, and how far.
    func load(progress: @escaping ModelStore.Progress) async throws -> SpeechEngine
}

/// Sber's GigaAM-v4, assembled on this Mac from the original weights by a recipe in the app.
struct GigaAMModel: SpeechModel {
    let title = "GigaAM-v4"
    let tagline = "Best for Russian, also English"
    let facts = "Sber’s model: 238M parameters, 58,000 hours of labelled speech. Sber reports 6.0% word error rate on Russian (Whisper large-v3: 16.0%) and 7.3% on English. MIT."
    let source = "ai-sage/GigaAM-v4 · MIT"
    let sourceURL = URL(string: "https://huggingface.co/ai-sage/GigaAM-v4")!
    let downloadSize = "≈0.5 GB"

    /// The recipe is ~80 KB of JSON and does not change while the app runs: decode it once, so
    /// Settings can check what is installed with a file-exists call.
    private static let installer = Result { try makeInstaller() }

    /// From the recipe in the app (or OWNSCRIBE_RECIPES, for development).
    static func makeInstaller() throws -> ModelInstaller {
        let recipes = ProcessInfo.processInfo.environment["OWNSCRIBE_RECIPES"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.resourceURL!.appendingPathComponent("Recipes")
        return try ModelInstaller(recipeDir: recipes.appendingPathComponent("gigaam-v4-rnnt"))
    }

    /// The assembled model's files (or OWNSCRIBE_MODELS, for development).
    static func modelFiles() throws -> URL {
        if let dir = ProcessInfo.processInfo.environment["OWNSCRIBE_MODELS"] { return URL(fileURLWithPath: dir) }
        return try installer.get().installDir
    }

    func directory() throws -> URL { try Self.installer.get().installDir.deletingLastPathComponent() }
    var isInstalled: Bool { (try? Self.installer.get().isInstalled) ?? false }

    func load(progress: @escaping ModelStore.Progress) async throws -> SpeechEngine {
        let installer = try Self.installer.get()
        if !installer.isInstalled { try await installer.install(progress: progress) }
        progress(ModelStore.preparing, nil)
        let dir = try Self.modelFiles()
        return try await ModelStore.background { try Transcriber(modelDir: dir) }
    }
}

/// NVIDIA's Parakeet TDT v3 (Ultra), prebuilt for Core ML and fetched by FluidAudio.
struct ParakeetModel: SpeechModel {
    let title = "Parakeet Ultra"
    let tagline = "25 European languages"
    let facts = "NVIDIA Parakeet TDT v3, post-trained by moondream. Reported word error rate: 2.1% on English (LibriSpeech clean), 11.7% across 24 languages (FLEURS). CC-BY-4.0."
    let source = "FluidInference/parakeet-ultra-coreml · CC-BY-4.0"
    let sourceURL = URL(string: "https://huggingface.co/FluidInference/parakeet-ultra-coreml")!
    let downloadSize = "≈0.6 GB"

    func directory() throws -> URL { ParakeetEngine.directory }
    var isInstalled: Bool { ParakeetEngine.isInstalled }
    func load(progress: @escaping ModelStore.Progress) async throws -> SpeechEngine {
        try await ParakeetEngine.load(progress: progress)
    }
}

/// What every model has in common: removing, measuring, loading and warming up.
enum ModelStore {
    /// What it is doing, and how far (nil: no telling). Called from any thread.
    typealias Progress = @Sendable (String, Double?) -> Void

    /// Slow only the first time after the app or the model changes; macOS caches the result.
    static let preparing = "Compiling for the Neural Engine…"

    static func isInstalled(_ id: ModelID) -> Bool { id.model.isInstalled }

    static func remove(_ id: ModelID) throws {
        let dir = try id.model.directory()
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    /// Bytes the model takes on disk, or nil when it isn't there.
    static func diskSize(_ id: ModelID) -> Int64? {
        guard isInstalled(id), let dir = try? id.model.directory(),
              let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return nil }
        var total: Int64 = 0
        for case let url as URL in files {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    static func downloadSize(_ id: ModelID) -> String { id.model.downloadSize }

    /// Gets the model ready, then warms it up so the first dictation is as quick as the rest.
    static func load(_ id: ModelID, progress: @escaping Progress) async throws -> SpeechEngine {
        let engine = try await id.model.load(progress: progress)
        progress("Warming up", nil)
        // A second of silence takes milliseconds. One that never comes back means Core ML is stuck:
        // better a failed load, with Retry, than "Loading" for good.
        _ = try await background(limit: Timing.warmUpLimit) {
            try engine.transcribe([Float](repeating: 0, count: Transcriber.sampleRate), glossary: .empty)
        }
        return engine
    }

    struct NotResponding: LocalizedError {
        var errorDescription: String? { "The speech model stopped responding. Quitting and reopening Ownscribe may help." }
    }

    /// Runs blocking work off the main thread. With a `limit`, gives up waiting after that long and
    /// throws `NotResponding`; the work itself can't be stopped and is left to finish on its own.
    static func background<T: Sendable>(limit: TimeInterval? = nil, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            let answered = Mutex(false)
            let answer: @Sendable (Result<T, Error>) -> Void = { result in
                if answered.withLock({ done in defer { done = true }; return !done }) { cont.resume(with: result) }
            }
            DispatchQueue.global(qos: .userInitiated).async { answer(Result { try work() }) }
            if let limit {
                DispatchQueue.global().asyncAfter(deadline: .now() + limit) { answer(.failure(NotResponding())) }
            }
        }
    }
}

/// Parakeet Ultra through FluidAudio (Core ML; encoder on the Neural Engine).
/// Sendable as it is: all it holds is FluidAudio's manager, an actor.
final class ParakeetEngine: SpeechEngine {
    static let version = AsrModelVersion.ultra
    static let directory = AsrModels.defaultCacheDirectory(for: version)
    static var isInstalled: Bool { AsrModels.modelsExist(at: directory, version: version) }

    private let manager: AsrManager
    /// Per-token bonus for glossary terms. FluidAudio's default, 4.5, changed 3 of 49 of the author's
    /// dictations for the worse with a 7-term glossary (3.0 still one); 2.0 changed none and kept its fixes.
    static let glossaryWeight: Float = 2
    /// The glossary FluidAudio was last given.
    private let given = Mutex(Glossary.empty)

    private init(manager: AsrManager) { self.manager = manager }

    static func load(progress: @escaping ModelStore.Progress) async throws -> ParakeetEngine {
        let models = try await AsrModels.downloadAndLoad(version: version) { p in
            switch p.phase {
            case .listing: progress("Parakeet: listing files", nil)
            case .downloading: progress("Downloading Parakeet Ultra", p.fractionCompleted)
            case .compiling: progress(ModelStore.preparing, nil)
            }
        }
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        return ParakeetEngine(manager: manager)
    }

    func transcribe(_ samples: [Float], glossary: Glossary) throws -> String {
        // Parakeet wants at least a second of audio; pad short phrases with silence.
        var audio = samples
        if audio.count < Transcriber.sampleRate { audio += [Float](repeating: 0, count: Transcriber.sampleRate - audio.count) }
        let box = Mutex<Result<String, Error>?>(nil)
        let done = DispatchSemaphore(value: 0)
        let manager = self.manager
        // FluidAudio's own decode-time hotword bias; it takes terms of three letters or more.
        let terms = given.withLock { given in
            defer { given = glossary }
            return given == glossary ? nil : glossary.terms.map {
                CustomVocabularyTerm(text: $0.text, weight: ParakeetEngine.glossaryWeight, aliases: $0.aliases.isEmpty ? nil : $0.aliases)
            }
        }
        Task.detached {
            do {
                if let terms { await manager.setCustomVocabulary(terms) }
                var state = TdtDecoderState.make()
                let r = try await manager.transcribe(audio, decoderState: &state)
                box.withLock { $0 = .success(r.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            } catch {
                box.withLock { [error] in $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        return try box.withLock { $0! }.get()
    }
}
