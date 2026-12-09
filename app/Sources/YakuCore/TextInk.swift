import CoreGraphics
import CoreText
import Foundation

/// Measures how large the text in a line was, from the picture's own ink
/// (SPEC 4.6 の 3).
///
/// The size cannot be taken from Vision's line box. The box is the ink's
/// extent plus the detector's own padding, and the padding moves with the
/// picture it was given. On the UI sample, `Use the system alert sound` came
/// back 14.7 pixels tall from the whole-picture pass and 12.0 from a tile, and
/// the four 14-point sidebar labels came back in 12.0- to 14.3-pixel boxes. The
/// overlay drew those four at 8.3 to 11.7 points, one of them at the 0.70
/// floor, where the picture has one size.
///
/// The ink band does not have that problem, because it is read from the pixels:
/// the pass that found the line cannot change it. The band is the run of rows
/// whose ink covers at least half of the busiest row's, which for a line of
/// text is its x-height plus the antialiased edges, so the size follows from it
/// as `size = (band - bandOffset) / xHeightRatio`. Both constants were fitted
/// to the three samples' 38 lines, drawn at 1× and again at 2× (eight sizes
/// from 12 to 40 points): the fit lands within 3% of the true size
/// at 2× and 9% at 1×, and, which is what the overlay needs, lines of the same
/// size come out within 0.2–2.1% of each other where Vision's box spread them
/// over 19%.
///
/// Two limits are worth knowing. Small **bold** text reads up to 15% large (the
/// thicker strokes fill more of the ascender and descender rows), and a line of
/// capitals reads large for the same reason. Neither shows up on the samples'
/// headings, which the fit gets within 2%. A CJK line also reads a little large
/// against a Latin one of the same size (measured: 14.7 against 14.5 on the UI
/// sample, where the source draws both at 14 and 15), because the band is
/// normalised by the busiest row and CJK fills more of its box.
public enum TextInk {
    /// The share of the busiest row's ink a row needs to count as part of the
    /// band.
    public static let bandLevel: Double = 0.5
    /// The band is this share of the drawn size (the x-height of the system
    /// font), fitted.
    public static let xHeightRatio: Double = 0.5311
    /// What the antialiased edges add to the band, in image pixels, fitted.
    public static let bandOffset: Double = 0.137
    /// A pixel counts as ink when its luminance differs from the line's
    /// background by more than this (the same rule the text colour uses).
    public static let inkContrast: Double = 0.24
    /// Below this many pixels the band is too small to read a size out of.
    public static let minimumBand: CGFloat = 4
    /// Two endpoint probes and sixteen bisections, independent of text length.
    public static let maximumWidthMeasurements = 18

    /// Whether a pixel counts as text ink against the box's background.
    ///
    /// A pixel counts when its luminance is more than `inkContrast` from the
    /// background **on either side**. The side used to be chosen from the
    /// background's own brightness (above 0.5 means dark text), which is right
    /// for a page of text but not for a box whose background reads near the
    /// middle of the range: a tightly cropped box that is more than half ink,
    /// or a line on a mid-grey band, put the guess on the wrong side and the
    /// box came back with **no ink at all**. `fontSize(in:line:text:)` then
    /// returned nil, the overlay fell back to Vision's box height, and the size
    /// rule compared that box value against a measured one — which is what
    /// split `• Keeps you informed …` from its own second line on the user's
    /// screen.
    ///
    /// Testing both sides is the same test wherever the old guess was right, so
    /// the fitted band constants still hold, and finds the ink where it was
    /// wrong.
    public static func isInk(_ value: Double, background: Double) -> Bool {
        abs(value - background) > inkContrast
    }

