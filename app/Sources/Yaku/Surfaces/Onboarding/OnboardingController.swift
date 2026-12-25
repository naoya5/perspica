import AppKit
import QuartzCore
import SwiftUI
import YakuCore

/// Runs the first-run guide (SPEC 4.7).
///
/// Three windows share one Polly. She comes out of the light in `front`, above
/// everything; moves to `back`, just under the Dock, once the desktop is clear
/// again; and leaps into the card's own window, where she stays. Each frame is
/// drawn into the window she is in, and into both while she changes windows,
/// so the change cannot be seen. At the end she flies into the menu bar.
@MainActor
final class OnboardingController: NSObject, NSWindowDelegate {
    static let shared = OnboardingController()

    /// Set once at launch.
    var model: ManagerModel?
    var menuBarIcon: () -> NSRect? = { nil }

    private enum Host { case none, entrance, card, flight }

    private var host = Host.none
    private var screen: NSScreen? { didSet { screenFrame = screen?.frame ?? .zero } }
    /// Where the guide is. Kept, because a screen that is gone cannot be asked.
    private var screenFrame = NSRect.zero
    private var flow: OnboardingFlow?
    private var renderer: StageRenderer?
    private var director: StageDirector?
    private var canvas = StageCanvas()

    private var front: StageWindow?
    private var back: StageWindow?
    private var card: OnboardingCardWindow?
    private var frontStage: StageLayerView?
    private var backStage: StageLayerView?
    private var cardStage: StageLayerView?
    private let beacon = IconBeacon()

    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    private var wakeUp: Task<Void, Never>?
    private var permissionCheck: Task<Void, Never>?
    private var monitors: [Any] = []

    /// 1 while she is in the front window, 0 when the back window has her.
    private var frontShare: Float = 1
    /// Frames in which both windows still show her.
    private var overlap = 0
    /// The card gives way when she lands on it.
    private var bounce = Spring(0, hertz: 3.0, damping: 0.36)
    private var rest = NSPoint.zero
    private var seenOrigin = NSPoint.zero
    private var isLeaving = false
    /// Where she goes when the guide is done, on the card's screen.
    private var home: Home?

    private enum Home {
        case icon(NSRect)
        /// Beside a notch there is not room for every icon: macOS hides those
        /// that do not fit, and a new one is the first to go.
        case notch(NSRect)

        var frame: NSRect {
            switch self {
            case .icon(let frame), .notch(let frame): frame
            }
        }
    }

    var isOpen: Bool { host != .none }

    // MARK: opening

    func open(step: OnboardingFlow.Step = .welcome, entrance: Bool = true) {
        guard !isOpen else { return raise() }
        guard let model, let screen = Self.screenWithPointer() else { return }
        self.screen = screen
        model.refreshInstalled()
        PermissionState.shared.refresh()
        isLeaving = false
        let flow = OnboardingFlow(step: step)
        flow.onStep = { [weak self] in self?.pageChanged($0) }
        flow.onReaction = { [weak self] in self?.react(to: $0) }
        flow.onFinish = { [weak self] in self?.finish() }
        flow.onClose = { [weak self] in self?.close() }
        self.flow = flow

        let started = CACurrentMediaTime()
        renderer = Self.makeRenderer()
        let ready = Int((CACurrentMediaTime() - started) * 1000)
        makeCard(on: screen, flow: flow, model: model)
        let plays = entrance && renderer != nil && !AppearanceOverrides.reduceMotion
        AppLog.write("onboarding: open page=\(step.rawValue) entrance=\(plays) "
            + "stage=\(renderer == nil ? "none" : "\(ready)ms")")
        startWatching()
        if plays {
            startEntrance(on: screen)
        } else {
            showCardAtOnce()
        }
        pageChanged(step, ducking: false)
    }

