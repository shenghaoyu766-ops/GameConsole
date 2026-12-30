import Foundation
import AppKit

/// Optional graceful shutdown of local agent apps/CLIs (Settings → "Quit local agent apps",
/// default off). Never force-kills and never touches our own process, its ancestors or local
/// model engines/servers (those belong to the model unload path only).
enum AgentControl {
    struct ProcessTarget {
        let identity: ProcessTable.ProcIdentity
        let name: String
    }

    /// Interpreter executables that launch another program named in their arguments.
    private static let runtimeNames: Set<String> = [
        "node", "bun", "deno", "python", "python3", "sh", "bash", "zsh", "env", "ruby", "perl",
    ]

    static func isRuntimeName(_ lname: String) -> Bool {
        runtimeNames.contains(lname) || lname.hasPrefix("python")
    }

    /// Interpreter flags that consume the next token as a value (`-m module`, `--require lib`).
    private static func valueFlags(for lname: String) -> Set<String> {
        if lname.hasPrefix("python") { return ["-m", "-W", "-X", "-Q", "--check-hash-based-pycs"] }
        if ["node", "bun", "deno"].contains(lname) {
            return ["-r", "--require", "--loader", "--import", "--experimental-loader",
                    "--config", "--import-map", "--conditions", "--env-file"]
        }
        if lname == "ruby" { return ["-r", "-I", "-E", "-F", "-C", "-x"] }
        if lname == "perl" { return ["-I", "-M", "-m"] }
        if ["sh", "bash", "zsh"].contains(lname) { return ["-o", "+o"] }
        return []
    }

    /// Interpreter flags whose value is inline code: there is no entry script to confirm.
    private static func inlineCodeFlags(for lname: String) -> Set<String> {
        if lname.hasPrefix("python") { return ["-c"] }
        if ["sh", "bash", "zsh"].contains(lname) { return ["-c"] }
        if ["node", "bun", "deno"].contains(lname) { return ["-e", "--eval", "-p", "--print"] }
        if lname == "ruby" || lname == "perl" { return ["-e"] }
        return []
    }

    private static func moduleEntry(_ module: String) -> String? {
        let first = module.split(separator: ".").first.map(String.init) ?? module
        return first.isEmpty ? nil : first
    }

