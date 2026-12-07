import Foundation
import ApplicationServices

/// One AX paragraph fragment captured during inline coalescing, retaining its marker range
/// and its starting UTF-16 offset inside the combined block text.
struct InlineBlockFragment: @unchecked Sendable {
    let startMarker: AXTextMarker
    let endMarker: AXTextMarker
    let rawText: String
    let utf16Offset: Int
    let isMath: Bool
}

/// Pure-Swift helpers for deciding when consecutive AX paragraph steps belong to the same
/// inline prose container (e.g. a `<p>` split by Chromium at inline `<code>`, `<strong>`,
/// or KaTeX/MathML `<mi>`/`<mo>` elements) and joining them without dropping operators or spaces.
public enum InlineBlockCoalescer {
    public struct Piece: Equatable, Sendable {
        public let text: String
        public let isMath: Bool
        public let hadGapWhitespace: Bool

        public init(text: String, isMath: Bool = false, hadGapWhitespace: Bool = false) {
            self.text = text
            self.isMath = isMath
            self.hadGapWhitespace = hadGapWhitespace
        }
    }

    private static let inlineStyleSubroles: Set<String> = [
        "AXCodeStyleGroup",
        "AXStrongStyleGroup",
        "AXEmphasisStyleGroup",
        "AXSubscriptStyleGroup",
        "AXSuperscriptStyleGroup",
        "AXDeleteStyleGroup",
        "AXInsertStyleGroup",
        "AXMarkStyleGroup",
        "AXCiteStyleGroup",
        "AXQuoteStyleGroup",
        "AXTimeGroup"
    ]

    private static let inlineMathClasses: Set<String> = [
        "katex",
        "katex-mathml",
        "katex-html",
        "math-inline",
        "inline-math",
        "mjx-container",
        "mjx-assistive-mml",
        "mjx-math",
        "mjx-chtml",
        "mjx-svg"
    ]

    private static let displayMathClasses: Set<String> = [
        "katex-display",
        "math-display",
        "display-math",
        "mathjax_display",
        "mjx-display",
        "block-math"
    ]

    private static let hardBoundaryRoles: Set<String> = [
        "AXWebArea",
        "AXWindow",
        "AXApplication",
        "AXScrollArea",
        "AXSplitGroup",
        "AXTable",
        "AXRow",
        "AXList",
        "AXOutline",
        "AXTabGroup",
        "AXToolbar",
        "AXMenu",
        "AXMenuBar"
    ]

    private static let hardBoundarySubroles: Set<String> = [
        "AXDocumentArticle",
        "AXLandmarkMain",
        "AXLandmarkNavigation",
        "AXLandmarkComplementary",
        "AXLandmarkBanner",
        "AXLandmarkContentInfo",
        "AXLandmarkRegion",
        "AXApplicationGroup"
    ]

    private static let explicitBlockRoles: Set<String> = [
        "AXHeading",
        "AXCell",
        "AXListMarker"
    ]

    private static let standaloneMathOperators: Set<String> = [
        "=", "+", "−", "×", "÷", "±", "∓", "<", ">", "≤", "≥", "≠", "≈", "≡", "∼", "∝",
        "→", "←", "↔", "↦", "∈", "∉", "⊂", "⊆", "∪", "∩", "⋅", "·", "∘", "⊗", "⊕",
        "⊤", "⊥", "†", "∞", "∂", "∇", "∑", "∏", "∫"
    ]

