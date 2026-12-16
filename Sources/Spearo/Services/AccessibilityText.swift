import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The focused text input of some app, as seen through the Accessibility API.
struct FocusedTextField {
    let element: AXUIElement
    let pid: pid_t
    let isMultiline: Bool
}

/// Thin wrappers over the AXUIElement C API for reading and editing text fields in other apps.
enum AXText {
    static let systemWide = AXUIElementCreateSystemWide()

    static func focusedElement() -> AXUIElement? {
        if let element = elementAttribute(systemWide, kAXFocusedUIElementAttribute) {
            return element
        }
        // Some apps only answer when asked through their application element.
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return elementAttribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    static func focusedTextField() -> FocusedTextField? {
        if let element = elementAttribute(systemWide, kAXFocusedUIElementAttribute),
           let field = textField(for: element) {
            return field
        }
        // The system-wide answer can be a container (e.g. a web area); ask the app directly too.
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let element = elementAttribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else {
            return nil
        }
        return textField(for: element)
    }

    static func textField(for element: AXUIElement) -> FocusedTextField? {
        if string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return nil }

        let multiline: Bool
        switch string(element, kAXRoleAttribute) ?? "" {
        case kAXTextAreaRole:
            multiline = true
        case kAXTextFieldRole, kAXComboBoxRole, "AXSearchField":
            multiline = false
        default:
            // Rich text editors in web views can use other roles; accept them when they are editable.
            guard attribute(element, "AXEditableAncestor") != nil else { return nil }
            multiline = true
        }

        // Whether the selection can be set is checked by trying it: some apps (Chrome) report
        // AXSelectedTextRange as read-only but accept changes anyway.
        guard attribute(element, kAXValueAttribute) is String, selectedRange(element) != nil else {
            return nil
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return FocusedTextField(element: element, pid: pid, isMultiline: multiline)
    }

    /// Chromium and Electron apps only build their accessibility tree once asked to.
    /// Chromium-based apps build the accessibility tree for web content only when asked: Electron
    /// apps through `AXManualAccessibility`, Chrome and other browsers through
    /// `AXEnhancedUserInterface` (what VoiceOver sets). Returns a summary for logging.
    static func enableWebAccessibility(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        let manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if manual == .success {
            return "AXManualAccessibility"
        }
        let enhanced = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        return "AXManualAccessibility \(manual.rawValue), AXEnhancedUserInterface \(enhanced.rawValue)"
    }

    /// The visible descendants of a web area (`AXWebArea`) in document order, from a single call to
    /// the search API VoiceOver uses. WebKit and Chromium both implement it and do the traversal and
    /// visibility check in-process, which is far faster than walking the tree attribute by attribute.
    /// Returns nil when the app doesn't support it.
    static func visibleDescendants(of webArea: AXUIElement, limit: Int) -> [AXUIElement]? {
        let criteria: [String: Any] = [
            "AXSearchKey": "AXAnyTypeSearchKey",
            "AXVisibleOnly": true,
            "AXDirection": "AXDirectionNext",
            "AXImmediateDescendantsOnly": false,
            "AXResultsLimit": limit,
        ]
        // Searching a big page can take longer than the global timeout set for the event tap.
        AXUIElementSetMessagingTimeout(webArea, 2)
        var value: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(
            webArea,
            "AXUIElementsForSearchPredicate" as CFString,
            criteria as CFDictionary,
            &value
        )
        guard result == .success else { return nil }
        return value as? [AXUIElement]
    }

    /// Chromium-based apps and Firefox build web content's accessibility tree only once asked to.
    static func needsWebAccessibilityEnabled(_ app: NSRunningApplication) -> Bool {
        isChromiumBased(app) || (app.bundleIdentifier?.hasPrefix("org.mozilla.") ?? false)
    }

    private static var chromiumBundles: [URL: Bool] = [:]

    /// Chrome, Edge, Brave, Electron apps... all ship a "<Name> Framework.framework".
    static func isChromiumBased(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        if let known = chromiumBundles[url] { return known }
        let frameworks = url.appendingPathComponent("Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
        let result = names.contains { $0.hasSuffix(" Framework.framework") }
        chromiumBundles[url] = result
        return result
    }

    /// A one-line summary of an element for diagnostics. Never includes the text itself.
    static func describe(_ element: AXUIElement?) -> String {
        guard let element else { return "no focused element" }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
        let value: String
        switch attribute(element, kAXValueAttribute) {
        case let text as String: value = "string(\(text.utf16.count))"
        case let other?: value = CFCopyTypeIDDescription(CFGetTypeID(other)) as String
        case nil: value = "none"
        }
        let range = selectedRange(element).map { "\($0.location),\($0.length)" } ?? "none"
        return "app=\(app) role=\(string(element, kAXRoleAttribute) ?? "nil") "
            + "subrole=\(string(element, kAXSubroleAttribute) ?? "nil") value=\(value) range=\(range) "
            + "rangeSettable=\(isSettable(element, kAXSelectedTextRangeAttribute)) "
            + "editableAncestor=\(attribute(element, "AXEditableAncestor") != nil)"
    }

    // MARK: - Attributes

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    static func selectedRange(_ element: AXUIElement) -> NSRange? {
        guard let value = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    @discardableResult
    static func setSelectedRange(_ element: AXUIElement, _ range: NSRange) -> AXError {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cfRange) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
    }

    static func setString(_ element: AXUIElement, _ name: String, _ value: String) -> AXError {
        AXUIElementSetAttributeValue(element, name as CFString, value as CFString)
    }

    /// Screen frame in Accessibility coordinates (origin at the top-left of the primary display).
    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let positionValue = attribute(element, kAXPositionAttribute),
              let sizeValue = attribute(element, kAXSizeAttribute),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// The on-screen area of a text field: its scroll view when it scrolls, since the text view
    /// itself can be much taller than what is visible.
    static func visibleFrame(_ element: AXUIElement) -> CGRect? {
        if let parent = elementAttribute(element, kAXParentAttribute),
           string(parent, kAXRoleAttribute) == kAXScrollAreaRole,
           let frame = frame(parent) {
            return frame
        }
        return frame(element)
    }
}

/// Posts mouse events, for clicking click-hint targets.
enum SyntheticMouse {
    enum Button {
        case left, right
    }

    /// Moves the pointer, which also gives the app a chance to update hover state before a click.
    static func move(to point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    /// `point` is in global display coordinates (top-left origin), like Accessibility frames.
    static func click(at point: CGPoint, button: Button, count: Int, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = button == .left
            ? (.leftMouseDown, .leftMouseUp, .left)
            : (.rightMouseDown, .rightMouseUp, .right)
        for clickState in 1...max(1, count) {
            for type in [down, up] {
                guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton) else { continue }
                event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                // Set explicitly: a source tracking the hardware state would add any modifier still held.
                event.flags = flags
                event.post(tap: .cghidEventTap)
            }
        }
    }
}

/// Posts keyboard events that Spearo's own event tap recognizes and lets through.
enum SyntheticKeys {
    static let marker: Int64 = 0x5350_524F

    static func isSynthetic(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    /// Press a shortcut such as Cmd+Z, using whichever key types `character` on the current layout.
    static func press(_ character: Character, flags: CGEventFlags, fallbackKeyCode: Int) {
        let keyCode = keyCode(for: character) ?? CGKeyCode(fallbackKeyCode)
        post(keyCode: keyCode, flags: flags)
    }

    static func post(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            event.post(tap: .cghidEventTap)
        }
    }

    /// Types text as key events (for apps that ignore Accessibility edits). Line breaks are sent as
    /// Shift+Return so chat-style fields insert a newline instead of sending the message.
    static func type(_ text: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { post(keyCode: CGKeyCode(kVK_Return), flags: .maskShift) }
            typeUnicode(String(line))
        }
    }

    private static func typeUnicode(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var start = 0
        while start < units.count {
            var end = min(start + 16, units.count)
            // Don't split a surrogate pair across events.
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            var chunk = Array(units[start..<end])
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                event.setIntegerValueField(.eventSourceUserData, value: marker)
                event.post(tap: .cghidEventTap)
            }
            start = end
        }
    }

    /// The virtual key code that types `character` on the current keyboard layout.
    static func keyCode(for character: Character) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = Unmanaged<CFData>.fromOpaque(layoutData).takeUnretainedValue() as Data
        let target = String(character)
        return data.withUnsafeBytes { buffer -> CGKeyCode? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in 0..<128 {
                var deadKeyState: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout,
                    UInt16(code),
                    UInt16(kUCKeyActionDisplay),
                    0,
                    UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState,
                    chars.count,
                    &length,
                    &chars
                )
                if status == noErr, length > 0, String(utf16CodeUnits: chars, count: length) == target {
                    return CGKeyCode(code)
                }
            }
            return nil
        }
    }
}
