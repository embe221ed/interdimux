import AppKit

enum Palette {
    private(set) static var revision: UInt64 = 0
    private static var backgroundValue = NSColor(srgbRed: 36/255, green: 37/255, blue: 35/255, alpha: 1)
    private static var foregroundValue = NSColor(srgbRed: 221/255, green: 213/255, blue: 197/255, alpha: 1)
    private static var accentValue = NSColor(srgbRed: 231/255, green: 138/255, blue: 78/255, alpha: 1)
    private static var secondaryValue = subdued(dark: 0.34, light: 0.18)
    private static var faintValue = subdued(dark: 0.42, light: 0.24)

    private static func subdued(dark: CGFloat, light: CGFloat) -> NSColor {
        let fraction = backgroundValue.brightnessComponent > foregroundValue.brightnessComponent ? light : dark
        return foregroundValue.blended(withFraction: fraction, of: backgroundValue) ?? foregroundValue
    }

    // Keep the color objects themselves stable: labels, icons and cached
    // attributed row titles must resolve the current palette when redrawn.
    static let accent = NSColor(name: nil) { _ in accentValue }
    static let text = NSColor(name: nil) { _ in foregroundValue }
    static let secondary = NSColor(name: nil) { _ in secondaryValue }
    static let faint = NSColor(name: nil) { _ in faintValue }
    static let background = NSColor(name: nil) { _ in backgroundValue }
    static let line = NSColor(name: nil) { _ in foregroundValue.withAlphaComponent(0.10) }
    static let border = NSColor(name: nil) { _ in foregroundValue.withAlphaComponent(0.14) }
    static let insetBackground = NSColor(name: nil) { _ in backgroundValue.blended(withFraction: 0.035, of: foregroundValue) ?? backgroundValue }

    @discardableResult
    static func apply(background: NSColor, foreground: NSColor, accent: NSColor) -> Bool {
        guard let background = background.usingColorSpace(.sRGB),
              let foreground = foreground.usingColorSpace(.sRGB),
              let accent = accent.usingColorSpace(.sRGB) else { return false }
        guard background != backgroundValue || foreground != foregroundValue || accent != accentValue else { return false }
        revision &+= 1
        backgroundValue = background
        foregroundValue = foreground
        accentValue = accent
        secondaryValue = subdued(dark: 0.34, light: 0.18)
        faintValue = subdued(dark: 0.42, light: 0.24)
        return true
    }

    static func invalidate(view: NSView) {
        view.needsDisplay = true
        for child in view.subviews { invalidate(view: child) }
    }
}

func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = Palette.text) -> NSTextField {
    let view = NSTextField(labelWithString: text)
    view.font = .systemFont(ofSize: size, weight: weight)
    view.textColor = color
    view.lineBreakMode = .byTruncatingTail
    view.maximumNumberOfLines = 1
    view.translatesAutoresizingMaskIntoConstraints = false
    return view
}

func icon(_ symbol: String, size: CGFloat, color: NSColor) -> NSImageView {
    let view = NSImageView()
    view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    view.contentTintColor = color
    view.translatesAutoresizingMaskIntoConstraints = false
    return view
}

extension NSEvent {
    var pickerModifiers: ModifierFlags {
        var flags = modifierFlags.intersection([.command, .option, .control, .shift, .function])
        // AppKit sets .function on physical arrow keys, even with Fn released.
        if (123...126).contains(keyCode) { flags.remove(.function) }
        return flags
    }
}

final class PickerPanel: NSPanel {
    var onCommand: ((String) -> Bool)?
    var onShortcut: ((NSEvent) -> Bool)?
    /// Set while a switch is pending after Enter (M-795). The panel stays key,
    /// so keys typed before the reply land here and are dropped, without a
    /// beep and without editing the search, instead of reaching the pane the
    /// switch is leaving.
    var holdsKeys = false
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
        if holdsKeys && (event.type == .keyDown || event.type == .keyUp) { return }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if holdsKeys { return true }
        if onShortcut?(event) == true { return true }
        if event.pickerModifiers == .command,
           let key = event.charactersIgnoringModifiers?.lowercased(), onCommand?(key) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class PickerTable: NSTableView {
    var onNavigate: ((Int) -> Void)?
    var onAccept: (() -> Void)?
    var onCancel: (() -> Void)?
    var onType: ((NSEvent) -> Void)?
    var onRowPress: ((Int) -> Void)?
    var onRowMenu: ((Int, NSEvent) -> Void)?
    var onBranch: ((Bool) -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }
    override func rightMouseDown(with event: NSEvent) {
        let index = row(at: convert(event.locationInWindow, from: nil))
        if index >= 0 { onRowMenu?(index, event) }
    }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
        else {
            let index = row(at: convert(event.locationInWindow, from: nil))
            if index >= 0 { onRowPress?(index) }
            super.mouseDown(with: event)
        }
    }
    override func keyDown(with event: NSEvent) {
        if (123...124).contains(event.keyCode), event.pickerModifiers.isEmpty, let onBranch {
            onBranch(event.keyCode == 124)
            return
        }
        switch event.keyCode {
        case 125: onNavigate?(1)
        case 126: onNavigate?(-1)
        case 36, 76: onAccept?()
        case 53: onCancel?()
        case 48: super.keyDown(with: event)
        default: onType?(event)
        }
    }
}

/// Tells a table its row count changed (M-807). `noteNumberOfRowsChanged()`
/// keeps the visible row views (reloadData tears them down), but on its own
/// AppKit inserts rows at alpha 0 and fades them in, and fades removed rows
/// out, over about 0.2 s. Inside a zero-duration group, inserted rows are
/// opaque in the frame that adds them and removed rows go at once. `fade`
/// keeps AppKit's fade, for an A/B check on the same build.
enum PickerTableUpdate {
    static func noteRowCountChange(_ table: NSTableView, fade: Bool) {
        guard !fade else {
            table.noteNumberOfRowsChanged()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            table.noteNumberOfRowsChanged()
        }
    }
}

