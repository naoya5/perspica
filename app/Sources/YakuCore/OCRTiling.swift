import CoreGraphics
import Foundation

/// Splits a capture into pieces Vision reads reliably, then merges the results
/// (SPEC 9).
///
/// Vision's text detector drops small text on a large picture. On the 1440×900
/// UI sample the 14-point sidebar labels were not reported at all, while the
/// same picture cropped to 1400 pixels wide read every one of them, and
/// cropping to a narrower strip read them reliably. A Retina capture is several
/// thousand pixels across, so the capture is cut into overlapping tiles and the
/// lines are merged. Tiling is also *faster*: Vision's own cost blows up on a
/// large image (measured 0.78s for one 2880×1800 pass against 0.31s for three
/// tiles of the same picture).
public enum OCRTiling {
    /// The longest side one tile may have. Above this Vision starts missing
    /// small text (measured on the UI sample: 1400 is safe, 1416 is not, and the
    /// behaviour is unstable right at the edge, so stay well below).
    public static let maximumTileSide: CGFloat = 1200
    /// How much neighbouring tiles overlap, so a line on a seam is whole in one
    /// of them.
    public static let overlap: CGFloat = 96

    /// The tiles to recognise, in image pixels with the origin at the top left.
    /// Every tile rect is integral and clamped to the image bounds so cropping
    /// never introduces sub-pixel offsets.
    public static func tiles(width: Int, height: Int) -> [CGRect] {
        let w = CGFloat(width)
        let h = CGFloat(height)
        guard w > 0, h > 0 else { return [] }
        let columns = slices(length: w)
        let rows = slices(length: h)
        var rects: [CGRect] = []
        rects.reserveCapacity(columns.count * rows.count)
        for row in rows {
            for column in columns {
                rects.append(CGRect(
                    x: column.start.rounded(.down),
                    y: row.start.rounded(.down),
                    width: column.length.rounded(.down),
                    height: row.length.rounded(.down)
                ))
            }
        }
        return rects
    }

    private struct Slice {
        let start: CGFloat
        let length: CGFloat
    }

    private static func slices(length: CGFloat) -> [Slice] {
        guard length > maximumTileSide else { return [Slice(start: 0, length: length)] }
        var result: [Slice] = []
        var start: CGFloat = 0
        while true {
            let tileLength = min(maximumTileSide, length - start)
            result.append(Slice(start: start, length: tileLength))
            if start + tileLength >= length { break }
            let next = start + tileLength - overlap
            guard next > start else { break }
            start = next
        }
        return result
    }

    /// Merges the lines read from overlapping tiles. A line on a seam is
    /// reported by both tiles (sometimes clipped at one tile's edge); exact
    /// duplicates and clipped seam fragments are collapsed, keeping the fuller
    /// or more confident reading.
    public static func merge(_ groups: [[OCRLine]]) -> [OCRLine] {
        var kept: [OCRLine] = []
        for group in groups {
            for line in group {
                if let index = kept.firstIndex(where: { isDuplicate($0, line) }) {
                    if line.confidence > kept[index].confidence {
                        kept[index] = line
                    }
                    continue
                }
                // Drop a clipped seam fragment that sits inside an already-kept
                // fuller line.
                if kept.contains(where: { isClippedFragment(inner: line, outer: $0) }) {
                    continue
                }
                // If the new line is a fuller reading that encloses one or more
                // previously kept seam fragments, replace them.
                kept.removeAll { isClippedFragment(inner: $0, outer: line) }
                // Collapse near-coincident seam readings with minor OCR
                // differences (e.g., trailing punctuation variance).
                if let index = kept.firstIndex(where: { isSeamNearDuplicate($0, line) }) {
                    if prefers(line, over: kept[index]) {
                        kept[index] = line
                    }
                    continue
                }
                kept.append(line)
            }
        }
        return kept
    }

