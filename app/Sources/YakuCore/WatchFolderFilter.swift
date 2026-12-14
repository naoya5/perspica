import CryptoKit
import Darwin
import Foundation
import os

/// Pure filtering, loop-prevention, streaming SHA-256 hashing, stability tracking,
/// and persistent bounded-LRU deduplication for the PDF watch folder.
///
/// Runs without UI dependencies so every edge case (hidden/temp/browser download
/// files, Perspica's own translated/dual/layered outputs, growing writes,
/// overwritten files with updated mtime, mtime/size fast skips, and restart
/// persistence) is unit-tested directly.
public struct WatchFolderFilter: Sendable {
    /// Outcome of evaluating a file observed in the watched directory.
    public enum Decision: Sendable, Equatable {
        case enqueue
        case waitForStability
        case skipIneligible
        case skipEmpty
        case skipAlreadyProcessed
    }

    /// Lightweight filesystem metadata used to skip re-hashing unchanged files
    /// and detect in-place overwrites.
    public struct FileStamp: Sendable, Equatable {
        public let byteSize: Int64
        public let modificationTime: TimeInterval

        public init(byteSize: Int64, modificationTime: TimeInterval) {
            self.byteSize = byteSize
            self.modificationTime = modificationTime
        }
    }

    /// Persisted deduplication record stored in a bounded LRU cache across restarts.
    public struct ProcessedRecord: Sendable, Equatable, Codable {
        public let path: String
        public let contentHash: String
        public let byteSize: Int64
        public let modificationTime: TimeInterval
        public let recordedAt: TimeInterval

        public init(
            path: String,
            contentHash: String,
            byteSize: Int64 = 0,
            modificationTime: TimeInterval = 0,
            recordedAt: TimeInterval = 0
        ) {
            self.path = path
            self.contentHash = contentHash
            self.byteSize = byteSize
            self.modificationTime = modificationTime
            self.recordedAt = recordedAt
        }
    }

    /// Lightweight regular-file entry returned by `scanDirectoryBulk(at:)`.
    public struct ScannedEntry: Sendable, Equatable {
        public let fileName: String
        public let path: String
        public let byteSize: Int64
        public let modificationTime: TimeInterval

        public init(fileName: String, path: String, byteSize: Int64, modificationTime: TimeInterval) {
            self.fileName = fileName
            self.path = path
            self.byteSize = byteSize
            self.modificationTime = modificationTime
        }
    }

    /// 64 KB chunk size for low-memory streaming SHA-256 hashing.
    public static let hashChunkSize = 64 * 1024
    /// Default cap for persisted processed file records.
    public static let defaultMaxRecords = 512

    private static let signposter = OSSignposter(
        subsystem: "app.perspica.yaku",
        category: "WatchFolder"
    )
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static let knownLanguageCodes: Set<String> = {
        var codes = Set(LanguageCatalog.all.map { $0.code.lowercased() })
        codes.insert("zh")
        return codes
    }()

    /// Output variant suffixes emitted by Perspica (mono, dual, layered, bilingual).
    private static let outputVariantSuffixes: Set<String> = [
        "対訳", "dual", "レイヤー", "layered", "bilingual",
    ]

    /// Extensions created by browsers and download managers while a file is in flight.
    private static let temporaryExtensions: Set<String> = [
        "download", "crdownload", "part", "tmp", "temp", "partial", "opdownload", "filepart",
    ]

    private let maxRecords: Int
    /// A fixed-length/preallocated download can change without growing.
    private var pendingStamps: [String: FileStamp] = [:]
    /// Invalid or locked PDFs are session-only. Do not continually re-open a
    /// rejected file, and never let one reserve a digest in persistent history.
    private var rejectedStamps: [String: FileStamp] = [:]
    /// Standardized paths already processed (or present before watching began).
    private var processedPaths: Set<String> = []
    /// Lightweight `(byteSize, mtime)` stamps for already-processed paths.
    private var knownStamps: [String: FileStamp] = [:]
    /// Number of live records referencing each digest. Copies can share a hash.
    private var hashCounts: [String: Int] = [:]
    /// Bounded LRU list of persisted processed records (oldest first, newest last).
    private var lruRecords: [ProcessedRecord] = []