final class PickerRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 10, dy: 1.5)
        let selection = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        Palette.accent.withAlphaComponent(0.15).setFill()
        selection.fill()
        Palette.accent.withAlphaComponent(0.38).setStroke()
        selection.lineWidth = 0.8
        selection.stroke()
    }
}

private enum ShortcutKeycap {
    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10, weight: .medium),
        .foregroundColor: Palette.secondary
    ]

    static func draw(_ shortcut: String, in rect: NSRect, enabled: Bool = true) {
        Palette.text.withAlphaComponent(0.075).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        var attrs = attributes
        if !enabled { attrs[.foregroundColor] = Palette.secondary.withAlphaComponent(0.4) }
        let text = shortcut as NSString
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: floor(rect.midX - size.width / 2), y: floor(rect.midY - size.height / 2)),
                  withAttributes: attrs)
    }
}

final class PickerCell: NSTableCellView, NSViewToolTipOwner {
    private static let images: [String: NSImage] = {
        var images: [String: NSImage] = [:]
        for name in ["terminal", "macwindow", "square.stack.3d.up", "network", "folder", "plus.circle"] {
            images[name] = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        }
        return images
    }()
    let symbol = NSImageView()
    private static let titleFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)
    private static let sessionFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    private static let pathFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let hostFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let truncatedTitleStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private static let indent: CGFloat = 22
    private static let rootCenter: CGFloat = 34
    // Keep native font and string attributes without allocating a text
    // field, layer and layout hierarchy for every label in every result.
    private static func textCell(size: CGFloat, color: NSColor) -> NSTextFieldCell {
        let cell = NSTextFieldCell(textCell: "")
        cell.font = .systemFont(ofSize: size)
        cell.textColor = color
        cell.isBordered = false
        cell.drawsBackground = false
        cell.isEditable = false
        cell.isSelectable = false
        cell.wraps = false
        cell.usesSingleLineMode = true
        cell.lineBreakMode = .byTruncatingTail
        return cell
    }
    let primary = PickerCell.textCell(size: 13.5, color: Palette.text)
    let path = PickerCell.textCell(size: 11, color: Palette.faint)
    let kind = PickerCell.textCell(size: 10.5, color: Palette.faint)
    private var titleLine: CTLine?
    private var pathLine: CTLine?
    private var linePalette = Palette.revision
    private(set) var isCurrent = false
    private(set) var rowShortcut: String?
    private(set) var textFrames = PickerGeometry.rowFrames(width: 0, depth: 0)
    private var remoteRoot = false
    private var configuredItem: PickerItem?
    private var toolTipRect = NSRect.zero
    private var toolTipTag: NSView.ToolTipTag?
    private var tree = PickerTreePosition(depth: 0, ancestorContinuations: [], hasNextSibling: false, hasChildren: false)
    private var separatesGroup = false
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        symbol.translatesAutoresizingMaskIntoConstraints = true
        addSubview(symbol)
        symbol.contentTintColor = Palette.secondary
        path.font = Self.pathFont
        path.alignment = .right
        path.lineBreakMode = .byTruncatingHead
        kind.font = .systemFont(ofSize: 11, weight: .medium)
        kind.alignment = .center
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Rows have a fixed height and bounded columns. Frame layout avoids
    // re-solving hundreds of intrinsic text-size constraints on each query.
    override func layout() {
        super.layout()
        let frames = PickerGeometry.rowFrames(width: bounds.width, depth: tree.depth,
                                              project: configuredItem?.kind == "directory",
                                              badge: !kind.stringValue.isEmpty, remoteRoot: remoteRoot)
        if textFrames.title.width != frames.title.width { titleLine = nil }
        if textFrames.path.width != frames.path.width { pathLine = nil }
        textFrames = frames
        symbol.frame = frames.symbol
        if toolTipRect != bounds {
            if let toolTipTag { removeToolTip(toolTipTag) }
            toolTipRect = bounds
            toolTipTag = bounds.isEmpty ? nil : addToolTip(bounds, owner: self, userData: nil)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if separatesGroup, configuredItem?.kind == "session" {
            Palette.text.withAlphaComponent(0.045).setFill()
            NSRect(x: 24, y: 0, width: max(0, bounds.width - 48), height: 1).fill()
        }
        if tree.hasChildren || tree.depth > 0 { drawBranches() }
        if linePalette != Palette.revision {
            linePalette = Palette.revision
            titleLine = nil
            pathLine = nil
        }
        Self.drawLine(primary, in: textFrames.title, cached: &titleLine)
        if !path.stringValue.isEmpty { Self.drawLine(path, in: textFrames.path, cached: &pathLine) }
        if !kind.stringValue.isEmpty {
            let frame = textFrames.kind
            let waiting = configuredItem?.attention == true
            let tint = waiting ? Palette.accent : Palette.secondary
            tint.withAlphaComponent(waiting ? 0.24 : 0.10).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 7, yRadius: 7).fill()
            kind.draw(withFrame: frame.insetBy(dx: 1, dy: 3), in: self)
        }
    }

    // Rows often repaint without changing (scrolling, selection, reopening).
    // Shape each line once and let Core Text truncate at a cluster boundary.
    // Keep the end of paths and the start of titles, as in the native fields.
    private static func drawLine(_ field: NSTextFieldCell, in frame: NSRect, cached: inout CTLine?) {
        guard frame.width > 4, let context = NSGraphicsContext.current?.cgContext else { return }
        let trailing = field.alignment == .right
        if cached == nil {
            let full = CTLineCreateWithAttributedString(field.attributedStringValue)
            let available = frame.width - 4
            if CTLineGetTypographicBounds(full, nil, nil, nil) <= available {
                cached = full
            } else {
                let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes:
                    [.font: field.font ?? titleFont, .foregroundColor: field.textColor ?? Palette.secondary]))
                cached = CTLineCreateTruncatedLine(full, available, trailing ? .start : .end, ellipsis)
            }
        }
        guard let line = cached else { return }
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        let oldMatrix = context.textMatrix
        context.saveGState()
        context.clip(to: frame)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: trailing ? frame.maxX - 2 - width : frame.minX + 2,
                                       y: round(frame.midY + (ascent - descent) / 2))
        CTLineDraw(line, context)
        context.textMatrix = oldMatrix
        context.restoreGState()
    }

    // Keep number shortcuts in help and VoiceOver, off the visual search path.
    fileprivate func setRowShortcut(_ value: String?) {
        let shortcut = configuredItem?.contextOnly == false ? value : nil
        guard shortcut != rowShortcut else { return }
        rowShortcut = shortcut
    }

    private func drawBranches() {
        let lines = NSBezierPath()
        lines.lineWidth = 1
        let middle = bounds.midY
        func vertical(_ column: Int, _ from: CGFloat, _ to: CGFloat) {
            let x = Self.rootCenter + CGFloat(column) * Self.indent + 0.5
            lines.move(to: NSPoint(x: x, y: from))
            lines.line(to: NSPoint(x: x, y: to))
        }
        for column in tree.ancestorContinuations { vertical(column, 0, bounds.height) }
        if tree.depth > 0 {
            vertical(tree.depth - 1, 0, tree.hasNextSibling ? bounds.height : middle)
            let x = Self.rootCenter + CGFloat(tree.depth - 1) * Self.indent + 0.5
            lines.move(to: NSPoint(x: x, y: middle))
            lines.line(to: NSPoint(x: x + Self.indent - 11, y: middle))
        }
        if tree.hasChildren { vertical(tree.depth, middle + 11, bounds.height) }
        Palette.secondary.withAlphaComponent(0.28).setStroke()
        lines.stroke()
    }

    @discardableResult
    func configure(_ item: PickerItem, tree: PickerTreePosition, separatesGroup: Bool) -> Bool {
        // Most incremental queries retain many visible rows. Keep their
        // attributed strings and accessibility values until metadata or tree
        // position actually changes; resizing still invokes normal layout.
        let previous = configuredItem
        guard previous != item || self.tree != tree || self.separatesGroup != separatesGroup else { return false }
        let hostRoot = item.host != nil && tree.depth == 0
        if previous == nil || tree.depth != self.tree.depth || remoteRoot != hostRoot
            || (previous?.kind == "directory") != (item.kind == "directory") {
            needsLayout = true
        }
        titleLine = nil
        pathLine = nil
        configuredItem = item
        if item.contextOnly { setRowShortcut(nil) }
        self.tree = tree
        self.separatesGroup = separatesGroup
        if previous?.kind != item.kind || remoteRoot != hostRoot {
            remoteRoot = hostRoot
            path.font = hostRoot ? Self.hostFont : Self.pathFont
            path.textColor = hostRoot ? Palette.secondary : Palette.faint
            primary.font = item.kind == "session" ? Self.sessionFont : Self.titleFont
            symbol.image = Self.images[hostRoot ? "network" : item.symbol]
        }
        if previous?.contextOnly != item.contextOnly {
            primary.textColor = item.contextOnly ? Palette.secondary : Palette.text
            alphaValue = item.contextOnly ? 0.90 : 1
        }
        if previous?.kind != item.kind || previous?.contextOnly != item.contextOnly {
            symbol.contentTintColor = item.kind == "session" && !item.contextOnly ? Palette.accent : Palette.secondary
        }
        let identity = item.rowTitle
        let detail = item.host != nil ? remoteDetail(item, identity: identity)
            : item.combined ? item.detail : identity != item.title ? item.title : ""
        if !detail.isEmpty && detail != identity {
            let identityFont = item.kind == "session" ? Self.sessionFont : Self.titleFont
            let title = NSMutableAttributedString(string: identity, attributes: [.font: identityFont, .paragraphStyle: Self.truncatedTitleStyle, .foregroundColor: item.contextOnly ? Palette.secondary : Palette.text])
            title.append(NSAttributedString(string: "  ·  " + detail, attributes: [.font: Self.titleFont, .paragraphStyle: Self.truncatedTitleStyle, .foregroundColor: Palette.secondary]))
            primary.attributedStringValue = title
        } else { primary.stringValue = identity }
        // The leading column already displays the project name. Reserve the
        // path column's visible suffix for the parent that distinguishes it.
        if hostRoot {
            path.stringValue = item.subtitle.isEmpty ? item.host ?? "" : item.subtitle
        } else if item.kind == "directory", let slash = item.path.lastIndex(of: "/"),
           item.path[item.path.index(after: slash)...] == identity {
            path.stringValue = slash == item.path.startIndex ? "/" : String(item.path[..<slash])
        } else {
            path.stringValue = item.path
        }
        // A session, its tab and its pane may all be current. Mark only
        // the deepest visible one, and keep warnings ahead of location.
        let caption: String
        if item.stale { caption = "Cached" }
        else if item.attention { caption = item.agentState == "approve" ? "Approval" : "Input" }
        else if item.current && !tree.hasChildren { caption = item.kind == "directory" ? "Open" : "Current" }
        else { caption = "" }
        if kind.stringValue != caption {
            if kind.stringValue.isEmpty != caption.isEmpty { needsLayout = true }
            kind.stringValue = caption
            kind.textColor = item.attention ? Palette.text : Palette.secondary
        }
        isCurrent = item.current
        needsDisplay = true
        return true
    }

    private func remoteDetail(_ item: PickerItem, identity: String) -> String {
        let detail = item.kind == "pane" && identity != item.title ? item.title : item.detail
        return detail == identity ? "" : detail
    }

    // Native hover and accessibility callbacks can read the current reused
    // cell directly instead of building two descriptions on every keystroke.
    override func accessibilityHelp() -> String? {
        guard let rowShortcut else { return super.accessibilityHelp() }
        return "Press \(rowShortcut.hasPrefix("⌥") ? "Option" : "Control") \(rowShortcut.suffix(1)) to choose this result."
    }

    override func accessibilityLabel() -> String? {
        guard let item = configuredItem else { return super.accessibilityLabel() }
        let identity = item.rowTitle
        let host = item.hostLabel
        let subtitle = host == nil ? item.subtitle : ""
        let titleDetail = identity != item.title ? item.title : host != nil && !item.combined ? remoteDetail(item, identity: identity) : ""
        return "\(identity)\(titleDetail.isEmpty ? "" : ", " + titleDetail), \(item.kindLabel)\(item.combined ? ", single pane: " + item.detail : "")\(host.map { ", host " + $0 } ?? ""), level \(tree.depth + 1), \(subtitle), \(item.path)\(item.current ? ", current" : "")\(item.contextOnly ? ", parent context" : "")\(item.attention ? ", needs " + (item.agentState == "approve" ? "approval" : "input") : "")"
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let item = configuredItem else { return "" }
        let identity = item.rowTitle
        let context = item.hostLabel ?? item.subtitle
        var seen = Set<String>()
        return [identity, item.title, item.kindLabel, context, item.detail, item.path, item.agentState ?? "", rowShortcut ?? ""]
            .filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: "\n")
    }
}

