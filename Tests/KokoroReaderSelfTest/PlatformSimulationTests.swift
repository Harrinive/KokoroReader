import Foundation
import CoreGraphics
import KokoroReaderCore

/// Drain a `DocumentSession` through `initialSentences` + repeated `fetchNextChunk` calls
/// (bounded to avoid infinite loops on regressions) and return every emitted sentence plus stop reason.
private func drainSession(
    _ session: DocumentSession,
    settings: ReaderSettings = .default,
    maxChunks: Int = 50
) -> (sentences: [SentenceUnit], stopReason: ContinuationStopReason?) {
    var all = session.initialSentences
    var stopReason: ContinuationStopReason? = nil
    for _ in 0..<maxChunks {
        switch session.fetchNextChunk(settings: settings) {
        case .sentences(let more):
            all.append(contentsOf: more)
        case .stopped(let reason):
            stopReason = reason
            return (all, stopReason)
        }
    }
    return (all, stopReason)
}

/// Helper to build a WebKit KaTeX inline equation sequence: `.katex-mathml` (`AXDocumentMath`
/// with `\n`-prefixed leaves and trailing zero-width boundary) immediately followed by `.katex-html`
/// fused with trailing prose.
private func webKitKaTeXInlineSegments(
    idBase: Int,
    mathTokens: [(text: String, subrole: String)],
    visualAndTail: String,
    enclosingAncestors: [SimNode],
    lineY: CGFloat
) -> [SimSegment] {
    let mathDoc = SimNode(idBase, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"))
    let mathRow = SimNode(idBase + 1, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathRow"))
    var segs: [SimSegment] = []
    for (i, tok) in mathTokens.enumerated() {
        let leaf = SimNode(idBase + 10 + i * 2, AXNodeDescriptor(role: "AXStaticText"))
        let wrapper = SimNode(idBase + 11 + i * 2, AXNodeDescriptor(role: "AXGroup", subrole: tok.subrole))
        let isLast = (i == mathTokens.count - 1)
        segs.append(SimSegment(
            tok.text,
            ancestors: [leaf, wrapper, mathRow, mathDoc] + enclosingAncestors,
            lineY: lineY,
            hasTrailingEmptyBoundary: isLast
        ))
    }
    let visualLeaf = SimNode(idBase + 99, AXNodeDescriptor(role: "AXStaticText"))
    segs.append(SimSegment(visualAndTail, ancestors: [visualLeaf] + enclosingAncestors, lineY: lineY))
    return segs
}

/// Realistic mock TTS provider that splits `spokenText` into per-word timestamps so tests can
/// exercise `ReadingEngine` + `WordAligner` + `TextMarkerAnchor.wordRects(for:)` end-to-end.
final class WordTimingMockTTSProvider: TTSProvider, @unchecked Sendable {
    let displayName = "WordTimingMockTTS"
    private let lock = NSLock()
    private(set) var spokenLog: [String] = []

    func checkHealth() async -> Bool { true }
    func fetchVoices() async throws -> [VoiceDescriptor] { [] }

    func synthesize(text: String, voice: String, speed: Double) async throws -> SynthesizedAudio {
        lock.withLock { spokenLog.append(text) }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var timestamps: [WordTimestamp] = []
        let step = 0.02
        for (i, w) in words.enumerated() {
            timestamps.append(WordTimestamp(
                word: w,
                startTime: Double(i) * step,
                endTime: Double(i + 1) * step
            ))
        }
        let duration = max(0.06, Double(words.count) * step)
        let samples = Int(24_000 * duration)
        return SynthesizedAudio(
            pcmData: Data(count: samples * MemoryLayout<Int16>.size),
            sampleRate: 24_000,
            timestamps: timestamps
        )
    }
}

/// Collects key representative `(label, sentence)` pairs across platforms for optional `--live-tts` checks.
private var liveTTSCandidates: [(label: String, unit: SentenceUnit)] = []

func runPlatformSimulationSuites(liveTTS: Bool) {
    liveTTSCandidates.removeAll()
    runWebKitOpenResearchSuite()
    runWebKitPureMathMLAndSafariSuite()
    runChromiumElectronAppsSuite()
    runGeckoZoteroSuite()
    runEndToEndReadingEngineSimulationSuite()
    if liveTTS {
        runLiveKokoroIntegrationSuite()
    }
}

// MARK: - Suite A: WebKit / OpenResearch KaTeX (Inline, Display, Fractions, Tables, Selection Modes)

private func runWebKitOpenResearchSuite() {
    runSuite("Platform Sim: WebKit / OpenResearch KaTeX") {
        let app = CapturedAppInfo(pid: 60200, bundleIdentifier: "org.alphaxiv.openresearch", localizedName: "OpenResearch")
        let adapter = TextMarkerAdapter()

        let webArea = SimNode(1, AXNodeDescriptor(role: "AXWebArea"))
        let article = SimNode(2, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentArticle", domClasses: ["absolute", "left-0"]))
        let list = SimNode(3, AXNodeDescriptor(role: "AXList", subrole: "AXContentList"))
        let li1 = SimNode(4, AXNodeDescriptor(role: "AXGroup"))
        let li2 = SimNode(5, AXNodeDescriptor(role: "AXGroup"))
        let li3 = SimNode(6, AXNodeDescriptor(role: "AXGroup"))
        let table = SimNode(7, AXNodeDescriptor(role: "AXTable"))
        let row = SimNode(8, AXNodeDescriptor(role: "AXRow"))
        let cell = SimNode(9, AXNodeDescriptor(role: "AXCell"))
        let composer = SimNode(10, AXNodeDescriptor(role: "AXTextArea", domClasses: ["cm-content", "cm-lineWrapping"]))
        let fileChipBtn = SimNode(11, AXNodeDescriptor(role: "AXButton", domClasses: ["file-chip"]))

        let li1Chain = [li1, list, article, webArea]
        let li2Chain = [li2, list, article, webArea]
        let li3Chain = [li3, list, article, webArea]

        func buildOpenResearchDoc() -> SimulatedDocumentBackend {
            var segs: [SimSegment] = []

            // Bullet 1: exact O(n^2) repro from OpenResearch
            segs.append(SimSegment(
                "1. One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (",
                ancestors: [SimNode(100, AXNodeDescriptor(role: "AXStaticText"))] + li1Chain,
                lineY: 160
            ))
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 200,
                mathTokens: [
                    ("\nO", "AXMathIdentifier"),
                    ("\n(", "AXMathFenceOperator"),
                    ("\nn", "AXMathIdentifier"),
                    ("\n2", "AXMathNumber"),
                    ("\n)", "AXMathFenceOperator")
                ],
                visualAndTail: "O(n \n2\n ) per measurement) to get a valid noiseless reference measurement record.",
                enclosingAncestors: li1Chain,
                lineY: 160
            ))

            // Bullet 2: (x_q, z_q) + O(1) inline equations
            segs.append(SimSegment(
                "\n2. Bulk SIMD Pauli-frame propagation: Each shot is just two bits ",
                ancestors: [SimNode(300, AXNodeDescriptor(role: "AXStaticText"))] + li2Chain,
                lineY: 200
            ))
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 400,
                mathTokens: [
                    ("\n(", "AXMathFenceOperator"),
                    ("\nx", "AXMathIdentifier"),
                    ("\nq", "AXMathIdentifier"),
                    ("\n,", "AXMathSeparatorOperator"),
                    ("\nz", "AXMathIdentifier"),
                    ("\nq", "AXMathIdentifier"),
                    ("\n)", "AXMathFenceOperator")
                ],
                visualAndTail: "(x \nq\n\u{200b}\t\n ,z \nq\n\u{200b}\t\n ) per qubit. Every Clifford gate updates the frame in ",
                enclosingAncestors: li2Chain,
                lineY: 200
            ))
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 500,
                mathTokens: [
                    ("\nO", "AXMathIdentifier"),
                    ("\n(", "AXMathFenceOperator"),
                    ("\n1", "AXMathNumber"),
                    ("\n)", "AXMathFenceOperator")
                ],
                visualAndTail: "O(1) time.",
                enclosingAncestors: li2Chain,
                lineY: 200
            ))

            // Bullet 3: single-char inline math `Y`, operator `→`, inline file-chip button skipped
            segs.append(SimSegment(
                "\n3. A single physical ",
                ancestors: [SimNode(600, AXNodeDescriptor(role: "AXStaticText"))] + li3Chain,
                lineY: 240
            ))
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 610,
                mathTokens: [("\nY", "AXMathIdentifier")],
                visualAndTail: "Y error maps Circuit ",
                enclosingAncestors: li3Chain,
                lineY: 240
            ))
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 710,
                mathTokens: [("\n→", "AXMathOperator")],
                visualAndTail: "→ DEM in ",
                enclosingAncestors: li3Chain,
                lineY: 240
            ))
            segs.append(SimSegment(
                "decoder.py",
                ancestors: [SimNode(790, AXNodeDescriptor(role: "AXStaticText")), fileChipBtn] + li3Chain,
                lineY: 240
            ))
            segs.append(SimSegment(
                " automatically.",
                ancestors: [SimNode(795, AXNodeDescriptor(role: "AXStaticText"))] + li3Chain,
                lineY: 240
            ))

            // Display math 1: p_merged = p_1(1-p_2) + p_2(1-p_1).
            let disp1Parent = [SimNode(800, AXNodeDescriptor(role: "AXGroup")), article, webArea]
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 810,
                mathTokens: [
                    ("\np", "AXMathIdentifier"), ("\nmerged", "AXMathIdentifier"), ("\n=", "AXMathOperator"),
                    ("\np", "AXMathIdentifier"), ("\n1", "AXMathNumber"), ("\n(", "AXMathFenceOperator"),
                    ("\n1", "AXMathNumber"), ("\n−", "AXMathOperator"), ("\np", "AXMathIdentifier"),
                    ("\n2", "AXMathNumber"), ("\n)", "AXMathFenceOperator"), ("\n+", "AXMathOperator"),
                    ("\np", "AXMathIdentifier"), ("\n2", "AXMathNumber"), ("\n(", "AXMathFenceOperator"),
                    ("\n1", "AXMathNumber"), ("\n−", "AXMathOperator"), ("\np", "AXMathIdentifier"),
                    ("\n1", "AXMathNumber"), ("\n)", "AXMathFenceOperator"), ("\n.", "AXMathOperator")
                ],
                visualAndTail: "\np \nmerged\n\u{200b}\t\n =p \n1\n\u{200b}\t\n (1−p \n2\n\u{200b}\t\n )+p \n2\n\u{200b}\t\n (1−p \n1\n\u{200b}\t\n ).",
                enclosingAncestors: disp1Parent,
                lineY: 280
            ))

            // Display math 2: fraction w_e = ln((1-p_e)/p_e) with denominator-first vlist layout
            let disp2Parent = [SimNode(900, AXNodeDescriptor(role: "AXGroup")), article, webArea]
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 910,
                mathTokens: [
                    ("\nw", "AXMathIdentifier"), ("\ne", "AXMathIdentifier"), ("\n=", "AXMathOperator"),
                    ("\nln", "AXMathIdentifier"), ("\n\u{2061}", "AXMathOperator"), ("\n\u{2009}\u{2063}", "AXMathOperator"),
                    ("\n(", "AXMathFenceOperator"), ("\n1", "AXMathNumber"), ("\n−", "AXMathOperator"),
                    ("\np", "AXMathIdentifier"), ("\ne", "AXMathIdentifier"), ("\np", "AXMathIdentifier"),
                    ("\ne", "AXMathIdentifier"), ("\n)", "AXMathFenceOperator")
                ],
                visualAndTail: "\nw \ne\n\u{200b}\t\n =ln( \np \ne\n\u{200b}\t\n \n1−p \ne\n\u{200b}\t\n \n\u{200b}\t\n )",
                enclosingAncestors: disp2Parent,
                lineY: 320
            ))

            // Table cell starting directly with inline math Λ_{3/5} = 1.43
            let cellChain = [cell, row, table, article, webArea]
            segs.append(contentsOf: webKitKaTeXInlineSegments(
                idBase: 1010,
                mathTokens: [
                    ("\nΛ", "AXMathIdentifier"), ("\n3", "AXMathNumber"), ("\n/", "AXMathOperator"),
                    ("\n5", "AXMathNumber"), ("\n=", "AXMathOperator"), ("\n1.43", "AXMathNumber")
                ],
                visualAndTail: "Λ \n3/5\n\u{200b}\t\n =1.43",
                enclosingAncestors: cellChain,
                lineY: 360
            ))

            // Composer input area at the bottom -> must stop cleanly
            segs.append(SimSegment(
                "\nAsk a follow-up question",
                ancestors: [SimNode(1100, AXNodeDescriptor(role: "AXStaticText")), composer, webArea],
                lineY: 420
            ))

            return SimulatedDocumentBackend(engine: .webKit, segments: segs)
        }

        // Case 1: Partial selection before O(n^2) ("noiseless") -> full session drain
        let doc1 = buildOpenResearchDoc()
        doc1.select(substring: "noiseless")
        guard case .captured(let session1) = adapter.probeSession(backend: doc1, app: app, settings: .default) else {
            expect(false, "OpenResearch partial selection must capture")
            return
        }
        let (all1, stop1) = drainSession(session1)
        let spoken1 = all1.map(\.spokenText)

        // Bullet 1 gets fast-start split at `)` after `(O(n 2) per measurement)` into 2 clauses, NEVER per-symbol!
        expect(spoken1.contains { $0.contains("stabilizer tableau (O(n 2) per measurement)") },
               "Bullet 1 must contain coherent '(O(n 2) per measurement)', got: \(spoken1)")
        expect(!spoken1.contains { $0 == "O" || $0 == "n" || $0 == "2" || $0 == "x" || $0 == "q" || $0 == "z" },
               "Must NEVER emit standalone 1-char math symbol utterances, got: \(spoken1)")
        expect(spoken1.contains { $0.contains("two bits (x q,z q) per qubit.") },
               "Bullet 2 must coalesce '(x q,z q) per qubit.', got: \(spoken1)")
        expect(spoken1.contains { $0.contains("Every Clifford gate updates the frame in O(1) time.") },
               "Bullet 2 must coalesce 'in O(1) time.', got: \(spoken1)")
        expect(spoken1.contains { $0.contains("A single physical Y error maps Circuit → DEM in automatically.") },
               "Bullet 3 must coalesce Y and → while skipping .file-chip AXButton, got: \(spoken1)")
        expect(spoken1.contains { $0 == "p merged =p 1 (1−p 2)+p 2 (1−p 1)." },
               "Display math 1 must emit once cleanly, got: \(spoken1)")
        expect(spoken1.contains { $0 == "w e =ln( p e 1−p e)" },
               "Display fraction math 2 must emit once cleanly, got: \(spoken1)")
        expect(spoken1.contains { $0 == "Λ 3/5 =1.43" },
               "Table cell math must emit once cleanly, got: \(spoken1)")
        expect(stop1 == .containerBoundaryReached || stop1 == .codeBlockEncountered,
               "Must stop cleanly at OpenResearch composer, got: \(String(describing: stop1))")

        // Verify highlight anchors resolve plausible rects for both prose and KaTeX math words
        for unit in all1 {
            let lineRects = unit.anchor?.sentenceLineRects() ?? []
            expect(!lineRects.isEmpty, "Every OpenResearch sentence should produce highlight line rects: \(unit.spokenText)")
        }
        if let firstBullet = all1.first {
            liveTTSCandidates.append(("OpenResearch O(n^2)", firstBullet))
        }
        if let pauliBullet = all1.first(where: { $0.spokenText.contains("(x q,z q)") }) {
            liveTTSCandidates.append(("OpenResearch (x_q, z_q)", pauliBullet))
        }

        // Case 2: Full-sentence selection spanning O(n^2) (exact user drag selection)
        let doc2 = buildOpenResearchDoc()
        doc2.select(substring: "1. One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (\nO\n(\nn\n2\n)O(n \n2\n ) per measurement) to get a valid noiseless reference measurement record.")
        var noContinue = ReaderSettings.default
        noContinue.autoContinue = false
        guard case .captured(let session2) = adapter.probeSession(backend: doc2, app: app, settings: noContinue) else {
            expect(false, "OpenResearch full-sentence selection must capture")
            return
        }
        let joined2 = session2.initialSentences.map(\.spokenText).joined(separator: " ")
        expect(joined2 == "1. One noiseless Tableau pass (TableauSimulator): Runs the noiseless circuit once using a stabilizer tableau (O(n 2) per measurement) to get a valid noiseless reference measurement record.",
               "Full-sentence selection spanning O(n^2) must deduplicate cleanly, got: \(joined2)")

        // Case 3: Reversed (right-to-left) selection across O(n^2)
        let doc3 = buildOpenResearchDoc()
        doc3.select(substring: "stabilizer tableau (\nO\n(\nn\n2\n)O(n \n2\n ) per measurement)", reversed: true)
        guard case .captured(let session3) = adapter.probeSession(backend: doc3, app: app, settings: noContinue) else {
            expect(false, "Reversed OpenResearch selection must capture")
            return
        }
        let joined3 = session3.initialSentences.map(\.spokenText).joined(separator: " ")
        expect(joined3.contains("stabilizer tableau (O(n 2) per measurement)"),
               "Reversed selection spanning O(n^2) must normalize and deduplicate, got: \(joined3)")

        // Case 4: Selection starting INSIDE AXDocumentMath (`\nO`) jumps straight to `.katex-html`
        let doc4 = buildOpenResearchDoc()
        doc4.select(substring: "\nO")
        guard case .captured(let session4) = adapter.probeSession(backend: doc4, app: app, settings: noContinue) else {
            expect(false, "Selection inside AXDocumentMath must capture")
            return
        }
        expect(session4.initialSentences.first?.spokenText == "O(n 2) per measurement) to get a valid noiseless reference measurement record.",
               "Selecting inside AXDocumentMath must jump straight to visual copy without repeating 'O', got: \(session4.initialSentences.map(\.spokenText))")
    }
}

