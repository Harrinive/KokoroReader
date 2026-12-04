import Foundation

/// Monotonic two-pointer anchor aligner mapping Kokoro's normalized word timestamps
/// back onto exact UTF-16 character ranges in the original `displayText`.
///
/// Handles:
/// - Repeated words ("the ... the ... the") without ever jumping backward
/// - Stripped punctuation & case differences
/// - Expanded normalizations (e.g., "$100" -> ["one", "hundred", "dollars"],
///   "2026" -> ["twenty", "twenty", "six"], "Dr." -> ["doctor"]) by anchoring
///   on the next matching token and spanning the intervening source range.
public struct WordAligner: Sendable {
    private struct SourceToken {
        let range: NSRange
        let raw: String
        let normalized: String
    }

    public init() {}

    public func align(displayText: String, timestamps: [WordTimestamp]) -> [AlignedWord] {
        guard !displayText.isEmpty, !timestamps.isEmpty else { return [] }

        let sourceTokens = tokenizeSource(displayText)
        guard !sourceTokens.isEmpty else { return [] }

        // Normalize timestamp words, keeping track of which timestamps are pure punctuation
        let tsNorms = timestamps.map { normalizeWord($0.word) }

        // Step 1: Greedy monotonic anchor matching with small forward lookahead
        var matchedSourceIndex = Array<Int?>(repeating: nil, count: timestamps.count)
        var srcCursor = 0

        for tsIdx in 0..<timestamps.count {
            let norm = tsNorms[tsIdx]
            guard !norm.isEmpty else { continue }

            // Search ahead within a bounded window so an expanded number/symbol doesn't skip too far
            let maxWindow = min(sourceTokens.count, srcCursor + 6)
            if let match = findMatch(norm: norm, in: sourceTokens, from: srcCursor, to: maxWindow) {
                matchedSourceIndex[tsIdx] = match
                srcCursor = match + 1
            }
        }

        // Step 2: Fill unmatched timestamps (e.g., "$100" -> "one hundred dollars", punctuation)
        // by bridging between the previous matched source token and the next matched source token.
        var aligned: [AlignedWord] = []
        aligned.reserveCapacity(timestamps.count)

        var tsIdx = 0
        while tsIdx < timestamps.count {
            let ts = timestamps[tsIdx]
            if let srcIdx = matchedSourceIndex[tsIdx] {
                aligned.append(AlignedWord(
                    sourceRange: sourceTokens[srcIdx].range,
                    startTime: ts.startTime,
                    endTime: ts.endTime,
                    spokenText: ts.word
                ))
                tsIdx += 1
                continue
            }

            // Collect contiguous run of unmatched timestamps
            let runStart = tsIdx
            while tsIdx < timestamps.count && matchedSourceIndex[tsIdx] == nil {
                tsIdx += 1
            }
            let runEnd = tsIdx - 1

            let prevSrc = (0..<runStart).reversed().compactMap { matchedSourceIndex[$0] }.first
            let nextSrc = (tsIdx..<timestamps.count).compactMap { matchedSourceIndex[$0] }.first

            let spanRange: NSRange?
            if let p = prevSrc, let n = nextSrc, p + 1 < n {
                // Bridge the exact source tokens sandwiched between the two anchors
                spanRange = unionRanges(sourceTokens[p + 1].range, sourceTokens[n - 1].range)
            } else if prevSrc == nil, let n = nextSrc, n > 0 {
                // Unmatched prefix (e.g. sentence starts with "$100" or "2026")
                spanRange = unionRanges(sourceTokens[0].range, sourceTokens[n - 1].range)
            } else if let p = prevSrc, nextSrc == nil, p + 1 < sourceTokens.count {
                // Unmatched suffix (e.g. sentence ends with "$100.")
                spanRange = unionRanges(sourceTokens[p + 1].range, sourceTokens[sourceTokens.count - 1].range)
            } else if let p = prevSrc {
                // Pure extra token/punctuation between adjacent anchors -> keep highlighting previous token
                spanRange = sourceTokens[p].range
            } else if let n = nextSrc {
                spanRange = sourceTokens[n].range
            } else {
                // Nothing matched at all (e.g., entire sentence is numbers): map whole text
                spanRange = NSRange(location: 0, length: (displayText as NSString).length)
            }

            if let range = spanRange {
                for i in runStart...runEnd {
                    aligned.append(AlignedWord(
                        sourceRange: range,
                        startTime: timestamps[i].startTime,
                        endTime: timestamps[i].endTime,
                        spokenText: timestamps[i].word
                    ))
                }
            }
        }

        return aligned
    }