    /// The entry argument of an interpreter argv (script path, module or command), or nil when
    /// it cannot be confirmed (inline code, stdin, unparsable flags).
    private static func entryArgument(name lname: String, args: [String]) -> String? {
        let inline = inlineCodeFlags(for: lname)
        let takesValue = valueFlags(for: lname)
        let moduleFlag = lname.hasPrefix("python") ? "-m" : nil
        var positionals: [String] = []
        var i = 0
        while i < args.count {
            let tok = args[i]
            if tok == "--" {
                positionals = Array(args[(i + 1)...])
                break
            }
            if !tok.hasPrefix("-") || tok == "-" {
                positionals = Array(args[i...])
                break
            }
            if inline.contains(tok) { return nil }
            if !tok.hasPrefix("--") && tok.count > 2 {
                // Clustered short flags (`-lc`, `-uc`): an inline-code flag means code, and a
                // clustered python `-m` takes the next token as the module.
                let flags = tok.dropFirst()
                if flags.contains("c"), lname.hasPrefix("python") || ["sh", "bash", "zsh"].contains(lname) {
                    return nil
                }
                if moduleFlag != nil, flags.contains("m") {
                    return i + 1 < args.count ? moduleEntry(args[i + 1]) : nil
                }
            }
            if tok == moduleFlag {
                guard i + 1 < args.count else { return nil }
                return moduleEntry(args[i + 1])
            }
            if takesValue.contains(tok) {
                i += 2
                continue
            }
            i += 1
        }
        guard var entry = positionals.first else { return nil }
        if ["bun", "deno"].contains(lname), ["run", "x", "exec", "test"].contains(entry) {
            guard let next = positionals.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return nil }
            entry = next
        }
        return entry
    }

    /// `env [-i] [NAME=VALUE...] command args...`: the command after the assignments is the entry
    /// (unwrapped recursively when it is itself an interpreter).
    private static func envEntries(_ rest: [String]) -> [String] {
        var tokens = rest
        while let head = tokens.first {
            if head == "--" { tokens.removeFirst(); break }
            if head == "-S" { return [] }
            if head.hasPrefix("-") {
                tokens.removeFirst()
                if ["-u", "-C", "--unset", "--chdir"].contains(head), !tokens.isEmpty { tokens.removeFirst() }
                continue
            }
            if let eq = head.firstIndex(of: "="), eq > head.startIndex, !head[..<eq].contains("/") {
                tokens.removeFirst()
                continue
            }
            break
        }
        guard let command = tokens.first else { return [] }
        let base = ProcessTable.baseName(command)
        if isRuntimeName(base.lowercased()), tokens.count > 1 {
            return interpreterEntries(name: base.lowercased(), args: tokens)
        }
        return [base.lowercased()]
    }

    /// Basenames (lowercased) an interpreter process really runs, decided only from the entry
    /// position of argv. Arguments outside that position never count: `python3 train.py
    /// --output /work/codex` runs `train.py`, not `codex`.
    static func interpreterEntries(name: String, args: [String]) -> [String] {
        let lname = name.lowercased()
        var rest = args
        if let first = rest.first, ProcessTable.baseName(first).lowercased() == lname {
            rest.removeFirst()
        }
        if lname == "env" { return envEntries(rest) }
        guard let entry = entryArgument(name: lname, args: rest) else { return [] }
        return [ProcessTable.baseName(entry).lowercased()]
    }

    static func appMatches(provider: AgentProvider, bundleID: String?, name: String?,
                           executable: String?) -> Bool {
        guard provider.kind != "cloud", !provider.apps.isEmpty else { return false }
        let needles = Set(provider.apps.map { $0.lowercased() })
        return [bundleID, name, executable].compactMap { $0?.lowercased() }.contains { needles.contains($0) }
    }

    /// Shared matcher for quitTargets and tests: a process matches only when it is the CLI
    /// itself (executable basename) or an interpreter whose entry argument is the CLI.
    static func processMatches(needles: Set<String>, name: String, args: [String]) -> Bool {
        guard !needles.isEmpty else { return false }
        let lname = name.lowercased()
        if needles.contains(lname) { return true }
        guard isRuntimeName(lname) else { return false }
        return interpreterEntries(name: lname, args: args).contains { needles.contains($0) }
    }

    static func processMatches(provider: AgentProvider, name: String, args: [String]) -> Bool {
        guard provider.kind != "cloud", !provider.processes.isEmpty else { return false }
        return processMatches(needles: Set(provider.processes.map { $0.lowercased() }),
                              name: name, args: args)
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
        if !needles.isEmpty {
            let appPIDs = Set(apps.map { $0.processIdentifier })
            // Local model engines/servers belong to the model unload path only; optional agent
            // quit must never SIGTERM them (e.g. unloadModels=false + quitAgentApps=true).
            let modelIdentities = ProcessTable.localModelProcesses().map { $0.id }
            for entry in ProcessTable.scanIdentities() where entry.identity.pid > 1
                && entry.identity.pid != own && !ancestors.contains(entry.identity.pid)
                && !appPIDs.contains(entry.identity.pid) {
                let id = entry.identity
                let lname = entry.name.lowercased()
                guard needles.contains(lname) || isRuntimeName(lname) else { continue }
                let args = needles.contains(lname) ? [] : ProcessTable.arguments(of: id.pid)
                guard processMatches(needles: needles, name: entry.name, args: args),
                      ProcessTable.matches(id),
                      !modelIdentities.contains(id) else { continue }
                processes.append(ProcessTarget(identity: id, name: entry.name))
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
            for t in targets.processes { ProcessTable.sendSignal(SIGTERM, to: t.identity) }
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
