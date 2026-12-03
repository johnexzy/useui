import AppKit

@main
struct UseUISetup {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        installMainMenu(on: app)
        let window = SetupWindow(hostURL: hostURL())
        app.setActivationPolicy(.regular)
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(window) { app.run() }
    }

    @MainActor
    private static func installMainMenu(on app: NSApplication) {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "UseUI")
        appMenu.addItem(
            withTitle: "Quit UseUI",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        app.mainMenu = mainMenu
    }

    private static func hostURL() -> URL? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let host = executable.deletingLastPathComponent().appendingPathComponent("useui")
        return FileManager.default.isExecutableFile(atPath: host.path) ? host : nil
    }

    static func configuration(hostURL: URL?, allowForeground: Bool) -> String? {
        guard let host = hostURL else { return nil }
        let args = allowForeground ? ["--allow-foreground"] : [String]()
        let value = [
            "mcpServers": [
                "useui": [
                    "command": host.path,
                    "args": args,
                    "env": ["USEUI_VISUAL_FEEDBACK": "1", "USEUI_LIVE_PREVIEW": "1"],
                ] as [String: Any],
            ],
        ]
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// True when a Native Messaging manifest for the bridge exists in any supported Chromium profile root.
    static func browserBridgeInstalled() -> Bool {
        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let roots = ["Google/Chrome", "BraveSoftware/Brave-Browser", "Chromium", "Arc/User Data", "Microsoft Edge"]
        return roots.contains { root in
            FileManager.default.fileExists(atPath: support
                .appendingPathComponent(root)
                .appendingPathComponent("NativeMessagingHosts/com.johnoba.useui.browser.json").path)
        }
    }
}

// MARK: - Look

private enum Palette {
    static let ink = NSColor(srgbRed: 16 / 255, green: 28 / 255, blue: 44 / 255, alpha: 1)
    static let surface = NSColor(srgbRed: 18 / 255, green: 30 / 255, blue: 46 / 255, alpha: 1)
    static let raised = NSColor(srgbRed: 26 / 255, green: 43 / 255, blue: 66 / 255, alpha: 1)
    static let line = paper.withAlphaComponent(0.08)
    static let paper = NSColor(srgbRed: 242 / 255, green: 247 / 255, blue: 245 / 255, alpha: 1)
    static let fog = NSColor(srgbRed: 147 / 255, green: 163 / 255, blue: 180 / 255, alpha: 1)
    static let fogDim = NSColor(srgbRed: 108 / 255, green: 125 / 255, blue: 143 / 255, alpha: 1)
    static let mint = NSColor(srgbRed: 102 / 255, green: 233 / 255, blue: 188 / 255, alpha: 1)
    static let coral = NSColor(srgbRed: 242 / 255, green: 95 / 255, blue: 92 / 255, alpha: 1)

    static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = paper,
                      wraps: Bool = false) -> NSTextField {
        let field = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        if wraps { field.preferredMaxLayoutWidth = 380 }
        return field
    }
}

private final class FillView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(_ color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

/// Mint-filled or raised pill button, drawn by hand so it keeps the brand look in any system accent colour.
private final class PillButton: NSButton {
    enum Style { case primary, secondary }
    var style: Style { didSet { needsDisplay = true } }
    private let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)

    init(_ title: String, style: Style, target: AnyObject, action: Selector) {
        self.style = style
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        setButtonType(.momentaryPushIn)
    }

    required init?(coder: NSCoder) { nil }

    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    override var intrinsicContentSize: NSSize {
        let width = (title as NSString).size(withAttributes: [.font: titleFont]).width
        return NSSize(width: max(96, ceil(width) + 28), height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        var fill = style == .primary ? Palette.mint : Palette.raised
        var text = style == .primary ? Palette.ink : Palette.paper
        if !isEnabled { fill = Palette.raised.withAlphaComponent(0.5); text = Palette.fogDim }
        if isHighlighted { fill = fill.blended(withFraction: 0.18, of: .black) ?? fill }
        fill.setFill()
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        shape.fill()
        if style == .secondary {
            Palette.line.setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5).stroke()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: text]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }
}

