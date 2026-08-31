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
  /// Strings accepted as real on-screen text.
  var acceptedCount = 0
  /// Strings rejected as composed screen-reader announcements. A high share
  /// means this app's tree describes rather than displays — send it to OCR.
  var announcementCount = 0

  /// True when announcements dominate the candidates (WhatsApp-class trees).
  var isAnnouncementHeavy: Bool {
    let total = acceptedCount + announcementCount
    guard total >= 4 else { return false }
    return Double(announcementCount) / Double(total) >= 0.34
  }
}

// MARK: - AXTargetApp

/// The app owning the topmost window under the overlay region — resolved via
/// the window list ONLY, zero AX contact, so verdict checks never trip
/// Electron's screen-reader detection.
struct AXTargetApp: Sendable {
  var pid: pid_t
  var bundleID: String
}

// MARK: - AXWindowInfo

/// One on-screen window intersecting the capture region. `normalizedFrame` is
/// in the same 0–1 top-left space the pipeline uses for text boxes, so callers
/// never deal with CG coordinates. `order` is 0 for the frontmost window.
struct AXWindowInfo: Sendable, Equatable {
  var pid: pid_t
  var bundleID: String
  var normalizedFrame: CGRect
  var order: Int
  /// CoreGraphics window number — the stable identity used to decide which
  /// windows DOM mode owns, so ownership is per WINDOW rather than per app.
  var windowID: CGWindowID = 0
  /// Absolute frame in CG space (top-left origin), for correlating against a
  /// browser's AppleScript window list.
  var frame: CGRect = .zero
}

// MARK: - AXReaderClient

@DependencyClient
struct AXReaderClient {
  /// Resolves the app under `region` without touching its AX tree.
  var targetApp: @Sendable (_ region: CGRect) async -> AXTargetApp?
  /// Every visible window intersecting `region`, front-to-back — the input to
  /// per-window text sourcing. Window list only, zero AX contact.
  var visibleWindows: @Sendable (_ region: CGRect) async -> [AXWindowInfo] = { _ in [] }
  /// Reads ONE app's AX tree scoped to `region` (rather than whichever app
  /// happens to be frontmost), so each window on screen can be sourced from
  /// the app that actually owns it.
  var readApp: @Sendable (_ pid: pid_t, _ bundleID: String, _ region: CGRect) async -> AXReadResult?
  /// Clears AXManualAccessibility on one app — used the moment an OCR verdict
  /// makes its tree unnecessary, so the app drops screen-reader mode.
  var releaseBridge: @Sendable (_ pid: pid_t) async -> Void
  /// Clears AXManualAccessibility on every app this session touched — called
  /// when the live session ends.
  var releaseAllBridges: @Sendable () async -> Void
}

// MARK: - AXSourcePolicy

/// Apps whose AX tree is known to describe rather than display, so they are
/// pinned to OCR without probing. Catalyst (UIKit-on-Mac) apps compose
/// VoiceOver announcements on their row containers by design, which is what
/// made WhatsApp render "Message from …, 1:43 PM, Received in …" instead of
/// the visible messages. Data-driven: add bundle ids here as they turn up.
enum AXSourcePolicy {
  static let forcedOCR: Set<String> = [
    "net.whatsapp.WhatsApp",
  ]

  static func isForcedOCR(_ bundleID: String) -> Bool {
    forcedOCR.contains(bundleID)
  }
}

// MARK: - AXVerdictMemory

