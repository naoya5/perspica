import simd
import YakuCore

/// What happens on the stage, and when: the light, Polly's entrance, her
/// greeting, the leap onto the card, and at the end the flight into the menu
/// bar. It knows nothing about windows: it reports what they have to follow.
struct StageDirector: Sendable {
    /// Where things are, in stage points: the screen with y up from its bottom edge.
    struct Place: Sendable {
        var size: SIMD2<Float>
        /// Where the light rises: the middle of the bottom edge.
        var light: SIMD2<Float>
        /// The middle of the card's top edge.
        var card: SIMD2<Float>
    }

    enum Act: Sendable { case idle, light, greeting, crouch, leap, card, leaving, gone }

    enum Event: Sendable {
        /// The card should start to condense.
        case showCard
        /// She holds the card now. How hard she came down, in points a second.
        case landed(Float)
        /// She has disappeared into the menu bar.
        case arrived
    }

    /// Her size on the card, in points per design unit.
    static let cardScale: Float = 0.30
    /// The height of the edge on her body when she looks over the card.
    static let cardEdge: Float = 534
    /// How high her underside goes over the edge when she leaps onto the card,
    /// and what that needs above the edge, up to the tips of her crest.
    static let clearance: Float = 46
    static let headroom: Float = clearance + 1300 * cardScale

    var rig = PollyRig()
    var light = StageLight()
    var place: Place
    private(set) var act = Act.idle
    private(set) var blur: Float = 0

    private var words: WordField
    private var clock: Float = 0
    private var actClock: Float = 0
    private var emitted: Float = 0
    private var emittedTotal = 0
    private var done: Set<String> = []
    private var flight: Flight?
    private var skipping = false

    /// The leap onto the card, or the flight into the menu bar.
    private struct Flight {
        var from: SIMD2<Float>
        var to: SIMD2<Float>
        var fromScale: Float
        var toScale: Float
        var duration: Float
        var arc: Throw?
    }

    init(place: Place, words: WordField) {
        self.place = place
        self.words = words
    }

    // MARK: the entrance

    private static let pop: Float = 1.18
    private var greets: Float { Self.pop + 0.86 }
    private var translates: Float { Self.pop + 1.50 }
    private var leaves: Float { Self.pop + 2.86 }

    /// Her size when she looks in from the bottom edge.
    private var bigScale: Float { min(max(place.size.y * 0.47, 330), 680) / 1028 }
    private var standing: SIMD2<Float> { SIMD2(place.light.x, -262 * bigScale) }
    private var hiding: SIMD2<Float> { SIMD2(place.light.x, -1340 * bigScale) }

    mutating func begin() {
        act = .light
        clock = 0
        actClock = 0
        rig.scale.jump(to: bigScale)
        rig.base.jump(to: hiding)
        rig.lid.jump(to: 0)
        rig.joy.jump(to: 1)
        light.height = place.size.y
        light.center = place.light - SIMD2(0, place.size.y * 0.012)
    }

    /// Goes on to the card now. Called for a click or a key during the entrance.
    mutating func skip() {
        guard act == .light || act == .greeting, !skipping else { return }
        skipping = true
        if act == .light { clock = max(clock, Self.pop) }
    }

    private mutating func once(_ name: String, at time: Float) -> Bool {
        guard clock >= time, !done.contains(name) else { return false }
        done.insert(name)
        return true
    }

    mutating func step(_ dt: Float, cursor: SIMD2<Float>) -> [Event] {
        clock += dt
        actClock += dt
        light.time += dt
        var events: [Event] = []
        switch act {
        case .light, .greeting: entrance(dt, cursor)
        case .crouch: crouch()
        case .leap: leap(dt, &events)
        case .leaving: leave(dt, &events)
        case .card: perform(dt)
        case .idle, .gone: break
        }
        shine()
        words.step(dt)
        rig.step(dt)
        return events
    }

