import Darwin
import Foundation

/// Active session metadata stored in `<cacheDir>/sessions.json` by `crates/useui-host/src/sessions.rs`.
public struct ActiveSessionRecord: Codable, Sendable, Equatable {
    public let pid: UInt32
    public let sessionId: String
    public let slot: Int
    public let label: String
    public let telemetrySock: String?

    public init(pid: UInt32, sessionId: String, slot: Int, label: String, telemetrySock: String? = nil) {
        self.pid = pid
        self.sessionId = sessionId
        self.slot = slot
        self.label = label
        self.telemetrySock = telemetrySock
    }

    public func resolvedTelemetrySock(cacheDir: URL = UseUISessionRegistry.cacheDirectory()) -> String {
        if let telemetrySock, !telemetrySock.isEmpty {
            return telemetrySock
        }
        return cacheDir.appendingPathComponent("telemetry-\(pid).sock").path
    }
}

/// Reads UseUI's user-private (`0600`) session registry written by `crates/useui-host/src/sessions.rs`
/// and verifies each live PID's executable path ends with `/useui` before exposing it.
public enum UseUISessionRegistry {
    public static func cacheDirectory() -> URL {
        if let custom = ProcessInfo.processInfo.environment["USEUI_CACHE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.johnoba.useui", isDirectory: true)
    }

    public static func activeSessions(
        in cacheDir: URL? = nil,
        verifyExecutable: Bool = true
    ) -> [ActiveSessionRecord] {
        let dir = cacheDir ?? cacheDirectory()
        let url = dir.appendingPathComponent("sessions.json")
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([ActiveSessionRecord].self, from: data) else {
            return []
        }
        var seen = Set<pid_t>()
        var live: [ActiveSessionRecord] = []
        for record in records {
            let pid = pid_t(record.pid)
            guard pid > 1, !seen.contains(pid), isLiveHost(pid: pid, verifyExecutable: verifyExecutable) else {
                continue
            }
            seen.insert(pid)
            live.append(record)
        }
        return live.sorted { $0.slot < $1.slot }
    }

    public static func activeHostPIDs() -> [pid_t] {
        activeSessions().map { pid_t($0.pid) }
    }

    public static func isLiveHost(pid: pid_t, verifyExecutable: Bool = true) -> Bool {
        guard pid > 1, Darwin.kill(pid, 0) == 0 else { return false }
        guard verifyExecutable else { return true }
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return false }
        let path = String(decoding: buf.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.hasSuffix("/useui")
    }
}

/// Cross-process message pushed from follower `useui-runtime` instances to the single
/// leader-elected Menu Bar Island over `<cacheDir>/menubar.sock`.
public struct MenuBarHubMessage: Codable, Sendable, Equatable {
    public let kind: String // "hello" | "activity" | "goodbye"
    public let hostPid: UInt32
    public let sessionId: String
    public let slot: Int
    public let label: String
    public let telemetrySock: String?
    public let dedicatedWindow: Bool?
    public let source: String?
    public let activityLabel: String?
    public let detail: String?
    public let status: String?
    public let tsUnixMs: UInt64

    public init(
        kind: String,
        hostPid: UInt32,
        sessionId: String,
        slot: Int,
        label: String,
        telemetrySock: String? = nil,
        dedicatedWindow: Bool? = nil,
        source: String? = nil,
        activityLabel: String? = nil,
        detail: String? = nil,
        status: String? = nil,
        tsUnixMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.kind = kind
        self.hostPid = hostPid
        self.sessionId = sessionId
        self.slot = slot
        self.label = label
        self.telemetrySock = telemetrySock
        self.dedicatedWindow = dedicatedWindow
        self.source = source
        self.activityLabel = activityLabel
        self.detail = detail
        self.status = status
        self.tsUnixMs = tsUnixMs
    }
}

/// Crash-safe, zero-polling single-leader election using advisory `flock(LOCK_EX | LOCK_NB)` on
/// `<cacheDir>/menubar.lock` paired with `DispatchSource.makeProcessSource(..., eventMask: .exit)`.
///
/// Exactly one `useui-runtime` process holds the lock at a time and owns the macOS `NSStatusItem`.
/// When the leader exits (cleanly or via crash/SIGKILL), the kernel releases the lock and wakes
/// followers immediately via `EVFILT_PROC` `NOTE_EXIT`.
public final class MenuBarLeaderElection: @unchecked Sendable {
    private let cacheDir: URL
    private let lockPath: String
    private let queue = DispatchQueue(label: "com.johnoba.useui.menubar.election", qos: .utility)
    private let onRoleChanged: @Sendable (Bool) -> Void

    private var lockFD: Int32 = -1
    private var leader = false
    private var stopped = false
    private var exitSource: DispatchSourceProcess?
    private var retryWorkItem: DispatchWorkItem?

