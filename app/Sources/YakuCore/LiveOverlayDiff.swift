import CoreGraphics
import Foundation

/// Lightweight frame-change detection, vertical scroll estimation, adaptive
/// polling backoff, and block-level differential matching for scroll-following
/// live screen translation.
///
/// The pipeline runs in three stages:
/// 1. `FrameFingerprint` downsamples a `PixelImage` to a compact luminance grid
///    and horizontal band profile in a single tight pass so static frames skip
///    Vision OCR and translation completely.
/// 2. `estimateVerticalScroll(from:to:)` correlates horizontal luminance bands
///    (verified against the 2D grid) to estimate vertical scroll displacement
///    in image pixels.
/// 3. `diff(previous:next:estimatedScrollDy:)` matches OCR blocks across frames
///    using scroll-predicted coordinates, carrying over existing translations
///    to moved positions, reporting off-screen `removedIDs` for immediate
///    cancellation, and isolating newly appeared blocks for translation.
public enum LiveOverlayDiff {
    /// Default grid dimension along each axis (32 x 32 = 1,024 samples).
    public static let defaultGridSize = 32
    /// Default luminance delta (0...255) below which a grid cell counts as
    /// unchanged, absorbing minor anti-aliasing or sub-pixel jitter.
    public static let defaultPixelTolerance: UInt8 = 8
    /// Default minimum fraction of changed grid cells (1.5%) required to
    /// trigger OCR on a new live frame.
    public static let defaultChangeThreshold: Double = 0.015
    /// Minimum fraction of changed grid cells (45%) with no vertical scroll
    /// correlation that indicates an abrupt scene cut (tab/app/page switch).
    public static let defaultSceneCutThreshold: Double = 0.45

    /// Compact luminance fingerprint and horizontal band profile of a captured frame.
    public struct FrameFingerprint: Sendable, Equatable {
        public let imageWidth: Int
        public let imageHeight: Int
        public let gridWidth: Int
        public let gridHeight: Int
        /// Row-major quantized luminance values (0...255).
        public let samples: [UInt8]
        /// Mean luminance per horizontal band (`gridHeight` elements), used for
        /// fast vertical scroll offset estimation.
        public let rowProfile: [UInt8]

        public init(
            imageWidth: Int,
            imageHeight: Int,
            gridWidth: Int,
            gridHeight: Int,
            samples: [UInt8],
            rowProfile: [UInt8] = []
        ) {
            self.imageWidth = imageWidth
            self.imageHeight = imageHeight
            self.gridWidth = gridWidth
            self.gridHeight = gridHeight
            self.samples = samples
            if rowProfile.count == gridHeight || gridHeight == 0 || gridWidth == 0 {
                self.rowProfile = rowProfile
            } else {
                self.rowProfile = LiveOverlayDiff.computeRowProfile(
                    samples: samples,
                    gridWidth: gridWidth,
                    gridHeight: gridHeight
                )
            }
        }
    }

    /// Estimated vertical scroll displacement between two consecutive frames.
    ///
    /// `dyPixels` follows top-left image coordinates: negative when content
    /// shifted upward on screen (user scrolled down), positive when content
    /// shifted downward (user scrolled up).
    public struct VerticalScrollEstimate: Sendable, Equatable {
        public let dyPixels: CGFloat
        public let gridRowShift: Int
        /// Normalized match quality in `0.0...1.0` (higher is more confident).
        public let confidence: Double

        public init(dyPixels: CGFloat, gridRowShift: Int, confidence: Double) {
            self.dyPixels = dyPixels
            self.gridRowShift = gridRowShift
            self.confidence = confidence
        }
    }

    /// Adaptive polling schedule that responds quickly right after scrolling
    /// and backs off progressively while the screen remains static.
    public struct AdaptiveBackoff: Sendable, Equatable {
        /// Debounce delay after a scroll event (380 ms).
        public static let scrollDebounceNanoseconds: UInt64 = 380_000_000
        /// Debounce delay after a drag gesture (450 ms).
        public static let activityDebounceNanoseconds: UInt64 = 450_000_000
        /// Snappier debounce after an application switch so stale overlays clear quickly (250 ms).
        public static let appSwitchDebounceNanoseconds: UInt64 = 250_000_000

        /// Progressive polling intervals by consecutive unchanged frame count:
        /// 420 ms -> 750 ms -> 1.2 s -> 2.0 s.
        public static let pollScheduleNanoseconds: [UInt64] = [
            420_000_000,
            750_000_000,
            1_200_000_000,
            2_000_000_000,
        ]

        public private(set) var unchangedStreak: Int = 0

        public init(unchangedStreak: Int = 0) {
            self.unchangedStreak = max(0, unchangedStreak)
        }

        /// Current polling interval in nanoseconds.
        public var currentIntervalNanoseconds: UInt64 {
            let index = min(unchangedStreak, Self.pollScheduleNanoseconds.count - 1)
            return Self.pollScheduleNanoseconds[index]
        }

