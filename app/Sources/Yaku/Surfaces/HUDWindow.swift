import AppKit
import Observation
import SwiftUI
import YakuCore

/// The HUD's window: same construction as the panel (SPEC 4.3), so the
/// frontmost app stays frontmost and only the HUD takes key input.
final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Passes clicks through everywhere outside the glass shape.
@MainActor
final class HUDContainerView: NSView {
    private let model: HUDModel
    private let hosting: NSHostingView<HUDView>
    private let glow: GlowPresenter

    init(model: HUDModel, coordinator: TranslationCoordinator, actions: HUDActions) {
        self.model = model
        self.hosting = NSHostingView(
            rootView: HUDView(model: model, coordinator: coordinator, actions: actions)
        )
        self.glow = GlowPresenter(
            cornerRadius: HUDLayout.cornerRadius,
            shapeRect: {
                HUDLayout.shapeRect(
                    in: CGRect(origin: .zero, size: HUDLayout.windowSize),
                    height: model.contentHeight,
                    flipped: false
                )
            },
            phase: { coordinator.hud.phase },
            isOpen: { model.isVisible }
        )
        super.init(frame: CGRect(origin: .zero, size: HUDLayout.windowSize))
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
        glow.view.frame = shapeRect()
        addSubview(glow.view, positioned: .above, relativeTo: hosting)
        glow.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HUDContainerView does not support NSCoder")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        return shapeRect().contains(local) ? super.hitTest(point) : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        glow.view.frame = shapeRect()
    }

    private func shapeRect() -> CGRect {
        HUDLayout.shapeRect(in: bounds, height: model.contentHeight, flipped: isFlipped)
    }
}

/// Owns the HUD window: showing it near the selection, hiding it again, and
/// the actions its buttons and keys perform.
@MainActor
final class HUDController {
    let model = HUDModel()
    private(set) var capture: SelectionCapture?

    /// Called when the HUD asks for the panel to open.
    var onOpenPanel: (() -> Void)?
    /// Called whenever the HUD's visibility changes, so global monitors can be
    /// detached while idle.
    var onVisibilityChanged: ((Bool) -> Void)?

    private let coordinator: TranslationCoordinator
    private var window: HUDWindow?
    private var anchor: CGRect?
    private var noticeTask: Task<Void, Never>?
    private var replaceTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?

    init(coordinator: TranslationCoordinator) {
        self.coordinator = coordinator
        coordinator.onPendingHUDReplace = { [weak self] in
            self?.replaceSelection()
        }
    }

    var isVisible: Bool { model.isVisible }

    /// True while the HUD is the window taking key input.
    var isKeyWindow: Bool { model.isVisible && window?.isKeyWindow == true }

    // MARK: showing

    func show(capture: SelectionCapture, anchor: CGRect?) {
        noticeTask?.cancel()
        noticeTask = nil
        self.capture = capture
        self.anchor = anchor ?? capture.bounds ?? mouseAnchor()
        model.notice = nil
        model.canReplace = capture.canReplace
        present()
        AppLog.write("hud show anchor=\(String(describing: self.anchor)) canReplace=\(capture.canReplace)")
        coordinator.translateHUD(text: capture.text, context: capture.context, frontApp: capture.frontApp)
    }

    /// `--demo-surface hud --demo-text`: show the HUD for a given string
    /// without going through selection capture.
    func showDemoText(_ text: String, anchor: CGRect?) {
        noticeTask?.cancel()
        noticeTask = nil
        capture = nil
        model.canReplace = false
        model.notice = nil
        self.anchor = anchor ?? mouseAnchor()
        present()
        AppLog.write("hud demo text anchor=\(String(describing: self.anchor))")
        coordinator.translateHUD(text: text, context: nil, frontApp: nil)
    }

    func showNoSelection() {
        showNotice(.noSelection, autoHideAfter: 1.5)
    }

    func showPermissionNeeded() {
        showNotice(.permissionNeeded, autoHideAfter: nil)
    }

    func refreshPermissions(accessibilityGranted: Bool) {
        guard model.isVisible else { return }
        if model.notice == .permissionNeeded, accessibilityGranted {
            hide(reason: "accessibility permission granted")
        } else if model.notice == nil, !accessibilityGranted {
            showPermissionNeeded()
        }
    }

    private func showNotice(_ notice: HUDNotice, autoHideAfter: TimeInterval?) {
        noticeTask?.cancel()
        noticeTask = nil
        clearTask?.cancel()
        clearTask = nil
        coordinator.dismissHUD()
        capture = nil
        model.canReplace = false
        model.notice = notice
        anchor = mouseAnchor()
        present()
        AppLog.write("hud notice \(notice)")
        if let autoHideAfter {
            noticeTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(autoHideAfter * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.hide(reason: "no-selection timeout")
            }
        }
    }

