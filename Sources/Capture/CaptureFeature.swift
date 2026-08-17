import AppKit
import ComposableArchitecture
import CoreGraphics
import Foundation
import Sharing

// MARK: - RenderableIndex

/// Source texts that currently HAVE a translation, so the capture tick knows
/// which lines are worth paying pixel-erase for. Shared through an actor
/// rather than threaded through effect closures, which cannot read live state.
actor RenderableIndex {
  static let shared = RenderableIndex()

  private var texts = Set<String>()

  func insert(_ text: String) {
    texts.insert(text)
  }

  func insert(contentsOf newTexts: some Sequence<String>) {
    texts.formUnion(newTexts)
  }

  func snapshot() -> Set<String> {
    texts
  }
}

// MARK: - CaptureFeature

@Reducer
struct CaptureFeature {

  // MARK: Internal

  enum CancelID {
    case background
    case cacheSave
    case domTranslate
    case invalidation
    case live
    case preTranslate
    case retarget
    case translation
  }

  /// Invalidation grid. Coarse enough to hash 20x a second, fine enough that a
  /// changed tile localizes to a few lines.
  enum Grid {
    static let columns = 32
    static let rows = 20
    /// Thumbnail the invalidation pass grabs — 10x10 pixels per tile.
    static let thumbWidth = columns * 10
    static let thumbHeight = rows * 10
  }

  /// Memo key for pixel-sampled styles: a line re-samples only when its text
  /// or (quantized) frame changed since the previous tick.
  struct StyleMemoKey: Hashable, Sendable {
    var text: String
    var x: Int
    var y: Int
    var w: Int
    var h: Int

    init(text: String, box: CGRect) {
      self.text = text
      x = Int(box.minX * 1000)
      y = Int(box.minY * 1000)
      w = Int(box.width * 1000)
      h = Int(box.height * 1000)
    }
  }

  /// One live capture: the screenshot (for the Window-mode blurred backdrop)
  /// plus the recognized lines.
  struct LiveCapture: Sendable {
    var imageData: Data?
    var imageSize: CGSize
    var result: OCRResult
    /// Per-line native-look colors sampled from the frame, parallel to
    /// `result.lines`. nil entries fall back to the chip styling.
    var styles = [OverlayLineStyle?]()
    /// Whether the lines came from the AX tree (fast tick) instead of OCR.
    var usedAX = false
    /// Text below/outside the fold from the AX tree — warms the translation
    /// cache so scrolled-in text paints instantly.
    var offscreenTexts = [String]()
  }

  struct TranslationCacheKey: Codable, Hashable, Sendable {
    var source: String
    var strategy: TranslationStrategy
    var target: String
    var text: String
  }

  @ObservableState
  struct State {
    var excludedWindowIDs = [CGWindowID]()
    var isCapturing = false
    var isLive = false
    var isTranslating = false
    /// The first capture of this live session is taking long enough to need
    /// explaining — practically always Vision loading a cold document model.
    /// Without it the overlay is a bare frame with a spinner and reads as broken.
    var isPreparingRecognition = false
    var lastError: String?
    /// True when a translation failed — almost always a missing on-device model.
    /// Drives the "open Settings" hint in the menu bar.
    var translationUnavailable = false
    var overlayLines = [OverlayLine]()
    /// Window-mode backdrop: the screenshot with each box blurred. Nil in
    /// In-place mode (the chips draw directly on the overlay).
    var backgroundImageData: Data?
    /// A backdrop blur is in flight. Live ticks skip queueing another while it
    /// is set, so a blur slower than the capture interval still finishes.
    var isBlurringBackground = false
    var imageSize = CGSize.zero
    /// Whether a live overlay is currently placed on screen. There's no overlay
    /// until the user selects a region/window; `dismissOverlay` clears it.
    var overlayActive = false
    /// Visual-only hide: the session keeps capturing and translating; the
    /// window just renders at alpha 0, so re-show is instant.
    var overlayHidden = false
    /// Bumped each time the overlay is (re)placed, so the window controller knows
    /// to snap to the new frame even when it's already on screen.
    var overlayPlacementID = 0
    var translationCache = [TranslationCacheKey: String]()
    /// The last detection pass UNFILTERED (noise and same-language lines
    /// included), so an instant target switch can reconsider every line —
    /// a line skipped for the old target may need rendering for the new one.
    var allDetectedLines = [OCRResult.Line]()
    var allDetectedStyles = [OverlayLineStyle?]()
    /// Target-language codes the engine has successfully translated INTO this
    /// session. Evidence gate for the model banner: once anything reached a
    /// target, that target's model is proven installed, so a failing batch is
    /// a per-line source-model gap — skip it silently (the line keeps its
    /// source text) instead of bannering the whole overlay.
    var successfulTargets = Set<String>()
    /// When the user last picked a target language — start of the
    /// pick-to-first-paint latency measurement logged on the next response.
    var targetPickedAt: Double?
    /// Browser bundle ids currently translated in the page itself (DOM mode).
    /// The overlay must not also paint these windows.
    var domOwnedBrowsers = Set<String>()
    /// Browsers where injection failed — they fall back to the overlay.
    var domUnavailable = Set<String>()

    /// Last moment each rendered line was confirmed still valid by the fast
    /// invalidation pass. Kept out of OverlayLine so refreshing it can't churn
    /// the render state. A line not confirmed within the TTL is dropped.
    var lineConfirmedAt = [UUID: Double]()

    @Shared(.overlayFrame) var overlayFrame
    @Shared(.settings) var settings
  }

  enum Action {
    case backgroundReady(Data?)
    case captureIsTakingLong
    case captureResponse(Result<LiveCapture, any Error>)
    case copyTranslationRequested
    case dismissOverlay
    case selectRegionRequested
    case fullScreenOverlayRequested
    case liveSelectRequested
    case overlayPlaced(CGRect)
    case preTranslate([String])
    case cacheLoaded([TranslationCacheKey: String])
    case cacheWarmed(key: TranslationCacheKey, translated: String)
    case setExcludedWindowIDs([CGWindowID])
    case setLive(Bool)
    case targetChanged
    case retranslateVisible
    /// Fast pass: these grid tiles changed since the last check — every line
    /// touching one is now stale and must go this frame.
    case invalidateTiles(Set<Int>)
    /// Fast pass: the window layout itself changed (move/resize/close/space),
    /// so every rendered line is suspect.
    case invalidateAll
    /// DOM mode: a browser page is now translated in place.
    case domPageTranslated(bundleID: String, nodes: Int, ms: Double)
    /// DOM mode: injection is unavailable for this browser; use the overlay.
    case domUnavailable(bundleID: String)
    /// DOM mode: fold newly translated strings into the shared cache.
    case domCacheUpdate([TranslationCacheKey: String])
    case toggleLiveRequested
    case toggleLiveOverlayRequested
    case translationCompleted
    case translationFailed(message: String, target: String)
    case translationResponse(lineID: UUID, key: TranslationCacheKey, translated: String)
  }

  @Dependency(\.axReader) var axReader
  @Dependency(\.browserBridge) var browserBridge
  @Dependency(\.continuousClock) var clock
  @Dependency(\.languageDetection) var languageDetection
  @Dependency(\.ocr) var ocr
  @Dependency(\.regionResult) var regionResult
  @Dependency(\.regionSelector) var regionSelector
  @Dependency(\.screenCapture) var screenCapture
  @Dependency(\.translation) var translation
  @Dependency(\.translationCacheStore) var translationCacheStore
  @Dependency(\.uuid) var uuid

