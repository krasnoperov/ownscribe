import CoreML
import FluidAudio
import Foundation

/// Anything that turns 16 kHz mono samples into text. Called on one serial background queue.
protocol SpeechEngine: AnyObject {
    func transcribe(_ samples: [Float]) throws -> String
}

extension Transcriber: SpeechEngine {}

/// The speech models the app can use.
enum ModelID: String, CaseIterable, Identifiable {
    case parakeet, gigaam  // the first is the default
    var id: String { rawValue }

    var title: String {
        switch self {
        case .gigaam: "GigaAM-v4"
        case .parakeet: "Parakeet Ultra"
        }
    }

    /// One line that tells the models apart, for the menu.
    var tagline: String {
        switch self {
        case .gigaam: "Best for Russian, also English"
        case .parakeet: "25 European languages"
        }
    }

    /// What the developers state, for under the picker.
    var facts: String {
        switch self {
        case .gigaam: "Sber’s model: 238M parameters, 58,000 hours of labelled speech. Sber reports 6.0% word error rate on Russian (Whisper large-v3: 16.0%) and 7.3% on English. MIT."
        case .parakeet: "NVIDIA Parakeet TDT v3, post-trained by moondream. Reported word error rate: 2.1% on English (LibriSpeech clean), 11.7% across 24 languages (FLEURS). CC-BY-4.0."
        }
    }

    var summary: String {
        switch self {
        case .gigaam: "Russian and English, most accurate for Russian. ≈0.5 GB, assembled on this Mac from the original weights."
        case .parakeet: "25 European languages, strong English. ≈0.6 GB, prebuilt Core ML."
        }
    }

    var source: String {
        switch self {
        case .gigaam: "ai-sage/GigaAM-v4 · MIT"
        case .parakeet: "FluidInference/parakeet-ultra-coreml · CC-BY-4.0"
        }
    }

    var sourceURL: URL {
        switch self {
        case .gigaam: URL(string: "https://huggingface.co/ai-sage/GigaAM-v4")!
        case .parakeet: URL(string: "https://huggingface.co/FluidInference/parakeet-ultra-coreml")!
        }
    }
}

/// Install / remove / load for every model, hiding where each keeps its files.
enum ModelStore {
    typealias Progress = (String, Double?) -> Void

    /// The recipe is ~80 KB of JSON and does not change while the app runs: decode it once, so
    /// Settings can check what is installed with a file-exists call.
    private static let gigaam = Result { try makeInstaller() }

    /// GigaAM's installer, from the recipe in the app (or OWNSCRIBE_RECIPES, for development).
    static func makeInstaller() throws -> ModelInstaller {
        let recipes = ProcessInfo.processInfo.environment["OWNSCRIBE_RECIPES"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.resourceURL!.appendingPathComponent("Recipes")
        return try ModelInstaller(recipeDir: recipes.appendingPathComponent("gigaam-v4-rnnt"))
    }

    /// Where GigaAM's files are (or OWNSCRIBE_MODELS, for development).
    static func gigaamDirectory() throws -> URL {
        if let dir = ProcessInfo.processInfo.environment["OWNSCRIBE_MODELS"] { return URL(fileURLWithPath: dir) }
        return try gigaam.get().installDir
    }

    static func isInstalled(_ id: ModelID) -> Bool {
        switch id {
        case .gigaam: (try? gigaam.get().isInstalled) ?? false
        case .parakeet: ParakeetEngine.isInstalled
        }
    }

    static func directory(_ id: ModelID) throws -> URL {
        switch id {
        case .gigaam: try gigaam.get().installDir.deletingLastPathComponent()
        case .parakeet: ParakeetEngine.directory
        }
    }

    static func remove(_ id: ModelID) throws {
        let dir = try directory(id)
        if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }

    /// Bytes the model takes on disk, or nil when it isn't there.
    static func diskSize(_ id: ModelID) -> Int64? {
        guard isInstalled(id), let dir = try? directory(id),
              let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return nil }
        var total: Int64 = 0
        for case let url as URL in files {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    /// Roughly what a download costs before it is on disk.
    static func downloadSize(_ id: ModelID) -> String {
        switch id { case .gigaam: "≈0.5 GB"; case .parakeet: "≈0.6 GB" }
    }

    /// Slow only the first time after the app or the model changes; macOS caches the result.
    static let preparing = "Compiling for the Neural Engine…"

    /// Downloads/assembles the model if needed, then loads it and warms it up.
    static func load(_ id: ModelID, progress: @escaping Progress) async throws -> SpeechEngine {
        let engine: SpeechEngine
        switch id {
        case .gigaam:
            let installer = try gigaam.get()
            if !installer.isInstalled { try await installer.install(progress: progress) }
            progress(ModelStore.preparing, nil)
            let dir = try gigaamDirectory()
            engine = try await background { try Transcriber(modelDir: dir) }
        case .parakeet:
            engine = try await ParakeetEngine.load(progress: progress)
        }
        progress("Warming up", nil)
        _ = try await background { try engine.transcribe([Float](repeating: 0, count: 16000)) }
        return engine
    }

    private static func background<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(with: Result { try work() }) }
        }
    }
}

/// Parakeet Ultra through FluidAudio (Core ML; encoder on the Neural Engine).
final class ParakeetEngine: SpeechEngine {
    static let version = AsrModelVersion.ultra
    static let directory = AsrModels.defaultCacheDirectory(for: version)
    static var isInstalled: Bool { AsrModels.modelsExist(at: directory, version: version) }

    private let manager: AsrManager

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

    func transcribe(_ samples: [Float]) throws -> String {
        // Parakeet wants at least a second of audio; pad short phrases with silence.
        var audio = samples
        if audio.count < 16_000 { audio += [Float](repeating: 0, count: 16_000 - audio.count) }
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        let manager = self.manager
        Task.detached {
            do {
                var state = TdtDecoderState.make()
                let r = try await manager.transcribe(audio, decoderState: &state)
                box.value = .success(r.text.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                box.value = .failure(error)
            }
            done.signal()
        }
        done.wait()
        return try box.value!.get()
    }

    private final class ResultBox: @unchecked Sendable { var value: Result<String, Error>? }
}
