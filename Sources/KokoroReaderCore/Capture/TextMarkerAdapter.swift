import Foundation
import ApplicationServices

/// Primary adapter for Safari, Chrome, Arc, Edge, Slack, VS Code (Antigravity / Claude Code webviews),
/// OpenResearch, Zotero / Firefox, and any macOS app exposing `AXSelectedTextMarkerRange`.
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
        let appEl = AXHelpers.applicationElement(for: app.pid)

        // Enable Chromium/Electron accessibility tree on demand (cached per PID once confirmed active)
        let needsManualAX = AXHelpers.needsManualWebAXActivation(app)
        var didActivateWebAX = AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: app)

        var resolution = resolveActiveSelection(appEl: appEl)

        // If a Chromium/Electron app just activated its AX tree for the first time (e.g. cold Slack),
        // or its AX tree reset, poll briefly in 50ms steps (up to 750ms) so the renderer AXWebArea
        // populates instead of falling back to ClipboardAdapter.
        if resolution.match == nil && !resolution.sawMarkerSupport && needsManualAX {
            if !didActivateWebAX {
                AXHelpers.clearWebAccessibilityConfirmed(for: app.pid)
                didActivateWebAX = AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: app, force: true)
            }
            for _ in 0..<15 {
                Thread.sleep(forTimeInterval: 0.05)
                resolution = resolveActiveSelection(appEl: appEl)
                if resolution.match != nil || resolution.sawMarkerSupport {
                    break
                }
            }
        }

        if needsManualAX && (resolution.match != nil || resolution.sawMarkerSupport) {
            AXHelpers.markWebAccessibilityConfirmed(for: app.pid)
        }

        guard let (target, markerRange, rawSelection, targetSource) = resolution.match else {
            return resolution.sawMarkerSupport ? .confirmedEmpty : .unsupported
        }

        AXHelpers.applyDefaultTimeout(target)

        let fingerprint = SelectionFingerprint(
            appPID: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            rawText: rawSelection,
            markerRange: markerRange
        )
        if let existing = existingFingerprint, existing == fingerprint {
            return .unchanged
        }

        let capabilities = TextMarkerCapabilities.detect(for: target)
        let rawStart = AXTextMarkerBox(AXTextMarkerRangeCopyStartMarker(markerRange))
        let rawEnd = AXTextMarkerBox(AXTextMarkerRangeCopyEndMarker(markerRange))

        let preliminaryBackend = LiveAXTextMarkerBackend(
            targetElement: target,
            appPID: app.pid,
            viewportElement: nil,
            capabilities: capabilities
        )
        let (orderedStart, orderedEnd) = normalizeMarkerOrder(
            backend: preliminaryBackend,
            rawStart: rawStart,
            rawEnd: rawEnd,
            selectionText: rawSelection
        )
        let originProbe = TextMarkerOps.probeMarker(
            in: preliminaryBackend,
            stepBase: orderedStart,
            stepEnd: orderedEnd
        )
        let originChain: [(element: AXElementBox, descriptor: AXNodeDescriptor)]
        if let startNode = preliminaryBackend.element(for: originProbe) {
            originChain = preliminaryBackend.ancestorChain(for: startNode, maxDepth: 32)
        } else {
            originChain = []
        }
        let viewportElement = originChain.first {
            $0.descriptor.domIdentifier.lowercased() == "llm-chat-box"
        }?.element.raw

        let backend = LiveAXTextMarkerBackend(
            targetElement: target,
            appPID: app.pid,
            viewportElement: viewportElement,
            capabilities: capabilities
        )

        let targetRole = AXHelpers.stringAttr(target, kAXRoleAttribute) ?? "?"
        return buildSessionFromSelection(
            backend: backend,
            app: app,
            orderedStart: orderedStart,
            orderedEnd: orderedEnd,
            rawSelection: rawSelection,
            originChain: originChain,
            fingerprint: fingerprint,
            settings: settings,
            targetSource: targetSource,
            targetRole: targetRole
        )
    }

    /// Capture a `DocumentSession` directly from any `TextMarkerBackend` (used by cross-platform
    /// unit tests to replay recorded WebKit, Chromium, and Gecko AX marker streams end-to-end).
    public func probeSession<B: TextMarkerBackend>(
        backend: B,
        app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint? = nil
    ) -> SelectionProbeResult {
        guard let sel = backend.selectedRange() else {
            return backend.startMarker() != nil ? .confirmedEmpty : .unsupported
        }
        guard let rawSelection = backend.string(from: sel.start, to: sel.end),
              !SentenceSegmenter.sanitizeForSpeech(rawSelection).isEmpty else {
            return .confirmedEmpty
        }

        let fingerprint = SelectionFingerprint(
            appPID: app.pid,
            bundleIdentifier: app.bundleIdentifier,
            rawText: rawSelection
        )
        if let existing = existingFingerprint, existing == fingerprint {
            return .unchanged
        }

        let (orderedStart, orderedEnd) = normalizeMarkerOrder(
            backend: backend,
            rawStart: sel.start,
            rawEnd: sel.end,
            selectionText: rawSelection
        )
        let originProbe = TextMarkerOps.probeMarker(in: backend, stepBase: orderedStart, stepEnd: orderedEnd)
        let originChain: [(element: B.Element, descriptor: AXNodeDescriptor)]
        if let startNode = backend.element(for: originProbe) {
            originChain = backend.ancestorChain(for: startNode, maxDepth: 32)
        } else {
            originChain = []
        }

        return buildSessionFromSelection(
            backend: backend,
            app: app,
            orderedStart: orderedStart,
            orderedEnd: orderedEnd,
            rawSelection: rawSelection,
            originChain: originChain,
            fingerprint: fingerprint,
            settings: settings,
            targetSource: "backend",
            targetRole: "AXWebArea"
        )
    }

    private func buildSessionFromSelection<B: TextMarkerBackend>(
        backend: B,
        app: CapturedAppInfo,
        orderedStart: B.Marker,
        orderedEnd: B.Marker,
        rawSelection: String,
        originChain: [(element: B.Element, descriptor: AXNodeDescriptor)],
        fingerprint: SelectionFingerprint,
        settings: ReaderSettings,
        targetSource: String,
        targetRole: String
    ) -> SelectionProbeResult {
        let originAncestors = originChain.map(\.descriptor)

        // Expand partial sentence selection outward to full enclosing sentence(s) via enclosing paragraph(s).
        // If `autoContinue` is enabled, we also keep the remaining sentences of the enclosing paragraph
        // seamlessly queued and set the continuation cursor cleanly at the end of that paragraph.
        let (sentences, sessionEndMarker, lastRawFragmentText) = buildExpandedInitialSentences(
            backend: backend,
            app: app,
            orderedStart: orderedStart,
            orderedEnd: orderedEnd,
            rawSelection: rawSelection,
            originChain: originChain,
            settings: settings
        )
        guard !sentences.isEmpty else { return .confirmedEmpty }

        AXHelpers.diagLog("[TextMarkerAdapter] captured via \(targetSource) role=\(targetRole) gecko=\(backend.capabilities.isGeckoStyle) selLen=\(rawSelection.count) initialSentences=\(sentences.count)")

        let session = TextMarkerSession(
            appInfo: app,
            backend: backend,
            initialSentences: sentences,
            selectionFingerprint: fingerprint,
            endMarker: sessionEndMarker,
            originAncestors: originAncestors,
            segmenter: segmenter,
            contentFilter: contentFilter,
            lastRawFragmentText: lastRawFragmentText
        )
        return .captured(session)
    }

    // MARK: - Initial Sentence Expansion

    /// Snap a potentially partial user selection to full sentence boundaries (start of first touched
    /// sentence -> end of last touched sentence, or end of enclosing paragraph when auto-continuing).
    private func buildExpandedInitialSentences<B: TextMarkerBackend>(
        backend: B,
        app: CapturedAppInfo,
        orderedStart: B.Marker,
        orderedEnd: B.Marker,
        rawSelection: String,
        originChain: [(element: B.Element, descriptor: AXNodeDescriptor)],
        settings: ReaderSettings
    ) -> ([SentenceUnit], B.Marker, String?) {
        let startParaMarker: B.Marker? = backend.paragraphRange(for: orderedStart).1?.start

        // Step `endParaQueryMarker` back 1 char inside `[orderedStart, orderedEnd)` because
        // `orderedEnd` is an exclusive boundary: when a selection ends flush with a paragraph's end
        // (or ends with a trailing newline like triple-click, or on Gecko), querying
        // `AXParagraphTextMarkerRangeForTextMarker` at `orderedEnd` can return the *following* block.
        let endParaQueryMarker: B.Marker = {
            guard TextMarkerOps.isMarkerStrictlyAfter(orderedEnd, orderedStart, on: backend),
                  let prev = backend.previousChar(from: orderedEnd),
                  prev != orderedEnd,
                  TextMarkerOps.isMarkerAtOrBefore(orderedStart, prev, on: backend) else {
                return orderedEnd
            }
            return prev
        }()

        let endParaMarker: B.Marker? = backend.paragraphRange(for: endParaQueryMarker).1?.end

        if let pStart = startParaMarker,
           let pEnd = endParaMarker,
           TextMarkerOps.isMarkerStrictlyAfter(pEnd, pStart, on: backend) {
            if let rawExpandedText = backend.string(from: pStart, to: pEnd),
               !rawExpandedText.isEmpty,
               rawExpandedText.utf16.count <= 12_000,
               expandedTextContainsSelection(rawExpandedText, rawSelection: rawSelection) {
                let originAncestors = originChain.map(\.descriptor)
                let initialIsMath = InlineBlockCoalescer.isMathFragment(text: rawExpandedText, ancestors: originAncestors)
                var fragments: [InlineBlockFragment<B.Marker>] = [
                    InlineBlockFragment(
                        startMarker: pStart,
                        endMarker: pEnd,
                        rawText: rawExpandedText,
                        utf16Offset: 0,
                        isMath: initialIsMath
                    )
                ]
                var expandedText = rawExpandedText
                var finalEndMarker = pEnd
                var lastRawFragment = rawExpandedText
                var deduplicatedSelStartUTF16: Int? = nil

                // WebKit KaTeX (OpenResearch, Safari, WKWebView): if the expanded initial range
                // starts inside or spans one or more duplicate `AXDocumentMath` (`.katex-mathml`)
                // blocks followed immediately by their `.katex-html` copy, drop the MathML copies
                // up front while keeping exact per-fragment marker ranges for word highlighting.
                if let dedup = deduplicateInitialWebKitMathRange(
                    backend: backend,
                    pStart: pStart,
                    pEnd: pEnd,
                    rawExpandedText: rawExpandedText,
                    orderedStart: orderedStart,
                    originChain: originChain
                ) {
                    fragments = dedup.fragments
                    expandedText = dedup.combinedText
                    finalEndMarker = dedup.endMarker
                    lastRawFragment = dedup.lastRawText
                    deduplicatedSelStartUTF16 = dedup.selStartUTF16
                }

                if !InlineBlockCoalescer.endsWithParagraphBreak(lastRawFragment),
                   !InlineBlockCoalescer.endsWithSentenceTerminal(lastRawFragment) {
                    let lastFrag = fragments.last!
                    let endChain: [(element: B.Element, descriptor: AXNodeDescriptor)]
                    let endProbe = TextMarkerOps.probeMarker(
                        in: backend,
                        stepBase: lastFrag.startMarker,
                        stepEnd: finalEndMarker
                    )
                    if let endNode = backend.element(for: endProbe) {
                        endChain = backend.ancestorChain(for: endNode, maxDepth: 32)
                    } else {
                        endChain = originChain
                    }
                    let endAncestors = endChain.map(\.descriptor)
                    let blockEl = InlineBlockCoalescer.enclosingBlockIndex(in: endAncestors).map { endChain[$0].element }

                    if let blockEl = blockEl {
                        let coalesced = InlineBlockCoalescer.coalesceFollowingInlineFragments(
                            backend: backend,
                            initialStart: lastFrag.startMarker,
                            initialEnd: finalEndMarker,
                            initialText: lastFrag.rawText,
                            initialIsMath: lastFrag.isMath || InlineBlockCoalescer.isMathFragment(text: lastFrag.rawText, ancestors: endAncestors),
                            originBlock: blockEl,
                            originAncestors: originAncestors,
                            appInfo: app,
                            settings: settings,
                            contentFilter: contentFilter,
                            maxFragments: settings.autoContinue ? 18 : 48,
                            mathGraceFragments: 16,
                            maxUTF16: settings.autoContinue ? 420 : 1200,
                            softFastStartUTF16: settings.autoContinue ? 140 : nil,
                            onConsumeRaw: nil
                        )
                        if coalesced.fragments.count > 1 {
                            if fragments.count == 1 {
                                fragments = coalesced.fragments
                                expandedText = coalesced.combinedText
                            } else {
                                let prefixPieces = fragments.dropLast().map {
                                    InlineBlockCoalescer.Piece(text: $0.rawText, isMath: $0.isMath, hadGapWhitespace: false)
                                }
                                let suffixPieces = coalesced.fragments.map {
                                    InlineBlockCoalescer.Piece(text: $0.rawText, isMath: $0.isMath, hadGapWhitespace: false)
                                }
                                let joined = InlineBlockCoalescer.join(prefixPieces + suffixPieces)
                                var combinedFrags: [InlineBlockFragment<B.Marker>] = []
                                let prefixCount = fragments.count - 1
                                combinedFrags.reserveCapacity(prefixCount + coalesced.fragments.count)
                                for i in 0..<prefixCount {
                                    let f = fragments[i]
                                    combinedFrags.append(InlineBlockFragment(
                                        startMarker: f.startMarker,
                                        endMarker: f.endMarker,
                                        rawText: f.rawText,
                                        utf16Offset: joined.offsets[i],
                                        isMath: f.isMath
                                    ))
                                }
                                for (j, f) in coalesced.fragments.enumerated() {
                                    combinedFrags.append(InlineBlockFragment(
                                        startMarker: f.startMarker,
                                        endMarker: f.endMarker,
                                        rawText: f.rawText,
                                        utf16Offset: joined.offsets[prefixCount + j],
                                        isMath: f.isMath
                                    ))
                                }
                                fragments = combinedFrags
                                expandedText = joined.combined
                            }
                            finalEndMarker = coalesced.endMarker
                            lastRawFragment = coalesced.lastRawText
                        } else if coalesced.endMarker != finalEndMarker {
                            finalEndMarker = coalesced.endMarker
                        }
                    }
                }

                // Never pass a reversed `(pStart, orderedStart)` range to Gecko, which scans forward to EOF.
                var selStartUTF16: Int
                if let computedStart = deduplicatedSelStartUTF16 {
                    selStartUTF16 = computedStart
                } else {
                    let startAtOrBeforePara = TextMarkerOps.isMarkerAtOrBefore(
                        orderedStart,
                        pStart,
                        on: backend
                    )
                    if startAtOrBeforePara {
                        selStartUTF16 = 0
                    } else {
                        let prefixText = backend.string(from: pStart, to: orderedStart) ?? ""
                        selStartUTF16 = prefixText.utf16.count
                        if selStartUTF16 == 0 && pStart != orderedStart {
                            let found = (expandedText as NSString).range(of: rawSelection)
                            if found.location != NSNotFound {
                                selStartUTF16 = found.location
                            }
                        }
                    }
                }
                let effectiveSelectionLen = deduplicatedSelStartUTF16 != nil
                    ? InlineBlockCoalescer.deduplicateCopiedKaTeXMath(rawSelection).utf16.count
                    : rawSelection.utf16.count
                let selEndUTF16 = min(expandedText.utf16.count, selStartUTF16 + max(1, effectiveSelectionLen))

                let slices = segmenter.segment(expandedText)
                if !slices.isEmpty {
                    let firstIdx = slices.firstIndex { ($0.utf16Range.location + $0.utf16Range.length) > selStartUTF16 } ?? 0
                    let lastTouchedIdx = slices.lastIndex { $0.utf16Range.location < selEndUTF16 } ?? firstIdx
                    let finalEndIdx = settings.autoContinue ? (slices.count - 1) : max(firstIdx, lastTouchedIdx)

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

                    let selectedUnits = TextMarkerAnchor.buildSentences(
                        backend: backend,
                        fragments: fragments,
                        blockText: expandedText,
                        entries: selectedEntries,
                        asyncWordSpans: true
                    )
                    if !selectedUnits.isEmpty {
                        return (selectedUnits, finalEndMarker, lastRawFragment)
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
        let fallback = TextMarkerAnchor.buildSentences(
            backend: backend,
            blockStart: orderedStart,
            blockEnd: orderedEnd,
            blockText: rawSelection,
            entries: fallbackSlices.map { ($0, false) },
            asyncWordSpans: true
        )
        return (fallback, orderedEnd, nil)
    }

    /// Walk `[pStart, pEnd]` when it starts inside or spans a WebKit KaTeX `AXDocumentMath`
    /// element so duplicate `.katex-mathml` tokens are omitted while keeping exact per-fragment
    /// marker ranges for word highlighting. Returns `nil` when no duplicate MathML is present.
    private func deduplicateInitialWebKitMathRange<B: TextMarkerBackend>(
        backend: B,
        pStart: B.Marker,
        pEnd: B.Marker,
        rawExpandedText: String,
        orderedStart: B.Marker,
        originChain: [(element: B.Element, descriptor: AXNodeDescriptor)]
    ) -> (fragments: [InlineBlockFragment<B.Marker>], combinedText: String, endMarker: B.Marker, lastRawText: String, selStartUTF16: Int)? {
        guard !backend.capabilities.isGeckoStyle, backend.capabilities.supportsUnorderedRange else { return nil }

        // Case 1: Selection starts and ends within a single `AXDocumentMath` paragraph step
        // (e.g. user selected just `O` or `n` inside a KaTeX equation). Jump directly onto the
        // following `.katex-html` visual step so reading starts cleanly at the equation.
        if !rawExpandedText.contains("\n") || rawExpandedText.trimmingCharacters(in: .whitespacesAndNewlines).count <= 12 {
            let (skipRes, _) = TextMarkerOps.skipDuplicateWebKitMathMLIfPresent(
                in: originChain,
                backend: backend,
                currentStepEnd: pEnd
            )
            if let skip = skipRes,
               !TextMarkerOps.isMarkerAtOrBefore(skip.nextStepEnd, pEnd, on: backend) {
                let frag = InlineBlockFragment(
                    startMarker: skip.nextStepBase,
                    endMarker: skip.nextStepEnd,
                    rawText: skip.nextStepText,
                    utf16Offset: 0,
                    isMath: false
                )
                return ([frag], skip.nextStepText, skip.nextStepEnd, skip.nextStepText, 0)
            }
        }

        // Case 2: Expanded selection contains `\n` and spans multiple paragraph steps (e.g. the user
        // selected a whole sentence or bullet containing one or more KaTeX equations).
        guard rawExpandedText.contains("\n") else { return nil }
        let firstStep = TextMarkerOps.tryStepNextParagraph(from: pStart, on: backend)
        guard let firstNext = firstStep.nextMarker,
              firstNext != pEnd,
              TextMarkerOps.isMarkerStrictlyAfter(pEnd, firstNext, on: backend) else {
            return nil
        }

        var entries: [(start: B.Marker, end: B.Marker, piece: InlineBlockCoalescer.Piece)] = []
        var cur = pStart
        var checkedMathEl: B.Element? = nil
        var skippedAnyDuplicate = false
        var selStartFragIdx: Int? = nil
        var selStartLocalUTF16 = 0
        var snapSelStartToNext = false

        for _ in 0..<200 {
            if cur == pEnd || !TextMarkerOps.isMarkerStrictlyAfter(pEnd, cur, on: backend) {
                break
            }
            let step = TextMarkerOps.tryStepNextParagraph(from: cur, on: backend)
            guard let rawNext = step.nextMarker, rawNext != cur else { break }

            let stepEnd = TextMarkerOps.isMarkerAtOrBefore(rawNext, pEnd, on: backend) ? rawNext : pEnd
            if !TextMarkerOps.isMarkerStrictlyAfter(stepEnd, step.stepBase, on: backend) {
                cur = stepEnd
                continue
            }

            let probe = TextMarkerOps.probeMarker(in: backend, stepBase: step.stepBase, stepEnd: stepEnd)
            let chain: [(element: B.Element, descriptor: AXNodeDescriptor)]
            if let node = backend.element(for: probe) {
                chain = backend.ancestorChain(for: node, maxDepth: 32)
            } else {
                chain = []
            }
            let descriptors = chain.map(\.descriptor)

            let (skipRes, updatedChecked) = TextMarkerOps.skipDuplicateWebKitMathMLIfPresent(
                in: chain,
                backend: backend,
                currentStepEnd: stepEnd,
                skipIfElementEquals: checkedMathEl
            )
            checkedMathEl = updatedChecked
            if let skip = skipRes,
               TextMarkerOps.isMarkerAtOrBefore(skip.mathEndMarker, pEnd, on: backend) {
                skippedAnyDuplicate = true
                if selStartFragIdx == nil
                    && TextMarkerOps.isMarkerAtOrBefore(orderedStart, skip.mathEndMarker, on: backend) {
                    snapSelStartToNext = true
                }
                cur = skip.mathEndMarker
                continue
            }

            let stepText = backend.string(from: step.stepBase, to: stepEnd) ?? ""
            let stepIsMath = InlineBlockCoalescer.isMathFragment(text: stepText, ancestors: descriptors)

            if selStartFragIdx == nil {
                if snapSelStartToNext {
                    selStartFragIdx = entries.count
                    selStartLocalUTF16 = 0
                    snapSelStartToNext = false
                } else if TextMarkerOps.isMarkerAtOrBefore(orderedStart, stepEnd, on: backend) {
                    selStartFragIdx = entries.count
                    if TextMarkerOps.isMarkerAtOrBefore(orderedStart, step.stepBase, on: backend) {
                        selStartLocalUTF16 = 0
                    } else {
                        let preS = backend.string(from: step.stepBase, to: orderedStart) ?? ""
                        selStartLocalUTF16 = preS.utf16.count
                    }
                }
            }

            entries.append((step.stepBase, stepEnd, InlineBlockCoalescer.Piece(text: stepText, isMath: stepIsMath, hadGapWhitespace: false)))
            cur = stepEnd
        }

        guard skippedAnyDuplicate, !entries.isEmpty else { return nil }
        let joined = InlineBlockCoalescer.join(entries.map(\.piece))
        var fragments: [InlineBlockFragment<B.Marker>] = []
        fragments.reserveCapacity(entries.count)
        for (idx, entry) in entries.enumerated() {
            fragments.append(InlineBlockFragment(
                startMarker: entry.start,
                endMarker: entry.end,
                rawText: entry.piece.text,
                utf16Offset: joined.offsets[idx],
                isMath: entry.piece.isMath
            ))
        }
        let selUTF16: Int
        if let fIdx = selStartFragIdx, fIdx < joined.offsets.count {
            selUTF16 = min(joined.combined.utf16.count, joined.offsets[fIdx] + selStartLocalUTF16)
        } else {
            selUTF16 = 0
        }
        return (fragments, joined.combined, pEnd, entries.last!.piece.text, selUTF16)
    }

    /// Sanity check that `AXParagraphTextMarkerRangeForTextMarker` returned a paragraph that actually
    /// overlaps the user's selection (protects against broken app implementations returning unrelated nodes).
    private func expandedTextContainsSelection(_ expanded: String, rawSelection: String) -> Bool {
        let selHead = firstAlnumPrefix(rawSelection, maxChars: 16)
        guard !selHead.isEmpty else { return true }
        let expNorm = String(expanded.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return expNorm.contains(selHead)
    }

    // MARK: - Live AX Marker Target Resolution

    private func resolveActiveSelection(
        appEl: AXUIElement
    ) -> (match: (AXUIElement, AXTextMarkerRange, String, String)?, sawMarkerSupport: Bool) {
        var sawMarkerSupport = false

        // 1. Fast path: focused element or its ancestor AXWebArea / marker container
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

        // 2. Fallback: scan focused/main window for AXWebArea containers across ALL apps
        // (handles Electron apps where kAXFocusedUIElementAttribute returns noValue, plus unlisted
        // WebKit/Tauri/CEF apps like Mail, News, Reeder, or Bear where focus sits outside AXWebArea).
        if let win = AXHelpers.elementAttr(appEl, kAXFocusedWindowAttribute)
            ?? AXHelpers.elementAttr(appEl, kAXMainWindowAttribute) {
            let webAreas = AXHelpers.findWebAreas(in: win)
            for webArea in webAreas {
                if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(webArea, "AXSelectedTextMarkerRange")) {
                    sawMarkerSupport = true
                    if let text = extractSpeakableSelection(target: webArea, markerRange: range) {
                        return ((webArea, range, text, "window-AXWebArea"), true)
                    }
                } else if AXHelpers.copyAttr(webArea, "AXStartTextMarker") != nil {
                    sawMarkerSupport = true
                }
            }

            // 3. Fallback for non-AXWebArea marker surfaces (e.g. Gecko/XUL panels like `llm-for-zotero`
            // sitting beside a PDF AXWebArea inside the same Zotero window).
            for container in AXHelpers.findMarkerContainers(in: win) {
                if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(container, "AXSelectedTextMarkerRange")) {
                    sawMarkerSupport = true
                    if let text = extractSpeakableSelection(target: container, markerRange: range) {
                        return ((container, range, text, "window-marker-container"), true)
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

        // For non-AXWebArea marker surfaces (such as Gecko/XUL panels like `llm-for-zotero`),
        // promote to a stable ancestor that still exposes `AXStringForTextMarkerRange` and
        // `AXBoundsForTextMarkerRange` (skipping `#main-window`, which omits those parameterized attrs).
        var stableMatch: (AXUIElement, AXTextMarkerRange, String)?
        var current: AXUIElement? = focused
        for depth in 0..<25 {
            guard let el = current else { break }
            let role = AXHelpers.stringAttr(el, kAXRoleAttribute) ?? ""
            if role == "AXWindow" || role == "AXApplication" { break }
            if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(el, "AXSelectedTextMarkerRange")) {
                let paramNames = AXHelpers.parameterizedAttributeNames(for: el)
                if paramNames.contains("AXStringForTextMarkerRange")
                    && paramNames.contains("AXBoundsForTextMarkerRange") {
                    let source = depth == 0 ? "focused" : "ancestor-marker-container"
                    stableMatch = (el, range, source)
                    if (AXHelpers.stringAttr(el, "AXDOMIdentifier") ?? "").lowercased() == "llm-chat-box" {
                        return stableMatch
                    }
                }
            }
            current = AXHelpers.elementAttr(el, kAXParentAttribute)
        }
        if let match = stableMatch {
            return match
        }

        if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(focused, "AXSelectedTextMarkerRange")) {
            return (focused, range, "focused")
        }
        return nil
    }

    // MARK: - Marker Order Normalization

    private func normalizeMarkerOrder<B: TextMarkerBackend>(
        backend: B,
        rawStart: B.Marker,
        rawEnd: B.Marker,
        selectionText: String
    ) -> (B.Marker, B.Marker) {
        let capabilities = backend.capabilities

        // 1. Gecko global index comparison
        if capabilities.supportsIndexForMarker,
           let sIdx = TextMarkerOps.markerIndex(rawStart, on: backend),
           let eIdx = TextMarkerOps.markerIndex(rawEnd, on: backend),
           sIdx != eIdx {
            return sIdx > eIdx ? (rawEnd, rawStart) : (rawStart, rawEnd)
        }

        // 2. Single-IPC unordered marker range ordering (Chromium/WebKit/Gecko)
        if capabilities.supportsUnorderedRange,
           let ordered = backend.orderedRange(of: rawStart, and: rawEnd) {
            return (ordered.start, ordered.end)
        }

        // 3. Fallback: forward text prefix sampling
        let selHead = firstAlnumPrefix(selectionText, maxChars: 16)
        guard !selHead.isEmpty else { return (rawStart, rawEnd) }

        let startSample = sampleForwardText(backend: backend, from: rawStart, wordSteps: 3)
        let startMatches = !startSample.isEmpty && (startSample.hasPrefix(selHead) || selHead.hasPrefix(startSample))
        if startMatches {
            return (rawStart, rawEnd)
        }

        let endSample = sampleForwardText(backend: backend, from: rawEnd, wordSteps: 3)
        let endMatches = !endSample.isEmpty && (endSample.hasPrefix(selHead) || selHead.hasPrefix(endSample))
        if endMatches {
            return (rawEnd, rawStart)
        }

        return (rawStart, rawEnd)
    }

    private func sampleForwardText<B: TextMarkerBackend>(
        backend: B,
        from marker: B.Marker,
        wordSteps: Int
    ) -> String {
        var cur = marker
        var collected = ""
        for _ in 0..<wordSteps {
            guard let (ws, we) = TextMarkerOps.nextWordStep(from: cur, on: backend),
                  we != cur else { break }
            if let s = backend.string(from: ws, to: we) {
                collected += s
            }
            cur = we
        }
        return firstAlnumPrefix(collected, maxChars: 16)
    }

    private func firstAlnumPrefix(_ s: String, maxChars: Int) -> String {
        let filtered = s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(filtered.prefix(maxChars)))
    }
}
