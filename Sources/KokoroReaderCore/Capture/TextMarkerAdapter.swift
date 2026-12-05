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

/// Thread-safe lazy holder for a paragraph block's `WordMarkerSpan`s.
/// Allows initial selection capture to return immediately (dispatching TTS HTTP #0 right away)
/// while AX word-marker stepping runs concurrently on a background queue.
final class BlockWordSpans: @unchecked Sendable {
    private static let buildQueue = DispatchQueue(
        label: "com.harry.kokororeader.wordspans",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let lock = NSLock()
    private let readyGroup = DispatchGroup()
    private var spans: [WordMarkerSpan] = []

    init(immediate spans: [WordMarkerSpan]) {
        self.spans = spans
    }

    init(asyncBuild: @escaping @Sendable () -> [WordMarkerSpan]) {
        readyGroup.enter()
        Self.buildQueue.async { [weak self] in
            let built = asyncBuild()
            guard let self = self else { return }
            self.lock.lock()
            self.spans = built
            self.lock.unlock()
            self.readyGroup.leave()
        }
    }

    func resolvedSpans() -> [WordMarkerSpan] {
        readyGroup.wait()
        lock.lock()
        let result = spans
        lock.unlock()
        return result
    }
}

/// Live `TextAnchor` backed by macOS `AXTextMarkerRange`s (Safari, Chrome, Arc, VS Code / Electron).
/// Queries `AXBoundsForTextMarkerRange` dynamically so scroll/resize updates stay accurate.
final class TextMarkerAnchor: TextAnchor {
    private let targetElement: AXUIElement
    private let appPID: pid_t
    private let sliceUTF16Range: NSRange
    private let blockSpans: BlockWordSpans

    private var resolvedLocalSpans: [WordMarkerSpan]?
    private var resolvedSentenceRange: AXTextMarkerRange?

    init(
        targetElement: AXUIElement,
        appPID: pid_t,
        sliceUTF16Range: NSRange,
        blockSpans: BlockWordSpans
    ) {
        self.targetElement = targetElement
        self.appPID = appPID
        self.sliceUTF16Range = sliceUTF16Range
        self.blockSpans = blockSpans
    }

