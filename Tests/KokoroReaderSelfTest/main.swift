import Foundation
import CoreGraphics
import KokoroReaderCore

// Minimal zero-dependency test harness compatible with macOS Command Line Tools (no Xcode required).
var passed = 0
var failed = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        print("  ❌ FAIL (\(file):\(line)): \(message)")
    }
}

func runSuite(_ name: String, _ body: () -> Void) {
    print("▶ \(name)")
    body()
}

// MARK: - 1. SentenceSegmenter

runSuite("SentenceSegmenter") {
    let segmenter = SentenceSegmenter()

    let input = "First sentence here. Second sentence follows! Is there a third?"
    let slices = segmenter.segment(input)
    expect(slices.count == 3, "Expected 3 sentences, got \(slices.count)")
    expect(slices[0].displayText == "First sentence here.", "Sentence 0 mismatch")
    expect(slices[1].displayText == "Second sentence follows!", "Sentence 1 mismatch")
    expect(slices[2].displayText == "Is there a third?", "Sentence 2 mismatch")

    let ns = input as NSString
    for s in slices {
        expect(ns.substring(with: s.utf16Range) == s.displayText, "UTF-16 range round-trip mismatch")
    }

    let abbr = "See Fig. 1 and Dr. Smith (e.g. Eq. 2) for value 3.14. Next sentence starts here."
    let abbrSlices = segmenter.segment(abbr)
    expect(abbrSlices.count == 2, "Expected abbreviations kept intact (2 sentences), got \(abbrSlices.count): \(abbrSlices.map(\.displayText))")
    expect(abbrSlices.first?.displayText == "See Fig. 1 and Dr. Smith (e.g. Eq. 2) for value 3.14.", "Abbreviation sentence mismatch")

    let orc = "\u{FFFC}Customers are saying\nHello\u{FFFC} world."
    let orcSlices = segmenter.segment(orc)
    expect(orcSlices.count == 2, "Expected 2 lines after ORC strip")
    expect(orcSlices[0].spokenText == "Customers are saying", "ORC strip line 0 mismatch: \(orcSlices[0].spokenText)")
    expect(orcSlices[1].spokenText == "Hello world.", "ORC strip line 1 mismatch: \(orcSlices[1].spokenText)")

    let shortSeg = SentenceSegmenter(softMaxLength: 100)
    let longText = "This is a very long technical clause explaining superconducting fluxonium circuits, and it continues through another clause, before reaching a final conclusion at the end."
    let longSlices = shortSeg.segment(longText)
    expect(longSlices.count >= 2, "Expected long sentence soft-split into >=2 chunks, got \(longSlices.count)")

    // PDF glued period + line-break hyphenation
    let pdfGlued = "field.Module-to-module quantum operation over supercon-\nducting cables."
    let pdfSlices = segmenter.segment(pdfGlued)
    expect(pdfSlices.count == 2, "Expected glued sentence split into 2, got \(pdfSlices.count): \(pdfSlices.map(\.displayText))")
    expect(pdfSlices.first?.displayText == "field.", "Glued first fragment mismatch")
    expect(pdfSlices.last?.spokenText == "Module-to-module quantum operation over superconducting cables.", "PDF de-hyphenation mismatch: \(pdfSlices.last?.spokenText ?? "")")

    // Fast-start clause split for long opening sentences (>150 chars with natural clause punctuation)
    let longOpening = "A world model is an internal simulator that predicts how an environment will evolve given past states and future actions, enabling an agent to plan ahead cleanly."
    let openSlices = segmenter.segment(longOpening)
    expect(openSlices.count == 1, "Expected 162-char sentence kept intact by default segmenter, got \(openSlices.count)")
    if let first = openSlices.first {
        let refined = segmenter.refineSliceForFastStart(first, in: longOpening, maxLength: 150)
        expect(refined.count == 2, "Expected fast-start clause split into 2 parts, got \(refined.count)")
        let nsOpen = longOpening as NSString
        for part in refined {
            expect(nsOpen.substring(with: part.utf16Range) == part.displayText, "Fast-start UTF-16 range mismatch")
        }
        expect((refined.first?.displayText.count ?? 999) <= 150, "Fast-start first clause should be <= 150 chars")
    }

    // Fast-start must NOT split mid-phrase if there is no clause punctuation
    let unpunctuated = "This is a long opening sentence without any commas or semicolons anywhere inside it so it should remain a single natural clause up to the regular soft maximum limit."
    if let first = segmenter.segment(unpunctuated).first {
        let refined = segmenter.refineSliceForFastStart(first, in: unpunctuated, maxLength: 150)
        expect(refined.count == 1, "Unpunctuated sentence should not be split mid-phrase by fast-start, got \(refined.count)")
    }

    // Mathematical Alphanumeric Symbols (non-BMP surrogate pairs) & Planck h fold cleanly for speech
    // while keeping displayText UTF-16 ranges and ordinary superscripts/h-bar intact.
    let mathSentence = "Open 𝑁-cell matrix 𝐋 = 𝐿 a + 𝐷 𝑇 𝐿 s 𝐷 with 𝛼, 𝜋, 𝜔, ℎ, ℏ, and x² − 1."
    let mathSlices = segmenter.segment(mathSentence)
    expect(mathSlices.count == 1, "Expected 1 math sentence slice, got \(mathSlices.count)")
    if let ms = mathSlices.first {
        expect((mathSentence as NSString).substring(with: ms.utf16Range) == ms.displayText, "Math sentence UTF-16 round-trip mismatch")
        expect(ms.spokenText == "Open N-cell matrix L = L a + D T L s D with α, π, ω, h, ℏ, and x² − 1.", "Math sanitizeForSpeech mismatch: \(ms.spokenText)")
    }
}

// MARK: - 2. WordAligner

