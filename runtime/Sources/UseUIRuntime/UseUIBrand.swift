import AppKit
import CoreGraphics
import Foundation

/// Single source of truth for UseUI's visual identity (brand/palette.json + brand/app-icon.svg)
/// and pure, testable cursor motion physics.
enum UseUIBrand {
    // Brand palette (Ink #101C2C, Mint #66E9BC, Paper #F2F7F5, Slate #506173)
    static let ink = NSColor(srgbRed: 16.0 / 255.0, green: 28.0 / 255.0, blue: 44.0 / 255.0, alpha: 1)
    static let inkSoft = NSColor(srgbRed: 26.0 / 255.0, green: 42.0 / 255.0, blue: 62.0 / 255.0, alpha: 1)
    static let mint = NSColor(srgbRed: 102.0 / 255.0, green: 233.0 / 255.0, blue: 188.0 / 255.0, alpha: 1)
    static let paper = NSColor(srgbRed: 242.0 / 255.0, green: 247.0 / 255.0, blue: 245.0 / 255.0, alpha: 1)
    static let slate = NSColor(srgbRed: 80.0 / 255.0, green: 97.0 / 255.0, blue: 115.0 / 255.0, alpha: 1)
    static let amber = NSColor(srgbRed: 245.0 / 255.0, green: 166.0 / 255.0, blue: 35.0 / 255.0, alpha: 1)
    static let coral = NSColor(srgbRed: 242.0 / 255.0, green: 95.0 / 255.0, blue: 92.0 / 255.0, alpha: 1)

    /// Six harmonious session accents matching crates/useui-host/src/sessions.rs slot palette.
    static let sessionPalette: [NSColor] = [
        mint, // Slot 0: Mint #66E9BC (cyan in Chrome)
        NSColor(srgbRed: 92.0 / 255.0, green: 200.0 / 255.0, blue: 255.0 / 255.0, alpha: 1),  // Slot 1: Sky #5CC8FF (blue)
        NSColor(srgbRed: 167.0 / 255.0, green: 139.0 / 255.0, blue: 250.0 / 255.0, alpha: 1), // Slot 2: Violet #A78BFA (purple)
        NSColor(srgbRed: 255.0 / 255.0, green: 150.0 / 255.0, blue: 102.0 / 255.0, alpha: 1), // Slot 3: Peach #FF9666 (orange)
        NSColor(srgbRed: 246.0 / 255.0, green: 200.0 / 255.0, blue: 95.0 / 255.0, alpha: 1),  // Slot 4: Gold #F6C85F (yellow)
        NSColor(srgbRed: 244.0 / 255.0, green: 114.0 / 255.0, blue: 182.0 / 255.0, alpha: 1), // Slot 5: Rose #F472B6 (pink)
    ]

    static func sessionAccent(forSlot slot: Int) -> NSColor {
        let idx = ((slot % sessionPalette.count) + sessionPalette.count) % sessionPalette.count
        return sessionPalette[idx]
    }

    /// Brand pointer path anchored with its sharp tip at (0, 0) in AppKit's bottom-up layer space.
    static func pointerPath(scale: CGFloat = 1.0) -> CGPath {
        let s = scale
        let p = CGMutablePath()
        p.move(to: .zero)
        p.addLine(to: CGPoint(x: 2.0 * s, y: -21.5 * s))
        p.addLine(to: CGPoint(x: 7.4 * s, y: -15.8 * s))
        p.addLine(to: CGPoint(x: 11.8 * s, y: -24.0 * s))
        p.addLine(to: CGPoint(x: 15.6 * s, y: -22.0 * s))
        p.addLine(to: CGPoint(x: 11.2 * s, y: -13.8 * s))
        p.addLine(to: CGPoint(x: 19.2 * s, y: -13.6 * s))
        p.closeSubpath()
        return p
    }

