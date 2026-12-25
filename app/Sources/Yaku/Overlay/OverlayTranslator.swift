import Foundation
import YakuCore

/// Translates the blocks read off one screen (SPEC 9 の訳, SPEC 5.2 の F4).
///
/// The specification's order: at most three requests in flight, prioritized by
/// focal reading order. Identical texts on the same screen share a single
/// inference request and fan out to every matching block, and cached blocks are
/// delivered immediately without waiting behind inference workers.
///
/// Priority (SPEC 7.3): the dialogue surfaces come first, so this translator is
/// cancelled as soon as a new panel or HUD request starts. It never cancels a
/// dialogue request itself.
@MainActor
final class OverlayTranslator {
    /// SPEC 9: 最大 3 件を同時に.
    static let maximumConcurrent = 3

    /// Called on the main actor as each block's translation arrives.
    var onTranslation: ((Int, String) async -> Void)?
    /// Called once, when the last block has finished or the run was cancelled.
    var onFinished: ((Bool) -> Void)?

    private let engine: EngineManager
    private let store: TranslationStore

    private var workers: [UUID: Task<Void, Never>] = [:]
    /// Which `dedupKey` each worker is currently streaming from `llama-server`,
    /// so off-screen blocks can cancel only their own stream without disturbing
    /// still-visible blocks.
    private var workerDedupKeys: [UUID: String] = [:]
    /// How many workers are between "started" and "ran out of blocks", so
    /// `extend` can top the run back up to three in flight.
    private var activeWorkers = 0
    private var generation = 0
    private(set) var isRunning = false
    /// Blocks of this run left untranslated on purpose: code, or a translation
    /// that only repeated the source. The original stays visible for those.
    private(set) var skippedCount = 0
    private(set) var failure: TranslationCoordinator.TranslationFailure?

    private struct QueueItem {
        let readingIndex: Int
        let blockID: Int
        let block: OCRBlock
    }

    /// The work queue in translation priority order, carrying each block's
    /// reading-order index (for surrounding context) and stable model ID.
    private var queue: [QueueItem] = []
    /// All block texts indexed by model block index (reading order), used to
    /// build consistent surrounding context regardless of translation priority.
    private var readingOrderTexts: [String] = []
    private var cursor = 0
    private var remaining = 0
    private var runTotal = 0
    private var runStarted = 0.0
    /// Fixed for the whole run, so a block added by the second pass is read as
    /// the same language and written in the same form as the first ones.
    private var sourceLanguage: String?
    private var target = "ja"
    private var form: TranslationForm?
    private var model = ""
    private var glossaryPairs: [GlossaryPair] = []
    private struct Prepared {
        let context: String?
        let glossary: [GlossaryPair]
        let cacheKey: String
        let dedupKey: String
    }
    private var prepared: [Int: Prepared] = [:]
    private var cacheHits: [String: String] = [:]
    /// Deduplication state within the current run: identical normalized texts
    /// share one inference call and fan out immediately to all matching blocks.
    private var inFlightWaiters: [String: [Int]] = [:]
    /// Inference has finished, but the controller may still be awaiting CoreText.
    /// A live refresh must not enqueue the same blocks during that hand-off.
    private var deliveringIDs = Set<Int>()
    private enum RunResult {
        case translated(String)
        case skipped
        case empty
        case failed
    }
    private var runResults: [String: RunResult] = [:]
    private var pendingCache: [(key: String, target: String)] = []
    private var pendingHistory: [HistoryItem] = []

    init(engine: EngineManager, store: TranslationStore) {
        self.engine = engine
        self.store = store
    }

