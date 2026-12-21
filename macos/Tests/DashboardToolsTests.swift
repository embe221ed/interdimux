import AppKit

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ why: String) throws {
    if !condition() { throw Failure(description: why) }
}

private func descendants(_ view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants($0) }
}

private final class Fixture {
    let window: PickerPanel
    let tools: DashboardToolsView
    var requests: [[String: Any]] = []
    var backs = 0
    var op: String? { requests.last?["operation"] as? String }
    var table: NSTableView { descendants(tools).compactMap { $0 as? NSTableView }.first! }
    var log: String { descendants(tools).compactMap { $0 as? NSTextView }.first { !$0.isEditable }!.string }
    var inputs: [NSTextField] { descendants(tools).compactMap { $0 as? NSTextField }.filter { $0.isEditable } }

    init(_ route: DashboardRoute, width: CGFloat = 1100, height: CGFloat = 860) {
        let visible = NSRect(x: -width, y: 0, width: width, height: height)
        let frame = DashboardToolsView.panelFrame(in: visible, route: route)
        precondition(visible.insetBy(dx: 24, dy: 30).contains(frame))
        window = PickerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        tools = DashboardToolsView(frame: NSRect(origin: .zero, size: frame.size), route: route,
                                   targetID: "tab:1", targetLabel: "This Mac   ›   Workbench   ›   Editor   ›   Build", paneID: "block:1")
        tools.onRequest = { [weak self] fields in self?.requests.append(fields) }
        tools.onBack = { [weak self] in self?.backs += 1 }
        window.onShortcut = { [weak self] event in self?.tools.shortcut(event) ?? false }
        window.contentView = tools
        tools.layoutSubtreeIfNeeded()
        tools.start()
    }
    deinit { window.close() }

    @discardableResult
    func press(_ code: UInt16, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: key,
                                    charactersIgnoringModifiers: key, isARepeat: repeated, keyCode: code)!
        return window.performKeyEquivalent(with: event)
    }

    func reply(_ data: [String: Any]) {
        tools.receive(data.merging(["type": "action_done", "operation": op!]) { old, _ in old })
        tools.layoutSubtreeIfNeeded()
    }

    func edit(_ field: NSTextField, _ text: String) {
        field.stringValue = text
        tools.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    func capture(_ name: String) throws {
        tools.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = tools.bitmapImageRepForCachingDisplay(in: tools.bounds)!
        tools.cacheDisplay(in: tools.bounds, to: bitmap)
        try check(!window.isVisible, "Tools must remain offscreen for fixtures")
        if !table.isHiddenOrHasHiddenAncestor && table.numberOfRows > 0 {
            try check(table.visibleRect.width > 250 && table.view(atColumn: 0, row: table.selectedRow, makeIfNecessary: false) != nil,
                      "Populated list must draw its selected row")
        }
        if CommandLine.arguments.count > 1 {
            let path = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try bitmap.representation(using: .png, properties: [:])!.write(to: path.appendingPathComponent(name + ".png"))
        }
    }
}

