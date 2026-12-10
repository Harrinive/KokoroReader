import AppKit

/// Compact, click-through floating pill showing live reading speed changes when the
/// Subtitle HUD is hidden (in-place highlight mode, paused, or HUD dismissed/off).
@MainActor
final class SpeedToastController {
    private let panel: NSPanel
    private let speedLabel: NSTextField
    private let hintLabel: NSTextField
    private var hideTask: Task<Void, Never>?

    init() {
        let cardWidth: CGFloat = 164
        let cardHeight: CGFloat = 38
        let outerInset: CGFloat = 14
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
        p.ignoresMouseEvents = true
        if #available(macOS 26.0, *) {
            p.hasShadow = false
        } else {
            p.hasShadow = true
        }
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        self.panel = p

        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor

        let contentContainer = NSView(frame: NSRect(x: 0, y: 0, width: cardWidth, height: cardHeight))
        contentContainer.autoresizingMask = [.width, .height]

        let iconSymbol = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "Reading Speed")
            ?? NSImage(systemSymbolName: "speedometer", accessibilityDescription: "Reading Speed")
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = iconSymbol
        iconView.contentTintColor = .secondaryLabelColor
        iconView.imageScaling = .scaleProportionallyDown
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14)
        ])

        let spdLabel = NSTextField(labelWithString: "1.00x")
        spdLabel.translatesAutoresizingMaskIntoConstraints = false
        spdLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        spdLabel.textColor = .labelColor
        self.speedLabel = spdLabel

        let hLabel = NSTextField(labelWithString: "")
        hLabel.translatesAutoresizingMaskIntoConstraints = false
        hLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        hLabel.textColor = .secondaryLabelColor
        hLabel.isHidden = true
        self.hintLabel = hLabel

        let stack = NSStackView(views: [iconView, spdLabel, hLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7

        contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor)
        ])

        let cornerRadius = cardHeight / 2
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
    }

    func show(speed: Double, hint: String? = nil) {
        hideTask?.cancel()
        hideTask = nil

        speedLabel.stringValue = String(format: "%.2fx", speed)
        if let hint = hint, !hint.isEmpty {
            hintLabel.stringValue = hint
            hintLabel.isHidden = false
        } else {
            hintLabel.stringValue = ""
            hintLabel.isHidden = true
        }

        positionBottomCenter()
        panel.orderFrontRegardless()

        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            self?.panel.orderOut(nil)
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        panel.orderOut(nil)
    }

    private func positionBottomCenter() {
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        let x = visible.midX - panel.frame.width / 2
        let y = visible.minY + 32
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
}
