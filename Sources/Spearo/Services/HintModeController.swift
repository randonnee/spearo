import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog

/// `log show --predicate 'subsystem == "com.spearo.app" AND category == "hints"'` shows what was found.
private let log = Logger(subsystem: "com.spearo.app", category: "hints")

/// Homerow-style click hints: a hotkey puts a label on every clickable element of the frontmost app
/// (native controls and web content alike); typing a label clicks that element.
///
/// `ClickableElementCollector` finds the elements on a background queue. While labels are up, a
/// session event tap takes the keyboard so no key reaches the app. See docs/click-hints.md.
final class HintModeController {
    static let shared = HintModeController()

    /// Collection stops after this long and labels whatever it found by then.
    static let collectionBudget: TimeInterval = 1.5
    private static let clickModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]

    private(set) var isActive = false

    private let overlay = HintOverlay()
    private let queue = DispatchQueue(label: "com.spearo.hints", qos: .userInteractive)
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var eventTap: CFMachPort?
    private var swallowedKeyUps = Set<Int64>()
    /// Bumped on every activation and exit, so results of an abandoned collection are dropped.
    private var generation = 0
    private var targetPID: pid_t = 0
    private var targets: [HintTarget] = []
    /// Nil while elements are still being collected.
    private var matcher: HintMatcher?
    /// Keys typed before the labels appeared, replayed once they do.
    private var bufferedKeys: [CGEvent] = []
    /// Modifiers still held from the activation hotkey. They don't pick a click type until released.
    private var staleModifiers: CGEventFlags = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var mouseMonitor: Any?
    /// Browsers whose web accessibility tree has been requested. Only touched on `queue`.
    private var webAccessibilityPIDs = Set<pid_t>()

    private init() {}

    func toggle() {
        if isActive {
            exit()
        } else {
            activate()
        }
    }

    // MARK: - Lifecycle

    private func activate() {
        guard AXIsProcessTrusted() else {
            log.notice("Click hints need Accessibility permission")
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            overlay.showMessage("Spearo needs Accessibility access")
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ownPID else { return }
        guard enableEventTap() else {
            log.error("Click hints: couldn't create the event tap")
            return
        }

        isActive = true
        generation += 1
        targetPID = app.processIdentifier
        targets = []
        matcher = nil
        bufferedKeys = []
        staleModifiers = CGEventSource.flagsState(.combinedSessionState).intersection(Self.clickModifiers)
        observeExitTriggers()

        let generation = self.generation
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? "pid \(pid)"
        let isTeams = bundleID == "com.microsoft.teams2"
        let needsWebAccessibility = !isTeams && AXText.needsWebAccessibilityEnabled(app)
        let screenBounds = HintOverlay.screenBoundsInAXCoordinates()
        queue.async { [weak self] in
            guard let self else { return }
            let result = self.collectHints(
                pid: pid, bundleID: bundleID, isTeams: isTeams,
                needsWebAccessibility: needsWebAccessibility, screenBounds: screenBounds
            )
            DispatchQueue.main.async {
                self.show(result.targets, stats: result.stats, bundleID: bundleID, generation: generation)
            }
        }
    }

    private func collectHints(
        pid: pid_t, bundleID: String, isTeams: Bool, needsWebAccessibility: Bool, screenBounds: CGRect
    ) -> ClickableElementCollector.Result {
        func collect() -> ClickableElementCollector.Result {
            ClickableElementCollector.collect(pid: pid, screenBounds: screenBounds, budget: Self.collectionBudget)
        }
        func requestWebAccessibility() {
            let result = AXText.enableWebAccessibility(pid: pid, alwaysRequestEnhanced: isTeams)
            log.notice("Requested web accessibility in \(bundleID, privacy: .public): \(result, privacy: .public)")
        }

        if isTeams {
            return Self.collectWebView2Hints(collect: collect, requestWebAccessibility: requestWebAccessibility)
        }

        let newlyRequested = needsWebAccessibility && webAccessibilityPIDs.insert(pid).inserted
        if newlyRequested {
            requestWebAccessibility()
            Thread.sleep(forTimeInterval: 0.25)
        }
        let result = collect()
        if newlyRequested, result.stats.webAreas > 0, result.stats.webTargets == 0 {
            Thread.sleep(forTimeInterval: 0.4)
            return collect()
        }
        return result
    }

    static func collectWebView2Hints(
        collect: () -> ClickableElementCollector.Result,
        requestWebAccessibility: () -> Void,
        wait: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    ) -> ClickableElementCollector.Result {
        var result = collect()
        guard result.stats.webTargets == 0, !result.stats.timedOut else { return result }

        // Teams can expose only its native frame. Both AX requests can report errors while
        // still waking WebView2, and the web area may not exist until the tree is ready.
        requestWebAccessibility()
        for delay in [0.25, 0.4] {
            wait(delay)
            result = collect()
            if result.stats.webTargets > 0 || result.stats.timedOut { break }
        }
        return result
    }

    private func show(_ found: [HintTarget], stats: ClickableElementCollector.Stats, bundleID: String, generation: Int) {
        guard generation == self.generation, isActive else { return }
        log.notice("Click hints in \(bundleID, privacy: .public): \(found.count, privacy: .public) targets (\(stats.description, privacy: .public))")
        guard !found.isEmpty else {
            exit()
            overlay.showMessage("No clickable elements found")
            return
        }
        targets = found
        let labels = HintLabels.generate(count: found.count)
        matcher = HintMatcher(labels: labels)
        overlay.show(zip(labels, found).map { OverlayHint(label: $0, frame: $1.frame) })

        let buffered = bufferedKeys
        bufferedKeys = []
        for event in buffered where isActive {
            _ = handleKey(event)
        }
    }

    func exit() {
        guard isActive else { return }
        isActive = false
        generation += 1
        targets = []
        matcher = nil
        bufferedKeys = []
        overlay.hide()
        removeExitTriggers()
        disableTapIfIdle()
        // A key-up can go missing (secure input starting, say); don't leave the tap on for good.
        let generation = self.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.isActive, self.generation == generation else { return }
            self.swallowedKeyUps.removeAll()
            self.disableTapIfIdle()
        }
    }

    /// Labels go stale when the app changes underneath them.
    private func observeExitTriggers() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.processIdentifier != self?.targetPID { self?.exit() }
            },
            workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.exit()
            },
        ]
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.exit()
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] _ in
            self?.exit()
        }
    }

    private func removeExitTriggers() {
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers = []
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    // MARK: - Event tap

    /// Created on first use and only enabled while labels are up (and until their keys are released),
    /// so it costs nothing the rest of the time.
    private func enableEventTap() -> Bool {
        if eventTap == nil {
            let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
            let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: hintEventTapCallback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                return false
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            eventTap = tap
        }
        guard let eventTap else { return false }
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return true
    }

    private func disableTapIfIdle() {
        guard !isActive, swallowedKeyUps.isEmpty, let eventTap else { return }
        CGEvent.tapEnable(tap: eventTap, enable: false)
    }

    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let eventTap, isActive || !swallowedKeyUps.isEmpty {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
        case .flagsChanged:
            staleModifiers.formIntersection(event.flags)
        case .keyDown:
            guard isActive, !SyntheticKeys.isSynthetic(event) else { break }
            if handleKey(event) {
                swallowedKeyUps.insert(event.getIntegerValueField(.keyboardEventKeycode))
                return nil
            }
        case .keyUp:
            if swallowedKeyUps.remove(event.getIntegerValueField(.keyboardEventKeycode)) != nil {
                disableTapIfIdle()
                return nil
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - Keys

    /// Returns true when the key is consumed.
    private func handleKey(_ event: CGEvent) -> Bool {
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let modifiers = carbonModifiers(from: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)))
        // Spearo's hotkeys keep working: the hint hotkey again closes the labels, a slot hotkey
        // switches apps (which closes them too).
        if HotkeySettings.shared.isRegisteredHotkey(keyCode: UInt32(keyCode), modifiers: modifiers) {
            return false
        }
        if keyCode == kVK_Escape {
            exit()
            return true
        }

        let character = hintCharacter(event, keyCode: keyCode)
        guard var matcher else {
            // Still collecting: keep label keys for when the labels appear.
            if character != nil || keyCode == kVK_Delete {
                if let copy = event.copy() { bufferedKeys.append(copy) }
                return true
            }
            return consumeUnlessShortcut(flags)
        }

        if keyCode == kVK_Delete {
            matcher.deleteBackward()
            self.matcher = matcher
            overlay.update(typed: matcher.typed)
            return true
        }
        guard let character else { return consumeUnlessShortcut(flags) }

        switch matcher.type(character) {
        case .selected(let index):
            let target = targets[index]
            let action = ClickAction(flags: flags.subtracting(staleModifiers))
            exit()
            perform(action, on: target)
        case .narrowed:
            self.matcher = matcher
            overlay.update(typed: matcher.typed)
        case .rejected:
            break
        }
        return true
    }

    /// Cmd shortcuts close the labels and reach the app. Other keys are swallowed so they can't type
    /// into the app underneath.
    private func consumeUnlessShortcut(_ flags: CGEventFlags) -> Bool {
        guard flags.contains(.maskCommand) else { return true }
        exit()
        return false
    }

    /// The label character a key types, if any. Matches on the typed character, so labels work on any
    /// Latin layout; on non-Latin layouts it falls back to the letter on that key of a US keyboard.
    private func hintCharacter(_ event: CGEvent, keyCode: Int) -> Character? {
        let alphabet = HintLabels.defaultAlphabet
        guard let typed = NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased(),
              typed.count == 1, let character = typed.first else { return nil }
        if alphabet.contains(character) { return character }
        if character.isLetter, let letter = Self.usLetters[keyCode], alphabet.contains(letter) { return letter }
        return nil
    }

    private static let usLetters: [Int: Character] = [
        kVK_ANSI_A: "a", kVK_ANSI_B: "b", kVK_ANSI_C: "c", kVK_ANSI_D: "d", kVK_ANSI_E: "e",
        kVK_ANSI_F: "f", kVK_ANSI_G: "g", kVK_ANSI_H: "h", kVK_ANSI_I: "i", kVK_ANSI_J: "j",
        kVK_ANSI_K: "k", kVK_ANSI_L: "l", kVK_ANSI_M: "m", kVK_ANSI_N: "n", kVK_ANSI_O: "o",
        kVK_ANSI_P: "p", kVK_ANSI_Q: "q", kVK_ANSI_R: "r", kVK_ANSI_S: "s", kVK_ANSI_T: "t",
        kVK_ANSI_U: "u", kVK_ANSI_V: "v", kVK_ANSI_W: "w", kVK_ANSI_X: "x", kVK_ANSI_Y: "y",
        kVK_ANSI_Z: "z",
    ]

    // MARK: - Clicking

    private struct ClickAction: CustomStringConvertible {
        var button = SyntheticMouse.Button.left
        var count = 1
        var flags: CGEventFlags = []
        var moveOnly = false

        /// Modifiers held while typing a label's last character pick the kind of click.
        init(flags: CGEventFlags) {
            if flags.contains(.maskShift) { button = .right }
            if flags.contains(.maskAlternate) { count = 2 }
            if flags.contains(.maskCommand) { self.flags = .maskCommand }
            if flags.contains(.maskControl) { moveOnly = true }
        }

        var description: String {
            if moveOnly { return "move" }
            return (flags.contains(.maskCommand) ? "cmd-" : "")
                + (count > 1 ? "double-" : "")
                + (button == .right ? "right-click" : "click")
        }
    }

    private func perform(_ action: ClickAction, on target: HintTarget) {
        let point = Self.clickPoint(for: target)
        log.notice("Click hint: \(action.description, privacy: .public) at \(Int(point.x), privacy: .public),\(Int(point.y), privacy: .public)")
        // Apps that read the live keyboard state would otherwise see the label's modifiers too: an
        // Option-double-click in Finder also closes the window.
        Self.afterModifiersReleased {
            SyntheticMouse.move(to: point)
            guard !action.moveOnly else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                SyntheticMouse.click(at: point, button: action.button, count: action.count, flags: action.flags)
            }
        }
    }

    /// The middle of the element's visible part, re-read in case it moved since it was labelled.
    private static func clickPoint(for target: HintTarget) -> CGPoint {
        if let frame = AXText.frame(target.element) {
            let visible = frame.intersection(target.clip)
            if HintTargetFilter.isUsable(visible) {
                return CGPoint(x: visible.midX, y: visible.midY)
            }
        }
        return CGPoint(x: target.frame.midX, y: target.frame.midY)
    }

    private static func afterModifiersReleased(timeout: TimeInterval = 1.5, _ action: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            let held = CGEventSource.flagsState(.combinedSessionState).intersection(clickModifiers)
            if held.isEmpty || Date() >= deadline {
                action()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { poll() }
            }
        }
        poll()
    }
}

private func hintEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<HintModeController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.handleTapEvent(type: type, event: event)
}
