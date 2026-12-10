import Foundation

/// Removes the URL cache that builds before 2026-11-09 left behind: every
/// streamed translation, written by `URLSession.shared` to the app's folder in
/// `~/Library/Caches`. The engine client no longer writes there, so this only
/// ever deletes old data.
enum URLCacheLeftovers {
    private static let names = ["Cache.db", "Cache.db-shm", "Cache.db-wal", "fsCachedData"]

    /// The bundled app caches under its bundle identifier; the bare release
    /// binary under its process name.
    private static let folders: [URL] = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return []
        }
        let owners = Set([
            Bundle.main.bundleIdentifier, ProcessInfo.processInfo.processName,
            "app.perspica", "dev.naoya.yaku", "Yaku",
        ].compactMap { $0 })
        return owners.map { caches.appendingPathComponent($0) }
    }()

    /// Does nothing under `--data-dir`, which must not touch the user's files.
    /// Returns false when a leftover item exists and could not be removed.
    @discardableResult
    static func remove() -> Bool {
        guard !AppPaths.isUsingDataDirectory else { return true }
        let fileManager = FileManager.default
        var removed = 0
        var failed = 0
        for folder in folders {
            guard fileManager.fileExists(atPath: folder.path) else { continue }
            for name in names {
                let url = folder.appendingPathComponent(name)
                guard fileManager.fileExists(atPath: url.path) else { continue }
                if (try? fileManager.removeItem(at: url)) != nil { removed += 1 } else { failed += 1 }
            }
        }
        if removed > 0 { AppLog.write("url cache: removed \(removed) leftover item(s)") }
        if failed > 0 { AppLog.write("url cache: could not remove \(failed) item(s)") }
        return failed == 0
    }
}
