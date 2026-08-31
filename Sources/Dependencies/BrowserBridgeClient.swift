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

// MARK: - BrowserWindowRef

/// One window as the browser's own scripting bridge sees it. `index` is the
/// position in the app's window list — the handle every command targets, so a
/// command reaches the tab the user is actually looking at in THAT window
/// rather than whatever happens to be frontmost.
struct BrowserWindowRef: Equatable, Sendable {
  var index: Int
  /// Frame in CG space, when the browser exposes `bounds`. Arc does NOT —
  /// its scripting dictionary is a subset of Chrome's — so this is optional
  /// and correlation falls back to the window title.
  var frame: CGRect?
  /// Window title, which on Arc matches CGWindowList's kCGWindowName exactly
  /// and is therefore the reliable correlation key there.
  var title: String?
  /// Arc exposes both of these; they let us skip hidden windows cheaply even
  /// when frame correlation is unavailable.
  var visible: Bool?
  var minimized: Bool?
  /// Whether the activeTab specifier chain resolves for this window.
  var reachable: Bool
}

// MARK: - BrowserCapabilities

/// What a given browser's scripting dictionary actually supports. Chromium
/// lineage does NOT imply Chrome's dictionary: Arc omits `bounds` entirely.
/// Probed once per browser per session and logged, so the next unknown
/// browser is diagnosable from the log instead of a live session.
struct BrowserCapabilities: Equatable, Sendable {
  var windowCount = 0
  var bounds = false
  var title = false
  var visible = false
  var minimized = false
  var activeTab = false

  /// How windows will be matched to the on-screen inventory.
  var matchStrategy: String {
    if bounds { return "bounds" }
    if title { return "title" }
    return "order"
  }

  var summary: String {
    "windows=\(windowCount) bounds=\(bounds) title=\(title) visible=\(visible) minimized=\(minimized) activeTab=\(activeTab)"
  }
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

  /// The model is usable but needs the user's one-time click to download, which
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
  var collect: @Sendable (_ bundleID: String, _ window: Int, _ limit: Int) async -> BrowserPage?
  /// Writes translations into their nodes, preserving markup and surrounding
  /// whitespace. Returns how many landed.
  var apply: @Sendable (_ bundleID: String, _ window: Int, _ translations: [Int: String]) async -> Int = { _, _, _ in 0 }
  /// Restores every original string and forgets them. Exact by construction:
  /// the runtime kept the original text, not a re-translation.
  var revert: @Sendable (_ bundleID: String, _ window: Int) async -> Void
  /// Whether the page changed since the last collect (scroll, SPA re-render,
  /// lazy load), so a pass only runs when there is something to do.
  var isDirty: @Sendable (_ bundleID: String, _ window: Int) async -> Bool = { _, _ in false }

  /// Kick off an availability probe for the pair (async in the page).
  var engineProbe: @Sendable (_ bundleID: String, _ window: Int, _ source: String, _ target: String) async -> Void
  /// Current engine state — polled, because Chromium's execute cannot await.
  var engineStatus: @Sendable (_ bundleID: String, _ window: Int) async -> BrowserEngineStatus = { _, _ in .init() }
  /// Show the one-time enablement card. Its button click is the user gesture
  /// the model download requires.
  var enginePrompt: @Sendable (
    _ bundleID: String,
    _ window: Int,
    _ source: String,
    _ target: String,
    _ language: String
  ) async -> Bool = { _, _, _, _, _ in false }
  /// Start an in-page translation run with the browser engine.
  var engineTranslate: @Sendable (
    _ bundleID: String,
    _ window: Int,
    _ work: [(id: Int, text: String)]
  ) async -> Bool = { _, _, _ in false }
  /// Poll the running engine job.
  var engineJob: @Sendable (_ bundleID: String, _ window: Int) async -> BrowserEngineJob = { _, _ in .init() }
  /// Every window the browser's scripting bridge exposes, with its frame.
  /// Windows visible on screen but ABSENT here cannot be reached and must be
  /// left to the overlay.
  var listWindows: @Sendable (_ bundleID: String) async -> ([BrowserWindowRef], BrowserCapabilities) = { _ in
    ([], BrowserCapabilities())
  }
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

