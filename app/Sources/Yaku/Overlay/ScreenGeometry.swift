import AppKit
import CoreGraphics
import YakuCore

/// The three coordinate systems the overlay touches, and the conversions
/// between them.
///
///   - **AppKit**: origin at the bottom left of the primary display, y up.
///     `NSScreen.frame` and window frames use this.
///   - **CoreGraphics**: origin at the top left of the primary display, y down.
///     `CGWindowListCopyWindowInfo` and ScreenCaptureKit use this.
///   - **capture pixels**: origin at the top left of the captured region.
enum ScreenGeometry {
    /// The height of the primary display, which is the pivot for the two
    /// global systems.
    static var primaryHeight: CGFloat {
        (NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.screens.first)?.frame.height ?? 0
    }

    /// The conversion is its own inverse: both systems have the same width and
    /// the same x, and the y is mirrored about the primary display.
    static func appKitRect(fromCG rect: CGRect) -> CGRect {
        OverlayGeometry.appKitRect(fromCG: rect, primaryHeight: primaryHeight)
    }

    static func cgRect(fromAppKit rect: CGRect) -> CGRect {
        OverlayGeometry.cgRect(fromAppKit: rect, primaryHeight: primaryHeight)
    }

    /// A screen's frame in CoreGraphics coordinates.
    static func cgRect(for screen: NSScreen) -> CGRect {
        OverlayGeometry.cgRect(fromAppKit: screen.frame, primaryHeight: primaryHeight)
    }

    /// Picks the screen with the largest overlap with `rect` (avoiding picking
    /// the wrong display when a window touches a display seam).
    static func screen(containingCGRect rect: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        let appKit = appKitRect(fromCG: rect)
        guard let index = OverlayGeometry.selectDisplayIndex(
            forAppKitRect: appKit,
            screens: screens.map(\.frame)
        ) else { return nil }
        return screens[index]
    }

    static func screen(containingCGPoint point: CGPoint) -> NSScreen? {
        screen(containingCGRect: CGRect(x: point.x, y: point.y, width: 1, height: 1))
    }

    /// The display id `NSScreen` is showing on, which is how a screen is matched
    /// to an `SCDisplay`.
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    /// Where a block from the captured image sits in the overlay window, using
    /// the image's actual pixel dimensions so Retina and non-integer scaling
    /// never accumulate rounding drift.
    static func windowRect(
        forPixelRect pixelRect: CGRect,
        imageSize: CGSize,
        capture: CGRect,
        screen: NSScreen
    ) -> CGRect {
        OverlayGeometry.windowRect(
            forPixelRect: pixelRect,
            imageSize: imageSize,
            captureCG: capture,
            screenAppKit: screen.frame,
            primaryHeight: primaryHeight
        )
    }

    /// Fallback overload using a uniform scale factor.
    static func windowRect(
        forPixelRect pixelRect: CGRect,
        capture: CGRect,
        scale: CGFloat,
        screen: NSScreen
    ) -> CGRect {
        let factor = scale > 0 ? scale : 1
        return windowRect(
            forPixelRect: pixelRect,
            imageSize: CGSize(width: capture.width * factor, height: capture.height * factor),
            capture: capture,
            screen: screen
        )
    }
}