    /// Starts a run. Any run already going is cancelled first.
    /// `priorityOrder` optionally specifies the order of block indices to
    /// translate first (e.g. gaze/center-prioritized reading order).
    func start(
        blocks: [OCRBlock],
        blockIDs: [Int]? = nil,
        targetIndexes: [Int]? = nil,
        priorityOrder: [Int]? = nil
    ) {
        cancel(notify: false)
        guard !blocks.isEmpty else {
            onFinished?(true)
            return
        }
        let ids = (blockIDs?.count == blocks.count) ? blockIDs! : Array(blocks.indices)
        let targetSet = targetIndexes.map(Set.init)

        let baseOrder: [Int]
        if let priorityOrder, priorityOrder.count == blocks.count {
            baseOrder = priorityOrder
        } else {
            baseOrder = Array(blocks.indices)
        }
        let orderedTargets = baseOrder.filter { index in
            targetSet?.contains(index) ?? true
        }
        guard !orderedTargets.isEmpty else {
            onFinished?(true)
            return
        }

        generation += 1
        readingOrderTexts = blocks.map(\.text)
        queue = orderedTargets.map { index in
            QueueItem(readingIndex: index, blockID: ids[index], block: blocks[index])
        }
        cursor = 0
        remaining = queue.count
        runTotal = queue.count
        runStarted = CFAbsoluteTimeGetCurrent()
        isRunning = true
        activeWorkers = 0
        skippedCount = 0
        failure = nil
        inFlightWaiters = [:]
        runResults = [:]

        let settings = AppSettings.shared
        let prose = readingOrderTexts.filter { !CodeLikeText.isCodeLike($0) }
        let texts = prose.isEmpty ? readingOrderTexts : prose
        // The target language follows the screen as a whole, so one short block
        // cannot be read as a different language (SPEC 5.1). Code is left out:
        // a page of English prose with Python in it was read as Dutch.
        sourceLanguage = LanguageDetector.detect(texts.joined(separator: " ")).code
        let preferred = settings.defaultTargetLanguage
        target = preferred != sourceLanguage ? preferred : LanguageDetector.defaultTarget(forSource: sourceLanguage)
        form = target == "ja" ? settings.defaultForm : nil
        model = ModelStore.cacheKey()
        glossaryPairs = store.enabledGlossaryPairs()
        prepare(items: queue)

        // Move already-cached items to the front of the queue so they render
        // immediately without waiting behind uncached inference calls.
        prioritizeCacheHits(from: 0)

        AppLog.write("overlay: translating \(queue.count) of \(blocks.count) block(s) "
            + "source=\(sourceLanguage ?? "?") target=\(target) "
            + "form=\(form?.rawValue ?? "-") model=\(model)")

        spawnWorkers(token: generation)
    }

    /// Cancels queued and in-flight translations for blocks that scrolled off
    /// screen, freeing `llama-server` slots immediately while preserving
    /// in-flight work for blocks that remain visible.
    func cancelBlocks(ids: Set<Int>) {
        guard !ids.isEmpty else { return }

        // 1. Compact consumed queue entries and drop pending off-screen items.
        if cursor > 0 {
            queue.removeFirst(min(cursor, queue.count))
            cursor = 0
        }
        if !queue.isEmpty {
            let before = queue.count
            queue.removeAll { ids.contains($0.blockID) }
            let dropped = before - queue.count
            if dropped > 0 {
                remaining = max(0, remaining - dropped)
            }
        }
        for id in ids {
            prepared.removeValue(forKey: id)
        }

        // 2. Prune off-screen waiters from active in-flight streams and cancel
        // any stream that no longer has a single visible waiter.
        var cancelledStreams = 0
        for (dedupKey, waiters) in inFlightWaiters {
            let kept = waiters.filter { !ids.contains($0) }
            let removedCount = waiters.count - kept.count
            guard removedCount > 0 else { continue }
            remaining = max(0, remaining - removedCount)
            if kept.isEmpty {
                inFlightWaiters.removeValue(forKey: dedupKey)
                for (workerID, activeKey) in workerDedupKeys where activeKey == dedupKey {
                    workers[workerID]?.cancel()
                    workers.removeValue(forKey: workerID)
                    workerDedupKeys.removeValue(forKey: workerID)
                    activeWorkers = max(0, activeWorkers - 1)
                    cancelledStreams += 1
                }
            } else {
                inFlightWaiters[dedupKey] = kept
            }
        }

        if cancelledStreams > 0 {
            AppLog.write("overlay: cancelled \(cancelledStreams) off-screen translation stream(s)")
        }
        if isRunning && remaining == 0 && inFlightWaiters.isEmpty && cursor >= queue.count {
            flushRecords()
            isRunning = false
        }
    }

