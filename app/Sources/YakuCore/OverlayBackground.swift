import CoreGraphics
import Foundation

/// A colour without any AppKit dependency, so `YakuCore` stays UI-free. The
/// overlay's view turns it into a SwiftUI `Color`.
public struct RGBColor: Sendable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    public static let black = RGBColor(red: 0, green: 0, blue: 0)
    public static let white = RGBColor(red: 1, green: 1, blue: 1)

    /// Relative luminance (sRGB coefficients), 0 for black and 1 for white.
    public var luminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    public var isLight: Bool { luminance >= 0.5 }

    /// How far apart two colours are in luminance, 0...1.
    public func contrast(with other: RGBColor) -> Double {
        abs(luminance - other.luminance)
    }

    /// WCAG 2.1 linearized relative luminance, 0 for black and 1 for white.
    public var wcagLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    /// WCAG 2.1 contrast ratio, from 1.0 (identical) to 21.0 (black on white).
    public func wcagContrastRatio(with other: RGBColor) -> Double {
        let l1 = max(wcagLuminance, other.wcagLuminance)
        let l2 = min(wcagLuminance, other.wcagLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

/// A plain RGBA8 image, row-major with the origin at the top left. Only what
/// the overlay needs to read colours out of a screenshot (SPEC 4.6 の 3).
public struct PixelImage: Sendable {
    public let width: Int
    public let height: Int
    /// Four bytes per pixel, in R, G, B, A order.
    public let pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Redraws a `CGImage` into a known RGBA8 layout, so the pixel order does
    /// not depend on whatever the capture happened to hand back.
    public init?(cgImage: CGImage) {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: buffer)
    }

    public func contains(x: Int, y: Int) -> Bool {
        x >= 0 && y >= 0 && x < width && y < height
    }

    public func color(x: Int, y: Int) -> RGBColor? {
        guard contains(x: x, y: y) else { return nil }
        let offset = (y * width + x) * 4
        return RGBColor(
            red: Double(pixels[offset]) / 255,
            green: Double(pixels[offset + 1]) / 255,
            blue: Double(pixels[offset + 2]) / 255
        )
    }

    /// One pixel's luminance, 0 for black and 1 for white (0 outside the
    /// picture). The ink rules read the picture through this.
    public func luminance(x: Int, y: Int) -> Double {
        guard let color = color(x: x, y: y) else { return 0 }
        return 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
    }
}

/// Reads the colours the overlay paints a block with (SPEC 4.6 の 3): the
/// background from the ring just outside the block, and the text colour from
/// the ink inside it.
public enum OverlayBackground {
    /// How far outside the block the background is sampled (in pixels at 1×).
    public static let ringWidth: CGFloat = 3
    /// At most this many pixels are sampled, so a large block stays cheap.
    public static let maximumSamples = 4000
    /// A pixel counts as ink when its luminance differs from the background by
    /// more than this.
    public static let minimumInkContrast = 0.25
    /// The text colour is only kept when it is at least this readable against
    /// the background; otherwise black or white is used.
    public static let minimumReadableContrast = 0.3
    /// Minimum WCAG 2.1 contrast ratio required to keep the sampled ink color
    /// rather than falling back to high-contrast black or white.
    public static let minimumWCAGContrast = 3.5

    /// The dominant colour in a ring just outside `rect` (the median of each
    /// channel, which ignores a stray dark pixel or two).
    public static func color(
        in image: PixelImage,
        around rect: CGRect,
        ringWidth: CGFloat = ringWidth
    ) -> RGBColor {
        guard image.width > 0, image.height > 0,
              image.pixels.count >= image.width * image.height * 4 else {
            return .white
        }
        let effectiveRing = max(1, ringWidth)
        let outer = rect.insetBy(dx: -effectiveRing, dy: -effectiveRing)

        let yStart = max(0, Int(outer.minY.rounded(.down)))
        let yEnd = min(image.height - 1, Int(outer.maxY.rounded(.up)))
        let xStart = max(0, Int(outer.minX.rounded(.down)))
        let xEnd = min(image.width - 1, Int(outer.maxX.rounded(.up)))

        guard xStart <= xEnd, yStart <= yEnd else {
            return fallback(in: image, rect: rect)
        }

        // Compute stride from the ring's own pixel area (not the interior), and
        // walk the four perimeter strips directly so large blocks sample all
        // four edges evenly without scanning the interior.
        let innerYStart = min(yEnd + 1, max(yStart, Int(rect.minY.rounded(.up))))
        let innerYEnd = max(innerYStart, min(yEnd + 1, Int(rect.maxY.rounded(.up))))
        let innerXStart = min(xEnd + 1, max(xStart, Int(rect.minX.rounded(.up))))
        let innerXEnd = max(innerXStart, min(xEnd + 1, Int(rect.maxX.rounded(.up))))

        let outerW = xEnd - xStart + 1
        let outerH = yEnd - yStart + 1
        let innerW = max(0, innerXEnd - innerXStart)
        let innerH = max(0, innerYEnd - innerYStart)
        let ringPixels = max(0, outerW * outerH - innerW * innerH)
        let step = ringPixels > maximumSamples
            ? max(1, Int((Double(ringPixels) / Double(maximumSamples)).squareRoot().rounded(.up)))
            : 1

        var histR = [Int](repeating: 0, count: 256)
        var histG = [Int](repeating: 0, count: 256)
        var histB = [Int](repeating: 0, count: 256)
        var count = 0
        let width = image.width
        let pixels = image.pixels

        func sampleStrip(x0: Int, x1: Int, y0: Int, y1: Int) {
            guard x0 <= x1, y0 <= y1 else { return }
            var y = y0
            while y <= y1 {
                let rowBase = y * width
                var x = x0
                while x <= x1 {
                    let offset = (rowBase + x) * 4
                    histR[Int(pixels[offset])] += 1
                    histG[Int(pixels[offset + 1])] += 1
                    histB[Int(pixels[offset + 2])] += 1
                    count += 1
                    x += step
                }
                y += step
            }
        }

        // Top strip
        sampleStrip(x0: xStart, x1: xEnd, y0: yStart, y1: innerYStart - 1)
        // Bottom strip
        sampleStrip(x0: xStart, x1: xEnd, y0: innerYEnd, y1: yEnd)
        // Left strip (between top and bottom)
        sampleStrip(x0: xStart, x1: innerXStart - 1, y0: innerYStart, y1: innerYEnd - 1)
        // Right strip (between top and bottom)
        sampleStrip(x0: innerXEnd, x1: xEnd, y0: innerYStart, y1: innerYEnd - 1)

        guard count > 0 else { return fallback(in: image, rect: rect) }
        return RGBColor(
            red: Double(histogramMedian(histR, count: count)) / 255,
            green: Double(histogramMedian(histG, count: count)) / 255,
            blue: Double(histogramMedian(histB, count: count)) / 255
        )
    }

    /// The colour of the text inside a block. Uses the median of ink pixels to
    /// resist antialiased fringes and noisy/photo backgrounds, and falls back
    /// to high-contrast black or white when readability is insufficient
    /// (SPEC 4.6 の 3).
    public static func textColor(in image: PixelImage, block rect: CGRect, background: RGBColor) -> RGBColor {
        guard image.width > 0, image.height > 0,
              image.pixels.count >= image.width * image.height * 4 else {
            return contrasting(against: background)
        }
        let step = stride(for: rect)
        let yStart = max(0, Int(rect.minY.rounded(.down)))
        let yEnd = min(image.height - 1, Int(rect.maxY.rounded(.up)))
        let xStart = max(0, Int(rect.minX.rounded(.down)))
        let xEnd = min(image.width - 1, Int(rect.maxX.rounded(.up)))

        guard xStart <= xEnd, yStart <= yEnd else {
            return contrasting(against: background)
        }

        var histR = [Int](repeating: 0, count: 256)
        var histG = [Int](repeating: 0, count: 256)
        var histB = [Int](repeating: 0, count: 256)
        var inkCount = 0
        var samples = 0

        let bgLum = background.luminance
        let width = image.width
        let pixels = image.pixels

        var y = yStart
        while y <= yEnd {
            let rowBase = y * width
            var x = xStart
            while x <= xEnd {
                defer { x += step }
                guard samples < maximumSamples else { break }
                let offset = (rowBase + x) * 4
                let r = pixels[offset]
                let g = pixels[offset + 1]
                let b = pixels[offset + 2]
                samples += 1
                let lum = (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255
                if abs(lum - bgLum) > minimumInkContrast {
                    histR[Int(r)] += 1
                    histG[Int(g)] += 1
                    histB[Int(b)] += 1
                    inkCount += 1
                }
            }
            if samples >= maximumSamples { break }
            y += step
        }

        guard inkCount > 0 else { return contrasting(against: background) }
        let candidate = RGBColor(
            red: Double(histogramMedian(histR, count: inkCount)) / 255,
            green: Double(histogramMedian(histG, count: inkCount)) / 255,
            blue: Double(histogramMedian(histB, count: inkCount)) / 255
        )
        guard candidate.contrast(with: background) >= minimumReadableContrast,
              candidate.wcagContrastRatio(with: background) >= minimumWCAGContrast else {
            return contrasting(against: background)
        }
        return candidate
    }

    /// Black on a light background, white on a dark one.
    public static func contrasting(against background: RGBColor) -> RGBColor {
        background.isLight ? .black : .white
    }

    // MARK: helpers

    private static func stride(for rect: CGRect) -> Int {
        let pixels = Int(max(rect.width, 1)) * Int(max(rect.height, 1))
        guard pixels > maximumSamples else { return 1 }
        return max(1, Int((Double(pixels) / Double(maximumSamples)).squareRoot().rounded(.up)))
    }

    private static func histogramMedian(_ histogram: [Int], count: Int) -> Int {
        let target = count / 2
        var seen = 0
        for value in 0..<256 {
            seen += histogram[value]
            if seen > target { return value }
        }
        return 255
    }

    /// Used when the block covers the whole image and there is no ring to read.
    private static func fallback(in image: PixelImage, rect: CGRect) -> RGBColor {
        let step = stride(for: rect)
        let yStart = max(0, Int(rect.minY.rounded(.down)))
        let yEnd = min(image.height - 1, Int(rect.maxY.rounded(.up)))
        let xStart = max(0, Int(rect.minX.rounded(.down)))
        let xEnd = min(image.width - 1, Int(rect.maxX.rounded(.up)))
        guard xStart <= xEnd, yStart <= yEnd else { return .white }

        var histR = [Int](repeating: 0, count: 256)
        var histG = [Int](repeating: 0, count: 256)
        var histB = [Int](repeating: 0, count: 256)
        var count = 0
        let width = image.width
        let pixels = image.pixels

        var y = yStart
        while y <= yEnd {
            let rowBase = y * width
            var x = xStart
            while x <= xEnd {
                defer { x += step }
                guard count < maximumSamples else { break }
                let offset = (rowBase + x) * 4
                histR[Int(pixels[offset])] += 1
                histG[Int(pixels[offset + 1])] += 1
                histB[Int(pixels[offset + 2])] += 1
                count += 1
            }
            if count >= maximumSamples { break }
            y += step
        }
        guard count > 0 else { return .white }
        return RGBColor(
            red: Double(histogramMedian(histR, count: count)) / 255,
            green: Double(histogramMedian(histG, count: count)) / 255,
            blue: Double(histogramMedian(histB, count: count)) / 255
        )
    }
}
