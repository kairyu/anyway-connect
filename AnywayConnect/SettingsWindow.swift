import AppKit
import ServiceManagement
import UniformTypeIdentifiers

// ── Settings window ──────────────────────────────────────────────────────────
// Follows the macOS settings-window conventions collected by usagimaru
// (https://zenn.dev/usagimaru/articles/b2a328775124ef), which fill in the gaps
// the current HIG leaves implicit:
//
//   • NSToolbar in `.preference` style, tabs always carrying both icon + label,
//     with user customization disabled.
//   • Modeless: every change applies and persists immediately. No Save, Cancel,
//     Apply or Done buttons anywhere.
//   • Only the close button is enabled. Zoom (as "+" Zoom, not Full Screen) is
//     offered only on panes holding a scrollable list; minimize never is.
//   • Escape and ⌘. close the window.
//   • The window title tracks the active pane; the last-used pane is restored.
//   • The window resizes to each pane with animation, honouring Reduce Motion,
//     and the outgoing pane is hidden so content isn't drawn mid-resize.
//   • Two-column form: right-aligned 13pt regular headings ending in a colon,
//     8pt between columns, 11pt secondary-label description text.

private let kLastPaneKey = "SettingsLastPaneIdentifier"

/// Width of the content column: the widest input field, the hints, and the status
/// rows all use it, so the pane has one flush right edge and — more importantly —
/// a width that no text change can alter.
let kHintWidth: CGFloat = 400

/// Status-row text width, sized so the button column right-aligns inside
/// kHintWidth: 12pt light + 6pt gap + text + 8pt gap + widest button group.
let kStatusTextWidth: CGFloat = 200

/// Window subclass: Escape / ⌘. closes, plus the pane-fitting resize animation.
final class SettingsWindow: NSWindow {
    /// True while the window is being resized to fit a pane, so a programmatic
    /// resize isn't mistaken for a user drag and tab clicks can be ignored.
    private(set) var isFittingPane = false

    var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }

    /// Duration scaled by how far the frame has to travel: 0.2s for a nudge,
    /// up to 0.7s for a full-height change. A fixed duration is what makes the
    /// stock resize feel abrupt on big jumps and sluggish on small ones.
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval {
        let minDuration = 0.2, maxDuration = 0.7
        let delta = max(abs(newFrame.width - frame.width), abs(newFrame.height - frame.height))
        let reference = NSScreen.main?.frame.height ?? 800
        return minDuration + (maxDuration - minDuration) * min(delta / reference, 1.0)
    }

    /// Resize to a content size with the title bar staying put, rather than the
    /// window growing symmetrically about its centre.
    func fit(contentSize: NSSize, animate: Bool, completion: @escaping () -> Void) {
        let contentFrame = frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        let heightDiff = frame.height - contentFrame.height
        let newFrame = NSRect(x: frame.origin.x, y: frame.origin.y + heightDiff,
                              width: contentFrame.width, height: contentFrame.height)
        isFittingPane = true
        // setFrame(_:display:animate:) blocks for the animation's duration, so
        // the completion runs once the frame has actually settled.
        setFrame(newFrame, display: true, animate: animate && !reduceMotion)
        isFittingPane = false
        completion()
    }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let general = GeneralPane()
    let profiles = ProfilesPane()
    let aiAssistants = AIAssistantsPane()
    private var tabVC: SettingsTabViewController!

    convenience init() {
        // Placeholder frame; the tab controller sizes the window per pane.
        let win = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
                                 styleMask: [.titled, .closable],
                                 backing: .buffered, defer: false)
        // Zoom appears as the traditional "+" Zoom rather than Full Screen.
        win.collectionBehavior.insert(.fullScreenAuxiliary)
        self.init(window: win)
        buildUI()
    }

    private func buildUI() {
        guard let window = window else { return }

        let tab = SettingsTabViewController()
        tab.tabStyle = .toolbar

        let panes: [(SettingsPane, String, String)] = [
            (general,  "General",  "gearshape"),
            (profiles, "Profiles", "list.bullet.rectangle"),
            (aiAssistants, "AI Assistants", "sparkles"),
        ]
        for (vc, label, symbol) in panes {
            vc.title = label
            let item = NSTabViewItem(viewController: vc)
            item.identifier = label
            item.label = label
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            tab.addTabViewItem(item)
        }

        tabVC = tab
        window.contentViewController = tab
        window.toolbarStyle = .preference
        window.toolbar?.allowsUserCustomization = false
        window.toolbar?.displayMode = .iconAndLabel
        window.delegate = self
        window.center()

        // Restore the pane last used, per "Restore the last-displayed panel".
        if let saved = UserDefaults.standard.string(forKey: kLastPaneKey),
           let idx = panes.firstIndex(where: { $0.1 == saved }) {
            tab.selectedTabViewItemIndex = idx
        }
    }

    func reloadFromConfig() {
        general.reload()
        profiles.reload()
        aiAssistants.reload()
    }

    func windowWillClose(_ notification: Notification) {
        general.stopHelperPolling()
    }
}

// ── Tab controller ───────────────────────────────────────────────────────────

// Switching panes is sequenced deliberately, following MacAppSettingsUI:
//
//   1. A blank stand-in replaces the outgoing pane, so no real content is drawn
//      stretched while the frame is in motion.
//   2. The window animates to the incoming pane's size.
//   3. Only once the frame has settled is the pane put in place and cross-faded.
//
// Letting NSTabViewController's own `.crossfade` run concurrently with its
// automatic window resize is what made the transition look janky: the content
// was being scaled and faded against a frame that was still moving.
final class SettingsTabViewController: NSTabViewController {
    private let standIn = NSView()
    private var presentingItem: NSTabViewItem?
    private var hasAppeared = false

    private var settingsWindow: SettingsWindow? { view.window as? SettingsWindow }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The fade is run by hand after the resize, not by the tab view.
        transitionOptions = []
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        hasAppeared = true
        if let item = tabView.selectedTabViewItem { present(item, animate: false) }
    }

    override func tabView(_ tabView: NSTabView, shouldSelect tabViewItem: NSTabViewItem?) -> Bool {
        // Ignore a repeat click on the current tab, and any click landing while
        // a transition is still running.
        if let tabViewItem, presentingItem === tabViewItem { return false }
        if settingsWindow?.isFittingPane == true { return false }
        return super.tabView(tabView, shouldSelect: tabViewItem)
    }

    override func transition(from fromViewController: NSViewController,
                             to toViewController: NSViewController,
                             options: NSViewController.TransitionOptions = [],
                             completionHandler completion: (() -> Void)? = nil) {
        // Stand a blank view in for the outgoing pane, then report done. The
        // incoming pane is placed later, once the window has finished resizing.
        if let container = fromViewController.view.superview {
            standIn.frame = container.bounds
            container.replaceSubview(fromViewController.view, with: standIn)
        }
        completion?()
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let tabViewItem else { return }
        present(tabViewItem, animate: hasAppeared)
    }

    private func present(_ item: NSTabViewItem, animate: Bool) {
        guard let win = settingsWindow, let pane = item.viewController as? SettingsPane else { return }
        presentingItem = item
        pane.loadViewIfNeeded()

        applySizeLimits(for: pane, in: win)
        win.fit(contentSize: pane.paneContentSize(), animate: animate) { [weak self] in
            guard let self = self else { return }
            self.placePane(pane, fade: animate)
            // "Update the window title to match the currently displayed panel."
            win.title = pane.title ?? item.label
            self.applyWindowButtons(for: pane, in: win)
            pane.applyFocus(in: win)
            if let id = item.identifier as? String {
                UserDefaults.standard.set(id, forKey: kLastPaneKey)
            }
        }
    }

    /// Swap the stand-in for the real pane in one transaction so no intermediate
    /// size is drawn, cross-fading the container as it goes.
    private func placePane(_ pane: SettingsPane, fade: Bool) {
        // Resizing the window by hand leaves the tab view holding whatever size
        // it had before, so reconcile the container with the new content rect
        // before handing the pane its frame. Skipping this leaves the pane
        // sized against a stale (and sometimes zero-height) container, which
        // renders as an empty window.
        tabView.frame = view.bounds

        guard let container = standIn.superview ?? pane.view.superview else { return }

        if fade, !(settingsWindow?.reduceMotion ?? false) {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.18
            t.timingFunction = CAMediaTimingFunction(name: .easeOut)
            container.wantsLayer = true
            container.layer?.add(t, forKey: "paneFade")
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pane.view.autoresizingMask = [.width, .height]
        pane.view.frame = container.bounds
        if standIn.superview === container {
            container.replaceSubview(standIn, with: pane.view)
        }
        view.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    /// Zoom / resizing only for panes holding a scrollable list; minimize never.
    private func applyWindowButtons(for pane: SettingsPane, in win: NSWindow) {
        if pane.isResizablePane { win.styleMask.insert(.resizable) }
        else { win.styleMask.remove(.resizable) }
        win.standardWindowButton(.miniaturizeButton)?.isEnabled = false
    }

    private func applySizeLimits(for pane: SettingsPane, in win: NSWindow) {
        guard pane.isResizablePane else {
            win.contentMinSize = .zero
            win.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                        height: CGFloat.greatestFiniteMagnitude)
            return
        }
        let natural = pane.paneContentSize()
        let minHeight = pane.minimumContentHeight ?? max(260, natural.height - 220)
        win.contentMinSize = NSSize(width: pane.minimumWidth, height: minHeight)
        win.contentMaxSize = NSSize(width: 1400, height: 1200)
    }
}

// ── Shared pane scaffolding ──────────────────────────────────────────────────

class SettingsPane: NSViewController {
    /// Natural pane width, applied at low priority so resizing still works.
    var naturalWidth: CGFloat { 520 }
    var minimumWidth: CGFloat { 440 }
    var padding: CGFloat { 20 }
    /// True for panes containing a scrollable list, which per the guideline may
    /// offer the zoom button and window resizing.
    var isResizablePane: Bool { false }
    /// True for a pane whose content stretches to the window's height (its lists
    /// grow), so the body is pinned to the bottom instead of floating at the top.
    var fillsHeight: Bool { false }
    /// The smallest content height the window may be resized to; nil keeps the
    /// default allowance below the natural height.
    var minimumContentHeight: CGFloat? { nil }

    /// Subclasses return the pane's single root content view.
    func content() -> NSView { NSView() }

    /// The pane's content, as content() returned it.
    private var body: NSView?
    /// body's fitting height when measuredSize was last set.
    private var measuredBodyHeight: CGFloat = 0

    override func loadView() {
        let root = NSView()
        let body = content()
        self.body = body
        body.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(body)

        let naturalW = root.widthAnchor.constraint(equalToConstant: naturalWidth)
        naturalW.priority = .defaultLow
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: root.topAnchor, constant: padding),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: padding),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -padding),
            fillsHeight
                ? body.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -padding)
                : body.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -padding),
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumWidth),
            naturalW,
        ])
        view = root
    }

    /// Measured once, before the pane is ever placed in the window. Measuring
    /// later would read back whatever frame the previous pane left behind.
    private var measuredSize: NSSize = .zero

    override func viewDidLoad() {
        super.viewDidLoad()
        view.layoutSubtreeIfNeeded()
        measuredSize = view.fittingSize
        measuredBodyHeight = body?.fittingSize.height ?? 0
        // NSTabViewController holds the selected pane at its preferredContentSize
        // (priority 501, above the window's stay-put), which would pull a pane whose
        // lists follow the window back to this size after every resize. The window is
        // fitted from paneContentSize() either way.
        if !fillsHeight { preferredContentSize = measuredSize }
    }

    /// For a fixed-size pane whose rows can collapse (General's helper detail line):
    /// measures the content again after a row was shown or hidden and, when the pane
    /// is the one on screen, fits the window to it, so no empty row is left behind and
    /// nothing is clipped. The body is measured rather than the root view, whose
    /// fitting size on screen would include the window's own frame.
    func contentHeightChanged() {
        guard isViewLoaded, !fillsHeight, let body, measuredSize.height > 0 else { return }
        let h = body.fittingSize.height
        guard abs(h - measuredBodyHeight) >= 0.5 else { return }
        measuredSize.height = max(1, measuredSize.height + h - measuredBodyHeight)
        measuredBodyHeight = h
        preferredContentSize = measuredSize
        if let win = view.window as? SettingsWindow, view.superview != nil, !win.isFittingPane {
            win.fit(contentSize: NSSize(width: win.contentLayoutRect.width, height: measuredSize.height),
                    animate: win.isVisible) {}
        }
    }

    /// The content size the window should take for this pane.
    func paneContentSize() -> NSSize {
        if measuredSize.width > 0 && measuredSize.height > 0 { return measuredSize }
        view.layoutSubtreeIfNeeded()
        return view.fittingSize
    }

    // MARK: - Focus and tab order

    /// Controls in the order Tab should walk them. The first also becomes the
    /// pane's initial first responder.
    ///
    /// Without this AppKit derives the loop geometrically and, since only text
    /// fields join it unless Full Keyboard Access is on, focus landed on
    /// whichever text field happened to come first — "Max retries", four rows
    /// down — and tabbing skipped every pop-up and checkbox.
    var focusChain: [NSView] { [] }

    func applyFocus(in window: NSWindow) {
        let chain = focusChain
        guard !chain.isEmpty else {
            window.initialFirstResponder = nil
            window.makeFirstResponder(nil)
            return
        }
        window.autorecalculatesKeyViewLoop = false
        for (i, v) in chain.enumerated() {
            v.nextKeyView = chain[(i + 1) % chain.count]
        }
        window.initialFirstResponder = chain[0]
        window.makeFirstResponder(chain[0])
    }

    // MARK: - Form builders

    /// Right-aligned heading: system font, regular, 13pt, ends with a colon.
    func formLabel(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 13)
        l.alignment = .right
        return l
    }

    func label(_ s: String) -> NSTextField { NSTextField(labelWithString: s) }

    /// Description text: 11pt, secondary label colour.
    ///
    /// Always width-constrained. An unconstrained label reports its whole string
    /// as its intrinsic width, and since the window sizes itself to the pane's
    /// fittingSize, that let a *text change* resize the window — visibly, because
    /// the helper status polls every two seconds. Pinning the width moves the
    /// variation into wrapped height instead, and callers that must not move at
    /// all use `fixedLines:` to reserve the space up front.
    func hint(_ s: String, width: CGFloat = kHintWidth, fixedLines: Int? = nil) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.isSelectable = false
        l.translatesAutoresizingMaskIntoConstraints = false
        l.preferredMaxLayoutWidth = width
        l.widthAnchor.constraint(equalToConstant: width).isActive = true
        if let lines = fixedLines {
            l.maximumNumberOfLines = lines
            // Reserve the full height regardless of the current string, so swapping
            // in a shorter or longer message cannot shift anything below it.
            let lineHeight = ceil(l.font!.boundingRectForFont.height)
            l.heightAnchor.constraint(equalToConstant: lineHeight * CGFloat(lines)).isActive = true
        }
        return l
    }

    /// Small coloured dot for a status row. An SF Symbol rather than a drawn
    /// circle so it picks up the system's rendering and stays crisp at any scale.
    func statusLight() -> NSImageView {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        v.symbolConfiguration = .init(pointSize: 9, weight: .regular)
        v.contentTintColor = .tertiaryLabelColor
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 12).isActive = true
        return v
    }

    /// Text beside a status light. Width-pinned so the button column to its right
    /// lands in the same place on every row and can't move as the text changes.
    func statusText(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 13)
        l.lineBreakMode = .byTruncatingTail
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: kStatusTextWidth).isActive = true
        return l
    }

    /// Single-line hint for values that are inherently long, like filesystem
    /// paths: truncated in the middle (which keeps both ends readable) with the
    /// full text in a tooltip so nothing is actually lost.
    func pathHint(_ s: String, width: CGFloat = kHintWidth) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.lineBreakMode = .byTruncatingMiddle
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: width).isActive = true
        return l
    }

    func check(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: action)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    func field(width: CGFloat, id: String, delegate: NSTextFieldDelegate?) -> NSTextField {
        let tf = NSTextField()
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.identifier = NSUserInterfaceItemIdentifier(id)
        tf.delegate = delegate
        tf.widthAnchor.constraint(equalToConstant: width).isActive = true
        return tf
    }

    func button(_ title: String, _ action: Selector, width: CGFloat? = nil,
                small: Bool = false) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        if small { b.controlSize = .small; b.font = .systemFont(ofSize: 11) }
        b.translatesAutoresizingMaskIntoConstraints = false
        if let w = width { b.widthAnchor.constraint(equalToConstant: w).isActive = true }
        return b
    }

    /// Small square icon button, as used for +/− beneath a list.
    func iconButton(_ symbol: String, _ action: Selector, tooltip: String) -> NSButton {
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

    /// Horizontal group of controls occupying one grid cell.
    func hrow(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .firstBaseline
        s.spacing = spacing
        return s
    }

    /// Two-column form: right-aligned headings, controls on the trailing side,
    /// 8pt between the columns.
    func form(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.columnSpacing = 8
        grid.rowSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        if grid.numberOfColumns > 1 { grid.column(at: 1).xPlacement = .leading }
        for r in 0..<grid.numberOfRows { grid.row(at: r).yPlacement = .center }
        return grid
    }

    /// Horizontal separator for a clear semantic division between groups.
    func separator() -> NSBox {
        let b = NSBox()
        b.boxType = .separator
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    func column(_ views: [NSView], spacing: CGFloat = 14) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = spacing
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }

    /// The "?" popover, shared by every help button in the window. A second click on the
    /// same button closes it.
    func showHelp(_ message: String, from sender: NSButton, store: inout NSPopover?) {
        showHelpPopover(message, from: sender, store: &store)
    }

    func notifyAppDelegate() {
        (NSApp.delegate as? AppDelegate)?.refresh()
    }
}

// ── General pane ─────────────────────────────────────────────────────────────
final class GeneralPane: SettingsPane, NSTextFieldDelegate {
    override var naturalWidth: CGFloat { 540 }

    private var showName: NSButton!
    private var showPublicIP: NSButton!
    private var publicIPHelp: NSButton!
    private var publicIPPopover: NSPopover?
    private var launchAtLogin: NSButton!
    private var checkUpdates: NSButton!
    private var checkNowButton: NSButton!
    /// Set by AppDelegate.openSettings() before the first reload. A protocol rather
    /// than AppUpdater, so a harness can show this pane without starting Sparkle.
    var updater: UpdaterControlling?
    private var autoReconnect: NSButton!
    private var showNotifications: NSButton!
    private(set) var notificationSettingsButton: NSButton!
    private(set) var loginItemSettingsButton: NSButton!
    /// Each button is named after the System Settings page it opens, in one pattern.
    static let loginItemsTitle = "Open Login Items…"
    static let notificationsTitle = "Open Notifications…"
    static let loginItemPageTip = "Opens System Settings > General > Login Items & Extensions, "
        + "where AnywayConnect's Open at Login entry is"
    static let notificationsPageTip = "Opens System Settings > Notifications > AnywayConnect, "
        + "for banner style, sound and the lock screen"
    static let backgroundItemPageTip = "Opens System Settings > General > Login Items & Extensions, "
        + "where AnywayConnect is allowed in the background"
    private var maxRetries: NSTextField!
    private var retryDelay: NSTextField!
    private(set) var openconnectField: NSTextField!
    private var activeProfilePopup: NSPopUpButton!
    private var profileIDsInPopup: [String] = []
    private var approvalLight: NSImageView!
    private var approvalText: NSTextField!
    private var installLight: NSImageView!
    private var installText: NSTextField!
    private var helperInstallButton: NSButton!
    private var helperRemoveButton: NSButton!
    private var helperApprovalButton: NSButton!
    /// The small line under Privileged helper: empty unless something needs doing.
    private(set) var helperVersionHint: NSTextField!
    /// Its grid row, collapsed while the line is empty.
    private(set) var helperDetailRow: NSGridRow?
    /// What the row last showed (showHelperDetail).
    private(set) var helperDetail: HelperDetail?
    private var helperDivider: NSBox!
    private var backendPopup: NSPopUpButton!
    /// The method's explanation and the route connects take now, behind a "?".
    private(set) var methodHelp: NSButton!
    private var methodPopover: NSPopover?
    private var helperTimer: Timer?
    private var loading = false
    /// Set by reload(with:detected:): the pane then shows the given config and never
    /// writes it.
    private var isDetached = false
    /// False until reload() has read the config. Unfilled, the checkboxes hold their
    /// unchecked defaults, and writing them would switch every option off.
    private var filled = false

