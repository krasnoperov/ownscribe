import Foundation

/// The speech model chosen in Settings: installs it if needed, loads and warms it up, and does it
/// again when the choice changes or a recognition gets stuck. Reports progress to `AppStatus`
/// (Settings, the pill) and through `onChange` (the menu). Main thread.
@MainActor
final class ModelLoader {
    enum State: Equatable {
        case loading(String)   // what it is doing, with the percent when there is one
        case ready
        case failed(String)
    }

    private(set) var state = State.loading("Loading the model…")
    /// nil until a model is loaded.
    private(set) var recognizer: Recognizer?

    var onChange: () -> Void = {}
    /// Loaded; `slow` when it took long enough that someone may be waiting.
    var onReady: (_ id: ModelID, _ slow: Bool) -> Void = { _, _ in }
    var onFailed: (_ id: ModelID, _ message: String) -> Void = { _, _ in }

    private var task: Task<Void, Never>?

    func load() {
        task?.cancel()
        recognizer = nil
        let id = Settings.shared.model
        set(.loading("Loading \(id.title)…"), what: "Loading \(id.title)…", fraction: nil)
        let began = Date()
        task = Task { @MainActor [weak self] in
            do {
                // Progress goes to the menu and Settings, not the pill: loading is usually a second,
                // and a pill nobody asked for looks stuck.
                let engine = try await ModelStore.load(id) { what, fraction in
                    DispatchQueue.main.async {
                        guard let self, Settings.shared.model == id, case .loading(let shown) = self.state else { return }
                        // A download reports every few kilobytes: act only when the visible percent changes.
                        let text = fraction.map { "\(what) · \(Int($0 * 100))%" } ?? what
                        guard text != shown else { return }
                        self.set(.loading(text), what: what, fraction: fraction)
                    }
                }
                guard let self, Settings.shared.model == id, !Task.isCancelled else { return }
                self.recognizer = Recognizer(engine: engine)
                self.set(.ready, what: nil, fraction: nil)
                self.onReady(id, Date().timeIntervalSince(began) > 5)
            } catch {
                guard let self, Settings.shared.model == id, !Task.isCancelled else { return }
                let message = error.localizedDescription
                self.set(.failed(message), what: "Failed to load: \(message)", fraction: nil)
                self.onFailed(id, message)
            }
        }
    }

    private func set(_ state: State, what: String?, fraction: Double?) {
        self.state = state
        AppStatus.shared.loading = what
        AppStatus.shared.fraction = fraction
        onChange()
    }
}
