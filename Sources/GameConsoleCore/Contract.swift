import Foundation

// Shared data types and path helpers for GameConsole.
// This file is the API contract between the core engine and the UI. Do not change
// existing signatures; add new helpers in separate files instead.

// MARK: - Environment / paths

public struct HermesEnv: Sendable {
    public let hermesHome: URL
    public let hermesBin: String
    public let colimaBin: String?
    public init(hermesHome: URL, hermesBin: String, colimaBin: String?) {
        self.hermesHome = hermesHome
        self.hermesBin = hermesBin
        self.colimaBin = colimaBin
    }
    public var cronDir: URL { hermesHome.appendingPathComponent("cron") }
    public var jobsFile: URL { cronDir.appendingPathComponent("jobs.json") }
    public var stateDir: URL { hermesHome.appendingPathComponent("state") }
    public var stateFile: URL { stateDir.appendingPathComponent("game-mode.json") }
    public var queueFile: URL { stateDir.appendingPathComponent("game-mode-restore.json") }
    public var queueLog: URL { stateDir.appendingPathComponent("game-mode-restore.log") }
    public var protectFile: URL { stateDir.appendingPathComponent("game-mode-protect.json") }
    public var opLockFile: URL { stateDir.appendingPathComponent("game-mode-op.lock") }
    public var guardLockFile: URL { stateDir.appendingPathComponent("game-mode-guard.lock") }
    public var workerLockFile: URL { stateDir.appendingPathComponent("game-mode-restore.lock") }
    public var actionLog: URL { stateDir.appendingPathComponent("game-mode.log") }
    public var queueBadFile: URL { stateDir.appendingPathComponent("game-mode-restore.bad") }
    public var stateBadFile: URL { stateDir.appendingPathComponent("game-mode.bad") }
    private static let localBinPath: String = {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
    }()
    private static let searchPathPrefix = "\(localBinPath):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    /// Environment for every child process we launch (hermes, colima, our own helpers).
    public func childEnvironment() -> [String: String] {
        var e = ProcessInfo.processInfo.environment
        e["PATH"] = e["PATH"].map { Self.searchPathPrefix + ":" + $0 } ?? Self.searchPathPrefix
        e["HERMES_HOME"] = hermesHome.path
        e["HERMES_BIN"] = hermesBin
        if let colimaBin { e["GAMECONSOLE_COLIMA_BIN"] = colimaBin }
        return e
    }
    public static func current() -> HermesEnv {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let hermesHome: URL
        if let raw = env["HERMES_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            hermesHome = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        } else {
            hermesHome = home.appendingPathComponent(".hermes")
        }
        // Hermes is optional: without it the console still unloads models and stops colima.
        // Search the usual install locations because a Finder-launched app has a minimal PATH.
        let searchPath = mergedSearchEnv(env)["PATH"]
        var hermes = (env["HERMES_BIN"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !hermes.isEmpty {
            hermes = (hermes as NSString).expandingTildeInPath
        } else if let found = resolveCommand("hermes", pathEnv: searchPath) {
            hermes = found
        } else {
            hermes = "hermes"
        }
        var colima: String? = nil
        if let raw = env["GAMECONSOLE_COLIMA_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            colima = (raw as NSString).expandingTildeInPath
        } else {
            colima = resolveCommand("colima", pathEnv: searchPath)
        }
        return HermesEnv(hermesHome: hermesHome, hermesBin: hermes, colimaBin: colima)
    }
    private static func mergedSearchEnv(_ env: [String: String]) -> [String: String] {
        var merged = env
        merged["PATH"] = env["PATH"].map { searchPathPrefix + ":" + $0 } ?? searchPathPrefix
        return merged
    }
    static let defaultSearchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    /// Single source of truth for resolving a command to an executable path: availability
    /// detection, dry-run planning and execution all use this.
    /// - A value containing `/` (or starting with `~`) is a path: `~` is expanded and the file
    ///   must be executable, otherwise the command does not resolve.
    /// - A bare command name is looked up in `pathEnv` only; the working directory is never
    ///   searched, so a missing command fails instead of running `./<name>` from cwd.
    static func resolveCommand(_ raw: String, pathEnv: String?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        if trimmed.contains("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return executableFile(expanded) ? expanded : nil
        }
        return findInPath(trimmed, env: ["PATH": pathEnv ?? defaultSearchPath])
    }
    /// Executable regular file (directories carry the x bit too, but are not runnable).
    private static func executableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
    static func findInPath(_ name: String, env: [String: String]) -> String? {
        let path = env["PATH"] ?? defaultSearchPath
        for dir in path.split(separator: ":") {
            let p = String(dir) + "/" + name
            if executableFile(p) { return p }
        }
        return nil
    }
}

// MARK: - Values

public struct PausedJob: Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// State of an active game-mode session. Restoring covers paused jobs, colima and the Hermes
/// gateway only: local models are unloaded without persisting their launch arguments, so they
/// are never relaunched automatically and must be reloaded on demand.
public struct GameState: Equatable, Sendable {
    public var on: Bool
    public var since: String
    public var pausedJobs: [PausedJob]
    public var colimaStopped: Bool
    public var freeBefore: Int?
    public var freeAfter: Int?
    public var gatewaySuspended: Bool
    /// Cron-guard choice recorded when game mode was entered. `nil` only for legacy state files.
    public var guardEnabled: Bool?
    /// Unique id of the game-mode session; lets an old guard recognize a new `on` session.
    public var sessionId: String
    public init(on: Bool = true, since: String = "", pausedJobs: [PausedJob] = [],
                colimaStopped: Bool = false, freeBefore: Int? = nil, freeAfter: Int? = nil,
                gatewaySuspended: Bool = false, guardEnabled: Bool? = nil,
                sessionId: String = "") {
        self.on = on
        self.since = since
        self.pausedJobs = pausedJobs
        self.colimaStopped = colimaStopped
        self.freeBefore = freeBefore
        self.freeAfter = freeAfter
        self.gatewaySuspended = gatewaySuspended
        self.guardEnabled = guardEnabled
        self.sessionId = sessionId
    }
}

public struct JobInfo: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let enabled: Bool
    public let state: String?
    public let pausedAt: String?
    public let scheduleDisplay: String?
    public let nextRunAt: String?
    public let script: String?
    public init(id: String, name: String, enabled: Bool, state: String? = nil,
                pausedAt: String? = nil, scheduleDisplay: String? = nil,
                nextRunAt: String? = nil, script: String? = nil) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.state = state
        self.pausedAt = pausedAt
        self.scheduleDisplay = scheduleDisplay
        self.nextRunAt = nextRunAt
        self.script = script
    }
    /// True when the job is not runnable by the scheduler. `enabled` is authoritative (Hermes
    /// semantics, see `EngineTests`): stale `state: "paused"` / `paused_at` markers left on an
    /// enabled job do NOT make it paused — the engine pauses it on `on` and skips it as already
    /// active on `off`, and the dashboard shows it as active too.
    public var isPaused: Bool { !enabled }
    /// True when an enabled job still carries stale pause markers from an earlier pause.
    public var hasStalePauseMarkers: Bool { enabled && (state == "paused" || pausedAt != nil) }
}

