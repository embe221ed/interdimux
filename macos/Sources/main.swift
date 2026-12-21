import AppKit

final class PickerApplication: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
    private let backend = PickerBackend()
    // Terminal capture is intentionally isolated from the query helper: even
    // a slow Rex preview cannot put keystrokes behind it on the JSON pipe.
    private let previewBackend = PickerBackend()
    private var previewGate = PickerPreviewGate()
    private var previewWork: DispatchWorkItem?
    private var previewOpening: Int?
    private var previewPreparation: (id: Int, request: PickerPreviewRequest)?
    private var previewRequest: (id: Int, request: PickerPreviewRequest)?
    private var previewReady = false
    private var previewFailed = false
    private let content = PickerView(frame: NSRect(origin: .zero, size: PickerGeometry.searchSize))
    private var dashboard: DashboardView?
    // Health and Jobs also work if workspace discovery is slow or unavailable.
    // Keep diagnostic work off the query pipe. Schedule requires the exact
    // target from the live picker, so it uses the original helper.
    private let toolsBackend = PickerBackend()
    private var toolView: DashboardToolsView?
    private var toolLostFocus = false
    private var toolRequest: Int?
    private var toolRoute: DashboardRoute?
    private var directRoute = false
    private var filterChoice: PickerView.FilterChoice?
    private var dashboardVisible = false
    private var dashboardOrigin = false
    private var dashboardSummary = DashboardSummary()
    private var targetRoute: DashboardRoute?
    private var deferredDashboardAction: DashboardRoute?
    private var dashboardRequest: Int?
    private var panel: PickerPanel!
    private var items: [PickerItem] = []
    private var tree: [PickerTreePosition] = []
    private var openingItems: [PickerItem] = []
    private var openingTree: [PickerTreePosition] = []
    private var openingPreferredID: String?
    private var openingTotal = 0
    private var openingClientID: String?
    private var openingSessionID: String?
    private var openingServer: String?
    private var openingRefresh = false
    private var openingRequest: Int?
    private var openingSelectionID: String?
    private var acceptOpeningWhenReady = false
    // A rapid Return belongs to one exact search, never to the stale rows
    // behind it. Carry it across at most one opening -> query handoff.
    private struct PendingReturn {
        var request: Int
        let search: PickerSearchIdentity
        let deadline: UInt64
    }
    private var pendingReturn: PendingReturn?
    private var lastQuery: Int?
    private var selectionLocation = ""
    private enum PendingPrevious { case select, activate }
    private var pendingRemotePrevious: PendingPrevious? {
        didSet {
            if pendingRemotePrevious == .activate {
                content.status.stringValue = "Waiting for previous session…"
            } else if oldValue == .activate && content.status.stringValue == "Waiting for previous session…" {
                content.status.stringValue = selectionLocation
            }
        }
    }
    // The protocol caps each result at 100. Keep cells for those bounded row
    // slots across count changes, including no-match -> results transitions.
    private var cells: [Int: PickerCell] = [:]
    private var context: [String: String] = [:]
    private var scope = "all"
    private var directoriesLoaded = false
    private var directoryBase: String?
    private var directoryDeep = false
    private var searchField: String { PickerView.fields[content.fieldIndex].1 }
    private var pending = 0
    private var displayedRequest = -1
    private var displayedSearch: PickerSearchIdentity?
    private var activation: Int?
    private var nativeRevealRequest: Int?
    // M-796: the activation that may answer `identify_remote`, the background
    // grant this picker is running (one at a time, per helper connection), and
    // that grant's `native_lookup_done` request.
    private var nativeIdentifyRequest: Int?
    private var nativeLookup: (token: String, connection: Int)?
    private var nativeLookupReply: Int?
    // The client lookup's Apple Event; the offscreen harness replaces it.
    var runLookup: (RemoteSessionAutomation.Operation, [String: Any], @escaping () -> Void) -> [String: Any]
        = RemoteSessionAutomation.lookup
    private var actionRequest: Int?
    private var presentingDialog = false
    private var queryDeferred = false
    private var projectSearchWork: DispatchWorkItem?
    private var projectSearchGeneration: UInt64 = 0
    private var projectSearchVisible = false
    private var remotePending = false
    private var localOnly = false
    private var nativeCatalogOrigin: Int?
    private var nativeCatalogToken: UInt64?
    private var nativeCatalogReply: Int?
    private var readNativeCatalog = RemoteSessionAutomation.readCatalogInBackground
    private static let firstRemotePollDelay: TimeInterval = 0.05
    private var remotePollDelay = PickerApplication.firstRemotePollDelay
    private var extraOpeningRemotePolls = 0
    private var remotePollWork: DispatchWorkItem?
    private var remotePollRequest: Int?
    private var remoteResultsNeeded = false
    private var remoteResultsRequest: Int?
    // What happened after an earlier Enter's reply, shown by the opening that carries it.
    private var openingNotice: String?
    // M-795: Enter on a session, tab or pane hides the panel at once, keeps it
    // key so type-ahead is dropped, and ends it at the reply.
    static let switchKinds: Set<String> = ["session", "window", "pane"]
    private var switchTarget: PickerItem?          // from Enter on a switch row until its reply
    private var switchHidden = false               // that switch hid the panel at Enter
    private var switchRequest: Int?                // its `activate` request
    private var switchMarkerWork: DispatchWorkItem?
    var switchMarkerDelay: TimeInterval = 1.5
    // A target whose last switch Rex did not confirm: Enter on it waits for a user action.
    private var replayBlockedID: String?
    // An error that came after the user left the panel, shown by the next open().
    private var pendingNotice: String?
    // Selection changes while a reply is applied are not the user's.
    private var applyingResults = false
    // The origin Rex app once this picker may automate it without a prompt.
    private var automationReady: (pid: pid_t, birth: String)?
    private var automationCheckPID: pid_t?
    lazy var panelIsKey: () -> Bool = { [weak self] in self?.panel?.isKeyWindow == true }
    // Effects outside this process. The offscreen harness replaces all three
    // defaults, so no test activates an app, checks a permission or speaks.
    var activateOrigin: (NSRunningApplication?) -> Void = PickerApplication.activateRex
    var announce: (String) -> Void = PickerApplication.postAnnouncement
    var automationGranted: (pid_t, String) -> Bool = RemoteSessionAutomation.permissionReady
    // The origin open() reads, and which origins are Rex apps; tests inject both.
    var frontmostApplication: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
    var isRexApplication: (NSRunningApplication) -> Bool = PickerApplication.isRex
    private let remoteEmptyHint = "Checking remote hosts…"
    private let noMatchingHint = "Try a shorter search or choose All fields."
    private let createHint = "Keep typing to search"
    private let remoteCreateHint = "Checking remote hosts…"
    private var menuChoice: String?
    private var swapSource: PickerItem?
    private var loading = false
    private var hasOpened = false
    // M-809: a picker started at Rex's config load warms up hidden. Its one
    // `open` request (no remote discovery) fills the opening cache and builds
    // row views, so the first press shows cached rows.
    private var prewarmed = false
    private var prewarmRequest: Int?
    private var prewarmStart: (uptime: TimeInterval, wall: Date, processAgeMS: Double?)?
    // Cmd+Q hides; Quit in the Actions menu and SIGTERM (restart.sh) end the process.
    var terminateApp: () -> Void = { NSApp.terminate(nil) }
    private var terminationSignal: DispatchSourceSignal?
    // The launch's arguments; tests inject an automation run's.
    var launchArguments = CommandLine.arguments
    // open() unhides a hidden application before ordering the panel in; tests inject both.
    var isAppHidden: () -> Bool = { NSApp.isHidden }
    var unhideApp: () -> Void = { NSApp.unhideWithoutActivation() }
    private var originApplication: NSRunningApplication?
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var requestedAt = ProcessInfo.processInfo.systemUptime
    private var benchmarkSamples: [Double] = []
    private var benchmarkStages: [[String: Double]] = []
    private var benchmarkQueries: [String] = []
    private var benchmarkIndex = 0
    private var benchmarking = false
    private var benchmarkOutput: String?
    private var capturePath: String?
    private var openBenchmarkOutput: String?
    private var openBenchmarkSamples: [[String: Any]] = []
    private var openingFrameMS: Double?
    private var openingFrameHadRows = false
    private var currentTheme: RexTheme?
    private var themeTimer: Timer?
    private var appearanceObservation: NSKeyValueObservation?
    // Tests replace these closures; only a real launch reads the defaults domain.
    var settings = PickerSettings()
    /// The row count update (M-807); tests wrap it to see which path ran.
    var noteRowCountChange: (NSTableView, Bool) -> Void = PickerTableUpdate.noteRowCountChange(_:fade:)
    lazy var trace = PickerOpenTracer(enabled: { [weak self] in self?.settings.traceEnabled() == true })
    lazy var switchTrace = PickerSwitchTracer(enabled: { [weak self] in self?.settings.traceEnabled() == true }, shared: trace)
    // The direct entry the Rex action's `imux macos-poke` writes to (M-805).
    private var triggerListener: PickerTriggerListener?
    private var pressFilter = PickerPressFilter()
    /// Sleep-inclusive seconds for the press filter's 10 s window.
    var pressClock: () -> TimeInterval = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if PickerSettings.allowsTrace(CommandLine.arguments) {
            settings = .standard
            // Before any URL event: the first key-age read costs 30-80 ms.
            trace.keyAge.warmUp()
        }
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(openURL(_:withReplyEvent:)), forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installTerminationHandler()
        NSApp.setActivationPolicy(.accessory)
        setupPanel()
        setupMenu()
        backend.onMessage = { [weak self] message in self?.receive(message) }
        backend.onFailure = { [weak self] message, unsent in self?.helperFailed(message, unsentRequest: unsent) }
        previewBackend.onMessage = { [weak self] message in self?.receivePreview(message) }
        previewBackend.onFailure = { [weak self] message, _ in self?.previewFailure(message) }
        let arguments = launchArguments
        if let index = arguments.firstIndex(of: "--benchmark-output"), index + 1 < arguments.count {
            benchmarkOutput = arguments[index + 1]
            benchmarkQueries = Array(repeating: ["", "a", "ag", "agent", "src", "project", "zz-no-matches", "", "window", "pane", "λ", "東京"], count: 10).flatMap { $0 }
        }
        if let index = arguments.firstIndex(of: "--capture"), index + 1 < arguments.count { capturePath = arguments[index + 1] }
        if let index = arguments.firstIndex(of: "--benchmark-open-output"), index + 1 < arguments.count {
            openBenchmarkOutput = arguments[index + 1]
        }
        // Launch Services stays the cold-start path; once running, the Rex
        // action's sender reaches this bundle's socket directly.
        if !PickerLaunch.isAutomated(arguments) { startTriggerListener() }
        beginLaunch(arguments: arguments)
    }

    /// restart.sh stops a resident picker with SIGTERM, which then quits like
    /// the Quit item: applicationWillTerminate unlinks the socket and stops
    /// the helpers. The signal is ignored so only the source handles it.
    func installTerminationHandler() {
        guard terminationSignal == nil else { return }
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler { [weak self] in self?.terminateApp() }
        terminate.resume()
        terminationSignal = terminate
    }

    /// What a launch does once the panel exists. The config-load prewarm
    /// passes --prewarm, so it never shows the panel, even when its URL
    /// arrives after the launch timer would fire. Any other launch keeps the
    /// timer: Launch Services delivers URL events just after launch, so a
    /// press's URL opens once, while a Finder launch still opens on its own.
    func beginLaunch(arguments: [String],
                     schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
                         DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                     }) {
        if PickerLaunch.prewarms(arguments) {
            prewarm()
            return
        }
        schedule(0.15) { [weak self] in self?.launchTimerFired(dashboard: arguments.contains("--dashboard")) }
    }

    /// Listens on this bundle's socket unless the directory fails its checks,
    /// the path is too long, or a live picker of the same bundle holds it.
    func startTriggerListener(home: String = PickerSocketLocation.home(), bundlePath: String = Bundle.main.bundlePath) {
        guard triggerListener == nil,
              let path = PickerSocketLocation.path(home: home, bundlePath: bundlePath, create: true) else { return }
        let listener = PickerTriggerListener(path: path) { [weak self] trigger, arrivedAt in
            self?.handle(trigger, arrivedAt: arrivedAt)
        }
        if listener.start() { triggerListener = listener }
    }

    /// A launch with no URL event (Finder, `open -a`) opens on its own.
    func launchTimerFired(dashboard: Bool) {
        guard !hasOpened, !prewarmed else { return }
        trace.trigger(transport: "launch_timer", surface: dashboard ? "dashboard" : "picker") {
            open(context: [:], dashboard: dashboard)
        }
    }

    func setupPanel() {
        panel = PickerPanel(contentRect: content.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Interdimux Picker"
        panel.contentView = content
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        panel.onCommand = { [weak self] key in self?.command(key) ?? false }
        panel.onShortcut = { [weak self] event in self?.shortcut(event) ?? false }
        content.search.delegate = self
        content.table.dataSource = self
        content.table.delegate = self
        content.table.target = self
        content.table.doubleAction = #selector(acceptClickedRow)
        content.onVisibleRowsChanged = { [weak self] in self?.updateRowShortcuts() }
        content.table.onAccept = { [weak self] in self?.accept() }
        content.table.onCancel = { [weak self] in self?.dismiss() }
        content.table.onNavigate = { [weak self] delta in self?.move(delta) }
        content.table.onRowPress = { [weak self] row in
            guard let self, self.items.indices.contains(row), !self.items[row].contextOnly else { return }
            self.recordSelection(row)
        }
        content.table.onBranch = { [weak self] towardChildren in self?.moveBranch(towardChildren) }
        content.table.onType = { [weak self] event in
            guard let self else { return }
            self.panel.makeFirstResponder(self.content.search)
            self.content.search.currentEditor()?.keyDown(with: event)
        }
        content.table.onRowMenu = { [weak self] row, event in
            guard let self else { return }
            self.showRowActions(row) { menu in
                NSMenu.popUpContextMenu(menu, with: event, for: self.content.table)
            }
        }
        content.filters.target = self
        content.filters.action = #selector(showFilters)
        content.clear.target = self
        content.clear.action = #selector(clearSearch)
        content.actions.target = self
        content.actions.action = #selector(showActions)
        content.dashboardButton.target = self
        content.dashboardButton.action = #selector(returnToDashboard)
        content.previewButton.target = self
        content.previewButton.action = #selector(togglePreview)
        content.directoryUp.target = self
        content.directoryUp.action = #selector(browseParent)
        content.directoryHome.target = self
        content.directoryHome.action = #selector(browseRecent)
        content.directoryDeep.target = self
        content.directoryDeep.action = #selector(searchDeeper)
        toolsBackend.onMessage = { [weak self] message in
            guard let self, let id = (message["id"] as? NSNumber)?.intValue, id == self.toolRequest else { return }
            self.toolRequest = nil
            if self.directRoute {
                self.trace.reply(id: id, message: message)
                self.trace.finish(message["type"] as? String == "action_done" ? .rows : .error, reply: id)
            }
            self.toolView?.receive(message)
            self.finishToolIfInactive()
        }
        toolsBackend.onFailure = { [weak self] message, _ in
            guard let self, self.toolRequest != nil else { return }
            self.toolRequest = nil
            if self.directRoute { self.trace.finish(.error) }
            self.toolView?.showError(message)
            self.finishToolIfInactive()
        }
        refreshTheme()
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshTheme() }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        setThemePolling(panel.occlusionState.contains(.visible))
    }

    private func setThemePolling(_ visible: Bool) {
        guard visible else {
            themeTimer?.invalidate()
            themeTimer = nil
            return
        }
        guard themeTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshTheme() }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        themeTimer = timer
    }

    private func refreshTheme() {
        let systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        applyTheme(RexThemeReader.read(systemIsDark: systemIsDark))
    }

    private func applyTheme(_ theme: RexTheme) {
        guard currentTheme != theme else { return }
        currentTheme = theme
        Palette.apply(background: theme.background, foreground: theme.foreground, accent: theme.accent)
        panel.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        panel.attachedSheet?.appearance = panel.appearance
        content.refreshTheme()
        dashboard?.refreshTheme()
        toolView?.refreshTheme()
        if let editor = content.search.currentEditor() as? NSTextView {
            editor.textColor = Palette.text
            editor.insertionPointColor = Palette.accent
            editor.needsDisplay = true
        }
    }

    func setupMenu() {
        let menu = NSMenu()
        let appMenu = NSMenu()
        // No key equivalent: Cmd+Q in the panel hides it (command("q")), so
        // only the Actions menu's Quit ends the resident picker.
        appMenu.addItem(withTitle: "Quit Interdimux Picker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        let root = NSMenuItem(); root.submenu = appMenu; menu.addItem(root)
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let editRoot = NSMenuItem(); editRoot.submenu = editMenu; menu.addItem(editRoot)
        NSApp.mainMenu = menu
    }

    @objc func openURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        let handlerAt = ProcessInfo.processInfo.systemUptime
        guard let value = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let trigger = PickerTrigger.parse(value, transport: .appleEvent) else { return }
        // A prewarm opens nothing, so it begins no open record.
        if trigger.host == .prewarm {
            if panel == nil { DispatchQueue.main.async { [weak self] in self?.prewarm() } } else { prewarm() }
            return
        }
        // Signposts start before a cold launch's hop, like the record's times.
        let arrival = trace.arrive(transport: trigger.transport.rawValue, origin: trigger.telemetry.origin, at: handlerAt)
        let start: () -> Void = { [weak self] in self?.handle(trigger, arrival: arrival) }
        if panel == nil { DispatchQueue.main.async(execute: start) } else { start() }
    }

    /// Every trigger that carries a caller, from either transport. A press
    /// seen before (a late socket ack, then the `open` fallback) is recorded
    /// as `duplicate` and does not open again.
    func handle(_ trigger: PickerTrigger, arrival: PickerOpenTracer.Arrival? = nil, arrivedAt: TimeInterval? = nil) {
        if trigger.host == .prewarm { prewarm(); return }
        let transport = trigger.transport.rawValue
        let initial = DashboardRoute(rawValue: trigger.host.rawValue)
        let surface = trigger.host == .dashboard || initial != nil ? "dashboard" : "picker"
        let arrival = arrival ?? trace.arrive(transport: transport, origin: trigger.telemetry.origin, at: arrivedAt)
        guard pressFilter.admit(press: trigger.telemetry.press, at: pressClock()) else {
            trace.duplicate(transport: transport, surface: surface, telemetry: trigger.telemetry, arrival: arrival)
            return
        }
        trace.trigger(transport: transport, surface: surface, telemetry: trigger.telemetry, arrival: arrival) {
            open(context: trigger.context, dashboard: surface == "dashboard", initial: initial)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { trace.trigger(transport: "reopen", surface: "picker") { open(context: [:]) } }
        return true
    }

    /// M-809: the config-load prewarm. Builds the dashboard and starts the
    /// helper with one local collection for the sole local Rex app, so the
    /// first press finds the process, views and cached rows ready. It never
    /// orders the panel in or activates. A no-op once anything has opened,
    /// so a prewarm sent to a running picker costs nothing. Also a no-op in a
    /// benchmark, capture or fixture run, which opens only from its launch
    /// timer: a prewarm URL routed to it would otherwise take its first open.
    func prewarm() {
        guard !hasOpened, !prewarmed, !PickerLaunch.isAutomated(launchArguments) else { return }
        prewarmed = true
        hasOpened = true
        trace.prewarmed = true
        // projectSearchVisible stays false: no remote polling, no project search.
        ensureDashboard().layoutSubtreeIfNeeded()
        content.layoutSubtreeIfNeeded()
        prewarmStart = (ProcessInfo.processInfo.systemUptime, Date(), trace.processAgeMS())
        do {
            try backend.start()
            // preview_only: no visit recorded, no remote catalog (no `rex hosts
            // list`, SSH or Automation at config load), no native catalog offer.
            prewarmRequest = backend.send("open", fields: ["context": [String: String](), "preview_only": true])
        } catch {
            finishPrewarm(nil)
        }
    }

    /// The prewarm's reply, or nil when there is none. An error is ignored:
    /// the process and views stay warm and the first press collects.
    private func finishPrewarm(_ message: [String: Any]?) {
        prewarmRequest = nil
        let collectMS = message == nil ? nil : prewarmStart.map { (ProcessInfo.processInfo.systemUptime - $0.uptime) * 1000 }
        guard let message, message["type"] as? String == "results" else {
            recordPrewarm(outcome: "error", rowCount: nil, collectMS: collectMS)
            return
        }
        let rows = (message["rows"] as? [[String: Any]] ?? []).compactMap(PickerItem.init)
        openingItems = rows
        openingTree = PickerTreeLayout.positions(for: rows)
        openingPreferredID = message["preferred_id"] as? String
        openingTotal = (message["matched"] as? NSNumber)?.intValue ?? rows.count
        // The client the helper chose. A press naming it (with a known origin)
        // reuses these rows; an older helper sends none, so nothing is reused.
        openingClientID = (message["client_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        openingSessionID = nil
        openingServer = nil
        if let summary = message["dashboard"] as? [String: Any] {
            dashboardSummary = DashboardSummary(counts: summary.compactMapValues { ($0 as? NSNumber)?.intValue })
            dashboard?.updateSummary(dashboardSummary)
        }
        // updateTable() and numberOfRows read items and tree: build the row
        // views now, offscreen, so the first open does not grow them from 0.
        items = openingItems
        tree = openingTree
        updateTable()
        content.layoutSubtreeIfNeeded()
        recordPrewarm(outcome: "rows", rowCount: rows.count, collectMS: collectMS)
    }

    /// A press during the prewarm collection never waits behind it on the
    /// serial helper: stopping the helper drops the reply (the connection
    /// counter), and open() starts a fresh one.
    private func abandonPrewarm() {
        backend.stop()
        prewarmRequest = nil
        recordPrewarm(outcome: "abandoned", rowCount: nil, collectMS: nil)
    }

    private func recordPrewarm(outcome: String, rowCount: Int?, collectMS: Double?) {
        guard let start = prewarmStart else { return }
        prewarmStart = nil
        trace.prewarmFinished(startedAt: start.wall, processAgeMS: start.processAgeMS, outcome: outcome,
                              rowCount: rowCount, collectMS: collectMS)
    }

    /// False when an activation, action, dashboard request or dialog refuses it.
    @discardableResult
    func open(context supplied: [String: String], dashboard showDashboard: Bool = false, initial: DashboardRoute? = nil) -> Bool {
        guard activation == nil, actionRequest == nil, dashboardRequest == nil, !presentingDialog else { return false }
        guard toolView?.isMutating != true else { return false }
        clearTool()
        directRoute = initial != nil
        if prewarmRequest != nil { abandonPrewarm() }
        abandonSwitch()
        restorePanelInput()
        replayBlockedID = nil
        cancelProjectSearch()
        stopRemoteUpdates()
        projectSearchVisible = true
        refreshTheme()
        startedAt = ProcessInfo.processInfo.systemUptime
        loading = true
        openingRefresh = false
        openingRequest = nil
        cancelOpeningSelection()
        openingFrameMS = nil
        // An error that arrived after the user left the last switch.
        openingNotice = pendingNotice
        pendingNotice = nil
        hasOpened = true
        queryDeferred = false
        dashboardVisible = showDashboard
        content.shortcutModifier = settings.optionRowShortcuts() ? .option : .control
        dashboardOrigin = false
        targetRoute = nil
        deferredDashboardAction = nil
        content.setDashboardRoute(nil)
        stopPreview()
        context = supplied
        // Launch Services can deliver a URL after activating this app. Never
        // replace the real origin with ourselves when reopening the picker.
        if let frontmost = frontmostApplication(),
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            originApplication = frontmost
        } else if !panel.isVisible {
            originApplication = nil
        }
        let standalone = initial == .health || initial == .jobs
        if !standalone { checkAutomation() }
        // Collect while AppKit prepares the opening frame, rather than
        // starting the request only after layout and presentation finish.
        var startupError: String?
        do {
            if standalone {
                loading = false
                pending = -1
                abandonNativeCatalog()
            } else {
                try backend.start()
                pending = backend.send("open", fields: ["context": context, "native_catalog": true, "native_lookup": true])
                trace.sent(request: pending, sentNS: backend.lastSentNS)
                nativeCatalogOrigin = pending
                openingRequest = pending
            }
        } catch { startupError = "Could not start the search helper: \(error.localizedDescription)" }
        scope = "all"
        directoriesLoaded = false
        if directoryBase != nil || directoryDeep { content.setDirectoryLocation(path: nil, deep: false) }
        directoryBase = nil
        directoryDeep = false
        content.fieldIndex = 0
        content.setDirectoryVisible(false)
        swapSource = nil
        content.search.stringValue = ""
        content.clear.isHidden = true
        content.scopeIndex = 0
        // The catalog order does not depend on the origin or MRU. Reuse its
        // rows and tree immediately; only the preferred selection changes.
        let originSessionID = supplied["origin_session_id"] ?? supplied["session_id"]
        let originServer = supplied["origin_server"]?.lowercased()
        let reuseOpening = supplied["client_id"].map { !$0.isEmpty && $0 == openingClientID } == true
            && originSessionID.map { !$0.isEmpty } == true
        let currentSessionRow = reuseOpening ? cachedSessionID(server: originServer, sessionID: originSessionID) : nil
        let focus = originServer == nil ? (tab: supplied["window_id"], pane: supplied["block_id"]) : cachedRemoteFocus(
            session: currentSessionRow, window: supplied["origin_window_id"], block: supplied["origin_block_id"])
        items = reuseOpening ? openingItems : []
        if !reuseOpening { content.hosts = [] }
        for index in items.indices {
            let focusedID: String?
            switch items[index].kind {
            case "session": focusedID = currentSessionRow
            case "window": focusedID = focus.tab
            case "pane": focusedID = focus.pane
            default: continue
            }
            let current = items[index].id == focusedID
            if items[index].current != current { items[index].current = current }
        }
        tree = reuseOpening ? openingTree : []
        openingFrameHadRows = !showDashboard && !items.isEmpty
        displayedRequest = -1
        displayedSearch = nil
        if !showDashboard {
            updateTable()
            let sameOrigin = originSessionID == openingSessionID && originServer == openingServer
            let preferred = sameOrigin ? openingPreferredID : cachedSessionID(server: openingServer, sessionID: openingSessionID)
            let selected = items.firstIndex { $0.id == preferred && $0.kind == "session" && !$0.current && !$0.contextOnly }
                ?? items.firstIndex { $0.id == openingPreferredID && $0.kind == "session" && !$0.current && !$0.contextOnly }
                ?? items.firstIndex { $0.kind == "session" && !$0.current && !$0.contextOnly }
                ?? items.firstIndex { !$0.contextOnly }
            if let selected {
                content.table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
                content.table.scrollRowToVisible(selected)
            } else {
                content.table.deselectAll(nil)
                content.scroll.contentView.scroll(to: .zero)
                content.scroll.reflectScrolledClipView(content.scroll.contentView)
            }
        }
        openingRefresh = !standalone
        updateSelectionHint()
        updateRowShortcuts()
        content.count.stringValue = items.isEmpty ? "" : "\(openingTotal) \(openingTotal == 1 ? "result" : "results")"
        content.empty.isHidden = !items.isEmpty
        content.emptyTitle.stringValue = "Opening workspace…"
        content.emptyDetail.stringValue = ""
        if content.previewVisible { content.showPreview(title: "Preview", detail: "", text: "Choose a terminal or project to inspect.") }
        content.status.stringValue = items.isEmpty ? "Connecting to Rex…" : "Refreshing…"
        content.status.textColor = Palette.secondary
        if let notice = openingNotice {
            content.status.stringValue = notice
            content.status.toolTip = notice
            content.status.textColor = Palette.accent
        }
        if showDashboard {
            let view = ensureDashboard()
            view.updateSummary(reuseOpening ? dashboardSummary : DashboardSummary())
            view.resetSelection()
            view.setLoading(true)
            view.setStatus("Refreshing your workspace…")
        }
        if let initial { chooseDashboard(initial.rawValue) }
        else { presentSurface() }
        // A hidden application can keep its windows hidden at the order-front.
        if isAppHidden() { unhideApp() }
        panel.makeKeyAndOrderFront(nil)
        if toolView == nil {
            if dashboardVisible { panel.makeFirstResponder(ensureDashboard()) }
            else { focusSearch() }
        }
        if openBenchmarkOutput != nil {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            openingFrameMS = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        }
        trace.opened(cachedRows: openingFrameHadRows) { [weak self] in self?.panel.isKeyWindow == true }
        if let startupError { showError(startupError) }
        return true
    }

    private func cachedSessionID(server: String?, sessionID: String?) -> String? {
        guard let sessionID else { return nil }
        guard let server else { return sessionID }
        var candidate: String?
        var matches = 0
        var knownHost = false
        for row in openingItems where row.kind == "session" && row.host != nil {
            let sameHost = row.host?.lowercased() == server || row.hostID?.lowercased() == server
            if row.sessionID == sessionID {
                if sameHost { return row.id }
                matches += 1
                candidate = row.id
            }
            knownHost = knownHost || sameHost
        }
        return matches == 1 && !knownHost ? candidate : nil
    }

    private func cachedRemoteFocus(session: String?, window: String?, block: String?) -> (tab: String?, pane: String?) {
        guard let session, window != nil || block != nil else { return (nil, nil) }
        let tabs = openingItems.filter { $0.kind == "window" && $0.parentID == session }
        let exactTab = window.flatMap { id in tabs.first { $0.windowID == id }?.id }
        guard let block else { return (exactTab, nil) }
        let tabIDs = Set(tabs.map(\.id))
        let pane = openingItems.first { row in
            row.kind == "pane" && row.blockID == block && row.parentID.map { tabIDs.contains($0) && (exactTab == nil || $0 == exactTab) } == true
        }
        let tab = exactTab ?? pane?.parentID ?? tabs.first { $0.combined && $0.blockID == block }?.id
        return (tab, pane?.id)
    }

    private func focusSearch() {
        panel.makeFirstResponder(content.search)
        if let editor = content.search.currentEditor() as? NSTextView {
            editor.insertionPointColor = Palette.accent
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
        }
    }

    private func ensureDashboard() -> DashboardView {
        if let dashboard { return dashboard }
        let view = DashboardView(frame: NSRect(origin: .zero, size: DashboardGeometry.size))
        view.onChoose = { [weak self] in self?.chooseDashboard($0) }
        view.onCancel = { [weak self] in self?.dismiss() }
        dashboard = view
        return view
    }

    private func presentSurface() {
        let view: NSView = toolView ?? (dashboardVisible ? ensureDashboard() : content)
        if panel.contentView !== view { panel.contentView = view }
        panel.title = toolRoute?.title ?? (dashboardVisible ? "Interdimux Dashboard" : "Interdimux Picker")
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let frame: NSRect
            if let toolRoute { frame = DashboardToolsView.panelFrame(in: visible, route: toolRoute) }
            else if dashboardVisible { frame = DashboardGeometry.panelFrame(in: visible) }
            else { frame = searchFrame(in: visible) }
            if panel.frame != frame { panel.setFrame(frame, display: false) }
        }
    }

    private func searchFrame(in visible: NSRect) -> NSRect {
        PickerGeometry.panelFrame(in: visible, rows: items.count, preview: content.previewVisible, directory: scope == "directory")
    }

    private func resizeSearch() {
        guard !dashboardVisible, panel.contentView === content, projectSearchVisible,
              let visible = panel.screen?.visibleFrame else { return }
        let size = searchFrame(in: visible).size
        guard size != panel.frame.size else { return }
        let x = min(max(panel.frame.midX - size.width / 2, visible.minX), visible.maxX - size.width)
        let y = min(max(panel.frame.maxY - size.height, visible.minY), visible.maxY - size.height)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: false)
        content.layoutSubtreeIfNeeded()
    }

    private func showTool(_ route: DashboardRoute, target: PickerItem? = nil) {
        guard toolView == nil else { return }
        cancelOpeningSelection()
        cancelProjectSearch()
        stopPreview()
        let label = target == nil ? nil : PickerView.location(in: items, row: content.table.selectedRow)
        let view = DashboardToolsView(frame: panel.frame, route: route, targetID: target?.id,
                                      targetLabel: label, paneID: target?.paneID)
        toolRoute = route
        toolView = view
        dashboardVisible = true
        view.onBack = { [weak self, weak view] in
            guard let self, let view, self.toolView === view, !view.isMutating else { return }
            let resumeTarget = route == .schedule && view.isDraft
            self.clearTool()
            if resumeTarget {
                self.dashboardVisible = false
                self.presentSurface()
                self.focusSearch()
                self.updatePreviewSelection(settled: true)
            } else if self.directRoute { self.dismiss(returnToDashboard: false) }
            else if self.targetRoute == .schedule { self.returnToDashboard() }
            else {
                self.presentSurface()
                self.panel.makeFirstResponder(self.ensureDashboard())
            }
        }
        view.onRequest = { [weak self, weak view] fields in
            guard let self, let view, self.toolView === view, self.toolRequest == nil,
                  self.dashboardRequest == nil else { return }
            if route == .schedule {
                guard self.backend.isRunning else {
                    view.receive(["type": "error", "message": "Return to search and refresh before scheduling."])
                    return
                }
                self.dashboardRequest = self.backend.send("dashboard_action", fields: fields)
            } else {
                do {
                    try self.toolsBackend.start()
                    var request = fields
                    if route == .health { request["context"] = self.context }
                    let id = self.toolsBackend.send("dashboard_action", fields: request)
                    self.toolRequest = id
                    if self.directRoute {
                        self.trace.sent(request: id, sentNS: self.toolsBackend.lastSentNS)
                    }
                } catch { view.showError(error.localizedDescription) }
            }
        }
        presentSurface()
        view.start()
    }

    private func clearTool() {
        guard toolView != nil else { return }
        toolLostFocus = false
        toolView = nil
        toolRoute = nil
        toolRequest = nil
        toolsBackend.stop()
    }

    // Let an in-flight write finish once. If the user went to another app,
    // leave the result in Jobs without pulling focus back to Rex.
    private func finishToolIfInactive() {
        guard toolLostFocus else { return }
        toolLostFocus = false
        if !panelIsKey() { dismiss(returnToDashboard: false, focusHandedOff: true) }
    }

    private func chooseDashboard(_ value: String) {
        guard dashboardVisible, toolView == nil, let route = DashboardRoute(rawValue: value),
              dashboardRequest == nil, deferredDashboardAction == nil,
              activation == nil, actionRequest == nil, !presentingDialog else { return }
        if route == .health || route == .jobs {
            showTool(route)
            return
        }
        if route == .nextAgent {
            if loading {
                deferredDashboardAction = route
                dashboard?.setStatus("\(route.title) · waiting for workspace…")
            } else { runDashboardAction(route) }
            return
        }
        dashboardVisible = false
        dashboardOrigin = true
        targetRoute = route
        displayedSearch = nil
        content.setDashboardRoute(route.title, showBack: !directRoute)
        presentSurface()
        updateTable()
        content.table.deselectAll(nil)
        content.status.stringValue = "Choose a target for \(route.title.lowercased())"
        changeScope(route.scope)
        focusSearch()
    }

    private func runDashboardAction(_ route: DashboardRoute) {
        guard !loading, dashboardRequest == nil else { return }
        cancelProjectSearch()
        deferredDashboardAction = nil
        dashboard?.setLoading(true)
        dashboard?.setStatus("Finding the next agent…")
        dashboardRequest = backend.send("dashboard_action", fields: ["operation": route.rawValue])
    }

    @objc func returnToDashboard() {
        guard dashboardOrigin, actionRequest == nil, activation == nil, dashboardRequest == nil, !presentingDialog else { return }
        stopPreview()
        swapSource = nil
        targetRoute = nil
        dashboardOrigin = false
        dashboardVisible = true
        displayedSearch = nil
        content.setDashboardRoute(nil)
        content.setDirectoryVisible(false)
        content.search.stringValue = ""
        content.clear.isHidden = true
        content.fieldIndex = 0
        scope = "all"
        content.scopeIndex = 0
        let view = ensureDashboard()
        view.updateSummary(dashboardSummary)
        view.setLoading(loading)
        presentSurface()
        panel.makeFirstResponder(view)
        query()
    }

    func receive(_ message: [String: Any]) {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        let id = (message["id"] as? NSNumber)?.intValue ?? -1
        let type = message["type"] as? String ?? ""
        trace.reply(id: id, message: message)
        defer { updateRemoteSessions() }
        // The prewarm's reply fills the cache only; it never touches the panel.
        if let request = prewarmRequest, id == request {
            finishPrewarm(message)
            return
        }
        if let prepared = previewPreparation, prepared.id == id {
            previewPreparation = nil
            if type == "preview_target", previewGate.isCurrent(prepared.request),
               message["target_id"] as? String == prepared.request.targetID,
               let target = message["target"] as? [String: Any] {
                let capture = previewBackend.send("capture_preview", fields: [
                    "target_id": prepared.request.targetID, "target": target, "lines": 80,
                ])
                previewRequest = (capture, prepared.request)
            } else {
                finishPreview(prepared.request, message: message)
            }
            return
        }
        // M-796: the helper grants one background client lookup at a time, on
        // an opening, a remote poll, or the reply to the previous grant.
        let lookupReply = nativeLookupReply == id
        if let grant = message["native_lookup"] as? [String: Any],
           lookupReply || type == "remote_update" && id == remotePollRequest
               || type == "results" && (id == openingRequest || loading && id == pending) {
            receiveNativeLookupGrant(grant)
        }
        if lookupReply {
            nativeLookupReply = nil
            return
        }
        // Only a response to a request we own may ask us to read the Rex app.
        let isCatalogOpening = type == "results" && id == nativeCatalogOrigin
            && (id == openingRequest || loading && id == pending)
        if (isCatalogOpening || type == "remote_update" && id == remotePollRequest),
           let offer = message["native_catalog"] as? [String: Any] {
            receiveNativeCatalogOffer(offer, source: id)
        }
        let catalogReply = nativeCatalogReply == id
        if catalogReply || remotePollRequest == id {
            if catalogReply {
                nativeCatalogReply = nil
                guard type == "native_catalog" else { return }
            } else {
                remotePollRequest = nil
            }
            let valid = catalogReply || type == "remote_update"
            remotePending = valid && message["pending"] as? Bool == true
            // A newer foreground request already runs against this catalog.
            if valid && message["changed"] as? Bool == true {
                extraOpeningRemotePolls = 0
                remotePollDelay = Self.firstRemotePollDelay
                if id > pending { remoteResultsNeeded = true }
            } else if remotePending && extraOpeningRemotePolls > 0 {
                extraOpeningRemotePolls -= 1
            } else {
                extraOpeningRemotePolls = 0
                remotePollDelay = min(0.2, remotePollDelay * 2)
            }
            if !remotePending {
                if message["changed"] as? Bool != true && !remoteResultsNeeded && remoteResultsRequest == nil {
                    pendingRemotePrevious = nil
                }
                if content.emptyDetail.stringValue == remoteEmptyHint { content.emptyDetail.stringValue = noMatchingHint }
                if content.status.stringValue == remoteCreateHint { content.status.stringValue = createHint }
            }
            return
        }
        let remoteReply = remoteResultsRequest == id
        if remoteReply {
            remoteResultsRequest = nil
            guard type == "results", id > pending else { return }
            guard canUpdateRemoteSessions else {
                remoteResultsNeeded = true
                return
            }
        }
        let route = PickerResponseRouting.route(id: id, actionRequest: actionRequest, activation: activation, pending: pending, dashboardRequest: dashboardRequest)
        if route == .dashboardAction {
            dashboardRequest = nil
            if let toolView {
                toolView.receive(message)
                finishToolIfInactive()
                return
            }
            dashboard?.setLoading(false)
            guard type == "action_done" else {
                showError(message["message"] as? String ?? "Could not open that tool.")
                return
            }
            if message["close_picker"] as? Bool == true { dismiss(returnToDashboard: false) }
            else { dashboard?.setStatus(message["message"] as? String ?? "No agents need attention.") }
            return
        }
        if route == .action {
            actionRequest = nil
            setActionBusy(false)
            guard type == "action_done" else {
                showError(message["message"] as? String ?? "The action failed. Refresh before retrying.")
                return
            }
            if message["operation"] as? String == "swap" { swapSource = nil }
            if message["close_picker"] as? Bool == true { dismiss(returnToDashboard: false); return }
            if message["operation"] as? String == "preview" {
                presentingDialog = true
                PickerDialogs.preview(on: panel, title: "Terminal preview", text: message["text"] as? String ?? "No terminal output") { [weak self] in self?.endDialog() }
            } else { refresh() }
            return
        }
        if route == .activation {
            if type == "reveal_remote" {
                guard nativeRevealRequest == id else { return }
                nativeRevealRequest = nil
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let result = RemoteSessionAutomation.reveal(message)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activation == id else { return }
                        self.activation = self.backend.send("complete_remote_reveal",
                            fields: ["activation_id": id, "result": result])
                    }
                }
                return
            }
            if type == "identify_remote" {
                // M-796: this Enter's client lookup runs here, then the helper commits.
                // The panel stays as accept() left it.
                guard nativeIdentifyRequest == id, let token = message["token"] as? String, !token.isEmpty else { return }
                nativeIdentifyRequest = nil
                let lookup = runLookup
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let result = lookup(.identifyRemoteClient, message) { [weak self] in
                        let show = { self?.showForConsent() }
                        if Thread.isMainThread { show() } else { DispatchQueue.main.sync(execute: show) }
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.activation == id else { return }
                        let next = self.backend.send("complete_remote_identify",
                                                     fields: ["activation_id": id, "token": token, "result": result])
                        self.activation = next
                        self.nativeIdentifyRequest = next
                        // The commit follows this request: unsent, nothing reached Rex.
                        if self.switchRequest != nil { self.switchRequest = next }
                    }
                }
                return
            }
            nativeRevealRequest = nil
            nativeIdentifyRequest = nil
            self.activation = nil
            let target = switchTarget
            let hidden = switchHidden
            // Read before endSwitch() clears the switch (M-569): a panel that
            // lost key during the switch hands focus to wherever the user went.
            let wasKey = panelIsKey()
            let handedOff = endSwitch()
            if type == "activated" {
                switchTrace.finish(outcome: "activated", reply: message, panelKey: wasKey, handedOff: handedOff)
                dismiss(returnToDashboard: false, focusHandedOff: handedOff)
                return
            }
            let text = message["message"] as? String ?? "Could not switch to that target."
            // An absent outcome (an older helper, or a check before dispatch) means none.
            let unknown = message["outcome"] as? String == "unknown"
            switchTrace.finish(outcome: unknown ? "unknown" : "none", panelKey: wasKey, handedOff: handedOff)
            if let target { failSwitch(target, message: text, unknown: unknown, panelKey: wasKey, hidden: hidden) }
            else { showError(text) }
            return
        }
        guard route == .query || remoteReply else { return }
        if type == "error" { showError(message["message"] as? String ?? "Unable to load Rex sessions."); return }
        guard type == "results" else { return }
        if let pending = message["remote_pending"] as? Bool { remotePending = pending }
        if !remoteReply { remoteResultsNeeded = false }
        let queuedReturn = !remoteReply && pendingReturn?.request == id ? pendingReturn : nil
        if !remoteReply { pendingReturn = nil }
        content.hosts = message["remote_hosts"] as? [String] ?? []
        let wasLoading = loading
        let wasOpening = openingRefresh
        let openingReply = openingRequest == id
        if openingReply {
            openingRequest = nil
            if let notice = message["notice"] as? String, !notice.isEmpty {
                openingNotice = openingNotice.map { $0 == notice ? notice : "\($0) · \(notice)" } ?? notice
            }
        }
        let openingSelection = openingSelectionID
        let acceptOpening = acceptOpeningWhenReady
        let deferredPrevious = pendingRemotePrevious
        pendingRemotePrevious = nil
        openingRefresh = false
        openingSelectionID = nil
        acceptOpeningWhenReady = false
        loading = false
        // A query typed during collection must run against the new snapshot.
        let resultQuery = message["query"] as? String ?? ""
        let resultScope = message["scope"] as? String ?? "all"
        let resultField = message["search_field"] as? String ?? "all"
        let resultAction = message["action_filter"] as? String ?? ""
        if let summary = message["dashboard"] as? [String: Any] {
            dashboardSummary = DashboardSummary(counts: summary.compactMapValues { ($0 as? NSNumber)?.intValue })
            dashboard?.updateSummary(dashboardSummary)
        }
        directoriesLoaded = message["directories_loaded"] as? Bool ?? directoriesLoaded
        let newBase = message["directories_base"] as? String
        let newDeep = message["directories_deep"] as? Bool ?? false
        if directoryBase != newBase || directoryDeep != newDeep {
            directoryBase = newBase
            directoryDeep = newDeep
            content.setDirectoryLocation(path: newBase, deep: newDeep)
        }
        if scope == "directory" && !directoriesLoaded { trace.finish(.directory, reply: id); loadDirectories(); return }
        if resultQuery != content.search.stringValue || resultScope != scope || resultField != searchField || resultAction != (targetRoute?.operation ?? "") {
            trace.finish(.typedBeforeRows, reply: id)
            query()
            if wasLoading, var queuedReturn, queuedReturn.search == activeSearch, pending != id, pending == lastQuery {
                queuedReturn.request = pending
                pendingReturn = queuedReturn
            }
            return
        }
        let previous = content.table.selectedRow >= 0 && content.table.selectedRow < items.count ? items[content.table.selectedRow].id : nil
        let preserveOpening = openingReply && openingFrameHadRows && !dashboardVisible
            && resultQuery.isEmpty && resultScope == "all" && resultField == "all" && resultAction.isEmpty
        let preserveOrder = preserveOpening || (remoteReply && resultQuery.isEmpty)
        let previousViewport = content.scroll.contentView.bounds.origin
        let fresh = (message["rows"] as? [[String: Any]] ?? []).compactMap(PickerItem.init)
        let updated = preserveOrder ? PickerTreeLayout.preservingOrder(of: items, in: fresh) : fresh
        let rowsChanged = updated != items
        applyingResults = true
        if rowsChanged {
            let structureChanged = updated.count != items.count || zip(updated, items).contains {
                $0.id != $1.id || $0.parentID != $1.parentID
            }
            items = updated
            if structureChanged { tree = PickerTreeLayout.positions(for: items) }
            if !dashboardVisible { resizeSearch(); updateTable() }
        }
        if !remoteReply { displayedRequest = id }
        let search = PickerSearchIdentity(query: resultQuery, scope: resultScope, field: resultField, actionFilter: resultAction,
            directoryBase: scope == "directory" ? directoryBase : nil, directoryDeep: scope == "directory" && directoryDeep)
        let previousSession = message["previous_session_id"] as? String
        let latePrevious = deferredPrevious != nil ? previousSession : nil
        if !dashboardVisible {
            if let selected = PickerSelection.index(in: items, previousID: latePrevious ?? openingSelection ?? previous, preferredID: message["preferred_id"] as? String,
                    previousSearch: wasOpening && openingSelection != nil ? search : displayedSearch, search: search) {
                if content.table.selectedRow != selected {
                    content.table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
                }
                let row = items[selected]
                let revealRemotePrevious = row.host != nil && row.id == previousSession && row.id != previous
                if !revealRemotePrevious && (preserveOpening || (remoteReply && row.id == previous)) {
                    restoreViewport(previousViewport)
                } else { content.table.scrollRowToVisible(selected) }
            } else { content.table.deselectAll(nil) }
        }
        applyingResults = false
        displayedSearch = search
        localOnly = message["local_only"] as? Bool == true
        updateSelectionHint()
        updateRowShortcuts()
        let matched = (message["matched"] as? NSNumber)?.intValue ?? items.count
        let total = (message["total"] as? NSNumber)?.intValue ?? items.count
        let shown = (message["shown_matches"] as? NSNumber)?.intValue ?? items.count
        let attention = (message["attention_count"] as? NSNumber)?.intValue ?? 0
        if scope == "all", resultQuery.isEmpty, searchField == "all", resultAction.isEmpty {
            openingItems = items
            openingTree = tree
            openingPreferredID = message["preferred_id"] as? String
            openingTotal = matched
            openingClientID = context["client_id"]
            openingSessionID = context["origin_session_id"] ?? context["session_id"]
            openingServer = context["origin_server"]?.lowercased()
        }
        content.waiting = attention
        let resultNoun: String
        switch scope {
        case "session": resultNoun = "session"
        case "window": resultNoun = "tab"
        case "pane": resultNoun = "pane"
        case "attention": resultNoun = "agent"
        case "directory": resultNoun = "project"
        default: resultNoun = "result"
        }
        var count = resultQuery.isEmpty ? "\(matched) \(resultNoun)\(matched == 1 ? "" : "s")" : "\(matched) of \(total)"
        if matched > shown { count = "\(shown) of \(matched) matches" }
        var status = selectionLocation
        if scope == "directory" {
            status = items.isEmpty ? "⌘O Open folder" : "↩ Open project     ⌘→ Browse folder"
        }
        let checkingRemote = remotePending && showsRemoteRows && resultAction.isEmpty && swapSource == nil
        if items.contains(where: { $0.kind == "create" }) {
            count = "New session"
            status = checkingRemote ? remoteCreateHint : createHint
        }
        if let source = swapSource {
            status = "Swap \(source.title) with…    Esc to cancel"
        } else if let operation = targetRoute?.operation {
            let escape = directRoute ? "Esc to dismiss" : "Esc to go back"
            status = operation == "schedule" ? "Select a local terminal, then press Return" : "\(operation.capitalized) selected item    \(escape)"
        }
        let notice = swapSource == nil && targetRoute == nil ? openingNotice : nil
        if let notice { status = notice }
        if content.count.stringValue != count { content.count.stringValue = count }
        if content.status.stringValue != status { content.status.stringValue = status }
        if content.status.toolTip != notice { content.status.toolTip = notice }
        let statusColor = swapSource == nil && notice == nil ? Palette.secondary : Palette.accent
        if content.status.textColor !== statusColor { content.status.textColor = statusColor }
        if dashboardVisible {
            dashboard?.setLoading(false)
        }
        content.empty.isHidden = !items.isEmpty
        if items.isEmpty {
            content.emptyTitle.stringValue = scope == "attention" && attention == 0 ? "You’re all caught up" : "No matching \(resultNoun)s"
            content.emptyDetail.stringValue = scope == "attention" ? "Agents waiting for approval or a reply appear here." : scope == "directory" ? "Try Deep search or open another folder with ⌘O." : checkingRemote ? remoteEmptyHint : noMatchingHint
        }
        trace.rowsApplied(reply: id, changed: rowsChanged)
        let preparedAt = ProcessInfo.processInfo.systemUptime
        // This measures through native layout/display submission, not physical
        // monitor presentation. Never report it as GPU or end-to-end latency.
        let measureDisplay = benchmarkOutput != nil || openBenchmarkOutput != nil || capturePath != nil
        if measureDisplay { panel.contentView?.layoutSubtreeIfNeeded() }
        let laidOutAt = ProcessInfo.processInfo.systemUptime
        if measureDisplay { panel.displayIfNeeded() }
        let displayedAt = ProcessInfo.processInfo.systemUptime
        updatePreviewSelection(settled: wasOpening && openingSelection == nil)
        if !dashboardVisible && projectSearchVisible {
            // Only an untouched opening follows a late host. Local results
            // stay actionable while discovery validates the previous session.
            let waitingForPrevious = (wasOpening && openingSelection == nil || deferredPrevious != nil)
                && message["previous_session_pending"] as? Bool == true
            // Check six times at 50 ms when the opening needs its first host or its previous session.
            if openingReply && remotePending && (waitingForPrevious || !openingFrameHadRows && !items.contains(where: { $0.host != nil })) {
                extraOpeningRemotePolls = 5
            } else { extraOpeningRemotePolls = 0 }
            if waitingForPrevious {
                pendingRemotePrevious = acceptOpening || deferredPrevious == .activate ? .activate : .select
                if acceptOpening { updateRemoteSessions(immediate: true) }
            } else if let queuedReturn, queuedReturn.search == search,
                      clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) < queuedReturn.deadline,
                      targetRoute == nil, swapSource == nil, !presentingDialog,
                      let item = selectedItem, item.id == message["preferred_id"] as? String,
                      Self.switchKinds.contains(item.kind), !item.stale {
                accept()
            } else if acceptOpening && (openingSelection == nil || selectedItem?.id == openingSelection)
                        || deferredPrevious == .activate && latePrevious != nil && selectedItem?.id == latePrevious {
                accept()
            }
        }
        scheduleProjectSearch(message, search: search, requestID: displayedRequest)
        if wasLoading {
            let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
            FileHandle.standardError.write(Data(String(format: "picker snapshot + native update: %.2f ms\n", elapsed).utf8))
        }
        if let output = openBenchmarkOutput, wasLoading {
            var sample: [String: Any] = ["ready_ms": (displayedAt - startedAt) * 1000,
                                       "surface": dashboardVisible ? "dashboard" : "picker",
                                       "cached_rows": openingReply && openingFrameHadRows]
            if let openingFrameMS { sample[dashboardVisible ? "dashboard_frame_ms" : "picker_frame_ms"] = openingFrameMS }
            if let timings = message["open_timing_ms"] { sample["helper_stages"] = timings }
            openBenchmarkSamples.append(sample)
            if openBenchmarkSamples.count == 12 {
                let report: [String: Any] = ["samples": openBenchmarkSamples,
                    "measurement": "native open handler through loading/ordered-results display submission; excludes hotkey/Launch Services and compositor/GPU presentation"]
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: URL(fileURLWithPath: output)) }
                NSApp.terminate(nil)
            } else {
                panel.orderOut(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self else { return }
                    self.open(context: self.context, dashboard: self.dashboardVisible)
                }
            }
            return
        }
        if let path = capturePath {
            capturePath = nil
            if let view = panel.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        if let action = deferredDashboardAction, dashboardVisible { runDashboardAction(action) }
        if benchmarkOutput != nil && !remoteReply {
            if benchmarking {
                benchmarkSamples.append((displayedAt - requestedAt) * 1000)
                benchmarkStages.append(["transport_and_match_ms": (receivedAt - requestedAt) * 1000,
                    "prepare_rows_ms": (preparedAt - receivedAt) * 1000,
                    "layout_ms": (laidOutAt - preparedAt) * 1000,
                    "display_ms": (displayedAt - laidOutAt) * 1000,
                    "helper_ms": (message["elapsed_ms"] as? NSNumber)?.doubleValue ?? 0])
            }
            benchmarking = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.nextBenchmarkQuery() }
        }
    }

    private var showsRemoteRows: Bool {
        !localOnly && (scope == "all" || scope == "session" || scope == "window" || scope == "pane")
    }

    private var canUpdateRemoteSessions: Bool {
        // Only poll while the ordinary result is actionable. The remote round
        // has its own request IDs and leaves local Enter/navigation available.
        projectSearchVisible && !dashboardVisible && !loading && backend.isRunning
            && activation == nil && actionRequest == nil && dashboardRequest == nil && !presentingDialog
            && swapSource == nil && targetRoute?.operation == nil
            && showsRemoteRows
            && pending == displayedRequest && displayedSearch == activeSearch
            && (content.search.currentEditor() as? NSTextView)?.hasMarkedText() != true
    }

    private func updateRemoteSessions(immediate: Bool = false) {
        guard remotePending || remoteResultsNeeded,
              remotePollRequest == nil, remoteResultsRequest == nil, canUpdateRemoteSessions else { return }
        if remoteResultsNeeded {
            remoteResultsNeeded = false
            remoteResultsRequest = backend.send("query", fields: searchParameters)
            return
        }
        guard remotePending else { return }
        if immediate {
            // Return is waiting for host discovery. Consume anything already
            // published now, without starting another network request.
            remotePollWork?.cancel()
            remotePollWork = nil
            remotePollDelay = Self.firstRemotePollDelay
            remotePollRequest = backend.send("remote_update")
            return
        }
        guard remotePollWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.remotePollWork = nil
            guard self.canUpdateRemoteSessions, self.remotePending else { return }
            self.remotePollRequest = self.backend.send("remote_update")
        }
        remotePollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remotePollDelay, execute: work)
    }

    private func restoreViewport(_ previous: NSPoint) {
        let clip = content.scroll.contentView
        var bounds = clip.bounds
        bounds.origin = previous
        let origin = clip.constrainBoundsRect(bounds).origin
        if clip.bounds.origin != origin {
            clip.scroll(to: origin)
            content.scroll.reflectScrolledClipView(clip)
        }
    }

    private func cancelOpeningSelection() {
        pendingReturn = nil
        acceptOpeningWhenReady = false
        openingSelectionID = nil
        pendingRemotePrevious = nil
    }

    private func receiveNativeCatalogOffer(_ offer: [String: Any], source: Int) {
        guard let origin = nativeCatalogOrigin, source >= origin, projectSearchVisible, backend.isRunning,
              let token = offer["token"] as? UInt64, token > (nativeCatalogToken ?? 0),
              let pid = offer["pid"] as? pid_t, pid > 0, let birth = offer["birth"] as? String, !birth.isEmpty
        else { return }
        let connection = backend.connection
        nativeCatalogToken = token
        readNativeCatalog(offer) { [weak self] hosts in
            guard let self, self.nativeCatalogOrigin == origin, self.nativeCatalogToken == token,
                  self.backend.connection == connection, self.backend.isRunning, self.projectSearchVisible else { return }
            self.nativeCatalogReply = self.backend.send("native_catalog", fields: ["token": token, "catalog": hosts])
        }
    }

    /// A background client lookup the helper granted (M-796). It sends one
    /// `perform` after a cached, non-prompting permission check, off the main
    /// thread, and answers with `native_lookup_done`.
    private func receiveNativeLookupGrant(_ grant: [String: Any]) {
        guard backend.isRunning, let token = grant["token"] as? String, !token.isEmpty,
              let pid = grant["pid"] as? pid_t, pid > 0, let birth = grant["birth"] as? String, !birth.isEmpty
        else { return }
        let connection = backend.connection
        if let running = nativeLookup, running.connection == connection { return }
        nativeLookup = (token, connection)
        let lookup = runLookup
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = lookup(.prepareRemoteClient, grant, {})
            DispatchQueue.main.async { [weak self] in
                guard let self, self.nativeLookup?.token == token else { return }
                self.nativeLookup = nil
                guard self.backend.connection == connection, self.backend.isRunning else { return }
                self.nativeLookupReply = self.backend.send("native_lookup_done", fields: ["token": token, "result": result])
            }
        }
    }

    /// The explicit lookup would bring up a first Automation consent (M-796):
    /// show a hidden switch's panel again first, so the prompt never sits
    /// behind an invisible panel that drops keys.
    private func showForConsent() {
        guard switchTarget != nil, activation != nil else { return }
        if switchHidden {
            restorePanelInput()
            panel.level = .normal
            switchHidden = false
        }
        let text = "Allow Automation for Rex to switch remote tabs…"
        content.status.stringValue = text
        content.status.textColor = Palette.secondary
        announce(text)
    }

    private func abandonNativeCatalog() {
        nativeCatalogOrigin = nil
        nativeCatalogToken = nil
        nativeCatalogReply = nil
    }

    private func stopRemoteUpdates() {
        abandonNativeCatalog()
        remotePollWork?.cancel()
        remotePollWork = nil
        remotePollRequest = nil
        remoteResultsRequest = nil
        remotePending = false
        remotePollDelay = Self.firstRemotePollDelay
        extraOpeningRemotePolls = 0
        remoteResultsNeeded = false
    }

    private func cancelProjectSearch() {
        projectSearchGeneration &+= 1
        projectSearchWork?.cancel()
        projectSearchWork = nil
    }

    private func scheduleProjectSearch(_ message: [String: Any], search: PickerSearchIdentity, requestID: Int) {
        cancelProjectSearch()
        let needed = message["projects_needed"] as? Bool == true
        let searching = message["projects_loading"] as? Bool == true
        guard needed || searching,
              projectSearchVisible, !dashboardVisible, !loading,
              activation == nil, actionRequest == nil, dashboardRequest == nil,
              swapSource == nil, targetRoute?.operation == nil,
              search.scope == "all", search.actionFilter.isEmpty,
              ["all", "name", "path"].contains(search.field),
              !search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (message["matched"] as? NSNumber)?.intValue == 0 else { return }
        // A menu or sheet can begin after the request was sent. Resume its
        // pending inventory check on close even though no timer was queued.
        if presentingDialog { queryDeferred = true; return }
        content.status.stringValue = "Searching saved projects…"
        content.emptyTitle.stringValue = "Searching saved projects"
        content.emptyDetail.stringValue = "Keep typing to narrow your search."
        let generation = projectSearchGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.projectSearchGeneration == generation,
                  self.projectSearchVisible, !self.dashboardVisible, !self.loading,
                  self.activation == nil, self.actionRequest == nil, self.dashboardRequest == nil,
                  !self.presentingDialog, self.swapSource == nil, self.targetRoute?.operation == nil,
                  self.pending == requestID, self.displayedRequest == requestID else { return }
            let current = PickerSearchIdentity(query: self.content.search.stringValue, scope: self.scope, field: self.searchField,
                actionFilter: self.targetRoute?.operation ?? "", directoryBase: self.scope == "directory" ? self.directoryBase : nil,
                directoryDeep: self.scope == "directory" && self.directoryDeep)
            guard current == search else { return }
            self.projectSearchWork = nil
            self.requestedAt = ProcessInfo.processInfo.systemUptime
            self.pending = self.backend.send(needed ? "load_projects" : "query", fields: [
                "query": search.query, "scope": search.scope, "search_field": search.field,
                "action_filter": search.actionFilter, "allow_create": true
            ])
        }
        projectSearchWork = work
        // Loading is optional and off the typing path. Poll only while the
        // bounded worker reports a pending result, including after typing stops.
        DispatchQueue.main.asyncAfter(deadline: .now() + (needed ? 0.1 : 0.05), execute: work)
    }

    func nextBenchmarkQuery() {
        guard let output = benchmarkOutput else { return }
        guard benchmarkIndex < benchmarkQueries.count else {
            let measured = Array(benchmarkSamples.dropFirst(12)).sorted()
            let report: [String: Any] = ["samples_ms": benchmarkSamples, "stages": benchmarkStages, "median_ms": measured[measured.count / 2], "p95_ms": measured[min(measured.count - 1, Int(Double(measured.count) * 0.95))], "measurement": "query dispatch through IPC, matching, native layout and display submission; excludes compositor/GPU/monitor presentation", "warmup_queries": 12]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: URL(fileURLWithPath: output)) }
            benchmarkOutput = nil
            NSApp.terminate(nil)
            return
        }
        content.search.stringValue = benchmarkQueries[benchmarkIndex]
        benchmarkIndex += 1
        query()
    }

    // Keep the current selection while the replacement rows are in flight.
    // The query may also have been cleared by a host filter or a swap.
    private func clearInactiveMatches() {
        let query = content.search.stringValue
        guard query.isEmpty || PickerHostFilter.split(query).text.allSatisfy(\.isWhitespace) else { return }
        var changed = false
        for index in items.indices {
            if items[index].clearMatches() { changed = true }
        }
        if changed && !dashboardVisible { updateTable() }
    }

    func query() {
        cancelProjectSearch()
        cancelOpeningSelection()
        clearInactiveMatches()
        // Reset at dispatch, not only at receipt: A → B → A while requests
        // are pending must still choose the best result for the edited query.
        if displayedSearch != activeSearch {
            displayedSearch = nil
        }
        guard !loading, activation == nil, actionRequest == nil, dashboardRequest == nil else { return }
        // Results can arrive while AppKit tracks a menu or sheet. Remember a
        // corrective query instead of leaving old rows permanently unselectable.
        if presentingDialog { queryDeferred = true; return }
        queryDeferred = false
        previewGate.noteInput(at: ProcessInfo.processInfo.systemUptime)
        previewGate.select(nil, at: ProcessInfo.processInfo.systemUptime)
        previewWork?.cancel()
        requestedAt = ProcessInfo.processInfo.systemUptime
        pending = backend.send("query", fields: searchParameters)
        lastQuery = pending
    }

    private var activeSearch: PickerSearchIdentity {
        PickerSearchIdentity(query: content.search.stringValue, scope: scope, field: searchField,
            actionFilter: targetRoute?.operation ?? "", directoryBase: scope == "directory" ? directoryBase : nil,
            directoryDeep: scope == "directory" && directoryDeep)
    }

    private var searchParameters: [String: Any] {
        ["query": content.search.stringValue, "scope": scope, "search_field": searchField,
         "action_filter": targetRoute?.operation ?? "", "allow_create": swapSource == nil && targetRoute?.operation == nil]
    }

    func controlTextDidChange(_ notification: Notification) { searchEdited() }

    private func searchEdited() {
        // The opening's notice gives way to the hints for what is typed.
        openingNotice = nil
        replayBlockedID = nil
        cancelProjectSearch()
        cancelOpeningSelection()
        displayedSearch = nil
        content.clear.isHidden = content.search.stringValue.isEmpty
        previewGate.noteInput(at: ProcessInfo.processInfo.systemUptime)
        previewGate.select(nil, at: ProcessInfo.processInfo.systemUptime)
        previewWork?.cancel()
        if (content.search.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        query()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.insertTab(_:)):
            guard control === content.search, !dashboardVisible, !presentingDialog, actionRequest == nil, activation == nil,
                  openingRefresh || (!loading && pending == displayedRequest),
                  content.table.selectedRow >= 0 else { return false }
            return panel.makeFirstResponder(content.table)
        case #selector(NSResponder.insertNewline(_:)): accept()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }

    func move(_ delta: Int, tabsOnly: Bool = false) {
        guard !items.isEmpty, !loading || openingRefresh, actionRequest == nil, activation == nil else { return }
        if tabsOnly {
            guard (openingRefresh && content.search.stringValue.isEmpty && scope == "all" && searchField == "all")
                || (!loading && displayedRequest == pending && displayedSearch == activeSearch) else { return }
        }
        guard let next = PickerNavigation.nextIndex(current: content.table.selectedRow,
                count: items.count, direction: delta, isSelectable: { index in
                    let row = self.items[index]
                    return !row.contextOnly && (!tabsOnly || row.kind == "window" && !row.stale)
                }) else { return }
        recordSelection(next)
        content.table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        content.table.scrollRowToVisible(next)
    }

    private func moveBranch(_ towardChildren: Bool) {
        guard !dashboardVisible, !presentingDialog, actionRequest == nil, activation == nil,
              openingRefresh || (!loading && pending == displayedRequest),
              let next = PickerTreeLayout.branchIndex(in: items, from: content.table.selectedRow,
                                                      towardChildren: towardChildren) else { return }
        content.table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        content.table.scrollRowToVisible(next)
    }

    private func selectHost(_ filter: PickerHostFilter) {
        guard scope != "directory", actionRequest == nil, activation == nil, !presentingDialog,
              (content.search.currentEditor() as? NSTextView)?.hasMarkedText() != true,
              let prefix = filter.prefix else { return }
        let selection = PickerHostFilter.split(content.search.stringValue)
        let text = prefix + selection.text
        focusSearch()
        guard content.search.stringValue != text else { return }
        content.search.stringValue = text
        content.search.currentEditor()?.selectedRange = NSRange(location: text.utf16.count, length: 0)
        searchEdited()
    }

    @objc func clearSearch() {
        guard actionRequest == nil, activation == nil, !presentingDialog else { return }
        content.search.stringValue = ""
        panel.makeFirstResponder(content.search)
        searchEdited()
    }

    func changeScope(_ index: Int) {
        guard actionRequest == nil, activation == nil, !presentingDialog else { return }
        cancelProjectSearch()
        cancelOpeningSelection()
        if targetRoute?.operation != nil && index == 5 {
            content.status.stringValue = directRoute ? "Choose a live target, or press Escape to dismiss." :
                "Choose a live target, or press Escape to return to the dashboard."
            return
        }
        guard swapSource == nil || index != 5 else {
            content.status.stringValue = "Choose a swap destination, or press Escape to cancel the swap."
            return
        }
        scope = ["all", "session", "window", "pane", "attention", "directory"][index]
        content.setDirectoryVisible(scope == "directory")
        content.scopeIndex = index
        resizeSearch()
        panel.makeFirstResponder(content.search)
        if scope == "directory" && !directoriesLoaded { loadDirectories() }
        else { query() }
    }

    @objc func changeSearchField() {
        cancelProjectSearch()
        panel.makeFirstResponder(content.search)
        query()
    }

    func loadDirectories(_ extra: [String: Any] = [:], clearQuery: Bool = false) {
        guard !loading, actionRequest == nil, activation == nil, !presentingDialog, swapSource == nil, targetRoute?.operation == nil else { return }
        cancelProjectSearch()
        stopPreview()
        if clearQuery || extra["reload"] as? Bool != true { displayedSearch = nil }
        if clearQuery {
            content.search.stringValue = ""
            content.clear.isHidden = true
            clearInactiveMatches()
        }
        scope = "directory"
        content.setDirectoryVisible(true)
        content.scopeIndex = 5
        resizeSearch()
        loading = true
        startedAt = ProcessInfo.processInfo.systemUptime
        content.status.stringValue = extra["deep"] as? Bool == true ? "Searching project directories…" : "Loading project directories…"
        var fields = extra
        fields["query"] = content.search.stringValue
        fields["search_field"] = searchField
        pending = backend.send("directories", fields: fields)
    }

    @objc func browseRecent() { loadDirectories(["reset": true], clearQuery: true) }
    private var canBrowseParent: Bool { directoryBase != nil && directoryBase != "/" }
    @objc func browseParent() { if canBrowseParent { loadDirectories(["parent": true], clearQuery: true) } }
    @objc func searchDeeper() { loadDirectories(["deep": true]) }

    func browseSelectedDirectory() {
        guard let selected = selectedItem, selected.kind == "directory" else { return }
        loadDirectories(["base_id": selected.id], clearQuery: true)
    }

    func command(_ key: String) -> Bool {
        guard !presentingDialog else { return false }
        if let toolView {
            if key == "w" || key == "q" { dismiss(returnToDashboard: false); return true }
            if key == "r" { toolView.refresh(); return true }
            return false
        }
        if dashboardVisible {
            if key == "r" { userRefresh(); return true }
            if key == "w" || key == "q" { dismiss(returnToDashboard: false); return true }
            return false
        }
        if let number = Int(key), (1...6).contains(number) { changeScope(number - 1); return true }
        if key == "r" {
            userRefresh()
            return true
        }
        if key == "/" { showFilters(); return true }
        if key == "k" { showActions(); return true }
        if key == "f" { panel.makeFirstResponder(content.search); content.search.selectText(nil); return true }
        let actions = ["e": "rename", "s": "swap", "t": "send", "n": "new-window", "o": "project", "p": "preview"]
        if let operation = actions[key] { performAction(operation); return true }
        // Cmd+Q hides like Cmd+W, so the resident picker stays warm. Quit in
        // the Actions menu ends it.
        if key == "w" || key == "q" { dismiss(returnToDashboard: false); return true }
        return false
    }

    private var selectedItem: PickerItem? {
        let row = content.table.selectedRow
        guard !loading, actionRequest == nil, activation == nil,
              pending == displayedRequest, items.indices.contains(row), !items[row].contextOnly else { return nil }
        return items[row]
    }

    private func updateSelectionHint() {
        let row = content.table.selectedRow
        let kind = items.indices.contains(row) && !items[row].contextOnly ? items[row].kind : nil
        let previous = selectionLocation
        selectionLocation = PickerView.location(in: items, row: row)
        if content.status.stringValue == previous && content.status.toolTip == nil {
            content.status.stringValue = selectionLocation
        }
        // Management routes explain their own Enter action in the status text.
        content.setSelectionHint(kind: targetRoute?.operation == nil ? kind : nil, swapping: swapSource != nil)
    }

    private func updateRowShortcuts() {
        guard !applyingResults else { return }
        let table = content.table
        let viewport = table.visibleRect
        let visible = table.rows(in: viewport)
        guard !dashboardVisible, swapSource == nil, targetRoute?.operation == nil,
              visible.length > 0, visible.location < items.count else {
            content.rowShortcuts = [:]
            return
        }
        let end = min(NSMaxRange(visible), items.count)
        content.rowShortcuts = PickerNavigation.shortcuts(in: visible.location..<end) { row in
            let item = self.items[row]
            guard !item.contextOnly, item.kind != "create" else { return false }
            let frame = table.rect(ofRow: row)
            return frame.minY >= viewport.minY && frame.maxY <= viewport.maxY
        }
    }

    /// Use the same row map as the accessible shortcuts. Never dispatch an earlier
    /// query's target or turn a digit into a create, swap or editing action.
    private func jumpToRow(_ row: Int) {
        guard actionRequest == nil, activation == nil, dashboardRequest == nil,
              !applyingResults, swapSource == nil, targetRoute?.operation == nil,
              items.indices.contains(row), !items[row].contextOnly, items[row].kind != "create" else { return }
        if loading {
            guard openingRefresh, targetRoute == nil, content.search.stringValue.isEmpty,
                  scope == "all", searchField == "all" else { return }
        } else {
            guard displayedRequest == pending, displayedSearch == activeSearch else { return }
        }
        recordSelection(row)
        content.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        accept()
    }

    func shortcut(_ event: NSEvent) -> Bool {
        if let toolView { return toolView.shortcut(event) }
        if dashboardVisible { return false }
        guard !presentingDialog,
              (content.search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.pickerModifiers
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        // Move through matching tabs without re-querying or leaving the search field.
        if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift],
           targetRoute?.operation == nil, swapSource == nil, scope == "all" || scope == "window" {
            move(modifiers.contains(.shift) ? -1 : 1, tabsOnly: true)
            return true
        }
        if modifiers == content.shortcutModifier, let digit = Int(key),
           let row = content.rowShortcuts.first(where: { $0.value == digit })?.key {
            if !event.isARepeat { jumpToRow(row) }
            return true
        }
        if modifiers == [.command, .shift], key == "n" { performAction("create-session"); return true }
        if modifiers == .command, event.keyCode == 51 { performAction("close"); return true }
        if modifiers == .command {
            if event.keyCode == 124, selectedItem?.kind == "directory" { browseSelectedDirectory(); return true }
            if event.keyCode == 123, scope == "directory" { browseParent(); return true }
        }
        if modifiers == .control {
            let editing = key == "k" && !content.search.stringValue.isEmpty
                && panel.firstResponder !== content.table && !settings.controlKAlwaysMoves()
            if let direction = PickerNavigation.controlMovement(key, editingQuery: editing) {
                move(direction)
                return true
            }
            let actions = ["e": "rename", "x": "close", "z": "zoom", "s": "swap", "t": "send", "o": "project", "/": "preview"]
            if let operation = actions[key] { performAction(operation); return true }
            if key == "g" { showActions(); return true }
            if key == "r" { userRefresh(); return true }
            if key == "f" { searchDeeper(); return true }
        }
        if modifiers == .option {
            let actions = ["n": "new-window", "v": "split-right", "h": "split-down"]
            if let operation = actions[key] { performAction(operation); return true }
            if event.keyCode == 36 { performAction("create-session"); return true }
        }
        return false
    }

    /// Shows the Actions menu under its button; tests inject a tracker instead.
    var popUpActions: (NSMenu, NSView) -> Void = { menu, button in
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
    }

    @objc func showFilters() {
        guard !presentingDialog, activation == nil, actionRequest == nil, !dashboardVisible,
              (content.search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        cancelOpeningSelection()
        filterChoice = nil
        let menu = content.filterMenu(target: self, action: #selector(chooseFilter(_:)),
                                      allowProjects: targetRoute?.operation == nil && swapSource == nil)
        presentingDialog = true
        popUpActions(menu, content.filters)
        presentingDialog = false
        switch filterChoice {
        case .scope(let index): changeScope(index)
        case .field(let index): content.fieldIndex = index; changeSearchField()
        case .host(let filter): selectHost(filter)
        case nil:
            if !panelIsKey() { dismissInactivePanel() }
        }
        filterChoice = nil
        if queryDeferred && panel.isVisible { query() }
        updateRemoteSessions()
    }

    @objc func chooseFilter(_ item: NSMenuItem) {
        filterChoice = item.representedObject as? PickerView.FilterChoice
    }

    @objc func showActions() {
        trackActionsMenu(includeQuit: true) { popUpActions($0, content.actions) }
    }

    private func showRowActions(_ row: Int, track: (NSMenu) -> Void) {
        guard !loading, !presentingDialog, actionRequest == nil, activation == nil, dashboardRequest == nil,
              displayedRequest == pending, displayedSearch == activeSearch,
              items.indices.contains(row), !items[row].contextOnly else { return }
        recordSelection(row)
        content.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        trackActionsMenu(track)
    }

    /// The Actions menu (Cmd+K, Ctrl+G, the Actions button) ends with Quit;
    /// a row's context menu acts on that row only, so it has none.
    private func trackActionsMenu(includeQuit: Bool = false, _ track: (NSMenu) -> Void) {
        guard !presentingDialog, actionRequest == nil, activation == nil else { return }
        cancelOpeningSelection()
        if projectSearchWork != nil { queryDeferred = true }
        cancelProjectSearch()
        let selected = selectedItem
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ operation: String, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: #selector(chooseAction(_:)), keyEquivalent: key)
            item.target = self
            item.representedObject = operation
            item.keyEquivalentModifierMask = modifiers
            item.isEnabled = enabled
            menu.addItem(item)
        }
        if swapSource != nil {
            add("Cancel swap", "cancel-swap")
        } else {
            let heading = NSMenuItem(title: selected.map { String($0.title.prefix(70)) } ?? "Choose a target for editing", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
            func can(_ operation: String) -> Bool { selected?.actions.contains(operation) == true }
            add("Rename…", "rename", "e", enabled: can("rename"))
            add("Close…", "close", "\u{7f}", enabled: can("close"))
            add("Zoom pane", "zoom", "z", .control, enabled: can("zoom"))
            add("Swap with…", "swap", "s", enabled: can("swap"))
            add("Send text or key…", "send", "t", enabled: can("send"))
            add(content.previewVisible ? "Hide preview" : "Show preview", "preview", "p")
            menu.addItem(.separator())
            add("New tab…", "new-window", "n", enabled: can("new-window"))
            add("Split right", "split-right", "v", .option, enabled: can("split-right"))
            add("Split down", "split-down", "h", .option, enabled: can("split-down"))
            menu.addItem(.separator())
            add("Open project folder…", "project", "o", enabled: !loading)
            add("Recent projects", "directories", "6", enabled: !loading)
            if scope == "directory" {
                add("Browse selected folder", "browse-directory", enabled: selected?.kind == "directory")
                add("Parent folder", "parent-directory", enabled: canBrowseParent && !loading)
                add("Search deeper", "deep-directories", "f", .control, enabled: !loading)
            }
            add("Find or create session…", "create-session", "n", [.command, .shift], enabled: !loading)
            add("Agents needing attention", "attention", "5")
            add("Refresh", "refresh", "r")
        }
        if includeQuit {
            menu.addItem(.separator())
            add("Quit Interdimux Picker", "quit")
        }
        presentingDialog = true
        menuChoice = nil
        track(menu)
        presentingDialog = false
        if let choice = menuChoice {
            // AppKit tracks menus in a nested run loop. A delayed result may
            // have removed or replaced this target while the menu was open.
            // Quit names no target, so a reply that changed the selection
            // (say, the opening rows arriving) never discards it.
            if choice == "quit" || selected?.id == selectedItem?.id { performAction(choice) }
        }
        else if !panelIsKey() { dismissInactivePanel() }
        else { updatePreviewSelection() }
        if queryDeferred && panel.isVisible { query() }
        updateRemoteSessions()
    }

    @objc func chooseAction(_ sender: NSMenuItem) { menuChoice = sender.representedObject as? String }

    func performAction(_ operation: String) {
        guard !presentingDialog, actionRequest == nil, activation == nil else { return }
        if projectSearchWork != nil { queryDeferred = true }
        cancelProjectSearch()
        if operation == "quit" { terminateApp(); return }
        if operation == "cancel-swap" { cancelSwap(); return }
        guard swapSource == nil else { showError("Choose a swap destination, or press Escape to cancel the swap."); return }
        if operation == "refresh" { userRefresh(); return }
        if operation == "preview" { togglePreview(); return }
        if operation == "directories" { changeScope(5); return }
        if operation == "browse-directory" { browseSelectedDirectory(); return }
        if operation == "parent-directory" { browseParent(); return }
        if operation == "deep-directories" { searchDeeper(); return }
        if operation == "attention" { changeScope(4); return }
        if operation == "project" {
            guard !loading else { return }
            presentingDialog = true
            PickerDialogs.directory(on: panel) { [weak self] path in
                guard let self else { return }
                self.endDialog()
                if let path { self.sendAction("create-session", extra: ["value": path]) }
            }
            return
        }
        if operation == "create-session" {
            guard !loading else { return }
            presentingDialog = true
            PickerDialogs.prompt(on: panel, title: "Find or create a session", message: "Enter a session name or project directory. Existing project sessions are reused.", value: content.search.stringValue, placeholder: "Session name or /path/to/project", submit: "Open") { [weak self] value in
                guard let self else { return }
                self.endDialog()
                if let value { self.sendAction(operation, extra: ["value": value]) }
            }
            return
        }
        guard let item = selectedItem else { return }
        guard item.actions.contains(operation) else { return }
        let kind = item.kind == "window" ? "tab" : item.kind
        switch operation {
        case "new-window":
            presentingDialog = true
            PickerDialogs.prompt(on: panel, title: "New tab", message: "Enter a tab name or directory. Named tabs start in the selected target’s directory.", value: "", placeholder: "Tab name or /path/to/directory", submit: "Create") { [weak self] value in
                guard let self else { return }
                self.endDialog()
                if let value { self.sendAction(operation, target: item, extra: ["value": value]) }
            }
        case "rename":
            presentingDialog = true
            PickerDialogs.prompt(on: panel, title: "Rename \(kind)", message: item.title, value: item.name, placeholder: "Name", submit: "Rename") { [weak self] value in
                guard let self else { return }
                self.endDialog()
                if let value { self.sendAction(operation, target: item, extra: ["value": value]) }
            }
        case "close":
            presentingDialog = true
            let message = kind == "session" ? "All tabs, panes and running programs in this session will be closed." : kind == "tab" ? "This tab and its running programs will be closed." : "This pane and its running program will be closed."
            PickerDialogs.confirm(on: panel, title: "Close \(kind) “\(item.title)” ?", message: message, submit: "Close \(kind)") { [weak self] confirmed in
                guard let self else { return }
                self.endDialog()
                if confirmed { self.sendAction(operation, target: item, extra: ["confirmed": true]) }
            }
        case "send":
            presentingDialog = true
            let destination = item.combined || item.kind == "pane" ? "this pane" : "all terminal panes in this \(kind)"
            PickerDialogs.prompt(on: panel, title: "Send to \(item.title)", message: "Send literal command text followed by Enter to \(destination), or a single key such as C-c, Escape or F12.", value: "", placeholder: "Command text or key", submit: "Send") { [weak self] value in
                guard let self else { return }
                self.endDialog()
                if let value { self.sendAction(operation, target: item, extra: ["value": value]) }
            }
        case "swap":
            guard item.kind == "window" || item.kind == "pane" else { return }
            swapSource = item
            displayedSearch = nil
            content.search.stringValue = ""
            content.clear.isHidden = true
            changeScope(item.kind == "window" ? 2 : 3)
        default:
            sendAction(operation, target: item)
        }
    }

    func cancelSwap() {
        swapSource = nil
        displayedSearch = nil
        content.search.stringValue = ""
        content.clear.isHidden = true
        changeScope(targetRoute?.scope ?? 0)
    }

    func endDialog() {
        presentingDialog = false
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(content.search)
        if queryDeferred { query() }
        else { updatePreviewSelection() }
        updateRemoteSessions()
    }

    func setActionBusy(_ busy: Bool) {
        loading = busy
        content.search.isEnabled = !busy
        content.clear.isEnabled = !busy
        content.filters.isEnabled = !busy
        content.table.isEnabled = !busy
        content.actions.isEnabled = !busy
        content.previewButton.isEnabled = !busy
        content.directoryHome.isEnabled = !busy
        content.directoryUp.isEnabled = !busy && canBrowseParent
        content.directoryDeep.isEnabled = !busy
        if !busy && panel != nil && panel.isVisible && !presentingDialog && toolView == nil {
            if dashboardVisible { panel.makeFirstResponder(ensureDashboard()) }
            else { panel.makeFirstResponder(content.search) }
        }
    }

    func sendAction(_ operation: String, target: PickerItem? = nil, extra: [String: Any] = [:]) {
        guard actionRequest == nil, activation == nil, !presentingDialog, !loading else { return }
        cancelProjectSearch()
        stopPreview()
        var fields = extra
        fields["operation"] = operation
        if let target { fields["target_id"] = target.id }
        setActionBusy(true)
        content.status.stringValue = "Working…"
        content.status.textColor = Palette.secondary
        actionRequest = backend.send("action", fields: fields)
    }

    /// Cmd+R, Ctrl+R or the Refresh menu item. Unlike a refresh the picker
    /// starts itself, it also lets Enter retry a switch Rex did not confirm.
    @objc func userRefresh() {
        replayBlockedID = nil
        refresh()
    }

    func refresh() {
        guard activation == nil, actionRequest == nil, dashboardRequest == nil, !presentingDialog, !loading else { return }
        cancelOpeningSelection()
        cancelProjectSearch()
        stopPreview()
        if scope == "directory", backend.isRunning { loadDirectories(["reload": true]); return }
        loading = true
        startedAt = ProcessInfo.processInfo.systemUptime
        content.status.stringValue = "Refreshing…"
        if dashboardVisible { dashboard?.setLoading(true); dashboard?.setStatus("Refreshing your workspace…") }
        do {
            let running = backend.isRunning
            try backend.start()
            abandonNativeCatalog()
            pending = backend.send(running ? "refresh" : "open",
                                   fields: running ? [:] : ["context": context, "native_catalog": true, "native_lookup": true])
            nativeCatalogOrigin = pending
        } catch { showError(error.localizedDescription) }
    }

    @objc func acceptClickedRow() {
        let row = content.table.clickedRow
        guard items.indices.contains(row), !items[row].contextOnly,
              row == content.table.selectedRow else { return }
        // A click belongs to the displayed row. Only the keyboard may
        // request the best match of a search that hasn't finished yet.
        guard (!loading && pending == displayedRequest && displayedSearch == activeSearch)
           || (openingRefresh && content.search.stringValue.isEmpty && scope == "all" && searchField == "all")
        else { return }
        accept()
    }

    @objc func accept() {
        let row = content.table.selectedRow
        guard activation == nil, actionRequest == nil, !presentingDialog else { return }
        guard (content.search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        if (loading || pending != displayedRequest), projectSearchVisible, !dashboardVisible,
           dashboardRequest == nil, targetRoute == nil, swapSource == nil, scope != "directory",
           !content.search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           loading || lastQuery == pending {
            pendingReturn = PendingReturn(request: pending, search: activeSearch,
                deadline: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 1_000_000_000)
            return
        }
        if loading {
            if openingRefresh, !dashboardVisible, content.search.stringValue.isEmpty,
               scope == "all", searchField == "all", targetRoute == nil, swapSource == nil {
                acceptOpeningWhenReady = true
            }
            return
        }
        // Never activate the previous query's selection while a result is pending.
        guard pending == displayedRequest else { return }
        if let waiting = pendingRemotePrevious {
            if waiting == .select {
                pendingRemotePrevious = .activate
                updateRemoteSessions(immediate: true)
            }
            return
        }
        guard items.indices.contains(row), !items[row].contextOnly else { return }
        // A background result can replace the one-use create token even when
        // the query text stays the same. Real targets keep their stable IDs.
        guard items[row].kind != "create" || remoteResultsRequest == nil else { return }
        cancelProjectSearch()
        if let source = swapSource {
            let destination = items[row]
            guard destination.id != source.id, destination.kind == source.kind else {
                showError("Choose a different \(source.kind == "window" ? "tab" : "pane") in the same session.")
                return
            }
            sendAction("swap", target: source, extra: ["destination_id": destination.id])
            return
        }
        if targetRoute == .schedule {
            guard let item = selectedItem, item.host == nil, !item.stale, item.paneID != nil,
                  item.actions.contains("schedule") else { return }
            showTool(.schedule, target: item)
            return
        }
        if let operation = targetRoute?.operation {
            performAction(operation)
            return
        }
        let item = items[row]
        let switching = Self.switchKinds.contains(item.kind)
        if switching && replayBlockedID == item.id {
            // Rex may still carry out the last switch here; never replay it unasked (M-494).
            let text = "Rex did not confirm the last switch to this target. Refresh (⌘R) or choose it again."
            content.status.stringValue = text
            content.status.textColor = Palette.accent
            announce(text)
            return
        }
        if switching && !backend.isRunning {
            // Nothing could reach Rex: say so, as before M-795, without hiding
            // the panel or blocking a retry.
            showError("Unable to reach the search helper. Press ⌘R to reconnect.")
            return
        }
        content.status.stringValue = item.kind == "create" ? "Creating session…" : item.kind == "directory" ? "Opening project…" : "Switching to \(item.title)…"
        stopPreview()
        // Create and directory rows keep the visible, confirmed behaviour.
        if switching { beginSwitch(item) }
        let resident = item.host != nil && item.kind == "session"
        var fields: [String: Any] = ["target_id": item.id]
        if resident { fields["native_reveal"] = true }
        activation = backend.send("activate", fields: fields)
        if switching { switchRequest = activation }
        nativeRevealRequest = resident ? activation : nil
        // A remote tab or pane may need its client lookup run here (M-796).
        nativeIdentifyRequest = item.host != nil && !resident ? activation : nil
    }

    /// Enter on a session, tab or pane. Local rows always hide; remote rows only
    /// once Automation is known to be granted, so a first consent prompt shows
    /// over a visible picker, never over an invisible one that drops keys.
    private func beginSwitch(_ item: PickerItem) {
        let hide = item.host == nil || originAutomationReady
        switchTarget = item
        switchHidden = hide
        switchTrace.enter(kind: item.kind, remote: item.host != nil, hidden: hide)
        if hide {
            // Invisible within this frame, clicks pass to the window below, and
            // the panel stays key so type-ahead cannot reach the pane being left.
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.holdsKeys = true
            CATransaction.flush()
            DispatchQueue.main.async { [weak self] in self?.switchTrace.mark("hidden_ms") }
        } else {
            // Today's visible state: Rex may cover the picker when it opens the target.
            panel.level = .normal
        }
        announce("Switching to \(item.title)")
        switchMarkerWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.showSwitchMarker() }
        switchMarkerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + switchMarkerDelay, execute: work)
    }

    /// The bounded wait: a switch still pending shows the panel again, but only
    /// while it is still key. If the user moved to another window, or Rex took
    /// key at the select, nothing covers it; the switch continues. A switch
    /// that stayed visible at Enter only updates its status: it keeps the
    /// normal level, so Rex can still cover the picker when it shows the target.
    private func showSwitchMarker() {
        switchMarkerWork = nil
        guard let item = switchTarget, activation != nil, panelIsKey() else { return }
        if switchHidden {
            panel.alphaValue = 1
            panel.ignoresMouseEvents = false
            panel.level = .floating
        }
        // Keys stay held until the reply.
        let text = "Still switching to \(item.title)…"
        content.status.stringValue = text
        content.status.textColor = Palette.secondary
        announce(text)
        switchTrace.mark("marker_ms")
    }

    /// Ends the pending switch. True when it handed focus off: the panel lost
    /// key while the switch was pending, so the picker must not activate Rex.
    @discardableResult
    private func endSwitch() -> Bool {
        let handedOff = switchTarget != nil && !panelIsKey()
        switchTarget = nil
        switchHidden = false
        switchRequest = nil
        switchMarkerWork?.cancel()
        switchMarkerWork = nil
        return handedOff
    }

    /// A switch that ends with no reply (the helper stopped, or the activation
    /// was dropped): ends its state and its trace record.
    private func abandonSwitch() {
        guard switchTarget != nil else { return }
        let wasKey = panelIsKey()
        switchTrace.finish(outcome: "lost", panelKey: wasKey, handedOff: endSwitch())
    }

    private func restorePanelInput() {
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        panel.holdsKeys = false
    }

    /// A switch that failed. While the panel is key it shows again with the
    /// same query, selection and rows. Once the user left a hidden switch, the
    /// panel only closes, and the next opening says what happened (`notice`,
    /// or else `message`). A switch that stayed visible at Enter shows its
    /// error as before M-795, so a first Automation denial is never lost.
    private func failSwitch(_ item: PickerItem, message: String, unknown: Bool, panelKey: Bool, hidden: Bool,
                            notice: String? = nil) {
        if !panelKey && hidden {
            pendingNotice = notice ?? message
            dismiss(returnToDashboard: false, focusHandedOff: true)
            return
        }
        showError(message)
        if unknown {
            // The Mac may still switch: Enter on this row waits for a user action.
            replayBlockedID = item.id
            content.status.stringValue = "Rex did not confirm the switch; it may still happen. ⌘R refreshes."
        }
        announce(content.status.stringValue)
    }

    /// The helper failed. During a switch the Mac may or may not have switched,
    /// unless the failure is that the `activate` line itself was never written.
    private func helperFailed(_ message: String, unsentRequest: Int? = nil) {
        // Nothing else is in flight before the first open: fail the prewarm silently.
        if prewarmRequest != nil { finishPrewarm(nil); return }
        if let toolView, toolRoute == .schedule {
            dashboardRequest = nil
            toolView.showError(message)
            finishToolIfInactive()
            return
        }
        guard activation != nil, let target = switchTarget else { showError(message); return }
        let delivered = unsentRequest == nil || unsentRequest != switchRequest
        let hidden = switchHidden
        activation = nil
        nativeRevealRequest = nil
        nativeIdentifyRequest = nil
        let wasKey = panelIsKey()
        let handedOff = endSwitch()
        switchTrace.finish(outcome: delivered ? "lost" : "none", panelKey: wasKey, handedOff: handedOff)
        // The next open restarts the helper, so its reconnect hint would be stale there.
        let notice = delivered ? "Rex did not confirm the switch to \(target.title); it may still have happened."
            : "The switch to \(target.title) did not start: the search helper had stopped."
        failSwitch(target, message: message, unknown: delivered, panelKey: wasKey, hidden: hidden, notice: notice)
    }

    private var originAutomationReady: Bool {
        guard let ready = automationReady, let app = originApplication, !app.isTerminated,
              app.processIdentifier == ready.pid else { return false }
        return RemoteSessionAutomation.processBirth(ready.pid) == ready.birth
    }

    /// At open, for an origin Rex app: checks Automation without a prompt, once
    /// per app process, off the main thread.
    private func checkAutomation() {
        guard let app = originApplication, !app.isTerminated, isRexApplication(app) else { return }
        checkAutomation(pid: app.processIdentifier)
    }

    func checkAutomation(pid: pid_t) {
        guard let birth = RemoteSessionAutomation.processBirth(pid) else { return }
        if let ready = automationReady, ready.pid == pid, ready.birth == birth { return }
        automationReady = nil
        guard automationCheckPID != pid else { return }
        automationCheckPID = pid
        let granted = automationGranted
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ready = granted(pid, birth)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.automationCheckPID == pid { self.automationCheckPID = nil }
                // A denied or undecided permission is checked again at the next open.
                if ready { self.automationReady = (pid: pid, birth: birth) }
            }
        }
    }

    @objc func togglePreview() {
        guard !presentingDialog, actionRequest == nil, activation == nil else { return }
        let visible = !content.previewVisible
        stopPreview()
        content.setPreviewVisible(visible)
        resizeSearch()
        if visible { updatePreviewSelection(settled: true) }
        panel.makeFirstResponder(content.search)
    }

    func stopPreview() {
        previewWork?.cancel()
        previewWork = nil
        previewBackend.stop()
        previewOpening = nil
        previewPreparation = nil
        previewRequest = nil
        previewReady = false
        previewFailed = false
        previewGate.invalidate(cancelInFlight: true)
    }

    func updatePreviewSelection(settled: Bool = false) {
        guard !dashboardVisible, content.previewVisible, panel.isVisible, !presentingDialog else { return }
        guard let selected = selectedItem else {
            previewGate.select(nil, at: ProcessInfo.processInfo.systemUptime)
            previewWork?.cancel()
            content.showPreview(title: "Preview", detail: "", text: "Choose a terminal or project to inspect.")
            return
        }
        if selected.kind == "directory" || !selected.actions.contains("preview") {
            previewGate.select(nil, at: ProcessInfo.processInfo.systemUptime)
            previewWork?.cancel()
            let help: String
            if selected.stale {
                help = "Rex couldn’t refresh this host. Reconnect in Rex, then press ⌘R."
            } else if selected.host != nil {
                help = "Terminal previews are available on this Mac only."
            } else if selected.kind == "directory" {
                help = "Press Return to open this project or ⌘→ to browse its folders."
            } else if selected.kind == "create" {
                help = "Press Return to create this session."
            } else {
                help = "No terminal output to preview."
            }
            let details = [selected.path, selected.detail, selected.host == nil ? selected.subtitle : "", help]
            content.showPreview(title: selected.title, detail: selected.hostLabel ?? selected.kindLabel,
                text: details.filter { !$0.isEmpty && $0 != selected.title }.joined(separator: "\n\n"))
            return
        }
        let changed = previewGate.select(selected.id, parent: selected.parentID, pane: selected.paneID,
                                         settled: settled, at: ProcessInfo.processInfo.systemUptime)
        guard !previewFailed else { return }
        if changed { content.showPreview(title: selected.title, detail: selected.path, text: "", loading: true) }
        if !previewReady && previewOpening == nil {
            content.showPreview(title: selected.title, detail: selected.path, text: "", loading: true)
            do {
                try previewBackend.start()
                previewOpening = previewBackend.send("open_preview", fields: ["context": context])
            } catch { previewFailure(error.localizedDescription) }
        }
        schedulePreview()
    }

    func schedulePreview() {
        previewWork?.cancel()
        guard previewReady, content.previewVisible, panel.isVisible,
              !loading, actionRequest == nil, activation == nil, !presentingDialog,
              let deadline = previewGate.nextDeadline else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.content.previewVisible, self.panel.isVisible,
                  !self.loading, self.actionRequest == nil, self.activation == nil, !self.presentingDialog,
                  let selected = self.selectedItem,
                  let request = self.previewGate.begin(at: ProcessInfo.processInfo.systemUptime) else { return }
            self.content.showPreview(title: selected.title, detail: selected.path, text: "", loading: true)
            // Resolve against the same catalog as the visible row. Only the
            // independent worker waits for Rex to read the terminal.
            var fields: [String: Any] = ["target_id": request.targetID, "lines": 80, "prepare": true]
            fields["pane_id"] = request.paneID
            fields["parent_id"] = request.parentID
            let id = self.backend.send("preview", fields: fields)
            self.previewPreparation = (id, request)
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.001, deadline - ProcessInfo.processInfo.systemUptime), execute: work)
    }

    func receivePreview(_ message: [String: Any]) {
        let id = (message["id"] as? NSNumber)?.intValue ?? -1
        let type = message["type"] as? String ?? ""
        if id == previewOpening {
            previewOpening = nil
            guard type == "preview_ready" else { previewFailure(message["message"] as? String ?? "Unable to load preview."); return }
            previewReady = true
            schedulePreview()
            return
        }
        guard let pending = previewRequest, pending.id == id else { return }
        previewRequest = nil
        finishPreview(pending.request, message: message)
    }

    private func finishPreview(_ request: PickerPreviewRequest, message: [String: Any]) {
        let current = previewGate.finish(request)
        if current, content.previewVisible, panel.isVisible, let selected = selectedItem, selected.id == request.targetID {
            let matches = message["type"] as? String == "preview" && message["target_id"] as? String == request.targetID
            let text = matches ? (message["text"] as? String ?? "") : (message["message"] as? String ?? "Preview unavailable. Refresh to retry.")
            content.showPreview(title: selected.title, detail: selected.path, text: text.isEmpty ? "No terminal output yet." : text)
        }
        schedulePreview()
    }

    func previewFailure(_ message: String) {
        stopPreview()
        previewFailed = true
        if content.previewVisible, panel.isVisible {
            content.showPreview(title: "Preview unavailable", detail: "Toggle preview or refresh to retry", text: message)
        }
    }

    // Mouse presses count even when AppKit keeps the already-highlighted row.
    private func recordSelection(_ row: Int) {
        if !applyingResults { pendingReturn = nil }
        pendingRemotePrevious = nil
        if loading && openingRefresh {
            acceptOpeningWhenReady = false
            openingSelectionID = items.indices.contains(row) && !items[row].contextOnly ? items[row].id : nil
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // The results handler updates both the footer and preview once the
        // new rows and selection belong to the same request.
        guard !applyingResults else { return }
        let row = content.table.selectedRow
        // Choosing another row lifts the replay block; a reply that re-selects
        // the same target at a new index does not.
        if let blocked = replayBlockedID, !(items.indices.contains(row) && items[row].id == blocked) {
            replayBlockedID = nil
        }
        recordSelection(row)
        updateSelectionHint()
        updatePreviewSelection()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    private func updateTable() {
        // Preserve AppKit's visible row hierarchy when the result count changes.
        // reloadData tears it down even when most of the rows are unchanged.
        // Without AppKit's row fade (M-807) unless RowInsertFade is set.
        let previousCount = content.table.numberOfRows
        let fade = previousCount != items.count && settings.rowInsertFade()
        if previousCount != items.count { noteRowCountChange(content.table, fade) }
        content.table.enumerateAvailableRowViews { rowView, index in
            guard self.items.indices.contains(index), rowView.numberOfColumns > 0,
                  let cell = rowView.view(atColumn: 0) as? PickerCell else { return }
            cell.configure(self.items[index], tree: self.tree[index], separatesGroup: index > 0 && self.tree[index].depth == 0)
        }
        if items.count > previousCount && settings.rowFadeProbe() {
            PickerRowFadeProbe.start(table: content.table, existing: previousCount, fade: fade, tracer: trace)
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        (!loading || openingRefresh) && actionRequest == nil && activation == nil && items.indices.contains(row) && !items[row].contextOnly
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count else { return nil }
        let cell: PickerCell
        if let existing = cells[row] { cell = existing }
        else {
            cell = PickerCell(frame: .zero)
            cell.identifier = NSUserInterfaceItemIdentifier("place-\(row)")
            cells[row] = cell
        }
        cell.configure(items[row], tree: tree[row], separatesGroup: row > 0 && tree[row].depth == 0)
        content.applyShortcut(to: cell, row: row)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("place-row")
        if let available = tableView.makeView(withIdentifier: identifier, owner: nil) as? PickerRow {
            return available
        }
        let view = PickerRow()
        view.identifier = identifier
        return view
    }

    /// `focusHandedOff`: the panel lost key during a switch (Rex took key at the
    /// select, or the user clicked another app, M-569), so Rex is not activated.
    func dismiss(returnToDashboard: Bool = true, focusHandedOff: Bool = false) {
        if activation != nil || actionRequest != nil || dashboardRequest != nil || presentingDialog { return }
        if swapSource != nil { cancelSwap(); return }
        if toolView?.isMutating == true { return }
        if let toolView, returnToDashboard { toolView.goBack(); return }
        clearTool()
        if returnToDashboard && dashboardOrigin && !directRoute { self.returnToDashboard(); return }
        trace.finish(.dismissed)
        projectSearchVisible = false
        cancelProjectSearch()
        stopRemoteUpdates()
        cancelOpeningSelection()
        openingRefresh = false
        deferredDashboardAction = nil
        stopPreview()
        panel.orderOut(nil)
        restorePanelInput()
        panel.level = .floating
        if focusHandedOff { return }
        // Escape/Cmd+W must return keyboard focus just like accepting a result.
        // Hiding an accessory app's panel alone can leave Rex without focus.
        activateOrigin(originApplication)
    }

    static func postAnnouncement(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    static func isRex(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier?.hasPrefix("com.superlogical.rex") == true
    }

    static func activateRex(_ origin: NSRunningApplication?) {
        let target: NSRunningApplication?
        if let app = origin, !app.isTerminated, isRex(app) {
            target = app
        } else {
            // Standalone launch has no originating Rex window. The POC is
            // local-only and the helper requires an unambiguous Rex client.
            let rexApps = NSWorkspace.shared.runningApplications.filter { isRex($0) && $0.activationPolicy == .regular }
            target = rexApps.count == 1 ? rexApps[0] : nil
        }
        if let target {
            // Use cooperative activation if Launch Services made us active.
            if #available(macOS 14.0, *), NSApp.isActive {
                NSApp.yieldActivation(to: target)
            }
            target.activate(options: [])
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        pendingReturn = nil
        if switchTarget != nil {
            switchTrace.mark("resigned_key_ms")
            // A marker shown for a hidden switch never covers the window the user went to.
            if switchHidden {
                panel.alphaValue = 0
                panel.ignoresMouseEvents = true
            }
        }
        if toolView?.isMutating == true {
            toolLostFocus = true
            return
        }
        dismissInactivePanel()
    }

    private func dismissInactivePanel() {
        // Clicking another app dismisses without stealing focus back from it.
        if !benchmarking && openBenchmarkOutput == nil && activation == nil && actionRequest == nil && dashboardRequest == nil && !presentingDialog && toolView?.isMutating != true {
            clearTool()
            trace.finish(.dismissed)
            projectSearchVisible = false
            cancelProjectSearch()
            stopRemoteUpdates()
            cancelOpeningSelection()
            openingRefresh = false
            deferredDashboardAction = nil
            stopPreview(); panel.orderOut(nil)
        }
    }

    func showError(_ message: String) {
        trace.finish(.error)
        abandonSwitch()
        restorePanelInput()
        panel.level = .floating
        cancelProjectSearch()
        cancelOpeningSelection()
        openingRefresh = false
        openingRequest = nil
        loading = false
        activation = nil
        actionRequest = nil
        dashboardRequest = nil
        deferredDashboardAction = nil
        setActionBusy(false)
        dashboard?.setLoading(false)
        if dashboardVisible { dashboard?.setStatus(message, isError: true) }
        content.status.stringValue = message
        content.status.toolTip = message
        content.status.textColor = Palette.accent
        if items.isEmpty {
            content.empty.isHidden = false
            content.emptyTitle.stringValue = "Couldn’t connect"
            content.emptyDetail.stringValue = message
        }
        if benchmarkOutput != nil || openBenchmarkOutput != nil {
            FileHandle.standardError.write(Data("Benchmark failed: \(message)\n".utf8))
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Senders fall back to `open` from here on.
        toolsBackend.stop()
        triggerListener?.stop()
        triggerListener = nil
        terminationSignal?.cancel()
        terminationSignal = nil
        projectSearchVisible = false
        cancelProjectSearch()
        stopRemoteUpdates()
        themeTimer?.invalidate()
        appearanceObservation = nil
        stopPreview()
        backend.stop()
    }
}

// Native process entry point.
let remoteOperations: [String: RemoteSessionAutomation.Operation] = [
    "--show-remote-session": .show,
    "--identify-remote-client": .identifyRemoteClient,
    "--prepare-remote-client": .prepareRemoteClient,
]
if let command = CommandLine.arguments.dropFirst().first, let operation = remoteOperations[command] {
    RemoteSessionAutomation.run(operation, arguments: Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}
if CommandLine.arguments.dropFirst().first == "--remote-session-catalog" {
    RemoteSessionAutomation.runCatalog(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}
let app = NSApplication.shared
let delegate = PickerApplication()
app.delegate = delegate
app.run()
