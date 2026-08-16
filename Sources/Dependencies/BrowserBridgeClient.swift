import AppKit
import ComposableArchitecture
import DependenciesMacros
import Foundation

// MARK: - BrowserTextNode

/// One text node in a page, identified by the id the in-page runtime assigned.
struct BrowserTextNode: Equatable, Sendable {
  var id: Int
  var text: String
  /// Currently inside the viewport. Off-screen nodes are still collected so
  /// they can be pre-translated at low priority — "text you haven't scrolled
  /// to yet" is free in DOM mode.
  var inViewport: Bool
}

// MARK: - BrowserPage

struct BrowserPage: Equatable, Sendable {
  var bundleID: String
  var url: String
  var nodes: [BrowserTextNode]
}

// MARK: - BrowserEngineStatus

/// State of the browser's own on-device Translator for the current pair.
struct BrowserEngineStatus: Equatable, Sendable {
  /// Chromium 138+ exposes the Translator API at all.
  var supported = false
  /// "available" | "downloadable" | "downloading" | "unavailable" | "unknown"
  var availability = "unknown"
  /// A translator object exists and can translate right now.
  var ready = false
  /// idle | probing | awaiting-gesture | downloading | ready | error | dismissed
  var state = "idle"
  var progress = 0
  var error: String?

  /// The model is usable but needs Jason's one-time click to download, which
  /// injected JavaScript cannot supply — only a real user gesture can.
  var needsGesture: Bool {
    supported && !ready && (availability == "downloadable" || availability == "downloading")
  }
}

// MARK: - BrowserEngineJob

struct BrowserEngineJob: Equatable, Sendable {
  var done = true
  var applied = 0
  var total = 0
  var chars = 0
  var ms = 0
  /// Original -> translation, so engine output feeds the same shared cache.
  var results: [String: String] = [:]

  var charsPerSecond: Double {
    ms > 0 ? Double(chars) / (Double(ms) / 1000) : 0
  }
}

// MARK: - BrowserBridgeClient

/// Translates Chromium pages in place instead of painting over them.
///
/// The overlay has to capture pixels, recover text, erase glyphs, and chase
/// scrolling. A browser already knows its own text, so for Chromium browsers
/// we skip all of it: walk the DOM, translate the strings with the same
/// on-device pipeline, and write them back into the same text nodes. Nothing
/// is captured, nothing is drawn, and scrolling is native because it IS the
/// page.
@DependencyClient
struct BrowserBridgeClient {
  /// Text nodes not yet owned by the runtime, viewport first. Installs the
  /// runtime on first call.
  var collect: @Sendable (_ bundleID: String, _ limit: Int) async -> BrowserPage?
  /// Writes translations into their nodes, preserving markup and surrounding
  /// whitespace. Returns how many landed.
  var apply: @Sendable (_ bundleID: String, _ translations: [Int: String]) async -> Int = { _, _ in 0 }
  /// Restores every original string and forgets them. Exact by construction:
  /// the runtime kept the original text, not a re-translation.
  var revert: @Sendable (_ bundleID: String) async -> Void
  /// Whether the page changed since the last collect (scroll, SPA re-render,
  /// lazy load), so a pass only runs when there is something to do.
  var isDirty: @Sendable (_ bundleID: String) async -> Bool = { _ in false }

  /// Kick off an availability probe for the pair (async in the page).
  var engineProbe: @Sendable (_ bundleID: String, _ source: String, _ target: String) async -> Void
  /// Current engine state — polled, because Chromium's execute cannot await.
  var engineStatus: @Sendable (_ bundleID: String) async -> BrowserEngineStatus = { _ in .init() }
  /// Show the one-time enablement card. Its button click is the user gesture
  /// the model download requires.
  var enginePrompt: @Sendable (
    _ bundleID: String,
    _ source: String,
    _ target: String,
    _ language: String
  ) async -> Bool = { _, _, _, _ in false }
  /// Start an in-page translation run with the browser engine.
  var engineTranslate: @Sendable (_ bundleID: String, _ work: [(id: Int, text: String)]) async -> Bool = { _, _ in
    false
  }
  /// Poll the running engine job.
  var engineJob: @Sendable (_ bundleID: String) async -> BrowserEngineJob = { _ in .init() }
}

extension DependencyValues {
  var browserBridge: BrowserBridgeClient {
    get { self[BrowserBridgeClient.self] }
    set { self[BrowserBridgeClient.self] = newValue }
  }
}

