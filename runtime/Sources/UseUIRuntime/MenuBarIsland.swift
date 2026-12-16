import AppKit
import Darwin
import Foundation

/// Unified entry shown in the macOS Menu Bar Live Island (covers both Native AX and Chrome Browser runs
/// across all active UseUI sessions).
struct ActivityTimelineItem: Sendable {
    let source: String // "browser" | "native" | "session"
    let label: String
    let detail: String?
    let status: String // "active" | "done" | "error" | "foreground"
    let timestamp: Date
    let sessionLabel: String?
    let sessionSlot: Int

    init(
        source: String,
        label: String,
        detail: String?,
        status: String,
        timestamp: Date,
        sessionLabel: String? = nil,
        sessionSlot: Int = 0
    ) {
        self.source = source
        self.label = label
        self.detail = detail
        self.status = status
        self.timestamp = timestamp
        self.sessionLabel = sessionLabel
        self.sessionSlot = sessionSlot
    }
}

/// Live snapshot of one active UseUI session displayed in the unified Menu Bar popover.
struct SessionRowState: Sendable {
    let hostPid: pid_t
    let sessionId: String
    let slot: Int
    let label: String
    let telemetrySock: String
    let isSelf: Bool
    let isWorking: Bool
    let lastLabel: String?
}

/// Native macOS Menu Bar Live Island (`NSStatusItem` + `NSPopover`) with single-icon leader election.
///
/// Only ONE active `useui-runtime` process holds `<cacheDir>/menubar.lock` and creates an `NSStatusItem`.
/// All concurrent follower sessions create zero menu bar icons and forward their activity to the leader
/// over `<cacheDir>/menubar.sock`. If the leader exits or crashes, the kernel releases the lock and
/// another active runtime immediately takes over leadership.
@MainActor
final class MenuBarIsland: NSObject {
    private let identity: RuntimeVisualIdentity
    private let hostPid: pid_t?
    private let telemetrySocketPath: String?
    private let cacheDir: URL
    private let hubSocketPath: String

    private var election: MenuBarLeaderElection?
    private var hubListener: MenuBarHubListener?
    private var peerWatcher: PeerExitWatcher?
    private var isLeader = false
    private var isShutdown = false

    private var statusItem: NSStatusItem?
    private lazy var popover = NSPopover()
    private var contentController: MenuBarPopoverController?
    private var items: [ActivityTimelineItem] = []
    private var idleTimer: Timer?
    private var currentActiveLabel: String?
    private var currentAccent: NSColor?
    private var lastActiveHostPid: pid_t?