  /// Windows translated in-page, keyed by CoreGraphics window number so
  /// ownership is per WINDOW: two windows of the same browser can be in
  /// different states, and the overlay excludes exactly the ones DOM mode
  /// actually reached.
  private var owned = [CGWindowID: (bundleID: String, windowIndex: Int)]()
  private var unavailable = Set<String>()

  func claim(windowID: CGWindowID, bundleID: String, windowIndex: Int) {
    owned[windowID] = (bundleID, windowIndex)
    unavailable.remove(bundleID)
  }

  func markUnavailable(_ bundleID: String) {
    unavailable.insert(bundleID)
    for (id, entry) in owned where entry.bundleID == bundleID { owned[id] = nil }
  }

  func release(windowID: CGWindowID) {
    owned[windowID] = nil
  }

  func releaseAll() {
    owned.removeAll()
  }

  /// Window numbers the overlay must not paint.
  func ownedWindowIDs() -> Set<CGWindowID> {
    Set(owned.keys)
  }

  /// Everything to revert: one entry per translated tab.
  func ownedTabs() -> [(bundleID: String, windowIndex: Int)] {
    Array(owned.values)
  }

  func isUnavailable(_ bundleID: String) -> Bool {
    unavailable.contains(bundleID)
  }
}

// MARK: - DependencyKey

extension BrowserBridgeClient: DependencyKey {
  static let liveValue = BrowserBridgeClient(
    collect: { bundleID, window, limit in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "collect", limit: limit, windowIndex: window),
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
    apply: { bundleID, window, translations in
      guard !translations.isEmpty else { return 0 }
      let pairs = translations.map { ["i": $0.key, "x": $0.value] }
      guard
        let payload = try? JSONSerialization.data(withJSONObject: pairs),
        let payloadString = String(data: payload, encoding: .utf8),
        let output = await BrowserRuntime.run(
          bundleID: bundleID,
          command: "apply",
          payload: payloadString,
          windowIndex: window
        ),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return 0 }
      return json["applied"] as? Int ?? 0
    },
    revert: { bundleID, window in
      _ = await BrowserRuntime.run(bundleID: bundleID, command: "revert", windowIndex: window)
    },
    isDirty: { bundleID, window in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "status", windowIndex: window),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return true }
      // No runtime installed yet reads as dirty: there is work to do.
      return (json["dirty"] as? Bool) ?? true
    },
    engineProbe: { bundleID, window, source, target in
      let payload = "{\"source\":\"\(source)\",\"target\":\"\(target)\"}"
      _ = await BrowserRuntime.run(
        bundleID: bundleID, command: "engineProbe", payload: payload, windowIndex: window
      )
    },
    engineStatus: { bundleID, window in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "engineStatus", windowIndex: window),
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
    enginePrompt: { bundleID, window, source, target, language in
      let escapedLanguage = language.replacingOccurrences(of: "\"", with: "")
      let payload = "{\"source\":\"\(source)\",\"target\":\"\(target)\",\"language\":\"\(escapedLanguage)\"}"
      guard
        let output = await BrowserRuntime.run(
          bundleID: bundleID, command: "enginePrompt", payload: payload, windowIndex: window
        ),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      return json["shown"] as? Bool ?? false
    },
    engineTranslate: { bundleID, window, work in
      let items = work.map { ["i": $0.id, "t": $0.text] as [String: Any] }
      guard
        let payload = try? JSONSerialization.data(withJSONObject: items),
        let payloadString = String(data: payload, encoding: .utf8),
        let output = await BrowserRuntime.run(
          bundleID: bundleID, command: "engineTranslate", payload: payloadString, windowIndex: window
        ),
        let data = output.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return false }
      return json["started"] as? Bool ?? false
    },
    engineJob: { bundleID, window in
      guard
        let output = await BrowserRuntime.run(bundleID: bundleID, command: "engineJob", windowIndex: window),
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
    },
    listWindows: { bundleID in
      await BrowserRuntime.listWindows(bundleID: bundleID)
    }
  )
}

// MARK: - BrowserRuntimePermission

