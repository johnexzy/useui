import AppKit
import ImageIO
import QuartzCore
import UseUIProtocol
import os

struct BrowserPreviewState: Sendable {
    let phase: String
    let label: String
    let title: String
    let url: String?
    let tabId: Int?
    let tabActive: Bool
    let dedicatedWindow: Bool
    let actionKind: String?
    let scrollDirection: ScrollDirection?
    let windowBounds: BrowserWindowBounds?
    let snippet: String?
    let pages: [BrowserPageSummary]?
    let normalizedPoint: CGPoint?
    let frameData: Data?
}

enum PreviewStreamKey: Hashable, Sendable {
    case nativeWindow(pid: Int32, windowId: UInt32)
    case browserTab(Int)
    case browserBatch
}

enum PreviewStreamPayload: Sendable {
    case nativeWindow(LivePreviewTarget, title: String)
    case browserTab(BrowserPreviewState)
}

struct PreviewStreamRecord: Sendable {
    let key: PreviewStreamKey
    let displayName: String
    let payload: PreviewStreamPayload
    let updatedAt: Date
}

@MainActor
final class LivePreviewPanel: NSObject, NSWindowDelegate {
    // Foreground hit-tests skip click-through cues, while all open Live View panels receive input.
    nonisolated static let interactiveWindowIDs = OSAllocatedUnfairLock<Set<UInt32>>(initialState: [])

    private enum State {
        case standby, connecting, live, unavailable, paused, closing
    }

    private let identity: RuntimeVisualIdentity
    private let isDuplicate: Bool
    private var tileIndex: Int
    private let onDuplicate: @MainActor (PreviewStreamKey?) -> Void
    private let onSelectStream: @MainActor (LivePreviewPanel, PreviewStreamKey?) -> Void
    private let onClosed: @MainActor (LivePreviewPanel) -> Void

    private let capture = LivePreviewCapture()
    private let window: PreviewWindow
    private let image: PreviewImageView
    private let sourceTile = FilledView(color: UseUIInterface.raised, radius: 7)
    private let sourceIcon = UseUIInterface.symbol("eye", size: 12, color: UseUIInterface.fog)
    private let titleLabel = UseUIInterface.label("Live View", size: 13, weight: .semibold)
    private let subtitleLabel = UseUIInterface.label("", size: 11.5, color: UseUIInterface.fog)
    private let statusDot = PulseDot()
    private let statusLabel = UseUIInterface.label("Idle", size: 12, weight: .medium, color: UseUIInterface.fog)
    private lazy var streamButton = UseUIButton(title: "Latest", symbol: "rectangle.on.rectangle", style: .quiet,
                                                target: self, action: #selector(showStreamMenu))
    private lazy var closeButton = UseUIButton(title: "", symbol: "xmark", style: .quiet, target: self, action: #selector(closeClicked))
    private lazy var duplicateButton = UseUIButton(title: "", symbol: "plus.rectangle.on.rectangle", style: .secondary,
                                                   target: self, action: #selector(duplicateClicked))
    private lazy var jumpButton = UseUIButton(title: "", symbol: "arrow.up.forward.app", style: .secondary,
                                              target: self, action: #selector(jumpToTarget))
    private lazy var pauseButton = UseUIButton(title: "", symbol: "pause.fill", style: .secondary,
                                               target: self, action: #selector(togglePause))

    private var activeRecord: PreviewStreamRecord?
    private(set) var pinnedKey: PreviewStreamKey?
    private var availableStreams: [PreviewStreamRecord] = []
    private var browserCaptureTarget: LivePreviewTarget?
    private var event: DesktopActivity?
    private var eventExpiry: Task<Void, Never>?
    private var closingTask: Task<Void, Never>?
    private var state: State = .standby
    private var userDismissed = false
    private var registeredWindowID: UInt32?

    var isVisible: Bool { window.isVisible }
    var windowForTesting: NSWindow { window }
    var currentStreamKey: PreviewStreamKey? { pinnedKey ?? activeRecord?.key }

    init(
        identity: RuntimeVisualIdentity = RuntimeVisualIdentity(),
        tileIndex: Int = 0,
        pinnedKey: PreviewStreamKey? = nil,
        isDuplicate: Bool = false,
        onDuplicate: @escaping @MainActor (PreviewStreamKey?) -> Void = { _ in },
        onSelectStream: @escaping @MainActor (LivePreviewPanel, PreviewStreamKey?) -> Void = { _, _ in },
        onClosed: @escaping @MainActor (LivePreviewPanel) -> Void = { _ in }
    ) {
        self.identity = identity
        self.tileIndex = tileIndex
        self.pinnedKey = pinnedKey
        self.isDuplicate = isDuplicate
        self.onDuplicate = onDuplicate
        self.onSelectStream = onSelectStream
        self.onClosed = onClosed
        self.window = PreviewWindow(title: isDuplicate ? "\(identity.label) · Pinned" : "\(identity.label) Live View")
        self.image = PreviewImageView(accentColor: identity.accentColor, sessionLabel: identity.slot > 0 ? identity.label : nil)
        super.init()

        let content = FilledView(color: UseUIInterface.surface)
        content.wantsLayer = true
        window.contentView = content
        window.delegate = self

        sourceIcon.translatesAutoresizingMaskIntoConstraints = false
        sourceTile.addSubview(sourceIcon)

        streamButton.toolTip = "Choose what this view watches"
        streamButton.setAccessibilityLabel("Choose what this view watches")
        closeButton.toolTip = "Close Live View"
        closeButton.setAccessibilityLabel("Close Live View")
        duplicateButton.toolTip = "Open another view"
        duplicateButton.setAccessibilityLabel("Open another Live View")
        jumpButton.toolTip = "Bring the window forward"
        jumpButton.setAccessibilityLabel("Bring the watched window or tab forward")
        pauseButton.toolTip = "Pause"
        pauseButton.setAccessibilityLabel("Pause live view")

        statusDot.color = UseUIInterface.fogDim
        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        let buttons = NSStackView(views: [duplicateButton, jumpButton, pauseButton])
        buttons.spacing = 6

        for view in [sourceTile, titles, streamButton, closeButton, image, statusDot, statusLabel, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        for button in [duplicateButton, jumpButton, pauseButton] {
            button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        }
        streamButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            sourceTile.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            sourceTile.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            sourceTile.widthAnchor.constraint(equalToConstant: 28),
            sourceTile.heightAnchor.constraint(equalToConstant: 28),
            sourceIcon.centerXAnchor.constraint(equalTo: sourceTile.centerXAnchor),
            sourceIcon.centerYAnchor.constraint(equalTo: sourceTile.centerYAnchor),

            titles.leadingAnchor.constraint(equalTo: sourceTile.trailingAnchor, constant: 10),
            titles.centerYAnchor.constraint(equalTo: sourceTile.centerYAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: streamButton.leadingAnchor, constant: -8),

            closeButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: sourceTile.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 26),
            streamButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            streamButton.centerYAnchor.constraint(equalTo: sourceTile.centerYAnchor),

            image.topAnchor.constraint(equalTo: sourceTile.bottomAnchor, constant: 12),
            image.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            image.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            image.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),

            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),

            statusDot.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            statusDot.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 8),
            statusLabel.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -10),
        ])

