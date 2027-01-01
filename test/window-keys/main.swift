import AppKit
// The app's window keys and menu rows, against the real AppKit classes:
//   - ⌘W closes the Status window and the Settings window, through the hidden main
//     menu's File ▸ Close (AppDelegate.hiddenMainMenu), as a key press would;
//   - the menu's Status… shortcut (AppDelegate.statusKey) and that no other menu item
//     uses the same key;
//   - the public IP rows: one row, two with split routing, retitled in place
//     (AppDelegate.retitlePublicIPRows), the globe on the first row only, and the
//     labelled Gateway row's server-rack symbol;
//   - General's Privileged helper detail line, collapsed when there is none, with the
//     window refitted when it appears and disappears;
//   - Reconnect: the menu's Disconnect and Reconnect rows (⇧⌘D), the Status window's
//     Overview button, the plan (the session's endpoint and profile, refused while
//     busy), the disconnect-then-connect order, and AppDelegate.switchTo driving a
//     stubbed SessionRunner through to startConnect with the session's profile, which
//     is also the profile the Routing tab reads as connecting.
//   - Profiles ▸ Proxy (ProxyTab.swift): the help texts, the rule table (Pattern,
//     Action, the invalid icon) with Default pinned under it, + − ↑ ↓ and their states,
//     drag to reorder, typing a valid, invalid or blank pattern, clearing a saved rule
//     (removed, no longer matched), the port check, Show Config… opening the
//     examples sheet (the proxy address with Copy, each
//     tool's snippet for the port and destination, Copy and Copied, Escape and Done
//     closing it, the remembered tool in a private defaults suite, apart from MCP's
//     key, and the code area shared with the MCP Show Config sheet); then a detached Profiles pane from literal JSON: the Gateway,
//     Routing and Proxy tabs, no proxy row on Routing, a migrated Include profile's
//     rules, edits reaching the working copy, Default in view at the pane's default
//     height with ten rules and five shown in full, clearing a saved Routing entry, and the Proxy tab
//     following the Exclude/Include radios.
// Never reads ConfigStore.shared, VPNRunner.shared or the machine's session: the
// Status window's seams are set before it refreshes, and the Settings window is shown
// on its General pane without reloadFromConfig() (which reads the live config) — the
// pane's helper poll is never started.
// Unloaded, the panes refuse to write: closing the window ends a field's editing,
// which calls the General pane's apply().
var passed = 0, failed = 0
func check(_ c: Bool, _ n: String) { if c { passed += 1; print("PASS: \(n)") } else { failed += 1; print("FAIL: \(n)") } }
func pump(_ s: TimeInterval = 0.3) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
func eq2<T: Equatable>(_ a: T, _ b: T, _ n: String) { check(a == b, a == b ? n : "\(n) (got \(a), want \(b))") }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()
app.mainMenu = AppDelegate.hiddenMainMenu()

print("== The hidden main menu ==")
func items(_ m: NSMenu) -> [NSMenuItem] { m.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }
let closeItems = items(app.mainMenu!).filter { $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == .command }
check(closeItems.count == 1, "one ⌘W item in the main menu (\(closeItems.count))")
let closeItem = closeItems.first
check(closeItem?.action == #selector(NSWindow.performClose(_:)) && closeItem?.target == nil,
      "⌘W sends performClose(_:) to the key window (nil target)")
check(closeItem?.title == "Close" && app.mainMenu?.items.dropFirst().first?.submenu?.title == "File",
      "it is File ▸ Close, the item after the app menu")
check(items(app.mainMenu!).contains { $0.keyEquivalent == "c" && $0.action == #selector(NSText.copy(_:)) },
      "Edit ▸ Copy is still there")

/// ⌘W as the user presses it: a key-down event through NSApp.sendEvent, which offers
/// it to the key window and then to the main menu's key equivalents. When this
/// process can't hold the key window (not active, and it must not activate itself),
/// the menu item's action is sent to the window instead, which is what the nil
/// target resolves to for the key window.
func pressCommandW(_ w: NSWindow) -> String {
    w.makeKeyAndOrderFront(nil)
    pump(0.2)
    if app.keyWindow === w,
       let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                windowNumber: w.windowNumber, context: nil, characters: "w",
                                charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13) {
        app.sendEvent(e)
        pump(0.2)
        return "key event"
    }
    if let item = closeItem, let action = item.action {
        check(w.validateUserInterfaceItem(item), "\(w.title): the window enables File ▸ Close")
        app.sendAction(action, to: w, from: item)
    }
    pump(0.2)
    return "menu item action"
}

print("== ⌘W closes the Status window ==")
let swc = StatusWindowController()
swc.snapshot = { .disconnected }
swc.connectionLogURL = { URL(fileURLWithPath: "/tmp/anyway-scratch/no-such-log") }; swc.helperLogURL = URL(fileURLWithPath: "/tmp/anyway-scratch/no-such-helper-log")
swc.requestInputs = {}
let sw = swc.window!
sw.orderFrontRegardless()
swc.refresh()
pump(0.3)
check(sw.isVisible && swc.isPolling, "Status window shown, refreshing")
check(sw.styleMask.contains(.closable), "Status window has a close button (performClose needs one)")
let how1 = pressCommandW(sw)
check(!sw.isVisible, "⌘W closed the Status window (\(how1))")
check(!swc.isPolling, "and its 2 s refresh stopped (windowWillClose ran)")
// Escape still closes it.
sw.orderFrontRegardless()
swc.refresh()
pump(0.2)
sw.cancelOperation(nil)
pump(0.2)
check(!sw.isVisible, "Escape still closes the Status window")

print("== ⌘W closes the Settings window ==")
// Opens on General: the Profiles pane reads the live config when it loads. The key is
// the window's "last pane" default, in this scratch binary's own defaults domain.
UserDefaults.standard.set("General", forKey: "SettingsLastPaneIdentifier")
let setc = SettingsWindowController()
let setw = setc.window!
setw.orderFrontRegardless()
pump(0.6)
check(setw.isVisible && setw.styleMask.contains(.closable), "Settings window shown, closable")
check(setw.title == "General", "on the General pane (\(setw.title))")
print("== General: the Privileged helper detail line collapses ==")
let gp = setc.general
func contentHeight() -> CGFloat { setw.contentView!.frame.height }
func detailFits() -> Bool {
    // The line, when shown, lies inside the window's content, so nothing is clipped.
    let f = gp.helperVersionHint.convert(gp.helperVersionHint.bounds, to: nil)
    return f.minY >= 0 && f.maxY <= contentHeight()
}
gp.applyDaemonRows(status: .enabled, compat: .current(version: 4), filesStale: false, required: 4, overridden: false)
pump(0.4)
let h0 = contentHeight()
check(gp.helperDetailRow?.isHidden == true && gp.helperVersionHint.stringValue.isEmpty,
      "helper current: no detail line, its row collapsed")
check(abs(gp.paneContentSize().height - h0) < 1, "helper current: the window fits the pane (\(h0))")
gp.applyDaemonRows(status: .enabled, compat: .outdated(version: 3, expected: 4), filesStale: false, required: 4, overridden: false)
pump(0.6)
let h1 = contentHeight()
check(gp.helperDetailRow?.isHidden == false && gp.helperVersionHint.textColor == .systemOrange
      && gp.helperVersionHint.stringValue.hasPrefix("Protocol: required v4"),
      "update required: the orange detail line appears (\(gp.helperVersionHint.stringValue))")
check(h1 - h0 > 8 && h1 - h0 < 30, "update required: the window grows by the line (\(h0) → \(h1))")
check(detailFits(), "update required: the line is inside the window")
gp.applyDaemonRows(status: .enabled, compat: .current(version: 4), filesStale: true, required: 4, overridden: false)
pump(0.4)
check(gp.helperDetailRow?.isHidden == false && abs(contentHeight() - h1) < 1,
      "support files changed: the line stays, the window doesn't move (\(contentHeight()))")
gp.applyDaemonRows(status: .enabled, compat: .current(version: 4), filesStale: false, required: 4, overridden: false)
pump(0.6)
check(gp.helperDetailRow?.isHidden == true && abs(contentHeight() - h0) < 1,
      "current again: the row collapses and the window shrinks back (\(contentHeight()))")
let how2 = pressCommandW(setw)
check(!setw.isVisible, "⌘W closed the Settings window (\(how2))")

print("== The menu's Status… shortcut ==")
check(AppDelegate.statusKey == "i", "Status… is ⌘I")
// Every key equivalent the status menu assigns, from AppDelegate.swift itself: the
// `item(title, selector, key, image)` calls. A static key there is a literal or
// Self.statusKey.
let here = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppDelegate.swift")
let source = (try? String(contentsOf: here, encoding: .utf8)) ?? ""
check(!source.isEmpty, "read AppDelegate.swift")
let pattern = try! NSRegularExpression(pattern: #"item\("([^"]+)", #selector\(((?:[^()]|\([^()]*\))*)\), (Self\.statusKey|"([^"]*)")"#)
// Disconnect and Reconnect are built by AppDelegate.connectionItems, read from the
// real items below; keys here are the key plus "⇧" when Shift is part of it.
var keys: [String: Set<String>] = [:]
var actions: [String: Set<String>] = [:]
func group(_ m: NSTextCheckingResult, _ i: Int) -> String? {
    m.range(at: i).location == NSNotFound ? nil : String(source[Range(m.range(at: i), in: source)!])
}
for m in pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
    let key = group(m, 4) ?? AppDelegate.statusKey
    guard !key.isEmpty, let title = group(m, 1), let action = group(m, 2) else { continue }
    keys[key, default: []].insert(title)
    actions[key, default: []].insert(action)
}
check(keys[AppDelegate.statusKey] == ["Status…"], "only Status… uses ⌘\(AppDelegate.statusKey.uppercased()) (\(keys[AppDelegate.statusKey] ?? []))")
// "Settings…" and the no-endpoints "Set up in Settings…" share ⌘, on purpose: one
// action, two titles, never in the same menu.
check(actions.values.allSatisfy { $0.count == 1 }, "no key runs two different actions (\(actions))")
let connItems = AppDelegate.connectionItems(busy: false, reconnect: .reconnect(key: "c", profileID: "p2"), target: nil)
for i in connItems {
    let k = (i.keyEquivalentModifierMask.contains(.shift) ? "⇧" : "") + i.keyEquivalent
    keys[k, default: []].insert(i.title)
    actions[k, default: []].insert(NSStringFromSelector(i.action!))
}
check(keys["r"] == ["Refresh status"] && keys[","] != nil && keys["q"] == ["Quit AnywayConnect"] && keys["d"] == ["Disconnect"],
      "the existing shortcuts are unchanged (⌘R, ⌘, ⌘Q, ⌘D)")
check(keys["⇧d"] == ["Reconnect"], "only Reconnect uses ⇧⌘D (\(keys["⇧d"] ?? []))")
check(actions.values.allSatisfy { $0.count == 1 }, "with Reconnect, still no key runs two actions")
let statusCalls = source.components(separatedBy: "item(\"Status…\"").count - 1
let statusWithKey = source.components(separatedBy: "item(\"Status…\", #selector(openStatus as () -> Void), Self.statusKey").count - 1
check(statusCalls == 2 && statusWithKey == 2, "both menus' Status… carry the shortcut (\(statusWithKey) of \(statusCalls))")

