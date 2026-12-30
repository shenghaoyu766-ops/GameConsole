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
    /// Load cron jobs from jobs.json. Missing or corrupt files yield an empty list.
    static func loadJobs(_ env: HermesEnv) -> [JobInfo] {
        loadJobsChecked(env) ?? []
    }
    /// Like loadJobs, but distinguishes a valid empty list from an unreadable/corrupt file (nil).
    /// Duplicate ids are collapsed to the first entry so they can never poison the restore queue.
    static func loadJobsChecked(_ env: HermesEnv) -> [JobInfo]? {
        guard let data = try? Data(contentsOf: env.jobsFile) else { return nil }
        let dec = JSONDecoder()
        let jobs: [JobInfo]
        if let wrapped = try? dec.decode(JobsWrapper.self, from: data) {
            jobs = wrapped.jobs
        } else if let list = try? dec.decode([JobInfo].self, from: data) {
            jobs = list
        } else {
            return nil
        }
        var seen = Set<String>()
        return jobs.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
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
        let ids = (obj["protected_ids"] as? [Any])?.compactMap { $0 as? String } ?? []
        let names = (obj["protected_names"] as? [Any])?.compactMap { $0 as? String } ?? []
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
        return GameState(
            on: on,
            since: (obj["since"] as? String) ?? "",
            pausedJobs: paused,
            colimaStopped: (obj["colima_stopped"] as? Bool) ?? false,
            freeBefore: intValue(obj["free_before"]),
            freeAfter: intValue(obj["free_after"]),
            gatewaySuspended: (obj["hermes_gateway_suspended"] as? Bool) ?? false,
            guardEnabled: obj["guard_enabled"] as? Bool,
            sessionId: (obj["session_id"] as? String) ?? ""
        )
    }
    static func loadState(_ env: HermesEnv) -> GameState? {
        guard let data = try? Data(contentsOf: env.stateFile) else { return nil }
        return decodeState(data)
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
    static func decodeQueue(_ data: Data) -> RestoreQueue? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let started = doubleValue(obj["started"]) ?? 0
        let lastTick = doubleValue(obj["last_tick"]) ?? started
        let colima = (obj["colima_pending"] as? Bool) ?? false
        let gateway = (obj["hermes_gateway_pending"] as? Bool) ?? false
        guard let rawPending = obj["pending"] as? [Any] else { return nil }
        var pending: [QueueJob] = []
        var seen = Set<String>()
        for (index, element) in rawPending.enumerated() {
            guard let item = element as? [String: Any],
                  let id = item["id"] as? String, !id.isEmpty else { return nil }
            if !seen.insert(id).inserted { continue } // duplicate id: keep the first entry
            let name = (item["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            pending.append(QueueJob(
                id: id,
                name: name,
                order: intValue(item["order"]) ?? index,
                due: doubleValue(item["due"]) ?? 0,
                attempts: intValue(item["attempts"]) ?? 0,
                parks: intValue(item["parks"]) ?? 0
            ))
        }
        return RestoreQueue(
            version: intValue(obj["version"]) ?? 2,
            started: started,
            lastTick: lastTick,
            colimaPending: colima,
            pending: pending,
            gatewayPending: gateway
        )
    }
    static func loadQueue(_ env: HermesEnv) -> RestoreQueue? {
        guard let data = try? Data(contentsOf: env.queueFile) else { return nil }
        return decodeQueue(data)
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
        guard fm.fileExists(atPath: url.path) else { return true }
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
    static func appendLine(_ url: URL, _ line: String) {
        ensureDirectory(url.deletingLastPathComponent())
        rotateLogIfNeeded(url)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let data = Data((line + "\n").utf8)
        data.withUnsafeBytes { raw in
            _ = write(fd, raw.baseAddress, raw.count)
        }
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
