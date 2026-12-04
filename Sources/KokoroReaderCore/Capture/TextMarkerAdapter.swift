import Foundation
import ApplicationServices

/// Entry tying a UTF-16 range inside a sentence's `displayText` to a live `AXTextMarkerRange`.
final class WordMarkerSpan {
    let utf16Range: NSRange
    let markerRange: AXTextMarkerRange

    init(utf16Range: NSRange, markerRange: AXTextMarkerRange) {
        self.utf16Range = utf16Range
        self.markerRange = markerRange
    }
}

/// Live `TextAnchor` backed by macOS `AXTextMarkerRange`s (Safari, Chrome, Arc, VS Code / Electron).
/// Queries `AXBoundsForTextMarkerRange` dynamically so scroll/resize updates stay accurate.
final class TextMarkerAnchor: TextAnchor {
    private let targetElement: AXUIElement
    private let appPID: pid_t
    private let sentenceRange: AXTextMarkerRange?
    private let wordSpans: [WordMarkerSpan]

    init(
        targetElement: AXUIElement,
        appPID: pid_t,
        sentenceRange: AXTextMarkerRange?,
        wordSpans: [WordMarkerSpan]
    ) {
        self.targetElement = targetElement
        self.appPID = appPID
        self.sentenceRange = sentenceRange
        self.wordSpans = wordSpans
    }

    func liveWindowFrame() -> CGRect? {
        AXHelpers.focusedWindowFrame(for: appPID)
    }

    func sentenceLineRects() -> [CGRect] {
        let winFrame = liveWindowFrame()
        var wordRects: [CGRect] = []
        wordRects.reserveCapacity(wordSpans.count)

        for span in wordSpans {
            if let rect = AXHelpers.asRect(
                AXHelpers.copyParamAttr(targetElement, "AXBoundsForTextMarkerRange", param: span.markerRange)
            ), AXHelpers.isPlausibleWordRect(rect, windowFrame: winFrame) {
                wordRects.append(rect)
            }
        }

        if !wordRects.isEmpty {
            return AXHelpers.mergeRectsByLine(wordRects)
        }

        if let sRange = sentenceRange,
           let rect = AXHelpers.asRect(
               AXHelpers.copyParamAttr(targetElement, "AXBoundsForTextMarkerRange", param: sRange)
           ), !rect.isNull, !rect.isInfinite, rect.width >= 2, rect.height >= 4 {
            if let win = winFrame, !rect.intersects(win.insetBy(dx: -4, dy: -4)) {
                return []
            }
            if let win = winFrame, rect.height > win.height * 0.85 {
                return []
            }
            return [rect]
        }

        return []
    }

    func wordRects(for utf16Range: NSRange) -> [CGRect] {
        guard utf16Range.length > 0 else { return [] }
        let winFrame = liveWindowFrame()
        var rects: [CGRect] = []

        for span in wordSpans {
            if NSIntersectionRange(span.utf16Range, utf16Range).length > 0 {
                if let rect = AXHelpers.asRect(
                    AXHelpers.copyParamAttr(targetElement, "AXBoundsForTextMarkerRange", param: span.markerRange)
                ), AXHelpers.isPlausibleWordRect(rect, windowFrame: winFrame) {
                    rects.append(rect)
                }
            }
        }
        return AXHelpers.mergeRectsByLine(rects)
    }
}

