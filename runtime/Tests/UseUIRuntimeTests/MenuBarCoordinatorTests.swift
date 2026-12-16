import Foundation
@testable import UseUIRuntime
import XCTest

final class MenuBarCoordinatorTests: XCTestCase {
    private func makeTempDir(_ suffix: String) throws -> URL {
        // Keep path short so AF_UNIX sockaddr_un.sun_path (104-byte limit on macOS) always fits.
        let shortId = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp/useui-\(suffix)-\(shortId)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testLeaderElectionGrantsSingleLeaderAndFailsOverCleanly() throws {
        let dir = try makeTempDir("election")
        defer { try? FileManager.default.removeItem(at: dir) }

        let firstWon = expectation(description: "first acquires leadership")
        let secondWon = expectation(description: "second takes over after first stops")

        let first = MenuBarLeaderElection(cacheDir: dir) { isLeader in
            if isLeader { firstWon.fulfill() }
        }
        first.start()
        wait(for: [firstWon], timeout: 2.0)
        XCTAssertTrue(first.isLeader)

        let second = MenuBarLeaderElection(cacheDir: dir) { isLeader in
            if isLeader { secondWon.fulfill() }
        }
        second.start()
        // Wait briefly to confirm second does NOT steal leadership while first holds flock.
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertFalse(second.isLeader)

        // Release leadership from first; second must take over automatically.
        first.stop()
        XCTAssertFalse(first.isLeader)
        wait(for: [secondWon], timeout: 2.0)
        XCTAssertTrue(second.isLeader)

        second.stop()
    }

    private final class MessageBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: MenuBarHubMessage?
        func set(_ msg: MenuBarHubMessage) { lock.lock(); value = msg; lock.unlock() }
        func get() -> MenuBarHubMessage? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testHubListenerReceivesFollowerMessages() throws {
        let dir = try makeTempDir("hub")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = MenuBarHubClient.hubSocketPath(cacheDir: dir)
        let received = expectation(description: "leader receives follower activity")
        let box = MessageBox()

        let listener = MenuBarHubListener(socketPath: sockPath) { msg in
            box.set(msg)
            received.fulfill()
        }
        listener.start()
        defer { listener.stop() }

        let expected = MenuBarHubMessage(
            kind: "activity",
            hostPid: 4242,
            sessionId: "sess-4242",
            slot: 2,
            label: "UseUI · 3",
            source: "browser",
            activityLabel: "Clicking Checkout",
            detail: "shop.example.com",
            status: "active",
            tsUnixMs: 1_700_000_000_000
        )
        MenuBarHubClient.send(expected, socketPath: sockPath)

        wait(for: [received], timeout: 2.0)
        XCTAssertEqual(box.get(), expected)
    }

    func testSessionRegistryParsesLiveRecordsAndPrunesDeadPIDs() throws {
        let dir = try makeTempDir("registry")
        defer { try? FileManager.default.removeItem(at: dir) }

        let selfPid = UInt32(getpid())
        let records = [
            ActiveSessionRecord(pid: 999_999, sessionId: "sess-dead", slot: 0, label: "Dead", telemetrySock: nil),
            ActiveSessionRecord(pid: selfPid, sessionId: "sess-\(selfPid)", slot: 1, label: "UseUI · 2", telemetrySock: "/tmp/custom.sock"),
        ]
        let data = try JSONEncoder().encode(records)
        try data.write(to: dir.appendingPathComponent("sessions.json"))

        let active = UseUISessionRegistry.activeSessions(in: dir, verifyExecutable: false)
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active[0].pid, selfPid)
        XCTAssertEqual(active[0].slot, 1)
        XCTAssertEqual(active[0].resolvedTelemetrySock(cacheDir: dir), "/tmp/custom.sock")
    }

    func testHubClientRetriesUntilListenerBinds() throws {
        let dir = try makeTempDir("retry")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = MenuBarHubClient.hubSocketPath(cacheDir: dir)
        let received = expectation(description: "leader receives retried follower message")
        let box = MessageBox()

        let expected = MenuBarHubMessage(
            kind: "hello",
            hostPid: 5151,
            sessionId: "sess-5151",
            slot: 1,
            label: "UseUI · 2",
            telemetrySock: "/tmp/telemetry-5151-1.sock",
            dedicatedWindow: true,
            tsUnixMs: 1_700_000_000_001
        )
        // Send BEFORE listener exists; retry backoff should deliver once bound.
        MenuBarHubClient.send(expected, socketPath: sockPath)
        Thread.sleep(forTimeInterval: 0.025)

        let listener = MenuBarHubListener(socketPath: sockPath) { msg in
            box.set(msg)
            received.fulfill()
        }
        listener.start()
        defer { listener.stop() }

        wait(for: [received], timeout: 2.0)
        XCTAssertEqual(box.get(), expected)
    }

    func testHubClientSyncSendDeliversGoodbyeBeforeReturning() throws {
        let dir = try makeTempDir("sync")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = MenuBarHubClient.hubSocketPath(cacheDir: dir)
        let received = expectation(description: "leader receives synchronous goodbye")
        let box = MessageBox()

        let listener = MenuBarHubListener(socketPath: sockPath) { msg in
            box.set(msg)
            received.fulfill()
        }
        listener.start()
        defer { listener.stop() }

        let goodbye = MenuBarHubMessage(
            kind: "goodbye",
            hostPid: 6161,
            sessionId: "sess-6161",
            slot: 3,
            label: "UseUI · 4",
            tsUnixMs: 1_700_000_000_002
        )
        XCTAssertTrue(MenuBarHubClient.sendSync(goodbye, socketPath: sockPath))
        wait(for: [received], timeout: 2.0)
        XCTAssertEqual(box.get(), goodbye)
    }

    func testIsLiveHostVerifiesExecutablePathAndRejectsDeadOrForeignPIDs() {
        XCTAssertFalse(UseUISessionRegistry.isLiveHost(pid: 0))
        XCTAssertFalse(UseUISessionRegistry.isLiveHost(pid: 1))
        XCTAssertFalse(UseUISessionRegistry.isLiveHost(pid: 999_999))
        // Current test runner is alive, but its executable is xctest, not `/useui`.
        XCTAssertTrue(UseUISessionRegistry.isLiveHost(pid: getpid(), verifyExecutable: false))
        XCTAssertFalse(UseUISessionRegistry.isLiveHost(pid: getpid(), verifyExecutable: true))
    }
}