/// Whether this app may script other apps (Apple Events / Automation). This
/// is a SEPARATE TCC grant from Screen Recording and Accessibility, and as a
/// menu-bar agent the consent prompt is easy to miss — a denied or pending
/// grant silently disables DOM mode, so the state is logged rather than
/// inferred.
enum BrowserRuntimePermission {
  static func describe() -> String {
    var target = AEAddressDesc()
    let bundleID = "company.thebrowser.Browser"
    var status: OSStatus = -1
    bundleID.withCString { pointer in
      status = OSStatus(AECreateDesc(
        typeApplicationBundleID,
        pointer,
        strlen(pointer),
        &target
      ))
    }
    guard status == noErr else { return "unknown" }
    defer { AEDisposeDesc(&target) }
    // askUserIfNeeded false: never prompt from a background poll.
    let permission = AEDeterminePermissionToAutomateTarget(
      &target, typeWildCard, typeWildCard, false
    )
    switch permission {
    case noErr: return "granted"
    case OSStatus(errAEEventNotPermitted): return "DENIED"
    case OSStatus(procNotFound): return "target-not-running"
    case -1744: return "not-yet-asked"
    default: return "status\(permission)"
    }
  }
}

// MARK: - BrowserRuntime

/// Injects the in-page runtime through JXA. Chromium's AppleScript `execute`
/// runs JavaScript in the active tab; the payload goes through a temp file so
/// no escaping games are needed for large scripts.
private enum BrowserRuntime {

