import Foundation
import NaturalLanguage

/// One piece of a long source text (SPEC 7.4).
public struct TextChunk: Sendable, Equatable {
    public let text: String
    /// True for the first chunk of a paragraph; the join puts a blank line
    /// before it.
    public let startsParagraph: Bool
    public let index: Int
    public let total: Int

    public init(text: String, startsParagraph: Bool, index: Int, total: Int) {
        self.text = text
        self.startsParagraph = startsParagraph
        self.index = index
        self.total = total
    }
}

/// Splits a long source text so that one request stays inside the engine's
/// window (SPEC 7.4).
///
/// The limit is expressed as a weighted length: CJK characters count double,
/// so "1,200 characters, or 600 for Japanese" becomes a single threshold of
/// 1,200. A request's input, context, glossary and output together must stay
/// under 4,096 tokens (`-c 16384 --parallel 4`), which this keeps comfortably.
public enum TextChunker {
    public static let weightedLimit = 1200

    public static func weightedLength(_ text: String) -> Int {
        weightedLength(text[...])
    }

    public static func weightedLength(_ text: Substring) -> Int {
        let fast = text.utf8.withContiguousStorageIfAvailable { buf -> Int in
            Self.weightedLengthUTF8(buf, limit: Int.max)
        }
        if let fast { return fast }
        var total = 0
        for scalar in text.unicodeScalars {
            total += weight(scalar)
        }
        return total
    }

