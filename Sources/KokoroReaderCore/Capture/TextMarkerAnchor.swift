import Foundation
import ApplicationServices

/// Entry tying a UTF-16 range inside a sentence's `displayText` to a live marker range.
final class WordMarkerSpan<Marker: Equatable & Sendable>: @unchecked Sendable {
    let utf16Range: NSRange
    let startMarker: Marker
    let endMarker: Marker

    init(utf16Range: NSRange, startMarker: Marker, endMarker: Marker) {
        self.utf16Range = utf16Range
        self.startMarker = startMarker
        self.endMarker = endMarker
    }
}

/// Thread-safe lazy holder for a paragraph block's `WordMarkerSpan`s.
/// Allows initial selection capture to return immediately (dispatching TTS HTTP #0 right away)
/// while AX word-marker stepping runs concurrently on a background queue, with an optional
/// two-stage barrier so sentence #0 never waits for sentences 1..N on multi-sentence blocks.
final class BlockWordSpans<Marker: Equatable & Sendable>: @unchecked Sendable {
    private static var buildQueue: DispatchQueue { _BlockWordSpansQueue.shared }

    private let lock = NSLock()
    private let firstStageGroup = DispatchGroup()
    private let fullGroup = DispatchGroup()
    private let firstStageLimitUTF16: Int
    private var firstStageReleased = false
    private var spans: [WordMarkerSpan<Marker>] = []

    init(immediate spans: [WordMarkerSpan<Marker>]) {
        self.firstStageLimitUTF16 = Int.max
        self.firstStageReleased = true
        self.spans = spans
    }

    init(
        firstStageLimitUTF16: Int = Int.max,
        asyncBuild: @escaping @Sendable (@escaping @Sendable ([WordMarkerSpan<Marker>]) -> Void) -> [WordMarkerSpan<Marker>]
    ) {
        self.firstStageLimitUTF16 = firstStageLimitUTF16
        firstStageGroup.enter()
        fullGroup.enter()
        Self.buildQueue.async { [weak self] in
            let onFirstStage: @Sendable ([WordMarkerSpan<Marker>]) -> Void = { [weak self] partial in
                guard let self = self else { return }
                self.lock.lock()
                let shouldLeave = !self.firstStageReleased
                if shouldLeave {
                    self.spans = partial
                    self.firstStageReleased = true
                }
                self.lock.unlock()
                if shouldLeave {
                    self.firstStageGroup.leave()
                }
            }

            let built = asyncBuild(onFirstStage)
            guard let self = self else { return }
            self.lock.lock()
            self.spans = built
            let shouldLeaveFirst = !self.firstStageReleased
            if shouldLeaveFirst {
                self.firstStageReleased = true
            }
            self.lock.unlock()
            if shouldLeaveFirst {
                self.firstStageGroup.leave()
            }
            self.fullGroup.leave()
        }
    }

    func resolvedSpans(upToUTF16 neededEnd: Int? = nil) -> [WordMarkerSpan<Marker>] {
        if let end = neededEnd, end <= firstStageLimitUTF16 {
            firstStageGroup.wait()
        } else {
            fullGroup.wait()
        }
        lock.lock()
        let result = spans
        lock.unlock()
        return result
    }
}

private enum _BlockWordSpansQueue {
    static let shared = DispatchQueue(
        label: "com.harry.kokororeader.wordspans",
        qos: .userInitiated,
        attributes: .concurrent
    )
}

/// Live `TextAnchor` backed by a `TextMarkerBackend` (Safari, Chrome, Arc, VS Code / Electron, Zotero / Firefox,
/// or a simulated test backend). Queries bounds dynamically so scroll/resize updates stay accurate.
final class TextMarkerAnchor<B: TextMarkerBackend>: TextAnchor {
    private let backend: B
    private let sliceUTF16Range: NSRange
    private let blockSpans: BlockWordSpans<B.Marker>

    private var resolvedLocalSpans: [WordMarkerSpan<B.Marker>]?
    private var resolvedSentenceRange: (start: B.Marker, end: B.Marker)?

    // Short-lived window frame cache avoids redundant AXFocusedWindow/AXFrame IPC on every word tick.
    private var cachedFrame: CGRect?
    private var cachedFrameTime: CFAbsoluteTime = 0

    init(
        backend: B,
        sliceUTF16Range: NSRange,
        blockSpans: BlockWordSpans<B.Marker>
    ) {
        self.backend = backend
        self.sliceUTF16Range = sliceUTF16Range
        self.blockSpans = blockSpans
    }