print("== The public IP rows ==")
let menu = NSMenu()
menu.addItem(withTitle: "Connected: Tokyo", action: nil, keyEquivalent: "")
let first = NSMenuItem(title: "Public IP: checking…", action: nil, keyEquivalent: "")
first.tag = AppDelegate.publicIPTag
menu.addItem(first)
menu.addItem(.separator())
menu.addItem(withTitle: "Disconnect", action: nil, keyEquivalent: "d")
func titles() -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }
let jp = PublicIPInfo(ip: "219.104.140.147", country: "JP")
let sg = PublicIPInfo(ip: "54.254.1.2", country: "SG")
var next = PublicIPReading(system: jp)
let mon = PublicIPMonitor(isEnabled: { true }, fetcher: { $0(next) })
func land(_ r: PublicIPReading) {
    next = r
    mon.refreshRequested()
    pump(0.05)
    AppDelegate.retitlePublicIPRows(in: menu, mon.menuRows, image: AppDelegate.publicIPImage)
}
land(PublicIPReading(system: jp))
check(titles() == ["Connected: Tokyo", "Public IP: 219.104.140.147 (JP)", "-", "Disconnect"], "one address: one row (\(titles()))")
land(PublicIPReading(system: jp, direct: .known(jp), vpn: .known(sg)))
check(titles() == ["Connected: Tokyo", "Direct IP: 219.104.140.147 (JP)", "VPN IP: 54.254.1.2 (SG)", "-", "Disconnect"],
      "split routing: two rows, direct then VPN, in place (\(titles()))")
check(menu.item(withTag: AppDelegate.publicIPTag + 1)?.isEnabled == false
      && menu.item(withTag: AppDelegate.publicIPTag + 1)?.toolTip == "What destinations through the VPN see.",
      "the VPN row is informational, with its tooltip")
check(menu.item(withTag: AppDelegate.publicIPTag + 1)?.image.map { $0 !== AppDelegate.blankMark } == true,
      "the VPN row carries its own icon")
land(PublicIPReading(system: jp, direct: .known(jp), vpn: .notMeasured))
check(titles()[2] == "VPN IP: not checked" && menu.items.count == 5, "a side not checked: retitled, still two rows")
land(PublicIPReading(system: sg))
check(titles() == ["Connected: Tokyo", "Public IP: 54.254.1.2 (SG)", "-", "Disconnect"],
      "full tunnel again: the second row removed (\(titles()))")
print("== The public IP and Gateway row icons ==")
let globe = AppDelegate.publicIPImage(0)
check(globe != nil && globe !== AppDelegate.blankMark && globe?.isTemplate == true, "the first public IP row carries the globe")
let shield = AppDelegate.publicIPImage(1)
check(shield != nil && shield !== AppDelegate.blankMark && shield?.isTemplate == true && shield !== globe,
      "the VPN public IP row carries the shield, not the globe")
func inkPixels(_ img: NSImage) -> Int {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return -1 }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(x: 0, y: 0, width: 32, height: 32))
    NSGraphicsContext.restoreGraphicsState()
    var n = 0
    for x in 0..<32 { for y in 0..<32 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.01 { n += 1 } }
    return n
}
check(inkPixels(AppDelegate.blankMark) == 0 && AppDelegate.blankMark.size == NSSize(width: 16, height: 16),
      "the empty column is a transparent 16 pt image, as every unmarked row uses")
check(inkPixels(globe!) > 0, "the globe draws")
check(AppDelegate.gatewayTitle("sin-orca.amazon.com") == "Gateway: sin-orca.amazon.com", "the gateway row is labelled")
check(AppDelegate.gatewaySymbol == "externaldrive.connected.to.line.below"
      && AppDelegate.symbol(AppDelegate.gatewaySymbol) != nil,
      "the gateway row uses a server on a network line, which exists on this OS")
check(source.contains("addDisabled(menu, Self.gatewayTitle(host), sym(Self.gatewaySymbol))")
      && !source.contains("addDisabled(menu, host, sym(\"network\"))"),
      "the menu builds the gateway row from them, not the bare host with the network symbol")
let bare = NSMenu()
bare.addItem(withTitle: "Disconnected", action: nil, keyEquivalent: "")
AppDelegate.retitlePublicIPRows(in: bare, mon.menuRows) { _ in nil }
check(bare.items.count == 1, "a menu without the row (setting off) is left alone")

print("== Reconnect: the menu rows ==")
check(AppDelegate.reconnectKey == "d" && AppDelegate.reconnectModifiers == [.command, .shift], "Reconnect is ⇧⌘D")
func row(_ items: [NSMenuItem], _ t: String) -> NSMenuItem? { items.first { $0.title == t } }
let idle = AppDelegate.connectionItems(busy: false, reconnect: .reconnect(key: "c", profileID: "p2"), target: nil)
check(idle.map { $0.title } == ["Disconnect", "Reconnect"], "Reconnect sits right under Disconnect (\(idle.map { $0.title }))")
check(row(idle, "Disconnect")?.keyEquivalent == "d" && row(idle, "Disconnect")?.keyEquivalentModifierMask == .command,
      "Disconnect keeps ⌘D")
check(row(idle, "Reconnect")?.keyEquivalent == "d" && row(idle, "Reconnect")?.keyEquivalentModifierMask == [.command, .shift],
      "Reconnect's item carries ⇧⌘D")
check(row(idle, "Reconnect")?.action == #selector(AppDelegate.reconnectMenu) && row(idle, "Reconnect")?.image != nil,
      "Reconnect runs reconnectMenu, with its symbol")
check(idle.allSatisfy { $0.isEnabled }, "connected and idle: both enabled")
let busyItems = AppDelegate.connectionItems(busy: true, reconnect: .refused(.busy), target: nil)
check(busyItems.allSatisfy { !$0.isEnabled }, "busy: Disconnect and Reconnect greyed out")
let gone = AppDelegate.connectionItems(busy: false, reconnect: .refused(.endpointGone), target: nil)
check(row(gone, "Disconnect")?.isEnabled == true && row(gone, "Reconnect")?.isEnabled == false
      && row(gone, "Reconnect")?.toolTip == Reconnect.endpointGoneText,
      "endpoint gone: Reconnect greyed out and says why")
check(source.contains("if case .connected = state {\n            for i in Self.connectionItems("),
      "the rows are added only while connected (Connect to shows otherwise)")
print("== Reconnect: the plan ==")
let profilesJSON = """
[{"id":"p1","name":"Office","endpoints":[{"key":"a","host":"vpn.example.com","label":"Tokyo"}]},
 {"id":"p2","name":"Corp","endpoints":[{"key":"c","host":"gw.corp.example","label":"Main"},
                                       {"key":"a","host":"vpn.example.com","label":"Tokyo (Corp)"}]}]
"""
let profiles = try! JSONDecoder().decode([Profile].self, from: Data(profilesJSON.utf8))
let up = VPNState.connected(key: "c", host: "gw.corp.example")
func plan(_ st: VPNState, busy: Bool = false, record: String?, active: String = "p1", _ ps: [Profile] = profiles) -> Reconnect.Plan {
    Reconnect.plan(state: st, busy: busy, recordProfileID: record, profiles: ps, activeProfileID: active)
}
check(plan(.disconnected, record: nil) == .refused(.notConnected), "disconnected: nothing to reconnect")
check(plan(.connecting, record: nil) == .refused(.notConnected), "connecting: nothing to reconnect")
check(plan(up, busy: true, record: "p2") == .refused(.busy), "busy: refused, as a connect is")
check(plan(up, record: "p2", active: "p1") == .reconnect(key: "c", profileID: "p2"),
      "the session's endpoint in the session's profile, though another profile is active")
check(plan(.connected(key: "a", host: "vpn.example.com"), record: "p2", active: "p1") == .reconnect(key: "a", profileID: "p2"),
      "an endpoint key in two profiles: the session's profile, not the active one")
check(plan(.connected(key: "a", host: "vpn.example.com"), record: nil, active: "p2") == .reconnect(key: "a", profileID: "p2"),
      "no live record: the active profile holding the endpoint")
check(plan(up, record: nil, active: "p1") == .reconnect(key: "c", profileID: "p2"),
      "no live record, the active profile lacks it: the profile that holds it")
check(plan(up, record: "p1") == .refused(.endpointGone), "the session's profile no longer holds the endpoint: refused")
check(plan(up, record: "p2", [profiles[0]]) == .refused(.endpointGone), "the session's profile is gone: refused")
print("== Reconnect: disconnect, then connect ==")
final class StubRunner: SessionRunner {
    var events: [String] = []
    var pendingDisconnect: (() -> Void)?
    func disconnect(completion: @escaping () -> Void) { events.append("disconnect"); pendingDisconnect = completion }
    func connect(profile: Profile, endpointKey key: String, force: Bool,
                 completion: @escaping (VPNRunner.ConnectResult) -> Void) {
        events.append("connect \(key) \(profile.id) force=\(force)")
    }
}
let stub = StubRunner()
var pendingSettle: (() -> Void)?
Reconnect.disconnectThenConnect(runner: stub, settle: 1.5, after: { delay, block in
    stub.events.append("settle \(delay)"); pendingSettle = block
}) { stub.connect(profile: profiles[1], endpointKey: "c", force: true) { _ in } }
check(stub.events == ["disconnect"], "the disconnect starts first, nothing else yet (\(stub.events))")
stub.pendingDisconnect?()
check(stub.events == ["disconnect", "settle 1.5"], "once it completes, the settle pause, still no connect (\(stub.events))")
pendingSettle?()
check(stub.events == ["disconnect", "settle 1.5", "connect c p2 force=true"],
      "then one connect to the same endpoint and profile (\(stub.events))")
print("== Reconnect: refused while busy or disconnected, through AppDelegate ==")
// Refusals are decided on the state alone, so this never reads the config.
let del = AppDelegate()
let delRunner = StubRunner()
del.runner = delRunner
del.state = up
del.busy = true
check(del.requestReconnect() == .refused(.busy) && delRunner.events.isEmpty, "busy: refused, the runner untouched")
del.busy = false
del.state = .disconnected
check(del.requestReconnect() == .refused(.notConnected) && delRunner.events.isEmpty,
      "disconnected: refused, the runner untouched")