        rebuildStreamMenu()
        showHeader(symbol: "eye", title: "Live View", subtitle: "Waiting for your agent")
        updateControls()
    }

    func setTileIndex(_ index: Int, reposition: Bool) {
        tileIndex = index
        if reposition && window.isVisible {
            window.positionOnCurrentScreen(tileIndex: tileIndex)
        }
    }

    func updateAvailableStreams(_ streams: [PreviewStreamRecord]) {
        availableStreams = streams
        rebuildStreamMenu()
    }

    func setPinnedKey(_ key: PreviewStreamKey?) {
        pinnedKey = key
        window.title = key == nil ? "\(identity.label) Live View" : "\(identity.label) · Pinned"
        rebuildStreamMenu()
    }

    func show(record: PreviewStreamRecord?, streams: [PreviewStreamRecord]) {
        userDismissed = false
        availableStreams = streams
        rebuildStreamMenu()
        presentWindowIfNeeded()
        if let record {
            applyRecord(record, forceRestart: true)
        } else {
            showHeader(symbol: "eye", title: "Live View", subtitle: "Waiting for your agent")
            state = .standby
            image.clear()
            image.showEmptyState(.standby)
            updateStatus()
        }
    }

    func receiveUpdate(_ record: PreviewStreamRecord, streams: [PreviewStreamRecord], openIfHidden: Bool) {
        guard state != .closing else { return }
        availableStreams = streams
        if let pinnedKey, pinnedKey != record.key {
            rebuildStreamMenu()
            return
        }
        let changed = activeRecord?.key != record.key
        activeRecord = record
        rebuildStreamMenu()

        let shouldPresent = window.isVisible || (openIfHidden && !userDismissed)
        guard shouldPresent else { return }
        presentWindowIfNeeded()
        applyRecord(record, forceRestart: changed || state == .unavailable || state == .standby)
    }

    func activity(_ activity: DesktopActivity) {
        guard state != .closing, case .nativeWindow(let target, _) = activeRecord?.payload, state != .paused,
              activity.target.pid == UInt32(exactly: target.processId), activity.target.windowId == target.windowId,
              activity.bounds == target.bounds else { return }
        event = activity
        eventExpiry?.cancel()
        if !activity.phase.isThinking && !activity.phase.isApproach && !activity.phase.needsReadback {
            let restingPoint = activity.point
            eventExpiry = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled, let self, self.state != .closing, self.state != .paused else { return }
                let thinking = DesktopActivity.thinking(
                    activity.target,
                    bounds: activity.bounds,
                    point: restingPoint,
                    label: "Thinking…"
                )
                self.event = thinking
                self.image.updateCue(thinking)
                self.updateStatus()
            }
        }
        image.updateCue(activity)
        updateStatus()
    }

    func dismiss() {
        closingTask?.cancel()
        closingTask = nil
        stopCaptureOnly()
        userDismissed = true
        window.orderOut(nil)
        resetVisualStateAfterClose()
    }

    /// Gracefully ends the session or task on this visible panel: freezes capture, animates a vector
    /// closing glyph (checkmark tick, cancel dash, or failure cross) with optional task summary,
    /// then smoothly winds down and fades out the window before ordering out.
    func animateGracefulClose(
        summary: String? = nil,
        outcome: SessionCompletionOutcome = .completed,
        keepReadyForNextTask: Bool = false,
        completion: @escaping @MainActor () -> Void
    ) {
        guard window.isVisible, state != .closing else {
            dismiss()
            if keepReadyForNextTask { userDismissed = false }
            completion()
            return
        }

        closingTask?.cancel()
        stopCaptureOnly()
        state = .closing
        userDismissed = true
        setControlsEnabled(false)

        let closingAccent: NSColor
        let footerText: String
        switch outcome {
        case .completed:
            closingAccent = identity.accentColor
            footerText = "Session ended"
        case .cancelled:
            closingAccent = UseUIBrand.amber
            footerText = "Task cancelled"
        case .failed:
            closingAccent = UseUIBrand.coral
            footerText = "Task failed"
        }
        statusDot.color = closingAccent
        statusDot.pulsing = false
        statusLabel.textColor = UseUIBrand.paper
        statusLabel.stringValue = footerText

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let timings = SessionClosingTimings.resolve(reduceMotion: reduceMotion)
        let originalFrame = window.frame
        let targetFrame = reduceMotion ? originalFrame : PreviewTileLayout.windDownFrame(from: originalFrame)

        image.presentClosingTick(
            timings: timings,
            reduceMotion: reduceMotion,
            outcome: outcome,
            summary: summary,
            accent: closingAccent
        )

        closingTask = Task { [weak self] in
            if !reduceMotion && timings.pulseDelay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(timings.pulseDelay * 1000)))
                guard !Task.isCancelled else { return }
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
            }
            let remainingHold = max(0, timings.holdBeforeWindDown - (reduceMotion ? 0 : timings.pulseDelay))
            if remainingHold > 0 {
                try? await Task.sleep(for: .milliseconds(Int(remainingHold * 1000)))
            }
            guard !Task.isCancelled, let self else { return }

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = timings.windDownDuration
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)
                self.window.animator().alphaValue = 0.0
                if !reduceMotion {
                    self.window.animator().setFrame(targetFrame, display: true)
                }
            }, completionHandler: { [weak self] in
                DispatchQueue.main.async {
                    guard let self else {
                        completion()
                        return
                    }
                    self.window.orderOut(nil)
                    self.window.setFrame(originalFrame, display: false)
                    self.window.alphaValue = 1.0
                    self.resetVisualStateAfterClose()
                    if keepReadyForNextTask {
                        self.userDismissed = false
                    }
                    completion()
                }
            })
        }
    }

    private func setControlsEnabled(_ enabled: Bool) {
        streamButton.isEnabled = enabled
        duplicateButton.isEnabled = enabled
        updateControls()
    }

    /// Go to and Pause only apply once something is being watched.
    private func updateControls() {
        let watching = activeRecord != nil && state != .closing
        jumpButton.isEnabled = watching
        pauseButton.isEnabled = watching || state == .paused
    }

    private func showHeader(symbol: String, title: String, subtitle: String) {
        sourceIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        titleLabel.stringValue = title
        let session = identity.slot > 0 ? identity.label : nil
        subtitleLabel.stringValue = [session, subtitle.isEmpty ? nil : subtitle].compactMap { $0 }.joined(separator: " · ")
        subtitleLabel.isHidden = subtitleLabel.stringValue.isEmpty
    }

    private func resetVisualStateAfterClose() {
        closingTask = nil
        state = .standby
        window.alphaValue = 1.0
        setControlsEnabled(true)
        image.resetClosingOverlay()
    }

    func windowWillClose(_ notification: Notification) {
        stopCaptureOnly()
        userDismissed = true
        onClosed(self)
    }

    private func presentWindowIfNeeded() {
        guard !window.isVisible else { return }
        window.positionOnCurrentScreen(tileIndex: tileIndex)
        window.orderFrontRegardless()
        if let wid = UInt32(exactly: window.windowNumber) {
            registeredWindowID = wid
            _ = Self.interactiveWindowIDs.withLock { $0.insert(wid) }
        }
    }

    private func applyRecord(_ record: PreviewStreamRecord, forceRestart: Bool) {
        activeRecord = record
        switch record.payload {
        case .nativeWindow(let target, let title):
            applyNativeSource(target, title: title, restartCapture: forceRestart)
        case .browserTab(let browser):
            applyBrowserSource(browser)
        }
    }

    private func applyNativeSource(_ target: LivePreviewTarget, title: String, restartCapture: Bool) {
        browserCaptureTarget = nil
        let app = NSRunningApplication(processIdentifier: target.processId)?.localizedName ?? "Window"
        let windowTitle = title.isEmpty ? app : title
        showHeader(symbol: target.sheetBounds == nil ? "macwindow" : "macwindow.badge.plus",
                   title: target.sheetBounds == nil ? windowTitle : "\(windowTitle) · Dialog",
                   subtitle: app)
        jumpButton.toolTip = "Bring \(app) forward"
        updateControls()
        image.setAccessibilityLabel("Live view of \(windowTitle) in \(app)")
        image.hideBrowserCard()
        guard state != .paused, restartCapture else { return }
        beginCapture(target)
    }

    private func applyBrowserSource(_ browser: BrowserPreviewState) {
        clearActivity()
        let place = browser.dedicatedWindow ? "Agent window" : (browser.tabActive ? "Browser" : "Background tab")
        if let pages = browser.pages, !pages.isEmpty {
            showHeader(symbol: "doc.on.doc", title: "Background pages",
                       subtitle: pages.count == 1 ? "1 page" : "\(pages.count) pages")
        } else {
            showHeader(symbol: "globe", title: browser.title.isEmpty ? browser.label : browser.title,
                       subtitle: [shortHost(browser.url), place].compactMap { $0 }.joined(separator: " · "))
        }
        jumpButton.toolTip = browser.tabId != nil ? "Bring the tab forward" : "Bring the browser forward"
        updateControls()
        image.setAccessibilityLabel("Browser live view: \(browser.title)")

        guard state != .paused else { return }
        state = .live

        // Stream true 15 FPS GPU-accelerated live video directly from the active/dedicated
        // Chrome window via ScreenCaptureKit (captures unfocused windows too, including stage.js's
        // live cursor, thinking aura, scroll icon, and prompt capsule).
        if browser.pages == nil, let liveTarget = resolveChromiumLiveTarget(for: browser) {
            image.hideBrowserCard()
            if browserCaptureTarget != liveTarget {
                browserCaptureTarget = liveTarget
                beginBrowserLiveCapture(liveTarget, fallback: browser)
            }
            updateBrowserStatus(browser)
            return
        }

        browserCaptureTarget = nil
        capture.stop()
        if let data = browser.frameData, let cgImage = decodeCGImage(from: data) {
            image.presentBrowserFrame(
                cgImage,
                tabId: browser.tabId,
                normalizedPoint: browser.normalizedPoint,
                actionKind: browser.actionKind,
                scrollDirection: browser.scrollDirection,
                prompt: browser.label,
                isThinking: browser.phase == "active" || browser.actionKind == "snapshot"
            )
        } else if let tabId = browser.tabId, image.hasBrowserFrame(forTabId: tabId), browser.pages == nil {
            image.updateBrowserOverlay(
                normalizedPoint: browser.normalizedPoint,
                actionKind: browser.actionKind,
                scrollDirection: browser.scrollDirection,
                prompt: browser.label,
                isThinking: browser.phase == "active" || browser.actionKind == "snapshot" || browser.actionKind != "click"
            )
        } else {
            image.presentBrowserActivityCard(browser)
        }
        updateBrowserStatus(browser)
    }

    private func beginBrowserLiveCapture(_ target: LivePreviewTarget, fallback: BrowserPreviewState) {
        capture.follow(target) { [weak self] frame, viewport in
            guard let self, self.browserCaptureTarget == target, self.state != .paused else { return }
            self.image.present(frame, viewport: viewport, cue: nil)
            if self.state != .live {
                self.state = .live
            }
        } onUnavailable: { [weak self] in
            guard let self, self.browserCaptureTarget == target, self.state != .paused else { return }
            self.browserCaptureTarget = nil
            if let data = fallback.frameData, let cgImage = self.decodeCGImage(from: data) {
                self.image.presentBrowserFrame(
                    cgImage,
                    tabId: fallback.tabId,
                    normalizedPoint: fallback.normalizedPoint,
                    actionKind: fallback.actionKind,
                    scrollDirection: fallback.scrollDirection,
                    prompt: fallback.label,
                    isThinking: true
                )
            } else {
                self.image.presentBrowserActivityCard(fallback)
            }
        }
    }

    private func resolveChromiumLiveTarget(for browser: BrowserPreviewState) -> LivePreviewTarget? {
        guard (browser.tabActive || browser.dedicatedWindow),
              #available(macOS 14.2, *),
              CGPreflightScreenCaptureAccess() else { return nil }

        let chromiumBundleIds = [
            "com.google.Chrome",
            "com.brave.Browser",
            "com.microsoft.edgemac",
            "org.chromium.Chromium",
            "company.thebrowser.Browser",
        ]
        var chromiumPIDs = Set<UInt32>()
        for bid in chromiumBundleIds {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) where app.processIdentifier > 0 {
                chromiumPIDs.insert(UInt32(app.processIdentifier))
            }
        }
        guard !chromiumPIDs.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        struct Candidate {
            let pid: Int32
            let windowId: UInt32
            let title: String
            let bounds: Rect
        }
        var candidates: [Candidate] = []
        for row in windows {
            guard let pid = row[kCGWindowOwnerPID as String] as? UInt32,
                  chromiumPIDs.contains(pid),
                  let wid = row[kCGWindowNumber as String] as? UInt32,
                  let layer = row[kCGWindowLayer as String] as? Int, layer == 0,
                  let b = row[kCGWindowBounds as String] as? [String: Double],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
                  w >= 200, h >= 180 else { continue }
            let title = row[kCGWindowName as String] as? String ?? ""
            candidates.append(Candidate(
                pid: Int32(pid),
                windowId: wid,
                title: title,
                bounds: Rect(x: x, y: y, width: w, height: h)
            ))
        }
        guard !candidates.isEmpty else { return nil }

        // 1. Exact/near-exact window bounds match (pixel-accurate even mid-navigation).
        if let want = browser.windowBounds {
            if let match = candidates.first(where: {
                abs($0.bounds.x - want.x) <= 4 &&
                abs($0.bounds.y - want.y) <= 4 &&
                abs($0.bounds.width - want.width) <= 4 &&
                abs($0.bounds.height - want.height) <= 4
            }) {
                return LivePreviewTarget(processId: match.pid, windowId: match.windowId, bounds: match.bounds, sheetBounds: nil)
            }
        }

        // 2. Active tab title match against macOS Chromium window title.
        let cleanTitle = browser.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty, cleanTitle != "Chrome" {
            if let exact = candidates.first(where: { $0.title == cleanTitle }) {
                return LivePreviewTarget(processId: exact.pid, windowId: exact.windowId, bounds: exact.bounds, sheetBounds: nil)
            }
            if let partial = candidates.first(where: { !$0.title.isEmpty && ($0.title.contains(cleanTitle) || cleanTitle.contains($0.title)) }) {
                return LivePreviewTarget(processId: partial.pid, windowId: partial.windowId, bounds: partial.bounds, sheetBounds: nil)
            }
        }
        return nil
    }

    private func stopCaptureOnly() {
        if let wid = registeredWindowID {
            _ = Self.interactiveWindowIDs.withLock { $0.remove(wid) }
            registeredWindowID = nil
        }
        browserCaptureTarget = nil
        capture.stop()
        clearActivity()
    }

    private func rebuildStreamMenu() {
        let pinned = pinnedKey.flatMap { key in availableStreams.first { $0.key == key } }
        let name = pinned?.displayName ?? "Latest"
        streamButton.title = name.count > 20 ? String(name.prefix(19)) + "…" : name
    }

    @objc private func showStreamMenu() {
        let menu = NSMenu()
        let latest = NSMenuItem(title: "Follow latest", action: #selector(streamChosen(_:)), keyEquivalent: "")
        latest.target = self
        latest.state = pinnedKey == nil ? .on : .off
        menu.addItem(latest)
        if !availableStreams.isEmpty { menu.addItem(.separator()) }
        for (index, record) in availableStreams.enumerated() {
            let item = NSMenuItem(title: record.displayName, action: #selector(streamChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index + 1
            item.state = pinnedKey == record.key ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: streamButton)
    }

    @objc private func streamChosen(_ item: NSMenuItem) {
        let selectedKey = item.tag > 0 && item.tag - 1 < availableStreams.count ? availableStreams[item.tag - 1].key : nil
        setPinnedKey(selectedKey)
        onSelectStream(self, selectedKey)
    }

    @objc private func closeClicked() {
        window.performClose(nil)
    }

    @objc private func duplicateClicked() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onDuplicate(currentStreamKey)
    }

    @objc private func jumpToTarget() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        switch activeRecord?.payload {
        case .nativeWindow(let target, _):
            NSRunningApplication(processIdentifier: target.processId)?.activate(options: [])
        case .browserTab(let browser):
            if let tabId = browser.tabId {
                BrowserBridgeControl.send(action: "focusTab", params: ["tabId": tabId])
            }
            let chromiumBundleIds = [
                "com.google.Chrome",
                "com.brave.Browser",
                "com.microsoft.edgemac",
                "org.chromium.Chromium",
                "company.thebrowser.Browser",
            ]
            for bid in chromiumBundleIds {
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                    app.activate(options: [])
                    break
                }
            }
        case .none:
            break
        }
    }

    @objc private func togglePause() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        if state == .paused {
            pauseButton.symbolName = "pause.fill"
            pauseButton.toolTip = "Pause"
            pauseButton.setAccessibilityLabel("Pause live view")
            state = .standby
            if let record = activeRecord {
                applyRecord(record, forceRestart: true)
            } else {
                updateStatus()
            }
        } else {
            capture.stop()
            state = .paused
            pauseButton.symbolName = "play.fill"
            pauseButton.toolTip = "Resume"
            pauseButton.setAccessibilityLabel("Resume live view")
            clearActivity()
            image.clear()
            image.showEmptyState(.paused)
            updateStatus()
        }
    }

    private func beginCapture(_ target: LivePreviewTarget) {
        state = .connecting
        updateStatus()
        image.clear()
        image.showEmptyState(.connecting)
        capture.follow(target) { [weak self] frame, viewport in
            guard let self, case .nativeWindow(let current, _) = self.activeRecord?.payload,
                  current == target, self.state != .paused else { return }
            self.image.present(frame, viewport: viewport, cue: self.event)
            if self.state != .live {
                self.state = .live
                self.updateStatus()
            }
        } onUnavailable: { [weak self] in
            guard let self, case .nativeWindow(let current, _) = self.activeRecord?.payload,
                  current == target, self.state != .paused else { return }
            self.state = .unavailable
            self.clearActivity()
            self.image.clear()
            self.image.showEmptyState(.unavailable)
            self.updateStatus()
        }
    }

    private func clearActivity() {
        eventExpiry?.cancel()
        eventExpiry = nil
        event = nil
        image.updateCue(nil)
        if case .nativeWindow = activeRecord?.payload { updateStatus() }
    }

    private func updateBrowserStatus(_ browser: BrowserPreviewState) {
        let accent: NSColor
        switch browser.phase {
        case "error": accent = UseUIBrand.coral
        case "paused": accent = UseUIBrand.amber
        default: accent = identity.accentColor
        }
        statusDot.color = accent
        statusDot.pulsing = browser.phase == "active"
        statusLabel.textColor = UseUIBrand.paper
        statusLabel.stringValue = browser.label
        image.setLive(true)
    }

    private func updateStatus() {
        let accent: NSColor
        let status: String
        switch state {
        case .standby:
            status = "Idle"
            accent = UseUIInterface.fogDim
        case .connecting:
            status = "Connecting…"
            accent = UseUIInterface.fog
        case .live:
            if let event {
                status = event.pillText
                accent = event.phase == .skipped ? UseUIBrand.coral : (event.isForeground ? UseUIBrand.amber : identity.accentColor)
            } else {
                status = "Live"
                accent = identity.accentColor
            }
        case .unavailable:
            status = "Window unavailable"
            accent = UseUIBrand.coral
        case .paused:
            status = "Paused"
            accent = UseUIBrand.amber
        case .closing:
            status = "Session ended"
            accent = identity.accentColor
        }
        statusDot.color = accent
        statusDot.pulsing = state == .live || state == .connecting
        statusLabel.textColor = state == .standby ? UseUIInterface.fog : UseUIBrand.paper
        if status != statusLabel.stringValue { statusLabel.stringValue = status }
        image.setLive(state == .live)
        updateControls()
    }

    private func decodeCGImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private func shortHost(_ url: String?) -> String? {
        guard let url, let parsed = URL(string: url), let host = parsed.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

private final class PreviewWindow: NSPanel {
    override var canBecomeMain: Bool { false }

    init(title: String) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 432, height: 332),
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        // The title stays for Mission Control and VoiceOver; the panel draws its own header and close button.
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        isMovableByWindowBackground = true
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = UseUIInterface.surface
        minSize = NSSize(width: 320, height: 240)
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    func positionOnCurrentScreen(tileIndex: Int) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let topLeft = PreviewTileLayout.topLeftPoint(forTileIndex: tileIndex, panelSize: frame.size, in: area)
        setFrameTopLeftPoint(topLeft)
    }
}

