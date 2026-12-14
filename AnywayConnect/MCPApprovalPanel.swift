import AppKit

// ── "“Kiro” wants to control AnywayConnect" ──────────────────────────────────
//
// Adapted from kairyu/annotate's HostApprovalPanel and PanelLayout:
//  - a hand-built, non-modal NSPanel, not NSAlert.runModal(), so the menu and every
//    other connection keep running while it is up;
//  - Return and the initial focus both mean Don't Allow, so a stray keystroke can
//    never grant;
//  - an accessory app must activate or the panel lands behind the frontmost app;
//  - isReleasedWhenClosed is off, because this object outlives the close;
//  - the width is stated once, on the content view, and every label wraps to it.
// Different here: no close button (every answer is an explicit button, and both are
// remembered); Escape means Don't Allow; and Allow stays disabled for a second after
// the panel appears, because an unapproved process chooses that moment and could time
// it to land under a click the user meant for another window.

final class MCPApprovalPanelPrompt: MCPApprovalPrompting {
    static let allowDelay: TimeInterval = 1.0

    private let activate: () -> Void
    private let order: (NSPanel) -> Void
    /// The panels on screen, by host key. Read-only for harnesses.
    private(set) var openPanels: [String: NSPanel] = [:]
    private var controllers: [String: MCPApprovalPanelController] = [:]

    /// The app's defaults: bring AnywayConnect forward (the prompt answers a request
    /// the user started through their assistant) and make the panel key. Harnesses
    /// pass `activate: {}` and `order: { $0.orderFrontRegardless() }`.
    init(activate: @escaping () -> Void = { NSApp.activate(ignoringOtherApps: true) },
         order: @escaping (NSPanel) -> Void = { $0.makeKeyAndOrderFront(nil) }) {
        self.activate = activate
        self.order = order
    }

    func ask(_ host: MCPHost, completion: @escaping (MCPPromptOutcome) -> Void) {
        let key = host.key
        guard openPanels[key] == nil else { return }
        let c = MCPApprovalPanelController(host: host) { [weak self] decision in
            self?.openPanels[key] = nil
            self?.controllers[key] = nil
            completion(.answered(decision))
        }
        activate()
        c.panel.center()
        if !openPanels.isEmpty {
            let shift = CGFloat(openPanels.count) * 24
            var f = c.panel.frame
            f.origin.x += shift
            f.origin.y -= shift
            c.panel.setFrame(f, display: false)
        }
        openPanels[key] = c.panel
        controllers[key] = c
        order(c.panel)
        c.armAllow(after: Self.allowDelay)
    }

    func dismiss(key: String) {
        controllers[key]?.dismiss()
        controllers[key] = nil
        openPanels[key] = nil
    }
}

/// The panel's Escape key answers Don't Allow.
final class MCPApprovalNSPanel: NSPanel {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

final class MCPApprovalPanelController: NSObject {
    static let width: CGFloat = 460
    static let inset: CGFloat = 20

    let panel: MCPApprovalNSPanel
    private(set) var allowButton: NSButton!
    private(set) var refuseButton: NSButton!
    private let decide: (MCPHostDecision) -> Void
    private var answered = false

    init(host: MCPHost, decide: @escaping (MCPHostDecision) -> Void) {
        self.decide = decide
        panel = MCPApprovalNSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 10),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.title = "AnywayConnect"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.onCancel = { [weak self] in self?.answer(.declined) }

        let name = host.name
        var rows: [NSView] = []
        rows.append(Self.label("“\(name)” wants to control AnywayConnect", .boldSystemFont(ofSize: 13), .labelColor))
        rows.append(Self.label("It started AnywayConnect's MCP server and wants to use its tools: see the VPN "
            + "status, endpoints and logs, switch profiles, and connect or disconnect.",
            .systemFont(ofSize: 11), .labelColor))
        // The authoritative line, at normal weight and colour: the name above is a hint.
        let identity: String
        switch host.kind {
        case .signed:   identity = host.identityLabel
        case .unsigned: identity = "Unsigned, identified by path. Whatever program is at this path later gets the same answer."
        }
        rows.append(Self.label(identity, .systemFont(ofSize: 11), .labelColor))
        let path = Self.label(host.path, .systemFont(ofSize: 11), .secondaryLabelColor)
        path.isSelectable = true
        rows.append(path)
        if host.isInterpreter {
            let exe = MCPText.oneLine((host.path as NSString).lastPathComponent, max: MCPHostName.maxCharacters)
            rows.append(Self.label("“\(exe)” runs other programs. Allowing it allows everything it runs, now and later.",
                                   .systemFont(ofSize: 11), .labelColor))
        }
        rows.append(Self.label("AnywayConnect remembers your answer. To change it later, use Settings ▸ AI Assistants.",
                               .systemFont(ofSize: 11), .secondaryLabelColor))

        let refuse = NSButton(title: "Don't Allow", target: self, action: #selector(refuseTapped))
        refuse.bezelStyle = .rounded
        refuse.keyEquivalent = "\r"
        let allow = NSButton(title: "Allow", target: self, action: #selector(allowTapped))
        allow.bezelStyle = .rounded
        allow.isEnabled = false
        allowButton = allow
        refuseButton = refuse
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer, allow, refuse])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        buttons.translatesAutoresizingMaskIntoConstraints = false
        rows.append(buttons)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(14, after: rows[rows.count - 2])
        stack.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            buttons.widthAnchor.constraint(equalToConstant: Self.width - 2 * Self.inset),
        ])
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        panel.initialFirstResponder = refuse
    }

    /// Allow becomes clickable only after `delay`, scheduled rather than slept.
    func armAllow(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.answered else { return }
            self.allowButton.isEnabled = true
        }
    }

    @objc private func allowTapped() { answer(.allowed) }
    @objc private func refuseTapped() { answer(.declined) }

    private func answer(_ d: MCPHostDecision) {
        guard !answered else { return }
        answered = true
        panel.orderOut(nil)
        panel.close()
        decide(d)
    }

    /// Closed without an answer (the setting went off).
    func dismiss() {
        guard !answered else { return }
        answered = true
        panel.orderOut(nil)
        panel.close()
    }

    private static func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text)
        f.font = font
        f.textColor = color
        f.isSelectable = false
        f.preferredMaxLayoutWidth = width - inset * 2
        return f
    }
}
