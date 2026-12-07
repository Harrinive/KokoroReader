import Foundation
import ApplicationServices

/// Parameterized `AXTextMarker` capabilities advertised by a target `AXUIElement`.
/// WebKit/Chromium expose `AXNextParagraphEndTextMarkerForTextMarker` and
/// `AXNextWordEndTextMarkerForTextMarker`; Gecko (Zotero, Firefox) omits both and instead
/// exposes range-based `AXParagraphTextMarkerRangeForTextMarker` and
/// `AXRightWordTextMarkerRangeForTextMarker` plus global `AXIndexForTextMarker`.
public struct TextMarkerCapabilities: Equatable, Sendable {
    public let preferParagraphRange: Bool
    public let preferRightWordRange: Bool
    public let supportsParagraphRange: Bool
    public let supportsRightWordRange: Bool
    public let supportsIndexForMarker: Bool
    public let supportsUnorderedRange: Bool
    public let supportsBoundsForRange: Bool
    public let supportsStringForRange: Bool

    /// True when the element uses Gecko's range-based text-marker API (Zotero, Firefox),
    /// where `AXUIElementForTextMarker` at a left boundary points to the preceding node and
    /// `AXParagraphTextMarkerRangeForTextMarker` at a paragraph's end marker starts the next paragraph.
    public var isGeckoStyle: Bool {
        preferParagraphRange || preferRightWordRange
    }

    public static let standard = TextMarkerCapabilities(
        preferParagraphRange: false,
        preferRightWordRange: false,
        supportsParagraphRange: true,
        supportsRightWordRange: false,
        supportsIndexForMarker: false,
        supportsUnorderedRange: false,
        supportsBoundsForRange: true,
        supportsStringForRange: true
    )

    public init(
        preferParagraphRange: Bool,
        preferRightWordRange: Bool,
        supportsParagraphRange: Bool,
        supportsRightWordRange: Bool,
        supportsIndexForMarker: Bool,
        supportsUnorderedRange: Bool = false,
        supportsBoundsForRange: Bool = true,
        supportsStringForRange: Bool = true
    ) {
        self.preferParagraphRange = preferParagraphRange
        self.preferRightWordRange = preferRightWordRange
        self.supportsParagraphRange = supportsParagraphRange
        self.supportsRightWordRange = supportsRightWordRange
        self.supportsIndexForMarker = supportsIndexForMarker
        self.supportsUnorderedRange = supportsUnorderedRange
        self.supportsBoundsForRange = supportsBoundsForRange
        self.supportsStringForRange = supportsStringForRange
    }

    public init(parameterizedAttributes names: Set<String>) {
        guard !names.isEmpty else {
            self = .standard
            return
        }
        let hasNextPara = names.contains("AXNextParagraphEndTextMarkerForTextMarker")
        let hasParaRange = names.contains("AXParagraphTextMarkerRangeForTextMarker")
        let hasNextWord = names.contains("AXNextWordEndTextMarkerForTextMarker")
        let hasRightWord = names.contains("AXRightWordTextMarkerRangeForTextMarker")

        self.preferParagraphRange = hasParaRange && !hasNextPara
        self.preferRightWordRange = hasRightWord && !hasNextWord
        self.supportsParagraphRange = hasParaRange
        self.supportsRightWordRange = hasRightWord
        // Only Gecko (Zotero, Firefox) implements AXIndexForTextMarker as a monotonic global
        // document offset. Chromium/Electron (Slack, Chrome, VS Code) advertises it too, but
        // returns a per-AXStaticText-node local offset (and 0 at boundaries / AXEndTextMarker),
        // which breaks marker ordering, early-terminates word-span loops, and wastes IPC calls.
        self.supportsIndexForMarker = (self.preferParagraphRange || self.preferRightWordRange)
            && names.contains("AXIndexForTextMarker")
        self.supportsUnorderedRange = names.contains("AXTextMarkerRangeForUnorderedTextMarkers")
        self.supportsBoundsForRange = names.contains("AXBoundsForTextMarkerRange")
        self.supportsStringForRange = names.contains("AXStringForTextMarkerRange")
    }

    public static func detect(for element: AXUIElement) -> TextMarkerCapabilities {
        TextMarkerCapabilities(parameterizedAttributes: AXHelpers.parameterizedAttributeNames(for: element))
    }
}

/// Low-level cross-engine `AXTextMarker` navigation, ordering, probing, and range-tightening primitives
/// shared by `TextMarkerAdapter`, `InlineBlockCoalescer`, `TextMarkerAnchor`, and `TextMarkerSession`.
enum TextMarkerOps {
    static func markerIndex(
        _ marker: AXTextMarker,
        on target: AXUIElement,
        capabilities: TextMarkerCapabilities
    ) -> Int? {
        guard capabilities.supportsIndexForMarker else { return nil }
        return AXHelpers.intParamAttr(target, "AXIndexForTextMarker", param: marker)
    }