// Keep the host selector in the query, so keyboard and pointer filters compose
// identically. Match HostFilter::parse, including literal Windows drive paths.
enum PickerHostFilter: Equatable {
    case all, local, remote, named(String)

    static func split(_ query: String) -> (filter: Self, text: String) {
        let start = query.drop(while: \.isWhitespace)
        let rest = start.dropFirst(2)
        guard !rest.hasPrefix("/"), !rest.hasPrefix("\\") else { return (.all, query) }
        func tail(_ text: Substring) -> String { String(text.drop(while: \.isWhitespace)) }
        switch start.prefix(2) {
        case "l:": return (.local, tail(rest))
        case "r:": return (.remote, tail(rest))
        case "h:":
            let label: Substring
            let text: Substring
            if let quote = rest.first, quote == "\"" || quote == "'" {
                label = rest.dropFirst().prefix(while: { $0 != quote })
                text = rest[label.endIndex...].dropFirst()
            } else {
                label = rest.prefix(while: { !$0.isWhitespace })
                text = rest[label.endIndex...]
            }
            return (label.isEmpty ? .remote : .named(String(label)), tail(text))
        default: return (.all, query)
        }
    }

    var prefix: String? {
        switch self {
        case .all: return ""
        case .local: return "l: "
        case .remote: return "r: "
        case .named(let label):
            guard let first = label.first else { return nil }
            if !label.contains(where: \.isWhitespace), !"\"'/\\".contains(first) { return "h:\(label) " }
            for quote in ["\"", "'"] where !label.contains(quote) { return "h:" + quote + label + quote + " " }
            return nil
        }
    }

