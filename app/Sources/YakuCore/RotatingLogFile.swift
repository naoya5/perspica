import Foundation

/// A bounded byte log. The caller serializes access across append/rotate/clear.
/// Writes are split before rotation, including a single oversized pipe read.
public enum RotatingLogFile {
    public static let maximumBytes: UInt64 = 5 * 1024 * 1024
    public static let keptFiles = 3

    public static func archive(of url: URL, index: Int) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(index)")
    }

    private static func fileSize(_ url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (attrs[.size] as? UInt64) ?? 0
    }

    private static func rotate(_ url: URL) throws {
        let manager = FileManager.default
        let oldest = archive(of: url, index: keptFiles - 1)
        if manager.fileExists(atPath: oldest.path) { try manager.removeItem(at: oldest) }
        for index in stride(from: keptFiles - 2, through: 1, by: -1) {
            let from = archive(of: url, index: index)
            if manager.fileExists(atPath: from.path) {
                try manager.moveItem(at: from, to: archive(of: url, index: index + 1))
            }
        }
        if manager.fileExists(atPath: url.path) {
            try manager.moveItem(at: url, to: archive(of: url, index: 1))
        }
    }

    /// Migrate a log left oversized by an older version without an unbounded
    /// allocation. Only the newest three files' worth remains, as on append.
    public static func rotateIfNeeded(_ url: URL) throws {
        guard let count = fileSize(url), count > maximumBytes else { return }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let maxKept = maximumBytes * UInt64(keptFiles)
        try input.seek(toOffset: count > maxKept ? count - maxKept : 0)
        // The read handle keeps the old inode alive after unlinking.
        try FileManager.default.removeItem(at: url)

        var currentCount: UInt64 = 0
        var output: FileHandle? = try openForAppend(url)
        defer { try? output?.close() }

        while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
            var offset = 0
            while offset < data.count {
                if currentCount >= maximumBytes {
                    try output?.close()
                    output = nil
                    try rotate(url)
                    currentCount = 0
                    output = try openForAppend(url)
                }
                let length = min(data.count - offset, Int(maximumBytes - currentCount))
                let slice = data[(data.startIndex + offset)..<(data.startIndex + offset + length)]
                try output?.write(contentsOf: slice)
                currentCount += UInt64(length)
                offset += length
            }
        }
    }

    public static func append(_ data: Data, to url: URL) throws {
        guard !data.isEmpty else { return }
        var existingSize = fileSize(url)
        if let size = existingSize, size > maximumBytes {
            try rotateIfNeeded(url)
            existingSize = fileSize(url)
        }
        var count = existingSize ?? 0
        var exists = existingSize != nil
        var offset = 0
        while offset < data.count {
            if count >= maximumBytes {
                try rotate(url)
                count = 0
                exists = false
            }
            if !exists {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                exists = true
            }
            let length = min(data.count - offset, Int(maximumBytes - count))
            let handle = try FileHandle(forWritingTo: url)
            do {
                try handle.seekToEnd()
                let slice = data[(data.startIndex + offset)..<(data.startIndex + offset + length)]
                try handle.write(contentsOf: slice)
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            count += UInt64(length)
            offset += length
        }
    }

    private static func openForAppend(_ url: URL) throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.seekToEnd()
            return handle
        } catch {
            try? handle.close()
            throw error
        }
    }
}