    /// True iff `candidate` represents a document position strictly after `baseline`.
    /// Uses global `AXIndexForTextMarker` on Gecko and `AXTextMarkerRangeForUnorderedTextMarkers`
    /// on Chromium/WebKit when available.
    static func isMarkerStrictlyAfter(
        _ candidate: AXTextMarker,
        _ baseline: AXTextMarker,
        on target: AXUIElement,
        baselineIndex: Int? = nil,
        capabilities: TextMarkerCapabilities
    ) -> Bool {
        if CFEqual(candidate, baseline) { return false }
        if capabilities.supportsIndexForMarker,
           let bIdx = baselineIndex ?? markerIndex(baseline, on: target, capabilities: capabilities),
           let cIdx = markerIndex(candidate, on: target, capabilities: capabilities) {
            return cIdx > bIdx
        }
        if capabilities.supportsUnorderedRange,
           let ordered = AXHelpers.asTextMarkerRange(
               AXHelpers.copyParamAttr(
                   target,
                   "AXTextMarkerRangeForUnorderedTextMarkers",
                   param: [baseline, candidate] as CFArray
               )
           ) {
            let start = AXTextMarkerRangeCopyStartMarker(ordered)
            let end = AXTextMarkerRangeCopyEndMarker(ordered)
            return CFEqual(start, baseline) && !CFEqual(end, baseline)
        }
        return true
    }

    /// True iff `candidate` is at or before `limit` in document order.
    static func isMarkerAtOrBefore(
        _ candidate: AXTextMarker,
        _ limit: AXTextMarker,
        on target: AXUIElement,
        limitIndex: Int? = nil,
        capabilities: TextMarkerCapabilities
    ) -> Bool {
        if CFEqual(candidate, limit) { return true }
        if capabilities.supportsIndexForMarker,
           let lIdx = limitIndex ?? markerIndex(limit, on: target, capabilities: capabilities),
           let cIdx = markerIndex(candidate, on: target, capabilities: capabilities) {
            return cIdx <= lIdx
        }
        if capabilities.supportsUnorderedRange,
           let ordered = AXHelpers.asTextMarkerRange(
               AXHelpers.copyParamAttr(
                   target,
                   "AXTextMarkerRangeForUnorderedTextMarkers",
                   param: [candidate, limit] as CFArray
               )
           ) {
            let start = AXTextMarkerRangeCopyStartMarker(ordered)
            return CFEqual(start, candidate)
        }
        return false
    }

