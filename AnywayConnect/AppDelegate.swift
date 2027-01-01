import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var state: VPNState = .disconnected
    var busy = false
    var pollTimer: Timer?
    var settingsWC: SettingsWindowController?
    var statusWC: StatusWindowController?

    var lastEndpointKey: String?
    /// Endpoint a connect is currently heading for, so the menu can mark *which* one
    /// is in progress. `busy` cannot answer that: it is also true while disconnecting,
    /// when nothing is being connected to at all.
    var connectingKey: String?
    /// The profile that connect runs in, set and cleared with `connectingKey`; nil
    /// only when idle or during a plain switch's disconnect half. A reconnect names the session's own profile, which
    /// need not be active even when the active one holds the same endpoint key.
    var connectingProfileID: String?
    var reconnectAttempts = 0
    var userInitiatedDisconnect = false
    private var busyWatchdog: Timer?
    /// What connects, disconnects, switches and reconnects call on the tunnel.
    var runner: SessionRunner = VPNRunner.shared
    /// The profile the connected session was started with, from its live record;
    /// read on each refresh while connected, nil otherwise. Reconnect uses it.
    private(set) var sessionProfileID: String?

    /// The "Public IP" row. Created at launch, not lazily, so its idea of whether the
    /// setting is on starts from the config as loaded rather than from whenever the
    /// menu was first built.
    var publicIP: PublicIPMonitor!

    /// Whether this build updates at all, from its Info.plist. Decides the menu row on
    /// its own, so a development build never shows it whatever the updater says.
    let updateDecision = UpdaterPolicy.decide(Bundle.main.infoDictionary ?? [:])
    var updater: AppUpdater?
    /// The local socket the anyway-mcp helper talks to. Listens only while Settings ▸
    /// AI Assistants ▸ "Allow AI assistants…" is on.
    var mcpServer: MCPServer?
    /// Which AI assistant hosts the user allowed or declined. Shared by the server and
    /// the AI Assistants tab.
    var mcpApprovals: MCPHostApprovals?
    /// The last connect's failure, shown in the menu until the next attempt; nil after a
    /// success or a disconnect.
    var lastConnectFailure: String? { didSet { if lastConnectFailure != oldValue { rebuildMenu() } } }
    /// Asks once per new build to refresh stale root-owned files; see SupportFileRefresh.
    var supportRefresh: SupportFileRefresh.Coordinator?
    /// The Local VPN proxy. Listens only while the active profile's switch is on;
    /// see syncProxy().
    let localProxy = LocalVPNProxy()
    /// The Status window's Traffic row: the tunnel's counters and speed between refreshes.
    let trafficMeter = TunnelTrafficMeter()
    /// The route wrapper's session file for the tunnel that is up, read on each
    /// status poll; nil while disconnected or when the file is missing or unreadable.
    private var splitSession: SplitSession?
    /// The session the route-owner-down or "domain routing isn't running" notification
    /// was last shown for, so each tunnel says it once rather than on every poll.
    private var dnsrouteNotifiedPID: Int32?
    /// The session's route owner didn't start or confirm (session `route_owner down`):
    /// none of the list's routes, static or domain, are in place.
    static let routeOwnerDownText = "Your routing list isn't applied — see Status"
    /// Finds the row in a menu that is already open, so a lookup landing while the
    /// user is looking at it updates in place.
    /// The first public IP row's tag; a second row (split routing) is this + 1.
    static let publicIPTag = 0x1919
    /// "Status…" is ⌘I: the Mac's key for an info or inspector window (Get Info,
    /// Show Inspector), a single letter like the menu's ⌘R, ⌘D, ⌘, and ⌘Q, and not
    /// already used by any of them. ⌘S reads as Save.
    static let statusKey = "i"
    /// "Reconnect" is ⇧⌘D: Disconnect's key with Shift, since a reconnect is a
    /// disconnect and a connect in a row, the way ⇧⌘Z (Redo) and ⇧⌘S (Save As) are
    /// the related action of the unshifted key. Not ⌘R, which is Refresh status.
    /// The connected gateway's row: labelled, like every other informational row, and
    /// with a server on a network line rather than "network", whose globe-like grid
    /// read as one more public IP row beside the globe there.
    static let gatewaySymbol = "externaldrive.connected.to.line.below"
    static func gatewayTitle(_ host: String) -> String { "Gateway: \(host)" }
    /// The menu's row for the last failed connect: one line, the full text in its tooltip.
    static func connectFailedTitle(_ message: String) -> String {
        let line = message.split(separator: "\n").first.map(String.init) ?? message
        return "Connect failed: " + (line.count > 60 ? String(line.prefix(59)) + "…" : line)
    }
    static let reconnectKey = "d"
    static let reconnectModifiers: NSEvent.ModifierFlags = [.command, .shift]
    /// The top-level menu on screen, if any. Not necessarily `statusItem.menu`, which a
    /// connect or disconnect completing replaces while the menu is open. Weak: AppKit
    /// holds the menu while it is open.
    private weak var openMenu: NSMenu?
    /// Live split-tunnel updates: when to evaluate (debounce, the connect-complete
    /// trigger, one at a time, the single retry, the forced resend after a lost route
    /// owner) is LiveSplitScheduler's; this class only supplies the Timer and the
    /// evaluation.
    private lazy var liveSplit = LiveSplitScheduler(
        schedule: { delay, block in
            let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in block() }
            return { timer.invalidate() }
        },
        evaluate: { [weak self] force, done in
            guard let self else { return done(false) }
            self.evaluateLiveSplit(force: force, done: done)
        })
    private let liveSplitQueue = DispatchQueue(label: "com.kairyu.anywayconnect.live-split")
    /// What Settings ▸ Profiles ▸ Routing says about the last change to the session's
    /// profile: why it isn't live, or that it was applied. nil when there is nothing
    /// to say or no session.
    private(set) var liveNote: (profileID: String, text: String)?
    /// Saved config changes and the last evaluation's outcome, for the MCP routing
    /// tools: how a write knows when its own change has been evaluated.
    private(set) var liveLog = LiveOutcomeLog()
    /// What the Status window and the Routing tab's per-entry status read about the
    /// connected session: files the root side writes 0644, the live record, the kernel
    /// routing table and the log's pre-route lines. nil while disconnected.
    private(set) var routingInputs: RoutingLiveInputs?
    /// Its own queue, not liveSplitQueue: an update holds that one for seconds, and the
    /// status shown meanwhile should still move.
    private let routingInputsQueue = DispatchQueue(label: "com.kairyu.anywayconnect.routing-inputs",
                                                   qos: .utility)
    /// One read at a time; a request while one runs is folded into one more read.
    private var routingInputsReading = false
    private var routingInputsAgain = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // An accessory app shows no menu bar, but AppKit still routes ⌘X/⌘C/⌘V/⌘A/⌘Z
        // through NSApp.mainMenu's key equivalents. Without an Edit menu there, those
        // shortcuts do nothing in Settings' text fields and table cells, while the
        // right-click menu still works, which is how this was noticed.
        NSApp.mainMenu = Self.hiddenMainMenu()

        // Enforced here, not in main.swift, because a redundant launch now asks the user
        // what to do — and NSAlert cannot present until AppKit has finished launching.
        // A duplicate does a little needless AppKit setup before exiting, which is a
        // cheap price for a dialog that actually appears.
        if !SingleInstance.acquire() {
            switch SingleInstance.askUserWhatToDo() {
            case .showSettings:
                SingleInstance.handOffToRunningInstance()
                exit(0)
            case .cancel:
                exit(0)
            case .restart:
                guard SingleInstance.replaceRunningInstance() else {
                    SingleInstance.reportRestartFailure()
                    exit(1)
                }
                // Took the lock from the old copy; carry on and set up normally.
            }
        }

        // Set before anything can show an alert or a Dock icon, since all of them read
        // this. Without it the bundle has no icon and macOS supplies its generic one.
        NSApp.applicationIconImage = AppIcon.standard

        resolveWrapperPaths()
        // After the single-instance block, so a redundant launch that exits never
        // starts an updater. Builds that don't update create no Sparkle controller.
        UserNotifier.shared.start()
        updater = AppUpdater(isBusy: { [weak self] in self?.busy ?? false })
        supportRefresh = SupportFileRefresh.Coordinator(
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            updatesEnabled: updateDecision == .enabled,
            present: { action, answer in
                // The user has just chosen Install and Relaunch, so focus is expected.
                NSApp.activate()
                let r = SupportFileRefresh.makeAlert(for: action).runModal()
                answer(r == .alertFirstButtonReturn)
            })
        supportRefresh?.checkAfterLaunch(isBusy: { [weak self] in self?.busy ?? false })
        // With split routing a lookup asks for both addresses, each over its own
        // interface (PublicIPPlan); the plan is read off the main thread, from the
        // session file and the kernel's routes, when the lookup starts.
        publicIP = PublicIPMonitor(
            isEnabled: { ConfigStore.shared.config.general.menubar.showPublicIP },
            fetcher: { [weak self] done in
                var connected = false
                if case .connected = self?.state { connected = true }
                let runner = VPNRunner.shared
                DispatchQueue.global(qos: .utility).async {
                    var plan = PublicIPPlan.single
                    if connected, let session = ServerRoutes.loadSession(), splitSessionIsLive(session.vpnpid) {
                        plan = PublicIPPlan.make(session: session, record: runner.loadLiveRecord(),
                                                 kernel: KernelRoutes.read())
                    }
                    PublicIPReading.lookup(plan: plan, fetch: PublicIPLookup.fetch(route:completion:),
                                           completion: done)
                }
            })
        publicIP.onChange = { [weak self] in self?.publicIPDidChange() }
        // Settings writes the checkbox through ConfigStore; listening here catches the
        // change wherever it came from, so switching on looks up straight away and
        // either way adds or removes the row without waiting for the poll.
        NotificationCenter.default.addObserver(
            self, selector: #selector(configDidChange),
            name: ConfigStore.didChangeNotification, object: nil)
        discardOffScreenStatusItemPosition()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // The whole UI is this one icon: if it never becomes visible the app is running
        // and unreachable, with no way back short of `killall`. So say enough in the
        // log to tell "no image" apart from "placed off-screen" without guesswork.
        statusItem.isVisible = true
        refresh()
        // Status changes rebuild the menu, whose proxy row reports them. Async on the
        // main queue, so never before the status item exists.
        localProxy.onStatusChange = { [weak self] _ in self?.rebuildMenu() }
        // One line per connection decided, rate-limited, in the connection log.
        localProxy.onLog = { line in VPNRunner.shared.appendProxyLog(line) }
        syncProxy()
        restoreOldSystemProxy()
        // After refresh(), not before: refresh() is what installs the image, so logging
        // any earlier always reports image=false and says nothing.
        // Checked once, late. The frame is zero-height at launch and macOS can take a
        // couple of seconds to assign a slot — measured landing at ~3s in a test — so an
        // earlier look reports a problem that isn't there yet.
        schedulePlacementCheck(in: 6, attempt: 1)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in self?.refresh() }

        // A second launch hands off to us rather than starting a rival instance.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showSettingsOnRelaunch),
            name: SingleInstance.showSettingsNotification, object: nil)

        // The usual way in when the icon is missing. Double-clicking the app does NOT
        // start a second process — macOS sends this event to the copy already running —
        // so without a handler here a re-launch does nothing whatsoever, which is exactly
        // what it appeared to do. The obvious hook, applicationShouldHandleReopen, is
        // never called for an accessory app; only the raw event arrives. Installing this
        // replaces AppKit's own handler, which is fine: all it would have done is call
        // that uncalled delegate method and unhide windows this app does not have.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleReopenEvent(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEReopenApplication))

        // Last, once publicIP and the observers exist, so an MCP request can never meet
        // a half-launched app. No socket is created while the setting is off.
        // The approvals file sits beside the socket. Without an identity the server never
        // listens; without a home the answers are kept in memory for this run only.
        var store: MCPPermissionStore?
        if let id = MCPIdentity.appSide(currentCodeIdentity()) {
            if let home = MCPPaths.passwdHome() {
                store = MCPPermissionStore(path: MCPPaths.permissionStorePath(appIdentifier: id.base, home: home),
                                           legacyPath: MCPPaths.approvalStorePath(appIdentifier: id.base, home: home))
            } else {
                NSLog("AnywayConnect MCP: no home directory; approvals are kept in memory only")
            }
        }
        let approvals = MCPHostApprovals(store: store, prompt: MCPApprovalPanelPrompt())
        mcpApprovals = approvals
        mcpServer = MCPServer(control: self, isEnabled: { ConfigStore.shared.config.general.mcpEnabled },
                              approvals: approvals)
        mcpServer?.sync()
    }

    /// Guards against stacking one alert per impatient double-click.
    private var reopenPromptShowing = false

    /// Answer a re-launch — the only route back in once the icon is not visible.
    ///
    /// Deferred to the next turn of the main loop rather than run inline: an Apple Event
    /// handler must return promptly, and a modal alert holds the main thread for as long
    /// as the user takes to read it, which would leave the launch waiting on a reply.
    @objc private func handleReopenEvent(_ event: NSAppleEventDescriptor,
                                         withReply reply: NSAppleEventDescriptor) {
        // In Dock fallback the app is plainly visible and clicking its icon sends this
        // event, so an "already running" dialog would be both obvious and in the way.
        // Go straight to Settings, which is what clicking a Dock icon should do.
        if dockFallbackEngaged {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
            return
        }
        guard !reopenPromptShowing else { return }
        reopenPromptShowing = true
        DispatchQueue.main.async { [weak self] in
            defer { self?.reopenPromptShowing = false }
            switch SingleInstance.askWhatToDoOnReopen() {
            case .showSettings: self?.openSettings()
            case .quit:         NSApp.terminate(nil)
            case .cancel:       break
            }
        }
    }

    /// Drop a remembered menu-bar position that no longer lands on any display.
    ///
    /// macOS saves where a status item was dragged to under "NSStatusItem Preferred
    /// Position …". That coordinate is in the whole-desktop space, so unplugging a
    /// display can leave it pointing at empty air — and the item is then placed where
    /// nobody can see it, with the app apparently running but unreachable. Observed
    /// exactly that: a saved position of 5596 on a desktop that only reached ~3331,
    /// after a third monitor was removed.
    ///
    /// The key is Apple's, not ours, so treat it as advisory: only ever delete it, and
    /// only when it is clearly outside every screen. Losing a remembered position
    /// costs the user nothing — macOS just picks a spot again.
    private func discardOffScreenStatusItemPosition() {
        let span = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
        guard !span.isNull else { return }
        let defaults = UserDefaults.standard
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix("NSStatusItem Preferred Position") {
            guard let x = (value as? NSNumber)?.doubleValue else { continue }
            // A little slack: the saved value is the item's leading edge, and the menu
            // bar's usable width is slightly less than the screen union.
            if x < span.minX - 64 || x > span.maxX + 64 {
                NSLog("AnywayConnect: discarding stale menu-bar position \(x) for '\(key)' "
                    + "— outside the current display span \(span.minX)...\(span.maxX)")
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// Why the icon may be unusable. Kept as distinct cases because "no image" is our
    /// bug and "placed off-screen" is macOS's decision, and the two were once
    /// indistinguishable in the log — which cost an hour of looking in the wrong place.
    private enum Placement {
        case ok
        case noButton
        case noImage
        case notYetLaidOut
        case offScreen(NSRect)
    }

    private func statusItemPlacement() -> Placement {
        guard let button = statusItem.button else { return .noButton }
        guard button.image != nil else { return .noImage }
        // A zero-height frame only means layout has not happened yet, which is normal
        // during launch — not something to conclude anything from.
        guard let frame = button.window?.frame, frame.height > 0 else { return .notYetLaidOut }
        if NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) { return .ok }
        return .offScreen(frame)
    }

    private func schedulePlacementCheck(in seconds: TimeInterval, attempt: Int) {
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.verifyStatusItemPlacement(attempt: attempt)
        }
    }

    /// Make sure the one piece of UI this app has is actually reachable, and do something
    /// about it when it is not.
    ///
    /// Ordered cheapest-first: ask again if layout is simply not finished, then tear the
    /// item down and build it again (which asks macOS for a slot afresh and costs
    /// nothing), and only then fall back to a Dock icon. Recreating is worth a try
    /// because the placement is decided once, when the item is created.
    ///
    /// The off-screen case is worth all this because it is real and external: observed
    /// parked at {0, -22}, the window's top edge exactly at the bottom of the primary
    /// display, while the item reported its image set and isVisible true throughout — so
    /// nothing in the app's own state hinted at it. Ruled out, each by test: the icon
    /// itself (it renders correctly), isVisible, item creation, the delegate lifecycle,
    /// disk space, the saved "NSStatusItem Preferred Position" (absent, valid and deleted
    /// all behave alike), menu bar capacity, Control Center's state, and the launch
    /// method. A standalone harness places items correctly on this machine in every one
    /// of those configurations, and the state appears to be keyed to the bundle
    /// identifier. No cause is claimed here: an earlier version blamed a full menu bar,
    /// which later evidence disproved.
    private func verifyStatusItemPlacement(attempt: Int) {
        switch statusItemPlacement() {
        case .ok:
            return

        case .noButton:
            NSLog("AnywayConnect: status item has NO button — the icon cannot appear")
            engageDockFallback(reason: "macOS did not give the menu bar item a button.")

        case .noImage:
            NSLog("AnywayConnect: status item has no image — it will be zero-width")
            engageDockFallback(reason: "The menu bar icon has no image, so it has no width.")

        case .notYetLaidOut:
            // Give layout more time rather than treating "not yet" as "never".
            guard attempt < 4 else { return }
            schedulePlacementCheck(in: 4, attempt: attempt + 1)

        case .offScreen(let frame):
            if attempt == 1 {
                NSLog("AnywayConnect: menu bar icon parked at \(NSStringFromRect(frame)) "
                    + "— discarding any saved position and recreating the item")
                reinstallStatusItem()
                schedulePlacementCheck(in: 5, attempt: 2)
                return
            }
            NSLog("AnywayConnect: the menu bar icon was not placed on any screen "
                + "(\(NSStringFromRect(frame))). macOS decides this, and the cause is not "
                + "known: it has been reproduced with a free disk, with and without a saved "
                + "position, after freeing menu bar space, and after restarting Control "
                + "Center. Falling back to a Dock icon so the app stays usable.")
            engageDockFallback(reason: "macOS placed the menu bar icon off-screen, "
                + "at \(Int(frame.origin.x)), \(Int(frame.origin.y)).")
        }
    }

    /// Rebuild the status item from scratch, first dropping any remembered position.
    private func reinstallStatusItem() {
        NSStatusBar.system.removeStatusItem(statusItem)
        discardOffScreenStatusItemPosition()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = true
        // refresh() is what installs the image and the menu, so the new item is only
        // complete after it runs.
        refresh()
    }

    private var dockFallbackEngaged = false

    /// Become an ordinary app so the user can still work when the icon is missing.
    ///
    /// This exists because the menu bar icon is the *entire* interface: Settings has no
    /// connect or disconnect controls, deliberately, since the menu was always meant to
    /// carry them. With the icon unplaced the tunnel could not be started, stopped, or
    /// even the app quit — a running process with no way in. A Dock icon restores all of
    /// it: the same menu appears on right-click, and a menu bar of our own gives ⌘Q back.
    ///
    /// A last resort, not a preference: the app is an accessory by design, and this
    /// changes its whole character, so it only ever happens after a placement retry has
    /// already failed.
    private func engageDockFallback(reason: String) {
        guard !dockFallbackEngaged else { return }
        dockFallbackEngaged = true
        NSLog("AnywayConnect: engaging Dock fallback — \(reason)")

        NSApp.setActivationPolicy(.regular)
        installFallbackMainMenu()

        // Told once, plainly. Without this the app silently changes shape and the user is
        // left to work out why a menu bar app is suddenly in the Dock.
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "AnywayConnect is in the Dock"
        alert.informativeText = """
            \(reason)

            So that you can still connect and disconnect, AnywayConnect is showing a Dock \
            icon instead. Click it — or use the AnywayConnect menu — to reach everything \
            the menu bar icon would have offered.
            """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// A menu bar of our own, holding the same menu as the status item.
    private func installFallbackMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        // AppKit titles the first menu from the bundle name, so this needs no title of
        // its own. Reusing buildMenu() means the Dock route can never drift from the
        // menu bar route.
        appItem.submenu = buildMenu()
        main.addItem(appItem)
        main.addItem(Self.fileMenuItem())
        main.addItem(Self.editMenuItem())
        NSApp.mainMenu = main
    }

    /// The menu bar an accessory app never shows: an empty app menu, then File and
    /// Edit, so ⌘W and the standard editing shortcuts reach the key window and the
    /// first responder.
    static func hiddenMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        main.addItem(appItem)
        main.addItem(fileMenuItem())
        main.addItem(editMenuItem())
        return main
    }

    /// File ▸ Close (⌘W). A window's ⌘W is a main-menu key equivalent; without this
    /// item nothing answers it, so the Status and Settings windows didn't close. The
    /// nil target sends performClose(_:) to the key window, which closes it as its
    /// close button does (windowWillClose runs, timers stop).
    static func fileMenuItem() -> NSMenuItem {
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let item = NSMenuItem()
        item.submenu = file
        return item
    }

    /// The standard Edit menu. Each item targets the first responder (nil target), so
    /// whichever field or table cell is being edited handles it, as in any Mac app.
    static func editMenuItem() -> NSMenuItem {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        return item
    }

    /// The same menu again, for right-click (or press-and-hold) on the Dock icon.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        buildMenu()
    }

    @objc func showSettingsOnRelaunch() {
        openSettings()
    }

    @objc private func configDidChange() {
        if publicIP.syncSetting() { rebuildMenu() }
        // Creates or removes the MCP socket when that setting changed; otherwise nothing.
        mcpServer?.sync()
        // Profile switches arrive here too: setActiveProfile writes the config.
        syncProxy()
        liveLog.configChanged()
        liveSplit.listChanged()
        // A saved edit is pending from now on, before the evaluation ~1 s later.
        settingsWC?.profiles.refreshLiveNote()
    }

    // MARK: - Live split updates

    /// Works out whether the session's profile now asks for something the running VPN
    /// doesn't have, and sends it. The reads and the update run off the main thread:
    /// the transport check can cost an XPC round trip or a sudo, the update seconds.
    /// `force` sends the list even when it is unchanged (a lost route owner). `done`
    /// is called on the main thread on every path, with whether one more try later can
    /// succeed; LiveSplitScheduler counts on it to start the next evaluation.
    private func evaluateLiveSplit(force: Bool, done: @escaping (_ retry: Bool) -> Void) {
        guard case .connected = state, !busy else { setLiveNote(nil); done(false); return }
        let config = ConfigStore.shared.config
        let seq = liveLog.changeSeq
        let previous = liveNote
        let runner = VPNRunner.shared
        liveSplitQueue.async { [weak self] in
            let record = runner.loadLiveRecord()
            let session = ServerRoutes.loadSession()
            let supportCurrent = PrivilegedInstaller.splitTunnelSupportCurrent()
            let transportLive = runner.liveTransportAvailable()
            // The session's own profile, which need not be the active one. Without a
            // record there is no telling which it was, so the notice goes on the
            // active profile.
            let profile: Profile?
            let noteID: String?
            if let record {
                profile = config.profiles.first { $0.id == record.profileID }
                noteID = record.profileID
            } else {
                profile = config.profiles.first { $0.id == config.activeProfileID }
                noteID = profile?.id
            }
            let decision = LiveSplit.decide(record: record, sessionMode: session?.mode, profile: profile,
                                            supportCurrent: supportCurrent, transportLive: transportLive,
                                            force: force)
            var note: (profileID: String, text: String)?
            var retry = false
            var applied: (ok: Bool, message: String)?
            var addedDomain = false
            switch decision {
            case .none:
                // Unchanged since the update that succeeded: still true, so it stays.
                if let previous, LiveSplit.isAppliedText(previous.text), previous.profileID == noteID,
                   session != nil, profile != nil {
                    note = previous
                }
            case .notice(let text):
                note = noteID.map { ($0, "⚠ " + text) }
            case .apply(let payload):
                addedDomain = LiveSplit.addsDomain(payload, record: record)
                let result = runner.applyLiveSplit(payload)
                applied = (result.ok, result.message)
                retry = !result.ok && LiveSplit.worthRetrying(result.message)
                note = noteID.map {
                    ($0, result.ok ? LiveSplit.appliedText(addedDomain: addedDomain)
                                   : LiveSplit.failedText(result.message))
                }
            }
            let outcome = LiveSplit.outcome(decision, result: applied, addedDomain: addedDomain, retry: retry,
                                            profileID: noteID,
                                            hasSession: session != nil, hasProfile: profile != nil,
                                            localNetwork: LiveSplit.localNetworkNotice(record: record, profile: profile))
            DispatchQueue.main.async {
                guard let self else { return done(false) }
                var connected = false
                if case .connected = self.state { connected = true }
                self.setLiveNote(connected ? note : nil)
                self.liveLog.evaluated(seq: seq, outcome, connected: connected)
                // An update changes the record and the kernel's routes.
                self.refreshRoutingInputs()
                done(retry)
            }
        }
    }

    private func setLiveNote(_ note: (profileID: String, text: String)?) {
        let changed = note?.profileID != liveNote?.profileID || note?.text != liveNote?.text
        liveNote = note
        if changed, settingsWC?.window?.isVisible == true { settingsWC?.profiles.refreshLiveNote() }
    }

    // MARK: - Routing status inputs

    /// The live-update view the Routing tab's per-entry status uses for `profileID`:
    /// the same answer get_routing gives, except while a connect runs, when only the
    /// profile being connected reads as pending (RoutingStatus.connectingView).
    func routingStatusView(profileID: String) -> MCPLiveStatus.Outcome {
        let config = ConfigStore.shared.config
        let profiles = config.profiles
        let view = MCPRoutingTools.liveView(mcpLiveStatus, profileID: profileID,
                                            profileName: { id in profiles.first { $0.id == id }?.name })
        guard busy else { return view }
        // Busy without a connect target is a disconnect: nothing is being applied.
        guard let key = connectingKey else { return RoutingStatus.disconnectingView(view) }
        // The endpoint is connected from the active profile when it holds it, as the
        // menu's endpoint items do.
        let target = Self.connectingTarget(key: key, profileID: connectingProfileID, profiles: profiles,
                                           activeProfileID: config.activeProfileID)
        return RoutingStatus.connectingView(view, connectingProfileID: target, profileID: profileID)
    }
    /// The profile a connect to `key` is being applied in: the one the connect named
    /// (a reconnect's session profile) while it holds the endpoint, otherwise the
    /// active profile when it holds it, as the menu's endpoint items connect, then any
    /// profile holding it.
    static func connectingTarget(key: String, profileID: String?, profiles: [Profile],
                                 activeProfileID: String) -> String? {
        let holding = { (p: Profile) in p.endpoints.contains { $0.key == key } }
        if let id = profileID, profiles.contains(where: { $0.id == id && holding($0) }) { return id }
        return (profiles.first { $0.id == activeProfileID && holding($0) } ?? profiles.first(where: holding))?.id
    }

    /// Reads everything RoutingLiveInputs holds off the main thread, then hands it to
    /// the Routing tab and the Status window. Does nothing while not connected. Only
    /// readable state: no new privileged read, and no DNS lookup (through the system
    /// resolver a lookup of a listed name adds the routes it would be measuring).
    func refreshRoutingInputs() {
        guard case .connected = state else { return }
        if routingInputsReading { routingInputsAgain = true; return }
        routingInputsReading = true
        let runner = VPNRunner.shared
        routingInputsQueue.async { [weak self] in
            let report = ServerRoutes.loadServerRoutes()
            let inputs = RoutingLiveInputs(
                record: runner.loadLiveRecord(),
                session: ServerRoutes.loadSession(),
                // A file left by a session that has gone describes nothing current.
                serverRoutes: report.flatMap { splitSessionIsLive($0.session.vpnpid) ? $0 : nil },
                ack: RouteOwnerAck.load(),
                kernel: KernelRoutes.read(),
                preRoute: PreRouteLog.addressCounts(Self.logTail(runner.logFile)),
                ownerAlive: RouteOwnerProbe.alive(),
                view: RouteViewReport.load())
            DispatchQueue.main.async {
                guard let self else { return }
                self.routingInputsReading = false
                // Disconnected while reading: the inputs describe a session that is gone.
                guard case .connected = self.state else { self.routingInputs = nil; return }
                self.routingInputs = inputs
                self.settingsWC?.profiles.refreshLiveNote()
                if self.statusWC?.window?.isVisible == true { self.statusWC?.refresh() }
                if self.routingInputsAgain {
                    self.routingInputsAgain = false
                    self.refreshRoutingInputs()
                }
            }
        }
    }

    /// The last 1 MiB of the log: the pre-route lines of a long session are recent,
    /// and each connect starts a new log file (SessionLog.rotate), so this is this session's.
    private static func logTail(_ url: URL, cap: UInt64 = 1 << 20) -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd() else { return "" }
        try? h.seek(toOffset: end > cap ? end - cap : 0)
        let data = (try? h.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Start, restart or stop the Local VPN proxy to match the active profile. The
    /// listener doesn't follow the tunnel: while the VPN is down it fails closed per
    /// connection instead.
    func syncProxy() {
        guard let p = ConfigStore.shared.activeProfile, p.lanAccess.localProxy.enabled else {
            localProxy.stop()
            return
        }
        let la = p.lanAccess
        // A snapshot, so the session threads never read the config. A rules edit takes
        // effect on the next connection, with no restart.
        localProxy.rules = ProxyRuleSet(la.localProxy)
        localProxy.start(port: la.localProxy.port)
    }

    /// The removed "System proxy" option's saved state, if any, put back once
    /// (SystemProxyRestore). Off the main thread: the administrator prompt blocks its
    /// caller. Asks only when there is something to restore.
    private func restoreOldSystemProxy() {
        guard UserDefaults.standard.object(forKey: SystemProxyRestore.restoreKey) != nil else { return }
        DispatchQueue.global(qos: .utility).async {
            let outcome = SystemProxyRestore.run()
            NSLog("AnywayConnect: old system proxy setting: \(outcome)")
            guard case .kept(let reason) = outcome else { return }
            DispatchQueue.main.async { [weak self] in self?.notify(SystemProxyRestore.keptText(reason)) }
        }
    }
    /// Remove the MCP socket file before exiting. A SIGTERM skips this; the next launch
    /// finds the stale file refusing connections and replaces it.
    func applicationWillTerminate(_ notification: Notification) {
        mcpServer?.stop()
        localProxy.stop()
    }

    /// A lookup landed. Retitle the row in place instead of swapping in a new menu
    /// underneath the user: in the attached menu, and in the one open on screen. They
    /// differ when a connect or disconnect completes with the menu open: its refresh()
    /// attaches a new menu while the old one stays on screen, and the lookup that
    /// follows would otherwise only reach the new one.
    ///
    /// The row count can change too (one address, or two with split routing): the
    /// second row is inserted under the first, or removed, in the same menus.
    private func publicIPDidChange() {
        var menus: [NSMenu] = []
        for m in [statusItem.menu, openMenu].compactMap({ $0 }) where !menus.contains(where: { $0 === m }) {
            menus.append(m)
        }
        for m in menus { Self.retitlePublicIPRows(in: m, publicIP.menuRows, image: Self.publicIPImage) }
        if dockFallbackEngaged { installFallbackMainMenu() }
    }

    /// The globe for the first public IP row (direct, or the only one), a shield for the
    /// VPN's second one with split routing.
    static func publicIPImage(_ index: Int) -> NSImage? {
        (index == 0 ? symbol("globe") : symbol("lock.shield")) ?? blankMark
    }

    /// Puts `rows` into the public IP rows of `menu` (tagged publicIPTag, +1), in
    /// place: retitles the rows there, inserts a missing second one under the first
    /// and removes one no longer wanted. A menu without the rows is left alone.
    static func retitlePublicIPRows(in menu: NSMenu, _ rows: [(title: String, toolTip: String?)],
                                    image: (Int) -> NSImage?) {
        guard let first = menu.item(withTag: publicIPTag) else { return }
        for (i, r) in rows.enumerated() {
            let item: NSMenuItem
            if let existing = menu.item(withTag: publicIPTag + i) {
                item = existing
            } else {
                item = NSMenuItem(title: r.title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                item.image = image(i)
                item.tag = publicIPTag + i
                if item.image != nil, item.responds(to: setPreferredImageVisibility) {
                    item.setValue(NSNumber(value: 1), forKey: "preferredImageVisibility")
                }
                menu.insertItem(item, at: menu.index(of: first) + i)
            }
            item.title = r.title
            item.toolTip = r.toolTip
        }
        var extra = rows.count
        while let item = menu.item(withTag: publicIPTag + extra) {
            menu.removeItem(item)
            extra += 1
        }
    }

    /// Flip the menu-bar name preference from the menu itself.
    ///
    /// Writes through ConfigStore rather than holding local state, so this and the
    /// checkbox in Settings are two views of one value and cannot disagree.
    @objc func toggleEndpointName() {
        ConfigStore.shared.update { c in
            c.general.menubar.showEndpointName.toggle()
        }
        updateButton()
        rebuildMenu()
    }

    func resolveWrapperPaths() {
        let fm = FileManager.default
        func find(_ name: String) -> String {
            if let r = Bundle.main.resourcePath {
                let p = (r as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: p) { return p }
            }
            return (NSHomeDirectory() as NSString).appendingPathComponent("anyway-connect/scripts/\(name)")
        }
        let b = ConfigStore.shared.config.general.externalBrowser
        VPNRunner.shared.browserWrapperPath = b.isEmpty ? find("open-browser.sh") : b
    }

    // MARK: - Icons

    /// Four states, not three: `busy` covers a connect AND a disconnect, and a caller
    /// that collapses them has to show one of the two a badge that names the other.
    /// `connectingKey` is what tells them apart — see its declaration.
    enum IconState { case disconnected, connecting, disconnecting, connected }
    func stateForIcon() -> IconState {
        if busy { return connectingKey != nil ? .connecting : .disconnecting }
        if case .connected = state { return .connected }
        return .disconnected
    }

    // Every state is the same globe with a badge in the same corner, so only the
    // badge changes and the item never shifts. Three things were wrong before:
    //
    //  - The lock was drawn overlapping the globe's own strokes, so two outline
    //    glyphs interleaved and neither read clearly. It is now knocked out of the
    //    globe, which is how the system's own badged symbols stay legible.
    //  - "globe.badge.chevron.backward" puts its badge bottom-LEFT, so connecting
    //    and connected badged opposite corners.
    //  - The canvases differed (16x16 vs 18x16), moving the icon between states.
    // Geometry is chosen so every major edge lands on a whole point, which is what
    // keeps the shapes crisp at 1x. The trap is parity: an even diameter needs an
    // INTEGER centre and an odd one needs a half-integer centre. The previous layout
    // paired a 12pt disc with a 15.5 centre, so it spanned 9.5...21.5 and every edge
    // fell mid-pixel. Now the disc is 12pt about x=15, spanning 9...21.
    //
    // The status button is 22pt tall and its imageScaling is .scaleNone, so an image
    // is never scaled down — up to 22pt draws in full and beyond that clips. 19pt
    // leaves 1.5pt of margin top and bottom.
    private static var warnedAboutMissingIcon = false

    /// 27 wide so the globe sits in the middle in every state: the badge hangs 6pt
    /// past the globe's right edge, so the canvas carries 6pt of empty space on the
    /// left to match.
    static let iconCanvas = NSSize(width: 27, height: 19)

    /// Height AND width of the globe's visible ink. Not a box to squeeze it into: the
    /// old code drew globe@15 (15pt of ink in a ~17pt padded box) into a 15pt rect,
    /// scaling it down to 12.50x13.25 of actual ink. Drawing at natural size recovers
    /// the full 15pt. 16 is deliberately avoided — SF Symbols' optical variant makes
    /// the globe's ink 16.88 wide there, visibly non-square.
    static let globeInk: CGFloat = 15
    /// Bottom-left corner of that ink. Ink therefore spans 0...15 and 2...17.
    ///
    /// y=2 rather than 4 so the globe is centred in the canvas (2 + 15/2 == 19/2), and
    /// therefore centred in the menu bar: the status item centres the whole image, so
    /// the 2pt of empty canvas above the globe is what balances the badge hanging below
    /// it. At y=4 the globe sat 2pt high. Keeping y=4 *and* centring would need a 23pt
    /// canvas, which the 22pt button clips — so the badge necessarily overlaps the globe
    /// a little more. That costs only ~2% of the globe's ink, because the badge covers
    /// the globe's edge where there is barely any.
    ///
    /// Horizontally it is centred by its ink's middle (x = 13.5), in every state: the
    /// badge is drawn over it without moving it, so changing state never shifts the
    /// globe. For a square 15pt ink that is x 6...21; only `y` here is used.
    static let globeInkOrigin = NSPoint(x: 6, y: 2)

    // Diameter of the badge's visible disc, not of a bounding box — see the note on
    // symbol padding in globeIcon(badge:describing:).
    private static let badgeDiameter: CGFloat = 12
    /// On the globe's right edge (6 + 15), as before the globe was centred.
    private static let badgeCenter = NSPoint(x: 21, y: 6)
    private static let badgeRing: CGFloat = 1.0
    private static let badgeDisc = NSRect(x: badgeCenter.x - badgeDiameter / 2,
                                         y: badgeCenter.y - badgeDiameter / 2,
                                         width: badgeDiameter, height: badgeDiameter)

    /// Fraction of the disc's height given to the knocked-out padlock.
    ///
    /// `lock.circle.fill` hands its lock only 51% — a 6.1pt mark 4.25pt wide inside a
    /// 12pt disc, which is *narrower* than the 7.25pt ellipsis it has to be told apart
    /// from, so the lock was the weakest mark in the set. Growing the disc barely helps
    /// (a 14pt disc still yields only a 7.25pt lock) and eats more of the globe, so the
    /// connected badge composes its own disc instead and sizes the lock directly.
    ///
    /// Measured ceiling: the lock's top corners, not its flat top, set the limit. At
    /// 0.80 they reach 5.50pt of the 6pt radius, leaving 0.50pt of ring that visually
    /// merges with the lock even though it never strictly breaks it. 0.72 leaves
    /// 0.96pt — roughly two device pixels at 2x — and stays legible at 1x.
    private static let lockShareOfBadge: CGFloat = 0.72

    /// The globe, plus the measured bounds of its visible ink, so it can be placed and
    /// sized by ink rather than by its padded box. Cached: the icon is rebuilt on every
    /// status poll and measuring means rendering.
    private static let globeGlyph: (image: NSImage, ink: NSRect)? = {
        let cfg = NSImage.SymbolConfiguration(pointSize: globeInk, weight: .regular)
        guard let img = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg), let ink = inkBounds(of: img) else { return nil }
        return (img, ink)
    }()

    /// `lock.fill` rendered large, plus the measured bounds of its visible ink.
    ///
    /// Its padding is asymmetric (at 8pt: 1.12pt left but 1.50pt right), so centring
    /// the reported box would sit the lock off-centre. Measuring instead of hardcoding
    /// ratios means an SF Symbol metrics change can't silently shift the badge. Done
    /// once and cached, since the icon is rebuilt on every status poll.
    private static let lockGlyph: (image: NSImage, ink: NSRect)? = {
        let cfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .regular)
        guard let img = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Connected")?
            .withSymbolConfiguration(cfg), let ink = inkBounds(of: img) else { return nil }
        return (img, ink)
    }()

    /// Bounding box of an image's non-transparent pixels, in points. Shared with the app
    /// icon, which places its glyphs by the same measurement — see `AppIcon`.
    private static func inkBounds(of image: NSImage, scale: CGFloat = 16) -> NSRect? {
        AppIcon.inkBounds(of: image, scale: scale)
    }

    private enum Badge {
        case none
        /// A stock ".circle.fill" symbol, drawn as it ships.
        case symbol(String)
        /// Disc composed here so the padlock can be larger than the stock symbol's.
        case lock
    }

    func iconImage() -> NSImage? {
        switch stateForIcon() {
        case .disconnected: return globeIcon(badge: .none, describing: "Disconnected")
        case .connecting:   return globeIcon(badge: .symbol("ellipsis.circle.fill"),
                                             describing: "Connecting")
        case .connected:    return globeIcon(badge: .lock, describing: "Connected")
        // The connecting ellipsis, for "working on it" in either direction: a teardown
        // showing the lock until the poll after it lands gave no sign that the click
        // had done anything.
        case .disconnecting: return globeIcon(badge: .symbol("ellipsis.circle.fill"),
                                              describing: "Disconnecting")
        }
    }

    private func globeIcon(badge: Badge, describing: String) -> NSImage? {
        guard let globe = Self.globeGlyph else { return nil }
        // Scale by measured ink so globeInk is real ink, then offset so the ink — not
        // the padded box — starts at globeInkOrigin.
        let gk = Self.globeInk / globe.ink.height
        let gSize = globe.image.size
        // Horizontally by the ink's middle, not its left edge: the globe isn't square
        // on every macOS (the CI runners' is 14pt wide at 15pt tall), so placing its left
        // edge at x=6 left it off centre there.
        let globeRect = NSRect(x: Self.iconCanvas.width / 2 - globe.ink.midX * gk,
                               y: Self.globeInkOrigin.y - globe.ink.minY * gk,
                               width: gSize.width * gk, height: gSize.height * gk)
        // A ".circle.fill" badge carries its own solid disc with the glyph in negative
        // space, which is what makes it readable at this size — a bare lock outline
        // was competing with the globe's own strokes.
        //
        // An SF Symbol image is a padded box, not a tight crop: at pointSize 12 a
        // ".circle.fill" reports a 14x14 image holding a 12pt disc, with the 1pt of
        // padding split evenly on each side. Two consequences:
        //
        //  - The point size IS the disc diameter, so ask for the size we want.
        //  - Aspect-fitting the reported box into a target rect shrinks the disc by
        //    the padding. The previous code fitted a 12x11 box into 10x10 and got a
        //    9.12pt disc when it wanted 10 — the reason the badge read as too small.
        //
        // So the badge is drawn at its natural size, centred: because the padding is
        // symmetric, centring the box centres the disc.
        let badgeCfg = NSImage.SymbolConfiguration(pointSize: Self.badgeDiameter,
                                                  weight: .regular)
        var stockBadge: NSImage?
        if case let .symbol(name) = badge {
            stockBadge = NSImage(systemSymbolName: name, accessibilityDescription: describing)?
                .withSymbolConfiguration(badgeCfg)
        }

        // Drawn through a handler rather than lockFocus so it re-renders per display
        // scale instead of being captured once at 1x and upscaled.
        let img = NSImage(size: Self.iconCanvas, flipped: false) { _ in
            globe.image.draw(in: globeRect)
            if case .none = badge { return true }

            // Punch a hole slightly larger than the badge before drawing it. In a
            // template image only alpha matters, so destinationOut erases; without
            // it the badge and the globe's strokes interleave and neither reads.
            let d = Self.badgeDiameter + 2 * Self.badgeRing
            let hole = NSRect(x: Self.badgeCenter.x - d / 2, y: Self.badgeCenter.y - d / 2,
                              width: d, height: d)
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: hole).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver

            switch badge {
            case .none:
                break
            case .symbol:
                guard let stockBadge else { break }
                let s = stockBadge.size
                stockBadge.draw(in: NSRect(x: Self.badgeCenter.x - s.width / 2,
                                           y: Self.badgeCenter.y - s.height / 2,
                                           width: s.width, height: s.height))
            case .lock:
                NSColor.black.setFill()
                NSBezierPath(ovalIn: Self.badgeDisc).fill()
                // A bare disc still reads as "not disconnected", so a missing glyph
                // degrades rather than losing the state entirely.
                guard let lock = Self.lockGlyph else { break }
                // Scale by the measured ink so the lock reaches exactly the intended
                // share, then offset so that ink — not the padded box — is centred.
                let k = Self.badgeDiameter * Self.lockShareOfBadge / lock.ink.height
                let n = lock.image.size
                lock.image.draw(in: NSRect(x: Self.badgeCenter.x - lock.ink.midX * k,
                                           y: Self.badgeCenter.y - lock.ink.midY * k,
                                           width: n.width * k, height: n.height * k),
                                from: .zero, operation: .destinationOut, fraction: 1.0)
            }
            return true
        }
        img.isTemplate = true
        // The composed image is a fresh NSImage, so it does not inherit the source
        // symbol's description — set it here or the menu bar item has none at all.
        img.accessibilityDescription = describing
        return img
    }

    func updateButton() {
        guard let button = statusItem?.button else { return }
        let icon = iconImage()
        // A nil icon means an empty button, and with no title that is a zero-width item
        // — the app running with nothing to click. Complain once rather than on every
        // poll, because the glyphs are built in cached statics: if it fails it fails
        // for the life of the process, and the log should say so exactly once.
        if icon == nil, !Self.warnedAboutMissingIcon {
            Self.warnedAboutMissingIcon = true
            NSLog("AnywayConnect: iconImage() returned nil — the menu bar item will be "
                + "invisible. globeGlyph=\(Self.globeGlyph == nil ? "nil" : "ok")")
        }
        button.image = icon; button.imagePosition = .imageLeading
        var title = ""
        if ConfigStore.shared.config.general.menubar.showEndpointName, case let .connected(key, _) = state {
            title = " " + menuBarName(for: key)
        }
        button.title = title
    }

    // MARK: - Refresh + auto-reconnect

    func refresh() {
        let newState = VPNRunner.shared.currentState()
        if case .connected = state, case .disconnected = newState, !busy, !userInitiatedDisconnect {
            handleUnexpectedDisconnect()
        }
        // The address shown belonged to the old state. Forgotten, not re-fetched: this
        // poll must never send a request, so the next menu open does the lookup.
        if newState != state { publicIP.forget() }
        state = newState
        // A post-update refresh that had to wait for the tunnel to go down resumes on
        // the first poll that sees it down and idle. Otherwise this costs nothing.
        let disconnected: Bool
        if case .disconnected = newState { disconnected = true } else { disconnected = false }
        supportRefresh?.poll(disconnected: disconnected, busy: busy)
        if case let .connected(key, _) = newState { lastEndpointKey = key; reconnectAttempts = 0 }
        if case .connected = newState { sessionProfileID = VPNRunner.shared.loadLiveRecord()?.profileID }
        else { sessionProfileID = nil }
        if case .connected = newState { splitSession = ServerRoutes.loadSession() } else { splitSession = nil }
        // Once per completed connect, so an edit saved while connecting is not lost.
        // Every path that clears busy calls refresh() right after.
        let ready: Bool
        if case .connected = newState, !busy { ready = true } else { ready = false }
        // A session whose wrapper keeps a route owner running, but none is: one forced
        // resend makes the wrapper start it again, and it re-adopts its routes.
        var ownerLost = false
        if splitSession != nil, VPNRunner.shared.loadLiveRecord()?.routeOwner == true {
            ownerLost = !RouteOwnerProbe.alive()
        }
        liveSplit.refreshed(ready: ready, disconnected: disconnected, ownerLost: ownerLost,
                            session: splitSession?.vpnpid)
        if disconnected { setLiveNote(nil); liveLog.disconnected(); routingInputs = nil }
        // The route owner being down outranks domain routing: none of the list is applied.
        if let s = splitSession, s.routeOwner == false || s.dnsroute == .failed, dnsrouteNotifiedPID != s.vpnpid {
            dnsrouteNotifiedPID = s.vpnpid
            notify(s.routeOwner == false ? Self.routeOwnerDownText : "Domain routing isn't running — see Status")
        }
        if settingsWC?.window?.isVisible == true { settingsWC?.profiles.refreshSessionControls() }
        // Only for a window that shows them: a netstat and a few file reads per poll.
        if ready, settingsWC?.window?.isVisible == true || statusWC?.window?.isVisible == true {
            refreshRoutingInputs()
        }
        updateButton(); rebuildMenu()
    }

    func handleUnexpectedDisconnect() {
        let ar = ConfigStore.shared.config.general.autoReconnect
        guard ar.enabled, let key = lastEndpointKey else { return }
        guard reconnectAttempts < ar.maxRetries else { notify("Auto-reconnect gave up"); return }
        reconnectAttempts += 1
        notify("Dropped — reconnecting (\(reconnectAttempts)/\(ar.maxRetries))…")
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(ar.retryDelaySeconds)) { [weak self] in
            self?.startConnect(key)
        }
    }

    // MARK: - Actions

    func labelFor(_ key: String) -> String {
        ConfigStore.shared.endpoint(inActiveProfile: key)?.label ?? key
    }

    /// Text shown next to the menu bar icon: the endpoint's label, the same
    /// wording used in the menu, truncated so a long one can't crowd the menu
    /// bar. Falls back to the key if the endpoint has since been removed.
    func menuBarName(for key: String) -> String {
        let label = labelFor(key)
        let limit = 18
        guard label.count > limit else { return label }
        return label.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    @objc func connectMenu(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        requestConnect(key)
    }

    /// What clicking an endpoint does: connect, or switch when already connected. Shared
    /// with the MCP server so an assistant's connect takes exactly the menu's path.
    func requestConnect(_ key: String) {
        userInitiatedDisconnect = false
        if case .connected = state { switchTo(key) } else { startConnect(key) }
    }

    /// Switches to `key`, or with `reconnecting` reconnects to it: the same full
    /// disconnect, then a connect with `profile` (the active one when nil).
    func switchTo(_ key: String, profile: Profile? = nil, reconnecting: Bool = false) {
        if busy { return }
        // Set before the disconnect half, so the menu marks the destination for the
        // whole switch rather than only once the connect phase starts.
        connectingKey = key
        connectingProfileID = profile?.id
        busy = true; updateButton(); rebuildMenu()
        // No lookup between the halves: the connect below starts at once and would
        // discard it. One happens when the connect completes.
        publicIP.networkChanging()
        // The hang this half can suffer is a teardown that never completes, so it is
        // guarded on the disconnect bound. `startConnect(key)` below re-arms on the
        // connect bound for the second half.
        startBusyWatchdog(.disconnect)
        notify("\(reconnecting ? "Reconnecting to" : "Switching to") \(label(key, in: profile))…")
        Reconnect.disconnectThenConnect(runner: runner, settle: 1.5, after: { delay, block in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
        }) { [weak self] in
            self?.stopBusyWatchdog()
            self?.busy = false
            self?.startConnect(key, profile: profile)
        }
    }

    /// What Reconnect would do now: the session's endpoint, in the session's profile.
    func reconnectPlan() -> Reconnect.Plan {
        // Refused on the state alone first, so a refusal never reads the config.
        guard case .connected = state, !busy else {
            return Reconnect.plan(state: state, busy: busy, recordProfileID: nil, profiles: [], activeProfileID: "")
        }
        let cfg = ConfigStore.shared.config
        return Reconnect.plan(state: state, busy: busy, recordProfileID: sessionProfileID,
                              profiles: cfg.profiles, activeProfileID: cfg.activeProfileID)
    }

    @objc func reconnectMenu() { requestReconnect() }

    /// Reconnect: Disconnect, then Connect to the session's own endpoint and profile,
    /// even if another profile was made active meanwhile. Refused while busy, silently,
    /// as a connect is. Shared by the menu and the Status window.
    @discardableResult
    func requestReconnect() -> Reconnect.Plan {
        let plan = reconnectPlan()
        switch plan {
        case let .reconnect(key, profileID):
            guard let profile = ConfigStore.shared.config.profiles.first(where: { $0.id == profileID }) else {
                return .refused(.endpointGone)
            }
            userInitiatedDisconnect = false
            switchTo(key, profile: profile, reconnecting: true)
        case .refused(.endpointGone):
            notify(Reconnect.endpointGoneText)
        case .refused:
            break
        }
        return plan
    }

    /// The endpoint's label in `profile`, or in the active profile when nil.
    private func label(_ key: String, in profile: Profile?) -> String {
        profile?.endpoints.first { $0.key == key }?.label ?? labelFor(key)
    }

    /// Escape hatch for a connect that isn't finishing. CONNECT ONLY.
    ///
    /// Kills the authentication child, which is what unblocks the reader waiting on
    /// its pipes. If there is nothing to kill the UI is wedged for some other
    /// reason, so clear `busy` regardless rather than leaving the user stuck.
    ///
    /// A disconnect has no authentication child, so `cancelInFlight()` would find
    /// nothing to kill and the teardown would carry on privileged-side regardless —
    /// the item that calls this is therefore not offered while disconnecting, and the
    /// guard below enforces that rather than trusting the menu to be the only caller.
    /// A hung disconnect is recovered by its watchdog instead.
    @objc func cancelBusy() {
        guard busy, connectingKey != nil else { return }
        let killed = VPNRunner.shared.cancelInFlight()
        // "Cancelled" was wrong in the `!killed` branch: nothing was cancelled there,
        // because there was nothing in flight to cancel. All that happened is that the
        // UI stopped claiming to be busy.
        notify(killed ? "Stopping…" : "Nothing to stop — status cleared")
        if !killed {
            stopBusyWatchdog()
            busy = false
            connectingKey = nil
            connectingProfileID = nil
            refresh()
        }
    }

    /// Which direction a watchdog is guarding.
    ///
    /// Passed in rather than read off `connectingKey` when the timer fires, because
    /// `switchTo(...)` sets `connectingKey` for the whole switch — including its
    /// disconnect half, which is the half that can hang there.
    private enum BusyKind {
        case connect, disconnect

        /// How long to wait before declaring the operation dead.
        ///
        /// A connect gets 240s because its slow step is a human: authentication hands
        /// off to a browser for SSO and someone has to read an MFA prompt.
        ///
        /// A disconnect gets 60s, because nothing in that path waits for a person. Its
        /// worst case is `disconnectSync()`'s own bounds added up: up to 3s probing the
        /// privileged transport, up to 20s for the daemon's `stopTunnel` XPC call, then
        /// on a daemon failure up to 5s for `helperIsUsable()` and ~10s in the shell
        /// helper's `stop`, which SIGINTs openconnect, waits 10s and only then escalates
        /// to SIGTERM — the daemon's own `stopTunnel` does the same. That is ~38s, so 60s
        /// cannot fire on a merely slow teardown and still recovers the menu in about a
        /// minute rather than four. Reusing 240s here would leave the user with no way
        /// back for four minutes, which matters more now that the escape hatch is not
        /// offered during a disconnect.
        var timeout: TimeInterval {
            switch self {
            case .connect:    return 240
            case .disconnect: return 60
            }
        }

        var noun: String {
            switch self {
            case .connect:    return "connect"
            case .disconnect: return "disconnect"
            }
        }
    }

    /// Last-resort guard against a permanently stuck UI.
    ///
    /// The authentication step is time-bounded now, so completion should always
    /// arrive. This exists because the cost of being wrong is a menu bar that never
    /// recovers, and the cost of the guard is a timer.
    ///
    /// Armed by every path that sets `busy = true`, and since it invalidates the
    /// previous timer first, at most one can exist at a time.
    private func startBusyWatchdog(_ kind: BusyKind) {
        stopBusyWatchdog()
        busyWatchdog = Timer.scheduledTimer(withTimeInterval: kind.timeout,
                                            repeats: false) { [weak self] _ in
            guard let self = self, self.busy else { return }
            NSLog("AnywayConnect: \(kind.noun) never completed; clearing busy state")
            // Only a connect has an authentication child to kill. During a disconnect
            // there is nothing to cancel — and interrupting the teardown is exactly how
            // this app used to leave orphaned routes behind — so just unstick the UI and
            // let the privileged side finish.
            if case .connect = kind { VPNRunner.shared.cancelInFlight() }
            self.stopBusyWatchdog()
            self.busy = false
            self.connectingKey = nil
            self.connectingProfileID = nil
            self.notify("\(kind.noun.capitalized) gave up — see Status")
            self.refresh()
        }
    }

    private func stopBusyWatchdog() {
        busyWatchdog?.invalidate()
        busyWatchdog = nil
    }

    /// Connects to `key` in `profile`; the active profile when nil.
    func startConnect(_ key: String, profile: Profile? = nil) {
        if busy { return }
        guard let profile = profile ?? ConfigStore.shared.activeProfile else { notify("No active profile"); return }
        connectingKey = key
        connectingProfileID = profile.id
        busy = true; updateButton(); rebuildMenu()
        publicIP.networkChanging()
        startBusyWatchdog(.connect)
        let name = label(key, in: profile)
        lastConnectFailure = nil
        notify("Connecting to \(name)… complete SSO in the browser.")
        runner.connect(profile: profile, endpointKey: key, force: true) { [weak self] result in
            guard let self = self else { return }
            self.stopBusyWatchdog()
            self.busy = false
            self.connectingKey = nil
            self.connectingProfileID = nil
            self.notify(result.ok ? "Connected: \(name)"
                                  : "Connect failed: \(result.message)")
            // Kept for the menu too: a notification alone is easy to miss, and when
            // notifications are off a failed connect looked like nothing happened.
            self.lastConnectFailure = result.ok ? nil : result.message
            self.refresh()
            // After refresh(), so the lookup starts from the state just observed. Also
            // on failure: a failed connect can still have touched the routes.
            self.publicIP.networkChanged()
            // A notification is fine for most failures, but a rejected auth group
            // has a specific, known remedy — so ask instead of leaving the user to
            // guess from a one-line message.
            if !result.ok, !result.advertisedGroups.isEmpty {
                self.offerAuthGroupFix(result, profileID: profile.id)
            }
            if !result.ok, result.needsPrivilegedUpdate {
                self.offerPrivilegedUpdate(key: key, profile: profile)
            }
        }
    }

    /// A connect refused because the root-owned files are older than this build: say so,
    /// and offer the same update Settings ▸ General runs, then the connect again.
    private func offerPrivilegedUpdate(key: String, profile: Profile) {
        DispatchQueue.global(qos: .userInitiated).async {
            let action = SupportFileRefresh.repair(SupportFileRefresh.snapshot())
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = "Couldn't connect: the privileged helper needs updating"
                switch action {
                case nil:
                    a.informativeText = "Include mode needs AnywayConnect's privileged helper, which isn't "
                        + "installed. Install it in Settings ▸ General ▸ Privileged helper."
                    a.addButton(withTitle: "Open Settings")
                    a.addButton(withTitle: "Cancel")
                case .deferUntilDisconnected?:
                    a.informativeText = "Include mode needs the privileged files from this version of "
                        + "AnywayConnect. Update them in Settings ▸ General once the VPN is disconnected."
                    a.addButton(withTitle: "Open Settings")
                    a.addButton(withTitle: "Cancel")
                case let action?:
                    a.informativeText = "Include mode needs the privileged files from this version of "
                        + "AnywayConnect, and this Mac still has the ones an earlier version installed. "
                        + "Updating asks for an administrator password once."
                    a.addButton(withTitle: "Update and Connect")
                    a.addButton(withTitle: "Open Settings")
                    a.addButton(withTitle: "Cancel")
                    NSApp.activate()
                    switch a.runModal() {
                    case .alertFirstButtonReturn: self.runPrivilegedUpdate(action, thenConnect: key, profile: profile)
                    case .alertSecondButtonReturn: self.openSettings()
                    default: break
                    }
                    return
                }
                NSApp.activate()
                if a.runModal() == .alertFirstButtonReturn { self.openSettings() }
            }
        }
    }
    private func runPrivilegedUpdate(_ action: SupportFileRefresh.Action, thenConnect key: String, profile: Profile) {
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: String?
            do { try SupportFileRefresh.perform(action) }
            catch PrivilegedInstaller.Failure.cancelled { failure = "" }
            catch { failure = error.localizedDescription }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.settingsWC?.general.refreshHelperStatus()
                switch failure {
                case nil:
                    // perform() invalidates the caches on main; connect after that lands.
                    DispatchQueue.main.async { self.startConnect(key, profile: profile) }
                case ""?:
                    break   // the user cancelled the password panel
                case let f?:
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "Couldn't update the privileged helper"
                    a.informativeText = f
                    a.runModal()
                }
            }
        }
    }
    /// Offer to save one of the groups the gateway actually advertises.
    ///
    /// Saved onto the *endpoint*, not the profile, because the list came from that
    /// one host: writing it profile-wide would risk breaking the endpoints that
    /// were working. Nothing is saved unless the user picks.
    private func offerAuthGroupFix(_ result: VPNRunner.ConnectResult, profileID: String) {
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 25))
        popup.addItems(withTitles: result.advertisedGroups)

        let a = NSAlert()
        a.messageText = "That gateway rejected the auth group"
        let had = result.currentAuthgroup.isEmpty
            ? "No auth group was sent."
            : "It was sent “\(result.currentAuthgroup)”, which it doesn't offer."
        a.informativeText = "\(had)\n\n\(result.host) accepts the "
            + "\(result.advertisedGroups.count == 1 ? "group" : "groups") below. "
            + "Saving applies to this endpoint only."
        a.accessoryView = popup
        a.addButton(withTitle: "Save & Retry")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }

        let chosen = popup.titleOfSelectedItem ?? ""
        guard !chosen.isEmpty else { return }
        ConfigStore.shared.update { c in
            guard let p = c.profiles.firstIndex(where: { $0.id == profileID }),
                  let e = c.profiles[p].endpoints
                    .firstIndex(where: { $0.key == result.endpointKey }) else { return }
            c.profiles[p].endpoints[e].authgroup = chosen
        }
        startConnect(result.endpointKey)
    }

    @objc func disconnectMenu() {
        if busy { return }
        userInitiatedDisconnect = true
        // Nothing is being connected to, so no endpoint should show as in progress
        // while this runs — `busy` alone would otherwise be ambiguous.
        connectingKey = nil
        connectingProfileID = nil
        busy = true; updateButton(); rebuildMenu()
        // A disconnect had no watchdog at all, which was survivable only because the
        // "Stop" item used to appear on `busy` either way round. It no longer does —
        // it cannot keep that promise during a teardown — so this timer is now the
        // ONLY thing standing between a lost completion and a menu bar that never
        // recovers short of quitting the app.
        startBusyWatchdog(.disconnect)
        publicIP.networkChanging()
        runner.disconnect { [weak self] in
            self?.stopBusyWatchdog()
            self?.busy = false; self?.notify("Disconnected"); self?.refresh()
            self?.publicIP.networkChanged()
        }
    }

    @objc func switchProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        activateProfile(id)
    }

    /// What picking a profile in the menu does. Shared with the MCP server so an
    /// assistant's switch_profile takes exactly the menu's path. Leaves the tunnel alone.
    func activateProfile(_ id: String) {
        ConfigStore.shared.setActiveProfile(id: id)
        refresh()
        if let name = ConfigStore.shared.activeProfile?.name { notify("Active profile: \(name)") }
    }

    @objc func openSettings() {
        if settingsWC == nil {
            settingsWC = SettingsWindowController()
            settingsWC?.general.updater = updater
        }
        settingsWC?.reloadFromConfig()
        settingsWC?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshRoutingInputs()
    }

    /// The menu's "Status…": the connection, its routes and the log.
    @objc func openStatus() {
        openStatus(tab: nil)
    }

    /// Opens the Status window on `tab` ("Overview", "Routes", "Server Routes" or "Logs"); nil
    /// keeps the tab last shown.
    func openStatus(tab: String?) {
        if statusWC == nil { statusWC = StatusWindowController() }
        if let tab { statusWC?.show(tab: tab) }
        statusWC?.showWindow(nil)
        statusWC?.refresh()
        NSApp.activate(ignoringOtherApps: true)
        refreshRoutingInputs()
    }

    /// The standard About panel rather than a window of our own.
    ///
    /// It already lays out the icon, name and version the way users expect, and takes the
    /// name and version straight from the bundle so they cannot drift from what shipped.
    /// A hand-built dialog would be more code for a worse match.
    @objc func showAbout() {
        // Required, not optional: an accessory app is not frontmost, so without this the
        // panel opens behind whatever is.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: Self.aboutPanelOptions())
    }

    /// Split from `showAbout` so the panel's contents can be inspected without activating
    /// the app — a test harness that steals focus is a nuisance to whoever is at the
    /// keyboard.
    static func aboutPanelOptions() -> [NSApplication.AboutPanelOptionKey: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info["CFBundleVersion"] as? String ?? short

        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        let credits = NSAttributedString(
            string: "A menu bar client for OpenConnect VPNs.\n"
                  + "Tunnels are run by openconnect, with privileged work handed to a "
                  + "signed helper daemon.",
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.secondaryLabelColor,
                         .paragraphStyle: centred])

        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "AnywayConnect",
            .applicationVersion: short,
            .applicationIcon: AppIcon.standard,
            .credits: credits,
        ]
        // Only when it says something the version above doesn't: with both at 1.0 this
        // would otherwise render an empty "(1.0)" alongside it.
        if build != short { options[.version] = build }
        return options
    }

    /// The "Refresh status" item. Unlike the 8s poll, which also calls refresh(), this
    /// is the user asking, so it looks the public IP up again as well.
    @objc func doRefresh() {
        refresh()
        publicIP.refreshRequested()
    }
    @objc func checkForUpdatesMenu(_ sender: NSMenuItem) { updater?.checkForUpdates() }

    /// "Check for Updates…" (or "Update Available: X…"), only in builds that update.
    private func addUpdateItem(to menu: NSMenu) {
        if let it = UpdateMenu.makeItem(UpdateMenu.state(updateDecision, updater),
                                        target: self, action: #selector(checkForUpdatesMenu(_:))) {
            if it.image == nil { it.image = Self.blankMark }
            menu.addItem(it)
        }
    }
    @objc func quitApp() { NSApp.terminate(nil) }

    // MARK: - Menu

    func rebuildMenu() {
        // No status item yet (the window-keys harness drives switchTo without one):
        // nothing to rebuild, and buildMenu would read the config.
        guard statusItem != nil else { return }
        statusItem.menu = buildMenu()
        // The Dock fallback shows this same menu, so it has to be rebuilt alongside —
        // otherwise it would freeze at whatever the state was when the fallback engaged.
        if dockFallbackEngaged { installFallbackMainMenu() }
    }

    /// Returns a fresh menu rather than assigning it, because it now has two homes: the
    /// status item, and the Dock/main menu used when the icon cannot be placed. A single
    /// NSMenu cannot be attached in two places, so each caller gets its own.
    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        // Without this AppKit auto-enables any item whose target responds to its
        // action, which silently overrode the `isEnabled = !busy` below — the
        // endpoint items stayed clickable mid-connect (harmless, since the
        // handlers bail on `busy`, but it read as though nothing happened).
        menu.autoenablesItems = false
        let cfg = ConfigStore.shared.config
        let profile = ConfigStore.shared.activeProfile

        // A coloured dot rather than a glyph: connection state is a traffic light, and the
        // colour carries it at a glance where a shape has to be read. Replaces the ●/○
        // bullets that used to be part of the title text, which no column could align.
        let statusTitle: String
        let statusColor: NSColor
        switch stateForIcon() {
        // One title for both directions. The row says only that something is in
        // flight; which direction it is shows in the items below it.
        case .connecting, .disconnecting:
            statusTitle = "Working…"; statusColor = .systemOrange
        case .connected:
            statusColor = .systemGreen
            if case let .connected(key, _) = state { statusTitle = "Connected: \(labelFor(key))" }
            else { statusTitle = "Connected" }
        case .disconnected:
            statusTitle = "Disconnected"; statusColor = .tertiaryLabelColor
        }
        addDisabled(menu, statusTitle, Self.statusDot(statusColor))
        // The leading spaces these two used to carry are gone as well — the image column
        // already sets the left edge, and hand-made indents fought it.
        if !busy, case .disconnected = state, let f = lastConnectFailure {
            let item = addDisabled(menu, Self.connectFailedTitle(f), sym("exclamationmark.triangle"))
            item.toolTip = f
        }
        if let p = profile { addDisabled(menu, "Profile: \(p.name)", sym("folder")) }
        if case let .connected(_, host) = state {
            addDisabled(menu, Self.gatewayTitle(host), sym(Self.gatewaySymbol))
        }
        // Split-tunnel rows. Each appears only for a state an existing config can't
        // be in by itself (Include mode, the proxy switched on) or for a failure, so
        // with Exclude mode and the proxy off the menu is exactly what it was.
        let proxyEnabled = profile?.lanAccess.localProxy.enabled ?? false
        if case .connected = state, let s = splitSession {
            if s.mode == .include {
                addDisabled(menu, "Split tunnel: Include", sym("arrow.triangle.branch"))
            }
            if s.routeOwner == false {
                addDisabled(menu, Self.routeOwnerDownText, sym("exclamationmark.triangle"))
            } else if s.dnsroute == .failed {
                addDisabled(menu, "Domain routing isn't running — see Status", sym("exclamationmark.triangle"))
            }
        }
        if proxyEnabled {
            switch localProxy.status {
            case .listening(let port):
                addDisabled(menu, localProxy.isVPNUp ? "Local proxy: 127.0.0.1:\(port)" : "Local proxy: VPN down",
                            sym("arrow.left.arrow.right.circle"))
            case .portInUse(let port):
                addDisabled(menu, "Local proxy: port \(port) in use", sym("arrow.left.arrow.right.circle"))
            case .off:
                break
            }
        }
        // Building the menu only reads the last result. Lookups are started by
        // menuWillOpen(_:), doRefresh() and connect/disconnect completing, never from here,
        // because this runs on every 8s status poll.
        if publicIP.isShown {
            for (i, r) in publicIP.menuRows.enumerated() {
                let row = addDisabled(menu, r.title, Self.publicIPImage(i))
                row.tag = Self.publicIPTag + i
                row.toolTip = r.toolTip
            }
        }
        // Set on every menu this builds, the Dock fallback's included, so a stale
        // address is looked up again whichever route the menu was opened from.
        menu.delegate = self

        // While a CONNECT is in flight this is the only action that can still change
        // the connection — every other row that touches the connection is disabled on
        // `busy`. Without it a connect that never finishes left no way back short of
        // quitting the app.
        //
        // Gated on `connectingKey`, not on `busy`: `busy` is also true while
        // DISCONNECTING, and there this item cannot do what it says. `cancelBusy()`
        // kills the authentication child, which is a connect-only process; during a
        // teardown there is none, so the click killed nothing, said "Cancelled", and
        // the teardown carried on in the privileged daemon anyway. Hidden rather than
        // disabled because the status row above already reads "Working…", so a greyed
        // row would add nothing but noise.
        //
        // And deliberately NOT made to work instead: interrupting vpnc-script partway
        // through is precisely how this app produced orphaned routes and a stale DNS
        // override. A slow teardown is strictly better than a half-run one. The hung
        // case is covered by `startBusyWatchdog(.disconnect)`, which clears the UI
        // without touching the network.
        if busy, connectingKey != nil {
            menu.addItem(.separator())
            let cancel = item("Stop Connecting", #selector(cancelBusy), ".", sym("stop.circle"))
            cancel.isEnabled = true
            menu.addItem(cancel)
        }
        menu.addItem(.separator())

        // Zero profiles is a legitimate state (a fresh install), so say so and
        // point at the way out rather than showing an empty "Connect to" header.
        let hasEndpoints = !(profile?.endpoints.isEmpty ?? true)
        if !hasEndpoints {
            addDisabled(menu, profile == nil ? "No profiles configured" : "No endpoints in this profile",
                        sym("exclamationmark.triangle"))
            menu.addItem(item("Status…", #selector(openStatus as () -> Void), Self.statusKey, sym("waveform.path.ecg")))
            menu.addItem(item("Set up in Settings…", #selector(openSettings), ",", sym("gearshape")))
            menu.addItem(.separator())
            menu.addItem(item("Refresh status", #selector(doRefresh), "r", sym("arrow.clockwise")))
            addUpdateItem(to: menu)
            menu.addItem(.separator())
            menu.addItem(item("Quit AnywayConnect", #selector(quitApp), "q", sym("xmark.rectangle")))
            return Self.showingImages(menu)
        }

        if case .connected = state {
            for i in Self.connectionItems(busy: busy, reconnect: reconnectPlan(), target: self) { menu.addItem(i) }
            menu.addItem(.separator())
            addDisabled(menu, "Switch endpoint", sym("arrow.left.arrow.right"))
        } else {
            addDisabled(menu, "Connect to", sym("bolt"))
        }

        // Endpoints from the active profile.
        //
        // Favourites are the way to pin endpoints to the top level. With none
        // chosen there is nothing to rank by, so list them all rather than an
        // arbitrary slice — the old "first three in config order" looked like a
        // deliberate choice but was really just whatever happened to be first.
        if let p = profile {
            let favs = p.endpoints.filter { $0.favorite }
            let pinned = favs.isEmpty ? p.endpoints : favs
            for ep in pinned {
                // mark() decides the image: a tick for the one in use, an empty column
                // for the rest.
                let it = item(ep.label, #selector(connectMenu(_:)), "", nil)
                it.representedObject = ep.key; it.isEnabled = !busy
                mark(it, ep.key)
                menu.addItem(it)
            }
            // Only worth a submenu when it would reveal something not already
            // listed above.
            if p.endpoints.count > pinned.count {
                let allItem = NSMenuItem(title: "All endpoints", action: nil, keyEquivalent: "")
                allItem.image = sym("list.bullet") ?? Self.blankMark
                let allMenu = NSMenu()
                allMenu.autoenablesItems = false
                for ep in p.endpoints {
                    let it = item(ep.label, #selector(connectMenu(_:)), "", nil)
                    it.representedObject = ep.key; it.isEnabled = !busy
                    mark(it, ep.key)
                    allMenu.addItem(it)
                }
                allItem.submenu = allMenu
                // Disable the parent too, not just its children. Left enabled it
                // still opened, revealing a submenu where nothing can be clicked —
                // which reads as the app ignoring you rather than as busy.
                allItem.isEnabled = !busy
                menu.addItem(allItem)
            }
        }

        // Profile switcher.
        if cfg.profiles.count > 1 {
            menu.addItem(.separator())
            let profItem = NSMenuItem(title: "Profile", action: nil, keyEquivalent: "")
            profItem.image = sym("folder") ?? Self.blankMark
            let profMenu = NSMenu()
            for p in cfg.profiles {
                // Same treatment as the endpoints: only the active one is ticked, and the
                // rest get the empty column rather than repeating a folder on every row.
                let active = p.id == cfg.activeProfileID
                let it = item(p.name, #selector(switchProfile(_:)), "",
                              active ? sym("checkmark") : nil)
                it.representedObject = p.id
                profMenu.addItem(it)
            }
            profItem.submenu = profMenu
            menu.addItem(profItem)
        }

        menu.addItem(.separator())
        // Mirrors Settings ▸ General. It's a display preference rather than an action, so
        // it stays available while busy.
        //
        // Worded as the action it performs rather than carrying a checkmark. Both are
        // ordinary on macOS — "Show/Hide Sidebar" is this exact pattern — and with a symbol
        // in every row there is no checkmark column left to report state in anyway.
        let showingName = cfg.general.menubar.showEndpointName
        let nameItem = item(showingName ? "Hide endpoint name" : "Show endpoint name",
                            #selector(toggleEndpointName), "",
                            sym(showingName ? "eye.slash" : "eye"))
        // Only has a visible effect once connected, since the title is empty
        // otherwise. Say so rather than letting a toggle appear to do nothing.
        if case .connected = state {} else {
            nameItem.toolTip = "Takes effect in the menu bar while connected"
        }
        menu.addItem(nameItem)
        menu.addItem(item("Refresh status", #selector(doRefresh), "r", sym("arrow.clockwise")))
        menu.addItem(item("Status…", #selector(openStatus as () -> Void), Self.statusKey, sym("waveform.path.ecg")))
        // Set explicitly, though macOS 26 would supply a gear here regardless. Better ours
        // than one that appears by magic in exactly one row.
        menu.addItem(item("Settings…", #selector(openSettings), ",", sym("gearshape")))
        menu.addItem(item("About AnywayConnect", #selector(showAbout), "", sym("info.circle")))
        addUpdateItem(to: menu)
        menu.addItem(.separator())
        // A boxed cross, as Rectangle and Karabiner both use for Quit. `power` read as
        // "shut down the machine" rather than "close this app".
        //
        // `.rectangle`, which is landscape at 18x14, not `.square`/`.app` — those two are
        // the same 15x14 glyph as each other, so swapping between them changes nothing.
        menu.addItem(item("Quit AnywayConnect", #selector(quitApp), "q", sym("xmark.rectangle")))
        return Self.showingImages(menu)
    }

    /// The rows that act on a connected session: Disconnect (⌘D) and, under it,
    /// Reconnect (⇧⌘D). Static so the window-keys harness checks them without the
    /// live config.
    static func connectionItems(busy: Bool, reconnect: Reconnect.Plan, target: AnyObject?) -> [NSMenuItem] {
        let disc = menuItem("Disconnect", #selector(AppDelegate.disconnectMenu), "d", symbol("bolt.slash"), target)
        // `disconnectMenu()` returns immediately on `busy`, so mid-operation this
        // row was live-looking and inert: clicking it did nothing, silently. And
        // `state` is still `.connected` throughout a teardown, so this is exactly
        // the row the user reaches for when a disconnect is taking its time.
        disc.isEnabled = !busy
        let rec = menuItem("Reconnect", #selector(AppDelegate.reconnectMenu), Self.reconnectKey,
                           symbol("arrow.triangle.2.circlepath"), target)
        rec.keyEquivalentModifierMask = reconnectModifiers
        // Enabled exactly when requestReconnect() would go ahead: not while busy, and
        // not when the session's endpoint is in no profile any more (said in the tooltip).
        if case .reconnect = reconnect { rec.isEnabled = true } else { rec.isEnabled = false }
        if case .refused(.endpointGone) = reconnect { rec.toolTip = Reconnect.endpointGoneText }
        return [disc, rec]
    }

    /// Ask AppKit to actually draw the images this menu has been given.
    ///
    /// macOS 27 took that decision away from the app: `NSMenuItem.image`'s own
    /// documentation now says "AppKit determines the visibility of menu item images, and
    /// will typically hide images", and what it hides in practice is every SF Symbol —
    /// so the whole symbol column vanished while the drawn `statusDot` stayed. The
    /// released v1.0.0 still shows its symbols on the same OS because the behaviour is
    /// keyed to the SDK a binary was linked against (that build: 15.5, ours: 26.5+), so
    /// nothing in this app's own history caused it and nothing in it can be reverted to
    /// get the symbols back. The opt-out is `preferredImageVisibility = .visible`.
    ///
    /// Set through the ObjC runtime rather than the typed API because the property is
    /// macOS 27 SDK-only, and build-app.sh compiles against whatever SDK the local
    /// toolchain has — naming it directly would break the build on Xcode 26, and on
    /// GitHub Actions, where v1.0.0 was built. `responds(to:)` makes it a no-op on
    /// macOS 26 and earlier, which never hid these images in the first place.
    ///
    /// Applied to every item carrying an image, including the non-symbol status dot:
    /// the documentation's "typically" promises nothing about what a later release will
    /// keep drawing, and the one thing worth preventing is this happening again.
    /// Recursive, so the "All endpoints" and "Profile" submenus are covered too.
    private static func showingImages(_ menu: NSMenu) -> NSMenu {
        for i in menu.items {
            if i.image != nil, i.responds(to: Self.setPreferredImageVisibility) {
                // NSMenuItemImageVisibilityVisible. Spelled as a number because the enum
                // does not exist in the SDK this may be compiled against.
                i.setValue(NSNumber(value: 1), forKey: "preferredImageVisibility")
            }
            if let sub = i.submenu { _ = showingImages(sub) }
        }
        return menu
    }
    private static let setPreferredImageVisibility = Selector(("setPreferredImageVisibility:"))

    /// Mark an endpoint row: connected, connecting, or neither.
    ///
    /// Only the endpoint you are on is marked. Giving every endpoint a globe filled the
    /// column with a glyph that said nothing — each row is an endpoint, so drawing that on
    /// all of them is noise, and it left the one row that mattered competing with a dozen
    /// identical neighbours. An unmarked row gets `blankMark`, not nil, which is what
    /// keeps it lined up with its marked neighbours.
    ///
    /// Still a literal tick, as a macOS menu uses for "this is the current one" — the Wi-Fi
    /// menu included — but in the image column rather than the checkmark column beside it.
    /// `.on`/`.mixed` reserved a second column no other row wanted, which indented the rows
    /// carrying symbols away from the rows that weren't.
    ///
    /// An earlier attempt put a custom `ellipsis` in the *state* column and it sat out of
    /// line: a 13x5 symbol where AppKit expects ~18x17. In the image column that constraint
    /// is gone, so a connect in progress can be shown honestly.
    ///
    /// An image survives `isEnabled = false`, which matters: every endpoint row is disabled
    /// while busy, and the in-progress mark has to show precisely then.
    private func mark(_ item: NSMenuItem, _ key: String) {
        if case let .connected(connectedKey, _) = state, connectedKey == key {
            item.image = sym("checkmark")
        } else if busy, connectingKey == key {
            item.image = sym("ellipsis")
        } else {
            item.image = Self.blankMark
        }
    }

    /// An SF Symbol for a menu row, or nil if this OS does not have that symbol.
    ///
    /// A row's image is what sets the title's left edge, and on macOS 27 that is *per
    /// row*: a nil image means no indent at all. It did not used to be — a menu reserved
    /// the column per section between separators, so one image anywhere in a section
    /// lined up every title in it, which is why unmarked rows used to sit correctly
    /// beside marked ones. That reservation is gone (the same image-visibility change
    /// `showingImages(_:)` works around), and without it the three endpoint rows, nil
    /// while disconnected, sat 22pt left of every other row in the menu. So nil from
    /// here is turned into `blankMark` by whoever assigns it, and the only rows with a
    /// genuinely absent image are the ones AppKit never draws anyway.
    ///
    /// macOS 26 supplies a gear for "Settings…" unasked, and it was that lone image
    /// indenting one section and nothing else that made the padding look arbitrary.
    private func sym(_ name: String) -> NSImage? { Self.symbol(name) }
    static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    /// The image column, reserved but empty: a fully transparent image in the same
    /// geometry a real mark occupies.
    ///
    /// Only the endpoint you are on carries a tick, and only one profile is active, so
    /// most rows in those two sections have nothing to show. Before macOS 27 they could
    /// be left nil and still line up; now a nil image collapses that row's title flush
    /// to the menu's left edge, and a menu with marked and unmarked rows in it ends up
    /// with two different left edges. This is what an unmarked row gets instead.
    ///
    /// Transparent rather than, say, a dimmed glyph: the row has nothing to say, and the
    /// only job here is the 22pt the column is worth. Nothing is drawn into the bitmap,
    /// so it cannot be a visible blob in either appearance, and at the same 16pt as
    /// `statusDot` it cannot change a row's height either.
    ///
    /// A `static let`, because the menu is rebuilt on every 8s status poll and this would
    /// otherwise be a fresh allocation per unmarked row per rebuild. Appearance-
    /// independent, unlike `statusDot`, so there is nothing to invalidate.
    ///
    /// `showingImages(_:)` will tell this one to be visible along with the rest. That is
    /// harmless — there is nothing in it to see.
    static let blankMark: NSImage = {
        let img = NSImage(size: NSSize(width: 16, height: 16))
        // Gives it a real, fully transparent representation; an NSImage with no
        // representation at all is not reliably treated as an image to make room for.
        img.lockFocus()
        img.unlockFocus()
        return img
    }()

    /// A coloured status dot, drawn rather than borrowed from SF Symbols.
    ///
    /// Centred in the same 16pt box the symbols occupy, so the column keeps one geometry:
    /// a bare `circle.fill` at dot size would be narrower than its neighbours and sit off
    /// their axis. Colour is the whole point — the same green, amber and grey the Settings
    /// pane already uses for the helper's state, so the two read as one vocabulary.
    ///
    /// Resolved against the appearance in force when it is drawn. The menu is rebuilt on
    /// every status poll, so a switch to dark mode is picked up within seconds.
    private static func statusDot(_ color: NSColor) -> NSImage {
        let box: CGFloat = 16, diameter: CGFloat = 9
        let img = NSImage(size: NSSize(width: box, height: box))
        img.lockFocus()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: (box - diameter) / 2, y: (box - diameter) / 2,
                                    width: diameter, height: diameter)).fill()
        img.unlockFocus()
        return img
    }

    // Both of these fall back to `blankMark` rather than leaving the image nil, so that
    // every row this menu can emit reserves the column — including a row passed nil
    // deliberately, and a row whose `sym(_:)` came back nil because the symbol is not on
    // this OS. One left edge per menu, in every state.
    @discardableResult
    private func addDisabled(_ menu: NSMenu, _ title: String, _ image: NSImage?) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        i.image = image ?? Self.blankMark
        menu.addItem(i)
        return i
    }
    private func item(_ title: String, _ action: Selector, _ key: String,
                      _ image: NSImage?) -> NSMenuItem {
        Self.menuItem(title, action, key, image, self)
    }
    private static func menuItem(_ title: String, _ action: Selector, _ key: String,
                                 _ image: NSImage?, _ target: AnyObject?) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = target
        i.image = image ?? blankMark
        return i
    }

    func notify(_ text: String) {
        guard ConfigStore.shared.config.general.notificationsEnabled else { return }
        UserNotifier.shared.post(text)
    }
}

extension AppDelegate: NSMenuDelegate {
    /// The one place opening the menu can cause a lookup, and only for a result over
    /// a minute old (or none at all). The submenus have no delegate, so only the top
    /// level gets here.
    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        publicIP.menuWillOpen()
    }

    func menuDidClose(_ menu: NSMenu) {
        if openMenu === menu { openMenu = nil }
    }
}
