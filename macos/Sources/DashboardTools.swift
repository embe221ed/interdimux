import AppKit

// The native tools share one panel. The controller owns request IDs, launches
// the helper and routes replies. Only an explicit user gesture can mutate a job.
private struct ToolItem {
    let title: String
    let detail: String
    let status: String
    let id: String
    let job: [String: Any]?

    init(check: [String: Any]) {
        title = check["title"] as? String ?? "Check"
        detail = check["detail"] as? String ?? ""
        status = check["status"] as? String ?? "info"
        id = title + "\n" + detail
        job = nil
    }

    init(job: [String: Any]) {
        title = job["command"] as? String ?? "Unavailable command"
        detail = [job["label"], job["when"]].compactMap { $0 as? String }
            .filter { !$0.isEmpty }.joined(separator: "   ·   ")
        status = job["status"] as? String ?? "unknown"
        id = job["id"] as? String ?? ""
        self.job = job
    }

    var canCancel: Bool { job != nil && status == "scheduled" && !id.isEmpty }
    var symbol: String {
        switch status {
        case "ok", "sent": return "checkmark.circle"
        case "error", "failed", "invalid": return "exclamationmark.circle"
        case "warning", "interrupted": return "exclamationmark.triangle"
        case "scheduled": return "clock"
        case "running": return "paperplane"
        case "cancelled": return "xmark.circle"
        default: return "info.circle"
        }
    }
    var caption: String {
        switch status {
        case "ok": return "Passed"
        case "info": return ""
        default: return status.capitalized
        }
    }
    var tint: NSColor {
        switch status {
        case "error", "failed", "warning", "invalid", "interrupted": return Palette.accent
        default: return Palette.secondary
        }
    }
}

private final class ToolCell: NSTableCellView {
    private let glyph = NSImageView()
    private let title = label("", size: 14, weight: .medium)
    private let detail = label("", size: 12, color: Palette.secondary)
    private let state = label("", size: 12, weight: .medium)
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        state.alignment = .right
        for view in [glyph, title, detail, state] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ item: ToolItem) {
        glyph.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        glyph.contentTintColor = item.tint
        state.stringValue = item.caption
        state.textColor = item.tint
        title.stringValue = item.title
        detail.stringValue = item.detail
        let text = [item.title, item.detail, item.caption].filter { !$0.isEmpty }.joined(separator: "\n")
        toolTip = text
        setAccessibilityLabel(text)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let right = max(0, bounds.width - 26)
        glyph.frame = NSRect(x: 25, y: 17, width: 20, height: 20)
        state.frame = NSRect(x: right - 94, y: 18, width: 94, height: 17)
        let width = max(0, right - 56 - (state.stringValue.isEmpty ? 0 : 100))
        title.frame = NSRect(x: 56, y: detail.stringValue.isEmpty ? 17 : 7, width: width, height: 20)
        detail.frame = NSRect(x: 56, y: 29, width: width, height: 18)
    }
}

private final class ToolField: NSView {
    let input = NSTextField()
    private let glyph: NSImageView
    override var isFlipped: Bool { true }

    init(_ title: String, symbol: String, placeholder: String, mono: Bool = false) {
        glyph = icon(symbol, size: 14, color: Palette.secondary)
        super.init(frame: .zero)
        input.font = mono ? .monospacedSystemFont(ofSize: 14, weight: .regular) : .systemFont(ofSize: 14)
        input.isBordered = false
        input.drawsBackground = false
        input.textColor = Palette.text
        input.cell?.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.cell?.wraps = false
        input.focusRingType = .none
        input.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.foregroundColor: Palette.secondary])
        input.setAccessibilityLabel(title)
        glyph.translatesAutoresizingMaskIntoConstraints = true
        addSubview(glyph)
        addSubview(input)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        glyph.frame = NSRect(x: 11, y: bounds.midY - 9, width: 18, height: 18)
        input.frame = NSRect(x: 36, y: bounds.midY - 10, width: max(0, bounds.width - 46), height: 21)
    }

    override func draw(_ dirtyRect: NSRect) {
        let focused = input.currentEditor() != nil
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        Palette.text.withAlphaComponent(0.05).setFill()
        path.fill()
        (focused ? Palette.accent.withAlphaComponent(0.75) : Palette.line).setStroke()
        path.lineWidth = focused ? 1.5 : 1
        path.stroke()
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(input) }
}

