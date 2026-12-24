import Foundation

/// Outcome of translating a multi-chunk (or single-chunk) document with
/// chunk-level incremental cache reuse.
public struct IncrementalTranslationResult: Sendable, Equatable {
    public let translation: String
    public let pairs: [HistoryPair]
    public let reusedChunks: Int
    public let inferredChunks: Int
    /// Newly computed `(chunkCacheKey, cleanedTranslation)` entries ready to be
    /// persisted by the caller.
    public let newCacheEntries: [(key: String, target: String)]

    public static func == (lhs: IncrementalTranslationResult, rhs: IncrementalTranslationResult) -> Bool {
        lhs.translation == rhs.translation
            && lhs.pairs == rhs.pairs
            && lhs.reusedChunks == rhs.reusedChunks
            && lhs.inferredChunks == rhs.inferredChunks
            && lhs.newCacheEntries.count == rhs.newCacheEntries.count
            && zip(lhs.newCacheEntries, rhs.newCacheEntries).allSatisfy { $0.key == $1.key && $0.target == $1.target }
    }
}

/// Translates `TextChunk` arrays incrementally, reusing cached translations for
/// unchanged chunks whose preceding `PFML3.historyLimit` history pairs,
/// glossary, context, language, form, and model all match.
///
/// Editing the end of a 10-chunk document reuses the first 9 chunks instantly
/// and only infers the last chunk. Editing a middle chunk re-infers that chunk
/// and the immediately following chunks whose 2-pair history window changed,
/// then automatically resumes cache reuse downstream once history re-converges.
public enum IncrementalChunkTranslator {
    public static func translate(
        isolation: isolated (any Actor)? = #isolation,
        chunks: [TextChunk],
        sourceLanguage: String?,
        targetLanguage: String,
        form: TranslationForm?,
        context: String?,
        glossary: [GlossaryPair],
        model: String,
        useChunkCache: Bool,
        lookupCache: (String) -> String?,
        onProgress: (String) -> Void,
        inferChunk: (Int, TextChunk, CompletionRequest, String) async throws -> String
    ) async throws -> IncrementalTranslationResult {
        var finishedPrefix = ""
        var pairs: [HistoryPair] = []
        pairs.reserveCapacity(chunks.count)
        var newEntries: [(key: String, target: String)] = []
        var reusedChunks = 0
        var inferredChunks = 0
        let isSingleChunk = chunks.count == 1
        // Chunk-level caching only helps when a document has multiple chunks
        // (single-chunk inputs are already served by the top-level document cache).
        let cacheEnabled = useChunkCache && !isSingleChunk

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()

            if index > 0, chunk.startsParagraph {
                finishedPrefix += "\n\n"
            }

            let chunkGlossary = isSingleChunk
                ? glossary
                : GlossaryFilter.relevant(glossary, in: chunk.text)
            let history = Array(pairs.suffix(PFML3.historyLimit))
            let chunkCacheKey: String? = cacheEnabled
                ? CacheKey.chunkKey(
                    source: chunk.text,
                    context: context,
                    history: history,
                    glossary: chunkGlossary,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    form: form,
                    model: model
                )
                : nil

            if let chunkCacheKey, let cached = lookupCache(chunkCacheKey) {
                finishedPrefix += cached
                pairs.append(HistoryPair(source: chunk.text, target: cached))
                reusedChunks += 1
                onProgress(finishedPrefix)
                continue
            }

            let request = PFML3.request(
                source: chunk.text,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                form: form,
                context: context,
                history: history,
                glossary: chunkGlossary
            )
            let raw = try await inferChunk(index, chunk, request, finishedPrefix)
            try Task.checkCancellation()
            let cleaned = TranslationCleanup.clean(raw)
            finishedPrefix += cleaned
            pairs.append(HistoryPair(source: chunk.text, target: cleaned))
            inferredChunks += 1
            if let chunkCacheKey {
                newEntries.append((key: chunkCacheKey, target: cleaned))
            }
            onProgress(finishedPrefix)
        }

        return IncrementalTranslationResult(
            translation: finishedPrefix,
            pairs: pairs,
            reusedChunks: reusedChunks,
            inferredChunks: inferredChunks,
            newCacheEntries: newEntries
        )
    }
}
