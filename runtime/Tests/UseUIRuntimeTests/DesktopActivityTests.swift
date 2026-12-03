import CoreGraphics
import Darwin
import os
import UseUIProtocol
@testable import UseUIRuntime
import XCTest

final class DesktopActivityTests: XCTestCase {
    func testWritingCueFollowsDeliveryAndVerification() throws {
        let target = TargetKey(pid: 42, windowId: 7)
        let bounds = Rect(x: 100, y: 200, width: 400, height: 300)
        let field = Element(reference: "field", role: "AXTextArea", label: "Notes", value: nil,
            bounds: Rect(x: 120, y: 250, width: 300, height: 100), enabled: true, actions: [.setValue])
        let observation = Observation(observationId: "obs", target: target,
            collected: CollectionInterval(startedUnixMs: 1, finishedUnixMs: 2), windowBounds: bounds,
            accessibility: .complete, accessibilityCollected: nil, elements: [field], screenshot: nil)
        let request = ActRequest(grantId: "grant", observationId: "obs", target: target, steps: [
            ActionStep(actionId: "edit", operation: .setValue(.init(elementRef: "field", value: "draft")),
                       precondition: nil, expect: nil)
        ])

        func activity(_ delivery: Delivery, _ verification: Verification, reason: ReceiptReason? = nil) -> DesktopActivity? {
            let receipt = StepReceipt(actionId: "edit", delivery: delivery, verification: verification, reason: reason, evidence: [])
            let result = ActResult(observationId: "obs", steps: [receipt], remainingSteps: 0, stopReason: .completed)
            return DesktopActivity.action(request, result: result, observation: observation)
        }

        let skipped = try XCTUnwrap(activity(.notDispatched, .unverified, reason: .targetStale))
        XCTAssertEqual(skipped.phase.badgeLabel, "Skipped")
        XCTAssertNil(skipped.point)
        XCTAssertNil(activity(.notDispatched, .confirmed, reason: .alreadySatisfied))
        let written = try XCTUnwrap(activity(.dispatched, .confirmed))
        XCTAssertEqual(written.phase, .written)
        XCTAssertEqual(written.target, target)
        XCTAssertEqual(written.point, CGPoint(x: 132, y: 264))
        XCTAssertEqual(written.controlBounds, field.bounds)
        XCTAssertEqual(written.pillText, "Updated Notes")
        XCTAssertFalse(written.isForeground)
        XCTAssertEqual(activity(.dispatched, .unverified)?.phase, .writingSent)
        for outcome in [activity(.unknown, .unverified), activity(.dispatched, .mismatch),
                        activity(.dispatched, .unverified, reason: .deadlineExceeded)] {
            XCTAssertEqual(outcome?.phase, .check)
            XCTAssertNil(outcome?.point)
        }

        let batch = ActRequest(grantId: "grant", observationId: "obs", target: target, steps: request.steps + [
            ActionStep(actionId: "second", operation: .press(.init(elementRef: "field")), precondition: nil, expect: nil)
        ])
        let partial = ActResult(observationId: "obs", steps: [
            StepReceipt(actionId: "edit", delivery: .dispatched, verification: .confirmed, reason: nil, evidence: []),
            StepReceipt(actionId: "second", delivery: .notDispatched, verification: .unverified, reason: .targetStale, evidence: [])
        ], remainingSteps: 0, stopReason: .targetStale)
        XCTAssertEqual(DesktopActivity.action(batch, result: partial, observation: observation)?.phase, .skipped)
        XCTAssertEqual(DesktopActivity.recoveryPhase(batch, result: partial), .skipped)
    }

