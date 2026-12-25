import Foundation

/// Incremental reader for the `text/event-stream` body of
/// `POST /v1/completions`.
///
/// Bytes are buffered until a `\n` arrives, so a line that is split across
/// chunks (including a multi-byte UTF-8 character cut in half) is decoded only
/// once it is complete.
public struct SSEParser: Sendable {
    public enum Event: Equatable, Sendable {
        /// A `data:` payload, already trimmed. Never `[DONE]`.
        case data(String)
        /// `data: [DONE]`
        case done
    }

    private var buffer: [UInt8] = []
    /// The last non-null `choices[0].finish_reason` observed in streamed
    /// completion chunks (for example `"stop"` or `"length"`).
    public private(set) var finishReason: String?

    public init() {}

    /// Feeds raw bytes and returns every event completed by this chunk. A line
    /// is only emitted once its terminating newline has been fed, so callers
    /// must pass the newline along with the rest of the line.
    public mutating func feed(_ bytes: [UInt8]) -> [Event] {
        guard !bytes.isEmpty else { return [] }
        return bytes.withUnsafeBufferPointer { feedBuffer($0) }
    }

    /// Feeds a `Data` chunk without intermediate array copies.
    public mutating func feed(_ data: Data) -> [Event] {
        guard !data.isEmpty else { return [] }
        return data.withUnsafeBytes { raw in
            feedBuffer(raw.bindMemory(to: UInt8.self))
        }
    }

    /// Feeds text (convenience for tests and non-byte sources).
    public mutating func feed(_ chunk: String) -> [Event] {
        guard !chunk.isEmpty else { return [] }
        var copy = chunk
        return copy.withUTF8 { feedBuffer($0) }
    }

    /// Streams parsed `choices[0].text` pieces directly from a `Data` chunk,
    /// avoiding intermediate JSON payload `String` allocations. Returns `true`
    /// once `data: [DONE]` has been observed.
    public mutating func feedTextChunks(_ data: Data, onText: (String) -> Void) -> Bool {
        guard !data.isEmpty else { return false }
        return data.withUnsafeBytes { raw in
            feedTextBuffer(raw.bindMemory(to: UInt8.self), onText: onText)
        }
    }

    /// Flushes a final line without a trailing newline directly to `onText`.
    /// Returns `true` if the final line was `data: [DONE]`.
    public mutating func finishTextChunks(onText: (String) -> Void) -> Bool {
        guard !buffer.isEmpty else { return false }
        var reason: String?
        let isDone = buffer.withUnsafeBufferPointer { ptr in
            Self.processTextLine(ptr, start: 0, end: ptr.count, finishReason: &reason, onText: onText)
        }
        if let reason { finishReason = reason }
        buffer.removeAll(keepingCapacity: true)
        return isDone
    }

    /// Flushes a final line that arrived without a trailing newline.
    public mutating func finish() -> [Event] {
        guard !buffer.isEmpty else { return [] }
        let event = buffer.withUnsafeBufferPointer { ptr in
            Self.parseLine(ptr, start: 0, end: ptr.count)
        }
        buffer.removeAll(keepingCapacity: true)
        return event.map { [$0] } ?? []
    }

    /// Parses one already split line. Returns nil for comments, blank lines and
    /// every field other than `data`.
    public static func parse(line bytes: [UInt8]) -> Event? {
        bytes.withUnsafeBufferPointer { ptr in
            parseLine(ptr, start: 0, end: ptr.count)
        }
    }

    /// Pulls `choices[0].text` out of one `data:` payload.
    public static func text(fromJSON payload: String) -> String? {
        var copy = payload
        return copy.withUTF8 { ptr in
            extractChoiceText(ptr, start: 0, end: ptr.count)
        }
    }

    // MARK: - Fast byte-level scanning

    private mutating func feedBuffer(_ incoming: UnsafeBufferPointer<UInt8>) -> [Event] {
        var events: [Event] = []
        if buffer.isEmpty {
            // Fast path: scan incoming bytes directly; only copy a trailing partial line.
            var start = 0
            let count = incoming.count
            while start < count {
                if let nl = Self.findNewline(in: incoming, from: start, end: count) {
                    if let event = Self.parseLine(incoming, start: start, end: nl) {
                        events.append(event)
                    }
                    start = nl + 1
                } else {
                    buffer.append(contentsOf: incoming[start..<count])
                    break
                }
            }
            return events
        }

        buffer.append(contentsOf: incoming)
        var readOffset = 0
        let count = buffer.count
        buffer.withUnsafeBufferPointer { ptr in
            while readOffset < count {
                guard let nl = Self.findNewline(in: ptr, from: readOffset, end: count) else { break }
                if let event = Self.parseLine(ptr, start: readOffset, end: nl) {
                    events.append(event)
                }
                readOffset = nl + 1
            }
        }
        if readOffset == count {
            buffer.removeAll(keepingCapacity: true)
        } else if readOffset > 0 {
            buffer.removeFirst(readOffset)
        }
        return events
    }

