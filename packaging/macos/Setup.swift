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
    static let amber = NSColor(srgbRed: 245 / 255, green: 166 / 255, blue: 35 / 255, alpha: 1)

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

/// One setup step: badge, title (with a short note), description, optional extra content, and one action on the right.
private final class StepRow: NSView {
    let badge: StepBadge
    let detail: NSTextField
    let note = Palette.label("", size: 10.5, weight: .semibold, color: Palette.fog)
    let action: PillButton?

    init(number: Int, title: String, note noteText: String = "", detail text: String, action: PillButton?, extra: NSView? = nil) {
        badge = StepBadge(number)
        detail = Palette.label(text, size: 12, color: Palette.fog, wraps: true)
        detail.preferredMaxLayoutWidth = 360 // leaves room for the widest step button
        self.action = action
        super.init(frame: .zero)
        let titleLabel = Palette.label(title, size: 13.5, weight: .semibold)
        note.stringValue = noteText
        let titleRow = NSStackView(views: [titleLabel, note])
        titleRow.spacing = 8
        var lines: [NSView] = [titleRow, detail]
        if let extra { lines.append(extra) }
        let texts = NSStackView(views: lines)
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 4
        if extra != nil { texts.setCustomSpacing(12, after: detail) }

        for view in [badge, texts] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor),
            badge.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            texts.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 14),
            texts.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            texts.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if let action {
            action.translatesAutoresizingMaskIntoConstraints = false
            action.setContentHuggingPriority(.required, for: .horizontal)
            addSubview(action)
            NSLayoutConstraint.activate([
                texts.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -20),
                action.trailingAnchor.constraint(equalTo: trailingAnchor),
                action.topAnchor.constraint(equalTo: topAnchor),
            ])
        } else {
            texts.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor).isActive = true
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Step \(number): \(title)")
    }

    required init?(coder: NSCoder) { nil }
}

/// One detected MCP client: icon, name and connection state.
private final class ClientRow: NSStackView {
    let client: ClientDescriptor
    private let stateLabel = Palette.label("", size: 12, weight: .medium, color: Palette.fog)

    init(client: ClientDescriptor, icon: NSImage) {
        self.client = client
        super.init(frame: .zero)
        let image = NSImageView(image: icon)
        image.translatesAutoresizingMaskIntoConstraints = false
        image.widthAnchor.constraint(equalToConstant: 18).isActive = true
        image.heightAnchor.constraint(equalToConstant: 18).isActive = true
        image.contentTintColor = Palette.fog
        image.setAccessibilityElement(false)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        for view in [image, Palette.label(client.name, size: 12.5, weight: .medium), spacer, stateLabel] { addArrangedSubview(view) }
        orientation = .horizontal
        alignment = .centerY
        spacing = 9
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ state: ClientState, wantsForeground: Bool) {
        switch state {
        case .connected(let foreground) where foreground == wantsForeground:
            stateLabel.stringValue = "Connected"
            stateLabel.textColor = Palette.mint
        case .connected(let foreground):
            stateLabel.stringValue = foreground ? "Connected · foreground allowed" : "Connected · background only"
            stateLabel.textColor = Palette.amber
        case .outdated:
            stateLabel.stringValue = "Uses another copy of UseUI"
            stateLabel.textColor = Palette.amber
        case .unreadable:
            stateLabel.stringValue = "Config has comments · copy instead"
            stateLabel.textColor = Palette.coral
        case .notConnected:
            stateLabel.stringValue = "Not connected"
            stateLabel.textColor = Palette.fog
        }
        setAccessibilityLabel("\(client.name): \(stateLabel.stringValue)")
    }
}

/// Text-only link button for secondary actions such as Copy config.
private func linkButton(_ title: String, target: AnyObject, action: Selector) -> NSButton {
    let button = NSButton(title: title, target: target, action: action)
    button.isBordered = false
    button.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: Palette.mint,
    ])
    return button
}

// MARK: - Window

