import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog
import UniformTypeIdentifiers

/// `log show --predicate 'subsystem == "com.spearo.app"'` shows why vim mode did or didn't engage.
private let log = Logger(subsystem: "com.spearo.app", category: "vim")

/// The unnamed register lives on the system clipboard, like Vim with `clipboard=unnamed`.
final class VimPasteboardRegister: VimRegister {
    private let pasteboard = NSPasteboard.general
    private var ownChangeCount = -1
    private var ownLinewise = false

    func write(_ text: String, linewise: Bool) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        ownChangeCount = pasteboard.changeCount
        ownLinewise = linewise
    }

    func read() -> (text: String, linewise: Bool)? {
        guard let text = pasteboard.string(forType: .string) else { return nil }
        if pasteboard.changeCount == ownChangeCount {
            return (text, ownLinewise)
        }
        // Text copied elsewhere that ends in a newline pastes as whole lines.
        return (text, text.hasSuffix("\n"))
    }
}

/// Vim modes for text fields in any app.
///
/// A session event tap watches key presses. Escape in a text field enters normal mode; from then on
/// keys go to a `VimEngine`, which edits the field through the Accessibility API, until a command
/// returns to insert mode or focus moves elsewhere.
final class VimModeController: ObservableObject {
    static let shared = VimModeController()