    /// Reconciles the translation queue with a new live-follow frame: cancels
    /// off-screen blocks, preserves still-visible in-flight streams, and
    /// enqueues only newly appeared or untranslated blocks.
    func reconcileLiveFrame(
        allBlocks: [OCRBlock],
        blockIDs: [Int],
        removedIDs: [Int],
        targetIndexes: [Int],
        priorityOrder: [Int]? = nil
    ) {
        cancelBlocks(ids: Set(removedIDs))

        guard !targetIndexes.isEmpty else {
            if !isRunning {
                onFinished?(true)
            }
            return
        }

        // Skip block IDs that are already queued or actively streaming.
        var activeIDs = deliveringIDs
        for waiters in inFlightWaiters.values {
            activeIDs.formUnion(waiters)
        }
        if cursor < queue.count {
            for item in queue[cursor...] {
                activeIDs.insert(item.blockID)
            }
        }

        let filteredTargets = targetIndexes.filter { index in
            index < blockIDs.count && !activeIDs.contains(blockIDs[index])
        }
        guard !filteredTargets.isEmpty else {
            if isRunning {
                spawnWorkers(token: generation)
            }
            return
        }

        if isRunning && generation > 0 {
            if cursor > 0 {
                queue.removeFirst(min(cursor, queue.count))
                cursor = 0
            }
            // A continuous scroll may keep one run alive indefinitely.
            if runResults.count > 256 {
                runResults.removeAll(keepingCapacity: true)
            }
            if cacheHits.count > 256 {
                let visibleKeys = Set(prepared.values.map(\.cacheKey))
                cacheHits = cacheHits.filter { visibleKeys.contains($0.key) }
            }
            if pendingCache.count >= 256 || pendingHistory.count >= 256 {
                flushRecords()
            }
            readingOrderTexts = allBlocks.map(\.text)
            let baseOrder: [Int]
            if let priorityOrder, priorityOrder.count == allBlocks.count {
                baseOrder = priorityOrder
            } else {
                baseOrder = Array(allBlocks.indices)
            }
            let targetSet = Set(filteredTargets)
            let ordered = baseOrder.filter { targetSet.contains($0) }
            let added = ordered.map { index in
                QueueItem(readingIndex: index, blockID: blockIDs[index], block: allBlocks[index])
            }
            let startOffset = queue.count
            queue.append(contentsOf: added)
            prepare(items: added)
            prioritizeCacheHits(from: max(cursor, startOffset))
            remaining += added.count
            runTotal += added.count
            AppLog.write("overlay: live frame enqueued \(added.count) new block(s)")
            spawnWorkers(token: generation)
        } else {
            start(
                blocks: allBlocks,
                blockIDs: blockIDs,
                targetIndexes: filteredTargets,
                priorityOrder: priorityOrder
            )
        }
    }

    /// Adds blocks to the run in progress: the tiled reading pass finds small
    /// text after the first blocks are already on the screen. The
    /// language, form and model of the run are kept, and `onFinished` waits for
    /// these blocks too.
    func extend(blocks: [OCRBlock], indexes: [Int], blockIDs: [Int]? = nil) {
        guard !blocks.isEmpty, blocks.count == indexes.count, generation > 0 else { return }
        let ids = (blockIDs?.count == blocks.count) ? blockIDs! : indexes
        let baseReadingIndex = readingOrderTexts.count
        readingOrderTexts.append(contentsOf: blocks.map(\.text))
        let startOffset = queue.count
        let added = blocks.enumerated().map { offset, block in
            QueueItem(
                readingIndex: baseReadingIndex + offset,
                blockID: ids[offset],
                block: block
            )
        }
        queue.append(contentsOf: added)
        prepare(items: added)
        prioritizeCacheHits(from: max(cursor, startOffset))
        remaining += blocks.count
        runTotal += blocks.count
        AppLog.write("overlay: \(blocks.count) more block(s) from the tiled pass")
        if !isRunning { isRunning = true }
        spawnWorkers(token: generation)
    }

