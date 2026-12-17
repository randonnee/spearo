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
            view.message = nil
            view.setHints(hints)
            panel.orderFrontRegardless()
        }
    }

    func update(typed: String) {
        for (_, view) in panels {
            view.setTyped(typed)
        }
    }

    /// A short notice on the screen with the pointer, hidden after a moment.
    func showMessage(_ text: String) {
        hideMessageWork?.cancel()
        preparePanels()
        let mouse = NSEvent.mouseLocation
        for (panel, view) in panels {
            view.setHints([])
            view.message = NSMouseInRect(mouse, panel.frame, false) ? text : nil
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
            view.setHints([])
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
    var message: String? { didSet { needsDisplay = true } }
    /// The Accessibility coordinates of this view's top-left corner.
    var axOrigin = CGPoint.zero

    private let labelLayer = FlippedView()
    private var labelViews: [HintLabelView] = []

    // Flipped, so view coordinates are Accessibility coordinates shifted by `axOrigin`.
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        labelLayer.frame = bounds
        labelLayer.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *) {
            // Renders all the labels' glass in one pass instead of one per label.
            let container = NSGlassEffectContainerView(frame: bounds)
            container.autoresizingMask = [.width, .height]
            container.contentView = labelLayer
            addSubview(container)
        } else {
            addSubview(labelLayer)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func setHints(_ hints: [OverlayHint]) {
        labelViews.forEach { $0.removeFromSuperview() }
        labelViews = []
        for hint in hints {
            let target = hint.frame.offsetBy(dx: -axOrigin.x, dy: -axOrigin.y)
            // Each label is shown on the screen holding the middle of its element.
            guard bounds.contains(CGPoint(x: target.midX, y: target.midY)) else { continue }

            let size = HintLabelView.size(for: hint.label)
            var origin = CGPoint(x: target.midX - size.width / 2, y: target.midY - size.height / 2)
            origin.x = min(max(origin.x, bounds.minX + 1), bounds.maxX - size.width - 1)
            origin.y = min(max(origin.y, bounds.minY + 1), bounds.maxY - size.height - 1)
            let view = HintLabelView(label: hint.label, frame: CGRect(origin: origin, size: size).integral)
            labelLayer.addSubview(view)
            labelViews.append(view)
        }
    }

    /// Hides labels that don't start with `typed` and dims the typed part of the rest.
    func setTyped(_ typed: String) {
        for view in labelViews {
            view.isHidden = !view.label.hasPrefix(typed)
            view.typedLength = typed.utf16.count
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if let message {
            drawMessage(message)
        }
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

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One hint label: its letters on a capsule of glass. That's Liquid Glass (`NSGlassEffectView`)
/// on macOS 26 and later, and a translucent blur, the nearest equivalent, before that.
final class HintLabelView: NSView {
    let label: String
    var typedLength = 0 {
        didSet { if typedLength != oldValue { text.typedLength = typedLength } }
    }

    private let text: HintLabelText

    static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 12, weight: .bold)
        return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 12) } ?? base
    }()
    private static let height: CGFloat = 20
    private static let horizontalPadding: CGFloat = 7

    /// Wide enough for the label's letters; a single letter gets a circle.
    static func size(for label: String) -> CGSize {
        let textWidth = (label.uppercased() as NSString).size(withAttributes: [.font: font]).width
        return CGSize(width: max(ceil(textWidth) + 2 * horizontalPadding, height), height: height)
    }

    init(label: String, frame: CGRect) {
        self.label = label
        text = HintLabelText(label: label)
        super.init(frame: frame)
        text.frame = bounds
        text.autoresizingMask = [.width, .height]

        let background: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.cornerRadius = Self.height / 2
            glass.contentView = text
            background = glass
        } else {
            let blur = NSVisualEffectView(frame: bounds)
            blur.material = .popover
            blur.blendingMode = .behindWindow
            // Spearo is never the active app while labels are up, and an inactive blur is flat grey.
            blur.state = .active
            blur.maskImage = Self.capsuleMask
            blur.addSubview(text)
            background = blur
        }
        background.autoresizingMask = [.width, .height]
        addSubview(background)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// A stretchable capsule for `NSVisualEffectView.maskImage`, which (unlike a layer corner
    /// radius) also clips a behind-window blur.
    private static let capsuleMask: NSImage = {
        let radius = height / 2
        let image = NSImage(size: CGSize(width: height, height: height), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }()
}

/// Draws a label's letters, with the typed prefix dimmed. Semantic colours follow the glass's
/// appearance (dark text on light glass, light on dark).
private final class HintLabelText: NSView {
    let label: String
    var typedLength = 0 { didSet { needsDisplay = true } }

    init(label: String) {
        self.label = label
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ dirtyRect: NSRect) {
        let font = HintLabelView.font
        let text = NSMutableAttributedString(
            string: label.uppercased(),
            attributes: [.font: font, .foregroundColor: NSColor.labelColor]
        )
        let typed = min(typedLength, text.length)
        text.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: NSRange(location: 0, length: typed))
        // Centre the capitals, not the line box (which includes descender space). Unflipped, so
        // the draw point is the bottom of the line box, `descender` (negative) below the baseline.
        let width = text.size().width
        let baseline = (bounds.midY - font.capHeight / 2).rounded()
        text.draw(at: CGPoint(x: bounds.midX - width / 2, y: baseline + font.descender))
    }
}