print("== Reconnect: switchTo drives the stubbed runner, through AppDelegate ==")
// The real switchTo → disconnect → settle → startConnect path. No status item (the
// menu rebuild is skipped), a public IP monitor that never looks up, and the connect's
// completion is never called (it would refresh from the machine's session).
final class SwitchRunner: SessionRunner {
    weak var del: AppDelegate?
    var events: [String] = []
    var pendingDisconnect: (() -> Void)?
    func disconnect(completion: @escaping () -> Void) {
        events.append("disconnect busy=\(del?.busy == true) target=\(del?.connectingKey ?? "-")/\(del?.connectingProfileID ?? "-")")
        pendingDisconnect = completion
    }
    func connect(profile: Profile, endpointKey key: String, force: Bool,
                 completion: @escaping (VPNRunner.ConnectResult) -> Void) {
        events.append("connect \(key) \(profile.id) force=\(force) busy=\(del?.busy == true) target=\(del?.connectingKey ?? "-")/\(del?.connectingProfileID ?? "-")")
    }
}
let sdel = AppDelegate()
let srun = SwitchRunner()
srun.del = sdel
sdel.runner = srun
sdel.publicIP = PublicIPMonitor(isEnabled: { false }, fetcher: { _ in })
sdel.state = .connected(key: "a", host: "vpn.example.com")
// Key "a" is in p1 (active) and p2 (the session's profile).
sdel.switchTo("a", profile: profiles[1], reconnecting: true)
check(srun.events == ["disconnect busy=true target=a/p2"],
      "the disconnect half runs first, busy, marked as heading for a in p2 (\(srun.events))")
sdel.switchTo("c", profile: profiles[1])
check(srun.events.count == 1, "a second switch while busy is refused, the runner untouched")
srun.pendingDisconnect?()
pump(0.5)
check(srun.events.count == 1 && sdel.busy, "disconnected: the 1.5 s settle, no connect yet (\(srun.events))")
pump(1.4)
check(srun.events == ["disconnect busy=true target=a/p2", "connect a p2 force=true busy=true target=a/p2"],
      "then startConnect: one forced connect to a in the session's profile p2, not the active p1 (\(srun.events))")
