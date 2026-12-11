<img src="Resources/AppIcon/AppIcon.iconset/icon_256x256.png" width="112" height="112" alt="FOS app icon">

# FOS — Fast Open Save

English | [简体中文](README_ZH.md)

A native macOS (`arm64`-only) AppKit utility inspired by Windows Listary's Open/Save dialog quick-jump bar. Whenever a macOS Open or Save panel appears, FOS attaches a lightweight, filterable quick-jump bar directly below the dialog so you can instantly filter and jump to folders currently open in **Finder**, **Bloom**, and **QSpace**, as well as pinned favorites and recent folders.

- **Latest Version**: `1.1.2`
- **Bundle ID**: `net.lesir.fos`
- **Architecture**: Strictly Apple Silicon (`arm64` only, no `x86_64`)
- **UI Stack**: Pure imperative AppKit (`NSPanel`, `NSViewController`, `NSTableView`, `NSVisualEffectView`, `NSStatusItem`) — no SwiftUI
- **Minimum macOS**: macOS 14.0+

---

## Features

- **Automatic Dialog Attachment**: Detects native macOS Open/Save dialogs (including Powerbox XPC panels) via Accessibility APIs and docks a floating quick-jump bar directly beneath the active dialog.
- **Live File Manager Sync**: Reads currently open windows and tabs in real time from **Finder**, **Bloom**, and **QSpace / QSpace Pro**.
- **Instant Fuzzy Filtering**: Type to fuzzy-match folder names and paths, filter by source, and jump immediately with `↵`.
- **Favorites & Keyboard-First Workflow**:
  - `⌃⌥G` (customizable): Focus or toggle the quick-jump bar
  - `↵`: Jump the Open/Save dialog to the selected folder
  - `⌘D`: Pin / unpin the selected folder to Favorites
  - `Esc`: Dismiss the quick-jump bar
- **Native Preferences & Menu Bar Control**: Manage launch at login, custom activation hotkey, bar width mode (`Match Dialog Width` / `Compact` / `Wide`), vertical offset, max visible rows, enabled file managers, and favorites.
- **Ultra-Low Memory Footprint**: Pure AppKit UI with out-of-process helper isolation and lazy Preferences window materialization that reclaims memory on close.

---

## Supported File Managers

| Source | Verified Bundle Identifier(s) |
| --- | --- |
| Finder | `com.apple.finder` |
| Bloom | `com.asiafu.Bloom` |
| QSpace / QSpace Pro | `com.jinghaoshe.qspace.pro`, `com.jinghaoshe.qspace` |

---

## Installation

1. Download [FOS-1.1.2-arm64.dmg](https://github.com/lesir831/fos/releases/download/v1.1.2/FOS-1.1.2-arm64.dmg).
2. Open the `.dmg` and drag **FOS.app** into your **Applications** folder.
3. Launch **FOS** from Applications (it lives in the menu bar) and grant the required permissions when prompted.

> The release DMG is signed with a **Developer ID Application** certificate, Hardened Runtime enabled, and **Apple-notarized & stapled**.

---

## Permissions

FOS is distributed non-sandboxed (`Resources/FOS.entitlements`: `com.apple.security.app-sandbox = false`, `com.apple.security.automation.apple-events = true`) with Hardened Runtime enabled so it can:

1. **Accessibility** (`System Settings → Privacy & Security → Accessibility`): observe Open/Save dialogs (including Powerbox XPC panels), read open Finder windows via Accessibility fallback, and trigger `Cmd+Shift+G` navigation.
2. **Automation** (`System Settings → Privacy & Security → Automation`): read open folder paths and tabs from running Finder, Bloom, and QSpace instances via Apple Events.

---

## Architecture & Module Map

```text
Sources/FOS/
├── Core/        # Shared models, protocols, FuzzyMatcher, FOSSettings, FOSLogger, HelperIPC
├── Dialog/      # AXUIElement Open/Save dialog tracker + Go-to-Folder navigator
├── Providers/   # Finder, Bloom, and QSpace live folder providers + aggregator
├── UI/          # Floating quick-jump bar NSPanel, menu bar status item, Preferences
└── App/         # Pure AppKit main.swift, AppDelegate, global hotkey, helper runner
```

### Coordinate System Contract

- **Accessibility (`AXPosition`/`AXSize`) & CoreGraphics (`CGWindowBounds`)**: Quartz top-left global coordinates (`(0, 0)` at primary display top-left, `+Y` downward).
- **AppKit (`NSWindow.frame`, `NSScreen.frame`)**: Cocoa bottom-left global coordinates (`(0, 0)` at primary display bottom-left, `+Y` upward).
- **`OpenSaveDialogInfo.frame`** is **always** in **AppKit global screen coordinates** (ready for `NSWindow.setFrame` and `NSScreen.visibleFrame` clamping). Convert AX/Quartz rects via `ScreenCoordinateConverter.axToAppKit(_:)` or `OpenSaveDialogInfo.fromAXFrame(...)`.

---

## Build, Sign & Package

```bash
# Build debug arm64 binary
swift build --arch arm64

# Run unit tests (arm64)
swift test --arch arm64

# Build & sign standalone release app bundle -> build/FOS.app
# Auto-selects your "Developer ID Application" certificate with Hardened Runtime + Apple secure timestamp.
./scripts/build_app.sh --configuration release

# Build & sign distributable arm64 DMG -> build/FOS-1.1.2-arm64.dmg
# Packages FOS.app + Applications symlink + HiDPI background (Resources/DMG/background.tiff)
# + custom volume icon + Finder .DS_Store layout, signs the DMG, and verifies all contents.
./scripts/build_dmg.sh --rebuild

# Build, sign, Apple-notarize & staple the DMG (uses FOS_NOTARY_PROFILE or 'Appchivist-notary',
# or specify an explicit keychain profile via --notarize-profile <profile-name>)
./scripts/build_dmg.sh --rebuild --notarize
./scripts/build_dmg.sh --rebuild --notarize-profile <profile-name>

# Optional: deterministically regenerate Resources/DMG/background.{png,@2x.png,tiff}
swift ./scripts/generate_dmg_background.swift --version 1.1.2

# Optional: explicit local ad-hoc build (no Developer ID certificate, no Hardened Runtime)
./scripts/build_app.sh --configuration debug --adhoc
./scripts/build_dmg.sh --rebuild --adhoc
```

### Code Signing Details

- Both `scripts/build_app.sh` and `scripts/build_dmg.sh` automatically select the first valid **`Developer ID Application`** certificate from your login keychain (`security find-identity -v -p codesigning`).
- Override the signing identity with `--sign-identity <name-or-sha1>` or the `FOS_SIGN_IDENTITY` environment variable, or pass `--adhoc` for explicit local ad-hoc signing (`-`). If no `Developer ID Application` certificate is present in the keychain and no explicit identity was requested, the scripts fall back to ad-hoc signing with a warning.
- Developer ID builds sign `FOS.app` with `--force --deep --options runtime --timestamp --entitlements Resources/FOS.entitlements` (Hardened Runtime + Apple secure timestamp) and sign the final `.dmg` with `--force --timestamp`.
- Both scripts verify signatures (`codesign --verify --deep --strict`), print `Authority=`, `TeamIdentifier=`, and `flags=`, and enforce strict `arm64`-only binaries (`lipo -archs`).

---

## License

This project is licensed under the [MIT License](LICENSE).
