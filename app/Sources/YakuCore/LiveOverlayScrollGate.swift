/// Scroll has two clocks: start matching already visible translations after a
/// short lull, but leave new text uncovered until the last wheel event settles.
/// The controller cancels the owning refresh whenever the wheel moves again.
package struct LiveOverlayScrollGate: Sendable {
    package static let captureDelayNanoseconds: UInt64 = 90_000_000
    package private(set) var revealAfter: ContinuousClock.Instant?
    package private(set) var needsRecovery = false

    package init() {}

    /// A live region is scoped to the app the user started from. Perspica's
    /// own controls can temporarily become active without losing that region.
    package static func permitsCapture(origin: Int32?, foreground: Int32?, ownPID: Int32) -> Bool {
        guard let origin, let foreground else { return false }
        return foreground == origin || foreground == ownPID
    }

    package enum StopDisposition: Equatable {
        case keepLastFrame
        case discardUnverifiedFrame
        case dismissUnverifiedInitialCapture
    }

    package static func stopDisposition(readingComplete: Bool, alignmentUnverified: Bool) -> StopDisposition {
        guard alignmentUnverified else { return .keepLastFrame }
        return readingComplete ? .discardUnverifiedFrame : .dismissUnverifiedInitialCapture
    }

    package enum FrameUpdate: Equatable, Sendable {
        case unchanged
        case changed(LiveOverlayDiff.VerticalScrollEstimate?)
        case sceneCut
    }

    /// Classify a sample once, off the UI executor. Idle polling accepts
    /// minor jitter, but after wheel input an unverified position can only
    /// be reused for an identical sample.
    package static func classifyFrame(
        from previous: LiveOverlayDiff.FrameFingerprint?,
        to current: LiveOverlayDiff.FrameFingerprint,
        requiresRead: Bool = false,
        alignmentUnverified: Bool = false
    ) -> FrameUpdate {
        guard let previous else { return .changed(nil) }
        var ratio: Double?
        if requiresRead || alignmentUnverified {
            if previous == current { return requiresRead ? .changed(nil) : .unchanged }
        } else {
            let difference = LiveOverlayDiff.differenceRatio(between: previous, and: current)
            guard difference >= LiveOverlayDiff.defaultChangeThreshold else { return .unchanged }
            ratio = difference
        }
        if let scroll = LiveOverlayDiff.estimateVerticalScroll(from: previous, to: current) {
            return .changed(scroll)
        }
        let difference = ratio ?? LiveOverlayDiff.differenceRatio(between: previous, and: current)
        return difference >= LiveOverlayDiff.defaultSceneCutThreshold ? .sceneCut : .changed(nil)
    }

    package var isHolding: Bool { revealAfter != nil }

    package mutating func scrolled(
        interruptingTranslation: Bool,
        at now: ContinuousClock.Instant = .now
    ) {
        // A cancelled translation must be reconsidered even if scrolling hits
        // the end of a page and its last fingerprint is unchanged.
        needsRecovery = needsRecovery || interruptingTranslation
        revealAfter = now.advanced(by: .nanoseconds(Int64(LiveOverlayDiff.AdaptiveBackoff.scrollDebounceNanoseconds)))
    }

    /// The delay includes capture and OCR time, rather than starting after OCR.
    package func waitForNewTranslations() async throws {
        if let revealAfter, revealAfter > .now {
            try await Task.sleep(until: revealAfter, clock: .continuous)
        }
        try Task.checkCancellation()
    }

    package mutating func reset() {
        self = Self()
    }
}
