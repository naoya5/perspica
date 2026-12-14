import Foundation
import Testing
@testable import YakuCore

@Suite("Watch Folder Filter")
struct WatchFolderFilterTests {
    @Test("Unchanged archives require no hashes or follow-up scans")
    func warmArchive() {
        var filter = WatchFolderFilter()
        let files = (0..<1000).reversed().map { i in
            WatchFolderFilter.ScannedEntry(
                fileName: "paper_\(i).pdf", path: "/tmp/doc/paper_\(i).pdf",
                byteSize: 1024, modificationTime: 1
            )
        }
        filter.seedScan(files)
        let start = ContinuousClock.now
        for _ in 0..<10 {
            let scan = filter.processScan(files)
            #expect(scan.detected.isEmpty)
            #expect(!scan.recheck)
        }
        print("[BENCH] 10 scans of 1,000 unchanged PDFs: \(ContinuousClock.now - start)")
        #expect(filter.exportRecords().isEmpty)
    }

    @Test("Same-size edits and truncation restart the stability interval")
    func requireStableStamp() {
        var filter = WatchFolderFilter()
        let path = "/tmp/watch/changed.pdf"
        let first = filter.observeSize(path: path, byteSize: 10, modificationTime: 1)
        #expect(!first)
        let edited = filter.observeSize(path: path, byteSize: 10, modificationTime: 1.0001)
        #expect(!edited)
        let empty = filter.observeSize(path: path, byteSize: 0, modificationTime: 1.0001)
        #expect(!empty)
        let refilled = filter.observeSize(path: path, byteSize: 10, modificationTime: 1.0001)
        #expect(!refilled)
        let stable = filter.observeSize(path: path, byteSize: 10, modificationTime: 1.0001)
        #expect(stable)
        filter.markProcessed(path: path, byteSize: 10, modificationTime: 1.0001)
        let invalidated = filter.invalidateIfModified(path: path, byteSize: 10, modificationTime: 1.0002)
        #expect(invalidated)
    }

    @Test("Replacing a path and evicting its last copy releases only the retired digest")
    func overwriteDigestAccounting() {
        var filter = WatchFolderFilter(maxRecords: 2)
        let first = "/tmp/watch/1.pdf", second = "/tmp/watch/2.pdf", other = "/tmp/watch/3.pdf"
        filter.markProcessed(path: first, contentHash: "A")
        filter.markProcessed(path: second, contentHash: "a")
        filter.restoreRecords(filter.exportRecords())
        filter.markProcessed(path: first, contentHash: "B")
        #expect(filter.isAlreadyProcessed(path: other, contentHash: "a"))
        filter.markProcessed(path: first, contentHash: "C")
        #expect(!filter.isAlreadyProcessed(path: other, contentHash: "b"))
        filter.markProcessed(path: other, contentHash: "D")
        filter.pruneMissingPaths(existingPaths: [])
        #expect(!filter.isAlreadyProcessed(path: first, contentHash: "A"))
        #expect(filter.isAlreadyProcessed(path: first, contentHash: "c"))
    }

