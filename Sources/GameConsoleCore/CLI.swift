import Foundation
import Darwin

public enum CLI {
    static let version = "GameConsole 1.4.2"
    static let usageText = """
    \(version) (game-mode) — free CPU, GPU and RAM before a game session
    usage:
      game-mode on [--dry-run]    pause scheduled jobs, unload local models, stop colima
      game-mode off [--now]       restore what game mode paused (staggered; --now = all at once)
      game-mode status            show current mode and system state
      game-mode --help            show this help
      game-mode --version         show the version
    """
    public static func isCLIInvocation(argv0: String, args: [String]) -> Bool {
        if (argv0 as NSString).lastPathComponent == "game-mode" { return true }
        guard let first = args.first else { return false }
        return ["on", "off", "status", "--help", "-h", "--version", "-v", "--guard", "--restore-worker"].contains(first)
    }
    public static func run(args: [String]) -> Int32 {
        guard let command = args.first else {
            out(usageText)
            return 0
        }
        let rest = Array(args.dropFirst())
        switch command {
        case "-h", "--help":
            if let extra = rest.first(where: { !$0.isEmpty }) {
                err("error: unknown argument: \(extra)")
                return 2
            }
            out(usageText)
            return 0
        case "-v", "--version":
            if let extra = rest.first(where: { !$0.isEmpty }) {
                err("error: unknown argument: \(extra)")
                return 2
            }
            out(version)
            return 0
        case "on":
            var dryRun = false
            for arg in rest {
                if arg == "--dry-run" {
                    dryRun = true
                } else if !arg.isEmpty {
                    err("error: unknown flag: \(arg)")
                    return 2
                }
            }
            let engine = GameEngine()
            let result = engine.turnOn(dryRun: dryRun, progress: printProgress)
            out(result.output)
            return result.ok ? 0 : 1
        case "off":
            var now = false
            for arg in rest {
                if arg == "--now" {
                    now = true
                } else if !arg.isEmpty {
                    err("error: unknown flag: \(arg)")
                    return 2
                }
            }
            let engine = GameEngine()
            let result = engine.turnOff(now: now, progress: printProgress)
            out(result.output)
            return result.ok ? 0 : 1
        case "status":
            if let extra = rest.first(where: { !$0.isEmpty }) {
                err("error: unknown flag: \(extra)")
                return 2
            }
            return runStatus()
        case "--guard":
            return GameEngine().runGuard()
        case "--restore-worker":
            return GameEngine().runRestoreWorker()
        default:
            err("error: unknown command: \(command)")
            err(usageText)
            return 2
        }
    }
    // MARK: - Helpers
    static func printProgress(_ stage: ProgressStage) {
        guard let label = stageLabel(stage) else { return }
        out("-> \(label)")
    }
    static func stageLabel(_ stage: ProgressStage) -> String? {
        switch stage {
        case .locking: return nil
        case .pausingJobs: return "pausing jobs"
        case .unloadingModels: return "unloading models"
        case .suspendingGateway: return "suspending Hermes gateway"
        case .stoppingColima: return "stopping colima"
        case .writingState: return "writing state"
        case .startingGuard: return "starting guard"
        case .resumingJobs: return "resuming jobs"
        case .startingColima: return "starting colima"
        case .flushingQueue: return "flushing restore queue"
        case .done: return nil
        }
    }
    static func runStatus() -> Int32 {
        let engine = GameEngine()
        let env = engine.env
        let report = engine.status()
        let metrics = Sampler().sampleSystem()
        let result = buildStatusLines(report: report, env: env, metrics: metrics)
        for line in result.lines { out(line) }
        return result.hasUnknown ? 1 : 0
    }
    /// Builds the status output. Returns `hasUnknown = true` when a critical piece of state
    /// (state file, restore queue, colima) could not be determined, so the CLI exits non-zero.
    static func buildStatusLines(report: StatusReport, env: HermesEnv,
                                 metrics: SystemMetrics) -> (lines: [String], hasUnknown: Bool) {
        var lines: [String] = []
        var hasUnknown = false
        switch report.stateStatus {
        case .ok:
            if let state = report.state, state.on {
                lines.append("mode: game mode ON since \(state.since)")
                for paused in state.pausedJobs {
                    lines.append("  paused: \(paused.name) (\(paused.id))")
                }
                if state.gatewaySuspended {
                    lines.append("Hermes gateway: suspended (launchd)")
                }
            } else {
                lines.append("mode: normal")
            }
        case .missing:
            lines.append("mode: normal")
        case .corrupt:
            lines.append("mode: unknown (state file is corrupt: \(env.stateFile.path))")
            hasUnknown = true
        case .unreadable(let why):
            lines.append("mode: unknown (could not read state file \(env.stateFile.path): \(why))")
            hasUnknown = true
        }
        if metrics.llama.isEmpty {
            lines.append("loaded models: none")
        } else {
            lines.append("loaded models: \(metrics.llama.count) local model runner(s)")
        }
        switch report.colimaState {
        case .notInstalled:
            lines.append("colima: not installed")
        case .running:
            lines.append("colima: running")
        case .stopped:
            lines.append("colima: stopped")
        case .unknown(let why):
            lines.append("colima: unknown (\(why))")
            hasUnknown = true
        }
        switch report.queueStatus {
        case .missing:
            lines.append("restore queue: none")
        case .corrupt:
            lines.append("restore queue: corrupt (\(env.queueFile.path))")
            hasUnknown = true
        case .unreadable(let why):
            lines.append("restore queue: unreadable (\(why))")
            hasUnknown = true
        case .ok:
            var parts: [String] = []
            parts.append(report.pending > 0 ? "\(report.pending) pending" : "0 jobs pending")
            if report.colimaPending { parts.append("colima restore pending") }
            if report.gatewayPending { parts.append("Hermes gateway restore pending") }
            let detail = parts.joined(separator: ", ")
            if report.workerRunning {
                lines.append("restore queue: \(detail) (worker running)")
            } else {
                lines.append("restore queue: \(detail) (worker NOT running — use: game-mode off --now)")
            }
        }
        lines.append("free memory: \(metrics.freeMemPct.map { "\($0)%" } ?? "unknown")")
        return (lines, hasUnknown)
    }
    static func out(_ line: String) {
        print(line)
        fflush(stdout)
    }
    static func err(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