    override func content() -> NSView {
        activeProfilePopup = NSPopUpButton()
        activeProfilePopup.target = self
        activeProfilePopup.action = #selector(apply)
        activeProfilePopup.translatesAutoresizingMaskIntoConstraints = false
        activeProfilePopup.widthAnchor.constraint(equalToConstant: 260).isActive = true

        showName = check("Show endpoint name in the menu bar", #selector(apply))
        showPublicIP = check("Show public IP in the menu", #selector(apply))
        // The explanation sits behind a "?" rather than inline, to keep the pane
        // clean; the button's tooltip carries the same text for a quick look.
        publicIPHelp = NSButton(title: "", target: self, action: #selector(showPublicIPHelp))
        publicIPHelp.bezelStyle = .helpButton
        publicIPHelp.controlSize = .small
        publicIPHelp.toolTip = Self.publicIPExplanation
        publicIPHelp.setAccessibilityLabel("About the public IP setting")
        publicIPHelp.translatesAutoresizingMaskIntoConstraints = false
        // Deliberately NOT wired to apply(): launch-at-login is a system registration,
        // not a value in our config file. Its truth lives in SMAppService.mainApp,
        // which the user can change in System Settings without telling us, so a stored
        // bool would be free to disagree with reality — the same class of bug that had
        // the privileged daemon reporting healthy while macOS had switched it off.
        launchAtLogin = check("Open at login", #selector(toggleLaunchAtLogin))
        // Not wired to apply() either: this is Sparkle's own setting, kept in its
        // defaults, and Sparkle's documentation asks apps not to shadow it.
        checkUpdates = check("Check for updates automatically", #selector(toggleAutomaticUpdateChecks))
        // The same action as the menu's Check for Updates…; Sparkle shows the result.
        checkNowButton = button("Check Now", #selector(checkForUpdatesNow))
        autoReconnect = check("Reconnect automatically if the tunnel drops", #selector(apply))
        showNotifications = check("Show notifications", #selector(notificationsToggled))
        showNotifications.toolTip = "Banners when connecting, connected, disconnected and when something fails. "
            + "macOS's own setting for AnywayConnect also applies."
        notificationSettingsButton = button(Self.notificationsTitle, #selector(openNotificationSettings))
        notificationSettingsButton.toolTip = Self.notificationsPageTip
        maxRetries = field(width: 52, id: "maxRetries", delegate: self)
        retryDelay = field(width: 52, id: "retryDelay", delegate: self)
        openconnectField = field(width: kHintWidth, id: "openconnectPath", delegate: self)
        // "Automatic" is how macOS labels a field whose value it works out for
        // you; "blank = auto-detect" described the mechanism instead of the
        // result and read like a code comment.
        // The binary found when the field is empty is its placeholder, so no line
        // under the field is needed to say it (fill(from:detected:)).
        openconnectField.placeholderString = "Automatic"

        // Two rows because there are two things the user has to get done, but they
        // are NOT independent gates — they are consecutive phases of one
        // SMAppService.Status:
        //
        //   .notRegistered --register()--> .requiresApproval --user toggle--> .enabled
        //          ^                              |                              |
        //          +--------- unregister() -------+------------------------------+
        //
        // Registration comes first and creates the Login Items entry; approval is
        // only possible afterwards. So only four display states are reachable, one
        // per status: approved-but-unregistered cannot happen.
        approvalLight = statusLight()
        approvalText = statusText("—")
        installLight = statusLight()
        installText = statusText("—")

        // Which privileged backend to provision. Two genuinely different
        // mechanisms, and the choice isn't always the user's to make: an ad-hoc
        // signed build has no team, so the daemon's code requirement can never be
        // satisfied and PrivilegedClient fails closed. That build can still use the
        // sudo helper, so the option has to exist rather than being unreachable.
        backendPopup = NSPopUpButton()
        backendPopup.addItems(withTitles: [Self.daemonOptionTitle, Self.helperOptionTitle])
        backendPopup.target = self
        backendPopup.action = #selector(backendChanged)
        backendPopup.translatesAutoresizingMaskIntoConstraints = false
        backendPopup.widthAnchor.constraint(equalToConstant: 260).isActive = true
        if currentCodeIdentity() == nil {
            // Explained, not silently missing: the reason is a property of the
            // build, and a disabled item with a tooltip says so.
            backendPopup.item(at: 0)?.isEnabled = false
            backendPopup.toolTip = "The privileged daemon needs an Apple-issued signing "
                + "identity. This build is ad-hoc signed, so only the root helper can be used."
        }

        helperInstallButton = button("Install", #selector(installHelper))
        helperRemoveButton = button("Remove", #selector(removeHelper))
        // One button per row that macOS controls, at the row's right edge, named after
        // the page it opens; the tooltip gives the page's full path. Apple writes navigation paths with ">"
        // (as in "choose Apple menu > System Settings"), so follow that rather than
        // inventing a glyph.
        helperApprovalButton = button(Self.loginItemsTitle, #selector(openLoginItems))
        helperApprovalButton.toolTip = Self.backgroundItemPageTip
        loginItemSettingsButton = button(Self.loginItemsTitle, #selector(openLoginItems))
        loginItemSettingsButton.toolTip = Self.loginItemPageTip
        // The method's explanation and the "Currently:" line sit behind a "?", as the
        // public IP one does, so the pane stays a plain form. The tooltip follows the
        // poll; the popover is composed when it opens.
        methodHelp = NSButton(title: "", target: self, action: #selector(showMethodHelp))
        methodHelp.bezelStyle = .helpButton
        methodHelp.controlSize = .small
        methodHelp.toolTip = Self.daemonExplanation
        methodHelp.setAccessibilityLabel("About the privileged method")
        methodHelp.translatesAutoresizingMaskIntoConstraints = false
        // Under the Privileged helper row, a line saying what is required, what is
        // installed and why it needs an update, or what the button will do
        // (showHelperDetail()). Collapsed while all is well (the version is on the row),
        // so no empty row is left under it; the window is refitted when it appears.
        helperVersionHint = hint("", fixedLines: 1)
        helperVersionHint.lineBreakMode = .byTruncatingTail
        helperDivider = NSBox()
        helperDivider.boxType = .separator
        helperDivider.translatesAutoresizingMaskIntoConstraints = false

        // Held in locals purely so the padding below can find their rows by identity
        // instead of by number.
        let installStatusRow = statusRow(installLight, installText,
                                        [helperInstallButton, helperRemoveButton])
        let authStatusRow = statusRow(approvalLight, approvalText, [helperApprovalButton])
        // Centred rather than baseline-aligned: the help button has no text baseline.
        let publicIPRow = NSStackView(views: [showPublicIP, publicIPHelp])
        publicIPRow.orientation = .horizontal
        publicIPRow.alignment = .centerY
        publicIPRow.spacing = 4
        // Centred: the push button is taller than the checkbox.
        let updatesRow = trailingButtonRow(checkUpdates, checkNowButton)
        let notificationsRow = trailingButtonRow(showNotifications, notificationSettingsButton)
        let startUpRow = trailingButtonRow(launchAtLogin, loginItemSettingsButton)
        // Centred, like the public IP row: the help button has no text baseline.
        let methodRow = NSStackView(views: [backendPopup, methodHelp])
        methodRow.orientation = .horizontal
        methodRow.alignment = .centerY
        methodRow.spacing = 4

        let rows: [[NSView]] = [
            // First row, where macOS apps conventionally put this. It sits above the
            // divider even though it is a system registration rather than a stored
            // preference — the convention is what people look for, and being findable
            // matters more here than the tidiness of that boundary.
            [formLabel("Start up:"), startUpRow],
            // Next to Start up: both are the app's entries in System Settings.
            [formLabel("Notifications:"), notificationsRow],
            [formLabel("Updates:"), updatesRow],
            [formLabel("Active profile:"), activeProfilePopup],
            [formLabel("Menu bar:"), showName],
            [NSGridCell.emptyContentView, publicIPRow],
            [formLabel("Auto-reconnect:"), autoReconnect],
            [formLabel("Max retries:"), hrow([maxRetries, label("Delay:"), retryDelay, label("seconds")])],
            [formLabel("openconnect binary:"), openconnectField],
            // Everything above is app preference; everything below is system
            // integration. Padding alone was carrying that boundary too weakly.
            [helperDivider, NSGridCell.emptyContentView],
            [formLabel("Method:"), methodRow],
            // Ordered to match how macOS actually works: installing is what
            // creates the Login Items entry, so it has to come first. The row
            // below is meaningless until this one is green.
            [formLabel("Privileged helper:"), installStatusRow],
            [NSGridCell.emptyContentView, helperVersionHint],
            // Deliberately a fixed label rather than one that swaps between
            // "Background activity" and "Sudo rule" with the method. The grid sizes
            // its label column to the widest label, so a changing label would
            // resize the pane every time the method changed — the same class of
            // jitter that the hint widths were pinned to avoid. What differs
            // between methods is said in the status text instead.
            [formLabel("Authorization:"), authStatusRow],
        ]
        let grid = form(rows)

        // Rows are addressed by the view they contain, never by number. Hardcoded
        // indices here were silently wrong the moment a row was inserted at the top:
        // the merge intended for the divider landed on the "Detected:" row, which then
        // stretched across both columns and collided with the text at the foot of the
        // pane, while the divider itself was left stub-width. Nothing about that fails
        // to compile or trips a test — it just looks broken.
        func row(_ view: NSView) -> NSGridRow? {
            guard let i = rows.firstIndex(where: { $0.contains(where: { $0 === view }) })
            else { return nil }
            return grid.row(at: i)
        }
        // Merged across both columns and stretched, so the rule spans the pane.
        // Doing it inside this grid rather than splitting into two grids is what
        // keeps the label column aligned: a second grid would measure its own
        // widest label and the left edge would step.
        if let dividerRow = row(helperDivider) {
            dividerRow.mergeCells(in: NSRange(location: 0, length: grid.numberOfColumns))
            dividerRow.cell(at: 0).xPlacement = .fill
            dividerRow.topPadding = 16
        }
        row(methodRow)?.topPadding = 14            // Method
        row(installStatusRow)?.topPadding = 8      // Privileged helper
        row(helperVersionHint)?.topPadding = -4    // its detail, hugging the row above
        helperDetailRow = row(helperVersionHint)
        helperDetailRow?.isHidden = true           // until showHelperDetail() has a line
        row(authStatusRow)?.topPadding = 6         // Authorization
        return column([grid], spacing: 14)
    }

    /// A checkbox with a button at the right edge, as the Privileged helper row's buttons:
    /// the same content width and a spacer that takes the slack. Centred: the push
    /// button is taller than the checkbox.
    private func trailingButtonRow(_ check: NSButton, _ button: NSButton) -> NSStackView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        // The checkbox keeps its whole title; the spacer gives way instead.
        check.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [check, spacer, button])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: kHintWidth).isActive = true
        row.setHuggingPriority(.init(1), for: .horizontal)
        return row
    }
    /// light + text + right-aligned buttons, pinned to the content width so the
    /// two rows align with each other and with the fields above them.
    private func statusRow(_ light: NSImageView, _ text: NSTextField,
                           _ buttons: [NSButton]) -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [light, text, spacer] + buttons)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: kHintWidth).isActive = true
        // The spacer absorbs the slack, so hiding a button leaves the others put
        // instead of sliding them across the row.
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        stack.setHuggingPriority(.init(1), for: .horizontal)
        return stack
    }

    private func set(_ light: NSImageView, _ colour: NSColor) {
        light.contentTintColor = colour
    }

    // MARK: - Backend selection

    static let daemonOptionTitle = "Privileged daemon (recommended)"
    static let helperOptionTitle = "Root helper (sudo)"

    static let daemonExplanation =
        "Runs the tunnel as root over a channel only this signed app can use. "
        + "Needs an Apple-issued signing identity."
    static let helperExplanation =
        "Runs the tunnel as root through one sudo-approved script, with a rule "
        + "granting passwordless sudo for that script alone."
    private static let backendKey = "PrivilegedBackend"

    // Says plainly that this is a request to a third party, since that is the
    // whole reason it can be switched off.
    static let publicIPExplanation =
        "Asks Cloudflare (1.1.1.1) after each connect and disconnect, "
        + "and when the menu opens if the last check is over a minute old. "
        + "With split routing it asks twice, once over your network and once through the VPN, "
        + "and shows both addresses. "
        + "Turned off, the app makes no requests."

    @objc private func openNotificationSettings() { UserNotifier.openSystemSettings() }
    /// Saved as every other checkbox is; switching it on also posts one banner, so the
    /// user sees at once whether macOS shows them (and is asked, the first time).
    @objc private func notificationsToggled() {
        apply()
        guard !loading, !isDetached, filled, showNotifications.state == .on else { return }
        (NSApp.delegate as? AppDelegate)?.notify("Notifications are on.")
    }
    @objc private func showPublicIPHelp(_ sender: NSButton) {
        showHelp(Self.publicIPExplanation, from: sender, store: &publicIPPopover)
    }

    /// The selected method's explanation and the route connects take now.
    private func methodHelpText() -> String {
        (selectedBackend == .rootHelper ? Self.helperExplanation : Self.daemonExplanation)
            + "\n\n" + Self.currentPrivilegedRoute().currentlyLine
    }

    @objc private func showMethodHelp(_ sender: NSButton) {
        showHelp(methodHelpText(), from: sender, store: &methodPopover)
    }

    /// Which backend the UI is operating on.
    ///
    /// Stored in UserDefaults rather than the app config: it selects how this
    /// machine is provisioned, not something a config file should carry between
    /// machines. Defaults to the daemon when the build could actually use it, and
    /// to the helper when it can't, so the initial selection is always installable.
    private var selectedBackend: PrivilegedInstaller.Backend {
        get { Self.storedBackend }
        set {
            UserDefaults.standard.set(newValue == .rootHelper ? "rootHelper" : "daemon",
                                      forKey: Self.backendKey)
        }
    }

    /// The stored choice, readable without a pane: get_status words its advice for it.
    static var storedBackend: PrivilegedInstaller.Backend {
        if currentCodeIdentity() == nil { return .rootHelper }
        let raw = UserDefaults.standard.string(forKey: backendKey)
        return raw == "rootHelper" ? .rootHelper : .daemon
    }

    /// The privileged route connects take now, for the "Currently:" line below and
    /// for MCP get_status, so the two always say the same thing.
    static func currentPrivilegedRoute() -> PrivilegedRoute {
        let inUse: PrivilegedRoute.Method
        switch VPNRunner.shared.privilegedTransport() {
        case .daemon:          inUse = .daemon
        case .sudoHelper:      inUse = .rootHelper
        case .interactiveSudo: inUse = .none
        }
        // Gathered only when there is something to explain: it can cost an XPC probe.
        var daemon = PrivilegedRoute.DaemonState.usable
        let selected: PrivilegedRoute.Selected = storedBackend == .rootHelper ? .rootHelper : .daemon
        if inUse == .none && selected == .daemon {
            let client = PrivilegedClient.shared
            switch client.effectiveStatus {
            case .notRegistered:    daemon = .notInstalled
            case .requiresApproval: daemon = .waitingForApproval
            case .enabled:
                switch client.daemonCompatibility() {
                case .current:     daemon = .usable
                case .outdated:    daemon = .outdated
                case .unreachable: daemon = .notResponding
                }
            default:                daemon = .unavailable
            }
        }
        return .make(inUse: inUse, selected: selected, daemon: daemon,
                     rootHelperInstalled: FileManager.default.isExecutableFile(atPath: VPNRunner.shared.rootHelper))
    }

    @objc private func backendChanged() {
        selectedBackend = (backendPopup.indexOfSelectedItem == 1) ? .rootHelper : .daemon
        VPNRunner.shared.invalidateTransportCache()
        refreshHelperStatus()
    }

    // MARK: - Privileged helper

    /// Status can change outside the app — the user approving the background item
    /// in System Settings is the common case — so poll while the window is open.
    private func startHelperPolling() {
        refreshHelperStatus()
        guard helperTimer == nil else { return }
        helperTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshHelperStatus()
        }
    }

    func stopHelperPolling() {
        helperTimer?.invalidate()
        helperTimer = nil
    }

    /// The daemon's state for HelperDetail, from SMAppService's status and the
    /// version probe.
    static func daemonDetailState(_ status: SMAppService.Status,
                                  _ compat: PrivilegedClient.Compatibility?) -> HelperDetail.Daemon {
        switch status {
        case .notRegistered:    return .notInstalled
        case .notFound:         return .unavailable
        case .requiresApproval: return .waitingForApproval
        default:
            switch compat ?? .unreachable {
            case .current(let v): return .current(version: v)
            // The number is high enough but the running daemon is another build
            // (runningDaemonIsBundledBuild), or the line would read v4 · v4 next to
            // "Update required" with no reason.
            case .outdated(let v, let expected): return v >= expected ? .olderBuild(installed: v) : .olderVersion(installed: v)
            case .unreachable:    return .notResponding
            }
        }
    }

    /// Rows for the SMAppService daemon backend.
    private func refreshDaemonRows() {
        let client = PrivilegedClient.shared
        // effectiveStatus, not status: a never-registered identifier reports .notFound,
        // which the default branch below explains as "unavailable in this build" and
        // disables Install for. That is right for an unsigned build and wrong for a
        // first install.
        let status = client.effectiveStatus
        // Probed once per refresh: it is an XPC round trip, and both the status
        // switch below and the version line need the answer.
        let compat: PrivilegedClient.Compatibility? =
            (status == .enabled) ? client.daemonCompatibility() : nil
        // The version the comparison actually used, so the two halves of the line
        // can't disagree ("required v1 · installed v1" next to "Update required").
        let required: Int
        if case .outdated(_, let expected) = compat { required = expected }
        else { required = client.expectedProtocolVersion }
        applyDaemonRows(status: status, compat: compat,
                        filesStale: status == .enabled && !PrivilegedInstaller.supportFilesMatchBundle(),
                        required: required, overridden: client.expectedVersionIsOverridden)
    }

    /// The daemon rows for a given state. Split from refreshDaemonRows() so a harness
    /// can show each state without reaching the real daemon.
    func applyDaemonRows(status: SMAppService.Status, compat: PrivilegedClient.Compatibility?,
                         filesStale: Bool, required: Int, overridden: Bool) {

        // Step 1 (installLight)  — is the daemon installed, and can this build talk to it?
        // Step 2 (approvalLight) — has macOS been told to allow it to run?
        //
        // Consecutive phases of one status, in this order. register() is what
        // creates the Login Items entry, so step 2 cannot be attempted until step 1
        // is done, and step 1 goes green as soon as registration succeeds.
        //
        // The version only becomes knowable once step 2 is satisfied, because
        // reading it means reaching the daemon over XPC — so step 1 reports a bare
        // "Installed" until then, and fills in the version afterwards.
        //
        // The Login Items button stays visible in every daemon state, rather than only
        // while approval is outstanding. macOS can switch a background item off
        // without the app being told — that is precisely how a working daemon here
        // ended up refusing to re-register with "Operation not permitted" — so the
        // route to the toggle must not depend on the app having correctly noticed.
        // It also stops the row's controls appearing and disappearing as the status
        // changes, which moved the layout around.
        helperApprovalButton.isHidden = false
        switch status {
        case .notRegistered:
            set(installLight, .tertiaryLabelColor)
            installText.stringValue = "Not installed"
            installText.textColor = .secondaryLabelColor
            helperInstallButton.title = "Install"
            helperInstallButton.isEnabled = true
            helperRemoveButton.isEnabled = false

            set(approvalLight, .tertiaryLabelColor)
            approvalText.stringValue = "Awaiting installation"
            approvalText.textColor = .secondaryLabelColor

        case .requiresApproval:
            // Installation genuinely succeeded; only the toggle is outstanding.
            set(installLight, .systemGreen)
            installText.stringValue = "Installed"
            installText.textColor = .labelColor
            helperInstallButton.title = "Install"
            helperInstallButton.isEnabled = false
            // Remove stays live: the only way to back out from inside the app.
            helperRemoveButton.isEnabled = true

            set(approvalLight, .systemOrange)
            approvalText.stringValue = "Waiting for your approval"
            approvalText.textColor = .labelColor

        case .enabled:
            helperRemoveButton.isEnabled = true

            switch compat ?? .unreachable {
            case .current:
                set(installLight, .systemGreen)
                installText.stringValue = "Installed"
                installText.textColor = .labelColor
                // The daemon protocol being current says nothing about the
                // root-owned support files it executes, and those do not update
                // when the app does. Offer the sync here or it is unreachable:
                // installDaemonBackend() checks for drift, but with the button
                // disabled there is no way to reach it — which is exactly how a
                // stale route-wrapper.sh kept running with no way to replace it
                // short of switching methods and reinstalling.
                helperInstallButton.title = filesStale ? "Update" : "Install"
                helperInstallButton.isEnabled = filesStale

                set(approvalLight, .systemGreen)
                approvalText.stringValue = "Allowed and running"
                approvalText.textColor = .labelColor

            case .outdated:
                // Amber on step 1, because the fault is the helper, not the
                // permission: it is allowed to run and is running. Connects are
                // falling back to sudo until it is replaced.
                set(installLight, .systemOrange)
                installText.stringValue = "Update required"
                installText.textColor = .labelColor
                // "Update" rather than "Reinstall": it mirrors the status word, and
                // re-registering really does swap in the newer bundled daemon.
                helperInstallButton.title = "Update"
                helperInstallButton.isEnabled = true

                set(approvalLight, .systemGreen)
                approvalText.stringValue = "Allowed and running"
                approvalText.textColor = .labelColor

            case .unreachable:
                set(installLight, .systemGreen)
                installText.stringValue = "Installed"
                installText.textColor = .labelColor
                helperInstallButton.title = "Reinstall"
                helperInstallButton.isEnabled = true

                set(approvalLight, .systemOrange)
                approvalText.stringValue = "Allowed, not responding"
                approvalText.textColor = .labelColor
            }

        default:   // .notFound — no bundled plist, or this build is not signed
            set(installLight, .tertiaryLabelColor)
            installText.stringValue = "Unavailable in this build"
            installText.textColor = .secondaryLabelColor
            helperInstallButton.title = "Install"
            helperInstallButton.isEnabled = false
            helperRemoveButton.isEnabled = false

            set(approvalLight, .tertiaryLabelColor)
            approvalText.stringValue = "Unavailable"
            approvalText.textColor = .secondaryLabelColor
        }

        // Drift in the support files is reported here too, because it is the reason
        // the button above became actionable and the protocol line alone wouldn't
        // explain why an otherwise healthy daemon has an Update offered.
        showHelperDetail(.daemon(Self.daemonDetailState(status, compat), required: required,
                                 overridden: overridden, filesStale: filesStale))
    }

    /// Rows for the sudo root-helper backend.
    ///
    /// Same two-row shape, different meanings. Row 1 is whether the helper binary
    /// is installed; row 2 is whether the NOPASSWD sudoers rule authorises it.
    /// `helperUsable` is the authoritative test because it runs `sudo -n helper
    /// version`, which proves the file, the grant and the version together — the
    /// separate file checks only exist to explain *which* half is missing.
    private func refreshRootHelperRows() {
        // Deliberately the one place this button stays hidden. In the daemon rows it is
        // always shown, because macOS can flip a background item off without telling
        // the app. This backend has no background item at all — its authorisation is a
        // sudoers rule — so Login Items would open on nothing relevant. That is a
        // different situation from "already allowed", which is what always-show exists
        // to cover.
        let st = PrivilegedInstaller.state()
        helperApprovalButton.isHidden = true

        if !st.canProvision {
            set(installLight, .tertiaryLabelColor)
            installText.stringValue = "Unavailable in this build"
            installText.textColor = .secondaryLabelColor
            helperInstallButton.title = "Install"
            helperInstallButton.isEnabled = false
            helperRemoveButton.isEnabled = st.helperPresent
            set(approvalLight, .tertiaryLabelColor)
            approvalText.stringValue = "Unavailable"
            approvalText.textColor = .secondaryLabelColor
            showHelperDetail(.rootHelper(.unavailable))
            return
        }

        if st.helperUsable {
            set(installLight, .systemGreen)
            installText.stringValue = "Installed"
            installText.textColor = .labelColor
            // Offer a refresh when the installed copies have drifted from the
            // bundle, since those copies are what actually run.
            let stale = !st.supportFilesUpToDate
            helperInstallButton.title = stale ? "Update" : "Install"
            helperInstallButton.isEnabled = stale
            helperRemoveButton.isEnabled = true

            set(approvalLight, .systemGreen)
            approvalText.stringValue = "Passwordless sudo rule active"
            approvalText.textColor = .labelColor
            showHelperDetail(.rootHelper(.usable(filesStale: stale)))
            return
        }

        // Not usable. Say which half is missing rather than just "not working".
        if st.helperPresent {
            set(installLight, .systemGreen)
            installText.stringValue = "Installed"
            installText.textColor = .labelColor
            helperInstallButton.title = "Repair"
            helperInstallButton.isEnabled = true
            helperRemoveButton.isEnabled = true

            set(approvalLight, .systemOrange)
            approvalText.stringValue = st.sudoersPresent
                ? "Sudo rule present but not working"
                : "No sudo rule — password needed"
            approvalText.textColor = .labelColor
            showHelperDetail(.rootHelper(st.sudoersPresent ? .ruleNotWorking : .noRule))
        } else {
            set(installLight, .tertiaryLabelColor)
            installText.stringValue = "Not installed"
            installText.textColor = .secondaryLabelColor
            helperInstallButton.title = "Install"
            helperInstallButton.isEnabled = true
            helperRemoveButton.isEnabled = st.sudoersPresent

            set(approvalLight, .tertiaryLabelColor)
            approvalText.stringValue = "Awaiting installation"
            approvalText.textColor = .secondaryLabelColor
            showHelperDetail(.rootHelper(.notInstalled))
        }
    }

    /// What the Privileged helper row says beside and under its status word: the
    /// version on the row when all is well, the small line under it when something
    /// needs doing, and the whole detail as the tooltip either way. Call after the
    /// row's word is set.
    func showHelperDetail(_ d: HelperDetail) {
        helperDetail = d
        helperVersionHint.stringValue = d.line ?? ""
        helperVersionHint.textColor = d.isWarning ? .systemOrange : .secondaryLabelColor
        helperVersionHint.toolTip = d.line
        let collapse = (d.line ?? "").isEmpty
        if let r = helperDetailRow, r.isHidden != collapse {
            r.isHidden = collapse
            contentHeightChanged()
        }
        if let v = d.version {
            let word = installText.stringValue
            let s = NSMutableAttributedString(string: word, attributes: [
                .font: installText.font ?? .systemFont(ofSize: 13), .foregroundColor: installText.textColor ?? .labelColor])
            s.append(NSAttributedString(string: "  " + v, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            installText.attributedStringValue = s
        }
        for v: NSView in [installLight, installText] { v.toolTip = d.tooltip }
        installText.setAccessibilityHelp(d.tooltip)
    }

    func refreshHelperStatus() {
        guard isViewLoaded else { return }
        // Keep the popup showing the stored choice: it can be changed from either
        // side (here, or by a build that cannot use the daemon at all).
        backendPopup.selectItem(at: selectedBackend == .rootHelper ? 1 : 0)

        switch selectedBackend {
        case .daemon:     refreshDaemonRows()
        case .rootHelper: refreshRootHelperRows()
        }
        // Polled alongside the helper so a change made in System Settings appears here
        // rather than only after the window is reopened.
        refreshLaunchAtLogin()

        // Say which privileged path connects will actually take, so the effect of
        // installing (or not) is visible rather than implied.
        methodHelp.toolTip = methodHelpText()
    }

    @objc private func installHelper() {
        switch selectedBackend {
        case .daemon:     installDaemonBackend()
        case .rootHelper: installRootHelperBackend()
        }
    }

    /// Run a privileged operation off the main thread, then put the window back.
    ///
    /// Two problems this solves, both caused by doing it inline. The authentication
    /// panel belongs to another process while our `waitUntilExit` blocks the main
    /// thread, so this window cannot redraw and looks frozen. And when the panel
    /// dismisses, focus does not return to an accessory app by itself — the window
    /// is left behind whatever was frontmost, which reads as it having closed.
    private func runPrivileged(_ failureTitle: String,
                               _ work: @escaping () throws -> Void) {
        // Whether to take focus back afterwards. Only if we had it: a user who
        // deliberately switched away during the panel shouldn't be yanked back.
        let wasActive = NSApp.isActive
        helperInstallButton.isEnabled = false
        helperRemoveButton.isEnabled = false

        DispatchQueue.global(qos: .userInitiated).async {
            var failure: String?
            do {
                try work()
            } catch PrivilegedInstaller.Failure.cancelled {
                failure = nil          // a normal choice, not an error
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                PrivilegedClient.shared.invalidateVersionCache()
                VPNRunner.shared.invalidateTransportCache()
                if wasActive, let w = self.view.window {
                    NSApp.activate()
                    w.makeKeyAndOrderFront(nil)
                }
                self.refreshHelperStatus()   // also restores the button states
                if let f = failure { self.warn(failureTitle, f) }
            }
        }
    }

    private func installDaemonBackend() {
        // The daemon runs the root-owned support files, not the bundled ones, and
        // they don't update when the app does. Refresh them first when they've
        // drifted — otherwise a fixed script sits in the bundle while the old one
        // keeps running. Skipped when they already match, so there's no
        // authentication panel for a no-op.
        let needsSupportFiles = !PrivilegedInstaller.state().supportFilesUpToDate
        // Only touch the registration when the daemon isn't already installed and
        // speaking our protocol. When just the support files drifted — the ordinary
        // case after a build that changed route-wrapper.sh or vpnc-script — copying
        // them IS the whole job.
        //
        // Re-registering regardless was not merely redundant, it could leave things
        // worse than it found them: unregister() succeeds, then register() is refused
        // because the background item's disposition is `disabled` (macOS reports that
        // as a flat "Operation not permitted"), and a working daemon has become no
        // daemon at all. Never give up a good registration we didn't need to replace.
        let daemonAlreadyCurrent = PrivilegedClient.shared.isUsable()
        runPrivileged("Couldn't install the privileged daemon") {
            try PrivilegedInstaller.refreshDaemonBackend(needsSupportFiles: needsSupportFiles,
                                                         daemonAlreadyCurrent: daemonAlreadyCurrent)
        }
    }

    private func installRootHelperBackend() {
        runPrivileged("Couldn't install the root helper") {
            try PrivilegedInstaller.install(.rootHelper)
        }
    }

    private func warn(_ title: String, _ detail: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        a.informativeText = detail
        if let w = view.window {
            a.beginSheetModal(for: w)
        } else {
            a.runModal()
        }
    }

    @objc private func removeHelper() {
        switch selectedBackend {
        case .daemon:
            runPrivileged("Couldn't remove the privileged daemon") {
                try PrivilegedClient.shared.unregister()
            }
        case .rootHelper:
            runPrivileged("Couldn't remove the root helper") {
                // Withdraws the sudo grant and the helper but keeps the support
                // files: the daemon backend needs those, so removing them would
                // break anyone switching methods.
                try PrivilegedInstaller.removeRootHelper()
            }
        }
    }

    /// Register or unregister the app as a login item.
    ///
    /// The checkbox is not the source of truth — the system is. So whatever happens
    /// here, the last thing we do is re-read the status and show that, rather than
    /// leaving the checkbox displaying what the user asked for after a failure.
    @objc private func toggleLaunchAtLogin() {
        let want = (launchAtLogin.state == .on)
        do {
            if want { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            warn(want ? "Couldn't turn on launch at login"
                      : "Couldn't turn off launch at login",
                 error.localizedDescription)
        }
        refreshLaunchAtLogin()
    }

    /// Mirror the system's view of the login item.
    ///
    /// Also called from the status poll, so flipping the switch in System Settings is
    /// reflected here without reopening the window.
    private func refreshLaunchAtLogin() {
        guard launchAtLogin != nil else { return }
        let status = SMAppService.mainApp.status
        // .requiresApproval means registered but not yet allowed to run, so it counts
        // as on: unregistering would be the wrong response to "waiting for you".
        launchAtLogin.state = (status == .enabled || status == .requiresApproval) ? .on : .off
        // Said in the tooltip rather than the title on purpose. The label sizes this
        // grid row, so making the text longer when approval is pending would widen the
        // whole pane and shift the layout every time the status changed.
        launchAtLogin.toolTip = status == .requiresApproval
            ? "Registered, but macOS is still waiting for you to allow it: "
              + "use Open Login Items… on this row"
            : "System Settings > General > Login Items & Extensions"
    }

    @objc private func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Sparkle's setting is the source of truth, so read it back after writing it.
    @objc private func toggleAutomaticUpdateChecks() {
        updater?.automaticallyChecksForUpdates = (checkUpdates.state == .on)
        reloadUpdateSettings()
    }

    @objc private func checkForUpdatesNow() {
        updater?.checkForUpdates()
        // Sparkle stops allowing a check while this one runs; the KVO notification
        // re-enables the button when it finishes.
        reloadUpdateSettings()
    }

    /// Show the updater's state. Internal so a harness can call it without `reload()`,
    /// which reads the config and polls the real helper.
    ///
    /// In a build that does not update, the checkbox is disabled rather than missing,
    /// and Check Now is hidden, as the menu hides Check for Updates….
    func reloadUpdateSettings() {
        guard checkUpdates != nil else { return }
        let enabled = updater?.decision == .enabled
        checkUpdates.isEnabled = enabled
        checkUpdates.state = enabled && (updater?.automaticallyChecksForUpdates ?? false) ? .on : .off
        checkNowButton.isHidden = !enabled
        checkNowButton.isEnabled = enabled && (updater?.canCheckForUpdates ?? false)
    }

    @objc private func updaterStateDidChange() {
        guard isViewLoaded else { return }
        reloadUpdateSettings()
    }

    override var focusChain: [NSView] {
        // Order follows the visible layout, so tabbing goes down the pane rather than
        // jumping about — which is why launchAtLogin leads now that it is the top row.
        [launchAtLogin, loginItemSettingsButton, showNotifications, notificationSettingsButton,
         checkUpdates, activeProfilePopup, showName, showPublicIP, autoReconnect,
         maxRetries, retryDelay, openconnectField]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Profiles added or renamed in the Profiles pane have to show up here
        // without the window being reopened.
        NotificationCenter.default.addObserver(
            self, selector: #selector(configDidChange),
            name: ConfigStore.didChangeNotification, object: nil)
        // Sparkle allows a check again once the running one ends.
        NotificationCenter.default.addObserver(
            self, selector: #selector(updaterStateDidChange),
            name: .updaterStateDidChange, object: nil)
    }

    @objc private func configDidChange() {
        // A detached pane (a harness) never reads the config.
        guard isViewLoaded, !isDetached else { return }
        reloadProfileList(from: ConfigStore.shared.config)
        // The menu bar can now toggle this too, so the checkbox has to follow or
        // the two would disagree while the window is open. Checkboxes only: text
        // fields are deliberately left alone, since reloading one would discard
        // whatever the user is part-way through typing.
        let showing = ConfigStore.shared.config.general.menubar.showEndpointName
        let wanted: NSControl.StateValue = showing ? .on : .off
        if showName.state != wanted {
            loading = true
            showName.state = wanted
            loading = false
        }
    }

    /// Rebuild only the profile popup, so a change elsewhere can't stomp on a
    /// field the user is currently editing.
    private func reloadProfileList(from c: AppConfig) {
        loading = true
        activeProfilePopup.removeAllItems()
        profileIDsInPopup = []
        let titles = Self.popupTitles(for: c.profiles)
        for (i, p) in c.profiles.enumerated() {
            activeProfilePopup.addItem(withTitle: titles[i])
            profileIDsInPopup.append(p.id)
        }
        if c.profiles.isEmpty {
            activeProfilePopup.addItem(withTitle: "No profiles")
        }
        activeProfilePopup.isEnabled = !c.profiles.isEmpty
        if let idx = profileIDsInPopup.firstIndex(of: c.activeProfileID) {
            activeProfilePopup.selectItem(at: idx)
        }
        loading = false
    }

    /// Menu titles for the popup.
    ///
    /// Nothing stops two profiles sharing a name — importing the same file twice
    /// is the obvious way in — and two identical menu entries make choosing one
    /// a coin flip. A shared name is qualified with its primary host, and
    /// anything still ambiguous after that gets an ordinal.
    static func popupTitles(for profiles: [Profile]) -> [String] {
        var nameCounts: [String: Int] = [:]
        for p in profiles { nameCounts[p.name, default: 0] += 1 }

        var titles: [String] = profiles.map { p in
            guard (nameCounts[p.name] ?? 0) > 1 else { return p.name }
            if let host = p.endpoints.first?.host, !host.isEmpty { return "\(p.name) — \(host)" }
            return p.name
        }

        let qualified = titles
        var dupes: [String: Int] = [:]
        for t in qualified { dupes[t, default: 0] += 1 }
        var used: [String: Int] = [:]
        for i in titles.indices where (dupes[qualified[i]] ?? 0) > 1 {
            used[qualified[i], default: 0] += 1
            titles[i] = "\(qualified[i]) (\(used[qualified[i]]!))"
        }
        return titles
    }

    func reload() {
        loadViewIfNeeded()
        isDetached = false
        let c = ConfigStore.shared.config
        fill(from: c, detected: VPNRunner.shared.openconnectPath())
        filled = true
    }

    /// Test-only: show `config` instead of the saved one. Never reads or writes
    /// ConfigStore.shared; apply() and configDidChange() do nothing afterwards. The
    /// helper rows still poll the real installation, as they do in the app.
    func reload(with config: AppConfig, detected: String) {
        loadViewIfNeeded()
        isDetached = true
        fill(from: config, detected: detected)
    }

    private func fill(from c: AppConfig, detected: String) {
        loading = true
        showName.state = c.general.menubar.showEndpointName ? .on : .off
        showPublicIP.state = c.general.menubar.showPublicIP ? .on : .off
        autoReconnect.state = c.general.autoReconnect.enabled ? .on : .off
        showNotifications.state = c.general.notificationsEnabled ? .on : .off
        maxRetries.stringValue = String(c.general.autoReconnect.maxRetries)
        retryDelay.stringValue = String(c.general.autoReconnect.retryDelaySeconds)
        openconnectField.stringValue = c.general.openconnectPath
        showDetected(detected)
        loading = false
        reloadProfileList(from: c)
        reloadUpdateSettings()
        startHelperPolling()
    }

    /// The binary found when the field is empty, as its placeholder and tooltip.
    private func showDetected(_ detected: String) {
        openconnectField.placeholderString = detected.isEmpty ? "Automatic" : "Automatic: \(detected)"
        openconnectField.toolTip = "Leave empty to use the one found automatically"
            + (detected.isEmpty ? "." : ": \(detected).")
    }

    /// Modeless: any control change writes through immediately.
    @objc private func apply() {
        guard !loading, !isDetached, filled else { return }
        ConfigStore.shared.update { c in
            c.general.menubar.showEndpointName = (showName.state == .on)
            c.general.menubar.showPublicIP = (showPublicIP.state == .on)
            c.general.autoReconnect.enabled = (autoReconnect.state == .on)
            c.general.notificationsEnabled = (showNotifications.state == .on)
            c.general.autoReconnect.maxRetries = Int(maxRetries.stringValue) ?? 5
            c.general.autoReconnect.retryDelaySeconds = Int(retryDelay.stringValue) ?? 5
            c.general.openconnectPath = openconnectField.stringValue.trimmingCharacters(in: .whitespaces)
            let sel = activeProfilePopup.indexOfSelectedItem
            if sel >= 0 && sel < profileIDsInPopup.count { c.activeProfileID = profileIDsInPopup[sel] }
        }
        showDetected(VPNRunner.shared.openconnectPath())
        notifyAppDelegate()
    }

    // Text fields commit when editing ends (tab away, click out, or Return).
    func controlTextDidEndEditing(_ obj: Notification) { apply() }
}

// ── Profiles pane ────────────────────────────────────────────────────────────
// Terminal ▸ Settings ▸ Profiles layout: the profile list on the left with
// + / − / duplicate / Import beneath it, the selected profile's form on the
// right. Modeless — edits persist as they are made.
final class ProfilesPane: SettingsPane, NSTableViewDataSource, NSTableViewDelegate,
                          NSTextFieldDelegate, NSTabViewDelegate {
    override var naturalWidth: CGFloat { 700 }
    override var minimumWidth: CGFloat { 620 }
    override var isResizablePane: Bool { true }

    private let sidebarWidth: CGFloat = 170

    private var profileTable: NSTableView!
    private var removeProfileButton: NSButton!
    private var innerTabs: NSTabView!
    private var detailPlaceholder: NSView!
    private var detailControls: [NSControl] = []
    private var endpointButtons: [NSControl] = []
    private var exceptionButtons: [NSControl] = []
    private var protocolPopup: NSPopUpButton!
    private var authgroupField: NSTextField!
    private var csdCheck: NSButton!
    private(set) var lanAutoCheck: NSButton!
    private(set) var exceptionTable: NSTableView!
    private(set) var endpointTable: NSTableView!
    private var excludeRadio: NSButton!
    private var includeRadio: NSButton!
    /// The Split tunnel line's notice (RoutingStatus.splitLineBadge): an icon and a
    /// short title at the line's right, the reason in its tooltip; hidden when there
    /// is nothing to say.
    private(set) var reconnectBadge: NSButton!
    private(set) var modeHelp: NSButton!
    private(set) var lanHelp: NSButton!
    private(set) var listHelp: NSButton!
    private var helpPopover: NSPopover?
    private(set) var listLabel: NSTextField!
    /// One per entry of the list, computed in updateRoutingTexts().
    private(set) var statuses: [EntryStatus] = []
    /// Entries removed while connected whose live update hasn't finished, every
    /// profile's. Shown as Removing… rows (RoutingStatus.removalPhase).
    private(set) var removals: [PendingRemoval] = []
    /// What each row of the list shows: an entry of the list, or a pending removal.
    enum ListRow: Equatable { case entry(Int), removal(Int) }
    /// Rebuilt by rebuildRows() before the list is reloaded.
    private(set) var rows: [ListRow] = []
    /// Each shown removal's phase, by its index in `removals`.
    private(set) var removalPhases: [Int: RemovalPhase] = [:]
    /// The Proxy tab: the Local VPN proxy's switch, status, rules and examples.
    private(set) var proxyTab: ProxyTab!

    // Seams for the screenshot harness, which must not depend on what is installed
    // or running on the machine it happens to run on. The app never changes them.
    var splitSupportCurrent: () -> Bool = { PrivilegedInstaller.splitTunnelSupportCurrent() }
    var resolverDir = "/etc/resolver"
    var sessionDir = "/var/run/anyway-connect"
    var sessionOwner: uid_t = 0
    var localProxy: () -> LocalVPNProxy? = { (NSApp.delegate as? AppDelegate)?.localProxy }
    /// The live-update view and the session's files for a profile, as the per-entry
    /// statuses read them.
    var routingStatus: (String) -> (live: MCPLiveStatus.Outcome, inputs: RoutingLiveInputs?) = { id in
        let d = NSApp.delegate as? AppDelegate
        return (d?.routingStatusView(profileID: id) ?? ProfilesPane.notConnected, d?.routingInputs)
    }
    static let notConnected = MCPLiveStatus.Outcome(seq: 0, state: .notConnected, message: "",
                                                    willRetry: false, profileID: nil)
    /// The app's saved-change count, which a removal waits to see evaluated.
    var liveChangeSeq: () -> Int = { (NSApp.delegate as? AppDelegate)?.liveLog.changeSeq ?? 0 }
    /// Set by reload(with:activeID:): the pane then edits only its working copy and
    /// never writes the config.
    private var isDetached = false
    /// False until reload() has read the config. Before that the working copy is
    /// empty, and persisting it would wipe every saved profile.
    private var filled = false

    private let protocols = ["anyconnect", "nc", "gp", "pulse", "f5", "fortinet", "array"]

    /// True when `currentIndex` names a real profile.
    ///
    /// With zero profiles `currentIndex` is -1, and a bare
    /// `currentIndex < working.count` check *passes* for -1 (-1 < 0) — which
    /// then indexes `working[-1]` and traps. Every bounds check goes through
    /// here so that can't be got wrong again.
    private var hasSelection: Bool { currentIndex >= 0 && currentIndex < working.count }


    private var working: [Profile] = []
    private var currentIndex = 0
    private var loading = false

    // The lists take the window's extra height, so the pane is pinned top and
    // bottom, and the window never gets shorter than the pane's natural size.
    override var fillsHeight: Bool { true }
    override var minimumContentHeight: CGFloat? { paneContentSize().height }

    override func content() -> NSView {
        let sidebar = buildSidebar()
        let detail = buildDetail()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        detail.translatesAutoresizingMaskIntoConstraints = false

        // Explicit constraints rather than a stack view: both sides follow the pane's
        // height, which a stack's gravity areas would leave as dead space.
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(sidebar)
        body.addSubview(detail)
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: body.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            detail.topAnchor.constraint(equalTo: body.topAnchor),
            detail.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            detail.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: body.trailingAnchor),
        ])
        return body
    }

    /// The profile list leads, as it does in Terminal, so arrow keys move
    /// between profiles the moment the pane opens.
    ///
    /// Only on-screen controls are chained: NSTabView detaches the views of an
    /// unselected inner tab, and pointing `nextKeyView` at a detached view
    /// breaks the loop. `applyFocus` is re-run when the inner tab changes.
    override var focusChain: [NSView] {
        let candidates: [NSView] = [profileTable, protocolPopup, authgroupField,
                                    csdCheck, excludeRadio, includeRadio, modeHelp, reconnectBadge,
                                    lanAutoCheck, lanHelp, exceptionTable, listHelp,
                                    proxyTab.enableCheck, proxyTab.portField, proxyTab.ruleTable,
                                    proxyTab.examplesButton, endpointTable]
        return candidates.filter { $0 === profileTable || ($0.window != nil && !$0.isHidden) }
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard tabView === innerTabs, let window = view.window else { return }
        applyFocus(in: window)
    }

    private func buildSidebar() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        profileTable = NSTableView()
        profileTable.identifier = NSUserInterfaceItemIdentifier("profileList")
        profileTable.headerView = nil
        profileTable.rowHeight = 22
        profileTable.allowsEmptySelection = false
        let col = NSTableColumn(identifier: .init("name"))
        col.resizingMask = .autoresizingMask
        profileTable.addTableColumn(col)
        profileTable.dataSource = self
        profileTable.delegate = self
        profileTable.target = self
        profileTable.doubleAction = #selector(renameSelectedProfile)
        scroll.documentView = profileTable

        removeProfileButton = iconButton("minus", #selector(delProfile),
                                        tooltip: "Delete selected profile")
        let buttons = NSStackView(views: [
            iconButton("plus", #selector(newProfile), tooltip: "New profile"),
            removeProfileButton,
            iconButton("ellipsis", #selector(showActionsMenu(_:)), tooltip: "More actions"),
        ])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 6
        buttons.translatesAutoresizingMaskIntoConstraints = false

        // The list runs down to the buttons, which sit at the pane's foot.
        buttons.setHuggingPriority(.defaultHigh, for: .vertical)
        let stack = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addSubview(scroll)
        stack.addSubview(buttons)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: sidebarWidth),
            scroll.topAnchor.constraint(equalTo: stack.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            buttons.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            buttons.bottomAnchor.constraint(equalTo: stack.bottomAnchor),
        ])
        return stack
    }

    /// The detail side, split across three inner tabs: Gateway, Routing and Proxy.
    ///
    /// Stacked in one column this form ran to roughly 500pt, which made the
    /// window taller than the content deserved. Terminal's Profiles pane does
    /// the same thing (Text / Window / Tab / Shell / …), and the settings
    /// guideline explicitly sanctions a nested NSTabView for a pane holding
    /// more than fits comfortably.
    private func buildDetail() -> NSView {
        protocolPopup = NSPopUpButton()
        protocolPopup.addItems(withTitles: protocols)
        protocolPopup.target = self
        protocolPopup.action = #selector(applyProfile)
        protocolPopup.translatesAutoresizingMaskIntoConstraints = false
        protocolPopup.widthAnchor.constraint(equalToConstant: 150).isActive = true

        // A plain field, not a combo box. The list of groups is server-side state
        // that can change, so it is never cached — which left the dropdown empty
        // until you happened to fetch, and populated only sometimes afterwards.
        // An affordance that is usually empty is worse than no affordance: the
        // value is typed or chosen through the sheet, and the field just holds it.
        authgroupField = field(width: 180, id: "authgroup", delegate: self)
        authgroupField.placeholderString = "None"
        authgroupField.toolTip = "Default for this profile's endpoints. An endpoint can override it."

        csdCheck = check("Handle posture (CSD) checks", #selector(applyProfile))
        // What the box keeps direct differs by mode; its "?" says how.
        lanAutoCheck = check("Always direct", #selector(applyProfile))
        let fetchButton = button("Choose…", #selector(fetchGroups), small: true)
        fetchButton.toolTip = "Ask a gateway which auth groups it advertises"

        // No "Name:" row. The name is edited inline in the list instead, the way
        // Terminal renames a profile — showing it in both places is redundant,
        // and it keeps this tab honestly about the gateway.
        let gatewayForm = form([
            [formLabel("Protocol:"), protocolPopup],
            [formLabel("Auth group:"), hrow([authgroupField, fetchButton])],
            [formLabel("Posture:"), csdCheck],
        ])
        let gatewayTab = tabContent(top: gatewayForm, listLabel: formLabel("Endpoints:"),
                                    list: buildEndpoints(), bottom: nil)

        // The mode decides what the list means, so it leads. Explanations sit behind
        // "?" buttons and in tooltips rather than as lines under the controls, so the
        // tab is a plain form and nothing moves when the mode changes.
        //
        // The radios share their own stack (one superview, one action), which is
        // what makes AppKit treat them as one group.
        excludeRadio = NSButton(radioButtonWithTitle: "Exclude", target: self, action: #selector(applyProfile))
        includeRadio = NSButton(radioButtonWithTitle: "Include", target: self, action: #selector(applyProfile))
        // Why the list isn't what the connected VPN has, or can't be: shown only when
        // there is something to say, a short title beside the icon and the reason on
        // hover and on click. The connection itself is in the Status window, from the
        // menu.
        reconnectBadge = NSButton(title: "", target: self, action: #selector(showRoutingHelp(_:)))
        reconnectBadge.isBordered = false
        reconnectBadge.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                       accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        reconnectBadge.imagePosition = .imageLeading
        reconnectBadge.imageHugsTitle = true
        reconnectBadge.controlSize = .small
        reconnectBadge.isHidden = true
        reconnectBadge.translatesAutoresizingMaskIntoConstraints = false
        modeHelp = helpButton("About the split tunnel modes")
        modeHelp.toolTip = Self.modeHelpText
        // The "?" shares one inner stack with the radios, and both stacks hug: left to
        // stretch, the radios' stack took the row's slack and pushed the "?" over to
        // the badge.
        let radios = hrow([excludeRadio, includeRadio], spacing: 16)
        radios.setHuggingPriority(.defaultHigh, for: .horizontal)
        let modeLeading = NSStackView(views: [radios, modeHelp])
        modeLeading.orientation = .horizontal
        modeLeading.alignment = .centerY
        modeLeading.spacing = 4
        modeLeading.setCustomSpacing(8, after: radios)
        modeLeading.setHuggingPriority(.defaultHigh, for: .horizontal)
        let modeRow = NSStackView()
        modeRow.orientation = .horizontal
        modeRow.alignment = .centerY
        modeRow.setViews([modeLeading], in: .leading)
        modeRow.setViews([reconnectBadge], in: .trailing)
        modeRow.translatesAutoresizingMaskIntoConstraints = false
        modeRow.widthAnchor.constraint(equalToConstant: routingWidth).isActive = true

        // One per-profile setting in both modes (LANAccess.autoAddLocalSubnet), which
        // the wrapper applies in both, so it stays visible in both.
        lanHelp = helpButton("About Always direct")
        let lanRow = NSStackView(views: [lanAutoCheck, lanHelp])
        lanRow.orientation = .horizontal
        lanRow.alignment = .centerY
        lanRow.spacing = 4

        // Pinned to the wider of its two texts, so switching the mode can't move
        // the list.
        listLabel = formLabel(Self.routingText(.exclude).listLabel)
        let labelWidth = [SplitMode.exclude, .include].map { m -> CGFloat in
            listLabel.stringValue = Self.routingText(m).listLabel
            return listLabel.fittingSize.width
        }.max() ?? 0
        listLabel.widthAnchor.constraint(equalToConstant: ceil(labelWidth)).isActive = true
        listLabel.stringValue = Self.routingText(.exclude).listLabel

        let routingTop = form([
            [formLabel("Split tunnel:"), modeRow],
            [formLabel("Local network:"), lanRow],
        ])
        let routingTab = tabContent(top: routingTop, listLabel: listLabel,
                                    list: buildExceptions(), bottom: nil)

        // The Local VPN proxy has its own tab and its own rules: what it does is the
        // same in both modes, so it isn't part of the Routing tab's wording. Each edit
        // is saved at once, and new connections follow it (AppDelegate.syncProxy).
        let pt = ProxyTab()
        pt.proxy = { [weak self] in self?.localProxy() }
        pt.session = { [weak self] in (self?.sessionDir ?? "/var/run/anyway-connect", self?.sessionOwner ?? 0) }
        pt.onChange = { [weak self] s in
            guard let self, !self.loading, self.hasSelection else { return }
            self.working[self.currentIndex].lanAccess.localProxy = s
            self.persist()
        }
        proxyTab = pt
        // "Local proxy:" is the row's label, so the box says only what it does.
        let enableRow = hrow([pt.enableCheck, pt.portField, pt.helpButton])
        enableRow.setCustomSpacing(2, after: pt.enableCheck)
        // As AI Assistants' Status row: the dot and word, then Show Config… at the right,
        // level with the rule list's right edge.
        let proxyStatusSpacer = NSView()
        proxyStatusSpacer.translatesAutoresizingMaskIntoConstraints = false
        proxyStatusSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let statusRow = hrow([pt.statusLight, pt.statusLabel, proxyStatusSpacer, pt.examplesButton], spacing: 6)
        statusRow.alignment = .centerY
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        let proxyTop = form([
            [formLabel("Local proxy:"), enableRow],
            [formLabel("Status:"), statusRow],
        ])
        let proxyTabView = tabContent(top: proxyTop, listLabel: formLabel("Rules:"),
                                      list: listStack(pt.ruleList, pt.ruleButtons,
                                                      natural: proxyListHeight, minimum: proxyListHeight),
                                      bottom: nil)
        statusRow.trailingAnchor.constraint(equalTo: pt.ruleList.trailingAnchor).isActive = true

        let routingControls: [NSControl] = [excludeRadio, includeRadio, reconnectBadge, modeHelp, lanHelp,
                                            listHelp]
        let gatewayControls: [NSControl] = [protocolPopup, authgroupField, fetchButton,
                                            csdCheck, lanAutoCheck, endpointTable, exceptionTable]
        detailControls = gatewayControls + routingControls + pt.controls + endpointButtons + exceptionButtons

        let tabs = NSTabView()
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.delegate = self
        tabs.addTabViewItem(innerTab("Gateway", gatewayTab))
        tabs.addTabViewItem(innerTab("Routing", routingTab))
        tabs.addTabViewItem(innerTab("Proxy", proxyTabView))

        // An NSTabView reports nothing useful about its own size, so measure the
        // largest tab and add the chrome the tab strip actually takes. Each tab holds
        // one list, which may shrink from its natural to its minimum height.
        // Each with how far its list may shrink below natural.
        let measured: [(NSView, CGFloat)] = [(gatewayTab, listNaturalHeight - listMinimumHeight),
                                             (routingTab, listNaturalHeight - listMinimumHeight),
                                             (proxyTabView, 0)]
        let sizes = measured.map { t, slack -> (size: NSSize, slack: CGFloat) in
            t.layoutSubtreeIfNeeded()
            return (t.fittingSize, slack)
        }
        let contentW = (sizes.map(\.size.width).max() ?? 0) + innerTabInset * 2
        let contentH = (sizes.map(\.size.height).max() ?? 0) + innerTabInset * 2
        // The tallest tab once every list is at its minimum.
        let minContentH = (sizes.map { $0.size.height - $0.slack }.max() ?? 0) + innerTabInset * 2

        tabs.frame = NSRect(x: 0, y: 0, width: contentW + 40, height: contentH + 60)
        tabs.layoutSubtreeIfNeeded()
        var chromeW = tabs.frame.width - tabs.contentRect.width
        var chromeH = tabs.frame.height - tabs.contentRect.height
        // Fall back to measured-by-hand chrome if contentRect isn't resolved yet.
        if chromeW <= 0 || chromeW > 60 { chromeW = 14 }
        if chromeH <= 0 || chromeH > 90 { chromeH = 40 }
        // Natural at low priority, so the pane opens at this height and a taller
        // window gives the lists the difference; never shorter than the minimum.
        let naturalH = tabs.heightAnchor.constraint(equalToConstant: (contentH + chromeH).rounded(.up))
        naturalH.priority = .defaultLow
        NSLayoutConstraint.activate([
            tabs.widthAnchor.constraint(equalToConstant: (contentW + chromeW).rounded(.up)),
            tabs.heightAnchor.constraint(greaterThanOrEqualToConstant: (minContentH + chromeH).rounded(.up)),
            naturalH,
        ])
        innerTabs = tabs

        // With no profile there is nothing for the form to edit, and a fully
        // greyed-out form reads as a broken window. Show a placeholder in its
        // place instead — the standard master-detail answer, and on a fresh
        // install it doubles as the way in.
        let placeholder = buildDetailPlaceholder()
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(tabs)
        container.addSubview(placeholder)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: container.topAnchor),
            tabs.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 20),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
        ])
        detailPlaceholder = placeholder
        return container
    }

    private func buildDetailPlaceholder() -> NSView {
        let title = NSTextField(labelWithString: "No Profiles")
        title.font = .systemFont(ofSize: 15, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.alignment = .center

        let body = NSTextField(labelWithString:
            "Add a gateway with +, or bring in a configuration you already have.")
        body.font = .systemFont(ofSize: 11)
        body.textColor = .tertiaryLabelColor
        body.alignment = .center

        let actions = NSStackView(views: [
            button("Auto-detect…", #selector(autoDetect)),
            button("Import from File…", #selector(importFromFile)),
        ])
        actions.orientation = .horizontal
        actions.spacing = 8

        let stack = NSStackView(views: [title, body, actions])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private let innerTabInset: CGFloat = 14

    /// The Routing tab's content column: the list's width, which the mode row
    /// shares so the column has one right edge.
    private let routingWidth: CGFloat = 520

    /// Each list's height: natural when the window is at the pane's size, and the
    /// floor the inner tabs are measured against.
    private let listNaturalHeight: CGFloat = 150
    private let listMinimumHeight: CGFloat = 96
    /// The Proxy tab's rule list, Default row included, natural and minimum: the
    /// header, five whole rules and Default. The pane opens at its minimum height, so
    /// this is what the default window shows.
    private let proxyListHeight: CGFloat = 180

    /// The Routing tab's wording for one mode.
    struct RoutingText {
        let mode: String
        let listLabel: String
        let addTooltip: String
        let caveat: String
    }

    static func routingText(_ m: SplitMode) -> RoutingText {
        switch m {
        case .exclude:
            return RoutingText(
                mode: "Everything goes through the VPN except what you list below.",
                listLabel: "Exclude:",
                addTooltip: "Add to the Exclude list",
                caveat: "Domains are routed as they are looked up while connected. "
                    + "Host names are also looked up once at connect time.")
        case .include:
            return RoutingText(
                mode: "Only what you list below goes through the VPN. "
                    + "Everything else uses your normal connection.",
                listLabel: "Include:",
                addTooltip: "Add to the Include list",
                caveat: "Domains are looked up through the VPN's DNS and routed as they resolve. "
                    + "To reach internal names, list their domain.")
        }
    }

    /// The Split tunnel line's "?": both modes, so the choice can be made from it.
    static let modeHelpText = "Exclude: " + routingText(.exclude).mode
        + "\n\nInclude: " + routingText(.include).mode
        + "\n\nApps that use the Local VPN proxy follow the Proxy tab's rules instead."

    /// The Local network line's "?" for the selected mode.
    static func lanHelpText(_ m: SplitMode) -> String {
        switch m {
        case .exclude:
            return "Keeps devices on your own subnet, such as printers and file servers, "
                + "reachable directly while connected. Applies at the next connect."
        case .include:
            return "Your subnet already goes direct in Include mode. This matters only when an "
                + "Include entry covers it, such as 10.0.0.0/8 covering 10.0.1.0/24: the route "
                + "owner then keeps the subnet's on-link route, so it stays direct. An entry "
                + "inside your subnet still goes through the VPN. Applies at the next connect."
        }
    }

    static let entrySyntaxText = "An IPv4 address, an IPv4 network such as 10.0.0.0/8, "
        + "or a domain: corp.example covers its subdomains."

    /// The list's "?": what an entry may be, and how the mode treats domains.
    static func listHelpText(_ m: SplitMode) -> String {
        entrySyntaxText + "\n\n" + routingText(m).caveat
    }

    static let favouriteText = "★ marks a favourite, shown at the top of the menu"

    /// A "?" whose popover is its tooltip (showRoutingHelp).
    private func helpButton(_ accessibility: String) -> NSButton {
        let b = NSButton(title: "", target: self, action: #selector(showRoutingHelp(_:)))
        b.bezelStyle = .helpButton
        b.controlSize = .small
        b.setAccessibilityLabel(accessibility)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    private var helpPopovers: [ObjectIdentifier: NSPopover] = [:]

    /// Every "?" on the Routing tab, and the Split tunnel badge, show their tooltip,
    /// which updateRoutingTexts() keeps current.
    @objc private func showRoutingHelp(_ sender: NSButton) {
        guard let text = sender.toolTip, !text.isEmpty else { return }
        showHelp(text, from: sender, store: &helpPopovers[ObjectIdentifier(sender)])
    }

    /// The symbol and tint for a per-entry status (plan D2); nil shows nothing.
    static func statusSymbol(_ kind: EntryStatus.Kind) -> (name: String, tint: NSColor)? {
        switch kind {
        case .none:           return nil
        case .invalid:        return ("xmark.circle.fill", .systemRed)
        case .warning:        return ("exclamationmark.triangle.fill", .systemOrange)
        case .failed:         return ("exclamationmark.triangle.fill", .systemRed)
        case .needsReconnect: return ("arrow.clockwise.circle", .systemOrange)
        case .pending:        return ("clock", .secondaryLabelColor)
        case .notRouted:      return ("circle.dashed", .tertiaryLabelColor)
        case .serverOverlap:  return ("arrow.triangle.merge", .systemBlue)
        case .active:         return ("checkmark.circle.fill", .systemGreen)
        }
    }

    /// What VoiceOver says before the detail.
    static func statusName(_ kind: EntryStatus.Kind) -> String {
        switch kind {
        case .none:           return ""
        case .invalid:        return "Invalid"
        case .warning:        return "Warning"
        case .failed:         return "Failed"
        case .needsReconnect: return "Needs reconnect"
        case .pending:        return "Being applied"
        case .notRouted:      return "Not routed yet"
        case .serverOverlap:  return "Overlaps a server route"
        case .active:         return "Active"
        }
    }

    private func innerTab(_ label: String, _ content: NSView) -> NSTabViewItem {
        let holder = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(content)
        // The bottom is pinned so the tab's list takes the height the window gives
        // it. Just below required: the tab view sizes the holder by frame, and while
        // it is still zero-sized the content's minimum mustn't conflict with it.
        let bottom = content.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -innerTabInset)
        bottom.priority = .init(999)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: holder.topAnchor, constant: innerTabInset),
            content.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: innerTabInset),
            content.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor,
                                              constant: -innerTabInset),
            bottom,
        ])
        let item = NSTabViewItem(identifier: label)
        item.label = label
        item.view = holder
        return item
    }

    /// One inner tab: a form on top, the list row taking the slack, and optionally a
    /// form under it. Separate grids, so their label columns are given one width,
    /// which the list row's label shares; the left edge then stays straight.
    private func tabContent(top: NSGridView, listLabel: NSTextField, list: NSView,
                            bottom: NSGridView?) -> NSView {
        let grids = [top] + (bottom.map { [$0] } ?? [])
        var labelWidth = ceil(listLabel.fittingSize.width)
        for g in grids {
            for r in 0..<g.numberOfRows {
                if let v = g.cell(atColumnIndex: 0, rowIndex: r).contentView {
                    labelWidth = max(labelWidth, ceil(v.fittingSize.width))
                }
            }
        }
        for g in grids {
            g.column(at: 0).width = labelWidth
            // Held at its own height: a grid gives slack to its rows, so without this
            // the form, not the list, would take the window's extra height.
            g.heightAnchor.constraint(equalToConstant: ceil(g.fittingSize.height)).isActive = true
        }

        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        listLabel.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        for x in grids + [listLabel, list] { v.addSubview(x) }
        var cs = [
            top.topAnchor.constraint(equalTo: v.topAnchor),
            top.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            top.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor),
            list.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            list.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: labelWidth + 8),
            list.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            // Level with the first row's text, as the grid's top-placed row was.
            listLabel.topAnchor.constraint(equalTo: list.topAnchor, constant: 2),
            listLabel.trailingAnchor.constraint(equalTo: list.leadingAnchor, constant: -8),
        ]
        if let bottom {
            cs += [
                bottom.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 10),
                bottom.leadingAnchor.constraint(equalTo: v.leadingAnchor),
                bottom.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor),
                bottom.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            ]
        } else {
            cs.append(list.bottomAnchor.constraint(equalTo: v.bottomAnchor))
        }
        NSLayoutConstraint.activate(cs)
        return v
    }

    /// A list with its buttons under it. The list takes any height above its
    /// minimum; the buttons stay at the foot.
    private func listStack(_ scroll: NSView, _ buttons: NSStackView, natural naturalHeight: CGFloat? = nil,
                           minimum minimumHeight: CGFloat? = nil) -> NSView {
        let stack = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.translatesAutoresizingMaskIntoConstraints = false
        // A stack view stretches past its buttons by default; the list takes the slack.
        buttons.setHuggingPriority(.defaultHigh, for: .vertical)
        stack.addSubview(scroll)
        stack.addSubview(buttons)
        let natural = scroll.heightAnchor.constraint(equalToConstant: naturalHeight ?? listNaturalHeight)
        natural.priority = .defaultLow
        let width = stack.widthAnchor.constraint(equalToConstant: routingWidth)
        width.priority = .defaultLow
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: stack.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight ?? listMinimumHeight),
            natural,
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            buttons.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: stack.bottomAnchor),
            stack.widthAnchor.constraint(greaterThanOrEqualToConstant: routingWidth),
            width,
        ])
        return stack
    }

