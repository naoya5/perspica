import CoreGraphics
import CoreText
import Foundation
import PDFKit
import Testing
@testable import YakuCore

/// End-to-end runs of the native PDF translator on the public Attention paper.
/// The fixture is not part of the repository: put it at `fixtures/attention.pdf`
/// in the repository root (https://arxiv.org/pdf/1706.03762v7). Tests skip without it.
@Suite struct NativePDFTranslatorTests {
    static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../../../fixtures/attention.pdf").standardized

    static func outputDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("native-pdf-tests", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Stands in for the engine: Japanese text that keeps every formula token in order.
    @Sendable static func fakeTranslate(_ source: String) async throws -> String {
        let tokens = source.matches(of: /\{v\d+\}/).map { String($0.output) }
        return "これは訳文です" + tokens.map { "、\($0)" }.joined() + "。"
    }

    @Test func translatesEveryPageWithAFakeEngine() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path) else { return }
        let directory = try Self.outputDirectory()
        let mono = directory.appendingPathComponent("attention.fake.ja.pdf")
        let dual = directory.appendingPathComponent("attention.fake.ja.dual.pdf")
        let result = try await NativePDFTranslator.translate(
            input: Self.fixture, monoOutput: mono, dualOutput: dual,
            translate: Self.fakeTranslate, progress: { _, _ in })