    @Test("Scan retries stale files, ignores links and enqueues one copy in natural order")
    func scanRetryAndDeduplication() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let first = folder.appendingPathComponent("doc_2.pdf")
        let copy = folder.appendingPathComponent("doc_10.pdf")
        let link = folder.appendingPathComponent("doc_1.pdf")
        try Data("before".utf8).write(to: first)
        try fm.createSymbolicLink(at: link, withDestinationURL: first)
        #expect(throws: FileHash.Failure.self) { try WatchFolderFilter.streamingSHA256(ofFileAt: link) }
        var filter = WatchFolderFilter()
        let initial = try #require(WatchFolderFilter.scanDirectoryBulk(at: folder))
        #expect(initial.map(\.fileName) == ["doc_2.pdf"])
        #expect(filter.processScan(initial).recheck)
        try Data("after!".utf8).write(to: first)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: first.path)
        let stale = filter.processScan(initial)
        #expect(stale.detected.isEmpty && stale.recheck)
        #expect(filter.exportRecords().isEmpty)
        try fm.copyItem(at: first, to: copy)
        let current = try #require(WatchFolderFilter.scanDirectoryBulk(at: folder))
        let pending = filter.processScan(current)
        #expect(pending.detected.isEmpty && pending.pendingCount == 2)
        let ready = filter.processScan(current)
        #expect(ready.detected.map(\.lastPathComponent) == ["doc_2.pdf"])
        #expect(ready.duplicateCount == 1 && ready.pendingCount == 0)
        let unchanged = filter.processScan(current)
        #expect(unchanged.detected.isEmpty && !unchanged.historyChanged)
        #expect(filter.exportRecords().count == 2)

        // Even a batch containing only duplicates must persist the latest LRU.
        try fm.copyItem(at: first, to: folder.appendingPathComponent("copy.pdf"))
        let more = try #require(WatchFolderFilter.scanDirectoryBulk(at: folder))
        let newCopy = filter.processScan(more)
        #expect(newCopy.recheck && !newCopy.historyChanged)
        let duplicate = filter.processScan(more)
        #expect(duplicate.detected.isEmpty && duplicate.historyChanged)
        #expect(duplicate.duplicateCount == 1)
        #expect(filter.processScan(more).duplicateCount == 0)
        #expect(filter.exportRecords().count == 3)
    }

    @Test("Rejected inputs never claim a digest; unchanged errors wait for retry or replacement")
    func rejectedIntakeCanRetry() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("offer.pdf")
        try Data("unfinished".utf8).write(to: file)
        let entries = try #require(WatchFolderFilter.scanDirectoryBulk(at: folder))
        var filter = WatchFolderFilter()
        _ = filter.processScan(entries)
        let rejected = filter.processScan(entries) { _ in false }
        #expect(rejected.rejectedCount == 1 && !rejected.recheck && !rejected.historyChanged)
        #expect(filter.exportRecords().isEmpty)
        let unchanged = filter.processScan(entries) { _ in
            Issue.record("Automatically retried an unchanged rejected file")
            return true
        }
        #expect(unchanged.rejectedCount == 1 && unchanged.detected.isEmpty)
        var replacement = filter
        let manual = filter.processScan(entries, retryRejected: true)
        #expect(manual.recheck)
        let retry = filter.processScan(entries) { _ in true }
        #expect(retry.detected.count == 1 && retry.rejectedCount == 0)
        try Data("completed".utf8).write(to: file)
        let newer = try #require(WatchFolderFilter.scanDirectoryBulk(at: folder))
        _ = replacement.processScan(newer)
        let changed = replacement.processScan(newer) { _ in true }
        #expect(changed.detected.count == 1 && changed.rejectedCount == 0)
        let gone = replacement.processScan([])
        #expect(gone.rejectedCount == 0)
    }

    @Test("New sessions keep digest history without inheriting stale path locks or writes")
    func seedReplacesPriorSession() {
        var filter = WatchFolderFilter()
        let path = "/tmp/inbox/book.pdf"
        filter.markProcessed(path: path, contentHash: "abc123")
        _ = filter.observeSize(path: "/tmp/inbox/new.pdf", byteSize: 5)
        let old = WatchFolderFilter.ScannedEntry(
            fileName: "existing.pdf", path: "/tmp/inbox/existing.pdf", byteSize: 12, modificationTime: 1
        )
        filter.seedScan([old])
        #expect(!filter.isAlreadyProcessed(path: path))
        #expect(filter.isAlreadyProcessed(path: path, contentHash: "abc123"))
        let existing = filter.processScan([old])
        #expect(!existing.historyChanged && !existing.recheck)
        let fresh = filter.observeSize(path: "/tmp/inbox/new.pdf", byteSize: 5)
        #expect(!fresh)
    }

    @Test("Only unfinished input files contribute to the waiting count")
    func pendingCountExcludesOutputAndEmptySlots() {
        var filter = WatchFolderFilter()
        let files = ["empty.pdf", "book.pdf", "book.ja.pdf", "wait.part", ".hidden.pdf"].map { name in
            WatchFolderFilter.ScannedEntry(
                fileName: name, path: "/tmp/inbox/\(name)", byteSize: name == "empty.pdf" ? 0 : 7, modificationTime: 1
            )
        }
        let first = filter.processScan(files)
        #expect(first.pendingCount == 2 && !first.historyChanged)
        let next = filter.processScan([files[0]])
        #expect(next.pendingCount == 1 && !next.historyChanged)
        let empty = filter.processScan([])
        #expect(!empty.recheck && !empty.historyChanged)
    }

    @Test("accepts regular PDFs and rejects non-PDF, hidden, temp, and browser download files")
    func fileNameEligibility() {
        #expect(WatchFolderFilter.isEligibleFileName("attention.pdf"))
        #expect(WatchFolderFilter.isEligibleFileName("Paper_2026.PDF"))
        #expect(WatchFolderFilter.isEligibleFileName("report.v2.pdf"))
        #expect(WatchFolderFilter.isEligibleFileName("spec.2026.pdf"))
        // Literally named `ja.pdf` has no base stem before `.ja`, so treat as normal input.
        #expect(WatchFolderFilter.isEligibleFileName("ja.pdf"))

        let ignored = [
            "notes.txt",
            "paper.pdf.crdownload",
            "paper.pdf.download",
            "paper.pdf.part",
            "paper.pdf.tmp",
            "paper.pdf.temp",
            "paper.pdf.partial",
            "paper.pdf.opdownload",
            "paper.pdf.filepart",
            "paper.pdf~",
            ".hidden.pdf",
            "._attention.pdf",
            ".DS_Store",
            "~$draft.pdf",
            "",
        ]
        for fileName in ignored {
            #expect(!WatchFolderFilter.isEligibleFileName(fileName), "Expected ineligible for \(fileName)")
        }

        // Direct temporary/download detector covers in-flight browser artifacts.
        #expect(WatchFolderFilter.isTemporaryOrDownloadFile("paper.pdf.download"))
        #expect(WatchFolderFilter.isTemporaryOrDownloadFile("paper.pdf.crdownload"))
        #expect(WatchFolderFilter.isTemporaryOrDownloadFile("paper.pdf.part"))
        #expect(WatchFolderFilter.isTemporaryOrDownloadFile("paper.pdf.tmp"))
        #expect(!WatchFolderFilter.isTemporaryOrDownloadFile("paper.pdf"))
    }

    @Test("picks up a browser download once renamed to .pdf")
    func downloadRenamedToPDF() {
        var filter = WatchFolderFilter()
        let tempPath = "/tmp/watch/spec.pdf.crdownload"
        let finalPath = "/tmp/watch/spec.pdf"

        #expect(filter.evaluate(path: tempPath, fileName: "spec.pdf.crdownload", byteSize: 4096) == .skipIneligible)
        #expect(filter.evaluate(path: finalPath, fileName: "spec.pdf", byteSize: 8192, modificationTime: 100.0) == .waitForStability)
        #expect(filter.evaluate(path: finalPath, fileName: "spec.pdf", byteSize: 8192, modificationTime: 100.0, contentHash: "aaa111") == .enqueue)
    }

    @Test("Excludes Perspica's actual mono and dual outputs, including collisions")
    func excludesPerspicaOutputs() {
        let source = "attention.en.pdf"
        let mono = PDFOutputName.mono(forInput: source)
        let dual = PDFOutputName.dual(forInput: source)
        let monoCollision = PDFOutputName.unique(preferred: mono) { $0 == mono }
        let dualCollision = PDFOutputName.unique(preferred: dual) { $0 == dual || $0.hasSuffix("(2).pdf") }
        for output in [mono, dual, monoCollision, dualCollision, "/tmp/watch/\(mono)", mono.uppercased()] {
            #expect(WatchFolderFilter.isPerspicaOutput(fileName: output))
            #expect(!WatchFolderFilter.isEligibleFileName(output))
        }
    }

    @Test("Language-tagged source PDFs remain eligible unless they have an actual output suffix")
    func acceptsLanguageTaggedSources() {
        for name in [
            "paper.en.pdf", "report.fr.pdf", "manual.zh-hans.PDF", "chapter.EN (12).PDF",
            "source.対訳.pdf", "original.dual.pdf", "book.ja.layered.pdf", "paper.ja (1).pdf",
            "paper.ja (02).pdf"
        ] {
            #expect(!WatchFolderFilter.isPerspicaOutput(fileName: name))
            var filter = WatchFolderFilter()
            let path = "/tmp/watch/\(name)"
            #expect(filter.evaluate(path: path, fileName: name, byteSize: 1024) == .waitForStability)
            #expect(filter.evaluate(path: path, fileName: name, byteSize: 1024) == .enqueue)
        }
    }

    @Test("requires stable positive file size before enqueueing and skips unchanged mtime/size")
    func sizeStabilityAndMtimeFastSkip() {
        var filter = WatchFolderFilter()
        let path = "/tmp/watch/paper.pdf"

        #expect(filter.evaluate(path: path, fileName: "paper.pdf", byteSize: 0) == .skipEmpty)
        #expect(filter.evaluate(path: path, fileName: "paper.pdf", byteSize: 1024, modificationTime: 10.0) == .waitForStability)
        // Still growing while writer flushes bytes.
        #expect(filter.evaluate(path: path, fileName: "paper.pdf", byteSize: 4096, modificationTime: 11.0) == .waitForStability)
        // Size unchanged on follow-up scan -> ready to enqueue.
        #expect(filter.evaluate(path: path, fileName: "paper.pdf", byteSize: 4096, modificationTime: 11.0, contentHash: "abc123") == .enqueue)

        // Lightweight mtime + size check confirms file is unchanged without hashing.
        #expect(filter.isUnchangedProcessedFile(path: path, byteSize: 4096, modificationTime: 11.0))
        #expect(!filter.isUnchangedProcessedFile(path: path, byteSize: 4096, modificationTime: 12.0))
        #expect(!filter.isUnchangedProcessedFile(path: path, byteSize: 8192, modificationTime: 11.0))

        // Subsequent scan of the same file is deduplicated.
        #expect(filter.evaluate(path: path, fileName: "paper.pdf", byteSize: 4096, modificationTime: 11.0) == .skipAlreadyProcessed)
    }

    @Test("re-translates overwritten PDF with new content while skipping touch-only updates")
    func overwriteReTranslationVsTouchOnly() {
        var filter = WatchFolderFilter()
        let path = "/tmp/watch/draft.pdf"

        // Initial version enqueued.
        #expect(filter.evaluate(path: path, fileName: "draft.pdf", byteSize: 5000, modificationTime: 100.0, contentHash: "hash_v1") == .waitForStability)
        #expect(filter.evaluate(path: path, fileName: "draft.pdf", byteSize: 5000, modificationTime: 100.0, contentHash: "hash_v1") == .enqueue)

        // Touch-only (mtime changed, identical content hash): deduplicated without re-translating.
        #expect(filter.evaluate(path: path, fileName: "draft.pdf", byteSize: 5000, modificationTime: 200.0, contentHash: "hash_v1") == .skipAlreadyProcessed)

        // Genuine overwrite (new mtime, new size, new content hash): re-translates cleanly.
        #expect(filter.evaluate(path: path, fileName: "draft.pdf", byteSize: 6200, modificationTime: 300.0, contentHash: "hash_v2") == .waitForStability)
        #expect(filter.evaluate(path: path, fileName: "draft.pdf", byteSize: 6200, modificationTime: 300.0, contentHash: "hash_v2") == .enqueue)
        #expect(filter.isUnchangedProcessedFile(path: path, byteSize: 6200, modificationTime: 300.0))
    }

    @Test("handles burst drop of 10 PDFs without duplicates on rescan")
    func burstDropOfTenPDFs() {
        var filter = WatchFolderFilter()
        let items = (1...10).map { i in
            (path: "/tmp/watch/doc_\(i).pdf", name: "doc_\(i).pdf", size: Int64(1000 * i), hash: "hash_\(i)")
        }

        // First scan observes sizes; none enqueued yet.
        for item in items {
            #expect(filter.evaluate(path: item.path, fileName: item.name, byteSize: item.size, modificationTime: 50.0) == .waitForStability)
        }

        // Second scan sees stable sizes; all 10 enqueue exactly once.
        var enqueued = 0
        for item in items {
            if filter.evaluate(path: item.path, fileName: item.name, byteSize: item.size, modificationTime: 50.0, contentHash: item.hash) == .enqueue {
                enqueued += 1
            }
        }
        #expect(enqueued == 10)

        // Third scan skips all 10 immediately.
        for item in items {
            #expect(filter.evaluate(path: item.path, fileName: item.name, byteSize: item.size, modificationTime: 50.0, contentHash: item.hash) == .skipAlreadyProcessed)
        }
    }

    @Test("streaming 64KB SHA-256 matches FileHash across multi-chunk files")
    func streamingSHA256MultiChunk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchFolderHashTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("large.pdf")
        // 200 KB spans more than three 64 KB chunks.
        let byteCount = 200 * 1024
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for index in 0..<byteCount {
            bytes[index] = UInt8(truncatingIfNeeded: index * 31 + 7)
        }
        let payload = Data(bytes)
        try payload.write(to: fileURL)

        let streamed = try WatchFolderFilter.streamingSHA256(ofFileAt: fileURL)
        let baseline = try FileHash.sha256(ofFileAt: fileURL)
        #expect(streamed == baseline)
        #expect(streamed.count == 64)
    }

    @Test("persisted bounded LRU prevents re-translation after restart and evicts oldest records")
    func persistenceAndBoundedLRU() throws {
        var session1 = WatchFolderFilter(maxRecords: 2)
        let pathA = "/tmp/watch/a.pdf"
        let pathB = "/tmp/watch/b.pdf"
        let pathC = "/tmp/watch/c.pdf"

        #expect(session1.evaluate(path: pathA, fileName: "a.pdf", byteSize: 100, modificationTime: 1, contentHash: "hash_a") == .waitForStability)
        #expect(session1.evaluate(path: pathA, fileName: "a.pdf", byteSize: 100, modificationTime: 1, contentHash: "hash_a") == .enqueue)

        #expect(session1.evaluate(path: pathB, fileName: "b.pdf", byteSize: 200, modificationTime: 2, contentHash: "hash_b") == .waitForStability)
        #expect(session1.evaluate(path: pathB, fileName: "b.pdf", byteSize: 200, modificationTime: 2, contentHash: "hash_b") == .enqueue)

        // Adding a third item evicts the oldest record (`a.pdf`) from the 2-item LRU.
        #expect(session1.evaluate(path: pathC, fileName: "c.pdf", byteSize: 300, modificationTime: 3, contentHash: "hash_c") == .waitForStability)
        #expect(session1.evaluate(path: pathC, fileName: "c.pdf", byteSize: 300, modificationTime: 3, contentHash: "hash_c") == .enqueue)

        let exported = try #require(session1.exportJSON())
        #expect(session1.exportRecords().count == 2)
        #expect(session1.exportRecords().map(\.contentHash) == ["hash_b", "hash_c"])

        // Simulate app restart with a fresh WatchFolderFilter restored from JSON.
        var session2 = WatchFolderFilter(maxRecords: 2)
        session2.restoreJSON(exported)

        // Previously translated files (`b.pdf` and `c.pdf`) are skipped immediately by stamp or hash.
        #expect(session2.isUnchangedProcessedFile(path: pathB, byteSize: 200, modificationTime: 2))
        #expect(session2.evaluate(path: pathB, fileName: "b.pdf", byteSize: 200, modificationTime: 2) == .skipAlreadyProcessed)
        #expect(session2.evaluate(path: "/tmp/watch/c-copy.pdf", fileName: "c-copy.pdf", byteSize: 300, modificationTime: 9, contentHash: "HASH_C") == .skipAlreadyProcessed)
    }

    @Test("deduplicates seeded paths and identical content hashes across paths")
    func deduplicationAndPruning() {
        var filter = WatchFolderFilter()
        filter.seedExistingPaths(["/tmp/watch/existing.pdf"])

        #expect(filter.evaluate(path: "/tmp/watch/existing.pdf", fileName: "existing.pdf", byteSize: 2048) == .skipAlreadyProcessed)

        let first = "/tmp/watch/new.pdf"
        #expect(filter.evaluate(path: first, fileName: "new.pdf", byteSize: 2048) == .waitForStability)
        #expect(filter.evaluate(path: first, fileName: "new.pdf", byteSize: 2048, contentHash: "DEADBEEF") == .enqueue)

        // Same content copied to a different filename should not be translated twice.
        let copy = "/tmp/watch/new-copy.pdf"
        #expect(filter.evaluate(path: copy, fileName: "new-copy.pdf", byteSize: 2048, contentHash: "deadbeef") == .skipAlreadyProcessed)

        // Pruning removed files frees the path for a brand-new PDF with a different hash.
        filter.pruneMissingPaths(existingPaths: [])
        #expect(filter.evaluate(path: first, fileName: "new.pdf", byteSize: 3000) == .waitForStability)
        #expect(filter.evaluate(path: first, fileName: "new.pdf", byteSize: 3000, contentHash: "cafebabe") == .enqueue)
    }

    @Test("APFS getattrlistbulk scanner skips hidden files and directories while matching FileManager sizes")
    func bulkDirectoryScanCorrectness() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchFolderBulkScan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try Data(repeating: 0x41, count: 1234).write(to: tempDir.appendingPathComponent("alpha.pdf"))
        try Data(repeating: 0x42, count: 4096).write(to: tempDir.appendingPathComponent("beta.pdf"))
        try Data(repeating: 0x43, count: 99).write(to: tempDir.appendingPathComponent(".hidden.pdf"))
        var hidden = tempDir.appendingPathComponent("finder-hidden.pdf")
        try Data("hidden".utf8).write(to: hidden)
        var flags = URLResourceValues()
        flags.isHidden = true
        try hidden.setResourceValues(flags)
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("subfolder", isDirectory: true),
            withIntermediateDirectories: true
        )

        let scanned = try #require(WatchFolderFilter.scanDirectoryBulk(at: tempDir))
        let byName = Dictionary(uniqueKeysWithValues: scanned.map { ($0.fileName, $0) })
        #expect(byName.count == 2)
        #expect(byName["alpha.pdf"]?.byteSize == 1234)
        #expect(byName["beta.pdf"]?.byteSize == 4096)
        #expect(byName[".hidden.pdf"] == nil)
        #expect(byName["subfolder"] == nil)
        #expect((byName["alpha.pdf"]?.modificationTime ?? 0) > 1_000_000_000)
    }

    @Test("low-level benchmark: 16 MB F_NOCACHE ARMv8 SHA-256 streaming and 200-file APFS getattrlistbulk scan")
    func watchFolderLowLevelBenchmark() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchFolderBench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. 16 MB F_NOCACHE ARMv8 SHA-256 streaming throughput.
        let largeURL = tempDir.appendingPathComponent("large_16mb.pdf")
        let sizeBytes = 16 * 1024 * 1024
        var chunk = Data(count: 64 * 1024)
        chunk.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<raw.count {
                ptr[i] = UInt8(truncatingIfNeeded: i &* 37 &+ 13)
            }
        }
        FileManager.default.createFile(atPath: largeURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: largeURL)
        for _ in 0..<(sizeBytes / chunk.count) {
            try handle.write(contentsOf: chunk)
        }
        try handle.close()

        let hashStart = ContinuousClock.now
        let digest = try WatchFolderFilter.streamingSHA256(ofFileAt: largeURL)
        let hashElapsed = ContinuousClock.now - hashStart
        let hashMs = Double(hashElapsed.components.seconds) * 1000.0
            + Double(hashElapsed.components.attoseconds) / 1e15
        let mbPerSec = (16.0 / max(hashMs / 1000.0, 1e-6))
        #expect(digest.count == 64)

        // 2. 200-file APFS getattrlistbulk directory scan.
        let scanDir = tempDir.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
        let sample = Data(repeating: 0x25, count: 256)
        for i in 0..<200 {
            try sample.write(to: scanDir.appendingPathComponent("paper_\(i).pdf"))
        }

        let scanIterations = 20
        let scanStart = ContinuousClock.now
        var scannedCount = 0
        for _ in 0..<scanIterations {
            scannedCount = WatchFolderFilter.scanDirectoryBulk(at: scanDir)?.count ?? 0
        }
        let scanElapsed = ContinuousClock.now - scanStart
        let scanMsTotal = Double(scanElapsed.components.seconds) * 1000.0
            + Double(scanElapsed.components.attoseconds) / 1e15
        let scanAvgMs = scanMsTotal / Double(scanIterations)
        #expect(scannedCount == 200)

        print(String(
            format: "[BENCH][WatchFolder] 16MB F_NOCACHE SHA256: %.3f ms (%.1f MB/s) | 200-file getattrlistbulk: %.3f ms/scan (%.2f us/file)",
            hashMs,
            mbPerSec,
            scanAvgMs,
            (scanAvgMs * 1000.0) / 200.0
        ))
    }
}
