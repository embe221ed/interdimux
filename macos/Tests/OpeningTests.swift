import AppKit
import Carbon

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}

/// test_opening.py rewrites every `panel.makeKeyAndOrderFront(nil)` in the
/// controller to an orderOut that counts here, so "nothing asked to show the
/// panel" is checkable: orderOut alone makes `!panel.isVisible` trivially true.
var testPanelPresentations = 0

/// The only way a test orders a panel in: at alpha 0, far off every screen,
/// made opaque (when asked) only once AppKit has kept the frame there. open()
/// and dismiss() move the panel and restore its alpha, so tests order it out
/// before every open().
private func orderInOffscreen(_ panel: NSPanel, opaque: Bool) throws {
    let origin = NSPoint(x: -40000, y: -40000)
    panel.alphaValue = 0
    panel.ignoresMouseEvents = true
    panel.setFrameOrigin(origin)
    panel.orderBack(nil)
    guard panel.frame.origin == origin, !NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }) else {
        panel.orderOut(nil)
        throw TestFailure(description: "AppKit moved the test panel onto a screen")
    }
    if opaque {
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
    }
}

/// Records every moment a watched panel is ordered in, not transparent, and
/// on a real screen: an alpha change, a move or a visibility change.
private final class ScreenGuard {
    private(set) var violations: [String] = []
    private(set) var observed = 0
    private var observations: [NSKeyValueObservation] = []
    private var tokens: [NSObjectProtocol] = []

