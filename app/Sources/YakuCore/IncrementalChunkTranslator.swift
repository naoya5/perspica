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

            let cleaned = try await inferWithTruncationRecovery(
                index: index,
                chunk: chunk,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                form: form,
                context: context,
                history: history,
                glossary: chunkGlossary,
                finishedPrefix: finishedPrefix,
                remainingSplitDepth: 2,
                inferChunk: inferChunk
            )
            try Task.checkCancellation()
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

    /// Runs `inferChunk` and, when the server reports `EngineError.truncated`
    /// (`finish_reason == "length"`), splits the chunk in half (up to
    /// `remainingSplitDepth` levels) so truncated output is never accepted or
    /// cached as a complete translation.
    private static func inferWithTruncationRecovery(
        isolation: isolated (any Actor)? = #isolation,
        index: Int,
        chunk: TextChunk,
        sourceLanguage: String?,
        targetLanguage: String,
        form: TranslationForm?,
        context: String?,
        history: [HistoryPair],
        glossary: [GlossaryPair],
        finishedPrefix: String,
        remainingSplitDepth: Int,
        inferChunk: (Int, TextChunk, CompletionRequest, String) async throws -> String
    ) async throws -> String {
        let request = PFML3.request(
            source: chunk.text,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            form: form,
            context: context,
            history: history,
            glossary: glossary
        )
        do {
            let raw = try await inferChunk(index, chunk, request, finishedPrefix)
            return TranslationCleanup.clean(raw)
        } catch let error as EngineError where error == .truncated {
            guard remainingSplitDepth > 0, let (leftText, rightText) = TextChunker.splitInHalf(chunk.text) else {
                throw error
            }
            let leftChunk = TextChunk(text: leftText, startsParagraph: chunk.startsParagraph, index: chunk.index, total: chunk.total)
            let leftGlossary = GlossaryFilter.relevant(glossary, in: leftText)
            let leftOut = try await inferWithTruncationRecovery(
                index: index,
                chunk: leftChunk,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                form: form,
                context: context,
                history: history,
                glossary: leftGlossary,
                finishedPrefix: finishedPrefix,
                remainingSplitDepth: remainingSplitDepth - 1,
                inferChunk: inferChunk
            )

            let rightChunk = TextChunk(text: rightText, startsParagraph: false, index: chunk.index, total: chunk.total)
            let rightGlossary = GlossaryFilter.relevant(glossary, in: rightText)
            let rightHistory = Array((history + [HistoryPair(source: leftText, target: leftOut)]).suffix(PFML3.historyLimit))
            let rightOut = try await inferWithTruncationRecovery(
                index: index,
                chunk: rightChunk,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                form: form,
                context: context,
                history: rightHistory,
                glossary: rightGlossary,
                finishedPrefix: finishedPrefix + leftOut,
                remainingSplitDepth: remainingSplitDepth - 1,
                inferChunk: inferChunk
            )
            return leftOut + rightOut
        }
    }
}
