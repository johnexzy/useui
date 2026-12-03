import Darwin
import Foundation

struct BrowserWindowBounds: Decodable, Sendable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct BrowserPageSummary: Decodable, Sendable {
    let url: String
    let title: String
    let ok: Bool?
    let elapsedMs: UInt64?
}

/// Structured telemetry frame pushed from `useui` Rust host to `useui-runtime` over a
/// user-private (`0600`) Unix domain socket verified with `LOCAL_PEERCRED`.
struct HostTelemetryEvent: Decodable, Sendable {
    let source: String
    let phase: String
    let label: String
    let detail: String?
    let url: String?
    let tabId: Int?
    let tabTitle: String?
    let tabActive: Bool?
    let dedicatedWindow: Bool?
    let actionKind: String?
    let scrollDirection: String?
    let targetPid: UInt32?
    let targetWindowId: UInt32?
    let windowBounds: BrowserWindowBounds?
    let snippet: String?
    let pages: [BrowserPageSummary]?
    let nx: Double?
    let ny: Double?
    let frameBase64: String?
    let tsUnixMs: UInt64
}

/// Lightweight fire-and-forget Unix socket client for sending UI control actions
/// (`setPreferences`, `focusTab`) directly to UseUI's existing `0600` browser bridge socket.
enum BrowserBridgeControl {
    static func bridgeSocketPath() -> String {
        let env = ProcessInfo.processInfo.environment
        for key in ["USEUI_BROWSER_BRIDGE_SOCK", "CUA_BROWSER_BRIDGE_SOCK"] {
            if let custom = env[key], !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return custom
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.johnoba.useui/bridge.sock").path
    }

    static func send(action: String, params: [String: Any]) {
        let payload: [String: Any] = [
            "id": "ui-\(UInt64(Date().timeIntervalSince1970 * 1000))",
            "action": action,
            "params": params,
            "timeoutMs": 3000,
        ]
        guard var mutableData = try? JSONSerialization.data(withJSONObject: payload) else { return }
        mutableData.append(UInt8(ascii: "\n"))
        let frame = mutableData
        let path = bridgeSocketPath()

        DispatchQueue.global(qos: .userInitiated).async {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }

            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return }
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for i in 0..<bytes.count { raw[i] = bytes[i] }
                raw[bytes.count] = 0
            }
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else { return }
            frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < frame.count {
                    let n = Darwin.write(fd, base.advanced(by: written), frame.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
            var replyBuf = [UInt8](repeating: 0, count: 512)
            _ = Darwin.read(fd, &replyBuf, replyBuf.count)
        }
    }
}

/// Event-driven Unix domain socket listener that receives browser/host activity updates
/// with zero polling and zero changes to the v1 AX wire protocol.
final class TelemetryListener: @unchecked Sendable {
    private static let maxFrameBytes = 1_048_576
    private let socketPath: String
    private let queue = DispatchQueue(label: "com.johnoba.useui.telemetry", qos: .utility)
    private let onEvent: @Sendable (HostTelemetryEvent) -> Void
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let expectedUID = geteuid()

    init(socketPath: String, onEvent: @escaping @Sendable (HostTelemetryEvent) -> Void) {
        self.socketPath = socketPath
        self.onEvent = onEvent
    }

    func start() {
        queue.async { [weak self] in
            self?.openAndListen()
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

    private func openAndListen() {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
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
            for i in 0..<bytes.count {
                raw[i] = bytes[i]
            }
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
            self?.drainConnections()
        }
        source.resume()
        acceptSource = source
    }

    private func drainConnections() {
        guard listenFD >= 0 else { return }
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            defer { Darwin.close(clientFD) }

            // Verify peer UID via LOCAL_PEERCRED (getpeereid) before reading a byte.
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == expectedUID else {
                continue
            }

            // macOS accept() inherits O_NONBLOCK from listenFD; clear it on the accepted socket
            // with a bounded SO_RCVTIMEO so frames larger than the 8KB kernel socket buffer
            // (such as base64 browser previews) never truncate on EAGAIN.
            let currentFlags = fcntl(clientFD, F_GETFL, 0)
            if currentFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, currentFlags & ~O_NONBLOCK)
            }
            var rcvTimeout = timeval(tv_sec: 0, tv_usec: 500_000)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
            var rcvBuf: Int32 = 262_144
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

            var data = Data()
            var buf = [UInt8](repeating: 0, count: 32_768)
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
                if let event = try? JSONDecoder().decode(HostTelemetryEvent.self, from: Data(line)) {
                    onEvent(event)
                }
            }
        }
    }
}
