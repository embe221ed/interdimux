import AppKit
import Carbon

/// Resolve host-scoped sessions in the originating app, addressed by PID and birth time.
enum RemoteSessionAutomation {
    typealias Descriptor = NSAppleEventDescriptor
    typealias Send = (AEEventClass, AEEventID, Descriptor) throws -> Descriptor?
    /// AEDeterminePermissionToAutomateTarget: (target, suite, event, askUserIfNeeded).
    typealias Permission = (Descriptor, AEEventClass, AEEventID, Bool) -> OSStatus

    enum Operation { case show, identifyRemoteClient, prepareRemoteClient }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    // Four-character terms from Rex.sdef, independent of the user's language.
    static let hostClass: DescType = 0x52784873       // RxHs
    static let sessionClass: DescType = 0x5278536e    // RxSn
    static let connected: AEKeyword = 0x5278436f     // RxCo
    static let remote: AEKeyword = 0x5278526d        // RxRm
    static let hostName: AEKeyword = 0x5278484e      // RxHN
    static let suite: AEEventClass = 0x52657853      // RexS
    static let showCommand: AEEventID = 0x53686f77   // Show
    static let performCommand: AEEventID = 0x50657266 // Perf
    static let missing = "The session is no longer available in this Rex app. Refresh the picker."
    private static let changed = "The Rex host changed. Refresh the picker before switching."
    struct NeedsRemoteCheck: Error {}

    // Rex's version-one saved hosts map each scripting ID to the server
    // identity last observed on its connection. Treat the format as optional.
    private struct HostRegistry: Decodable {
        struct Record: Decodable {
            let id: String
            let name: String
            let lastHostID: String?
        }
        let formatVersion: Int
        let records: [Record]
    }

    private static func savedHosts() -> Data? {
        let domain = "com.superlogical.rex" as CFString
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else { return nil }
        return CFPreferencesCopyValue("RexSync.servers" as CFString, domain,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data
    }

    private struct HostIdentities {
        let byName: [String: [HostRegistry.Record]]
        let byID: [UUID: [HostRegistry.Record]]

        init(_ data: Data?) throws {
            guard let data, data.count <= 1024 * 1024,
                  let registry = try? JSONDecoder().decode(HostRegistry.self, from: data),
                  registry.formatVersion == 1 else { throw NeedsRemoteCheck() }
            byName = Dictionary(grouping: registry.records) { $0.name.folding(options: .caseInsensitive, locale: nil) }
            var ids: [UUID: [HostRegistry.Record]] = [:]
            for record in registry.records {
                if let id = UUID(uuidString: record.id) { ids[id, default: []].append(record) }
            }
            byID = ids
        }

        func physicalID(_ host: String, _ scriptingID: String) throws -> UUID {
            guard let id = UUID(uuidString: scriptingID) else { throw NeedsRemoteCheck() }
            let names = byName[host.folding(options: .caseInsensitive, locale: nil)] ?? []
            let ids = byID[id] ?? []
            // A host provided by another configuration source can lack a saved
            // record. An existing conflicting record is evidence of a changed route.
            guard !names.isEmpty || !ids.isEmpty else { throw NeedsRemoteCheck() }
            guard names.count == 1, ids.count == 1, let record = ids.first, record.name == host
            else { throw Failure(changed) }
            guard let id = record.lastHostID, let physical = UUID(uuidString: id) else { throw NeedsRemoteCheck() }
            return physical
        }
    }

    static func verifyHost(_ host: String, scriptingID: String, physicalID: String, registry: Data?) throws {
        guard let expected = UUID(uuidString: physicalID) else { throw NeedsRemoteCheck() }
        let found = try HostIdentities(registry).physicalID(host, scriptingID)
        guard found == expected else { throw Failure(changed) }
    }

    private static func reference(_ kind: DescType, _ form: DescType, _ selection: Descriptor,
                                  in container: Descriptor = .null()) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: kind), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(Descriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(selection, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        guard let spec = record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) else {
            throw Failure("Could not construct a Rex scripting reference.")
        }
        return spec
    }

