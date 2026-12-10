import Foundation
import SwiftData
import YakuCore

/// The SwiftData store at `~/Library/Application Support/Perspica/Perspica.store`
/// (SPEC 11). Everything runs on the main actor: the app writes at most a
/// couple of rows per translation, so a background context would only add
/// failure modes.
@MainActor
final class TranslationStore {
    /// SPEC 5.3 caps the cache at 5,000 entries. History has no count cap:
    /// SPEC 4.4 offers 「ずっと」 as a retention period, so only the retention
    /// setting (or the user) removes rows.
    static let maximumCache = 5000

    let container: ModelContainer
    private let context: ModelContext
    private(set) var isInMemory = false
    /// The file that could not be opened when the store fell back to memory,
    /// so the manager can say which file and where the log is. Nil when the
    /// store opened, or when memory was asked for.
    private(set) var unopenedLocation: URL?
    /// The enabled glossary pairs, read once and kept until a glossary row
    /// changes. Every translation and every overlay block asks for them.
    private var enabledGlossaryMemo: [GlossaryPair]?
    /// Pre-compiled Aho-Corasick matcher for `enabledGlossaryMemo`.
    private var enabledGlossaryIndexMemo: GlossaryIndex?
    /// Fast O(1) in-memory LRU cache consulted before SwiftData/SQLite.
    private var memoryCache = MemoryLRUCache<String, String>(capacity: 1024)
    /// Approximate persisted `CacheEntry` row count so `trimCache()` only
    /// queries SQLite when the 5,000-row cap may have been exceeded.
    private var persistedCacheCount: Int?

    init(location: URL? = nil, inMemory: Bool = false) {
        let made = Self.makeContainer(location: inMemory ? nil : (location ?? AppPaths.storeURL), inMemory: inMemory)
        container = made.container
        isInMemory = made.inMemory
        unopenedLocation = made.unopened
        context = ModelContext(container)
        context.autosaveEnabled = true
    }

    private static func makeContainer(
        location: URL?,
        inMemory: Bool
    ) -> (container: ModelContainer, inMemory: Bool, unopened: URL?) {
        let schema = Schema([HistoryItem.self, CacheEntry.self, GlossaryEntry.self, PDFJob.self])
        var unopened: URL?
        if !inMemory, let location {
            do {
                let configuration = ModelConfiguration(schema: schema, url: location)
                return (try ModelContainer(for: schema, configurations: configuration), false, nil)
            } catch {
                AppLog.write("store: could not open \(location.path) (\(error)); using memory")
                unopened = location
            }
        }
        do {
            let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            return (try ModelContainer(for: schema, configurations: configuration), true, unopened)
        } catch {
            fatalError("in-memory store could not be created: \(error)")
        }
    }

    // MARK: history

    func addHistory(_ item: HistoryItem) {
        context.insert(item)
        save()
    }

    /// Inserts several rows with one save (the overlay records a whole screen
    /// of blocks at once).
    func addHistoryBatch(_ items: [HistoryItem]) {
        guard !items.isEmpty else { return }
        for item in items { context.insert(item) }
        save()
    }

    var historyCount: Int {
        (try? context.fetchCount(FetchDescriptor<HistoryItem>())) ?? 0
    }

