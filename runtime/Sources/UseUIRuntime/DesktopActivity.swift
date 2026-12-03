import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import UseUIProtocol
import os

struct DesktopActivity: Sendable {
    enum Phase: String {
        case observing = "Inspecting"
        case thinking = "Thinking…"
        case movingToControl = "Moving to control"
        case movingToText = "Moving to text"
        case pressed = "Control pressed"
        case written = "Text updated"
        case writingSent = "Text sent"
        case updated = "Control updated"
        case scrolled = "Scrolled"
        case sent = "Action sent"
        case skipped = "Input skipped"
        case rechecking = "Rechecking target"
        case check = "Check result"

        var badgeLabel: String {
            switch self {
            case .observing: "Inspecting window…"
            case .thinking: "Thinking…"
            case .movingToControl, .movingToText: "Moving"
            case .pressed: "Clicked"
            case .updated: "Updated"
            case .skipped: "Skipped"
            case .rechecking: "Rechecking…"
            case .written, .writingSent, .scrolled, .sent, .check: rawValue
            }
        }

        var showsWriting: Bool { self == .written || self == .writingSent }
        var isApproach: Bool { self == .movingToControl || self == .movingToText }
        var isThinking: Bool { self == .thinking || self == .observing || self == .rechecking }
        var isScrolling: Bool { self == .scrolled }
        var needsReadback: Bool { self == .skipped || self == .check }
    }

    let target: TargetKey
    let bounds: Rect
    let phase: Phase
    let point: CGPoint?
    let controlBounds: Rect?
    let label: String?
    let scrollDirection: ScrollDirection?
    let isForeground: Bool

    init(
        target: TargetKey,
        bounds: Rect,
        phase: Phase,
        point: CGPoint?,
        controlBounds: Rect? = nil,
        label: String? = nil,
        scrollDirection: ScrollDirection? = nil,
        isForeground: Bool = false
    ) {
        self.target = target
        self.bounds = bounds
        self.phase = phase
        self.point = point
        self.controlBounds = controlBounds
        self.label = label
        self.scrollDirection = scrollDirection
        self.isForeground = isForeground
    }

    var pillText: String {
        if let label, !label.isEmpty { return label }
        return phase.badgeLabel
    }

    static func observing(_ observation: Observation) -> Self {
        Self(
            target: observation.target,
            bounds: observation.windowBounds,
            phase: .observing,
            point: nil,
            label: "Inspecting window…"
        )
    }

    static func thinking(
        _ target: TargetKey,
        bounds: Rect,
        point: CGPoint?,
        label: String = "Thinking…",
        isForeground: Bool = false
    ) -> Self {
        Self(
            target: target,
            bounds: bounds,
            phase: .thinking,
            point: point,
            controlBounds: nil,
            label: sanitizeLabel(label) ?? "Thinking…",
            scrollDirection: nil,
            isForeground: isForeground
        )
    }

    func withPhase(_ phase: Phase, label: String? = nil) -> Self {
        Self(
            target: target,
            bounds: bounds,
            phase: phase,
            point: nil,
            controlBounds: nil,
            label: label ?? self.label,
            scrollDirection: nil,
            isForeground: isForeground
        )
    }

    func withLabel(_ label: String) -> Self {
        Self(
            target: target,
            bounds: bounds,
            phase: phase,
            point: point,
            controlBounds: controlBounds,
            label: Self.sanitizeLabel(label) ?? self.label,
            scrollDirection: scrollDirection,
            isForeground: isForeground
        )
    }

    static func naturalClickPrompt(
        label: String?,
        role: String? = nil,
        inModal: Bool = false,
        isCancel: Bool = false
    ) -> String {
        let clean = sanitizeLabel(label)
        let lower = clean?.lowercased() ?? ""
        let isCloseWord =
            lower == "×" || lower == "✕" || lower == "x" ||
            lower == "close" || lower == "dismiss" || lower == "cancel" ||
            lower.hasPrefix("close ") || lower.hasPrefix("dismiss ")
        if isCancel || (inModal && isCloseWord) {
            return "Closing the modal"
        }
        if isCloseWord {
            return lower == "cancel" ? "Cancelling" : "Closing dialog"
        }
        guard let clean else { return "Clicking control" }
        if role == "AXLink" {
            return "Opening \(clean)"
        }
        if role == "AXCheckBox" || role == "AXRadioButton" {
            return "Selecting \(clean)"
        }
        if role == "AXButton" && clean.count <= 22 && !lower.contains("button") {
            return "Clicking the \(clean) button"
        }
        return "Clicking \(clean)"
    }

    static func approaching(
        _ target: Target,
        control: Rect,
        writing: Bool,
        label: String? = nil,
        role: String? = nil,
        inModal: Bool = false,
        isCancel: Bool = false,
        scrollDirection: ScrollDirection? = nil,
        isForeground: Bool = false
    ) -> Self {
        let clean = sanitizeLabel(label)
        let narration: String
        if let scrollDirection {
            narration = clean.map { "Scrolling \($0)" } ?? "Scrolling \(scrollDirection.rawValue)"
        } else if writing {
            narration = clean.map { "Typing in \($0)" } ?? "Moving to text field"
        } else {
            narration = naturalClickPrompt(label: clean, role: role, inModal: inModal, isCancel: isCancel)
        }
        let phase: Phase = scrollDirection != nil ? .scrolled : (writing ? .movingToText : .movingToControl)
        return Self(
            target: target.key,
            bounds: target.bounds,
            phase: phase,
            point: anchor(control: control, window: target.bounds, writing: writing),
            controlBounds: control,
            label: narration,
            scrollDirection: scrollDirection,
            isForeground: isForeground
        )
    }

    static func approaching(
        _ target: Target,
        screenPoint: UseUIProtocol.Point,
        label: String? = nil,
        scrollDirection: ScrollDirection? = nil,
        isForeground: Bool = true
    ) -> Self {
        let phase: Phase = scrollDirection != nil ? .scrolled : .movingToControl
        let fallback = scrollDirection.map { "Scrolling \($0.rawValue)" } ?? (isForeground ? "Clicking" : "Moving to target")
        return Self(
            target: target.key,
            bounds: target.bounds,
            phase: phase,
            point: CGPoint(x: screenPoint.x, y: screenPoint.y),
            controlBounds: nil,
            label: sanitizeLabel(label) ?? fallback,
            scrollDirection: scrollDirection,
            isForeground: isForeground
        )
    }

    static func textRole(_ role: String) -> Bool {
        ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"].contains(role)
    }

    static func scrollDirection(axis: Axis, amount: Int32) -> ScrollDirection {
        switch axis {
        case .vertical: amount < 0 ? .up : .down
        case .horizontal: amount < 0 ? .left : .right
        }
    }

