import CoreGraphics
import Foundation

/// A form XObject the interpreter can draw.
///
/// The content stream only names a form (`/Fm0 Do`), so the caller has to look
/// the name up in the resources and hand the interpreter the form's bytes.
/// Not `Sendable`: a resolver reads CoreGraphics stream references.
public struct PDFFormSource {
    /// Index of the form's content stream in `PDFPageContent.streams`.
    public var index: Int
    /// The form's decoded content stream.
    public var content: [UInt8]
    /// The form's /Matrix, which maps form space to the space of the `Do` that drew it.
    public var matrix: CGAffineTransform
    /// The form's /BBox in form space, when declared in the form dictionary.
    public var bbox: CGRect?
    /// Font decoders of the form's own /Resources /Font.
    public var fonts: [String: any PDFCharDecoding]
    /// What the form's own XObject resources draw.
    public var xobjectKinds: [String: PDFGraphic.Kind]
    /// Resolves the forms this form draws, in its own resources. Nil when the
    /// form has no resources of its own, so the parent's resolver is used.
    public var resolver: (any PDFFormResolving)?

    public init(index: Int, content: [UInt8], matrix: CGAffineTransform = .identity,
                bbox: CGRect? = nil,
                fonts: [String: any PDFCharDecoding] = [:],
                xobjectKinds: [String: PDFGraphic.Kind] = [:],
                resolver: (any PDFFormResolving)? = nil) {
        self.index = index
        self.content = content
        self.matrix = matrix
        self.bbox = bbox
        self.fonts = fonts
        self.xobjectKinds = xobjectKinds
        self.resolver = resolver
    }
}

/// Resolves the form a `Do` operand names, within one resource scope.
public protocol PDFFormResolving {
    /// The form `name` draws, or nil when the name is not a form (an image, or unknown).
    func form(named name: String) -> PDFFormSource?
}

/// Reads a page content stream into glyphs, text-showing operators and graphics.
public enum PDFContentInterpreter {
    /// - Parameters:
    ///   - content: The decoded, concatenated content streams of one page.
    ///   - fonts: Decoders keyed by font resource name (the operand of `Tf`, without the slash).
    ///   - xobjectKinds: What each XObject resource name draws. A `Do` operand that is not
    ///     listed is assumed to be an image, because the content stream alone cannot tell.
    ///   - resolver: Resolves form XObjects so their content is interpreted too. Without it
    ///     a form is only recorded as a graphic, which is all a content stream alone allows.
    public static func interpret(
        _ content: [UInt8],
        fonts: [String: any PDFCharDecoding],
        xobjectKinds: [String: PDFGraphic.Kind] = [:],
        resolver: (any PDFFormResolving)? = nil
    ) -> PDFPageContent {
        var interpreter = Interpreter(fonts: fonts, xobjectKinds: xobjectKinds, resolver: resolver)
        interpreter.run(content)
        return PDFPageContent(glyphs: interpreter.glyphs,
                              showOps: interpreter.showOps,
                              graphics: interpreter.graphics,
                              streams: [content])
    }
}

/// A byte range inside one content stream of a page.
public struct PDFStreamRange: Sendable, Equatable {
    /// Index into `PDFPageContent.streams`.
    public var stream: Int
    public var range: Range<Int>

    public init(stream: Int, range: Range<Int>) {
        self.stream = stream
        self.range = range
    }
}

/// Removes text-showing operators from a content stream.
public enum PDFContentStripper {
    /// Returns `content` with the show operators at `ops` (indices into `showOps`) removed.
    /// Every other byte is kept exactly as it was.
    ///
    /// `'` also moves to the next line, and `"` sets word and character spacing before
    /// doing so. Those side effects are kept, otherwise the remaining glyphs would move.
    public static func removing(_ ops: Set<Int>, from content: [UInt8], showOps: [PDFShowOp]) -> [UInt8] {
        removing(ops, from: content, showOps: showOps, paths: [])
    }