print("== A connect refused for stale privileged files ==")
do {
    typealias S = SupportFileRefresh.Snapshot
    func snap(files: Bool = true, match: Bool = false, daemon: Bool = true, outdated: Bool = false,
              helper: Bool = false, tunnel: Bool = false) -> S {
        S(filesInstalled: files, filesMatch: match, daemonEnabled: daemon, daemonOutdated: outdated,
          rootHelperPresent: helper, tunnelUp: tunnel)
    }
    check(SupportFileRefresh.repair(snap()) == .refreshDaemon(supportFiles: true, reregister: false),
          "daemon with stale files: copy the files, keep the registration")
    check(SupportFileRefresh.repair(snap(match: true, outdated: true)) == .refreshDaemon(supportFiles: false, reregister: true),
          "daemon too old: re-register it")
    check(SupportFileRefresh.repair(snap(files: false, outdated: false)) == .refreshDaemon(supportFiles: true, reregister: false),
          "daemon without its files (a brew upgrade removed them): install the files")
    check(SupportFileRefresh.repair(snap(outdated: true, tunnel: true)) == .deferUntilDisconnected,
          "re-registering with a tunnel up waits for a disconnect")
    check(SupportFileRefresh.repair(snap(daemon: false, helper: true)) == .refreshRootHelper, "root helper: reinstall it")
    check(SupportFileRefresh.repair(snap(files: false, daemon: false, helper: false)) == nil,
          "nothing installed: nothing to update (Settings sets one up)")
    check(SupportFileRefresh.decide(snap(), build: "9", lastHandledBuild: "9", updatesEnabled: true) == .none
          && SupportFileRefresh.repair(snap()) != nil,
          "the once-per-build launch prompt stays quiet, the connect-time repair still offers")
    check(SupportFileRefresh.decide(snap(), build: "9", lastHandledBuild: nil, updatesEnabled: false) == .none
          && SupportFileRefresh.repair(snap()) != nil, "and on a dev build too")
    eq2(AppDelegate.connectFailedTitle("Include mode needs updated privileged files — click Update in Settings ▸ General"),
        "Connect failed: Include mode needs updated privileged files — click Update …",
        "the menu's failure row: one line, cut at 60 characters")
    eq2(AppDelegate.connectFailedTitle("auth failed\nmore detail"), "Connect failed: auth failed", "only the first line")
}
print("== Banners ==")
// A scratch binary has no bundle identity, which UNUserNotificationCenter traps on: the
// notifier must only log here, and the app's notify() must be safe to call.
check(!UserNotifier.available, "a harness binary: no notification identity")
UserNotifier.shared.start()
UserNotifier.shared.post("harness banner")
AppDelegate().notify("harness banner through the app")
check(true, "posting without a bundle identity doesn't trap")
func general(_ json: String) -> GeneralSettings? {
    try? JSONDecoder().decode(AppConfig.self, from: Data(#"{"version":2,"general":\#(json),"profiles":[]}"#.utf8)).general
}
eq2(general("{}")?.notificationsEnabled, true, "notifications: on when the config predates the setting")
eq2(general(#"{"notificationsEnabled":false}"#)?.notificationsEnabled, false, "notifications: off is kept")
if var g = general("{}") {
    g.notificationsEnabled = false
    let round = (try? JSONEncoder().encode(g)).flatMap { try? JSONDecoder().decode(GeneralSettings.self, from: $0) }
    eq2(round?.notificationsEnabled, false, "notifications: saved and read back")
}
check(UserNotifier.self is AnyClass, "the System Settings button's target exists")
print("== The menu bar icon ==")
do {
    let idel = AppDelegate()
    func pixels(_ img: NSImage?) -> [UInt8] {
        guard let img, let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 54, pixelsHigh: 38,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 54 * 4, bitsPerPixel: 32) else { return [] }
        rep.size = AppDelegate.iconCanvas
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(origin: .zero, size: AppDelegate.iconCanvas))
        NSGraphicsContext.restoreGraphicsState()
        return Array(UnsafeBufferPointer(start: rep.bitmapData!, count: 54 * 38 * 4))
    }
    /// Columns that have ink, as (first, last) in pixels.
    func inkColumns(_ px: [UInt8]) -> (Int, Int)? {
        var cols: [Int] = []
        for x in 0..<54 where (0..<38).contains(where: { px[($0 * 54 + x) * 4 + 3] > 8 }) { cols.append(x) }
        return cols.isEmpty ? nil : (cols.first!, cols.last!)
    }
    func icon(busy: Bool, connectingKey: String?, connected: Bool) -> NSImage? {
        idel.busy = busy
        idel.connectingKey = connectingKey
        idel.state = connected ? .connected(key: "a", host: "vpn.example.com") : .disconnected
        return idel.iconImage()
    }
    let off = icon(busy: false, connectingKey: nil, connected: false)
    let on = icon(busy: false, connectingKey: nil, connected: true)
    let connecting = icon(busy: true, connectingKey: "a", connected: false)
    let disconnecting = icon(busy: true, connectingKey: nil, connected: true)
    let disconnectingGone = icon(busy: true, connectingKey: nil, connected: false)
    check([off, on, connecting, disconnecting].allSatisfy { $0?.size == AppDelegate.iconCanvas && $0?.isTemplate == true },
          "every state: the same canvas, a template image")
    // The globe's own columns: its top rows (bitmap rows run top-down), above where the
    // badge reaches (it ends 12pt up, at pixel row 14).
    func globeColumns(_ px: [UInt8]) -> (Int, Int)? {
        var cols: [Int] = []
        for x in 0..<54 where (4..<12).contains(where: { px[($0 * 54 + x) * 4 + 3] > 8 }) { cols.append(x) }
        return cols.isEmpty ? nil : (cols.first!, cols.last!)
    }
    // Centred: the unbadged globe's whole ink. Stays put: the other states' top rows
    // (above the badge) are the same columns as the unbadged globe's, whatever the
    // OS's SF Symbols draw there.
    if let (l, r) = inkColumns(pixels(off)), let top = globeColumns(pixels(off)) {
        check(abs(l - (53 - r)) <= 1, "disconnected: the globe is centred (ink columns \(l)...\(r) of 0...53)")
        for (name, img) in [("connected", on), ("connecting", connecting), ("disconnecting", disconnecting)] {
            let g = globeColumns(pixels(img))
            check(g.map { $0 == top } == true, "\(name): the globe stays where it is (\(g.map { "\($0.0)...\($0.1)" } ?? "none"))")
        }
    } else { check(false, "disconnected: the globe draws") }
    if let (_, r) = inkColumns(pixels(on)) { check(r >= 50, "connected: the badge reaches the canvas's right side (last ink column \(r))") }
    check(pixels(disconnecting) == pixels(connecting) && pixels(disconnectingGone) == pixels(connecting),
          "disconnecting: the connecting ellipsis, with the tunnel up or already gone")
    check(pixels(disconnecting) != pixels(on) && pixels(connecting) != pixels(off), "busy states differ from the settled ones")
    check(disconnecting?.accessibilityDescription == "Disconnecting" && connecting?.accessibilityDescription == "Connecting",
          "the two busy states keep their own spoken names (\(disconnecting?.accessibilityDescription ?? "nil"))")
    idel.busy = false; idel.connectingKey = nil; idel.state = .disconnected
}
print("== Reconnect: the Routing tab's connecting profile ==")
check(AppDelegate.connectingTarget(key: "a", profileID: sdel.connectingProfileID, profiles: profiles, activeProfileID: "p1") == "p2",
      "reconnecting a in p2 while p1 is active and holds a: p2 reads as connecting")
check(AppDelegate.connectingTarget(key: "a", profileID: nil, profiles: profiles, activeProfileID: "p1") == "p1",
      "a plain connect (no profile named): the active profile holding the key")
check(AppDelegate.connectingTarget(key: "c", profileID: nil, profiles: profiles, activeProfileID: "p1") == "p2",
      "the active profile lacks the key: the profile that holds it")
check(AppDelegate.connectingTarget(key: "c", profileID: "p1", profiles: profiles, activeProfileID: "p1") == "p2",
      "a named profile that doesn't hold the key is not used")
print("== Reconnect: the Status window's Overview button ==")
var statusSnap = StatusSnapshot.disconnected
var reconnectClicks = 0
let rwc = StatusWindowController()
rwc.snapshot = { statusSnap }
rwc.connectionLogURL = { URL(fileURLWithPath: "/tmp/anyway-scratch/no-such-log") }; rwc.helperLogURL = URL(fileURLWithPath: "/tmp/anyway-scratch/no-such-helper-log")
rwc.requestInputs = {}
rwc.onReconnect = { reconnectClicks += 1 }
rwc.show(tab: "Overview")
rwc.window!.orderFrontRegardless()
rwc.refresh()
pump(0.3)
check(rwc.reconnectButton.isHidden, "disconnected: no Reconnect button")
statusSnap = StatusSnapshot(summary: StatusModel.summary(connection: "Connected to Main (gw.corp.example)",
                                                         profileName: "Corp", inputs: nil, localProxy: nil),
                            connected: true, routes: [], serverRoutes: nil, host: "gw.corp.example",
                            reconnect: .reconnect(key: "c", profileID: "p2"))
rwc.refresh()
pump(0.3)
let rb = rwc.reconnectButton!
check(!rb.isHidden && rb.isEnabled && rb.window != nil && rb.title == "Reconnect", "connected: Reconnect shown and enabled")
let connValue = rwc.window!.contentView.map(allViews)?.compactMap { $0 as? NSTextField }
    .first { $0.stringValue.hasPrefix("Connected to Main") }
if let v = connValue {
    let vf = v.convert(v.bounds, to: nil), bf = rb.convert(rb.bounds, to: nil)
    check(bf.minX > vf.minX && abs(bf.midY - vf.midY) < 4, "the button sits at the right of the Connection row")
    let values = rwc.window!.contentView.map(allViews)?.compactMap { $0 as? NSTextField }
        .filter { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains(".") } ?? []
    check(v.frame.width >= v.intrinsicContentSize.width - 1 && values.allSatisfy { $0.frame.width >= $0.intrinsicContentSize.width - 1 },
          "with the button, no Overview value is truncated (\(v.frame.width) for \(v.intrinsicContentSize.width))")
} else { check(false, "the Connection row is shown") }
rb.performClick(nil)
check(reconnectClicks == 1, "clicking it runs the menu's Reconnect")
statusSnap.reconnect = .refused(.busy)
rwc.refresh()
pump(0.2)
check(!rb.isHidden && !rb.isEnabled, "busy: the button stays, greyed out")
statusSnap.reconnect = .refused(.endpointGone)
rwc.refresh()
pump(0.2)
check(!rb.isEnabled && rb.toolTip == Reconnect.endpointGoneText, "endpoint gone: greyed out, the tooltip says why")
statusSnap = .disconnected
rwc.refresh()
pump(0.2)
check(rb.isHidden, "disconnected again: hidden")
rwc.window!.close()
print("== Profiles ▸ Proxy: the tab's controls ==")
// A private pasteboard and defaults suite: the user's clipboard and the app's own
// defaults are never touched. The proxy is nil (no listener) and the session dir is
// a scratch path that doesn't exist.
let proxyPB = NSPasteboard(name: NSPasteboard.Name("anyway-window-keys-proxy"))
let dragPB = NSPasteboard(name: NSPasteboard.Name("anyway-window-keys-proxy-drag"))
let proxySuite = "anyway-window-keys-proxy-tab"
UserDefaults().removePersistentDomain(forName: proxySuite)
let proxyDefaults = UserDefaults(suiteName: proxySuite)!
let tab = ProxyTab(pasteboard: proxyPB, defaults: proxyDefaults)
tab.session = { ("/tmp/anyway-scratch/no-such-session", getuid()) }
var changes: [LocalProxySettings] = []
tab.onChange = { changes.append($0) }
check(LocalProxyExamplesSheet.savedClient(in: proxyDefaults) == .browserExtension,
      "no saved choice: the browser extension")
func vrow(_ vs: [NSView]) -> NSStackView {
    let s = NSStackView(views: vs); s.orientation = .horizontal; s.alignment = .centerY; s.spacing = 6; return s
}
tab.ruleList.heightAnchor.constraint(equalToConstant: 176).isActive = true
tab.ruleList.widthAnchor.constraint(equalToConstant: 520).isActive = true
let tabStack = NSStackView(views: [vrow([tab.enableCheck, tab.portField, tab.helpButton]),
                                   vrow([tab.statusLight, tab.statusLabel]),
                                   tab.ruleList, tab.ruleButtons,
                                   tab.examplesButton])
tabStack.orientation = .vertical
tabStack.alignment = .leading
tabStack.spacing = 8
tabStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
let proxyHost = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 640),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
proxyHost.isReleasedWhenClosed = false
proxyHost.contentView = tabStack
proxyHost.orderFrontRegardless()
func rule(_ p: String, _ a: ProxyAction) -> ProxyRule { ProxyRule(pattern: p, action: a) }
var s0 = LocalProxySettings()
s0.port = 24567
s0.rules = [rule("corp.example", .proxy), rule("10.0.0.0/8", .proxy), rule("intranet.example", .direct)]
s0.defaultAction = .direct
proxyHost.makeFirstResponder(tab.portField)
tab.load(s0, mode: .exclude, hasProfile: true)
pump(0.4)
func patterns() -> [String] { tab.settings.rules.map(\.pattern) }
func cell(_ col: Int, _ row: Int) -> NSView? { tab.ruleTable.view(atColumn: col, row: row, makeIfNecessary: true) }
func patternCell(_ row: Int) -> NSTextField? { (cell(0, row) as? NSTableCellView)?.textField }
func popup(_ row: Int) -> NSPopUpButton? { cell(1, row)?.subviews.first as? NSPopUpButton }
func statusIcon(_ row: Int) -> NSImageView? { cell(2, row) as? NSImageView }
func lastChange() -> LocalProxySettings? { changes.last }
check(changes.isEmpty, "loading a profile reports no change")
eq2(tab.statusLabel.stringValue, "Off", "switch off: the status reads Off")
check(tab.enableCheck.title == "Enable on 127.0.0.1:" && tab.enableCheck.state == .off
      && tab.portField.stringValue == "24567",
      "the switch and the port show the profile's, though the port field had the focus")
check(tab.helpButton.bezelStyle == .helpButton && tab.helpButton.toolTip == ProxyTab.helpText
      && ProxyTab.helpText.hasPrefix("Any app on this Mac can connect to the proxy."),
      "the Local proxy row's (?) carries the help text")
check(ProxyTab.helpText.contains("Each connection follows the rules below") && ProxyTab.helpText.contains("refused")
      && !ProxyTab.helpText.contains("ignore the rules") && !ProxyTab.helpText.contains("PAC"),
      "the help says every connection follows the rules and Proxy is refused while the VPN is down")
check(tab.rulesHelp.bezelStyle == .helpButton && tab.rulesHelp.toolTip == ProxyTab.rulesHelpText
      && ProxyTab.rulesHelpText.hasPrefix("For apps that use the proxy, these rules decide instead of the Routing tab.")
      && ProxyTab.rulesHelpText.contains("Proxy goes through the VPN, Direct goes out directly, and Default covers the rest.")
      && ProxyTab.rulesHelpText.contains("the first match decides, so the order matters")
      && ProxyTab.rulesHelpText.contains(ProfilesPane.entrySyntaxText)
      && !ProxyTab.rulesHelpText.contains("SOCKS")
      && ProxyTab.rulesHelpText.hasSuffix("Regular expressions and URL wildcards aren't supported."),
      "the rules list's (?) says these rules decide instead of the Routing tab, Proxy/Direct/Default, the order, the syntax")
check(ProfilesPane.modeHelpText.hasSuffix("\n\nApps that use the Local VPN proxy follow the Proxy tab's rules instead."),
      "the Split tunnel (?) says apps using the Local VPN proxy follow the Proxy tab's rules")
check(tab.ruleTable.headerView != nil, "the rule table shows its header")
eq2(tab.ruleTable.tableColumns.map(\.title), ["Pattern", "Action", ""], "columns Pattern, Action and the icon")
eq2(tab.ruleTable.tableColumns.last?.width, 22, "the icon column is 22 pt")
eq2(tab.ruleTable.numberOfRows, 3, "three rules in the table; Default is pinned under it")
check(tab.defaultLabel.stringValue == "Default" && !tab.defaultLabel.isEditable
      && tab.defaultLabel.textColor == .secondaryLabelColor && !tab.defaultRow.isHidden
      && tab.defaultRow.isDescendant(of: tab.ruleList) && !tab.defaultRow.isDescendant(of: tab.ruleScroll),
      "Default is a grey label that can't be edited, in the list but outside its scrolling part")
check(tab.defaultPopup.titleOfSelectedItem == "Direct" && tab.defaultPopup.itemTitles == ["Proxy", "Direct"],
      "Default's own pop-up shows Direct")
let defaultInList = tab.defaultRow.convert(tab.defaultRow.bounds, to: tab.ruleList)
let scrollInList = tab.ruleScroll.convert(tab.ruleScroll.bounds, to: tab.ruleList)
check(abs(defaultInList.width - scrollInList.width) < 1 && defaultInList.maxY >= scrollInList.minY - 1
      && defaultInList.minY < scrollInList.minY, "Default sits under the rules, as wide as the list (\(defaultInList))")
if let rulePopup = popup(0) {
    let a = rulePopup.convert(rulePopup.bounds, to: tab.ruleList), d = tab.defaultPopup.convert(tab.defaultPopup.bounds, to: tab.ruleList)
    check(abs(a.maxX - d.maxX) < 4 && abs(a.width - d.width) < 4, "Default's pop-up lines up with the Action column (\(a.maxX), \(d.maxX))")
} else { check(false, "a rule's pop-up") }
check(patternCell(0)?.isEditable == true && patternCell(0)?.identifier?.rawValue == "proxyPattern"
      && patternCell(0)?.placeholderString == "corp.example" && patternCell(0)?.stringValue == "corp.example",
      "a rule's pattern is an editable cell")
check(popup(0)?.titleOfSelectedItem == "Proxy" && popup(2)?.titleOfSelectedItem == "Direct", "each rule's action pop-up")
check((0...2).allSatisfy { statusIcon($0)?.image == nil }, "valid rules show no icon")
print("== Profiles ▸ Proxy: the buttons ==")
func buttons() -> [Bool] { [tab.addButton, tab.removeButton, tab.upButton, tab.downButton].map(\.isEnabled) }
tab.ruleTable.deselectAll(nil)
eq2(buttons(), [true, false, false, false], "nothing selected: only + is enabled")
tab.ruleTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
eq2(buttons(), [true, true, false, true], "first rule: −, ↓ enabled, ↑ not")
tab.ruleTable.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
eq2(buttons(), [true, true, true, false], "last rule: −, ↑ enabled, ↓ not")
tab.ruleTable.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
eq2(tab.ruleTable.selectedRow, 2, "Default has no table row to select")
tab.ruleTable.deselectAll(nil)
tab.removeSelectedRule()
tab.moveSelectedRule(by: -1)
check(patterns() == ["corp.example", "10.0.0.0/8", "intranet.example"] && changes.isEmpty,
      "with nothing selected, remove and move do nothing")
eq2(tab.ruleButtons.arrangedSubviews.count, 5, "+ − ↑ ↓ (?) under the list")
print("== Profiles ▸ Proxy: reordering ==")
tab.ruleTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
tab.moveSelectedRule(by: 1)
eq2(patterns(), ["10.0.0.0/8", "corp.example", "intranet.example"], "↓ moves the rule down")
check(tab.ruleTable.selectedRow == 1 && changes.count == 1 && lastChange() == tab.settings,
      "the moved rule stays selected and the change is reported")
tab.upButton.performClick(nil)
eq2(patterns(), ["corp.example", "10.0.0.0/8", "intranet.example"], "↑ moves it back")
eq2(changes.count, 2, "one report per move")
final class RowDrag: NSObject, NSDraggingInfo {
    let source: AnyObject?, pb: NSPasteboard
    init(source: AnyObject?, pasteboard: NSPasteboard) { self.source = source; pb = pasteboard }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pb }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
check(tab.tableView(tab.ruleTable, pasteboardWriterForRow: 3) == nil, "nothing past the rules can be dragged")
if let w = tab.tableView(tab.ruleTable, pasteboardWriterForRow: 2) {
    dragPB.clearContents()
    dragPB.writeObjects([w])
    let drag = RowDrag(source: tab.ruleTable, pasteboard: dragPB)
    eq2(tab.tableView(tab.ruleTable, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on), .move,
        "a rule drags within the list as a move")
    eq2(tab.tableView(tab.ruleTable, validateDrop: drag, proposedRow: 3, proposedDropOperation: .above), .move,
        "dropping just above Default is allowed")
    eq2(tab.tableView(tab.ruleTable, validateDrop: drag, proposedRow: 4, proposedDropOperation: .above), [],
        "nothing drops below Default")
    eq2(tab.tableView(tab.ruleTable, validateDrop: RowDrag(source: nil, pasteboard: dragPB), proposedRow: 0,
                      proposedDropOperation: .above), [], "a drag from elsewhere is refused")
    check(tab.tableView(tab.ruleTable, acceptDrop: drag, row: 0, dropOperation: .above),
          "dropping row 2 above row 0 is accepted")
    eq2(patterns(), ["intranet.example", "corp.example", "10.0.0.0/8"], "row 2 moved to the top")
    check(changes.count == 3 && lastChange() == tab.settings, "the drop is reported")
    dragPB.clearContents()
    dragPB.writeObjects([tab.tableView(tab.ruleTable, pasteboardWriterForRow: 0)!])
    check(tab.tableView(tab.ruleTable, acceptDrop: drag, row: 2, dropOperation: .above),
          "dragging the top rule down above row 2")
    eq2(patterns(), ["corp.example", "intranet.example", "10.0.0.0/8"], "moving down lands above the drop row")
} else { check(false, "a rule row can be dragged") }
eq2(tab.ruleTable.draggingDestinationFeedbackStyle, .gap, "drops open a gap")
print("== Profiles ▸ Proxy: actions ==")
var before = changes.count
if let p = popup(0) {
    p.selectItem(withTitle: "Direct")
    _ = p.sendAction(p.action, to: p.target)
}
check(tab.settings.rules[0].action == .direct && changes.count == before + 1 && lastChange()?.rules[0].action == .direct,
      "a rule's pop-up sets its action and reports it")
tab.defaultPopup.selectItem(withTitle: "Proxy")
_ = tab.defaultPopup.sendAction(tab.defaultPopup.action, to: tab.defaultPopup.target)
check(tab.settings.defaultAction == .proxy && lastChange()?.defaultAction == .proxy, "Default's pop-up sets the Default")
before = changes.count
tab.setAction(.proxy, row: 3)
eq2(changes.count, before, "setting the same action reports nothing")
print("== Profiles ▸ Proxy: adding and typing ==")
tab.addRule()
pump(0.2)
eq2(tab.ruleTable.numberOfRows, 4, "+ adds a row")
check(tab.settings.rules.count == 4 && tab.settings.rules[3].pattern.isEmpty && patternCell(3)?.stringValue == "",
      "the new row is the last rule, so it sits above Default")
eq2(tab.settings.rules[3].action, .direct, "Default is Proxy, so the new rule is Direct")
eq2(tab.editingRow(), 3, "and editing starts on it")
check(lastChange()?.rules.count == 4, "the blank row is reported (the pane leaves it out when saving)")
tab.abortEditing()
eq2(tab.editingRow(), nil, "abortEditing ends the edit")
before = changes.count
check(tab.commitPattern("  git.example  ", row: 3), "a valid pattern is accepted")
check(tab.settings.rules[3].pattern == "git.example" && changes.count == before + 1
      && lastChange()?.rules[3].pattern == "git.example", "trimmed, stored and reported")
before = changes.count
check(!tab.commitPattern("a*b.example", row: 3), "an invalid pattern is refused (with a beep)")
check(tab.lastRefusal == SplitEntryError.badWildcard.message, "and the reason shows at the field (\(tab.lastRefusal ?? "nothing"))")
check(!tab.commitPattern("localhost", row: 3), "localhost is refused")
check(tab.lastRefusal == SplitEntryError.plainName.message, "with the plain-name reason: it always goes direct anyway")
check(tab.settings.rules[3].pattern == "git.example" && changes.count == before
      && patternCell(3)?.stringValue == "git.example", "and the row keeps what it had")
tab.addRule()
pump(0.2)
check(tab.settings.rules.count == 5 && tab.settings.rules[4].action == .direct, "another + adds one blank row")
tab.abortEditing()
check(tab.commitPattern("   ", row: 4), "leaving a row blank")
pump(0.2)
check(tab.settings.rules.count == 4 && tab.ruleTable.numberOfRows == 4 && lastChange()?.rules.count == 4,
      "drops it, and the drop is reported")
tab.addRule()
tab.abortEditing()
tab.addRule()
tab.abortEditing()
check(tab.settings.rules.count == 5 && tab.settings.rules.filter { $0.pattern.isEmpty }.count == 1,
      "+ twice leaves one blank row, not two")
tab.ruleTable.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
tab.removeButton.performClick(nil)
check(tab.settings.rules.count == 4 && tab.ruleTable.numberOfRows == 4, "− removes the selected rule")
eq2(patterns(), ["corp.example", "intranet.example", "10.0.0.0/8", "git.example"], "the rules after editing")
print("== Profiles ▸ Proxy: an invalid stored pattern ==")
var s1 = tab.settings
s1.rules.append(rule("fe80::1", .proxy))
tab.load(s1, mode: .include, hasProfile: true)
pump(0.2)
let problem = ProxyRules.problem("fe80::1")
check(problem != nil, "fe80::1 is not a valid pattern")
if let iv = statusIcon(4), let problem {
    check(iv.image != nil && iv.toolTip == problem.message && iv.accessibilityLabel() == "Invalid. " + problem.message,
          "an invalid stored pattern shows the icon with the reason (\(iv.toolTip ?? "-"))")
    check(iv.contentTintColor == ProfilesPane.statusSymbol(.invalid)?.tint
          && ProfilesPane.statusSymbol(.invalid)?.name == "xmark.circle.fill", "the Routing list's red xmark.circle.fill")
} else { check(false, "the invalid row has a status cell") }
check(patternCell(4)?.stringValue == "fe80::1", "the invalid pattern is shown as stored")
check((0...3).allSatisfy { statusIcon($0)?.image == nil }, "the other rows show none")
print("== Profiles ▸ Proxy: clearing a saved rule ==")
before = changes.count
check(tab.commitPattern("  ", row: 1), "clearing intranet.example's text")
eq2(tab.settings.rules[1].pattern, "", "the rule is blank at once, so nothing reads the old pattern")
pump(0.2)
eq2(patterns(), ["corp.example", "10.0.0.0/8", "git.example", "fe80::1"], "the cleared rule is removed, as − would")
check(changes.count == before + 1 && lastChange()?.rules == tab.settings.rules, "and the removal is reported")
let clearedRules = ProxyRuleSet(tab.settings)
check(clearedRules.decide("intranet.example").reason == .defaultAction && clearedRules.decide("corp.example").reason == .rule(0),
      "the proxy no longer matches it")
eq2(tab.ruleTable.numberOfRows, 4, "the table shows the rest")
print("== Profiles ▸ Proxy: the switch and the port ==")
before = changes.count
tab.enableCheck.performClick(nil)
check(tab.settings.enabled && changes.count == before + 1 && lastChange()?.enabled == true, "the switch is reported")
func endEdit(_ tf: NSTextField) {
    tab.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: tf))
}
before = changes.count
tab.portField.stringValue = "80"
endEdit(tab.portField)
check(tab.portField.stringValue == "24567" && tab.settings.port == 24567 && changes.count == before,
      "port 80 is refused (with a beep) and the field reverts")