    static func scrollDirection(deltaX: Int32, deltaY: Int32) -> ScrollDirection {
        if abs(deltaY) >= abs(deltaX) {
            return deltaY < 0 ? .up : .down
        }
        return deltaX < 0 ? .left : .right
    }

    private static func sanitizeLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > 44 {
            return String(collapsed.prefix(43)) + "…"
        }
        return collapsed
    }

    private static func anchor(control: Rect, window: Rect, writing: Bool) -> CGPoint? {
        let bounds = cgRect(control).intersection(cgRect(window))
        guard !bounds.isEmpty else { return nil }
        if writing {
            return CGPoint(x: bounds.minX + min(12, bounds.width / 2), y: bounds.minY + min(14, bounds.height / 2))
        }
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private static func lastMutation(_ request: ActRequest, result: ActResult) -> (ActionStep, StepReceipt)? {
        for (step, receipt) in Array(zip(request.steps, result.steps)).reversed() {
            guard step.actionId == receipt.actionId else { return nil }
            if case .waitFor = step.operation { continue }
            if receipt.delivery == .notDispatched && (receipt.reason == nil || receipt.reason == .alreadySatisfied) { continue }
            return (step, receipt)
        }
        return nil
    }

    private static func recoveryPhase(for receipt: StepReceipt) -> Phase? {
        if receipt.delivery == .notDispatched { return .skipped }
        if receipt.delivery == .unknown || receipt.verification == .mismatch ||
            (receipt.verification == .unverified && receipt.reason != nil) { return .check }
        return nil
    }

    static func recoveryPhase(_ request: ActRequest, result: ActResult) -> Phase? {
        guard let (_, receipt) = lastMutation(request, result: result) else { return nil }
        return recoveryPhase(for: receipt)
    }

    static func action(_ request: ActRequest, result: ActResult, observation: Observation) -> Self? {
        guard let (step, receipt) = lastMutation(request, result: result) else { return nil }
        if let recovery = recoveryPhase(for: receipt) {
            return observing(observation).withPhase(recovery, label: recovery.badgeLabel)
        }

        let hasModalSheet = observation.elements.contains { $0.role == "AXSheet" }
        var phase: Phase = .updated
        var elementRef: String?
        var point: CGPoint?
        var controlBounds: Rect?
        var label: String?
        var scrollDir: ScrollDirection?
        var isCancel = false

        func mapScreen(_ input: Point, space: CoordinateSpace) -> CGPoint? {
            let screen: UseUIProtocol.Point?
            switch space {
            case .screenPoints: screen = input
            case .windowPoints:
                screen = .init(x: input.x + observation.windowBounds.x, y: input.y + observation.windowBounds.y)
            case .imagePixels: screen = try? observation.visual?.frame?.imageToScreen.toScreen(input)
            }
            return screen.map { CGPoint(x: $0.x, y: $0.y) }
        }

        switch step.operation {
        case .setValue(let input): elementRef = input.elementRef
        case .typeText(let input): elementRef = input.elementRef; phase = .written
        case .typeKeys(let input): elementRef = input.elementRef; phase = .written
        case .press(let input), .confirm(let input), .showMenu(let input):
            elementRef = input.elementRef; phase = .pressed
        case .cancel(let input):
            elementRef = input.elementRef; phase = .pressed; isCancel = true
        case .invokeMenu(let input):
            phase = .pressed
            if let last = input.path.last { label = "Opening \(last)" }
        case .setWindowFrame, .windowAction, .focusWindow:
            phase = .updated
            label = "Window updated"
        case .key(let input):
            elementRef = input.elementRef
            label = input.key == .escape ? "Closing with Escape" : "Pressing \(input.key.rawValue)"
        case .hotkey(let input):
            elementRef = input.elementRef
            label = "Shortcut \(input.key)"
        case .click(let input):
            phase = .pressed
            point = mapScreen(input.point, space: input.space)
            label = "Clicking"
        case .doubleClick(let input):
            phase = .pressed
            point = mapScreen(input.point, space: input.space)
            label = "Double-clicking"
        case .rightClick(let input):
            phase = .pressed
            point = mapScreen(input.point, space: input.space)
            label = "Right-clicking"
        case .hover(let input):
            phase = .movingToControl
            point = mapScreen(input.point, space: input.space)
            label = "Hovering"
        case .drag(let input):
            phase = .pressed
            point = mapScreen(input.to, space: input.space)
            label = "Dragging"
        case .scrollWheel(let input):
            phase = .scrolled
            point = mapScreen(input.point, space: input.space)
            let dir = scrollDirection(deltaX: input.deltaX, deltaY: input.deltaY)
            scrollDir = dir
            label = "Scrolling \(dir.rawValue)"
        case .scroll(let input):
            elementRef = input.elementRef
            phase = .scrolled
            let dir = scrollDirection(axis: input.axis, amount: input.amount)
            scrollDir = dir
            label = "Scrolling \(dir.rawValue)"
        case .scrollToVisible(let input):
            elementRef = input.elementRef
            phase = .scrolled
            scrollDir = .down
            label = "Scrolling"
        case .waitFor: return nil
        }

        if let elementRef, let element = observation.elements.first(where: { $0.reference == elementRef }) {
            if case .setValue = step.operation, textRole(element.role) { phase = .written }
            controlBounds = element.bounds
            point = anchor(control: element.bounds, window: observation.windowBounds, writing: phase.showsWriting)
            if let clean = sanitizeLabel(element.label) {
                if phase.showsWriting { label = "Updated \(clean)" }
                else if phase == .pressed {
                    label = naturalClickPrompt(label: clean, role: element.role, inModal: hasModalSheet, isCancel: isCancel)
                }
                else if phase == .scrolled {
                    label = scrollDir.map { "Scrolling \($0.rawValue)" } ?? "Scrolling \(clean)"
                }
                else if label == nil { label = "Updated \(clean)" }
            } else if isCancel {
                label = "Closing the modal"
            }
        }

        if receipt.verification == .unverified && phase != .scrolled {
            phase = phase.showsWriting ? .writingSent : .sent
        }
        return Self(
            target: observation.target,
            bounds: observation.windowBounds,
            phase: phase,
            point: point,
            controlBounds: controlBounds,
            label: label,
            scrollDirection: scrollDir,
            isForeground: request.foreground
        )
    }
}

private func cgRect(_ rect: Rect) -> CGRect {
    CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
}

private struct OverlayTargetID: Hashable {
    let pid: UInt32
    let windowId: UInt32

    init(_ key: TargetKey) {
        self.pid = key.pid
        self.windowId = key.windowId
    }
}

