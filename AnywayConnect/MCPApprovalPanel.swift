import AppKit

// ── "“Kiro” wants to use AnywayConnect" and "“Kiro” wants to use connect" ────
//
// Adapted from kairyu/annotate's HostApprovalPanel and PanelLayout:
//  - a hand-built, non-modal NSPanel, not NSAlert.runModal(), so the menu and every
//    other connection keep running while it is up;
//  - Return and the initial focus both mean the refusing button, so a stray
//    keystroke can never grant;
//  - an accessory app must activate or the panel lands behind the frontmost app;
//  - isReleasedWhenClosed is off, because this object outlives the close;
//  - the width is stated once, on the content view, and every label wraps to it.
// Different here: no close button (every answer is an explicit button); Escape
// refuses; and the granting buttons stay disabled for a second after the panel
// appears, because an unapproved process chooses that moment and could time it to
// land under a click the user meant for another window.
//
// Two prompts: the first one, for a client with no record, chooses its access level
// (Read only by default; Custom needs the checklist in Settings); the out-of-level
// one, for a call its level does not include, allows that call once, adds the tool
// for good, or denies it.

/// What both panels have in common for MCPApprovalPanelPrompt.
protocol MCPPromptPanelControlling: AnyObject {
    var panel: MCPApprovalNSPanel { get }
    func armAllow(after delay: TimeInterval)
    func dismiss()
}

final class MCPApprovalPanelPrompt: MCPApprovalPrompting {
    static let allowDelay: TimeInterval = 1.0

    private let activate: () -> Void
    private let order: (NSPanel) -> Void
    /// The panels on screen, by prompt key (the host key for a first prompt,
    /// MCPHostApprovals.escalationKey for an out-of-level one). Read-only for harnesses.
    private(set) var openPanels: [String: NSPanel] = [:]
    private var controllers: [String: MCPPromptPanelControlling] = [:]

    /// The app's defaults: bring AnywayConnect forward (the prompt answers a request
    /// the user started through their assistant) and make the panel key. Harnesses
    /// pass `activate: {}` and `order: { $0.orderFrontRegardless() }`.
    init(activate: @escaping () -> Void = { NSApp.activate(ignoringOtherApps: true) },
         order: @escaping (NSPanel) -> Void = { $0.makeKeyAndOrderFront(nil) }) {
        self.activate = activate
        self.order = order
    }

    /// For harnesses: the open first prompt for a host key.
    func firstPrompt(_ key: String) -> MCPApprovalPanelController? { controllers[key] as? MCPApprovalPanelController }
    /// For harnesses: the open out-of-level prompt for an escalation key.
    func escalationPrompt(_ key: String) -> MCPEscalationPanelController? {
        controllers[key] as? MCPEscalationPanelController
    }

    func ask(_ host: MCPHost, tool: MCPOp, completion: @escaping (MCPPromptOutcome) -> Void) {
        let key = host.key
        guard openPanels[key] == nil else { return }
        let c = MCPApprovalPanelController(host: host, tool: tool) { [weak self] level in
            self?.closed(key)
            completion(.answered(level))
        }
        show(c, key: key)
    }

    func askEscalation(_ host: MCPHost, tool: MCPOp, current: MCPAccess,
                       completion: @escaping (MCPEscalationAnswer) -> Void) {
        let key = MCPHostApprovals.escalationKey(host.key, tool)
        guard openPanels[key] == nil else { return }
        let c = MCPEscalationPanelController(host: host, tool: tool, current: current) { [weak self] answer in
            self?.closed(key)
            completion(answer)
        }
        show(c, key: key)
    }

    func dismiss(key: String) {
        controllers[key]?.dismiss()
        closed(key)
    }

    private func closed(_ key: String) {
        openPanels[key] = nil
        controllers[key] = nil
    }

    private func show(_ c: MCPPromptPanelControlling, key: String) {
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
}

/// The panel's Escape key refuses.
final class MCPApprovalNSPanel: NSPanel {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Builds both panels: the same width, fonts, spacing and button row.
enum MCPPromptLayout {
    static let width: CGFloat = 460
    static let inset: CGFloat = 20

    static func panel() -> MCPApprovalNSPanel {
        let p = MCPApprovalNSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 10),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        p.title = "AnywayConnect"
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        return p
    }

