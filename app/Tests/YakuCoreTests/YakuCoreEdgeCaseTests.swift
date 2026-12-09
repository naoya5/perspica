import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import YakuCore

@Suite("YakuCore layout & optimization edge cases")
struct YakuCoreEdgeCaseTests {
    // MARK: - Synthetic PDF page helper

    private static let body = PDFFontStyle(
        isSerif: true, isBold: false, isItalic: false, isMath: false, isMonospace: false
    )

    private struct SyntheticPage {
        var glyphs: [PDFGlyph] = []
        var graphics: [PDFGraphic] = []
        let box = CGRect(x: 0, y: 0, width: 612, height: 792)
        var op = 0

        @discardableResult
        mutating func run(
            _ text: String,
            x: CGFloat,
            y: CGFloat,
            size: CGFloat = 10,
            style: PDFFontStyle = YakuCoreEdgeCaseTests.body,
            advance: CGFloat? = nil
        ) -> CGFloat {
            let step = advance ?? size * 0.5
            var cursor = x
            for character in text {
                glyphs.append(PDFGlyph(
                    unicode: String(character),
                    origin: CGPoint(x: cursor, y: y),
                    advance: step,
                    fontSize: size,
                    fontName: "F1",
                    style: style,
                    opIndex: op,
                    renderMode: 0
                ))
                cursor += step
            }
            op += 1
            return cursor
        }

        mutating func hRule(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat = 0.5) {
            graphics.append(PDFGraphic(
                kind: .path,
                bounds: CGRect(x: x, y: y, width: width, height: height)
            ))
        }

        func paragraphs() -> [PDFParagraph] {
            PDFLayoutAnalyzer.paragraphs(glyphs: glyphs, graphics: graphics, pageBox: box)
        }
    }

    private func text(_ paragraph: PDFParagraph) -> String {
        paragraph.segments.reduce(into: "") { result, segment in
            switch segment {
            case .text(let value): result += value
            case .formula(let value, _, _): result += value
            }
        }
    }

    // MARK: - NativePDF Layout: Tables, Lists, Captions

    @Test("segmented per-cell horizontal rules merge into full table rules")
    func segmentedHorizontalRulesTable() {
        var page = SyntheticPage()
        // Top, mid, bottom rules drawn as 3 cell-width segments each (below minimumWidth individually).
        for y in [700.0, 682.0, 646.0] as [CGFloat] {
            page.hRule(x: 72, y: y, width: 80)
            page.hRule(x: 152, y: y, width: 80)
            page.hRule(x: 232, y: y, width: 80)
        }
        // Header row
        page.run("Model", x: 76, y: 688)
        page.run("Score", x: 156, y: 688)
        page.run("Latency", x: 236, y: 688)
        // Data rows
        page.run("Alpha", x: 76, y: 668)
        page.run("92.4", x: 156, y: 668)
        page.run("12ms", x: 236, y: 668)
        page.run("Beta", x: 76, y: 652)
        page.run("95.1", x: 156, y: 652)
        page.run("15ms", x: 236, y: 652)

        let lines = PDFLayoutGlyphs.lines(from: PDFLayoutGlyphs.prepare(page.glyphs))
        let regions = PDFLayoutTables.regions(lines: lines, graphics: page.graphics, pageBox: page.box)
        #expect(regions.count == 1)
        let paragraphs = page.paragraphs()
        #expect(!paragraphs.isEmpty)
        #expect(paragraphs.allSatisfy { $0.role == .other && !$0.translate })
    }

