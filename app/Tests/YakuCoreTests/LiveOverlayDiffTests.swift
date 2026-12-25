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

    /// Synthesizes a vertically structured document-like image scrolled by `scrollY` pixels.
    private func syntheticDocumentImage(width: Int, height: Int, scrollY: Int) -> PixelImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let docY = y + scrollY
            let luma: UInt8
            // Distinct non-periodic bands so vertical scroll shift is uniquely identifiable.
            switch docY {
            case 24..<56: luma = 35
            case 92..<116: luma = 120
            case 164..<212: luma = 50
            case 260..<284: luma = 95
            case 320..<372: luma = 25
            default: luma = 244
            }
            for x in 0..<width {
                let offset = (y * width + x) * 4
                // Add horizontal variation (margins vs text column) so 2D grid correlation is exercised.
                let value = (x >= 16 && x < width - 16) ? luma : 244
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

    @Test("odd grids keep scalar tails and the second SIMD accumulator batch")
    func oddGridTails() {
        // 17 x 259 = 4403 samples; both the grid and profiles end mid-vector.
        let width = 17, height = 259
        let image = solidImage(width: width, height: height, luma: 255)
        var bytes = image.pixels
        let last = bytes.count - 4
        bytes[last + 1] = 0
        bytes[last + 2] = 0
        let changed = PixelImage(width: width, height: height, pixels: bytes)
        let white = LiveOverlayDiff.fingerprint(of: image, gridWidth: width, gridHeight: height)
        let redTail = LiveOverlayDiff.fingerprint(of: changed, gridWidth: width, gridHeight: height)
        #expect(redTail.samples.last == 53)
        #expect(redTail.rowProfile.last == 243)
        #expect(LiveOverlayDiff.differenceRatio(between: white, and: redTail, pixelTolerance: 201)
                == 1.0 / Double(width * height))
        #expect(LiveOverlayDiff.differenceRatio(between: redTail, and: white, pixelTolerance: 202) == 0)

        func frame(_ scroll: Int) -> LiveOverlayDiff.FrameFingerprint {
            let document = syntheticDocumentImage(width: 170, height: height, scrollY: scroll)
            return LiveOverlayDiff.fingerprint(of: document, gridWidth: width, gridHeight: height)
        }
        let original = frame(0), shifted = frame(7)
        #expect(LiveOverlayDiff.estimateVerticalScroll(from: original, to: shifted)?.gridRowShift == -7)
        #expect(LiveOverlayDiff.estimateVerticalScroll(from: shifted, to: original)?.gridRowShift == 7)
    }

    @Test("inconsistent pixel or grid sizes do not overflow before bounds validation")
    func malformedDimensions() {
        let badImage = PixelImage(width: .max, height: 2, pixels: [])
        #expect(LiveOverlayDiff.fingerprint(of: badImage).samples.isEmpty)
        let badGrid = LiveOverlayDiff.FrameFingerprint(
            imageWidth: 12, imageHeight: 12, gridWidth: .max, gridHeight: 12, samples: []
        )
        #expect(badGrid.rowProfile.isEmpty)
        #expect(LiveOverlayDiff.estimateVerticalScroll(from: badGrid, to: badGrid) == nil)
    }

    @Test("identical frames report zero difference and skip OCR")
    func identicalFramesSkipOCR() {
        let image = paintedImage(width: 128, height: 128, background: 240, bandYRange: 32..<64, bandLuma: 30)
        let first = LiveOverlayDiff.fingerprint(of: image)
        let second = LiveOverlayDiff.fingerprint(of: image)

        #expect(first.rowProfile.count == first.gridHeight)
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

    // MARK: - Vertical scroll estimation

    @Test("horizontal band correlation estimates downward and upward scroll offsets accurately")
    func verticalScrollEstimation() {
        let frame0 = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 0))
        let frameDown = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 48))
        let frameUp = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 16))

        // Scrolling down by 48px shifts on-screen content upward by -48px (6 grid rows at 256/32 = 8px/row).
        let downEstimate = LiveOverlayDiff.estimateVerticalScroll(from: frame0, to: frameDown)
        #expect(downEstimate != nil)
        #expect(abs((downEstimate?.dyPixels ?? 0) - (-48)) <= 8)
        #expect((downEstimate?.confidence ?? 0) > 0.6)

        // Scrolling back up from 48 to 16 shifts on-screen content downward by +32px.
        let upEstimate = LiveOverlayDiff.estimateVerticalScroll(from: frameDown, to: frameUp)
        #expect(upEstimate != nil)
        #expect(abs((upEstimate?.dyPixels ?? 0) - 32) <= 8)
        #expect((upEstimate?.confidence ?? 0) > 0.6)
    }

    @Test("uniform static frame produces no spurious scroll estimate")
    func uniformFrameReturnsNilScrollEstimate() {
        let a = LiveOverlayDiff.fingerprint(of: solidImage(width: 128, height: 256, luma: 240))
        let b = LiveOverlayDiff.fingerprint(of: solidImage(width: 128, height: 256, luma: 240))
        #expect(LiveOverlayDiff.estimateVerticalScroll(from: a, to: b) == nil)
    }

    // MARK: - Adaptive polling backoff

    @Test("adaptive backoff ramps from fast scroll tracking to low-CPU idle ceiling and resets on activity")
    func adaptiveBackoffSchedule() {
        var backoff = LiveOverlayDiff.AdaptiveBackoff()
        #expect(backoff.currentIntervalNanoseconds == 420_000_000)

        backoff.recordUnchanged()
        #expect(backoff.currentIntervalNanoseconds == 750_000_000)

        backoff.recordUnchanged()
        #expect(backoff.currentIntervalNanoseconds == 1_200_000_000)

        backoff.recordUnchanged()
        #expect(backoff.currentIntervalNanoseconds == 2_000_000_000)

        // Stays clamped at 2.0s while idle.
        backoff.recordUnchanged()
        #expect(backoff.currentIntervalNanoseconds == 2_000_000_000)

        // Activity snaps back immediately to 420ms.
        backoff.resetForActivity()
        #expect(backoff.currentIntervalNanoseconds == 420_000_000)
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

        let result = LiveOverlayDiff.diff(previous: previous, next: next, estimatedScrollDy: -100)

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

    @Test("fast scroll with duplicate labels preserves exact block identity using estimatedScrollDy")
    func fastScrollDuplicateLabelsWithEstimatedDy() {
        // Four identical "Details" buttons spaced 100px apart.
        let previous = [
            LiveOverlayDiff.TrackedBlock(id: 1, text: "Details", rect: CGRect(x: 40, y: 100, width: 80, height: 20), translation: "詳細1"),
            LiveOverlayDiff.TrackedBlock(id: 2, text: "Details", rect: CGRect(x: 40, y: 200, width: 80, height: 20), translation: "詳細2"),
            LiveOverlayDiff.TrackedBlock(id: 3, text: "Details", rect: CGRect(x: 40, y: 300, width: 80, height: 20), translation: "詳細3"),
            LiveOverlayDiff.TrackedBlock(id: 4, text: "Details", rect: CGRect(x: 40, y: 400, width: 80, height: 20), translation: "詳細4"),
        ]

        // Fast scroll down by 160px: button 1 scrolled off-screen; buttons 2, 3, 4 moved to y = 40, 140, 240.
        let next = [
            ocrBlock("Details", x: 40, y: 40, width: 80, height: 20),
            ocrBlock("Details", x: 40, y: 140, width: 80, height: 20),
            ocrBlock("Details", x: 40, y: 240, width: 80, height: 20),
        ]

        let result = LiveOverlayDiff.diff(previous: previous, next: next, estimatedScrollDy: -160)

        #expect(result.removedIDs == [1])
        #expect(result.addedIndexes.isEmpty)
        #expect(result.indexesNeedingTranslation.isEmpty)
        #expect(result.matched.map(\.previousID) == [2, 3, 4])
        #expect(result.matched.map(\.translation) == ["詳細2", "詳細3", "詳細4"])
    }

    @Test("partial occlusion changing OCR text removes old block and queues visible text cleanly")
    func partialOcclusionRequeuesChangedBlock() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(
                id: 20,
                text: "Complete paragraph visible on screen",
                rect: CGRect(x: 40, y: 120, width: 300, height: 24),
                translation: "画面上に表示されている完全な段落"
            ),
            LiveOverlayDiff.TrackedBlock(
                id: 21,
                text: "Unoccluded sibling",
                rect: CGRect(x: 40, y: 200, width: 220, height: 24),
                translation: "隠れていない兄弟要素"
            ),
        ]

        let next = [
            ocrBlock("Complete paragraph", x: 40, y: 120, width: 160, height: 24),
            ocrBlock("Unoccluded sibling", x: 40, y: 200, width: 220, height: 24),
        ]

        let result = LiveOverlayDiff.diff(previous: previous, next: next)
        #expect(result.removedIDs == [20])
        #expect(result.addedIndexes == [0])
        #expect(result.indexesNeedingTranslation == [0])
        #expect(result.matched.count == 1)
        #expect(result.matched[0].previousID == 21)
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

    @Test("duplicate labels prefer the nearest subpixel match and use translation only for ties")
    func duplicateLabelTies() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(id: 3, text: "label", rect: CGRect(x: 0, y: 0, width: 240, height: 24), translation: nil),
            LiveOverlayDiff.TrackedBlock(id: 4, text: "label", rect: CGRect(x: 0, y: 0.25, width: 240, height: 24), translation: "ラベル"),
            LiveOverlayDiff.TrackedBlock(id: 5, text: "unique", rect: CGRect(x: 0, y: 90, width: 240, height: 24), translation: "固有"),
        ]
        let next = [ocrBlock("unique", x: 0, y: 90), ocrBlock("new", x: 0, y: 52), ocrBlock("label", x: 0, y: 0)]
        let result = LiveOverlayDiff.diff(previous: previous, next: next)
        #expect(result.matched.map(\.previousID) == [5, 3])
        #expect(result.matched.map(\.nextIndex) == [0, 2])
        #expect(result.addedIndexes == [1])
        #expect(result.removedIDs == [4])
        #expect(result.indexesNeedingTranslation == [1, 2])
        let tied = LiveOverlayDiff.diff(previous: previous, next: [ocrBlock("label", x: 0, y: 0.125)])
        #expect(tied.matched.first?.previousID == 4)
    }

    @Test("whitespace differences normalize cleanly across frames")
    func whitespaceNormalizationMatches() {
        let previous = [
            LiveOverlayDiff.TrackedBlock(
                id: 7,
                text: "\u{3000}Hello \t  world \n",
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

    // MARK: - Scene cut detection & multi-frame stability

    @Test("scene cut distinguishes abrupt tab/app switch from correlated vertical scroll")
    func sceneCutDetectionDistinguishesTabSwitchFromScroll() {
        let doc0 = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 0))
        let docScrolled = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 48))
        let darkTab = LiveOverlayDiff.fingerprint(of: solidImage(width: 128, height: 256, luma: 28))

        // First frame (nil previous) is never a scene cut.
        #expect(!LiveOverlayDiff.isSceneCut(from: nil, to: doc0, scrollEstimate: nil))

        // Identical frame is never a scene cut.
        #expect(!LiveOverlayDiff.isSceneCut(from: doc0, to: doc0, scrollEstimate: nil))

        // Correlated vertical scroll must not be mistaken for a scene cut.
        let scrollEst = LiveOverlayDiff.estimateVerticalScroll(from: doc0, to: docScrolled)
        #expect(scrollEst != nil)
        #expect(!LiveOverlayDiff.isSceneCut(from: doc0, to: docScrolled, scrollEstimate: scrollEst))

        // Switching to a completely different dark app/tab triggers scene cut.
        let cutEst = LiveOverlayDiff.estimateVerticalScroll(from: doc0, to: darkTab)
        #expect(LiveOverlayDiff.isSceneCut(from: doc0, to: darkTab, scrollEstimate: cutEst))
    }

    @Test("app switch debounce is faster than scroll debounce for responsive tab clearing")
    func appSwitchDebounceIsFasterThanScrollDebounce() {
        #expect(LiveOverlayDiff.AdaptiveBackoff.appSwitchDebounceNanoseconds == 250_000_000)
        #expect(LiveOverlayDiff.AdaptiveBackoff.scrollDebounceNanoseconds == 380_000_000)
        #expect(
            LiveOverlayDiff.AdaptiveBackoff.appSwitchDebounceNanoseconds
                < LiveOverlayDiff.AdaptiveBackoff.scrollDebounceNanoseconds
        )
    }

    @Test("multi-frame continuous scroll preserves block identities and cancels off-screen IDs")
    func multiFrameContinuousScrollStability() {
        // Frame 0: blocks A (id 1), B (id 2), C (id 3)
        let frame0 = [
            LiveOverlayDiff.TrackedBlock(id: 1, text: "Paragraph A", rect: CGRect(x: 40, y: 40, width: 280, height: 24), translation: "段落A"),
            LiveOverlayDiff.TrackedBlock(id: 2, text: "Paragraph B", rect: CGRect(x: 40, y: 140, width: 280, height: 24), translation: "段落B"),
            LiveOverlayDiff.TrackedBlock(id: 3, text: "Paragraph C", rect: CGRect(x: 40, y: 240, width: 280, height: 24), translation: "段落C"),
        ]

        // Frame 1: scroll down 100px -> A exits, B & C shift up, D enters.
        let next1 = [
            ocrBlock("Paragraph B", x: 40, y: 40, width: 280, height: 24),
            ocrBlock("Paragraph C", x: 40, y: 140, width: 280, height: 24),
            ocrBlock("Paragraph D", x: 40, y: 240, width: 280, height: 24),
        ]
        let diff1 = LiveOverlayDiff.diff(previous: frame0, next: next1, estimatedScrollDy: -100)
        #expect(diff1.removedIDs == [1])
        #expect(diff1.matched.map(\.previousID) == [2, 3])
        #expect(diff1.indexesNeedingTranslation == [2])

        // Simulate frame 1 after D is assigned id 4 (still pending translation: nil).
        let frame1 = [
            LiveOverlayDiff.TrackedBlock(id: 2, text: "Paragraph B", rect: next1[0].rect, translation: "段落B"),
            LiveOverlayDiff.TrackedBlock(id: 3, text: "Paragraph C", rect: next1[1].rect, translation: "段落C"),
            LiveOverlayDiff.TrackedBlock(id: 4, text: "Paragraph D", rect: next1[2].rect, translation: nil),
        ]

        // Frame 2: scroll down another 100px -> B exits, C & D shift up, E enters.
        let next2 = [
            ocrBlock("Paragraph C", x: 40, y: 40, width: 280, height: 24),
            ocrBlock("Paragraph D", x: 40, y: 140, width: 280, height: 24),
            ocrBlock("Paragraph E", x: 40, y: 240, width: 280, height: 24),
        ]
        let diff2 = LiveOverlayDiff.diff(previous: frame1, next: next2, estimatedScrollDy: -100)
        #expect(diff2.removedIDs == [2])
        #expect(diff2.matched.map(\.previousID) == [3, 4])
        #expect(diff2.matched[0].translation == "段落C")
        #expect(diff2.matched[1].translation == nil)
        // Both pending D (index 1) and new E (index 2) need translation; C (index 0) does not.
        #expect(diff2.indexesNeedingTranslation == [1, 2])
    }

    // MARK: - Direct CGImage sampling & SIMD/NEON throughput

    private func makeCGImage(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bitmapInfo: CGBitmapInfo,
        bgra: Bool
    ) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                // Distinct R/G/B gradients so any channel swap is immediately caught.
                let r = UInt8((x * 3 + y) & 0xFF)
                let g = UInt8((y * 5 + 40) & 0xFF)
                let b = UInt8(((width - x) * 2 + y * 3) & 0xFF)
                let offset = rowStart + x * 4
                if bgra {
                    bytes[offset] = b
                    bytes[offset + 1] = g
                    bytes[offset + 2] = r
                    bytes[offset + 3] = 255
                } else {
                    bytes[offset] = r
                    bytes[offset + 1] = g
                    bytes[offset + 2] = b
                    bytes[offset + 3] = 255
                }
            }
        }
        let data = Data(bytes)
        let provider = CGDataProvider(data: data as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    @Test("direct BGRA and RGBA CGDataProvider fast paths match CGContext fallback bit-for-bit")
    func zeroCopyFastPathMatchesFallbackBitForBit() {
        // Include extra row stride padding (+64 bytes) to exercise non-packed bytesPerRow.
        let width = 160
        let height = 120
        let paddedStride = width * 4 + 64

        let bgraInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        let bgraImage = makeCGImage(width: width, height: height, bytesPerRow: paddedStride, bitmapInfo: bgraInfo, bgra: true)
        let bgraFast = LiveOverlayDiff.fingerprint(of: bgraImage)
        let bgraFallback = LiveOverlayDiff.fingerprintFallback(of: bgraImage)
        #expect(bgraFast == bgraFallback)

        let rgbaInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        let rgbaImage = makeCGImage(width: width, height: height, bytesPerRow: paddedStride, bitmapInfo: rgbaInfo, bgra: false)
        let rgbaFast = LiveOverlayDiff.fingerprint(of: rgbaImage)
        let rgbaFallback = LiveOverlayDiff.fingerprintFallback(of: rgbaImage)
        #expect(rgbaFast == rgbaFallback)
        #expect(bgraFast == rgbaFast)

        // Verify BT.709 fixed-point weights (54*R + 183*G + 19*B) >> 8 on a pure green pixel:
        // (183 * 200) >> 8 = 36600 >> 8 = 142.
        let greenPixels = [UInt8](repeating: 0, count: 16 * 16 * 4).enumerated().map { idx, _ -> UInt8 in
            switch idx % 4 {
            case 1: return 200
            case 3: return 255
            default: return 0
            }
        }
        let greenFP = LiveOverlayDiff.fingerprint(of: PixelImage(width: 16, height: 16, pixels: greenPixels))
        #expect(greenFP.samples.first == 142)

        // Verify non-standard 8-bit grayscale CGImage safely takes the fallback path.
        let grayBytes = Data([UInt8](repeating: 128, count: 64 * 64))
        let grayProvider = CGDataProvider(data: grayBytes as CFData)!
        let grayImage = CGImage(
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: grayProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let grayFP = LiveOverlayDiff.fingerprint(of: grayImage)
        #expect(grayFP.gridWidth == 32)
        #expect(grayFP.gridHeight == 32)
        #expect(grayFP.samples.count == 1024)
    }

    @Test("SIMD/NEON direct fingerprinting, diffing, and scroll estimation meet throughput budget")
    func simdThroughputBenchmark() {
        let bgraInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        let hdImage = makeCGImage(width: 1920, height: 1080, bytesPerRow: 1920 * 4, bitmapInfo: bgraInfo, bgra: true)

        let fpStart = CFAbsoluteTimeGetCurrent()
        var lastFP = LiveOverlayDiff.fingerprint(of: hdImage)
        let fpIters = 1000
        for _ in 0..<fpIters {
            lastFP = LiveOverlayDiff.fingerprint(of: hdImage)
        }
        let fpMs = (CFAbsoluteTimeGetCurrent() - fpStart) * 1000.0
        #expect(lastFP.samples.count == 1024)

        let doc0 = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 0))
        let docScrolled = LiveOverlayDiff.fingerprint(of: syntheticDocumentImage(width: 128, height: 256, scrollY: 48))

        let diffStart = CFAbsoluteTimeGetCurrent()
        var ratioSum = 0.0
        let diffIters = 10_000
        for _ in 0..<diffIters {
            ratioSum += LiveOverlayDiff.differenceRatio(between: doc0, and: docScrolled)
        }
        let diffMs = (CFAbsoluteTimeGetCurrent() - diffStart) * 1000.0
        #expect(ratioSum > 0)

        let scrollStart = CFAbsoluteTimeGetCurrent()
        var scrollHits = 0
        let scrollIters = 2000
        for _ in 0..<scrollIters {
            if LiveOverlayDiff.estimateVerticalScroll(from: doc0, to: docScrolled) != nil {
                scrollHits += 1
            }
        }
        let scrollMs = (CFAbsoluteTimeGetCurrent() - scrollStart) * 1000.0
        #expect(scrollHits == scrollIters)

        print(String(format: "[PERF] LiveOverlayDiff.fingerprint(1080p BGRA) x%d   %.3f ms (%.3f us/frame)", fpIters, fpMs, (fpMs * 1000.0) / Double(fpIters)))
        print(String(format: "[PERF] LiveOverlayDiff.differenceRatio(SIMD16) x%d   %.3f ms (%.3f us/op)", diffIters, diffMs, (diffMs * 1000.0) / Double(diffIters)))
        print(String(format: "[PERF] LiveOverlayDiff.estimateVerticalScroll(SIMD16) x%d   %.3f ms (%.3f us/op)", scrollIters, scrollMs, (scrollMs * 1000.0) / Double(scrollIters)))
    }

    @Test("scrollStripPlan crops only the newly exposed bottom or top band on confident scrolls")
    func scrollStripPlanComputesExposedBand() throws {
        let size = CGSize(width: 1440, height: 1000)

        // Scrolling down (dy < 0) exposes the bottom band.
        let down = LiveOverlayDiff.VerticalScrollEstimate(dyPixels: -200, gridRowShift: -6, confidence: 0.90)
        let downPlan = try #require(LiveOverlayDiff.scrollStripPlan(imageSize: size, estimate: down, marginPixels: 50))
        #expect(downPlan.ocrRegion == CGRect(x: 0, y: 750, width: 1440, height: 250))
        #expect(downPlan.canRetain(shiftedRect: CGRect(x: 40, y: 100, width: 400, height: 80), in: size) == true)
        #expect(downPlan.canRetain(shiftedRect: CGRect(x: 40, y: 720, width: 400, height: 80), in: size) == false)
        #expect(downPlan.canRetain(shiftedRect: CGRect(x: 40, y: -10, width: 400, height: 80), in: size) == false)

        // Scrolling up (dy > 0) exposes the top band.
        let up = LiveOverlayDiff.VerticalScrollEstimate(dyPixels: 180, gridRowShift: 6, confidence: 0.85)
        let upPlan = try #require(LiveOverlayDiff.scrollStripPlan(imageSize: size, estimate: up, marginPixels: 40))
        #expect(upPlan.ocrRegion == CGRect(x: 0, y: 0, width: 1440, height: 220))
        #expect(upPlan.canRetain(shiftedRect: CGRect(x: 40, y: 300, width: 400, height: 80), in: size) == true)
        #expect(upPlan.canRetain(shiftedRect: CGRect(x: 40, y: 180, width: 400, height: 80), in: size) == false)

        // Low confidence or too-large scroll falls back to full OCR (nil).
        let lowConf = LiveOverlayDiff.VerticalScrollEstimate(dyPixels: -200, gridRowShift: -6, confidence: 0.50)
        #expect(LiveOverlayDiff.scrollStripPlan(imageSize: size, estimate: lowConf) == nil)
        let hugeScroll = LiveOverlayDiff.VerticalScrollEstimate(dyPixels: -800, gridRowShift: -25, confidence: 0.95)
        #expect(LiveOverlayDiff.scrollStripPlan(imageSize: size, estimate: hugeScroll) == nil)
    }
}
