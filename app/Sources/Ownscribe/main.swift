import AppKit

AppPaths.migrate()
try CLI.runIfRequested()   // a development command runs and exits here

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