    @Test("right-aligned ruleless numeric table with wrapped continuation row stays non-translated table cells")
    func rightAlignedRulelessTableWithWrap() {
        var page = SyntheticPage()
        // Four columns: col0 left-aligned, col1/col2/col3 right-aligned at x=260, 350, 440.
        func rightAligned(_ text: String, rightX: CGFloat, y: CGFloat) {
            let width = CGFloat(text.count) * 5
            page.run(text, x: rightX - width, y: y)
        }

        page.run("Method", x: 72, y: 700)
        rightAligned("BLEU", rightX: 260, y: 700)
        rightAligned("Params", rightX: 350, y: 700)
        rightAligned("Hours", rightX: 440, y: 700)

        page.run("Base", x: 72, y: 684)
        rightAligned("27.3", rightX: 260, y: 684)
        rightAligned("65.0", rightX: 350, y: 684)
        rightAligned("1.20", rightX: 440, y: 684)

        page.run("Large", x: 72, y: 668)
        rightAligned("28.4", rightX: 260, y: 668)
        rightAligned("213.0", rightX: 350, y: 668)
        rightAligned("3.50", rightX: 440, y: 668)

        // Sparse wrapped continuation line in column 0 only.
        page.run("variant", x: 72, y: 656)

        page.run("Distilled", x: 72, y: 640)
        rightAligned("27.9", rightX: 260, y: 640)
        rightAligned("42.0", rightX: 350, y: 640)
        rightAligned("0.80", rightX: 440, y: 640)

        let lines = PDFLayoutGlyphs.lines(from: PDFLayoutGlyphs.prepare(page.glyphs))
        let regions = PDFLayoutTables.regions(lines: lines, graphics: page.graphics, pageBox: page.box)
        #expect(regions.count == 1)
        let paragraphs = page.paragraphs()
        #expect(!paragraphs.isEmpty)
        #expect(paragraphs.allSatisfy { $0.role == .other && !$0.translate })
    }

    @Test("hanging-indent list items with dash, asterisk, and parenthesized markers stay one paragraph")
    func hangingIndentListItems() {
        var page = SyntheticPage()
        // Dash list item with hanging-indent continuation line.
        page.run("- First bullet point that wraps onto a second line", x: 72, y: 700)
        page.run("aligned under the text rather than the dash.", x: 82, y: 688)
        // Parenthesized multi-digit marker with hanging indent.
        page.run("(10) Tenth numbered item with hanging continuation", x: 72, y: 672)
        page.run("that continues cleanly on the next line.", x: 96, y: 660)
        // Middle-dot bullet.
        page.run("・Another bullet item with hanging indent", x: 72, y: 644)
        page.run("continuing on the following line.", x: 82, y: 632)

        let paragraphs = page.paragraphs()
        #expect(paragraphs.count == 3)
        #expect(paragraphs.allSatisfy { $0.role == .listItem })
        #expect(text(paragraphs[0]).contains("aligned under the text"))
        #expect(text(paragraphs[1]).contains("continues cleanly"))
        #expect(text(paragraphs[2]).contains("following line."))
    }

    @Test("hanging-indent multi-line figure caption stays one caption paragraph")
    func hangingIndentCaption() {
        var page = SyntheticPage()
        page.run("Figure 1: Overview of the encoder-decoder architecture", x: 72, y: 500, size: 9)
        page.run("showing attention weights across layers.", x: 112, y: 489, size: 9)

        let paragraphs = page.paragraphs()
        #expect(paragraphs.count == 1)
        #expect(paragraphs[0].role == .caption)
        #expect(text(paragraphs[0]).contains("showing attention weights"))
    }

    // MARK: - NativePDF Typesetter

    @Test("two-line paragraph computes true baseline-to-baseline leading")
    func trueBaselineLeadingOnTwoLineParagraph() {
        // Two 10pt lines in a 26pt box have 16pt baseline-to-baseline leading
        // (vs 12pt in a 22pt box); the taller box preserves wider leading at full font size.
        let tightBox = CGRect(x: 72, y: 600, width: 120, height: 22)
        let airyBox = CGRect(x: 72, y: 600, width: 120, height: 26)
        let text = "一行目の文章です。二行目の文章です。"
        let tight = PDFTypesetter.layout(PDFTypesetInput(
            pieces: [.text(text)],
            box: tightBox,
            maxBox: tightBox.insetBy(dx: 0, dy: -100),
            fontSize: 10,
            lineCount: 2,
            serif: true,
            bold: false,
            alignment: .natural
        ))
        let airy = PDFTypesetter.layout(PDFTypesetInput(
            pieces: [.text(text)],
            box: airyBox,
            maxBox: airyBox.insetBy(dx: 0, dy: -100),
            fontSize: 10,
            lineCount: 2,
            serif: true,
            bold: false,
            alignment: .natural
        ))
        #expect(airy.fontSize >= 8.5)
        #expect(!airy.overflowed)
        #expect(airy.usedRect.height > tight.usedRect.height + 2.0)
    }