    /// Moves items with an existing cache hit ahead of uncached items in
    /// `queue[start...]` while preserving relative priority within each group.
    private func prioritizeCacheHits(from start: Int) {
        guard start < queue.count else { return }
        let slice = queue[start...]
        var cached: [QueueItem] = []
        var uncached: [QueueItem] = []
        cached.reserveCapacity(slice.count)
        uncached.reserveCapacity(slice.count)
        for item in slice {
            if let prep = prepared[item.blockID], cacheHits[prep.cacheKey] != nil {
                cached.append(item)
            } else {
                uncached.append(item)
            }
        }
        guard !cached.isEmpty, !uncached.isEmpty else { return }
        queue.replaceSubrange(start..<queue.count, with: cached + uncached)
    }

    private func spawnWorkers(token: Int) {
        // Already-streaming workers have consumed their queue entries. Count
        // the free slots separately so a single new item need not wait for them.
        let additional = min(Self.maximumConcurrent - activeWorkers, queue.count - cursor)
        guard additional > 0 else { return }
        for _ in 0..<additional {
            let workerID = UUID()
            activeWorkers += 1
            let task = Task { [weak self] in
                guard let self else { return }
                defer { self.workerStopped(workerID: workerID, token: token) }
                while !Task.isCancelled {
                    guard token == self.generation else { return }
                    let queueIndex = self.cursor
                    guard queueIndex < self.queue.count else { return }
                    self.cursor += 1

                    let item = self.queue[queueIndex]
                    guard let prep = self.prepared[item.blockID] else {
                        self.markFinished(count: 1, token: token)
                        continue
                    }

                    // 1. Reuse a result already completed earlier in this run.
                    if let existing = self.runResults[prep.dedupKey] {
                        switch existing {
                        case .translated(let text):
                            AppLog.write("overlay: block \(item.blockID) dedup=reused")
                            self.deliveringIDs.insert(item.blockID)
                            await self.onTranslation?(item.blockID, text)
                            guard !Task.isCancelled, token == self.generation else { return }
                            self.deliveringIDs.remove(item.blockID)
                        case .skipped:
                            self.skippedCount += 1
                        case .empty, .failed:
                            break
                        }
                        guard !Task.isCancelled, token == self.generation else { return }
                        self.markFinished(count: 1, token: token)
                        continue
                    }

                    // 2. Coalesce with an identical in-flight request so we
                    // never run duplicate inference on llama-server.
                    if self.inFlightWaiters[prep.dedupKey] != nil {
                        self.inFlightWaiters[prep.dedupKey]?.append(item.blockID)
                        AppLog.write("overlay: block \(item.blockID) dedup=coalesced")
                        continue
                    }

                    self.inFlightWaiters[prep.dedupKey] = [item.blockID]
                    self.workerDedupKeys[workerID] = prep.dedupKey
                    let result = await self.translate(
                        block: item.block,
                        index: item.blockID,
                        context: prep.context,
                        sourceLanguage: self.sourceLanguage,
                        target: self.target,
                        form: self.form,
                        glossary: prep.glossary,
                        cacheKey: prep.cacheKey
                    )
                    self.workerDedupKeys.removeValue(forKey: workerID)
                    guard !Task.isCancelled, token == self.generation else { return }

                    self.runResults[prep.dedupKey] = result
                    guard let waiters = self.inFlightWaiters.removeValue(forKey: prep.dedupKey),
                          !waiters.isEmpty else {
                        continue
                    }

                    switch result {
                    case .translated(let text):
                        self.deliveringIDs.formUnion(waiters)
                        for waiterIndex in waiters {
                            await self.onTranslation?(waiterIndex, text)
                            guard !Task.isCancelled, token == self.generation else { return }
                            self.deliveringIDs.remove(waiterIndex)
                        }
                    case .skipped:
                        // The leader already incremented skippedCount inside `translate`.
                        if waiters.count > 1 {
                            self.skippedCount += waiters.count - 1
                        }
                    case .empty, .failed:
                        break
                    }
                    guard !Task.isCancelled, token == self.generation else { return }
                    self.markFinished(count: waiters.count, token: token)
                }
            }
            workers[workerID] = task
        }
    }

