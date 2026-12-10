import AppKit
import KokoroReaderCore

/// Custom `NSSlider` that responds on the first click inside a non-activating floating panel
/// without triggering window dragging (`isMovableByWindowBackground`).
private final class HUDInteractiveSlider: NSSlider {
    private(set) var isTrackingDrag = false
    var onDragEnded: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        isTrackingDrag = true
        super.mouseDown(with: event)
        isTrackingDrag = false
        onDragEnded?()
    }
}

/// Floating Apple Liquid Glass (`NSGlassEffectView` on macOS 26+, masked `NSVisualEffectView` fallback)
/// karaoke subtitle & mini control bar (`nonactivatingPanel`).
/// Automatically appears whenever in-place screen coordinates are unavailable, scrolled out of view,
/// or when the user enables HUD mode. Never steals keyboard focus from the active app.
@MainActor
final class SubtitleHUDController {
    private let panel: NSPanel
    private let textField: NSTextField
    private let statusLabel: NSTextField
    private let playPauseButton: NSButton
    private let speedSlider: HUDInteractiveSlider
    private let speedValueButton: NSButton

    var onTogglePause: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onSpeedChange: ((Double) -> Void)?

    var isVisible: Bool { panel.isVisible }

    private var hasUserDragged = false
    private var lastReportedSpeed: Double = 1.0
    private var toastHideTask: Task<Void, Never>?

    init() {
        let cardWidth: CGFloat = 680
        let cardHeight: CGFloat = 108
        let outerInset: CGFloat = 18 // Transparent breathing room for native Liquid Glass shadow
        let panelWidth = cardWidth + outerInset * 2
        let panelHeight = cardHeight + outerInset * 2

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        // Disable WindowServer's rectangular backing shadow on macOS 26 so NSGlassEffectView's
        // native rounded Liquid Glass shadow renders without white square corner artifacts.
        if #available(macOS 26.0, *) {
            p.hasShadow = false
        } else {
            p.hasShadow = true
        }
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        self.panel = p

        // Transparent root container
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor

        // Inner layout container holding all text & controls
        let contentContainer = NSView(frame: NSRect(x: 0, y: 0, width: cardWidth, height: cardHeight))
        contentContainer.autoresizingMask = [.width, .height]

        // Sentence text label (wrapping, karaoke-highlighted via NSAttributedString)
        let tf = NSTextField(wrappingLabelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.maximumNumberOfLines = 3
        tf.lineBreakMode = .byTruncatingTail
        tf.alignment = .left
        tf.isSelectable = false
        tf.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        tf.textColor = .labelColor
        self.textField = tf

        // Subtle status tag on bottom left
        let st = NSTextField(labelWithString: "KokoroReader")
        st.translatesAutoresizingMaskIntoConstraints = false
        st.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        st.textColor = .secondaryLabelColor
        self.statusLabel = st

        // Control buttons
        let prevBtn = Self.makeSymbolButton(symbol: "backward.fill", tooltip: "Previous sentence")
        let ppBtn = Self.makeSymbolButton(symbol: "pause.fill", tooltip: "Pause / Resume")
        let nextBtn = Self.makeSymbolButton(symbol: "forward.fill", tooltip: "Next sentence")
        let hideBtn = Self.makeSymbolButton(symbol: "xmark", tooltip: "Hide Subtitle Bar (keeps reading)")

        let slider = HUDInteractiveSlider(
            value: ReaderSettings.defaultSpeed,
            minValue: ReaderSettings.minSpeed,
            maxValue: ReaderSettings.maxSpeed,
            target: nil,
            action: nil
        )
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.isContinuous = true
        slider.controlSize = .small
        slider.toolTip = "Reading speed (0.75x – 2.25x) • Shortcuts: ⌥- / ⌥="
        slider.widthAnchor.constraint(equalToConstant: 108).isActive = true

        let spdValueBtn = NSButton(title: Self.formatSpeed(ReaderSettings.defaultSpeed), target: nil, action: nil)
        spdValueBtn.translatesAutoresizingMaskIntoConstraints = false
        spdValueBtn.bezelStyle = .inline
        spdValueBtn.isBordered = false
        spdValueBtn.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        spdValueBtn.contentTintColor = .secondaryLabelColor
        spdValueBtn.toolTip = "Click or press ⌥0 to reset speed to 1.0x"
        spdValueBtn.widthAnchor.constraint(equalToConstant: 40).isActive = true

        self.playPauseButton = ppBtn
        self.speedSlider = slider
        self.speedValueButton = spdValueBtn

        let controlsStack = NSStackView(views: [prevBtn, ppBtn, nextBtn, slider, spdValueBtn, hideBtn])
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.orientation = .horizontal
        controlsStack.spacing = 8
        controlsStack.alignment = .centerY
        controlsStack.setCustomSpacing(14, after: nextBtn)
        controlsStack.setCustomSpacing(6, after: slider)
        controlsStack.setCustomSpacing(12, after: spdValueBtn)

        contentContainer.addSubview(tf)
        contentContainer.addSubview(st)
        contentContainer.addSubview(controlsStack)

        NSLayoutConstraint.activate([
            tf.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 14),
            tf.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 18),
            tf.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -18),