/// Three-state status for files the CLI reports on: missing vs readable vs corrupt/IO error.
public enum StatusLoadState: Equatable, Sendable {
    case ok
    case missing
    case corrupt
    case unreadable(String)
}

/// Three-state colima status: installed+stopped is distinguishable from "could not determine".
public enum ColimaState: Equatable, Sendable {
    case notInstalled
    case running
    case stopped
    case unknown(String)
}

/// Panel-level colima activity inferred from running processes. `.unknown` is shown when a
/// candidate `limactl` process exists but Colima instance evidence cannot be established.
public enum ColimaActivity: Equatable, Sendable {
    case stopped
    case running
    case unknown
}

public struct StatusReport: Equatable, Sendable {
    public var state: GameState?
    public var pending: Int
    public var workerRunning: Bool
    public var jobs: [JobInfo]
    public var protectedIds: Set<String>
    public var protectedNames: Set<String>
    public var stateStatus: StatusLoadState
    public var queueStatus: StatusLoadState
    public var colimaState: ColimaState
    public var colimaPending: Bool
    public var gatewayPending: Bool
    public init(state: GameState?, pending: Int, workerRunning: Bool, jobs: [JobInfo],
                protectedIds: Set<String>, protectedNames: Set<String>,
                stateStatus: StatusLoadState = .missing, queueStatus: StatusLoadState = .missing,
                colimaState: ColimaState = .notInstalled, colimaPending: Bool = false,
                gatewayPending: Bool = false) {
        self.state = state
        self.pending = pending
        self.workerRunning = workerRunning
        self.jobs = jobs
        self.protectedIds = protectedIds
        self.protectedNames = protectedNames
        self.stateStatus = stateStatus
        self.queueStatus = queueStatus
        self.colimaState = colimaState
        self.colimaPending = colimaPending
        self.gatewayPending = gatewayPending
    }
    /// True when anything (jobs, colima, Hermes gateway) still needs restoring.
    public var hasPendingWork: Bool {
        pending > 0 || colimaPending || gatewayPending
    }
}