    @Test("elevated inline superscript with negative descent stays above baseline and inside usedRect")
    func elevatedInlineSuperscript() {
        let box = CGRect(x: 72, y: 600, width: 240, height: 40)
        // Place a baseline-aligned inline (id 0, descent: 0) and an elevated superscript
        // (id 1, descent: -5) on the same line so they share the exact same baseline.
        let input = PDFTypesetInput(
            pieces: [
                .text("参考文献"),
                .inline(id: 0, size: CGSize(width: 8, height: 7), descent: 0),
                .text("と注釈"),
                .inline(id: 1, size: CGSize(width: 8, height: 7), descent: -5),
                .text("を参照する。"),
            ],
            box: box,
            maxBox: box.insetBy(dx: 0, dy: -80),
            fontSize: 10,
            lineCount: 1,
            serif: true,
            bold: false,
            alignment: .natural
        )
        let result = PDFTypesetter.layout(input)
        let basePlaced = result.inlinePlacements[0]
        let superPlaced = result.inlinePlacements[1]
        #expect(basePlaced != nil)
        #expect(superPlaced != nil)
        if let basePlaced, let superPlaced {
            #expect(abs((superPlaced.minY - basePlaced.minY) - 5.0) < 0.01)
            #expect(result.usedRect.maxY >= superPlaced.maxY - 0.01)
            #expect(result.usedRect.minY <= basePlaced.minY + 0.01)
        }
    }

    @Test("degenerate zero-width typesetter box does not trap or produce NaN")
    func degenerateZeroWidthTypesetterBox() {
        let box = CGRect(x: 72, y: 600, width: 0, height: 20)
        let input = PDFTypesetInput(
            pieces: [.text("テスト")],
            box: box,
            maxBox: box,
            fontSize: 10,
            lineCount: 1,
            serif: true,
            bold: false,
            alignment: .natural
        )
        let layout = PDFTypesetter.layout(input)
        #expect(!layout.fontSize.isNaN)
        #expect(!layout.usedRect.width.isNaN)
        #expect(!layout.usedRect.height.isNaN)
    }

    // MARK: - OverlayTextFit

    @Test("OverlayTextFit handles zero/negative height and avoids unused one-line probe when widenTo is nil")
    func overlayFitZeroHeightAndNoUnusedProbe() {
        var maxWidthSeen: CGFloat = 0
        let layout = OverlayTextFit.layout(
            text: "overflowing text",
            blockSize: CGSize(width: 120, height: 0),
            originalFontSize: 12,
            widenTo: nil,
            measure: { _, width, size in
                maxWidthSeen = max(maxWidthSeen, width)
                return size * 2
            }
        )
        #expect(layout.overflow > 0)
        #expect(layout.fontSize > 0)
        #expect(maxWidthSeen <= 120.001)
    }

    @Test("OverlayTextFit legalWrapWidth pulls break back to 1 character before a forbidden line-start char")
    func overlayFitTwoCharKinsoku() {
        // Greedy width 22 fits 2 chars ("あい"), leaving forbidden "ー" at start of line 2.
        // Pulling back to 1 char ("あ") puts "いー" on line 2 with a legal start character.
        let legal = OverlayTextFit.legalWrapWidth(
            "あいー",
            upTo: 22,
            atLeast: 10,
            size: 10,
            height: 10,
            measure: { text, width, _ in
                let charsPerLine = max(1, Int(width / 10))
                let lines = (text.count + charsPerLine - 1) / charsPerLine
                return CGFloat(lines) * 10
            }
        )
        #expect(legal < 20)
        #expect(legal >= 10)
    }

    // MARK: - OverlayGeometry

    @Test("snapToPixelGrid preserves positive size on sub-pixel rects")
    func snapToPixelGridNeverCollapsesPositiveSize() {
        let tiny = CGRect(x: 10.1, y: 20.1, width: 0.2, height: 0.2)
        let snapped = OverlayGeometry.snapToPixelGrid(tiny, scale: 2)
        #expect(snapped.width >= 0.5)
        #expect(snapped.height >= 0.5)
    }

