import CoreGraphics

/// How an Accessibility element is treated when looking for things to click.
enum HintElementKind: Equatable {
    /// A control: always gets a label; its children are not searched.
    case control
    /// A native table/outline row: gets a label, and buttons inside it get their own.
    case row
    /// Gets a label only if it reports the AXPress action (web elements with click handlers,
    /// SwiftUI tap gestures). Its children are searched too.
    case pressable
    /// Never labelled; its children are searched.
    case other
}

/// Role-based decisions, kept free of the Accessibility API so they can be unit-tested.
enum HintRoles {
    static let controls: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuBarItem",
        "AXMenuItem", "AXLink", "AXDisclosureTriangle", "AXTextField", "AXTextArea", "AXComboBox",
        "AXSlider", "AXIncrementor", "AXColorWell", "AXDockItem", "AXDateField", "AXTimeField",
    ]

    /// Inside a native row only real controls get a label of their own: cells are usually text
    /// fields or static text that clicking the row already covers.
    static let rowControls: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink",
        "AXDisclosureTriangle", "AXSlider", "AXIncrementor",
    ]

    /// Roles that are clickable only when they say so (AXPress).
    static let pressCandidates: Set<String> = [
        "AXGroup", "AXImage", "AXStaticText", "AXCell", "AXRow", "AXHeading", "AXListItem", "AXUnknown",
    ]

    static func kind(role: String, inWebArea: Bool, inNativeRow: Bool) -> HintElementKind {
        if inNativeRow { return rowControls.contains(role) ? .control : .other }
        if controls.contains(role) { return .control }
        // Rows of native tables and outlines are selectable; rows of web tables usually aren't, and
        // the ones that are (data grids with click handlers) report AXPress.
        if role == "AXRow" && !inWebArea { return .row }
        if pressCandidates.contains(role) { return .pressable }
        return .other
    }
}

/// Decides which elements get a label. Feed it candidates in tree order (parents before children),
/// with frames already clipped to what is visible.
struct HintTargetFilter {
    static let minimumSize: CGFloat = 4
    /// A pressable element covering more than this share of its web view or window is a page-level
    /// click handler (React attaches one to its root element), not a button.
    static let maximumPressableShare: CGFloat = 0.4

    private(set) var accepted: [CGRect] = []
    /// Page-level click handlers: no label, but they still hide the AXPress their descendants inherit.
    private var suppressors: [CGRect] = []

    static func isUsable(_ frame: CGRect) -> Bool {
        !frame.isNull && frame.width >= minimumSize && frame.height >= minimumSize
    }

    /// Controls get a label unless one is already at the same spot (a button wrapped in a link, say).
    mutating func acceptControl(_ frame: CGRect) -> Bool {
        guard Self.isUsable(frame), !accepted.contains(where: { Self.nearlyEqual($0, frame) }) else { return false }
        accepted.append(frame)
        return true
    }

    /// Whether a pressable candidate is worth asking for its actions. WebKit reports AXPress on every
    /// descendant of an element with a click handler, so anything inside an element that already has a
    /// label (or inside a page-level handler) is skipped.
    func shouldConsiderPressable(_ frame: CGRect) -> Bool {
        Self.isUsable(frame)
            && !accepted.contains { Self.encloses($0, frame) }
            && !suppressors.contains { Self.encloses($0, frame) }
    }

    /// Call for a pressable candidate that does report AXPress. `containerArea` is the visible area of
    /// its web view (or window, for native elements).
    mutating func acceptPressable(_ frame: CGRect, containerArea: CGFloat) -> Bool {
        guard shouldConsiderPressable(frame) else { return false }
        if containerArea > 0, frame.width * frame.height > containerArea * Self.maximumPressableShare {
            suppressors.append(frame)
            return false
        }
        accepted.append(frame)
        return true
    }

    static func encloses(_ outer: CGRect, _ inner: CGRect) -> Bool {
        outer.insetBy(dx: -1, dy: -1).contains(inner)
    }

    static func nearlyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 3) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.maxX - b.maxX) <= tolerance && abs(a.maxY - b.maxY) <= tolerance
    }
}
