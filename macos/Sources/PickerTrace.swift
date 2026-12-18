import AppKit
import Darwin
import os

// Opt-in open trace (M-802): one JSON line per real open, from the trigger's
// arrival (with the key age before it) to the commit after fresh rows.
// `defaults write dev.interdimux.picker Trace -bool YES` turns it on; it is
// read at every open. Records hold only numbers, enums, booleans and ids that
// interdimux generated: never session names, paths, host labels or errors.

/// Picker feature flags, read through closures so tests never touch the real
/// defaults domain. The app installs `.standard` at launch; everything else
/// (tests, benchmarks, captures, fixtures) keeps the disabled default.
struct PickerSettings {
    var traceEnabled: () -> Bool = { false }
    /// M-807: keep AppKit's fade of inserted and removed rows (`RowInsertFade`).
    /// Off by default, so rows are opaque in the frame that adds them; on, it
    /// restores the old behaviour on the same build for an A/B recording.
    var rowInsertFade: () -> Bool = { false }
    /// M-807: write a `row_fade` record of inserted rows' alpha after each
    /// update that grew the list (`RowFadeProbe`). Independent of `Trace`.
    var rowFadeProbe: () -> Bool = { false }
    var optionRowShortcuts: () -> Bool = { false }
    var controlKAlwaysMoves: () -> Bool = { false }

    static var standard: PickerSettings {
        PickerSettings(traceEnabled: { UserDefaults.standard.bool(forKey: "Trace") },
                       rowInsertFade: { UserDefaults.standard.bool(forKey: "RowInsertFade") },
                       rowFadeProbe: { UserDefaults.standard.bool(forKey: "RowFadeProbe") },
                       optionRowShortcuts: { UserDefaults.standard.bool(forKey: "OptionRowShortcuts") },
                       controlKAlwaysMoves: { UserDefaults.standard.bool(forKey: "ControlKAlwaysMoves") })
    }

    /// Benchmark, capture and fixture runs never trace.
    static func allowsTrace(_ arguments: [String]) -> Bool { !PickerLaunch.isAutomated(arguments) }
}

/// The key age kept for one open. It is a lower bound: a key typed between the
/// hotkey and the handler goes to the terminal, resets the counter, and cannot
/// be seen here.
enum PickerKeyAge {
    static let limitMS = 2000.0

    struct Result: Equatable {
        var ageMS: Double?
        var note: String?
        var readLagMS: Double
    }

    /// `ageSeconds` was read `readLagSeconds` after the handler started.
    static func evaluate(ageSeconds: Double, readLagSeconds: Double, origin: String?) -> Result {
        let lag = readLagSeconds * 1000
        let age = (ageSeconds - readLagSeconds) * 1000
        guard origin == "key" || origin == "palette" else { return Result(ageMS: nil, note: "origin", readLagMS: lag) }
        // A key-down after the handler started (type-ahead) reset the counter.
        if age < 0 { return Result(ageMS: nil, note: "later_key", readLagMS: lag) }
        if age > limitMS { return Result(ageMS: nil, note: "over_2s", readLagMS: lag) }
        return Result(ageMS: age, note: nil, readLagMS: lag)
    }
}

/// Reads the seconds since the last key-down. The first call in a process
/// costs 30-80 ms, so the app warms it up off the main thread at launch and
/// reads on the main thread only once warm (well under a microsecond).
final class KeyAgeReader {
    private let queue = DispatchQueue(label: "dev.interdimux.picker.key-age", qos: .userInteractive)
    private let read: () -> Double
    private let lock = NSLock()
    private var isWarm: Bool

    init(warm: Bool = false, read: @escaping () -> Double = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }) {
        isWarm = warm
        self.read = read
    }

    var warm: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isWarm
    }

    private func markWarm() {
        lock.lock()
        isWarm = true
        lock.unlock()
    }

    /// One call per process, before any trigger is handled.
    func warmUp() {
        queue.async { [self] in
            _ = read()
            markWarm()
        }
    }

    /// Synchronously once warm. Otherwise the read waits behind the warm-up
    /// and `done` runs later on the main queue. `now` stamps the read.
    func sample(now: @escaping () -> TimeInterval, _ done: @escaping (_ age: Double, _ readAt: TimeInterval) -> Void) {
        if warm {
            let age = read()
            done(age, now())
            return
        }
        queue.async { [self] in
            let age = read()
            let readAt = now()
            markWarm()
            DispatchQueue.main.async { done(age, readAt) }
        }
    }
}

