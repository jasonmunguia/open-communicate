import AppKit
import Sharing
import SwiftUI

// MARK: - OverlayWindowController

/// Owns the chromeless overlay window. The window is statically click-through
/// (`ignoresMouseEvents`), immovable, and unresizable — it renders translated
/// text fills and nothing else. Placement is controlled exclusively from the
/// popover (re-select / show-hide), so no cursor tracking, no drag zones, no
/// resize edges, and it can never intercept a tap meant for the app below.
@MainActor
final class OverlayWindowController: NSObject {

  // MARK: Internal

  var windowID: CGWindowID? {
    guard let window else { return nil }
    return CGWindowID(window.windowNumber)
  }

  /// Retained for the OverlayClient surface. The chromeless overlay draws no
  /// controls, so nothing fires this anymore; popover controls drive the store
  /// directly.
  func setEventHandler(_ handler: @escaping @Sendable (OverlayUserAction) -> Void) {
    eventHandler = handler
  }

  func update(_ state: OverlayRenderState) {
    // Renders arrive whenever any observed state changes, and plenty of those
    // changes don't affect the overlay. Skip the identical ones outright.
    guard state != lastState else { return }
    lastState = state
    assign(state)

    if state.isVisible {
      let isNewWindow = window == nil
      showWindowIfNeeded()
      if let window {
        // Snap to the stored frame on first show or whenever a fresh placement
        // arrives. The user can't drag or resize the overlay, so the stored
        // frame is always authoritative.
        if isNewWindow || state.placementID != lastPlacementID {
          window.setFrame(overlayFrame.rect, display: true)
          window.orderFront(nil)
        }
      }
      if state.isHiddenVisually {
        // Visual-only hide: the session keeps running underneath; alpha 0
        // makes re-show instant. (stopHoverFade resets alpha to 1 first.)
        stopHoverFade()
        window?.alphaValue = 0
      } else {
        window?.alphaValue = 1
        // Hide-on-hover keeps working without any interception: a global
        // observe-only monitor fades the window while the cursor is over it.
        if state.hideOnHover {
          startHoverFade()
        } else {
          stopHoverFade()
        }
      }
    } else {
      stopHoverFade()
      teardownWindows()
    }
    lastPlacementID = state.placementID

    // In Window mode the translation lives in a detached panel; the overlay
    // itself renders nothing.
    let showResult = state.isVisible && !state.isHiddenVisually && model.isWindowFrame && !state.lines.isEmpty
    updateResultWindow(visible: showResult)
  }

  // MARK: Private

  @Shared(.overlayFrame) private var overlayFrame

  private let model = OverlayWindowModel()
  private var window: OverlayPanel?
  private var resultWindow: NSPanel?
  private var lastPlacementID = 0
  private var lastState: OverlayRenderState?
  private var eventHandler: (@Sendable (OverlayUserAction) -> Void)?
  private var hoverMonitor: Any?

  /// Writes only what changed. `@Observable` notifies on every assignment, equal
  /// value or not, so blindly re-assigning `lines` or the backdrop `Data` on each
  /// render invalidated the whole overlay view tree at the live capture rate.
  private func assign(_ state: OverlayRenderState) {
    if model.lines != state.lines { model.lines = state.lines }
    if model.hideOnHover != state.hideOnHover { model.hideOnHover = state.hideOnHover }
    if model.isTranslating != state.isTranslating { model.isTranslating = state.isTranslating }
    if model.isLive != state.isLive { model.isLive = state.isLive }
    if model.liveMode != state.liveMode { model.liveMode = state.liveMode }
    if model.backgroundImageData != state.backgroundImageData {
      model.backgroundImageData = state.backgroundImageData
    }
    if model.imageSize != state.imageSize { model.imageSize = state.imageSize }
    if model.translationUnavailable != state.translationUnavailable {
      model.translationUnavailable = state.translationUnavailable
    }
    if model.isPreparingRecognition != state.isPreparingRecognition {
      model.isPreparingRecognition = state.isPreparingRecognition
    }
  }

  /// Releases both overlay windows rather than just hiding them.
  ///
  /// `orderOut` leaves the hosting views mounted, and SwiftUI keeps animating
  /// them inside an invisible window for the rest of the process's life, and the
  /// model carries stale state into the next use. Both windows are cheap to
  /// rebuild on the next show, which also re-snaps them to the stored frame.
  private func teardownWindows() {
    window?.orderOut(nil)
    window = nil
    resultWindow?.orderOut(nil)
    resultWindow = nil
  }

