import simd
import YakuCore

/// Polly as a puppet: a body that squashes and bends, a face that turns and
/// follows a point, a crest of two speech bubbles, and two wings that wave,
/// hold an edge or cover the eyes.
///
/// Every part is placed in design units (one pixel of the pictures), with the
/// middle of her underside at the origin and y up. She stands 1,000 units tall
/// without the crest. All movement goes through springs, so any pose can be
/// asked for at any moment and she gets there without a jump.
struct PollyRig: Sendable {
    enum Wings: Sendable { case down, raised, wave, flap, grip, cover }

    // MARK: where she is

    /// The middle of her underside, in stage points.
    var base = PointSpring(hertz: 2.1, damping: 0.50)
    /// Stage points per design unit.
    var scale = Spring(1, hertz: 2.4, damping: 0.72)
    /// The edge she stands behind, in stage points. Nothing of her shows below
    /// it except the wings that hold on to it.
    var ledge: Float?

    // MARK: how she holds herself

    var squash = Spring(0, hertz: 3.1, damping: 0.40)
    var bend = Spring(0, hertz: 2.2, damping: 0.36)
    var lean = Spring(0, hertz: 2.3, damping: 0.50)
    var yaw = Spring(0, hertz: 2.0, damping: 0.66)
    var pitch = Spring(0, hertz: 2.0, damping: 0.66)
    /// 1 is wide open. `joy` turns closed eyes from a blink into a smile.
    var lid = Spring(1, hertz: 5.5, damping: 0.80)
    var joy = Spring(0, hertz: 5.0, damping: 0.95)
    /// 0 is the stitched smile, 1 is a laugh.
    var mouth = Spring(0, hertz: 4.6, damping: 0.55)
    var crest = Spring(0, hertz: 2.7, damping: 0.26)
    var bubbleLeft = Spring(1, hertz: 3.4, damping: 0.34)
    var bubbleRight = Spring(1, hertz: 3.4, damping: 0.34)
    /// How far the words on the two bubbles have appeared.
    var speechLeft = Spring(0, hertz: 2.6, damping: 1)
    var speechRight = Spring(0, hertz: 2.6, damping: 1)
    var left = Wing()
    var right = Wing()
    var wings = Wings.down
    /// 1 while the wings are on her face, and turn with it.
    var cover = Spring(0, hertz: 3.0, damping: 0.8)

    // MARK: how she is lit

    /// The light she comes out of, on her edges.
    var rim = Spring(0, hertz: 1.4, damping: 1)
    var shadow = Spring(0, hertz: 2, damping: 1)
    /// Leaping or flying: her feet show.
    var isInAir = false
    var canBlink = true

    struct Wing: Sendable {
        /// Turned outward from the raised pose, in radians.
        var angle = Spring(2.05, hertz: 2.8, damping: 0.44)
        /// The shoulder, moved outward and up.
        var shift = PointSpring(hertz: 3.0, damping: 0.70)
        /// The tips trail behind the shoulder.
        var flex = Spring(0, hertz: 3.6, damping: 0.34)
        var grip = Spring(0, hertz: 3.6, damping: 0.42)
    }

    private var gazeLeft = PointSpring(hertz: 5.2, damping: 0.82)
    private var gazeRight = PointSpring(hertz: 5.2, damping: 0.82)
    private var velocity = SIMD2<Float>.zero
    /// Where the last frame left her.
    private var seen: SIMD2<Float>?
    private(set) var clock: Float = 0
    private var nextBlink: Float = 2.2
    private var blinkAge: Float = 9
    private var blinks: Float = 0
    /// How long a peek past the wing lasts.
    private static let peek: Float = 0.95

    // MARK: moving

