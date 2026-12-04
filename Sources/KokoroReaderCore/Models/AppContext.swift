import Foundation

/// Metadata about the frontmost application from which text was captured.
public struct CapturedAppInfo: Equatable, Sendable {
    public let pid: pid_t
    public let bundleIdentifier: String
    public let localizedName: String

    public init(pid: pid_t, bundleIdentifier: String, localizedName: String) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
    }

    /// True for Electron / Chromium apps that may require `AXManualAccessibility` / `AXEnhancedUserInterface`.
    public var isChromiumOrElectron: Bool {
        let lower = bundleIdentifier.lowercased()
        let knownPrefixes = [
            "com.microsoft.vscode",
            "com.todesktop",
            "com.google.chrome",
            "company.thebrowser.browser", // Arc
            "com.brave.browser",
            "com.microsoft.edgemac",
            "com.operasoftware",
            "com.vivaldi",
            "md.obsidian",
            "notion.id",
            "com.tinyspeck.slackmacgap",
            "org.zotero",
            "com.cursor",
            "com.google.antigravity",
            "com.anthropic.claudefordesktop"
        ]
        return knownPrefixes.contains { lower.hasPrefix($0) }
    }

    public var isBrowser: Bool {
        let lower = bundleIdentifier.lowercased()
        let browsers = [
            "com.apple.safari",
            "com.google.chrome",
            "company.thebrowser.browser",
            "com.brave.browser",
            "com.microsoft.edgemac",
            "org.mozilla.firefox",
            "com.vivaldi",
            "com.operasoftware"
        ]
        return browsers.contains { lower.hasPrefix($0) }
    }
}

/// Reason a continuation stream decided to stop cleanly.
public enum ContinuationStopReason: Equatable, Sendable {
    case endOfDocument
    case codeBlockEncountered
    case containerBoundaryReached
    case unsupportedByAdapter
    case maxParagraphLimitReached

    public var userMessage: String {
        switch self {
        case .endOfDocument: return "Reached end of content"
        case .codeBlockEncountered: return "Stopped at code block"
        case .containerBoundaryReached: return "Reached end of section"
        case .unsupportedByAdapter: return "Finished reading selection"
        case .maxParagraphLimitReached: return "Reached auto-continue limit"
        }
    }
}

/// Result of attempting to fetch the next chunk of sentences from a `DocumentSession`.
public enum NextChunkResult {
    case sentences([SentenceUnit])
    case stopped(ContinuationStopReason)
}
