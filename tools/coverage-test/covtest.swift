import CoreGraphics
import Foundation

struct CoveredRegion {
  var rect: CGRect
  var occluders: [CGRect]

  func contains(_ point: CGPoint) -> Bool {
    guard rect.contains(point) else { return false }
    return !occluders.contains { $0.contains(point) }
  }
}

func uncoveredFraction(of covered: [CoveredRegion]) -> CGFloat {
  guard !covered.isEmpty else { return 1 }
  let columns = 32
  let rows = 20
  var uncovered = 0
  for row in 0 ..< rows {
    for column in 0 ..< columns {
      let point = CGPoint(
        x: (CGFloat(column) + 0.5) / CGFloat(columns),
        y: (CGFloat(row) + 0.5) / CGFloat(rows)
      )
      if !covered.contains(where: { $0.contains(point) }) { uncovered += 1 }
    }
  }
  return CGFloat(uncovered) / CGFloat(columns * rows)
}

// a real working arrangement, normalized to a 1728x1117 screen.
// z-order front->back: Code, WhatsApp, Arc. Arc is the AX source.
let screenW: CGFloat = 1728, screenH: CGFloat = 1117
func norm(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
  CGRect(x: x / screenW, y: y / screenH, width: w / screenW, height: h / screenH)
}
let code     = norm(980, 33, 754, 1032)   // order 0 (front)
let whatsapp = norm(0,   33, 961, 875)    // order 1
let arc      = norm(0,   33, 1165, 1031)  // order 2 (back, AX source)

var failures = 0
func expect(_ cond: Bool, _ label: String) {
  if cond { print("ok   \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

// A point in the middle of WhatsApp's window, which lies inside Arc's rect.
let inWhatsApp = CGPoint(x: 480 / screenW, y: 470 / screenH)
// A point in Arc that nothing covers (below WhatsApp's bottom edge, left of Code).
let inArcOnly = CGPoint(x: 480 / screenW, y: 980 / screenH)

// FIXED behaviour: Arc's claim excludes windows stacked in front of it.
let fixed = [CoveredRegion(rect: arc, occluders: [code, whatsapp])]
expect(!fixed.contains { $0.contains(inWhatsApp) },
       "WhatsApp region NOT covered by Arc's AX claim (so OCR reads it)")
expect(fixed.contains { $0.contains(inArcOnly) },
       "Arc's own visible region IS still covered (no double translation)")

// OLD behaviour, for contrast: whole-rect claim swallowed WhatsApp.
let old = [CoveredRegion(rect: arc, occluders: [])]
expect(old.contains { $0.contains(inWhatsApp) },
       "old whole-rect claim did cover WhatsApp (the bug this fixes)")

// Inverse arrangement: B behind A must still be covered by A's claim.
let behind = CGPoint(x: 300 / screenW, y: 300 / screenH)
let bBehindA = [CoveredRegion(rect: arc, occluders: [])]  // nothing in front
expect(bBehindA.contains { $0.contains(behind) },
       "a window BEHIND the AX source is covered (inverse case)")

// Uncovered fraction must rise once the occluded area is excluded.
let fracOld = uncoveredFraction(of: old)
let fracNew = uncoveredFraction(of: fixed)
print(String(format: "uncovered fraction: old %.2f -> new %.2f", fracOld, fracNew))
expect(fracNew > fracOld, "more screen counts as uncovered, so OCR runs")
expect(fracNew > 0.05, "exceeds the 5% threshold that triggers the OCR pass")

print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