/// Session memory of the per-app AX-vs-OCR decision. Once an app is judged
/// (AX tree rich enough vs. the OCR pass), the verdict sticks for the app
/// session — keyed by bundle id, so focus changes, window-set changes, and
/// which app happens to be frontmost never reset it.
actor AXVerdictMemory {
  static let shared = AXVerdictMemory()

  private var verdicts = [String: Bool]()
  /// PIDs where AXManualAccessibility was set — Electron apps that currently
  /// believe a screen reader is attached; released when no longer needed.
  private var bridgedPIDs = Set<pid_t>()
  /// Apps whose decision has been logged once this session.
  private var logged = Set<String>()

  func verdict(for bundleID: String) -> Bool? {
    // The policy override wins over anything probing could conclude.
    if AXSourcePolicy.isForcedOCR(bundleID) { return false }
    return verdicts[bundleID]
  }

  func set(_ useAX: Bool, for bundleID: String) {
    guard !AXSourcePolicy.isForcedOCR(bundleID) else { return }
    verdicts[bundleID] = useAX
  }

  /// True the first time an app's decision is reported — keeps the Console
  /// line to one per app per session instead of one per tick.
  func shouldLogDecision(for bundleID: String) -> Bool {
    logged.insert(bundleID).inserted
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
    visibleWindows: { region in
      guard let cgRegion = await cgSpace(region), cgRegion.width > 0, cgRegion.height > 0 else { return [] }
      return windowsIntersecting(cgRegion).enumerated().map { index, window in
        AXWindowInfo(
          pid: window.pid,
          bundleID: window.bundleID,
          normalizedFrame: CGRect(
            x: (window.frame.minX - cgRegion.minX) / cgRegion.width,
            y: (window.frame.minY - cgRegion.minY) / cgRegion.height,
            width: window.frame.width / cgRegion.width,
            height: window.frame.height / cgRegion.height
          ),
          order: index,
          windowID: window.windowID,
          frame: window.frame
        )
      }
    },
    readApp: { pid, bundleID, region in
      // Accessibility is a separate TCC grant from Screen Recording. Prompt
      // once; until granted every read returns nil and OCR carries the load.
      guard await AXTrust.check() else { return nil }
      guard let cgRegion = await cgSpace(region) else { return nil }
      await AXVerdictMemory.shared.noteBridged(pid)
      return readTree(pid: pid, bundleID: bundleID, region: cgRegion)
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

/// Every normal-level window intersecting the region, front-to-back. Our own
/// overlay windows are excluded by pid; tiny windows (shadow helpers, status
/// popovers) are ignored so they can't claim screen area.
private func windowsIntersecting(_ region: CGRect) -> [(pid: pid_t, bundleID: String, frame: CGRect, windowID: CGWindowID)] {
  guard
    let windows = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]]
  else { return [] }
  let ownPID = ProcessInfo.processInfo.processIdentifier
  var result = [(pid: pid_t, bundleID: String, frame: CGRect, windowID: CGWindowID)]()
  // CGWindowList returns front-to-back already.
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
    guard frame.width >= 120, frame.height >= 80, frame.intersects(region) else { continue }
    let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid.\(pid)"
    let number = window[kCGWindowNumber as String] as? CGWindowID ?? 0
    result.append((pid, bundleID, frame, number))
    if result.count >= 12 { break }
  }
  return result
}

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

/// Roles that group other elements. Their AXDescription/AXLabel is usually a
/// composed screen-reader ANNOUNCEMENT ("Message from <name>, …, 1:43 PM,
/// Received in …"), not visible text, so they only contribute text when no
/// descendant produced any.
private let axContainerRoles: Set<String> = [
  "AXRow", "AXCell", "AXGroup", "AXList", "AXTable", "AXOutline",
  "AXScrollArea", "AXSplitGroup", "AXTabGroup", "AXToolbar", "AXWindow",
]

// MARK: - Announcement detection

/// Screen-reader announcement strings are composed metadata, not what's drawn
/// on screen — rendering them produces the WhatsApp failure (huge synthetic
/// sentences over the chat list). Recognized by their metadata grammar.
private func looksLikeAnnouncement(_ text: String) -> Bool {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard trimmed.count > 24 else { return false }

  // Explicit VoiceOver phrasings seen in Catalyst/UIKit apps.
  let markers = [", Received in ", "Message from ", ", Delivered", ", Read receipt", ", Unread"]
  if markers.contains(where: { trimmed.localizedCaseInsensitiveContains($0) }) { return true }

  // Generic shape: several comma-separated clauses that include a clock time
  // and/or a date — a composed summary rather than a drawn line of text.
  let clauses = trimmed.components(separatedBy: ", ")
  guard clauses.count >= 3 else { return false }
  let hasClockTime = trimmed.range(
    of: #"\b\d{1,2}:\d{2}\s?(AM|PM|am|pm)?\b"#,
    options: .regularExpression
  ) != nil
  let hasDate = trimmed.range(
    of: #"\b(January|February|March|April|May|June|July|August|September|October|November|December)\s?\d{1,2}\b"#,
    options: .regularExpression
  ) != nil
  return hasClockTime || hasDate
}

