import AppKit

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}

private final class ReusedRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var items: [PickerItem] = []
    var cells: [Int: PickerCell] = [:]
    weak var picker: PickerView?
    let tree = PickerTreePosition(depth: 0, ancestorContinuations: [], hasNextSibling: false, hasChildren: false)
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = cells[row] ?? PickerCell()
        cells[row] = cell
        cell.configure(items[row], tree: tree, separatesGroup: false)
        picker?.applyShortcut(to: cell, row: row)
        return cell
    }
}

@main
struct PickerCellTests {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private static func run() throws {
        // Keep the last phase visible in CI if the process watchdog fires.
        func phase(_ name: String) {
            print("Checking \(name)")
            fflush(stdout)
        }
        phase("picker cell reuse")
        NSApplication.shared.setActivationPolicy(.prohibited)
        var value: [String: Any] = [
            "id": "s1/t1/p1", "kind": "pane", "title": "Review terminal rendering",
            "name": "review", "path": "/workspace/東京/project", "subtitle": "codex",
            "agent_state": "working", "attention": false
        ]
        var item = PickerItem(value)!
        var tree = PickerTreePosition(depth: 2, ancestorContinuations: [0], hasNextSibling: true, hasChildren: false)
        let cell = PickerCell(frame: NSRect(x: 0, y: 0, width: 680, height: 38))
        cell.configure(item, tree: tree, separatesGroup: false)
        cell.layout()
        try check(cell.primary.stringValue == "review  ·  Review terminal rendering", "Pane identity and conversation detail missing")
        try check(cell.path.stringValue == "/workspace/東京/project", "Path missing")

        try check(!cell.configure(item, tree: tree, separatesGroup: false), "Identical row should reuse its configuration")

        value["title"] = "Explain grapheme handling 👩🏽‍💻"
        item = PickerItem(value)!
        try check(cell.configure(item, tree: tree, separatesGroup: false), "Changed title must reconfigure")
        try check(cell.primary.stringValue.contains("Explain grapheme handling 👩🏽‍💻"),
                  "Changed conversation title did not invalidate the cell")

        value["path"] = "/workspace/another/long/directory/終点"
        item = PickerItem(value)!
        try check(cell.configure(item, tree: tree, separatesGroup: false), "Changed path must reconfigure")
        try check(cell.path.stringValue == value["path"] as? String,
                  "Changed path did not invalidate the cell")
        try check(cell.path.lineBreakMode == .byTruncatingHead, "Paths must preserve their suffix when clipped")

        value["agent_state"] = "approve"
        value["attention"] = true
        item = PickerItem(value)!
        try check(cell.configure(item, tree: tree, separatesGroup: false), "Changed attention must reconfigure")
        try check(cell.kind.stringValue == "Approval", "Blocked state was hidden by the cache")
        cell.layout()
        try check(cell.kind.cellSize.width <= cell.textFrames.kind.width, "Approval label must fit in the state badge")
        try check(cell.accessibilityLabel()?.contains("needs approval") == true,
                  "Changed attention state must update accessibility")

        value["agent_state"] = "done"
        value["attention"] = false
        value["current"] = true
        item = PickerItem(value)!
        try check(cell.configure(item, tree: tree, separatesGroup: false), "Resolved attention/current state must reconfigure")
        try check(cell.kind.stringValue == "Current" && cell.isCurrent,
                  "Resolved attention/current state was hidden by the cache")

        tree = PickerTreePosition(depth: 1, ancestorContinuations: [], hasNextSibling: false, hasChildren: false)
        try check(cell.configure(item, tree: tree, separatesGroup: false), "A changed tree position must invalidate branches and identity placement")
        cell.layout()
        try check(cell.textFrames.title.minX == 73, "A cached cell retained its old indentation")

        try check(cell.configure(item, tree: tree, separatesGroup: true), "A changed group divider must invalidate drawing")

