import Foundation
@testable import UseUISetupCore
import XCTest

final class SetupCoreTests: XCTestCase {
    private var home: URL!
    private var env: SetupEnvironment!
    private let host = "/Applications/UseUI.app/Contents/MacOS/useui"

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: "/tmp").appendingPathComponent("us-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Applications"), withIntermediateDirectories: true)
        env = SetupEnvironment(home: home, applicationDirectories: [home.appendingPathComponent("Applications")], hostPath: host)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func client(_ id: String) -> ClientDescriptor { ClientDescriptor.all.first { $0.id == id }! }

    private func write(_ json: String, to client: ClientDescriptor) throws {
        let url = env.configURL(for: client)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    private func read(_ client: ClientDescriptor) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: env.configURL(for: client))) as? [String: Any])
    }

    func testDetectsClientsByAppOrConfig() throws {
        XCTAssertTrue(env.installedClients().isEmpty)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Applications/Claude.app"), withIntermediateDirectories: true)
        try write("{}", to: client("cursor"))
        XCTAssertEqual(env.installedClients().map(\.id), ["claude-desktop", "cursor"])
    }

    func testConnectCreatesMissingConfig() throws {
        let desktop = client("claude-desktop")
        XCTAssertEqual(env.state(of: desktop), .notConnected)
        XCTAssertNil(try env.connect(desktop, allowForeground: false))
        XCTAssertEqual(env.state(of: desktop), .connected(allowForeground: false))
        let entry = try XCTUnwrap((try read(desktop)["mcpServers"] as? [String: Any])?["useui"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, host)
        XCTAssertEqual(entry["args"] as? [String], [])
        XCTAssertNil(entry["type"])
    }

    func testConnectKeepsOtherServersAndBacksUp() throws {
        let cursor = client("cursor")
        try write(#"{"mcpServers":{"other":{"command":"/bin/other"}},"theme":"dark"}"#, to: cursor)
        let backup = try XCTUnwrap(try env.connect(cursor, allowForeground: true, now: Date(timeIntervalSince1970: 0)))
        let root = try read(cursor)
        XCTAssertEqual(root["theme"] as? String, "dark")
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        XCTAssertNotNil(servers["other"])
        XCTAssertEqual(env.state(of: cursor), .connected(allowForeground: true))
        XCTAssertTrue(String(decoding: try Data(contentsOf: backup), as: UTF8.self).contains("/bin/other"))
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("mcp.json.useui-backup-"))
    }

    func testVSCodeUsesServersKeyAndStdioType() throws {
        let vscode = client("vscode")
        try env.connect(vscode, allowForeground: false)
        let entry = try XCTUnwrap((try read(vscode)["servers"] as? [String: Any])?["useui"] as? [String: Any])
        XCTAssertEqual(entry["type"] as? String, "stdio")
    }

    func testOutdatedAndUnreadableStates() throws {
        let windsurf = client("windsurf")
        try write(#"{"mcpServers":{"useui":{"command":"/old/build/useui"}}}"#, to: windsurf)
        XCTAssertEqual(env.state(of: windsurf), .outdated)
        try env.connect(windsurf, allowForeground: false)
        XCTAssertEqual(env.state(of: windsurf), .connected(allowForeground: false))

        let vscode = client("vscode")
        let jsonc = "{\n  // comment\n  \"servers\": {}\n}"
        try write(jsonc, to: vscode)
        XCTAssertEqual(env.state(of: vscode), .unreadable)
        XCTAssertThrowsError(try env.connect(vscode, allowForeground: false)) { error in
            XCTAssertEqual(error as? SetupError, .unreadableConfig("mcp.json"))
        }
        XCTAssertEqual(String(decoding: try Data(contentsOf: env.configURL(for: vscode)), as: UTF8.self), jsonc)
    }

    func testConnectPreservesFilePermissions() throws {
        let desktop = client("claude-desktop")
        try write("{}", to: desktop)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: env.configURL(for: desktop).path)
        try env.connect(desktop, allowForeground: false)
        let mode = try FileManager.default.attributesOfItem(atPath: env.configURL(for: desktop).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testPersonalSkillInstallAndUpdate() throws {
        let bundled = home.appendingPathComponent("SKILL.md")
        try Data("v2".utf8).write(to: bundled)
        XCTAssertEqual(env.skillState(bundled: bundled), .notInstalled)
        try env.installPersonalSkill(from: bundled)
        XCTAssertEqual(env.skillState(bundled: bundled), .installed)
        try Data("v3".utf8).write(to: bundled)
        XCTAssertEqual(env.skillState(bundled: bundled), .outdated)
        try env.installPersonalSkill(from: bundled)
        XCTAssertEqual(env.skillState(bundled: bundled), .installed)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: env.personalSkillURL.deletingLastPathComponent().path)
        XCTAssertTrue(siblings.contains { $0.hasPrefix("SKILL.md.useui-backup-") })
    }

    func testBrowserDetectionAndSocketProbe() throws {
        XCTAssertFalse(env.browserBridgeInstalled())
        XCTAssertFalse(env.extensionConnected())
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Applications/Brave Browser.app"), withIntermediateDirectories: true)
        XCTAssertEqual(env.installedBrowsers().map(\.name), ["Brave Browser"])
        let hosts = home.appendingPathComponent("Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts")
        try FileManager.default.createDirectory(at: hosts, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: hosts.appendingPathComponent("com.johnoba.useui.browser.json"))
        XCTAssertTrue(env.browserBridgeInstalled())

        // A listening socket at the bridge path counts as a connected extension.
        let socketURL = env.bridgeSocketURL
        try FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd); unlink(socketURL.path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: socketURL.path.utf8)
            buffer[socketURL.path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(fd, 1), 0)
        XCTAssertTrue(env.extensionConnected())
    }

    func testAgentPermissionsComeFromTheAgent() throws {
        let host = home.appendingPathComponent("UseUI.app/Contents/MacOS/useui")
        let agent = AgentPermissions.agentExecutable(nextTo: host)
        XCTAssertEqual(agent.path, home.appendingPathComponent("UseUI.app/Contents/Helpers/UseUI Agent.app/Contents/MacOS/useui-runtime").path)
        XCTAssertNil(AgentPermissions.read(agent: agent))

        try FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        let log = home.appendingPathComponent("requests")
        try Data("""
        #!/bin/sh
        if [ "$1" = --permissions ]; then echo '{"accessibility":true,"screenRecording":false}'; else echo "$1" >> '\(log.path)'; fi
        """.utf8).write(to: agent)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent.path)
        XCTAssertEqual(AgentPermissions.read(agent: agent), AgentPermissions(accessibility: true, screenRecording: false))
        AgentPermissions.request(.screenRecording, agent: agent)
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "--request-screen-recording\n")
    }
}