        let translated = try #require(PDFDocument(url: mono))
        let original = try #require(PDFDocument(url: Self.fixture))
        #expect(translated.pageCount == original.pageCount)
        #expect(result.paragraphs > 100)
        #expect(result.formulaFallbacks == 0)
        // Body text of page 3 (index 2) is gone and the translation is there.
        let page = try #require(translated.page(at: 2)?.string)
        #expect(page.contains("これは訳文です"))
        #expect(!page.contains("The encoder is composed of a stack"))
        #expect(PDFDocument(url: dual)?.pageCount == original.pageCount)
        print("native pdf fake run: \(mono.path) paragraphs=\(result.paragraphs)")
    }

    /// Crop marks outside one half must never appear in the other. Links on
    /// each side should open its own destination, even across different widths.
    @Test func sideBySideClipsBothHalvesAndKeepsNavigation() async throws {
        let dir = try Self.outputDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.pdf")
        let mono = dir.appendingPathComponent("mono.pdf")
        let dual = dir.appendingPathComponent("dual.pdf")
        var media = CGRect(x: 0, y: 0, width: 420, height: 300)
        var crop = CGRect(x: 40, y: 0, width: 340, height: 300)
        let info = [kCGPDFContextTitle: "Navigation"] as CFDictionary
        let context = try #require(CGContext(source as CFURL, mediaBox: &media, info))
        context.beginPDFPage([kCGPDFContextCropBox: Data(bytes: &crop, count: MemoryLayout<CGRect>.size)] as CFDictionary)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 380, y: 0, width: 40, height: 300))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 300))
        let text = NSAttributedString(string: "This sentence links to the next page.", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 12, nil),
        ])
        context.textPosition = CGPoint(x: 64, y: 220)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        context.setDestination("next" as CFString, for: CGRect(x: 64, y: 214, width: 200, height: 16))
        let url = try #require(URL(string: "https://example.com/paper"))
        context.setURL(url as CFURL, for: CGRect(x: 360, y: 140, width: 40, height: 12))
        context.endPDFPage()
        // A target below the visible crop must not scroll either pane off the sheet.
        var targetCrop = CGRect(x: 20, y: 40, width: 380, height: 240)
        let targetBox = Data(bytes: &targetCrop, count: MemoryLayout<CGRect>.size)
        context.beginPDFPage([kCGPDFContextCropBox: targetBox] as CFDictionary)
        context.addDestination("next" as CFString, at: CGPoint(x: 70, y: 20))
        context.endPDFPage()
        context.closePDF()

        _ = try await NativePDFTranslator.translate(input: source, monoOutput: mono, dualOutput: dual,
                                                     translate: Self.fakeTranslate, progress: { _, _ in })
        let doc = try #require(PDFDocument(url: dual))
        #expect(doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "Navigation")
        #expect(doc.pageCount == 2)
        let page = try #require(doc.page(at: 0))
        #expect(page.bounds(for: .mediaBox).size == CGSize(width: 680, height: 300))
        #expect(page.string?.contains("This sentence") == true)
        #expect(page.string?.contains("これは訳文です") == true)
        let links = page.annotations.sorted { $0.bounds.minX < $1.bounds.minX }
        #expect(links.count == 4)
        let jumps = links.compactMap(\.destination)
        #expect(jumps.map(\.point) == [CGPoint(x: 50, y: 0), CGPoint(x: 430, y: 0)])
        #expect(jumps.allSatisfy { $0.page == doc.page(at: 1) })
        let external = links.filter { $0.url == url }
        #expect(external.map(\.bounds.minX) == [320, 660])
        #expect(external.map(\.bounds.width) == [20, 20])

        // Sample the two 40-pt margins at the seam, away from any text.
        let pdf = try #require(CGPDFDocument(dual as CFURL))
        let sheet = try #require(pdf.page(at: 1))
        let strip = try #require(CGContext(data: nil, width: 80, height: 1, bitsPerComponent: 8, bytesPerRow: 80,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        strip.setFillColor(gray: 1, alpha: 1)
        strip.fill(CGRect(x: 0, y: 0, width: 80, height: 1))
        strip.translateBy(x: -300, y: -100)
        strip.drawPDFPage(sheet)
        let pixels = try #require(strip.data?.assumingMemoryBound(to: UInt8.self))
        #expect((0..<80).allSatisfy { pixels[$0] == 255 })
    }

    @Test func linksSurviveTranslation() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path) else { return }
        let source = try #require(CGPDFDocument(Self.fixture as CFURL))
        let links = PDFLinkReader.links(in: source)
        let pageLinks = links.values.joined().filter { if case .page = $0.target { true } else { false } }
        #expect(pageLinks.count > 50)

        let mono = try Self.outputDirectory().appendingPathComponent("attention.links.pdf")
        _ = try await NativePDFTranslator.translate(
            input: Self.fixture, monoOutput: mono, dualOutput: nil,
            options: NativePDFTranslator.Options(pages: [1]),
            translate: Self.fakeTranslate, progress: { _, _ in })
        let output = try #require(PDFDocument(url: mono))
        let original = try #require(PDFDocument(url: Self.fixture))
        for index in [1, 4, 9] {
            let before = original.page(at: index)!.annotations.filter { $0.type == "Link" }.count
            let after = output.page(at: index)!.annotations.filter { $0.type == "Link" }.count
            #expect(after == before, "page \(index + 1)")
        }
        // A citation on page 2 still jumps to the reference list.
        let jump = output.page(at: 1)!.annotations.first { $0.destination != nil }
        let target = try #require(jump?.destination?.page)
        #expect(output.index(for: target) >= 9)
    }

    @Test func paragraphsReturnedUnchangedKeepTheirGlyphs() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path) else { return }
        let mono = try Self.outputDirectory().appendingPathComponent("attention.echo.pdf")
        let result = try await NativePDFTranslator.translate(
            input: Self.fixture, monoOutput: mono, dualOutput: nil,
            options: NativePDFTranslator.Options(pages: [11]),
            translate: { $0 }, progress: { _, _ in })
        #expect(result.paragraphs > 0)
        #expect(result.unchanged == result.paragraphs)
        let original = try #require(PDFDocument(url: Self.fixture)?.page(at: 11)?.string)
        let output = try #require(PDFDocument(url: mono)?.page(at: 11)?.string)
        #expect(output == original)
    }

    /// "VGG-19" and "34-layer plain" drawn by one operator: translating the second
    /// removes the operator, so the first is set again in its own words.
    @Test func textSharingARemovedOperatorIsSetAgain() {
        let style = PDFFontStyle(isSerif: true, isBold: false, isItalic: false, isMath: false, isMonospace: false)
        let labels = "VGG-19" + "34-layer plain"
        let glyphs = labels.enumerated().map { offset, character in
            PDFGlyph(unicode: String(character), origin: CGPoint(x: 80 + CGFloat(offset) * 5, y: 700),
                     advance: 5, fontSize: 8, fontName: "F1", style: style, opIndex: 0, renderMode: 0)
        }
        let content = PDFPageContent(glyphs: glyphs,
                                     showOps: [PDFShowOp(byteRange: 0..<10, op: "TJ", glyphRange: 0..<glyphs.count)],
                                     graphics: [])
        func paragraph(_ text: String, _ range: Range<Int>, translate: Bool) -> PDFParagraph {
            PDFParagraph(role: translate ? .body : .other, bounds: CGRect(x: 80, y: 700, width: 100, height: 8),
                         lineBounds: [], segments: [.text(text)], glyphIndices: Array(range),
                         fontSize: 8, style: style, translate: translate)
        }
        var work = NativePDFTranslator.PageWork(
            index: 0, mediaBox: CGRect(x: 0, y: 0, width: 612, height: 792), page: content,
            paragraphs: [paragraph("VGG-19", 0..<6, translate: false),
                         paragraph("34-layer plain", 6..<glyphs.count, translate: true)])
        work.pieces[1] = .init(pieces: [.text("34層プレーン")], formulas: [], isFallback: false)
        work.restoreDroppedText()
        guard case .text(let restored)? = work.pieces[0]?.pieces.first else {
            Issue.record("VGG-19 was not set again")
            return
        }
        #expect(restored == "VGG-19")
    }

    @Test func aPDFWithoutTextFailsInsteadOfFinishingEmpty() async throws {
        let directory = try Self.outputDirectory()
        let scan = directory.appendingPathComponent("scan.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        let context = try #require(CGContext(scan as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(gray: 0.3, alpha: 1)
        context.fill(CGRect(x: 40, y: 40, width: 220, height: 320))
        context.endPDFPage()
        context.closePDF()
        await #expect(throws: NativePDFTranslator.Failure.noText) {
            _ = try await NativePDFTranslator.translate(
                input: scan, monoOutput: directory.appendingPathComponent("scan.ja.pdf"), dualOutput: nil,
                translate: Self.fakeTranslate, progress: { _, _ in })
        }
    }

    /// A one-page PDF with a paragraph drawn by Core Text, as a Mac app writes it.
    static func makeTextPDF(_ text: String, font: String, at url: URL, box: CGRect = CGRect(x: 0, y: 0, width: 420, height: 600),
                            crop: CGRect? = nil) throws {
        var mediaBox = box
        let context = try #require(CGContext(url as CFURL, mediaBox: &mediaBox, nil))
        var info: [String: Any] = [:]
        if var crop { info[kCGPDFContextCropBox as String] = Data(bytes: &crop, count: MemoryLayout<CGRect>.size) }
        context.beginPDFPage(info as CFDictionary)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, 11, nil),
        ])
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0),
                                             CGPath(rect: CGRect(x: 60, y: 300, width: 300, height: 200), transform: nil), nil)
        CTFrameDraw(frame, context)
        context.endPDFPage()
        context.closePDF()
    }

    @Test func japaneseTextFromAMacAppIsReadAndReplaced() async throws {
        let directory = try Self.outputDirectory()
        let source = directory.appendingPathComponent("japanese.pdf")
        let japanese = "これは日本語の段落です。メニューバーの翻訳アプリで英語に訳します。文字の位置は元の段落の枠に合わせます。"
        try Self.makeTextPDF(japanese, font: "HiraMinProN-W3", at: source)
        let page = try #require(CGPDFDocument(source as CFURL)?.page(at: 1))
        let work = NativePDFTranslator.analyze(page, index: 0, textSource: PDFDocument(url: source)?.page(at: 0))
        let text = work.paragraphs.flatMap(\.segments).map { segment -> String in
            if case .text(let value) = segment { return value }
            return ""
        }.joined()
        #expect(text.contains("日本語の段落"))
        // Lines of Japanese join without an inserted space.
        #expect(!text.contains("訳 します") && !text.contains("の 段落"))

        let output = directory.appendingPathComponent("japanese.en.pdf")
        _ = try await NativePDFTranslator.translate(input: source, monoOutput: output, dualOutput: nil,
                                                     translate: { _ in "This paragraph was translated into English." },
                                                     progress: { _, _ in })
        let result = try #require(PDFDocument(url: output)?.page(at: 0)?.string)
        #expect(result.contains("translated into English"))
        #expect(!result.contains("日本語の段落"))
    }

    @Test func rotatedAndCroppedPagesKeepHowTheyLook() async throws {
        let directory = try Self.outputDirectory()
        let english = "This is a paragraph of English text that the translator replaces with a short Japanese sentence."
        let plain = directory.appendingPathComponent("plain.pdf")
        try Self.makeTextPDF(english, font: "Times-Roman", at: plain)
        let rotatedURL = directory.appendingPathComponent("rotated.pdf")
        let rotated = try #require(PDFDocument(url: plain))
        rotated.page(at: 0)?.rotation = 90
        #expect(rotated.write(to: rotatedURL))
        let croppedURL = directory.appendingPathComponent("cropped.pdf")
        try Self.makeTextPDF(english, font: "Times-Roman", at: croppedURL, crop: CGRect(x: 40, y: 250, width: 340, height: 300))

        for (input, size) in [(rotatedURL, CGSize(width: 600, height: 420)), (croppedURL, CGSize(width: 340, height: 300))] {
            let output = directory.appendingPathComponent(input.deletingPathExtension().lastPathComponent + ".ja.pdf")
            _ = try await NativePDFTranslator.translate(input: input, monoOutput: output, dualOutput: nil,
                                                         translate: Self.fakeTranslate, progress: { _, _ in })
            let page = try #require(PDFDocument(url: output)?.page(at: 0))
            #expect(page.bounds(for: .mediaBox).size == size, "\(input.lastPathComponent)")
            #expect(page.string?.contains("これは訳文です") == true, "\(input.lastPathComponent)")
        }
    }

    @Test func allRotationsAndCropOffsetAlignTranslatedTextBounds() async throws {
        let directory = try Self.outputDirectory()
        let english = "This paragraph verifies coordinate alignment across every page rotation and crop box offset."
        let baseCrop = CGRect(x: 40, y: 250, width: 340, height: 300)
        let baseURL = directory.appendingPathComponent("align-base.pdf")
        try Self.makeTextPDF(english, font: "Times-Roman", at: baseURL, crop: baseCrop)

        for angle in [0, 90, 180, 270] {
            let inputURL = directory.appendingPathComponent("align-\(angle).pdf")
            let doc = try #require(PDFDocument(url: baseURL))
            doc.page(at: 0)?.rotation = angle
            #expect(doc.write(to: inputURL))

            let sourceCG = try #require(CGPDFDocument(inputURL as CFURL))
            let sourcePage = try #require(sourceCG.page(at: 1))
            let work = NativePDFTranslator.analyze(sourcePage, index: 0)
            let originalParagraph = try #require(work.paragraphs.first { $0.translate })
            let view = NativePDFTranslator.PageView(sourcePage)
            let expectedRect = originalParagraph.bounds.applying(view.transform)

            let outputURL = directory.appendingPathComponent("align-\(angle).ja.pdf")
            let dualURL = directory.appendingPathComponent("align-\(angle).dual.pdf")
            _ = try await NativePDFTranslator.translate(
                input: inputURL, monoOutput: outputURL, dualOutput: dualURL,
                translate: Self.fakeTranslate, progress: { _, _ in })
            let outPage = try #require(PDFDocument(url: outputURL)?.page(at: 0))
            let expectedSize = (angle % 180 != 0)
                ? CGSize(width: baseCrop.height, height: baseCrop.width)
                : baseCrop.size
            #expect(outPage.bounds(for: .mediaBox).size == expectedSize, "rotation \(angle)")
            #expect(outPage.string?.contains("これは訳文です") == true, "rotation \(angle)")

            let outCG = try #require(CGPDFDocument(outputURL as CFURL)?.page(at: 1))
            let width = Int(ceil(expectedSize.width))
            let height = Int(ceil(expectedSize.height))
            var pixels = [UInt8](repeating: 255, count: width * height)
            let bitmap = try #require(CGContext(
                data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
            ))
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
            bitmap.drawPDFPage(outCG)

            // The right pane must match the mono output even for rotated, offset crops.
            let spread = try #require(CGPDFDocument(dualURL as CFURL)?.page(at: 1))
            #expect(spread.getBoxRect(.mediaBox).size == CGSize(width: 2 * width, height: height))
            let right = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
            ))
            right.setFillColor(gray: 1, alpha: 1)
            right.fill(CGRect(x: 0, y: 0, width: width, height: height))
            right.translateBy(x: -CGFloat(width), y: 0)
            right.drawPDFPage(spread)
            let data = try #require(right.data)
            let rightPixels = UnsafeRawBufferPointer(start: data, count: width * height)
            #expect(pixels.elementsEqual(rightPixels), "right pane at rotation \(angle)")

            var minX = width, maxX = -1, minY = height, maxY = -1
            for row in 0..<height {
                for col in 0..<width where pixels[row * width + col] < 240 {
                    let pdfY = height - 1 - row
                    if col < minX { minX = col }
                    if col > maxX { maxX = col }
                    if pdfY < minY { minY = pdfY }
                    if pdfY > maxY { maxY = pdfY }
                }
            }
            #expect(maxX >= minX && maxY >= minY, "rotation \(angle) rendered no ink")
            let ink = CGRect(x: CGFloat(minX), y: CGFloat(minY),
                             width: CGFloat(maxX - minX + 1), height: CGFloat(maxY - minY + 1))
            // Rendered translated ink must land inside the transformed original paragraph box.
            let tolerance: CGFloat = 12
            #expect(ink.minX >= expectedRect.minX - tolerance, "rotation \(angle) minX \(ink) vs \(expectedRect)")
            #expect(ink.maxX <= expectedRect.maxX + tolerance, "rotation \(angle) maxX \(ink) vs \(expectedRect)")
            #expect(ink.minY >= expectedRect.minY - tolerance, "rotation \(angle) minY \(ink) vs \(expectedRect)")
            #expect(ink.maxY <= expectedRect.maxY + tolerance, "rotation \(angle) maxY \(ink) vs \(expectedRect)")
        }
    }

    @Test func growthBoxRespectsCropBoxAndAlignmentDetectsCenterAndRight() {
        let style = PDFFontStyle(isSerif: true, isBold: false, isItalic: false, isMath: false, isMonospace: false)
        let cropBox = CGRect(x: 40, y: 250, width: 340, height: 300)
        let mediaBox = CGRect(x: 0, y: 0, width: 420, height: 600)

        let bodyParagraph = PDFParagraph(
            role: .body,
            bounds: CGRect(x: 60, y: 400, width: 280, height: 40),
            lineBounds: [CGRect(x: 60, y: 420, width: 280, height: 12),
                         CGRect(x: 60, y: 400, width: 280, height: 12)],
            segments: [.text("Body")], glyphIndices: [], fontSize: 12, style: style, translate: true
        )
        let work = NativePDFTranslator.PageWork(
            index: 0, mediaBox: mediaBox, cropBox: cropBox,
            page: PDFPageContent(glyphs: [], showOps: [], graphics: []),
            paragraphs: [bodyParagraph]
        )
        let growth = NativePDFTranslator.growthBox(for: 0, in: work)
        // Must not grow below cropBox.minY + margin (250 + 15 = 265), never down to mediaBox.minY + 36 (36).
        #expect(growth.minY >= cropBox.minY)
        #expect(growth.minY >= 264)

        // Multi-line centered heading relative to cropBox (midX = 210).
        let centeredHeading = PDFParagraph(
            role: .heading,
            bounds: CGRect(x: 110, y: 500, width: 200, height: 28),
            lineBounds: [CGRect(x: 110, y: 516, width: 200, height: 12),
                         CGRect(x: 150, y: 500, width: 120, height: 12)],
            segments: [.text("Centered Heading")], glyphIndices: [], fontSize: 12, style: style, translate: true
        )
        #expect(NativePDFTranslator.alignment(of: centeredHeading, in: cropBox) == .center)

        // Multi-line right-aligned block on the right side of cropBox.
        let rightBlock = PDFParagraph(
            role: .body,
            bounds: CGRect(x: 240, y: 460, width: 120, height: 28),
            lineBounds: [CGRect(x: 240, y: 476, width: 120, height: 12),
                         CGRect(x: 280, y: 460, width: 80, height: 12)],
            segments: [.text("Right aligned")], glyphIndices: [], fontSize: 12, style: style, translate: true
        )
        #expect(NativePDFTranslator.alignment(of: rightBlock, in: cropBox) == .right)
    }

    @Test func deduplicatesRepeatedParagraphsAndPreservesParallelOrder() async throws {
        let directory = try Self.outputDirectory()
        let multiURL = directory.appendingPathComponent("multi-dedupe.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 420, height: 600)
        let context = try #require(CGContext(multiURL as CFURL, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("Times-Roman" as CFString, 11, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]
        func drawBox(_ text: String, in rect: CGRect) {
            let attr = NSAttributedString(string: text, attributes: attrs)
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attr),
                                                 CFRange(location: 0, length: 0),
                                                 CGPath(rect: rect, transform: nil), nil)
            CTFrameDraw(frame, context)
        }
        let repeated = "Repeated boilerplate notice that appears on every page of this report."
        for pageNum in 1...4 {
            context.beginPDFPage(nil)
            drawBox(repeated, in: CGRect(x: 60, y: 440, width: 300, height: 80))
            drawBox("Unique paragraph number \(pageNum) with its own distinct sentence content.",
                    in: CGRect(x: 60, y: 280, width: 300, height: 80))
            context.endPDFPage()
        }
        context.closePDF()

        actor CallCounter {
            var count = 0
            func record() -> Int {
                count += 1
                return count
            }
        }
        let counter = CallCounter()
        let outputURL = directory.appendingPathComponent("multi-dedupe.ja.pdf")
        let result = try await NativePDFTranslator.translate(
            input: multiURL, monoOutput: outputURL, dualOutput: nil,
            options: NativePDFTranslator.Options(concurrency: 4),
            translate: { source in
                let call = await counter.record()
                // Vary delay so concurrent tasks finish out of order.
                try await Task.sleep(for: .milliseconds((5 - (call % 4)) * 5))
                if source.contains("Repeated boilerplate") {
                    return "全ページ共通の定型文です。"
                }
                for pageNum in 1...4 where source.contains("number \(pageNum)") {
                    return "ページ\(pageNum)の固有の段落です。"
                }
                return "その他"
            },
            progress: { _, _ in })

        let totalCalls = await counter.count
        // 4 pages × 2 paragraphs = 8 total paragraphs, but only 5 unique sources (1 repeated + 4 unique).
        #expect(result.paragraphs == 8)
        #expect(totalCalls == 5)

        let outDoc = try #require(PDFDocument(url: outputURL))
        #expect(outDoc.pageCount == 4)
        for pageNum in 1...4 {
            let text = try #require(outDoc.page(at: pageNum - 1)?.string)
            #expect(text.contains("全ページ共通の定型文です。"), "page \(pageNum) missing repeated translation")
            #expect(text.contains("ページ\(pageNum)の固有の段落です。"), "page \(pageNum) order mismatch")
        }
    }

    @Test func translatedParagraphInsideKeptOperatorIsNotDoubleDrawn() {
        let style = PDFFontStyle(isSerif: true, isBold: false, isItalic: false, isMath: false, isMonospace: false)
        // One operator draws 12 untranslated glyphs and 4 translated glyphs (4*2 <= 16 -> operator kept).
        let text = "KeepThisLongText" + "Tiny"
        let glyphs = text.enumerated().map { offset, character in
            PDFGlyph(unicode: String(character), origin: CGPoint(x: 80 + CGFloat(offset) * 5, y: 700),
                     advance: 5, fontSize: 10, fontName: "F1", style: style, opIndex: 0, renderMode: 0)
        }
        let content = PDFPageContent(glyphs: glyphs,
                                     showOps: [PDFShowOp(byteRange: 0..<20, op: "TJ", glyphRange: 0..<glyphs.count)],
                                     graphics: [])
        let keptParagraph = PDFParagraph(role: .other, bounds: CGRect(x: 80, y: 700, width: 80, height: 10),
                                         lineBounds: [], segments: [.text("KeepThisLongText")],
                                         glyphIndices: Array(0..<16), fontSize: 10, style: style, translate: false)
        let smallParagraph = PDFParagraph(role: .body, bounds: CGRect(x: 160, y: 700, width: 20, height: 10),
                                          lineBounds: [], segments: [.text("Tiny")],
                                          glyphIndices: Array(16..<glyphs.count), fontSize: 10, style: style, translate: true)
        var work = NativePDFTranslator.PageWork(
            index: 0, mediaBox: CGRect(x: 0, y: 0, width: 612, height: 792), page: content,
            paragraphs: [keptParagraph, smallParagraph])
        work.pieces[1] = .init(pieces: [.text("小")], formulas: [], isFallback: false)
        work.restoreDroppedText()
        // Because the operator was kept, `smallParagraph` must be removed from `pieces` to prevent ghosting.
        #expect(work.pieces[1] == nil)
    }

    @Test func outlineAndDocumentInfoSurvive() async throws {
        guard FileManager.default.fileExists(atPath: Self.fixture.path) else { return }
        let output = try Self.outputDirectory().appendingPathComponent("attention.outline.pdf")
        _ = try await NativePDFTranslator.translate(input: Self.fixture, monoOutput: output, dualOutput: nil,
                                                     options: NativePDFTranslator.Options(pages: [0]),
                                                     translate: Self.fakeTranslate, progress: { _, _ in })
        let original = try #require(PDFDocument(url: Self.fixture))
        let translated = try #require(PDFDocument(url: output))
        if let root = original.outlineRoot {
            #expect(translated.outlineRoot?.numberOfChildren == root.numberOfChildren)
        }
        let title = original.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String
        if let title, !title.isEmpty {
            #expect(translated.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == title)
        }
    }

    /// Runs against a real engine when `YAKU_TEST_ENGINE_URL` and `YAKU_TEST_ENGINE_KEY` are set.
    @Test func translatesWithTheRealEngine() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let urlString = environment["YAKU_TEST_ENGINE_URL"], let url = URL(string: urlString),
              let key = environment["YAKU_TEST_ENGINE_KEY"]
        else { return }
        // `YAKU_TEST_PDF` points the run at another document.
        let input = environment["YAKU_TEST_PDF"].map { URL(fileURLWithPath: $0) } ?? Self.fixture
        guard FileManager.default.fileExists(atPath: input.path) else { return }
        let client = EngineClient(baseURL: url, apiKey: key)
        let pages = environment["YAKU_TEST_PAGES"].map { Set($0.split(separator: ",").compactMap { Int($0) }) }
        let directory = try Self.outputDirectory()
        let mono = directory.appendingPathComponent("attention.engine.ja.pdf")
        let dual = directory.appendingPathComponent("attention.engine.ja.dual.pdf")
        let started = Date()
        let result = try await NativePDFTranslator.translate(
            input: input, monoOutput: mono, dualOutput: dual,
            options: NativePDFTranslator.Options(pages: pages),
            translate: { source in
                let chunks = TextChunker.chunks(from: source)
                var finished: [String] = []
                for chunk in chunks {
                    let request = PFML3.request(source: chunk.text, sourceLanguage: "en", targetLanguage: "ja",
                                                context: input.deletingPathExtension().lastPathComponent)
                    var buffer = ""
                    for try await piece in client.stream(request) { buffer += piece }
                    finished.append(TranslationCleanup.clean(buffer))
                }
                return TextChunker.join(finished, chunks: chunks)
            },
            progress: { _, _ in })
        let seconds = Date().timeIntervalSince(started)
        print(String(format: "native pdf engine run: %.1fs paragraphs=%d fallbacks=%d -> %@",
                     seconds, result.paragraphs, result.formulaFallbacks, mono.path))
    }
}