// MARK: - Supported browsers

enum ChromiumBrowsers {
  /// Bundle id -> the name AppleScript knows the app by.
  static let byBundleID: [String: String] = [
    "company.thebrowser.Browser": "Arc",
    "com.google.Chrome": "Google Chrome",
    "com.google.Chrome.beta": "Google Chrome Beta",
    "com.brave.Browser": "Brave Browser",
    "com.microsoft.edgemac": "Microsoft Edge",
    "com.vivaldi.Vivaldi": "Vivaldi",
  ]

  static func isSupported(_ bundleID: String) -> Bool {
    byBundleID[bundleID] != nil
  }
}

// MARK: - DOMOwnership

/// Which browsers are currently translated in-page. Shared between the DOM
/// loop (which sets it) and the capture path (which must not paint those
/// windows), so ownership never has to be threaded through effect closures.
actor DOMOwnership {
  static let shared = DOMOwnership()

  private var owned = Set<String>()
  private var unavailable = Set<String>()

  func claim(_ bundleID: String) {
    owned.insert(bundleID)
    unavailable.remove(bundleID)
  }

  func markUnavailable(_ bundleID: String) {
    unavailable.insert(bundleID)
    owned.remove(bundleID)
  }

  func release(_ bundleID: String) {
    owned.remove(bundleID)
  }

  func releaseAll() {
    owned.removeAll()
  }

  func ownedBrowsers() -> Set<String> {
    owned
  }

  func isUnavailable(_ bundleID: String) -> Bool {
    unavailable.contains(bundleID)
  }
}

// MARK: - DependencyKey

extension BrowserBridgeClient: DependencyKey {
  static let liveValue = BrowserBridgeClient(
    collect: { bundleID, limit in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "collect", limit: limit),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        json["ok"] as? Bool == true
      else { return nil }
      let rawNodes = json["nodes"] as? [[String: Any]] ?? []
      let nodes: [BrowserTextNode] = rawNodes.compactMap { entry in
        guard
          let id = entry["i"] as? Int,
          let text = entry["t"] as? String,
          !text.isEmpty
        else { return nil }
        return BrowserTextNode(id: id, text: text, inViewport: (entry["v"] as? Int ?? 0) == 1)
      }
      return BrowserPage(
        bundleID: bundleID,
        url: json["url"] as? String ?? "",
        nodes: nodes
      )
    },
    apply: { bundleID, translations in
      guard !translations.isEmpty else { return 0 }
      let pairs = translations.map { ["i": $0.key, "x": $0.value] }
      guard
        let payload = try? JSONSerialization.data(withJSONObject: pairs),
        let payloadString = String(data: payload, encoding: .utf8),
        let output = await BrowserRuntime.run(
          bundleID: bundleID,
          command: "apply",
          payload: payloadString
        ),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return 0 }
      return json["applied"] as? Int ?? 0
    },
    revert: { bundleID in
      _ = await BrowserRuntime.run(bundleID: bundleID, command: "revert")
    },
    isDirty: { bundleID in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "status"),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return true }
      // No runtime installed yet reads as dirty: there is work to do.
      return (json["dirty"] as? Bool) ?? true
    },
    engineProbe: { bundleID, source, target in
      let payload = "{\"source\":\"\(source)\",\"target\":\"\(target)\"}"
      _ = await BrowserRuntime.run(bundleID: bundleID, command: "engineProbe", payload: payload)
    },
    engineStatus: { bundleID in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "engineStatus"),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return BrowserEngineStatus() }
      return BrowserEngineStatus(
        supported: json["supported"] as? Bool ?? false,
        availability: json["availability"] as? String ?? "unknown",
        ready: json["ready"] as? Bool ?? false,
        state: json["state"] as? String ?? "idle",
        progress: json["progress"] as? Int ?? 0,
        error: json["error"] as? String
      )
    },
    enginePrompt: { bundleID, source, target, language in
      let escapedLanguage = language.replacingOccurrences(of: "\"", with: "")
      let payload = "{\"source\":\"\(source)\",\"target\":\"\(target)\",\"language\":\"\(escapedLanguage)\"}"
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "enginePrompt", payload: payload),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      return json["shown"] as? Bool ?? false
    },
    engineTranslate: { bundleID, work in
      let items = work.map { ["i": $0.id, "t": $0.text] as [String: Any] }
      guard
        let payload = try? JSONSerialization.data(withJSONObject: items),
        let payloadString = String(data: payload, encoding: .utf8),
        let output = await BrowserRuntime.run(
          bundleID: bundleID, command: "engineTranslate", payload: payloadString
        ),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      return json["started"] as? Bool ?? false
    },
    engineJob: { bundleID in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "engineJob"),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let job = json["job"] as? [String: Any]
      else { return BrowserEngineJob() }
      var results = [String: String]()
      for entry in job["results"] as? [[String: Any]] ?? [] {
        guard let original = entry["t"] as? String, let translated = entry["x"] as? String else { continue }
        results[original] = translated
      }
      return BrowserEngineJob(
        done: job["done"] as? Bool ?? true,
        applied: job["applied"] as? Int ?? 0,
        total: job["total"] as? Int ?? 0,
        chars: job["chars"] as? Int ?? 0,
        ms: job["ms"] as? Int ?? 0,
        results: results
      )
    }
  )
}