/// Numbered circle that turns into a Mint check once its step is done.
private final class StepBadge: NSView {
    let number: Int
    var done = false { didSet { needsDisplay = true } }

    init(_ number: Int) {
        self.number = number
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
        if done {
            Palette.mint.setFill()
            circle.fill()
            let check = NSBezierPath()
            check.move(to: NSPoint(x: 7.2, y: 12.4))
            check.line(to: NSPoint(x: 10.6, y: 8.8))
            check.line(to: NSPoint(x: 16.8, y: 15.4))
            check.lineWidth = 2
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            Palette.ink.setStroke()
            check.stroke()
        } else {
            Palette.line.setStroke()
            circle.lineWidth = 1.5
            circle.stroke()
            let text = "\(number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: Palette.fog,
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attributes)
        }
    }
}

/// One setup step: badge, title (with optional tag), description, and a single action on the right.
private final class StepRow: NSView {
    let badge: StepBadge
    let detail: NSTextField
    let note = Palette.label("", size: 10.5, weight: .semibold, color: Palette.fog)

    init(number: Int, title: String, optional: Bool, detail text: String, action: NSView, extra: NSView? = nil) {
        badge = StepBadge(number)
        detail = Palette.label(text, size: 12, color: Palette.fog, wraps: true)
        super.init(frame: .zero)
        let titleLabel = Palette.label(title, size: 13.5, weight: .semibold)
        let titleRow = NSStackView(views: [titleLabel, note])
        titleRow.spacing = 8
        note.isHidden = !optional
        note.stringValue = optional ? "Optional" : ""
        var lines: [NSView] = [titleRow, detail]
        if let extra { lines.append(extra) }
        let texts = NSStackView(views: lines)
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 4
        if extra != nil { texts.setCustomSpacing(10, after: detail) }

        for view in [badge, texts, action] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        action.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor),
            badge.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            texts.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 14),
            texts.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            texts.bottomAnchor.constraint(equalTo: bottomAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -20),
            action.trailingAnchor.constraint(equalTo: trailingAnchor),
            action.topAnchor.constraint(equalTo: topAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Step \(number): \(title)")
    }

    required init?(coder: NSCoder) { nil }
}

// MARK: - Window

@MainActor
private final class SetupWindow: NSWindow, NSWindowDelegate {
    private static let skillName = "useui"
    private static let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    private let hostURL: URL?

    private let modeControl = NSSegmentedControl(labels: ["Background only", "Allow foreground"], trackingMode: .selectOne, target: nil, action: nil)
    private let modeNote = Palette.label("", size: 11.5, color: Palette.fogDim, wraps: true)
    private let status = Palette.label("", size: 12, color: Palette.fog)
    private var copyButton: PillButton!
    private var bridgeButton: PillButton!
    private var connectRow: StepRow!
    private var accessRow: StepRow!
    private var bridgeRow: StepRow!
    private var skillRow: StepRow!