public struct ProcSample: Identifiable, Equatable, Sendable {
    public let pid: Int32
    public let name: String
    public let path: String
    public let cpuPct: Double
    /// Resident set size in bytes (`ri_resident_size`).
    public let rssBytes: UInt64
    /// Start-time identity (from proc_bsdinfo) so a confirmation/sample can be re-verified
    /// against pid reuse even when the executable path is identical.
    public let startSec: UInt64
    public let startUsec: UInt64
    public var id: Int32 { pid }
    public init(pid: Int32, name: String, path: String, cpuPct: Double, rssBytes: UInt64,
                startSec: UInt64 = 0, startUsec: UInt64 = 0) {
        self.pid = pid
        self.name = name
        self.path = path
        self.cpuPct = cpuPct
        self.rssBytes = rssBytes
        self.startSec = startSec
        self.startUsec = startUsec
    }
}

public struct SystemMetrics: Equatable, Sendable {
    public var cpuPct: Double?
    public var gpuPct: Int?
    public var gpuMemBytes: UInt64?
    public var freeMemPct: Int?
    public var memUsedPct: Int?
    public var swapUsed: String
    public var llama: [ProcSample]
    public var colimaRunning: Bool
    /// Three-state panel indicator (running / stopped / unknown when limactl evidence is missing).
    public var colimaActivity: ColimaActivity
    public init(cpuPct: Double? = nil, gpuPct: Int? = nil, gpuMemBytes: UInt64? = nil,
                freeMemPct: Int? = nil, memUsedPct: Int? = nil, swapUsed: String = "0 B",
                llama: [ProcSample] = [], colimaRunning: Bool = false,
                colimaActivity: ColimaActivity = .stopped) {
        self.cpuPct = cpuPct
        self.gpuPct = gpuPct
        self.gpuMemBytes = gpuMemBytes
        self.freeMemPct = freeMemPct
        self.memUsedPct = memUsedPct
        self.swapUsed = swapUsed
        self.llama = llama
        self.colimaRunning = colimaRunning
        self.colimaActivity = colimaActivity == .stopped && colimaRunning ? .running : colimaActivity
    }
}

public enum ProgressStage: String, Sendable {
    case locking
    case pausingJobs
    case unloadingModels
    case suspendingGateway
    case stoppingColima
    case writingState
    case startingGuard
    case resumingJobs
    case startingColima
    case flushingQueue
    case done
}

public struct ActionResult: Equatable, Sendable {
    public let ok: Bool
    public let output: String
    public init(ok: Bool, output: String) {
        self.ok = ok
        self.output = output
    }
}

public extension Notification.Name {
    /// Posted (cross-process) whenever game-mode.json is written or removed, so the menu-bar app
    /// can flip its icon without polling. The name must match JobStore's notification constant.
    static let gameConsoleModeChanged = Notification.Name("com.gameconsole.app.modeChanged")
}