  private func showWindowIfNeeded() {
    if window != nil { return }

    let panel = OverlayPanel(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 280),
      styleMask: [.borderless, .fullSizeContentView, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    // Fully inert: every event falls through to the app underneath, always.
    panel.ignoresMouseEvents = true
    panel.isMovable = false
    panel.isMovableByWindowBackground = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .floating
    panel.isFloatingPanel = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.worksWhenModal = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

    let hosting = NSHostingView(rootView: OverlayRootView(model: model))
    hosting.frame = panel.contentLayoutRect
    hosting.autoresizingMask = [.width, .height]
    panel.contentView = hosting
    window = panel
  }

  /// Observe-only global mouse monitor for "hide on hover": fades the overlay
  /// while the cursor is over it so the original text is readable. Global
  /// monitors watch events delivered to OTHER apps — with the window
  /// click-through, that is every event — and cannot swallow or alter them.
  private func startHoverFade() {
    guard hoverMonitor == nil else { return }
    hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let window = self?.window else { return }
        window.alphaValue = window.frame.contains(NSEvent.mouseLocation) ? 0 : 1
      }
    }
  }

  private func stopHoverFade() {
    if let hoverMonitor { NSEvent.removeMonitor(hoverMonitor) }
    hoverMonitor = nil
    window?.alphaValue = 1
  }

  private func updateResultWindow(visible: Bool) {
    guard visible else {
      resultWindow?.orderOut(nil)
      return
    }
    if let resultWindow {
      resultWindow.orderFront(nil)
      return
    }
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
      styleMask: [.borderless, .resizable, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .floating
    panel.isFloatingPanel = true
    panel.isMovableByWindowBackground = true
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    let hosting = NSHostingView(rootView: LiveResultView(model: model))
    panel.contentView = hosting
    resultWindow = panel
    sizeResultWindow(panel)
    panel.orderFront(nil)
  }

  /// Size the detached window to the captured region's aspect and park it in the
  /// bottom-right of the screen. Only done once, on creation — after that the
  /// user owns its position/size.
  private func sizeResultWindow(_ panel: NSPanel) {
    let screen = window?.screen ?? NSScreen.main
    let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    let scale = screen?.backingScaleFactor ?? 2
    guard model.imageSize.width > 0, model.imageSize.height > 0 else { return }

    var w = model.imageSize.width / scale + 20
    var h = model.imageSize.height / scale + 20
    let ratio = min(min(visible.width * 0.4 / w, visible.height * 0.6 / h), 1)
    w *= ratio
    h *= ratio
    panel.setContentSize(CGSize(width: max(220, w), height: max(140, h)))
    panel.setFrameOrigin(CGPoint(x: visible.maxX - panel.frame.width - 24, y: visible.minY + 24))
  }
}

// MARK: - OverlayWindowModel

@Observable
final class OverlayWindowModel {
  var lines = [OverlayLine]()
  var hideOnHover = false
  var isLive = false
  var isTranslating = false
  var liveMode = OverlayLiveMode.inPlace
  var backgroundImageData: Data?
  var imageSize = CGSize.zero
  var translationUnavailable = false
  var isPreparingRecognition = false

  /// In Window mode while live, the overlay renders nothing and the
  /// translation lives in a detached window.
  var isWindowFrame: Bool {
    liveMode == .window && isLive
  }
}

// MARK: - OverlayRootView

private struct OverlayRootView: View {
  let model: OverlayWindowModel

  var body: some View {
    OverlayView(
      lines: model.lines,
      frameOnly: model.isWindowFrame
    )
  }
}

// MARK: - LiveResultView

/// The detached translation window shown in Window live mode: the blurred
/// screenshot with glass translation chips, updating live.
private struct LiveResultView: View {

  // MARK: Internal

  let model: OverlayWindowModel

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .overlay(alignment: .bottom) {
        if model.translationUnavailable {
          TranslationModelHint()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(8)
            .transition(.opacity)
        }
      }
      .animation(.easeOut(duration: 0.15), value: model.translationUnavailable)
      .padding(10)
      .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
  }

  // MARK: Private

  @ViewBuilder
  private var content: some View {
    if let data = model.backgroundImageData, let image = NSImage(data: data) {
      ZStack {
        Image(nsImage: image)
          .resizable()
        TranslationOverlayLayer(lines: model.lines, glass: true)
      }
      .aspectRatio(aspectRatio, contentMode: .fit)
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    } else {
      ProgressView()
    }
  }

  private var aspectRatio: CGFloat {
    guard model.imageSize.height > 0 else { return 1 }
    return model.imageSize.width / model.imageSize.height
  }
}