    init(hostURL: URL?) {
        self.hostURL = hostURL
        super.init(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
                   styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "UseUI"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = Palette.surface
        isMovableByWindowBackground = true
        delegate = self
        isReleasedWhenClosed = false
        contentView = buildContent()
        setContentSize(contentView!.fittingSize)
        refreshBridgeState()
        if hostURL == nil { showStatus("The bundled MCP server is missing. Reinstall UseUI from the disk image.", isError: true) }
    }

    private func buildContent() -> NSView {
        let root = FillView(Palette.surface)

        // Header
        let icon = NSImageView()
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") { icon.image = NSImage(contentsOf: url) }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        let heading = Palette.label("Set up UseUI", size: 22, weight: .semibold)
        let subheading = Palette.label("Let your agent use Mac apps and Chrome in the background while you keep working.",
                                       size: 13, color: Palette.fog, wraps: true)
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).map { "Version \($0)" } ?? ""
        let versionLabel = Palette.label(version, size: 11.5, color: Palette.fogDim)

        // Step 1: connect
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.controlSize = .regular
        modeControl.setAccessibilityLabel("Control mode")
        modeNote.translatesAutoresizingMaskIntoConstraints = false
        modeNote.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true // three lines, so switching modes never resizes the window
        let modeStack = NSStackView(views: [modeControl, modeNote])
        modeStack.orientation = .vertical
        modeStack.alignment = .leading
        modeStack.spacing = 6
        copyButton = PillButton("Copy config", style: .primary, target: self, action: #selector(copyConfiguration))
        copyButton.isEnabled = hostURL != nil
        copyButton.keyEquivalent = "\r"
        connectRow = StepRow(number: 1, title: "Connect your agent", optional: false,
                             detail: "Paste the config into Claude Code, Claude Desktop, Cursor or any MCP client, then reconnect it.",
                             action: copyButton, extra: modeStack)

        // Step 2: Accessibility
        accessRow = StepRow(number: 2, title: "Allow Accessibility", optional: false,
                            detail: "Turn it on for the app that runs your agent: your terminal, editor or desktop client. Without it, UseUI can’t see or act on windows.",
                            action: PillButton("Open Settings", style: .secondary, target: self, action: #selector(openAccessibility)))

        // Step 3: browser bridge
        bridgeButton = PillButton("Install", style: .secondary, target: self, action: #selector(installBrowserBridge))
        bridgeButton.isEnabled = hostURL != nil
        bridgeRow = StepRow(number: 3, title: "Browser bridge", optional: true,
                            detail: "Drives Chrome, Brave, Arc and Edge in background tabs. After installing, load the extension from chrome://extensions with Developer mode on.",
                            action: bridgeButton)

        // Step 4: skill
        skillRow = StepRow(number: 4, title: "Claude Code skill", optional: true,
                           detail: "Teaches Claude Code the UseUI workflow in one project.",
                           action: PillButton("Choose project…", style: .secondary, target: self, action: #selector(chooseSkillProject)))

        let done = PillButton("Done", style: .secondary, target: self, action: #selector(close))
        done.keyEquivalent = "\u{1b}"
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerTexts = NSStackView(views: [heading, subheading])
        headerTexts.orientation = .vertical
        headerTexts.alignment = .leading
        headerTexts.spacing = 4

        let steps = NSStackView()
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 0
        for (index, row) in [connectRow!, accessRow!, bridgeRow!, skillRow!].enumerated() {
            if index > 0 {
                let rule = FillView(Palette.line)
                rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
                steps.addArrangedSubview(rule)
                rule.widthAnchor.constraint(equalTo: steps.widthAnchor).isActive = true
                steps.setCustomSpacing(18, after: steps.arrangedSubviews[steps.arrangedSubviews.count - 2])
                steps.setCustomSpacing(18, after: rule)
            }
            steps.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: steps.widthAnchor).isActive = true
        }

        let card = FillView(Palette.ink)
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.borderWidth = 1
        card.layer?.borderColor = Palette.line.cgColor

        for view in [icon, headerTexts, versionLabel, card, steps, status, done] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        for view in [icon, headerTexts, versionLabel, card, status, done] { root.addSubview(view) }
        card.addSubview(steps)

        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 44),
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 32),
            icon.widthAnchor.constraint(equalToConstant: 56),
            icon.heightAnchor.constraint(equalToConstant: 56),
            headerTexts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 16),
            headerTexts.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            headerTexts.trailingAnchor.constraint(lessThanOrEqualTo: versionLabel.leadingAnchor, constant: -16),
            versionLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -32),
            versionLabel.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor),

            card.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 26),
            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            steps.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            steps.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            steps.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            steps.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),