    private func ensureLocalSpans() -> ([WordMarkerSpan<B.Marker>], (start: B.Marker, end: B.Marker)?) {
        if let cached = resolvedLocalSpans {
            return (cached, resolvedSentenceRange)
        }
        let sLoc = sliceUTF16Range.location
        let sEnd = sLoc + sliceUTF16Range.length
        let allSpans = blockSpans.resolvedSpans(upToUTF16: sEnd)

        var localSpans: [WordMarkerSpan<B.Marker>] = []
        for span in allSpans {
            let inter = NSIntersectionRange(span.utf16Range, sliceUTF16Range)
            if inter.length > 0 {
                let localRange = NSRange(location: inter.location - sLoc, length: inter.length)
                localSpans.append(WordMarkerSpan(
                    utf16Range: localRange,
                    startMarker: span.startMarker,
                    endMarker: span.endMarker
                ))
            } else if span.utf16Range.location >= sEnd {
                break
            }
        }

        let sentenceMarkerRange: (B.Marker, B.Marker)?
        if let first = localSpans.first, let last = localSpans.last {
            sentenceMarkerRange = (first.startMarker, last.endMarker)
        } else {
            sentenceMarkerRange = nil
        }

        resolvedLocalSpans = localSpans
        resolvedSentenceRange = sentenceMarkerRange
        return (localSpans, sentenceMarkerRange)
    }

    func liveWindowFrame() -> CGRect? {
        let now = CFAbsoluteTimeGetCurrent()
        if now - cachedFrameTime < 0.12 {
            return cachedFrame
        }
        let computed = backend.liveWindowFrame()
        cachedFrame = computed
        cachedFrameTime = now
        return computed
    }