  var body: some Reducer<State, Action> {
    Reduce { state, action in
      switch action {
      case .dismissOverlay:
        state.overlayActive = false
        state.overlayHidden = false
        state.isLive = false
        state.isCapturing = false
        state.isTranslating = false
        state.overlayLines = []
        state.allDetectedLines = []
        state.allDetectedStyles = []
        state.backgroundImageData = nil
        state.isBlurringBackground = false
        state.isPreparingRecognition = false
        state.lastError = nil
        state.translationUnavailable = false
        let ownedOnDismiss = state.domOwnedBrowsers
        state.domOwnedBrowsers = []
        return .merge(
          .cancel(id: CancelID.live),
          .cancel(id: CancelID.invalidation),
          .cancel(id: CancelID.domTranslate),
          .cancel(id: CancelID.translation),
          .cancel(id: CancelID.preTranslate),
          .cancel(id: CancelID.background),
          .run { [browserBridge] _ in
            // Exact revert per tab: each translated window restores its own
            // originals, so two windows never stomp each other's state.
            let tabs = await DOMOwnership.shared.ownedTabs()
            await DOMOwnership.shared.releaseAll()
            for tab in tabs { await browserBridge.revert(tab.bundleID, tab.windowIndex) }
          },
          // Electron apps we bridged think a screen reader is attached; the
          // session is over, so let them drop screen-reader mode.
          .run { [axReader] _ in await axReader.releaseAllBridges() }
        )

      case .selectRegionRequested:
        return .merge(
          warmUpVision(),
          .run { _ in
            guard let target = await regionSelector.selectRegion(initialMode: .region) else { return }
            await regionResult.present(target)
          }
        )

      case .fullScreenOverlayRequested:
        // One-tap full-screen translate: place the live overlay over the whole
        // main display with no selection step. Reuses the exact overlayPlaced
        // path a manual selection takes, so live capture, OCR, and translation
        // behave identically. Full-screen only makes sense with the in-place
        // display (a detached window mirroring the whole screen is useless),
        // so the live mode is switched here; the segmented picker reflects it.
        state.$settings.withLock { $0.overlay.liveMode = .inPlace }
        return .merge(
          warmUpVision(),
          .run { send in
            // NSScreen is main-actor AppKit state; extract just the frame
            // (a Sendable CGRect) before hopping back.
            let frame = await MainActor.run {
              (NSScreen.main ?? NSScreen.screens.first)?.frame
            }
            guard let frame else { return }
            await send(.overlayPlaced(frame))
          }
        )

      case .liveSelectRequested:
        // Same drag-to-select (Space toggles to window mode) as a region
        // capture, but the result snaps a live overlay onto the selection.
        return .merge(
          warmUpVision(),
          .run { send in
            guard let target = await regionSelector.selectRegion(initialMode: .region) else { return }
            await send(.overlayPlaced(target.frame))
          }
        )

      case .overlayPlaced(let frame):
        state.$overlayFrame.withLock { $0 = OverlayFrame(rect: frame) }
        state.overlayActive = true
        state.overlayHidden = false
        state.overlayPlacementID += 1
        return .send(.setLive(true))

      case .captureIsTakingLong:
        // Only while this live session's very first capture is still outstanding;
        // isCapturing is cleared by the first response either way.
        guard state.isLive, state.isCapturing else { return .none }
        state.isPreparingRecognition = true
        return .none

      case .captureResponse(.failure(let error)):
        state.isCapturing = false
        state.isPreparingRecognition = false
        state.lastError = error.localizedDescription
        if let screenError = error as? ScreenCaptureError, screenError == .permissionRequired {
          state.isLive = false
          return .cancel(id: CancelID.live)
        }
        return .none

      case .backgroundReady(let data):
        state.isBlurringBackground = false
        state.backgroundImageData = data
        return .none

      case .captureResponse(.success(let capture)):
        state.isCapturing = false
        state.isPreparingRecognition = false
        state.lastError = nil
        state.imageSize = capture.imageSize
        let apply = applyOCRResult(capture, into: &state)
        // AX mode also sees below the fold: warm the cache so text scrolling
        // in paints from cache instantly instead of translating on arrival.
        guard !capture.offscreenTexts.isEmpty else { return apply }
        return .merge(apply, .send(.preTranslate(capture.offscreenTexts)))

      case .copyTranslationRequested:
        let text = state.overlayLines
          .compactMap { $0.translated ?? ($0.sourceText.isEmpty ? nil : $0.sourceText) }
          .joined(separator: "\n")
        guard !text.isEmpty else { return .none }
        return .run { _ in
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(text, forType: .string)
        }

      case .setExcludedWindowIDs(let ids):
        state.excludedWindowIDs = ids
        return .none

      case .setLive(let isLive):
        if isLive, !state.overlayActive {
          // Master switch from cold: place the overlay over the whole main
          // screen and go live — no region selection involved. overlayPlaced
          // re-sends setLive(true) once the frame is set.
          return .send(.fullScreenOverlayRequested)
        }
        state.isLive = isLive
        state.isCapturing = isLive
        // Toggling Live discards stale results so the overlay doesn't keep
        // showing the previous capture across the transition.
        state.overlayLines = []
        state.isTranslating = false
        state.isPreparingRecognition = false
        state.translationUnavailable = false
        if isLive {
          return .merge(
            .cancel(id: CancelID.translation),
            warmUpVision(),
            // DOM TRANSLATION LOOP — Chromium browsers only.
            //
            // A browser already knows its own text, so for these apps we skip
            // capture, OCR, erase, and the overlay entirely: walk the page's
            // text nodes, translate them with the same on-device pipeline, and
            // write them back in place. Scrolling is native because it IS the
            // page, and there is nothing to go stale.
            .run { [
              clock,
              browserBridge,
              translation,
              languageDetection,
              settings = state.$settings,
              seedCache = state.translationCache
            ] send in
              var cache = seedCache
              var unavailable = Set<String>()
              // One prompt per pair per session: if he dismisses it we fall
              // back to Apple silently rather than nagging.
              var promptedPairs = Set<String>()
              var loggedCapabilities = Set<String>()
              var lastDomHeartbeat = 0.0
              var lastForcedPass = [String: Double]()
              while !Task.isCancelled {
                let snapshot = settings.wrappedValue
                let target = snapshot.languages.target
                let strategy = snapshot.translation.strategy

                // Every VISIBLE window of every running Chromium browser, each
                // translated through its own window handle so we reach the tab
                // the user is actually looking at in that window.
                let onScreen = visibleChromiumWindows()
                // UNCONDITIONAL entry marker, before anything that can block.
                // Every other DOM log sits after an osascript round trip, so
                // silence used to be ambiguous between "never ran" and "hung
                // on the Automation consent prompt". Now it is not.
                let domNow = CFAbsoluteTimeGetCurrent()
                if domNow - lastDomHeartbeat > 5 {
                  lastDomHeartbeat = domNow
                  let names = onScreen.map(\.bundleID).joined(separator: ",")
                  Log.capture.error(
                    "DOM attempt: \(onScreen.count, privacy: .public) browser window(s) visible [\(names, privacy: .public)] automation=\(BrowserRuntimePermission.describe(), privacy: .public)"
                  )
                }
                var scriptingWindows = [String: [BrowserWindowRef]]()
                var browserCaps = [String: BrowserCapabilities]()
                for bundleID in Set(onScreen.map(\.bundleID)) where !unavailable.contains(bundleID) {
                  let (refs, caps) = await browserBridge.listWindows(bundleID)
                  scriptingWindows[bundleID] = refs
                  browserCaps[bundleID] = caps
                  // Once per browser per session: what its dictionary actually
                  // supports and how windows will therefore be matched. Makes
                  // the next unknown browser diagnosable from the log alone.
                  if !loggedCapabilities.contains(bundleID) {
                    loggedCapabilities.insert(bundleID)
                    Log.capture.notice(
                      "Browser capabilities \(bundleID, privacy: .public): \(caps.summary, privacy: .public) -> window match via \(caps.matchStrategy, privacy: .public)"
                    )
                  }
                }

                var ordinalByBundle = [String: Int]()
                for screenWindow in onScreen where !unavailable.contains(screenWindow.bundleID) {
                  // Correlate the on-screen window with the browser's own
                  // window list by frame. Arc can expose fewer windows to
                  // AppleScript than exist visually; an unreachable window is
                  // NOT claimed, so the overlay covers it instead.
                  let refs = scriptingWindows[screenWindow.bundleID] ?? []
                  let caps = browserCaps[screenWindow.bundleID] ?? BrowserCapabilities()
                  let ordinal = ordinalByBundle[screenWindow.bundleID] ?? 0
                  ordinalByBundle[screenWindow.bundleID] = ordinal + 1
                  guard let match = matchWindow(
                    refs: refs,
                    onScreenFrame: screenWindow.frame,
                    onScreenName: screenWindow.name,
                    ordinal: ordinal,
                    capabilities: caps
                  ) else {
                    await DOMOwnership.shared.release(windowID: screenWindow.windowID)
                    Log.capture.notice(
                      "DOM mode: \(screenWindow.bundleID, privacy: .public) window \(screenWindow.windowID, privacy: .public) not reachable via scripting (\(refs.count, privacy: .public) exposed) — overlay will cover it"
                    )
                    continue
                  }
                  let ref = match.ref
                  let bundleID = screenWindow.bundleID
                  let windowIndex = ref.index
                  let tabKey = "\(bundleID)#\(windowIndex)"

                  // SAFETY VALVE. The page's dirty flag gates each pass, and a
                  // flag stuck false kills DOM mode permanently and silently —
                  // which is a plausible reading of "matched, then nothing".
                  // Force a pass at least every 5s regardless.
                  let sinceForced = CFAbsoluteTimeGetCurrent() - (lastForcedPass[tabKey] ?? 0)
                  let dirty = await browserBridge.isDirty(bundleID, windowIndex)
                  if !dirty, sinceForced < 5 {
                    if domNow - lastDomHeartbeat < 0.01 {
                      Log.capture.error("DOM \(tabKey, privacy: .public): not dirty, skipping pass")
                    }
                    continue
                  }
                  lastForcedPass[tabKey] = CFAbsoluteTimeGetCurrent()
                  Log.capture.error(
                    "DOM \(tabKey, privacy: .public): collect start (dirty=\(dirty, privacy: .public))"
                  )
                  let started = CFAbsoluteTimeGetCurrent()
                  guard let page = await browserBridge.collect(bundleID, windowIndex, 400) else {
                    Log.capture.error(
                      "DOM \(tabKey, privacy: .public): collect FAILED after \(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - started) * 1000), privacy: .public)ms — see preceding osascript error"
                    )
                    unavailable.insert(bundleID)
                    await DOMOwnership.shared.markUnavailable(bundleID)
                    await send(.domUnavailable(bundleID: bundleID))
                    continue
                  }
                  Log.capture.error(
                    "DOM \(tabKey, privacy: .public): parsed \(page.nodes.count, privacy: .public) nodes in \(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - started) * 1000), privacy: .public)ms from \(page.url, privacy: .public)"
                  )
                  await DOMOwnership.shared.claim(
                    windowID: screenWindow.windowID, bundleID: bundleID, windowIndex: windowIndex
                  )
                  Log.capture.notice(
                    "DOM pass \(tabKey, privacy: .public) window \(screenWindow.windowID, privacy: .public) [\(match.strategy, privacy: .public)]: \(page.nodes.count, privacy: .public) new nodes"
                  )
                  guard !page.nodes.isEmpty else { continue }

                  // Viewport first: what he is reading paints before the rest.
                  let ordered = page.nodes.sorted { lhs, rhs in
                    lhs.inViewport && !rhs.inViewport
                  }
                  let sources = languageDetection.resolveSources(
                    for: ordered.map(\.text),
                    configured: snapshot.languages.source
                  )

                  var ready = [Int: String]()
                  var pending = [(node: BrowserTextNode, source: Locale.Language, key: TranslationCacheKey)]()
                  for (index, node) in ordered.enumerated() {
                    let source = sources[index].localeLanguage
                    guard source.languageCode != target.localeLanguage.languageCode else { continue }
                    let key = TranslationCacheKey(
                      source: source.maximalIdentifier,
                      strategy: strategy,
                      target: target.code,
                      text: node.text
                    )
                    if let cached = cache[key] {
                      if cached != node.text { ready[node.id] = cached }
                    } else {
                      pending.append((node, source, key))
                    }
                  }

                  // ENGINE SELECTION. The browser's own on-device translator,
                  // when its model is present, avoids the app round trip
                  // entirely. It is probed once per pair; if it needs the
                  // one-time download it can only be started by a real user
                  // gesture, so we show the enablement card once and use Apple
                  // Translation meanwhile. Either way the shared cache above
                  // has already absorbed every warm hit.
                  let pairKey = "\(snapshot.languages.source.code)->\(target.code)"
                  var engine = await browserBridge.engineStatus(bundleID, windowIndex)
                  if engine.supported, engine.state == "idle" || engine.availability == "unknown" {
                    await browserBridge.engineProbe(
                      bundleID,
                      windowIndex,
                      shortCode(snapshot.languages.source.isAuto ? Language.defaultSource : snapshot.languages.source),
                      shortCode(target)
                    )
                    try? await clock.sleep(for: .milliseconds(250))
                    engine = await browserBridge.engineStatus(bundleID, windowIndex)
                  }
                  // Per TAB and pair: the card may only appear on a tab we
                  // are actually translating, and "Not now" on one tab must
                  // not silence a different tab.
                  let promptKey = "\(tabKey)|\(pairKey)"
                  if engine.needsGesture, !promptedPairs.contains(promptKey), engine.state != "dismissed" {
                    promptedPairs.insert(promptKey)
                    let shown = await browserBridge.enginePrompt(
                      bundleID,
                      windowIndex,
                      shortCode(snapshot.languages.source.isAuto ? Language.defaultSource : snapshot.languages.source),
                      shortCode(target),
                      target.displayName
                    )
                    Log.capture.notice(
                      "Browser engine for \(pairKey, privacy: .public): model \(engine.availability, privacy: .public), enablement card \(shown ? "shown" : "suppressed", privacy: .public)"
                    )
                  }

                  Log.capture.error(
                    "DOM \(tabKey, privacy: .public): \(ready.count, privacy: .public) from cache, \(pending.count, privacy: .public) queued for translation"
                  )

                  // Cache hits land immediately — this is the instant-switch
                  // contract, identical to the overlay's.
                  if !ready.isEmpty {
                    _ = await browserBridge.apply(bundleID, windowIndex, ready)
                  }
                  guard !pending.isEmpty else {
                    if !ready.isEmpty {
                      await send(.domPageTranslated(
                        bundleID: bundleID,
                        nodes: ready.count,
                        ms: (CFAbsoluteTimeGetCurrent() - started) * 1000
                      ))
                    }
                    continue
                  }

                  // Deduplicate before spending the pipe. Translation is a
                  // hard ~130 chars/second on this machine (measured: neither
                  // request chunking nor concurrent sessions move it), so the
                  // only real lever is asking it for less. A page repeats
                  // strings constantly — nav labels, "Sponsored", buttons —
                  // and one result serves every node sharing that text.
                  var groups = [String: (source: Locale.Language, items: [TranslationLine])]()
                  var keys = [UUID: (nodeIDs: [Int], key: TranslationCacheKey)]()
                  var byText = [String: UUID]()
                  for item in pending {
                    if let existing = byText[item.node.text] {
                      keys[existing]?.nodeIDs.append(item.node.id)
                      continue
                    }
                    let id = UUID()
                    byText[item.node.text] = id
                    keys[id] = ([item.node.id], item.key)
                    groups[item.source.maximalIdentifier, default: (item.source, [])].items
                      .append(TranslationLine(id: id, text: item.node.text))
                  }

                  // MEASURED: Apple's on-device translation runs at roughly
                  // 130-140 characters/second, so a first-visit page is
                  // seconds of work no matter how the text was obtained. What
                  // we control is WHEN it appears — so results are flushed
                  // into the page as they stream rather than at the end, and
                  // viewport nodes go first. The page fills in from the top
                  // instead of sitting untranslated and then blinking.
                  // Engine path: hand the misses to the browser and let it
                  // write them straight into the page.
                  if engine.ready {
                    let work = pending.map { (id: $0.node.id, text: $0.node.text) }
                    if await browserBridge.engineTranslate(bundleID, windowIndex, work) {
                      var job = BrowserEngineJob(done: false)
                      let deadline = CFAbsoluteTimeGetCurrent() + 30
                      while !job.done, CFAbsoluteTimeGetCurrent() < deadline, !Task.isCancelled {
                        try await clock.sleep(for: .milliseconds(150))
                        job = await browserBridge.engineJob(bundleID, windowIndex)
                      }
                      // AUTO-BENCHMARK: his single click produces the
                      // head-to-head number without him doing anything else.
                      Log.capture.notice(
                        "ENGINE benchmark [browser] \(pairKey, privacy: .public): \(job.applied, privacy: .public)/\(job.total, privacy: .public) nodes, \(job.chars, privacy: .public) chars in \(job.ms, privacy: .public)ms = \(String(format: "%.0f", job.charsPerSecond), privacy: .public) chars/s (Apple baseline ~130)"
                      )
                      // Feed the shared cache so the next visit is instant on
                      // either engine.
                      var delta = [TranslationCacheKey: String]()
                      for item in pending {
                        if let translated = job.results[item.node.text] {
                          cache[item.key] = translated
                          delta[item.key] = translated
                        }
                      }
                      if !delta.isEmpty { await send(.domCacheUpdate(delta)) }
                      await send(.domPageTranslated(
                        bundleID: bundleID,
                        nodes: ready.count + job.applied,
                        ms: (CFAbsoluteTimeGetCurrent() - started) * 1000
                      ))
                      continue
                    }
                    Log.capture.error("Browser engine reported ready but refused the job — using Apple Translation")
                  }

                  let viewportIDs = Set(ordered.filter(\.inViewport).map(\.id))
                  var fresh = [Int: String]()
                  var cacheDelta = [TranslationCacheKey: String]()
                  var flushBuffer = [Int: String]()
                  var lastFlush = CFAbsoluteTimeGetCurrent()
                  var firstPaintMs: Double?

                  for pass in 0 ... 1 {
                    // pass 0 = what he is looking at, pass 1 = below the fold.
                    for group in groups.values {
                      let items = group.items.filter { line in
                        guard let mapping = keys[line.id] else { return false }
                        // A shared string counts as viewport work if ANY of
                        // the nodes using it is on screen.
                        let isViewport = mapping.nodeIDs.contains { viewportIDs.contains($0) }
                        return pass == 0 ? isViewport : !isViewport
                      }
                      guard !items.isEmpty else { continue }
                      do {
                        for try await result in translation.translateBatch(
                          items, group.source, target.localeLanguage, strategy
                        ) {
                          guard let mapping = keys[result.id] else { continue }
                          cache[mapping.key] = result.text
                          cacheDelta[mapping.key] = result.text
                          let original = items.first { $0.id == result.id }?.text
                          if result.text != original {
                            for nodeID in mapping.nodeIDs {
                              fresh[nodeID] = result.text
                              flushBuffer[nodeID] = result.text
                            }
                          }
                          let now = CFAbsoluteTimeGetCurrent()
                          if flushBuffer.count >= 8 || now - lastFlush > 0.4 {
                            _ = await browserBridge.apply(bundleID, windowIndex, flushBuffer)
                            if firstPaintMs == nil { firstPaintMs = (now - started) * 1000 }
                            flushBuffer.removeAll(keepingCapacity: true)
                            lastFlush = now
                          }
                        }
                      } catch is CancellationError {
                        return
                      } catch {
                        // Missing model for this source language: leave those
                        // nodes alone and keep going with the others.
                        continue
                      }
                    }
                  }

                  if !flushBuffer.isEmpty {
                    _ = await browserBridge.apply(bundleID, windowIndex, flushBuffer)
                    if firstPaintMs == nil {
                      firstPaintMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
                    }
                  }
                  if let firstPaintMs {
                    Log.capture.notice(
                      "DOM first paint \(String(format: "%.0f", firstPaintMs), privacy: .public)ms, \(fresh.count, privacy: .public) nodes"
                    )
                  }
                  if !cacheDelta.isEmpty {
                    await send(.domCacheUpdate(cacheDelta))
                  }
                  await send(.domPageTranslated(
                    bundleID: bundleID,
                    nodes: ready.count + fresh.count,
                    ms: (CFAbsoluteTimeGetCurrent() - started) * 1000
                  ))
                }
                try await clock.sleep(for: .milliseconds(600))
              }
            }
            .cancellable(id: CancelID.domTranslate, cancelInFlight: true),

            // INVALIDATION LOOP — independent of production. Its only job is
            // deleting stale lines, so it runs ~20x a second on a thumbnail
            // capture (no OCR, no AX, no translation) and never blocks on the
            // producer. Deleting must never wait on producing.
            .run { [clock, screenCapture, overlayFrame = state.$overlayFrame] send in
              var previousTiles: [Int]?
              var previousLayout: Int?
              var tick = 0
              while !Task.isCancelled {
                let frame = overlayFrame.wrappedValue
                // Window layout changes (move, resize, close, hide, space
                // switch) invalidate everything at once — cheap to detect and
                // the case where stale lines are most obviously wrong.
                // CGWindowList is cheap next to SCShareableContent but not
                // free; layout changes are a human-timescale event, so poll
                // them at 4Hz inside the 20Hz loop.
                tick &+= 1
                if tick % 5 == 0 {
                  let layout = windowLayoutFingerprint()
                  if let previousLayout, layout != previousLayout {
                    await send(.invalidateAll)
                  }
                  previousLayout = layout
                }

                if
                  let thumbnail = try? await screenCapture.captureThumbnail(
                    frame.rect,
                    [],
                    displayID(coveringMostOf: frame.rect),
                    Bundle.main.bundleIdentifier,
                    Grid.thumbWidth,
                    Grid.thumbHeight
                  ),
                  let tiles = tileHashes(of: thumbnail)
                {
                  if let previousTiles, previousTiles.count == tiles.count {
                    var changed = Set<Int>()
                    for index in tiles.indices where tiles[index] != previousTiles[index] {
                      changed.insert(index)
                    }
                    if !changed.isEmpty {
                      await send(.invalidateTiles(changed))
                    } else {
                      // Nothing moved: refresh the TTL on everything shown.
                      await send(.invalidateTiles([]))
                    }
                  }
                  previousTiles = tiles
                }
                // MEASURED, not assumed: one SCScreenshotManager grab costs
                // ~34ms even at 320x200 (a full-res grab is ~28ms — the cost
                // is per call, not per pixel), and the shared inventory saves
                // a further ~12ms per frame. A 50ms period therefore asked for
                // ~70% duty cycle on the capture subsystem and starved the
                // production loop — that is the v8 slowdown. 125ms keeps
                // deletion well ahead of production (which ticks at 200ms+)
                // at ~27% duty. Going genuinely high-frequency requires a
                // single SCStream feeding both loops; see the report.
                try await clock.sleep(for: .milliseconds(125))
              }
            }
            .cancellable(id: CancelID.invalidation, cancelInFlight: true),
            .run { [clock] send in
              // If the first capture hasn't landed by now, say why instead of
              // leaving an empty frame with a spinner on it.
              try await clock.sleep(for: .seconds(2))
              await send(.captureIsTakingLong)
            },
            .run { [
              settings = state.$settings,
              overlayFrame = state.$overlayFrame,
              excludedWindowIDs = state.excludedWindowIDs
            ] send in
              // Hash of the last fully processed frame; an unchanged frame
              // skips AX/OCR + translation outright (the overlay already shows
              // the right lines). Reset on failure so recovery reprocesses.
              var lastFrameHash: Int?
              // Style memo carried across ticks: a line re-samples pixels only
              // when its text or frame changed (AX mode re-reads cheaply at the
              // fast tick, and most lines are unchanged between ticks).
              var styleMemo = [StyleMemoKey: OverlayLineStyle?]()
              var tickCount = 0
              var lastHeartbeat = 0.0
              var lastTickMs = 0.0
              var overruns = 0
              var slowdown = 1.0
              var eraseEnabled = true
              // Whether the current target app is served by AX — drives the
              // fast tick. Sticky across skipped ticks.
              var axMode = false
              while !Task.isCancelled {
                let snapshot = settings.wrappedValue
                let frame = overlayFrame.wrappedValue
                // Every stage inside runCapture is deadline-bounded, so a tick
                // that stalls fails and the loop moves on to the next one. An
                // unbounded tick used to park this loop for good: no retry, no
                // error, and isCapturing left true — the overlay just spun.
                // Rate-limited heartbeat at .error: proves the loop is alive
                // and, when it stops, pinpoints the tick that wedged.
                let heartbeatNow = CFAbsoluteTimeGetCurrent()
                if heartbeatNow - lastHeartbeat > 5 {
                  lastHeartbeat = heartbeatNow
                  Log.capture.error(
                    "Capture tick #\(tickCount, privacy: .public) alive (mode \(axMode ? "AX" : "OCR", privacy: .public), \(String(format: "%.0f", lastTickMs), privacy: .public)ms last tick)"
                  )
                }
                tickCount += 1
                let tickBegan = CFAbsoluteTimeGetCurrent()
                let result = await Result {
                  try await runCapture(
                    settings: snapshot,
                    overlayFrame: frame,
                    excludedWindowIDs: excludedWindowIDs,
                    previousFrameHash: lastFrameHash,
                    styleMemo: styleMemo,
                    domOwnedWindows: await DOMOwnership.shared.ownedWindowIDs(),
                    renderableTexts: await RenderableIndex.shared.snapshot(),
                    eraseEnabled: eraseEnabled
                  )
                }
                // WATCHDOG. A tick that outruns its interval degrades the
                // pipeline instead of pinning a core: first it drops erase
                // (text still translates), then it widens the interval. The
                // app must never silently burn 100% CPU again.
                lastTickMs = (CFAbsoluteTimeGetCurrent() - tickBegan) * 1000
                let budgetMs = (axMode ? 0.2 : snapshot.capture.interval) * 1000
                if lastTickMs > budgetMs * 1.5 {
                  overruns += 1
                  Log.capture.error(
                    "Tick overran: \(String(format: "%.0f", lastTickMs), privacy: .public)ms vs \(String(format: "%.0f", budgetMs), privacy: .public)ms budget (overrun \(overruns, privacy: .public))"
                  )
                  if overruns >= 3, eraseEnabled {
                    eraseEnabled = false
                    Log.capture.error("Degrading: erase disabled, translating text only")
                  } else if overruns >= 6 {
                    slowdown = min(4, slowdown * 2)
                    overruns = 0
                    Log.capture.error(
                      "Degrading: capture interval widened \(slowdown, privacy: .public)x"
                    )
                  }
                } else if lastTickMs < budgetMs * 0.5 {
                  overruns = max(0, overruns - 1)
                }

                switch result {
                case .success(let outcome):
                  styleMemo = outcome.styleMemo
                  if let capture = outcome.capture {
                    lastFrameHash = outcome.frameHash
                    axMode = capture.usedAX
                    await send(.captureResponse(.success(capture)))
                  }
                  // nil capture = frame unchanged since the last processed
                  // tick; nothing to update, nothing to send.
                case .failure(let error):
                  lastFrameHash = nil
                  Log.capture.error("Live tick failed: \(error.localizedDescription, privacy: .public)")
                  await send(.captureResponse(.failure(error)))
                }
                // AX reads cost no recognition, so the tick can run ~4x faster
                // — scrolled-in text paints almost immediately. OCR mode keeps
                // the configured interval.
                let base = axMode ? min(0.2, snapshot.capture.interval) : snapshot.capture.interval
                try await clock.sleep(for: .seconds(base * slowdown))
              }
            }
            .cancellable(id: CancelID.live, cancelInFlight: true)
          )
        } else {
          let ownedBrowsers = state.domOwnedBrowsers
          state.domOwnedBrowsers = []
          return .merge(
            .cancel(id: CancelID.live),
            .cancel(id: CancelID.invalidation),
            .cancel(id: CancelID.domTranslate),
            .cancel(id: CancelID.translation),
            .cancel(id: CancelID.preTranslate),
            // Capture stopped — release any Electron screen-reader bridges.
            .run { [axReader] _ in await axReader.releaseAllBridges() },
            // Never leave a half-translated page behind.
            .run { [browserBridge] _ in
              let tabs = await DOMOwnership.shared.ownedTabs()
              await DOMOwnership.shared.releaseAll()
              for tab in tabs { await browserBridge.revert(tab.bundleID, tab.windowIndex) }
            }
          )
        }

      case .targetChanged:
        // DOM pages hold the previous language in their nodes; restore the
        // originals so the next pass (cache-hot) repaints in the new one.
        if !state.domOwnedBrowsers.isEmpty {
          let owned = state.domOwnedBrowsers
          state.domOwnedBrowsers = []
          return .merge(
            .run { [browserBridge] _ in
              let tabs = await DOMOwnership.shared.ownedTabs()
              await DOMOwnership.shared.releaseAll()
              for tab in tabs { await browserBridge.revert(tab.bundleID, tab.windowIndex) }
            },
            .send(.retranslateVisible)
          )
        }
        guard state.overlayActive, !state.allDetectedLines.isEmpty else { return .none }
        // Start the pick-to-first-paint clock for the latency log.
        state.targetPickedAt = CFAbsoluteTimeGetCurrent()
        // Instant part: swap every line to the new target's cache entry right
        // now — hits paint immediately, misses show the bare original. The
        // expensive part (translation sessions for the misses) is debounced so
        // rapid switching settles on the last pick.
        let configured = state.settings.languages.source
        let targetLanguage = state.settings.languages.target
        let target = targetLanguage.localeLanguage
        let strategy = state.settings.translation.strategy
        let sources = languageDetection.resolveSources(
          for: state.overlayLines.map(\.sourceText),
          configured: configured
        )
        for index in state.overlayLines.indices {
          let source = sources[index].localeLanguage
          let text = state.overlayLines[index].sourceText
          if source.languageCode == target.languageCode {
            state.overlayLines[index].translated = text
          } else {
            let key = TranslationCacheKey(
              source: source.maximalIdentifier,
              strategy: strategy,
              target: targetLanguage.code,
              text: text
            )
            state.overlayLines[index].translated = state.translationCache[key]
          }
        }
        let cacheHits = state.overlayLines.filter { $0.translated != nil }.count
        if cacheHits > 0 {
          let lineCount = state.overlayLines.count
          let elapsed = (CFAbsoluteTimeGetCurrent() - (state.targetPickedAt ?? 0)) * 1000
          let formatted = String(format: "%.1f", elapsed)
          Log.translation.notice(
            "Target switch: \(cacheHits, privacy: .public)/\(lineCount, privacy: .public) lines painted from cache in \(formatted, privacy: .public)ms"
          )
          state.targetPickedAt = nil
        }
        return .merge(
          .cancel(id: CancelID.translation),
          .run { [clock] send in
            try await clock.sleep(for: .milliseconds(250))
            await send(.retranslateVisible)
          }
          .cancellable(id: CancelID.retarget, cancelInFlight: true)
        )

      case .retranslateVisible:
        guard state.overlayActive, !state.allDetectedLines.isEmpty else { return .none }
        // Re-run the standard apply path on the UNFILTERED detection set: it
        // reconsiders lines the old target filtered out (e.g. English lines
        // while targeting English), reuses line identity, pulls cache hits,
        // and kicks translation batches for whatever the new target misses.
        let synthetic = LiveCapture(
          imageData: nil,
          imageSize: state.imageSize,
          result: OCRResult(lines: state.allDetectedLines),
          styles: state.allDetectedStyles
        )
        return applyOCRResult(synthetic, into: &state)

      case .invalidateTiles(let changed):
        // DELETE-ONLY PATH. It never waits on capture, OCR, or translation:
        // showing nothing is always correct, showing something stale never is.
        let now = CFAbsoluteTimeGetCurrent()
        var survivors = [OverlayLine]()
        survivors.reserveCapacity(state.overlayLines.count)
        for line in state.overlayLines {
          // A line owns its text box and its erase patch; either one landing
          // on a changed tile makes the whole unit stale.
          var area = line.box
          if let patch = line.style?.backdropBox { area = area.union(patch) }
          if changed.contains(where: { tilesOf(area).contains($0) }) { continue }
          if let confirmed = state.lineConfirmedAt[line.id], now - confirmed > 1.0 { continue }
          survivors.append(line)
        }
        if survivors.count != state.overlayLines.count {
          state.overlayLines = survivors
        }
        // Everything still standing is confirmed live as of now.
        var confirmations = [UUID: Double]()
        for line in survivors { confirmations[line.id] = now }
        state.lineConfirmedAt = confirmations
        return .none

      case .invalidateAll:
        guard !state.overlayLines.isEmpty else { return .none }
        state.overlayLines = []
        state.lineConfirmedAt = [:]
        return .none

      case .domPageTranslated(let bundleID, let nodes, let ms):
        state.domOwnedBrowsers.insert(bundleID)
        state.domUnavailable.remove(bundleID)
        Log.capture.notice(
          "DOM mode \(bundleID, privacy: .public): \(nodes, privacy: .public) nodes translated in \(String(format: "%.0f", ms), privacy: .public)ms"
        )
        return .none

      case .domUnavailable(let bundleID):
        guard !state.domUnavailable.contains(bundleID) else { return .none }
        state.domUnavailable.insert(bundleID)
        state.domOwnedBrowsers.remove(bundleID)
        Log.capture.error(
          "DOM mode unavailable for \(bundleID, privacy: .public) — falling back to the overlay"
        )
        return .none

      case .domCacheUpdate(let entries):
        state.translationCache.merge(entries) { _, new in new }
        for key in entries.keys { state.successfulTargets.insert(key.target) }
        return .merge(
          .run { [texts = entries.keys.map(\.text)] _ in
            await RenderableIndex.shared.insert(contentsOf: texts)
          },
          scheduleCacheSave(state)
        )

      case .toggleLiveRequested:
        guard state.overlayActive else { return .none }
        return .send(.setLive(!state.isLive))

      case .toggleLiveOverlayRequested:
        // Visual-only hide/show: the session keeps capturing and translating,
        // the overlay just drops to alpha 0 — re-show is instant because the
        // lines never went away. From cold this is another master-switch
        // entry: start the full-screen session.
        guard state.overlayActive else { return .send(.setLive(true)) }
        state.overlayHidden.toggle()
        return .none

      case .preTranslate(let texts):
        let configured = state.settings.languages.source
        let targetLanguage = state.settings.languages.target
        let target = targetLanguage.localeLanguage
        let strategy = state.settings.translation.strategy
        let cache = state.translationCache

        // Dedupe, drop what's cached or already in the target language, and
        // cap the batch so a huge page can't flood the translation daemon.
        let unique = Array(Set(texts.filter(isTranslatable))).prefix(150)
        let sources = languageDetection.resolveSources(for: Array(unique), configured: configured)
        var keys = [UUID: TranslationCacheKey]()
        var groups = [String: (source: Locale.Language, items: [TranslationLine])]()
        for (index, text) in unique.enumerated() {
          let source = sources[index].localeLanguage
          guard source.languageCode != target.languageCode else { continue }
          let key = TranslationCacheKey(
            source: source.maximalIdentifier,
            strategy: strategy,
            target: targetLanguage.code,
            text: text
          )
          guard cache[key] == nil else { continue }
          let id = uuid()
          keys[id] = key
          groups[source.maximalIdentifier, default: (source, [])].items
            .append(TranslationLine(id: id, text: text))
        }
        guard !groups.isEmpty else { return .none }

        let batches = Array(groups.values)
        return .run(priority: .utility) { send in
          // Best-effort warming: failures are silent (a missing source model
          // below the fold must not banner the overlay), and a newer fold
          // cancels an older one still in flight.
          for batch in batches {
            do {
              for try await result in translation.translateBatch(batch.items, batch.source, target, strategy) {
                if let key = keys[result.id] {
                  await send(.cacheWarmed(key: key, translated: result.text))
                }
              }
            } catch is CancellationError {
              return
            } catch {
              // Silent by design.
            }
          }
        }
        .cancellable(id: CancelID.preTranslate, cancelInFlight: true)

      case .cacheLoaded(let loaded):
        // In-memory entries win — they're newer than anything on disk.
        state.translationCache.merge(loaded) { current, _ in current }
        return .run { [texts = loaded.keys.map(\.text)] _ in
          await RenderableIndex.shared.insert(contentsOf: texts)
        }

      case .cacheWarmed(let key, let translated):
        state.translationCache[key] = translated
        state.successfulTargets.insert(key.target)
        return .merge(
          .run { [text = key.text] _ in await RenderableIndex.shared.insert(text) },
          scheduleCacheSave(state)
        )

      case .translationCompleted:
        state.isTranslating = false
        return scheduleCacheSave(state)

      case .translationFailed(let message, let target):
        // Evidence gate: once anything has translated INTO this target, its
        // model is proven installed — a failing batch is then a missing model
        // for one auto-detected SOURCE language on a mixed screen. Skip those
        // silently (the lines keep their source text). Banner only when the
        // user-selected target has produced nothing at all.
        guard !state.successfulTargets.contains(target) else { return .none }
        state.lastError = message
        state.translationUnavailable = true
        return .none

      case .translationResponse(let lineID, let key, let translated):
        state.translationCache[key] = translated
        let indexText = key.text
        // A real translation arrived — the model is installed after all.
        state.translationUnavailable = false
        state.successfulTargets.insert(key.target)
        defer { }
        if let pickedAt = state.targetPickedAt {
          let elapsed = (CFAbsoluteTimeGetCurrent() - pickedAt) * 1000
          Log.translation.notice(
            "First engine line painted \(String(format: "%.0f", elapsed), privacy: .public)ms after target pick"
          )
          state.targetPickedAt = nil
        }
        if let index = state.overlayLines.firstIndex(where: { $0.id == lineID }) {
          let isEmpty = translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          if isEmpty || translated == state.overlayLines[index].sourceText {
            // Nothing to paint — an identity translation adds nothing, and an
            // empty one would leave its erase patch on screen as a bare filled
            // rectangle. Drop the line so patch and glyphs die together.
            state.overlayLines.remove(at: index)
          } else {
            state.overlayLines[index].translated = translated
          }
        }
        return .run { _ in await RenderableIndex.shared.insert(indexText) }
      }
    }
  }