tab.portField.stringValue = "12x00"
endEdit(tab.portField)
check(tab.portField.stringValue == "24567" && changes.count == before, "a port with a letter is refused")
tab.portField.stringValue = " 12000 "
endEdit(tab.portField)
check(tab.settings.port == 12000 && tab.portField.stringValue == "12000" && lastChange()?.port == 12000,
      "12000 is accepted and reported")
check(lastChange()?.rules == tab.settings.rules && lastChange()?.defaultAction == .proxy,
      "each report carries the whole settings, rules included")
print("== Profiles ▸ Proxy: Show Config… ==")
check(tab.examplesButton.title == "Show Config…" && tab.examplesButton.window === proxyHost
      && tab.controls.contains { $0 === tab.examplesButton }, "Show Config… is on the tab, with the other controls")
check(tab.examplesSheet == nil && proxyHost.attachedSheet == nil, "no sheet before the click")
tab.examplesButton.performClick(nil)
pump(0.4)
guard let ex = tab.examplesSheet else { fatalError("Show Config… opened no sheet") }
check(proxyHost.attachedSheet === ex.window && ex.window.sheetParent === proxyHost, "Show Config… opens a sheet on the window")
check(ex.port == 12000 && ex.client == .browserExtension
      && ex.clientPopup.titleOfSelectedItem == LocalProxyClient.browserExtension.title,
      "the sheet is for the shown port and opens on the browser extension")
let exLabels = allViews(ex.window.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }
check(exLabels.contains("Use with:"), "the sheet's pop-up is labelled Use with:")
eq2(ex.fields.map(\.label), ["SOCKS5 proxy:"], "the first section: only the proxy address, no PAC URL")
eq2(ex.fieldValues.map(\.stringValue), ["127.0.0.1:12000"], "for the shown port")
check(ex.fieldSeparator?.boxType == .separator && ex.fieldSeparator?.window === ex.window,
      "a separator between the values and the examples")
check(ex.fieldValues[0].convert(ex.fieldValues[0].bounds, to: nil).minY
      > ex.clientPopup.convert(ex.clientPopup.bounds, to: nil).maxY, "the values are above Use with:")
let colonX = ex.window.contentView.map { root in
    allViews(root).compactMap { $0 as? NSTextField }
        .filter { ["SOCKS5 proxy:", "Use with:"].contains($0.stringValue) }
        .map { $0.convert($0.bounds, to: nil).maxX.rounded() } } ?? []
check(Set(colonX).count == 1 && colonX.count == 2, "the two labels' colons line up (\(colonX))")
check(!exLabels.contains { $0.contains("PAC") || $0.contains("proxy.pac") }, "no PAC URL anywhere in the sheet")
proxyPB.clearContents()
ex.fieldCopyButtons[0].performClick(nil)
eq2(proxyPB.string(forType: .string), "127.0.0.1:12000", "the proxy address's Copy copies host:port")
check(ex.fieldCopyButtons.count == 1 && ex.fieldCopyButtons[0].title == "Copied", "it reads Copied")
let mcpNoFields = MCPConfigSheet(helperPath: "/Applications/AnywayConnect.app/Contents/MacOS/anyway-mcp",
                                 pasteboard: proxyPB, defaults: proxyDefaults, maxWidth: 700)
check(mcpNoFields.fields.isEmpty && mcpNoFields.fieldSeparator == nil, "the MCP sheet has the examples only")
proxyDefaults.removeObject(forKey: MCPConfigSheet.lastClientKey)
eq2(ex.clientPopup.itemArray.filter { !$0.isSeparatorItem }.map(\.title), LocalProxyClient.allCases.map(\.title),
    "the pop-up lists every tool")