    func testApproachingCarriesNarrationAndForegroundPosture() {
        let target = Target(key: TargetKey(pid: 99, windowId: 12), bundleId: "com.apple.TextEdit",
                            title: "Draft", bounds: Rect(x: 0, y: 0, width: 800, height: 600))
        let buttonBounds = Rect(x: 320, y: 200, width: 120, height: 34)
        let bg = DesktopActivity.approaching(target, control: buttonBounds, writing: false, label: "Checkout", role: "AXButton")
        XCTAssertEqual(bg.pillText, "Clicking the Checkout button")
        XCTAssertEqual(bg.controlBounds, buttonBounds)
        XCTAssertFalse(bg.isForeground)

        let modalClose = DesktopActivity.approaching(
            target,
            control: buttonBounds,
            writing: false,
            label: "Close",
            role: "AXButton",
            inModal: true
        )
        XCTAssertEqual(modalClose.pillText, "Closing the modal")

        let scrolling = DesktopActivity.approaching(
            target,
            screenPoint: Point(x: 400, y: 300),
            label: "Scrolling down",
            scrollDirection: .down,
            isForeground: true
        )
        XCTAssertEqual(scrolling.phase, .scrolled)
        XCTAssertTrue(scrolling.phase.isScrolling)
        XCTAssertEqual(scrolling.scrollDirection, .down)
        XCTAssertEqual(scrolling.pillText, "Scrolling down")
        XCTAssertTrue(scrolling.isForeground)
    }

    func testCursorPromptPlacementFlipsAwayFromEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        let capsule = CGSize(width: 160, height: 25)

        let middle = CursorPromptPlacement.resolve(tipInView: CGPoint(x: 200, y: 220), capsuleSize: capsule, in: bounds)
        XCTAssertFalse(middle.flippedLeft)
        XCTAssertFalse(middle.flippedUp)
        XCTAssertEqual(middle.origin.x, 18, accuracy: 0.01)
        XCTAssertEqual(middle.origin.y, -43, accuracy: 0.01)

