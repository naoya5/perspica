import CryptoKit
import Foundation

/// The cache key from SPEC 5.3: source, context, glossary, languages, form and
/// model. Every field is length-prefixed so two different inputs cannot
/// produce the same canonical string by shifting a separator.
public enum CacheKey {
    public static let version = "v1"
    public static let chunkVersion = "chunk-v1"

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let versionHeader: [UInt8] = Array("v1\n".utf8)
    private static let chunkVersionHeader: [UInt8] = Array("chunk-v1\n".utf8)

    private static let sourcePrefix: [UInt8] = Array("source:".utf8)
    private static let contextPrefix: [UInt8] = Array("context:".utf8)
    private static let sourceLangPrefix: [UInt8] = Array("sourceLanguage:".utf8)
    private static let targetLangPrefix: [UInt8] = Array("targetLanguage:".utf8)
    private static let formPrefix: [UInt8] = Array("form:".utf8)
    private static let modelPrefix: [UInt8] = Array("model:".utf8)
    private static let historyPrefix: [UInt8] = Array("history".utf8)
    private static let historySourceSuffix: [UInt8] = Array(".source:".utf8)
    private static let historyTargetSuffix: [UInt8] = Array(".target:".utf8)
    private static let glossaryPrefix: [UInt8] = Array("glossary".utf8)
    private static let glossarySourceSuffix: [UInt8] = Array(".source:".utf8)
    private static let glossaryTargetSuffix: [UInt8] = Array(".target:".utf8)

    public static func key(
        source: String,
        context: String?,
        glossary: [GlossaryPair],
        sourceLanguage: String?,
        targetLanguage: String,
        form: TranslationForm?,
        model: String
    ) -> String {
        var capacity = 128 + source.utf8.count + (context?.utf8.count ?? 0) + model.utf8.count
        for pair in glossary {
            capacity += 24 + pair.source.utf8.count + pair.target.utf8.count
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(capacity)
        bytes.append(contentsOf: versionHeader)

        @inline(__always)
        func appendInt(_ value: Int) {
            var n = value
            if n == 0 {
                bytes.append(0x30)
                return
            }
            var digits = (UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                          UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                          UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                          UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
            var pos = 20
            withUnsafeMutableBytes(of: &digits) { raw in
                let buf = raw.bindMemory(to: UInt8.self)
                while n > 0 {
                    pos -= 1
                    buf[pos] = 0x30 &+ UInt8(n % 10)
                    n /= 10
                }
                bytes.append(contentsOf: buf[pos..<20])
            }
        }

        @inline(__always)
        func add(_ prefix: [UInt8], _ value: String) {
            bytes.append(contentsOf: prefix)
            appendInt(value.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: value.utf8)
            bytes.append(0x0A)
        }

        add(sourcePrefix, source)
        add(contextPrefix, context ?? "")
        add(sourceLangPrefix, sourceLanguage ?? "")
        add(targetLangPrefix, targetLanguage)
        add(formPrefix, form?.rawValue ?? "")
        add(modelPrefix, model)

        for (index, pair) in glossary.enumerated() {
            bytes.append(contentsOf: glossaryPrefix)
            appendInt(index)
            bytes.append(contentsOf: glossarySourceSuffix)
            appendInt(pair.source.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: pair.source.utf8)
            bytes.append(0x0A)

            bytes.append(contentsOf: glossaryPrefix)
            appendInt(index)
            bytes.append(contentsOf: glossaryTargetSuffix)
            appendInt(pair.target.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: pair.target.utf8)
            bytes.append(0x0A)
        }

        let digest = SHA256.hash(data: bytes)
        return String(unsafeUninitializedCapacity: 64) { buffer in
            var i = 0
            for byte in digest {
                buffer[i] = hexDigits[Int(byte >> 4)]
                buffer[i + 1] = hexDigits[Int(byte & 0x0F)]
                i += 2
            }
            return 64
        }
    }

    /// Cache key for a single chunk within a multi-chunk translation.
    /// Includes the preceding `history` pairs (up to `PFML3.historyLimit`) so a
    /// cached chunk is only reused when the exact PFML3 prompt inputs match,
    /// while automatically resuming cache reuse downstream once the history
    /// window re-converges after an in-place edit.
    public static func chunkKey(
        source: String,
        context: String?,
        history: [HistoryPair],
        glossary: [GlossaryPair],
        sourceLanguage: String?,
        targetLanguage: String,
        form: TranslationForm?,
        model: String
    ) -> String {
        let effectiveHistory = Array(history.suffix(PFML3.historyLimit))
        var capacity = 160 + source.utf8.count + (context?.utf8.count ?? 0) + model.utf8.count
        for pair in effectiveHistory {
            capacity += 24 + pair.source.utf8.count + pair.target.utf8.count
        }
        for pair in glossary {
            capacity += 24 + pair.source.utf8.count + pair.target.utf8.count
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(capacity)
        bytes.append(contentsOf: chunkVersionHeader)

        @inline(__always)
        func appendInt(_ value: Int) {
            var n = value
            if n == 0 {
                bytes.append(0x30)
                return
            }
            var digits = (UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                          UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                          UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                          UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0))
            var pos = 20
            withUnsafeMutableBytes(of: &digits) { raw in
                let buf = raw.bindMemory(to: UInt8.self)
                while n > 0 {
                    pos -= 1
                    buf[pos] = 0x30 &+ UInt8(n % 10)
                    n /= 10
                }
                bytes.append(contentsOf: buf[pos..<20])
            }
        }

        @inline(__always)
        func add(_ prefix: [UInt8], _ value: String) {
            bytes.append(contentsOf: prefix)
            appendInt(value.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: value.utf8)
            bytes.append(0x0A)
        }

        add(sourcePrefix, source)
        add(contextPrefix, context ?? "")
        add(sourceLangPrefix, sourceLanguage ?? "")
        add(targetLangPrefix, targetLanguage)
        add(formPrefix, form?.rawValue ?? "")
        add(modelPrefix, model)

        for (index, pair) in effectiveHistory.enumerated() {
            bytes.append(contentsOf: historyPrefix)
            appendInt(index)
            bytes.append(contentsOf: historySourceSuffix)
            appendInt(pair.source.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: pair.source.utf8)
            bytes.append(0x0A)

            bytes.append(contentsOf: historyPrefix)
            appendInt(index)
            bytes.append(contentsOf: historyTargetSuffix)
            appendInt(pair.target.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: pair.target.utf8)
            bytes.append(0x0A)
        }

        for (index, pair) in glossary.enumerated() {
            bytes.append(contentsOf: glossaryPrefix)
            appendInt(index)
            bytes.append(contentsOf: glossarySourceSuffix)
            appendInt(pair.source.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: pair.source.utf8)
            bytes.append(0x0A)

            bytes.append(contentsOf: glossaryPrefix)
            appendInt(index)
            bytes.append(contentsOf: glossaryTargetSuffix)
            appendInt(pair.target.utf8.count)
            bytes.append(0x3A)
            bytes.append(contentsOf: pair.target.utf8)
            bytes.append(0x0A)
        }

        let digest = SHA256.hash(data: bytes)
        return String(unsafeUninitializedCapacity: 64) { buffer in
            var i = 0
            for byte in digest {
                buffer[i] = hexDigits[Int(byte >> 4)]
                buffer[i + 1] = hexDigits[Int(byte & 0x0F)]
                i += 2
            }
            return 64
        }
    }
}

/// O(1) bounded in-memory LRU cache backed by an index-linked array pool.
/// Value type so it incurs zero per-node reference-counting overhead and is
/// automatically `Sendable` when `Key` and `Value` are `Sendable`.
public struct MemoryLRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Node: Sendable {
        var key: Key
        var value: Value
        var prev: Int
        var next: Int
    }

    public let capacity: Int
    private var nodes: [Node] = []
    private var map: [Key: Int] = [:]
    private var freeList: [Int] = []
    private var head: Int = -1
    private var tail: Int = -1

    public init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
        self.map.reserveCapacity(min(self.capacity, 1024))
    }

