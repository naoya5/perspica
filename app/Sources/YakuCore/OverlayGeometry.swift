import CoreGraphics
import Foundation

/// Shared geometry for coordinate conversion, backing layout, collision
/// avoidance, and the AppKit event mask.
public enum OverlayGeometry {
    /// Live controls sit below the screen's unsafe top edge in AppKit points.
    /// The view and the event mask both use this same rectangle.
    package static func liveBadgeRect(windowSize: CGSize, safeTopInset: CGFloat) -> CGRect {
        let size = CGSize(width: 368, height: 36)
        return CGRect(
            x: (windowSize.width - size.width) / 2,
            y: windowSize.height - max(0, safeTopInset) - 16 - size.height,
            width: size.width,
            height: size.height
        )
    }

    /// Converts a CoreGraphics global rect (top-left of primary display, y down)
    /// into an AppKit global rect (bottom-left of primary display, y up).
    public static func appKitRect(fromCG rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Converts an AppKit global rect into a CoreGraphics global rect.
    public static func cgRect(fromAppKit rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Converts an AppKit global point into a CoreGraphics / Accessibility point.
    public static func cgPoint(fromAppKit point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// Picks the display index that best owns `appKitRect`: the display with the
    /// largest intersection area, falling back to the display containing the
    /// rect's center.
    public static func selectDisplayIndex(forAppKitRect rect: CGRect, screens: [CGRect]) -> Int? {
        guard !screens.isEmpty else { return nil }
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, screen) in screens.enumerated() {
            let overlap = screen.intersection(rect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        if let bestIndex { return bestIndex }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return screens.firstIndex { $0.contains(center) }
    }

    /// Maps a block rectangle in captured image pixels (top-left origin) into
    /// AppKit window coordinates (bottom-left origin of `screenAppKit`), using
    /// the actual per-axis pixel-to-point ratio of the captured image so Retina
    /// and non-integer display scaling never accumulate drift.
    public static func windowRect(
        forPixelRect pixelRect: CGRect,
        imageSize: CGSize,
        captureCG: CGRect,
        screenAppKit: CGRect,
        primaryHeight: CGFloat
    ) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              captureCG.width > 0, captureCG.height > 0 else {
            return .zero
        }
        let appKitCapture = appKitRect(fromCG: captureCG, primaryHeight: primaryHeight)
        let pointsPerPixelX = appKitCapture.width / imageSize.width
        let pointsPerPixelY = appKitCapture.height / imageSize.height

        let x = (appKitCapture.minX - screenAppKit.minX) + pixelRect.minX * pointsPerPixelX
        let bottom = appKitCapture.minY - screenAppKit.minY
        let yFromCaptureBottom = (imageSize.height - pixelRect.maxY) * pointsPerPixelY
        return CGRect(
            x: x,
            y: bottom + yFromCaptureBottom,
            width: pixelRect.width * pointsPerPixelX,
            height: pixelRect.height * pointsPerPixelY
        )
    }

    /// Snaps a rectangle's edges to the display's backing pixel grid so 1px
    /// borders and text backings never blur or drift by a sub-pixel.
    public static func snapToPixelGrid(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let factor = scale > 0 ? scale : 1
        func snap(_ value: CGFloat) -> CGFloat {
            (value * factor).rounded() / factor
        }
        let minX = snap(rect.minX)
        let minY = snap(rect.minY)
        let maxX = snap(rect.maxX)
        let maxY = snap(rect.maxY)
        let minPixel = 1 / factor
        let width = rect.width > 0 ? max(minPixel, maxX - minX) : 0
        let height = rect.height > 0 ? max(minPixel, maxY - minY) : 0
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    public static func wideningWidth(frame: CGRect, neighbors: [CGRect], captureRight: CGFloat, gap: CGFloat = 8) -> CGFloat? {
        var boundary = captureRight
        for other in neighbors where other.minX >= frame.midX && other.maxX > frame.maxX
            && other.maxY > frame.minY && other.minY < frame.maxY {
            boundary = min(boundary, other.minX - gap)
        }
        let width = boundary - frame.minX
        return width > frame.width ? width : nil
    }

    /// Text stays anchored at the original top and grows down, not away from it.
    public static func hitRect(frame: CGRect, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: frame.maxY - max(frame.height, height),
               width: max(frame.width, width), height: max(frame.height, height))
            .insetBy(dx: -4, dy: -2)
    }

    /// Input for resolving final non-overlapping, clamped block frames in AppKit
    /// window coordinates (origin at window bottom-left, y growing upward).
    public struct PlacementInput: Sendable, Equatable {
        public let id: Int
        public let frame: CGRect
        public let width: CGFloat
        public let height: CGFloat

        public init(id: Int, frame: CGRect, width: CGFloat, height: CGFloat) {
            self.id = id
            self.frame = frame
            self.width = width
            self.height = height
        }
    }

    /// Resolves final content frames for translated overlay blocks:
    ///   1. Anchors each block at its original top-left and expands downward to
    ///      fit its laid-out text height.
    ///   2. Prevents vertical overlap when an overflowing block extends into a
    ///      neighboring block directly below it.
    ///   3. Clamps every block (including its visual padding) inside `bounds`
    ///      so nothing clips off screen edges.
    ///   4. Snaps coordinates to the display's backing pixel grid.
    public static func resolvePlacements(
        _ items: [PlacementInput],
        in bounds: CGRect,
        paddingX: CGFloat = 2,
        paddingY: CGFloat = 1,
        verticalGap: CGFloat = 2,
        scale: CGFloat = 1
    ) -> [Int: CGRect] {
        guard !items.isEmpty else { return [:] }
        // Process top-to-bottom in AppKit coordinates (higher maxY is visually higher).
        let sorted = items.sorted { lhs, rhs in
            if abs(lhs.frame.maxY - rhs.frame.maxY) > 0.5 {
                return lhs.frame.maxY > rhs.frame.maxY
            }
            return lhs.frame.minX < rhs.frame.minX
        }

        var placed: [(id: Int, rect: CGRect)] = []
        placed.reserveCapacity(sorted.count)

        let hasBounds = bounds.width > 0 && bounds.height > 0
        let factor = scale > 0 ? scale : 1
        let effPadX = hasBounds ? min(max(paddingX, 0), bounds.width / 2) : max(paddingX, 0)
        let effPadY = hasBounds ? min(max(paddingY, 0), bounds.height / 2) : max(paddingY, 0)
        let safeMinX = bounds.minX + effPadX
        let safeMaxX = bounds.maxX - effPadX
        let safeMinY = bounds.minY + effPadY
        let safeMaxY = bounds.maxY - effPadY
        let snappedSafeMinX = (safeMinX * factor).rounded(.up) / factor
        let snappedSafeMaxX = (safeMaxX * factor).rounded(.down) / factor
        let snappedSafeMinY = (safeMinY * factor).rounded(.up) / factor
        let snappedSafeMaxY = (safeMaxY * factor).rounded(.down) / factor

        for item in sorted {
            var width = max(item.frame.width, item.width)
            var height = max(item.frame.height, item.height)
            var x = item.frame.minX
            var top = item.frame.maxY

            // Horizontal clamping to window bounds.
            if hasBounds {
                let maxAllowedWidth = max(1 / factor, safeMaxX - safeMinX)
                if width > maxAllowedWidth { width = maxAllowedWidth }
                if x < safeMinX { x = safeMinX }
                if x + width > safeMaxX { x = max(safeMinX, safeMaxX - width) }
            }

            // Avoid colliding with any already-placed block above that shares
            // horizontal columns. Repeat until convergence so cascading pushes
            // cannot land on another previously-placed block.
            let clearance = verticalGap + effPadY * 2
            var moved = true
            var passes = 0
            while moved && passes < placed.count {
                moved = false
                passes += 1
                for previous in placed {
                    let prevRect = previous.rect
                    let minOverlap = min(2, min(width, prevRect.width) * 0.5)
                    let overlapX = min(x + width, prevRect.maxX) - max(x, prevRect.minX)
                    guard overlapX > minOverlap else { continue }
                    let prevBottomWithGap = prevRect.minY - clearance
                    // Only push down if the previous block actually reaches into our
                    // vertical span (it sits above or at our top and extends past it).
                    if top > prevBottomWithGap && top <= prevRect.maxY + clearance {
                        top = prevBottomWithGap
                        moved = true
                    }
                }
            }

            // Vertical clamping to window bounds.
            if hasBounds {
                let maxAllowedHeight = max(1 / factor, safeMaxY - safeMinY)
                if height > maxAllowedHeight { height = maxAllowedHeight }
                if top > safeMaxY { top = safeMaxY }
                if top - height < safeMinY { top = min(safeMaxY, safeMinY + height) }
            }

            let candidate = CGRect(x: x, y: top - height, width: width, height: height)
            var snapped = snapToPixelGrid(candidate, scale: scale)
            // Keep snapped edges inside padded bounds even when bounds have non-integer coordinates.
            if hasBounds {
                if snappedSafeMinX <= snappedSafeMaxX {
                    if snapped.maxX > snappedSafeMaxX {
                        let shiftedX = max(snappedSafeMinX, snappedSafeMaxX - snapped.width)
                        let clampedWidth = min(snapped.width, snappedSafeMaxX - shiftedX)
                        snapped = CGRect(x: shiftedX, y: snapped.minY, width: max(1 / factor, clampedWidth), height: snapped.height)
                    }
                    if snapped.minX < snappedSafeMinX {
                        let clampedWidth = min(snapped.width, snappedSafeMaxX - snappedSafeMinX)
                        snapped = CGRect(x: snappedSafeMinX, y: snapped.minY, width: max(1 / factor, clampedWidth), height: snapped.height)
                    }
                }
                if snappedSafeMinY <= snappedSafeMaxY {
                    if snapped.maxY > snappedSafeMaxY {
                        let shiftedY = max(snappedSafeMinY, snappedSafeMaxY - snapped.height)
                        let clampedHeight = min(snapped.height, snappedSafeMaxY - shiftedY)
                        snapped = CGRect(x: snapped.minX, y: shiftedY, width: snapped.width, height: max(1 / factor, clampedHeight))
                    }
                    if snapped.minY < snappedSafeMinY {
                        let clampedHeight = min(snapped.height, snappedSafeMaxY - snappedSafeMinY)
                        snapped = CGRect(x: snapped.minX, y: snappedSafeMinY, width: snapped.width, height: max(1 / factor, clampedHeight))
                    }
                }
            }
            placed.append((id: item.id, rect: snapped))
        }

        var result: [Int: CGRect] = [:]
        result.reserveCapacity(placed.count)
        for entry in placed {
            result[entry.id] = entry.rect
        }
        return result
    }
}
