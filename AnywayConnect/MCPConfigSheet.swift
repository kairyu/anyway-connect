import AppKit

// Settings ▸ AI Assistants ▸ Show Config… and Profiles ▸ Proxy ▸ Show Config…: a
// sheet with a pop-up of tools, one line saying where the snippet goes, the snippet in
// a read-only code area, Copy and Done (SnippetSheet). The snippets themselves come
// from MCPClientConfig and LocalProxyClientConfig, which have no AppKit in them.
// SnippetCodeArea is the code area itself.

/// A read-only, selectable, unwrapped monospaced text view in a bezelled scroll view,
/// on a background that follows light and dark mode.
enum SnippetCodeArea {
    static let inset = NSSize(width: 10, height: 8)
    static let background = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.965, alpha: 1)
    }

    /// The largest of `sizes` at which the widest snippet fits in `room`, or the
    /// smallest, with every snippet's measured size at that font.
    static func font(fitting snippets: [String], room: CGFloat,
                     sizes: [CGFloat]) -> (font: NSFont, sizes: [NSSize]) {
        var font = NSFont.monospacedSystemFont(ofSize: sizes.first ?? 12, weight: .regular)
        var measured: [NSSize] = []
        for size in sizes {
            font = .monospacedSystemFont(ofSize: size, weight: .regular)
            measured = snippets.map { measure($0, font: font) }
            if (measured.map(\.width).max() ?? 0) <= room { break }
        }
        return (font, measured)
    }

    /// The size a snippet needs in the code area, insets included.
    static func measure(_ s: String, font: NSFont) -> NSSize {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var w: CGFloat = 0
        let lines = s.components(separatedBy: "\n")
        for line in lines { w = max(w, (line as NSString).size(withAttributes: attrs).width) }
        let lineH = ceil(NSLayoutManager().defaultLineHeight(for: font))
        // The text container adds a line-fragment padding of 5 pt on each side.
        return NSSize(width: ceil(w) + 2 * inset.width + 10 + 2,
                      height: lineH * CGFloat(lines.count) + 2 * inset.height + 2)
    }

    /// The scroll view, fixed at `width` × `height` plus the bezel, and its text view.
    static func make(width: CGFloat, height: CGFloat, font: NSFont,
                     accessibilityLabel: String) -> (scroll: NSScrollView, text: NSTextView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = background
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = false
        tv.font = font
        tv.textColor = .labelColor
        tv.drawsBackground = true
        tv.backgroundColor = background
        tv.textContainerInset = inset
        // No wrapping: the line is as long as it is, and the view scrolls if it must.
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width, .height]
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude)
        tv.setAccessibilityLabel(accessibilityLabel)
        scroll.documentView = tv
        // The bezel takes a point on each side.
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: width + 4),
            scroll.heightAnchor.constraint(equalToConstant: height + 4),
        ])
        return (scroll, tv)
    }
}

/// Escape closes the sheet, as Done does.
final class SnippetSheetWindow: NSWindow {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// The shared sheet: `entries` in the pop-up, the chosen one's destination line and
/// snippet, Copy ("Copied" for 1.5 s) and Done; Escape closes it. The last choice is
/// saved under `lastKey` in the app's own defaults (not config.json): it is a view
/// preference, not a setting the app acts on.
class SnippetSheet: NSObject {
    struct Entry: Equatable {
        let key: String
        let title: String
        let destination: String
        let snippet: String
        /// Starts a new group: the pop-up draws a separator above it.
        var groupStart: Bool = false
    }
    /// A value shown above the examples, with its own Copy, such as the proxy address.
    struct Field: Equatable {
        let label: String
        let value: String
        let accessibilityLabel: String
    }
    let window: SnippetSheetWindow
    let entries: [Entry]
    /// The first section's values; empty for a sheet with only the examples.
    let fields: [Field]
    /// Each field's value text and Copy button, in `fields` order.
    private(set) var fieldValues: [NSTextField] = []
    private(set) var fieldCopyButtons: [NSButton] = []
    let lastKey: String
    private(set) var clientPopup: NSPopUpButton!
    private(set) var destinationLabel: NSTextField!
    private(set) var textView: NSTextView!
    private(set) var copyButton: NSButton!
    private(set) var doneButton: NSButton!
    /// The shown entry's key.
    private(set) var selectedKey: String
    private let pasteboard: NSPasteboard
    private let defaults: UserDefaults
    private var copiedReset: DispatchWorkItem?
    /// Called once the sheet has closed, so the owner can let go of it.
    var onClose: (() -> Void)?
    /// The code area's font, the largest of these sizes at which the longest snippet
    /// fits inside the parent window.
    private static let codeSizes: [CGFloat] = [12, 11.5, 11, 10.5, 10]
    private let maxWidth: CGFloat
    private static let padding: CGFloat = 20

