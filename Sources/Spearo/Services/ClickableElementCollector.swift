import ApplicationServices
import CoreGraphics
import Foundation

/// Something the user can click, found through the Accessibility API.
struct HintTarget {
    let element: AXUIElement
    /// The visible part of the element, in Accessibility coordinates (origin at the top-left of the
    /// primary display, the same space CGEvent mouse positions use).
    let frame: CGRect
    /// What the element was clipped to (its window, scroll area, or web view), to recompute the
    /// visible part if the element moves before the click.
    let clip: CGRect
}

/// Finds the clickable elements in an app's front window(s) and menu bar.
///
/// Every Accessibility call is a synchronous round trip to the target app, so this runs on a
/// background queue and stops at a deadline. Native UI is walked (pruning subtrees outside the visible
/// area); each web view is queried in one call through the search API VoiceOver uses, which both WebKit
/// and Chromium implement, falling back to a walk when that fails. See docs/click-hints.md.
final class ClickableElementCollector {
    typealias Result = (targets: [HintTarget], stats: Stats)

    struct Stats: CustomStringConvertible {
        var visited = 0
        var actionChecks = 0
        var webAreas = 0
        var webSearchFailures = 0
        var webTargets = 0
        var timedOut = false
        var elapsed: TimeInterval = 0

        var description: String {
            "visited \(visited), action checks \(actionChecks), web areas \(webAreas) "
                + "(search failed \(webSearchFailures), \(webTargets) targets), "
                + "\(Int(elapsed * 1000)) ms\(timedOut ? ", timed out" : "")"
        }
    }

    /// Upper bound on web search results; a dense viewport has a few hundred to a couple thousand.
    static let webSearchLimit = 3000

    private let app: AXUIElement
    private let screenBounds: CGRect
    private let started = Date()
    private let deadline: Date
    private var filter = HintTargetFilter()
    private var targets: [HintTarget] = []
    private var labelledElements = Set<AXUIElement>()
    /// Frames of windows already walked; elements of later windows under them are hidden.
    private var occluders: [CGRect] = []
    private(set) var stats = Stats()

    private struct Context {
        var clip: CGRect
        /// Visible area of the enclosing web view or window, for HintTargetFilter's size check.
        var containerArea: CGFloat
        var inWebArea = false
        var inNativeRow = false
    }

    private struct Node {
        let element: AXUIElement
        let role: String
        let subrole: String?
        let frame: CGRect?
        let isEnabled: Bool
    }

    /// - Parameter screenBounds: union of all screens, in Accessibility coordinates.
    static func collect(pid: pid_t, screenBounds: CGRect, budget: TimeInterval) -> Result {
        let collector = ClickableElementCollector(pid: pid, screenBounds: screenBounds, budget: budget)
        collector.run()
        return (collector.targets, collector.stats)
    }

    private init(pid: pid_t, screenBounds: CGRect, budget: TimeInterval) {
        app = AXUIElementCreateApplication(pid)
        self.screenBounds = screenBounds
        deadline = started.addingTimeInterval(budget)
    }

    private var isOutOfTime: Bool {
        if Date() < deadline { return false }
        stats.timedOut = true
        return true
    }

    // MARK: - Roots

    private func run() {
        let menuBarItems = AXText.elementAttribute(app, kAXMenuBarAttribute).map { children(of: $0) } ?? []
        let (windows, focused) = windowsToWalk()
        // Open menus first: they are on top of everything.
        for root in openMenus(menuBarItems: menuBarItems) + windows {
            guard let frame = AXText.frame(root) else { continue }
            let clip = frame.intersection(screenBounds)
            guard HintTargetFilter.isUsable(clip) else { continue }
            let found = targets.count
            walk(root, Context(clip: clip, containerArea: Self.area(clip)), depth: 0)
            // Only windows with something clickable hide what's under them, so an invisible helper
            // window can't blank out the app.
            if targets.count > found { occluders.append(frame) }
        }

        // The menu bar is hidden while the window is full screen, though AX still reports its items.
        let isFullScreen = focused.flatMap { AXText.attribute($0, "AXFullScreen") as? Bool } ?? false
        if !isFullScreen {
            let context = Context(clip: screenBounds, containerArea: Self.area(screenBounds))
            // Only the top-level items: their menus are in the tree even while closed.
            for item in menuBarItems where !isOutOfTime {
                guard let node = fetchNode(item), let frame = node.frame else { continue }
                stats.visited += 1
                let visible = frame.intersection(screenBounds)
                if node.role == kAXMenuBarItemRole, node.isEnabled, !labelledElements.contains(item),
                   filter.acceptControl(visible) {
                    add(node, visible, context)
                }
            }
        }
        stats.elapsed = Date().timeIntervalSince(started)
    }

