import Foundation

/// One glossary entry: the source term and the translation that must be used.
public struct GlossaryPair: Sendable, Equatable {
    public let source: String
    public let target: String

    public init(source: String, target: String) {
        self.source = source
        self.target = target
    }
}

/// One already translated source/translation pair, used as translation history.
public struct HistoryPair: Sendable, Equatable {
    public let source: String
    public let target: String

    public init(source: String, target: String) {
        self.source = source
        self.target = target
    }
}

/// Japanese output style. Only meaningful when the target language is `ja`.
public enum TranslationForm: String, Sendable, CaseIterable {
    case plain
    case polite
}

/// Builds PLaMo's PFML3 prompt by hand (SPEC 7.2).
///
/// The layout follows the model card exactly:
/// `dataset` → [`context`] → history `input`/`output` pairs →
/// [`glossary`] → current `input` → `output`.
public enum PFML3 {
    /// `<|plamo:bos|>` is deliberately absent: the server adds it.
    public static let dataset = "<|plamo:tag|>dataset<|plamo:msg|>translation"

    /// The maximum number of history pairs the prompt will carry.
    public static let historyLimit = 2

    private static let plamoPrefixBytes: [UInt8] = Array("<|plamo:".utf8)

    /// Strips any `<|plamo:` prefix so source text can never inject a special token.
    public static func sanitize(_ text: String) -> String {
        guard containsPlamoPrefix(text) else { return text }
        return text.replacingOccurrences(of: "<|plamo:", with: "")
    }

    @inline(__always)
    private static func containsPlamoPrefix(_ text: String) -> Bool {
        let needle = plamoPrefixBytes
        let needleCount = needle.count
        guard text.utf8.count >= needleCount else { return false }
        let fast = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            let limit = buf.count - needleCount
            var i = 0
            while i <= limit {
                guard let found = memchr(base.advanced(by: i), Int32(0x3C), limit - i + 1) else {
                    return false
                }
                let pos = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - base
                if buf[pos + 1] == 0x7C &&
                   buf[pos + 2] == 0x70 &&
                   buf[pos + 3] == 0x6C &&
                   buf[pos + 4] == 0x61 &&
                   buf[pos + 5] == 0x6D &&
                   buf[pos + 6] == 0x6F &&
                   buf[pos + 7] == 0x3A {
                    return true
                }
                i = pos + 1
            }
            return false
        }
        if let fast { return fast }
        return text.contains("<|plamo:")
    }

    public static func prompt(
        source: String,
        sourceLanguage: String? = nil,
        targetLanguage: String,
        form: TranslationForm? = nil,
        context: String? = nil,
        history: [HistoryPair] = [],
        glossary: [GlossaryPair] = []
    ) -> String {
        var capacity = dataset.utf8.count + source.utf8.count + 128
        if let context { capacity += context.utf8.count + 36 }
        let recentHistory = history.suffix(historyLimit)
        for pair in recentHistory {
            capacity += pair.source.utf8.count + pair.target.utf8.count + 96
        }
        if !glossary.isEmpty {
            capacity += 24
            for pair in glossary {
                capacity += pair.source.utf8.count + pair.target.utf8.count + 32
            }
        }

        var out = ""
        out.reserveCapacity(capacity)
        out += dataset

        if let context, !context.isEmpty {
            out += "<|plamo:tag|>context<|plamo:msg|>"
            out += sanitize(context)
        }

        for pair in recentHistory {
            appendInputElement(to: &out, language: sourceLanguage, body: pair.source)
            appendOutputElement(to: &out, language: targetLanguage, form: nil, body: pair.target)
        }

        if !glossary.isEmpty {
            out += "<|plamo:tag|>glossary"
            for pair in glossary {
                out += "<|plamo:index|>"
                out += sanitize(pair.source)
                out += "<|plamo:item|>"
                out += sanitize(pair.target)
            }
        }

        appendInputElement(to: &out, language: sourceLanguage, body: source)
        appendOutputElement(to: &out, language: targetLanguage, form: form, body: "")
        return out
    }

    private static func appendInputElement(to out: inout String, language: String?, body: String) {
        out += "<|plamo:tag|>input"
        if let language, !language.isEmpty {
            out += "<|plamo:key|>lang<|plamo:val|>"
            out += language
        }
        out += "<|plamo:msg|>"
        if !body.isEmpty {
            out += sanitize(body)
        }
    }

    private static func appendOutputElement(
        to out: inout String,
        language: String,
        form: TranslationForm?,
        body: String
    ) {
        out += "<|plamo:tag|>output<|plamo:key|>lang<|plamo:val|>"
        out += language
        // `form` only applies to Japanese output (model card: only with target_lang="ja").
        if let form, language == "ja" {
            out += "<|plamo:key|>form<|plamo:val|>"
            out += form.rawValue
        }
        out += "<|plamo:msg|>"
        if !body.isEmpty {
            out += sanitize(body)
        }
    }
}
