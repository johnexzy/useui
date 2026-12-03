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
            onDuplicateLiveView: {}, onQuit: {}, onQuitAll: {}
        )
        let now = Date()
        let items = [
            ActivityTimelineItem(source: "browser", label: "Filling invoice", detail: "billing.example.com", status: "active", timestamp: now),
            ActivityTimelineItem(source: "browser", label: "Opening invoice form", detail: "Background tab", status: "done", timestamp: now.addingTimeInterval(-6)),
            ActivityTimelineItem(source: "native", label: "Choosing a folder", detail: "Preview", status: "foreground", timestamp: now.addingTimeInterval(-42)),
            ActivityTimelineItem(source: "native", label: "Pressing Export", detail: "Preview", status: "error", timestamp: now.addingTimeInterval(-75)),
            ActivityTimelineItem(source: "session", label: "Session started", detail: "UseUI", status: "done", timestamp: now.addingTimeInterval(-130)),
        ]
        let view = controller.view
        controller.refreshSessionCount(2)
        controller.refresh(items: items, activeLabel: "Filling invoice", accent: nil)
        try snapshot(view, name: "menu-bar-popover")

        controller.refreshSessionCount(1)
        controller.refresh(items: [], activeLabel: nil, accent: nil)
        try snapshot(view, name: "menu-bar-popover-idle")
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