    /// Also removes painted paths, given by their `PDFGraphic.byteRange`.
    public static func removing(_ ops: Set<Int>, from content: [UInt8], showOps: [PDFShowOp],
                                paths: [Range<Int>]) -> [UInt8] {
        let cuts = ops
            .filter { showOps.indices.contains($0) }
            .map { (range: showOps[$0].byteRange, op: Optional(showOps[$0])) }
            + paths.map { (range: $0, op: nil) }

        var out: [UInt8] = []
        out.reserveCapacity(content.count)
        var cursor = 0
        for cut in cuts.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            let range = cut.range
            guard range.lowerBound >= cursor, range.upperBound <= content.count else { continue }
            out.append(contentsOf: content[cursor..<range.lowerBound])
            if let op = cut.op { out.append(contentsOf: replacement(for: op, in: content)) }
            cursor = range.upperBound
        }
        out.append(contentsOf: content[cursor...])
        return out
    }

    /// Removes the operators and paths from every stream they belong to.
    ///
    /// Each show operator and path carries the index of its stream, so a page
    /// whose text lives in a form XObject is stripped in the form's own bytes.
    /// - Returns: The new bytes of every stream that changed, keyed by stream index.
    public static func removing(_ ops: Set<Int>, from streams: [[UInt8]], showOps: [PDFShowOp],
                                paths: [PDFStreamRange] = []) -> [Int: [UInt8]] {
        var touched = Set(paths.map(\.stream))
        for index in ops where showOps.indices.contains(index) {
            touched.insert(showOps[index].stream)
        }
        var changed: [Int: [UInt8]] = [:]
        for stream in touched where streams.indices.contains(stream) {
            let streamOps = ops.filter { showOps.indices.contains($0) && showOps[$0].stream == stream }
            let streamPaths = paths.filter { $0.stream == stream }.map(\.range)
            let bytes = removing(streamOps, from: streams[stream], showOps: showOps, paths: streamPaths)
            if bytes != streams[stream] { changed[stream] = bytes }
        }
        return changed
    }

    private static func replacement(for op: PDFShowOp, in content: [UInt8]) -> [UInt8] {
        switch op.op {
        case "'":
            return Array("T*".utf8)
        case "\"":
            // aw ac " must become aw Tw ac Tc T* so the line move and the
            // spacing change survive the removal of the text itself.
            let numbers = numbers(in: content, range: op.byteRange)
            let wordSpacing = numbers.count > 0 ? format(numbers[0]) : "0"
            let charSpacing = numbers.count > 1 ? format(numbers[1]) : "0"
            return Array("\(wordSpacing) Tw \(charSpacing) Tc T*".utf8)
        default:
            return []
        }
    }

    private static func numbers(in content: [UInt8], range: Range<Int>) -> [Double] {
        var lexer = PDFContentLexer(Array(content[range]))
        var values: [Double] = []
        while let token = lexer.next() {
            if case .number(let value) = token.kind { values.append(value) }
        }
        return values
    }

    /// PDF has no exponent notation, so a fixed decimal form is the safe choice.
    private static func format(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int(value))
        }
        var text = String(format: "%.6f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}

// MARK: - Interpreter state

private struct TextState {
    var charSpacing: CGFloat = 0
    var wordSpacing: CGFloat = 0
    var horizontalScaling: CGFloat = 1
    var leading: CGFloat = 0
    var fontName = ""
    var fontSize: CGFloat = 0
    var rise: CGFloat = 0
    var renderMode = 0
}

private struct GraphicsState {
    var ctm: CGAffineTransform = .identity
    var text = TextState()
    var fillColor = PDFColor.black
}

/// Used when a `Tf` name has no decoder: one byte per code, no Unicode, half-em widths.
private struct FallbackFontDecoder: PDFCharDecoding {
    let fontName: String

    var style: PDFFontStyle {
        PDFFontStyle(isSerif: false, isBold: false, isItalic: false, isMath: false, isMonospace: false)
    }

    func decode(_ bytes: [UInt8]) -> [PDFDecodedChar] {
        bytes.map { PDFDecodedChar(code: Int($0), unicode: "", width: 0.5, isWordSpace: $0 == 32) }
    }
}

private struct Interpreter {
    var fonts: [String: any PDFCharDecoding]
    var xobjectKinds: [String: PDFGraphic.Kind]
    var resolver: (any PDFFormResolving)?
    /// Index of the content stream being read, for the operators it records.
    var stream = 0
    /// Form stream indices currently being drawn, to stop a form that draws itself.
    var formStack: [Int] = []

    var gstate = GraphicsState()
    var savedStates: [GraphicsState] = []
    var textMatrix: CGAffineTransform = .identity
    var textLineMatrix: CGAffineTransform = .identity

    var glyphs: [PDFGlyph] = []
    var showOps: [PDFShowOp] = []
    var graphics: [PDFGraphic] = []

    var operands: [PDFContentToken] = []
    var operandStart: Int?
    var pathPoints: [CGPoint] = []
    /// Start of the first operator of the current path, for its byte range.
    var pathStart: Int?

    init(fonts: [String: any PDFCharDecoding], xobjectKinds: [String: PDFGraphic.Kind],
         resolver: (any PDFFormResolving)?) {
        self.fonts = fonts
        self.xobjectKinds = xobjectKinds
        self.resolver = resolver
    }

    mutating func run(_ content: [UInt8]) {
        // A form's content is a stream of its own: operands and paths cannot
        // span the boundary, so the state of the stream that drew it is set
        // aside until the form has been read.
        let savedOperands = operands
        let savedOperandStart = operandStart
        let savedPoints = pathPoints
        let savedPathStart = pathStart
        operands = []
        operandStart = nil
        pathPoints = []
        pathStart = nil
        defer {
            operands = savedOperands
            operandStart = savedOperandStart
            pathPoints = savedPoints
            pathStart = savedPathStart
        }

        var lexer = PDFContentLexer(content)
        while let token = lexer.next() {
            switch token.kind {
            case .op(let name):
                let range = (operandStart ?? token.start)..<token.end
                perform(name, range: range)
                operands.removeAll(keepingCapacity: true)
                operandStart = nil
            case .inlineImage:
                addXObject(.image)
                operands.removeAll(keepingCapacity: true)
                operandStart = nil
            default:
                if operandStart == nil { operandStart = token.start }
                operands.append(token)
            }
        }
    }

    // MARK: - Operators

    private mutating func perform(_ name: String, range: Range<Int>) {
        switch name {
        case "q":
            savedStates.append(gstate)
        case "Q":
            if let saved = savedStates.popLast() { gstate = saved }
        case "cm":
            if let matrix = matrixOperand() {
                gstate.ctm = matrix.concatenating(gstate.ctm)
            }
        case "BT":
            textMatrix = .identity
            textLineMatrix = .identity
        case "ET":
            break
        case "Td":
            if let (tx, ty) = pairOperand() { moveLine(tx: tx, ty: ty) }
        case "TD":
            if let (tx, ty) = pairOperand() {
                gstate.text.leading = -ty
                moveLine(tx: tx, ty: ty)
            }
        case "Tm":
            if let matrix = matrixOperand() {
                textMatrix = matrix
                textLineMatrix = matrix
            }
        case "T*":
            moveLine(tx: 0, ty: -gstate.text.leading)
        case "Tc":
            if let value = firstNumber { gstate.text.charSpacing = value }
        case "Tw":
            if let value = firstNumber { gstate.text.wordSpacing = value }
        case "Tz":
            if let value = firstNumber { gstate.text.horizontalScaling = value / 100 }
        case "TL":
            if let value = firstNumber { gstate.text.leading = value }
        case "Tf":
            if let font = nameOperand { gstate.text.fontName = font }
            if let size = lastNumber { gstate.text.fontSize = size }
        case "Tr":
            // Render modes are small integers; a wild value must not trap the
            // conversion, so only a finite value in range is accepted.
            if let value = firstNumber, value.isFinite, value >= 0, value <= 255 {
                gstate.text.renderMode = Int(value)
            }
        case "Ts":
            if let value = firstNumber { gstate.text.rise = value }
        case "Tj", "TJ":
            show(op: name, range: range)
        case "'":
            moveLine(tx: 0, ty: -gstate.text.leading)
            show(op: name, range: range)
        case "\"":
            if let (aw, ac) = firstTwoNumbers() {
                gstate.text.wordSpacing = aw
                gstate.text.charSpacing = ac
            }
            moveLine(tx: 0, ty: -gstate.text.leading)
            show(op: name, range: range)
        case "g", "rg", "k":
            if let color = deviceColorFromOperands() { gstate.fillColor = color }
        case "sc", "scn":
            // Pattern names and other color spaces with more components are not followed;
            // one, three or four numbers are read as gray, RGB or CMYK.
            if let color = deviceColorFromOperands() { gstate.fillColor = color }
        case "cs":
            // The initial color of every device and most other spaces is black.
            gstate.fillColor = .black
        case "Do":
            if let name = nameOperand {
                let kind = xobjectKinds[name] ?? .image
                if kind == .form, let source = resolver?.form(named: name) {
                    if let bbox = source.bbox {
                        let bounds = bbox.applying(source.matrix.concatenating(gstate.ctm))
                        graphics.append(PDFGraphic(kind: .form, bounds: bounds, stream: stream))
                    } else {
                        addXObject(.form)
                    }
                    // The form's own content is drawn at this point of the stream,
                    // so its glyphs belong to the page exactly like the page's own.
                    drawForm(source)
                } else {
                    addXObject(kind)
                }
            }
        case "m", "l", "c", "v", "y", "re", "h", "S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "n":
            performPath(name, range: range)
        default:
            break
        }
    }

    private mutating func performPath(_ name: String, range: Range<Int>) {
        if pathStart == nil { pathStart = range.lowerBound }
        switch name {
        case "m", "l":
            if let (x, y) = pairOperand() { pathPoints.append(CGPoint(x: x, y: y)) }
        case "c":
            if let (x1, y1, x2, y2, x3, y3) = sixNumbers() {
                pathPoints.append(CGPoint(x: x1, y: y1))
                pathPoints.append(CGPoint(x: x2, y: y2))
                pathPoints.append(CGPoint(x: x3, y: y3))
            }
        case "v", "y":
            // The first control point of `v` is the current point, which is
            // already part of the path; the remaining points are the operands.
            if let (x1, y1, x2, y2) = quadOperand() {
                pathPoints.append(CGPoint(x: x1, y: y1))
                pathPoints.append(CGPoint(x: x2, y: y2))
            }
        case "re":
            if let (x, y, width, height) = quadOperand() {
                pathPoints.append(CGPoint(x: x, y: y))
                pathPoints.append(CGPoint(x: x + width, y: y))
                pathPoints.append(CGPoint(x: x + width, y: y + height))
                pathPoints.append(CGPoint(x: x, y: y + height))
            }
        case "h":
            // The closing line ends at the subpath start, which is recorded already.
            break
        case "S", "s", "f", "F", "f*", "B", "B*", "b", "b*":
            paintPath(byteRange: (pathStart ?? range.lowerBound)..<range.upperBound)
            pathStart = nil
        case "n":
            pathPoints.removeAll(keepingCapacity: true)
            pathStart = nil
        default:
            break
        }
    }

    // MARK: - Operands

    private var firstNumber: CGFloat? {
        for token in operands {
            if case .number(let value) = token.kind { return CGFloat(value) }
        }
        return nil
    }

    private var lastNumber: CGFloat? {
        for token in operands.reversed() {
            if case .number(let value) = token.kind { return CGFloat(value) }
        }
        return nil
    }

    private var nameOperand: String? {
        for token in operands {
            if case .name(let name) = token.kind { return name }
        }
        return nil
    }

    private func firstTwoNumbers() -> (CGFloat, CGFloat)? {
        var first: CGFloat?
        for token in operands {
            if case .number(let value) = token.kind {
                if let a = first { return (a, CGFloat(value)) }
                first = CGFloat(value)
            }
        }
        return nil
    }

    private func pairOperand() -> (CGFloat, CGFloat)? {
        var n1: CGFloat = 0
        var n0: CGFloat = 0
        var found = 0
        for token in operands.reversed() {
            if case .number(let value) = token.kind {
                if found == 0 { n1 = CGFloat(value) }
                else { n0 = CGFloat(value); return (n0, n1) }
                found += 1
            }
        }
        return nil
    }

    private func quadOperand() -> (CGFloat, CGFloat, CGFloat, CGFloat)? {
        var n3: CGFloat = 0, n2: CGFloat = 0, n1: CGFloat = 0
        var found = 0
        for token in operands.reversed() {
            if case .number(let value) = token.kind {
                switch found {
                case 0: n3 = CGFloat(value)
                case 1: n2 = CGFloat(value)
                case 2: n1 = CGFloat(value)
                default: return (CGFloat(value), n1, n2, n3)
                }
                found += 1
            }
        }
        return nil
    }

    private func sixNumbers() -> (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)? {
        var n5: CGFloat = 0, n4: CGFloat = 0, n3: CGFloat = 0, n2: CGFloat = 0, n1: CGFloat = 0
        var found = 0
        for token in operands.reversed() {
            if case .number(let value) = token.kind {
                switch found {
                case 0: n5 = CGFloat(value)
                case 1: n4 = CGFloat(value)
                case 2: n3 = CGFloat(value)
                case 3: n2 = CGFloat(value)
                case 4: n1 = CGFloat(value)
                default: return (CGFloat(value), n1, n2, n3, n4, n5)
                }
                found += 1
            }
        }
        return nil
    }

    private func matrixOperand() -> CGAffineTransform? {
        guard let (a, b, c, d, tx, ty) = sixNumbers() else { return nil }
        return CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
    }

    private func deviceColorFromOperands() -> PDFColor? {
        var c0: CGFloat = 0, c1: CGFloat = 0, c2: CGFloat = 0, c3: CGFloat = 0
        var count = 0
        for token in operands {
            if case .number(let value) = token.kind {
                let clamped = min(max(CGFloat(value), 0), 1)
                switch count {
                case 0: c0 = clamped
                case 1: c1 = clamped
                case 2: c2 = clamped
                case 3: c3 = clamped
                default: return nil
                }
                count += 1
            }
        }
        switch count {
        case 1: return PDFColor(red: c0, green: c0, blue: c0)
        case 3: return PDFColor(red: c0, green: c1, blue: c2)
        case 4: return PDFColor(red: (1 - c0) * (1 - c3), green: (1 - c1) * (1 - c3),
                                blue: (1 - c2) * (1 - c3))
        default: return nil
        }
    }

    // MARK: - Text

    private mutating func moveLine(tx: CGFloat, ty: CGFloat) {
        textLineMatrix = CGAffineTransform(translationX: tx, y: ty).concatenating(textLineMatrix)
        textMatrix = textLineMatrix
    }

    private mutating func show(op: String, range: Range<Int>) {
        let opIndex = showOps.count
        let glyphStart = glyphs.count
        let text = gstate.text
        let decoder = fonts[text.fontName] ?? FallbackFontDecoder(fontName: text.fontName)
        let fontName = decoder.fontName
        let style = decoder.style
        let ctm = gstate.ctm
        let fillColor = gstate.fillColor

        // Linear part of textMatrix x CTM is constant across a Tj/TJ operator
        // because adjustments and glyph advances only translate along text x.
        let combA = textMatrix.a * ctm.a + textMatrix.b * ctm.c
        let combB = textMatrix.a * ctm.b + textMatrix.b * ctm.d
        let combC = textMatrix.c * ctm.a + textMatrix.d * ctm.c
        let combD = textMatrix.c * ctm.b + textMatrix.d * ctm.d

        let verticalX = text.fontSize < 0 ? -combC : combC
        let verticalY = text.fontSize < 0 ? -combD : combD
        let fontSize = abs(text.fontSize) * hypot(verticalX, verticalY)
        let horizScale = hypot(combA, combB)
        let upright = Self.isUpright(horizontal: CGPoint(x: combA, y: combB),
                                     vertical: CGPoint(x: verticalX, y: verticalY))
        let riseX = text.rise * combC
        let riseY = text.rise * combD
        let scaleFactor = text.fontSize * text.horizontalScaling

        var inArray = false
        for token in operands {
            switch token.kind {
            case .arrayStart:
                inArray = true
            case .arrayEnd:
                inArray = false
            case .number(let amount) where inArray:
                // A TJ number moves the pen back by n/1000 em, without spacing.
                let tx = -CGFloat(amount) / 1000 * scaleFactor
                textMatrix.tx += tx * textMatrix.a
                textMatrix.ty += tx * textMatrix.b
            case .string(let bytes):
                let decoded = decoder.decode(bytes)
                glyphs.reserveCapacity(glyphs.count + decoded.count)
                for char in decoded {
                    let originX = riseX + textMatrix.tx * ctm.a + textMatrix.ty * ctm.c + ctm.tx
                    let originY = riseY + textMatrix.tx * ctm.b + textMatrix.ty * ctm.d + ctm.ty
                    // Section 9.4.4: tx = ((w0 * Tfs) + Tc + (isWordSpace ? Tw : 0)) * Th.
                    let tx = (char.width * text.fontSize + text.charSpacing
                        + (char.isWordSpace ? text.wordSpacing : 0)) * text.horizontalScaling
                    let advance = tx * horizScale
                    glyphs.append(PDFGlyph(unicode: char.unicode,
                                           origin: CGPoint(x: originX, y: originY),
                                           advance: advance,
                                           fontSize: fontSize, fontName: fontName, style: style,
                                           opIndex: opIndex, renderMode: text.renderMode,
                                           isUpright: upright,
                                           color: fillColor))
                    textMatrix.tx += tx * textMatrix.a
                    textMatrix.ty += tx * textMatrix.b
                }
            default:
                break
            }
        }
        showOps.append(PDFShowOp(byteRange: range, op: op, glyphRange: glyphStart..<glyphs.count,
                                 stream: stream))
    }

    static func deviceColor(_ components: [CGFloat]) -> PDFColor? {
        let c = components.map { min(max($0, 0), 1) }
        switch c.count {
        case 1: return PDFColor(red: c[0], green: c[0], blue: c[0])
        case 3: return PDFColor(red: c[0], green: c[1], blue: c[2])
        case 4: return PDFColor(red: (1 - c[0]) * (1 - c[3]), green: (1 - c[1]) * (1 - c[3]),
                                blue: (1 - c[2]) * (1 - c[3]))
        default: return nil
        }
    }

    /// The text space x axis maps to page +x and the y axis to page +y, within a small tolerance.
    static func isUpright(horizontal: CGPoint, vertical: CGPoint) -> Bool {
        horizontal.x > 0 && abs(horizontal.y) <= horizontal.x * 0.05
            && vertical.y > 0 && abs(vertical.x) <= vertical.y * 0.05
    }

    // MARK: - Graphics

    private mutating func addXObject(_ kind: PDFGraphic.Kind) {
        let unitSquare = CGRect(x: 0, y: 0, width: 1, height: 1)
        graphics.append(PDFGraphic(kind: kind, bounds: unitSquare.applying(gstate.ctm), stream: stream))
    }

    /// Draws a form XObject the way `Do` does: the form's /Matrix is concatenated
    /// to the CTM, its content is read with its own resources, and the graphics
    /// state is restored afterwards.
    private mutating func drawForm(_ source: PDFFormSource) {
        // A form that draws itself, directly or through another form, would
        // never finish. Eight levels is far beyond any real document.
        guard formStack.count < 8, !formStack.contains(source.index) else { return }

        let savedState = gstate
        let parentStates = savedStates
        let savedTextMatrix = textMatrix
        let savedTextLineMatrix = textLineMatrix
        // The sentinel absorbs a stray Q in the form's own content.
        savedStates.append(gstate)
        let savedFonts = fonts
        let savedKinds = xobjectKinds
        let savedResolver = resolver
        let savedStream = stream

        formStack.append(source.index)
        gstate.ctm = source.matrix.concatenating(gstate.ctm)
        textMatrix = .identity
        textLineMatrix = .identity
        // A form with no resources of its own is damaged, but its text still
        // reads when the resources of the stream that drew it are used.
        if !source.fonts.isEmpty { fonts = source.fonts }
        if !source.xobjectKinds.isEmpty { xobjectKinds = source.xobjectKinds }
        if let nested = source.resolver { resolver = nested }
        stream = source.index
        run(source.content)

        stream = savedStream
        resolver = savedResolver
        xobjectKinds = savedKinds
        fonts = savedFonts
        formStack.removeLast()
        // A form may leave q/Q unbalanced; the drawing stream must not inherit that.
        savedStates = parentStates
        gstate = savedState
        textMatrix = savedTextMatrix
        textLineMatrix = savedTextLineMatrix
    }

    private mutating func paintPath(byteRange: Range<Int>) {
        defer { pathPoints.removeAll(keepingCapacity: true) }
        guard !pathPoints.isEmpty else { return }
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for point in pathPoints {
            let transformed = point.applying(gstate.ctm)
            minX = min(minX, transformed.x)
            maxX = max(maxX, transformed.x)
            minY = min(minY, transformed.y)
            maxY = max(maxY, transformed.y)
        }
        // A path with no extent paints nothing.
        guard maxX > minX || maxY > minY else { return }
        graphics.append(PDFGraphic(kind: .path,
                                   bounds: CGRect(x: minX, y: minY,
                                                  width: maxX - minX, height: maxY - minY),
                                   byteRange: byteRange, stream: stream))
    }
}