// MARK: - Walk

private struct WalkContext {
  var visible = [OCRResult.Line]()
  var offscreen = [String]()
  var seen = Set<String>()
  var visibleChars = 0
  var visited = 0
  var accepted = 0
  var rejectedAnnouncements = 0
  var deadline = Date()
  var region = CGRect.zero
  /// Prune subtrees entirely outside this (region expanded for below-fold
  /// reads) — a huge chat backlog costs nothing when it can't be seen.
  var readZone = CGRect.zero

  var budgetExhausted: Bool {
    visited > 8000 || visible.count >= 400 || Date() > deadline
  }
}

private func readTree(pid: pid_t, bundleID: String, region: CGRect) -> AXReadResult? {
  let app = AXUIElementCreateApplication(pid)
  // Chromium/Electron materialize their AX tree only for assistive clients;
  // AXManualAccessibility is the documented switch. Idempotent, cheap, and a
  // no-op (attribute unsupported) everywhere else.
  AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

  var context = WalkContext()
  context.region = region
  // 0.15s ceiling. Measured on a real 14" MacBook Pro screen the text stage was 1549ms per
  // tick against a 200ms budget — three apps at 0.35s each is already over.
  // Truncating costs a few lines at the bottom of a huge tree, not
  // correctness, and the next tick picks them up.
  context.deadline = Date().addingTimeInterval(0.15)
  context.readZone = region.insetBy(dx: -region.width * 0.5, dy: -region.height * 0.75)

  _ = visit(app, depth: 0, context: &context)

  // Final safety net: nothing announcement-shaped reaches the renderer, no
  // matter which attribute or code path produced it.
  let beforeFilter = context.visible.count
  context.visible.removeAll { looksLikeAnnouncement($0.text) }
  context.offscreen.removeAll { looksLikeAnnouncement($0) }
  if context.visible.count < beforeFilter {
    context.rejectedAnnouncements += beforeFilter - context.visible.count
  }

  guard !context.visible.isEmpty || !context.offscreen.isEmpty else { return nil }
  // Tree order roughly follows the document; sorting by position makes line
  // identity stable across ticks (the renderer reuses lines by text).
  context.visible.sort {
    let a = $0.boundingBoxNormalized
    let b = $1.boundingBoxNormalized
    return abs(a.minY - b.minY) < 0.004 ? a.minX < b.minX : a.minY < b.minY
  }
  return AXReadResult(
    pid: pid,
    bundleID: bundleID,
    lines: context.visible,
    visibleChars: context.visibleChars,
    offscreenTexts: context.offscreen,
    acceptedCount: context.accepted,
    announcementCount: context.rejectedAnnouncements
  )
}

