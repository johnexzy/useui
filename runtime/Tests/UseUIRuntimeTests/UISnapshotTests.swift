import AppKit
@testable import UseUIRuntime
import XCTest

/// Lays out UseUI's native surfaces offscreen. Set `USEUI_SNAPSHOT_DIR` to also write PNGs for visual review.
@MainActor
final class UISnapshotTests: XCTestCase {
    func testMenuBarPopoverLaysOutWithActivity() throws {
        let controller = MenuBarPopoverController(
            identity: RuntimeVisualIdentity(),
            overlayEnabled: true,
            motionStyle: .signatureArc,
            onToggleOverlay: { _ in }, onSelectMotion: { _ in }, onToggleLiveView: {},
            onDuplicateLiveView: {}, onToggleSessionLiveView: { _ in }, onQuitSession: { _ in },
            onQuit: {}, onQuitAll: {}
        )
        let now = Date()
        let items = [
            ActivityTimelineItem(source: "browser", label: "Filling invoice", detail: "billing.example.com", status: "active", timestamp: now, sessionLabel: "UseUI", sessionSlot: 0),
            ActivityTimelineItem(source: "browser", label: "Opening invoice form", detail: "Background tab", status: "done", timestamp: now.addingTimeInterval(-6), sessionLabel: "UseUI · 2", sessionSlot: 1),
            ActivityTimelineItem(source: "native", label: "Choosing a folder", detail: "Preview", status: "foreground", timestamp: now.addingTimeInterval(-42), sessionLabel: "UseUI", sessionSlot: 0),
            ActivityTimelineItem(source: "native", label: "Pressing Export", detail: "Preview", status: "error", timestamp: now.addingTimeInterval(-75), sessionLabel: "UseUI", sessionSlot: 0),
            ActivityTimelineItem(source: "session", label: "Session started", detail: "UseUI", status: "done", timestamp: now.addingTimeInterval(-130), sessionLabel: "UseUI", sessionSlot: 0),
        ]
        let twoSessions = [
            SessionRowState(hostPid: 1001, sessionId: "sess-1001", slot: 0, label: "UseUI", telemetrySock: "/tmp/t1.sock", isSelf: true, isWorking: true, lastLabel: "Filling invoice"),
            SessionRowState(hostPid: 1002, sessionId: "sess-1002", slot: 1, label: "UseUI · 2", telemetrySock: "/tmp/t2.sock", isSelf: false, isWorking: false, lastLabel: nil),
        ]
        let view = controller.view
        controller.refresh(items: items, activeLabel: "Filling invoice", accent: nil, sessions: twoSessions)
        try snapshot(view, name: "menu-bar-popover")

        controller.refresh(items: [], activeLabel: nil, accent: nil, sessions: [twoSessions[0]])
        try snapshot(view, name: "menu-bar-popover-idle")

        let eightSessions = (0..<8).map { slot in
            SessionRowState(
                hostPid: pid_t(2000 + slot),
                sessionId: "sess-\(2000 + slot)",
                slot: slot,
                label: slot == 0 ? "UseUI" : "UseUI · \(slot + 1)",
                telemetrySock: "/tmp/t\(slot).sock",
                isSelf: slot == 0,
                isWorking: slot % 2 == 0,
                lastLabel: slot % 2 == 0 ? "Working" : nil
            )
        }
        controller.refresh(items: items, activeLabel: "Filling invoice", accent: nil, sessions: eightSessions)
        try snapshot(view, name: "menu-bar-popover-overflow")
    }

    func snapshot(_ view: NSView, name: String) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize.width > 0 ? view.fittingSize : view.frame.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize.width > 0 ? view.fittingSize : view.frame.size)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.bounds.width, 0)
        XCTAssertGreaterThan(view.bounds.height, 0)

        guard let directory = ProcessInfo.processInfo.environment["USEUI_SNAPSHOT_DIR"] else { return }
        view.displayIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            (view.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) } ?? UseUIBrand.ink).setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        window.orderOut(nil)
    }
}

@MainActor
final class LiveViewSnapshotTests: XCTestCase {
    func testLiveViewLaysOutAcrossStates() throws {
        let panel = LivePreviewPanel()
        panel.show(record: nil, streams: [])
        try snapshot(panel, name: "live-view-standby")

        let browser = BrowserPreviewState(
            phase: "active", label: "Clicking Export", title: "Invoices", url: "https://billing.example.com/invoices",
            tabId: 7, tabActive: false, dedicatedWindow: false, actionKind: "click", scrollDirection: nil,
            windowBounds: nil, snippet: nil, pages: nil, normalizedPoint: CGPoint(x: 0.72, y: 0.18), frameData: Self.fakeFrame()
        )
        let record = PreviewStreamRecord(key: .browserTab(7), displayName: "Invoices", payload: .browserTab(browser), updatedAt: Date())
        let other = PreviewStreamRecord(key: .browserTab(9), displayName: "Search results", payload: .browserTab(browser), updatedAt: Date())
        panel.receiveUpdate(record, streams: [record, other], openIfHidden: true)
        try snapshot(panel, name: "live-view-browser")
        panel.windowForTesting.setContentSize(panel.windowForTesting.minSize)
        try snapshot(panel, name: "live-view-min")
        panel.windowForTesting.setContentSize(NSSize(width: 432, height: 332))

        let reading = BrowserPreviewState(
            phase: "active", label: "Reading 3 pages", title: "", url: nil, tabId: nil, tabActive: false, dedicatedWindow: false,
            actionKind: nil, scrollDirection: nil, windowBounds: nil, snippet: nil,
            pages: [
                BrowserPageSummary(url: "https://example.com/pricing", title: "Pricing", ok: true, elapsedMs: 1200),
                BrowserPageSummary(url: "https://example.com/docs", title: "Docs", ok: nil, elapsedMs: nil),
                BrowserPageSummary(url: "https://example.com/blog", title: "", ok: false, elapsedMs: nil),
            ],
            normalizedPoint: nil, frameData: nil
        )
        panel.receiveUpdate(PreviewStreamRecord(key: .browserBatch, displayName: "Background pages", payload: .browserTab(reading), updatedAt: Date()),
                            streams: [record], openIfHidden: true)
        try snapshot(panel, name: "live-view-pages")
        panel.dismiss()
    }

    private func snapshot(_ panel: LivePreviewPanel, name: String) throws {
        let window = panel.windowForTesting
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.bounds.width, 0)
        guard let directory = ProcessInfo.processInfo.environment["USEUI_SNAPSHOT_DIR"] else { return }
        view.display()
        func prepare(_ layer: CALayer) {
            if layer.delegate is NSView, layer.contents == nil { layer.setNeedsDisplay() }
            layer.displayIfNeeded()
            layer.sublayers?.forEach(prepare)
        }
        try prepare(XCTUnwrap(view.layer))
        CATransaction.flush()
        let scale: CGFloat = 2
        let size = view.bounds.size
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        try XCTUnwrap(view.layer).render(in: context)
        let image = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    /// A plain stand-in for a captured web page.
    private static func fakeFrame() -> Data {
        let width = 1280, height = 800
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.98, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: height - 72, width: width, height: 72))
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.3, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 1000, y: height - 180, width: 200, height: 52))
        context.setFillColor(CGColor(gray: 0.85, alpha: 1))
        for row in 0..<8 {
            context.fill(CGRect(x: 80, y: height - 260 - row * 60, width: 1120, height: 36))
        }
        let image = context.makeImage()!
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    }
}
