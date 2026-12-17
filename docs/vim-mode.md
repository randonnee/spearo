# Vim mode internals

> Keep this file in sync with the code: update it in the same change whenever you alter vim-mode behaviour, key routing, the write path, app workarounds, log messages, or limitations. See "Keep the docs current" in [AGENTS.md](../AGENTS.md).

Vim mode lets the user press Esc in a text field of *any* app and edit it with vim keys. It has two halves:

| Layer | Files | Knows about |
| --- | --- | --- |
| **Engine** | `Sources/Spearo/Vim/*` | Text, a selection, keys. Pure Swift, no AppKit. Unit-tested. |
| **Host** | `Services/VimModeController.swift`, `Services/AccessibilityText.swift`, `Views/VimModeIndicator.swift` | Event tap, focused element, Accessibility (AX) reads/writes, synthetic key events, the badge. Not unit-testable (needs Accessibility permission and real apps). |

Keep that split: if a change can be expressed as "given this text and selection, this key produces that text and selection", it belongs in the engine with a test.

## The engine

### Buffer and indices (`VimText`)
- Text is stored as `[Character]` (grapheme clusters), so `x` on an emoji deletes the whole emoji and `h`/`l` move by what the user sees.
- AX ranges are UTF-16 offsets. Convert at the boundary only: `range(ofUTF16:)` when reading, `utf16Range(of:)` when writing.
- Lines are split on `Character.isNewline` (handles `\n`, `\r\n`, U+2028…). `lineEnd(i)` is the index of the newline (or `count`); `clampNormal(i)` keeps a normal-mode cursor off the trailing newline unless the line is empty.
- `VimText.minimalEdit(from:to:)` gives the smallest replaced range + replacement; the host uses it so writes are small and undo-friendly.

### Host contract (`VimEngine`)
The host calls one of these per event and applies the returned `VimUpdate` (`text` if changed, `selection` to show, `consumed`, optional `effect`):

| Call | When |
| --- | --- |
| `enterNormalMode(text:selection:)` | Esc in insert mode. Cursor steps back one char like Vim; a non-empty selection becomes visual mode. Also finishes dot-repeat recording. |
| `handle(_:text:selection:)` | Every key in normal/visual mode. |
| `prepareForPassThrough(text:selection:)` | A key the host lets through (Cmd shortcuts, Home/End…). Collapses the block cursor to a caret so the app doesn't act on a 1-char selection. |
| `resync(text:selection:forceNormal:)` | After the app changed things itself (undo, paste, clicks). `forceNormal` after undo/redo, where apps select the restored text. |
| `reset()` / `discardInsertRecording()` | Focus moved away. |

Selection semantics are the core trick — the field's own selection *is* the vim cursor:
- **normal**: `cursor..<cursor+1` (block cursor), or an empty caret on an empty line.
- **visual**: anchor…cursor inclusive. **visual-line**: whole lines including the trailing newline.
- **insert**: caret.

On every `handle`, `sync(selection:)` reconciles with what the field reports, because the user may have clicked or selected with the mouse: in normal mode a selection longer than one char switches to visual (so `d` deletes a mouse selection); in visual mode a selection that no longer matches resets anchor/cursor.

### Parsing (`VimCommand.swift`)
Keys accumulate in `pendingKeys`; after each key `VimParser.parse` re-parses the whole sequence and returns `.incomplete` (wait — e.g. `d`, `2d`, `ci`, `f`), `.invalid` (drop the keys, swallow), or `.complete(count:command:)`. Counts multiply (`2d3w` = 6). A leading `0` is the motion, not a count. Normal and visual mode have separate grammars (`u` is undo in normal, lowercase in visual).

