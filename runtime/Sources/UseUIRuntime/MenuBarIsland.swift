import AppKit
import Darwin
import Foundation

/// Reads UseUI's user-private (`0600`) session registry written by `crates/useui-host/src/sessions.rs`
/// and verifies each live PID's executable path ends with `/useui` before exposing it.
public enum UseUISessionRegistry {
    private struct Record: Decodable {
        let pid: UInt32
    }

    public static func activeHostPIDs() -> [pid_t] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.johnoba.useui/sessions.json")
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Record].self, from: data) else {
            return []
        }
        var seen = Set<pid_t>()
        var live: [pid_t] = []
        for record in records {
            let pid = pid_t(record.pid)
            guard pid > 1, !seen.contains(pid), isUseUIHost(pid: pid) else { continue }
            seen.insert(pid)
            live.append(pid)
        }
        return live
    }

    private static func isUseUIHost(pid: pid_t) -> Bool {
        guard Darwin.kill(pid, 0) == 0 else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return false }
        let path = String(decoding: buf.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.hasSuffix("/useui")
    }
}

/// Unified entry shown in the macOS Menu Bar Live Island (covers both Native AX and Chrome Browser runs).
struct ActivityTimelineItem: Sendable {
    let source: String // "browser" | "native"
    let label: String
    let detail: String?
    let status: String // "active" | "done" | "error" | "foreground"
    let timestamp: Date
}

/// Native macOS Menu Bar Live Island (`NSStatusItem` + `NSPopover`).
/// Pulses Mint while UseUI is driving either Chrome or native macOS windows and provides
/// instant controls for Overlay visibility, Cursor Motion style, and Live PiP View.
@MainActor
final class MenuBarIsland: NSObject {
    private let identity: RuntimeVisualIdentity
    private var statusItem: NSStatusItem?
    private lazy var popover = NSPopover()
    private var contentController: MenuBarPopoverController?
    private var items: [ActivityTimelineItem] = []
    private var idleTimer: Timer?
    private var currentActiveLabel: String?
    private var currentAccent: NSColor?

    private let onToggleOverlay: @MainActor @Sendable (Bool) -> Void
    private let onSelectMotion: @MainActor @Sendable (CursorMotionStyle) -> Void
    private let onToggleLiveView: @MainActor @Sendable () -> Void
    private let onDuplicateLiveView: @MainActor @Sendable () -> Void
    private let onHideOverlay: @MainActor @Sendable () -> Void
    private let onQuit: @Sendable () -> Void
    private let onQuitAll: @Sendable () -> Void

    private var overlayEnabled: Bool
    private var motionStyle: CursorMotionStyle = .signatureArc

    nonisolated init(
        identity: RuntimeVisualIdentity = RuntimeVisualIdentity(),
        overlayEnabled: Bool,
        onToggleOverlay: @escaping @MainActor @Sendable (Bool) -> Void,
        onSelectMotion: @escaping @MainActor @Sendable (CursorMotionStyle) -> Void,
        onToggleLiveView: @escaping @MainActor @Sendable () -> Void,
        onDuplicateLiveView: @escaping @MainActor @Sendable () -> Void = {},
        onHideOverlay: @escaping @MainActor @Sendable () -> Void,
        onQuit: @escaping @Sendable () -> Void = {},
        onQuitAll: @escaping @Sendable () -> Void = {}
    ) {
        self.identity = identity
        self.overlayEnabled = overlayEnabled
        self.onToggleOverlay = onToggleOverlay
        self.onSelectMotion = onSelectMotion
        self.onToggleLiveView = onToggleLiveView
        self.onDuplicateLiveView = onDuplicateLiveView
        self.onHideOverlay = onHideOverlay
        self.onQuit = onQuit
        self.onQuitAll = onQuitAll
        super.init()
        DispatchQueue.main.async { self.setupStatusItem() }
    }

    nonisolated func submitHostTelemetry(_ event: HostTelemetryEvent) {
        DispatchQueue.main.async { self.recordHostTelemetry(event) }
    }

    nonisolated func showSessionEnding() {
        DispatchQueue.main.async {
            self.push(ActivityTimelineItem(
                source: "native",
                label: "Session complete",
                detail: self.identity.label,
                status: "done",
                timestamp: Date()
            ), accent: self.identity.accentColor)
        }
    }