    /// The height of one line's ink band, in image pixels, or nil when the line
    /// holds nothing to measure.
    ///
    /// The band is the run of rows whose ink covers at least `bandLevel` of the
    /// busiest row's, with the two edges interpolated so the answer is not
    /// rounded to whole rows (at a 12-point size one row is 8% of the size).
    public static func bandHeight(in image: PixelImage, line rect: CGRect) -> CGFloat? {
        let x0 = max(0, Int(rect.minX.rounded(.down)))
        let x1 = min(image.width - 1, Int(rect.maxX.rounded(.up)))
        let y0 = max(0, Int(rect.minY.rounded(.down)))
        let y1 = min(image.height - 1, Int(rect.maxY.rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }

        let imgWidth = image.width
        let pixels = image.pixels
        @inline(__always)
        func lum(_ x: Int, _ y: Int) -> Double {
            let offset = (y * imgWidth + x) * 4
            return (0.2126 * Double(pixels[offset])
                + 0.7152 * Double(pixels[offset + 1])
                + 0.0722 * Double(pixels[offset + 2])) / 255
        }

        // The line's background is the median luminance of its box; the ink is
        // whatever sits away from it (`isInk`).
        var luminances: [Double] = []
        luminances.reserveCapacity((x1 - x0 + 1) * (y1 - y0 + 1) / 4)
        for y in stride(from: y0, through: y1, by: 2) {
            for x in stride(from: x0, through: x1, by: 2) {
                luminances.append(lum(x, y))
            }
        }
        guard !luminances.isEmpty else { return nil }
        let sorted = luminances.sorted()
        let background = sorted[sorted.count / 2]

        // Every column is counted, so the answer depends on the text and not on
        // where the box was cut: sampling every other column was within 0.2
        // points of this, but which columns a box skips moves with the box, and
        // the whole point of the band is to be the same from any crop.
        var profile: [Double] = []
        profile.reserveCapacity(y1 - y0 + 1)
        let columns = x1 - x0 + 1
        for y in y0...y1 {
            var ink = 0
            for x in x0...x1 {
                if isInk(lum(x, y), background: background) { ink += 1 }
            }
            profile.append(Double(ink) / Double(columns))
        }

        guard let peak = profile.max(), peak > 0 else { return nil }
        let level = peak * bandLevel
        guard let first = profile.firstIndex(where: { $0 >= level }),
              let last = profile.lastIndex(where: { $0 >= level }),
              last >= first
        else { return nil }

        let top = first > 0 ? crossing(from: first - 1, to: first, level: level, profile: profile) : CGFloat(first)
        let bottom = last + 1 < profile.count
            ? crossing(from: last, to: last + 1, level: level, profile: profile)
            : CGFloat(last)
        return bottom - top
    }

    /// Where the profile crosses `level` between two rows.
    private static func crossing(from: Int, to: Int, level: Double, profile: [Double]) -> CGFloat {
        let a = profile[from]
        let b = profile[to]
        guard a != b else { return CGFloat(from) }
        return CGFloat(from) + CGFloat((level - a) / (b - a))
    }

    /// The size the band was drawn at, in the caller's points, or nil when the
    /// band is too small to measure.
    public static func fontSize(forBand band: CGFloat, pointsPerPixel: CGFloat = 1) -> CGFloat? {
        guard band >= minimumBand else { return nil }
        let size = (band - bandOffset) / xHeightRatio
        guard size > 0 else { return nil }
        return size * pointsPerPixel
    }

    /// One line's size in the caller's points, from its ink band. The fallback
    /// for `fontSize(in:line:text:)`, used when there is no recognised text to
    /// measure the width against.
    public static func fontSize(in image: PixelImage, line rect: CGRect, pointsPerPixel: CGFloat = 1) -> CGFloat? {
        guard let band = bandHeight(in: image, line: rect) else { return nil }
        return fontSize(forBand: band, pointsPerPixel: pointsPerPixel)
    }

    /// One line's size from the **width of its ink** against the width the
    /// recognised text has in the system font. This is the size the overlay
    /// draws at, and the one the split rule compares. Like the band, the answer
    /// is in the picture's own pixels: `pointsPerPixel` is the picture's scale
    /// (image pixels per point), used only to solve in point space.
    ///
    /// The ink band above is fine for a crop-invariant reading of Latin text,
    /// but it follows the x-height, and Japanese text has none: the band read a
    /// sample that mixes the two at one size 35–46% larger on its Japanese
    /// lines (34 points read as 49.6, 17 as 22.9), which drew every
    /// translation from a Japanese screen far too large. The ink's width is the
    /// same measure for every script.
    ///
    /// Measured against the four samples, whose true sizes are known: exact to
    /// within 0.3% for Latin text at 13–19 points and for Japanese text at 17
    ///. It assumes the text was drawn in the system font, so a
    /// screen using another face or extra letter spacing reads a little off;
    /// for comparing two lines that cancels, because both are read the same way.
    public static func fontSize(
        in image: PixelImage,
        line rect: CGRect,
        text: String,
        pointsPerPixel: CGFloat = 1
    ) -> CGFloat? {
        guard pointsPerPixel > 0, let ink = inkWidth(in: image, line: rect), ink > 0 else { return nil }
        // Solved in points, then scaled back, because the system font switches
        // to narrower Display metrics above 20 points: solving in the picture's
        // own pixels would read 12–19 point text about 8% high on a 2× screen.
        guard let size = fontSize(fromInkWidth: ink * pointsPerPixel, text: text) else { return nil }
        return size / pointsPerPixel
    }

    /// The size at which `text` in the system font would have an ink width of
    /// `ink`. The width grows with the size, so a bisection finds it.
    public static func fontSize(fromInkWidth ink: CGFloat, text: String) -> CGFloat? {
        guard ink > 0, !text.isEmpty else { return nil }
        var narrow: CGFloat = 1
        var wide: CGFloat = 512
        guard unitWidth(text, size: wide) >= ink, unitWidth(text, size: narrow) <= ink else { return nil }
        // 16 halvings of a 511-point span: 0.008 points.
        for _ in 0..<(maximumWidthMeasurements - 2) {
            let middle = (narrow + wide) / 2
            if unitWidth(text, size: middle) < ink {
                narrow = middle
            } else {
                wide = middle
            }
        }
        return (narrow + wide) / 2
    }

    /// The width of the text's ink in the system font at this size.
    public static func unitWidth(_ text: String, size: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let font = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        guard let attributed = CFAttributedStringCreate(nil, text as CFString, attributes) else { return 0 }
        let line = CTLineCreateWithAttributedString(attributed)
        return CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).width
    }