    /// Adds the lines a tile found to the lines the whole-picture pass found,
    /// keeping only the ones the whole-picture pass did not already cover.
    ///
    /// The whole-picture pass reads long lines whole, but misses small text
    /// (see `OCRTiling`); the tiles see the small text, but cut any line that
    /// crosses a seam into two fragments. Taking the whole-picture lines as the
    /// base and adding only the tile lines that sit outside every base line
    /// keeps the long lines intact and recovers the small text. A fragment of a
    /// base line falls inside that line's box, so it is dropped.
    public static func mergeRecovered(base: [OCRLine], extra: [OCRLine]) -> [OCRLine] {
        var kept = base
        for line in extra {
            let covered = base.contains { contains($0, line) }
            guard !covered else { continue }
            if let index = kept.firstIndex(where: { isDuplicate($0, line) || isSeamNearDuplicate($0, line) }) {
                if prefers(line, over: kept[index]) {
                    kept[index] = line
                }
            } else if kept.contains(where: { isClippedFragment(inner: line, outer: $0) }) {
                continue
            } else {
                kept.removeAll { candidate in
                    !base.contains(candidate) && isClippedFragment(inner: candidate, outer: line)
                }
                kept.append(line)
            }
        }
        return kept
    }

    /// True when `inner` sits mostly inside `outer`, so it is a fragment of it.
    public static func contains(_ outer: OCRLine, _ inner: OCRLine) -> Bool {
        let intersection = outer.rect.intersection(inner.rect)
        guard !intersection.isNull else { return false }
        let area = inner.rect.width * inner.rect.height
        guard area > 0 else { return false }
        return (intersection.width * intersection.height) / area >= 0.5
    }

    /// True when two lines are the same reading of the same text: their boxes
    /// almost coincide and the text matches.
    public static func isDuplicate(_ first: OCRLine, _ second: OCRLine) -> Bool {
        let a = first.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = second.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !a.isEmpty, a == b else { return false }
        let intersection = first.rect.intersection(second.rect)
        guard !intersection.isNull else { return false }
        let smaller = min(first.rect.width * first.rect.height, second.rect.width * second.rect.height)
        guard smaller > 0 else { return false }
        return (intersection.width * intersection.height) / smaller >= 0.5
    }

    /// True when `inner` is spatially inside `outer` and its text is a
    /// substring of `outer`'s text (typical when a tile edge cuts a line),
    /// including the case where a clipped boundary character was misread.
    private static func isClippedFragment(inner: OCRLine, outer: OCRLine) -> Bool {
        let intersection = outer.rect.intersection(inner.rect)
        guard !intersection.isNull else { return false }
        let innerArea = inner.rect.width * inner.rect.height
        guard innerArea > 0 else { return false }
        let coverage = (intersection.width * intersection.height) / innerArea
        guard coverage >= 0.5 else { return false }

        let innerText = inner.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let outerText = outer.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !innerText.isEmpty, outerText.count > innerText.count else { return false }
        if outerText.contains(innerText) { return true }

        // If a tile seam sliced through a character at either end of `inner`,
        // OCR may emit a corrupted edge character; match the uncorrupted core
        // when the fragment sits almost entirely inside `outer` on the same line.
        let taller = max(inner.rect.height, outer.rect.height)
        guard coverage >= 0.85, taller > 0,
              abs(inner.rect.height - outer.rect.height) <= taller * 0.35,
              innerText.count >= 3 else {
            return false
        }
        return outerText.contains(innerText.dropLast()) || outerText.contains(innerText.dropFirst())
    }

    /// True when two tile readings occupy essentially the same box (>= 80%
    /// overlap of the smaller box and similar height), even if OCR differed by
    /// a punctuation mark or character at a seam.
    private static func isSeamNearDuplicate(_ first: OCRLine, _ second: OCRLine) -> Bool {
        let intersection = first.rect.intersection(second.rect)
        guard !intersection.isNull else { return false }
        let areaA = first.rect.width * first.rect.height
        let areaB = second.rect.width * second.rect.height
        let smaller = min(areaA, areaB)
        guard smaller > 0 else { return false }
        let overlapRatio = (intersection.width * intersection.height) / smaller
        guard overlapRatio >= 0.8 else { return false }
        let taller = max(first.rect.height, second.rect.height)
        guard taller > 0, abs(first.rect.height - second.rect.height) <= taller * 0.25 else { return false }
        let unionArea = areaA + areaB - (intersection.width * intersection.height)
        guard unionArea > 0 else { return false }
        return (intersection.width * intersection.height) / unionArea >= 0.65
    }

    private static func prefers(_ candidate: OCRLine, over existing: OCRLine) -> Bool {
        let candLen = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        let existLen = existing.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        if candLen != existLen && abs(candidate.confidence - existing.confidence) < 0.15 {
            return candLen > existLen
        }
        return candidate.confidence > existing.confidence
    }
}