/// The picker's one trace file, shared by every picker process and event kind
/// (`open`, `prewarm`, `switch` and `row_fade`). Each record is a
/// single `write(2)` of a whole line on a freshly opened O_APPEND descriptor,
/// so a record always lands in the current file even after another process
/// rotated it. Past 4 MiB the file becomes `picker-trace.1.jsonl` under a lock.
final class PickerTraceLog {
    static let recordLimit = 4 * 1024
    let directory: URL
    var rotateBytes: off_t = 4 * 1024 * 1024
    private let queue = DispatchQueue(label: "dev.interdimux.picker.trace", qos: .utility)

    init(directory: URL = PickerTraceLog.defaultDirectory) {
        self.directory = directory
    }

    static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Logs/Interdimux", isDirectory: true)
    }

    var currentFile: URL { directory.appendingPathComponent("picker-trace.jsonl") }
    var rotatedFile: URL { directory.appendingPathComponent("picker-trace.1.jsonl") }
    var lockFile: URL { directory.appendingPathComponent("picker-trace.lock") }

    /// Encodes the fields in order and appends them as one line. Records over
    /// 4 KiB are dropped rather than split.
    func append(_ fields: [(String, Any?)]) {
        guard let line = Self.line(fields), line.count <= Self.recordLimit else { return }
        queue.async { [self] in write(line) }
    }

    /// Waits for queued writes. Tests only.
    func drain() { queue.sync {} }

    private func write(_ line: Data) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let descriptor = open(currentFile.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let written = line.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        var info = stat()
        guard written == line.count, fstat(descriptor, &info) == 0, info.st_size > rotateBytes else { return }
        rotate()
    }

    private func rotate() {
        let lock = open(lockFile.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return }
        // Closing the descriptor releases the lock.
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { return }
        // Another process may have rotated while this one waited.
        var info = stat()
        guard stat(currentFile.path, &info) == 0, info.st_size > rotateBytes else { return }
        _ = rename(currentFile.path, rotatedFile.path)
    }

    /// One JSON object in the given key order, followed by a newline.
    static func line(_ fields: [(String, Any?)]) -> Data? {
        var text = "{"
        for (index, field) in fields.enumerated() {
            guard let key = string(field.0) else { return nil }
            text += (index == 0 ? "" : ",") + key + ":" + value(field.1)
        }
        return Data((text + "}\n").utf8)
    }

    private static func string(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func value(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return string(text) ?? "null"
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            let double = number.doubleValue
            guard double.isFinite else { return "null" }
            if double == double.rounded(), abs(double) < 1e15 { return String(Int64(double)) }
            return "\(double)"
        case let object as [String: Any]:
            let fields = object.keys.sorted().map { ($0, object[$0]) }
            return line(fields).flatMap { String(data: $0.dropLast(), encoding: .utf8) } ?? "null"
        case let array as [Any]:
            return "[" + array.map { Self.value($0) }.joined(separator: ",") + "]"
        default:
            return "null"
        }
    }
}

/// Runs a body once, after Core Animation's commit in the current run-loop
/// pass (order Int.max, after CA's 2,000,000). It fires whether or not
/// anything was drawn, so an open with unchanged rows still finishes. This is
/// submission to the window server, not presentation.
enum PickerCommitObserver {
    static func next(_ body: @escaping () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue,
                                                          false, Int.max) { _, _ in body() }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}

/// The record being built for one open.
final class PickerOpenTrace {
    static let keys = ["v", "event", "t", "build", "surface", "transport", "origin", "press", "lua_ms",
                       "process_state", "process_age_ms", "idle_s", "long_idle",
                       "key_age_ms", "key_age_note", "key_read_lag_ms",
                       "open_ms", "frame_ms", "panel_key", "cached_rows",
                       "round_trip_ms", "rx_ms", "queued_ms", "helper_elapsed_ms", "helper",
                       "reply_bytes", "row_count", "rows_changed", "rows_ms", "outcome"]

