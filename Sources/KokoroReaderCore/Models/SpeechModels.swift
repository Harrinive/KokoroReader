import Foundation
import CoreGraphics

// MARK: - Highlight & Geometry

/// Quartz (top-left origin) screen-space highlight geometry for the active sentence and word.
public struct HighlightGeometry: Equatable {
    /// Per-line rectangles covering the current sentence (merged cleanly by visual line).
    public let sentenceLineRects: [CGRect]
    /// Rectangle(s) covering the currently spoken word/span.
    public let wordRects: [CGRect]
    /// Visible frame of the target application's window (Quartz coordinates), used for clipping & visibility checks.
    public let clipFrame: CGRect?

    public init(sentenceLineRects: [CGRect], wordRects: [CGRect], clipFrame: CGRect?) {
        self.sentenceLineRects = sentenceLineRects
        self.wordRects = wordRects
        self.clipFrame = clipFrame
    }

    public var isEmpty: Bool {
        sentenceLineRects.isEmpty && wordRects.isEmpty
    }
}

/// Extensible anchor protocol tying a logical sentence back to its live UI element on screen.
/// Adapters (TextMarker, TextRange, future PDF/Zotero/Browser-bridge adapters) implement this
/// so the reading engine and highlighters stay completely decoupled from AX internals.
public protocol TextAnchor: AnyObject {
    /// Live target window frame in Quartz (top-left origin) coordinates.
    func liveWindowFrame() -> CGRect?

    /// Live per-line screen rects for the entire sentence in Quartz coordinates.
    func sentenceLineRects() -> [CGRect]

    /// Live screen rects for a UTF-16 subrange within `SentenceUnit.displayText` in Quartz coordinates.
    func wordRects(for utf16Range: NSRange) -> [CGRect]
}

// MARK: - Sentence & Alignment Models

public struct SentenceUnit: Identifiable {
    public let id: UUID
    /// Original human-readable text used for alignment and HUD rendering.
    public let displayText: String
    /// Sanitized text passed to the TTS backend.
    public let spokenText: String
    /// Optional live screen anchor for in-place overlay highlighting.
    public let anchor: TextAnchor?
    /// True if this sentence was fetched via auto-continuation beyond the initial user selection.
    public let isContinued: Bool

    public init(
        id: UUID = UUID(),
        displayText: String,
        spokenText: String? = nil,
        anchor: TextAnchor? = nil,
        isContinued: Bool = false
    ) {
        self.id = id
        self.displayText = displayText
        self.spokenText = spokenText ?? displayText
        self.anchor = anchor
        self.isContinued = isContinued
    }
}

public struct WordTimestamp: Codable, Equatable, Sendable {
    public let word: String
    public let startTime: Double
    public let endTime: Double

    enum CodingKeys: String, CodingKey {
        case word
        case startTime = "start_time"
        case endTime = "end_time"
    }

    public init(word: String, startTime: Double, endTime: Double) {
        self.word = word
        self.startTime = startTime
        self.endTime = endTime
    }
}

public struct AlignedWord: Equatable, Sendable {
    /// UTF-16 range inside `SentenceUnit.displayText`.
    public let sourceRange: NSRange
    public let startTime: Double
    public let endTime: Double
    public let spokenText: String

    public init(sourceRange: NSRange, startTime: Double, endTime: Double, spokenText: String) {
        self.sourceRange = sourceRange
        self.startTime = startTime
        self.endTime = endTime
        self.spokenText = spokenText
    }
}

public struct SynthesizedAudio: Sendable {
    /// Raw 16-bit signed little-endian mono PCM bytes.
    public let pcmData: Data
    public let sampleRate: Double
    public let timestamps: [WordTimestamp]

    public var duration: Double {
        let frameCount = pcmData.count / MemoryLayout<Int16>.size
        return Double(frameCount) / sampleRate
    }

    public init(pcmData: Data, sampleRate: Double = 24_000, timestamps: [WordTimestamp]) {
        self.pcmData = pcmData
        self.sampleRate = sampleRate
        self.timestamps = timestamps
    }
}

// MARK: - Settings & Session State

public enum HighlightMode: String, Codable, CaseIterable, Sendable {
    case overlayWithHUDFallback = "overlay_with_hud_fallback"
    case overlayAndHUD = "overlay_and_hud"
    case hudOnly = "hud_only"
    case off = "off"

    public var displayName: String {
        switch self {
        case .overlayWithHUDFallback: return "In-Place Highlight (HUD Fallback)"
        case .overlayAndHUD: return "In-Place Highlight + Subtitle Bar"
        case .hudOnly: return "Subtitle Bar Only"
        case .off: return "Off"
        }
    }
}

public struct ReaderSettings: Codable, Equatable, Sendable {
    public static let minSpeed: Double = 0.75
    public static let maxSpeed: Double = 2.25
    public static let defaultSpeed: Double = 1.0
    public static let speedStep: Double = 0.10

    public static func clampedSpeed(_ value: Double) -> Double {
        let clamped = min(maxSpeed, max(minSpeed, value))
        return (clamped * 100.0).rounded() / 100.0
    }

    public var baseURL: String
    public var voice: String
    public var speed: Double
    public var autoContinue: Bool
    public var stopOnCodeBlock: Bool
    public var highlightMode: HighlightMode
    public var lookaheadCount: Int

    public static let `default` = ReaderSettings(
        baseURL: "http://127.0.0.1:8880",
        voice: "af_heart",
        speed: defaultSpeed,
        autoContinue: true,
        stopOnCodeBlock: true,
        highlightMode: .overlayWithHUDFallback,
        lookaheadCount: 2
    )

    public init(
        baseURL: String,
        voice: String,
        speed: Double,
        autoContinue: Bool,
        stopOnCodeBlock: Bool,
        highlightMode: HighlightMode,
        lookaheadCount: Int
    ) {
        self.baseURL = baseURL
        self.voice = voice
        self.speed = speed
        self.autoContinue = autoContinue
        self.stopOnCodeBlock = stopOnCodeBlock
        self.highlightMode = highlightMode
        self.lookaheadCount = lookaheadCount
    }

    private static let defaultsKey = "com.harry.kokororeader.settings.v1"

    public static func load() -> ReaderSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ReaderSettings.self, from: data) else {
            return .default
        }
        return decoded
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

public enum SessionState: Equatable, Sendable {
    case idle
    case capturing
    case loading
    case speaking
    case paused
    case error(String)

    public var isActive: Bool {
        switch self {
        case .idle, .error: return false
        case .capturing, .loading, .speaking, .paused: return true
        }
    }
}

/// Snapshot emitted to UI renderers (overlay, HUD, menu bar) on state or word-highlight ticks.
public struct PlaybackSnapshot {
    public let state: SessionState
    public let sentence: SentenceUnit?
    public let sentenceIndex: Int
    public let activeWord: AlignedWord?
    public let sourceAppPID: pid_t?
    public let stopReason: String?

    public init(
        state: SessionState,
        sentence: SentenceUnit? = nil,
        sentenceIndex: Int = 0,
        activeWord: AlignedWord? = nil,
        sourceAppPID: pid_t? = nil,
        stopReason: String? = nil
    ) {
        self.state = state
        self.sentence = sentence
        self.sentenceIndex = sentenceIndex
        self.activeWord = activeWord
        self.sourceAppPID = sourceAppPID
        self.stopReason = stopReason
    }
}