    /// Menus are in the tree even while closed; an open one belongs to a selected menu bar item, or
    /// (context menus) to the app itself.
    private func openMenus(menuBarItems: [AXUIElement]) -> [AXUIElement] {
        let fromMenuBar = menuBarItems
            .filter { AXText.attribute($0, kAXSelectedAttribute) as? Bool == true }
            .flatMap { children(of: $0) }
        let contextMenus = children(of: app)
        return (fromMenuBar + contextMenus).filter { AXText.string($0, kAXRoleAttribute) == kAXMenuRole }
    }

    /// Floating windows (panels, popovers, dialogs) first, since they sit above the focused window.
    private func windowsToWalk() -> (windows: [AXUIElement], focused: AXUIElement?) {
        let focused = AXText.elementAttribute(app, kAXFocusedWindowAttribute)
            ?? AXText.elementAttribute(app, kAXMainWindowAttribute)
        var windows: [AXUIElement] = []
        if let all = AXText.attribute(app, kAXWindowsAttribute) as? [AXUIElement] {
            for window in all where focused.map({ !CFEqual($0, window) }) ?? true {
                let subrole = AXText.string(window, kAXSubroleAttribute)
                let minimized = AXText.attribute(window, kAXMinimizedAttribute) as? Bool ?? false
                if let subrole, subrole != kAXStandardWindowSubrole, !minimized {
                    windows.append(window)
                }
            }
        }
        if let focused { windows.append(focused) }
        return (windows, focused)
    }

    // MARK: - Walking

    private func walk(_ element: AXUIElement, _ inherited: Context, depth: Int) {
        guard depth < 80, !isOutOfTime, let node = fetchNode(element) else { return }
        stats.visited += 1
        var context = inherited

        var visible = CGRect.null
        if let frame = node.frame, frame.width > 0, frame.height > 0 {
            // Containers in native UI and in web pages (mostly) enclose their children, so a subtree
            // outside the visible area can be skipped.
            guard frame.intersects(context.clip) else { return }
            visible = frame.intersection(context.clip)
        }

        if node.role == "AXWebArea" {
            let clip = visible.isNull ? context.clip : visible
            if searchWebArea(element, clip: clip, nesting: 0) { return }
            context.inWebArea = true
            context.containerArea = Self.area(clip)
        }

        let kind = HintRoles.kind(
            role: node.role, subrole: node.subrole, inWebArea: context.inWebArea, inNativeRow: context.inNativeRow
        )
        guard consider(node, kind: kind, visible: visible, context: context) else { return }
        if kind == .row { context.inNativeRow = true }

        // Scroll areas and web views clip their content.
        if node.role == kAXScrollAreaRole || node.role == "AXWebArea", !visible.isNull {
            context.clip = visible
        }
        for child in children(of: node, inWebArea: context.inWebArea) {
            walk(child, context, depth: depth + 1)
        }
    }

    /// Records the element as a target if it qualifies. Returns whether to look at its children.
    private func consider(_ node: Node, kind: HintElementKind, visible: CGRect, context: Context) -> Bool {
        guard kind != .other, !labelledElements.contains(node.element), !isOccluded(visible) else {
            return kind != .control
        }
        switch kind {
        case .control, .outlineRow, .row:
            if (node.isEnabled || kind == .row), filter.acceptControl(visible) {
                add(node, visible, context)
            }
            return kind != .control
        case .pressable:
            if node.isEnabled, filter.shouldConsiderPressable(visible),
               hasPressAction(node.element),
               filter.acceptPressable(visible, containerArea: context.containerArea) {
                add(node, visible, context)
            }
            return true
        case .other:
            return true
        }
    }

