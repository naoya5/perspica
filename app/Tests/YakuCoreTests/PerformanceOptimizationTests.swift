import CryptoKit
import Foundation
import Testing
@testable import YakuCore

/// Dedicated URLProtocol stub for `PerformanceOptimizationTests` so it never
/// races with `PerfStubURLProtocol` in `EngineClientTests` during parallel runs.
private final class PerfStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var statusCode = 200
    nonisolated(unsafe) static var chunks: [Data] = []

    static func reset(status: Int = 200, chunks: [Data]) {
        statusCode = status
        self.chunks = chunks
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in Self.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PerfStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

@Suite("PerformanceOptimizationBenchmarks", .serialized)
struct PerformanceOptimizationTests {
    private static func measureMs(_ label: String, iterations: Int = 1, _ block: () throws -> Void) rethrows -> Double {
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<iterations {
            try block()
        }
        let elapsed = start.duration(to: clock.now)
        let ms = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[PERF] %-36@ %8.3f ms (%d iters)", (label as NSString), ms, iterations))
        return ms
    }

    private static func measureAsyncMs(_ label: String, iterations: Int = 1, _ block: () async throws -> Void) async rethrows -> Double {
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<iterations {
            try await block()
        }
        let elapsed = start.duration(to: clock.now)
        let ms = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[PERF] %-36@ %8.3f ms (%d iters)", (label as NSString), ms, iterations))
        return ms
    }

    private static func makeSSEPayload(tokens: Int) -> Data {
        var text = ""
        text.reserveCapacity(tokens * 90)
        for i in 0..<tokens {
            let token = i % 3 == 0 ? "翻訳" : (i % 3 == 1 ? "テスト " : "hello ")
            text += "data: {\"choices\":[{\"text\":\"\(token)\",\"index\":0,\"finish_reason\":null}]}\n\n"
        }
        text += "data: [DONE]\n\n"
        return Data(text.utf8)
    }

    // MARK: - Benchmarks

    @Test("benchmark hot paths")
    func benchmarkHotPaths() async throws {
        // 1. SSEParser feed + text(fromJSON:)
        let sseBytes = Array(Self.makeSSEPayload(tokens: 500))
        var totalPieces = 0
        _ = Self.measureMs("SSEParser 500tok x20", iterations: 20) {
            var parser = SSEParser()
            for event in parser.feed(sseBytes) {
                if case .data(let payload) = event, let t = SSEParser.text(fromJSON: payload) {
                    totalPieces += t.count
                }
            }
        }
        #expect(totalPieces > 0)

        // 2. EngineClient.stream end-to-end (500 tokens)
        let sseData = Data(sseBytes)
        var streamedLen = 0
        _ = try await Self.measureAsyncMs("EngineClient.stream 500tok x10", iterations: 10) {
            PerfStubURLProtocol.reset(chunks: [sseData])
            let client = EngineClient(
                baseURL: URL(string: "http://127.0.0.1:1")!,
                apiKey: "bench-key",
                session: PerfStubURLProtocol.makeSession()
            )
            for try await piece in client.stream(CompletionRequest(prompt: "P", maxTokens: 256)) {
                streamedLen += piece.count
            }
        }
        #expect(streamedLen > 0)

        // 3. GlossaryFilter.relevant (500 entries, 2000-char text)
        let glossary = (0..<500).map { i in
            GlossaryPair(source: "TechnicalTerm\(i)", target: "技術用語\(i)")
        } + [
            GlossaryPair(source: "Attention", target: "アテンション"),
            GlossaryPair(source: "Transformer", target: "トランスフォーマー"),
            GlossaryPair(source: "KV Cache", target: "KVキャッシュ"),
        ]
        let sampleText = String(repeating: "The Transformer architecture uses Attention and KV Cache for fast inference. ", count: 25)
        var matchedGlossary = 0
        _ = Self.measureMs("GlossaryFilter 500 terms x100", iterations: 100) {
            matchedGlossary += GlossaryFilter.relevant(glossary, in: sampleText).count
        }
        #expect(matchedGlossary == 300)

        // 4. TextChunker.chunks + needsSplitting
        let longParagraph = String(repeating: "The transformer replaces recurrence with attention mechanisms. ", count: 60)
        let multiPara = (0..<4).map { _ in longParagraph }.joined(separator: "\n\n")
        var chunkCount = 0
        _ = Self.measureMs("TextChunker.chunks 15KB x20", iterations: 20) {
            chunkCount += TextChunker.chunks(from: multiPara).count
        }
        #expect(chunkCount > 0)

        var splitChecks = 0
        _ = Self.measureMs("TextChunker.needsSplitting x5000", iterations: 5000) {
            if TextChunker.needsSplitting(sampleText) { splitChecks += 1 }
            if TextChunker.needsSplitting("Short hello world.") { splitChecks += 1 }
        }
        #expect(splitChecks == 5000)

        // 5. CacheKey.key
        let smallGlossary = Array(glossary.prefix(10))
        var lastKey = ""
        _ = Self.measureMs("CacheKey.key x5000", iterations: 5000) {
            lastKey = CacheKey.key(
                source: sampleText,
                context: "Technical documentation",
                glossary: smallGlossary,
                sourceLanguage: "en",
                targetLanguage: "ja",
                form: .polite,
                model: "plamo-3-translate-q4"
            )
        }
        #expect(lastKey.count == 64)

        // 6. PFML3.prompt + TranslationCleanup.clean
        var promptLen = 0
        _ = Self.measureMs("PFML3.prompt x5000", iterations: 5000) {
            let p = PFML3.prompt(
                source: sampleText,
                sourceLanguage: "en",
                targetLanguage: "ja",
                form: .polite,
                context: "Technical doc",
                history: [HistoryPair(source: "Hello", target: "こんにちは")],
                glossary: smallGlossary
            )
            promptLen += p.count
        }
        #expect(promptLen > 0)

        var cleanedLen = 0
        let dirtyText = "これはテストの翻訳結果です。   <|plamo:tag|>  "
        let cleanText = "これはテストの翻訳結果です。"
        _ = Self.measureMs("TranslationCleanup.clean x5000", iterations: 5000) {
            cleanedLen += TranslationCleanup.clean(dirtyText).count
            cleanedLen += TranslationCleanup.clean(cleanText).count
        }
        #expect(cleanedLen > 0)

        // 7. CodeLikeText.isCodeLike + TokenEstimator.estimate
        let lines = [
            "model=os.getenv(\"OPENROUTER_MODEL\"),",
            "Attention is all you need for sequence transduction.",
            "これは日本語の文章です。",
            "https://example.com/api/v1/translate_text",
        ]
        var codeCount = 0
        _ = Self.measureMs("CodeLikeText.isCodeLike x2500", iterations: 2500) {
            for l in lines {
                if CodeLikeText.isCodeLike(l) { codeCount += 1 }
            }
        }
        #expect(codeCount == 5000)

        var estTotal = 0
        _ = Self.measureMs("TokenEstimator.estimate x5000", iterations: 5000) {
            estTotal += TokenEstimator.estimate(sampleText)
        }
        #expect(estTotal > 0)

        // 8. RequestBudget.fit (200 glossary entries)
        let bigGlossary = (0..<200).map { GlossaryPair(source: "TermNumber\($0)", target: "用語番号\($0)") }
        let bigReq = PFML3.request(
            source: sampleText,
            sourceLanguage: "en",
            targetLanguage: "ja",
            context: String(repeating: "context ", count: 200),
            glossary: bigGlossary
        )
        var fittedCount = 0
        _ = try await Self.measureAsyncMs("RequestBudget.fit 200gloss x10", iterations: 10) {
            let fitted = try await RequestBudget.fit(bigReq) { prompt in
                prompt.utf8.count / 2
            }
            fittedCount += fitted.prompt.utf8.count
        }
        #expect(fittedCount > 0)

        // 9. MemoryLRUCache lookup throughput
        var lru = MemoryLRUCache<String, String>(capacity: 1024)
        for i in 0..<1024 {
            lru.set("key-\(i)", value: "翻訳結果-\(i)")
        }
        var hits = 0
        _ = Self.measureMs("MemoryLRUCache 10000 gets", iterations: 10) {
            for i in 0..<1000 {
                if lru.get("key-\(i)") != nil { hits += 1 }
            }
        }
        #expect(hits == 10000)
    }

    // MARK: - Correctness tests for optimized components

    @Test("MemoryLRUCache evicts least-recently used and promotes on get")
    func memoryLRUCacheBehavior() {
        var cache = MemoryLRUCache<String, String>(capacity: 3)
        #expect(cache.isEmpty)

        cache.set("a", value: "1")
        cache.set("b", value: "2")
        cache.set("c", value: "3")
        #expect(cache.count == 3)

        // Access "a" so "b" becomes the LRU entry
        #expect(cache.get("a") == "1")
        cache.set("d", value: "4")
        #expect(cache.count == 3)
        #expect(cache.get("b") == nil)
        #expect(cache.get("a") == "1")
        #expect(cache.get("c") == "3")
        #expect(cache.get("d") == "4")

        // Updating an existing key preserves capacity and updates value
        cache.set("c", value: "3-updated")
        #expect(cache.get("c") == "3-updated")
        #expect(cache.count == 3)

        // Removing and re-inserting recycles slots cleanly
        cache.remove("a")
        #expect(cache.count == 2)
        #expect(cache.get("a") == nil)
        cache.set("e", value: "5")
        #expect(cache.count == 3)
        #expect(cache.get("e") == "5")

        cache.removeAll()
        #expect(cache.isEmpty)
        #expect(cache.get("e") == nil)
    }

    @Test("GlossaryIndex matches overlapping, CJK, and case-insensitive terms in glossary order")
    func glossaryIndexParity() {
        let glossary = [
            GlossaryPair(source: "self-attention", target: "自己注意"),
            GlossaryPair(source: "attention", target: "アテンション"),
            GlossaryPair(source: "att", target: "ATT"),
            GlossaryPair(source: "  ATTENTION  ", target: "重複は無視"),
            GlossaryPair(source: "機械学習", target: "Machine Learning"),
            GlossaryPair(source: "   ", target: "empty"),
            GlossaryPair(source: "KV Cache", target: "KVキャッシュ"),
            GlossaryPair(source: "Transformer", target: "トランスフォーマー"),
            GlossaryPair(source: "UnusedTerm", target: "未使用"),
        ]
        let text = "SELF-ATTENTION and 機械学習 with kv cache."
        let expected = [
            GlossaryPair(source: "self-attention", target: "自己注意"),
            GlossaryPair(source: "attention", target: "アテンション"),
            GlossaryPair(source: "att", target: "ATT"),
            GlossaryPair(source: "機械学習", target: "Machine Learning"),
            GlossaryPair(source: "KV Cache", target: "KVキャッシュ"),
        ]

        let viaIndex = GlossaryFilter.compile(glossary).relevant(in: text)
        let viaFilter = GlossaryFilter.relevant(glossary, in: text)
        #expect(viaIndex == expected)
        #expect(viaFilter == expected)
    }

    @Test("SSEParser fast JSON extractor handles escapes, unicode escapes, and non-standard key order")
    func sseParserJSONEdgeCases() {
        // Standard escaped characters
        let escaped = #"{"id":"cmpl-1","object":"text_completion","choices":[{"index":0,"text":"line1\n\"quoted\"\\path\tend"}]}"#
        #expect(SSEParser.text(fromJSON: escaped) == "line1\n\"quoted\"\\path\tend")

        // \uXXXX escape triggers JSONSerialization fallback seamlessly
        let unicodeEscape = #"{"choices":[{"text":"hello \u3053\u3093\u306b\u3061\u306f"}]}"#
        #expect(SSEParser.text(fromJSON: unicodeEscape) == "hello こんにちは")

        // Multi-byte UTF-8 split across feedTextChunks calls
        var parser = SSEParser()
        let sse = Data("data: {\"choices\":[{\"text\":\"日本語テスト\"}]}\n\ndata: [DONE]\n\n".utf8)
        let mid = sse.count / 2
        var pieces: [String] = []
        let done1 = parser.feedTextChunks(sse.prefix(mid)) { pieces.append($0) }
        let done2 = parser.feedTextChunks(sse.suffix(sse.count - mid)) { pieces.append($0) }
        #expect(!done1)
        #expect(done2)
        #expect(pieces == ["日本語テスト"])
    }

    @Test("EngineClient.stream throws incomplete when stream ends without [DONE]")
    func engineClientIncompleteStream() async {
        let partial = Data("data: {\"choices\":[{\"text\":\"partial\"}]}\n\n".utf8)
        PerfStubURLProtocol.reset(chunks: [partial])
        let client = EngineClient(
            baseURL: URL(string: "http://127.0.0.1:1")!,
            apiKey: "key",
            session: PerfStubURLProtocol.makeSession()
        )
        var collected: [String] = []
        await #expect(throws: EngineError.incomplete) {
            for try await piece in client.stream(CompletionRequest(prompt: "P", maxTokens: 256)) {
                collected.append(piece)
            }
        }
        #expect(collected == ["partial"])
    }

    @Test("CacheKey matches exact canonical v1 SHA-256 specification")
    func cacheKeyExactSHA256Parity() {
        let source = "Hello, 世界!"
        let context = "doc"
        let glossary = [GlossaryPair(source: "Hello", target: "こんにちは")]
        let sourceLanguage: String? = "en"
        let targetLanguage = "ja"
        let form: TranslationForm? = .polite
        let model = "plamo-3"

        // Reference canonical format
        let canonical = """
        v1
        source:\(source.utf8.count):\(source)
        context:\(context.utf8.count):\(context)
        sourceLanguage:2:en
        targetLanguage:2:ja
        form:6:polite
        model:7:plamo-3
        glossary0.source:5:Hello
        glossary0.target:\("こんにちは".utf8.count):こんにちは

        """
        let expected = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        let actual = CacheKey.key(
            source: source,
            context: context,
            glossary: glossary,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            form: form,
            model: model
        )
        #expect(actual == expected)
    }
}