runSuite("WordAligner") {
    let aligner = WordAligner()

    let text = "Hello world, this costs $100."
    let timestamps: [WordTimestamp] = [
        WordTimestamp(word: "Hello", startTime: 0.015, endTime: 0.365),
        WordTimestamp(word: "world", startTime: 0.365, endTime: 0.840),
        WordTimestamp(word: ",", startTime: 0.840, endTime: 0.940),
        WordTimestamp(word: "this", startTime: 0.940, endTime: 1.140),
        WordTimestamp(word: "costs", startTime: 1.140, endTime: 1.490),
        WordTimestamp(word: "one", startTime: 1.490, endTime: 1.628),
        WordTimestamp(word: "hundred", startTime: 1.628, endTime: 1.890),
        WordTimestamp(word: "dollars", startTime: 1.890, endTime: 2.590),
        WordTimestamp(word: ".", startTime: 2.590, endTime: 2.740)
    ]

    let aligned = aligner.align(displayText: text, timestamps: timestamps)
    expect(aligned.count == timestamps.count, "Aligned count mismatch")

    let ns = text as NSString
    expect(ns.substring(with: aligned[0].sourceRange) == "Hello", "Word 0 mismatch")
    expect(ns.substring(with: aligned[1].sourceRange) == "world", "Word 1 mismatch")
    expect(ns.substring(with: aligned[3].sourceRange) == "this", "Word 3 mismatch")
    expect(ns.substring(with: aligned[4].sourceRange) == "costs", "Word 4 mismatch")
    expect(ns.substring(with: aligned[5].sourceRange) == "$100", "Currency 'one' -> '$100' failed: got \(ns.substring(with: aligned[5].sourceRange))")
    expect(ns.substring(with: aligned[6].sourceRange) == "$100", "Currency 'hundred' -> '$100' failed")
    expect(ns.substring(with: aligned[7].sourceRange) == "$100", "Currency 'dollars' -> '$100' failed")

    let repeated = "the cat saw the dog near the tree"
    let repTS = repeated.split(separator: " ").enumerated().map { idx, w in
        WordTimestamp(word: String(w), startTime: Double(idx) * 0.2, endTime: Double(idx + 1) * 0.2)
    }
    let repAligned = aligner.align(displayText: repeated, timestamps: repTS)
    expect(repAligned.count == 8, "Repeated words count mismatch")
    for i in 1..<repAligned.count {
        expect(repAligned[i].sourceRange.location > repAligned[i - 1].sourceRange.location, "Non-monotonic alignment at index \(i)")
    }

    let activeWords = [
        AlignedWord(sourceRange: NSRange(location: 0, length: 5), startTime: 0.1, endTime: 0.4, spokenText: "Hello"),
        AlignedWord(sourceRange: NSRange(location: 6, length: 5), startTime: 0.5, endTime: 0.9, spokenText: "world")
    ]
    expect(WordAligner.activeWord(at: 0.2, in: activeWords)?.spokenText == "Hello", "Active word at 0.2s")
    expect(WordAligner.activeWord(at: 0.45, in: activeWords)?.spokenText == "Hello", "Active word gap hold at 0.45s")
    expect(WordAligner.activeWord(at: 0.7, in: activeWords)?.spokenText == "world", "Active word at 0.7s")

    // Regression: non-BMP UTF-16 surrogate pairs (MathML `𝐿`, `𝑁`, `𝐷`, `𝑇`, emoji) must never infinite-loop,
    // must preserve exact UTF-16 lengths (2 code units per astral scalar), and match NFKC-normalized timestamps.
    let singleMath = aligner.align(
        displayText: "𝐿",
        timestamps: [WordTimestamp(word: "L", startTime: 0.0, endTime: 0.5)]
    )
    expect(singleMath.count == 1, "Single surrogate-pair math token should align to 1 word")
    expect(singleMath.first?.sourceRange == NSRange(location: 0, length: 2), "Expected UTF-16 range {0, 2} for 𝐿, got \(String(describing: singleMath.first?.sourceRange))")

    let fullMathCode = "Across Notes/supp-spurious-modes, two open 𝑁-cell matrix 𝐿 = 𝐿 a + 𝐷 𝑇 𝐿 s 𝐷"
    let fullMathTS: [WordTimestamp] = [
        WordTimestamp(word: "Across", startTime: 0.0, endTime: 0.3),
        WordTimestamp(word: "Notes", startTime: 0.3, endTime: 0.5),
        WordTimestamp(word: "slash", startTime: 0.5, endTime: 0.7),
        WordTimestamp(word: "supp-spurious-modes", startTime: 0.7, endTime: 1.5),
        WordTimestamp(word: ",", startTime: 1.5, endTime: 1.6),
        WordTimestamp(word: "two", startTime: 1.6, endTime: 1.8),
        WordTimestamp(word: "open", startTime: 1.8, endTime: 2.0),
        WordTimestamp(word: "N-cell", startTime: 2.0, endTime: 2.4),
        WordTimestamp(word: "matrix", startTime: 2.4, endTime: 2.8),
        WordTimestamp(word: "L", startTime: 2.8, endTime: 3.0),
        WordTimestamp(word: "equals", startTime: 3.0, endTime: 3.2),
        WordTimestamp(word: "L", startTime: 3.2, endTime: 3.4),
        WordTimestamp(word: "a", startTime: 3.4, endTime: 3.5),
        WordTimestamp(word: "plus", startTime: 3.5, endTime: 3.7),
        WordTimestamp(word: "D", startTime: 3.7, endTime: 3.9),
        WordTimestamp(word: "T", startTime: 3.9, endTime: 4.1),
        WordTimestamp(word: "L", startTime: 4.1, endTime: 4.3),
        WordTimestamp(word: "s", startTime: 4.3, endTime: 4.5),
        WordTimestamp(word: "D", startTime: 4.5, endTime: 4.7)
    ]
    let fullAligned = aligner.align(displayText: fullMathCode, timestamps: fullMathTS)
    let fullNS = fullMathCode as NSString
    expect(fullAligned.count == fullMathTS.count, "Full math/code aligned count mismatch")
    expect(fullNS.substring(with: fullAligned[1].sourceRange) == "Notes", "Expected 'Notes', got \(fullNS.substring(with: fullAligned[1].sourceRange))")
    expect(fullNS.substring(with: fullAligned[3].sourceRange) == "supp-spurious-modes", "Expected full compound inline code 'supp-spurious-modes', got \(fullNS.substring(with: fullAligned[3].sourceRange))")
    expect(fullNS.substring(with: fullAligned[7].sourceRange) == "𝑁-cell", "Expected '𝑁-cell', got \(fullNS.substring(with: fullAligned[7].sourceRange))")
    expect(fullNS.substring(with: fullAligned[9].sourceRange) == "𝐿", "Expected first '𝐿', got \(fullNS.substring(with: fullAligned[9].sourceRange))")
    expect(fullNS.substring(with: fullAligned[10].sourceRange) == "=", "Expected bridged '=', got \(fullNS.substring(with: fullAligned[10].sourceRange))")
    expect(fullNS.substring(with: fullAligned[13].sourceRange) == "+", "Expected bridged '+', got \(fullNS.substring(with: fullAligned[13].sourceRange))")
    expect(fullNS.substring(with: fullAligned[18].sourceRange) == "𝐷", "Expected final '𝐷', got \(fullNS.substring(with: fullAligned[18].sourceRange))")

    let emojiText = "Check 🚀 status"
    let emojiAligned = aligner.align(
        displayText: emojiText,
        timestamps: [
            WordTimestamp(word: "Check", startTime: 0.0, endTime: 0.3),
            WordTimestamp(word: "status", startTime: 0.3, endTime: 0.6)
        ]
    )
    expect((emojiText as NSString).substring(with: emojiAligned[0].sourceRange) == "Check", "Emoji prefix mismatch")
    expect((emojiText as NSString).substring(with: emojiAligned[1].sourceRange) == "status", "Emoji suffix mismatch")
}

// MARK: - 3. ContentFilter & AX Geometry

runSuite("ContentFilter & AX Geometry") {
    let filter = ContentFilter()
    let vscodeApp = CapturedAppInfo(pid: 1, bundleIdentifier: "com.microsoft.VSCode", localizedName: "Code")
    let safariApp = CapturedAppInfo(pid: 2, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
    let normalOrigin = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["relative", "flex", "flex-col", "gap-y-3"])
    ]

    let codeHeaderAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["font-sans", "text-muted-foreground"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["md-code-surface", "relative", "whitespace-pre-wrap"])
    ]

    var settings = ReaderSettings.default
    settings.stopOnCodeBlock = true
    expect(
        filter.evaluate(text: "python", ancestors: codeHeaderAncestors, originAncestors: normalOrigin, appInfo: vscodeApp, settings: settings)
            == .stop(.codeBlockEncountered),
        "Should stop on .md-code-surface code block"
    )

    settings.stopOnCodeBlock = false
    expect(
        filter.evaluate(text: "python", ancestors: codeHeaderAncestors, originAncestors: normalOrigin, appInfo: vscodeApp, settings: settings)
            == .skip(reason: "code block"),
        "Should skip code block when stopOnCodeBlock is false"
    )

    let buttonAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXButton", domClasses: ["c-button-link"])
    ]
    expect(
        filter.evaluate(text: "See more", ancestors: buttonAncestors, originAncestors: normalOrigin, appInfo: safariApp, settings: .default)
            == .skip(reason: "UI chrome (AXButton)"),
        "Should skip Safari AXButton"
    )

    let calloutAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["recommended__title", "u-serif"]),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentArticle", domClasses: ["recommended", "pull", "pull--left"])
    ]
    let calloutDecision = filter.evaluate(
        text: "Will AI scoop your science?",
        ancestors: calloutAncestors,
        originAncestors: normalOrigin,
        appInfo: safariApp,
        settings: .default
    )
    if case .skip = calloutDecision {
        expect(true, "Callout skipped")
    } else {
        expect(false, "Expected .skip for recommended callout, got \(calloutDecision)")
    }

    expect(
        filter.evaluate(
            text: "This same cycle-space decomposition shows up everywhere.",
            ancestors: normalOrigin,
            originAncestors: normalOrigin,
            appInfo: vscodeApp,
            settings: .default
        ) == .read,
        "Normal paragraph should be .read"
    )

    // Nature.com article header (AXLandmarkBanner) should NOT stop reading
    let bannerAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkBanner")
    ]
    expect(
        filter.evaluate(text: "Next week, researchers will present papers.", ancestors: bannerAncestors, originAncestors: bannerAncestors, appInfo: safariApp, settings: .default) == .read,
        "Article header (AXLandmarkBanner) must not stop reading"
    )

    // Inline <nav> (AXLandmarkNavigation) should skip, not stop
    let navAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkNavigation")
    ]
    if case .skip = filter.evaluate(text: "Share", ancestors: navAncestors, originAncestors: normalOrigin, appInfo: safariApp, settings: .default) {
        expect(true, "Inline nav skipped")
    } else {
        expect(false, "Expected inline AXLandmarkNavigation to skip instead of stopping")
    }

    let line1 = [
        CGRect(x: 100, y: 200, width: 40, height: 20),
        CGRect(x: 145, y: 201, width: 60, height: 19)
    ]
    let line2 = [CGRect(x: 100, y: 230, width: 80, height: 20)]
    let merged = AXHelpers.mergeRectsByLine(line1 + line2)
    expect(merged.count == 2, "Expected 2 merged lines")
    expect(merged[0] == CGRect(x: 100, y: 200, width: 105, height: 20), "Line 0 merge mismatch")
    expect(merged[1] == CGRect(x: 100, y: 230, width: 80, height: 20), "Line 1 merge mismatch")

    let appKit = AXHelpers.quartzToAppKitRect(CGRect(x: -85, y: -796, width: 12, height: 20), primaryScreenHeight: 982)
    expect(appKit == CGRect(x: -85, y: 1758, width: 12, height: 20), "Multi-monitor Quartz->AppKit conversion mismatch")

    // Claude Desktop recognition & chat-boundary filtering
    let claudeApp = CapturedAppInfo(pid: 3, bundleIdentifier: "com.anthropic.claudefordesktop", localizedName: "Claude")
    expect(claudeApp.isChromiumOrElectron, "Claude Desktop should be recognized as Chromium/Electron")
    let claudeToolbar = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXTimeGroup"),
        AXNodeDescriptor(role: "AXToolbar")
    ]
    if case .skip = filter.evaluate(text: "2 days ago", ancestors: claudeToolbar, originAncestors: normalOrigin, appInfo: claudeApp, settings: .default) {
        expect(true, "Claude message toolbar skipped")
    } else {
        expect(false, "Expected Claude AXToolbar to skip")
    }
    let claudeComposer = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXEmptyGroup"),
        AXNodeDescriptor(role: "AXTextArea", roleDescription: "text entry area")
    ]
    expect(
        filter.evaluate(text: "\u{FFFC}\n", ancestors: claudeComposer, originAncestors: normalOrigin, appInfo: claudeApp, settings: .default)
            == .stop(.containerBoundaryReached),
        "Claude composer AXTextArea should stop auto-continuation cleanly"
    )

    // Antigravity: inline <code> (`AXCodeStyleGroup` + `whitespace-pre-wrap`) must READ, not stop as a code block
    let agApp = CapturedAppInfo(pid: 4, bundleIdentifier: "com.google.antigravity", localizedName: "Antigravity")
    let inlineCodeAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXCodeStyleGroup", roleDescription: "code", domClasses: ["whitespace-pre-wrap"]),
        AXNodeDescriptor(role: "AXGroup")
    ]
    expect(
        filter.evaluate(text: "AXTabGroup 里。之前 ", ancestors: inlineCodeAncestors, originAncestors: normalOrigin, appInfo: agApp, settings: .default)
            == .read,
        "Inline code span (AXCodeStyleGroup + whitespace-pre-wrap) must NOT stop reading"
    )

    // Single-line inline `<code>` pill using `whitespace-pre` must READ, while multiline or `<pre class="whitespace-pre">` still stops
    let inlinePreCodeAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXCodeStyleGroup", domClasses: ["whitespace-pre"]),
        AXNodeDescriptor(role: "AXGroup")
    ]
    expect(
        filter.evaluate(text: "Notes/supp-spurious-modes", ancestors: inlinePreCodeAncestors, originAncestors: normalOrigin, appInfo: vscodeApp, settings: .default)
            == .read,
        "Single-line inline AXCodeStyleGroup with whitespace-pre must NOT stop reading"
    )
    expect(
        filter.evaluate(text: "line1\nline2", ancestors: inlinePreCodeAncestors, originAncestors: normalOrigin, appInfo: vscodeApp, settings: .default)
            == .stop(.codeBlockEncountered),
        "Multi-line AXCodeStyleGroup with whitespace-pre MUST stop as code block"
    )
    let preBlockAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXCodeStyleGroup"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["whitespace-pre"])
    ]
    expect(
        filter.evaluate(text: "x = 1", ancestors: preBlockAncestors, originAncestors: normalOrigin, appInfo: vscodeApp, settings: .default)
            == .stop(.codeBlockEncountered),
        "Outer <pre class='whitespace-pre'> wrapping code MUST stop as code block"
    )

    // Antigravity: message-end boundaries (.files-changed-header, AXFieldset, .agy-user-bubble, .surface-composer)
    let filesChangedAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["flex", "files-changed-header"])
    ]
    expect(
        filter.evaluate(text: "2 files changed", ancestors: filesChangedAncestors, originAncestors: normalOrigin, appInfo: agApp, settings: .default)
            == .stop(.containerBoundaryReached),
        "Antigravity .files-changed-header should stop auto-continuation"
    )
    let agComposerAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["pointer-events-none"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["surface-composer-card"])
    ]
    expect(
        filter.evaluate(text: "Ask anything, @ to mention, / for actions", ancestors: agComposerAncestors, originAncestors: normalOrigin, appInfo: agApp, settings: .default)
            == .stop(.containerBoundaryReached),
        "Antigravity .surface-composer-card should stop auto-continuation"
    )
    let userBubbleAncestors = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["whitespace-pre-wrap", "select-text"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["agy-user-bubble"])
    ]
    expect(
        filter.evaluate(text: "Next prompt", ancestors: userBubbleAncestors, originAncestors: normalOrigin, appInfo: agApp, settings: .default)
            == .stop(.containerBoundaryReached),
        "Stepping from assistant reply into .agy-user-bubble should stop cleanly"
    )
    expect(
        filter.evaluate(text: "User prompt sentence two.", ancestors: userBubbleAncestors, originAncestors: userBubbleAncestors, appInfo: agApp, settings: .default)
            == .read,
        "Reading started inside .agy-user-bubble should continue reading within it"
    )
    let srOnlyStatus = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["sr-only"])
    ]
    if case .skip = filter.evaluate(text: "Hidden status", ancestors: srOnlyStatus, originAncestors: normalOrigin, appInfo: agApp, settings: .default) {
        expect(true, ".sr-only status skipped")
    } else {
        expect(false, "Expected .sr-only chrome to be skipped")
    }
}