  /// Every window the browser's scripting bridge exposes. Pure JXA — no page
  /// injection — so it is safe to call on a browser we may not translate.
  /// Every window the browser's scripting bridge exposes, plus the capability
  /// set discovered while asking. Pure JXA property reads — no page injection
  /// — and EVERY property access is wrapped, because an unsupported property
  /// throws rather than returning nil and would otherwise abort the script.
  static func listWindows(bundleID: String) async -> ([BrowserWindowRef], BrowserCapabilities) {
    guard let appName = ChromiumBrowsers.byBundleID[bundleID] else { return ([], BrowserCapabilities()) }
    let host = """
    function safe(fn, dflt) {
      try { var v = fn(); return (v === undefined || v === null) ? dflt : v; }
      catch (e) { return dflt; }
    }
    var app = Application(\(jsonQuoted(appName)));
    // Assume running if the property is unsupported, rather than writing the
    // browser off — Arc's dictionary omits things Chrome's has.
    if (!safe(function () { return app.running(); }, true)) { throw new Error('not running'); }
    var ws = safe(function () { return app.windows; }, []);
    var count = safe(function () { return ws.length; }, 0);
    var caps = {
      count: count, bounds: false, title: false,
      visible: false, minimized: false, activeTab: false
    };
    var out = [];
    for (var i = 0; i < count; i++) {
      var w = ws[i];
      var b = safe(function () {
        var r = w.bounds();
        return { x: r.x, y: r.y, w: r.width, h: r.height };
      }, null);
      var title = safe(function () { return w.title(); }, null);
      if (title === null) { title = safe(function () { return w.name(); }, null); }
      var vis = safe(function () { return w.visible(); }, null);
      var mini = safe(function () { return w.minimized(); }, null);
      // activeTab must be used as a SPECIFIER CHAIN, never called as
      // activeTab() — the latter throws on Arc.
      var tabOK = safe(function () { return typeof w.activeTab.title() === 'string'; }, false);
      if (b !== null) { caps.bounds = true; }
      if (title !== null) { caps.title = true; }
      if (vis !== null) { caps.visible = true; }
      if (mini !== null) { caps.minimized = true; }
      if (tabOK) { caps.activeTab = true; }
      out.push({ index: i, b: b, title: title, visible: vis, minimized: mini, tab: tabOK });
    }
    JSON.stringify({ caps: caps, windows: out });
    """
    guard
      let output = await withCheckedContinuation({ (continuation: CheckedContinuation<String?, Never>) in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(returning: runHost(host))
        }
      }),
      let data = output.data(using: .utf8),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return ([], BrowserCapabilities()) }

    let rawCaps = json["caps"] as? [String: Any] ?? [:]
    let capabilities = BrowserCapabilities(
      windowCount: rawCaps["count"] as? Int ?? 0,
      bounds: rawCaps["bounds"] as? Bool ?? false,
      title: rawCaps["title"] as? Bool ?? false,
      visible: rawCaps["visible"] as? Bool ?? false,
      minimized: rawCaps["minimized"] as? Bool ?? false,
      activeTab: rawCaps["activeTab"] as? Bool ?? false
    )

    let refs: [BrowserWindowRef] = (json["windows"] as? [[String: Any]] ?? []).compactMap { entry in
      guard let index = entry["index"] as? Int else { return nil }
      var frame: CGRect?
      if let b = entry["b"] as? [String: CGFloat] {
        frame = CGRect(
          x: b["x"] ?? 0, y: b["y"] ?? 0,
          width: b["w"] ?? 0, height: b["h"] ?? 0
        )
      }
      return BrowserWindowRef(
        index: index,
        frame: frame,
        title: entry["title"] as? String,
        visible: entry["visible"] as? Bool,
        minimized: entry["minimized"] as? Bool,
        reachable: entry["tab"] as? Bool ?? false
      )
    }
    return (refs, capabilities)
  }

  static func run(
    bundleID: String,
    command: String,
    payload: String = "[]",
    limit: Int = 400,
    windowIndex: Int = 0
  ) async -> String? {
    guard let appName = ChromiumBrowsers.byBundleID[bundleID] else { return nil }
    guard let template = source else { return nil }

    let script = template
      .replacingOccurrences(of: "'__CMD__'", with: "'\(command)'")
      .replacingOccurrences(of: "__LIMIT__", with: String(limit))
      .replacingOccurrences(of: "__PAYLOAD__", with: payload)

    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(
          returning: execute(script: script, appName: appName, windowIndex: windowIndex)
        )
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

  private static func execute(script: String, appName: String, windowIndex: Int) -> String? {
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
    function safe(fn, dflt) {
      try { var v = fn(); return (v === undefined || v === null) ? dflt : v; }
      catch (e) { return dflt; }
    }
    var app = Application(\(jsonQuoted(appName)));
    // Every property is wrapped: Arc's dictionary is a SUBSET of Chrome's, so
    // an unsupported property throws rather than returning nil. Default to
    // "assume it is running" so a browser that omits `running` still works.
    if (!safe(function () { return app.running(); }, true)) { throw new Error('not running'); }
    var windows = app.windows;
    var count = safe(function () { return windows.length; }, 0);
    if (count <= \(windowIndex)) { throw new Error('window out of range'); }
    // The tab the user is looking at IN THIS WINDOW. Targeting windows[0]
    // translated whichever tab happened to be frontmost, which is how a
    // Google Meet tab got translated while the visible Spanish page did not.
    var result = windows[\(windowIndex)].activeTab.execute({ javascript: payload });
    result;
    """
    guard (try? host.write(to: jxaURL, atomically: true, encoding: .utf8)) != nil else { return nil }
    return runScriptFile(jxaURL, describing: appName)
  }

  /// Runs a JXA source string with no payload file (used by listWindows).
  private static func runHost(_ host: String) -> String? {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("sc-list-\(UUID().uuidString).js")
    defer { try? FileManager.default.removeItem(at: url) }
    guard (try? host.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
    return runScriptFile(url, describing: "window list")
  }

  private static func runScriptFile(_ jxaURL: URL, describing appName: String) -> String? {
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
    // A blocking read here is how DOM mode could hang forever: if macOS is
    // showing an Automation consent prompt, osascript simply never returns.
    // Bound it, kill it, and say so.
    let deadline = Date().addingTimeInterval(4)
    while process.isRunning, Date() < deadline {
      usleep(20_000)
    }
    if process.isRunning {
      process.terminate()
      Log.capture.error(
        "DOM mode: osascript timed out after 4s for \(appName, privacy: .public) — Automation consent may be pending; falling back to the overlay"
      )
      return nil
    }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    Log.capture.error(
      "osascript \(appName, privacy: .public): exit \(process.terminationStatus, privacy: .public), \(data.count, privacy: .public) bytes out, \(errorData.count, privacy: .public) bytes err"
    )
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
