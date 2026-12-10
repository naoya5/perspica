import CoreGraphics
import Foundation

/// Lightweight frame-change detection and block-level differential matching for
/// scroll-following live screen translation.
///
/// The pipeline runs in two stages:
/// 1. `FrameFingerprint` downsamples a `PixelImage` to a compact luminance grid
///    so static frames skip Vision OCR and translation completely.
/// 2. `diff(previous:next:)` matches OCR blocks across consecutive frames by
///    normalized text and spatial proximity, carrying over existing
///    translations to moved coordinates, dropping blocks that scrolled off
///    screen, and isolating newly appeared blocks for translation.
public enum LiveOverlayDiff {
    /// Default grid dimension along each axis (32 x 32 = 1,024 samples).
    public static let defaultGridSize = 32
    /// Default luminance delta (0...255) below which a grid cell counts as
    /// unchanged, absorbing minor anti-aliasing or sub-pixel jitter.
    public static let defaultPixelTolerance: UInt8 = 8
    /// Default minimum fraction of changed grid cells (1.5%) required to
    /// trigger OCR on a new live frame.
    public static let defaultChangeThreshold: Double = 0.015

    /// Compact luminance fingerprint of a captured frame.
    public struct FrameFingerprint: Sendable, Equatable {
        public let imageWidth: Int
        public let imageHeight: Int
        public let gridWidth: Int
        public let gridHeight: Int
        /// Row-major quantized luminance values (0...255).
        public let samples: [UInt8]

        public init(
            imageWidth: Int,
            imageHeight: Int,
            gridWidth: Int,
            gridHeight: Int,
            samples: [UInt8]
        ) {
            self.imageWidth = imageWidth
            self.imageHeight = imageHeight
            self.gridWidth = gridWidth
            self.gridHeight = gridHeight
            self.samples = samples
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

    /// Computes a lightweight luminance grid fingerprint for `image`.
    public static func fingerprint(
        of image: PixelImage,
        gridWidth: Int = defaultGridSize,
        gridHeight: Int = defaultGridSize
    ) -> FrameFingerprint {
        guard image.width > 0, image.height > 0, gridWidth > 0, gridHeight > 0 else {
            return FrameFingerprint(
                imageWidth: image.width,
                imageHeight: image.height,
                gridWidth: 0,
                gridHeight: 0,
                samples: []
            )
        }

        let cols = min(gridWidth, image.width)
        let rows = min(gridHeight, image.height)
        var samples: [UInt8] = []
        samples.reserveCapacity(cols * rows)

        let bytes = image.pixels
        let pixelCount = image.width * image.height
        guard bytes.count >= pixelCount * 4 else {
            return FrameFingerprint(
                imageWidth: image.width,
                imageHeight: image.height,
                gridWidth: 0,
                gridHeight: 0,
                samples: []
            )
        }

        for row in 0..<rows {
            // Sample at the center of each grid cell so edges and borders stay stable.
            let y = min(image.height - 1, ((row * 2 + 1) * image.height) / (rows * 2))
            let rowOffset = y * image.width
            for col in 0..<cols {
                let x = min(image.width - 1, ((col * 2 + 1) * image.width) / (cols * 2))
                let offset = (rowOffset + x) * 4
                let r = Int(bytes[offset])
                let g = Int(bytes[offset + 1])
                let b = Int(bytes[offset + 2])
                // Rec. 601 integer luminance approximation (77 + 150 + 29 = 256).
                let luma = (77 * r + 150 * g + 29 * b) >> 8
                samples.append(UInt8(clamping: luma))
            }
        }

        return FrameFingerprint(
            imageWidth: image.width,
            imageHeight: image.height,
            gridWidth: cols,
            gridHeight: rows,
            samples: samples
        )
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
        guard !previous.samples.isEmpty else { return 0.0 }

        let tolerance = Int(pixelTolerance)
        var changed = 0
        for index in previous.samples.indices {
            let delta = abs(Int(previous.samples[index]) - Int(current.samples[index]))
            if delta > tolerance {
                changed += 1
            }
        }
        return Double(changed) / Double(previous.samples.count)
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

    // MARK: - Block differential matching

    /// Normalizes block text for cross-frame matching by trimming outer
    /// whitespace and collapsing internal whitespace runs.
    public static func normalizeText(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Matches `next` OCR blocks against `previous` tracked blocks.
    ///
    /// Blocks with identical normalized text are paired greedily by shortest
    /// center-to-center distance, preferring already-translated previous blocks
    /// when distances tie. Unmatched previous blocks are reported in
    /// `removedIDs`, and unmatched new blocks are reported in `addedIndexes`.
    public static func diff(
        previous: [TrackedBlock],
        next: [OCRBlock]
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

        var matchedPrevIndexes = Set<Int>()
        var matchedNextIndexes = Set<Int>()
        var matchedBlocks: [MatchedBlock] = []
        matchedBlocks.reserveCapacity(min(previous.count, next.count))

        for (key, nextIndexes) in nextByText {
            guard let prevIndexes = previousByText[key], !prevIndexes.isEmpty else { continue }

            var pairs: [CandidatePair] = []
            pairs.reserveCapacity(prevIndexes.count * nextIndexes.count)
            for prevIndex in prevIndexes {
                let prev = previous[prevIndex]
                let prevCenter = CGPoint(x: prev.rect.midX, y: prev.rect.midY)
                let hasTranslation = !(prev.translation ?? "").isEmpty
                for nextIndex in nextIndexes {
                    let nextRect = next[nextIndex].rect
                    let nextCenter = CGPoint(x: nextRect.midX, y: nextRect.midY)
                    let distance = hypot(nextCenter.x - prevCenter.x, nextCenter.y - prevCenter.y)
                    pairs.append(CandidatePair(
                        prevIndex: prevIndex,
                        nextIndex: nextIndex,
                        distance: distance,
                        hasTranslation: hasTranslation
                    ))
                }
            }

            pairs.sort { lhs, rhs in
                if abs(lhs.distance - rhs.distance) > 0.5 {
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
                guard !matchedPrevIndexes.contains(pair.prevIndex),
                      !matchedNextIndexes.contains(pair.nextIndex) else { continue }
                matchedPrevIndexes.insert(pair.prevIndex)
                matchedNextIndexes.insert(pair.nextIndex)
                let prev = previous[pair.prevIndex]
                let nextRect = next[pair.nextIndex].rect
                let delta = CGVector(
                    dx: nextRect.minX - prev.rect.minX,
                    dy: nextRect.minY - prev.rect.minY
                )
                matchedBlocks.append(MatchedBlock(
                    nextIndex: pair.nextIndex,
                    previousID: prev.id,
                    translation: prev.translation,
                    delta: delta
                ))
            }
        }

        matchedBlocks.sort { $0.nextIndex < $1.nextIndex }

        var addedIndexes: [Int] = []
        var indexesNeedingTranslation: [Int] = []
        let matchedMap = Dictionary(uniqueKeysWithValues: matchedBlocks.map { ($0.nextIndex, $0) })

        for index in next.indices {
            if let match = matchedMap[index] {
                if (match.translation ?? "").isEmpty {
                    indexesNeedingTranslation.append(index)
                }
            } else {
                addedIndexes.append(index)
                indexesNeedingTranslation.append(index)
            }
        }

        let removedIDs = previous.enumerated().compactMap { index, block in
            matchedPrevIndexes.contains(index) ? nil : block.id
        }

        return DiffResult(
            matched: matchedBlocks,
            addedIndexes: addedIndexes,
            removedIDs: removedIDs,
            indexesNeedingTranslation: indexesNeedingTranslation
        )
    }
}