    mutating func step(_ dt: Float) {
        clock += dt
        base.step(dt)
        scale.step(dt)
        // Speed in design units, so a small Polly moves like a big one. It
        // counts every way she is moved, also when she is thrown.
        let speed = (base.value - (seen ?? base.value)) / max(dt, 0.0005) / max(scale.value, 0.02)
        seen = base.value
        velocity += (speed - velocity) * min(dt * 70, 1)

        // Fast means long and thin, and what is on top arrives last.
        // In the air she is round again at the top, before she comes down.
        squash.hertz = isInAir ? 10 : 3.1
        squash.damping = isInAir ? 0.75 : 0.40
        squash.target = (isInAir ? -0.12 : -0.15) * smoothstep(900, 4_300, abs(velocity.y))
        bend.target = yaw.value * 0.10 - min(max(velocity.x / 24_000, -0.16), 0.16)
        crest.target = -yaw.value * 0.10 + min(max(velocity.x / 16_000, -0.30), 0.30)
        cover.target = wings == .cover ? 1 : 0
        for spring in [\PollyRig.squash, \.bend, \.lean, \.yaw, \.pitch, \.lid, \.joy, \.mouth, \.crest, \.cover,
                       \.bubbleLeft, \.bubbleRight, \.speechLeft, \.speechRight, \.rim, \.shadow] {
            self[keyPath: spring].step(dt)
        }
        gazeLeft.step(dt)
        gazeRight.step(dt)
        stepWing(\.left, side: -1, dt)
        stepWing(\.right, side: 1, dt)

        blinkAge += dt
        if canBlink, clock >= nextBlink {
            blinkAge = 0
            blinks += 1
            let chance = (sin(blinks * 12.9898) * 43_758.547).truncatingRemainder(dividingBy: 1)
            // Now and then she blinks twice.
            nextBlink = clock + (abs(chance) < 0.18 ? 0.30 : 2.2 + 3.6 * abs(chance))
        }
    }

    private mutating func stepWing(_ path: WritableKeyPath<PollyRig, Wing>, side: Float, _ dt: Float) {
        var wing = self[keyPath: path]
        wing.grip.target = wings == .grip ? 1 : 0
        switch wings {
        case .down:
            wing.angle.target = 2.05
            wing.shift.target = SIMD2(-6, -20)
        case .raised:
            wing.angle.target = 0.02
            wing.shift.target = .zero
        case .wave:
            // One wing waves, the other rests half raised.
            wing.angle.target = side > 0 ? -0.06 + 0.30 * sin(clock * 2 * .pi * 2.1) : 0.62
            wing.shift.target = side > 0 ? SIMD2(4, 16) : SIMD2(0, -10)
        case .flap:
            wing.angle.target = 0.52 + 0.62 * sin(clock * 2 * .pi * 6.4)
            wing.shift.target = .zero
        case .grip:
            wing.angle.target = 0.25
            wing.shift.target = SIMD2(0, -520)
        case .cover:
            // With her eyes covered she cannot blink. She peeks instead: one
            // wing slips aside for a moment.
            let slips = side > 0 && blinkAge < Self.peek
            wing.angle.target = slips ? 0.02 : -0.36
            wing.shift.target = slips ? SIMD2(-104, 30) : SIMD2(-196, 96)
        }
        let before = wing.angle.value
        wing.angle.step(dt)
        wing.shift.step(dt)
        wing.grip.step(dt)
        let turning = (wing.angle.value - before) / max(dt, 0.0005)
        wing.flex.target = -min(max(turning * 0.055, -0.38), 0.38)
        wing.flex.step(dt)
        self[keyPath: path] = wing
    }

    /// Turns the eyes, and with them the head, toward a point of the stage.
    mutating func look(at point: SIMD2<Float>) {
        let size = max(scale.value, 0.02)
        let ahead = (point - place(SIMD2(0, 700))) / size
        let far = max(simd_length(ahead), 1)
        let turn = ahead / far * (1 - exp(-far / 900))
        yaw.target = turn.x * 0.34
        pitch.target = turn.y * 0.24
        func offset(from eye: SIMD2<Float>) -> SIMD2<Float> {
            let d = (point - place(eye)) / size
            let length = max(simd_length(d), 1)
            return d / length * 37 * (1 - exp(-length / 170))
        }
        gazeLeft.target = offset(from: SIMD2(-169, 720))
        gazeRight.target = offset(from: SIMD2(169, 720))
    }

    /// Moves everything to another coordinate system without a jump.
    mutating func shift(by offset: SIMD2<Float>) {
        base.x.value += offset.x
        base.x.target += offset.x
        base.y.value += offset.y
        base.y.target += offset.y
        ledge = ledge.map { $0 + offset.y }
        seen = seen.map { $0 + offset }
    }

    mutating func blink() { nextBlink = clock }

