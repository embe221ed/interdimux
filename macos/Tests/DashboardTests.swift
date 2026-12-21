import AppKit

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}
private func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw TestFailure(description: message) }
}
private func contains(_ outer: NSRect, _ inner: NSRect) -> Bool {
    inner.minX >= outer.minX && inner.maxX <= outer.maxX && inner.minY >= outer.minY && inner.maxY <= outer.maxY
}

@main
struct DashboardTests {
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let actions = DashboardCatalog.actions
        try check(actions.count == 12 && Set(actions.map(\.id)).count == 12 && Set(actions.map(\.key)).count == 12,
                  "Dashboard IDs and letter shortcuts must remain unique")
        try check(Dictionary(uniqueKeysWithValues: actions.map { ($0.key, $0.id) }) == [
            "s": "switch", "e": "attention", "j": "next-agent", "n": "projects", "r": "rename", "i": "close",
            "w": "swap", "z": "zoom", "t": "send", "a": "schedule", "o": "jobs", "h": "health"
        ], "Dashboard keys diverged from the terminal dashboard")
        try check(actions.filter { $0.group == "Tools" }.map(\.id) == ["schedule", "jobs", "health"],
                  "Native dashboard tools must be grouped in keyboard order")
        try check(DashboardCatalog.groups.flatMap { name in actions.filter { $0.group == name } } == actions,
                  "Visual order and keyboard order must agree")
        try check(DashboardSummary(counts: ["sessions": 3, "windows": 8, "panes": 12, "attention": -1]) == DashboardSummary(sessions: 3, tabs: 8, panes: 12, attention: 0),
                  "Summary decoding must accept window counts and clamp invalid negative counts")
        for screen in [NSRect(x: 0, y: 25, width: 1512, height: 919), NSRect(x: -1280, y: -720, width: 1280, height: 695), NSRect(x: 0, y: 0, width: 720, height: 480)] {
            let panel = DashboardGeometry.panelFrame(in: screen)
            try check(contains(screen.insetBy(dx: 24, dy: 30), panel), "Dashboard escapes a compact or secondary screen")
        }
        for width: CGFloat in [520, 620, 680, 940] {
            let layout = DashboardGeometry.groups(width: width)
            let bounds = NSRect(x: 0, y: 0, width: width, height: layout.height)
            try check(layout.frames.count == 3 && layout.frames.allSatisfy { contains(bounds, $0) }, "Group card escapes scroll document")
            for first in layout.frames.indices {
                for second in layout.frames.indices where second > first {
                    try check(!layout.frames[first].intersects(layout.frames[second]), "Dashboard group cards overlap")
                }
            }
        }

