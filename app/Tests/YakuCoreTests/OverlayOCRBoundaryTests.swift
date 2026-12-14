import CoreGraphics
import XCTest
@testable import YakuCore

final class OverlayOCRBoundaryTests: XCTestCase {
    private let viewport = CGSize(width: 640, height: 480)

    func testCutLineIsSuppressedOnEveryViewportEdge() {
        for rect in [
            CGRect(x: 1, y: 100, width: 90, height: 20),
            CGRect(x: 300, y: 1, width: 90, height: 20),
            CGRect(x: 549, y: 100, width: 90, height: 20),
            CGRect(x: 300, y: 459, width: 90, height: 20),
        ] {
            XCTAssertTrue(OverlayOCRBoundary.isPossiblyClipped(rect, in: viewport), "\(rect)")
        }
    }

    func testLineBecomesEligibleAfterItScrollsFullyIntoView() {
        let incoming = CGRect(x: 80, y: 450, width: 460, height: 29)
        XCTAssertTrue(OverlayOCRBoundary.isPossiblyClipped(incoming, in: viewport))
        XCTAssertFalse(OverlayOCRBoundary.isPossiblyClipped(incoming.offsetBy(dx: 0, dy: -9), in: viewport))
    }

    func testLargeHeadingsNeedSlightlyMoreGapButNotAnEntireLine() {
        XCTAssertTrue(OverlayOCRBoundary.isPossiblyClipped(CGRect(x: 5, y: 40, width: 300, height: 70), in: viewport))
        XCTAssertFalse(OverlayOCRBoundary.isPossiblyClipped(CGRect(x: 7, y: 40, width: 300, height: 70), in: viewport))
        XCTAssertFalse(OverlayOCRBoundary.isPossiblyClipped(CGRect(x: 4, y: 40, width: 300, height: 14), in: viewport))
    }

    func testOverlappingTileCanSupplyTheLineAClippedTileCannot() {
        let tileSize = CGSize(width: 320, height: 320)
        let fragment = CGRect(x: 280, y: 80, width: 39, height: 20)
        let wholeInAdjacentTile = CGRect(x: 40, y: 80, width: 100, height: 20)
        XCTAssertTrue(OverlayOCRBoundary.isPossiblyClipped(fragment, in: tileSize))
        XCTAssertFalse(OverlayOCRBoundary.isPossiblyClipped(wholeInAdjacentTile, in: tileSize))
    }
}
