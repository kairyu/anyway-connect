import AppKit

// ── Status window ────────────────────────────────────────────────────────────
//
// What the connection is doing, in one place, opened from the menu's "Status…":
//
//   Overview         Connection, Connected for, Profile, Tunnel, Traffic (the utun's bytes and
//                    speed), VPN DNS, Routing, Routes (counted by source), Local proxy and the
//                    public IP (both addresses with split routing); only the rows that
//                    have a value, in the Settings form style. A tab of its own, so the
//                    tabs keep one place and height whatever it holds. While connected,
//                    a Reconnect button at the right of the Connection row.
//   Routes           the routes the session's settings put in place (StatusModel.userRoutes),
//                    with when each was added and, for a listed domain's, the last DNS
//                    answer that confirmed it. Owner, Added and Last answer sort.
//   Server Routes    what the server pushed and what the wrapper did with each (was the
//                    Server Routes sheet).
//   Logs             a source-list sidebar picks the file: a group per log (Connection,
//                    the tunnel log; Privileged helper, the daemon's log), and under each
//                    its sessions by start, the current one marked "(Current)" (SessionLog
//                    in HelperLog.swift), with the endpoint in the row's tooltip. The pick
//                    is kept by its start across a rotation, and remembered, as the tab is.
//
// Everything shown comes from a StatusSnapshot that StatusModel builds; this file only
// lays it out. The data sources are seams (`snapshot`, `connectionLogURL`, `helperLogURL`) so the screenshot
// harness never reads the machine's own state. A 2 s timer runs while the window is
// visible, as the Logs pane's did, and stops when it closes.

/// Everything the Status window shows outside the log, built once per refresh.
struct StatusSnapshot: Equatable {
    var summary: [StatusRow]
    /// The tunnel is up: decides which empty-state text the tables show.
    var connected: Bool
    var routes: [UserRouteRow]
    /// The live session's server routes; nil when there are none.
    var serverRoutes: ServerRoutesReport?
    /// The gateway name the user connected to, for the server summary line.
    var host: String?
    /// The Overview's Reconnect button: hidden when nil (not connected), enabled for
    /// `.reconnect`, disabled otherwise (busy, or the endpoint gone, as its tooltip says).
    var reconnect: Reconnect.Plan? = nil

    static let disconnected = StatusSnapshot(
        summary: StatusModel.summary(connection: nil, profileName: nil, inputs: nil, localProxy: nil),
        connected: false, routes: [], serverRoutes: nil, host: nil)
}

private let kLastTabKey = "StatusLastTab"
/// Before the Type and Session pop-ups: "Connection", "Privileged helper" or "Previous
/// helper session". Read once to carry the choice over.
private let kLastLogKey = "StatusLastLog"
private let kLastLogTypeKey = "StatusLastLogType"
private let kLastLogSessionKey = "StatusLastLogSession"

/// Escape and ⌘. close it, as they close Settings.
final class StatusWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