    private mutating func feedTextBuffer(
        _ incoming: UnsafeBufferPointer<UInt8>,
        onText: (String) -> Void
    ) -> Bool {
        if buffer.isEmpty {
            var start = 0
            let count = incoming.count
            while start < count {
                if let nl = Self.findNewline(in: incoming, from: start, end: count) {
                    var reason: String?
                    let done = Self.processTextLine(incoming, start: start, end: nl, finishReason: &reason, onText: onText)
                    if let reason { finishReason = reason }
                    if done {
                        return true
                    }
                    start = nl + 1
                } else {
                    buffer.append(contentsOf: incoming[start..<count])
                    break
                }
            }
            return false
        }

        buffer.append(contentsOf: incoming)
        var readOffset = 0
        let count = buffer.count
        var sawDone = false
        var observedReason: String?
        buffer.withUnsafeBufferPointer { ptr in
            while readOffset < count {
                guard let nl = Self.findNewline(in: ptr, from: readOffset, end: count) else { break }
                if Self.processTextLine(ptr, start: readOffset, end: nl, finishReason: &observedReason, onText: onText) {
                    sawDone = true
                    readOffset = nl + 1
                    break
                }
                readOffset = nl + 1
            }
        }
        if let observedReason { finishReason = observedReason }
        if sawDone || readOffset == count {
            buffer.removeAll(keepingCapacity: true)
        } else if readOffset > 0 {
            buffer.removeFirst(readOffset)
        }
        return sawDone
    }

    @inline(__always)
    private static func findNewline(in ptr: UnsafeBufferPointer<UInt8>, from start: Int, end: Int) -> Int? {
        guard start < end, let base = ptr.baseAddress else { return nil }
        if let found = memchr(base.advanced(by: start), 0x0A, end - start) {
            return UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - base
        }
        return nil
    }

    /// Trims `data:` prefix and whitespace on raw UTF-8 bytes. Returns `nil` for
    /// non-data or empty lines, `.done` for `[DONE]`, or the payload byte range.
    private enum ParsedPayload {
        case none
        case done
        case slice(start: Int, end: Int, needsUnicodeTrim: Bool)
    }

    @inline(__always)
    private static func parsePayloadRange(
        _ ptr: UnsafeBufferPointer<UInt8>,
        start: Int,
        end rawEnd: Int
    ) -> ParsedPayload {
        var end = rawEnd
        if end > start, ptr[end - 1] == 0x0D { // '\r'
            end -= 1
        }
        // Must start with "data:" (5 bytes: 0x64 0x61 0x74 0x61 0x3A)
        guard end - start >= 5,
              ptr[start] == 0x64,
              ptr[start + 1] == 0x61,
              ptr[start + 2] == 0x74,
              ptr[start + 3] == 0x61,
              ptr[start + 4] == 0x3A else {
            return .none
        }

        var lo = start + 5
        var hi = end
        while lo < hi, ptr[lo] == 0x20 || ptr[lo] == 0x09 { lo += 1 }
        while hi > lo, ptr[hi - 1] == 0x20 || ptr[hi - 1] == 0x09 { hi -= 1 }
        guard lo < hi else { return .none }

        // Check for "[DONE]" (6 bytes: 0x5B 0x44 0x4F 0x4E 0x45 0x5D)
        if hi - lo == 6,
           ptr[lo] == 0x5B,
           ptr[lo + 1] == 0x44,
           ptr[lo + 2] == 0x4F,
           ptr[lo + 3] == 0x4E,
           ptr[lo + 4] == 0x45,
           ptr[lo + 5] == 0x5D {
            return .done
        }

        let needsUnicodeTrim = ptr[lo] >= 0x80 || ptr[hi - 1] >= 0x80
        return .slice(start: lo, end: hi, needsUnicodeTrim: needsUnicodeTrim)
    }