// MARK: - BrowserRuntime

/// Injects the in-page runtime through JXA. Chromium's AppleScript `execute`
/// runs JavaScript in the active tab; the payload goes through a temp file so
/// no escaping games are needed for large scripts.
private enum BrowserRuntime {

  static func run(
    bundleID: String,
    command: String,
    payload: String = "[]",
    limit: Int = 400
  ) async -> String? {
    guard let appName = ChromiumBrowsers.byBundleID[bundleID] else { return nil }
    guard let template = source else { return nil }

    let script = template
      .replacingOccurrences(of: "'__CMD__'", with: "'\(command)'")
      .replacingOccurrences(of: "__LIMIT__", with: String(limit))
      .replacingOccurrences(of: "__PAYLOAD__", with: payload)

    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: execute(script: script, appName: appName))
      }
    }
  }

  // MARK: Private

  /// The runtime source, loaded once from the app bundle.
  private static let source: String? = {
    guard
      let url = Bundle.main.url(forResource: "BrowserRuntime", withExtension: "js"),
      let text = try? String(contentsOf: url, encoding: .utf8)
    else {
      Log.capture.error("BrowserRuntime.js missing from bundle — DOM mode unavailable")
      return nil
    }
    return text
  }()

  private static func execute(script: String, appName: String) -> String? {
    let directory = FileManager.default.temporaryDirectory
    let jsURL = directory.appendingPathComponent("sc-payload-\(UUID().uuidString).js")
    let jxaURL = directory.appendingPathComponent("sc-host-\(UUID().uuidString).js")
    defer {
      try? FileManager.default.removeItem(at: jsURL)
      try? FileManager.default.removeItem(at: jxaURL)
    }
    guard (try? script.write(to: jsURL, atomically: true, encoding: .utf8)) != nil else { return nil }

    // JXA host: read the payload off disk and hand it to the browser's own
    // JavaScript bridge for the active tab of the front window.
    let host = """
    ObjC.import('Foundation');
    function readFile(path) {
      return ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null));
    }
    var payload = readFile(\(jsonQuoted(jsURL.path)));
    var app = Application(\(jsonQuoted(appName)));
    if (!app.running()) { throw new Error('not running'); }
    var windows = app.windows;
    if (windows.length === 0) { throw new Error('no window'); }
    var result = windows[0].activeTab.execute({ javascript: payload });
    result;
    """
    guard (try? host.write(to: jxaURL, atomically: true, encoding: .utf8)) != nil else { return nil }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-l", "JavaScript", jxaURL.path]
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    do {
      try process.run()
    } catch {
      Log.capture.error("DOM mode: osascript launch failed: \(error.localizedDescription, privacy: .public)")
      return nil
    }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
      let message = String(data: errorData, encoding: .utf8) ?? "unknown"
      // -1743 is "not authorised to send Apple events": the one-time consent
      // prompt was declined. Falling back to the overlay is handled upstream.
      Log.capture.error(
        "DOM mode unavailable for \(appName, privacy: .public): \(message.trimmingCharacters(in: .whitespacesAndNewlines), privacy: .public)"
      )
      return nil
    }
    return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func jsonQuoted(_ value: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: [value], options: [])
    guard
      let data,
      let text = String(data: data, encoding: .utf8),
      text.count > 2
    else { return "\"\"" }
    return String(text.dropFirst().dropLast())
  }
}