    let enabled: Bool
    let handlerAt: TimeInterval
    let signpost: OSSignpostID
    /// CLOCK_MONOTONIC_RAW at trigger entry, for the next trigger's idle time.
    var continuousAt: UInt64 = 0
    var values: [String: Any] = [:]
    var requestID: Int?
    var sentNS: UInt64?
    var opened = false
    var replied = false
    var rowsArmed = false
    var awaitingFirstCommit = false
    var awaitingKeyRead = false
    var outcome: String? {
        get { values["outcome"] as? String }
        set { values["outcome"] = newValue }
    }
    var written = false
    var handlerInterval: OSSignpostIntervalState?
    var firstCommitInterval: OSSignpostIntervalState?
    var replyInterval: OSSignpostIntervalState?
    var rowsInterval: OSSignpostIntervalState?

    init(enabled: Bool, handlerAt: TimeInterval, signpost: OSSignpostID) {
        self.enabled = enabled
        self.handlerAt = handlerAt
        self.signpost = signpost
    }

    var fields: [(String, Any?)] { Self.keys.map { ($0, values[$0]) } }
}

/// One `switch` record per Enter on a session, tab or pane (M-795), in the open
/// trace's file and under its flag. Times are ms after Enter: the panel hidden
/// (stamped on the main-queue turn after the hide was flushed), the bounded-wait
/// marker shown, the panel's first loss of key, and the helper's reply. The
/// reply adds its route fields. Only enums, numbers and booleans are written:
/// never names, ids, hosts or error text.
final class PickerSwitchTracer {
    static let keys = ["v", "event", "t", "build", "kind", "remote", "hidden",
                       "hidden_ms", "marker_ms", "resigned_key_ms", "reply_ms", "panel_key", "handed_off", "outcome",
                       "prepared_client_used", "served_by_parked_connection", "client_source", "focus_pending", "timing_ms"]
    /// `activated`; the helper's error `outcome` (`none` or `unknown`, and
    /// `none` for an `activate` line that was never written); or `lost` when
    /// no reply came (the helper stopped, or the switch was abandoned).
    static let outcomes: Set<String> = ["activated", "none", "unknown", "lost"]
    static let kinds: Set<String> = ["session", "window", "pane"]

    private final class Record {
        let at: TimeInterval
        var values: [String: Any]
        init(at: TimeInterval, values: [String: Any]) { self.at = at; self.values = values }
    }

    private let enabled: () -> Bool
    /// Its writer, build id and clock, so both records share one file.
    private let shared: PickerOpenTracer
    private var current: Record?

    init(enabled: @escaping () -> Bool, shared: PickerOpenTracer) {
        self.enabled = enabled
        self.shared = shared
    }

    /// Enter on a switch row. The flag is read here, once per switch.
    func enter(kind: String, remote: Bool, hidden: Bool) {
        current = nil
        guard enabled(), Self.kinds.contains(kind) else { return }
        let record = Record(at: shared.uptime(), values: [
            "v": 1, "event": "switch", "t": PickerOpenTracer.timestamp(Date()),
            "kind": kind, "remote": remote, "hidden": hidden,
        ])
        record.values["build"] = shared.build
        current = record
    }

    /// `hidden_ms`, `marker_ms` or `resigned_key_ms`; only the first one counts.
    func mark(_ key: String) {
        guard let record = current, record.values[key] == nil else { return }
        record.values[key] = PickerOpenTracer.round((shared.uptime() - record.at) * 1000)
    }

