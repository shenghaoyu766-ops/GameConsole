import Foundation
import Darwin

// MARK: - JobInfo decoding (flexible: missing fields get safe defaults)

extension JobInfo: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, state, script
        case pausedAt = "paused_at"
        case scheduleDisplay = "schedule_display"
        case nextRunAt = "next_run_at"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func str(_ key: CodingKeys) -> String? {
            guard let v = (try? c.decodeIfPresent(String.self, forKey: key)) ?? nil, !v.isEmpty else { return nil }
            return v
        }
        let name = str(.name)
        let id = str(.id) ?? name ?? ""
        self.id = id
        self.name = name ?? id
        if let b = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil {
            self.enabled = b
        } else if let n = (try? c.decodeIfPresent(Int.self, forKey: .enabled)) ?? nil {
            self.enabled = n != 0
        } else {
            self.enabled = true
        }
        self.state = str(.state)
        self.pausedAt = str(.pausedAt)
        self.scheduleDisplay = str(.scheduleDisplay)
        self.nextRunAt = str(.nextRunAt)
        self.script = str(.script)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(state, forKey: .state)
        try c.encodeIfPresent(pausedAt, forKey: .pausedAt)
        try c.encodeIfPresent(scheduleDisplay, forKey: .scheduleDisplay)
        try c.encodeIfPresent(nextRunAt, forKey: .nextRunAt)
        try c.encodeIfPresent(script, forKey: .script)
    }
}

// MARK: - Persistent models

struct ProtectList: Equatable {
    var protectedIds: [String] = []
    var protectedNames: [String] = []
}

struct QueueJob: Equatable {
    var id: String
    var name: String
    var order: Int
    var due: Double
    var attempts: Int
    var parks: Int = 0
}

struct RestoreQueue: Equatable {
    var version: Int = 2
    var started: Double
    var lastTick: Double
    var colimaPending: Bool
    var pending: [QueueJob]
    var gatewayPending: Bool = false
}

// MARK: - Store

