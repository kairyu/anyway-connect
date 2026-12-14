import AppKit

// Settings ▸ AI Assistants ▸ Show Config…: a sheet with a client pop-up, one line
// saying where the snippet goes, the snippet in a read-only code area, and Copy.
// The snippets themselves come from MCPClientConfig, which has no AppKit in it.

/// Escape closes the sheet, as Done does.
final class MCPConfigSheetWindow: NSWindow {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

final class MCPConfigSheet: NSObject {
    /// The last chosen client, in the app's own defaults (not config.json): it is a
    /// view preference, not a setting the app acts on.
    static let lastClientKey = "MCPConfigLastClient"

    let window: MCPConfigSheetWindow
    private(set) var clientPopup: NSPopUpButton!
    private(set) var destinationLabel: NSTextField!
    private(set) var textView: NSTextView!
    private(set) var copyButton: NSButton!
    private(set) var doneButton: NSButton!
    private(set) var client: MCPClient

    private let helperPath: String
    private let pasteboard: NSPasteboard
    private let defaults: UserDefaults
    private var copiedReset: DispatchWorkItem?
    /// Called once the sheet has closed, so the owner can let go of it.
    var onClose: (() -> Void)?

    /// The code area's font, the largest of these sizes at which the longest snippet
    /// fits inside the Settings window.
    private static let codeSizes: [CGFloat] = [12, 11.5, 11, 10.5, 10]
    private var codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let maxWidth: CGFloat
    private static let padding: CGFloat = 20
    private static let codeInset = NSSize(width: 10, height: 8)
    private static let codeBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.965, alpha: 1)
    }

    static func savedClient(in defaults: UserDefaults) -> MCPClient {
        defaults.string(forKey: lastClientKey).flatMap(MCPClient.init(rawValue:)) ?? .defaultClient
    }

    /// `maxWidth` is the widest the sheet should be: the Settings window's content
    /// width, so the sheet never hangs over the window's sides.
    init(helperPath: String, pasteboard: NSPasteboard, defaults: UserDefaults, maxWidth: CGFloat) {
        self.helperPath = helperPath
        self.maxWidth = maxWidth
        self.pasteboard = pasteboard
        self.defaults = defaults
        self.client = Self.savedClient(in: defaults)
        window = MCPConfigSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.onCancel = { [weak self] in self?.close() }
        build()
        show(client)
    }

    private func build() {
        clientPopup = NSPopUpButton()
        clientPopup.addItems(withTitles: MCPClient.allCases.map(\.title))
        clientPopup.target = self
        clientPopup.action = #selector(clientChanged)
        clientPopup.translatesAutoresizingMaskIntoConstraints = false
        clientPopup.widthAnchor.constraint(equalToConstant: 200).isActive = true

        destinationLabel = NSTextField(labelWithString: "")
        destinationLabel.font = .systemFont(ofSize: 11)
        destinationLabel.textColor = .secondaryLabelColor
        destinationLabel.lineBreakMode = .byTruncatingMiddle
        destinationLabel.isSelectable = true
        destinationLabel.translatesAutoresizingMaskIntoConstraints = false

        let clientLabel = NSTextField(labelWithString: "Client:")
        clientLabel.font = .systemFont(ofSize: 13)
        clientLabel.alignment = .right
        let grid = NSGridView(views: [[clientLabel, clientPopup],
                                      [NSGridCell.emptyContentView, destinationLabel]])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.columnSpacing = 8
        grid.rowSpacing = 6
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.row(at: 0).yPlacement = .center
        grid.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        // Wide and tall enough for the longest snippet with this helper path, measured
        // once so switching clients never resizes the sheet. The font steps down to fit
        // inside the Settings window. A path too long even then widens the sheet, and
        // past 760 pt the code area scrolls sideways; nothing is cut off.
        let snippets = MCPClient.allCases.map { MCPClientConfig.snippet(for: $0, helperPath: helperPath) }
        let room = maxWidth - 2 * Self.padding - 4
        var measured: [NSSize] = []
        for size in Self.codeSizes {
            codeFont = .monospacedSystemFont(ofSize: size, weight: .regular)
            measured = snippets.map { measure($0) }
            if (measured.map(\.width).max() ?? 0) <= room { break }
        }
        let codeW = min(max(measured.map(\.width).max() ?? 0, 440), 760).rounded(.up)
        let codeH = min(max(measured.map(\.height).max() ?? 0, 120), 320).rounded(.up)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = Self.codeBackground
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: codeW, height: codeH))
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = false
        tv.font = codeFont
        tv.textColor = .labelColor
        tv.drawsBackground = true
        tv.backgroundColor = Self.codeBackground
        tv.textContainerInset = Self.codeInset
        // No wrapping: the line is as long as it is, and the view scrolls if it must.
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width, .height]
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude)
        tv.setAccessibilityLabel("Config")
        scroll.documentView = tv
        textView = tv
        // The bezel takes a point on each side.
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: codeW + 4),
            scroll.heightAnchor.constraint(equalToConstant: codeH + 4),
        ])

        copyButton = NSButton(title: "Copy", target: self, action: #selector(copy(_:)))
        copyButton.bezelStyle = .rounded
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        // Fixed, so "Copied" doesn't move Done.
        copyButton.widthAnchor.constraint(equalToConstant: 90).isActive = true
        doneButton = NSButton(title: "Done", target: self, action: #selector(done(_:)))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.translatesAutoresizingMaskIntoConstraints = false
        doneButton.widthAnchor.constraint(equalToConstant: 90).isActive = true
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer, copyButton, doneButton])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        buttons.translatesAutoresizingMaskIntoConstraints = false

        let body = NSStackView(views: [grid, scroll, buttons])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 14
        body.setCustomSpacing(20, after: scroll)
        body.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true

        let root = NSView()
        root.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.padding),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.padding),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.padding),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.padding),
            destinationLabel.widthAnchor.constraint(lessThanOrEqualToConstant: codeW - 60),
        ])
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        window.setContentSize(root.fittingSize)
        window.initialFirstResponder = clientPopup
        window.defaultButtonCell = doneButton.cell as? NSButtonCell
    }

    /// The size a snippet needs in the code area, insets included.
    private func measure(_ s: String) -> NSSize {
        let attrs: [NSAttributedString.Key: Any] = [.font: codeFont]
        var w: CGFloat = 0
        let lines = s.components(separatedBy: "\n")
        for line in lines { w = max(w, (line as NSString).size(withAttributes: attrs).width) }
        let lineH = ceil(NSLayoutManager().defaultLineHeight(for: codeFont))
        // The text container adds a line-fragment padding of 5 pt on each side.
        return NSSize(width: ceil(w) + 2 * Self.codeInset.width + 10 + 2,
                      height: lineH * CGFloat(lines.count) + 2 * Self.codeInset.height + 2)
    }

    /// Show a client's snippet and remember the choice.
    func show(_ c: MCPClient) {
        client = c
        if let i = MCPClient.allCases.firstIndex(of: c) { clientPopup.selectItem(at: i) }
        destinationLabel.stringValue = c.destination
        destinationLabel.toolTip = c.destination
        textView.string = MCPClientConfig.snippet(for: c, helperPath: helperPath)
        textView.scroll(.zero)
        defaults.set(c.rawValue, forKey: Self.lastClientKey)
        resetCopyTitle()
    }

    @objc private func clientChanged() {
        let i = clientPopup.indexOfSelectedItem
        guard MCPClient.allCases.indices.contains(i) else { return }
        show(MCPClient.allCases[i])
    }

    /// Exactly the text shown, as a plain string.
    @objc func copy(_ sender: Any?) {
        pasteboard.clearContents()
        pasteboard.setString(textView.string, forType: .string)
        copyButton.title = "Copied"
        copiedReset?.cancel()
        let reset = DispatchWorkItem { [weak self] in self?.resetCopyTitle() }
        copiedReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: reset)
    }

    private func resetCopyTitle() {
        copiedReset?.cancel()
        copiedReset = nil
        copyButton.title = "Copy"
    }

    @objc func done(_ sender: Any?) { close() }

    func close() {
        copiedReset?.cancel()
        if let parent = window.sheetParent { parent.endSheet(window) } else { window.orderOut(nil) }
        onClose?()
        onClose = nil
    }
}
