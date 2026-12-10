import AppKit
import KokoroReaderCore

/// Manages the macOS menu bar status item, dynamic Kokoro voice/speed menus,
/// playback toggles, and live service/permission status indicators.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private weak var engine: ReadingEngine?
    private weak var highlightCoordinator: DualTrackHighlightCoordinator?

    private var availableVoices: [VoiceDescriptor] = [
        VoiceDescriptor(id: "af_heart", name: "af_heart"),
        VoiceDescriptor(id: "af_bella", name: "af_bella"),
        VoiceDescriptor(id: "af_sky", name: "af_sky"),
        VoiceDescriptor(id: "am_adam", name: "am_adam"),
        VoiceDescriptor(id: "bf_emma", name: "bf_emma")
    ]
    private var isServiceHealthy: Bool? = nil
    private var lastState: SessionState = .idle

    private static let featuredVoiceIDs: [String] = [
        "af_heart", "af_bella", "af_nicole", "af_sky", "am_adam", "am_michael", "bf_emma", "bm_george"
    ]
    private weak var speedValueButton: NSButton?
    private weak var speedSlider: NSSlider?

    init(engine: ReadingEngine, highlightCoordinator: DualTrackHighlightCoordinator) {
        self.engine = engine
        self.highlightCoordinator = highlightCoordinator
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
        let portLabel = URL(string: settings.baseURL)?.port.map { ":\($0)" } ?? ":8880"
        let serviceLabel: String
        switch isServiceHealthy {
        case .some(true): serviceLabel = "Kokoro Service: Connected (\(portLabel))"
        case .some(false): serviceLabel = "Kokoro Service: Offline (\(portLabel))"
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
            let pauseTitle = (engine.state == .paused) ? "Resume Reading (⌥Esc)" : "Pause Reading (⌥Esc)"
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePauseAction), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)

            let stopItem = NSMenuItem(title: "Stop Reading", action: #selector(stopAction), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)

            let prevItem = NSMenuItem(title: "Previous Sentence", action: #selector(prevSentenceAction), keyEquivalent: "")
            prevItem.target = self
            menu.addItem(prevItem)

            let nextItem = NSMenuItem(title: "Next Sentence", action: #selector(nextSentenceAction), keyEquivalent: "")
            nextItem.target = self
            menu.addItem(nextItem)

            if engine.state != .paused {
                let hudVisible = highlightCoordinator?.isHUDVisible ?? false
                let hudTitle = hudVisible ? "Hide Subtitle Bar" : "Show Subtitle Bar"
                let hudItem = NSMenuItem(title: hudTitle, action: #selector(toggleSubtitleBarAction), keyEquivalent: "")
                hudItem.target = self
                menu.addItem(hudItem)
            }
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

        // 4. Top-level live Speed slider (instant real-time TimePitch adjustment)
        let speedItem = NSMenuItem()
        speedItem.view = makeSpeedSliderView(currentSpeed: settings.speed)
        menu.addItem(speedItem)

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
    @objc private func stopAction() { engine?.stop() }
    @objc private func prevSentenceAction() { engine?.previousSentence() }
    @objc private func nextSentenceAction() { engine?.nextSentence() }
    @objc private func toggleSubtitleBarAction() {
        guard let coordinator = highlightCoordinator else { return }
        if coordinator.isHUDVisible {
            coordinator.dismissHUDForCurrentSession()
        } else {
            coordinator.showHUDForCurrentSession()
        }
    }
    @objc private func refreshAction() { refreshServiceAndVoices() }

    @objc private func selectVoice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        engine?.updateSettings { $0.voice = id }
    }

    private func makeSpeedSliderView(currentSpeed: Double) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 50))
        container.autoresizingMask = [.width]

        let titleLabel = NSTextField(labelWithString: "Speed")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.menuFont(ofSize: 13)
        titleLabel.textColor = .labelColor

        let shortcutHintLabel = NSTextField(labelWithString: "⌥-  ⌥=  ⌥0")
        shortcutHintLabel.translatesAutoresizingMaskIntoConstraints = false
        shortcutHintLabel.font = NSFont.systemFont(ofSize: 11)
        shortcutHintLabel.textColor = .tertiaryLabelColor

        let valueBtn = NSButton(title: formatSpeed(currentSpeed), target: self, action: #selector(resetSpeedToNormal))
        valueBtn.translatesAutoresizingMaskIntoConstraints = false
        valueBtn.isBordered = false
        valueBtn.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        valueBtn.contentTintColor = .secondaryLabelColor
        valueBtn.toolTip = "Click or press ⌥0 while reading to reset to 1.0x"
        self.speedValueButton = valueBtn

        let slider = NSSlider(
            value: min(ReaderSettings.maxSpeed, max(ReaderSettings.minSpeed, currentSpeed)),
            minValue: ReaderSettings.minSpeed,
            maxValue: ReaderSettings.maxSpeed,
            target: self,
            action: #selector(speedSliderChanged(_:))
        )
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.isContinuous = true
        slider.numberOfTickMarks = 7 // 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.25
        slider.allowsTickMarkValuesOnly = false
        slider.controlSize = .small
        slider.toolTip = "Reading speed (0.75x – 2.25x). While reading: ⌥- slower, ⌥= faster, ⌥0 reset"
        self.speedSlider = slider

        container.addSubview(titleLabel)
        container.addSubview(shortcutHintLabel)
        container.addSubview(valueBtn)
        container.addSubview(slider)

        // Leading 25pt aligns with NSMenuItem titles (past the checkmark column);
        // trailing -16pt aligns with right chevrons and shortcut glyphs.
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 25),
            titleLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 5),

            shortcutHintLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            shortcutHintLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            valueBtn.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            valueBtn.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            shortcutHintLabel.trailingAnchor.constraint(lessThanOrEqualTo: valueBtn.leadingAnchor, constant: -8),

            slider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 25),
            slider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            slider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            slider.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -5)
        ])

        return container
    }

    private func formatSpeed(_ speed: Double) -> String {
        String(format: "%.2fx", speed)
    }

    @objc private func speedSliderChanged(_ sender: NSSlider) {
        // Snap smoothly to 0.05x steps (e.g. 1.00x, 1.05x, 1.10x, ..., 2.25x)
        let stepped = (sender.doubleValue * 20.0).rounded() / 20.0
        speedValueButton?.title = formatSpeed(stepped)
        engine?.updateSettings { $0.speed = stepped }
    }

    @objc private func resetSpeedToNormal() {
        let normal = ReaderSettings.defaultSpeed
        speedSlider?.doubleValue = normal
        speedValueButton?.title = formatSpeed(normal)
        engine?.updateSettings { $0.speed = normal }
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