        /// Records an unchanged frame, stepping up toward the idle ceiling.
        public mutating func recordUnchanged() {
            unchangedStreak = min(unchangedStreak + 1, Self.pollScheduleNanoseconds.count - 1)
        }

        /// Resets back to the fastest interval after a scroll or frame change.
        public mutating func resetForActivity() {
            unchangedStreak = 0
        }
    }

    /// A previously tracked block from the prior frame.
    public struct TrackedBlock: Sendable, Equatable {
        public let id: Int
        public let text: String
        public let rect: CGRect
        public let translation: String?

        public init(id: Int, text: String, rect: CGRect, translation: String?) {
            self.id = id
            self.text = text
            self.rect = rect
            self.translation = translation
        }
    }

    /// A block in the new frame that matched a block from the previous frame.
    public struct MatchedBlock: Sendable, Equatable {
        /// Index into the `next` OCR block array.
        public let nextIndex: Int
        /// Stable identifier of the matched `TrackedBlock`.
        public let previousID: Int
        /// Translation carried over from the previous frame, if already translated.
        public let translation: String?
        /// Displacement from the previous rect origin to the new rect origin.
        public let delta: CGVector

        public init(nextIndex: Int, previousID: Int, translation: String?, delta: CGVector) {
            self.nextIndex = nextIndex
            self.previousID = previousID
            self.translation = translation
            self.delta = delta
        }

        /// True when the matched block shifted by more than half a unit.
        public var moved: Bool {
            abs(delta.dx) > 0.5 || abs(delta.dy) > 0.5
        }
    }

    /// Result of matching a new frame's OCR blocks against the previous frame.
    public struct DiffResult: Sendable, Equatable {
        /// Blocks matched to previous blocks, ordered by `nextIndex`.
        public let matched: [MatchedBlock]
        /// Indices into `next` for newly appeared blocks.
        public let addedIndexes: [Int]
        /// Stable IDs of previous blocks that are no longer present.
        public let removedIDs: [Int]
        /// Indices into `next` that still need translation (all `addedIndexes`
        /// plus any matched block that did not yet have a translation).
        public let indexesNeedingTranslation: [Int]

        public init(
            matched: [MatchedBlock],
            addedIndexes: [Int],
            removedIDs: [Int],
            indexesNeedingTranslation: [Int]
        ) {
            self.matched = matched
            self.addedIndexes = addedIndexes
            self.removedIDs = removedIDs
            self.indexesNeedingTranslation = indexesNeedingTranslation
        }

        /// Convenience lookup from `nextIndex` to its `MatchedBlock`.
        public var matchedByNextIndex: [Int: MatchedBlock] {
            Dictionary(uniqueKeysWithValues: matched.map { ($0.nextIndex, $0) })
        }
    }

    // MARK: - Frame fingerprinting

    private struct RGBChannelOffsets {
        let r: Int
        let g: Int
        let b: Int
    }

    /// Resolves byte offsets for standard 32bpp 8bpc integer RGB layouts
    /// (BGRA/RGBA/ARGB/ABGR) so `CGDataProvider` memory can be sampled directly
    /// without an intermediate `CGContext` redraw.
    private static func direct32bppChannelOffsets(for cgImage: CGImage) -> RGBChannelOffsets? {
        guard cgImage.bitsPerPixel == 32,
              cgImage.bitsPerComponent == 8,
              !cgImage.bitmapInfo.contains(.floatComponents) else {
            return nil
        }
        if let space = cgImage.colorSpace, space.model != .rgb {
            return nil
        }
        let byteOrder = cgImage.bitmapInfo.intersection(.byteOrderMask)
        let alpha = cgImage.alphaInfo
        switch (byteOrder, alpha) {
        case (.byteOrder32Little, .premultipliedFirst),
             (.byteOrder32Little, .first),
             (.byteOrder32Little, .noneSkipFirst):
            // Memory layout: B, G, R, A (macOS ScreenCaptureKit / native BGRA).
            return RGBChannelOffsets(r: 2, g: 1, b: 0)
        case (.byteOrder32Little, .premultipliedLast),
             (.byteOrder32Little, .last),
             (.byteOrder32Little, .noneSkipLast):
            // Memory layout: A, B, G, R.
            return RGBChannelOffsets(r: 3, g: 2, b: 1)
        case (.byteOrder32Big, .premultipliedLast),
             (.byteOrder32Big, .last),
             (.byteOrder32Big, .noneSkipLast),
             (.byteOrderDefault, .premultipliedLast),
             (.byteOrderDefault, .last),
             (.byteOrderDefault, .noneSkipLast):
            // Memory layout: R, G, B, A.
            return RGBChannelOffsets(r: 0, g: 1, b: 2)
        case (.byteOrder32Big, .premultipliedFirst),
             (.byteOrder32Big, .first),
             (.byteOrder32Big, .noneSkipFirst),
             (.byteOrderDefault, .premultipliedFirst),
             (.byteOrderDefault, .first),
             (.byteOrderDefault, .noneSkipFirst):
            // Memory layout: A, R, G, B.
            return RGBChannelOffsets(r: 1, g: 2, b: 3)
        default:
            return nil
        }
    }