        let view = DashboardView(frame: NSRect(x: 0, y: 0, width: 940, height: 680))
        var choices: [String] = []
        var cancelled = 0
        view.onChoose = { choices.append($0) }
        view.onCancel = { cancelled += 1 }
        view.setLoading(true)
        try check(view.choose(key: "N") && choices.last == "projects", "Native actions must be available before summary loads")
        view.updateSummary(DashboardSummary(sessions: 4, tabs: 13, panes: 24, attention: 2))
        try check(view.selectedActionID == "projects", "Summary refresh must not steal keyboard selection")
        view.resetSelection()
        view.moveSelection(-1)
        try check(view.selectedActionID == "health", "Up from first action should wrap")
        view.moveSelection(1)
        try check(view.selectedActionID == "switch", "Down from last action should wrap")
        for action in actions {
            try check(view.choose(key: action.key) && choices.last == action.id, "Wrong direct action mapping for \(action.key)")
        }
        let count = choices.count
        try check(!view.choose(key: "?") && choices.count == count, "Unknown keys must not dispatch an action")
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                        windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                        isARepeat: false, keyCode: code)!
            view.keyDown(with: event)
        }
        view.resetSelection()
        // Model Quartz's intrinsic flags without inheriting keys held by the user.
        func hardwareKey(_ code: CGKeyCode, flags: CGEventFlags) {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            event.flags = flags
            view.keyDown(with: NSEvent(cgEvent: event)!)
        }
        let arrowFlags: CGEventFlags = [.maskNumericPad, .maskSecondaryFn]
        hardwareKey(125, flags: arrowFlags)
        try check(view.selectedActionID == "attention", "Hardware Down must select the next dashboard card")
        hardwareKey(76, flags: .maskNumericPad)
        try check(choices.last == "attention", "Keypad Enter must open the selected dashboard card")
        hardwareKey(126, flags: arrowFlags)
        try check(view.selectedActionID == "switch", "Hardware Up must select the previous dashboard card")
        key("n", code: 45, modifiers: .control)
        try check(view.selectedActionID == "attention", "Control-N must navigate without opening New session")
        let beforeMovement = choices.count
        key("k", code: 40, modifiers: .control)
        try check(view.selectedActionID == "switch", "Control-K must move up")
        key("j", code: 38, modifiers: .control)
        try check(view.selectedActionID == "attention" && choices.count == beforeMovement,
                  "Control-J must move down without invoking a dashboard action")
        key("\r", code: 36)
        try check(choices.last == "attention", "Return should open the selected action")
        key("\t", code: 48, modifiers: .shift)
        try check(view.selectedActionID == "switch", "Shift-Tab should navigate backwards")
        key("q", code: 12)
        key("\u{1b}", code: 53)
        try check(cancelled == 2, "Escape and q should dismiss")
        // A stale summary from a previous helper must never disable a native tool.
        view.updateSummary(DashboardSummary(counts: ["terminal_tools_available": 0]))
        for tool in actions.filter({ $0.group == "Tools" }) {
            try check(view.choose(key: tool.key) && choices.last == tool.id,
                      "Native tool must work without a terminal origin")
        }
        view.layoutSubtreeIfNeeded()
        view.resetSelection()
        hardwareKey(124, flags: arrowFlags)
        try check(view.selectedActionID == "rename", "Right should jump to Manage")
        hardwareKey(123, flags: arrowFlags)
        try check(view.selectedActionID == "switch", "Left should jump to Navigate")
        hardwareKey(123, flags: arrowFlags)
        try check(view.selectedActionID == "schedule", "Left must wrap to Tools")
        view.moveSelection(1)
        view.updateSummary(DashboardSummary())
        try check(view.selectedActionID == "jobs", "A summary refresh must preserve the selected tool")
        hardwareKey(124, flags: arrowFlags)
        try check(view.selectedActionID == "switch", "Right must wrap from Tools to Navigate")
        let smallFrame = NSRect(x: 0, y: 0, width: 520, height: 480)
        let smallWindow = NSWindow(contentRect: smallFrame, styleMask: .borderless, backing: .buffered, defer: false)
        smallWindow.isReleasedWhenClosed = false
        let smallDashboard = DashboardView(frame: smallFrame)
        smallWindow.contentView = smallDashboard
        smallDashboard.layoutSubtreeIfNeeded()
        smallDashboard.moveSelection(-1)
        smallDashboard.layoutSubtreeIfNeeded()
        let scroll = smallDashboard.subviews.compactMap { $0 as? NSScrollView }.first!
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let health = descendants(smallDashboard).first { $0.accessibilityIdentifier() == "health" }!
        try check(scroll.documentVisibleRect.contains(health.convert(health.bounds, to: scroll.documentView)),
                  "Keyboard navigation must reveal tools below the compact viewport")
        try check((health as? NSButton)?.refusesFirstResponder == true,
                  "A queued action click must leave dashboard letter navigation available")
        let footer = smallDashboard.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("↩") }!
        try check(contains(smallDashboard.bounds, footer.frame) && footer.fittingSize.width <= footer.frame.width
                  && footer.stringValue.contains("esc Close"), "All compact footer shortcuts must remain visible")
        let error = "Rex disconnected. Reconnect in Rex, then refresh with ⌘R."
        smallDashboard.setStatus(error, isError: true)
        smallDashboard.layoutSubtreeIfNeeded()
        let status = smallDashboard.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == error }!
        try check(footer.isHidden && status.fittingSize.width <= status.frame.width, "Hints must give way to recovery instructions")
        smallDashboard.setLoading(false)
        smallDashboard.layoutSubtreeIfNeeded()
        try check(!footer.isHidden && !status.frame.intersects(footer.frame), "Restore hints after a successful reload")
        try check(health.accessibilityLabel()?.contains("Check Rex and Interdimux setup, key h") == true,
                  "VoiceOver should explain the native tool and its direct keyboard shortcut")
        let attention = descendants(smallDashboard).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "dashboard-attention-summary" }!
        smallDashboard.onChoose = { choices.append($0) }
        smallDashboard.updateSummary(DashboardSummary(sessions: 1, tabs: 2, panes: 2, attention: 1))
        let inventory = smallDashboard.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("This Mac") }!
        try check(inventory.stringValue.contains("1 session   ·   2 tabs   ·   2 panes")
                  && inventory.fittingSize.width <= inventory.frame.width, "Dashboard counts should identify their local scope")
        try check(attention.accessibilityRole() == .button && attention.accessibilityLabel()?.contains("1 agent waiting") == true,
                  "Announce the attention count as an accessible action")
        let hover = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           eventNumber: 0, trackingNumber: 0, userData: nil)!
        let first = descendants(smallDashboard).first { $0.accessibilityIdentifier() == "switch" }!
        first.mouseEntered(with: hover)
        try check(smallDashboard.selectedActionID == "health", "Pointer hover must not steal keyboard selection")
        first.mouseExited(with: hover)
        attention.performClick(nil)
        try check(choices.last == "attention", "The attention summary must open the matching agent list")
        smallDashboard.updateSummary(DashboardSummary(sessions: 1, tabs: 2, panes: 2, attention: 0))
        try check(attention.accessibilityLabel()?.contains("No agents waiting") == true, "Clear stale attention counts")
        smallWindow.setContentSize(NSSize(width: 680, height: 560))
        smallDashboard.layoutSubtreeIfNeeded()
        try check(scroll.documentVisibleRect.contains(scroll.documentView!.bounds), "All tools must fit a 560pt-high palette")
        smallWindow.close()

        if CommandLine.arguments.count > 1 {
            let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            for (name, size, loading) in [
                ("dashboard", DashboardGeometry.size, false),
                ("dashboard-light", DashboardGeometry.size, false),
                ("dashboard-wide", NSSize(width: 940, height: 680), false),
                ("dashboard-compact", NSSize(width: 680, height: 560), false),
                ("dashboard-narrow", NSSize(width: 520, height: 480), false),
                ("dashboard-loading", NSSize(width: 940, height: 680), true)
            ] {
                let frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let light = name == "dashboard-light"
                window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                if light {
                    Palette.apply(background: NSColor(srgbRed: 0.98, green: 0.98, blue: 0.97, alpha: 1),
                                  foreground: NSColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 1),
                                  accent: NSColor(srgbRed: 0.13, green: 0.33, blue: 0.63, alpha: 1))
                } else {
                    Palette.apply(background: NSColor(srgbRed: 36/255, green: 37/255, blue: 35/255, alpha: 1),
                                  foreground: NSColor(srgbRed: 221/255, green: 213/255, blue: 197/255, alpha: 1),
                                  accent: NSColor(srgbRed: 231/255, green: 138/255, blue: 78/255, alpha: 1))
                }
                let dashboard = DashboardView(frame: frame)
                window.contentView = dashboard
                if !loading { dashboard.updateSummary(DashboardSummary(sessions: 4, tabs: 13, panes: 24, attention: 2)) }
                dashboard.setLoading(loading)
                dashboard.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                guard let bitmap = dashboard.bitmapImageRepForCachingDisplay(in: dashboard.bounds) else {
                    throw TestFailure(description: "Unable to render dashboard")
                }
                dashboard.cacheDisplay(in: dashboard.bounds, to: bitmap)
                let destination = output.appendingPathComponent(name + ".png")
                try bitmap.representation(using: .png, properties: [:])!.write(to: destination)
                print(destination.path)
                window.close()
            }
        }
        print("Dashboard checks passed: keyboard routes, immediate actions, count refresh, compact geometry")
    }
}