private final class PreviewImageView: NSView {
    private let accentColor: NSColor
    private let sessionLabel: String?
    private let contents = CALayer()
    private let markerGroup = CALayer()
    private let markerOrbit = CAShapeLayer()
    private let marker = CAShapeLayer()
    private let markerScrollGroup = CALayer()
    private let markerScrollBody = CAShapeLayer()
    private let markerScrollWheel = CAShapeLayer()
    private let markerScrollChevron = CAShapeLayer()
    private let markerPill = CALayer()
    private let markerPillDot = CAShapeLayer()
    private let markerPillText = CATextLayer()
    private let ripple = CAShapeLayer()

    private let cardStack = NSStackView()
    private let cardHeader = NSTextField(labelWithString: "")
    private let cardSubhead = NSTextField(labelWithString: "")
    private let cardRows = NSStackView()

    private let emptyBadge = FilledView(color: UseUIInterface.raised, radius: 20)
    private let emptyIcon = UseUIInterface.symbol("eye", size: 15, color: UseUIInterface.fog)
    private let emptyTitle = UseUIInterface.label("", size: 13, weight: .semibold)
    private let emptyDetail = NSTextField(wrappingLabelWithString: "")
    private lazy var emptyStack = NSStackView(views: [emptyBadge, emptyTitle, emptyDetail])