    static func tryStepNextParagraph(
        from startMarker: AXTextMarker,
        on target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard
    ) -> (stepBase: AXTextMarker, nextMarker: AXTextMarker?, nudges: Int, nextParaErr: AXError, nextCharErr: AXError) {
        if capabilities.preferParagraphRange {
            return tryStepNextParagraphViaRange(from: startMarker, on: target, capabilities: capabilities)
        }

        var stepBase = startMarker
        var (nextParaErr, rawNext) = AXHelpers.copyParamAttrWithError(
            target,
            "AXNextParagraphEndTextMarkerForTextMarker",
            param: stepBase
        )
        if nextParaErr == .attributeUnsupported || nextParaErr == .parameterizedAttributeUnsupported,
           capabilities.supportsParagraphRange {
            return tryStepNextParagraphViaRange(from: startMarker, on: target, capabilities: capabilities)
        }

        var nextMarker = AXHelpers.asTextMarker(rawNext)
        var nextCharErr: AXError = .success
        var nudges = 0

        while (nextMarker == nil || CFEqual(nextMarker!, startMarker) || CFEqual(nextMarker!, stepBase)) && nudges < 8 {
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

    /// Range-based paragraph stepping for Gecko (Zotero, Firefox), which omits
    /// `AXNextParagraphEndTextMarkerForTextMarker` and exposes `AXParagraphTextMarkerRangeForTextMarker`.
    /// Preserves 1-character inline math tokens (`0`, `-`, `π`, `→`) and checks strict monotonic progress
    /// via `AXIndexForTextMarker` so document end never loops.
    private static func tryStepNextParagraphViaRange(
        from startMarker: AXTextMarker,
        on target: AXUIElement,
        capabilities: TextMarkerCapabilities
    ) -> (stepBase: AXTextMarker, nextMarker: AXTextMarker?, nudges: Int, nextParaErr: AXError, nextCharErr: AXError) {
        let startIdx = markerIndex(startMarker, on: target, capabilities: capabilities)

        var (paraErr, rawPR) = AXHelpers.copyParamAttrWithError(
            target,
            "AXParagraphTextMarkerRangeForTextMarker",
            param: startMarker
        )
        if let pr = AXHelpers.asTextMarkerRange(rawPR) {
            let pe = AXTextMarkerRangeCopyEndMarker(pr)
            if isMarkerStrictlyAfter(pe, startMarker, on: target, baselineIndex: startIdx, capabilities: capabilities) {
                return (startMarker, pe, 0, paraErr, .success)
            }
        }

        var cur = startMarker
        var nextCharErr: AXError = .success
        var nudges = 0
        while nudges < 8 {
            let (ce, rawNudged) = AXHelpers.copyParamAttrWithError(
                target,
                "AXNextTextMarkerForTextMarker",
                param: cur
            )
            nextCharErr = ce
            guard let nudged = AXHelpers.asTextMarker(rawNudged), !CFEqual(nudged, cur) else {
                break
            }
            cur = nudged
            nudges += 1

            let (pe, rawP) = AXHelpers.copyParamAttrWithError(
                target,
                "AXParagraphTextMarkerRangeForTextMarker",
                param: cur
            )
            paraErr = pe
            if let pr = AXHelpers.asTextMarkerRange(rawP) {
                let peMarker = AXTextMarkerRangeCopyEndMarker(pr)
                if isMarkerStrictlyAfter(peMarker, startMarker, on: target, baselineIndex: startIdx, capabilities: capabilities) {
                    let gapRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, startMarker, cur)
                    let gapStr = (AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: gapRange) as? String) ?? ""
                    let gapHasContent = !gapStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let chosenBase = gapHasContent ? startMarker : cur
                    return (chosenBase, peMarker, nudges, paraErr, nextCharErr)
                }
            }
        }

        if isMarkerStrictlyAfter(cur, startMarker, on: target, baselineIndex: startIdx, capabilities: capabilities) {
            return (startMarker, cur, nudges, paraErr, nextCharErr)
        }
        return (cur, nil, nudges, paraErr, nextCharErr)
    }

    /// Advance by one word from `cur`, supporting both WebKit/Chromium (`AXNextWordEndTextMarkerForTextMarker`)
    /// and Gecko (`AXRightWordTextMarkerRangeForTextMarker` with boundary 1-char nudge).
    static func nextWordStep(
        from cur: AXTextMarker,
        on target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard
    ) -> (start: AXTextMarker, end: AXTextMarker)? {
        if capabilities.preferRightWordRange {
            return nextWordStepViaRightRange(from: cur, on: target, capabilities: capabilities)
        }
        let (err, nextObj) = AXHelpers.copyParamAttrWithError(
            target,
            "AXNextWordEndTextMarkerForTextMarker",
            param: cur
        )
        if let nextM = AXHelpers.asTextMarker(nextObj), !CFEqual(nextM, cur) {
            return (cur, nextM)
        }
        if (err == .attributeUnsupported || err == .parameterizedAttributeUnsupported),
           capabilities.supportsRightWordRange {
            return nextWordStepViaRightRange(from: cur, on: target, capabilities: capabilities)
        }
        return nil
    }

    private static func nextWordStepViaRightRange(
        from cur: AXTextMarker,
        on target: AXUIElement,
        capabilities: TextMarkerCapabilities
    ) -> (start: AXTextMarker, end: AXTextMarker)? {
        let curIdx = markerIndex(cur, on: target, capabilities: capabilities)

        func clampedRange(_ range: AXTextMarkerRange) -> (AXTextMarker, AXTextMarker)? {
            let re = AXTextMarkerRangeCopyEndMarker(range)
            guard isMarkerStrictlyAfter(re, cur, on: target, baselineIndex: curIdx, capabilities: capabilities) else {
                return nil
            }
            let rs = AXTextMarkerRangeCopyStartMarker(range)
            if let cIdx = curIdx,
               let sIdx = markerIndex(rs, on: target, capabilities: capabilities),
               sIdx < cIdx {
                return (cur, re)
            }
            return (rs, re)
        }

        if let r = AXHelpers.asTextMarkerRange(
            AXHelpers.copyParamAttr(target, "AXRightWordTextMarkerRangeForTextMarker", param: cur)
        ), let pair = clampedRange(r) {
            return pair
        }

        // At word/block boundaries Gecko returns an empty `[cur, cur]` range; nudge 1 char inside the word.
        var nudged = cur
        for _ in 0..<3 {
            guard let nm = AXHelpers.asTextMarker(
                AXHelpers.copyParamAttr(target, "AXNextTextMarkerForTextMarker", param: nudged)
            ), !CFEqual(nm, nudged) else {
                return nil
            }
            nudged = nm
            if let r = AXHelpers.asTextMarkerRange(
                AXHelpers.copyParamAttr(target, "AXRightWordTextMarkerRangeForTextMarker", param: nudged)
            ), let pair = clampedRange(r) {
                return pair
            }
            if isMarkerStrictlyAfter(nudged, cur, on: target, baselineIndex: curIdx, capabilities: capabilities) {
                return (cur, nudged)
            }
        }
        return nil
    }