    /// Computes a lightweight luminance grid fingerprint directly from a
    /// `CGImage`.
    ///
    /// For standard 32bpp BGRA/RGBA images (such as ScreenCaptureKit frames),
    /// samples the data from `CGDataProvider` without an intermediate `CGContext`
    /// redraw. The provider may copy its bytes. Non-standard formats fall back
    /// to RGBA8 decoding via `PixelImage`.
    public static func fingerprint(
        of cgImage: CGImage,
        gridWidth: Int = defaultGridSize,
        gridHeight: Int = defaultGridSize
    ) -> FrameFingerprint {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, gridWidth > 0, gridHeight > 0 else {
            return FrameFingerprint(
                imageWidth: width,
                imageHeight: height,
                gridWidth: 0,
                gridHeight: 0,
                samples: [],
                rowProfile: []
            )
        }

        let bytesPerRow = cgImage.bytesPerRow
        if let offsets = direct32bppChannelOffsets(for: cgImage),
           width <= bytesPerRow / 4,
           let cfData = cgImage.dataProvider?.data,
           let basePtr = CFDataGetBytePtr(cfData) {
            let length = CFDataGetLength(cfData)
            // The final row need not include trailing padding. Avoid overflow
            // when checking the extent before using unchecked pointer offsets.
            if length >= width * 4, height - 1 <= (length - width * 4) / bytesPerRow {
                return withExtendedLifetime(cfData) {
                    sampleLuminanceGrid(
                        base: basePtr,
                        width: width,
                        height: height,
                        bytesPerRow: bytesPerRow,
                        offsets: offsets,
                        gridWidth: gridWidth,
                        gridHeight: gridHeight
                    )
                }
            }
        }

        return fingerprintFallback(of: cgImage, gridWidth: gridWidth, gridHeight: gridHeight)
    }

    /// Safe fallback path that normalizes non-standard `CGImage` pixel formats
    /// into RGBA8 before running the SIMD luminance sampler.
    internal static func fingerprintFallback(
        of cgImage: CGImage,
        gridWidth: Int = defaultGridSize,
        gridHeight: Int = defaultGridSize
    ) -> FrameFingerprint {
        guard let pixels = PixelImage(cgImage: cgImage) else {
            return FrameFingerprint(
                imageWidth: cgImage.width,
                imageHeight: cgImage.height,
                gridWidth: 0,
                gridHeight: 0,
                samples: [],
                rowProfile: []
            )
        }
        return fingerprint(of: pixels, gridWidth: gridWidth, gridHeight: gridHeight)
    }

    /// Computes a lightweight luminance grid fingerprint and horizontal band
    /// profile for `image` in a single SIMD-accelerated pass.
    public static func fingerprint(
        of image: PixelImage,
        gridWidth: Int = defaultGridSize,
        gridHeight: Int = defaultGridSize
    ) -> FrameFingerprint {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, gridWidth > 0, gridHeight > 0 else {
            return FrameFingerprint(
                imageWidth: width,
                imageHeight: height,
                gridWidth: 0,
                gridHeight: 0,
                samples: [],
                rowProfile: []
            )
        }

        guard width <= image.pixels.count / 4 / height else {
            return FrameFingerprint(
                imageWidth: width,
                imageHeight: height,
                gridWidth: 0,
                gridHeight: 0,
                samples: [],
                rowProfile: []
            )
        }

        return image.pixels.withUnsafeBufferPointer { pixelBuffer in
            guard let base = pixelBuffer.baseAddress else {
                return FrameFingerprint(
                    imageWidth: width,
                    imageHeight: height,
                    gridWidth: 0,
                    gridHeight: 0,
                    samples: [],
                    rowProfile: []
                )
            }
            return sampleLuminanceGrid(
                base: base,
                width: width,
                height: height,
                bytesPerRow: width &* 4,
                offsets: RGBChannelOffsets(r: 0, g: 1, b: 2),
                gridWidth: gridWidth,
                gridHeight: gridHeight
            )
        }
    }

