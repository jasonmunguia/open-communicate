import AppKit
import ComposableArchitecture
import CoreGraphics
import DependenciesMacros
import Foundation
import ScreenCaptureKit

// MARK: - ScreenCaptureClient

@DependencyClient
struct ScreenCaptureClient {
  /// Captures a region of a display.
  ///
  /// `overlayFrame` is in global AppKit screen coordinates (points, bottom-left origin).
  /// Pass `nil` to capture the whole display.
  var captureImage: @Sendable (
    _ overlayFrame: CGRect?,
    _ excludingWindowIDs: [CGWindowID],
    _ displayID: CGDirectDisplayID?,
    _ excludingBundleIdentifier: String?
  ) async throws -> CGImage

  /// Captures a single window by id, independent of what's stacked on top of it
  /// (matches the macOS screenshot window mode).
  var captureWindow: @Sendable (_ windowID: CGWindowID) async throws -> CGImage

  /// A deliberately tiny capture of the region for the high-frequency
  /// invalidation pass. ScreenCaptureKit does the downscale, so it costs a
  /// fraction of a full-resolution grab and never touches Vision.
  var captureThumbnail: @Sendable (
    _ overlayFrame: CGRect?,
    _ excludingWindowIDs: [CGWindowID],
    _ displayID: CGDirectDisplayID?,
    _ excludingBundleIdentifier: String?,
    _ width: Int,
    _ height: Int
  ) async throws -> CGImage
}

// MARK: - SharedCaptureContent

/// Caches the expensive part of every capture.
///
/// `SCShareableContent.excludingDesktopWindows` is an IPC round trip costing
/// tens of milliseconds, and it was being called on EVERY frame of BOTH the
/// production loop and the 20Hz invalidation loop — which is where v8's
/// slowdown came from, not from the pixels. The window inventory changes on
/// human timescales, so it is cached briefly and shared by both callers.
private actor SharedCaptureContent {
  static let shared = SharedCaptureContent()

  private var cached: SCShareableContent?
  private var fetchedAt: Date = .distantPast
  private var inFlight: Task<SCShareableContent, any Error>?

  /// Long enough to spare ~20 IPC round trips a second, short enough that a
  /// newly opened window joins the picture without a perceptible wait.
  private let ttl: TimeInterval = 0.75

  func content() async throws -> SCShareableContent {
    if let cached, Date().timeIntervalSince(fetchedAt) < ttl {
      return cached
    }
    // Collapse concurrent misses (both loops tick together) into one fetch.
    if let inFlight {
      return try await inFlight.value
    }
    let task = Task {
      try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }
    inFlight = task
    defer { inFlight = nil }
    let fresh = try await task.value
    cached = fresh
    fetchedAt = Date()
    return fresh
  }
}

// MARK: - ScreenCaptureError

enum ScreenCaptureError: Error, LocalizedError, Equatable {
  case emptyRegion
  case noDisplay
  case permissionRequired
  case windowUnavailable

  var errorDescription: String? {
    switch self {
    case .emptyRegion:
      "The capture region is empty."
    case .noDisplay:
      "No display available for capture."
    case .permissionRequired:
      "Screen Recording permission is required. Allow it in System Settings and restart the app."
    case .windowUnavailable:
      "That window is no longer available to capture."
    }
  }
}

// MARK: - ScreenCaptureClient + DependencyKey