### Executing (`VimEngine.swift`)
- `evaluate(_:count:from:forOperator:)` turns a `Motion` into a target + kind (`exclusive` / `inclusive` / `linewise`). `forOperator` matters: `l` may reach the line end only for operators; `j`/`k` at a buffer edge fail for operators but are no-ops for movement.
- `motionRange` applies Vim's special cases: `cw` acts like `ce` on a word; `dw` on the last word of a line stops at the line end; `:help exclusive` (an exclusive motion ending in column 0 stops at the previous line end, and becomes linewise if it started at/before the first non-blank — this is what makes `d}` delete whole lines).
- `apply(_:range:linewise:from:)` performs an operator. Linewise delete of the last line removes the preceding newline; linewise change keeps the first line's indentation.
- Text objects live in `VimMotions.swift`. Multi-line inner brackets (`ci{` on a block) are linewise, matching Vim.

### Search
- `/pattern⏎` and `?pattern⏎` are ordinary motions (exclusive, like Vim), so they work after operators (`d/foo⏎`) and in visual mode. `VimParser.readPattern` reads the pattern out of the pending keys, applying Backspace / Ctrl-H, Ctrl-W and Ctrl-U. A Backspace on an empty pattern returns `.invalid`, which cancels the search the way Vim does. Because the pattern lives in the key sequence, dot-repeat just re-parses `d/foo⏎`.
- Patterns are **literal text**: Vim regex syntax isn't translated. `VimSearchPattern(typed:)` uses 'ignorecase' + 'smartcase' semantics and strips `\c` / `\C`. `*`/`#` take the keyword under or after the cursor (or else the punctuation run there, like Vim). They match it as a whole word (`g*`/`g#` don't) and ignore case, as Vim does with 'ignorecase'. They search from the word's start so the word itself is skipped.
- `VimText.search` collects all match starts once, then picks the `count`th one in the given direction with wraparound ('wrapscan'), so `999n` doesn't rescan the buffer 999 times. An empty pattern (`/⏎`) reuses `lastSearch` in the new direction; `n`/`N` reuse it in the same/opposite direction.
- **Incsearch preview:** while the pending keys are an unfinished search, `searchPreviewSelection()` parses `pendingKeys + [.enter]` and returns the match it would land on (in visual mode, the selection extended to it). `makeUpdate` shows that instead of the cursor, so the field scrolls to and highlights the match. While a preview is shown, `sync(selection:)` ignores the field's selection: otherwise the multi-character match would look like a mouse selection and switch to visual mode. The badge shows the edited pattern via `VimParser.describe` (`d/fo`, not `d/foo⌫`).

### Registers
`VimRegister` protocol. The app uses `VimPasteboardRegister` (system clipboard, like `clipboard=unnamed`): it remembers whether *its own* last write was linewise via `changeCount`; text copied elsewhere that ends in `\n` pastes linewise. Tests use `VimMemoryRegister`. In single-line fields pasted newlines become spaces.

### Dot-repeat
`record(keys)` stores the key sequence of the last change. For commands that enter insert mode, the text typed afterwards is unknown to the engine (the app handles insert-mode typing), so at the next `enterNormalMode` it diffs the buffer against the snapshot taken when insert began (`minimalEdit`) and stores the inserted text. `.` re-parses the keys, re-executes, inserts that text, and leaves insert mode. `N.` replaces the original count.

### Undo
The engine doesn't keep history. `u`/Ctrl-R return `VimEffect.undo(n)`/`.redo(n)`; the host sends Cmd+Z / Cmd+Shift+Z so the app's own undo stack (which also covers insert-mode typing) is used.

### Adding a command
1. Add a case to `Motion`, `NormalAction`, `VisualAction`, `Operator`, or `TextObject` in `VimCommand.swift`.
2. Parse it in `VimParser` (`parseNormal`, `parseVisual`, or `parseMotion` — motions are shared by both modes and by operators).
3. Implement it in `VimEngine` (`evaluate` for motions, `perform` for actions, `textObjectRange` for objects). Call `record(keys)` if it changes text and should be dot-repeatable.
4. Add cases to `VimEngineTests`.

### Tests
`Tests/SpearoTests/VimEngineTests.swift` uses `VimHarness`, which acts as the host app: it applies updates, and while the engine is in insert mode it inserts typed characters itself. Notation:

```swift
check("foo b|ar baz", "ciwqux<Esc>", "foo qu|x baz")   // | = cursor (before the char under it)
check("fo|o", "obar<Esc>", "fooba|r", multiline: false)
```

Special keys: `<Esc> <CR> <BS> <Del> <Tab> <Left> <Right> <Up> <Down>`, and `<C-x>` for Ctrl+letter (`<C-r>`, `<C-w>`). For selections, registers, pass-through, or effects, use `VimHarness` directly (`harness.selection`, `harness.register`, `harness.lastConsumed`, `harness.undoCount`).

## The host (`VimModeController`)

### Event tap
- Session-level `CGEventTap` (key down/up) installed on the main run loop once `AXIsProcessTrusted()`; until then a 2 s timer retries. `tapDisabledByTimeout` re-enables it.
- **Insert mode fast path:** any key that isn't Esc / Ctrl-[ returns immediately — no AX calls while the user types.
- Keys are always passed through when Spearo itself is frontmost (its dialog has its own vim keys), the app is excluded, the key is one of Spearo's own hotkeys (`HotkeySettings.isRegisteredHotkey`), or click hints are showing (`HintModeController.shared.isActive`; their own tap may sit behind this one — see [click-hints.md](click-hints.md#event-tap)).
- Events Spearo posts are tagged with `SyntheticKeys.marker` in `eventSourceUserData`, and the tap ignores them.
- When a key-down is swallowed its key-up is swallowed too (`swallowedKeyUps`).