/// Prints the analysis of one page when `YAKU_DEBUG_PAGE` is set (0-based), for tuning.
@Suite struct NativePDFDebugDump {
    @Test func dumpPage() throws {
        let input = ProcessInfo.processInfo.environment["YAKU_TEST_PDF"].map { URL(fileURLWithPath: $0) }
            ?? NativePDFTranslatorTests.fixture
        guard let value = ProcessInfo.processInfo.environment["YAKU_DEBUG_PAGE"], let index = Int(value),
              let document = CGPDFDocument(input as CFURL),
              let page = document.page(at: index + 1) else { return }
        let work = NativePDFTranslator.analyze(page, index: index)
        for (number, paragraph) in work.paragraphs.enumerated() {
            let text = paragraph.segments.map { segment -> String in
                switch segment {
                case .text(let value): value
                case .formula(let value, _, _): "{\(value)}"
                }
            }.joined()
            let b = paragraph.bounds
            print(String(format: "P%02d %@ %@ y=%.1f-%.1f x=%.1f-%.1f fs=%.1f lines=%d | ", number,
                         "\(paragraph.role)", paragraph.translate ? "T" : "-", b.minY, b.maxY, b.minX, b.maxX,
                         paragraph.fontSize, paragraph.lineBounds.count) + String(text.prefix(110)))
            guard ProcessInfo.processInfo.environment["YAKU_DEBUG_FORMULAS"] != nil else { continue }
            for case .formula(let value, let bounds, let baseline) in paragraph.segments {
                let inside = paragraph.glyphIndices.map { work.page.glyphs[$0] }
                    .filter { bounds.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }
                    .map(\.unicode).joined()
                print(String(format: "    formula %@ x=%.1f-%.1f y=%.1f-%.1f base=%.1f glyphs=%@",
                             value, bounds.minX, bounds.maxX, bounds.minY, bounds.maxY, baseline, inside))
            }
        }
    }
}

