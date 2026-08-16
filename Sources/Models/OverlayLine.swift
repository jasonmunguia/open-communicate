import CoreGraphics
import Foundation

// MARK: - LineColor

/// A flat sRGB color sampled from the captured frame (0–1 channels). A tiny
/// value type instead of NSColor/Color so lines stay Sendable and Equatable.
struct LineColor: Equatable, Sendable {
  var red: Double
  var green: Double
  var blue: Double

  /// Relative luminance (Rec. 709 weights) — drives black/white text fallback.
  var luminance: Double {
    0.2126 * red + 0.7152 * green + 0.0722 * blue
  }

  static let black = LineColor(red: 0, green: 0, blue: 0)
  static let white = LineColor(red: 1, green: 1, blue: 1)
}

// MARK: - OverlayLineStyle

/// Native-look rendering data for one line: a backdrop crop of the line's own
/// pixels (the renderer blurs + feathers it over the original glyphs, so any
/// background texture survives — no flat-box artifact) plus a
/// contrast-appropriate text color from glyph analysis.
struct OverlayLineStyle: Equatable, Sendable {
  /// Ring-mean background color — retained for text-contrast fallback.
  var background: LineColor
  var text: LineColor
  /// PNG of the captured pixels around the line (expanded past the glyphs),
  /// downsampled — the blur-inpainting source.
  var backdrop: Data?
  /// Where `backdrop` maps on the frame (normalized, top-left origin).
  var backdropBox: CGRect?
}

// MARK: - OverlayLine

/// A recognized line together with whatever translation is currently known.
/// `translated == nil` means the line is still in flight. `box` is top-left
/// origin, 0–1 normalized to the captured frame.
struct OverlayLine: Equatable, Identifiable, Sendable {
  let id: UUID
  var box: CGRect
  var sourceText: String
  var translated: String?
  /// Sampled native-look colors; nil falls back to the chip styling.
  var style: OverlayLineStyle?
  /// Number of source rows `box` spans; >1 for sentences stitched from wrapped
  /// lines, so the renderer wraps the text instead of drawing one giant row.
  var rowCount = 1
  /// True when `box` covers a block of stitched vertical CJK columns, so the
  /// renderer lays the translation out vertically (top-to-bottom, right-to-left).
  var isVerticalBlock = false
  /// Source character size for a vertical block (a column's width, 0–1
  /// normalized), so the renderer can match the original font scale.
  var verticalCharScale: CGFloat = 0
}