    private static func screenWithPointer() -> NSScreen? {
        if let index = DemoOptions.current.screen, NSScreen.screens.indices.contains(index) {
            return NSScreen.screens[index]
        }
        return NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private static func makeRenderer() -> StageRenderer? {
        guard let renderer = StageRenderer(picture: { part in
            // Through SwiftUI: AppKit does not find the asset catalog of a
            // binary that is not in a bundle, and verification runs use one.
            ImageRenderer(content: Image("Polly/Rig/\(part.rawValue)")).cgImage
        }), let hello = StageWords.speech("Hello"), let konnichiwa = StageWords.speech("こんにちは") else { return nil }
        renderer.setLetters(hello, for: .speechLeft)
        renderer.setLetters(konnichiwa, for: .speechRight)
        return renderer
    }

    /// `--demo-next-at`: what a click does during the entrance. On a page the
    /// button may ask for something first, so this goes on without it.
    func demoAdvance() {
        AppLog.write("demo: onboarding next")
        if host == .entrance { skipEntrance() } else { flow?.advance() }
    }

    private func raise() {
        guard host == .card, let card else { return }
        WindowActivation.shared.activate(card, needsSceneSettle: false)
    }

    /// The card's edge, in the coordinates of its window.
    private static let edge = SIMD2<Float>(
        Float(OnboardingLayout.window.width / 2), Float(OnboardingLayout.below))

    private func makeCard(on screen: NSScreen, flow: OnboardingFlow, model: ManagerModel) {
        let size = OnboardingLayout.window
        // Polly and the tallest page together sit in the middle of the screen.
        let area = screen.visibleFrame
        let middle = area.midY + (OnboardingLayout.tallestPage - OnboardingLayout.polly) / 2
        // On a small screen lower, so that the leap stays on it.
        let highest = screen.frame.maxY - CGFloat(StageDirector.headroom)
        let edge = max(min(middle, highest), area.minY + OnboardingLayout.tallestPage + 12)
        rest = NSPoint(x: (area.midX - size.width / 2).rounded(), y: (edge - OnboardingLayout.below).rounded())
        seenOrigin = rest

        let window = OnboardingCardWindow(
            contentRect: NSRect(origin: rest, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "Perspica へようこそ"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.animationBehavior = .none
        window.appearance = NSAppearance(named: .darkAqua)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        // The demo backdrop covers ordinary windows (SPEC 15).
        if DemoOptions.current.backdrop != nil { window.level = .floating }
        window.delegate = self
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let hosting = NSHostingView(rootView: OnboardingCard(flow: flow, model: model))
        hosting.sizingOptions = []
        hosting.frame = content.bounds
        hosting.autoresizingMask = [.width, .height]
        content.addSubview(hosting)
        if let renderer {
            let stage = StageLayerView(renderer: renderer, frame: content.bounds, hasLight: false)
            stage.autoresizingMask = [.width, .height]
            content.addSubview(stage)
            cardStage = stage
        }
        window.contentView = content
        window.setFrameOrigin(rest)
        card = window
    }

    // MARK: the entrance

    private func startEntrance(on screen: NSScreen) {
        guard let renderer, let card else { return showCardAtOnce() }
        let size = screen.frame.size
        let place = StageDirector.Place(
            size: SIMD2(Float(size.width), Float(size.height)),
            light: SIMD2(Float(size.width / 2), 0),
            card: Self.edge + offset(of: card.frame.origin, from: screen.frame.origin))
        let words = StageWords()
        if let words { renderer.setLetters(words.image, for: .words) }
        director = StageDirector(place: place, words: WordField(words))
        director?.begin()

        let bounds = NSRect(origin: .zero, size: size)
        let frontStage = StageLayerView(renderer: renderer, frame: bounds, hasLight: true)
        let backStage = StageLayerView(renderer: renderer, frame: bounds, hasLight: false)
        let front = StageWindow(screen: screen, level: .popUpMenu, content: frontStage)
        // Under the Dock: it comes back in front of her.
        let dock = Int(CGWindowLevelForKey(.dockWindow))
        let back = StageWindow(screen: screen, level: NSWindow.Level(rawValue: dock - 1), content: backStage)
        // The whole screen takes the click that skips, clear or not.
        front.ignoresMouseEvents = false
        front.onSkip = { [weak self] in self?.skipEntrance() }
        back.onSkip = { [weak self] in self?.skipEntrance() }
        (self.front, self.back, self.frontStage, self.backStage) = (front, back, frontStage, backStage)
        frontShare = 1
        overlap = 0
        host = .entrance

        card.orderFrontRegardless()
        back.orderFrontRegardless()
        WindowActivation.shared.activate(front, needsSceneSettle: false)
        run()
    }

    private func skipEntrance() {
        guard host == .entrance else { return }
        AppLog.write("onboarding: entrance skipped")
        director?.skip()
    }

    /// Without the entrance: the card fades in with Polly already behind it.
    private func showCardAtOnce() {
        guard let card, let flow else { return }
        let still = AppearanceOverrides.reduceMotion
        if renderer != nil {
            let place = StageDirector.Place(
                size: SIMD2(Float(screen?.frame.width ?? 1440), Float(screen?.frame.height ?? 900)),
                light: .zero, card: Self.edge)
            director = StageDirector(place: place, words: WordField(nil))
            director?.rig.canBlink = !still
            director?.appear(at: Self.edge, still: still)
        }
        host = .card
        WindowActivation.shared.activate(card, needsSceneSettle: false)
        withAnimation(still ? .easeOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.80)) {
            flow.isCardShown = true
        }
        flow.areWordsShown = true
        run()
    }

    /// She has landed: from now on the card's window is the stage.
    private func moveToCard(speed: Float) {
        guard let card, let screen, let flow else { return }
        let origin = offset(of: card.frame.origin, from: screen.frame.origin)
        director?.shift(by: -origin)
        director?.place.card = Self.edge
        host = .card
        overlap = 4
        back?.ignoresMouseEvents = true
        if frontShare < 1 {
            front?.orderOut(nil)
            (front, frontStage) = (nil, nil)
        }
        seenOrigin = card.frame.origin
        rest = card.frame.origin
        bounce.velocity = -min(speed, 2200) * 0.10
        WindowActivation.shared.activate(card, needsSceneSettle: false)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(90))
            flow.areWordsShown = true
        }
        AppLog.write("onboarding: landed on the card")
    }

