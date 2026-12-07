import Foundation
import AppKit

/// Ordered registry of `DocumentAdapter`s.
/// Selects the highest-priority adapter that succeeds for the currently frontmost application.
public final class CaptureManager {
    private var adapters: [DocumentAdapter]

    public init(adapters: [DocumentAdapter] = CaptureManager.defaultAdapters()) {
        self.adapters = adapters.sorted { $0.priority > $1.priority }
    }

    public static func defaultAdapters(
        segmenter: SentenceSegmenter = SentenceSegmenter(),
        contentFilter: ContentFilter = ContentFilter()
    ) -> [DocumentAdapter] {
        [
            TextMarkerAdapter(segmenter: segmenter, contentFilter: contentFilter),
            TextRangeAdapter(segmenter: segmenter),
            ClipboardAdapter(segmenter: segmenter)
        ]
    }

    /// Register a new app-specific or custom adapter (e.g., ZoteroPDFAdapter, ObsidianAdapter).
    public func register(_ adapter: DocumentAdapter) {
        adapters.append(adapter)
        adapters.sort { $0.priority > $1.priority }
    }

    /// Snapshot metadata for the currently frontmost application (call on main thread).
    public func frontmostAppInfo() -> CapturedAppInfo? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return CapturedAppInfo(
            pid: front.processIdentifier,
            bundleIdentifier: front.bundleIdentifier ?? "",
            localizedName: front.localizedName ?? "Unknown"
        )
    }

    /// Capture the current selection in the frontmost application.
    public func captureFrontmostSelection(settings: ReaderSettings) -> DocumentSession? {
        guard let appInfo = frontmostAppInfo() else {
            return nil
        }
        return captureSelection(from: appInfo, settings: settings)
    }

    public func captureSelection(from app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        let startTime = CFAbsoluteTimeGetCurrent()
        for adapter in adapters where adapter.canHandle(app: app) {
            if let session = adapter.captureSelection(app: app, settings: settings) {
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000).rounded())
                AXHelpers.diagLog("[CaptureManager] app=\(app.localizedName) (\(app.bundleIdentifier)) adapter=\(session.adapterName) initialSentences=\(session.initialSentences.count) captureMs=\(elapsedMs)")
                return session
            }
        }
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000).rounded())
        AXHelpers.diagLog("[CaptureManager] No adapter captured selection for app=\(app.localizedName) (\(app.bundleIdentifier)) captureMs=\(elapsedMs)")
        return nil
    }

    /// Probe the frontmost app for a *new* selection while paused.
    /// Non-intrusive AX adapters run first; if any proves the selection is empty or unchanged,
    /// intrusive fallbacks (e.g. `Cmd+C` clipboard) are skipped completely.
    public func probeFrontmostSelection(
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> DocumentSession? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let appInfo = CapturedAppInfo(
            pid: front.processIdentifier,
            bundleIdentifier: front.bundleIdentifier ?? "",
            localizedName: front.localizedName ?? "Unknown"
        )
        return probeSelection(from: appInfo, settings: settings, existingFingerprint: existingFingerprint)
    }

    public func probeSelection(
        from app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> DocumentSession? {
        let startTime = CFAbsoluteTimeGetCurrent()
        var sawConfirmedEmpty = false

        // Pass 1: non-intrusive adapters (AX TextMarker / AX TextRange / custom non-intrusive adapters)
        for adapter in adapters where !adapter.isIntrusiveFallback && adapter.canHandle(app: app) {
            switch adapter.probeSelection(app: app, settings: settings, existingFingerprint: existingFingerprint) {
            case .captured(let session):
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000).rounded())
                AXHelpers.diagLog("[CaptureManager] probe captured new selection app=\(app.localizedName) adapter=\(session.adapterName) initialSentences=\(session.initialSentences.count) captureMs=\(elapsedMs)")
                return session
            case .unchanged:
                AXHelpers.diagLog("[CaptureManager] probe selection unchanged app=\(app.localizedName) adapter=\(adapter.name)")
                return nil
            case .confirmedEmpty:
                sawConfirmedEmpty = true
            case .unsupported:
                continue
            }
        }

        if sawConfirmedEmpty {
            AXHelpers.diagLog("[CaptureManager] probe confirmed empty via AX for app=\(app.localizedName); skipping intrusive fallbacks")
            return nil
        }

        // Pass 2: intrusive fallbacks (e.g. ClipboardAdapter Cmd+C) only for apps without AX selection support
        for adapter in adapters where adapter.isIntrusiveFallback && adapter.canHandle(app: app) {
            switch adapter.probeSelection(app: app, settings: settings, existingFingerprint: existingFingerprint) {
            case .captured(let session):
                AXHelpers.diagLog("[CaptureManager] probe fallback captured new selection app=\(app.localizedName) adapter=\(session.adapterName)")
                return session
            case .unchanged:
                AXHelpers.diagLog("[CaptureManager] probe fallback selection unchanged app=\(app.localizedName) adapter=\(adapter.name)")
                return nil
            case .confirmedEmpty, .unsupported:
                continue
            }
        }

        return nil
    }
}