enum JobStore {
    // MARK: Jobs
    private struct JobsWrapper: Decodable {
        let jobs: [JobInfo]
    }
    /// Distinguishes a missing file, a readable file, malformed content and an I/O failure.
    /// Callers must never treat `.ioError` like `.corrupt` (an unreadable file is kept intact).
    enum LoadOutcome<T> {
        case missing
        case ok(T)
        case corrupt
        case ioError(String)
    }
    private enum ReadFailure {
        case missing
        case io(String)
    }
    private static func readData(_ url: URL) -> (data: Data?, failure: ReadFailure?) {
        do {
            return (try Data(contentsOf: url), nil)
        } catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) {
                return (nil, .missing)
            }
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
                return (nil, .missing)
            }
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EISDIR) {
                return (nil, .io("path is a directory"))
            }
            return (nil, .io(error.localizedDescription))
        }
    }
    /// Load cron jobs from jobs.json. Missing or corrupt files yield an empty list.
    static func loadJobs(_ env: HermesEnv) -> [JobInfo] {
        loadJobsChecked(env) ?? []
    }
    /// Full jobs.json read result: missing vs valid (possibly empty) vs corrupt vs I/O error.
    /// Duplicate ids are collapsed to the first entry so they can never poison the restore queue.
    static func loadJobsResult(_ env: HermesEnv) -> LoadOutcome<[JobInfo]> {
        let read = readData(env.jobsFile)
        if let failure = read.failure {
            switch failure {
            case .missing: return .missing
            case .io(let why): return .ioError(why)
            }
        }
        guard let data = read.data else { return .corrupt }
        let dec = JSONDecoder()
        let jobs: [JobInfo]
        if let wrapped = try? dec.decode(JobsWrapper.self, from: data) {
            jobs = wrapped.jobs
        } else if let list = try? dec.decode([JobInfo].self, from: data) {
            jobs = list
        } else {
            return .corrupt
        }
        var seen = Set<String>()
        return .ok(jobs.filter { !$0.id.isEmpty && seen.insert($0.id).inserted })
    }
    /// Like loadJobs, but distinguishes a valid empty list from an unreadable/corrupt file (nil).
    static func loadJobsChecked(_ env: HermesEnv) -> [JobInfo]? {
        if case .ok(let jobs) = loadJobsResult(env) { return jobs }
        return nil
    }
    // MARK: Protect list
    static func loadProtect(_ env: HermesEnv) -> ProtectList {
        loadProtectChecked(env) ?? ProtectList()
    }
    /// nil only when the protect file exists but cannot be parsed (callers that pause jobs must
    /// treat that as an error instead of silently pausing shielded jobs).
    static func loadProtectChecked(_ env: HermesEnv) -> ProtectList? {
        guard FileManager.default.fileExists(atPath: env.protectFile.path) else { return ProtectList() }
        guard let data = try? Data(contentsOf: env.protectFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        // Validate every present field: a wrong type (e.g. protected_ids as a string) or a
        // non-string element must be treated as a corrupt protect file, never as an empty list.
        func stringList(_ key: String) -> [String]? {
            guard let raw = obj[key] else { return [] }
            if raw is NSNull { return [] }
            guard let array = raw as? [Any] else { return nil }
            var out: [String] = []
            for element in array {
                guard let text = element as? String else { return nil }
                if !text.isEmpty { out.append(text) }
            }
            return out
        }
        guard let ids = stringList("protected_ids"),
              let names = stringList("protected_names") else { return nil }
        return ProtectList(protectedIds: ids, protectedNames: names)
    }
    @discardableResult
    static func saveProtect(_ env: HermesEnv, _ list: ProtectList) -> Bool {
        let obj: [String: Any] = [
            "protected_ids": list.protectedIds,
            "protected_names": list.protectedNames,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return false }
        return writeAtomic(env, data, to: env.protectFile)
    }
    static func isProtected(_ job: JobInfo, ids: Set<String>, names: Set<String>) -> Bool {
        ids.contains(job.id) || names.contains(job.name)
    }
    static func isProtected(_ job: JobInfo, _ list: ProtectList) -> Bool {
        isProtected(job, ids: Set(list.protectedIds), names: Set(list.protectedNames))
    }
    // MARK: Game state
    static func encodeState(_ state: GameState) -> Data? {
        var obj: [String: Any] = [
            "version": 2,
            "on": state.on,
            "since": state.since,
            "paused_jobs": state.pausedJobs.map { ["id": $0.id, "name": $0.name] as [String: Any] },
            "colima_stopped": state.colimaStopped,
            "hermes_gateway_suspended": state.gatewaySuspended,
        ]
        if let before = state.freeBefore { obj["free_before"] = before }
        if let after = state.freeAfter { obj["free_after"] = after }
        if let guardEnabled = state.guardEnabled { obj["guard_enabled"] = guardEnabled }
        if !state.sessionId.isEmpty { obj["session_id"] = state.sessionId }
        return try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }
    /// Decodes both the v2 format and the legacy v0.2.3 shape (extra keys ignored).
    /// Requires `on` (Bool) and `paused_jobs` (array of objects with a non-empty id); any
    /// malformed entry makes the whole state unreadable (nil) so off/guard never silently orphan
    /// paused jobs. Duplicate ids are collapsed to the first entry.
    static func decodeState(_ data: Data) -> GameState? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let on = obj["on"] as? Bool,
              let rawJobs = obj["paused_jobs"] as? [Any] else { return nil }
        var paused: [PausedJob] = []
        var seen = Set<String>()
        for element in rawJobs {
            guard let item = element as? [String: Any],
                  let id = item["id"] as? String, !id.isEmpty else { return nil }
            let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            if seen.insert(id).inserted {
                paused.append(PausedJob(id: id, name: name))
            }
        }
        if let rawGuard = obj["guard_enabled"], !(rawGuard is Bool) { return nil }
        if let rawSession = obj["session_id"], !(rawSession is String) { return nil }
        if let rawSince = obj["since"], !(rawSince is String) { return nil }
        if obj["colima_stopped"] != nil && !(obj["colima_stopped"] is Bool) { return nil }
        if obj["hermes_gateway_suspended"] != nil && !(obj["hermes_gateway_suspended"] is Bool) { return nil }
        var freeBefore: Int?
        if obj["free_before"] != nil {
            guard let v = intValue(obj["free_before"]), (0...100).contains(v) else { return nil }
            freeBefore = v
        }
        var freeAfter: Int?
        if obj["free_after"] != nil {
            guard let v = intValue(obj["free_after"]), (0...100).contains(v) else { return nil }
            freeAfter = v
        }
        return GameState(
            on: on,
            since: (obj["since"] as? String) ?? "",
            pausedJobs: paused,
            colimaStopped: (obj["colima_stopped"] as? Bool) ?? false,
            freeBefore: freeBefore,
            freeAfter: freeAfter,
            gatewaySuspended: (obj["hermes_gateway_suspended"] as? Bool) ?? false,
            guardEnabled: obj["guard_enabled"] as? Bool,
            sessionId: (obj["session_id"] as? String) ?? ""
        )
    }
    static func loadStateOutcome(_ env: HermesEnv) -> LoadOutcome<GameState> {
        let read = readData(env.stateFile)
        if let failure = read.failure {
            switch failure {
            case .missing: return .missing
            case .io(let why): return .ioError(why)
            }
        }
        guard let data = read.data else { return .corrupt }
        return decodeState(data).map { .ok($0) } ?? .corrupt
    }
    static func loadState(_ env: HermesEnv) -> GameState? {
        if case .ok(let state) = loadStateOutcome(env) { return state }
        return nil
    }
    /// Test-only fault injection: when the closure returns true the write is reported as failed.
    /// Never set in production code.
    static var testFailSaveState: ((GameState) -> Bool)?
    /// Test-only fault injection for queue writes.
    static var testFailSaveQueue: ((RestoreQueue) -> Bool)?
    /// Test-only fault injection: when the closure returns true the delete is reported as failed.
    static var testFailDeleteFile: ((URL) -> Bool)?

    @discardableResult
    static func saveState(_ env: HermesEnv, _ state: GameState) -> Bool {
        if let fail = testFailSaveState, fail(state) { return false }
        guard let data = encodeState(state) else { return false }
        return writeAtomic(env, data, to: env.stateFile)
    }
    // MARK: Restore queue
    static func encodeQueue(_ queue: RestoreQueue) -> Data? {
        guard queue.started.isFinite, queue.lastTick.isFinite,
              queue.pending.allSatisfy({ $0.due.isFinite }) else { return nil }
        let pending: [[String: Any]] = queue.pending.map { job in
            [
                "id": job.id,
                "name": job.name,
                "order": job.order,
                "due": job.due,
                "attempts": job.attempts,
                "parks": job.parks,
            ]
        }
        let obj: [String: Any] = [
            "version": 2,
            "started": queue.started,
            "last_tick": queue.lastTick,
            "colima_pending": queue.colimaPending,
            "hermes_gateway_pending": queue.gatewayPending,
            "pending": pending,
        ]
        return try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }
    /// Strict: every pending entry must be an object with a non-empty id, otherwise the whole
    /// queue is treated as corrupt (nil) so the worker moves it aside instead of dropping jobs.
    static let maxStoredTime: Double = 4_000_000_000 // generous epoch upper bound (year ~2096)
    static let maxStoredAttempts = 1000
    static let maxStoredOrder = 1_000_000
    static func decodeQueue(_ data: Data) -> RestoreQueue? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if obj["colima_pending"] != nil && !(obj["colima_pending"] is Bool) { return nil }
        if obj["hermes_gateway_pending"] != nil && !(obj["hermes_gateway_pending"] is Bool) { return nil }
        func timeValue(_ key: String, default fallback: Double) -> Double? {
            guard let raw = obj[key] else { return fallback }
            guard let d = doubleValue(raw), d.isFinite, d >= 0, d <= maxStoredTime else { return nil }
            return d
        }
        guard let started = timeValue("started", default: 0),
              let lastTick = timeValue("last_tick", default: started) else { return nil }
        var version = 2
        if obj["version"] != nil {
            guard let v = intValue(obj["version"]) else { return nil }
            version = v
        }
        let colima = (obj["colima_pending"] as? Bool) ?? false
        let gateway = (obj["hermes_gateway_pending"] as? Bool) ?? false
        guard let rawPending = obj["pending"] as? [Any] else { return nil }
        var pending: [QueueJob] = []
        var seen = Set<String>()
        for (index, element) in rawPending.enumerated() {
            guard let item = element as? [String: Any],
                  let id = item["id"] as? String, !id.isEmpty else { return nil }
            if let rawName = item["name"], !(rawName is NSNull), !(rawName is String) { return nil }
            if !seen.insert(id).inserted { continue } // duplicate id: keep the first entry
            let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            var order = index
            if item["order"] != nil {
                guard let o = intValue(item["order"]), o >= 0, o <= maxStoredOrder else { return nil }
                order = o
            }
            var due = 0.0
            if item["due"] != nil {
                guard let d = doubleValue(item["due"]), d.isFinite, d >= 0, d <= maxStoredTime else { return nil }
                due = d
            }
            var attempts = 0
            if item["attempts"] != nil {
                guard let a = intValue(item["attempts"]), a >= 0, a <= maxStoredAttempts else { return nil }
                attempts = a
            }
            var parks = 0
            if item["parks"] != nil {
                guard let p = intValue(item["parks"]), p >= 0, p <= maxStoredAttempts else { return nil }
                parks = p
            }
            pending.append(QueueJob(
                id: id,
                name: name,
                order: order,
                due: due,
                attempts: attempts,
                parks: parks
            ))
        }
        return RestoreQueue(
            version: version,
            started: started,
            lastTick: lastTick,
            colimaPending: colima,
            pending: pending,
            gatewayPending: gateway
        )
    }
    static func loadQueueOutcome(_ env: HermesEnv) -> LoadOutcome<RestoreQueue> {
        let read = readData(env.queueFile)
        if let failure = read.failure {
            switch failure {
            case .missing: return .missing
            case .io(let why): return .ioError(why)
            }
        }
        guard let data = read.data else { return .corrupt }
        return decodeQueue(data).map { .ok($0) } ?? .corrupt
    }
    static func loadQueue(_ env: HermesEnv) -> RestoreQueue? {
        if case .ok(let queue) = loadQueueOutcome(env) { return queue }
        return nil
    }
    @discardableResult
    static func saveQueue(_ env: HermesEnv, _ queue: RestoreQueue) -> Bool {
        if let fail = testFailSaveQueue, fail(queue) { return false }
        guard let data = encodeQueue(queue) else { return false }
        return writeAtomic(env, data, to: env.queueFile)
    }
    /// Removes `url`. Returns true when the file is gone afterwards (already absent or removed),
    /// false when it still exists because the removal failed (callers must not claim success).
    @discardableResult
    static func deleteFile(_ url: URL) -> Bool {
        if let fail = testFailDeleteFile, fail(url) { return false }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return true }
        // Never recursively remove a directory (removeItem is recursive): refuse it outright.
        if isDirectory.boolValue { return false }
        do {
            try fm.removeItem(at: url)
        } catch {
            if (error as NSError).code == NSFileNoSuchFileError { return true }
            return false
        }
        notifyModeChangedIfNeeded(url)
        return true
    }
    /// Game-mode state changes are announced cross-process so the menu-bar icon can update
    /// without an idle polling timer.
    private static func notifyModeChangedIfNeeded(_ url: URL) {
        guard url.lastPathComponent == "game-mode.json" else { return }
        DistributedNotificationCenter.default().postNotificationName(
            .gameConsoleModeChanged, object: nil, userInfo: nil, deliverImmediately: true
        )
    }
    // MARK: Logs
    /// Test-only injection for log writes (same contract as `FileLock.testWrite`).
    static var testLogWrite: ((Int32, UnsafeRawPointer, Int) -> Int)?
    /// Test-only hook notified when a log append fails.
    static var testLogWriteFailure: ((URL, Int32) -> Void)?
    /// Appends one complete line. Reuses `FileLock.writeAll`, so partial writes are completed and
    /// EINTR is retried; a failed append is recorded on stderr (the log itself may be the broken
    /// destination) instead of being silently dropped.
    @discardableResult
    static func appendLine(_ url: URL, _ line: String) -> Bool {
        ensureDirectory(url.deletingLastPathComponent())
        rotateLogIfNeeded(url)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else {
            recordLogFailure(url, error: errno)
            return false
        }
        defer { close(fd) }
        let bytes = Array((line + "\n").utf8)
        let ok = FileLock.writeAll(bytes) { pointer, count in
            if let injected = testLogWrite { return injected(fd, pointer, count) }
            return write(fd, pointer, count)
        }
        if !ok {
            recordLogFailure(url, error: errno)
            return false
        }
        return true
    }
    private static func recordLogFailure(_ url: URL, error: Int32) {
        testLogWriteFailure?(url, error)
        let detail = error != 0 ? String(cString: strerror(error)) : "short write"
        let message = "GameConsole: could not append log \(url.path): \(detail)\n"
        FileHandle.standardError.write(Data(message.utf8))
    }
    /// Keep logs bounded: rotate to `.1` once a log passes 2 MB.
    private static func rotateLogIfNeeded(_ url: URL) {
        let maxBytes = 2_000_000
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size > maxBytes else { return }
        let old = URL(fileURLWithPath: url.path + ".1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
    }
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    static func timeString(_ date: Date = Date()) -> String {
        timeFormatter.string(from: date)
    }
    static func dateTimeString(_ date: Date = Date()) -> String {
        dateTimeFormatter.string(from: date)
    }
    /// Worker log: "HH:MM:SS message".
    static func queueLog(_ env: HermesEnv, _ message: String) {
        appendLine(env.queueLog, "\(timeString()) \(message)")
    }
    /// Engine action log: timestamped lines, best effort.
    static func actionLog(_ env: HermesEnv, _ lines: [String]) {
        guard !lines.isEmpty else { return }
        let stamp = dateTimeString()
        for line in lines {
            appendLine(env.actionLog, "\(stamp) \(line)")
        }
    }
    // MARK: Helpers
    @discardableResult
    private static func writeAtomic(_ env: HermesEnv, _ data: Data, to url: URL) -> Bool {
        ensureDirectory(env.stateDir)
        do {
            try data.write(to: url, options: .atomic)
            notifyModeChangedIfNeeded(url)
            return true
        } catch {
            return false
        }
    }
    private static func doubleValue(_ any: Any?) -> Double? {
        guard let any else { return nil }
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        }
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let s = any as? String { return Double(s) }
        return nil
    }
    private static func intValue(_ any: Any?) -> Int? {
        guard let any else { return nil }
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.intValue
        }
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s) }
        return nil
    }
}
