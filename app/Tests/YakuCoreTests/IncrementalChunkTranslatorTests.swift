import Foundation
import Testing
@testable import YakuCore

@Suite("IncrementalChunkTranslator")
struct IncrementalChunkTranslatorTests {
    private func makeChunks(_ texts: [String]) -> [TextChunk] {
        texts.enumerated().map { index, text in
            TextChunk(text: text, startsParagraph: true, index: index, total: texts.count)
        }
    }

    @Test("editing only the final chunk reuses all preceding chunks without re-inferring them")
    func tailEditReusesPrefix() async throws {
        var cache: [String: String] = [:]
        var inferredIndices: [Int] = []

        let initial = makeChunks(["Para A", "Para B", "Para C", "Para D", "Para E"])
        let first = try await IncrementalChunkTranslator.translate(
            chunks: initial,
            sourceLanguage: "en",
            targetLanguage: "ja",
            form: .plain,
            context: nil,
            glossary: [],
            model: "plamo-0.8b",
            useChunkCache: true,
            lookupCache: { cache[$0] },
            onProgress: { _ in },
            inferChunk: { index, chunk, _, _ in
                inferredIndices.append(index)
                return "訳:\(chunk.text)"
            }
        )
        for entry in first.newCacheEntries { cache[entry.key] = entry.target }
        #expect(first.reusedChunks == 0)
        #expect(first.inferredChunks == 5)
        #expect(inferredIndices == [0, 1, 2, 3, 4])

        // Edit only the 5th paragraph: chunks 0..3 must be reused from cache.
        inferredIndices.removeAll()
        let edited = makeChunks(["Para A", "Para B", "Para C", "Para D", "Para E edited"])
        let second = try await IncrementalChunkTranslator.translate(
            chunks: edited,
            sourceLanguage: "en",
            targetLanguage: "ja",
            form: .plain,
            context: nil,
            glossary: [],
            model: "plamo-0.8b",
            useChunkCache: true,
            lookupCache: { cache[$0] },
            onProgress: { _ in },
            inferChunk: { index, chunk, _, _ in
                inferredIndices.append(index)
                return "訳:\(chunk.text)"
            }
        )
        #expect(second.reusedChunks == 4)
        #expect(second.inferredChunks == 1)
        #expect(inferredIndices == [4])
        #expect(second.translation == "訳:Para A\n\n訳:Para B\n\n訳:Para C\n\n訳:Para D\n\n訳:Para E edited")
    }

    @Test("editing a middle chunk re-infers affected history window and resumes reuse downstream")
    func middleEditResumesDownstream() async throws {
        var cache: [String: String] = [:]

        let initial = makeChunks(["P0", "P1", "P2", "P3", "P4", "P5"])
        let first = try await IncrementalChunkTranslator.translate(
            chunks: initial,
            sourceLanguage: "en",
            targetLanguage: "ja",
            form: .polite,
            context: nil,
            glossary: [],
            model: "plamo-0.8b",
            useChunkCache: true,
            lookupCache: { cache[$0] },
            onProgress: { _ in },
            inferChunk: { _, chunk, _, _ in "訳:\(chunk.text)" }
        )
        for entry in first.newCacheEntries { cache[entry.key] = entry.target }

        // Edit P1:
        // - P0: reused (unchanged, empty history)
        // - P1': inferred (source changed)
        // - P2: inferred (history contains P1'), produces same output "訳:P2"
        // - P3: inferred (history contains P1', P2), produces same output "訳:P3"
        // - P4: reused! (history is [P2, P3], which matches the cached key!)
        // - P5: reused! (history is [P3, P4], which matches the cached key!)
        var inferred: [Int] = []
        let edited = makeChunks(["P0", "P1-edited", "P2", "P3", "P4", "P5"])
        let second = try await IncrementalChunkTranslator.translate(
            chunks: edited,
            sourceLanguage: "en",
            targetLanguage: "ja",
            form: .polite,
            context: nil,
            glossary: [],
            model: "plamo-0.8b",
            useChunkCache: true,
            lookupCache: { cache[$0] },
            onProgress: { _ in },
            inferChunk: { index, chunk, _, _ in
                inferred.append(index)
                return "訳:\(chunk.text)"
            }
        )
        #expect(inferred == [1, 2, 3])
        #expect(second.reusedChunks == 3)
        #expect(second.inferredChunks == 3)
    }

    @Test("changing form or glossary invalidates chunk keys cleanly")
    func formAndGlossaryInvalidation() async throws {
        let history = [HistoryPair(source: "A", target: "あ")]
        let plainKey = CacheKey.chunkKey(
            source: "B", context: nil, history: history, glossary: [],
            sourceLanguage: "en", targetLanguage: "ja", form: .plain, model: "m"
        )
        let politeKey = CacheKey.chunkKey(
            source: "B", context: nil, history: history, glossary: [],
            sourceLanguage: "en", targetLanguage: "ja", form: .polite, model: "m"
        )
        let glossaryKey = CacheKey.chunkKey(
            source: "B", context: nil, history: history,
            glossary: [GlossaryPair(source: "B", target: "ビー")],
            sourceLanguage: "en", targetLanguage: "ja", form: .plain, model: "m"
        )
        let docKey = CacheKey.key(
            source: "B", context: nil, glossary: [],
            sourceLanguage: "en", targetLanguage: "ja", form: .plain, model: "m"
        )
        #expect(plainKey != politeKey)
        #expect(plainKey != glossaryKey)
        #expect(plainKey != docKey)
    }

    @Test("truncated chunk splits in half and recovers complete translation")
    func truncatedChunkSplitsAndRecovers() async throws {
        var calls: [String] = []
        let longChunk = TextChunk(
            text: "First sentence explains the architecture clearly. Second sentence describes the runtime pipeline.",
            startsParagraph: true,
            index: 0,
            total: 1
        )
        let result = try await IncrementalChunkTranslator.translate(
            chunks: [longChunk],
            sourceLanguage: "en",
            targetLanguage: "ja",
            form: .plain,
            context: nil,
            glossary: [],
            model: "plamo-0.8b",
            useChunkCache: true,
            lookupCache: { _ in nil },
            onProgress: { _ in },
            inferChunk: { _, chunk, _, _ in
                calls.append(chunk.text)
                if chunk.text.count > 60 {
                    throw EngineError.truncated
                }
                return "[\(chunk.text)]"
            }
        )
        #expect(calls.count == 3)
        #expect(result.translation == "[First sentence explains the architecture clearly.][Second sentence describes the runtime pipeline.]")
    }
}