@MainActor
private final class SetupWindow: NSWindow, NSWindowDelegate {
    private static let accessibilitySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    private static let screenRecordingSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    private let hostURL: URL?
    private let env: SetupEnvironment
    private let clients: [ClientDescriptor]
    private let browsers: [BrowserApp]
    /// The Chrome Web Store page, once the release build knows the store item's ID.
    private let storeListing = (Bundle.main.object(forInfoDictionaryKey: "UseUIStoreExtensionID") as? String)
        .flatMap { URL(string: "https://chromewebstore.google.com/detail/\($0)") }
    private let bundledSkill = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "skills/useui")

    private let modeControl = NSSegmentedControl(labels: ["Background only", "Allow foreground"], trackingMode: .selectOne, target: nil, action: nil)
    private let modeNote = Palette.label("", size: 11.5, color: Palette.fogDim, wraps: true)
    private let status = Palette.label("", size: 12, color: Palette.fog, wraps: true)
    private var clientRows: [ClientRow] = []
    private var connectRow: StepRow!
    private var accessRow: StepRow!
    private var browserRow: StepRow!
    private var skillRow: StepRow!
    private var refreshTimer: Timer?
    private var update: AvailableUpdate?
    private lazy var updateLink = linkButton("", target: self, action: #selector(openUpdate))
    private var busy = false

    init(hostURL: URL?, environment: SetupEnvironment? = nil) {
        self.hostURL = hostURL
        env = environment ?? SetupEnvironment.current(hostPath: hostURL?.path ?? "")
        clients = hostURL == nil ? [] : env.installedClients()
        browsers = env.installedBrowsers()
        super.init(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
                   styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "UseUI"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = Palette.surface
        isMovableByWindowBackground = true
        delegate = self
        isReleasedWhenClosed = false

        // Keep the mode people already chose when UseUI is connected somewhere.
        let existingForeground = clients.lazy.compactMap { client -> Bool? in
            if case .connected(let foreground) = self.env.state(of: client) { return foreground }
            return nil
        }.first
        modeControl.selectedSegment = existingForeground == true ? 1 : 0

        contentView = buildContent()
        refresh()
        setContentSize(contentView!.fittingSize)
        if hostURL == nil { showStatus("The bundled MCP server is missing. Reinstall UseUI from the disk image.", isError: true) }
        installBridgeQuietly()
        checkForUpdate()
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    // MARK: Layout

    private func buildContent() -> NSView {
        let root = FillView(Palette.surface)

        let icon = NSImageView()
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") { icon.image = NSImage(contentsOf: url) }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        let heading = Palette.label("Set up UseUI", size: 22, weight: .semibold)
        let subheading = Palette.label("Let your agent use Mac apps and Chrome in the background while you keep working.",
                                       size: 13, color: Palette.fog, wraps: true)
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).map { "Version \($0)" } ?? ""
        let versionLabel = Palette.label(version, size: 11.5, color: Palette.fogDim)
        updateLink.isHidden = true

        connectRow = buildConnectStep()
        accessRow = StepRow(number: 2, title: "Allow UseUI", detail: "",
                            action: PillButton("Allow", style: .secondary, target: self, action: #selector(allowAccess)))
        browserRow = StepRow(number: 3, title: "Browser extension", note: "Optional", detail: "",
                             action: browsers.isEmpty ? nil : PillButton("\(storeListing == nil ? "Open" : "Add to") \(shortName(browsers[0]))", style: .secondary,
                                                                        target: self, action: #selector(openExtensions)))
        skillRow = StepRow(number: 4, title: "Claude Code skill", note: "Optional",
                           detail: "Teaches Claude Code the UseUI workflow in every project.",
                           action: PillButton("Install", style: .secondary, target: self, action: #selector(installSkill)))

        let done = PillButton("Done", style: .secondary, target: self, action: #selector(close))
        done.keyEquivalent = "\u{1b}"
        status.preferredMaxLayoutWidth = 440
        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerTexts = NSStackView(views: [heading, subheading])
        headerTexts.orientation = .vertical
        headerTexts.alignment = .leading
        headerTexts.spacing = 4

        let steps = NSStackView()
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 0
        for (index, row) in [connectRow!, accessRow!, browserRow!, skillRow!].enumerated() {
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

        for view in [icon, headerTexts, versionLabel, updateLink, card, steps, status, done] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        for view in [icon, headerTexts, versionLabel, updateLink, card, status, done] { root.addSubview(view) }
        card.addSubview(steps)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 640),
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 44),
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 32),
            icon.widthAnchor.constraint(equalToConstant: 56),
            icon.heightAnchor.constraint(equalToConstant: 56),
            headerTexts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 16),
            headerTexts.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            headerTexts.trailingAnchor.constraint(lessThanOrEqualTo: versionLabel.leadingAnchor, constant: -16),
            versionLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -32),
            versionLabel.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor),
            updateLink.trailingAnchor.constraint(equalTo: versionLabel.trailingAnchor),
            updateLink.topAnchor.constraint(equalTo: versionLabel.bottomAnchor, constant: 4),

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
        return root
    }

    private func buildConnectStep() -> StepRow {
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityLabel("Control mode")
        modeNote.translatesAutoresizingMaskIntoConstraints = false
        modeNote.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true // three lines, so switching modes never resizes the window

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 8
        clientRows = clients.map { ClientRow(client: $0, icon: icon(for: $0)) }
        for row in clientRows {
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        let copy = linkButton(clients.isEmpty ? "Copy config" : "Using another app? Copy config", target: self, action: #selector(copyConfiguration))
        var views: [NSView] = clientRows.isEmpty ? [] : [list]
        views += [modeControl, modeNote, copy]
        let extra = NSStackView(views: views)
        extra.orientation = .vertical
        extra.alignment = .leading
        extra.spacing = 6
        if !clientRows.isEmpty {
            extra.setCustomSpacing(14, after: list)
            list.widthAnchor.constraint(equalToConstant: 380).isActive = true
        }
        extra.setCustomSpacing(2, after: modeNote)

        let detail = clients.isEmpty
            ? "No supported apps found. Copy the config into your MCP client, then restart it."
            : "Connect adds UseUI to the apps below. Restart each one afterwards."
        let action = clients.isEmpty
            ? PillButton("Copy config", style: .primary, target: self, action: #selector(copyConfiguration))
            : PillButton("Connect", style: .primary, target: self, action: #selector(connectClients))
        action.isEnabled = hostURL != nil
        action.keyEquivalent = "\r"
        return StepRow(number: 1, title: "Connect your agent", detail: detail, action: action, extra: extra)
    }

    private func icon(for client: ClientDescriptor) -> NSImage {
        for app in client.apps {
            for directory in env.applicationDirectories {
                let url = directory.appendingPathComponent(app)
                if FileManager.default.fileExists(atPath: url.path) { return NSWorkspace.shared.icon(forFile: url.path) }
            }
        }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        return NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage()
    }

    private func shortName(_ browser: BrowserApp) -> String {
        switch browser.name {
        case "Google Chrome": "Chrome"
        case "Brave Browser": "Brave"
        case "Microsoft Edge": "Edge"
        default: browser.name
        }
    }

    // MARK: State

    private var allowForeground: Bool { modeControl.selectedSegment == 1 }

    /// Clients that still need Connect: not connected, pointing at another copy, or using the other mode.
    private func pendingClients() -> [ClientDescriptor] {
        clients.filter { client in
            switch env.state(of: client) {
            case .connected(let foreground): foreground != allowForeground
            case .unreadable: false
            case .notConnected, .outdated: true
            }
        }
    }

    private func refresh() {
        guard !busy else { return }
        var anyConnected = false
        for row in clientRows {
            let state = env.state(of: row.client)
            row.show(state, wantsForeground: allowForeground)
            if case .connected = state { anyConnected = true }
        }
        modeNote.stringValue = allowForeground
            ? "The agent may ask for your pointer and keyboard on a single call, for file pickers or canvas. UseUI checks that you aren’t using them first and restores focus afterwards."
            : "Everything happens through Accessibility and the browser extension. Requests for pointer or keyboard input are refused."

        if !clients.isEmpty, let action = connectRow.action {
            let pending = pendingClients()
            connectRow.detail.stringValue = pending.isEmpty
                ? "UseUI is connected to these apps. Restart any that were open when you connected."
                : "Connect adds UseUI to the apps below. Restart each one afterwards."
            let readable = clients.contains { env.state(of: $0) != .unreadable }
            connectRow.badge.done = pending.isEmpty && readable
            action.isEnabled = hostURL != nil && !pending.isEmpty
            let needsAdding = pending.contains { env.state(of: $0) == .notConnected }
            action.title = pending.isEmpty ? "Connected" : (needsAdding || !anyConnected ? "Connect" : "Update")
        }

        showAccess()

        if env.extensionConnected() {
            browserRow.badge.done = true
            browserRow.note.stringValue = "Connected"
            browserRow.note.textColor = Palette.mint
            browserRow.detail.stringValue = "Running in your browser. Agents work in background tabs of your signed-in profile."
            browserRow.action?.title = "Open \(browsers.first.map(shortName) ?? "browser")"
        } else if browsers.isEmpty {
            browserRow.badge.done = false
            browserRow.note.stringValue = "Optional"
            browserRow.detail.stringValue = "Works with Chrome, Arc, Brave and Edge. None is installed yet."
        } else {
            browserRow.badge.done = false
            browserRow.note.stringValue = "Optional"
            browserRow.note.textColor = Palette.fog
            browserRow.detail.stringValue = storeListing == nil
                ? "Lets agents work in background tabs of \(shortName(browsers[0])). Turn on Developer mode, then drag the UseUI folder from Finder onto the page."
                : "Lets agents work in background tabs of \(shortName(browsers[0])). Add it from the Chrome Web Store."
        }

        if let bundledSkill {
            let state = env.skillState(bundled: bundledSkill)
            skillRow.badge.done = state == .installed
            skillRow.note.stringValue = state == .installed ? "Installed" : "Optional"
            skillRow.note.textColor = state == .installed ? Palette.mint : Palette.fog
            skillRow.action?.isHidden = state == .installed
            skillRow.action?.title = state == .outdated ? "Update" : "Install"
        } else {
            skillRow.action?.isEnabled = false
        }
    }

    /// The runtime runs inside UseUI.app and answers to macOS for itself, so the grants macOS holds
    /// for UseUI cover every connected client. This window shares that identity and checks them directly.
    private func showAccess() {
        guard let action = accessRow.action else { return }
        let accessibility = AXIsProcessTrusted()
        // macOS reports a new Screen Recording grant only after a relaunch; Settings offers Quit & Reopen.
        let screen = CGPreflightScreenCaptureAccess()
        accessRow.badge.done = accessibility
        accessRow.note.stringValue = accessibility ? "Allowed" : ""
        accessRow.note.textColor = Palette.mint
        action.isHidden = accessibility && screen
        action.title = accessibility ? "Allow recording" : "Allow"
        accessRow.detail.stringValue = switch (accessibility, screen) {
        case (false, _): "Choose Allow, then switch on UseUI in Accessibility. One switch covers every app you connect. After an update, choose Allow again."
        case (true, false): "Accessibility is on for every app you connect. Screen Recording is optional and adds screenshots, OCR and Live View."
        case (true, true): "Accessibility and Screen Recording are on for every app you connect."
        }
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        NSApplication.shared.terminate(nil)
    }

    // MARK: Actions

    @objc private func modeChanged() {
        refresh()
    }

    @objc private func connectClients() {
        let pending = pendingClients()
        guard !pending.isEmpty else { return }
        busy = true
        connectRow.action?.isEnabled = false
        connectRow.action?.title = "Connecting…"
        let env = self.env
        let foreground = allowForeground
        Task.detached {
            var connected: [String] = []
            var failures: [String] = []
            for client in pending {
                do {
                    try env.connect(client, allowForeground: foreground)
                    connected.append(client.name)
                } catch {
                    failures.append("\(client.name) didn’t connect: \(error.localizedDescription)")
                }
            }
            let names = connected
            let firstFailure = failures.first
            let total = connected.count + failures.count
            await MainActor.run {
                self.busy = false
                self.refresh()
                if let firstFailure {
                    self.showStatus(names.isEmpty ? firstFailure : "Connected \(names.count) of \(total). \(firstFailure)", isError: true)
                } else {
                    let what = names.count > 2 ? "\(names.count) apps" : Self.list(names)
                    self.showStatus("Connected \(what). Restart \(names.count == 1 ? "it" : "them") to load UseUI.")
                }
            }
        }
    }

    private static func list(_ names: [String]) -> String {
        names.count <= 1 ? (names.first ?? "") : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    @objc private func copyConfiguration() {
        guard let configuration = UseUISetup.configuration(hostURL: hostURL, allowForeground: allowForeground) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(configuration, forType: .string) else {
            showStatus("The clipboard could not be updated.", isError: true)
            return
        }
        showStatus("Config copied. Paste it into your MCP client’s settings, then restart it.")
    }

    /// Puts UseUI in the System Settings list (with the system prompt) and opens that list.
    /// macOS ties each entry to the build that created it, and this app is ad-hoc signed, so an entry
    /// left from an earlier build shows as on but no longer applies. Clearing it once per build means the
    /// switch the person sees belongs to this build. Only once: macOS doesn't show its prompt on every
    /// request, so clearing again could remove the entry without adding it back.
    @objc private func allowAccess() {
        let accessibility = AXIsProcessTrusted()
        Self.resetPermissionOncePerBuild(accessibility ? "ScreenCapture" : "Accessibility")
        if accessibility {
            _ = CGRequestScreenCaptureAccess()
        } else {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        NSWorkspace.shared.open(accessibility ? Self.screenRecordingSettings : Self.accessibilitySettings)
        showStatus("Switch on UseUI in \(accessibility ? "Screen & System Audio Recording" : "Accessibility"). Not listed? Choose + and pick UseUI in Applications.")
    }

    /// Removes UseUI's own entry for one privacy service, once for each build. Needs no admin rights
    /// for the app's own bundle ID.
    private static func resetPermissionOncePerBuild(_ service: String) {
        guard let bundleID = Bundle.main.bundleIdentifier, let executable = Bundle.main.executablePath,
              let built = (try? FileManager.default.attributesOfItem(atPath: executable))?[.modificationDate] as? Date
        else { return }
        let key = "resetBuild.\(service)"
        let build = String(built.timeIntervalSince1970)
        guard UserDefaults.standard.string(forKey: key) != build else { return }
        UserDefaults.standard.set(build, forKey: key)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    /// Shows "Version X available" when GitHub has a newer native release. One request per launch.
    private func checkForUpdate() {
        guard let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: AvailableUpdate.latestRelease),
                  let update = AvailableUpdate.parse(data, current: current) else { return }
            self.update = update
            updateLink.attributedTitle = NSAttributedString(string: "Version \(update.version) available", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: Palette.mint,
            ])
            updateLink.isHidden = false
        }
    }

    @objc private func openUpdate() {
        guard let update else { return }
        NSWorkspace.shared.open(update.page)
    }

    /// Opens the extensions page in the detected browser and shows the extension folder in Finder, ready to drag.
    @objc private func openExtensions() {
        guard let browser = browsers.first else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let storeListing, !env.extensionConnected() {
            NSWorkspace.shared.open([storeListing], withApplicationAt: browser.url, configuration: configuration)
            showStatus("Choose Add to Chrome on the store page. This window updates when it connects.")
            return
        }
        if let page = URL(string: "chrome://extensions") {
            NSWorkspace.shared.open([page], withApplicationAt: browser.url, configuration: configuration)
        }
        let folder = env.stagedExtensionURL
        if FileManager.default.fileExists(atPath: folder.path) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
            showStatus("Turn on Developer mode, then drag the selected folder onto the extensions page.")
        } else {
            showStatus("The extension folder isn’t ready yet. Reopen UseUI and try again.", isError: true)
        }
    }

    @objc private func installSkill() {
        guard let bundledSkill else { return }
        do {
            try env.installPersonalSkill(from: bundledSkill)
            refresh()
            showStatus("Skill installed for all your Claude Code projects.")
        } catch {
            showStatus("Could not install the skill: \(error.localizedDescription)", isError: true)
        }
    }

    /// Registers the browser's native host and refreshes the extension folder on every launch, without a button.
    private func installBridgeQuietly() {
        guard let hostURL, !browsers.isEmpty else { return }
        Task.detached {
            let process = Process()
            process.executableURL = hostURL
            process.arguments = ["--install-browser-bridge"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
            await MainActor.run { self.refresh() }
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
