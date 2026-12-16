# Spearo

Spearo is a macOS menu-bar app for instant app switching using function keys. It lets you assign running applications to F1-F12 slots and switch to them with a single keypress — no Cmd+Tab cycling.

## How It Works

- Spearo runs as a **menu-bar-only** app (no dock icon, no main window).
- Users assign apps to **slots** (F1 through F12). Pressing a function key activates/launches that app.
- **Ctrl+Shift+A** adds the currently focused app to the next empty slot.
- **Ctrl+Shift+D** opens the **Spearo dialog** — a floating Spotlight-style panel for managing slots with vim-like keybindings (j/k to move, d to delete, x to cut, p to paste, v for visual selection, Enter to switch, Esc to close).
- Slot assignments persist via `UserDefaults`.
- **Vim mode in text fields** (any app): pressing Esc in a text field enters normal mode (block cursor + floating mode badge). Supports counts, motions (`hjkl w b e ge 0 ^ $ gg G f t F T ; , % { }`), operators (`d c y > < g~ gu gU`) with motions and text objects (`iw aw iW aW i" a" i( a( i[ i{ i< ip ap`…), `x X s S D C Y p P r ~ J gJ i a I A o O u Ctrl-R .`, and visual / visual-line modes (`v`, `V`). Esc in normal mode (with nothing pending) passes through to the app. Toggle it and per-app exclusions from the menu bar or Settings.

## Tech Stack

- **Swift 5.9**, **SwiftUI + AppKit**, Swift Package Manager
- Targets **macOS 13+**
- Global hotkeys via Carbon `RegisterEventHotKey` API
- Vim mode uses a `CGEventTap` for keys and the Accessibility API (`AXUIElement`) to read and edit other apps' text fields
- Requires **Accessibility permissions** (for the vim-mode event tap and text editing)

## Build & Run

```
swift build              # debug build
./build.sh               # release build + .app bundle
open Spearo.app          # run (then grant Accessibility in System Settings)
```

Vim-mode diagnostics: `/usr/bin/log show --last 5m --predicate 'subsystem == "com.spearo.app"'`.

`build.sh` includes SwiftPM resources in `Contents/Resources` and ad-hoc signs the completed app for local use. Ad-hoc signatures change every build, which makes macOS drop the Accessibility approval; set `SPEARO_SIGN_IDENTITY` (e.g. `"Developer ID Application: …"`) to sign with a stable certificate instead. CI leaves it unset. Keep resource lookup and packaging aligned so installed builds launch without the build directory.

## Code Overview

```
Sources/Spearo/
  SpearoApp.swift              # @main entry point; menu-bar app with no window
  AppDelegate.swift            # Sets up status bar menu, registers hotkeys, manages dialog lifecycle
  Info.plist                   # Bundle config (LSUIElement=true hides dock icon)

  Models/
    SpearoSlot.swift           # Codable model: bundleIdentifier + display name

  Services/
    HotkeyManager.swift        # Wraps Carbon RegisterEventHotKey; maps key combos to callbacks
    SpearoManager.swift         # Singleton managing 12 slots: switching, adding, reordering, persistence
    VimModeController.swift    # Event tap + session handling for vim mode in other apps' text fields
    AccessibilityText.swift    # AXUIElement helpers (focused text field, value/selection read & write) and synthetic key events

  Vim/                         # Pure, unit-tested vim engine (no AppKit)
    VimText.swift              # Grapheme-indexed buffer, line helpers, UTF-16 conversion for AX ranges
    VimMotions.swift           # Word/find/bracket/paragraph motions and text objects
    VimCommand.swift           # Key + command types and the key-sequence parser
    VimEngine.swift            # Mode state machine: executes commands, registers, dot-repeat

  Views/
    SpearoDialogView.swift     # SwiftUI dialog with vim keybindings (j/k/d/x/p/v/G/gg)
    SpearoWindowController.swift  # NSPanel (floating, borderless, vibrancy) hosting the dialog; auto-dismisses on click-outside or app switch
    VimModeIndicator.swift     # Floating NORMAL/VISUAL badge shown at the focused field
```

### Key flows

**Hotkey registration:** `AppDelegate.setupHotkeys()` registers F1-F12 (no modifiers) and Ctrl+Shift+A/D through `HotkeyManager.register()`. Each registration calls Carbon's `RegisterEventHotKey` and stores a callback keyed by a unique ID.

**App switching:** `SpearoManager.switchToSlot()` looks up the slot's bundle identifier, finds the running app via `NSRunningApplication`, and activates it. If the app isn't running, it launches it via `NSWorkspace`.

**Dialog lifecycle:** `AppDelegate.openSpearoDialog()` creates a `SpearoWindowController` which instantiates a borderless `NSPanel` with `NSVisualEffectView` for the translucent background, hosts `SpearoDialogView` inside it, and auto-dismisses on outside click or app-switch notification.

**Vim mode:** `VimModeController` installs a session `CGEventTap`. In insert mode it only watches for Esc / Ctrl-[; on Esc in a focused text field (`AXText.focusedTextField()`) it starts a session. Each key in normal/visual mode reads the field's `AXValue` + `AXSelectedTextRange`, runs `VimEngine.handle()`, writes the minimal text change back by selecting the range and setting `AXSelectedText` (falling back to `AXValue`, then typed key events), and sets the new selection (a 1-char selection is the block cursor). `u` / Ctrl-R send Cmd+Z / Cmd+Shift+Z. The register is the system clipboard. Sessions end on focus change (AXObserver), app switch, or excluded apps (`spearo.vim.excludedApps`). Engine tests live in `Tests/SpearoTests/VimEngineTests.swift`.

**Slot persistence:** `SpearoManager` encodes the `[SpearoSlot?]` array to JSON and stores it in `UserDefaults` under the key `spearo.slots`.