    private static func parseLine(
        _ ptr: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Event? {
        switch parsePayloadRange(ptr, start: start, end: end) {
        case .none:
            return nil
        case .done:
            return .done
        case .slice(let lo, let hi, let needsUnicodeTrim):
            var payload = String(decoding: ptr[lo..<hi], as: UTF8.self)
            if needsUnicodeTrim {
                payload = payload.trimmingCharacters(in: .whitespaces)
                if payload.isEmpty { return nil }
                if payload == "[DONE]" { return .done }
            }
            return .data(payload)
        }
    }

    private static func processTextLine(
        _ ptr: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        finishReason: inout String?,
        onText: (String) -> Void
    ) -> Bool {
        switch parsePayloadRange(ptr, start: start, end: end) {
        case .none:
            return false
        case .done:
            return true
        case .slice(let lo, let hi, _):
            let extracted = extractChoiceFields(ptr, start: lo, end: hi)
            if let reason = extracted.finishReason, !reason.isEmpty {
                finishReason = reason
            }
            if let text = extracted.text, !text.isEmpty {
                onText(text)
            }
            return false
        }
    }

    /// Fast UTF-8 byte scanner for `choices[0].text` and `choices[0].finish_reason`
    /// in OpenAI/llama-server completion JSON chunks, falling back to
    /// `JSONSerialization` for `\uXXXX` escapes or non-standard layouts.
    private static func extractChoiceFields(
        _ ptr: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> (text: String?, finishReason: String?) {
        if let fast = fastExtractChoiceFields(ptr, start: start, end: end) {
            return fast
        }
        guard let base = ptr.baseAddress, end > start else { return (nil, nil) }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: start)),
                        count: end - start,
                        deallocator: .none)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first
        else { return (nil, nil) }
        return (first["text"] as? String, first["finish_reason"] as? String)
    }

    private static func extractChoiceText(
        _ ptr: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> String? {
        extractChoiceFields(ptr, start: start, end: end).text
    }

    /// Returns `nil` when the JSON requires full `JSONSerialization` decoding
    /// (e.g., `\uXXXX` escapes or malformed structure).
    private static func fastExtractChoiceFields(
        _ ptr: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> (text: String?, finishReason: String?)? {
        var i = start
        @inline(__always) func skipWS() {
            while i < end {
                let b = ptr[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }
        skipWS()
        guard i < end, ptr[i] == 0x7B else { return nil } // '{'
        i += 1

        // Find top-level "choices" key
        var foundChoices = false
        while i < end {
            skipWS()
            guard i < end else { return nil }
            if ptr[i] == 0x7D { return nil } // '}'
            guard ptr[i] == 0x22 else { return nil } // '"'
            let keyStart = i + 1
            guard let keyEnd = scanSimpleStringEnd(ptr, from: keyStart, end: end) else { return nil }
            i = keyEnd + 1
            skipWS()
            guard i < end, ptr[i] == 0x3A else { return nil } // ':'
            i += 1
            skipWS()

            // Compare key against "choices" (7 bytes)
            if keyEnd - keyStart == 7,
               ptr[keyStart] == 0x63, ptr[keyStart + 1] == 0x68, ptr[keyStart + 2] == 0x6F,
               ptr[keyStart + 3] == 0x69, ptr[keyStart + 4] == 0x63, ptr[keyStart + 5] == 0x65,
               ptr[keyStart + 6] == 0x73 {
                foundChoices = true
                break
            }
            // Skip value of other top-level key
            guard skipJSONValue(ptr, index: &i, end: end) else { return nil }
            skipWS()
            if i < end, ptr[i] == 0x2C { i += 1 } // ','
        }

        guard foundChoices, i < end, ptr[i] == 0x5B else { return nil } // '['
        i += 1
        skipWS()
        guard i < end, ptr[i] == 0x7B else { return nil } // '{' (first choice object)
        i += 1

        var foundText: String?
        var foundFinishReason: String?

        // Scan keys inside choices[0] for "text" and "finish_reason"
        while i < end {
            skipWS()
            guard i < end else { return nil }
            if ptr[i] == 0x7D { return (foundText, foundFinishReason) } // '}'
            guard ptr[i] == 0x22 else { return nil } // '"'
            let keyStart = i + 1
            guard let keyEnd = scanSimpleStringEnd(ptr, from: keyStart, end: end) else { return nil }
            i = keyEnd + 1
            skipWS()
            guard i < end, ptr[i] == 0x3A else { return nil } // ':'
            i += 1
            skipWS()

            let keyLen = keyEnd - keyStart
            if keyLen == 4,
               ptr[keyStart] == 0x74, ptr[keyStart + 1] == 0x65,
               ptr[keyStart + 2] == 0x78, ptr[keyStart + 3] == 0x74 {
                // "text"
                guard i < end else { return nil }
                if ptr[i] == 0x22 {
                    guard let decoded = decodeJSONString(ptr, openQuote: i, end: end) else { return nil }
                    foundText = decoded
                    guard skipJSONValue(ptr, index: &i, end: end) else { return nil }
                } else {
                    guard skipJSONValue(ptr, index: &i, end: end) else { return nil }
                }
            } else if keyLen == 13,
                      ptr[keyStart] == 0x66, ptr[keyStart + 1] == 0x69, ptr[keyStart + 2] == 0x6E,
                      ptr[keyStart + 3] == 0x69, ptr[keyStart + 4] == 0x73, ptr[keyStart + 5] == 0x68,
                      ptr[keyStart + 6] == 0x5F, ptr[keyStart + 7] == 0x72, ptr[keyStart + 8] == 0x65,
                      ptr[keyStart + 9] == 0x61, ptr[keyStart + 10] == 0x73, ptr[keyStart + 11] == 0x6F,
                      ptr[keyStart + 12] == 0x6E {
                // "finish_reason"
                guard i < end else { return nil }
                if ptr[i] == 0x22 {
                    guard let decoded = decodeJSONString(ptr, openQuote: i, end: end) else { return nil }
                    foundFinishReason = decoded
                    guard skipJSONValue(ptr, index: &i, end: end) else { return nil }
                } else {
                    guard skipJSONValue(ptr, index: &i, end: end) else { return nil }
                }
            } else {
                guard skipJSONValue(ptr, index: &i, end: end) else { return nil }
            }
            skipWS()
            if i < end, ptr[i] == 0x2C { i += 1 } // ','
        }
        return nil
    }

    /// Scans a JSON string without escapes (used for keys). Returns index of closing `"`.
    @inline(__always)
    private static func scanSimpleStringEnd(
        _ ptr: UnsafeBufferPointer<UInt8>,
        from start: Int,
        end: Int
    ) -> Int? {
        var i = start
        while i < end {
            let b = ptr[i]
            if b == 0x22 { return i } // '"'
            if b == 0x5C { return nil } // '\\' -> fallback
            i += 1
        }
        return nil
    }

    /// Decodes a JSON string value starting at `openQuote`. Returns `nil` on
    /// `\uXXXX` escapes or malformed input so the caller falls back to `JSONSerialization`.
    private static func decodeJSONString(
        _ ptr: UnsafeBufferPointer<UInt8>,
        openQuote: Int,
        end: Int
    ) -> String? {
        let contentStart = openQuote + 1
        var i = contentStart
        var hasEscape = false
        while i < end {
            let b = ptr[i]
            if b == 0x22 { // '"'
                if !hasEscape {
                    return String(decoding: ptr[contentStart..<i], as: UTF8.self)
                }
                break
            }
            if b == 0x5C { // '\\'
                hasEscape = true
                i += 1
                guard i < end else { return nil }
                if ptr[i] == 0x75 { return nil } // '\u' -> fallback to JSONSerialization
            } else if b < 0x20 {
                return nil
            }
            i += 1
        }
        guard i < end, ptr[i] == 0x22 else { return nil }

        var decoded: [UInt8] = []
        decoded.reserveCapacity(i - contentStart)
        var j = contentStart
        while j < i {
            let b = ptr[j]
            if b == 0x5C {
                j += 1
                guard j < i else { return nil }
                switch ptr[j] {
                case 0x22: decoded.append(0x22) // \"
                case 0x5C: decoded.append(0x5C) // \\
                case 0x2F: decoded.append(0x2F) // \/
                case 0x62: decoded.append(0x08) // \b
                case 0x66: decoded.append(0x0C) // \f
                case 0x6E: decoded.append(0x0A) // \n
                case 0x72: decoded.append(0x0D) // \r
                case 0x74: decoded.append(0x09) // \t
                default: return nil
                }
            } else {
                decoded.append(b)
            }
            j += 1
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    /// Skips a single JSON value (string, number, bool, null, object, or array).
    private static func skipJSONValue(
        _ ptr: UnsafeBufferPointer<UInt8>,
        index i: inout Int,
        end: Int
    ) -> Bool {
        guard i < end else { return false }
        switch ptr[i] {
        case 0x22: // string
            i += 1
            while i < end {
                let b = ptr[i]
                if b == 0x22 { i += 1; return true }
                if b == 0x5C { i += 2; continue }
                i += 1
            }
            return false
        case 0x7B, 0x5B: // object or array
            var depth = 0
            while i < end {
                let b = ptr[i]
                if b == 0x22 {
                    i += 1
                    while i < end {
                        let sb = ptr[i]
                        if sb == 0x22 { i += 1; break }
                        if sb == 0x5C { i += 2; continue }
                        i += 1
                    }
                    continue
                }
                if b == 0x7B || b == 0x5B { depth += 1 }
                else if b == 0x7D || b == 0x5D {
                    depth -= 1
                    if depth == 0 { i += 1; return true }
                }
                i += 1
            }
            return false
        default: // number, true, false, null
            while i < end {
                let b = ptr[i]
                if b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    return true
                }
                i += 1
            }
            return true
        }
    }
}