    /// False when nothing would change on the next frame, so drawing can stop.
    var isMoving: Bool {
        if wings == .wave || wings == .flap || blinkAge < (wings == .cover ? Self.peek : 0.26) { return true }
        let still = base.isSettled(within: 0.05) && scale.isSettled(within: 0.0005)
            && gazeLeft.isSettled(within: 0.15) && gazeRight.isSettled(within: 0.15)
            && [squash, bend, lean, yaw, pitch, lid, joy, mouth, crest, cover, bubbleLeft, bubbleRight,
                speechLeft, speechRight, rim, shadow].allSatisfy { $0.isSettled(within: 0.0015) }
            && [left, right].allSatisfy {
                $0.angle.isSettled(within: 0.003) && $0.shift.isSettled(within: 0.2)
                    && $0.flex.isSettled(within: 0.003) && $0.grip.isSettled(within: 0.003)
            }
        return !still
    }

    /// When the next blink is due, so a still puppet can be woken for it.
    var secondsToBlink: Float { max(nextBlink - clock, 0) }

    /// 0 open, 1 shut: shut in 70 ms, open again in 140 ms.
    private var blinkAmount: Float {
        guard wings != .cover else { return 0 }
        return blinkAge < 0.07 ? smoothstep(0, 0.07, blinkAge) : 1 - smoothstep(0.10, 0.24, blinkAge)
    }

    // MARK: placing

    /// Squash, bend and lean of the whole body, in design units.
    private func deform(_ p: SIMD2<Float>) -> SIMD2<Float> {
        let h = p.y / 1000
        let s = squash.value
        var q = SIMD2(p.x * (1 + s * (0.85 - 0.40 * min(max(h, 0), 1.2))), p.y * (1 - s))
        q.x += bend.value * 620 * h * h
        return rotated(q, by: -lean.value)
    }

    func place(_ p: SIMD2<Float>) -> SIMD2<Float> { base.value + deform(p) * scale.value }

    /// A point of the face on the round head, after the head has turned, and
    /// how much a part there is foreshortened.
    private func face(_ x: Float, _ y: Float, lift: Float = 0) -> (at: SIMD2<Float>, scale: SIMD2<Float>) {
        let middle: Float = 700
        let (rx, ry, rz): (Float, Float, Float) = (400, 400, 300)
        let (nx, ny) = (min(max(x / rx, -0.95), 0.95), min(max((y - middle) / ry, -0.95), 0.95))
        let z = rz * max(1 - nx * nx - ny * ny, 0.05).squareRoot() + lift
        let (sy, cy) = (sin(yaw.value), cos(yaw.value))
        let (sp, cp) = (sin(pitch.value), cos(pitch.value))
        let px = x * cy + z * sy
        let depth = -x * sy + z * cy
        let py = (y - middle) * cp + depth * sp
        let ax = asin(nx), ay = asin(ny)
        return (SIMD2(px, middle + py),
                SIMD2(cos(ax + yaw.value) / cos(ax), cos(ay + pitch.value) / cos(ay)))
    }

    // MARK: drawing

    func draw(into canvas: inout StageCanvas, size: (StageTexture) -> SIMD2<Float>) {
        var plain = StageUniforms()
        plain.kind = StageKind.picture.rawValue
        plain.clip = SIMD2(ledge ?? -1_000_000, ledge == nil ? 0 : 0.42)
        let blue = SIMD4<Float>(0.42, 0.62, 1.0, 1), pink = SIMD4<Float>(1.0, 0.52, 0.74, 1)
        plain.rimLeft = SIMD4(blue.x, blue.y, blue.z, rim.value)
        plain.rimRight = SIMD4(pink.x, pink.y, pink.z, rim.value)
        func lit(_ blur: Float, _ half: Float) -> StageUniforms {
            var u = plain
            u.a = SIMD4(blur, 1, half, 0)
            return u
        }

        if shadow.value > 0.004 {
            var u = plain
            u.kind = StageKind.shadow.rawValue
            u.a = SIMD4(5, 0, 0, 0)
            u.clip.y = 0
            u.opacity = shadow.value
            canvas.add(u, texture: .part(.body), size: size(.part(.body)) * 1.06, columns: 4, rows: 6, bleed: 0.1) {
                place($0 + SIMD2(0, 470))
            }
        }
        if isInAir {
            for side: Float in [-1, 1] {
                let hang = lean.value * 0.8 + side * (0.10 + min(abs(velocity.y) / 14_000, 0.35))
                canvas.add(plain, texture: .part(.foot), size: size(.part(.foot)), mirrored: side < 0) {
                    place(rotated($0 + SIMD2(0, -70), by: hang) + SIMD2(side * 150, 40))
                }
            }
        }

        canvas.add(lit(5.0, 460), texture: .part(.body), size: size(.part(.body)), columns: 8, rows: 14) {
            place($0 + SIMD2(0, 500))
        }
        drawCrest(into: &canvas, plain: plain, lit: lit(3.6, 200), size: size)
        drawFace(into: &canvas, plain: plain, size: size)
        drawWing(left, side: -1, into: &canvas, uniforms: lit(4.0, 220), size: size(.part(.wing)))
        drawWing(right, side: 1, into: &canvas, uniforms: lit(4.0, 220), size: size(.part(.wing)))
        drawGrips(into: &canvas, plain: plain, size: size(.part(.grip)))
    }

