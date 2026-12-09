import CryptoKit
import Darwin
import Foundation

/// Streaming SHA-256 for a file on disk (SPEC 7.5: the download is checked
/// before it is used).
///
/// The file is read in chunks into a single reusable buffer so a 5GB model
/// never allocates per-chunk `Data` buffers or spikes memory.
public enum FileHash {
    public enum Failure: Error, Equatable {
        case unreadable(String)
    }

    public static let chunkSize = 1 << 20

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public static func sha256(ofFileAt url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw Failure.unreadable(url.path)
        }
        defer { close(fd) }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }

        var hasher = SHA256()
        while true {
            let bytesRead = read(fd, buffer, chunkSize)
            if bytesRead > 0 {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw Failure.unreadable(url.path)
            }
        }

        let digest = hasher.finalize()
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for byte in digest {
            hex.append(hexDigits[Int(byte >> 4)])
            hex.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    /// True when the file's hash equals `expected` (case-insensitive).
    public static func matches(_ expected: String, fileAt url: URL) -> Bool {
        guard let digest = try? sha256(ofFileAt: url) else { return false }
        return digest.caseInsensitiveCompare(expected) == .orderedSame
    }
}
