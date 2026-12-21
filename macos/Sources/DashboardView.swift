import AppKit

private final class DashboardDocument: NSView {
    override var isFlipped: Bool { true }
}

private final class DashboardAttentionButton: NSButton {
    private var caption = "Agents"
    private var hasWaitingAgents = false
    private static let style: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private static let textFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    override var isFlipped: Bool { true }

    func update(count: Int?) {
        if let count {
            caption = count == 0 ? "No agents waiting" : "\(count) \(count == 1 ? "agent" : "agents") waiting"
        } else {
            caption = "Agents"
        }
        hasWaitingAgents = (count ?? 0) > 0
        needsDisplay = true
    }

    override func accessibilityLabel() -> String? { "\(caption), show agents needing attention" }

    override func draw(_ dirtyRect: NSRect) {
        let tint = hasWaitingAgents || isHighlighted ? Palette.accent : Palette.secondary
        let arrowX = bounds.maxX - 10
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: arrowX - 3, y: bounds.midY - 3))
        arrow.line(to: NSPoint(x: arrowX, y: bounds.midY))
        arrow.line(to: NSPoint(x: arrowX - 3, y: bounds.midY + 3))
        arrow.lineWidth = 1.3
        arrow.lineJoinStyle = .round
        if hasWaitingAgents || isHighlighted {
            let width = min(bounds.width, ceil((caption as NSString).size(withAttributes: [.font: Self.textFont]).width) + 32)
            tint.withAlphaComponent(isHighlighted ? 0.21 : 0.11).setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.maxX - width, y: 1, width: width, height: bounds.height - 2),
                         xRadius: 13, yRadius: 13).fill()
        }
        tint.setStroke()
        arrow.stroke()
        (caption as NSString).draw(in: NSRect(x: 0, y: bounds.midY - 8, width: max(0, arrowX - 10), height: 17),
                                   withAttributes: [.font: Self.textFont, .foregroundColor: tint, .paragraphStyle: Self.style])
    }
}