extension ScreenCaptureClient: DependencyKey {
  static let liveValue = ScreenCaptureClient(
    captureImage: { overlayFrame, excludingWindowIDs, displayID, excludingBundleIdentifier in
      try await ScreenRecordingPermissionTracker.shared.requestIfNeeded()
      let content = try await SharedCaptureContent.shared.content()

      let display = content.displays.first { display in
        if let displayID { return display.displayID == displayID }
        return display.displayID == CGMainDisplayID()
      } ?? content.displays.first

      guard let display else {
        throw ScreenCaptureError.noDisplay
      }

      let nsScreen = NSScreen.screens.first { screen in
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return number?.uint32Value == display.displayID
      }
      let scale = nsScreen?.backingScaleFactor ?? 1

      let filter =
        if
          let excludingBundleIdentifier,
          let excludedApp = content.applications.first(where: { $0.bundleIdentifier == excludingBundleIdentifier })
        {
          SCContentFilter(display: display, excludingApplications: [excludedApp], exceptingWindows: [])
        } else {
          SCContentFilter(
            display: display,
            excludingWindows: content.windows.filter { excludingWindowIDs.contains($0.windowID) }
          )
        }

      let configuration = SCStreamConfiguration()
      configuration.pixelFormat = kCVPixelFormatType_32BGRA
      configuration.showsCursor = false

      if
        let overlayFrame,
        let nsScreen,
        let sourceRect = displayLocalRect(overlayFrame: overlayFrame, screen: nsScreen)
      {
        configuration.sourceRect = sourceRect
        configuration.width = max(1, Int(sourceRect.width * scale))
        configuration.height = max(1, Int(sourceRect.height * scale))
      } else {
        configuration.width = Int(Double(display.width) * scale)
        configuration.height = Int(Double(display.height) * scale)
      }

      return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    },
    captureWindow: { windowID in
      try await ScreenRecordingPermissionTracker.shared.requestIfNeeded()
      let content = try await SharedCaptureContent.shared.content()
      guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
        throw ScreenCaptureError.windowUnavailable
      }

      // The window may live on a non-main display; match its display's backing
      // scale so the screenshot keeps native resolution.
      let display = content.displays.first { $0.frame.intersects(window.frame) }
      let nsScreen = NSScreen.screens.first { screen in
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return number?.uint32Value == display?.displayID
      }
      let scale = nsScreen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2

      let configuration = SCStreamConfiguration()
      configuration.pixelFormat = kCVPixelFormatType_32BGRA
      configuration.showsCursor = false
      configuration.width = max(1, Int(window.frame.width * scale))
      configuration.height = max(1, Int(window.frame.height * scale))

      let filter = SCContentFilter(desktopIndependentWindow: window)
      return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    },
    captureThumbnail: { overlayFrame, excludingWindowIDs, displayID, excludingBundleIdentifier, width, height in
      try await ScreenRecordingPermissionTracker.shared.requestIfNeeded()
      let content = try await SharedCaptureContent.shared.content()
      let display = content.displays.first { display in
        if let displayID { return display.displayID == displayID }
        return display.displayID == CGMainDisplayID()
      } ?? content.displays.first
      guard let display else { throw ScreenCaptureError.noDisplay }

      let nsScreen = NSScreen.screens.first { screen in
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return number?.uint32Value == display.displayID
      }

      let filter =
        if
          let excludingBundleIdentifier,
          let excludedApp = content.applications.first(where: { $0.bundleIdentifier == excludingBundleIdentifier })
        {
          SCContentFilter(display: display, excludingApplications: [excludedApp], exceptingWindows: [])
        } else {
          SCContentFilter(
            display: display,
            excludingWindows: content.windows.filter { excludingWindowIDs.contains($0.windowID) }
          )
        }

      let configuration = SCStreamConfiguration()
      configuration.pixelFormat = kCVPixelFormatType_32BGRA
      configuration.showsCursor = false
      configuration.width = max(8, width)
      configuration.height = max(8, height)
      if
        let overlayFrame,
        let nsScreen,
        let sourceRect = displayLocalRect(overlayFrame: overlayFrame, screen: nsScreen)
      {
        configuration.sourceRect = sourceRect
      }
      return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }
  )
}

extension DependencyValues {
  var screenCapture: ScreenCaptureClient {
    get { self[ScreenCaptureClient.self] }
    set { self[ScreenCaptureClient.self] = newValue }
  }
}

/// Converts an AppKit-global rectangle (points, bottom-left origin) into
/// a display-local rectangle in ScreenCaptureKit's top-left coordinate space.
private func displayLocalRect(overlayFrame: CGRect, screen: NSScreen) -> CGRect? {
  let screenFrame = screen.frame
  let intersection = overlayFrame.intersection(screenFrame)
  guard !intersection.isNull, !intersection.isEmpty else { return nil }
  return CGRect(
    x: intersection.minX - screenFrame.minX,
    y: screenFrame.maxY - intersection.maxY,
    width: intersection.width,
    height: intersection.height
  )
}

// MARK: - ScreenRecordingPermissionTracker

private actor ScreenRecordingPermissionTracker {

  // MARK: Internal

  static let shared = ScreenRecordingPermissionTracker()

  func requestIfNeeded() async throws {
    if CGPreflightScreenCaptureAccess() {
      return
    }

    if hasRequested {
      throw ScreenCaptureError.permissionRequired
    }
    hasRequested = true

    let granted = CGRequestScreenCaptureAccess()
    if !granted || !CGPreflightScreenCaptureAccess() {
      throw ScreenCaptureError.permissionRequired
    }
  }

  // MARK: Private

  private var hasRequested = false

}
