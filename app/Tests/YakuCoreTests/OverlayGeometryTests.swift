import CoreGraphics
import Foundation
import Testing
@testable import YakuCore

@Suite("Overlay event and widening geometry")
struct OverlayGeometryTests {
    @Test("Live capsule and its padded hit area sit below the notch")
    func liveBadgeAvoidsNotch() {
        let window = CGSize(width: 1470, height: 956)
        let flat = OverlayGeometry.liveBadgeRect(windowSize: window, safeTopInset: 0)
        let notched = OverlayGeometry.liveBadgeRect(windowSize: window, safeTopInset: 32)
        #expect(flat.maxY == window.height - 16)
        #expect(notched.maxY == window.height - 32 - 16)
        #expect(notched.midX == window.width / 2)
        #expect(notched.size == flat.size)
        #expect(notched.insetBy(dx: -10, dy: -10).maxY <= window.height - 32)
    }

    @Test("right-hand columns use a relative width bounded by the neighbor")
    func rightColumn() {
        let frame = CGRect(x: 700, y: 200, width: 90, height: 20)
        let neighbor = CGRect(x: 920, y: 205, width: 80, height: 20)
        #expect(OverlayGeometry.wideningWidth(frame: frame, neighbors: [neighbor], captureRight: 1200) == 212)
    }

    @Test("a selected capture bounds widening, not the full display")
    func selectedCapture() {
        let frame = CGRect(x: 700, y: 200, width: 90, height: 20)
        #expect(OverlayGeometry.wideningWidth(frame: frame, neighbors: [], captureRight: 850) == 150)
        #expect(OverlayGeometry.wideningWidth(frame: frame, neighbors: [], captureRight: 790) == nil)
    }

    @Test("blocks on other rows do not limit widening")
    func otherRows() {
        let frame = CGRect(x: 700, y: 200, width: 90, height: 20)
        let other = CGRect(x: 800, y: 300, width: 90, height: 20)
        #expect(OverlayGeometry.wideningWidth(frame: frame, neighbors: [other], captureRight: 1000) == 300)
    }

    @Test("overflow retains the original top and the entire downward extension")
    func fullHitTarget() {
        let frame = CGRect(x: 700, y: 200, width: 90, height: 20)
        let hit = OverlayGeometry.hitRect(frame: frame, width: 140, height: 80)
        #expect(hit.contains(CGPoint(x: 705, y: 219)))
        #expect(hit.contains(CGPoint(x: 835, y: 141)))
        #expect(hit.maxY == 222)
        #expect(hit.minY == 138)
    }

    @Test("AppKit and CoreGraphics round-trip on negative-origin and stacked multi-display layouts")
    func multiDisplayRoundTrip() {
        let primaryHeight: CGFloat = 1080
        // Left secondary display (negative X) and upper secondary display (y > primaryHeight in AppKit).
        let samples = [
            CGRect(x: -1920, y: 100, width: 400, height: 200),
            CGRect(x: 200, y: -300, width: 500, height: 250),
            CGRect(x: 0, y: 0, width: 1440, height: 900),
        ]
        for cg in samples {
            let appKit = OverlayGeometry.appKitRect(fromCG: cg, primaryHeight: primaryHeight)
            let roundTripped = OverlayGeometry.cgRect(fromAppKit: appKit, primaryHeight: primaryHeight)
            #expect(roundTripped == cg)
        }
    }

