import Testing
@testable import YakuCore

@Suite("Live overlay scroll settling")
struct LiveOverlayScrollGateTests {
    @Test("Stopping during stale initial OCR closes the overlay but a stationary stop still freezes")
    func stopDuringInitialOCR() {
        #expect(LiveOverlayScrollGate.stopDisposition(readingComplete: false, alignmentUnverified: true)
                == .dismissUnverifiedInitialCapture)
        #expect(LiveOverlayScrollGate.stopDisposition(readingComplete: true, alignmentUnverified: true)
                == .discardUnverifiedFrame)
        #expect(LiveOverlayScrollGate.stopDisposition(readingComplete: false, alignmentUnverified: false)
                == .keepLastFrame)
        #expect(LiveOverlayScrollGate.stopDisposition(readingComplete: true, alignmentUnverified: false)
                == .keepLastFrame)
    }

    @Test("Live recapture stays with the selected app and tolerates operating its own controls")
    func foregroundCaptureScope() {
        #expect(LiveOverlayScrollGate.permitsCapture(origin: 41, foreground: 41, ownPID: 2))
        #expect(LiveOverlayScrollGate.permitsCapture(origin: 41, foreground: 2, ownPID: 2))
        #expect(!LiveOverlayScrollGate.permitsCapture(origin: 41, foreground: 42, ownPID: 2))
        #expect(!LiveOverlayScrollGate.permitsCapture(origin: nil, foreground: 41, ownPID: 2))
        #expect(!LiveOverlayScrollGate.permitsCapture(origin: 41, foreground: nil, ownPID: 2))
    }

    @Test("A burst rearms only the quiet deadline; capture and OCR can move existing blocks early")
    func burstTiming() {
        let start = ContinuousClock.now
        var gate = LiveOverlayScrollGate()
        #expect(!gate.isHolding)
        #expect(LiveOverlayScrollGate.captureDelayNanoseconds == 90_000_000)
        for tick in [0, 20, 70, 180, 350, 470] {
            let event = start.advanced(by: .milliseconds(tick))
            gate.scrolled(interruptingTranslation: false, at: event)
            #expect(gate.isHolding)
            #expect(gate.revealAfter == event.advanced(by: .milliseconds(380)))
            #expect(!gate.needsRecovery)
        }
        // A 300ms OCR pass after the 90ms capture delay has already paid
        // the entire quiet period. It must not incur another 380ms delay.
        #expect(gate.revealAfter == start.advanced(by: .milliseconds(850)))
    }

    @Test("An opaque card can return without OCR only on an identical sample after scroll")
    func verifyPlacementAfterScroll() {
        func frame(_ last: UInt8) -> LiveOverlayDiff.FrameFingerprint {
            LiveOverlayDiff.FrameFingerprint(
                imageWidth: 640, imageHeight: 480,
                gridWidth: 8, gridHeight: 8, samples: Array(repeating: 100, count: 63) + [last]
            )
        }
        let original = frame(100)
        let smallShift = frame(103)
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: original, alignmentUnverified: true) == .unchanged)
        #expect(LiveOverlayScrollGate.classifyFrame(from: nil, to: original, alignmentUnverified: true) == .changed(nil))
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: smallShift, alignmentUnverified: true) == .changed(nil))
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: smallShift) == .unchanged)
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: original, requiresRead: true) == .changed(nil))
    }

    @Test("A scene cut and correlated scroll take distinct refresh paths")
    func classifyChangedFrames() {
        func fingerprint(_ rows: [UInt8]) -> LiveOverlayDiff.FrameFingerprint {
            .init(imageWidth: 160, imageHeight: 160, gridWidth: 8, gridHeight: rows.count,
                  samples: rows.flatMap { Array(repeating: $0, count: 8) })
        }
        let original = fingerprint([251, 9, 102, 29, 252, 150, 121, 238, 12, 28, 56, 240, 232, 9, 12, 55])
        let scrolled = fingerprint([102, 29, 252, 150, 121, 238, 12, 28, 56, 240, 232, 9, 12, 55, 111, 10])
        let unrelated = fingerprint(Array(repeating: 188, count: 16))
        let update = LiveOverlayScrollGate.classifyFrame(from: original, to: scrolled)
        if case .changed(let estimate) = update {
            #expect(estimate?.gridRowShift == -2)
        } else {
            Issue.record("Expected vertical scroll, got \(update)")
        }
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: unrelated) == .sceneCut)
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: unrelated, alignmentUnverified: true) == .sceneCut)
        #expect(LiveOverlayScrollGate.classifyFrame(from: original, to: unrelated, requiresRead: true) == .sceneCut)
    }

    @Test("An interrupted translation is retried even if the page didn't move")
    func unchangedFrameRecovery() {
        var gate = LiveOverlayScrollGate()
        gate.scrolled(interruptingTranslation: true)
        gate.scrolled(interruptingTranslation: false)
        #expect(gate.needsRecovery)
        gate.reset()
        #expect(!gate.isHolding)
        #expect(!gate.needsRecovery)
        gate.scrolled(interruptingTranslation: false)
        #expect(!gate.needsRecovery)
    }

    @Test("A new wheel event cancels a pending cache-hit reveal")
    func cancelledReveal() async {
        var gate = LiveOverlayScrollGate()
        gate.scrolled(interruptingTranslation: true, at: .now.advanced(by: .seconds(2)))
        let old = gate
        let worker = Task { try await old.waitForNewTranslations() }
        worker.cancel()
        // Pausing or manually refreshing can reset the gate while the older
        // worker is resuming. It must not commit into that new session.
        gate.reset()
        await #expect(throws: CancellationError.self) { try await worker.value }
        #expect(!gate.isHolding)
    }

    @Test("Late cancellation rejects stale results even after the quiet deadline")
    func expiredRevealCancellation() async throws {
        var gate = LiveOverlayScrollGate()
        gate.scrolled(interruptingTranslation: false, at: .now.advanced(by: .seconds(-2)))
        let expired = gate
        try await expired.waitForNewTranslations()
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await expired.waitForNewTranslations()
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }
}