    /// The saved choice when it names an entry, else `fallback`.
    static func savedKey(in defaults: UserDefaults, lastKey: String, entries: [String], fallback: String) -> String {
        defaults.string(forKey: lastKey).flatMap { entries.contains($0) ? $0 : nil } ?? fallback
    }

    /// `maxWidth` is the widest the sheet should be: the parent window's content
    /// width, so the sheet never hangs over the window's sides.
    init(label: String, entries: [Entry], fields: [Field] = [], lastKey: String, defaultKey: String,
         popupWidth: CGFloat, accessibilityLabel: String, pasteboard: NSPasteboard, defaults: UserDefaults,
         maxWidth: CGFloat) {
        self.entries = entries
        self.fields = fields
        self.lastKey = lastKey
        self.maxWidth = maxWidth
        self.pasteboard = pasteboard
        self.defaults = defaults
        selectedKey = Self.savedKey(in: defaults, lastKey: lastKey, entries: entries.map(\.key), fallback: defaultKey)
        window = SnippetSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.onCancel = { [weak self] in self?.close() }
        build(label: label, popupWidth: popupWidth, accessibilityLabel: accessibilityLabel)
        show(key: selectedKey)
    }

    private func build(label: String, popupWidth: CGFloat, accessibilityLabel: String) {
        clientPopup = NSPopUpButton()
        // Items carry their entry's key, so a separator between groups never shifts
        // which entry an index means.
        for e in entries {
            if e.groupStart, clientPopup.numberOfItems > 0 { clientPopup.menu?.addItem(.separator()) }
            clientPopup.addItem(withTitle: e.title)
            clientPopup.lastItem?.representedObject = e.key
        }
        clientPopup.target = self
        clientPopup.action = #selector(clientChanged)
        clientPopup.translatesAutoresizingMaskIntoConstraints = false
        clientPopup.widthAnchor.constraint(equalToConstant: popupWidth).isActive = true
        destinationLabel = NSTextField(labelWithString: "")
        destinationLabel.font = .systemFont(ofSize: 11)
        destinationLabel.textColor = .secondaryLabelColor
        destinationLabel.lineBreakMode = .byTruncatingMiddle
        destinationLabel.isSelectable = true
        destinationLabel.translatesAutoresizingMaskIntoConstraints = false
        let clientLabel = NSTextField(labelWithString: label)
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
        // Wide and tall enough for the longest snippet, measured once so switching
        // entries never resizes the sheet. The font steps down to fit inside the parent
        // window. A snippet too long even then widens the sheet, and past 760 pt the
        // code area scrolls sideways; nothing is cut off.
        let snippets = entries.map(\.snippet)
        let room = maxWidth - 2 * Self.padding - 4
        let (codeFont, measured) = SnippetCodeArea.font(fitting: snippets, room: room, sizes: Self.codeSizes)
        let codeW = min(max(measured.map(\.width).max() ?? 0, 440), 760).rounded(.up)
        let codeH = min(max(measured.map(\.height).max() ?? 0, 120), 320).rounded(.up)
        let (scroll, tv) = SnippetCodeArea.make(width: codeW, height: codeH, font: codeFont,
                                                accessibilityLabel: accessibilityLabel)
        textView = tv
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
        // Two sections when there are fields: the values, a separator, then the examples.
        // Both grids share the labels' width, so the colons line up.
        var sections: [NSView] = []
        if !fields.isEmpty {
            var rows: [[NSView]] = []
            for (i, f) in fields.enumerated() {
                let l = NSTextField(labelWithString: f.label)
                l.font = .systemFont(ofSize: 13)
                l.alignment = .right
                let v = NSTextField(labelWithString: f.value)
                v.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                v.isSelectable = true
                let b = NSButton(title: "Copy", target: self, action: #selector(copyField(_:)))
                b.bezelStyle = .rounded
                b.controlSize = .small
                b.font = .systemFont(ofSize: 11)
                b.tag = i
                b.setAccessibilityLabel(f.accessibilityLabel)
                fieldValues.append(v)
                fieldCopyButtons.append(b)
                let row = NSStackView(views: [v, b])
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 8
                rows.append([l, row])
            }
            let fieldGrid = NSGridView(views: rows)
            fieldGrid.translatesAutoresizingMaskIntoConstraints = false
            fieldGrid.columnSpacing = 8
            fieldGrid.rowSpacing = 8
            fieldGrid.column(at: 0).xPlacement = .trailing
            fieldGrid.column(at: 1).xPlacement = .leading
            for r in 0..<fieldGrid.numberOfRows { fieldGrid.row(at: r).yPlacement = .center }
            let labelWidth = ceil(([clientLabel] + rows.map { $0[0] }).map { $0.fittingSize.width }.max() ?? 0)
            fieldGrid.column(at: 0).width = labelWidth
            grid.column(at: 0).width = labelWidth
            let line = NSBox()
            line.boxType = .separator
            line.translatesAutoresizingMaskIntoConstraints = false
            sections = [fieldGrid, line]
            fieldSeparator = line
        }
        let body = NSStackView(views: sections + [grid, scroll, buttons])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 14
        body.setCustomSpacing(20, after: scroll)
        body.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        fieldSeparator?.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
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

    private(set) var fieldSeparator: NSBox?
    private var fieldCopiedReset: DispatchWorkItem?
    /// A field's Copy: its value as plain text, and "Copied" for 1.5 s.
    @objc private func copyField(_ sender: NSButton) {
        guard fields.indices.contains(sender.tag) else { return }
        pasteboard.clearContents()
        pasteboard.setString(fields[sender.tag].value, forType: .string)
        fieldCopiedReset?.cancel()
        for b in fieldCopyButtons { b.title = "Copy" }
        sender.title = "Copied"
        let reset = DispatchWorkItem { [weak sender] in sender?.title = "Copy" }
        fieldCopiedReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: reset)
    }

    /// Show an entry's snippet and remember the choice.
    func show(key: String) {
        guard let e = entries.first(where: { $0.key == key }) else { return }
        selectedKey = key
        if let item = clientPopup.itemArray.first(where: { ($0.representedObject as? String) == key }) {
            clientPopup.select(item)
        }
        destinationLabel.stringValue = e.destination
        destinationLabel.toolTip = e.destination
        textView.string = e.snippet
        textView.scroll(.zero)
        defaults.set(key, forKey: lastKey)
        resetCopyTitle()
    }

    @objc private func clientChanged() {
        guard let key = clientPopup.selectedItem?.representedObject as? String else { return }
        show(key: key)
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

/// Settings ▸ AI Assistants ▸ Show Config…: one entry per MCP client.
final class MCPConfigSheet: SnippetSheet {
    static let lastClientKey = "MCPConfigLastClient"
    static func savedClient(in defaults: UserDefaults) -> MCPClient {
        defaults.string(forKey: lastClientKey).flatMap(MCPClient.init(rawValue:)) ?? .defaultClient
    }
    var client: MCPClient { MCPClient(rawValue: selectedKey) ?? .defaultClient }

    init(helperPath: String, pasteboard: NSPasteboard, defaults: UserDefaults, maxWidth: CGFloat) {
        let entries = MCPClient.allCases.map {
            Entry(key: $0.rawValue, title: $0.title, destination: $0.destination,
                  snippet: MCPClientConfig.snippet(for: $0, helperPath: helperPath))
        }
        super.init(label: "Client:", entries: entries, lastKey: Self.lastClientKey,
                   defaultKey: MCPClient.defaultClient.rawValue, popupWidth: 200, accessibilityLabel: "Config",
                   pasteboard: pasteboard, defaults: defaults, maxWidth: maxWidth)
    }

    func show(_ c: MCPClient) { show(key: c.rawValue) }
}

/// Profiles ▸ Proxy ▸ Show Config…: one entry per tool, for the profile's port.
final class LocalProxyExamplesSheet: SnippetSheet {
    /// Apart from the MCP sheet's MCPConfigLastClient.
    static let lastClientKey = "LocalProxyLastClient"
    static func savedClient(in defaults: UserDefaults) -> LocalProxyClient {
        defaults.string(forKey: lastClientKey).flatMap(LocalProxyClient.init(saved:)) ?? .defaultClient
    }
    var client: LocalProxyClient { LocalProxyClient(rawValue: selectedKey) ?? .defaultClient }
    let port: Int

    init(port: Int, pasteboard: NSPasteboard, defaults: UserDefaults, maxWidth: CGFloat) {
        self.port = port
        // An earlier build saved "chrome" for the extension entry: carry the choice over.
        if let saved = defaults.string(forKey: Self.lastClientKey), let c = LocalProxyClient(saved: saved),
           c.rawValue != saved {
            defaults.set(c.rawValue, forKey: Self.lastClientKey)
        }
        let entries = LocalProxyClient.allCases.map {
            Entry(key: $0.rawValue, title: $0.title, destination: $0.destination,
                  snippet: LocalProxyClientConfig.snippet(for: $0, port: port), groupStart: $0.startsGroup)
        }
        let fields = [
            Field(label: "SOCKS5 proxy:", value: LocalProxyClientConfig.address(port: port),
                  accessibilityLabel: "Copy the SOCKS5 proxy address"),
        ]
        super.init(label: "Use with:", entries: entries, fields: fields, lastKey: Self.lastClientKey,
                   defaultKey: LocalProxyClient.defaultClient.rawValue, popupWidth: 280,
                   accessibilityLabel: "Example", pasteboard: pasteboard, defaults: defaults, maxWidth: maxWidth)
    }

    func show(_ c: LocalProxyClient) { show(key: c.rawValue) }
}