    var title: String {
        switch self {
        case .all: return "All hosts"
        case .local: return "This Mac"
        case .remote: return "Remote"
        case .named(let label): return label
        }
    }

    var symbol: String {
        switch self {
        case .all: return "globe"
        case .local: return "desktopcomputer"
        case .remote: return "network"
        case .named: return "server.rack"
        }
    }
}

final class ScopeButton: NSButton {
    var chosen = false {
        didSet {
            guard chosen != oldValue else { return }
            state = chosen ? .on : .off
            glyph?.contentTintColor = chosen ? Palette.accent : Palette.secondary
            needsDisplay = true
        }
    }
    var shortcut: String?
    var hostFilter = false
    var waiting = 0 {
        didSet {
            guard oldValue != waiting else { return }
            setAccessibilityLabel("Attention, \(waiting) waiting, Command 5")
            needsDisplay = true
        }
    }
    var inSidebar = false {
        didSet {
            guard inSidebar != oldValue else { return }
            glyph?.isHidden = !inSidebar
            needsDisplay = true
        }
    }
    private var glyph: NSImageView?
    private var tracking: NSTrackingArea?
    private var hovered = false
    private static let style: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    func setSymbol(_ symbol: String) {
        let image = icon(symbol, size: 14, color: Palette.secondary)
        image.translatesAutoresizingMaskIntoConstraints = true
        image.isHidden = !inSidebar
        addSubview(image)
        glyph = image
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func layout() {
        super.layout()
        glyph?.frame = NSRect(x: 10, y: bounds.midY - 9, width: 18, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted || chosen && !hostFilter || hovered && isEnabled {
            let tint = chosen && !hostFilter ? Palette.accent : Palette.text
            tint.withAlphaComponent(isHighlighted ? 0.20 : chosen ? 0.14 : 0.065).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: inSidebar ? 13 : 12, weight: chosen ? .semibold : .regular),
            .paragraphStyle: Self.style,
            .foregroundColor: (chosen || shortcut != nil || inSidebar ? Palette.text : Palette.secondary)
                .withAlphaComponent(isEnabled ? 1 : 0.4)
        ]
        let caption = (inSidebar && title == "All" ? "All results" : title) as NSString
        let size = caption.size(withAttributes: attrs)
        let midY = bounds.midY
        let shortcutWidth: CGFloat = shortcut != nil ? 32 : waiting > 0 ? 26 : 0
        let left = inSidebar ? 36 : max(3, floor((bounds.width - size.width - shortcutWidth) / 2))
        let frame = NSRect(x: left, y: floor(midY - size.height / 2),
                           width: max(0, bounds.width - left - (hostFilter && chosen ? 30 : inSidebar ? 10 : 3)), height: ceil(size.height))
        caption.draw(in: frame, withAttributes: attrs)
        if hostFilter && chosen {
            let check = NSBezierPath()
            let x = bounds.maxX - 18
            let sign: CGFloat = isFlipped ? -1 : 1
            check.move(to: NSPoint(x: x - 4, y: midY))
            check.line(to: NSPoint(x: x - 1, y: midY - 3 * sign))
            check.line(to: NSPoint(x: x + 5, y: midY + 4 * sign))
            check.lineWidth = 1.7
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            Palette.accent.setStroke()
            check.stroke()
        } else if waiting > 0 {
            let number = (waiting > 99 ? "99+" : String(waiting)) as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: Palette.text
            ]
            let size = number.size(withAttributes: attributes)
            let width = max(18, ceil(size.width) + 8)
            let rect = NSRect(x: bounds.width - width - (inSidebar ? 10 : 5), y: midY - 9, width: width, height: 18)
            Palette.accent.withAlphaComponent(0.23).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()
            number.draw(at: NSPoint(x: floor(rect.midX - size.width / 2), y: floor(midY - size.height / 2)),
                        withAttributes: attributes)
        } else if let shortcut {
            let key = NSRect(x: left + ceil(size.width) + 6, y: midY - 8, width: 26, height: 16)
            ShortcutKeycap.draw(shortcut, in: key, enabled: isEnabled)
        }
    }
}

