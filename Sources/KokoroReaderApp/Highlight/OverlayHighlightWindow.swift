import AppKit
import KokoroReaderCore

/// Custom transparent view that paints line-merged sentence highlight boxes and
/// the active word highlight pill in window-local AppKit coordinates.
private final class HighlightCanvasView: NSView {
    var sentenceRects: [CGRect] = [] {
        didSet { needsDisplay = true }
    }
    var wordRects: [CGRect] = [] {
        didSet { needsDisplay = true }
    }
    var clipRect: CGRect? {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        if let clip = clipRect {
            ctx.saveGState()
            ctx.clip(to: clip)
        }

        // 1. Sentence background (soft warm highlight per visual line)
        let sentenceFill = NSColor.systemYellow.withAlphaComponent(0.18)
        let sentenceStroke = NSColor.systemYellow.withAlphaComponent(0.32)
        for rect in sentenceRects {
            let padded = rect.insetBy(dx: -3, dy: -1.5)
            let path = NSBezierPath(roundedRect: padded, xRadius: 4, yRadius: 4)
            sentenceFill.setFill()
            path.fill()
            sentenceStroke.setStroke()
            path.lineWidth = 0.75
            path.stroke()
        }

        // 2. Active word highlight (vibrant amber/orange pill)
        let wordFill = NSColor.systemOrange.withAlphaComponent(0.38)
        let wordStroke = NSColor.systemOrange.withAlphaComponent(0.65)
        for rect in wordRects {
            let padded = rect.insetBy(dx: -2, dy: -1.5)
            let path = NSBezierPath(roundedRect: padded, xRadius: 4, yRadius: 4)
            wordFill.setFill()
            path.fill()
            wordStroke.setStroke()
            path.lineWidth = 1.0
            path.stroke()
        }

        if clipRect != nil {
            ctx.restoreGState()
        }
    }
}

/// Manages one transparent, click-through overlay `NSWindow` per connected display so
/// in-place highlights work seamlessly across multi-monitor and Retina setups.
@MainActor
final class OverlayHighlightController {
    private var windows: [NSWindow] = []
    private var canvases: [HighlightCanvasView] = []
    private var screenObserver: NSObjectProtocol?

    init() {
        rebuildWindows()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildWindows()
            }
        }
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func update(geometry: HighlightGeometry?) {
        guard let geometry = geometry, !geometry.isEmpty else {
            clear()
            return
        }

        if windows.count != NSScreen.screens.count {
            rebuildWindows()
        }

        let primaryHeight = primaryDisplayHeight()
        let appKitSentences = geometry.sentenceLineRects.map {
            AXHelpers.quartzToAppKitRect($0, primaryScreenHeight: primaryHeight)
        }
        let appKitWords = geometry.wordRects.map {
            AXHelpers.quartzToAppKitRect($0, primaryScreenHeight: primaryHeight)
        }
        let appKitClip = geometry.clipFrame.map {
            AXHelpers.quartzToAppKitRect($0, primaryScreenHeight: primaryHeight)
        }

        for (index, window) in windows.enumerated() {
            let screenFrame = window.frame
            let canvas = canvases[index]

            let localSentences = appKitSentences
                .filter { $0.intersects(screenFrame) }
                .map { offsetToLocal($0, origin: screenFrame.origin) }
            let localWords = appKitWords
                .filter { $0.intersects(screenFrame) }
                .map { offsetToLocal($0, origin: screenFrame.origin) }

            if localSentences.isEmpty && localWords.isEmpty {
                canvas.sentenceRects = []
                canvas.wordRects = []
                canvas.clipRect = nil
                window.orderOut(nil)
            } else {
                canvas.sentenceRects = localSentences
                canvas.wordRects = localWords
                canvas.clipRect = appKitClip.map { offsetToLocal($0, origin: screenFrame.origin) }
                window.orderFrontRegardless()
            }
        }
    }

    func clear() {
        for (index, window) in windows.enumerated() {
            canvases[index].sentenceRects = []
            canvases[index].wordRects = []
            canvases[index].clipRect = nil
            window.orderOut(nil)
        }
    }

    // MARK: - Window Setup

    private func rebuildWindows() {
        for win in windows {
            win.orderOut(nil)
        }
        windows.removeAll()
        canvases.removeAll()

        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.level = .statusBar
            win.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle
            ]
            win.isReleasedWhenClosed = false

            let canvas = HighlightCanvasView(frame: CGRect(origin: .zero, size: screen.frame.size))
            canvas.autoresizingMask = [.width, .height]
            win.contentView = canvas

            windows.append(win)
            canvases.append(canvas)
        }
    }

    /// Quartz global origin (0,0) is always the top-left of the primary display whose AppKit frame origin is (0,0).
    private func primaryDisplayHeight() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    private func offsetToLocal(_ rect: CGRect, origin: CGPoint) -> CGRect {
        CGRect(
            x: rect.origin.x - origin.x,
            y: rect.origin.y - origin.y,
            width: rect.size.width,
            height: rect.size.height
        )
    }
}
