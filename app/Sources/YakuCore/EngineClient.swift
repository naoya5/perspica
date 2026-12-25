import Foundation

public enum EngineError: Error, Equatable {
    case notHTTP
    case httpStatus(Int)
    /// The response ended before `data: [DONE]`: the connection dropped or
    /// the server stopped, so the text so far is not the whole answer.
    case incomplete
    /// The server reported `finish_reason == "length"`: generation hit
    /// `max_tokens` before finishing, so the output must not be cached as complete.
    case truncated
}

/// Talks to one llama-server instance over localhost. The API key is generated
/// per engine launch, so the client is rebuilt whenever the engine restarts.
public struct EngineClient: Sendable {
    public let baseURL: URL
    public let apiKey: String
    public let model: String
    private let session: URLSession
    private let completionsURL: URL
    private let healthURL: URL
    private let tokenizeURL: URL
    private let authorizationHeader: String

    /// `URLSession.shared` writes every response, the streamed translation
    /// included, to `~/Library/Caches/<app>/Cache.db`, where 「履歴とキャッシュを
    /// 消す」 never reaches it.
    public static let privateSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Allow 4 parallel completion slots plus concurrent health/tokenize probes
        // to reuse persistent HTTP/1.1 keep-alive connections without queueing.
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.timeoutIntervalForRequest = 180
        return URLSession(configuration: configuration)
    }()

    public init(
        baseURL: URL,
        apiKey: String,
        model: String = "plamo-3-translate",
        session: URLSession = EngineClient.privateSession
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.session = session
        self.completionsURL = baseURL.appendingPathComponent("v1/completions")
        self.healthURL = baseURL.appendingPathComponent("health")
        self.tokenizeURL = baseURL.appendingPathComponent("tokenize")
        self.authorizationHeader = "Bearer \(apiKey)"
    }

    /// `GET /health` returns 200 once the model is loaded (503 while loading).
    public func health(timeout: TimeInterval = 1) async -> Bool {
        await healthStatus(timeout: timeout) == 200
    }

    /// The HTTP status `GET /health` answered with, or nil when the server did
    /// not answer at all (not listening yet, or gone). llama-server says 503
    /// while the model is still loading and 200 once it can serve requests.
    public func healthStatus(timeout: TimeInterval = 1) async -> Int? {
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = timeout
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode
        } catch {
            return nil
        }
    }

    /// Like `healthStatus`, but tells a closed port apart from a slow answer.
    public func healthProbe(timeout: TimeInterval) async -> EngineHealthProbe {
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = timeout
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return .timedOut }
            return .status(status)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            return .refused
        } catch {
            return .timedOut
        }
    }

    /// Streams `choices[0].text` pieces as they arrive. Cancelling the task
    /// closes the connection, which makes llama-server stop generating.
    public func stream(_ completion: CompletionRequest) -> AsyncThrowingStream<String, Error> {
        let client = self
        return AsyncThrowingStream { continuation in
            var request = URLRequest(url: client.completionsURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(client.authorizationHeader, forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 180
            do {
                request.httpBody = try completion.body(model: client.model)
            } catch {
                continuation.finish(throwing: error)
                return
            }

            let delegate = SSEStreamDelegate(continuation: continuation)
            let dataTask = client.session.dataTask(with: request)
            dataTask.delegate = delegate
            continuation.onTermination = { _ in
                delegate.cancel()
                dataTask.cancel()
            }
            dataTask.resume()
        }
    }

    /// The engine's exact token count for a prompt (`POST /tokenize`), with
    /// the BOS the server adds to a completion and PFML3's special tokens
    /// parsed as single tokens, as `/v1/completions` does.
    public func tokenCount(_ prompt: String, timeout: TimeInterval = 5) async throws -> Int {
        try await tokenize(prompt, timeout: timeout).count
    }

    /// The token ids `tokenCount` counts.
    public func tokenize(_ prompt: String, timeout: TimeInterval = 5) async throws -> [Int] {
        var request = URLRequest(url: tokenizeURL)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "content": prompt,
            "add_special": true,
            "parse_special": true,
        ])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw EngineError.notHTTP }
        guard http.statusCode == 200 else { throw EngineError.httpStatus(http.statusCode) }
        if let tokens = EngineJSON.tokenArray(data) { return tokens }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = object["tokens"] as? [Int] else { throw EngineError.notHTTP }
        return tokens
    }

    /// Posts a ready `/v1/completions` body and streams the response bytes as
    /// they come, one SSE line (or at most 16 KB) per piece. Used by the PDF
    /// proxy, which hands the bytes to the worker unchanged. A status other
    /// than 200 is thrown before any piece. With `expectsDone` (a streamed
    /// completion), a body that ends without `data: [DONE]` throws
    /// `EngineError.incomplete` after the bytes it did carry.
    public func rawCompletion(body: Data, expectsDone: Bool) -> AsyncThrowingStream<Data, Error> {
        let client = self
        return AsyncThrowingStream { continuation in
            var request = URLRequest(url: client.completionsURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(client.authorizationHeader, forHTTPHeaderField: "Authorization")
            request.httpBody = body
            request.timeoutInterval = 180

            let delegate = RawStreamDelegate(expectsDone: expectsDone, continuation: continuation)
            let dataTask = client.session.dataTask(with: request)
            dataTask.delegate = delegate
            continuation.onTermination = { _ in
                delegate.cancel()
                dataTask.cancel()
            }
            dataTask.resume()
        }
    }

    /// True when `line` is `expected` followed only by `\r` / `\n`.
    static func isLine(_ line: [UInt8], _ expected: [UInt8]) -> Bool {
        var end = line.count
        while end > 0, line[end - 1] == 0x0A || line[end - 1] == 0x0D { end -= 1 }
        return end == expected.count && line[0..<end].elementsEqual(expected)
    }

    static func isLine(_ slice: UnsafeBufferPointer<UInt8>, start: Int, end rawEnd: Int, expected: [UInt8]) -> Bool {
        var end = rawEnd
        while end > start, slice[end - 1] == 0x0A || slice[end - 1] == 0x0D { end -= 1 }
        guard end - start == expected.count else { return false }
        for i in 0..<expected.count {
            if slice[start + i] != expected[i] { return false }
        }
        return true
    }
}

