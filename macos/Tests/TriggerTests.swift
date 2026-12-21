import Darwin
import Foundation

// PickerTrigger.swift on its own: the shared parser, the press filter, the
// socket location and the listener end to end. Every socket lives under a
// short /tmp directory made for this run; nothing touches the real ~/Library.

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}

/// The Apple Event parser at bc7c61a (main.swift:248-257), kept to prove the
/// shared parser accepts and builds exactly the same context.
private func previousParse(_ value: String) -> (dashboard: Bool, context: [String: String])? {
    guard value.utf8.count <= 16 * 1024,
          let url = URLComponents(string: value), url.scheme == "interdimux-picker",
          ["open", "dashboard"].contains(url.host ?? "") else { return nil }
    var supplied: [String: String] = [:]
    for item in url.queryItems ?? [] where ["client_id", "session_id", "window_id", "block_id",
        "origin_server", "origin_session_id", "origin_window_id", "origin_block_id"].contains(item.name) {
        if let value = item.value, !value.isEmpty { supplied[item.name] = value }
    }
    return (url.host == "dashboard", supplied)
}

/// rex_macos.lua's `encode`: everything but `A-Za-z0-9._~-` as %XX.
private func luaEncode(_ text: String) -> String {
    text.utf8.map { byte -> String in
        let scalar = Unicode.Scalar(byte)
        if (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || ".-_~".unicodeScalars.contains(scalar) {
            return String(Character(scalar))
        }
        return String(format: "%%%02X", byte)
    }.joined()
}

private let now = { ProcessInfo.processInfo.systemUptime }

/// A blocking client on a background thread. The main thread spins its run
/// loop meanwhile, so the listener's main-queue deliveries run.
private final class Client {
    struct Result {
        var reply: [UInt8] = []
        var closedAfter: TimeInterval?
        var connected = false
    }

    static func connect(_ path: String) -> Int32 {
        guard var address = PickerTriggerListener.address(path) else { return -1 }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return -1 }
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            close(descriptor)
            return -1
        }
        return descriptor
    }

    static func send(_ descriptor: Int32, _ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            if written <= 0 { return }
            offset += written
        }
    }

    /// Reads until EOF or an error, at most `timeout`, from `start`.
    static func drain(_ descriptor: Int32, from start: TimeInterval, timeout: TimeInterval, into result: inout Result) {
        var buffer = [UInt8](repeating: 0, count: 256)
        while now() - start < timeout {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 20) > 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count <= 0 {
                result.closedAfter = now() - start
                return
            }
            result.reply += buffer[..<count]
        }
    }

    /// Runs `script` on a connected socket, then reads the reply until the
    /// listener closes. Waits on the main run loop throughout.
    static func exchange(_ path: String, timeout: TimeInterval = 2,
                         _ script: @escaping (_ descriptor: Int32, _ start: TimeInterval, _ result: inout Result) -> Void) -> Result {
        let lock = NSLock()
        var shared = Result()
        var finished = false
        DispatchQueue.global().async {
            var result = Result()
            let descriptor = connect(path)
            if descriptor >= 0 {
                result.connected = true
                let start = now()
                script(descriptor, start, &result)
                if result.closedAfter == nil { drain(descriptor, from: start, timeout: timeout, into: &result) }
                close(descriptor)
            }
            lock.lock(); shared = result; finished = true; lock.unlock()
        }
        let end = Date().addingTimeInterval(timeout + 2)
        while Date() < end {
            lock.lock(); let done = finished; lock.unlock()
            if done { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        // Main-queue deliveries queued just before the ack.
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        lock.lock(); defer { lock.unlock() }
        return shared
    }

    static func line(_ path: String, _ text: String) -> Result {
        exchange(path) { descriptor, _, _ in send(descriptor, Array((text + "\n").utf8)) }
    }
}

/// A socket file with no listener behind it, as a crashed picker leaves.
private func staleSocket(_ path: String) throws {
    guard var address = PickerTriggerListener.address(path) else { throw TestFailure(description: "Bad path \(path)") }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    close(descriptor)
    try check(bound == 0, "Could not make a stale socket at \(path)")
}

private func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func mode(_ path: String) -> mode_t {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_mode & 0o777 : 0
}

@main
struct TriggerTests {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let arguments = CommandLine.arguments
        if arguments.count == 5, arguments[1] == "--listen" { serve(home: arguments[2], bundle: arguments[3], output: arguments[4]) }
        var template = Array("/tmp/imux-trigger-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else {
            FileHandle.standardError.write(Data("Cannot create a test directory\n".utf8))
            exit(1)
        }
        let root = String(cString: made)
        defer { try? FileManager.default.removeItem(atPath: root) }
        do {
            try parsing()
            try pressFilter()
            try location(root)
            try listener(root)
            print("Trigger checks passed: parser parity with the Apple Event handler, limits and telemetry, press filter, socket naming, directory and length rules, listener delivery and acks, late and dripping writers, invalid/oversized/unterminated lines, stale replacement, sweep (symlinks kept), sweeps racing a start-up or a replacement, no takeover, owned unlink, peer uid enforced by the listener")
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            try? FileManager.default.removeItem(atPath: root)
            exit(1)
        }
    }

    /// `--listen HOME BUNDLE OUTPUT`: the real listener on the bundle's socket
    /// under HOME, for test_trigger.py's run against `imux macos-poke`. Prints
    /// the socket path once listening, appends one JSON line per delivery to
    /// OUTPUT, and on SIGTERM stops (removing its socket) and exits 0.
    private static func serve(home: String, bundle: String, output: String) -> Never {
        guard let path = PickerSocketLocation.path(home: home, bundlePath: bundle, create: true),
              FileManager.default.createFile(atPath: output, contents: nil),
              let file = FileHandle(forWritingAtPath: output) else { exit(3) }
        let listener = PickerTriggerListener(path: path) { trigger, _ in
            let record: [String: Any] = ["host": trigger.host.rawValue, "transport": trigger.transport.rawValue,
                                         "context": trigger.context, "press": trigger.telemetry.press ?? ""]
            guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { exit(5) }
            file.write(data + Data("\n".utf8))
        }
        guard listener.start() else { exit(4) }
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler {
            listener.stop()
            exit(0)
        }
        terminate.resume()
        print(path)
        fflush(stdout)
        withExtendedLifetime(terminate) { dispatchMain() }
    }

    private static func parsing() throws {
        let hostile = "session:a & b/é?$(touch nope)#fragment'\"+%東京"
        let hostileBlock = "block:[]'\"&é"
        let telemetry = "&origin=key&press=6741f2a3c-17&lua_ms=0.84"
        var urls: [String] = []
        for host in ["open", "dashboard"] {
            let local = "interdimux-picker://\(host)?client_id=app&session_id=session&window_id=exact-window&block_id=origin-pane"
            let encoded = "interdimux-picker://\(host)?client_id=app&session_id=\(luaEncode(hostile))"
                + "&window_id=\(luaEncode("window:+/東京"))&block_id=\(luaEncode(hostileBlock))"
            let remote = "interdimux-picker://\(host)?client_id=app&origin_server=dev%20%26%20build"
                + "&origin_session_id=session%3Aremote&origin_block_id=block%3A%2F%C3%A9"
            let remoteTab = remote + "&origin_window_id=window%3Aremote%20tab"
            let palette = "interdimux-picker://\(host)?client_id=app&origin_server=build&origin_session_id=session%3Aremote"
            // open.sh: urlencode(context, quote_via=quote, safe="").
            let launcher = "interdimux-picker://\(host)?client_id=client%3Alocal&session_id=session%3Amine"
                + "&window_id=window%3Amine&block_id=block%3Amine"
            let bare = "interdimux-picker://\(host)?client_id=client%3Alocal"
            for url in [local, encoded, remote, remoteTab, palette, launcher, bare] { urls += [url, url + telemetry] }
            // Foundation accepts raw control characters; the old handler did too.
            urls += ["interdimux-picker://\(host)", "interdimux-picker://\(host)?",
                     "interdimux-picker://\(host)?client_id=&session_id=s&unknown=1&client_id=second",
                     "interdimux-picker://\(host)?client_id=app\n", "interdimux-picker://\(host)?client_id=a\rb"]
        }
        for url in urls {
            guard let old = previousParse(url) else { throw TestFailure(description: "The old parser rejected \(url)") }
            for transport in [PickerTrigger.Transport.appleEvent, .socket] {
                guard let trigger = PickerTrigger.parse(url, transport: transport) else {
                    throw TestFailure(description: "The shared parser rejected \(url)")
                }
                try check(trigger.context == old.context && (trigger.host == .dashboard) == old.dashboard
                          && trigger.transport == transport, "Parsed differently from the Apple Event handler: \(url) \(trigger)")
            }
        }
        let decoded = PickerTrigger.parse(urls[2], transport: .socket)
        try check(decoded?.context == ["client_id": "app", "session_id": hostile, "window_id": "window:+/東京",
                                       "block_id": hostileBlock], "Hostile values did not round-trip: \(String(describing: decoded))")
        try check(PickerTrigger.parse(urls[1], transport: .socket)?.telemetry
                  == PickerTriggerTelemetry(origin: "key", press: "6741f2a3c-17", luaMS: 0.84), "Telemetry was not parsed")
        let ignored = PickerTrigger.parse("interdimux-picker://open?client_id=app&session_id=&evil=1&origin=evil&press=ZZ-1&lua_ms=-1",
                                          transport: .socket)
        try check(ignored?.context == ["client_id": "app"] && ignored?.telemetry == PickerTriggerTelemetry(),
                  "Unknown keys, empty values and hostile telemetry must be dropped, not refuse the trigger")

        // A trigger can navigate to a tool, never fill in or submit an action.
        for transport in [PickerTrigger.Transport.appleEvent, .socket] {
            for name in ["schedule", "jobs", "health", "rename", "close", "swap", "zoom", "send", "attention", "projects"] {
                let url = "interdimux-picker://\(name)?client_id=app&target_id=1&value=hello&when=now&confirm=true"
                let trigger = PickerTrigger.parse(url, transport: transport)
                try check(trigger?.host.rawValue == name && trigger?.context == ["client_id": "app"],
                          "Tool URLs are for navigation only: \(name)")
            }
        }
        for rejected in ["https://open?client_id=app", "interdimux://open?client_id=app", "interdimux-picker://quit",
                         "interdimux-picker://cancel-job", "interdimux-picker://job-output",
                         "interdimux-picker://PREWARM", "interdimux-picker://OPEN?client_id=app", "interdimux-picker:open",
                         "", "not a url"] {
            try check(previousParse(rejected) == nil && PickerTrigger.parse(rejected, transport: .socket) == nil,
                      "Must be rejected by both parsers: \(rejected.debugDescription)")
        }
        // M-809: the config-load prewarm is a host of its own on both transports.
        // The old parser rejected it, so an older picker ignores it.
        for transport in [PickerTrigger.Transport.appleEvent, .socket] {
            let names = #"["dev & build","東京"]"#
            let withHosts = PickerTrigger.parse(urls[0] + "&app_servers=" + luaEncode(names) + telemetry, transport: transport)
            try check(withHosts?.context["app_servers"] == names && withHosts?.telemetry.origin == "key",
                      "The app's server labels must reach the helper intact on both transports")
            let prewarm = PickerTrigger.parse("interdimux-picker://prewarm", transport: transport)
            try check(previousParse("interdimux-picker://prewarm") == nil && prewarm?.host == .prewarm
                      && prewarm?.context == [:] && prewarm?.telemetry == PickerTriggerTelemetry() && prewarm?.transport == transport,
                      "The prewarm trigger must parse on every transport: \(String(describing: prewarm))")
        }
        let prefix = "interdimux-picker://open?client_id=app&pad="
        let atLimit = prefix + String(repeating: "x", count: PickerTrigger.limit - prefix.utf8.count)
        try check(atLimit.utf8.count == 16 * 1024 && PickerTrigger.parse(atLimit, transport: .socket) != nil,
                  "A 16 KiB trigger must be accepted")
        try check(PickerTrigger.parse(atLimit + "x", transport: .socket) == nil && previousParse(atLimit + "x") == nil,
                  "A trigger over 16 KiB must be rejected")
    }

    private static func pressFilter() throws {
        var filter = PickerPressFilter()
        try check(filter.admit(press: "a-1", at: 100) && !filter.admit(press: "a-1", at: 109.9),
                  "A repeat within 10 s must be dropped")
        try check(filter.admit(press: "a-1", at: 110), "A repeat after 10 s must be admitted")
        try check(filter.admit(press: "a-2", at: 110) && !filter.admit(press: "a-2", at: 110), "Each press is remembered")
        for _ in 0..<5 { try check(filter.admit(press: nil, at: 110), "A trigger without a press is always admitted") }
        for index in 0..<40 { _ = filter.admit(press: "b-\(index)", at: 111) }
        try check(!filter.admit(press: "b-39", at: 111) && !filter.admit(press: "b-8", at: 111),
                  "The last 32 presses must be remembered")
        try check(filter.admit(press: "b-7", at: 111), "Only the last 32 presses are remembered")
    }

    private static func location(_ root: String) throws {
        let bundle = root + "/Bundle.app"
        try FileManager.default.createDirectory(atPath: bundle, withIntermediateDirectories: true)
        let attributes = try FileManager.default.attributesOfItem(atPath: bundle)
        guard let device = (attributes[.systemNumber] as? NSNumber)?.int32Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
            throw TestFailure(description: "No device or inode for the test bundle")
        }
        let expected = "picker-\(String(UInt32(bitPattern: device), radix: 16))-\(String(inode, radix: 16)).sock"
        try check(PickerSocketLocation.socketName(bundlePath: bundle) == expected,
                  "Socket name \(String(describing: PickerSocketLocation.socketName(bundlePath: bundle))) != \(expected)")
        try check(PickerSocketLocation.isSocketName(expected), "The derived name must match the sweep's pattern")
        try FileManager.default.createSymbolicLink(atPath: root + "/Linked.app", withDestinationPath: bundle)
        try check(PickerSocketLocation.socketName(bundlePath: root + "/Linked.app") == expected,
                  "A symlinked bundle must name the same socket")
        try check(PickerSocketLocation.socketName(bundlePath: root + "/Missing.app") == nil, "A missing bundle names no socket")
        for (name, valid) in [("picker-1-2.sock", true), ("picker-1000004-1a2b3c4d.sock", true),
                              ("picker-ffffffff-ffffffffffffffff.sock", true), ("picker-ABC-1.sock", false),
                              ("picker-123456789-1.sock", false), ("picker-1-12345678901234567.sock", false),
                              ("picker--1.sock", false), ("picker-1-.sock", false), ("picker-1-2-3.sock", false),
                              ("other.sock", false), ("picker-1-2.sock.bak", false), ("picker-1-2.sockx", false)] {
            try check(PickerSocketLocation.isSocketName(name) == valid, "Socket name pattern wrong for \(name)")
        }

        // The directory: created 0700 on both levels, then required to be a
        // private real directory of this user.
        func makeHome(_ name: String) throws -> String {
            let home = root + "/" + name
            try FileManager.default.createDirectory(atPath: home + "/Library/Application Support", withIntermediateDirectories: true)
            return home
        }
        let home = try makeHome("h")
        let run = PickerSocketLocation.directory(home: home)
        try check(run == home + "/Library/Application Support/interdimux/run", "Unexpected socket directory \(run)")
        try check(PickerSocketLocation.path(home: home, bundlePath: bundle) == nil && !exists(run),
                  "Only the listener may create the directory")
        try check(PickerSocketLocation.path(home: home, bundlePath: bundle, create: true) == run + "/" + expected,
                  "The listener's path is wrong")
        try check(mode(run) == 0o700 && mode((run as NSString).deletingLastPathComponent) == 0o700,
                  "Both directory levels must be 0700")
        try check(PickerSocketLocation.path(home: home, bundlePath: bundle) == run + "/" + expected,
                  "The sender's path must match the listener's")
        let open = try makeHome("o")
        try FileManager.default.createDirectory(atPath: PickerSocketLocation.directory(home: open), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try check(PickerSocketLocation.path(home: open, bundlePath: bundle, create: true) == nil
                  && mode(PickerSocketLocation.directory(home: open)) == 0o755,
                  "A directory open to others must be refused and left alone")
        let linked = try makeHome("l")
        let target = root + "/private-run"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(atPath: linked + "/Library/Application Support/interdimux", withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(atPath: PickerSocketLocation.directory(home: linked), withDestinationPath: target)
        try check(PickerSocketLocation.path(home: linked, bundlePath: bundle, create: true) == nil
                  && PickerSocketLocation.path(home: linked, bundlePath: bundle) == nil, "A symlinked directory must be refused")
        try check(PickerSocketLocation.path(home: root + "/absent", bundlePath: bundle, create: true) == nil,
                  "A home without Application Support must give no path")

        // sun_path holds 103 bytes and the NUL.
        let fixed = "/Library/Application Support/interdimux/run/".utf8.count + expected.utf8.count
        let padding = 103 - fixed - (root + "/").utf8.count
        try check(padding > 1, "The test directory is too long for the length checks")
        let fits = try makeHome(String(repeating: "f", count: padding))
        let fitting = PickerSocketLocation.path(home: fits, bundlePath: bundle, create: true)
        try check(fitting?.utf8.count == 103, "A 103-byte path must be accepted: \(String(describing: fitting))")
        let long = try makeHome(String(repeating: "g", count: padding + 1))
        try check(PickerSocketLocation.path(home: long, bundlePath: bundle, create: true) == nil,
                  "A 104-byte path must be refused")
        let tooLong = PickerSocketLocation.directory(home: long) + "/" + expected
        try check(tooLong.utf8.count == 104 && !PickerTriggerListener(path: tooLong) { _, _ in }.start() && !exists(tooLong),
                  "The listener must refuse a path over 103 bytes")

        try check(PickerSocketLocation.home(environment: ["HOME": "/Users/someone"]) == "/Users/someone",
                  "HOME must be used when set")
        let fallback = PickerSocketLocation.home(environment: ["HOME": ""])
        try check(fallback.hasPrefix("/") && fallback == PickerSocketLocation.home(environment: [:]),
                  "An empty HOME must fall back to the user's home: \(fallback)")

        try check(PeerCheck.allows(peerUID: 501, ownUID: 501) && !PeerCheck.allows(peerUID: 502, ownUID: 501)
                  && !PeerCheck.allows(peerUID: 0, ownUID: 501), "Only this user's processes may trigger")
    }

    private static func listener(_ root: String) throws {
        let run = root + "/run"
        try check(mkdir(run, 0o700) == 0, "Cannot create the socket directory")
        final class Deliveries {
            var triggers: [(trigger: PickerTrigger, arrivedAt: TimeInterval, main: Bool)] = []
        }
        let deliveries = Deliveries()
        func make(_ name: String) -> PickerTriggerListener {
            PickerTriggerListener(path: run + "/" + name) { trigger, arrivedAt in
                deliveries.triggers.append((trigger: trigger, arrivedAt: arrivedAt, main: Thread.isMainThread))
            }
        }
        func reply(_ result: Client.Result) -> String { String(decoding: result.reply, as: UTF8.self) }

        // A stale socket at its own path is replaced.
        let own = run + "/picker-a-b.sock"
        try staleSocket(own)
        // The sweep's fixtures: a stale and a live picker socket, a stale
        // socket with another name, a regular file named like a socket, and
        // a symlink named like one to a stale socket elsewhere (connect
        // follows it and is refused, so only the lstat check keeps it).
        try staleSocket(run + "/picker-1-2.sock")
        try staleSocket(run + "/other.sock")
        try Data().write(to: URL(fileURLWithPath: run + "/picker-5-6.sock"))
        try staleSocket(root + "/elsewhere.sock")
        try check(symlink(root + "/elsewhere.sock", run + "/picker-7-8.sock") == 0, "Cannot create the symlink fixture")
        let live = make("picker-3-4.sock")
        try check(live.start(), "The second listener did not start")
        let listener = make("picker-a-b.sock")
        try check(listener.start(), "A stale socket file at the listener's own path must be replaced")
        listener.drain()
        live.drain()
        try check(mode(own) == 0o600, "The socket must be 0600, got \(String(mode(own), radix: 8))")
        try check(!exists(run + "/picker-1-2.sock"), "The sweep kept a stale picker socket")
        try check(exists(run + "/picker-3-4.sock") && exists(run + "/other.sock") && exists(run + "/picker-5-6.sock"),
                  "The sweep removed a live socket, another name or a regular file")
        try check(exists(run + "/picker-7-8.sock") && exists(root + "/elsewhere.sock"),
                  "The sweep removed a symlink named like a picker socket, or its target")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        try check(deliveries.triggers.isEmpty, "The sweep's probe of a live listener delivered something")
        try check(reply(Client.line(run + "/picker-3-4.sock", "interdimux-picker://open?client_id=live")) == "ok\n"
                  && deliveries.triggers.last?.trigger.context == ["client_id": "live"],
                  "The live listener stopped answering after the sweep")
        deliveries.triggers.removeAll()

        // A valid line written at once: delivered on the main queue, acked ok.
        let url = "interdimux-picker://dashboard?client_id=client%3Aapp&session_id=s&origin=key&press=1a-2&lua_ms=0.5"
        let before = now()
        var result = Client.line(own, url)
        try check(result.connected && reply(result) == "ok\n" && result.closedAfter != nil, "A valid line must be acked ok: \(reply(result))")
        try check(deliveries.triggers.count == 1 && deliveries.triggers[0].main
                  && deliveries.triggers[0].trigger == PickerTrigger.parse(url, transport: .socket)
                  && deliveries.triggers[0].trigger.transport == .socket && deliveries.triggers[0].trigger.host == .dashboard,
                  "A valid line must be delivered once, on the main queue, as a socket trigger")
        try check(deliveries.triggers[0].arrivedAt >= before && deliveries.triggers[0].arrivedAt <= now(),
                  "The arrival time must be stamped when the line completed")
        deliveries.triggers.removeAll()

        // A client that connects, waits, then writes (the accepted fd starts
        // non-blocking on Darwin; a read before the write must not drop it).
        result = Client.exchange(own) { descriptor, _, _ in
            Thread.sleep(forTimeInterval: 0.05)
            Client.send(descriptor, Array("interdimux-picker://open?client_id=late\n".utf8))
        }
        try check(reply(result) == "ok\n" && deliveries.triggers.map(\.trigger.context) == [["client_id": "late"]],
                  "A writer that waits 50 ms must still be delivered and acked")
        deliveries.triggers.removeAll()

        // A line split across two writes is reassembled.
        result = Client.exchange(own) { descriptor, _, _ in
            Client.send(descriptor, Array("interdimux-picker://open?client".utf8))
            Thread.sleep(forTimeInterval: 0.03)
            Client.send(descriptor, Array("_id=split\nignored".utf8))
        }
        try check(reply(result) == "ok\n" && deliveries.triggers.map(\.trigger.context) == [["client_id": "split"]],
                  "A line split across writes must be delivered once, ignoring bytes after the newline")
        deliveries.triggers.removeAll()

        // A writer dripping one byte every 100 ms is cut off at the 250 ms deadline.
        result = Client.exchange(own) { descriptor, start, result in
            for byte in Array("interdimux-picker://open?client_id=drip\n".utf8) {
                Client.send(descriptor, [byte])
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                if poll(&poller, 1, 100) > 0 {
                    var buffer = [UInt8](repeating: 0, count: 16)
                    let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                    if count <= 0 {
                        result.closedAfter = now() - start
                        return
                    }
                    result.reply += buffer[..<count]
                }
            }
        }
        try check(result.reply.isEmpty && deliveries.triggers.isEmpty, "A dripping writer must get no reply and no delivery")
        try check((0.2...0.6).contains(result.closedAfter ?? -1),
                  "A dripping writer must be closed at about 250 ms, not \(String(describing: result.closedAfter))")

        // A prewarm line is delivered like any trigger; the controller decides.
        result = Client.line(own, "interdimux-picker://prewarm")
        try check(reply(result) == "ok\n" && deliveries.triggers.count == 1 && deliveries.triggers[0].trigger.host == .prewarm,
                  "A prewarm line must be acked and delivered")
        deliveries.triggers.removeAll()

        // An invalid line is answered no and never delivered.
        for invalid in ["https://example.com/", "interdimux-picker://quit", "interdimux-picker://PREWARM?client_id=a"] {
            result = Client.line(own, invalid)
            try check(reply(result) == "no\n" && deliveries.triggers.isEmpty, "An invalid line must be answered no: \(invalid)")
        }

        // Oversized, unterminated or non-UTF-8 lines: closed, no reply, no delivery.
        let prefix = "interdimux-picker://open?client_id=big&pad="
        let atLimit = prefix + String(repeating: "x", count: PickerTrigger.limit - prefix.utf8.count)
        result = Client.line(own, atLimit)
        try check(reply(result) == "ok\n" && deliveries.triggers.map(\.trigger.context) == [["client_id": "big"]],
                  "A 16 KiB line must still be accepted")
        deliveries.triggers.removeAll()
        result = Client.line(own, atLimit + "x")
        try check(result.reply.isEmpty && result.closedAfter != nil && deliveries.triggers.isEmpty,
                  "A line over 16 KiB must be closed without a reply")
        result = Client.exchange(own) { descriptor, _, _ in
            Client.send(descriptor, Array("interdimux-picker://open?client_id=unterminated".utf8))
            shutdown(descriptor, SHUT_WR)
        }
        try check(result.reply.isEmpty && result.closedAfter != nil && deliveries.triggers.isEmpty,
                  "A line without a newline must be closed without a reply")
        result = Client.exchange(own) { descriptor, _, _ in Client.send(descriptor, [0xff, 0xfe, 0x0a]) }
        try check(result.reply.isEmpty && result.closedAfter != nil && deliveries.triggers.isEmpty,
                  "Invalid UTF-8 must be closed without a reply")

        // A second listener on a live path does not take over.
        let rival = make("picker-a-b.sock")
        try check(!rival.start(), "A second listener took over a live socket")
        try check(reply(Client.line(own, "interdimux-picker://open?client_id=still")) == "ok\n"
                  && deliveries.triggers.map(\.trigger.context) == [["client_id": "still"]],
                  "The first listener must keep its socket")
        deliveries.triggers.removeAll()

        // Another build's sweep while a listener is bound but not yet
        // listening: the socket refuses connections then, so it must not be
        // at its final name yet, or the sweep would unlink it.
        let starting = make("picker-b-c.sock")
        var visibleWhileBound = true
        starting.afterBind = {
            visibleWhileBound = exists(run + "/picker-b-c.sock")
            PickerTriggerListener.sweep(directory: run, keeping: "")
        }
        try check(starting.start() && !visibleWhileBound, "A listener's socket was visible before it listened")
        let leftovers = (try FileManager.default.contentsOfDirectory(atPath: run)).filter { $0.hasPrefix(".") }
        try check(leftovers.isEmpty, "Start-up left its staging socket behind: \(leftovers)")
        try check(mode(run + "/picker-b-c.sock") == 0o600
                  && reply(Client.line(run + "/picker-b-c.sock", "interdimux-picker://open?client_id=starting")) == "ok\n"
                  && deliveries.triggers.map(\.trigger.context) == [["client_id": "starting"]],
                  "A sweep during start-up must leave the new listener reachable")
        deliveries.triggers.removeAll()
        starting.stop()

        // The owner replaces its stale file while another build's sweep is
        // probing it: the sweep must not unlink the new, live socket.
        let raced = run + "/picker-9-a.sock"
        try staleSocket(raced)
        var owner: PickerTriggerListener?
        PickerTriggerListener.sweep(directory: run, keeping: "") { path in
            let probed = PickerTriggerListener.probe(path)
            if path == raced {
                let successor = make("picker-9-a.sock")
                if successor.start() { owner = successor }
            }
            return probed
        }
        try check(owner != nil && exists(raced)
                  && reply(Client.line(raced, "interdimux-picker://open?client_id=raced")) == "ok\n"
                  && deliveries.triggers.map(\.trigger.context) == [["client_id": "raced"]],
                  "A sweep unlinked a socket that replaced the stale file it probed")
        deliveries.triggers.removeAll()
        owner?.stop()

        // The listener itself enforces the peer uid: a peer that is not its
        // user is closed before the line is read, with no reply or delivery.
        let guarded = PickerTriggerListener(path: run + "/picker-e-f.sock", ownUID: getuid() &+ 1) { trigger, arrivedAt in
            deliveries.triggers.append((trigger: trigger, arrivedAt: arrivedAt, main: Thread.isMainThread))
        }
        try check(guarded.start(), "Cannot start the peer-uid listener")
        result = Client.line(run + "/picker-e-f.sock", "interdimux-picker://open?client_id=stranger")
        try check(result.connected && result.reply.isEmpty && result.closedAfter != nil && deliveries.triggers.isEmpty,
                  "A peer with another uid must be closed with no reply and no delivery: \(reply(result))")
        guarded.stop()

        // stop() unlinks only the file it bound.
        let replaced = make("picker-c-d.sock")
        try check(replaced.start(), "Cannot start the replaced listener")
        unlink(run + "/picker-c-d.sock")
        let successor = make("picker-c-d.sock")
        try check(successor.start(), "Cannot start the successor listener")
        replaced.stop()
        try check(exists(run + "/picker-c-d.sock")
                  && reply(Client.line(run + "/picker-c-d.sock", "interdimux-picker://open?client_id=successor")) == "ok\n",
                  "stop() removed a socket another listener bound")
        successor.stop()
        listener.stop()
        live.stop()
        try check(!exists(run + "/picker-c-d.sock") && !exists(own) && !exists(run + "/picker-3-4.sock"),
                  "stop() must remove its own socket")
        try check(!Client.line(own, "interdimux-picker://open?client_id=gone").connected, "A stopped listener still accepted")
    }
}