  // MARK: Private

  /// Starts loading Vision's document model alongside whatever the user is about
  /// to do. Picking a region takes a second or two, and a cold model costs far
  /// more than that (see `VisionWarmUp`), so overlapping the two shortens — and
  /// usually removes — the wait that follows. Cheap when it's already warm.
  private func warmUpVision() -> Effect<Action> {
    .run { [ocr] _ in await ocr.warmUp() }
  }

  /// Debounced disk write of the translation cache — coalesces the per-line
  /// response bursts into one save two seconds after the last change.
  private func scheduleCacheSave(_ state: State) -> Effect<Action> {
    let snapshot = state.translationCache
    return .run { [translationCacheStore, clock] _ in
      try await clock.sleep(for: .seconds(2))
      await translationCacheStore.save(snapshot)
    }
    .cancellable(id: CancelID.cacheSave, cancelInFlight: true)
  }

  /// Whether a line is worth translating at all: at least two characters and
  /// at least one letter. Filters the "?" chips over icon buttons, lone
  /// symbols, numbers, and separators — noise where translation adds nothing.
  private func isTranslatable(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count >= 2 else { return false }
    return trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
  }

  private func applyOCRResult(_ capture: LiveCapture, into state: inout State) -> Effect<Action> {
    let result = capture.result
    let windowMode = state.settings.overlay.liveMode == .window

    // Remember the unfiltered pass — an instant target switch reconsiders
    // every line, including ones filtered out for the current target.
    state.allDetectedLines = result.lines
    state.allDetectedStyles = capture.styles

    guard !result.lines.isEmpty else {
      state.overlayLines = []
      state.isTranslating = false
      state.backgroundImageData = nil
      state.isBlurringBackground = false
      return .merge(.cancel(id: CancelID.translation), .cancel(id: CancelID.background))
    }

    let configured = state.settings.languages.source
    let targetLanguage = state.settings.languages.target
    let target = targetLanguage.localeLanguage
    let strategy = state.settings.translation.strategy
    let cache = state.translationCache
    // Auto resolves a source per line (with a whole-capture fallback for short
    // lines); an explicit source applies to every line. A line already in the
    // target language shows its source text instead of being translated.
    let lineSources = languageDetection.resolveSources(for: result.lines.map(\.text), configured: configured)

    // Whether pixel sampling ran for this capture: only then does a nil style
    // mean "unusable patch" (the region-capture path samples nothing).
    let sampledStyles = !capture.styles.isEmpty

    // Reuse line identity when the source text matches the previous OCR
    // pass, so SwiftUI's transitions stay stable across live captures.
    let previousByText = Dictionary(grouping: state.overlayLines, by: \.sourceText)
      .mapValues { Array($0.reversed()) }

    var reused = previousByText
    var newLines = [OverlayLine]()
    var keys = [UUID: TranslationCacheKey]()
    // Pending translations grouped by source language, each tagged with its
    // vertical position so batches can paint top-to-bottom.
    var groups = [String: (source: Locale.Language, items: [(line: TranslationLine, y: CGFloat)])]()

    for (index, line) in result.lines.enumerated() {
      // Noise filter: nothing draws where translation adds nothing — symbol
      // and single-character lines, lines already in the target language, and
      // lines whose translation came back identical to the source.
      guard isTranslatable(line.text) else { continue }
      let source = lineSources[index].localeLanguage
      guard source.languageCode != target.languageCode else { continue }
      let key = TranslationCacheKey(
        source: source.maximalIdentifier,
        strategy: strategy,
        target: targetLanguage.code,
        text: line.text
      )
      let cached = cache[key]
      if let cached {
        // A cache hit is engine evidence too — those entries only exist
        // because a translation into this target once succeeded.
        state.successfulTargets.insert(targetLanguage.code)
        // Identity translation: the "translated" text is the source text —
        // drawing it would just repaint what's already on screen.
        if cached == line.text { continue }
      }

      // Freshly sampled every tick — the pixels behind a line can change
      // (window moved, theme switched) even when its text didn't.
      let style = index < capture.styles.count ? capture.styles[index] : nil
      // A missing style no longer hides the line. The sampler now always
      // returns one (clean erase, best-effort erase, or chip), so nil means
      // the pixels were unreadable — rare — and even then the translation is
      // worth more than the blank space where it used to be.
      _ = sampledStyles

      var overlayLine: OverlayLine
      if var bucket = reused[line.text], let recycled = bucket.popLast() {
        overlayLine = recycled
        overlayLine.box = line.boundingBoxNormalized
        overlayLine.rowCount = line.rowCount
        overlayLine.isVerticalBlock = line.isVerticalBlock
        overlayLine.verticalCharScale = line.verticalCharScale
        overlayLine.style = style
        if let cached {
          overlayLine.translated = cached
        }
        reused[line.text] = bucket
      } else {
        overlayLine = OverlayLine(
          id: uuid(),
          box: line.boundingBoxNormalized,
          sourceText: line.text,
          translated: cached,
          style: style,
          rowCount: line.rowCount,
          isVerticalBlock: line.isVerticalBlock,
          verticalCharScale: line.verticalCharScale
        )
      }

      newLines.append(overlayLine)
      if overlayLine.translated == nil {
        keys[overlayLine.id] = key
        groups[source.maximalIdentifier, default: (source, [])].items.append((
          line: TranslationLine(id: overlayLine.id, text: overlayLine.sourceText),
          y: overlayLine.box.minY
        ))
      }
    }

    state.overlayLines = newLines

    // Window mode draws a blurred screenshot backdrop in the detached window;
    // In-place mode draws chips directly on the overlay, so no backdrop.
    let background: Effect<Action>
    if windowMode, let data = capture.imageData {
      if state.isBlurringBackground {
        // Leave the running blur alone. Restarting it on every tick (what
        // cancelInFlight did) meant a blur slower than the capture interval
        // never finished at all — and the detached window shows a spinner until
        // the first backdrop lands, so it spun forever. Skipping instead makes
        // the backdrop trail the capture by at most one blur.
        background = .none
      } else {
        state.isBlurringBackground = true
        let lines = newLines
        let size = capture.imageSize
        background = .run { send in
          // Pure Core Graphics / Core Image — runs off the main actor.
          let bg = blurredBackground(baseData: data, lines: lines, pixelSize: size)
          await send(.backgroundReady(bg))
        }
        .cancellable(id: CancelID.background)
      }
    } else {
      state.backgroundImageData = nil
      state.isBlurringBackground = false
      background = .cancel(id: CancelID.background)
    }

    state.isTranslating = !groups.isEmpty
    if groups.isEmpty {
      return .merge(background, .cancel(id: CancelID.translation))
    }

    let batches = Array(groups.values)
    let targetCode = targetLanguage.code
    let translate = Effect<Action>.run { send in
      // Chips update as results stream back; translationCompleted clears the
      // spinner once every batch finishes. Each language group is sorted
      // top-to-bottom and split into a small first chunk plus larger rest, so
      // the text at the top of the screen — what the user is reading — paints
      // from the first, fastest round-trip instead of waiting on one big batch.
      await withTaskGroup(of: Void.self) { group in
        for batch in batches {
          group.addTask {
            let ordered = batch.items.sorted { $0.y < $1.y }.map(\.line)
            var chunks = [Array(ordered.prefix(12))]
            var rest = Array(ordered.dropFirst(12))
            while !rest.isEmpty {
              chunks.append(Array(rest.prefix(48)))
              rest.removeFirst(min(48, rest.count))
            }
            for chunk in chunks where !chunk.isEmpty {
              do {
                for try await result in translation.translateBatch(chunk, batch.source, target, strategy) {
                  if let key = keys[result.id] {
                    await send(.translationResponse(lineID: result.id, key: key, translated: result.text))
                  }
                }
              } catch is CancellationError {
                return
              } catch {
                await send(.translationFailed(message: error.localizedDescription, target: targetCode))
                return
              }
            }
          }
        }
      }
      await send(.translationCompleted)
    }
    .cancellable(id: CancelID.translation, cancelInFlight: true)
    return .merge(background, translate)
  }