    private func ensureLocalSpans() -> ([WordMarkerSpan], AXTextMarkerRange?) {
        if let cached = resolvedLocalSpans {
            return (cached, resolvedSentenceRange)
        }
        let allSpans = blockSpans.resolvedSpans()
        let sLoc = sliceUTF16Range.location
        let sEnd = sLoc + sliceUTF16Range.length

        var localSpans: [WordMarkerSpan] = []
        for span in allSpans {
            let inter = NSIntersectionRange(span.utf16Range, sliceUTF16Range)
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

        resolvedLocalSpans = localSpans
        resolvedSentenceRange = sentenceMarkerRange
        return (localSpans, sentenceMarkerRange)
    }

    func liveWindowFrame() -> CGRect? {
        AXHelpers.focusedWindowFrame(for: appPID)
    }

    func sentenceLineRects() -> [CGRect] {
        let (wordSpans, sentenceRange) = ensureLocalSpans()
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
        let (wordSpans, _) = ensureLocalSpans()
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
    let selectionFingerprint: SelectionFingerprint?

    private var targetElement: AXUIElement
    private let segmenter: SentenceSegmenter
    private let contentFilter: ContentFilter
    private let originAncestors: [AXNodeDescriptor]

    private var cursorMarker: AXTextMarker
    private var lastCommittedText: String
    private var previousCommittedText: String?
    private var fetchedParagraphCount = 0
    private let maxAutoContinueParagraphs = 150
    private let maxConsecutiveSkips = 30
    private var isStopped = false

    init(
        appInfo: CapturedAppInfo,
        targetElement: AXUIElement,
        initialSentences: [SentenceUnit],
        selectionFingerprint: SelectionFingerprint?,
        endMarker: AXTextMarker,
        originAncestors: [AXNodeDescriptor],
        segmenter: SentenceSegmenter,
        contentFilter: ContentFilter
    ) {
        self.appInfo = appInfo
        self.targetElement = targetElement
        self.initialSentences = initialSentences
        self.selectionFingerprint = selectionFingerprint
        self.cursorMarker = endMarker
        self.lastCommittedText = Self.normalizeForMatch(initialSentences.last?.displayText ?? "")
        self.previousCommittedText = initialSentences.count >= 2
            ? Self.normalizeForMatch(initialSentences[initialSentences.count - 2].displayText)
            : nil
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
        var didRecoverThisStep = false

        while fetchedParagraphCount < maxAutoContinueParagraphs {
            // Advance to next paragraph end. If `cursorMarker` sits right on a paragraph boundary
            // (e.g. end of `AXParagraphTextMarkerRangeForTextMarker` in Safari WebKit), nudge forward
            // across the newline/block boundary first so we reliably enter the next paragraph.
            let step = tryStepNextParagraph(from: cursorMarker)

            guard let resolvedNext = step.nextMarker, !CFEqual(resolvedNext, cursorMarker) else {
                let atDocEnd = isAtDocumentEnd(cursorMarker)
                if !atDocEnd && !didRecoverThisStep && recoverTargetAndCursor() {
                    didRecoverThisStep = true
                    continue
                }
                AXHelpers.diagLog("[TextMarkerSession] EOF: nextParagraph did not advance after \(step.nudges) nudges (fetched=\(fetchedParagraphCount), atDocEnd=\(atDocEnd), nextParaErr=\(step.nextParaErr.rawValue), nextCharErr=\(step.nextCharErr.rawValue))")
                isStopped = true
                return .stopped(.endOfDocument)
            }

            didRecoverThisStep = false
            let stepBase = step.stepBase
            let nudges = step.nudges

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
                recordCommittedParagraph(rawText)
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
                recordCommittedParagraph(rawText)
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

    // MARK: - Stepping & Stale-Marker Self-Healing (Chromium/Electron React re-renders)

    private func tryStepNextParagraph(
        from startMarker: AXTextMarker,
        on element: AXUIElement? = nil
    ) -> (stepBase: AXTextMarker, nextMarker: AXTextMarker?, nudges: Int, nextParaErr: AXError, nextCharErr: AXError) {
        let target = element ?? targetElement
        var stepBase = startMarker
        var (nextParaErr, rawNext) = AXHelpers.copyParamAttrWithError(
            target,
            "AXNextParagraphEndTextMarkerForTextMarker",
            param: stepBase
        )
        var nextMarker = AXHelpers.asTextMarker(rawNext)
        var nextCharErr: AXError = .success
        var nudges = 0

        while (nextMarker == nil || CFEqual(nextMarker!, startMarker)) && nudges < 8 {
            let (ce, rawNudged) = AXHelpers.copyParamAttrWithError(
                target,
                "AXNextTextMarkerForTextMarker",
                param: stepBase
            )
            nextCharErr = ce
            guard let nudged = AXHelpers.asTextMarker(rawNudged), !CFEqual(nudged, stepBase) else {
                break
            }
            stepBase = nudged
            nudges += 1
            let (pe, rawP) = AXHelpers.copyParamAttrWithError(
                target,
                "AXNextParagraphEndTextMarkerForTextMarker",
                param: stepBase
            )
            nextParaErr = pe
            nextMarker = AXHelpers.asTextMarker(rawP)
        }
        return (stepBase, nextMarker, nudges, nextParaErr, nextCharErr)
    }

    private func isAtDocumentEnd(_ marker: AXTextMarker) -> Bool {
        guard let endM = AXHelpers.asTextMarker(AXHelpers.copyAttr(targetElement, "AXEndTextMarker")) else {
            return false
        }
        return CFEqual(marker, endM)
    }

    private func recordCommittedParagraph(_ rawText: String) {
        let norm = Self.normalizeForMatch(rawText)
        guard !norm.isEmpty else { return }
        if !lastCommittedText.isEmpty {
            previousCommittedText = lastCommittedText
        }
        lastCommittedText = norm
    }

    /// Recovers from stale Electron/Chromium `targetElement` handles or `AXTextMarker`s invalidated
    /// by React re-renders (e.g. Claude Desktop floating Reply popup / hover state updates).
    private func recoverTargetAndCursor() -> Bool {
        let appEl = AXUIElementCreateApplication(appInfo.pid)
        AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: appInfo)

        // 1. Refresh targetElement if it stopped responding (e.g. invalid UI element)
        let targetAlive = AXHelpers.stringAttr(targetElement, kAXRoleAttribute) != nil
            && AXHelpers.copyAttr(targetElement, "AXStartTextMarker") != nil
        if !targetAlive,
           let win = AXHelpers.elementAttr(appEl, kAXFocusedWindowAttribute)
            ?? AXHelpers.elementAttr(appEl, kAXMainWindowAttribute) {
            if let freshWebArea = AXHelpers.findWebAreas(in: win).first(where: {
                AXHelpers.copyAttr($0, "AXStartTextMarker") != nil
            }) {
                targetElement = freshWebArea
                // Test if existing cursorMarker works immediately on the refreshed AXWebArea
                let retry = tryStepNextParagraph(from: cursorMarker)
                if let nm = retry.nextMarker, !CFEqual(nm, cursorMarker) {
                    AXHelpers.diagLog("[TextMarkerSession] Recovered via refreshed AXWebArea")
                    return true
                }
            }
        }

        // 2. Re-anchor cursorMarker by matching the last committed paragraph text
        guard !lastCommittedText.isEmpty else { return false }

        var startCandidates: [(String, AXTextMarker, Int)] = []
        if let selRange = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(targetElement, "AXSelectedTextMarkerRange")) {
            startCandidates.append(("selection", AXTextMarkerRangeCopyStartMarker(selRange), 100))
        }
        if let docStart = AXHelpers.asTextMarker(AXHelpers.copyAttr(targetElement, "AXStartTextMarker")) {
            startCandidates.append(("docStart", docStart, 300))
        }

        for (label, startM, maxSteps) in startCandidates {
            if let anchoredEnd = findParagraphEndMatching(
                targetText: lastCommittedText,
                previousText: previousCommittedText,
                startingFrom: startM,
                maxSteps: maxSteps
            ) {
                cursorMarker = anchoredEnd
                AXHelpers.diagLog("[TextMarkerSession] Recovered stale cursor via text re-anchor (origin=\(label), anchor=\"\(lastCommittedText.prefix(45))\")")
                return true
            }
        }

        return false
    }

    private func findParagraphEndMatching(
        targetText: String,
        previousText: String?,
        startingFrom startMarker: AXTextMarker,
        maxSteps: Int
    ) -> AXTextMarker? {
        var cur = startMarker
        var prevNorm = ""
        var firstFallbackMatch: AXTextMarker?

        for _ in 0..<maxSteps {
            let step = tryStepNextParagraph(from: cur)
            guard let nextM = step.nextMarker, !CFEqual(nextM, cur) else { break }

            let paraRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, step.stepBase, nextM)
            let raw = (AXHelpers.copyParamAttr(
                targetElement,
                "AXStringForTextMarkerRange",
                param: paraRange
            ) as? String) ?? ""
            let norm = Self.normalizeForMatch(raw)

            if !norm.isEmpty {
                let isMatch = (norm == targetText)
                    || (targetText.count >= 16 && (norm.hasSuffix(targetText) || targetText.hasSuffix(norm)))
                if isMatch {
                    if let prevExpected = previousText, !prevExpected.isEmpty {
                        if prevNorm == prevExpected
                            || (prevExpected.count >= 16 && (prevNorm.hasSuffix(prevExpected) || prevExpected.hasSuffix(prevNorm))) {
                            return nextM
                        }
                        if firstFallbackMatch == nil {
                            firstFallbackMatch = nextM
                        }
                    } else {
                        return nextM
                    }
                }
                prevNorm = norm
            }
            cur = nextM
        }

        return firstFallbackMatch
    }

    private static func normalizeForMatch(_ text: String) -> String {
        let stripped = text.replacingOccurrences(of: "\u{FFFC}", with: "")
        let parts = stripped.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        return parts.joined(separator: " ")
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

        // Enable Chromium/Electron accessibility tree on demand
        let isWebEngine = AXHelpers.isWebEngineApp(app)
        AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: app)

        var resolution = resolveActiveSelection(appEl: appEl, isWebEngine: isWebEngine)

        // If a Chromium/Electron app just activated its AX tree for the first time,
        // wait briefly (up to 3 × 120ms) for the renderer AXWebArea to populate.
        if resolution.match == nil && !resolution.sawMarkerSupport && isWebEngine {
            for _ in 0..<3 {
                Thread.sleep(forTimeInterval: 0.12)
                resolution = resolveActiveSelection(appEl: appEl, isWebEngine: isWebEngine)
                if resolution.match != nil || resolution.sawMarkerSupport {
                    break
                }
            }
        }

        guard let (target, markerRange, rawSelection, targetSource) = resolution.match else {
            return resolution.sawMarkerSupport ? .confirmedEmpty : .unsupported
        }

        let fingerprint = SelectionFingerprint(
            appPID: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            rawText: rawSelection,
            markerRange: markerRange
        )
        if let existing = existingFingerprint, existing == fingerprint {
            return .unchanged
        }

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
        guard !sentences.isEmpty else { return .confirmedEmpty }

        let targetRole = AXHelpers.stringAttr(target, kAXRoleAttribute) ?? "?"
        AXHelpers.diagLog("[TextMarkerAdapter] captured via \(targetSource) role=\(targetRole) selLen=\(rawSelection.count) initialSentences=\(sentences.count)")

        let originAncestors: [AXNodeDescriptor]
        if let endNode = AXHelpers.asElement(
            AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: orderedStart)
        ) {
            originAncestors = AXHelpers.ancestorDescriptors(for: endNode, maxDepth: 12)
        } else {
            originAncestors = []
        }