    private func markFinished(count: Int, token: Int) {
        guard token == generation else { return }
        remaining = max(0, remaining - count)
        if remaining == 0 {
            flushRecords()
            isRunning = false
            let seconds = CFAbsoluteTimeGetCurrent() - runStarted
            AppLog.write(String(
                format: "overlay: all %d block(s) translated in %.3fs", runTotal, seconds
            ))
            onFinished?(true)
        }
    }

    /// A worker that ran out of blocks (or was superseded) is no longer one of
    /// the three that may be in flight.
    private func workerStopped(workerID: UUID, token: Int) {
        workerDedupKeys.removeValue(forKey: workerID)
        guard token == generation else { return }
        if workers.removeValue(forKey: workerID) != nil {
            activeWorkers = max(0, activeWorkers - 1)
        }
    }

    /// Stops every in-flight request (their connections close, which makes
    /// llama-server stop generating).
    func cancel(notify: Bool = true) {
        flushRecords()
        // Completed runs retain text and cache entries for the tiled pass.
        // Explicit cancellation (including the start of a new run) releases them.
        let wasActive = isRunning || !workers.isEmpty
        generation += 1
        for task in workers.values { task.cancel() }
        workers = [:]
        workerDedupKeys = [:]
        activeWorkers = 0
        queue = []
        readingOrderTexts = []
        cursor = 0
        remaining = 0
        prepared = [:]
        cacheHits = [:]
        inFlightWaiters = [:]
        runResults = [:]
        deliveringIDs.removeAll()
        isRunning = false
        guard wasActive else { return }
        AppLog.write("overlay: translation cancelled")
        if notify { onFinished?(false) }
    }

    // MARK: one block

