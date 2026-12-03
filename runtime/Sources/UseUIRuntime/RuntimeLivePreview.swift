import AppKit
import Foundation
import UseUIProtocol

/// Multi-view Live Preview coordinator supporting concurrent native windows, browser tabs,
/// non-overlapping auto-tiling across concurrent agents, and on-demand duplicated/pinned views.
@MainActor
final class RuntimeLivePreview {
    private let autoShow: Bool
    private let identity: RuntimeVisualIdentity
    private var primaryPanel: LivePreviewPanel?
    private var duplicatePanels: [LivePreviewPanel] = []
    private var streamsByKey: [PreviewStreamKey: PreviewStreamRecord] = [:]
    private var streamOrder: [PreviewStreamKey] = []
    private var anchor: DesktopActivity?
    private var currentNativeTarget: LivePreviewTarget?

    nonisolated init(autoShow: Bool = true, identity: RuntimeVisualIdentity = RuntimeVisualIdentity()) {
        self.autoShow = autoShow
        self.identity = identity
    }

    private func ensurePrimaryPanel() -> LivePreviewPanel {
        if let existing = primaryPanel { return existing }
        let panel = LivePreviewPanel(
            identity: identity,
            tileIndex: identity.slot,
            pinnedKey: nil,
            isDuplicate: false,
            onDuplicate: { [weak self] key in self?.spawnDuplicate(pinning: key) },
            onSelectStream: { [weak self] panel, key in self?.handleSelection(panel: panel, key: key) },
            onClosed: { _ in }
        )
        primaryPanel = panel
        return panel
    }

    private var orderedStreams: [PreviewStreamRecord] {
        streamOrder.compactMap { streamsByKey[$0] }
    }

    private func upsertStream(_ record: PreviewStreamRecord) {
        streamsByKey[record.key] = record
        streamOrder.removeAll { $0 == record.key }
        streamOrder.insert(record.key, at: 0)
        while streamOrder.count > 12 {
            let removed = streamOrder.removeLast()
            streamsByKey.removeValue(forKey: removed)
        }
    }

    private func handleSelection(panel: LivePreviewPanel, key: PreviewStreamKey?) {
        let streams = orderedStreams
        let record = key.flatMap { streamsByKey[$0] } ?? streams.first
        if let record {
            panel.show(record: record, streams: streams)
        }
    }

    private func spawnDuplicate(pinning requestedKey: PreviewStreamKey?) {
        let streams = orderedStreams
        let primary = ensurePrimaryPanel()
        // If there's another stream not already pinned by an open panel, pick it; otherwise pin the current view.
        let openKeys = Set(([primary] + duplicatePanels).compactMap(\.pinnedKey))
        let alternate = streams.first { !openKeys.contains($0.key) && $0.key != requestedKey }?.key
        let pinKey = requestedKey ?? alternate ?? streams.first?.key
        let nextTile = identity.slot + 1 + duplicatePanels.count
        let dup = LivePreviewPanel(
            identity: identity,
            tileIndex: nextTile,
            pinnedKey: pinKey,
            isDuplicate: true,
            onDuplicate: { [weak self] key in self?.spawnDuplicate(pinning: key) },
            onSelectStream: { [weak self] panel, key in self?.handleSelection(panel: panel, key: key) },
            onClosed: { [weak self] closed in
                self?.duplicatePanels.removeAll { $0 === closed }
            }
        )
        duplicatePanels.append(dup)
        let record = pinKey.flatMap { streamsByKey[$0] } ?? streams.first
        dup.show(record: record, streams: streams)
    }

    nonisolated func follow(_ observation: Observation, target: Target?, onlyIfDifferent: Bool = false) {
        guard let pid = Int32(exactly: observation.target.pid) else { return }
        let sheets = observation.elements.filter { $0.role == "AXSheet" }
        let selective = observation.axSelection?.selectors.contains {
            $0.role == "AXSheet" && $0.identifier == nil && $0.label == nil
        } == false
        let activity = DesktopActivity.observing(observation)
        let title = target?.title ?? ""
        DispatchQueue.main.async {
            let sameWindow = self.anchor?.target == activity.target && self.anchor?.bounds == activity.bounds
            if onlyIfDifferent && sameWindow { return }
            let sheetBounds: Rect?
            if sheets.count == 1 { sheetBounds = sheets[0].bounds }
            else if sheets.isEmpty && selective && sameWindow { sheetBounds = self.currentNativeTarget?.sheetBounds }
            else { sheetBounds = nil }
            let descriptor = LivePreviewTarget(processId: pid, windowId: observation.target.windowId,
                bounds: observation.windowBounds, sheetBounds: sheetBounds)
            self.anchor = activity
            self.currentNativeTarget = descriptor

            let app = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Window"
            let label = title.isEmpty ? app : "\(app) · \(title)"
            let key = PreviewStreamKey.nativeWindow(pid: pid, windowId: observation.target.windowId)
            let record = PreviewStreamRecord(
                key: key,
                displayName: label,
                payload: .nativeWindow(descriptor, title: title),
                updatedAt: Date()
            )
            self.publish(record)
        }
    }