  private struct TickOutcome {
    var capture: LiveCapture?
    var frameHash: Int?
    var styleMemo: [StyleMemoKey: OverlayLineStyle?]
  }

  private func runCapture(
    settings: AppSettings,
    overlayFrame: OverlayFrame,
    excludedWindowIDs: [CGWindowID],
    previousFrameHash: Int?,
    styleMemo: [StyleMemoKey: OverlayLineStyle?],
    domOwnedWindows: Set<CGWindowID>,
    renderableTexts: Set<String>,
    eraseEnabled: Bool
  ) async throws -> TickOutcome {
    let tickStart = CFAbsoluteTimeGetCurrent()
    // The live overlay is always placed over a region while running, so capture
    // that region (excluding our own windows via the bundle id below).
    //
    // Both stages are bounded separately so the log names whichever one stalled:
    // ScreenCaptureKit and Vision each talk to a daemon that is cold on the first
    // use after an idle period and can stop answering entirely.
    let image = try await withDeadline(
      CaptureDeadline.screenCapture,
      stage: .screenCapture,
      clock: clock
    ) { [screenCapture] in
      try await screenCapture.captureImage(
        overlayFrame.rect,
        excludedWindowIDs,
        displayID(coveringMostOf: overlayFrame.rect),
        Bundle.main.bundleIdentifier
      )
    }
    // Text extraction is the expensive part of a tick; skip it entirely when
    // the frame's pixels haven't changed since the last processed tick.
    let frameHash = frameHash(of: image)
    if let frameHash, frameHash == previousFrameHash {
      return TickOutcome(capture: nil, frameHash: frameHash, styleMemo: styleMemo)
    }

    // Per-app AX-vs-OCR gate. Verdict unknown: run OCR (the safe baseline) AND
    // an AX read, judge richness, and remember for the session. AX verdict:
    // read the tree only — no recognition cost, which is what affords the
    // fast tick. OCR verdict: ZERO AX contact from then on — Electron apps
    // flip into screen-reader mode when an assistive client reads their tree,
    // so the app under the overlay must never be touched once OCR won.
    let framePixelSize = CGSize(width: image.width, height: image.height)
    let captureMs = (CFAbsoluteTimeGetCurrent() - tickStart) * 1000
    let textStart = CFAbsoluteTimeGetCurrent()

    // PER-WINDOW SOURCING. The whole screen is not one app: each visible
    // window is sourced from the app that owns it (AX where that app's
    // verdict qualifies, pixels otherwise), lines are clipped to the window's
    // unoccluded area, and the sets are merged. Sourcing the entire screen
    // from whichever app happened to be frontmost is what made WhatsApp's
    // announcements take over the screen the moment he clicked into it.
    var lines = [OCRResult.Line]()
    var offscreen = [String]()
    var usedAX = false

    let enumerateStart = CFAbsoluteTimeGetCurrent()
    let windows = await axReader.visibleWindows(overlayFrame.rect)
    let enumerateMs = (CFAbsoluteTimeGetCurrent() - enumerateStart) * 1000
    var walkMs = 0.0
    var ocrMs = 0.0
    var mergeMs = 0.0
    // One AX read per app (not per window), front-most apps first, capped so a
    // crowded screen can't blow the tick budget.
    var appOrder = [String]()
    var appWindows = [String: [AXWindowInfo]]()
    for window in windows {
      if appWindows[window.bundleID] == nil {
        appWindows[window.bundleID] = []
        appOrder.append(window.bundleID)
      }
      appWindows[window.bundleID]?.append(window)
    }

    var axCoveredAreas = [CoveredRegion]()
    var axAppCount = 0

    /// Windows stacked in front of `window` — order 0 is frontmost.
    func windowsInFront(of window: AXWindowInfo) -> [CGRect] {
      windows
        .filter { $0.order < window.order && $0.windowID != window.windowID }
        .map(\.normalizedFrame)
    }
    // Why each visible app produced (or did not produce) text this tick. An
    // app that yields nothing must be VISIBLE in the log, not silent — the
    // WhatsApp investigation cost a day precisely because it appeared nowhere.
    var sourceByApp = [String: String]()
    for window in windows where sourceByApp[window.bundleID] == nil {
      sourceByApp[window.bundleID] = "pending"
    }

    // COEXISTENCE. A window translated in the page must never also be
    // translated in pixels: that would double-translate and ghost. Browser
    // windows owned by DOM mode are marked covered, so neither the AX pass
    // nor OCR contributes anything inside them.
    for window in windows where domOwnedWindows.contains(window.windowID) {
      axCoveredAreas.append(CoveredRegion(rect: window.normalizedFrame, occluders: windowsInFront(of: window)))
      sourceByApp[window.bundleID] = "DOM (in-page)"
    }
    let domOwnedBundles = Set(
      windows.filter { domOwnedWindows.contains($0.windowID) }.map(\.bundleID)
    )

    for bundleID in appOrder where !domOwnedBundles.contains(bundleID) {
      // Two apps per tick, not three: each costs a bounded tree walk and the
      // whole text stage has to fit inside the tick interval.
      guard axAppCount < 2 else {
        if sourceByApp[bundleID] == "pending" { sourceByApp[bundleID] = "skipped (AX budget)" }
        break
      }
      guard let appWindowList = appWindows[bundleID], let front = appWindowList.first else { continue }
      let verdict = await AXVerdictMemory.shared.verdict(for: bundleID)
      guard verdict == true else {
        if sourceByApp[bundleID] == "pending" {
          sourceByApp[bundleID] = verdict == false
            ? (AXSourcePolicy.isForcedOCR(bundleID) ? "OCR (policy)" : "OCR (verdict)")
            : "OCR (unjudged)"
        }
        continue
      }
      let walkStart = CFAbsoluteTimeGetCurrent()
      let axRead = await axReader.readApp(front.pid, bundleID, overlayFrame.rect)
      walkMs += (CFAbsoluteTimeGetCurrent() - walkStart) * 1000
      guard let axResult = axRead else {
        sourceByApp[bundleID] = "AX (read failed)"
        continue
      }
      if axResult.isAnnouncementHeavy {
        await AXVerdictMemory.shared.set(false, for: bundleID)
        await axReader.releaseBridge(front.pid)
        Log.capture.notice(
          "AX demoted to OCR for \(bundleID, privacy: .public): announcement-heavy tree (\(axResult.announcementCount, privacy: .public) rejected vs \(axResult.acceptedCount, privacy: .public) accepted)"
        )
        continue
      }
      // Keep only lines that fall inside this app's own windows and are not
      // hidden behind a window stacked in front of them.
      let occluders = windows.filter { candidate in
        candidate.bundleID != bundleID && candidate.order < front.order
      }
      var escaped = 0
      let kept = axResult.lines.filter { line in
        let box = line.boundingBoxNormalized
        let center = CGPoint(x: box.midX, y: box.midY)
        // Containment is checked on the WHOLE box, not just its center: a line
        // must be physically inside the window it came from or it is not drawn.
        // The menu bar belongs to the frontmost app's tree but sits outside its
        // window frame, so it is allowed only when the line lies ENTIRELY in
        // that strip — a y-only test is what let mis-mapped lines masquerade as
        // menu-bar items in v7.
        let inMenuBar = front.order == 0 && box.maxY <= menuBarFraction
        // Finder owns the desktop: icon labels are real, visible text that
        // legitimately sits outside any Finder WINDOW, so containment can
        // never hold for them. Exempt it the way the menu bar is exempted,
        // instead of logging 24 dropped lines every single tick.
        let isDesktopOwner = bundleID == "com.apple.finder"
        let inOwnWindow = appWindowList.contains { window in
          let overlap = window.normalizedFrame.intersection(box)
          guard !overlap.isNull, box.width > 0, box.height > 0 else { return false }
          return (overlap.width * overlap.height) / (box.width * box.height) >= 0.9
        }
        guard inOwnWindow || inMenuBar || isDesktopOwner else {
          escaped += 1
          return false
        }
        return !occluders.contains { $0.normalizedFrame.contains(center) }
      }
      if escaped > 0 {
        Log.capture.error(
          "Dropped \(escaped, privacy: .public) line(s) from \(bundleID, privacy: .public) outside their source window"
        )
      }
      sourceByApp[bundleID] = "AX"
      guard !kept.isEmpty else {
        sourceByApp[bundleID] = "AX (0 lines)"
        continue
      }
      // Chromium hands back one box per inline fragment; stitch them into
      // real lines BEFORE translation so the engine sees sentences.
      let mergeStart = CFAbsoluteTimeGetCurrent()
      lines.append(contentsOf: LineMerger.merge(kept, pixelSize: framePixelSize))
      mergeMs += (CFAbsoluteTimeGetCurrent() - mergeStart) * 1000
      offscreen.append(contentsOf: axResult.offscreenTexts)
      axCoveredAreas.append(contentsOf: appWindowList.map { window in
        CoveredRegion(rect: window.normalizedFrame, occluders: windowsInFront(of: window))
      })
      usedAX = true
      axAppCount += 1
    }

    // Pixels cover everything AX did not claim — desktop, menu bar, and every
    // window whose app is OCR-sourced or still unjudged.
    let uncovered = uncoveredFraction(of: axCoveredAreas)
    if uncovered > 0.05 || lines.isEmpty {
      let ocrStart = CFAbsoluteTimeGetCurrent()
      let ocrResult = try await withDeadline(CaptureDeadline.ocr, stage: .ocr, clock: clock) { [ocr] in
        try await ocr.recognizeText(image, settings.languages.source)
      }
      ocrMs = (CFAbsoluteTimeGetCurrent() - ocrStart) * 1000
      let ocrLines = ocrResult.lines.filter { line in
        let center = CGPoint(x: line.boundingBoxNormalized.midX, y: line.boundingBoxNormalized.midY)
        return !axCoveredAreas.contains { $0.contains(center) }
      }
      lines.append(contentsOf: LineMerger.merge(ocrLines, pixelSize: framePixelSize))

      // Judge any app still unjudged, using this OCR pass as the yardstick.
      for bundleID in appOrder.prefix(3) where !domOwnedBundles.contains(bundleID) {
        guard await AXVerdictMemory.shared.verdict(for: bundleID) == nil else { continue }
        guard let appWindowList = appWindows[bundleID], let front = appWindowList.first else { continue }
        guard let axResult = await axReader.readApp(front.pid, bundleID, overlayFrame.rect) else { continue }
        // Compare only within this app's own windows — screen-wide totals
        // would judge an app by text it doesn't own.
        let ocrCharsInWindows = ocrResult.lines.reduce(0) { total, line in
          let center = CGPoint(x: line.boundingBoxNormalized.midX, y: line.boundingBoxNormalized.midY)
          return appWindowList.contains { $0.normalizedFrame.contains(center) } ? total + line.text.count : total
        }
        let useAX = !axResult.isAnnouncementHeavy
          && axResult.visibleChars >= max(40, ocrCharsInWindows * 3 / 5)
        await AXVerdictMemory.shared.set(useAX, for: bundleID)
        if !useAX {
          await axReader.releaseBridge(front.pid)
        }
        Log.capture.notice(
          "AX verdict for \(bundleID, privacy: .public): \(useAX ? "AX" : "OCR", privacy: .public) (ax=\(axResult.visibleChars, privacy: .public) ocr=\(ocrCharsInWindows, privacy: .public) chars, announcements=\(axResult.announcementCount, privacy: .public))"
        )
      }
    }

    // Log each app's standing source once per session.
    for bundleID in appOrder.prefix(3) {
      guard
        let verdict = await AXVerdictMemory.shared.verdict(for: bundleID),
        await AXVerdictMemory.shared.shouldLogDecision(for: bundleID)
      else { continue }
      let reason = AXSourcePolicy.isForcedOCR(bundleID) ? "policy override" : "session verdict"
      Log.capture.notice(
        "Text source \(bundleID, privacy: .public): \(verdict ? "AX" : "OCR", privacy: .public) (\(reason, privacy: .public))"
      )
    }

    // One line per visible app, every tick (rate-limited by the caller).
    if Self.shouldLogSources() {
      for window in windows {
        let bundleID = window.bundleID
        guard let source = sourceByApp[bundleID] else { continue }
        let owned = lines.filter { window.normalizedFrame.contains(
          CGPoint(x: $0.boundingBoxNormalized.midX, y: $0.boundingBoxNormalized.midY)
        ) }.count
        Log.capture.notice(
          "Source \(bundleID, privacy: .public): \(source == "pending" ? "OCR (screen)" : source, privacy: .public) -> \(owned, privacy: .public) lines"
        )
        sourceByApp[bundleID] = nil
      }
    }

    // Stable top-to-bottom order across mixed sources.
    lines.sort {
      let a = $0.boundingBoxNormalized
      let b = $1.boundingBoxNormalized
      return abs(a.minY - b.minY) < 0.004 ? a.minX < b.minX : a.minY < b.minY
    }
    let result = OCRResult(lines: lines)

    let textMs = (CFAbsoluteTimeGetCurrent() - textStart) * 1000
    let sampleStart = CFAbsoluteTimeGetCurrent()

    // Native-look colors: re-sample only lines whose text or frame changed;
    // everything else reuses the memoized style from previous ticks.
    // ONLY sample lines that can actually render this frame.
    //
    // Erase is per-pixel work; translation runs at ~130 chars/second. Sampling
    // every detected line meant doing the most expensive work in the app for
    // ~100 lines whose translations would not exist for tens of seconds — and
    // on a full screen that pinned a core and wedged the tick entirely. A line
    // earns its patch once it HAS a translation (cache hit or arrived
    // earlier); newly translated lines get theirs on the next tick, one tick
    // late and free of charge.
    var newMemo = [StyleMemoKey: OverlayLineStyle?]()
    var styles = [OverlayLineStyle?]()
    styles.reserveCapacity(result.lines.count)
    LineStyleSampler.resetTally()
    let sampleDeadline = CFAbsoluteTimeGetCurrent() + Self.sampleBudgetSeconds
    var sampled = 0
    var skippedForBudget = 0
    for line in result.lines {
      let key = StyleMemoKey(text: line.text, box: line.boundingBoxNormalized)
      if let memoized = styleMemo[key] ?? newMemo[key] {
        newMemo[key] = memoized
        styles.append(memoized)
        continue
      }
      guard eraseEnabled, renderableTexts.contains(line.text) else {
        styles.append(nil)
        continue
      }
      // Hard time budget: a tick may never outrun its own interval. Lines
      // beyond the budget simply wait for the next tick.
      guard CFAbsoluteTimeGetCurrent() < sampleDeadline else {
        skippedForBudget += 1
        styles.append(nil)
        continue
      }
      let style = LineStyleSampler.style(for: line, in: image)
      newMemo[key] = style
      styles.append(style)
      sampled += 1
    }
    if skippedForBudget > 0 {
      Log.capture.notice(
        "Sampling budget hit: \(sampled, privacy: .public) sampled, \(skippedForBudget, privacy: .public) deferred to next tick"
      )
    }

    let sampleMs = (CFAbsoluteTimeGetCurrent() - sampleStart) * 1000
    Log.capture.notice(
      "Tick \(usedAX ? "AX" : "OCR", privacy: .public): capture \(String(format: "%.0f", captureMs), privacy: .public) + text \(String(format: "%.0f", textMs), privacy: .public) [enum \(String(format: "%.0f", enumerateMs), privacy: .public) / walk \(String(format: "%.0f", walkMs), privacy: .public) / ocr \(String(format: "%.0f", ocrMs), privacy: .public) / merge \(String(format: "%.0f", mergeMs), privacy: .public)] + sample \(String(format: "%.0f", sampleMs), privacy: .public) = \(String(format: "%.0f", captureMs + textMs + sampleMs), privacy: .public)ms for \(result.lines.count, privacy: .public) lines"
    )

    // What fraction of lines could be cleanly erased? Lines without a style
    // render nothing at all now (no blur), so this is the honest quality
    // number for the erase path.
    let cleanCount = styles.reduce(0) { $0 + ($1?.quality == .clean ? 1 : 0) }
    let bestEffortCount = styles.reduce(0) { $0 + ($1?.quality == .bestEffort ? 1 : 0) }
    let chipCount = styles.reduce(0) { $0 + ($1?.quality == .chip ? 1 : 0) }
    if !styles.isEmpty {
      let reasons = LineStyleSampler.tally
        .sorted { $0.value > $1.value }
        .map { "\($0.key)=\($0.value)" }
        .joined(separator: " ")
      Log.capture.notice(
        "Erase coverage: \(cleanCount, privacy: .public) clean, \(bestEffortCount, privacy: .public) best-effort, \(chipCount, privacy: .public) chip of \(styles.count, privacy: .public) — ALL rendered [\(reasons, privacy: .public)]"
      )
    }

    // Only carry the screenshot when Window mode needs it for the backdrop.
    let needsImage = settings.overlay.liveMode == .window
    let capture = LiveCapture(
      imageData: needsImage ? image.pngData : nil,
      imageSize: CGSize(width: image.width, height: image.height),
      result: result,
      styles: styles,
      usedAX: usedAX,
      offscreenTexts: offscreen
    )
    return TickOutcome(capture: capture, frameHash: frameHash, styleMemo: newMemo)
  }