    /// The end of the switch: writes the record.
    func finish(outcome: String, reply: [String: Any] = [:], panelKey: Bool, handedOff: Bool) {
        guard let record = current else { return }
        current = nil
        record.values["reply_ms"] = PickerOpenTracer.round((shared.uptime() - record.at) * 1000)
        record.values["outcome"] = Self.outcomes.contains(outcome) ? outcome : "none"
        record.values["panel_key"] = panelKey
        record.values["handed_off"] = handedOff
        for key in ["prepared_client_used", "served_by_parked_connection", "focus_pending"] {
            if let flag = reply[key] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() { record.values[key] = flag.boolValue }
        }
        // The helper's fixed source names only (`cache`, `joined`, `inline`, ...).
        if let source = reply["client_source"] as? String, (1...24).contains(source.utf8.count),
           source.utf8.allSatisfy({ (97...122).contains($0) || $0 == 95 }) {
            record.values["client_source"] = source
        }
        record.values["timing_ms"] = (reply["timing_ms"] as? [String: Any]).map(PickerOpenTracer.helperStages)
        shared.log.append(Self.keys.map { ($0, record.values[$0]) })
    }
}

/// M-807's alpha probe (`defaults write dev.interdimux.picker RowFadeProbe
/// -bool YES`). After a table update that grew the list, it samples the first
/// inserted row view's `alphaValue` and its layer's presentation opacity, and
/// the same two values of one row view that was already there, as a control:
/// at the first commit after the update (`ms` 0, the first frame submitted),
/// then 16, 33, 100 and 250 ms after the update. `at_ms` is when each sample
/// ran, since a busy main thread delays it; `null` means no such row view (or
/// no presentation layer) existed then. `visible` says whether the panel was
/// ordered in and not hidden by alpha at the first sample taken: a prewarm or
/// late rows after a dismissal update a hidden panel, where AppKit's fade
/// never advances. One `row_fade` record in the open trace's file, with
/// counts and alphas only.
final class PickerRowFadeProbe {
    static let keys = ["v", "event", "t", "build", "fade", "visible", "inserted", "existing", "samples"]
    static let sampleKeys: Set<String> = ["ms", "at_ms", "alpha", "opacity", "control_alpha", "control_opacity"]
    static let delaysMS = [16, 33, 100, 250]

    private weak var table: NSTableView?
    private weak var insertedRow: NSTableRowView?
    private weak var controlRow: NSTableRowView?
    private let existing: Int
    private let startedAt: TimeInterval
    private let uptime: () -> TimeInterval
    private let write: ([(String, Any?)]) -> Void
    private var values: [String: Any]
    private var samples: [Int: [String: Any]] = [:]
    private var written = false

    private init(table: NSTableView, existing: Int, fade: Bool, build: String?,
                 uptime: @escaping () -> TimeInterval, write: @escaping ([(String, Any?)]) -> Void) {
        self.table = table
        self.existing = existing
        self.uptime = uptime
        self.write = write
        startedAt = uptime()
        values = ["v": 1, "event": "row_fade", "t": PickerOpenTracer.timestamp(Date()), "fade": fade,
                  "inserted": max(0, table.numberOfRows - existing), "existing": existing]
        values["build"] = build
    }

    /// Call right after the update that grew `table` from `existing` rows.
    /// The samples hold the probe until the last one writes the record.
    static func start(table: NSTableView, existing: Int, fade: Bool, tracer: PickerOpenTracer) {
        let log = tracer.log
        let probe = PickerRowFadeProbe(table: table, existing: existing, fade: fade, build: tracer.build,
                                       uptime: tracer.uptime, write: { log.append($0) })
        // The update has already made row views for the visible rows; follow
        // those. Rows without one yet are picked at the first sample that finds one.
        probe.resolveRows()
        PickerCommitObserver.next { probe.sample(0) }
        for delay in delaysMS {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { probe.sample(delay) }
        }
    }