@main
struct DashboardToolsTests {
    private static let jobs: [[String: Any]] = [
        ["id": "abc", "command": "cargo test --release", "label": "Workbench / Build", "status": "scheduled", "backend": "rex", "when": "2026-12-19 09:00:00"],
        ["id": "def", "command": "git fetch origin", "label": "Studio / Editor", "status": "scheduled", "backend": "rex", "when": "2026-12-18 17:45:00"],
        ["id": "fff", "command": "npm run dev", "label": "Studio / Frontend", "status": "failed", "error": "The original terminal closed.", "when": "2026-12-17 16:00:00"],
        ["id": "ddd", "command": "C-c", "label": "Release / Logs", "status": "sent", "when": "2026-12-16 12:05:00"],
        ["id": "aa1", "command": "make docs", "label": "Studio / Documentation", "status": "cancelled", "when": "2026-12-12 08:15:00"]
    ]

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try health()
        try jobsWorkflow()
        try schedule()
        print("Native tools passed: Health, scheduling and Undo, jobs, status and cancellation, keyboard and stale replies")
    }

    static func health() throws {
        let f = Fixture(.health)
        try check(f.op == "health" && f.tools.isBusy, "Health must request checks on demand")
        let checks = [
            ["status": "ok", "title": "Rex server", "detail": "Connected · API revision 31"],
            ["status": "ok", "title": "Mac app", "detail": "Connected to the local Rex server"],
            ["status": "ok", "title": "Workspace", "detail": "3 local sessions"],
            ["status": "ok", "title": "Temporary files", "detail": "Created and removed a test file"],
            ["status": "ok", "title": "Picker settings", "detail": "No configuration issues found"],
            ["status": "warning", "title": "Terminal picker", "detail": "The terminal picker needs fzf 0.74 or newer."]
        ]
        f.reply(["checks": checks])
        try check(f.table.numberOfRows == checks.count && f.table.selectedRow == 0, "Checks missing")
        try f.capture("health")
        f.edit(f.inputs[0], "picker warning")
        try check(f.table.numberOfRows == 1, "Health search must match status and name")
        f.press(36, "\r")
        try check(f.log.contains("fzf") && f.requests.count == 1, "Health detail reloaded or lost report text")
        f.press(53)
        f.press(15, "r", .command)
        try check(f.requests.count == 2 && f.op == "health", "Cmd+R should recheck health")
        f.reply(["checks": checks])
        try check(f.table.numberOfRows == 1, "Refresh must preserve filters")
        f.press(53)
        try check(f.backs == 1, "Escape should return to dashboard")
    }

    static func jobsWorkflow() throws {
        let f = Fixture(.jobs)
        f.reply(["jobs": jobs])
        try f.capture("jobs")
        f.press(125)
        try check(f.table.selectedRow == 1, "Arrow key in search should select a job")
        f.press(15, "r", .control)
        f.reply(["jobs": Array(jobs.reversed())])
        try check(f.table.selectedRow == 3, "Refresh must preserve job identity")
        f.press(31, "o", .control)
        try check(f.op == "job-output" && f.requests.last?["job_id"] as? String == "def", "Inspecting the wrong job")
        f.reply(["job_id": "def", "job": jobs[1],
                 "output": #"{"time":1797408801,"message":"scheduled","status":"scheduled"}"# + "\nSecond log line"])
        try check(f.log.contains("Second log line") && !f.log.contains("{"), "Expected readable delivery history")
        try f.capture("job-output")
        f.press(7, "x", .control)
        try f.capture("cancel-job")
        let count = f.requests.count
        f.press(36, "\r")
        try check(f.requests.count == count + 1 && f.op == "job-output", "Return should keep the scheduled job")
        f.reply(["job": jobs[1], "job_id": "def", "output": "ready"])
        f.press(53)
        f.press(51, "", .command)
        f.press(53)
        try check(f.op == "job-output", "Escape should keep the scheduled job")
        f.press(51, "", .command)
        f.press(48, "\t")
        f.press(36, "\r")
        try check(f.tools.isMutating && f.op == "cancel-job" && f.requests.last?["job_id"] as? String == "def" &&
                  f.requests.last?["confirmed"] as? Bool == true, "Only confirm the selected pending job")
        f.press(36, "\r")
        f.press(53)
        try check(f.backs == 0 && f.requests.count == count + 2, "A pending cancellation must not replay or close")
        var cancelled = jobs
        cancelled[1]["status"] = "cancelled"
        f.reply(["job_id": "def", "job": cancelled[1], "jobs": cancelled])
        f.press(7, "x", .control)
        f.press(36, "\r")
        try check(f.op == "job-output", "Completed jobs should only allow inspection")
        f.reply(["job_id": "abc", "job": jobs[0], "output": "wrong job"])
        try check(!f.log.contains("wrong job"), "Mismatched log must not be shown")
        f.press(15, "r", .command)
        f.press(53)
        f.reply(["job_id": "def", "job": jobs[1], "output": "late job"])
        try check(!f.log.contains("late job") && f.backs == 0 && !f.table.isHiddenOrHasHiddenAncestor,
                  "A late response must leave the list visible after Escape")
        let empty = Fixture(.jobs, width: 568, height: 480)
        empty.reply(["jobs": []])
        try empty.capture("empty-jobs")
        empty.press(36, "\r")
        try check(empty.requests.count == 1, "An empty list cannot dispatch an operation")
    }

    static func schedule() throws {
        let f = Fixture(.schedule)
        try check(f.requests.isEmpty && f.tools.isDraft, "No job records should be loaded while drafting")
        let command = f.inputs[1], time = f.inputs[2]
        let value = #"printf "a -- b" && cargo test --release "#
        f.press(36, "\r")
        try check(f.requests.isEmpty, "Do not schedule an empty command")
        f.edit(command, value)
        f.press(36, "\r")
        try check(time.currentEditor() != nil && f.requests.isEmpty, "Return should move from command to time")
        try f.capture("schedule")
        f.edit(time, "invalid")
        f.press(36, "\r")
        try check(f.op == "schedule" && f.requests.last?["target_id"] as? String == "tab:1"
                  && f.requests.last?["pane_id"] as? String == "block:1"
                  && f.requests.last?["value"] as? String == value, "Incorrect command bytes or exact target")
        f.reply(["type": "error", "message": "Enter a delay or a clock time."])
        try check(f.tools.isDraft && command.stringValue == value && time.stringValue == "invalid", "An error must preserve both inputs")
        f.edit(time, "09:00 tomorrow")
        f.press(36, "\r")
        f.press(36, "\r")
        try check(f.requests.count == 2 && f.tools.isMutating, "Schedule must not be replayed")
        f.reply(["job": jobs[0]])
        try f.capture("scheduled")
        f.press(51, "", .command)
        f.press(48, "\t")
        f.press(36, "\r")
        try check(f.op == "cancel-job" && f.requests.last?["job_id"] as? String == "abc", "Undo must use the exact receipt ID")
        f.tools.showError("Disconnected")
        try check(f.log.contains("Check Jobs") && !f.tools.isMutating, "An unknown cancellation must be verified")
        f.press(51, "", .command)
        f.press(36, "\r")
        try check(f.requests.count == 3 && f.backs == 1, "No replay after an unknown outcome")
        let other = Fixture(.schedule, width: 568, height: 480)
        let field = other.inputs[1]
        let editor = field.currentEditor() as! NSTextView
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        other.press(36, "\r", .command)
        try check(other.requests.isEmpty, "Composition must own Return")
        editor.unmarkText()
        other.edit(field, "C-c")
        other.press(36, "\r", .command)
        try check(other.requests.count == 1 && other.requests.last?["value"] as? String == "C-c",
                  "Cmd+Return should schedule from the command field")
        other.tools.showError("Disconnected")
        other.press(36, "\r")
        try check(other.backs == 1 && other.requests.count == 1, "Never replay a schedule request after helper loss")
    }
}
