import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    // Menu-bar-only accessory app (no Dock icon, never steals focus)
    app.setActivationPolicy(.accessory)

    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
