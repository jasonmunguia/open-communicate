import CoreGraphics
import Foundation

/// Samples the captured frame behind each recognized line for native-look
/// rendering. Two products per line: (1) a backdrop crop of the line's own
/// pixels (expanded past the glyph box) that the renderer blurs and feathers
/// over the original text — background texture and gradients survive, so
/// there is no flat-box artifact on any background, photos included; and
/// (2) a contrast-appropriate text color from glyph-pixel analysis.
///
/// Pure CoreGraphics; runs off the main actor inside the capture pipeline.
/// Each line costs one small downsampled draw for analysis plus one
/// downsampled crop encode for the backdrop, both memoized by the capture
/// loop so only changed lines pay.
enum LineStyleSampler {

  // MARK: Internal

  static func styles(for lines: [OCRResult.Line], in image: CGImage) -> [OverlayLineStyle?] {
    lines.map { style(for: $0, in: image) }
  }

  // MARK: Private

  /// Downsample budget per line — keeps per-line cost constant regardless of
  /// how large the source box is.
  private static let sampleExtent = 48

  /// Minimum luminance separation between sampled text and background; below
  /// it the glyph sample is distrusted and black/white is used instead.
  private static let contrastFloor = 0.28

  /// Height cap (pixels) for the backdrop crop — it gets blurred anyway, so
  /// encoding it small keeps the per-tick cost trivial.
  private static let backdropMaxHeight: CGFloat = 96

  /// Single-line sampling — exposed so the capture loop can re-sample only the
  /// lines whose text or frame actually changed and reuse memoized styles for
  /// the rest.
  static func style(for line: OCRResult.Line, in image: CGImage) -> OverlayLineStyle? {
    let width = CGFloat(image.width)
    let height = CGFloat(image.height)
    guard width > 0, height > 0 else { return nil }

    // Line box in pixels (top-left origin — OCR boxes and CGImage space agree).
    let box = CGRect(
      x: line.boundingBoxNormalized.minX * width,
      y: line.boundingBoxNormalized.minY * height,
      width: line.boundingBoxNormalized.width * width,
      height: line.boundingBoxNormalized.height * height
    )
    // The ring around the box is the background sample; pad relative to text
    // height so small UI labels still get a few pixels of surroundings.
    let pad = max(3, box.height * 0.3)
    let expanded = box.insetBy(dx: -pad, dy: -pad)
      .intersection(CGRect(x: 0, y: 0, width: width, height: height))
    guard expanded.width >= 4, expanded.height >= 4 else { return nil }

    guard let crop = image.cropping(to: expanded) else { return nil }

    // Downsample the crop to a fixed budget and read RGBA8 pixels.
    let scale = min(1, CGFloat(sampleExtent) / max(expanded.width, expanded.height))
    let w = max(8, Int(expanded.width * scale))
    let h = max(8, Int(expanded.height * scale))
    guard
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else { return nil }
    context.interpolationQuality = .low
    context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let base = context.data else { return nil }
    let pixels = base.bindMemory(to: UInt8.self, capacity: w * h * 4)

    // The inner (text) box mapped into downsample coordinates.
    let innerX0 = Int((box.minX - expanded.minX) / expanded.width * CGFloat(w))
    let innerX1 = Int((box.maxX - expanded.minX) / expanded.width * CGFloat(w))
    let innerY0 = Int((box.minY - expanded.minY) / expanded.height * CGFloat(h))
    let innerY1 = Int((box.maxY - expanded.minY) / expanded.height * CGFloat(h))

    var ringSum = (r: 0.0, g: 0.0, b: 0.0)
    var ringCount = 0
    var inner = [(r: Double, g: Double, b: Double)]()
    inner.reserveCapacity(w * h / 2)

    for y in 0 ..< h {
      for x in 0 ..< w {
        let offset = (y * w + x) * 4
        let r = Double(pixels[offset]) / 255
        let g = Double(pixels[offset + 1]) / 255
        let b = Double(pixels[offset + 2]) / 255
        if x >= innerX0, x < innerX1, y >= innerY0, y < innerY1 {
          inner.append((r, g, b))
        } else {
          ringSum.r += r; ringSum.g += g; ringSum.b += b
          ringCount += 1
        }
      }
    }
    guard ringCount >= 8, inner.count >= 4 else { return nil }

    let n = Double(ringCount)
    let mean = (r: ringSum.r / n, g: ringSum.g / n, b: ringSum.b / n)
    let background = LineColor(red: mean.r, green: mean.g, blue: mean.b)

    // Glyph color: the quartile of inner pixels farthest from the background
    // is dominated by the strokes; average it. (The rest is the inter-glyph
    // background, which sits near the ring mean.)
    let ranked = inner.sorted { lhs, rhs in
      distance(lhs, from: mean) > distance(rhs, from: mean)
    }
    let strokes = ranked.prefix(max(4, ranked.count / 4))
    let k = Double(strokes.count)
    var text = LineColor(
      red: strokes.reduce(0) { $0 + $1.r } / k,
      green: strokes.reduce(0) { $0 + $1.g } / k,
      blue: strokes.reduce(0) { $0 + $1.b } / k
    )
    // Anti-aliasing pulls the sampled stroke color toward the background; when
    // the separation is weak, black/white by background luminance reads better.
    if abs(text.luminance - background.luminance) < contrastFloor {
      text = background.luminance > 0.5 ? .black : .white
    }

    // Backdrop: the line's own pixels, expanded past the glyphs so the
    // renderer's blur + feather zone lies outside the text and blends into
    // the true surroundings with no visible boundary.
    var backdrop: Data?
    var backdropBox: CGRect?
    let blurPad = min(48, max(6, box.height * 0.6))
    let blurRect = box.insetBy(dx: -blurPad, dy: -blurPad)
      .intersection(CGRect(x: 0, y: 0, width: width, height: height))
    if blurRect.width >= 4, blurRect.height >= 4, let blurCrop = image.cropping(to: blurRect) {
      let downscale = min(1, backdropMaxHeight / blurRect.height)
      let bw = max(8, Int(blurRect.width * downscale))
      let bh = max(8, Int(blurRect.height * downscale))
      if
        let space = CGColorSpace(name: CGColorSpace.sRGB),
        let backdropContext = CGContext(
          data: nil,
          width: bw,
          height: bh,
          bitsPerComponent: 8,
          bytesPerRow: bw * 4,
          space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
      {
        backdropContext.interpolationQuality = .medium
        backdropContext.draw(blurCrop, in: CGRect(x: 0, y: 0, width: bw, height: bh))
        backdrop = backdropContext.makeImage()?.pngData
        backdropBox = CGRect(
          x: blurRect.minX / width,
          y: blurRect.minY / height,
          width: blurRect.width / width,
          height: blurRect.height / height
        )
      }
    }

    return OverlayLineStyle(
      background: background,
      text: text,
      backdrop: backdrop,
      backdropBox: backdropBox
    )
  }

  private static func distance(
    _ pixel: (r: Double, g: Double, b: Double),
    from mean: (r: Double, g: Double, b: Double)
  ) -> Double {
    let dr = pixel.r - mean.r
    let dg = pixel.g - mean.g
    let db = pixel.b - mean.b
    return dr * dr + dg * dg + db * db
  }
}