// MARK: - Suite B: WebKit Pure Native MathML (Wikipedia / ar5iv) & Safari News Article (Nature.com)

private func runWebKitPureMathMLAndSafariSuite() {
    runSuite("Platform Sim: WebKit Pure MathML & Safari Article") {
        let safariApp = CapturedAppInfo(pid: 2001, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
        let adapter = TextMarkerAdapter()

        let webArea = SimNode(1, AXNodeDescriptor(role: "AXWebArea"))
        let article = SimNode(2, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentArticle"))
        let p1 = SimNode(3, AXNodeDescriptor(role: "AXGroup"))
        let pChain = [p1, article, webArea]

        // Pure native <math> with NO `.katex-html` duplicate, including single-letter `a` before `" and "`
        let math1 = SimNode(10, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"))
        let math2 = SimNode(20, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"))
        let math3 = SimNode(30, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"))
        let pureMathSegs: [SimSegment] = [
            SimSegment("The values ", ancestors: [SimNode(100, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            SimSegment("\na", ancestors: [SimNode(101, AXNodeDescriptor(role: "AXStaticText")), SimNode(102, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier")), math1] + pChain, lineY: 160),
            SimSegment(" and ", ancestors: [SimNode(103, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            SimSegment("\nb", ancestors: [SimNode(104, AXNodeDescriptor(role: "AXStaticText")), SimNode(105, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier")), math2] + pChain, lineY: 160),
            SimSegment(" satisfy ", ancestors: [SimNode(106, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            SimSegment("\na", ancestors: [SimNode(107, AXNodeDescriptor(role: "AXStaticText")), SimNode(108, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier")), math3] + pChain, lineY: 160),
            SimSegment("\n+", ancestors: [SimNode(109, AXNodeDescriptor(role: "AXStaticText")), SimNode(110, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathOperator")), math3] + pChain, lineY: 160),
            SimSegment("\nb", ancestors: [SimNode(111, AXNodeDescriptor(role: "AXStaticText")), SimNode(112, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier")), math3] + pChain, lineY: 160),
            SimSegment("\n=", ancestors: [SimNode(113, AXNodeDescriptor(role: "AXStaticText")), SimNode(114, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathOperator")), math3] + pChain, lineY: 160),
            SimSegment("\n1", ancestors: [SimNode(115, AXNodeDescriptor(role: "AXStaticText")), SimNode(116, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathNumber")), math3] + pChain, lineY: 160),
            SimSegment(".", ancestors: [SimNode(117, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160)
        ]

        let pureMathDoc = SimulatedDocumentBackend(engine: .webKit, segments: pureMathSegs)
        pureMathDoc.select(substring: "The values")
        guard case .captured(let pureSession) = adapter.probeSession(backend: pureMathDoc, app: safariApp, settings: .default) else {
            expect(false, "Pure WebKit MathML must capture")
            return
        }
        let (pureSentences, _) = drainSession(pureSession)
        expect(pureSentences.count == 1, "Pure MathML sentence must coalesce into 1 sentence, got \(pureSentences.map(\.spokenText))")
        expect(pureSentences.first?.spokenText == "The values a and b satisfy a + b = 1.",
               "Pure MathML must NOT drop 'a', 'b', or 'a + b = 1', got: \(pureSentences.first?.spokenText ?? "nil")")

        // Safari Nature.com article: AXLandmarkBanner -> skip inline nav/callout/button -> read body -> stop at footer
        let banner = SimNode(200, AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkBanner"))
        let nav = SimNode(201, AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkNavigation"))
        let callout = SimNode(202, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentArticle", domClasses: ["recommended", "pull", "pull--left"]))
        let btn = SimNode(203, AXNodeDescriptor(role: "AXButton", domClasses: ["c-button-link"]))
        let footer = SimNode(204, AXNodeDescriptor(role: "AXGroup", subrole: "AXLandmarkContentInfo"))

        let natureSegs: [SimSegment] = [
            SimSegment("Quantum error correction reaches break-even.", ancestors: [SimNode(210, AXNodeDescriptor(role: "AXStaticText")), banner, webArea], lineY: 150),
            SimSegment("Share article", ancestors: [SimNode(211, AXNodeDescriptor(role: "AXStaticText")), nav, article, webArea], lineY: 180),
            SimSegment("Researchers demonstrated below-threshold surface codes.", ancestors: [SimNode(212, AXNodeDescriptor(role: "AXStaticText")), SimNode(213, AXNodeDescriptor(role: "AXGroup")), article, webArea], lineY: 220),
            SimSegment("Will AI scoop your science?", ancestors: [SimNode(214, AXNodeDescriptor(role: "AXStaticText")), callout, webArea], lineY: 260),
            SimSegment("See more", ancestors: [SimNode(215, AXNodeDescriptor(role: "AXStaticText")), btn, article, webArea], lineY: 280),
            SimSegment("Scaling distance from 3 to 5 halved the logical error rate.", ancestors: [SimNode(216, AXNodeDescriptor(role: "AXStaticText")), SimNode(217, AXNodeDescriptor(role: "AXGroup")), article, webArea], lineY: 310),
            SimSegment("Copyright Nature Portfolio 2026.", ancestors: [SimNode(218, AXNodeDescriptor(role: "AXStaticText")), footer, webArea], lineY: 400)
        ]

        let natureDoc = SimulatedDocumentBackend(engine: .webKit, segments: natureSegs)
        natureDoc.select(substring: "break-even")
        guard case .captured(let natureSession) = adapter.probeSession(backend: natureDoc, app: safariApp, settings: .default) else {
            expect(false, "Safari Nature article must capture")
            return
        }
        let (natureSentences, natureStop) = drainSession(natureSession)
        expect(natureSentences.map(\.spokenText) == [
            "Quantum error correction reaches break-even.",
            "Researchers demonstrated below-threshold surface codes.",
            "Scaling distance from 3 to 5 halved the logical error rate."
        ], "Safari Nature article must skip nav/callout/button and stop at footer, got: \(natureSentences.map(\.spokenText))")
        expect(natureStop == .containerBoundaryReached, "Nature article should stop at <footer>, got: \(String(describing: natureStop))")
    }
}

// MARK: - Suite C: Chromium / Electron (VS Code / Antigravity, Claude Desktop + Stale Recovery, Slack, Obsidian)

private func runChromiumElectronAppsSuite() {
    runSuite("Platform Sim: Chromium / Electron (VS Code, Claude, Slack, Obsidian)") {
        let adapter = TextMarkerAdapter()

        // 1. VS Code / Antigravity: fragmented inline <code> + astral Unicode MathML + code block stop/skip + turn boundary
        let vscodeApp = CapturedAppInfo(pid: 3001, bundleIdentifier: "com.google.antigravity", localizedName: "Antigravity")
        let webArea = SimNode(1, AXNodeDescriptor(role: "AXWebArea"))
        let flexCol = SimNode(2, AXNodeDescriptor(role: "AXGroup", domClasses: ["relative", "flex", "flex-col", "gap-y-3"]))
        let p1 = SimNode(3, AXNodeDescriptor(role: "AXGroup"))
        let codePill = SimNode(4, AXNodeDescriptor(role: "AXGroup", subrole: "AXCodeStyleGroup", domClasses: ["whitespace-pre"]))
        let mathEl = SimNode(5, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"))
        let katexMathml = SimNode(6, AXNodeDescriptor(role: "AXGroup", domClasses: ["katex-mathml"]))
        let katexWrap = SimNode(7, AXNodeDescriptor(role: "AXGroup", domClasses: ["katex"]))
        let semantics = SimNode(8, AXNodeDescriptor(role: "AXGroup"))
        let mathRow = SimNode(9, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathRow"))
        let pChain = [p1, flexCol, webArea]
        let mathChain = [mathRow, semantics, mathEl, katexMathml, katexWrap] + pChain

        let codeSurface = SimNode(20, AXNodeDescriptor(role: "AXGroup", domClasses: ["md-code-surface", "whitespace-pre-wrap"]))
        let p2 = SimNode(21, AXNodeDescriptor(role: "AXGroup"))
        let userTurnHeading = SimNode(22, AXNodeDescriptor(role: "AXHeading", domClasses: ["sr-only"]))

        let vscodeSegs: [SimSegment] = [
            SimSegment("Across ", ancestors: [SimNode(100, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            SimSegment("Notes/supp-spurious-modes", ancestors: [SimNode(101, AXNodeDescriptor(role: "AXStaticText")), codePill] + pChain, lineY: 160),
            SimSegment(", two open ", ancestors: [SimNode(102, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            SimSegment("𝑁", ancestors: [SimNode(103, AXNodeDescriptor(role: "AXStaticText")), SimNode(104, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"))] + mathChain, lineY: 160),
            SimSegment("-cell realizations share matrix ", ancestors: [SimNode(105, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            SimSegment("𝐿", ancestors: [SimNode(106, AXNodeDescriptor(role: "AXStaticText")), SimNode(107, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"))] + mathChain, lineY: 160),
            SimSegment("=", ancestors: [SimNode(108, AXNodeDescriptor(role: "AXStaticText")), SimNode(109, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathOperator"))] + mathChain, lineY: 160),
            SimSegment("𝐿", ancestors: [SimNode(110, AXNodeDescriptor(role: "AXStaticText")), SimNode(111, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"))] + mathChain, lineY: 160),
            SimSegment("a", ancestors: [SimNode(112, AXNodeDescriptor(role: "AXStaticText")), SimNode(113, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"))] + mathChain, lineY: 160),
            SimSegment("+", ancestors: [SimNode(114, AXNodeDescriptor(role: "AXStaticText")), SimNode(115, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathOperator"))] + mathChain, lineY: 160),
            SimSegment("𝐷", ancestors: [SimNode(116, AXNodeDescriptor(role: "AXStaticText")), SimNode(117, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"))] + mathChain, lineY: 160),
            SimSegment(".", ancestors: [SimNode(118, AXNodeDescriptor(role: "AXStaticText"))] + pChain, lineY: 160),
            // Code block
            SimSegment("def build_matrix(): return L_a + D", ancestors: [SimNode(120, AXNodeDescriptor(role: "AXStaticText")), codeSurface, flexCol, webArea], lineY: 220),
            // Prose after code block
            SimSegment("This confirms port equivalence.", ancestors: [SimNode(121, AXNodeDescriptor(role: "AXStaticText")), p2, flexCol, webArea], lineY: 280),
            // Next turn hidden heading -> stop
            SimSegment("You said", ancestors: [SimNode(122, AXNodeDescriptor(role: "AXStaticText")), userTurnHeading, flexCol, webArea], lineY: 340)
        ]

        let vsDocStop = SimulatedDocumentBackend(engine: .chromium, segments: vscodeSegs)
        vsDocStop.select(substring: "Across")
        var stopSettings = ReaderSettings.default
        stopSettings.stopOnCodeBlock = true
        guard case .captured(let vsSessStop) = adapter.probeSession(backend: vsDocStop, app: vscodeApp, settings: stopSettings) else {
            expect(false, "VS Code simulation must capture")
            return
        }
        let (vsUnitsStop, vsStopReason) = drainSession(vsSessStop, settings: stopSettings)
        expect(vsUnitsStop.count == 1, "VS Code fragmented inline code+math should coalesce into 1 sentence, got \(vsUnitsStop.map(\.spokenText))")
        expect(vsUnitsStop.first?.spokenText == "Across Notes/supp-spurious-modes, two open N-cell realizations share matrix L = L a + D.",
               "VS Code coalesced spokenText mismatch: \(vsUnitsStop.first?.spokenText ?? "nil")")
        expect(vsStopReason == .codeBlockEncountered, "Must stop on .md-code-surface when stopOnCodeBlock=true, got \(String(describing: vsStopReason))")
        expect(!(vsUnitsStop.first?.anchor?.sentenceLineRects().isEmpty ?? true), "Astral math sentence must produce highlight rects")
        if let first = vsUnitsStop.first {
            liveTTSCandidates.append(("Chromium/VS Code Astral MathML", first))
        }

        // With stopOnCodeBlock = false, skip code block, read following prose, then stop on sr-only "You said"
        let vsDocSkip = SimulatedDocumentBackend(engine: .chromium, segments: vscodeSegs)
        vsDocSkip.select(substring: "Across")
        var skipSettings = ReaderSettings.default
        skipSettings.stopOnCodeBlock = false
        guard case .captured(let vsSessSkip) = adapter.probeSession(backend: vsDocSkip, app: vscodeApp, settings: skipSettings) else {
            expect(false, "VS Code skip-code simulation must capture")
            return
        }
        let (vsUnitsSkip, vsSkipStop) = drainSession(vsSessSkip, settings: skipSettings)
        expect(vsUnitsSkip.map(\.spokenText) == [
            "Across Notes/supp-spurious-modes, two open N-cell realizations share matrix L = L a + D.",
            "This confirms port equivalence."
        ], "VS Code with stopOnCodeBlock=false must skip code block and stop at 'You said', got \(vsUnitsSkip.map(\.spokenText))")
        expect(vsSkipStop == .containerBoundaryReached, "Must stop at 'You said' turn boundary, got \(String(describing: vsSkipStop))")

        // 2. Claude Desktop: skip AXToolbar + recover from stale React re-render target/markers + stop at composer
        let claudeApp = CapturedAppInfo(pid: 3002, bundleIdentifier: "com.anthropic.claudefordesktop", localizedName: "Claude")
        let toolbar = SimNode(30, AXNodeDescriptor(role: "AXToolbar"))
        let composer = SimNode(31, AXNodeDescriptor(role: "AXTextArea", roleDescription: "text entry area"))
        let claudeSegs: [SimSegment] = [
            SimSegment("First Claude paragraph before re-render.", ancestors: [SimNode(300, AXNodeDescriptor(role: "AXStaticText")), SimNode(301, AXNodeDescriptor(role: "AXGroup")), webArea], lineY: 160),
            SimSegment("2 days ago", ancestors: [SimNode(302, AXNodeDescriptor(role: "AXStaticText")), toolbar, webArea], lineY: 190),
            SimSegment("Second Claude paragraph recovered seamlessly after React re-render.", ancestors: [SimNode(303, AXNodeDescriptor(role: "AXStaticText")), SimNode(304, AXNodeDescriptor(role: "AXGroup")), webArea], lineY: 220),
            SimSegment("Reply to Claude...", ancestors: [SimNode(305, AXNodeDescriptor(role: "AXStaticText")), composer, webArea], lineY: 320)
        ]
        let claudeDoc = SimulatedDocumentBackend(engine: .chromium, segments: claudeSegs)
        claudeDoc.select(substring: "before re-render")
        guard case .captured(let claudeSess) = adapter.probeSession(backend: claudeDoc, app: claudeApp, settings: .default) else {
            expect(false, "Claude simulation must capture")
            return
        }
        // Trigger React re-render invalidating the live target & cursor markers mid-session!
        claudeDoc.simulateStaleTargetAndMarkers()
        let (claudeUnits, claudeStop) = drainSession(claudeSess)
        expect(claudeUnits.map(\.spokenText) == [
            "First Claude paragraph before re-render.",
            "Second Claude paragraph recovered seamlessly after React re-render."
        ], "Claude stale-cursor recovery must skip AXToolbar, re-anchor, and continue without duplicating, got \(claudeUnits.map(\.spokenText))")
        expect(claudeStop == .containerBoundaryReached, "Claude must stop cleanly at AXTextArea composer, got \(String(describing: claudeStop))")

        // 3. Slack: inherited AXList.sr-only continues reading while inner .sr-only chrome skips
        let slackApp = CapturedAppInfo(pid: 3003, bundleIdentifier: "com.tinyspeck.slackmacgap", localizedName: "Slack")
        let slackList = SimNode(40, AXNodeDescriptor(role: "AXList", subrole: "AXContentList", domClasses: ["sr-only"]))
        let slackSegs: [SimSegment] = [
            SimSegment("First Slack message.", ancestors: [SimNode(400, AXNodeDescriptor(role: "AXStaticText")), SimNode(401, AXNodeDescriptor(role: "AXGroup", domClasses: ["c-virtual_list__item"])), slackList, webArea], lineY: 160),
            SimSegment("Hidden reaction count", ancestors: [SimNode(402, AXNodeDescriptor(role: "AXStaticText")), SimNode(403, AXNodeDescriptor(role: "AXGroup", domClasses: ["sr-only"])), slackList, webArea], lineY: 185),
            SimSegment("Second Slack message in the same list.", ancestors: [SimNode(404, AXNodeDescriptor(role: "AXStaticText")), SimNode(405, AXNodeDescriptor(role: "AXGroup", domClasses: ["c-virtual_list__item"])), slackList, webArea], lineY: 210)
        ]
        let slackDoc = SimulatedDocumentBackend(engine: .chromium, segments: slackSegs)
        slackDoc.select(substring: "First Slack")
        guard case .captured(let slackSess) = adapter.probeSession(backend: slackDoc, app: slackApp, settings: .default) else {
            expect(false, "Slack simulation must capture")
            return
        }
        let (slackUnits, _) = drainSession(slackSess)
        expect(slackUnits.map(\.spokenText) == [
            "First Slack message.",
            "Second Slack message in the same list."
        ], "Slack must read across shared AXList.sr-only while skipping inner .sr-only, got \(slackUnits.map(\.spokenText))")

        // 4. Obsidian: inherited .cm-content reads markdown prose, stops at .language-python fenced block
        let obsApp = CapturedAppInfo(pid: 3004, bundleIdentifier: "md.obsidian", localizedName: "Obsidian")
        let cmContent = SimNode(50, AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-content"]))
        let obsSegs: [SimSegment] = [
            SimSegment("Obsidian markdown paragraph one.", ancestors: [SimNode(500, AXNodeDescriptor(role: "AXStaticText")), SimNode(501, AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-line"])), cmContent, webArea], lineY: 160),
            SimSegment("Obsidian markdown paragraph two.", ancestors: [SimNode(502, AXNodeDescriptor(role: "AXStaticText")), SimNode(503, AXNodeDescriptor(role: "AXGroup", domClasses: ["cm-line"])), cmContent, webArea], lineY: 190),
            SimSegment("import stim", ancestors: [SimNode(504, AXNodeDescriptor(role: "AXStaticText")), SimNode(505, AXNodeDescriptor(role: "AXGroup", domClasses: ["language-python"])), cmContent, webArea], lineY: 230)
        ]
        let obsDoc = SimulatedDocumentBackend(engine: .chromium, segments: obsSegs)
        obsDoc.select(substring: "paragraph one")
        guard case .captured(let obsSess) = adapter.probeSession(backend: obsDoc, app: obsApp, settings: .default) else {
            expect(false, "Obsidian simulation must capture")
            return
        }
        let (obsUnits, obsStop) = drainSession(obsSess)
        expect(obsUnits.map(\.spokenText) == [
            "Obsidian markdown paragraph one.",
            "Obsidian markdown paragraph two."
        ], "Obsidian prose must continue inside .cm-content and stop at .language-python, got \(obsUnits.map(\.spokenText))")
        expect(obsStop == .codeBlockEncountered, "Obsidian must stop with .codeBlockEncountered, got \(String(describing: obsStop))")
    }
}

// MARK: - Suite D: Gecko (Zotero / llm-for-zotero)

private func runGeckoZoteroSuite() {
    runSuite("Platform Sim: Gecko / Zotero llm-for-zotero") {
        let zoteroApp = CapturedAppInfo(pid: 4001, bundleIdentifier: "org.zotero.zotero", localizedName: "Zotero")
        let adapter = TextMarkerAdapter()

        let win = SimNode(1, AXNodeDescriptor(role: "AXWindow", subrole: "AXStandardWindow"))
        let llmMain = SimNode(2, AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-main"))
        let chatBox = SimNode(3, AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-chat-box"))
        let list = SimNode(4, AXNodeDescriptor(role: "AXList", subrole: "AXContentList"))
        let li1 = SimNode(5, AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown"))
        let katexOuter = SimNode(6, AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown")) // bare AXGroup (no AXDOMClassList in Gecko!)
        let katexInner = SimNode(7, AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown"))
        let docMath = SimNode(8, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentMath"))
        let mathRow = SimNode(9, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathRow"))
        let statusBar = SimNode(10, AXNodeDescriptor(role: "AXGroup", subrole: "AXApplicationGroup", domIdentifier: "llm-status"))

        let liChain = [li1, list, chatBox, llmMain, win]
        let geckoMathChain = [mathRow, docMath, katexInner, katexOuter] + liChain

        let geckoSegs: [SimSegment] = [
            SimSegment("Fluxonium transition frequency ", ancestors: [SimNode(100, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"))] + liChain, lineY: 160),
            SimSegment("ω", ancestors: [SimNode(101, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown")), SimNode(102, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathIdentifier"))] + geckoMathChain, lineY: 160),
            SimSegment("=", ancestors: [SimNode(103, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown")), SimNode(104, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathOperator"))] + geckoMathChain, lineY: 160),
            SimSegment("0", ancestors: [SimNode(105, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown")), SimNode(106, AXNodeDescriptor(role: "AXGroup", subrole: "AXMathNumber"))] + geckoMathChain, lineY: 160),
            SimSegment(" at the half-flux sweet spot.", ancestors: [SimNode(107, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown"))] + liChain, lineY: 160),
            SimSegment("Second reply paragraph inside chat box.", ancestors: [SimNode(108, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown")), SimNode(109, AXNodeDescriptor(role: "AXGroup", subrole: "AXUnknown")), chatBox, llmMain, win], lineY: 200),
            SimSegment("No active paper context.", ancestors: [SimNode(110, AXNodeDescriptor(role: "AXStaticText", subrole: "AXUnknown")), statusBar, llmMain, win], lineY: 260)
        ]

        // Test reversed drag selection on Gecko + classless KaTeX coalescing + boundary nudge + #llm-status stop
        let geckoDoc = SimulatedDocumentBackend(engine: .gecko, segments: geckoSegs)
        geckoDoc.select(substring: "transition frequency", reversed: true)
        guard case .captured(let geckoSess) = adapter.probeSession(backend: geckoDoc, app: zoteroApp, settings: .default) else {
            expect(false, "Gecko Zotero simulation must capture")
            return
        }
        let (geckoUnits, geckoStop) = drainSession(geckoSess)
        expect(geckoUnits.map(\.spokenText) == [
            "Fluxonium transition frequency ω = 0 at the half-flux sweet spot.",
            "Second reply paragraph inside chat box."
        ], "Gecko must coalesce classless inline math via candidateBlockIndices and stop at #llm-status, got \(geckoUnits.map(\.spokenText))")
        expect(geckoStop == .containerBoundaryReached, "Gecko must stop cleanly at #llm-status, got \(String(describing: geckoStop))")
        for u in geckoUnits {
            expect(!(u.anchor?.sentenceLineRects().isEmpty ?? true), "Gecko right-word nudging must yield valid highlight rects for: \(u.spokenText)")
        }
        if let first = geckoUnits.first {
            liveTTSCandidates.append(("Gecko/Zotero Classless MathML", first))
        }
    }
}

// MARK: - Suite E: Full ReadingEngine + WordAligner + TextAnchor Integration Replay

private func runEndToEndReadingEngineSimulationSuite() {
    runSuite("Platform Sim: Full ReadingEngine + WordAligner + Highlight Rects") {
        let webArea = SimNode(1, AXNodeDescriptor(role: "AXWebArea"))
        let article = SimNode(2, AXNodeDescriptor(role: "AXGroup", subrole: "AXDocumentArticle"))
        let p1 = SimNode(3, AXNodeDescriptor(role: "AXGroup"))
        let p2 = SimNode(4, AXNodeDescriptor(role: "AXGroup"))

        var segs: [SimSegment] = [
            SimSegment("Tableau takes ", ancestors: [SimNode(10, AXNodeDescriptor(role: "AXStaticText")), p1, article, webArea], lineY: 180)
        ]
        segs.append(contentsOf: webKitKaTeXInlineSegments(
            idBase: 20,
            mathTokens: [
                ("\nO", "AXMathIdentifier"), ("\n(", "AXMathFenceOperator"),
                ("\nn", "AXMathIdentifier"), ("\n2", "AXMathNumber"), ("\n)", "AXMathFenceOperator")
            ],
            visualAndTail: "O(n \n2\n ) per measurement.",
            enclosingAncestors: [p1, article, webArea],
            lineY: 180
        ))
        segs.append(SimSegment(
            "\nPauli frames run in constant time.",
            ancestors: [SimNode(90, AXNodeDescriptor(role: "AXStaticText")), p2, article, webArea],
            lineY: 220
        ))

        let doc = SimulatedDocumentBackend(engine: .webKit, segments: segs)
        doc.select(substring: "Tableau")
        let adapter = TextMarkerAdapter()

        struct BackendDocumentAdapter: DocumentAdapter {
            let name = "SimWebKitAdapter"
            let priority = 100
            let inner: TextMarkerAdapter
            let backend: SimulatedDocumentBackend
            func canHandle(app: CapturedAppInfo) -> Bool { true }
            func captureSelection(app: CapturedAppInfo, settings: ReaderSettings) -> DocumentSession? {
                if case .captured(let s) = inner.probeSession(backend: backend, app: app, settings: settings) {
                    return s
                }
                return nil
            }
        }

        let mockTTS = WordTimingMockTTSProvider()
        let captureMgr = CaptureManager(adapters: [BackendDocumentAdapter(inner: adapter, backend: doc)])
        let doneSem = DispatchSemaphore(value: 0)

        var observedSentences: [String] = []
        var alignedWordRectHits = 0
        var reachedIdleAfterEnd = false

        Task { @MainActor in
            let engine = ReadingEngine(
                settings: .default,
                captureManager: captureMgr,
                ttsProvider: mockTTS,
                persistSettings: false
            )
            engine.addObserver { snap in
                if let s = snap.sentence {
                    if observedSentences.last != s.spokenText {
                        observedSentences.append(s.spokenText)
                    }
                    if let w = snap.activeWord,
                       let rects = s.anchor?.wordRects(for: w.sourceRange),
                       !rects.isEmpty {
                        alignedWordRectHits += 1
                    }
                }
                if snap.state == .idle && !observedSentences.isEmpty {
                    reachedIdleAfterEnd = true
                    doneSem.signal()
                }
            }
            engine.startCapturingAndReading()
            // Safety timeout in case audio playback finishes differently
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !reachedIdleAfterEnd {
                engine.stop()
                doneSem.signal()
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while doneSem.wait(timeout: .now()) == .timedOut && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        expect(mockTTS.spokenLog == [
            "Tableau takes O(n 2) per measurement.",
            "Pauli frames run in constant time."
        ], "ReadingEngine must synthesize clean deduplicated sentences end-to-end, got: \(mockTTS.spokenLog)")
        expect(alignedWordRectHits >= 1, "ReadingEngine active words must map to live highlight rects via TextMarkerAnchor (got \(alignedWordRectHits))")
    }
}

// MARK: - Suite F (Opt-in --live-tts): Real Kokoro-FastAPI Integration Check

private func runLiveKokoroIntegrationSuite() {
    runSuite("Live Kokoro-FastAPI Integration (--live-tts)") {
        let provider = KokoroFastAPIProvider()
        let aligner = WordAligner()
        let sem = DispatchSemaphore(value: 0)
        var results: [(label: String, ok: Bool, detail: String)] = []

        Task {
            let healthy = await provider.checkHealth()
            guard healthy else {
                results.append(("Health", false, "Kokoro-FastAPI not reachable at http://127.0.0.1:8880"))
                sem.signal()
                return
            }
            for (label, unit) in liveTTSCandidates {
                let t0 = CFAbsoluteTimeGetCurrent()
                do {
                    let audio = try await provider.synthesize(text: unit.spokenText, voice: "af_heart", speed: 1.0)
                    let elapsed = CFAbsoluteTimeGetCurrent() - t0
                    let aligned = aligner.align(displayText: unit.displayText, timestamps: audio.timestamps)
                    let saneDur = audio.duration > 0.25 && audio.duration < 25.0
                    let saneSpeed = elapsed < 8.0
                    let hasAligned = !aligned.isEmpty
                    let ok = saneDur && saneSpeed && hasAligned
                    results.append((
                        label,
                        ok,
                        String(format: "dur=%.2fs elapsed=%.2fs aligned=%d text=\"%@\"", audio.duration, elapsed, aligned.count, String(unit.spokenText.prefix(60)))
                    ))
                } catch {
                    results.append((label, false, "Error: \(error)"))
                }
            }
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 30.0)
        for r in results {
            print("    [\(r.label)] \(r.detail)")
            expect(r.ok, "Live Kokoro check failed for \(r.label): \(r.detail)")
        }
    }
}