    /// Mint I-beam writing caret anchored near the text insertion tip at (0, 0).
    static func caretPath(scale: CGFloat = 1.0) -> CGPath {
        let s = scale
        let p = CGMutablePath()
        p.addRoundedRect(in: CGRect(x: -1.4 * s, y: -9 * s, width: 2.8 * s, height: 18 * s), cornerWidth: 1.4 * s, cornerHeight: 1.4 * s)
        p.addRoundedRect(in: CGRect(x: -4.5 * s, y: 7.4 * s, width: 9 * s, height: 2.2 * s), cornerWidth: 1.1 * s, cornerHeight: 1.1 * s)
        p.addRoundedRect(in: CGRect(x: -4.5 * s, y: -9.6 * s, width: 9 * s, height: 2.2 * s), cornerWidth: 1.1 * s, cornerHeight: 1.1 * s)
        return p
    }

    /// Sleek rounded mouse-wheel body for scrolling mode, centered at (0, 0).
    static func scrollMouseBodyPath(scale: CGFloat = 1.0) -> CGPath {
        let s = scale
        let w: CGFloat = 13.0 * s
        let h: CGFloat = 18.0 * s
        return CGPath(
            roundedRect: CGRect(x: -w / 2.0, y: -h / 2.0, width: w, height: h),
            cornerWidth: w / 2.0,
            cornerHeight: w / 2.0,
            transform: nil
        )
    }

    /// Inner animated scroll wheel pill centered inside `scrollMouseBodyPath`.
    static func scrollWheelPillPath(scale: CGFloat = 1.0) -> CGPath {
        let s = scale
        let w: CGFloat = 2.8 * s
        let h: CGFloat = 5.4 * s
        return CGPath(
            roundedRect: CGRect(x: -w / 2.0, y: -h / 2.0, width: w, height: h),
            cornerWidth: w / 2.0,
            cornerHeight: w / 2.0,
            transform: nil
        )
    }

    /// Directional scroll chevron positioned outside the scroll mouse capsule in AppKit bottom-up space.
    static func scrollChevronPath(direction: ScrollDirection, scale: CGFloat = 1.0) -> CGPath {
        let s = scale
        let p = CGMutablePath()
        switch direction {
        case .up:
            p.move(to: CGPoint(x: -3.6 * s, y: 11.4 * s))
            p.addLine(to: CGPoint(x: 0, y: 14.8 * s))
            p.addLine(to: CGPoint(x: 3.6 * s, y: 11.4 * s))
        case .down:
            p.move(to: CGPoint(x: -3.6 * s, y: -11.4 * s))
            p.addLine(to: CGPoint(x: 0, y: -14.8 * s))
            p.addLine(to: CGPoint(x: 3.6 * s, y: -11.4 * s))
        case .left:
            p.move(to: CGPoint(x: -9.8 * s, y: 3.4 * s))
            p.addLine(to: CGPoint(x: -13.2 * s, y: 0))
            p.addLine(to: CGPoint(x: -9.8 * s, y: -3.4 * s))
        case .right:
            p.move(to: CGPoint(x: 9.8 * s, y: 3.4 * s))
            p.addLine(to: CGPoint(x: 13.2 * s, y: 0))
            p.addLine(to: CGPoint(x: 9.8 * s, y: -3.4 * s))
        }
        return p
    }

    /// Mini directional chevron path for the cursor prompt capsule icon (10x10pt local frame).
    static func miniScrollGlyphPath(direction: ScrollDirection) -> CGPath {
        let p = CGMutablePath()
        switch direction {
        case .up:
            p.move(to: CGPoint(x: 5, y: 1.8))
            p.addLine(to: CGPoint(x: 5, y: 8.4))
            p.move(to: CGPoint(x: 2.3, y: 5.8))
            p.addLine(to: CGPoint(x: 5, y: 8.6))
            p.addLine(to: CGPoint(x: 7.7, y: 5.8))
        case .down:
            p.move(to: CGPoint(x: 5, y: 8.2))
            p.addLine(to: CGPoint(x: 5, y: 1.6))
            p.move(to: CGPoint(x: 2.3, y: 4.2))
            p.addLine(to: CGPoint(x: 5, y: 1.4))
            p.addLine(to: CGPoint(x: 7.7, y: 4.2))
        case .left:
            p.move(to: CGPoint(x: 8.2, y: 5))
            p.addLine(to: CGPoint(x: 1.6, y: 5))
            p.move(to: CGPoint(x: 4.2, y: 2.3))
            p.addLine(to: CGPoint(x: 1.4, y: 5))
            p.addLine(to: CGPoint(x: 4.2, y: 7.7))
        case .right:
            p.move(to: CGPoint(x: 1.8, y: 5))
            p.addLine(to: CGPoint(x: 8.4, y: 5))
            p.move(to: CGPoint(x: 5.8, y: 2.3))
            p.addLine(to: CGPoint(x: 8.6, y: 5))
            p.addLine(to: CGPoint(x: 5.8, y: 7.7))
        }
        return p
    }

