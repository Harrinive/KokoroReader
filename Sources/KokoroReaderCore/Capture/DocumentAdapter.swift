import Foundation

/// A live reading session bound to a captured document/selection in a target application.
/// Responsible for supplying the initial selected sentences and (optionally) streaming
/// subsequent sentences for auto-continuation.
public protocol DocumentSession: AnyObject {
    var appInfo: CapturedAppInfo { get }
    var adapterName: String { get }
    var initialSentences: [SentenceUnit] { get }

    /// Fetch the next batch of sentences beyond the current cursor.
    /// Called lazily by `ReadingEngine` only when the prefetch pipeline needs more content.
    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult
}

/// Extensible adapter protocol for capturing text, screen geometry, and continuation streams
/// from a target macOS application.
///
/// To add first-class support for a new app (e.g., Zotero PDF, Obsidian, Chrome Companion),
/// conform to `DocumentAdapter` and register it with `CaptureManager`.
public protocol DocumentAdapter {
    var name: String { get }
    /// Higher priority adapters are tried first.
    var priority: Int { get }

    /// Return true if this adapter is applicable to the frontmost application.
    func canHandle(app: CapturedAppInfo) -> Bool

    /// Attempt to capture the current selection and establish a `DocumentSession`.
    /// Return `nil` to fall through to the next lower-priority adapter.
    func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession?
}