private final class PickerSidebar: NSView {
    override var isFlipped: Bool { true }
}

final class PickerView: NSView {
    let search = NSTextField()
    let table = PickerTable()
    let scroll = NSScrollView()
    var onVisibleRowsChanged: (() -> Void)?
    var rowShortcuts: [Int: Int] = [:] {
        didSet {
            for row in oldValue.keys where rowShortcuts[row] == nil { refreshShortcut(at: row) }
            for (row, digit) in rowShortcuts where oldValue[row] != digit { refreshShortcut(at: row) }
        }
    }
    var shortcutModifier: NSEvent.ModifierFlags = .control {
        didSet {
            guard oldValue != shortcutModifier else { return }
            for row in rowShortcuts.keys { refreshShortcut(at: row) }
        }
    }
    let count = label("", size: 11.5, color: Palette.secondary)
    let status = label("Connecting to Rex…", size: 12, color: Palette.secondary)
    let emptyTitle = label("Opening workspace…", size: 17, weight: .medium)
    let emptyDetail = label("Fetching sessions and projects…", size: 12, color: Palette.secondary)
    let empty = NSStackView()
    var scopes: [ScopeButton] = []
    let clear = NSButton()
    let actions = ScopeButton(title: "Actions", target: nil, action: nil)
    let dashboardButton = NSButton()
    private let glass = icon("magnifyingglass", size: 19, color: Palette.accent)
    private var dashboardRoute: String?
    private var selectionKind: String?
    private var swapping = false
    private let shortcuts = label("", size: 11.5, color: Palette.secondary)
    let previewButton = ScopeButton(title: "Preview", target: nil, action: nil)
    let searchField = NSPopUpButton(frame: .zero, pullsDown: false)
    let directoryUp = NSButton()
    let directoryHome = ScopeButton(title: "Recents", target: nil, action: nil)
    let directoryDeep = ScopeButton(title: "Deep search", target: nil, action: nil)
    private let directoryPath = label("Recent projects", size: 10.5, color: Palette.secondary)
    private let directoryBar = NSView()
    private let resultsArea = NSView()
    private let listArea = NSView()
    private let preview = PickerPreviewView(frame: .zero)
    private var separatorViews: [NSView] = []
    let refresh = NSButton()
    var onHostSelected: ((PickerHostFilter) -> Void)?
    private let workspace = NSView()
    private let navigation = NSScrollView()
    private let sidebar = PickerSidebar()
    private let divider = NSView()
    private let browseLabel = label("Browse", size: 11.5, weight: .semibold, color: Palette.faint)
    private let hostsLabel = label("Hosts", size: 11.5, weight: .semibold, color: Palette.faint)
    private let compactHosts = NSPopUpButton(frame: .zero, pullsDown: false)
    private var hosts: [String]?
    private var displayedFilter: PickerHostFilter?
    private var navigationSize: NSSize?
    private var filters: [PickerHostFilter] = []
    private(set) var hostButtons: [ScopeButton] = []
    private(set) var previewVisible = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 20
        layer?.masksToBounds = true
        layer?.borderColor = Palette.border.cgColor
        layer?.borderWidth = 1
        // A solid themed surface avoids a full-window backdrop dependency.
        layer?.backgroundColor = Palette.background.cgColor

