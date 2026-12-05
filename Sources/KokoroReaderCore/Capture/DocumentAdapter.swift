import Foundation

/// Identifies the exact user text selection that initiated a reading session so pause/resume
/// can distinguish an untouched original selection from a newly selected passage.
public struct SelectionFingerprint: Equatable {
    public let appPID: pid_t
    public let bundleIdentifier: String
    public let normalizedText: String
    /// Optional UTF-16 selection range (used by `TextRangeAdapter`).
    public let utf16Range: NSRange?
    /// Optional opaque `AXTextMarkerRange` reference (used by `TextMarkerAdapter`, compared via `CFEqual`).
    public let markerRange: AnyObject?

    public init(
        appPID: pid_t,
        bundleIdentifier: String,
        rawText: String,
        utf16Range: NSRange? = nil,
        markerRange: AnyObject? = nil
    ) {
        self.appPID = appPID
        self.bundleIdentifier = bundleIdentifier
        self.normalizedText = Self.normalize(rawText)
        self.utf16Range = utf16Range
        self.markerRange = markerRange
    }

    public static func normalize(_ text: String) -> String {
        let stripped = text.replacingOccurrences(of: "\u{FFFC}", with: "")
        return stripped
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public static func == (lhs: SelectionFingerprint, rhs: SelectionFingerprint) -> Bool {
        guard lhs.appPID == rhs.appPID,
              lhs.bundleIdentifier == rhs.bundleIdentifier,
              lhs.normalizedText == rhs.normalizedText else {
            return false
        }
        if let lRange = lhs.utf16Range, let rRange = rhs.utf16Range {
            return lRange == rRange
        }
        if let lMarker = lhs.markerRange, let rMarker = rhs.markerRange {
            return CFEqual(lMarker, rMarker)
        }
        return true
    }
}

/// Outcome of probing an adapter for a new selection while a session is paused.
public enum SelectionProbeResult {
    /// A new selection was found and captured into a `DocumentSession`.
    case captured(DocumentSession)
    /// A live selection exists, and its fingerprint matches the paused session's initial selection.
    case unchanged
    /// The app exposes AX selection and currently has no selected text; skip intrusive fallbacks.
    case confirmedEmpty
    /// This adapter cannot observe selection for the frontmost app; fall through to the next adapter.
    case unsupported
}

/// A live reading session bound to a captured document/selection in a target application.
/// Responsible for supplying the initial selected sentences and (optionally) streaming
/// subsequent sentences for auto-continuation.
public protocol DocumentSession: AnyObject {
    var appInfo: CapturedAppInfo { get }
    var adapterName: String { get }
    var initialSentences: [SentenceUnit] { get }
    var selectionFingerprint: SelectionFingerprint? { get }

    /// Fetch the next batch of sentences beyond the current cursor.
    /// Called lazily by `ReadingEngine` only when the prefetch pipeline needs more content.
    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult
}

public extension DocumentSession {
    var selectionFingerprint: SelectionFingerprint? { nil }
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
    /// True if this adapter uses intrusive synthetic input (such as `Cmd+C` clipboard fallback).
    var isIntrusiveFallback: Bool { get }

    /// Return true if this adapter is applicable to the frontmost application.
    func canHandle(app: CapturedAppInfo) -> Bool

    /// Attempt to capture the current selection and establish a `DocumentSession`.
    /// Return `nil` to fall through to the next lower-priority adapter.
    func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession?

    /// Probe the current selection while paused, comparing against `existingFingerprint`
    /// and reporting `.confirmedEmpty` when AX proves the selection is empty.
    func probeSelection(
        app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> SelectionProbeResult
}

public extension DocumentAdapter {
    var isIntrusiveFallback: Bool { false }

    func probeSelection(
        app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> SelectionProbeResult {
        guard let session = captureSelection(app: app, settings: settings) else {
            return .unsupported
        }
        if let existing = existingFingerprint,
           let candidate = session.selectionFingerprint,
           existing == candidate {
            return .unchanged
        }
        return .captured(session)
    }
}