    private func translate(
        block: OCRBlock,
        index: Int,
        context: String?,
        sourceLanguage: String?,
        target: String,
        form: TranslationForm?,
        glossary: [GlossaryPair],
        cacheKey: String
    ) async -> RunResult {
        let text = block.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        if CodeLikeText.isCodeLike(text) {
            skippedCount += 1
            AppLog.write("overlay: block \(index) left as is (code or symbols)")
            return .skipped
        }
        let blockStarted = CFAbsoluteTimeGetCurrent()

        if let hit = cacheHits[cacheKey] {
            AppLog.write("overlay: block \(index) cache=hit")
            if CodeLikeText.isUnchanged(source: text, translation: hit) {
                skippedCount += 1
                return .skipped
            }
            record(text: text, translation: hit, sourceLanguage: sourceLanguage, target: target,
                   form: form, seconds: CFAbsoluteTimeGetCurrent() - blockStarted)
            return .translated(hit)
        }

        // The engine is started before the capture when the hotkey is pressed,
        // but the first block can arrive before /health is 200.
        guard await engine.ensureRunning(), engine.client != nil else {
            if !Task.isCancelled {
                failure = TranslationCoordinator.TranslationFailure(startFailure: engine.lastStartFailure)
            }
            AppLog.write("overlay: engine unavailable for block \(index)")
            return .failed
        }
        engine.markUsed()

        let chunks = TextChunker.chunks(from: text)
        var finished: [String] = []
        var pairs: [HistoryPair] = []
        do {
            for (chunkIndex, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                let chunkGlossary = GlossaryFilter.relevant(glossary, in: chunk.text)
                let request = PFML3.request(
                    source: chunk.text,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: target,
                    form: form,
                    context: context,
                    history: Array(pairs.suffix(PFML3.historyLimit)),
                    glossary: chunkGlossary
                )
                var buffer = ""
                for try await piece in engine.stream(request, priority: .screen) {
                    if Task.isCancelled { throw CancellationError() }
                    buffer += piece
                }
                let cleaned = TranslationCleanup.clean(buffer)
                finished.append(cleaned)
                pairs.append(HistoryPair(source: chunk.text, target: cleaned))
                if chunkIndex == 0 {
                    AppLog.write("overlay: block \(index) first chunk done (\(text.count) chars)")
                }
            }
        } catch {
            if !Task.isCancelled, failure == nil {
                if let streamError = error as? EngineStreamError {
                    switch streamError {
                    case .startFailed:
                        failure = TranslationCoordinator.TranslationFailure(startFailure: engine.lastStartFailure)
                    case .engineStopped:
                        failure = .engineStopped
                    case .requestTooLarge:
                        failure = .requestFailed
                    }
                } else {
                    failure = .requestFailed
                }
            }
            AppLog.write("overlay: block \(index) failed: \(error)")
            return .failed
        }

        let joined = TextChunker.join(finished, chunks: chunks)
        guard !Task.isCancelled else { return .failed }
        guard !joined.isEmpty else {
            if failure == nil { failure = .requestFailed }
            return .failed
        }
        if CodeLikeText.isUnchanged(source: text, translation: joined) {
            skippedCount += 1
            AppLog.write("overlay: block \(index) left as is (the translation repeated the source)")
            return .skipped
        }
        cacheHits[cacheKey] = joined
        pendingCache.append((key: cacheKey, target: joined))
        record(text: text, translation: joined, sourceLanguage: sourceLanguage, target: target,
               form: form, seconds: CFAbsoluteTimeGetCurrent() - blockStarted)
        return .translated(joined)
    }

    /// One history row per block, with the overlay origin (SPEC 5.3, 11).
    private func record(
        text: String,
        translation: String,
        sourceLanguage: String?,
        target: String,
        form: TranslationForm?,
        seconds: Double
    ) {
        guard AppSettings.shared.keepHistory else { return }
        pendingHistory.append(HistoryItem(
            date: Date(),
            origin: "overlay",
            source: text,
            target: translation,
            sourceLanguage: sourceLanguage ?? "",
            targetLanguage: target,
            form: form?.rawValue ?? "",
            frontApp: "",
            model: ModelStore.cacheKey(),
            seconds: seconds
        ))
    }

    private func prepare(items: [QueueItem]) {
        var keys: [String] = []
        keys.reserveCapacity(items.count)
        // One context for the whole screen, not one per block: identical
        // prefixes let `llama-server` reuse the K/V of the earlier blocks of
        // the same capture across its parallel slots (`cache_prompt`).
        let sharedContext = OverlayContext.sharedContext(in: readingOrderTexts)
        for item in items {
            let glossary = GlossaryFilter.relevant(glossaryPairs, in: item.block.text)
            let normalized = item.block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let glossaryTag = glossary.map { "\($0.source)=\($0.target)" }.joined(separator: "\u{1F}")
            let value = Prepared(
                context: sharedContext.isEmpty ? nil : sharedContext,
                glossary: glossary,
                cacheKey: CacheKey.key(source: item.block.text, context: sharedContext.isEmpty ? nil : sharedContext,
                                       glossary: glossary, sourceLanguage: sourceLanguage,
                                       targetLanguage: target, form: form, model: model),
                dedupKey: "\(normalized)\u{1E}\(glossaryTag)"
            )
            prepared[item.blockID] = value
            keys.append(value.cacheKey)
        }
        cacheHits.merge(store.cachedBatch(keys: keys)) { _, new in new }
    }

    private func flushRecords() {
        if !pendingCache.isEmpty { store.storeBatch(pendingCache) }
        pendingCache = []
        if !pendingHistory.isEmpty { store.addHistoryBatch(pendingHistory) }
        pendingHistory = []
    }
}