    private mutating func entrance(_ dt: Float, _ cursor: SIMD2<Float>) {
        // Words rise out of the light until just before she does.
        if clock > 0.12, clock < Self.pop - 0.02 {
            emitted += dt * (18 + 46 * smoothstep(0.1, 0.8, clock))
            while emitted >= 1 {
                emitted -= 1
                words.rise(from: place.light, unit: place.size.y, whole: emittedTotal % 4 == 0)
                emittedTotal += 1
            }
        }
        // First only the tips of the crest look out, and duck again.
        if once("peep", at: Self.pop - 0.62) { rig.base.target = hiding + SIMD2(0, 205 * bigScale) }
        if once("duck", at: Self.pop - 0.24) { rig.base.target = hiding - SIMD2(0, 60 * bigScale) }
        if once("pop", at: Self.pop) {
            act = .greeting
            rig.base.target = standing
            rig.base.y.velocity = 3000 * bigScale
            rig.rim.value = 1.25
            rig.rim.target = 0.34
            rig.mouth.target = 1
            words.push(from: place.light, strength: place.size.y * 0.75)
        }
        if once("wings", at: Self.pop + 0.10) { rig.wings = .raised }
        if once("eyes", at: Self.pop + 0.40) {
            rig.joy.target = 0
            rig.lid.target = 1.12
        }
        if once("calm", at: Self.pop + 0.66) { rig.mouth.target = 0 }
        if clock > Self.pop + 0.42 { rig.look(at: cursor) }

        if once("wave", at: greets - 0.16) {
            rig.wings = .wave
            rig.rim.target = 0
        }
        if once("hello", at: greets) {
            rig.speechLeft.target = 1
            rig.bubbleLeft.velocity = 2.6
            rig.mouth.target = 0.8
            rig.lean.target = -0.045
            rig.lid.target = 1
        }
        if once("shut", at: greets + 0.36) { rig.mouth.target = 0 }
        if once("konnichiwa", at: translates) {
            rig.speechRight.target = 1
            rig.bubbleRight.velocity = 2.6
            rig.mouth.target = 1
            rig.joy.target = 1
            rig.lid.target = 0
            rig.lean.target = 0.05
        }
        if once("quiet", at: leaves - 0.36) {
            rig.wings = .raised
            rig.lean.target = 0
            rig.mouth.target = 0
            rig.joy.target = 0
            rig.lid.target = 1.05
        }
        if once("hush", at: leaves - 0.22) {
            rig.speechLeft.target = 0
            rig.speechRight.target = 0
        }
        if clock > leaves - 0.30 { rig.look(at: place.card + SIMD2(0, 200)) }
        if clock >= leaves || (skipping && clock > Self.pop + 0.52) {
            enter(.crouch)
            rig.speechLeft.target = 0
            rig.speechRight.target = 0
            rig.joy.target = 0
            rig.lid.target = 1
            rig.mouth.target = 0
            rig.lean.target = 0
            rig.wings = .raised
            rig.look(at: place.card + SIMD2(0, 200))
            rig.base.y.hertz = 3.4
            rig.base.target = standing - SIMD2(0, 165 * bigScale)
            rig.squash.velocity = 2.4
        }
    }

    private mutating func enter(_ next: Act) {
        act = next
        actClock = 0
    }

    // MARK: the leap

    private mutating func crouch() {
        guard actClock > 0.19 else { return }
        enter(.leap)
        let from = rig.base.value
        let to = SIMD2(place.card.x, place.card.y - Self.cardEdge * Self.cardScale)
        // Lower where the screen would cut her crest, but always over the edge.
        let room = place.size.y - Self.headroom - place.card.y
        let top = place.card.y + max(Self.clearance + min(room, 0), 8)
        flight = Flight(
            from: from, to: to, fromScale: rig.scale.value, toScale: Self.cardScale, duration: 0.68,
            arc: Throw(from: from.y, to: to.y, height: top, duration: 0.68))
        rig.isInAir = true
        rig.wings = .flap
        rig.mouth.target = 0.9
    }

    private mutating func leap(_ dt: Float, _ events: inout [Event]) {
        guard let flight, let arc = flight.arc else { return }
        let t = min(actClock, flight.duration)
        let along = t / flight.duration
        rig.base.jump(to: SIMD2(
            mix(flight.from.x, flight.to.x, smoothstep(0, 1, along)), arc.position(at: t)))
        rig.scale.jump(to: mix(flight.fromScale, flight.toScale, smoothstep(0, arc.top * 0.86, t)))
        if t > 0.10, !done.contains("card") {
            done.insert("card")
            events.append(.showCard)
        }
        // Over the top she is above the edge, so hiding what is below it cannot be seen.
        if t >= arc.top {
            rig.ledge = place.card.y
            rig.wings = .raised
            rig.mouth.target = 0
        }
        drop(dt, at: rig.place(SIMD2(0, 260)), unit: place.size.y)
        guard actClock >= flight.duration else { return }
        land(speed: arc.landingSpeed)
        events.append(.landed(arc.landingSpeed))
    }

    /// Letters she loses on the way, at the same pace at any frame rate.
    private mutating func drop(_ dt: Float, at point: SIMD2<Float>, unit: Float) {
        emitted += dt * 44
        while emitted >= 1 {
            emitted -= 1
            words.trail(at: point, unit: unit, drift: SIMD2(0, unit * 0.02))
        }
    }