    private let closingOverlay = NSView()
    private let closingBadge = NSView()
    private let closingBadgeLayer = CALayer()
    private let closingPulseRing = CAShapeLayer()
    private let closingCircle = CAShapeLayer()
    private let closingCheckmark = CAShapeLayer()
    private let closingTitle = NSTextField(labelWithString: "Session complete")
    private let closingSubtitle = NSTextField(labelWithString: "Closing Live View…")

    private var viewport: CGRect?
    private var pixelSize = CGSize.zero
    private var currentCue: DesktopActivity?
    private var lastNativePoint: CGPoint?
    private var lastBrowserPoint: CGPoint?
    private var lastBrowserFrameTabId: Int?

    init(accentColor: NSColor = UseUIBrand.mint, sessionLabel: String? = nil) {
        self.accentColor = accentColor
        self.sessionLabel = sessionLabel
        super.init(frame: .zero)
        if let sessionLabel, !sessionLabel.isEmpty {
            closingTitle.stringValue = "\(sessionLabel) complete"
        }
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 11.0 / 255.0, green: 20.0 / 255.0, blue: 32.0 / 255.0, alpha: 1).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = UseUIInterface.line.cgColor
        layer?.masksToBounds = true
        layer?.addSublayer(contents)
        layer?.addSublayer(ripple)
        layer?.addSublayer(markerGroup)
        contents.contentsGravity = .resizeAspect
        contents.minificationFilter = .linear