    static func label(_ text: String, _ font: NSFont = .systemFont(ofSize: 11),
                      _ color: NSColor = .labelColor) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text)
        f.font = font
        f.textColor = color
        f.isSelectable = false
        f.preferredMaxLayoutWidth = width - inset * 2
        return f
    }

    /// The identity line (authoritative, normal weight and colour: the name in the
    /// title is a hint) and the selectable path.
    static func identityRows(_ host: MCPHost) -> [NSView] {
        let identity: String
        switch host.kind {
        case .signed:   identity = host.identityLabel
        case .unsigned: identity = "Unsigned, identified by path. Whatever program is at this path later gets the same answer."
        }
        let path = label(host.path, .systemFont(ofSize: 11), .secondaryLabelColor)
        path.isSelectable = true
        return [label(identity), path]
    }

    static func button(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded
        return b
    }

    /// `buttons` left to right, right-aligned; the last is the refusing one.
    static func install(_ rows: [NSView], buttons: [NSButton], in panel: NSPanel) {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [spacer] + buttons)
        row.orientation = .horizontal
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        let all = rows + [row]
        let stack = NSStackView(views: all)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(14, after: rows[rows.count - 1])
        stack.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            row.widthAnchor.constraint(equalToConstant: width - 2 * inset),
        ])
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        panel.initialFirstResponder = buttons.last
    }

    static func name(_ host: MCPHost) -> String { MCPText.oneLine(host.name, max: MCPHostName.maxCharacters) }

    /// "get_status, list_endpoints, …": a level's tools, for its tooltip.
    static func toolList(_ access: MCPAccess) -> String {
        let names = access.allowedOps.map(\.rawValue)
        return names.isEmpty ? "No tools" : names.joined(separator: ", ")
    }
}

/// The first prompt: the client has no record (or one that no longer witnesses it).
/// Allow answers the level chosen in the Access popup; Don't Allow answers Not allowed.
final class MCPApprovalPanelController: NSObject, MCPPromptPanelControlling {
    /// The levels the prompt offers, in order; the first is selected.
    static let levels: [MCPAccessLevel] = [.readOnly, .readAndSettings, .fullControl]

    let panel: MCPApprovalNSPanel
    private(set) var levelPopup: NSPopUpButton!
    private(set) var allowButton: NSButton!
    private(set) var refuseButton: NSButton!
    private let decide: (MCPAccessLevel) -> Void
    private var answered = false

    init(host: MCPHost, tool: MCPOp, decide: @escaping (MCPAccessLevel) -> Void) {
        self.decide = decide
        panel = MCPPromptLayout.panel()
        super.init()
        panel.onCancel = { [weak self] in self?.answer(.notAllowed) }

        let name = MCPPromptLayout.name(host)
        var rows: [NSView] = []
        rows.append(MCPPromptLayout.label("“\(name)” wants to use AnywayConnect", .boldSystemFont(ofSize: 13)))
        rows.append(MCPPromptLayout.label("It asked to use \(tool.rawValue) (\(tool.category.displayName))."))
        rows += MCPPromptLayout.identityRows(host)
        if host.isInterpreter {
            let exe = MCPText.oneLine((host.path as NSString).lastPathComponent, max: MCPHostName.maxCharacters)
            rows.append(MCPPromptLayout.label(
                "“\(exe)” runs other programs. Allowing it allows everything it runs, now and later."))
        }

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for level in Self.levels {
            popup.addItem(withTitle: level.displayName)
            popup.lastItem?.representedObject = level.rawValue
            popup.lastItem?.toolTip = MCPPromptLayout.toolList(MCPAccess(level: level))
        }
        popup.selectItem(at: 0)
        popup.setAccessibilityLabel("Access")
        levelPopup = popup
        let accessLabel = MCPPromptLayout.label("Access:", .systemFont(ofSize: 13))
        let accessRow = NSStackView(views: [accessLabel, popup])
        accessRow.orientation = .horizontal
        accessRow.alignment = .firstBaseline
        accessRow.spacing = 8
        rows.append(accessRow)
        rows.append(MCPPromptLayout.label(
            "AnywayConnect remembers your answer. To change it later, use Settings ▸ AI Assistants.",
            .systemFont(ofSize: 11), .secondaryLabelColor))

        let refuse = MCPPromptLayout.button("Don't Allow", self, #selector(refuseTapped))
        refuse.keyEquivalent = "\r"
        let allow = MCPPromptLayout.button("Allow", self, #selector(allowTapped))
        allow.isEnabled = false
        allowButton = allow
        refuseButton = refuse
        MCPPromptLayout.install(rows, buttons: [allow, refuse], in: panel)
    }

    /// The level the popup shows.
    var chosenLevel: MCPAccessLevel {
        (levelPopup.selectedItem?.representedObject as? String).flatMap(MCPAccessLevel.init(rawValue:)) ?? .readOnly
    }

    /// Allow becomes clickable only after `delay`, scheduled rather than slept.
    func armAllow(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.answered else { return }
            self.allowButton.isEnabled = true
        }
    }

    @objc private func allowTapped() { answer(chosenLevel) }
    @objc private func refuseTapped() { answer(.notAllowed) }

    private func answer(_ level: MCPAccessLevel) {
        guard !answered else { return }
        answered = true
        panel.orderOut(nil)
        panel.close()
        decide(level)
    }

    /// Closed without an answer (the setting went off).
    func dismiss() {
        guard !answered else { return }
        answered = true
        panel.orderOut(nil)
        panel.close()
    }
}

/// The out-of-level prompt: a client with a level asked for a tool the level does not
/// include. Allow Once allows the waiting call; Always Allow This Tool makes the client
/// Custom with the tool added; Deny refuses it and keeps the level.
final class MCPEscalationPanelController: NSObject, MCPPromptPanelControlling {
    static let onceTitle = "Allow Once"
    static let alwaysTitle = "Always Allow This Tool"
    static let denyTitle = "Deny"