// MARK: - 3b. InlineBlockCoalescer (Inline Code / Bold / MathML)

runSuite("InlineBlockCoalescer") {
    let pNode = AXNodeDescriptor(role: "AXGroup")
    let flexCol = AXNodeDescriptor(role: "AXGroup", domClasses: ["relative", "flex", "flex-col", "gap-y-3"])

    let plainChain = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXStaticText"),
        pNode,
        flexCol
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: plainChain) == 2, "Plain text should resolve to <p> at index 2")

    let inlineCodeChain = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXCodeStyleGroup", domClasses: ["whitespace-pre-wrap"]),
        pNode,
        flexCol
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: inlineCodeChain) == 2, "Inline code should resolve to <p> at index 2")

    // Deep KaTeX/MathML chain including a bare generic `<semantics>` AXGroup between `<mrow>` and `<math>`
    let katexInlineChain = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathSubscriptSuperscript"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathRow"),
        AXNodeDescriptor(role: "AXGroup"), // bare <semantics> wrapper
        AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["katex-mathml"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["katex"]),
        pNode,
        flexCol
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: katexInlineChain) == 8, "Inline KaTeX MathML should resolve past <semantics>/.katex to <p> at index 8")

    // Display math stops at `.katex-display` so it merges its own tokens without fusing into adjacent <p>
    let katexDisplayChain = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"),
        AXNodeDescriptor(role: "AXGroup"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["katex"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["katex-display"]),
        flexCol
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: katexDisplayChain) == 5, "Display math should stop at .katex-display at index 5")

    // Table cell stops at AXCell; root/layout containers return nil
    let cellChain = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"),
        AXNodeDescriptor(role: "AXCell"),
        AXNodeDescriptor(role: "AXRow")
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: cellChain) == 2, "Inline math inside table cell should stop at AXCell")

    let bareInFlexCol = [
        AXNodeDescriptor(role: "AXStaticText"),
        flexCol
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: bareInFlexCol) == nil, "Text directly inside flex-col must not coalesce across siblings")

    let cardLinkChain = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup"), // inner <div> inside <a>
        AXNodeDescriptor(role: "AXLink"),
        pNode
    ]
    expect(InlineBlockCoalescer.enclosingBlockIndex(in: cardLinkChain) == 1, "Block-level <div> inside <a> card link must stay separate")

    // Reconstruct the exact fragmented sentence observed in VS Code AX log
    let pieces: [InlineBlockCoalescer.Piece] = [
        .init(text: "Across ", isMath: false),
        .init(text: "Notes/supp-spurious-modes, two open ", isMath: false),
        .init(text: "𝑁", isMath: true),
        .init(text: "-cell 1D realizations are compared that share the ", isMath: false),
        .init(text: "exact same bare port inductance matrix", isMath: false),
        .init(text: "𝐿", isMath: true),
        .init(text: "=", isMath: true),
        .init(text: "𝐿", isMath: true),
        .init(text: "a", isMath: true),
        .init(text: "+", isMath: true),
        .init(text: "𝐷", isMath: true),
        .init(text: "𝑇", isMath: true),
        .init(text: "𝐿", isMath: true),
        .init(text: "s", isMath: true),
        .init(text: "𝐷", isMath: true),
        .init(text: " (and thus ", isMath: false),
        .init(text: "𝑝", isMath: true),
        .init(text: "c", isMath: true),
        .init(text: "=", isMath: true),
        .init(text: "0", isMath: true),
        .init(text: ").", isMath: false)
    ]
    let joined = InlineBlockCoalescer.join(pieces)
    let expectedJoined = "Across Notes/supp-spurious-modes, two open 𝑁-cell 1D realizations are compared that share the exact same bare port inductance matrix 𝐿 = 𝐿 a + 𝐷 𝑇 𝐿 s 𝐷 (and thus 𝑝 c = 0)."
    expect(joined.combined == expectedJoined, "Coalesced math/code text mismatch: \(joined.combined)")
    let joinedNS = joined.combined as NSString
    for (i, piece) in pieces.enumerated() {
        let slice = joinedNS.substring(with: NSRange(location: joined.offsets[i], length: (piece.text as NSString).length))
        expect(slice == piece.text, "Coalesced UTF-16 offset mismatch at piece \(i): got '\(slice)', expected '\(piece.text)'")
    }

    // Decimals & mid-word bold formatting stay unspaced
    let decimalJoin = InlineBlockCoalescer.join([
        .init(text: "2", isMath: true),
        .init(text: ".", isMath: true),
        .init(text: "5", isMath: true)
    ])
    expect(decimalJoin.combined == "2.5", "Decimal join mismatch: \(decimalJoin.combined)")
    let boldSplitJoin = InlineBlockCoalescer.join([
        .init(text: "re", isMath: false),
        .init(text: "use", isMath: false)
    ])
    expect(boldSplitJoin.combined == "reuse", "Mid-word bold join mismatch: \(boldSplitJoin.combined)")

    // Fast-start boundary never cuts mid-equation, cuts cleanly at ` (` after exiting math
    expect(
        !InlineBlockCoalescer.isCleanFastStartBoundary(prevText: "𝑇", prevIsMath: true, nextText: "𝐿", nextIsMath: true),
        "Fast-start must not cut mid-equation"
    )
    expect(
        InlineBlockCoalescer.isCleanFastStartBoundary(prevText: "𝐷", prevIsMath: true, nextText: " (and thus ", nextIsMath: false),
        "Fast-start should cut cleanly right after math before parenthetical"
    )

    // WebKit KaTeX duplicate MathML detection (OpenResearch / Safari / WKWebView)
    expect(
        InlineBlockCoalescer.isDuplicateVisualMathPrefix(
            mathMLText: "O\n(\nn\n2\n)",
            followingText: "O(n \n2\n ) per measurement) to get a valid noiseless reference measurement record."
        ),
        "Should detect WebKit KaTeX duplicate O(n^2)"
    )
    expect(
        InlineBlockCoalescer.isDuplicateVisualMathPrefix(
            mathMLText: "(\nx\nq\n,\nz\nq\n)",
            followingText: "(x \nq\n\u{200b}\t\n ,z \nq\n\u{200b}\t\n ) per qubit—the Pauli error frame"
        ),
        "Should detect WebKit KaTeX duplicate (x_q, z_q)"
    )
    expect(
        InlineBlockCoalescer.isDuplicateVisualMathPrefix(
            mathMLText: "Y",
            followingText: "Y error or certain mid-CZ Pauli faults"
        ),
        "Should detect single-letter inline KaTeX Y duplicate"
    )
    expect(
        InlineBlockCoalescer.isDuplicateVisualMathPrefix(
            mathMLText: "→",
            followingText: "→ DEM (Stim): When we call"
        ),
        "Should detect single-operator inline KaTeX → duplicate"
    )
    expect(
        InlineBlockCoalescer.isDuplicateVisualMathPrefix(
            mathMLText: "w\ne\n=\nln\n\u{2061}\n\u{2009}\u{2063}\n(\n1\n−\np\ne\np\ne\n)",
            followingText: "\nw \ne\n\u{200b}\t\n =ln( \np \ne\n\u{200b}\t\n \n1−p \ne\n\u{200b}\t\n \n\u{200b}\t\n )"
        ),
        "Should detect WebKit KaTeX display-math fraction duplicate despite vlist denominator-first order"
    )
    // Pure native MathML (no `.katex-html` duplicate) must NOT false-positive
    expect(
        !InlineBlockCoalescer.isDuplicateVisualMathPrefix(mathMLText: "a", followingText: " and b"),
        "Pure MathML 'a' followed by ' and b' must NOT be treated as duplicate"
    )
    expect(
        !InlineBlockCoalescer.isDuplicateVisualMathPrefix(mathMLText: "a", followingText: "and b"),
        "Pure MathML 'a' followed by 'and b' (alnum continuation) must NOT be treated as duplicate"
    )
    expect(
        !InlineBlockCoalescer.isDuplicateVisualMathPrefix(mathMLText: "L=La+DTLsD", followingText: " (and thus "),
        "Chromium/pure MathML followed by prose must NOT be treated as duplicate"
    )
    expect(
        !InlineBlockCoalescer.isDuplicateVisualMathPrefix(mathMLText: "𝑁", followingText: "-cell 1D realizations"),
        "Pure MathML N followed by -cell must NOT be treated as duplicate"
    )

    // Copied KaTeX text deduplication (ClipboardAdapter path, exact OpenResearch user repro)
    let copiedOpenResearch = """
    One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (
    O
    (
    n
    2
    )
    O(n 
    2
     ) per measurement) to get a valid noiseless reference measurement record.
    """
    let dedupCopied = InlineBlockCoalescer.deduplicateCopiedKaTeXMath(copiedOpenResearch)
    let segForKatex = SentenceSegmenter()
    let dedupSlices = segForKatex.segment(dedupCopied)
    expect(dedupSlices.count == 1, "Deduplicated OpenResearch copy-paste must stay 1 sentence, got \(dedupSlices.count): \(dedupSlices.map(\.spokenText))")
    expect(
        dedupSlices.first?.spokenText == "One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (O(n 2) per measurement) to get a valid noiseless reference measurement record.",
        "Deduplicated OpenResearch spokenText mismatch: \(dedupSlices.first?.spokenText ?? "nil")"
    )

    // Ordinary vertical list / repeated words must NOT be mangled by KaTeX deduplication
    let normalLines = "Yes\nYes, I agree.\nAlpha\nBeta\nGamma"
    expect(
        InlineBlockCoalescer.deduplicateCopiedKaTeXMath(normalLines) == normalLines,
        "Ordinary prose lines must not be altered by KaTeX deduplicator"
    )

    // SentenceSegmenter must keep KaTeX `.katex-html` vlist formulas intact as single sentences
    // while preserving exact UTF-16 ranges for word highlighting.
    let katexSamples: [(raw: String, expectedSpoken: String)] = [
        (
            "1. One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (O(n \n2\n ) per measurement) to get a valid noiseless reference measurement record.",
            "1. One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (O(n 2) per measurement) to get a valid noiseless reference measurement record."
        ),
        (
            "Each shot is just two bits (x \nq\n\u{200b}\t\n ,z \nq\n\u{200b}\t\n ) per qubit—the Pauli error frame.",
            "Each shot is just two bits (x q,z q) per qubit—the Pauli error frame."
        ),
        (
            "1. the probability p \ne\n\u{200b}\t\n  that the mechanism fires,",
            "1. the probability p e that the mechanism fires,"
        ),
        (
            "3. whether it flips the logical observable (L \n0\n\u{200b}\t\n ).",
            "3. whether it flips the logical observable (L 0)."
        ),
        (
            "\np \nmerged\n\u{200b}\t\n =p \n1\n\u{200b}\t\n (1−p \n2\n\u{200b}\t\n )+p \n2\n\u{200b}\t\n (1−p \n1\n\u{200b}\t\n ).",
            "p merged =p 1 (1−p 2)+p 2 (1−p 1)."
        ),
        (
            "\nw \ne\n\u{200b}\t\n =ln( \np \ne\n\u{200b}\t\n \n1−p \ne\n\u{200b}\t\n \n\u{200b}\t\n )",
            "w e =ln( p e 1−p e)"
        )
    ]
    for sample in katexSamples {
        let slices = segForKatex.segment(sample.raw)
        expect(slices.count == 1, "Expected 1 sentence for KaTeX sample, got \(slices.count): \(slices.map(\.spokenText))")
        if let first = slices.first {
            expect((sample.raw as NSString).substring(with: first.utf16Range) == first.displayText, "KaTeX UTF-16 round-trip mismatch")
            expect(first.spokenText == sample.expectedSpoken, "KaTeX spokenText mismatch:\n  got:      \(first.spokenText)\n  expected: \(sample.expectedSpoken)")
        }
    }
}

