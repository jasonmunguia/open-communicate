import AppKit

/// Borderless NSPanel for the chromeless overlay — a pure ghost. It never
/// becomes key or main: it takes no keyboard input, no mouse input
/// (`ignoresMouseEvents` is set by the controller), and can never steal focus
/// from the app it floats above.
final class OverlayPanel: NSPanel {
  override var canBecomeKey: Bool {
    false
  }

  override var canBecomeMain: Bool {
    false
  }
}
