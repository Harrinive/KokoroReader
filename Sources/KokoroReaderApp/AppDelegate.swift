import AppKit
import KokoroReaderCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var engine: ReadingEngine!
    private var hotkeyManager: GlobalHotkeyManager!
    private var highlightCoordinator: DualTrackHighlightCoordinator!
    private var menuBarController: MenuBarController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prompt once for Accessibility permission if not already trusted
        if !AXHelpers.isAccessibilityTrusted(prompt: true) {
            NSLog("[KokoroReader] Accessibility permission not yet granted; user prompted.")
        }

        let settings = ReaderSettings.load()
        let ttsProvider = KokoroFastAPIProvider(baseURL: settings.baseURL)

        engine = ReadingEngine(
            settings: settings,
            captureManager: CaptureManager(),
            ttsProvider: ttsProvider
        )

        highlightCoordinator = DualTrackHighlightCoordinator(engine: engine)
        menuBarController = MenuBarController(engine: engine, highlightCoordinator: highlightCoordinator)

        engine.addObserver { [weak self] snapshot in
            self?.highlightCoordinator.handle(snapshot: snapshot)
            self?.menuBarController.handle(snapshot: snapshot)
        }

        hotkeyManager = GlobalHotkeyManager()
        let ok = hotkeyManager.register { [weak self] in
            self?.engine.toggleReadingFromHotkey()
        }
        if !ok {
            NSLog("[KokoroReader] Failed to register Option+Esc hotkey.")
            highlightCoordinator.hudController.showTransientStatus("Could not register Option+Esc hotkey")
        } else {
            NSLog("[KokoroReader] Started cleanly. Press Option+Esc to read selected text.")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager?.unregister()
        engine?.stop()
    }
}