    private func sample(_ ms: Int) {
        guard !written else { return }
        resolveRows()
        if values["visible"] == nil { values["visible"] = Self.panelVisible(table?.window) }
        func alpha(_ view: NSView?) -> Any { view.map { PickerOpenTracer.round(Double($0.alphaValue), 3) } ?? NSNull() }
        func opacity(_ view: NSView?) -> Any {
            view?.layer?.presentation().map { PickerOpenTracer.round(Double($0.opacity), 3) } ?? NSNull()
        }
        samples[ms] = ["ms": ms, "at_ms": PickerOpenTracer.round((uptime() - startedAt) * 1000),
                       "alpha": alpha(insertedRow), "opacity": opacity(insertedRow),
                       "control_alpha": alpha(controlRow), "control_opacity": opacity(controlRow)]
        // The last delay writes, even if a busy run loop skipped the commit sample.
        guard ms == Self.delaysMS.last else { return }
        written = true
        values["samples"] = samples.keys.sorted().compactMap { samples[$0] }
        write(Self.keys.map { ($0, values[$0]) })
    }

    /// Ordered in and not hidden by alpha (a switch hides the panel that way).
    /// `isVisible` changes at the order-front itself; `occlusionState` comes
    /// later from the window server, so it could still say hidden at the
    /// first commit of an open, and is not used.
    static func panelVisible(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.isVisible && window.alphaValue > 0
    }

    /// The lowest inserted row and the lowest kept row that have row views.
    private func resolveRows() {
        guard let table, insertedRow == nil || controlRow == nil else { return }
        let count = table.numberOfRows
        var inserted: (row: Int, view: NSTableRowView)?
        var control: (row: Int, view: NSTableRowView)?
        table.enumerateAvailableRowViews { view, row in
            if row >= existing, row < count, row < inserted?.row ?? Int.max { inserted = (row, view) }
            if row < existing, row < count, row < control?.row ?? Int.max { control = (row, view) }
        }
        if insertedRow == nil { insertedRow = inserted?.view }
        if controlRow == nil { controlRow = control?.view }
    }
}

/// Follows each trigger through the controller's hooks. Signposts are always
/// emitted; the file is written only when tracing is enabled for that open.
final class PickerOpenTracer {
    enum Outcome: String {
        case rows, error, directory, busy, dismissed, superseded
        case typedBeforeRows = "typed_before_rows"
        // A repeated press that does not open (M-805's press filter).
        case duplicate
    }

    /// A trigger's arrival at its handler, before any hop to the main queue.
    /// The `Trigger` event and the `Handler` interval start here, because
    /// signposts cannot be backdated: on a cold URL launch the hop waits for
    /// finishLaunching, and that wait belongs inside `Handler` like `open_ms`.
    struct Arrival {
        let at: TimeInterval
        let signpost: OSSignpostID
        let handler: OSSignpostIntervalState
    }

    var log = PickerTraceLog()
    var keyAge = KeyAgeReader()
    /// Sleep-inclusive: idle time must count a closed lid.
    var continuousNow: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var processAgeMS: () -> Double? = PickerOpenTracer.currentProcessAgeMS
    lazy var build: String? = PickerOpenTracer.bundleBuild()
    /// Tests only: every signpost this tracer emits ("event Trigger",
    /// "begin Handler", "end Handler", ...) with its signpost id.
    var signpostObserver: ((_ signpost: String, _ id: UInt64) -> Void)?
    /// Set by a prewarm (M-809) before any trigger: the first open is then
    /// `prewarmed`, not `cold`. Its own `cached_rows` says whether rows were ready.
    var prewarmed = false
    private let enabled: () -> Bool
    private let signposter = OSSignposter(subsystem: "dev.interdimux.picker", category: "open")
    private var current: PickerOpenTrace?
    private var lastTrigger: UInt64?
    private var triggers = 0

    init(enabled: @escaping () -> Bool) {
        self.enabled = enabled
    }

    /// Call at handler entry when the trigger then hops to the main queue.
    /// `at` is the entry time, stamped before the trigger was parsed.
    func arrive(transport: String, origin: String?, at: TimeInterval? = nil) -> Arrival {
        let now = uptime()
        let id = signposter.makeSignpostID()
        signpostObserver?("event Trigger", id.rawValue)
        signposter.emitEvent("Trigger", id: id, "\(transport, privacy: .public) \(origin ?? "none", privacy: .public)")
        return Arrival(at: min(at ?? now, now), signpost: id, handler: beginInterval("Handler", id))
    }