    private mutating func land(speed: Float) {
        enter(.card)
        flight = nil
        rig.isInAir = false
        settle(at: place.card)
        rig.base.y.velocity = -min(speed, 1100)
        rig.squash.velocity = 3.2
        rig.left.grip.velocity = 6
        rig.right.grip.velocity = 6
        rig.blink()
    }

    // MARK: the card

    /// Puts her behind the card whose top edge is centred on `edge`.
    mutating func settle(at edge: SIMD2<Float>) {
        rig.ledge = edge.y
        rig.base.x.hertz = 2.6
        rig.base.y.hertz = 2.6
        rig.base.x.damping = 0.56
        rig.base.y.damping = 0.50
        rig.scale.jump(to: Self.cardScale)
        rig.base.jump(to: SIMD2(edge.x, edge.y - Self.cardEdge * Self.cardScale))
        rig.rim.target = 0
        rig.shadow.target = 0.34
        act = .card
        hold(pose)
    }

    /// Skips the entrance: she comes up behind a card that is already there.
    mutating func appear(at edge: SIMD2<Float>, still: Bool) {
        settle(at: edge)
        guard !still else {
            for spring in [\PollyRig.shadow, \.lid, \.joy, \.mouth] {
                rig[keyPath: spring].value = rig[keyPath: spring].target
            }
            rig.left.shift.jump(to: SIMD2(0, -520))
            rig.right.shift.jump(to: SIMD2(0, -520))
            rig.left.grip.jump(to: 1)
            rig.right.grip.jump(to: 1)
            return
        }
        rig.base.y.value -= 760 * Self.cardScale
        rig.left.shift.jump(to: SIMD2(0, -520))
        rig.right.shift.jump(to: SIMD2(0, -520))
    }

    /// How far she looks over the card, in design units above her usual height.
    mutating func rise(_ units: Float) {
        guard act == .card, let ledge = rig.ledge else { return }
        rig.base.y.target = ledge - (Self.cardEdge - units) * Self.cardScale
    }

    /// How she holds herself on the card while nothing else happens.
    struct Pose: Sendable, Equatable {
        var wings = PollyRig.Wings.grip
        /// Design units above her usual height over the edge.
        var rise: Float = 0
        var lid: Float = 1
        var joy: Float = 0
        var mouth: Float = 0
        var lean: Float = 0
    }

    private var pose = Pose()
    private var cheers: Float = 0
    private var ducks: Float = 0

    /// Changes how she holds herself. Ducking, she goes down behind the card
    /// and comes up again in the new pose, which hides the change of page.
    mutating func take(_ pose: Pose, ducking: Bool) {
        self.pose = pose
        // During the entrance she has her own part to play, and lands in this.
        guard act == .card else { return }
        if ducking {
            ducks = 0.17
            rise(-430)
            rig.lid.target = 0.35
        } else if ducks <= 0, cheers <= 0 {
            hold(pose)
        }
    }

    /// A moment of joy: she hops up, laughs, and goes back to her pose.
    mutating func cheer(for seconds: Float = 1.15) {
        guard act == .card else { return }
        cheers = seconds
        ducks = 0
        hold(Pose(wings: .raised, rise: 150, lid: 0, joy: 1, mouth: 1))
        rig.base.y.velocity += 520 * Self.cardScale * 2
        rig.squash.velocity = -1.6
        rig.bubbleLeft.velocity = 1.6
        rig.bubbleRight.velocity = 1.9
    }

    private mutating func hold(_ pose: Pose) {
        rig.wings = pose.wings
        rig.lid.target = pose.lid
        rig.joy.target = pose.joy
        rig.mouth.target = pose.mouth
        rig.lean.target = pose.lean
        rise(pose.rise)
    }

    private mutating func perform(_ dt: Float) {
        if ducks > 0 {
            ducks -= dt
            if ducks <= 0 {
                hold(pose)
                rig.base.y.velocity += 900 * Self.cardScale
            }
        }
        if cheers > 0 {
            cheers -= dt
            if cheers <= 0 { hold(pose) }
        }
    }

    /// The card was dragged: she trails behind it and swings.
    mutating func drag(by offset: SIMD2<Float>) {
        guard act == .card else { return }
        rig.bend.velocity -= min(max(offset.x * 0.010, -0.5), 0.5)
        rig.lean.velocity += min(max(offset.x * 0.012, -0.6), 0.6)
        rig.crest.velocity += min(max(offset.x * 0.05, -2), 2)
        rig.base.y.velocity -= min(max(offset.y * 3.2, -160), 160)
    }

    // MARK: leaving

    private var exit = SIMD2<Float>.zero

