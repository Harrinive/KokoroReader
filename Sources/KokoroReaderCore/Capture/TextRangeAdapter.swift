import Foundation
import ApplicationServices

/// Live `TextAnchor` for standard macOS AppKit / Cocoa text views (`AXValue` / `AXStringForRange` + `AXBoundsForRange`),
/// such as Apple Notes, TextEdit, Mail, Xcode, and Preview.
final class TextRangeAnchor: TextAnchor {
    private let element: AXUIElement
    private let appPID: pid_t
    private let baseUTF16Location: Int
    private let sentenceUTF16Length: Int

    private var cachedFrame: CGRect?
    private var cachedFrameTime: CFAbsoluteTime = 0

    init(element: AXUIElement, appPID: pid_t, baseUTF16Location: Int, sentenceUTF16Length: Int) {
        self.element = element
        self.appPID = appPID
        self.baseUTF16Location = baseUTF16Location
        self.sentenceUTF16Length = sentenceUTF16Length
    }

    func liveWindowFrame() -> CGRect? {
        let now = CFAbsoluteTimeGetCurrent()
        if now - cachedFrameTime < 0.12 {
            return cachedFrame
        }
        let frame = AXHelpers.focusedWindowFrame(for: appPID)
        cachedFrame = frame
        cachedFrameTime = now
        return frame
    }

    func sentenceLineRects() -> [CGRect] {
        guard sentenceUTF16Length > 0 else { return [] }
        let winFrame = liveWindowFrame()
        var rects: [CGRect] = []
        let step = 12
        var offset = 0
        while offset < sentenceUTF16Length {
            let chunkLen = min(step, sentenceUTF16Length - offset)
            if let r = queryBounds(location: baseUTF16Location + offset, length: chunkLen),
               AXHelpers.isPlausibleWordRect(r, windowFrame: winFrame) {
                rects.append(r)
            }
            offset += chunkLen
        }
        return AXHelpers.mergeRectsByLine(rects)
    }

    func wordRects(for utf16Range: NSRange) -> [CGRect] {
        guard utf16Range.length > 0 else { return [] }
        let winFrame = liveWindowFrame()
        if let rect = queryBounds(location: baseUTF16Location + utf16Range.location, length: utf16Range.length),
           AXHelpers.isPlausibleWordRect(rect, windowFrame: winFrame) {
            return [rect]
        }
        return []
    }

    private func queryBounds(location: Int, length: Int) -> CGRect? {
        var cfRange = CFRange(location: location, length: length)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return nil }
        return AXHelpers.asRect(
            AXHelpers.copyParamAttr(element, kAXBoundsForRangeParameterizedAttribute, param: rangeVal)
        )
    }
}

/// Backing text source for `TextRangeSession`: either a small in-memory `AXValue` snapshot or
/// lazy windowed `AXStringForRange` reads so huge native documents (Xcode, Notes, Terminal) never
/// copy megabytes of text over Mach IPC during capture.
enum TextRangeSource {
    case snapshot(NSString)
    case windowed(element: AXUIElement, totalLength: Int)

    var totalLength: Int {
        switch self {
        case .snapshot(let ns): return ns.length
        case .windowed(_, let total): return total
        }
    }

    func readChunk(from location: Int, maxLength: Int) -> String? {
        let remaining = totalLength - location
        guard location >= 0, remaining > 0 else { return nil }
        let len = min(maxLength, remaining)
        switch self {
        case .snapshot(let ns):
            return ns.substring(with: NSRange(location: location, length: len))
        case .windowed(let el, _):
            return TextRangeAdapter.queryString(on: el, location: location, length: len)
        }
    }
}

final class TextRangeSession: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName = "TextRangeAdapter"
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?

    private let element: AXUIElement
    private let source: TextRangeSource
    private var cursorUTF16: Int
    private let segmenter: SentenceSegmenter

    init(
        appInfo: CapturedAppInfo,
        element: AXUIElement,
        source: TextRangeSource,
        initialSentences: [SentenceUnit],
        selectionFingerprint: SelectionFingerprint?,
        nextCursorUTF16: Int,
        segmenter: SentenceSegmenter
    ) {
        self.appInfo = appInfo
        self.element = element
        self.source = source
        self.initialSentences = initialSentences
        self.selectionFingerprint = selectionFingerprint
        self.cursorUTF16 = nextCursorUTF16
        self.segmenter = segmenter
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        guard settings.autoContinue else {
            return .stopped(.unsupportedByAdapter)
        }
        let totalLen = source.totalLength
        while cursorUTF16 < totalLen {
            guard let window = source.readChunk(from: cursorUTF16, maxLength: 4096), !window.isEmpty else {
                break
            }
            let windowNS = window as NSString
            let newlineRange = windowNS.range(of: "\n")
            let localEnd: Int
            if newlineRange.location != NSNotFound {
                localEnd = newlineRange.location + newlineRange.length
            } else {
                localEnd = windowNS.length
            }
            let chunkStart = cursorUTF16
            cursorUTF16 += localEnd

            let chunk = windowNS.substring(with: NSRange(location: 0, length: localEnd))
            // Stop on Markdown fenced code block delimiter (```) in plain-text/Markdown editors
            if settings.stopOnCodeBlock && chunk.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("```") {
                return .stopped(.codeBlockEncountered)
            }

            let slices = segmenter.segment(chunk)
            if slices.isEmpty { continue }

            let units = slices.map { slice in
                SentenceUnit(
                    displayText: slice.displayText,
                    spokenText: slice.spokenText,
                    anchor: TextRangeAnchor(
                        element: element,
                        appPID: appInfo.pid,
                        baseUTF16Location: chunkStart + slice.utf16Range.location,
                        sentenceUTF16Length: slice.utf16Range.length
                    ),
                    isContinued: true
                )
            }
            return .sentences(units)
        }

        return .stopped(.endOfDocument)
    }
}

