import Foundation
import ApplicationServices

/// Live `TextAnchor` for standard macOS AppKit / Cocoa text views (`AXValue` + `AXBoundsForRange`),
/// such as Apple Notes, TextEdit, Mail, and Preview.
final class TextRangeAnchor: TextAnchor {
    private let element: AXUIElement
    private let appPID: pid_t
    private let baseUTF16Location: Int
    private let sentenceUTF16Length: Int

    init(element: AXUIElement, appPID: pid_t, baseUTF16Location: Int, sentenceUTF16Length: Int) {
        self.element = element
        self.appPID = appPID
        self.baseUTF16Location = baseUTF16Location
        self.sentenceUTF16Length = sentenceUTF16Length
    }

    func liveWindowFrame() -> CGRect? {
        AXHelpers.focusedWindowFrame(for: appPID)
    }

    func sentenceLineRects() -> [CGRect] {
        guard sentenceUTF16Length > 0 else { return [] }
        let winFrame = liveWindowFrame()
        // Sample in short spans so multi-line sentences get clean per-line merged rectangles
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

final class TextRangeSession: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName = "TextRangeAdapter"
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?

    private let element: AXUIElement
    private let fullValueNS: NSString
    private var cursorUTF16: Int
    private let segmenter: SentenceSegmenter

    init(
        appInfo: CapturedAppInfo,
        element: AXUIElement,
        fullValue: String,
        initialSentences: [SentenceUnit],
        selectionFingerprint: SelectionFingerprint?,
        nextCursorUTF16: Int,
        segmenter: SentenceSegmenter
    ) {
        self.appInfo = appInfo
        self.element = element
        self.fullValueNS = fullValue as NSString
        self.initialSentences = initialSentences
        self.selectionFingerprint = selectionFingerprint
        self.cursorUTF16 = nextCursorUTF16
        self.segmenter = segmenter
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        guard settings.autoContinue else {
            return .stopped(.unsupportedByAdapter)
        }
        while cursorUTF16 < fullValueNS.length {
            // Find next paragraph boundary (\n)
            let searchRange = NSRange(location: cursorUTF16, length: fullValueNS.length - cursorUTF16)
            let newlineRange = fullValueNS.range(of: "\n", options: [], range: searchRange)
            let chunkEnd = newlineRange.location != NSNotFound ? (newlineRange.location + newlineRange.length) : fullValueNS.length
            let chunkStart = cursorUTF16
            cursorUTF16 = chunkEnd

            let chunk = fullValueNS.substring(with: NSRange(location: chunkStart, length: chunkEnd - chunkStart))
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

/// Standard Cocoa adapter using `AXSelectedText`, `AXValue`, and `AXSelectedTextRange`.
public struct TextRangeAdapter: DocumentAdapter {
    public let name = "TextRangeAdapter"
    public let priority = 30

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
        let appEl = AXUIElementCreateApplication(app.pid)
        guard let focused = AXHelpers.elementAttr(appEl, kAXFocusedUIElementAttribute) else {
            return .unsupported
        }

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

        let fullValue = AXHelpers.stringAttr(focused, kAXValueAttribute) ?? ""

        if !fullValue.isEmpty, let r = selRange, r.location >= 0, r.length > 0 {
            let fullNS = fullValue as NSString
            if r.location + r.length <= fullNS.length {
                // Expand partial selection outward to enclosing paragraph(s), then snap cleanly to full sentences
                let selEnd = r.location + r.length
                let beforeRange = NSRange(location: 0, length: r.location)
                let prevNewline = fullNS.range(of: "\n", options: .backwards, range: beforeRange)
                let paraStart = (prevNewline.location != NSNotFound) ? (prevNewline.location + prevNewline.length) : 0

                let afterRange = NSRange(location: selEnd, length: fullNS.length - selEnd)
                let nextNewline = fullNS.range(of: "\n", options: [], range: afterRange)
                let paraEnd = (nextNewline.location != NSNotFound) ? (nextNewline.location + nextNewline.length) : fullNS.length

                let paraText = fullNS.substring(with: NSRange(location: paraStart, length: paraEnd - paraStart))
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
                        fullValue: fullValue,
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
                    fullValue: fullValue,
                    initialSentences: units,
                    selectionFingerprint: fingerprint,
                    nextCursorUTF16: r.location + r.length,
                    segmenter: segmenter
                ))
            }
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