        // Width is deliberately not part of the data cache: AppKit lays out a
        // resized cell without rebuilding its unchanged attributed text.
        cell.setFrameSize(NSSize(width: 440, height: 38))
        cell.layout()
        let expected = PickerGeometry.rowFrames(width: 440, depth: 1, badge: true)
        try check(cell.textFrames.title == expected.title && cell.textFrames.path == expected.path,
                  "The configuration cache prevented responsive layout")
        try check(cell.subviews.count == 1, "Text fields and the current marker should not allocate per-row view hierarchies")
        let create = PickerItem(["id": "create:project", "kind": "create", "title": "Create session ‘project’", "path": "/workspace/project"])!
        cell.configure(create, tree: tree, separatesGroup: false)
        try check(cell.symbol.image != nil && cell.kind.stringValue.isEmpty, "A Create row has a plus icon and already names its action")
        let remote = PickerItem(["id": "remote:devbox:project", "kind": "session", "title": "project",
                                 "host": "devbox", "session_id": "session:project", "stale": true])!
        tree = PickerTreePosition(depth: 0, ancestorContinuations: [], hasNextSibling: false, hasChildren: true)
        cell.configure(remote, tree: tree, separatesGroup: false)
        try check(cell.primary.stringValue == "project" && cell.kind.stringValue == "Cached"
                  && cell.path.stringValue == "devbox"
                  && cell.accessibilityLabel()?.contains("host devbox (cached)") == true,
                  "A remote session must identify its host and whether its listing came from cache")
        let hover: NSViewToolTipOwner = cell
        func hoverText() -> String { hover.view(cell, stringForToolTip: 0, point: .zero, userData: nil) }
        try check(hoverText().contains("devbox (cached)"), "The native hover callback should identify a cached remote host")
        let remotePane = PickerItem(["id": "remote:devbox:project/pane", "kind": "pane", "name": "codex",
                                     "host": "devbox", "title": "Review remote programs"])!
        cell.configure(remotePane, tree: tree, separatesGroup: false)
        try check(cell.primary.stringValue == "codex  ·  Review remote programs" && cell.path.stringValue == "devbox"
                  && cell.accessibilityLabel()?.contains("Review remote programs") == true,
                  "The remote host should appear alongside the terminal title")
        let remoteTab = PickerItem(["id": "remote:devbox:project/tab", "kind": "window", "title": "codex",
                                    "host": "devbox", "combined": true, "detail": "Review remote programs"])!
        cell.configure(remoteTab, tree: tree, separatesGroup: false)
        try check(cell.primary.stringValue == "codex  ·  Review remote programs" && cell.path.stringValue == "devbox",
                  "A combined remote tab should retain the terminal title")
        tree = PickerTreePosition(depth: 1, ancestorContinuations: [], hasNextSibling: false, hasChildren: false)
        cell.configure(remoteTab, tree: tree, separatesGroup: false)
        try check(cell.path.stringValue.isEmpty && cell.kind.stringValue.isEmpty
                  && cell.accessibilityLabel()?.contains("host devbox") == true,
                  "A descendant should inherit the host without repeating it visually")
        let folder = PickerItem(["id": "recent/project", "kind": "directory", "title": "project",
                                 "path": "/workspace/clients/acme/project"])!
        cell.configure(folder, tree: tree, separatesGroup: false)
        try check(cell.path.stringValue == "/workspace/clients/acme" && cell.accessibilityLabel()?.contains(folder.path) == true,
                  "Project rows should show their parent path, with the complete path available to VoiceOver")
        try check(hoverText().contains(folder.path) && !hoverText().contains("devbox"),
                  "Hovering a reused row must show the current target's full path")
        let alias = PickerItem(["id": "recent/nickname", "kind": "directory", "title": "Personal",
                                "path": "/workspace/project"])!
        cell.configure(alias, tree: tree, separatesGroup: false)
        try check(cell.path.stringValue == alias.path, "A project alias must retain the actual folder name")
        weak var detached: PickerCell?
        autoreleasepool {
            let temporary = PickerCell(frame: NSRect(x: 0, y: 0, width: 440, height: 38))
            temporary.layout()
            detached = temporary
        }
        try check(detached == nil, "Tooltip tracking should release its cell with the view hierarchy")
        phase("host filters")
        try hostFilters()
        phase("table transitions")
        try countTransitions()
        phase("match highlights")
        try matchHighlights()
        phase("cached text rendering")
        try cachedText()
        print("Picker cell checks passed: reuse, highlighted matches, title/path/status freshness, tree branches, resize")
    }