    func watch(_ panel: NSPanel, _ name: String) {
        let inspect: (String) -> Void = { [weak self, weak panel] event in
            guard let self, let panel else { return }
            self.observed += 1
            if panel.isVisible && panel.alphaValue > 0
                && NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }) {
                self.violations.append("\(name) after \(event)")
            }
        }
        observations.append(panel.observe(\.alphaValue, options: [.new]) { _, _ in inspect("an alpha change") })
        for notification in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                             NSWindow.didChangeOcclusionStateNotification] {
            tokens.append(NotificationCenter.default.addObserver(forName: notification, object: panel, queue: nil) { _ in
                inspect(notification.rawValue)
            })
        }
    }

    func verify() throws {
        try check(observed > 0, "The screen guard observed nothing")
        try check(violations.isEmpty, "A test panel was ordered in on a screen while visible: \(violations)")
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

/// An origin app that is another real process, for open()'s origin and
/// Automation readiness. Nothing activates it: activateOrigin is a closure.
private final class StandInApplication: NSRunningApplication, @unchecked Sendable {
    private let pid: pid_t
    init(pid: pid_t) {
        self.pid = pid
        super.init()
    }
    override var processIdentifier: pid_t { pid }
    override var isTerminated: Bool { false }
    override var bundleIdentifier: String? { "dev.interdimux.test-origin" }
}

/// A process's parent, so a test can name a second real process it did not start.
private func parentProcess(of pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1 else { return nil }
    return pid_t(info.pbi_ppid)
}

@main
struct OpeningTests {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private static func remoteAutomation() throws {
        typealias Automation = RemoteSessionAutomation
        typealias Descriptor = NSAppleEventDescriptor
        let exactID = "app-host/session:same"
        func host(_ name: String = "build", connected: Bool = true, id: String = "app-host") -> Descriptor {
            let row = Descriptor.record()
            row.setDescriptor(Descriptor(string: name), forKeyword: AEKeyword(pName))
            row.setDescriptor(Descriptor(string: id), forKeyword: AEKeyword(pID))
            row.setDescriptor(Descriptor(boolean: connected), forKeyword: Automation.connected)
            return row
        }
        func verify(_ hosts: [Descriptor], id: String = "app-host/session:same",
                    name: String = "build", remote: Bool = true, succeeds: Bool,
                    operation: Automation.Operation = .show,
                    verifyIdentity: ((String) throws -> Void)? = nil) throws {
            var events: [AEEventID] = []
            var reveals: [String] = []
            do {
                try Automation.dispatch(operation, host: "build", sessionID: "session:same", verifyIdentity: verifyIdentity) { suite, command, direct in
                    events.append(command)
                    if suite == Automation.suite && command == Automation.showCommand {
                        reveals.append(direct.forKeyword(AEKeyword(keyAEKeyData))?.stringValue ?? "")
                        return nil
                    }
                    if suite == Automation.suite && command == Automation.performCommand {
                        let expected = operation == .prepareRemoteClient ? "interdimux_macos_prepare_remote_client" : "interdimux_macos_remote_client"
                        try check(reveals.isEmpty && direct.stringValue == expected,
                                  "Identifying the remote connection must leave the current session visible")
                        return nil
                    }
                    try check(suite == AEEventClass(kAECoreSuite) && command == AEEventID(kAEGetData),
                              "Unexpected automation event")
                    let target = direct.forKeyword(AEKeyword(keyAEContainer))
                    if target?.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == Automation.hostClass {
                        let list = Descriptor.list()
                        for row in hosts { list.insert(row, at: 0) }
                        return list
                    }
                    try check(target?.forKeyword(AEKeyword(keyAEKeyData))?.stringValue == exactID,
                              "Session lookup lost its app-scoped host ID")
                    let row = Descriptor.record()
                    row.setDescriptor(Descriptor(string: id), forKeyword: AEKeyword(pID))
                    row.setDescriptor(Descriptor(string: name), forKeyword: Automation.hostName)
                    row.setDescriptor(Descriptor(boolean: remote), forKeyword: Automation.remote)
                    return row
                }
            } catch is Automation.Failure {
                try check(!succeeds, "Valid remote operation failed")
            } catch is Automation.NeedsRemoteCheck {
                try check(!succeeds, "Operation ran before physical identity was established")
            }
            try check(reveals == (succeeds && operation == .show ? [exactID] : []),
                      "A session Show must only be issued for session selection")
            try check(events.contains(Automation.performCommand) == (succeeds && operation != .show),
                      "Exact remote selection must identify the app connection without a session Show")
            if succeeds {
                let final = operation == .show ? Automation.showCommand : Automation.performCommand
                try check(events == [AEEventID(kAEGetData), AEEventID(kAEGetData), final],
                          "Unexpected remote activation events")
            }
        }
        try verify([host("local"), host()], succeeds: true)
        // M-796: a client lookup sends `perform` alone (performLookup); dispatch sends it nothing.
        try verify([host("local"), host()], succeeds: false, operation: .identifyRemoteClient)
        try verify([host("local"), host()], succeeds: false, operation: .prepareRemoteClient)
        try verify([host()], id: "other/session:same", succeeds: false, operation: .prepareRemoteClient)
        try verify([host(connected: false)], succeeds: false, operation: .identifyRemoteClient)
        try verify([host()], id: "other/session:same", succeeds: false, operation: .identifyRemoteClient)
        try verify([host(), host()], succeeds: false)
        try verify([host(), host("BUILD")], succeeds: false)
        try verify([host(connected: false)], succeeds: false)
        try verify([host("BUILD")], succeeds: false)
        try verify([host()], id: "other/session:same", succeeds: false)
        try verify([host()], name: "other", succeeds: false)
        try verify([host()], remote: false, succeeds: false)
        try verify([host()], succeeds: false) { _ in throw Automation.NeedsRemoteCheck() }
        try verify([host()], succeeds: false) { _ in throw Automation.Failure("Replaced host") }
        var verifiedIDs: [String] = []
        try verify([host()], succeeds: true) { verifiedIDs.append($0) }
        try check(verifiedIDs == ["app-host"], "Physical validation did not receive the live scripting ID")

        let appID = "C941D699-5C09-4366-AE75-D88B6DFC9F1F"
        let serverID = "ed48deee-aaf0-41be-a159-a322110c8df6"
        let otherID = "c518f08b-3358-42b3-9447-03c10c98b7fc"
        func record(_ name: String = "build", _ scripting: String = appID,
                    _ server: String = serverID) -> [String: String] {
            ["name": name, "id": scripting, "lastHostID": server, "lastInstanceID": otherID]
        }
        func registry(_ rows: [[String: String]], version: Int = 1) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["formatVersion": version, "records": rows])
        }
        enum Outcome { case verified, fallback, rejected }
        func expect(_ data: Data?, _ wanted: Outcome) throws {
            let outcome: Outcome
            do {
                try Automation.verifyHost("build", scriptingID: appID, physicalID: serverID, registry: data)
                outcome = .verified
            } catch is Automation.NeedsRemoteCheck { outcome = .fallback }
            catch is Automation.Failure { outcome = .rejected }
            try check(outcome == wanted, "Unexpected result from Rex host registry: \(outcome)")
        }
        try expect(registry([record(), record("alias", otherID)]), .verified)
        try expect(registry([record("build", appID.lowercased(), serverID.uppercased())]), .verified)
        try expect(registry([record("build", appID, otherID)]), .rejected)
        try expect(registry([record("renamed")]), .rejected)
        try expect(registry([record("build", otherID)]), .rejected)
        try expect(registry([record(), record("BUILD", otherID)]), .rejected)
        try expect(registry([record(), record("alias")]), .rejected)
        try expect(registry([["name": "build", "id": appID, "lastInstanceID": serverID]]), .fallback)
        try expect(registry([record("unrelated", otherID)]), .fallback)
        try expect(registry([record()], version: 2), .fallback)
        try expect(nil, .fallback)
        try expect(Data("{".utf8), .fallback)
        try expect(Data(count: 1024 * 1024 + 1), .fallback)
        let sid = "session:00112233-4455-6677-8899-aabbccddeeff"
        func session(_ id: String, _ name: String, _ isRemote: Bool) -> Descriptor {
            let row = Descriptor.record()
            row.setDescriptor(Descriptor(string: id), forKeyword: AEKeyword(pID))
            row.setDescriptor(Descriptor(string: "Workspace"), forKeyword: AEKeyword(pName))
            row.setDescriptor(Descriptor(string: name), forKeyword: Automation.hostName)
            row.setDescriptor(Descriptor(boolean: isRemote), forKeyword: Automation.remote)
            return row
        }
        func inventory(_ hosts: [Descriptor], _ sessions: [Descriptor], permitted: Bool = true,
                       expectedReads: [DescType]) throws -> [[String: Any]] {
            let saved = try registry([record()])
            var reads: [DescType] = []
            let result = try Automation.catalog(permitted: permitted, registry: saved) { suite, event, object in
                try check(suite == AEEventClass(kAECoreSuite) && event == AEEventID(kAEGetData),
                          "Cold discovery attempted a non-read Apple Event")
                let kind = object.forKeyword(AEKeyword(keyAEContainer))?.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue ?? 0
                reads.append(kind)
                let list = Descriptor.list()
                for row in kind == Automation.hostClass ? hosts : sessions { list.insert(row, at: 0) }
                return list
            }
            try check(reads == expectedReads, "Unexpected bulk event reads during cold discovery")
            return result
        }
        let known = host(id: appID)
        let valid = session(appID + "/" + sid, "build", true)
        let reads = [Automation.hostClass, Automation.sessionClass]
        let entries = try inventory([known, host("unknown", id: otherID)], [valid,
            session(otherID + "/" + sid, "build", true), session(appID + "/" + sid, "wrong", true),
            session(appID + "/" + sid, "build", false), session(appID + "/session:malformed", "build", true)],
            expectedReads: reads)
        try check(entries.count == 1 && entries[0]["host_id"] as? String == serverID
                  && entries[0]["sessions"] as? [[String: String]] == [["session_id": sid, "label": "Workspace"]],
                  "Cold discovery leaked local, mismatched or malformed sessions")
        let ambiguous = try inventory([known, host("BUILD", id: otherID)], [valid], expectedReads: [Automation.hostClass])
        let disconnected = try inventory([host(connected: false, id: appID)], [valid], expectedReads: [Automation.hostClass])
        let duplicates = try inventory([known], [valid, valid], expectedReads: reads)
        let denied = try inventory([known], [valid], permitted: false, expectedReads: [])
        try check([ambiguous, disconnected, duplicates, denied].allSatisfy { $0.isEmpty },
                  "Cold discovery used an unverified or unauthorized host")
        for (code, hint) in [(-1743, "Automation"), (-1728, "Refresh"), (-1708, "Update Rex"),
                             (-600, "closed"), (-609, "closed"), (-1712, "timed out")] {
            try check(Automation.eventFailure(code, detail: nil).message.contains(hint),
                      "Missing recovery instructions for Apple Event error \(code)")
        }
        try lookupEvents()
    }

    /// M-796: a client lookup is one `perform` carrying only the action name.
    /// The background kind never prompts: one non-prompting check per app
    /// process before any event, and nothing is sent on denial. The explicit
    /// kind shows the panel (`beforePrompt`) before a prompting event.
    private static func lookupEvents() throws {
        typealias Automation = RemoteSessionAutomation
        var log: [String] = []
        var sent: [(AEEventClass, AEEventID, String?)] = []
        // Unique per run: the permission cache is per process and kept for its life.
        let birth = "macos:\(getpid()):\(UInt32.random(in: 1...UInt32.max))"
        func lookup(_ operation: Automation.Operation, pid: pid_t, origin: Bool = true, status: OSStatus = noErr,
                    failure: Error? = nil) -> [String: Any] {
            Automation.performLookup(operation, pid: pid, birth: birth, timeout: 5, isOrigin: { _, _ in origin },
                permission: { _, suite, event, ask in
                    log.append("check \(suite == Automation.suite && event == Automation.performCommand ? "perform" : "other") ask=\(ask)")
                    return status
                },
                beforePrompt: { log.append("prompt") },
                send: { suite, event, direct in
                    log.append("send")
                    sent.append((suite, event, direct.stringValue))
                    if let failure { throw failure }
                    return nil
                })
        }
        let identified = lookup(.prepareRemoteClient, pid: 9101)
        try check(identified["identified"] as? Bool == true && log == ["check perform ask=false", "send"],
                  "A background lookup did not check permission without a prompt before its one event: \(log)")
        try check(sent.count == 1 && sent[0].0 == Automation.suite && sent[0].1 == Automation.performCommand
                  && sent[0].2 == "interdimux_macos_prepare_remote_client",
                  "A background lookup sent something other than perform with its action name: \(sent)")
        // The check is kept for that app process: no second check, still no read.
        log = []
        _ = lookup(.prepareRemoteClient, pid: 9101)
        try check(log == ["send"] && sent.allSatisfy { $0.1 == Automation.performCommand },
                  "A background lookup repeated its permission check or read the host: \(log)")
        // Denied or undecided: an error, and nothing is sent.
        log = []
        for status in [OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent)] {
            let denied = lookup(.prepareRemoteClient, pid: 9102, status: status)
            try check(denied["error"] != nil && !log.contains("send") && !log.contains("prompt")
                      && log.allSatisfy { !$0.contains("ask=true") },
                      "A background lookup prompted or sent an event without permission: \(log)")
        }
        // Revoked since the check: checked again next time.
        log = []
        _ = lookup(.prepareRemoteClient, pid: 9101, failure: Automation.eventFailure(Int(errAEEventNotPermitted), detail: nil))
        log = []
        _ = lookup(.prepareRemoteClient, pid: 9101)
        try check(log == ["check perform ask=false", "send"], "A revoked permission stayed cached: \(log)")
        // The explicit kind follows an Enter: a consent it needs is announced first.
        log = []
        let explicit = lookup(.identifyRemoteClient, pid: 9103, status: OSStatus(errAEEventWouldRequireUserConsent))
        try check(explicit["identified"] as? Bool == true && log == ["check perform ask=false", "prompt", "send"]
                  && sent.last?.2 == "interdimux_macos_remote_client",
                  "The explicit lookup sent a prompting event before showing the panel: \(log)")
        log = []
        _ = lookup(.identifyRemoteClient, pid: 9103)
        try check(log == ["check perform ask=false", "send"], "A granted explicit lookup showed the consent state: \(log)")
        // Another process with the pid, an unregistered lookup action, a Show.
        log = []
        let closed = lookup(.identifyRemoteClient, pid: 9104, origin: false)
        try check((closed["error"] as? String)?.contains("closed") == true && log.isEmpty,
                  "A lookup reached a process other than the origin Rex app: \(log)")
        let unloaded = lookup(.identifyRemoteClient, pid: 9104, failure: Automation.Failure(Automation.missing))
        try check((unloaded["error"] as? String)?.contains("Reload Configuration") == true,
                  "An unloaded integration lost its recovery hint: \(unloaded)")
        log = []
        try check(lookup(.show, pid: 9104)["error"] != nil && log.isEmpty, "performLookup ran a Show")
        try check(Automation.lookup(.prepareRemoteClient, request: ["pid": pid_t(0), "birth": birth]) {}["error"] != nil,
                  "A lookup without an app process ran")
    }

    private static func run() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.finishLaunching()
        try openTrace()
        try socketTriggers()
        try prewarmChecks()
        try rowInsertFade()
        try previewHandoff()
        try lazyProjectSearch()
        try remoteSessions()
        try remoteFocusPreparation()
        try hideAtEnter()
        try residentRemoteCatalog()
        try nativeLookups()
        try remoteAutomation()
        try keyboardShortcuts()
        try quickNavigation()
        try rapidReturn()
        try treeKeyboardFocus()
        try visibleResultMetadata()
        try dashboardHandoffs()
        try rowActions()
        try themePolling()
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let originA = ["client_id": "client:one", "session_id": "session:a"]
        let originB = ["client_id": "client:one", "session_id": "session:b"]

        let catalogIDs = ["session:a", "session:a/tab", "session:b", "session:b/tab", "session:c", "session:c/tab"]
        func deliver(previous: String, current: String, extraRows: Int = 0,
                     omit: String? = nil, query: String = "", scope: String = "all",
                     sessionOrder: [String] = ["a", "b", "c"], customRows: [[String: Any]]? = nil) {
            let rows: [[String: Any]] = sessionOrder.flatMap { name -> [[String: Any]] in
                let id = "session:\(name)"
                return [
                    ["id": id, "kind": "session", "title": name.uppercased(), "current": id == current],
                    ["id": id + "/tab", "kind": "window", "title": "\(name.uppercased()) tab", "parent_id": id]
                ]
            } + (0..<extraRows).map { ["id": "session:extra-\($0)", "kind": "session", "title": "Extra \($0)"] }
            let included = (customRows ?? rows).filter { ($0["id"] as? String) != omit }
            picker.receive([
                "id": picker.pending, "type": "results", "query": query, "scope": scope,
                "search_field": "all", "action_filter": "", "preferred_id": previous,
                "matched": included.count, "total": included.count, "shown_matches": included.count,
                "rows": included
            ])
        }
        func selectedID() -> String? {
            let index = picker.content.table.selectedRow
            return picker.items.indices.contains(index) ? picker.items[index].id : nil
        }
        func checkLoadingEmpty(_ label: String) throws {
            try check(picker.items.isEmpty && picker.content.table.numberOfRows == 0,
                      "\(label): reused a cache without a known matching client and origin")
            try check(picker.content.table.selectedRow == -1 && picker.displayedRequest == -1,
                      "\(label): retained an actionable stale selection")
            try check(picker.loading && !picker.content.empty.isHidden,
                      "\(label): missing loading state while awaiting fresh results")
            try check(!picker.panel.isVisible, "Offscreen test unexpectedly presented a window")
        }
        func checkCached(previous: String, current: String, _ label: String) throws {
            try check(picker.items.map(\.id) == catalogIDs && picker.content.table.numberOfRows == catalogIDs.count,
                      "\(label): cached catalog was cleared or reordered before the response")
            try check(selectedID() == previous,
                      "\(label): previous session was not selected in the immediate cached frame")
            try check(picker.items.filter { $0.kind == "session" && $0.current }.map(\.id) == [current],
                      "\(label): cached current-session markers did not follow the new origin")
            try check(picker.loading && picker.content.empty.isHidden,
                      "\(label): cached list was hidden by the loading placeholder")
            try check(!picker.panel.isVisible, "Offscreen test unexpectedly presented a window")
        }
        func activatedTargets() -> [String] {
            picker.backend.requests.compactMap { request in
                request.type == "activate" ? request.fields["target_id"] as? String : nil
            }
        }
        func clearActivation() {
            // Do not deliver an activated response: dismiss() deliberately
            // returns focus to live Rex, which is outside this offscreen test.
            picker.activation = nil
        }

        picker.open(context: originA)
        try checkLoadingEmpty("first open")
        deliver(previous: "session:b", current: "session:a")
        try check(picker.items.map(\.id) == catalogIDs && selectedID() == "session:b",
                  "Fresh opening reordered the catalog instead of selecting the previous session")
        let retainedCell = picker.content.table.view(atColumn: 0, row: 2, makeIfNecessary: true)

        // A cached frame is visible and selected immediately. If history
        // changes while refresh is pending, an early Enter uses the fresh
        // preferred target rather than silently dropping the keypress.
        picker.content.table.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
        picker.open(context: originA)
        try checkCached(previous: "session:b", current: "session:a", "same-origin cached opening")
        try check(picker.content.table.view(atColumn: 0, row: 2, makeIfNecessary: true) === retainedCell,
                  "Cached opening replaced the retained row view")
        picker.accept()
        try check(activatedTargets().isEmpty, "Early Enter activated an unvalidated cached target")
        deliver(previous: "session:c", current: "session:a")
        try check(activatedTargets() == ["session:c"] && selectedID() == "session:c"
                  && picker.items.map(\.id) == catalogIDs,
                  "Early Enter did not activate the fresh previous session without reordering")
        clearActivation()
        picker.open(context: originA)
        try checkCached(previous: "session:c", current: "session:a", "same-origin preferred cache")
        deliver(previous: "session:c", current: "session:a")
        try check(activatedTargets().count == 1, "A prior Enter leaked into another opening")

        // Session changes within the same client reuse the same row order.
        // The former origin is the likely previous session until refreshed.
        picker.open(context: originB)
        try checkCached(previous: "session:a", current: "session:b", "A to B cached opening")
        deliver(previous: "session:a", current: "session:b")
        try check(picker.items.map(\.id) == catalogIDs && selectedID() == "session:a",
                  "Fresh B response changed catalog order or selected the wrong previous session")
        picker.open(context: originA)
        try checkCached(previous: "session:b", current: "session:a", "B to A cached opening")
        deliver(previous: "session:b", current: "session:a")

        // Rex can return the same catalog in a different order after changing
        // sessions. A warm opening must keep the exact frame already shown,
        // including its viewport, even when the newly preferred root is far
        // below that viewport. Only selection should change on this reply.
        picker.open(context: originA)
        deliver(previous: "session:b", current: "session:a", extraRows: 40)
        picker.open(context: originA)
        picker.content.layoutSubtreeIfNeeded()
        let cachedOrder = picker.items.map(\.id)
        let cachedTree = picker.tree
        let cachedRows = picker.content.table.numberOfRows
        let cachedViewport = picker.content.scroll.contentView.bounds.origin
        let cachedCell = picker.content.table.view(atColumn: 0, row: 2, makeIfNecessary: true)
        let cachedRowView = picker.content.table.rowView(atRow: 2, makeIfNecessary: true)
        deliver(previous: "session:extra-39", current: "session:a", extraRows: 40,
                sessionOrder: ["c", "a", "b"])
        try check(picker.items.map(\.id) == cachedOrder && picker.tree == cachedTree
                  && picker.content.table.numberOfRows == cachedRows,
                  "Warm opening refresh replaced the cached row order/tree with a shuffled catalog")
        try check(selectedID() == "session:extra-39",
                  "Keeping the cached frame prevented selection of the fresh previous session")
        try check(picker.content.scroll.contentView.bounds.origin == cachedViewport,
                  "Warm opening refresh visibly scrolled the cached frame to its new selection")
        try check(picker.content.table.view(atColumn: 0, row: 2, makeIfNecessary: true) === cachedCell
                  && picker.content.table.rowView(atRow: 2, makeIfNecessary: true) === cachedRowView,
                  "Warm opening refresh replaced an unchanged native row/cell")
        picker.open(context: originA)
        try check(picker.items.map(\.id) == cachedOrder && selectedID() == "session:extra-39",
                  "Reopening forgot the retained catalog order or previous-session selection")
        deliver(previous: "session:b", current: "session:a", extraRows: 40,
                sessionOrder: ["b", "c", "a"])
        try check(picker.items.map(\.id) == cachedOrder,
                  "A second shuffled opening response changed the retained catalog order")

        // Membership changes still appear, without disturbing surviving root
        // groups. New children stay beside their parent, reparented children
        // follow their fresh parent, and new root groups go after old ones.
        picker.open(context: originA)
        deliver(previous: "session:b", current: "session:a", customRows: [
            ["id": "session:c", "kind": "session", "title": "C"],
            ["id": "session:c/tab", "kind": "window", "title": "C tab", "parent_id": "session:c"],
            ["id": "session:d", "kind": "session", "title": "New D"],
            ["id": "session:a", "kind": "session", "title": "A", "current": true],
            ["id": "session:a/new", "kind": "window", "title": "New A tab", "parent_id": "session:a"],
            ["id": "session:b", "kind": "session", "title": "B"],
            ["id": "session:a/tab", "kind": "window", "title": "Reparented A tab", "parent_id": "session:b"]
        ])
        try check(picker.items.map(\.id) == ["session:a", "session:a/new", "session:b", "session:a/tab", "session:c", "session:c/tab", "session:d"],
                  "Opening reconciliation lost stable groups, appended a child outside its parent, or retained removed rows")
        try check(picker.tree.map(\.depth) == [0, 1, 0, 1, 0, 1, 0]
                  && picker.items[3].parentID == "session:b" && selectedID() == "session:b",
                  "Opening reconciliation broke fresh parentage or previous-session selection")

        // Explicit refresh remains a way to request a new catalog layout.
        // Restore the small A/B/C fixture for the navigation checks below.
        picker.refresh()
        deliver(previous: "session:b", current: "session:a", sessionOrder: ["b", "c", "a"])
        try check(picker.items.map(\.id) == ["session:b", "session:b/tab", "session:c", "session:c/tab", "session:a", "session:a/tab"],
                  "Explicit refresh unexpectedly froze the prior cached catalog order")
        picker.refresh()
        deliver(previous: "session:b", current: "session:a")

        // Query relevance and mutation-triggered refreshes still use the
        // helper's new layout; the frozen frame applies only to reopening.
        picker.content.search.stringValue = "tab"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        deliver(previous: "session:c", current: "session:a", query: "tab", sessionOrder: ["c", "b", "a"])
        try check(picker.items.map(\.id) == ["session:c", "session:c/tab", "session:b", "session:b/tab", "session:a", "session:a/tab"],
                  "Cached opening order overrode a newly ranked search")
        picker.clearSearch()
        deliver(previous: "session:b", current: "session:a")
        picker.sendAction("rename", target: picker.items[0], extra: ["value": "Renamed fixture"])
        picker.receive(["id": picker.actionRequest!, "type": "action_done", "operation": "rename", "close_picker": false])
        deliver(previous: "session:b", current: "session:a", sessionOrder: ["b", "a", "c"])
        try check(picker.items.map(\.id) == ["session:b", "session:b/tab", "session:a", "session:a/tab", "session:c", "session:c/tab"],
                  "Mutation refresh unexpectedly retained the opening's old layout")
        picker.refresh()
        deliver(previous: "session:b", current: "session:a")

        // Deliberate navigation among cached rows wins over the default.
        // The selected identity survives the refresh even when preferred
        // history changes, and early Enter activates exactly that identity.
        picker.open(context: originA)
        picker.move(1)
        try check(selectedID() == "session:b/tab", "Cached rows could not be navigated while opening")
        picker.accept()
        deliver(previous: "session:c", current: "session:a")
        try check(activatedTargets() == ["session:c", "session:b/tab"] && selectedID() == "session:b/tab",
                  "Fresh preferred selection overwrote deliberate cached navigation")
        clearActivation()

        picker.open(context: originA)
        picker.move(1)
        try check(selectedID() == "session:c/tab", "Removal fixture selected the wrong cached row")
        picker.accept()
        deliver(previous: "session:b", current: "session:a", omit: "session:c/tab")
        try check(activatedTargets().count == 2,
                  "Removed cached selection silently activated another target")

        // Editing a search cancels the queued opening Enter. The eventual
        // response may start a query but must never switch sessions itself.
        picker.open(context: originA)
        picker.accept()
        picker.content.search.stringValue = "tab"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        deliver(previous: "session:c", current: "session:a")
        deliver(previous: "session:c", current: "session:a", query: "tab")
        try check(activatedTargets().count == 2 && picker.activation == nil,
                  "Typing did not cancel the queued opening Enter")

        picker.open(context: originA)
        picker.accept()
        picker.changeScope(1)
        deliver(previous: "session:c", current: "session:a")
        deliver(previous: "session:c", current: "session:a", scope: "session")
        try check(activatedTargets().count == 2 && picker.activation == nil,
                  "Changing scope did not cancel the queued opening Enter")

        picker.changeScope(0)
        deliver(previous: "session:c", current: "session:a")

        picker.open(context: originA)
        picker.accept()
        let hiddenOpeningOrder = picker.items.map(\.id)
        picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
        deliver(previous: "session:c", current: "session:a", sessionOrder: ["c", "b", "a"])
        try check(activatedTargets().count == 2 && picker.activation == nil,
                  "Hiding the picker after changing apps did not cancel the queued Enter")
        try check(picker.openingItems.map(\.id) == hiddenOpeningOrder,
                  "A hidden opening reply reordered the cache for the next invocation")

        picker.open(context: originA)
        picker.accept()
        picker.showError("Synthetic collection failure")
        deliver(previous: "session:c", current: "session:a")
        try check(activatedTargets().count == 2 && picker.activation == nil,
                  "A collection error did not cancel the queued opening Enter")

        // Cached selection is made visible before presentation, instead of
        // retaining a lower viewport and scrolling only after refresh.
        picker.open(context: originA)
        deliver(previous: "session:c", current: "session:a", extraRows: 40)
        picker.content.layoutSubtreeIfNeeded()
        picker.content.table.scrollRowToVisible(picker.items.count - 1)
        try check(picker.content.scroll.contentView.bounds.minY > 0,
                  "Scrolling fixture did not leave the prior invocation below the first row")
        picker.open(context: originA)
        let selected = picker.content.table.selectedRow
        try check(selectedID() == "session:c" && picker.content.table.visibleRect.intersects(picker.content.table.rect(ofRow: selected)),
                  "Cached selected session was not visible in the immediate opening frame")
        deliver(previous: "session:c", current: "session:a", extraRows: 40)

        picker.open(context: ["client_id": "client:two", "session_id": "session:a"])
        try checkLoadingEmpty("different client")
        for context in [[:], ["client_id": "client:one"], ["session_id": "session:a"],
                        ["client_id": "", "session_id": "session:a"],
                        ["client_id": "client:one", "session_id": ""]] {
            picker.open(context: context)
            deliver(previous: "session:b", current: "session:a")
            picker.open(context: context)
            try checkLoadingEmpty("unknown origin \(context)")
        }
        // Enter is also remembered on the first invocation, before there is
        // any cached selection to display.
        picker.open(context: ["client_id": "client:cold", "session_id": "session:a"])
        try checkLoadingEmpty("cold Enter fixture")
        let beforeColdEnter = activatedTargets().count
        picker.accept()
        deliver(previous: "session:c", current: "session:a")
        try check(activatedTargets().count == beforeColdEnter + 1 && activatedTargets().last == "session:c"
                  && selectedID() == "session:c", "Cold opening dropped the first Enter")
        clearActivation()

        // Change the theme on the same controller and retained view instances.
        // Palette refresh must not reopen the picker or disturb the work in it.
        picker.open(context: originA)
        deliver(previous: "session:b", current: "session:a")
        picker.content.search.stringValue = "existing query"
        picker.scope = "window"
        picker.content.fieldIndex = 1
        picker.content.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        picker.content.setPreviewVisible(true)
        picker.content.showPreview(title: "Retained preview", detail: "Fixture", text: "Preview remains intact")
        let dashboard = picker.ensureDashboard()
        dashboard.moveSelection(2)
        let dashboardSelection = dashboard.selectedActionID
        let pending = picker.pending
        let identities = picker.items.map(\.id)
        let displayedRequest = picker.displayedRequest
        let content = picker.content
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let previewText = descendants(content).compactMap { $0 as? NSTextView }
            .first { $0.string == "Preview remains intact" }!
        func sameColor(_ actual: NSColor?, _ expected: NSColor) -> Bool {
            guard let actual = actual?.usingColorSpace(.sRGB),
                  let expected = expected.usingColorSpace(.sRGB) else { return false }
            return abs(actual.redComponent - expected.redComponent) < 0.0001
                && abs(actual.greenComponent - expected.greenComponent) < 0.0001
                && abs(actual.blueComponent - expected.blueComponent) < 0.0001
                && abs(actual.alphaComponent - expected.alphaComponent) < 0.0001
        }
        let themes = [
            RexTheme(isDark: false, name: "Light", background: .white, foreground: .black, accent: .systemBlue),
            RexTheme(isDark: true, name: "Dark", background: .black, foreground: .white, accent: .systemOrange),
            RexTheme(isDark: true, name: "Custom", background: NSColor(srgbRed: 0.11, green: 0.08, blue: 0.22, alpha: 1),
                     foreground: NSColor(srgbRed: 0.89, green: 0.91, blue: 0.81, alpha: 1),
                     accent: NSColor(srgbRed: 0.31, green: 0.85, blue: 0.75, alpha: 1))
        ]
        for theme in themes {
            picker.applyTheme(theme)
            try check(picker.panel.appearance?.bestMatch(from: [.darkAqua, .aqua]) == (theme.isDark ? .darkAqua : .aqua),
                      "\(theme.name): panel appearance did not follow Rex")
            try check(sameColor(content.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)), theme.background),
                      "\(theme.name): existing picker retained its old CG background")
            try check(sameColor(dashboard.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)), theme.background),
                      "\(theme.name): detached dashboard retained its old CG background")
            try check(sameColor(content.search.textColor, theme.foreground) && sameColor(previewText.textColor, theme.foreground),
                      "\(theme.name): retained search/preview colors did not update")
            try check(picker.content === content && picker.items.map(\.id) == identities
                      && content.search.stringValue == "existing query" && picker.scope == "window"
                      && content.fieldIndex == 1 && content.table.selectedRow == 1
                      && content.previewVisible && previewText.string == "Preview remains intact"
                      && dashboard.selectedActionID == dashboardSelection,
                      "\(theme.name): theme switching changed picker navigation or preview state")
            try check(picker.pending == pending && picker.displayedRequest == displayedRequest,
                      "\(theme.name): theme switching issued a query or invalidated current results")
            picker.applyTheme(theme)
            try check(picker.pending == pending && !picker.panel.isVisible,
                      "\(theme.name): repeated theme application changed state or presented a window")
        }
        // A confirmation can remain attached while the appearance changes.
        // Keep both windows outside the desktop and dispatch no system input.
        picker.themeTimer?.invalidate()
        picker.panel.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        let sheet = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 100),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        picker.panel.beginSheet(sheet)
        defer {
            picker.panel.endSheet(sheet)
            sheet.orderOut(nil)
            sheet.close()
        }
        try check(picker.panel.attachedSheet === sheet, "Offscreen confirmation sheet did not attach")
        for theme in themes.prefix(2) {
            picker.applyTheme(theme)
            try check(sheet.appearance?.bestMatch(from: [.darkAqua, .aqua]) == (theme.isDark ? .darkAqua : .aqua),
                      "\(theme.name): attached confirmation kept its previous appearance")
            try check(picker.pending == pending && content.search.stringValue == "existing query"
                      && content.table.selectedRow == 1,
                      "\(theme.name): confirmation theme refresh disturbed picker state")
        }
        print("Opening checks passed: lazy project search, unchanged cached frame across shuffled catalogs, previous-session selection, deferred Enter, navigation/typing and controller/sheet themes")
    }

    /// M-809: the config-load prewarm warms the process hidden, fills the opening
    /// cache from one local collection and builds row views offscreen. Cmd+Q
    /// hides; only Quit in the Actions menu and SIGTERM end the process.
    private static func prewarmChecks() throws {
        var template = Array("/tmp/imux-prewarm-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw TestFailure(description: "Cannot create a trace directory") }
        let root = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var pickers: [PickerApplication] = []
        defer { for picker in pickers { picker.panel.orderOut(nil); picker.panel.close() } }
        let screens = ScreenGuard()
        var activations = 0
        func makePicker(_ name: String) -> PickerApplication {
            let picker = PickerApplication()
            picker.settings.traceEnabled = { true }
            picker.trace.log = PickerTraceLog(directory: root.appendingPathComponent(name))
            picker.trace.keyAge = KeyAgeReader(warm: true) { 0.5 }
            picker.trace.processAgeMS = { 1234.5 }
            picker.frontmostApplication = { nil }
            picker.activateOrigin = { _ in activations += 1 }
            picker.setupPanel()
            picker.panel.isReleasedWhenClosed = false
            screens.watch(picker.panel, name)
            pickers.append(picker)
            return picker
        }
        func records(_ picker: PickerApplication, _ count: Int) -> [[String: Any]] {
            var parsed: [[String: Any]] = []
            let end = Date().addingTimeInterval(3)
            repeat {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                picker.trace.log.drain()
                let text = (try? String(contentsOf: picker.trace.log.currentFile, encoding: .utf8)) ?? ""
                parsed = text.split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? [:] }
            } while parsed.count < count && Date() < end
            return parsed
        }
        func raw(_ picker: PickerApplication) -> String {
            picker.trace.log.drain()
            return (try? String(contentsOf: picker.trace.log.currentFile, encoding: .utf8)) ?? ""
        }
        let rows: [[String: Any]] = [
            ["id": "session:a", "kind": "session", "title": "Alpha secret"],
            ["id": "session:a/tab", "kind": "window", "title": "Alpha tab", "parent_id": "session:a", "path": "/Users/secret/alpha"],
            ["id": "session:b", "kind": "session", "title": "Beta"],
            ["id": "session:b/tab", "kind": "window", "title": "Beta tab", "parent_id": "session:b"],
        ]
        let ids = rows.map { $0["id"] as? String ?? "" }
        func results(_ id: Int, clientID: String? = nil) -> [String: Any] {
            var message: [String: Any] = ["id": id, "type": "results", "query": "", "scope": "all", "search_field": "all",
                                          "action_filter": "", "preferred_id": "session:b", "matched": rows.count,
                                          "total": rows.count, "shown_matches": rows.count, "rows": rows,
                                          "dashboard": ["sessions": 2, "tabs": 2]]
            if let clientID { message["client_id"] = clientID }
            return message
        }
        func opens(_ picker: PickerApplication) -> [[String: Any]] {
            picker.backend.requests.filter { $0.type == "open" }.map(\.fields)
        }
        func prewarmEvent() -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(NSAppleEventDescriptor(string: "interdimux-picker://prewarm"), forKeyword: keyDirectObject)
            return event
        }
        let press = "interdimux-picker://open?client_id=client%3Achosen&session_id=session%3Aa&origin=key&press=ab-1"
        guard let pressed = PickerTrigger.parse(press, transport: .socket),
              let prewarmLine = PickerTrigger.parse("interdimux-picker://prewarm", transport: .socket) else {
            throw TestFailure(description: "Unparsed trigger")
        }

        // Only a --prewarm launch skips the launch timer; Finder and `open -a` keep it.
        let executable = "/Applications/Interdimux Picker.app/Contents/MacOS/InterdimuxPicker"
        try check(PickerLaunch.prewarms([executable, "--prewarm"]) && !PickerLaunch.prewarms([executable])
                  && !PickerLaunch.prewarms([executable, "--dashboard"])
                  && !PickerLaunch.prewarms([executable, "--prewarm", "--benchmark-open-output", "/tmp/x.json"]),
                  "Only a non-automated --prewarm launch may skip the launch timer")
        var presented = testPanelPresentations
        let finder = makePicker("finder")
        finder.launchTimerFired(dashboard: false)
        try check(opens(finder).count == 1 && testPanelPresentations == presented + 1,
                  "A launch without --prewarm must still open the picker from its timer")
        // The launch decision itself: any other launch (Finder, `open -a`,
        // --dashboard) schedules the 0.15 s timer, which opens its surface...
        for (arguments, dashboard) in [([executable], false), ([executable, "--dashboard"], true)] {
            let launched = makePicker("launch-\(dashboard)")
            var scheduled: [(delay: TimeInterval, work: () -> Void)] = []
            launched.beginLaunch(arguments: arguments) { scheduled.append(($0, $1)) }
            try check(scheduled.count == 1 && scheduled[0].delay == 0.15 && launched.backend.requests.isEmpty,
                      "A launch without --prewarm must schedule the launch timer and send nothing yet: \(arguments)")
            presented = testPanelPresentations
            scheduled[0].work()
            try check(opens(launched).count == 1 && opens(launched)[0]["preview_only"] == nil
                      && testPanelPresentations == presented + 1 && launched.dashboardVisible == dashboard,
                      "The launch timer must open the requested surface: \(arguments)")
        }
        // ...while a --prewarm launch prewarms at once and schedules nothing,
        // so a URL arriving after 0.15 s can never find the panel shown.
        let launchedHidden = makePicker("launch-prewarm")
        var hiddenScheduled = 0
        presented = testPanelPresentations
        launchedHidden.beginLaunch(arguments: [executable, "--prewarm"]) { _, _ in hiddenScheduled += 1 }
        try check(hiddenScheduled == 0 && opens(launchedHidden).count == 1
                  && opens(launchedHidden)[0]["preview_only"] as? Bool == true && launchedHidden.prewarmRequest != nil
                  && testPanelPresentations == presented, "A --prewarm launch must prewarm at once and schedule no timer")
        // A benchmark, capture or fixture run opens only from its launch timer:
        // a prewarm reaching it by call, socket line or URL changes nothing.
        let automated = makePicker("automated")
        automated.launchArguments = [executable, "--benchmark-open-output", "/tmp/x.json"]
        var automatedTimer: [() -> Void] = []
        automated.beginLaunch(arguments: automated.launchArguments + ["--prewarm"]) { automatedTimer.append($1) }
        automated.prewarm()
        automated.handle(prewarmLine)
        automated.openURL(prewarmEvent(), withReplyEvent: NSAppleEventDescriptor.null())
        try check(automated.backend.requests.isEmpty && automated.prewarmRequest == nil && !automated.prewarmed
                  && !automated.hasOpened && !automated.trace.prewarmed && automatedTimer.count == 1,
                  "An automation run took a prewarm: \(automated.backend.requests)")
        presented = testPanelPresentations
        automatedTimer[0]()
        try check(opens(automated).count == 1 && opens(automated)[0]["preview_only"] == nil
                  && testPanelPresentations == presented + 1,
                  "An automation run that received a prewarm must still open from its launch timer")

        // prewarm(): one `open` with an empty context and preview_only, nothing shown, nothing armed.
        let warm = makePicker("warm")
        presented = testPanelPresentations
        warm.prewarm()
        let first = opens(warm)
        try check(warm.backend.requests.count == 1 && first.count == 1 && first[0].count == 2
                  && (first[0]["context"] as? [String: String]) == [:] && first[0]["preview_only"] as? Bool == true,
                  "prewarm() must send exactly one open with an empty context and preview_only: \(warm.backend.requests)")
        try check(testPanelPresentations == presented && !warm.panel.isVisible && warm.dashboard != nil
                  && warm.themeTimer == nil && warm.remotePollWork == nil && warm.projectSearchWork == nil
                  && warm.previewWork == nil && !warm.projectSearchVisible && warm.prewarmRequest == warm.backend.serial,
                  "prewarm() presented the panel, armed a timer or started project search")
        // A repeated prewarm, by call, socket line or URL, and the launch timer are no-ops.
        warm.prewarm()
        warm.handle(prewarmLine)
        warm.openURL(prewarmEvent(), withReplyEvent: NSAppleEventDescriptor.null())
        warm.launchTimerFired(dashboard: false)
        try check(warm.backend.requests.count == 1 && testPanelPresentations == presented,
                  "A second prewarm or the launch timer sent or showed something")

        // The reply fills the cache and builds row views offscreen, before any open().
        let statusBefore = warm.content.status.stringValue
        warm.receive(results(warm.prewarmRequest ?? -1, clientID: "client:chosen"))
        try check(warm.prewarmRequest == nil && warm.openingClientID == "client:chosen" && warm.openingSessionID == nil
                  && warm.openingServer == nil && warm.openingItems.map(\.id) == ids && warm.openingTree.count == ids.count
                  && warm.openingTotal == ids.count && warm.dashboardSummary.sessions == 2,
                  "The prewarm reply did not fill the opening cache")
        var rowViews = 0, transparentRows = 0
        warm.content.table.enumerateAvailableRowViews { view, _ in
            rowViews += 1
            if view.alphaValue < 1 { transparentRows += 1 }
        }
        try check(warm.content.table.numberOfRows == warm.openingItems.count && rowViews > 0,
                  "The prewarm built no table rows or row views: \(warm.content.table.numberOfRows) rows, \(rowViews) views")
        // M-807: AppKit's default insert would leave them at alpha 0 in the hidden panel.
        try check(transparentRows == 0, "The prewarm built \(transparentRows) transparent row views")
        try check(testPanelPresentations == presented && !warm.panel.isVisible && !warm.loading
                  && warm.content.status.stringValue == statusBefore, "The prewarm reply touched the panel")
        var trace = records(warm, 1)
        let prewarmText = raw(warm)
        try check(trace.count == 1 && Set(trace[0].keys) == Set(PickerOpenTracer.prewarmKeys)
                  && trace[0]["event"] as? String == "prewarm" && trace[0]["outcome"] as? String == "rows"
                  && trace[0]["ok"] as? Bool == true && (trace[0]["row_count"] as? NSNumber)?.intValue == ids.count
                  && (trace[0]["collect_ms"] as? NSNumber) != nil
                  && (trace[0]["process_age_ms"] as? NSNumber)?.doubleValue == 1234.5,
                  "Expected one prewarm record with every key: \(prewarmText)")
        let positions = PickerOpenTracer.prewarmKeys.compactMap { prewarmText.range(of: "\"\($0)\":")?.lowerBound }
        try check(positions.count == PickerOpenTracer.prewarmKeys.count && positions == positions.sorted(),
                  "Prewarm record keys are not in the documented order: \(prewarmText)")
        for secret in ["secret", "Alpha", "session:", "client:"] {
            try check(!prewarmText.contains(secret), "The prewarm record leaked \(secret): \(prewarmText)")
        }

        // The first press naming the returned client shows the cached rows in
        // its first frame, and the open trace calls the process prewarmed.
        presented = testPanelPresentations
        warm.handle(pressed)
        try check(warm.backend.stops == 0 && opens(warm).count == 2
                  && (opens(warm)[1]["context"] as? [String: String]) == ["client_id": "client:chosen", "session_id": "session:a"],
                  "The first press must reuse the prewarmed helper with its own context")
        let selected = warm.content.table.selectedRow
        try check(warm.items.map(\.id) == ids && warm.content.table.numberOfRows == ids.count
                  && warm.items.indices.contains(selected) && warm.items[selected].id == "session:b"
                  && warm.items.filter { $0.kind == "session" && $0.current }.map(\.id) == ["session:a"]
                  && warm.loading && warm.content.empty.isHidden && testPanelPresentations == presented + 1,
                  "The first press after a prewarm did not show the cached rows at once")
        warm.receive(results(warm.pending))
        trace = records(warm, 2)
        try check(trace.count == 2 && trace[1]["event"] as? String == "open" && trace[1]["process_state"] as? String == "prewarmed"
                  && trace[1]["cached_rows"] as? Bool == true && trace[1]["outcome"] as? String == "rows",
                  "The first open after a prewarm must be traced as prewarmed with cached rows: \(raw(warm))")
        // Once anything opened, a prewarm changes nothing.
        let sent = warm.backend.requests.count
        warm.handle(prewarmLine)
        try check(warm.backend.requests.count == sent, "A prewarm after an open sent a request")

        // A press naming another client shrinks the table, as for any first open.
        let other = makePicker("other")
        other.prewarm()
        other.receive(results(other.prewarmRequest ?? -1, clientID: "client:chosen"))
        other.open(context: ["client_id": "client:another", "session_id": "session:a"])
        try check(other.items.isEmpty && other.content.table.numberOfRows == 0 && other.loading && !other.content.empty.isHidden,
                  "Another client reused the prewarmed rows")
        // An older helper echoes no client: nothing is reused.
        let older = makePicker("older")
        older.prewarm()
        older.receive(results(older.prewarmRequest ?? -1))
        try check(older.openingClientID == nil && older.content.table.numberOfRows == ids.count,
                  "A reply without client_id must still build rows but name no client")
        older.open(context: ["client_id": "client:chosen", "session_id": "session:a"])
        try check(older.items.isEmpty && older.content.table.numberOfRows == 0, "An older helper's prewarm reused rows")

        // No local app (or several, or Rex down): silent, and the next open is a first open.
        let failed = makePicker("failed")
        failed.prewarm()
        let reason = "No local macOS Rex app client is connected"
        failed.receive(["id": failed.prewarmRequest ?? -1, "type": "error", "message": reason])
        try check(failed.prewarmRequest == nil && failed.openingClientID == nil && failed.items.isEmpty
                  && failed.content.status.stringValue != reason && failed.content.emptyDetail.stringValue != reason
                  && failed.content.emptyTitle.stringValue != "Couldn’t connect" && !failed.panel.isVisible,
                  "A failed prewarm showed an error")
        failed.handle(pressed)
        try check(failed.items.isEmpty && failed.content.table.numberOfRows == 0 && failed.loading && !failed.content.empty.isHidden
                  && failed.content.emptyTitle.stringValue == "Opening workspace…" && failed.backend.stops == 0
                  && opens(failed).count == 2, "After a failed prewarm the next open must behave as a first open")
        failed.receive(results(failed.pending))
        trace = records(failed, 2)
        try check(trace.count == 2 && trace[0]["outcome"] as? String == "error" && trace[0]["ok"] as? Bool == false
                  && trace[0]["row_count"] is NSNull && (trace[0]["collect_ms"] as? NSNumber) != nil
                  && trace[1]["process_state"] as? String == "prewarmed" && trace[1]["cached_rows"] as? Bool == false,
                  "A failed prewarm must be traced as error, then an uncached prewarmed open: \(raw(failed))")
        // The helper stopping during the prewarm is silent too.
        let lost = makePicker("lost")
        lost.prewarm()
        lost.helperFailed("The search helper stopped. Press ⌘R to reconnect.")
        try check(lost.prewarmRequest == nil && !lost.content.status.stringValue.contains("search helper")
                  && lost.content.emptyTitle.stringValue != "Couldn’t connect", "A helper lost during the prewarm showed an error")

        // A press during the prewarm collection never queues behind it: the
        // prewarm's helper is stopped once, and the press opens at once.
        let busy = makePicker("busy")
        busy.prewarm()
        let prewarmID = busy.prewarmRequest
        presented = testPanelPresentations
        busy.handle(pressed)
        try check(busy.backend.stops == 1 && busy.prewarmRequest == nil && opens(busy).count == 2
                  && busy.pending != prewarmID && busy.openingRequest == busy.pending
                  && (opens(busy)[1]["context"] as? [String: String]) == ["client_id": "client:chosen", "session_id": "session:a"]
                  && opens(busy)[1]["native_catalog"] as? Bool == true && testPanelPresentations == presented + 1,
                  "A press during the prewarm must stop its helper once and open at once")
        busy.receive(results(busy.pending))
        trace = records(busy, 2)
        try check(trace.count == 2 && trace[0]["event"] as? String == "prewarm" && trace[0]["outcome"] as? String == "abandoned"
                  && trace[0]["collect_ms"] is NSNull && trace[1]["process_state"] as? String == "prewarmed",
                  "An abandoned prewarm must be traced as abandoned: \(raw(busy))")

        // Cmd+Q hides the picker and the dashboard; only Quit ends the process.
        let quit = makePicker("quit")
        var terminations = 0
        quit.terminateApp = { terminations += 1 }
        quit.open(context: ["client_id": "client:one"])
        quit.receive(results(quit.pending))
        try orderInOffscreen(quit.panel, opaque: false)
        activations = 0
        try check(quit.command("q") && !quit.panel.isVisible && terminations == 0 && activations == 1,
                  "Cmd+Q in the picker must hide it and return focus, not quit")
        quit.open(context: ["client_id": "client:one"], dashboard: true)
        quit.receive(results(quit.pending))
        try orderInOffscreen(quit.panel, opaque: false)
        try check(quit.dashboardVisible && quit.command("q") && !quit.panel.isVisible && terminations == 0 && activations == 2,
                  "Cmd+Q in the dashboard must hide it, not quit")
        quit.setupMenu()
        let appMenu = NSApp.mainMenu?.items.first?.submenu?.items ?? []
        try check(appMenu.contains { $0.title == "Quit Interdimux Picker" } && !appMenu.contains { $0.keyEquivalent == "q" },
                  "The app menu's Quit must keep its title and lose Cmd+Q")
        quit.open(context: ["client_id": "client:one"])
        quit.receive(results(quit.pending))
        var menu: [NSMenuItem] = []
        var poppedIn: NSView?
        quit.popUpActions = { tracked, button in
            menu = tracked.items
            poppedIn = button
            quit.menuChoice = "quit"
        }
        try check(quit.command("k") && poppedIn === quit.content.actions, "Cmd+K must pop the Actions menu up under its button")
        let quitIndex = menu.lastIndex { $0.representedObject as? String == "quit" }
        try check(quitIndex.map { $0 > 0 && $0 == menu.count - 1 && menu[$0 - 1].isSeparatorItem
                                  && menu[$0].title == "Quit Interdimux Picker" && menu[$0].isEnabled } == true,
                  "The Actions menu must end with a separator and Quit Interdimux Picker")
        try check(terminations == 1, "Quit in the Actions menu must end the process")
        // Quit names no target: rows arriving while the menu is open (the
        // opening collection still loading) change the selection but must not
        // discard it.
        quit.open(context: ["client_id": "client:one"])
        let loadingRequest = quit.pending
        let loadingAtMenu = quit.loading && quit.selectedItem == nil
        var selectedDuringMenu: String?
        quit.popUpActions = { _, _ in
            quit.receive(results(loadingRequest))
            selectedDuringMenu = quit.selectedItem?.id
            quit.menuChoice = "quit"
        }
        quit.showActions()
        try check(loadingAtMenu && selectedDuringMenu != nil && terminations == 2,
                  "Quit chosen while the opening rows arrived must still end the process")
        // A row's context menu acts on that row only: it offers no Quit.
        var rowMenu: [NSMenuItem] = []
        let row = quit.items.firstIndex { !$0.contextOnly } ?? -1
        quit.showRowActions(row) { rowMenu = $0.items }
        try check(!rowMenu.isEmpty && !rowMenu.contains { $0.representedObject as? String == "quit" || $0.title.hasPrefix("Quit") }
                  && rowMenu.last?.isSeparatorItem == false && terminations == 2, "A row's context menu must not offer Quit")
        quit.panel.orderOut(nil)

        // A hidden application is unhidden, without activating anything,
        // before the panel is ordered in; a visible one is left alone.
        let hidden = makePicker("hidden")
        var appHidden = true
        var unhiddenAt: [Int] = []
        hidden.isAppHidden = { appHidden }
        hidden.unhideApp = { unhiddenAt.append(testPanelPresentations); appHidden = false }
        activations = 0
        presented = testPanelPresentations
        hidden.open(context: ["client_id": "client:one"])
        try check(unhiddenAt == [presented] && testPanelPresentations == presented + 1 && activations == 0,
                  "open() must unhide a hidden application once, before ordering the panel in, and activate nothing")
        hidden.receive(results(hidden.pending))
        hidden.open(context: ["client_id": "client:one"])
        try check(unhiddenAt.count == 1 && testPanelPresentations == presented + 2, "open() unhid an application that was not hidden")

        // SIGTERM (restart.sh) quits like the Quit item, through terminateApp;
        // the signal itself is ignored, so this process keeps running.
        let signalled = makePicker("signalled")
        var signalTerminations = 0
        signalled.terminateApp = { signalTerminations += 1 }
        signalled.installTerminationHandler()
        let source = signalled.terminationSignal
        signalled.installTerminationHandler()
        try check(source != nil && signalled.terminationSignal === source, "A second install replaced the SIGTERM source")
        kill(getpid(), SIGTERM)
        let signalDeadline = Date().addingTimeInterval(3)
        while signalTerminations == 0 && Date() < signalDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        signalled.terminationSignal?.cancel()
        signalled.terminationSignal = nil
        signal(SIGTERM, SIG_DFL)
        try check(signalTerminations == 1, "SIGTERM must quit through terminateApp, once: \(signalTerminations)")
        try screens.verify()
        print("Prewarm checks passed: --prewarm prewarms at once and schedules no timer, other launches schedule it, automation runs ignore a prewarm, one preview_only open with an empty context, nothing shown or armed, repeated prewarm by call/socket/URL and launch timer are no-ops, cache and row views built offscreen, prewarm record and privacy, first press shows cached rows traced as prewarmed, another client or an older helper reuses nothing, silent error and helper loss, a press during the collection stops the helper once, Cmd+Q hides picker and dashboard, Cmd+K's Quit ends the process even while rows arrive, row menus offer no Quit, a hidden app is unhidden before the panel shows, SIGTERM quits through terminateApp")
    }

    /// M-807: an update that changes the row count runs without AppKit's row
    /// fade. Inserted rows are opaque at once, removed row views go at once,
    /// and rows already present keep their row views and opacity. The panel
    /// is never ordered in, as for the prewarm (M-809), which is where AppKit's
    /// default path leaves inserted rows transparent. RowInsertFade must reach
    /// the table update as `fade`; what AppKit then does with it is printed,
    /// not checked, since offscreen fade timing is unreliable.
    private static func rowInsertFade() throws {
        var template = Array("/tmp/imux-row-fade-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw TestFailure(description: "Cannot create a trace directory") }
        let root = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var pickers: [PickerApplication] = []
        defer { for picker in pickers { picker.panel.orderOut(nil); picker.panel.close() } }
        let build = "20261123T120000Z"
        // The `fade` each picker's count changes passed to the table update.
        var updates: [ObjectIdentifier: [Bool]] = [:]
        func makePicker(_ name: String, fade: Bool = false, probe: Bool = false) -> PickerApplication {
            let picker = PickerApplication()
            picker.settings.rowInsertFade = { fade }
            picker.settings.rowFadeProbe = { probe }
            let id = ObjectIdentifier(picker), real = picker.noteRowCountChange
            picker.noteRowCountChange = { table, fade in
                updates[id, default: []].append(fade)
                real(table, fade)
            }
            picker.trace.log = PickerTraceLog(directory: root.appendingPathComponent(name))
            picker.trace.build = build
            picker.setupPanel()
            picker.panel.isReleasedWhenClosed = false
            pickers.append(picker)
            return picker
        }
        // A new query per reply, as typing and deleting query text do.
        func deliver(_ picker: PickerApplication, _ count: Int, query: String) {
            if picker.content.search.stringValue != query {
                picker.content.search.stringValue = query
                picker.query()
            }
            let rows = (0..<count).map { ["id": "session:secret-\($0)", "kind": "session",
                                          "title": "Secret \($0)", "path": "/Users/secret/\($0)"] }
            picker.receive(["id": picker.pending, "type": "results", "rows": rows, "query": query,
                            "matched": count, "total": count, "shown_matches": count])
            picker.content.layoutSubtreeIfNeeded()
        }
        func rowViews(_ picker: PickerApplication) -> [Int: NSTableRowView] {
            var views: [Int: NSTableRowView] = [:]
            picker.content.table.enumerateAvailableRowViews { view, row in views[row] = view }
            return views
        }
        // Row views still in the table, including any AppKit keeps to fade out.
        func attachedRowViews(_ picker: PickerApplication) -> Int {
            picker.content.table.subviews.filter { $0 is NSTableRowView && !$0.isHidden }.count
        }
        func spin(_ seconds: TimeInterval) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }

        // The fixed path, the default.
        let picker = makePicker("fixed")
        try check(!PickerSettings().rowInsertFade() && !PickerSettings().rowFadeProbe(),
                  "The row fade or its probe is on by default")
        picker.open(context: ["client_id": "client:one"])
        deliver(picker, 6, query: "")
        let first = rowViews(picker)
        try check(picker.content.table.numberOfRows == 6 && first.count == 6 && first.values.allSatisfy { $0.alphaValue == 1 },
                  "The first rows were not opaque at once: \(first.mapValues(\.alphaValue))")
        deliver(picker, 46, query: "secret")
        var grown = rowViews(picker)
        let inserted = grown.filter { $0.key >= 6 }
        try check(picker.content.table.numberOfRows == 46 && inserted.count > 0
                  && grown.values.allSatisfy { $0.alphaValue == 1 },
                  "Rows inserted by a 6 → 46 update were not opaque at once: \(grown.mapValues(\.alphaValue))")
        try check(first.allSatisfy { grown[$0.key] === $0.value && $0.value.alphaValue == 1 },
                  "Rows present before the update lost their row views or their opacity")
        spin(0.05)
        grown = rowViews(picker)
        try check(grown.values.allSatisfy { $0.alphaValue == 1 } && first.values.allSatisfy { $0.alphaValue == 1 },
                  "A row's opacity changed after the update: \(grown.mapValues(\.alphaValue))")
        deliver(picker, 3, query: "secret 1")
        let shrunk = rowViews(picker)
        try check(picker.content.table.numberOfRows == 3 && picker.items.count == 3
                  && Set(shrunk.keys) == [0, 1, 2] && attachedRowViews(picker) == 3
                  && shrunk.values.allSatisfy { $0.alphaValue == 1 },
                  "Removed rows stayed in the table: \(attachedRowViews(picker)) row views for 3 rows")
        try check(updates[ObjectIdentifier(picker)] == [false, false, false],
                  "The default count changes did not take the path without the fade: \(updates[ObjectIdentifier(picker)] ?? [])")

        // RowInsertFade restores AppKit's fade: every count change, growing or
        // shrinking, takes the plain noteNumberOfRowsChanged path. What AppKit
        // does with it is informational: it documents the behaviour the
        // default removes, and is not reliable offscreen.
        let faded = makePicker("fade", fade: true)
        faded.open(context: ["client_id": "client:one"])
        deliver(faded, 6, query: "")
        deliver(faded, 46, query: "secret")
        let fadedInserted = rowViews(faded).filter { $0.key >= 6 }.values
        let transparent = fadedInserted.filter { $0.alphaValue < 1 }.count
        deliver(faded, 3, query: "secret 1")
        let lingering = attachedRowViews(faded) - rowViews(faded).count
        try check(updates[ObjectIdentifier(faded)] == [true, true, true],
                  "RowInsertFade did not reach the table update: \(updates[ObjectIdentifier(faded)] ?? [])")
        print("Row fade (informational): with RowInsertFade, \(transparent) of \(fadedInserted.count) inserted row views below alpha 1 at once, \(lingering) removed row views kept after shrinking")

        // The probe: one row_fade record per update that grew the list.
        func records(_ picker: PickerApplication, _ count: Int) -> (raw: String, parsed: [[String: Any]]) {
            var text = ""
            var parsed: [[String: Any]] = []
            let end = Date().addingTimeInterval(3)
            repeat {
                spin(0.02)
                picker.trace.log.drain()
                text = (try? String(contentsOf: picker.trace.log.currentFile, encoding: .utf8)) ?? ""
                parsed = text.split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? [:] }
            } while parsed.count < count && Date() < end
            return (text, parsed)
        }
        func samples(_ record: [String: Any]) -> [[String: Any]] { record["samples"] as? [[String: Any]] ?? [] }
        func values(_ samples: [[String: Any]], _ key: String) -> [Double?] {
            samples.map { ($0[key] as? NSNumber)?.doubleValue }
        }
        let probed = makePicker("probe", probe: true)
        probed.open(context: ["client_id": "client:one"])
        deliver(probed, 6, query: "")
        spin(0.3)
        deliver(probed, 46, query: "secret")
        // Mark the first inserted row, so the record shows which row was
        // sampled: the fixed path never animates, so the mark stays.
        let marked = rowViews(probed)[6]
        try check(marked != nil, "The 6 → 46 update made no row view for row 6")
        marked?.alphaValue = 0.25
        spin(0.3)
        // Neither a shrink nor an unchanged count writes a record.
        deliver(probed, 3, query: "secret 1")
        deliver(probed, 3, query: "secret 2")
        spin(0.3)
        let probe = records(probed, 2)
        try check(probe.parsed.count == 2, "Expected one row_fade record per growing update: \(probe.raw)")
        for record in probe.parsed {
            // The test panel is never ordered in, as for a prewarm.
            try check(Set(record.keys) == Set(PickerRowFadeProbe.keys) && record["v"] as? Int == 1
                      && record["event"] as? String == "row_fade" && record["build"] as? String == build
                      && record["fade"] as? Bool == false && record["visible"] as? Bool == false
                      && (record["t"] as? String)?.hasSuffix("Z") == true,
                      "A row_fade record lost its fields: \(record)")
            let taken = samples(record)
            try check(taken.map { ($0["ms"] as? NSNumber)?.intValue } == [0, 16, 33, 100, 250]
                      && taken.allSatisfy { Set($0.keys) == PickerRowFadeProbe.sampleKeys },
                      "A row_fade record has the wrong samples: \(taken)")
            let at = values(taken, "at_ms").compactMap { $0 }
            // Within rounding: a dispatch timer never fires before its deadline.
            try check(at.count == 5 && zip(at.dropFirst(), [16.0, 33, 100, 250]).allSatisfy { $0 >= $1 - 0.5 },
                      "A sample ran before its delay: \(at)")
        }
        let opening = probe.parsed[0], growth = probe.parsed[1]
        try check((opening["inserted"] as? Int, opening["existing"] as? Int) == (6, 0)
                  && samples(opening).allSatisfy { $0["control_alpha"] is NSNull && $0["control_opacity"] is NSNull },
                  "The first rows' record is wrong (no row was there to compare): \(opening)")
        try check(values(samples(opening), "alpha").allSatisfy { $0 == 1 }
                  && values(samples(opening), "opacity").allSatisfy { $0 == 1 },
                  "The probe saw a first row below full opacity on the fixed path: \(opening)")
        // Row 6 carries the mark, the kept row 0 does not: the probe followed
        // the first inserted row and a kept one, and read both values of each.
        try check((growth["inserted"] as? Int, growth["existing"] as? Int) == (40, 6)
                  && values(samples(growth), "alpha").allSatisfy { $0 == 0.25 }
                  && values(samples(growth), "opacity").allSatisfy { $0 == 0.25 }
                  && values(samples(growth), "control_alpha").allSatisfy { $0 == 1 }
                  && values(samples(growth), "control_opacity").allSatisfy { $0 == 1 },
                  "The probe did not sample the first inserted row and a kept one: \(growth)")
        // The panel state the record reports, for a shown window and a hidden one.
        final class ShownWindow: NSWindow { override var isVisible: Bool { true } }
        let shown = ShownWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless,
                                backing: .buffered, defer: true)
        shown.isReleasedWhenClosed = false
        defer { shown.close() }
        let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless,
                              backing: .buffered, defer: true)
        hidden.isReleasedWhenClosed = false
        defer { hidden.close() }
        let shownVisible = PickerRowFadeProbe.panelVisible(shown)
        shown.alphaValue = 0
        try check(shownVisible && !PickerRowFadeProbe.panelVisible(shown) && !PickerRowFadeProbe.panelVisible(hidden)
                  && !PickerRowFadeProbe.panelVisible(nil),
                  "The probe misreports whether the panel was visible")
        try check(!probe.raw.contains("secret") && !probe.raw.contains("Secret") && !probe.raw.contains("client:one"),
                  "A row_fade record holds row content or a client id: \(probe.raw)")

        // The probe records which path ran; the fade's alphas are informational.
        let probedFade = makePicker("probe-fade", fade: true, probe: true)
        probedFade.open(context: ["client_id": "client:one"])
        deliver(probedFade, 6, query: "")
        deliver(probedFade, 46, query: "secret")
        spin(0.4)
        let fadeProbe = records(probedFade, 2)
        try check(fadeProbe.parsed.count == 2
                  && fadeProbe.parsed.allSatisfy { $0["fade"] as? Bool == true && $0["visible"] as? Bool == false },
                  "The probe did not record RowInsertFade: \(fadeProbe.raw)")
        print("Row fade (informational): probe alphas with RowInsertFade:",
              values(samples(fadeProbe.parsed[1]), "alpha").map { $0.map { String($0) } ?? "null" }.joined(separator: " "))

        // No probe without its flag: nothing is written at all.
        let quiet = makePicker("quiet")
        quiet.open(context: ["client_id": "client:one"])
        deliver(quiet, 6, query: "")
        deliver(quiet, 46, query: "secret")
        spin(0.3)
        quiet.trace.log.drain()
        try check(!FileManager.default.fileExists(atPath: quiet.trace.log.directory.path),
                  "The row fade probe wrote without its flag")
        print("Row fade checks passed: inserted rows opaque at once (0 → 6, 6 → 46), kept row views and opacity, removed rows gone at once, count changes take the path without the fade by default and the fade path with RowInsertFade, one row_fade probe record per growing update with five samples of the first inserted row and a kept row (alpha and opacity), hidden panel recorded as not visible, no row content, nothing without the flag")
    }

    /// M-805: the socket transport reaches the same open() as the Apple
    /// Event, and a press that arrives twice (late socket ack, then the
    /// `open` fallback) opens once and is recorded as `duplicate`.
    private static func socketTriggers() throws {
        var template = Array("/tmp/imux-open-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw TestFailure(description: "Cannot create a socket directory") }
        let root = String(cString: made)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let picker = PickerApplication()
        picker.settings.traceEnabled = { true }
        picker.trace.log = PickerTraceLog(directory: URL(fileURLWithPath: root + "/trace", isDirectory: true))
        picker.trace.keyAge = KeyAgeReader(warm: true) { 0.5 }
        // The press filter's clock, so its 10 s window is checked through handle().
        var pressNow: TimeInterval = 100
        picker.pressClock = { pressNow }
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        func opens() -> [[String: String]] {
            picker.backend.requests.filter { $0.type == "open" }.map { $0.fields["context"] as? [String: String] ?? [:] }
        }
        func reply() {
            let rows: [[String: Any]] = [["id": "session:a", "kind": "session", "title": "A", "current": true],
                                         ["id": "session:b", "kind": "session", "title": "B"]]
            picker.receive(["id": picker.pending, "type": "results", "query": "", "scope": "all", "search_field": "all",
                            "action_filter": "", "matched": rows.count, "total": rows.count, "shown_matches": rows.count,
                            "rows": rows, "imux_rx_ns": clock_gettime_nsec_np(CLOCK_UPTIME_RAW), "imux_rx_bytes": 10])
        }
        func records(_ count: Int) -> [[String: Any]] {
            var parsed: [[String: Any]] = []
            let end = Date().addingTimeInterval(3)
            repeat {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                picker.trace.log.drain()
                let text = (try? String(contentsOf: picker.trace.log.currentFile, encoding: .utf8)) ?? ""
                parsed = text.split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? [:] }
            } while parsed.count < count && Date() < end
            return parsed
        }
        func appleEvent(_ url: String) {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(NSAppleEventDescriptor(string: url), forKeyword: keyDirectObject)
            picker.openURL(event, withReplyEvent: NSAppleEventDescriptor.null())
        }

        // handle() with a socket trigger opens with the parsed context.
        let url = "interdimux-picker://open?client_id=client%3Aone&session_id=session%3Aa&window_id=w&block_id=b"
            + "&origin=key&press=5ca1-1&lua_ms=0.3"
        guard let trigger = PickerTrigger.parse(url, transport: .socket) else { throw TestFailure(description: "Unparsed socket line") }
        picker.handle(trigger, arrivedAt: ProcessInfo.processInfo.systemUptime)
        try check(opens() == [["client_id": "client:one", "session_id": "session:a", "window_id": "w", "block_id": "b"]]
                  && picker.context == trigger.context, "A socket trigger must open with its parsed context: \(opens())")
        reply()
        var parsed = records(1)
        try check(parsed.count == 1 && parsed[0]["transport"] as? String == "socket" && parsed[0]["press"] as? String == "5ca1-1"
                  && parsed[0]["outcome"] as? String == "rows", "A socket open must be traced as transport socket: \(parsed)")

        // The same press again, by Apple Event (the fallback) and by socket:
        // no second open, one duplicate record each, the open left intact.
        appleEvent(url)
        picker.handle(trigger)
        parsed = records(3)
        try check(opens().count == 1, "A repeated press must not open again")
        try check(parsed.count == 3 && parsed[1]["outcome"] as? String == "duplicate" && parsed[1]["transport"] as? String == "apple_event"
                  && parsed[2]["outcome"] as? String == "duplicate" && parsed[2]["transport"] as? String == "socket"
                  && parsed[1]["press"] as? String == "5ca1-1" && parsed[1]["process_state"] as? String == "warm"
                  && Set(parsed[1].keys) == Set(PickerOpenTrace.keys), "Repeated presses must be recorded as duplicate: \(parsed)")

        // A duplicate while another open is pending leaves that open's record alone.
        appleEvent("interdimux-picker://dashboard?client_id=client%3Aone&session_id=session%3Ab&origin=key&press=5ca1-2")
        picker.handle(trigger)
        reply()
        parsed = records(5)
        try check(opens().count == 2 && parsed.count == 5 && parsed[3]["outcome"] as? String == "duplicate"
                  && parsed[4]["outcome"] as? String == "rows" && parsed[4]["press"] as? String == "5ca1-2"
                  && parsed[4]["surface"] as? String == "dashboard",
                  "A duplicate must not supersede the pending open: \(parsed)")

        // Triggers without a press (older Rex actions) are always admitted.
        guard let bare = PickerTrigger.parse("interdimux-picker://open?client_id=client%3Aone", transport: .socket) else {
            throw TestFailure(description: "Unparsed bare line")
        }
        picker.handle(bare)
        picker.handle(bare)
        try check(opens().count == 4, "Triggers without a press must never be filtered")

        // The controller's filter forgets a press after 10 s on its clock.
        pressNow = 109.9
        picker.handle(trigger)
        try check(opens().count == 4, "A repeated press within 10 s must not open again")
        pressNow = 110
        picker.handle(trigger)
        try check(opens().count == 5 && opens().last == trigger.context,
                  "A press repeated after 10 s must open again: \(opens())")

        // End to end: the controller's listener, a real line, the ack.
        let home = root + "/h"
        try FileManager.default.createDirectory(atPath: home + "/Library/Application Support", withIntermediateDirectories: true)
        let bundle = root + "/Bundle.app"
        try FileManager.default.createDirectory(atPath: bundle, withIntermediateDirectories: true)
        picker.startTriggerListener(home: home, bundlePath: bundle)
        guard let listener = picker.triggerListener,
              let path = PickerSocketLocation.path(home: home, bundlePath: bundle), listener.path == path else {
            throw TestFailure(description: "The controller did not listen on the bundle's socket")
        }
        let lock = NSLock()
        var answer: String?
        DispatchQueue.global().async {
            var reply = "connect failed"
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            if var address = PickerTriggerListener.address(path) {
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if connected == 0 {
                    let line = Array("interdimux-picker://open?client_id=client%3Asocket&origin=key&press=5ca1-3\n".utf8)
                    _ = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                    var buffer = [UInt8](repeating: 0, count: 8)
                    let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                    reply = count > 0 ? String(decoding: buffer[..<count], as: UTF8.self) : "closed"
                }
            }
            close(descriptor)
            lock.lock(); answer = reply; lock.unlock()
        }
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            lock.lock(); let done = answer != nil; lock.unlock()
            if done && opens().count == 6 { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        lock.lock(); let acked = answer; lock.unlock()
        try check(acked == "ok\n" && opens().last == ["client_id": "client:socket"],
                  "A line on the controller's socket must open: \(String(describing: acked)) \(opens())")
        // Quitting stops the listener first, so a press during quit is never
        // acked and then lost: its sender finds no socket and uses `open`.
        picker.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        var info = stat()
        try check(picker.triggerListener == nil && lstat(path, &info) != 0,
                  "applicationWillTerminate must stop the listener and remove its socket")
        let refused: Bool = {
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(descriptor) }
            guard var address = PickerTriggerListener.address(path) else { return false }
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            } != 0
        }()
        try check(refused, "A sender must not reach the picker once it is terminating")
        withExtendedLifetime(listener) {}
        print("Socket trigger checks passed: parsed context, socket transport, duplicate press by both transports, pending open kept, press-less triggers, the 10 s window on the controller's clock, controller listener end to end, stopped first at terminate")
    }

    // The opt-in open trace (M-802). Every file lives in a private /tmp
    // directory and every flag comes through injected settings, so nothing
    // reads or writes the real defaults domain or ~/Library/Logs.
    private static func openTrace() throws {
        typealias Age = PickerKeyAge
        func near(_ value: Double?, _ expected: Double) -> Bool { value.map { abs($0 - expected) < 0.001 } == true }
        // Key age: kept only for key/palette within 2 s. The read lag is
        // subtracted, never limited, so slow cold reads keep their value.
        let kept = Age.evaluate(ageSeconds: 0.080, readLagSeconds: 0.0001, origin: "key")
        try check(near(kept.ageMS, 79.9) && kept.note == nil, "A fresh hotkey age was not kept")
        let lagged = Age.evaluate(ageSeconds: 0.160, readLagSeconds: 0.060, origin: "palette")
        try check(near(lagged.ageMS, 100) && lagged.note == nil && near(lagged.readLagMS, 60),
                  "A 60 ms read lag with a valid age must be kept")
        let typed = Age.evaluate(ageSeconds: 0.010, readLagSeconds: 0.020, origin: "key")
        try check(typed.ageMS == nil && typed.note == "later_key" && near(typed.readLagMS, 20),
                  "A key-down after the handler must be reported as later_key")
        try check(Age.evaluate(ageSeconds: 2.5, readLagSeconds: 0, origin: "key").note == "over_2s"
                  && Age.evaluate(ageSeconds: 2.5, readLagSeconds: 0, origin: "key").ageMS == nil,
                  "An age above 2 s must be dropped as over_2s")
        try check(near(Age.evaluate(ageSeconds: 2.0, readLagSeconds: 0, origin: "key").ageMS, 2000),
                  "Exactly 2 s is still a valid key age")
        for origin in ["cli", "other", nil] as [String?] {
            let result = Age.evaluate(ageSeconds: 0.05, readLagSeconds: 0, origin: origin)
            try check(result.ageMS == nil && result.note == "origin", "Origin \(origin ?? "nil") must not keep a key age")
        }

        // Telemetry: strict formats, hostile values dropped one by one.
        func telemetry(_ query: String) -> PickerTriggerTelemetry {
            PickerTriggerTelemetry(queryItems: URLComponents(string: "interdimux-picker://open?" + query)?.queryItems ?? [])
        }
        try check(telemetry("origin=key&press=6741f2a3c-17&lua_ms=0.84")
                  == PickerTriggerTelemetry(origin: "key", press: "6741f2a3c-17", luaMS: 0.84), "Valid telemetry was dropped")
        try check(telemetry("origin=other&press=0-0&lua_ms=9999.999999").luaMS == 9999.999999, "Valid bounds were dropped")
        for hostile in ["origin=KEY", "origin=key%20", "origin=shell", "origin=key&origin=palette", "origin=",
                        "press=6741F2A3-17", "press=-17", "press=abc-", "press=abc-1-2", "press=ab%2Fc-1",
                        "press=" + String(repeating: "a", count: 25) + "-1", "press=a-1234567890", "press=a-1&press=a-1",
                        "lua_ms=-1", "lua_ms=10000", "lua_ms=12345.6", "lua_ms=1e3", "lua_ms=nan", "lua_ms=inf",
                        "lua_ms=0x10", "lua_ms=1.", "lua_ms=.5", "lua_ms=1.2345678", "lua_ms=%2B1"] {
            try check(telemetry(hostile) == PickerTriggerTelemetry(), "Hostile telemetry was kept: \(hostile)")
        }

        var template = Array("/tmp/imux-trace-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw TestFailure(description: "Cannot create a trace directory") }
        let root = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func lines(_ file: URL) -> [String] {
            ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func permissions(_ url: URL) -> Int {
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }

        // Writer: ordered JSON, whole lines, 0600 files in a 0700 directory,
        // one rotated file, oversized records dropped.
        try check(PickerTraceLog.line([("a", 1), ("b", 2.5), ("c", true), ("d", nil), ("e", "q\"/x"),
                                       ("f", ["z": 1, "a": false] as [String: Any]), ("g", Double.nan)])
                  == Data("{\"a\":1,\"b\":2.5,\"c\":true,\"d\":null,\"e\":\"q\\\"/x\",\"f\":{\"a\":false,\"z\":1},\"g\":null}\n".utf8),
                  "Trace lines must keep field order and JSON types")
        let writer = PickerTraceLog(directory: root.appendingPathComponent("writer"))
        // About 100 bytes per record: one rotation after 11 of 20 records.
        writer.rotateBytes = 1000
        writer.append([("v", 1), ("blob", String(repeating: "x", count: 5000))])
        func probe(_ range: Range<Int>) {
            for index in range { writer.append([("v", 1), ("event", "probe"), ("n", index), ("pad", String(repeating: "p", count: 60))]) }
            writer.drain()
        }
        func numbers(_ file: URL) -> [Int] {
            lines(file).compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                .compactMap { ($0["n"] as? NSNumber)?.intValue }
        }
        probe(0..<20)
        let rotated = numbers(writer.rotatedFile), current = numbers(writer.currentFile)
        try check(rotated == Array(0..<11) && current == Array(11..<20),
                  "Rotation lost, split or duplicated records: \(rotated) \(current)")
        try check(!(lines(writer.rotatedFile) + lines(writer.currentFile)).contains { $0.contains("blob") },
                  "A record over 4 KiB was written")
        try check(permissions(writer.directory) == 0o700 && permissions(writer.currentFile) == 0o600
                  && permissions(writer.rotatedFile) == 0o600, "Trace files must be private to the user")
        // A second rotation replaces the older file; the newest records stay.
        probe(20..<22)
        try check(numbers(writer.rotatedFile) == Array(11..<22) && numbers(writer.currentFile).isEmpty,
                  "A second rotation must replace the older file")

        // build.sh writes `date -u +%Y%m%dT%H%M%SZ`; anything else is no build id.
        try check(PickerOpenTracer.validBuild("20261123T092530Z")
                  && !["", "2026-11-23", "20261123T092530", "20261123x092530Z", "20261123T09253aZ", "/Users/x/build"]
                    .contains(where: PickerOpenTracer.validBuild), "Build ids must be UTC stamps only")
        // The production wiring: off until the app installs `.standard`, and
        // benchmark, capture and fixture runs never install it.
        try check(PickerSettings().traceEnabled() == false, "Tracing must be off by default")
        try check(PickerSettings.allowsTrace(["/Applications/Interdimux Picker.app/Contents/MacOS/Interdimux Picker"])
                  && PickerSettings.allowsTrace(["picker", "--dashboard"]), "A real launch must allow tracing")
        for flag in ["--benchmark-output", "--benchmark-open-output", "--capture", "--fixture"] {
            try check(!PickerSettings.allowsTrace(["picker", flag, "/tmp/x"]), "\(flag) runs must never trace")
        }
        func bundle(_ name: String, stamp: Data?) throws -> Bundle {
            let resources = root.appendingPathComponent("\(name).app/Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            if let stamp { try stamp.write(to: resources.appendingPathComponent("build-stamp")) }
            guard let bundle = Bundle(url: resources.deletingLastPathComponent().deletingLastPathComponent()) else {
                throw TestFailure(description: "Cannot open the \(name) test bundle")
            }
            return bundle
        }
        // build.sh writes `date -u +%Y%m%dT%H%M%SZ` plus a newline.
        let stamped = try bundle("Stamped", stamp: Data("20261123T092530Z\n".utf8))
        try check(PickerOpenTracer.bundleBuild(stamped) == "20261123T092530Z", "The bundle's build id was not read")
        for (name, stamp) in [("PathStamp", Data("/Users/secret/build\n".utf8)),
                              ("LargeStamp", Data(("20261123T092530Z" + String(repeating: " ", count: 64)).utf8)),
                              ("EmptyStamp", Data()), ("NoStamp", nil)] as [(String, Data?)] {
            let unstamped = try bundle(name, stamp: stamp)
            try check(PickerOpenTracer.bundleBuild(unstamped) == nil, "\(name) must give no build id")
        }

        // Records written by the real controller hooks.
        let fixedBuild = "20261124T091000Z"
        var continuous: UInt64 = 1_000_000_000_000
        final class Signposts {
            var events: [(name: String, id: UInt64)] = []
            /// One open's signposts, in order: ids in the order of their Trigger.
            var opens: [[String]] {
                events.filter { $0.name == "event Trigger" }.map { trigger in events.filter { $0.id == trigger.id }.map(\.name) }
            }
            /// The Trigger comes first, and every interval begun is ended once, after its begin.
            static func balanced(_ open: [String]) -> Bool {
                var running: Set<String> = [], begun: Set<String> = []
                for event in open.dropFirst() {
                    let name = String(event.split(separator: " ")[1])
                    if event.hasPrefix("begin ") {
                        guard begun.insert(name).inserted else { return false }
                        running.insert(name)
                    } else if event.hasPrefix("end ") {
                        guard running.remove(name) != nil else { return false }
                    } else { return false }
                }
                return open.first == "event Trigger" && running.isEmpty
            }
        }
        func makePicker(_ name: String, enabled: Bool = true, warm: Bool = true, panel: Bool = true,
                        signposts: Signposts = Signposts()) -> PickerApplication {
            let picker = PickerApplication()
            picker.settings.traceEnabled = { enabled }
            picker.trace.log = PickerTraceLog(directory: root.appendingPathComponent(name))
            picker.trace.keyAge = KeyAgeReader(warm: warm) { 0.500 }
            picker.trace.build = fixedBuild
            picker.trace.continuousNow = { continuous }
            picker.trace.signpostObserver = { signposts.events.append((name: $0, id: $1)) }
            if panel {
                picker.setupPanel()
                picker.panel.isReleasedWhenClosed = false
            }
            return picker
        }
        let context = "client_id=client%3Asecret&session_id=session%3Aalpha&window_id=window%3Aalpha&block_id=block%3Aalpha"
        func press(_ picker: PickerApplication, _ telemetry: String, host: String = "open", context supplied: String? = nil) {
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(NSAppleEventDescriptor(string: "interdimux-picker://\(host)?\(supplied ?? context)&\(telemetry)"),
                           forKeyword: keyDirectObject)
            picker.openURL(event, withReplyEvent: NSAppleEventDescriptor.null())
        }
        let rows: [[String: Any]] = [
            ["id": "session:alpha", "kind": "session", "title": "Secret Alpha", "path": "/Users/secret/alpha", "current": true],
            ["id": "session:alpha/tab", "kind": "window", "title": "Secret tab", "parent_id": "session:alpha", "path": "/Users/secret/alpha"],
            ["id": "session:beta", "kind": "session", "title": "Secret Beta", "path": "/Users/secret/beta"],
        ]
        func reply(_ picker: PickerApplication, query: String = "", type: String = "results", extra: [[String: Any]] = []) {
            let rows = rows + extra
            picker.receive(["id": picker.pending, "type": type, "message": "Secret failure in /Users/secret",
                            "query": query, "scope": "all", "search_field": "all", "action_filter": "",
                            "preferred_id": "session:beta", "matched": rows.count, "total": rows.count,
                            "shown_matches": rows.count, "rows": rows, "dashboard": ["sessions": 2],
                            "imux_rx_ns": clock_gettime_nsec_np(CLOCK_UPTIME_RAW), "imux_rx_bytes": 1234,
                            "queued_ms": 0.21, "elapsed_ms": 0.75,
                            "open_timing_ms": ["client_snapshot": 0.5, "open": 0.7, "total": 0.74,
                                               "helper_first_open": true, "label": "session:alpha",
                                               "connection": "resident", "connection_uses": 3,
                                               "connection_fallback": "session:alpha"] as [String: Any]])
        }
        func records(_ picker: PickerApplication, _ count: Int) -> (raw: [String], parsed: [[String: Any]]) {
            // Spin until the commit observers fire, then drain the writer.
            var raw: [String] = []
            let end = Date().addingTimeInterval(3)
            repeat {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                picker.trace.log.drain()
                raw = lines(picker.trace.log.currentFile)
            } while raw.count < count && Date() < end
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            picker.trace.log.drain()
            raw = lines(picker.trace.log.currentFile)
            return (raw, raw.map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? [:] })
        }
        func number(_ record: [String: Any], _ key: String) -> Double? { (record[key] as? NSNumber)?.doubleValue }
        func isNull(_ record: [String: Any], _ key: String) -> Bool { record[key] is NSNull }
        let secrets = ["session:alpha", "session%3Aalpha", "client:secret", "client%3Asecret", "window:alpha",
                       "block:alpha", "Secret", "/Users/secret", "session:beta", "krootabulon-test",
                       "session:remote", "session%3Aremote", "window:remote", "block:remote"]

        let signposts = Signposts()
        let picker = makePicker("picker", signposts: signposts)
        defer { picker.panel.close() }
        // A fresh open: every documented key, in order, with outcome rows.
        press(picker, "origin=key&press=6741f2a3c-1&lua_ms=0.84")
        reply(picker)
        var (raw, parsed) = records(picker, 1)
        try check(parsed.count == 1, "Expected exactly one open record, got \(raw)")
        let first = parsed[0]
        try check(Set(first.keys) == Set(PickerOpenTrace.keys), "Open record keys differ: \(first.keys.sorted())")
        let positions = PickerOpenTrace.keys.compactMap { raw[0].range(of: "\"\($0)\":")?.lowerBound }
        try check(positions.count == PickerOpenTrace.keys.count && positions == positions.sorted(),
                  "Open record keys are not in the documented order")
        try check(number(first, "v") == 1 && first["event"] as? String == "open" && first["build"] as? String == fixedBuild
                  && (first["t"] as? String)?.hasSuffix("Z") == true && first["surface"] as? String == "picker"
                  && first["transport"] as? String == "apple_event" && first["origin"] as? String == "key"
                  && first["press"] as? String == "6741f2a3c-1" && number(first, "lua_ms") == 0.84,
                  "Trigger fields were not recorded: \(raw[0])")
        try check(first["process_state"] as? String == "cold" && (number(first, "process_age_ms") ?? 0) > 0
                  && number(first, "idle_s").map { abs($0 - (number(first, "process_age_ms") ?? 0) / 1000) < 0.2 } == true
                  && first["long_idle"] as? Bool == false,
                  "A first trigger must be cold and idle since process start: \(raw[0])")
        try check((number(first, "key_age_ms") ?? -1) > 0 && (number(first, "key_age_ms") ?? 999) <= 500
                  && isNull(first, "key_age_note") && (number(first, "key_read_lag_ms") ?? -1) >= 0,
                  "A warm key read must keep the hotkey age: \(raw[0])")
        try check((number(first, "open_ms") ?? -1) >= 0 && (number(first, "frame_ms") ?? -1) >= (number(first, "open_ms") ?? 0)
                  && first["panel_key"] as? Bool == false && first["cached_rows"] as? Bool == false,
                  "Frame fields were not recorded: \(raw[0])")
        try check((number(first, "rx_ms") ?? -1) >= 0 && (number(first, "round_trip_ms") ?? -1) >= (number(first, "rx_ms") ?? 0)
                  && number(first, "queued_ms") == 0.21 && number(first, "helper_elapsed_ms") == 0.75
                  && number(first, "reply_bytes") == 1234 && number(first, "row_count") == 3,
                  "Reply fields were not recorded: \(raw[0])")
        let helper = first["helper"] as? [String: Any] ?? [:]
        // M-813's two enum stages are kept only as short lowercase tokens.
        try check(Set(helper.keys) == ["client_snapshot", "open", "total", "helper_first_open", "connection", "connection_uses"]
                  && helper["helper_first_open"] as? Bool == true && number(helper, "total") == 0.74
                  && helper["connection"] as? String == "resident" && number(helper, "connection_uses") == 3,
                  "Helper stages must keep numbers, booleans and enum tokens only: \(helper)")
        try check(first["rows_changed"] as? Bool == true && (number(first, "rows_ms") ?? -1) >= (number(first, "open_ms") ?? 0)
                  && first["outcome"] as? String == "rows", "A fresh open must finish as rows: \(raw[0])")

        // A cached open whose fresh rows equal the cached ones still finishes.
        continuous += 1_000_000_000
        press(picker, "origin=palette&press=6741f2a3c-2")
        try check(picker.openingFrameHadRows, "The cached-open fixture showed no cached rows")
        reply(picker)
        (raw, parsed) = records(picker, 2)
        try check(parsed.count == 2 && parsed[1]["outcome"] as? String == "rows" && parsed[1]["rows_changed"] as? Bool == false
                  && parsed[1]["cached_rows"] as? Bool == true && parsed[1]["process_state"] as? String == "warm"
                  && number(parsed[1], "idle_s") == 1 && parsed[1]["long_idle"] as? Bool == false
                  && parsed[1]["origin"] as? String == "palette" && isNull(parsed[1], "lua_ms"),
                  "A cached open with identical rows must finish as rows: \(raw)")

        // Dashboard opens finish on the commit after the fresh counts.
        continuous += 3_700_000_000_000
        press(picker, "origin=key&press=6741f2a3c-3", host: "dashboard")
        reply(picker)
        (raw, parsed) = records(picker, 3)
        try check(parsed.count == 3 && parsed[2]["surface"] as? String == "dashboard" && parsed[2]["outcome"] as? String == "rows"
                  && parsed[2]["cached_rows"] as? Bool == false,
                  "A dashboard open must finish as rows: \(raw)")
        try check(number(parsed[2], "idle_s") == 3700 && parsed[2]["long_idle"] as? Bool == true,
                  "An open after an hour of sleep-inclusive idle must be flagged: \(raw)")

        // A refused open is busy and sends nothing.
        let sentBefore = picker.backend.requests.count
        picker.activation = 99
        press(picker, "origin=key&press=6741f2a3c-4")
        picker.activation = nil
        (raw, parsed) = records(picker, 4)
        try check(parsed.count == 4 && parsed[3]["outcome"] as? String == "busy" && picker.backend.requests.count == sentBefore,
                  "An open refused during an activation must record busy: \(raw)")

        // A second trigger before the reply supersedes the first.
        press(picker, "origin=key&press=6741f2a3c-5")
        press(picker, "origin=key&press=6741f2a3c-6")
        reply(picker)
        (raw, parsed) = records(picker, 6)
        try check(parsed.count == 6 && parsed[4]["outcome"] as? String == "superseded" && parsed[4]["press"] as? String == "6741f2a3c-5"
                  && parsed[5]["outcome"] as? String == "rows" && parsed[5]["press"] as? String == "6741f2a3c-6",
                  "A superseded open must be recorded once: \(raw)")

        // An open() without a trigger of its own (the benchmark loop) ends the
        // pending record as superseded and records nothing for itself.
        press(picker, "origin=key&press=6741f2a3c-60")
        picker.open(context: ["client_id": "client:secret", "session_id": "session:alpha"])
        reply(picker)
        (raw, parsed) = records(picker, 7)
        try check(parsed.count == 7 && parsed[6]["outcome"] as? String == "superseded"
                  && parsed[6]["press"] as? String == "6741f2a3c-60" && isNull(parsed[6], "round_trip_ms"),
                  "A stray open must supersede the pending record without joining it: \(raw)")

        // Losing focus before the reply dismisses; an error reply is an error.
        press(picker, "origin=key&press=6741f2a3c-7")
        picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
        reply(picker)
        press(picker, "origin=key&press=6741f2a3c-8")
        reply(picker, type: "error")
        (raw, parsed) = records(picker, 9)
        try check(parsed.count == 9 && parsed[7]["outcome"] as? String == "dismissed"
                  && parsed[8]["outcome"] as? String == "error" && number(parsed[8], "round_trip_ms") != nil,
                  "Dismissed and error opens must be recorded: \(raw)")

        // Hostile telemetry is dropped and the trigger still opens.
        let opensBefore = picker.backend.requests.filter { $0.type == "open" }.count
        press(picker, "origin=evil%26x&press=ZZ-1&lua_ms=-4")
        reply(picker)
        (raw, parsed) = records(picker, 10)
        try check(parsed.count == 10 && picker.backend.requests.filter({ $0.type == "open" }).count == opensBefore + 1
                  && isNull(parsed[9], "origin") && isNull(parsed[9], "press") && isNull(parsed[9], "lua_ms")
                  && isNull(parsed[9], "key_age_ms") && parsed[9]["key_age_note"] as? String == "origin"
                  && parsed[9]["outcome"] as? String == "rows",
                  "Hostile telemetry must be dropped without refusing the trigger: \(raw)")
        // An oversized trigger is refused before it opens anything.
        press(picker, "pad=" + String(repeating: "x", count: 16 * 1024))
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        try check(picker.backend.requests.filter({ $0.type == "open" }).count == opensBefore + 1,
                  "A trigger over 16 KiB must be ignored")

        // Signposts: one Trigger per traced trigger, and every interval begun
        // is ended exactly once, including on the busy, superseded, dismissed
        // and error paths that end them early.
        let opens = signposts.opens
        try check(opens.count == parsed.count && opens.allSatisfy(Signposts.balanced),
                  "Signpost intervals were left open or ended twice: \(opens)")
        let full = ["Handler", "HelperReply", "FirstCommit", "RowsCommit"].flatMap { ["begin \($0)", "end \($0)"] }
        try check(opens[0].count == 9 && Set(opens[0]) == Set(full + ["event Trigger"]),
                  "A fresh open must emit all four intervals once: \(opens[0])")
        try check(opens[3] == ["event Trigger", "begin Handler", "end Handler"], "A busy open must end its Handler only: \(opens[3])")

        // Esc (dismiss) before the reply, then the other two transports.
        let transports = makePicker("transports")
        defer { transports.panel.close() }
        press(transports, "origin=key&press=2-1")
        // dismiss() returns focus through activateOrigin, which the offscreen
        // harness makes inert, so the test never activates a running Rex app.
        transports.dismiss()
        reply(transports)
        _ = transports.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        reply(transports)
        (raw, parsed) = records(transports, 2)
        try check(parsed.count == 2 && parsed[0]["outcome"] as? String == "dismissed" && isNull(parsed[0], "round_trip_ms")
                  && isNull(parsed[0], "rows_ms"), "Esc before the reply must record dismissed without reply timings: \(raw)")
        try check(parsed[1]["transport"] as? String == "reopen" && parsed[1]["surface"] as? String == "picker"
                  && isNull(parsed[1], "origin") && isNull(parsed[1], "press") && isNull(parsed[1], "key_age_ms")
                  && parsed[1]["key_age_note"] as? String == "origin" && parsed[1]["outcome"] as? String == "rows",
                  "A Finder reopen must record its transport: \(raw)")
        let launch = makePicker("launch")
        defer { launch.panel.close() }
        launch.launchTimerFired(dashboard: true)
        reply(launch)
        launch.launchTimerFired(dashboard: false)
        (raw, parsed) = records(launch, 1)
        try check(parsed.count == 1 && parsed[0]["transport"] as? String == "launch_timer"
                  && parsed[0]["surface"] as? String == "dashboard" && parsed[0]["process_state"] as? String == "cold"
                  && parsed[0]["outcome"] as? String == "rows" && launch.backend.requests.filter({ $0.type == "open" }).count == 1,
                  "The launch timer must trace one open, and none once an open happened: \(raw)")

        // A remote origin and a host row: no host label reaches the record.
        let remote = makePicker("remote")
        defer { remote.panel.close() }
        press(remote, "origin=key&press=3-1", context: "client_id=client%3Asecret&origin_server=krootabulon-test"
              + "&origin_session_id=session%3Aremote&origin_window_id=window%3Aremote&origin_block_id=block%3Aremote")
        reply(remote, extra: [["id": "session:remote", "kind": "session", "title": "Secret Remote", "host": "krootabulon-test",
                               "subtitle": "krootabulon-test", "session_id": "session:remote", "path": "/Users/secret/remote"]])
        (raw, parsed) = records(remote, 1)
        try check(parsed.count == 1 && parsed[0]["outcome"] as? String == "rows" && number(parsed[0], "row_count") == 4,
                  "A remote-origin open must be recorded: \(raw)")

        // A reply after switching to the directory scope, or after typing,
        // ends the record early but keeps the reply timings.
        let directory = makePicker("directory")
        defer { directory.panel.close() }
        press(directory, "origin=key&press=1-1")
        directory.changeScope(5)
        reply(directory)
        (raw, parsed) = records(directory, 1)
        try check(parsed.count == 1 && parsed[0]["outcome"] as? String == "directory" && number(parsed[0], "round_trip_ms") != nil,
                  "A reply during the directory scope must record directory: \(raw)")
        let typing = makePicker("typing")
        defer { typing.panel.close() }
        press(typing, "origin=key&press=1-1")
        typing.content.search.stringValue = "abc"
        typing.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: typing.content.search))
        reply(typing)
        (raw, parsed) = records(typing, 1)
        try check(parsed.count == 1 && parsed[0]["outcome"] as? String == "typed_before_rows"
                  && number(parsed[0], "round_trip_ms") != nil && number(parsed[0], "row_count") == 3,
                  "Typing before rows must record typed_before_rows with reply timings: \(raw)")

        // A cold process reads the key age behind the warm-up, off the main
        // thread. The reads wait on a gate, so the record must wait too.
        let gate = DispatchSemaphore(value: 0)
        let readLock = NSLock()
        var reads = 0, mainReads = 0
        let cold = makePicker("cold", warm: false)
        defer { cold.panel.close() }
        cold.trace.keyAge = KeyAgeReader(warm: false) {
            readLock.lock(); reads += 1; if Thread.isMainThread { mainReads += 1 }; readLock.unlock()
            // Each read leaves the gate open for the next one.
            if gate.wait(timeout: .now() + 2) == .success { gate.signal() }
            return 0.500
        }
        cold.trace.keyAge.warmUp()
        press(cold, "origin=key&press=1-1")
        reply(cold)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        cold.trace.log.drain()
        try check(lines(cold.trace.log.currentFile).isEmpty, "The record did not wait for the cold key read")
        gate.signal()
        (raw, parsed) = records(cold, 1)
        readLock.lock(); let coldReads = (reads, mainReads); readLock.unlock()
        try check(parsed.count == 1 && (number(parsed[0], "key_age_ms") ?? -1) > 0 && (number(parsed[0], "key_read_lag_ms") ?? 0) >= 200
                  && parsed[0]["outcome"] as? String == "rows", "A cold key read must be kept with its lag: \(raw)")
        try check(coldReads == (2, 0), "Cold key reads must run behind the warm-up, off the main thread: \(coldReads)")

        // A cold URL launch hops to the main queue until finishLaunching has
        // built the panel. Trigger and Handler start before the hop, like open_ms.
        let launchSignposts = Signposts()
        let launching = makePicker("launching", panel: false, signposts: launchSignposts)
        defer { launching.panel?.close() }
        press(launching, "origin=key&press=4-1")
        try check(launchSignposts.events.map(\.name) == ["event Trigger", "begin Handler"],
                  "A cold URL must start its signposts at arrival: \(launchSignposts.events)")
        Thread.sleep(forTimeInterval: 0.05)
        launching.setupPanel()
        launching.panel.isReleasedWhenClosed = false
        let hopped = Date().addingTimeInterval(2)
        while launching.backend.requests.isEmpty && Date() < hopped { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
        try check(launching.backend.requests.map(\.type) == ["open"], "The deferred cold open did not run")
        reply(launching)
        (raw, parsed) = records(launching, 1)
        try check(parsed.count == 1 && parsed[0]["outcome"] as? String == "rows" && (number(parsed[0], "open_ms") ?? 0) >= 50
                  && launchSignposts.opens.count == 1 && Signposts.balanced(launchSignposts.opens[0]),
                  "A cold URL's open must be timed from arrival: \(raw) \(launchSignposts.opens)")

        // Off: no file and no directory.
        let disabled = makePicker("disabled", enabled: false)
        defer { disabled.panel.close() }
        press(disabled, "origin=key&press=1-1")
        reply(disabled)
        _ = records(disabled, 1)
        try check(!FileManager.default.fileExists(atPath: disabled.trace.log.directory.path),
                  "A disabled trace created files")

        // Privacy, over every record file written above.
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" } ?? []
        try check(files.count >= 9, "Expected every picker's trace file, found \(files.map(\.path))")
        for file in files {
            for line in lines(file) {
                for secret in secrets where line.contains(secret) {
                    throw TestFailure(description: "The trace leaked \(secret): \(line)")
                }
            }
        }
        print("Open trace checks passed: key-age rule, telemetry formats, writer rotation, flag wiring, build id, open/cached/dashboard/busy/superseded/dismissed/error/directory/typed records, Esc, reopen, launch timer, signposts, long idle, gated cold key read, cold URL arrival, privacy incl. host labels, disabled")
    }

    private static func themePolling() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let change = Notification(name: NSWindow.didChangeOcclusionStateNotification, object: picker.panel)
        picker.windowDidChangeOcclusionState(change)
        try check(picker.themeTimer == nil, "Hidden panel scheduled a repeating timer")
        picker.setThemePolling(true)
        let first = picker.themeTimer
        picker.setThemePolling(true)
        try check(first?.isValid == true && first === picker.themeTimer, "Visible panel must schedule just one refresh timer")
        picker.windowDidChangeOcclusionState(change)
        try check(first?.isValid == false && picker.themeTimer == nil, "Occluding the panel must invalidate its timer")
        picker.setThemePolling(true)
        try check(picker.themeTimer?.isValid == true && first !== picker.themeTimer, "Showing the panel must resume theme updates")
        picker.setThemePolling(false)
    }

    private static func rowActions() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        picker.open(context: ["client_id": "client:local"])
        let rows: [[String: Any]] = [
            ["id": "session:a", "kind": "session", "title": "Context", "context_only": true],
            ["id": "pane:a", "kind": "pane", "title": "First", "actions": ["split-right"]],
            ["id": "pane:b", "kind": "pane", "title": "Second", "actions": ["split-right", "rename"]]
        ]
        picker.receive(["id": picker.pending, "type": "results", "rows": rows, "preferred_id": "pane:a"])
        picker.content.layoutSubtreeIfNeeded()
        let table = picker.content.table
        var menus: [[String]] = []
        func operations(_ menu: NSMenu) -> [String] {
            menu.items.filter(\.isEnabled).compactMap { $0.representedObject as? String }
        }
        // Exercise both hardware event entry points without tracking a visible menu.
        table.onRowMenu = { row, _ in
            picker.showRowActions(row) { menus.append(operations($0)) }
        }
        func click(_ row: Int, control: Bool) {
            let rect = table.rect(ofRow: row)
            let location = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = NSEvent.mouseEvent(with: control ? .leftMouseDown : .rightMouseDown,
                location: location, modifierFlags: control ? .control : [], timestamp: 0,
                windowNumber: picker.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            if control { table.mouseDown(with: event) } else { table.rightMouseDown(with: event) }
        }
        let dispatched = picker.backend.requests.count
        click(2, control: false)
        try check(table.selectedRow == 2 && menus.last?.contains("rename") == true && picker.backend.requests.count == dispatched,
                  "Cancelling a row menu must select the clicked target without dispatch")
        var keyboardActions: [String] = []
        picker.popUpActions = { menu, _ in keyboardActions = operations(menu) }
        _ = picker.command("k")
        try check(keyboardActions.last == "quit" && menus.last == Array(keyboardActions.dropLast()),
                  "Row menu diverged from the keyboard Actions menu, which alone ends with Quit")
        click(1, control: true)
        try check(menus.count == 2 && table.selectedRow == 1 && menus.last?.contains("rename") == false,
                  "Control-click must present only the clicked row's capabilities")
        click(0, control: false)
        picker.showRowActions(-1) { menus.append(operations($0)) }
        try check(menus.count == 2 && table.selectedRow == 1, "Context ancestors or empty space exposed another row's actions")
        picker.showRowActions(2) { menu in
            picker.chooseAction(menu.items.first { $0.representedObject as? String == "split-right" }!)
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        }
        try check(picker.backend.requests.count == dispatched, "Selection changes during menu tracking redirected a mutation")
        picker.showRowActions(2) { menu in
            picker.chooseAction(menu.items.first { $0.representedObject as? String == "split-right" }!)
        }
        try check(picker.backend.requests.last?.fields["target_id"] as? String == "pane:b", "Row menu sent action to the wrong pane")
        click(1, control: false)
        try check(menus.count == 2 && table.selectedRow == 2, "An in-flight action allowed another row menu")
    }

    private static func previewHandoff() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let exact = ["session_id": "s", "window_id": "w", "block_id": "a"]
        picker.previewGate.select("w", parent: "s", pane: "a", at: 0)
        let original = picker.previewGate.begin(at: 1)!
        picker.previewPreparation = (1, original)
        picker.receive(["id": 1, "type": "preview_target", "target_id": "w", "target": exact])
        try check(picker.previewBackend.requests.count == 1
                  && picker.previewBackend.requests[0].type == "capture_preview"
                  && picker.previewBackend.requests[0].fields["target"] as? [String: String] == exact
                  && picker.backend.requests.isEmpty, "Only the independent worker may capture the exact rendered pane")
        picker.previewGate.select("w", parent: "s", pane: "b", at: 2)
        picker.receivePreview(["id": picker.previewRequest!.id, "type": "error", "message": "Old capture"])
        try check(picker.previewRequest == nil && picker.previewGate.nextDeadline != nil,
                  "An old capture error exhausted the replacement request for the same tab")
        picker.previewPreparation = (2, picker.previewGate.begin(at: 3)!)
        picker.previewGate.select("other", parent: "s", at: 4)
        picker.receive(["id": 2, "type": "preview_target", "target_id": "w", "target": exact])
        try check(picker.previewBackend.requests.count == 1 && picker.previewGate.begin(at: 5)?.targetID == "other",
                  "Selection changed while the target was resolving; stale work must never reach Rex")
    }

    private static func dashboardHandoffs() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        picker.open(context: ["client_id": "client:home", "origin_server": "lab", "origin_session_id": "session:remote"], dashboard: true)
        let dashboard = picker.ensureDashboard()
        try check(dashboard.choose(key: "h") && picker.toolView?.route == .health
                  && picker.toolsBackend.requests.last?.fields["operation"] as? String == "health"
                  && !picker.backend.requests.contains { $0.type == "dashboard_action" },
                  "Health must open immediately, even while the remote-origin dashboard is loading")
        let oldRequest = picker.toolRequest!
        picker.receive(["id": picker.pending, "type": "results", "dashboard": ["sessions": 2], "rows": []])
        try check(picker.panel.contentView === picker.toolView, "A late workspace reply replaced Health")
        picker.toolView?.goBack()
        try check(picker.panel.contentView === dashboard && picker.toolView == nil, "Escape should return to the dashboard")
        try check(dashboard.choose(key: "o") && picker.toolView?.route == .jobs, "Jobs did not open")
        picker.toolsBackend.onMessage?(["id": oldRequest, "type": "error", "message": "Obsolete health response"])
        try check(picker.toolView?.isBusy == true, "A late reply reached a different tool")
        picker.toolsBackend.onMessage?(["id": picker.toolRequest!, "operation": "jobs", "type": "action_done", "jobs": []])
        try check(picker.toolView?.isBusy == false && !picker.command("a"), "Text editing must stay with the native tool")
        picker.toolView?.goBack()
        try check(dashboard.choose(key: "a") && picker.targetRoute == .schedule &&
                  picker.backend.requests.last?.fields["action_filter"] as? String == "schedule",
                  "Schedule should start by picking a local terminal")
        let row: [String: Any] = ["kind": "window", "id": "window:one", "title": "Build", "combined": true,
                                  "pane_id": "block:one", "actions": ["schedule"]]
        picker.receive(["id": picker.pending, "type": "results", "action_filter": "schedule",
                        "rows": [row], "preferred_id": "window:one"])
        picker.accept()
        try check(picker.toolView?.route == .schedule && picker.toolView?.isDraft == true
                  && picker.dashboardRequest == nil, "Choosing the target must not enqueue anything")
        picker.toolView?.goBack()
        try check(!picker.dashboardVisible && picker.targetRoute == .schedule && picker.selectedItem?.id == "window:one",
                  "Backing out of the draft must preserve the target")
        picker.accept()
        func submitDraft() throws {
            func inputs(_ view: NSView) -> [NSTextField] {
                if let field = view as? NSTextField, field.isEditable { return [field] }
                return view.subviews.flatMap(inputs)
            }
            guard let form = picker.toolView else { throw TestFailure(description: "Missing form") }
            let fields = inputs(form).filter { !$0.isHiddenOrHasHiddenAncestor }
            try check(fields.count == 2, "Expected command and time fields")
            fields[0].stringValue = "test"
            fields[1].stringValue = "5m"
            let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: picker.panel.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
            try check(picker.shortcut(enter) && form.isMutating, "Command-Return did not submit the form")
        }
        try submitDraft()
        try check(picker.backend.requests.last?.type == "dashboard_action"
                  && picker.backend.requests.last?.fields["pane_id"] as? String == "block:one",
                  "Scheduling must target the original pane on the same connection")
        picker.receive(["id": picker.dashboardRequest!, "type": "error", "message": "Terminal changed"])
        try check(picker.toolView?.isDraft == true && picker.dashboardRequest == nil, "Validation lost the form")
        picker.toolView?.goBack()
        picker.dismiss()
        try check(picker.panel.contentView === dashboard, "Escape from the target list must return to the dashboard")
        let count = picker.backend.requests.count
        for route in ["health", "jobs"] {
            picker.handle(PickerTrigger.parse("interdimux-picker://" + route + "?client_id=client%3Aone", transport: .socket)!)
            try check(picker.toolView?.route.rawValue == route && picker.backend.requests.count == count,
                      "Direct tool must avoid a workspace collection")
            picker.toolView?.goBack()
            try check(!picker.projectSearchVisible && picker.toolView == nil, "Direct tool dismissal reopened the dashboard")
        }
        for route in ["attention", "projects", "rename", "close", "swap", "zoom", "send", "schedule"] {
            picker.handle(PickerTrigger.parse("interdimux-picker://" + route + "?client_id=client%3Aone", transport: .socket)!)
            try check(picker.panel.contentView === picker.content && picker.targetRoute?.rawValue == route
                      && picker.backend.requests.last?.type == "open" && picker.content.dashboardButton.isHidden,
                      "Direct \(route) must open a picker without submitting an action")
            if route != "schedule" {
                picker.dismiss()
                try check(!picker.projectSearchVisible, "Escape should close direct \(route)")
            }
        }
        picker.receive(["id": picker.pending, "type": "results", "rows": [row]])
        picker.receive(["id": picker.pending, "type": "results", "action_filter": "schedule",
                        "rows": [row], "preferred_id": "window:one"])
        picker.accept()
        try submitDraft()
        var refocused = 0
        picker.activateOrigin = { _ in refocused += 1 }
        picker.panelIsKey = { false }
        picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
        try check(picker.toolView?.isMutating == true, "Focus loss interrupted a pending schedule")
        picker.receive(["id": picker.dashboardRequest!, "type": "action_done", "operation": "schedule",
                        "job": ["id": "test", "status": "scheduled"]])
        try check(!picker.projectSearchVisible && picker.toolView == nil && refocused == 0,
                  "Completed schedule left a floating panel or stole focus")
        print("Native tool handoffs passed")
    }

    private static func keyboardShortcuts() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let directory = ["id": "directory:example", "kind": "directory", "title": "Example"]
        picker.open(context: ["client_id": "client:one"])
        picker.receive(["id": picker.pending, "type": "results", "rows": [directory]])
        func press(_ code: CGKeyCode, _ flags: CGEventFlags) -> Bool {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            key.flags = (123...126).contains(code) ? flags.union([.maskSecondaryFn, .maskNumericPad]) : flags
            return picker.panel.performKeyEquivalent(with: NSEvent(cgEvent: key)!)
        }
        try check(press(124, .maskCommand) && picker.backend.requests.last?.fields["base_id"] as? String == "directory:example",
                  "Command-Right with hardware arrow flags must browse the selected folder")
        picker.receive(["id": picker.pending, "type": "results", "scope": "directory", "directories_loaded": true,
                        "directories_base": "/example", "rows": [directory]])
        try check(press(123, .maskCommand) && picker.backend.requests.last?.fields["parent"] as? Bool == true,
                  "Command-Left with hardware arrow flags must browse the parent")
        picker.receive(["id": picker.pending, "type": "results", "scope": "directory", "directories_loaded": true,
                        "directories_base": "/", "rows": []])
        picker.setActionBusy(true)
        picker.setActionBusy(false)
        let atRoot = picker.backend.requests.count
        try check(!picker.content.directoryUp.isEnabled && press(123, .maskCommand)
                  && picker.backend.requests.count == atRoot && !picker.content.status.stringValue.contains("↵"),
                  "An empty filesystem root has neither a parent folder nor a selection to open")
        var parentEnabled: Bool?
        picker.popUpActions = { menu, _ in parentEnabled = menu.item(withTitle: "Parent folder")?.isEnabled }
        picker.showActions()
        try check(parentEnabled == false, "The Actions menu must also disable Parent at root")
        try check(press(19, [.maskCommand, .maskAlphaShift]) && picker.scope == "session",
                  "Caps Lock must leave Command-2 scope navigation available")
    }

    private static func rapidReturn() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let view = picker.content
        let context = ["client_id": "client:rapid", "session_id": "session:home"]
        func edit(_ text: String) {
            view.search.stringValue = text
            picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.search))
        }
        func results(_ query: String, kind: String = "window", id: Int? = nil, stale: Bool = false, matched: Int = 1,
                     highlight: [Int]? = nil) {
            var rows: [[String: Any]] = [
                ["id": "session:parent", "title": "Session", "kind": "session", "context_only": true, "host": "Build Mac"],
                ["id": "chosen", "title": "Latest", "kind": kind, "parent_id": "session:parent", "stale": stale, "host": "Build Mac"]
            ]
            if let highlight { rows[1]["matches"] = ["title": highlight] }
            picker.receive(["id": id ?? picker.pending, "type": "results", "query": query,
                            "scope": picker.scope, "rows": rows, "preferred_id": "chosen", "remote_hosts": ["Build Mac"],
                            "shown_matches": 1, "matched": matched])
        }
        func activations() -> [String] {
            picker.backend.requests.compactMap { $0.type == "activate" ? $0.fields["target_id"] as? String : nil }
        }
        picker.open(context: context)
        results("")
        edit("lt")
        results("lt", highlight: [0, 1, 2, 1])
        let previous = picker.pending
        func marks() -> [NSRange] { picker.items[1].matchRanges(for: "title", in: "Latest") }
        try check(marks().count == 2 && picker.selectedItem?.id == "chosen",
                  "A match-only change must update the old row and keep the preferred selection")
        edit("late")
        results("late", highlight: [0, 4])
        results("lt", id: previous, highlight: [0, 1, 2, 1])
        try check(marks() == [NSRange(location: 0, length: 4)], "A stale query replaced the current highlights")
        picker.clearSearch()
        // The highlight clears synchronously. Activation still has to wait
        // for the pending query, even though the row stays selected.
        try check(marks().isEmpty && view.table.selectedRow == 1 && picker.selectedItem == nil,
                  "Clearing must remove emphasis before the helper responds")
        results("")
        edit("r: lt")
        results("r: lt", highlight: [0, 1, 2, 1])
        edit("r: ")
        try check(marks().isEmpty, "A host-only query must remove earlier title matches")
        edit("")
        results("")
        picker.open(context: context)
        try check(picker.openingFrameHadRows, "Expected cached opening")
        edit("latest")
        picker.accept()
        results("")
        try check(activations().isEmpty && picker.backend.requests.last?.fields["query"] as? String == "latest",
                  "Return must wait for results of the text typed during opening")
        results("latest")
        try check(activations() == ["chosen"], "Fast Return should switch once to the fresh preferred tab")
        picker.receive(["id": picker.activation!, "type": "activated"])

        picker.open(context: context)
        results("")
        edit("test")
        let older = picker.pending
        edit("tests")
        picker.accept()
        results("test", id: older)
        try check(activations().count == 1, "An older result cannot consume a queued Return")
        results("tests")
        try check(activations() == ["chosen", "chosen"], "The latest pending search must honor Return")
        picker.receive(["id": picker.activation!, "type": "activated"])

        for reason in ["edit", "scope", "field", "focus", "navigation", "expired", "create", "directory", "stale", "swap", "action"] {
            picker.open(context: context)
            edit("test")
            if reason == "swap" { picker.swapSource = picker.items.last }
            if reason == "action" { picker.targetRoute = .rename }
            picker.accept()
            if ["action", "swap"].contains(reason) {
                try check(picker.pendingReturn == nil, "A management Return cannot be deferred")
            }
            picker.swapSource = nil
            picker.targetRoute = nil
            switch reason {
            case "edit": edit("edited")
            case "scope": picker.changeScope(2)
            case "field": picker.changeSearchField()
            case "navigation": picker.move(1)
            case "focus": picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
            case "expired": picker.pendingReturn = .init(request: picker.pending, search: picker.activeSearch, deadline: 0)
            default: break
            }
            results("")
            results(view.search.stringValue, kind: ["create", "directory"].contains(reason) ? reason : "window",
                    stale: reason == "stale")
            try check(activations().count == 2 && picker.pendingReturn == nil, "Unexpected deferred activation after \(reason)")
        }
        picker.open(context: context)
        results("")
        edit("r: cargo")
        results("r: cargo", matched: 120)
        try check(view.status.stringValue == "Build Mac   ›   Session   ›   Latest" && view.count.stringValue == "1 of 120 matches",
                  "Truncating results lost the host, parent or result count")
        var host = "Build Mac"
        picker.popUpActions = { menu, _ in
            if let item = menu.item(withTitle: "Host")?.submenu?.item(withTitle: host) {
                picker.chooseFilter(item)
            }
        }
        try check(picker.command("/") && view.search.stringValue == "h:\"Build Mac\" cargo",
                  "Choosing a named host must replace the prefix while keeping the search")
        host = "All hosts"
        view.filters.performClick(nil)
        try check(view.search.stringValue == "cargo" && picker.backend.requests.last?.fields["query"] as? String == "cargo",
                  "All hosts should remove just the host selector")
        picker.popUpActions = { menu, _ in
            if let item = menu.item(withTitle: "Search in")?.submenu?.item(withTitle: "Paths") {
                picker.chooseFilter(item)
            }
        }
        try check(picker.command("/") && picker.searchField == "path" && picker.command("3")
                  && picker.scope == "window" && view.scopeIndex == 2 && view.search.stringValue == "cargo",
                  "The optional menu and Command-3 should preserve search text and field")
        picker.panelIsKey = { false }
        picker.acceptOpeningWhenReady = true
        picker.pendingRemotePrevious = .activate
        var cancelled = false
        picker.popUpActions = { _, _ in
            cancelled = !picker.acceptOpeningWhenReady && picker.pendingRemotePrevious == nil
        }
        try check(picker.command("/") && cancelled && !picker.projectSearchVisible,
                  "Opening Filters must cancel queued switches, and clicking away must dismiss the picker")
        print("Rapid Return and host selectors passed")
    }

    private static func quickNavigation() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let view = picker.content
        let table = view.table
        let origin = ["client_id": "client:one", "session_id": "session:a"]
        func key(_ text: String, _ flags: NSEvent.ModifierFlags = .control, repeated: Bool = false) -> Bool {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: picker.panel.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: 0)!
            return picker.shortcut(event)
        }
        func results(_ rows: [[String: Any]]) {
            picker.receive(["id": picker.pending, "type": "results", "query": view.search.stringValue, "rows": rows])
            view.layoutSubtreeIfNeeded()
        }
        func badge(_ index: Int) -> String? {
            (table.view(atColumn: 0, row: index, makeIfNecessary: true) as? PickerCell)?.rowShortcut
        }
        let rows: [[String: Any]] = (0..<38).map { i in
            ["id": "window:\(i)", "kind": "window", "title": "Tab \(i)", "context_only": i == 1]
        }
        picker.open(context: origin)
        results(rows)
        func cycle(_ backwards: Bool) -> Bool {
            let flags: NSEvent.ModifierFlags = backwards ? [.shift, .control] : .control
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: picker.panel.windowNumber, context: nil, characters: "\t",
                charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
            return picker.panel.performKeyEquivalent(with: event)
        }
        let mixed: [[String: Any]] = [
            ["id": "root", "kind": "session"], ["id": "tab", "kind": "window"],
            ["id": "pane", "kind": "pane"], ["id": "cached", "kind": "window", "host": "lab", "stale": true],
            ["id": "context", "kind": "window", "context_only": true],
            ["id": "remote", "kind": "window", "host": "build"], ["id": "project", "kind": "directory"]
        ]
        picker.query()
        results(mixed)
        let beforeCycle = picker.backend.requests.count
        try check(cycle(false) && table.selectedRow == 1 && cycle(false) && table.selectedRow == 5
                  && cycle(false) && table.selectedRow == 1 && cycle(true) && table.selectedRow == 5
                  && picker.backend.requests.count == beforeCycle,
                  "Control-Tab should wrap through live local and remote tabs without issuing queries")
        picker.query()
        try check(cycle(false) && table.selectedRow == 5, "Tab cycling should never navigate old results")
        results(rows)
        try check(view.rowShortcuts.count == 9 && badge(0) == "⌃1" && badge(1) == nil && badge(2) == "⌃2",
                  "Badges must skip contextual parents and number the first nine choices")
        try check(key("j") && table.selectedRow == 2 && key("k") && table.selectedRow == 0,
                  "Control-J and Control-K should use ordinary navigation")
        picker.focusSearch()
        view.search.stringValue = "tab"
        picker.query()
        let before = picker.backend.requests.count
        try check(!key("k") && key("2") && !key("2", .option) && picker.backend.requests.count == before,
                  "Leave editing keys alone and never jump to the last query's result")
        results(rows)
        try check(!key("k") && key("j") && table.selectedRow == 2, "Control-K belongs to the field while editing")
        picker.settings.controlKAlwaysMoves = { true }
        try check(key("k") && table.selectedRow == 0, "Control-K can opt into unconditional navigation")
        picker.settings.controlKAlwaysMoves = { false }
        guard let editor = view.search.currentEditor() as? NSTextView else {
            throw TestFailure(description: "Missing search editor")
        }
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try check(editor.hasMarkedText() && !key("j") && !key("k") && !key("1"),
                  "IME composition owns navigation and digit input")
        picker.query()
        picker.accept()
        try check(picker.pendingReturn == nil && picker.activation == nil, "IME composition owns Return")
        editor.unmarkText()
        view.search.stringValue = "tab"
        picker.query()
        results(rows)
        try check(picker.panel.makeFirstResponder(table) && key("j") && key("k") && table.selectedRow == 0,
                  "List focus permits Control-K with a nonempty search")
        table.scrollRowToVisible(36)
        view.layoutSubtreeIfNeeded()
        guard let first = view.rowShortcuts.first(where: { $0.value == 1 })?.key else {
            throw TestFailure(description: "Missing row badges after scroll")
        }
        try check(first > 0 && badge(first) == "⌃1" && key("1", repeated: true) && picker.activation == nil,
                  "Scrolling must renumber the visible cells, and a held key must not activate one")
        try check(key("1") && picker.backend.requests.last?.type == "activate"
                  && picker.backend.requests.last?.fields["target_id"] as? String == "window:\(first)",
                  "Control-1 should open exactly the visible numbered row")
        picker.receive(["id": picker.activation!, "type": "activated"])
        picker.settings.optionRowShortcuts = { true }
        picker.open(context: origin)
        results([["id": "create:x", "kind": "create", "title": "Create x"]])
        try check(view.rowShortcuts.isEmpty && !key("1", .option) && picker.activation == nil,
                  "Unassigned Option digits must remain available for typing, never create a session")
        view.search.stringValue = "l:missing"
        picker.query()
        picker.receive(["id": picker.pending, "type": "results", "query": "l:missing",
                        "local_only": true, "remote_pending": true, "rows": []])
        try check(view.emptyDetail.stringValue == picker.noMatchingHint && !picker.canUpdateRemoteSessions,
                  "A local-only search must not poll or tell the user to wait for remote hosts")
        view.search.stringValue = "r:build"
        picker.query()
        results([["id": "remote", "kind": "session", "title": "Build", "host": "build"]])
        try check(picker.canUpdateRemoteSessions && !key("1") && badge(0) == "⌥1" && key("1", .option)
                  && picker.backend.requests.last?.fields["target_id"] as? String == "remote"
                  && picker.backend.requests.last?.fields["native_reveal"] as? Bool == true,
                  "Option shortcuts must follow Enter's normal remote routing")
    }

    private static func visibleResultMetadata() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        picker.open(context: ["client_id": "client:one"])
        let table = picker.content.table
        func results(_ ids: [Int]) {
            let rows = ids.map { ["id": "pane:\($0)", "kind": "pane", "title": "Pane \($0)", "path": "/work/\($0)"] }
            picker.receive(["id": picker.pending, "type": "results", "rows": rows,
                            "query": picker.content.search.stringValue])
            picker.content.layoutSubtreeIfNeeded()
        }
        func checkRow(_ index: Int, target: Int) throws {
            table.scrollRowToVisible(index)
            picker.content.layoutSubtreeIfNeeded()
            let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? PickerCell
            try check(cell?.primary.stringValue == "Pane \(target)" && cell?.path.stringValue == "/work/\(target)",
                      "Scrolled row \(index) retained metadata from a previous ranking")
        }

        results(Array(0..<100))
        try checkRow(90, target: 90)
        picker.content.search.stringValue = "pane"
        picker.query()
        results(Array((0..<100).reversed()))
        try checkRow(0, target: 99)
        try checkRow(90, target: 9)
        picker.content.search.stringValue = "pane 2"
        picker.query()
        results([2])
        try checkRow(0, target: 2)
    }

    private static func treeKeyboardFocus() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        picker.open(context: ["client_id": "client:one"])
        let content = picker.content
        let rows = [["id": "s", "kind": "session", "title": "Work"],
                    ["id": "w", "parent_id": "s", "kind": "window", "title": "Editor"],
                    ["id": "p", "parent_id": "w", "kind": "pane", "title": "Tests"]]
        picker.receive(["id": picker.pending, "type": "results", "rows": rows, "preferred_id": "s"])
        let editor = NSTextView()
        func arrow(_ code: CGKeyCode) {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            key.flags = [.maskNumericPad, .maskSecondaryFn]
            content.table.keyDown(with: NSEvent(cgEvent: key)!)
        }
        let requestCount = picker.backend.requests.count
        try check(!picker.control(content.search, textView: editor, doCommandBy: #selector(NSResponder.moveRight(_:)))
                  && !picker.control(content.search, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))),
                  "Left and Right must remain text editing commands in the search field")
        try check(picker.control(content.search, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
                  && picker.panel.firstResponder === content.table,
                  "Tab in search must enter the results")
        arrow(124)
        arrow(124)
        try check(content.table.selectedRow == 2, "Two Right presses must reach the pane")
        arrow(124)
        try check(content.table.selectedRow == 2, "Right on a leaf must preserve the selection")
        arrow(123)
        try check(content.table.selectedRow == 1, "Left from the pane must select its tab")
        try check(picker.backend.requests.count == requestCount,
                  "Moving through the tree must not search, create, or activate a target")
        content.search.stringValue = "a different search"
        picker.query()
        arrow(123)
        try check(content.table.selectedRow == 1, "An outstanding query cannot navigate obsolete results")
        content.search.stringValue = ""
        picker.changeScope(2)
        picker.receive(["id": picker.pending, "type": "results", "scope": "window", "rows": [rows[1]]])
        try check(content.count.stringValue == "1 tab", "Tab scope must name its single match")
    }

    private static func residentRemoteCatalog() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let context = ["client_id": "client:home", "session_id": "session:a"]
        let local = [["id": "session:a", "kind": "session", "title": "A"],
                     ["id": "session:b", "kind": "session", "title": "B"]]
        let remote = ["id": "remote:build:session:a", "kind": "session", "host": "build",
                      "session_id": "session:a", "title": "Remote A"]
        typealias Completion = ([[String: Any]]) -> Void
        var reads: [UInt64] = []
        var finish: Completion?
        picker.readNativeCatalog = { request, completion in
            reads.append(request["token"] as! UInt64)
            finish = completion
        }
        func grant(_ token: UInt64) -> [String: Any] {
            ["token": token, "pid": NSNumber(value: 123), "birth": "macos:123:456"]
        }
        func opening(_ token: UInt64, grantOnOpen: Bool = true) {
            picker.open(context: context)
            var result: [String: Any] = ["id": picker.pending, "type": "results", "rows": local, "preferred_id": "session:b",
                                         "previous_session_pending": true, "remote_pending": true]
            if grantOnOpen { result["native_catalog"] = grant(token) }
            picker.receive(result)
        }
        let catalog = [["label": "build", "sessions": [["session_id": "session:a", "label": "Remote A"]]]] as [[String: Any]]
        for manual in [false, true] {
            opening(10, grantOnOpen: !manual)
            if manual {
                let priorReads = reads.count
                picker.remotePollWork?.perform()
                guard let poll = picker.remotePollRequest else { throw TestFailure(description: "Missing post-open catalog poll") }
                picker.receive(["id": poll, "type": "remote_update", "pending": true, "changed": false, "native_catalog": grant(10)])
                try check(reads.count == priorReads + 1, "An owned remote-update grant was ignored after the opening")
            }
            let origin = picker.pending
            try check(picker.backend.requests[origin - 1].fields["native_catalog"] as? Bool == true
                      && !picker.loading && picker.selectedItem?.id == "session:b",
                      "Waiting for the resident Rex inventory held up the local opening")
            if manual { picker.move(-1) }
            let selected = picker.selectedItem?.id
            guard let finish else { throw TestFailure(description: "The solicited native catalog read did not start") }
            finish(catalog)
            guard let callback = picker.nativeCatalogReply else { throw TestFailure(description: "The resident catalog was discarded") }
            // Direct discovery can finish while this hint is being accepted.
            picker.remotePollWork?.perform()
            guard let poll = picker.remotePollRequest else { throw TestFailure(description: "The direct host poll did not run") }
            let sent = picker.backend.requests[callback - 1]
            try check(picker.pending == origin && sent.type == "native_catalog" && sent.fields["token"] as? UInt64 == 10,
                      "The inventory response replaced the active foreground request")
            picker.receive(["id": callback, "type": "native_catalog", "pending": true, "changed": true])
            picker.receive(["id": poll, "type": "remote_update", "pending": false, "changed": false])
            guard let rows = picker.remoteResultsRequest else { throw TestFailure(description: "Accepted catalog did not refresh remote results") }
            picker.receive(["id": rows, "type": "results", "rows": local + [remote],
                            "remote_pending": false, "previous_session_id": remote["id"]!,
                            "preferred_id": remote["id"]!])
            try check(picker.selectedItem?.id == (manual ? selected : remote["id"]),
                      "A late resident result lost the previous session or overrode deliberate navigation")
        }

        opening(20)
        picker.receive(["id": picker.pending, "type": "results", "rows": local, "native_catalog": grant(99)])
        try check(reads.last == 20, "A repeated opening result started an unsolicited native read")
        let old = finish!
        let previousOrigin = picker.pending
        opening(21)
        let valid = finish!
        var count = picker.backend.requests.count
        old(catalog)
        picker.receive(["id": previousOrigin, "type": "results", "native_catalog": grant(99)])
        picker.receive(["id": picker.pending + 100, "type": "remote_update", "native_catalog": grant(99)])
        try check(count == picker.backend.requests.count && reads.last == 21, "Obsolete or unsolicited catalog was accepted")
        picker.backend.connection += 1
        valid(catalog)
        try check(count == picker.backend.requests.count, "Inventory went to a replacement helper connection")
        opening(22)
        let dismissed = finish!
        picker.dismiss()
        count = picker.backend.requests.count
        dismissed(catalog)
        try check(count == picker.backend.requests.count, "Inventory was sent after the originating panel closed")

        opening(23)
        let accepted = finish!
        picker.refresh()
        count = picker.backend.requests.count
        accepted(catalog)
        try check(count == picker.backend.requests.count, "Explicit refresh accepted a previous inventory")
        let large: [[String: Any]] = [["label": String(repeating: "\"", count: 32 * 1024)]]
        try check(RemoteSessionAutomation.boundedCatalog(large, token: 1).isEmpty
                  && RemoteSessionAutomation.boundedCatalog(catalog, token: 1).count == 1,
                  "An oversized escaped JSON frame was truncated or sent to the helper")
        try check(RemoteSessionAutomation.readCatalog(["pid": ProcessInfo.processInfo.processIdentifier,
                                                       "birth": "stale"]).isEmpty,
                  "A catalog read accepted a replaced process")
    }

    // M-795: Enter on a session, tab or pane hides the panel within the same
    // main-queue turn, keeps it key with keys dropped, and ends at the reply.
    // Each panel is ordered in only far off every screen, checked while still
    // transparent, so "ordered out" is real and no window ever appears. Key
    // state, app activation and speech go through injected closures.
    private static func hideAtEnter() throws {
        var template = Array("/tmp/imux-switch-trace-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw TestFailure(description: "Cannot create a trace directory") }
        let root = URL(fileURLWithPath: String(cString: made), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var key = true
        var activations = 0
        var spoken: [String] = []
        var pickers: [PickerApplication] = []
        defer { for picker in pickers { picker.panel.orderOut(nil); picker.panel.close() } }
        let screens = ScreenGuard()
        func makePicker(_ name: String, trace: Bool = true) -> PickerApplication {
            let picker = PickerApplication()
            picker.settings.traceEnabled = { trace }
            picker.trace.log = PickerTraceLog(directory: root.appendingPathComponent(name))
            picker.setupPanel()
            picker.panel.isReleasedWhenClosed = false
            picker.panelIsKey = { key }
            picker.activateOrigin = { _ in activations += 1 }
            picker.announce = { spoken.append($0) }
            // No test reads the app in front: the origin is set where a check needs one.
            picker.frontmostApplication = { nil }
            screens.watch(picker.panel, name)
            pickers.append(picker)
            return picker
        }
        let remoteID = "remote:server:window:secret"
        let rows: [[String: Any]] = [
            ["id": "session:home", "kind": "session", "title": "Home", "current": true],
            ["id": "session:local", "kind": "session", "title": "Local work"],
            ["id": "session:local/tab", "kind": "window", "title": "Local tab", "parent_id": "session:local"],
            ["id": remoteID, "kind": "window", "title": "Remote tab", "host": "devbox", "host_id": "host:devbox",
             "session_id": "session:remote", "window_id": "window:remote"],
            ["id": "directory:secret", "kind": "directory", "title": "Secret project", "path": "/Users/secret/project"],
        ]
        func deliver(_ picker: PickerApplication, _ shown: [[String: Any]] = rows, preferred: String = "session:local",
                     extra: [String: Any] = [:]) {
            picker.receive(["id": picker.pending, "type": "results", "query": picker.content.search.stringValue,
                            "rows": shown, "preferred_id": preferred].merging(extra) { $1 })
        }
        func open(_ picker: PickerApplication, preferred: String = "session:local") throws {
            // open() moves the panel onto the screen, so it is never ordered in then.
            picker.panel.orderOut(nil)
            picker.open(context: ["client_id": "client:one", "session_id": "session:home"])
            deliver(picker, preferred: preferred)
            try orderInOffscreen(picker.panel, opaque: true)
        }
        // open() reads the frontmost app as the origin; make it this process,
        // with Automation known to be granted.
        func grantAutomation(_ picker: PickerApplication) {
            picker.originApplication = NSRunningApplication.current
            picker.automationReady = (pid: getpid(), birth: RemoteSessionAutomation.processBirth(getpid()) ?? "")
        }
        func select(_ picker: PickerApplication, _ id: String) throws {
            guard let index = picker.items.firstIndex(where: { $0.id == id }) else { throw TestFailure(description: "Missing row \(id)") }
            picker.content.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        func activates(_ picker: PickerApplication) -> [String] {
            picker.backend.requests.compactMap { $0.type == "activate" ? $0.fields["target_id"] as? String : nil }
        }
        func isHidden(_ picker: PickerApplication) -> Bool {
            picker.panel.alphaValue == 0 && picker.panel.ignoresMouseEvents && picker.panel.holdsKeys
        }
        func isRestored(_ picker: PickerApplication) -> Bool {
            picker.panel.alphaValue == 1 && !picker.panel.ignoresMouseEvents && !picker.panel.holdsKeys
        }
        func spin(_ seconds: TimeInterval) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }
        func waitForMarker(_ picker: PickerApplication) throws {
            // The main queue can be busy past the timer's deadline. Wait for
            // the callback even when loss of key should suppress the marker.
            try check(picker.switchMarkerWork != nil, "The switch did not schedule its marker")
            let deadline = Date(timeIntervalSinceNow: 2)
            while picker.switchMarkerWork != nil && Date() < deadline { spin(0.005) }
            try check(picker.switchMarkerWork == nil, "The switch marker timer did not fire")
        }
        func keyEvent(_ type: NSEvent.EventType, _ picker: PickerApplication, _ text: String, keyCode: UInt16,
                      modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
                             windowNumber: picker.panel.windowNumber, context: nil, characters: text,
                             charactersIgnoringModifiers: text, isARepeat: false, keyCode: keyCode)!
        }
        func type(_ picker: PickerApplication, _ text: String, keyCode: UInt16) {
            picker.panel.sendEvent(keyEvent(.keyDown, picker, text, keyCode: keyCode))
            picker.panel.sendEvent(keyEvent(.keyUp, picker, text, keyCode: keyCode))
        }
        func records(_ picker: PickerApplication) -> [[String: Any]] {
            picker.trace.log.drain()
            let text = (try? String(contentsOf: picker.trace.log.currentFile, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? [:] }
        }
        func number(_ record: [String: Any], _ field: String) -> Double? { (record[field] as? NSNumber)?.doubleValue }

        // A local row hides on the same turn as Enter, with no orderOut, and
        // keys typed before the reply edit nothing and send nothing.
        let local = makePicker("local")
        try open(local)
        try check(local.selectedItem?.id == "session:local" && local.panel.isVisible && isRestored(local),
                  "The local fixture did not open with an opaque, selectable panel")
        local.accept()
        try check(isHidden(local) && local.panel.isVisible && local.projectSearchVisible
                  && local.switchTarget?.id == "session:local" && activates(local) == ["session:local"],
                  "Enter on a local row did not hide the panel within the same main-queue turn, or ordered it out")
        try check(spoken.last == "Switching to Local work", "The hidden state was not announced: \(spoken)")
        let sentBeforeKeys = local.backend.requests.count
        type(local, "x", keyCode: 7)
        type(local, "\r", keyCode: 36)
        type(local, "\u{1b}", keyCode: 53)
        // Key equivalents are swallowed without a beep and reach no command:
        // Cmd+Q would hide the held picker, Cmd+1 change its scope, Cmd+R
        // refresh. Counters stand in for the commands, so a regression records
        // the call instead of running it.
        let realCommand = local.panel.onCommand, realShortcut = local.panel.onShortcut
        var reached: [String] = []
        local.panel.onCommand = { reached.append("command \($0)"); return true }
        local.panel.onShortcut = { reached.append("shortcut \($0.charactersIgnoringModifiers ?? "")"); return false }
        for (text, code) in [("r", UInt16(15)), ("1", UInt16(18)), ("q", UInt16(12))] {
            try check(local.panel.performKeyEquivalent(with: keyEvent(.keyDown, local, text, keyCode: code, modifiers: .command)),
                      "A held panel did not swallow Cmd+\(text)")
        }
        local.panel.onCommand = realCommand
        local.panel.onShortcut = realShortcut
        try check(reached.isEmpty, "A held panel passed key equivalents to the picker: \(reached)")
        try check(local.content.search.stringValue.isEmpty && local.backend.requests.count == sentBeforeKeys
                  && isHidden(local) && local.activation != nil,
                  "Keys typed before the reply edited the search, sent a request or ended the switch")
        // The real backend queues replies on main, behind the hidden_ms
        // callback. A synchronous reply can overtake it on a busy run loop.
        let replyID = local.activation ?? -1
        DispatchQueue.main.async { local.receive(["id": replyID, "type": "activated"]) }
        let replyDeadline = Date(timeIntervalSinceNow: 2)
        while local.activation != nil && Date() < replyDeadline { spin(0.005) }
        try check(local.activation == nil, "The queued activation reply did not run")
        try check(!local.panel.isVisible && isRestored(local) && local.switchTarget == nil && activations == 1,
                  "The reply did not order the panel out, reset it and return focus to Rex once")
        var trace = records(local)
        let raw = (try? String(contentsOf: local.trace.log.currentFile, encoding: .utf8)) ?? ""
        try check(trace.count == 1 && Set(trace[0].keys) == Set(PickerSwitchTracer.keys),
                  "Expected one switch record with every key: \(raw)")
        let positions = PickerSwitchTracer.keys.compactMap { raw.range(of: "\"\($0)\":")?.lowerBound }
        try check(positions.count == PickerSwitchTracer.keys.count && positions == positions.sorted(),
                  "Switch record keys are not in the documented order: \(raw)")
        try check(trace[0]["event"] as? String == "switch" && trace[0]["kind"] as? String == "session"
                  && trace[0]["remote"] as? Bool == false && trace[0]["hidden"] as? Bool == true
                  && (number(trace[0], "hidden_ms") ?? -1) >= 0
                  && (number(trace[0], "reply_ms") ?? -1) >= (number(trace[0], "hidden_ms") ?? 0)
                  && trace[0]["marker_ms"] is NSNull && trace[0]["resigned_key_ms"] is NSNull
                  && trace[0]["outcome"] as? String == "activated" && trace[0]["panel_key"] as? Bool == true
                  && trace[0]["handed_off"] as? Bool == false,
                  "The switch record lost Enter, hidden or reply: \(raw)")

        // Create and directory rows keep the visible, confirmed behaviour.
        try open(local)
        try select(local, "directory:secret")
        local.accept()
        try check(isRestored(local) && local.switchTarget == nil && local.content.status.stringValue == "Opening project…",
                  "A directory row was hidden at Enter")
        local.receive(["id": local.activation ?? -1, "type": "error", "message": "Directory failed"])
        try check(local.content.status.stringValue == "Directory failed" && records(local).count == 1,
                  "A directory error changed, or a directory Enter wrote a switch record")

        // Without a known Automation grant a remote row stays visible.
        let remote = makePicker("remote")
        try open(remote)
        try select(remote, remoteID)
        remote.accept()
        try check(isRestored(remote) && remote.content.status.stringValue == "Switching to Remote tab…"
                  && remote.switchTarget?.id == remoteID && activates(remote) == [remoteID],
                  "A remote row hid before Automation was known to be granted")
        key = false
        remote.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: remote.panel))
        try check(isRestored(remote), "A loss of key hid a remote switch that was visible at Enter")
        key = true
        remote.receive(["id": remote.activation ?? -1, "type": "error", "message": "First lookup failed", "outcome": "none"])
        try check(remote.panel.level == .floating && remote.content.status.stringValue == "First lookup failed",
                  "A visible remote failure did not restore the picker")

        // A visible switch keeps the normal level throughout, so Rex can cover
        // the picker: its marker only updates the status, and a loss of key
        // changes nothing. Its error still shows in the picker after a loss of
        // key, as before M-795, so a first Automation denial is never lost.
        let visible = makePicker("visible")
        visible.switchMarkerDelay = 0.05
        try open(visible, preferred: remoteID)
        try select(visible, remoteID)
        visible.accept()
        try waitForMarker(visible)
        try check(isRestored(visible) && visible.panel.level == .normal && visible.switchTarget?.id == remoteID
                  && visible.content.status.stringValue == "Still switching to Remote tab…"
                  && spoken.last == "Still switching to Remote tab…",
                  "The marker of a visible switch raised the picker or did not update its status")
        key = false
        visible.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: visible.panel))
        try check(isRestored(visible) && visible.panel.level == .normal,
                  "A visible switch floated over the window the user went to")
        let visibleActivations = activations
        let denied = "Allow Automation access to Rex in System Settings, then press Enter again."
        visible.receive(["id": visible.activation ?? -1, "type": "error", "message": denied, "outcome": "none"])
        try check(visible.panel.isVisible && isRestored(visible) && visible.pendingNotice == nil
                  && visible.content.status.stringValue == denied && spoken.last == denied
                  && visible.replayBlockedID == nil && activations == visibleActivations,
                  "A visible switch's error after a loss of key was not shown in the picker")
        // An unknown outcome there still blocks replay.
        key = true
        visible.accept()
        key = false
        visible.receive(["id": visible.activation ?? -1, "type": "error", "message": "Rex timed out.", "outcome": "unknown"])
        try check(visible.panel.isVisible && visible.replayBlockedID == remoteID && visible.pendingNotice == nil,
                  "A visible switch's unknown outcome after a loss of key allowed a replay")
        // Its `activated` after a loss of key hands focus off (M-569), as before.
        key = true
        visible.move(-1)
        try select(visible, remoteID)
        visible.accept()
        try check(activates(visible).count == 3 && visible.panel.level == .normal, "The visible retry did not start")
        key = false
        visible.receive(["id": visible.activation ?? -1, "type": "activated"])
        try check(!visible.panel.isVisible && isRestored(visible) && visible.panel.level == .floating
                  && activations == visibleActivations, "A visible switch handed off still activated Rex")
        key = true

        // With it, the remote row hides. An error while key restores the same
        // query, selection and rows, announces the error, and Enter retries.
        try open(remote, preferred: remoteID)
        grantAutomation(remote)
        let typed = "Remote"
        remote.content.search.stringValue = typed
        remote.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: remote.content.search))
        deliver(remote, preferred: remoteID)
        try select(remote, remoteID)
        let shownRows = remote.items.map(\.id)
        remote.accept()
        try check(isHidden(remote) && remote.panel.isVisible, "A remote row with Automation granted did not hide")
        spin(0.05)
        let slow = "Rex took too long to identify this Mac's connection. Press Enter again."
        remote.receive(["id": remote.activation ?? -1, "type": "error", "message": slow, "outcome": "none"])
        try check(isRestored(remote) && remote.panel.isVisible && remote.panel.level == .floating
                  && remote.content.search.stringValue == typed && remote.selectedItem?.id == remoteID
                  && remote.items.map(\.id) == shownRows && remote.content.status.stringValue == slow
                  && spoken.last == slow && activations == 1,
                  "An error while key did not restore the query, selection, rows and error text")
        remote.accept()
        try check(activates(remote) == [remoteID, remoteID, remoteID] && isHidden(remote),
                  "Enter did not retry after an error with nothing changed")
        spin(0.05)
        remote.receive(["id": remote.activation ?? -1, "type": "activated", "prepared_client_used": true,
                        "served_by_parked_connection": true, "client_source": "cache", "focus_pending": true,
                        "timing_ms": ["wait": 0, "lookup": 0, "check_and_perform": 212.4]])
        try check(!remote.panel.isVisible && activations == 2, "The retried remote switch did not dismiss")
        trace = records(remote)
        try check(trace.count == 3 && trace[0]["hidden"] as? Bool == false && trace[0]["hidden_ms"] is NSNull
                  && trace[0]["outcome"] as? String == "none"
                  && trace[1]["remote"] as? Bool == true && trace[1]["hidden"] as? Bool == true
                  && trace[1]["kind"] as? String == "window" && trace[1]["outcome"] as? String == "none"
                  && trace[2]["outcome"] as? String == "activated" && trace[2]["prepared_client_used"] as? Bool == true
                  && trace[2]["served_by_parked_connection"] as? Bool == true && trace[2]["client_source"] as? String == "cache"
                  && trace[2]["focus_pending"] as? Bool == true
                  && number(trace[2]["timing_ms"] as? [String: Any] ?? [:], "check_and_perform") == 212.4,
                  "Remote switch records lost their outcome or route fields: \(trace)")

        // An unknown outcome blocks replay of that target until a user action.
        let unknown = "Rex timed out. The switch may still happen."
        let notConfirmed = "Rex did not confirm the switch; it may still happen. ⌘R refreshes."
        func blockReplay(_ picker: PickerApplication) throws {
            try select(picker, remoteID)
            picker.accept()
            spin(0.02)
            picker.receive(["id": picker.activation ?? -1, "type": "error", "message": unknown, "outcome": "unknown"])
            let before = activates(picker).count
            picker.accept()
            try check(isRestored(picker) && picker.replayBlockedID == remoteID && activates(picker).count == before
                      && picker.content.status.stringValue.hasPrefix("Rex did not confirm the last switch")
                      && picker.content.status.toolTip == unknown,
                      "Enter replayed a switch Rex may still carry out")
        }
        try open(remote, preferred: remoteID)
        grantAutomation(remote)
        try select(remote, remoteID)
        remote.accept()
        spin(0.02)
        remote.receive(["id": remote.activation ?? -1, "type": "error", "message": unknown, "outcome": "unknown"])
        try check(remote.content.status.stringValue == notConfirmed && spoken.last == notConfirmed,
                  "An unknown outcome did not say the switch may still happen")
        var before = activates(remote).count
        remote.accept()
        try check(activates(remote).count == before, "Enter replayed a switch Rex may still carry out")
        // A result update that re-selects the same target at a new index keeps the block.
        let inserted = [["id": "session:new", "kind": "session", "title": "New"] as [String: Any]] + rows
        let oldIndex = remote.content.table.selectedRow
        deliver(remote, inserted, preferred: "session:local")
        try check(remote.selectedItem?.id == remoteID && remote.content.table.selectedRow == oldIndex + 1,
                  "The fixture did not re-select the blocked target at a new index")
        remote.accept()
        try check(activates(remote).count == before && remote.replayBlockedID == remoteID,
                  "A result update lifted the replay block")
        // A shorter update drops the old index first: AppKit deselects, then
        // the reply re-selects the target. Neither is the user's choice.
        deliver(remote, [rows[3], rows[4]], preferred: "session:local")
        try check(remote.selectedItem?.id == remoteID && remote.content.table.selectedRow == 0,
                  "The fixture did not move the blocked target to the top")
        remote.accept()
        try check(activates(remote).count == before && remote.replayBlockedID == remoteID,
                  "A shorter result update lifted the replay block")
        // Refreshes and queries the picker starts itself keep it: the refresh
        // after an action, and the re-query when rows answer another query.
        guard let localTab = PickerItem(rows[2]) else { throw TestFailure(description: "Missing local tab") }
        remote.sendAction("zoom", target: localTab)
        remote.receive(["id": remote.actionRequest ?? -1, "type": "action_done", "operation": "zoom"])
        try check(remote.backend.requests.last?.type == "refresh", "The action did not refresh the picker")
        deliver(remote, preferred: remoteID)
        remote.accept()
        try check(remote.selectedItem?.id == remoteID && remote.replayBlockedID == remoteID && activates(remote).count == before,
                  "A refresh the picker started lifted the replay block")
        remote.refresh()
        deliver(remote, preferred: remoteID)
        try check(remote.replayBlockedID == remoteID, "A direct refresh lifted the replay block")
        remote.receive(["id": remote.pending, "type": "results", "query": "elsewhere", "rows": rows, "preferred_id": remoteID])
        try check(remote.backend.requests.last?.type == "query", "Rows for another query did not re-query")
        deliver(remote, preferred: remoteID)
        remote.accept()
        try check(remote.selectedItem?.id == remoteID && remote.replayBlockedID == remoteID && activates(remote).count == before,
                  "A query the picker started lifted the replay block")
        deliver(remote, preferred: "session:local")
        // Typing lifts it: a real key event, now that keys are no longer held.
        type(remote, "r", keyCode: 15)
        try check(remote.content.search.stringValue == "r" && remote.replayBlockedID == nil,
                  "A key typed after the restore did not reach the search or keep the block")
        deliver(remote, preferred: remoteID)
        try select(remote, remoteID)
        remote.accept()
        try check(activates(remote).count == before + 1, "Typing did not re-enable Enter")
        spin(0.02)
        remote.receive(["id": remote.activation ?? -1, "type": "error", "message": unknown, "outcome": "unknown"])
        // Choosing another row lifts it.
        remote.accept()
        before = activates(remote).count
        remote.move(-1)
        remote.move(1)
        try check(remote.selectedItem?.id == remoteID && remote.replayBlockedID == nil, "Choosing another row kept the block")
        remote.accept()
        try check(activates(remote).count == before + 1, "Choosing another row did not re-enable Enter")
        spin(0.02)
        // Cmd+R lifts it.
        remote.receive(["id": remote.activation ?? -1, "type": "error", "message": unknown, "outcome": "unknown"])
        try check(remote.replayBlockedID == remoteID, "The third unknown outcome did not block replay")
        try check(remote.command("r") && remote.replayBlockedID == nil && remote.backend.requests.last?.type == "refresh",
                  "Cmd+R did not lift the block and refresh")
        deliver(remote, preferred: remoteID)
        try select(remote, remoteID)
        before = activates(remote).count
        remote.accept()
        try check(activates(remote).count == before + 1, "Cmd+R did not re-enable Enter")
        spin(0.02)
        remote.receive(["id": remote.activation ?? -1, "type": "activated"])
        // Reopening lifts it too.
        try open(remote, preferred: remoteID)
        grantAutomation(remote)
        try blockReplay(remote)
        remote.panel.orderOut(nil)
        remote.open(context: ["client_id": "client:one", "session_id": "session:home"])
        try check(remote.replayBlockedID == nil, "Reopening kept the replay block")
        // Also on the row the reopening selects again, where no selection
        // change lifts it: only open() does.
        deliver(remote, preferred: "session:local")
        try orderInOffscreen(remote.panel, opaque: true)
        try select(remote, "session:local")
        remote.accept()
        spin(0.02)
        remote.receive(["id": remote.activation ?? -1, "type": "error", "message": unknown, "outcome": "unknown"])
        try check(remote.replayBlockedID == "session:local" && isRestored(remote), "The local row's switch did not block replay")
        remote.panel.orderOut(nil)
        remote.open(context: ["client_id": "client:one", "session_id": "session:home"])
        // Rows are still loading, so read the table's selection itself.
        try check(remote.replayBlockedID == nil && remote.items.indices.contains(remote.content.table.selectedRow)
                  && remote.items[remote.content.table.selectedRow].id == "session:local",
                  "Reopening on the blocked row kept the replay block")
        deliver(remote, preferred: "session:local")
        try orderInOffscreen(remote.panel, opaque: true)
        before = activates(remote).count
        remote.accept()
        try check(activates(remote).count == before + 1 && activates(remote).last == "session:local",
                  "Reopening did not re-enable Enter on the row it selected again")
        spin(0.02)
        remote.receive(["id": remote.activation ?? -1, "type": "activated"])

        // The helper stopping mid-switch is an unknown outcome too.
        try open(remote, preferred: remoteID)
        grantAutomation(remote)
        try select(remote, remoteID)
        remote.accept()
        remote.helperFailed("The search helper stopped.")
        try check(isRestored(remote) && remote.activation == nil && remote.replayBlockedID == remoteID
                  && remote.content.status.stringValue == notConfirmed && records(remote).last?["outcome"] as? String == "lost",
                  "A helper that stopped mid-switch allowed a replay or left the panel hidden")
        // An `activate` line that was never written reached nothing: the
        // helper's own text, no block, and Enter retries.
        let unreachable = "Unable to reach the search helper. Press ⌘R to reconnect."
        remote.move(-1)
        try select(remote, remoteID)
        remote.accept()
        remote.helperFailed(unreachable, unsentRequest: remote.activation)
        try check(isRestored(remote) && remote.activation == nil && remote.replayBlockedID == nil
                  && remote.content.status.stringValue == unreachable && remote.switchTarget == nil
                  && records(remote).last?["outcome"] as? String == "none",
                  "A switch whose activate was never written was reported as possibly happening")
        before = activates(remote).count
        remote.accept()
        try check(activates(remote).count == before + 1, "Enter did not retry after an unwritten activate")
        // A later request of the same switch that was not written (a reveal
        // completion) comes after the activate reached the helper: unknown.
        remote.helperFailed(unreachable, unsentRequest: (remote.activation ?? 0) + 1)
        try check(remote.replayBlockedID == remoteID && remote.content.status.stringValue == notConfirmed,
                  "An unwritten follow-up request hid that the activate had been delivered")
        // With the helper already gone, Enter neither hides nor sends: the
        // reconnect error, as before M-795.
        remote.backend.isRunning = false
        remote.move(-1)
        try select(remote, remoteID)
        let sentBeforeStopped = remote.backend.requests.count
        let recordsBeforeStopped = records(remote).count
        remote.accept()
        remote.backend.isRunning = true
        try check(isRestored(remote) && remote.switchTarget == nil && remote.activation == nil
                  && remote.backend.requests.count == sentBeforeStopped && remote.content.status.stringValue == unreachable
                  && records(remote).count == recordsBeforeStopped,
                  "Enter with the helper gone hid the picker, sent a request or traced a switch")
        // After the user left a hidden switch, the next opening says what
        // happened to it, not the helper's reconnect hint (open() restarts it).
        remote.accept()
        key = false
        remote.helperFailed("The search helper stopped. Press ⌘R to reconnect.")
        key = true
        try check(!remote.panel.isVisible && remote.pendingNotice == "Rex did not confirm the switch to Remote tab; it may still have happened.",
                  "A helper loss after the user left did not keep a switch notice for the next opening")
        try open(remote, preferred: remoteID)
        try check(remote.content.status.stringValue == "Rex did not confirm the switch to Remote tab; it may still have happened."
                  && remote.pendingNotice == nil, "The next opening did not show the helper-loss notice")

        // The bounded wait: still key after the delay shows the marker, keys
        // stay held, and a late reply still dismisses.
        let marker = makePicker("marker")
        marker.switchMarkerDelay = 0.05
        try open(marker)
        var activationsBefore = activations
        marker.accept()
        try waitForMarker(marker)
        try check(marker.panel.alphaValue == 1 && !marker.panel.ignoresMouseEvents && marker.panel.holdsKeys
                  && marker.panel.level == .floating && marker.content.status.stringValue == "Still switching to Local work…"
                  && spoken.last == "Still switching to Local work…",
                  "A switch with no reply did not end in a visible state within the bound")
        // Leaving the shown marker hides it again; keys stay held.
        key = false
        marker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: marker.panel))
        try check(isHidden(marker) && marker.panel.isVisible, "The marker kept covering the window the user went to")
        key = true
        marker.receive(["id": marker.activation ?? -1, "type": "activated"])
        try check(!marker.panel.isVisible && isRestored(marker) && activations == activationsBefore + 1,
                  "A late reply after the marker did not dismiss")
        try check(number(records(marker)[0], "marker_ms").map { $0 >= 50 } == true, "The marker was not traced")
        // No longer key: the marker shows nothing over the window the user moved to.
        try open(marker)
        activationsBefore = activations
        key = false
        marker.accept()
        try waitForMarker(marker)
        try check(isHidden(marker) && marker.content.status.stringValue == "Switching to Local work…",
                  "The marker covered the window the user moved to")
        marker.receive(["id": marker.activation ?? -1, "type": "activated"])
        try check(!marker.panel.isVisible && activations == activationsBefore, "A handed-off switch activated Rex")
        key = true

        // M-569 through the real routing order: Enter hides, the panel loses
        // key, then the reply arrives. Nothing is activated; the control is.
        let handoff = makePicker("handoff")
        for keepsKey in [false, true] {
            try open(handoff, preferred: remoteID)
            grantAutomation(handoff)
            try select(handoff, remoteID)
            handoff.accept()
            try check(handoff.switchTarget?.id == remoteID && isHidden(handoff), "The hand-off fixture did not hide")
            spin(0.02)
            activationsBefore = activations
            if !keepsKey {
                key = false
                handoff.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: handoff.panel))
            }
            handoff.receive(["id": handoff.activation ?? -1, "type": "activated"])
            try check(!handoff.panel.isVisible && isRestored(handoff)
                      && activations == activationsBefore + (keepsKey ? 1 : 0),
                      keepsKey ? "A switch that kept key did not return focus to Rex once"
                               : "A switch handed off to another app still activated Rex")
            key = true
        }
        trace = records(handoff)
        try check(trace.count == 2 && (number(trace[0], "resigned_key_ms") ?? -1) >= 0
                  && trace[0]["panel_key"] as? Bool == false && trace[0]["handed_off"] as? Bool == true
                  && trace[1]["resigned_key_ms"] is NSNull && trace[1]["handed_off"] as? Bool == false,
                  "The hand-off was not traced: \(trace)")

        // An error after the user left: ordered out, nothing activated, and
        // the next opening says so once.
        try open(handoff)
        activationsBefore = activations
        handoff.accept()
        key = false
        let late = "The selected target is no longer available; refresh the picker"
        handoff.receive(["id": handoff.activation ?? -1, "type": "error", "message": late])
        key = true
        try check(!handoff.panel.isVisible && isRestored(handoff) && activations == activationsBefore && handoff.pendingNotice == late,
                  "An error after the user left re-showed the panel or activated Rex")
        handoff.panel.orderOut(nil)
        handoff.open(context: ["client_id": "client:one", "session_id": "session:home"])
        try check(handoff.content.status.stringValue == late && handoff.pendingNotice == nil,
                  "The next opening did not show the earlier error at once")
        // The opening's own helper notice joins the earlier error, and the
        // same text shows once.
        let focusNotice = "Build tab on build: The session opened, but Rex could not focus the selection"
        deliver(handoff, extra: ["notice": focusNotice])
        try check(handoff.content.status.stringValue == "\(late) · \(focusNotice)"
                  && handoff.content.status.toolTip == "\(late) · \(focusNotice)",
                  "The opening's rows replaced the earlier error or dropped their own notice")
        handoff.panel.orderOut(nil)
        handoff.open(context: ["client_id": "client:one", "session_id": "session:home"])
        deliver(handoff)
        try check(handoff.content.status.stringValue != late && !handoff.content.status.stringValue.contains(focusNotice),
                  "The earlier error was shown twice")
        try orderInOffscreen(handoff.panel, opaque: true)
        handoff.accept()
        key = false
        handoff.receive(["id": handoff.activation ?? -1, "type": "error", "message": late])
        key = true
        handoff.panel.orderOut(nil)
        handoff.open(context: ["client_id": "client:one", "session_id": "session:home"])
        deliver(handoff, extra: ["notice": late])
        try check(handoff.content.status.stringValue == late, "The same notice from the helper was shown twice")

        // Privacy: no names, ids, hosts, paths or error text in any record.
        let secrets = ["Local work", "Remote tab", "Secret", "session:local", "session:remote", remoteID, "devbox",
                       "host:devbox", "/Users/secret", "client:one", "Rex took too long", "may still happen",
                       "no longer available", "search helper"]
        for name in ["local", "remote", "visible", "marker", "handoff"] {
            let text = (try? String(contentsOf: root.appendingPathComponent(name).appendingPathComponent("picker-trace.jsonl"),
                                    encoding: .utf8)) ?? ""
            try check(!text.isEmpty && !secrets.contains(where: { text.contains($0) }), "A switch record leaked a name: \(text)")
        }
        // Tracing off: nothing is written.
        let quiet = makePicker("quiet", trace: false)
        try open(quiet)
        quiet.accept()
        quiet.receive(["id": quiet.activation ?? -1, "type": "activated"])
        quiet.trace.log.drain()
        try check(!FileManager.default.fileExists(atPath: quiet.trace.log.directory.path), "Tracing off still wrote a switch record")

        // Readiness: checked without a prompt, once per app process; a denied
        // check is repeated at the next open. Enter needs the same origin.
        let ready = makePicker("ready", trace: false)
        var checks: [(pid_t, String)] = []
        var granted = false
        ready.automationGranted = { pid, birth in checks.append((pid, birth)); return granted }
        func settle() {
            let end = Date(timeIntervalSinceNow: 2)
            while ready.automationCheckPID != nil && Date() < end { spin(0.005) }
        }
        ready.checkAutomation(pid: getpid())
        settle()
        try check(checks.count == 1 && checks[0].1 == RemoteSessionAutomation.processBirth(getpid()) && ready.automationReady == nil,
                  "A denied Automation check was kept")
        granted = true
        ready.checkAutomation(pid: getpid())
        settle()
        ready.checkAutomation(pid: getpid())
        settle()
        try check(checks.count == 2 && ready.automationReady?.pid == getpid(), "A granted check was not kept once per process")
        ready.originApplication = NSRunningApplication.current
        try check(ready.originAutomationReady, "The granted origin was not ready at Enter")
        ready.originApplication = nil
        try check(!ready.originAutomationReady, "Another origin counted as ready")
        ready.originApplication = NSRunningApplication.current
        ready.automationReady = (pid: getpid(), birth: "macos:0:0")
        try check(!ready.originAutomationReady, "A replaced process counted as ready")
        try check(!RemoteSessionAutomation.permissionReady(pid: getpid(), birth: RemoteSessionAutomation.processBirth(getpid()) ?? ""),
                  "A process that is not Rex passed the permission check")

        // Wiring: open() checks the origin Rex app's Automation off the main
        // queue, once per app process, and a remote Enter then hides. Another
        // origin is checked anew; an origin that is not Rex is never checked.
        // Stand-in origins are the test's parent and grandparent processes.
        let wired = makePicker("wired", trace: false)
        guard let first = parentProcess(of: getpid()), let second = parentProcess(of: first),
              let firstBirth = RemoteSessionAutomation.processBirth(first) else {
            throw TestFailure(description: "Cannot name two parent processes for the origin checks")
        }
        var origin: NSRunningApplication = StandInApplication(pid: first)
        var wiredChecks: [(pid: pid_t, birth: String, onMain: Bool)] = []
        var wiredGrants: Set<pid_t> = [first]
        wired.frontmostApplication = { origin }
        wired.isRexApplication = { $0 is StandInApplication }
        wired.automationGranted = { pid, birth in
            wiredChecks.append((pid: pid, birth: birth, onMain: Thread.isMainThread))
            return wiredGrants.contains(pid)
        }
        func settleWired() {
            let end = Date(timeIntervalSinceNow: 2)
            repeat { spin(0.005) } while wired.automationCheckPID != nil && Date() < end
        }
        try open(wired, preferred: remoteID)
        settleWired()
        try check(wiredChecks.count == 1 && wiredChecks[0].pid == first && wiredChecks[0].birth == firstBirth
                  && !wiredChecks[0].onMain && wired.automationReady?.pid == first && wired.originAutomationReady,
                  "open() did not check the origin Rex app's Automation once, off the main queue")
        try select(wired, remoteID)
        wired.accept()
        try check(isHidden(wired), "A remote Enter after open() found the grant did not hide")
        wired.receive(["id": wired.activation ?? -1, "type": "activated"])
        try open(wired, preferred: remoteID)
        settleWired()
        try check(wiredChecks.count == 1 && wired.originAutomationReady, "A second open with the same origin checked again")
        origin = StandInApplication(pid: second)
        wiredGrants = []
        try open(wired, preferred: remoteID)
        settleWired()
        try check(wiredChecks.count == 2 && wiredChecks[1].pid == second && wired.automationReady == nil
                  && !wired.originAutomationReady, "Another origin kept the first one's readiness")
        try select(wired, remoteID)
        wired.accept()
        try check(isRestored(wired) && wired.content.status.stringValue == "Switching to Remote tab…",
                  "A remote Enter for an origin without a grant hid the picker")
        wired.receive(["id": wired.activation ?? -1, "type": "activated"])
        wired.isRexApplication = { _ in false }
        try open(wired, preferred: remoteID)
        settleWired()
        try check(wiredChecks.count == 2, "An origin that is not Rex was checked")

        try screens.verify()
        withExtendedLifetime(pickers) {}
        print("Hide-at-Enter checks passed: hidden on the Enter turn, keys and key equivalents held, click-through, reply dismiss, visible create/directory and first remote Enter (normal level kept by its marker and loss of key, its late error shown), error restore and retry, no replay after unknown (kept across re-selection and the picker's own refresh and query; typing, another row, Cmd+R, reopen lift it), helper loss (unwritten activate retries; notice after leaving), bounded marker, M-569 hand-off, late error as next-open notice merged with the helper's, announcements, switch trace and privacy, Automation readiness wired through open(), no panel ordered in on a screen")
    }

    /// M-796: the resident picker runs client lookups the helper grants it,
    /// off the main thread, with no new process, and answers each once.
    private static func nativeLookups() throws {
        var pickers: [PickerApplication] = []
        defer { for picker in pickers { picker.panel.orderOut(nil); picker.panel.close() } }
        var spoken: [String] = []
        let calls = NSLock()
        var lookups: [(RemoteSessionAutomation.Operation, [String: Any])] = []
        func ran() -> [(RemoteSessionAutomation.Operation, [String: Any])] { calls.lock(); defer { calls.unlock() }; return lookups }
        func makePicker() -> PickerApplication {
            let picker = PickerApplication()
            picker.setupPanel()
            picker.panel.isReleasedWhenClosed = false
            picker.panelIsKey = { true }
            picker.announce = { spoken.append($0) }
            picker.frontmostApplication = { nil }
            picker.runLookup = { operation, request, _ in
                calls.lock(); lookups.append((operation, request)); calls.unlock()
                return ["identified": true]
            }
            pickers.append(picker)
            return picker
        }
        func pump(_ what: String, until done: () -> Bool) throws {
            let until = Date(timeIntervalSinceNow: 3)
            while !done() && Date() < until { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005)) }
            try check(done(), "Timed out waiting for \(what)")
        }
        func sent(_ picker: PickerApplication, _ type: String) -> [[String: Any]] {
            picker.backend.requests.filter { $0.type == type }.map(\.fields)
        }
        let remoteID = "remote:server:window:work"
        let rows: [[String: Any]] = [
            ["id": "session:a", "kind": "session", "title": "A", "current": true],
            ["id": "session:b", "kind": "session", "title": "B"],
            ["id": remoteID, "kind": "window", "title": "Remote tab", "host": "devbox", "host_id": "host:devbox",
             "session_id": "session:remote", "window_id": "window:work"],
        ]
        func grant(_ token: String) -> [String: Any] { ["token": token, "pid": getpid(), "birth": "macos:1:2"] }
        func results(_ picker: PickerApplication, id: Int? = nil, extra: [String: Any] = [:]) {
            picker.receive(["id": id ?? picker.pending, "type": "results", "query": "", "rows": rows,
                            "preferred_id": "session:b", "remote_pending": true].merging(extra) { $1 })
        }

        // Every open advertises native lookups; the opening's grant runs at once.
        let picker = makePicker()
        picker.open(context: ["client_id": "client:one", "session_id": "session:a"])
        try check(sent(picker, "open").last?["native_lookup"] as? Bool == true, "open did not advertise native lookups")
        results(picker, extra: ["native_lookup": grant("t1")])
        try pump("the background lookup's answer") { !sent(picker, "native_lookup_done").isEmpty }
        let first = sent(picker, "native_lookup_done")
        try check(first.count == 1 && first[0]["token"] as? String == "t1"
                  && (first[0]["result"] as? [String: Any])?["identified"] as? Bool == true,
                  "The grant was not answered once with its own token: \(first)")
        try check(ran().count == 1 && ran()[0].0 == .prepareRemoteClient && ran()[0].1["token"] as? String == "t1",
                  "The grant did not run the background lookup")
        // Its reply chains the next grant; the reply itself goes nowhere else.
        func answer(_ extra: [String: Any] = [:]) throws {
            guard let id = picker.nativeLookupReply else { throw TestFailure(description: "No native_lookup_done is pending") }
            picker.receive(["id": id, "type": "native_lookup_done", "client_state": "ready", "lookup_ms": 12.5]
                .merging(extra) { $1 })
        }
        let displayed = picker.displayedRequest
        try answer(["native_lookup": grant("t2")])
        try pump("the chained grant") { sent(picker, "native_lookup_done").count == 2 }
        try check(sent(picker, "native_lookup_done")[1]["token"] as? String == "t2" && picker.displayedRequest == displayed,
                  "A chained grant was not answered, or its reply was shown as results")
        // A remote poll carries one too.
        try answer()
        if picker.remotePollRequest == nil {
            guard let work = picker.remotePollWork else { throw TestFailure(description: "No remote poll was scheduled") }
            work.perform()
        }
        guard let poll = picker.remotePollRequest else { throw TestFailure(description: "The remote poll was not sent") }
        picker.receive(["id": poll, "type": "remote_update", "pending": true, "changed": false,
                        "native_lookup": grant("t3")])
        try pump("the poll's grant") { sent(picker, "native_lookup_done").contains { $0["token"] as? String == "t3" } }
        try answer()
        // A query reply, or a reply nobody asked for, never runs one.
        let before = ran().count
        picker.content.search.stringValue = "re"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        results(picker, extra: ["native_lookup": grant("t4")])
        picker.receive(["id": 9999, "type": "remote_update", "pending": false, "changed": false,
                        "native_lookup": grant("t5")])
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        try check(ran().count == before, "A grant on a query or unrequested reply ran a lookup")
        // A second grant while one runs is ignored: the helper grants one at a time.
        let slow = DispatchSemaphore(value: 0)
        picker.runLookup = { operation, request, _ in
            calls.lock(); lookups.append((operation, request)); calls.unlock()
            slow.wait()
            return ["error": "Background Automation unavailable"]
        }
        func started(_ token: String) -> Bool { ran().contains { $0.1["token"] as? String == token } }
        picker.open(context: ["client_id": "client:one", "session_id": "session:a"])
        results(picker, extra: ["native_lookup": grant("t6")])
        // The lookup records itself on its own queue: wait for it, then name the one that must not run.
        try pump("the t6 lookup to start") { started("t6") }
        picker.open(context: ["client_id": "client:one", "session_id": "session:a"])
        results(picker, extra: ["native_lookup": grant("t7")])
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        try check(!started("t7"), "A second grant ran while one was out")
        slow.signal()
        try pump("the slow lookup's answer") { sent(picker, "native_lookup_done").contains { $0["token"] as? String == "t6" } }
        try check(!started("t7") && !sent(picker, "native_lookup_done").contains { $0["token"] as? String == "t7" },
                  "An ignored grant was run or answered")
        // A wrongly run t7 would wait here forever.
        slow.signal()

        // Enter on a remote tab: the helper asks this picker for the lookup, which
        // runs off the main thread, then the helper commits. A first consent shows
        // the hidden panel before the prompting event.
        let enter = makePicker()
        enter.panel.orderOut(nil)
        enter.open(context: ["client_id": "client:one", "session_id": "session:a"])
        results(enter)
        try orderInOffscreen(enter.panel, opaque: true)
        enter.originApplication = NSRunningApplication.current
        enter.automationReady = (pid: getpid(), birth: RemoteSessionAutomation.processBirth(getpid()) ?? "")
        guard let index = enter.items.firstIndex(where: { $0.id == remoteID }) else {
            throw TestFailure(description: "Missing remote row")
        }
        enter.content.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        var alphaAtSend: CGFloat = -1
        var order: [String] = []
        enter.runLookup = { operation, request, beforePrompt in
            RemoteSessionAutomation.performLookup(operation, pid: request["pid"] as? pid_t ?? 0,
                birth: request["birth"] as? String ?? "", timeout: 1, isOrigin: { _, _ in true },
                permission: { _, _, _, ask in ask ? noErr : OSStatus(errAEEventWouldRequireUserConsent) },
                beforePrompt: { order.append("prompt"); beforePrompt() },
                send: { _, _, _ in
                    order.append("send")
                    DispatchQueue.main.sync { alphaAtSend = enter.panel.alphaValue }
                    return nil
                })
        }
        enter.accept()
        guard let activation = enter.activation else { throw TestFailure(description: "Missing activation") }
        try check(enter.panel.alphaValue == 0 && enter.panel.holdsKeys, "A remote Enter with Automation granted did not hide")
        let request: [String: Any] = ["id": activation, "type": "identify_remote", "token": "enter-token",
                                      "pid": getpid(), "birth": "macos:1:2", "timeout_ms": 1000]
        enter.receive(request)
        enter.receive(request)
        try check(enter.panel.alphaValue == 0 && enter.activation == activation,
                  "identify_remote ended the hidden switch before its lookup")
        try pump("the completed lookup") { !sent(enter, "complete_remote_identify").isEmpty }
        let completions = sent(enter, "complete_remote_identify")
        try check(completions.count == 1 && completions[0]["activation_id"] as? Int == activation
                  && completions[0]["token"] as? String == "enter-token"
                  && (completions[0]["result"] as? [String: Any])?["identified"] as? Bool == true,
                  "The lookup was not completed once, with its activation and token: \(completions)")
        try check(order == ["prompt", "send"] && alphaAtSend == 1,
                  "The consent prompt could appear behind the invisible panel: \(order), alpha \(alphaAtSend)")
        try check(enter.content.status.stringValue == "Allow Automation for Rex to switch remote tabs…"
                  && spoken.last == "Allow Automation for Rex to switch remote tabs…" && !enter.switchHidden,
                  "The consent state was not shown and announced")
        // The completion is now the activation; its reply ends the switch.
        let completion = enter.backend.requests.lastIndex { $0.type == "complete_remote_identify" }.map { $0 + 1 }
        guard let completion, enter.activation == completion else {
            throw TestFailure(description: "The completion did not take over the activation")
        }
        enter.receive(["id": completion, "type": "activated", "client_source": "inline"])
        try check(enter.activation == nil && enter.switchTarget == nil, "The completed switch did not end")

        // A superseded Enter: its lookup finishes after that switch ended and the
        // user chose another row. Nothing completes it, and the newer Enter stays.
        let held = DispatchSemaphore(value: 0)
        enter.runLookup = { operation, request, _ in
            calls.lock(); lookups.append((operation, request)); calls.unlock()
            held.wait()
            return ["identified": true]
        }
        enter.open(context: ["client_id": "client:one", "session_id": "session:a"])
        results(enter)
        try orderInOffscreen(enter.panel, opaque: true)
        guard let again = enter.items.firstIndex(where: { $0.id == remoteID }),
              let local = enter.items.firstIndex(where: { $0.id == "session:b" }) else {
            throw TestFailure(description: "Missing rows on reopening")
        }
        enter.content.table.selectRowIndexes(IndexSet(integer: again), byExtendingSelection: false)
        enter.accept()
        guard let superseded = enter.activation else { throw TestFailure(description: "Missing activation") }
        enter.receive(["id": superseded, "type": "identify_remote", "token": "late-token", "pid": getpid(),
                       "birth": "macos:1:2", "timeout_ms": 1000])
        try pump("the superseded lookup to start") { started("late-token") }
        let completed = sent(enter, "complete_remote_identify").count
        enter.showError("The search helper stopped.")
        try check(enter.activation == nil, "The ended switch kept its activation")
        enter.content.table.selectRowIndexes(IndexSet(integer: local), byExtendingSelection: false)
        enter.accept()
        guard let newer = enter.activation, newer != superseded else {
            throw TestFailure(description: "The local Enter did not start")
        }
        held.signal()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        try check(sent(enter, "complete_remote_identify").count == completed && enter.activation == newer
                  && enter.nativeIdentifyRequest == nil,
                  "A superseded Enter's lookup completed, or replaced the newer Enter")
        print("Native lookup checks passed: grants run once off the main thread, chained and one at a time; Enter-time lookups complete once, after showing a consent, and never for a superseded Enter")
    }

    private static func remoteFocusPreparation() throws {
        // The helper fills this Mac's client id per host at open and poll. The
        // picker sends nothing for it: not on highlight, typing, scope or dismissal.
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.orderOut(nil); picker.panel.close() }
        let screens = ScreenGuard()
        screens.watch(picker.panel, "focus preparation")
        _ = picker.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        try check(picker.context.isEmpty && picker.backend.requests.last?.type == "open",
                  "Finder reopen must ask the helper to resolve the Mac client")
        // Exercise window visibility and real table selection without taking keyboard focus.
        // Ordered in only far off every screen: open() moves the panel onto one
        // and an error reply makes it opaque, so it is ordered out before each open().
        func present() throws { try orderInOffscreen(picker.panel, opaque: false) }
        try present()
        let table = picker.content.table
        let rows: [[String: Any]] = [
            ["id": "local", "kind": "window"],
            ["id": "remote-session", "kind": "session", "host": "build"],
            ["id": "remote-tab", "kind": "window", "host": "build", "session_id": "session:one"],
            ["id": "remote-pane", "kind": "pane", "host": "build", "session_id": "session:one"],
            ["id": "remote-combined", "kind": "window", "host": "build", "session_id": "session:one", "combined": true],
            ["id": "stale", "kind": "window", "host": "build", "stale": true],
            ["id": "other-tab", "kind": "window", "host": "build", "session_id": "session:two"],
        ] + (0..<40).map { ["id": "local-\($0)", "kind": "window"] }
        picker.receive(["id": picker.pending, "type": "results", "rows": rows])
        picker.content.layoutSubtreeIfNeeded()
        func select(_ index: Int) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        func focusRequests() -> [String] {
            picker.backend.requests.map(\.type).filter { $0 == "prepare_remote_focus" || $0 == "cancel_remote_focus" }
        }
        // Rest on remote and local rows past the former 80 ms dwell.
        for index in [2, 3, 4, 0, 6, 2] {
            select(index)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        }
        try check(focusRequests().isEmpty, "Highlighting a row sent a client-id preparation")
        // Type while a row of the same host stays on top, then change scope.
        picker.content.search.stringValue = "tab"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        picker.receive(["id": picker.pending, "type": "results", "query": "tab", "rows": rows, "preferred_id": "remote-tab"])
        select(2)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        picker.changeScope(2)
        picker.receive(["id": picker.pending, "type": "results", "query": "tab", "scope": "window", "rows": rows,
                        "preferred_id": "remote-tab"])
        select(6)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
        picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
        try check(focusRequests().isEmpty, "Typing, scope or dismissal sent a client-id request")

        // A Finder reopen that fails must not accept a late result of the previous opening.
        let oldRequest = picker.pending
        picker.panel.orderOut(nil)
        _ = picker.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        try present()
        picker.receive(["id": picker.pending, "type": "error", "message": "Ambiguous Mac client"])
        picker.receive(["id": oldRequest, "type": "results", "rows": rows, "preferred_id": "remote-tab"])
        picker.accept()
        try check(picker.activation == nil && picker.selectedItem == nil,
                  "A failed Finder reopen accepted a previous opening's target")

        // Enter on a remote pane sends only the activation.
        picker.panel.orderOut(nil)
        picker.open(context: ["client_id": "client:one", "session_id": "session:home"])
        try present()
        picker.receive(["id": picker.pending, "type": "results", "rows": rows])
        select(3)
        picker.accept()
        try check(focusRequests().isEmpty && picker.backend.requests.last?.type == "activate"
                  && picker.backend.requests.last?.fields["target_id"] as? String == "remote-pane",
                  "Enter on a remote pane sent more than its activation")
        picker.receive(["id": picker.activation ?? -1, "type": "activated"])

        // A notice about an earlier switch shows in this opening's status line,
        // survives a background update, and gives way to typing.
        let notice = "Build tab on build: The session opened, but Rex could not focus the selection"
        picker.panel.orderOut(nil)
        picker.open(context: ["client_id": "client:one", "session_id": "session:home"])
        try present()
        picker.receive(["id": picker.pending, "type": "results", "rows": rows, "notice": notice])
        let status = picker.content.status
        try check(status.stringValue == notice && status.toolTip == notice && status.textColor === Palette.accent,
                  "The opening did not show its notice")
        picker.receive(["id": picker.pending, "type": "results", "rows": rows])
        try check(status.stringValue == notice, "A later result replaced the opening's notice")
        picker.content.search.stringValue = "x"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        picker.receive(["id": picker.pending, "type": "results", "query": "x", "rows": rows])
        try check(status.stringValue != notice && status.toolTip == nil && status.textColor !== Palette.accent,
                  "Typing kept the earlier notice")
        picker.panel.orderOut(nil)
        picker.open(context: ["client_id": "client:one", "session_id": "session:home"])
        try present()
        picker.receive(["id": picker.pending, "type": "results", "rows": rows])
        try check(status.stringValue != notice, "An opening without a notice repeated the last one")
        picker.panel.orderOut(nil)
        try screens.verify()
    }

    private static func remoteSessions() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.panel.close() }
        let local = ["client_id": "client:one", "session_id": "session:a"]
        let remote = ["client_id": "client:one", "origin_session_id": "session:a", "origin_server": "DEVBOX"]
        let a = ["id": "session:a", "kind": "session", "title": "A"]
        let b = ["id": "session:b", "kind": "session", "title": "B"]
        let remoteID = "remote:server:session:a"
        let hostSession = ["id": remoteID, "kind": "session", "title": "Remote A", "host": "devbox",
                           "host_id": "host:devbox", "session_id": "session:a"]
        let tabID = "remote:server:window:work"
        let paneID = "remote:server:block:one"
        let combinedID = "remote:server:window:solo"
        let hostTab: [String: Any] = ["id": tabID, "kind": "window", "title": "Remote tab", "host": "devbox",
                                      "session_id": "session:a", "window_id": "window:work", "parent_id": remoteID]
        let hostPane: [String: Any] = ["id": paneID, "kind": "pane", "title": "Remote pane", "host": "devbox",
                                       "session_id": "session:a", "window_id": "window:work", "block_id": "block:one", "parent_id": tabID]
        let combined: [String: Any] = ["id": combinedID, "kind": "window", "title": "Remote single pane", "host": "devbox",
                                       "session_id": "session:a", "window_id": "window:solo", "block_id": "block:solo",
                                       "parent_id": remoteID, "combined": true]
        func results(_ rows: [[String: Any]], id: Int? = nil, text: String = "", scope: String = "all", more: Bool = true,
                     previous: String? = nil, previousPending: Bool = false) {
            var reply: [String: Any] = ["id": id ?? picker.pending, "type": "results", "query": text, "scope": scope,
                                        "remote_pending": more, "preferred_id": previous ?? "session:b",
                                        "previous_session_pending": previousPending, "rows": rows]
            reply["previous_session_id"] = previous
            picker.receive(reply)
        }
        func poll() throws -> Int {
            if let id = picker.remotePollRequest { return id }
            guard let work = picker.remotePollWork else { throw TestFailure(description: "Remote poll was not scheduled") }
            work.perform()
            guard let id = picker.remotePollRequest else { throw TestFailure(description: "Scheduled work did not request a remote update") }
            return id
        }
        func deliverPoll(_ id: Int, more: Bool, changed: Bool) {
            picker.receive(["id": id, "type": "remote_update", "pending": more, "changed": changed])
        }
        func changedRemoteRequest(more: Bool) throws -> Int {
            deliverPoll(try poll(), more: more, changed: true)
            guard let id = picker.remoteResultsRequest else { throw TestFailure(description: "Changed host did not refresh results") }
            return id
        }

        func selectedID() -> String? {
            let row = picker.content.table.selectedRow
            return picker.items.indices.contains(row) ? picker.items[row].id : nil
        }

        func expectPendingPolls(_ delays: [TimeInterval]) throws {
            for delay in delays {
                try check(picker.remotePollDelay == delay && picker.remotePollWork != nil,
                          "Expected pending remote poll after \(delay)s, got \(picker.remotePollDelay)s")
                deliverPoll(try poll(), more: true, changed: false)
            }
        }
        picker.open(context: local)
        results([a, b])
        try expectPendingPolls([0.05, 0.05, 0.05, 0.05, 0.05, 0.05, 0.1, 0.2, 0.2])

        picker.open(context: [:])
        results([a, b])
        try expectPendingPolls([0.05])
        results([a, b, hostSession], id: try changedRemoteRequest(more: true))
        try expectPendingPolls([0.05, 0.1, 0.2])

        picker.open(context: local)
        results([a, b, hostSession])
        try expectPendingPolls([0.05, 0.1, 0.2])
        picker.open(context: local)
        results([a, b])
        try expectPendingPolls([0.05, 0.1, 0.2])

        picker.open(context: local)
        try check(picker.openingFrameHadRows, "Expected cached local opening rows")
        results([a, b], previousPending: true)
        try expectPendingPolls([0.05, 0.05, 0.05, 0.05, 0.05, 0.05, 0.1, 0.2])
        results([a, b], id: try changedRemoteRequest(more: true), previousPending: true)
        try expectPendingPolls([0.05, 0.1, 0.2])
        picker.open(context: local)
        results([a, b, hostSession], previous: remoteID)
        try expectPendingPolls([0.05, 0.1, 0.2])
        picker.open(context: local)
        picker.move(1)
        results([a, b], previousPending: true)
        try expectPendingPolls([0.05, 0.1, 0.2])

        // The remote and local origins intentionally share the same raw session ID.
        // Supply each history reply independently of the controller's cached guess.
        let localRows = [a, b] + (0..<40).map { ["id": "session:extra-\($0)", "kind": "session", "title": "Extra \($0)"] }
        for enterAt in ["never", "cached", "provisional"] {
            picker.open(context: remote)
            results(localRows + [hostSession], more: false, previous: "session:b")
            picker.open(context: local)
            try check(selectedID() == remoteID, "Returning to local lost the previous host in the cached frame")
            if enterAt == "cached" { picker.accept() }
            results(localRows, previousPending: true)
            try check(selectedID() == "session:b" && picker.activation == nil && !picker.loading,
                      "Unresolved remote history blocked local results or activated a provisional row")
            if enterAt == "provisional" { picker.accept() }
            if enterAt != "never" {
                try check(picker.remotePollRequest != nil && picker.remotePollWork == nil,
                          "A queued Return waited for the background timer before checking for its host")
                let requests = picker.backend.requests.count
                picker.accept()
                try check(picker.backend.requests.count == requests, "Repeated Return sent a duplicate host poll")
            }
            results(localRows, id: try changedRemoteRequest(more: true), previousPending: true)
            try check(picker.activation == nil, "An unrelated host consumed the queued Return")
            picker.content.table.scrollRowToVisible(0)
            results(localRows + [hostSession], id: try changedRemoteRequest(more: false), more: false, previous: remoteID)
            picker.content.layoutSubtreeIfNeeded()
            let row = picker.content.table.selectedRow
            try check(selectedID() == remoteID && picker.content.table.visibleRect.intersects(picker.content.table.rect(ofRow: row)),
                      "The confirmed remote previous session was absent from the visible selection")
            try check((picker.activation != nil) == (enterAt != "never")
                      && (enterAt == "never" || picker.backend.requests.last?.fields["target_id"] as? String == remoteID),
                      "Queued Return did not switch exactly once to the confirmed host")
            picker.activation = nil
        }

        picker.open(context: local)
        picker.accept()
        results(localRows, previousPending: true)
        picker.move(1)
        let manual = selectedID()
        results(localRows + [hostSession], id: try changedRemoteRequest(more: false), more: false, previous: remoteID)
        try check(manual != nil && manual != remoteID && selectedID() == manual && picker.activation == nil,
                  "Remote history arriving after navigation stole the user's row or activated the earlier Return")

        for clickHighlighted in [true, false] {
            picker.open(context: local)
            results(localRows, previousPending: true)
            if clickHighlighted { picker.content.table.onRowPress?(picker.content.table.selectedRow) }
            else { picker.move(1) }
            let chosen = selectedID()
            picker.accept()
            try check(chosen != nil && picker.backend.requests.last?.type == "activate"
                      && picker.backend.requests.last?.fields["target_id"] as? String == chosen,
                      "Deliberately choosing a local row waited on remote history")
            picker.activation = nil
        }

        picker.open(context: local)
        picker.accept()
        results(localRows, previousPending: true)
        deliverPoll(try poll(), more: false, changed: false)
        try check(picker.activation == nil && picker.remoteResultsRequest == nil,
                  "An unavailable previous session activated a fallback or started a redundant query")
        picker.accept()
        try check(picker.backend.requests.last?.fields["target_id"] as? String == "session:b",
                  "A missing previous session kept the visible local row from activating")
        picker.activation = nil

        var canonicalOrigin = remote
        canonicalOrigin["origin_server"] = "HOST:DEVBOX"
        let otherHost = ["id": "remote:other:session:a", "kind": "session", "title": "Other A", "host": "other",
                         "host_id": "host:other", "session_id": "session:a"]
        picker.open(context: canonicalOrigin)
        results([otherHost, a, b, hostSession], more: false, previous: "session:b")
        picker.open(context: local)
        try check(selectedID() == remoteID, "Identical remote IDs hid the exact canonical host in the warm frame")
        picker.open(context: canonicalOrigin)
        try check(picker.items.filter(\.current).map(\.id) == [remoteID],
                  "An exact host ID lost to another host with the same session ID")
        var unknownOrigin = canonicalOrigin
        unknownOrigin["origin_server"] = "unknown-private-key"
        picker.open(context: unknownOrigin)
        try check(picker.items.allSatisfy { !$0.current }, "An ambiguous private key marked an unrelated remote host")
        var otherSessionOnDevbox = hostSession
        otherSessionOnDevbox["session_id"] = "session:another"
        otherSessionOnDevbox["id"] = "remote:devbox:session:another"
        results([otherHost, otherSessionOnDevbox], more: false)
        picker.open(context: canonicalOrigin)
        try check(picker.items.allSatisfy { !$0.current }, "A closed session on a known host matched an unrelated host")
        results(localRows, more: false)

        picker.open(context: local)
        results([a, b])
        let openingRequest = picker.pending
        let delayedPoll = try poll()
        try check(!picker.loading && picker.displayedRequest == openingRequest,
                  "Remote poll blocked the local opening result")
        picker.accept()
        try check(picker.backend.requests.last?.type == "activate"
                  && picker.backend.requests.last?.fields["target_id"] as? String == "session:b",
                  "Waiting for a remote host prevented immediate local switching")
        deliverPoll(delayedPoll, more: true, changed: true)
        try check(picker.remoteResultsRequest == nil && picker.items.map(\.id) == ["session:a", "session:b"],
                  "Remote discovery interrupted a local switch")
        picker.activation = nil // This offscreen test never gives focus to live Rex.

        picker.open(context: local)
        results([a, b])
        let normalRequest = picker.pending
        let readyPoll = try poll()
        deliverPoll(readyPoll, more: true, changed: true)
        guard let refreshID = picker.remoteResultsRequest else {
            throw TestFailure(description: "An available host did not request updated results")
        }
        try check(picker.pending == normalRequest && picker.displayedRequest == normalRequest && !picker.loading,
                  "A remote re-query invalidated actionability of current local rows")
        let oldViewport = picker.content.scroll.contentView.bounds.origin
        results([hostSession, b, a], id: refreshID)
        try check(picker.items.map(\.id) == ["session:a", "session:b", remoteID]
                  && picker.content.table.selectedRow == 1
                  && picker.content.scroll.contentView.bounds.origin == oldViewport,
                  "A newly available host moved the existing results, selection, or viewport")
        try check(picker.remotePollWork != nil && picker.openingItems.last?.host == "devbox",
                  "A remote row was not cached while other hosts were still pending")

        let finalPoll = try poll()
        deliverPoll(finalPoll, more: false, changed: true)
        guard let staleRefreshID = picker.remoteResultsRequest else {
            throw TestFailure(description: "Last host result was dropped")
        }
        picker.content.search.stringValue = "remote"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        results([a], id: staleRefreshID, more: false)
        try check(picker.items.contains { $0.id == remoteID }, "A late background result replaced an actively edited search")
        results([hostSession], text: "remote", more: false)
        picker.accept()
        try check(picker.backend.requests.last?.fields["target_id"] as? String == remoteID,
                  "A remote result did not switch using its host-scoped ID")
        // Without a known Automation grant a remote Enter keeps the visible
        // state (M-795), so a first consent prompt never sits behind an
        // invisible panel that drops keys; Rex may still cover the picker.
        try check(picker.panel.alphaValue == 1 && !picker.panel.holdsKeys && !picker.panel.ignoresMouseEvents
                  && picker.panel.level == .normal && picker.switchTarget?.id == remoteID,
                  "A remote Enter without a known Automation grant hid the picker, or let it cover Rex")
        guard let handshake = picker.activation else { throw TestFailure(description: "Missing activation request") }
        try check(picker.backend.requests.last?.fields["native_reveal"] as? Bool == true,
                  "Session Enter did not advertise the resident reveal")
        let staleGrant: [String: Any] = ["id": handshake, "type": "reveal_remote",
            "pid": ProcessInfo.processInfo.processIdentifier, "birth": "replaced",
            "host": "devbox", "host_id": "host:devbox", "session_id": "session:b"]
        picker.receive(staleGrant)
        picker.receive(staleGrant)
        let until = Date(timeIntervalSinceNow: 2)
        while picker.activation == handshake && Date() < until {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        let completions = picker.backend.requests.filter { $0.type == "complete_remote_reveal" }
        try check(completions.count == 1 && completions[0].fields["activation_id"] as? Int == handshake
                  && (completions[0].fields["result"] as? [String: Any])?["error"] != nil,
                  "Replaced process or duplicate grant caused an incorrect native completion")
        picker.showError("Synthetic switch failure")
        try check(picker.panel.level == .floating && picker.content.status.stringValue == "Synthetic switch failure"
                  && picker.switchTarget == nil && picker.switchMarkerWork == nil,
                  "A failed switch did not restore the picker and report the error")

        picker.open(context: remote)
        try check(picker.openingFrameHadRows && picker.items.filter(\.current).map(\.id) == [remoteID],
                  "Cached opening from a remote origin marked the same-ID local session as current")
        var aliasedOrigin = remote
        aliasedOrigin["origin_server"] = "app-server-key"
        picker.open(context: aliasedOrigin)
        try check(picker.items.filter(\.current).map(\.id) == [remoteID],
                  "A unique remote session did not resolve the app's private server key")
        let localTab = ["id": "window:work", "kind": "window", "title": "Local tab", "parent_id": "session:a"]
        let localPane = ["id": "block:one", "kind": "pane", "title": "Local pane", "parent_id": "window:work"]
        let fullTree = [a, localTab, localPane, b, hostSession, hostTab, hostPane, combined]
        results(fullTree)
        var focusedOrigin = aliasedOrigin
        focusedOrigin["origin_block_id"] = "block:one"
        picker.open(context: focusedOrigin)
        try check(picker.items.filter(\.current).map(\.id) == [remoteID, tabID, paneID],
                  "A cached remote pane marked a same-ID local pane or lost its parent tab")
        focusedOrigin["origin_block_id"] = "block:solo"
        focusedOrigin["origin_window_id"] = "window:solo"
        picker.open(context: focusedOrigin)
        try check(picker.items.filter(\.current).map(\.id) == [remoteID, combinedID],
                  "A cached remote singleton did not mark its combined tab")
        results(fullTree)
        let hiddenPoll = try poll()
        picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
        let beforeHiddenReply = picker.backend.requests.count
        deliverPoll(hiddenPoll, more: true, changed: true)
        try check(picker.backend.requests.count == beforeHiddenReply && picker.remotePollWork == nil,
                  "A dismissed picker kept polling or re-querying remote hosts")

        for (index, scope, target) in [(2, "window", hostTab), (3, "pane", hostPane)] {
            picker.open(context: local)
            results([a, b])
            picker.changeScope(index)
            results([], scope: scope)
            try check(picker.content.emptyDetail.stringValue == picker.remoteEmptyHint,
                      "The \(scope) scope omitted its remote loading hint")
            deliverPoll(try poll(), more: false, changed: true)
            guard let refreshID = picker.remoteResultsRequest else {
                throw TestFailure(description: "The \(scope) scope stopped refreshing before remote rows arrived")
            }
            try check(picker.backend.requests.last?.fields["scope"] as? String == scope,
                      "A remote refresh changed the user's active scope")
            results([target], id: refreshID, scope: scope, more: false)
            picker.accept()
            try check(picker.backend.requests.last?.type == "activate"
                      && picker.backend.requests.last?.fields["target_id"] as? String == target["id"] as? String,
                      "The \(scope) scope did not activate the precise remote row")
            picker.activation = nil
        }

        // The final host can finish with an unchanged catalog. There is no
        // reason to re-query, but neither kind of miss should keep its hint.
        for offerCreate in [false, true] {
            picker.open(context: local)
            results([a, b])
            picker.content.search.stringValue = "missing"
            picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
            let rows = offerCreate ? [["id": "create:missing", "kind": "create", "title": "Create missing"]] : []
            results(rows, text: "missing")
            let hint = offerCreate ? picker.content.status : picker.content.emptyDetail
            try check(hint.stringValue.localizedCaseInsensitiveContains("checking remote hosts"),
                      "A miss did not indicate that hosts were still being checked")
            let lastPoll = try poll()
            let beforeFinalReply = picker.backend.requests.count
            deliverPoll(lastPoll, more: false, changed: false)
            try check(hint.stringValue == (offerCreate ? picker.createHint : picker.noMatchingHint)
                      && picker.backend.requests.count == beforeFinalReply && picker.remotePollWork == nil,
                      "An unchanged final catalog left a remote-loading hint or triggered another request")
        }
        print("Remote opening checks passed: independent local action, incremental rows, tab and pane scopes, origin cache, dismissal, unchanged completion")
    }

    private static func lazyProjectSearch() throws {
        let picker = PickerApplication()
        picker.setupPanel()
        picker.panel.isReleasedWhenClosed = false
        defer { picker.cancelProjectSearch(); picker.panel.close() }
        let origin = ["client_id": "client:lazy", "session_id": "session:current"]
        func deliver(needed: Bool = false, searching: Bool = false, rows: [[String: Any]] = [], id: Int? = nil) {
            picker.receive([
                "id": id ?? picker.pending, "type": "results", "query": picker.content.search.stringValue,
                "scope": picker.scope, "search_field": picker.searchField, "action_filter": "",
                "projects_needed": needed, "projects_loading": searching,
                "rows": rows, "matched": rows.count, "total": rows.count, "shown_matches": rows.count,
                "preferred_id": rows.first?["id"] ?? NSNull()
            ])
        }
        func beginMiss(_ query: String = "older-project") {
            picker.open(context: origin)
            deliver()
            picker.content.search.stringValue = query
            picker.query()
            deliver(needed: true)
        }
        func loads() -> Int { picker.backend.requests.filter { $0.type == "load_projects" }.count }

        picker.open(context: origin)
        deliver(needed: true)
        try check(picker.projectSearchWork == nil && loads() == 0,
                  "Blank opening started optional project work")
        picker.content.search.stringValue = "live"
        picker.query()
        deliver(needed: true, rows: [["id": "session:live", "kind": "session", "title": "Live"]])
        try check(picker.projectSearchWork == nil && loads() == 0,
                  "A cached hit started optional project work")

        beginMiss()
        try check(picker.projectSearchWork != nil && loads() == 0 && !picker.loading && picker.content.search.isEnabled,
                  "Missing project blocked typing or loaded before the idle callback")
        let missingRequest = picker.pending
        picker.projectSearchWork!.perform()
        try check(loads() == 1 && picker.backend.requests.last?.type == "load_projects"
                  && picker.backend.requests.last?.fields["query"] as? String == "older-project"
                  && picker.backend.requests.last?.fields["scope"] as? String == "all",
                  "Idle callback did not request the current project search")
        let loadRequest = picker.pending
        deliver(needed: true, id: missingRequest)
        try check(picker.pending == loadRequest && picker.projectSearchWork == nil,
                  "A stale miss rescheduled loading over the current request")
        deliver(searching: true)
        try check(picker.projectSearchWork != nil && !picker.loading,
                  "Pending inventory did not schedule a nonblocking follow-up")
        let stalePoll = picker.projectSearchWork!
        stalePoll.perform()
        try check(picker.backend.requests.last?.type == "query" && loads() == 1,
                  "Pending inventory spawned another load instead of checking its result")
        let directoryID = "directory:older-project"
        deliver(rows: [["id": directoryID, "kind": "directory", "title": "Older project", "path": "/fixture/older-project"]])
        try check(picker.items.first?.id == directoryID && picker.content.table.selectedRow == 0
                  && picker.projectSearchWork == nil,
                  "Stopped typing never received the lazily loaded project")
        let completeCount = picker.backend.requests.count
        stalePoll.perform()
        try check(picker.backend.requests.count == completeCount, "Completed project work kept polling")
        picker.accept()
        try check(picker.backend.requests.last?.type == "activate"
                  && picker.backend.requests.last?.fields["target_id"] as? String == directoryID,
                  "Loaded project was not selectable with Enter")
        picker.activation = nil // Never deliver an activation that focuses live Rex.

        beginMiss("before-edit")
        let editedWork = picker.projectSearchWork!
        let beforeEditLoads = loads()
        picker.content.search.stringValue = "after-edit"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.content.search))
        editedWork.perform()
        try check(loads() == beforeEditLoads && picker.projectSearchWork == nil,
                  "Typing did not cancel the scheduled project request")

        beginMiss()
        let scopedWork = picker.projectSearchWork!
        picker.changeScope(1)
        let scopedCount = picker.backend.requests.count
        scopedWork.perform()
        deliver(needed: true)
        try check(picker.backend.requests.count == scopedCount && picker.projectSearchWork == nil,
                  "Changing scope allowed a delayed All search to run")

        beginMiss()
        let fieldWork = picker.projectSearchWork!
        picker.content.fieldIndex = 3
        picker.changeSearchField()
        let fieldCount = picker.backend.requests.count
        fieldWork.perform()
        deliver(needed: true)
        try check(picker.backend.requests.count == fieldCount && picker.projectSearchWork == nil,
                  "Changing search field allowed a delayed project search to run")

        beginMiss()
        let actionWork = picker.projectSearchWork!
        let oldQuery = picker.pending
        picker.sendAction("new-window")
        let ownedAction = picker.actionRequest
        let actionCount = picker.backend.requests.count
        actionWork.perform()
        deliver(needed: true, id: oldQuery)
        try check(picker.backend.requests.count == actionCount && picker.projectSearchWork == nil
                  && picker.actionRequest == ownedAction,
                  "Delayed project work replaced an action-owned request")
        picker.actionRequest = nil
        picker.setActionBusy(false)

        beginMiss()
        let dialogWork = picker.projectSearchWork!
        picker.presentingDialog = true
        let dialogCount = picker.backend.requests.count
        dialogWork.perform()
        try check(picker.backend.requests.count == dialogCount,
                  "A project timer dispatched while a dialog was active")
        picker.presentingDialog = false

        // A sheet can open after the lazy request was already dispatched.
        // Its pending reply must defer the next check until the sheet closes,
        // otherwise stopped typing would leave the eventual result unseen.
        beginMiss()
        picker.projectSearchWork!.perform()
        picker.presentingDialog = true
        deliver(searching: true)
        try check(picker.projectSearchWork == nil && picker.queryDeferred,
                  "An in-flight project reply was lost while a dialog was active")
        let resumeCount = picker.backend.requests.count
        picker.endDialog()
        try check(picker.backend.requests.count == resumeCount + 1
                  && picker.backend.requests.last?.type == "query" && !picker.queryDeferred,
                  "Closing the dialog did not resume the deferred project check")
        deliver(rows: [["id": directoryID, "kind": "directory", "title": "Older project", "path": "/fixture/older-project"]])
        try check(picker.items.first?.id == directoryID && picker.projectSearchWork == nil,
                  "Deferred project check did not display the completed inventory result")

        beginMiss()
        let hiddenWork = picker.projectSearchWork!
        picker.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: picker.panel))
        let hiddenCount = picker.backend.requests.count
        hiddenWork.perform()
        deliver(needed: true)
        try check(picker.backend.requests.count == hiddenCount && picker.projectSearchWork == nil,
                  "Hidden picker dispatched or rescheduled optional project work")

        beginMiss()
        let errorWork = picker.projectSearchWork!
        picker.showError("Synthetic project failure")
        let errorCount = picker.backend.requests.count
        errorWork.perform()
        try check(picker.backend.requests.count == errorCount && picker.projectSearchWork == nil,
                  "A failed connection retained its delayed project request")
        beginMiss()
        let reopenWork = picker.projectSearchWork!
        picker.open(context: origin)
        let reopenCount = picker.backend.requests.count
        reopenWork.perform()
        try check(picker.backend.requests.count == reopenCount && picker.projectSearchWork == nil,
                  "Reopening retained another invocation's delayed project request")
        try check(!picker.content.directoryUp.isEnabled && !picker.content.directoryDeep.chosen,
                  "Recent projects must start with parent navigation and deep search off")
        picker.receive(["id": picker.pending, "type": "results", "rows": [],
                        "directories_base": "/work/fixtures", "directories_deep": true])
        try check(picker.content.directoryUp.isEnabled && picker.content.directoryDeep.chosen,
                  "Browsing a directory must update its parent and depth controls")
        picker.open(context: origin)
        try check(!picker.content.directoryUp.isEnabled && !picker.content.directoryDeep.chosen,
                  "Reopening must clear the previous directory controls")

        picker.open(context: origin, dashboard: true)
        deliver()
        try check(picker.ensureDashboard().choose(key: "s"), "Dashboard should offer Switch")
        picker.content.search.stringValue = "older-project"
        picker.query()
        deliver(needed: true)
        let beforeSwitch = loads()
        picker.projectSearchWork?.perform()
        try check(loads() == beforeSwitch + 1, "Dashboard Switch skipped saved projects on a miss")
        deliver(rows: [["id": directoryID, "kind": "directory", "title": "Older project", "path": "/fixture/older-project"]])
        try check(picker.selectedItem?.id == directoryID,
                  "Dashboard Switch failed to select the matching saved project")
    }
}
