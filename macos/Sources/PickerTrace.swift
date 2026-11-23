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

    static var standard: PickerSettings {
        PickerSettings(traceEnabled: { UserDefaults.standard.bool(forKey: "Trace") })
    }

    /// Benchmark, capture and fixture runs never trace.
    static func allowsTrace(_ arguments: [String]) -> Bool {
        !arguments.contains { ["--benchmark-output", "--benchmark-open-output", "--capture", "--fixture"].contains($0) }
    }
}

/// Telemetry the Rex action appends after the trigger's context keys. A value
/// that fails its strict format is dropped; the trigger itself still opens.
struct PickerTriggerTelemetry: Equatable {
    var origin: String?
    var press: String?
    var luaMS: Double?

    static let origins: Set<String> = ["key", "palette", "cli", "other"]

    init(origin: String? = nil, press: String? = nil, luaMS: Double? = nil) {
        self.origin = origin
        self.press = press
        self.luaMS = luaMS
    }

    init(queryItems: [URLQueryItem]) {
        // A repeated key is ambiguous, so it counts as invalid.
        func single(_ name: String) -> String? {
            let values = queryItems.filter { $0.name == name }
            return values.count == 1 ? values[0].value : nil
        }
        if let value = single("origin"), Self.origins.contains(value) { origin = value }
        if let value = single("press"), Self.validPress(value) { press = value }
        if let value = single("lua_ms") { luaMS = Self.luaMS(value) }
    }

    private static func digits(_ text: Substring, _ range: ClosedRange<Int>, hex: Bool = false) -> Bool {
        range.contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) || hex && (97...102).contains($0) }
    }

    /// `<load token>-<n>`: `^[0-9a-f]{1,24}-[0-9]{1,9}$`.
    static func validPress(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 2 && digits(parts[0], 1...24, hex: true) && digits(parts[1], 1...9)
    }

    /// A plain decimal in [0, 10000).
    static func luaMS(_ value: String) -> Double? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), digits(parts[0], 1...5),
              parts.count == 1 || digits(parts[1], 1...6),
              let milliseconds = Double(value), milliseconds >= 0, milliseconds < 10_000 else { return nil }
        return milliseconds
    }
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
/// (`open` here; `prewarm`, `row_fade` and `switch` later). Each record is a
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

/// Follows each trigger through the controller's hooks. Signposts are always
/// emitted; the file is written only when tracing is enabled for that open.
final class PickerOpenTracer {
    enum Outcome: String {
        case rows, error, directory, busy, dismissed, superseded
        case typedBeforeRows = "typed_before_rows"
        // Part of the record format, written by M-805's press filter (a
        // repeated press that does not open). Nothing in M-802 produces it.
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
        let start = uptime()
        let handlerAt = min(arrival.at, start)
        if let previous = current { supersede(previous) }
        let now = continuousNow()
        let processAge = processAgeMS()
        let idle = lastTrigger.map { now >= $0 ? Double(now - $0) / 1e9 : 0 } ?? processAge.map { $0 / 1000 }
        let first = triggers == 0
        triggers += 1
        lastTrigger = now
        let record = PickerOpenTrace(enabled: enabled(), handlerAt: handlerAt, signpost: arrival.signpost)
        let wall = Date(timeIntervalSinceNow: handlerAt - start)
        record.values = [
            "v": 1, "event": "open", "t": Self.timestamp(wall), "surface": surface, "transport": transport,
            "process_state": first ? "cold" : "warm", "long_idle": (idle ?? 0) >= 3600,
        ]
        record.values["build"] = build
        record.values["origin"] = telemetry.origin
        record.values["press"] = telemetry.press
        record.values["lua_ms"] = telemetry.luaMS
        record.values["process_age_ms"] = processAge.map { Self.round($0, 1) }
        record.values["idle_s"] = idle.map { Self.round($0, 1) }
        record.handlerInterval = arrival.handler
        current = record
        if record.enabled { sampleKeyAge(record, origin: telemetry.origin) }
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

    /// Only numeric and boolean stages, under short lowercase names.
    static func helperStages(_ stages: [String: Any]) -> [String: Any] {
        var kept: [String: Any] = [:]
        for (key, value) in stages where (1...40).contains(key.utf8.count)
            && key.utf8.allSatisfy({ (97...122).contains($0) || $0 == 95 }) {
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
