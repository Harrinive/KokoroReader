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

/// One AX paragraph fragment captured during inline coalescing, retaining its marker range
/// and its starting UTF-16 offset inside the combined block text.
struct InlineBlockFragment: @unchecked Sendable {
    let startMarker: AXTextMarker
    let endMarker: AXTextMarker
    let rawText: String
    let utf16Offset: Int
    let isMath: Bool
}

/// Parameterized `AXTextMarker` capabilities advertised by a target `AXUIElement`.
/// WebKit/Chromium expose `AXNextParagraphEndTextMarkerForTextMarker` and
/// `AXNextWordEndTextMarkerForTextMarker`; Gecko (Zotero, Firefox) omits both and instead
/// exposes range-based `AXParagraphTextMarkerRangeForTextMarker` and
/// `AXRightWordTextMarkerRangeForTextMarker` plus `AXIndexForTextMarker`.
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
        self.supportsIndexForMarker = names.contains("AXIndexForTextMarker")
        self.supportsUnorderedRange = names.contains("AXTextMarkerRangeForUnorderedTextMarkers")
        self.supportsBoundsForRange = names.contains("AXBoundsForTextMarkerRange")
        self.supportsStringForRange = names.contains("AXStringForTextMarkerRange")
    }

    public static func detect(for element: AXUIElement) -> TextMarkerCapabilities {
        TextMarkerCapabilities(parameterizedAttributes: AXHelpers.parameterizedAttributeNames(for: element))
    }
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

/// Live `TextAnchor` backed by macOS `AXTextMarkerRange`s (Safari, Chrome, Arc, VS Code / Electron, Zotero / Firefox).
/// Queries `AXBoundsForTextMarkerRange` dynamically so scroll/resize updates stay accurate.
final class TextMarkerAnchor: TextAnchor {
    private let targetElement: AXUIElement
    private let appPID: pid_t
    private let sliceUTF16Range: NSRange
    private let blockSpans: BlockWordSpans
    private let viewportElement: AXUIElement?

    private var resolvedLocalSpans: [WordMarkerSpan]?
    private var resolvedSentenceRange: AXTextMarkerRange?