    func hide(reason: String) {
        noticeTask?.cancel()
        noticeTask = nil
        replaceTask?.cancel()
        replaceTask = nil
        clearTask?.cancel()
        clearTask = nil
        guard model.isVisible else { return }
        model.isVisible = false
        window?.ignoresMouseEvents = true
        window?.resignKey()
        capture = nil
        // Cancel work immediately, but keep the text on screen until the
        // 0.16s fade-out finishes so the glass does not flash empty.
        coordinator.cancelHUDRequest()
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self, !self.model.isVisible else { return }
            self.coordinator.clearHUDState()
            self.clearTask = nil
        }
        onVisibilityChanged?(false)
        AppLog.write("hud hide (\(reason))")
    }

    // MARK: actions

    func replaceSelection() {
        guard let capture else { return }
        // Quick Win: never replace the user's selection with stale or partial
        // text while a translation is still streaming; queue replacement until
        // the current translation settles.
        if coordinator.hud.phase == .preparing || coordinator.hud.phase == .translating {
            coordinator.scheduleHUDReplaceWhenDone()
            return
        }
        guard coordinator.hud.phase == .done else { return }
        let text = coordinator.hud.translation
        guard !text.isEmpty else { return }
        guard replaceTask == nil else { return }
        replaceTask = Task { [weak self] in
            defer { self?.replaceTask = nil }
            let replaced = await SelectionReader.replace(capture, with: text)
            guard !Task.isCancelled, let self else { return }
            if replaced {
                self.hide(reason: "replaced")
            }
        }
    }

    func openInPanel() {
        let source = coordinator.hud.sourceText
        guard !source.isEmpty else { return }
        coordinator.openInPanel(source: source)
        hide(reason: "opened in panel")
        onOpenPanel?()
    }

    // MARK: window

    private func present() {
        clearTask?.cancel()
        clearTask = nil
        let window = makeWindowIfNeeded()
        position()
        model.isVisible = true
        window.ignoresMouseEvents = false
        window.makeKeyAndOrderFront(nil)
        onVisibilityChanged?(true)
    }

    private func makeWindowIfNeeded() -> HUDWindow {
        if let window { return window }

        let actions = HUDActions(
            replace: { [weak self] in self?.replaceSelection() },
            openInPanel: { [weak self] in self?.openInPanel() }
        )
        let hosting = HUDContainerView(model: model, coordinator: coordinator, actions: actions)
        hosting.frame = CGRect(origin: .zero, size: HUDLayout.windowSize)

        let window = HUDWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovable = false
        window.isMovableByWindowBackground = false
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = false
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.ignoresMouseEvents = true
        window.contentView = hosting
        window.orderFrontRegardless()

        self.window = window
        observeHeight()
        return window
    }

    /// The shape grows downward from the anchor, so the window is only moved
    /// again when the content grows past the bottom of the screen.
    private func observeHeight() {
        withObservationTracking { [model] in
            _ = model.contentHeight
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.model.isVisible {
                    self.position()
                }
                self.observeHeight()
            }
        }
    }

    private func position() {
        guard let window, let anchor else { return }
        guard let screen = screen(containing: anchor) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let height = model.contentHeight
        let visible = screen.visibleFrame
        let appKitAnchor = ScreenGeometry.appKitRect(fromCG: anchor)
        let shapeTop = shapeTop(appKitAnchor: appKitAnchor, height: height, visible: visible)
        let wantedX = appKitAnchor.midX - HUDLayout.width / 2
        let minX = visible.minX + HUDLayout.screenEdgeInset
        let maxX = max(minX, visible.maxX - HUDLayout.screenEdgeInset - HUDLayout.width)
        let shapeX = min(max(wantedX, minX), maxX)
        let origin = CGPoint(
            x: shapeX - HUDLayout.shadowMargin,
            y: shapeTop - HUDLayout.windowHeight
        )
        let targetFrame = CGRect(origin: origin, size: HUDLayout.windowSize)
        let current = window.frame
        if abs(current.origin.x - targetFrame.origin.x) <= 0.5
            && abs(current.origin.y - targetFrame.origin.y) <= 0.5
            && abs(current.size.width - targetFrame.size.width) <= 0.5
            && abs(current.size.height - targetFrame.size.height) <= 0.5
        {
            return
        }
        window.setFrame(targetFrame, display: true)
        AppLog.write(String(
            format: "hud position anchor=%@ height=%.0f shapeTop=%.0f x=%.0f",
            String(describing: anchor), height, shapeTop, shapeX
        ))
    }

    /// SPEC 4.3: below the selection, or above it when there is no room,
    /// always staying inside `visible` (avoiding menu bar, notch, and Dock).
    private func shapeTop(appKitAnchor: CGRect, height: CGFloat, visible: CGRect) -> CGFloat {
        let minBottom = visible.minY + HUDLayout.screenEdgeInset
        let maxTop = visible.maxY - HUDLayout.screenEdgeInset
        let minTop = min(maxTop, minBottom + height)

        let below = appKitAnchor.minY - HUDLayout.gap
        if below - height >= minBottom {
            return min(max(below, minTop), maxTop)
        }

        let above = appKitAnchor.maxY + HUDLayout.gap + height
        if above <= maxTop {
            return max(above, minTop)
        }

        // Neither side fits cleanly; pick whichever side has more space and clamp.
        let roomBelow = appKitAnchor.minY - minBottom
        let roomAbove = maxTop - appKitAnchor.maxY
        let preferred = roomAbove >= roomBelow ? above : below
        return min(max(preferred, minTop), maxTop)
    }

    private func screen(containing anchor: CGRect) -> NSScreen? {
        let normalized = CGRect(
            x: anchor.minX,
            y: anchor.minY,
            width: max(anchor.width, 1),
            height: max(anchor.height, 1)
        )
        if let matched = ScreenGeometry.screen(containingCGRect: normalized) {
            return matched
        }
        // Fallback for boundary points: pick the nearest display to the anchor center.
        let center = ScreenGeometry.appKitRect(fromCG: normalized)
        let point = CGPoint(x: center.midX, y: center.midY)
        return NSScreen.screens.min { lhs, rhs in
            squaredDistance(from: point, to: lhs.frame) < squaredDistance(from: point, to: rhs.frame)
        }
    }

    private func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    private func mouseAnchor() -> CGRect {
        let primary = ScreenGeometry.primaryHeight
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x, y: primary - mouse.y, width: 1, height: 1)
    }
}