    public init(cacheDir: URL = UseUISessionRegistry.cacheDirectory(),
                onRoleChanged: @escaping @Sendable (Bool) -> Void) {
        self.cacheDir = cacheDir
        self.lockPath = cacheDir.appendingPathComponent("menubar.lock").path
        self.onRoleChanged = onRoleChanged
    }

    public var isLeader: Bool {
        queue.sync { leader }
    }

    public func start() {
        queue.async { [weak self] in
            self?.tryAcquireLocked()
        }
    }

    /// Stops watching/leading. If currently leader, invokes `beforeRelease` while still holding
    /// `menubar.lock` so socket teardown (`unlink(menubar.sock)`) completes before any follower
    /// can acquire leadership.
    public func stop(beforeRelease: (@Sendable () -> Void)? = nil) {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            retryWorkItem?.cancel()
            retryWorkItem = nil
            exitSource?.cancel()
            exitSource = nil
            if leader {
                beforeRelease?()
                leader = false
            }
            if lockFD >= 0 {
                _ = flock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
                lockFD = -1
            }
        }
    }

    /// Explicitly triggers a leadership check (used in tests or after follower notification).
    public func probeNow() {
        queue.async { [weak self] in
            self?.tryAcquireLocked()
        }
    }

    private func tryAcquireLocked() {
        guard !stopped, !leader else { return }
        retryWorkItem?.cancel()
        retryWorkItem = nil
        exitSource?.cancel()
        exitSource = nil

        try? FileManager.default.createDirectory(
            at: cacheDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            scheduleRetryLocked(delayMs: 250)
            return
        }
        _ = chmod(lockPath, 0o600)

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            let pidString = "\(getpid())\n"
            _ = ftruncate(fd, 0)
            _ = lseek(fd, 0, SEEK_SET)
            pidString.withCString { ptr in
                _ = Darwin.write(fd, ptr, strlen(ptr))
            }
            lockFD = fd
            leader = true
            onRoleChanged(true)
            return
        }

        // Another live process owns the lock — read its PID and watch for process exit.
        let holderPid = readPid(from: fd)
        Darwin.close(fd)

        if let holderPid, holderPid > 1, holderPid != getpid(), Darwin.kill(holderPid, 0) == 0 {
            let source = DispatchSource.makeProcessSource(
                identifier: holderPid,
                eventMask: .exit,
                queue: queue
            )
            source.setEventHandler { [weak self] in
                self?.tryAcquireLocked()
            }
            exitSource = source
            source.resume()
            // Guard against the race where holderPid exited between kill() and resume().
            if Darwin.kill(holderPid, 0) != 0 {
                scheduleRetryLocked(delayMs: 20)
            }
        } else {
            // Leader just grabbed the lock and hasn't written its PID yet (or same-process FD in tests).
            scheduleRetryLocked(delayMs: 60)
        }
    }

    private func scheduleRetryLocked(delayMs: Int) {
        guard !stopped, !leader else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.tryAcquireLocked()
        }
        retryWorkItem = work
        queue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func readPid(from fd: Int32) -> pid_t? {
        var buf = [UInt8](repeating: 0, count: 64)
        let n = pread(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        let text = String(decoding: buf.prefix(n), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Int32(text)
    }
}

/// Non-blocking Unix socket helpers for Follower -> Leader activity forwarding and
/// Leader -> Follower control broadcasts over existing `0600` telemetry sockets.
enum MenuBarHubClient {
    static func hubSocketPath(cacheDir: URL = UseUISessionRegistry.cacheDirectory()) -> String {
        cacheDir.appendingPathComponent("menubar.sock").path
    }

    static func send(_ message: MenuBarHubMessage, socketPath: String = hubSocketPath()) {
        guard var frame = try? JSONEncoder().encode(message) else { return }
        frame.append(UInt8(ascii: "\n"))
        sendRawFrame(frame, to: socketPath, retryDelaysMs: [40, 120])
    }

    /// Bounded synchronous send used during follower shutdown so `"goodbye"` flushes before `exit()`.
    @discardableResult
    static func sendSync(
        _ message: MenuBarHubMessage,
        socketPath: String = hubSocketPath(),
        timeoutMs: Int = 50
    ) -> Bool {
        guard var frame = try? JSONEncoder().encode(message) else { return false }
        frame.append(UInt8(ascii: "\n"))
        return writeFrameBlocking(frame, to: socketPath, timeoutMs: timeoutMs) == 0
    }

    static func sendControl(action: String, detail: String? = nil, toTelemetrySocket socketPath: String) {
        var payload: [String: Any] = [
            "source": "menubar_control",
            "phase": "control",
            "label": action,
            "tsUnixMs": UInt64(Date().timeIntervalSince1970 * 1000),
        ]
        if let detail {
            payload["detail"] = detail
        }
        guard var frame = try? JSONSerialization.data(withJSONObject: payload) else { return }
        frame.append(UInt8(ascii: "\n"))
        sendRawFrame(frame, to: socketPath, retryDelaysMs: [])
    }

    private static func sendRawFrame(_ frame: Data, to path: String, retryDelaysMs: [Int]) {
        DispatchQueue.global(qos: .utility).async {
            let err = writeFrameBlocking(frame, to: path, timeoutMs: 250)
            guard err != 0 else { return }
            guard err == ENOENT || err == ECONNREFUSED || err == EAGAIN else { return }
            for delayMs in retryDelaysMs {
                Thread.sleep(forTimeInterval: Double(delayMs) / 1000.0)
                let retryErr = writeFrameBlocking(frame, to: path, timeoutMs: 250)
                if retryErr == 0 { return }
                if retryErr != ENOENT && retryErr != ECONNREFUSED && retryErr != EAGAIN { return }
            }
        }
    }

    /// Returns 0 on success, or the POSIX errno from `connect`/`write` on failure.
    private static func writeFrameBlocking(_ frame: Data, to path: String, timeoutMs: Int) -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno }
        defer { Darwin.close(fd) }

        var tv = timeval(
            tv_sec: timeoutMs / 1000,
            tv_usec: __darwin_suseconds_t((timeoutMs % 1000) * 1000)
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return ENAMETOOLONG }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<bytes.count { raw[i] = bytes[i] }
            raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return errno }
        var writeErr: Int32 = 0
        frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < frame.count {
                let n = Darwin.write(fd, base.advanced(by: written), frame.count - written)
                if n <= 0 {
                    writeErr = errno
                    break
                }
                written += n
            }
        }
        return writeErr
    }
}

