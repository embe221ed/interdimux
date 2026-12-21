import AppKit

enum Palette {
    private(set) static var revision: UInt64 = 0
    private static var backgroundValue = NSColor(srgbRed: 36/255, green: 37/255, blue: 35/255, alpha: 1)
    private static var foregroundValue = NSColor(srgbRed: 221/255, green: 213/255, blue: 197/255, alpha: 1)
    private static var accentValue = NSColor(srgbRed: 231/255, green: 138/255, blue: 78/255, alpha: 1)
    private static var secondaryValue = subdued(dark: 0.34, light: 0.18)
    private static var faintValue = subdued(dark: 0.42, light: 0.24)
    static let selectionOpacity: CGFloat = 0.15
    private static var matchValue = readableMatch()

    private static func subdued(dark: CGFloat, light: CGFloat) -> NSColor {
        let fraction = backgroundValue.brightnessComponent > foregroundValue.brightnessComponent ? light : dark
        return foregroundValue.blended(withFraction: fraction, of: backgroundValue) ?? foregroundValue
    }

    // A terminal cursor color may be hard to read at 11pt. Keep as much
    // accent as possible on both ordinary and selected rows. Compute once
    // per palette so drawing a match never requires a contrast calculation.
    private static func readableMatch() -> NSColor {
        func luminance(_ color: NSColor) -> CGFloat {
            func linear(_ c: CGFloat) -> CGFloat {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            let rgb = color.usingColorSpace(.sRGB)!
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let selection = backgroundValue.blended(withFraction: selectionOpacity, of: accentValue) ?? backgroundValue
        let base = luminance(backgroundValue), selected = luminance(selection)
        func contrast(_ ink: NSColor) -> CGFloat {
            let value = luminance(ink)
            func ratio(_ surface: CGFloat) -> CGFloat { (max(value, surface) + 0.05) / (min(value, surface) + 0.05) }
            return min(ratio(base), ratio(selected))
        }
        let fallback: NSColor = contrast(.black) > contrast(.white) ? .black : .white
        for target in [foregroundValue, fallback] {
            for fraction: CGFloat in [0.15, 0.3, 0.5, 0.7, 0.9] {
                if let color = accentValue.blended(withFraction: fraction, of: target)?.withAlphaComponent(1),
                   contrast(color) >= 4.5 { return color }
            }
        }
        return fallback
    }

    // Keep the color objects themselves stable: labels, icons and cached
    // attributed row titles must resolve the current palette when redrawn.
    static let accent = NSColor(name: nil) { _ in accentValue }
    static let match = NSColor(name: nil) { _ in matchValue }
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
        matchValue = readableMatch()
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
        Palette.accent.withAlphaComponent(Palette.selectionOpacity).setFill()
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
    private static let titleMatch = NSFont.systemFont(ofSize: titleFont.pointSize, weight: .semibold)
    private static let sessionMatch = NSFont.systemFont(ofSize: sessionFont.pointSize, weight: .bold)
    private static let pathMatch = NSFont.monospacedSystemFont(ofSize: pathFont.pointSize, weight: .semibold)
    private static let hostMatch = NSFont.systemFont(ofSize: hostFont.pointSize, weight: .semibold)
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
    private(set) var pathLine: CTLine?
    private var basenameHits: [NSRange] = []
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
        let styleChanged = previous?.kind != item.kind || remoteRoot != hostRoot
        configuredItem = item
        if item.contextOnly { setRowShortcut(nil) }
        self.tree = tree
        self.separatesGroup = separatesGroup
        if styleChanged {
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
        configurePath(item, previous: styleChanged ? nil : previous)
        configureTitle(item)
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

    private static func emphasize(_ ranges: [NSRange], in text: NSMutableAttributedString, font: NSFont, offset: Int = 0) {
        guard !ranges.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Palette.match]
        for range in ranges {
            text.addAttributes(attributes, range: NSRange(location: offset + range.location, length: range.length))
        }
    }

    private func configurePath(_ item: PickerItem, previous: PickerItem?) {
        // Most keystrokes move only the leading hits. Keep the shaped path
        // and any hits projected onto the project name together. Offsets
        // depend on the exact encoding, even for canonically equal names.
        if let previous {
            if remoteRoot {
                if previous.host == item.host && previous.subtitle.utf8.elementsEqual(item.subtitle.utf8)
                    && item.hasSameMatches(for: "subtitle", as: previous) { return }
            } else if previous.path.utf8.elementsEqual(item.path.utf8) && item.hasSameMatches(for: "path", as: previous)
                && (item.kind != "directory" || previous.title.utf8.elementsEqual(item.title.utf8)) { return }
        }
        pathLine = nil
        basenameHits.removeAll(keepingCapacity: true)
        var pathHits: [NSRange]
        if remoteRoot {
            path.stringValue = item.subtitle.isEmpty ? item.host ?? "" : item.subtitle
            pathHits = item.matchRanges(for: "subtitle", in: item.subtitle)
        } else {
            pathHits = item.matchRanges(for: "path", in: item.path)
            if item.kind == "directory", let slash = item.path.lastIndex(of: "/"),
               item.path[item.path.index(after: slash)...] == item.title {
                // Project names move to the leading column. Split a match
                // spanning the final slash across the two displayed strings.
                path.stringValue = slash == item.path.startIndex ? "/" : String(item.path[..<slash])
                if !pathHits.isEmpty {
                    let start = item.path.index(after: slash)
                    let basename = NSRange(start..., in: item.path)
                    let parent = NSRange(location: 0, length: path.stringValue.utf16.count)
                    for hit in pathHits {
                        guard let part = hit.intersection(basename), part.length > 0,
                              let range = Range(part, in: item.path) else { continue }
                        // Equal names may use different Unicode normalization.
                        let skip = item.path.distance(from: start, to: range.lowerBound)
                        let prefix = item.title.dropFirst(skip).prefix(item.path[range].count)
                        basenameHits.append(NSRange(prefix.startIndex..<prefix.endIndex, in: item.title))
                    }
                    pathHits = pathHits.compactMap { $0.intersection(parent) }
                }
            } else {
                path.stringValue = item.path
            }
        }
        if !pathHits.isEmpty {
            let attributed = NSMutableAttributedString(attributedString: path.attributedStringValue)
            Self.emphasize(pathHits, in: attributed, font: remoteRoot ? Self.hostMatch : Self.pathMatch)
            path.attributedStringValue = attributed
        }
    }

    private func configureTitle(_ item: PickerItem) {
        let identity = item.rowTitle
        let namedPane = item.kind == "pane" && !item.name.isEmpty
        var identityHits = item.matchRanges(for: namedPane ? "name" : "title", in: identity)
        if !basenameHits.isEmpty { identityHits.append(contentsOf: basenameHits) }
        let detail = item.host != nil ? remoteDetail(item, identity: identity)
            : item.combined ? item.detail : identity != item.title ? item.title : ""
        let showDetail = !detail.isEmpty && detail != identity
        guard showDetail || !identityHits.isEmpty else {
            primary.stringValue = identity
            return
        }
        let session = item.kind == "session"
        let title = NSMutableAttributedString(string: identity, attributes: [
            .font: session ? Self.sessionFont : Self.titleFont, .paragraphStyle: Self.truncatedTitleStyle,
            .foregroundColor: item.contextOnly ? Palette.secondary : Palette.text
        ])
        Self.emphasize(identityHits, in: title, font: session ? Self.sessionMatch : Self.titleMatch)
        if showDetail {
            title.append(NSAttributedString(string: "  ·  " + detail, attributes: [
                .font: Self.titleFont, .paragraphStyle: Self.truncatedTitleStyle, .foregroundColor: Palette.secondary
            ]))
            let detailHits = item.matchRanges(for: namedPane && identity != item.title ? "title" : "detail", in: detail)
            Self.emphasize(detailHits, in: title, font: Self.titleMatch, offset: title.length - detail.utf16.count)
        }
        primary.attributedStringValue = title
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
            needsDisplay = true
        }
    }
    var shortcut: String?
    private var tracking: NSTrackingArea?
    private var hovered = false
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted || chosen || hovered && isEnabled {
            let tint = chosen ? Palette.accent : Palette.text
            tint.withAlphaComponent(isHighlighted ? 0.20 : chosen ? 0.14 : 0.065).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: chosen ? .semibold : .regular),
            .foregroundColor: (chosen || shortcut != nil ? Palette.text : Palette.secondary)
                .withAlphaComponent(isEnabled ? 1 : 0.4)
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        let left = floor((bounds.width - size.width - (shortcut == nil ? 0 : 32)) / 2)
        (title as NSString).draw(at: NSPoint(x: left, y: floor(bounds.midY - size.height / 2)), withAttributes: attrs)
        if let shortcut {
            let key = NSRect(x: left + ceil(size.width) + 6, y: bounds.midY - 8, width: 26, height: 16)
            ShortcutKeycap.draw(shortcut, in: key, enabled: isEnabled)
        }
    }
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
    static let scopes = ["All", "Sessions", "Tabs", "Panes", "Attention", "Projects"]
    static let fields = [("All fields", "all"), ("Names", "name"), ("Paths", "path"), ("Commands", "command")]
    enum FilterChoice { case scope(Int), field(Int), host(PickerHostFilter) }
    var scopeIndex = 0 { didSet { if scopeIndex != oldValue { updateSearchContext() } } }
    var fieldIndex = 0 { didSet { if fieldIndex != oldValue { updateSearchContext() } } }
    var waiting = 0
    var hosts: [String] = []
    let filters = NSButton()
    private let filterLabel = label("", size: 12, weight: .medium, color: Palette.accent)
    let clear = NSButton()
    let actions = ScopeButton(title: "Actions", target: nil, action: nil)
    let dashboardButton = NSButton()
    private let glass = icon("magnifyingglass", size: 23, color: Palette.secondary)
    private var dashboardRoute: String?
    private var selectionKind: String?
    private var swapping = false
    private let shortcuts = label("", size: 11.5, color: Palette.secondary)
    let previewButton = NSButton()
    let directoryUp = NSButton()
    let directoryHome = ScopeButton(title: "Recents", target: nil, action: nil)
    let directoryDeep = ScopeButton(title: "Deep search", target: nil, action: nil)
    private let directoryPath = label("Recent projects", size: 10.5, color: Palette.secondary)
    private let directoryBar = NSView()
    private let resultsArea = NSView()
    private let listArea = NSView()
    private let preview = PickerPreviewView(frame: .zero)
    private var separatorViews: [NSView] = []
    private let workspace = NSView()
    private(set) var previewVisible = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 22
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderColor = Palette.border.cgColor
        layer?.borderWidth = 1
        // A solid themed surface avoids a full-window backdrop dependency.
        layer?.backgroundColor = Palette.background.cgColor

