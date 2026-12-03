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
            onHideOverlay: { [weak self] in
                self?.onHideOverlay()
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
        let liveItem = NSMenuItem(title: "Toggle Live View", action: #selector(menuToggleLiveView), keyEquivalent: "")
        liveItem.target = self
        menu.addItem(liveItem)

        let dupItem = NSMenuItem(title: "Duplicate Live View", action: #selector(menuDuplicateLiveView), keyEquivalent: "")
        dupItem.target = self
        menu.addItem(dupItem)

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
private final class MenuBarPopoverController: NSViewController {
    private let identity: RuntimeVisualIdentity
    private let dot = NSView()
    private let statusTitle: NSTextField
    private let statusSubtitle = NSTextField(labelWithString: "Ready · Background control")
    private let overlaySwitch = NSSwitch()
    private let dedicatedWindowSwitch = NSSwitch()
    private let motionControl = NSSegmentedControl(labels: ["Arc", "Snappy", "Reduced"], trackingMode: .selectOne, target: nil, action: nil)
    private let liveViewButton = NSButton(title: "Live View", target: nil, action: nil)
    private let duplicateViewButton = NSButton(title: "+ Duplicate", target: nil, action: nil)
    private let hideButton = NSButton(title: "Hide Cue", target: nil, action: nil)
    private let timelineStack = NSStackView()
    private let quitButton: NSButton
    private let quitAllButton = NSButton(title: "Quit All", target: nil, action: nil)

    private let onToggleOverlay: @MainActor (Bool) -> Void
    private let onSelectMotion: @MainActor (CursorMotionStyle) -> Void
    private let onToggleLiveView: @MainActor () -> Void
    private let onDuplicateLiveView: @MainActor () -> Void
    private let onHideOverlay: @MainActor () -> Void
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
        onHideOverlay: @escaping @MainActor () -> Void,
        onQuit: @escaping @MainActor () -> Void,
        onQuitAll: @escaping @MainActor () -> Void
    ) {
        self.identity = identity
        self.statusTitle = NSTextField(labelWithString: identity.label)
        self.quitButton = NSButton(title: "Quit \(identity.label)", target: nil, action: nil)
        self.onToggleOverlay = onToggleOverlay
        self.onSelectMotion = onSelectMotion
        self.onToggleLiveView = onToggleLiveView
        self.onDuplicateLiveView = onDuplicateLiveView
        self.onHideOverlay = onHideOverlay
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
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 312, height: 396))
        root.wantsLayer = true
        root.layer?.backgroundColor = UseUIBrand.ink.cgColor
        self.view = root

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4.5
        dot.layer?.backgroundColor = identity.accentColor.cgColor

        statusTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        statusTitle.textColor = UseUIBrand.paper
        statusSubtitle.font = .systemFont(ofSize: 11.5)
        statusSubtitle.textColor = UseUIBrand.paper.withAlphaComponent(0.70)
        statusSubtitle.lineBreakMode = .byTruncatingTail

        let overlayLabel = NSTextField(labelWithString: "Visual Overlay")
        overlayLabel.font = .systemFont(ofSize: 12, weight: .medium)
        overlayLabel.textColor = UseUIBrand.paper
        overlaySwitch.controlSize = .small
        overlaySwitch.target = self
        overlaySwitch.action = #selector(overlaySwitched)

        let dedicatedLabel = NSTextField(labelWithString: "Dedicated Live Window")
        dedicatedLabel.font = .systemFont(ofSize: 12, weight: .medium)
        dedicatedLabel.textColor = UseUIBrand.paper
        dedicatedWindowSwitch.controlSize = .small
        dedicatedWindowSwitch.state = .off
        dedicatedWindowSwitch.target = self
        dedicatedWindowSwitch.action = #selector(dedicatedWindowSwitched)

        let motionLabel = NSTextField(labelWithString: "Cursor Motion")
        motionLabel.font = .systemFont(ofSize: 12, weight: .medium)
        motionLabel.textColor = UseUIBrand.paper
        motionControl.controlSize = .small
        motionControl.target = self
        motionControl.action = #selector(motionChanged)

        liveViewButton.bezelStyle = .rounded
        liveViewButton.controlSize = .small
        liveViewButton.target = self
        liveViewButton.action = #selector(liveViewClicked)

        duplicateViewButton.bezelStyle = .rounded
        duplicateViewButton.controlSize = .small
        duplicateViewButton.target = self
        duplicateViewButton.action = #selector(duplicateViewClicked)

        hideButton.bezelStyle = .rounded
        hideButton.controlSize = .small
        hideButton.target = self
        hideButton.action = #selector(hideClicked)

        quitButton.bezelStyle = .rounded
        quitButton.controlSize = .small
        quitButton.contentTintColor = UseUIBrand.coral
        quitButton.target = self
        quitButton.action = #selector(quitClicked)

        quitAllButton.bezelStyle = .rounded
        quitAllButton.controlSize = .small
        quitAllButton.contentTintColor = UseUIBrand.coral
        quitAllButton.isHidden = true
        quitAllButton.target = self
        quitAllButton.action = #selector(quitAllClicked)

        let timelineHeader = NSTextField(labelWithString: "RECENT ACTIVITY")
        timelineHeader.font = .systemFont(ofSize: 10, weight: .bold)
        timelineHeader.textColor = UseUIBrand.slate

        timelineStack.orientation = .vertical
        timelineStack.alignment = .leading
        timelineStack.spacing = 5

        let sep1 = NSBox(); sep1.boxType = .separator
        let sep2 = NSBox(); sep2.boxType = .separator
        let sep3 = NSBox(); sep3.boxType = .separator

        for sub in [dot, statusTitle, statusSubtitle, sep1,
                    overlayLabel, overlaySwitch, dedicatedLabel, dedicatedWindowSwitch,
                    motionLabel, motionControl,
                    liveViewButton, duplicateViewButton, hideButton, sep2, timelineHeader, timelineStack,
                    sep3, quitButton, quitAllButton] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(sub)
        }

        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            dot.centerYAnchor.constraint(equalTo: statusTitle.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 9),
            dot.heightAnchor.constraint(equalToConstant: 9),

            statusTitle.topAnchor.constraint(equalTo: root.topAnchor, constant: 13),
            statusTitle.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            statusTitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            statusSubtitle.topAnchor.constraint(equalTo: statusTitle.bottomAnchor, constant: 2),
            statusSubtitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            statusSubtitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            sep1.topAnchor.constraint(equalTo: statusSubtitle.bottomAnchor, constant: 10),
            sep1.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            sep1.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            overlayLabel.topAnchor.constraint(equalTo: sep1.bottomAnchor, constant: 10),
            overlayLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            overlaySwitch.centerYAnchor.constraint(equalTo: overlayLabel.centerYAnchor),
            overlaySwitch.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            dedicatedLabel.topAnchor.constraint(equalTo: overlayLabel.bottomAnchor, constant: 10),
            dedicatedLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            dedicatedWindowSwitch.centerYAnchor.constraint(equalTo: dedicatedLabel.centerYAnchor),
            dedicatedWindowSwitch.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            motionLabel.topAnchor.constraint(equalTo: dedicatedLabel.bottomAnchor, constant: 10),
            motionLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            motionControl.centerYAnchor.constraint(equalTo: motionLabel.centerYAnchor),
            motionControl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            liveViewButton.topAnchor.constraint(equalTo: motionLabel.bottomAnchor, constant: 12),
            liveViewButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            duplicateViewButton.centerYAnchor.constraint(equalTo: liveViewButton.centerYAnchor),
            duplicateViewButton.leadingAnchor.constraint(equalTo: liveViewButton.trailingAnchor, constant: 6),
            hideButton.centerYAnchor.constraint(equalTo: liveViewButton.centerYAnchor),
            hideButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            sep2.topAnchor.constraint(equalTo: liveViewButton.bottomAnchor, constant: 12),
            sep2.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            sep2.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            timelineHeader.topAnchor.constraint(equalTo: sep2.bottomAnchor, constant: 9),
            timelineHeader.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),

            timelineStack.topAnchor.constraint(equalTo: timelineHeader.bottomAnchor, constant: 6),
            timelineStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            timelineStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            sep3.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            sep3.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            sep3.topAnchor.constraint(greaterThanOrEqualTo: timelineStack.bottomAnchor, constant: 10),
            sep3.bottomAnchor.constraint(equalTo: quitButton.topAnchor, constant: -9),

            quitButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            quitButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -11),

            quitAllButton.centerYAnchor.constraint(equalTo: quitButton.centerYAnchor),
            quitAllButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
        ])

        refresh(items: [], activeLabel: nil, accent: nil)
    }

    func refreshSessionCount(_ count: Int) {
        quitAllButton.isHidden = count <= 1
        if count > 1 {
            quitAllButton.title = "Quit All (\(count))"
        }
    }

    func syncDedicatedWindow(_ enabled: Bool) {
        dedicatedWindowSwitch.state = enabled ? .on : .off
    }

    func refresh(items: [ActivityTimelineItem], activeLabel: String?, accent: NSColor?) {
        dot.layer?.backgroundColor = (accent ?? identity.accentColor).cgColor
        statusSubtitle.stringValue = activeLabel ?? "Ready · Background control"

        for view in timelineStack.arrangedSubviews {
            timelineStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if items.isEmpty {
            let empty = NSTextField(labelWithString: "No recent agent actions yet")
            empty.font = .systemFont(ofSize: 11.5)
            empty.textColor = UseUIBrand.slate
            timelineStack.addArrangedSubview(empty)
            return
        }

        for item in items.prefix(5) {
            let icon = item.status == "error" ? "✕" : (item.status == "active" ? "●" : "✓")
            let sourceTag: String
            if item.source == "browser" {
                sourceTag = "Chrome"
            } else if item.source == "session" {
                sourceTag = identity.label
            } else {
                sourceTag = item.detail ?? "macOS"
            }
            let row = NSTextField(labelWithString: "\(icon) \(item.label)  ·  \(sourceTag)")
            row.font = .systemFont(ofSize: 11.5)
            row.textColor = item.status == "error"
                ? UseUIBrand.coral
                : (item.status == "active" ? identity.accentColor : UseUIBrand.paper.withAlphaComponent(0.86))
            row.lineBreakMode = .byTruncatingTail
            row.maximumNumberOfLines = 1
            timelineStack.addArrangedSubview(row)
        }
    }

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
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onToggleLiveView()
    }

    @objc private func duplicateViewClicked() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onDuplicateLiveView()
    }

    @objc private func hideClicked() {
        onHideOverlay()
    }

    @objc private func quitClicked() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onQuit()
    }

    @objc private func quitAllClicked() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onQuitAll()
    }
}