    private static func matchHighlights() throws {
        let tree = PickerTreePosition(depth: 0, ancestorContinuations: [], hasNextSibling: false, hasChildren: false)
        let cell = PickerCell()
        func hits(_ field: NSTextFieldCell) -> [NSRange] {
            let text = field.attributedStringValue
            var result: [NSRange] = []
            text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                if (value as? NSColor) == Palette.match { result.append(range) }
            }
            return result
        }
        func font(_ field: NSTextFieldCell, _ i: Int) -> NSFont {
            field.attributedStringValue.attribute(.font, at: i, effectiveRange: nil) as! NSFont
        }
        let data = Data(#"{"id":"p","kind":"pane","name":"dev","title":"👩🏽‍💻 test","path":"/tmp/東京","matches":{"name":[0,1,2,1],"title":[0,7,9,2],"path":[5,2]}}"#.utf8)
        var pane = PickerItem(try JSONSerialization.jsonObject(with: data) as! [String: Any])!
        cell.configure(pane, tree: tree, separatesGroup: false)
        let label = cell.accessibilityLabel()
        try check(hits(cell.primary) == [NSMakeRange(0, 1), NSMakeRange(2, 1), NSMakeRange(8, 7), NSMakeRange(17, 2)],
                  "Pane and title hits must use their own UTF-16 offsets, skipping the separator")
        try check(hits(cell.path) == [NSMakeRange(5, 2)] && cell.path.alignment == .right
                  && cell.path.lineBreakMode == .byTruncatingHead, "Path match changed truncation or alignment")
        try check(font(cell.primary, 0) == NSFont.systemFont(ofSize: 13.5, weight: .semibold)
                  && font(cell.primary, 1) == NSFont.systemFont(ofSize: 13.5)
                  && font(cell.path, 5) == NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                  "Emphasis must preserve each field’s typeface and size")
        try check(!cell.configure(pane, tree: tree, separatesGroup: false), "Identical spans should reuse cached text")
        try check(pane.clearMatches() && !pane.clearMatches() && cell.configure(pane, tree: tree, separatesGroup: false)
                  && hits(cell.primary).isEmpty && hits(cell.path).isEmpty && cell.accessibilityLabel() == label,
                  "Clearing a query must remove only the styling")

        let tab = PickerItem(["id": "t", "kind": "window", "title": "tab", "combined": true, "detail": "build",
                              "host": "dev", "subtitle": "Test Mac", "path": "/tmp",
                              "matches": ["title": [1, 1], "detail": [2, 2], "path": [0, 1], "subtitle": [5, 3]]])!
        cell.configure(tab, tree: tree, separatesGroup: false)
        try check(hits(cell.primary) == [NSMakeRange(1, 1), NSMakeRange(10, 2)] && hits(cell.path) == [NSMakeRange(5, 3)]
                  && font(cell.path, 5) == NSFont.systemFont(ofSize: 12, weight: .semibold),
                  "Combined rows must emphasize tab, command and displayed host independently")
        let folder = PickerItem(["id": "d", "kind": "directory", "title": "repo", "path": "/🍏/acme/repo",
                                 "matches": ["path": [1, 2, 6, 5], "title": [3, 1]]])!
        cell.configure(folder, tree: tree, separatesGroup: false)
        try check(hits(cell.primary) == [NSMakeRange(0, 2), NSMakeRange(3, 1)] && cell.path.stringValue == "/🍏/acme"
                  && hits(cell.path) == [NSMakeRange(1, 2), NSMakeRange(6, 2)],
                  "Project path ranges across the final slash must split between identity and parent")
        var project: [String: Any] = ["id": "d", "kind": "directory", "title": "repo", "path": folder.path,
                                      "matches": ["path": [1, 2, 6, 5]]]
        cell.configure(PickerItem(project)!, tree: tree, separatesGroup: false)
        try check(hits(cell.primary) == [NSMakeRange(0, 2)], "Reusing a path lost its projected basename hits")
        project["title"] = "Work"
        cell.configure(PickerItem(project)!, tree: tree, separatesGroup: false)
        try check(hits(cell.primary).isEmpty && hits(cell.path) == [NSMakeRange(1, 2), NSMakeRange(6, 5)]
                  && cell.path.stringValue == folder.path, "A new alias must invalidate the previous basename projection")
        let unicode = PickerItem(["id": "d", "kind": "directory", "title": "café", "path": "/cafe\u{301}",
                                  "matches": ["path": [0, 1, 4, 2]]])!
        cell.configure(unicode, tree: tree, separatesGroup: false)
        try check(hits(cell.primary) == [NSMakeRange(3, 1)] && hits(cell.path) == [NSMakeRange(0, 1)],
                  "Root projects should retain the slash and map normalized filenames to whole characters")
        let alias = PickerItem(["id": "d", "kind": "directory", "title": "Work", "path": "/🍏/acme/repo",
                                "matches": ["path": [9, 4]]])!
        cell.configure(alias, tree: tree, separatesGroup: false)
        try check(hits(cell.primary).isEmpty && hits(cell.path) == [NSMakeRange(9, 4)], "Alias inherited a hidden name match")

        var session: [String: Any] = ["id": "s", "kind": "session", "title": "👩🏽‍💻go", "path": "/path",
                                      "matches": ["title": [-1, 1, 0, 1, 1, Int.max, Int.max, 1, 0, 0, 7, 2],
                                                  "path": [1, 1, 1]]]
        cell.configure(PickerItem(session)!, tree: tree, separatesGroup: false)
        try check(hits(cell.primary) == [NSMakeRange(7, 2)] && hits(cell.path).isEmpty
                  && font(cell.primary, 7) == NSFont.systemFont(ofSize: 14, weight: .bold),
                  "Negative, split-grapheme, overflowing, empty and unpaired ranges must be harmless")
        session["context_only"] = true
        cell.configure(PickerItem(session)!, tree: tree, separatesGroup: false)
        try check(hits(cell.primary).isEmpty && cell.alphaValue == 0.9 && cell.primary.textColor == Palette.secondary,
                  "Unmatched parents must retain their dimmed appearance")
    }