    /// Find the active `AlignedWord` for a given playback time in seconds.
    public static func activeWord(at time: Double, in words: [AlignedWord]) -> AlignedWord? {
        guard !words.isEmpty else { return nil }
        // Direct hit inside [startTime, endTime]
        if let exact = words.first(where: { time >= $0.startTime && time <= $0.endTime }) {
            return exact
        }
        // In brief silence gap between words: keep highlighting the most recently started word
        if let lastStarted = words.last(where: { time >= $0.startTime }) {
            return lastStarted
        }
        return words.first
    }

    // MARK: - Tokenization & Matching

    private func tokenizeSource(_ text: String) -> [SourceToken] {
        let ns = text as NSString
        var tokens: [SourceToken] = []
        var idx = 0
        let length = ns.length

        while idx < length {
            // Skip whitespace
            while idx < length,
                  let scalar = UnicodeScalar(ns.character(at: idx)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) {
                idx += 1
            }
            guard idx < length else { break }

            let start = idx
            while idx < length,
                  let scalar = UnicodeScalar(ns.character(at: idx)),
                  !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                idx += 1
            }

            let rawRange = NSRange(location: start, length: idx - start)
            let raw = ns.substring(with: rawRange)

            // Split hyphenated or slash-separated compound words (e.g. "cycle-space", "read/write")
            // into subtokens so Kokoro's word timestamps can highlight each half accurately.
            let subRanges = splitCompoundToken(raw: raw, baseOffset: start)
            for subRange in subRanges {
                let subStr = ns.substring(with: subRange)
                let trimmedRange = trimSurroundingPunctuation(in: ns, range: subRange)
                let finalRange = trimmedRange.length > 0 ? trimmedRange : subRange
                let finalRaw = ns.substring(with: finalRange)
                tokens.append(SourceToken(
                    range: finalRange,
                    raw: finalRaw,
                    normalized: normalizeWord(finalRaw.isEmpty ? subStr : finalRaw)
                ))
            }
        }
        return tokens
    }

    private func splitCompoundToken(raw: String, baseOffset: Int) -> [NSRange] {
        let ns = raw as NSString
        var parts: [NSRange] = []
        var partStart = 0

        for i in 0..<ns.length {
            let ch = ns.character(at: i)
            // Split on hyphen (-), en-dash (–), em-dash (—), or slash (/) when inside a word
            let isSplitChar = (ch == 0x002D || ch == 0x2013 || ch == 0x2014 || ch == 0x002F)
            if isSplitChar && i > partStart && i + 1 < ns.length {
                parts.append(NSRange(location: baseOffset + partStart, length: i - partStart))
                partStart = i + 1
            }
        }
        if partStart < ns.length {
            parts.append(NSRange(location: baseOffset + partStart, length: ns.length - partStart))
        }
        return parts.isEmpty ? [NSRange(location: baseOffset, length: ns.length)] : parts
    }

    private func trimSurroundingPunctuation(in ns: NSString, range: NSRange) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        let trimChars = CharacterSet(charactersIn: ".,!?;:\"'()[]{}“”‘’«»…•*")

        while start < end,
              let scalar = UnicodeScalar(ns.character(at: start)),
              trimChars.contains(scalar) {
            start += 1
        }
        while end > start,
              let scalar = UnicodeScalar(ns.character(at: end - 1)),
              trimChars.contains(scalar) {
            end -= 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private func normalizeWord(_ word: String) -> String {
        let folded = word
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" })
    }

    private func findMatch(norm: String, in tokens: [SourceToken], from start: Int, to end: Int) -> Int? {
        // Exact normalized match first
        for i in start..<end {
            if tokens[i].normalized == norm {
                return i
            }
        }
        // Contraction / apostrophe-stripped match (e.g., "don't" vs "dont")
        let stripped = norm.replacingOccurrences(of: "'", with: "")
        for i in start..<end {
            let tokStripped = tokens[i].normalized.replacingOccurrences(of: "'", with: "")
            if !tokStripped.isEmpty && tokStripped == stripped {
                return i
            }
        }
        // Prefix match for mild morphological/abbreviation differences (min 3 chars)
        if stripped.count >= 3 {
            for i in start..<end {
                let tokStripped = tokens[i].normalized.replacingOccurrences(of: "'", with: "")
                if tokStripped.count >= 3 && (tokStripped.hasPrefix(stripped) || stripped.hasPrefix(tokStripped)) {
                    return i
                }
            }
        }
        return nil
    }

    private func unionRanges(_ a: NSRange, _ b: NSRange) -> NSRange {
        let loc = min(a.location, b.location)
        let end = max(a.location + a.length, b.location + b.length)
        return NSRange(location: loc, length: max(0, end - loc))
    }
}