        ripple.fillColor = nil
        ripple.strokeColor = accentColor.cgColor
        ripple.lineWidth = 1.6
        ripple.opacity = 0
        ripple.bounds = CGRect(x: -10, y: -10, width: 20, height: 20)
        ripple.path = CGPath(ellipseIn: CGRect(x: -7, y: -7, width: 14, height: 14), transform: nil)

        markerGroup.anchorPoint = .zero
        markerGroup.bounds = .zero
        markerGroup.isHidden = true

        markerOrbit.bounds = CGRect(x: -12, y: -12, width: 24, height: 24)
        markerOrbit.path = UseUIBrand.thinkingOrbitPath(radius: 10.0)
        markerOrbit.fillColor = nil
        markerOrbit.strokeColor = accentColor.withAlphaComponent(0.92).cgColor
        markerOrbit.lineWidth = 1.5
        markerOrbit.lineCap = .round
        markerOrbit.opacity = 0

        marker.anchorPoint = .zero
        marker.bounds = .zero
        marker.lineJoin = .round
        marker.fillColor = accentColor.cgColor
        marker.strokeColor = UseUIBrand.ink.cgColor

        markerScrollGroup.anchorPoint = .zero
        markerScrollGroup.bounds = .zero
        markerScrollGroup.isHidden = true
        markerScrollBody.path = UseUIBrand.scrollMouseBodyPath(scale: 0.72)
        markerScrollBody.fillColor = UseUIBrand.ink.cgColor
        markerScrollBody.strokeColor = accentColor.cgColor
        markerScrollBody.lineWidth = 1.5
        markerScrollWheel.path = UseUIBrand.scrollWheelPillPath(scale: 0.72)
        markerScrollWheel.fillColor = accentColor.cgColor
        markerScrollChevron.fillColor = nil
        markerScrollChevron.strokeColor = accentColor.cgColor
        markerScrollChevron.lineWidth = 1.5
        markerScrollChevron.lineCap = .round
        markerScrollChevron.lineJoin = .round
        markerScrollGroup.addSublayer(markerScrollBody)
        markerScrollGroup.addSublayer(markerScrollWheel)
        markerScrollGroup.addSublayer(markerScrollChevron)

        let backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
        markerPill.backgroundColor = UseUIBrand.ink.withAlphaComponent(0.90).cgColor
        markerPill.cornerRadius = 9.5
        markerPill.borderWidth = 1.0
        markerPill.borderColor = accentColor.withAlphaComponent(0.55).cgColor
        markerPill.shadowColor = UseUIBrand.ink.cgColor
        markerPill.shadowOpacity = 0.35
        markerPill.shadowRadius = 6
        markerPill.shadowOffset = CGSize(width: 0, height: -2)
        markerPill.isHidden = true