    let panel: MCPApprovalNSPanel
    private(set) var denyButton: NSButton!
    private(set) var onceButton: NSButton!
    private(set) var alwaysButton: NSButton!
    private let decide: (MCPEscalationAnswer) -> Void
    private var answered = false

    init(host: MCPHost, tool: MCPOp, current: MCPAccess, decide: @escaping (MCPEscalationAnswer) -> Void) {
        self.decide = decide
        panel = MCPPromptLayout.panel()
        super.init()
        panel.onCancel = { [weak self] in self?.answer(.deny) }

        let name = MCPPromptLayout.name(host)
        let t = tool.rawValue
        var rows: [NSView] = []
        rows.append(MCPPromptLayout.label("“\(name)” wants to use \(t)", .boldSystemFont(ofSize: 13)))
        rows.append(MCPPromptLayout.label("\(t) (\(tool.title)) is a \(tool.category.displayName) tool. "
            + "“\(name)” is set to \(current.level.displayName)."))
        rows += MCPPromptLayout.identityRows(host)
        rows.append(MCPPromptLayout.label(
            "\(Self.alwaysTitle) changes “\(name)” to Custom: what it may use now, plus \(t).",
            .systemFont(ofSize: 11), .secondaryLabelColor))

        let deny = MCPPromptLayout.button(Self.denyTitle, self, #selector(denyTapped))
        deny.keyEquivalent = "\r"
        let once = MCPPromptLayout.button(Self.onceTitle, self, #selector(onceTapped))
        once.isEnabled = false
        let always = MCPPromptLayout.button(Self.alwaysTitle, self, #selector(alwaysTapped))
        always.isEnabled = false
        always.toolTip = "May use: " + MCPPromptLayout.toolList(current.adding(tool))
        denyButton = deny
        onceButton = once
        alwaysButton = always
        MCPPromptLayout.install(rows, buttons: [always, once, deny], in: panel)
    }

    /// Allow Once and Always Allow become clickable only after `delay`.
    func armAllow(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.answered else { return }
            self.onceButton.isEnabled = true
            self.alwaysButton.isEnabled = true
        }
    }

    @objc private func denyTapped() { answer(.deny) }
    @objc private func onceTapped() { answer(.once) }
    @objc private func alwaysTapped() { answer(.always) }

    private func answer(_ a: MCPEscalationAnswer) {
        guard !answered else { return }
        answered = true
        panel.orderOut(nil)
        panel.close()
        decide(a)
    }

    /// Closed without an answer: the setting went off, or Settings changed or removed
    /// the client's record.
    func dismiss() {
        guard !answered else { return }
        answered = true
        panel.orderOut(nil)
        panel.close()
    }
}
