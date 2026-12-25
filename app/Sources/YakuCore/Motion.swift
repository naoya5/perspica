import Foundation
import simd

/// A damped spring. It is solved exactly for the time that passed, so the
/// same targets give the same motion at 60 and at 120 frames a second.
public struct Spring: Sendable {
    public var value: Float
    public var velocity: Float = 0
    public var target: Float
    public var hertz: Float
    /// 1 stops without overshoot.
    public var damping: Float

    public init(_ value: Float, hertz: Float, damping: Float) {
        self.value = value
        self.target = value
        self.hertz = hertz
        self.damping = damping
    }

    public mutating func step(_ dt: Float) {
        let w = 2 * Float.pi * hertz
        let x = value - target
        if damping < 0.999 {
            let wd = w * (1 - damping * damping).squareRoot()
            let decay = exp(-damping * w * dt)
            let (s, c) = (sin(wd * dt), cos(wd * dt))
            let b = (velocity + damping * w * x) / wd
            let moved = decay * (x * c + b * s)
            value = target + moved
            velocity = decay * wd * (b * c - x * s) - damping * w * moved
        } else {
            let decay = exp(-w * dt)
            let b = velocity + w * x
            let moved = (x + b * dt) * decay
            value = target + moved
            velocity = b * decay - w * moved
        }
    }

    public mutating func jump(to value: Float) {
        self.value = value
        target = value
        velocity = 0
    }

    public func isSettled(within tolerance: Float) -> Bool {
        abs(value - target) < tolerance && abs(velocity) < tolerance * 8
    }
}

/// Two springs that move a point.
public struct PointSpring: Sendable {
    public var x: Spring
    public var y: Spring

    public init(_ value: SIMD2<Float> = .zero, hertz: Float, damping: Float) {
        x = Spring(value.x, hertz: hertz, damping: damping)
        y = Spring(value.y, hertz: hertz, damping: damping)
    }

    public var value: SIMD2<Float> { SIMD2(x.value, y.value) }
    public var target: SIMD2<Float> {
        get { SIMD2(x.target, y.target) }
        set { x.target = newValue.x; y.target = newValue.y }
    }

    public mutating func step(_ dt: Float) { x.step(dt); y.step(dt) }
    public mutating func jump(to value: SIMD2<Float>) { x.jump(to: value.x); y.jump(to: value.y) }
    public func isSettled(within tolerance: Float) -> Bool {
        x.isSettled(within: tolerance) && y.isSettled(within: tolerance)
    }
}

/// A thrown thing: up from `from`, over the top at `height`, down to `to`, in
/// exactly `duration` seconds under one constant gravity.
public struct Throw: Sendable {
    public let from: Float
    public let to: Float
    public let height: Float
    public let duration: Float
    /// When it turns, and how strongly it is pulled down.
    public let top: Float
    public let gravity: Float

    /// `height` is raised if needed so that it is above both ends.
    public init(from: Float, to: Float, height: Float, duration: Float) {
        self.from = from
        self.to = to
        self.height = max(height, max(from, to) + 1)
        self.duration = duration
        let up = (self.height - from).squareRoot()
        let down = (self.height - to).squareRoot()
        top = duration * up / (up + down)
        gravity = 2 * (self.height - from) / (top * top)
    }

    public func position(at time: Float) -> Float {
        height - 0.5 * gravity * (time - top) * (time - top)
    }

    /// How fast it falls when it arrives.
    public var landingSpeed: Float { gravity * (duration - top) }
}