/// Leader-side Unix socket listener accepting `MenuBarHubMessage` frames from follower runtimes.
/// User-private (`0600`) and verified with `getpeereid` (`LOCAL_PEERCRED`).
final class MenuBarHubListener: @unchecked Sendable {
    private static let maxFrameBytes = 65_536
    private let socketPath: String
    private let queue = DispatchQueue(label: "com.johnoba.useui.menubar.hub", qos: .utility)
    private let onMessage: @Sendable (MenuBarHubMessage) -> Void
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let expectedUID = geteuid()

    init(socketPath: String, onMessage: @escaping @Sendable (MenuBarHubMessage) -> Void) {
        self.socketPath = socketPath
        self.onMessage = onMessage
    }

    func start() {
        queue.sync {
            openAndListenLocked()
        }
    }

    func stop() {
        queue.sync {
            acceptSource?.cancel()
            acceptSource = nil
            if listenFD >= 0 {
                Darwin.close(listenFD)
                listenFD = -1
            }
            unlink(socketPath)
        }
    }

    private func openAndListenLocked() {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < maxLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<bytes.count { raw[i] = bytes[i] }
            raw[bytes.count] = 0
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            return
        }
        chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            return
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        listenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainConnectionsLocked()
        }
        source.resume()
        acceptSource = source
    }

    private func drainConnectionsLocked() {
        guard listenFD >= 0 else { return }
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            defer { Darwin.close(clientFD) }

            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == expectedUID else {
                continue
            }

            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var rcvTimeout = timeval(tv_sec: 0, tv_usec: 250_000)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))

            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while data.count < Self.maxFrameBytes {
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                data.append(buf, count: n)
                if buf.prefix(n).contains(UInt8(ascii: "\n")) { break }
            }
            for line in data.split(separator: UInt8(ascii: "\n")) {
                if let msg = try? JSONDecoder().decode(MenuBarHubMessage.self, from: Data(line)) {
                    onMessage(msg)
                }
            }
        }
    }
}

/// Watches arbitrary follower host PIDs via kernel `EVFILT_PROC` `NOTE_EXIT` so the single
/// Menu Bar Leader immediately updates its session count badge when any follower exits or dies.
final class PeerExitWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.johnoba.useui.menubar.peers", qos: .utility)
    private var sources: [pid_t: DispatchSourceProcess] = [:]
    private let onExit: @Sendable (pid_t) -> Void

    init(onExit: @escaping @Sendable (pid_t) -> Void) {
        self.onExit = onExit
    }

    func watch(pids: [pid_t]) {
        queue.async { [weak self] in
            guard let self else { return }
            let desired = Set(pids)
            for (pid, source) in self.sources where !desired.contains(pid) {
                source.cancel()
                self.sources.removeValue(forKey: pid)
            }
            for pid in desired where pid > 1 && self.sources[pid] == nil {
                guard Darwin.kill(pid, 0) == 0 else {
                    self.onExit(pid)
                    continue
                }
                let source = DispatchSource.makeProcessSource(
                    identifier: pid,
                    eventMask: .exit,
                    queue: self.queue
                )
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.sources.removeValue(forKey: pid)?.cancel()
                    self.onExit(pid)
                }
                self.sources[pid] = source
                source.resume()
            }
        }
    }

    func stopAll() {
        queue.sync {
            for source in sources.values {
                source.cancel()
            }
            sources.removeAll()
        }
    }
}