@MainActor
final class DesktopActivityOverlay {
    /// Time an action prompt holds before the stationary mouse settles smoothly into Thinking mode.
    private static let stationaryToThinkingDelay: TimeInterval = 0.85
    /// Keep the stationary thinking cursor continuously active across long reasoning turns
    /// until `session(action: "complete")` or target window dismissal.
    private static let thinkingTimeout: TimeInterval = 180.0
    private static let recoveryDisplayDuration: TimeInterval = 2.6
    private static let intentTTL: TimeInterval = 15.0

    private lazy var panel = ActivityPanel()
    private lazy var view = DesktopActivityView(identity: identity)
    private let identity: RuntimeVisualIdentity
    private var activity: DesktopActivity?
    private var lastObservation: DesktopActivity?
    private var recoveryTarget: TargetKey?
    private var lastPointByTarget: [OverlayTargetID: CGPoint] = [:]
    private var intentsByTarget: [OverlayTargetID: (text: String, expiresAt: TimeInterval)] = [:]
    private var timer: Timer?
    private var thinkingAt: TimeInterval = .infinity
    private var expiresAt: TimeInterval = 0
    var onActivity: @MainActor @Sendable (DesktopActivity) -> Void

    var isEnabled: Bool = true {
        didSet {
            if !isEnabled { hide() }
        }
    }

    var motionStyle: CursorMotionStyle = .signatureArc

    nonisolated init(
        identity: RuntimeVisualIdentity = RuntimeVisualIdentity(),
        onActivity: @escaping @MainActor @Sendable (DesktopActivity) -> Void = { _ in }
    ) {
        self.identity = identity
        self.onActivity = onActivity
    }

    nonisolated func submit(_ activity: DesktopActivity) {
        DispatchQueue.main.async { self.present(activity) }
    }

    /// Streams an explicit natural-language intent prompt from the Rust MCP host for `target`
    /// and immediately reflects it on the live cursor.
    nonisolated func recordIntent(_ intent: String, target: TargetKey) {
        let trimmed = intent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        DispatchQueue.main.async {
            let now = ProcessInfo.processInfo.systemUptime
            self.intentsByTarget[OverlayTargetID(target)] = (trimmed, now + Self.intentTTL)
            if let current = self.activity, current.target == target {
                _ = self.show(current.withLabel(trimmed), applyIntent: false)
            } else if let anchor = self.lastObservation, anchor.target == target {
                let pt = self.lastPointByTarget[OverlayTargetID(target)]
                _ = self.show(DesktopActivity.thinking(target, bounds: anchor.bounds, point: pt, label: trimmed), applyIntent: false)
            }
        }
    }

    nonisolated func showRecovery(_ phase: DesktopActivity.Phase, target: TargetKey) {
        DispatchQueue.main.async {
            guard let anchor = self.lastObservation, anchor.target == target else { return }
            self.present(anchor.withPhase(phase, label: phase.badgeLabel))
        }
    }

    nonisolated func beginObservation(_ target: TargetKey) {
        DispatchQueue.main.async {
            guard let anchor = self.lastObservation, anchor.target == target else { return }
            if self.recoveryTarget == target {
                self.show(anchor.withPhase(.rechecking, label: "Rechecking…"))
            } else if self.activity == nil || self.activity?.target != target {
                let pt = self.lastPointByTarget[OverlayTargetID(target)]
                self.show(DesktopActivity.thinking(target, bounds: anchor.bounds, point: pt, label: "Inspecting window…"))
            }
        }
    }

    private func present(_ event: DesktopActivity) {
        if event.phase == .observing {
            lastObservation = event
            if recoveryTarget == event.target {
                recoveryTarget = nil
                if activity?.phase != .rechecking || activity?.target != event.target || activity?.bounds != event.bounds {
                    show(event.withPhase(.rechecking, label: "Rechecking…"))
                }
                return
            }
        } else if event.phase.needsReadback {
            recoveryTarget = event.target
        } else if recoveryTarget == event.target {
            recoveryTarget = nil
        }
        show(event)
    }