    private func drawCrest(
        into canvas: inout StageCanvas, plain: StageUniforms, lit: StageUniforms,
        size: (StageTexture) -> SIMD2<Float>
    ) {
        let turned = SIMD2(yaw.value * 70, -abs(yaw.value) * 12 - pitch.value * 40)
        let bubbles: [(PollyPart, StageTexture, SIMD2<Float>, SIMD2<Float>, Spring, Spring, Float)] = [
            (.crestYellow, .speechLeft, SIMD2(-153, 1108), SIMD2(-40, 985), bubbleLeft, speechLeft, -1),
            (.crestCream, .speechRight, SIMD2(168, 1098), SIMD2(40, 985), bubbleRight, speechRight, 1),
        ]
        func at(_ local: SIMD2<Float>, _ centre: SIMD2<Float>, _ pivot: SIMD2<Float>, _ pop: Float, _ side: Float) -> SIMD2<Float> {
            // A bubble that speaks grows, and leans away from the other one.
            let angle = crest.value - side * (pop - 1) * 0.7
            return place(rotated((local + centre - pivot) * pop, by: angle) + pivot + turned)
        }
        for (_, _, centre, pivot, pop, _, side) in bubbles {
            var u = plain
            u.kind = StageKind.shadow.rawValue
            u.a = SIMD4(3, 0, 0, 0)
            u.opacity = 0.30
            let part = side < 0 ? PollyPart.crestYellow : .crestCream
            canvas.add(u, texture: .part(part), size: size(.part(part)), bleed: 0.1) {
                at($0 + SIMD2(0, -16), centre, pivot, pop.value, side)
            }
        }
        for (part, text, centre, pivot, pop, speech, side) in bubbles {
            canvas.add(lit, texture: .part(part), size: size(.part(part)), columns: 2, rows: 2) {
                at($0, centre, pivot, pop.value, side)
            }
            guard speech.value > 0.01 else { continue }
            var u = plain
            u.kind = StageKind.letters.rawValue
            let sheet = size(text)
            let width: Float = side < 0 ? 268 : 262
            canvas.add(
                u, texture: text, size: SIMD2(width, width * sheet.y / sheet.x),
                color: SIMD4(0.10, 0.085, 0.06, min(speech.value, 1) * 0.92),
                extra: SIMD2((1 - min(speech.value, 1)) * 4.5, 1)
            ) {
                at($0 + SIMD2(side * -2, 34), centre, pivot, pop.value, side)
            }
        }
    }