  /// Per-tile hash of a thumbnail: each tile is a 10x10 pixel block, hashed
  /// from its raw bytes. Cheap enough for 20Hz and sensitive enough that a
  /// character-sized change lands in some tile.
  private func tileHashes(of image: CGImage) -> [Int]? {
    let width = Grid.thumbWidth
    let height = Grid.thumbHeight
    guard
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )
    else { return nil }
    context.interpolationQuality = .low
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let base = context.data else { return nil }
    let pixels = base.bindMemory(to: UInt8.self, capacity: width * height * 4)

    let tileW = width / Grid.columns
    let tileH = height / Grid.rows
    var hashes = [Int](repeating: 0, count: Grid.columns * Grid.rows)
    for ty in 0 ..< Grid.rows {
      for tx in 0 ..< Grid.columns {
        var hasher = Hasher()
        for y in ty * tileH ..< (ty + 1) * tileH {
          for x in tx * tileW ..< (tx + 1) * tileW {
            let offset = (y * width + x) * 4
            hasher.combine(pixels[offset])
            hasher.combine(pixels[offset + 1])
            hasher.combine(pixels[offset + 2])
          }
        }
        hashes[ty * Grid.columns + tx] = hasher.finalize()
      }
    }
    return hashes
  }

  /// Fingerprint of the on-screen window layout — pid plus bounds of every
  /// normal-level window. Any move, resize, close, hide, or space change
  /// alters it, which is the instant-drop trigger.
  private func windowLayoutFingerprint() -> Int {
    guard
      let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
      ) as? [[String: Any]]
    else { return 0 }
    var hasher = Hasher()
    for window in windows {
      guard
        let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
        let pid = window[kCGWindowOwnerPID as String] as? pid_t,
        let bounds = window[kCGWindowBounds as String] as? [String: CGFloat]
      else { continue }
      hasher.combine(pid)
      hasher.combine(Int(bounds["X"] ?? 0))
      hasher.combine(Int(bounds["Y"] ?? 0))
      hasher.combine(Int(bounds["Width"] ?? 0))
      hasher.combine(Int(bounds["Height"] ?? 0))
    }
    return hasher.finalize()
  }

  /// BCP-47 down to the base language code the browser engine expects
  /// ("es-ES" -> "es"); Apple Translation keeps the full identifier.
  private func shortCode(_ language: Language) -> String {
    language.localeLanguage.languageCode?.identifier ?? String(language.code.prefix(2))
  }

  /// Match an on-screen window to the browser's own window list.
  ///
  /// Chromium lineage does NOT mean Chrome's scripting dictionary: Arc omits
  /// `bounds` entirely, so a frame-only match can never succeed there and DOM
  /// mode would silently never run on it. The chain degrades instead:
  /// bounds where supported (Chrome/Brave/Edge), else window TITLE against
  /// CGWindowList's kCGWindowName (verified exact on Arc), else list order.
  private func matchWindow(
    refs: [BrowserWindowRef],
    onScreenFrame: CGRect,
    onScreenName: String,
    ordinal: Int,
    capabilities: BrowserCapabilities
  ) -> (ref: BrowserWindowRef, strategy: String)? {
    // Hidden windows never consume the translation pipe, whatever the
    // correlation strategy says.
    let usable = refs.filter { candidate in
      guard candidate.reachable else { return false }
      if candidate.minimized == true { return false }
      if candidate.visible == false { return false }
      return true
    }
    guard !usable.isEmpty else { return nil }

    if capabilities.bounds {
      let hit = usable.first { candidate in
        guard let frame = candidate.frame else { return false }
        let dx: CGFloat = abs(frame.minX - onScreenFrame.minX)
        let dy: CGFloat = abs(frame.minY - onScreenFrame.minY)
        let dw: CGFloat = abs(frame.width - onScreenFrame.width)
        return dx <= 6 && dy <= 6 && dw <= 6
      }
      if let hit { return (hit, "bounds") }
    }

    if capabilities.title, !onScreenName.isEmpty {
      let titleHits = usable.filter { $0.title == onScreenName }
      if titleHits.count == 1, let hit = titleHits.first { return (hit, "title") }
      if titleHits.count > 1, let hit = titleHits.first {
        // Duplicate titles (two windows on the same page): ambiguous, so say
        // so rather than pretending the match is sound.
        Log.capture.notice(
          "Window match ambiguous: \(titleHits.count, privacy: .public) windows titled the same — using the first"
        )
        return (hit, "title-ambiguous")
      }
    }

    if ordinal < usable.count { return (usable[ordinal], "order") }
    return nil
  }

  /// Visible Chromium windows right now: bundle id, window number, and frame
  /// in CG space. DOM mode works per WINDOW — a browser window that is
  /// minimised, on another Space, or simply not on screen must not consume
  /// the translation pipe, which is a global ~130 chars/s resource.
  private func visibleChromiumWindows() -> [(bundleID: String, windowID: CGWindowID, frame: CGRect, name: String)] {
    guard
      let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
      ) as? [[String: Any]]
    else { return [] }
    var result = [(bundleID: String, windowID: CGWindowID, frame: CGRect, name: String)]()
    for window in windows {
      guard
        let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
        let pid = window[kCGWindowOwnerPID as String] as? pid_t,
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
        ChromiumBrowsers.isSupported(bundleID),
        let bounds = window[kCGWindowBounds as String] as? [String: CGFloat]
      else { continue }
      let frame = CGRect(
        x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0,
        width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0
      )
      guard frame.width >= 200, frame.height >= 150 else { continue }
      result.append((
        bundleID,
        window[kCGWindowNumber as String] as? CGWindowID ?? 0,
        frame,
        window[kCGWindowName as String] as? String ?? ""
      ))
    }
    return result
  }

  /// Chromium browsers with a visible window right now — the apps DOM mode
  /// owns. Window-list only; no AX, no capture.
  private func visibleChromiumBundleIDs() -> [String] {
    guard
      let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
      ) as? [[String: Any]]
    else { return [] }
    var seen = [String]()
    for window in windows {
      guard
        let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
        let pid = window[kCGWindowOwnerPID as String] as? pid_t,
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
        ChromiumBrowsers.isSupported(bundleID),
        !seen.contains(bundleID)
      else { continue }
      seen.append(bundleID)
    }
    return seen
  }

  /// Rate limiter for the per-app source lines: informative, not chatty.
  nonisolated(unsafe) private static var lastSourceLog = 0.0

  private static func shouldLogSources() -> Bool {
    let now = CFAbsoluteTimeGetCurrent()
    guard now - lastSourceLog > 5 else { return false }
    lastSourceLog = now
    return true
  }

  /// Ceiling on pixel sampling per tick. The AX tick is 200ms, so erase work
  /// must fit well inside it or the loop falls behind and never recovers.
  private static let sampleBudgetSeconds: Double = 0.05

  /// A window's claimed area MINUS whatever is stacked in front of it.
  ///
  /// Claiming a whole window rect assumed nothing overlapped it. When
  /// WhatsApp sits fully inside Arc's rect but in front of it, Arc's AX claim
  /// swallowed WhatsApp's pixels, OCR skipped the region, and WhatsApp
  /// produced zero lines. Both consumers of the covered set are point tests,
  /// so subtracting occluders needs no rectangle geometry — just ask whether
  /// the point is inside this window and not inside anything above it.
  struct CoveredRegion {
    var rect: CGRect
    var occluders: [CGRect]

    func contains(_ point: CGPoint) -> Bool {
      guard rect.contains(point) else { return false }
      return !occluders.contains { $0.contains(point) }
    }
  }

  /// Grid tiles a normalized rect touches.
  private func tilesOf(_ rect: CGRect) -> Set<Int> {
    let x0 = max(0, min(Grid.columns - 1, Int(rect.minX * CGFloat(Grid.columns))))
    let x1 = max(0, min(Grid.columns - 1, Int(rect.maxX * CGFloat(Grid.columns))))
    let y0 = max(0, min(Grid.rows - 1, Int(rect.minY * CGFloat(Grid.rows))))
    let y1 = max(0, min(Grid.rows - 1, Int(rect.maxY * CGFloat(Grid.rows))))
    var tiles = Set<Int>()
    for y in y0 ... y1 {
      for x in x0 ... x1 { tiles.insert(y * Grid.columns + x) }
    }
    return tiles
  }

  /// Height of the macOS menu bar as a fraction of a full-screen capture —
  /// the strip that belongs to the frontmost app's tree but sits outside its
  /// window frame. Deliberately generous; it only widens what the frontmost
  /// app may contribute up top.
  private var menuBarFraction: CGFloat { 0.028 }

  /// Share of the capture region no AX-sourced window claims, by sampling a
  /// coarse grid. Cheap and good enough to decide whether pixels are needed
  /// this tick (exact rectangle subtraction would cost more than it saves).
  private func uncoveredFraction(of covered: [CoveredRegion]) -> CGFloat {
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

  /// A cheap content hash of the frame: every 4th 8-byte word of the raw
  /// bitmap plus its length. Any visible change (text spans hundreds of
  /// contiguous bytes per row) lands on sampled words; a change smaller than a
  /// few pixels can theoretically slip through, which is acceptable for a
  /// translation overlay. Returns nil when the bytes are unavailable — the
  /// caller then always processes the tick.
  private func frameHash(of image: CGImage) -> Int? {
    guard let cfData = image.dataProvider?.data else { return nil }
    let data = cfData as Data
    var hasher = Hasher()
    hasher.combine(data.count)
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      let words = raw.bindMemory(to: UInt64.self)
      var index = 0
      while index < words.count {
        hasher.combine(words[index])
        index += 4
      }
    }
    return hasher.finalize()
  }
}