        // Near right & bottom edges: flips left and up so the capsule never clips.
        let corner = CursorPromptPlacement.resolve(tipInView: CGPoint(x: 560, y: 20), capsuleSize: capsule, in: bounds)
        XCTAssertTrue(corner.flippedLeft)
        XCTAssertTrue(corner.flippedUp)
        XCTAssertGreaterThanOrEqual(560 + corner.origin.x, 8)
        XCTAssertLessThanOrEqual(560 + corner.origin.x + capsule.width, bounds.maxX - 8)
        XCTAssertGreaterThanOrEqual(20 + corner.origin.y, 8)
        XCTAssertLessThanOrEqual(20 + corner.origin.y + capsule.height, bounds.maxY - 8)
    }

    func testThinkingStateAndScrollVectorPrimitives() {
        let target = TargetKey(pid: 77, windowId: 5)
        let bounds = Rect(x: 0, y: 0, width: 800, height: 600)
        let thinking = DesktopActivity.thinking(target, bounds: bounds, point: CGPoint(x: 320, y: 240))
        XCTAssertEqual(thinking.phase, .thinking)
        XCTAssertTrue(thinking.phase.isThinking)
        XCTAssertEqual(thinking.pillText, "Thinking…")

        let customIntent = thinking.withLabel("Closing the modal")
        XCTAssertEqual(customIntent.pillText, "Closing the modal")

        XCTAssertEqual(DesktopActivity.scrollDirection(axis: .vertical, amount: -120), .up)
        XCTAssertEqual(DesktopActivity.scrollDirection(axis: .vertical, amount: 120), .down)
        XCTAssertEqual(DesktopActivity.scrollDirection(axis: .horizontal, amount: -80), .left)
        XCTAssertEqual(DesktopActivity.scrollDirection(axis: .horizontal, amount: 80), .right)
        XCTAssertEqual(DesktopActivity.scrollDirection(deltaX: 0, deltaY: -40), .up)
        XCTAssertEqual(DesktopActivity.scrollDirection(deltaX: 0, deltaY: 40), .down)
        XCTAssertEqual(ScrollDirection(wireValue: "top"), .up)

        XCTAssertFalse(UseUIBrand.scrollMouseBodyPath().isEmpty)
        XCTAssertFalse(UseUIBrand.scrollWheelPillPath().isEmpty)
        XCTAssertFalse(UseUIBrand.scrollChevronPath(direction: .down).isEmpty)
        XCTAssertFalse(UseUIBrand.miniScrollGlyphPath(direction: .up).isEmpty)
        XCTAssertFalse(UseUIBrand.thinkingOrbitPath().isEmpty)
    }

    func testCursorTrajectoryBezierAndFittsTiming() {
        let shortHop = CursorTrajectory.build(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 40, y: 25),
                                              style: .signatureArc, reduceMotion: false)
        let longSweep = CursorTrajectory.build(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 700, y: 420),
                                               style: .signatureArc, reduceMotion: false)
        XCTAssertGreaterThan(shortHop.duration, 0.10)
        XCTAssertGreaterThan(longSweep.duration, shortHop.duration)
        XCTAssertLessThanOrEqual(longSweep.duration, 0.24)

        // Endpoints match exact start and destination; midpoint curves off the straight chord.
        XCTAssertEqual(longSweep.point(at: 0).x, 10, accuracy: 0.01)
        XCTAssertEqual(longSweep.point(at: 1).x, 700, accuracy: 0.01)
        let mid = longSweep.point(at: 0.5)
        let straightMidY: CGFloat = (10 + 420) / 2
        XCTAssertNotEqual(mid.y, straightMidY, accuracy: 2.0)

        // Banking settles to exactly zero at start and arrival.
        XCTAssertEqual(longSweep.bankAngleRadians(at: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(longSweep.bankAngleRadians(at: 1), 0, accuracy: 0.0001)
        XCTAssertNotEqual(longSweep.bankAngleRadians(at: 0.5), 0, accuracy: 0.001)

        // Reduce Motion and Reduced preset disable animation cleanly.
        let reduced = CursorTrajectory.build(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 700, y: 420),
                                             style: .signatureArc, reduceMotion: true)
        XCTAssertEqual(reduced.duration, 0)
        XCTAssertEqual(reduced.maxBankRadians, 0)
    }

    func testPreviewTileLayoutSeparatesConcurrentAndDuplicatedViews() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1050)
        let size = CGSize(width: 416, height: 320)

        let slot0 = PreviewTileLayout.topLeftPoint(forTileIndex: 0, panelSize: size, in: screen)
        let slot1 = PreviewTileLayout.topLeftPoint(forTileIndex: 1, panelSize: size, in: screen)
        let slot2 = PreviewTileLayout.topLeftPoint(forTileIndex: 2, panelSize: size, in: screen)
        let slot3 = PreviewTileLayout.topLeftPoint(forTileIndex: 3, panelSize: size, in: screen)

        // Slots 0, 1, 2 stack vertically in the right column with exact 12pt gap and zero overlap.
        XCTAssertEqual(slot0.x, slot1.x, accuracy: 0.01)
        XCTAssertEqual(slot0.y - slot1.y, size.height + PreviewTileLayout.gap, accuracy: 0.01)
        XCTAssertEqual(slot1.y - slot2.y, size.height + PreviewTileLayout.gap, accuracy: 0.01)

        // Slot 3 wraps cleanly leftward into column 2 at the top row without overlapping slot 0.
        XCTAssertEqual(slot3.y, slot0.y, accuracy: 0.01)
        XCTAssertEqual(slot0.x - slot3.x, size.width + PreviewTileLayout.gap, accuracy: 0.01)
    }

    func testSessionVisualIdentityPaletteIsDistinctAcrossSlots() {
        let a = RuntimeVisualIdentity(sessionId: "s1", slot: 0, label: "UseUI")
        let b = RuntimeVisualIdentity(sessionId: "s2", slot: 1, label: "UseUI · 2")
        let c = RuntimeVisualIdentity(sessionId: "s3", slot: 2, label: "UseUI · 3")
        XCTAssertNotEqual(a.accentColor, b.accentColor)
        XCTAssertNotEqual(b.accentColor, c.accentColor)
        XCTAssertNotEqual(a.accentColor, c.accentColor)
    }

    func testGracefulWindDownGeometryAndTimings() {
        let original = CGRect(x: 1200, y: 600, width: 416, height: 320)
        let settled = PreviewTileLayout.windDownFrame(from: original)
        XCTAssertLessThan(settled.width, original.width)
        XCTAssertLessThan(settled.height, original.height)
        XCTAssertEqual(settled.midX, original.midX, accuracy: 0.01)
        XCTAssertLessThan(settled.midY, original.midY)

        // Small frame clamps cleanly above minimum safe dimensions.
        let tiny = CGRect(x: 100, y: 100, width: 110, height: 80)
        let settledTiny = PreviewTileLayout.windDownFrame(from: tiny)
        XCTAssertEqual(settledTiny.width, tiny.width, accuracy: 0.01)
        XCTAssertEqual(settledTiny.height, tiny.height, accuracy: 0.01)

        // Timings stay well inside the host's 1.5s shutdown grace budget.
        let regular = SessionClosingTimings.resolve(reduceMotion: false)
        let reduced = SessionClosingTimings.resolve(reduceMotion: true)
        XCTAssertGreaterThan(regular.tickDuration, 0)
        XCTAssertLessThan(regular.totalDuration, 1.0)
        XCTAssertEqual(reduced.tickDuration, 0)
        XCTAssertLessThan(reduced.totalDuration, regular.totalDuration)
    }

    func testRuntimeLivePreviewWindDownCompletesImmediatelyWhenHidden() {
        let preview = RuntimeLivePreview(autoShow: false, identity: RuntimeVisualIdentity())
        let done = expectation(description: "windDownAndDismiss completes immediately with no visible panels")
        preview.windDownAndDismiss {
            done.fulfill()
        }
        wait(for: [done], timeout: 1.0)
    }

    func testSessionCompletionOutcomeParsingAndTaskCompletionWhenHidden() {
        XCTAssertEqual(SessionCompletionOutcome(wireValue: "completed"), .completed)
        XCTAssertEqual(SessionCompletionOutcome(wireValue: "cancelled"), .cancelled)
        XCTAssertEqual(SessionCompletionOutcome(wireValue: "failed"), .failed)
        XCTAssertEqual(SessionCompletionOutcome(wireValue: nil), .completed)

        let preview = RuntimeLivePreview(autoShow: false, identity: RuntimeVisualIdentity())
        let done = expectation(description: "completeTask completes cleanly with no visible panels")
        preview.completeTask(summary: "Finished batch review", outcome: .completed) {
            done.fulfill()
        }
        wait(for: [done], timeout: 1.0)
    }

    func testTelemetryListenerReceivesLargeBase64FrameBeyondKernelSocketBuffer() throws {
        let sockPath = NSTemporaryDirectory() + "useui-telemetry-large-\(UUID().uuidString.prefix(8)).sock"
        let received = expectation(description: "receives full 150KB frameBase64 telemetry payload without truncation")
        let capturedLen = OSAllocatedUnfairLock<Int>(initialState: 0)
        let listener = TelemetryListener(socketPath: sockPath) { event in
            capturedLen.withLock { $0 = event.frameBase64?.count ?? 0 }
            received.fulfill()
        }
        listener.start()
        defer { listener.stop() }

        // Wait briefly for the Unix domain socket to bind and listen.
        for _ in 0..<40 {
            if FileManager.default.fileExists(atPath: sockPath) { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        let bigFrame = String(repeating: "A", count: 150_000)
        let payload: [String: Any] = [
            "source": "browser",
            "phase": "done",
            "label": "Clicking the checkout button",
            "tabId": 42,
            "tabActive": true,
            "frameBase64": bigFrame,
            "tsUnixMs": 1_700_000_000_000,
        ]
        var bytes = try JSONSerialization.data(withJSONObject: payload)
        bytes.append(UInt8(ascii: "\n"))

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<pathBytes.count { raw[i] = pathBytes[i] }
            raw[pathBytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connected, 0)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                if n <= 0 { break }
                written += n
            }
        }

        wait(for: [received], timeout: 3.0)
        XCTAssertEqual(capturedLen.withLock { $0 }, 150_000)
    }
}
