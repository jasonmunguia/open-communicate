// axprobe — v3 milestone-1 feasibility probe for AX-first screen translation.
//
// Read-only Accessibility (AX) tree probing of a running app: extracts every
// visible text element's string, screen-coordinate bounding box, and whatever
// font/color attributes the app exposes (AXAttributedStringForRange), plus
// scroll-area geometry/position and an observer mode that logs AX notification
// latency during live scrolling.
//
// Build:  swiftc -O tools/axprobe.swift -o axprobe
// Usage:  axprobe trust
//         axprobe list
//         axprobe walk <bundle-id-or-app-name> [--json]
//         axprobe observe <bundle-id-or-app-name> <seconds>
//
// The one non-read operation: for Chromium/Electron apps the AX tree is only
// materialized when an assistive client announces itself, so `walk` sets the
// app-level AXManualAccessibility attribute to true first (the mechanism
// Electron documents for exactly this) and sets it back to false afterwards.
// No clicking, scrolling, or screenshots.

import AppKit
import ApplicationServices
import Foundation

// MARK: - Small AX helpers

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
  return error == .success ? value : nil
}

func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
  attribute(element, name) as? String
}

func rect(of element: AXUIElement) -> CGRect? {
  if let value = attribute(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID() {
    var rect = CGRect.zero
    if AXValueGetValue(value as! AXValue, .cgRect, &rect) { return rect }
  }
  // Some apps expose only AXPosition + AXSize.
  guard
    let posValue = attribute(element, "AXPosition"), CFGetTypeID(posValue) == AXValueGetTypeID(),
    let sizeValue = attribute(element, "AXSize"), CFGetTypeID(sizeValue) == AXValueGetTypeID()
  else { return nil }
  var origin = CGPoint.zero
  var size = CGSize.zero
  guard
    AXValueGetValue(posValue as! AXValue, .cgPoint, &origin),
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
  else { return nil }
  return CGRect(origin: origin, size: size)
}

func children(of element: AXUIElement) -> [AXUIElement] {
  guard let value = attribute(element, "AXChildren") as? [AnyObject] else { return [] }
  return value.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
}

/// Union of all active displays in CG/AX top-left-origin coordinates.
func displayBounds() -> CGRect {
  var count: UInt32 = 0
  var ids = [CGDirectDisplayID](repeating: 0, count: 16)
  CGGetActiveDisplayList(16, &ids, &count)
  var union = CGRect.null
  for index in 0 ..< Int(count) {
    union = union.union(CGDisplayBounds(ids[index]))
  }
  return union
}

func findApp(_ query: String) -> NSRunningApplication? {
  let apps = NSWorkspace.shared.runningApplications
  let lowered = query.lowercased()
  return apps.first { $0.bundleIdentifier?.lowercased() == lowered }
    ?? apps.first { ($0.localizedName ?? "").lowercased() == lowered }
    ?? apps.first { ($0.localizedName ?? "").lowercased().contains(lowered) }
}

// MARK: - Font / color extraction

struct TextStyle {
  var fontName: String?
  var fontSize: Double?
  var foreground: String?
  var background: String?
}

func hexColor(_ raw: AnyObject) -> String? {
  guard CFGetTypeID(raw) == CGColor.typeID else { return nil }
  let color = raw as! CGColor
  guard
    let converted = color.converted(
      to: CGColorSpace(name: CGColorSpace.sRGB)!,
      intent: .defaultIntent,
      options: nil
    ),
    let parts = converted.components, parts.count >= 3
  else { return nil }
  return String(format: "#%02X%02X%02X", Int(parts[0] * 255), Int(parts[1] * 255), Int(parts[2] * 255))
}

/// Try the AXAttributedStringForRange parameterized attribute — the only AX
/// channel that carries font + color. Support varies wildly by app.
func textStyle(of element: AXUIElement, textLength: Int) -> TextStyle? {
  var range = CFRange(location: 0, length: min(textLength, 32))
  guard let param = AXValueCreate(.cfRange, &range) else { return nil }
  var out: CFTypeRef?
  let error = AXUIElementCopyParameterizedAttributeValue(
    element,
    "AXAttributedStringForRange" as CFString,
    param,
    &out
  )
  guard error == .success, let out, CFGetTypeID(out) == CFAttributedStringGetTypeID() else { return nil }
  let attributed = out as! NSAttributedString
  guard attributed.length > 0 else { return nil }
  let attributes = attributed.attributes(at: 0, effectiveRange: nil)

  var style = TextStyle()
  for (key, value) in attributes {
    switch key.rawValue {
    case "AXFont":
      if let dict = value as? [String: Any] {
        style.fontName = dict["AXFontName"] as? String ?? dict["AXFontFamily"] as? String
        style.fontSize = (dict["AXFontSize"] as? NSNumber)?.doubleValue
      }
    case "AXForegroundColor":
      style.foreground = hexColor(value as AnyObject)
    case "AXBackgroundColor":
      style.background = hexColor(value as AnyObject)
    default:
      break
    }
  }
  if style.fontName == nil, style.fontSize == nil, style.foreground == nil { return nil }
  return style
}

// MARK: - Walk

struct WalkStats {
  var visited = 0
  var textElements = 0
  var textWithFrame = 0
  var textWithFont = 0
  var textWithColor = 0
  var totalCharacters = 0
  var offscreenText = 0
  var roles = [String: Int]()
  var scrollAreas = [(frame: CGRect, value: Double?)]()
}

let textRoles: Set<String> = ["AXStaticText", "AXTextField", "AXTextArea", "AXLink", "AXHeading", "AXButton", "AXMenuItem", "AXCell", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXComboBox"]

func walk(app: AXUIElement, appName: String, json: Bool) -> WalkStats {
  var stats = WalkStats()
  let screen = displayBounds()
  let deadline = Date().addingTimeInterval(25)
  let maxElements = 40000
  var stack: [(AXUIElement, Int)] = [(app, 0)]

  while let (element, depth) = stack.popLast() {
    if stats.visited >= maxElements || Date() > deadline {
      FileHandle.standardError.write("WALK_TRUNCATED visited=\(stats.visited)\n".data(using: .utf8)!)
      break
    }
    stats.visited += 1
    let role = stringAttribute(element, "AXRole") ?? "?"
    stats.roles[role, default: 0] += 1

    let frame = rect(of: element)

    if role == "AXScrollArea" {
      var scrollValue: Double?
      if
        let bar = attribute(element, "AXVerticalScrollBar"),
        CFGetTypeID(bar) == AXUIElementGetTypeID(),
        let value = attribute(bar as! AXUIElement, "AXValue") as? NSNumber
      {
        scrollValue = value.doubleValue
      }
      stats.scrollAreas.append((frame ?? .null, scrollValue))
    }

    // A text-bearing element: prefer AXValue, fall back to title/description.
    let text = (attribute(element, "AXValue") as? String)
      ?? stringAttribute(element, "AXTitle")
      ?? stringAttribute(element, "AXDescription")
    if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, textRoles.contains(role) {
      let visible = frame.map { $0.intersects(screen) && $0.width > 1 && $0.height > 1 } ?? false
      if visible {
        stats.textElements += 1
        stats.totalCharacters += text.count
        if frame != nil { stats.textWithFrame += 1 }
        let style = textStyle(of: element, textLength: text.count)
        if style?.fontName != nil || style?.fontSize != nil { stats.textWithFont += 1 }
        if style?.foreground != nil { stats.textWithColor += 1 }
        if json {
          var record: [String: Any] = [
            "role": role,
            "text": String(text.prefix(100)),
            "chars": text.count,
          ]
          if let frame {
            record["frame"] = [Int(frame.minX), Int(frame.minY), Int(frame.width), Int(frame.height)]
          }
          if let style {
            record["font"] = style.fontName ?? NSNull()
            record["size"] = style.fontSize ?? NSNull()
            record["fg"] = style.foreground ?? NSNull()
            record["bg"] = style.background ?? NSNull()
          }
          if
            let data = try? JSONSerialization.data(withJSONObject: record),
            let line = String(data: data, encoding: .utf8)
          {
            print(line)
          }
        }
      } else if frame != nil {
        stats.offscreenText += 1
      }
    }

    if depth < 90 {
      for child in children(of: element).reversed() {
        stack.append((child, depth + 1))
      }
    }
  }
  return stats
}

// MARK: - Observer

final class ObserverLog {
  var events = [(time: Double, name: String, role: String)]()
  var lastEvent: Double = 0
}

let observerLog = ObserverLog()

func observe(pid: pid_t, appElement: AXUIElement, seconds: Double) {
  var observer: AXObserver?
  let callback: AXObserverCallback = { _, element, notification, _ in
    let now = CFAbsoluteTimeGetCurrent()
    let role = stringAttribute(element, "AXRole") ?? "?"
    let delta = observerLog.lastEvent == 0 ? 0 : (now - observerLog.lastEvent) * 1000
    observerLog.lastEvent = now
    observerLog.events.append((now, notification as String, role))
    print(String(format: "EVENT +%.1fms %@ on %@", delta, notification as String, role))
  }
  guard AXObserverCreate(pid, callback, &observer) == .success, let observer else {
    print("OBSERVER_CREATE_FAILED")
    return
  }

  // Find scroll areas (bounded walk) and register on them + their scrollbars
  // + all windows + the app element.
  var targets = [AXUIElement]()
  var stack: [(AXUIElement, Int)] = [(appElement, 0)]
  var visited = 0
  while let (element, depth) = stack.popLast() {
    visited += 1
    if visited > 8000 || targets.count >= 24 { break }
    let role = stringAttribute(element, "AXRole") ?? "?"
    if role == "AXScrollArea" {
      targets.append(element)
      if
        let bar = attribute(element, "AXVerticalScrollBar"),
        CFGetTypeID(bar) == AXUIElementGetTypeID()
      {
        targets.append(bar as! AXUIElement)
      }
    }
    if role == "AXWindow" { targets.append(element) }
    if depth < 40 {
      for child in children(of: element).reversed() { stack.append((child, depth + 1)) }
    }
  }
  targets.append(appElement)

  let notifications = ["AXValueChanged", "AXLayoutChanged", "AXCreated", "AXUIElementDestroyed"]
  var registered = 0
  for target in targets {
    for name in notifications where AXObserverAddNotification(observer, target, name as CFString, nil) == .success {
      registered += 1
    }
  }
  print("OBSERVING targets=\(targets.count) registrations=\(registered) for \(Int(seconds))s — scroll the app now")

  CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
  CFRunLoopRunInMode(.defaultMode, seconds, false)

  let deltas = zip(observerLog.events.dropFirst(), observerLog.events).map { ($0.time - $1.time) * 1000 }
  let median = deltas.sorted(by: <).dropFirst(deltas.count / 2).first ?? 0
  print("SUMMARY events=\(observerLog.events.count) medianGapMs=\(String(format: "%.1f", median))")
}

// MARK: - Main

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
  print("usage: axprobe trust | list | walk <app> [--json] | observe <app> <seconds>")
  exit(2)
}

switch arguments[1] {
case "trust":
  let trusted = AXIsProcessTrusted()
  print("AXIsProcessTrusted: \(trusted)")
  exit(trusted ? 0 : 1)

case "list":
  for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
    print("\(app.processIdentifier)\t\(app.bundleIdentifier ?? "?")\t\(app.localizedName ?? "?")")
  }
  exit(0)

case "walk", "observe":
  guard arguments.count >= 3, let app = findApp(arguments[2]) else {
    print("APP_NOT_FOUND \(arguments.count >= 3 ? arguments[2] : "")")
    exit(3)
  }
  guard AXIsProcessTrusted() else {
    print("NOT_TRUSTED — this process lacks Accessibility permission")
    exit(4)
  }
  let element = AXUIElementCreateApplication(app.processIdentifier)

  // Chromium/Electron only materialize their AX tree for assistive clients;
  // AXManualAccessibility is Electron's documented switch. Harmless elsewhere
  // (fails with .attributeUnsupported). Reverted after the walk.
  AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  Thread.sleep(forTimeInterval: 1.0)

  if arguments[1] == "walk" {
    let stats = walk(app: element, appName: app.localizedName ?? "?", json: arguments.contains("--json"))
    let scrolls = stats.scrollAreas.map { area in
      ["frame": [Int(area.frame.minX), Int(area.frame.minY), Int(area.frame.width), Int(area.frame.height)],
       "value": area.value ?? -1]
    }
    let summary: [String: Any] = [
      "app": app.localizedName ?? "?",
      "visited": stats.visited,
      "textElements": stats.textElements,
      "textWithFrame": stats.textWithFrame,
      "textWithFont": stats.textWithFont,
      "textWithColor": stats.textWithColor,
      "offscreenText": stats.offscreenText,
      "totalCharacters": stats.totalCharacters,
      "scrollAreas": scrolls,
      "topRoles": stats.roles.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key):\($0.value)" },
    ]
    if
      let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
      let line = String(data: data, encoding: .utf8)
    {
      print("SUMMARY \(line)")
    }
  } else {
    let seconds = arguments.count >= 4 ? Double(arguments[3]) ?? 10 : 10
    observe(pid: app.processIdentifier, appElement: element, seconds: seconds)
  }

  AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanFalse)
  exit(0)

default:
  print("unknown command \(arguments[1])")
  exit(2)
}