    private static let attachingLeadingPunct = CharacterSet(charactersIn: ".,;:!?)]}’'")
    private static let openingTrailingPunct = CharacterSet(charactersIn: "([{‘")
    private static let spaceOrORC = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}"))

    public static func isDisplayMathNode(_ node: AXNodeDescriptor) -> Bool {
        let classes = node.domClasses.map { $0.lowercased() }
        if classes.contains(where: { displayMathClasses.contains($0) }) {
            return true
        }
        if classes.contains("display") && (classes.contains("katex") || classes.contains("mjx-container")) {
            return true
        }
        return false
    }

    public static func isInlineMathNode(_ node: AXNodeDescriptor) -> Bool {
        if isDisplayMathNode(node) { return false }
        if node.subrole == "AXDocumentMath" || node.subrole.hasPrefix("AXMath") {
            return true
        }
        if node.role == "AXGroup" {
            return node.domClasses.contains { inlineMathClasses.contains($0.lowercased()) }
        }
        return false
    }

    public static func isInlineNode(_ node: AXNodeDescriptor) -> Bool {
        if node.role == "AXStaticText" || node.role == "AXLink" {
            return true
        }
        if inlineStyleSubroles.contains(node.subrole) {
            return true
        }
        return isInlineMathNode(node)
    }

    public static func isHardContainerBoundary(_ node: AXNodeDescriptor) -> Bool {
        if hardBoundaryRoles.contains(node.role) || hardBoundarySubroles.contains(node.subrole) {
            return true
        }
        for cls in node.domClasses {
            let lower = cls.lowercased()
            if lower == "flex-col" || lower == "flex-column" || lower == "grid"
                || lower.hasPrefix("gap-y-") || lower.hasPrefix("space-y-") {
                return true
            }
        }
        return false
    }

    /// Returns the index in `descriptors` (leaf-to-root) of the nearest valid block container
    /// (e.g. `<p>`, `<li>`, `AXHeading`, `AXCell`, or `.katex-display`), or `nil` if the node sits
    /// directly inside a root/layout container where siblings must not be merged.
    public static func enclosingBlockIndex(in descriptors: [AXNodeDescriptor]) -> Int? {
        guard !descriptors.isEmpty else { return nil }

        var idx = 0
        while idx < descriptors.count && isInlineNode(descriptors[idx]) {
            idx += 1
        }
        guard idx < descriptors.count else { return nil }

        // MathML trees often insert bare generic AXGroup nodes (e.g. `<semantics>`) between `<mrow>`
        // and the outer `<math>` / `.katex` wrapper. Skip past the outermost inline-math wrapper so
        // inline math shares the enclosing `<p>` while stopping cleanly at display math (`.katex-display`).
        var outermostMathIdx: Int? = nil
        var scan = idx
        while scan < descriptors.count {
            let d = descriptors[scan]
            if isDisplayMathNode(d) || explicitBlockRoles.contains(d.role) || d.subrole == "AXPreformatted" || isHardContainerBoundary(d) {
                break
            }
            if isInlineMathNode(d) {
                outermostMathIdx = scan
            }
            scan += 1
        }
        if let mathEnd = outermostMathIdx {
            idx = mathEnd + 1
            while idx < descriptors.count && isInlineNode(descriptors[idx]) {
                idx += 1
            }
        }

        guard idx < descriptors.count else { return nil }
        return isHardContainerBoundary(descriptors[idx]) ? nil : idx
    }

    /// Candidate enclosing-block indices for a fragment in `descriptors` (leaf-to-root).
    /// Always starts with `enclosingBlockIndex(in:)`; when the fragment is inside MathML
    /// (`AXDocumentMath` / `AXMath*`) on an engine that omits `AXDOMClassList` (such as Gecko/Zotero,
    /// where `<span class="katex-mathml">` and `<span class="katex">` appear as bare `AXGroup`s),
    /// also includes up to 3 enclosing bare `AXGroup` ancestors before any hard boundary so the
    /// fragment matches its caller's `<p>` or `<li>` `originBlock` without merging display math siblings.
    public static func candidateBlockIndices(in descriptors: [AXNodeDescriptor]) -> [Int] {
        guard let primary = enclosingBlockIndex(in: descriptors) else { return [] }
        var indices = [primary]

        let hasInlineMath = descriptors.prefix(primary).contains(where: isInlineMathNode)
            && !descriptors.contains(where: isDisplayMathNode)
        guard hasInlineMath else { return indices }

        var k = primary
        for _ in 0..<3 {
            let current = descriptors[k]
            guard current.role == "AXGroup",
                  current.subrole.isEmpty || current.subrole == "AXUnknown",
                  current.domClasses.isEmpty,
                  !isHardContainerBoundary(current) else {
                break
            }
            let next = k + 1
            guard next < descriptors.count else { break }
            let nextDesc = descriptors[next]
            if isHardContainerBoundary(nextDesc) || isDisplayMathNode(nextDesc) || nextDesc.subrole == "AXPreformatted" {
                break
            }
            indices.append(next)
            k = next
        }
        return indices
    }

    public static func isMathFragment(text: String, ancestors: [AXNodeDescriptor]) -> Bool {
        if ancestors.contains(where: { isInlineMathNode($0) || isDisplayMathNode($0) }) {
            return true
        }
        let trimmed = text.trimmingCharacters(in: spaceOrORC)
        guard !trimmed.isEmpty else { return false }
        if standaloneMathOperators.contains(trimmed) {
            return true
        }
        return trimmed.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (v >= 0x1D400 && v <= 0x1D7FF)
                || v == 0x210E
                || v == 0x210F
                || (v >= 0x2200 && v <= 0x22FF)
        }
    }

    public static func endsWithParagraphBreak(_ text: String) -> Bool {
        for scalar in text.unicodeScalars.reversed() {
            if scalar == "\n" || scalar == "\r" {
                return true
            }
            if scalar == " " || scalar == "\t" || scalar == "\u{00A0}" || scalar == "\u{FFFC}" || scalar == "\u{200B}" {
                continue
            }
            return false
        }
        return false
    }

    public static func startsWithParagraphBreak(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                return true
            }
            if scalar == " " || scalar == "\t" || scalar == "\u{00A0}" || scalar == "\u{FFFC}" || scalar == "\u{200B}" {
                continue
            }
            return false
        }
        return false
    }

    public static func endsWithSentenceTerminal(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: spaceOrORC)
        guard let last = trimmed.last else { return false }
        return ".!?".contains(last)
    }

    public static func isCleanFastStartBoundary(
        prevText: String,
        prevIsMath: Bool,
        nextText: String,
        nextIsMath: Bool
    ) -> Bool {
        // Never slice mid-equation
        if prevIsMath && nextIsMath {
            return false
        }
        let prevTrimmed = prevText.trimmingCharacters(in: spaceOrORC)
        if let last = prevTrimmed.last, ".,;:!?—)".contains(last) {
            return true
        }
        if prevIsMath && !nextIsMath {
            let nextTrimmed = nextText.trimmingCharacters(in: spaceOrORC)
            if let first = nextTrimmed.first, "([,:;—".contains(first) {
                return true
            }
        }
        return false
    }

    /// Join inline fragments into a single display string while preserving exact per-fragment UTF-16 offsets
    /// and inserting single-space separators around math tokens so TTS reads `L = L a + D T L s D` clearly.
    public static func join(_ pieces: [Piece]) -> (combined: String, offsets: [Int]) {
        var combined = ""
        var offsets: [Int] = []
        offsets.reserveCapacity(pieces.count)
        var utf16Len = 0
        var prevIsMath = false

        for piece in pieces {
            let needsSpace: Bool
            if utf16Len == 0 || piece.text.isEmpty {
                needsSpace = false
            } else if let lastScalar = combined.unicodeScalars.last,
                      let firstScalar = piece.text.unicodeScalars.first {
                if spaceOrORC.contains(lastScalar) || spaceOrORC.contains(firstScalar) {
                    needsSpace = false
                } else if attachingLeadingPunct.contains(firstScalar) {
                    needsSpace = false
                } else if firstScalar == "-" && !piece.isMath {
                    // Attach prose suffixes like `𝑁` + `-cell` -> `𝑁-cell`
                    needsSpace = false
                } else if openingTrailingPunct.contains(lastScalar) {
                    needsSpace = false
                } else if lastScalar == "-" && !prevIsMath {
                    needsSpace = false
                } else if lastScalar == "." && CharacterSet.decimalDigits.contains(firstScalar) {
                    // Keep decimals like `2` + `.` + `5` -> `2.5`
                    needsSpace = false
                } else {
                    needsSpace = piece.hadGapWhitespace || prevIsMath || piece.isMath
                }
            } else {
                needsSpace = false
            }

            if needsSpace {
                combined.append(" ")
                utf16Len += 1
            }
            offsets.append(utf16Len)
            combined.append(piece.text)
            utf16Len += (piece.text as NSString).length
            prevIsMath = piece.isMath
        }

        return (combined, offsets)
    }

    /// Merge consecutive AX paragraph steps that share the same enclosing block element (`originBlock`,
    /// e.g. a `<p>` split at inline `<code>`, `<strong>`, or KaTeX/MathML `<mi>`/`<mo>` nodes).
    /// Leaves `endMarker` immediately before any differing block or `.stop` node so the caller
    /// handles the next block cleanly without dropping or duplicating text.
    static func coalesceFollowingInlineFragments(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard,
        initialStart: AXTextMarker,
        initialEnd: AXTextMarker,
        initialText: String,
        initialIsMath: Bool,
        originBlock: AXUIElement?,
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings,
        contentFilter: ContentFilter,
        maxFragments: Int,
        mathGraceFragments: Int,
        maxUTF16: Int,
        softFastStartUTF16: Int?,
        onConsumeRaw: ((String) -> Void)?
    ) -> (fragments: [InlineBlockFragment], combinedText: String, endMarker: AXTextMarker, lastRawText: String) {
        let singleResult = (
            [InlineBlockFragment(
                startMarker: initialStart,
                endMarker: initialEnd,
                rawText: initialText,
                utf16Offset: 0,
                isMath: initialIsMath
            )],
            initialText,
            initialEnd,
            initialText
        )

        guard let originBlock = originBlock,
              !endsWithParagraphBreak(initialText) else {
            return singleResult
        }

        let skipChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}"))
        var rawEntries: [(start: AXTextMarker, end: AXTextMarker, piece: Piece)] = [
            (initialStart, initialEnd, Piece(text: initialText, isMath: initialIsMath, hadGapWhitespace: false))
        ]
        var curEnd = initialEnd
        var lastAppendedText = initialText
        var lastConsumedRawText = initialText
        var lastIsMath = initialIsMath
        var pendingGapWhitespace = false
        var approxUTF16 = (initialText as NSString).length
        let maxIterations = maxFragments + mathGraceFragments + 16

        for _ in 0..<maxIterations {
            let step = TextMarkerOps.tryStepNextParagraph(from: curEnd, on: target, capabilities: capabilities)
            guard let candEnd = step.nextMarker, !CFEqual(candEnd, curEnd) else { break }

            var stepHadGapWhitespace = false
            if !CFEqual(curEnd, step.stepBase) {
                let gapRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, curEnd, step.stepBase)
                if let gapStr = AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: gapRange) as? String {
                    if gapStr.contains("\n") || gapStr.contains("\r") { break }
                    if gapStr.unicodeScalars.contains(where: { CharacterSet.whitespaces.contains($0) }) {
                        stepHadGapWhitespace = true
                    }
                }
            }

            let candRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, step.stepBase, candEnd)
            let candText = (AXHelpers.copyParamAttr(target, "AXStringForTextMarkerRange", param: candRange) as? String) ?? ""
            if startsWithParagraphBreak(candText) { break }

            let probe = TextMarkerOps.probeMarker(in: target, stepBase: step.stepBase, stepEnd: candEnd, capabilities: capabilities)
            let chain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
            if let node = AXHelpers.asElement(
                AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: probe)
            ) {
                chain = AXHelpers.ancestorChain(for: node, maxDepth: 32)
            } else {
                chain = []
            }
            let descriptors = chain.map(\.descriptor)

            let decision = contentFilter.evaluate(
                text: candText,
                ancestors: descriptors,
                originAncestors: originAncestors,
                appInfo: appInfo,
                settings: settings
            )
            if case .stop = decision {
                break
            }

            let candBlockIndices = candidateBlockIndices(in: descriptors)
            guard candBlockIndices.contains(where: { CFEqual(chain[$0].element, originBlock) }) else {
                break
            }

            switch decision {
            case .stop:
                break

            case .skip(let reason) where reason == EmptyOrNoiseSkipRule.skipReason:
                let trimmed = candText.trimmingCharacters(in: skipChars)
                if trimmed.isEmpty {
                    curEnd = candEnd
                    if candText.unicodeScalars.contains(where: { CharacterSet.whitespaces.contains($0) }) {
                        pendingGapWhitespace = true
                    }
                    if endsWithParagraphBreak(candText) {
                        return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
                    }
                    continue
                }
                // Non-empty math operator or inline punctuation (e.g. `=`, `+`, `−`, `,`, `)`)
                // inside the same enclosing block: keep it so equations stay intact.

            case .skip:
                // Inline UI chrome (e.g. AXButton / .sr-only) inside the same block: skip text and advance.
                curEnd = candEnd
                if endsWithParagraphBreak(candText) {
                    return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
                }
                continue

            case .read:
                break
            }

            let candIsMath = isMathFragment(text: candText, ancestors: descriptors)

            if let softLimit = softFastStartUTF16,
               approxUTF16 >= softLimit,
               isCleanFastStartBoundary(
                   prevText: lastAppendedText,
                   prevIsMath: lastIsMath,
                   nextText: candText,
                   nextIsMath: candIsMath
               ) {
                break
            }

            if rawEntries.count >= maxFragments || approxUTF16 >= maxUTF16 {
                let finishingMathRun = lastIsMath && candIsMath
                    && rawEntries.count < (maxFragments + mathGraceFragments)
                    && approxUTF16 < (maxUTF16 + 200)
                if !finishingMathRun {
                    break
                }
            }

            let hadGap = pendingGapWhitespace || stepHadGapWhitespace
            rawEntries.append((
                step.stepBase,
                candEnd,
                Piece(text: candText, isMath: candIsMath, hadGapWhitespace: hadGap)
            ))
            curEnd = candEnd
            pendingGapWhitespace = false
            lastAppendedText = candText
            lastConsumedRawText = candText
            lastIsMath = candIsMath
            approxUTF16 += (candText as NSString).length + (hadGap || candIsMath ? 1 : 0)
            onConsumeRaw?(candText)

            if endsWithParagraphBreak(candText) {
                break
            }
        }

        if rawEntries.count == 1 {
            return (singleResult.0, singleResult.1, curEnd, lastConsumedRawText)
        }
        return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
    }

    private static func finalizeCoalesced(
        _ rawEntries: [(start: AXTextMarker, end: AXTextMarker, piece: Piece)],
        endMarker: AXTextMarker,
        lastRawText: String
    ) -> (fragments: [InlineBlockFragment], combinedText: String, endMarker: AXTextMarker, lastRawText: String) {
        let joined = join(rawEntries.map(\.piece))
        var fragments: [InlineBlockFragment] = []
        fragments.reserveCapacity(rawEntries.count)
        for (idx, entry) in rawEntries.enumerated() {
            fragments.append(InlineBlockFragment(
                startMarker: entry.start,
                endMarker: entry.end,
                rawText: entry.piece.text,
                utf16Offset: joined.offsets[idx],
                isMath: entry.piece.isMath
            ))
        }
        return (fragments, joined.combined, endMarker, lastRawText)
    }
}