    /// Luminous orbital arc around the cursor tip during stationary thinking mode.
    static func thinkingOrbitPath(radius: CGFloat = 13.0) -> CGPath {
        let p = CGMutablePath()
        p.addArc(center: .zero, radius: radius, startAngle: 0.15, endAngle: .pi * 1.12, clockwise: false)
        return p
    }

    /// Four signature open-frame corner brackets (matching brand/app-icon.svg) around `rect`.
    static func cornerBracketsPath(around rect: CGRect, armLength: CGFloat, radius: CGFloat) -> CGPath {
        let arm = min(armLength, min(rect.width, rect.height) * 0.35)
        let r = min(radius, arm * 0.5)
        let p = CGMutablePath()
        let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY

        // Top-left (AppKit maxY is top)
        p.move(to: CGPoint(x: minX, y: maxY - arm))
        p.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX + arm, y: maxY), radius: r)
        p.addLine(to: CGPoint(x: minX + arm, y: maxY))

        // Top-right
        p.move(to: CGPoint(x: maxX - arm, y: maxY))
        p.addArc(tangent1End: CGPoint(x: maxX, y: maxY), tangent2End: CGPoint(x: maxX, y: maxY - arm), radius: r)
        p.addLine(to: CGPoint(x: maxX, y: maxY - arm))

        // Bottom-right
        p.move(to: CGPoint(x: maxX, y: minY + arm))
        p.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: maxX - arm, y: minY), radius: r)
        p.addLine(to: CGPoint(x: maxX - arm, y: minY))

        // Bottom-left
        p.move(to: CGPoint(x: minX + arm, y: minY))
        p.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX, y: minY + arm), radius: r)
        p.addLine(to: CGPoint(x: minX, y: minY + arm))

        return p
    }

    /// Full-colour brand mark (Paper frame, Mint pointer) traced from brand/mark-mint.svg.
    static func markImage(size: CGFloat, frameColor: NSColor = paper, pointerColor: NSColor = mint) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let scale = size / 64
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -18, y: -18)
            let k: CGFloat = 4.418
            let frame = NSBezierPath()
            frame.move(to: CGPoint(x: 20, y: 45))
            frame.line(to: CGPoint(x: 20, y: 32))
            frame.curve(to: CGPoint(x: 28, y: 24), controlPoint1: CGPoint(x: 20, y: 32 - k), controlPoint2: CGPoint(x: 28 - k, y: 24))
            frame.line(to: CGPoint(x: 48, y: 24))
            frame.move(to: CGPoint(x: 80, y: 55))
            frame.line(to: CGPoint(x: 80, y: 68))
            frame.curve(to: CGPoint(x: 72, y: 76), controlPoint1: CGPoint(x: 80, y: 68 + k), controlPoint2: CGPoint(x: 72 + k, y: 76))
            frame.line(to: CGPoint(x: 52, y: 76))
            frame.lineWidth = 6
            frame.lineCapStyle = .round
            frame.lineJoinStyle = .round
            frameColor.setStroke()
            frame.stroke()

            let pointer = NSBezierPath()
            pointer.move(to: CGPoint(x: 38.6, y: 34.6))
            pointer.line(to: CGPoint(x: 72.6, y: 49.4))
            pointer.line(to: CGPoint(x: 58.7, y: 54.6))
            pointer.line(to: CGPoint(x: 50.9, y: 67.6))
            pointer.close()
            pointer.lineWidth = 3.2
            pointer.lineJoinStyle = .round
            pointerColor.setFill()
            pointerColor.setStroke()
            pointer.fill()
            pointer.stroke()
            return true
        }
        image.accessibilityDescription = "UseUI"
        return image
    }

    /// Vector menu-bar icon reproducing UseUI's open-frame + pointer mark.
    static func menuBarIcon(activeAccent: NSColor? = nil) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            let strokeColor: NSColor = activeAccent == nil ? .labelColor : .labelColor
            strokeColor.setStroke()

            // Top-left & bottom-right open frame brackets (matches brand/app-icon.svg)
            let frame = NSBezierPath()
            frame.lineWidth = 1.65
            frame.lineCapStyle = .round
            frame.lineJoinStyle = .round
            // Top-left L
            frame.move(to: CGPoint(x: 2.5, y: 7.5))
            frame.line(to: CGPoint(x: 2.5, y: 4.3))
            frame.curve(to: CGPoint(x: 4.3, y: 2.5), controlPoint1: CGPoint(x: 2.5, y: 3.1), controlPoint2: CGPoint(x: 3.1, y: 2.5))
            frame.line(to: CGPoint(x: 8.5, y: 2.5))
            // Bottom-right L
            frame.move(to: CGPoint(x: 15.5, y: 10.5))
            frame.line(to: CGPoint(x: 15.5, y: 13.7))
            frame.curve(to: CGPoint(x: 13.7, y: 15.5), controlPoint1: CGPoint(x: 15.5, y: 14.9), controlPoint2: CGPoint(x: 14.9, y: 15.5))
            frame.line(to: CGPoint(x: 9.5, y: 15.5))
            frame.stroke()

            // Center pointer
            let pointer = NSBezierPath()
            pointer.move(to: CGPoint(x: 6.2, y: 5.5))
            pointer.line(to: CGPoint(x: 13.6, y: 9.0))
            pointer.line(to: CGPoint(x: 10.4, y: 9.8))
            pointer.line(to: CGPoint(x: 8.7, y: 12.8))
            pointer.close()
            pointer.lineJoinStyle = .round
            (activeAccent ?? strokeColor).setFill()
            pointer.fill()

            // Active status dot in upper-right when an agent is working
            if let accent = activeAccent {
                let dot = NSBezierPath(ovalIn: CGRect(x: 12.8, y: 1.4, width: 4.2, height: 4.2))
                accent.setFill()
                dot.fill()
            }
            return true
        }
        image.isTemplate = (activeAccent == nil)
        return image
    }
}

