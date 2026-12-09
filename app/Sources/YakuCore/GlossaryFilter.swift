import Foundation
import os

/// Compiled Aho-Corasick multi-pattern matcher for a glossary.
///
/// Matches all enabled glossary terms in a single O(N + matches) pass over the
/// lowercased source text while preserving original glossary order and
/// collapsing duplicate lowercased sources.
public struct GlossaryIndex: Sendable {
    private struct Node: Sendable {
        var firstByte: UInt8 = 0
        var firstChild: Int = -1
        var extraChildren: [UInt8: Int]? = nil
        var fail: Int = 0
        var output: Int = -1
        var dictSuffix: Int = -1

        @inline(__always)
        func child(for byte: UInt8) -> Int {
            if firstChild >= 0 {
                if firstByte == byte { return firstChild }
                if let extra = extraChildren, let next = extra[byte] { return next }
            }
            return -1
        }

        mutating func setChild(_ byte: UInt8, to target: Int) {
            if firstChild < 0 {
                firstByte = byte
                firstChild = target
            } else if firstByte == byte {
                firstChild = target
            } else {
                if extraChildren == nil { extraChildren = [:] }
                extraChildren![byte] = target
            }
        }
    }

    /// Deduplicated, non-empty pairs in original glossary order.
    private let pairs: [GlossaryPair]
    private let nodes: [Node]
    /// Direct O(1) transition table for the root state (state 0).
    private let rootNext: [Int]

    public var isEmpty: Bool { pairs.isEmpty }

    public init(_ glossary: [GlossaryPair]) {
        var dedupPairs: [GlossaryPair] = []
        dedupPairs.reserveCapacity(glossary.count)
        var seen = Set<String>()
        seen.reserveCapacity(glossary.count)

        var nodes: [Node] = [Node()]
        var rootNext = [Int](repeating: 0, count: 256)

        for pair in glossary {
            let needle = pair.source
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !needle.isEmpty else { continue }
            guard seen.insert(needle).inserted else { continue }

            let pairIndex = dedupPairs.count
            dedupPairs.append(pair)

            var state = 0
            for byte in needle.utf8 {
                let next = nodes[state].child(for: byte)
                if next >= 0 {
                    state = next
                } else {
                    let newState = nodes.count
                    nodes.append(Node())
                    nodes[state].setChild(byte, to: newState)
                    if state == 0 {
                        rootNext[Int(byte)] = newState
                    }
                    state = newState
                }
            }
            nodes[state].output = pairIndex
        }

        // Build Aho-Corasick failure and dictionary suffix links via BFS.
        var queue: [Int] = []
        queue.reserveCapacity(nodes.count)
        for byte in 0..<256 {
            let next = rootNext[byte]
            if next != 0 {
                nodes[next].fail = 0
                queue.append(next)
            }
        }

        var head = 0
        while head < queue.count {
            let u = queue[head]
            head += 1

            func processEdge(byte: UInt8, v: Int) {
                var f = nodes[u].fail
                while f != 0 && nodes[f].child(for: byte) < 0 {
                    f = nodes[f].fail
                }
                let fallback = f == 0 ? rootNext[Int(byte)] : nodes[f].child(for: byte)
                nodes[v].fail = fallback
                nodes[v].dictSuffix = nodes[fallback].output >= 0
                    ? fallback
                    : nodes[fallback].dictSuffix
                queue.append(v)
            }

            if nodes[u].firstChild >= 0 {
                processEdge(byte: nodes[u].firstByte, v: nodes[u].firstChild)
                if let extra = nodes[u].extraChildren {
                    for (byte, v) in extra {
                        processEdge(byte: byte, v: v)
                    }
                }
            }
        }

        self.pairs = dedupPairs
        self.nodes = nodes
        self.rootNext = rootNext
    }

    public func relevant(in text: String) -> [GlossaryPair] {
        guard !pairs.isEmpty, !text.isEmpty else { return [] }

        var matched = [Bool](repeating: false, count: pairs.count)
        var matchCount = 0
        var lowered = text.lowercased()

        lowered.withUTF8 { ptr in
            var state = 0
            for i in 0..<ptr.count {
                let byte = ptr[i]
                if state == 0 {
                    state = rootNext[Int(byte)]
                } else {
                    var next = nodes[state].child(for: byte)
                    while next < 0 && state != 0 {
                        state = nodes[state].fail
                        next = state == 0 ? rootNext[Int(byte)] : nodes[state].child(for: byte)
                    }
                    state = next >= 0 ? next : 0
                }

                if state != 0 {
                    if nodes[state].output >= 0 {
                        let idx = nodes[state].output
                        if !matched[idx] {
                            matched[idx] = true
                            matchCount += 1
                        }
                    }
                    var suffix = nodes[state].dictSuffix
                    while suffix >= 0 {
                        let idx = nodes[suffix].output
                        if !matched[idx] {
                            matched[idx] = true
                            matchCount += 1
                        }
                        suffix = nodes[suffix].dictSuffix
                    }
                }
            }
        }

        guard matchCount > 0 else { return [] }
        var result: [GlossaryPair] = []
        result.reserveCapacity(matchCount)
        for i in 0..<pairs.count where matched[i] {
            result.append(pairs[i])
        }
        return result
    }
}

/// Narrows a glossary to the entries that actually appear in the source text
/// (SPEC 5.2): only those are sent to the model.
public enum GlossaryFilter {
    private struct CacheEntry: Sendable {
        let glossary: [GlossaryPair]
        let index: GlossaryIndex
    }

    /// Small bounded cache of recently compiled glossary indices so repeated
    /// calls across chunks, OCR blocks, or PDF paragraphs skip rebuilding.
    private static let indexCache = OSAllocatedUnfairLock(initialState: [CacheEntry]())
    private static let maxCachedIndices = 4

    /// Builds a reusable multi-pattern index for `glossary`.
    public static func compile(_ glossary: [GlossaryPair]) -> GlossaryIndex {
        GlossaryIndex(glossary)
    }

    public static func relevant(_ glossary: [GlossaryPair], in text: String) -> [GlossaryPair] {
        guard !glossary.isEmpty, !text.isEmpty else { return [] }

        if glossary.count < 8 {
            let haystack = text.lowercased()
            var seen = Set<String>()
            var result: [GlossaryPair] = []
            for pair in glossary {
                let needle = pair.source
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard !needle.isEmpty else { continue }
                guard !seen.contains(needle) else { continue }
                guard haystack.contains(needle) else { continue }
                seen.insert(needle)
                result.append(pair)
            }
            return result
        }

        let index = cachedIndex(for: glossary)
        return index.relevant(in: text)
    }

    private static func cachedIndex(for glossary: [GlossaryPair]) -> GlossaryIndex {
        if let hit = indexCache.withLock({ entries -> GlossaryIndex? in
            if let idx = entries.firstIndex(where: { $0.glossary == glossary }) {
                if idx != 0 {
                    let entry = entries.remove(at: idx)
                    entries.insert(entry, at: 0)
                }
                return entries[0].index
            }
            return nil
        }) {
            return hit
        }

        let built = GlossaryIndex(glossary)
        indexCache.withLock { entries in
            if let idx = entries.firstIndex(where: { $0.glossary == glossary }) {
                entries.remove(at: idx)
            }
            entries.insert(CacheEntry(glossary: glossary, index: built), at: 0)
            if entries.count > maxCachedIndices {
                entries.removeLast()
            }
        }
        return built
    }
}