    /// The width of the ink inside a line's box, in image pixels, or nil when
    /// the box holds nothing to measure. The same ink rule as the band.
    public static func inkWidth(in image: PixelImage, line rect: CGRect) -> CGFloat? {
        let x0 = max(0, Int(rect.minX.rounded(.down)))
        let x1 = min(image.width - 1, Int(rect.maxX.rounded(.up)))
        let y0 = max(0, Int(rect.minY.rounded(.down)))
        let y1 = min(image.height - 1, Int(rect.maxY.rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }

        let imgWidth = image.width
        let pixels = image.pixels
        @inline(__always)
        func lum(_ x: Int, _ y: Int) -> Double {
            let offset = (y * imgWidth + x) * 4
            return (0.2126 * Double(pixels[offset])
                + 0.7152 * Double(pixels[offset + 1])
                + 0.0722 * Double(pixels[offset + 2])) / 255
        }

        var luminances: [Double] = []
        luminances.reserveCapacity((x1 - x0 + 1) * (y1 - y0 + 1) / 4)
        for y in stride(from: y0, through: y1, by: 2) {
            for x in stride(from: x0, through: x1, by: 2) {
                luminances.append(lum(x, y))
            }
        }
        guard !luminances.isEmpty else { return nil }
        let sorted = luminances.sorted()
        let background = sorted[sorted.count / 2]

        var first = -1
        var last = -1
        for x in x0...x1 {
            var hasInk = false
            for y in y0...y1 {
                if isInk(lum(x, y), background: background) {
                    hasInk = true
                    break
                }
            }
            if hasInk {
                if first < 0 { first = x }
                last = x
            }
        }
        guard first >= 0 else { return nil }
        return CGFloat(last - first + 1)
    }

    /// One line's measured size and the reading it came from.
    ///
    /// The source matters because the three readings are not comparable: the
    /// ink's width and the ink band are measured from the picture and can be
    /// compared between two lines, while `box` is Vision's own box height, which
    /// moves with the pass that found the line and with the ascenders and
    /// descenders the line happens to have. The split rule
    /// (`OCRBlockBuilder.sizeTolerance`) may only use a measured size, so it
    /// takes `size` and skips the line when it is nil.
    public struct Reading: Sendable, Equatable {
        /// The size in the picture's own pixels, or nil when the ink could not
        /// be read.
        public let size: CGFloat?
        public let source: Source

        public enum Source: String, Sendable, Equatable {
            /// The ink's width against the text's width in the system font.
            case width
            /// The ink band: the fallback when the text cannot be measured.
            case band
            /// Neither worked; only Vision's box is left.
            case box
        }

        public init(size: CGFloat?, source: Source) {
            self.size = size
            self.source = source
        }
    }

    /// One line's size, preferring the reading that can be compared across
    /// lines and across scripts.
    public static func reading(
        in image: PixelImage,
        line rect: CGRect,
        text: String,
        pointsPerPixel: CGFloat = 1
    ) -> Reading {
        if let size = fontSize(in: image, line: rect, text: text, pointsPerPixel: pointsPerPixel) {
            return Reading(size: size, source: .width)
        }
        if let size = fontSize(in: image, line: rect, pointsPerPixel: pointsPerPixel) {
            return Reading(size: size, source: .band)
        }
        return Reading(size: nil, source: .box)
    }

    /// How a set of readings was arrived at, for the log: a line that fell back
    /// to `box` is a line whose size could not be measured, and the number is
    /// worth seeing rather than guessing at.
    public static func summary(_ sources: [Reading.Source]) -> String {
        let width = sources.filter { $0 == .width }.count
        let band = sources.filter { $0 == .band }.count
        let box = sources.count - width - band
        return "ink \(width)/\(sources.count), band \(band), box \(box)"
    }
}