    /// Samples a `gridWidth x gridHeight` BT.709 fixed-point luminance grid
    /// (`(54*R + 183*G + 19*B) >> 8`) and horizontal mean profile using
    /// 16-wide `SIMD16<UInt16>` NEON vector arithmetic.
    private static func sampleLuminanceGrid(
        base: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        offsets: RGBChannelOffsets,
        gridWidth: Int,
        gridHeight: Int
    ) -> FrameFingerprint {
        let cols = min(gridWidth, width)
        let rows = min(gridHeight, height)
        let totalSamples = cols &* rows
        let twoCols = cols &* 2
        let twoRows = rows &* 2

        let colByteOffsets = Array<Int>(unsafeUninitializedCapacity: cols) { buffer, initializedCount in
            for col in 0..<cols {
                let x = min(width - 1, ((col &* 2 &+ 1) &* width) / twoCols)
                buffer[col] = x &* 4
            }
            initializedCount = cols
        }

        let rOff = offsets.r
        let gOff = offsets.g
        let bOff = offsets.b
        let coeffR = SIMD16<UInt16>(repeating: 54)
        let coeffG = SIMD16<UInt16>(repeating: 183)
        let coeffB = SIMD16<UInt16>(repeating: 19)

        var rowProfile = [UInt8](repeating: 0, count: rows)
        let samples = Array<UInt8>(unsafeUninitializedCapacity: totalSamples) { outSamples, initializedCount in
            colByteOffsets.withUnsafeBufferPointer { colBuffer in
                guard let colOffsets = colBuffer.baseAddress else {
                    initializedCount = 0
                    return
                }
                var writeIndex = 0
                let simdCols = cols & ~15
                for row in 0..<rows {
                    let y = min(height - 1, ((row &* 2 &+ 1) &* height) / twoRows)
                    let rowBase = base.advanced(by: y &* bytesPerRow)
                    var rowSum = 0

                    // 16-wide NEON vector loop (2 iterations per row for default 32-col grid).
                    // Max lane sum is 255 * (54 + 183 + 19) = 65,280 <= UInt16.max (no overflow).
                    var col = 0
                    while col < simdCols {
                        var rVec = SIMD16<UInt16>()
                        var gVec = SIMD16<UInt16>()
                        var bVec = SIMD16<UInt16>()
                        for lane in 0..<16 {
                            let pixelPtr = rowBase.advanced(by: colOffsets[col &+ lane])
                            rVec[lane] = UInt16(pixelPtr[rOff])
                            gVec[lane] = UInt16(pixelPtr[gOff])
                            bVec[lane] = UInt16(pixelPtr[bOff])
                        }
                        let lumaVec = (rVec &* coeffR &+ gVec &* coeffG &+ bVec &* coeffB) &>> 8
                        rowSum &+= Int(lumaVec.wrappedSum())
                        for lane in 0..<16 {
                            outSamples[writeIndex &+ lane] = UInt8(truncatingIfNeeded: lumaVec[lane])
                        }
                        writeIndex &+= 16
                        col &+= 16
                    }

                    // Scalar tail for grids whose width is not a multiple of 16.
                    while col < cols {
                        let pixelPtr = rowBase.advanced(by: colOffsets[col])
                        let r = Int(pixelPtr[rOff])
                        let g = Int(pixelPtr[gOff])
                        let b = Int(pixelPtr[bOff])
                        let luma = (54 &* r &+ 183 &* g &+ 19 &* b) >> 8
                        outSamples[writeIndex] = UInt8(truncatingIfNeeded: luma)
                        rowSum &+= luma
                        writeIndex &+= 1
                        col &+= 1
                    }
                    rowProfile[row] = UInt8(truncatingIfNeeded: rowSum / cols)
                }
                initializedCount = writeIndex
            }
        }

        return FrameFingerprint(
            imageWidth: width,
            imageHeight: height,
            gridWidth: cols,
            gridHeight: rows,
            samples: samples,
            rowProfile: rowProfile
        )
    }

