import Foundation
import AppKit

/// Optional graceful shutdown of local agent apps/CLIs (Settings → "Quit local agent apps",
/// default off). Never force-kills and never touches our own process or its ancestors.
enum AgentControl {
    struct ProcessTarget {
        let identity: ProcessTable.ProcIdentity
        let name: String
    }

    static func appMatches(provider: AgentProvider, bundleID: String?, name: String?,
                           executable: String?) -> Bool {
        guard provider.kind != "cloud", !provider.apps.isEmpty else { return false }
        let needles = Set(provider.apps.map { $0.lowercased() })
        return [bundleID, name, executable].compactMap { $0?.lowercased() }.contains { needles.contains($0) }
    }

    static func processMatches(provider: AgentProvider, name: String, args: [String]) -> Bool {
        guard provider.kind != "cloud", !provider.processes.isEmpty else { return false }
        let needles = Set(provider.processes.map { $0.lowercased() })
        if needles.contains(name.lowercased()) { return true }
        return args.contains { needles.contains(ProcessTable.baseName($0).lowercased()) }
    }

    static func quitTargets(_ providers: [AgentProvider],
                            excludingProcessProviderIDs: Set<String> = [])
        -> (apps: [NSRunningApplication], processes: [ProcessTarget]) {
        let candidates = providers.filter {
            $0.kind != "cloud" && (!$0.apps.isEmpty || !$0.processes.isEmpty)
        }
        guard !candidates.isEmpty else { return ([], []) }
        let own = getpid()
        let ancestors = ProcessTable.ancestorPIDs()
        let appProviders = candidates.filter { !$0.apps.isEmpty }
        var apps: [NSRunningApplication] = []
        if !appProviders.isEmpty {
            for app in NSWorkspace.shared.runningApplications {
                let pid = app.processIdentifier
                guard pid > 0, pid != own, !ancestors.contains(pid), !app.isTerminated,
                      app.activationPolicy != .prohibited else { continue }
                if appProviders.contains(where: {
                    appMatches(provider: $0, bundleID: app.bundleIdentifier, name: app.localizedName,
                               executable: app.executableURL?.lastPathComponent)
                }) {
                    apps.append(app)
                }
            }
        }
        let procProviders = candidates.filter {
            !$0.processes.isEmpty && !excludingProcessProviderIDs.contains($0.id)
        }
        var processes: [ProcessTarget] = []
        let needles = Set(procProviders.flatMap { $0.processes.map { $0.lowercased() } })
        let runtimes: Set<String> = ["node", "bun", "deno", "python", "python3", "sh", "bash", "zsh",
                                     "env", "ruby", "perl"]
        if !needles.isEmpty {
            let appPIDs = Set(apps.map { $0.processIdentifier })
            for p in ProcessTable.scanPaths() where p.pid > 1 && p.pid != own
                && !ancestors.contains(p.pid) && !appPIDs.contains(p.pid) {
                let lname = p.name.lowercased()
                let direct = needles.contains(lname)
                let isRuntime = runtimes.contains(lname) || lname.hasPrefix("python")
                guard direct || isRuntime else { continue }
                let matched = direct || ProcessTable.arguments(of: p.pid).contains {
                    needles.contains(ProcessTable.baseName($0).lowercased())
                }
                if matched, let id = ProcessTable.identity(of: p.pid) {
                    processes.append(ProcessTarget(identity: id, name: p.name))
                }
            }
        }
        return (apps, processes)
    }

    static func quitPlan(_ providers: [AgentProvider],
                         excludingProcessProviderIDs: Set<String> = []) -> [String] {
        let targets = quitTargets(providers, excludingProcessProviderIDs: excludingProcessProviderIDs)
        let appNames = targets.apps.map { ($0.localizedName ?? $0.bundleIdentifier ?? "app") + " (app)" }
        let procNames = targets.processes.map { "\($0.name) (pid \($0.identity.pid))" }
        return appNames + procNames
    }

    static func quitLocalAgents(_ providers: [AgentProvider], log: (String) -> Void,
                                excludingProcessProviderIDs: Set<String> = []) {
        let targets = quitTargets(providers, excludingProcessProviderIDs: excludingProcessProviderIDs)
        if targets.apps.isEmpty && targets.processes.isEmpty {
            log("skip  no running local agent apps/processes")
            return
        }
        log("quit local agents: \(targets.apps.count) app(s), \(targets.processes.count) process(es)")
        var failed = 0
        for app in targets.apps {
            let name = app.localizedName ?? app.bundleIdentifier ?? "app"
            let pid = app.processIdentifier
            _ = app.terminate()
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline && !app.isTerminated && ProcessTable.isRunning(pid) {
                Thread.sleep(forTimeInterval: 0.1)
            }
            if app.isTerminated || !ProcessTable.isRunning(pid) {
                log("quit \(name) (app)")
            } else {
                failed += 1
                log("warn  \(name) (app) did not quit")
            }
        }
        if !targets.processes.isEmpty {
            for t in targets.processes where ProcessTable.matches(t.identity) { kill(t.identity.pid, SIGTERM) }
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline && targets.processes.contains(where: { ProcessTable.matches($0.identity) }) {
                Thread.sleep(forTimeInterval: 0.05)
            }
            for t in targets.processes {
                if ProcessTable.matches(t.identity) {
                    failed += 1
                    log("warn  \(t.name) (pid \(t.identity.pid)) still running")
                } else {
                    log("quit \(t.name) (pid \(t.identity.pid))")
                }
            }
        }
        if failed == 0 { log("quit local agents: done") }
    }
}