// MARK: - 4. ReadingEngine Serial Synthesis & Table Lookahead

final class MockSerialTTSProvider: TTSProvider, @unchecked Sendable {
    let displayName = "MockTTS"
    private let lock = NSLock()
    private var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var synthesizedTexts: [String] = []
    private let delayNanos: UInt64
    private let audioDurationSeconds: Double

    init(delayMs: UInt64 = 40, audioDurationSeconds: Double = 0.6) {
        self.delayNanos = delayMs * 1_000_000
        self.audioDurationSeconds = audioDurationSeconds
    }

    func checkHealth() async -> Bool { true }
    func fetchVoices() async throws -> [VoiceDescriptor] { [] }

    func synthesize(text: String, voice: String, speed: Double) async throws -> SynthesizedAudio {
        lock.withLock {
            inFlight += 1
            if inFlight > maxInFlight { maxInFlight = inFlight }
            synthesizedTexts.append(text)
        }
        defer {
            lock.withLock {
                inFlight -= 1
            }
        }

        try await Task.sleep(nanoseconds: delayNanos)
        let samples = Int(24_000 * audioDurationSeconds)
        let pcm = Data(count: samples * MemoryLayout<Int16>.size)
        return SynthesizedAudio(
            pcmData: pcm,
            sampleRate: 24_000,
            timestamps: [WordTimestamp(word: text, startTime: 0.0, endTime: audioDurationSeconds)]
        )
    }
}

final class MockTableSession: DocumentSession {
    let appInfo = CapturedAppInfo(pid: 99, bundleIdentifier: "com.mock.test", localizedName: "Mock")
    let adapterName = "MockAdapter"
    let initialSentences: [SentenceUnit]
    private var remainingCells: [String]

    init(initial: [String], tableCells: [String]) {
        self.initialSentences = initial.map { SentenceUnit(displayText: $0, spokenText: $0) }
        self.remainingCells = tableCells
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        guard !remainingCells.isEmpty else { return .stopped(.endOfDocument) }
        let next = remainingCells.removeFirst()
        return .sentences([SentenceUnit(displayText: next, spokenText: next, isContinued: true)])
    }
}

struct MockAdapter: DocumentAdapter {
    let name = "MockAdapter"
    let priority = 100
    let session: DocumentSession
    func canHandle(app: CapturedAppInfo) -> Bool { true }
    func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? { session }
}