    /// Out of the card and into the menu bar icon at `point`.
    mutating func leave(to point: SIMD2<Float>) {
        guard act == .card else { return }
        enter(.leaving)
        exit = point
        rise(-150)
        rig.squash.velocity = 2.0
        rig.look(at: point)
        rig.joy.target = 0
        rig.lid.target = 1.05
    }

    private mutating func leave(_ dt: Float, _ events: inout [Event]) {
        let crouch: Float = 0.20
        guard actClock > crouch else { return }
        if flight == nil {
            rig.wings = .flap
            rig.mouth.target = 0.9
            rig.isInAir = true
            rig.shadow.target = 0
            flight = Flight(
                from: rig.base.value, to: exit, fromScale: rig.scale.value, toScale: 0.012, duration: 0.98)
        }
        guard let flight else { return }
        let t = min((actClock - crouch) / flight.duration, 1)
        let size = mix(flight.fromScale, flight.toScale, smoothstep(0.10, 1, t))
        // It is her middle that goes into the icon. She climbs first and then
        // goes across, faster and faster, and she is never so high that the
        // top of the screen would cut her crest.
        let middle: Float = 610
        let climb = 1 - pow(1 - t, 2.4)
        let across = t * t * (1.7 - 0.7 * t)
        let ceiling = flight.to.y - 660 * (size - flight.toScale)
        let at = SIMD2(
            mix(flight.from.x, flight.to.x, across),
            mix(flight.from.y + middle * flight.fromScale, ceiling, climb) - middle * size)
        rig.base.jump(to: at)
        rig.scale.jump(to: size)
        // In front of the card as soon as she is above its edge.
        if let ledge = rig.ledge, at.y > ledge - 40 { rig.ledge = nil }
        rig.look(at: exit)
        if t < 0.96 {
            drop(dt, at: rig.place(SIMD2(0, 300)), unit: place.size.y * 0.7)
        }
        guard t >= 1, act == .leaving else { return }
        enter(.gone)
        light.ringCenter = exit
        light.center = exit
        events.append(.arrived)
    }

    // MARK: light

    /// The light of the stage follows the clock of the act.
    private mutating func shine() {
        switch act {
        case .light, .greeting, .crouch, .leap:
            let after = clock - Self.pop
            let gather = smoothstep(0, 0.55, clock)
            let clear = 1 - smoothstep(0.46, 1.28, after)
            light.dim = 0.40 * gather * clear
            blur = smoothstep(0.05, 0.85, clock) * clear
            // It swells, holds its breath, and bursts.
            let breath = 1 - 0.34 * smoothstep(-0.26, -0.03, after) * (1 - smoothstep(-0.01, 0.05, after))
            light.bloom = pow(smoothstep(0, 1.0, clock), 1.15) * breath * (1 - smoothstep(0.25, 1.5, after))
            light.flash = after < 0 ? 0 : exp(-after * 6.5)
            let open = min(max((after - 0.02) / 1.25, 0), 1)
            light.ring = 0.10 + 1.12 * (1 - pow(1 - open, 2.6))
            light.ringLight = after < 0.02 ? 0 : 1.05 * pow(1 - open, 1.5) * smoothstep(0, 0.05, after)
            light.ringCenter = place.light + SIMD2(0, place.size.y * 0.17)
        case .gone:
            // A small ring around the icon she went into.
            let open = min(actClock / 0.62, 1)
            light.dim = 0
            light.bloom = 0
            light.flash = 0
            light.ring = 0.004 + 0.085 * (1 - pow(1 - open, 2.4))
            light.ringLight = 0.95 * pow(1 - open, 1.3)
            light.solid = 0.85
            blur = 0
        case .idle, .card, .leaving:
            light.dim = 0
            light.bloom = 0
            light.flash = 0
            light.ringLight = 0
            blur = 0
        }
    }

    /// True while anything on the stage still changes.
    var isMoving: Bool {
        switch act {
        case .idle: false
        case .card: rig.isMoving || ducks > 0 || cheers > 0 || !words.isEmpty
        case .gone: !light.isDark || !words.isEmpty
        default: true
        }
    }

    // MARK: drawing

    var hasWords: Bool { !words.isEmpty }

    /// Moves everything to another coordinate system without a jump.
    mutating func shift(by offset: SIMD2<Float>) {
        rig.shift(by: offset)
        words.shift(by: offset)
    }

    /// Draws the words and Polly in front of them. Returns the first draw that
    /// is hers, so a window can show one without the other.
    @discardableResult
    func draw(into canvas: inout StageCanvas, size: (StageTexture) -> SIMD2<Float>) -> Int {
        words.draw(into: &canvas)
        let first = canvas.draws.count
        guard act != .idle, act != .gone else { return first }
        rig.draw(into: &canvas, size: size)
        return first
    }
}
