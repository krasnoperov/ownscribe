import AppKit

// Top-level code runs on the main thread: say so, for the main-actor types it starts.
try MainActor.assumeIsolated {
    AppPaths.migrate()
    try CLI.runIfRequested()   // a development command runs and exits here

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