runSuite("ReadingEngine Serial Queue & Table Lookahead") {
    let provider = MockSerialTTSProvider(delayMs: 35, audioDurationSeconds: 0.8)
    let tableCells = [
        "Video generator",
        "World model",
        "Goal",
        "Pixels",
        "Output",
        "Conditioning",
        "Latency"
    ]
    let session = MockTableSession(
        initial: ["How they differ from video generators."],
        tableCells: tableCells
    )
    let capture = CaptureManager(adapters: [MockAdapter(session: session)])
    let doneSem = DispatchSemaphore(value: 0)

    Task { @MainActor in
        let engine = ReadingEngine(
            settings: .default,
            captureManager: capture,
            ttsProvider: provider
        )
        engine.startCapturingAndReading()
        // Wait ~500ms while sentence #0 plays (800ms) so background lookahead prefetches short table cells
        try? await Task.sleep(nanoseconds: 500_000_000)
        engine.stop()
        doneSem.signal()
    }

    // Pump main run loop so @MainActor tasks execute cleanly
    let deadline = Date().addingTimeInterval(3.0)
    while doneSem.wait(timeout: .now()) == .timedOut && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    expect(provider.maxInFlight == 1, "TTS requests must be strictly serial (maxInFlight=1), got \(provider.maxInFlight)")
    expect(provider.synthesizedTexts.first == "How they differ from video generators.", "First synthesized sentence mismatch: \(provider.synthesizedTexts.first ?? "nil")")
    expect(provider.synthesizedTexts.count >= 5, "Short table cells should prefetch >2 units ahead (char-budget lookahead), got \(provider.synthesizedTexts.count): \(provider.synthesizedTexts)")
}

// MARK: - 5. SelectionFingerprint, AX-First Probe, and Hotkey Pause/Resume/Restart

final class MockFingerprintedSession: DocumentSession {
    let appInfo: CapturedAppInfo
    let adapterName = "MockFPAdapter"
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?

    init(
        appInfo: CapturedAppInfo = CapturedAppInfo(pid: 42, bundleIdentifier: "com.apple.Safari", localizedName: "Safari"),
        sentences: [String],
        rawSelection: String,
        range: NSRange? = nil
    ) {
        self.appInfo = appInfo
        self.initialSentences = sentences.map { SentenceUnit(displayText: $0, spokenText: $0) }
        self.selectionFingerprint = SelectionFingerprint(
            appPID: appInfo.pid,
            bundleIdentifier: appInfo.bundleIdentifier,
            rawText: rawSelection,
            utf16Range: range
        )
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        .stopped(.endOfDocument)
    }
}

final class MockScriptedAdapter: DocumentAdapter {
    let name: String
    let priority: Int
    let isIntrusiveFallback: Bool
    var captureHandler: () -> DocumentSession?
    var probeHandler: (SelectionFingerprint?) -> SelectionProbeResult
    var probeCallCount = 0

    init(
        name: String,
        priority: Int,
        isIntrusiveFallback: Bool = false,
        captureHandler: @escaping () -> DocumentSession? = { nil },
        probeHandler: @escaping (SelectionFingerprint?) -> SelectionProbeResult = { _ in .unsupported }
    ) {
        self.name = name
        self.priority = priority
        self.isIntrusiveFallback = isIntrusiveFallback
        self.captureHandler = captureHandler
        self.probeHandler = probeHandler
    }

    func canHandle(app: CapturedAppInfo) -> Bool { true }
    func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        captureHandler()
    }
    func probeSelection(
        app: CapturedAppInfo,
        settings: ReaderSettings,
        existingFingerprint: SelectionFingerprint?
    ) -> SelectionProbeResult {
        probeCallCount += 1
        return probeHandler(existingFingerprint)
    }
}