    public init(maxRecords: Int = defaultMaxRecords) {
        self.maxRecords = max(1, maxRecords)
    }

    // MARK: - Streaming 64KB ARMv8 SHA-256 (F_NOCACHE)

    /// Computes a file's lowercase SHA-256 hex digest using POSIX `open` with
    /// macOS `F_NOCACHE` (preventing Unified Buffer Cache pollution on large PDFs),
    /// `F_RDAHEAD`, and a 16 KB page-aligned 64 KB buffer feeding ARMv8 hardware
    /// `CryptoKit.SHA256`.
    public static func streamingSHA256(ofFileAt url: URL, expected: FileStamp? = nil) throws -> String {
        let signpostID = signposter.makeSignpostID()
        let signpostState = signposter.beginInterval("StreamingSHA256", id: signpostID)
        defer { signposter.endInterval("StreamingSHA256", signpostState) }

        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw FileHash.Failure.unreadable(url.path)
        }
        defer { close(fd) }

        // A directory entry may have been replaced or changed between scan and open.
        var initial = stat()
        guard fstat(fd, &initial) == 0, (initial.st_mode & S_IFMT) == S_IFREG else {
            throw FileHash.Failure.unreadable(url.path)
        }
        if let expected {
            let mtime = TimeInterval(initial.st_mtimespec.tv_sec)
                + TimeInterval(initial.st_mtimespec.tv_nsec) / 1_000_000_000
            guard initial.st_size == expected.byteSize, abs(mtime - expected.modificationTime) < 0.000001 else {
                throw FileHash.Failure.unreadable(url.path)
            }
        }