// Make the default keyboard action visible even on a floating panel that
// isn't the app's main window. The destructive option never starts selected.
private final class ToolButton: NSButton {
    var chosen = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let tint = hasDestructiveAction ? NSColor.systemRed : Palette.accent
        let highlighted = isEnabled && (chosen || isHighlighted)
        (highlighted ? tint.withAlphaComponent(isHighlighted ? 0.32 : 0.19) : Palette.text.withAlphaComponent(0.06)).setFill()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
        path.fill()
        if highlighted {
            tint.withAlphaComponent(0.55).setStroke()
            path.stroke()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: highlighted ? .semibold : .regular),
            .foregroundColor: isEnabled ? Palette.text : Palette.secondary
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: floor((bounds.width - size.width) / 2),
                                           y: floor((bounds.height - size.height) / 2)), withAttributes: attrs)
    }
}

final class DashboardToolsView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onBack: (() -> Void)?
    var onRequest: (([String: Any]) -> Void)?
    let route: DashboardRoute
    private let targetID: String?
    private let paneID: String?
    private var request: String?
    var isBusy: Bool { request != nil }
    var isMutating: Bool { request == "schedule" || request == "cancel-job" }
    private enum Page { case list, draft, detail, receipt, uncertain }
    private var page: Page
    var isDraft: Bool { page == .draft }
    private var items: [ToolItem] = [] {
        didSet {
            if route == .health {
                let count = items.filter { $0.status == "error" || $0.status == "warning" }.count
                summary.stringValue = count == 0 ? "No issues found" : "\(count) \(count == 1 ? "issue" : "issues")"
                summary.textColor = count == 0 ? Palette.secondary : Palette.accent
            } else {
                summary.stringValue = "\(items.filter(\.canCancel).count) scheduled    ·    \(items.count) total"
            }
        }
    }
    private var matches: [ToolItem] = []
    private var inspected: ToolItem?
    // Freeze the exact job being confirmed. A refresh or a changed selection
    // must never redirect a cancellation to another row.
    private var confirming: ToolItem?
    private var confirmSelected = false
    private var selected: ToolItem? {
        guard page == .list else { return inspected }
        return matches.indices.contains(table.selectedRow) ? matches[table.selectedRow] : nil
    }

    private let back = NSButton()
    private let heading = label("", size: 21, weight: .semibold)
    private let summary = label("", size: 12, weight: .medium, color: Palette.secondary)
    private let reload = NSButton()
    private let filter: ToolField
    private let table = NSTableView()
    private let list = NSScrollView()
    private let empty = label("", size: 15, weight: .medium, color: Palette.secondary)
    private let commandTitle = label("Command or key", size: 13, weight: .semibold)
    private let command = ToolField("Command or key", symbol: "terminal", placeholder: "Command text or a key like C-c", mono: true)
    private let timeTitle = label("When", size: 13, weight: .semibold)
    private let time = ToolField("When", symbol: "clock", placeholder: "5m, 14:30 or 09:00 tomorrow")
    private let times = ["30s", "5m", "1h", "09:00 tomorrow"]
    private let presets = NSSegmentedControl(labels: ["30 sec", "5 min", "1 hour", "Tomorrow at 9"], trackingMode: .momentary, target: nil, action: nil)
    private let destination = label("", size: 13, color: Palette.secondary)
    private let report = NSTextView.scrollableTextView()
    private var text: NSTextView { report.documentView as! NSTextView }
    private let status = label("", size: 12, color: Palette.secondary)
    private let scheduleHint = "⌘↩ Schedule    ·    Times are local to this Mac"
    private let secondary = ToolButton()
    private let primary = ToolButton()
    private var fields: [ToolField] { [filter, command, time] }
    private var form: [NSView] { [destination, commandTitle, command, timeTitle, time, presets] }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    static func panelFrame(in visible: NSRect, route: DashboardRoute) -> NSRect {
        let size = route == .schedule ? NSSize(width: 622, height: 390) : NSSize(width: 690, height: 518)
        let width = max(0, min(size.width, visible.width - 48))
        let height = max(0, min(size.height, visible.height - 60))
        let y = min(visible.midY - height / 2 + 32, visible.maxY - height - 30)
        return NSRect(x: visible.midX - width / 2, y: max(visible.minY, y), width: width, height: height)
    }

    init(frame: NSRect, route: DashboardRoute, targetID: String? = nil, targetLabel: String? = nil, paneID: String? = nil) {
        self.route = route
        self.targetID = targetID
        self.paneID = paneID
        page = route == .schedule ? .draft : .list
        let prompt = route == .health ? "Filter checks" : "Find a command, destination or status"
        filter = ToolField(prompt, symbol: "magnifyingglass", placeholder: prompt)
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 21
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        for view in [back, heading, summary, reload, filter, list, report, empty, status, secondary, primary] + form {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        for (button, name, help, action) in [
            (back, "chevron.left", "Back (Esc)", #selector(goBack)),
            (reload, "arrow.clockwise", "Refresh (⌘R)", #selector(refresh))
        ] {
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: help)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
            button.contentTintColor = Palette.secondary
            button.isBordered = false
            button.refusesFirstResponder = true
            button.toolTip = help
            button.setAccessibilityLabel(help)
            button.target = self
            button.action = action
        }
        for button in [secondary, primary] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = button === primary ? #selector(choose) : #selector(cancelJob)
            button.refusesFirstResponder = true
        }
        for field in fields { field.input.delegate = self }
        time.input.stringValue = "5m"
        presets.target = self
        presets.action = #selector(selectTime)
        destination.stringValue = targetLabel ?? "Choose a terminal in Rex"
        destination.toolTip = destination.stringValue
        destination.lineBreakMode = .byTruncatingHead
        summary.alignment = .right
        empty.alignment = .center
        status.maximumNumberOfLines = 2
        status.cell?.usesSingleLineMode = false
        status.cell?.wraps = true
        status.lineBreakMode = .byTruncatingTail

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item")))
        table.style = .plain
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 54
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = false
        table.target = self
        table.doubleAction = #selector(choose)
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(route == .health ? "Health checks" : "Scheduled jobs")
        list.documentView = table
        for scroll in [list, report] {
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.scrollerStyle = .overlay
            scroll.automaticallyAdjustsContentInsets = false
        }
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = true
        text.textContainerInset = NSSize(width: 22, height: 14)
        text.setAccessibilityLabel("Details")
        render()
        refreshTheme()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshTheme() {
        layer?.backgroundColor = Palette.background.cgColor
        layer?.borderColor = Palette.border.cgColor
        Palette.invalidate(view: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.line.setFill()
        for y in [header, bounds.height - footer] { NSRect(x: 0, y: y, width: bounds.width, height: 1).fill() }
    }

    private var header: CGFloat { bounds.height >= 380 ? 66 : 48 }
    private let footer: CGFloat = 56

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height, body = max(0, h - header - footer)
        back.frame = NSRect(x: 12, y: header / 2 - 16, width: 32, height: 32)
        heading.frame = NSRect(x: 48, y: header / 2 - 14, width: max(0, w - 260), height: 28)
        reload.frame = NSRect(x: w - 52, y: header / 2 - 16, width: 32, height: 32)
        summary.frame = NSRect(x: w - 208, y: header / 2 - 9, width: 150, height: 18)
        filter.frame = NSRect(x: 17, y: header + 12, width: w - 34, height: 37)
        list.frame = NSRect(x: 0, y: header + 58, width: w, height: max(0, body - 64))
        if table.frame.width != list.contentSize.width {
            table.setFrameSize(NSSize(width: list.contentSize.width, height: table.frame.height))
        }
        empty.frame = NSRect(x: 24, y: header + body / 2 + 9, width: w - 48, height: 25)
        report.frame = NSRect(x: 0, y: header + 1, width: w, height: max(0, body - 2))
        let gap = max(0, (body - 191) / 5)
        var y = header + gap
        for (field, height) in zip(form, [20, 19, 40, 19, 40, 29] as [CGFloat]) {
            field.frame = NSRect(x: 24, y: y, width: field === presets ? min(330, w - 48) : w - 48, height: height)
            y += height + ((field === timeTitle || field === commandTitle) ? 5 : gap)
        }
        let base = h - footer / 2
        let primaryWidth = max(86, primary.fittingSize.width)
        primary.frame = NSRect(x: w - 18 - primaryWidth, y: base - 16, width: primaryWidth, height: 32)
        let secondaryWidth = secondary.isHidden ? 0 : secondary.fittingSize.width
        secondary.frame = NSRect(x: primary.frame.minX - secondaryWidth - 6, y: base - 16, width: secondaryWidth, height: 32)
        let statusHeight: CGFloat = status.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(20, secondary.frame.minX - 29), height: 80)).height ?? 16
        status.frame = NSRect(x: 21, y: base - min(20, ceil(statusHeight / 2)),
                              width: max(0, secondary.frame.minX - 29), height: min(41, ceil(statusHeight) + 2))
    }

    func start() {
        if isDraft { focus(command.input) }
        else { focus(filter.input); refresh() }
    }

    private func focus(_ field: NSTextField) {
        window?.makeFirstResponder(field)
        field.selectText(nil)
        focusEditor(field)
    }

    private func focusEditor(_ field: NSTextField) {
        if let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = Palette.accent
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
        }
        for field in fields { field.needsDisplay = true }
    }

    private func send(_ op: String, _ fields: [String: Any] = [:]) {
        guard !isBusy else { return }
        request = op
        render()
        var params = fields
        params["operation"] = op
        onRequest?(params)
    }

    @objc func refresh() {
        guard !isBusy, confirming == nil else { return }
        if page == .list { send(route.rawValue) }
        else if page == .detail, route == .jobs, let item = inspected {
            send("job-output", ["job_id": item.id])
        }
    }

    // Only the controller can associate a reply with the pending request.
    // Check the operation and job as well before replacing what is on screen.
    func receive(_ message: [String: Any]) {
        guard let op = request else { return }
        if op == "job-output", page != .detail {
            // Esc already returned to the list. Never replace the selection
            // or reopen a log the user dismissed while it was loading.
            request = nil
            render()
            return
        }
        if message["type"] as? String == "error" {
            request = nil
            confirming = nil
            render()
            hint(message["message"] as? String ?? "Couldn’t complete that action.", error: true)
            if isDraft { focus(time.input) }
            return
        }
        guard message["type"] as? String == "action_done", message["operation"] as? String == op else {
            showError("Unexpected response from the picker. Try refreshing.")
            return
        }
        let job = (message["job"] as? [String: Any]).map(ToolItem.init(job:))
        let jobs = (message["jobs"] as? [[String: Any]])?.map(ToolItem.init(job:))
        switch op {
        case "health":
            guard let checks = message["checks"] as? [[String: Any]] else { showError("Missing health report."); return }
            items = checks.map(ToolItem.init(check:))
        case "jobs":
            guard let jobs else { showError("Missing job list."); return }
            items = jobs
        case "schedule":
            guard let job, !job.id.isEmpty else { showError("Missing job ID."); return }
            inspected = job
            page = .receipt
            display(job)
        case "job-output":
            guard let job, job.id == inspected?.id, job.id == message["job_id"] as? String,
                  let output = message["output"] as? String else { showError("Missing delivery log."); return }
            inspected = job
            if let index = items.firstIndex(where: { $0.id == job.id }) { items[index] = job }
            display(job, output: output)
        case "cancel-job":
            guard let job, job.id == confirming?.id, job.id == message["job_id"] as? String,
                  job.status == "cancelled" else { showError("Missing cancellation receipt."); return }
            if let jobs { items = jobs }
            else if let i = items.firstIndex(where: { $0.id == job.id }) { items[i] = job }
            confirming = nil
            inspected = job
            page = route == .schedule ? .receipt : .list
            if page == .receipt { display(job) }
        default: return
        }
        request = nil
        if page == .list { applyFilter() }
        render()
        if op == "cancel-job" {
            hint("Job cancelled.")
            if page == .list { focus(filter.input) }
        } else if page == .receipt { window?.makeFirstResponder(self) }
    }

    func showError(_ message: String) {
        let uncertain = isMutating
        request = nil
        confirming = nil
        if uncertain {
            page = .uncertain
            displayText("Check Jobs before trying again", detail: "Rex didn’t confirm the request. The job may already have changed.\n\n" + message)
        }
        render()
        if !uncertain { hint(message, error: true) }
    }

    private func hint(_ value: String, error: Bool = false) {
        status.stringValue = value
        status.toolTip = value
        status.textColor = error ? Palette.accent : Palette.secondary
        needsLayout = true
    }

    private func render() {
        let listing = page == .list && confirming == nil
        let checking = route == .health
        for view in form { view.isHidden = !isDraft }
        filter.isHidden = !listing
        list.isHidden = !listing
        report.isHidden = listing || isDraft
        empty.isHidden = !listing || !matches.isEmpty
        empty.stringValue = isBusy ? (checking ? "Checking your setup…" : "Loading jobs…")
            : !filter.input.stringValue.isEmpty ? "No matches" : checking ? "No checks to display" : "No scheduled jobs yet"
        back.isEnabled = !isMutating
        reload.isHidden = !listing && !(page == .detail && !checking && confirming == nil)
        reload.isEnabled = !isBusy
        summary.isHidden = !listing || items.isEmpty
        for control in [command.input, time.input, presets] as [NSControl] { control.isEnabled = !isBusy }
        primary.isEnabled = !isBusy && (!listing || selected != nil)
        secondary.isEnabled = !isBusy
        secondary.isHidden = page == .uncertain || (confirming == nil && selected?.canCancel != true)
        secondary.title = page == .receipt ? "Undo" : "Cancel job…"
        secondary.hasDestructiveAction = false
        primary.chosen = confirming == nil || !confirmSelected
        secondary.chosen = confirming != nil && confirmSelected
        if confirming != nil {
            heading.stringValue = "Cancel this job?"
            primary.title = "Keep scheduled"
            secondary.title = "Cancel job"
            secondary.hasDestructiveAction = true
            hint("Tab to choose   ·   Return to confirm")
        } else {
            switch page {
            case .list:
                heading.stringValue = route.title
                primary.title = checking ? "Details" : "Delivery log"
                if checking { hint("↑↓ Navigate    ↩ View details") }
                else if items.isEmpty { hint("Use Schedule to send a command later.") }
                else { hint(selected?.canCancel == true ? "↩ View log    ⌘⌫ Cancel" : "↩ View log    ⌘R Refresh") }
            case .draft:
                heading.stringValue = "Schedule a send"
                primary.title = "Schedule"
                hint(scheduleHint)
            case .detail:
                heading.stringValue = checking ? "Check details" : "Delivery log"
                primary.title = "Back"
                hint(checking ? "Esc to return to Health" : "Esc to return to Jobs")
            case .receipt:
                heading.stringValue = inspected?.status == "cancelled" ? "Job cancelled" : "Send scheduled"
                primary.title = "Done"
                hint("View delivery history in Jobs.")
            case .uncertain:
                heading.stringValue = "Request unconfirmed"
                primary.title = "Back"
                hint("Check Jobs for the latest status.")
            }
        }
        if let request {
            switch request {
            case "cancel-job": hint("Cancelling…")
            case "schedule": hint("Scheduling…")
            default: hint("Refreshing…")
            }
        }
        needsLayout = true
    }

    private func displayText(_ title: String, detail: String, mono: Bool = false) {
        let info = NSMutableAttributedString(string: title + "\n\n", attributes: [
            .font: mono ? NSFont.monospacedSystemFont(ofSize: 15, weight: .medium) : NSFont.systemFont(ofSize: 17, weight: .semibold),
            .foregroundColor: Palette.text
        ])
        info.append(NSAttributedString(string: detail, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: Palette.text]))
        text.textStorage?.setAttributedString(info)
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func display(_ item: ToolItem, output: String? = nil) {
        guard let job = item.job else {
            displayText(item.title, detail: [item.caption, item.detail].filter { !$0.isEmpty }.joined(separator: "\n\n"))
            return
        }
        let backend = job["backend"] as? String
        var detail = [item.caption, backend == "rex" ? "Rex" : backend ?? "", job["label"] as? String ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "   ·   ")
        if let when = job["when"] as? String { detail += "\n\nDelivery    \(when)" }
        if let error = job["error"] as? String, !error.isEmpty { detail += "\n\n" + error }
        if let output {
            for (key, label) in [("created", "Created"), ("finished", "Finished")] {
                if let epoch = (job[key] as? NSNumber)?.doubleValue {
                    detail += "\n\(label)    " + Date(timeIntervalSince1970: epoch).formatted(date: .abbreviated, time: .standard)
                }
            }
            let log = output.split(separator: "\n").map { line -> String in
                guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let time = (entry["time"] as? NSNumber)?.doubleValue, let message = entry["message"] as? String
                else { return String(line) }
                let timestamp = Date(timeIntervalSince1970: time).formatted(date: .abbreviated, time: .standard)
                let state = entry["status"] as? String
                return [timestamp, state == message ? nil : state, message].compactMap { $0 }.joined(separator: "   ·   ")
            }
            detail += "\n\n" + (log.isEmpty ? "No delivery events recorded." : log.joined(separator: "\n"))
            detail += "\n\nJob ID    " + item.id
        }
        displayText(item.title, detail: detail, mono: true)
    }

    private func applyFilter() {
        let id = selected?.id
        let words = filter.input.stringValue.split(whereSeparator: \.isWhitespace)
        matches = words.isEmpty ? items : items.filter { item in
            let content = [item.title, item.detail, item.status, item.caption, item.id].joined(separator: " ")
            return words.allSatisfy { content.localizedStandardContains(String($0)) }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            table.reloadData()
        }
        if !matches.isEmpty { select(matches.firstIndex { $0.id == id } ?? 0) }
    }

    private func select(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { matches.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PickerRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let key = NSUserInterfaceItemIdentifier("tool")
        let cell = tableView.makeView(withIdentifier: key, owner: self) as? ToolCell ?? ToolCell()
        cell.identifier = key
        cell.display(matches[row])
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { render() }
    func controlTextDidChange(_ notification: Notification) {
        if page == .list { applyFilter(); render() }
        if isDraft { hint(scheduleHint) }
    }
    func controlTextDidBeginEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField { focusEditor(field) }
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        for field in fields { field.needsDisplay = true }
    }

    @objc func goBack() {
        guard !isMutating else { return }
        if confirming != nil {
            confirming = nil
            render()
            if page == .list { focus(filter.input) }
            else if page == .detail { refresh() }
        } else if page == .detail {
            page = .list
            applyFilter()
            inspected = nil
            render()
            focus(filter.input)
        } else { onBack?() }
    }

    @objc private func selectTime() {
        guard !isBusy, times.indices.contains(presets.selectedSegment) else { return }
        time.input.stringValue = times[presets.selectedSegment]
        focus(time.input)
    }

    @objc private func cancelJob() {
        guard !isBusy else { return }
        if let job = confirming {
            send("cancel-job", ["job_id": job.id, "confirmed": true])
            return
        }
        guard page != .uncertain, let job = selected, job.canCancel else { return }
        confirming = job
        confirmSelected = false
        window?.makeFirstResponder(self)
        display(job)
        render()
    }

    @objc private func choose() {
        guard !isBusy else { return }
        if confirming != nil { goBack(); return }
        switch page {
        case .list:
            guard let item = selected else { return }
            inspected = item
            window?.makeFirstResponder(self)
            page = .detail
            display(item)
            render()
            if route == .jobs { refresh() }
        case .draft:
            guard let targetID, let paneID, !targetID.isEmpty, !paneID.isEmpty else {
                hint("Go back and choose a terminal.", error: true); return
            }
            guard !command.input.stringValue.isEmpty else {
                hint("Enter a command or key.", error: true); focus(command.input); return
            }
            guard !time.input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                hint("Enter a delay or clock time.", error: true); focus(time.input); return
            }
            send("schedule", ["target_id": targetID, "pane_id": paneID, "value": command.input.stringValue,
                              "when": time.input.stringValue])
        default: goBack()
        }
    }

    // Routed from PickerPanel before the standard picker shortcuts. Pass text
    // editing and input-method keys through unchanged, including Cmd+Q/W.
    func shortcut(_ event: NSEvent) -> Bool {
        guard (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.pickerModifiers
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers.isEmpty, event.keyCode == 53 { goBack(); return true }
        if modifiers == .command || modifiers == .control, key == "r" { refresh(); return true }
        if isDraft, modifiers == .command, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { choose() }
            return true
        }
        if confirming != nil, event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
            if !isBusy { confirmSelected.toggle(); render() }
            return true
        }
        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 {
            if !event.isARepeat { accept() }
            return true
        }
        guard confirming == nil else { return false }
        if !isDraft, (modifiers == .command && event.keyCode == 51 || modifiers == .control && key == "x") {
            if !event.isARepeat { cancelJob() }
            return true
        }
        if page == .list {
            if modifiers == .command, key == "f" { focus(filter.input); return true }
            if modifiers == .control, key == "o" { choose(); return true }
            if modifiers == .control, let direction = PickerNavigation.controlMovement(key, editingQuery: !filter.input.stringValue.isEmpty) {
                move(direction); return true
            }
            if modifiers.isEmpty, event.keyCode == 125 || event.keyCode == 126 {
                move(event.keyCode == 125 ? 1 : -1); return true
            }
        } else if !isDraft, modifiers.isEmpty, event.keyCode == 125 || event.keyCode == 126 {
            if event.keyCode == 125 { text.scrollLineDown(nil) } else { text.scrollLineUp(nil) }
            return true
        }
        return false
    }

    private func move(_ step: Int) {
        guard let next = PickerNavigation.nextIndex(current: table.selectedRow, count: matches.count,
                                                     direction: step, isSelectable: { _ in true }) else { return }
        select(next)
    }

    private func accept() {
        guard !isBusy else { return }
        if confirming != nil, confirmSelected { cancelJob() }
        else if isDraft, command.input.currentEditor() != nil, !command.input.stringValue.isEmpty { focus(time.input) }
        else { choose() }
    }

    override func keyDown(with event: NSEvent) {
        if !shortcut(event) { super.keyDown(with: event) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): accept()
        case #selector(NSResponder.cancelOperation(_:)): goBack()
        case #selector(NSResponder.moveDown(_:)) where page == .list: move(1)
        case #selector(NSResponder.moveUp(_:)) where page == .list: move(-1)
        case #selector(NSResponder.insertTab(_:)) where isDraft,
             #selector(NSResponder.insertBacktab(_:)) where isDraft:
            focus(control === command.input ? time.input : command.input)
        default: return false
        }
        return true
    }
}