runSuite("SelectionFingerprint & AX-First CaptureManager Probe") {
    let fp1 = SelectionFingerprint(appPID: 10, bundleIdentifier: "com.apple.Safari", rawText: "Hello   world\n", utf16Range: NSRange(location: 5, length: 11))
    let fp1Same = SelectionFingerprint(appPID: 10, bundleIdentifier: "com.apple.Safari", rawText: "Hello\u{FFFC} world", utf16Range: NSRange(location: 5, length: 11))
    let fpDiffRange = SelectionFingerprint(appPID: 10, bundleIdentifier: "com.apple.Safari", rawText: "Hello world", utf16Range: NSRange(location: 120, length: 11))
    let fpDiffApp = SelectionFingerprint(appPID: 11, bundleIdentifier: "com.apple.Safari", rawText: "Hello world", utf16Range: NSRange(location: 5, length: 11))
    let fpDiffText = SelectionFingerprint(appPID: 10, bundleIdentifier: "com.apple.Safari", rawText: "Other text", utf16Range: NSRange(location: 5, length: 10))

    expect(fp1 == fp1Same, "Whitespace/ORC-normalized identical selection should match")
    expect(fp1 != fpDiffRange, "Same text at different range must not match")
    expect(fp1 != fpDiffApp, "Different app PID must not match")
    expect(fp1 != fpDiffText, "Different text must not match")

    let app = CapturedAppInfo(pid: 10, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")

    // Case 1: AX adapter confirms empty -> intrusive fallback MUST NOT run
    let axEmpty = MockScriptedAdapter(name: "AXMarker", priority: 50, probeHandler: { _ in .confirmedEmpty })
    let fallback1 = MockScriptedAdapter(
        name: "Clipboard",
        priority: 10,
        isIntrusiveFallback: true,
        probeHandler: { _ in .captured(MockFingerprintedSession(sentences: ["Should not run"], rawSelection: "Should not run")) }
    )
    let mgr1 = CaptureManager(adapters: [axEmpty, fallback1])
    let res1 = mgr1.probeSelection(from: app, settings: .default, existingFingerprint: fp1)
    expect(res1 == nil, "AX confirmedEmpty should return nil")
    expect(fallback1.probeCallCount == 0, "Intrusive fallback must be skipped when AX confirms empty, got \(fallback1.probeCallCount)")

    // Case 2: High-priority AX confirms empty, lower-priority AX captures (e.g. Safari URL bar) -> captures without fallback
    let urlBarSession = MockFingerprintedSession(sentences: ["URL bar text"], rawSelection: "URL bar text")
    let axRangeHit = MockScriptedAdapter(name: "AXRange", priority: 30, probeHandler: { _ in .captured(urlBarSession) })
    let fallback2 = MockScriptedAdapter(name: "Clipboard", priority: 10, isIntrusiveFallback: true)
    let mgr2 = CaptureManager(adapters: [axEmpty, axRangeHit, fallback2])
    let res2 = mgr2.probeSelection(from: app, settings: .default, existingFingerprint: fp1)
    expect(res2?.initialSentences.first?.displayText == "URL bar text", "Secondary AX adapter should capture even if first AX adapter confirmed empty")
    expect(fallback2.probeCallCount == 0, "Intrusive fallback must not run when secondary AX captured")

    // Case 3: Both AX adapters unsupported (e.g. Zotero PDF) -> intrusive fallback runs
    let axUnsupported = MockScriptedAdapter(name: "AXMarker", priority: 50, probeHandler: { _ in .unsupported })
    let pdfSession = MockFingerprintedSession(sentences: ["PDF selection"], rawSelection: "PDF selection")
    let fallback3 = MockScriptedAdapter(name: "Clipboard", priority: 10, isIntrusiveFallback: true, probeHandler: { _ in .captured(pdfSession) })
    let mgr3 = CaptureManager(adapters: [axUnsupported, fallback3])
    let res3 = mgr3.probeSelection(from: app, settings: .default, existingFingerprint: fp1)
    expect(res3?.initialSentences.first?.displayText == "PDF selection", "Fallback should capture when AX is unsupported")
    expect(fallback3.probeCallCount == 1, "Fallback should be invoked once when AX is unsupported")
}

runSuite("ReadingEngine Hotkey Pause / Resume / Restart / Loading-Pause / Expiration") {
    let provider = MockSerialTTSProvider(delayMs: 30, audioDurationSeconds: 1.5)
    let sessionA = MockFingerprintedSession(
        sentences: ["Alpha sentence one.", "Alpha sentence two."],
        rawSelection: "Alpha sentence one.",
        range: NSRange(location: 0, length: 19)
    )
    let sessionB = MockFingerprintedSession(
        sentences: ["Beta brand new passage."],
        rawSelection: "Beta brand new passage.",
        range: NSRange(location: 200, length: 23)
    )
    let sessionC = MockFingerprintedSession(
        sentences: ["Gamma direct jump while speaking."],
        rawSelection: "Gamma direct jump while speaking.",
        range: NSRange(location: 400, length: 33)
    )

    var nextProbeBehavior: (SelectionFingerprint?) -> SelectionProbeResult = { _ in .confirmedEmpty }
    let axAdapter = MockScriptedAdapter(
        name: "MockAX",
        priority: 50,
        captureHandler: { sessionA },
        probeHandler: { fp in nextProbeBehavior(fp) }
    )
    let fallbackAdapter = MockScriptedAdapter(
        name: "MockClipboard",
        priority: 10,
        isIntrusiveFallback: true,
        probeHandler: { _ in .captured(sessionB) }
    )

    let capture = CaptureManager(adapters: [axAdapter, fallbackAdapter])
    let doneSem = DispatchSemaphore(value: 0)

    var stateAfterFirstPause: SessionState = .idle
    var stateAfterUnchangedResume: SessionState = .idle
    var sentenceAfterUnchangedResume: String?
    var stateAfterEmptyResume: SessionState = .idle
    var sentenceAfterEmptyResume: String?
    var fallbackCallsDuringEmptyResume = -1
    var sentenceAfterNewSelectionRestart: String?
    var sentenceAfterDirectSpeakingJump: String?
    var sawPausedDuringDirectJump = false
    var stateAfterLoadingPause: SessionState = .idle
    var stateAfterLoadingResume: SessionState = .idle
    var sentenceAfterLoadingDirectJump: String?
    var stateAfterExpiration: SessionState = .speaking

    Task { @MainActor in
        let engine = ReadingEngine(
            settings: .default,
            captureManager: capture,
            ttsProvider: provider
        )
        engine.pauseExpirationInterval = 60

        var lastSnap: PlaybackSnapshot?
        var trackPaused = false
        engine.addObserver { snap in
            lastSnap = snap
            if trackPaused && snap.state == .paused {
                sawPausedDuringDirectJump = true
            }
        }

        // 1. Start reading session A -> wait until speaking -> pause via hotkey (unchanged selection)
        nextProbeBehavior = { fp in
            if fp == sessionA.selectionFingerprint { return .unchanged }
            return .confirmedEmpty
        }
        engine.toggleReadingFromHotkey()
        try? await Task.sleep(nanoseconds: 120_000_000)
        engine.toggleReadingFromHotkey()
        stateAfterFirstPause = engine.state

        // 2. Press hotkey while original selection is still highlighted (.unchanged) -> must RESUME session A
        engine.toggleReadingFromHotkey()
        try? await Task.sleep(nanoseconds: 50_000_000)
        stateAfterUnchangedResume = engine.state
        sentenceAfterUnchangedResume = lastSnap?.sentence?.displayText

        // 3. Pause again, clear selection (.confirmedEmpty) -> hotkey must RESUME without invoking fallback
        nextProbeBehavior = { _ in .confirmedEmpty }
        engine.toggleReadingFromHotkey()
        engine.toggleReadingFromHotkey()
        try? await Task.sleep(nanoseconds: 50_000_000)
        stateAfterEmptyResume = engine.state
        sentenceAfterEmptyResume = lastSnap?.sentence?.displayText
        fallbackCallsDuringEmptyResume = fallbackAdapter.probeCallCount

        // 4. Pause again, select NEW passage B -> hotkey must RESTART with session B
        engine.toggleReadingFromHotkey()
        nextProbeBehavior = { _ in .captured(sessionB) }
        engine.toggleReadingFromHotkey()
        try? await Task.sleep(nanoseconds: 140_000_000)
        sentenceAfterNewSelectionRestart = lastSnap?.sentence?.displayText

        // 4b. While actively SPEAKING session B, select NEW passage C -> single hotkey press jumps straight to C (no .paused)
        trackPaused = true
        nextProbeBehavior = { _ in .captured(sessionC) }
        engine.toggleReadingFromHotkey()
        try? await Task.sleep(nanoseconds: 140_000_000)
        trackPaused = false
        sentenceAfterDirectSpeakingJump = lastSnap?.sentence?.displayText

        // 5. Stop, test pausing mid-.loading (slow synthesis) then resuming
        engine.stop()
        let slowProvider = MockSerialTTSProvider(delayMs: 120, audioDurationSeconds: 1.0)
        let slowEngine = ReadingEngine(
            settings: .default,
            captureManager: capture,
            ttsProvider: slowProvider
        )
        slowEngine.pauseExpirationInterval = 0.15
        var slowLastSnap: PlaybackSnapshot?
        slowEngine.addObserver { snap in slowLastSnap = snap }

        nextProbeBehavior = { _ in .confirmedEmpty }
        slowEngine.toggleReadingFromHotkey() // enters .loading immediately
        try? await Task.sleep(nanoseconds: 25_000_000)
        slowEngine.toggleReadingFromHotkey() // pause during .loading (no new selection)
        stateAfterLoadingPause = slowEngine.state

        slowEngine.toggleReadingFromHotkey() // resume -> finishes synthesis & enters .speaking
        try? await Task.sleep(nanoseconds: 180_000_000)
        stateAfterLoadingResume = slowEngine.state

        // 5b. Restart into .loading, then press hotkey with NEW selection C -> jumps straight to C
        slowEngine.stop()
        slowEngine.toggleReadingFromHotkey() // enters .loading for session A
        try? await Task.sleep(nanoseconds: 20_000_000)
        nextProbeBehavior = { _ in .captured(sessionC) }
        slowEngine.toggleReadingFromHotkey() // direct jump during .loading
        try? await Task.sleep(nanoseconds: 200_000_000)
        sentenceAfterLoadingDirectJump = slowLastSnap?.sentence?.displayText

        // 6. Pause (no new selection) and verify auto-expiration back to .idle
        nextProbeBehavior = { _ in .confirmedEmpty }
        slowEngine.toggleReadingFromHotkey()
        try? await Task.sleep(nanoseconds: 280_000_000)
        stateAfterExpiration = slowEngine.state

        engine.stop()
        slowEngine.stop()
        doneSem.signal()
    }

    let deadline = Date().addingTimeInterval(6.0)
    while doneSem.wait(timeout: .now()) == .timedOut && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    expect(stateAfterFirstPause == .paused, "Hotkey during .speaking with unchanged selection must pause, got \(stateAfterFirstPause)")
    expect(stateAfterUnchangedResume == .speaking, "Hotkey with unchanged selection must resume to .speaking, got \(stateAfterUnchangedResume)")
    expect(sentenceAfterUnchangedResume == "Alpha sentence one.", "Unchanged selection resume must keep session A, got \(sentenceAfterUnchangedResume ?? "nil")")
    expect(stateAfterEmptyResume == .speaking, "Hotkey with empty AX selection must resume to .speaking, got \(stateAfterEmptyResume)")
    expect(sentenceAfterEmptyResume == "Alpha sentence one.", "Empty selection resume must keep session A, got \(sentenceAfterEmptyResume ?? "nil")")
    expect(fallbackCallsDuringEmptyResume == 0, "Clipboard fallback must not run when AX confirms empty, got \(fallbackCallsDuringEmptyResume)")
    expect(sentenceAfterNewSelectionRestart == "Beta brand new passage.", "New selection while paused must restart with session B, got \(sentenceAfterNewSelectionRestart ?? "nil")")
    expect(sentenceAfterDirectSpeakingJump == "Gamma direct jump while speaking.", "New selection while speaking must jump straight to session C, got \(sentenceAfterDirectSpeakingJump ?? "nil")")
    expect(!sawPausedDuringDirectJump, "Direct jump while speaking must not emit intermediate .paused state")
    expect(stateAfterLoadingPause == .paused, "Hotkey during .loading with no new selection must enter .paused, got \(stateAfterLoadingPause)")
    expect(stateAfterLoadingResume == .speaking, "Resuming from loading-pause must enter .speaking, got \(stateAfterLoadingResume)")
    expect(sentenceAfterLoadingDirectJump == "Gamma direct jump while speaking.", "New selection during .loading must jump straight to session C, got \(sentenceAfterLoadingDirectJump ?? "nil")")
    expect(stateAfterExpiration == .idle, "Paused session must auto-expire back to .idle, got \(stateAfterExpiration)")
}

// MARK: - 6. Gecko TextMarkerCapabilities & Zotero llm-for-zotero ContentFilter / Coalescing

runSuite("Gecko Capabilities & llm-for-zotero Boundaries") {
    // Empty parameterized attribute list falls back cleanly to standard WebKit/Chromium behavior
    let emptyCaps = TextMarkerCapabilities(parameterizedAttributes: [])
    expect(emptyCaps == .standard, "Empty param attrs should yield .standard")
    expect(!emptyCaps.isGeckoStyle, ".standard must not be flagged as Gecko-style")

    // Safari / Chromium advertise NextParagraphEnd + NextWordEnd (and Chromium also advertises
    // a per-node-local AXIndexForTextMarker, which must NOT be treated as a global document index)
    let chromiumCaps = TextMarkerCapabilities(parameterizedAttributes: [
        "AXNextParagraphEndTextMarkerForTextMarker",
        "AXParagraphTextMarkerRangeForTextMarker",
        "AXNextWordEndTextMarkerForTextMarker",
        "AXRightWordTextMarkerRangeForTextMarker",
        "AXIndexForTextMarker",
        "AXStringForTextMarkerRange",
        "AXBoundsForTextMarkerRange"
    ])
    expect(!chromiumCaps.preferParagraphRange, "Chromium should keep AXNextParagraphEndTextMarkerForTextMarker")
    expect(!chromiumCaps.preferRightWordRange, "Chromium should keep AXNextWordEndTextMarkerForTextMarker")
    expect(!chromiumCaps.isGeckoStyle, "Chromium must not be flagged as Gecko-style")
    expect(!chromiumCaps.supportsIndexForMarker, "Chromium AXIndexForTextMarker is node-local and must not be enabled as global index")

    // Gecko (Zotero, Firefox) omits NextParagraphEnd & NextWordEnd and exposes range-based attributes + index
    let geckoCaps = TextMarkerCapabilities(parameterizedAttributes: [
        "AXParagraphTextMarkerRangeForTextMarker",
        "AXRightWordTextMarkerRangeForTextMarker",
        "AXLeftWordTextMarkerRangeForTextMarker",
        "AXNextTextMarkerForTextMarker",
        "AXPreviousTextMarkerForTextMarker",
        "AXIndexForTextMarker",
        "AXTextMarkerRangeForUnorderedTextMarkers",
        "AXStringForTextMarkerRange",
        "AXBoundsForTextMarkerRange",
        "AXUIElementForTextMarker"
    ])
    expect(geckoCaps.preferParagraphRange, "Gecko must prefer AXParagraphTextMarkerRangeForTextMarker")
    expect(geckoCaps.preferRightWordRange, "Gecko must prefer AXRightWordTextMarkerRangeForTextMarker")
    expect(geckoCaps.supportsIndexForMarker, "Gecko should detect AXIndexForTextMarker")
    expect(geckoCaps.supportsUnorderedRange, "Gecko should detect AXTextMarkerRangeForUnorderedTextMarkers")
    expect(geckoCaps.isGeckoStyle, "Gecko must be flagged as Gecko-style")

    // Zotero #main-window exposes only AXReplaceRangeWithText (must not be mistaken for full bounds/string target)
    let mainWinCaps = TextMarkerCapabilities(parameterizedAttributes: ["AXReplaceRangeWithText"])
    expect(!mainWinCaps.supportsStringForRange && !mainWinCaps.supportsBoundsForRange, "Zotero #main-window lacks string/bounds support")

    // InputAreaStopRule scoping for llm-for-zotero (where Gecko leaves AXDOMClassList empty)
    let filter = ContentFilter()
    let zoteroApp = CapturedAppInfo(pid: 7, bundleIdentifier: "org.zotero.zotero", localizedName: "Zotero")
    let chatOrigin = [
        AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-chat-box"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-chat-shell"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-main"),
        AXNodeDescriptor(role: "AXWindow", subrole: "AXStandardWindow")
    ]

    expect(
        filter.evaluate(
            text: "What you actually remember six months later are community nicknames.",
            ancestors: chatOrigin,
            originAncestors: chatOrigin,
            appInfo: zoteroApp,
            settings: .default
        ) == .read,
        "Following paragraph inside #llm-chat-box must be .read"
    )

    // Deeply nested MathML truncated before reaching #llm-chat-box / outer frame must NOT falsely stop
    let truncatedMathAncestors = [
        AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathRow"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath")
    ]
    expect(
        filter.evaluate(
            text: "ZZ",
            ancestors: truncatedMathAncestors,
            originAncestors: chatOrigin,
            appInfo: zoteroApp,
            settings: .default
        ) == .read,
        "Truncated ancestor chain inside deep MathML must not trigger out-of-container stop"
    )

    // Stepping outside #llm-chat-box into #llm-status / #llm-compose-area / Zotero #info-box must stop cleanly
    let statusAncestors = [
        AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-status"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-main")
    ]
    expect(
        filter.evaluate(
            text: "No active paper context. Type / to add papers.",
            ancestors: statusAncestors,
            originAncestors: chatOrigin,
            appInfo: zoteroApp,
            settings: .default
        ) == .stop(.containerBoundaryReached),
        "Leaving #llm-chat-box into #llm-status must stop cleanly"
    )

    let infoBoxAncestors = [
        AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "info-box"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "zotero-view-item")
    ]
    expect(
        filter.evaluate(
            text: "Citation Key",
            ancestors: infoBoxAncestors,
            originAncestors: chatOrigin,
            appInfo: zoteroApp,
            settings: .default
        ) == .stop(.containerBoundaryReached),
        "Leaving #llm-chat-box into Zotero #info-box must stop cleanly"
    )

    let jumpNavAncestors = [
        AXNodeDescriptor(role: "AXButton", subrole: "AXUnknown", title: "Jump to query 1"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkNavigation"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-chat-shell"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-main")
    ]
    expect(
        filter.evaluate(
            text: "\u{FFFC}\u{FFFC}",
            ancestors: jumpNavAncestors,
            originAncestors: chatOrigin,
            appInfo: zoteroApp,
            settings: .default
        ) == .stop(.containerBoundaryReached),
        "Leaving #llm-chat-box into #llm-chat-shell jump nav must stop cleanly"
    )

    // Starting directly inside #llm-status must NOT self-stop
    expect(
        filter.evaluate(
            text: "No active paper context.",
            ancestors: statusAncestors,
            originAncestors: statusAncestors,
            appInfo: zoteroApp,
            settings: .default
        ) == .read,
        "Selection originating inside #llm-status should remain readable"
    )

    // Inline math inside a Gecko list item (AXUnknown subroles, no AXDOMClassList) includes <li> through bare KaTeX wrappers
    let geckoLi = AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown")
    let geckoKatexSpan = AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown")
    let geckoList = AXNodeDescriptor(role: "AXList", subrole: "AXContentList")
    let geckoMathInLi = [
        AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathOperator"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXMathRow"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"),
        geckoKatexSpan, // <span class="katex-mathml"> (no AXDOMClassList in Gecko)
        geckoKatexSpan, // <span class="katex">
        geckoLi,        // <li>
        geckoList
    ]
    expect(
        InlineBlockCoalescer.enclosingBlockIndex(in: geckoMathInLi) == 4,
        "Primary enclosing block stops at first bare AXGroup above AXDocumentMath"
    )
    expect(
        InlineBlockCoalescer.candidateBlockIndices(in: geckoMathInLi) == [4, 5, 6],
        "Gecko inline math candidateBlockIndices should reach <li> at index 6 without crossing AXList at 7, got \(InlineBlockCoalescer.candidateBlockIndices(in: geckoMathInLi))"
    )

    // Slack wraps its entire virtualized message list in `AXList.sr-only`; subsequent messages sharing that
    // list container must still be `.read`, while inner `.sr-only` UI chrome remains `.skip`.
    let slackApp = CapturedAppInfo(pid: 8, bundleIdentifier: "com.tinyspeck.slackmacgap", localizedName: "Slack")
    let slackMsgOrigin = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["p-rich_text_section"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["c-message_kit__actions"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["c-virtual_list__item"]),
        AXNodeDescriptor(role: "AXList", subrole: "AXContentList", domClasses: ["sr-only"]),
        AXNodeDescriptor(role: "AXWebArea")
    ]
    let slackNextMsg = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["c-message_kit__actions"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["c-virtual_list__item"]),
        AXNodeDescriptor(role: "AXList", subrole: "AXContentList", domClasses: ["sr-only"]),
        AXNodeDescriptor(role: "AXWebArea")
    ]
    expect(
        filter.evaluate(
            text: "Following Slack message body.",
            ancestors: slackNextMsg,
            originAncestors: slackMsgOrigin,
            appInfo: slackApp,
            settings: .default
        ) == .read,
        "Subsequent Slack message inside shared AXList.sr-only must be .read"
    )
    let slackInnerHidden = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["sr-only"]),
        AXNodeDescriptor(role: "AXList", subrole: "AXContentList", domClasses: ["sr-only"]),
        AXNodeDescriptor(role: "AXWebArea")
    ]
    if case .skip = filter.evaluate(
        text: "Screen reader label",
        ancestors: slackInnerHidden,
        originAncestors: slackMsgOrigin,
        appInfo: slackApp,
        settings: .default
    ) {
        expect(true, "Inner .sr-only element in Slack skipped")
    } else {
        expect(false, "Inner .sr-only chrome inside Slack must still be skipped")
    }

    // Origin-relative invariant: Obsidian (.cm-content) prose must NOT self-stop on CodeBlockStopRule,
    // while entering a new `.language-python` fenced code block inside Obsidian MUST still stop.
    let obsidianApp = CapturedAppInfo(pid: 9, bundleIdentifier: "md.obsidian", localizedName: "Obsidian")
    let obsidianOrigin = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-line"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-content"]),
        AXNodeDescriptor(role: "AXWebArea")
    ]
    let obsidianNextLine = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-line"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-content"]),
        AXNodeDescriptor(role: "AXWebArea")
    ]
    expect(
        filter.evaluate(
            text: "Second Markdown paragraph in Obsidian.",
            ancestors: obsidianNextLine,
            originAncestors: obsidianOrigin,
            appInfo: obsidianApp,
            settings: .default
        ) == .read,
        "Obsidian prose inside inherited .cm-content must be .read"
    )
    let obsidianCodeLine = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["language-python"]),
        AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-content"]),
        AXNodeDescriptor(role: "AXWebArea")
    ]
    expect(
        filter.evaluate(
            text: "import numpy as np",
            ancestors: obsidianCodeLine,
            originAncestors: obsidianOrigin,
            appInfo: obsidianApp,
            settings: .default
        ) == .stop(.codeBlockEncountered),
        "Entering a new .language-python block inside Obsidian must still stop"
    )

    // Origin-relative invariant: starting inside an AXLandmarkComplementary sidebar or AXTabGroup
    // must keep reading inside that container while still skipping buttons inside it.
    let sidebarApp = CapturedAppInfo(pid: 10, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
    let sidebarOrigin = [
        AXNodeDescriptor(role: "AXStaticText"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkComplementary"),
        AXNodeDescriptor(role: "AXTabGroup")
    ]
    expect(
        filter.evaluate(
            text: "Next paragraph in sidebar.",
            ancestors: sidebarOrigin,
            originAncestors: sidebarOrigin,
            appInfo: sidebarApp,
            settings: .default
        ) == .read,
        "Continuation inside inherited AXLandmarkComplementary/AXTabGroup must be .read"
    )
    let sidebarButton = [
        AXNodeDescriptor(role: "AXButton"),
        AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkComplementary"),
        AXNodeDescriptor(role: "AXTabGroup")
    ]
    if case .skip = filter.evaluate(
        text: "Close",
        ancestors: sidebarButton,
        originAncestors: sidebarOrigin,
        appInfo: sidebarApp,
        settings: .default
    ) {
        expect(true, "Button inside inherited sidebar still skipped")
    } else {
        expect(false, "AXButton inside inherited sidebar must still be skipped")
    }
}

// MARK: - 7. Continuation Generation Race & Async Capture Cancellation

final class SlowContinuationSession: DocumentSession {
    let appInfo = CapturedAppInfo(pid: 99, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
    let adapterName = "SlowCont"
    let initialSentences: [SentenceUnit]
    let selectionFingerprint: SelectionFingerprint?
    private let delayMs: UInt32
    private var nextChunks: [[String]]

    init(initial: [String], chunks: [[String]], delayMs: UInt32, fpText: String) {
        self.initialSentences = initial.map { SentenceUnit(displayText: $0) }
        self.nextChunks = chunks
        self.delayMs = delayMs
        self.selectionFingerprint = SelectionFingerprint(appPID: 99, bundleIdentifier: "com.apple.Safari", rawText: fpText)
    }

    func fetchNextChunk(settings: ReaderSettings) -> NextChunkResult {
        if delayMs > 0 { usleep(delayMs * 1000) }
        guard !nextChunks.isEmpty else { return .stopped(.endOfDocument) }
        let batch = nextChunks.removeFirst()
        return .sentences(batch.map { SentenceUnit(displayText: $0, isContinued: true) })
    }
}

final class SlowCaptureAdapter: DocumentAdapter {
    let name = "SlowCapture"
    let priority = 100
    let delayMs: UInt32
    let sessionProvider: () -> DocumentSession?

    init(delayMs: UInt32, sessionProvider: @escaping () -> DocumentSession?) {
        self.delayMs = delayMs
        self.sessionProvider = sessionProvider
    }

    func canHandle(app: CapturedAppInfo) -> Bool { true }
    func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
        if delayMs > 0 { usleep(delayMs * 1000) }
        return sessionProvider()
    }
}

runSuite("Continuation Generation Race & Async Capture Cancellation") {
    let doneSem = DispatchSemaphore(value: 0)
    var sessionBContinuedText: String?
    var stateAfterCancelledCapture: SessionState = .speaking

    Task { @MainActor in
        // 1. Async capture cancellation: pressing hotkey while capturing must cancel cleanly to .idle
        let slowCapture = CaptureManager(adapters: [
            SlowCaptureAdapter(delayMs: 120) {
                MockFingerprintedSession(sentences: ["Should never play."], rawSelection: "Should never play.")
            }
        ])
        let provider1 = MockSerialTTSProvider(delayMs: 20, audioDurationSeconds: 0.4)
        let cancelEngine = ReadingEngine(settings: .default, captureManager: slowCapture, ttsProvider: provider1)
        cancelEngine.toggleReadingFromHotkey() // enters .capturing asynchronously
        try? await Task.sleep(nanoseconds: 25_000_000)
        cancelEngine.toggleReadingFromHotkey() // cancels .capturing -> .idle
        try? await Task.sleep(nanoseconds: 160_000_000) // wait past slow capture completion
        stateAfterCancelledCapture = cancelEngine.state
        cancelEngine.stop()

        // 2. Continuation generation race: Session A has a slow in-flight fetchNextChunk when Session B starts;
        //    Session A's late completion must NOT reset Session B's continuation state or stop Session B.
        let sessionA = SlowContinuationSession(
            initial: ["Session A initial."],
            chunks: [["Session A stale continuation."]],
            delayMs: 140,
            fpText: "Session A"
        )
        let sessionB = SlowContinuationSession(
            initial: ["Session B initial."],
            chunks: [["Session B valid continuation."]],
            delayMs: 20,
            fpText: "Session B"
        )
        var currentSession: DocumentSession = sessionA
        let adapter = SlowCaptureAdapter(delayMs: 0) { currentSession }
        let provider2 = MockSerialTTSProvider(delayMs: 20, audioDurationSeconds: 0.15)
        let raceEngine = ReadingEngine(
            settings: .default,
            captureManager: CaptureManager(adapters: [adapter]),
            ttsProvider: provider2
        )
        var seenTexts: [String] = []
        raceEngine.addObserver { snap in
            if let t = snap.sentence?.displayText, seenTexts.last != t {
                seenTexts.append(t)
            }
        }

        raceEngine.startCapturingAndReading() // starts Session A + slow fetchNextChunk
        try? await Task.sleep(nanoseconds: 45_000_000)
        currentSession = sessionB
        raceEngine.startCapturingAndReading() // restarts immediately with Session B while A's fetch is in flight
        try? await Task.sleep(nanoseconds: 900_000_000)
        sessionBContinuedText = seenTexts.first(where: { $0 == "Session B valid continuation." })
        raceEngine.stop()
        doneSem.signal()
    }

    let deadline = Date().addingTimeInterval(5.0)
    while doneSem.wait(timeout: .now()) == .timedOut && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    expect(stateAfterCancelledCapture == .idle, "Cancelling during async .capturing must stay .idle even after capture completes, got \(stateAfterCancelledCapture)")
    expect(sessionBContinuedText == "Session B valid continuation.", "Session B must cleanly play its continuation despite Session A's late in-flight fetch, got \(sessionBContinuedText ?? "nil")")
}

// MARK: - 8. Speed Adjustment & Clamping

runSuite("Speed Adjustment & Clamping") {
    expect(ReaderSettings.clampedSpeed(0.10) == ReaderSettings.minSpeed, "Below-min speed must clamp to \(ReaderSettings.minSpeed)")
    expect(ReaderSettings.clampedSpeed(5.00) == ReaderSettings.maxSpeed, "Above-max speed must clamp to \(ReaderSettings.maxSpeed)")
    expect(ReaderSettings.clampedSpeed(1.0 + 0.1 + 0.1 + 0.1) == 1.3, "clampedSpeed must eliminate floating-point drift at 1.3")

    let doneSem = DispatchSemaphore(value: 0)
    var steppedUp: [Double] = []
    var ceilingValues: [Double] = []
    var afterReset: Double = 0
    var steppedDown: [Double] = []
    var floorExtra: Double = 0
    var intermediateStep: Double = 0

    Task { @MainActor in
        let engine = ReadingEngine(settings: .default, persistSettings: false)

        steppedUp.append(engine.adjustSpeed(by: ReaderSettings.speedStep))
        steppedUp.append(engine.adjustSpeed(by: ReaderSettings.speedStep))
        steppedUp.append(engine.adjustSpeed(by: ReaderSettings.speedStep))

        // Step repeatedly up to max ceiling
        for _ in 0..<15 {
            _ = engine.adjustSpeed(by: ReaderSettings.speedStep)
        }
        ceilingValues.append(engine.settings.speed)
        ceilingValues.append(engine.adjustSpeed(by: ReaderSettings.speedStep))

        afterReset = engine.resetSpeed()

        steppedDown.append(engine.adjustSpeed(by: -ReaderSettings.speedStep))
        steppedDown.append(engine.adjustSpeed(by: -ReaderSettings.speedStep))
        steppedDown.append(engine.adjustSpeed(by: -ReaderSettings.speedStep))
        floorExtra = engine.adjustSpeed(by: -ReaderSettings.speedStep)

        var customSettings = ReaderSettings.default
        customSettings.speed = 1.05
        let sliderEngine = ReadingEngine(settings: customSettings, persistSettings: false)
        intermediateStep = sliderEngine.adjustSpeed(by: ReaderSettings.speedStep)

        doneSem.signal()
    }

    let deadline = Date().addingTimeInterval(3.0)
    while doneSem.wait(timeout: .now()) == .timedOut && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    expect(steppedUp == [1.1, 1.2, 1.3], "Expected [1.1, 1.2, 1.3] stepping up from 1.0, got \(steppedUp)")
    expect(ceilingValues == [2.25, 2.25], "Expected ceiling clamp at [2.25, 2.25], got \(ceilingValues)")
    expect(afterReset == 1.0, "Expected resetSpeed() -> 1.0, got \(afterReset)")
    expect(steppedDown == [0.9, 0.8, 0.75], "Expected [0.9, 0.8, 0.75] stepping down from 1.0, got \(steppedDown)")
    expect(floorExtra == 0.75, "Expected extra decrement below min to stay at 0.75, got \(floorExtra)")
    expect(intermediateStep == 1.15, "Expected 1.05 + 0.10 -> 1.15, got \(intermediateStep)")
}

// MARK: - 9. Cross-Platform AX Stream Simulations (WebKit, Chromium/Electron, Gecko) & Optional Live TTS

let runLiveTTS = CommandLine.arguments.contains("--live-tts")
runPlatformSimulationSuites(liveTTS: runLiveTTS)

print("\nSummary: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
