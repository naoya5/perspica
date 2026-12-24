import AppKit
import QuartzCore

/// The processing light (SPEC 6.5) drawn with Core Animation rather than a
/// SwiftUI `TimelineView`.
///
/// A `TimelineView` inside the panel's `NSHostingView` made the hosting view
/// re-render on every tick, which measured 9–13% CPU on its own (a bare
/// `TimelineView` returning `Color.clear` cost 9.2%). The light is only an
/// outline, so it belongs on a GPU-composited layer: a single rotating conic
/// gradient inside a fixed container, masked by concentric continuous-corner
/// border rings so GPU gradient work stays flat regardless of halo smoothness.
final class GlowLayerView: NSView {
    /// (line width, opacity) from the crisp edge outwards. Many thin rings with
    /// a smooth falloff stand in for SPEC 6.5's 18px blur at 35%: a real blur
    /// would have to run every frame and would cost what the SwiftUI timeline
    /// cost. The total is tuned so the outermost rings land near 35% at 18px.
    private static let rings: [(width: CGFloat, opacity: CGFloat)] = [
        (1.5, 1.00),
        (4, 0.26),
        (7, 0.17),
        (10, 0.12),
        (13, 0.09),
        (16, 0.06),
        (19, 0.04),
        (22, 0.02),
    ]

    /// SPEC 6.2's palette, closing on the first colour so the sweep wraps.
    private static let colors: [CGColor] = [0x4F8CFF, 0xB36BFF, 0xFF6FB1, 0xFFB35C, 0x4F8CFF]
        .map { hex -> CGColor in
            let red = CGFloat((hex >> 16) & 0xFF) / 255
            let green = CGFloat((hex >> 8) & 0xFF) / 255
            let blue = CGFloat(hex & 0xFF) / 255
            return CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }

    /// Tuned to match SwiftUI's `.spring(response: 0.34, dampingFraction: 0.84)`.
    private static let layoutResponse: Double = 0.34
    private static let layoutDampingFraction: Double = 0.84

    private var container: CALayer?
    private var gradient: CAGradientLayer?
    private var maskLayer: CALayer?
    private var ringLayers: [CALayer] = []

    private var cornerRadius: CGFloat = 24
    private var cycleSeconds: Double = 2.4
    private var reduceMotion = false
    private var lastBounds: CGRect = .zero
    private var lastCornerRadius: CGFloat = 24
    private(set) var isGlowing = false