    /// Per-session live status tracked by the leader (keyed by host PID).
    private var sessionActiveUntil: [pid_t: (label: String, expiresAt: Date)] = [:]
    private var knownFollowerRecords: [pid_t: ActiveSessionRecord] = [:]
    private var cachedSessions: [SessionRowState] = []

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
        hostPid: pid_t? = nil,
        telemetrySocketPath: String? = nil,
        cacheDir: URL = UseUISessionRegistry.cacheDirectory(),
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
        self.hostPid = hostPid
        self.telemetrySocketPath = telemetrySocketPath
        self.cacheDir = cacheDir
        self.hubSocketPath = MenuBarHubClient.hubSocketPath(cacheDir: cacheDir)
        self.overlayEnabled = overlayEnabled
        self.onToggleOverlay = onToggleOverlay
        self.onSelectMotion = onSelectMotion
        self.onToggleLiveView = onToggleLiveView
        self.onDuplicateLiveView = onDuplicateLiveView
        self.onHideOverlay = onHideOverlay
        self.onQuit = onQuit
        self.onQuitAll = onQuitAll
        super.init()
        DispatchQueue.main.async { self.startElection() }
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
                timestamp: Date(),
                sessionLabel: self.identity.label,
                sessionSlot: self.identity.slot
            ), accent: self.identity.accentColor, fromHostPid: self.hostPid)
        }
    }

    nonisolated func shutdown(completion: (@Sendable () -> Void)? = nil) {
        DispatchQueue.main.async {
            self.dismiss()
            completion?()
        }
    }

    // MARK: - Leadership Lifecycle

    private func startElection() {
        guard !isShutdown else { return }
        let election = MenuBarLeaderElection(cacheDir: cacheDir) { [weak self] becameLeader in
            DispatchQueue.main.async {
                guard let self, !self.isShutdown else { return }
                if becameLeader {
                    self.becomeLeader()
                }
            }
        }
        self.election = election
        election.start()

        // Announce ourselves to any existing leader so its badge count updates immediately.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
            guard let self, !self.isShutdown, !self.isLeader else { return }
            self.sendFollowerEvent(kind: "hello")
        }
    }

    private func becomeLeader() {
        guard !isLeader, !isShutdown else { return }
        isLeader = true

        let watcher = PeerExitWatcher { [weak self] exitedPid in
            DispatchQueue.main.async {
                guard let self, self.isLeader, !self.isShutdown else { return }
                self.knownFollowerRecords.removeValue(forKey: exitedPid)
                self.sessionActiveUntil.removeValue(forKey: exitedPid)
                self.refreshSessionsAndBadge()
            }
        }
        peerWatcher = watcher

        let listener = MenuBarHubListener(socketPath: hubSocketPath) { [weak self] message in
            DispatchQueue.main.async {
                self?.handleHubMessage(message)
            }
        }
        listener.start()
        hubListener = listener

        setupStatusItem()
        refreshSessionsAndBadge()
    }

    private func sendFollowerEvent(
        kind: String,
        source: String? = nil,
        activityLabel: String? = nil,
        detail: String? = nil,
        status: String? = nil,
        dedicatedWindow: Bool? = nil,
        synchronous: Bool = false
    ) {
        let pid = UInt32(max(0, hostPid ?? getpid()))
        let msg = MenuBarHubMessage(
            kind: kind,
            hostPid: pid,
            sessionId: identity.sessionId,
            slot: identity.slot,
            label: identity.label,
            telemetrySock: telemetrySocketPath,
            dedicatedWindow: dedicatedWindow,
            source: source,
            activityLabel: activityLabel,
            detail: detail,
            status: status
        )
        if synchronous {
            _ = MenuBarHubClient.sendSync(msg, socketPath: hubSocketPath)
        } else {
            MenuBarHubClient.send(msg, socketPath: hubSocketPath)
        }
    }

    private func handleHubMessage(_ msg: MenuBarHubMessage) {
        guard isLeader, !isShutdown else { return }
        let pid = pid_t(msg.hostPid)
        if let dedicated = msg.dedicatedWindow {
            contentController?.syncDedicatedWindow(dedicated)
        }
        switch msg.kind {
        case "hello":
            if pid > 1, pid != hostPid {
                knownFollowerRecords[pid] = ActiveSessionRecord(
                    pid: msg.hostPid,
                    sessionId: msg.sessionId,
                    slot: msg.slot,
                    label: msg.label,
                    telemetrySock: msg.telemetrySock
                )
            }
            refreshSessionsAndBadge()
        case "goodbye":
            knownFollowerRecords.removeValue(forKey: pid)
            sessionActiveUntil.removeValue(forKey: pid)
            refreshSessionsAndBadge()
        case "activity":
            if pid > 1, pid != hostPid {
                knownFollowerRecords[pid] = ActiveSessionRecord(
                    pid: msg.hostPid,
                    sessionId: msg.sessionId,
                    slot: msg.slot,
                    label: msg.label,
                    telemetrySock: msg.telemetrySock
                )
            }
            let status = msg.status ?? "done"
            let accent: NSColor
            switch status {
            case "error": accent = UseUIBrand.coral
            case "foreground", "paused": accent = UseUIBrand.amber
            default: accent = UseUIBrand.sessionAccent(forSlot: msg.slot)
            }
            let item = ActivityTimelineItem(
                source: msg.source ?? "native",
                label: msg.activityLabel ?? "Working",
                detail: msg.detail,
                status: status,
                timestamp: Date(timeIntervalSince1970: Double(msg.tsUnixMs) / 1000.0),
                sessionLabel: msg.label,
                sessionSlot: msg.slot
            )
            pushLocalAsLeader(item, accent: accent, fromHostPid: pid > 1 ? pid : nil)
            refreshSessionsAndBadge()
        default:
            break
        }
    }

    // MARK: - Status Item & Popover Setup (Leader Only)

    private func setupStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = UseUIBrand.menuBarIcon(activeAccent: nil)
            button.imagePosition = .imageLeading
            button.toolTip = "UseUI — Click to inspect · Right-click for quick actions"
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
                self.broadcastControl(action: "setOverlay", detail: enabled ? "true" : "false")
            },
            onSelectMotion: { [weak self] style in
                guard let self else { return }
                self.motionStyle = style
                self.onSelectMotion(style)
                let wire: String = switch style {
                case .signatureArc: "signatureArc"
                case .snappy: "snappy"
                case .reduced: "reduced"
                }
                self.broadcastControl(action: "setMotion", detail: wire)
            },
            onToggleLiveView: { [weak self] in
                self?.togglePrimaryOrRecentLiveView()
            },
            onDuplicateLiveView: { [weak self] in
                self?.duplicatePrimaryOrRecentLiveView()
            },
            onToggleSessionLiveView: { [weak self] session in
                self?.toggleLiveView(for: session)
            },
            onQuitSession: { [weak self] session in
                self?.quitSession(session)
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

    // MARK: - Activity Recording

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
            timestamp: Date(),
            sessionLabel: identity.label,
            sessionSlot: identity.slot
        ), accent: accent, fromHostPid: hostPid)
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
            timestamp: Date(),
            sessionLabel: identity.label,
            sessionSlot: identity.slot
        ), accent: accent, fromHostPid: hostPid, dedicatedWindow: event.dedicatedWindow)
    }

    private func push(
        _ item: ActivityTimelineItem,
        accent: NSColor,
        fromHostPid: pid_t?,
        dedicatedWindow: Bool? = nil
    ) {
        // Keep local history bounded so if this follower later becomes leader, its own timeline is intact.
        pushLocalAsLeader(item, accent: accent, fromHostPid: fromHostPid)
        if !isLeader {
            sendFollowerEvent(
                kind: "activity",
                source: item.source,
                activityLabel: item.label,
                detail: item.detail,
                status: item.status,
                dedicatedWindow: dedicatedWindow
            )
        }
    }

    private func pushLocalAsLeader(_ item: ActivityTimelineItem, accent: NSColor, fromHostPid: pid_t?) {
        if let first = items.first,
           first.label == item.label && first.source == item.source && first.sessionLabel == item.sessionLabel {
            items[0] = item
        } else {
            items.insert(item, at: 0)
            if items.count > 12 { items.removeLast(items.count - 12) }
        }
        let activeTTL: TimeInterval = 65.0
        if let pid = fromHostPid {
            lastActiveHostPid = pid
            if item.status == "active" {
                sessionActiveUntil[pid] = (item.label, Date().addingTimeInterval(activeTTL))
            } else {
                sessionActiveUntil.removeValue(forKey: pid)
            }
        }
        currentActiveLabel = item.status == "active" ? item.label : nil
        currentAccent = accent

        guard isLeader else { return }
        updateButton(active: true, accent: accent)
        contentController?.refresh(
            items: items,
            activeLabel: currentActiveLabel ?? item.label,
            accent: accent,
            sessions: cachedSessions
        )

        idleTimer?.invalidate()
        let timeout: TimeInterval = item.status == "active" ? activeTTL : 3.0
        idleTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Date()
                self.sessionActiveUntil = self.sessionActiveUntil.filter { $0.value.expiresAt > now }
                if let stillWorking = self.sessionActiveUntil.values.first {
                    self.currentActiveLabel = stillWorking.label
                } else {
                    self.currentActiveLabel = nil
                    self.currentAccent = nil
                }
                self.refreshSessionsAndBadge()
                self.updateButton(active: self.currentActiveLabel != nil, accent: self.currentAccent)
                self.contentController?.refresh(
                    items: self.items,
                    activeLabel: self.currentActiveLabel,
                    accent: self.currentAccent,
                    sessions: self.cachedSessions
                )
            }
        }
    }

    // MARK: - Unified Session Inventory & Broadcast Controls

    private func collectActiveSessions() -> [SessionRowState] {
        let now = Date()
        sessionActiveUntil = sessionActiveUntil.filter { $0.value.expiresAt > now }

        var byPid: [pid_t: ActiveSessionRecord] = [:]
        for record in UseUISessionRegistry.activeSessions(in: cacheDir) {
            byPid[pid_t(record.pid)] = record
        }
        for (pid, record) in knownFollowerRecords {
            if Darwin.kill(pid, 0) == 0 {
                if byPid[pid] == nil {
                    byPid[pid] = record
                }
            } else {
                knownFollowerRecords.removeValue(forKey: pid)
            }
        }
        if let selfPid = hostPid, selfPid > 1, byPid[selfPid] == nil {
            byPid[selfPid] = ActiveSessionRecord(
                pid: UInt32(selfPid),
                sessionId: identity.sessionId,
                slot: identity.slot,
                label: identity.label,
                telemetrySock: telemetrySocketPath
            )
        }

        let sorted = byPid.values.sorted { lhs, rhs in
            if lhs.slot != rhs.slot { return lhs.slot < rhs.slot }
            return lhs.pid < rhs.pid
        }
        return sorted.map { record in
            let pid = pid_t(record.pid)
            let activeInfo = sessionActiveUntil[pid]
            return SessionRowState(
                hostPid: pid,
                sessionId: record.sessionId,
                slot: record.slot,
                label: record.label,
                telemetrySock: record.resolvedTelemetrySock(cacheDir: cacheDir),
                isSelf: pid == hostPid,
                isWorking: activeInfo != nil,
                lastLabel: activeInfo?.label
            )
        }
    }

    private func refreshSessionsAndBadge() {
        guard isLeader else { return }
        let sessions = collectActiveSessions()
        cachedSessions = sessions

        let followerPids = sessions.map(\.hostPid).filter { $0 > 1 && $0 != hostPid }
        peerWatcher?.watch(pids: followerPids)

        updateButton(active: currentActiveLabel != nil, accent: currentAccent)
        if popover.isShown {
            contentController?.refresh(
                items: items,
                activeLabel: currentActiveLabel,
                accent: currentAccent,
                sessions: sessions
            )
        }
    }

    private func updateButton(active: Bool, accent: NSColor?) {
        guard let button = statusItem?.button else { return }
        let count = max(1, cachedSessions.count)
        let badge = active ? (accent ?? UseUIBrand.mint) : nil
        button.image = UseUIBrand.menuBarIcon(activeAccent: badge)
        button.title = count > 1 ? " \(count)" : ""
        button.toolTip = count > 1
            ? "UseUI (\(count) active sessions) — Click to inspect · Right-click for quick actions"
            : "\(identity.label) — Click to inspect · Right-click to quit"
    }

    private func broadcastControl(action: String, detail: String? = nil) {
        let sessions = collectActiveSessions()
        for session in sessions where !session.isSelf {
            MenuBarHubClient.sendControl(
                action: action,
                detail: detail,
                toTelemetrySocket: session.telemetrySock
            )
        }
    }

    private func togglePrimaryOrRecentLiveView() {
        if let recentPid = lastActiveHostPid,
           recentPid != hostPid,
           let target = cachedSessions.first(where: { $0.hostPid == recentPid }) {
            toggleLiveView(for: target)
            return
        }
        onToggleLiveView()
    }

    private func duplicatePrimaryOrRecentLiveView() {
        if let recentPid = lastActiveHostPid,
           recentPid != hostPid,
           let target = cachedSessions.first(where: { $0.hostPid == recentPid }) {
            MenuBarHubClient.sendControl(
                action: "duplicateLiveView",
                detail: nil,
                toTelemetrySocket: target.telemetrySock
            )
            return
        }
        onDuplicateLiveView()
    }

    private func toggleLiveView(for session: SessionRowState) {
        if session.isSelf {
            onToggleLiveView()
        } else {
            MenuBarHubClient.sendControl(
                action: "toggleLiveView",
                detail: nil,
                toTelemetrySocket: session.telemetrySock
            )
        }
    }

    private func quitSession(_ session: SessionRowState) {
        if session.isSelf {
            popover.performClose(nil)
            onQuit()
            return
        }
        if UseUISessionRegistry.isLiveHost(pid: session.hostPid) {
            _ = Darwin.kill(session.hostPid, SIGTERM)
        }
        knownFollowerRecords.removeValue(forKey: session.hostPid)
        sessionActiveUntil.removeValue(forKey: session.hostPid)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            self?.refreshSessionsAndBadge()
        }
    }

    // MARK: - Click & Context Menu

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
            let sessions = collectActiveSessions()
            cachedSessions = sessions
            updateButton(active: currentActiveLabel != nil, accent: currentAccent)
            contentController?.refresh(
                items: items,
                activeLabel: currentActiveLabel,
                accent: currentAccent,
                sessions: sessions
            )
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func showContextMenu(relativeTo button: NSStatusBarButton) {
        let sessions = collectActiveSessions()
        cachedSessions = sessions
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

        if sessions.count > 1 {
            for session in sessions {
                let item = NSMenuItem(
                    title: "Quit \(session.label)",
                    action: #selector(menuQuitSpecificSession(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = NSNumber(value: session.hostPid)
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let quitAllItem = NSMenuItem(
                title: "Quit All UseUI Sessions (\(sessions.count))",
                action: #selector(menuQuitAll),
                keyEquivalent: ""
            )
            quitAllItem.target = self
            menu.addItem(quitAllItem)
        } else {
            let quitItem = NSMenuItem(title: "Quit \(identity.label)", action: #selector(menuQuitSelf), keyEquivalent: "")
            quitItem.target = self
            menu.addItem(quitItem)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func menuToggleLiveView() {
        togglePrimaryOrRecentLiveView()
    }

    @objc private func menuDuplicateLiveView() {
        duplicatePrimaryOrRecentLiveView()
    }

    @objc private func menuHideOverlay() {
        onHideOverlay()
        broadcastControl(action: "hideOverlay")
    }

    @objc private func menuQuitSelf() {
        onQuit()
    }

    @objc private func menuQuitSpecificSession(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        let pid = pid_t(num.int32Value)
        if let session = cachedSessions.first(where: { $0.hostPid == pid }) {
            quitSession(session)
        } else if pid == hostPid {
            onQuit()
        } else if UseUISessionRegistry.isLiveHost(pid: pid) {
            _ = Darwin.kill(pid, SIGTERM)
        }
    }

    @objc private func menuQuitAll() {
        onQuitAll()
    }

    func dismiss() {
        guard !isShutdown else { return }
        isShutdown = true
        idleTimer?.invalidate()
        idleTimer = nil
        popover.performClose(nil)
        if !isLeader {
            sendFollowerEvent(kind: "goodbye", synchronous: true)
        }
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        peerWatcher?.stopAll()
        peerWatcher = nil
        let listener = hubListener
        hubListener = nil
        // Stop and unlink menubar.sock BEFORE releasing menubar.lock so failover is race-free.
        election?.stop(beforeRelease: {
            listener?.stop()
        })
        election = nil
        isLeader = false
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
    private let sessionsContainer = NSView()
    private let sessionsSeparator = UseUIInterface.separator()
    private let sessionsStack = NSStackView()
    private let recentStack = NSStackView()

    private let overlaySwitch = NSSwitch()
    private let dedicatedWindowSwitch = NSSwitch()
    private let motionControl = NSSegmentedControl(labels: ["Arc", "Snappy", "Reduced"], trackingMode: .selectOne, target: nil, action: nil)
    private lazy var liveViewButton = UseUIButton(title: "Live View", symbol: "play.rectangle.fill", style: .primary, target: self, action: #selector(liveViewClicked))
    private lazy var duplicateButton = UseUIButton(title: "", symbol: "plus.rectangle.on.rectangle", style: .secondary, target: self, action: #selector(duplicateViewClicked))
    private lazy var quitButton = UseUIButton(title: "Quit", style: .destructive, target: self, action: #selector(quitClicked))
    private lazy var quitAllButton = UseUIButton(title: "Quit all", style: .quiet, target: self, action: #selector(quitAllClicked))
    private var currentSessions: [SessionRowState] = []

    private let onToggleOverlay: @MainActor (Bool) -> Void
    private let onSelectMotion: @MainActor (CursorMotionStyle) -> Void
    private let onToggleLiveView: @MainActor () -> Void
    private let onDuplicateLiveView: @MainActor () -> Void
    private let onToggleSessionLiveView: @MainActor (SessionRowState) -> Void
    private let onQuitSession: @MainActor (SessionRowState) -> Void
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
        onToggleSessionLiveView: @escaping @MainActor (SessionRowState) -> Void,
        onQuitSession: @escaping @MainActor (SessionRowState) -> Void,
        onQuit: @escaping @MainActor () -> Void,
        onQuitAll: @escaping @MainActor () -> Void
    ) {
        self.identity = identity
        self.onToggleOverlay = onToggleOverlay
        self.onSelectMotion = onSelectMotion
        self.onToggleLiveView = onToggleLiveView
        self.onDuplicateLiveView = onDuplicateLiveView
        self.onToggleSessionLiveView = onToggleSessionLiveView
        self.onQuitSession = onQuitSession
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

        let content = NSStackView(views: [
            header(),
            UseUIInterface.separator(),
            nowSection(),
            sessionsSeparator,
            sessionsSection(),
            UseUIInterface.separator(),
            recentSection(),
            UseUIInterface.separator(),
            settingsSection(),
            UseUIInterface.separator(),
            footer(),
        ])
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
        sessionsSeparator.isHidden = true
        sessionsContainer.isHidden = true
        refresh(items: [], activeLabel: nil, accent: nil, sessions: [])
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

    private func sessionsSection() -> NSView {
        sessionsStack.orientation = .vertical
        sessionsStack.alignment = .leading
        sessionsStack.spacing = 4
        let inner = NSStackView(views: [UseUIInterface.sectionHeader("Active Sessions"), sessionsStack])
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 6
        sessionsStack.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        inner.translatesAutoresizingMaskIntoConstraints = false
        sessionsContainer.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: sessionsContainer.leadingAnchor, constant: 16),
            inner.trailingAnchor.constraint(equalTo: sessionsContainer.trailingAnchor, constant: -16),
            inner.topAnchor.constraint(equalTo: sessionsContainer.topAnchor, constant: 12),
            inner.bottomAnchor.constraint(equalTo: sessionsContainer.bottomAnchor, constant: -10),
        ])
        return sessionsContainer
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

    func syncDedicatedWindow(_ enabled: Bool) {
        dedicatedWindowSwitch.state = enabled ? .on : .off
    }

    func refresh(
        items: [ActivityTimelineItem],
        activeLabel: String?,
        accent: NSColor?,
        sessions: [SessionRowState]
    ) {
        currentSessions = sessions
        let count = max(1, sessions.count)
        let multi = count > 1
        sessionLine.stringValue = multi ? "\(count) active sessions" : "Background control"
        quitAllButton.isHidden = !multi
        quitAllButton.toolTip = "Quit all \(count) UseUI sessions"

        let working = activeLabel != nil || sessions.contains(where: \.isWorking)
        stateDot.color = working ? (accent ?? UseUIBrand.mint) : UseUIInterface.fogDim
        stateDot.pulsing = working
        stateLabel.stringValue = working ? "Working" : "Idle"
        stateLabel.textColor = working ? (accent ?? UseUIBrand.mint) : UseUIInterface.fog

        var history = items
        if let activeLabel, let first = items.first {
            nowTitle.stringValue = activeLabel
            nowDetail.stringValue = detailText(for: first, showSession: multi)
            history.removeFirst()
        } else if let last = items.first {
            nowTitle.stringValue = "Ready"
            let ago = UseUIInterface.relativeTime(since: last.timestamp)
            nowDetail.stringValue = "Last: \(last.label), \(ago) ago"
                .replacingOccurrences(of: "now ago", with: "just now")
        } else {
            nowTitle.stringValue = "Ready"
            nowDetail.stringValue = "Waiting for your agent’s next request"
        }

        // Unified active-sessions list (only shown when >1 session is live).
        sessionsSeparator.isHidden = !multi
        sessionsContainer.isHidden = !multi
        for view in sessionsStack.arrangedSubviews {
            sessionsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if multi {
            let maxVisible = 6
            for (index, session) in sessions.prefix(maxVisible).enumerated() {
                let rowView = sessionRow(session, index: index)
                sessionsStack.addArrangedSubview(rowView)
                rowView.widthAnchor.constraint(equalTo: sessionsStack.widthAnchor).isActive = true
            }
            if sessions.count > maxVisible {
                let extra = sessions.count - maxVisible
                let overflow = UseUIInterface.label(
                    "+\(extra) more active session\(extra == 1 ? "" : "s") · right-click icon for full list",
                    size: 11,
                    color: UseUIInterface.fogDim
                )
                sessionsStack.addArrangedSubview(overflow)
            }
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
            let view = activityRow(item, showSession: multi)
            recentStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: recentStack.widthAnchor).isActive = true
        }
    }

    private func sessionRow(_ session: SessionRowState, index: Int) -> NSView {
        let dot = PulseDot()
        dot.color = UseUIBrand.sessionAccent(forSlot: session.slot)
        dot.pulsing = session.isWorking

        let title = UseUIInterface.label(session.label, size: 12, weight: .medium)
        let subText = session.lastLabel ?? (session.isWorking ? "Working" : "Ready")
        let sub = UseUIInterface.label(subText, size: 10.5, color: UseUIInterface.fogDim)
        let texts = NSStackView(views: [title, sub])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 0
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let liveBtn = UseUIButton(
            title: "",
            symbol: "play.rectangle",
            style: .secondary,
            target: self,
            action: #selector(sessionLiveViewClicked(_:))
        )
        liveBtn.tag = index
        liveBtn.toolTip = "Toggle Live View for \(session.label)"
        liveBtn.setAccessibilityLabel("Live View for \(session.label)")

        let stopBtn = UseUIButton(
            title: "Quit",
            style: .quiet,
            target: self,
            action: #selector(sessionQuitClicked(_:))
        )
        stopBtn.tag = index
        stopBtn.toolTip = "Quit \(session.label)"

        let line = row([dot, texts, spacer(), liveBtn, stopBtn], spacing: 8)
        line.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
        return line
    }

    private func detailText(for item: ActivityTimelineItem, showSession: Bool) -> String {
        let base: String = switch item.source {
        case "browser": ["Browser", item.detail].compactMap { $0 }.joined(separator: " · ")
        case "session": item.detail ?? item.sessionLabel ?? identity.label
        default: item.detail ?? "macOS app"
        }
        if showSession, let label = item.sessionLabel, !base.contains(label) {
            return "\(label) · \(base)"
        }
        return base
    }

    private func activityRow(_ item: ActivityTimelineItem, showSession: Bool) -> NSView {
        let status = ActivityStatus(wire: item.status)
        let symbol = switch item.source {
        case "browser": "globe"
        case "session": "flag.checkered"
        default: "macwindow"
        }
        let title = UseUIInterface.label(item.label, size: 12.5, weight: .medium)
        let detail = UseUIInterface.label(detailText(for: item, showSession: showSession), size: 11, color: UseUIInterface.fogDim)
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
        line.setAccessibilityLabel("\(item.label), \(detailText(for: item, showSession: showSession)), \(status.title)")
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

    @objc private func sessionLiveViewClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < currentSessions.count else { return }
        onToggleSessionLiveView(currentSessions[idx])
    }

    @objc private func sessionQuitClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < currentSessions.count else { return }
        onQuitSession(currentSessions[idx])
    }

    @objc private func quitClicked() {
        onQuit()
    }

    @objc private func quitAllClicked() {
        onQuitAll()
    }
}