    /// Wait on the native worker only. A late main queue or tight action budget can skip the cue.
    nonisolated func approach(_ event: DesktopActivity, context: OperationContext) throws -> Bool {
        guard let point = event.point, cgRect(event.bounds).contains(point),
              try context.nativeTimeoutSeconds(maximum: 0.35) >= 0.30 else { return false }
        let startBy = DispatchTime.now() + .milliseconds(45)
        let endBy = startBy + .milliseconds(270)
        let arrived = DispatchSemaphore(value: 0)
        let presented = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.main.async {
            guard self.isEnabled, DispatchTime.now() < startBy, context.interruption == nil,
                  let motion = self.show(event) else {
                arrived.signal()
                return
            }
            presented.withLock { $0 = true }
            let complete: @MainActor @Sendable () -> Void = {
                arrived.signal()
            }
            if motion > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + motion + 0.015, execute: complete) }
            else { complete() }
        }
        while DispatchTime.now() < endBy {
            try context.check()
            if arrived.wait(timeout: min(.now() + .milliseconds(8), endBy)) == .success { break }
        }
        try context.check()
        return presented.withLock { $0 }
    }

    nonisolated func discardApproach(for target: TargetKey) {
        DispatchQueue.main.async {
            if self.activity?.target == target && self.activity?.phase.isApproach == true { self.hide() }
        }
    }

    nonisolated func dismiss() {
        DispatchQueue.main.async { self.hide() }
    }

    private func activeIntent(for target: TargetKey, now: TimeInterval) -> String? {
        let key = OverlayTargetID(target)
        guard let entry = intentsByTarget[key] else { return nil }
        if now >= entry.expiresAt {
            intentsByTarget.removeValue(forKey: key)
            return nil
        }
        return entry.text
    }

    @discardableResult
    private func show(_ rawEvent: DesktopActivity, applyIntent: Bool = true) -> TimeInterval? {
        let now = ProcessInfo.processInfo.systemUptime
        var event = rawEvent
        if applyIntent && !event.phase.needsReadback && event.phase != .thinking {
            if let intent = activeIntent(for: event.target, now: now) {
                event = event.withLabel(intent)
            }
        }
        onActivity(event)
        guard isEnabled else { hide(); return nil }
        guard isCurrent(event), let primary = NSScreen.screens.first else { hide(); return nil }
        let bounds = cgRect(event.bounds)
        let frame = CGRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY, width: bounds.width, height: bounds.height)
        guard NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else { hide(); return nil }

        let sameTarget = activity?.target == event.target && activity?.bounds == event.bounds
        // Don't let an immediate post-action observe squash a fresh click/scroll cue before it breathes.
        if sameTarget && event.phase == .observing && activity?.phase.isThinking == false &&
            now < thinkingAt - 0.35 {
            return nil
        }

        let targetID = OverlayTargetID(event.target)
        if let screenPt = event.point, bounds.contains(screenPt) {
            lastPointByTarget[targetID] = screenPt
        }

        // Always keep the cursor active on the window so the intent prompt rides directly on the cursor
        // (even for keyboard shortcuts, window operations, observing, waiting, and stationary thinking).
        let effectiveScreenPoint: CGPoint
        if let explicitPt = event.point, bounds.contains(explicitPt) {
            effectiveScreenPoint = explicitPt
        } else if let prior = lastPointByTarget[targetID], bounds.contains(prior) {
            effectiveScreenPoint = prior
        } else {
            effectiveScreenPoint = CGPoint(
                x: bounds.minX + bounds.width * 0.54,
                y: bounds.minY + bounds.height * 0.44
            )
        }

        let point: CGPoint? = CGPoint(x: effectiveScreenPoint.x - bounds.minX, y: bounds.maxY - effectiveScreenPoint.y)
        let localControlRect: CGRect? = event.controlBounds.flatMap { raw in
            let inter = cgRect(raw).intersection(bounds)
            guard !inter.isEmpty else { return nil }
            return CGRect(x: inter.minX - bounds.minX, y: bounds.maxY - inter.maxY,
                          width: inter.width, height: inter.height)
        }
        let workspace = NSWorkspace.shared
        let changed = !sameTarget || activity?.phase != event.phase || activity?.pillText != event.pillText
        activity = event

        if event.phase.needsReadback {
            thinkingAt = .infinity
            expiresAt = now + Self.recoveryDisplayDuration
        } else if event.phase.isApproach {
            thinkingAt = now + Self.stationaryToThinkingDelay + 0.35
            expiresAt = now + Self.thinkingTimeout
        } else if event.phase.isThinking {
            thinkingAt = .infinity
            expiresAt = now + Self.thinkingTimeout
        } else {
            thinkingAt = now + Self.stationaryToThinkingDelay
            expiresAt = now + Self.thinkingTimeout
        }

        panel.setFrame(frame, display: false)
        if panel.contentView !== view { panel.contentView = view }
        let motion = view.update(
            event: event,
            point: point,
            controlRect: localControlRect,
            retainPosition: sameTarget,
            style: motionStyle,
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
            highContrast: workspace.accessibilityDisplayShouldIncreaseContrast
        )
        panel.order(.above, relativeTo: Int(event.target.windowId))
        if changed && workspace.isVoiceOverEnabled {
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: "UseUI. " + event.pillText,
                .priority: NSAccessibilityPriorityLevel.low.rawValue,
            ])
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        return motion
    }

    private func refresh() {
        let now = ProcessInfo.processInfo.systemUptime
        guard let activity, now < expiresAt, isCurrent(activity) else { hide(); return }
        if !activity.phase.isThinking && !activity.phase.isApproach && !activity.phase.needsReadback && now >= thinkingAt {
            let resting = lastPointByTarget[OverlayTargetID(activity.target)]
            let thinkingEvent = DesktopActivity.thinking(
                activity.target,
                bounds: activity.bounds,
                point: resting,
                label: "Thinking…",
                isForeground: false
            )
            // Preserve remaining session thinking window instead of extending forever.
            let remainingExpiry = expiresAt
            _ = show(thinkingEvent, applyIntent: false)
            expiresAt = remainingExpiry
        }
    }

    func hide() {
        guard activity != nil || panel.isVisible else { return }
        activity = nil
        thinkingAt = .infinity
        intentsByTarget.removeAll()
        timer?.invalidate()
        timer = nil
        view.stopAnimation()
        panel.orderOut(nil)
    }

    private func isCurrent(_ event: DesktopActivity) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let window = windows.first(where: {
                  $0[kCGWindowNumber as String] as? UInt32 == event.target.windowId &&
                  $0[kCGWindowOwnerPID as String] as? UInt32 == event.target.pid &&
                  $0[kCGWindowLayer as String] as? Int == 0
              }),
              let bounds = window[kCGWindowBounds as String] as? [String: Double] else { return false }
        return bounds["X"] == event.bounds.x && bounds["Y"] == event.bounds.y &&
               bounds["Width"] == event.bounds.width && bounds["Height"] == event.bounds.height
    }
}

private final class ActivityPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        setAccessibilityElement(false)
    }
}

/// GPU-composited CoreAnimation overlay rendering UseUI's Open Frame, Target Lock-On Brackets,
/// Brand Bezier Cursor with Luminous Glide Wake, Dedicated Scroll Wheel Icon, Stationary Thinking Aura,
/// Dual Concentric Ripples, and Cursor-Attached Dynamic Prompt Capsule.
private final class DesktopActivityView: NSView {
    private static let trailPoolSize = 5

    private let frameInkLayer = CAShapeLayer()
    private let frameAccentLayer = CAShapeLayer()
    private let cornerBracketLayer = CAShapeLayer()
    private let lockFillLayer = CAShapeLayer()
    private let lockBracketLayer = CAShapeLayer()
    private let trailDots: [CAShapeLayer]
    private let ripple1 = CAShapeLayer()
    private let ripple2 = CAShapeLayer()

    // Cursor & tethered Prompt Capsule (all move together on the exact Bezier path)
    private let cursorGroup = CALayer()
    private let cursorMotionGroup = CALayer()
    private let thinkingHaloLayer = CAShapeLayer()
    private let thinkingOrbitLayer = CAShapeLayer()
    private let cursorShape = CAShapeLayer()
    private let cursorRim = CAShapeLayer()
    private let scrollGroup = CALayer()
    private let scrollBodyLayer = CAShapeLayer()
    private let scrollWheelLayer = CAShapeLayer()
    private let scrollChevronLayer = CAShapeLayer()

    // Cursor-attached glassmorphic prompt capsule
    private let cursorPillBackdrop = CALayer()
    private let cursorActionDot = CAShapeLayer()
    private let cursorThinkDots: [CAShapeLayer]
    private let cursorScrollGlyph = CAShapeLayer()
    private let cursorSessionBadge = CATextLayer()
    private let cursorPromptLabel = CATextLayer()

    // Window-edge fallback pill (only displayed when cursor has no screen point)
    private let pillBackdrop = CALayer()
    private let pillDot = CAShapeLayer()
    private let pillBrand = CATextLayer()
    private let pillLabel = CATextLayer()

    private let identity: RuntimeVisualIdentity
    private var lastPoint: CGPoint?

