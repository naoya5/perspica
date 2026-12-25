import Foundation
import Testing
@testable import YakuCore

@Suite("Motion")
struct MotionTests {
    /// Runs a spring for `seconds` at `rate` frames a second.
    private func run(_ spring: Spring, to target: Float, seconds: Float, rate: Float) -> Spring {
        var spring = spring
        spring.target = target
        for _ in 0..<Int((seconds * rate).rounded()) { spring.step(1 / rate) }
        return spring
    }

    @Test("a spring moves the same at 60 and at 120 frames a second", arguments: [0.36, 0.7, 1.0] as [Float])
    func frameRate(damping: Float) {
        let spring = Spring(0, hertz: 3, damping: damping)
        for seconds in [0.1, 0.25, 0.5] as [Float] {
            let slow = run(spring, to: 100, seconds: seconds, rate: 60)
            let fast = run(spring, to: 100, seconds: seconds, rate: 120)
            #expect(abs(slow.value - fast.value) < 0.05)
            #expect(abs(slow.velocity - fast.velocity) < 1)
        }
    }

    @Test("a spring comes to rest on its target")
    func settles() {
        let spring = Spring(0, hertz: 3, damping: 0.36)
        #expect(!run(spring, to: 100, seconds: 0.2, rate: 120).isSettled(within: 0.05))
        let rested = run(spring, to: 100, seconds: 3, rate: 120)
        #expect(rested.isSettled(within: 0.05))
        #expect(abs(rested.value - 100) < 0.05)
    }

    @Test("only a spring with little damping goes past its target")
    func overshoot() {
        func highest(_ damping: Float) -> Float {
            var spring = Spring(0, hertz: 3, damping: damping)
            spring.target = 100
            return (0..<240).reduce(Float(0)) { highest, _ in
                spring.step(1 / 120)
                return max(highest, spring.value)
            }
        }
        #expect(highest(0.4) > 115)
        #expect(highest(1) <= 100.01)
    }

    @Test("a long frame does not make a spring explode")
    func longFrame() {
        var spring = Spring(0, hertz: 8, damping: 0.2)
        spring.target = 100
        spring.velocity = 5000
        for _ in 0..<20 { spring.step(0.5) }
        #expect(abs(spring.value - 100) < 0.1)
    }

    @Test("a throw starts, turns and lands where it should")
    func thrown() {
        let leap = Throw(from: 40, to: 500, height: 640, duration: 0.68)
        #expect(abs(leap.position(at: 0) - 40) < 0.01)
        #expect(abs(leap.position(at: leap.top) - 640) < 0.01)
        #expect(abs(leap.position(at: 0.68) - 500) < 0.01)
        #expect(leap.top > 0 && leap.top < 0.68)
        #expect(leap.landingSpeed > 0)
    }

    @Test("a throw always goes over both of its ends")
    func thrownTooLow() {
        let leap = Throw(from: 100, to: 300, height: 200, duration: 0.5)
        #expect(leap.height > 300)
        #expect(abs(leap.position(at: 0.5) - 300) < 0.01)
    }
}
