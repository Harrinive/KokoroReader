import AppKit
import KokoroReaderCore

/// Manages the macOS menu bar status item, dynamic Kokoro voice/speed menus,
/// playback toggles, and live service/permission status indicators.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private weak var engine: ReadingEngine?

    private var availableVoices: [VoiceDescriptor] = [
        VoiceDescriptor(id: "af_heart", name: "af_heart"),
        VoiceDescriptor(id: "af_bella", name: "af_bella"),
        VoiceDescriptor(id: "af_sky", name: "af_sky"),
        VoiceDescriptor(id: "am_adam", name: "am_adam"),
        VoiceDescriptor(id: "bf_emma", name: "bf_emma")
    ]
    private var isServiceHealthy: Bool? = nil
    private var lastState: SessionState = .idle

    private static let speedPresets: [Double] = [0.75, 0.9, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0]
    private static let featuredVoiceIDs: [String] = [
        "af_heart", "af_bella", "af_nicole", "af_sky", "am_adam", "am_michael", "bf_emma", "bm_george"
    ]

    init(engine: ReadingEngine) {
        self.engine = engine
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        updateIcon(for: .idle)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        refreshServiceAndVoices()
    }

    func handle(snapshot: PlaybackSnapshot) {
        if lastState != snapshot.state {
            lastState = snapshot.state
            updateIcon(for: snapshot.state)
        }
    }

    func refreshServiceAndVoices() {
        guard let engine = engine else { return }
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let healthy = await engine.checkTTSHealth()
            self.isServiceHealthy = healthy
            if healthy, let voices = try? await engine.fetchAvailableVoices(), !voices.isEmpty {
                self.availableVoices = voices
            }
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let engine = engine else { return }
        let settings = engine.settings

        // 1. Service & state header
        let serviceLabel: String
        switch isServiceHealthy {
        case .some(true): serviceLabel = "Kokoro Service: Connected (:8890)"
        case .some(false): serviceLabel = "Kokoro Service: Offline (:8890)"
        case .none: serviceLabel = "Kokoro Service: Checking..."
        }
        let headerItem = NSMenuItem(title: serviceLabel, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        if !AXHelpers.isAccessibilityTrusted(prompt: false) {
            let permItem = NSMenuItem(
                title: "⚠️ Grant Accessibility Permission...",
                action: #selector(requestAccessibility),
                keyEquivalent: ""
            )
            permItem.target = self
            menu.addItem(permItem)
        }

        menu.addItem(.separator())

        // 2. Playback controls
        if engine.state.isActive {
            let stopItem = NSMenuItem(title: "Stop Reading (⌥Esc)", action: #selector(toggleHotkeyAction), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)

            let pauseTitle = (engine.state == .paused) ? "Resume" : "Pause"
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePauseAction), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)

            let prevItem = NSMenuItem(title: "Previous Sentence", action: #selector(prevSentenceAction), keyEquivalent: "")
            prevItem.target = self
            menu.addItem(prevItem)

            let nextItem = NSMenuItem(title: "Next Sentence", action: #selector(nextSentenceAction), keyEquivalent: "")
            nextItem.target = self
            menu.addItem(nextItem)
        } else {
            let readItem = NSMenuItem(title: "Read Selection (⌥Esc)", action: #selector(toggleHotkeyAction), keyEquivalent: "")
            readItem.target = self
            menu.addItem(readItem)
        }

        menu.addItem(.separator())

        // 3. Voice submenu
        let voiceMenu = NSMenu()
        let featured = availableVoices.filter { Self.featuredVoiceIDs.contains($0.id) }
        let others = availableVoices.filter { !Self.featuredVoiceIDs.contains($0.id) }

        for v in featured {
            voiceMenu.addItem(makeVoiceMenuItem(v, selectedID: settings.voice))
        }
        if !featured.isEmpty && !others.isEmpty {
            voiceMenu.addItem(.separator())
        }
        for v in others {
            voiceMenu.addItem(makeVoiceMenuItem(v, selectedID: settings.voice))
        }
        let voiceRoot = NSMenuItem(title: "Voice: \(settings.voice)", action: nil, keyEquivalent: "")
        voiceRoot.submenu = voiceMenu
        menu.addItem(voiceRoot)

        // 4. Speed submenu
        let speedMenu = NSMenu()
        for spd in Self.speedPresets {
            let item = NSMenuItem(
                title: String(format: "%.2gx", spd),
                action: #selector(selectSpeed(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = spd
            item.state = abs(settings.speed - spd) < 0.01 ? .on : .off
            speedMenu.addItem(item)
        }
        let speedRoot = NSMenuItem(title: String(format: "Speed: %.2gx", settings.speed), action: nil, keyEquivalent: "")
        speedRoot.submenu = speedMenu
        menu.addItem(speedRoot)

        menu.addItem(.separator())

        // 5. Behavior toggles
        let autoContItem = NSMenuItem(
            title: "Auto-Continue Next Sentence",
            action: #selector(toggleAutoContinue),
            keyEquivalent: ""
        )
        autoContItem.target = self
        autoContItem.state = settings.autoContinue ? .on : .off
        menu.addItem(autoContItem)

        let codeStopItem = NSMenuItem(
            title: "Stop at Code Blocks",
            action: #selector(toggleStopOnCodeBlock),
            keyEquivalent: ""
        )
        codeStopItem.target = self
        codeStopItem.state = settings.stopOnCodeBlock ? .on : .off
        menu.addItem(codeStopItem)

        // 6. Highlight mode submenu
        let hlMenu = NSMenu()
        for mode in HighlightMode.allCases {
            let item = NSMenuItem(
                title: mode.displayName,
                action: #selector(selectHighlightMode(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (settings.highlightMode == mode) ? .on : .off
            hlMenu.addItem(item)
        }
        let hlRoot = NSMenuItem(title: "Highlight Mode", action: nil, keyEquivalent: "")
        hlRoot.submenu = hlMenu
        menu.addItem(hlRoot)

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh Kokoro Status", action: #selector(refreshAction), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let quitItem = NSMenuItem(title: "Quit KokoroReader", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        // Refresh health asynchronously for next open
        refreshServiceAndVoices()
    }

    // MARK: - Helpers & Actions

    private func makeVoiceMenuItem(_ voice: VoiceDescriptor, selectedID: String) -> NSMenuItem {
        let item = NSMenuItem(title: voice.id, action: #selector(selectVoice(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = voice.id
        item.state = (voice.id == selectedID) ? .on : .off
        return item
    }

    private func updateIcon(for state: SessionState) {
        guard let button = statusItem.button else { return }
        let symbolName: String
        switch state {
        case .idle:
            symbolName = "waveform"
        case .capturing, .loading:
            symbolName = "ellipsis.circle"
        case .speaking:
            symbolName = "waveform.circle.fill"
        case .paused:
            symbolName = "pause.circle"
        case .error:
            symbolName = "exclamationmark.triangle"
        }
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "KokoroReader")
        img?.isTemplate = true
        button.image = img
    }

    @objc private func toggleHotkeyAction() { engine?.toggleReadingFromHotkey() }
    @objc private func togglePauseAction() { engine?.togglePauseResume() }
    @objc private func prevSentenceAction() { engine?.previousSentence() }
    @objc private func nextSentenceAction() { engine?.nextSentence() }
    @objc private func refreshAction() { refreshServiceAndVoices() }

    @objc private func selectVoice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        engine?.updateSettings { $0.voice = id }
    }

    @objc private func selectSpeed(_ sender: NSMenuItem) {
        guard let spd = sender.representedObject as? Double else { return }
        engine?.updateSettings { $0.speed = spd }
    }

    @objc private func toggleAutoContinue() {
        engine?.updateSettings { $0.autoContinue.toggle() }
    }

    @objc private func toggleStopOnCodeBlock() {
        engine?.updateSettings { $0.stopOnCodeBlock.toggle() }
    }

    @objc private func selectHighlightMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = HighlightMode(rawValue: raw) else { return }
        engine?.updateSettings { $0.highlightMode = mode }
    }

    @objc private func requestAccessibility() {
        _ = AXHelpers.isAccessibilityTrusted(prompt: true)
    }

    @objc private func quitAction() {
        engine?.stop()
        NSApp.terminate(nil)
    }
}
