import AppKit

private final class FixtureRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let items: [PickerItem]
    let tree: [PickerTreePosition]
    weak var picker: PickerView?

    init(_ items: [PickerItem]) {
        self.items = items
        tree = PickerTreeLayout.positions(for: items)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PickerRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("fixture-cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? PickerCell ?? PickerCell()
        cell.identifier = identifier
        cell.configure(items[row], tree: tree[row], separatesGroup: row > 0 && tree[row].depth == 0)
        picker?.applyShortcut(to: cell, row: row)
        return cell
    }
}

private struct Scenario {
    let name: String
    let size: NSSize
    let projects: Bool
    let preview: Bool
    var empty = false
    var light = false
    var search: [String: Any]?
}

@main
struct RenderFixture {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            throw NSError(domain: "RenderFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected fixture JSON and output directory"])
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as! [String: Any]
        let values = json["rows"] as! [[String: Any]]
        let items = values.compactMap(PickerItem.init)
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let wide = PickerGeometry.panelFrame(in: screen, rows: items.count).size
        let projects = items.filter { $0.kind == "directory" }
        let projectSize = PickerGeometry.panelFrame(in: screen, rows: projects.count, directory: true).size
        let previewSize = PickerGeometry.panelFrame(in: screen, preview: true).size
        let narrow = NSSize(width: 720, height: 620)
        let darkPalette = (Palette.background.usingColorSpace(.sRGB)!, Palette.text.usingColorSpace(.sRGB)!, Palette.accent.usingColorSpace(.sRGB)!)
        let lightPalette = (NSColor(srgbRed: 0.98, green: 0.97, blue: 0.94, alpha: 1),
                            NSColor(srgbRed: 0.15, green: 0.16, blue: 0.17, alpha: 1),
                            NSColor(srgbRed: 0.60, green: 0.24, blue: 0.08, alpha: 1))
        var scenarios = [
            Scenario(name: "wide-tree", size: wide, projects: false, preview: false),
            Scenario(name: "wide-tree-preview", size: previewSize, projects: false, preview: true),
            Scenario(name: "wide-projects", size: projectSize, projects: true, preview: false),
            Scenario(name: "wide-projects-preview", size: previewSize, projects: true, preview: true),
            Scenario(name: "narrow-tree-preview", size: narrow, projects: false, preview: true),
            Scenario(name: "narrow-projects-preview", size: narrow, projects: true, preview: true),
            Scenario(name: "narrow-empty-preview", size: narrow, projects: true, preview: true, empty: true),
            Scenario(name: "wide-tree-light", size: wide, projects: false, preview: false, light: true)
        ]
        if let searches = json["searches"] as? [String: [String: Any]] {
            for name in ["quick-jump", "match-path", "match-unicode"] {
                guard let response = searches[name], let rows = response["rows"] as? [[String: Any]] else { continue }
                let size = PickerGeometry.panelFrame(in: screen, rows: rows.count).size
                for light in [false, true] {
                    scenarios.append(Scenario(name: light ? name + "-light" : name, size: size, projects: false,
                                              preview: false, light: light, search: response))
                }
            }
        } else {
            // Keep the original static sample available without a compiled helper.
            var branch = values.filter { ["session:remote", "window:release"].contains($0["id"] as? String ?? "") }
            if branch.count == 2, branch.last?["title"] as? String == "Publish packages" {
                branch[0]["context_only"] = true
                let size = PickerGeometry.panelFrame(in: screen, rows: branch.count).size
                scenarios.append(Scenario(name: "quick-jump", size: size, projects: false, preview: false,
                                          search: ["query": "pblsh", "matched": 1, "total": items.count, "rows": branch]))
            }
        }
        for scenario in scenarios {
            let search = scenario.search
            let results = (search?["rows"] as? [[String: Any]])?.compactMap(PickerItem.init)
            let rows = FixtureRows(results ?? (scenario.empty ? [] : scenario.projects ? projects : items))
            let frame = NSRect(origin: .zero, size: scenario.size)
            // No orderFront, activation or app run loop: bitmap rendering uses
            // the same AppKit view tree without presenting a desktop window.
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scenario.light ? .aqua : .darkAqua)
            let (background, foreground, accent) = scenario.light ? lightPalette : darkPalette
            Palette.apply(background: background, foreground: foreground, accent: accent)
            let content = PickerView(frame: frame)
            rows.picker = content
            window.contentView = content
            content.table.dataSource = rows
            content.table.delegate = rows
            content.empty.isHidden = !scenario.empty
            content.emptyTitle.stringValue = "No matching projects"
            content.emptyDetail.stringValue = "Try Deep search or open another folder with ⌘O."
            content.search.stringValue = search?["query"] as? String ?? (scenario.empty ? "not-a-real-project" : "")
            content.clear.isHidden = content.search.stringValue.isEmpty
            content.hosts = Array(Set((items + rows.items).compactMap(\.host))).sorted()
            if let matched = search?["matched"] as? Int, let total = search?["total"] as? Int {
                content.count.stringValue = "\(matched) of \(total)"
            } else {
                content.count.stringValue = "\(rows.items.count) \(scenario.projects ? "projects" : "results")"
            }
            content.scopeIndex = scenario.projects ? 5 : search?["scope"] as? String == "window" ? 2 : 0
            content.fieldIndex = PickerView.fields.firstIndex { $0.1 == search?["search_field"] as? String } ?? 0
            let attentionCount = items.filter(\.attention).count
            content.waiting = attentionCount
            content.setDirectoryVisible(scenario.projects)
            content.setDirectoryLocation(path: scenario.projects ? "/Users/fixture/projects/company/platform/services/customer-experience" : nil, deep: false)
            content.setPreviewVisible(scenario.preview)
            let selected = search == nil ? min(scenario.preview || scenario.projects ? 2 : 9, max(0, rows.items.count - 1))
                : rows.items.firstIndex { $0.id == search?["preferred_id"] as? String && !$0.contextOnly }
                    ?? rows.items.firstIndex { !$0.contextOnly } ?? 0
            content.status.stringValue = scenario.empty ? "⌘O Open folder"
                : scenario.projects ? "↩ Open project     ⌘→ Browse folder" : PickerView.location(in: rows.items, row: selected)
            if let item = rows.items.indices.contains(selected) ? rows.items[selected] : nil {
                content.setSelectionHint(kind: item.kind)
                let text = scenario.projects ? """
                \(item.path)

                Project directory
                Python · analytics pipeline

                Open in a Rex session with Return.
                Browse subdirectories with ⌘→.

                This fixture is read-only.
                """ : """
                $ cargo test --locked
                    Finished test profile in 0.42s
                     Running native picker tests

                running 4 tests
                test query::unicode_paths ... ok
                test rows::tree_ancestors ... ok
                test preview::stale_reply ... ok
                test projects::exact_path ... ok

                test result: ok. 4 passed; 0 failed

                東京 👩🏽‍💻 — terminal output remains readable.
                A long output line wraps within the preview panel instead of expanding the native picker past the visible screen.
                """
                content.showPreview(title: item.title, detail: item.path, text: text)
            } else {
                content.showPreview(title: "Preview", detail: "No selected target", text: "Choose a terminal or project to inspect.")
            }
            content.layoutSubtreeIfNeeded()
            content.table.reloadData()
            if !rows.items.isEmpty { content.table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false) }
            content.layoutSubtreeIfNeeded()
            let viewport = content.table.visibleRect
            content.rowShortcuts = PickerNavigation.shortcuts(in: rows.items.indices) { row in
                let item = rows.items[row]
                let frame = content.table.rect(ofRow: row)
                return !item.contextOnly && item.kind != "create" && frame.minY >= viewport.minY && frame.maxY <= viewport.maxY
            }
            window.displayIfNeeded()
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                throw NSError(domain: "RenderFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create view bitmap"])
            }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let destination = output.appendingPathComponent(scenario.name + ".png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: destination)
            print(destination.path)
            window.close()
        }
    }
}