    @Test("wideningWidth stops before a slightly overlapping right-hand neighbor")
    func wideningWidthRespectsOverlappingNeighbor() {
        let frame = CGRect(x: 100, y: 200, width: 100, height: 20)
        // Neighbor starts at x=195 (overlaps frame's right edge by 5pt, still right of midX=150).
        let neighbor = CGRect(x: 195, y: 200, width: 100, height: 20)
        let widened = OverlayGeometry.wideningWidth(frame: frame, neighbors: [neighbor], captureRight: 500)
        #expect(widened == nil)
    }

    @Test("resolvePlacements clamps inside tiny and non-integer bounds and separates narrow stacked blocks")
    func resolvePlacementsTinyBoundsAndNarrowBlocks() {
        // Tiny bounds smaller than 2 * paddingX (12pt).
        let tinyBounds = CGRect(x: 0.3, y: 0.3, width: 8.4, height: 30.4)
        let inputs = [
            OverlayGeometry.PlacementInput(
                id: 0,
                frame: CGRect(x: 2, y: 20, width: 2, height: 10),
                width: 2,
                height: 10
            ),
            OverlayGeometry.PlacementInput(
                id: 1,
                frame: CGRect(x: 2, y: 15, width: 2, height: 10),
                width: 2,
                height: 10
            ),
        ]
        let placed = OverlayGeometry.resolvePlacements(inputs, in: tinyBounds, scale: 2)
        #expect(placed.count == 2)
        if let first = placed[0], let second = placed[1] {
            // Second narrow block (width 2) must be pushed down below the first.
            #expect(second.maxY <= first.minY)
        }
        // Every rect must stay strictly inside tinyBounds (no horizontal overflow).
        for rect in placed.values {
            #expect(rect.minX >= tinyBounds.minX - 0.5)
            #expect(rect.maxX <= tinyBounds.maxX + 0.5)
        }
    }

    // MARK: - OverlayBackground

    @Test("OverlayBackground samples perimeter ring evenly on large blocks")
    func overlayBackgroundLargeBlockPerimeterSampling() {
        let width = 600
        let height = 500
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        // Paint the interior of a large block pure black, leaving a 4px white ring around it.
        let block = CGRect(x: 10, y: 10, width: 580, height: 480)
        for y in 10..<490 {
            for x in 10..<590 {
                let offset = (y * width + x) * 4
                pixels[offset] = 0
                pixels[offset + 1] = 0
                pixels[offset + 2] = 0
            }
        }
        let img = PixelImage(width: width, height: height, pixels: pixels)
        let bg = OverlayBackground.color(in: img, around: block, ringWidth: 4)
        #expect(bg.luminance > 0.95)
    }

    @Test("OverlayBackground handles truncated or empty PixelImage buffers safely")
    func overlayBackgroundTruncatedBufferSafe() {
        let broken = PixelImage(width: 100, height: 100, pixels: [0, 0, 0])
        let rect = CGRect(x: 10, y: 10, width: 20, height: 20)
        let bg = OverlayBackground.color(in: broken, around: rect)
        #expect(bg == .white)
        let ink = OverlayBackground.textColor(in: broken, block: rect, background: bg)
        #expect(ink == .black)
    }

    // MARK: - OCRTiling

    @Test("OCRTiling collapses seam-clipped fragment with corrupted boundary glyph")
    func ocrTilingCorruptedSeamFragment() {
        let full = OCRLine(
            text: "Hello World",
            rect: CGRect(x: 100, y: 50, width: 140, height: 20),
            confidence: 0.95
        )
        // Clipped near tile seam with trailing vertical bar artifact from sliced glyph.
        let clipped = OCRLine(
            text: "Hello|",
            rect: CGRect(x: 100, y: 51, width: 70, height: 19),
            confidence: 0.70
        )
        let merged = OCRTiling.merge([[clipped], [full]])
        #expect(merged.count == 1)
        #expect(merged[0].text == "Hello World")
    }

    // MARK: - YakuCore Optimization Regressions

