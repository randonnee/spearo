# Click hints internals

> Keep this file in sync with the code: update it in the same change whenever you alter how targets are found, filtered, labelled or clicked, the key handling, app workarounds, log messages, or limitations. See "Keep the docs current" in [AGENTS.md](../AGENTS.md).

Click hints are Spearo's take on [Homerow](https://www.homerow.app/) (whose open-source predecessor was Vimac): a hotkey (default Shift+Cmd+Space) puts a short label on every clickable element of the frontmost app, and typing a label clicks that element. Like vim mode it works through the Accessibility API, so it needs the same permission ([signing-and-permissions.md](signing-and-permissions.md)).

| Layer | Files | Knows about |
| --- | --- | --- |
| **Pure logic** | `Hints/HintLabels.swift`, `Hints/HintTargetFilter.swift` | Label generation, typed-prefix matching, which roles count, dedupe rules. No AppKit or AX. Unit-tested in `HintTests.swift`. |
| **Collection** | `Services/ClickableElementCollector.swift`, `AXText.visibleDescendants` | Walking the AX tree, querying web views. Runs on a background queue. |
| **Host** | `Services/HintModeController.swift`, `Views/HintOverlay.swift`, `SyntheticMouse` (in `AccessibilityText.swift`) | Hotkey toggle, event tap, overlay panels, posting the click. |

## Flow

1. The Carbon hotkey (`"clickHints"` in `AppDelegate`) calls `HintModeController.toggle()`.
2. `activate()` checks `AXIsProcessTrusted()` (shows a notice and the system prompt if not), enables the event tap, sets `isActive`, and starts collection on `queue`. Keys typed before the labels appear are buffered and replayed.
3. For Chromium-based browsers, Electron apps, and Firefox, the first activation per pid calls `AXText.enableWebAccessibility` and waits 0.25 s. If that first collection then finds a web view but no targets in it, it waits 0.4 s and collects again, because the browser builds the tree asynchronously. Microsoft Teams uses the WebView2 wake-up below instead.
4. `ClickableElementCollector.collect` returns `[HintTarget]` (element, visible frame, clip rect). `HintLabels.generate` assigns labels, and `HintOverlay` draws them.
5. Each key goes through `HintMatcher`. When a label is complete, labels are hidden, the tap is released, and the element is clicked.

## Finding targets (`ClickableElementCollector`)

