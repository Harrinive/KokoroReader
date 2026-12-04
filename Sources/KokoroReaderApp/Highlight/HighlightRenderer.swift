import AppKit
import KokoroReaderCore

/// Coordinates dual-track highlighting (Track A: native in-place screen overlay,
/// Track B: frosted-glass karaoke HUD fallback) and guards against scroll or app-switch drift.
@MainActor
final class DualTrackHighlightCoordinator {
    private let overlayController: OverlayHighlightController
    let hudController: SubtitleHUDController
    private weak var engine: ReadingEngine?

    private var lastSnapshot: PlaybackSnapshot?
    private var cachedSentenceID: UUID?
    private var cachedSentenceLineRects: [CGRect] = []
    private var cachedWindowFrame: CGRect?

    private var appSwitchObserver: NSObjectProtocol?
    private var scrollMonitor: Any?
    private var lastScrollRequeryTime: Date = .distantPast

    init(engine: ReadingEngine) {
        self.engine = engine
        self.overlayController = OverlayHighlightController()
        self.hudController = SubtitleHUDController()

        wireHUDActions()
        installDriftGuards()
    }

    deinit {
        if let obs = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let mon = scrollMonitor {
            NSEvent.removeMonitor(mon)
        }
    }

    func handle(snapshot: PlaybackSnapshot) {
        lastSnapshot = snapshot
        guard let engine = engine else { return }

        // Handle idle / stop states
        if !snapshot.state.isActive {
            clearCaches()
            overlayController.clear()
            if case .error(let msg) = snapshot.state {
                hudController.showTransientStatus(msg)
            } else if let reason = snapshot.stopReason, !reason.isEmpty {
                hudController.showTransientStatus(reason)
            } else {
                hudController.hide()
            }
            return
        }

        let mode = engine.settings.highlightMode
        if mode == .off {
            overlayController.clear()
            hudController.hide()
            return
        }

        // Check if source app is still frontmost (prevent ghost highlights over other apps)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let isSourceAppFrontmost = (snapshot.sourceAppPID == nil || snapshot.sourceAppPID == frontPID)

        // Resolve live in-place screen geometry if applicable
        var overlayGeometry: HighlightGeometry? = nil
        if (mode == .overlayWithHUDFallback || mode == .overlayAndHUD),
           isSourceAppFrontmost,
           let sentence = snapshot.sentence,
           let anchor = sentence.anchor {
            overlayGeometry = resolveGeometry(for: sentence, anchor: anchor, activeWord: snapshot.activeWord)
        }

        let hasOverlay = (overlayGeometry != nil && !(overlayGeometry!.isEmpty))

        switch mode {
        case .overlayWithHUDFallback:
            if hasOverlay {
                overlayController.update(geometry: overlayGeometry)
                hudController.hide()
            } else {
                overlayController.clear()
                hudController.show(snapshot: snapshot, speed: engine.settings.speed)
            }

        case .overlayAndHUD:
            overlayController.update(geometry: hasOverlay ? overlayGeometry : nil)
            hudController.show(snapshot: snapshot, speed: engine.settings.speed)

        case .hudOnly:
            overlayController.clear()
            hudController.show(snapshot: snapshot, speed: engine.settings.speed)

        case .off:
            overlayController.clear()
            hudController.hide()
        }
    }

    // MARK: - Geometry Caching & Drift Guards

    private func resolveGeometry(
        for sentence: SentenceUnit,
        anchor: TextAnchor,
        activeWord: AlignedWord?
    ) -> HighlightGeometry? {
        if cachedSentenceID != sentence.id {
            cachedSentenceID = sentence.id
            cachedWindowFrame = anchor.liveWindowFrame()
            cachedSentenceLineRects = anchor.sentenceLineRects()
        }

        let wordRects: [CGRect]
        if let word = activeWord {
            wordRects = anchor.wordRects(for: word.sourceRange)
        } else {
            wordRects = []
        }

        if cachedSentenceLineRects.isEmpty && wordRects.isEmpty {
            return nil
        }

        return HighlightGeometry(
            sentenceLineRects: cachedSentenceLineRects,
            wordRects: wordRects,
            clipFrame: cachedWindowFrame
        )
    }

    private func clearCaches() {
        cachedSentenceID = nil
        cachedSentenceLineRects = []
        cachedWindowFrame = nil
    }

    private func installDriftGuards() {
        // Guard 1: Hide overlay immediately when user switches to a different app
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, let snap = self.lastSnapshot, snap.state.isActive else { return }
                self.clearCaches()
                self.handle(snapshot: snap)
            }
        }

        // Guard 2: Re-query coordinates on scroll wheel events (throttled to ~15Hz) so overlay follows
        // smoothly or auto-falls back to HUD if scrolled out of view.
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel]) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, let snap = self.lastSnapshot, snap.state.isActive else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastScrollRequeryTime) >= 0.06 else { return }
                self.lastScrollRequeryTime = now
                self.clearCaches()
                self.handle(snapshot: snap)
            }
        }
    }

    private func wireHUDActions() {
        hudController.onTogglePause = { [weak self] in
            self?.engine?.togglePauseResume()
        }
        hudController.onPrevious = { [weak self] in
            self?.engine?.previousSentence()
        }
        hudController.onNext = { [weak self] in
            self?.engine?.nextSentence()
        }
        hudController.onStop = { [weak self] in
            self?.engine?.stop()
        }
        hudController.onCycleSpeed = { [weak self] in
            guard let engine = self?.engine else { return }
            let presets: [Double] = [0.85, 1.0, 1.15, 1.3, 1.5, 1.75, 2.0]
            let current = engine.settings.speed
            let next = presets.first(where: { $0 > current + 0.01 }) ?? presets[0]
            engine.updateSettings { $0.speed = next }
        }
    }
}