/// Live `DocumentSession` for WebKit (Safari) and Chromium/Electron (Chrome, Arc, VS Code AI chat).
final class TextMarkerSession: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName = "TextMarkerAdapter"
    let initialSentences: [SentenceUnit]

    private let targetElement: AXUIElement
    private let segmenter: SentenceSegmenter
    private let contentFilter: ContentFilter
    private let originAncestors: [AXNodeDescriptor]

    private var cursorMarker: AXTextMarker
    private var fetchedParagraphCount = 0
    private let maxAutoContinueParagraphs = 150
    private let maxConsecutiveSkips = 30
    private var isStopped = false

    init(
        appInfo: CapturedAppInfo,
        targetElement: AXUIElement,
        initialSentences: [SentenceUnit],
        endMarker: AXTextMarker,
        originAncestors: [AXNodeDescriptor],
        segmenter: SentenceSegmenter,
        contentFilter: ContentFilter
    ) {
        self.appInfo = appInfo
        self.targetElement = targetElement
        self.initialSentences = initialSentences
        self.cursorMarker = endMarker
        self.originAncestors = originAncestors
        self.segmenter = segmenter
        self.contentFilter = contentFilter
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        guard settings.autoContinue else {
            return .stopped(.unsupportedByAdapter)
        }
        guard !isStopped else {
            return .stopped(.endOfDocument)
        }

        var consecutiveSkips = 0

        while fetchedParagraphCount < maxAutoContinueParagraphs {
            // Advance to next paragraph end. If `cursorMarker` sits right on a paragraph boundary
            // (e.g. end of `AXParagraphTextMarkerRangeForTextMarker` in Safari WebKit), nudge forward
            // across the newline/block boundary first so we reliably enter the next paragraph.
            var stepBase = cursorMarker
            var nextMarker = AXHelpers.asTextMarker(
                AXHelpers.copyParamAttr(
                    targetElement,
                    "AXNextParagraphEndTextMarkerForTextMarker",
                    param: stepBase
                )
            )
            var nudges = 0
            while (nextMarker == nil || CFEqual(nextMarker!, cursorMarker)) && nudges < 4 {
                guard let nudged = AXHelpers.asTextMarker(
                    AXHelpers.copyParamAttr(targetElement, "AXNextTextMarkerForTextMarker", param: stepBase)
                ), !CFEqual(nudged, stepBase) else {
                    break
                }
                stepBase = nudged
                nudges += 1
                nextMarker = AXHelpers.asTextMarker(
                    AXHelpers.copyParamAttr(
                        targetElement,
                        "AXNextParagraphEndTextMarkerForTextMarker",
                        param: stepBase
                    )
                )
            }

            guard let resolvedNext = nextMarker, !CFEqual(resolvedNext, cursorMarker) else {
                AXHelpers.diagLog("[TextMarkerSession] EOF: nextParagraph did not advance after \(nudges) nudges (fetched=\(fetchedParagraphCount))")
                isStopped = true
                return .stopped(.endOfDocument)
            }

            let paraRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, stepBase, resolvedNext)
            let rawText = (AXHelpers.copyParamAttr(
                targetElement,
                "AXStringForTextMarkerRange",
                param: paraRange
            ) as? String) ?? ""

            // Probe DOM node at the first real word inside the newly stepped paragraph
            // (avoiding stray trailing newlines or icons sitting right on `cursorMarker`).
            let probeMarker: AXTextMarker = {
                var m = stepBase
                for _ in 0..<4 {
                    guard let nextWObj = AXHelpers.copyParamAttr(
                        targetElement,
                        "AXNextWordEndTextMarkerForTextMarker",
                        param: m
                    ), let nextWM = AXHelpers.asTextMarker(nextWObj), !CFEqual(nextWM, m) else {
                        break
                    }
                    let wr = AXTextMarkerRangeCreate(kCFAllocatorDefault, m, nextWM)
                    if let ws = AXHelpers.copyParamAttr(targetElement, "AXStringForTextMarkerRange", param: wr) as? String,
                       ws.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                        if let stepObj = AXHelpers.copyParamAttr(targetElement, "AXNextTextMarkerForTextMarker", param: m),
                           let stepM = AXHelpers.asTextMarker(stepObj) {
                            return stepM
                        }
                        return nextWM
                    }
                    m = nextWM
                }
                if let stepObj = AXHelpers.copyParamAttr(
                    targetElement,
                    "AXNextTextMarkerForTextMarker",
                    param: stepBase
                ), let stepM = AXHelpers.asTextMarker(stepObj) {
                    return stepM
                }
                return resolvedNext
            }()

            let ancestors: [AXNodeDescriptor]
            if let node = AXHelpers.asElement(
                AXHelpers.copyParamAttr(targetElement, "AXUIElementForTextMarker", param: probeMarker)
            ) {
                ancestors = AXHelpers.ancestorDescriptors(for: node, maxDepth: 12)
            } else {
                ancestors = []
            }

            let decision = contentFilter.evaluate(
                text: rawText,
                ancestors: ancestors,
                originAncestors: originAncestors,
                appInfo: appInfo,
                settings: settings
            )

            let shortPreview = rawText.replacingOccurrences(of: "\n", with: "\\n").prefix(60)
            let ancSummary = ancestors.prefix(4).map { "\($0.role)\($0.subrole.isEmpty ? "" : "(\($0.subrole))")\($0.domClasses.isEmpty ? "" : "." + $0.domClasses.prefix(2).joined(separator: "."))" }.joined(separator: " -> ")
            AXHelpers.diagLog("[TextMarkerSession] step(nudges=\(nudges)) decision=\(decision) text=\"\(shortPreview)\" anc=[\(ancSummary)]")

            switch decision {
            case .stop(let reason):
                isStopped = true
                return .stopped(reason)

            case .skip:
                cursorMarker = resolvedNext
                consecutiveSkips += 1
                if consecutiveSkips >= maxConsecutiveSkips {
                    AXHelpers.diagLog("[TextMarkerSession] Stopped: maxConsecutiveSkips (\(maxConsecutiveSkips)) reached")
                    isStopped = true
                    return .stopped(.containerBoundaryReached)
                }
                continue

            case .read:
                let blockStart = stepBase
                cursorMarker = resolvedNext
                fetchedParagraphCount += 1

                let sentences = TextMarkerAdapter.buildSentences(
                    target: targetElement,
                    appPID: appInfo.pid,
                    blockStart: blockStart,
                    blockEnd: resolvedNext,
                    blockText: rawText,
                    segmenter: segmenter,
                    isContinued: true
                )
                if sentences.isEmpty {
                    consecutiveSkips += 1
                    if consecutiveSkips >= maxConsecutiveSkips {
                        isStopped = true
                        return .stopped(.endOfDocument)
                    }
                    continue
                }
                return .sentences(sentences)
            }
        }

        isStopped = true
        return .stopped(.maxParagraphLimitReached)
    }
}

