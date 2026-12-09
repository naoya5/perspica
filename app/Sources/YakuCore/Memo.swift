import Foundation
import os

/// A small, bounded memo for expensive pure work.
///
/// The panel asks for the source text's height on every redraw and the reveal
/// animation redraws at 30Hz, so the same string was measured dozens of times a
/// second. A profile showed that work as CoreText shaping on the main thread,
/// and removing it took the translating CPU from 18.5% to 12.3%.
///
/// The whole table is dropped once it reaches `limit`, rather than evicting one
/// entry at a time: the callers here have a handful of live keys (the panel's
/// source, its translation, a few demo strings), so the table stays small and
/// the policy stays simple.
public final class Memo<Key: Hashable, Value>: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<[Key: Value]>
    private let limit: Int

    public init(limit: Int = 16) {
        let clamped = max(1, limit)
        self.limit = clamped
        var initial: [Key: Value] = [:]
        initial.reserveCapacity(clamped)
        self.state = OSAllocatedUnfairLock(uncheckedState: initial)
    }

    /// How many answers are held. Only for tests.
    public var count: Int {
        state.withLockUnchecked { $0.count }
    }

    /// The stored answer for `key`, or the result of `work` (which is then
    /// stored). `work` runs outside the lock, so two callers asking for the
    /// same missing key may both compute it; that is fine for the pure work
    /// this is used for, and it keeps the lock off the main thread's drawing.
    public func value(for key: Key, _ work: () -> Value) -> Value {
        if let cached = state.withLockUnchecked({ $0[key] }) {
            return cached
        }

        let computed = work()

        state.withLockUnchecked { entries in
            if entries.count >= limit { entries.removeAll(keepingCapacity: true) }
            entries[key] = computed
        }
        return computed
    }

    public func removeAll() {
        state.withLockUnchecked { $0.removeAll(keepingCapacity: true) }
    }
}