        markerPillDot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 5, height: 5), transform: nil)
        markerPillDot.fillColor = accentColor.cgColor

        markerPillText.contentsScale = backingScale
        markerPillText.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        markerPillText.fontSize = 9.5
        markerPillText.foregroundColor = UseUIBrand.paper.cgColor
        markerPillText.truncationMode = .end
        markerPillText.alignmentMode = .left

        markerPill.addSublayer(markerPillDot)
        markerPill.addSublayer(markerPillText)

        markerGroup.addSublayer(markerOrbit)
        markerGroup.addSublayer(marker)
        markerGroup.addSublayer(markerScrollGroup)
        markerGroup.addSublayer(markerPill)

        cardHeader.font = .systemFont(ofSize: 13, weight: .semibold)
        cardHeader.textColor = UseUIBrand.paper
        cardHeader.lineBreakMode = .byTruncatingTail

        cardSubhead.font = .systemFont(ofSize: 11.5)
        cardSubhead.textColor = UseUIInterface.fog
        cardSubhead.lineBreakMode = .byTruncatingMiddle

        cardRows.orientation = .vertical
        cardRows.alignment = .leading
        cardRows.spacing = 2

        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 2
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [cardHeader, cardSubhead, cardRows] {
            cardStack.addArrangedSubview(sub)
        }
        cardStack.setCustomSpacing(12, after: cardSubhead)
        cardStack.isHidden = true
        addSubview(cardStack)

        emptyIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyBadge.addSubview(emptyIcon)
        emptyTitle.alignment = .center
        emptyDetail.font = .systemFont(ofSize: 11.5)
        emptyDetail.textColor = UseUIInterface.fog
        emptyDetail.alignment = .center
        emptyDetail.preferredMaxLayoutWidth = 260
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 4
        emptyStack.setCustomSpacing(12, after: emptyBadge)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStack.isHidden = true
        addSubview(emptyStack)

        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            cardStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            cardStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            cardStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -12),
            cardRows.widthAnchor.constraint(equalTo: cardStack.widthAnchor),

            emptyBadge.widthAnchor.constraint(equalToConstant: 40),
            emptyBadge.heightAnchor.constraint(equalToConstant: 40),
            emptyIcon.centerXAnchor.constraint(equalTo: emptyBadge.centerXAnchor),
            emptyIcon.centerYAnchor.constraint(equalTo: emptyBadge.centerYAnchor),
            emptyStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
        ])

        setupClosingOverlay()
        setAccessibilityRole(.image)
        setAccessibilityElement(false)
    }

    private func setupClosingOverlay() {
        closingOverlay.wantsLayer = true
        closingOverlay.layer?.backgroundColor = NSColor(srgbRed: 11.0 / 255.0, green: 20.0 / 255.0, blue: 32.0 / 255.0, alpha: 0.84).cgColor
        closingOverlay.isHidden = true
        closingOverlay.translatesAutoresizingMaskIntoConstraints = false

        closingBadge.wantsLayer = true
        closingBadge.translatesAutoresizingMaskIntoConstraints = false

        let badgeRect = CGRect(x: 4, y: 4, width: 50, height: 50)
        let circlePath = CGPath(ellipseIn: badgeRect, transform: nil)

        closingPulseRing.frame = CGRect(x: 0, y: 0, width: 58, height: 58)
        closingPulseRing.path = circlePath
        closingPulseRing.fillColor = nil
        closingPulseRing.strokeColor = accentColor.cgColor
        closingPulseRing.lineWidth = 2.0
        closingPulseRing.opacity = 0

        closingCircle.frame = CGRect(x: 0, y: 0, width: 58, height: 58)
        closingCircle.path = circlePath
        closingCircle.fillColor = accentColor.withAlphaComponent(0.14).cgColor
        closingCircle.strokeColor = accentColor.cgColor
        closingCircle.lineWidth = 2.5
        closingCircle.lineCap = .round
        closingCircle.strokeEnd = 0

        let tickPath = CGMutablePath()
        tickPath.move(to: CGPoint(x: 18.0, y: 29.0))
        tickPath.addLine(to: CGPoint(x: 25.5, y: 21.5))
        tickPath.addLine(to: CGPoint(x: 40.5, y: 37.5))

        closingCheckmark.frame = CGRect(x: 0, y: 0, width: 58, height: 58)
        closingCheckmark.path = tickPath
        closingCheckmark.fillColor = nil
        closingCheckmark.strokeColor = accentColor.cgColor
        closingCheckmark.lineWidth = 3.2
        closingCheckmark.lineCap = .round
        closingCheckmark.lineJoin = .round
        closingCheckmark.strokeEnd = 0

        closingBadgeLayer.frame = CGRect(x: 0, y: 0, width: 58, height: 58)
        closingBadgeLayer.addSublayer(closingPulseRing)
        closingBadgeLayer.addSublayer(closingCircle)
        closingBadgeLayer.addSublayer(closingCheckmark)
        closingBadge.layer?.addSublayer(closingBadgeLayer)

        closingTitle.font = .systemFont(ofSize: 13.5, weight: .semibold)
        closingTitle.textColor = UseUIBrand.paper
        closingTitle.alignment = .center
        closingTitle.translatesAutoresizingMaskIntoConstraints = false

        closingSubtitle.font = .systemFont(ofSize: 11)
        closingSubtitle.textColor = UseUIBrand.paper.withAlphaComponent(0.68)
        closingSubtitle.alignment = .center
        closingSubtitle.lineBreakMode = .byTruncatingTail
        closingSubtitle.maximumNumberOfLines = 2
        closingSubtitle.translatesAutoresizingMaskIntoConstraints = false

        let centerStack = NSStackView(views: [closingBadge, closingTitle, closingSubtitle])
        centerStack.orientation = .vertical
        centerStack.alignment = .centerX
        centerStack.spacing = 6
        centerStack.setCustomSpacing(3, after: closingTitle)
        centerStack.translatesAutoresizingMaskIntoConstraints = false

        closingOverlay.addSubview(centerStack)
        addSubview(closingOverlay)

        NSLayoutConstraint.activate([
            closingOverlay.topAnchor.constraint(equalTo: topAnchor),
            closingOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            closingOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            closingOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),

            closingBadge.widthAnchor.constraint(equalToConstant: 58),
            closingBadge.heightAnchor.constraint(equalToConstant: 58),

            centerStack.centerXAnchor.constraint(equalTo: closingOverlay.centerXAnchor),
            centerStack.centerYAnchor.constraint(equalTo: closingOverlay.centerYAnchor),
            centerStack.leadingAnchor.constraint(greaterThanOrEqualTo: closingOverlay.leadingAnchor, constant: 20),
            centerStack.trailingAnchor.constraint(lessThanOrEqualTo: closingOverlay.trailingAnchor, constant: -20),
        ])
    }

    private static func glyphPath(for outcome: SessionCompletionOutcome) -> CGPath {
        let p = CGMutablePath()
        switch outcome {
        case .completed:
            p.move(to: CGPoint(x: 18.0, y: 29.0))
            p.addLine(to: CGPoint(x: 25.5, y: 21.5))
            p.addLine(to: CGPoint(x: 40.5, y: 37.5))
        case .cancelled:
            p.move(to: CGPoint(x: 19.0, y: 29.0))
            p.addLine(to: CGPoint(x: 39.0, y: 29.0))
        case .failed:
            p.move(to: CGPoint(x: 20.5, y: 37.5))
            p.addLine(to: CGPoint(x: 37.5, y: 20.5))
            p.move(to: CGPoint(x: 37.5, y: 37.5))
            p.addLine(to: CGPoint(x: 20.5, y: 20.5))
        }
        return p
    }

    func presentClosingTick(
        timings: SessionClosingTimings,
        reduceMotion: Bool,
        outcome: SessionCompletionOutcome = .completed,
        summary: String? = nil,
        accent: NSColor? = nil
    ) {
        let color = accent ?? accentColor
        let titleText: String
        switch outcome {
        case .completed:
            titleText = sessionLabel.map { "\($0) complete" } ?? "Session complete"
        case .cancelled:
            titleText = sessionLabel.map { "\($0) cancelled" } ?? "Task cancelled"
        case .failed:
            titleText = sessionLabel.map { "\($0) failed" } ?? "Task failed"
        }
        closingTitle.stringValue = titleText
        let trimmedSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedSummary, !trimmedSummary.isEmpty,
           trimmedSummary.caseInsensitiveCompare(titleText) != .orderedSame,
           trimmedSummary.caseInsensitiveCompare("Session complete") != .orderedSame {
            closingSubtitle.stringValue = trimmedSummary
        } else {
            closingSubtitle.stringValue = "Closing Live View…"
        }

        markerGroup.removeAllAnimations()
        markerOrbit.removeAllAnimations()
        ripple.removeAllAnimations()
        markerGroup.isHidden = true
        closingCircle.removeAllAnimations()
        closingCheckmark.removeAllAnimations()
        closingPulseRing.removeAllAnimations()
        closingBadgeLayer.removeAllAnimations()
        closingOverlay.layer?.removeAllAnimations()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        closingPulseRing.strokeColor = color.cgColor
        closingCircle.fillColor = color.withAlphaComponent(0.14).cgColor
        closingCircle.strokeColor = color.cgColor
        closingCheckmark.strokeColor = color.cgColor
        closingCheckmark.path = Self.glyphPath(for: outcome)
        CATransaction.commit()

        closingOverlay.isHidden = false

        if reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            closingOverlay.layer?.opacity = 1.0
            closingCircle.strokeEnd = 1.0
            closingCheckmark.strokeEnd = 1.0
            closingPulseRing.opacity = 0
            CATransaction.commit()
            return
        }

        let now = CACurrentMediaTime()
        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        // Smooth scrim fade-in
        closingOverlay.layer?.opacity = 1.0
        let scrimFade = CABasicAnimation(keyPath: "opacity")
        scrimFade.fromValue = 0.0
        scrimFade.toValue = 1.0
        scrimFade.duration = 0.16
        scrimFade.timingFunction = easeOut
        closingOverlay.layer?.add(scrimFade, forKey: "scrimFade")

        // Subtle centered spring scale-in on the badge layer (anchorPoint = 0.5, 0.5)
        let badgeScale = CABasicAnimation(keyPath: "transform.scale")
        badgeScale.fromValue = 0.84
        badgeScale.toValue = 1.0
        badgeScale.duration = timings.ringDuration
        badgeScale.timingFunction = easeOut
        closingBadgeLayer.add(badgeScale, forKey: "badgeScale")

        // Draw outer ring around the tick
        closingCircle.strokeEnd = 1.0
        let ringDraw = CABasicAnimation(keyPath: "strokeEnd")
        ringDraw.fromValue = 0.0
        ringDraw.toValue = 1.0
        ringDraw.duration = timings.ringDuration
        ringDraw.timingFunction = easeOut
        closingCircle.add(ringDraw, forKey: "ringDraw")

        // Draw checkmark tick stroke
        closingCheckmark.strokeEnd = 1.0
        let tickDraw = CABasicAnimation(keyPath: "strokeEnd")
        tickDraw.fromValue = 0.0
        tickDraw.toValue = 1.0
        tickDraw.beginTime = now + timings.tickDelay
        tickDraw.duration = timings.tickDuration
        tickDraw.fillMode = .backwards
        tickDraw.timingFunction = easeOut
        closingCheckmark.add(tickDraw, forKey: "tickDraw")

        // Subtle expanding completion pulse when the tick finishes
        let pulseScale = CABasicAnimation(keyPath: "transform.scale")
        pulseScale.fromValue = 1.0
        pulseScale.toValue = 1.48
        let pulseFade = CABasicAnimation(keyPath: "opacity")
        pulseFade.fromValue = 0.58
        pulseFade.toValue = 0.0
        let pulseGroup = CAAnimationGroup()
        pulseGroup.animations = [pulseScale, pulseFade]
        pulseGroup.beginTime = now + timings.pulseDelay
        pulseGroup.duration = timings.pulseDuration
        pulseGroup.timingFunction = easeOut
        closingPulseRing.add(pulseGroup, forKey: "closingPulse")
    }

    func resetClosingOverlay() {
        closingCircle.removeAllAnimations()
        closingCheckmark.removeAllAnimations()
        closingPulseRing.removeAllAnimations()
        closingBadgeLayer.removeAllAnimations()
        closingOverlay.layer?.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        closingCircle.strokeEnd = 0
        closingCheckmark.strokeEnd = 0
        closingPulseRing.opacity = 0
        closingOverlay.isHidden = true
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contents.frame = bounds
        CATransaction.commit()
        updateMarker(animate: false)
    }

    enum EmptyState {
        case standby, connecting, paused, unavailable

        var content: (symbol: String, title: String, detail: String) {
            switch self {
            case .standby: ("eye", "Ready when your agent is", "Live View follows the window or tab your agent is working in.")
            case .connecting: ("dot.radiowaves.left.and.right", "Connecting…", "")
            case .paused: ("pause", "Paused", "Your agent keeps working. Resume to watch again.")
            case .unavailable: ("eye.slash", "Window unavailable", "It may have closed, or Screen Recording is off for UseUI.")
            }
        }
    }

    func hideBrowserCard() {
        cardStack.isHidden = true
        emptyStack.isHidden = true
        contents.opacity = 1.0
    }

    func showEmptyState(_ empty: EmptyState) {
        let (symbol, title, detail) = empty.content
        emptyIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        emptyTitle.stringValue = title
        emptyDetail.stringValue = detail
        emptyDetail.isHidden = detail.isEmpty
        cardStack.isHidden = true
        emptyStack.isHidden = false
    }

    /// Outlines the frame in the session colour while it shows live pixels.
    func setLive(_ live: Bool) {
        layer?.borderColor = (live ? accentColor.withAlphaComponent(0.45) : UseUIInterface.line).cgColor
    }

    func presentBrowserActivityCard(_ browser: BrowserPreviewState) {
        clearRows()
        markerGroup.isHidden = true
        emptyStack.isHidden = true
        contents.opacity = 0

        if let pages = browser.pages, !pages.isEmpty {
            let done = pages.filter { $0.ok != nil }.count
            cardHeader.stringValue = "\(done) of \(pages.count) read"
            cardSubhead.stringValue = "In background tabs, without taking focus"
            for page in pages.prefix(6) {
                let outcome: String
                let color: NSColor
                switch page.ok {
                case false?:
                    (outcome, color) = ("Failed", UseUIBrand.coral)
                case nil:
                    (outcome, color) = ("Reading…", UseUIBrand.amber)
                case true?:
                    let seconds = Double(page.elapsedMs ?? 0) / 1000
                    (outcome, color) = (seconds > 0 ? String(format: "%.1fs", seconds) : "Done", accentColor)
                }
                let row = pageRow(shortPathOrTitle(page), outcome: outcome, color: color)
                cardRows.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: cardRows.widthAnchor).isActive = true
            }
        } else {
            cardHeader.stringValue = browser.title.isEmpty ? browser.label : browser.title
            cardSubhead.stringValue = browser.url ?? "Background tab"
            if let snippet = browser.snippet, !snippet.isEmpty {
                let body = NSTextField(wrappingLabelWithString: snippet)
                body.font = .systemFont(ofSize: 12)
                body.textColor = UseUIBrand.paper.withAlphaComponent(0.84)
                body.maximumNumberOfLines = 5
                body.lineBreakMode = .byTruncatingTail
                cardRows.addArrangedSubview(body)
            } else {
                cardRows.addArrangedSubview(UseUIInterface.label(browser.label, size: 12, weight: .medium, color: accentColor))
            }
        }
        cardStack.isHidden = false
    }

    private func pageRow(_ title: String, outcome: String, color: NSColor) -> NSView {
        let dot = FilledView(color: color, radius: 3)
        dot.translatesAutoresizingMaskIntoConstraints = false
        let name = UseUIInterface.label(title, size: 12)
        let result = UseUIInterface.label(outcome, size: 11.5, weight: .medium, color: color == accentColor ? UseUIInterface.fog : color)
        result.setContentCompressionResistancePriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [dot, name, spacer, result])
        row.spacing = 8
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])
        return row
    }

    func present(_ image: CGImage, viewport: CGRect, cue: DesktopActivity?) {
        hideBrowserCard()
        let size = CGSize(width: image.width, height: image.height)
        let geometryChanged = self.viewport != viewport || pixelSize != size
        self.viewport = viewport
        pixelSize = size
        if geometryChanged { setAccessibilityElement(true) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contents.contents = image
        contents.opacity = 1.0
        CATransaction.commit()

        if geometryChanged {
            currentCue = cue
            updateMarker(animate: false)
        }
    }

    func hasBrowserFrame(forTabId tabId: Int) -> Bool {
        lastBrowserFrameTabId == tabId && contents.contents != nil && pixelSize.width > 0 && pixelSize.height > 0
    }

    func updateBrowserOverlay(
        normalizedPoint: CGPoint?,
        actionKind: String?,
        scrollDirection: ScrollDirection? = nil,
        prompt: String? = nil,
        isThinking: Bool = true
    ) {
        hideBrowserCard()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contents.opacity = 1.0
        markerGroup.removeAllAnimations()
        markerOrbit.removeAllAnimations()
        if let pt = normalizedPoint {
            lastBrowserPoint = pt
        }
        let effectivePoint = normalizedPoint ?? lastBrowserPoint ?? CGPoint(x: 0.54, y: 0.44)
        if pixelSize.width > 0, pixelSize.height > 0, !bounds.isEmpty {
            let scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
            let width = pixelSize.width * scale
            let height = pixelSize.height * scale
            let left = bounds.midX - width / 2
            let bottom = bounds.midY - height / 2
            let tip = CGPoint(x: left + width * effectivePoint.x, y: bottom + height * (1.0 - effectivePoint.y))
            let isScrolling = actionKind == "scroll"
            let isWriting = actionKind == "type"
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

            applyMarkerVisuals(
                tip: tip,
                accent: accentColor,
                isScrolling: isScrolling,
                scrollDirection: scrollDirection ?? .down,
                isWriting: isWriting,
                isThinking: isThinking && !isScrolling,
                prompt: prompt,
                highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                reduceMotion: reduceMotion
            )
        }
        CATransaction.commit()
    }

    func presentBrowserFrame(
        _ image: CGImage,
        tabId: Int? = nil,
        normalizedPoint: CGPoint?,
        actionKind: String?,
        scrollDirection: ScrollDirection? = nil,
        prompt: String? = nil,
        isThinking: Bool = false
    ) {
        hideBrowserCard()
        let size = CGSize(width: image.width, height: image.height)
        self.viewport = nil
        self.pixelSize = size
        self.currentCue = nil
        self.lastBrowserFrameTabId = tabId
        setAccessibilityElement(true)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contents.contents = image
        contents.opacity = 1.0
        markerGroup.removeAllAnimations()
        markerOrbit.removeAllAnimations()

        if let pt = normalizedPoint {
            lastBrowserPoint = pt
        }
        let effectivePoint = normalizedPoint ?? lastBrowserPoint ?? CGPoint(x: 0.54, y: 0.44)
        if size.width > 0, size.height > 0, !bounds.isEmpty {
            let pt = effectivePoint
            let scale = min(bounds.width / size.width, bounds.height / size.height)
            let width = size.width * scale
            let height = size.height * scale
            let left = bounds.midX - width / 2
            let bottom = bounds.midY - height / 2
            let tip = CGPoint(x: left + width * pt.x, y: bottom + height * (1.0 - pt.y))
            let isScrolling = actionKind == "scroll"
            let isWriting = actionKind == "type"
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let showThinking = !isScrolling && (isThinking || actionKind != "click")

            applyMarkerVisuals(
                tip: tip,
                accent: accentColor,
                isScrolling: isScrolling,
                scrollDirection: scrollDirection ?? .down,
                isWriting: isWriting,
                isThinking: showThinking,
                prompt: prompt,
                highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                reduceMotion: reduceMotion
            )
            if actionKind == "click", !reduceMotion {
                triggerRipple(at: tip, color: accentColor)
            }
        } else {
            markerGroup.isHidden = true
        }
        CATransaction.commit()
    }

    func clear() {
        viewport = nil
        pixelSize = .zero
        currentCue = nil
        lastNativePoint = nil
        lastBrowserPoint = nil
        lastBrowserFrameTabId = nil
        setAccessibilityElement(false)
        hideBrowserCard()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contents.contents = nil
        markerGroup.removeAllAnimations()
        markerOrbit.removeAllAnimations()
        ripple.removeAllAnimations()
        markerGroup.isHidden = true
        CATransaction.commit()
    }

    func updateCue(_ activity: DesktopActivity?) {
        currentCue = activity
        updateMarker(animate: true)
    }

    private func clearRows() {
        for v in cardRows.arrangedSubviews {
            cardRows.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
    }

    private func shortPathOrTitle(_ page: BrowserPageSummary) -> String {
        if page.ok == true, !page.title.isEmpty, page.title != page.url {
            return page.title
        }
        if let u = URL(string: page.url) {
            let path = u.path.isEmpty || u.path == "/" ? (u.host ?? page.url) : u.path
            return path
        }
        return page.url
    }

    private func triggerRipple(at tip: CGPoint, color: NSColor) {
        ripple.removeAllAnimations()
        ripple.position = tip
        ripple.strokeColor = color.cgColor
        let sAnim = CABasicAnimation(keyPath: "transform.scale")
        sAnim.fromValue = 0.5
        sAnim.toValue = 2.6
        let oAnim = CABasicAnimation(keyPath: "opacity")
        oAnim.fromValue = 0.9
        oAnim.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [sAnim, oAnim]
        group.duration = 0.36
        ripple.add(group, forKey: "ripple")
    }

    private func applyMarkerVisuals(
        tip: CGPoint,
        accent: NSColor,
        isScrolling: Bool,
        scrollDirection: ScrollDirection,
        isWriting: Bool,
        isThinking: Bool,
        prompt: String?,
        highContrast: Bool,
        reduceMotion: Bool
    ) {
        markerGroup.position = tip
        markerGroup.isHidden = false

        if isScrolling {
            marker.isHidden = true
            markerScrollGroup.isHidden = false
            markerScrollBody.strokeColor = accent.cgColor
            markerScrollWheel.fillColor = accent.cgColor
            markerScrollChevron.strokeColor = accent.cgColor
            markerScrollChevron.path = UseUIBrand.scrollChevronPath(direction: scrollDirection, scale: 0.72)
        } else {
            markerScrollGroup.isHidden = true
            marker.isHidden = false
            marker.fillColor = accent.cgColor
            marker.lineWidth = highContrast ? 2.0 : 1.4
            marker.path = isWriting ? UseUIBrand.caretPath(scale: 0.72) : UseUIBrand.pointerPath(scale: 0.75)
        }

        markerOrbit.removeAllAnimations()
        if isThinking {
            markerOrbit.strokeColor = accent.withAlphaComponent(0.92).cgColor
            markerOrbit.opacity = 1.0
            if !reduceMotion {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0.0
                spin.toValue = -Double.pi * 2.0
                spin.duration = 1.85
                spin.repeatCount = .infinity
                markerOrbit.add(spin, forKey: "orbitSpin")
            }
        } else {
            markerOrbit.opacity = 0
        }

        let cleanPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanPrompt.isEmpty, bounds.width > 120 {
            let font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
            let maxW = max(40, min(148, bounds.width - 48))
            let rawW = (cleanPrompt as NSString).size(withAttributes: [.font: font]).width
            let textW = min(maxW, rawW + 3)
            let pillW = 7 + 5 + 5 + textW + 7
            let pillH: CGFloat = 19
            let placement = CursorPromptPlacement.resolve(
                tipInView: tip,
                capsuleSize: CGSize(width: pillW, height: pillH),
                in: bounds,
                offsetRight: 13,
                offsetDown: 13,
                padding: 6
            )
            markerPill.isHidden = false
            markerPill.frame = CGRect(origin: placement.origin, size: CGSize(width: pillW, height: pillH))
            markerPill.borderColor = accent.withAlphaComponent(isThinking ? 0.72 : 0.48).cgColor
            markerPillDot.fillColor = accent.cgColor
            markerPillDot.frame = CGRect(x: 7, y: (pillH - 5) / 2.0, width: 5, height: 5)
            markerPillText.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            markerPillText.string = cleanPrompt
            markerPillText.frame = CGRect(x: 17, y: 3.5, width: textW, height: 12)
        } else {
            markerPill.isHidden = true
        }
    }

    private func updateMarker(animate: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let wasVisible = !markerGroup.isHidden
        let previous = markerGroup.presentation()?.position ?? markerGroup.position
        markerGroup.removeAllAnimations()
        guard let cue = currentCue, let viewport,
              pixelSize.width > 0, pixelSize.height > 0, !bounds.isEmpty else {
            if viewport != nil { markerGroup.isHidden = true }
            return
        }

        if let pt = cue.point, viewport.contains(pt) {
            lastNativePoint = pt
        }
        let point: CGPoint
        if let pt = cue.point, viewport.contains(pt) {
            point = pt
        } else if let prev = lastNativePoint, viewport.contains(prev) {
            point = prev
        } else {
            point = CGPoint(x: viewport.minX + viewport.width * 0.54, y: viewport.minY + viewport.height * 0.44)
        }

        let scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
        let width = pixelSize.width * scale
        let height = pixelSize.height * scale
        let left = bounds.midX - width / 2
        let bottom = bounds.midY - height / 2
        let tip = CGPoint(x: left + width * (point.x - viewport.minX) / viewport.width,
                          y: bottom + height * (viewport.maxY - point.y) / viewport.height)
        let workspace = NSWorkspace.shared
        let accent = cue.isForeground ? UseUIBrand.amber : accentColor
        let reduceMotion = workspace.accessibilityDisplayShouldReduceMotion

        applyMarkerVisuals(
            tip: tip,
            accent: accent,
            isScrolling: cue.phase.isScrolling,
            scrollDirection: cue.scrollDirection ?? .down,
            isWriting: cue.phase.showsWriting || cue.phase == .movingToText,
            isThinking: cue.phase.isThinking,
            prompt: cue.pillText,
            highContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceMotion: reduceMotion
        )

        guard animate, !reduceMotion else { return }
        if cue.phase.isApproach {
            let start = wasVisible ? previous : CGPoint(x: max(left, tip.x - 24), y: min(bottom + height, tip.y + 16))
            let traj = CursorTrajectory.build(from: start, to: tip, style: .signatureArc, reduceMotion: false)
            if traj.duration > 0 {
                let move = CAKeyframeAnimation(keyPath: "position")
                move.path = traj.cgPath()
                move.duration = traj.duration
                move.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                markerGroup.add(move, forKey: "approach")
            }
        } else if cue.phase == .pressed || cue.phase == .sent {
            triggerRipple(at: tip, color: accent)
        }
    }
}