    // MARK: pages

    private func pageChanged(_ step: OnboardingFlow.Step) { pageChanged(step, ducking: true) }

    private func pageChanged(_ step: OnboardingFlow.Step, ducking: Bool) {
        director?.take(pose(for: step), ducking: ducking && host == .card)
        if step == .menuBar { findHome() } else { beacon.hide() }
        watchPermission(step == .permission)
        if AppearanceOverrides.reduceMotion { settleAtOnce() }
        wake()
    }

    private func pose(for step: OnboardingFlow.Step) -> StageDirector.Pose {
        switch step {
        case .welcome:
            // High enough for her smile.
            return .init(rise: 40)
        case .model:
            return .init()
        case .permission:
            // She does not look until she may.
            return PermissionState.shared.accessibilityGranted ? .init(rise: 40) : .init(wings: .cover, rise: 70, lid: 0.9)
        case .menuBar:
            return .init(rise: 30, lean: 0.04)
        }
    }

    private func react(to reaction: OnboardingFlow.Reaction) {
        guard host == .card else { return }
        switch reaction {
        case .poke:
            director?.cheer(for: 0.9)
        case .picked(let entry):
            // The big one makes her eyes go wide.
            let isHeavy = entry.id == ModelCatalog.models.last?.id
            director?.take(isHeavy ? .init(rise: -30, lid: 1.16, lean: -0.05) : pose(for: .model), ducking: false)
            director?.rig.squash.velocity = isHeavy ? 1.5 : 0.7
        case .turned:
            // To the licence and back: the card has a new page, as after a step.
            director?.take(pose(for: .model), ducking: true)
        case .fetched:
            director?.cheer(for: 1.4)
        case .granted:
            director?.take(pose(for: .permission), ducking: false)
            director?.cheer(for: 1.4)
            // The reader is still in System Settings.
            raise()
        }
        if AppearanceOverrides.reduceMotion { settleAtOnce() }
        wake()
    }

    /// The permission is granted in another app, so it is asked for once a
    /// second while its page is open.
    private func watchPermission(_ watches: Bool) {
        permissionCheck?.cancel()
        permissionCheck = nil
        guard watches, !PermissionState.shared.accessibilityGranted else { return }
        permissionCheck = Task { @MainActor in
            while !Task.isCancelled, !PermissionState.shared.accessibilityGranted {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if PermissionState.isTrusted { PermissionState.shared.refresh() }
            }
        }
    }