### Key routing in normal/visual mode (`classify`)
| Key | Result |
| --- | --- |
| Cmd + anything | pass through (block collapsed first in normal mode), resync 0.1 s later |
| Ctrl-R, Ctrl-[, Ctrl-C, Ctrl-N/P/H/J, Ctrl-U/W | vim keys (Ctrl-U/W only edit a search pattern; elsewhere the engine drops them) |
| other Ctrl+letter | swallowed — in Cocoa they're Emacs edits (Ctrl-D deletes, Ctrl-K kills) |
| Esc, Return, Delete, Forward Delete, Tab, arrows | vim keys (Shift-Tab and Shift/Option-arrows pass through) |
| F-keys, Home/End, Page Up/Down (no printable char) | pass through |
| Option + character | swallowed (would insert é, ∑, …) |
| anything else | `.char` from the event's characters (respects keyboard layout) |

The engine itself returns `consumed: false` for Esc with nothing pending, and Enter/Tab in single-line fields.

### Sessions
- Esc in insert mode → `beginNormalMode()`: find the focused text field (`AXText.focusedTextField()` — role AXTextField/AXTextArea/AXComboBox/AXSearchField, or any element with an `AXEditableAncestor`; never secure fields), check it isn't Spearo's or an excluded app's, read a snapshot, and *try* setting the selection (some apps report it read-only but accept it). Any failure → return false and Esc goes to the app untouched.
- Each later key: confirm focus is still the session's field (`matchSession`; a text field in the same app at the same frame also counts, because Chromium sometimes replaces elements), read `AXValue` + `AXSelectedTextRange`, run the engine, apply.
- Sessions end on app activation (`NSWorkspace.didActivateApplicationNotification`), focus change (`AXObserver` for `kAXFocusedUIElementChangedNotification`, one per pid), or exclusion. Ending collapses the block cursor back to a caret — but only if the selection is still exactly the block Spearo drew (`blockCursor`), so a real user selection is never touched. Otherwise switching back to the app and typing would replace the character under the old block.
- A global AX messaging timeout of 0.25 s keeps a hung app from stalling the tap.

### Writing text (`write(from:to:element:)`)
1. `minimalEdit` → select that range (`AXSelectedTextRange`) → set `AXSelectedText` to the replacement. This keeps the app's undo stack and scroll position.
2. **Verify** (`editLanded`): re-read `AXValue` for up to 120 ms. Some apps return success but ignore the write (Chrome's address bar).
3. If `AXSelectedText` *errored*, try setting the whole `AXValue` (breaks undo, last AX resort).
4. If nothing landed, switch the session to **typing mode** (`typesEdits`): wait until the selection reads back as the target range (`selectionSettles`), then post Delete, or type the replacement as unicode key events (line breaks as Shift+Return so chat fields don't send). Typed edits are async, so the final selection is applied 80 ms later.

`u`/Ctrl-R post Cmd+Z / Cmd+Shift+Z via `SyntheticKeys.press("z", …)`, which looks up the key that types "z" on the current layout (`UCKeyTranslate`) — a hard-coded `kVK_ANSI_Z` would be Cmd+W on AZERTY. Afterwards `expectsAppSelectionChange` makes the next read treat the app's selection of restored text as a cursor, not a visual selection.

### App-specific behaviour
- **Native Cocoa (TextEdit, Notes, Mail…)**: AX reads/writes work directly.
- **Chrome and other Chromium browsers**: page content has no AX tree until asked. `AXText.isChromiumBased` (a `"* Framework.framework"` in `Contents/Frameworks`) gates `enableWebAccessibility`, which tries `AXManualAccessibility` (Electron) and falls back to `AXEnhancedUserInterface` (Chrome; returns -25205 for the former). Done once per pid on the first Esc that finds no text field, then polls up to 0.3 s. Side effect: Chrome behaves as if a screen reader is on until it quits. The omnibox accepts selection changes but ignores `AXSelectedText`, so it runs in typing mode.
- **Electron apps**: `AXManualAccessibility` works.
- **Default exclusions** (`defaultExcludedBundleIDs`): terminals (Terminal, iTerm2, Ghostty, kitty, Alacritty, WezTerm, Warp, Hyper, Rex), editors with their own vim mode or partial AX text (MacVim, Neovide, VS Code, Cursor, Zed, Xcode), and launchers where Esc must close (Spotlight, Raycast, Alfred).

### Indicator
`VimModeIndicator` is a non-activating, click-through panel. Short fields (< 64 pt tall) get the badge just below their right edge; tall ones get it inside the bottom-right corner of the visible area (the parent `AXScrollArea` frame if there is one, since a text view can be much taller than what's on screen). AX frames are top-left origin; it converts to AppKit coordinates using the primary screen height.

## Debugging

Read Spearo's log after the user reproduces the problem (your shell can't use AX on other apps):

```sh
/usr/bin/log show --last 5m --predicate 'subsystem == "com.spearo.app"' --style compact
```

| Log line | Meaning |
| --- | --- |
| `Event tap not installed (accessibility trusted: false)` | No Accessibility approval — see [signing-and-permissions.md](signing-and-permissions.md) |
| `Normal mode in app=… role=… value=string(N) range=…` | Session started; shows what the field reported |
| `Esc: no usable text field — …` | Focused element isn't a text field (or none: AX tree not enabled) |
| `Esc: can't set the selection (AXError …)` | Field is read-only to AX |
| `Enabled web accessibility in …` | Chromium/Electron tree requested, with AX error codes |
| `Accessibility edits don't apply here …; typing edits instead` | Session switched to typing mode |

Common AX errors: -25205 attribute unsupported, -25200 failure, -25204 cannot complete (app busy/timeout), -25211 API disabled (no permission).

## Known limitations
- Not implemented: marks, named registers, macros, `R`, `gv`, block visual, counts on insert (`3ifoo`), Ctrl-D/U scrolling.
- Search: no regex, search offsets (`/foo/e`), history, or highlighting of every match. "Pattern not found" isn't reported: the cursor just stays put, and while typing, the lack of a preview selection is the only sign. Option-typed characters (é, ∑) can't be typed into a pattern, because the host swallows Option+key in normal mode.
- `j`/`k` move by logical lines, not wrapped display lines.
- Undo granularity is the app's: `ciw` + typing is usually two undo steps.
- IME composition isn't detected; Esc during composition enters normal mode.
- Apps that expose only part of their text over AX (code editors using hidden textareas, virtualized editors) will behave oddly — exclude them.