/// Cardinal scroll direction for dedicated scrolling cursor icons and prompts.
public enum ScrollDirection: String, Sendable, Equatable {
    case up
    case down
    case left
    case right

    init(wireValue: String?) {
        switch wireValue?.lowercased() {
        case "up", "top": self = .up
        case "left": self = .left
        case "right": self = .right
        default: self = .down
        }
    }
}

/// Pure, edge-aware geometry solver for placing the cursor-attached Prompt Capsule
/// in `cursorGroup`-local coordinates (tip at (0, 0), AppKit bottom-up y-axis)
/// so the prompt never clips outside the window or preview viewport.
struct CursorPromptPlacement: Sendable, Equatable {
    let origin: CGPoint
    let flippedLeft: Bool
    let flippedUp: Bool

    static func resolve(
        tipInView: CGPoint,
        capsuleSize: CGSize,
        in bounds: CGRect,
        offsetRight: CGFloat = 18,
        offsetDown: CGFloat = 18,
        padding: CGFloat = 8
    ) -> Self {
        let defaultViewX = tipInView.x + offsetRight
        let flippedLeft = defaultViewX + capsuleSize.width > bounds.maxX - padding
        let rawViewX = flippedLeft
            ? tipInView.x - 10 - capsuleSize.width
            : defaultViewX
        let maxX = max(bounds.minX + padding, bounds.maxX - padding - capsuleSize.width)
        let clampedViewX = min(maxX, max(bounds.minX + padding, rawViewX))

        let defaultViewY = tipInView.y - offsetDown - capsuleSize.height
        let flippedUp = defaultViewY < bounds.minY + padding
        let rawViewY = flippedUp
            ? tipInView.y + 10
            : defaultViewY
        let maxY = max(bounds.minY + padding, bounds.maxY - padding - capsuleSize.height)
        let clampedViewY = min(maxY, max(bounds.minY + padding, rawViewY))

        return Self(
            origin: CGPoint(x: clampedViewX - tipInView.x, y: clampedViewY - tipInView.y),
            flippedLeft: flippedLeft,
            flippedUp: flippedUp
        )
    }
}

