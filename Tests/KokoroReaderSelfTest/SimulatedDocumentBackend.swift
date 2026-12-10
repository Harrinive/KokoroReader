import Foundation
import ApplicationServices
import CoreGraphics
import KokoroReaderCore

/// Engine rendering quirks faithfully mirrored by `SimulatedDocumentBackend`.
enum SimEngine {
    /// Safari / OpenResearch / WKWebView:
    /// - `AXNextParagraphEnd` + `AXNextWordEnd` + `AXTextMarkerRangeForUnorderedTextMarkers`
    /// - `element(for:)` at a left boundary points to the preceding segment's leaf node
    /// - Optional zero-length boundary marker after `AXDocumentMath` (`</math>`)
    case webKit
    /// VS Code / Antigravity / Chrome / Claude Desktop / Slack / Obsidian:
    /// - `AXNextParagraphEnd` + `AXNextWordEnd` + `AXTextMarkerRangeForUnorderedTextMarkers`
    /// - Node-local `AXIndexForTextMarker` (disabled as global index by `TextMarkerCapabilities`)
    case chromium
    /// Zotero (`llm-for-zotero`) / Firefox:
    /// - Omits `AXNextParagraphEnd` & `AXNextWordEnd` (returns `.attributeUnsupported`)
    /// - Uses `AXParagraphTextMarkerRange` + `AXRightWordTextMarkerRange` + global `AXIndexForTextMarker`
    /// - `element(for:)` at a left boundary points to the preceding segment's leaf node
    /// - `paragraphRange(for: segEnd)` returns the following segment
    /// - `rightWordRange(for: boundary)` returns empty `[m, m]` requiring 1-char nudge
    case gecko
}

struct SimNode: Equatable, Sendable {
    let id: Int
    let descriptor: AXNodeDescriptor

    init(_ id: Int, _ descriptor: AXNodeDescriptor) {
        self.id = id
        self.descriptor = descriptor
    }
}

struct SimMarker: Equatable, Sendable {
    let offset: Int
    let epoch: Int
    let atPreBoundary: Bool

    init(_ offset: Int, epoch: Int = 0, atPreBoundary: Bool = false) {
        self.offset = offset
        self.epoch = epoch
        self.atPreBoundary = atPreBoundary
    }
}

struct SimSegment: Sendable {
    let text: String
    /// Leaf-to-root ancestor chain for this segment (index 0 is leaf `AXStaticText` / button).
    let ancestors: [SimNode]
    /// Simulated Quartz Y coordinate for highlight line-merging checks.
    let lineY: CGFloat
    /// Simulates WebKit's zero-length boundary step right after `</math>`.
    let hasTrailingEmptyBoundary: Bool

    init(
        _ text: String,
        ancestors: [SimNode],
        lineY: CGFloat = 200,
        hasTrailingEmptyBoundary: Bool = false
    ) {
        self.text = text
        self.ancestors = ancestors
        self.lineY = lineY
        self.hasTrailingEmptyBoundary = hasTrailingEmptyBoundary
    }
}

/// Deterministic in-memory `TextMarkerBackend` simulating WebKit, Chromium/Electron, and Gecko
/// accessibility trees, text markers, boundary quirks, highlight rects, and React re-render invalidation.
final class SimulatedDocumentBackend: TextMarkerBackend, @unchecked Sendable {
    typealias Marker = SimMarker
    typealias Element = Int

    struct BuiltSegment {
        let segment: SimSegment
        let start: Int
        let end: Int
    }

    let engine: SimEngine
    let capabilities: TextMarkerCapabilities
    let windowFrame: CGRect
    private let fullText: String
    private let fullNS: NSString
    private let segments: [BuiltSegment]
    private let elementChains: [Int: [(element: Int, descriptor: AXNodeDescriptor)]]
    private let elementSpans: [Int: (start: Int, end: Int)]

    private let lock = NSLock()
    private var currentEpoch: Int
    private var alive: Bool
    private var selectionUTF16: (start: Int, end: Int)?