    /// Apps with their own vim mode or where Escape must keep its usual meaning.
    static let defaultExcludedBundleIDs = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "dev.warp.Warp-Stable",
        "co.zeit.hyper",
        "com.superlogical.rex",
        "org.vim.MacVim",
        "com.neovide.neovide",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed",
        "com.apple.dt.Xcode",
        "com.apple.Spotlight",
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred",
    ]

    private let enabledKey = "spearo.vim.enabled"
    private let excludedKey = "spearo.vim.excludedApps"

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: enabledKey)
            updateEventTap()
        }
    }

    @Published private(set) var excludedBundleIDs: [String] {
        didSet { UserDefaults.standard.set(excludedBundleIDs, forKey: excludedKey) }
    }

    @Published private(set) var hasAccessibilityPermission = AXIsProcessTrusted()

    private let engine = VimEngine(register: VimPasteboardRegister())
    private let indicator = VimModeIndicator()
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var didPromptForPermission = false
    private var workspaceObserver: NSObjectProtocol?

    private struct Session {
        let field: FocusedTextField
        /// Where the mode indicator goes.
        let frame: CGRect?
        /// The field's own frame, to recognize it if the app swaps the element.
        let elementFrame: CGRect?
    }

    private var session: Session?
    /// The block cursor we last drew, so we only collapse our own selection when leaving a field.
    private var blockCursor: NSRange?
    private var swallowedKeyUps = Set<Int64>()
    private var resyncWork: DispatchWorkItem?
    /// After undo/redo the app selects the restored text; treat that as a cursor, not a visual selection.
    private var expectsAppSelectionChange = false

    private var focusObserver: AXObserver?
    private var focusObserverApp: AXUIElement?
    private var observedPID: pid_t = 0
    private var accessibilityEnabledPIDs = Set<pid_t>()
    /// Set when the current field ignores Accessibility text edits (Chrome's address bar reports
    /// success but changes nothing); edits are then typed as key events.
    private var typesEdits = false

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: enabledKey) as? Bool ?? true
        excludedBundleIDs = defaults.stringArray(forKey: excludedKey) ?? Self.defaultExcludedBundleIDs
    }

    // MARK: - Lifecycle

    func start() {
        // Never let a hung app stall the event tap for long.
        AXUIElementSetMessagingTimeout(AXText.systemWide, 0.25)

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.endSession(collapseSelection: true)
        }

        updateEventTap()
    }

    private func updateEventTap() {
        guard isEnabled else {
            removeEventTap()
            stopPermissionPolling()
            endSession(collapseSelection: true)
            return
        }
        guard eventTap == nil else { return }

        if installEventTap() {
            log.notice("Event tap installed")
            hasAccessibilityPermission = true
            stopPermissionPolling()
            return
        }

        hasAccessibilityPermission = AXIsProcessTrusted()
        log.notice("Event tap not installed (accessibility trusted: \(self.hasAccessibilityPermission, privacy: .public))")
        if !hasAccessibilityPermission && !didPromptForPermission {
            didPromptForPermission = true
            promptForAccessibility()
        }
        startPermissionPolling()
    }

    private func installEventTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: vimEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source
        return true
    }

    private func removeEventTap() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapSource, .commonModes)
        }
        eventTap = nil
        eventTapSource = nil
    }

    private func startPermissionPolling() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.hasAccessibilityPermission = AXIsProcessTrusted()
            if self.hasAccessibilityPermission {
                self.updateEventTap()
            }
        }
    }

    private func stopPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func promptForAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        hasAccessibilityPermission = AXIsProcessTrustedWithOptions(options)
    }

    /// Click hints need the permission too, and may be used with vim mode off (when nothing polls).
    func refreshAccessibilityPermission() {
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    func openAccessibilitySettings() {
        promptForAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Excluded apps

    func isExcluded(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return excludedBundleIDs.contains(bundleID)
    }

    func setExcluded(_ bundleID: String, _ excluded: Bool) {
        if excluded {
            guard !excludedBundleIDs.contains(bundleID) else { return }
            excludedBundleIDs.append(bundleID)
            if let session, NSRunningApplication(processIdentifier: session.field.pid)?.bundleIdentifier == bundleID {
                endSession(collapseSelection: true)
            }
        } else {
            excludedBundleIDs.removeAll { $0 == bundleID }
        }
    }

    func chooseAppToExclude() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.prompt = "Disable Vim Mode"
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls {
                if let bundleID = Bundle(url: url)?.bundleIdentifier {
                    self?.setExcluded(bundleID, true)
                }
            }
        }
    }

    static func displayName(for bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    // MARK: - Key handling

    fileprivate func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        case .keyDown:
            guard !SyntheticKeys.isSynthetic(event) else { break }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if handleKeyDown(event) {
                swallowedKeyUps.insert(keyCode)
                return nil
            }
            swallowedKeyUps.remove(keyCode)
        case .keyUp:
            if swallowedKeyUps.remove(event.getIntegerValueField(.keyboardEventKeycode)) != nil {
                return nil
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// Returns true when the key was handled and must not reach the app.
    private func handleKeyDown(_ event: CGEvent) -> Bool {
        // Click hints own the keyboard while their labels are up (their tap may sit behind this one).
        guard isEnabled, !HintModeController.shared.isActive else { return false }
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        // Typing in insert mode: only Escape matters, so get out of the way as fast as possible.
        if engine.mode == .insert && !isEscape(event, keyCode: keyCode, flags: flags) {
            return false
        }

        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ownPID,
              !isExcluded(app.bundleIdentifier) else {
            if session != nil { endSession(collapseSelection: true) }
            return false
        }

        let modifiers = carbonModifiers(from: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)))
        if HotkeySettings.shared.isRegisteredHotkey(keyCode: UInt32(keyCode), modifiers: modifiers) {
            return false
        }

        if engine.mode == .insert {
            return beginNormalMode()
        }

        // In vim mode: make sure we're still in the same field.
        guard let session, let focused = AXText.focusedElement(), let current = matchSession(session, to: focused) else {
            endSession(collapseSelection: true)
            return isEscape(event, keyCode: keyCode, flags: flags) ? beginNormalMode() : false
        }
        self.session = current

        switch classify(event, keyCode: keyCode, flags: flags) {
        case .swallow:
            return true
        case .passThrough:
            passThrough(in: current)
            return false
        case .key(let key):
            return process(key, in: current)
        }
    }

    /// The session, if `element` is still its field. Chromium sometimes replaces the element behind a
    /// field while it is edited, so a text field of the same app at the same place also counts.
    private func matchSession(_ session: Session, to element: AXUIElement) -> Session? {
        if CFEqual(element, session.field.element) { return session }
        guard let field = AXText.textField(for: element),
              field.pid == session.field.pid,
              let frame = AXText.frame(element),
              frame == session.elementFrame else {
            return nil
        }
        return Session(field: field, frame: session.frame, elementFrame: frame)
    }

    private func isEscape(_ event: CGEvent, keyCode: Int, flags: CGEventFlags) -> Bool {
        let modifiers = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        if keyCode == kVK_Escape { return modifiers.isEmpty }
        if modifiers == .maskControl {
            return NSEvent(cgEvent: event)?.charactersIgnoringModifiers == "["
        }
        return false
    }

    private enum KeyDisposition {
        case key(VimKey)
        case passThrough
        case swallow
    }

    private func classify(_ event: CGEvent, keyCode: Int, flags: CGEventFlags) -> KeyDisposition {
        if flags.contains(.maskCommand) { return .passThrough }

        if flags.contains(.maskControl) {
            guard let char = NSEvent(cgEvent: event)?.charactersIgnoringModifiers?.lowercased().first else {
                return .passThrough
            }
            // Ctrl-U and Ctrl-W only do something while a search pattern is typed; elsewhere the
            // engine drops them like any unknown key.
            if "r[cnphjuw".contains(char) { return .key(.ctrl(char)) }
            // Other Ctrl+letter combos are Emacs-style edits in Cocoa (Ctrl-D deletes, Ctrl-K kills
            // the line); don't let them change text in normal mode.
            return char.isLetter ? .swallow : .passThrough
        }

        let shiftOrOption = !flags.intersection([.maskShift, .maskAlternate]).isEmpty
        switch keyCode {
        case kVK_Escape: return .key(.escape)
        case kVK_Return, kVK_ANSI_KeypadEnter: return .key(.enter)
        case kVK_Delete: return .key(.backspace)
        case kVK_ForwardDelete: return .key(.delete)
        case kVK_Tab: return flags.contains(.maskShift) ? .passThrough : .key(.tab)
        case kVK_LeftArrow: return shiftOrOption ? .passThrough : .key(.left)
        case kVK_RightArrow: return shiftOrOption ? .passThrough : .key(.right)
        case kVK_UpArrow: return shiftOrOption ? .passThrough : .key(.up)
        case kVK_DownArrow: return shiftOrOption ? .passThrough : .key(.down)
        default: break
        }

        guard let characters = NSEvent(cgEvent: event)?.characters,
              characters.count == 1,
              let char = characters.first,
              let scalar = char.unicodeScalars.first else {
            return .passThrough
        }
        // Function keys, Home/End, Page Up/Down and other non-text keys.
        if scalar.value < 0x20 || (0xF700...0xF8FF).contains(scalar.value) {
            return .passThrough
        }
        // Option-typed characters would otherwise be inserted into the field.
        if flags.contains(.maskAlternate) { return .swallow }
        return .key(.char(char))
    }

    // MARK: - Sessions

    private func beginNormalMode() -> Bool {
        var field = AXText.focusedTextField()
        if field == nil, let app = NSWorkspace.shared.frontmostApplication,
           AXText.isChromiumBased(app), !accessibilityEnabledPIDs.contains(app.processIdentifier) {
            accessibilityEnabledPIDs.insert(app.processIdentifier)
            let result = AXText.enableWebAccessibility(pid: app.processIdentifier)
            log.notice("Enabled web accessibility in \(app.bundleIdentifier ?? "?", privacy: .public): \(result, privacy: .public)")
            // The app builds its tree asynchronously; give it a moment (only happens once per app).
            let deadline = Date().addingTimeInterval(0.3)
            while field == nil && Date() < deadline {
                usleep(20_000)
                field = AXText.focusedTextField()
            }
        }
        guard let field else {
            log.notice("Esc: no usable text field — \(AXText.describe(AXText.focusedElement()), privacy: .public)")
            return false
        }
        guard field.pid != ownPID,
              !isExcluded(NSRunningApplication(processIdentifier: field.pid)?.bundleIdentifier),
              let snapshot = readSnapshot(field.element) else {
            return false
        }
        // Make sure we can move the cursor in this field (re-applying the current selection is a no-op).
        let selectionResult = AXText.setSelectedRange(field.element, snapshot.text.utf16Range(of: snapshot.selection))
        guard selectionResult == .success else {
            log.notice("Esc: can't set the selection (AXError \(selectionResult.rawValue, privacy: .public)) — \(AXText.describe(field.element), privacy: .public)")
            return false
        }
        log.notice("Normal mode in \(AXText.describe(field.element), privacy: .public)")

        // Only keep the text typed since `i`/`c`/`o`... (for `.`) if it was typed in this same field.
        if session.map({ !CFEqual($0.field.element, field.element) }) ?? true {
            engine.discardInsertRecording()
        }
        session = Session(
            field: field,
            frame: AXText.visibleFrame(field.element),
            elementFrame: AXText.frame(field.element)
        )
        typesEdits = false
        engine.isMultiline = field.isMultiline
        expectsAppSelectionChange = false

        let update = engine.enterNormalMode(text: snapshot.text, selection: snapshot.selection)
        apply(update, to: field.element, snapshot: snapshot)
        observeFocus(pid: field.pid)
        refreshIndicator()
        return true
    }

    private func endSession(collapseSelection: Bool) {
        resyncWork?.cancel()
        resyncWork = nil
        if collapseSelection, let session, engine.mode == .normal, let blockCursor,
           let current = AXText.selectedRange(session.field.element), NSEqualRanges(current, blockCursor) {
            AXText.setSelectedRange(session.field.element, NSRange(location: blockCursor.location, length: 0))
        }
        session = nil
        blockCursor = nil
        expectsAppSelectionChange = false
        engine.reset()
        refreshIndicator()
    }

    private struct Snapshot {
        let text: VimText
        let selection: Range<Int>
    }

    private func readSnapshot(_ element: AXUIElement) -> Snapshot? {
        guard let value = AXText.string(element, kAXValueAttribute),
              let range = AXText.selectedRange(element) else { return nil }
        let text = VimText(value)
        return Snapshot(text: text, selection: text.range(ofUTF16: range))
    }

    private func process(_ key: VimKey, in session: Session) -> Bool {
        resyncWork?.cancel()
        guard var snapshot = readSnapshot(session.field.element) else {
            endSession(collapseSelection: false)
            return false
        }
        engine.isMultiline = session.field.isMultiline
        if expectsAppSelectionChange {
            expectsAppSelectionChange = false
            let normalized = engine.resync(text: snapshot.text, selection: snapshot.selection, forceNormal: true)
            snapshot = Snapshot(text: snapshot.text, selection: normalized.selection)
        }

        let update = engine.handle(key, text: snapshot.text, selection: snapshot.selection)
        apply(update, to: session.field.element, snapshot: snapshot)

        if let effect = update.effect {
            // u and Ctrl-R use the app's own undo stack, which also covers text typed in insert mode.
            switch effect {
            case .undo(let count):
                for _ in 0..<min(count, 100) { SyntheticKeys.press("z", flags: .maskCommand, fallbackKeyCode: kVK_ANSI_Z) }
            case .redo(let count):
                for _ in 0..<min(count, 100) { SyntheticKeys.press("z", flags: [.maskCommand, .maskShift], fallbackKeyCode: kVK_ANSI_Z) }
            }
            expectsAppSelectionChange = true
            scheduleResync(forceNormal: true, delay: 0.15)
        } else if !update.consumed {
            scheduleResync(forceNormal: false)
        }

        refreshIndicator()
        return update.consumed
    }

    /// A key we don't handle (Cmd shortcuts, Home/End, ...) goes to the app; afterwards, redraw the cursor.
    private func passThrough(in session: Session) {
        resyncWork?.cancel()
        guard let snapshot = readSnapshot(session.field.element) else { return }
        let update = engine.prepareForPassThrough(text: snapshot.text, selection: snapshot.selection)
        apply(update, to: session.field.element, snapshot: snapshot)
        scheduleResync(forceNormal: false)
        refreshIndicator()
    }

    private func scheduleResync(forceNormal: Bool, delay: TimeInterval = 0.1) {
        resyncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.resync(forceNormal: forceNormal)
        }
        resyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func resync(forceNormal: Bool) {
        resyncWork = nil
        guard let current = session, engine.mode != .insert else { return }
        guard let focused = AXText.focusedElement(), let session = matchSession(current, to: focused) else {
            endSession(collapseSelection: false)
            return
        }
        self.session = session
        guard let snapshot = readSnapshot(session.field.element) else { return }
        if forceNormal { expectsAppSelectionChange = false }
        let update = engine.resync(text: snapshot.text, selection: snapshot.selection, forceNormal: forceNormal)
        apply(update, to: session.field.element, snapshot: snapshot)
        refreshIndicator()
    }

    // MARK: - Writing to the field

    private func apply(_ update: VimUpdate, to element: AXUIElement, snapshot: Snapshot) {
        var text = snapshot.text
        var synchronous = true
        if let newText = update.text {
            synchronous = write(from: snapshot.text, to: newText, element: element)
            text = newText
        }

        let range = text.utf16Range(of: update.selection)
        blockCursor = engine.mode == .normal && update.consumed ? range : nil
        if synchronous {
            AXText.setSelectedRange(element, range)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                AXText.setSelectedRange(element, range)
            }
        }
    }

    /// Applies a text change. Returns false when it had to be typed as key events, which the app
    /// processes after we return.
    private func write(from old: VimText, to new: VimText, element: AXUIElement) -> Bool {
        let edit = VimText.minimalEdit(from: old, to: new)
        let range = old.utf16Range(of: edit.range)
        let selectResult = AXText.setSelectedRange(element, range)

        if !typesEdits {
            // Replacing the selection keeps the app's undo history and scroll position intact.
            var replaceResult = AXError.cannotComplete
            if selectResult == .success {
                replaceResult = AXText.setString(element, kAXSelectedTextAttribute, edit.replacement)
                if replaceResult == .success && editLanded(in: element, expected: new.string, old: old.string) {
                    return true
                }
            }
            var valueResult = AXError.cannotComplete
            if replaceResult != .success {
                valueResult = AXText.setString(element, kAXValueAttribute, new.string)
                if valueResult == .success && editLanded(in: element, expected: new.string, old: old.string) {
                    return true
                }
            }
            typesEdits = true
            log.notice("""
                Accessibility edits don't apply here (select \(selectResult.rawValue, privacy: .public), \
                replace \(replaceResult.rawValue, privacy: .public), value \(valueResult.rawValue, privacy: .public)); \
                typing edits instead
                """)
            AXText.setSelectedRange(element, range)
        }

        // Typing replaces the selection, so only type once the range to replace is really selected.
        guard selectResult == .success, selectionSettles(in: element, at: range) else {
            log.notice("Can't select the range to edit (AXError \(selectResult.rawValue, privacy: .public))")
            return true
        }
        if edit.replacement.isEmpty {
            SyntheticKeys.post(keyCode: CGKeyCode(kVK_Delete))
        } else {
            SyntheticKeys.type(edit.replacement)
        }
        return false
    }

    /// Whether an Accessibility edit took effect. Some apps apply edits a moment later, so wait
    /// briefly while the field still shows the old text.
    private func editLanded(in element: AXUIElement, expected: String, old: String) -> Bool {
        let deadline = Date().addingTimeInterval(0.12)
        while true {
            guard let value = AXText.string(element, kAXValueAttribute) else { return true }
            if value == expected || value != old { return true }
            if Date() >= deadline { return false }
            usleep(10_000)
        }
    }

    private func selectionSettles(in element: AXUIElement, at range: NSRange) -> Bool {
        let deadline = Date().addingTimeInterval(0.1)
        while true {
            if let current = AXText.selectedRange(element), NSEqualRanges(current, range) { return true }
            if Date() >= deadline { return false }
            usleep(5_000)
        }
    }

    // MARK: - Focus tracking

    private func observeFocus(pid: pid_t) {
        guard pid != observedPID else { return }
        removeFocusObserver()

        var observer: AXObserver?
        guard AXObserverCreate(pid, vimFocusChangedCallback, &observer) == .success, let observer else { return }
        let app = AXUIElementCreateApplication(pid)
        AXObserverAddNotification(
            observer,
            app,
            kAXFocusedUIElementChangedNotification as CFString,
            Unmanaged.passUnretained(self).toOpaque()
        )
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        focusObserver = observer
        focusObserverApp = app
        observedPID = pid
    }

    private func removeFocusObserver() {
        if let focusObserver, let focusObserverApp {
            AXObserverRemoveNotification(focusObserver, focusObserverApp, kAXFocusedUIElementChangedNotification as CFString)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(focusObserver), .defaultMode)
        }
        focusObserver = nil
        focusObserverApp = nil
        observedPID = 0
    }

    fileprivate func focusDidChange(to element: AXUIElement) {
        guard let current = session else { return }
        if let session = matchSession(current, to: element) {
            self.session = session
        } else {
            endSession(collapseSelection: true)
        }
    }

    // MARK: - Indicator

    private func refreshIndicator() {
        guard let session, engine.mode != .insert else {
            indicator.hide()
            return
        }
        let pending = engine.pendingDescription
        let label = pending.isEmpty ? engine.mode.label : "\(engine.mode.label)  \(pending)"
        indicator.show(label, mode: engine.mode, near: session.frame)
    }
}

private func vimEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<VimModeController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.handleTapEvent(type: type, event: event)
}

private func vimFocusChangedCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let controller = Unmanaged<VimModeController>.fromOpaque(refcon).takeUnretainedValue()
    controller.focusDidChange(to: element)
}
