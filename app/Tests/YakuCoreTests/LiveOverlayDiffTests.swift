import CoreGraphics
import Foundation
import Testing
@testable import YakuCore

@Suite("Live overlay diff")
struct LiveOverlayDiffTests {
    private func solidImage(width: Int, height: Int, luma: UInt8) -> PixelImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            let offset = index * 4
            pixels[offset] = luma
            pixels[offset + 1] = luma
            pixels[offset + 2] = luma
            pixels[offset + 3] = 255
        }
        return PixelImage(width: width, height: height, pixels: pixels)
    }

    private func paintedImage(
        width: Int,
        height: Int,
        background: UInt8,
        bandYRange: Range<Int>,
        bandLuma: UInt8
    ) -> PixelImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let value = bandYRange.contains(y) ? bandLuma : background
            for x in 0..<width {
                let offset = (y * width + x) * 4
                pixels[offset] = value
                pixels[offset + 1] = value
                pixels[offset + 2] = value
                pixels[offset + 3] = 255
            }
        }
        return PixelImage(width: width, height: height, pixels: pixels)
    }

    private func ocrBlock(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat = 240, height: CGFloat = 24) -> OCRBlock {
        OCRBlock(lines: [
            OCRLine(text: text, rect: CGRect(x: x, y: y, width: width, height: height), confidence: 0.98)
        ])
    }

    // MARK: - Frame fingerprinting

    @Test("identical frames report zero difference and skip OCR")
    func identicalFramesSkipOCR() {
        let image = paintedImage(width: 128, height: 128, background: 240, bandYRange: 32..<64, bandLuma: 30)
        let first = LiveOverlayDiff.fingerprint(of: image)
        let second = LiveOverlayDiff.fingerprint(of: image)

        #expect(LiveOverlayDiff.differenceRatio(between: first, and: second) == 0)
        #expect(!LiveOverlayDiff.hasMeaningfulChange(from: first, to: second))
    }

    @Test("minor luminance jitter within tolerance is treated as unchanged")
    func minorJitterWithinTolerance() {
        let a = solidImage(width: 128, height: 128, luma: 200)
        let b = solidImage(width: 128, height: 128, luma: 204)
        let fpA = LiveOverlayDiff.fingerprint(of: a)
        let fpB = LiveOverlayDiff.fingerprint(of: b)

        #expect(LiveOverlayDiff.differenceRatio(between: fpA, and: fpB) == 0)
        #expect(!LiveOverlayDiff.hasMeaningfulChange(from: fpA, to: fpB))
    }

    @Test("scrolled band triggers meaningful frame change")
    func scrolledBandTriggersChange() {
        let before = paintedImage(width: 128, height: 128, background: 245, bandYRange: 16..<48, bandLuma: 20)
        let after = paintedImage(width: 128, height: 128, background: 245, bandYRange: 48..<80, bandLuma: 20)
        let fpBefore = LiveOverlayDiff.fingerprint(of: before)
        let fpAfter = LiveOverlayDiff.fingerprint(of: after)

        let ratio = LiveOverlayDiff.differenceRatio(between: fpBefore, and: fpAfter)
        #expect(ratio > 0.2)
        #expect(LiveOverlayDiff.hasMeaningfulChange(from: fpBefore, to: fpAfter))
    }

    @Test("missing previous fingerprint or resized frame counts as changed")
    func missingOrResizedFrameCountsAsChanged() {
        let small = LiveOverlayDiff.fingerprint(of: solidImage(width: 64, height: 64, luma: 120))
        let large = LiveOverlayDiff.fingerprint(of: solidImage(width: 128, height: 128, luma: 120))

        #expect(LiveOverlayDiff.hasMeaningfulChange(from: nil, to: small))
        #expect(LiveOverlayDiff.differenceRatio(between: small, and: large) == 1.0)
        #expect(LiveOverlayDiff.hasMeaningfulChange(from: small, to: large))
    }

    // MARK: - Block differential matching

    @Test("scrolled blocks inherit translations while disappeared blocks are removed and new ones are queued")
    func scrollDiffCarriesOverTranslationsAndQueuesNewBlocks() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(
                id: 10,
                text: "Header paragraph",
                rect: CGRect(x: 40, y: 20, width: 300, height: 24),
                translation: "見出しの段落"
            ),
            LiveOverlayDiff.TrackedBlock(
                id: 11,
                text: "Main article body",
                rect: CGRect(x: 40, y: 120, width: 300, height: 24),
                translation: "記事本文"
            ),
            LiveOverlayDiff.TrackedBlock(
                id: 12,
                text: "Footer note",
                rect: CGRect(x: 40, y: 220, width: 300, height: 24),
                translation: "フッター注記"
            ),
        ]

        // Scroll down by 100px: Header scrolled off-screen, Main & Footer shifted up by 100px,
        // and a brand-new paragraph appeared at the bottom.
        let next = [
            ocrBlock("Main article body", x: 40, y: 20, width: 300, height: 24),
            ocrBlock("Footer note", x: 40, y: 120, width: 300, height: 24),
            ocrBlock("Newly revealed section", x: 40, y: 220, width: 300, height: 24),
        ]

        let result = LiveOverlayDiff.diff(previous: previous, next: next)

        #expect(result.removedIDs == [10])
        #expect(result.addedIndexes == [2])
        #expect(result.indexesNeedingTranslation == [2])
        #expect(result.matched.count == 2)

        #expect(result.matched[0].nextIndex == 0)
        #expect(result.matched[0].previousID == 11)
        #expect(result.matched[0].translation == "記事本文")
        #expect(result.matched[0].delta == CGVector(dx: 0, dy: -100))
        #expect(result.matched[0].moved)

        #expect(result.matched[1].nextIndex == 1)
        #expect(result.matched[1].previousID == 12)
        #expect(result.matched[1].translation == "フッター注記")
        #expect(result.matched[1].delta == CGVector(dx: 0, dy: -100))
        #expect(result.matched[1].moved)
    }

    @Test("matched block without translation yet remains in translation queue")
    func matchedBlockWithoutTranslationStillNeedsTranslation() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(
                id: 1,
                text: "Pending block",
                rect: CGRect(x: 20, y: 100, width: 200, height: 20),
                translation: nil
            ),
        ]
        let next = [
            ocrBlock("Pending block", x: 20, y: 60, width: 200, height: 20),
        ]

        let result = LiveOverlayDiff.diff(previous: previous, next: next)

        #expect(result.matched.count == 1)
        #expect(result.matched[0].previousID == 1)
        #expect(result.addedIndexes.isEmpty)
        #expect(result.removedIDs.isEmpty)
        #expect(result.indexesNeedingTranslation == [0])
    }

    @Test("duplicate labels match nearest neighbors after scroll")
    func duplicateLabelsMatchNearestNeighbors() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(
                id: 1,
                text: "Read more",
                rect: CGRect(x: 50, y: 100, width: 100, height: 20),
                translation: "続きを読む"
            ),
            LiveOverlayDiff.TrackedBlock(
                id: 2,
                text: "Read more",
                rect: CGRect(x: 50, y: 300, width: 100, height: 20),
                translation: "もっと読む"
            ),
        ]
        let next = [
            ocrBlock("Read more", x: 50, y: 80, width: 100, height: 20),
            ocrBlock("Read more", x: 50, y: 280, width: 100, height: 20),
        ]

        let result = LiveOverlayDiff.diff(previous: previous, next: next)

        #expect(result.matched.count == 2)
        #expect(result.matched[0].previousID == 1)
        #expect(result.matched[0].translation == "続きを読む")
        #expect(result.matched[1].previousID == 2)
        #expect(result.matched[1].translation == "もっと読む")
        #expect(result.indexesNeedingTranslation.isEmpty)
    }

    @Test("whitespace differences normalize cleanly across frames")
    func whitespaceNormalizationMatches() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(
                id: 7,
                text: "  Hello   world \n",
                rect: CGRect(x: 10, y: 50, width: 120, height: 20),
                translation: "こんにちは世界"
            ),
        ]
        let next = [
            ocrBlock("Hello world", x: 10, y: 50, width: 120, height: 20),
        ]

        let result = LiveOverlayDiff.diff(previous: previous, next: next)

        #expect(result.matched.count == 1)
        #expect(result.matched[0].previousID == 7)
        #expect(!result.matched[0].moved)
        #expect(result.indexesNeedingTranslation.isEmpty)
    }

    @Test("empty previous or empty next frame behaves predictably")
    func emptyBoundaryCases() {
        let next = [ocrBlock("Alpha", x: 0, y: 0)]
        let fromEmpty = LiveOverlayDiff.diff(previous: [], next: next)
        #expect(fromEmpty.matched.isEmpty)
        #expect(fromEmpty.addedIndexes == [0])
        #expect(fromEmpty.indexesNeedingTranslation == [0])
        #expect(fromEmpty.removedIDs.isEmpty)

        let previous = [
            LiveOverlayDiff.TrackedBlock(id: 9, text: "Alpha", rect: CGRect(x: 0, y: 0, width: 100, height: 20), translation: "アルファ")
        ]
        let toEmpty = LiveOverlayDiff.diff(previous: previous, next: [])
        #expect(toEmpty.matched.isEmpty)
        #expect(toEmpty.addedIndexes.isEmpty)
        #expect(toEmpty.indexesNeedingTranslation.isEmpty)
        #expect(toEmpty.removedIDs == [9])
    }
}