/// User-selectable motion profile for UseUI's animated agent cursor.
public enum CursorMotionStyle: String, CaseIterable, Sendable {
    case signatureArc = "signature_arc"
    case snappy = "snappy"
    case reduced = "reduced"

    public var displayName: String {
        switch self {
        case .signatureArc: "Signature Arc"
        case .snappy: "Snappy"
        case .reduced: "Reduced"
        }
    }
}

/// Pure, deterministic motion-physics engine shared across native overlays and tests.
struct CursorTrajectory: Sendable, Equatable {
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
    let duration: TimeInterval
    let maxBankRadians: CGFloat

    /// Fitts's Law adaptive duration + organic cubic Bezier arc between `start` and `end`.
    static func build(from start: CGPoint, to end: CGPoint, style: CursorMotionStyle, reduceMotion: Bool) -> Self {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let distance = hypot(dx, dy)
        if reduceMotion || style == .reduced || distance < 2 {
            return Self(start: start, control1: start, control2: end, end: end, duration: 0, maxBankRadians: 0)
        }

        let baseDuration: TimeInterval
        let arcFactor: CGFloat
        let maxBank: CGFloat
        switch style {
        case .signatureArc:
            baseDuration = min(0.24, max(0.11, 0.085 + 0.036 * log2(1.0 + Double(distance) / 36.0)))
            arcFactor = 0.14
            maxBank = 7.5 * .pi / 180.0
        case .snappy:
            baseDuration = min(0.14, max(0.075, 0.065 + 0.020 * log2(1.0 + Double(distance) / 48.0)))
            arcFactor = 0.07
            maxBank = 4.0 * .pi / 180.0
        case .reduced:
            baseDuration = 0
            arcFactor = 0
            maxBank = 0
        }

        let nx = -dy / distance
        let ny = dx / distance
        let sign: CGFloat = dx >= 0 ? 1 : -1
        let arc = min(52, max(8, distance * arcFactor)) * sign
        let c1 = CGPoint(x: start.x + dx * 0.28 + nx * arc, y: start.y + dy * 0.28 + ny * arc)
        let c2 = CGPoint(x: start.x + dx * 0.72 + nx * arc * 0.65, y: start.y + dy * 0.72 + ny * arc * 0.65)
        return Self(start: start, control1: c1, control2: c2, end: end, duration: baseDuration, maxBankRadians: maxBank)
    }

    func cgPath() -> CGPath {
        let path = CGMutablePath()
        path.move(to: start)
        path.addCurve(to: end, control1: control1, control2: control2)
        return path
    }

    func point(at rawT: CGFloat) -> CGPoint {
        let t = min(1, max(0, rawT))
        let u = 1 - t
        let uu = u * u, tt = t * t
        let x = uu * u * start.x + 3 * uu * t * control1.x + 3 * u * tt * control2.x + tt * t * end.x
        let y = uu * u * start.y + 3 * uu * t * control1.y + 3 * u * tt * control2.y + tt * t * end.y
        return CGPoint(x: x, y: y)
    }

    func bankAngleRadians(at rawT: CGFloat) -> CGFloat {
        guard maxBankRadians > 0 else { return 0 }
        let t = min(1, max(0, rawT))
        let u = 1 - t
        let tx = 3 * u * u * (control1.x - start.x) + 6 * u * t * (control2.x - control1.x) + 3 * t * t * (end.x - control2.x)
        let ty = 3 * u * u * (control1.y - start.y) + 6 * u * t * (control2.y - control1.y) + 3 * t * t * (end.y - control2.y)
        let mag = hypot(tx, ty)
        guard mag > 0.001 else { return 0 }
        let settle = sin(t * .pi)
        return max(-maxBankRadians, min(maxBankRadians, -(tx / mag) * maxBankRadians * settle))
    }
}