/// Chunk-based `URLSessionDataDelegate` for `EngineClient.stream(_:)`.
/// Receives whole network `Data` buffers directly instead of iterating
/// `URLSession.AsyncBytes` one byte at a time.
private final class SSEStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private var parser = SSEParser()
    private var finished = false
    private var cancelled = false

    init(continuation: AsyncThrowingStream<String, Error>.Continuation) {
        self.continuation = continuation
    }

    func cancel() {
        lock.lock()
        cancelled = true
        finished = true
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            finished = true
            lock.unlock()
            continuation.finish(throwing: EngineError.notHTTP)
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            finished = true
            lock.unlock()
            continuation.finish(throwing: EngineError.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        var chunks: [String] = []
        let sawDone = parser.feedTextChunks(data) { text in
            chunks.append(text)
        }
        if sawDone {
            finished = true
        }
        let wasTruncated = sawDone && parser.finishReason == "length"
        lock.unlock()

        for text in chunks {
            continuation.yield(text)
        }
        if sawDone {
            if wasTruncated {
                continuation.finish(throwing: EngineError.truncated)
            } else {
                continuation.finish()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if let error {
            finished = true
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled {
                continuation.finish()
            } else {
                continuation.finish(throwing: error)
            }
            return
        }
        var chunks: [String] = []
        let sawDone = parser.finishTextChunks { text in
            chunks.append(text)
        }
        let wasTruncated = sawDone && parser.finishReason == "length"
        finished = true
        let wasCancelled = cancelled
        lock.unlock()

        for text in chunks {
            continuation.yield(text)
        }
        if wasCancelled {
            continuation.finish()
        } else if wasTruncated {
            continuation.finish(throwing: EngineError.truncated)
        } else if sawDone {
            continuation.finish()
        } else {
            continuation.finish(throwing: EngineError.incomplete)
        }
    }
}

/// Chunk-based `URLSessionDataDelegate` for `EngineClient.rawCompletion(body:expectsDone:)`.
private final class RawStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let doneLine = Array("data: [DONE]".utf8)
    private static let maxChunkSize = 16 * 1024

    private let lock = NSLock()
    private let expectsDone: Bool
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var buffer = Data()
    private var sawDone = false
    private var finished = false
    private var cancelled = false

    init(expectsDone: Bool, continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.expectsDone = expectsDone
        self.continuation = continuation
        self.buffer.reserveCapacity(1024)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        finished = true
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            finished = true
            lock.unlock()
            continuation.finish(throwing: EngineError.notHTTP)
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            finished = true
            lock.unlock()
            continuation.finish(throwing: EngineError.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        buffer.append(data)
        let pieces = flushCompletePieces()
        lock.unlock()

        for piece in pieces {
            continuation.yield(piece)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if let error {
            finished = true
            let wasCancelled = cancelled
            lock.unlock()
            if wasCancelled {
                continuation.finish()
            } else {
                continuation.finish(throwing: error)
            }
            return
        }
        var tail: Data?
        if !buffer.isEmpty {
            if expectsDone, !sawDone {
                buffer.withUnsafeBytes { raw in
                    let ptr = raw.bindMemory(to: UInt8.self)
                    if EngineClient.isLine(ptr, start: 0, end: ptr.count, expected: Self.doneLine) {
                        sawDone = true
                    }
                }
            }
            tail = buffer
            buffer.removeAll(keepingCapacity: false)
        }
        finished = true
        let wasCancelled = cancelled
        let incomplete = expectsDone && !sawDone
        lock.unlock()

        if let tail {
            continuation.yield(tail)
        }
        if wasCancelled {
            continuation.finish()
        } else if incomplete {
            continuation.finish(throwing: EngineError.incomplete)
        } else {
            continuation.finish()
        }
    }

    private func flushCompletePieces() -> [Data] {
        var pieces: [Data] = []
        var readOffset = 0
        let count = buffer.count
        buffer.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            guard let base = ptr.baseAddress else { return }
            while readOffset < count {
                let remaining = count - readOffset
                let searchLen = min(remaining, Self.maxChunkSize)
                let pieceEnd: Int
                if let nlPtr = memchr(base.advanced(by: readOffset), 0x0A, searchLen) {
                    pieceEnd = (UnsafePointer(nlPtr.assumingMemoryBound(to: UInt8.self)) - base) + 1
                } else if remaining >= Self.maxChunkSize {
                    pieceEnd = readOffset + Self.maxChunkSize
                } else {
                    break
                }
                if expectsDone, !sawDone,
                   EngineClient.isLine(ptr, start: readOffset, end: pieceEnd, expected: Self.doneLine) {
                    sawDone = true
                }
                pieces.append(Data(bytes: base.advanced(by: readOffset), count: pieceEnd - readOffset))
                readOffset = pieceEnd
            }
        }
        if readOffset == count {
            buffer.removeAll(keepingCapacity: true)
        } else if readOffset > 0 {
            buffer.removeFirst(readOffset)
        }
        return pieces
    }
}