@Suite struct NativePDFOpDebug {
    /// `YAKU_DEBUG_OPS=<page>`: lists the show operators the formula copy keeps on that page.
    @Test func dumpKeptOps() throws {
        guard let value = ProcessInfo.processInfo.environment["YAKU_DEBUG_OPS"], let index = Int(value),
              let document = CGPDFDocument(NativePDFTranslatorTests.fixture as CFURL),
              let page = document.page(at: index + 1) else { return }
        var work = NativePDFTranslator.analyze(page, index: index)
        for (number, paragraph) in work.paragraphs.enumerated() where paragraph.translate {
            work.pieces[number] = .init(pieces: [], formulas: [], isFallback: false)
        }
        let (_, formulas) = work.strippedContents()
        let kept = PDFContentInterpreter.interpret(formulas, fonts: [:]).showOps.count
        print("formula copy keeps \(kept) of \(work.page.showOps.count) show ops")
        for (opIndex, op) in work.page.showOps.enumerated() {
            let text = op.glyphRange.map { work.page.glyphs[$0].unicode }.joined()
            let y = op.glyphRange.first.map { work.page.glyphs[$0].origin.y } ?? 0
            if y > 385, y < 410 { print(String(format: "op %d y=%.1f %@", opIndex, y, text)) }
        }
    }
}

@Suite struct NativePDFFontDebug {
    /// `YAKU_DEBUG_FONTS=<page>` with `YAKU_TEST_PDF`: prints each font and how "0123456789" style codes decode.
    @Test func dumpFonts() throws {
        guard let value = ProcessInfo.processInfo.environment["YAKU_DEBUG_FONTS"], let index = Int(value),
              let path = ProcessInfo.processInfo.environment["YAKU_TEST_PDF"],
              let document = CGPDFDocument(URL(fileURLWithPath: path) as CFURL),
              let page = document.page(at: index + 1),
              let resources = NativePDFTranslator.inheritedDictionary("Resources", of: page) else { return }
        for (name, description) in PDFFontReader.fonts(in: resources).sorted(by: { $0.key < $1.key }) {
            let decoded = PDFFontDecoder(description).decode(Array(48...57).map(UInt8.init)).map(\.unicode).joined()
            print("font \(name) \(description.baseFont) kind=\(description.kind) enc=\(description.baseEncoding ?? "-") diffs=\(description.differences.count) tounicode=\(description.toUnicode != nil) digits=[\(decoded)] diff48=\(description.differences[48] ?? "-")")
        }
    }
}