            st.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 18),
            st.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -11),

            controlsStack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -16),
            controlsStack.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -9),
            st.trailingAnchor.constraint(lessThanOrEqualTo: controlsStack.leadingAnchor, constant: -12),
            tf.bottomAnchor.constraint(lessThanOrEqualTo: controlsStack.topAnchor, constant: -8)
        ])

        // Native Apple Liquid Glass (macOS 26+) or properly masked vibrancy fallback (macOS 14-25)
        let cornerRadius: CGFloat = 22
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(
                x: outerInset,
                y: outerInset,
                width: cardWidth,
                height: cardHeight
            ))
            glass.translatesAutoresizingMaskIntoConstraints = false
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            glass.contentView = contentContainer

            rootView.addSubview(glass)
            NSLayoutConstraint.activate([
                glass.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: outerInset),
                glass.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -outerInset),
                glass.topAnchor.constraint(equalTo: rootView.topAnchor, constant: outerInset),
                glass.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -outerInset)
            ])
        } else {
            let blur = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: cardWidth, height: cardHeight))
            blur.translatesAutoresizingMaskIntoConstraints = false
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.maskImage = Self.makeRoundedMaskImage(cornerRadius: cornerRadius)

            blur.addSubview(contentContainer)
            rootView.addSubview(blur)
            NSLayoutConstraint.activate([
                blur.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                blur.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                blur.topAnchor.constraint(equalTo: rootView.topAnchor),
                blur.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
            ])
        }

        p.contentView = rootView

        prevBtn.target = self
        prevBtn.action = #selector(handlePrev)
        ppBtn.target = self
        ppBtn.action = #selector(handlePlayPause)
        nextBtn.target = self
        nextBtn.action = #selector(handleNext)
        slider.target = self
        slider.action = #selector(handleSpeedSliderChanged(_:))
        slider.onDragEnded = { [weak self] in
            self?.snapSliderToCurrentStep()
        }
        spdValueBtn.target = self
        spdValueBtn.action = #selector(handleResetSpeed)
        hideBtn.target = self
        hideBtn.action = #selector(handleDismiss)

        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: p,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hasUserDragged = true
            }
        }
    }

    func show(snapshot: PlaybackSnapshot, speed: Double) {
        toastHideTask?.cancel()
        toastHideTask = nil

        if !speedSlider.isTrackingDrag {
            let clamped = min(ReaderSettings.maxSpeed, max(ReaderSettings.minSpeed, speed))
            speedSlider.doubleValue = clamped
            speedValueButton.title = Self.formatSpeed(speed)
            lastReportedSpeed = speed
        }

        let isPaused = (snapshot.state == .paused)
        let symName = isPaused ? "play.fill" : "pause.fill"
        playPauseButton.image = NSImage(systemSymbolName: symName, accessibilityDescription: nil)

        switch snapshot.state {
        case .capturing:
            statusLabel.stringValue = "Capturing selection..."
        case .loading:
            statusLabel.stringValue = "Rendering sentence #\(snapshot.sentenceIndex + 1)..."
        case .speaking:
            let suffix = (snapshot.sentence?.isContinued == true) ? " • Auto-continuing" : ""
            statusLabel.stringValue = "Speaking #\(snapshot.sentenceIndex + 1)\(suffix)"
        case .paused:
            statusLabel.stringValue = "Paused • #\(snapshot.sentenceIndex + 1)"
        case .error(let msg):
            statusLabel.stringValue = "Error"
            textField.stringValue = msg
        case .idle:
            hide()
            return
        }

        if let sentence = snapshot.sentence {
            textField.attributedStringValue = buildHighlightedAttributedString(
                text: sentence.displayText,
                activeRange: snapshot.activeWord?.sourceRange
            )
        }

        positionIfNeeded()
        panel.orderFrontRegardless()
    }

    func showTransientStatus(_ message: String) {
        toastHideTask?.cancel()
        statusLabel.stringValue = "KokoroReader"
        textField.attributedStringValue = NSAttributedString(
            string: message,
            attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        positionIfNeeded()
        panel.orderFrontRegardless()

        toastHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.panel.orderOut(nil)
        }
    }

    func hide() {
        toastHideTask?.cancel()
        toastHideTask = nil
        panel.orderOut(nil)
    }

    // MARK: - Styling & Positioning

    private func buildHighlightedAttributedString(text: String, activeRange: NSRange?) -> NSAttributedString {
        // Normalize embedded line breaks/tabs 1-to-1 in UTF-16 so KaTeX `.katex-html` vlist
        // newlines stay on a single line in the HUD while preserving exact `activeRange` offsets.
        let displayUnits: [UInt16] = text.utf16.map { u in
            (u == 0x000A || u == 0x000D || u == 0x0009) ? 0x0020 : u
        }
        let cleanDisplay = String(utf16CodeUnits: displayUnits, count: displayUnits.count)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .regular),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.90)
        ]
        let attr = NSMutableAttributedString(string: cleanDisplay, attributes: baseAttrs)

        if let range = activeRange,
           range.location >= 0,
           range.length > 0,
           range.location + range.length <= attr.length {
            attr.addAttributes([
                .backgroundColor: NSColor.systemOrange.withAlphaComponent(0.38),
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold)
            ], range: range)
        }
        return attr
    }

    private func positionIfNeeded() {
        guard !hasUserDragged else { return }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        let x = visible.midX - panel.frame.width / 2
        let y = visible.minY + 24
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private static func makeRoundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let edge = cornerRadius * 2 + 2
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }

    private static func makeSymbolButton(symbol: String, tooltip: String) -> NSButton {
        let btn = NSButton()
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isBordered = false
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        btn.contentTintColor = .labelColor
        btn.toolTip = tooltip
        btn.widthAnchor.constraint(equalToConstant: 24).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return btn
    }

    private static func formatSpeed(_ speed: Double) -> String {
        String(format: "%.2fx", speed)
    }

    private static func quantizedSpeed(from rawValue: Double) -> Double {
        let stepped = (rawValue * 20.0).rounded() / 20.0
        return min(ReaderSettings.maxSpeed, max(ReaderSettings.minSpeed, stepped))
    }

    private func snapSliderToCurrentStep() {
        let stepped = Self.quantizedSpeed(from: speedSlider.doubleValue)
        speedSlider.doubleValue = stepped
        speedValueButton.title = Self.formatSpeed(stepped)
        if abs(stepped - lastReportedSpeed) >= 0.001 {
            lastReportedSpeed = stepped
            onSpeedChange?(stepped)
        }
    }

    // MARK: - Actions

    @objc private func handlePrev() { onPrevious?() }
    @objc private func handlePlayPause() { onTogglePause?() }
    @objc private func handleNext() { onNext?() }

    @objc private func handleSpeedSliderChanged(_ sender: NSSlider) {
        let stepped = Self.quantizedSpeed(from: sender.doubleValue)
        speedValueButton.title = Self.formatSpeed(stepped)
        if abs(stepped - lastReportedSpeed) >= 0.001 {
            lastReportedSpeed = stepped
            onSpeedChange?(stepped)
        }
    }

    @objc private func handleResetSpeed() {
        let normal = ReaderSettings.defaultSpeed
        speedSlider.doubleValue = normal
        speedValueButton.title = Self.formatSpeed(normal)
        lastReportedSpeed = normal
        onSpeedChange?(normal)
    }

    @objc private func handleDismiss() { onDismiss?() }
}
