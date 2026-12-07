import Foundation
import ApplicationServices

/// Live `DocumentSession` for WebKit (Safari), Chromium/Electron (Chrome, Arc, VS Code, Slack, Claude),
/// and Gecko (Zotero / `llm-for-zotero`, Firefox).
final class TextMarkerSession: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName = "TextMarkerAdapter"
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?

    private var targetElement: AXUIElement
    private var capabilities: TextMarkerCapabilities
    private let viewportElement: AXUIElement?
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
        capabilities: TextMarkerCapabilities = .standard,
        viewportElement: AXUIElement? = nil,
        initialSentences: [SentenceUnit],
        selectionFingerprint: SelectionFingerprint?,
        endMarker: AXTextMarker,
        originAncestors: [AXNodeDescriptor],
        segmenter: SentenceSegmenter,
        contentFilter: ContentFilter,
        lastRawFragmentText: String? = nil
    ) {
        self.appInfo = appInfo
        self.targetElement = targetElement
        self.capabilities = capabilities
        self.viewportElement = viewportElement
        self.initialSentences = initialSentences
        self.selectionFingerprint = selectionFingerprint
        self.cursorMarker = endMarker
        self.lastCommittedText = Self.normalizeForMatch(lastRawFragmentText ?? initialSentences.last?.displayText ?? "")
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
            let step = TextMarkerOps.tryStepNextParagraph(
                from: cursorMarker,
                on: targetElement,
                capabilities: capabilities
            )

            guard let resolvedNext = step.nextMarker, !CFEqual(resolvedNext, cursorMarker) else {
                let atDocEnd = isAtDocumentEnd(cursorMarker)
                if !atDocEnd && !didRecoverThisStep && recoverTargetAndCursor() {
                    didRecoverThisStep = true
                    continue
                }
                AXHelpers.diagLog("[TextMarkerSession] EOF: nextParagraph did not advance after \(step.nudges) nudges (fetched=\(fetchedParagraphCount), atDocEnd=\(atDocEnd), gecko=\(capabilities.isGeckoStyle), nextParaErr=\(step.nextParaErr.rawValue), nextCharErr=\(step.nextCharErr.rawValue))")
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

            let probeMarker = TextMarkerOps.probeMarker(
                in: targetElement,
                stepBase: stepBase,
                stepEnd: resolvedNext,
                capabilities: capabilities
            )
            let chain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
            if let node = AXHelpers.asElement(
                AXHelpers.copyParamAttr(targetElement, "AXUIElementForTextMarker", param: probeMarker)
            ) {
                chain = AXHelpers.ancestorChain(for: node, maxDepth: 32)
            } else {
                chain = []
            }
            let ancestors = chain.map(\.descriptor)

            let decision = contentFilter.evaluate(
                text: rawText,
                ancestors: ancestors,
                originAncestors: originAncestors,
                appInfo: appInfo,
                settings: settings
            )

            let shortPreview = rawText.replacingOccurrences(of: "\n", with: "\\n").prefix(60)
            let ancSummary = ancestors.prefix(4).map { "\($0.role)\($0.subrole.isEmpty ? "" : "(\($0.subrole))")\($0.domClasses.isEmpty ? "" : "." + $0.domClasses.prefix(2).joined(separator: "."))" }.joined(separator: " -> ")

            switch decision {
            case .stop(let reason):
                AXHelpers.diagLog("[TextMarkerSession] step(nudges=\(nudges)) decision=\(decision) text=\"\(shortPreview)\" anc=[\(ancSummary)]")
                isStopped = true
                return .stopped(reason)

            case .skip:
                AXHelpers.diagLog("[TextMarkerSession] step(nudges=\(nudges)) decision=\(decision) text=\"\(shortPreview)\" anc=[\(ancSummary)]")
                cursorMarker = resolvedNext
                // Do NOT overwrite lastCommittedText with skipped UI chrome (e.g. repeated "Copy" buttons),
                // or stale-cursor recovery could re-anchor to the first button at the top of the document.
                consecutiveSkips += 1
                if consecutiveSkips >= maxConsecutiveSkips {
                    AXHelpers.diagLog("[TextMarkerSession] Stopped: maxConsecutiveSkips (\(maxConsecutiveSkips)) reached")
                    isStopped = true
                    return .stopped(.containerBoundaryReached)
                }
                continue

            case .read:
                recordCommittedParagraph(rawText)
                let firstIsMath = InlineBlockCoalescer.isMathFragment(text: rawText, ancestors: ancestors)
                let blockEl = InlineBlockCoalescer.enclosingBlockIndex(in: ancestors).map { chain[$0].element }

                let coalesced = InlineBlockCoalescer.coalesceFollowingInlineFragments(
                    target: targetElement,
                    capabilities: capabilities,
                    initialStart: stepBase,
                    initialEnd: resolvedNext,
                    initialText: rawText,
                    initialIsMath: firstIsMath,
                    originBlock: blockEl,
                    originAncestors: originAncestors,
                    appInfo: appInfo,
                    settings: settings,
                    contentFilter: contentFilter,
                    maxFragments: 48,
                    mathGraceFragments: 16,
                    maxUTF16: 1200,
                    softFastStartUTF16: nil,
                    onConsumeRaw: { [weak self] consumed in
                        self?.recordCommittedParagraph(consumed)
                    }
                )

                cursorMarker = coalesced.endMarker
                fetchedParagraphCount += 1

                if coalesced.fragments.count > 1 {
                    let mergedPreview = coalesced.combinedText.replacingOccurrences(of: "\n", with: "\\n").prefix(80)
                    AXHelpers.diagLog("[TextMarkerSession] step(nudges=\(nudges), merged=\(coalesced.fragments.count)) decision=read text=\"\(mergedPreview)\" anc=[\(ancSummary)]")
                } else {
                    AXHelpers.diagLog("[TextMarkerSession] step(nudges=\(nudges)) decision=read text=\"\(shortPreview)\" anc=[\(ancSummary)]")
                }

                let sentences = TextMarkerAnchor.buildSentences(
                    target: targetElement,
                    capabilities: capabilities,
                    viewportElement: viewportElement,
                    appPID: appInfo.pid,
                    fragments: coalesced.fragments,
                    blockText: coalesced.combinedText,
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

    // MARK: - Stale-Marker Self-Healing (Chromium/Electron React re-renders)

    private func isAtDocumentEnd(_ marker: AXTextMarker) -> Bool {
        guard let endM = AXHelpers.asTextMarker(AXHelpers.copyAttr(targetElement, "AXEndTextMarker")) else {
            return false
        }
        if CFEqual(marker, endM) {
            return true
        }
        if capabilities.supportsIndexForMarker,
           let mIdx = TextMarkerOps.markerIndex(marker, on: targetElement, capabilities: capabilities),
           let eIdx = TextMarkerOps.markerIndex(endM, on: targetElement, capabilities: capabilities) {
            return mIdx >= eIdx
        }
        return false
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
        let appEl = AXHelpers.applicationElement(for: appInfo.pid)
        AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: appInfo, force: true)

        // 1. Refresh targetElement if it stopped responding (e.g. invalid UI element)
        let targetAlive = AXHelpers.stringAttr(targetElement, kAXRoleAttribute) != nil
            && AXHelpers.copyAttr(targetElement, "AXStartTextMarker") != nil
        if !targetAlive,
           let win = AXHelpers.elementAttr(appEl, kAXFocusedWindowAttribute)
            ?? AXHelpers.elementAttr(appEl, kAXMainWindowAttribute) {
            let webAreas = AXHelpers.findWebAreas(in: win)
            let freshTarget = webAreas.first(where: { AXHelpers.copyAttr($0, "AXStartTextMarker") != nil })
                ?? AXHelpers.findMarkerContainers(in: win).first(where: { AXHelpers.copyAttr($0, "AXStartTextMarker") != nil })
            if let freshTarget = freshTarget {
                AXHelpers.applyDefaultTimeout(freshTarget)
                targetElement = freshTarget
                capabilities = TextMarkerCapabilities.detect(for: freshTarget)
                let retry = TextMarkerOps.tryStepNextParagraph(from: cursorMarker, on: targetElement, capabilities: capabilities)
                if let nm = retry.nextMarker, !CFEqual(nm, cursorMarker) {
                    AXHelpers.diagLog("[TextMarkerSession] Recovered via refreshed marker container")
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
            let step = TextMarkerOps.tryStepNextParagraph(from: cur, on: targetElement, capabilities: capabilities)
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
