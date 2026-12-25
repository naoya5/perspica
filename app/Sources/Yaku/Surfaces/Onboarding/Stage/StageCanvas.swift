import simd

/// One picture the puppet is made of. The raw value is its name under
/// `Polly.xcassets/Polly/Rig`. Every picture is drawn at one design unit per
/// pixel, so its size is also its size on the puppet.
enum PollyPart: String, CaseIterable, Sendable {
    case body
    case crestYellow = "crest-yellow"
    case crestCream = "crest-cream"
    case glasses, beak, eye, pupil, mouth, wing, grip, foot
}

/// A texture the renderer can bind: a picture of the puppet, or words set in
/// the system font when the stage starts.
enum StageTexture: Hashable, Sendable {
    case part(PollyPart)
    /// The words that rise out of the light, all in one sheet.
    case words
    /// What the left and the right bubble of the crest say.
    case speechLeft, speechRight
}

/// How a draw is coloured. The numbers match `kind` in the shader.
enum StageKind: UInt32, Sendable {
    case picture = 0, eye, smile, letters, shadow
}

/// Matches `Vertex` in the shader.
struct StageVertex: Sendable {
    var position: SIMD2<Float>
    var uv: SIMD2<Float>
    /// The same corner in the draw's own units, for the shapes the shader draws.
    var local: SIMD2<Float>
    var extra: SIMD2<Float> = .zero
    var color: SIMD4<Float> = .one
}

/// Matches `Draw` in the shader.
struct StageUniforms: Sendable {
    /// The light from behind: the colour on the left and on the right, and how strong it is.
    var rimLeft = SIMD4<Float>(repeating: 0)
    var rimRight = SIMD4<Float>(repeating: 0)
    var a = SIMD4<Float>(repeating: 0)
    var b = SIMD4<Float>(repeating: 0)
    /// x: nothing shows below this height. y: how dark it gets just above it.
    var clip = SIMD2<Float>(-1_000_000, 0)
    var kind: UInt32 = 0
    var opacity: Float = 1
}

struct StageDraw: Sendable {
    var uniforms: StageUniforms
    var texture: StageTexture?
    var second: StageTexture?
    var start: Int
    var count: Int
}

/// Everything one frame draws, back to front, in stage points (y up).
struct StageCanvas: Sendable {
    private(set) var vertices: [StageVertex] = []
    private(set) var draws: [StageDraw] = []

    mutating func clear() {
        vertices.removeAll(keepingCapacity: true)
        draws.removeAll(keepingCapacity: true)
    }

    /// Adds a rectangle of `size` around its own centre. `place` maps a point
    /// of it to the stage. A finer grid lets `place` bend the picture. `bleed`
    /// is how much of its size is added all around, for a blur that needs it.
    mutating func add(
        _ uniforms: StageUniforms,
        texture: StageTexture? = nil,
        second: StageTexture? = nil,
        size: SIMD2<Float>,
        mirrored: Bool = false,
        columns: Int = 1,
        rows: Int = 1,
        bleed: Float = 0,
        color: SIMD4<Float> = .one,
        extra: SIMD2<Float> = .zero,
        place: (SIMD2<Float>) -> SIMD2<Float>
    ) {
        guard uniforms.opacity > 0.002 else { return }
        let start = vertices.count
        var grid: [StageVertex] = []
        grid.reserveCapacity((columns + 1) * (rows + 1))
        for row in 0...rows {
            for column in 0...columns {
                let u = Float(column) / Float(columns) * (1 + 2 * bleed) - bleed
                let v = Float(row) / Float(rows) * (1 + 2 * bleed) - bleed
                let local = SIMD2((u - 0.5) * size.x, (0.5 - v) * size.y)
                grid.append(StageVertex(
                    position: place(local),
                    uv: SIMD2(mirrored ? 1 - u : u, v),
                    local: local, extra: extra, color: color
                ))
            }
        }
        for row in 0..<rows {
            for column in 0..<columns {
                let i = row * (columns + 1) + column
                let below = i + columns + 1
                vertices.append(contentsOf: [grid[i], grid[i + 1], grid[below], grid[i + 1], grid[below + 1], grid[below]])
            }
        }
        draws.append(StageDraw(
            uniforms: uniforms, texture: texture, second: second,
            start: start, count: vertices.count - start
        ))
    }

    /// Adds many small rectangles from one sheet as a single draw.
    mutating func add(_ uniforms: StageUniforms, texture: StageTexture, sheet: [StageVertex]) {
        guard !sheet.isEmpty else { return }
        draws.append(StageDraw(
            uniforms: uniforms, texture: texture, second: nil,
            start: vertices.count, count: sheet.count
        ))
        vertices.append(contentsOf: sheet)
    }
}

/// The light on the stage: a glow along the bottom edge and one ring that
/// opens from behind the puppet. Matches `Light` in the shader.
struct StageLight: Sendable {
    /// The part of the stage the layer shows.
    var origin = SIMD2<Float>(repeating: 0)
    var size = SIMD2<Float>(repeating: 1)
    /// Where the glow rises from, and the middle of the ring.
    var center = SIMD2<Float>(repeating: 0)
    var ringCenter = SIMD2<Float>(repeating: 0)
    /// The height of the screen: every length in the shader is a part of it.
    var height: Float = 1
    var time: Float = 0
    var bloom: Float = 0
    var flash: Float = 0
    /// How far the ring has opened, and how bright it is.
    var ring: Float = 0
    var ringLight: Float = 0
    /// How much the desktop behind is darkened.
    var dim: Float = 0
    /// How much the light also covers. Light that is only added has no colour
    /// on a bright desktop.
    var solid: Float = 0

    var isDark: Bool { bloom < 0.002 && flash < 0.002 && ringLight < 0.002 && dim < 0.002 }
}

func smoothstep(_ from: Float, _ to: Float, _ x: Float) -> Float {
    let t = min(max((x - from) / (to - from), 0), 1)
    return t * t * (3 - 2 * t)
}

func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

func rotated(_ p: SIMD2<Float>, by angle: Float) -> SIMD2<Float> {
    let (s, c) = (sin(angle), cos(angle))
    return SIMD2(p.x * c - p.y * s, p.x * s + p.y * c)
}