private final class DashboardActionButton: NSButton {
    let descriptor: DashboardAction
    private let symbol = NSImageView()
    private var tracking: NSTrackingArea?
    var chosen = false { didSet {
        if oldValue != chosen {
            state = chosen ? .on : .off
            symbol.contentTintColor = chosen ? Palette.accent : Palette.secondary
            needsDisplay = true
        }
    } }
    private var hovered = false { didSet { if oldValue != hovered { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    private static let textStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private static let keyStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return style
    }()
    private static let keyFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
    private static let titleFont = NSFont.systemFont(ofSize: 14, weight: .medium)
    private static let detailFont = NSFont.systemFont(ofSize: 12.5)
    private let shortcut: NSString

    init(_ descriptor: DashboardAction) {
        shortcut = descriptor.key.uppercased() as NSString
        self.descriptor = descriptor
        super.init(frame: .zero)
        isBordered = false
        refusesFirstResponder = true
        focusRingType = .none
        title = descriptor.title
        setButtonType(.momentaryChange)
        symbol.image = NSImage(systemSymbolName: descriptor.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        symbol.contentTintColor = Palette.secondary
        addSubview(symbol)
        setAccessibilityIdentifier(descriptor.id)
        setAccessibilityLabel("\(descriptor.title), \(descriptor.detail), key \(descriptor.key)")
        toolTip = "\(descriptor.detail) (\(descriptor.key.uppercased()))"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        symbol.frame = NSRect(x: 12, y: floor((bounds.height - 18) / 2), width: 18, height: 18)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    // The panel can appear under a stationary pointer. Keyboard selection
    // stays where the user left it until a click or navigation key.
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        let mid = bounds.midY
        if chosen || hovered || isHighlighted {
            let tint = chosen || isHighlighted ? Palette.accent : Palette.text
            tint.withAlphaComponent(isHighlighted ? 0.21 : chosen ? 0.14 : 0.055).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 9, yRadius: 9).fill()
        }
        let key = NSRect(x: max(0, bounds.width - 34), y: floor(mid - 10), width: 22, height: 20)
        if chosen || hovered {
            (chosen ? Palette.accent : Palette.text).withAlphaComponent(chosen ? 0.17 : 0.09).setFill()
            NSBezierPath(roundedRect: key, xRadius: 5, yRadius: 5).fill()
        }
        shortcut.draw(in: key.offsetBy(dx: 0, dy: 2), withAttributes: [
            .font: Self.keyFont, .foregroundColor: chosen ? Palette.text : Palette.secondary,
            .paragraphStyle: Self.keyStyle
        ])
        let showDetail = bounds.width >= 390
        let detailX = min(186, max(144, floor(bounds.width * 0.26)))
        let titleWidth = max(0, (showDetail ? detailX : key.minX) - 48)
        (descriptor.title as NSString).draw(in: NSRect(x: 40, y: floor(mid - 9), width: titleWidth, height: 19),
            withAttributes: [.font: Self.titleFont, .foregroundColor: Palette.text, .paragraphStyle: Self.textStyle])
        if showDetail {
            let frame = NSRect(x: detailX, y: floor(mid - 8), width: max(0, key.minX - detailX - 12), height: 17)
            (descriptor.detail as NSString).draw(in: frame, withAttributes: [
                .font: Self.detailFont, .foregroundColor: Palette.secondary, .paragraphStyle: Self.textStyle
            ])
        }
    }
}

private final class DashboardGroup: NSView {
    let heading: NSTextField
    let buttons: [DashboardActionButton]
    var rowHeight: CGFloat = 35 { didSet { if oldValue != rowHeight { needsLayout = true } } }
    override var isFlipped: Bool { true }

    init(title: String, buttons: [DashboardActionButton]) {
        self.buttons = buttons
        heading = label(title, size: 11.5, weight: .semibold, color: Palette.secondary)
        super.init(frame: .zero)
        heading.translatesAutoresizingMaskIntoConstraints = true
        addSubview(heading)
        for button in buttons { addSubview(button) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        heading.frame = NSRect(x: 12, y: 3, width: max(0, bounds.width - 24), height: 17)
        for (index, button) in buttons.enumerated() {
            let y = DashboardGeometry.headingHeight + rowHeight * CGFloat(index)
            button.frame = NSRect(x: 0, y: y, width: bounds.width, height: rowHeight)
        }
    }
}

final class DashboardView: NSView {
    var onChoose: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private let brandIcon = icon("square.grid.2x2", size: 19, color: Palette.accent)
    private let title = label("Workspace", size: 19, weight: .semibold)
    private let inventory = label("This Mac", size: 12, color: Palette.secondary)
    private let attention = DashboardAttentionButton()
    private let status = label("", size: 12, color: Palette.secondary)
    private let shortcuts = label("", size: 11.5, color: Palette.secondary)
    private let scroll = NSScrollView()
    private let document = DashboardDocument()
    private var buttons: [DashboardActionButton] = []
    private var groups: [DashboardGroup] = []
    private var selectedIndex = 0
    private var summary = DashboardSummary()
    var selectedActionID: String { DashboardCatalog.actions[selectedIndex].id }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 21
        layer?.masksToBounds = true
        layer?.backgroundColor = Palette.background.cgColor
        layer?.borderColor = Palette.border.cgColor
        layer?.borderWidth = 1
        brandIcon.wantsLayer = true
        brandIcon.layer?.cornerRadius = 10
        brandIcon.layer?.backgroundColor = Palette.accent.withAlphaComponent(0.10).cgColor
        attention.isBordered = false
        attention.refusesFirstResponder = true
        attention.setButtonType(.momentaryPushIn)
        attention.setAccessibilityRole(.button)
        attention.target = self
        attention.action = #selector(chooseAttention)
        shortcuts.alignment = .right
        attention.setAccessibilityIdentifier("dashboard-attention-summary")
        attention.toolTip = "Show agents needing attention (E)"
        for view in [brandIcon, title, inventory, attention, status, shortcuts, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        for (index, descriptor) in DashboardCatalog.actions.enumerated() {
            let button = DashboardActionButton(descriptor)
            button.tag = index
            button.target = self
            button.action = #selector(chooseButton(_:))
            buttons.append(button)
        }
        for name in DashboardCatalog.groups {
            let group = DashboardGroup(title: name, buttons: buttons.filter { $0.descriptor.group == name })
            document.addSubview(group)
            groups.append(group)
        }
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        setAccessibilityLabel("Interdimux dashboard")
        buttons[0].chosen = true
        setLoading(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshTheme() {
        layer?.backgroundColor = Palette.background.cgColor
        layer?.borderColor = Palette.border.cgColor
        brandIcon.layer?.backgroundColor = Palette.accent.withAlphaComponent(0.10).cgColor
        Palette.invalidate(view: self)
    }

    override func layout() {
        super.layout()
        let margin: CGFloat = bounds.width >= 450 ? 22 : 14
        let header = DashboardGeometry.header, footer = DashboardGeometry.footer
        let iconWidth: CGFloat = bounds.width >= 430 ? 38 : 0
        brandIcon.isHidden = iconWidth == 0
        brandIcon.frame = NSRect(x: margin, y: (header - iconWidth) / 2, width: iconWidth, height: iconWidth)
        let textX = brandIcon.frame.maxX + (iconWidth > 0 ? 12 : 0)
        let attentionWidth = min(155, bounds.width * 0.37)
        attention.frame = NSRect(x: bounds.width - margin - attentionWidth, y: (header - 28) / 2,
                                 width: attentionWidth, height: 28)
        let textWidth = max(0, attention.frame.minX - textX - 6)
        title.frame = NSRect(x: textX, y: header / 2 - 22, width: textWidth, height: 25)
        inventory.frame = NSRect(x: textX + 1, y: header / 2 + 3, width: textWidth, height: 17)
        scroll.frame = NSRect(x: 0, y: header + 6, width: bounds.width, height: max(0, bounds.height - header - footer - 12))
        let rowHeight = DashboardGeometry.rowHeight(for: scroll.contentSize.height)
        let geometry = DashboardGeometry.groups(width: scroll.contentSize.width, rowHeight: rowHeight)
        document.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: geometry.height)
        for (index, group) in groups.enumerated() {
            group.rowHeight = rowHeight
            group.frame = geometry.frames[index]
        }
        let hint = bounds.width > 505 ? "↑↓ Actions    ←→ Groups    ↩ Open    esc Close" : "↩ Open    esc Close"
        if shortcuts.stringValue != hint { shortcuts.stringValue = hint }
        let shortcutsWidth = shortcuts.isHidden ? 0 : min(max(0, bounds.width - 2 * margin), ceil(shortcuts.fittingSize.width) + 2)
        shortcuts.frame = NSRect(x: bounds.width - margin - shortcutsWidth, y: bounds.height - 29,
                                 width: shortcutsWidth, height: 17)
        let statusWidth = shortcuts.frame.minX - margin - (shortcuts.isHidden ? 0 : 10)
        status.frame = NSRect(x: margin, y: bounds.height - 29, width: max(0, statusWidth), height: 17)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Palette.line.setFill()
        NSRect(x: 0, y: DashboardGeometry.header - 1, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - DashboardGeometry.footer, width: bounds.width, height: 1).fill()
    }

    @objc private func chooseAttention() { _ = choose(key: "e") }

    func updateSummary(_ summary: DashboardSummary) {
        guard self.summary != summary else { return }
        let old = self.summary
        self.summary = summary
        func count(_ value: Int?, _ one: String) -> String {
            "\(value.map(String.init) ?? "—") \(one)\(value == 1 ? "" : "s")"
        }
        if old.sessions != summary.sessions || old.tabs != summary.tabs || old.panes != summary.panes {
            inventory.stringValue = ["This Mac", count(summary.sessions, "session"), count(summary.tabs, "tab"),
                                     count(summary.panes, "pane")].joined(separator: "   ·   ")
            inventory.toolTip = inventory.stringValue
        }
        if old.attention != summary.attention { attention.update(count: summary.attention) }
    }

    func setLoading(_ loading: Bool) {
        setStatus(loading ? "Refreshing your workspace…" : "Press a letter to open an action")
    }

    func setStatus(_ message: String, isError: Bool = false) {
        // Give a recovery message the full width of the panel.
        if shortcuts.isHidden != isError {
            shortcuts.isHidden = isError
            needsLayout = true
        }
        status.stringValue = message
        status.toolTip = message
        status.textColor = isError ? Palette.accent : Palette.secondary
    }

    func resetSelection() { select(0) }
    func moveSelection(_ delta: Int) {
        if let next = PickerNavigation.nextIndex(current: selectedIndex, count: buttons.count, direction: delta,
                isSelectable: { _ in true }) { select(next) }
    }
    @discardableResult func chooseSelected() -> Bool { onChoose?(selectedActionID); return true }
    @discardableResult func choose(key: String) -> Bool {
        guard let index = DashboardCatalog.actions.firstIndex(where: { $0.key == key.lowercased() }) else { return false }
        select(index)
        return chooseSelected()
    }

    private func moveGroup(_ direction: Int) {
        let current = buttons[selectedIndex].descriptor.group
        guard let index = DashboardCatalog.groups.firstIndex(of: current) else { return }
        let next = (index + direction + groups.count) % groups.count
        if let first = groups[next].buttons.first { select(first.tag) }
    }

    private func select(_ index: Int) {
        if selectedIndex != index {
            buttons[selectedIndex].chosen = false
            selectedIndex = index
            buttons[index].chosen = true
        }
        let button = buttons[index]
        let beginsGroup = index == 0 || buttons[index - 1].descriptor.group != button.descriptor.group
        let top = beginsGroup ? DashboardGeometry.headingHeight : 4
        var rect = button.convert(button.bounds, to: document)
        rect.origin.y -= top
        rect.size.height += top + 4
        document.scrollToVisible(rect)
    }
    @objc private func chooseButton(_ sender: NSButton) { select(sender.tag); chooseSelected() }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.pickerModifiers
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers.contains(.command) || modifiers.contains(.option) { super.keyDown(with: event); return }
        if modifiers == .control, let direction = PickerNavigation.controlMovement(key) {
            moveSelection(direction)
            return
        }
        guard modifiers.isEmpty || modifiers == .shift else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 53: onCancel?()
        case 125: moveSelection(1)
        case 126: moveSelection(-1)
        case 123, 124: moveGroup(event.keyCode == 124 ? 1 : -1)
        case 48: moveSelection(modifiers.contains(.shift) ? -1 : 1)
        case 36, 76: chooseSelected()
        default:
            if key == "q" { onCancel?() }
            else if !choose(key: key) { super.keyDown(with: event) }
        }
    }
}