            done.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 18),
            done.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),
            status.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 4),
            status.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: done.leadingAnchor, constant: -16),
        ])
        modeChanged()
        return root
    }

    private var allowForeground: Bool { modeControl.selectedSegment == 1 }

    func windowWillClose(_ notification: Notification) {
        NSApplication.shared.terminate(nil)
    }

    @objc private func modeChanged() {
        modeNote.stringValue = allowForeground
            ? "The agent may ask for your pointer and keyboard on a single call, for file pickers or canvas. UseUI checks that you aren’t using them first and restores focus afterwards."
            : "Everything happens through Accessibility and the browser bridge. Requests for pointer or keyboard input are refused."
        if connectRow?.badge.done == true {
            connectRow.badge.done = false
            copyButton.title = "Copy config"
        }
    }

    @objc private func copyConfiguration() {
        guard let configuration = UseUISetup.configuration(hostURL: hostURL, allowForeground: allowForeground) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(configuration, forType: .string) else {
            showStatus("The clipboard could not be updated.", isError: true)
            return
        }
        connectRow.badge.done = true
        copyButton.title = "Copy again"
        showStatus(allowForeground ? "Copied. Foreground requests are allowed." : "Copied. Background only.")
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(Self.accessibilitySettings)
        accessRow.badge.done = true
    }

    private func refreshBridgeState() {
        let installed = UseUISetup.browserBridgeInstalled()
        bridgeRow.badge.done = installed
        bridgeRow.note.stringValue = installed ? "Installed" : "Optional"
        bridgeRow.note.textColor = installed ? Palette.mint : Palette.fog
        bridgeButton.title = installed ? "Reinstall" : "Install"
    }

    @objc private func installBrowserBridge() {
        guard let hostURL else { return }
        let process = Process()
        process.executableURL = hostURL
        process.arguments = ["--install-browser-bridge"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                showStatus("The bridge could not be installed (exit \(process.terminationStatus)).", isError: true)
                return
            }
            refreshBridgeState()
            let unpackedDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/UseUI/browser-extension")
            if FileManager.default.fileExists(atPath: unpackedDir.path) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(unpackedDir.path, forType: .string)
                showStatus("Installed. Extension folder copied: in Load unpacked, press ⌘⇧G and paste.")
            } else {
                showStatus("Bridge installed.")
            }
        } catch {
            showStatus("Could not run the bundled useui server.", isError: true)
        }
    }

    @objc private func chooseSkillProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Install Skill"
        panel.message = "Choose the folder you open as a project in Claude Code."
        panel.beginSheetModal(for: self) { [weak self] response in
            guard response == .OK, let project = panel.url else { return }
            self?.installSkill(in: project)
        }
    }

    private func installSkill(in project: URL) {
        let skill = Self.skillName
        guard let source = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "skills/\(skill)") else {
            showStatus("The bundled Claude Code skill is missing.", isError: true)
            return
        }

        let root = project.resolvingSymlinksInPath()
        var directory = root
        for component in [".claude", "skills", skill] {
            directory = directory.appendingPathComponent(component, isDirectory: true).resolvingSymlinksInPath()
            guard directory.pathComponents.starts(with: root.pathComponents) else {
                showStatus("The skills folder points outside this project.", isError: true)
                return
            }
        }

        let files = FileManager.default
        let destination = directory.appendingPathComponent("SKILL.md")
        if files.fileExists(atPath: destination.path) {
            if let existing = try? Data(contentsOf: destination),
               let bundled = try? Data(contentsOf: source), existing == bundled {
                skillRow.badge.done = true
                showStatus("Already installed in \(project.lastPathComponent). Reopen the project in Claude Code.")
            } else {
                showStatus("\(project.lastPathComponent) already has a different useui skill. Nothing was changed.", isError: true)
            }
            return
        }

        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            try files.copyItem(at: source, to: destination)
            skillRow.badge.done = true
            showStatus("Installed in \(project.lastPathComponent). Reopen the project in Claude Code.")
        } catch {
            showStatus("Could not install the skill in this project.", isError: true)
        }
    }

    private func showStatus(_ message: String, isError: Bool = false) {
        status.stringValue = message
        status.textColor = isError ? Palette.coral : Palette.fog
        status.toolTip = message
        if NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
    }
}
