# Spearo

Spearo is a macOS menu-bar app with three features:

1. **App switching by hotkey.** Up to 12 apps are assigned to *slots*; each slot has a global hotkey (F1–F12 by default) that activates or launches its app. No Cmd+Tab cycling.
2. **Vim mode in any text field.** Pressing Esc in a text field of any app enters vim normal mode; keys then drive a vim engine that edits the field through the Accessibility API.
3. **Click hints** (like [Homerow](https://www.homerow.app/)). A hotkey puts a short label on every clickable element of the frontmost app, in native UI and web views alike; typing a label clicks that element.

It runs as an accessory app (`LSUIElement`): no Dock icon, no main window. Bundle ID `com.spearo.app`.

## Keep the docs current

These docs are how the next agent learns the codebase, so a change isn't finished until the docs match it. In the same change (same commit or PR) as the code:

| If you change… | Update |
| --- | --- |
| Files, types, or responsibilities (add/rename/move/delete) | **Code map** below |
| User-visible behaviour: hotkeys, dialog keys, menu items, Settings, supported vim commands | **Features in detail** below |
| A UserDefaults key or its default | **Persistence** table below |
| Build, test, signing, CI, or packaging | **Build, test, run** below and [docs/signing-and-permissions.md](docs/signing-and-permissions.md) |
| Vim engine semantics, key routing, the write/fallback path, app-specific workarounds, log messages, or limitations | [docs/vim-mode.md](docs/vim-mode.md) |
| How click hints find, filter, label, or click elements; their keys, workarounds, log messages, or limitations | [docs/click-hints.md](docs/click-hints.md) |
| Accessibility permission handling or how the app is signed | [docs/signing-and-permissions.md](docs/signing-and-permissions.md) |

- When you learn something non-obvious the hard way (an app quirk, a platform gotcha, a debugging recipe), write it into the relevant doc so the next agent doesn't have to rediscover it.
- If you notice a doc is already wrong, fix it even if your change didn't cause it.
- Keep `CLAUDE.md` as a one-line `@AGENTS.md` import; put content here, not there.
- Before finishing, re-read the sections your change touches and check that the names, paths, and numbers they mention still exist.

## Build, test, run

```sh
swift build                 # debug build (must stay warning-free)
swift test                  # XCTest: vim engine, hint labels/filter, slot resolution
./build.sh                  # release build → ./Spearo.app (signed)
open Spearo.app             # then grant Accessibility in System Settings
```

- Requires macOS 14+ (`Package.swift`, `LSMinimumSystemVersion`). Swift tools 5.9 (Swift 5 language mode), SwiftPM only — there is no Xcode project.
- To restart a running copy: `osascript -e 'tell application id "com.spearo.app" to quit'`, rebuild, `open Spearo.app`.
- **Signing matters.** Vim mode and click hints need Accessibility approval, which macOS ties to the code signature. Ad-hoc builds (the default) lose the approval on every rebuild. Set `SPEARO_SIGN_IDENTITY` to a code-signing certificate to keep it. See [docs/signing-and-permissions.md](docs/signing-and-permissions.md) before touching `build.sh` or debugging "vim mode does nothing".
- `build.sh` copies the SwiftPM resource bundle into `Contents/Resources`; `AppDelegate.setupMenuBar()` looks there first. Keep packaging and resource lookup aligned so the app runs without the build directory.
- CI: `.github/workflows/build.yml` (manual `workflow_dispatch`, macOS 26 / Xcode 26.2) runs `./build.sh` ad-hoc and uploads the zipped app.

## Features in detail

### Slots and hotkeys
- Slot hotkeys have three modes (`SlotHotkeyMode`): F-keys (F1–F12, no modifiers), modifier + number (default Ctrl+1…0, -, =), or a custom binding per slot.
- **Add current app** (default Ctrl+Shift+A) puts the frontmost app in the first empty slot, or refreshes its slot if already assigned.
- **Spearo dialog** (default Ctrl+Shift+D) is a Spotlight-style floating panel listing slots, with its own vim-like keys: `j`/`k`/arrows move, `gg`/`G`, `d` deletes, `v`/`V` starts a visual range (`j`/`k` extend, `J`/`K` shift the block, `d` deletes, Esc cancels), Enter switches to the app, Esc closes, Cmd+, opens Settings.
- All hotkeys are configurable in Settings (recorded with `HotkeyRecorderButton`; global hotkeys are suspended while recording). Settings also has Start at Login (`SMAppService`).

### Vim mode
- Esc (or Ctrl-[) in a text field → normal mode: a one-character selection acts as the block cursor and a floating `NORMAL` / `VISUAL` / `V-LINE` badge (with pending keys, e.g. `NORMAL  d2`) appears at the field.
- Supported: counts; motions `h j k l w W b B e E ge gE 0 ^ $ gg G f F t T ; , % { } _ + -`, search `/ ? n N * # g* g#`; operators `d c y > < g~ gu gU` (doubled forms work linewise) with motions or text objects `iw aw iW aW i" a" i' a' i( a( ib i[ i{ iB i< ip ap` plus backtick quotes (bracket objects take counts); `x X s S D C Y p P r ~ J gJ i a I A o O u Ctrl-R .`; visual `v` and visual-line `V` with `o`, operators, `p`, `r`, `J`, `I`, `A`.
- Search patterns are plain text, not regex, and wrap around the field. Case is ignored unless the pattern has a capital letter (`\c` / `\C` force it); `*` / `#` ignore case. While a pattern is typed the badge shows it and the field selects the match it would jump to; Backspace, Ctrl-W, Ctrl-U edit it, Enter jumps, Esc cancels.
- Esc in normal mode with nothing pending passes through to the app (so Esc Esc still dismisses things). Cmd shortcuts always pass through. Enter/Tab pass through in single-line fields.
- The register is the system clipboard. `u` / Ctrl-R send Cmd+Z / Cmd+Shift+Z to the app.
- Toggle globally or per app from the menu bar ("Disable Vim Mode in <App>") or Settings. Terminals, editors with their own vim mode, and launchers are excluded by default.
- Architecture, app-specific quirks (Chrome, Electron), and how to extend it: [docs/vim-mode.md](docs/vim-mode.md).

### Click hints
- **Show Click Hints** (default Shift+Cmd+Space, Homerow's default; also in the menu bar menu) labels every clickable element of the frontmost app: its focused window, floating panels, open menus, and menu bar. Native controls, table rows, and web content (Safari/WebKit views, Chrome and other Chromium browsers, Electron apps, Microsoft Teams including its chat list, Firefox) all get labels.
- Multiple Accessibility elements for the same clickable spot share one hint; distinct controls inside a row, such as a chat's menu button, keep their own hints.
- Type a label (shown uppercase; home-row letters first) to click its element. Hold a modifier on the label's last letter for another kind of click: Shift = right-click, Cmd = Cmd-click, Option = double-click, Ctrl = just move the pointer there. Delete removes a typed letter. Esc, the hotkey again, a mouse click, or scrolling closes the labels.
- Internals, filtering rules, and limitations: [docs/click-hints.md](docs/click-hints.md).

## Code map

```
Sources/Spearo/
  SpearoApp.swift               @main; SwiftUI Settings scene only, AppDelegate does the rest
  AppDelegate.swift             Status-bar menu, hotkey registration, dialog/settings windows, starts vim mode
  Info.plist                    LSUIElement, bundle ID, Accessibility usage string (copied by build.sh)
  Resources/                    Menu-bar icon (spear-tip.svg), AppIcon.icns

  Models/
    SpearoSlot.swift            Codable slot: bundle ID, name, saved app path; resolves which app copy to launch
    HotkeySettings.swift        Persisted hotkey config (dialog, add-app, click hints, slot mode/modifier/custom
                                bindings), key-code/modifier display helpers, isRegisteredHotkey()

  Services/
    HotkeyManager.swift         Carbon RegisterEventHotKey wrapper; named registrations; global suspend flag
    SpearoManager.swift         Singleton owning the 12 slots: switch, add, remove, reorder, persist
    LaunchAtLoginManager.swift  SMAppService login item
    VimModeController.swift     Vim mode host: CGEventTap, per-field sessions, AX reads/writes, exclusions, logging
    AccessibilityText.swift     AXText (AXUIElement helpers, focused text field, web-accessibility enabling,
                                web-view search), SyntheticKeys (marked CGEvents, layout-aware shortcuts, typing),
                                SyntheticMouse (clicks)
    HintModeController.swift    Click hints host: hotkey toggle, web accessibility startup, event tap, key matching, clicks
    ClickableElementCollector.swift  Finds click targets: native AX walk + web-view search, off the main thread

  Hints/                        Pure Swift click-hint logic — no AppKit/AX, unit-tested
    HintLabels.swift            Prefix-free label generation, HintMatcher (typed prefix → selection)
    HintTargetFilter.swift      HintRoles (which roles are clickable) and dedupe/suppression rules

  Vim/                          Pure Swift vim engine — no AppKit, fully unit-tested
    VimText.swift               Grapheme-indexed buffer, line helpers, UTF-16 conversion, minimalEdit
    VimMotions.swift            Word/find/bracket/paragraph motions and text objects
    VimCommand.swift            VimMode, VimKey, command enums, VimParser (key sequence → command)
    VimEngine.swift             Mode state machine, operators, registers, dot-repeat; VimUpdate host contract

  Views/
    SpearoDialogView.swift      Slot list + dialog key handling (KeyEventHandlingView)
    SpearoWindowController.swift  Borderless vibrancy NSPanel for the dialog; dismisses on outside click / app switch
    SettingsView.swift          Settings UI (hotkeys, login item, vim mode + excluded apps, slot hotkey mode)
    SettingsWindowController.swift  Window hosting SettingsView (opened from the menu)
    HotkeyRecorderButton.swift  Click-to-record shortcut/modifier control
    VimModeIndicator.swift      Floating mode badge panel
    HintOverlay.swift           Per-screen click-through panels showing the hint labels (glass capsules)

Tests/SpearoTests/
  VimEngineTests.swift          Engine behaviour via a harness that plays the host app
  SpearoSlotTests.swift         App-path resolution for slots
  HintTests.swift               Hint labels, matching, WebView2 retries, role kinds, target filter
docs/                           Deeper docs for agents (vim mode, click hints, signing/permissions)
```

## Key flows

- **Hotkey registration:** `AppDelegate.setupHotkeys()` registers slot, add-app, dialog, and click-hints hotkeys from `HotkeySettings` through `HotkeyManager.register(name:…)` (re-registering a name replaces it). `HotkeySettings` callbacks (`onChange`, `onAddAppChanged`, `onSlotHotkeysChanged`, `onClickHintsChanged`) trigger re-registration when the user edits a binding.
- **App switching:** `SpearoManager.switchToSlot()` resolves the slot's app (saved path first, then any installed/running copy with the same bundle ID — see `SpearoSlot.resolveApplicationURL`), activates the matching running instance, or launches it with `NSWorkspace`.
- **Dialog:** `AppDelegate.openSpearoDialog()` toggles a `SpearoWindowController`, which activates Spearo and restores the previous app on dismiss.
- **Click hints:** the hotkey calls `HintModeController.toggle()` → enables its own event tap → `ClickableElementCollector.collect` on a background queue → `HintLabels.generate` → `HintOverlay.show`. Keys go through `HintMatcher`; a completed label clicks with `SyntheticMouse`. Details in [docs/click-hints.md](docs/click-hints.md).
- **Vim mode:** `VimModeController.start()` installs a session event tap (once Accessibility is granted; it polls every 2 s until then). Insert mode only reacts to Esc; a session starts when the focused element is a usable text field, and every later key is read → `VimEngine.handle()` → written back. Details in [docs/vim-mode.md](docs/vim-mode.md).

## Persistence (UserDefaults)

| Key | Contents |
| --- | --- |
| `spearo.slots` | JSON `[SpearoSlot?]` (12 entries) |
| `spearo.dialogHotkey.*`, `spearo.addAppHotkey.*`, `spearo.clickHintsHotkey.*` | keyCode, Carbon modifiers, modifier press order (click hints default Shift+Cmd+Space) |
| `spearo.slotHotkeyMode`, `spearo.slotModifier`, `spearo.slotModifierOrder`, `spearo.slotCustomBindings` | slot hotkey config |
| `spearo.vim.enabled` | Bool, default true |
| `spearo.vim.excludedApps` | bundle IDs; seeded from `VimModeController.defaultExcludedBundleIDs` only when absent, so changing the default list doesn't affect existing installs |

## Conventions

- Keep `Sources/Spearo/Vim/` and `Sources/Spearo/Hints/` free of AppKit/Accessibility so they stay testable; anything that touches other apps belongs in `VimModeController` / `HintModeController` / `ClickableElementCollector` / `AccessibilityText`.
- Add or update `VimEngineTests` for any engine change; `swift test` must pass and `swift build` must have no warnings.
- Hotkeys use Carbon modifier masks (`controlKey`, `shiftKey`, …) internally; convert with `carbonModifiers(from:)`.
- Comments explain *why* (platform quirks, Vim semantics), not what the code does.
- `Spearo.app/` is a build artifact (gitignored); never commit it.

## Debugging tips for agents

- Your shell almost certainly lacks Accessibility permission, so you can't drive other apps' text fields or the event tap yourself. Have the user try it, then read Spearo's own log:
  `/usr/bin/log show --last 5m --predicate 'subsystem == "com.spearo.app"' --style compact`
  (Use `/usr/bin/log`; in zsh `log` is a builtin.) It records whether the event tap is installed, each normal-mode session (app, role, value length, selection — never text), why Esc didn't engage, and fallbacks taken for edits. Click hints log under `category == "hints"`: target counts, timings, and whether web views were searched or walked.
- Permission problems show up in `tccd`'s log, not Spearo's — see [docs/signing-and-permissions.md](docs/signing-and-permissions.md).
