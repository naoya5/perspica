import SwiftUI

/// Reveals arriving text with a smooth multi-character window: glyphs inside
/// the trailing `windowWidth` ease from 0 to 1 opacity and from `blurRadius`
/// down to none (SPEC 4.2, 6.5).
///
/// This is a `TextRenderer`, so the whole translation stays a single `Text`
/// and is laid out normally. The prototype put one `Text` per arriving chunk
/// inside a custom layout, which is what made a chunk break onto its own line.
///
/// `revealed` is the leading edge of the reveal in characters; SwiftUI animates
/// it because `TextRenderer` refines `Animatable`.
struct FadeInTextRenderer: TextRenderer, Animatable {
    static let defaultWindowWidth: Double = 4.0

    var revealed: Double
    var blurRadius: Double = 3
    var windowWidth: Double = defaultWindowWidth

    var animatableData: Double {
        get { revealed }
        set { revealed = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard revealed > 0 else { return }
        let width = max(windowWidth, 0)
        let settledFloor = max(0, Int((revealed - width).rounded(.down)))
        let fadingCeiling = Int(revealed.rounded(.up))
        var index = 0
        for line in layout {
            for run in line {
                // Early exit once we are past the fading window.
                if index >= fadingCeiling { return }
                let count = run.count
                defer { index += count }
                guard count > 0 else { continue }

                // Characters already past the window are drawn as one slice, so
                // the font shaping of the settled text is untouched.
                let settled = min(max(settledFloor - index, 0), count)
                if settled == count {
                    context.draw(run)
                    continue
                }
                if settled > 0 {
                    context.draw(run[0..<settled])
                }

                guard width > 0 else { return }

                let fadingEnd = min(max(fadingCeiling - index, settled), count)
                for localIndex in settled..<fadingEnd {
                    let glyphIndex = index + localIndex
                    let progress = min(max((revealed - Double(glyphIndex)) / width, 0), 1)
                    guard progress > 0 else { return }
                    let eased = progress * progress * (3 - 2 * progress)
                    var fading = context
                    fading.opacity = eased
                    if eased < 1 {
                        fading.addFilter(.blur(radius: (1 - eased) * blurRadius))
                    }
                    fading.draw(run[localIndex..<(localIndex + 1)])
                }

                if index + fadingEnd >= fadingCeiling { return }
            }
        }
    }
}
