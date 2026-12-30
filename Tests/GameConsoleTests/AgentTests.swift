import XCTest
import Foundation
import Darwin
@testable import GameConsoleCore

/// Data-driven agent catalog, custom task hooks (reusing the restore queue/worker) and optional
/// graceful quit of local agent apps/CLIs.
final class AgentTests: GameConsoleTestCase {

    private struct CatalogJSON: Encodable {
        let version: Int
        let replace_builtin: Bool
        let providers: [AgentProvider]
    }

    private func writeCatalog(_ fixture: TestFixture, _ providers: [AgentProvider],
                              replaceBuiltin: Bool = true) throws {
        let data = try JSONEncoder().encode(CatalogJSON(version: 1, replace_builtin: replaceBuiltin,
                                                       providers: providers))
        try FileManager.default.createDirectory(at: fixture.env.stateDir, withIntermediateDirectories: true)
        try data.write(to: fixture.env.agentCatalogFile)
    }

    private func saveSettings(_ fixture: TestFixture, _ mutate: (inout ConsoleSettings) -> Void) {
        var s = ConsoleSettings()
        s.unloadModels = false
        s.stopColima = false
        s.quitAgentApps = false
        mutate(&s)
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
    }

    private func makeHook(_ fixture: TestFixture, failPause: URL? = nil,
                          failResume: URL? = nil) throws -> (script: URL, log: URL) {
        let log = fixture.root.appendingPathComponent("hook.log")
        let script = fixture.root.appendingPathComponent("hook.sh")
        let pausePath = failPause?.path ?? "/nonexistent/pause"
        let resumePath = failResume?.path ?? "/nonexistent/resume"
        let text = """
        #!/bin/sh
        echo "$@" >> '\(log.path)'
        if [ "$1" = "pause" ] && [ -f '\(pausePath)' ]; then exit 1; fi
        if [ "$1" = "resume" ] && [ -f '\(resumePath)' ]; then exit 1; fi
        exit 0
        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, log)
    }

    // MARK: Catalog

    func testBuiltinCatalogCoversRequestedAgents() {
        let builtins = AgentCatalog.builtin
        let names = Set(builtins.map(\.name))
        let required = [
            "Claude Cowork", "ChatGPT Work", "Gemini", "Perplexity Comet", "Microsoft Copilot",
            "Manus", "豆包工作", "Kimi Work", "WorkBuddy", "QoderWork", "纳米 Work", "LobsterAI",
            "Claude Code", "Codex", "Cursor", "Cline", "Windsurf", "Trae", "OpenCode",
            "Google Antigravity", "Gemini CLI", "Kimi Code", "GitHub Copilot Agent", "Hermes",
            "OpenClaw", "Ollama", "LM Studio", "Jan", "Power Automate Desktop", "Zapier", "Make",
            "Splash",
        ]
        for name in required {
            XCTAssertTrue(names.contains(name), "missing built-in provider: \(name)")
        }
        XCTAssertEqual(Set(builtins.map(\.id)).count, builtins.count, "provider ids must be unique")
        XCTAssertTrue(builtins.filter { $0.isHook }.isEmpty, "built-ins must not run unverified shell hooks")
        XCTAssertEqual(builtins.first { $0.id == "hermes" }?.kind, "scheduler")
        XCTAssertEqual(builtins.first { $0.id == "zapier" }?.kind, "cloud")
        XCTAssertEqual(builtins.first { $0.id == "lm-studio" }?.kind, "model")
    }

    func testUserCatalogMergeOverrideReplaceAndValidation() throws {
        let fixture = try makeFixture(colima: false)
        let script = fixture.root.appendingPathComponent("hook.sh").path
        let user = [
            AgentProvider(id: " Demo ", name: "Demo", kind: "scheduler", commands: [script],
                          pause: [script, "pause"], resume: [script, "resume"]),
            AgentProvider(id: "cursor", name: "My Cursor", kind: "app", apps: ["MyCursor"]),
            AgentProvider(id: "bad id!", name: "Bad", kind: "scheduler"),
            AgentProvider(id: "nohook", name: "NoHook", kind: "scheduler", pause: [script, "pause"]),
            AgentProvider(id: "odd", name: "Odd", kind: "weird"),
        ]
        try writeCatalog(fixture, user, replaceBuiltin: false)
        let merged = AgentCatalog.load(fixture.env).providers
        XCTAssertNil(AgentCatalog.load(fixture.env).warning)
        XCTAssertEqual(merged.first { $0.id == "demo" }?.name, "Demo")
        XCTAssertEqual(merged.first { $0.id == "demo" }?.pause, [script, "pause"])
        XCTAssertEqual(merged.first { $0.id == "cursor" }?.name, "My Cursor")
        XCTAssertEqual(merged.filter { $0.id == "cursor" }.count, 1, "same id replaces built-in")
        XCTAssertNil(merged.first { $0.id == "bad id!" })
        XCTAssertFalse(merged.first { $0.id == "nohook" }?.isHook ?? true, "a pause-only entry is not a hook")
        XCTAssertEqual(merged.first { $0.id == "odd" }?.kind, "cloud")
        XCTAssertTrue(merged.contains { $0.id == "hermes" }, "built-ins kept when replace_builtin is false")

        try writeCatalog(fixture, [AgentProvider(id: "solo", name: "Solo", kind: "cli")], replaceBuiltin: true)
        XCTAssertEqual(AgentCatalog.load(fixture.env).providers.map(\.id), ["solo"])

        try Data("not json".utf8).write(to: fixture.env.agentCatalogFile)
        let corrupt = AgentCatalog.load(fixture.env)
        XCTAssertEqual(corrupt.providers.map(\.id), AgentCatalog.builtin.map(\.id))
        XCTAssertNotNil(corrupt.warning)

        let many = (0..<70).map { AgentProvider(id: "p\($0)", name: "P\($0)") }
        try writeCatalog(fixture, many, replaceBuiltin: true)
        let capped = AgentCatalog.load(fixture.env)
        XCTAssertEqual(capped.providers.count, 64)
        XCTAssertNotNil(capped.warning)
    }

    func testCatalogExecutableAvailability() throws {
        let fixture = try makeFixture(colima: false)
        let hook = try makeHook(fixture)
        let missing = AgentProvider(id: "missing", commands: ["/nonexistent/tool"])
        let installed = AgentProvider(id: "installed", commands: [hook.script.path])
        let pauseFallback = AgentProvider(id: "fallback", pause: [hook.script.path, "pause"],
                                          resume: [hook.script.path, "resume"])
        XCTAssertFalse(AgentCatalog.isAvailable(missing, env: fixture.env))
        XCTAssertTrue(AgentCatalog.isAvailable(installed, env: fixture.env))
        XCTAssertTrue(AgentCatalog.isAvailable(pauseFallback, env: fixture.env))
        XCTAssertFalse(AgentCatalog.isAvailable(AgentProvider(id: "empty"), env: fixture.env))
    }

    func testHookArgvIsPreservedVerbatim() throws {
        let fixture = try makeFixture(colima: false)
        let spaced = fixture.root.appendingPathComponent("dir with space")
        try FileManager.default.createDirectory(at: spaced, withIntermediateDirectories: true)
        let hook = spaced.appendingPathComponent("hook")
        try "#!/bin/sh\nexit 0\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

        let pause = [hook.path, "pause", "--tag", "A", "--tag", "B", "", "MiXeD", "--Dir", "/tmp/with space"]
        let resume = [hook.path, "resume", "--tag", "A", "--tag", "B"]
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo", kind: "scheduler", commands: [hook.path, hook.path, " "],
            pause: pause, resume: resume
        )])
        let loaded = try XCTUnwrap(AgentCatalog.load(fixture.env).providers.first { $0.id == "demo" })
        XCTAssertEqual(loaded.pause, pause, "hook argv must keep order, repeats, empty and literal args")
        XCTAssertEqual(loaded.resume, resume)
        XCTAssertEqual(loaded.commands, [hook.path], "commands still use the deduplicating clean()")
        XCTAssertTrue(loaded.isHook)
        XCTAssertTrue(AgentCatalog.isAvailable(loaded, env: fixture.env))
    }

    func testHookArgvLimitsRejectWholeHook() throws {
        let fixture = try makeFixture(colima: false)
        let script = fixture.root.appendingPathComponent("hook.sh").path
        let tooMany = [script, "pause"] + (0..<15).map { "--flag\($0)" }
        XCTAssertEqual(tooMany.count, 17)
        let longArg = [script, String(repeating: "x", count: 513)]
        let rejected: [(String, [String], [String])] = [
            ("too many args", tooMany, [script, "resume"]),
            ("oversized arg", [script, "pause"], longArg),
            ("empty argv0", ["", "pause"], [script, "resume"]),
            ("blank argv0", ["   ", "pause"], [script, "resume"]),
            ("control char argv0", ["/bin/sh\n", "pause"], [script, "resume"]),
            ("empty argv", [], [script, "resume"]),
        ]
        for (label, pause, resume) in rejected {
            try writeCatalog(fixture, [AgentProvider(id: "demo", name: "Demo", kind: "scheduler",
                                                     pause: pause, resume: resume)])
            let loaded = try XCTUnwrap(AgentCatalog.load(fixture.env).providers.first { $0.id == "demo" })
            XCTAssertNil(loaded.pause, "\(label): pause must be rejected")
            XCTAssertNil(loaded.resume, "\(label): resume must be rejected with it")
            XCTAssertFalse(loaded.isHook, label)
        }
        // Exactly at the limits is accepted.
        let atLimit = [script] + (0..<15).map { _ in String(repeating: "a", count: 512) }
        XCTAssertEqual(atLimit.count, 16)
        try writeCatalog(fixture, [AgentProvider(id: "demo", name: "Demo", kind: "scheduler",
                                                 pause: atLimit, resume: [script, "resume"])])
        let ok = try XCTUnwrap(AgentCatalog.load(fixture.env).providers.first { $0.id == "demo" })
        XCTAssertEqual(ok.pause, atLimit)
        XCTAssertTrue(ok.isHook)
    }

    func testHookRunnerPassesLiteralArgvToExecutable() throws {
        let fixture = try makeFixture(colima: false)
        let log = fixture.root.appendingPathComponent("argv.log")
        let hook = fixture.root.appendingPathComponent("argv-hook.sh")
        let text = """
        #!/bin/sh
        for a in "$@"; do printf '%s\\n' "$a"; done >> '\(log.path)'
        exit 0
        """
        try text.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let pause = [hook.path, "pause", "--tag", "A", "--tag", "B", "", "--Tag", "C"]
        try writeCatalog(fixture, [AgentProvider(id: "demo", name: "Demo", kind: "scheduler",
                                                 commands: [hook.path], pause: pause,
                                                 resume: [hook.path, "resume"])])
        let provider = try XCTUnwrap(AgentCatalog.load(fixture.env).providers.first { $0.id == "demo" })
        XCTAssertTrue(ProviderHook.pause(provider, env: fixture.env))
        XCTAssertEqual(fixture.readText(log), "pause\n--tag\nA\n--tag\nB\n\n--Tag\nC\n")
    }

    // MARK: Custom task hooks

    func testCustomProviderPauseRestoreAndStatus() throws {
        let fixture = try makeFixture(colima: false)
        let hook = try makeHook(fixture)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        saveSettings(fixture) { $0.pauseCron = true }
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("pause Demo Agent (provider:demo)"), on.output)
        XCTAssertEqual(fixture.readText(hook.log), "pause\n")
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs, [PausedJob(id: "provider:demo", name: "Demo Agent")])
        let status = engine.status()
        XCTAssertTrue(status.jobs.contains { $0.id == "provider:demo" && $0.name == "Demo Agent" && !$0.enabled },
                      "custom provider appears as a paused row in status/panel")

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(off.output.contains("resume Demo Agent (provider:demo)"), off.output)
        XCTAssertEqual(fixture.readText(hook.log), "pause\nresume\n")
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testPauseCronDisabledSkipsProviderHooks() throws {
        let fixture = try makeFixture(colima: false)
        let hook = try makeHook(fixture)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        saveSettings(fixture) { $0.pauseCron = false }
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("Hermes cron disabled in settings"), on.output)
        XCTAssertEqual(fixture.readText(hook.log), "")
        XCTAssertEqual(try XCTUnwrap(JobStore.loadState(fixture.env)).pausedJobs, [])
        XCTAssertTrue(engine.turnOff(now: true).ok)
    }

    func testProtectedProviderHookIsSkipped() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        let hook = try makeHook(fixture)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        saveSettings(fixture) { $0.pauseCron = true }
        let engine = fixture.engine
        XCTAssertTrue(engine.setProtected(jobID: "provider:demo", name: "Demo Agent", protected: true))

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(on.output.contains("pause Demo Agent"), on.output)
        XCTAssertEqual(fixture.readText(hook.log), "")
        XCTAssertEqual(try XCTUnwrap(JobStore.loadState(fixture.env)).pausedJobs, [])
        XCTAssertTrue(engine.turnOff(now: true).ok)
    }

    func testTurnOnAdoptsQueuedProviderWithoutRepeatingPause() throws {
        let fixture = try makeFixture(colima: false)
        let hook = try makeHook(fixture)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        saveSettings(fixture) { $0.pauseCron = true }
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 60, lastTick: now - 10, colimaPending: false,
            pending: [QueueJob(id: "provider:demo", name: "Demo Agent", order: 0,
                               due: now + 30, attempts: 0)]
        ))
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("adopted 1 pending restore job(s)"), on.output)
        XCTAssertEqual(fixture.readText(hook.log), "", "adopted provider must not be paused twice")
        XCTAssertNil(JobStore.loadQueue(fixture.env))
        XCTAssertEqual(try XCTUnwrap(JobStore.loadState(fixture.env)).pausedJobs,
                       [PausedJob(id: "provider:demo", name: "Demo Agent")])
        XCTAssertTrue(engine.turnOff(now: true).ok)
        XCTAssertEqual(fixture.readText(hook.log), "resume\n")
    }

    func testCustomProviderPauseFailureIsNonFatalAndNotRecorded() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        let failPause = fixture.root.appendingPathComponent("fail-pause")
        let hook = try makeHook(fixture, failPause: failPause)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        try Data().write(to: failPause)
        saveSettings(fixture) { $0.pauseCron = true }
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("warn  could not pause Demo Agent (provider:demo)"), on.output)
        XCTAssertEqual(try XCTUnwrap(JobStore.loadState(fixture.env)).pausedJobs, [])
        XCTAssertEqual(fixture.readText(hook.log), "pause\n")

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertEqual(fixture.readText(hook.log), "pause\n", "failed pause must not be resumed")
    }

    func testCustomProviderRestoreRetryQueueAndFlush() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        let failResume = fixture.root.appendingPathComponent("fail-resume")
        let hook = try makeHook(fixture, failResume: failResume)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        saveSettings(fixture) { $0.pauseCron = true }
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        try Data().write(to: failResume)

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(off.output.contains("could not resume Demo Agent (provider:demo)"), off.output)
        XCTAssertTrue(off.output.contains("queued for retry"), off.output)
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertEqual(queue.pending.map(\.id), ["provider:demo"])
        XCTAssertNil(JobStore.loadState(fixture.env))

        try FileManager.default.removeItem(at: failResume)
        let flush = engine.resumeQueueNow()
        XCTAssertTrue(flush.ok, flush.output)
        XCTAssertTrue(flush.output.contains("resume Demo Agent (provider:demo)"), flush.output)
        XCTAssertNil(JobStore.loadQueue(fixture.env))
        XCTAssertEqual(fixture.readText(hook.log), "pause\nresume\nresume\n")
    }

    func testWorkerResumesProviderJobWithoutJobsFile() throws {
        let fixture = try makeFixture(colima: false)
        let hook = try makeHook(fixture)
        try writeCatalog(fixture, [AgentProvider(
            id: "demo", name: "Demo Agent", kind: "scheduler", commands: [hook.script.path],
            pause: [hook.script.path, "pause"], resume: [hook.script.path, "resume"]
        )])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 60, lastTick: now - 10, colimaPending: false,
            pending: [QueueJob(id: "provider:demo", name: "Demo Agent", order: 0, due: now - 5, attempts: 0)]
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.jobsFile.path))

        let rc = runWorkerInBackground(fixture.engine, timeout: 10)
        XCTAssertEqual(rc, 0)
        XCTAssertNil(JobStore.loadQueue(fixture.env))
        XCTAssertTrue(fixture.queueLogText.contains("resume Demo Agent ok"), fixture.queueLogText)
        XCTAssertEqual(fixture.readText(hook.log), "resume\n")
    }

    func testWorkerProviderFailureUsesCustomManualHint() throws {
        let fixture = try makeFixture(colima: false)
        let engine = fixture.engine
        let now = 1_000_000.0
        var job = QueueJob(id: "provider:ghost", name: "Ghost", order: 0, due: now, attempts: 0)
        for _ in 0..<11 {
            job = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: [], now: now))
        }
        XCTAssertNil(engine.workerHandleDueJob(job, jobs: [], now: now))
        XCTAssertTrue(fixture.queueLogText.contains("permanently failed"), fixture.queueLogText)
        XCTAssertTrue(fixture.queueLogText.contains("resume hook for provider:ghost in game-mode-agents.json"),
                      "the permanent-failure hint must name the provider id: \(fixture.queueLogText)")
    }

    // MARK: Optional graceful agent quit

    func testAgentControlMatchingAndAncestors() {
        let provider = AgentProvider(id: "x", name: "X", kind: "app", apps: ["Claude", "com.example.X"],
                                     processes: ["claude"])
        XCTAssertFalse(AgentControl.appMatches(provider: provider, bundleID: "com.anthropic.claudefordesktop",
                                               name: nil, executable: nil))
        XCTAssertTrue(AgentControl.appMatches(provider: provider, bundleID: "com.example.x",
                                              name: "Other", executable: nil))
        XCTAssertTrue(AgentControl.appMatches(provider: provider, bundleID: nil, name: "Claude", executable: nil))
        XCTAssertFalse(AgentControl.appMatches(provider: AgentProvider(id: "cloud", kind: "cloud", apps: ["Claude"]),
                                               bundleID: "com.example.x", name: "Claude", executable: nil))
        XCTAssertTrue(AgentControl.processMatches(provider: provider, name: "claude", args: []))
        XCTAssertTrue(AgentControl.processMatches(provider: provider, name: "node",
                                                  args: ["node", "/usr/local/bin/claude", "--resume"]))
        XCTAssertFalse(AgentControl.processMatches(provider: provider, name: "node", args: ["node", "server.js"]))
        let ancestors = ProcessTable.ancestorPIDs()
        XCTAssertTrue(ancestors.contains(getpid()))
        if getppid() > 1 { XCTAssertTrue(ancestors.contains(getppid())) }
    }

    func testGracefulQuitLocalAgentCLIOnlyWhenOptedIn() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        try writeCatalog(fixture, [AgentProvider(
            id: "demoagent", name: "DemoAgent", kind: "cli", processes: ["demoagent"],
            commands: ["demoagent"]
        )])
        let exe = try fixture.makeSleeper(named: "demoagent")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        try proc.run()
        defer { if proc.isRunning { proc.terminate(); proc.waitUntilExit() } }
        let pid = proc.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) { ProcessTable.isRunning(pid) })
        saveSettings(fixture) { $0.pauseCron = false }
        let engine = fixture.engine

        let off = engine.turnOn()
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(off.output.contains("skip  local agent quit disabled in settings"), off.output)
        XCTAssertTrue(ProcessTable.isRunning(pid), "default off must leave local agents running")
        XCTAssertTrue(engine.turnOff(now: true).ok)

        saveSettings(fixture) { s in
            s.pauseCron = false
            s.quitAgentApps = true
        }
        let dry = engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertTrue(dry.output.contains("plan  quit local agents: 1"), dry.output)
        XCTAssertTrue(ProcessTable.isRunning(pid), "dry run must not quit anything")

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("quit local agents: 0 app(s), 1 process(es)"), on.output)
        XCTAssertTrue(on.output.contains("quit demoagent (pid \(pid))"), on.output)
        XCTAssertTrue(fixture.waitUntil(timeout: 3) { !ProcessTable.isRunning(pid) })
        XCTAssertTrue(engine.turnOff(now: true).ok)
    }

    func testProcessMatchingUsesOnlyInterpreterEntryPoint() {
        let codex = AgentProvider(id: "codex", kind: "cli", processes: ["codex"])
        let claude = AgentProvider(id: "claude-code", kind: "cli", processes: ["claude"])
        // Arguments that merely mention the CLI are not the CLI.
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "python3",
                                                   args: ["python3", "train.py", "--output", "/work/codex"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "node",
                                                   args: ["node", "server.js", "--bin", "/usr/local/bin/codex"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "bash",
                                                   args: ["bash", "-c", "codex --version"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "bash",
                                                   args: ["bash", "-lc", "codex --version"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "python3",
                                                   args: ["python3", "-c", "import codex; codex.run()"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "python3",
                                                   args: ["python3", "-m", "train.codex", "--out", "/work"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "env",
                                                   args: ["env", "PYTHONPATH=/work/codex", "python3", "train.py"]))
        XCTAssertFalse(AgentControl.processMatches(provider: codex, name: "train",
                                                   args: ["train", "--output", "/work/codex"]))
        // Interpreter invocations that really run the CLI.
        XCTAssertTrue(AgentControl.processMatches(provider: codex, name: "node",
                                                  args: ["node", "/usr/local/bin/codex", "--resume"]))
        XCTAssertTrue(AgentControl.processMatches(provider: claude, name: "python3",
                                                  args: ["python3", "/opt/x/claude"]))
        XCTAssertTrue(AgentControl.processMatches(provider: codex, name: "python3",
                                                  args: ["python3", "-u", "-m", "codex", "run"]))
        XCTAssertTrue(AgentControl.processMatches(provider: codex, name: "python3",
                                                  args: ["python3", "-W", "ignore", "/usr/local/bin/codex"]))
        XCTAssertTrue(AgentControl.processMatches(provider: codex, name: "env",
                                                  args: ["env", "PYTHONUNBUFFERED=1", "python3", "/opt/x/codex"]))
        XCTAssertTrue(AgentControl.processMatches(provider: codex, name: "codex", args: []))
        // Cloud providers are never quit targets.
        let cloud = AgentProvider(id: "cloud", kind: "cloud", processes: ["codex"])
        XCTAssertFalse(AgentControl.processMatches(provider: cloud, name: "codex", args: []))
    }

    func testQuitTargetsExcludesOwnProcessAndAncestors() {
        var names: [String] = []
        let ownPath = ProcessTable.path(of: getpid())
        if !ownPath.isEmpty { names.append(ProcessTable.baseName(ownPath)) }
        let parent = getppid()
        if parent > 1 {
            let parentPath = ProcessTable.path(of: parent)
            if !parentPath.isEmpty { names.append(ProcessTable.baseName(parentPath)) }
        }
        XCTAssertFalse(names.isEmpty, "could not resolve own executable name")
        let provider = AgentProvider(id: "self", kind: "cli", processes: names)
        let targets = AgentControl.quitTargets([provider])
        XCTAssertFalse(targets.processes.contains { $0.identity.pid == getpid() })
        if parent > 1 {
            XCTAssertFalse(targets.processes.contains { $0.identity.pid == parent })
        }
    }

    func testQuitTargetsSkipsLocalModelProcesses() throws {
        let fixture = try makeFixture(colima: false)
        let splashProvider = AgentProvider(id: "splash", kind: "model", processes: ["splash"])
        let splashPath = try fixture.makeSleeper(named: "splash")
        let engine = Process()
        engine.executableURL = URL(fileURLWithPath: splashPath)
        engine.arguments = ["serve-native", "/m"]
        try engine.run()
        let cli = Process()
        cli.executableURL = URL(fileURLWithPath: splashPath)
        cli.arguments = ["--chat"]
        try cli.run()
        let serverPath = try fixture.makeSleeper(named: "python3")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: serverPath)
        server.arguments = ["-u", "-P", "-m", "server.server", "/m", "--model", "m",
                            "--binary", splashPath, "--port", "8099", "--serve-record", "/tmp/r.json"]
        try server.run()
        defer {
            for p in [engine, cli, server] where p.isRunning { p.terminate(); p.waitUntilExit() }
        }
        let ePID = engine.processIdentifier, cPID = cli.processIdentifier, sPID = server.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            ProcessTable.isRunning(ePID) && ProcessTable.isRunning(cPID) && ProcessTable.isRunning(sPID)
        })
        let models = ProcessTable.localModelProcesses()
        XCTAssertTrue(models.contains { $0.id.pid == ePID && $0.role == .splashEngine },
                      "sanity: fake engine is recognised as a local model process")
        XCTAssertTrue(models.contains { $0.id.pid == sPID && $0.role == .splashServer },
                      "sanity: fake Splash server wrapper is recognised")

        let targets = AgentControl.quitTargets([splashProvider])
        let pids = Set(targets.processes.map { $0.identity.pid })
        XCTAssertTrue(pids.contains(cPID), "a plain splash CLI is still an agent quit target")
        XCTAssertFalse(pids.contains(ePID), "the Splash engine is excluded from agent quit")
        XCTAssertFalse(pids.contains(sPID), "the Splash python server wrapper is excluded from agent quit")
    }

    func testUnloadDisabledWithQuitEnabledKeepsSplashEngineRunning() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        let provider = AgentProvider(id: "splash", name: "Splash", kind: "model", processes: ["splash"])
        try writeCatalog(fixture, [provider])
        let splashPath = try fixture.makeSleeper(named: "splash")
        let engine = Process()
        engine.executableURL = URL(fileURLWithPath: splashPath)
        engine.arguments = ["serve-native", "/m"]
        try engine.run()
        let serverPath = try fixture.makeSleeper(named: "python3")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: serverPath)
        server.arguments = ["-u", "-P", "-m", "server.server", "/m", "--model", "m",
                            "--binary", splashPath, "--port", "8099", "--serve-record", "/tmp/r.json"]
        try server.run()
        defer {
            for p in [engine, server] where p.isRunning { p.terminate(); p.waitUntilExit() }
        }
        let ePID = engine.processIdentifier, sPID = server.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            ProcessTable.isRunning(ePID) && ProcessTable.isRunning(sPID)
        })
        // Never let this test SIGTERM an unrelated splash-named process on a developer's host.
        let foreign = AgentControl.quitTargets([provider]).processes.filter { t in
            let pid = t.identity.pid
            return pid != ePID && pid != sPID && !ProcessTable.ancestorPIDs().contains(pid)
        }
        if !foreign.isEmpty {
            throw XCTSkip("unrelated splash-named process(es) running on this host: \(foreign.map { $0.identity.pid })")
        }

        // (unloadModels=true, quitAgentApps=true): the plan only unloads, never quits the engine.
        saveSettings(fixture) { s in
            s.pauseCron = false
            s.unloadModels = true
            s.quitAgentApps = true
            s.stopColima = false
        }
        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertTrue(dry.output.contains("plan  unload"), dry.output)
        XCTAssertFalse(dry.output.contains("(pid \(ePID))"), dry.output)
        XCTAssertFalse(dry.output.contains("(pid \(sPID))"), dry.output)
        XCTAssertTrue(ProcessTable.isRunning(ePID), "dry run must not unload anything")

        // (unloadModels=false, quitAgentApps=true): the reported bug — quit must leave them alone.
        saveSettings(fixture) { s in
            s.pauseCron = false
            s.unloadModels = false
            s.quitAgentApps = true
            s.stopColima = false
        }
        let on = fixture.engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(on.output.contains("(pid \(ePID))"), on.output)
        XCTAssertFalse(on.output.contains("(pid \(sPID))"), on.output)
        XCTAssertTrue(ProcessTable.isRunning(ePID), "engine must survive when model unload is disabled")
        XCTAssertTrue(ProcessTable.isRunning(sPID), "Splash server must survive when model unload is disabled")
        XCTAssertTrue(fixture.engine.turnOff(now: true).ok)
    }
}