    /// Show the form, or the placeholder when there is no profile to edit.
    private func setDetailEnabled(_ on: Bool) {
        innerTabs?.isHidden = !on
        detailPlaceholder?.isHidden = on
        for c in detailControls { c.isEnabled = on }
    }

    /// Routes kept off the tunnel, as an editable list rather than one
    /// comma-separated field. Any CIDR works here, including public ranges —
    /// the route wrapper simply points it at the physical gateway.
    private func buildExceptions() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        exceptionTable = NSTableView()
        exceptionTable.identifier = NSUserInterfaceItemIdentifier("exceptionList")
        exceptionTable.rowHeight = 20
        exceptionTable.headerView = nil
        // No striping: on a short list the empty-row stripes read as content.
        exceptionTable.usesAlternatingRowBackgroundColors = false
        // The text column takes every width change; the status column stays an icon wide.
        exceptionTable.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let col = NSTableColumn(identifier: .init("exception"))
        col.resizingMask = .autoresizingMask
        // Narrower than the list on purpose: the autoresizing style widens it to the
        // clip view, while a wider start would push the status column out of sight.
        col.width = 200
        exceptionTable.addTableColumn(col)
        // Each entry's status, as an icon with the detail in its tooltip
        // (RoutingStatus.entryStatuses). Trailing, so column 0 stays the editable text.
        let statusCol = NSTableColumn(identifier: .init("status"))
        statusCol.width = 22
        statusCol.minWidth = 22
        statusCol.maxWidth = 22
        statusCol.resizingMask = []
        exceptionTable.addTableColumn(statusCol)
        exceptionTable.dataSource = self
        exceptionTable.delegate = self
        scroll.documentView = exceptionTable

