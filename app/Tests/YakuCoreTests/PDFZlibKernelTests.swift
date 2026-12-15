import Foundation
import Testing
@testable import YakuCore

struct PDFZlibKernelTests {
    @Test func checksumAndRoundTripAcrossVectorAndStreamingBoundaries() {
        // Fixed seed, plus worst-case values and an empty stream.
        var random: UInt64 = 0xcafebabe
        for count in [0, 1, 15, 16, 17, 31, 32, 33, 5551, 5552, 5553, 65535, 65536, 65537, 196609] {
            let inputs = [Data(repeating: 255, count: count), Data((0..<count).map { _ in
                random = random &* 6364136223846793005 &+ 1
                return UInt8(truncatingIfNeeded: random >> 33)
            })]
            for input in inputs {
                let stream = PDFZlib.compress(input)
                var a: UInt32 = 1
                var b: UInt32 = 0
                for byte in input {
                    a = (a + UInt32(byte)) % 65521
                    b = (b + a) % 65521
                }
                let checksum = stream.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                #expect(checksum == ((b << 16) | a))
                #expect(PDFZlib.decompress(stream) == input)
                var corrupted = stream
                corrupted[corrupted.index(before: corrupted.endIndex)] ^= 1
                #expect(PDFZlib.decompress(corrupted) == nil)
            }
        }
    }
}
