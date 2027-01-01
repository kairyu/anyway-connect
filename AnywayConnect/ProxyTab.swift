import AppKit

// ── Profiles ▸ Proxy ─────────────────────────────────────────────────────────
//
// The Local VPN proxy's tab in Settings ▸ Profiles: the switch and port, the
// listener's status, the
// profile's own ordered rules (ProxyRules.swift) with the Default row pinned under
// them (outside the scrolling list, so it stays in view however many rules), and
// Show Config… at the right of the Status row, which opens the per-tool examples in a
// sheet as Settings ▸ AI Assistants ▸ Show Config… does (LocalProxyExamplesSheet, snippets from
// LocalProxyClientConfig).
//
// ProfilesPane lays the views out with its own form helpers, so the tab lines up
// with Gateway and Routing, and saves every change it reports through onChange; the
// proxy then decides new connections by the new rules at once (AppDelegate.syncProxy).
// The rules steer every app that uses the proxy.

final class ProxyTab: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let pasteboard: NSPasteboard
    private let defaults: UserDefaults

    /// The app's listener (nil in a harness that has none).
    var proxy: () -> LocalVPNProxy? = { nil }
    /// Where the wrapper's session file is, and who must own it.
    var session: () -> (dir: String, owner: uid_t) = { ("/var/run/anyway-connect", 0) }
    /// Every edit, with any blank row still in it; the pane filters blanks on save.
    var onChange: ((LocalProxySettings) -> Void)?

    private(set) var settings = LocalProxySettings()
    private(set) var mode: SplitMode = .exclude
    private(set) var hasProfile = false
    private var loading = false

    private(set) var enableCheck: NSButton!
    private(set) var portField: NSTextField!
    private(set) var helpButton: NSButton!
    private(set) var statusLight: NSImageView!
    private(set) var statusLabel: NSTextField!
    private(set) var ruleTable: NSTableView!
    private(set) var ruleScroll: NSScrollView!
    /// The rule list as laid out: the scrolling rules with the Default row under them.
    private(set) var ruleList: NSView!
    private(set) var defaultRow: NSView!
    private(set) var defaultLabel: NSTextField!
    private(set) var defaultPopup: NSPopUpButton!
    private(set) var ruleButtons: NSStackView!
    private(set) var addButton: NSButton!
    private(set) var removeButton: NSButton!
    private(set) var upButton: NSButton!
    private(set) var downButton: NSButton!
    private(set) var rulesHelp: NSButton!
    private(set) var examplesButton: NSButton!
    /// The examples sheet while it is open.
    private(set) var examplesSheet: LocalProxyExamplesSheet?
    private var helpPopovers: [ObjectIdentifier: NSPopover] = [:]

    static let rowType = NSPasteboard.PasteboardType("com.kairyu.anywayconnect.proxy-rule-row")

    init(pasteboard: NSPasteboard = .general, defaults: UserDefaults = .standard) {
        self.pasteboard = pasteboard
        self.defaults = defaults
        super.init()
        build()
        updateButtons()
        refreshStatus()
    }

    // MARK: - Texts

    static let helpText = "Any app on this Mac can connect to the proxy. Each connection "
        + "follows the rules below: Proxy goes through the VPN, and Direct goes out over your "
        + "normal connection. While the VPN is down, Proxy connections are refused, never sent "
        + "directly, and Direct ones still work. The rules work the same in Exclude and Include "
        + "mode. The examples use this port; replace <host> with the host you want to reach."

    static let rulesHelpText = "For apps that use the proxy, these rules decide instead of the "
        + "Routing tab. Proxy goes through the VPN, Direct goes out directly, and Default covers "
        + "the rest. Rules are checked from the top and the first match decides, so the order "
        + "matters.\n\n" + ProfilesPane.entrySyntaxText + " A network matches only an address "
        + "an app sends as numbers, so nothing is looked up to decide. Names without a dot and "
        + "localhost always go direct.\n\nRegular expressions and URL wildcards aren't supported."

    static let reconnectText = "The VPN has no scoped default route. Reconnect to route all destinations."

    static func statusText(_ status: LocalVPNProxy.Status, enabled: Bool, vpnUp: Bool) -> String {
        guard enabled else { return "Off" }
        switch status {
        case .off: return "Off"
        case .portInUse(let p): return "Port \(p) is in use"
        case .listening(let p): return "Listening on 127.0.0.1:\(p) · \(vpnUp ? "VPN connected" : "VPN down")"
        }
    }


    /// Every control, for the pane's enable and disable.
    var controls: [NSControl] {
        [enableCheck, portField, helpButton, ruleTable, defaultPopup,
         addButton, removeButton, upButton, downButton, rulesHelp, examplesButton]
    }

    // MARK: - Views

    private func build() {
        enableCheck = NSButton(checkboxWithTitle: "Enable on 127.0.0.1:", target: self,
                               action: #selector(toggleEnabled))
        enableCheck.setAccessibilityLabel("Enable the Local VPN proxy on 127.0.0.1")
        enableCheck.translatesAutoresizingMaskIntoConstraints = false
        portField = NSTextField()
        portField.identifier = NSUserInterfaceItemIdentifier("proxyPort")
        portField.delegate = self
        portField.placeholderString = String(LocalProxySettings.defaultPort)
        portField.translatesAutoresizingMaskIntoConstraints = false
        portField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        helpButton = makeHelpButton("About the Local VPN proxy", Self.helpText)

        statusLight = NSImageView()
        statusLight.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        statusLight.symbolConfiguration = .init(pointSize: 9, weight: .regular)
        statusLight.contentTintColor = .tertiaryLabelColor
        statusLight.translatesAutoresizingMaskIntoConstraints = false
        statusLight.widthAnchor.constraint(equalToConstant: 12).isActive = true
        statusLabel = NSTextField(labelWithString: "Off")
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 480).isActive = true


        buildRules()

        examplesButton = NSButton(title: "Show Config…", target: self, action: #selector(showExamples))
        examplesButton.bezelStyle = .rounded
        examplesButton.toolTip = "The proxy address, and how to set up browsers, Terminal, Git, SSH and curl"
    }

    private func buildRules() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let table = NSTableView()
        table.identifier = NSUserInterfaceItemIdentifier("proxyRuleList")
        table.rowHeight = 22
        table.usesAlternatingRowBackgroundColors = false
        // The pattern takes every width change; Action and the icon stay put.
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let pattern = NSTableColumn(identifier: .init("pattern"))
        pattern.title = "Pattern"
        pattern.resizingMask = .autoresizingMask
        // Narrower than the list on purpose: the autoresizing style widens it.
        pattern.width = 200
        table.addTableColumn(pattern)
        let action = NSTableColumn(identifier: .init("action"))
        action.title = "Action"
        action.width = 90
        action.minWidth = 90
        action.maxWidth = 90
        action.resizingMask = []
        table.addTableColumn(action)
        let status = NSTableColumn(identifier: .init("status"))
        status.title = ""
        status.width = 22
        status.minWidth = 22
        status.maxWidth = 22
        status.resizingMask = []
        table.addTableColumn(status)
        table.dataSource = self
        table.delegate = self
        table.registerForDraggedTypes([Self.rowType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.draggingDestinationFeedbackStyle = .gap
        scroll.documentView = table
        ruleTable = table
        ruleScroll = scroll
        buildDefaultRow()

        addButton = iconButton("plus", #selector(addRuleClicked), tooltip: "Add a rule above Default")
        removeButton = iconButton("minus", #selector(removeClicked), tooltip: "Remove the selected rule")
        upButton = iconButton("chevron.up", #selector(upClicked), tooltip: "Move the selected rule up")
        downButton = iconButton("chevron.down", #selector(downClicked), tooltip: "Move the selected rule down")
        rulesHelp = makeHelpButton("About proxy rules", Self.rulesHelpText)
        let buttons = NSStackView(views: [addButton, removeButton, upButton, downButton, rulesHelp])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 6
        ruleButtons = buttons
    }

    /// Default, under the scrolling rules and sharing their border: it is always
    /// checked last, so it never scrolls out of view. Its pop-up lines up with the
    /// rules' Action column.
    private func buildDefaultRow() {
        let box = NSBox()
        box.boxType = .custom
        box.borderColor = .gridColor
        box.borderWidth = 1
        box.cornerRadius = 0
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = .zero
        box.titlePosition = .noTitle
        box.translatesAutoresizingMaskIntoConstraints = false
        defaultLabel = NSTextField(labelWithString: "Default")
        defaultLabel.textColor = .secondaryLabelColor
        defaultLabel.toolTip = "Everything no rule matches"
        defaultLabel.translatesAutoresizingMaskIntoConstraints = false
        defaultPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        defaultPopup.addItems(withTitles: ["Proxy", "Direct"])
        defaultPopup.controlSize = .small
        defaultPopup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        defaultPopup.target = self
        defaultPopup.action = #selector(defaultChanged)
        defaultPopup.identifier = NSUserInterfaceItemIdentifier("proxyDefaultAction")
        defaultPopup.setAccessibilityLabel("Default action")
        defaultPopup.translatesAutoresizingMaskIntoConstraints = false
        let inner = NSView()
        box.contentView = inner
        inner.addSubview(defaultLabel)
        inner.addSubview(defaultPopup)
        let width = ruleTable.tableColumns.first { $0.identifier.rawValue == "action" }?.width ?? 90
        let icon = ruleTable.tableColumns.last?.width ?? 22
        // The table's cell spacing, measured against the rule rows' own pop-ups.
        let gap = ruleTable.intercellSpacing.width
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 26),
            defaultLabel.leadingAnchor.constraint(equalTo: inner.leadingAnchor, constant: gap / 2 - 0.5),
            defaultLabel.centerYAnchor.constraint(equalTo: inner.centerYAnchor),
            defaultPopup.widthAnchor.constraint(equalToConstant: width),
            defaultPopup.trailingAnchor.constraint(equalTo: inner.trailingAnchor, constant: -(icon + gap * 1.5 - 2.5)),
            defaultPopup.centerYAnchor.constraint(equalTo: inner.centerYAnchor),
            defaultLabel.trailingAnchor.constraint(lessThanOrEqualTo: defaultPopup.leadingAnchor, constant: -8),
        ])
        defaultRow = box

        let list = NSView()
        list.translatesAutoresizingMaskIntoConstraints = false
        list.addSubview(ruleScroll)
        list.addSubview(box)
        NSLayoutConstraint.activate([
            ruleScroll.topAnchor.constraint(equalTo: list.topAnchor),
            ruleScroll.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            ruleScroll.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            // One shared border line between the rules and Default.
            box.topAnchor.constraint(equalTo: ruleScroll.bottomAnchor, constant: -1),
            box.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            ruleScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
        ])
        ruleList = list
    }

    private func iconButton(_ symbol: String, _ action: Selector, tooltip: String) -> NSButton {
        let b = NSButton()
        b.title = ""
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        b.imagePosition = .imageOnly
        b.bezelStyle = .smallSquare
        b.setButtonType(.momentaryPushIn)
        b.target = self
        b.action = action
        b.toolTip = tooltip
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    /// A "?" whose popover is its tooltip.
    private func makeHelpButton(_ accessibility: String, _ text: String) -> NSButton {
        let b = NSButton(title: "", target: self, action: #selector(showHelp(_:)))
        b.bezelStyle = .helpButton
        b.controlSize = .small
        b.toolTip = text
        b.setAccessibilityLabel(accessibility)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    @objc private func showHelp(_ sender: NSButton) {
        guard let text = sender.toolTip, !text.isEmpty else { return }
        showHelpPopover(text, from: sender, store: &helpPopovers[ObjectIdentifier(sender)])
    }

    // MARK: - Loading

    /// Show a profile's settings. Never reports a change.
    func load(_ s: LocalProxySettings, mode: SplitMode, hasProfile: Bool) {
        abortEditing()
        loading = true
        // A port being typed is left alone unless the shown port itself changes (another
        // profile, or a save elsewhere).
        let typingPort = portField.currentEditor() != nil
        let portMoved = !hasProfile || !self.hasProfile || s.port != settings.port
        settings = s
        self.mode = mode
        self.hasProfile = hasProfile
        enableCheck.state = s.enabled ? .on : .off
        defaultPopup.selectItem(at: s.defaultAction == .proxy ? 0 : 1)
        defaultRow.isHidden = !hasProfile
        if !typingPort || portMoved {
            if typingPort { portField.abortEditing() }
            portField.stringValue = hasProfile ? String(s.port) : ""
        }
        ruleTable.reloadData()
        portChanged()
        updateButtons()
        refreshStatus()
        loading = false
    }

    /// The profile's mode changed in the Routing tab (the Exclude/Include radios): the
    /// Include-mode reconnect hint follows it at once.
    func setMode(_ m: SplitMode) {
        guard m != mode else { return }
        mode = m
        refreshStatus()
    }

    private func portChanged() {
    }

    private func notify() {
        guard !loading else { return }
        onChange?(settings)
    }

    // MARK: - Editing

    private static func isBlank(_ r: ProxyRule) -> Bool { ProxyRules.typed(r.pattern).isEmpty }

    /// Appends a blank rule above Default, with the action opposite to Default's (one
    /// equal to Default would do nothing), and starts editing it.
    func addRule() {
        guard hasProfile else { return }
        // A blank left from a previous add goes first, so there is never more than one.
        settings.rules.removeAll(where: Self.isBlank)
        guard settings.rules.count < ProxyRules.maxRules else {
            ruleTable.reloadData()
            updateButtons()
            NSSound.beep()
            return
        }
        settings.rules.append(ProxyRule(pattern: "", action: settings.defaultAction == .direct ? .proxy : .direct))
        let row = settings.rules.count - 1
        ruleTable.reloadData()
        ruleTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        updateButtons()
        notify()
        ruleTable.scrollRowToVisible(row)
        // Straight into editing: a blank row is otherwise a dead end.
        ruleTable.editColumn(0, row: row, with: nil, select: true)
    }

    /// Store a typed pattern. Blank drops the row, a rule that had a pattern included
    /// (as − would), so an emptied rule never stays in effect; an invalid pattern is
    /// refused with a beep and the row keeps what it had.
    @discardableResult
    func commitPattern(_ text: String, row: Int) -> Bool {
        guard row >= 0, row < settings.rules.count else { return false }
        let typed = ProxyRules.typed(text)
        if typed.isEmpty {
            // Blanked now, so the drop below takes this rule too and nothing can read the
            // old pattern in between.
            settings.rules[row].pattern = ""
            // Deferred: the table is still finishing this edit, and reloading inside it
            // leaves the editor orphaned.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let before = self.settings.rules.count
                self.settings.rules.removeAll(where: Self.isBlank)
                guard self.settings.rules.count != before else { return }
                self.ruleTable.reloadData()
                self.updateButtons()
                self.notify()
            }
            return true
        }
        if typed == settings.rules[row].pattern {
            patternField(row)?.stringValue = typed
            return true
        }
        if let problem = ProxyRules.problem(typed) {
            NSSound.beep()
            patternField(row)?.stringValue = settings.rules[row].pattern
            // The beep alone didn't say why; the reason appears at the field.
            showRefusal(problem.message, at: row)
            return false
        }
        settings.rules[row].pattern = typed
        patternField(row)?.stringValue = typed
        reloadStatus(row)
        notify()
        return true
    }

    /// A rule's action, or Default's for the Default row.
    func setAction(_ a: ProxyAction, row: Int) {
        if row == settings.rules.count {
            guard settings.defaultAction != a else { return }
            settings.defaultAction = a
        } else if row >= 0, row < settings.rules.count {
            guard settings.rules[row].action != a else { return }
            settings.rules[row].action = a
        } else {
            return
        }
        (row == settings.rules.count ? defaultPopup : actionPopup(row))?.selectItem(at: a == .proxy ? 0 : 1)
        notify()
    }

    func removeSelectedRule() {
        let s = ruleTable.selectedRow
        guard hasProfile, s >= 0, s < settings.rules.count else { return }
        settings.rules.remove(at: s)
        ruleTable.reloadData()
        if !settings.rules.isEmpty {
            ruleTable.selectRowIndexes(IndexSet(integer: min(s, settings.rules.count - 1)), byExtendingSelection: false)
        } else {
            ruleTable.deselectAll(nil)
        }
        updateButtons()
        notify()
    }

    func moveSelectedRule(by delta: Int) {
        let s = ruleTable.selectedRow
        guard s >= 0, s < settings.rules.count else { return }
        moveRule(from: s, to: s + delta)
    }

    /// Move a rule so it ends up at index `to`. Default never moves.
    func moveRule(from: Int, to: Int) {
        let n = settings.rules.count
        guard hasProfile, from >= 0, from < n, to >= 0, to < n, from != to else { return }
        let r = settings.rules.remove(at: from)
        settings.rules.insert(r, at: to)
        ruleTable.reloadData()
        ruleTable.selectRowIndexes(IndexSet(integer: to), byExtendingSelection: false)
        updateButtons()
        notify()
    }

    /// The rule row whose pattern is being edited, if any.
    func editingRow() -> Int? {
        guard let editor = ruleTable.window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField, field.isDescendant(of: ruleTable) else { return nil }
        let row = ruleTable.row(for: field)
        return row >= 0 ? row : nil
    }

    /// Drop what is being typed in the rule list.
    func abortEditing() {
        guard let editor = ruleTable.window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField, field.isDescendant(of: ruleTable) else { return }
        field.abortEditing()
    }

    @objc private func addRuleClicked() { addRule() }
    @objc private func removeClicked() { removeSelectedRule() }
    @objc private func upClicked() { moveSelectedRule(by: -1) }
    @objc private func downClicked() { moveSelectedRule(by: 1) }

    @objc private func toggleEnabled() {
        guard hasProfile else { return }
        settings.enabled = enableCheck.state == .on
        refreshStatus()
        notify()
    }

    @objc private func actionChanged(_ sender: NSPopUpButton) {
        setAction(sender.indexOfSelectedItem == 0 ? .proxy : .direct, row: sender.tag)
    }

    @objc private func defaultChanged() {
        setAction(defaultPopup.indexOfSelectedItem == 0 ? .proxy : .direct, row: settings.rules.count)
    }

    /// + stops at the cap; −, ↑ and ↓ need a rule selected, never Default.
    private func updateButtons() {
        let n = settings.rules.count
        let s = ruleTable.selectedRow
        let rule = hasProfile && s >= 0 && s < n
        addButton.isEnabled = hasProfile && n < ProxyRules.maxRules
        removeButton.isEnabled = rule
        upButton.isEnabled = rule && s > 0
        downButton.isEnabled = rule && s < n - 1
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !loading, let tf = obj.object as? NSTextField else { return }
        switch tf.identifier?.rawValue {
        case "proxyPattern":
            commitPattern(tf.stringValue, row: tf.tag)
        case "proxyPort":
            // A fixed number tools are configured against, so a bad value is refused
            // rather than silently replaced.
            guard hasProfile else { return }
            let typed = tf.stringValue.trimmingCharacters(in: .whitespaces)
            guard typed.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let port = Int(typed),
                  (1024...65535).contains(port) else {
                NSSound.beep()
                tf.stringValue = String(settings.port)
                return
            }
            tf.stringValue = String(port)
            guard port != settings.port else { return }
            settings.port = port
            portChanged()
            refreshStatus()
            // The app's config observer restarts the proxy on the new port.
            notify()
        default:
            break
        }
    }

    // MARK: - Table

    /// The rules only: Default is the row pinned under the table (defaultRow).
    func numberOfRows(in tableView: NSTableView) -> Int {
        hasProfile ? settings.rules.count : 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let n = settings.rules.count
        guard row >= 0, row < n else { return nil }
        switch tableColumn?.identifier.rawValue {
        case "pattern":
            let tf = NSTextField()
            tf.isBordered = false
            tf.drawsBackground = false
            tf.isEditable = true
            tf.delegate = self
            tf.identifier = NSUserInterfaceItemIdentifier("proxyPattern")
            tf.placeholderString = "corp.example"
            tf.stringValue = settings.rules[row].pattern
            tf.tag = row
            tf.usesSingleLineMode = true
            tf.lineBreakMode = .byTruncatingTail
            return centred(tf, inset: 2)
        case "action":
            let p = NSPopUpButton(frame: .zero, pullsDown: false)
            p.addItems(withTitles: ["Proxy", "Direct"])
            p.controlSize = .small
            p.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            p.tag = row
            p.target = self
            p.action = #selector(actionChanged(_:))
            p.selectItem(at: settings.rules[row].action == .proxy ? 0 : 1)
            p.identifier = NSUserInterfaceItemIdentifier("proxyAction")
            p.setAccessibilityLabel("Action")
            return centred(p, inset: 0)
        case "status":
            let iv = NSImageView()
            iv.identifier = NSUserInterfaceItemIdentifier("proxyRuleStatus")
            guard !ProxyRules.typed(settings.rules[row].pattern).isEmpty,
                  let problem = ProxyRules.problem(settings.rules[row].pattern),
                  let symbol = ProfilesPane.statusSymbol(.invalid) else { return iv }
            iv.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)
            iv.symbolConfiguration = .init(pointSize: 12, weight: .regular)
            iv.contentTintColor = symbol.tint
            iv.toolTip = problem.message
            iv.setAccessibilityLabel("Invalid. " + problem.message)
            return iv
        default:
            return nil
        }
    }

    /// A cell view holding `v` at the row's vertical centre, so text and pop-ups sit
    /// level whatever their own height.
    private func centred(_ v: NSView, inset: CGFloat) -> NSTableCellView {
        let cell = NSTableCellView()
        v.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(v)
        if let tf = v as? NSTextField { cell.textField = tf }
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: inset),
            v.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -inset),
            v.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private var refusalPopover: NSPopover?
    /// A refused pattern's reason, in a popover at the row's pattern field.
    private func showRefusal(_ message: String, at row: Int) {
        refusalPopover?.close()
        guard let field = patternField(row) else { return }
        let text = NSTextField(wrappingLabelWithString: message)
        text.preferredMaxLayoutWidth = 280
        let vc = NSViewController()
        let box = NSView()
        text.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            text.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            text.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            text.widthAnchor.constraint(lessThanOrEqualToConstant: 280),
        ])
        vc.view = box
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.show(relativeTo: field.bounds, of: field, preferredEdge: .maxY)
        refusalPopover = p
        lastRefusal = message
    }
    /// The last reason shown, for the harness.
    private(set) var lastRefusal: String?
    private func patternField(_ row: Int) -> NSTextField? {
        guard row < ruleTable.numberOfRows,
              let c = ruleTable.tableColumns.firstIndex(where: { $0.identifier.rawValue == "pattern" }) else { return nil }
        return (ruleTable.view(atColumn: c, row: row, makeIfNecessary: false) as? NSTableCellView)?.textField
    }

    private func actionPopup(_ row: Int) -> NSPopUpButton? {
        guard row < ruleTable.numberOfRows,
              let c = ruleTable.tableColumns.firstIndex(where: { $0.identifier.rawValue == "action" }) else { return nil }
        return ruleTable.view(atColumn: c, row: row, makeIfNecessary: false)?.subviews.first as? NSPopUpButton
    }

    private func reloadStatus(_ row: Int) {
        guard row < ruleTable.numberOfRows,
              let c = ruleTable.tableColumns.firstIndex(where: { $0.identifier.rawValue == "status" }) else { return }
        ruleTable.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: c))
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
    }

    // Drag to reorder. Default is pinned under the table, so every drop lands above it.

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard hasProfile, row >= 0, row < settings.rules.count else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(row), forType: Self.rowType)
        return item
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard (info.draggingSource as? NSTableView) === ruleTable, row >= 0, row <= settings.rules.count
        else { return [] }
        tableView.setDropRow(row, dropOperation: .above)
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let s = info.draggingPasteboard.pasteboardItems?.first?.string(forType: Self.rowType),
              let from = Int(s), from >= 0, from < settings.rules.count,
              row >= 0, row <= settings.rules.count else { return false }
        // Dropping above row `row`: moving down, the rule's own removal shifts it by one.
        let to = from < row ? row - 1 : row
        guard to != from else { return false }
        moveRule(from: from, to: to)
        return true
    }

    // MARK: - Status

    /// Called from the pane's status refresh (the app's poll while Settings is shown).
    func refreshStatus() {
        let enabled = hasProfile && settings.enabled
        let status = proxy()?.status ?? .off
        let up = proxy()?.isVPNUp ?? false
        var text = Self.statusText(status, enabled: enabled, vpnUp: up)
        var tip: String?
        switch (enabled, status) {
        case (true, .listening): statusLight.contentTintColor = up ? .systemGreen : .systemOrange
        case (true, .portInUse): statusLight.contentTintColor = .systemRed
        default: statusLight.contentTintColor = .tertiaryLabelColor
        }
        // Include mode routes non-listed destinations for the proxy only through the
        // utun's scoped default, which the route owner adds at connect (support files
        // older than that added it only with the switch on then).
        let s = session()
        if enabled, up, mode == .include,
           let sess = ServerRoutes.loadSession(dir: s.dir, expectedOwner: s.owner), !sess.proxyRoute {
            text = Self.reconnectText
            tip = Self.reconnectText
            statusLight.contentTintColor = .systemOrange
        }
        statusLabel.stringValue = text
        statusLabel.toolTip = tip
        statusLight.toolTip = tip
    }

    // MARK: - Examples

    /// Opens the per-tool examples, for the shown port, as a sheet on the Settings
    /// window; the last chosen tool is remembered (LocalProxyLastClient).
    @objc func showExamples() {
        guard examplesSheet == nil, let parent = examplesButton.window else { return }
        let sheet = LocalProxyExamplesSheet(port: settings.port, pasteboard: pasteboard, defaults: defaults,
                                            maxWidth: parent.contentLayoutRect.width)
        sheet.onClose = { [weak self] in self?.examplesSheet = nil }
        examplesSheet = sheet
        parent.beginSheet(sheet.window)
    }
}