eq2(ex.clientPopup.itemArray.firstIndex { $0.isSeparatorItem }, 2,
    "one separator, between the browsers and the command line")
check(ex.clientPopup.itemArray.filter { $0.isSeparatorItem }.count == 1, "exactly one separator")
check(!ex.textView.isEditable && ex.textView.isSelectable && !ex.textView.isRichText, "code area is read-only and selectable")
check(ex.textView.font?.fontDescriptor.symbolicTraits.contains(.monoSpace) == true, "code area font is monospaced")
check(ex.textView.backgroundColor == SnippetCodeArea.background
      && (ex.textView.enclosingScrollView?.backgroundColor == SnippetCodeArea.background),
      "code area uses the shared adaptive background")
check(ex.window.defaultButtonCell === ex.doneButton.cell,
      "Done is the default button (Return)")
let exFrame = ex.window.frame
check(exFrame.width <= proxyHost.frame.width + 1, "the sheet is no wider than the window (\(exFrame.width))")
for c in LocalProxyClient.allCases {
    ex.clientPopup.select(ex.clientPopup.itemArray.first { $0.representedObject as? String == c.rawValue })
    _ = ex.clientPopup.sendAction(ex.clientPopup.action, to: ex.clientPopup.target)
    pump(0.05)
    check(ex.client == c && ex.textView.string == LocalProxyClientConfig.snippet(for: c, port: 12000)
          && ex.destinationLabel.stringValue == c.destination, "pop-up \(c.title): its snippet and destination")
    check(proxyDefaults.string(forKey: LocalProxyExamplesSheet.lastClientKey) == c.rawValue, "pop-up \(c.title): remembered")
}
check(ex.window.frame.size == exFrame.size, "switching tools never resizes the sheet")
check(proxyDefaults.string(forKey: MCPConfigSheet.lastClientKey) == nil
      && LocalProxyExamplesSheet.lastClientKey == "LocalProxyLastClient"
      && LocalProxyExamplesSheet.lastClientKey != MCPConfigSheet.lastClientKey,
      "remembered as LocalProxyLastClient, apart from MCP's remembered client")
ex.show(.ssh)
proxyPB.clearContents()
ex.copyButton.performClick(nil)
check(proxyPB.string(forType: .string) == LocalProxyClientConfig.snippet(for: .ssh, port: 12000)
      && proxyPB.types?.contains(.string) == true && proxyPB.types?.contains(.rtf) == false,
      "Copy puts exactly the shown snippet on the pasteboard, as plain text")
check(ex.copyButton.title == "Copied", "Copy reads Copied")
pump(1.8)
check(ex.copyButton.title == "Copy", "and back to Copy after 1.5 s")
ex.copyButton.performClick(nil)
ex.show(.git)
check(ex.copyButton.title == "Copy", "switching tools resets Copied")
tab.examplesButton.performClick(nil)
pump(0.1)
check(tab.examplesSheet === ex, "a second click while it is open opens no second sheet")
ex.show(.browserExtension)
ex.window.cancelOperation(nil)
pump(0.4)
check(tab.examplesSheet == nil && proxyHost.attachedSheet == nil && !ex.window.isVisible, "Escape closes the sheet")
tab.examplesButton.performClick(nil)
pump(0.4)
if let ex2 = tab.examplesSheet {
    check(ex2 !== ex && ex2.client == .browserExtension
          && ex2.clientPopup.titleOfSelectedItem == LocalProxyClient.browserExtension.title
          && ex2.textView.string == LocalProxyClientConfig.snippet(for: .browserExtension, port: 12000),
          "reopened: the remembered tool")
    ex2.doneButton.performClick(nil)
    pump(0.4)
    check(tab.examplesSheet == nil && proxyHost.attachedSheet == nil, "Done closes the sheet")
} else { check(false, "Show Config… opens again") }
proxyDefaults.set("no-such-tool", forKey: LocalProxyExamplesSheet.lastClientKey)
check(LocalProxyExamplesSheet.savedClient(in: proxyDefaults) == .browserExtension,
      "an unknown saved tool falls back to the first entry")
let ex3 = LocalProxyExamplesSheet(port: 12000, pasteboard: proxyPB, defaults: proxyDefaults, maxWidth: 700)
check(ex3.client == .browserExtension, "a sheet with an unknown saved tool opens on the first entry")
// An earlier build saved "chrome" for the extension: the choice carries over and is rewritten.
proxyDefaults.set("chrome", forKey: LocalProxyExamplesSheet.lastClientKey)
let ex4 = LocalProxyExamplesSheet(port: 12000, pasteboard: proxyPB, defaults: proxyDefaults, maxWidth: 700)
check(ex4.client == .browserExtension
      && proxyDefaults.string(forKey: LocalProxyExamplesSheet.lastClientKey) == "extension",
      "a saved chrome opens on the extension, saved as extension from then on")
proxyDefaults.set("ssh", forKey: LocalProxyExamplesSheet.lastClientKey)
let ex5 = LocalProxyExamplesSheet(port: 12000, pasteboard: proxyPB, defaults: proxyDefaults, maxWidth: 700)
check(ex5.client == .ssh && ex5.clientPopup.titleOfSelectedItem == "SSH",
      "a saved entry after the separator is selected by its key, not by index")
let mcpSheet = MCPConfigSheet(helperPath: "/Applications/AnywayConnect.app/Contents/MacOS/anyway-mcp",
                              pasteboard: proxyPB, defaults: proxyDefaults, maxWidth: 700)
check(mcpSheet.textView.backgroundColor == SnippetCodeArea.background && !mcpSheet.textView.isEditable
      && mcpSheet.textView.font?.fontDescriptor.symbolicTraits.contains(.monoSpace) == true,
      "the MCP sheet uses the same code area")
tab.load(LocalProxySettings(), mode: .exclude, hasProfile: false)
check(tab.ruleTable.numberOfRows == 0 && tab.portField.stringValue.isEmpty && !tab.addButton.isEnabled,
      "no profile: an empty list, no port, + disabled")
proxyHost.close()
UserDefaults().removePersistentDomain(forName: proxySuite)
print("== Profiles ▸ Proxy: in the Profiles pane ==")
let paneJSON = """
[{"id":"p1","name":"Old","endpoints":[{"key":"a","host":"vpn.example.com","label":"Office"}],
  "lanAccess":{"splitMode":"include","includeRoutes":["corp.example","10.0.0.0/8"],
               "manualExceptionRoutes":["192.168.1.0/24"],"localProxy":{"enabled":true,"port":11080}}},
 {"id":"p2","name":"New","endpoints":[],
  "lanAccess":{"splitMode":"exclude","localProxy":{"enabled":false,"port":11081,
               "rules":[{"pattern":"intranet.example","action":"direct"}],"defaultAction":"proxy","rulesVersion":1}}}]
"""
let paneProfiles = try! JSONDecoder().decode([Profile].self, from: Data(paneJSON.utf8))
let pp = ProfilesPane()
pp.splitSupportCurrent = { true }
pp.resolverDir = "/tmp/anyway-scratch/no-such-resolver"
pp.sessionDir = "/tmp/anyway-scratch/no-such-session"
pp.sessionOwner = getuid()
pp.localProxy = { nil }
pp.routingStatus = { _ in (ProfilesPane.notConnected, nil) }
pp.liveChangeSeq = { 0 }
let pw = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 600), styleMask: [.titled, .closable],
                  backing: .buffered, defer: false)
pw.isReleasedWhenClosed = false
pw.contentViewController = pp
pp.reload(with: paneProfiles, activeID: "p1")
pw.setContentSize(pp.paneContentSize())
pw.orderFrontRegardless()
pump(0.4)
let inner = allViews(pp.view).compactMap { $0 as? NSTabView }.first
eq2(inner?.tabViewItems.map(\.label) ?? [], ["Gateway", "Routing", "Proxy"], "the inner tabs are Gateway, Routing and Proxy")
func treeTexts(_ v: NSView?) -> [String] {
    v.map(allViews)?.compactMap { ($0 as? NSTextField)?.stringValue } ?? []
}
func treeButtons(_ v: NSView?) -> [String] {
    v.map(allViews)?.compactMap { ($0 as? NSButton)?.title } ?? []
}
let routingTree = inner?.tabViewItem(at: 1).view
check(!treeTexts(routingTree).contains("Local proxy:") && !treeButtons(routingTree).contains("Enable on 127.0.0.1:")
      && !treeButtons(routingTree).contains("Setup…"), "the Routing tab has no Local proxy row and no Setup…")
check(treeTexts(routingTree).contains("Split tunnel:") && treeTexts(routingTree).contains("Local network:"),
      "the Routing tab keeps Split tunnel and Local network")
let proxyTree = inner?.tabViewItem(at: 2).view
let proxyLabels = treeTexts(proxyTree)
check(["Local proxy:", "Status:", "Rules:"].allSatisfy(proxyLabels.contains)
      && !proxyLabels.contains("System proxy:") && !proxyLabels.contains("Use with:") && !proxyLabels.contains("PAC URL:"),
      "the Proxy tab has Local proxy, Status and Rules; no System proxy row; Use with is in Show Config…")
check(!treeButtons(proxyTree).contains("Use for this Mac's automatic proxy configuration"),
      "and no automatic proxy configuration checkbox")
check(proxyTree.map(allViews)?.contains { $0 === pp.proxyTab.ruleTable } == true
      && proxyTree.map(allViews)?.contains { $0 === pp.proxyTab.examplesButton } == true
      && proxyTree.map(allViews)?.contains { $0 is NSTextView } == false,
      "the rule table and Show Config… are on the Proxy tab, and no code area")
pp.selectProxyTab()
pump(0.4)
eq2(inner?.selectedTabViewItem?.label, "Proxy", "selectProxyTab shows it")
let pt = pp.proxyTab!
eq2(pt.settings.rules, [rule("corp.example", .proxy), rule("10.0.0.0/8", .proxy)],
    "the old Include profile's entries became Proxy rules")
check(pt.settings.defaultAction == .direct && pt.ruleTable.numberOfRows == 2
      && pt.defaultLabel.stringValue == "Default" && pt.defaultPopup.titleOfSelectedItem == "Direct",
      "with Default Direct pinned under them")
check(pt.enableCheck.state == .on && pt.portField.stringValue == "11080", "the switch and the port")
let codeInWindow = pt.examplesButton.convert(pt.examplesButton.bounds, to: nil)
let buttonsInWindow = pt.ruleButtons.convert(pt.ruleButtons.bounds, to: nil)
check(pt.examplesButton.window === pw && buttonsInWindow.minY >= 0 && codeInWindow.maxX <= pw.contentView!.frame.width,
      "the whole tab fits the window (rule buttons at \(buttonsInWindow))")
let listX = pt.ruleScroll.convert(pt.ruleScroll.bounds, to: nil).minX
let enableX = pt.enableCheck.convert(pt.enableCheck.bounds, to: nil).minX
check(abs(listX - enableX) < 3, "the tab's controls share one left edge (list \(listX), switch \(enableX))")
let listRight = pt.ruleList.convert(pt.ruleList.bounds, to: nil).maxX
let lightInWindow = pt.statusLight.convert(pt.statusLight.bounds, to: nil)
// Auto Layout lines up alignment rects; a rounded button's frame adds its bezel's
// padding outside it, by a different amount per macOS version (7 pt on 15).
let codeAligned = pt.examplesButton.superview!.convert(
    pt.examplesButton.alignmentRect(forFrame: pt.examplesButton.frame), to: nil)
