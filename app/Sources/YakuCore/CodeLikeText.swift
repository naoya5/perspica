import Foundation

/// Tells source code, identifiers and stray symbols apart from prose, so the
/// screen overlay leaves them as they are (SPEC 9 の訳).
///
/// Measured on a documentation page: code lines such as
/// `model=os.getenv("OPENROUTER_MODEL"),` were read as Dutch, sent through the
/// model and came back as the same code in a different font, which looked like
/// broken English over the original.
public enum CodeLikeText {
    /// Share of code symbols among the non-space characters above which a line
    /// is treated as code even without a call or an assignment.
    public static let symbolRatio = 0.25
    /// The lower share that is enough when the text also contains a call.
    public static let callSymbolRatio = 0.1

    private static let assignment = try! NSRegularExpression(
        pattern: #"^[A-Za-z_][\w.\[\]]*\s*[:+\-*/]?=\s*\S"#
    )
    private static let call = try! NSRegularExpression(pattern: #"[A-Za-z_][\w.]*\("#)
    private static let identifierToken = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9_.\-/:]+$"#
    )

    @inline(__always)
    private static func isCodeSymbol(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3D, // =
             0x28, // (
             0x29, // )
             0x7B, // {
             0x7D, // }
             0x5B, // [
             0x5D, // ]
             0x3B, // ;
             0x3C, // <
             0x3E, // >
             0x22, // "
             0x60, // `
             0x5F, // _
             0x5C, // \
             0x7C, // |
             0x23, // #
             0x24, // $
             0x40, // @
             0x2A, // *
             0x26, // &
             0x5E, // ^
             0x7E: // ~
            return true
        default:
            return false
        }
    }

    public static func isCodeLike(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        // Single pass over scalars: detect alphabetic, CJK, whitespace, visible,
        // and code symbol counts without allocating intermediate Strings.
        var hasAlphabetic = false
        var hasWhitespace = false
        var hasUnderscore = false
        var visibleCount = 0
        var symbolCount = 0

        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            // Prose in Japanese or Chinese is never treated as code.
            if v >= 0x3040 && v <= 0x9FFF { return false }
            if !hasAlphabetic && scalar.properties.isAlphabetic {
                hasAlphabetic = true
            }
            if scalar.properties.isWhitespace {
                hasWhitespace = true
            } else {
                visibleCount += 1
                if v < 0x80 && isCodeSymbol(scalar) {
                    symbolCount += 1
                    if v == 0x5F { hasUnderscore = true }
                }
            }
        }

        // Nothing to translate: brackets, commas and numbers only.
        guard hasAlphabetic else { return true }

        let ratio = Double(symbolCount) / Double(max(visibleCount, 1))
        if ratio >= symbolRatio { return true }

        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if assignment.firstMatch(in: trimmed, range: range) != nil { return true }

        if ratio >= callSymbolRatio, call.firstMatch(in: trimmed, range: range) != nil { return true }

        if !hasWhitespace,
           (hasUnderscore || trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")),
           identifierToken.firstMatch(in: trimmed, range: range) != nil {
            return true
        }
        return false
    }

    /// True when a translation only repeats the source (spacing and full-width
    /// punctuation aside), so drawing it would change nothing but the font.
    public static func isUnchanged(source: String, translation: String) -> Bool {
        if source == translation { return true }
        return normalized(source) == normalized(translation)
    }

    private static func normalized(_ text: String) -> String {
        let folded = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        var out = ""
        out.reserveCapacity(folded.utf8.count)
        for ch in folded where !ch.isWhitespace && !"、。､｡,.".contains(ch) {
            out.append(ch)
        }
        return out.lowercased()
    }
}