    public var count: Int { map.count }
    public var isEmpty: Bool { map.isEmpty }

    /// Returns the cached value for `key` and promotes it to most-recently used.
    public mutating func get(_ key: Key) -> Value? {
        guard let index = map[key] else { return nil }
        moveToFront(index)
        return nodes[index].value
    }

    /// Inserts or updates `value` for `key`, evicting the least-recently used
    /// entry if the cache exceeds `capacity`.
    public mutating func set(_ key: Key, value: Value) {
        if let index = map[key] {
            nodes[index].value = value
            moveToFront(index)
            return
        }

        let newIndex: Int
        if map.count >= capacity, tail >= 0 {
            let evicted = tail
            map.removeValue(forKey: nodes[evicted].key)
            detach(evicted)
            nodes[evicted] = Node(key: key, value: value, prev: -1, next: head)
            newIndex = evicted
        } else if let recycled = freeList.popLast() {
            nodes[recycled] = Node(key: key, value: value, prev: -1, next: head)
            newIndex = recycled
        } else {
            newIndex = nodes.count
            nodes.append(Node(key: key, value: value, prev: -1, next: head))
        }

        if head >= 0 {
            nodes[head].prev = newIndex
        } else {
            tail = newIndex
        }
        head = newIndex
        map[key] = newIndex
    }

    public mutating func remove(_ key: Key) {
        guard let index = map.removeValue(forKey: key) else { return }
        detach(index)
        freeList.append(index)
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        map.removeAll(keepingCapacity: keepingCapacity)
        nodes.removeAll(keepingCapacity: keepingCapacity)
        freeList.removeAll(keepingCapacity: keepingCapacity)
        head = -1
        tail = -1
    }

    private mutating func moveToFront(_ index: Int) {
        guard index != head else { return }
        detach(index)
        nodes[index].prev = -1
        nodes[index].next = head
        if head >= 0 {
            nodes[head].prev = index
        } else {
            tail = index
        }
        head = index
    }

    private mutating func detach(_ index: Int) {
        let p = nodes[index].prev
        let n = nodes[index].next
        if p >= 0 {
            nodes[p].next = n
        } else {
            head = n
        }
        if n >= 0 {
            nodes[n].prev = p
        } else {
            tail = p
        }
        nodes[index].prev = -1
        nodes[index].next = -1
    }
}