check(abs(codeAligned.maxX - listRight) < 3 && abs(codeInWindow.midY - lightInWindow.midY) < 4
      && codeInWindow.minX > pt.statusLabel.convert(pt.statusLabel.bounds, to: nil).maxX,
      "Show Config… is at the right of the Status row, level with the rule list's right edge (\(codeAligned.maxX), list \(listRight))")
pp.selectProxyTab()
pump(0.3)
check(pp.focusChain.contains { $0 === pt.ruleTable } && pp.focusChain.contains { $0 === pt.enableCheck },
      "the Proxy tab's controls are in the focus chain")
pt.setAction(.proxy, row: 2)
eq2(pp.workingProfile(id: "p1")?.lanAccess.localProxy.defaultAction, .proxy, "an edit on the tab reaches the working copy")
pt.ruleTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
pt.moveSelectedRule(by: -1)
eq2(pp.workingProfile(id: "p1")?.lanAccess.localProxy.rules.map(\.pattern), ["10.0.0.0/8", "corp.example"],
    "a move reaches the working copy")
check(pp.workingProfile(id: "p1")?.lanAccess.includeRoutes == ["corp.example", "10.0.0.0/8"],
      "the proxy rules are separate from the Include list")
pp.refreshSessionControls()
eq2(pt.statusLabel.stringValue, "Off", "no listener: the status reads Off")
pp.selectProfile(id: "p2")
pump(0.3)
check(pt.settings.rules == [rule("intranet.example", .direct)] && pt.settings.defaultAction == .proxy
      && pt.portField.stringValue == "11081", "another profile shows its own rules, Default and port")
var savedPP = paneProfiles
savedPP[1].lanAccess.localProxy.rules.append(rule("git.example", .direct))
pp.mergeSavedRouting(savedPP)
pump(0.2)
eq2(pt.settings.rules.map(\.pattern), ["intranet.example", "git.example"], "a rule saved elsewhere (MCP) shows up")
print("== Profiles ▸ Proxy: Default stays in view ==")
// Ten rules at the pane's default height: more than the list shows, so the rules
// scroll, and Default stays where it is.
var six = pt.settings
six.rules = (1...10).map { rule("r\($0).example", $0 % 2 == 0 ? .direct : .proxy) }
pt.load(six, mode: .exclude, hasProfile: true)
pump(0.3)
let shownRows = pt.ruleTable.rows(in: pt.ruleScroll.documentVisibleRect)
check(shownRows.length < 10, "ten rules don't all fit at the default height (\(shownRows.length) shown), so they scroll")
// Fully shown under the header: the header floats over the clip view's top.
let headerH = pt.ruleTable.headerView?.frame.height ?? 0
let clipVisible = pt.ruleScroll.contentView.documentVisibleRect
let rowsArea = NSRect(x: clipVisible.minX, y: clipVisible.minY + headerH, width: clipVisible.width,
                      height: clipVisible.height - headerH)
let fullRows = (0..<pt.ruleTable.numberOfRows).filter { rowsArea.contains(pt.ruleTable.rect(ofRow: $0)) }
check(fullRows.count >= 5, "at least five rules show in full above Default at the default height (\(fullRows.count))")
let contentBounds = pw.contentView!.bounds
func onScreen(_ v: NSView) -> Bool {
    let r = v.convert(v.bounds, to: nil)
    return v.window === pw && !v.isHiddenOrHasHiddenAncestor && r.minY >= contentBounds.minY && r.maxY <= contentBounds.maxY
        && r.height > 0
}
check(onScreen(pt.defaultRow) && onScreen(pt.defaultPopup), "Default and its pop-up are in view (\(pt.defaultRow.convert(pt.defaultRow.bounds, to: nil)))")
pt.ruleTable.scrollRowToVisible(9)
pump(0.2)
check(onScreen(pt.defaultRow), "scrolled to the last rule: Default still in view")
pt.ruleTable.scrollRowToVisible(0)
pump(0.2)
check(onScreen(pt.defaultRow), "scrolled back to the top: Default still in view")
let defaultFrame = pt.defaultRow.convert(pt.defaultRow.bounds, to: nil)
let buttonsFrame = pt.ruleButtons.convert(pt.ruleButtons.bounds, to: nil)
check(defaultFrame.minY > buttonsFrame.maxY, "Default sits between the rules and the + − ↑ ↓ buttons")
print("== Profiles ▸ Routing: clearing a saved entry, and the mode ==")
pp.selectProfile(id: "p1")
inner?.selectTabViewItem(at: 1)
pump(0.3)
let exceptionColumn = pp.exceptionTable.tableColumns.firstIndex { $0.identifier.rawValue == "exception" } ?? 0
let routingFields = (0..<pp.exceptionTable.numberOfRows).compactMap { r -> NSTextField? in
    let v = pp.exceptionTable.view(atColumn: exceptionColumn, row: r, makeIfNecessary: true)
    return (v as? NSTextField) ?? (v as? NSTableCellView)?.textField ?? v.flatMap { allViews($0).compactMap { $0 as? NSTextField }.first }
}
if let corp = routingFields.first(where: { $0.stringValue == "corp.example" }) {
    corp.stringValue = ""
    pp.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: corp))
    pump(0.3)
    eq2(pp.workingProfile(id: "p1")?.lanAccess.includeRoutes, ["10.0.0.0/8"],
        "clearing a saved Routing entry removes it, as − does, instead of leaving it routed")
} else { check(false, "the Include list shows corp.example") }
eq2(pt.mode, .include, "the Proxy tab starts with the profile's mode")
let radios = allViews(pp.view).compactMap { $0 as? NSButton }
if let exclude = radios.first(where: { $0.title == "Exclude" }), let include = radios.first(where: { $0.title == "Include" }) {
    exclude.performClick(nil)
    pump(0.2)
    eq2(pt.mode, .exclude, "the Exclude radio: the Proxy tab's mode follows at once")
    include.performClick(nil)
    pump(0.2)
    eq2(pt.mode, .include, "and back to Include")
} else { check(false, "the mode radios") }
pw.close()
print("== Status ▸ Logs: Type and Session ==")
// Temp files only: never the machine's openconnect.log or /var/log.
for k in ["StatusLastLog", "StatusLastLogType", "StatusLastLogSession"] { UserDefaults.standard.removeObject(forKey: k) }
let logDir = "/tmp/anyway-scratch/window-keys-logs"
try? FileManager.default.removeItem(atPath: logDir)
try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
let connLog = URL(fileURLWithPath: logDir + "/openconnect.log")
let helpLog = URL(fileURLWithPath: logDir + "/helper.log")
func putLog(_ u: URL, _ suffix: String, _ t: String) { try? Data(t.utf8).write(to: URL(fileURLWithPath: u.path + suffix)) }
func dropLog(_ u: URL, _ suffix: String) { try? FileManager.default.removeItem(atPath: u.path + suffix) }
let year = Calendar.current.component(.year, from: Date())
// Headers in this year, so the labels have no year; the time is in UTC.
let startNow = "\(year)-01-05T09:30:00Z", startOne = "\(year)-01-04T08:15:00Z", startTwo = "\(year)-01-03T07:00:00Z"
putLog(connLog, "", "[x] [anyway] session start \(startNow) mode=include endpoint=vpn.example.com name=Office\n"
       + "[x] [anyway] phase 1 OK\n")
