# Attribution

This project is a fork of **[SwiftyCrow](https://github.com/PangMo5/SwiftyCrow)**
by **[PangMo5](https://github.com/PangMo5)**, redistributed under the
**Mozilla Public License 2.0**. The upstream `LICENSE` file is retained
unmodified, and every file inherited from upstream — whether changed here or
not — remains under MPL-2.0.

Forked from upstream `v2.9.0`.

## What upstream provides

SwiftyCrow is the foundation this is built on, and most of the app's skeleton
is its work:

- The menu-bar (`LSUIElement`) app structure and settings window
- Screen capture via **ScreenCaptureKit**, including display/region coordinate
  handling and the Screen Recording permission flow
- Text recognition via **Apple Vision**, including vertical CJK and
  reading-order handling
- Translation via the **Apple Translation** framework, with per-line language
  detection and the batch session model
- The floating overlay window, the region selector, and the capture-result
  window
- The Composable Architecture + Tuist project layout, the shared TOML-backed
  settings store, and global hotkey registration via Magnet
- The configuration and language-model documentation in `docs/`

## What this fork adds

Copyright © 2026 Jason Munguia for his original contributions to Open Communicate.

New files (all MPL-2.0, consistent with the rest of the project):

| File | What it does |
|---|---|
| `Sources/Dependencies/AXReaderClient.swift` | Reads text from an app's accessibility tree instead of its pixels, with per-app capability probing, screen-reader-announcement rejection, and window-scoped clipping |
| `Sources/Dependencies/BrowserBridgeClient.swift` | Drives Chromium browsers over JXA: per-window tab targeting, capability detection, and the browser's own on-device Translator API |
| `Resources/BrowserRuntime.js` | The in-page runtime — walks text nodes, writes translations in place, reverts exactly, and observes DOM mutations |
| `Sources/Capture/LineStyleSampler.swift` | Content-aware glyph erase: classifies glyph vs background per tile, reconstructs the background, and picks a matching text colour |
| `Sources/Capture/LineMerger.swift` | Merges inline text fragments into whole lines before translation, so the engine sees sentences |
| `Sources/Dependencies/TranslationCacheStore.swift` | Disk-backed translation cache, shared across every source path |
| `Resources/Assets.xcassets/MenuBarIcon.imageset/` | Template menu-bar icon derived from this fork's own artwork |
| `branding/` | Original app icon artwork (`icon.svg` and renders) |
| `tools/` | Headless test suites and an accessibility-tree probe |

Substantially modified upstream files (still MPL-2.0):

`Sources/Capture/CaptureFeature.swift` carries most of the new pipeline —
per-window source selection, the split invalidation loop, below-fold
pre-translation, and the watchdog. `Sources/Overlay/*` were reworked for the
chromeless click-through overlay and glyph-erase rendering.
`Sources/App/*`, `Sources/Settings/*`, `Sources/Models/*`, and the remaining
`Sources/Dependencies/*` carry smaller changes for the one-switch full-screen
flow, the popover language picker, on-device model status, and engine warming.

## Removed from upstream

- `Sources/Dependencies/UpdaterClient.swift` and the **Sparkle** dependency.
  A fork must not check the upstream author's appcast — a successful update
  would replace this app with upstream's build. The release and site-deploy
  GitHub Actions workflows were removed for the same reason.

## Icon

The application icon and menu-bar icon are original artwork created for this
fork (`branding/icon.svg`). No stock or third-party licensed asset is used
anywhere in this repository.