/// Depth-first, leaf-preferring: an element contributes its own text ONLY if
/// no descendant contributed any. Returns whether this subtree yielded text.
private func visit(_ element: AXUIElement, depth: Int, context: inout WalkContext) -> Bool {
  if context.budgetExhausted { return false }
  context.visited += 1

  let frame = axRect(element)
  // Prune whole subtrees that can't be seen (AX frames of ancestors enclose
  // their children, so this is safe and is the big win on chat backlogs).
  if let frame, frame.width > 1, frame.height > 1, !frame.intersects(context.readZone) {
    return false
  }

  var descendantYielded = false
  if depth < 90 {
    for child in axChildren(element) {
      let yielded = visit(child, depth: depth + 1, context: &context)
      descendantYielded = descendantYielded || yielded
      if context.budgetExhausted { break }
    }
  }

  let role = axString(element, "AXRole") ?? ""
  guard axTextRoles.contains(role) || axContainerRoles.contains(role) else {
    return descendantYielded
  }

  // A container whose descendants already produced the real text must never
  // add its own composed label on top of them.
  if descendantYielded, axContainerRoles.contains(role) { return true }
  if descendantYielded, !axTextRoles.contains(role) { return true }

  // Prefer AXValue (what a leaf actually displays); titles and descriptions
  // are fallbacks and are where announcements live.
  let value = axValue(element, "AXValue") as? String
  let fallback = axString(element, "AXTitle") ?? axString(element, "AXDescription")
  let isFallback = value == nil
  guard
    let text = value ?? fallback,
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  else { return descendantYielded }

  // Announcement grammar is rejected wherever it comes from. Catalyst apps
  // put composed strings in AXValue too, so gating this on the fallback
  // attributes (as v6 did) let them straight through — that is why WhatsApp
  // still rendered announcements after the v6 demotion shipped.
  if looksLikeAnnouncement(text) {
    context.rejectedAnnouncements += 1
    return descendantYielded
  }
  // A container with no text-bearing descendants can still be an aggregator
  // (its label concatenates children that AX didn't expose individually).
  if isFallback, axContainerRoles.contains(role), text.count > 60 {
    context.rejectedAnnouncements += 1
    return descendantYielded
  }

  guard let frame, frame.width > 1, frame.height > 1 else { return descendantYielded }
  let intersection = frame.intersection(context.region)
  let coverage = intersection.isNull
    ? 0
    : (intersection.width * intersection.height) / (frame.width * frame.height)
  if coverage >= 0.5 {
    // Dedupe nested duplicates (a cell and its inner static text often both
    // report the same string at the same place).
    let key = "\(text)|\(Int(frame.minX))|\(Int(frame.minY))"
    if context.seen.contains(key) { return true }
    context.seen.insert(key)
    // Normalize the INTERSECTION, never the raw frame. Normalizing the raw
    // frame and clamping the result (what v7 did) *translated* a partially
    // off-region element to the screen edge instead of clipping it — that is
    // how a WhatsApp chat line ended up painted across the top of the screen
    // and how stray chips appeared in the menu-bar strip. Clipping keeps a
    // line physically where it is or discards it; it can never move.
    let box = CGRect(
      x: (intersection.minX - context.region.minX) / context.region.width,
      y: (intersection.minY - context.region.minY) / context.region.height,
      width: intersection.width / context.region.width,
      height: intersection.height / context.region.height
    )
    guard box.minX >= -0.0001, box.minY >= -0.0001, box.maxX <= 1.0001, box.maxY <= 1.0001 else {
      return descendantYielded
    }
    context.visible.append(OCRResult.Line(
      boundingBoxNormalized: box,
      text: text,
      rowCount: estimatedRows(chars: text.count, box: intersection)
    ))
    context.visibleChars += text.count
    context.accepted += 1
    return true
  } else if context.offscreen.count < 250, text.count >= 3, !context.seen.contains(text) {
    context.seen.insert(text)
    context.offscreen.append(text)
    context.accepted += 1
    return true
  }
  return descendantYielded
}

/// AX exposes no font metrics here, so row count is estimated from the box's
/// aspect: a paragraph twice as tall as its single-line height reads as two
/// rows. chars·h/w approximates (rows)² for typical glyph aspect ratios.
private func estimatedRows(chars: Int, box: CGRect) -> Int {
  guard box.width > 0, box.height > 0, chars > 2 else { return 1 }
  let rows = (Double(chars) * 0.5 * box.height / box.width).squareRoot().rounded()
  return min(8, max(1, Int(rows)))
}

// (clamp01 removed: clamping an out-of-region box moves the line instead of
// clipping it. Boxes are now produced from the region intersection, so they
// are inside 0...1 by construction.)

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
