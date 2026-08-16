import AppKit
import ApplicationServices
import ComposableArchitecture
import DependenciesMacros
import Foundation

// MARK: - AXReadResult

/// Text read straight from the Accessibility (AX) tree of the app under the
/// overlay region — OCR-shaped so the rest of the pipeline can't tell the
/// difference. AX gives exact strings and geometry with no recognition cost;
/// it gives nothing about appearance (fonts/colors stay pixel-sampled).
struct AXReadResult: Sendable {
  var pid: pid_t
  var bundleID: String
  /// Visible text lines, boxes normalized (top-left origin) to the region —
  /// the same space OCR results use for the captured frame.
  var lines: [OCRResult.Line]
  var visibleChars: Int
  /// Text elements outside the region (the rest of the scroll content the
  /// tree exposes) — fuel for below-the-fold cache warming.
  var offscreenTexts: [String]
}

// MARK: - AXTargetApp

/// The app owning the topmost window under the overlay region — resolved via
/// the window list ONLY, zero AX contact, so verdict checks never trip
/// Electron's screen-reader detection.
struct AXTargetApp: Sendable {
  var pid: pid_t
  var bundleID: String
}

// MARK: - AXReaderClient

@DependencyClient
struct AXReaderClient {
  /// Resolves the app under `region` without touching its AX tree.
  var targetApp: @Sendable (_ region: CGRect) async -> AXTargetApp?
  /// Reads the AX tree of the app owning the topmost window under `region`
  /// (AppKit global coordinates, bottom-left origin). Returns nil when the
  /// process lacks Accessibility permission, no window is under the region,
  /// or the tree yields nothing. Sets Electron's AXManualAccessibility and
  /// records the pid so the bridge can be released later.
  var readLines: @Sendable (_ region: CGRect) async -> AXReadResult?
  /// Clears AXManualAccessibility on one app — used the moment an OCR verdict
  /// makes its tree unnecessary, so the app drops screen-reader mode.
  var releaseBridge: @Sendable (_ pid: pid_t) async -> Void
  /// Clears AXManualAccessibility on every app this session touched — called
  /// when the live session ends.
  var releaseAllBridges: @Sendable () async -> Void
}

// MARK: - AXVerdictMemory

/// Session memory of the per-app AX-vs-OCR decision. Once an app is judged
/// (AX tree rich enough vs. the OCR pass), the verdict sticks for the app
/// session so ticks don't pay for double reads.
actor AXVerdictMemory {
  static let shared = AXVerdictMemory()

  private var verdicts = [String: Bool]()
  /// PIDs where AXManualAccessibility was set — Electron apps that currently
  /// believe a screen reader is attached; released when no longer needed.
  private var bridgedPIDs = Set<pid_t>()

  func verdict(for bundleID: String) -> Bool? {
    verdicts[bundleID]
  }

  func set(_ useAX: Bool, for bundleID: String) {
    verdicts[bundleID] = useAX
  }

  func noteBridged(_ pid: pid_t) {
    bridgedPIDs.insert(pid)
  }

  func removeBridged(_ pid: pid_t) {
    bridgedPIDs.remove(pid)
  }

  func drainBridged() -> [pid_t] {
    let all = Array(bridgedPIDs)
    bridgedPIDs.removeAll()
    return all
  }
}

// MARK: - DependencyKey

extension AXReaderClient: DependencyKey {
  static let liveValue = AXReaderClient(
    targetApp: { region in
      guard let cgRegion = await cgSpace(region) else { return nil }
      guard let owner = topmostApp(under: cgRegion) else { return nil }
      return AXTargetApp(pid: owner.pid, bundleID: owner.bundleID)
    },
    readLines: { region in
      // Accessibility is a separate TCC grant from Screen Recording. Prompt
      // once; until granted every read returns nil and OCR carries the load.
      guard await AXTrust.check() else { return nil }
      guard let cgRegion = await cgSpace(region) else { return nil }
      guard let owner = topmostApp(under: cgRegion) else { return nil }
      await AXVerdictMemory.shared.noteBridged(owner.pid)
      return readTree(pid: owner.pid, bundleID: owner.bundleID, region: cgRegion)
    },
    releaseBridge: { pid in
      setManualAccessibility(false, pid: pid)
      await AXVerdictMemory.shared.removeBridged(pid)
    },
    releaseAllBridges: {
      for pid in await AXVerdictMemory.shared.drainBridged() {
        setManualAccessibility(false, pid: pid)
      }
    }
  )
}

/// AppKit rect (bottom-left origin) → CG/AX space (top-left origin).
private func cgSpace(_ region: CGRect) async -> CGRect? {
  let primaryHeight = await MainActor.run {
    NSScreen.screens.first?.frame.height ?? 0
  }
  guard primaryHeight > 0, region.width > 4, region.height > 4 else { return nil }
  return CGRect(
    x: region.minX,
    y: primaryHeight - region.maxY,
    width: region.width,
    height: region.height
  )
}

private func setManualAccessibility(_ enabled: Bool, pid: pid_t) {
  let app = AXUIElementCreateApplication(pid)
  AXUIElementSetAttributeValue(
    app,
    "AXManualAccessibility" as CFString,
    enabled ? kCFBooleanTrue : kCFBooleanFalse
  )
}

extension DependencyValues {
  var axReader: AXReaderClient {
    get { self[AXReaderClient.self] }
    set { self[AXReaderClient.self] = newValue }
  }
}

// MARK: - AXTrust

private enum AXTrust {
  @MainActor static var prompted = false

