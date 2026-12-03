import Darwin
import Foundation

/// MCP clients UseUI can connect to automatically, with where each keeps its user-level server list.
struct ClientDescriptor: Equatable, Sendable {
    enum Style: Sendable { case standard, vscode }

    let id: String
    let name: String
    /// App bundles that show the client is installed (looked up in /Applications and ~/Applications).
    let apps: [String]
    /// Config file relative to the home folder.
    let configPath: String
    let serversKey: String
    let style: Style
    /// Claude Code is changed through its own CLI, which owns `~/.claude.json`.
    let usesClaudeCLI: Bool

    static let all: [ClientDescriptor] = [
        ClientDescriptor(id: "claude-code", name: "Claude Code", apps: [], configPath: ".claude.json",
                         serversKey: "mcpServers", style: .standard, usesClaudeCLI: true),
        ClientDescriptor(id: "claude-desktop", name: "Claude Desktop", apps: ["Claude.app"],
                         configPath: "Library/Application Support/Claude/claude_desktop_config.json",
                         serversKey: "mcpServers", style: .standard, usesClaudeCLI: false),
        ClientDescriptor(id: "cursor", name: "Cursor", apps: ["Cursor.app"], configPath: ".cursor/mcp.json",
                         serversKey: "mcpServers", style: .standard, usesClaudeCLI: false),
        ClientDescriptor(id: "windsurf", name: "Windsurf", apps: ["Windsurf.app"],
                         configPath: ".codeium/windsurf/mcp_config.json",
                         serversKey: "mcpServers", style: .standard, usesClaudeCLI: false),
        ClientDescriptor(id: "vscode", name: "VS Code", apps: ["Visual Studio Code.app"],
                         configPath: "Library/Application Support/Code/User/mcp.json",
                         serversKey: "servers", style: .vscode, usesClaudeCLI: false),
        ClientDescriptor(id: "antigravity", name: "Antigravity", apps: ["Antigravity.app"],
                         configPath: ".gemini/config/mcp_config.json",
                         serversKey: "mcpServers", style: .standard, usesClaudeCLI: false),
    ]
}

enum ClientState: Equatable, Sendable {
    case notConnected
    case connected(allowForeground: Bool)
    /// A `useui` entry exists but launches a different copy of UseUI.
    case outdated
    /// The config file exists but is not plain JSON (for example JSON with comments).
    case unreadable
}

/// What UseUI Agent holds in System Settings › Privacy & Security. The runtime ships as its own
/// app inside UseUI.app, so these grants cover every MCP client that starts it.
struct AgentPermissions: Decodable, Equatable, Sendable {
    var accessibility: Bool
    var screenRecording: Bool

    enum Request: String, Sendable {
        case accessibility = "--request-accessibility"
        case screenRecording = "--request-screen-recording"
    }

    /// `Contents/Helpers/UseUI Agent.app` next to the `useui` server in `Contents/MacOS`.
    static func agentExecutable(nextTo host: URL) -> URL {
        host.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/UseUI Agent.app/Contents/MacOS/useui-runtime")
    }

    /// Asks the agent itself, since only it knows what macOS granted to it.
    static func read(agent: URL) -> AgentPermissions? {
        try? JSONDecoder().decode(AgentPermissions.self, from: run(agent, "--permissions"))
    }

    /// Adds UseUI Agent to the System Settings list and shows the system prompt.
    static func request(_ request: Request, agent: URL) {
        _ = run(agent, request.rawValue)
    }

    private static func run(_ agent: URL, _ argument: String) -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = agent
        process.arguments = [argument]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return Data() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }
}

enum SkillState: Equatable, Sendable { case notInstalled, installed, outdated }

struct BrowserApp: Equatable, Sendable {
    let name: String
    let url: URL
}

enum SetupError: LocalizedError, Equatable {
    case unreadableConfig(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableConfig(let file): "\(file) isn’t plain JSON, so UseUI left it alone. Use Copy config instead."
        case .commandFailed(let message): message
        }
    }
}

/// Everything the Setup window reads or changes, rooted at a home folder so tests can use a scratch one.
struct SetupEnvironment: Sendable {
    static let serverName = "useui"
    static let serverEnv = ["USEUI_VISUAL_FEEDBACK": "1", "USEUI_LIVE_PREVIEW": "1"]
    static let browserApps = ["Google Chrome", "Arc", "Brave Browser", "Microsoft Edge", "Chromium"]
    static let bridgeRoots = ["Google/Chrome", "BraveSoftware/Brave-Browser", "Chromium", "Arc/User Data", "Microsoft Edge"]

    var home: URL
    var applicationDirectories: [URL]
    var hostPath: String

    static func current(hostPath: String) -> SetupEnvironment {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return SetupEnvironment(home: home,
                                applicationDirectories: [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")],
                                hostPath: hostPath)
    }

    // MARK: Clients

    func configURL(for client: ClientDescriptor) -> URL { home.appendingPathComponent(client.configPath) }

    func claudeCLI() -> URL? {
        let candidates = [".local/bin/claude", ".claude/local/claude"].map { home.appendingPathComponent($0).path }
            + ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    func isInstalled(_ client: ClientDescriptor) -> Bool {
        if client.usesClaudeCLI { return claudeCLI() != nil }
        let appFound = client.apps.contains { app in
            applicationDirectories.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent(app).path) }
        }
        return appFound || FileManager.default.fileExists(atPath: configURL(for: client).path)
    }

