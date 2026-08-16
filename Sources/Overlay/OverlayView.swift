import SwiftUI

// MARK: - OverlayView

/// The chromeless overlay: nothing but the translated text fills. No border,
/// no handles, no banners, no spinner — every control lives in the menu bar
/// popover, and the window underneath is fully click-through, so nothing here
/// may need (or take) a click. Status (translating, model missing, preparing
/// recognition) is surfaced in the popover instead.
struct OverlayView: View {
  let lines: [OverlayLine]
  /// Window live mode: the translation lives in the detached result window,
  /// so the overlay itself renders nothing at all.
  var frameOnly = false

  var body: some View {
    Group {
      if frameOnly || lines.isEmpty {
        Color.clear
      } else {
        TranslationOverlayLayer(lines: lines)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .allowsHitTesting(false)
  }
}