  static func check() async -> Bool {
    await MainActor.run {
      if AXIsProcessTrusted() { return true }
      if !prompted {
        prompted = true
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
      }
      return false
    }
  }
}

// MARK: - Window lookup

/// The app owning the topmost normal-level window under the region's center
/// (our own overlay windows are excluded by pid).
private func topmostApp(under region: CGRect) -> (pid: pid_t, bundleID: String)? {
  guard
    let windows = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]]
  else { return nil }
  let center = CGPoint(x: region.midX, y: region.midY)
  let ownPID = ProcessInfo.processInfo.processIdentifier

  for window in windows {
    guard
      let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
      let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
      let bounds = window[kCGWindowBounds as String] as? [String: CGFloat]
    else { continue }
    let frame = CGRect(
      x: bounds["X"] ?? 0,
      y: bounds["Y"] ?? 0,
      width: bounds["Width"] ?? 0,
      height: bounds["Height"] ?? 0
    )
    guard frame.contains(center) || frame.intersects(region) else { continue }
    let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid.\(pid)"
    return (pid, bundleID)
  }
  return nil
}

// MARK: - Tree walk

private let axTextRoles: Set<String> = [
  "AXStaticText", "AXTextField", "AXTextArea", "AXLink", "AXHeading",
  "AXButton", "AXMenuItem", "AXCell", "AXPopUpButton", "AXCheckBox",
  "AXRadioButton", "AXComboBox",
]

private func readTree(pid: pid_t, bundleID: String, region: CGRect) -> AXReadResult? {
  let app = AXUIElementCreateApplication(pid)
  // Chromium/Electron materialize their AX tree only for assistive clients;
  // AXManualAccessibility is the documented switch. Idempotent, cheap, and a
  // no-op (attribute unsupported) everywhere else.
  AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

  var visible = [OCRResult.Line]()
  var offscreen = [String]()
  var seen = Set<String>()
  var visibleChars = 0
  var visited = 0
  let deadline = Date().addingTimeInterval(1.5)
  var stack: [(AXUIElement, Int)] = [(app, 0)]

  while let (element, depth) = stack.popLast() {
    visited += 1
    if visited > 20000 || visible.count >= 400 || Date() > deadline { break }

    let role = axString(element, "AXRole") ?? ""

    if axTextRoles.contains(role) {
      let text = (axValue(element, "AXValue") as? String)
        ?? axString(element, "AXTitle")
        ?? axString(element, "AXDescription")
      if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if let frame = axRect(element), frame.width > 1, frame.height > 1 {
          let intersection = frame.intersection(region)
          let coverage = intersection.isNull
            ? 0
            : (intersection.width * intersection.height) / (frame.width * frame.height)
          if coverage >= 0.5 {
            // Dedupe nested duplicates (a cell and its inner static text often
            // both report the same string at the same place).
            let key = "\(text)|\(Int(frame.minX))|\(Int(frame.minY))"
            if !seen.contains(key) {
              seen.insert(key)
              let box = CGRect(
                x: (frame.minX - region.minX) / region.width,
                y: (frame.minY - region.minY) / region.height,
                width: frame.width / region.width,
                height: frame.height / region.height
              )
              visible.append(OCRResult.Line(
                boundingBoxNormalized: clamp01(box),
                text: text,
                rowCount: estimatedRows(chars: text.count, box: frame)
              ))
              visibleChars += text.count
            }
          } else if offscreen.count < 250, text.count >= 3, !seen.contains(text) {
            seen.insert(text)
            offscreen.append(text)
          }
        }
      }
    }

    if depth < 90 {
      for child in axChildren(element).reversed() {
        stack.append((child, depth + 1))
      }
    }
  }

  guard !visible.isEmpty || !offscreen.isEmpty else { return nil }
  // Tree order roughly follows the document; sorting by position makes line
  // identity stable across ticks (the renderer reuses lines by text).
  visible.sort {
    let a = $0.boundingBoxNormalized
    let b = $1.boundingBoxNormalized
    return abs(a.minY - b.minY) < 0.004 ? a.minX < b.minX : a.minY < b.minY
  }
  return AXReadResult(
    pid: pid,
    bundleID: bundleID,
    lines: visible,
    visibleChars: visibleChars,
    offscreenTexts: offscreen
  )
}

/// AX exposes no font metrics here, so row count is estimated from the box's
/// aspect: a paragraph twice as tall as its single-line height reads as two
/// rows. chars·h/w approximates (rows)² for typical glyph aspect ratios.
private func estimatedRows(chars: Int, box: CGRect) -> Int {
  guard box.width > 0, box.height > 0, chars > 2 else { return 1 }
  let rows = (Double(chars) * 0.5 * box.height / box.width).squareRoot().rounded()
  return min(8, max(1, Int(rows)))
}

private func clamp01(_ rect: CGRect) -> CGRect {
  let x = min(max(rect.minX, 0), 1)
  let y = min(max(rect.minY, 0), 1)
  return CGRect(
    x: x,
    y: y,
    width: min(max(rect.width, 0.001), 1 - x),
    height: min(max(rect.height, 0.001), 1 - y)
  )
}

// MARK: - Small AX helpers

private func axValue(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

private func axString(_ element: AXUIElement, _ name: String) -> String? {
  axValue(element, name) as? String
}

private func axRect(_ element: AXUIElement) -> CGRect? {
  guard let value = axValue(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
  var rect = CGRect.zero
  return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
}

private func axChildren(_ element: AXUIElement) -> [AXUIElement] {
  guard let value = axValue(element, "AXChildren") as? [AnyObject] else { return [] }
  return value.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
}