**Roots, in order:** open menus (the `AXMenu` child of a menu bar item with `AXSelected`, or an `AXMenu` child of the app for context menus), then non-standard windows (panels, popovers, dialogs: any `AXWindows` entry whose subrole isn't `AXStandardWindow`), then the focused window (or main window), then the top-level menu bar items. The menu bar is skipped when the focused window is `AXFullScreen`. Menu bar items are never descended into, because their menus are in the tree even while closed. A root that yielded at least one target becomes an *occluder*: later elements whose centre lies inside it are skipped. Only roots with targets count, so an invisible helper window can't hide the whole app.

**Native walk:** depth-first, with one `AXUIElementCopyMultipleAttributeValues` call (role, subrole, position, size, enabled) per element and a second call for children when descending.
- A subtree whose frame is entirely outside the current clip is skipped. The clip starts as window ∩ screens and narrows at every `AXScrollArea` and `AXWebArea`. Elements without a frame are always descended into.
- Tables and outlines use `AXVisibleRows` (plus `AXHeader`), and native lists use `AXVisibleChildren`. Otherwise a 10,000-row outline costs 10,000 round trips.
- The budget is `HintModeController.collectionBudget` (1.5 s). After that, collection stops and shows what it has (`timed out` in the log). AX calls use the 0.25 s global messaging timeout set by `VimModeController.start()`.

**Web views (`AXWebArea`):** one call to the parameterized attribute `AXUIElementsForSearchPredicate` with `AXSearchKey: AXAnyTypeSearchKey`, `AXVisibleOnly: true`, `AXDirection: AXDirectionNext`, `AXResultsLimit: 3000`. This is the search VoiceOver's rotor uses. WebKit (Safari, every `WKWebView`) and Chromium (Chrome, Edge, Brave, Arc, Electron apps) both implement it. The browser does the traversal and the off-screen test in-process, and returns visible elements in document order. Each result then costs one multi-attribute fetch, plus an action check for pressable roles. The call gets a 2 s messaging timeout on the web area element. Iframes come back as nested `AXWebArea` results, which are searched in turn (up to 3 levels). If the search errors or returns nothing, the web area is walked like native UI instead (`search failed` in the log).

**Microsoft Teams (`com.microsoft.teams2`):** Teams hosts WebView2 in a separate bundle, so the main app doesn't match the Chromium framework check. If a collection finds no web targets and hasn't timed out, Spearo requests both `AXManualAccessibility` and `AXEnhancedUserInterface` on the main Teams app. The setters can [report errors and still wake the tree](https://github.com/vmlrodrigues/CoughButton/blob/main/FINDINGS.md#six-gotchas). Spearo retries after 0.25 s, then after another 0.4 s if needed, even if the first walk found only the native window and no `AXWebArea`. Each activation checks again because the web tree can be missing without the app PID changing.

**What gets a label** (`HintRoles.kind`, `HintTargetFilter`):
| Kind | Roles | Rule |
| --- | --- | --- |
| control | button, link, checkbox, radio (includes tabs), pop-up/menu button, menu (bar) item, disclosure triangle, text field/area, combo box, slider, incrementor, colour well, date/time field, Dock item | Labelled if enabled. Children not searched. |
| row | `AXRow` outside web views | Labelled. Inside it, only real buttons (`HintRoles.rowControls`) get their own label; text cells are covered by the row. |
| outline row | web `AXRow` with subrole `AXOutlineRow` | Labelled if enabled, even without `AXPress`. Chromium maps ARIA tree items (such as Teams conversations) to this role/subrole. Nested rows and controls can get their own labels. |
| pressable | `AXGroup`, `AXImage`, `AXStaticText`, `AXCell`, ordinary web `AXRow`, `AXHeading`, … | Labelled only if `AXUIElementCopyActionNames` includes `AXPress` (web elements with their own click handler, SwiftUI tap gestures). |

Filter rules, applied in tree order:
- Frames are clipped to what's visible, and anything under 4×4 pt is dropped.
- The same Accessibility element is labelled only once, even if a nested web view search returns it with a different clip.
- Different elements can represent the same control, such as a button inside a link. The first target wins if all frame edges are within 3 pt, or if both frames contain both click centres and either the centres are within 3 pt on each axis or the frames overlap by at least 85% of the larger one. The same test applies to `AXPress` candidates before their actions are fetched.
- **Inherited AXPress:** WebKit reports `AXPress` on *every descendant* of an element with a click listener (`AccessibilityNodeObject::mouseButtonListener` walks up the ancestors). Chromium distinguishes its own handlers (`kClick`) from `kClickAncestor`. So a pressable element inside an already-labelled element is skipped, and its actions aren't even fetched.
- **Page-level handlers:** React and similar frameworks attach their listeners to the root element. A pressable element covering more than 40% of its web view (or window) gets no label but still suppresses pressables inside it. Without this rule, Safari would label every text run of a React app.
- Containment alone does not suppress controls, so links inside a clickable card and menu buttons at the edge of a chat row keep their labels.

## Labels and keys

- Alphabet `HintLabels.defaultAlphabet` = `fjdkslaghrueiwoqptyvmcxbnz` (home row first). Labels are prefix-free, as short as possible, with single characters first (earlier elements get them). Longer labels start with the least convenient characters. With 26 characters, up to 26 targets get 1 character, up to 676 get at most 2, and so on. Shown uppercase, typed in either case.
- Matching uses the *typed character* (`charactersIgnoringModifiers`), so AZERTY or Dvorak users type the letters they see. On non-Latin layouts it falls back to the US letter on that key.
- Keys while labels are up:

| Key | Effect |
| --- | --- |
| label characters | narrow; at a full label, click. The typed prefix is dimmed and non-matching labels are hidden. Characters that match no label are ignored. |
| Delete | remove the last typed character |
| Esc | close |
| Cmd + non-label key | close and pass the shortcut to the app |
| any Spearo hotkey | passed through: the hint hotkey closes the labels, slot hotkeys switch apps |
| anything else | swallowed |

- **Modifiers on the final character** pick the click: Shift = right-click, Cmd = Cmd-click (open link in new tab), Option = double-click, Ctrl = move the pointer only (hover). They combine (Cmd+Option = Cmd-double-click). Modifiers still held from the activation hotkey (`staleModifiers`, cleared via `flagsChanged`) don't count until released and pressed again.
- Labels also close on mouse down, scroll wheel, app activation (other than the target), Space change, and screen reconfiguration.

## Clicking

`perform` re-reads the element's frame (it may have moved since it was labelled) and aims at the centre of its visible part (frame ∩ the clip recorded at collection). It waits until all modifier keys are released (up to 1.5 s), then posts a `mouseMoved` to that point, and 30 ms later the down/up pair(s) with `mouseEventClickState` set and **explicit** event flags. The wait matters because apps that read the live keyboard state would otherwise see the label's modifier: Option-double-click in Finder also closes the window. The pointer stays where it clicked.

Real mouse events are used rather than `AXPress` because they work on everything visible, focus text fields where clicked, and trigger hover-dependent UI. The cost is that the centre of a link that wraps across lines can fall between its line fragments.

## Event tap

`HintModeController` owns a separate session event tap (keyDown, keyUp, flagsChanged). It is created on first use, enabled while labels are up, and disabled once every swallowed key's key-up has arrived (or 1 s after closing, as a fallback). It ignores `SyntheticKeys`-marked events. The vim tap may sit in front of it in the tap chain (whichever was created last is first), so `VimModeController.handleKeyDown` returns early while `HintModeController.shared.isActive`. Otherwise Esc in a text field would enter vim normal mode instead of closing the labels.

## Overlay

`HintOverlay` keeps one borderless, non-activating, mouse-transparent `NSPanel` per screen. They sit at `CGWindowLevelForKey(.assistiveTechHighWindow)` (above menus) and join all Spaces, including full-screen ones. Each `HintOverlayView` is flipped, with `axOrigin` set to its screen's top-left in AX coordinates, so a hint frame maps to view coordinates by subtracting `axOrigin`. A label is shown on the screen containing its element's centre. It is centred on the element's visible frame (horizontally and vertically), then clamped to the screen.

Each label is a `HintLabelView`: its letters on a capsule of glass (a circle for one letter). On macOS 26+ that's Liquid Glass (`NSGlassEffectView`), and each screen's labels sit in one `NSGlassEffectContainerView` so their glass renders in a single pass. With the default spacing of 0, only labels that touch or overlap merge. On macOS 14–15 it's an `NSVisualEffectView` (`.popover`, behind-window, forced `.active` because Spearo is never the active app, clipped by a stretchable `maskImage`). The text uses semantic colours (`labelColor`, with `tertiaryLabelColor` for the typed prefix), so it follows the glass's light or dark appearance. Labels are rebuilt as subviews on every activation; typing only hides views and redraws the text. `showMessage` draws a toast ("No clickable elements found", "Spearo needs Accessibility access") on the pointer's screen for 1.5 s.

## Debugging

```sh
/usr/bin/log show --last 5m --predicate 'subsystem == "com.spearo.app" AND category == "hints"' --style compact
```

| Log line | Meaning |
| --- | --- |
| `Click hints in <bundle>: N targets (visited V, action checks A, web areas W (search failed F, T targets), X ms[, timed out])` | One activation. `search failed` > 0 means web views were walked instead of searched, which is slower and may miss things. `timed out` means the 1.5 s budget ran out. |
| `Requested web accessibility in <bundle>: …` | Chromium/Firefox startup or a Teams activation that found no web targets. Check the subsequent target counts; an AX error here doesn't necessarily mean the tree stayed empty. |
| `Click hint: <cmd-|double-|right-click|move> at x,y` | What was clicked, in global top-left coordinates |
| `Click hints need Accessibility permission` | Not trusted; see [signing-and-permissions.md](signing-and-permissions.md) |
| `Click hints: couldn't create the event tap` | `CGEvent.tapCreate` failed despite trust (stale approval: reset it) |

If an app gets too few labels, look at its tree with Accessibility Inspector (Xcode → Open Developer Tool). Check whether the missing element's role is in `HintRoles` and whether it reports `AXPress`. In Teams, `web areas 0` with only window buttons and menu items means Spearo didn't reach the WebView2 tree. Test Teams with Accessibility Inspector closed: the inspector can wake the tree itself.

## Known limitations

- No text search (Homerow's default mode): labels only.
- **Hover-only controls get labels even while invisible.** Accessibility has no notion of whether an element is drawn: `display: none` / `visibility: hidden` content is already absent from the tree, but `opacity: 0` elements (and native controls drawn transparent until hovered) look exactly like visible ones in both WebKit and Chromium. Telling them apart would mean inspecting screen pixels, which needs Screen Recording permission. The user decided against that (a screenshot-based "Skip Hidden Elements" option was built and removed), so don't reintroduce it.
- Click handlers attached by event delegation (React 17+, jQuery `.on` on a container) are invisible to AX. Those elements get a label only if they have a role (button, link, …).
- Scrollable regions *inside* web pages can't be pruned separately. Elements scrolled out of an inner `overflow: auto` box can still get labels if the browser reports them as visible.
- Submenus: only the top-level open menu is labelled. Items in an open submenu aren't.
- Windows of the frontmost app that aren't focused (other than panels) aren't labelled, and other apps' windows never are.
- Setting `AXEnhancedUserInterface` on Chrome (needed for its web content) makes it behave as if VoiceOver were running until it quits: slightly slower, and some window managers animate its windows.
- Not verifiable from an agent's shell (no Accessibility permission). Test changes by having the user activate hints in Safari, Chrome, an Electron app, and a native app, then read the log above.