        for view in [glass, search, clear, searchField, count, refresh, workspace, status] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
        refresh.isBordered = false
        refresh.contentTintColor = Palette.secondary
        refresh.toolTip = "Refresh (⌘R)"
        refresh.setAccessibilityLabel("Refresh, Command R")
        workspace.addSubview(directoryBar)
        workspace.addSubview(resultsArea)
        search.font = .systemFont(ofSize: 20, weight: .regular)
        search.textColor = Palette.text
        search.drawsBackground = false
        search.isBordered = false
        search.focusRingType = .none
        search.cell?.isScrollable = true
        search.cell?.wraps = false
        clear.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear search")
        clear.isBordered = false
        clear.contentTintColor = Palette.faint
        clear.isHidden = true
        searchField.controlSize = .small
        searchField.font = .systemFont(ofSize: 12)
        searchField.bezelStyle = .rounded
        searchField.isBordered = false
        searchField.setAccessibilityLabel("Search field")
        searchField.toolTip = "Choose which fields to search"
        for (title, field) in [("All fields", "all"), ("Names", "name"), ("Paths", "path"), ("Commands", "command")] {
            searchField.addItem(withTitle: title)
            searchField.lastItem?.representedObject = field
        }
        setupNavigation()
        let separator = NSView(), footerLine = NSView()
        separatorViews = [separator, footerLine]
        for line in [separator, footerLine] {
            line.translatesAutoresizingMaskIntoConstraints = false
            line.wantsLayer = true
            line.layer?.backgroundColor = Palette.line.cgColor
            addSubview(line)
            line.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
            line.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
            line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        addSubview(shortcuts)
        for button in [actions, previewButton, dashboardButton] {
            button.isBordered = false
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
        }
        actions.shortcut = "⌘K"
        previewButton.shortcut = "⌘P"
        dashboardButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        dashboardButton.contentTintColor = Palette.text
        actions.setAccessibilityLabel("Actions, Command K")
        dashboardButton.isHidden = true
        dashboardButton.setAccessibilityLabel("Back to dashboard")
        dashboardButton.toolTip = "Return to dashboard (Escape)"
        previewButton.setAccessibilityLabel("Toggle preview, Command P")
        previewButton.toolTip = "Show or hide the inline preview (⌘P)"
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("candidate")))
        table.headerView = nil
        table.rowHeight = 38
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.focusRingType = .none
        table.setAccessibilityLabel("Sessions, tabs, panes and projects")
        table.setAccessibilityHelp("Use Up and Down for results, Control-Tab for tabs, Left for a parent and Right for a child. Press Return to switch.")
        table.onFocusChange = { [weak self] in self?.updateShortcutHints(resultsFocused: $0) }
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(visibleRowsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        // The split is sized manually. Keep the empty message inside the
        // list so its constraints never use the scroll view's initial frame.
        resultsArea.addSubview(listArea)
        listArea.addSubview(scroll)
        empty.translatesAutoresizingMaskIntoConstraints = false
        listArea.addSubview(empty)
        resultsArea.addSubview(preview)
        preview.isHidden = true
        preview.onCancel = { [weak self] in self?.table.onCancel?() }

        directoryBar.isHidden = true
        updateSearchContext()
        directoryUp.isEnabled = false
        directoryUp.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Parent directory")
        directoryUp.contentTintColor = Palette.secondary
        directoryUp.toolTip = "Parent directory (⌘←)"
        directoryHome.setAccessibilityLabel("Recent projects")
        directoryDeep.setAccessibilityLabel("Search subdirectories, Control F")
        directoryDeep.toolTip = "Search subdirectories (⌃F)"
        directoryPath.toolTip = "Recent projects and configured project roots"
        directoryPath.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        directoryPath.lineBreakMode = .byTruncatingHead
        directoryPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [directoryUp, directoryHome, directoryPath, directoryDeep] {
            view.translatesAutoresizingMaskIntoConstraints = false
            directoryBar.addSubview(view)
        }
        for button in [directoryUp, directoryHome, directoryDeep] { button.isBordered = false }
        NSLayoutConstraint.activate([
            directoryUp.leadingAnchor.constraint(equalTo: directoryBar.leadingAnchor, constant: 22),
            directoryUp.centerYAnchor.constraint(equalTo: directoryBar.centerYAnchor),
            directoryUp.widthAnchor.constraint(equalToConstant: 26), directoryUp.heightAnchor.constraint(equalToConstant: 26),
            directoryHome.leadingAnchor.constraint(equalTo: directoryUp.trailingAnchor, constant: 4),
            directoryHome.centerYAnchor.constraint(equalTo: directoryBar.centerYAnchor),
            directoryHome.widthAnchor.constraint(equalToConstant: 66), directoryHome.heightAnchor.constraint(equalToConstant: 26),
            directoryPath.leadingAnchor.constraint(equalTo: directoryHome.trailingAnchor, constant: 12),
            directoryPath.centerYAnchor.constraint(equalTo: directoryBar.centerYAnchor),
            directoryPath.trailingAnchor.constraint(lessThanOrEqualTo: directoryDeep.leadingAnchor, constant: -12),
            directoryDeep.trailingAnchor.constraint(equalTo: directoryBar.trailingAnchor, constant: -18),
            directoryDeep.centerYAnchor.constraint(equalTo: directoryBar.centerYAnchor),
            directoryDeep.widthAnchor.constraint(equalToConstant: 92), directoryDeep.heightAnchor.constraint(equalToConstant: 26)
        ])
        empty.orientation = .vertical
        empty.spacing = 10
        empty.addArrangedSubview(icon("sparkle.magnifyingglass", size: 26, color: Palette.faint))
        empty.addArrangedSubview(emptyTitle)
        empty.addArrangedSubview(emptyDetail)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 25), glass.topAnchor.constraint(equalTo: topAnchor, constant: 22), glass.widthAnchor.constraint(equalToConstant: 21), glass.heightAnchor.constraint(equalToConstant: 24),
            dashboardButton.centerXAnchor.constraint(equalTo: glass.centerXAnchor), dashboardButton.centerYAnchor.constraint(equalTo: glass.centerYAnchor), dashboardButton.widthAnchor.constraint(equalToConstant: 30), dashboardButton.heightAnchor.constraint(equalToConstant: 30),
            search.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 12), search.trailingAnchor.constraint(equalTo: clear.leadingAnchor, constant: -6), search.centerYAnchor.constraint(equalTo: glass.centerYAnchor), search.heightAnchor.constraint(equalToConstant: 32),
            clear.trailingAnchor.constraint(equalTo: count.leadingAnchor, constant: -8), clear.centerYAnchor.constraint(equalTo: glass.centerYAnchor), clear.widthAnchor.constraint(equalToConstant: 22), clear.heightAnchor.constraint(equalToConstant: 24),
            count.trailingAnchor.constraint(equalTo: searchField.leadingAnchor, constant: -12),
            count.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            refresh.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), refresh.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            refresh.widthAnchor.constraint(equalToConstant: 30), refresh.heightAnchor.constraint(equalToConstant: 30),
            searchField.trailingAnchor.constraint(equalTo: refresh.leadingAnchor, constant: -8), searchField.centerYAnchor.constraint(equalTo: glass.centerYAnchor), searchField.widthAnchor.constraint(equalToConstant: 100), searchField.heightAnchor.constraint(equalToConstant: 26),
            separator.topAnchor.constraint(equalTo: topAnchor, constant: 67),
            workspace.topAnchor.constraint(equalTo: separator.bottomAnchor), workspace.leadingAnchor.constraint(equalTo: leadingAnchor),
            workspace.trailingAnchor.constraint(equalTo: trailingAnchor), workspace.bottomAnchor.constraint(equalTo: footerLine.topAnchor),
            footerLine.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -46),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 25), status.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor), status.trailingAnchor.constraint(lessThanOrEqualTo: shortcuts.leadingAnchor, constant: -15),
            shortcuts.trailingAnchor.constraint(equalTo: previewButton.leadingAnchor, constant: -12), shortcuts.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -23),
            previewButton.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -6), previewButton.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor), previewButton.widthAnchor.constraint(equalToConstant: 92), previewButton.heightAnchor.constraint(equalToConstant: 28),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -17), actions.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor), actions.widthAnchor.constraint(equalToConstant: 90), actions.heightAnchor.constraint(equalToConstant: 28),
            empty.centerXAnchor.constraint(equalTo: listArea.centerXAnchor), empty.centerYAnchor.constraint(equalTo: listArea.centerYAnchor), empty.widthAnchor.constraint(lessThanOrEqualTo: listArea.widthAnchor, constant: -64)
        ])
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        emptyDetail.maximumNumberOfLines = 3
        emptyDetail.lineBreakMode = .byWordWrapping
        emptyDetail.alignment = .center
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupNavigation() {
        navigation.drawsBackground = true
        navigation.backgroundColor = Palette.insetBackground
        navigation.hasVerticalScroller = true
        navigation.scrollerStyle = .overlay
        navigation.automaticallyAdjustsContentInsets = false
        navigation.documentView = sidebar
        workspace.addSubview(navigation)
        divider.wantsLayer = true
        divider.layer?.backgroundColor = Palette.line.cgColor
        workspace.addSubview(divider)
        for label in [browseLabel, hostsLabel] {
            label.translatesAutoresizingMaskIntoConstraints = true
            sidebar.addSubview(label)
        }
        let symbols = ["square.grid.2x2", "square.stack.3d.up", "macwindow", "terminal", "bell", "folder"]
        for (index, title) in ["All", "Sessions", "Tabs", "Panes", "Attention", "Projects"].enumerated() {
            let button = ScopeButton(title: title, target: nil, action: nil)
            button.isBordered = false
            button.setSymbol(symbols[index])
            button.tag = index
            button.chosen = index == 0
            button.setAccessibilityLabel("\(title), Command \(index + 1)")
            button.toolTip = "\(title) (⌘\(index + 1))"
            sidebar.addSubview(button)
            scopes.append(button)
        }
        scopes[2].toolTip = "Tabs (⌘3) · Move between matching tabs with Control-Tab"
        compactHosts.controlSize = .small
        compactHosts.isBordered = false
        compactHosts.font = .systemFont(ofSize: 12)
        compactHosts.setAccessibilityLabel("Filter by host")
        compactHosts.target = self
        compactHosts.action = #selector(selectHost(_:))
        sidebar.addSubview(compactHosts)
        updateHosts([])
    }

    /// Build controls only when the catalog changes, never on every keystroke.
    func updateHosts(_ names: [String]) {
        guard hosts != names else { return }
        hosts = names
        for button in hostButtons { button.removeFromSuperview() }
        hostButtons.removeAll()
        compactHosts.removeAllItems()
        filters = [.all, .local, .remote] + names.map(PickerHostFilter.named).filter { $0.prefix != nil }
        for (index, filter) in filters.enumerated() {
            let button = ScopeButton(title: filter.title, target: self, action: #selector(selectHost(_:)))
            button.isBordered = false
            button.tag = index
            button.hostFilter = true
            button.setSymbol(filter.symbol)
            button.inSidebar = true
            button.toolTip = filter.title
            button.setAccessibilityLabel("Filter by host, " + filter.title)
            sidebar.addSubview(button)
            hostButtons.append(button)
            let item = NSMenuItem(title: filter.title, action: nil, keyEquivalent: "")
            item.tag = index
            compactHosts.menu?.addItem(item)
        }
        displayedFilter = nil
        navigationSize = nil
        syncHostFilter()
        needsLayout = true
    }

    func resetNavigation() {
        navigation.contentView.scroll(to: .zero)
        navigation.reflectScrolledClipView(navigation.contentView)
        syncHostFilter()
    }

    func syncHostFilter() {
        let filter = PickerHostFilter.split(search.stringValue).filter
        guard displayedFilter != filter else { return }
        displayedFilter = filter
        let selected = filters.firstIndex { candidate in
            if case let .named(name) = candidate, case let .named(value) = filter {
                return name.lowercased() == value.lowercased()
            }
            return candidate == filter
        }
        for button in hostButtons {
            button.chosen = button.tag == selected
        }
        // An unknown or partially typed h: filter is still remote. Never
        // change a menu item's title or append unverified names while typing.
        let compactIndex = selected ?? filters.firstIndex(of: .remote) ?? 0
        if compactHosts.indexOfSelectedItem != compactIndex { compactHosts.selectItem(at: compactIndex) }
    }

    @objc private func selectHost(_ sender: NSControl) {
        let index = (sender as? NSPopUpButton)?.selectedItem?.tag ?? sender.tag
        guard filters.indices.contains(index), directoryBar.isHidden else { return }
        onHostSelected?(filters[index])
        displayedFilter = nil
        syncHostFilter()
    }

    func enableHostFilters(_ enabled: Bool) {
        compactHosts.isEnabled = enabled
        for button in hostButtons { button.isEnabled = enabled }
    }

    private func layoutNavigation() {
        guard navigationSize != workspace.bounds.size else { return }
        navigationSize = workspace.bounds.size
        let width = workspace.bounds.width, height = workspace.bounds.height
        let wide = width >= 900 && height >= 400
        let side: CGFloat = wide ? 178 : 0
        let top: CGFloat = wide ? 0 : 44
        let bar: CGFloat = directoryBar.isHidden ? 0 : 40
        navigation.frame = NSRect(x: 0, y: wide ? 0 : height - top, width: wide ? side : width,
                                  height: wide ? height : top)
        divider.frame = wide ? NSRect(x: side, y: 0, width: 1, height: height)
                             : NSRect(x: 0, y: height - top, width: width, height: 1)
        let showHosts = directoryBar.isHidden
        let bottom = 294 + CGFloat(hostButtons.count) * 34
        sidebar.frame = NSRect(x: 0, y: 0, width: navigation.bounds.width,
                               height: wide && showHosts ? max(height, bottom + 12) : navigation.bounds.height)
        browseLabel.isHidden = !wide
        browseLabel.frame = NSRect(x: 23, y: 16, width: 130, height: 18)
        hostsLabel.isHidden = !wide || !showHosts
        hostsLabel.frame = NSRect(x: 23, y: 270, width: 130, height: 18)
        let widths: [CGFloat] = [44, 75, 53, 60, 106, 77]
        var x: CGFloat = 10
        for (index, button) in scopes.enumerated() {
            button.inSidebar = wide
            button.frame = wide
                ? NSRect(x: 10, y: 40 + CGFloat(index) * 35, width: side - 20, height: 34)
                : NSRect(x: x, y: 7, width: widths[index], height: 30)
            x += widths[index] + 2
        }
        compactHosts.isHidden = wide || !showHosts || width < x + 120
        compactHosts.frame = NSRect(x: max(x, width - 145), y: 8, width: min(130, max(0, width - x - 12)), height: 28)
        for (index, button) in hostButtons.enumerated() {
            button.isHidden = !wide || !showHosts
            button.frame = NSRect(x: 10, y: 294 + CGFloat(index) * 34, width: 158, height: 33)
        }
        directoryBar.frame = NSRect(x: side, y: height - top - bar, width: width - side, height: bar)
        resultsArea.frame = NSRect(x: side, y: 8, width: width - side, height: max(0, height - top - bar - 16))
    }

    func refreshTheme() {
        // CGColors are resolved values, unlike the dynamic NSColors retained
        // by controls. Replace these whenever Rex's palette changes.
        layer?.backgroundColor = Palette.background.cgColor
        layer?.borderColor = Palette.border.cgColor
        for line in separatorViews { line.layer?.backgroundColor = Palette.line.cgColor }
        navigation.backgroundColor = Palette.insetBackground
        divider.layer?.backgroundColor = Palette.line.cgColor
        preview.refreshTheme()
        Palette.invalidate(view: self)
    }

    override func layout() {
        super.layout()
        layoutNavigation()
        let frames = PickerGeometry.contentFrames(in: resultsArea.bounds, preview: previewVisible)
        let previousSize = scroll.contentSize
        listArea.frame = frames.list
        scroll.frame = listArea.bounds
        preview.frame = frames.preview
        if table.frame.width != scroll.contentSize.width {
            table.setFrameSize(NSSize(width: scroll.contentSize.width, height: table.frame.height))
        }
        // The first results can arrive before AppKit has sized the clip view.
        // Resizing it in place does not always post a scroll notification.
        if scroll.contentSize != previousSize { onVisibleRowsChanged?() }
    }

    func setPreviewVisible(_ visible: Bool) {
        guard previewVisible != visible else { return }
        if !visible, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: preview) {
            window?.makeFirstResponder(search)
        }
        previewVisible = visible
        preview.isHidden = !visible
        previewButton.chosen = visible
        needsLayout = true
    }

    func setDashboardRoute(_ title: String?) {
        guard dashboardRoute != title else { return }
        dashboardRoute = title
        dashboardButton.isHidden = title == nil
        glass.isHidden = title != nil
        updateSearchContext()
    }

    private func updateSearchContext() {
        let help = directoryBar.isHidden
            ? "Start with r: for remote targets, l: for local targets, or h:NAME for one host. Press Tab for results, then use Left and Right to move through the tree."
            : "Press Tab for results. Press Command and Right Arrow to browse the selected folder."
        search.setAccessibilityHelp(help)
        search.toolTip = help
        let prompt: String
        if let dashboardRoute {
            prompt = dashboardRoute + " · Search targets…"
            search.setAccessibilityLabel("Search targets for " + dashboardRoute)
        } else if directoryBar.isHidden {
            prompt = "Find a session, tab, pane or project…"
            search.setAccessibilityLabel("Search sessions, tabs, panes and projects")
        } else {
            prompt = "Search projects…"
            search.setAccessibilityLabel("Search projects")
        }
        let font = search.font ?? .systemFont(ofSize: 22)
        search.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [.foregroundColor: Palette.secondary, .font: font])
        updateShortcutHints(resultsFocused: window?.firstResponder === table)
    }

    @objc private func visibleRowsChanged(_ notification: Notification) {
        onVisibleRowsChanged?()
    }

    func applyShortcut(to cell: PickerCell, row: Int) {
        cell.setRowShortcut(rowShortcuts[row].map { (shortcutModifier == .option ? "⌥" : "⌃") + String($0) })
    }

    private func refreshShortcut(at row: Int) {
        guard row >= 0, row < table.numberOfRows,
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PickerCell else { return }
        applyShortcut(to: cell, row: row)
    }

    /// Keep a selected child's host and parentage visible even when the user
    /// scrolls its session out of view. Walk preceding parents only.
    static func location(in rows: [PickerItem], row: Int) -> String {
        guard rows.indices.contains(row), !rows[row].contextOnly else { return "" }
        let item = rows[row]
        if item.kind == "directory" { return item.path }
        guard item.kind != "create" else { return "" }
        var names = [item.rowTitle]
        var parent = item.parentID
        if parent != nil {
            for ancestor in rows[..<row].reversed() where ancestor.id == parent {
                names.append(ancestor.rowTitle)
                parent = ancestor.parentID
                if parent == nil { break }
            }
        }
        names.append(item.hostLabel ?? "This Mac")
        return names.reversed().joined(separator: "   ›   ")
    }

    func setSelectionHint(kind: String?, swapping: Bool = false) {
        selectionKind = kind
        self.swapping = swapping
        updateShortcutHints(resultsFocused: window?.firstResponder === table)
    }

    private func updateShortcutHints(resultsFocused: Bool) {
        let hint: String
        if !directoryBar.isHidden || selectionKind == nil {
            hint = ""
        } else if selectionKind == "create" {
            hint = "↩ Create"
        } else {
            let navigation = resultsFocused && scopes.first?.chosen == true && selectionKind != "directory"
                ? "←→ Tree" : "↑↓ Navigate"
            let action = swapping ? "Swap" : selectionKind == "directory" ? "Open project" : "Switch"
            hint = navigation + "     ↩ " + action
        }
        if shortcuts.stringValue != hint { shortcuts.stringValue = hint }
    }

    func showPreview(title: String, detail: String, text: String, loading: Bool = false) {
        preview.show(title: title, detail: detail, text: text, loading: loading)
    }

    func setDirectoryVisible(_ visible: Bool) {
        guard directoryBar.isHidden == visible else { return }
        directoryBar.isHidden = !visible
        navigationSize = nil
        updateSearchContext()
        syncHostFilter()
        needsLayout = true
    }

    func setDirectoryLocation(path: String?, deep: Bool) {
        directoryPath.stringValue = path ?? "Recent projects"
        directoryPath.toolTip = path ?? "Recent projects and configured project roots"
        directoryUp.isEnabled = path != nil && path != "/"
        directoryDeep.chosen = deep
    }
}