    init(
        engine: SimEngine,
        segments rawSegments: [SimSegment],
        selection: (start: Int, end: Int)? = nil,
        windowFrame: CGRect = CGRect(x: 100, y: 100, width: 900, height: 700),
        epoch: Int = 0
    ) {
        self.engine = engine
        switch engine {
        case .webKit:
            self.capabilities = TextMarkerCapabilities(parameterizedAttributes: [
                "AXNextParagraphEndTextMarkerForTextMarker",
                "AXParagraphTextMarkerRangeForTextMarker",
                "AXNextWordEndTextMarkerForTextMarker",
                "AXRightWordTextMarkerRangeForTextMarker",
                "AXTextMarkerRangeForUnorderedTextMarkers",
                "AXTextMarkerRangeForUIElement",
                "AXStringForTextMarkerRange",
                "AXBoundsForTextMarkerRange"
            ])
        case .chromium:
            self.capabilities = TextMarkerCapabilities(parameterizedAttributes: [
                "AXNextParagraphEndTextMarkerForTextMarker",
                "AXParagraphTextMarkerRangeForTextMarker",
                "AXNextWordEndTextMarkerForTextMarker",
                "AXRightWordTextMarkerRangeForTextMarker",
                "AXIndexForTextMarker",
                "AXTextMarkerRangeForUnorderedTextMarkers",
                "AXTextMarkerRangeForUIElement",
                "AXStringForTextMarkerRange",
                "AXBoundsForTextMarkerRange"
            ])
        case .gecko:
            self.capabilities = TextMarkerCapabilities(parameterizedAttributes: [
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
        }
        self.windowFrame = windowFrame
        self.currentEpoch = epoch
        self.alive = true
        self.selectionUTF16 = selection

        var combined = ""
        var built: [BuiltSegment] = []
        var chains: [Int: [(element: Int, descriptor: AXNodeDescriptor)]] = [:]
        var spans: [Int: (start: Int, end: Int)] = [:]
        var cursor = 0

        for seg in rawSegments {
            let len = (seg.text as NSString).length
            let start = cursor
            let end = cursor + len
            combined.append(seg.text)
            built.append(BuiltSegment(segment: seg, start: start, end: end))

            for idx in 0..<seg.ancestors.count {
                let node = seg.ancestors[idx]
                if chains[node.id] == nil {
                    chains[node.id] = seg.ancestors[idx...].map { ($0.id, $0.descriptor) }
                }
                if let existing = spans[node.id] {
                    spans[node.id] = (min(existing.start, start), max(existing.end, end))
                } else {
                    spans[node.id] = (start, end)
                }
            }
            cursor = end
        }

        self.fullText = combined
        self.fullNS = combined as NSString
        self.segments = built
        self.elementChains = chains
        self.elementSpans = spans
    }

    var totalUTF16Length: Int { fullNS.length }

    /// Convenience helper to select the first occurrence of `substring` (optionally reversed to test
    /// bottom-to-top drag normalization).
    func select(substring: String, reversed: Bool = false) {
        let r = fullNS.range(of: substring)
        precondition(r.location != NSNotFound, "Substring not found in simulated doc: \(substring)")
        let pair = reversed ? (r.location + r.length, r.location) : (r.location, r.location + r.length)
        lock.withLock { selectionUTF16 = pair }
    }

    func select(utf16Start: Int, utf16End: Int) {
        lock.withLock { selectionUTF16 = (utf16Start, utf16End) }
    }

    /// Simulate an Electron/React re-render detaching the old target & invalidating old markers.
    func simulateStaleTargetAndMarkers() {
        lock.withLock {
            currentEpoch += 1
            alive = false
        }
    }

    private func isValid(_ marker: SimMarker) -> Bool {
        lock.withLock { alive && marker.epoch == currentEpoch }
    }

    private func segmentIndex(containing offset: Int, preferPrecedingAtBoundary: Bool) -> Int? {
        guard !segments.isEmpty else { return nil }
        if offset <= 0 { return 0 }
        if offset >= fullNS.length { return segments.count - 1 }
        if preferPrecedingAtBoundary {
            if let exactEnd = segments.lastIndex(where: { $0.end == offset && $0.start < $0.end }) {
                return exactEnd
            }
        }
        if let idx = segments.firstIndex(where: { offset >= $0.start && offset < $0.end }) {
            return idx
        }
        return segments.lastIndex(where: { offset >= $0.start })
    }

    private func scalarEnd(after utf16Offset: Int) -> Int? {
        guard utf16Offset >= 0 && utf16Offset < fullNS.length else { return nil }
        let unit = fullNS.character(at: utf16Offset)
        if unit >= 0xD800 && unit <= 0xDBFF && utf16Offset + 1 < fullNS.length {
            return utf16Offset + 2
        }
        return utf16Offset + 1
    }

    private func scalarStart(before utf16Offset: Int) -> Int? {
        guard utf16Offset > 0 && utf16Offset <= fullNS.length else { return nil }
        let prev = utf16Offset - 1
        let unit = fullNS.character(at: prev)
        if unit >= 0xDC00 && unit <= 0xDFFF && prev > 0 {
            return prev - 1
        }
        return prev
    }

    // MARK: - TextMarkerBackend

    func nextParagraphEnd(from marker: SimMarker) -> (AXError, SimMarker?) {
        guard isValid(marker) else { return (.invalidUIElement, nil) }
        if engine == .gecko { return (.attributeUnsupported, nil) }

        if marker.atPreBoundary {
            // Crossing the zero-length post-</math> boundary marker yields an empty step to (offset, false)
            return (.success, SimMarker(marker.offset, epoch: marker.epoch, atPreBoundary: false))
        }
        guard marker.offset < fullNS.length else { return (.success, marker) }

        // Find the segment starting at or containing `marker.offset`
        guard let idx = segments.firstIndex(where: { marker.offset >= $0.start && marker.offset < $0.end }) else {
            return (.success, marker)
        }
        let seg = segments[idx]
        let pre = (engine == .webKit && seg.segment.hasTrailingEmptyBoundary)
        return (.success, SimMarker(seg.end, epoch: marker.epoch, atPreBoundary: pre))
    }

    func paragraphRange(for marker: SimMarker) -> (AXError, (start: SimMarker, end: SimMarker)?) {
        guard isValid(marker) else { return (.invalidUIElement, nil) }
        guard !segments.isEmpty else { return (.noValue, nil) }

        let idx: Int
        if marker.offset >= fullNS.length {
            if engine == .gecko {
                return (.success, (marker, marker))
            }
            idx = segments.count - 1
        } else if let found = segments.firstIndex(where: { marker.offset >= $0.start && marker.offset < $0.end }) {
            idx = found
        } else {
            idx = segments.count - 1
        }
        let seg = segments[idx]
        let pre = (engine == .webKit && seg.segment.hasTrailingEmptyBoundary)
        return (
            .success,
            (
                SimMarker(seg.start, epoch: marker.epoch),
                SimMarker(seg.end, epoch: marker.epoch, atPreBoundary: pre)
            )
        )
    }

    func nextWordEnd(from marker: SimMarker) -> (AXError, SimMarker?) {
        guard isValid(marker) else { return (.invalidUIElement, nil) }
        if engine == .gecko { return (.attributeUnsupported, nil) }
        guard let end = computeNextWordEnd(from: marker.offset) else {
            return (.success, marker)
        }
        return (.success, SimMarker(end, epoch: marker.epoch))
    }

    func rightWordRange(for marker: SimMarker) -> (start: SimMarker, end: SimMarker)? {
        guard isValid(marker) else { return nil }
        guard marker.offset < fullNS.length else { return (marker, marker) }

        // Faithful Gecko quirk: at a segment's exact start boundary, return empty `[m, m]` so
        // `nextWordStepViaRightRange` must exercise its 1-char boundary nudge!
        if engine == .gecko,
           marker.offset > 0,
           segments.contains(where: { $0.start == marker.offset }) {
            return (marker, marker)
        }
        guard let end = computeNextWordEnd(from: marker.offset) else {
            return (marker, marker)
        }
        return (SimMarker(marker.offset, epoch: marker.epoch), SimMarker(end, epoch: marker.epoch))
    }

    private func computeNextWordEnd(from offset: Int) -> Int? {
        guard offset < fullNS.length else { return nil }
        guard let segIdx = segments.firstIndex(where: { offset >= $0.start && offset < $0.end }) else {
            return nil
        }
        let segEnd = segments[segIdx].end
        var pos = offset

        func classify(_ u: unichar) -> Int {
            // 0 = whitespace/control/ZWSP/ORC, 1 = alphanumeric/astral, 2 = punctuation/symbol
            if u == 0x0020 || u == 0x000A || u == 0x000D || u == 0x0009 || u == 0x00A0 || u == 0x200B || u == 0xFFFC {
                return 0
            }
            if u >= 0xD800 && u <= 0xDFFF { return 1 } // astral math symbol (e.g. 𝐿, 𝑁)
            if let sc = Unicode.Scalar(u), CharacterSet.alphanumerics.contains(sc) {
                return 1
            }
            return 2
        }

        // Skip leading whitespace (WebKit/Chromium include leading whitespace with the word)
        while pos < segEnd && classify(fullNS.character(at: pos)) == 0 {
            guard let next = scalarEnd(after: pos) else { break }
            pos = next
        }
        if pos >= segEnd {
            return segEnd > offset ? segEnd : nil
        }

        let firstClass = classify(fullNS.character(at: pos))
        if firstClass == 2 {
            // Punctuation / operator token: advance 1 scalar
            let next = scalarEnd(after: pos) ?? segEnd
            return min(segEnd, next)
        }
        // Alphanumeric word run
        while pos < segEnd && classify(fullNS.character(at: pos)) == 1 {
            guard let next = scalarEnd(after: pos) else { break }
            pos = next
        }
        return min(segEnd, pos)
    }

    func nextChar(from marker: SimMarker) -> (AXError, SimMarker?) {
        guard isValid(marker) else { return (.invalidUIElement, nil) }
        if marker.atPreBoundary {
            return (.success, SimMarker(marker.offset, epoch: marker.epoch, atPreBoundary: false))
        }
        guard let next = scalarEnd(after: marker.offset) else {
            return (.success, marker)
        }
        return (.success, SimMarker(next, epoch: marker.epoch))
    }

    func previousChar(from marker: SimMarker) -> SimMarker? {
        guard isValid(marker) else { return nil }
        guard let prev = scalarStart(before: marker.offset) else { return marker }
        return SimMarker(prev, epoch: marker.epoch)
    }

    func string(from start: SimMarker, to end: SimMarker) -> String? {
        guard isValid(start), isValid(end) else { return nil }
        let lo = max(0, min(start.offset, end.offset))
        let hi = min(fullNS.length, max(start.offset, end.offset))
        if lo >= hi { return "" }
        return fullNS.substring(with: NSRange(location: lo, length: hi - lo))
    }

    func bounds(from start: SimMarker, to end: SimMarker) -> CGRect? {
        guard isValid(start), isValid(end) else { return nil }
        let lo = max(0, min(start.offset, end.offset))
        let hi = min(fullNS.length, max(start.offset, end.offset))
        guard hi > lo,
              let segIdx = segmentIndex(containing: lo, preferPrecedingAtBoundary: false) else {
            return nil
        }
        let seg = segments[segIdx]
        let localX = CGFloat(lo - seg.start) * 8.0
        let width = max(6.0, CGFloat(hi - lo) * 8.0)
        return CGRect(x: windowFrame.minX + 20 + localX, y: seg.segment.lineY, width: min(width, windowFrame.width - 40), height: 18)
    }

    func element(for marker: SimMarker) -> Int? {
        guard isValid(marker) else { return nil }
        let preferPrev = (engine == .webKit || engine == .gecko)
        guard let idx = segmentIndex(containing: marker.offset, preferPrecedingAtBoundary: preferPrev) else {
            return nil
        }
        return segments[idx].segment.ancestors.first?.id
    }

    func ancestorChain(for element: Int, maxDepth: Int) -> [(element: Int, descriptor: AXNodeDescriptor)] {
        guard let chain = elementChains[element] else { return [] }
        return Array(chain.prefix(maxDepth))
    }

    func markerRange(for element: Int) -> (start: SimMarker, end: SimMarker)? {
        let ep = lock.withLock { alive ? currentEpoch : -1 }
        guard ep >= 0, let span = elementSpans[element] else { return nil }
        let hasPreBoundary = engine == .webKit && segments.contains {
            $0.end == span.end && $0.segment.hasTrailingEmptyBoundary
        }
        return (
            SimMarker(span.start, epoch: ep),
            SimMarker(span.end, epoch: ep, atPreBoundary: hasPreBoundary)
        )
    }

    func orderedRange(of a: SimMarker, and b: SimMarker) -> (start: SimMarker, end: SimMarker)? {
        guard isValid(a), isValid(b) else { return nil }
        if a.offset < b.offset { return (a, b) }
        if b.offset < a.offset { return (b, a) }
        if a.atPreBoundary && !b.atPreBoundary { return (a, b) }
        if b.atPreBoundary && !a.atPreBoundary { return (b, a) }
        return (a, b)
    }

    func markerIndex(_ marker: SimMarker) -> Int? {
        guard isValid(marker) else { return nil }
        if engine == .gecko {
            return marker.offset
        }
        if engine == .chromium {
            // Node-local offset (intentionally non-monotonic across nodes)
            if let idx = segmentIndex(containing: marker.offset, preferPrecedingAtBoundary: false) {
                return marker.offset - segments[idx].start
            }
            return 0
        }
        return nil
    }

    func startMarker() -> SimMarker? {
        let (ok, ep) = lock.withLock { (alive, currentEpoch) }
        return ok ? SimMarker(0, epoch: ep) : nil
    }

    func endMarker() -> SimMarker? {
        let (ok, ep) = lock.withLock { (alive, currentEpoch) }
        return ok ? SimMarker(fullNS.length, epoch: ep) : nil
    }

    func selectedRange() -> (start: SimMarker, end: SimMarker)? {
        let (ok, ep, sel) = lock.withLock { (alive, currentEpoch, selectionUTF16) }
        guard ok, let s = sel else { return nil }
        return (SimMarker(s.start, epoch: ep), SimMarker(s.end, epoch: ep))
    }

    func liveWindowFrame() -> CGRect? {
        windowFrame
    }

    func isTargetAlive() -> Bool {
        lock.withLock { alive }
    }

    func refreshTargetIfNeeded(appInfo: CapturedAppInfo) -> SimulatedDocumentBackend? {
        let (isAlive, ep, sel) = lock.withLock { (alive, currentEpoch, selectionUTF16) }
        guard !isAlive else { return nil }
        let refreshed = SimulatedDocumentBackend(
            engine: engine,
            segments: segments.map(\.segment),
            selection: sel,
            windowFrame: windowFrame,
            epoch: ep
        )
        return refreshed
    }
}
