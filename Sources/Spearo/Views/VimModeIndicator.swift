import AppKit

/// A small floating badge ("NORMAL", "VISUAL d2", ...) shown at the corner of the field in vim mode.
final class VimModeIndicator {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private let badge = NSView()

    func show(_ text: String, mode: VimMode, near axFrame: CGRect?) {
        let panel = self.panel ?? makePanel()
        label.stringValue = text
        badge.layer?.backgroundColor = color(for: mode).cgColor

        let size = NSSize(width: ceil(label.intrinsicContentSize.width) + 14, height: 18)
        panel.setFrame(NSRect(origin: origin(for: size, near: axFrame), size: size), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func color(for mode: VimMode) -> NSColor {
        switch mode {
        case .visual, .visualLine: return NSColor.systemOrange
        default: return NSColor.systemBlue
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 60, height: 18),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.translatesAutoresizingMaskIntoConstraints = false

        label.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(badge)
        badge.addSubview(label)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            badge.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            badge.topAnchor.constraint(equalTo: content.topAnchor),
            badge.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            label.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])
        panel.contentView = content
        self.panel = panel
        return panel
    }

    /// Bottom-right corner of the field: just below short fields, inside tall ones.
    private func origin(for size: NSSize, near axFrame: CGRect?) -> NSPoint {
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        guard let axFrame else {
            let visible = NSScreen.main?.visibleFrame ?? .zero
            return NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 12)
        }

        // Accessibility frames have a top-left origin; AppKit's is bottom-left.
        let field = NSRect(
            x: axFrame.minX,
            y: primaryHeight - axFrame.maxY,
            width: axFrame.width,
            height: axFrame.height
        )
        let screen = NSScreen.screens.first { $0.frame.intersects(field) } ?? NSScreen.main
        let visible = screen?.visibleFrame.intersection(field.insetBy(dx: -40, dy: -40)) ?? field

        var origin: NSPoint
        if field.height < 64 {
            origin = NSPoint(x: field.maxX - size.width, y: field.minY - size.height - 3)
            if origin.y < (screen?.visibleFrame.minY ?? 0) {
                origin.y = field.maxY + 3
            }
        } else {
            let onScreen = field.intersection(screen?.visibleFrame ?? field)
            let corner = onScreen.isNull || onScreen.isEmpty ? field : onScreen
            origin = NSPoint(x: corner.maxX - size.width - 6, y: corner.minY + 6)
        }

        if !visible.isEmpty {
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        return origin
    }
}
