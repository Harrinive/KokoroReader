import Foundation
import NaturalLanguage

/// A sentence slice produced from a source block, preserving exact UTF-16 offsets
/// into the original block so anchors and highlighters stay pixel-accurate.
public struct SentenceSlice: Equatable, Sendable {
    /// UTF-16 range inside the original input text.
    public let utf16Range: NSRange
    /// Original display text (trimmed of leading/trailing whitespace & object replacement chars).
    public let displayText: String
    /// Sanitized text safe to send to Kokoro TTS.
    public let spokenText: String

    public init(utf16Range: NSRange, displayText: String, spokenText: String) {
        self.utf16Range = utf16Range
        self.displayText = displayText
        self.spokenText = spokenText
    }
}

/// English-first sentence segmenter combining Apple's `NLTokenizer` with technical/academic
/// abbreviation protection and soft-splitting for very long unpunctuated clauses.
public struct SentenceSegmenter: Sendable {
    /// Soft maximum character length before attempting clause-level splitting for low time-to-first-audio.
    public let softMaxLength: Int

    private static let nonBreakingAbbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.",
        "vs.", "etc.", "e.g.", "i.e.", "cf.", "al.", "fig.", "figs.",
        "eq.", "eqs.", "sec.", "secs.", "ref.", "refs.", "ch.", "vol.",
        "no.", "nos.", "pp.", "p.", "approx.", "est.", "inc.", "ltd.",
        "u.s.", "u.k.", "ph.d.", "m.s.", "b.s.", "jan.", "feb.", "mar.",
        "apr.", "jun.", "jul.", "aug.", "sep.", "sept.", "oct.", "nov.", "dec."
    ]

    private static let hyphenLineBreakRegex = try? NSRegularExpression(pattern: "([A-Za-z])-\\s*[\\r\\n]+\\s*([a-z])")
    private static let gluedSentenceRegex = try? NSRegularExpression(pattern: "(?<=[a-z]{2}[.!?])(?=[A-Z][a-z])")

    public init(softMaxLength: Int = 200) {
        self.softMaxLength = softMaxLength
    }

    /// Clean raw AX text before TTS synthesis (removes Object Replacement Characters,
    /// folds Unicode Mathematical Alphanumeric Symbols to plain letters/Greek,
    /// joins PDF line-break hyphens like `supercon-\nducting`, and normalizes spacing).
    public static func sanitizeForSpeech(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\u{FFFC}", with: " ")
        s = s.replacingOccurrences(of: "\u{00A0}", with: " ")
        s = s.replacingOccurrences(of: "\u{200B}", with: "")
        s = normalizeMathAlphanumerics(s)
        // Rejoin soft line-break hyphenation common in PDFs (e.g. "supercon-\nducting" -> "superconducting")
        if let regex = Self.hyphenLineBreakRegex {
            let full = NSRange(location: 0, length: (s as NSString).length)
            s = regex.stringByReplacingMatches(in: s, range: full, withTemplate: "$1$2")
        }
        // Collapse internal newlines/tabs into single spaces for natural prosody
        let components = s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        s = components.joined(separator: " ")
        // Tidy stray spaces before closing/attaching punctuation left by KaTeX `.vlist-t` layout
        // (e.g. "O(n 2 )" -> "O(n 2)", "(x q ,z q )" -> "(x q,z q)")
        s = s.replacingOccurrences(of: " )", with: ")")
        s = s.replacingOccurrences(of: " ]", with: "]")
        s = s.replacingOccurrences(of: " }", with: "}")
        s = s.replacingOccurrences(of: " ,", with: ",")
        s = s.replacingOccurrences(of: " ;", with: ";")
        return s
    }

    /// Fold Unicode Mathematical Alphanumeric Symbols (`U+1D400...U+1D7FF`, e.g. `𝑁`, `𝐿`, `𝛼`, `𝜋`)
    /// and italic Planck `ℎ` (`U+210E`) to their base Latin/Greek/digit forms via NFKC so Kokoro speaks
    /// them crisply without altering `displayText` UTF-16 ranges or ordinary superscripts/fractions.
    private static func normalizeMathAlphanumerics(_ text: String) -> String {
        var needsFold = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (v >= 0x1D400 && v <= 0x1D7FF) || v == 0x210E {
                needsFold = true
                break
            }
        }
        guard needsFold else { return text }

        var out = String()
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (v >= 0x1D400 && v <= 0x1D7FF) || v == 0x210E {
                out.append(String(scalar).precomposedStringWithCompatibilityMapping)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Segment a text block into ordered `SentenceSlice`s, keeping exact UTF-16 offsets into `text`.
    public func segment(_ text: String) -> [SentenceSlice] {
        guard !text.isEmpty else { return [] }

        // First split on explicit paragraph breaks (\n\n or single \n when it looks like a heading/bullet break)
        let rawLineRanges = splitByNewlines(text)
        var rawSentenceRanges: [Range<String.Index>] = []

        for lineRange in rawLineRanges {
            let sub = splitParagraphIntoSentences(text, within: lineRange)
            rawSentenceRanges.append(contentsOf: sub)
        }

        // Apply soft-splitting to overly long sentences so first-audio latency stays low
        var finalRanges: [Range<String.Index>] = []
        for range in rawSentenceRanges {
            if text.distance(from: range.lowerBound, to: range.upperBound) > softMaxLength {
                finalRanges.append(contentsOf: softSplitLongSentence(text, range: range))
            } else {
                finalRanges.append(range)
            }
        }

        // Convert to trimmed SentenceSlices with exact UTF-16 ranges
        var slices: [SentenceSlice] = []
        for range in finalRanges {
            guard let trimmedRange = trimWhitespaceAndORC(text, range: range) else { continue }
            let display = String(text[trimmedRange])
            let spoken = Self.sanitizeForSpeech(display)
            guard hasSpeakableContent(spoken) else { continue }
            let nsRange = NSRange(trimmedRange, in: text)
            slices.append(SentenceSlice(utf16Range: nsRange, displayText: display, spokenText: spoken))
        }
        return slices
    }

    /// Split an already-segmented first sentence at a natural clause boundary (`;`, `:`, `—`, `,`, `)`)
    /// when it exceeds `maxLength` characters, so time-to-first-audio stays sub-second without
    /// breaking mid-phrase. Preserves exact UTF-16 offsets into `sourceText`.
    public func refineSliceForFastStart(
        _ slice: SentenceSlice,
        in sourceText: String,
        maxLength: Int = 150
    ) -> [SentenceSlice] {
        guard slice.displayText.count > maxLength,
              let fullRange = Range(slice.utf16Range, in: sourceText) else {
            return [slice]
        }

        let minFirstLen = max(55, maxLength / 2)
        guard sourceText.distance(from: fullRange.lowerBound, to: fullRange.upperBound) > maxLength else {
            return [slice]
        }

        let searchStart = sourceText.index(fullRange.lowerBound, offsetBy: minFirstLen)
        let target = sourceText.index(fullRange.lowerBound, offsetBy: maxLength)
        let clausePunctuation: [Character] = [";", ":", "—", ",", ")"]

        var splitIdx: String.Index? = nil
        for punct in clausePunctuation {
            if let found = sourceText[searchStart..<target].lastIndex(of: punct) {
                let after = sourceText.index(after: found)
                if after < fullRange.upperBound && sourceText[after].isWhitespace {
                    // Only split if the remaining tail is also substantial (>= 20 chars)
                    if sourceText.distance(from: after, to: fullRange.upperBound) >= 20 {
                        splitIdx = after
                        break
                    }
                }
            }
        }

        guard let cut = splitIdx else { return [slice] }

        var parts: [SentenceSlice] = []
        for subRange in [fullRange.lowerBound..<cut, cut..<fullRange.upperBound] {
            guard let trimmed = trimWhitespaceAndORC(sourceText, range: subRange) else { continue }
            let display = String(sourceText[trimmed])
            let spoken = Self.sanitizeForSpeech(display)
            guard hasSpeakableContent(spoken) else { continue }
            parts.append(SentenceSlice(
                utf16Range: NSRange(trimmed, in: sourceText),
                displayText: display,
                spokenText: spoken
            ))
        }
        return parts.count >= 2 ? parts : [slice]
    }

    // MARK: - Internal Helpers

    private func splitByNewlines(_ text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        var idx = text.startIndex

        while idx < text.endIndex {
            if text[idx] == "\n" || text[idx] == "\r" {
                let breakStart = idx
                var newlineCount = 0
                while idx < text.endIndex && (text[idx] == "\n" || text[idx] == "\r") {
                    if text[idx] == "\n" { newlineCount += 1 }
                    idx = text.index(after: idx)
                }

                // Always split on blank lines (\n\n).
                // On a single \n, keep lines joined when it looks like a soft PDF/column line wrap
                // (e.g. trailing hyphen "supercon-\nducting" or mid-sentence wrap into a lowercase word)
                // or a KaTeX `.katex-html` CSS vlist sub/superscript break (e.g. "O(n \n2\n )").
                let shouldBreak: Bool
                if newlineCount >= 2 {
                    shouldBreak = true
                } else {
                    shouldBreak = !isSoftOrInlineMathLineBreak(
                        in: text,
                        lineStart: start,
                        breakStart: breakStart,
                        afterBreak: idx
                    )
                }

                if shouldBreak {
                    if start < breakStart {
                        ranges.append(start..<breakStart)
                    }
                    start = idx
                }
            } else {
                idx = text.index(after: idx)
            }
        }
        if start < text.endIndex {
            ranges.append(start..<text.endIndex)
        }
        return ranges
    }

    private func isSoftOrInlineMathLineBreak(
        in text: String,
        lineStart: String.Index,
        breakStart: String.Index,
        afterBreak: String.Index
    ) -> Bool {
        let rawBefore = text[lineStart..<breakStart]
        let prevTrimmed = rawBefore.trimmingCharacters(in: .whitespaces)
        let nextLineEnd = text[afterBreak...].firstIndex(where: { $0 == "\n" || $0 == "\r" }) ?? text.endIndex
        let rawNextLine = text[afterBreak..<nextLineEnd]
        let nextTrimmed = rawNextLine.trimmingCharacters(in: .whitespaces)

        if prevTrimmed.hasSuffix("-") {
            return true
        }

        // KaTeX `.katex-html` `.vlist-t` table-cell struts use `\u{200B}` / `\t` around sub/superscripts.
        // Note: macOS Foundation's `.whitespacesAndNewlines` includes both `\t` and `\u{200B}`, so
        // strip only space/CR/LF/NBSP here to keep `\u{200B}` and `\t` visible.
        let spaceAndNewline = CharacterSet(charactersIn: " \n\r\u{00A0}")
        let prevKeepingStrut = rawBefore.trimmingCharacters(in: spaceAndNewline)
        if let last = prevKeepingStrut.unicodeScalars.last, last == "\u{200B}" || last == "\t" {
            return true
        }
        let nextNoHoriz = rawNextLine.trimmingCharacters(in: CharacterSet(charactersIn: " \u{00A0}"))
        if let first = nextNoHoriz.unicodeScalars.first, first == "\u{200B}" || first == "\t" {
            return true
        }
        if nextLineEnd < text.endIndex {
            var afterNextNL = nextLineEnd
            while afterNextNL < text.endIndex && (text[afterNextNL] == "\n" || text[afterNextNL] == "\r") {
                afterNextNL = text.index(after: afterNextNL)
            }
            if afterNextNL < text.endIndex {
                let followingNoHoriz = text[afterNextNL...].trimmingCharacters(in: CharacterSet(charactersIn: " \u{00A0}"))
                if let first = followingNoHoriz.unicodeScalars.first, first == "\u{200B}" || first == "\t" {
                    return true
                }
            }
        }

        // Attaching closing punctuation or math operators never begin a new prose paragraph.
        if let first = nextTrimmed.first, ")]},;:=+−×÷→←↔".contains(first) {
            return true
        }

        let endsWithTerminal: Bool = {
            guard let last = prevTrimmed.last else { return true }
            return ".!?:;\"')]}".contains(last)
        }()
        if !endsWithTerminal, let first = nextTrimmed.first, first.isLowercase {
            return true
        }

        // KaTeX superscripts without a `\u{200B}\t` strut (e.g. `"O(n \n2\n ) per measurement)"`):
        // a trailing space before `\n`, followed by a short no-space math token and another `\n`
        // into closing punctuation, math operator, or lowercase continuation.
        if !endsWithTerminal,
           rawBefore.last == " ",
           !nextTrimmed.isEmpty,
           nextTrimmed.count <= 12,
           !nextTrimmed.contains(where: \.isWhitespace),
           nextLineEnd < text.endIndex {
            var afterNextNL = nextLineEnd
            var nlCount = 0
            while afterNextNL < text.endIndex && (text[afterNextNL] == "\n" || text[afterNextNL] == "\r") {
                if text[afterNextNL] == "\n" { nlCount += 1 }
                afterNextNL = text.index(after: afterNextNL)
            }
            if nlCount == 1 && afterNextNL < text.endIndex {
                let tailTrimmed = text[afterNextNL...].trimmingCharacters(in: CharacterSet(charactersIn: " \u{00A0}"))
                if let tailFirst = tailTrimmed.first,
                   tailFirst.isLowercase || ")]}.,;:=+−×÷→←↔\u{200B}\t".contains(tailFirst) {
                    return true
                }
            }
        }

        return false
    }

    private func splitParagraphIntoSentences(_ text: String, within bounds: Range<String.Index>) -> [Range<String.Index>] {
        var raw: [Range<String.Index>] = []

        // Any `\n`, `\r`, `\t`, or `\u{200B}` still inside `bounds` was already classified as an
        // internal soft-wrap or KaTeX inline-math break by `splitByNewlines`. Replace those
        // single-UTF16-unit scalars 1-to-1 with `" "` when feeding `NLTokenizer` so it does not
        // shatter formulas like `"O(n \n2\n ) per measurement"` while keeping exact UTF-16 offsets.
        let sub = String(text[bounds])
        let needsFlatten = sub.utf16.contains { $0 == 0x000A || $0 == 0x000D || $0 == 0x0009 || $0 == 0x200B }
        if needsFlatten {
            let units: [UInt16] = sub.utf16.map { u in
                (u == 0x000A || u == 0x000D || u == 0x0009 || u == 0x200B) ? 0x0020 : u
            }
            let flat = String(utf16CodeUnits: units, count: units.count)
            let baseUTF16 = NSRange(bounds, in: text).location
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = flat
            tokenizer.enumerateTokens(in: flat.startIndex..<flat.endIndex) { tokenRange, _ in
                let localNS = NSRange(tokenRange, in: flat)
                let globalNS = NSRange(location: baseUTF16 + localNS.location, length: localNS.length)
                if let mapped = Range(globalNS, in: text) {
                    raw.append(mapped)
                }
                return true
            }
        } else {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            tokenizer.enumerateTokens(in: bounds) { tokenRange, _ in
                raw.append(tokenRange)
                return true
            }
        }
        if raw.isEmpty {
            return [bounds]
        }

        // Merge back false splits after known abbreviations (e.g., "Fig. 1", "Dr. Smith", "e.g. foo")
        // or decimal numbers / URLs.
        var merged: [Range<String.Index>] = []
        for seg in raw {
            if let prev = merged.last, shouldMergeWithPrevious(text: text, prev: prev, next: seg) {
                merged[merged.count - 1] = prev.lowerBound..<seg.upperBound
            } else {
                merged.append(seg)
            }
        }

        // Also split glued sentence boundaries without space (common in PDFs, e.g. "field.Module-to-module")
        var refined: [Range<String.Index>] = []
        for seg in merged {
            refined.append(contentsOf: splitGluedSentences(in: text, range: seg))
        }
        return refined
    }

    /// Splits PDF-artifact boundaries like `field.Module` where a lowercase word ends with `.`, `!`, or `?`
    /// immediately followed by a Capitalized word with no whitespace. Skips domains/acronyms.
    private func splitGluedSentences(in text: String, range: Range<String.Index>) -> [Range<String.Index>] {
        let sub = String(text[range])
        guard let regex = Self.gluedSentenceRegex else {
            return [range]
        }
        let nsSub = sub as NSString
        let matches = regex.matches(in: sub, range: NSRange(location: 0, length: nsSub.length))
        guard !matches.isEmpty else { return [range] }

        var parts: [Range<String.Index>] = []
        var cur = range.lowerBound
        for m in matches {
            let cutUTF16 = m.range.location
            guard let subIdx = Range(NSRange(location: cutUTF16, length: 0), in: sub)?.lowerBound else { continue }
            let offset = sub.distance(from: sub.startIndex, to: subIdx)
            let cutIdx = text.index(range.lowerBound, offsetBy: offset)
            if cutIdx > cur && cutIdx < range.upperBound {
                parts.append(cur..<cutIdx)
                cur = cutIdx
            }
        }
        if cur < range.upperBound {
            parts.append(cur..<range.upperBound)
        }
        return parts.isEmpty ? [range] : parts
    }

    private func shouldMergeWithPrevious(text: String, prev: Range<String.Index>, next: Range<String.Index>) -> Bool {
        let prevTrimmed = text[prev].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prevTrimmed.isEmpty else { return false }

        // Soft PDF line-wrap split by NLTokenizer at a single newline (e.g. "supercon-\nducting" or
        // mid-sentence wrap continuing with a lowercase letter)
        if prevTrimmed.hasSuffix("-") {
            return true
        }
        let nextTrimmed = text[next].trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = prevTrimmed.last,
           !".!?:;\"')]}".contains(last),
           let nextFirst = nextTrimmed.first,
           nextFirst.isLowercase {
            return true
        }

        // Last whitespace-separated token of previous segment
        let lastToken = prevTrimmed.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? prevTrimmed
        let lowerToken = lastToken.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "(\"'["))

        if Self.nonBreakingAbbreviations.contains(lowerToken) {
            return true
        }

        // Ordered list prefix like "1." or "12." at the start of a list item
        if prevTrimmed.count >= 2 && prevTrimmed.count <= 4,
           prevTrimmed.hasSuffix("."),
           prevTrimmed.dropLast().allSatisfy(\.isASCII),
           prevTrimmed.dropLast().allSatisfy(\.isNumber) {
            return true
        }

        // Single uppercase initial like "J." or "A." followed by a capitalized word
        if lastToken.count == 2,
           lastToken.hasSuffix("."),
           let first = lastToken.first,
           first.isUppercase {
            return true
        }

        // Decimal or version number split (e.g. "3." + "14" or "v2." + "0")
        if prevTrimmed.hasSuffix("."),
           let beforeDot = prevTrimmed.dropLast().last,
           beforeDot.isNumber,
           let nextFirst = text[next].trimmingCharacters(in: .whitespacesAndNewlines).first,
           nextFirst.isNumber {
            return true
        }

        // URL / domain split (previous token contains "://" or "doi:" without trailing whitespace)
        if lowerToken.contains("http://") || lowerToken.contains("https://") || lowerToken.contains("doi:") {
            let gap = text[prev.upperBound..<next.lowerBound]
            if gap.isEmpty { return true }
        }

        return false
    }

    private func softSplitLongSentence(_ text: String, range: Range<String.Index>) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var cursor = range.lowerBound

        while cursor < range.upperBound {
            let remaining = text.distance(from: cursor, to: range.upperBound)
            if remaining <= softMaxLength {
                result.append(cursor..<range.upperBound)
                break
            }

            let target = text.index(cursor, offsetBy: softMaxLength)
            let searchStart = text.index(cursor, offsetBy: max(60, softMaxLength / 2))

            // Prefer splitting at semicolon, colon, em-dash, or comma followed by whitespace
            var splitIdx: String.Index? = nil
            let clausePunctuation: [Character] = [";", ":", "—", ",", ")"]
            for punct in clausePunctuation {
                if let found = text[searchStart..<target].lastIndex(of: punct) {
                    let after = text.index(after: found)
                    if after < range.upperBound && text[after].isWhitespace {
                        splitIdx = after
                        break
                    }
                }
            }

            // Fallback: last whitespace before target
            if splitIdx == nil {
                splitIdx = text[searchStart..<target].lastIndex(where: \.isWhitespace)
            }

            let cut = splitIdx ?? target
            if cut <= cursor {
                result.append(cursor..<range.upperBound)
                break
            }
            result.append(cursor..<cut)
            cursor = cut
        }

        return result
    }

    private func trimWhitespaceAndORC(_ text: String, range: Range<String.Index>) -> Range<String.Index>? {
        var lower = range.lowerBound
        var upper = range.upperBound
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}\u{200B}"))

        while lower < upper,
              let scalar = text[lower].unicodeScalars.first,
              text[lower].unicodeScalars.count == 1,
              trimSet.contains(scalar) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if let scalar = text[prev].unicodeScalars.first,
               text[prev].unicodeScalars.count == 1,
               trimSet.contains(scalar) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? lower..<upper : nil
    }

    private func hasSpeakableContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }
}
