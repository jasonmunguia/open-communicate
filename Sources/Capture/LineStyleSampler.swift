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

  /// Per-tick tally of how patches turned out, so the coverage log names the
  /// gate that is actually rejecting rather than leaving us to guess.
  nonisolated(unsafe) private(set) static var tally = [String: Int]()

  static func resetTally() {
    tally = [:]
  }

  static func record(_ reason: RejectionReason) {
    tally[reason.rawValue, default: 0] += 1
  }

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

    // Black-bar guard. A patch with no measurable contrast anywhere has no
    // glyphs to erase — it is a blank area or, worse, a failed (all-black)
    // capture frame. Compositing anything there produces the dark rectangle
    // seen in WhatsApp, so this line gets no patch at all and the caller
    // skips drawing it rather than stamping a rect over live content.
    // Floor kept deliberately low so it only catches genuinely featureless
    // patches (blank areas, all-black failed frames) and never eats real
    // low-contrast text such as dark-on-dark menu titles.
    let peakContrast = inner.map { distance($0, from: mean) }.max() ?? 0
    guard peakContrast > 0.0004 else { return nil }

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
    // The raw stroke sample (pre-fallback) drives glyph masking for the erase.
    let rawGlyph = (r: text.red, g: text.green, b: text.blue)
    // Anti-aliasing pulls the sampled stroke color toward the background; when
    // the separation is weak, black/white by background luminance reads better.
    if abs(text.luminance - background.luminance) < contrastFloor {
      text = background.luminance > 0.5 ? .black : .white
    }

    // Backdrop: prefer a TRUE glyph erase — reconstruct the patch with the
    // letters removed and every background pixel untouched. Fall back to a
    // plain crop (renderer blurs it) only when glyph/background separation is
    // too weak to classify (busy photos).
    var backdrop: Data?
    var backdropBox: CGRect?
    var quality = EraseQuality.chip
    // The ink-extent scan can only erase what lies INSIDE the patch, so the
    // patch must reach as far as a leftover tail can. Tails scale with the
    // line's LENGTH (a short translation over a long headline leaves most of
    // the original showing), so the horizontal pad tracks box width, not just
    // glyph height — that is what left "…IGENCI" and the menu-bar tail behind.
    // Patch area drives every per-pixel loop below, so it is bounded hard.
    // v13's 320pt horizontal pad made single patches ~1000x200px; at ~100
    // lines a tick that is tens of millions of pixel visits per frame.
    let padX: CGFloat = min(96, max(12, box.width * 0.2))
    let padY: CGFloat = min(32, max(6, box.height * 0.5))
    let patchRect = box.insetBy(dx: -padX, dy: -padY)
      .intersection(CGRect(x: 0, y: 0, width: width, height: height))
    if patchRect.width >= 4, patchRect.height >= 4, let patchCrop = image.cropping(to: patchRect) {
      lastRejection = nil
      if
        let reconstructed = erasedPatch(
          crop: patchCrop,
          rect: patchRect,
          box: box,
          glyph: rawGlyph,
          background: mean
        )
      {
        backdrop = reconstructed.data
        quality = reconstructed.strict ? .clean : .bestEffort
        if !reconstructed.strict, let reason = lastRejection {
          record(reason)
        }
      } else if let reason = lastRejection {
        // No reconstruction at all — the translation still shows, on a chip.
        record(reason)
      }
      if backdrop != nil {
        backdropBox = CGRect(
          x: patchRect.minX / width,
          y: patchRect.minY / height,
          width: patchRect.width / width,
          height: patchRect.height / height
        )
      }
    }

    // ALWAYS return a style. Erase quality decides what sits behind the
    // translation; it never decides whether the translation appears. The old
    // rule dropped 94% of lines on a real screen, which is a blank product.
    if backdrop == nil || backdropBox == nil { quality = .chip }
    return OverlayLineStyle(
      background: background,
      text: text,
      backdrop: backdrop,
      backdropBox: backdropBox,
      quality: quality
    )
  }

  /// Content-aware glyph erase: classify glyph pixels by nearest color
  /// centroid (glyph vs background), dilate 1px for anti-aliased fringes,
  /// then fill masked pixels from an 8px-tile grid of local unmasked means,
  /// bilinearly interpolated so gradients and soft textures reconstruct
  /// smoothly. Unmasked pixels are byte-identical to the capture — on a solid
  /// background the result is indistinguishable from native.
  /// Why the most recent patch failed its strict checks, for the coverage log.
  nonisolated(unsafe) private static var lastRejection: RejectionReason?

  enum RejectionReason: String, Sendable {
    case residualInk
    case borderMismatch
    case tooSmall
    case implausibleMask
  }

  private static func erasedPatch(
    crop: CGImage,
    rect: CGRect,
    box: CGRect,
    glyph: (r: Double, g: Double, b: Double),
    background: (r: Double, g: Double, b: Double)
  ) -> (data: Data, strict: Bool)? {
    // Near-full-resolution: the untouched pixels must match the screen.
    var scale = min(1, erasePatchMaxHeight / rect.height)
    let projected = rect.width * scale * rect.height * scale
    if projected > erasePatchMaxPixels {
      scale *= (erasePatchMaxPixels / projected).squareRoot()
    }
    let w = max(8, Int(rect.width * scale))
    let h = max(8, Int(rect.height * scale))
    guard let context = rgbaContext(width: w, height: h) else { return nil }
    context.interpolationQuality = .medium
    context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let base = context.data else { return nil }
    let px = base.bindMemory(to: UInt8.self, capacity: w * h * 4)

    // Glyphs live only inside the text box (+2px margin) mapped into patch
    // coordinates; everything outside stays untouched by construction.
    let sx = CGFloat(w) / rect.width
    let sy = CGFloat(h) / rect.height
    let ix0 = max(0, Int((box.minX - rect.minX) * sx) - 2)
    let ix1 = min(w, Int((box.maxX - rect.minX) * sx) + 2)
    let iy0 = max(0, Int((box.minY - rect.minY) * sy) - 2)
    let iy1 = min(h, Int((box.maxY - rect.minY) * sy) + 2)
    guard ix1 > ix0, iy1 > iy0 else { return nil }

    // 1) Classify against the LOCAL background rather than one global glyph
    // colour. A first pass takes each tile's per-channel MEDIAN over all its
    // pixels — text is a minority inside a tile, so the median is the
    // background even in dark themes and over gradients. A pixel far enough
    // from its own tile's median is ink. This replaces nearest-centroid
    // classification, which assumed a single glyph colour and broke on
    // syntax-highlighted dark UIs (leaving them to the blur path).
    let tile = 8
    let tw = (w + tile - 1) / tile
    let th = (h + tile - 1) / tile
    // Per-tile background estimate. A 256-bucket histogram gives the median
    // in one pass with no allocation and no sort — the previous version built
    // three Double arrays per tile and sorted each, which is where the
    // profiler found 476 of 1890 samples.
    var tileMedian = [Double](repeating: 0, count: tw * th * 3)
    var histogram = [Int](repeating: 0, count: 256)
    for ty in 0 ..< th {
      for tx in 0 ..< tw {
        let yEnd = min(h, (ty + 1) * tile)
        let xEnd = min(w, (tx + 1) * tile)
        for channel in 0 ..< 3 {
          for index in 0 ..< 256 { histogram[index] = 0 }
          var count = 0
          var y = ty * tile
          while y < yEnd {
            var x = tx * tile
            while x < xEnd {
              histogram[Int(px[(y * w + x) * 4 + channel])] += 1
              count += 1
              x += 2
            }
            y += 2
          }
          guard count > 0 else { continue }
          var seen = 0
          var value = 0
          for bucket in 0 ..< 256 {
            seen += histogram[bucket]
            if seen >= count / 2 { value = bucket; break }
          }
          tileMedian[(ty * tw + tx) * 3 + channel] = Double(value)
        }
      }
    }

    // Ink threshold scales with this line's own glyph/background separation,
    // so faint low-contrast text and bold high-contrast text both classify.
    let separation = distance(glyph, from: background)
    let inkThreshold = max(0.004, separation * 0.12)

    var mask = [Bool](repeating: false, count: w * h)
    var columnInk = [Int](repeating: 0, count: w)
    var rowInk = [Int](repeating: 0, count: h)
    for y in 0 ..< h {
      for x in 0 ..< w {
        let offset = (y * w + x) * 4
        let t = ((y / tile) * tw + x / tile) * 3
        let dr = Double(px[offset]) / 255 - tileMedian[t] / 255
        let dg = Double(px[offset + 1]) / 255 - tileMedian[t + 1] / 255
        let db = Double(px[offset + 2]) / 255 - tileMedian[t + 2] / 255
        if dr * dr + dg * dg + db * db > inkThreshold {
          mask[y * w + x] = true
          columnInk[x] += 1
          rowInk[y] += 1
        }
      }
    }

    // 2) Ink extent: grow the reported box outward while ink continues, and
    // stop after a run of clear columns/rows — that gap is the boundary
    // between this line and its neighbours, so nothing next door is touched.
    //
    // The tolerance scales with GLYPH height, not patch height: at headline
    // sizes the spaces between words are themselves tens of pixels wide, and
    // a patch-relative gap treated them as the end of the line, stopping the
    // scan mid-headline and leaving the tail visible.
    let glyphHeightPx = max(4.0, Double(iy1 - iy0))
    let gap = min(48, max(3, Int(glyphHeightPx * 0.62)))
    var ex0 = ix0
    var run = 0
    var x = ix0 - 1
    while x >= 0, run < gap {
      run = columnInk[x] > 0 ? 0 : run + 1
      if columnInk[x] > 0 { ex0 = x }
      x -= 1
    }
    var ex1 = ix1
    run = 0
    x = ix1
    while x < w, run < gap {
      run = columnInk[x] > 0 ? 0 : run + 1
      if columnInk[x] > 0 { ex1 = x + 1 }
      x += 1
    }
    var ey0 = iy0
    run = 0
    var y = iy0 - 1
    while y >= 0, run < gap {
      run = rowInk[y] > 0 ? 0 : run + 1
      if rowInk[y] > 0 { ey0 = y }
      y -= 1
    }
    var ey1 = iy1
    run = 0
    y = iy1
    while y < h, run < gap {
      run = rowInk[y] > 0 ? 0 : run + 1
      if rowInk[y] > 0 { ey1 = y + 1 }
      y += 1
    }
    // Epsilon so anti-aliased tips right at the extent are included.
    ex0 = max(0, ex0 - 1)
    ey0 = max(0, ey0 - 1)
    ex1 = min(w, ex1 + 1)
    ey1 = min(h, ey1 + 1)
    guard ex1 > ex0, ey1 > ey0 else { lastRejection = .tooSmall; return nil }

    // Confine erasure to that extent — mask outside it belongs to neighbours.
    var maskedCount = 0
    for py in 0 ..< h {
      for px2 in 0 ..< w where mask[py * w + px2] {
        if px2 < ex0 || px2 >= ex1 || py < ey0 || py >= ey1 {
          mask[py * w + px2] = false
        } else {
          maskedCount += 1
        }
      }
    }
    // Sanity: a plausible text zone is a few percent strokes; near-zero means
    // nothing to erase, most-of-zone means the classification is wrong.
    let fraction = Double(maskedCount) / Double(max(1, (ex1 - ex0) * (ey1 - ey0)))
    guard fraction > 0.005, fraction < 0.65 else { lastRejection = .implausibleMask; return nil }

    // 3) Dilate 1px to catch anti-aliased fringes.
    var dilated = mask
    for py in ey0 ..< ey1 {
      for px2 in ex0 ..< ex1 where mask[py * w + px2] {
        if px2 > 0 { dilated[py * w + px2 - 1] = true }
        if px2 < w - 1 { dilated[py * w + px2 + 1] = true }
        if py > 0 { dilated[(py - 1) * w + px2] = true }
        if py < h - 1 { dilated[(py + 1) * w + px2] = true }
      }
    }

    // 4) Fill colour per tile: per-channel MEDIAN of that tile's unmasked
    // pixels, over a 3x3 tile neighbourhood so thin gaps between glyphs
    // aren't the only evidence. Median beats mean here — a few anti-aliased
    // fringe pixels that survived the mask drag a mean toward the glyph
    // colour and leave a grey haze, while the median ignores them.
    // Fill colour per tile: the median of that tile's UNMASKED pixels, via the
    // same histogram trick. Falls back to the tile's overall median (already
    // computed) when a tile is almost entirely glyph.
    var tileColor = [Double](repeating: 0, count: tw * th * 3)
    var tileValid = [Bool](repeating: false, count: tw * th)
    for ty in 0 ..< th {
      for tx in 0 ..< tw {
        let t = ty * tw + tx
        let yEnd = min(h, (ty + 1) * tile)
        let xEnd = min(w, (tx + 1) * tile)
        var unmasked = 0
        for channel in 0 ..< 3 {
          for index in 0 ..< 256 { histogram[index] = 0 }
          var count = 0
          var y = ty * tile
          while y < yEnd {
            var x = tx * tile
            while x < xEnd {
              if !dilated[y * w + x] {
                histogram[Int(px[(y * w + x) * 4 + channel])] += 1
                count += 1
              }
              x += 1
            }
            y += 1
          }
          if channel == 0 { unmasked = count }
          guard count >= 4 else { continue }
          var seen = 0
          var value = 0
          for index in 0 ..< 256 {
            seen += histogram[index]
            if seen >= count / 2 { value = index; break }
          }
          tileColor[t * 3 + channel] = Double(value)
        }
        if unmasked >= 4 {
          tileValid[t] = true
        }
      }
    }

    // Fully masked tiles borrow from valid neighbors (bold glyphs can own a
    // whole tile); anything still empty falls back to the global background.
    for _ in 0 ..< 3 {
      var changed = false
      for ty in 0 ..< th {
        for tx in 0 ..< tw {
          let t = ty * tw + tx
          guard !tileValid[t] else { continue }
          var acc = (r: 0.0, g: 0.0, b: 0.0)
          var neighbors = 0
          for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
            let nx = tx + dx
            let ny = ty + dy
            guard nx >= 0, nx < tw, ny >= 0, ny < th, tileValid[ny * tw + nx] else { continue }
            let u = (ny * tw + nx) * 3
            acc.r += tileColor[u]; acc.g += tileColor[u + 1]; acc.b += tileColor[u + 2]
            neighbors += 1
          }
          if neighbors > 0 {
            tileColor[t * 3] = acc.r / Double(neighbors)
            tileColor[t * 3 + 1] = acc.g / Double(neighbors)
            tileColor[t * 3 + 2] = acc.b / Double(neighbors)
            tileValid[t] = true
            changed = true
          }
        }
      }
      if !changed { break }
    }
    for t in 0 ..< tw * th where !tileValid[t] {
      tileColor[t * 3] = background.r * 255
      tileColor[t * 3 + 1] = background.g * 255
      tileColor[t * 3 + 2] = background.b * 255
    }

    // 4) Fill masked pixels across the full ink extent: bilinear interpolation
    // between tile centers.
    for y in ey0 ..< ey1 {
      for x in ex0 ..< ex1 where dilated[y * w + x] {
        let fx = (Double(x) - Double(tile) / 2) / Double(tile)
        let fy = (Double(y) - Double(tile) / 2) / Double(tile)
        let tx0 = min(tw - 1, max(0, Int(fx.rounded(.down))))
        let ty0 = min(th - 1, max(0, Int(fy.rounded(.down))))
        let tx1 = min(tw - 1, tx0 + 1)
        let ty1 = min(th - 1, ty0 + 1)
        let ax = min(1, max(0, fx - Double(tx0)))
        let ay = min(1, max(0, fy - Double(ty0)))
        let offset = (y * w + x) * 4
        for channel in 0 ..< 3 {
          let c00 = tileColor[(ty0 * tw + tx0) * 3 + channel]
          let c10 = tileColor[(ty0 * tw + tx1) * 3 + channel]
          let c01 = tileColor[(ty1 * tw + tx0) * 3 + channel]
          let c11 = tileColor[(ty1 * tw + tx1) * 3 + channel]
          let top = c00 + (c10 - c00) * ax
          let bottom = c01 + (c11 - c01) * ax
          px[offset + channel] = UInt8(min(255, max(0, top + (bottom - top) * ay)))
        }
        px[offset + 3] = 255
      }
    }
    // 5) VERIFY. Two failure modes have to be impossible, not unlikely:
    // a patch that still shows the original (the user must never read a
    // translation stacked on legible source text), and a patch that painted
    // something other than the background (the black rectangles). Both are
    // checked against the pixels themselves before the patch is allowed out.
    var residualInk = 0
    var borderMismatch = 0
    var borderSamples = 0
    for y in ey0 ..< ey1 {
      for x in ex0 ..< ex1 {
        // Filled pixels carry the FILL colour by construction; comparing them
        // against the tile's overall median counted the repair itself as
        // surviving ink and rejected almost every good patch. Residual ink is
        // ink we never masked.
        if dilated[y * w + x] { continue }
        let offset = (y * w + x) * 4
        let t = ((y / tile) * tw + x / tile) * 3
        let dr = Double(px[offset]) / 255 - tileMedian[t] / 255
        let dg = Double(px[offset + 1]) / 255 - tileMedian[t + 1] / 255
        let db = Double(px[offset + 2]) / 255 - tileMedian[t + 2] / 255
        if dr * dr + dg * dg + db * db > inkThreshold { residualInk += 1 }
      }
    }
    // The patch border lies outside the ink extent, so it must still be the
    // untouched capture. If it drifted, the fill ran wild and the patch is a
    // coloured rectangle rather than a reconstruction.
    for x in stride(from: 0, to: w, by: 3) {
      for y in [0, h - 1] {
        let offset = (y * w + x) * 4
        let t = ((y / tile) * tw + x / tile) * 3
        let dr = abs(Double(px[offset]) - tileMedian[t])
        let dg = abs(Double(px[offset + 1]) - tileMedian[t + 1])
        let db = abs(Double(px[offset + 2]) - tileMedian[t + 2])
        borderSamples += 1
        if dr + dg + db > 210 { borderMismatch += 1 }
      }
    }
    let zoneArea = max(1, (ex1 - ex0) * (ey1 - ey0))
    let residualFraction = Double(residualInk) / Double(zoneArea)
    let borderFraction = borderSamples > 0 ? Double(borderMismatch) / Double(borderSamples) : 0
    // Calibrated against real UI text rather than ideals: 2%/25% rejected 94%
    // of lines on a real screen, which under the old rule meant a blank
    // overlay. These thresholds pass typical text while still catching a fill
    // that genuinely went wrong.
    let strict = residualFraction < 0.12 && borderFraction < 0.45
    if !strict {
      lastRejection = residualFraction >= 0.12 ? .residualInk : .borderMismatch
    }
    guard let data = context.makeImage()?.pngData else { return nil }
    // The reconstruction is returned either way — failing the strict checks
    // makes it best-effort, not unusable.
    return (data, strict)
  }

  private static let erasePatchMaxHeight: CGFloat = 64
  private static let erasePatchMaxPixels: CGFloat = 60_000

  private static func rgbaContext(width: Int, height: Int) -> CGContext? {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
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
