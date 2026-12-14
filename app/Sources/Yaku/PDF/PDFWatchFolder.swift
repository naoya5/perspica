import AppKit
import Darwin
import Foundation
import Observation
import os
import YakuCore

/// Watches a user-selected directory for newly dropped PDFs and forwards them
/// to `PDFQueue` via kqueue, with bounded retries while writes settle.
@MainActor
@Observable
final class PDFWatchFolder {
    enum Status: Equatable {
        case starting
        case watching
        case stopped
        case missingFolder
        case invalidFolder
        case permissionDenied
    }

    enum ScanStatus: Equatable {
        case idle
        case checking
        case waiting(Int)
        case incomplete(Int)
        case failed
        case finished(Date)
    }

    /// Already validated off the main actor. Delivered in natural filename order.
    @ObservationIgnored var onPDFDetected: ((PDFIntake.Accepted) -> Void)?

    private(set) var status: Status = .stopped
    private(set) var activePath: String = ""
    private(set) var detectedCount: Int = 0
    private(set) var lastDetectedFileName: String?
    private(set) var duplicateCount = 0
    private(set) var rejectedCount = 0
    private(set) var scanStatus: ScanStatus = .idle

    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var generation = 0

    /// Starts, restarts, or stops watching based on the current settings.
    func configure(enabled: Bool, folderPath: String) {
        let trimmed = folderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled else {
            stop(newStatus: .stopped)
            return
        }
        guard !trimmed.isEmpty else {
            stop(newStatus: .missingFolder)
            return
        }

        let expanded = (folderPath as NSString).expandingTildeInPath
        let directoryURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let standardized = directoryURL.path
        if activePath == standardized, watcher != nil {
            return
        }

        stop(newStatus: .stopped)

        // A previous folder may still have work queued on its serial queue.
        let owner = generation
        let newWatcher = DirectoryWatcher(
            directoryURL: directoryURL,
            onScan: { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == owner else { return }
                    guard let event else {
                        self.scanStatus = .failed
                        return
                    }
                    let scan = event.scan
                    if let json = event.history {
                        AppSettings.shared.pdfWatchFolderHistory = json
                    }
                    self.scanStatus = scan.recheck
                        ? (event.retrying ? .waiting(scan.pendingCount) : .incomplete(scan.pendingCount))
                        : .finished(Date())
                    self.rejectedCount = scan.rejectedCount
                    if scan.duplicateCount > 0 { self.duplicateCount += scan.duplicateCount }
                    guard !scan.detected.isEmpty else { return }
                    self.detectedCount += scan.detected.count
                    self.lastDetectedFileName = scan.detected.last?.lastPathComponent
                    AppLog.write("watch-folder: detected \(scan.detected.count) PDF(s)")
                    for input in event.accepted { self.onPDFDetected?(input) }
                }
            },
            onDirectoryInvalidated: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == owner else { return }
                    AppLog.write("watch-folder: watched directory was removed or revoked")
                    self.stop(newStatus: .invalidFolder)
                }
            }
        )
        watcher = newWatcher
        activePath = standardized
        status = .starting
        newWatcher.start(history: AppSettings.shared.pdfWatchFolderHistory) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.generation == owner else { return }
                switch result {
                case .started:
                    self.status = .watching
                    AppLog.content("watch-folder: watching \(standardized)")
                case .permissionDenied:
                    self.stop(newStatus: .permissionDenied)
                case .failed:
                    self.stop(newStatus: .invalidFolder)
                }
            }
        }
    }

    /// Triggers an immediate scan of the watched folder (e.g. from Settings UI).
    func scanNow() {
        guard status == .watching, scanStatus != .checking, let watcher else { return }
        scanStatus = .checking
        watcher.scanNow()
    }

    /// Opens the watched folder in Finder.
    func openInFinder(fallbackPath: String = "") {
        let raw = activePath.isEmpty ? fallbackPath : activePath
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (raw as NSString).expandingTildeInPath
        NSWorkspace.shared.open(URL(fileURLWithPath: expanded, isDirectory: true))
    }

    /// Stops monitoring and releases the directory file descriptor.
    func stop() {
        stop(newStatus: .stopped)
    }

    private func stop(newStatus: Status) {
        generation &+= 1
        if watcher != nil || !activePath.isEmpty {
            watcher?.stop()
            watcher = nil
            if !activePath.isEmpty {
                AppLog.content("watch-folder: stopped watching \(activePath)")
            }
            activePath = ""
        }
        detectedCount = 0
        duplicateCount = 0
        rejectedCount = 0
        lastDetectedFileName = nil
        scanStatus = .idle
        status = newStatus
    }
}

/// Low-overhead kqueue directory watcher running entirely on a private serial queue.
private final class DirectoryWatcher: @unchecked Sendable {
    enum StartResult: Sendable {
        case started
        case permissionDenied
        case failed
    }

    private static let debounceInterval: TimeInterval = 0.5
    private static let stabilityInterval: TimeInterval = 0.7
    private static let maxStabilityRetries = 12
    private static let signposter = OSSignposter(
        subsystem: "app.perspica.yaku",
        category: "WatchFolder"
    )

    struct ScanEvent: Sendable {
        let scan: WatchFolderFilter.ScanResult
        let accepted: [PDFIntake.Accepted]
        let retrying: Bool
        let history: String?
    }

    private let queue = DispatchQueue(label: "app.perspica.watch-folder", qos: .utility)
    private let directoryURL: URL
    private let onScan: @Sendable (ScanEvent?) -> Void
    private let onDirectoryInvalidated: @Sendable () -> Void

    private var source: DispatchSourceFileSystemObject?
    private var scanWorkItem: DispatchWorkItem?
    private var filter = WatchFolderFilter()
    private var stabilityRetries = 0
    private var isStopped = false