    private func drawFace(into canvas: inout StageCanvas, plain: StageUniforms, size: (StageTexture) -> SIMD2<Float>) {
        let shut = blinkAmount * smoothstep(0.35, 0.8, lid.value)
        for (side, gaze) in [(Float(-1), gazeLeft.value), (1, gazeRight.value)] {
            let at = face(side * 169, 720)
            var u = plain
            u.kind = StageKind.eye.rawValue
            u.a = SIMD4(gaze.x, gaze.y, min(max(lid.value * (1 - shut), 0), 1), min(max(joy.value, 0), 1) * (1 - shut))
            // Wide open, the eyes get a little bigger.
            u.b = SIMD4(1 + max(lid.value - 1, 0) * 0.5, 1 - max(lid.value - 1, 0) * 0.6, 0, 0)
            canvas.add(u, texture: .part(.eye), second: .part(.pupil), size: SIMD2(repeating: 232)) {
                place(at.at + $0 * at.scale)
            }
        }

        let open = min(max(mouth.value, 0), 1.15)
        let lips = face(0, 548)
        if open < 0.42 {
            var u = plain
            u.kind = StageKind.smile.rawValue
            u.a = SIMD4(71, 36, 5.0, 0)
            // Cut off by the edge, only its two ends would show, like stray
            // marks. So it is there when its middle is over the edge as well.
            let middle = place(lips.at - SIMD2(0, 18 * lips.scale.y)).y
            let over = ledge.map { smoothstep(-6, 8, (middle - $0) / scale.value) } ?? 1
            u.opacity = (1 - smoothstep(0.16, 0.42, open)) * over
            canvas.add(u, size: SIMD2(180, 80)) { place(lips.at + $0 * lips.scale) }
        }
        if open > 0.12 {
            var u = plain
            u.opacity = smoothstep(0.12, 0.34, open)
            let full = size(.part(.mouth))
            canvas.add(u, texture: .part(.mouth), size: full) { local in
                // It opens downward from the line of the smile.
                let down = (full.y / 2 - local.y) * open - 24 * open
                return place(lips.at + SIMD2(local.x * mix(0.78, 1, open) * lips.scale.x, 16 - down * lips.scale.y))
            }
        }

        // The frame is flat and sits in front of the eyes, so it moves a little more.
        let frame = face(0, 720, lift: 34)
        canvas.add(plain, texture: .part(.glasses), size: size(.part(.glasses)), columns: 4) { local in
            place(frame.at + SIMD2(local.x * cos(yaw.value), local.y * cos(pitch.value)))
        }
        let nose = face(0, 645, lift: 46)
        canvas.add(plain, texture: .part(.beak), size: size(.part(.beak)), rows: 3) { local in
            let tip = min(max(0.5 - local.y / 225, 0), 1)
            return place(nose.at + SIMD2(
                local.x * nose.scale.x + yaw.value * 52 * tip * tip,
                local.y * (1 - pitch.value * 0.35) + pitch.value * 16 * tip))
        }
    }

    private func drawWing(
        _ wing: Wing, side: Float, into canvas: inout StageCanvas, uniforms: StageUniforms, size: SIMD2<Float>
    ) {
        var shoulder = SIMD2(side * (352 + wing.shift.value.x), 425 + wing.shift.value.y)
        // On her face they move with the glasses.
        shoulder += (face(0, 720, lift: 34).at - SIMD2(0, 720)) * cover.value
        canvas.add(uniforms, texture: .part(.wing), size: size, mirrored: side > 0, columns: 4, rows: 7) { local in
            // From the shoulder to this point, as on the left wing.
            let p = SIMD2(-side * local.x - 80, local.y + 175)
            let reach = min(simd_length(p) / 480, 1.2)
            let turned = rotated(p, by: wing.angle.value + wing.flex.value * reach * reach)
            return place(shoulder + SIMD2(-side * turned.x, turned.y))
        }
    }

    /// The wings that hold the edge. They belong to the edge, not to the body,
    /// so they stay while she leans.
    private func drawGrips(into canvas: inout StageCanvas, plain: StageUniforms, size: SIMD2<Float>) {
        guard let ledge else { return }
        for (side, wing) in [(Float(-1), left), (1, right)] where wing.grip.value > 0.02 {
            let hold = wing.grip.value
            var u = plain
            u.clip = SIMD2(-1_000_000, 0)
            u.opacity = smoothstep(0, 0.22, hold)
            let centre = SIMD2(base.value.x + side * 372 * scale.value, ledge)
            canvas.add(u, texture: .part(.grip), size: size, mirrored: side > 0) { local in
                // The knuckles stay on the edge and the fingers fold over it.
                let y = local.y > 40 ? local.y - 44 : (local.y - 40) * hold - 4
                return centre + SIMD2(local.x * mix(0.82, 1, min(hold, 1)), y) * scale.value
            }
        }
    }
}
