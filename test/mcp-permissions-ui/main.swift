import AppKit
// MCP permission levels in the app's real AppKit classes:
//   - the first prompt (MCPApprovalPanelController) raised by the real gate: its texts,
//     the Access popup (Read only selected), Allow disabled for a second, Return and
//     Escape meaning Don't Allow, the chosen level stored and applied to the call;
//   - the out-of-level prompt (MCPEscalationPanelController): its texts, Deny as the
//     default, Allow Once and Always Allow disabled for a second, each answer, the
//     cooldown after Deny, the one-prompt-per-client rule, and closing without an answer;
//   - Settings ▸ AI Assistants: each row's Access popup, lowering at once, raising
//     confirmed (Cancel puts the popup back), the Custom… checklist (groups, presets,
//     Save, Cancel, Escape, unknown tool names kept), the gate following a saved level,
//     the context menu, Remove and Remove All.
// Stores live under /tmp/anyway-scratch/mcp-ui. Never reads ConfigStore.shared (the
// pane's reload() is not called), never activates the app: panels are ordered front
// with orderFrontRegardless. Screenshots go to /tmp/anyway-scratch/shot-*.png; the
// suite script copies them to $SHOTS_DIR and deletes them.
var passed = 0, failed = 0
func check(_ c: Bool, _ n: String) { if c { passed += 1; print("PASS: \(n)") } else { failed += 1; print("FAIL: \(n)") } }
func pump(_ s: TimeInterval = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
func texts(_ w: NSWindow) -> [String] { allViews(w.contentView!).compactMap { ($0 as? NSTextField)?.stringValue } }
func shot(_ w: NSWindow, _ name: String) {
    w.displayIfNeeded()
    pump(0.3)
    let path = "/tmp/anyway-scratch/\(name).png"
    try? FileManager.default.removeItem(atPath: path)
    let t = Process()
    t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    t.arguments = ["-x", "-o", "-l\(w.windowNumber)", path]
    t.standardError = FileHandle.nullDevice
    try? t.run(); t.waitUntilExit()
    if FileManager.default.fileExists(atPath: path) { return }
    // No screen-recording permission for this binary: draw the window's own views.
    guard let v = w.contentView?.superview ?? w.contentView,
          let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
    v.cacheDisplay(in: v.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
// A key event can't reach these windows: the harness never activates the app, so none
// of them is ever key. Return and Escape are therefore sent the way AppKit handles them
// in a key window: Return clicks the window's default button cell (the button whose key
// equivalent is Return; AppKit moves the key onto the window when it is shown, so the
// button's own keyEquivalent then reads empty), and Escape is cancelOperation(_:).
/// The button Return clicks.
func returnButton(_ w: NSWindow) -> NSButton? { w.defaultButtonCell?.controlView as? NSButton }
func pressReturn(_ w: NSWindow) -> Bool {
    guard let b = returnButton(w) else { return false }
    b.performClick(nil)
    return true
}
func pressEscape(_ w: NSWindow) { w.cancelOperation(nil) }
func level(_ v: MCPGateVerdict?) -> String {
    switch v {
    case nil: return "none"
    case .allowed?: return "allowed"
    case .declined(let r)?: return "declined(\(r.access.level.rawValue))"
    case .outOfLevel(_, let op, let reason)?: return "outOfLevel(\(op.rawValue), \(reason))"
    case .pending(let p)?: return "pending(\(p))"
    case .cancelled?: return "cancelled"
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()

let root = "/tmp/anyway-scratch/mcp-ui"
try? FileManager.default.removeItem(atPath: root)
mkdir(root, 0o700)
func storeIn(_ name: String) -> MCPPermissionStore {
    let d = root + "/" + name
    mkdir(d, 0o700)
    return MCPPermissionStore(path: d + "/mcp-permissions.json", legacyPath: d + "/approved-hosts.json")
}
func signed(_ team: String, _ id: String, _ path: String, _ name: String) -> MCPHost {
    let req = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"\(team)\""
    return MCPHost(kind: .signed(team: team, identifier: id, requirement: req), key: MCPHost.key(team: team, identifier: id),
                   path: path, name: name, isInterpreter: false)
}
let kiro = signed("94KV3E626L", "dev.kiro.desktop.helper.plugin",
                  "/Applications/Kiro.app/Contents/Frameworks/Kiro Helper (Plugin).app/Contents/MacOS/Kiro Helper (Plugin)", "Kiro")
let claude = signed("Q6L2SF6YDW", "com.anthropic.claudefordesktop", "/Applications/Claude.app/Contents/MacOS/Claude", "Claude")
let cursor = signed("VDXQ22DGB9", "com.todesktop.230313mzl4w4u92", "/Applications/Cursor.app/Contents/MacOS/Cursor", "Cursor")
let nodePath = "/opt/homebrew/Cellar/node/23.1.0/bin/node"
let node = MCPHost(kind: .unsigned, key: MCPHost.key(path: nodePath), path: nodePath, name: "node", isInterpreter: true)

// ── The first prompt ────────────────────────────────────────────────────────
print("== First prompt ==")
let ui = MCPApprovalPanelPrompt(activate: {}, order: { $0.orderFrontRegardless() })
let pstore = storeIn("prompts")
let gateA = MCPHostApprovals(store: pstore, prompt: ui)
var vKiro: MCPGateVerdict?, vClaude: MCPGateVerdict?
gateA.gate(kiro, op: .getStatus) { vKiro = $0 }
gateA.gate(claude, op: .connect) { vClaude = $0 }
pump(0.3)
let fk = ui.firstPrompt(kiro.key), fc = ui.firstPrompt(claude.key)
check(fk != nil && fc != nil && ui.openPanels.count == 2, "the gate raised a first prompt for each new client")
if let fk, let fc {
    let t = texts(fk.panel)
    check(t.contains("“Kiro” wants to use AnywayConnect"), "title names the client")
    check(t.contains("It asked to use get_status (Read)."), "it names the tool and its category")
    check(t.contains("Signed by team 94KV3E626L as dev.kiro.desktop.helper.plugin") && t.contains(kiro.path),
          "the identity line and the path")
    check(t.contains { $0.hasPrefix("AnywayConnect remembers your answer") }, "the remembers-your-answer line")
    check(texts(fc.panel).contains("It asked to use connect (Control)."), "a control tool is named as Control")
    check(fk.levelPopup.itemTitles == ["Read only", "Read and change settings", "Full control"],
          "the Access popup offers the three levels (\(fk.levelPopup.itemTitles))")
    check(fk.levelPopup.titleOfSelectedItem == "Read only" && fk.chosenLevel == .readOnly, "Read only is selected")
    let tips = fk.levelPopup.itemArray.map { $0.toolTip ?? "" }
    check(tips[0].contains("get_status") && !tips[0].contains("add_routing_entries") && !tips[0].contains("connect"),
          "Read only's tooltip lists the read tools (\(tips[0]))")
    check(tips[1].contains("add_routing_entries") && !tips[1].contains("disconnect"), "Read and change settings' tooltip")
    check(tips[2].contains("disconnect"), "Full control's tooltip includes disconnect")
    check(!fk.allowButton.isEnabled, "Allow is disabled when the panel appears")
    check(returnButton(fk.panel) === fk.refuseButton && fk.allowButton.keyEquivalent == "",
          "Return is Don't Allow's key (the default button); Allow has none")
    check(fk.panel.initialFirstResponder === fk.refuseButton, "Don't Allow has the initial focus")
    check(fc.panel.frame.origin.x == fk.panel.frame.origin.x + 24 && fc.panel.frame.maxY < fk.panel.frame.maxY,
          "the second panel is offset right and down from the first")
    fk.allowButton.performClick(nil)
    pump(0.1)
    check(vKiro == nil && ui.openPanels[kiro.key] != nil, "a click on Allow before it is armed does nothing")
    pump(1.0)
    check(fk.allowButton.isEnabled, "Allow is enabled after a second")
    shot(fk.panel, "shot-first-use")
    let handled = pressReturn(fk.panel)
    pump(0.2)
    check(handled && level(vKiro) == "declined(not_allowed)", "Return answers Don't Allow (\(level(vKiro)))")
    check(ui.openPanels[kiro.key] == nil && !fk.panel.isVisible, "and the panel closes")
    pressEscape(fc.panel)
    pump(0.2)
    check(level(vClaude) == "declined(not_allowed)", "Escape answers Don't Allow (\(level(vClaude)))")
}
let afterRefuse = pstore.load().records
check(afterRefuse[kiro.key]?.access == .notAllowed && afterRefuse[claude.key]?.access == .notAllowed,
      "both refusals are stored as Not allowed")

var vNode: MCPGateVerdict?
gateA.gate(node, op: .addRoutingEntries) { vNode = $0 }
pump(0.3)
if let fn = ui.firstPrompt(node.key) {
    let t = texts(fn.panel)
    check(t.contains("“node” runs other programs. Allowing it allows everything it runs, now and later.")
          && t.contains { $0.hasPrefix("Unsigned, identified by path") }, "an unsigned interpreter's prompt says so")
    fn.levelPopup.selectItem(withTitle: "Read and change settings")
    pump(1.1)
    fn.allowButton.performClick(nil)
    pump(0.2)
    check(level(vNode) == "allowed", "Allow with Read and change settings allows a settings tool (\(level(vNode)))")
} else { check(false, "node's first prompt appears") }
check(pstore.load().records[node.key]?.access == .readAndSettings, "and the level is stored")

var vCursor: MCPGateVerdict?
gateA.gate(cursor, op: .connect) { vCursor = $0 }
pump(0.3)
if let fu = ui.firstPrompt(cursor.key) {
    pump(1.1)
    fu.allowButton.performClick(nil)
    pump(0.2)
} else { check(false, "Cursor's first prompt appears") }
check(level(vCursor) == "outOfLevel(connect, levelChosen)", "the default Read only refuses connect as level chosen (\(level(vCursor)))")
check(pstore.load().records[cursor.key]?.access == .readOnly, "Cursor is stored as Read only")

// ── The out-of-level prompt ─────────────────────────────────────────────────
print("== Out-of-level prompt ==")
var vE: MCPGateVerdict?
gateA.gate(cursor, op: .addRoutingEntries) { vE = $0 }
pump(0.3)
let ekey = MCPHostApprovals.escalationKey(cursor.key, .addRoutingEntries)
if let e = ui.escalationPrompt(ekey) {
    let t = texts(e.panel)
    check(t.contains("“Cursor” wants to use add_routing_entries"), "title names the client and the tool")
    check(t.contains("add_routing_entries (Add split-tunnel entries) is a Change settings tool. “Cursor” is set to Read only."),
          "it names the tool's title, category and the current level")
    check(t.contains("Always Allow This Tool changes “Cursor” to Custom: what it may use now, plus add_routing_entries."),
          "the Always Allow explanation")
    check(t.contains("Signed by team VDXQ22DGB9 as com.todesktop.230313mzl4w4u92") && t.contains(cursor.path),
          "the identity line and the path")
    check([e.alwaysButton.title, e.onceButton.title, e.denyButton.title] == ["Always Allow This Tool", "Allow Once", "Deny"],
          "buttons Always Allow This Tool, Allow Once, Deny")
    check(returnButton(e.panel) === e.denyButton && e.onceButton.keyEquivalent == "" && e.alwaysButton.keyEquivalent == "",
          "Return is Deny's key; the allow buttons have none")
    check(e.panel.initialFirstResponder === e.denyButton, "Deny has the initial focus")
    check(!e.onceButton.isEnabled && !e.alwaysButton.isEnabled, "Allow Once and Always Allow are disabled when it appears")
    var vBusy: MCPGateVerdict?
    gateA.gate(cursor, op: .setRoutingMode) { vBusy = $0 }
    check(level(vBusy) == "pending(clientPrompt)" && ui.openPanels.count == 1,
          "another tool for the same client meanwhile is told to wait, with no second prompt (\(level(vBusy)))")
    e.onceButton.performClick(nil)
    e.alwaysButton.performClick(nil)
    pump(0.1)
    check(vE == nil && ui.openPanels[ekey] != nil, "clicks before they are armed do nothing")
    pump(1.0)
    check(e.onceButton.isEnabled && e.alwaysButton.isEnabled, "both are enabled after a second")
    shot(e.panel, "shot-escalation")
    e.onceButton.performClick(nil)
    pump(0.2)
    check(level(vE) == "allowed", "Allow Once allows the waiting call (\(level(vE)))")
    check(gateA.records.first { $0.key == cursor.key }?.access == .readOnly, "and the level is unchanged")
} else { check(false, "the out-of-level prompt appears") }

vE = nil
gateA.gate(cursor, op: .addRoutingEntries) { vE = $0 }
pump(0.3)
if let e = ui.escalationPrompt(ekey) {
    check(true, "the next call asks again after Allow Once")
    let handled = pressReturn(e.panel)
    pump(0.2)
    check(handled && level(vE) == "outOfLevel(add_routing_entries, denied)", "Return answers Deny (\(level(vE)))")
} else { check(false, "the next call asks again after Allow Once") }
vE = nil
gateA.gate(cursor, op: .addRoutingEntries) { vE = $0 }
pump(0.3)
if case .outOfLevel(_, _, .rateLimited(let s))? = vE {
    check(ui.openPanels.isEmpty && s > 0 && s <= 60, "right after Deny the call is refused without a prompt (\(s) s left)")
} else { check(false, "right after Deny the call is rate-limited (\(level(vE)))") }

vE = nil
gateA.gate(cursor, op: .setRoutingMode) { vE = $0 }
pump(0.3)
if let e = ui.escalationPrompt(MCPHostApprovals.escalationKey(cursor.key, .setRoutingMode)) {
    pump(1.1)
    e.alwaysButton.performClick(nil)
    pump(0.2)
} else { check(false, "set_routing_mode's prompt appears") }
let readTools = MCPOp.allCases.filter { $0.category == .read }.map(\.rawValue)
check(level(vE) == "allowed", "Always Allow allows the waiting call")
let saved = pstore.load().records[cursor.key]?.access
check(saved == MCPAccess(level: .custom, tools: readTools + ["set_routing_mode"]),
      "Cursor is stored as Custom: the read tools plus set_routing_mode (\(saved?.tools ?? []))")
vE = nil
gateA.gate(cursor, op: .setRoutingMode) { vE = $0 }
check(level(vE) == "allowed" && ui.openPanels.isEmpty, "the next call is allowed with no prompt")

vE = nil
gateA.gate(node, op: .connect) { vE = $0 }
pump(0.3)
if let e = ui.escalationPrompt(MCPHostApprovals.escalationKey(node.key, .connect)) {
    check(texts(e.panel).contains("connect (Connect to a VPN endpoint) is a Control tool. “node” is set to Read and change settings."),
          "node's prompt names its level")
    pressEscape(e.panel)
    pump(0.2)
    check(level(vE) == "outOfLevel(connect, denied)", "Escape answers Deny (\(level(vE)))")
} else { check(false, "node's out-of-level prompt appears") }

vE = nil
gateA.gate(node, op: .disconnect) { vE = $0 }
pump(0.3)
let dkey = MCPHostApprovals.escalationKey(node.key, .disconnect)
let dPanel = ui.openPanels[dkey]
check(dPanel != nil, "a prompt is up before the setting goes off")
gateA.cancelPending()
pump(0.2)
check(ui.openPanels.isEmpty && dPanel?.isVisible == false && level(vE) == "cancelled",
      "turning the setting off closes it without an answer (\(level(vE)))")
check(pstore.load().records[node.key]?.access == .readAndSettings, "and stores nothing")

// Settings changes or removes the client while its prompt is up.
vE = nil
gateA.gate(node, op: .disconnect) { vE = $0 }
pump(0.3)
if let e = ui.escalationPrompt(dkey) {
    pump(1.1)
    gateA.setAccess(key: node.key, to: .notAllowed)
    pump(0.2)
    check(ui.openPanels.isEmpty && !e.panel.isVisible, "a level change in Settings closes the client's open prompt")
    check(level(vE) == "declined(not_allowed)", "and the waiting call gets the Not allowed error (\(level(vE)))")
    e.onceButton.performClick(nil)
    e.alwaysButton.performClick(nil)
    pump(0.2)
    check(pstore.load().records[node.key]?.access == .notAllowed && level(vE) == "declined(not_allowed)",
          "the closed panel's buttons do nothing: node stays Not allowed")
} else { check(false, "node's prompt appears before the level change") }
vE = nil
gateA.gate(cursor, op: .disconnect) { vE = $0 }
pump(0.3)
let ckey = MCPHostApprovals.escalationKey(cursor.key, .disconnect)
if let e = ui.escalationPrompt(ckey) {
    pump(1.1)
    gateA.remove(key: cursor.key)
    pump(0.2)
    check(ui.openPanels.isEmpty && !e.panel.isVisible, "Remove closes the client's open prompt")
    check(level(vE) == "outOfLevel(disconnect, unanswered)", "and the waiting call is refused as unanswered (\(level(vE)))")
    e.alwaysButton.performClick(nil)
    pump(0.2)
    check(pstore.load().records[cursor.key] == nil, "a click on the closed panel stores nothing")
} else { check(false, "Cursor's prompt appears before Remove") }

var vKiro2: MCPGateVerdict?
gateA.gate(kiro, op: .connect) { vKiro2 = $0 }
pump(0.2)
check(level(vKiro2) == "declined(not_allowed)" && ui.openPanels.isEmpty, "Not allowed never asks again")

// ── Settings ▸ AI Assistants ────────────────────────────────────────────────
print("== Settings ▸ AI Assistants ==")
final class StubPrompt: MCPApprovalPrompting {
    var asked: [String] = []
    var escalations: [(key: String, tool: MCPOp, done: (MCPEscalationAnswer) -> Void)] = []
    var dismissed: [String] = []
    func ask(_ host: MCPHost, tool: MCPOp, completion: @escaping (MCPPromptOutcome) -> Void) { asked.append(host.key) }
    func askEscalation(_ host: MCPHost, tool: MCPOp, current: MCPAccess,
                       completion: @escaping (MCPEscalationAnswer) -> Void) {
        escalations.append((host.key, tool, completion))
    }
    func dismiss(key: String) { dismissed.append(key) }
}
let sstore = storeIn("pane")
let t0 = Date(timeIntervalSince1970: 1_790_000_000)
try! sstore.save([
    MCPApprovalRecord(host: kiro, access: .readOnly, at: t0.addingTimeInterval(400)),
    MCPApprovalRecord(host: claude, access: .fullControl, at: t0.addingTimeInterval(300)),
    MCPApprovalRecord(host: node, access: MCPAccess(level: .custom,
        tools: ["get_status", "get_routing", "add_routing_entries", "future_tool"]), at: t0.addingTimeInterval(200)),
    MCPApprovalRecord(host: cursor, access: .notAllowed, at: t0.addingTimeInterval(100)),
])
let stub = StubPrompt()
let approvals = MCPHostApprovals(store: sstore, prompt: stub)
check(approvals.records.count == 4, "four clients loaded from the scratch store")
let pane = AIAssistantsPane()
pane.approvalsProvider = { approvals }
pane.mcpStatusProvider = { .listening }
pane.mcpHelperPath = { "/Applications/AnywayConnect.app/Contents/MacOS/anyway-mcp" }
var confirmCalls = 0
var confirmAnswer = false
var confirmAsked: MCPAccess?
pane.confirmChange = { _, access, _, done in confirmCalls += 1; confirmAsked = access; done(confirmAnswer) }
let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
win.title = "AI Assistants"
win.isReleasedWhenClosed = false
win.contentViewController = pane
pane.loadViewIfNeeded()
pane.mcpCheck.state = .on
pane.refreshMCPHint()
pane.reloadList()
win.center()
win.orderFrontRegardless()
pump(0.5)
func row(_ host: MCPHost) -> Int { pane.shown.firstIndex { $0.key == host.key } ?? -1 }
func popup(_ host: MCPHost) -> NSPopUpButton? { pane.accessPopup(row: row(host)) }
func stored(_ host: MCPHost) -> MCPAccess? { sstore.load().records[host.key]?.access }
/// Chooses an item in a row's popup as a click would: select it and send its action.
func choose(_ host: MCPHost, _ title: String) {
    guard let p = popup(host) else { check(false, "\(host.name) has a popup"); return }
    p.selectItem(withTitle: title)
    _ = p.sendAction(p.action, to: p.target)
    pump(0.2)
}
let names = [kiro, claude, node, cursor].map { popup($0)?.titleOfSelectedItem ?? "?" }
check(names == ["Read only", "Full control", "Custom", "Not allowed"], "each row's popup shows its level (\(names))")
let items = popup(kiro)?.itemArray.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
check(items == ["Not allowed", "Read only", "Read and change settings", "Full control", "-", "Custom…"],
      "the popup's items (\(items))")
check(popup(node)?.itemArray.last?.title == "Custom", "a Custom row's last item reads Custom")
check(popup(kiro)?.toolTip?.contains("get_status") == true && popup(kiro)?.toolTip?.contains("connect") == false,
      "the popup's tooltip lists what the app may use")
let widths = pane.tableView.tableColumns.map { Int($0.width) }
check(widths.count == 3 && widths[0] >= 120 && widths[1] == 180 && widths[2] == 64,
      "columns App (at least 120) / Access 180 / Date 64 pt (\(widths))")
if let p = popup(claude) {
    p.selectItem(withTitle: "Read and change settings")
    let need = p.intrinsicContentSize.width
    check(need <= p.frame.width, "the longest level fits the popup (\(Int(need)) <= \(Int(p.frame.width)) pt)")
    p.selectItem(withTitle: "Full control")
}
let dateCell = pane.tableView.view(atColumn: 2, row: row(kiro), makeIfNecessary: true)
let dateField = dateCell.flatMap { allViews($0).compactMap { $0 as? NSTextField }.first }
check(dateField?.stringValue == AIAssistantsPane.dateFormatter.string(from: t0.addingTimeInterval(400))
      && dateField?.stringValue.contains(":") == false && (dateField?.toolTip?.count ?? 0) > 0
      && dateField?.toolTip != dateField?.stringValue,
      "Date shows the day (\(dateField?.stringValue ?? "")); the tooltip has the time (\(dateField?.toolTip ?? ""))")
if let f = dateField {
    check(f.intrinsicContentSize.width <= f.frame.width + 0.5,
          "the date is not truncated (\(Int(f.intrinsicContentSize.width)) <= \(Int(f.frame.width)) pt)")
}
check(!allViews(pane.view).contains { ($0 as? NSButton).map { ["Allow", "Don't Allow"].contains($0.title) } ?? false },
      "no Allow / Don't Allow button under the list")
check(pane.focusChain.count == 6 && pane.focusChain.contains { $0 === pane.removeButton }
      && pane.focusChain.contains { $0 === pane.removeAllButton }, "focus chain: switch, ?, Show Config, list, Remove, Remove All")
check(AIAssistantsPane.mcpExplanation.contains("Read and change settings") && AIAssistantsPane.mcpExplanation.contains("Custom…"),
      "the (?) text describes the levels")
shot(win, "shot-pane-levels")

// Lowering applies at once.
choose(claude, "Read only")
check(confirmCalls == 0 && approvals.records.first { $0.key == claude.key }?.access == .readOnly,
      "lowering Full control to Read only applies with no confirmation")
check(stored(claude) == .readOnly, "and is saved")
check(MCPApprovalStore(path: root + "/pane/approved-hosts.json").load().records[claude.key] == nil,
      "and the v1 mirror no longer lists it as allowed")
check(popup(claude)?.titleOfSelectedItem == "Read only", "the popup shows Read only")

// Raising asks; Cancel puts the popup back.
confirmAnswer = false
choose(kiro, "Full control")
check(confirmCalls == 1 && confirmAsked == .fullControl, "raising Read only to Full control asks first")
check(stored(kiro) == .readOnly && popup(kiro)?.titleOfSelectedItem == "Read only",
      "Cancel leaves the store unchanged and the popup back on Read only")

// The real confirmation sheet.
pane.confirmChange = { r, access, w, done in confirmCalls += 1; AIAssistantsPane.askToChange(r, access, w, done) }
choose(kiro, "Read and change settings")
pump(0.5)
if let sheet = win.attachedSheet {
    let t = texts(sheet)
    check(t.contains("Change “Kiro” to Read and change settings?"), "the sheet names the app and the level")
    check(t.contains { $0.contains("94KV3E626L · dev.kiro.desktop.helper.plugin") && $0.contains(kiro.path)
        && $0.contains("Only this signature is allowed") && $0.contains("change the routing lists") },
          "the sheet shows what it may do, the recorded identity and the path")
    let buttons = allViews(sheet.contentView!).compactMap { $0 as? NSButton }
    let cancel = buttons.first { $0.title == "Cancel" }, change = buttons.first { $0.title == "Change" }
    check(cancel?.keyEquivalent == "\r" && change?.keyEquivalent == "", "Return means Cancel; Change has no key")
    cancel?.performClick(nil)
    pump(0.5)
} else { check(false, "raising shows the confirmation sheet") }
check(win.attachedSheet == nil && stored(kiro) == .readOnly && popup(kiro)?.titleOfSelectedItem == "Read only",
      "the sheet's Cancel changes nothing")

// Confirmed.
pane.confirmChange = { _, access, _, done in confirmCalls += 1; confirmAsked = access; done(confirmAnswer) }
confirmAnswer = true
choose(kiro, "Full control")
check(stored(kiro) == .fullControl && popup(kiro)?.titleOfSelectedItem == "Full control", "a confirmed raise applies and is saved")
var g: MCPGateVerdict?
approvals.gate(kiro, op: .connect) { g = $0 }
check(level(g) == "allowed" && stub.escalations.isEmpty, "the next gate allows connect with no prompt")

// The confirmation applies only to the record it showed.
var pendingDone: ((Bool) -> Void)?
pane.confirmChange = { _, _, _, done in pendingDone = done }
choose(cursor, "Full control")
approvals.setAccess(key: cursor.key, to: .readOnly)
pendingDone?(true)
pump(0.2)
check(stored(cursor) == .readOnly, "a record changed while the confirmation was up is left as it is now")
pane.confirmChange = { _, access, _, done in confirmCalls += 1; confirmAsked = access; done(confirmAnswer) }

// Custom… from a level.
choose(kiro, "Custom…")
pump(0.4)
if let s = pane.customSheet {
    check(win.attachedSheet === s.window, "Custom… opens the checklist as a sheet")
    check(texts(s.window).contains("Tools “Kiro” may use"), "its title names the app")
    check(s.groupLabels.map(\.stringValue) == ["Read", "Change settings", "Control"], "groups Read / Change settings / Control")
    check(MCPOp.allCases.allSatisfy { s.checkbox(for: $0)?.title == $0.title && s.checkbox(for: $0)?.toolTip == $0.rawValue },
          "one checkbox per tool, titled by the tool's title, the name in its tooltip")
    check(MCPOp.allCases.allSatisfy { op in
        let group = s.checkbox(for: op)?.superview as? NSStackView
        return (group?.arrangedSubviews.first as? NSTextField)?.stringValue == op.category.displayName },
          "each checkbox sits under its category")
    check(MCPOp.allCases.allSatisfy { s.checkbox(for: $0)?.state == .on }, "Full control starts with every box checked")
    check(returnButton(s.window) === s.cancelButton && s.saveButton.keyEquivalent == "", "Return means Cancel; Save has no key")
    for op in [MCPOp.connect, .disconnect, .setLocalVPNProxy] { s.checkbox(for: op)?.state = .off }
    s.save()
    pump(0.4)
} else { check(false, "Custom… opens the checklist") }
let kiroTools = MCPOp.allCases.filter { ![.connect, .disconnect, .setLocalVPNProxy].contains($0) }.map(\.rawValue)
check(pane.customSheet == nil && win.attachedSheet == nil, "Save closes the sheet")
check(stored(kiro) == MCPAccess(level: .custom, tools: kiroTools), "Save stores Custom with the checked tools")
check(popup(kiro)?.titleOfSelectedItem == "Custom", "the popup shows Custom")
g = nil
approvals.gate(kiro, op: .setRoutingMode) { g = $0 }
check(level(g) == "allowed", "the gate allows a checked tool")
g = nil
approvals.gate(kiro, op: .connect) { g = $0 }
pump(0.3)
check(stub.escalations.map(\.tool) == [.connect], "an unchecked tool raises the out-of-level prompt")
stub.escalations.first?.done(.deny)
pump(0.1)
check(level(g) == "outOfLevel(connect, denied)", "and Deny refuses it (\(level(g)))")

// Not allowed from the popup while an out-of-level prompt is up.
g = nil
approvals.gate(kiro, op: .disconnect) { g = $0 }
pump(0.3)
check(stub.escalations.last?.tool == .disconnect && g == nil, "disconnect raises a prompt and waits")
choose(kiro, "Not allowed")
check(stub.dismissed == [MCPHostApprovals.escalationKey(kiro.key, .disconnect)],
      "choosing Not allowed in the popup closes that prompt")
check(level(g) == "declined(not_allowed)", "and the waiting call gets the Not allowed error (\(level(g)))")
stub.escalations.last?.done(.always)
pump(0.1)
check(stored(kiro) == .notAllowed && popup(kiro)?.titleOfSelectedItem == "Not allowed",
      "a late Always Allow leaves the app Not allowed")

// Cancel and Escape.
let callsBefore = confirmCalls
choose(claude, "Custom…")
pump(0.4)
if let s = pane.customSheet {
    check(s.checkbox(for: .getStatus)?.state == .on && s.checkbox(for: .connect)?.state == .off,
          "a Read only client starts with the read tools checked")
    s.checkbox(for: .connect)?.state = .on
    s.cancel()
    pump(0.4)
} else { check(false, "Custom… opens for Claude") }
check(stored(claude) == .readOnly && popup(claude)?.titleOfSelectedItem == "Read only" && confirmCalls == callsBefore,
      "Cancel changes nothing and puts the popup back")
choose(claude, "Custom…")
pump(0.4)
if let s = pane.customSheet {
    pressEscape(s.window)
    pump(0.4)
}
check(pane.customSheet == nil && win.attachedSheet == nil && stored(claude) == .readOnly, "Escape cancels the checklist")

// Custom… on a Custom client reopens it with its tools; unknown names are kept.
choose(node, "Custom")
pump(0.4)
if let s = pane.customSheet {
    let on = MCPOp.allCases.filter { s.checkbox(for: $0)?.state == .on }.map(\.rawValue)
    check(on == ["get_status", "get_routing", "add_routing_entries"], "a Custom client's boxes start from its tools (\(on))")
    s.checkbox(for: .connect)?.state = .on
    shot(s.window, "shot-pane-custom")
    s.save()
    pump(0.4)
} else { check(false, "Custom on a Custom client reopens the checklist") }
check(stored(node)?.tools == ["add_routing_entries", "connect", "future_tool", "get_routing", "get_status"],
      "Save keeps the tool name this build doesn't know (\(stored(node)?.tools ?? []))")

// The context menu.
let menu = NSMenu()
pane.fillRowMenu(menu, row: row(node))
let menuTitles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
check(menuTitles == ["Not allowed", "Read only", "Read and change settings", "Full control", "Custom…", "-", "Remove"],
      "the row menu: the five levels, then Remove (\(menuTitles))")
check(menu.items.filter { $0.state == .on }.map(\.title) == ["Custom…"], "the current level is checked")
let callsMenu = confirmCalls
menu.performActionForItem(at: 0)
pump(0.2)
check(stored(node) == .notAllowed && confirmCalls == callsMenu, "Not allowed from the menu applies at once")
pane.fillRowMenu(menu, row: row(node))
check(menu.items.filter { $0.state == .on }.map(\.title) == ["Not allowed"], "and is then the checked item")
confirmAnswer = false
menu.performActionForItem(at: 1)
pump(0.2)
check(confirmCalls == callsMenu + 1 && confirmAsked == .readOnly && stored(node) == .notAllowed,
      "a wider level from the menu asks first")
pane.fillRowMenu(menu, row: row(node))
menu.performActionForItem(at: menu.items.count - 1)
pump(0.2)
check(approvals.records.first { $0.key == node.key } == nil && stored(node) == nil, "Remove from the menu forgets the app")
pane.fillRowMenu(menu, row: -1)
check(menu.items.isEmpty, "no row, no menu")

// Unsigned build: nothing can be changed.
pane.mcpStatusProvider = { .unsigned }
pane.refreshMCPHint()
pane.reloadList()
pump(0.2)
check(popup(kiro)?.isEnabled == false && !pane.removeAllButton.isEnabled, "an unsigned build disables the popups and Remove All")
pane.fillRowMenu(menu, row: row(kiro))
check(menu.items.isEmpty, "and has no row menu")
pane.mcpStatusProvider = { .listening }
pane.refreshMCPHint()
pane.reloadList()
pump(0.2)
check(popup(kiro)?.isEnabled == true, "a signed build enables them again")

// Remove and Remove All.
pane.tableView.selectRowIndexes(IndexSet(integer: row(kiro)), byExtendingSelection: false)
pump(0.1)
check(pane.removeButton.isEnabled, "a selection enables Remove")
pane.removeButton.performClick(nil)
pump(0.2)
check(stored(kiro) == nil && approvals.records.count == 2, "Remove forgets the selected app")
pane.removeAllButton.performClick(nil)
pump(0.2)
check(approvals.records.isEmpty && sstore.load().records.isEmpty && !pane.emptyLabel.isHidden,
      "Remove All forgets every app and shows the empty label")
win.orderOut(nil)

try? FileManager.default.removeItem(atPath: root)
print("== RESULT: \(passed) passed, \(failed) failed ==")
exit(Int32(min(failed, 125)))
