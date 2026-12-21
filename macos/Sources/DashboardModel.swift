import AppKit

struct DashboardAction: Equatable {
    let id: String
    let key: String
    let title: String
    let detail: String
    let symbol: String
    let group: String
}

enum DashboardCatalog {
    static let groups = ["Navigate", "Manage", "Tools"]
    static let actions: [DashboardAction] = [
        .init(id: "switch", key: "s", title: "Switch", detail: "Find a session, tab or pane", symbol: "magnifyingglass", group: "Navigate"),
        .init(id: "attention", key: "e", title: "Agents", detail: "Review requests for approval or input", symbol: "bell", group: "Navigate"),
        .init(id: "next-agent", key: "j", title: "Next agent", detail: "Jump to the next waiting agent", symbol: "arrow.turn.down.right", group: "Navigate"),
        .init(id: "projects", key: "n", title: "New session", detail: "Open a project folder", symbol: "folder.badge.plus", group: "Navigate"),
        .init(id: "rename", key: "r", title: "Rename", detail: "Name a session, tab or pane", symbol: "pencil", group: "Manage"),
        .init(id: "close", key: "i", title: "Close", detail: "Choose what to close, then confirm", symbol: "xmark.circle", group: "Manage"),
        .init(id: "swap", key: "w", title: "Swap", detail: "Exchange two tabs or panes", symbol: "arrow.left.arrow.right", group: "Manage"),
        .init(id: "zoom", key: "z", title: "Zoom", detail: "Expand or restore a pane", symbol: "arrow.up.left.and.arrow.down.right", group: "Manage"),
        .init(id: "send", key: "t", title: "Send now", detail: "Send text or a key to a pane", symbol: "paperplane", group: "Manage"),
        .init(id: "schedule", key: "a", title: "Schedule", detail: "Send to a local pane later", symbol: "clock", group: "Tools"),
        .init(id: "jobs", key: "o", title: "Jobs", detail: "Inspect or cancel scheduled sends", symbol: "list.bullet.rectangle", group: "Tools"),
        .init(id: "health", key: "h", title: "Health", detail: "Check Rex and Interdimux setup", symbol: "waveform.path.ecg", group: "Tools")
    ]
}

struct DashboardSummary: Equatable {
    var sessions: Int?
    var tabs: Int?
    var panes: Int?
    var attention: Int?

    init(sessions: Int? = nil, tabs: Int? = nil, panes: Int? = nil, attention: Int? = nil) {
        self.sessions = sessions.map { max(0, $0) }
        self.tabs = tabs.map { max(0, $0) }
        self.panes = panes.map { max(0, $0) }
        self.attention = attention.map { max(0, $0) }
    }

    init(counts: [String: Int]) {
        self.init(sessions: counts["sessions"], tabs: counts["tabs"] ?? counts["windows"],
                  panes: counts["panes"], attention: counts["attention"])
    }
}

enum DashboardGeometry {
    static let size = NSSize(width: 690, height: 632)
    static let header: CGFloat = 70
    static let footer: CGFloat = 42
    static let headingHeight: CGFloat = 24
    static let gap: CGFloat = 8
    private static let counts = DashboardCatalog.groups.map { name in
        DashboardCatalog.actions.filter { $0.group == name }.count
    }

    static func panelFrame(in visible: NSRect) -> NSRect {
        let width = max(0, min(size.width, visible.width - 48))
        let height = max(0, min(size.height, visible.height - 60))
        let margin = min(30, max(0, visible.height / 2))
        let y = min(visible.midY - height / 2 + 32, visible.maxY - margin - height)
        return NSRect(x: visible.midX - width / 2, y: max(visible.minY + margin, y), width: width, height: height)
    }

    // One column keeps key order and visual order identical. On short screens,
    // compress rows just enough to fit before falling back to scrolling.
    static func rowHeight(for height: CGFloat) -> CGFloat {
        let fixed = headingHeight * CGFloat(counts.count) + gap * CGFloat(counts.count - 1)
        return min(39, max(29, floor((height - fixed) / CGFloat(DashboardCatalog.actions.count))))
    }

    static func groups(width: CGFloat, rowHeight: CGFloat = 35) -> (frames: [NSRect], height: CGFloat) {
        let margin: CGFloat = min(10, max(0, width / 8))
        var y: CGFloat = 0
        let frames = counts.map { count -> NSRect in
            let height = headingHeight + CGFloat(count) * rowHeight
            defer { y += height + gap }
            return NSRect(x: margin, y: y, width: width - margin * 2, height: height)
        }
        return (frames, y - gap)
    }
}