    init(
        targetElement: AXUIElement,
        appPID: pid_t,
        sliceUTF16Range: NSRange,
        blockSpans: BlockWordSpans,
        viewportElement: AXUIElement? = nil
    ) {
        self.targetElement = targetElement
        self.appPID = appPID
        self.sliceUTF16Range = sliceUTF16Range
        self.blockSpans = blockSpans
        self.viewportElement = viewportElement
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
        guard let winFrame = AXHelpers.focusedWindowFrame(for: appPID) else { return nil }
        if let viewport = viewportElement,
           let vpFrame = AXHelpers.asRect(AXHelpers.copyAttr(viewport, "AXFrame")),
           !vpFrame.isNull, !vpFrame.isInfinite,
           vpFrame.width >= 80, vpFrame.height >= 80 {
            let clipped = winFrame.intersection(vpFrame)
            if !clipped.isNull, clipped.width >= 80, clipped.height >= 80 {
                return clipped
            }
        }
        return winFrame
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

/// Live `DocumentSession` for WebKit (Safari), Chromium/Electron (Chrome, Arc, VS Code AI chat),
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
            // Advance to next paragraph end. If `cursorMarker` sits right on a paragraph boundary
            // (e.g. end of `AXParagraphTextMarkerRangeForTextMarker` in Safari WebKit), nudge forward
            // across the newline/block boundary first so we reliably enter the next paragraph.
            let step = TextMarkerAdapter.tryStepNextParagraph(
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

            let probeMarker = TextMarkerAdapter.probeMarker(
                in: targetElement,
                stepBase: stepBase,
                stepEnd: resolvedNext,
                capabilities: capabilities
            )
            let chain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
            if let node = AXHelpers.asElement(
                AXHelpers.copyParamAttr(targetElement, "AXUIElementForTextMarker", param: probeMarker)
            ) {
                chain = AXHelpers.ancestorChain(for: node, maxDepth: 20)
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
                recordCommittedParagraph(rawText)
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

                let coalesced = TextMarkerAdapter.coalesceFollowingInlineFragments(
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

                let sentences = TextMarkerAdapter.buildSentences(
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

    // MARK: - Stepping & Stale-Marker Self-Healing (Chromium/Electron React re-renders)

    private func tryStepNextParagraph(
        from startMarker: AXTextMarker,
        on element: AXUIElement? = nil
    ) -> (stepBase: AXTextMarker, nextMarker: AXTextMarker?, nudges: Int, nextParaErr: AXError, nextCharErr: AXError) {
        TextMarkerAdapter.tryStepNextParagraph(
            from: startMarker,
            on: element ?? targetElement,
            capabilities: capabilities
        )
    }

    private func isAtDocumentEnd(_ marker: AXTextMarker) -> Bool {
        guard let endM = AXHelpers.asTextMarker(AXHelpers.copyAttr(targetElement, "AXEndTextMarker")) else {
            return false
        }
        if CFEqual(marker, endM) {
            return true
        }
        if capabilities.supportsIndexForMarker,
           let mIdx = TextMarkerAdapter.markerIndex(marker, on: targetElement, capabilities: capabilities),
           let eIdx = TextMarkerAdapter.markerIndex(endM, on: targetElement, capabilities: capabilities) {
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
        let appEl = AXUIElementCreateApplication(appInfo.pid)
        AXHelpers.enableWebAccessibilityIfNeeded(appElement: appEl, appInfo: appInfo)

        // 1. Refresh targetElement if it stopped responding (e.g. invalid UI element)
        let targetAlive = AXHelpers.stringAttr(targetElement, kAXRoleAttribute) != nil
            && AXHelpers.copyAttr(targetElement, "AXStartTextMarker") != nil
        if !targetAlive,
           let win = AXHelpers.elementAttr(appEl, kAXFocusedWindowAttribute)
            ?? AXHelpers.elementAttr(appEl, kAXMainWindowAttribute) {
            let candidates = AXHelpers.findWebAreas(in: win) + AXHelpers.findMarkerContainers(in: win)
            if let freshTarget = candidates.first(where: {
                AXHelpers.copyAttr($0, "AXStartTextMarker") != nil
            }) {
                targetElement = freshTarget
                capabilities = TextMarkerCapabilities.detect(for: freshTarget)
                // Test if existing cursorMarker works immediately on the refreshed container
                let retry = tryStepNextParagraph(from: cursorMarker)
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

        let capabilities = TextMarkerCapabilities.detect(for: target)

        // Normalize start/end marker order (Chromium/Gecko can reverse start/end when dragging bottom-to-top)
        let (orderedStart, orderedEnd) = normalizeMarkerOrder(
            target: target,
            markerRange: markerRange,
            selectionText: rawSelection,
            capabilities: capabilities
        )

        let originProbe = capabilities.isGeckoStyle
            ? Self.probeMarker(in: target, stepBase: orderedStart, stepEnd: orderedEnd, capabilities: capabilities)
            : orderedStart
        let originChain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
        if let startNode = AXHelpers.asElement(
            AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: originProbe)
        ) {
            originChain = AXHelpers.ancestorChain(for: startNode, maxDepth: 20)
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

        // In Gecko, calling `AXParagraphTextMarkerRangeForTextMarker` right on a paragraph's end boundary
        // returns the *following* paragraph. Step back 1 character inside `[orderedStart, orderedEnd)` so
        // full-paragraph selections expand only to their own paragraph and never bypass ContentFilter.
        let endParaQueryMarker: AXTextMarker = {
            guard capabilities.isGeckoStyle,
                  Self.isMarkerStrictlyAfter(orderedEnd, orderedStart, on: target, capabilities: capabilities),
                  let prev = AXHelpers.asTextMarker(
                      AXHelpers.copyParamAttr(target, "AXPreviousTextMarkerForTextMarker", param: orderedEnd)
                  ),
                  !CFEqual(prev, orderedEnd),
                  Self.isMarkerAtOrBefore(orderedStart, prev, on: target, capabilities: capabilities) else {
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
           Self.isMarkerStrictlyAfter(pEnd, pStart, on: target, capabilities: capabilities) {
            let expandedRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, pStart, pEnd)
            if let rawExpandedText = AXHelpers.copyParamAttr(
                target,
                "AXStringForTextMarkerRange",
                param: expandedRange
            ) as? String,
               !rawExpandedText.isEmpty,
               rawExpandedText.utf16.count <= 12_000 {
                // If Chromium/Gecko stopped the paragraph early (e.g. before inline `<code>`, `<strong>`, or `<math>`),
                // coalesce subsequent inline fragments sharing the exact same enclosing block container.
                // Ordinary paragraphs ending in `.`/`!`/`?` or `\n` skip this with zero extra AX IPC.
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
                    let endProbe = Self.probeMarker(
                        in: target,
                        stepBase: pStart,
                        stepEnd: pEnd,
                        capabilities: capabilities
                    )
                    if let endNode = AXHelpers.asElement(
                        AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: endProbe)
                    ) {
                        endChain = AXHelpers.ancestorChain(for: endNode, maxDepth: 20)
                    } else {
                        endChain = originChain
                    }
                    let endAncestors = endChain.map(\.descriptor)
                    let blockEl = InlineBlockCoalescer.enclosingBlockIndex(in: endAncestors).map { endChain[$0].element }

                    if let blockEl = blockEl {
                        let coalesced = Self.coalesceFollowingInlineFragments(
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
                let startAtOrBeforePara = Self.isMarkerAtOrBefore(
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
                    // Backup: if prefix query returned 0 even though orderedStart != pStart, locate rawSelection inside expandedText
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
        let fallback = Self.buildSentences(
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

                // 3. Fallback for Gecko/XUL chrome surfaces (e.g. Zotero's `llm-for-zotero` panel) that live
                // directly inside `AXGroup#main-window` without an enclosing `AXWebArea`.
                for container in AXHelpers.findMarkerContainers(in: win) {
                    if let range = AXHelpers.asTextMarkerRange(AXHelpers.copyAttr(container, "AXSelectedTextMarkerRange")),
                       let text = extractSpeakableSelection(target: container, markerRange: range) {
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
        for depth in 0..<20 {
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

        if capabilities.supportsIndexForMarker,
           let sIdx = Self.markerIndex(rawStart, on: target, capabilities: capabilities),
           let eIdx = Self.markerIndex(rawEnd, on: target, capabilities: capabilities),
           sIdx != eIdx {
            return sIdx > eIdx ? (rawEnd, rawStart) : (rawStart, rawEnd)
        }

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
            // Reversed drag selection detected -> swap start & end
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
            guard let (ws, we) = Self.nextWordStep(from: cur, on: target, capabilities: capabilities),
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

    // MARK: - Marker Ordering, Paragraph/Word Stepping, Probing & Inline Coalescing

    static func markerIndex(
        _ marker: AXTextMarker,
        on target: AXUIElement,
        capabilities: TextMarkerCapabilities
    ) -> Int? {
        guard capabilities.supportsIndexForMarker else { return nil }
        return AXHelpers.intParamAttr(target, "AXIndexForTextMarker", param: marker)
    }

    /// True iff `candidate` represents a document position strictly after `baseline`.
    /// Essential on Gecko, where distinct `(nodeA, lenA)` and `(nodeB, 0)` markers compare `CFEqual == false`
    /// at the exact same offset (including `AXEndTextMarker`) and reversed ranges scan forward to EOF.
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
              !InlineBlockCoalescer.endsWithParagraphBreak(initialText) else {
            return singleResult
        }

        let skipChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}"))
        var rawEntries: [(start: AXTextMarker, end: AXTextMarker, piece: InlineBlockCoalescer.Piece)] = [
            (initialStart, initialEnd, InlineBlockCoalescer.Piece(text: initialText, isMath: initialIsMath, hadGapWhitespace: false))
        ]
        var curEnd = initialEnd
        var lastAppendedText = initialText
        var lastConsumedRawText = initialText
        var lastIsMath = initialIsMath
        var pendingGapWhitespace = false
        var approxUTF16 = (initialText as NSString).length
        let maxIterations = maxFragments + mathGraceFragments + 16

        for _ in 0..<maxIterations {
            let step = tryStepNextParagraph(from: curEnd, on: target, capabilities: capabilities)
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
            if InlineBlockCoalescer.startsWithParagraphBreak(candText) { break }

            let probe = probeMarker(in: target, stepBase: step.stepBase, stepEnd: candEnd, capabilities: capabilities)
            let chain: [(element: AXUIElement, descriptor: AXNodeDescriptor)]
            if let node = AXHelpers.asElement(
                AXHelpers.copyParamAttr(target, "AXUIElementForTextMarker", param: probe)
            ) {
                chain = AXHelpers.ancestorChain(for: node, maxDepth: 20)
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

            let candBlockIndices = InlineBlockCoalescer.candidateBlockIndices(in: descriptors)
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
                    if InlineBlockCoalescer.endsWithParagraphBreak(candText) {
                        return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
                    }
                    continue
                }
                // Non-empty math operator or inline punctuation (e.g. `=`, `+`, `−`, `,`, `)`)
                // inside the same enclosing block: keep it so equations stay intact.

            case .skip:
                // Inline UI chrome (e.g. AXButton / .sr-only) inside the same block: skip text and advance.
                curEnd = candEnd
                lastConsumedRawText = candText
                onConsumeRaw?(candText)
                if InlineBlockCoalescer.endsWithParagraphBreak(candText) {
                    return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
                }
                continue

            case .read:
                break
            }

            let candIsMath = InlineBlockCoalescer.isMathFragment(text: candText, ancestors: descriptors)

            if let softLimit = softFastStartUTF16,
               approxUTF16 >= softLimit,
               InlineBlockCoalescer.isCleanFastStartBoundary(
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
                InlineBlockCoalescer.Piece(text: candText, isMath: candIsMath, hadGapWhitespace: hadGap)
            ))
            curEnd = candEnd
            pendingGapWhitespace = false
            lastAppendedText = candText
            lastConsumedRawText = candText
            lastIsMath = candIsMath
            approxUTF16 += (candText as NSString).length + (hadGap || candIsMath ? 1 : 0)
            onConsumeRaw?(candText)

            if InlineBlockCoalescer.endsWithParagraphBreak(candText) {
                break
            }
        }

        if rawEntries.count == 1 {
            return (singleResult.0, singleResult.1, curEnd, lastConsumedRawText)
        }
        return finalizeCoalesced(rawEntries, endMarker: curEnd, lastRawText: lastConsumedRawText)
    }

    private static func finalizeCoalesced(
        _ rawEntries: [(start: AXTextMarker, end: AXTextMarker, piece: InlineBlockCoalescer.Piece)],
        endMarker: AXTextMarker,
        lastRawText: String
    ) -> (fragments: [InlineBlockFragment], combinedText: String, endMarker: AXTextMarker, lastRawText: String) {
        let joined = InlineBlockCoalescer.join(rawEntries.map(\.piece))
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

    // MARK: - Block -> Anchored Sentences

    static func buildSentences(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard,
        viewportElement: AXUIElement? = nil,
        appPID: pid_t,
        blockStart: AXTextMarker,
        blockEnd: AXTextMarker,
        blockText: String,
        segmenter: SentenceSegmenter,
        isContinued: Bool,
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        let fragment = InlineBlockFragment(
            startMarker: blockStart,
            endMarker: blockEnd,
            rawText: blockText,
            utf16Offset: 0,
            isMath: false
        )
        return buildSentences(
            target: target,
            capabilities: capabilities,
            viewportElement: viewportElement,
            appPID: appPID,
            fragments: [fragment],
            blockText: blockText,
            segmenter: segmenter,
            isContinued: isContinued,
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard,
        viewportElement: AXUIElement? = nil,
        appPID: pid_t,
        fragments: [InlineBlockFragment],
        blockText: String,
        segmenter: SentenceSegmenter,
        isContinued: Bool,
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        let slices = segmenter.segment(blockText)
        guard !slices.isEmpty else { return [] }
        return buildSentences(
            target: target,
            capabilities: capabilities,
            viewportElement: viewportElement,
            appPID: appPID,
            fragments: fragments,
            blockText: blockText,
            entries: slices.map { ($0, isContinued) },
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard,
        viewportElement: AXUIElement? = nil,
        appPID: pid_t,
        blockStart: AXTextMarker,
        blockEnd: AXTextMarker,
        blockText: String,
        entries: [(SentenceSlice, Bool)],
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        let fragment = InlineBlockFragment(
            startMarker: blockStart,
            endMarker: blockEnd,
            rawText: blockText,
            utf16Offset: 0,
            isMath: false
        )
        return buildSentences(
            target: target,
            capabilities: capabilities,
            viewportElement: viewportElement,
            appPID: appPID,
            fragments: [fragment],
            blockText: blockText,
            entries: entries,
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities = .standard,
        viewportElement: AXUIElement? = nil,
        appPID: pid_t,
        fragments: [InlineBlockFragment],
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
            blockSpans = BlockWordSpans {
                buildWordMarkerSpans(
                    target: targetRef,
                    capabilities: capabilities,
                    fragments: fragments,
                    stopAtUTF16: maxNeededUTF16
                )
            }
        } else {
            let built = buildWordMarkerSpans(
                target: target,
                capabilities: capabilities,
                fragments: fragments,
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
                blockSpans: blockSpans,
                viewportElement: viewportElement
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
        capabilities: TextMarkerCapabilities,
        fragments: [InlineBlockFragment],
        stopAtUTF16: Int
    ) -> [WordMarkerSpan] {
        if fragments.count == 1, let only = fragments.first, only.utf16Offset == 0, !only.isMath {
            return buildWordMarkerSpans(
                target: target,
                capabilities: capabilities,
                blockStart: only.startMarker,
                blockEnd: only.endMarker,
                blockText: only.rawText,
                stopAtUTF16: stopAtUTF16
            )
        }

        let skipChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))
        var allSpans: [WordMarkerSpan] = []

        for frag in fragments {
            if frag.utf16Offset >= stopAtUTF16 { break }
            let fragNS = frag.rawText as NSString
            let trimmed = frag.rawText.trimmingCharacters(in: skipChars)
            guard !trimmed.isEmpty else { continue }

            let hasInternalSpace = trimmed.unicodeScalars.contains { skipChars.contains($0) }
            if frag.isMath && !hasInternalSpace {
                let tightLocal = fragNS.range(of: trimmed)
                let localRange = tightLocal.location != NSNotFound
                    ? tightLocal
                    : NSRange(location: 0, length: fragNS.length)
                let shifted = NSRange(location: frag.utf16Offset + localRange.location, length: localRange.length)
                let markerRange = tightenedMarkerRange(
                    target: target,
                    capabilities: capabilities,
                    start: frag.startMarker,
                    end: frag.endMarker,
                    piece: frag.rawText,
                    skipChars: skipChars
                )
                allSpans.append(WordMarkerSpan(utf16Range: shifted, markerRange: markerRange))
                continue
            }

            let localLimit = max(0, stopAtUTF16 - frag.utf16Offset)
            let localSpans = buildWordMarkerSpans(
                target: target,
                capabilities: capabilities,
                blockStart: frag.startMarker,
                blockEnd: frag.endMarker,
                blockText: frag.rawText,
                stopAtUTF16: localLimit
            )
            if localSpans.isEmpty {
                let tightLocal = fragNS.range(of: trimmed)
                let localRange = tightLocal.location != NSNotFound
                    ? tightLocal
                    : NSRange(location: 0, length: fragNS.length)
                let shifted = NSRange(location: frag.utf16Offset + localRange.location, length: localRange.length)
                let markerRange = tightenedMarkerRange(
                    target: target,
                    capabilities: capabilities,
                    start: frag.startMarker,
                    end: frag.endMarker,
                    piece: frag.rawText,
                    skipChars: skipChars
                )
                allSpans.append(WordMarkerSpan(utf16Range: shifted, markerRange: markerRange))
            } else {
                for span in localSpans {
                    let shifted = NSRange(
                        location: frag.utf16Offset + span.utf16Range.location,
                        length: span.utf16Range.length
                    )
                    allSpans.append(WordMarkerSpan(utf16Range: shifted, markerRange: span.markerRange))
                }
            }
        }

        return allSpans
    }

    private static func tightenedMarkerRange(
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

    private static func buildWordMarkerSpans(
        target: AXUIElement,
        capabilities: TextMarkerCapabilities,
        blockStart: AXTextMarker,
        blockEnd: AXTextMarker,
        blockText: String,
        stopAtUTF16: Int? = nil
    ) -> [WordMarkerSpan] {
        let ns = blockText as NSString
        let totalLen = ns.length
        guard totalLen > 0 else { return [] }
        let limitUTF16 = min(totalLen, stopAtUTF16 ?? totalLen)
        let blockEndIdx = markerIndex(blockEnd, on: target, capabilities: capabilities)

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
            if let eIdx = blockEndIdx, let cIdx = markerIndex(cur, on: target, capabilities: capabilities), cIdx >= eIdx {
                break
            }
            guard let nudged = AXHelpers.asTextMarker(
                AXHelpers.copyParamAttr(target, "AXNextTextMarkerForTextMarker", param: cur)
            ), !CFEqual(nudged, cur) else { break }
            if let eIdx = blockEndIdx, let nIdx = markerIndex(nudged, on: target, capabilities: capabilities), nIdx > eIdx {
                break
            }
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
            if let eIdx = blockEndIdx, let cIdx = markerIndex(cur, on: target, capabilities: capabilities), cIdx >= eIdx {
                break
            }

            guard let (wordStart, rawNextM) = nextWordStep(from: cur, on: target, capabilities: capabilities) else {
                break
            }
            if CFEqual(rawNextM, cur) { break }

            let nextM: AXTextMarker
            if let eIdx = blockEndIdx,
               let nIdx = markerIndex(rawNextM, on: target, capabilities: capabilities),
               nIdx > eIdx {
                nextM = blockEnd
            } else {
                nextM = rawNextM
            }

            let wordRange = AXTextMarkerRangeCreate(kCFAllocatorDefault, wordStart, nextM)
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
                let tightMarkerRange = tightenedMarkerRange(
                    target: target,
                    capabilities: capabilities,
                    start: wordStart,
                    end: nextM,
                    piece: piece,
                    skipChars: skipChars
                )

                spans.append(WordMarkerSpan(utf16Range: finalRange, markerRange: tightMarkerRange))
            }

            cur = nextM
        }

        return spans
    }
}