    func sentenceLineRects() -> [CGRect] {
        let (wordSpans, sentenceRange) = ensureLocalSpans()
        let winFrame = liveWindowFrame()
        var wordRects: [CGRect] = []
        wordRects.reserveCapacity(wordSpans.count)

        for span in wordSpans {
            if let rect = backend.bounds(from: span.startMarker, to: span.endMarker),
               AXHelpers.isPlausibleWordRect(rect, windowFrame: winFrame) {
                wordRects.append(rect)
            }
        }

        if !wordRects.isEmpty {
            return AXHelpers.mergeRectsByLine(wordRects)
        }

        if let sRange = sentenceRange,
           let rect = backend.bounds(from: sRange.start, to: sRange.end),
           !rect.isNull, !rect.isInfinite, rect.width >= 2, rect.height >= 4 {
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
                if let rect = backend.bounds(from: span.startMarker, to: span.endMarker),
                   AXHelpers.isPlausibleWordRect(rect, windowFrame: winFrame) {
                    rects.append(rect)
                }
            }
        }
        return AXHelpers.mergeRectsByLine(rects)
    }

    // MARK: - Block -> Anchored Sentences

    static func buildSentences(
        backend: B,
        blockStart: B.Marker,
        blockEnd: B.Marker,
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
            backend: backend,
            fragments: [fragment],
            blockText: blockText,
            segmenter: segmenter,
            isContinued: isContinued,
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        backend: B,
        fragments: [InlineBlockFragment<B.Marker>],
        blockText: String,
        segmenter: SentenceSegmenter,
        isContinued: Bool,
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        let slices = segmenter.segment(blockText)
        guard !slices.isEmpty else { return [] }
        return buildSentences(
            backend: backend,
            fragments: fragments,
            blockText: blockText,
            entries: slices.map { ($0, isContinued) },
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        backend: B,
        blockStart: B.Marker,
        blockEnd: B.Marker,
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
            backend: backend,
            fragments: [fragment],
            blockText: blockText,
            entries: entries,
            asyncWordSpans: asyncWordSpans
        )
    }

    static func buildSentences(
        backend: B,
        fragments: [InlineBlockFragment<B.Marker>],
        blockText: String,
        entries: [(SentenceSlice, Bool)],
        asyncWordSpans: Bool = false
    ) -> [SentenceUnit] {
        guard !entries.isEmpty else { return [] }

        let maxNeededUTF16 = entries
            .map { $0.0.utf16Range.location + $0.0.utf16Range.length }
            .max() ?? (blockText as NSString).length

        // For initial capture, build word-marker spans asynchronously on a background queue so
        // capture returns in <5ms and TTS HTTP #0 fires immediately in parallel. On multi-sentence
        // blocks, release the first-stage barrier as soon as sentence #0's spans are built so
        // MainActor highlighting never waits for sentences 1..N.
        // For background-fetched continuation chunks, build immediately on that background thread.
        let blockSpans: BlockWordSpans<B.Marker>
        if asyncWordSpans {
            let firstEntryEnd = entries[0].0.utf16Range.location + entries[0].0.utf16Range.length
            let stageLimit = (entries.count > 1 && firstEntryEnd < maxNeededUTF16) ? firstEntryEnd : Int.max
            blockSpans = BlockWordSpans(firstStageLimitUTF16: stageLimit) { onFirstStageReady in
                buildWordMarkerSpans(
                    backend: backend,
                    fragments: fragments,
                    stopAtUTF16: maxNeededUTF16,
                    firstStageUTF16: stageLimit < Int.max ? stageLimit : nil,
                    onFirstStageReady: onFirstStageReady
                )
            }
        } else {
            let built = buildWordMarkerSpans(
                backend: backend,
                fragments: fragments,
                stopAtUTF16: maxNeededUTF16
            )
            blockSpans = BlockWordSpans(immediate: built)
        }

        var units: [SentenceUnit] = []
        units.reserveCapacity(entries.count)

        for (slice, isContinued) in entries {
            let anchor = TextMarkerAnchor(
                backend: backend,
                sliceUTF16Range: slice.utf16Range,
                blockSpans: blockSpans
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
        backend: B,
        fragments: [InlineBlockFragment<B.Marker>],
        stopAtUTF16: Int,
        firstStageUTF16: Int? = nil,
        onFirstStageReady: (([WordMarkerSpan<B.Marker>]) -> Void)? = nil
    ) -> [WordMarkerSpan<B.Marker>] {
        if fragments.count == 1, let only = fragments.first, only.utf16Offset == 0, !only.isMath {
            return buildWordMarkerSpans(
                backend: backend,
                blockStart: only.startMarker,
                blockEnd: only.endMarker,
                blockText: only.rawText,
                stopAtUTF16: stopAtUTF16,
                firstStageUTF16: firstStageUTF16,
                onFirstStageReady: onFirstStageReady
            )
        }

        let skipChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}"))
        var allSpans: [WordMarkerSpan<B.Marker>] = []
        var firedFirstStage = false

        for frag in fragments {
            if !firedFirstStage, let firstLimit = firstStageUTF16, frag.utf16Offset >= firstLimit {
                firedFirstStage = true
                onFirstStageReady?(allSpans)
            }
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
                let (tStart, tEnd) = TextMarkerOps.tightenedMarkerRange(
                    backend: backend,
                    start: frag.startMarker,
                    end: frag.endMarker,
                    piece: frag.rawText,
                    skipChars: skipChars
                )
                allSpans.append(WordMarkerSpan(utf16Range: shifted, startMarker: tStart, endMarker: tEnd))
                if !firedFirstStage, let firstLimit = firstStageUTF16,
                   shifted.location + shifted.length >= firstLimit {
                    firedFirstStage = true
                    onFirstStageReady?(allSpans)
                }
                continue
            }

            let localLimit = max(0, stopAtUTF16 - frag.utf16Offset)
            let localFirstStage: Int? = (!firedFirstStage && firstStageUTF16 != nil)
                ? max(0, firstStageUTF16! - frag.utf16Offset)
                : nil
            let baseSpansBeforeFrag = allSpans
            let localSpans = buildWordMarkerSpans(
                backend: backend,
                blockStart: frag.startMarker,
                blockEnd: frag.endMarker,
                blockText: frag.rawText,
                stopAtUTF16: localLimit,
                firstStageUTF16: localFirstStage,
                onFirstStageReady: localFirstStage != nil ? { partialLocal in
                    guard !firedFirstStage else { return }
                    firedFirstStage = true
                    var combined = baseSpansBeforeFrag
                    combined.reserveCapacity(baseSpansBeforeFrag.count + partialLocal.count)
                    for span in partialLocal {
                        combined.append(WordMarkerSpan(
                            utf16Range: NSRange(
                                location: frag.utf16Offset + span.utf16Range.location,
                                length: span.utf16Range.length
                            ),
                            startMarker: span.startMarker,
                            endMarker: span.endMarker
                        ))
                    }
                    onFirstStageReady?(combined)
                } : nil
            )
            if localSpans.isEmpty {
                let tightLocal = fragNS.range(of: trimmed)
                let localRange = tightLocal.location != NSNotFound
                    ? tightLocal
                    : NSRange(location: 0, length: fragNS.length)
                let shifted = NSRange(location: frag.utf16Offset + localRange.location, length: localRange.length)
                let (tStart, tEnd) = TextMarkerOps.tightenedMarkerRange(
                    backend: backend,
                    start: frag.startMarker,
                    end: frag.endMarker,
                    piece: frag.rawText,
                    skipChars: skipChars
                )
                allSpans.append(WordMarkerSpan(utf16Range: shifted, startMarker: tStart, endMarker: tEnd))
            } else {
                for span in localSpans {
                    let shifted = NSRange(
                        location: frag.utf16Offset + span.utf16Range.location,
                        length: span.utf16Range.length
                    )
                    allSpans.append(WordMarkerSpan(
                        utf16Range: shifted,
                        startMarker: span.startMarker,
                        endMarker: span.endMarker
                    ))
                }
            }
            if !firedFirstStage, let firstLimit = firstStageUTF16,
               let last = allSpans.last, last.utf16Range.location + last.utf16Range.length >= firstLimit {
                firedFirstStage = true
                onFirstStageReady?(allSpans)
            }
        }

        return allSpans
    }

    private static func buildWordMarkerSpans(
        backend: B,
        blockStart: B.Marker,
        blockEnd: B.Marker,
        blockText: String,
        stopAtUTF16: Int? = nil,
        firstStageUTF16: Int? = nil,
        onFirstStageReady: (([WordMarkerSpan<B.Marker>]) -> Void)? = nil
    ) -> [WordMarkerSpan<B.Marker>] {
        let ns = blockText as NSString
        let totalLen = ns.length
        guard totalLen > 0 else { return [] }
        let limitUTF16 = min(totalLen, stopAtUTF16 ?? totalLen)
        let blockEndIdx = TextMarkerOps.markerIndex(blockEnd, on: backend)

        // Cap word-marker stepping on giant selections (e.g., 2000+ words) so capture stays instant (<150ms)
        let maxWordSteps = min(900, max(120, totalLen))
        let skipChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}"))
        var spans: [WordMarkerSpan<B.Marker>] = []
        var firedFirstStage = false

        // In Chromium/Electron (Antigravity, Claude, Chrome, Slack), `AXNextParagraphEndTextMarkerForTextMarker`
        // lands on a tree-level block boundary where `AXBoundsForTextMarkerRange` returns the full window rect.
        // Nudging across zero-width / whitespace / \u{FFFC} boundary markers snaps `cur` into the leaf
        // `AXStaticText` node so every word in continued paragraphs gets pixel-accurate highlight bounds.
        var cur = blockStart
        for _ in 0..<4 {
            if cur == blockEnd { break }
            if let eIdx = blockEndIdx, let cIdx = TextMarkerOps.markerIndex(cur, on: backend), cIdx >= eIdx {
                break
            }
            guard let nudged = backend.nextChar(from: cur).1, nudged != cur else { break }
            if let eIdx = blockEndIdx, let nIdx = TextMarkerOps.markerIndex(nudged, on: backend), nIdx > eIdx {
                break
            }
            let gapStr = backend.string(from: cur, to: nudged) ?? ""
            if gapStr.trimmingCharacters(in: skipChars).isEmpty {
                cur = nudged
            } else {
                break
            }
        }
        var offset = 0

        for _ in 0..<maxWordSteps {
            if offset >= limitUTF16 || cur == blockEnd { break }
            if let eIdx = blockEndIdx, let cIdx = TextMarkerOps.markerIndex(cur, on: backend), cIdx >= eIdx {
                break
            }

            guard let (wordStart, rawNextM) = TextMarkerOps.nextWordStep(from: cur, on: backend) else {
                break
            }
            if rawNextM == cur { break }

            let nextM: B.Marker
            if let eIdx = blockEndIdx,
               let nIdx = TextMarkerOps.markerIndex(rawNextM, on: backend),
               nIdx > eIdx {
                nextM = blockEnd
            } else {
                nextM = rawNextM
            }

            guard let piece = backend.string(from: wordStart, to: nextM), !piece.isEmpty else {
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
                let tightRange = ns.range(of: trimmedText, options: [], range: matchedRange)
                let finalRange = tightRange.location != NSNotFound ? tightRange : matchedRange

                let (tStart, tEnd) = TextMarkerOps.tightenedMarkerRange(
                    backend: backend,
                    start: wordStart,
                    end: nextM,
                    piece: piece,
                    skipChars: skipChars
                )

                spans.append(WordMarkerSpan(utf16Range: finalRange, startMarker: tStart, endMarker: tEnd))
            }

            if !firedFirstStage, let firstLimit = firstStageUTF16, offset >= firstLimit {
                firedFirstStage = true
                onFirstStageReady?(spans)
            }

            cur = nextM
        }

        return spans
    }
}