    public static func needsSplitting(_ text: String) -> Bool {
        // Every Unicode scalar has weight <= its UTF-8 byte count (ASCII: 1<=1,
        // CJK 3-byte: 2<=3, Ext B 4-byte: 2<=4), so short texts never split.
        if text.utf8.count <= weightedLimit { return false }
        let fast = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            Self.weightedLengthUTF8(buf, limit: weightedLimit) > weightedLimit
        }
        if let fast { return fast }
        var total = 0
        for scalar in text.unicodeScalars {
            total += weight(scalar)
            if total > weightedLimit { return true }
        }
        return false
    }

    public static func chunks(from text: String) -> [TextChunk] {
        let normalized = normalize(text)

        guard needsSplitting(normalized) else {
            let single = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !single.isEmpty else { return [] }
            return [TextChunk(text: single, startsParagraph: true, index: 0, total: 1)]
        }

        var pieces: [(text: String, startsParagraph: Bool)] = []
        for paragraph in paragraphs(in: normalized) {
            if weightedLength(paragraph) <= weightedLimit {
                pieces.append((paragraph, true))
            } else {
                var first = true
                for group in sentenceGroups(in: paragraph) {
                    pieces.append((group, first))
                    first = false
                }
            }
        }

        let total = pieces.count
        return pieces.enumerated().map { offset, piece in
            TextChunk(
                text: piece.text,
                startsParagraph: piece.startsParagraph,
                index: offset,
                total: total
            )
        }
    }

    /// Reassembles translated chunks: chunks of the same paragraph follow each
    /// other directly, paragraphs are separated by a blank line.
    public static func join(_ translations: [String], chunks: [TextChunk]) -> String {
        guard !translations.isEmpty else { return "" }
        if translations.count == 1 { return translations[0] }
        var capacity = 0
        for (index, t) in translations.enumerated() {
            capacity += t.utf8.count
            if index > 0, index < chunks.count, chunks[index].startsParagraph {
                capacity += 2
            }
        }
        var out = ""
        out.reserveCapacity(capacity)
        for (index, translation) in translations.enumerated() {
            if index > 0, index < chunks.count, chunks[index].startsParagraph {
                out += "\n\n"
            }
            out += translation
        }
        return out
    }

    /// Splits a single chunk into two non-empty halves for recovery when
    /// generation hits `finish_reason == "length"`. Prefers a sentence boundary
    /// near the middle, then whitespace/newline, then character midpoint.
    public static func splitInHalf(_ text: String) -> (String, String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 24 else { return nil }

        let targetOffset = trimmed.count / 2
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = trimmed
        var boundaries: [String.Index] = []
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            if range.lowerBound > trimmed.startIndex {
                boundaries.append(range.lowerBound)
            }
            return true
        }
        if let best = boundaries.min(by: { lhs, rhs in
            abs(trimmed.distance(from: trimmed.startIndex, to: lhs) - targetOffset)
                < abs(trimmed.distance(from: trimmed.startIndex, to: rhs) - targetOffset)
        }) {
            let left = String(trimmed[..<best]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(trimmed[best...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, !right.isEmpty {
                return (left, right)
            }
        }

        let mid = trimmed.index(trimmed.startIndex, offsetBy: targetOffset)
        if let space = trimmed[mid...].firstIndex(where: { $0.isWhitespace })
            ?? trimmed[..<mid].lastIndex(where: { $0.isWhitespace }) {
            let left = String(trimmed[..<space]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(trimmed[space...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty, !right.isEmpty {
                return (left, right)
            }
        }

        let left = String(trimmed[..<mid]).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = String(trimmed[mid...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !left.isEmpty, !right.isEmpty else { return nil }
        return (left, right)
    }

    // MARK: internals

    private static func normalize(_ text: String) -> String {
        guard text.utf8.contains(0x0D) else { return text }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Scans UTF-8 bytes directly, computing exact `weight(scalar)` with early
    /// exit once `total > limit`.
    private static func weightedLengthUTF8(_ buf: UnsafeBufferPointer<UInt8>, limit: Int) -> Int {
        var total = 0
        var i = 0
        let count = buf.count
        while i < count {
            let b0 = buf[i]
            if b0 < 0x80 {
                total += 1
                i += 1
            } else if b0 < 0xE0 {
                // 2-byte UTF-8 (U+0080..U+07FF): always weight 1
                total += 1
                i += 2
            } else if b0 < 0xF0 {
                // 3-byte UTF-8 (U+0800..U+FFFF)
                if b0 >= 0xE3, i + 2 < count {
                    let cp = (UInt32(b0 & 0x0F) << 12)
                        | (UInt32(buf[i + 1] & 0x3F) << 6)
                        | UInt32(buf[i + 2] & 0x3F)
                    total += weightValue(cp)
                } else {
                    total += 1
                }
                i += 3
            } else {
                // 4-byte UTF-8 (U+10000..U+10FFFF)
                if i + 3 < count {
                    let cp = (UInt32(b0 & 0x07) << 18)
                        | (UInt32(buf[i + 1] & 0x3F) << 12)
                        | (UInt32(buf[i + 2] & 0x3F) << 6)
                        | UInt32(buf[i + 3] & 0x3F)
                    total += (cp >= 0x20000 && cp <= 0x2FA1F) ? 2 : 1
                } else {
                    total += 1
                }
                i += 4
            }
            if total > limit { return total }
        }
        return total
    }

    @inline(__always)
    private static func weightValue(_ value: UInt32) -> Int {
        switch value {
        case 0x3000...0x303F,   // CJK punctuation
             0x3040...0x309F,   // hiragana
             0x30A0...0x30FF,   // katakana
             0x3400...0x4DBF,   // CJK extension A
             0x4E00...0x9FFF,   // CJK unified ideographs
             0xAC00...0xD7AF,   // hangul syllables
             0xF900...0xFAFF,   // CJK compatibility ideographs
             0x20000...0x2FA1F: // CJK extensions B and beyond
            return 2
        default:
            return 1
        }
    }

    @inline(__always)
    private static func weight(_ scalar: Unicode.Scalar) -> Int {
        weightValue(scalar.value)
    }

    /// Paragraphs are separated by a blank line. The original line breaks
    /// inside a paragraph are kept.
    private static func paragraphs(in text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy({ $0.isWhitespace }) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current.removeAll(keepingCapacity: true)
            } else {
                if !current.isEmpty { current.append("\n") }
                current.append(contentsOf: line)
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { result.append(trimmed) }
        return result
    }

    /// Groups whole sentences up to the limit.
    ///
    /// A sentence's slice runs from its own start to the next sentence's start,
    /// so the whitespace that separates them belongs to the earlier slice. A
    /// group is then a plain substring of the paragraph, which keeps the text
    /// byte-for-byte intact. A single sentence over the limit is cut at the
    /// limit instead.
    private static func sentenceGroups(in paragraph: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = paragraph

        var starts: [String.Index] = []
        tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
            starts.append(range.lowerBound)
            return true
        }
        guard !starts.isEmpty else { return hardSplit(paragraph) }

        var sentences: [Range<String.Index>] = []
        sentences.reserveCapacity(starts.count)
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1] : paragraph.endIndex
            guard start < end else { continue }
            if paragraph[start..<end].allSatisfy({ $0.isWhitespace || $0.isNewline }) {
                continue
            }
            sentences.append(start..<end)
        }
        guard !sentences.isEmpty else {
            return hardSplit(paragraph[...])
                .map { trim(String(paragraph[$0])) }
                .filter { !$0.isEmpty }
        }

        // Accumulate group weights incrementally in O(1) per sentence instead
        // of copying and re-measuring the entire group on every sentence.
        var groups: [Range<String.Index>] = []
        var currentGroupWeight = 0
        for sentence in sentences {
            let sentenceWeight = weightedLength(paragraph[sentence])
            if sentenceWeight > weightedLimit {
                groups.append(contentsOf: hardSplit(paragraph[sentence]))
                currentGroupWeight = groups.last.map { weightedLength(paragraph[$0]) } ?? 0
                continue
            }
            if let last = groups.last, last.upperBound == sentence.lowerBound,
               currentGroupWeight + sentenceWeight <= weightedLimit {
                groups[groups.count - 1] = last.lowerBound..<sentence.upperBound
                currentGroupWeight += sentenceWeight
                continue
            }
            groups.append(sentence)
            currentGroupWeight = sentenceWeight
        }

        // Groups are contiguous slices of the paragraph, so no whitespace is
        // lost between them; the paragraph's own ends were trimmed earlier.
        var out: [String] = []
        out.reserveCapacity(groups.count)
        for range in groups {
            let slice = paragraph[range]
            if !slice.allSatisfy({ $0.isWhitespace || $0.isNewline }) {
                out.append(String(slice))
            }
        }
        return out
    }

    /// Last resort: cut at the weighted limit. The ranges keep the original
    /// indices, so the caller can place the pieces back into the paragraph.
    private static func hardSplit(_ text: Substring) -> [Range<String.Index>] {
        var pieces: [Range<String.Index>] = []
        var start = text.startIndex
        var currentWeight = 0
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            var characterWeight = 0
            for scalar in character.unicodeScalars {
                characterWeight += weight(scalar)
            }
            if currentWeight + characterWeight > weightedLimit, start < index {
                pieces.append(start..<index)
                start = index
                currentWeight = 0
            }
            currentWeight += characterWeight
            index = text.index(after: index)
        }
        if start < text.endIndex { pieces.append(start..<text.endIndex) }
        return pieces
    }

    private static func hardSplit(_ text: String) -> [String] {
        hardSplit(text[...])
            .map { trim(String(text[$0])) }
            .filter { !$0.isEmpty }
    }

    private static func trim(_ piece: String) -> String {
        piece.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
