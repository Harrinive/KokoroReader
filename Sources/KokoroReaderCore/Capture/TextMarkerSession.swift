import Foundation
import ApplicationServices

/// Live `DocumentSession` for WebKit (Safari, OpenResearch), Chromium/Electron (Chrome, Arc,
/// VS Code, Slack, Claude), Gecko (Zotero / `llm-for-zotero`, Firefox), and simulated test backends.
final class TextMarkerSession<B: TextMarkerBackend>: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName = "TextMarkerAdapter"
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?

    private var backend: B
    private let segmenter: SentenceSegmenter
    private let contentFilter: ContentFilter
    private let originAncestors: [AXNodeDescriptor]

    private var cursorMarker: B.Marker
    private var lastCommittedText: String
    private var previousCommittedText: String?
    private var fetchedParagraphCount = 0
    private let maxAutoContinueParagraphs = 150
    private let maxConsecutiveSkips = 30
    private var isStopped = false

    init(
        appInfo: CapturedAppInfo,
        backend: B,
        initialSentences: [SentenceUnit],
        selectionFingerprint: SelectionFingerprint?,
        endMarker: B.Marker,
        originAncestors: [AXNodeDescriptor],
        segmenter: SentenceSegmenter,
        contentFilter: ContentFilter,
        lastRawFragmentText: String? = nil
    ) {
        self.appInfo = appInfo
        self.backend = backend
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
        var checkedNonDuplicateMathEl: B.Element? = nil

        while fetchedParagraphCount < maxAutoContinueParagraphs {
            let step = TextMarkerOps.tryStepNextParagraph(from: cursorMarker, on: backend)

            guard let resolvedNext = step.nextMarker, resolvedNext != cursorMarker else {
                let atDocEnd = isAtDocumentEnd(cursorMarker)
                if !atDocEnd && !didRecoverThisStep && recoverTargetAndCursor() {
                    didRecoverThisStep = true
                    continue
                }
                AXHelpers.diagLog("[TextMarkerSession] EOF: nextParagraph did not advance after \(step.nudges) nudges (fetched=\(fetchedParagraphCount), atDocEnd=\(atDocEnd), gecko=\(backend.capabilities.isGeckoStyle), nextParaErr=\(step.nextParaErr.rawValue), nextCharErr=\(step.nextCharErr.rawValue))")
                isStopped = true
                return .stopped(.endOfDocument)
            }

            didRecoverThisStep = false
            let stepBase = step.stepBase
            let nudges = step.nudges

            let rawText = backend.string(from: stepBase, to: resolvedNext) ?? ""

            let probeMarker = TextMarkerOps.probeMarker(in: backend, stepBase: stepBase, stepEnd: resolvedNext)
            let chain: [(element: B.Element, descriptor: AXNodeDescriptor)]
            if let node = backend.element(for: probeMarker) {
                chain = backend.ancestorChain(for: node, maxDepth: 32)
            } else {
                chain = []
            }
            let ancestors = chain.map(\.descriptor)

            // In WebKit (OpenResearch, Safari, WKWebView), KaTeX exposes both `.katex-mathml`
            // (`AXDocumentMath`, one `\n`-prefixed token per step) and `.katex-html` right after it.
            // Jump past the duplicate `AXDocumentMath` block in one step so the visual copy reads
            // smoothly once without tripping `maxConsecutiveSkips` or stuttering per symbol.
            if !backend.capabilities.isGeckoStyle {
                let (mathSkip, updatedChecked) = TextMarkerOps.skipDuplicateWebKitMathMLIfPresent(
                    in: chain,
                    backend: backend,
                    currentStepEnd: resolvedNext,
                    skipIfElementEquals: checkedNonDuplicateMathEl
                )
                checkedNonDuplicateMathEl = updatedChecked
                if let skip = mathSkip {
                    AXHelpers.diagLog("[TextMarkerSession] skipped duplicate WebKit AXDocumentMath before visual math \"\(skip.nextStepText.replacingOccurrences(of: "\n", with: "\\n").prefix(48))\"")
                    cursorMarker = skip.mathEndMarker
                    continue
                }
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
                    backend: backend,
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
                    backend: backend,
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

    private func isAtDocumentEnd(_ marker: B.Marker) -> Bool {
        guard let endM = backend.endMarker() else {
            return false
        }
        if marker == endM {
            return true
        }
        if backend.capabilities.supportsIndexForMarker,
           let mIdx = TextMarkerOps.markerIndex(marker, on: backend),
           let eIdx = TextMarkerOps.markerIndex(endM, on: backend) {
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
        // 1. Refresh backend if the target element stopped responding (e.g. invalid UI element)
        if let fresh = backend.refreshTargetIfNeeded(appInfo: appInfo) {
            backend = fresh
            let retry = TextMarkerOps.tryStepNextParagraph(from: cursorMarker, on: backend)
            if let nm = retry.nextMarker, nm != cursorMarker {
                AXHelpers.diagLog("[TextMarkerSession] Recovered via refreshed marker container")
                return true
            }
        }

        // 2. Re-anchor cursorMarker by matching the last committed paragraph text
        guard !lastCommittedText.isEmpty else { return false }

        var startCandidates: [(String, B.Marker, Int)] = []
        if let selRange = backend.selectedRange() {
            startCandidates.append(("selection", selRange.start, 100))
        }
        if let docStart = backend.startMarker() {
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
        startingFrom startMarker: B.Marker,
        maxSteps: Int
    ) -> B.Marker? {
        var cur = startMarker
        var prevNorm = ""
        var firstFallbackMatch: B.Marker?

        for _ in 0..<maxSteps {
            let step = TextMarkerOps.tryStepNextParagraph(from: cur, on: backend)
            guard let nextM = step.nextMarker, nextM != cur else { break }

            let raw = backend.string(from: step.stepBase, to: nextM) ?? ""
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