/// Session-level visual identity assigned by the Rust host's `SessionLease`.
public struct RuntimeVisualIdentity: Sendable, Equatable {
    public let sessionId: String
    public let slot: Int
    public let label: String

    public init(sessionId: String = "default", slot: Int = 0, label: String = "UseUI") {
        self.sessionId = sessionId
        self.slot = max(0, slot)
        self.label = label.isEmpty ? (slot == 0 ? "UseUI" : "UseUI · \(slot + 1)") : label
    }

    var accentColor: NSColor { UseUIBrand.sessionAccent(forSlot: slot) }
}

/// Pure, deterministic non-overlapping tiling engine for multi-agent and duplicated Live Views.
/// Tiles panels cleanly down the right column first, then wraps leftward into column 2, 3, ...
struct PreviewTileLayout {
    static let margin: CGFloat = 16
    static let gap: CGFloat = 12

    static func topLeftPoint(forTileIndex index: Int, panelSize: CGSize, in visibleFrame: CGRect) -> CGPoint {
        let safeIndex = max(0, index)
        let stepY = panelSize.height + gap
        let stepX = panelSize.width + gap
        let rowsPerColumn = max(1, Int(floor((visibleFrame.height - margin * 2 + gap) / stepY)))
        let col = safeIndex / rowsPerColumn
        let row = safeIndex % rowsPerColumn

        let rawX = visibleFrame.maxX - margin - panelSize.width - CGFloat(col) * stepX
        let rawY = visibleFrame.maxY - margin - CGFloat(row) * stepY
        let clampedX = max(visibleFrame.minX + margin, rawX)
        let clampedY = max(visibleFrame.minY + margin + panelSize.height, rawY)
        return CGPoint(x: clampedX, y: clampedY)
    }

    /// Computes the settled destination frame for Live View's graceful wind-down animation:
    /// contracts symmetrically inward and drifts slightly downward without collapsing below min bounds.
    static func windDownFrame(from frame: CGRect) -> CGRect {
        let insetX = min(14, max(0, (frame.width - 120) / 2))
        let insetY = min(10, max(0, (frame.height - 90) / 2))
        let contracted = frame.insetBy(dx: insetX, dy: insetY)
        return contracted.offsetBy(dx: 0, dy: -10)
    }
}

/// Semantic completion outcome reported by `session(action: "complete")` or process shutdown.
enum SessionCompletionOutcome: String, Sendable, Equatable {
    case completed
    case cancelled
    case failed

    init(wireValue: String?) {
        switch wireValue?.lowercased() {
        case "cancelled": self = .cancelled
        case "failed": self = .failed
        default: self = .completed
        }
    }
}

/// Deterministic timing profile for Live View's graceful session-end closing tick and wind-down.
struct SessionClosingTimings: Sendable, Equatable {
    let ringDuration: TimeInterval
    let tickDelay: TimeInterval
    let tickDuration: TimeInterval
    let pulseDelay: TimeInterval
    let pulseDuration: TimeInterval
    let holdBeforeWindDown: TimeInterval
    let windDownDuration: TimeInterval

    var totalDuration: TimeInterval { holdBeforeWindDown + windDownDuration }

    static func resolve(reduceMotion: Bool) -> Self {
        if reduceMotion {
            return Self(
                ringDuration: 0,
                tickDelay: 0,
                tickDuration: 0,
                pulseDelay: 0,
                pulseDuration: 0,
                holdBeforeWindDown: 0.22,
                windDownDuration: 0.16
            )
        }
        return Self(
            ringDuration: 0.24,
            tickDelay: 0.12,
            tickDuration: 0.26,
            pulseDelay: 0.34,
            pulseDuration: 0.32,
            holdBeforeWindDown: 0.58,
            windDownDuration: 0.28
        )
    }
}