    private static let rotationKey = "yaku.glow.rotation"
    private static let pulseKey = "yaku.glow.pulse"
    private static let boundsKey = "yaku.glow.bounds"
    private static let positionKey = "yaku.glow.position"
    private static let cornerRadiusKey = "yaku.glow.cornerRadius"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.opacity = 0
        // Hidden until first activated so idle surfaces pay zero compositing cost.
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("GlowLayerView does not support NSCoder")
    }

    /// Never takes a click; the shape's own views handle input.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func setUpLayersIfNeeded() {
        guard container == nil, let host = layer else { return }

        // The gradient rotates; the mask it is clipped to must not. The mask
        // therefore lives on a fixed container and the single gradient is a
        // child of it so the light stays on the panel's edge.
        let container = CALayer()
        container.masksToBounds = false

        let maskLayer = CALayer()
        maskLayer.backgroundColor = nil
        maskLayer.isOpaque = false
        let white = CGColor(gray: 1, alpha: 1)

        var ringLayers: [CALayer] = []
        ringLayers.reserveCapacity(Self.rings.count)
        for ring in Self.rings {
            // CALayer borders expand inward from the layer's bounds and follow
            // `.continuous` corners, matching SwiftUI's Liquid Glass shape.
            let ringLayer = CALayer()
            ringLayer.backgroundColor = nil
            ringLayer.borderColor = white
            ringLayer.borderWidth = ring.width
            ringLayer.cornerCurve = .continuous
            ringLayer.opacity = Float(ring.opacity)
            maskLayer.addSublayer(ringLayer)
            ringLayers.append(ringLayer)
        }
        container.mask = maskLayer

        let gradient = CAGradientLayer()
        gradient.type = .conic
        gradient.colors = Self.colors
        gradient.locations = [0, 0.25, 0.5, 0.75, 1]
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
        container.addSublayer(gradient)

        host.addSublayer(container)
        self.container = container
        self.gradient = gradient
        self.maskLayer = maskLayer
        self.ringLayers = ringLayers
    }

    /// Applies the current state. `active` fades the light in or out; the other
    /// values are only read while it is on.
    func configure(active: Bool, cornerRadius: CGFloat, cycleSeconds: Double, reduceMotion: Bool) {
        let radiusChanged = cornerRadius != self.cornerRadius
        let animationChanged = cycleSeconds != self.cycleSeconds || reduceMotion != self.reduceMotion
        self.cornerRadius = cornerRadius
        self.cycleSeconds = cycleSeconds
        self.reduceMotion = reduceMotion

        if radiusChanged && !isHidden { needsLayout = true }

        guard active != isGlowing else {
            if active && animationChanged { updateAnimations() }
            return
        }
        isGlowing = active
        if active {
            // The glow only exists while there is work to show.
            setUpLayersIfNeeded()
            isHidden = false
            needsLayout = true
            layoutSubtreeIfNeeded()
            updateAnimations()
            setAlpha(1, duration: 0.15, timing: .easeIn, onComplete: nil)
        } else {
            setAlpha(0, duration: 0.4, timing: .easeOut) { [weak self] in
                guard let self, !self.isGlowing else { return }
                self.removeAnimations()
                self.lastBounds = .zero
                self.isHidden = true
            }
        }
    }

    override func layout() {
        super.layout()
        guard !isHidden,
              let container,
              let gradient,
              let maskLayer
        else { return }
        let bounds = self.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let targetRadius = max(cornerRadius, 0)
        guard bounds != lastBounds || targetRadius != lastCornerRadius else { return }

        // Avoid flying in from `.zero` on the first layout, and skip spring
        // transitions when Reduce Motion is enabled.
        let shouldAnimate = !reduceMotion && lastBounds.width > 0 && lastBounds.height > 0
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        // The rotating gradient must cover the container at every angle, so it
        // is a square as wide as the container's diagonal.
        let side = (bounds.width * bounds.width + bounds.height * bounds.height).squareRoot() * 1.05
        let gradientBounds = CGRect(x: 0, y: 0, width: side, height: side)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        animateFrame(of: container, toBounds: bounds, position: center, animated: shouldAnimate)
        animateFrame(of: maskLayer, toBounds: bounds, position: center, animated: shouldAnimate)

        for ringLayer in ringLayers {
            animateFrame(of: ringLayer, toBounds: bounds, position: center, animated: shouldAnimate)
            animateCornerRadius(of: ringLayer, to: targetRadius, animated: shouldAnimate)
        }

        animateFrame(of: gradient, toBounds: gradientBounds, position: center, animated: shouldAnimate)

        CATransaction.commit()

        lastBounds = bounds
        lastCornerRadius = targetRadius
    }

    private func animateFrame(of target: CALayer, toBounds bounds: CGRect, position: CGPoint, animated: Bool) {
        if animated {
            let fromBounds = target.presentation()?.bounds ?? target.bounds
            let fromPosition = target.presentation()?.position ?? target.position
            target.add(makeSpringAnimation(keyPath: "bounds", from: fromBounds, to: bounds), forKey: Self.boundsKey)
            target.add(makeSpringAnimation(keyPath: "position", from: fromPosition, to: position), forKey: Self.positionKey)
        } else {
            target.removeAnimation(forKey: Self.boundsKey)
            target.removeAnimation(forKey: Self.positionKey)
        }
        target.bounds = bounds
        target.position = position
    }

    private func animateCornerRadius(of target: CALayer, to radius: CGFloat, animated: Bool) {
        if animated && target.cornerRadius != radius {
            let fromRadius = target.presentation()?.cornerRadius ?? target.cornerRadius
            target.add(
                makeSpringAnimation(keyPath: "cornerRadius", from: fromRadius, to: radius),
                forKey: Self.cornerRadiusKey
            )
        } else if !animated {
            target.removeAnimation(forKey: Self.cornerRadiusKey)
        }
        target.cornerRadius = radius
    }

    private func makeSpringAnimation(keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: keyPath)
        let mass: CGFloat = 1
        let omega = 2 * CGFloat.pi / Self.layoutResponse
        animation.mass = mass
        animation.stiffness = mass * omega * omega
        animation.damping = 2 * Self.layoutDampingFraction * omega * mass
        animation.initialVelocity = 0
        animation.fromValue = from
        animation.toValue = to
        animation.duration = animation.settlingDuration
        return animation
    }

    private func updateAnimations() {
        needsLayout = true

        if let gradient {
            if reduceMotion {
                gradient.removeAnimation(forKey: Self.rotationKey)
                gradient.transform = CATransform3DIdentity
            } else {
                gradient.removeAnimation(forKey: Self.rotationKey)
                let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
                rotation.fromValue = 0
                rotation.toValue = 2 * Double.pi
                rotation.duration = cycleSeconds
                rotation.repeatCount = .infinity
                rotation.timingFunction = CAMediaTimingFunction(name: .linear)
                gradient.add(rotation, forKey: Self.rotationKey)
            }
        }

        if reduceMotion {
            removeLayoutAnimations()
            // Reduce motion: no rotation, only a change in brightness (SPEC 6.5).
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.75
            pulse.toValue = 1.0
            pulse.duration = 1.5
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(pulse, forKey: Self.pulseKey)
        } else {
            layer?.removeAnimation(forKey: Self.pulseKey)
        }
    }

    private func removeLayoutAnimations() {
        container?.removeAnimation(forKey: Self.boundsKey)
        container?.removeAnimation(forKey: Self.positionKey)
        maskLayer?.removeAnimation(forKey: Self.boundsKey)
        maskLayer?.removeAnimation(forKey: Self.positionKey)
        gradient?.removeAnimation(forKey: Self.boundsKey)
        gradient?.removeAnimation(forKey: Self.positionKey)
        for ringLayer in ringLayers {
            ringLayer.removeAnimation(forKey: Self.boundsKey)
            ringLayer.removeAnimation(forKey: Self.positionKey)
            ringLayer.removeAnimation(forKey: Self.cornerRadiusKey)
        }
    }

    private func removeAnimations() {
        gradient?.removeAnimation(forKey: Self.rotationKey)
        gradient?.transform = CATransform3DIdentity
        removeLayoutAnimations()
        layer?.removeAnimation(forKey: Self.pulseKey)
    }

    private func setAlpha(
        _ alpha: Float,
        duration: CFTimeInterval,
        timing: CAMediaTimingFunctionName,
        onComplete: (@MainActor () -> Void)?
    ) {
        guard let layer else {
            onComplete?()
            return
        }
        CATransaction.begin()
        if let onComplete {
            CATransaction.setCompletionBlock {
                MainActor.assumeIsolated { onComplete() }
            }
        }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = layer.presentation()?.opacity ?? layer.opacity
        animation.toValue = alpha
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: timing)
        layer.opacity = alpha
        layer.add(animation, forKey: "yaku.glow.fade")
        CATransaction.commit()
    }
}
