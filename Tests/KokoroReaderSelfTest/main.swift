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

print("\nSummary: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
