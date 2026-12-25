import AppKit
import QuartzCore

/// A clear window over a whole screen that the stage is drawn in.
final class StageWindow: NSPanel {
    /// A click, or Return, Space or Escape: the reader wants to go on.
    var onSkip: () -> Void = {}

    init(screen: NSScreen, level: NSWindow.Level, content: NSView) {
        super.init(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        // The light and the blur are dark on every desktop.
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = content
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func mouseDown(with event: NSEvent) { onSkip() }

    override func keyDown(with event: NSEvent) {
        let (enter, space, escape, keypadEnter): (UInt16, UInt16, UInt16, UInt16) = (36, 49, 53, 76)
        if [enter, space, escape, keypadEnter].contains(event.keyCode) { onSkip() }
    }
}

/// The clear window around the card.
final class OnboardingCardWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The Metal layers of one window: the light, if it shows any, and in front of
/// it the words and Polly. Clicks go through to what is behind.
final class StageLayerView: NSView {
    let sprites: CAMetalLayer
    let light: CAMetalLayer?
    private let blur: NSVisualEffectView?

    init(renderer: StageRenderer, frame: NSRect, hasLight: Bool) {
        sprites = renderer.makeLayer(scale: 1)
        light = hasLight ? renderer.makeLayer(scale: 1) : nil
        blur = hasLight ? NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size)) : nil
        super.init(frame: frame)
        wantsLayer = true
        if let blur {
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.alphaValue = 0
            blur.autoresizingMask = [.width, .height]
            addSubview(blur)
        }
        let layers = NSView(frame: NSRect(origin: .zero, size: frame.size))
        layers.wantsLayer = true
        layers.autoresizingMask = [.width, .height]
        addSubview(layers)
        for layer in [light, sprites].compactMap({ $0 }) { layers.layer?.addSublayer(layer) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        fit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fit()
    }

    /// 0 shows the desktop, 1 hides it behind dark frosted glass.
    func setBlur(_ amount: CGFloat) { blur?.alphaValue = amount }

    private func fit() {
        let scale = window?.backingScaleFactor ?? 2
        func fit(_ layer: CAMetalLayer, _ scale: CGFloat) {
            layer.frame = bounds
            layer.contentsScale = scale
            let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
            if layer.drawableSize != size, size.width > 0, size.height > 0 { layer.drawableSize = size }
        }
        fit(sprites, scale)
        // Light has no edges, so half the pixels look the same.
        if let light { fit(light, scale / 2) }
    }
}

/// Rings that open around the menu bar icon while the last page points at it.
@MainActor
final class IconBeacon {
    private var window: NSPanel?

    func show(around icon: NSRect) {
        hide()
        let side: CGFloat = 120
        let panel = NSPanel(
            contentRect: NSRect(x: icon.midX - side / 2, y: icon.midY - side / 2, width: side, height: side),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let view = NSView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        view.wantsLayer = true
        panel.contentView = view
        let still = AppearanceOverrides.reduceMotion
        for index in 0..<(still ? 1 : 2) {
            let ring = CAShapeLayer()
            ring.frame = view.bounds
            ring.path = CGPath(ellipseIn: view.bounds.insetBy(dx: 34, dy: 34), transform: nil)
            ring.fillColor = nil
            ring.strokeColor = NSColor(srgbRed: 1, green: 0.882, blue: 0.290, alpha: 1).cgColor
            ring.lineWidth = 2.5
            view.layer?.addSublayer(ring)
            guard !still else { continue }
            ring.opacity = 0
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.45
            grow.toValue = 1.9
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 0.95, 0]
            fade.keyTimes = [0, 0.18, 1]
            let pulse = CAAnimationGroup()
            pulse.animations = [grow, fade]
            pulse.duration = 1.7
            pulse.beginTime = CACurrentMediaTime() + 0.25 + Double(index) * 0.45
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            // It stops by itself, so an open guide costs nothing.
            pulse.repeatCount = 5
            ring.add(pulse, forKey: "pulse")
        }
        panel.orderFrontRegardless()
        window = panel
    }

    func hide() {
        window?.orderOut(nil)
        window = nil
    }
}