    func installedClients() -> [ClientDescriptor] { ClientDescriptor.all.filter(isInstalled) }

    func state(of client: ClientDescriptor) -> ClientState {
        let url = configURL(for: client)
        guard let data = try? Data(contentsOf: url) else { return .notConnected }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .unreadable }
        guard let servers = root[client.serversKey] as? [String: Any],
              let entry = servers[Self.serverName] as? [String: Any] else { return .notConnected }
        guard entry["command"] as? String == hostPath else { return .outdated }
        let args = entry["args"] as? [String] ?? []
        return .connected(allowForeground: args.contains("--allow-foreground"))
    }

    static func entry(command: String, allowForeground: Bool, style: ClientDescriptor.Style) -> [String: Any] {
        var value: [String: Any] = [
            "command": command,
            "args": allowForeground ? ["--allow-foreground"] : [String](),
            "env": serverEnv,
        ]
        if style == .vscode { value["type"] = "stdio" }
        return value
    }

    /// Returns `config` with UseUI's server entry set, keeping every other key.
    static func merged(config: Data?, serversKey: String, entry: [String: Any]) throws -> Data {
        var root: [String: Any] = [:]
        if let config, !config.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            guard let parsed = try? JSONSerialization.jsonObject(with: config) as? [String: Any] else {
                throw SetupError.unreadableConfig("The config file")
            }
            root = parsed
        }
        var servers = root[serversKey] as? [String: Any] ?? [:]
        servers[serverName] = entry
        root[serversKey] = servers
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Adds or updates UseUI in one client. File-based clients get a timestamped backup next to the original.
    @discardableResult
    func connect(_ client: ClientDescriptor, allowForeground: Bool, now: Date = Date()) throws -> URL? {
        let entry = Self.entry(command: hostPath, allowForeground: allowForeground, style: client.style)
        if client.usesClaudeCLI {
            try connectWithClaudeCLI(entry)
            guard state(of: client) == .connected(allowForeground: allowForeground) else {
                throw SetupError.commandFailed("the claude command finished but didn’t save the server. Use Copy config instead.")
            }
            return nil
        }

        let url = configURL(for: client)
        let files = FileManager.default
        let existing = try? Data(contentsOf: url)
        let data: Data
        do { data = try Self.merged(config: existing, serversKey: client.serversKey, entry: entry) } catch {
            throw SetupError.unreadableConfig(url.lastPathComponent)
        }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var backup: URL?
        let permissions = (try? files.attributesOfItem(atPath: url.path))?[.posixPermissions]
        if let existing {
            let stamp = Self.stamp(now)
            let target = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).useui-backup-\(stamp)")
            try existing.write(to: target, options: .atomic)
            backup = target
        }
        try (data + Data("\n".utf8)).write(to: url, options: .atomic)
        if let permissions { try? files.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
        return backup
    }

    private func connectWithClaudeCLI(_ entry: [String: Any]) throws {
        guard let cli = claudeCLI() else { throw SetupError.commandFailed("the claude command wasn’t found.") }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        _ = run(cli, ["mcp", "remove", Self.serverName, "--scope", "user"])
        let (status, output) = run(cli, ["mcp", "add-json", Self.serverName, json, "--scope", "user"])
        guard status == 0 else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SetupError.commandFailed(detail.isEmpty ? "Claude Code couldn’t add UseUI (exit \(status))." : detail)
        }
    }

    private func run(_ executable: URL, _ arguments: [String]) -> (Int32, String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["PATH"] = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
                               "/usr/bin", "/bin"].joined(separator: ":")
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    // MARK: Skill

    var personalSkillURL: URL { home.appendingPathComponent(".claude/skills/useui/SKILL.md") }

    func skillState(bundled: URL) -> SkillState {
        guard let installed = try? Data(contentsOf: personalSkillURL) else { return .notInstalled }
        return installed == (try? Data(contentsOf: bundled)) ? .installed : .outdated
    }

    /// Installs the skill for every Claude Code project of this user. An older copy is kept as a backup.
    func installPersonalSkill(from bundled: URL, now: Date = Date()) throws {
        let files = FileManager.default
        let target = personalSkillURL
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: target.path) {
            let backup = target.deletingLastPathComponent().appendingPathComponent("SKILL.md.useui-backup-\(Self.stamp(now))")
            try files.moveItem(at: target, to: backup)
        }
        try files.copyItem(at: bundled, to: target)
    }

    // MARK: Browser

    func installedBrowsers() -> [BrowserApp] {
        Self.browserApps.compactMap { name in
            for directory in applicationDirectories {
                let url = directory.appendingPathComponent("\(name).app")
                if FileManager.default.fileExists(atPath: url.path) { return BrowserApp(name: name, url: url) }
            }
            return nil
        }
    }

    func browserBridgeInstalled() -> Bool {
        let support = home.appendingPathComponent("Library/Application Support")
        return Self.bridgeRoots.contains { root in
            FileManager.default.fileExists(atPath: support.appendingPathComponent(root)
                .appendingPathComponent("NativeMessagingHosts/com.johnoba.useui.browser.json").path)
        }
    }

    var stagedExtensionURL: URL { home.appendingPathComponent("Library/Application Support/UseUI/browser-extension") }
    var bridgeSocketURL: URL { home.appendingPathComponent("Library/Caches/com.johnoba.useui/bridge.sock") }

    /// True while a browser has the UseUI extension running: its native host listens on the bridge socket.
    func extensionConnected() -> Bool {
        let path = bridgeSocketURL.path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }
}