    private static func properties(_ object: Descriptor, send: Send) throws -> Descriptor? {
        let all = try reference(DescType(cProperty), DescType(formPropertyID),
                                Descriptor(typeCode: DescType(pProperties)), in: object)
        return try send(AEEventClass(kAECoreSuite), AEEventID(kAEGetData), all)
    }

    private static func records(_ kind: DescType, send: Send) throws -> [Descriptor] {
        var ordinal = OSType(kAEAll)
        guard let every = Descriptor(descriptorType: DescType(typeAbsoluteOrdinal), bytes: &ordinal,
                                     length: MemoryLayout.size(ofValue: ordinal)) else { throw Failure(missing) }
        let spec = try reference(kind, DescType(formAbsolutePosition), every)
        guard let list = try properties(spec, send: send), list.descriptorType == DescType(typeAEList)
        else { throw Failure(missing) }
        return (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1) }
    }

    static func catalog(permitted: Bool, registry: @autoclosure () -> Data?, send: Send) throws -> [[String: Any]] {
        guard permitted else { return [] }
        let saved = try HostIdentities(registry())
        let live = try records(hostClass, send: send)
        let names = Dictionary(grouping: live) {
            $0.forKeyword(AEKeyword(pName))?.stringValue?.folding(options: .caseInsensitive, locale: nil)
        }
        let ids = Dictionary(grouping: live) { $0.forKeyword(AEKeyword(pID))?.stringValue?.lowercased() }
        var hosts: [String: (name: String, physical: UUID)] = [:]
        for group in names.values where group.count == 1 {
            let record = group[0]
            guard record.forKeyword(connected)?.booleanValue == true,
                  let name = record.forKeyword(AEKeyword(pName))?.stringValue, !name.isEmpty,
                  let id = record.forKeyword(AEKeyword(pID))?.stringValue, ids[id.lowercased()]?.count == 1,
                  let physical = try? saved.physicalID(name, id) else { continue }
            hosts[id] = (name, physical)
        }
        guard !hosts.isEmpty else { return [] }
        var sessions: [String: [[String: String]]] = [:]
        var seen = Set<String>()
        var ambiguous = Set<String>()
        for row in try records(sessionClass, send: send) {
            guard row.forKeyword(remote)?.booleanValue == true,
                  let id = row.forKeyword(AEKeyword(pID))?.stringValue,
                  let slash = id.firstIndex(of: "/") else { continue }
            let key = String(id[..<slash])
            let session = String(id[id.index(after: slash)...])
            guard let host = hosts[key], row.forKeyword(hostName)?.stringValue == host.name,
                  session.hasPrefix("session:"), UUID(uuidString: String(session.dropFirst(8))) != nil,
                  let label = row.forKeyword(AEKeyword(pName))?.stringValue else { continue }
            if seen.insert(id).inserted {
                sessions[key, default: []].append(["session_id": session, "label": label])
            } else { ambiguous.insert(key) }
        }
        return hosts.compactMap { key, host in
            guard !ambiguous.contains(key) else { return nil }
            return ["label": host.name, "host_id": host.physical.uuidString.lowercased(),
                    "sessions": sessions[key] ?? []]
        }
    }

    /// Show reads the host and the session before its event. The client
    /// lookups send `perform` alone (`performLookup`).
    static func dispatch(_ operation: Operation, host: String, sessionID: String,
                         verifyIdentity: ((String) throws -> Void)? = nil, send: Send) throws {
        guard operation == .show else { throw Failure("Rex client lookups send perform alone.") }
        let matching = try records(hostClass, send: send).filter {
            $0.forKeyword(AEKeyword(pName))?.stringValue?.caseInsensitiveCompare(host) == .orderedSame
        }
        guard matching.count == 1, matching[0].forKeyword(AEKeyword(pName))?.stringValue == host,
              matching[0].forKeyword(connected)?.booleanValue == true,
              let hostID = matching[0].forKeyword(AEKeyword(pID))?.stringValue, !hostID.isEmpty else {
            throw Failure("Connect this Rex app to the selected host, then refresh the picker.")
        }
        let id = hostID + "/" + sessionID
        let session = try reference(sessionClass, DescType(formUniqueID), Descriptor(string: id))
        guard let details = try properties(session, send: send), details.forKeyword(AEKeyword(pID))?.stringValue == id,
              details.forKeyword(remote)?.booleanValue == true,
              details.forKeyword(hostName)?.stringValue == host else { throw Failure(missing) }
        try verifyIdentity?(hostID)
        _ = try send(suite, showCommand, session)
    }

    static func eventFailure(_ code: Int, detail: String?) -> Failure {
        switch code {
        case Int(errAEEventNotPermitted):
            return Failure("Allow Automation access to Rex in System Settings → Privacy & Security → Automation.")
        case Int(errAENoSuchObject): return Failure(missing)
        case Int(errAEEventNotHandled):
            return Failure("Update Rex for Mac to a version with AppleScript session support.")
        case Int(procNotFound), Int(connectionInvalid):
            return Failure("The original Rex app closed. Reopen the picker from Rex.")
        case Int(errAETimeout):
            return Failure("Rex automation timed out. Refresh the picker and try again.")
        default: return Failure(detail ?? "Rex automation failed (\(code)).")
        }
    }

    private static let closed = "The original Rex app closed. Reopen the picker from Rex."
    /// The process's start time, in the helper's `macos:<sec>:<usec>` form, so a
    /// reused pid never passes for the process that was checked.
    static func processBirth(_ pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid) else { return nil }
        return "macos:\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
    }

    private static func matchesBirth(_ pid: pid_t, _ birth: String) -> Bool { processBirth(pid) == birth }

    /// The exact Rex app process the helper named.
    static func isRexProcess(_ pid: pid_t, _ birth: String) -> Bool {
        pid > 0 && NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.superlogical.rex"
            && matchesBirth(pid, birth)
    }

    static let systemPermission: Permission = { target, suite, event, ask in
        AEDeterminePermissionToAutomateTarget(target.aeDesc, suite, event, ask)
    }

    // Background lookups check permission once per Rex app process (pid and birth).
    private static var permittedLookups = Set<String>()
    private static let permittedLock = NSLock()
    private static func permitted<T>(_ body: (inout Set<String>) -> T) -> T {
        permittedLock.lock()
        defer { permittedLock.unlock() }
        return body(&permittedLookups)
    }
    private static let notPermitted = eventFailure(Int(errAEEventNotPermitted), detail: nil).message

    /// A client lookup (M-796): the Apple Event `perform` with the lookup
    /// action's name and nothing else. The action itself checks the host and
    /// attaches the session; `take` returns its own failure text. Callers
    /// pass the request the helper staged; the event carries no arguments.
    ///
    /// A background lookup never prompts: one non-prompting permission check,
    /// kept per app process, before any event, and on denial nothing is sent.
    /// The explicit lookup follows an Enter, so it may prompt; when it would,
    /// `beforePrompt` runs first, so a consent dialog never sits behind an
    /// invisible panel.
    static func performLookup(_ operation: Operation, pid: pid_t, birth: String, timeout: TimeInterval,
                              isOrigin: (pid_t, String) -> Bool = isRexProcess,
                              permission: Permission = systemPermission,
                              beforePrompt: () -> Void = {}, send: Send? = nil) -> [String: Any] {
        let background = operation == .prepareRemoteClient
        let key = "\(pid):\(birth)"
        do {
            guard operation != .show else { throw Failure("Invalid remote lookup request.") }
            guard isOrigin(pid, birth) else { throw Failure(closed) }
            let target = Descriptor(processIdentifier: pid)
            if background {
                let known = permitted { $0.contains(key) }
                if !known {
                    guard permission(target, suite, performCommand, false) == noErr
                    else { throw Failure("Rex automation is unavailable for background preparation.") }
                    _ = permitted { $0.insert(key) }
                }
            } else if permission(target, suite, performCommand, false) == OSStatus(errAEEventWouldRequireUserConsent) {
                beforePrompt()
            }
            let limit = background ? 2 : min(12, max(0, timeout))
            let deadline = ProcessInfo.processInfo.systemUptime + limit
            let deliver = send ?? sender(to: target, pid: pid, birth: birth, deadline: deadline, eventLimit: limit)
            let action = background ? "interdimux_macos_prepare_remote_client" : "interdimux_macos_remote_client"
            do {
                // The caller will select the exact tab through this app's connection.
                // Showing the session here would first display the app's remembered tab.
                _ = try deliver(suite, performCommand, Descriptor(string: action))
            } catch let error as Failure where error.message == missing {
                throw Failure("Load the native Interdimux picker integration and choose Reload Configuration in Rex to select a remote tab or pane.")
            }
            return ["identified": true]
        } catch {
            if background, (error as? Failure)?.message == notPermitted {
                // Revoked since it was checked: check again next time.
                _ = permitted { $0.remove(key) }
            }
            return ["error": error.localizedDescription]
        }
    }

    /// The resident picker's lookup for a helper grant or `identify_remote`
    /// reply, off the main thread: `{pid, birth, timeout_ms?}`.
    static func lookup(_ operation: Operation, request: [String: Any],
                       beforePrompt: @escaping () -> Void) -> [String: Any] {
        guard let pid = request["pid"] as? pid_t, pid > 0, let birth = request["birth"] as? String, !birth.isEmpty
        else { return ["error": "Invalid remote lookup request."] }
        let timeout = (request["timeout_ms"] as? Double).map { $0 / 1000 } ?? 12
        return performLookup(operation, pid: pid, birth: birth, timeout: timeout, beforePrompt: beforePrompt)
    }

    /// True when this process may already send the Rex app every event a remote
    /// switch uses (get data, perform, show). It never shows a prompt, so the
    /// picker can call it at open, off the main thread, before any Enter.
    static func permissionReady(pid: pid_t, birth: String) -> Bool {
        guard pid > 0, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.superlogical.rex",
              matchesBirth(pid, birth) else { return false }
        let target = Descriptor(processIdentifier: pid)
        let events = [(AEEventClass(kAECoreSuite), AEEventID(kAEGetData)), (suite, performCommand), (suite, showCommand)]
        return events.allSatisfy { AEDeterminePermissionToAutomateTarget(target.aeDesc, $0.0, $0.1, false) == noErr }
    }

    // Called off the main thread by the resident picker. The Rust helper grants
    // one reveal for this origin process, physical host and exact session.
    static func reveal(_ request: [String: Any]) -> [String: Any] {
        guard let pid = request["pid"] as? pid_t, pid > 0,
              let birth = request["birth"] as? String, let host = request["host"] as? String,
              let session = request["session_id"] as? String, let physicalID = request["host_id"] as? String
        else { return ["error": "Invalid remote activation request."] }
        return perform(.show, pid: pid, host: host, session: session, physicalID: physicalID, birth: birth)
    }

    private static func sender(to target: Descriptor, pid: pid_t, birth: String, deadline: TimeInterval,
                               eventLimit: TimeInterval = 8) -> Send {
        { suite, command, object in
            guard matchesBirth(pid, birth) else { throw Failure(closed) }
            let event = Descriptor(eventClass: suite, eventID: command, targetDescriptor: target,
                                   returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(object, forKeyword: AEKeyword(keyDirectObject))
            let reply: Descriptor
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw eventFailure(Int(errAETimeout), detail: nil) }
            do { reply = try event.sendEvent(options: .waitForReply, timeout: min(eventLimit, remaining)) }
            catch let error as NSError { throw eventFailure(error.code, detail: error.localizedDescription) }
            if let code = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value, code != 0 {
                throw eventFailure(Int(code), detail: reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue)
            }
            return reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))
        }
    }

    private static func perform(_ operation: Operation, pid: pid_t, host: String, session: String,
                                physicalID: String?, birth: String) -> [String: Any] {
        do {
            guard isRexProcess(pid, birth) else { throw Failure(closed) }
            let target = Descriptor(processIdentifier: pid)
            let deadline = ProcessInfo.processInfo.systemUptime + 12
            let verify = physicalID.map { expected in
                { (scriptingID: String) in
                    try verifyHost(host, scriptingID: scriptingID, physicalID: expected, registry: savedHosts())
                }
            }
            try dispatch(operation, host: host, sessionID: session, verifyIdentity: verify,
                         send: sender(to: target, pid: pid, birth: birth, deadline: deadline))
            return ["shown": true]
        } catch is NeedsRemoteCheck { return ["needs_remote_check": true] }
        catch { return ["error": error.localizedDescription] }
    }

    /// `--show-remote-session`, and the lookups older helpers start as a fresh
    /// process (`--identify-remote-client`, `--prepare-remote-client`), which
    /// now send `perform` alone too. Their host and session arguments stay.
    static func run(_ operation: Operation, arguments: [String]) {
        let result: [String: Any]
        if (4...5).contains(arguments.count), let pid = pid_t(arguments[0]) {
            result = operation == .show
                ? perform(operation, pid: pid, host: arguments[2], session: arguments[3],
                          physicalID: arguments.count == 5 ? arguments[4] : nil, birth: arguments[1])
                : performLookup(operation, pid: pid, birth: arguments[1], timeout: 12)
        } else { result = ["error": closed] }
        write(result)
    }

    // The resident picker and the command-line fallback inspect the same
    // verified Rex process. A denied Automation permission yields no candidates.
    static func readCatalog(_ request: [String: Any]) -> [[String: Any]] {
        guard let pid = request["pid"] as? pid_t, pid > 0, let birth = request["birth"] as? String,
              matchesBirth(pid, birth),
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.superlogical.rex"
        else { return [] }
        let target = Descriptor(processIdentifier: pid)
        let permitted = AEDeterminePermissionToAutomateTarget(target.aeDesc, AEEventClass(kAECoreSuite),
                                                              AEEventID(kAEGetData), false) == noErr
        let send = sender(to: target, pid: pid, birth: birth, deadline: ProcessInfo.processInfo.systemUptime + 2)
        return (try? catalog(permitted: permitted, registry: savedHosts(), send: send)) ?? []
    }

    static func boundedCatalog(_ hosts: [[String: Any]], token: UInt64) -> [[String: Any]] {
        // Budget the complete JSON-lines frame, including the largest request
        // ID and trailing newline. Keep incomplete inventories out of the picker.
        let frame: [String: Any] = ["type": "native_catalog", "id": Int.max, "token": token, "catalog": hosts]
        guard let bytes = try? JSONSerialization.data(withJSONObject: frame), bytes.count < 64 * 1024 else { return [] }
        return hosts
    }

    static func readCatalogInBackground(_ request: [String: Any], completion: @escaping ([[String: Any]]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let hosts = boundedCatalog(readCatalog(request), token: request["token"] as? UInt64 ?? 0)
            DispatchQueue.main.async { completion(hosts) }
        }
    }

    static func runCatalog(_ arguments: [String]) {
        guard arguments.count == 2, let pid = pid_t(arguments[0]) else { write(["hosts": []]); return }
        write(["hosts": readCatalog(["pid": pid, "birth": arguments[1]])])
    }

    private static func write(_ result: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: result) { FileHandle.standardOutput.write(data) }
    }
}
