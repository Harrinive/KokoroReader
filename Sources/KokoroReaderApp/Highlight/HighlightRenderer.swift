import AppKit
import KokoroReaderCore

/// Coordinates dual-track highlighting (Track A: native in-place screen overlay,
/// Track B: frosted-glass karaoke HUD fallback) and guards against scroll or app-switch drift.
@MainActor
final class DualTrackHighlightCoordinator {
    private let overlayController: OverlayHighlightController
    let hudController: SubtitleHUDController
    private let speedToastController: SpeedToastController
    private weak var engine: ReadingEngine?

    private var lastSnapshot: PlaybackSnapshot?
    private var cachedSentenceID: UUID?
    private var cachedSentenceLineRects: [CGRect] = []
    private var cachedWindowFrame: CGRect?
    private var isHUDDismissedForSession = false
    private var forceShowHUDForSession = false
    private var lastHighlightMode: HighlightMode?

    var isHUDVisible: Bool { hudController.isVisible }

    private var appSwitchObserver: NSObjectProtocol?
    private var scrollMonitor: Any?
    private var lastScrollRequeryTime: Date = .distantPast

    init(engine: ReadingEngine) {
        self.engine = engine
        self.overlayController = OverlayHighlightController()
        self.hudController = SubtitleHUDController()
        self.speedToastController = SpeedToastController()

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

        // Handle idle / stop states (reset per-session HUD dismissal so next read reopens it)
        if !snapshot.state.isActive {
            clearCaches()
            isHUDDismissedForSession = false
            forceShowHUDForSession = false
            overlayController.clear()
            speedToastController.hide()
            if case .error(let msg) = snapshot.state {
                hudController.showTransientStatus(msg)
            } else if let reason = snapshot.stopReason, !reason.isEmpty {
                hudController.showTransientStatus(reason)
            } else {
                hudController.hide()
            }
            return
        }

        // Handle paused state: hide overlay and HUD immediately so screen stays uncluttered,
        // while preserving per-session HUD visibility preferences for when playback resumes.
        if snapshot.state == .paused {
            clearCaches()
            overlayController.clear()
            hudController.hide()
            return
        }

        // Starting a new reading session always restores default HUD visibility
        if snapshot.state == .capturing {
            isHUDDismissedForSession = false
            forceShowHUDForSession = false
        }

        let mode = engine.settings.highlightMode
        if let prevMode = lastHighlightMode, prevMode != mode {
            isHUDDismissedForSession = false
            forceShowHUDForSession = false
        }
        lastHighlightMode = mode

        if mode == .off {
            overlayController.clear()
            if forceShowHUDForSession && !isHUDDismissedForSession {
                speedToastController.hide()
                hudController.show(snapshot: snapshot, speed: engine.settings.speed)
            } else {
                hudController.hide()
            }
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
                if forceShowHUDForSession && !isHUDDismissedForSession {
                    speedToastController.hide()
                    hudController.show(snapshot: snapshot, speed: engine.settings.speed)
                } else {
                    hudController.hide()
                }
            } else {
                overlayController.clear()
                showHUDIfAllowed(snapshot: snapshot, speed: engine.settings.speed)
            }

        case .overlayAndHUD:
            overlayController.update(geometry: hasOverlay ? overlayGeometry : nil)
            showHUDIfAllowed(snapshot: snapshot, speed: engine.settings.speed)

        case .hudOnly:
            overlayController.clear()
            showHUDIfAllowed(snapshot: snapshot, speed: engine.settings.speed)

        case .off:
            overlayController.clear()
            hudController.hide()
        }
    }

    func dismissHUDForCurrentSession() {
        isHUDDismissedForSession = true
        forceShowHUDForSession = false
        hudController.hide()
    }

    func showHUDForCurrentSession() {
        isHUDDismissedForSession = false
        forceShowHUDForSession = true
        if let snap = lastSnapshot, snap.state.isActive {
            handle(snapshot: snap)
        }
    }

    func showSpeedFeedback(speed: Double, hint: String? = nil) {
        if isHUDVisible {
            speedToastController.hide()
            return
        }
        speedToastController.show(speed: speed, hint: hint)
    }

    private func showHUDIfAllowed(snapshot: PlaybackSnapshot, speed: Double) {
        if isHUDDismissedForSession {
            hudController.hide()
        } else {
            speedToastController.hide()
            hudController.show(snapshot: snapshot, speed: speed)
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
                guard let self = self,
                      let snap = self.lastSnapshot,
                      snap.state == .speaking || snap.state == .loading else { return }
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
        hudController.onDismiss = { [weak self] in
            self?.dismissHUDForCurrentSession()
        }
        hudController.onSpeedChange = { [weak self] newSpeed in
            self?.engine?.updateSettings { $0.speed = newSpeed }
        }
    }
}