    /// A trigger entry: begins its record, then opens. A refused open is `busy`.
    func trigger(transport: String, surface: String, telemetry: PickerTriggerTelemetry = PickerTriggerTelemetry(),
                 arrival: Arrival? = nil, open: () -> Bool) {
        begin(transport: transport, surface: surface, telemetry: telemetry, arrival: arrival)
        if !open() { finish(.busy) }
    }

    func begin(transport: String, surface: String, telemetry: PickerTriggerTelemetry, arrival: Arrival? = nil) {
        let arrival = arrival ?? arrive(transport: transport, origin: telemetry.origin)
        if let previous = current { supersede(previous) }
        let record = makeRecord(transport: transport, surface: surface, telemetry: telemetry, arrival: arrival)
        triggers += 1
        lastTrigger = record.continuousAt
        current = record
        if record.enabled { sampleKeyAge(record, origin: telemetry.origin) }
    }

    /// A press the filter has already seen (M-805): written on its own as
    /// `duplicate`. It opens nothing and leaves the pending open's record,
    /// the idle clock and the cold/warm state alone.
    func duplicate(transport: String, surface: String, telemetry: PickerTriggerTelemetry, arrival: Arrival) {
        let record = makeRecord(transport: transport, surface: surface, telemetry: telemetry, arrival: arrival)
        record.outcome = Outcome.duplicate.rawValue
        flushIfReady(record)
    }

    private func makeRecord(transport: String, surface: String, telemetry: PickerTriggerTelemetry,
                            arrival: Arrival) -> PickerOpenTrace {
        let start = uptime()
        let handlerAt = min(arrival.at, start)
        let now = continuousNow()
        let processAge = processAgeMS()
        let idle = lastTrigger.map { now >= $0 ? Double(now - $0) / 1e9 : 0 } ?? processAge.map { $0 / 1000 }
        let record = PickerOpenTrace(enabled: enabled(), handlerAt: handlerAt, signpost: arrival.signpost)
        record.continuousAt = now
        let wall = Date(timeIntervalSinceNow: handlerAt - start)
        record.values = [
            "v": 1, "event": "open", "t": Self.timestamp(wall), "surface": surface, "transport": transport,
            "process_state": triggers > 0 ? "warm" : prewarmed ? "prewarmed" : "cold", "long_idle": (idle ?? 0) >= 3600,
        ]
        record.values["build"] = build
        record.values["origin"] = telemetry.origin
        record.values["press"] = telemetry.press
        record.values["lua_ms"] = telemetry.luaMS
        record.values["process_age_ms"] = processAge.map { Self.round($0, 1) }
        record.values["idle_s"] = idle.map { Self.round($0, 1) }
        record.handlerInterval = arrival.handler
        return record
    }

    private func sampleKeyAge(_ record: PickerOpenTrace, origin: String?) {
        record.awaitingKeyRead = true
        keyAge.sample(now: uptime) { [weak self, weak record] age, readAt in
            guard let self, let record, !record.written else { return }
            let result = PickerKeyAge.evaluate(ageSeconds: age, readLagSeconds: readAt - record.handlerAt, origin: origin)
            record.values["key_age_ms"] = result.ageMS.map { Self.round($0) }
            record.values["key_age_note"] = result.note
            record.values["key_read_lag_ms"] = Self.round(result.readLagMS, 3)
            record.awaitingKeyRead = false
            self.flushIfReady(record)
        }
    }

    static let prewarmKeys = ["v", "event", "t", "build", "process_age_ms", "outcome", "ok", "row_count", "collect_ms"]
    /// `rows`: cached rows are ready for the first press; `error`: the helper
    /// could not collect (no local Rex app yet, several apps, Rex down), so the
    /// first press collects; `abandoned`: a press came before the reply.
    static let prewarmOutcomes: Set<String> = ["rows", "error", "abandoned"]