    // MARK: leaving

    /// Finds the menu bar icon on the card's screen and shows it to the reader.
    private func findHome() {
        beacon.hide()
        home = whereHomeIs()
        flow?.isIconBehindNotch = false
        switch home {
        case .icon(let frame): beacon.show(around: frame)
        case .notch: flow?.isIconBehindNotch = true
        case nil: break
        }
        AppLog.write("onboarding: home=\(home.map { "\($0)" } ?? "none")")
    }

    /// Every screen has its own menu bar, but the status item only reports its
    /// place in the one in use. In the others it is as far from the right edge.
    private func whereHomeIs() -> Home? {
        guard let icon = menuBarIcon(), icon.height > 0,
              let bar = NSScreen.screens.first(where: { $0.frame.intersects(icon) }),
              let screen = card?.screen ?? screen else { return nil }
        let here = icon.offsetBy(dx: screen.frame.maxX - bar.frame.maxX, dy: screen.frame.maxY - bar.frame.maxY)
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              here.minX < right.minX else { return .icon(here) }
        return .notch(NSRect(x: left.maxX, y: right.minY, width: right.minX - left.maxX, height: right.height))
    }

    private func finish() {
        guard !isLeaving else { return }
        isLeaving = true
        AppSettings.shared.hasSeenOnboarding = true
        AppLog.write("onboarding: finished")
        beacon.hide()
        guard let home = whereHomeIs(), startFlight(to: home.frame) else {
            return dissolve { WindowBridge.shared.openManager() }
        }
    }

