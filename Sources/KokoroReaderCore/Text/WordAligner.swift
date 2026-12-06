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
        var matchedSourceRanges = Array<ClosedRange<Int>?>(repeating: nil, count: timestamps.count)
        var srcCursor = 0

        for tsIdx in 0..<timestamps.count {
            let norm = tsNorms[tsIdx]
            guard !norm.isEmpty else { continue }

            // Search ahead within a bounded window so an expanded number/symbol doesn't skip too far
            let maxWindow = min(sourceTokens.count, srcCursor + 6)
            if let match = findMatch(norm: norm, in: sourceTokens, from: srcCursor, to: maxWindow) {
                matchedSourceRanges[tsIdx] = match
                srcCursor = match.upperBound + 1
            }
        }

        // Step 2: Fill unmatched timestamps (e.g., "$100" -> "one hundred dollars", punctuation)
        // by bridging between the previous matched source token and the next matched source token.
        var aligned: [AlignedWord] = []
        aligned.reserveCapacity(timestamps.count)

        var tsIdx = 0
        while tsIdx < timestamps.count {
            let ts = timestamps[tsIdx]
            if let srcRange = matchedSourceRanges[tsIdx] {
                let union = unionRanges(sourceTokens[srcRange.lowerBound].range, sourceTokens[srcRange.upperBound].range)
                aligned.append(AlignedWord(
                    sourceRange: union,
                    startTime: ts.startTime,
                    endTime: ts.endTime,
                    spokenText: ts.word
                ))
                tsIdx += 1
                continue
            }

            // Collect contiguous run of unmatched timestamps
            let runStart = tsIdx
            while tsIdx < timestamps.count && matchedSourceRanges[tsIdx] == nil {
                tsIdx += 1
            }
            let runEnd = tsIdx - 1

            let prevSrc = (0..<runStart).reversed().compactMap { matchedSourceRanges[$0]?.upperBound }.first
            let nextSrc = (tsIdx..<timestamps.count).compactMap { matchedSourceRanges[$0]?.lowerBound }.first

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

    private static let surroundingPunctuation = CharacterSet(charactersIn: ".,!?;:\"'()[]{}“”‘’«»…•*")
    private static let compoundSeparators: Set<Unicode.Scalar> = [
        Unicode.Scalar(0x002D)!, // hyphen-minus (-)
        Unicode.Scalar(0x2013)!, // en-dash (–)
        Unicode.Scalar(0x2014)!, // em-dash (—)
        Unicode.Scalar(0x002F)!  // slash (/)
    ]

    private func tokenizeSource(_ text: String) -> [SourceToken] {
        // Iterate over Unicode scalars rather than UTF-16 code units so non-BMP characters
        // (mathematical alphanumeric symbols like `𝐿` U+1D43F / `𝑁` U+1D441, emoji, etc.)
        // are decoded cleanly as whole scalars instead of stalling on UTF-16 surrogate halves.
        let scalars = text.unicodeScalars
        var tokens: [SourceToken] = []
        var idx = scalars.startIndex
        let end = scalars.endIndex

        while idx < end {
            // Skip whitespace
            while idx < end && CharacterSet.whitespacesAndNewlines.contains(scalars[idx]) {
                idx = scalars.index(after: idx)
            }
            guard idx < end else { break }

            let start = idx
            while idx < end && !CharacterSet.whitespacesAndNewlines.contains(scalars[idx]) {
                idx = scalars.index(after: idx)
            }

            // Split hyphenated or slash-separated compound words (e.g. "cycle-space", "read/write")
            // into subtokens so Kokoro's word timestamps can highlight each half accurately.
            let subRanges = splitCompoundToken(in: scalars, range: start..<idx)
            for subRange in subRanges {
                let trimmedRange = trimSurroundingPunctuation(in: scalars, range: subRange)
                let finalRange = trimmedRange.lowerBound < trimmedRange.upperBound ? trimmedRange : subRange
                let finalRaw = String(scalars[finalRange])
                let fallbackRaw = finalRaw.isEmpty ? String(scalars[subRange]) : finalRaw
                tokens.append(SourceToken(
                    range: NSRange(finalRange, in: text),
                    raw: finalRaw,
                    normalized: normalizeWord(fallbackRaw)
                ))
            }
        }
        return tokens
    }

    private func splitCompoundToken(
        in scalars: String.UnicodeScalarView,
        range: Range<String.UnicodeScalarView.Index>
    ) -> [Range<String.UnicodeScalarView.Index>] {
        var parts: [Range<String.UnicodeScalarView.Index>] = []
        var partStart = range.lowerBound
        var idx = range.lowerBound

        while idx < range.upperBound {
            let next = scalars.index(after: idx)
            if Self.compoundSeparators.contains(scalars[idx]) && idx > partStart && next < range.upperBound {
                parts.append(partStart..<idx)
                partStart = next
            }
            idx = next
        }
        if partStart < range.upperBound {
            parts.append(partStart..<range.upperBound)
        }
        return parts.isEmpty ? [range] : parts
    }

    private func trimSurroundingPunctuation(
        in scalars: String.UnicodeScalarView,
        range: Range<String.UnicodeScalarView.Index>
    ) -> Range<String.UnicodeScalarView.Index> {
        var start = range.lowerBound
        var end = range.upperBound

        while start < end && Self.surroundingPunctuation.contains(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let prev = scalars.index(before: end)
            if Self.surroundingPunctuation.contains(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        return start..<end
    }

    private func normalizeWord(_ word: String) -> String {
        let folded = word
            .precomposedStringWithCompatibilityMapping
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" })
    }

    private func findMatch(norm: String, in tokens: [SourceToken], from start: Int, to end: Int) -> ClosedRange<Int>? {
        // Exact normalized match first
        for i in start..<end {
            if tokens[i].normalized == norm {
                return i...i
            }
        }
        // Contraction / apostrophe-stripped match (e.g., "don't" vs "dont")
        let stripped = norm.replacingOccurrences(of: "'", with: "")
        for i in start..<end {
            let tokStripped = tokens[i].normalized.replacingOccurrences(of: "'", with: "")
            if !tokStripped.isEmpty && tokStripped == stripped {
                return i...i
            }
        }
        // Compound multi-subtoken match (e.g., Kokoro returning "supp-spurious-modes" or "N-cell"
        // as one timestamp when the source was split into hyphen/slash subtokens).
        if stripped.count >= 2 {
            for i in start..<end {
                let first = tokens[i].normalized.replacingOccurrences(of: "'", with: "")
                guard !first.isEmpty, stripped.hasPrefix(first) else { continue }
                var combined = first
                let concatLimit = min(tokens.count, i + 12)
                for j in (i + 1)..<concatLimit {
                    let piece = tokens[j].normalized.replacingOccurrences(of: "'", with: "")
                    guard !piece.isEmpty else { break }
                    combined += piece
                    if combined == stripped {
                        return i...j
                    }
                    if !stripped.hasPrefix(combined) {
                        break
                    }
                }
            }
        }
        // Prefix match for mild morphological/abbreviation differences (min 3 chars)
        if stripped.count >= 3 {
            for i in start..<end {
                let tokStripped = tokens[i].normalized.replacingOccurrences(of: "'", with: "")
                if tokStripped.count >= 3 && (tokStripped.hasPrefix(stripped) || stripped.hasPrefix(tokStripped)) {
                    return i...i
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