    init(identity: RuntimeVisualIdentity = RuntimeVisualIdentity(), frame frameRect: NSRect = .zero) {
        self.identity = identity
        self.trailDots = (0..<Self.trailPoolSize).map { _ in CAShapeLayer() }
        self.cursorThinkDots = (0..<3).map { _ in CAShapeLayer() }
        super.init(frame: frameRect)
        wantsLayer = true
        guard let root = layer else { return }
        root.masksToBounds = false

        // Open Frame window outline
        frameInkLayer.fillColor = nil
        frameAccentLayer.fillColor = nil
        cornerBracketLayer.fillColor = nil
        cornerBracketLayer.lineCap = .round
        cornerBracketLayer.lineJoin = .round
        cornerBracketLayer.shadowColor = UseUIBrand.ink.cgColor
        cornerBracketLayer.shadowOpacity = 0.55
        cornerBracketLayer.shadowRadius = 4
        cornerBracketLayer.shadowOffset = .zero

        // Target control lock-on spotlight
        lockFillLayer.strokeColor = nil
        lockFillLayer.opacity = 0
        lockBracketLayer.fillColor = nil
        lockBracketLayer.lineCap = .round
        lockBracketLayer.lineJoin = .round
        lockBracketLayer.opacity = 0

        // Glide comet wake dots
        for dot in trailDots {
            dot.bounds = CGRect(x: -3.5, y: -3.5, width: 7, height: 7)
            dot.path = CGPath(ellipseIn: CGRect(x: -3.5, y: -3.5, width: 7, height: 7), transform: nil)
            dot.opacity = 0
            dot.shadowRadius = 4
            dot.shadowOpacity = 0.75
            dot.shadowOffset = .zero
        }

        // Dual click ripple rings
        for ring in [ripple1, ripple2] {
            ring.fillColor = nil
            ring.lineWidth = 2.0
            ring.opacity = 0
            ring.bounds = CGRect(x: -16, y: -16, width: 32, height: 32)
            ring.path = CGPath(ellipseIn: CGRect(x: -10, y: -10, width: 20, height: 20), transform: nil)
        }

        // Cursor root group (tip anchored at (0, 0))
        cursorGroup.anchorPoint = .zero
        cursorGroup.bounds = .zero
        cursorGroup.isHidden = true

        cursorMotionGroup.anchorPoint = .zero
        cursorMotionGroup.bounds = .zero
        cursorMotionGroup.shadowColor = UseUIBrand.ink.cgColor
        cursorMotionGroup.shadowOpacity = 0.44
        cursorMotionGroup.shadowRadius = 5
        cursorMotionGroup.shadowOffset = CGSize(width: 0, height: -2)

        // Radiant thinking halo + luminous rotating orbital arc
        thinkingHaloLayer.bounds = CGRect(x: -18, y: -18, width: 36, height: 36)
        thinkingHaloLayer.path = CGPath(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32), transform: nil)
        thinkingHaloLayer.strokeColor = nil
        thinkingHaloLayer.opacity = 0

        thinkingOrbitLayer.bounds = CGRect(x: -16, y: -16, width: 32, height: 32)
        thinkingOrbitLayer.path = UseUIBrand.thinkingOrbitPath(radius: 13.5)
        thinkingOrbitLayer.fillColor = nil
        thinkingOrbitLayer.lineWidth = 1.8
        thinkingOrbitLayer.lineCap = .round
        thinkingOrbitLayer.opacity = 0

        // Pointer / Caret shape
        cursorShape.lineJoin = .round
        cursorShape.lineCap = .round
        cursorShape.strokeColor = UseUIBrand.ink.cgColor
        cursorRim.fillColor = nil
        cursorRim.strokeColor = UseUIBrand.paper.withAlphaComponent(0.45).cgColor
        cursorRim.lineWidth = 0.8
        cursorRim.lineJoin = .round

        // Dedicated vector scroll mouse + rolling wheel + directional chevron
        scrollGroup.anchorPoint = .zero
        scrollGroup.bounds = .zero
        scrollGroup.isHidden = true
        scrollBodyLayer.path = UseUIBrand.scrollMouseBodyPath(scale: 1.0)
        scrollBodyLayer.fillColor = UseUIBrand.ink.cgColor
        scrollBodyLayer.lineWidth = 2.0
        scrollWheelLayer.path = UseUIBrand.scrollWheelPillPath(scale: 1.0)
        scrollChevronLayer.fillColor = nil
        scrollChevronLayer.lineWidth = 2.0
        scrollChevronLayer.lineCap = .round
        scrollChevronLayer.lineJoin = .round
        scrollGroup.addSublayer(scrollBodyLayer)
        scrollGroup.addSublayer(scrollWheelLayer)
        scrollGroup.addSublayer(scrollChevronLayer)

        cursorMotionGroup.addSublayer(thinkingHaloLayer)
        cursorMotionGroup.addSublayer(thinkingOrbitLayer)
        cursorMotionGroup.addSublayer(cursorShape)
        cursorMotionGroup.addSublayer(cursorRim)
        cursorMotionGroup.addSublayer(scrollGroup)

        // Cursor-attached dynamic Prompt Capsule
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        cursorPillBackdrop.backgroundColor = UseUIBrand.ink.withAlphaComponent(0.92).cgColor
        cursorPillBackdrop.cornerRadius = 12.5
        cursorPillBackdrop.borderWidth = 1.0
        cursorPillBackdrop.shadowColor = UseUIBrand.ink.cgColor
        cursorPillBackdrop.shadowOpacity = 0.38
        cursorPillBackdrop.shadowRadius = 10
        cursorPillBackdrop.shadowOffset = CGSize(width: 0, height: -3)