        exceptionButtons = [
            iconButton("plus", #selector(addException), tooltip: Self.routingText(.exclude).addTooltip),
            iconButton("minus", #selector(removeException), tooltip: "Remove selected route"),
        ]
        listHelp = helpButton("About list entries")
        listHelp.toolTip = Self.listHelpText(.exclude)
        let buttons = NSStackView(views: exceptionButtons.map { $0 as NSView } + [listHelp])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 6
        return listStack(scroll, buttons)
    }

    private func buildEndpoints() -> NSView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        endpointTable = NSTableView()
        endpointTable.identifier = NSUserInterfaceItemIdentifier("endpointList")
        endpointTable.rowHeight = 20
        // The default here is 17pt, which across five columns spends 68pt on gaps
        // — enough on its own to push the last column outside the clip view. 6pt
        // still reads as separate columns and returns that space to the content.
        endpointTable.intercellSpacing = NSSize(width: 6, height: 2)
        endpointTable.usesAlternatingRowBackgroundColors = true
        // "Auth group" earns its place because an endpoint-level override is
        // otherwise invisible state: the sheet can write one, and nothing else on
        // the form would show it.
        //
        // Widths sum to 484; with 6pt intercell spacing x4 that is 508, inside the
        // 518pt the 520pt container leaves after its bezel. Measured rather than
        // estimated — the default 17pt spacing made the real requirement 538 and
        // silently pushed the last column out of view. Squeezing all five into the
        // old 444 truncated hostnames, the one column that has to stay readable.
        for (idc, title, w, minW) in [("star", "★", 26, 26), ("key", "Key", 90, 70),
                                      ("label", "Label", 116, 84), ("host", "Host", 168, 120),
                                      ("authgroup", "Auth group", 84, 70)] {
            let c = NSTableColumn(identifier: .init(idc))
            c.title = title
            c.width = CGFloat(w)
            c.minWidth = CGFloat(minW)
            if idc == "star" { c.headerToolTip = Self.favouriteText }
            endpointTable.addTableColumn(c)
        }
        endpointTable.dataSource = self
        endpointTable.delegate = self
        scroll.documentView = endpointTable

        endpointButtons = [
            iconButton("plus", #selector(addRow), tooltip: "Add endpoint"),
            iconButton("minus", #selector(removeRow), tooltip: "Remove selected endpoint"),
        ]
        let buttons = NSStackView(views: endpointButtons.map { $0 as NSView })
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 6
        return listStack(scroll, buttons)
    }

    // MARK: - Model

    func reload() {
        loadViewIfNeeded()
        isDetached = false
        loading = true
        working = ConfigStore.shared.config.profiles
        currentIndex = working.isEmpty
            ? -1
            : (working.firstIndex { $0.id == ConfigStore.shared.config.activeProfileID } ?? 0)
        loading = false
        filled = true
        refreshProfileList()
        loadProfileIntoFields()
    }

    /// Test-only: load an injected profile list instead of the config. Never reads
    /// or writes ConfigStore.shared, which resolves the user's live config file; the
    /// screenshot harness uses this so it can't touch it.
    func reload(with profiles: [Profile], activeID: String) {
        loadViewIfNeeded()
        isDetached = true
        loading = true
        working = profiles
        currentIndex = working.isEmpty ? -1 : (working.firstIndex { $0.id == activeID } ?? 0)
        loading = false
        refreshProfileList()
        loadProfileIntoFields()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // A routing change saved elsewhere (an MCP tool) must reach the working copy
        // before this pane saves again, or its next save would write the old lists back.
        NotificationCenter.default.addObserver(
            self, selector: #selector(configDidChange),
            name: ConfigStore.didChangeNotification, object: nil)
    }

    @objc private func configDidChange() {
        // A detached pane (the screenshot harness) never reads the config.
        guard isViewLoaded, !isDetached else { return }
        mergeSavedRouting(ConfigStore.shared.config.profiles)
    }

    /// Take each profile's routing from `saved` where it differs from the working copy
    /// (RoutingSync.merge). The pane's own saves match already, so they change nothing.
    /// Internal so a harness can drive it on a detached pane with literal profiles.
    func mergeSavedRouting(_ saved: [Profile]) {
        let merged = RoutingSync.merge(working: working, saved: saved)
        guard !merged.changed.isEmpty else { return }
        let current = hasSelection ? working[currentIndex].id : nil
        loading = true
        // An entry being typed in the list would land on a row that may have moved.
        // It is dropped, as leaving a row blank drops it.
        if let current, merged.changed.contains(current),
           let editor = view.window?.firstResponder as? NSText,
           let field = editor.delegate as? NSTextField, field.isDescendant(of: exceptionTable) {
            field.abortEditing()
        }
        if let current, merged.changed.contains(current) { proxyTab.abortEditing() }
        working = merged.profiles
        loading = false
        if let current, merged.changed.contains(current) { loadRoutingIntoFields() }
    }

    /// The Routing tab's controls from the working copy, leaving the General and
    /// Endpoints tabs (and anything being typed there) alone.
    private func loadRoutingIntoFields() {
        guard hasSelection else { return }
        loading = true
        let la = working[currentIndex].lanAccess
        lanAutoCheck.state = la.autoAddLocalSubnet ? .on : .off
        excludeRadio.state = la.splitMode == .exclude ? .on : .off
        includeRadio.state = la.splitMode == .include ? .on : .off
        proxyTab.load(la.localProxy, mode: la.splitMode, hasProfile: true)
        reloadList()
        updateRoutingTexts()
        loading = false
    }

    /// Show the Routing tab.
    func selectRoutingTab() {
        loadViewIfNeeded()
        innerTabs.selectTabViewItem(withIdentifier: "Routing")
    }

    /// Show the Proxy tab.
    func selectProxyTab() {
        loadViewIfNeeded()
        innerTabs.selectTabViewItem(withIdentifier: "Proxy")
    }

    /// The working copy of a profile, as the pane would save it (for a harness).
    func workingProfile(id: String) -> Profile? {
        working.first { $0.id == id }
    }

    /// Select the profile with this ID, saving the current one's fields first.
    func selectProfile(id: String) {
        guard let i = working.firstIndex(where: { $0.id == id }), i != currentIndex else { return }
        captureFields()
        currentIndex = i
        refreshProfileList()
        loadProfileIntoFields()
    }

    /// The list the table edits: the Exclude list in Exclude mode, the Include list
    /// in Include mode. Every read and write of the table goes through here.
    private var activeList: [String] {
        get {
            guard hasSelection else { return [] }
            let la = working[currentIndex].lanAccess
            return la.splitMode == .include ? la.includeRoutes : la.manualExceptionRoutes
        }
        set {
            guard hasSelection else { return }
            if working[currentIndex].lanAccess.splitMode == .include {
                working[currentIndex].lanAccess.includeRoutes = newValue
            } else {
                working[currentIndex].lanAccess.manualExceptionRoutes = newValue
            }
        }
    }

    /// The texts that follow the mode, each entry's status, the Split tunnel badge,
    /// and the list's buttons.
    private func updateRoutingTexts() {
        let mode = hasSelection ? working[currentIndex].lanAccess.splitMode : .exclude
        let t = Self.routingText(mode)
        listLabel.stringValue = t.listLabel
        exceptionButtons.first?.toolTip = t.addTooltip
        lanHelp.toolTip = Self.lanHelpText(mode)
        listHelp.toolTip = Self.listHelpText(mode)
        var notice: SplitLineNotice?
        if hasSelection {
            let id = working[currentIndex].id
            let list = activeList
            let support = splitSupportCurrent()
            // Listed now rather than cached: the pane reloads and the list is edited far
            // less often than this would need invalidating, and it is a handful of names.
            let files = (try? FileManager.default.contentsOfDirectory(atPath: resolverDir)) ?? []
            let s = routingStatus(id)
            let computed = RoutingStatus.entryStatuses(
                list: list, mode: mode, live: s.live, inputs: s.inputs,
                resolverFiles: files.filter { !$0.hasPrefix(".") }.map { $0.lowercased() },
                supportCurrent: support, profileID: id)
            // A blank row is one being typed: nothing to say about it yet.
            statuses = zip(list, computed).map {
                $0.trimmingCharacters(in: .whitespaces).isEmpty ? .noStatus : $1
            }
            // Always direct applies at connect only, so a change made while this
            // profile is connected waits for the next one.
            let here = s.live.state != .notConnected && s.live.state != .otherProfile
            let lan = here ? LiveSplit.localNetworkNotice(record: s.inputs?.record, profile: working[currentIndex]) : nil
            notice = RoutingStatus.splitLineBadge(mode: mode, list: list, supportCurrent: support, live: s.live,
                                                  localNetwork: lan)
        } else {
            statuses = []
        }
        showBadge(notice)
        updateRemovals()
        // Only the icons, and never the row being typed in. Reloading any column of the
        // edited row makes NSTableView end the edit, so the app's status poll took the
        // focus away every few seconds. That row's icon catches up on the next poll
        // after the edit ends.
        if let c = exceptionTable.tableColumns.firstIndex(where: { $0.identifier.rawValue == "status" }),
           exceptionTable.numberOfRows > 0 {
            var rowsToReload = IndexSet(0..<exceptionTable.numberOfRows)
            if let editing = editingListRow() { rowsToReload.remove(editing) }
            if !rowsToReload.isEmpty {
                exceptionTable.reloadData(forRowIndexes: rowsToReload, columnIndexes: IndexSet(integer: c))
            }
        }
        updateListButtons()
    }

    /// The list row whose text field is being edited, if any.
    func editingListRow() -> Int? {
        guard let editor = exceptionTable.window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField, field.isDescendant(of: exceptionTable) else { return nil }
        let row = exceptionTable.row(for: field)
        return row >= 0 ? row : nil
    }
    /// Called by the app when its note about a live update changes.
    func refreshLiveNote() {
        guard isViewLoaded else { return }
        updateRoutingTexts()
    }
    /// "+" stops at the list cap, which the connect path also cuts to.
    private func updateListButtons() {
        exceptionButtons.first?.isEnabled = hasSelection
            && activeList.count < SplitTunnelRules.maxEntriesPerList
    }

    /// Called on reload and from the app's status poll.
    func refreshSessionControls() {
        guard isViewLoaded else { return }
        updateRoutingTexts()
        proxyTab.refreshStatus()
    }

    private func showBadge(_ notice: SplitLineNotice?) {
        reconnectBadge.isHidden = notice == nil
        reconnectBadge.toolTip = notice?.detail
        reconnectBadge.attributedTitle = NSAttributedString(string: notice?.title ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        reconnectBadge.setAccessibilityLabel(notice?.title)
        reconnectBadge.setAccessibilityHelp(notice?.detail)
    }

    // MARK: - Removing while connected

    /// The list's rows: the entries, with the shown profile's pending removals back at
    /// the rows they were removed from.
    private func rebuildRows() {
        var out = activeList.indices.map { ListRow.entry($0) }
        if hasSelection {
            let id = working[currentIndex].id, mode = working[currentIndex].lanAccess.splitMode
            let shown = removals.indices.filter { removals[$0].profileID == id && removals[$0].mode == mode }
            for k in shown.sorted(by: { removals[$0].index < removals[$1].index }) {
                out.insert(.removal(k), at: min(max(removals[k].index, 0), out.count))
            }
        }
        rows = out
    }

    /// Rebuild the rows, then reload the list.
    private func reloadList() {
        rebuildRows()
        exceptionTable.reloadData()
    }

    /// The display row of entry `i`.
    private func displayRow(ofEntry i: Int) -> Int {
        rows.firstIndex(of: .entry(i)) ?? i
    }

    /// Move each pending removal on (RoutingStatus.removalPhase): drop those that are
    /// done, and redraw the rows whose phase changed. Rows leave with removeRows, not
    /// a reload, so an entry being typed keeps its editor.
    private func updateRemovals() {
        guard !removals.isEmpty else { removalPhases = [:]; return }
        var views: [String: (live: MCPLiveStatus.Outcome, inputs: RoutingLiveInputs?)] = [:]
        var phases: [Int: RemovalPhase] = [:]
        var keep: [Int] = []
        for (k, r) in removals.enumerated() {
            guard let p = working.first(where: { $0.id == r.profileID }) else { continue }
            let s = views[r.profileID] ?? routingStatus(r.profileID)
            views[r.profileID] = s
            let list = r.mode == .include ? p.lanAccess.includeRoutes : p.lanAccess.manualExceptionRoutes
            let phase = RoutingStatus.removalPhase(r, live: s.live, list: list, record: s.inputs?.record)
            if phase != .done { keep.append(k); phases[k] = phase }
        }
        let oldRows = rows
        let oldPhases = removalPhases
        // Renumber: rows and phases are keyed by the index in `removals`.
        var renumber: [Int: Int] = [:]
        for (n, k) in keep.enumerated() { renumber[k] = n }
        let gone = IndexSet(oldRows.indices.filter {
            if case .removal(let k) = oldRows[$0] { return renumber[k] == nil }
            return false
        })
        removals = keep.map { removals[$0] }
        removalPhases = Dictionary(uniqueKeysWithValues: phases.compactMap { k, v in renumber[k].map { ($0, v) } })
        rebuildRows()
        if !gone.isEmpty {
            if oldRows.count - gone.count == rows.count {
                exceptionTable.removeRows(at: gone, withAnimation: .effectFade)
            } else {
                exceptionTable.reloadData()
            }
        }
        // A removal whose phase changed (Removing… to failed) is redrawn; it has no editor.
        let changed = IndexSet(rows.indices.filter {
            guard case .removal(let k) = rows[$0] else { return false }
            return oldPhases[keep[k]] != removalPhases[k]
        })
        if !changed.isEmpty, exceptionTable.numberOfRows == rows.count {
            exceptionTable.reloadData(forRowIndexes: changed,
                                      columnIndexes: IndexSet(0..<exceptionTable.numberOfColumns))
        }
    }

    /// Repopulate the sidebar and re-select `currentIndex`.
    ///
    /// The whole span is flagged as `loading`, not just the selection call:
    /// `reloadData()` on a table with `allowsEmptySelection = false` makes
    /// AppKit select row 0 itself, and that notification is indistinguishable
    /// from the user clicking a different profile. Left unguarded it reset
    /// `currentIndex` to 0 and persisted the previous profile's field values
    /// over the wrong record.
    private func refreshProfileList() {
        loading = true
        profileTable.reloadData()
        // At least one profile has to remain, so show that in the control rather
        // than ignoring the click.
        removeProfileButton?.isEnabled = !working.isEmpty
        if hasSelection {
            profileTable.selectRowIndexes(IndexSet(integer: currentIndex), byExtendingSelection: false)
        }
        loading = false
    }

    private func loadProfileIntoFields() {
        guard hasSelection else {
            // Nothing selected, which now happens for real: zero profiles is a
            // valid state. Blank the form and lock it rather than leaving the
            // previous profile's values sitting there looking editable.
            loading = true
            authgroupField.stringValue = ""
            csdCheck.state = .off
            lanAutoCheck.state = .off
            excludeRadio.state = .on
            includeRadio.state = .off
            proxyTab.load(LocalProxySettings(), mode: .exclude, hasProfile: false)
            reloadList()
            endpointTable.reloadData()
            updateRoutingTexts()
            loading = false
            setDetailEnabled(false)
            return
        }
        setDetailEnabled(true)
        loading = true
        let p = working[currentIndex]
        if let i = protocols.firstIndex(of: p.protocolName) { protocolPopup.selectItem(at: i) }
        authgroupField.stringValue = p.authgroup
        csdCheck.state = p.csdEnabled ? .on : .off
        lanAutoCheck.state = p.lanAccess.autoAddLocalSubnet ? .on : .off
        excludeRadio.state = p.lanAccess.splitMode == .exclude ? .on : .off
        includeRadio.state = p.lanAccess.splitMode == .include ? .on : .off
        proxyTab.load(p.lanAccess.localProxy, mode: p.lanAccess.splitMode, hasProfile: true)
        reloadList()
        endpointTable.reloadData()
        updateRoutingTexts()
        refreshSessionControls()
        loading = false
    }

    private func captureFields() {
        guard hasSelection else { return }
        working[currentIndex].protocolName = protocolPopup.titleOfSelectedItem ?? "anyconnect"
        working[currentIndex].authgroup = authgroupField.stringValue.trimmingCharacters(in: .whitespaces)
        working[currentIndex].csdEnabled = (csdCheck.state == .on)
        working[currentIndex].lanAccess.autoAddLocalSubnet = (lanAutoCheck.state == .on)
        working[currentIndex].lanAccess.splitMode = includeRadio.state == .on ? .include : .exclude
        // Exception routes are edited directly in the table, and the Proxy tab writes
        // its settings through onChange, so there's no field to read back for them.
    }

    /// Modeless: capture the form and persist. Endpoints with no key or host are
    /// kept in the working copy (so a half-typed row isn't destroyed) but not
    /// written to disk.
    @objc private func applyProfile() {
        guard !loading else { return }
        let modeBefore = hasSelection ? working[currentIndex].lanAccess.splitMode : .exclude
        captureFields()
        if hasSelection, working[currentIndex].lanAccess.splitMode != modeBefore {
            // The Proxy tab's Include-mode reconnect hint reads the mode.
            proxyTab.setMode(working[currentIndex].lanAccess.splitMode)
            // The other list's blank row would otherwise wait there for the next
            // switch back, looking like a saved entry.
            working[currentIndex].lanAccess.manualExceptionRoutes.removeAll { $0.trimmingCharacters(in: .whitespaces).isEmpty }
            working[currentIndex].lanAccess.includeRoutes.removeAll { $0.trimmingCharacters(in: .whitespaces).isEmpty }
            reloadList()
        }
        updateRoutingTexts()
        persist()
    }

    private func persist() {
        guard !isDetached, filled else { return }
        var out = working
        for i in out.indices {
            out[i].endpoints = out[i].endpoints.filter { !$0.key.isEmpty && !$0.host.isEmpty }
            // A freshly added row is blank until typed into; don't write those.
            out[i].lanAccess.manualExceptionRoutes =
                out[i].lanAccess.manualExceptionRoutes.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            out[i].lanAccess.includeRoutes =
                out[i].lanAccess.includeRoutes.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            out[i].lanAccess.localProxy.rules =
                out[i].lanAccess.localProxy.rules.filter { !$0.pattern.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        let activeID = out[safe: currentIndex]?.id ?? ConfigStore.shared.config.activeProfileID
        ConfigStore.shared.update { c in
            c.profiles = out
            if !c.profiles.contains(where: { $0.id == c.activeProfileID }) {
                c.activeProfileID = activeID
            }
        }
        notifyAppDelegate()
    }

    // MARK: - Profile actions

    /// Keep a generated name distinct from the ones already present. Importing
    /// the same file twice otherwise leaves two profiles called the same thing.
    private func uniqueProfileName(_ base: String) -> String {
        let taken = Set(working.map { $0.name })
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    @objc private func newProfile() {
        captureFields()
        var p = Profile(); p.name = uniqueProfileName("New Profile")
        working.append(p); currentIndex = working.count - 1
        refreshProfileList(); loadProfileIntoFields(); persist()
    }

    @objc private func dupProfile() {
        captureFields()
        guard hasSelection else { return }
        var p = working[currentIndex]; p.id = UUID().uuidString
        p.name = uniqueProfileName(p.name + " copy")
        working.append(p); currentIndex = working.count - 1
        refreshProfileList(); loadProfileIntoFields(); persist()
    }

    /// Deleting a profile is confirmed because this pane is modeless: there is no
    /// Cancel to back out of, `persist()` writes straight to disk, and a profile
    /// can hold a lot of work (endpoints, favourites, gateway settings). The one
    /// exception is a profile that is still untouched — nagging about discarding
    /// nothing is just friction.
    @objc private func delProfile() {
        guard hasSelection else { return }
        let profile = working[currentIndex]

        let isUntouched = profile.endpoints.isEmpty
            && profile.authgroup.isEmpty
            && profile.lanAccess.manualExceptionRoutes.isEmpty
            && profile.lanAccess.includeRoutes.isEmpty
            && (profile.name == "New Profile" || profile.name.isEmpty)
        if isUntouched {
            performDeleteProfile()
            return
        }

        let count = profile.endpoints.count
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete the profile “\(profile.name)”?"
        alert.informativeText = count == 0
            ? "Its gateway settings will be removed. This can't be undone."
            : "Its \(count) endpoint\(count == 1 ? "" : "s") and gateway settings will be "
              + "removed. This can't be undone."
        let deleteButton = alert.addButton(withTitle: "Delete")
        let cancelButton = alert.addButton(withTitle: "Cancel")
        deleteButton.hasDestructiveAction = true
        // Deliberately leave Return bound to nothing: the HIG wants the safe
        // choice to be the default for a destructive action, and NSAlert
        // reassigns Return to its own first button if we try to hand it to
        // Cancel. So Escape cancels, and deleting takes an actual click.
        deleteButton.keyEquivalent = ""
        cancelButton.keyEquivalent = "\u{1b}"

        // A sheet on the settings window rather than an app-modal dialog.
        if let window = view.window {
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.performDeleteProfile() }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            performDeleteProfile()
        }
    }

    private func performDeleteProfile() {
        guard hasSelection else { return }
        working.remove(at: currentIndex)
        currentIndex = working.isEmpty ? -1 : max(0, currentIndex - 1)
        refreshProfileList(); loadProfileIntoFields(); persist()
    }

    /// The "⋯" menu under the profile list.
    @objc private func showActionsMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Rename Profile", action: #selector(renameSelectedProfile), keyEquivalent: "")
        menu.addItem(withTitle: "Duplicate Profile", action: #selector(dupProfile), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Auto-detect Configurations…", action: #selector(autoDetect), keyEquivalent: "")
        menu.addItem(withTitle: "Import from File…", action: #selector(importFromFile), keyEquivalent: "")
        for item in menu.items { item.target = self }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    /// Scan the well-known client-profile directories and let the user choose
    /// which of the configurations found should become a profile.
    @objc private func autoDetect() {
        let configs = ProfileImporter.detectConfigs()
        guard !configs.isEmpty else {
            let a = NSAlert()
            a.messageText = "No VPN configurations found"
            a.informativeText = "Looked in:\n" + ProfileImporter.searchPaths.joined(separator: "\n")
                + "\n\nUse “Import from File…” to pick a profile manually."
            a.runModal()
            return
        }
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 25))
        for c in configs {
            popup.addItem(withTitle: "\(c.name)  (\(c.endpoints.count) endpoint\(c.endpoints.count == 1 ? "" : "s"))")
        }
        let a = NSAlert()
        a.messageText = "Import a detected configuration"
        a.informativeText = "Found \(configs.count) configuration file\(configs.count == 1 ? "" : "s")."
        a.accessoryView = popup
        a.addButton(withTitle: "Import")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let idx = popup.indexOfSelectedItem
        guard idx >= 0, idx < configs.count else { return }
        createProfile(from: configs[idx])
    }

    /// Let the user pick a profile file themselves.
    @objc private func importFromFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.xml]
        // Naming the one format we parse is more use than a vague "supported
        // config" — it tells you what to go looking for. Revisit if a second
        // parser is ever added.
        panel.message = "Choose a VPN client profile to import.\n"
            + "Only Cisco AnyConnect / Secure Client profiles (.xml) are supported so far."
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let cfg = ProfileImporter.parse(fileAt: url.path) else {
            let a = NSAlert()
            a.messageText = "Nothing to import"
            a.informativeText = "“\(url.lastPathComponent)” contained no <HostEntry> server entries.\n\n"
                + "The only format supported so far is Cisco AnyConnect / Secure Client "
                + "profile XML. Other client formats (.ovpn, .mobileconfig) aren't read yet — "
                + "you can add the gateway by hand with + instead."
            a.runModal()
            return
        }
        createProfile(from: cfg)
    }

    /// Turn a detected or user-chosen configuration into a new profile.
    private func createProfile(from cfg: DetectedConfig) {
        captureFields()
        var p = Profile()
        p.name = uniqueProfileName(cfg.name)
        var keys = Set<String>()
        for e in cfg.endpoints {
            let key = makeKey(from: e.label, existing: keys); keys.insert(key)
            p.endpoints.append(Endpoint(key: key, label: e.label, host: e.host, favorite: false))
        }
        working.append(p)
        currentIndex = working.count - 1
        refreshProfileList(); loadProfileIntoFields(); persist()

        let a = NSAlert()
        a.messageText = "Imported \(cfg.endpoints.count) endpoint\(cfg.endpoints.count == 1 ? "" : "s")"
        a.informativeText = "Created the profile “\(p.name)” from \(cfg.path).\n\n"
            + "Star the endpoints you want at the top of the menu."
        a.runModal()
    }

    @objc private func fetchGroups() {
        captureFields()
        guard hasSelection else { return }
        let profile = working[currentIndex]
        // Only endpoints with a host are worth offering: a half-typed row would
        // just produce a confusing failure inside the sheet.
        let usable = profile.endpoints.filter { !$0.host.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !usable.isEmpty else {
            let a = NSAlert()
            a.messageText = "Add an endpoint first"
            a.informativeText = "Auth groups come from a specific gateway, so there has to be "
                + "one to ask."
            a.runModal()
            return
        }

        let sheet = AuthGroupSheet(
            endpoints: usable,
            protocolName: profile.protocolName,
            csdWrapper: profile.csdEnabled ? profile.csdWrapper : "",
            currentValue: authgroupField.stringValue.trimmingCharacters(in: .whitespaces)
        ) { [weak self] choice in
            self?.applyAuthGroupChoice(choice)
        }
        presentAsSheet(sheet)
    }

    private func applyAuthGroupChoice(_ choice: AuthGroupSheet.Choice) {
        guard hasSelection else { return }
        switch choice.scope {
        case .profileDefault:
            authgroupField.stringValue = choice.group
            working[currentIndex].authgroup = choice.group
        case .endpointOnly:
            guard let i = working[currentIndex].endpoints
                .firstIndex(where: { $0.key == choice.endpointKey }) else { return }
            working[currentIndex].endpoints[i].authgroup = choice.group
            endpointTable.reloadData()
        }
        applyProfile()
    }

    // MARK: - Endpoint actions

    @objc private func toggleStar(_ sender: NSButton) {
        let r = sender.tag
        guard hasSelection, r < working[currentIndex].endpoints.count else { return }
        working[currentIndex].endpoints[r].favorite.toggle()
        endpointTable.reloadData()
        persist()
    }

    @objc private func addException() {
        guard hasSelection else { return }
        // Clear any blank left from a previous add before making another. Blanks are
        // stripped on the way to disk, so several of them are pure UI litter — and
        // they read as saved entries that simply aren't.
        dropBlankExceptions()
        guard activeList.count < SplitTunnelRules.maxEntriesPerList else { NSSound.beep(); return }
        activeList.append("")
        reloadList()
        updateListButtons()
        let row = displayRow(ofEntry: activeList.count - 1)
        exceptionTable.scrollRowToVisible(row)
        // Start editing straight away — a blank row is otherwise a dead end.
        exceptionTable.editColumn(0, row: row, with: nil, select: true)
    }

    /// Remove rows that are blank or whitespace-only.
    ///
    /// `persist()` already filters these before writing, so a blank row is never
    /// saved. The problem is what it looks like in the meantime: indistinguishable
    /// from a real entry, and silently dropped when the pane reloads.
    @discardableResult
    private func dropBlankExceptions() -> Bool {
        guard hasSelection else { return false }
        let before = activeList.count
        activeList.removeAll {
            $0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return activeList.count != before
    }

    /// Removes the selected entry. While this profile is connected and the entry is
    /// applied, the row stays as Removing… until the live update has finished, and
    /// comes back with its failure if the update didn't go live. A row that came back
    /// that way is dismissed by removing it again.
    @objc private func removeException() {
        let s = exceptionTable.selectedRow
        guard hasSelection, s >= 0, s < rows.count else { return }
        switch rows[s] {
        case .removal(let k):
            guard case .failed = removalPhases[k] else { NSSound.beep(); return }
            removals.remove(at: k)
            removalPhases = [:]
            reloadList()
            updateRoutingTexts()
        case .entry(let i):
            removeEntry(i, row: s)
        }
    }
    /// Entry `i` of the list, shown at table row `s`, removed as − removes it.
    private func removeEntry(_ i: Int, row s: Int) {
        let id = working[currentIndex].id
        let mode = working[currentIndex].lanAccess.splitMode
        let entry = activeList[i]
        let status = routingStatus(id)
        let waits = RoutingStatus.removalWaitsForUpdate(entry: entry, mode: mode, profileID: id,
                                                        live: status.live, record: status.inputs?.record)
        activeList.remove(at: i)
        // Saved first: the removal waits for the change count this save makes.
        persist()
        if waits {
            removals.append(PendingRemoval(entry: entry, index: s, profileID: id, mode: mode,
                                           seq: liveChangeSeq()))
        }
        reloadList()
        updateRoutingTexts()
    }

    @objc private func addRow() {
        guard hasSelection else { return }
        let keys = Set(working[currentIndex].endpoints.map { $0.key })
        let key = makeKey(from: "endpoint", existing: keys)
        working[currentIndex].endpoints.append(Endpoint(key: key, label: "New Endpoint", host: "vpn.example.com"))
        endpointTable.reloadData()
        endpointTable.scrollRowToVisible(working[currentIndex].endpoints.count - 1)
        persist()
    }

    @objc private func removeRow() {
        let s = endpointTable.selectedRow
        guard hasSelection, s >= 0, s < working[currentIndex].endpoints.count else { return }
        working[currentIndex].endpoints.remove(at: s)
        endpointTable.reloadData()
        persist()
    }

    // MARK: - Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === profileTable { return working.count }
        guard hasSelection else { return 0 }
        if tableView === exceptionTable { return rows.count }
        return working[currentIndex].endpoints.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === profileTable {
            guard row < working.count else { return nil }
            // Wrapped in a cell view and pinned to centreY. A bare NSTextField
            // returned here gets its intrinsic height at the top of the row,
            // which reads as the name sitting too high.
            let cell = NSTableCellView()
            let tf = NSTextField(labelWithString: working[row].name)
            tf.lineBreakMode = .byTruncatingTail
            // Renaming happens here rather than in a form field: double-click,
            // or ⋯ ▸ Rename Profile.
            tf.isEditable = true
            tf.isBordered = false
            tf.drawsBackground = false
            tf.delegate = self
            tf.tag = row
            tf.identifier = NSUserInterfaceItemIdentifier("profileName")
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }
        if tableView === exceptionTable {
            guard hasSelection, row < rows.count else { return nil }
            if case .removal(let k) = rows[row] {
                return removalCell(removals[k], phase: removalPhases[k] ?? .removing,
                                   status: tableColumn?.identifier.rawValue == "status")
            }
            guard case .entry(let i) = rows[row], i < activeList.count else { return nil }
            if tableColumn?.identifier.rawValue == "status" {
                return statusCell(statuses[safe: i] ?? .noStatus)
            }
            let tf = NSTextField()
            tf.isBordered = false; tf.drawsBackground = false
            tf.isEditable = true; tf.tag = i; tf.delegate = self
            tf.identifier = NSUserInterfaceItemIdentifier("exception")
            tf.usesSingleLineMode = true
            tf.lineBreakMode = .byTruncatingTail
            tf.placeholderString = "192.168.1.0/24"
            tf.stringValue = activeList[i]
            return tf
        }
        guard let col = tableColumn, hasSelection,
              row < working[currentIndex].endpoints.count else { return nil }
        let ep = working[currentIndex].endpoints[row]
        let id = col.identifier.rawValue
        if id == "star" {
            let b = NSButton(); b.setButtonType(.momentaryChange); b.isBordered = false
            b.title = ep.favorite ? "★" : "☆"; b.font = .systemFont(ofSize: 14)
            b.tag = row; b.target = self; b.action = #selector(toggleStar(_:))
            b.toolTip = Self.favouriteText
            return b
        }
        let tf = NSTextField(); tf.isBordered = false; tf.drawsBackground = false
        tf.isEditable = true; tf.tag = row; tf.delegate = self; tf.identifier = col.identifier
        // A plain NSTextField wraps by default, and a hostname like
        // "vpn-gw-1.example.com" breaks at a hyphen — the second line then gets
        // clipped by the 20pt row, rendering as a bare "vpn-". Keep cells on one
        // line and truncate with an ellipsis instead.
        tf.usesSingleLineMode = true
        tf.lineBreakMode = .byTruncatingTail
        tf.cell?.wraps = false
        tf.cell?.isScrollable = true
        defer {
            // Long labels and hostnames legitimately exceed their column, so make
            // the ellipsis non-lossy instead of widening the table for outliers.
            tf.toolTip = tf.stringValue.isEmpty ? nil : tf.stringValue
        }
        switch id {
        case "key":   tf.stringValue = ep.key
        case "label": tf.stringValue = ep.label
        case "host":  tf.stringValue = ep.host
        case "authgroup":
            tf.stringValue = ep.authgroup
            // Blank means inherit, so show what it would inherit as placeholder
            // text. That distinguishes "same as the profile" from "no group at
            // all", which an empty cell alone cannot.
            let inherited = working[currentIndex].authgroup
            tf.placeholderString = inherited.isEmpty ? "none" : inherited
        default: break
        }
        return tf
    }

    /// One entry's status icon: nothing for `.none`, otherwise the symbol with the
    /// detail as its tooltip and accessibility label.
    private func statusCell(_ s: EntryStatus) -> NSView {
        let iv = NSImageView()
        iv.identifier = NSUserInterfaceItemIdentifier("entryStatus")
        guard let symbol = Self.statusSymbol(s.kind) else { return iv }
        iv.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)
        iv.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        iv.contentTintColor = symbol.tint
        iv.toolTip = s.detail
        iv.setAccessibilityLabel(Self.statusName(s.kind) + ". " + s.detail)
        return iv
    }

    /// A pending removal's row: the entry dimmed with a spinner while the update runs,
    /// or restored with its failure when it didn't go live. Never editable.
    private func removalCell(_ r: PendingRemoval, phase: RemovalPhase, status: Bool) -> NSView {
        let detail: String
        if case .failed(let s) = phase { detail = s.detail } else { detail = RoutingStatus.removingText }
        if status {
            if case .failed(let s) = phase { return statusCell(s) }
            let spinner = NSProgressIndicator()
            spinner.identifier = NSUserInterfaceItemIdentifier("removing")
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isDisplayedWhenStopped = true
            spinner.toolTip = detail
            spinner.setAccessibilityLabel("Removing. " + detail)
            spinner.startAnimation(nil)
            // Centred in the 22 pt column at the small size, not stretched over the row.
            let holder = NSView()
            spinner.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
                spinner.widthAnchor.constraint(equalToConstant: 14),
                spinner.heightAnchor.constraint(equalToConstant: 14),
            ])
            return holder
        }
        let tf = NSTextField(labelWithString: r.entry)
        tf.identifier = NSUserInterfaceItemIdentifier("removal")
        tf.lineBreakMode = .byTruncatingTail
        tf.textColor = phase == .removing ? .tertiaryLabelColor : .labelColor
        tf.toolTip = detail
        tf.setAccessibilityHelp(detail)
        return tf
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView, tv === profileTable, !loading else { return }
        let sel = profileTable.selectedRow
        guard sel >= 0, sel < working.count, sel != currentIndex else { return }
        captureFields()
        persist()
        currentIndex = sel
        loadProfileIntoFields()
    }

    // MARK: - Text editing

    /// Begin inline renaming of the selected row. Bound to a double-click and to
    /// ⋯ ▸ Rename Profile, since double-click alone isn't especially findable.
    @objc private func renameSelectedProfile() {
        guard hasSelection else { return }
        profileTable.editColumn(0, row: currentIndex, with: nil, select: true)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !loading else { return }
        guard let control = obj.object as? NSControl else { return }

        // Inline rename from the sidebar.
        if let tf = control as? NSTextField, tf.identifier?.rawValue == "profileName" {
            let row = tf.tag
            guard row >= 0, row < working.count else { return }
            let typed = tf.stringValue.trimmingCharacters(in: .whitespaces)
            // A blank name leaves an unlabelled row and nothing to show in the
            // Active-profile popup, so put the old one back rather than store it.
            if typed.isEmpty {
                tf.stringValue = working[row].name
                return
            }
            working[row].name = typed
            persist()
            return
        }
        // Endpoint cell editors carry the column identifier plus a row tag.
        if let tf = control as? NSTextField, tf.identifier?.rawValue == "exception" {
            let r = tf.tag
            guard hasSelection, r < activeList.count else { return }
            let typed = tf.stringValue.trimmingCharacters(in: .whitespaces)
            // Reject here rather than at connect time: the root helper refuses
            // the whole tunnel over one bad entry, and that failure is only
            // visible in the log.
            if !typed.isEmpty, !VPNRunner.isValidExceptionEntry(typed) {
                NSSound.beep()
                tf.stringValue = activeList[r]
                return
            }
            if typed.isEmpty, !activeList[r].trimmingCharacters(in: .whitespaces).isEmpty {
                // Clearing an entry that had text removes it, as − does (Removing… while
                // it is still applied), so an emptied row never keeps routing. Deferred
                // like the drop below.
                let stored = activeList[r]
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hasSelection, r < self.activeList.count, self.activeList[r] == stored,
                          let s = self.rows.firstIndex(of: .entry(r)) else { return }
                    self.removeEntry(r, row: s)
                }
                return
            }
            if typed.isEmpty {
                // Leaving a row empty abandons it rather than parking a blank in the
                // list. Deferred because the table is still finishing this edit
                // session, and reloading inside it leaves the editor orphaned.
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.dropBlankExceptions() else { return }
                    self.reloadList()
                    self.updateRoutingTexts()
                    self.persist()
                }
                return
            }
            activeList[r] = typed
            updateRoutingTexts()
            persist()
            return
        }
        if let tf = control as? NSTextField, let colId = tf.identifier?.rawValue,
           ["key", "label", "host", "authgroup"].contains(colId) {
            let r = tf.tag
            guard hasSelection, r < working[currentIndex].endpoints.count else { return }
            let v = tf.stringValue.trimmingCharacters(in: .whitespaces)
            switch colId {
            case "key":   working[currentIndex].endpoints[r].key = v
            case "label": working[currentIndex].endpoints[r].label = v
            case "host":  working[currentIndex].endpoints[r].host = v
            case "authgroup":
                // Clearing the cell restores inheritance rather than setting an
                // empty group, which is why blank is the "unset" representation.
                working[currentIndex].endpoints[r].authgroup = v
            default: break
            }
            persist()
            return
        }
        // Name / exceptions / auth-group editor.
        applyProfile()
    }

}

