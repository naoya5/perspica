import CoreGraphics

/// The live overlay operates on a moving viewport, not a document. A Vision
/// result touching the capture edge may be only the visible part of a line,
/// even with high recognition confidence. Leave that line uncovered until a
/// later frame contains it. Coordinates use pixels, in the current OCR pass.
public enum OverlayOCRBoundary {
    public static func isPossiblyClipped(_ rect: CGRect, in imageSize: CGSize) -> Bool {
        // Vision boxes can stop slightly short of the cut. Scale the clearance
        // to the line, with a small cap so legitimate edge-aligned UI survives.
        let clearance = min(6, max(2, rect.height * 0.12))
        return rect.minX <= clearance || rect.minY <= clearance
            || imageSize.width - rect.maxX <= clearance
            || imageSize.height - rect.maxY <= clearance
    }
}
