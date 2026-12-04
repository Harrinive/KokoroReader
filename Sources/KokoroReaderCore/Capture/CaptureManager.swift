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

    /// Capture the current selection in the frontmost application.
    public func captureFrontmostSelection(settings: ReaderSettings) -> DocumentSession? {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        let appInfo = CapturedAppInfo(
            pid: front.processIdentifier,
            bundleIdentifier: front.bundleIdentifier ?? "",
            localizedName: front.localizedName ?? "Unknown"
        )
        return captureSelection(from: appInfo, settings: settings)
    }

    public func captureSelection(from app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        for adapter in adapters where adapter.canHandle(app: app) {
            if let session = adapter.captureSelection(app: app, settings: settings) {
                AXHelpers.diagLog("[CaptureManager] app=\(app.localizedName) (\(app.bundleIdentifier)) adapter=\(session.adapterName) initialSentences=\(session.initialSentences.count)")
                return session
            }
        }
        AXHelpers.diagLog("[CaptureManager] No adapter captured selection for app=\(app.localizedName) (\(app.bundleIdentifier))")
        return nil
    }
}
