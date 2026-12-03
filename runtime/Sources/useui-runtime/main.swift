import AppKit
import UseUIProtocol
import UseUIRuntime
import Darwin
import Foundation

final class RuntimeProcess: @unchecked Sendable {
    private let visualFeedback: Bool
    private let livePreview: Bool
    private let menuBar: Bool
    private let telemetrySocketPath: String?
    private let visualIdentity: RuntimeVisualIdentity
    private let hostPid: pid_t?
    private var session: RuntimeSession!
    private var output: OutputPump!
    private var signals: [DispatchSourceSignal] = []
    private let lock = NSLock()
    private var exitCode: Int32 = 0
    private var stopped = false

    init(visualFeedback: Bool, livePreview: Bool, menuBar: Bool, telemetrySocketPath: String?,
         visualIdentity: RuntimeVisualIdentity, hostPid: pid_t?) {
        self.visualFeedback = visualFeedback
        self.livePreview = livePreview
        self.menuBar = menuBar
        self.telemetrySocketPath = telemetrySocketPath
        self.visualIdentity = visualIdentity
        self.hostPid = hostPid
    }

    func start(preinstalledSignals: [DispatchSourceSignal] = []) {
        signal(SIGPIPE, SIG_IGN)
        signals = preinstalledSignals
        output = OutputPump(write: { try FileHandle.standardOutput.write(contentsOf: $0) },
                            onFailure: { [weak self] in self?.session.shutdown() })
        session = RuntimeSession(visualFeedback: visualFeedback, livePreview: livePreview,
                                 menuBar: menuBar, telemetrySocketPath: telemetrySocketPath,
                                 visualIdentity: visualIdentity,
                                 onQuit: { [weak self] in self?.requestGracefulQuit() },
                                 onQuitAll: { [weak self] in self?.requestGracefulQuitAll() },
                                 emit: { [weak self] response in
            guard let self else { return }
            do { try self.output.send(response) }
            catch { self.diagnostic("output_failure"); self.session.shutdown() }
        }, emitProgress: { [weak self] progress in
            guard let self else { throw NativeFailure(.nativeFailed, "runtime output unavailable") }
            return try self.output.sendProgress(progress)
        }, didShutdown: { [weak self] in self?.finish() })
        for source in signals {
            source.setEventHandler { [weak self] in self?.session.shutdown() }
        }
        if signals.isEmpty {
            for number in [SIGTERM, SIGINT] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { [weak self] in self?.session.shutdown() }
                source.resume()
                signals.append(source)
            }
        }
    }
    func startReading() {
        DispatchQueue.global(qos: .userInitiated).async { self.readInput() }
    }
    private func readInput() {
        var framer = LineFramer()
        do {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if count == 0 { break }
                let bytes = Data(buffer.prefix(count))
                for line in try framer.append(bytes) {
                    let receivedAt = DispatchTime.now().uptimeNanoseconds
                    guard case .request(let request) = try Frame.decodeLine(line) else {
                        throw ContractError("stdin accepts request frames only")
                    }
                    session.receive(request, receivedAt: receivedAt, frameBytes: line.count)
                }
            }
            try framer.finish()
        } catch {
            lock.lock(); exitCode = 64; lock.unlock()
            diagnostic("invalid_input")
        }
        session.shutdown()
    }
    private func finish() {
        output.finish { self.stop() }
        // A peer that stops reading stdout cannot prevent process cleanup on EOF/SIGTERM.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { self.stop() }
    }
    private func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        lock.unlock()
        if visualFeedback || livePreview {
            DispatchQueue.main.async {
                let app = NSApplication.shared
                app.stop(nil)
                // Wake AppKit's next-event loop without posting any system input.
                if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    app.postEvent(wake, atStart: true)
                }
            }
        } else {
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetMain()) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
    private func requestGracefulQuit() {
        // When hosted by `useui`, signal our verified direct parent so it cancels MCP,
        // sends clean EOF (triggering Live View's closing tick), and releases its SessionLease.
        if let hostPid, hostPid > 1, getppid() == hostPid {
            if Darwin.kill(hostPid, SIGTERM) == 0 {
                return
            }
        }
        session.shutdown()
    }

    private func requestGracefulQuitAll() {
        let selfHost = hostPid
        for pid in UseUISessionRegistry.activeHostPIDs() where pid != selfHost {
            _ = Darwin.kill(pid, SIGTERM)
        }
        requestGracefulQuit()
    }

    func result() -> Int32 { lock.lock(); defer { lock.unlock() }; return exitCode }
    func shouldRun() -> Bool { lock.lock(); defer { lock.unlock() }; return !stopped }
    private func diagnostic(_ message: String) {
        try? FileHandle.standardError.write(contentsOf: Data(("useui-runtime: " + message + "\n").utf8))
    }
}