    nonisolated func followBrowser(_ event: HostTelemetryEvent) {
        DispatchQueue.main.async {
            let fallbackHost = Self.shortHost(event.url) ?? event.pages?.first.flatMap { Self.shortHost($0.url) }
            let title = event.tabTitle
                ?? (event.actionKind == "batchRead" ? fallbackHost.map { "\($0) · Parallel Read" } : nil)
                ?? fallbackHost
                ?? event.detail
                ?? "Chrome"
            let point: CGPoint? = if let nx = event.nx, let ny = event.ny {
                CGPoint(x: nx, y: ny)
            } else {
                nil
            }
            let frameData = event.frameBase64.flatMap { Data(base64Encoded: $0) }
            let browserState = BrowserPreviewState(
                phase: event.phase,
                label: event.label,
                title: title,
                url: event.url ?? event.pages?.first?.url,
                tabId: event.tabId,
                tabActive: event.tabActive ?? (frameData != nil),
                dedicatedWindow: event.dedicatedWindow ?? false,
                actionKind: event.actionKind,
                scrollDirection: event.scrollDirection.map { ScrollDirection(wireValue: $0) },
                windowBounds: event.windowBounds,
                snippet: event.snippet,
                pages: event.pages,
                normalizedPoint: point,
                frameData: frameData
            )
            let key: PreviewStreamKey = if event.actionKind == "batchRead" {
                .browserBatch
            } else if let tid = event.tabId {
                .browserTab(tid)
            } else {
                .browserBatch
            }
            let displayName = "Chrome · \(fallbackHost ?? title)"
            let record = PreviewStreamRecord(
                key: key,
                displayName: displayName,
                payload: .browserTab(browserState),
                updatedAt: Date()
            )
            self.publish(record)
        }
    }

    private func publish(_ record: PreviewStreamRecord) {
        upsertStream(record)
        let streams = orderedStreams
        let primary = ensurePrimaryPanel()
        primary.receiveUpdate(record, streams: streams, openIfHidden: autoShow)
        for dup in duplicatePanels {
            dup.receiveUpdate(record, streams: streams, openIfHidden: false)
        }
    }

    func present(_ activity: DesktopActivity) {
        primaryPanel?.activity(activity)
        for dup in duplicatePanels {
            dup.activity(activity)
        }
    }

    nonisolated func submit(_ activity: DesktopActivity) {
        DispatchQueue.main.async { self.present(activity) }
    }

    nonisolated func recover(_ phase: DesktopActivity.Phase, target: TargetKey) {
        DispatchQueue.main.async {
            if let anchor = self.anchor, anchor.target == target { self.present(anchor.withPhase(phase)) }
        }
    }

    nonisolated func toggle() {
        DispatchQueue.main.async {
            let primary = self.ensurePrimaryPanel()
            if primary.isVisible {
                primary.dismiss()
            } else {
                let streams = self.orderedStreams
                let targetRecord = primary.pinnedKey.flatMap { self.streamsByKey[$0] } ?? streams.first
                primary.show(record: targetRecord, streams: streams)
            }
        }
    }

    nonisolated func duplicateView() {
        DispatchQueue.main.async {
            let primary = self.ensurePrimaryPanel()
            if !primary.isVisible {
                let streams = self.orderedStreams
                primary.show(record: streams.first, streams: streams)
            }
            self.spawnDuplicate(pinning: nil)
        }
    }

    nonisolated func tileAll() {
        DispatchQueue.main.async {
            var idx = self.identity.slot
            if let primary = self.primaryPanel, primary.isVisible {
                primary.setTileIndex(idx, reposition: true)
                idx += 1
            }
            for dup in self.duplicatePanels where dup.isVisible {
                dup.setTileIndex(idx, reposition: true)
                idx += 1
            }
        }
    }

    nonisolated func dismiss() {
        DispatchQueue.main.async {
            self.anchor = nil
            self.currentNativeTarget = nil
            self.primaryPanel?.dismiss()
            for dup in self.duplicatePanels { dup.dismiss() }
            self.duplicatePanels.removeAll()
        }
    }

    /// Gracefully concludes the current task across all visible Live View panels (animated closing
    /// tick + summary + window wind-down) while keeping the persistent runtime warm for future tasks.
    nonisolated func completeTask(
        summary: String?,
        outcome: SessionCompletionOutcome,
        completion: (@Sendable () -> Void)? = nil
    ) {
        DispatchQueue.main.async {
            self.anchor = nil
            self.currentNativeTarget = nil
            let allPanels = (self.primaryPanel.map { [$0] } ?? []) + self.duplicatePanels
            let visiblePanels = allPanels.filter(\.isVisible)
            guard !visiblePanels.isEmpty else {
                for panel in self.duplicatePanels { panel.dismiss() }
                self.duplicatePanels.removeAll()
                completion?()
                return
            }

            var remaining = visiblePanels.count
            for panel in allPanels where !panel.isVisible {
                panel.dismiss()
            }
            for panel in visiblePanels {
                panel.animateGracefulClose(
                    summary: summary,
                    outcome: outcome,
                    keepReadyForNextTask: true
                ) {
                    remaining -= 1
                    if remaining == 0 {
                        self.duplicatePanels.removeAll()
                        completion?()
                    }
                }
            }
        }
    }

    /// Gracefully ends the session across all visible Live View panels with an animated closing
    /// checkmark tick and smooth window wind-down, invoking `completion` immediately if no panel is visible.
    nonisolated func windDownAndDismiss(completion: @escaping @Sendable () -> Void) {
        DispatchQueue.main.async {
            self.anchor = nil
            self.currentNativeTarget = nil
            let allPanels = (self.primaryPanel.map { [$0] } ?? []) + self.duplicatePanels
            let visiblePanels = allPanels.filter(\.isVisible)
            guard !visiblePanels.isEmpty else {
                for panel in allPanels { panel.dismiss() }
                self.duplicatePanels.removeAll()
                completion()
                return
            }

            var remaining = visiblePanels.count
            for panel in allPanels where !panel.isVisible {
                panel.dismiss()
            }
            for panel in visiblePanels {
                panel.animateGracefulClose {
                    remaining -= 1
                    if remaining == 0 {
                        self.duplicatePanels.removeAll()
                        completion()
                    }
                }
            }
        }
    }

    private static func shortHost(_ url: String?) -> String? {
        guard let url, let parsed = URL(string: url), let host = parsed.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