    private static func cachedText() throws {
        let frame = NSRect(x: 0, y: 0, width: 900, height: 38)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let palette = [Palette.background, Palette.text, Palette.accent].map { $0.usingColorSpace(.sRGB)! }
        defer {
            Palette.apply(background: palette[0], foreground: palette[1], accent: palette[2])
            window.close()
        }
        let tree = PickerTreePosition(depth: 0, ancestorContinuations: [], hasNextSibling: false, hasChildren: false)
        var row: [String: Any] = ["id": "test", "kind": "pane", "name": "build",
                                  "title": String(repeating: "東京 👩🏽‍💻 test ", count: 8),
                                  "path": String(repeating: "/長い/path", count: 9)]
        let cell = PickerCell(frame: frame)
        window.contentView!.addSubview(cell)
        func bitmap(_ width: CGFloat, reset: Bool = false) -> Data {
            if reset {
                cell.configure(PickerItem(["id": "other", "kind": "pane", "title": "other"])!,
                               tree: tree, separatesGroup: false)
            }
            cell.setFrameSize(NSSize(width: width, height: 38))
            cell.configure(PickerItem(row)!, tree: tree, separatesGroup: false)
            cell.layoutSubtreeIfNeeded()
            let image = cell.bitmapImageRepForCachingDisplay(in: cell.bounds)!
            cell.cacheDisplay(in: cell.bounds, to: image)
            return image.representation(using: .png, properties: [:])!
        }
        let plain = bitmap(900)
        row["matches"] = ["name": [0, 2], "title": [0, 2], "path": [68, 4]]
        let first = bitmap(900)
        let cachedPath = cell.pathLine
        row["matches"] = ["name": [2, 2], "title": [11, 4], "path": [68, 4]]
        let movedTitle = bitmap(900)
        try check(first != movedTitle && cachedPath != nil && cachedPath === cell.pathLine,
                  "A change to title hits must preserve the shaped path")
        row["matches"] = ["name": [2, 2], "title": [11, 4], "path": [64, 3]]
        let wide = bitmap(900)
        try check(plain != first && movedTitle != wide && cachedPath !== cell.pathLine && bitmap(900, reset: true) == wide,
                  "Moving only path highlights must invalidate the cached path")
        try check(bitmap(510) == bitmap(510, reset: true) && bitmap(900) == wide,
                  "Resizing changed the cached Unicode title or path compared to a fresh layout")
        Palette.apply(background: .white, foreground: .black, accent: .blue)
        let light = bitmap(900)
        try check(light != wide && light == bitmap(900, reset: true),
                  "Cached row text must use the current palette")
    }

