import ComposableArchitecture
import Sharing

@Reducer
struct AppFeature {
  @ObservableState
  struct State {
    var capture = CaptureFeature.State()
    var settingsScreen = SettingsFeature.State()
    /// Target languages installed on this Mac, for the popover's quick picker.
    /// Loaded once in `task`, the same way SettingsFeature loads its lists.
    var targetLanguages = [Language]()

    @Shared(.settings) var settings
  }

  enum Action {
    case capture(CaptureFeature.Action)
    case settingsScreen(SettingsFeature.Action)
    case task
    case liveOverlayRequested
    case toggleLiveModeRequested
    case setLiveMode(OverlayLiveMode)
    case targetLanguagesLoaded([Language])
  }

  @Dependency(\.globalShortcuts) var globalShortcuts
  @Dependency(\.languageCatalog) var languageCatalog
  @Dependency(\.overlay) var overlay
  @Dependency(\.translation) var translation
  @Dependency(\.translationCacheStore) var translationCacheStore

  var body: some Reducer<State, Action> {
    Scope(state: \.capture, action: \.capture) {
      CaptureFeature()
    }
    Scope(state: \.settingsScreen, action: \.settingsScreen) {
      SettingsFeature()
    }
    Reduce { state, action in
      switch action {
      case .capture:
        return .none

      case .settingsScreen:
        return .none

      case .task:
        return .merge(
          .run { [languageCatalog] send in
            // Same load SettingsFeature.task does: the target list is every
            // language Apple Translation supports on this device (no OCR
            // intersection — that only constrains the source side).
            let target = await languageCatalog.supported(intersectedWithOCR: false)
            await send(.targetLanguagesLoaded(target))
          },
          .run { send in
            for await event in globalShortcuts.events() {
              switch event {
              case .selectRegion:
                await send(.capture(.selectRegionRequested))
              case .toggleLive:
                await send(.capture(.toggleLiveRequested))
              case .liveOverlay:
                await send(.liveOverlayRequested)
              case .toggleLiveMode:
                await send(.toggleLiveModeRequested)
              case .toggleLiveOverlay:
                await send(.capture(.toggleLiveOverlayRequested))
              }
            }
          },
          .run { [overlay] send in
            // Controls drawn on the overlay (LIVE toggle, close) route back here.
            for await action in overlay.events() {
              switch action {
              case .toggleLive:
                await send(.capture(.toggleLiveRequested))
              case .close:
                await send(.capture(.dismissOverlay))
              }
            }
          },
          .run { [globalShortcuts, settings = state.$settings] _ in
            // config.toml is the source of truth for hotkeys; push it into the
            // registrar on launch and whenever it changes (incl. hand edits).
            for await shortcuts in Observations({ settings.wrappedValue.shortcuts }) {
              for (event, keyPath) in ShortcutEvent.globalKeyPaths {
                globalShortcuts.setShortcut(event, shortcuts[keyPath: keyPath])
              }
            }
          },
          .run { [settings = state.$settings, translation] send in
            // Target-language changes must reach a running session immediately:
            // the frame-hash skip means no capture tick would otherwise notice
            // a settings-only change over a static screen.
            var lastTarget = settings.wrappedValue.languages.target
            for await target in Observations({ settings.wrappedValue.languages.target }) {
              guard target != lastTarget else { continue }
              lastTarget = target
              // Fire-and-forget warm: the pair's model pages in DURING the
              // popover interaction, before any capture asks for it — detached
              // so a slow cold load never delays the instant cache swap.
              let snapshot = settings.wrappedValue
              let source = snapshot.languages.source.isAuto
                ? Language.defaultSource
                : snapshot.languages.source
              Task {
                await translation.warmUp(
                  source.localeLanguage,
                  target.localeLanguage,
                  snapshot.translation.strategy
                )
              }
              await send(.capture(.targetChanged))
            }
          },
          .run { [settings = state.$settings, translation] _ in
            // Launch warm: page the current pair's model in while the user
            // hasn't asked for anything yet.
            let snapshot = settings.wrappedValue
            let source = snapshot.languages.source.isAuto
              ? Language.defaultSource
              : snapshot.languages.source
            await translation.warmUp(
              source.localeLanguage,
              snapshot.languages.target.localeLanguage,
              snapshot.translation.strategy
            )
          },
          .run { [translationCacheStore] send in
            // Relaunches start warm: previously translated text paints from
            // the disk cache without touching the engine.
            let cache = await translationCacheStore.load()
            guard !cache.isEmpty else { return }
            await send(.capture(.cacheLoaded(cache)))
          }
        )

      case .liveOverlayRequested:
        // The overlay is placed by selecting a region/window; this just starts
        // that selection (closing is handled by the overlay's own × button).
        return .send(.capture(.liveSelectRequested))

      case .toggleLiveModeRequested:
        state.$settings.withLock {
          $0.overlay.liveMode = $0.overlay.liveMode == .inPlace ? .window : .inPlace
        }
        return .none

      case .setLiveMode(let mode):
        state.$settings.withLock { $0.overlay.liveMode = mode }
        return .none

      case .targetLanguagesLoaded(let languages):
        state.targetLanguages = languages
        return .none
      }
    }
  }
}