private final class EarlySignalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    func mark() { lock.lock(); signalled = true; lock.unlock() }
    var triggered: Bool { lock.lock(); defer { lock.unlock() }; return signalled }
}

/// Inside UseUI Agent.app the runtime answers to macOS for its own privacy permissions, so
/// Accessibility and Screen Recording are granted once to UseUI Agent instead of to every app
/// that starts an agent. Re-executes in place (same pid and pipes) with responsibility disclaimed.
private func becomeResponsibleForSelf() {
    let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    guard Bundle.main.bundleIdentifier != nil, let path = Bundle.main.executablePath,
          let responsible = dlsym(defaultHandle, "responsibility_get_pid_responsible_for_pid"),
          let disclaim = dlsym(defaultHandle, "responsibility_spawnattrs_setdisclaim") else { return }
    typealias Responsible = @convention(c) (pid_t) -> pid_t
    typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    guard unsafeBitCast(responsible, to: Responsible.self)(getpid()) != getpid() else { return }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC))
    _ = unsafeBitCast(disclaim, to: Disclaim.self)(&attributes, 1)
    // Returns only if the exec failed; the runtime then carries on under its launcher's permissions.
    posix_spawn(nil, path, nil, &attributes, CommandLine.unsafeArgv, environ)
    posix_spawnattr_destroy(&attributes)
}

/// `--permissions` prints the grants as JSON; `--request-accessibility` and `--request-screen-recording`
/// add UseUI Agent to the matching System Settings list and show the system prompt.
private func runPermissionCommand(_ command: String) -> Never {
    switch command {
    case "--permissions":
        print("{\"accessibility\":\(AXIsProcessTrusted()),\"screenRecording\":\(CGPreflightScreenCaptureAccess())}")
    case "--request-accessibility":
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    case "--request-screen-recording":
        _ = CGRequestScreenCaptureAccess()
    default:
        FileHandle.standardError.write(Data("useui-runtime: unknown argument \(command)\n".utf8))
        exit(64)
    }
    exit(0)
}

becomeResponsibleForSelf()
if CommandLine.arguments.count > 1 { runPermissionCommand(CommandLine.arguments[1]) }

MainActor.assumeIsolated {
    // Mask termination signals before AppKit initialization so SIGTERM/SIGINT during startup exits cleanly.
    signal(SIGPIPE, SIG_IGN)
    let earlyStop = EarlySignalFlag()
    var earlySignals: [DispatchSourceSignal] = []
    for number in [SIGTERM, SIGINT] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { earlyStop.mark() }
        source.resume()
        earlySignals.append(source)
    }

    let environment = ProcessInfo.processInfo.environment
    let feedbackRequested = environment["USEUI_VISUAL_FEEDBACK"] == "1" || environment["CUA_VISUAL_FEEDBACK"] == "1"
    let previewRequested = environment["USEUI_LIVE_PREVIEW"] == "1" || environment["CUA_LIVE_PREVIEW"] == "1"
    let menuBarRequested = (feedbackRequested || previewRequested) && environment["USEUI_MENUBAR"] != "0"
    let telemetrySocketPath = environment["USEUI_TELEMETRY_SOCK"]
    let hostPid = environment["USEUI_HOST_PID"].flatMap { Int32($0) }
    let sessionSlot = Int(environment["USEUI_SESSION_SLOT"] ?? "0") ?? 0
    let visualIdentity = RuntimeVisualIdentity(
        sessionId: environment["USEUI_SESSION_ID"] ?? "default",
        slot: sessionSlot,
        label: environment["USEUI_SESSION_LABEL"] ?? (sessionSlot == 0 ? "UseUI" : "UseUI · \(sessionSlot + 1)")
    )
    let useAppKit = (feedbackRequested || previewRequested) && NSApplication.shared.setActivationPolicy(.accessory)
    if earlyStop.triggered { exit(0) }
    let process = RuntimeProcess(visualFeedback: useAppKit && feedbackRequested,
                                 livePreview: useAppKit && previewRequested,
                                 menuBar: useAppKit && menuBarRequested,
                                 telemetrySocketPath: useAppKit ? telemetrySocketPath : nil,
                                 visualIdentity: visualIdentity,
                                 hostPid: hostPid)
    process.start(preinstalledSignals: earlySignals)
    if earlyStop.triggered { exit(0) }
    if process.shouldRun() {
        process.startReading()
        if useAppKit { NSApplication.shared.run() }
        else { CFRunLoopRun() }
    }
    exit(process.result())
}
