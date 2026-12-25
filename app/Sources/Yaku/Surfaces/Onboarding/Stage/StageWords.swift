import AppKit
import simd

/// The words that rise out of the light. Each is a word in some language and
/// what Perspica would make of it.
@MainActor
struct StageWords {
    static let pairs: [(String, String)] = [
        ("Hello", "こんにちは"), ("star", "星"), ("你好", "やあ"), ("light", "光"), ("gracias", "ありがとう"),
        ("dream", "夢"), ("안녕", "やあ"), ("livre", "本"), ("sky", "空"), ("слово", "言葉"),
        ("read", "読む"), ("Musik", "音楽"), ("world", "世界"), ("mar", "海"), ("voice", "声"),
        ("ciao", "やあ"), ("fleur", "花"), ("merci", "ありがとう"), ("tea", "お茶"), ("Wort", "言葉"),
    ]
    static let letters = ["A", "é", "ß", "ñ", "Ж", "θ", "字", "한", "ø", "g", "あ", "語"]

    /// A word on the sheet: where it is (0…1) and how wide it is for its height.
    struct Entry: Sendable {
        var origin: SIMD2<Float>
        var size: SIMD2<Float>
        var aspect: Float
    }

    let image: CGImage
    /// `foreign[i]` becomes `japanese[i]`.
    let foreign: [Entry]
    let japanese: [Entry]
    let single: [Entry]

    init?() {
        let (width, height): (CGFloat, CGFloat) = (1024, 640)
        let font = NSFont.systemFont(ofSize: 40, weight: .semibold)
        let gap: CGFloat = 14
        var pen = CGPoint(x: gap, y: gap)
        let line = ceil(font.ascender - font.descender) + 8

        guard let context = Self.context(width: Int(width), height: Int(height)) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)

