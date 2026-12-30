import Foundation

// Built-in agent compatibility catalog plus the optional user catalog
// (`<HERMES_HOME>/state/game-mode-agents.json`). Detection is data-driven: apps/processes/commands
// identify a provider; only providers with both pause and resume argv are task hooks.

/// Limits for a custom hook argv array (including argv[0]).
private let hookArgvMaxCount = 16
private let hookArgMaxLength = 512

/// argv[0] must name an executable: non-empty, bounded, no control characters (paths with spaces
/// are fine).
private func isValidHookExecutable(_ raw: String) -> Bool {
    guard !raw.isEmpty, raw.count <= hookArgMaxLength,
          !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    return raw.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
}

/// Validates a custom hook argv without rewriting it: order, literal values and empty arguments
/// are preserved (`tool pause --tag A --tag B` is never deduped, lowercased or trimmed). Any
/// violation (too many items, oversized argument, bad argv[0]) rejects the whole hook.
private func cleanHookArgv(_ argv: [String]?) -> [String]? {
    guard let argv, !argv.isEmpty, argv.count <= hookArgvMaxCount else { return nil }
    guard let exe = argv.first, isValidHookExecutable(exe) else { return nil }
    guard argv.allSatisfy({ $0.count <= hookArgMaxLength }) else { return nil }
    return argv
}