    /// The prewarm's one record (M-809), written when it ends. `startedAt` is
    /// when it began; `collect_ms` runs from the request to the reply.
    func prewarmFinished(startedAt: Date, processAgeMS: Double?, outcome: String, rowCount: Int?, collectMS: Double?) {
        guard enabled() else { return }
        let outcome = Self.prewarmOutcomes.contains(outcome) ? outcome : "error"
        let values: [String: Any?] = [
            "v": 1, "event": "prewarm", "t": Self.timestamp(startedAt), "build": build,
            "process_age_ms": processAgeMS.map { Self.round($0, 1) }, "outcome": outcome, "ok": outcome == "rows",
            "row_count": rowCount, "collect_ms": collectMS.map { Self.round($0) },
        ]
        log.append(Self.prewarmKeys.map { ($0, values[$0] ?? nil) })
    }

    /// The opening request was handed to the helper.
    func sent(request: Int, sentNS: UInt64) {
        guard let record = current, !record.written else { return }
        // An open() with no trigger of its own (the benchmark loop) replaces
        // the pending record instead of joining it.
        guard !record.opened, record.outcome == nil else { supersede(record); return }
        record.requestID = request
        record.sentNS = sentNS
        record.replyInterval = beginInterval("HelperReply", record.signpost)
    }

    /// The end of a successful open(): the frame is ordered and the request out.
    func opened(cachedRows: Bool, panelIsKey: @escaping () -> Bool) {
        guard let record = current, !record.written else { return }
        guard !record.opened, record.outcome == nil else { supersede(record); return }
        record.opened = true
        record.values["open_ms"] = Self.round((uptime() - record.handlerAt) * 1000)
        record.values["cached_rows"] = cachedRows
        end(&record.handlerInterval, "Handler", record.signpost)
        record.awaitingFirstCommit = true
        record.firstCommitInterval = beginInterval("FirstCommit", record.signpost)
        PickerCommitObserver.next { [weak self, weak record] in
            guard let self, let record, !record.written else { return }
            record.values["frame_ms"] = Self.round((self.uptime() - record.handlerAt) * 1000)
            record.values["panel_key"] = panelIsKey()
            self.end(&record.firstCommitInterval, "FirstCommit", record.signpost)
            record.awaitingFirstCommit = false
            self.flushIfReady(record)
        }
    }

    /// Any helper message, at the top of receive(); only the opening reply counts.
    func reply(id: Int, message: [String: Any]) {
        guard let record = current, !record.written, !record.replied, record.outcome == nil,
              let request = record.requestID, request == id else { return }
        record.replied = true
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let sent = record.sentNS {
            record.values["round_trip_ms"] = Self.round(Self.milliseconds(from: sent, to: now))
            if let rx = (message["imux_rx_ns"] as? NSNumber)?.uint64Value, rx >= sent {
                record.values["rx_ms"] = Self.round(Self.milliseconds(from: sent, to: rx))
            }
        }
        record.values["queued_ms"] = (message["queued_ms"] as? NSNumber).map { Self.round($0.doubleValue) }
        record.values["helper_elapsed_ms"] = (message["elapsed_ms"] as? NSNumber).map { Self.round($0.doubleValue) }
        record.values["helper"] = (message["open_timing_ms"] as? [String: Any]).map(Self.helperStages)
        record.values["reply_bytes"] = (message["imux_rx_bytes"] as? NSNumber)?.intValue
        record.values["row_count"] = (message["rows"] as? [Any])?.count
        end(&record.replyInterval, "HelperReply", record.signpost)
    }

    /// The opening reply's rows, counts and status are applied. The next
    /// commit finishes the record as `rows`.
    func rowsApplied(reply id: Int, changed: Bool) {
        guard let record = current, !record.written, record.replied, record.outcome == nil, !record.rowsArmed,
              record.requestID == id else { return }
        record.rowsArmed = true
        record.values["rows_changed"] = changed
        record.rowsInterval = beginInterval("RowsCommit", record.signpost)
        PickerCommitObserver.next { [weak self, weak record] in
            guard let self, let record, !record.written else { return }
            record.values["rows_ms"] = Self.round((self.uptime() - record.handlerAt) * 1000)
            self.end(&record.rowsInterval, "RowsCommit", record.signpost)
            if record.outcome == nil { record.outcome = Outcome.rows.rawValue }
            self.flushIfReady(record)
        }
    }