    /// Probe the DOM node at the first real word strictly inside `stepBase..<stepEnd`,
    /// avoiding stray leading whitespace/newlines without stepping past `stepEnd` on 1-char math tokens.
    static func probeMarker(
        in target: AXUIElement,
        stepBase: AXTextMarker,
        stepEnd: AXTextMarker,
        capabilities: TextMarkerCapabilities = .standard
    ) -> AXTextMarker {
        let endIdx = capabilities.isGeckoStyle
            ? markerIndex(stepEnd, on: target, capabilities: capabilities)
            : nil
        var m = stepBase
        for _ in 0..<4 {
            if CFEqual(m, stepEnd) { break }
            if let eIdx = endIdx, let mIdx = markerIndex(m, on: target, capabilities: capabilities), mIdx >= eIdx {
                break
            }
            guard let (wordStart, nextWM) = nextWordStep(from: m, on: target, capabilities: capabilities),
                  !CFEqual(nextWM, m) else {
                break
            }
            let clampedEnd: AXTextMarker
            if let eIdx = endIdx,
               let nIdx = markerIndex(nextWM, on: target, capabilities: capabilities),
               nIdx > eIdx {
                clampedEnd = stepEnd
            } else {
                clampedEnd = nextWM
            }
            let wr = AXTextMarkerRangeCreate(kCFAllocatorDefault, wordStart, clampedEnd)
            if let ws = AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: wr) as? String,
               ws.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                if let stepObj = AXHelpers.copyParamAttr(target, "AXNextTextMarkerForTextMarker", param: wordStart),
                   let stepM = AXHelpers.asTextMarker(stepObj) {
                    if capabilities.isGeckoStyle {
                        // In Gecko, `AXUIElementForTextMarker` at a left boundary points to the previous node,
                        // whereas 1 char forward resolves to the current node even for 1-char tokens (`stepM == stepEnd`).
                        if isMarkerAtOrBefore(stepM, stepEnd, on: target, limitIndex: endIdx, capabilities: capabilities) {
                            return stepM
                        }
                    } else if !CFEqual(stepM, clampedEnd), !CFEqual(stepM, stepEnd) {
                        return stepM
                    }
                }
                if capabilities.isGeckoStyle {
                    return clampedEnd
                }
                if let first = ws.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) {
                    return wordStart
                }
                return clampedEnd
            }
            if CFEqual(clampedEnd, stepEnd) { break }
            m = clampedEnd
        }
        if let stepObj = AXHelpers.copyParamAttr(
            target,
            "AXNextTextMarkerForTextMarker",
            param: stepBase
        ), let stepM = AXHelpers.asTextMarker(stepObj) {
            if capabilities.isGeckoStyle {
                if isMarkerAtOrBefore(stepM, stepEnd, on: target, limitIndex: endIdx, capabilities: capabilities) {
                    return stepM
                }
            } else if !CFEqual(stepM, stepEnd) {
                return stepM
            }
        }
        return capabilities.isGeckoStyle ? stepEnd : stepBase
    }

    static func tightenedMarkerRange(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities,
        start: AXTextMarker,
        end: AXTextMarker,
        piece: String,
        skipChars: CharacterSet
    ) -> AXTextMarkerRange {
        let endIdx = markerIndex(end, on: target, capabilities: capabilities)
        var tightStart = start
        if let firstScalar = piece.unicodeScalars.first, skipChars.contains(firstScalar) {
            for _ in 0..<4 {
                guard let nudged = AXHelpers.asTextMarker(
                    AXHelpers.copyParamAttr(target, "AXNextTextMarkerForTextMarker", param: tightStart)
                ), !CFEqual(nudged, tightStart), !CFEqual(nudged, end) else { break }
                if let eIdx = endIdx, let nIdx = markerIndex(nudged, on: target, capabilities: capabilities), nIdx >= eIdx {
                    break
                }
                let gapRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, tightStart, nudged)
                let gapStr = (AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: gapRange) as? String) ?? ""
                if gapStr.trimmingCharacters(in: skipChars).isEmpty {
                    tightStart = nudged
                } else {
                    break
                }
            }
        }
        return AXTextMarkerRangeCreate(kCFAllocatorDefault, tightStart, end)
    }
}
