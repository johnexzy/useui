import AppKit

/// Shared look for UseUI's native panels: the menu bar popover and Live View chrome.
/// Mirrors the website tokens (Ink surfaces, Paper text, Fog secondary text, Mint for live state).
enum UseUIInterface {
    static let surface = NSColor(srgbRed: 18 / 255, green: 30 / 255, blue: 46 / 255, alpha: 1)    // #121E2E
    static let raised = NSColor(srgbRed: 26 / 255, green: 43 / 255, blue: 66 / 255, alpha: 1)     // #1A2B42
    static let line = UseUIBrand.paper.withAlphaComponent(0.08)
    static let fog = NSColor(srgbRed: 147 / 255, green: 163 / 255, blue: 180 / 255, alpha: 1)      // #93A3B4
    static let fogDim = NSColor(srgbRed: 108 / 255, green: 125 / 255, blue: 143 / 255, alpha: 1)   // #6C7D8F

    @MainActor
    static func label(_ text: String, size: CGFloat = 12.5, weight: NSFont.Weight = .regular,
                      color: NSColor = UseUIBrand.paper) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    @MainActor
    static func sectionHeader(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.attributedStringValue = NSAttributedString(string: text.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: fogDim,
            .kern: 0.8,
        ])
        return field
    }

    @MainActor
    static func symbol(_ name: String, size: CGFloat = 11, weight: NSFont.Weight = .medium,
                       color: NSColor = fog) -> NSImageView {
        let view = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        view.contentTintColor = color
        view.setAccessibilityElement(false)
        return view
    }

    @MainActor
    static func separator() -> NSView {
        let view = FilledView(color: line)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return view
    }

    /// Rounded square that holds a source symbol in activity rows.
    @MainActor
    static func iconTile(_ symbolName: String, tint: NSColor = fog) -> NSView {
        let tile = FilledView(color: raised, radius: 6)
        let icon = symbol(symbolName, size: 10.5, color: tint)
        icon.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(icon)
        tile.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 24),
            tile.heightAnchor.constraint(equalToConstant: 24),
            icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
        ])
        return tile
    }

    static func relativeTime(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 5 { return "now" }
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        return "\(seconds / 3600)h"
    }

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// The four outcomes a timeline row can show, mapped from host and runtime wire phases.
enum ActivityStatus: Equatable {
    case running, done, foreground, paused, failed

    init(wire: String) {
        switch wire {
        case "active", "intent": self = .running
        case "foreground": self = .foreground
        case "paused": self = .paused
        case "error": self = .failed
        default: self = .done
        }
    }

    var title: String {
        switch self {
        case .running: "Running"
        case .done: "Done"
        case .foreground: "Foreground"
        case .paused: "Paused"
        case .failed: "Failed"
        }
    }

    var color: NSColor {
        switch self {
        case .running: UseUIBrand.mint
        case .done: UseUIInterface.fog
        case .foreground, .paused: UseUIBrand.amber
        case .failed: UseUIBrand.coral
        }
    }
}

/// Plain view that paints a solid, optionally rounded fill. Draws in `draw(_:)` so offscreen snapshots match.
class FilledView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    var radius: CGFloat

    init(color: NSColor, radius: CGFloat = 0) {
        self.color = color
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// Small rounded status label, for example "Running" in Mint or "Failed" in Coral.
final class StatusTag: NSView {
    private let field = NSTextField(labelWithString: "")
    private var tint: NSColor = UseUIInterface.fog

    init() {
        super.init(frame: .zero)
        field.font = .systemFont(ofSize: 10, weight: .semibold)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            field.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    func set(_ status: ActivityStatus) {
        field.stringValue = status.title
        field.textColor = status.color
        tint = status.color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        tint.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

/// Status dot that pulses while the agent is working (static under Reduce Motion).
final class PulseDot: NSView {
    var color: NSColor = UseUIBrand.mint { didSet { needsDisplay = true; layer?.borderColor = color.cgColor } }
    var pulsing = false { didSet { if pulsing != oldValue { updatePulse() } } }
    private let ring = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 8).isActive = true
        heightAnchor.constraint(equalToConstant: 8).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }

    override func layout() {
        super.layout()
        ring.frame = bounds
        ring.cornerRadius = bounds.width / 2
    }

    private func updatePulse() {
        guard let layer else { return }
        ring.removeAllAnimations()
        ring.removeFromSuperlayer()
        guard pulsing, !UseUIInterface.reduceMotion else { return }
        ring.borderColor = color.cgColor
        ring.borderWidth = 1.5
        ring.frame = bounds
        ring.cornerRadius = bounds.width / 2
        layer.masksToBounds = false
        layer.addSublayer(ring)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1
        scale.toValue = 2.4
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.8
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 1.4
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        group.repeatCount = .infinity
        ring.add(group, forKey: "pulse")
    }
}

/// Compact text button with UseUI fills. Draws itself so it renders the same in popovers and snapshots.
final class UseUIButton: NSButton {
    enum Style { case primary, secondary, quiet, destructive }
    private let style: Style
    var symbolName: String? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    init(title: String, symbol: String? = nil, style: Style, target: AnyObject?, action: Selector) {
        self.style = style
        self.symbolName = symbol
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .default
        setButtonType(.momentaryPushIn)
        if title.isEmpty, let symbol { setAccessibilityLabel(symbol) }
    }

    required init?(coder: NSCoder) { nil }

    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.35 } }

    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    private var titleFont: NSFont { .systemFont(ofSize: 12, weight: style == .primary ? .semibold : .medium) }

    private var titleColor: NSColor {
        switch style {
        case .primary: UseUIBrand.ink
        case .secondary: UseUIBrand.paper
        case .quiet: UseUIInterface.fog
        case .destructive: UseUIBrand.coral
        }
    }

    private var fill: NSColor? {
        switch style {
        case .primary: UseUIBrand.mint
        case .secondary: UseUIInterface.raised
        case .quiet, .destructive: nil
        }
    }

    private var symbolImage: NSImage? {
        guard let symbolName else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        return NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    override var intrinsicContentSize: NSSize {
        let textWidth = title.isEmpty ? 0 : (title as NSString).size(withAttributes: [.font: titleFont]).width
        let iconWidth = symbolImage.map { $0.size.width + (title.isEmpty ? 0 : 6) } ?? 0
        let padding: CGFloat = (style == .quiet || style == .destructive) ? 12 : 22
        return NSSize(width: ceil(textWidth + iconWidth + padding), height: 26)
    }

    override func draw(_ dirtyRect: NSRect) {
        let pressed = isHighlighted
        if let fill {
            (pressed ? fill.blended(withFraction: 0.18, of: .black) ?? fill : fill).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        } else if pressed {
            UseUIInterface.line.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: titleColor]
        let textSize = title.isEmpty ? .zero : (title as NSString).size(withAttributes: attributes)
        let icon = symbolImage
        let iconSize = icon?.size ?? .zero
        let gap: CGFloat = (icon != nil && !title.isEmpty) ? 6 : 0
        var x = (bounds.width - textSize.width - iconSize.width - gap) / 2
        if let icon {
            let tinted = NSImage(size: iconSize, flipped: false) { rect in
                icon.draw(in: rect)
                self.titleColor.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: NSRect(x: x, y: (bounds.height - iconSize.height) / 2, width: iconSize.width, height: iconSize.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += iconSize.width + gap
        }
        if !title.isEmpty {
            (title as NSString).draw(at: NSPoint(x: x, y: (bounds.height - textSize.height) / 2), withAttributes: attributes)
        }
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }
}