/// Standard Cocoa adapter using `AXSelectedText`, `AXSelectedTextRange`, and either bounded
/// `AXStringForRange` (for large documents) or `AXValue` (for small text fields).
public struct TextRangeAdapter: DocumentAdapter {
    public let name = "TextRangeAdapter"
    public let priority = 30

    /// Above this UTF-16 length, avoid copying `kAXValueAttribute` over Mach IPC and use
    /// bounded `kAXStringForRangeParameterizedAttribute` windows instead.
    private static let fullValueThresholdUTF16 = 20_000
    private static let expansionRadiusUTF16 = 2_500

    private let segmenter: SentenceSegmenter

    public init(segmenter: SentenceSegmenter = SentenceSegmenter()) {
        self.segmenter = segmenter
    }

    public func canHandle(app: CapturedAppInfo) -> Bool {
        true
    }

    public func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        if case .captured(let session) = probeSelection(app: app, settings: settings, existingFingerprint: nil) {
            return session
        }
        return nil
    }

    public func probeSelection(
        app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> SelectionProbeResult {
        let appEl = AXHelpers.applicationElement(for: app.pid)
        guard let focused = AXHelpers.elementAttr(appEl, kAXFocusedUIElementAttribute) else {
            return .unsupported
        }
        AXHelpers.applyDefaultTimeout(focused)

        let rawSelectedText = AXHelpers.stringAttr(focused, kAXSelectedTextAttribute)
        let selRange = AXHelpers.asRange(AXHelpers.copyAttr(focused, kAXSelectedTextRangeAttribute))

        guard let selectedText = rawSelectedText,
              !SentenceSegmenter.sanitizeForSpeech(selectedText).isEmpty else {
            if rawSelectedText != nil || selRange != nil {
                return .confirmedEmpty
            }
            return .unsupported
        }

        let fingerprint = SelectionFingerprint(
            appPID: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            rawText: selectedText,
            utf16Range: selRange.map { NSRange(location: $0.location, length: $0.length) }
        )
        if let existing = existingFingerprint, existing == fingerprint {
            return .unchanged
        }

        var slices = segmenter.segment(selectedText)
        guard !slices.isEmpty else { return .confirmedEmpty }
        let fastFirst = segmenter.refineSliceForFastStart(slices[0], in: selectedText)
        if fastFirst.count > 1 {
            slices.replaceSubrange(0...0, with: fastFirst)
        }

        if let r = selRange, r.location >= 0, r.length > 0,
           let resolved = resolveDocumentWindow(for: focused, selRange: r) {
            let (source, windowText, windowOriginUTF16) = resolved
            let windowNS = windowText as NSString
            let selEnd = r.location + r.length
            let localSelStart = max(0, min(windowNS.length, r.location - windowOriginUTF16))
            let localSelEnd = max(localSelStart, min(windowNS.length, selEnd - windowOriginUTF16))

            let beforeRange = NSRange(location: 0, length: localSelStart)
            let prevNewline = windowNS.range(of: "\n", options: .backwards, range: beforeRange)
            let localParaStart = (prevNewline.location != NSNotFound) ? (prevNewline.location + prevNewline.length) : 0

            let afterRange = NSRange(location: localSelEnd, length: windowNS.length - localSelEnd)
            let nextNewline = windowNS.range(of: "\n", options: [], range: afterRange)
            let localParaEnd = (nextNewline.location != NSNotFound) ? (nextNewline.location + nextNewline.length) : windowNS.length

            let paraStart = windowOriginUTF16 + localParaStart
            let paraEnd = windowOriginUTF16 + localParaEnd
            let paraText = windowNS.substring(with: NSRange(location: localParaStart, length: localParaEnd - localParaStart))
            let paraSlices = segmenter.segment(paraText)

            if !paraSlices.isEmpty {
                let localStart = r.location - paraStart
                let localEnd = selEnd - paraStart
                let firstIdx = paraSlices.firstIndex { ($0.utf16Range.location + $0.utf16Range.length) > localStart } ?? 0
                let lastTouchedIdx = paraSlices.lastIndex { $0.utf16Range.location < localEnd } ?? firstIdx
                let finalEndIdx = settings.autoContinue ? (paraSlices.count - 1) : max(firstIdx, lastTouchedIdx)

                var units: [SentenceUnit] = []
                for idx in firstIdx...finalEndIdx {
                    let baseSlice = paraSlices[idx]
                    let refined = (idx == firstIdx)
                        ? segmenter.refineSliceForFastStart(baseSlice, in: paraText)
                        : [baseSlice]
                    for slice in refined {
                        units.append(SentenceUnit(
                            displayText: slice.displayText,
                            spokenText: slice.spokenText,
                            anchor: TextRangeAnchor(
                                element: focused,
                                appPID: app.pid,
                                baseUTF16Location: paraStart + slice.utf16Range.location,
                                sentenceUTF16Length: slice.utf16Range.length
                            ),
                            isContinued: idx > lastTouchedIdx
                        ))
                    }
                }
                return .captured(TextRangeSession(
                    appInfo: app,
                    element: focused,
                    source: source,
                    initialSentences: units,
                    selectionFingerprint: fingerprint,
                    nextCursorUTF16: paraEnd,
                    segmenter: segmenter
                ))
            }

            let units = slices.map { slice in
                SentenceUnit(
                    displayText: slice.displayText,
                    spokenText: slice.spokenText,
                    anchor: TextRangeAnchor(
                        element: focused,
                        appPID: app.pid,
                        baseUTF16Location: r.location + slice.utf16Range.location,
                        sentenceUTF16Length: slice.utf16Range.length
                    ),
                    isContinued: false
                )
            }
            return .captured(TextRangeSession(
                appInfo: app,
                element: focused,
                source: source,
                initialSentences: units,
                selectionFingerprint: fingerprint,
                nextCursorUTF16: selEnd,
                segmenter: segmenter
            ))
        }

        // Selected text available via AXSelectedText, but no AXValue/range for continuation or bounds
        let units = slices.map { slice in
            SentenceUnit(displayText: slice.displayText, spokenText: slice.spokenText, anchor: nil, isContinued: false)
        }
        return .captured(StaticTextSession(
            appInfo: app,
            adapterName: name,
            initialSentences: units,
            selectionFingerprint: fingerprint
        ))
    }

    // MARK: - Windowed vs Snapshot Document Read

    private func resolveDocumentWindow(
        for focused: AXUIElement,
        selRange: CFRange
    ) -> (source: TextRangeSource, windowText: String, windowOriginUTF16: Int)? {
        let selEnd = selRange.location + selRange.length
        let numChars = (AXHelpers.copyAttr(focused, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue

        // Prefer bounded AXStringForRange when the document is large (or AXNumberOfCharacters is huge)
        // so we never copy hundreds of KB / MB over Mach IPC.
        if let total = numChars, total > Self.fullValueThresholdUTF16, selEnd <= total {
            let winStart = max(0, selRange.location - Self.expansionRadiusUTF16)
            let winEnd = min(total, selEnd + Self.expansionRadiusUTF16)
            if let text = Self.queryString(on: focused, location: winStart, length: winEnd - winStart),
               !text.isEmpty {
                return (.windowed(element: focused, totalLength: total), text, winStart)
            }
        }

        // Small document: read full AXValue in one call
        if let fullValue = AXHelpers.stringAttr(focused, kAXValueAttribute), !fullValue.isEmpty {
            let fullNS = fullValue as NSString
            if selEnd <= fullNS.length {
                return (.snapshot(fullNS), fullValue, 0)
            }
        }

        // Fallback for views that omit AXValue but expose AXNumberOfCharacters + AXStringForRange
        if let total = numChars, total > 0, selEnd <= total {
            let winStart = max(0, selRange.location - Self.expansionRadiusUTF16)
            let winEnd = min(total, selEnd + Self.expansionRadiusUTF16)
            if let text = Self.queryString(on: focused, location: winStart, length: winEnd - winStart),
               !text.isEmpty {
                return (.windowed(element: focused, totalLength: total), text, winStart)
            }
        }

        return nil
    }

    static func queryString(on element: AXUIElement, location: Int, length: Int) -> String? {
        guard location >= 0, length > 0 else { return nil }
        var cfRange = CFRange(location: location, length: length)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return nil }
        return AXHelpers.copyParamAttr(element, kAXStringForRangeParameterizedAttribute, param: rangeVal) as? String
    }
}

/// Simple session with no continuation stream (used by AXSelectedText-only and Clipboard fallback).
final class StaticTextSession: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName: String
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?

    init(
        appInfo: CapturedAppInfo,
        adapterName: String,
        initialSentences: [SentenceUnit],
        selectionFingerprint: SelectionFingerprint? = nil
    ) {
        self.appInfo = appInfo
        self.adapterName = adapterName
        self.initialSentences = initialSentences
        self.selectionFingerprint = selectionFingerprint
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        .stopped(.unsupportedByAdapter)
    }
}