        func set(_ text: String) -> Entry {
            let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            let wide = ceil(string.size().width) + 4
            if pen.x + wide + gap > width {
                pen.x = gap
                pen.y += line + gap
            }
            string.draw(at: CGPoint(x: pen.x + 2, y: height - pen.y - line + 4))
            let entry = Entry(
                origin: SIMD2(Float(pen.x / width), Float(pen.y / height)),
                size: SIMD2(Float(wide / width), Float(line / height)),
                aspect: Float(wide / line))
            pen.x += wide + gap
            return entry
        }
        foreign = Self.pairs.map { set($0.0) }
        japanese = Self.pairs.map { set($0.1) }
        single = Self.letters.map { set($0) }
        guard let image = context.makeImage() else { return nil }
        self.image = image
    }

    /// One short line for a bubble of the crest, as large as the sheet allows.
    static func speech(_ text: String) -> CGImage? {
        let base = NSFont.systemFont(ofSize: 108, weight: .heavy)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 108) } ?? base
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = string.size()
        // Both bubbles get a sheet of the same shape, so a long word is set smaller.
        let sheet = CGSize(width: 512, height: 200)
        guard let context = context(width: Int(sheet.width), height: Int(sheet.height)) else { return nil }
        let fit = min((sheet.width - 24) / size.width, 1.55)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.translateBy(x: sheet.width / 2, y: sheet.height / 2)
        context.scaleBy(x: fit, y: fit)
        string.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
        return context.makeImage()
    }

    private static func context(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

/// Words in the air. They rise from the light, some turn into Japanese on the
/// way, and they fade.
struct WordField: Sendable {
    private struct Word: Sendable {
        var position: SIMD2<Float>
        var velocity: SIMD2<Float>
        var age: Float = 0
        var life: Float
        var height: Float
        var first: StageWords.Entry
        var then: StageWords.Entry?
        var turnsAt: Float = 0
        var tint: SIMD3<Float>
        var soft: Float
        var sway: Float

        /// Half the room a word takes that is meant to be read, in either language.
        var reach: SIMD2<Float> {
            SIMD2(max(first.aspect, (then?.aspect ?? 0) * 1.12) * 0.5 + 0.45, 0.95) * height
        }
    }

    private var words: [Word] = []
    private var clock: Float = 0
    private var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    private let foreign: [StageWords.Entry]
    private let japanese: [StageWords.Entry]
    private let single: [StageWords.Entry]
    private var next = 0

    @MainActor
    init(_ sheet: StageWords?) {
        foreign = sheet?.foreign ?? []
        japanese = sheet?.japanese ?? []
        single = sheet?.single ?? []
    }

    var isEmpty: Bool { words.isEmpty }

    private mutating func random() -> Float {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Float(state >> 40) / Float(1 << 24)
    }

    private mutating func spread() -> Float { (random() + random() + random() - 1.5) / 1.5 }

    /// `unit` is the height of the screen; every speed and size follows it.
    mutating func rise(from center: SIMD2<Float>, unit: Float, whole: Bool) {
        guard !foreign.isEmpty else { return }
        // Whole words are read, so they keep clear of the middle, where Polly is.
        let across = whole ? (next % 2 == 0 ? -1 : 1) * (0.30 + 0.70 * random()) : spread()
        let small = !whole
        let depth = random()
        var word = Word(
            position: center + SIMD2(across * unit * 0.60, -unit * 0.012),
            velocity: SIMD2(across * unit * 0.20, unit * (0.30 + 0.38 * random())),
            life: small ? 0.9 + 0.9 * random() : 1.7 + 0.8 * random(),
            height: unit * (small ? 0.010 + 0.010 * depth : 0.024 + 0.012 * depth),
            first: small ? single[Int(random() * 0.999 * Float(single.count))] : foreign[next % foreign.count],
            then: nil,
            tint: Self.tone(0.5 + across * 0.75),
            soft: small ? (1 - depth) * 1.2 : 0,
            sway: random() * 6.283)
        if whole {
            word.then = japanese[next % japanese.count]
            word.turnsAt = 0.55 + 0.35 * random()
            next += 1
        }
        words.append(word)
    }

    /// One word left behind by something that flies past.
    mutating func trail(at point: SIMD2<Float>, unit: Float, drift: SIMD2<Float>) {
        guard !single.isEmpty else { return }
        words.append(Word(
            position: point + SIMD2(spread(), spread()) * unit * 0.045,
            velocity: drift + SIMD2(spread(), spread()) * unit * 0.14,
            life: 0.5 + 0.5 * random(),
            height: unit * (0.012 + 0.012 * random()),
            first: single[Int(random() * 0.999 * Float(single.count))],
            tint: Self.tone(random()),
            soft: 0,
            sway: random() * 6.283))
    }

    /// Moves them to another coordinate system.
    mutating func shift(by offset: SIMD2<Float>) {
        for i in words.indices { words[i].position += offset }
    }

    /// The air pushed away when she comes out.
    mutating func push(from center: SIMD2<Float>, strength: Float) {
        for i in words.indices {
            let away = words[i].position - center
            let far = max(simd_length(away), 1)
            words[i].velocity += away / far * strength * exp(-far / (strength * 0.55))
        }
    }

    mutating func step(_ dt: Float) {
        clock += dt
        for i in words.indices {
            words[i].age += dt
            words[i].velocity *= exp(-dt * 1.5)
            let sway = SIMD2(sin(clock * 1.9 + words[i].sway), 0) * words[i].height * 0.7
            words[i].position += (words[i].velocity + sway) * dt
        }
        makeRoom(dt)
        words.removeAll { $0.age >= $0.life }
    }

    /// Whole words are read, so two that meet slide past each other.
    private mutating func makeRoom(_ dt: Float) {
        let whole = words.indices.filter { words[$0].then != nil }
        for (n, i) in whole.enumerated() {
            for j in whole.dropFirst(n + 1) {
                let apart = words[i].position - words[j].position
                let over = words[i].reach + words[j].reach - simd_abs(apart)
                guard over.x > 0, over.y > 0 else { continue }
                // Up and down is the short way: words are wide.
                let slide = (apart.y < 0 ? -0.5 : 0.5) * over.y * min(dt * 12, 1)
                words[i].position.y += slide
                words[j].position.y -= slide
            }
        }
    }

    func draw(into canvas: inout StageCanvas) {
        var sheet: [StageVertex] = []
        sheet.reserveCapacity(words.count * 12)
        func add(_ entry: StageWords.Entry, _ word: Word, alpha: Float, soft: Float, size: Float) {
            let half = SIMD2(entry.aspect, 1) * word.height * size * 0.5
            let color = SIMD4(simd_mix(SIMD3<Float>(repeating: 1), word.tint, SIMD3(repeating: 0.38)), alpha)
            func corner(_ x: Float, _ y: Float) -> StageVertex {
                StageVertex(
                    position: word.position + SIMD2(x, y) * half,
                    uv: entry.origin + entry.size * SIMD2((x + 1) / 2, (1 - y) / 2),
                    local: .zero, extra: SIMD2(soft, 0.45), color: color)
            }
            let (a, b, c, d) = (corner(-1, 1), corner(1, 1), corner(-1, -1), corner(1, -1))
            sheet.append(contentsOf: [a, b, c, b, d, c])
        }
        for word in words {
            let alpha = smoothstep(0, 0.22, word.age) * (1 - smoothstep(word.life * 0.62, word.life, word.age))
            guard let then = word.then else {
                add(word.first, word, alpha: alpha * 0.75, soft: word.soft, size: 1)
                continue
            }
            // The word melts, and what comes into focus is Japanese.
            let turn = smoothstep(word.turnsAt, word.turnsAt + 0.30, word.age)
            if turn < 1 { add(word.first, word, alpha: alpha * (1 - turn), soft: turn * 3.2, size: 1) }
            if turn > 0 { add(then, word, alpha: alpha * turn, soft: (1 - turn) * 3.2, size: 1.12) }
        }
        var uniforms = StageUniforms()
        uniforms.kind = StageKind.letters.rawValue
        canvas.add(uniforms, texture: .words, sheet: sheet)
    }

    /// The app's own light (SPEC 6.2), left to right.
    private static func tone(_ x: Float) -> SIMD3<Float> {
        let colors: [SIMD3<Float>] = [
            SIMD3(0.310, 0.549, 1.000), SIMD3(0.702, 0.420, 1.000),
            SIMD3(1.000, 0.435, 0.694), SIMD3(1.000, 0.702, 0.361),
        ]
        let at = min(max(x, 0), 0.999) * 3
        let i = Int(at)
        return simd_mix(colors[i], colors[i + 1], SIMD3(repeating: at - Float(i)))
    }
}