    /// Ends the pending record early. With `reply`, only for that opening reply.
    func finish(_ outcome: Outcome, reply id: Int? = nil) {
        guard let record = current, !record.written, record.outcome == nil, !record.rowsArmed else { return }
        if let id { guard record.replied, record.requestID == id else { return } }
        record.outcome = outcome.rawValue
        flushIfReady(record)
    }

    private func supersede(_ record: PickerOpenTrace) {
        if record.outcome == nil { record.outcome = Outcome.superseded.rawValue }
        flushIfReady(record, force: true)
    }

    private func flushIfReady(_ record: PickerOpenTrace, force: Bool = false) {
        guard !record.written, record.outcome != nil,
              force || !record.awaitingFirstCommit && !record.awaitingKeyRead else { return }
        record.written = true
        end(&record.handlerInterval, "Handler", record.signpost)
        end(&record.firstCommitInterval, "FirstCommit", record.signpost)
        end(&record.replyInterval, "HelperReply", record.signpost)
        end(&record.rowsInterval, "RowsCommit", record.signpost)
        if current === record { current = nil }
        if record.enabled { log.append(record.fields) }
    }

    private func beginInterval(_ name: StaticString, _ id: OSSignpostID) -> OSSignpostIntervalState {
        signpostObserver?("begin \(name)", id.rawValue)
        return signposter.beginInterval(name, id: id)
    }

    private func end(_ interval: inout OSSignpostIntervalState?, _ name: StaticString, _ id: OSSignpostID) {
        guard let state = interval else { return }
        interval = nil
        signpostObserver?("end \(name)", id.rawValue)
        signposter.endInterval(name, state)
    }

    /// The helper's enum stages (M-813: how the collection was served). Their
    /// values are the helper's own fixed names, never Rex data.
    static let helperEnumStages: Set<String> = ["connection", "connection_fallback"]

    /// Only numeric and boolean stages, under short lowercase names, plus the
    /// enum stages above when their value is a short lowercase token.
    static func helperStages(_ stages: [String: Any]) -> [String: Any] {
        let token = { (text: String) in
            (1...40).contains(text.utf8.count) && text.utf8.allSatisfy({ (97...122).contains($0) || $0 == 95 })
        }
        var kept: [String: Any] = [:]
        for (key, value) in stages where token(key) {
            if helperEnumStages.contains(key) {
                if let text = value as? String, text.utf8.count <= 24, token(text) { kept[key] = text }
                continue
            }
            guard let number = value as? NSNumber else { continue }
            if CFGetTypeID(number) == CFBooleanGetTypeID() { kept[key] = number.boolValue }
            else if number.doubleValue.isFinite { kept[key] = round(number.doubleValue) }
        }
        return kept
    }

    static func milliseconds(from start: UInt64, to end: UInt64) -> Double {
        end >= start ? Double(end - start) / 1e6 : 0
    }

    static func round(_ value: Double, _ places: Int = 2) -> Double {
        let scale = places == 1 ? 10.0 : places == 3 ? 1000.0 : 100.0
        return (value * scale).rounded() / scale
    }

    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func timestamp(_ date: Date) -> String { formatter.string(from: date) }

    /// Since the kernel started this process, so it covers the time before
    /// `main` too. Wall clock, so it includes sleep.
    static func currentProcessAgeMS() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        var now = timeval()
        gettimeofday(&now, nil)
        let age = Double(now.tv_sec - start.tv_sec) * 1000 + Double(now.tv_usec - start.tv_usec) / 1000
        return age >= 0 ? age : nil
    }

    /// The UTC build id `build.sh` writes into the bundle's build stamp.
    static func bundleBuild(_ bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "build-stamp", withExtension: nil),
              let data = try? Data(contentsOf: url), data.count <= 64,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              validBuild(text) else { return nil }
        return text
    }

    /// `YYYYMMDDTHHMMSSZ`.
    static func validBuild(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == 16, bytes[8] == 84, bytes[15] == 90 else { return false }
        return (bytes[0..<8] + bytes[9..<15]).allSatisfy { (48...57).contains($0) }
    }
}
