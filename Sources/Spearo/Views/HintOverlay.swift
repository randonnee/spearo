import AppKit

/// A label to draw over a click target. `frame` is the target's visible frame in Accessibility
/// coordinates (top-left origin at the primary display).
struct OverlayHint {
    let label: String
    let frame: CGRect
}

/// Transparent, click-through panels (one per screen) that draw hint labels above every window
/// without activating Spearo, so the labelled app keeps focus.
final class HintOverlay {
    private var panels: [(panel: NSPanel, view: HintOverlayView)] = []
    private var hideMessageWork: DispatchWorkItem?

    func show(_ hints: [OverlayHint]) {
        hideMessageWork?.cancel()
        preparePanels()
        for (panel, view) in panels {
            view.hints = hints
            view.typed = ""
            view.message = nil
            view.needsDisplay = true
            panel.orderFrontRegardless()
        }
    }

    func update(typed: String) {
        for (_, view) in panels {
            view.typed = typed
            view.needsDisplay = true
        }
    }

    /// A short notice on the screen with the pointer, hidden after a moment.
    func showMessage(_ text: String) {
        hideMessageWork?.cancel()
        preparePanels()
        let mouse = NSEvent.mouseLocation
        for (panel, view) in panels {
            view.hints = []
            view.message = NSMouseInRect(mouse, panel.frame, false) ? text : nil
            view.needsDisplay = true
            panel.orderFrontRegardless()
        }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideMessageWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func hide() {
        hideMessageWork?.cancel()
        hideMessageWork = nil
        for (panel, view) in panels {
            panel.orderOut(nil)
            view.hints = []
            view.message = nil
        }
    }

    /// The union of all screens, in Accessibility coordinates.
    static func screenBoundsInAXCoordinates() -> CGRect {
        NSScreen.screens.reduce(CGRect.null) { $0.union(axFrame(of: $1)) }
    }

    /// AppKit frames have a bottom-left origin at the primary display; Accessibility's is top-left.
    private static func axFrame(of screen: NSScreen) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = screen.frame
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    private func preparePanels() {
        let screens = NSScreen.screens
        if panels.count != screens.count {
            panels.forEach { $0.panel.orderOut(nil) }
            panels = screens.map { _ in makePanel() }
        }
        for (screen, entry) in zip(screens, panels) {
            if entry.panel.frame != screen.frame {
                entry.panel.setFrame(screen.frame, display: false)
            }
            entry.view.frame = NSRect(origin: .zero, size: screen.frame.size)
            entry.view.axOrigin = Self.axFrame(of: screen).origin
        }
    }

    private func makePanel() -> (panel: NSPanel, view: HintOverlayView) {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Above menus and other floating UI, which can be labelled too.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let view = HintOverlayView(frame: .zero)
        panel.contentView = view
        return (panel, view)
    }
}

final class HintOverlayView: NSView {
    var hints: [OverlayHint] = []
    var typed = ""
    var message: String?
    /// The Accessibility coordinates of this view's top-left corner.
    var axOrigin = CGPoint.zero

    // Flipped, so view coordinates are Accessibility coordinates shifted by `axOrigin`.
    override var isFlipped: Bool { true }

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .bold)
    private static let fill = NSColor(srgbRed: 1, green: 0.85, blue: 0.3, alpha: 1)
    private static let border = NSColor(srgbRed: 0.6, green: 0.46, blue: 0.06, alpha: 1)
    private static let textColor = NSColor.black
    private static let typedColor = NSColor(srgbRed: 0.45, green: 0.35, blue: 0.05, alpha: 0.6)

    override func draw(_ dirtyRect: NSRect) {
        for hint in hints where hint.label.hasPrefix(typed) {
            drawLabel(hint, in: dirtyRect)
        }
        if let message {
            drawMessage(message)
        }
    }

    private func drawLabel(_ hint: OverlayHint, in dirtyRect: NSRect) {
        let target = hint.frame.offsetBy(dx: -axOrigin.x, dy: -axOrigin.y)
        // Each label is drawn on the screen holding the middle of its element.
        guard bounds.contains(CGPoint(x: target.midX, y: target.midY)) else { return }

        let text = NSMutableAttributedString(
            string: hint.label.uppercased(),
            attributes: [.font: Self.font, .foregroundColor: Self.textColor]
        )
        let typedLength = min(typed.utf16.count, text.length)
        text.addAttribute(.foregroundColor, value: Self.typedColor, range: NSRange(location: 0, length: typedLength))

        let textSize = text.size()
        let size = CGSize(width: ceil(textSize.width) + 8, height: ceil(textSize.height) + 2)
        var origin = CGPoint(x: target.midX - size.width / 2, y: target.midY - size.height / 2)
        origin.x = min(max(origin.x, bounds.minX + 1), bounds.maxX - size.width - 1)
        origin.y = min(max(origin.y, bounds.minY + 1), bounds.maxY - size.height - 1)
        let rect = CGRect(origin: origin, size: size)
        guard rect.intersects(dirtyRect) else { return }

        let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
        Self.fill.setFill()
        path.fill()
        Self.border.setStroke()
        path.lineWidth = 1
        path.stroke()
        text.draw(at: CGPoint(x: rect.minX + 4, y: rect.minY + 1))
    }

    private func drawMessage(_ message: String) {
        let text = NSAttributedString(string: message, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
        let textSize = text.size()
        let size = CGSize(width: ceil(textSize.width) + 28, height: ceil(textSize.height) + 16)
        let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.maxY * 0.75 - size.height / 2, width: size.width, height: size.height)
        NSColor(white: 0.1, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        text.draw(at: CGPoint(x: rect.minX + 14, y: rect.minY + 8))
    }
}