        cursorActionDot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 6.5, height: 6.5), transform: nil)
        for dot in cursorThinkDots {
            dot.bounds = CGRect(x: -1.75, y: -1.75, width: 3.5, height: 3.5)
            dot.path = CGPath(ellipseIn: CGRect(x: -1.75, y: -1.75, width: 3.5, height: 3.5), transform: nil)
            dot.isHidden = true
        }
        cursorScrollGlyph.fillColor = nil
        cursorScrollGlyph.lineWidth = 1.6
        cursorScrollGlyph.lineCap = .round
        cursorScrollGlyph.lineJoin = .round
        cursorScrollGlyph.isHidden = true

        cursorSessionBadge.contentsScale = scale
        cursorSessionBadge.font = NSFont.systemFont(ofSize: 9.5, weight: .bold)
        cursorSessionBadge.fontSize = 9.5
        cursorSessionBadge.alignmentMode = .center
        cursorSessionBadge.cornerRadius = 6
        cursorSessionBadge.isHidden = true

        cursorPromptLabel.contentsScale = scale
        cursorPromptLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        cursorPromptLabel.fontSize = 11
        cursorPromptLabel.foregroundColor = UseUIBrand.paper.cgColor
        cursorPromptLabel.truncationMode = .end
        cursorPromptLabel.alignmentMode = .left

        cursorPillBackdrop.addSublayer(cursorActionDot)
        for dot in cursorThinkDots { cursorPillBackdrop.addSublayer(dot) }
        cursorPillBackdrop.addSublayer(cursorScrollGlyph)
        cursorPillBackdrop.addSublayer(cursorSessionBadge)
        cursorPillBackdrop.addSublayer(cursorPromptLabel)

        cursorGroup.addSublayer(cursorMotionGroup)
        cursorGroup.addSublayer(cursorPillBackdrop)

        // Window-edge fallback pill (used only when cursor has no coordinate)
        pillBackdrop.backgroundColor = UseUIBrand.ink.withAlphaComponent(0.92).cgColor
        pillBackdrop.cornerRadius = 13
        pillBackdrop.borderWidth = 1
        pillBackdrop.shadowColor = UseUIBrand.ink.cgColor
        pillBackdrop.shadowOpacity = 0.36
        pillBackdrop.shadowRadius = 10
        pillBackdrop.shadowOffset = CGSize(width: 0, height: -3)

        pillDot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 7, height: 7), transform: nil)

        for textLayer in [pillBrand, pillLabel] {
            textLayer.contentsScale = scale
            textLayer.truncationMode = .end
            textLayer.alignmentMode = .left
        }
        pillBrand.string = identity.label
        pillBrand.font = NSFont.systemFont(ofSize: 11, weight: .bold)
        pillBrand.fontSize = 11
        pillLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        pillLabel.fontSize = 11.5
        pillLabel.foregroundColor = UseUIBrand.paper.cgColor

        pillBackdrop.addSublayer(pillDot)
        pillBackdrop.addSublayer(pillBrand)
        pillBackdrop.addSublayer(pillLabel)

        for sub in [frameInkLayer, frameAccentLayer, cornerBracketLayer,
                    lockFillLayer, lockBracketLayer] {
            root.addSublayer(sub)
        }
        for dot in trailDots { root.addSublayer(dot) }
        for sub in [ripple1, ripple2, cursorGroup, pillBackdrop] {
            root.addSublayer(sub)
        }
    }

    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }

    func stopAnimation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorGroup.removeAllAnimations()
        cursorMotionGroup.removeAllAnimations()
        thinkingHaloLayer.removeAllAnimations()
        thinkingOrbitLayer.removeAllAnimations()
        scrollWheelLayer.removeAllAnimations()
        scrollChevronLayer.removeAllAnimations()
        for dot in cursorThinkDots { dot.removeAllAnimations() }
        for dot in trailDots {
            dot.removeAllAnimations()
            dot.opacity = 0
        }
        ripple1.removeAllAnimations()
        ripple2.removeAllAnimations()
        lockBracketLayer.removeAllAnimations()
        lockFillLayer.removeAllAnimations()
        CATransaction.commit()
    }

    private func accentColor(for event: DesktopActivity) -> NSColor {
        if event.phase == .skipped { return UseUIBrand.coral }
        if event.phase == .check || event.isForeground { return UseUIBrand.amber }
        return identity.accentColor
    }

    func update(
        event: DesktopActivity,
        point: CGPoint?,
        controlRect: CGRect?,
        retainPosition: Bool,
        style: CursorMotionStyle,
        reduceMotion: Bool,
        highContrast: Bool
    ) -> TimeInterval {
        let accent = accentColor(for: event)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        pillBrand.contentsScale = scale
        pillLabel.contentsScale = scale
        cursorPromptLabel.contentsScale = scale
        cursorSessionBadge.contentsScale = scale
        let animateMotion = !reduceMotion && style != .reduced

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Open Frame border + signature corner brackets
        let inset = bounds.insetBy(dx: 2.5, dy: 2.5)
        let framePath = CGPath(roundedRect: inset, cornerWidth: 10, cornerHeight: 10, transform: nil)
        frameInkLayer.path = framePath
        frameInkLayer.strokeColor = UseUIBrand.ink.withAlphaComponent(highContrast ? 0.92 : 0.55).cgColor
        frameInkLayer.lineWidth = highContrast ? 4.5 : 3.0

        frameAccentLayer.path = framePath
        frameAccentLayer.strokeColor = accent.withAlphaComponent(highContrast ? 1.0 : 0.78).cgColor
        frameAccentLayer.lineWidth = highContrast ? 2.5 : 1.5

        let bracketInset = bounds.insetBy(dx: 7, dy: 7)
        cornerBracketLayer.path = UseUIBrand.cornerBracketsPath(around: bracketInset, armLength: 18, radius: 5)
        cornerBracketLayer.strokeColor = accent.cgColor
        cornerBracketLayer.lineWidth = highContrast ? 3.2 : 2.4

        // 2. Target control Lock-On spotlight brackets
        if let controlRect, controlRect.width > 2, controlRect.height > 2 {
            let padRect = controlRect.insetBy(dx: -4, dy: -4).intersection(bounds.insetBy(dx: 4, dy: 4))
            lockFillLayer.path = CGPath(roundedRect: padRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            lockFillLayer.fillColor = accent.withAlphaComponent(event.phase.showsWriting ? 0.14 : 0.09).cgColor
            lockFillLayer.opacity = 1

            lockBracketLayer.path = UseUIBrand.cornerBracketsPath(around: padRect, armLength: 12, radius: 4)
            lockBracketLayer.strokeColor = accent.cgColor
            lockBracketLayer.lineWidth = highContrast ? 2.8 : 2.0
            lockBracketLayer.opacity = 1
        } else {
            lockFillLayer.opacity = 0
            lockBracketLayer.opacity = 0
        }

        // 3. Cursor, Scroll Icon, Thinking Aura & Attached Prompt Capsule
        var travel: TimeInterval = 0
        let prevPoint = retainPosition ? lastPoint : nil
        lastPoint = point ?? prevPoint

        if let point {
            pillBackdrop.isHidden = true
            cursorGroup.isHidden = false
            cursorGroup.removeAllAnimations()
            cursorMotionGroup.removeAllAnimations()
            cursorMotionGroup.position = .zero
            thinkingHaloLayer.removeAllAnimations()
            thinkingOrbitLayer.removeAllAnimations()
            scrollWheelLayer.removeAllAnimations()
            scrollChevronLayer.removeAllAnimations()
            for dot in cursorThinkDots { dot.removeAllAnimations() }

            let isScrolling = event.phase.isScrolling
            let isThinking = event.phase.isThinking
            let isCaret = event.phase.showsWriting || event.phase == .movingToText
            let scrollDir = event.scrollDirection ?? .down

            if isScrolling {
                cursorShape.isHidden = true
                cursorRim.isHidden = true
                scrollGroup.isHidden = false
                scrollBodyLayer.strokeColor = accent.cgColor
                scrollWheelLayer.fillColor = accent.cgColor
                scrollChevronLayer.strokeColor = accent.cgColor
                scrollChevronLayer.path = UseUIBrand.scrollChevronPath(direction: scrollDir, scale: 1.0)
                if animateMotion {
                    animateScrollIcon(direction: scrollDir)
                }
            } else {
                scrollGroup.isHidden = true
                cursorShape.isHidden = false
                cursorRim.isHidden = isCaret
                cursorShape.path = isCaret ? UseUIBrand.caretPath(scale: 1.0) : UseUIBrand.pointerPath(scale: 1.0)
                cursorShape.fillColor = accent.cgColor
                cursorShape.lineWidth = highContrast ? 2.4 : 1.8
                cursorRim.path = isCaret ? nil : UseUIBrand.pointerPath(scale: 0.90)
            }

            if isThinking {
                thinkingHaloLayer.fillColor = accent.withAlphaComponent(0.22).cgColor
                thinkingHaloLayer.opacity = 1.0
                thinkingOrbitLayer.strokeColor = accent.withAlphaComponent(0.92).cgColor
                thinkingOrbitLayer.opacity = 1.0
                if animateMotion {
                    animateThinkingAura()
                }
            } else {
                thinkingHaloLayer.opacity = 0
                thinkingOrbitLayer.opacity = 0
            }

            layoutCursorPromptCapsule(
                tipInView: point,
                text: event.pillText,
                phase: event.phase,
                scrollDirection: scrollDir,
                accent: accent,
                highContrast: highContrast,
                animateMotion: animateMotion
            )

            if event.phase.isApproach {
                let start = prevPoint ?? CGPoint(
                    x: max(12, min(bounds.maxX - 12, point.x - 46)),
                    y: max(12, min(bounds.maxY - 12, point.y + 30))
                )
                let traj = CursorTrajectory.build(from: start, to: point, style: style, reduceMotion: reduceMotion)
                travel = traj.duration
                cursorGroup.position = point
                cursorGroup.transform = CATransform3DIdentity

                if traj.duration > 0 {
                    let moveAnim = CAKeyframeAnimation(keyPath: "position")
                    moveAnim.path = traj.cgPath()
                    moveAnim.duration = traj.duration
                    moveAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    moveAnim.fillMode = .backwards
                    cursorGroup.add(moveAnim, forKey: "glide")

                    let bankValues: [CGFloat] = [0.0, 0.25, 0.5, 0.78, 1.0].map { traj.bankAngleRadians(at: $0) }
                    let bankAnim = CAKeyframeAnimation(keyPath: "transform.rotation.z")
                    bankAnim.values = bankValues
                    bankAnim.keyTimes = [0, 0.25, 0.5, 0.78, 1.0]
                    bankAnim.duration = traj.duration
                    cursorGroup.add(bankAnim, forKey: "bank")

                    if animateMotion && hypot(point.x - start.x, point.y - start.y) > 42 {
                        emitGlideWake(trajectory: traj, accent: accent)
                    }
                }
            } else {
                cursorGroup.position = point
                cursorGroup.transform = CATransform3DIdentity
                if (event.phase == .pressed || event.phase == .sent) && animateMotion {
                    animateClickImpact(at: point, accent: accent)
                }
            }
        } else {
            cursorGroup.isHidden = true
            layoutFallbackIntentPill(text: event.pillText, accent: accent, highContrast: highContrast)
        }

        CATransaction.commit()
        return travel
    }

    private func animateThinkingAura() {
        // Gentle weightless vertical breathing levitation
        let floatAnim = CABasicAnimation(keyPath: "position.y")
        floatAnim.fromValue = 0.0
        floatAnim.toValue = 2.6
        floatAnim.duration = 1.3
        floatAnim.autoreverses = true
        floatAnim.repeatCount = .infinity
        floatAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        cursorMotionGroup.add(floatAnim, forKey: "thinkingFloat")

        // Soft radial halo breathing
        let haloScale = CABasicAnimation(keyPath: "transform.scale")
        haloScale.fromValue = 0.86
        haloScale.toValue = 1.24
        let haloAlpha = CABasicAnimation(keyPath: "opacity")
        haloAlpha.fromValue = 0.52
        haloAlpha.toValue = 0.95
        let haloGroup = CAAnimationGroup()
        haloGroup.animations = [haloScale, haloAlpha]
        haloGroup.duration = 1.25
        haloGroup.autoreverses = true
        haloGroup.repeatCount = .infinity
        haloGroup.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        thinkingHaloLayer.add(haloGroup, forKey: "haloBreath")

        // Smooth luminous orbital arc rotation
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0.0
        spin.toValue = -Double.pi * 2.0
        spin.duration = 1.85
        spin.repeatCount = .infinity
        thinkingOrbitLayer.add(spin, forKey: "orbitSpin")
    }

    private func animateScrollIcon(direction: ScrollDirection) {
        let isVertical = direction == .up || direction == .down
        let delta: CGFloat = (direction == .up || direction == .right) ? 2.8 : -2.8
        let keyPath = isVertical ? "position.y" : "position.x"

        let wheel = CAKeyframeAnimation(keyPath: keyPath)
        wheel.values = [-delta * 0.7, delta, -delta * 0.7]
        wheel.keyTimes = [0.0, 0.48, 1.0]
        wheel.duration = 0.72
        wheel.repeatCount = .infinity
        wheel.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        scrollWheelLayer.add(wheel, forKey: "scrollWheel")

        let chevron = CABasicAnimation(keyPath: keyPath)
        chevron.fromValue = 0.0
        chevron.toValue = delta * 0.9
        chevron.duration = 0.36
        chevron.autoreverses = true
        chevron.repeatCount = .infinity
        chevron.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        scrollChevronLayer.add(chevron, forKey: "scrollChev")
    }

    private func emitGlideWake(trajectory: CursorTrajectory, accent: NSColor) {
        let now = CACurrentMediaTime()
        for (i, dot) in trailDots.enumerated() {
            dot.removeAllAnimations()
            let t = CGFloat(i + 1) / CGFloat(Self.trailPoolSize + 1)
            dot.position = trajectory.point(at: t)
            dot.fillColor = accent.cgColor
            dot.shadowColor = accent.cgColor

            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.0, 0.56, 0.0]
            fade.keyTimes = [0.0, 0.25, 1.0]

            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [0.35, 1.0, 0.15]
            scale.keyTimes = [0.0, 0.25, 1.0]

            let group = CAAnimationGroup()
            group.animations = [fade, scale]
            group.duration = 0.28
            group.beginTime = now + trajectory.duration * Double(t) * 0.7
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.fillMode = .backwards
            dot.add(group, forKey: "wake")
        }
    }

    private func animateClickImpact(at point: CGPoint, accent: NSColor) {
        let squish = CAKeyframeAnimation(keyPath: "transform.scale")
        squish.values = [1.0, 0.84, 1.05, 1.0]
        squish.keyTimes = [0.0, 0.30, 0.72, 1.0]
        squish.duration = 0.22
        squish.timingFunction = CAMediaTimingFunction(name: .easeOut)
        cursorMotionGroup.add(squish, forKey: "squish")

        let configs: [(CAShapeLayer, CFTimeInterval, CGFloat, Double)] = [
            (ripple1, 0.0, 2.7, 0.40),
            (ripple2, 0.055, 3.6, 0.48),
        ]
        let now = CACurrentMediaTime()
        for (ring, delay, maxScale, duration) in configs {
            ring.removeAllAnimations()
            ring.position = point
            ring.strokeColor = accent.cgColor

            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = 0.45
            scaleAnim.toValue = maxScale

            let alphaAnim = CABasicAnimation(keyPath: "opacity")
            alphaAnim.fromValue = 0.92
            alphaAnim.toValue = 0.0

            let group = CAAnimationGroup()
            group.animations = [scaleAnim, alphaAnim]
            group.duration = duration
            group.beginTime = now + delay
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            group.fillMode = .backwards
            ring.add(group, forKey: "ripple")
        }
    }

    private func layoutCursorPromptCapsule(
        tipInView: CGPoint,
        text: String,
        phase: DesktopActivity.Phase,
        scrollDirection: ScrollDirection,
        accent: NSColor,
        highContrast: Bool,
        animateMotion: Bool
    ) {
        let promptFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let showSlot = identity.slot > 0
        let slotText = "\(identity.slot + 1)"
        let slotW: CGFloat = showSlot ? 16 : 0
        let slotGap: CGFloat = showSlot ? 5 : 0

        let iconW: CGFloat = phase.isThinking ? 16 : 10
        let maxTextW = max(48, min(210, bounds.width - 70))
        let rawTextW = (text as NSString).size(withAttributes: [.font: promptFont]).width
        let textW = min(maxTextW, rawTextW + 4)

        let capsuleW = 9 + iconW + 6 + slotW + slotGap + textW + 10
        let capsuleH: CGFloat = 25
        guard bounds.width > 90, bounds.height > 44 else {
            cursorPillBackdrop.isHidden = true
            return
        }
        cursorPillBackdrop.isHidden = false

        let placement = CursorPromptPlacement.resolve(
            tipInView: tipInView,
            capsuleSize: CGSize(width: capsuleW, height: capsuleH),
            in: bounds
        )
        cursorPillBackdrop.frame = CGRect(origin: placement.origin, size: CGSize(width: capsuleW, height: capsuleH))
        cursorPillBackdrop.borderColor = accent.withAlphaComponent(
            highContrast ? 0.95 : (phase.isThinking ? 0.68 : 0.46)
        ).cgColor
        cursorPillBackdrop.borderWidth = highContrast ? 2.0 : 1.0

        // State-specific micro-icon on the left of the prompt capsule
        cursorActionDot.isHidden = phase.isThinking || phase.isScrolling
        cursorScrollGlyph.isHidden = !phase.isScrolling
        for dot in cursorThinkDots { dot.isHidden = !phase.isThinking }

        if phase.isThinking {
            let now = CACurrentMediaTime()
            for (i, dot) in cursorThinkDots.enumerated() {
                dot.fillColor = accent.cgColor
                dot.position = CGPoint(x: 11 + CGFloat(i) * 5.5, y: capsuleH / 2.0)
                if animateMotion {
                    let bounce = CAKeyframeAnimation(keyPath: "position.y")
                    let baseY = capsuleH / 2.0
                    bounce.values = [baseY, baseY + 2.6, baseY, baseY]
                    bounce.keyTimes = [0.0, 0.35, 0.72, 1.0]
                    bounce.duration = 1.15
                    bounce.beginTime = now + Double(i) * 0.14
                    bounce.repeatCount = .infinity
                    bounce.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    dot.add(bounce, forKey: "thinkWave")
                }
            }
        } else if phase.isScrolling {
            cursorScrollGlyph.strokeColor = accent.cgColor
            cursorScrollGlyph.path = UseUIBrand.miniScrollGlyphPath(direction: scrollDirection)
            cursorScrollGlyph.frame = CGRect(x: 9, y: (capsuleH - 10) / 2.0, width: 10, height: 10)
        } else {
            cursorActionDot.fillColor = accent.cgColor
            cursorActionDot.frame = CGRect(x: 10, y: (capsuleH - 6.5) / 2.0, width: 6.5, height: 6.5)
        }

        var cursorX = 9 + iconW + 6
        if showSlot {
            cursorSessionBadge.isHidden = false
            cursorSessionBadge.string = slotText
            cursorSessionBadge.foregroundColor = accent.cgColor
            cursorSessionBadge.backgroundColor = accent.withAlphaComponent(0.18).cgColor
            cursorSessionBadge.frame = CGRect(x: cursorX, y: (capsuleH - 13) / 2.0, width: slotW, height: 13)
            cursorX += slotW + slotGap
        } else {
            cursorSessionBadge.isHidden = true
        }

        cursorPromptLabel.string = text
        cursorPromptLabel.frame = CGRect(x: cursorX, y: 5, width: textW, height: 15)
    }

    private func layoutFallbackIntentPill(text: String, accent: NSColor, highContrast: Bool) {
        let brandFont = NSFont.systemFont(ofSize: 11, weight: .bold)
        let labelFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let brandW = (identity.label as NSString).size(withAttributes: [.font: brandFont]).width
        let maxLabelW = max(60, min(280, bounds.width - brandW - 72))
        let rawLabelW = (text as NSString).size(withAttributes: [.font: labelFont]).width
        let labelW = min(maxLabelW, rawLabelW + 4)

        let pillW = 12 + 7 + 7 + brandW + 10 + labelW + 12
        let pillH: CGFloat = 26
        guard pillW + 20 <= bounds.width, bounds.height > 44 else {
            pillBackdrop.isHidden = true
            return
        }
        pillBackdrop.isHidden = false

        let pillX = bounds.width >= 320 ? (bounds.width - pillW) / 2.0 : bounds.maxX - pillW - 14
        let pillY: CGFloat = bounds.height >= 180 ? 14 : bounds.maxY - pillH - 10
        pillBackdrop.frame = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        pillBackdrop.borderColor = accent.withAlphaComponent(highContrast ? 0.95 : 0.42).cgColor
        pillBackdrop.borderWidth = highContrast ? 2.0 : 1.0

        pillDot.fillColor = accent.cgColor
        pillDot.frame = CGRect(x: 11, y: (pillH - 7) / 2.0, width: 7, height: 7)

        pillBrand.foregroundColor = accent.cgColor
        pillBrand.frame = CGRect(x: 24, y: 5, width: brandW + 2, height: 15)

        pillLabel.string = text
        pillLabel.frame = CGRect(x: 24 + brandW + 9, y: 5, width: labelW, height: 15)
    }
}
