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
    static func markerIndex<B: TextMarkerBackend>(
        _ marker: B.Marker,
        on backend: B
    ) -> Int? {
        guard backend.capabilities.supportsIndexForMarker else { return nil }
        return backend.markerIndex(marker)
    }

    /// True iff `candidate` represents a document position strictly after `baseline`.
    /// Uses global `AXIndexForTextMarker` on Gecko and `AXTextMarkerRangeForUnorderedTextMarkers`
    /// on Chromium/WebKit when available.
    static func isMarkerStrictlyAfter<B: TextMarkerBackend>(
        _ candidate: B.Marker,
        _ baseline: B.Marker,
        on backend: B,
        baselineIndex: Int? = nil
    ) -> Bool {
        if candidate == baseline { return false }
        if backend.capabilities.supportsIndexForMarker,
           let bIdx = baselineIndex ?? markerIndex(baseline, on: backend),
           let cIdx = markerIndex(candidate, on: backend) {
            return cIdx > bIdx
        }
        if backend.capabilities.supportsUnorderedRange,
           let ordered = backend.orderedRange(of: baseline, and: candidate) {
            return ordered.start == baseline && ordered.end != baseline
        }
        return true
    }

    /// True iff `candidate` is at or before `limit` in document order.
    static func isMarkerAtOrBefore<B: TextMarkerBackend>(
        _ candidate: B.Marker,
        _ limit: B.Marker,
        on backend: B,
        limitIndex: Int? = nil
    ) -> Bool {
        if candidate == limit { return true }
        if backend.capabilities.supportsIndexForMarker,
           let lIdx = limitIndex ?? markerIndex(limit, on: backend),
           let cIdx = markerIndex(candidate, on: backend) {
            return cIdx <= lIdx
        }
        if backend.capabilities.supportsUnorderedRange,
           let ordered = backend.orderedRange(of: candidate, and: limit) {
            return ordered.start == candidate
        }
        return false
    }

    static func tryStepNextParagraph<B: TextMarkerBackend>(
        from startMarker: B.Marker,
        on backend: B
    ) -> (stepBase: B.Marker, nextMarker: B.Marker?, nudges: Int, nextParaErr: AXError, nextCharErr: AXError) {
        if backend.capabilities.preferParagraphRange {
            return tryStepNextParagraphViaRange(from: startMarker, on: backend)
        }

        var stepBase = startMarker
        var (nextParaErr, nextMarker) = backend.nextParagraphEnd(from: stepBase)
        if nextParaErr == .attributeUnsupported || nextParaErr == .parameterizedAttributeUnsupported,
           backend.capabilities.supportsParagraphRange {
            return tryStepNextParagraphViaRange(from: startMarker, on: backend)
        }

        var nextCharErr: AXError = .success
        var nudges = 0

        while (nextMarker == nil || nextMarker == startMarker || nextMarker == stepBase) && nudges < 8 {
            let (ce, nudgedOpt) = backend.nextChar(from: stepBase)
            nextCharErr = ce
            guard let nudged = nudgedOpt, nudged != stepBase else {
                break
            }
            stepBase = nudged
            nudges += 1
            let (pe, rawP) = backend.nextParagraphEnd(from: stepBase)
            nextParaErr = pe
            nextMarker = rawP
        }
        return (stepBase, nextMarker, nudges, nextParaErr, nextCharErr)
    }

    /// Range-based paragraph stepping for Gecko (Zotero, Firefox), which omits
    /// `AXNextParagraphEndTextMarkerForTextMarker` and exposes `AXParagraphTextMarkerRangeForTextMarker`.
    /// Preserves 1-character inline math tokens (`0`, `-`, `π`, `→`) and checks strict monotonic progress
    /// via `AXIndexForTextMarker` so document end never loops.
    private static func tryStepNextParagraphViaRange<B: TextMarkerBackend>(
        from startMarker: B.Marker,
        on backend: B
    ) -> (stepBase: B.Marker, nextMarker: B.Marker?, nudges: Int, nextParaErr: AXError, nextCharErr: AXError) {
        let startIdx = markerIndex(startMarker, on: backend)

        var (paraErr, prOpt) = backend.paragraphRange(for: startMarker)
        if let pr = prOpt,
           isMarkerStrictlyAfter(pr.end, startMarker, on: backend, baselineIndex: startIdx) {
            return (startMarker, pr.end, 0, paraErr, .success)
        }

        var cur = startMarker
        var nextCharErr: AXError = .success
        var nudges = 0
        while nudges < 8 {
            let (ce, nudgedOpt) = backend.nextChar(from: cur)
            nextCharErr = ce
            guard let nudged = nudgedOpt, nudged != cur else {
                break
            }
            cur = nudged
            nudges += 1

            let (pe, rawP) = backend.paragraphRange(for: cur)
            paraErr = pe
            if let pr = rawP,
               isMarkerStrictlyAfter(pr.end, startMarker, on: backend, baselineIndex: startIdx) {
                let gapStr = backend.string(from: startMarker, to: cur) ?? ""
                let gapHasContent = !gapStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let chosenBase = gapHasContent ? startMarker : cur
                return (chosenBase, pr.end, nudges, paraErr, nextCharErr)
            }
        }

        if isMarkerStrictlyAfter(cur, startMarker, on: backend, baselineIndex: startIdx) {
            return (startMarker, cur, nudges, paraErr, nextCharErr)
        }
        return (cur, nil, nudges, paraErr, nextCharErr)
    }

    /// Advance by one word from `cur`, supporting both WebKit/Chromium (`AXNextWordEndTextMarkerForTextMarker`)
    /// and Gecko (`AXRightWordTextMarkerRangeForTextMarker` with boundary 1-char nudge).
    static func nextWordStep<B: TextMarkerBackend>(
        from cur: B.Marker,
        on backend: B
    ) -> (start: B.Marker, end: B.Marker)? {
        if backend.capabilities.preferRightWordRange {
            return nextWordStepViaRightRange(from: cur, on: backend)
        }
        let (err, nextOpt) = backend.nextWordEnd(from: cur)
        if let nextM = nextOpt, nextM != cur {
            return (cur, nextM)
        }
        if (err == .attributeUnsupported || err == .parameterizedAttributeUnsupported),
           backend.capabilities.supportsRightWordRange {
            return nextWordStepViaRightRange(from: cur, on: backend)
        }
        return nil
    }

    private static func nextWordStepViaRightRange<B: TextMarkerBackend>(
        from cur: B.Marker,
        on backend: B
    ) -> (start: B.Marker, end: B.Marker)? {
        let curIdx = markerIndex(cur, on: backend)

        func clampedRange(_ range: (start: B.Marker, end: B.Marker)) -> (B.Marker, B.Marker)? {
            guard isMarkerStrictlyAfter(range.end, cur, on: backend, baselineIndex: curIdx) else {
                return nil
            }
            if let cIdx = curIdx,
               let sIdx = markerIndex(range.start, on: backend),
               sIdx < cIdx {
                return (cur, range.end)
            }
            return (range.start, range.end)
        }

        if let r = backend.rightWordRange(for: cur), let pair = clampedRange(r) {
            return pair
        }

        // At word/block boundaries Gecko returns an empty `[cur, cur]` range; nudge 1 char inside the word.
        var nudged = cur
        for _ in 0..<3 {
            guard let nm = backend.nextChar(from: nudged).1, nm != nudged else {
                return nil
            }
            nudged = nm
            if let r = backend.rightWordRange(for: nudged), let pair = clampedRange(r) {
                return pair
            }
            if isMarkerStrictlyAfter(nudged, cur, on: backend, baselineIndex: curIdx) {
                return (cur, nudged)
            }
        }
        return nil
    }

    /// Result of skipping a WebKit KaTeX duplicate `AXDocumentMath` block whose visual
    /// `.katex-html` copy appears immediately afterward in the `AXTextMarker` stream.
    struct DuplicateMathSkipResult<Marker: Equatable> {
        /// Marker positioned immediately before the following non-empty `.katex-html` step.
        let mathEndMarker: Marker
        /// Start/end markers and raw text of that immediately following visual step.
        let nextStepBase: Marker
        let nextStepEnd: Marker
        let nextStepText: String
    }

    /// Detect and skip a WebKit duplicate `AXDocumentMath` element (`.katex-mathml`) when its
    /// visual `.katex-html` copy immediately follows in the `AXTextMarker` stream.
    /// Returns `nil` for Gecko, Chromium (where `aria-hidden` `.katex-html` is omitted), and
    /// pure native MathML (where no duplicate visual copy follows).
    static func skipDuplicateWebKitMathMLIfPresent<B: TextMarkerBackend>(
        in chain: [(element: B.Element, descriptor: AXNodeDescriptor)],
        backend: B,
        currentStepEnd: B.Marker? = nil,
        skipIfElementEquals alreadyChecked: B.Element? = nil
    ) -> (result: DuplicateMathSkipResult<B.Marker>?, checkedMathElement: B.Element?) {
        guard !backend.capabilities.isGeckoStyle,
              let mathEntry = chain.first(where: { $0.descriptor.subrole == "AXDocumentMath" }) else {
            return (nil, alreadyChecked)
        }
        let mathEl = mathEntry.element
        if let prev = alreadyChecked, mathEl == prev {
            return (nil, alreadyChecked)
        }

        guard let mathRange = backend.markerRange(for: mathEl) else {
            return (nil, mathEl)
        }

        let mathEnd = mathRange.end
        if let curEnd = currentStepEnd,
           mathEnd != curEnd,
           !isMarkerStrictlyAfter(mathEnd, curEnd, on: backend) {
            // Never jump backward past `currentStepEnd`.
            return (nil, mathEl)
        }

        guard let mathText = backend.string(from: mathRange.start, to: mathEnd),
              !mathText.isEmpty else {
            return (nil, mathEl)
        }

        // Peek up to 3 paragraph steps past `mathEnd` to cross any zero-length boundary marker
        // separating `</math>` from `.katex-html`.
        var peekCur = mathEnd
        for _ in 0..<3 {
            let step = tryStepNextParagraph(from: peekCur, on: backend)
            guard let nextM = step.nextMarker, nextM != peekCur else {
                return (nil, mathEl)
            }
            let txt = backend.string(from: step.stepBase, to: nextM) ?? ""
            if txt.isEmpty {
                peekCur = nextM
                continue
            }
            if InlineBlockCoalescer.isDuplicateVisualMathPrefix(mathMLText: mathText, followingText: txt) {
                return (
                    DuplicateMathSkipResult(
                        mathEndMarker: peekCur,
                        nextStepBase: step.stepBase,
                        nextStepEnd: nextM,
                        nextStepText: txt
                    ),
                    nil
                )
            }
            return (nil, mathEl)
        }
        return (nil, mathEl)
    }

    /// Probe the DOM node at the first real word strictly inside `stepBase..<stepEnd`,
    /// avoiding stray leading whitespace/newlines without stepping past `stepEnd` on 1-char math tokens.
    static func probeMarker<B: TextMarkerBackend>(
        in backend: B,
        stepBase: B.Marker,
        stepEnd: B.Marker
    ) -> B.Marker {
        let capabilities = backend.capabilities
        let endIdx = capabilities.isGeckoStyle ? markerIndex(stepEnd, on: backend) : nil
        var m = stepBase
        for _ in 0..<4 {
            if m == stepEnd { break }
            if let eIdx = endIdx, let mIdx = markerIndex(m, on: backend), mIdx >= eIdx {
                break
            }
            guard let (wordStart, nextWM) = nextWordStep(from: m, on: backend),
                  nextWM != m else {
                break
            }
            let clampedEnd: B.Marker
            if let eIdx = endIdx,
               let nIdx = markerIndex(nextWM, on: backend),
               nIdx > eIdx {
                clampedEnd = stepEnd
            } else if !capabilities.isGeckoStyle,
                      capabilities.supportsUnorderedRange,
                      !isMarkerAtOrBefore(nextWM, stepEnd, on: backend) {
                clampedEnd = stepEnd
            } else {
                clampedEnd = nextWM
            }
            if let ws = backend.string(from: wordStart, to: clampedEnd),
               ws.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                if let stepM = backend.nextChar(from: wordStart).1 {
                    if capabilities.isGeckoStyle {
                        // In Gecko, `AXUIElementForTextMarker` at a left boundary points to the previous node,
                        // whereas 1 char forward resolves to the current node even for 1-char tokens (`stepM == stepEnd`).
                        if isMarkerAtOrBefore(stepM, stepEnd, on: backend, limitIndex: endIdx) {
                            return stepM
                        }
                    } else if stepM != stepEnd {
                        // Stepping 1 char inside multi-char spans avoids WebKit boundary markers
                        // (e.g. right after `</math>`) returning the preceding `AXMath*` node even when
                        // the first word is 1 char long (`O` in `O(n^2) per measurement`).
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
            if clampedEnd == stepEnd { break }
            m = clampedEnd
        }
        if let stepM = backend.nextChar(from: stepBase).1 {
            if capabilities.isGeckoStyle {
                if isMarkerAtOrBefore(stepM, stepEnd, on: backend, limitIndex: endIdx) {
                    return stepM
                }
            } else if stepM != stepEnd {
                return stepM
            }
        }
        return capabilities.isGeckoStyle ? stepEnd : stepBase
    }

    static func tightenedMarkerRange<B: TextMarkerBackend>(
        backend: B,
        start: B.Marker,
        end: B.Marker,
        piece: String,
        skipChars: CharacterSet
    ) -> (start: B.Marker, end: B.Marker) {
        let endIdx = markerIndex(end, on: backend)
        var tightStart = start
        if let firstScalar = piece.unicodeScalars.first, skipChars.contains(firstScalar) {
            for _ in 0..<4 {
                guard let nudged = backend.nextChar(from: tightStart).1,
                      nudged != tightStart,
                      nudged != end else { break }
                if let eIdx = endIdx, let nIdx = markerIndex(nudged, on: backend), nIdx >= eIdx {
                    break
                }
                let gapStr = backend.string(from: tightStart, to: nudged) ?? ""
                if gapStr.trimmingCharacters(in: skipChars).isEmpty {
                    tightStart = nudged
                } else {
                    break
                }
            }
        }
        return (tightStart, end)
    }
}
