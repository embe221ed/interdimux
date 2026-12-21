import Darwin
import Foundation

// The picker's triggers (M-805). A trigger is one `interdimux-picker://<host>?<query>`
// text, whether Launch Services delivered it as a URL Apple Event or the Rex
// action's `imux macos-poke` wrote it as one line to this bundle's private
// socket. Both go through `PickerTrigger.parse`, so a socket line carries
// exactly the fields, limits and checks of the URL. Foundation and Darwin
// only: `macos/test_trigger.py` compiles this file on its own.

/// Benchmark, capture and fixture runs are automation: they never trace and
/// never listen for triggers.
enum PickerLaunch {
    static let automationFlags: Set<String> = ["--benchmark-output", "--benchmark-open-output", "--capture", "--fixture"]

    static func isAutomated(_ arguments: [String]) -> Bool {
        arguments.contains { automationFlags.contains($0) }
    }

    /// A launch by the Rex integration's config-load prewarm (M-809): it warms
    /// up hidden and never schedules the launch timer that shows the panel.
    /// Launch arguments reach a freshly started process only, so this is known
    /// before the `prewarm` URL arrives. Automation runs never prewarm: they
    /// keep the launch timer here, and prewarm() ignores a `prewarm` trigger.
    static func prewarms(_ arguments: [String]) -> Bool {
        arguments.contains("--prewarm") && !isAutomated(arguments)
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

struct PickerTrigger: Equatable {
    /// `prewarm` (M-809) opens nothing: it warms a picker that has never opened.
    enum Host: String {
        case open, dashboard, prewarm
        // Entry points show UI only. Never accept an operation, target, key or
        // command to execute from a URL.
        case health, jobs, schedule, attention, rename, close, swap, zoom, send, projects
    }
    /// The open trace's `transport` values for the two triggers with a caller.
    enum Transport: String {
        case appleEvent = "apple_event"
        case socket
    }

    /// Both the Apple Event string and the socket line, without its newline.
    static let limit = 16 * 1024
    static let contextKeys: Set<String> = ["client_id", "session_id", "window_id", "block_id", "app_servers",
                                           "origin_server", "origin_session_id", "origin_window_id", "origin_block_id"]

    var host: Host
    /// Only the allowlisted keys, with empty values dropped.
    var context: [String: String]
    var telemetry: PickerTriggerTelemetry
    var transport: Transport

    static func parse(_ text: String, transport: Transport) -> PickerTrigger? {
        guard text.utf8.count <= limit, let url = URLComponents(string: text), url.scheme == "interdimux-picker",
              let host = url.host.flatMap(Host.init(rawValue:)) else { return nil }
        let items = url.queryItems ?? []
        var context: [String: String] = [:]
        for item in items where contextKeys.contains(item.name) {
            if let value = item.value, !value.isEmpty { context[item.name] = value }
        }
        return PickerTrigger(host: host, context: context, telemetry: PickerTriggerTelemetry(queryItems: items),
                             transport: transport)
    }
}

/// Drops a press that already arrived. The only way to get one: `imux macos-poke`
/// wrote its line to a picker that did not ack within 500 ms (stopped or hung),
/// then fell back to `open`. Once the picker runs again it gets both, with the
/// same `press`. Triggers without a press (Finder, `open.sh`, the launch timer,
/// reopen, an older Rex action) are always admitted.
struct PickerPressFilter {
    static let capacity = 32
    static let window: TimeInterval = 10
    private var recent: [(press: String, at: TimeInterval)] = []

    mutating func admit(press: String?, at now: TimeInterval) -> Bool {
        guard let press else { return true }
        recent.removeAll { now - $0.at >= Self.window }
        if recent.contains(where: { $0.press == press }) { return false }
        recent.append((press: press, at: now))
        if recent.count > Self.capacity { recent.removeFirst(recent.count - Self.capacity) }
        return true
    }
}

/// `$HOME/Library/Application Support/interdimux/run/picker-<dev>-<ino>.sock`.
/// The directory is fixed per user; the file is per bundle, from `stat` of the
/// bundle, so two checkouts or builds never take each other's triggers. A
/// rebuilt bundle has a new inode: until its picker restarts, presses use `open`.
/// `imux macos-poke` (rust/src/mac_poke.rs) derives the same path.
enum PickerSocketLocation {
    /// `sun_path` holds 104 bytes including the NUL.
    static let pathLimit = 103
    static let relativeDirectory = "Library/Application Support/interdimux/run"

    /// `$HOME`, else the password database's home for this user.
    static func home(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let home = environment["HOME"], !home.isEmpty { return home }
        return NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory()
    }

    static func directory(home: String) -> String {
        (home as NSString).appendingPathComponent(relativeDirectory)
    }

    /// `dev` as u32 lowercase hex, `ino` as u64 lowercase hex. `stat` follows
    /// symlinks, so a symlinked checkout root still names the same socket.
    static func socketName(bundlePath: String) -> String? {
        var info = stat()
        guard stat(bundlePath, &info) == 0 else { return nil }
        return "picker-\(String(UInt32(bitPattern: info.st_dev), radix: 16))-\(String(info.st_ino, radix: 16)).sock"
    }

    /// `^picker-[0-9a-f]{1,8}-[0-9a-f]{1,16}\.sock$`.
    static func isSocketName(_ name: String) -> Bool {
        guard name.hasPrefix("picker-"), name.hasSuffix(".sock") else { return false }
        let middle = name.dropFirst("picker-".count).dropLast(".sock".count)
        let parts = middle.split(separator: "-", omittingEmptySubsequences: false)
        func hex(_ part: Substring, _ range: ClosedRange<Int>) -> Bool {
            range.contains(part.utf8.count) && part.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        return parts.count == 2 && hex(parts[0], 1...8) && hex(parts[1], 1...16)
    }

    /// A real directory (not a symlink), owned by this user, with no group or
    /// other access. Anything else means no listener and the `open` path.
    static func isPrivateDirectory(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// Creates `interdimux` and `run` with mode 0700 when missing. An existing
    /// directory keeps its mode, and then must already be private.
    static func prepare(home: String) -> Bool {
        let run = directory(home: home)
        for path in [(run as NSString).deletingLastPathComponent, run] where mkdir(path, 0o700) != 0 && errno != EEXIST {
            return false
        }
        return isPrivateDirectory(run)
    }

    /// The socket for this bundle, or nil when the directory fails its checks
    /// or the path would not fit in `sun_path`. Only the listener creates.
    static func path(home: String, bundlePath: String, create: Bool = false) -> String? {
        let run = directory(home: home)
        guard create ? prepare(home: home) : isPrivateDirectory(run),
              let name = socketName(bundlePath: bundlePath) else { return nil }
        let path = (run as NSString).appendingPathComponent(name)
        return path.utf8.count <= pathLimit ? path : nil
    }
}

/// The peer-uid rule, separate so it is testable without a second user.
enum PeerCheck {
    static func allows(peerUID: uid_t, ownUID: uid_t) -> Bool { peerUID == ownUID }
}

/// The resident picker's direct entry: one `interdimux-picker://` line per
/// connection, answered `ok` (handed to the main queue) or `no` (rejected by
/// the same parser as the Apple Event). Anything else is closed without a
/// reply, which sends `imux macos-poke` to `open`.
final class PickerTriggerListener {
    /// One deadline for the whole line, not per read: a slow writer cannot stretch it.
    static let readDeadline: TimeInterval = 0.25
    static let backlog: Int32 = 8

    let path: String
    private let ownUID: uid_t
    private let onTrigger: (PickerTrigger, TimeInterval) -> Void
    private let queue = DispatchQueue(label: "dev.interdimux.picker.trigger", qos: .userInteractive)
    private var source: DispatchSourceRead?
    private var bound: (dev: dev_t, ino: ino_t)?
    /// Tests only: runs while the socket is bound but not yet listening.
    var afterBind: (() -> Void)?
    private static var binds: UInt16 = 0

    /// `onTrigger` runs on the main queue with the time the line was complete
    /// (`systemUptime`), which is the trigger's arrival at its handler.
    /// `ownUID` is the only peer uid served; tests pass another one.
    init(path: String, ownUID: uid_t = getuid(),
         onTrigger: @escaping (_ trigger: PickerTrigger, _ arrivedAt: TimeInterval) -> Void) {
        self.path = path
        self.ownUID = ownUID
        self.onTrigger = onTrigger
    }

    deinit { stop() }

    /// False when the path is unusable or another listener for this bundle
    /// answers there; that listener keeps it.
    ///
    /// The socket is bound under a private name and renamed onto `path` only
    /// once it listens. A bound socket refuses connections until listen(), so
    /// binding at `path` itself would let another build's start-up sweep take
    /// it for stale and unlink it, leaving this picker on an unlinked inode.
    /// The rename keeps the inode and fails if a live listener took `path`.
    func start() -> Bool {
        guard source == nil, path.utf8.count <= PickerSocketLocation.pathLimit,
              Self.address(path) != nil, Self.clearStale(path) else { return false }
        // `.b<pid>-<n>`: never a picker socket name, so no sweep touches it,
        // and at most 15 bytes, the shortest picker socket name, so it fits
        // when `path` fits. Only this process uses its pid, so a leftover of
        // that name is an earlier process's and is removed.
        Self.binds &+= 1
        let staging = ((path as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent(".b\(String(getpid(), radix: 16))-\(String(Self.binds, radix: 16))")
        guard var address = Self.address(staging) else { return false }
        unlink(staging)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        // Helper children must never inherit the listener.
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(descriptor)
            return false
        }
        afterBind?()
        var info = stat()
        let flags = fcntl(descriptor, F_GETFL)
        // The directory is 0700 already; the file is 0600 as well. A
        // non-blocking listener never blocks the queue in accept().
        guard chmod(staging, 0o600) == 0, listen(descriptor, Self.backlog) == 0, flags >= 0,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0, lstat(staging, &info) == 0,
              renamex_np(staging, path, UInt32(RENAME_EXCL)) == 0 else {
            close(descriptor)
            unlink(staging)
            return false
        }
        bound = (dev: info.st_dev, ino: info.st_ino)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(descriptor) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
        let own = path
        queue.async { Self.sweep(directory: (own as NSString).deletingLastPathComponent, keeping: own) }
        return true
    }

    /// Stops accepting, and removes the socket file only if it is still ours.
    func stop() {
        guard let source else { return }
        self.source = nil
        source.cancel()
        var info = stat()
        if let bound, lstat(path, &info) == 0, info.st_dev == bound.dev, info.st_ino == bound.ino { unlink(path) }
        bound = nil
    }

    /// Waits for work already on the trigger queue (the start-up sweep). Tests only.
    func drain() { queue.sync {} }

    private func acceptPending(_ descriptor: Int32) {
        while true {
            let client = accept(descriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            serve(client)
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        // Darwin hands accept()ed sockets the listener's O_NONBLOCK. Clear it:
        // the line is read under poll() and the ack is a blocking write.
        let flags = fcntl(client, F_GETFL)
        if flags >= 0 { _ = fcntl(client, F_SETFL, flags & ~O_NONBLOCK) }
        var on: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var uid = uid_t(), gid = gid_t()
        guard getpeereid(client, &uid, &gid) == 0, PeerCheck.allows(peerUID: uid, ownUID: ownUID),
              let bytes = Self.readLine(client, within: Self.readDeadline),
              let text = String(bytes: bytes, encoding: .utf8) else { return }
        let arrivedAt = ProcessInfo.processInfo.systemUptime
        guard let trigger = PickerTrigger.parse(text, transport: .socket) else {
            Self.reply(client, "no\n")
            return
        }
        // Acked once queued, not once opened: a busy main thread runs it when
        // free, just as it would an Apple Event.
        let deliver = onTrigger
        DispatchQueue.main.async { deliver(trigger, arrivedAt) }
        Self.reply(client, "ok\n")
    }

    /// The bytes before the first newline, or nil on EOF, error, invalid
    /// length or the deadline. Bytes after the newline are ignored.
    static func readLine(_ descriptor: Int32, within seconds: TimeInterval,
                         now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> [UInt8]? {
        let end = now() + seconds
        var line: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = end - now()
            guard remaining > 0 else { return nil }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(1000, max(1, (remaining * 1000).rounded(.up)))))
            if ready < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if ready == 0 { continue }
            // Never read past the limit plus its newline.
            let wanted = min(buffer.count, PickerTrigger.limit + 1 - line.count)
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if count == 0 { return nil }
            if let newline = buffer[..<count].firstIndex(of: 10) {
                line += buffer[..<newline]
                return line.count <= PickerTrigger.limit ? line : nil
            }
            line += buffer[..<count]
            if line.count > PickerTrigger.limit { return nil }
        }
    }

    private static func reply(_ client: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
    }

    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path), !bytes.contains(0) else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    enum Probe { case live, refused, missing, other }

    /// A non-blocking connect. A live listener sees EOF without a newline
    /// and closes without a reply.
    static func probe(_ path: String) -> Probe {
        guard var address = address(path) else { return .other }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .other }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return .live }
        switch errno {
        case ECONNREFUSED: return .refused
        case ENOENT: return .missing
        default: return .other
        }
    }

    /// Our own path before bind: nothing there, or a stale socket of ours
    /// (connection refused), which is removed. A live listener, or anything
    /// that is not our socket, keeps the path.
    static func clearStale(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { return false }
        switch probe(path) {
        case .refused: return unlinkIfUnchanged(path, info) || errno == ENOENT
        case .missing: return true
        case .live, .other: return false
        }
    }

    /// Unlinks `path` only if it is still the file `probed` described. A probe
    /// takes a while; meanwhile the owner may have replaced the stale file
    /// with its live socket, which must survive. False when it changed.
    private static func unlinkIfUnchanged(_ path: String, _ probed: stat) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        guard info.st_dev == probed.st_dev, info.st_ino == probed.st_ino else {
            errno = EEXIST
            return false
        }
        return unlink(path) == 0
    }

    /// Every build names a new socket, so a crashed or SIGKILLed picker
    /// leaves its file behind. Remove only picker sockets of this user that
    /// refuse a connection; a busy listener (EAGAIN/EINPROGRESS) keeps its
    /// file. Darwin also refuses a connection when a listener's backlog is
    /// full, so a stopped picker with 8 pending presses can lose its file to
    /// another build's sweep; its presses then use `open` until it restarts.
    /// `probe` is injectable so tests can replace a file mid-probe.
    static func sweep(directory: String, keeping own: String, probe: (String) -> Probe = probe) {
        guard PickerSocketLocation.isPrivateDirectory(directory),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for name in names where PickerSocketLocation.isSocketName(name) {
            let path = (directory as NSString).appendingPathComponent(name)
            var info = stat()
            guard path != own, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { continue }
            if probe(path) == .refused { _ = unlinkIfUnchanged(path, info) }
        }
    }
}
