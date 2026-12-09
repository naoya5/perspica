import Foundation
import YakuCore

enum AppDataMigration {
    static func run() throws {
        guard !AppPaths.isUsingDataDirectory else { return }
        let fileManager = FileManager.default
        let legacySupport = AppPaths.legacySupportDirectory
        let legacyLogs = AppPaths.legacyLogsDirectory
        let hasLegacySupport = fileManager.fileExists(atPath: legacySupport.path)
        let hasLegacyLogs = fileManager.fileExists(atPath: legacyLogs.path)
        guard hasLegacySupport || hasLegacyLogs else { return }

        if hasLegacySupport {
            let storeNames: Set<String> = [
                "Yaku.store", "Yaku.store-wal", "Yaku.store-shm", "Yaku.store-journal",
                "Yaku.store_SUPPORT", ".Yaku.store_SUPPORT",
            ]
            let renaming = Dictionary(uniqueKeysWithValues: storeNames.map {
                ($0, $0.replacingOccurrences(of: "Yaku.store", with: "Perspica.store"))
            })
            try LegacyDataMigration.moveDirectory(
                from: legacySupport,
                to: AppPaths.standardSupportDirectory,
                renaming: renaming,
                // A virtual environment's scripts contain absolute paths. Leave
                // the obsolete Python environment at the old path as a backup.
                excluding: ["Yaku.lock", "pdf-worker", "engine.pid", "engine-watchdog.pid", "engine-watchdog.sh"],
                storeNames: storeNames
            )
        }
        if hasLegacyLogs {
            try LegacyDataMigration.moveDirectory(
                from: legacyLogs,
                to: AppPaths.logsDirectory
            )
        }
    }
}