// ── AI Assistants pane ───────────────────────────────────────────────────────
// The MCP server's switch, Show Config…, and the apps that have asked to use it with
// each one's access level. Laid out like General: one right-aligned label column (the
// same width as General's, so the window keeps its width), one control column, and the
// explanations behind a "?". A level is changed in place (the row's Access popup or
// its context menu): one that takes access away applies at once, one that gives more
// is confirmed first, and Custom… opens a per-tool checklist whose Save is the
// confirmation. Removing an app means "ask again next time". Turning the switch off
// removes the socket and keeps the levels.
final class AIAssistantsPane: SettingsPane, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    override var naturalWidth: CGFloat { 540 }

    private(set) var mcpCheck: NSButton!
    private(set) var helpButton: NSButton!
    private(set) var helpPopover: NSPopover?
    /// The server's state as a dot and a short word, like General's Privileged helper.
    private(set) var mcpLight: NSImageView!
    private(set) var mcpStatusText: NSTextField!
    private(set) var showConfigButton: NSButton!
    private(set) var tableView: NSTableView!
    private(set) var removeButton: NSButton!
    private(set) var removeAllButton: NSButton!
    private(set) var saveErrorHint: NSTextField!
    private(set) var emptyLabel: NSTextField!
    /// The Show Config sheet while it is open.
    private(set) var configSheet: MCPConfigSheet?
    /// The Custom checklist while it is open.
    private(set) var customSheet: MCPCustomAccessSheet?
    private var loading = false
    private(set) var shown: [MCPApprovalRecord] = []

    /// Where the sheet's Copy writes. A harness swaps in a private pasteboard so a test
    /// never overwrites the user's clipboard.
    var pasteboard: NSPasteboard = .general
    /// Where the sheet remembers the last chosen client. A harness uses a test suite.
    var defaults: UserDefaults = .standard
    /// The helper the config points at: this bundle's own copy, so the snippet names
    /// wherever the app was actually installed.
    var mcpHelperPath: () -> String = {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/anyway-mcp").path
    }
    /// The running server's state. Injectable so a harness can show a real state
    /// without creating a socket.
    var mcpStatusProvider: () -> MCPServer.Status? = {
        (NSApp.delegate as? AppDelegate)?.mcpServer?.status
    }
    /// The answered hosts. Injectable so a harness can use a scratch-backed store.
    var approvalsProvider: () -> MCPHostApprovals? = {
        (NSApp.delegate as? AppDelegate)?.mcpApprovals
    }
    /// Asks before a level that lets the app use more tools; `done(true)` means go
    /// ahead. The app's is a sheet on the Settings window. A harness answers without one.
    var confirmChange: (_ record: MCPApprovalRecord, _ access: MCPAccess, _ window: NSWindow?,
                        _ done: @escaping (Bool) -> Void) -> Void = AIAssistantsPane.askToChange

    /// The Date column: the day only, with a two-digit year in the locale's order
    /// (09/22/26, 26/09/22), which fits its 64 pt where a four-digit year does not.
    /// The date and time are in its tooltip.
    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("yyMMdd")
        return f
    }()
    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// The Access popup's levels, in order; Custom… follows a separator.
    static let popupLevels: [MCPAccessLevel] = [.notAllowed, .readOnly, .readAndSettings, .fullControl]
    static let customTitle = "Custom…"

    static let mcpExplanation =
        "Lets AI assistants such as Kiro or Claude check and control AnywayConnect through a helper "
        + "in this app. Local only: the helper talks to the app over a socket on this Mac, and nothing "
        + "listens on the network.\n\n"
        + "The first time an app starts the helper, AnywayConnect asks which access to give it: "
        + "Read only (status, endpoints, routing and logs), Read and change settings (also profiles, "
        + "routing lists, the local proxy and the public IP check), or Full control (also connect and "
        + "disconnect). A call outside its level asks again, to allow it once or always.\n\n"
        + "Apps lists each app's level. Change it with the Access menu, choose Custom… to pick tools "
        + "one by one, or remove the app to be asked again. The list is a consent record: "
        + "it doesn't stop software already running as you from going through an app you allowed.\n\n"
        + "Turning this off removes the socket and keeps the levels."

    override func content() -> NSView {
        // "MCP server:" is the row's label; what it allows is in the "?".
        mcpCheck = check("Enable", #selector(applyMCP))
        mcpCheck.setAccessibilityLabel("Enable the MCP server")
        // The same "?" as General's public IP row.
        helpButton = NSButton(title: "", target: self, action: #selector(showMCPHelp))
        helpButton.bezelStyle = .helpButton
        helpButton.controlSize = .small
        helpButton.toolTip = Self.mcpExplanation
        helpButton.setAccessibilityLabel("About the MCP server")
        helpButton.translatesAutoresizingMaskIntoConstraints = false
        let mcpRow = NSStackView(views: [mcpCheck, helpButton])
        mcpRow.orientation = .horizontal
        mcpRow.alignment = .centerY
        mcpRow.spacing = 4
        mcpLight = statusLight()
        mcpStatusText = statusText("—")
        mcpStatusText.lineBreakMode = .byTruncatingTail
        showConfigButton = button("Show Config…", #selector(showConfig))
        // Laid out as General's status rows: the dot and word, then the button at the
        // right edge of the same width.
        let statusSpacer = NSView()
        statusSpacer.translatesAutoresizingMaskIntoConstraints = false
        statusSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let mcpStatusRow = NSStackView(views: [mcpLight, mcpStatusText, statusSpacer, showConfigButton])
        mcpStatusRow.orientation = .horizontal
        mcpStatusRow.alignment = .centerY
        mcpStatusRow.spacing = 6
        mcpStatusRow.translatesAutoresizingMaskIntoConstraints = false
        mcpStatusRow.widthAnchor.constraint(equalToConstant: kHintWidth).isActive = true

        tableView = NSTableView()
        tableView.identifier = NSUserInterfaceItemIdentifier("approvedHosts")
        tableView.rowHeight = 34
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        // Widths 120/180/64 plus 3 x 6 = 382, inside the 383 pt left by kHintWidth after
        // the 2 pt bezel and a 15 pt legacy scroller. App takes whatever else there is;
        // Access fits its small popup at the longest level (Read and change settings,
        // 175 pt), and Date shows the day only.
        tableView.intercellSpacing = NSSize(width: 6, height: 2)
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id, title, w, minW) in [("app", "App", 120, 120), ("access", "Access", 180, 180),
                                     ("date", "Date", 64, 64)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = CGFloat(w)
            c.minWidth = CGFloat(minW)
            tableView.addTableColumn(c)
        }
        tableView.dataSource = self
        tableView.delegate = self
        let rowMenu = NSMenu()
        rowMenu.autoenablesItems = false
        rowMenu.delegate = self
        tableView.menu = rowMenu
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = tableView
        emptyLabel = NSTextField(labelWithString: "No apps have asked yet.")
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byTruncatingTail
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        // Overlaid in a container rather than added to the scroll view, whose tiling
        // repositions its own subviews and left the label over the header.
        let list = NSView()
        list.translatesAutoresizingMaskIntoConstraints = false
        list.addSubview(scroll)
        list.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            list.widthAnchor.constraint(equalToConstant: kHintWidth),
            list.heightAnchor.constraint(equalToConstant: 170),
            scroll.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: list.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: list.centerXAnchor),
            // Below the header row.
            emptyLabel.centerYAnchor.constraint(equalTo: list.centerYAnchor, constant: 12),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: list.widthAnchor, constant: -40),
        ])

        removeButton = button("Remove", #selector(removeSelected))
        removeAllButton = button("Remove All", #selector(removeAll))
        saveErrorHint = NSTextField(labelWithString: "")
        saveErrorHint.font = .systemFont(ofSize: 11)
        saveErrorHint.textColor = .systemRed
        saveErrorHint.lineBreakMode = .byTruncatingTail
        saveErrorHint.translatesAutoresizingMaskIntoConstraints = false
        saveErrorHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Right-aligned like General's Install / Remove pair, inside the same width.
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let listButtons = NSStackView(views: [saveErrorHint, spacer, removeButton, removeAllButton])
        listButtons.orientation = .horizontal
        listButtons.alignment = .centerY
        listButtons.spacing = 6
        listButtons.translatesAutoresizingMaskIntoConstraints = false
        listButtons.widthAnchor.constraint(equalToConstant: kHintWidth).isActive = true

        let rows: [[NSView]] = [
            [formLabel("MCP server:"), mcpRow],
            [formLabel("Status:"), mcpStatusRow],
            [formLabel("Apps:"), list],
            [NSGridCell.emptyContentView, listButtons],
        ]
        let grid = form(rows)
        func row(_ view: NSView) -> NSGridRow? {
            guard let i = rows.firstIndex(where: { $0.contains(where: { $0 === view }) })
            else { return nil }
            return grid.row(at: i)
        }
        row(mcpStatusRow)?.topPadding = 4
        row(list)?.topPadding = 14
        row(list)?.yPlacement = .top
        // General's widest label, so both panes share one label column and the window
        // keeps the same width when switching between them.
        grid.column(at: 0).width = ceil(formLabel("openconnect binary:").intrinsicContentSize.width)
        return column([grid], spacing: 14)
    }

    override var focusChain: [NSView] {
        [mcpCheck, helpButton, showConfigButton, tableView, removeButton, removeAllButton]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self, selector: #selector(configDidChange),
            name: ConfigStore.didChangeNotification, object: nil)
        // The socket starts or stops after the checkbox's save reaches AppDelegate.
        NotificationCenter.default.addObserver(
            self, selector: #selector(mcpStatusDidChange),
            name: MCPServer.statusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(approvalsDidChange),
            name: MCPHostApprovals.didChangeNotification, object: nil)
    }

    func reload() {
        loadViewIfNeeded()
        loading = true
        mcpCheck.state = ConfigStore.shared.config.general.mcpEnabled ? .on : .off
        loading = false
        refreshMCPHint()
        reloadList()
    }

    @objc private func configDidChange() {
        guard isViewLoaded else { return }
        // The menu and other panes save config too; only the checkbox follows here.
        let wanted: NSControl.StateValue = ConfigStore.shared.config.general.mcpEnabled ? .on : .off
        if mcpCheck.state != wanted {
            loading = true
            mcpCheck.state = wanted
            loading = false
        }
        refreshMCPHint()
    }

    @objc private func mcpStatusDidChange() {
        guard isViewLoaded else { return }
        refreshMCPHint()
    }

    @objc private func approvalsDidChange() {
        guard isViewLoaded else { return }
        reloadList()
    }

    /// Writes only the MCP setting, so nothing else on another pane is overwritten.
    @objc private func applyMCP() {
        guard !loading else { return }
        let on = mcpCheck.state == .on
        ConfigStore.shared.update { c in c.general.mcpEnabled = on }
        notifyAppDelegate()
    }

    @objc private func showMCPHelp(_ sender: NSButton) {
        showHelp(Self.mcpExplanation, from: sender, store: &helpPopover)
    }

    // MARK: - MCP server state

    /// The server's state, or a fallback when there is no server object: a harness, or
    /// before applicationDidFinishLaunching created it.
    func currentMCPStatus() -> MCPServer.Status {
        if let s = mcpStatusProvider() { return s }
        if MCPIdentity.appSide(currentCodeIdentity()) == nil { return .unsigned }
        return mcpCheck.state == .on ? .unavailable("not running in this process") : .off
    }

    /// The dot, the word and its tooltip for a server state.
    static func mcpStatusLine(_ status: MCPServer.Status) -> (word: String, colour: NSColor, detail: String) {
        switch status {
        case .off:
            return ("Off", .tertiaryLabelColor, "The MCP server is off; AI assistants can't reach AnywayConnect.")
        case .listening:
            return ("Running", .systemGreen, "Listening on a local socket; nothing listens on the network.")
        case .unavailable(let reason):
            // The reason on the row too: it is what the user needs to act on.
            return ("Couldn't start: \(reason)", .systemOrange, "Couldn't start: \(reason).")
        case .unsigned:
            return ("Unavailable in this build", .tertiaryLabelColor,
                    "Needs an Apple-issued signing identity. This build is ad-hoc signed.")
        }
    }

    /// Show the server's state on the Status row, and whether Show Config can work.
    func refreshMCPHint() {
        guard mcpStatusText != nil else { return }
        let status = currentMCPStatus()
        let line = Self.mcpStatusLine(status)
        mcpLight.contentTintColor = line.colour
        mcpStatusText.stringValue = line.word
        mcpStatusText.textColor = line.colour == .tertiaryLabelColor ? .secondaryLabelColor : .labelColor
        mcpStatusText.toolTip = line.detail
        mcpLight.toolTip = line.detail
        mcpStatusText.setAccessibilityHelp(line.detail)
        let signed = status != .unsigned
        mcpCheck.isEnabled = signed
        // A translocated app runs from a randomised path that disappears, so a config
        // pointing there would stop working; the same goes for a missing helper.
        let path = mcpHelperPath()
        let usable = FileManager.default.isExecutableFile(atPath: path)
            && !path.contains("/AppTranslocation/")
        showConfigButton.isEnabled = signed && usable
        showConfigButton.toolTip = usable
            ? "MCP client configs that run \(path)"
            : "Move AnywayConnect to Applications and reopen it"
        updateListControls()
    }

    /// Opens the config examples as a sheet on the Settings window.
    @objc func showConfig() {
        guard configSheet == nil, let parent = view.window else { return }
        let sheet = MCPConfigSheet(helperPath: mcpHelperPath(), pasteboard: pasteboard, defaults: defaults,
                                   maxWidth: parent.contentLayoutRect.width)
        sheet.onClose = { [weak self] in self?.configSheet = nil }
        configSheet = sheet
        parent.beginSheet(sheet.window)
    }

    // MARK: - The list

    func reloadList() {
        guard tableView != nil else { return }
        // The list is newest first, so a changed answer moves to the top; the selection
        // follows the app, not the row number.
        let selectedKey = shown[safe: tableView.selectedRow]?.key
        shown = approvalsProvider()?.records ?? []
        tableView.reloadData()
        if let k = selectedKey, let row = shown.firstIndex(where: { $0.key == k }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        if let err = approvalsProvider()?.lastSaveError {
            saveErrorHint.stringValue = "Couldn't save the list: \(err)."
        } else {
            saveErrorHint.stringValue = ""
        }
        saveErrorHint.toolTip = saveErrorHint.stringValue
        updateListControls()
    }

    /// Whether levels can be changed here: a signed build with the app's approvals.
    private var canChange: Bool { currentMCPStatus() != .unsigned && approvalsProvider() != nil }

    private func updateListControls() {
        guard removeAllButton != nil else { return }
        let usable = canChange
        removeAllButton.isEnabled = usable && !shown.isEmpty
        removeButton.isEnabled = usable && shown.indices.contains(tableView.selectedRow)
        let col = tableView.column(withIdentifier: .init("access"))
        if col >= 0 {
            for row in shown.indices {
                (tableView.view(atColumn: col, row: row, makeIfNecessary: false)?.subviews
                    .first { $0 is NSPopUpButton } as? NSPopUpButton)?.isEnabled = usable
            }
        }
        emptyLabel.isHidden = !shown.isEmpty
        emptyLabel.stringValue = currentMCPStatus() != .unsigned ? "No apps have asked yet."
            : "Needs an Apple-issued signing identity."
    }

    @objc private func removeAll() {
        // No confirmation: undoing it costs one prompt per app (annotate's Forget All).
        approvalsProvider()?.removeAll()
    }

    /// The Access popup of `row`, for harnesses.
    func accessPopup(row: Int) -> NSPopUpButton? {
        let col = tableView.column(withIdentifier: .init("access"))
        guard col >= 0, shown.indices.contains(row) else { return nil }
        return tableView.view(atColumn: col, row: row, makeIfNecessary: true)?.subviews
            .first { $0 is NSPopUpButton } as? NSPopUpButton
    }

    @objc private func accessChosen(_ sender: MCPAccessPopUpButton) {
        guard let r = shown.first(where: { $0.key == sender.recordKey }),
              let raw = sender.selectedItem?.representedObject as? String,
              let level = MCPAccessLevel(rawValue: raw) else { reloadList(); return }
        choose(level, for: r)
    }

    /// A level chosen from the row's popup or context menu. Custom opens the checklist,
    /// also for an app that is Custom already.
    func choose(_ level: MCPAccessLevel, for r: MCPApprovalRecord) {
        if level == .custom { openCustomSheet(r) } else { change(r, to: MCPAccess(level: level)) }
    }

    /// Whether the app's record still has the identity and access `r` had.
    private static func unchanged(_ r: MCPApprovalRecord, in approvals: MCPHostApprovals) -> Bool {
        guard let now = approvals.records.first(where: { $0.key == r.key }) else { return false }
        return now.sameIdentity(as: r) && now.access == r.access
    }

    /// A level that takes access away (its tools are a subset of the current ones)
    /// applies at once. One that gives more is confirmed with the identity the record
    /// carries, and applies only if the record still carries that identity and access
    /// when the user confirms. Anything not applied puts the popup back.
    func change(_ r: MCPApprovalRecord, to access: MCPAccess) {
        guard canChange, let approvals = approvalsProvider(), r.access != access else { reloadList(); return }
        guard access.widens(over: r.access) else {
            approvals.setAccess(key: r.key, to: access)
            return
        }
        confirmChange(r, access, view.window) { [weak self] ok in
            guard let self else { return }
            if ok, let approvals = self.approvalsProvider(), Self.unchanged(r, in: approvals) {
                approvals.setAccess(key: r.key, to: access)
            } else {
                self.reloadList()
            }
        }
    }

    /// Opens the per-tool checklist as a sheet. Save stores Custom with the checked
    /// tools (and any tool names this build doesn't know, kept as they were); the sheet
    /// shows the identity, so Save is the confirmation.
    func openCustomSheet(_ r: MCPApprovalRecord) {
        guard canChange, customSheet == nil, let parent = view.window else { reloadList(); return }
        let sheet = MCPCustomAccessSheet(record: r)
        sheet.onClose = { [weak self] tools in
            guard let self else { return }
            self.customSheet = nil
            if let tools, let approvals = self.approvalsProvider(), Self.unchanged(r, in: approvals) {
                approvals.setAccess(key: r.key, to: MCPAccess(level: .custom, tools: tools))
            }
            self.reloadList()
        }
        customSheet = sheet
        parent.beginSheet(sheet.window)
    }

    /// What a level lets an app do, in words.
    static func capabilities(_ access: MCPAccess) -> String {
        switch access.level {
        case .notAllowed:
            return "It won't be able to use any tool."
        case .readOnly:
            return "It will be able to see the VPN status, endpoints, routing and logs."
        case .readAndSettings:
            return "It will be able to see the VPN status, endpoints, routing and logs, switch profiles, "
                + "change the routing lists and the Local VPN proxy, and refresh the public IP."
        case .fullControl:
            return "It will be able to see the VPN status, endpoints, routing and logs, switch profiles, "
                + "change the routing lists and the Local VPN proxy, refresh the public IP, and connect or disconnect."
        case .custom:
            let names = access.allowedOps.map(\.rawValue)
            return names.isEmpty ? "It won't be able to use any tool."
                : "It will be able to use " + names.joined(separator: ", ") + "."
        }
    }

    /// The confirmation's two texts: the same facts the first-use prompt shows.
    static func changeConfirmation(_ r: MCPApprovalRecord, to access: MCPAccess) -> (message: String, detail: String) {
        let name = MCPText.oneLine(r.name, max: 120)
        var lines = [capabilities(access)]
        switch r.kind {
        case .signed:
            lines.append(MCPText.oneLine(r.identityLabel, max: 400))
        case .unsigned:
            lines.append("Unsigned, identified by path. Whatever program is at this path later gets the same access.")
        }
        lines.append(MCPText.oneLine(r.path, max: 1024))
        let exe = (r.path as NSString).lastPathComponent
        if MCPHostName.isInterpreter(exe) {
            lines.append("“\(MCPText.oneLine(exe, max: MCPHostName.maxCharacters))” runs other programs. "
                + "Allowing it allows everything it runs, now and later.")
        }
        if r.kind == .signed {
            lines.append("Only this signature is allowed. Another app, or this one signed differently, is asked about again.")
        }
        return ("Change “\(name)” to \(access.level.displayName)?", lines.joined(separator: "\n\n"))
    }

    static let changeTitle = "Change"

    /// A sheet on the Settings window. Cancel is the default button (Return) and Change
    /// has no key, as the first-use prompt's Return means Don't Allow, so a stray
    /// keystroke can never grant.
    static func askToChange(_ r: MCPApprovalRecord, _ access: MCPAccess, _ window: NSWindow?,
                            _ done: @escaping (Bool) -> Void) {
        guard let window else { done(false); return }
        let t = changeConfirmation(r, to: access)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = t.message
        alert.informativeText = t.detail
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: changeTitle)
        alert.beginSheetModal(for: window) { done($0 == .alertSecondButtonReturn) }
        // Once the sheet is up: NSAlert assigns the keys itself while presenting it.
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        alert.window.defaultButtonCell = alert.buttons[0].cell as? NSButtonCell
    }

    // MARK: - The row's context menu

    func menuNeedsUpdate(_ menu: NSMenu) { fillRowMenu(menu, row: tableView.clickedRow) }

    /// The context menu for `row` (the clicked one; -1 for none, which leaves it empty):
    /// the five levels with the current one checked, then Remove.
    func fillRowMenu(_ menu: NSMenu, row: Int) {
        menu.removeAllItems()
        guard canChange, let r = shown[safe: row] else { return }
        for level in Self.popupLevels + [.custom] {
            let item = NSMenuItem(title: level == .custom ? Self.customTitle : level.displayName,
                                  action: #selector(menuChoose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [r.key, level.rawValue]
            item.state = r.access.level == level ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let remove = NSMenuItem(title: "Remove", action: #selector(menuRemove(_:)), keyEquivalent: "")
        remove.target = self
        remove.representedObject = r.key
        menu.addItem(remove)
    }

    @objc private func menuChoose(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2,
              let r = shown.first(where: { $0.key == pair[0] }),
              let level = MCPAccessLevel(rawValue: pair[1]) else { return }
        choose(level, for: r)
    }

    @objc private func menuRemove(_ sender: NSMenuItem) {
        guard let key = (sender.representedObject as? String) else { return }
        if shown[safe: tableView.selectedRow]?.key == key { tableView.deselectAll(nil) }
        approvalsProvider()?.remove(key: key)
    }

    @objc private func removeSelected() {
        let row = tableView.selectedRow
        guard shown.indices.contains(row) else { return }
        let key = shown[row].key
        // Cleared first, so the selection can't land on the row that moves up.
        tableView.deselectAll(nil)
        approvalsProvider()?.remove(key: key)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableViewSelectionDidChange(_ notification: Notification) { updateListControls() }

    /// The row's full identity, for its tooltip: the signature, or the path that stands
    /// in for one.
    static func identityTooltip(_ r: MCPApprovalRecord) -> String {
        let path = MCPText.oneLine(r.path, max: 1024)
        switch r.kind {
        case .signed:   return MCPText.oneLine(r.identityLabel, max: 400) + "\n" + path
        case .unsigned: return "Unsigned, identified by path:\n" + path
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shown.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let r = shown[row]
        let cell = NSTableCellView()
        cell.toolTip = Self.identityTooltip(r)
        func text(_ s: String, size: CGFloat = 13, secondary: Bool = false,
                  truncation: NSLineBreakMode = .byTruncatingTail) -> NSTextField {
            let tf = NSTextField(labelWithString: s)
            tf.font = .systemFont(ofSize: size)
            tf.textColor = secondary ? .secondaryLabelColor : .labelColor
            tf.lineBreakMode = truncation
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return tf
        }
        func place(_ views: [NSView]) {
            let stack = NSStackView(views: views)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 0
            stack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
                stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            for v in views { v.widthAnchor.constraint(lessThanOrEqualTo: cell.widthAnchor, constant: -8).isActive = true }
        }
        switch id {
        case "app":
            let name = text(MCPText.oneLine(r.name, max: 120))
            // The identity as a second, smaller line; the full text is in the tooltip.
            let identity = text(MCPText.oneLine(r.identityLabel, max: 120), size: 11, secondary: true,
                                truncation: .byTruncatingMiddle)
            place([name, identity])
        case "access":
            let popup = MCPAccessPopUpButton(frame: .zero, pullsDown: false)
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
            popup.recordKey = r.key
            for level in Self.popupLevels {
                popup.addItem(withTitle: level.displayName)
                popup.lastItem?.representedObject = level.rawValue
            }
            popup.menu?.addItem(.separator())
            // The current state reads "Custom"; on another level the item opens the checklist.
            popup.addItem(withTitle: r.access.level == .custom ? MCPAccessLevel.custom.displayName : Self.customTitle)
            popup.lastItem?.representedObject = MCPAccessLevel.custom.rawValue
            popup.lastItem?.toolTip = "Choose the tools one by one"
            if let i = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == r.access.level.rawValue }) {
                popup.selectItem(at: i)
            }
            popup.toolTip = "May use: " + MCPPromptLayout.toolList(r.access)
            popup.setAccessibilityLabel("Access for \(MCPText.oneLine(r.name, max: 120))")
            popup.target = self
            popup.action = #selector(accessChosen(_:))
            popup.isEnabled = canChange
            popup.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(popup)
            NSLayoutConstraint.activate([
                popup.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                popup.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                popup.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        case "date":
            let date = text(Self.dateFormatter.string(from: r.decidedAt), size: 11)
            date.toolTip = Self.dateTimeFormatter.string(from: r.decidedAt)
            place([date])
        default:
            return nil
        }
        return cell
    }
}

/// The Access popup of one row of AI Assistants' list; it knows its app's key, so the
/// choice reaches the right record however the rows have moved.
final class MCPAccessPopUpButton: NSPopUpButton {
    var recordKey = ""
}

/// Escape cancels the Custom checklist.
final class MCPCustomAccessWindow: NSWindow {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// "Tools “Kiro” may use": one checkbox per tool, grouped by category, starting from
/// what the app may use now. Save hands back the checked tool names plus any names in
/// the record that this build doesn't know (kept, never granting); Cancel hands back
/// nothing. Return means Cancel and Save has no key, so a stray keystroke never grants.
final class MCPCustomAccessSheet: NSObject {
    static let width: CGFloat = 360
    static let inset: CGFloat = 20

    let window: MCPCustomAccessWindow
    let record: MCPApprovalRecord
    private(set) var checkboxes: [MCPOp: NSButton] = [:]
    /// The group titles, top to bottom.
    private(set) var groupLabels: [NSTextField] = []
    private(set) var cancelButton: NSButton!
    private(set) var saveButton: NSButton!
    /// Called once, when the sheet has closed: the tools to store, or nil for Cancel.
    var onClose: ((_ tools: [String]?) -> Void)?

    init(record: MCPApprovalRecord) {
        self.record = record
        window = MCPCustomAccessWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 200),
                                       styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.onCancel = { [weak self] in self?.cancel() }
        build()
    }

    func checkbox(for op: MCPOp) -> NSButton? { checkboxes[op] }

    /// The checked tools, in MCPOp order.
    var checkedTools: [String] {
        MCPOp.allCases.filter { checkboxes[$0]?.state == .on }.map(\.rawValue)
    }

    private func build() {
        let name = MCPText.oneLine(record.name, max: 120)
        func label(_ s: String, _ font: NSFont, _ color: NSColor = .labelColor) -> NSTextField {
            let f = NSTextField(wrappingLabelWithString: s)
            f.font = font
            f.textColor = color
            f.isSelectable = false
            f.preferredMaxLayoutWidth = Self.width - 2 * Self.inset
            return f
        }
        var rows: [NSView] = [label("Tools “\(name)” may use", .boldSystemFont(ofSize: 13))]
        let identity: String
        switch record.kind {
        case .signed:   identity = MCPText.oneLine(record.identityLabel, max: 400)
        case .unsigned: identity = "Unsigned, identified by path: " + MCPText.oneLine(record.path, max: 1024)
        }
        let id = label(identity, .systemFont(ofSize: 11), .secondaryLabelColor)
        id.toolTip = AIAssistantsPane.identityTooltip(record)
        rows.append(id)
        let allowed = Set(record.access.allowedOps)
        var groups: [NSView] = []
        for category in MCPToolCategory.allCases {
            let title = label(category.displayName, .systemFont(ofSize: 12, weight: .semibold))
            groupLabels.append(title)
            var items: [NSView] = [title]
            for op in MCPOp.allCases where op.category == category {
                let b = NSButton(checkboxWithTitle: op.title, target: nil, action: nil)
                b.toolTip = op.rawValue
                b.state = allowed.contains(op) ? .on : .off
                checkboxes[op] = b
                items.append(b)
            }
            let g = NSStackView(views: items)
            g.orientation = .vertical
            g.alignment = .leading
            g.spacing = 4
            g.setCustomSpacing(6, after: title)
            groups.append(g)
        }
        let groupStack = NSStackView(views: groups)
        groupStack.orientation = .vertical
        groupStack.alignment = .leading
        groupStack.spacing = 12
        rows.append(groupStack)

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\r"
        let save = NSButton(title: "Save", target: self, action: #selector(saveTapped))
        save.bezelStyle = .rounded
        save.keyEquivalent = ""
        cancelButton = cancel
        saveButton = save
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer, save, cancel])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        buttons.translatesAutoresizingMaskIntoConstraints = false
        rows.append(buttons)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(14, after: id)
        stack.setCustomSpacing(18, after: groupStack)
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
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.defaultButtonCell = cancel.cell as? NSButtonCell
        window.initialFirstResponder = cancel
    }

    @objc private func cancelTapped() { cancel() }
    @objc private func saveTapped() { save() }

    func save() {
        let known = Set(MCPOp.allCases.map(\.rawValue))
        close(checkedTools + record.access.tools.filter { !known.contains($0) })
    }

    func cancel() { close(nil) }

    private func close(_ tools: [String]?) {
        guard let done = onClose else { return }
        onClose = nil
        if let parent = window.sheetParent { parent.endSheet(window) } else { window.orderOut(nil) }
        done(tools)
    }
}

// Safe indexing helper.
extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// The "?" popover of every help button, in Settings and its sheets. A second click on
/// the same button closes it.
func showHelpPopover(_ message: String, from sender: NSButton, store: inout NSPopover?) {
    if let p = store, p.isShown { p.close(); return }
    let text = NSTextField(wrappingLabelWithString: message)
    text.isSelectable = false
    text.translatesAutoresizingMaskIntoConstraints = false
    text.preferredMaxLayoutWidth = 300
    text.widthAnchor.constraint(equalToConstant: 300).isActive = true
    let container = NSView()
    container.addSubview(text)
    NSLayoutConstraint.activate([
        text.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
        text.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
        text.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
        text.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
    ])
    let vc = NSViewController()
    vc.view = container
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = vc
    store = popover
    popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
}