putLog(connLog, ".1", "[x] [anyway] session start \(startOne) mode=exclude endpoint=vpn2.example.com\nprevious connection\n")
putLog(connLog, ".2", "[x] [anyway] session start \(startTwo) mode=exclude endpoint=vpn.example.com name=Office\nolder connection\n")
var helperText = "[\(year)-01-05 10:01:00] [anyway-helper] tunnel started pid=1 host=10.0.0.1 mode=include\n"
putLog(helpLog, "", helperText)
putLog(helpLog, ".1", "[\(year)-01-04 09:00:00] [anyway-helper] tunnel started pid=2 host=10.0.0.1 mode=exclude\nprevious session\n")
/// A sidebar row's title: no endpoint (it is in the tooltip).
func label(_ iso: String, _ ep: String?, index: Int = 1) -> String {
    let d = SessionLog.parseISO(iso)!
    return SessionLog.label(LogSessionInfo(index: index, url: connLog, start: d, startSource: .header, endpoint: ep),
                            withEndpoint: false)
}
func logsWindow() -> StatusWindowController {
    let c = StatusWindowController()
    c.snapshot = { .disconnected }
    c.connectionLogURL = { connLog }
    c.helperLogURL = helpLog
    c.requestInputs = {}
    return c
}
/// Clicks a session row in the sidebar, as a person would.
func click(_ c: StatusWindowController, _ t: LogType, _ index: Int) {
    let o = c.logSidebar!
    for r in 0..<o.numberOfRows {
        if let n = o.item(atRow: r) as? LogSidebarSource.Node, n.type == t, n.session?.index == index {
            o.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        }
    }
    pump(0.2)
}
/// The sidebar's rows, top to bottom, as they read.
func sidebarRows(_ c: StatusWindowController) -> [String] {
    let o = c.logSidebar!
    return (0..<o.numberOfRows).compactMap { r in
        (o.view(atColumn: 0, row: r, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
    }
}
let lwc = logsWindow()
lwc.show(tab: "Logs")
lwc.window!.orderFrontRegardless()
lwc.refresh()
pump(0.3)
let sb = lwc.logSidebar!
check(sb.style != .sourceList && sb.headerView == nil && sb.rowHeight == 22 && sb.window === lwc.window
      && !sb.isHiddenOrHasHiddenAncestor && sb.enclosingScrollView?.borderType == .bezelBorder,
      "the Logs tab has a sidebar styled as Settings' profile list: plain, bordered, 22 pt rows")
check((0..<sb.numberOfRows).allSatisfy { !sb.isExpandable(sb.item(atRow: $0)) }, "no disclosure triangles")
check(!allViews(lwc.window!.contentView!).contains { $0 is NSPopUpButton }, "no pop-ups on the Logs tab")
let connRows = lwc.sessionTitles(.connection)
eq2(sidebarRows(lwc), ["Connection"] + connRows + ["Privileged helper"] + lwc.sessionTitles(.helper),
    "groups are the types, each with its sessions under it")
eq2(connRows, [label(startNow, "Office", index: 0), label(startOne, "vpn2.example.com"), label(startTwo, "Office")],
    "Connection's sessions by start, newest first")
check(connRows[0].hasPrefix("Jan 5 ") && connRows[0].hasSuffix(" (Current)") && !connRows[0].contains("·"),
      "the current session reads <date> (Current), no endpoint in the row: \(connRows[0])")
let groupRow = (0..<sb.numberOfRows).first { (sb.item(atRow: $0) as? LogSidebarSource.Node)?.session == nil }!
let heading = (sb.view(atColumn: 0, row: groupRow, makeIfNecessary: true) as? NSTableCellView)?.textField
check(sb.delegate?.outlineView?(sb, shouldSelectItem: sb.item(atRow: groupRow)!) == false
      && heading?.textColor == .secondaryLabelColor,
      "heading rows are secondary text and can't be picked")
let tip = (sb.view(atColumn: 0, row: 2, makeIfNecessary: true) as? NSTableCellView)?.toolTip ?? ""
check(tip.hasPrefix("Started ") && tip.hasSuffix(" · vpn2.example.com"), "the endpoint is in the row's tooltip: \(tip)")
check(lwc.selectedLog == "Connection" && lwc.selectedSession == 0 && lwc.logView.string.contains("phase 1 OK")
      && lwc.selectedSessionTitle == connRows[0], "nothing saved: Connection, Current, and its row is selected")
click(lwc, .connection, 1)
check(lwc.selectedSession == 1 && lwc.logView.string.contains("previous connection"), "session 1: the .1 file")
eq2(UserDefaults.standard.integer(forKey: "StatusLastLogSession"), 1, "the session is saved")
eq2(lwc.consoleFile?.path, connLog.path + ".1", "Open in Console opens the picked file")
click(lwc, .connection, 2)
check(lwc.logView.string.contains("older connection"), "session 2: the .2 file")
click(lwc, .helper, 0)
check(lwc.selectedLogType == .helper && lwc.selectedSession == 0 && lwc.logView.string == helperText,
      "a click on the helper's Current shows it")
eq2(UserDefaults.standard.string(forKey: "StatusLastLogType"), "helper", "the type is saved in the app's defaults")
let helpRows = lwc.sessionTitles(.helper)
eq2(helpRows.count, 2, "the helper has Current and the one .1 there is")
check(helpRows[0].hasPrefix("Jan 5 ") && helpRows[0].hasSuffix(" (Current)") && !helpRows[0].contains("·"),
      "the helper's current session: <date> (Current)")
check(helpRows[1].hasPrefix("Jan 4 ") && !helpRows[1].contains("·"),
      "the helper's session: its tunnel started time (\(helpRows[1]))")
helperText += "[\(year)-01-05 10:02:00] [anyway-helper] tunnel stopped\n"
putLog(helpLog, "", helperText)
lwc.refresh()
pump(0.2)
let visible = lwc.logView.visibleRect
check(lwc.logView.string == helperText && visible.maxY >= lwc.logView.bounds.maxY - 1,
      "a refresh shows the new line, scrolled to the end")
lwc.show(session: 1)
check(lwc.logView.string.contains("previous session") && lwc.selectedSession == 1, "the helper's session 1: its .1 file")
eq2(lwc.consoleFile?.path, helpLog.path + ".1", "Open in Console: the helper's .1")
// The .1 goes away (another app's cleanup): the list follows, and Current is shown.
dropLog(helpLog, ".1")
lwc.refresh()
pump(0.2)
check(lwc.sessionTitles(.helper).count == 1 && lwc.sessionTitles(.helper)[0].hasSuffix(" (Current)")
      && lwc.selectedSession == 0 && lwc.logView.string == helperText,
      "a session whose file is gone: back to Current")
putLog(helpLog, ".1", "[\(year)-01-04 09:00:00] [anyway-helper] tunnel started pid=2 host=10.0.0.1 mode=exclude\nprevious session\n")
lwc.show(session: 1)
lwc.show(log: "no such log")
eq2(lwc.selectedLog, "Privileged helper", "an unknown type is ignored")
lwc.show(session: 2)
eq2(lwc.selectedSession, 1, "a session there is no file for is ignored")
lwc.window!.close()
let lwc2 = logsWindow()
lwc2.show(tab: "Logs")
lwc2.window!.orderFrontRegardless()
lwc2.refresh()
pump(0.3)
check(lwc2.selectedLog == "Privileged helper" && lwc2.selectedSession == 1 && lwc2.logView.string.contains("previous session"),
      "a new Status window opens on the remembered type and session")
lwc2.show(log: "Connection")
check(lwc2.logView.string.contains("phase 1 OK") && lwc2.selectedSession == 0, "back to Connection: its Current")
dropLog(connLog, "")
lwc2.refresh()
pump(0.2)
check(lwc2.logView.string == StatusWindowController.noLogText && lwc2.consoleFile == nil,
      "no current file: the empty state, and Open in Console has no file")
lwc2.window!.close()
for k in ["StatusLastLogType", "StatusLastLogSession"] { UserDefaults.standard.removeObject(forKey: k) }
UserDefaults.standard.set("Previous helper session", forKey: "StatusLastLog")
var carried = StatusWindowController.savedLogChoice()
check(carried.0 == .helper && carried.1 == 1, "the older Previous helper session choice carries over as helper, session 1")
UserDefaults.standard.set("Bogus", forKey: "StatusLastLog")
carried = StatusWindowController.savedLogChoice()
check(carried.0 == .connection && carried.1 == 0, "an unknown saved log falls back to Connection, Current")
UserDefaults.standard.set("helper", forKey: "StatusLastLogType")
UserDefaults.standard.set(7, forKey: "StatusLastLogSession")
carried = StatusWindowController.savedLogChoice()
check(carried.0 == .helper && carried.1 == 0, "a saved session out of range: Current")
for k in ["StatusLastLog", "StatusLastLogType", "StatusLastLogSession"] { UserDefaults.standard.removeObject(forKey: k) }
print("== Status ▸ Logs: the pick across a rotation ==")
putLog(connLog, "", "[x] [anyway] session start \(startNow) mode=include endpoint=vpn.example.com name=Office\n[x] now connection\n")
putLog(connLog, ".1", "[x] [anyway] session start \(startOne) mode=exclude endpoint=vpn2.example.com\nprevious connection\n")
putLog(connLog, ".2", "[x] [anyway] session start \(startTwo) mode=exclude endpoint=vpn.example.com name=Office\nolder connection\n")
// A connect, as VPNRunner.startSessionLog does it: rotate, then the new header.
func connect(_ iso: String, _ body: String) {
    check(SessionLog.rotate(connLog) == nil, "rotated for \(iso)")
    putLog(connLog, "", "[x] [anyway] session start \(iso) mode=include endpoint=sg.example.com name=Singapore, SG\n\(body)\n")
}
let startNew = "\(year)-01-06T03:16:00Z", startNewer = "\(year)-01-07T04:00:00Z", startNewest = "\(year)-01-08T05:00:00Z"
let rotwc = logsWindow()
rotwc.show(tab: "Logs")
rotwc.window!.orderFrontRegardless()
rotwc.refresh()
pump(0.3)
rotwc.show(session: 1)
check(rotwc.selectedSession == 1 && rotwc.logView.string.contains("previous connection"), "reading session 1 (\(startOne))")
connect(startNew, "new connection")
rotwc.refresh()
pump(0.2)
check(rotwc.selectedSession == 2 && rotwc.logView.string.contains("previous connection")
      && rotwc.selectedSessionTitle == label(startOne, "vpn2.example.com"),
      "after a connect the same session stays picked, now as .2")
eq2(UserDefaults.standard.integer(forKey: "StatusLastLogSession"), 2, "and its new number is saved")
eq2(rotwc.sessionTitles(.connection)[0], label(startNew, "Singapore, SG", index: 0), "the newest file is the one marked Current")
check(rotwc.sessionTitles(.connection)[0].hasSuffix(" (Current)"), "as <date> (Current)")
connect(startNewer, "newer connection")
rotwc.refresh()
pump(0.2)
check(rotwc.selectedSession == 0 && rotwc.logView.string.contains("newer connection"),
      "the picked session rotated out: back to Current, the newest file")
eq2(UserDefaults.standard.integer(forKey: "StatusLastLogSession"), 0, "and Current is saved")
connect(startNewest, "newest connection")
rotwc.refresh()
pump(0.2)
check(rotwc.selectedSession == 0 && rotwc.logView.string.contains("newest connection")
      && rotwc.selectedSessionTitle == label(startNewest, "Singapore, SG", index: 0),
      "Current follows the newest file across a connect")
eq2(rotwc.sessionTitles(.connection).count, 3, "still Current and the two before")
rotwc.window!.close()
for k in ["StatusLastLog", "StatusLastLogType", "StatusLastLogSession"] { UserDefaults.standard.removeObject(forKey: k) }
try? FileManager.default.removeItem(atPath: logDir)
// The removed System proxy option's saved state: put back once at launch through the
// one restore path, here a seam (never the real prompt or the Mac's settings), in a
// private defaults suite.
print("== System proxy: the old setting put back once ==")
let spSuite = "anyway-window-keys-system-proxy"
UserDefaults().removePersistentDomain(forName: spSuite)
let spDefaults = UserDefaults(suiteName: spSuite)!
var spCalls: [[String: Any]] = []
func spRun(_ answer: SystemProxyRestore.Failure? = nil) -> SystemProxyRestore.Outcome {
    SystemProxyRestore.run(defaults: spDefaults) { saved in
        spCalls.append(saved)
        if let answer { throw answer }
    }
}
eq2(SystemProxyRestore.restoreKey, "SystemProxyRestore", "the old option's UserDefaults key")
eq2(spRun(), .nothingSaved, "nothing saved: nothing done")
check(spCalls.isEmpty, "and no prompt")
spDefaults.set([String: Any](), forKey: SystemProxyRestore.restoreKey)
eq2(spRun(), .nothingSaved, "an empty saved state: nothing to put back")
check(spCalls.isEmpty && spDefaults.object(forKey: SystemProxyRestore.restoreKey) == nil, "no prompt, and the empty state deleted")
let spSaved: [String: Any] = ["ABC-123": ["name": "Wi-Fi", "enable": 0, "url": "http://wpad.example/proxy.pac"]]
spDefaults.set(spSaved, forKey: SystemProxyRestore.restoreKey)
eq2(spRun(.cancelled), .kept("the administrator prompt was cancelled"), "prompt cancelled: kept, with the reason")
check(spCalls.count == 1 && (spCalls[0]["ABC-123"] as? [String: Any])?["name"] as? String == "Wi-Fi",
      "the saved values were handed to the restore")
check(spDefaults.dictionary(forKey: SystemProxyRestore.restoreKey) != nil, "the state is kept for the next launch")
check(SystemProxyRestore.keptText("the administrator prompt was cancelled").contains("cancelled")
      && SystemProxyRestore.keptText("x").contains("next launch"), "the notification says why and that it asks again")
eq2(spRun(.failed("the settings couldn't be changed")), .kept("the settings couldn't be changed"), "a failed write: kept too")
eq2(spRun(), .restored, "the next launch: restored")
check(spCalls.count == 3 && spDefaults.object(forKey: SystemProxyRestore.restoreKey) == nil, "and the state deleted")
eq2(spRun(), .nothingSaved, "the launch after: nothing to do")
eq2(spCalls.count, 3, "so it was restored exactly once")
UserDefaults().removePersistentDomain(forName: spSuite)
print("== RESULT: \(passed) passed, \(failed) failed ==")
exit(failed == 0 ? 0 : 1)