    /// Out of the card and into the menu bar, in a window above both.
    private func startFlight(to goal: NSRect) -> Bool {
        guard let renderer, let card, let flow, director != nil, host == .card, !AppearanceOverrides.reduceMotion,
              let screen = card.screen ?? screen else { return false }
        self.screen = screen
        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        let stage = StageLayerView(renderer: renderer, frame: bounds, hasLight: true)
        let window = StageWindow(screen: screen, level: .popUpMenu, content: stage)
        window.ignoresMouseEvents = true
        (front, frontStage) = (window, stage)
        let origin = offset(of: card.frame.origin, from: screen.frame.origin)
        director?.shift(by: origin)
        director?.place.size = SIMD2(Float(bounds.width), Float(bounds.height))
        director?.light.height = Float(bounds.height)
        director?.leave(to: SIMD2(Float(goal.midX - screen.frame.minX), Float(goal.midY - screen.frame.minY)))
        host = .flight
        overlap = 4
        window.orderFrontRegardless()
        flow.areWordsShown = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            withAnimation(.easeIn(duration: 0.26)) { flow.isCardShown = false }
        }
        wake()
        return true
    }

    /// The reader closed the card. The guide comes back next time.
    private func close() {
        guard !isLeaving, isOpen else { return }
        isLeaving = true
        AppLog.write("onboarding: closed page=\(flow?.step.rawValue ?? 0)")
        // She lets go and drops behind it.
        if !AppearanceOverrides.reduceMotion {
            director?.take(.init(wings: .down, rise: -900), ducking: false)
            wake()
        }
        // A licence that was open here would come up in the manager next.
        dissolve { self.model?.licenseModel = nil }
    }

    private func dissolve(then: @escaping @MainActor () -> Void) {
        beacon.hide()
        flow?.areWordsShown = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            withAnimation(.easeIn(duration: 0.20)) { self.flow?.isCardShown = false }
            self.fadeCard(over: 0.26)
            try? await Task.sleep(for: .milliseconds(280))
            self.tearDown()
            then()
        }
    }

    private func fadeCard(over seconds: TimeInterval) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = seconds
            card?.animator().alphaValue = 0
        }
    }

    private func tearDown() {
        guard isOpen else { return }
        host = .none
        link?.invalidate()
        link = nil
        wakeUp?.cancel()
        watchPermission(false)
        beacon.hide()
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        NotificationCenter.default.removeObserver(self)
        for window in [front, back, card].compactMap({ $0 }) {
            window.delegate = nil
            window.orderOut(nil)
        }
        (front, back, card) = (nil, nil, nil)
        (frontStage, backStage, cardStage) = (nil, nil, nil)
        director = nil
        renderer = nil
        flow = nil
        home = nil
        canvas = StageCanvas()
        AppLog.write("onboarding: windows gone")
    }

    // MARK: frames

    private func startWatching() {
        // The pointer moves while nothing is drawn: her eyes have to notice.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.wake() }
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.wake() }
            return event
        }) { monitors.append(monitor) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// Also posted when only the Dock changes its size, as it does when this
    /// app's icon joins a full one. Only a screen that is gone counts: then the
    /// same page opens again on one that is there.
    @objc private func screensChanged() {
        guard let old = flow, !NSScreen.screens.contains(where: { $0.frame == screenFrame }) else { return }
        // A card that is fading out takes itself away.
        if isLeaving, host == .card { return }
        AppLog.write("onboarding: its screen is gone")
        tearDown()
        if isLeaving { return WindowBridge.shared.openManager() }
        open(step: old.step, entrance: false)
        flow?.picked = old.picked
        flow?.wanted = old.wanted
    }

    private func run() {
        link?.invalidate()
        guard renderer != nil, let screen = card?.screen ?? screen else { return }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        lastFrame = 0
    }

    /// Frames are only drawn while something moves.
    private func wake() {
        guard let link, link.isPaused, isOpen else { return }
        lastFrame = 0
        link.isPaused = false
    }

    private func sleepUntilBlink() {
        link?.isPaused = true
        wakeUp?.cancel()
        guard let seconds = director?.rig.secondsToBlink, !AppearanceOverrides.reduceMotion else { return }
        wakeUp = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Double(max(seconds, 0.02))))
            guard !Task.isCancelled else { return }
            self?.wake()
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        // A late frame slows her down instead of making her jump.
        let dt = lastFrame == 0 ? 1 / 120 : min(max(now - lastFrame, 0.001), 0.04)
        lastFrame = now
        step(Float(dt))
    }

    private func step(_ dt: Float) {
        guard director != nil, let renderer else { return }
        if host == .card { followCard(dt) }
        let events = director?.step(dt, cursor: pointer()) ?? []
        for event in events {
            switch event {
            case .showCard:
                withAnimation(.spring(response: 0.50, dampingFraction: 0.84)) { flow?.isCardShown = true }
            case .landed(let speed):
                moveToCard(speed: speed)
            case .arrived:
                Task { @MainActor in
                    // Making the manager's window can hold up a few frames,
                    // so it waits until the last light is almost gone.
                    try? await Task.sleep(for: .milliseconds(500))
                    WindowBridge.shared.openManager()
                }
            }
        }
        draw(renderer)
        if host == .entrance {
            handOver(dt)
            passMenuBar()
        }
        if overlap > 0 {
            overlap -= 1
            if overlap == 0 { finishMove() }
        }
        if host == .card, overlap == 0, back != nil, director?.hasWords == false {
            back?.orderOut(nil)
            (back, backStage) = (nil, nil)
        }
        guard let director, !director.isMoving, bounce.isSettled(within: 0.05), overlap == 0 else { return }
        if director.act == .gone { return tearDown() }
        if host == .card { sleepUntilBlink() }
    }

    private func draw(_ renderer: StageRenderer) {
        guard let director else { return }
        canvas.clear()
        let polly = director.draw(into: &canvas) { renderer.size(of: $0) }
        var targets: [StageRenderer.Target] = []
        func add(_ stage: StageLayerView?, origin: SIMD2<Float> = .zero, draws: Range<Int>? = nil) {
            guard let stage else { return }
            targets.append(.init(
                layer: stage.sprites, origin: origin,
                size: SIMD2(Float(stage.bounds.width), Float(stage.bounds.height)),
                draws: draws ?? 0..<canvas.draws.count))
        }
        var light: StageLight?
        switch host {
        case .none:
            return
        case .entrance:
            if frontShare > 0 {
                add(frontStage)
                light = director.light
                frontStage?.setBlur(CGFloat(director.blur))
                frontStage?.sprites.opacity = frontShare
            }
            if frontShare < 1 { add(backStage) }
        case .card:
            // The words she lost in the leap fade where they fell, in the back window.
            add(cardStage, draws: polly..<canvas.draws.count)
            if let card, let screen {
                let origin = overlap > 0 ? card.frame.origin : rest
                add(backStage, origin: -offset(of: origin, from: screen.frame.origin), draws: overlap > 0 ? nil : 0..<polly)
            }
        case .flight:
            add(frontStage)
            light = director.light
            if overlap > 0, let card, let screen {
                add(cardStage, origin: offset(of: card.frame.origin, from: screen.frame.origin))
            }
        }
        if var shown = light, let stage = frontStage {
            shown.origin = .zero
            shown.size = SIMD2(Float(stage.bounds.width), Float(stage.bounds.height))
            light = shown
        }
        renderer.draw(canvas: canvas, on: targets, light: light, lightLayer: light == nil ? nil : frontStage?.light)
    }

    /// When the desktop is clear again she moves under the Dock, which fades
    /// back in over her.
    private func handOver(_ dt: Float) {
        guard let director, director.act != .light, director.blur <= 0, frontShare > 0 else { return }
        if frontShare == 1 { back?.makeKeyAndOrderFront(nil) }
        // The last of the ring may still be on its way out.
        frontShare = max(frontShare - dt / 0.26, director.light.isDark ? 0 : 0.0001)
        if frontShare == 0 {
            front?.orderOut(nil)
            (front, frontStage) = (nil, nil)
        }
    }

    /// She leaps from behind the Dock, and in front of the menu bar: without
    /// this it would cut off her crest at the top.
    private func passMenuBar() {
        guard let back, let screen, let director, director.act == .leap, back.level != .popUpMenu else { return }
        let dock = screen.visibleFrame.minY - screen.frame.minY
        if CGFloat(director.rig.base.value.y) > dock { back.level = .popUpMenu }
    }

    private func finishMove() {
        switch host {
        case .card:
            front?.orderOut(nil)
            (front, frontStage) = (nil, nil)
            // What is left in it belongs behind her, and behind the card.
            if let back, let card {
                back.level = card.level
                back.order(.below, relativeTo: card.windowNumber)
            }
        case .flight:
            // Hidden, not cleared: a second frame for the same refresh was
            // never shown, and the card kept a picture of her.
            cardStage?.isHidden = true
        case .none, .entrance:
            break
        }
    }

    /// The card's own movement: it gives way under her, and when it is dragged
    /// she swings behind it.
    private func followCard(_ dt: Float) {
        guard let card else { return }
        if !bounce.isSettled(within: 0.05) {
            bounce.step(dt)
            let dip = bounce.isSettled(within: 0.05) ? 0 : CGFloat(bounce.value)
            card.setFrameOrigin(NSPoint(x: rest.x, y: rest.y + dip))
            seenOrigin = card.frame.origin
            return
        }
        let origin = card.frame.origin
        let moved = offset(of: origin, from: seenOrigin)
        seenOrigin = origin
        if moved != .zero { director?.drag(by: moved) }
        guard !AppearanceOverrides.reduceMotion else { return }
        if flow?.step == .menuBar, !isLeaving, let home {
            director?.rig.look(at: offset(of: NSPoint(x: home.frame.midX, y: home.frame.midY), from: origin))
        } else {
            director?.rig.look(at: pointer())
        }
    }

    private func pointer() -> SIMD2<Float> {
        let origin = host == .card ? card?.frame.origin : screen?.frame.origin
        return offset(of: NSEvent.mouseLocation, from: origin ?? .zero)
    }

    private func offset(of point: NSPoint, from origin: NSPoint) -> SIMD2<Float> {
        SIMD2(Float(point.x - origin.x), Float(point.y - origin.y))
    }

    /// Reduce Motion: she is in the new pose without having moved there.
    private func settleAtOnce() {
        guard host == .card else { return }
        for _ in 0..<360 { _ = director?.step(1 / 60, cursor: .zero) }
    }

    // MARK: NSWindowDelegate

    nonisolated func windowDidMove(_ notification: Notification) {
        MainActor.assumeIsolated { wake() }
    }

    nonisolated func windowDidChangeScreen(_ notification: Notification) {
        MainActor.assumeIsolated {
            guard host == .card, link != nil else { return }
            if let screen = card?.screen { screenFrame = screen.frame }
            if flow?.step == .menuBar { findHome() }
            run()
        }
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { tearDown() }
    }
}
