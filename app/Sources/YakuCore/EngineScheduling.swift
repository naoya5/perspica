import Foundation

/// SPEC 7.3: 対話（F1・F2）> 画面（F4）> PDF（F3）.
public enum EnginePriority: Int, Sendable, Comparable, CaseIterable {
    case pdf = 0
    case screen = 1
    case interactive = 2

    public static func < (lhs: EnginePriority, rhs: EnginePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Why a scheduled request could not be served.
public enum EngineStreamError: Error, Equatable, Sendable {
    /// The engine could not be started. The app maps this to SPEC 13's
    /// start failure (or the missing model) message.
    case startFailed
    /// The engine stopped during the request, and the one restart SPEC 7.1
    /// allows did not help (or output had already been shown).
    case engineStopped
    /// The prompt cannot fit in one slot's 4,096 tokens even without its
    /// optional sections.
    case requestTooLarge
}

/// The engine's four request slots (`--parallel 4`), shared by every caller:
/// the panel, the HUD, the manager, the screen overlay and, through the
/// loopback proxy, the PDF worker (SPEC 7.3).
///
/// A free slot goes to the waiting request with the highest priority, in
/// arrival order within one priority. A request that is already running is
/// never interrupted; the newest-only rule for dialogue requests is the
/// caller's cancellation.
public actor EngineSlots {
    public struct Ticket: Sendable, Hashable {
        fileprivate let id: UInt64
        public let priority: EnginePriority
    }

    private struct Waiter {
        let id: UInt64
        let priority: EnginePriority
        let continuation: CheckedContinuation<Ticket, Error>
    }

    /// Per-priority FIFO queue with O(1) amortized pop-front.
    private struct Queue {
        private var items: [Waiter] = []
        private var head: Int = 0

        var count: Int { items.count - head }
        var isEmpty: Bool { head >= items.count }

        mutating func append(_ waiter: Waiter) {
            items.append(waiter)
        }

        mutating func popFirst() -> Waiter? {
            guard head < items.count else { return nil }
            let waiter = items[head]
            head += 1
            if head == items.count {
                items.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 32 && head * 2 >= items.count {
                items.removeFirst(head)
                head = 0
            }
            return waiter
        }

        mutating func remove(id: UInt64) -> Waiter? {
            for index in head..<items.count where items[index].id == id {
                let waiter = items.remove(at: index)
                if head >= items.count {
                    items.removeAll(keepingCapacity: true)
                    head = 0
                }
                return waiter
            }
            return nil
        }
    }

    public let capacity: Int
    /// Slots held back from background work (`.pdf` and `.screen`) so an
    /// interactive request (HUD, panel, manager) does not wait behind full
    /// background saturation.
    public let interactiveReserve: Int
    private var running: [UInt64: EnginePriority] = [:]
    private var backgroundRunning = 0
    private var pdfWaiters = Queue()
    private var screenWaiters = Queue()
    private var interactiveWaiters = Queue()
    private var nextID: UInt64 = 0

    public init(capacity: Int = 4, interactiveReserve: Int = 0) {
        let cap = max(1, capacity)
        self.capacity = cap
        // Never starve background work completely: at least 1 slot remains
        // usable by `.screen` / `.pdf`.
        self.interactiveReserve = min(max(0, interactiveReserve), cap - 1)
    }

    private var backgroundLimit: Int { capacity - interactiveReserve }

    private func canRun(_ priority: EnginePriority) -> Bool {
        guard running.count < capacity else { return false }
        if priority == .interactive { return true }
        return backgroundRunning < backgroundLimit
    }

    private func insertRunning(id: UInt64, priority: EnginePriority) {
        running[id] = priority
        if priority != .interactive { backgroundRunning += 1 }
    }

    public var inFlight: Int { running.count }
    public var waiting: Int { pdfWaiters.count + screenWaiters.count + interactiveWaiters.count }

    public func waitingCount(_ priority: EnginePriority) -> Int {
        switch priority {
        case .pdf: pdfWaiters.count
        case .screen: screenWaiters.count
        case .interactive: interactiveWaiters.count
        }
    }

    private func hasWaiter(atLeast priority: EnginePriority) -> Bool {
        switch priority {
        case .interactive: !interactiveWaiters.isEmpty
        case .screen: !interactiveWaiters.isEmpty || !screenWaiters.isEmpty
        case .pdf: !interactiveWaiters.isEmpty || !screenWaiters.isEmpty || !pdfWaiters.isEmpty
        }
    }

    /// Waits for a slot. Throws `CancellationError` if the task is cancelled
    /// while waiting; no slot is held then.
    public func acquire(_ priority: EnginePriority) async throws -> Ticket {
        nextID += 1
        let id = nextID
        if Task.isCancelled { throw CancellationError() }
        if canRun(priority), !hasWaiter(atLeast: priority) {
            insertRunning(id: id, priority: priority)
            return Ticket(id: id, priority: priority)
        }
        return try await withTaskCancellationHandler {
            // The body runs on this actor before the call suspends, so the
            // waiter is stored before `cancelWaiter` (a later actor job) can
            // look for it; a cancel that finds nothing came after the grant.
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(id: id, priority: priority, continuation: continuation)
                switch priority {
                case .pdf: pdfWaiters.append(waiter)
                case .screen: screenWaiters.append(waiter)
                case .interactive: interactiveWaiters.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, priority: priority) }
        }
    }

    public func release(_ ticket: Ticket) {
        guard let removed = running.removeValue(forKey: ticket.id) else { return }
        if removed != .interactive {
            backgroundRunning = max(0, backgroundRunning - 1)
        }
        grant()
    }

    private func cancelWaiter(_ id: UInt64, priority: EnginePriority) {
        let removed: Waiter?
        switch priority {
        case .pdf: removed = pdfWaiters.remove(id: id)
        case .screen: removed = screenWaiters.remove(id: id)
        case .interactive: removed = interactiveWaiters.remove(id: id)
        }
        removed?.continuation.resume(throwing: CancellationError())
    }

    private func grant() {
        while running.count < capacity {
            let next: Waiter?
            if let waiter = interactiveWaiters.popFirst() {
                next = waiter
            } else if backgroundRunning < backgroundLimit, let waiter = screenWaiters.popFirst() {
                next = waiter
            } else if backgroundRunning < backgroundLimit, let waiter = pdfWaiters.popFirst() {
                next = waiter
            } else {
                break
            }
            if let waiter = next {
                insertRunning(id: waiter.id, priority: waiter.priority)
                waiter.continuation.resume(returning: Ticket(id: waiter.id, priority: waiter.priority))
            }
        }
    }
}

/// One opened upstream request and the engine instance it went to.
public struct EngineAttempt<Element: Sendable>: Sendable {
    public let stream: AsyncThrowingStream<Element, Error>
    /// Changes every time the engine is started, so a failure can be told
    /// apart from a restart another request has already made.
    public let generation: UInt64

    public init(stream: AsyncThrowingStream<Element, Error>, generation: UInt64) {
        self.stream = stream
        self.generation = generation
    }
}

/// The policy every engine request follows, whatever its caller: hold one of
/// the shared slots for the whole request, start the engine if it is not
/// running, and when the engine dies before the request produced anything,
/// start it once more and retry (SPEC 7.1: 1 回だけ起こし直す。また落ちたら失敗).
///
/// After an element has been yielded nothing is sent again, so a consumer
/// that appends every element never sees text twice; a failure then ends the
/// request with `EngineStreamError.engineStopped`.
public enum EngineRequestRunner {
    public static func run<Element: Sendable>(
        priority: EnginePriority,
        slots: EngineSlots,
        ensureRunning: @Sendable () async -> Bool,
        isServing: @Sendable (_ generation: UInt64) async -> Bool,
        open: @Sendable () async throws -> EngineAttempt<Element>,
        onRestart: @Sendable () async -> Void = {},
        yield: @Sendable (Element) async throws -> Void
    ) async throws {
        let ticket = try await slots.acquire(priority)
        do {
            try await attempt(
                ensureRunning: ensureRunning,
                isServing: isServing,
                open: open,
                onRestart: onRestart,
                yield: yield
            )
            await slots.release(ticket)
        } catch {
            await slots.release(ticket)
            throw error
        }
    }

    private static func attempt<Element: Sendable>(
        ensureRunning: @Sendable () async -> Bool,
        isServing: @Sendable (UInt64) async -> Bool,
        open: @Sendable () async throws -> EngineAttempt<Element>,
        onRestart: @Sendable () async -> Void,
        yield: @Sendable (Element) async throws -> Void
    ) async throws {
        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard await ensureRunning() else {
                // A start failure on the retry means the engine fell over
                // again: that is the "また落ちたら" failure.
                throw attempt == 0 ? EngineStreamError.startFailed : EngineStreamError.engineStopped
            }
            try Task.checkCancellation()
            var produced = false
            var generation: UInt64?
            do {
                let opened = try await open()
                generation = opened.generation
                for try await element in opened.stream {
                    try Task.checkCancellation()
                    produced = true
                    try await yield(element)
                }
                try Task.checkCancellation()
                return
            } catch let error as CancellationError {
                throw error
            } catch let error as EngineError where error == .truncated {
                // `finish_reason == "length"` is a normal generation limit, not
                // an engine crash; pass it straight to the caller for splitting.
                throw error
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if produced { throw EngineStreamError.engineStopped }
                if error as? EngineStreamError == .requestTooLarge { throw error }
                // `open` failed before reaching an engine: only "no engine to
                // send to" is a crash; a bad request is not resent.
                if generation == nil, error as? EngineStreamError != .engineStopped { throw error }
                // The engine that took the request is still the one serving:
                // the failure is the request's own, not a crash.
                if let generation, await isServing(generation) { throw error }
            }
            if attempt == 0 { await onRestart() }
        }
        throw EngineStreamError.engineStopped
    }
}

/// What one `GET /health` showed about the engine.
public enum EngineHealthProbe: Sendable, Equatable {
    /// The server answered (200 ready; 503 loading or busy).
    case status(Int)
    /// Nothing listens on the port any more: the engine is gone.
    case refused
    /// No answer in time. A busy engine looks like this too.
    case timedOut
}

/// Decides whether a failed request's engine died. Only definite evidence
/// counts: the server process is gone, or its port refuses connections. A
/// slow answer from a live process is not a crash, because forgetting that
/// engine kills it and aborts every other request it is serving.
public enum EngineLiveness {
    public static let firstProbeTimeout: TimeInterval = 1
    public static let secondProbeTimeout: TimeInterval = 3

    /// `pidAlive` is nil when the server's pid is not known.
    public static func isAlive(
        pidAlive: @Sendable () async -> Bool?,
        probe: @Sendable (TimeInterval) async -> EngineHealthProbe
    ) async -> Bool {
        if await pidAlive() == false { return false }
        switch await probe(firstProbeTimeout) {
        case .status: return true
        case .refused: return false
        case .timedOut: break
        }
        if await pidAlive() == false { return false }
        return await probe(secondProbeTimeout) != .refused
    }
}