    @Test("PDFContentLexer fast number, name, and string parsing matches PDF syntax")
    func lexerFastNumberNameAndStringParsing() {
        let stream = "-12.5 +.25 42. 12345678901234567890 /Plain /Esc#20Name (a(b)\\n\\101) true false null Tj"
        var lexer = PDFContentLexer(Array(stream.utf8))
        var kinds: [PDFContentToken.Kind] = []
        while let token = lexer.next() {
            kinds.append(token.kind)
        }
        #expect(kinds.count == 11)
        if case .number(let n0) = kinds[0] { #expect(abs(n0 - (-12.5)) < 1e-9) } else { Issue.record("n0") }
        if case .number(let n1) = kinds[1] { #expect(abs(n1 - 0.25) < 1e-9) } else { Issue.record("n1") }
        if case .number(let n2) = kinds[2] { #expect(abs(n2 - 42.0) < 1e-9) } else { Issue.record("n2") }
        if case .number(let n3) = kinds[3] { #expect(n3 > 1e19) } else { Issue.record("n3") }
        #expect(kinds[4] == .name("Plain"))
        #expect(kinds[5] == .name("Esc Name"))
        #expect(kinds[6] == .string(Array("a(b)\nA".utf8)))
        #expect(kinds[7] == .boolean(true))
        #expect(kinds[8] == .boolean(false))
        #expect(kinds[9] == .null)
        #expect(kinds[10] == .op("Tj"))
    }

    @Test("PDFZlib single-pass compress and decompress round-trips and rejects bad Adler-32")
    func zlibRoundTripAndChecksumRejection() {
        for payload in [Data(), Data("short".utf8), Data(repeating: 0x5A, count: 65_536)] {
            let compressed = PDFZlib.compress(payload)
            let restored = PDFZlib.decompress(compressed)
            #expect(restored == payload)

            // Flip a bit in the Adler-32 trailer and verify rejection.
            var corrupted = compressed
            corrupted[corrupted.count - 1] ^= 0x01
            #expect(PDFZlib.decompress(corrupted) == nil)
        }
    }

    @Test("PDFToUnicodeCMap decodes multi-byte codespace, BMP fast path, and surrogate pairs")
    func cmapMultiByteAndSurrogatePairs() {
        let cmapSource = """
        begincodespacerange
        <00> <7F>
        <8000> <FFFF>
        endcodespacerange
        beginbfchar
        <41> <0041>
        <8001> <3042>
        <8002> <D83DDE00>
        endbfchar
        """
        let cmap = PDFToUnicodeCMap(Array(cmapSource.utf8))
        let bytes: [UInt8] = [0x41, 0x80, 0x01, 0x80, 0x02]
        #expect(cmap.codeLength(in: bytes, at: 0) == 1)
        #expect(cmap.codeLength(in: bytes, at: 1) == 2)
        #expect(cmap.mappings[0x41] == "A")
        #expect(cmap.mappings[0x8001] == "あ")
        #expect(cmap.mappings[0x8002] == "😀")
    }

    @Test("PDFFontDecoder pre-resolved simple table respects CMap, Differences, and subset prefix stripping")
    func fontDecoderSimpleTableAndSubsetPrefix() {
        let cmapSource = """
        begincodespacerange
        <00> <FF>
        endcodespacerange
        beginbfchar
        <42> <03B2>
        endbfchar
        """
        let desc = PDFFontDescription(
            kind: .type1,
            baseFont: "ABCDEF+Times-Roman",
            firstChar: 0x41,
            widths: [722, 667, 667],
            baseEncoding: "WinAnsiEncoding",
            differences: [0x43: "gamma"],
            toUnicode: Array(cmapSource.utf8)
        )
        let decoder = PDFFontDecoder(desc)
        let decoded = decoder.decode([0x41, 0x42, 0x43])
        #expect(decoded.map(\.unicode) == ["A", "β", "γ"])
        #expect(PDFFontDecoder.style(forBaseFont: "ABCDEF+Times-Bold", flags: 0).isBold)
        #expect(PDFFontDecoder.style(forBaseFont: "ABCDEF+Times-Bold", flags: 0).isSerif)
    }
}
