import Foundation

/// Removes the special tokens the model can leave at the end of a translation.
public enum TranslationCleanup {
    public static let trailingTokens = ["<|plamo:tag|>", "<|plamo:bos|>"]
    private static let trailingTokenBytes: [[UInt8]] = trailingTokens.map { Array($0.utf8) }

    /// Strips trailing `<|plamo:tag|>` / `<|plamo:bos|>` tokens (and the
    /// whitespace they were sitting behind) until the text is stable.
    public static func clean(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        // O(1) fast path: if the final byte is neither '>' (end of a special
        // token) nor whitespace (ASCII <= 0x20 or non-ASCII), nothing can strip.
        let utf8 = text.utf8
        if let lastByte = utf8.last, lastByte > 0x20 && lastByte < 0x80 && lastByte != 0x3E {
            return text
        }

        var end = text.endIndex
        var changed = true
        while changed {
            changed = false
            // Trim trailing whitespace
            while end > text.startIndex {
                let prev = text.index(before: end)
                if text[prev].isWhitespace {
                    end = prev
                    changed = true
                } else {
                    break
                }
            }
            // Check for trailing special tokens on UTF-8 bytes
            if end > text.startIndex, utf8[utf8.index(before: end)] == 0x3E {
                for tokenBytes in trailingTokenBytes {
                    if let newEnd = stripUTF8Suffix(utf8, end: end, suffix: tokenBytes) {
                        end = newEnd
                        changed = true
                    }
                }
            }
        }
        return end == text.endIndex ? text : String(text[..<end])
    }

    @inline(__always)
    private static func stripUTF8Suffix(
        _ utf8: String.UTF8View,
        end: String.Index,
        suffix: [UInt8]
    ) -> String.Index? {
        let len = suffix.count
        guard let start = utf8.index(end, offsetBy: -len, limitedBy: utf8.startIndex) else {
            return nil
        }
        var idx = start
        for byte in suffix {
            if utf8[idx] != byte { return nil }
            idx = utf8.index(after: idx)
        }
        return start
    }
}
