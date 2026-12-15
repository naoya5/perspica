import Foundation

/// Narrow parser for the hot tokenization response shape.
enum EngineJSON {
    /// Only parse an entire object consisting of a single literal "tokens"
    /// field and canonical integer array. Returning nil delegates to Foundation
    /// for other legal forms (escaped keys, extra fields, exponents) and errors.
    static func tokenArray(_ data: Data) -> [Int]? {
        data.withUnsafeBytes { raw in
            var parser = TokenArrayParser(bytes: raw.bindMemory(to: UInt8.self))
            return parser.parse()
        }
    }

    private struct TokenArrayParser {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0

        mutating func parse() -> [Int]? {
            guard consume(0x7b) else { return nil } // {
            whitespace()
            for byte in #""tokens""#.utf8 {
                guard index < bytes.count, bytes[index] == byte else { return nil }
                index += 1
            }
            guard consume(0x3a), consume(0x5b) else { return nil } // : [
            var result: [Int] = []
            if !consume(0x5d) { // ]
                result.reserveCapacity(min(4096, (bytes.count - index) / 4))
                repeat {
                    whitespace()
                    guard let number = integer() else { return nil }
                    result.append(number)
                } while consume(0x2c) // ,
                guard consume(0x5d) else { return nil }
            }
            guard consume(0x7d) else { return nil } // }
            whitespace()
            return index == bytes.count ? result : nil
        }

        mutating func integer() -> Int? {
            let negative = index < bytes.count && bytes[index] == 0x2d
            if negative { index += 1 }
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else { return nil }
            if bytes[index] == 0x30 {
                index += 1
                return 0 // A following digit is rejected as invalid grammar.
            }
            var magnitude = 0
            while index < bytes.count {
                let digit = bytes[index] &- 0x30
                if digit > 9 { break }
                let (timesTen, mulOverflow) = magnitude.multipliedReportingOverflow(by: 10)
                let (newMagnitude, addOverflow) = timesTen.addingReportingOverflow(Int(digit))
                guard !mulOverflow, !addOverflow else { return nil }
                magnitude = newMagnitude
                index += 1
            }
            return negative ? -magnitude : magnitude
        }

        mutating func whitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x09, 0x0a, 0x0d, 0x20: index += 1
                default: return
                }
            }
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            whitespace()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }
    }
}