    nonisolated func shutdown() {
        DispatchQueue.main.async { self.dismiss() }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = UseUIBrand.menuBarIcon(activeAccent: identity.slot > 0 ? identity.accentColor : nil)
            button.imagePosition = .imageLeading
            if identity.slot > 0 {
                button.title = " \(identity.slot + 1)"
            }
            button.toolTip = "\(identity.label) — Click to inspect · Right-click to quit"
            button.target = self
            button.action = #selector(statusBarClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        let vc = MenuBarPopoverController(
            identity: identity,
            overlayEnabled: overlayEnabled,
            motionStyle: motionStyle,
            onToggleOverlay: { [weak self] enabled in
                guard let self else { return }
                self.overlayEnabled = enabled
                self.onToggleOverlay(enabled)
            },
            onSelectMotion: { [weak self] style in
                guard let self else { return }
                self.motionStyle = style
                self.onSelectMotion(style)
            },
            onToggleLiveView: { [weak self] in
                self?.onToggleLiveView()
            },
            onDuplicateLiveView: { [weak self] in
                self?.onDuplicateLiveView()
            },
            onQuit: { [weak self] in
                guard let self else { return }
                self.popover.performClose(nil)
                self.onQuit()
            },
            onQuitAll: { [weak self] in
                guard let self else { return }
                self.popover.performClose(nil)
                self.onQuitAll()
            }
        )
        contentController = vc
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
    }

    func recordNative(_ activity: DesktopActivity) {
        let status: String
        let accent: NSColor
        if activity.phase == .skipped {
            status = "error"
            accent = UseUIBrand.coral
        } else if activity.isForeground || activity.phase == .check {
            status = "foreground"
            accent = UseUIBrand.amber
        } else {
            status = activity.phase.isApproach || activity.phase == .observing ? "active" : "done"
            accent = identity.accentColor
        }
        let appName = NSRunningApplication(processIdentifier: pid_t(activity.target.pid))?.localizedName
        push(ActivityTimelineItem(
            source: "native",
            label: activity.pillText,
            detail: appName,
            status: status,
            timestamp: Date()
        ), accent: accent)
    }

    func recordHostTelemetry(_ event: HostTelemetryEvent) {
        if let dedicated = event.dedicatedWindow {
            contentController?.syncDedicatedWindow(dedicated)
        }
        let status: String
        let accent: NSColor
        if event.source == "session" {
            if event.phase == "start" {
                status = "active"
                accent = identity.accentColor
            } else {
                switch SessionCompletionOutcome(wireValue: event.detail) {
                case .failed:
                    status = "error"
                    accent = UseUIBrand.coral
                case .cancelled:
                    status = "foreground"
                    accent = UseUIBrand.amber
                case .completed:
                    status = "done"
                    accent = identity.accentColor
                }
            }
        } else {
            status = event.phase
            switch event.phase {
            case "error": accent = UseUIBrand.coral
            case "foreground", "paused": accent = UseUIBrand.amber
            default: accent = identity.accentColor
            }
        }
        push(ActivityTimelineItem(
            source: event.source,
            label: event.label,
            detail: event.source == "session" ? identity.label : event.detail,
            status: status,
            timestamp: Date()
        ), accent: accent)
    }

    private func push(_ item: ActivityTimelineItem, accent: NSColor) {
        // Deduplicate consecutive identical active/done updates cleanly.
        if let first = items.first, first.label == item.label && first.source == item.source {
            items[0] = item
        } else {
            items.insert(item, at: 0)
            if items.count > 12 { items.removeLast(items.count - 12) }
        }
        currentActiveLabel = item.status == "active" ? item.label : nil
        currentAccent = accent
        updateButton(active: true, accent: accent)
        contentController?.refresh(items: items, activeLabel: currentActiveLabel ?? item.label, accent: accent)

        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentActiveLabel = nil
                self.currentAccent = nil
                self.updateButton(active: false, accent: nil)
                self.contentController?.refresh(items: self.items, activeLabel: nil, accent: nil)
            }
        }
    }

    private func updateButton(active: Bool, accent: NSColor?) {
        guard let button = statusItem?.button else { return }
        let badge = active ? (accent ?? identity.accentColor) : (identity.slot > 0 ? identity.accentColor : nil)
        button.image = UseUIBrand.menuBarIcon(activeAccent: badge)
    }

    @objc private func statusBarClicked(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }
        let event = NSApp.currentEvent
        let isContextClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) == true)
        if isContextClick {
            if popover.isShown { popover.performClose(sender) }
            showContextMenu(relativeTo: button)
            return
        }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            let activeCount = max(1, UseUISessionRegistry.activeHostPIDs().count)
            contentController?.refreshSessionCount(activeCount)
            contentController?.refresh(items: items, activeLabel: currentActiveLabel, accent: currentAccent)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func showContextMenu(relativeTo button: NSStatusBarButton) {
        let menu = NSMenu()
        let liveItem = NSMenuItem(title: "Show or Hide Live View", action: #selector(menuToggleLiveView), keyEquivalent: "")
        liveItem.target = self
        menu.addItem(liveItem)

        let dupItem = NSMenuItem(title: "Open Another Live View", action: #selector(menuDuplicateLiveView), keyEquivalent: "")
        dupItem.target = self
        menu.addItem(dupItem)

        let hideItem = NSMenuItem(title: "Hide Agent Pointer Now", action: #selector(menuHideOverlay), keyEquivalent: "")
        hideItem.target = self
        menu.addItem(hideItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit \(identity.label)", action: #selector(menuQuitSelf), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        let activeCount = UseUISessionRegistry.activeHostPIDs().count
        if activeCount > 1 {
            let quitAllItem = NSMenuItem(
                title: "Quit All UseUI Sessions (\(activeCount))",
                action: #selector(menuQuitAll),
                keyEquivalent: ""
            )
            quitAllItem.target = self
            menu.addItem(quitAllItem)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func menuToggleLiveView() {
        onToggleLiveView()
    }

    @objc private func menuDuplicateLiveView() {
        onDuplicateLiveView()
    }

    @objc private func menuHideOverlay() {
        onHideOverlay()
    }

    @objc private func menuQuitSelf() {
        onQuit()
    }

    @objc private func menuQuitAll() {
        onQuitAll()
    }

    func dismiss() {
        idleTimer?.invalidate()
        idleTimer = nil
        popover.performClose(nil)
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }
}

@MainActor
final class MenuBarPopoverController: NSViewController {
    private static let width: CGFloat = 320
    private let identity: RuntimeVisualIdentity

    private let stateDot = PulseDot()
    private let stateLabel = UseUIInterface.label("Ready", size: 11, weight: .semibold, color: UseUIInterface.fog)
    private let sessionLine = UseUIInterface.label("", size: 11.5, color: UseUIInterface.fog)
    private let nowTitle = UseUIInterface.label("Ready", size: 15, weight: .semibold)
    private let nowDetail = UseUIInterface.label("", size: 12, color: UseUIInterface.fog)
    private let recentStack = NSStackView()

    private let overlaySwitch = NSSwitch()
    private let dedicatedWindowSwitch = NSSwitch()
    private let motionControl = NSSegmentedControl(labels: ["Arc", "Snappy", "Reduced"], trackingMode: .selectOne, target: nil, action: nil)
    private lazy var liveViewButton = UseUIButton(title: "Live View", symbol: "play.rectangle.fill", style: .primary, target: self, action: #selector(liveViewClicked))
    private lazy var duplicateButton = UseUIButton(title: "", symbol: "plus.rectangle.on.rectangle", style: .secondary, target: self, action: #selector(duplicateViewClicked))
    private lazy var quitButton = UseUIButton(title: "Quit", style: .destructive, target: self, action: #selector(quitClicked))
    private lazy var quitAllButton = UseUIButton(title: "Quit all", style: .quiet, target: self, action: #selector(quitAllClicked))
    private var sessionCount = 1

    private let onToggleOverlay: @MainActor (Bool) -> Void
    private let onSelectMotion: @MainActor (CursorMotionStyle) -> Void
    private let onToggleLiveView: @MainActor () -> Void
    private let onDuplicateLiveView: @MainActor () -> Void
    private let onQuit: @MainActor () -> Void
    private let onQuitAll: @MainActor () -> Void

    init(
        identity: RuntimeVisualIdentity,
        overlayEnabled: Bool,
        motionStyle: CursorMotionStyle,
        onToggleOverlay: @escaping @MainActor (Bool) -> Void,
        onSelectMotion: @escaping @MainActor (CursorMotionStyle) -> Void,
        onToggleLiveView: @escaping @MainActor () -> Void,
        onDuplicateLiveView: @escaping @MainActor () -> Void,
        onQuit: @escaping @MainActor () -> Void,
        onQuitAll: @escaping @MainActor () -> Void
    ) {
        self.identity = identity
        self.onToggleOverlay = onToggleOverlay
        self.onSelectMotion = onSelectMotion
        self.onToggleLiveView = onToggleLiveView
        self.onDuplicateLiveView = onDuplicateLiveView
        self.onQuit = onQuit
        self.onQuitAll = onQuitAll
        super.init(nibName: nil, bundle: nil)
        overlaySwitch.state = overlayEnabled ? .on : .off
        motionControl.selectedSegment = Self.index(for: motionStyle)
    }

    required init?(coder: NSCoder) { nil }

    private static func index(for style: CursorMotionStyle) -> Int {
        switch style {
        case .signatureArc: 0
        case .snappy: 1
        case .reduced: 2
        }
    }

    override func loadView() {
        let root = FilledView(color: UseUIInterface.surface)
        root.translatesAutoresizingMaskIntoConstraints = false
        root.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        view = root

        let content = NSStackView(views: [header(), UseUIInterface.separator(), nowSection(),
                                          UseUIInterface.separator(), recentSection(),
                                          UseUIInterface.separator(), settingsSection(),
                                          UseUIInterface.separator(), footer()])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 0
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        for view in content.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        refresh(items: [], activeLabel: nil, accent: nil)
    }

    // MARK: Sections

    private func padded(_ inner: NSView, top: CGFloat = 12, bottom: CGFloat = 12) -> NSView {
        let box = NSView()
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: top),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -bottom),
        ])
        return box
    }

    private func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    private func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    private func header() -> NSView {
        let mark = NSImageView(image: UseUIBrand.markImage(size: 20))
        mark.setAccessibilityElement(false)
        let name = UseUIInterface.label("UseUI", size: 13.5, weight: .semibold)
        let titles = NSStackView(views: [name, sessionLine])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        let state = row([stateDot, stateLabel], spacing: 6)
        let line = row([mark, titles, spacer(), state], spacing: 10)
        return padded(line, top: 14, bottom: 12)
    }

    private func nowSection() -> NSView {
        let stack = NSStackView(views: [UseUIInterface.sectionHeader("Now"), nowTitle, nowDetail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setCustomSpacing(7, after: stack.arrangedSubviews[0])
        nowTitle.setAccessibilityRole(.staticText)
        return padded(stack)
    }

    private func recentSection() -> NSView {
        recentStack.orientation = .vertical
        recentStack.alignment = .leading
        recentStack.spacing = 2
        let stack = NSStackView(views: [UseUIInterface.sectionHeader("Recent"), recentStack])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        recentStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return padded(stack, top: 12, bottom: 10)
    }

    private func settingsSection() -> NSView {
        for control in [overlaySwitch, dedicatedWindowSwitch] {
            control.controlSize = .mini
            control.target = self
        }
        overlaySwitch.action = #selector(overlaySwitched)
        overlaySwitch.setAccessibilityLabel("Show agent pointer")
        dedicatedWindowSwitch.action = #selector(dedicatedWindowSwitched)
        dedicatedWindowSwitch.setAccessibilityLabel("Open agent tabs in their own window")
        motionControl.controlSize = .small
        motionControl.target = self
        motionControl.action = #selector(motionChanged)
        motionControl.setAccessibilityLabel("Pointer motion")

        func setting(_ symbol: String, _ title: String, _ control: NSView) -> NSView {
            let icon = UseUIInterface.symbol(symbol, size: 11.5)
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            return row([icon, UseUIInterface.label(title, size: 12.5), spacer(), control], spacing: 8)
        }
        let stack = NSStackView(views: [
            setting("cursorarrow.rays", "Show agent pointer", overlaySwitch),
            setting("macwindow.on.rectangle", "Agent tabs in their own window", dedicatedWindowSwitch),
            setting("point.topleft.down.curvedto.point.bottomright.up", "Motion", motionControl),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for view in stack.arrangedSubviews { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return padded(stack)
    }

    private func footer() -> NSView {
        duplicateButton.toolTip = "Open another Live View"
        duplicateButton.setAccessibilityLabel("Open another Live View")
        liveViewButton.toolTip = "Show or hide the Live View of the window the agent controls"
        quitButton.toolTip = "Quit this UseUI session"
        quitAllButton.isHidden = true
        return padded(row([liveViewButton, duplicateButton, spacer(), quitAllButton, quitButton], spacing: 6), top: 10, bottom: 12)
    }

    // MARK: State

    func refreshSessionCount(_ count: Int) {
        sessionCount = count
        quitAllButton.isHidden = count <= 1
        quitAllButton.toolTip = "Quit all \(count) UseUI sessions"
        updateSessionLine()
    }

    func syncDedicatedWindow(_ enabled: Bool) {
        dedicatedWindowSwitch.state = enabled ? .on : .off
    }

    private func updateSessionLine() {
        sessionLine.stringValue = sessionCount > 1
            ? "Session \(identity.slot + 1) of \(sessionCount)"
            : "Background control"
    }

    func refresh(items: [ActivityTimelineItem], activeLabel: String?, accent: NSColor?) {
        updateSessionLine()
        let working = activeLabel != nil
        stateDot.color = working ? (accent ?? identity.accentColor) : UseUIInterface.fogDim
        stateDot.pulsing = working
        stateLabel.stringValue = working ? "Working" : "Idle"
        stateLabel.textColor = working ? (accent ?? identity.accentColor) : UseUIInterface.fog

        var history = items
        if working, let first = items.first {
            nowTitle.stringValue = activeLabel ?? first.label
            nowDetail.stringValue = detailText(for: first)
            history.removeFirst()
        } else if let last = items.first {
            nowTitle.stringValue = "Ready"
            nowDetail.stringValue = "Last: \(last.label), \(UseUIInterface.relativeTime(since: last.timestamp)) ago"
                .replacingOccurrences(of: "now ago", with: "just now")
        } else {
            nowTitle.stringValue = "Ready"
            nowDetail.stringValue = "Waiting for your agent’s next request"
        }

        for view in recentStack.arrangedSubviews {
            recentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard !history.isEmpty else {
            recentStack.addArrangedSubview(UseUIInterface.label("Nothing yet. Steps your agent takes appear here.", size: 12, color: UseUIInterface.fogDim))
            return
        }
        for item in history.prefix(4) {
            let view = activityRow(item)
            recentStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: recentStack.widthAnchor).isActive = true
        }
    }

    private func detailText(for item: ActivityTimelineItem) -> String {
        switch item.source {
        case "browser": ["Browser", item.detail].compactMap { $0 }.joined(separator: " · ")
        case "session": item.detail ?? identity.label
        default: item.detail ?? "macOS app"
        }
    }

    private func activityRow(_ item: ActivityTimelineItem) -> NSView {
        let status = ActivityStatus(wire: item.status)
        let symbol = switch item.source {
        case "browser": "globe"
        case "session": "flag.checkered"
        default: "macwindow"
        }
        let title = UseUIInterface.label(item.label, size: 12.5, weight: .medium)
        let detail = UseUIInterface.label(detailText(for: item), size: 11, color: UseUIInterface.fogDim)
        let texts = NSStackView(views: [title, detail])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 0
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let time = UseUIInterface.label(UseUIInterface.relativeTime(since: item.timestamp), size: 11, color: UseUIInterface.fogDim)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        let tag = StatusTag()
        tag.set(status)
        let line = row([UseUIInterface.iconTile(symbol, tint: status == .failed ? UseUIBrand.coral : UseUIInterface.fog),
                        texts, spacer(), time, tag], spacing: 9)
        line.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        line.setAccessibilityElement(true)
        line.setAccessibilityRole(.group)
        line.setAccessibilityLabel("\(item.label), \(detailText(for: item)), \(status.title)")
        return line
    }

    // MARK: Actions

    @objc private func overlaySwitched() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onToggleOverlay(overlaySwitch.state == .on)
    }

    @objc private func dedicatedWindowSwitched() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        BrowserBridgeControl.send(action: "setPreferences", params: [
            "dedicatedWindow": dedicatedWindowSwitch.state == .on,
        ])
    }

    @objc private func motionChanged() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        let style: CursorMotionStyle
        switch motionControl.selectedSegment {
        case 1: style = .snappy
        case 2: style = .reduced
        default: style = .signatureArc
        }
        onSelectMotion(style)
    }

    @objc private func liveViewClicked() {
        onToggleLiveView()
    }

    @objc private func duplicateViewClicked() {
        onDuplicateLiveView()
    }

    @objc private func quitClicked() {
        onQuit()
    }

    @objc private func quitAllClicked() {
        onQuitAll()
    }
}