    init(
        directoryURL: URL,
        onScan: @escaping @Sendable (ScanEvent?) -> Void,
        onDirectoryInvalidated: @escaping @Sendable () -> Void
    ) {
        self.directoryURL = directoryURL
        self.onScan = onScan
        self.onDirectoryInvalidated = onDirectoryInvalidated
    }

    deinit {
        source?.cancel()
    }

    /// Directory I/O and restoring the bounded digest history never block Settings.
    func start(history: String, completion: @escaping @Sendable (StartResult) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            if !history.isEmpty { self.filter.restoreJSON(Data(history.utf8)) }
            completion(self.startMonitoring())
        }
    }

    private func startMonitoring() -> StartResult {
        let fd = open(directoryURL.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == EACCES || err == EPERM {
                return .permissionDenied
            }
            return .failed
        }

        // The configured path must still resolve to the vnode we opened.
        guard watchedDirectoryMatches(fd) else {
            close(fd)
            return .failed
        }
        guard let initialEntries = Self.scanVisibleRegularFiles(in: directoryURL) else {
            close(fd)
            return FileManager.default.isReadableFile(atPath: directoryURL.path) ? .failed : .permissionDenied
        }
        guard watchedDirectoryMatches(fd) else {
            close(fd)
            return .failed
        }
        filter.seedScan(initialEntries)

        let dispatchSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .delete, .revoke],
            queue: queue
        )
        // Catch drops between the initial snapshot and kqueue registration.
        dispatchSource.setRegistrationHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            self.scheduleScan(after: Self.debounceInterval)
        }
        dispatchSource.setEventHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            guard let flags = self.source?.data else { return }
            if !flags.isDisjoint(with: [.delete, .rename, .revoke]) {
                self.invalidateDirectory()
                return
            }
            self.stabilityRetries = 0
            self.scheduleScan(after: Self.debounceInterval)
        }
        dispatchSource.setCancelHandler {
            close(fd)
        }
        source = dispatchSource
        dispatchSource.resume()
        return .started
    }

    func scanNow() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.scanWorkItem?.cancel()
            self.stabilityRetries = 0
            self.scanDirectory(retryRejected: true)
        }
    }

    func stop() {
        // PDFWatchFolder already rejects callbacks from this generation. The
        // main actor need not wait on an in-flight read from a slow volume.
        queue.async { [self] in
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        isStopped = true
        scanWorkItem?.cancel()
        scanWorkItem = nil
        source?.cancel()
        source = nil
    }

    private func invalidateDirectory() {
        stopOnQueue()
        onDirectoryInvalidated()
    }

    /// kqueue tracks an inode; enumeration opens a path. A replaced
    /// parent or a retargeted symlink need not emit an event on our inode.
    private func watchedDirectoryMatches(_ fd: Int32) -> Bool {
        var watched = stat()
        var current = stat()
        return fstat(fd, &watched) == 0
            && stat(directoryURL.path, &current) == 0
            && watched.st_dev == current.st_dev && watched.st_ino == current.st_ino
    }

    private func scheduleScan(after delay: TimeInterval) {
        scanWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.scanDirectory()
        }
        scanWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private static func scanVisibleRegularFiles(in directoryURL: URL) -> [WatchFolderFilter.ScannedEntry]? {
        if let bulk = WatchFolderFilter.scanDirectoryBulk(at: directoryURL) {
            return bulk
        }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var fallback: [WatchFolderFilter.ScannedEntry] = []
        fallback.reserveCapacity(urls.count)
        for url in urls {
            guard let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            ), values.isRegularFile == true else {
                continue
            }
            fallback.append(WatchFolderFilter.ScannedEntry(
                fileName: url.lastPathComponent,
                path: url.path,
                byteSize: Int64(values.fileSize ?? 0),
                modificationTime: values.contentModificationDate?.timeIntervalSince1970 ?? 0
            ))
        }
        return fallback
    }

    private func scanDirectory(retryRejected: Bool = false) {
        guard !isStopped, let fd = source?.handle else { return }
        guard watchedDirectoryMatches(fd) else {
            invalidateDirectory()
            return
        }

        let signpostID = Self.signposter.makeSignpostID()
        let signpostState = Self.signposter.beginInterval("WatchDirectoryScan", id: signpostID)
        defer { Self.signposter.endInterval("WatchDirectoryScan", signpostState) }

        // Do not treat an unreadable directory as empty: that would forget
        // previously seeded PDFs and enqueue all of them on the next scan.
        var accepted: [PDFIntake.Accepted] = []
        let entries = Self.scanVisibleRegularFiles(in: directoryURL)
        guard watchedDirectoryMatches(fd) else {
            invalidateDirectory()
            return
        }
        let scan = entries.map { entries in
            filter.processScan(entries, retryRejected: retryRejected) { url in
                guard case .accepted(let input) = PDFIntake.validate(url) else { return false }
                accepted.append(input)
                return true
            }
        }
        // No detection or dedup state escapes if the path changed while hashing.
        guard watchedDirectoryMatches(fd) else {
            invalidateDirectory()
            return
        }
        let retrying = (scan?.recheck ?? true) && stabilityRetries < Self.maxStabilityRetries
        if let scan {
            let history = scan.historyChanged ? filter.exportJSON().map { String(decoding: $0, as: UTF8.self) } : nil
            onScan(ScanEvent(scan: scan, accepted: accepted, retrying: retrying, history: history))
        } else {
            onScan(nil)
        }
        if retrying {
            stabilityRetries += 1
            scheduleScan(after: Self.stabilityInterval)
        } else {
            stabilityRetries = 0
        }
    }
}