    @Test("display selection picks the display with the largest overlap on seam-crossing windows")
    func selectDisplayByLargestOverlap() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let leftSecondary = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let screens = [primary, leftSecondary]
        // Window sits mostly on the left secondary display, touching primary by 2pt.
        let mostlyLeft = CGRect(x: -498, y: 200, width: 500, height: 300)
        #expect(OverlayGeometry.selectDisplayIndex(forAppKitRect: mostlyLeft, screens: screens) == 1)
    }

    @Test("pixel-to-window mapping uses exact image dimensions to avoid Retina and non-integer drift")
    func windowRectNonIntegerScaleAndSecondaryDisplay() {
        let primaryHeight: CGFloat = 900
        // Secondary display to the left of primary with a different height.
        let screenAppKit = CGRect(x: -2560, y: -200, width: 2560, height: 1440)
        // Capture a cropped region inside the secondary display (CG coords: y = primaryHeight - maxY).
        let captureCG = CGRect(x: -2000, y: -140, width: 500.4, height: 300.6)
        // ScreenCaptureKit rounds pixel dimensions to integers (non-integer effective scale).
        let imageSize = CGSize(width: 1001, height: 601)
        // Full-capture pixel rect must map to the exact capture region in window space.
        let full = OverlayGeometry.windowRect(
            forPixelRect: CGRect(origin: .zero, size: imageSize),
            imageSize: imageSize,
            captureCG: captureCG,
            screenAppKit: screenAppKit,
            primaryHeight: primaryHeight
        )
        let expectedCaptureAppKit = OverlayGeometry.appKitRect(fromCG: captureCG, primaryHeight: primaryHeight)
        #expect(abs(full.minX - (expectedCaptureAppKit.minX - screenAppKit.minX)) < 1e-6)
        #expect(abs(full.minY - (expectedCaptureAppKit.minY - screenAppKit.minY)) < 1e-6)
        #expect(abs(full.width - captureCG.width) < 1e-6)
        #expect(abs(full.height - captureCG.height) < 1e-6)

        // A block in the bottom-right corner of the image maps to the exact bottom-right of capture.
        let corner = OverlayGeometry.windowRect(
            forPixelRect: CGRect(x: 901, y: 551, width: 100, height: 50),
            imageSize: imageSize,
            captureCG: captureCG,
            screenAppKit: screenAppKit,
            primaryHeight: primaryHeight
        )
        #expect(abs(corner.maxX - full.maxX) < 1e-6)
        #expect(abs(corner.minY - full.minY) < 1e-6)
    }

    @Test("pixel grid snapping aligns to 1x and 2x backing pixels")
    func pixelSnapping() {
        let raw = CGRect(x: 10.3, y: 20.6, width: 50.2, height: 14.1)
        let snapped1x = OverlayGeometry.snapToPixelGrid(raw, scale: 1)
        #expect(snapped1x == CGRect(x: 10, y: 21, width: 51, height: 14))
        let snapped2x = OverlayGeometry.snapToPixelGrid(raw, scale: 2)
        #expect(snapped2x == CGRect(x: 10.5, y: 20.5, width: 50, height: 14))
    }

    @Test("collision avoidance pushes overlapping lower blocks down without moving other columns")
    func collisionAvoidance() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        // Upper block at top y=700 grows from 20pt tall to 60pt tall, reaching y=640.
        // Lower block in same column starts at top y=665 (would overlap upper block).
        // Side block in another column starts at top y=665 (must stay untouched).
        let inputs = [
            OverlayGeometry.PlacementInput(id: 0, frame: CGRect(x: 100, y: 680, width: 200, height: 20), width: 200, height: 60),
            OverlayGeometry.PlacementInput(id: 1, frame: CGRect(x: 100, y: 645, width: 200, height: 20), width: 200, height: 20),
            OverlayGeometry.PlacementInput(id: 2, frame: CGRect(x: 500, y: 645, width: 200, height: 20), width: 200, height: 20),
        ]
        let placed = OverlayGeometry.resolvePlacements(inputs, in: bounds, scale: 2)
        let topBlock = placed[0]!
        let lowerBlock = placed[1]!
        let sideBlock = placed[2]!
        // Lower block is pushed below upper block with gap + padding clearance.
        #expect(lowerBlock.maxY <= topBlock.minY - 4)
        // Other column is unaffected.
        #expect(sideBlock.maxY == 665)
    }

    @Test("placements clamp cleanly inside window edges")
    func screenEdgeClamping() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let inputs = [
            // Overflows past the right edge.
            OverlayGeometry.PlacementInput(id: 0, frame: CGRect(x: 350, y: 250, width: 40, height: 20), width: 120, height: 20),
            // Overflows past the bottom edge.
            OverlayGeometry.PlacementInput(id: 1, frame: CGRect(x: 10, y: 5, width: 100, height: 20), width: 100, height: 60),
        ]
        let placed = OverlayGeometry.resolvePlacements(inputs, in: bounds, paddingX: 2, paddingY: 1, scale: 2)
        #expect(placed[0]!.maxX <= bounds.maxX - 2)
        #expect(placed[0]!.minX >= bounds.minX + 2)
        #expect(placed[1]!.minY >= bounds.minY + 1)
        #expect(placed[1]!.maxY <= bounds.maxY - 1)
    }
}