        // Bypass macOS Unified Buffer Cache so one-shot hashing of large PDFs
        // does not evict hot app or model pages, while enabling sequential read-ahead.
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 1)

        var hasher = SHA256()
        // 16 KB alignment matches Apple Silicon VM page size for optimal DMA/readv.
        try withUnsafeTemporaryAllocation(byteCount: hashChunkSize, alignment: 16_384) { rawBuf in
            guard let base = rawBuf.baseAddress else {
                throw FileHash.Failure.unreadable(url.path)
            }
            while true {
                let bytesRead = read(fd, base, hashChunkSize)
                if bytesRead > 0 {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytesRead))
                } else if bytesRead == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw FileHash.Failure.unreadable(url.path)
                }
            }
        }

        // Check the path too: a writer can atomically replace it while the old fd is open.
        var final = stat()
        guard lstat(url.path, &final) == 0, final.st_dev == initial.st_dev,
              final.st_ino == initial.st_ino, final.st_size == initial.st_size,
              final.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec else {
            throw FileHash.Failure.unreadable(url.path)
        }
        let digest = hasher.finalize()
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { hex in
            var idx = 0
            for byte in digest {
                hex[idx] = hexDigits[Int(byte >> 4)]
                hex[idx + 1] = hexDigits[Int(byte & 0x0F)]
                idx += 2
            }
            return String(decoding: UnsafeBufferPointer(hex), as: UTF8.self)
        }
    }

    // MARK: - Low-syscall APFS bulk directory scan (`getattrlistbulk`)

    /// Scans a directory's visible regular files in minimal syscalls using
    /// macOS `getattrlistbulk`, fetching filename, type, byte size, and mtime
    /// in bulk without per-entry `stat()` or `NSURL` resource bridging.
    /// Returns `nil` if the directory cannot be opened or `getattrlistbulk` is
    /// unsupported on the underlying filesystem, allowing callers to fall back
    /// to `FileManager`.
    public static func scanDirectoryBulk(at directoryURL: URL) -> [ScannedEntry]? {
        let signpostID = signposter.makeSignpostID()
        let signpostState = signposter.beginInterval("BulkDirectoryScan", id: signpostID)
        defer { signposter.endInterval("BulkDirectoryScan", signpostState) }

        let dirPath = directoryURL.standardizedFileURL.path
        let dirFD = open(dirPath, O_RDONLY | O_DIRECTORY)
        guard dirFD >= 0 else { return nil }
        defer { close(dirFD) }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME)
            | UInt32(ATTR_CMN_FLAGS)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        let pathPrefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        let bufferSize = 32 * 1024
        var results: [ScannedEntry] = []

        let succeeded: Bool = withUnsafeTemporaryAllocation(byteCount: bufferSize, alignment: 8) { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }

            while true {
                let count = Int(getattrlistbulk(dirFD, &attrList, base, bufferSize, 0))
                if count == 0 {
                    return true
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }

                var entryPtr = base
                let end = base.advanced(by: bufferSize)
                for _ in 0..<count {
                    // Darwin packs fixed attributes on four-byte boundaries, followed by
                    // variable-length data. Reject partial layouts before reading pointers;
                    // callers can fall back to FileManager for unsupported filesystems.
                    let remaining = entryPtr.distance(to: end)
                    guard remaining >= MemoryLayout<UInt32>.size else { return false }
                    let entryLength = Int(entryPtr.loadUnaligned(as: UInt32.self))
                    let headerSize = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
                    guard entryLength >= headerSize, entryLength <= remaining else { return false }
                    defer { entryPtr = entryPtr.advanced(by: entryLength) }
                    let returned = entryPtr.loadUnaligned(
                        fromByteOffset: MemoryLayout<UInt32>.size, as: attribute_set_t.self
                    )
                    let refOffset = headerSize
                    let typeOffset = refOffset + MemoryLayout<attrreference_t>.size
                    let timeOffset = typeOffset + MemoryLayout<fsobj_type_t>.size
                    let flagsOffset = timeOffset + MemoryLayout<timespec>.size
                    let sizeOffset = flagsOffset + MemoryLayout<UInt32>.size
                    let fixedSize = sizeOffset + MemoryLayout<Int64>.size
                    guard returned.commonattr & attrList.commonattr == attrList.commonattr,
                          entryLength >= sizeOffset else { return false }
                    let objType = entryPtr.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
                    guard objType == UInt32(VREG.rawValue) else { continue }
                    guard returned.fileattr & attrList.fileattr == attrList.fileattr,
                          entryLength >= fixedSize else { return false }
                    let flags = entryPtr.loadUnaligned(fromByteOffset: flagsOffset, as: UInt32.self)
                    guard flags & UInt32(UF_HIDDEN) == 0 else { continue }
                    let ref = entryPtr.loadUnaligned(fromByteOffset: refOffset, as: attrreference_t.self)
                    let nameOffset = refOffset + Int(ref.attr_dataoffset)
                    let length = Int(ref.attr_length)
                    guard nameOffset >= fixedSize, length > 1,
                          length <= entryLength - nameOffset else { return false }
                    let start = entryPtr.advanced(by: nameOffset).assumingMemoryBound(to: UInt8.self)
                    guard start[length - 1] == 0 else { return false }
                    guard start[0] != 0x2E else { continue }
                    let ts = entryPtr.loadUnaligned(fromByteOffset: timeOffset, as: timespec.self)
                    let mtime = TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
                    let byteSize = entryPtr.loadUnaligned(fromByteOffset: sizeOffset, as: Int64.self)
                    let bytes = UnsafeBufferPointer(start: start, count: length - 1)
                    guard let fileName = String(validating: bytes, as: UTF8.self) else { return false }
                    results.append(ScannedEntry(
                        fileName: fileName,
                        path: pathPrefix + fileName,
                        byteSize: byteSize,
                        modificationTime: mtime
                    ))
                }
            }
        }

        return succeeded ? results : nil
    }

    // MARK: - Static filename checks (zero-URL fast path)

    /// Extracts the last path component without allocating a `URL`.
    @inline(__always)
    private static func basenameSlice(of fileName: String) -> Substring {
        var slice = fileName[...]
        while slice.last == "/", slice.utf8.count > 1 {
            slice = slice.dropLast()
        }
        if let slash = slice.lastIndex(of: "/") {
            return slice[slice.index(after: slash)...]
        }
        return slice
    }

    /// ASCII case-insensitive `.pdf` suffix check directly on UTF-8 bytes.
    @inline(__always)
    private static func hasPDFExtensionUTF8(_ name: Substring) -> Bool {
        let utf8 = name.utf8
        guard utf8.count >= 4 else { return false }
        let end = utf8.endIndex
        let i3 = utf8.index(before: end)
        let i2 = utf8.index(before: i3)
        let i1 = utf8.index(before: i2)
        let i0 = utf8.index(before: i1)
        return utf8[i0] == 0x2E // '.'
            && (utf8[i1] | 0x20) == 0x70 // 'p'
            && (utf8[i2] | 0x20) == 0x64 // 'd'
            && (utf8[i3] | 0x20) == 0x66 // 'f'
    }

    /// True when `fileName` is a hidden, Office lock, or browser download temporary file.
    public static func isTemporaryOrDownloadFile(_ fileName: String) -> Bool {
        let name = basenameSlice(of: fileName)
        guard !name.isEmpty else { return true }
        let utf8 = name.utf8
        let first = utf8[utf8.startIndex]
        if first == 0x2E { return true } // '.'
        if first == 0x7E, utf8.count >= 2, utf8[utf8.index(after: utf8.startIndex)] == 0x24 {
            return true // "~$"
        }
        if utf8[utf8.index(before: utf8.endIndex)] == 0x7E { return true } // '~'

        if let dot = name.lastIndex(of: ".") {
            let extStart = name.index(after: dot)
            if extStart < name.endIndex {
                let ext = name[extStart...].lowercased()
                if temporaryExtensions.contains(ext) {
                    return true
                }
            }
        }
        return false
    }

    /// True when `fileName` looks like a PDF written by Perspica itself
    /// (`*.ja.pdf`, `*.en.pdf`, `*.対訳.pdf`, `*.ja.対訳 (2).pdf`, `*.dual.pdf`,
    /// `*.ja.レイヤー.pdf`, `*.layered.pdf`, `*.bilingual.pdf`, etc.).
    public static func isPerspicaOutput(fileName: String) -> Bool {
        let name = basenameSlice(of: fileName)
        guard hasPDFExtensionUTF8(name) else { return false }

        var stem = String(name.dropLast(4))
        stem = strippingDuplicateCounter(from: stem)

        let parts = stem.split(separator: ".", omittingEmptySubsequences: false)
        // Require a non-empty base name before the suffix so a file literally
        // named `ja.pdf` or `dual.pdf` is not mistaken for a translated output.
        guard parts.count >= 2, !parts[0].isEmpty else { return false }

        let lastSuffix = parts[parts.count - 1].lowercased()
        if outputVariantSuffixes.contains(lastSuffix) {
            return true
        }
        if knownLanguageCodes.contains(lastSuffix) {
            return true
        }
        return false
    }

    /// True when `fileName` is a regular candidate PDF that should be considered
    /// for automatic translation.
    public static func isEligibleFileName(_ fileName: String) -> Bool {
        let name = basenameSlice(of: fileName)
        guard !name.isEmpty else { return false }
        // Fast UTF-8 suffix rejection eliminates non-PDFs and `.crdownload`/`.part`
        // in nanoseconds without any Foundation URL or String allocation.
        guard hasPDFExtensionUTF8(name) else { return false }
        let utf8 = name.utf8
        let first = utf8[utf8.startIndex]
        if first == 0x2E { return false }
        if first == 0x7E, utf8.count >= 2, utf8[utf8.index(after: utf8.startIndex)] == 0x24 {
            return false
        }
        guard !isPerspicaOutput(fileName: String(name)) else { return false }
        return true
    }

    /// Strips a trailing ` (N)` duplicate counter inserted by `PDFOutputName.unique`
    /// or Finder (e.g., `paper.ja (2)` -> `paper.ja`).
    private static func strippingDuplicateCounter(from stem: String) -> String {
        guard stem.hasSuffix(")"),
              let open = stem.lastIndex(of: "("),
              open > stem.startIndex else {
            return stem
        }
        let beforeOpen = stem.index(before: open)
        guard stem[beforeOpen] == " " else { return stem }
        let digitsStart = stem.index(after: open)
        let digitsEnd = stem.index(before: stem.endIndex)
        guard digitsStart < digitsEnd else { return stem }
        let digits = stem[digitsStart..<digitsEnd]
        guard digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else {
            return stem
        }
        return String(stem[..<beforeOpen])
    }

    // MARK: - Persistence (bounded LRU)

    /// Returns the bounded LRU list of processed records suitable for persistence.
    public func exportRecords() -> [ProcessedRecord] {
        lruRecords
    }

    /// Encodes the bounded LRU records to compact JSON data.
    public func exportJSON() -> Data? {
        try? JSONEncoder().encode(lruRecords)
    }

    /// Restores previously persisted records so existing translated PDFs are not
    /// re-translated after an app restart.
    public mutating func restoreRecords(_ records: [ProcessedRecord]) {
        self = Self(maxRecords: maxRecords)
        // Walk newest first to collapse repeated paths without an O(n²) LRU replay.
        for record in records.suffix(maxRecords).reversed() {
            let path = Self.normalizePath(record.path)
            guard processedPaths.insert(path).inserted else { continue }
            let hash = record.contentHash.lowercased()
            appendRecord(path: path, hash: hash, byteSize: record.byteSize,
                         modificationTime: record.modificationTime, recordedAt: record.recordedAt)
        }
        lruRecords.reverse()
    }

    /// Restores previously persisted JSON data produced by `exportJSON()`.
    public mutating func restoreJSON(_ data: Data) {
        guard let decoded = try? JSONDecoder().decode([ProcessedRecord].self, from: data) else {
            return
        }
        restoreRecords(decoded)
    }

    // MARK: - Stateful tracking

    /// Records paths already present in the folder when watching starts so
    /// pre-existing PDFs are not bulk-translated on toggle.
    public mutating func seedExistingPaths(_ paths: [String], stamps: [String: FileStamp] = [:]) {
        for path in paths {
            let normalized = Self.normalizePath(path)
            processedPaths.insert(normalized)
            if let stamp = stamps[path] ?? stamps[normalized] {
                knownStamps[normalized] = stamp
            }
        }
    }

    /// Lightweight pre-check: returns `true` when `path` was already processed
    /// with the exact same `(byteSize, modificationTime)` stamp, avoiding any
    /// disk read or SHA-256 computation.
    public func isUnchangedProcessedFile(
        path: String,
        byteSize: Int64,
        modificationTime: TimeInterval
    ) -> Bool {
        let normalized = Self.normalizePath(path)
        guard processedPaths.contains(normalized),
              let stamp = knownStamps[normalized] else {
            return false
        }
        return stamp.byteSize == byteSize
            && stamp.modificationTime == modificationTime
    }

    /// Detects an in-place overwrite of an already-processed path (changed
    /// `byteSize` or `modificationTime`). Clears the stale path lock so the
    /// overwritten PDF can go through stability and SHA-256 verification.
    /// Returns `true` if a stale path entry was invalidated for re-evaluation.
    @discardableResult
    public mutating func invalidateIfModified(
        path: String,
        byteSize: Int64,
        modificationTime: TimeInterval
    ) -> Bool {
        let normalized = Self.normalizePath(path)
        guard processedPaths.contains(normalized),
              let stamp = knownStamps[normalized] else {
            return false
        }
        let changed = stamp.byteSize != byteSize
            || stamp.modificationTime != modificationTime
        guard changed else { return false }
        processedPaths.remove(normalized)
        knownStamps.removeValue(forKey: normalized)
        return true
    }

    public func isAlreadyProcessed(path: String, contentHash: String? = nil) -> Bool {
        if processedPaths.contains(Self.normalizePath(path)) {
            return true
        }
        if let hash = contentHash?.lowercased(), !hash.isEmpty, hashCounts[hash] != nil {
            return true
        }
        return false
    }

    public mutating func markProcessed(
        path: String,
        contentHash: String? = nil,
        byteSize: Int64 = 0,
        modificationTime: TimeInterval = 0,
        recordedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        let normalized = Self.normalizePath(path)
        let normalizedHash = contentHash?.lowercased() ?? ""

        processedPaths.insert(normalized)
        pendingStamps.removeValue(forKey: normalized)
        if let index = lruRecords.firstIndex(where: { $0.path == normalized }) {
            releaseHash(lruRecords.remove(at: index).contentHash)
        } else if lruRecords.count == maxRecords {
            releaseHash(lruRecords.removeFirst().contentHash)
        }
        appendRecord(path: normalized, hash: normalizedHash, byteSize: byteSize,
                     modificationTime: modificationTime, recordedAt: recordedAt)
    }

    private mutating func appendRecord(
        path: String, hash: String, byteSize: Int64, modificationTime: TimeInterval, recordedAt: TimeInterval
    ) {
        knownStamps[path] = byteSize > 0 ? FileStamp(byteSize: byteSize, modificationTime: modificationTime) : nil
        if !hash.isEmpty { hashCounts[hash, default: 0] += 1 }
        lruRecords.append(ProcessedRecord(
            path: path, contentHash: hash, byteSize: byteSize,
            modificationTime: modificationTime, recordedAt: recordedAt
        ))
    }

    private mutating func releaseHash(_ hash: String) {
        guard let count = hashCounts[hash] else { return }
        hashCounts[hash] = count > 1 ? count - 1 : nil
    }

    /// A stamp must be stable on consecutive scans, including mtime when available.
    public mutating func observeSize(path: String, byteSize: Int64, modificationTime: TimeInterval = 0) -> Bool {
        let normalized = Self.normalizePath(path)
        guard byteSize > 0 else {
            pendingStamps.removeValue(forKey: normalized)
            return false
        }
        let next = FileStamp(byteSize: byteSize, modificationTime: modificationTime)
        if pendingStamps[normalized] == next { return true }
        pendingStamps[normalized] = next
        return false
    }

    /// Evaluates a candidate file through eligibility, mtime/size overwrite
    /// detection, deduplication, and size stability checks. Marks the file
    /// processed when returning `.enqueue`.
    public mutating func evaluate(
        path: String,
        fileName: String,
        byteSize: Int64,
        modificationTime: TimeInterval? = nil,
        contentHash: String? = nil
    ) -> Decision {
        guard Self.isEligibleFileName(fileName) else {
            return .skipIneligible
        }
        if let mtime = modificationTime {
            if isUnchangedProcessedFile(path: path, byteSize: byteSize, modificationTime: mtime) {
                return .skipAlreadyProcessed
            }
            // If an existing file was overwritten in place (mtime or size changed),
            // unlock the path so stability + content hash can re-verify it.
            invalidateIfModified(path: path, byteSize: byteSize, modificationTime: mtime)
        }
        if isAlreadyProcessed(path: path) {
            return .skipAlreadyProcessed
        }
        if let hash = contentHash?.lowercased(), !hash.isEmpty, hashCounts[hash] != nil {
            markProcessed(path: path, contentHash: hash, byteSize: byteSize, modificationTime: modificationTime ?? 0)
            return .skipAlreadyProcessed
        }
        guard byteSize > 0 else {
            pendingStamps.removeValue(forKey: Self.normalizePath(path))
            return .skipEmpty
        }
        guard observeSize(path: path, byteSize: byteSize, modificationTime: modificationTime ?? 0) else {
            return .waitForStability
        }

        markProcessed(
            path: path,
            contentHash: contentHash,
            byteSize: byteSize,
            modificationTime: modificationTime ?? 0
        )
        return .enqueue
    }

    /// Start with the scanner's canonical paths, not the previous session's.
    /// Keep the bounded digest history, but do not hash or enqueue the inbox.
    package mutating func seedScan(_ entries: [ScannedEntry]) {
        processedPaths.removeAll(keepingCapacity: true)
        knownStamps.removeAll(keepingCapacity: true)
        pendingStamps.removeAll(keepingCapacity: true)
        rejectedStamps.removeAll(keepingCapacity: true)
        for entry in entries where Self.isEligibleFileName(entry.fileName) {
            processedPaths.insert(entry.path)
            knownStamps[entry.path] = FileStamp(byteSize: entry.byteSize, modificationTime: entry.modificationTime)
        }
    }

    package struct ScanResult: Sendable {
        package fileprivate(set) var detected: [URL] = []
        package fileprivate(set) var pendingCount = 0
        package fileprivate(set) var duplicateCount = 0
        package fileprivate(set) var rejectedCount = 0
        package var recheck: Bool { pendingCount > 0 }
        package var historyChanged: Bool { !detected.isEmpty || duplicateCount > 0 }
    }

    /// The scanner builds absolute paths from one standardized directory. Intersect
    /// those keys directly; avoid URL normalization and sorting for unchanged rows.
    /// The first stable copy in natural filename order wins when digests coincide.
    package mutating func processScan(
        _ entries: [ScannedEntry],
        retryRejected: Bool = false,
        validate: (URL) -> Bool = { _ in true }
    ) -> ScanResult {
        if retryRejected { rejectedStamps.removeAll(keepingCapacity: true) }
        var existing = Set<String>()
        existing.reserveCapacity(entries.count)
        var ready: [ScannedEntry] = []
        var result = ScanResult()
        for entry in entries {
            let path = entry.path
            if let known = knownStamps[path], known.byteSize == entry.byteSize,
               known.modificationTime == entry.modificationTime {
                existing.insert(path)
                continue
            }
            guard Self.isEligibleFileName(entry.fileName) else { continue }
            existing.insert(path)
            if let rejected = rejectedStamps[path] {
                if rejected.byteSize == entry.byteSize && rejected.modificationTime == entry.modificationTime {
                    continue
                }
                rejectedStamps.removeValue(forKey: path)
            }
            invalidateIfModified(path: path, byteSize: entry.byteSize, modificationTime: entry.modificationTime)
            guard !isAlreadyProcessed(path: path) else { continue }
            if observeSize(path: path, byteSize: entry.byteSize, modificationTime: entry.modificationTime) {
                ready.append(entry)
            } else {
                result.pendingCount += 1
            }
        }
        pruneNormalizedPaths(existing)
        ready.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }

        for entry in ready {
            let url = URL(fileURLWithPath: entry.path, isDirectory: false)
            let expected = FileStamp(byteSize: entry.byteSize, modificationTime: entry.modificationTime)
            guard let hash = try? Self.streamingSHA256(ofFileAt: url, expected: expected) else {
                // A failed read is not a processed PDF. Require a fresh pair of scans.
                pendingStamps.removeValue(forKey: entry.path)
                result.pendingCount += 1
                continue
            }
            if hashCounts[hash] == nil {
                guard validate(url) else {
                    rejectedStamps[entry.path] = expected
                    pendingStamps.removeValue(forKey: entry.path)
                    continue
                }
                result.detected.append(url)
            } else {
                result.duplicateCount += 1
            }
            markProcessed(path: entry.path, contentHash: hash, byteSize: entry.byteSize,
                          modificationTime: entry.modificationTime)
        }
        result.rejectedCount = rejectedStamps.count
        return result
    }

    /// Drops path-based tracking for files that have been removed from the
    /// watched folder while keeping content hashes so identical copies are still
    /// deduplicated.
    public mutating func pruneMissingPaths(existingPaths: Set<String>) {
        pruneNormalizedPaths(Set(existingPaths.map(Self.normalizePath)))
    }

    private mutating func pruneNormalizedPaths(_ normalized: Set<String>) {
        pendingStamps = pendingStamps.filter { normalized.contains($0.key) }
        rejectedStamps = rejectedStamps.filter { normalized.contains($0.key) }
        processedPaths = processedPaths.intersection(normalized)
        knownStamps = knownStamps.filter { normalized.contains($0.key) }
    }

    private static func normalizePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
