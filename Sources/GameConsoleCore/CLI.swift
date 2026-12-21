import Foundation
import Darwin

public enum CLI {
    static let version = "GameConsole 1.4.1"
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
        if let state = report.state, state.on {
            out("mode: game mode ON since \(state.since)")
            for paused in state.pausedJobs {
                out("  paused: \(paused.name) (\(paused.id))")
            }
            if state.gatewaySuspended {
                out("Hermes gateway: suspended (launchd)")
            }
        } else {
            out("mode: normal")
        }
        if metrics.llama.isEmpty {
            out("loaded models: none")
        } else {
            out("loaded models: \(metrics.llama.count) local model runner(s)")
        }
        if env.colimaBin == nil {
            out("colima: not installed")
        } else if ProcessRunner.colimaStatus(env) == 0 {
            out("colima: running")
        } else {
            out("colima: stopped")
        }
        if FileManager.default.fileExists(atPath: env.queueFile.path) {
            if report.workerRunning {
                out("restore queue: \(report.pending) pending (worker running)")
            } else {
                out("restore queue: \(report.pending) pending (worker NOT running — use: game-mode off --now)")
            }
        } else {
            out("restore queue: none")
        }
        out("free memory: \(metrics.freeMemPct.map { "\($0)%" } ?? "unknown")")
        return 0
    }
    static func out(_ line: String) {
        print(line)
        fflush(stdout)
    }
    static func err(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