    private func add(_ node: Node, _ visible: CGRect, _ context: Context) {
        labelledElements.insert(node.element)
        targets.append(HintTarget(element: node.element, frame: visible, clip: context.clip))
        if context.inWebArea { stats.webTargets += 1 }
    }

    private func isOccluded(_ frame: CGRect) -> Bool {
        guard !frame.isNull else { return false }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return occluders.contains { $0.contains(center) }
    }

    // MARK: - Web views

    /// Labels a web view's visible elements from one search call. Returns false when the search isn't
    /// available (or finds nothing), so the caller walks the web view instead.
    private func searchWebArea(_ webArea: AXUIElement, clip: CGRect, nesting: Int) -> Bool {
        stats.webAreas += 1
        guard let results = AXText.visibleDescendants(of: webArea, limit: Self.webSearchLimit), !results.isEmpty else {
            stats.webSearchFailures += 1
            return false
        }
        let context = Context(clip: clip, containerArea: Self.area(clip), inWebArea: true)
        // Results come in document order, so parents are seen before their children.
        for element in results {
            guard !isOutOfTime else { break }
            guard let node = fetchNode(element) else { continue }
            stats.visited += 1
            guard let frame = node.frame, frame.width > 0, frame.height > 0, frame.intersects(clip) else { continue }
            let visible = frame.intersection(clip)
            if node.role == "AXWebArea" {
                // An iframe. The same elements can also appear in the outer search, with a different clip.
                if nesting < 3 { _ = searchWebArea(element, clip: visible, nesting: nesting + 1) }
                continue
            }
            let kind = HintRoles.kind(role: node.role, subrole: node.subrole, inWebArea: true, inNativeRow: false)
            _ = consider(node, kind: kind, visible: visible, context: context)
        }
        return true
    }

    // MARK: - Accessibility reads

    private static let nodeAttributes = [
        kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXSubroleAttribute,
    ] as CFArray

    /// Role, subrole, frame, and enabled state in one round trip.
    private func fetchNode(_ element: AXUIElement) -> Node? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.nodeAttributes, [], &values) == .success,
              let values = values as? [AnyObject], values.count == 5,
              let role = values[0] as? String else {
            return nil
        }
        var frame: CGRect?
        var position = CGPoint.zero
        var size = CGSize.zero
        if let positionValue = Self.axValue(values[1], .cgPoint), AXValueGetValue(positionValue, .cgPoint, &position),
           let sizeValue = Self.axValue(values[2], .cgSize), AXValueGetValue(sizeValue, .cgSize, &size) {
            frame = CGRect(origin: position, size: size)
        }
        // Missing attributes come back as AXValues holding an error, not booleans.
        let isEnabled = (values[3] as? Bool) ?? true
        return Node(element: element, role: role, subrole: values[4] as? String, frame: frame, isEnabled: isEnabled)
    }

    /// The AXValue in `object` if it holds `type` (missing attributes hold an error instead).
    private static func axValue(_ object: AnyObject, _ type: AXValueType) -> AXValue? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        return AXValueGetType(value) == type ? value : nil
    }

    private func children(of node: Node, inWebArea: Bool) -> [AXUIElement] {
        // Native tables and outlines can have thousands of rows; only the visible ones matter.
        if !inWebArea, node.role == kAXTableRole || node.role == kAXOutlineRole,
           let rows = AXText.attribute(node.element, kAXVisibleRowsAttribute) as? [AXUIElement] {
            let header = AXText.elementAttribute(node.element, kAXHeaderAttribute)
            return (header.map { [$0] } ?? []) + rows
        }
        if !inWebArea, node.role == kAXListRole,
           let visible = AXText.attribute(node.element, kAXVisibleChildrenAttribute) as? [AXUIElement] {
            return visible
        }
        return children(of: node.element)
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        AXText.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func hasPressAction(_ element: AXUIElement) -> Bool {
        stats.actionChecks += 1
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let actions = names as? [String] else { return false }
        return actions.contains(kAXPressAction)
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }
}
