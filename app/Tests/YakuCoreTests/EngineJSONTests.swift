import Foundation
import Testing
@testable import YakuCore

@Suite("EngineJSON")
struct EngineJSONTests {
    @Test("token fast path only accepts the complete supported grammar")
    func strictTokenGrammar() {
        for json in [
            #"{"tokens":[1,]}"#, #"{"tokens":[1 2]}"#, #"{"tokens":[,1]}"#,
            #"{"tokens":[1] } garbage"#, #"{"tokens":[01]}"#, #"{"tokens":[- 1]}"#,
            #"{"tokens":[9223372036854775808]}"#, #"{"tokens":[-9223372036854775808]}"#,
            #"{"tokens":[1, 2.0]}"#, #"{"tokens":[1,1e2]}"#,
            #"{"x":{"tokens":[]}}"#, #"{"token\u0073":[]}"#,
            #"{"tokens":[],"extra":true}"#, #"{"tokens":[1],"tokens":[2]}"#,
            #"{"tokens":[true,null]}"#, #"{"tokens":[1"#, "[1, 2]", "",
        ] {
            #expect(EngineJSON.tokenArray(Data(json.utf8)) == nil)
        }
    }

    @Test("canonical token arrays agree with Foundation")
    func tokenArrayParity() throws {
        var seed: UInt64 = 971
        for count in [0, 1, 2, 15, 16, 17, 128, 4096] {
            var expected: [Int] = []
            for _ in 0..<count {
                seed = seed &* 2862933555777941757 &+ 3037000493
                expected.append(Int(seed >> 32) - Int(UInt32.max / 2))
            }
            let json = try JSONSerialization.data(withJSONObject: ["tokens": expected])
            #expect(EngineJSON.tokenArray(json) == expected)
        }
        #expect(EngineJSON.tokenArray(Data(" \r{\n \"tokens\" : [ -0, 0 , \t9223372036854775807 ] }\r\n".utf8)) == [0, 0, Int.max])
    }
}