public struct AgentProvider: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var kind: String        // scheduler | model | app | cli | cloud
    public var apps: [String]      // desktop app names / bundle ids for optional graceful quit
    public var processes: [String] // CLI executable/argv basenames for optional graceful quit
    public var commands: [String]  // executables checked for hook availability
    public var pause: [String]?    // custom task pause argv (no shell)
    public var resume: [String]?   // custom task resume argv
    public var notes: String
    public var isHook: Bool { pause != nil && resume != nil }

    public init(id: String, name: String? = nil, kind: String = "cloud", apps: [String] = [],
                processes: [String] = [], commands: [String] = [], pause: [String]? = nil,
                resume: [String]? = nil, notes: String = "") {
        self.id = id
        self.name = name ?? id
        self.kind = kind
        self.apps = apps
        self.processes = processes
        self.commands = commands
        self.pause = pause
        self.resume = resume
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        name = (try c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        kind = (try c.decodeIfPresent(String.self, forKey: .kind)) ?? "cloud"
        apps = (try c.decodeIfPresent([String].self, forKey: .apps)) ?? []
        processes = (try c.decodeIfPresent([String].self, forKey: .processes)) ?? []
        commands = (try c.decodeIfPresent([String].self, forKey: .commands)) ?? []
        pause = try c.decodeIfPresent([String].self, forKey: .pause)
        resume = try c.decodeIfPresent([String].self, forKey: .resume)
        notes = (try c.decodeIfPresent(String.self, forKey: .notes)) ?? ""
    }

    /// Drops malformed entries and caps field sizes so hostile catalogs cannot bloat state/logs.
    func sanitized() -> AgentProvider? {
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validID = cleanID.count <= 48 && !cleanID.isEmpty
            && cleanID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        guard validID else { return nil }
        func clean(_ list: [String]) -> [String] {
            var seen = Set<String>(), out: [String] = []
            for raw in list {
                let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !v.isEmpty, v.count <= 512, seen.insert(v.lowercased()).inserted else { continue }
                out.append(v)
                if out.count >= 16 { break }
            }
            return out
        }
        let kinds: Set<String> = ["scheduler", "model", "app", "cli", "cloud"]
        var p = self
        p.id = cleanID
        p.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.name.isEmpty { p.name = cleanID }
        p.kind = kinds.contains(kind.lowercased()) ? kind.lowercased() : "cloud"
        p.apps = clean(apps)
        p.processes = clean(processes)
        p.commands = clean(commands)
        if let pa = cleanHookArgv(pause), let re = cleanHookArgv(resume) {
            p.pause = pa
            p.resume = re
        } else {
            p.pause = nil
            p.resume = nil
        }
        p.notes = String(notes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        return p
    }
}

struct AgentCatalogFile: Decodable {
    var version: Int?
    var replaceBuiltin: Bool?
    var providers: [AgentProvider]
    enum CodingKeys: String, CodingKey {
        case version, providers
        case replaceBuiltin = "replace_builtin"
    }
}

public enum AgentCatalog {
    static let builtinJSON = #"""
    {
      "version": 1,
      "providers": [
        {"id":"claude-cowork","name":"Claude Cowork","kind":"app","apps":["Claude","com.anthropic.claudefordesktop"],"notes":"Cloud/desktop agent; no local scheduler pause API."},
        {"id":"chatgpt-work","name":"ChatGPT Work","kind":"app","apps":["ChatGPT","com.openai.codex","com.openai.chat"],"notes":"Cloud Tasks are not locally pausable."},
        {"id":"gemini","name":"Gemini","kind":"app","apps":["Gemini"],"notes":"Cloud service; no local scheduler API."},
        {"id":"perplexity-comet","name":"Perplexity Comet","kind":"app","apps":["Comet","Perplexity"],"notes":"Browser agent; optional graceful quit only."},
        {"id":"microsoft-copilot","name":"Microsoft Copilot","kind":"app","apps":["Microsoft Copilot","Copilot"],"notes":"Cloud service; no local scheduler API."},
        {"id":"manus","name":"Manus","kind":"app","apps":["Manus"],"notes":"Cloud agent; no local scheduler API."},
        {"id":"doubao-work","name":"豆包工作","kind":"app","apps":["Doubao","豆包","com.bot.neotix.doubao"],"processes":["doubao"],"notes":"Desktop app detect/quit; cloud work tasks untouched."},
        {"id":"kimi-work","name":"Kimi Work","kind":"app","apps":["Kimi","Kimi Work"],"notes":"Cloud/desktop; no local scheduler API."},
        {"id":"workbuddy","name":"WorkBuddy","kind":"app","apps":["WorkBuddy"],"notes":"Detect/optional quit only."},
        {"id":"qoderwork","name":"QoderWork","kind":"app","apps":["QoderWork","Qoder"],"commands":["qoder"],"processes":["qoder"],"notes":"Detect/optional quit only."},
        {"id":"nami-work","name":"纳米 Work","kind":"app","apps":["纳米 Work","纳米Work","Nami Work"],"notes":"Detect/optional quit only."},
        {"id":"lobsterai","name":"LobsterAI","kind":"app","apps":["LobsterAI"],"notes":"Detect/optional quit only."},
        {"id":"claude-code","name":"Claude Code","kind":"cli","commands":["claude"],"processes":["claude"],"notes":"CLI agent; no scheduler hook by default."},
        {"id":"codex","name":"Codex","kind":"cli","commands":["codex"],"processes":["codex"],"notes":"CLI agent; no scheduler hook by default."},
        {"id":"cursor","name":"Cursor","kind":"app","apps":["Cursor"],"commands":["cursor"],"processes":["cursor"],"notes":"IDE agent; optional graceful quit only."},
        {"id":"cline","name":"Cline","kind":"app","commands":["cline"],"processes":["cline"],"notes":"VS Code extension/optional CLI; no standalone app to quit."},
        {"id":"windsurf","name":"Windsurf","kind":"app","apps":["Windsurf"],"commands":["windsurf"],"processes":["windsurf"],"notes":"IDE agent; optional graceful quit only."},
        {"id":"trae","name":"Trae","kind":"app","apps":["Trae","Trae CN"],"commands":["trae"],"processes":["trae"],"notes":"IDE agent; optional graceful quit only."},
        {"id":"opencode","name":"OpenCode","kind":"cli","commands":["opencode"],"processes":["opencode"],"notes":"CLI agent; no scheduler hook by default."},
        {"id":"google-antigravity","name":"Google Antigravity","kind":"app","apps":["Antigravity","Google Antigravity"],"commands":["antigravity"],"processes":["antigravity"],"notes":"IDE agent; optional graceful quit only."},
        {"id":"gemini-cli","name":"Gemini CLI","kind":"cli","commands":["gemini"],"processes":["gemini"],"notes":"CLI agent; no scheduler hook by default."},
        {"id":"kimi-code","name":"Kimi Code","kind":"cli","commands":["kimi"],"processes":["kimi"],"notes":"CLI agent; no scheduler hook by default."},
        {"id":"github-copilot-agent","name":"GitHub Copilot Agent","kind":"cli","commands":["copilot"],"processes":["copilot"],"notes":"Cloud/CLI agent; no local scheduler hook."},
        {"id":"hermes","name":"Hermes","kind":"scheduler","apps":["Hermes"],"commands":["hermes"],"processes":["hermes"],"notes":"Native scheduled-task adapter (cron jobs.json)."},
        {"id":"openclaw","name":"OpenClaw","kind":"scheduler","apps":["OpenClaw"],"commands":["openclaw"],"processes":["openclaw"],"notes":"Local gateway; add a custom hook for task pause/resume."},
        {"id":"ollama","name":"Ollama","kind":"model","apps":["Ollama","com.electron.ollama"],"commands":["ollama"],"processes":["ollama"],"notes":"Model engines unloaded via llama-server; app quit optional."},
        {"id":"lm-studio","name":"LM Studio","kind":"model","apps":["LM Studio"],"commands":["lms"],"processes":["lmstudio","lm-studio"],"notes":"App quit optional; llama-server runners unloaded."},
        {"id":"jan","name":"Jan","kind":"model","apps":["Jan"],"commands":["jan"],"processes":["jan"],"notes":"App quit optional; llama-server runners unloaded."},
        {"id":"power-automate-desktop","name":"Power Automate Desktop","kind":"app","apps":["Power Automate Desktop","Power Automate"],"notes":"Flows have no local pause CLI; add a custom hook."},
        {"id":"zapier","name":"Zapier","kind":"cloud","notes":"Cloud workflows; not locally pausable."},
        {"id":"make","name":"Make","kind":"cloud","notes":"Cloud workflows; not locally pausable."},
        {"id":"splash","name":"Splash","kind":"model","apps":["Splash","ai.inco.splash"],"commands":["splash"],"processes":["splash"],"notes":"Native engine/server unload; app quit optional."}
      ]
    }
    """#

    static let builtin: [AgentProvider] = {
        guard let data = builtinJSON.data(using: .utf8),
              let file = try? JSONDecoder().decode(AgentCatalogFile.self, from: data) else { return [] }
        return file.providers.compactMap { $0.sanitized() }
    }()

    /// Built-ins merged with the user catalog (same id replaces; replace_builtin starts empty).
    static func load(_ env: HermesEnv) -> (providers: [AgentProvider], warning: String?) {
        var list = builtin
        guard FileManager.default.fileExists(atPath: env.agentCatalogFile.path) else { return (list, nil) }
        guard let data = try? Data(contentsOf: env.agentCatalogFile),
              let file = try? JSONDecoder().decode(AgentCatalogFile.self, from: data) else {
            return (list, "user agent catalog unreadable: \(env.agentCatalogFile.path); using built-ins only")
        }
        if file.replaceBuiltin == true { list = [] }
        var index: [String: Int] = [:]
        for (i, p) in list.enumerated() { index[p.id] = i }
        for raw in file.providers {
            guard let p = raw.sanitized() else { continue }
            if let i = index[p.id] { list[i] = p } else { index[p.id] = list.count; list.append(p) }
        }
        if list.count > 64 {
            list = Array(list.prefix(64))
            return (list, "user agent catalog truncated to 64 providers")
        }
        return (list, nil)
    }

    static func executableExists(_ raw: String, env: HermesEnv) -> Bool {
        let cmd = (raw as NSString).expandingTildeInPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return false }
        if cmd.contains("/") { return FileManager.default.isExecutableFile(atPath: cmd) }
        let path = env.childEnvironment()["PATH"] ?? ""
        return HermesEnv.findInPath(cmd, env: ["PATH": path]) != nil
    }

    /// Hooks run only when their executable is installed (commands, else the pause argv[0]).
    static func isAvailable(_ provider: AgentProvider, env: HermesEnv) -> Bool {
        let checks = provider.commands.isEmpty ? (provider.pause?.first.map { [$0] } ?? []) : provider.commands
        return checks.contains { executableExists($0, env: env) }
    }
}

/// Pseudo job ids (`provider:<id>`) let custom task hooks reuse the existing staggered restore
/// queue, retries, sleep re-stagger and failure notifications.
enum ProviderHook {
    static let prefix = "provider:"
    static func jobID(_ providerID: String) -> String { prefix + providerID }
    static func providerID(from jobID: String) -> String? {
        guard jobID.hasPrefix(prefix) else { return nil }
        let id = String(jobID.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }
    static func isProviderJob(_ jobID: String) -> Bool { providerID(from: jobID) != nil }
    static func pause(_ provider: AgentProvider, env: HermesEnv) -> Bool { run(provider.pause, env: env) }
    static func resume(_ provider: AgentProvider, env: HermesEnv) -> Bool { run(provider.resume, env: env) }
    static func resume(id: String, env: HermesEnv) -> Bool {
        guard let provider = AgentCatalog.load(env).providers.first(where: { $0.id == id }) else { return false }
        return resume(provider, env: env)
    }
    private static func run(_ argv: [String]?, env: HermesEnv) -> Bool {
        guard let argv, let exe = argv.first, !exe.isEmpty else { return false }
        return ProcessRunner.runAndWait(exe, args: Array(argv.dropFirst()), env: env, timeout: 30).status == 0
    }
}