/// Primary adapter for Safari, Chrome, Arc, Edge, VS Code (Antigravity / Claude Code webviews),
/// and any macOS app exposing `AXSelectedTextMarkerRange`.
public struct TextMarkerAdapter: DocumentAdapter {
    public let name = "TextMarkerAdapter"
    public let priority = 50

    private let segmenter: SentenceSegmenter
    private let contentFilter: ContentFilter

    public init(
        segmenter: SentenceSegmenter = SentenceSegmenter(),
        contentFilter: ContentFilter = ContentFilter()
    ) {
        self.segmenter = segmenter
        self.contentFilter = contentFilter
    }

    public func canHandle(app: CapturedAppInfo) -> Bool {
        true
    }

    public func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        let appEl = AXUIElementCreateApplication(app.pid)

        // Enable Chromium/Electron accessibility tree on demand
        AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: app)

        var focused = AXHelpers.elementAttr(appEl, kAXFocusedUIElementAttribute)
        var resolved = focused.flatMap { findMarkerTarget(from: $0) }

        // If Chromium/Electron just activated its AX tree, give it one brief 120ms tick to populate
        if resolved == nil && app.isChromiumOrElectron {
            Thread.sleep(forTimeInterval: 0.12)
            focused = AXHelpers.elementAttr(appEl, kAXFocusedUIElementAttribute)
            resolved = focused.flatMap { findMarkerTarget(from: $0) }
        }

        guard let (target, markerRange) = resolved else { return nil }

        guard let rawSelection = AXHelpers.copyParamAttr(
            target,
            "AXStringForTextMarkerRange",
            param: markerRange
        ) as? String else { return nil }

        let cleanedCheck = SentenceSegmenter.sanitizeForSpeech(rawSelection)
        guard !cleanedCheck.isEmpty else { return nil }

        // Normalize start/end marker order (Chromium reverses start/end when dragging bottom-to-top)
        let (orderedStart, orderedEnd) = normalizeMarkerOrder(
            target: target,
            markerRange: markerRange,
            selectionText: rawSelection
        )

        // Expand partial sentence selection outward to full enclosing sentence(s) via enclosing paragraph(s).
        // If `autoContinue` is enabled, we also keep the remaining sentences of the enclosing paragraph
        // seamlessly queued and set the continuation cursor cleanly at the end of that paragraph.
        let (sentences, sessionEndMarker) = buildExpandedInitialSentences(
            target: target,
            appPID: app.pid,
            orderedStart: orderedStart,
            orderedEnd: orderedEnd,
            rawSelection: rawSelection,
            settings: settings
        )
        guard !sentences.isEmpty else { return nil }

        let originAncestors: [AXNodeDescriptor]
        if let endNode = AXHelpers.asElement(
            AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: orderedStart)
        ) {
            originAncestors = AXHelpers.ancestorDescriptors(for: endNode, maxDepth: 12)
        } else {
            originAncestors = []
        }

        return TextMarkerSession(
            appInfo: app,
            targetElement: target,
            initialSentences: sentences,
            endMarker: sessionEndMarker,
            originAncestors: originAncestors,
            segmenter: segmenter,
            contentFilter: contentFilter
        )
    }

    /// Snap a potentially partial user selection to full sentence boundaries (start of first touched
    /// sentence -> end of last touched sentence, or end of enclosing paragraph when auto-continuing).
    private func buildExpandedInitialSentences(
        target: AXUIElement,
        appPID: pid_t,
        orderedStart: AXTextMarker,
        orderedEnd: AXTextMarker,
        rawSelection: String,
        settings: ReaderSettings
    ) -> ([SentenceUnit], AXTextMarker) {
        let startParaMarker: AXTextMarker? = {
            if let r = AXHelpers.asTextMarkerRange(
                AXHelpers.copyParamAttr(target, "AXParagraphTextMarkerRangeForTextMarker", param: orderedStart)
            ) {
                return AXTextMarkerRangeCopyStartMarker(r)
            }
            return nil
        }()

        let endParaMarker: AXTextMarker? = {
            if let r = AXHelpers.asTextMarkerRange(
                AXHelpers.copyParamAttr(target, "AXParagraphTextMarkerRangeForTextMarker", param: orderedEnd)
            ) {
                return AXTextMarkerRangeCopyEndMarker(r)
            }
            return nil
        }()

        if let pStart = startParaMarker, let pEnd = endParaMarker {
            let expandedRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, pStart, pEnd)
            if let expandedText = AXHelpers.copyParamAttr(
                target,
                "AXStringForTextMarkerRange",
                param: expandedRange
            ) as? String,
               !expandedText.isEmpty,
               expandedText.utf16.count <= 12_000 {
                let prefixRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, pStart, orderedStart)
                let prefixText = (AXHelpers.copyParamAttr(
                    target,
                    "AXStringForTextMarkerRange",
                    param: prefixRange
                ) as? String) ?? ""
                var selStartUTF16 = prefixText.utf16.count
                // Backup: if prefix query returned 0 even though orderedStart != pStart, locate rawSelection inside expandedText
                if selStartUTF16 == 0 && !CFEqual(pStart, orderedStart) {
                    let found = (expandedText as NSString).range(of: rawSelection)
                    if found.location != NSNotFound {
                        selStartUTF16 = found.location
                    }
                }
                let selEndUTF16 = min(expandedText.utf16.count, selStartUTF16 + max(1, rawSelection.utf16.count))

                let slices = segmenter.segment(expandedText)
                if !slices.isEmpty {
                    // Find first sentence touching or after `selStartUTF16`
                    let firstIdx = slices.firstIndex { ($0.utf16Range.location + $0.utf16Range.length) > selStartUTF16 } ?? 0
                    // Find last sentence touching `selEndUTF16`
                    let lastTouchedIdx = slices.lastIndex { $0.utf16Range.location < selEndUTF16 } ?? firstIdx
                    let finalEndIdx = settings.autoContinue ? (slices.count - 1) : max(firstIdx, lastTouchedIdx)

                    let allUnits = Self.buildSentences(
                        target: target,
                        appPID: appPID,
                        blockStart: pStart,
                        blockEnd: pEnd,
                        blockText: expandedText,
                        segmenter: segmenter,
                        isContinued: false
                    )
                    if allUnits.count == slices.count, firstIdx <= finalEndIdx, finalEndIdx < allUnits.count {
                        var selectedUnits: [SentenceUnit] = []
                        selectedUnits.reserveCapacity(finalEndIdx - firstIdx + 1)
                        for idx in firstIdx...finalEndIdx {
                            let u = allUnits[idx]
                            let continued = idx > lastTouchedIdx
                            selectedUnits.append(SentenceUnit(
                                id: u.id,
                                displayText: u.displayText,
                                spokenText: u.spokenText,
                                anchor: u.anchor,
                                isContinued: continued
                            ))
                        }
                        return (selectedUnits, pEnd)
                    }
                }
            }
        }

        // Fallback: use exact user selection bounds without expansion
        let fallback = Self.buildSentences(
            target: target,
            appPID: appPID,
            blockStart: orderedStart,
            blockEnd: orderedEnd,
            blockText: rawSelection,
            segmenter: segmenter,
            isContinued: false
        )
        return (fallback, orderedEnd)
    }

    // MARK: - Marker Target & Order Normalization

    private func findMarkerTarget(from focused: AXUIElement) -> (AXUIElement, AXTextMarkerRange)? {
        if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(focused, "AXSelectedTextMarkerRange")) {
            return (focused, range)
        }
        if let webArea = AXHelpers.findAncestor(focused, matchingRole: "AXWebArea"),
           let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(webArea, "AXSelectedTextMarkerRange")) {
            return (webArea, range)
        }
        return nil
    }

    private func normalizeMarkerOrder(
        target: AXUIElement,
        markerRange: AXTextMarkerRange,
        selectionText: String
    ) -> (AXTextMarker, AXTextMarker) {
        let rawStart = AXTextMarkerRangeCopyStartMarker(markerRange)
        let rawEnd = AXTextMarkerRangeCopyEndMarker(markerRange)

        let selHead = firstAlnumPrefix(selectionText, maxChars: 16)
        guard !selHead.isEmpty else { return (rawStart, rawEnd) }

        let startSample = sampleForwardText(target: target, from: rawStart, wordSteps: 3)
        let startMatches = !startSample.isEmpty && (startSample.hasPrefix(selHead) || selHead.hasPrefix(startSample))
        if startMatches {
            return (rawStart, rawEnd)
        }

        let endSample = sampleForwardText(target: target, from: rawEnd, wordSteps: 3)
        let endMatches = !endSample.isEmpty && (endSample.hasPrefix(selHead) || selHead.hasPrefix(endSample))
        if endMatches {
            // Reversed drag selection detected -> swap start & end
            return (rawEnd, rawStart)
        }

        return (rawStart, rawEnd)
    }

    private func sampleForwardText(target: AXUIElement, from marker: AXTextMarker, wordSteps: Int) -> String {
        var cur = marker
        var collected = ""
        for _ in 0..<wordSteps {
            guard let nextObj = AXHelpers.copyParamAttr(target, "AXNextWordEndTextMarkerForTextMarker", param: cur),
                  let nextM = AXHelpers.asTextMarker(nextObj),
                  !CFEqual(nextM, cur) else { break }
            let r = AXTextMarkerRangeCreate(kCFAllocatorDefault, cur, nextM)
            if let s = AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: r) as? String {
                collected += s
            }
            cur = nextM
        }
        return firstAlnumPrefix(collected, maxChars: 16)
    }

    private func firstAlnumPrefix(_ s: String, maxChars: Int) -> String {
        let filtered = s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(filtered.prefix(maxChars)))
    }

    // MARK: - Block -> Anchored Sentences

    static func buildSentences(
        target: AXUIElement,
        appPID: pid_t,
        blockStart: AXTextMarker,
        blockEnd: AXTextMarker,
        blockText: String,
        segmenter: SentenceSegmenter,
        isContinued: Bool
    ) -> [SentenceUnit] {
        let slices = segmenter.segment(blockText)
        guard !slices.isEmpty else { return [] }

        // Walk word markers once for the entire block so each sentence gets exact word-level highlight anchors
        let blockWordSpans = buildWordMarkerSpans(
            target: target,
            blockStart: blockStart,
            blockEnd: blockEnd,
            blockText: blockText
        )

        var units: [SentenceUnit] = []
        units.reserveCapacity(slices.count)

        for slice in slices {
            let sLoc = slice.utf16Range.location
            let sEnd = sLoc + slice.utf16Range.length

            // Filter word spans falling inside this sentence and rebase their UTF-16 ranges to 0-based sentence offsets
            var localSpans: [WordMarkerSpan] = []
            for span in blockWordSpans {
                let inter = NSIntersectionRange(span.utf16Range, slice.utf16Range)
                if inter.length > 0 {
                    let localRange = NSRange(location: inter.location - sLoc, length: inter.length)
                    localSpans.append(WordMarkerSpan(utf16Range: localRange, markerRange: span.markerRange))
                } else if span.utf16Range.location >= sEnd {
                    break
                }
            }

            let sentenceMarkerRange: AXTextMarkerRange?
            if let first = localSpans.first, let last = localSpans.last {
                let sm = AXTextMarkerRangeCopyStartMarker(first.markerRange)
                let em = AXTextMarkerRangeCopyEndMarker(last.markerRange)
                sentenceMarkerRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, sm, em)
            } else {
                sentenceMarkerRange = nil
            }

            let anchor = TextMarkerAnchor(
                targetElement: target,
                appPID: appPID,
                sentenceRange: sentenceMarkerRange,
                wordSpans: localSpans
            )

            units.append(SentenceUnit(
                displayText: slice.displayText,
                spokenText: slice.spokenText,
                anchor: anchor,
                isContinued: isContinued
            ))
        }

        return units
    }

    private static func buildWordMarkerSpans(
        target: AXUIElement,
        blockStart: AXTextMarker,
        blockEnd: AXTextMarker,
        blockText: String
    ) -> [WordMarkerSpan] {
        let ns = blockText as NSString
        let totalLen = ns.length
        guard totalLen > 0 else { return [] }

        // Cap word-marker stepping on giant selections (e.g., 2000+ words) so capture stays instant (<150ms)
        let maxWordSteps = min(900, max(120, totalLen))
        var spans: [WordMarkerSpan] = []
        var cur = blockStart
        var offset = 0

        for _ in 0..<maxWordSteps {
            if offset >= totalLen || CFEqual(cur, blockEnd) { break }

            guard let nextObj = AXHelpers.copyParamAttr(
                target,
                "AXNextWordEndTextMarkerForTextMarker",
                param: cur
            ), let nextM = AXHelpers.asTextMarker(nextObj) else {
                break
            }

            if CFEqual(nextM, cur) { break }

            let wordRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, cur, nextM)
            guard let piece = AXHelpers.copyParamAttr(
                target,
                "AXStringForTextMarkerRange",
                param: wordRange
            ) as? String, !piece.isEmpty else {
                cur = nextM
                continue
            }

            // Locate `piece` near `offset` in `blockText` (bounded window handles minor whitespace/newline shifts)
            let pieceNS = piece as NSString
            let searchLen = min(totalLen - offset, pieceNS.length + 24)
            let searchArea = NSRange(location: offset, length: max(0, searchLen))
            let found = ns.range(of: piece, options: [], range: searchArea)

            let matchedRange: NSRange
            if found.location != NSNotFound {
                matchedRange = found
                offset = found.location + found.length
            } else {
                // Try matching trimmed piece (handles AX inserting/dropping leading spaces or \u{FFFC})
                let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}")))
                if !trimmed.isEmpty {
                    let foundTrim = ns.range(of: trimmed, options: [], range: searchArea)
                    if foundTrim.location != NSNotFound {
                        matchedRange = foundTrim
                        offset = foundTrim.location + foundTrim.length
                    } else {
                        cur = nextM
                        continue
                    }
                } else {
                    cur = nextM
                    continue
                }
            }

            // Only store spans containing at least one non-whitespace character
            let trimmedText = ns.substring(with: matchedRange)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}")))
            if !trimmedText.isEmpty {
                // Tighten matchedRange to skip leading whitespace so word alignment is exact
                let tightRange = ns.range(of: trimmedText, options: [], range: matchedRange)
                let finalRange = tightRange.location != NSNotFound ? tightRange : matchedRange
                spans.append(WordMarkerSpan(utf16Range: finalRange, markerRange: wordRange))
            }

            cur = nextM
        }

        return spans
    }
}