        for view in [glass, search, clear, filterLabel, count, filters, workspace, status] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        filters.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
        filters.isBordered = false
        filters.contentTintColor = Palette.secondary
        filters.toolTip = "Filter results (⌘/)"
        filters.setAccessibilityLabel("Search filters, Command slash")
        filterLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        workspace.addSubview(directoryBar)
        workspace.addSubview(resultsArea)
        search.font = .systemFont(ofSize: 24, weight: .regular)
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
        shortcuts.identifier = NSUserInterfaceItemIdentifier("selectionHint")
        addSubview(shortcuts)
        for button in [actions, previewButton, dashboardButton] {
            button.isBordered = false
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
        }
        actions.shortcut = "⌘K"
        previewButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: nil)
        previewButton.contentTintColor = Palette.secondary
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
        table.rowHeight = PickerGeometry.rowHeight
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
            glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 21), glass.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            glass.widthAnchor.constraint(equalToConstant: 28), glass.heightAnchor.constraint(equalToConstant: 28),
            dashboardButton.centerXAnchor.constraint(equalTo: glass.centerXAnchor), dashboardButton.centerYAnchor.constraint(equalTo: glass.centerYAnchor), dashboardButton.widthAnchor.constraint(equalToConstant: 30), dashboardButton.heightAnchor.constraint(equalToConstant: 30),
            search.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 11), search.trailingAnchor.constraint(equalTo: clear.leadingAnchor, constant: -4),
            search.centerYAnchor.constraint(equalTo: glass.centerYAnchor, constant: 1), search.heightAnchor.constraint(equalToConstant: 32),
            clear.trailingAnchor.constraint(equalTo: filterLabel.leadingAnchor, constant: -8), clear.centerYAnchor.constraint(equalTo: glass.centerYAnchor), clear.widthAnchor.constraint(equalToConstant: 22), clear.heightAnchor.constraint(equalToConstant: 24),
            filterLabel.trailingAnchor.constraint(equalTo: filters.leadingAnchor, constant: -4), filterLabel.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            filters.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), filters.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            filters.widthAnchor.constraint(equalToConstant: 32), filters.heightAnchor.constraint(equalToConstant: 32),
            separator.topAnchor.constraint(equalTo: topAnchor, constant: 67),
            workspace.topAnchor.constraint(equalTo: separator.bottomAnchor), workspace.leadingAnchor.constraint(equalTo: leadingAnchor),
            workspace.trailingAnchor.constraint(equalTo: trailingAnchor), workspace.bottomAnchor.constraint(equalTo: footerLine.topAnchor),
            footerLine.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -40),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22), status.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor), status.trailingAnchor.constraint(lessThanOrEqualTo: count.leadingAnchor, constant: -12),
            count.trailingAnchor.constraint(equalTo: shortcuts.leadingAnchor, constant: -12), count.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor),
            shortcuts.trailingAnchor.constraint(equalTo: previewButton.leadingAnchor, constant: -8), shortcuts.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -20),
            previewButton.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -4), previewButton.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor), previewButton.widthAnchor.constraint(equalToConstant: 32), previewButton.heightAnchor.constraint(equalToConstant: 28),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11), actions.centerYAnchor.constraint(equalTo: shortcuts.centerYAnchor), actions.widthAnchor.constraint(equalToConstant: 90), actions.heightAnchor.constraint(equalToConstant: 28),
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

    // Create the menu only on demand. A host choice captures its name, so
    // a background inventory update cannot retarget a tracked menu item.
    func filterMenu(target: AnyObject, action: Selector, allowProjects: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ menu: NSMenu, _ title: String, _ choice: FilterChoice, _ current: Bool,
                 symbol: String? = nil, key: String = "") {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target
            item.representedObject = choice
            item.state = current ? .on : .off
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(item)
        }
        let symbols = ["square.grid.2x2", "square.stack.3d.up", "macwindow", "terminal", "bell", "folder"]
        for (index, title) in Self.scopes.enumerated() where allowProjects || index != 5 {
            let caption = index == 4 && waiting > 0 ? "Attention (\(waiting))" : title
            add(menu, caption, .scope(index), index == scopeIndex, symbol: symbols[index], key: String(index + 1))
        }
        menu.addItem(.separator())
        func submenu(_ title: String) -> NSMenu {
            let group = NSMenu(title: title)
            group.autoenablesItems = false
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = group
            menu.addItem(item)
            return group
        }
        let fields = submenu("Search in")
        for (index, field) in Self.fields.enumerated() {
            add(fields, field.0, .field(index), index == fieldIndex)
        }
        if directoryBar.isHidden {
            let hostMenu = submenu("Host")
            let current = PickerHostFilter.split(search.stringValue).filter
            let choices: [PickerHostFilter] = [.all, .local, .remote] + hosts.map(PickerHostFilter.named)
            for host in choices where host.prefix != nil {
                let selected: Bool
                if case let .named(name) = host, case let .named(value) = current {
                    selected = name.lowercased() == value.lowercased()
                } else { selected = host == current }
                add(hostMenu, host.title, .host(host), selected, symbol: host.symbol)
            }
        }
        return menu
    }

    func refreshTheme() {
        // CGColors are resolved values, unlike the dynamic NSColors retained
        // by controls. Replace these whenever Rex's palette changes.
        layer?.backgroundColor = Palette.background.cgColor
        layer?.borderColor = Palette.border.cgColor
        for line in separatorViews { line.layer?.backgroundColor = Palette.line.cgColor }
        preview.refreshTheme()
        Palette.invalidate(view: self)
    }

    override func layout() {
        super.layout()
        let bar = directoryBar.isHidden ? 0 : PickerGeometry.directoryBarHeight
        let width = workspace.bounds.width, height = workspace.bounds.height
        directoryBar.frame = NSRect(x: 0, y: height - bar, width: width, height: bar)
        resultsArea.frame = NSRect(x: 0, y: 8, width: width, height: max(0, height - bar - 16))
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
        previewButton.contentTintColor = visible ? Palette.accent : Palette.secondary
        previewButton.setAccessibilityValue(visible ? 1 : 0)
        needsLayout = true
    }

    func setDashboardRoute(_ title: String?, showBack: Bool = true) {
        dashboardRoute = title
        dashboardButton.isHidden = title == nil || !showBack
        glass.isHidden = !dashboardButton.isHidden
        updateSearchContext()
    }

    private func updateSearchContext() {
        let help = directoryBar.isHidden
            ? "Start with r: for remote targets, l: for local targets, or h:NAME for one host. Press Tab for results, then use Left and Right to move through the tree."
            : "Press Tab for results. Press Command and Right Arrow to browse the selected folder."
        search.setAccessibilityHelp(help)
        search.toolTip = help
        let labels = [scopeIndex == 0 ? "" : Self.scopes[scopeIndex],
                      fieldIndex == 0 ? "" : Self.fields[fieldIndex].0].filter { !$0.isEmpty }
        filterLabel.stringValue = labels.joined(separator: " · ")
        filters.contentTintColor = labels.isEmpty ? Palette.secondary : Palette.accent
        filters.setAccessibilityValue(labels.isEmpty ? "All results" : filterLabel.stringValue)
        let prompt: String
        if let dashboardRoute {
            prompt = dashboardRoute == "Schedule" ? "Schedule · Choose a terminal" : dashboardRoute + " · Search"
            search.setAccessibilityLabel("Search targets for " + dashboardRoute)
        } else if directoryBar.isHidden {
            prompt = "Search Rex"
            search.setAccessibilityLabel("Search sessions, tabs, panes and projects")
        } else {
            prompt = "Search projects"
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
            let navigation = resultsFocused && scopeIndex == 0 && selectionKind != "directory"
                ? "←→ Tree     " : ""
            let action = swapping ? "Swap" : selectionKind == "directory" ? "Open project" : "Switch"
            hint = navigation + (action == "Switch" ? "" : "↩ " + action)
        }
        if shortcuts.stringValue != hint { shortcuts.stringValue = hint }
    }

    func showPreview(title: String, detail: String, text: String, loading: Bool = false) {
        preview.show(title: title, detail: detail, text: text, loading: loading)
    }

    func setDirectoryVisible(_ visible: Bool) {
        guard directoryBar.isHidden == visible else { return }
        directoryBar.isHidden = !visible
        updateSearchContext()
        needsLayout = true
    }

    func setDirectoryLocation(path: String?, deep: Bool) {
        directoryPath.stringValue = path ?? "Recent projects"
        directoryPath.toolTip = path ?? "Recent projects and configured project roots"
        directoryUp.isEnabled = path != nil && path != "/"
        directoryDeep.chosen = deep
    }
}
