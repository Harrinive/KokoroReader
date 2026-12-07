import Foundation
import ApplicationServices

/// Primary adapter for Safari, Chrome, Arc, Edge, Slack, VS Code (Antigravity / Claude Code webviews),
/// Zotero / Firefox, and any macOS app exposing `AXSelectedTextMarkerRange`.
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

        // Normalize start/end marker order (Chromium/Gecko can reverse start/end when dragging bottom-to-top)
        let (orderedStart, orderedEnd) = normalizeMarkerOrder(
            target: target,
            markerRange: markerRange,
            selectionText: rawSelection,
            capabilities: capabilities
        )

        let originProbe = capabilities.isGeckoStyle
            ? TextMarkerOps.probeMarker(in: target, stepBase: orderedStart, stepEnd: orderedEnd, capabilities: capabilities)
            : orderedStart
        let originChain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
        if let startNode = AXHelpers.asElement(
            AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: originProbe)
        ) {
            originChain = AXHelpers.ancestorChain(for: startNode, maxDepth: 32)
        } else {
            originChain = []
        }
        let originAncestors = originChain.map(\.descriptor)
        let viewportElement = originChain.first {
            $0.descriptor.domIdentifier.lowercased() == "llm-chat-box"
        }?.element

        // Expand partial sentence selection outward to full enclosing sentence(s) via enclosing paragraph(s).
        // If `autoContinue` is enabled, we also keep the remaining sentences of the enclosing paragraph
        // seamlessly queued and set the continuation cursor cleanly at the end of that paragraph.
        let (sentences, sessionEndMarker, lastRawFragmentText) = buildExpandedInitialSentences(
            target: target,
            capabilities: capabilities,
            viewportElement: viewportElement,
            app: app,
            orderedStart: orderedStart,
            orderedEnd: orderedEnd,
            rawSelection: rawSelection,
            originChain: originChain,
            settings: settings
        )
        guard !sentences.isEmpty else { return .confirmedEmpty }

        let targetRole = AXHelpers.stringAttr(target, kAXRoleAttribute) ?? "?"
        AXHelpers.diagLog("[TextMarkerAdapter] captured via \(targetSource) role=\(targetRole) gecko=\(capabilities.isGeckoStyle) selLen=\(rawSelection.count) initialSentences=\(sentences.count)")

        let session = TextMarkerSession(
            appInfo: app,
            targetElement: target,
            capabilities: capabilities,
            viewportElement: viewportElement,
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
    private func buildExpandedInitialSentences(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities,
        viewportElement: AXUIElement?,
        app: CapturedAppInfo,
        orderedStart: AXTextMarker,
        orderedEnd: AXTextMarker,
        rawSelection: String,
        originChain: [(element: AXUIElement, descriptor: AXNodeDescriptor)],
        settings: ReaderSettings
    ) -> ([SentenceUnit], AXTextMarker, String?) {
        let appPID = app.pid
        let startParaMarker: AXTextMarker? = {
            if let r = AXHelpers.asTextMarkerRange(
                AXHelpers.copyParamAttr(target, "AXParagraphTextMarkerRangeForTextMarker", param: orderedStart)
            ) {
                return AXTextMarkerRangeCopyStartMarker(r)
            }
            return nil
        }()

        // Step `endParaQueryMarker` back 1 char inside `[orderedStart, orderedEnd)` when:
        // - on Gecko (where calling `AXParagraphTextMarkerRangeForTextMarker` at a paragraph's end
        //   boundary returns the *following* paragraph), OR
        // - on Chromium/WebKit when the selection ends with a trailing newline (e.g. triple-click),
        //   so `orderedEnd` sitting at offset 0 of the next block doesn't pull in a following code block/chrome.
        let endsWithNewline = rawSelection.last.map { $0 == "\n" || $0 == "\r" } ?? false
        let shouldStepBackEnd = capabilities.isGeckoStyle || endsWithNewline
        let endParaQueryMarker: AXTextMarker = {
            guard shouldStepBackEnd,
                  TextMarkerOps.isMarkerStrictlyAfter(orderedEnd, orderedStart, on: target, capabilities: capabilities),
                  let prev = AXHelpers.asTextMarker(
                      AXHelpers.copyParamAttr(target, "AXPreviousTextMarkerForTextMarker", param: orderedEnd)
                  ),
                  !CFEqual(prev, orderedEnd),
                  TextMarkerOps.isMarkerAtOrBefore(orderedStart, prev, on: target, capabilities: capabilities) else {
                return orderedEnd
            }
            return prev
        }()

        let endParaMarker: AXTextMarker? = {
            if let r = AXHelpers.asTextMarkerRange(
                AXHelpers.copyParamAttr(target, "AXParagraphTextMarkerRangeForTextMarker", param: endParaQueryMarker)
            ) {
                return AXTextMarkerRangeCopyEndMarker(r)
            }
            return nil
        }()

        if let pStart = startParaMarker,
           let pEnd = endParaMarker,
           TextMarkerOps.isMarkerStrictlyAfter(pEnd, pStart, on: target, capabilities: capabilities) {
            let expandedRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, pStart, pEnd)
            if let rawExpandedText = AXHelpers.copyParamAttr(
                target,
                "AXStringForTextMarkerRange",
                param: expandedRange
            ) as? String,
               !rawExpandedText.isEmpty,
               rawExpandedText.utf16.count <= 12_000,
               expandedTextContainsSelection(rawExpandedText, rawSelection: rawSelection) {
                let originAncestors = originChain.map(\.descriptor)
                let initialIsMath = InlineBlockCoalescer.isMathFragment(text: rawExpandedText, ancestors: originAncestors)
                var fragments: [InlineBlockFragment] = [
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

                if !InlineBlockCoalescer.endsWithParagraphBreak(rawExpandedText),
                   !InlineBlockCoalescer.endsWithSentenceTerminal(rawExpandedText) {
                    let endChain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
                    let endProbe = TextMarkerOps.probeMarker(
                        in: target,
                        stepBase: pStart,
                        stepEnd: pEnd,
                        capabilities: capabilities
                    )
                    if let endNode = AXHelpers.asElement(
                        AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: endProbe)
                    ) {
                        endChain = AXHelpers.ancestorChain(for: endNode, maxDepth: 32)
                    } else {
                        endChain = originChain
                    }
                    let endAncestors = endChain.map(\.descriptor)
                    let blockEl = InlineBlockCoalescer.enclosingBlockIndex(in: endAncestors).map { endChain[$0].element }

                    if let blockEl = blockEl {
                        let coalesced = InlineBlockCoalescer.coalesceFollowingInlineFragments(
                            target: target,
                            capabilities: capabilities,
                            initialStart: pStart,
                            initialEnd: pEnd,
                            initialText: rawExpandedText,
                            initialIsMath: initialIsMath || InlineBlockCoalescer.isMathFragment(text: rawExpandedText, ancestors: endAncestors),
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
                            fragments = coalesced.fragments
                            expandedText = coalesced.combinedText
                            finalEndMarker = coalesced.endMarker
                            lastRawFragment = coalesced.lastRawText
                        }
                    }
                }

                // Never pass a reversed `(pStart, orderedStart)` range to Gecko, which scans forward to EOF.
                let startAtOrBeforePara = TextMarkerOps.isMarkerAtOrBefore(
                    orderedStart,
                    pStart,
                    on: target,
                    capabilities: capabilities
                )
                var selStartUTF16: Int
                if startAtOrBeforePara {
                    selStartUTF16 = 0
                } else {
                    let prefixRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, pStart, orderedStart)
                    let prefixText = (AXHelpers.copyParamAttr(
                        target,
                        "AXStringForTextMarkerRange",
                        param: prefixRange
                    ) as? String) ?? ""
                    selStartUTF16 = prefixText.utf16.count
                    if selStartUTF16 == 0 && !CFEqual(pStart, orderedStart) {
                        let found = (expandedText as NSString).range(of: rawSelection)
                        if found.location != NSNotFound {
                            selStartUTF16 = found.location
                        }
                    }
                }
                let selEndUTF16 = min(expandedText.utf16.count, selStartUTF16 + max(1, rawSelection.utf16.count))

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
                        target: target,
                        capabilities: capabilities,
                        viewportElement: viewportElement,
                        appPID: appPID,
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
            target: target,
            capabilities: capabilities,
            viewportElement: viewportElement,
            appPID: appPID,
            blockStart: orderedStart,
            blockEnd: orderedEnd,
            blockText: rawSelection,
            entries: fallbackSlices.map { ($0, false) },
            asyncWordSpans: true
        )
        return (fallback, orderedEnd, nil)
    }

    /// Sanity check that `AXParagraphTextMarkerRangeForTextMarker` returned a paragraph that actually
    /// overlaps the user's selection (protects against broken app implementations returning unrelated nodes).
    private func expandedTextContainsSelection(_ expanded: String, rawSelection: String) -> Bool {
        let selHead = firstAlnumPrefix(rawSelection, maxChars: 16)
        guard !selHead.isEmpty else { return true }
        let expNorm = String(expanded.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return expNorm.contains(selHead)
    }

    // MARK: - Marker Target & Order Normalization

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

    private func normalizeMarkerOrder(
        target: AXUIElement,
        markerRange: AXTextMarkerRange,
        selectionText: String,
        capabilities: TextMarkerCapabilities = .standard
    ) -> (AXTextMarker, AXTextMarker) {
        let rawStart = AXTextMarkerRangeCopyStartMarker(markerRange)
        let rawEnd = AXTextMarkerRangeCopyEndMarker(markerRange)

        // 1. Gecko global index comparison
        if capabilities.supportsIndexForMarker,
           let sIdx = TextMarkerOps.markerIndex(rawStart, on: target, capabilities: capabilities),
           let eIdx = TextMarkerOps.markerIndex(rawEnd, on: target, capabilities: capabilities),
           sIdx != eIdx {
            return sIdx > eIdx ? (rawEnd, rawStart) : (rawStart, rawEnd)
        }

        // 2. Single-IPC unordered marker range ordering (Chromium/WebKit/Gecko)
        if capabilities.supportsUnorderedRange,
           let ordered = AXHelpers.asTextMarkerRange(
               AXHelpers.copyParamAttr(
                   target,
                   "AXTextMarkerRangeForUnorderedTextMarkers",
                   param: [rawStart, rawEnd] as CFArray
               )
           ) {
            let ordStart = AXTextMarkerRangeCopyStartMarker(ordered)
            let ordEnd = AXTextMarkerRangeCopyEndMarker(ordered)
            return (ordStart, ordEnd)
        }

        // 3. Fallback: forward text prefix sampling
        let selHead = firstAlnumPrefix(selectionText, maxChars: 16)
        guard !selHead.isEmpty else { return (rawStart, rawEnd) }

        let startSample = sampleForwardText(target: target, from: rawStart, wordSteps: 3, capabilities: capabilities)
        let startMatches = !startSample.isEmpty && (startSample.hasPrefix(selHead) || selHead.hasPrefix(startSample))
        if startMatches {
            return (rawStart, rawEnd)
        }

        let endSample = sampleForwardText(target: target, from: rawEnd, wordSteps: 3, capabilities: capabilities)
        let endMatches = !endSample.isEmpty && (endSample.hasPrefix(selHead) || selHead.hasPrefix(endSample))
        if endMatches {
            return (rawEnd, rawStart)
        }

        return (rawStart, rawEnd)
    }

    private func sampleForwardText(
        target: AXUIElement,
        from marker: AXTextMarker,
        wordSteps: Int,
        capabilities: TextMarkerCapabilities = .standard
    ) -> String {
        var cur = marker
        var collected = ""
        for _ in 0..<wordSteps {
            guard let (ws, we) = TextMarkerOps.nextWordStep(from: cur, on: target, capabilities: capabilities),
                  !CFEqual(we, cur) else { break }
            let r = AXTextMarkerRangeCreate(kCFAllocatorDefault, ws, we)
            if let s = AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: r) as? String {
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
