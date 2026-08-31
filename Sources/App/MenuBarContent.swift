import ComposableArchitecture
import Sharing
import SwiftUI

struct MenuBarContent: View {

  // MARK: Internal

  let store: StoreOf<AppFeature>

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      header
      fullScreenButton
      CaptureView(store: store.scope(state: \.capture, action: \.capture))
      languagesSection
      overlaySection
      footer
    }
    .padding(16)
    .frame(width: 300)
  }

  // MARK: Private

  @Environment(\.openWindow) private var openWindow

  @Shared(.settings) private var settings

  /// One tap, no drag: snaps the live overlay onto the whole main display.
  private var fullScreenButton: some View {
    Button {
      store.send(.capture(.fullScreenOverlayRequested))
    } label: {
      HStack(spacing: 8) {
        Image(systemName: "macwindow.on.rectangle")
        Text("Translate Full Screen")
      }
      .font(.body.weight(.medium))
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(.glassProminent)
    .controlSize(.large)
  }

  private var languagesSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("LANGUAGES")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 4)

      HStack {
        Label("Translate to", systemImage: "globe")
        Spacer()
        // Bound straight to the shared settings file, exactly like the
        // Settings window's picker — the two stay in sync automatically.
        // Source stays on Auto (per-line detection); change it in Settings.
        Picker("", selection: Binding($settings.languages.target)) {
          ForEach(pinnedTargets) { language in
            Text(language.displayName).tag(language)
          }
          if !pinnedTargets.isEmpty, !unpinnedTargets.isEmpty {
            Divider()
          }
          ForEach(unpinnedTargets) { language in
            Text(language.displayName).tag(language)
          }
        }
        .labelsHidden()
        .fixedSize()
      }
      .controlSize(.small)
      .padding(.vertical, 8)
      .padding(.horizontal, 12)
      .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }

  /// The languages this app was built around, pinned to the top of the popover picker
  /// in this order. Matched against language/script/region components because
  /// the installed list carries maximal identifiers (e.g. "en-Latn-US").
  private static let pinMatchers: [(language: String, script: String?, region: String?)] = [
    ("en", nil, "US"), // English (US)
    ("es", nil, "ES"), // Spanish (Spain)
    ("zh", "Hans", nil), // Chinese Simplified (Mandarin)
  ]

  private var pinnedTargets: [Language] {
    Self.pinMatchers.compactMap { matcher in
      store.targetLanguages.first { candidate in
        let language = candidate.localeLanguage
        guard language.languageCode?.identifier == matcher.language else { return false }
        if let script = matcher.script, language.script?.identifier != script { return false }
        if let region = matcher.region, language.region?.identifier != region { return false }
        return true
      }
    }
  }

  private var unpinnedTargets: [Language] {
    let pinned = pinnedTargets
    return store.targetLanguages.filter { !pinned.contains($0) }
  }

  private var header: some View {
    HStack(spacing: 7) {
      Image(systemName: "character.bubble.fill")
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.tint)
      Text("SwiftyCrow")
        .font(.headline)
      Spacer()
    }
  }

  private var overlaySection: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("OVERLAY")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 4)

      VStack(spacing: 0) {
        // The master switch: from cold this places a full-screen overlay and
        // goes live in one motion; off stops capturing and translating.
        Toggle(isOn: Binding(
          get: { store.capture.isLive },
          set: { store.send(.capture(.setLive($0))) }
        )) {
          Label("Live translation", systemImage: "dot.radiowaves.left.and.right")
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(.vertical, 8)

        Divider().padding(.leading, 28)

        // Visual-only: the session keeps running while hidden.
        Button {
          store.send(.capture(.toggleLiveOverlayRequested))
        } label: {
          Label(
            store.capture.overlayHidden ? "Show overlay" : "Hide overlay",
            systemImage: store.capture.overlayHidden ? "eye" : "eye.slash"
          )
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!store.capture.overlayActive)
        .padding(.vertical, 8)

        Divider().padding(.leading, 28)

        Button {
          store.send(.capture(.liveSelectRequested))
        } label: {
          Label(
            store.capture.overlayActive ? "Move live overlay…" : "Custom region…",
            systemImage: "viewfinder.rectangular"
          )
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.vertical, 8)

        Divider().padding(.leading, 28)

        HStack {
          Label("Display", systemImage: "rectangle.on.rectangle.angled")
          Spacer()
          Picker("", selection: Binding(
            get: { store.settings.overlay.liveMode },
            set: { mode in store.send(.setLiveMode(mode)) }
          )) {
            ForEach(OverlayLiveMode.allCases) { mode in
              Text(mode.displayName).tag(mode)
            }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .fixedSize()
        }
        .controlSize(.small)
        .disabled(!store.capture.overlayActive)
        .padding(.vertical, 8)

        Divider().padding(.leading, 28)

        // Relocated from the overlay's hidden ⌘C affordance — the chromeless
        // overlay takes no keyboard or mouse input at all.
        Button {
          store.send(.capture(.copyTranslationRequested))
        } label: {
          Label("Copy translation", systemImage: "doc.on.doc")
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!store.capture.overlayActive)
        .padding(.vertical, 8)
      }
      .padding(.horizontal, 12)
      .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
  }

  private var footer: some View {
    HStack(spacing: 14) {
      Button {
        openWindow(id: settingsWindowID)
        NSApp.activate(ignoringOtherApps: true)
      } label: {
        Label("Settings", systemImage: "gearshape")
      }
      .keyboardShortcut(",", modifiers: .command)

      Spacer()

      Button {
        NSApplication.shared.terminate(nil)
      } label: {
        Image(systemName: "power")
      }
      .help("Quit SwiftyCrow")
      .keyboardShortcut("q", modifiers: .command)
    }
    .buttonStyle(.plain)
    .font(.callout)
    .foregroundStyle(.secondary)
  }
}