    private static func hostFilters() throws {
        for (text, host, rest) in [
            ("l: api", PickerHostFilter.local, "api"), (" r:api", .remote, "api"),
            ("h:build go", .named("build"), "go"), ("h:'Test Lab'  run", .named("Test Lab"), "run"),
            ("h:\"東京 Mac\" cargo", .named("東京 Mac"), "cargo"), ("h:  path", .remote, "path"),
            ("r:/src", .all, "r:/src"), ("l:\\path", .all, "l:\\path"), ("a h:dev", .all, "a h:dev")
        ] {
            let parsed = PickerHostFilter.split(text)
            try check(parsed.filter == host && parsed.text == rest, "Host prefix changed the literal query \(text)")
        }
        for label in ["Build Mac", "東京", "It's a host", "A \"quoted\" machine", "/data"] {
            let host = PickerHostFilter.named(label)
            try check(host.prefix.map { PickerHostFilter.split($0).filter } == host,
                      "Host selector must round trip \(label)")
        }
        let view = PickerView(frame: NSRect(x: 0, y: 0, width: 1080, height: 760))
        view.hosts = ["Build Mac", "lab"]
        view.search.stringValue = "h:\"build mac\" cargo"
        view.layoutSubtreeIfNeeded()
        let menu = view.filterMenu(target: view, action: #selector(NSResponder.cancelOperation(_:)), allowProjects: true)
        let hosts = menu.item(withTitle: "Host")?.submenu
        try check(hosts?.item(withTitle: "Build Mac")?.state == .on && menu.item(withTitle: "Tabs")?.keyEquivalent == "3",
                  "The on-demand menu must show the current host and scope keys")
        try check(view.scroll.frame.width == 1080 && view.scroll.frame.height > 620,
                  "Search must use all space below the header without a sidebar")
        view.hosts = ["lab"]
        let updated = view.filterMenu(target: view, action: #selector(NSResponder.cancelOperation(_:)), allowProjects: false)
        try check(updated.item(withTitle: "Host")?.submenu?.items.allSatisfy { $0.state == .off } == true
                  && updated.item(withTitle: "Projects") == nil && view.search.stringValue == "h:\"build mac\" cargo",
                  "A removed host must not silently broaden the active filter")
        view.setFrameSize(NSSize(width: 720, height: 620))
        view.layoutSubtreeIfNeeded()
        try check(view.scroll.frame.width == 720 && view.scroll.frame.height > 480,
                  "Compact navigation should retain the full width and height")
        view.setDirectoryVisible(true)
        let projects = view.filterMenu(target: view, action: #selector(NSResponder.cancelOperation(_:)), allowProjects: true)
        try check(projects.item(withTitle: "Host") == nil, "Host filters must stay out of project search")
    }

    private static func countTransitions() throws {
        let frame = NSRect(x: 0, y: 0, width: 720, height: 620)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = PickerView(frame: frame)
        let rows = ReusedRows()
        rows.picker = view
        window.contentView = view
        view.table.dataSource = rows
        view.table.delegate = rows
        view.setDirectoryVisible(true)
        view.emptyTitle.stringValue = "No matching projects"
        view.emptyDetail.stringValue = "Try Deep search or open another folder with ⌘O."
        for preview in [true, false, true, false] {
            view.setPreviewVisible(preview)
            view.layoutSubtreeIfNeeded()
            let message = view.empty.convert(view.empty.bounds, to: view)
            let list = view.scroll.convert(view.scroll.bounds, to: view)
            try check(message.height > 0 && list.contains(message)
                      && abs(message.midX - list.midX) < 1 && abs(message.midY - list.midY) < 1,
                      "Empty state must stay centered within the results list. Message \(message), list \(list)")
        }
        view.empty.isHidden = true
        try check(view.search.accessibilityLabel() == "Search projects", "Projects search must identify its scope")
        try check(view.search.toolTip?.contains("h:") == false && view.search.accessibilityHelp()?.contains("folder") == true,
                  "Projects search must explain folder navigation instead of offering host filters")
        view.setDashboardRoute("Move tab")
        try check(!view.dashboardButton.isHidden && view.search.placeholderAttributedString?.string.contains("Move tab") == true,
                  "Target search must show its action and a return control")
        view.setDashboardRoute(nil)
        try check(view.dashboardButton.isHidden && view.search.accessibilityLabel() == "Search projects",
                  "Returning from a dashboard action must restore the active search scope")
        view.setDirectoryVisible(false)
        try check(view.search.accessibilityLabel() == "Search sessions, tabs, panes and projects",
                  "Workspace search retained the project prompt")
        try check(["r:", "l:", "h:NAME", "Tab"].allSatisfy { view.search.toolTip?.contains($0) == true }
                  && view.search.toolTip == view.search.accessibilityHelp(), "Host filters need discoverable help outside Projects")
        view.setSelectionHint(kind: "session")
        let hints = view.subviews.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == "selectionHint" }
        try check(window.makeFirstResponder(view.table) && hints?.stringValue.contains("Tree") == true,
                  "Focusing the general results table should reveal horizontal tree navigation")
        try check(window.makeFirstResponder(view.search) && hints?.stringValue.isEmpty == true,
                  "Returning to search should hide tree navigation")
        view.setSelectionHint(kind: "directory")
        try check(hints?.stringValue.contains("↩ Open project") == true, "All-scope project must describe Enter")
        view.layoutSubtreeIfNeeded()
        try check(hints!.fittingSize.width <= hints!.frame.width, "The project hint must fit a compact footer")
        view.setSelectionHint(kind: "create")
        try check(hints?.stringValue == "↩ Create", "Creation must not advertise switching")
        view.setSelectionHint(kind: "pane", swapping: true)
        try check(hints?.stringValue.contains("↩ Swap") == true, "A swap must describe its destination action")
        view.setSelectionHint(kind: nil)
        try check(hints?.stringValue.isEmpty == true, "No action should be advertised without a selection")
        view.setSelectionHint(kind: "window")
        try check(hints?.stringValue.isEmpty == true, "Normal selection should have a quiet footer")
        view.layoutSubtreeIfNeeded()
        for (generation, count) in [100, 7, 70, 0, 12, 12, 1].enumerated() {
            let previousCount = rows.items.count
            rows.items = (0..<count).map { index in
                let target = generation.isMultiple(of: 2) ? index : count - index - 1
                return PickerItem(["id": "target-\(generation)-\(target)", "kind": "pane",
                                   "title": "Target \(generation)/\(target)", "path": "/workspace/\(generation)/\(target)"])!
            }
            if previousCount != count { PickerTableUpdate.noteRowCountChange(view.table, fade: false) }
            for index in rows.items.indices {
                (view.table.view(atColumn: 0, row: index, makeIfNecessary: false) as? PickerCell)?.configure(rows.items[index], tree: rows.tree, separatesGroup: false)
            }
            if count > 0 {
                view.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                view.table.scrollRowToVisible(0)
            }
            view.layoutSubtreeIfNeeded()
            try check(view.table.numberOfRows == count, "Native table retained the wrong row count")
            let visible = view.table.rows(in: view.table.visibleRect)
            for index in visible.location..<NSMaxRange(visible) where index < count {
                guard let shown = view.table.view(atColumn: 0, row: index, makeIfNecessary: true) as? PickerCell else {
                    throw TestFailure(description: "Missing visible row \(index)")
                }
                try check(shown.primary.stringValue == rows.items[index].title && shown.path.stringValue == rows.items[index].path,
                          "A count/ranking change retained another target's visible metadata")
                let rect = view.table.rect(ofRow: index)
                let hit = view.table.row(at: NSPoint(x: rect.midX, y: rect.midY))
                try check(hit == index && rows.items[hit].title == shown.primary.stringValue,
                          "Hit-tested row target differs from the displayed target")
            }
            if generation == 0 {
                let screen = NSRect(x: 0, y: 0, width: 1512, height: 919)
                for directory in [false, true] {
                    view.setDirectoryVisible(directory)
                    window.setContentSize(PickerGeometry.panelFrame(in: screen, directory: directory).size)
                    view.layoutSubtreeIfNeeded()
                    let viewport = view.table.visibleRect
                    try check(viewport.width == 1020 && viewport.minY == 0
                              && viewport.maxY == view.table.rect(ofRow: 16).maxY,
                              "Expected 17 whole rows in \(viewport), projects: \(directory)")
                }
                window.setContentSize(frame.size)
                view.layoutSubtreeIfNeeded()
                view.rowShortcuts = [0: 1, 1: 2, 8: 9]
                let first = rows.cells[0]!, second = rows.cells[1]!
                try check(first.rowShortcut == "⌃1" && second.rowShortcut == "⌃2" && rows.cells[8]?.rowShortcut == "⌃9",
                          "Visible cells did not receive their keyboard shortcuts")
                try check(first.accessibilityHelp()?.contains("Control 1") == true,
                          "The active shortcut must be available to VoiceOver")
                let frames = first.textFrames
                view.shortcutModifier = .option
                try check(first.rowShortcut == "⌥1" && first.accessibilityHelp()?.contains("Option 1") == true,
                          "Changing the shortcut modifier must update visible reused cells")
                view.rowShortcuts = [1: 1, 2: 2]
                try check(first.rowShortcut == nil && second.rowShortcut == "⌥1" && rows.cells[8]?.rowShortcut == nil,
                          "Renumbering must clear old slots without rebuilding the table")
                try check(first.textFrames.title == frames.title && first.textFrames.path == frames.path
                          && first.subviews.count == 1, "Badge changes must not relayout rows or allocate extra views")
                let context = PickerItem(["id": "context", "kind": "session", "context_only": true])!
                second.configure(context, tree: rows.tree, separatesGroup: false)
                view.applyShortcut(to: second, row: 1)
                try check(second.rowShortcut == nil, "A reused context-only parent must not advertise a shortcut")
                var scrollChanges = 0
                view.onVisibleRowsChanged = { [weak view] in
                    scrollChanges += 1
                    view?.rowShortcuts = [50: 1]
                }
                view.table.scrollRowToVisible(50)
                view.layoutSubtreeIfNeeded()
                try check(scrollChanges > 0 && rows.cells[50]?.rowShortcut == "⌥1",
                          "Scrolling must renumber newly visible rows")
                view.onVisibleRowsChanged = nil
                view.table.scrollRowToVisible(0)
                view.layoutSubtreeIfNeeded()
            } else if generation == 1 {
                view.rowShortcuts = [:] // Stale badge coordinates beyond the shrunk table are harmless.
            }
        }
        print("Native table transition checks passed: 0/100/7/70/0/12/12/1, reranking, hit-tested target identity")
    }
}
