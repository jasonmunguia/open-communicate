import CoreGraphics
import Foundation

/// Joins text fragments into whole lines before anything downstream sees them.
///
/// Chromium's AX tree (and Vision, to a lesser degree) emits text per inline
/// fragment: a sentence arrives as a dozen boxes. Translating each fragment
/// separately is wrong three ways — the engine loses sentence context so the
/// output is word salad ("Teacher Not have"), every fragment gets its own
/// erase patch and chip so the page looks scattered, and the translation call
/// count multiplies by ~10, which is most of the latency.
///
/// Merging is purely geometric, so it works the same for AX and OCR input:
/// fragments on a shared baseline, of comparable height, separated by less
/// than a space or two, are one line.
enum LineMerger {

  // MARK: Internal

  /// Merge fragments into lines. `pixelSize` is the captured frame's size, so
  /// normalized gaps (x is normalized by width, y by height) can be compared
  /// against glyph height in real pixels.
  static func merge(_ lines: [OCRResult.Line], pixelSize: CGSize) -> [OCRResult.Line] {
    guard lines.count > 1, pixelSize.width > 0, pixelSize.height > 0 else { return lines }

    // Vertical blocks (stitched CJK columns) have their own layout rules and
    // must never be folded into horizontal runs.
    let vertical = lines.filter(\.isVerticalBlock)
    let horizontal = lines.filter { !$0.isVerticalBlock }
    guard horizontal.count > 1 else { return lines }

    let rows = groupIntoRows(horizontal, pixelSize: pixelSize)
    var merged = [OCRResult.Line]()
    for row in rows {
      merged.append(contentsOf: mergeRow(row, pixelSize: pixelSize))
    }
    return merged + vertical
  }

  // MARK: Private

  /// Fragments share a line when their vertical centres sit within this
  /// fraction of glyph height — tolerant of baseline jitter and superscripts,
  /// tight enough to keep adjacent rows apart.
  private static let baselineTolerance: CGFloat = 0.4

  /// Maximum horizontal gap that still reads as one line, in space widths.
  private static let maxGapInSpaces: CGFloat = 1.6

  /// A space is roughly this fraction of glyph height across UI fonts.
  private static let spaceWidthRatio: CGFloat = 0.32

  private static func groupIntoRows(_ lines: [OCRResult.Line], pixelSize: CGSize) -> [[OCRResult.Line]] {
    let sorted = lines.sorted {
      let a = $0.boundingBoxNormalized
      let b = $1.boundingBoxNormalized
      return abs(a.midY - b.midY) < 0.0005 ? a.minX < b.minX : a.midY < b.midY
    }
    var rows = [[OCRResult.Line]]()
    for line in sorted {
      let box = line.boundingBoxNormalized
      let heightPx = box.height * pixelSize.height
      var placed = false
      // Only the last row can still be open: input is sorted top-to-bottom.
      if var row = rows.last, let reference = row.first {
        let referenceBox = reference.boundingBoxNormalized
        let referenceHeightPx = referenceBox.height * pixelSize.height
        let centreGapPx = abs(box.midY - referenceBox.midY) * pixelSize.height
        let heightRatio = heightPx > 0 && referenceHeightPx > 0
          ? max(heightPx, referenceHeightPx) / min(heightPx, referenceHeightPx)
          : .infinity
        if centreGapPx <= baselineTolerance * max(heightPx, referenceHeightPx), heightRatio <= 1.8 {
          row.append(line)
          rows[rows.count - 1] = row
          placed = true
        }
      }
      if !placed { rows.append([line]) }
    }
    return rows
  }

  private static func mergeRow(_ row: [OCRResult.Line], pixelSize: CGSize) -> [OCRResult.Line] {
    guard row.count > 1 else { return row }
    let ordered = row.sorted { $0.boundingBoxNormalized.minX < $1.boundingBoxNormalized.minX }

    var result = [OCRResult.Line]()
    var currentText = ordered[0].text
    var currentBox = ordered[0].boundingBoxNormalized
    var currentRows = ordered[0].rowCount

    for fragment in ordered.dropFirst() {
      let box = fragment.boundingBoxNormalized
      let heightPx = max(currentBox.height, box.height) * pixelSize.height
      let gapPx = (box.minX - currentBox.maxX) * pixelSize.width
      let spaceWidthPx = max(2, heightPx * spaceWidthRatio)

      // Overlapping or near-touching fragments are the same word split by
      // markup (<b>, <span>); a gap up to ~1.6 spaces is a word boundary;
      // anything wider is a genuinely separate run (table cell, column).
      if gapPx <= maxGapInSpaces * spaceWidthPx {
        let joiner = gapPx <= 0.25 * spaceWidthPx ? "" : " "
        let needsSpace = joiner == " "
          && !currentText.hasSuffix(" ")
          && !fragment.text.hasPrefix(" ")
        currentText += (needsSpace ? " " : joiner == " " ? "" : "") + fragment.text
        currentBox = currentBox.union(box)
        currentRows = max(currentRows, fragment.rowCount)
      } else {
        result.append(OCRResult.Line(
          boundingBoxNormalized: currentBox,
          text: currentText,
          rowCount: currentRows
        ))
        currentText = fragment.text
        currentBox = box
        currentRows = fragment.rowCount
      }
    }
    result.append(OCRResult.Line(
      boundingBoxNormalized: currentBox,
      text: currentText,
      rowCount: currentRows
    ))
    return result
  }
}