    @inline(__always)
    private static func loadSIMD16(_ ptr: UnsafePointer<UInt8>) -> SIMD16<UInt8> {
        var vector = SIMD16<UInt8>()
        withUnsafeMutableBytes(of: &vector) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: ptr, count: 16))
        }
        return vector
    }

    private static func computeRowProfile(samples: [UInt8], gridWidth: Int, gridHeight: Int) -> [UInt8] {
        guard gridWidth > 0, gridHeight > 0,
              gridWidth <= samples.count / gridHeight,
              samples.count == gridWidth * gridHeight else { return [] }
        return Array<UInt8>(unsafeUninitializedCapacity: gridHeight) { buffer, initializedCount in
            for row in 0..<gridHeight {
                let start = row * gridWidth
                var sum = 0
                for col in 0..<gridWidth {
                    sum &+= Int(samples[start + col])
                }
                buffer[row] = UInt8(truncatingIfNeeded: sum / gridWidth)
            }
            initializedCount = gridHeight
        }
    }

    /// Fraction of sampled grid cells (0.0...1.0) whose luminance changed by
    /// more than `pixelTolerance`.
    public static func differenceRatio(
        between previous: FrameFingerprint,
        and current: FrameFingerprint,
        pixelTolerance: UInt8 = defaultPixelTolerance
    ) -> Double {
        guard previous.imageWidth == current.imageWidth,
              previous.imageHeight == current.imageHeight,
              previous.gridWidth == current.gridWidth,
              previous.gridHeight == current.gridHeight,
              previous.samples.count == current.samples.count else {
            return 1.0
        }
        let count = previous.samples.count
        guard count > 0 else { return 0.0 }

        let tolVec = SIMD16<UInt8>(repeating: pixelTolerance)
        let zeroVec = SIMD16<UInt8>(repeating: 0)
        let tolerance = Int(pixelTolerance)
        var changed = 0
        previous.samples.withUnsafeBufferPointer { prevBuf in
            current.samples.withUnsafeBufferPointer { currBuf in
                guard let p = prevBuf.baseAddress, let c = currBuf.baseAddress else { return }
                var index = 0
                let simdEnd = count & ~15
                while index < simdEnd {
                    let pVec = loadSIMD16(p.advanced(by: index))
                    let cVec = loadSIMD16(c.advanced(by: index))
                    let absDiff = pointwiseMax(pVec, cVec) &- pointwiseMin(pVec, cVec)
                    let mask = absDiff .> tolVec
                    let laneFlags = zeroVec.replacing(with: 1, where: mask)
                    changed &+= Int(laneFlags.wrappedSum())
                    index &+= 16
                }
                while index < count {
                    let delta = Int(p[index]) - Int(c[index])
                    if delta > tolerance || delta < -tolerance {
                        changed &+= 1
                    }
                    index &+= 1
                }
            }
        }
        return Double(changed) / Double(count)
    }

    /// Returns true when `current` differs enough from `previous` to warrant
    /// running OCR and block diffing.
    public static func hasMeaningfulChange(
        from previous: FrameFingerprint?,
        to current: FrameFingerprint,
        threshold: Double = defaultChangeThreshold,
        pixelTolerance: UInt8 = defaultPixelTolerance
    ) -> Bool {
        guard let previous else { return true }
        return differenceRatio(between: previous, and: current, pixelTolerance: pixelTolerance) >= threshold
    }

    /// Returns true when the frame changed abruptly without vertical scroll
    /// correlation (e.g. tab switch, page navigation, or app switch), allowing
    /// the controller to clear stale translations before Vision OCR finishes.
    public static func isSceneCut(
        from previous: FrameFingerprint?,
        to current: FrameFingerprint,
        scrollEstimate: VerticalScrollEstimate?,
        threshold: Double = defaultSceneCutThreshold,
        pixelTolerance: UInt8 = defaultPixelTolerance
    ) -> Bool {
        guard let previous, scrollEstimate == nil else { return false }
        return differenceRatio(between: previous, and: current, pixelTolerance: pixelTolerance) >= threshold
    }

    // MARK: - Vertical scroll estimation

    /// Estimates vertical scroll displacement (`dyPixels`) between two frames
    /// by correlating their horizontal luminance profiles and verifying the top
    /// shift candidates against the 2D luminance grid.
    ///
    /// Returns `nil` when frames differ in dimensions, have insufficient
    /// vertical contrast (e.g. solid background), or show no clear vertical shift.
    public static func estimateVerticalScroll(
        from previous: FrameFingerprint,
        to current: FrameFingerprint
    ) -> VerticalScrollEstimate? {
        let rows = previous.gridHeight
        let cols = previous.gridWidth
        guard rows >= 6,
              cols > 0,
              previous.imageWidth == current.imageWidth,
              previous.imageHeight == current.imageHeight,
              previous.gridWidth == current.gridWidth,
              previous.gridHeight == current.gridHeight,
              previous.rowProfile.count == rows,
              current.rowProfile.count == rows,
              cols <= previous.samples.count / rows,
              previous.samples.count == rows * cols,
              current.samples.count == rows * cols else {
            return nil
        }

        // Guard against flat/uniform frames where any shift would score near zero.
        guard hasVerticalStructure(previous.rowProfile),
              hasVerticalStructure(current.rowProfile) else {
            return nil
        }

        let minOverlapRows = max(4, rows / 4)
        let maxShift = rows - minOverlapRows
        guard maxShift >= 1 else { return nil }

        let zero2DMAD = gridRowShiftMAD(previous: previous, current: current, shift: 0)

        // Stage 1: Track top 4 candidate shifts in stack scalars (zero heap allocations).
        var c0Shift = 0, c1Shift = 0, c2Shift = 0, c3Shift = 0
        var c0MAD = Double.greatestFiniteMagnitude
        var c1MAD = Double.greatestFiniteMagnitude
        var c2MAD = Double.greatestFiniteMagnitude
        var c3MAD = Double.greatestFiniteMagnitude

        for shift in -maxShift...maxShift where shift != 0 {
            let mad = profileShiftMAD(previous.rowProfile, current.rowProfile, shift: shift)
            if mad < c0MAD {
                c3MAD = c2MAD; c3Shift = c2Shift
                c2MAD = c1MAD; c2Shift = c1Shift
                c1MAD = c0MAD; c1Shift = c0Shift
                c0MAD = mad; c0Shift = shift
            } else if mad < c1MAD {
                c3MAD = c2MAD; c3Shift = c2Shift
                c2MAD = c1MAD; c2Shift = c1Shift
                c1MAD = mad; c1Shift = shift
            } else if mad < c2MAD {
                c3MAD = c2MAD; c3Shift = c2Shift
                c2MAD = mad; c2Shift = shift
            } else if mad < c3MAD {
                c3MAD = mad; c3Shift = shift
            }
        }

        // Stage 2: Verify the top 1D candidates against the full 2D luminance grid.
        var bestShift = 0
        var best2DMAD = Double.greatestFiniteMagnitude
        let topShifts = (c0Shift, c1Shift, c2Shift, c3Shift)
        for candidateShift in [topShifts.0, topShifts.1, topShifts.2, topShifts.3] where candidateShift != 0 {
            let mad2D = gridRowShiftMAD(previous: previous, current: current, shift: candidateShift)
            if mad2D < best2DMAD {
                best2DMAD = mad2D
                bestShift = candidateShift
            }
        }

        // Require a clear improvement over the unshifted alignment and low residual error.
        guard bestShift != 0,
              zero2DMAD > 2.0,
              best2DMAD < zero2DMAD * 0.72,
              best2DMAD <= 18.0 else {
            return nil
        }

        let confidence = min(1.0, max(0.0, 1.0 - (best2DMAD / max(zero2DMAD, 1.0))))
        let pixelsPerGridRow = CGFloat(current.imageHeight) / CGFloat(rows)
        let dyPixels = CGFloat(bestShift) * pixelsPerGridRow
        return VerticalScrollEstimate(
            dyPixels: dyPixels,
            gridRowShift: bestShift,
            confidence: confidence
        )
    }

    private static func hasVerticalStructure(_ profile: [UInt8]) -> Bool {
        let count = profile.count
        guard count > 0 else { return false }
        var minVal: UInt8 = 255
        var maxVal: UInt8 = 0
        profile.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            var index = 0
            let simdEnd = count & ~15
            if simdEnd > 0 {
                var minVec = SIMD16<UInt8>(repeating: 255)
                var maxVec = SIMD16<UInt8>(repeating: 0)
                while index < simdEnd {
                    let v = loadSIMD16(ptr.advanced(by: index))
                    minVec = pointwiseMin(minVec, v)
                    maxVec = pointwiseMax(maxVec, v)
                    index &+= 16
                }
                minVal = minVec.min()
                maxVal = maxVec.max()
            }
            while index < count {
                let value = ptr[index]
                if value < minVal { minVal = value }
                if value > maxVal { maxVal = value }
                index &+= 1
            }
        }
        return Int(maxVal) - Int(minVal) >= 12
    }

    /// Branchless ARM64 NEON `SIMD16<UInt8>` -> `SIMD16<UInt16>` mean absolute
    /// difference over two contiguous byte ranges.
    private static func simdMeanAbsoluteDifference(
        prev: UnsafePointer<UInt8>,
        curr: UnsafePointer<UInt8>,
        count: Int
    ) -> Double {
        guard count > 0 else { return Double.greatestFiniteMagnitude }
        var totalSum = 0
        var index = 0
        let simdEnd = count & ~15
        // Flush `SIMD16<UInt16>` accumulator every 255 chunks (255 * 255 = 65,025 <= UInt16.max).
        while index < simdEnd {
            let batchEnd = min(simdEnd, index &+ 255 &* 16)
            var acc = SIMD16<UInt16>(repeating: 0)
            while index < batchEnd {
                let pVec = loadSIMD16(prev.advanced(by: index))
                let cVec = loadSIMD16(curr.advanced(by: index))
                let absDiff = pointwiseMax(pVec, cVec) &- pointwiseMin(pVec, cVec)
                acc &+= SIMD16<UInt16>(truncatingIfNeeded: absDiff)
                index &+= 16
            }
            for lane in 0..<16 {
                totalSum &+= Int(acc[lane])
            }
        }
        while index < count {
            let delta = Int(prev[index]) - Int(curr[index])
            totalSum &+= delta >= 0 ? delta : -delta
            index &+= 1
        }
        return Double(totalSum) / Double(count)
    }

    private static func profileShiftMAD(_ previous: [UInt8], _ current: [UInt8], shift: Int) -> Double {
        let rows = previous.count
        let startPrev = max(0, -shift)
        let endPrev = min(rows, rows - shift)
        let overlap = endPrev - startPrev
        guard overlap > 0 else { return Double.greatestFiniteMagnitude }

        return previous.withUnsafeBufferPointer { prevBuf in
            current.withUnsafeBufferPointer { currBuf in
                guard let p = prevBuf.baseAddress, let c = currBuf.baseAddress else {
                    return Double.greatestFiniteMagnitude
                }
                return simdMeanAbsoluteDifference(
                    prev: p.advanced(by: startPrev),
                    curr: c.advanced(by: startPrev &+ shift),
                    count: overlap
                )
            }
        }
    }

    private static func gridRowShiftMAD(
        previous: FrameFingerprint,
        current: FrameFingerprint,
        shift: Int
    ) -> Double {
        let rows = previous.gridHeight
        let cols = previous.gridWidth
        let startPrev = max(0, -shift)
        let endPrev = min(rows, rows - shift)
        let overlapRows = endPrev - startPrev
        guard overlapRows > 0 else { return Double.greatestFiniteMagnitude }

        let totalCells = overlapRows &* cols
        return previous.samples.withUnsafeBufferPointer { prevBuf in
            current.samples.withUnsafeBufferPointer { currBuf in
                guard let p = prevBuf.baseAddress, let c = currBuf.baseAddress else {
                    return Double.greatestFiniteMagnitude
                }
                return simdMeanAbsoluteDifference(
                    prev: p.advanced(by: startPrev &* cols),
                    curr: c.advanced(by: (startPrev &+ shift) &* cols),
                    count: totalCells
                )
            }
        }
    }

    // MARK: - Block differential matching

    /// Normalizes block text for cross-frame matching by trimming outer
    /// whitespace and collapsing internal whitespace runs.
    public static func normalizeText(_ text: String) -> String {
        text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Matches `next` OCR blocks against `previous` tracked blocks.
    ///
    /// Blocks with identical normalized text are paired greedily by shortest
    /// distance between `previous` scroll-predicted center (`midY + estimatedScrollDy`)
    /// and `next` center, preferring already-translated previous blocks when
    /// distances tie. Unmatched previous blocks are reported in `removedIDs`,
    /// and unmatched new blocks are reported in `addedIndexes`.
    public static func diff(
        previous: [TrackedBlock],
        next: [OCRBlock],
        estimatedScrollDy: CGFloat = 0
    ) -> DiffResult {
        guard !next.isEmpty else {
            return DiffResult(
                matched: [],
                addedIndexes: [],
                removedIDs: previous.map(\.id),
                indexesNeedingTranslation: []
            )
        }
        guard !previous.isEmpty else {
            let allIndexes = Array(next.indices)
            return DiffResult(
                matched: [],
                addedIndexes: allIndexes,
                removedIDs: [],
                indexesNeedingTranslation: allIndexes
            )
        }

        var previousByText: [String: [Int]] = [:]
        previousByText.reserveCapacity(previous.count)
        for (index, block) in previous.enumerated() {
            let key = normalizeText(block.text)
            guard !key.isEmpty else { continue }
            previousByText[key, default: []].append(index)
        }

        var nextByText: [String: [Int]] = [:]
        nextByText.reserveCapacity(next.count)
        for (index, block) in next.enumerated() {
            let key = normalizeText(block.text)
            guard !key.isEmpty else { continue }
            nextByText[key, default: []].append(index)
        }

        struct CandidatePair {
            let prevIndex: Int
            let nextIndex: Int
            let distance: CGFloat
            let hasTranslation: Bool
        }

        // Store the pairing by dense frame index, then emit results in reading
        // order without sorting or building a second lookup dictionary.
        var usedPrevious = [Bool](repeating: false, count: previous.count)
        var previousIndexByNext = [Int?](repeating: nil, count: next.count)

        for (key, nextIndexes) in nextByText {
            guard let prevIndexes = previousByText[key], !prevIndexes.isEmpty else { continue }

            // Only duplicate labels need geometric scoring.
            if prevIndexes.count == 1, nextIndexes.count == 1 {
                usedPrevious[prevIndexes[0]] = true
                previousIndexByNext[nextIndexes[0]] = prevIndexes[0]
                continue
            }

            var pairs: [CandidatePair] = []
            pairs.reserveCapacity(prevIndexes.count * nextIndexes.count)
            for prevIndex in prevIndexes {
                let prev = previous[prevIndex]
                let predictedCenter = CGPoint(
                    x: prev.rect.midX,
                    y: prev.rect.midY + estimatedScrollDy
                )
                let hasTranslation = !(prev.translation ?? "").isEmpty
                for nextIndex in nextIndexes {
                    let nextRect = next[nextIndex].rect
                    let nextCenter = CGPoint(x: nextRect.midX, y: nextRect.midY)
                    let distance = hypot(nextCenter.x - predictedCenter.x, nextCenter.y - predictedCenter.y)
                    pairs.append(CandidatePair(
                        prevIndex: prevIndex,
                        nextIndex: nextIndex,
                        distance: distance,
                        hasTranslation: hasTranslation
                    ))
                }
            }

            pairs.sort { lhs, rhs in
                // A pairwise epsilon is not transitive and violates sort's ordering contract.
                if lhs.distance != rhs.distance {
                    return lhs.distance < rhs.distance
                }
                if lhs.hasTranslation != rhs.hasTranslation {
                    return lhs.hasTranslation
                }
                if lhs.prevIndex != rhs.prevIndex {
                    return lhs.prevIndex < rhs.prevIndex
                }
                return lhs.nextIndex < rhs.nextIndex
            }

            for pair in pairs {
                guard !usedPrevious[pair.prevIndex], previousIndexByNext[pair.nextIndex] == nil else { continue }
                usedPrevious[pair.prevIndex] = true
                previousIndexByNext[pair.nextIndex] = pair.prevIndex
            }
        }

        var matchedBlocks: [MatchedBlock] = []
        matchedBlocks.reserveCapacity(min(previous.count, next.count))
        var addedIndexes: [Int] = []
        var indexesNeedingTranslation: [Int] = []

        for index in next.indices {
            guard let prevIndex = previousIndexByNext[index] else {
                addedIndexes.append(index)
                indexesNeedingTranslation.append(index)
                continue
            }
            let prev = previous[prevIndex]
            let rect = next[index].rect
            matchedBlocks.append(MatchedBlock(
                nextIndex: index,
                previousID: prev.id,
                translation: prev.translation,
                delta: CGVector(dx: rect.minX - prev.rect.minX, dy: rect.minY - prev.rect.minY)
            ))
            if (prev.translation ?? "").isEmpty {
                indexesNeedingTranslation.append(index)
            }
        }

        let removedIDs = previous.enumerated().compactMap { index, block in
            usedPrevious[index] ? nil : block.id
        }

        return DiffResult(
            matched: matchedBlocks,
            addedIndexes: addedIndexes,
            removedIDs: removedIDs,
            indexesNeedingTranslation: indexesNeedingTranslation
        )
    }

    // MARK: - Partial-region scroll OCR planning

    /// Describes the newly exposed horizontal band to OCR on a high-confidence
    /// vertical scroll, so unchanged regions can reuse shifted prior blocks.
    public struct ScrollStripPlan: Sendable, Equatable {
        /// Pixel rectangle (top-left origin) to crop and pass to Vision OCR.
        public let ocrRegion: CGRect
        /// Estimated vertical scroll displacement in pixels (`dyPixels`).
        public let dyPixels: CGFloat

        public init(ocrRegion: CGRect, dyPixels: CGFloat) {
            self.ocrRegion = ocrRegion
            self.dyPixels = dyPixels
        }

        /// True when a shifted prior block rectangle remains inside the image
        /// and does not intersect `ocrRegion` (so it can be carried over
        /// without risking overlap or split lines near the strip boundary).
        public func canRetain(shiftedRect: CGRect, in imageSize: CGSize) -> Bool {
            let bounds = CGRect(origin: .zero, size: imageSize)
            guard bounds.contains(shiftedRect) else { return false }
            return !shiftedRect.intersects(ocrRegion)
        }
    }

    /// Computes a partial-OCR strip plan for a confident vertical scroll.
    /// Returns `nil` when confidence is too low or the displacement is too
    /// small/large (in which case the caller falls back to full-frame OCR).
    public static func scrollStripPlan(
        imageSize: CGSize,
        estimate: VerticalScrollEstimate,
        marginPixels: CGFloat = 64,
        minimumConfidence: Double = 0.72
    ) -> ScrollStripPlan? {
        guard imageSize.width >= 32, imageSize.height >= 64 else { return nil }
        guard estimate.confidence >= minimumConfidence else { return nil }
        let absDy = abs(estimate.dyPixels)
        guard absDy >= imageSize.height * 0.04, absDy <= imageSize.height * 0.65 else { return nil }

        let margin = max(0, marginPixels)
        let stripHeight = min(imageSize.height, (absDy + margin).rounded(.up))
        // If the strip covers almost the entire frame, full OCR is cleaner.
        guard stripHeight < imageSize.height * 0.80 else { return nil }

        let region: CGRect
        if estimate.dyPixels < 0 {
            // Content moved upward (user scrolled down): new text enters at the bottom.
            let minY = max(0, (imageSize.height - stripHeight).rounded(.down))
            region = CGRect(x: 0, y: minY, width: imageSize.width, height: imageSize.height - minY)
        } else {
            // Content moved downward (user scrolled up): new text enters at the top.
            region = CGRect(x: 0, y: 0, width: imageSize.width, height: stripHeight)
        }
        return ScrollStripPlan(ocrRegion: region, dyPixels: estimate.dyPixels)
    }
}