final class StatusWindowController: NSWindowController, NSWindowDelegate, NSTabViewDelegate,
                                    NSTableViewDataSource, NSTableViewDelegate {
    static let tabs = ["Overview", "Routes", "Server Routes", "Logs"]
    /// The Logs tab's Type pop-up, the default first.
    static let logs = LogType.allCases.map(\.title)
    /// The summary's rows, in order; StatusModel.summary leaves out those with no value.
    /// The public IP rows are PublicIPMonitor.statusRows: one address, or both with
    /// split routing.
    static let summaryLabels = ["Connection", "Connected for", "Profile", "Tunnel", "Traffic", "VPN DNS",
                                "Routing", "Routes", "Local proxy",
                                "Public IP", "Public IP (direct)", "Public IP (VPN)"]
    static let noLogText = "(no log yet — connect to generate output)"
    static let noPreviousConnectionText = "(no previous connection session)"
    static let noUserRoutesText = "No routes from your list."
    static let noServerRoutesText = "No server routes for the current session."

    // Seams for the screenshot harness, which must not read this machine's session,
    // config or log. The app never changes them.
    var snapshot: () -> StatusSnapshot = {
        (NSApp.delegate as? AppDelegate)?.statusSnapshot() ?? .disconnected
    }
    /// openconnect.log; its .1 and .2 are beside it. A closure, so a harness that sets
    /// its own never starts VPNRunner.
    var connectionLogURL: () -> URL = { VPNRunner.shared.logFile }
    /// The helper log; its .1 and .2 are beside it.
    var helperLogURL = HelperLog.url
    /// The Reconnect button's action: AppDelegate.requestReconnect, the menu's path.
    var onReconnect: () -> Void = { (NSApp.delegate as? AppDelegate)?.requestReconnect() }
    /// Asks for a fresh read of the session's files and routes on each 2 s tick; the
    /// app's own poll is every 8 s. The read lands in refresh() when it is done, and
    /// does nothing while not connected.
    var requestInputs: () -> Void = { (NSApp.delegate as? AppDelegate)?.refreshRoutingInputs() }
    var pasteboard: NSPasteboard = .general

    /// What the window shows now.
    private(set) var current = StatusSnapshot.disconnected
    private var applied = false
    private var timer: Timer?
    /// Whether the 2 s refresh is running.
    var isPolling: Bool { timer != nil }

    private var summaryGrid: NSGridView!
    private var summaryValues: [NSTextField] = []
    private(set) var tabView: NSTabView!
    private(set) var routesTable: NSTableView!
    private(set) var routesEmpty: NSTextField!
    private(set) var serverTable: NSTableView!
    private(set) var serverEmpty: NSTextField!
    private(set) var serverLines: [NSTextField] = []
    private(set) var badLinesNote: NSTextField!
    private(set) var copyButton: NSButton!
    private(set) var logView: NSTextView!
    /// The Logs tab's sidebar: a group per log type, its sessions under it.
    private(set) var logSidebar: NSOutlineView!
    private var sidebarSource: LogSidebarSource!
    /// Each type's sessions as the sidebar shows them, Current first.
    private(set) var sessionsByType: [LogType: [LogSessionInfo]] = [:]
    /// The picked type's sessions, Current first.
    var logSessions: [LogSessionInfo] { sessionsByType[selectedLogType] ?? [] }
    /// The picked log type.
    private(set) var selectedLogType: LogType = .connection
    /// The picked session's index: 0 for Current.
    private(set) var selectedSession = 0
    /// Set while the sidebar is rebuilt, so its selection change is not read as a pick.
    private var rebuildingSidebar = false
    private(set) var reconnectButton: NSButton!

    convenience init() {
        let win = StatusWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable],
                               backing: .buffered, defer: false)
        win.title = "Status"
        win.isReleasedWhenClosed = false
        win.contentMinSize = NSSize(width: 520, height: 400)
        self.init(window: win)
        win.delegate = self
        buildUI()
        win.center()
    }

    // MARK: - Layout

    private func buildUI() {
        guard let content = window?.contentView else { return }

        // The summary: the Settings form (13 pt right-aligned headings with a colon,
        // 8 pt to the value). Values truncate rather than widen the window, and carry
        // the whole text as a tooltip.
        // A third column holds the Reconnect button on the Connection row; it is hidden
        // with the button, so the values keep the full width while disconnected.
        reconnectButton = NSButton(title: "Reconnect", target: self, action: #selector(reconnectAction))
        reconnectButton.bezelStyle = .rounded
        reconnectButton.setContentHuggingPriority(.required, for: .horizontal)
        reconnectButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        var rows: [[NSView]] = []
        for name in Self.summaryLabels {
            let l = NSTextField(labelWithString: name + ":")
            l.font = .systemFont(ofSize: 13)
            l.alignment = .right
            let v = NSTextField(labelWithString: "")
            v.font = .systemFont(ofSize: 13)
            v.isSelectable = true
            v.lineBreakMode = .byTruncatingTail
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            // The values take the slack, not the button's column.
            v.setContentHuggingPriority(.init(1), for: .horizontal)
            summaryValues.append(v)
            rows.append([l, v, name == "Connection" ? reconnectButton : NSGridCell.emptyContentView])
        }
        summaryGrid = NSGridView(views: rows)
        summaryGrid.translatesAutoresizingMaskIntoConstraints = false
        summaryGrid.columnSpacing = 8
        summaryGrid.rowSpacing = 6
        summaryGrid.column(at: 0).xPlacement = .trailing
        summaryGrid.column(at: 1).xPlacement = .fill
        summaryGrid.column(at: 2).xPlacement = .trailing
        summaryGrid.column(at: 2).isHidden = true
        // The headings' column is as wide as the widest heading, so the values get the
        // rest of the window: left free, the grid gave its slack to the headings.
        summaryGrid.column(at: 0).width = ceil(rows.map { $0[0].fittingSize.width }.max() ?? 0)
        for r in 0..<summaryGrid.numberOfRows { summaryGrid.row(at: r).yPlacement = .center }

        tabView = NSTabView()
        tabView.translatesAutoresizingMaskIntoConstraints = false
        for (name, view) in zip(Self.tabs, [buildOverviewTab(), buildRoutesTab(), buildServerTab(), buildLogsTab()]) {
            let item = NSTabViewItem(identifier: name)
            item.label = name
            item.view = view
            tabView.addTabViewItem(item)
        }
        let saved = UserDefaults.standard.string(forKey: kLastTabKey)
        tabView.selectTabViewItem(withIdentifier: Self.tabs.contains(saved ?? "") ? saved! : "Overview")
        tabView.delegate = self

        // The tabs fill the window, so each table gets the whole height and nothing
        // above them changes size as the connection does.
        content.addSubview(tabView)
        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            tabView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            tabView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
    }

    private func table(_ columns: [(String, String, CGFloat)]) -> (NSTableView, NSScrollView) {
        let t = NSTableView()
        t.rowHeight = 18
        t.usesAlternatingRowBackgroundColors = true
        t.intercellSpacing = NSSize(width: 6, height: 2)
        t.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for (id, title, w) in columns {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = w
            c.minWidth = 50
            t.addTableColumn(c)
        }
        t.dataSource = self
        t.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = t
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return (t, scroll)
    }

    /// Secondary text centred over an empty table.
    private func emptyLabel(over scroll: NSScrollView, in container: NSView) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(l)
        NSLayoutConstraint.activate([
            l.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            l.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        return l
    }

    private func smallLine() -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    /// Pins `views` top to bottom inside `container`, the `fill` one taking the height.
    private func stack(_ views: [NSView], fill: NSView, in container: NSView) {
        let m: CGFloat = 12
        var above: NSLayoutYAxisAnchor = container.topAnchor
        for (i, v) in views.enumerated() {
            container.addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: above, constant: i == 0 ? m : 8),
                v.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: m),
                v.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -m),
            ])
            if v !== fill { v.setContentHuggingPriority(.required, for: .vertical) }
            above = v.bottomAnchor
        }
        container.bottomAnchor.constraint(equalTo: above, constant: m).isActive = true
        fill.setContentHuggingPriority(.init(1), for: .vertical)
        fill.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
    }

    private func buttonRow(_ buttons: [NSView], trailing: Bool) -> NSStackView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: trailing ? [spacer] + buttons : buttons + [spacer])
        row.orientation = .horizontal
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    /// The summary, top-aligned in its tab; the rows without a value are hidden.
    private func buildOverviewTab() -> NSView {
        let container = NSView()
        container.addSubview(summaryGrid)
        NSLayoutConstraint.activate([
            summaryGrid.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            summaryGrid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            summaryGrid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            summaryGrid.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -16),
        ])
        return container
    }

    private func buildRoutesTab() -> NSView {
        let container = NSView()
        let (t, scroll) = table([("dest", "Destination", 130), ("path", "Path", 50),
                                 ("owner", "Owner", 200), ("added", "Added", 148),
                                 ("answer", "Last answer", 148), ("state", "State", 80)])
        routesTable = t
        // Click Owner to group the rows by owner, Added or Last answer to order them by
        // time; again to reverse.
        for (id, key) in [("owner", RouteSortKey.owner), ("added", .added), ("answer", .lastAnswer)] {
            t.tableColumns.first { $0.identifier.rawValue == id }?.sortDescriptorPrototype =
                NSSortDescriptor(key: key.rawValue, ascending: true)
        }
        stack([scroll], fill: scroll, in: container)
        routesEmpty = emptyLabel(over: scroll, in: container)
        return container
    }

    private func buildServerTab() -> NSView {
        let container = NSView()
        serverLines = [smallLine(), smallLine()]
        let (t, scroll) = table([("dir", "Direction", 90), ("range", "Range", 190), ("applied", "Applied", 230)])
        serverTable = t
        badLinesNote = smallLine()
        copyButton = button("Copy", #selector(copyServerRoutes))
        stack(serverLines + [scroll, badLinesNote, buttonRow([copyButton], trailing: true)],
              fill: scroll, in: container)
        serverEmpty = emptyLabel(over: scroll, in: container)
        return container
    }

    private func buildLogsTab() -> NSView {
        let container = NSView()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        logView = NSTextView()
        logView.isEditable = false
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.isVerticallyResizable = true
        logView.isHorizontallyResizable = false
        logView.autoresizingMask = [.width]
        logView.textContainer?.widthTracksTextView = true
        scroll.documentView = logView

        // The sidebar, styled as Settings' profile list: a plain bordered list with
        // 22 pt rows. Each log type is a heading row that can't be picked, with its
        // sessions under it; nothing collapses, so there are no disclosure triangles.
        logSidebar = NSOutlineView()
        logSidebar.headerView = nil
        logSidebar.rowHeight = 22
        logSidebar.indentationPerLevel = 0
        logSidebar.allowsEmptySelection = false
        logSidebar.allowsMultipleSelection = false
        logSidebar.setAccessibilityLabel("Logs")
        let col = NSTableColumn(identifier: .init("session"))
        col.resizingMask = .autoresizingMask
        logSidebar.addTableColumn(col)
        logSidebar.outlineTableColumn = col
        sidebarSource = LogSidebarSource(owner: self)
        logSidebar.dataSource = sidebarSource
        logSidebar.delegate = sidebarSource
        let side = NSScrollView()
        side.documentView = logSidebar
        side.hasVerticalScroller = true
        side.autohidesScrollers = true
        side.borderType = .bezelBorder
        side.translatesAutoresizingMaskIntoConstraints = false

        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(side)
        body.addSubview(scroll)
        NSLayoutConstraint.activate([
            side.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            side.topAnchor.constraint(equalTo: body.topAnchor),
            side.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            side.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
            scroll.leadingAnchor.constraint(equalTo: side.trailingAnchor, constant: 8),
            scroll.topAnchor.constraint(equalTo: body.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor),
        ])

        let (type, session) = Self.savedLogChoice()
        selectedLogType = type
        selectedSession = session
        savedSession = session
        let buttons = buttonRow([button("Refresh", #selector(refreshLogAction)),
                                 button("Open in Console", #selector(openConsole))], trailing: true)
        stack([body, buttons], fill: body, in: container)
        return container
    }
    /// Wide enough for "Dec 29 2025 02:42 (Current)", the widest row.
    static let sidebarWidth: CGFloat = 210

    // MARK: - Tabs

    /// Selects "Overview", "Routes", "Server Routes" or "Logs"; anything else is ignored.
    func show(tab: String) {
        guard Self.tabs.contains(tab) else { return }
        tabView.selectTabViewItem(withIdentifier: tab)
        // didSelect doesn't fire for the tab already shown.
        UserDefaults.standard.set(tab, forKey: kLastTabKey)
    }

    var selectedTab: String? { tabView.selectedTabViewItem?.identifier as? String }
    /// Selects one of `logs` on the Logs tab, on its Current session; anything else is
    /// ignored.
    func show(log: String) {
        guard let t = LogType.allCases.first(where: { $0.title == log }) else { return }
        pick(t, 0)
    }
    /// Selects a session of the picked type by index (0 Current, 1 and 2 the ones
    /// before) when it exists.
    func show(session index: Int) {
        reloadSessions()
        guard logSessions.contains(where: { $0.index == index }) else { return }
        pick(selectedLogType, index)
    }
    var selectedLog: String { selectedLogType.title }
    /// The sidebar's session titles for a type, Current first, as the rows show them.
    func sessionTitles(_ t: LogType) -> [String] {
        let now = Date()
        return (sessionsByType[t] ?? []).map { SessionLog.label($0, now: now, withEndpoint: false) }
    }
    /// The picked row's title.
    var selectedSessionTitle: String? {
        logSessions.first { $0.index == selectedSession }.map { SessionLog.label($0, withEndpoint: false) }
    }
    /// A pick, from a click in the sidebar or show(log:) / show(session:).
    func pick(_ t: LogType, _ index: Int) {
        let typeChanged = t != selectedLogType
        selectedLogType = t
        selectedSession = index
        savedSession = index
        UserDefaults.standard.set(t.rawValue, forKey: kLastLogTypeKey)
        UserDefaults.standard.set(index, forKey: kLastLogSessionKey)
        if typeChanged { reloadSessions() }
        selectSidebarRow()
        refreshLog(force: true)
    }
    /// The session to pick when the list is next built (the saved one, or Current).
    private var savedSession = 0
    /// The remembered Type and Session; the older single choice carried over.
    static func savedLogChoice(_ d: UserDefaults = .standard) -> (LogType, Int) {
        if let raw = d.string(forKey: kLastLogTypeKey), let t = LogType(rawValue: raw) {
            let n = d.integer(forKey: kLastLogSessionKey)
            return (t, (0...SessionLog.keep).contains(n) ? n : 0)
        }
        switch d.string(forKey: kLastLogKey) {
        case "Privileged helper": return (.helper, 0)
        case "Previous helper session": return (.helper, 1)
        default: return (.connection, 0)
        }
    }
    private func logBase(_ t: LogType) -> URL { t == .connection ? connectionLogURL() : helperLogURL }
    /// Rebuilds the sidebar when any log's files or their starts changed. The first
    /// build picks the saved session. After that the pick follows the session, not its
    /// number: Current stays on the newest file, and a previous session is found again
    /// by its start, so after a connect rotates the files it is shown as .2. One that is
    /// gone, or rotated out, falls back to Current.
    private func reloadSessions() {
        var lists: [LogType: [LogSessionInfo]] = [:]
        for t in LogType.allCases { lists[t] = SessionLog.sessions(t, base: logBase(t)) }
        guard lists != sessionsByType else { return }
        let old = sessionsByType[selectedLogType] ?? []
        let list = lists[selectedLogType] ?? []
        let keep: Int
        if old.isEmpty {
            keep = list.contains { $0.index == savedSession } ? savedSession : 0
        } else if let was = old.first(where: { $0.index == selectedSession }), was.index > 0 {
            keep = list.first { $0.index > 0 && $0.start != nil && $0.start == was.start }?.index ?? 0
        } else {
            keep = 0
        }
        if keep != selectedSession {
            selectedSession = keep
            savedSession = keep
            UserDefaults.standard.set(keep, forKey: kLastLogSessionKey)
        }
        sessionsByType = lists
        sidebarSource.rebuild(lists)
        rebuildingSidebar = true
        logSidebar.reloadData()
        rebuildingSidebar = false
        selectSidebarRow()
    }
    /// Selects the picked session's row without reading it as a new pick.
    private func selectSidebarRow() {
        guard let item = sidebarSource.item(selectedLogType, selectedSession) else { return }
        let row = logSidebar.row(forItem: item)
        guard row >= 0, logSidebar.selectedRow != row else { return }
        rebuildingSidebar = true
        logSidebar.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        rebuildingSidebar = false
    }
    /// The sidebar's selection changed: a click unless the sidebar is being rebuilt.
    fileprivate func sidebarSelectionChanged() {
        guard !rebuildingSidebar,
              let node = logSidebar.item(atRow: logSidebar.selectedRow) as? LogSidebarSource.Node,
              let session = node.session else { return }
        guard node.type != selectedLogType || session.index != selectedSession else { return }
        pick(node.type, session.index)
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        if let id = tabViewItem?.identifier as? String { UserDefaults.standard.set(id, forKey: kLastTabKey) }
    }

    // MARK: - Refresh

    /// Reads the snapshot and the log, and starts the 2 s refresh if the window is on
    /// screen. Tables reload only when the snapshot changed, so a poll keeps the
    /// selection and the scroll position.
    func refresh() {
        let s = snapshot()
        if !applied || s != current {
            current = s
            applied = true
            apply(s)
        }
        refreshLog(force: false)
        if timer == nil, window?.isVisible == true {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.requestInputs()
                self?.refresh()
            }
        }
    }

    func stopTimer() { timer?.invalidate(); timer = nil }

    func windowWillClose(_ notification: Notification) {
        stopTimer()
    }

    private func apply(_ s: StatusSnapshot) {
        for (i, name) in Self.summaryLabels.enumerated() {
            let value = s.summary.first { $0.label == name }?.value
            summaryValues[i].stringValue = value ?? ""
            summaryValues[i].toolTip = value
            summaryGrid.row(at: i).isHidden = value == nil
        }
        summaryGrid.column(at: 2).isHidden = s.reconnect == nil
        reconnectButton.isHidden = s.reconnect == nil
        if case .reconnect? = s.reconnect { reconnectButton.isEnabled = true } else { reconnectButton.isEnabled = false }
        if case .refused(.endpointGone)? = s.reconnect { reconnectButton.toolTip = Reconnect.endpointGoneText }
        else { reconnectButton.toolTip = "Disconnect, then connect to the same endpoint again (⇧⌘D in the menu)" }

        sortRoutes()
        routesTable.reloadData()
        routesEmpty.stringValue = s.connected ? Self.noUserRoutesText : StatusModel.notConnectedText
        routesEmpty.isHidden = !s.routes.isEmpty

        serverTable.reloadData()
        if let r = s.serverRoutes {
            let (a, b) = StatusModel.summary(r, host: s.host)
            for (l, t) in zip(serverLines, [a, b]) { l.stringValue = t; l.toolTip = t }
            serverEmpty.isHidden = true
            copyButton.isEnabled = true
            badLinesNote.stringValue = r.badLines == 0 ? "" : "\(r.badLines) line\(r.badLines == 1 ? "" : "s") "
                + "in the file couldn't be read and \(r.badLines == 1 ? "is" : "are") not shown."
        } else {
            for l in serverLines { l.stringValue = ""; l.toolTip = nil }
            serverEmpty.stringValue = s.connected ? Self.noServerRoutesText : StatusModel.notConnectedText
            serverEmpty.isHidden = false
            copyButton.isEnabled = false
            badLinesNote.stringValue = ""
        }
    }

    /// As the Logs pane did: the picked file, scrolled to the end when it changed (or
    /// always, for Refresh and a new pick).
    private func refreshLog(force: Bool) {
        reloadSessions()
        let file = SessionLog.url(logBase(selectedLogType), index: selectedSession)
        let previous = selectedSession > 0
        let text: String
        if selectedLogType == .helper {
            text = HelperLog.displayText(HelperLog.tailLines(url: file), previous: previous)
        } else {
            let log = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            text = log.isEmpty ? (previous ? Self.noPreviousConnectionText : Self.noLogText) : log
        }
        guard force || text != logView.string else { return }
        logView.string = text
        logView.scrollToEndOfDocument(nil)
    }

    @objc private func refreshLogAction() { refreshLog(force: true) }

    /// The button as the menu's Reconnect, then a refresh so it greys out at once.
    @objc func reconnectAction() {
        onReconnect()
        refresh()
    }

    /// The file Open in Console opens for the picked log and session; nil for a file
    /// that does not exist (no such session yet), so Console is never handed a missing file.
    var consoleFile: URL? {
        let file = SessionLog.url(logBase(selectedLogType), index: selectedSession)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
    @objc private func openConsole() {
        guard let file = consoleFile else { NSSound.beep(); return }
        NSWorkspace.shared.open([file],
            withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"),
            configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func copyServerRoutes() {
        guard let r = current.serverRoutes else { return }
        pasteboard.clearContents()
        pasteboard.setString(StatusModel.copyText(r), forType: .string)
    }

    // MARK: - Tables

    /// The Routes rows in the table's order: the model's, or sorted by a column.
    private(set) var shownRoutes: [UserRouteRow] = []

    private func sortRoutes() {
        if let d = routesTable?.sortDescriptors.first, let key = d.key.flatMap(RouteSortKey.init(rawValue:)) {
            shownRoutes = StatusModel.sorted(current.routes, by: key, ascending: d.ascending)
        } else {
            shownRoutes = current.routes
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard tableView === routesTable else { return }
        sortRoutes()
        tableView.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === routesTable ? current.routes.count : current.serverRoutes?.entries.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell." + col.identifier.rawValue)
        let tf = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let t = NSTextField(labelWithString: "")
            t.identifier = id
            t.lineBreakMode = .byTruncatingTail
            return t
        }()
        tf.font = .systemFont(ofSize: 13)
        tf.textColor = .labelColor
        if tableView === routesTable {
            guard let r = shownRoutes[safe: row] else { return nil }
            switch col.identifier.rawValue {
            case "dest":
                tf.stringValue = r.destination
                tf.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            case "path": tf.stringValue = r.path.rawValue
            case "owner":
                tf.stringValue = r.owner
                tf.toolTip = r.ownerDetail ?? r.owner
                return tf
            case "added", "answer":
                let added = col.identifier.rawValue == "added"
                let d = added ? r.added : r.lastAnswer
                tf.stringValue = StatusModel.timeText(d)
                tf.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
                if d == nil { tf.textColor = .secondaryLabelColor }
                tf.toolTip = added ? StatusModel.addedTooltip(r) : StatusModel.lastAnswerTooltip(r)
                return tf
            default:
                tf.stringValue = Self.stateText(r.present)
                if r.present == false { tf.textColor = .systemRed }
                if r.present == nil { tf.textColor = .secondaryLabelColor }
            }
        } else {
            guard let e = current.serverRoutes?.entries[safe: row] else { return nil }
            switch col.identifier.rawValue {
            case "dir": tf.stringValue = StatusModel.direction(e.kind)
            case "range":
                tf.stringValue = StatusModel.range(e)
                tf.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            default: tf.stringValue = StatusModel.applied(e.status)
            }
        }
        tf.toolTip = tf.stringValue
        return tf
    }

    /// The Routes tab's State column: whether the kernel has the route on its path.
    static func stateText(_ present: Bool?) -> String {
        switch present {
        case true?: return "In place"
        case false?: return "Missing"
        case nil: return "—"
        }
    }
}

// ── The app's snapshot ───────────────────────────────────────────────────────

extension AppDelegate {
    /// The Status window's default snapshot: the menu's connection state, the
    /// session's profile, and the inputs refreshRoutingInputs() last read.
    func statusSnapshot() -> StatusSnapshot {
        guard case let .connected(key, host) = state else {
            var s = StatusSnapshot.disconnected
            // Mid-connect: the menu's state line, not "Not connected.".
            if busy {
                s.summary = StatusModel.summary(connection: "Working…", profileName: nil, inputs: nil, localProxy: nil)
            }
            s.summary += publicIP.statusRows
            return s
        }
        let config = ConfigStore.shared.config
        let inputs = routingInputs
        let profile = sessionProfile(key: key, config: config)
        let endpoint = profile?.endpoints.first { $0.key == key }
        let name = endpoint.flatMap { $0.label.isEmpty ? nil : $0.label } ?? host
        let connection = busy ? "Working…" : "Connected to \(name)" + (name == host ? "" : " (\(host))")
        // The listener follows the active profile's switch, not the session's.
        var proxy: String?
        if ConfigStore.shared.activeProfile?.lanAccess.localProxy.enabled == true {
            proxy = ProxyTab.statusText(localProxy.status, enabled: true, vpnUp: localProxy.isVPNUp)
        }
        let routes = profile.map { StatusModel.userRoutes(profile: $0, inputs: inputs) } ?? []
        let stats = StatusModel.statsRows(
            sessionStart: inputs?.serverRoutes.map { Date(timeIntervalSince1970: TimeInterval($0.session.epoch)) },
            traffic: inputs?.session.flatMap { trafficMeter.sample($0.tundev) },
            routes: profile.flatMap { StatusModel.routeCountsText(routes, profile: $0, inputs: inputs) })
        return StatusSnapshot(
            // The menu's public IP, both addresses with split routing.
            summary: StatusModel.summary(connection: connection, profileName: profile?.name,
                                         inputs: inputs, localProxy: proxy) + stats + publicIP.statusRows,
            connected: true,
            routes: routes,
            serverRoutes: inputs?.serverRoutes,
            host: host,
            reconnect: reconnectPlan())
    }

    /// The session's own profile: the live record names it; without one, the profile
    /// holding the endpoint, the active one first.
    func sessionProfile(key: String, config: AppConfig) -> Profile? {
        let holding = { (p: Profile) in p.endpoints.contains { $0.key == key } }
        return routingInputs?.record.flatMap { r in config.profiles.first { $0.id == r.profileID } }
            ?? config.profiles.first { $0.id == config.activeProfileID && holding($0) }
            ?? config.profiles.first(where: holding)
    }

    /// Status ▸ Routes for get_routing: only while connected, and only for the
    /// session's profile.
    func sessionRouteRows(profileID: String) -> [UserRouteRow]? {
        guard case let .connected(key, _) = state,
              let profile = sessionProfile(key: key, config: ConfigStore.shared.config), profile.id == profileID
        else { return nil }
        return StatusModel.userRoutes(profile: profile, inputs: routingInputs)
    }
}

/// The Logs sidebar's rows, one flat list: each log type's heading, then its sessions.
/// Separate from the window controller, whose table delegate methods serve the Routes
/// tables.
final class LogSidebarSource: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    final class Node: NSObject {
        let type: LogType
        /// nil for a heading.
        let session: LogSessionInfo?
        init(_ type: LogType, _ session: LogSessionInfo?) { self.type = type; self.session = session }
    }
    private weak var owner: StatusWindowController?
    /// Top to bottom: a heading, its sessions, the next heading, and so on.
    private(set) var rows: [Node] = LogType.allCases.map { Node($0, nil) }
    init(owner: StatusWindowController) { self.owner = owner }

    func rebuild(_ lists: [LogType: [LogSessionInfo]]) {
        rows = LogType.allCases.flatMap { t in [Node(t, nil)] + (lists[t] ?? []).map { Node(t, $0) } }
    }
    func item(_ t: LogType, _ index: Int) -> Node? {
        rows.first { $0.type == t && $0.session?.index == index }
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? rows.count : 0
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { rows[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Node)?.session != nil
    }
    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node else { return nil }
        let cell = NSTableCellView()
        let tf: NSTextField
        if let s = n.session {
            tf = NSTextField(labelWithString: SessionLog.label(s, withEndpoint: false))
            cell.toolTip = SessionLog.tooltip(s) { StatusModel.fullTime($0) }
            tf.toolTip = cell.toolTip
        } else {
            // A heading, as the Settings form's small secondary labels.
            tf = NSTextField(labelWithString: n.type.title)
            tf.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            tf.textColor = .secondaryLabelColor
        }
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        cell.textField = tf
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: n.session == nil ? 4 : 14),
            tf.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        owner?.sidebarSelectionChanged()
    }
}
