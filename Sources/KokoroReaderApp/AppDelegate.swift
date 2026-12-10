import AppKit
import Carbon
import KokoroReaderCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var engine: ReadingEngine!
    private var hotkeyManager: GlobalHotkeyManager!
    private var highlightCoordinator: DualTrackHighlightCoordinator!
    private var menuBarController: MenuBarController!

    private var primaryHotkeyID: UInt32?
    private var speedHotkeyIDs: [UInt32] = []
    private var areSpeedHotkeysActive = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prompt once for Accessibility permission if not already trusted
        if !AXHelpers.isAccessibilityTrusted(prompt: true) {
            NSLog("[KokoroReader] Accessibility permission not yet granted; user prompted.")
        }

        let settings = ReaderSettings.load()

        engine = ReadingEngine(
            settings: settings,
            captureManager: CaptureManager()
        )

        highlightCoordinator = DualTrackHighlightCoordinator(engine: engine)
        menuBarController = MenuBarController(engine: engine, highlightCoordinator: highlightCoordinator)

        engine.addObserver { [weak self] snapshot in
            self?.highlightCoordinator.handle(snapshot: snapshot)
            self?.menuBarController.handle(snapshot: snapshot)
            self?.updateSpeedHotkeys(active: snapshot.state.isActive)
        }

        hotkeyManager = GlobalHotkeyManager()
        primaryHotkeyID = hotkeyManager.register(
            keyCode: UInt32(kVK_Escape),
            modifiers: UInt32(optionKey)
        ) { [weak self] in
            self?.engine.toggleReadingFromHotkey()
        }

        if primaryHotkeyID == nil {
            NSLog("[KokoroReader] Failed to register Option+Esc hotkey.")
            highlightCoordinator.hudController.showTransientStatus("Could not register Option+Esc hotkey")
        } else {
            NSLog("[KokoroReader] Started cleanly. Press Option+Esc to read selected text.")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        areSpeedHotkeysActive = false
        speedHotkeyIDs.removeAll()
        primaryHotkeyID = nil
        hotkeyManager?.unregisterAll()
        engine?.stop()
    }

    // MARK: - Active-Session Speed Hotkeys

    private func updateSpeedHotkeys(active: Bool) {
        guard active != areSpeedHotkeysActive else { return }
        areSpeedHotkeysActive = active

        if active {
            let optionMod = UInt32(optionKey)
            let bindings: [(label: String, keyCode: UInt32, action: () -> Void)] = [
                ("Option+-", UInt32(kVK_ANSI_Minus), { [weak self] in
                    self?.handleSpeedShortcut(delta: -ReaderSettings.speedStep)
                }),
                ("Option+=", UInt32(kVK_ANSI_Equal), { [weak self] in
                    self?.handleSpeedShortcut(delta: ReaderSettings.speedStep)
                }),
                ("Option+0", UInt32(kVK_ANSI_0), { [weak self] in
                    self?.handleResetSpeedShortcut()
                })
            ]

            for binding in bindings {
                if let id = hotkeyManager.register(
                    keyCode: binding.keyCode,
                    modifiers: optionMod,
                    onTrigger: binding.action
                ) {
                    speedHotkeyIDs.append(id)
                } else {
                    NSLog("[KokoroReader] Warning: Could not register active-session speed hotkey \(binding.label).")
                }
            }
        } else {
            for id in speedHotkeyIDs {
                hotkeyManager.unregister(id: id)
            }
            speedHotkeyIDs.removeAll()
        }
    }

    private func handleSpeedShortcut(delta: Double) {
        guard engine.state.isActive else { return }
        let newSpeed = engine.adjustSpeed(by: delta)
        let hint: String?
        if newSpeed <= ReaderSettings.minSpeed + 0.0001 {
            hint = "Min"
        } else if newSpeed >= ReaderSettings.maxSpeed - 0.0001 {
            hint = "Max"
        } else {
            hint = nil
        }
        highlightCoordinator.showSpeedFeedback(speed: newSpeed, hint: hint)
    }

    private func handleResetSpeedShortcut() {
        guard engine.state.isActive else { return }
        let newSpeed = engine.resetSpeed()
        highlightCoordinator.showSpeedFeedback(speed: newSpeed, hint: "Reset")
    }
}
