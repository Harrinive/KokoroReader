import Foundation
import ApplicationServices

/// One AX paragraph fragment captured during inline coalescing, retaining its marker range
/// and its starting UTF-16 offset inside the combined block text.
struct InlineBlockFragment<Marker: Equatable & Sendable>: Sendable {
    let startMarker: Marker
    let endMarker: Marker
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
    private static let horizontalWhitespace = CharacterSet(charactersIn: " \t\u{00A0}\u{2009}\u{200A}\u{202F}")
    private static let mathDistinctiveChars = CharacterSet(charactersIn: "=+-−×÷±<>≤≥≠≈≡∼∝→←↔↦∈∉⊂⊆∪∩⋅·∘⊗⊕⊤⊥†∞∂∇∑∏∫()[]{}^_/|∣%0123456789")

    /// Normalize a math expression for comparing a MathML copy (`AXDocumentMath`) against an
    /// adjacent visual HTML copy (`.katex-html`) in WebKit. Strips whitespace, zero-width spaces,
    /// invisible math operators (`U+2061...U+2064`), and folds math alphanumerics and minus signs.
    public static func normalizeMathForComparison(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            let v = scalar.value
            if v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF || v == 0xFFFC
                || (v >= 0x2061 && v <= 0x2064) {
                continue
            }
            if v == 0x2212 {
                out.append("-")
            } else if v == 0x2223 {
                out.append("|")
            } else if (v >= 0x1D400 && v <= 0x1D7FF) || v == 0x210E {
                out.append(String(scalar).precomposedStringWithCompatibilityMapping)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// True iff `followingText` begins with a WebKit visual-HTML duplicate (`.katex-html`) of
    /// the preceding `AXDocumentMath` (`mathMLText`). Safely returns `false` for pure native MathML
    /// followed by prose (e.g. `<math><mi>a</mi></math> and b`) where no visual duplicate exists.
    public static func isDuplicateVisualMathPrefix(mathMLText: String, followingText: String) -> Bool {
        // Strip leading line breaks (display math `.katex-html` starts with `\n`), then reject
        // horizontal leading whitespace (prose after pure MathML like `" and b"` starts with `" "`).
        var bodyStart = followingText.startIndex
        while bodyStart < followingText.endIndex
            && (followingText[bodyStart] == "\n" || followingText[bodyStart] == "\r") {
            bodyStart = followingText.index(after: bodyStart)
        }
        guard bodyStart < followingText.endIndex else { return false }
        if let firstScalar = followingText[bodyStart].unicodeScalars.first,
           horizontalWhitespace.contains(firstScalar) {
            return false
        }

        let normMath = normalizeMathForComparison(mathMLText)
        guard !normMath.isEmpty else { return false }
        let body = String(followingText[bodyStart...])
        let normAfter = normalizeMathForComparison(body)
        guard normAfter.count >= normMath.count else { return false }

        if normAfter.hasPrefix(normMath) {
            // For single-alphanumeric math (e.g. `a` or `Y`), require a non-alphanumeric boundary
            // right after the matched char in `body` so pure MathML `<a>` + `"and"` never false-matches.
            if normMath.count == 1,
               let sole = normMath.unicodeScalars.first,
               CharacterSet.alphanumerics.contains(sole) {
                var idx = body.startIndex
                // Skip any leading ignorable scalars (unlikely after checks above) and consume the 1 matched char
                while idx < body.endIndex {
                    let next = body.index(after: idx)
                    if !normalizeMathForComparison(String(body[idx..<next])).isEmpty {
                        idx = next
                        break
                    }
                    idx = next
                }
                if idx < body.endIndex,
                   let afterScalar = body[idx].unicodeScalars.first,
                   CharacterSet.alphanumerics.contains(afterScalar) {
                    return false
                }
            }
            return true
        }

        // KaTeX `.mfrac` / `.msubsup` CSS vlist tables can reorder denominator before numerator
        // (e.g. MathML `w_e = ln(1-p_e / p_e)` vs HTML `w_e = ln(p_e 1-p_e)`). Match by character
        // multiset when >= 3 chars and clearly math/vlist content.
        if normMath.count >= 3 {
            let afterPrefix = String(normAfter.prefix(normMath.count))
            if normMath.sorted() == afterPrefix.sorted() {
                let hasVlistLayout = body.contains("\n") || body.contains("\t") || body.contains("\u{200B}")
                let hasMathSymbol = normMath.unicodeScalars.contains { mathDistinctiveChars.contains($0) }
                if hasVlistLayout || hasMathSymbol {
                    return true
                }
            }
        }

        return false
    }

    /// Deduplicate WebKit/Safari/OpenResearch KaTeX copy-paste text where `.katex-mathml` tokens
    /// appear one-per-line immediately before the `.katex-html` copy (e.g. `(\nO\n(\nn\n2\n)\nO(n \n2\n )`).
    /// Used by non-AX fallbacks like `ClipboardAdapter`.
    public static func deduplicateCopiedKaTeXMath(_ text: String) -> String {
        guard text.contains("\n") else { return text }
        let normalizedNewlines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedNewlines.components(separatedBy: "\n")
        guard lines.count >= 3 else { return text }

        func isShortSingleTokenLine(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: spaceOrORC)
            guard !trimmed.isEmpty, trimmed.count <= 12 else { return false }
            return !trimmed.unicodeScalars.contains { CharacterSet.whitespaces.contains($0) }
        }

        var outputLines: [String] = []
        outputLines.reserveCapacity(lines.count)
        var i = 0
        var didDeduplicate = false

        while i < lines.count {
            if isShortSingleTokenLine(lines[i]) {
                let maxK = min(lines.count - 1, i + 64)
                var matchedEnd: Int? = nil
                var k = i + 1
                while k <= maxK {
                    let tokenCount = k - i
                    let mathCandidate = lines[i..<k].joined(separator: "\n")
                    let followWindow = max(24, tokenCount * 3)
                    let followEnd = min(lines.count, k + followWindow)
                    let followingCandidate = lines[k..<followEnd].joined(separator: "\n")

                    let allowSingleLine: Bool
                    if tokenCount == 1 {
                        let tok = lines[i].trimmingCharacters(in: spaceOrORC)
                        let prevLine = outputLines.last?.trimmingCharacters(in: .whitespaces) ?? ""
                        let prevHasTerminal = prevLine.last.map { ".!?".contains($0) } ?? false
                        allowSingleLine = tok.count == 1 && !prevHasTerminal
                    } else {
                        allowSingleLine = true
                    }

                    if allowSingleLine && isDuplicateVisualMathPrefix(
                        mathMLText: mathCandidate,
                        followingText: followingCandidate
                    ) {
                        matchedEnd = k
                        break
                    }

                    if k < lines.count && !isShortSingleTokenLine(lines[k]) {
                        break
                    }
                    k += 1
                }

                if let skipTo = matchedEnd {
                    didDeduplicate = true
                    // Rejoin the following visual `.katex-html` line seamlessly onto the preceding
                    // inline prose line (if it didn't end a paragraph) so `(\nO\n(\nn\n2\n)\nO(n `
                    // becomes `(O(n `.
                    if let prev = outputLines.last,
                       !prev.trimmingCharacters(in: .whitespaces).isEmpty,
                       !endsWithSentenceTerminal(prev) {
                        let needsSep = prev.last.map { !$0.isWhitespace && !"([{'\"".contains($0) } ?? false
                        outputLines[outputLines.count - 1] = prev + (needsSep ? " " : "") + lines[skipTo]
                        i = skipTo + 1
                    } else {
                        i = skipTo
                    }
                    continue
                }
            }

            outputLines.append(lines[i])
            i += 1
        }

        return didDeduplicate ? outputLines.joined(separator: "\n") : text
    }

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
    static func coalesceFollowingInlineFragments<B: TextMarkerBackend>(
        backend: B,
        initialStart: B.Marker,
        initialEnd: B.Marker,
        initialText: String,
        initialIsMath: Bool,
        originBlock: B.Element?,
        originAncestors: [AXNodeDescriptor],
        appInfo: CapturedAppInfo,
        settings: ReaderSettings,
        contentFilter: ContentFilter,
        maxFragments: Int,
        mathGraceFragments: Int,
        maxUTF16: Int,
        softFastStartUTF16: Int?,
        onConsumeRaw: ((String) -> Void)?
    ) -> (fragments: [InlineBlockFragment<B.Marker>], combinedText: String, endMarker: B.Marker, lastRawText: String) {
        let singleResult = (
            [InlineBlockFragment<B.Marker>(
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
        var rawEntries: [(start: B.Marker, end: B.Marker, piece: Piece)] = [
            (initialStart, initialEnd, Piece(text: initialText, isMath: initialIsMath, hadGapWhitespace: false))
        ]
        var curEnd = initialEnd
        var lastAppendedText = initialText
        var lastConsumedRawText = initialText
        var lastIsMath = initialIsMath
        var pendingGapWhitespace = false
        var justSkippedDuplicateMath = false
        var checkedNonDuplicateMathEl: B.Element? = nil
        var skippedDuplicateMathCount = 0
        var approxUTF16 = (initialText as NSString).length
        let maxIterations = maxFragments + mathGraceFragments + 24

        for _ in 0..<maxIterations {
            let step = TextMarkerOps.tryStepNextParagraph(from: curEnd, on: backend)
            guard let candEnd = step.nextMarker, candEnd != curEnd else { break }

            var stepHadGapWhitespace = false
            if curEnd != step.stepBase {
                if let gapStr = backend.string(from: curEnd, to: step.stepBase) {
                    if !justSkippedDuplicateMath && (gapStr.contains("\n") || gapStr.contains("\r")) { break }
                    if gapStr.unicodeScalars.contains(where: { CharacterSet.whitespaces.contains($0) }) {
                        stepHadGapWhitespace = true
                    }
                }
            }
            let wasAfterDuplicateMath = justSkippedDuplicateMath
            justSkippedDuplicateMath = false

            let rawCandText = backend.string(from: step.stepBase, to: candEnd) ?? ""
            let candStartsWithBreak = startsWithParagraphBreak(rawCandText)

            let probe = TextMarkerOps.probeMarker(in: backend, stepBase: step.stepBase, stepEnd: candEnd)
            let chain: [(element: B.Element, descriptor: AXNodeDescriptor)]
            if let node = backend.element(for: probe) {
                chain = backend.ancestorChain(for: node, maxDepth: 32)
            } else {
                chain = []
            }
            let descriptors = chain.map(\.descriptor)

            // In WebKit (OpenResearch, Safari, WKWebView), every leaf inside `AXDocumentMath`
            // begins with `\n` (`"\nO"`, `"\n("`, `"\nn"`, `"\n2"`, `"\n)"`). Only allow crossing
            // a leading `\n` when the candidate is an inline math node sharing `originBlock`.
            let isCandInlineMath = descriptors.contains(where: isInlineMathNode)
                && !descriptors.contains(where: isDisplayMathNode)
            if candStartsWithBreak && !isCandInlineMath {
                break
            }

            let decision = contentFilter.evaluate(
                text: rawCandText,
                ancestors: descriptors,
                originAncestors: originAncestors,
                appInfo: appInfo,
                settings: settings
            )
            if case .stop = decision {
                break
            }

            let candBlockIndices = candidateBlockIndices(in: descriptors)
            let sharesOriginBlock: Bool = {
                if candBlockIndices.contains(where: { chain[$0].element == originBlock }) {
                    return true
                }
                // Inline UI chrome (e.g. an inline `AXButton.file-chip` or `.sr-only` badge inside
                // a `<p>` or `<li>`) sits inside `originBlock` even though `enclosingBlockIndex`
                // stops at `AXButton`. Allow skipping it without fragmenting the surrounding sentence.
                if case .skip(let reason) = decision, reason != EmptyOrNoiseSkipRule.skipReason {
                    for entry in chain {
                        if entry.element == originBlock { return true }
                        if isHardContainerBoundary(entry.descriptor) { break }
                    }
                }
                return false
            }()
            guard sharesOriginBlock else {
                break
            }

            // If this inline `AXDocumentMath` is a WebKit KaTeX duplicate whose visual `.katex-html`
            // copy appears immediately after it, jump cleanly past the entire `<math>` element in
            // one step so the visual copy coalesces seamlessly into the enclosing prose block.
            if isCandInlineMath {
                let (skipRes, updatedChecked) = TextMarkerOps.skipDuplicateWebKitMathMLIfPresent(
                    in: chain,
                    backend: backend,
                    currentStepEnd: candEnd,
                    skipIfElementEquals: checkedNonDuplicateMathEl
                )
                checkedNonDuplicateMathEl = updatedChecked
                if let skip = skipRes {
                    curEnd = skip.mathEndMarker
                    justSkippedDuplicateMath = true
                    skippedDuplicateMathCount += 1
                    continue
                }
            }

            // For non-duplicate inline MathML tokens with a WebKit leading `\n` (e.g. pure MathML),
            // strip the synthetic leading line break so SentenceSegmenter keeps the formula inline.
            let candText: String
            if candStartsWithBreak && isCandInlineMath {
                candText = String(rawCandText.drop(while: { $0 == "\n" || $0 == "\r" }))
            } else {
                candText = rawCandText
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
                    if endsWithParagraphBreak(rawCandText) {
                        return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
                    }
                    continue
                }
                // Non-empty math operator or inline punctuation (e.g. `=`, `+`, `−`, `,`, `)`)
                // inside the same enclosing block: keep it so equations stay intact.

            case .skip:
                // Inline UI chrome (e.g. AXButton / .sr-only) inside the same block: skip text and advance.
                curEnd = candEnd
                if endsWithParagraphBreak(rawCandText) {
                    return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
                }
                continue

            case .read:
                break
            }

            let candIsMath = isMathFragment(text: candText, ancestors: descriptors)

            if let softLimit = softFastStartUTF16,
               approxUTF16 >= softLimit,
               !wasAfterDuplicateMath,
               isCleanFastStartBoundary(
                   prevText: lastAppendedText,
                   prevIsMath: lastIsMath,
                   nextText: candText,
                   nextIsMath: candIsMath
               ) {
                break
            }

            if rawEntries.count >= maxFragments || approxUTF16 >= maxUTF16 {
                let finishingMathRun = (lastIsMath && candIsMath || wasAfterDuplicateMath)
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

            if endsWithParagraphBreak(rawCandText) {
                break
            }
        }

        if rawEntries.count == 1 && skippedDuplicateMathCount == 0 {
            return (singleResult.0, singleResult.1, curEnd, lastConsumedRawText)
        }
        return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
    }

    private static func finalizeCoalesced<Marker: Equatable & Sendable>(
        _ rawEntries: [(start: Marker, end: Marker, piece: Piece)],
        endMarker: Marker,
        lastRawText: String
    ) -> (fragments: [InlineBlockFragment<Marker>], combinedText: String, endMarker: Marker, lastRawText: String) {
        let joined = join(rawEntries.map(\.piece))
        var fragments: [InlineBlockFragment<Marker>] = []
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
