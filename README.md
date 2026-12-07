<p align="center">
  <img src="branding/readme-hero.png" alt="open-communicate" width="128" height="128">
</p>

Built by [Jason Munguia](https://github.com/jasonmunguia) on top of the upstream project below. MPL-2.0 — free to use, fork and build on, **with credit**.


<h1 align="center">open-communicate</h1>

Literally just built to rapidly communicate with various Chinese, Russian, and Hispanic clients on WeChat, Telegram, and WhatsApp faster (without the constant back and forth using Google Translate)

It's a macOS menu-bar app that translates whatever is on your screen, in place. Flip one switch and the text around you turns into your language — chat apps, web pages, documents, menus. It works with any language pair Apple's on-device Translation supports (Chinese, Russian, Spanish, and dozens more), and translation runs entirely on your Mac, so nothing you read is sent anywhere. In native apps it erases the original glyphs and paints the translation in their place; in Chromium browsers it skips the overlay entirely and rewrites the page's own text, so scrolling and selection stay native.

Built on [SwiftyCrow](https://github.com/PangMo5/SwiftyCrow) by [PangMo5](https://github.com/PangMo5), MPL-2.0. See [Credit and license](#credit-and-license) for what's upstream and what's new here.

---

## Setup

Following this top to bottom gets you from nothing to a working app in about 30–60 minutes, most of which is waiting for downloads. If you're setting this up for someone else, everything in **Part 1** is terminal work and everything in **Part 2** is clicking.

**There is no prebuilt download, on purpose.** This app reads your screen, so you (or
someone you trust) build it from this exact source — no binary from a stranger, no
notarization theater. If a friend builds it for you and hands you the `.app`: macOS will
block the first open with "unidentified developer" — right-click the app → **Open** →
**Open** once, and it runs normally from then on.

### Part 1 — Build the app

**1. Check your Mac qualifies.**

```sh
sw_vers -productVersion   # need 26.0 or later
uname -m                  # need arm64 (Apple silicon)
```

If either check fails, stop — this app needs macOS 26+ on Apple silicon and there's no workaround.

**2. Install Xcode 26 or later**, from the [Mac App Store](https://apps.apple.com/app/xcode/id497799835). It's a large download (~10 GB, 20–40 minutes). Then open it once, accept the license, and let it finish installing components. Confirm:

```sh
xcodebuild -version       # need Xcode 26.x
swift --version           # need Swift 6.3 or later
```

If `xcodebuild` reports command line tools instead of Xcode:

```sh
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

**3. Install mise** (it fetches the exact Tuist version this project expects):

```sh
curl https://mise.run | sh
```

It installs to `~/.local/bin/mise`. If `mise` isn't found afterwards, use the full path `~/.local/bin/mise` in the commands below, or add it to your PATH.

**4. Get your Apple Team ID.** This is *your* identifier, not the author's — never copy someone else's.

- Free option: open Xcode → **Settings → Accounts** → sign in with any Apple ID → select your name → your **Team ID** is shown in the team list. A free personal team is enough.
- If you have a paid membership, it's also at [developer.apple.com/account](https://developer.apple.com/account) under **Membership details**.

It looks like `A1B2C3D4E5` — ten characters, letters and digits.

**5. Clone and build.** Replace `YOURTEAMID` with the ID from step 4:

```sh
git clone https://github.com/jasonmunguia/open-communicate.git
cd open-communicate

export TUIST_DEVELOPMENT_TEAM=YOURTEAMID
~/.local/bin/mise install                # installs Tuist (version pinned in .mise.toml)
~/.local/bin/mise exec -- make build     # resolves packages, generates the Xcode project, builds
```

(The `~/.local/bin/mise exec --` prefix matters on a fresh machine: the mise installer
doesn't add itself to your PATH, and `make` calls `tuist` directly. If you've already
activated mise in your shell, plain `make build` works too.)

The first build takes 5–10 minutes (it downloads Swift packages). You're looking for `Build Succeeded` at the end.

The Team ID is **required** — without it the build fails with `Signing for "SwiftyCrow"
requires a development team`. It also makes every rebuild sign with the same certificate,
so macOS keeps your Screen Recording grant across rebuilds instead of re-asking.

**6. Install and launch it:**

```sh
ditto DerivedData/Build/Products/Debug/SwiftyCrow.app /Applications/open-communicate.app
open /Applications/open-communicate.app
```

There is **no Dock icon and no window** — this app lives only in the menu bar. Look for a small speech-bubble icon in the top-right of your screen near the clock. If you can't find it, see [Troubleshooting](#troubleshooting).

### Part 2 — Set it up (the clicking part)

**7. Download the language models.** Translation silently does nothing until these exist — this is the single most common reason people think the app is broken.

Open **System Settings → General → Language & Region**, scroll to the bottom, click **Translation Languages…**, and click **Download** next to:

- the language you want to read (Chinese, Russian, Spanish…)
- **and** the language you want to read it *in* (usually English)

Each is 1–3 GB and takes a few minutes. You need both sides of the pair.

**8. Grant permissions.** You'll hit these in this order. All live in **System Settings → Privacy & Security**:

| # | Permission | When it's asked | What it's for | If you decline |
|---|---|---|---|---|
| 1 | **Screen Recording** | first time you turn translation on | reading the pixels it translates | nothing works at all — this one is required |
| 2 | **Accessibility** | shortly after, on first live session | reading text straight from apps that publish it, which is faster and more accurate than reading pixels | still works, but everything falls back to slower OCR |
| 3 | **Automation** (once per browser) | first time a Chromium browser is on screen | translating web pages inside the page itself | still works, but browsers get the overlay instead of in-page translation |

macOS may require you to quit and reopen the app after granting Screen Recording. That's normal.

**9. Use it.**

1. Click the menu-bar icon.
2. Under **LANGUAGES**, pick the language you want to read *in* — your own language. English, Spanish, and Chinese are pinned at the top; the rest of the list is whatever models you installed in step 7.
3. Turn on **Live translation**.

**How you know it worked:** within a few seconds, foreign text on your screen is replaced by your language, in roughly the same position and size. On a page it has never seen, the first pass fills in progressively over several seconds; revisiting the same text is instant.

Other controls: **Hide overlay** hides translations without stopping the session, so bringing them back is instant. **Custom region** limits translation to one area you drag.

---

## Troubleshooting

**Nothing translates at all, and the app seems to be running.**
Almost always one of two things. First, check that the **target language is not the same as the language on screen** — if you set the target to Spanish while reading Spanish, there is nothing to do and the screen looks untouched. Second, confirm you downloaded **both** language models in step 7.

**I can't find the menu-bar icon.**
On Macs with a notch, the icon can be hidden behind it when the menu bar is crowded. Quit other menu-bar apps, or force its position:

```sh
defaults write dev.PangMo5.SwiftyCrow.debug "NSStatusItem Preferred Position Item-0" -float 220
```

Then quit and reopen the app. (Use `dev.PangMo5.SwiftyCrow` instead if you built a Release configuration.)

**The build succeeded but no app appears.**
There's no Dock icon by design. Confirm it's running:

```sh
pgrep -lf open-communicate || pgrep -lf SwiftyCrow
```

If nothing prints, launch it with `open /Applications/open-communicate.app` and check Console for a crash.

**Web pages get the overlay instead of in-page translation.**
In-page translation needs the **Automation** permission for that specific browser. Check System Settings → Privacy & Security → Automation, find open-communicate, and enable the browser. It's also Chromium-only — Arc, Chrome, Brave, Edge, and Vivaldi work; Safari and Firefox always use the overlay.

**Translation is slow the first time.**
Expected. See [Limitations](#limitations) — Apple's engine runs at roughly 130 characters per second and that's a hard ceiling.

**Reading the logs.** Every decision the app makes is logged:

```sh
/usr/bin/log show --last 5m --predicate 'subsystem == "dev.PangMo5.SwiftyCrow"'
```

Use `/usr/bin/log` explicitly — some shells alias `log` to something else. The subsystem stays `dev.PangMo5.SwiftyCrow` (upstream's bundle identifier) unless you change the bundle ID in `Project.swift`. Useful lines to grep for: `Source ` (which app was read, and how), `Tick ` (per-pass timings), `DOM ` (in-page browser translation), and `Erase coverage`.

---

## Limitations

Worth knowing before you file a bug:

- **The first pass over new text is slow.** Apple's on-device engine runs at roughly 130 characters per second on an M-series laptop, and that's a hard ceiling no amount of clever plumbing gets around. A dense page can take tens of seconds the first time. Translations are cached to disk, so anything you've seen before comes back instantly, including after a relaunch.
- **Cross-origin iframes can't be reached.** Embedded content from another domain is off-limits to page scripts, so it stays untranslated.
- **Some Catalyst apps** (iPad apps running on Mac) describe themselves to accessibility tools with composed screen-reader sentences rather than the text you actually see. Those are detected and sent down the OCR path instead.
- **In-page translation is Chromium-only** — Arc, Chrome, Brave, Edge, Vivaldi. Safari and Firefox get the overlay.
- **Erase quality varies.** Over flat backgrounds the original glyphs are removed cleanly and the result reads as native text. Over photos or busy gradients it falls back to a tight background-matched chip. Either way it always shows you the translation.

## How it works

Three ideas do most of the work.

**Per-window source selection.** Every visible window is read by whatever is cheapest and most accurate for the app that owns it: the accessibility tree where it's rich and honest, in-page DOM rewriting for Chromium browsers, Vision OCR for everything else. A window's claimed area is clipped by whatever is stacked in front of it, so a foreground app is never mistaken for the one behind it.

**Glyph erase.** For overlay rendering the original letters are removed, not covered. Each line's pixels are classified into glyph and background against a local per-tile median, the glyph pixels are filled in from the surrounding background, and the translation is drawn on top in a colour sampled from the original text. Untouched pixels stay byte-identical to the screen underneath, which is why it doesn't look like a sticker.

**Split loops.** Producing translations is slow; deleting stale ones must not be. A separate high-frequency pass compares per-tile signatures and drops any line whose content changed, independently of the pipeline that produces them, so scrolling never leaves text floating in the wrong place. Everything translated is cached on disk, keyed by text and language pair, and shared across all three source paths.

## Configuration

Settings live in `~/.config/SwiftyCrow/config.toml` and stay in sync with the in-app Settings window (`⌘,`) — you never need to edit the file by hand. Full key reference in [docs/CONFIGURATION.md](docs/CONFIGURATION.md); language-model troubleshooting in [docs/LANGUAGE_MODELS.md](docs/LANGUAGE_MODELS.md).

## Development

```sh
mise exec -- make build   # build the Debug app
mise exec -- make run     # build, kill any running copy, and launch
mise exec -- make clean   # clear Tuist and build artifacts
```

(Drop the `mise exec --` prefix if you activated mise in your shell, above.)

Two test suites, neither requiring a Mac GUI. They need [Node.js](https://nodejs.org) and Swift respectively:

```sh
node tools/browser-runtime-test/rttest.js      # in-page browser runtime: collect / apply / exact revert / SPA recovery
swiftc -O tools/coverage-test/covtest.swift -o /tmp/covtest && /tmp/covtest   # window-occlusion coverage math
```

## Tech stack

- **Tuist**-generated workspace (`Project.swift`, `Tuist/Package.swift`)
- **TCA** (`swift-composable-architecture`) for app and capture state, dependencies wired through `@DependencyClient`
- **swift-sharing** with a `fileStorage` strategy bridged to **swift-toml**
- **Magnet** for global hotkey registration
- **Apple Vision** for OCR, **Apple Translation** for translation, **ScreenCaptureKit** for capture
- Source style enforced by the [Airbnb SwiftFormat](https://github.com/airbnb/swift) config in `.swiftformat`

## Credit and license

Copyright © 2026 [Jason Munguia](https://github.com/jasonmunguia) for his original contributions to Open Communicate. [Attribution details](ATTRIBUTION.md).

This is a fork of **[SwiftyCrow](https://github.com/PangMo5/SwiftyCrow)** by **[PangMo5](https://github.com/PangMo5)**, used and redistributed under the **Mozilla Public License 2.0**. Upstream is the foundation: the menu-bar app structure, the ScreenCaptureKit capture path, Vision OCR, the Apple Translation integration, the overlay window, and the TCA/Tuist project layout are all its work.

Added in this fork: per-window text sourcing with accessibility-tree reading, in-page DOM translation for Chromium browsers, content-aware glyph erase, fragment merging into sentences before translation, a disk-backed translation cache, and split invalidation. [ATTRIBUTION.md](ATTRIBUTION.md) has the file-level breakdown.

MPL-2.0 is file-level copyleft: modifications to upstream files stay MPL-2.0, and new files may carry any compatible license. This repository is MPL-2.0 throughout — full text in [LICENSE](LICENSE).

The app icon is original artwork for this fork (`branding/icon.svg`), not a stock or licensed asset.