        let session = TextMarkerSession(
            appInfo: app,
            targetElement: target,
            initialSentences: sentences,
            selectionFingerprint: fingerprint,
            endMarker: sessionEndMarker,
            originAncestors: originAncestors,
            segmenter: segmenter,
            contentFilter: contentFilter
        )
        return .captured(session)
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

                    // Keep only the needed sentences, and soft-split a long opening sentence at a natural
                    // clause boundary so time-to-first-audio stays sub-second.
                    var selectedEntries: [(SentenceSlice, Bool)] = []
                    selectedEntries.reserveCapacity(finalEndIdx - firstIdx + 2)
                    for idx in firstIdx...finalEndIdx {
                        let baseSlice = slices[idx]
                        let continued = idx > lastTouchedIdx
                        if idx == firstIdx {
                            for part in segmenter.refineSliceForFastStart(baseSlice, in: expandedText) {
                                selectedEntries.append((part, continued))
                            }
                        } else {
                            selectedEntries.append((baseSlice, continued))
                        }
                    }

                    let selectedUnits = Self.buildSentences(
                        target: target,
                        appPID: appPID,
                        blockStart: pStart,
                        blockEnd: pEnd,
                        blockText: expandedText,
                        entries: selectedEntries,
                        asyncWordSpans: true
                    )
                    if !selectedUnits.isEmpty {
                        return (selectedUnits, pEnd)
                    }
                }
            }
        }

        // Fallback: use exact user selection bounds without expansion
        var fallbackSlices = segmenter.segment(rawSelection)
        if let first = fallbackSlices.first {
            let fastFirst = segmenter.refineSliceForFastStart(first, in: rawSelection)
            if fastFirst.count > 1 {
                fallbackSlices.replaceSubrange(0...0, with: fastFirst)
            }
        }
        let fallback = Self.buildSentences(
            target: target,
            appPID: appPID,
            blockStart: orderedStart,
            blockEnd: orderedEnd,
            blockText: rawSelection,
            entries: fallbackSlices.map { ($0, false) },
            asyncWordSpans: true
        )
        return (fallback, orderedEnd)
    }

    // MARK: - Marker Target & Order Normalization

    private func resolveActiveSelection(
        appEl: AXUIElement,
        isWebEngine: Bool
    ) -> (match: (AXUIElement, AXTextMarkerRange, String, String)?, sawMarkerSupport: Bool) {
        var sawMarkerSupport = false

        // 1. Fast path: focused element or its ancestor AXWebArea
        let focused = AXHelpers.elementAttr(appEl, kAXFocusedUIElementAttribute)
        if let focused = focused {
            if let (target, range, source) = findMarkerTarget(from: focused) {
                sawMarkerSupport = true
                if let text = extractSpeakableSelection(target: target, markerRange: range) {
                    return ((target, range, text, source), true)
                }
            } else if let webArea = AXHelpers.findAncestor(focused, matchingRole: "AXWebArea"),
                      AXHelpers.copyAttr(webArea, "AXStartTextMarker") != nil {
                sawMarkerSupport = true
            }
        }

        // 2. Fallback: scan focused/main window for AXWebArea containers.
        // Handles Electron apps (e.g. Claude Desktop) where kAXFocusedUIElementAttribute returns
        // kAXErrorNoValue during prose selection while a depth-9 AXWebArea holds the live marker range.
        if focused == nil || isWebEngine {
            if let win = AXHelpers.elementAttr(appEl, kAXFocusedWindowAttribute)
                ?? AXHelpers.elementAttr(appEl, kAXMainWindowAttribute) {
                for webArea in AXHelpers.findWebAreas(in: win) {
                    if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(webArea, "AXSelectedTextMarkerRange")) {
                        sawMarkerSupport = true
                        if let text = extractSpeakableSelection(target: webArea, markerRange: range) {
                            return ((webArea, range, text, "window-AXWebArea"), true)
                        }
                    } else if AXHelpers.copyAttr(webArea, "AXStartTextMarker") != nil {
                        sawMarkerSupport = true
                    }
                }
            }
        }

        return (nil, sawMarkerSupport)
    }

    private func extractSpeakableSelection(target: AXUIElement, markerRange: AXTextMarkerRange) -> String? {
        guard let rawSelection = AXHelpers.copyParamAttr(
            target,
            "AXStringForTextMarkerRange",
            param: markerRange
        ) as? String else { return nil }

        let cleanedCheck = SentenceSegmenter.sanitizeForSpeech(rawSelection)
        return cleanedCheck.isEmpty ? nil : rawSelection
    }

    private func findMarkerTarget(from focused: AXUIElement) -> (AXUIElement, AXTextMarkerRange, String)? {
        // Always prefer the root AXWebArea over an ephemeral inner DOM node (e.g., React AXGroup),
        // which can be detached/invalidated mid-session by hover/popover/streaming re-renders.
        if let webArea = AXHelpers.findAncestor(focused, matchingRole: "AXWebArea"),
           let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(webArea, "AXSelectedTextMarkerRange")) {
            return (webArea, range, "ancestor-AXWebArea")
        }
        if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(focused, "AXSelectedTextMarkerRange")) {
            return (focused, range, "focused")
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
        isContinued: Bool,
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        let slices = segmenter.segment(blockText)
        guard !slices.isEmpty else { return [] }
        return buildSentences(
            target: target,
            appPID: appPID,
            blockStart: blockStart,
            blockEnd: blockEnd,
            blockText: blockText,
            entries: slices.map { ($0, isContinued) },
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        target: AXUIElement,
        appPID: pid_t,
        blockStart: AXTextMarker,
        blockEnd: AXTextMarker,
        blockText: String,
        entries: [(SentenceSlice, Bool)],
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        guard !entries.isEmpty else { return [] }

        let maxNeededUTF16 = entries
            .map { $0.0.utf16Range.location + $0.0.utf16Range.length }
            .max() ?? (blockText as NSString).length

        // For initial capture, build word-marker spans asynchronously on a background queue so
        // capture returns in <5ms and TTS HTTP #0 fires immediately in parallel.
        // For background-fetched continuation chunks, build immediately on that background thread.
        let blockSpans: BlockWordSpans
        if asyncWordSpans {
            nonisolated(unsafe) let targetRef = target
            nonisolated(unsafe) let startRef = blockStart
            nonisolated(unsafe) let endRef = blockEnd
            blockSpans = BlockWordSpans {
                buildWordMarkerSpans(
                    target: targetRef,
                    blockStart: startRef,
                    blockEnd: endRef,
                    blockText: blockText,
                    stopAtUTF16: maxNeededUTF16
                )
            }
        } else {
            let built = buildWordMarkerSpans(
                target: target,
                blockStart: blockStart,
                blockEnd: blockEnd,
                blockText: blockText,
                stopAtUTF16: maxNeededUTF16
            )
            blockSpans = BlockWordSpans(immediate: built)
        }

        var units: [SentenceUnit] = []
        units.reserveCapacity(entries.count)

        for (slice, isContinued) in entries {
            let anchor = TextMarkerAnchor(
                targetElement: target,
                appPID: appPID,
                sliceUTF16Range: slice.utf16Range,
                blockSpans: blockSpans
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
        blockText: String,
        stopAtUTF16: Int? = nil
    ) -> [WordMarkerSpan] {
        let ns = blockText as NSString
        let totalLen = ns.length
        guard totalLen > 0 else { return [] }
        let limitUTF16 = min(totalLen, stopAtUTF16 ?? totalLen)

        // Cap word-marker stepping on giant selections (e.g., 2000+ words) so capture stays instant (<150ms)
        let maxWordSteps = min(900, max(120, totalLen))
        let skipChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))
        var spans: [WordMarkerSpan] = []

        // In Chromium/Electron (Antigravity, Claude, Chrome), `AXNextParagraphEndTextMarkerForTextMarker`
        // lands on a tree-level block boundary where `AXBoundsForTextMarkerRange` returns the full window rect.
        // Nudging across zero-width / whitespace / \u{FFFC} boundary markers snaps `cur` into the leaf
        // `AXStaticText` node so every word in continued paragraphs gets pixel-accurate highlight bounds.
        var cur = blockStart
        for _ in 0..<4 {
            if CFEqual(cur, blockEnd) { break }
            guard let nudged = AXHelpers.asTextMarker(
                AXHelpers.copyParamAttr(target, "AXNextTextMarkerForTextMarker", param: cur)
            ), !CFEqual(nudged, cur) else { break }
            let gapRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, cur, nudged)
            let gapStr = (AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: gapRange) as? String) ?? ""
            if gapStr.trimmingCharacters(in: skipChars).isEmpty {
                cur = nudged
            } else {
                break
            }
        }
        var offset = 0

        for _ in 0..<maxWordSteps {
            if offset >= limitUTF16 || CFEqual(cur, blockEnd) { break }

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
                let trimmed = piece.trimmingCharacters(in: skipChars)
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
                .trimmingCharacters(in: skipChars)
            if !trimmedText.isEmpty {
                // Tighten matchedRange to skip leading whitespace so word alignment is exact
                let tightRange = ns.range(of: trimmedText, options: [], range: matchedRange)
                let finalRange = tightRange.location != NSNotFound ? tightRange : matchedRange

                // Also tighten the AXTextMarkerRange start past leading space/\u{FFFC} so words crossing
                // into/out of inline <code>/<strong>/<a> spans stay inside one leaf AXStaticText node.
                var tightMarkerRange = wordRange
                if let firstScalar = piece.unicodeScalars.first, skipChars.contains(firstScalar) {
                    var tightStart = cur
                    for _ in 0..<4 {
                        guard let nudged = AXHelpers.asTextMarker(
                            AXHelpers.copyParamAttr(target, "AXNextTextMarkerForTextMarker", param: tightStart)
                        ), !CFEqual(nudged, tightStart), !CFEqual(nudged, nextM) else { break }
                        let gapRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, tightStart, nudged)
                        let gapStr = (AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: gapRange) as? String) ?? ""
                        if gapStr.trimmingCharacters(in: skipChars).isEmpty {
                            tightStart = nudged
                        } else {
                            break
                        }
                    }
                    if !CFEqual(tightStart, cur) {
                        tightMarkerRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, tightStart, nextM)
                    }
                }

                spans.append(WordMarkerSpan(utf16Range: finalRange, markerRange: tightMarkerRange))
            }

            cur = nextM
        }

        return spans
    }
}