    /// Newest first, optionally filtered by a substring of the source or the
    /// translation (SPEC 4.4: 検索できる一覧). The filter runs in the store, so
    /// it reaches every kept row, not only the newest
    /// `limit` of them.
    func history(search: String = "", limit: Int = 1000) -> [HistoryItem] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var descriptor = FetchDescriptor<HistoryItem>(
            predicate: needle.isEmpty ? nil : #Predicate {
                $0.source.localizedStandardContains(needle) || $0.target.localizedStandardContains(needle)
            },
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return (try? context.fetch(descriptor)) ?? []
    }

    func deleteHistory(_ items: [HistoryItem]) {
        for item in items { context.delete(item) }
        save()
    }

    /// Returns false when the rows could not be read or the deletion could not
    /// be saved, so the privacy control can say the data is still there.
    @discardableResult
    func deleteAllHistory() -> Bool {
        do {
            try context.delete(model: HistoryItem.self)
            try context.save()
            AppLog.write("store: deleted all history rows")
            return true
        } catch {
            context.rollback()
            AppLog.write("store: deleting history failed \(error)")
            return false
        }
    }

    /// Drops rows older than the retention setting (SPEC 5.3: 期間を過ぎたものは
    /// 起動時に消す). `days <= 0` keeps everything.
    @discardableResult
    func pruneHistory(olderThanDays days: Int) -> Int {
        guard days > 0 else { return 0 }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let predicate = #Predicate<HistoryItem> { $0.date < cutoff }
        let count = (try? context.fetchCount(FetchDescriptor<HistoryItem>(predicate: predicate))) ?? 0
        guard count > 0 else { return 0 }
        do {
            try context.delete(model: HistoryItem.self, where: predicate)
            try context.save()
            AppLog.write("store: pruned \(count) history rows older than \(days) days")
            return count
        } catch {
            context.rollback()
            AppLog.write("store: pruning history failed \(error)")
            return 0
        }
    }

    // MARK: cache

    func cached(key: String) -> String? {
        if let hit = memoryCache.get(key) {
            return hit
        }
        guard let entry = entry(for: key) else { return nil }
        entry.lastUsed = Date()
        memoryCache.set(key, value: entry.target)
        return entry.target
    }

    func store(key: String, target: String) {
        memoryCache.set(key, value: target)
        if let existing = entry(for: key) {
            existing.target = target
            existing.lastUsed = Date()
        } else {
            context.insert(CacheEntry(key: key, target: target, lastUsed: Date()))
            if let count = persistedCacheCount {
                persistedCacheCount = count + 1
            }
        }
        trimCacheIfNeeded()
        save()
    }

    /// Looks up many keys with memory-first resolution and at most one SwiftData
    /// fetch for the remaining misses. Keys without an entry are absent from the result.
    func cachedBatch(keys: [String]) -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        var result: [String: String] = [:]
        result.reserveCapacity(keys.count)
        var missed: [String] = []
        var seenMiss = Set<String>()

        for key in keys {
            if let hit = memoryCache.get(key) {
                result[key] = hit
            } else if seenMiss.insert(key).inserted {
                missed.append(key)
            }
        }
        guard !missed.isEmpty else { return result }

        let descriptor = FetchDescriptor<CacheEntry>(predicate: #Predicate { missed.contains($0.key) })
        guard let entries = try? context.fetch(descriptor), !entries.isEmpty else { return result }
        let now = Date()
        for entry in entries {
            entry.lastUsed = now
            memoryCache.set(entry.key, value: entry.target)
            result[entry.key] = entry.target
        }
        return result
    }

    /// Stores many translations with one fetch, one trim and one save. A later
    /// entry for the same key wins.
    func storeBatch(_ entries: [(key: String, target: String)]) {
        guard !entries.isEmpty else { return }
        for (key, target) in entries {
            memoryCache.set(key, value: target)
        }
        let keys = Array(Set(entries.map(\.key)))
        let descriptor = FetchDescriptor<CacheEntry>(predicate: #Predicate { keys.contains($0.key) })
        var existing: [String: CacheEntry] = [:]
        for entry in (try? context.fetch(descriptor)) ?? [] { existing[entry.key] = entry }
        let now = Date()
        var inserted = 0
        for (key, target) in entries {
            if let entry = existing[key] {
                entry.target = target
                entry.lastUsed = now
            } else {
                let entry = CacheEntry(key: key, target: target, lastUsed: now)
                context.insert(entry)
                existing[key] = entry
                inserted += 1
            }
        }
        if inserted > 0, let count = persistedCacheCount {
            persistedCacheCount = count + inserted
        }
        trimCacheIfNeeded()
        save()
    }

    var cacheCount: Int {
        (try? context.fetchCount(FetchDescriptor<CacheEntry>())) ?? 0
    }

    @discardableResult
    func deleteAllCache() -> Bool {
        memoryCache.removeAll()
        do {
            try context.delete(model: CacheEntry.self)
            try context.save()
            persistedCacheCount = 0
            AppLog.write("store: deleted all cache rows")
            return true
        } catch {
            context.rollback()
            persistedCacheCount = nil
            AppLog.write("store: deleting cache failed \(error)")
            return false
        }
    }

    private func entry(for key: String) -> CacheEntry? {
        var descriptor = FetchDescriptor<CacheEntry>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func trimCacheIfNeeded() {
        let count: Int
        if let cached = persistedCacheCount {
            count = cached
        } else {
            count = (try? context.fetchCount(FetchDescriptor<CacheEntry>())) ?? 0
            persistedCacheCount = count
        }
        guard count > Self.maximumCache else { return }
        var descriptor = FetchDescriptor<CacheEntry>(sortBy: [SortDescriptor(\.lastUsed, order: .forward)])
        descriptor.fetchLimit = count - Self.maximumCache
        guard let oldest = try? context.fetch(descriptor) else { return }
        for entry in oldest {
            memoryCache.remove(entry.key)
            context.delete(entry)
        }
        persistedCacheCount = max(0, count - oldest.count)
        AppLog.write("store: trimmed \(oldest.count) cache rows")
    }

    // MARK: glossary

    /// Adds the samples the first time the store is used (SPEC 4.4). They are
    /// disabled so the shipped behaviour is unchanged until the user turns one on.
    func seedGlossaryIfNeeded() {
        let count = glossaryCount
        guard count == 0 else { return }
        let samples = GlossaryEntry.samples()
        for entry in samples { context.insert(entry) }
        invalidateGlossaryMemo()
        save()
        AppLog.write("store: seeded \(samples.count) glossary samples (disabled)")
    }

    var glossaryCount: Int {
        (try? context.fetchCount(FetchDescriptor<GlossaryEntry>())) ?? 0
    }

    func glossary() -> [GlossaryEntry] {
        let descriptor = FetchDescriptor<GlossaryEntry>(
            sortBy: [SortDescriptor(\.sortOrder, order: .forward)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    /// The enabled entries, in table order, as the pairs the prompt uses.
    func enabledGlossaryPairs() -> [GlossaryPair] {
        if let enabledGlossaryMemo { return enabledGlossaryMemo }
        let descriptor = FetchDescriptor<GlossaryEntry>(
            predicate: #Predicate { $0.enabled },
            sortBy: [SortDescriptor(\.sortOrder, order: .forward)]
        )
        let pairs = ((try? context.fetch(descriptor)) ?? []).map(\.pair)
        enabledGlossaryMemo = pairs
        return pairs
    }

    /// Pre-compiled multi-pattern matcher for the enabled glossary entries.
    func enabledGlossaryIndex() -> GlossaryIndex {
        if let enabledGlossaryIndexMemo { return enabledGlossaryIndexMemo }
        let index = GlossaryFilter.compile(enabledGlossaryPairs())
        enabledGlossaryIndexMemo = index
        return index
    }

    private func invalidateGlossaryMemo() {
        enabledGlossaryMemo = nil
        enabledGlossaryIndexMemo = nil
    }

    private func nextGlossarySortOrder() -> Int {
        var descriptor = FetchDescriptor<GlossaryEntry>(
            sortBy: [SortDescriptor(\.sortOrder, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        let maxOrder = (try? context.fetch(descriptor))?.first?.sortOrder ?? -1
        return maxOrder + 1
    }

    func addGlossaryEntry(source: String, target: String, enabled: Bool = true) -> GlossaryEntry {
        let order = nextGlossarySortOrder()
        let entry = GlossaryEntry(source: source, target: target, enabled: enabled, sortOrder: order)
        context.insert(entry)
        invalidateGlossaryMemo()
        save()
        return entry
    }

    func addGlossaryEntries(_ rows: [GlossaryCSV.Row]) {
        var order = nextGlossarySortOrder()
        for row in rows {
            context.insert(GlossaryEntry(
                source: row.source,
                target: row.target,
                enabled: row.enabled,
                sortOrder: order
            ))
            order += 1
        }
        invalidateGlossaryMemo()
        save()
        AppLog.write("store: imported \(rows.count) glossary rows")
    }

    func deleteGlossaryEntries(_ entries: [GlossaryEntry]) {
        for entry in entries { context.delete(entry) }
        invalidateGlossaryMemo()
        save()
    }

    func glossaryCSV() -> String {
        GlossaryCSV.encode(glossary().map {
            GlossaryCSV.Row(source: $0.source, target: $0.target, enabled: $0.enabled)
        })
    }

    /// Writes the table's new order (drag and drop in the glossary view).
    func reorderGlossary(_ entries: [GlossaryEntry]) {
        for (position, entry) in entries.enumerated() { entry.sortOrder = position }
        invalidateGlossaryMemo()
        save()
    }

    // MARK: PDF jobs (SPEC 11)

    func addPDFJob(_ job: PDFJob) {
        context.insert(job)
        save()
    }

    /// Newest first, which is the order the PDF page lists them in.
    func pdfJobs() -> [PDFJob] {
        let descriptor = FetchDescriptor<PDFJob>(
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    func deletePDFJob(_ job: PDFJob) {
        context.delete(job)
        save()
    }

    /// Flushes pending edits (the glossary table edits rows in place, and the
    /// PDF job's progress is written as it runs).
    func saveNow(invalidatingGlossary: Bool = true) {
        if invalidatingGlossary {
            invalidateGlossaryMemo()
        }
        save()
    }

    private func save() {
        do {
            try context.save()
        } catch {
            persistedCacheCount = nil
            AppLog.write("store: save failed \(error)")
        }
    }
}
