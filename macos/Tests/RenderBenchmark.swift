import AppKit

private final class BenchRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var count = 0
    var reuseRows = false
    var items: [PickerItem] = []
    static func makeItems(nameHits: [Int]? = nil) -> [PickerItem] {
        (0..<100).map { index in
            var row: [String: Any] = [
                "id": "pane-\(index)", "kind": "pane", "name": "review-\(index)",
                "title": "Review native rendering and Unicode 東京 👩🏽‍💻 \(index)",
                "path": "/Users/fixture/projects/engineering/platform/customer-insights-\(index)",
                "current": index == 2, "attention": index == 4, "agent_state": "approve"
            ]
            if let nameHits { row["matches"] = ["name": nameHits] }
            return PickerItem(row)!
        }
    }
    let tree = PickerTreePosition(depth: 2, ancestorContinuations: [0], hasNextSibling: true, hasChildren: false)
    var cells: [Int: PickerCell] = [:]
    func numberOfRows(in tableView: NSTableView) -> Int { count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard reuseRows else { return PickerRow() }
        let identifier = NSUserInterfaceItemIdentifier("place-row")
        if let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? PickerRow { return view }
        let view = PickerRow()
        view.identifier = identifier
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = cells[row] ?? PickerCell()
        cells[row] = cell
        cell.configure(items[row], tree: tree, separatesGroup: false)
        return cell
    }
}

@main
struct RenderBenchmark {
    // Sample the already painted title in a stable, unselected row. This
    // excludes any changes in table chrome and avoids forcing a second draw.
    private static func titlePixels(_ view: PickerView, _ bitmap: NSBitmapImageRep) -> Data {
        let cell = view.table.view(atColumn: 0, row: 0, makeIfNecessary: false) as! PickerCell
        let title = view.convert(cell.textFrames.title, from: cell)
        let sx = CGFloat(bitmap.pixelsWide) / view.bounds.width, sy = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        let rect = CGRect(x: title.minX * sx, y: (view.bounds.height - title.maxY) * sy,
                          width: min(80, title.width) * sx, height: title.height * sy)
        let image = bitmap.cgImage!.cropping(to: rect.integral)!
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    }

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let mode = CommandLine.arguments[1]
        let rows = BenchRows()
        rows.reuseRows = mode == "note"
        let compact = CommandLine.arguments.contains("--compact")
        let matches = CommandLine.arguments.contains("--matches")
        // Precompute both replies outside the measured layout and paint.
        // In review-…, rv hits r and v, while rvi hits r and the adjacent vi.
        let variants = matches ? [BenchRows.makeItems(nameHits: [0, 1, 2, 1]),
                                  BenchRows.makeItems(nameHits: [0, 1, 2, 2])] : [BenchRows.makeItems()]
        rows.items = variants[0]
        let frame = matches ? NSRect(x: 0, y: 0, width: 1020, height: 771)
                            : NSRect(x: 0, y: 0, width: compact ? 680 : 1080, height: compact ? 560 : 760)
        let window = benchmarkWindow(frame)
        let view = PickerView(frame: frame)
        window.contentView = view
        view.empty.isHidden = true
        view.table.dataSource = rows
        view.table.delegate = rows
        view.layoutSubtreeIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        var updateSamples: [Double] = [], paintSamples: [Double] = [], revealSamples: [Double] = []
        var warmupTitles: [Data] = []
        for iteration in 0..<120 {
            if matches { rows.items = variants[iteration % 2] }
            let count = matches ? rows.items.count : [0, 100, 10, 100, 99, 100][iteration % 6]
            let oldCount = rows.count
            let start = ProcessInfo.processInfo.systemUptime
            rows.count = count
            if mode == "note" {
                // The picker's own update path (M-807: no row fade).
                if oldCount != count { PickerTableUpdate.noteRowCountChange(view.table, fade: false) }
                view.table.enumerateAvailableRowViews { rowView, index in
                    guard (0..<count).contains(index), rowView.numberOfColumns > 0,
                          let cell = rowView.view(atColumn: 0) as? PickerCell else { return }
                    cell.configure(rows.items[index], tree: rows.tree, separatesGroup: false)
                }
            } else {
                view.table.reloadData()
                for index in 0..<count {
                    (view.table.view(atColumn: 0, row: index, makeIfNecessary: false) as? PickerCell)?
                        .configure(rows.items[index], tree: rows.tree, separatesGroup: false)
                }
            }
            if count > 0 { view.table.selectRowIndexes(IndexSet(integer: min(2, count - 1)), byExtendingSelection: false) }
            view.layoutSubtreeIfNeeded()
            let laidOut = ProcessInfo.processInfo.systemUptime
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let painted = ProcessInfo.processInfo.systemUptime
            if matches && (4..<8).contains(iteration) { warmupTitles.append(titlePixels(view, bitmap)) }
            if count > 0 {
                precondition(view.table.numberOfRows == count && view.table.selectedRow >= 0)
                precondition(view.table.view(atColumn: 0, row: view.table.selectedRow, makeIfNecessary: false) is PickerCell)
            }
            if iteration >= 12 {
                updateSamples.append((laidOut - start) * 1000)
                paintSamples.append((painted - laidOut) * 1000)
                if oldCount == 0 && count == 100 { revealSamples.append((laidOut - start) * 1000) }
            }
        }
        var report: [String: Any] = ["update_layout": summary(updateSamples), "paint_bitmap": summary(paintSamples),
                                     "samples": updateSamples.count]
        if matches {
            precondition(warmupTitles[0] == warmupTitles[2] && warmupTitles[1] == warmupTitles[3],
                         "The same query must reproduce the same title pixels")
            report["queries"] = ["rv", "rvi"]
            report["matches_repainted"] = warmupTitles[0] != warmupTitles[1]
        } else {
            report["zero_to_100_layout"] = summary(revealSamples)
        }
        try printBenchmark(report, mode: mode, frame: frame)
        window.close()
    }
}
