import XCTest
import Foundation
import Darwin
@testable import GameConsoleCore

final class EngineTests: GameConsoleTestCase {

    // MARK: a) turnOn pauses all enabled, skips disabled/protected, writes state, spawns guard

    func testTurnOnPausesEnabledSkipsDisabledAndProtected() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
            jobFixture("c", "Gamma", enabled: false, state: "paused", pausedAt: "2026-01-01T00:00:00+08:00"),
            jobFixture("d", "Delta"),
            jobFixture("e", "Epsilon", state: "paused", pausedAt: "2026-01-02T00:00:00+08:00"),
        ])
        let engine = fixture.engine
        engine.setProtected(jobID: "d", name: "Delta", protected: true)

        let result = engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("== game mode on =="))
        XCTAssertTrue(result.output.contains("pause Alpha (a)"), result.output)
        XCTAssertTrue(result.output.contains("pause Beta (b)"), result.output)
        XCTAssertTrue(result.output.contains("state written: \(fixture.env.stateFile.path)"), result.output)
        XCTAssertTrue(result.output.contains("free memory before:"), result.output)
        XCTAssertTrue(result.output.contains("free memory after:"), result.output)
        XCTAssertTrue(result.output.contains("ready. launch the game; \"game-mode off\" when you are done."), result.output)

        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertTrue(state.on)
        XCTAssertEqual(state.pausedJobs, [
            PausedJob(id: "a", name: "Alpha"),
            PausedJob(id: "b", name: "Beta"),
            PausedJob(id: "e", name: "Epsilon"),
        ])
        XCTAssertFalse(state.colimaStopped)
        XCTAssertNotNil(state.freeBefore)
        XCTAssertNotNil(state.freeAfter)
        XCTAssertFalse(state.since.isEmpty)
        XCTAssertTrue(state.since.contains("T"), "ISO-8601 local timestamp: \(state.since)")

        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.env.stateFile)) as? [String: Any])
        XCTAssertEqual(raw["version"] as? Int, 2)

        let jobs = fixture.readJobs()
        let byID = Dictionary(uniqueKeysWithValues: jobs.map { ($0["id"] as? String ?? "", $0) })
        XCTAssertEqual(byID["a"]?["enabled"] as? Bool, false)
        XCTAssertEqual(byID["a"]?["state"] as? String, "paused")
        XCTAssertNotNil(byID["a"]?["paused_at"] as? String)
        XCTAssertEqual(byID["b"]?["enabled"] as? Bool, false)
        XCTAssertEqual(byID["c"]?["enabled"] as? Bool, false)
        XCTAssertEqual(byID["c"]?["paused_at"] as? String, "2026-01-01T00:00:00+08:00", "originally disabled job untouched")
        XCTAssertEqual(byID["d"]?["enabled"] as? Bool, true, "protected job untouched")
        XCTAssertEqual(byID["e"]?["enabled"] as? Bool, false, "enabled=true wins over stale paused markers (hermes semantics)")

        let calls = fixture.calls
        XCTAssertTrue(calls.contains("cron pause a"), calls)
        XCTAssertTrue(calls.contains("cron pause b"), calls)
        XCTAssertTrue(calls.contains("cron pause e"), calls)
        XCTAssertFalse(calls.contains("cron pause c"), calls)
        XCTAssertFalse(calls.contains("cron pause d"), calls)
        XCTAssertTrue(calls.contains("cron cancel a"), calls)

        let guardSpawned = fixture.waitUntil { fixture.selfLogText.contains("--guard") }
        XCTAssertTrue(guardSpawned, "guard should be spawned: \(fixture.selfLogText)")
        XCTAssertTrue(fixture.actionLogText.contains("pause Alpha (a)"))
    }

    // MARK: P3: enabled=true with stale paused markers is active everywhere (UI, on, off)

    func testEnabledJobWithStalePauseMarkersIsActiveInUIAndEngine() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("e", "Epsilon", state: "paused", pausedAt: "2026-01-02T00:00:00+08:00"),
            jobFixture("d", "Delta", enabled: false, state: "paused", pausedAt: "2026-01-02T00:00:00+08:00"),
        ])
        let engine = fixture.engine
        var status = engine.status()
        var epsilon = try XCTUnwrap(status.jobs.first { $0.id == "e" })
        XCTAssertTrue(epsilon.enabled)
        XCTAssertTrue(epsilon.hasStalePauseMarkers)
        XCTAssertFalse(epsilon.isPaused, "engine semantics: enabled=true wins over stale paused markers")
        XCTAssertFalse(status.isPausedByGameMode(epsilon))
        XCTAssertEqual(epsilon.indicator(pausedByGameMode: status.isPausedByGameMode(epsilon)), .active,
                       "enabled job with stale markers must show green, not gray")
        let delta = try XCTUnwrap(status.jobs.first { $0.id == "d" })
        XCTAssertEqual(delta.indicator(pausedByGameMode: status.isPausedByGameMode(delta)), .disabled)

        // Engine pauses Epsilon like any enabled job...
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(fixture.calls.contains("cron pause e"), fixture.calls)
        status = engine.status()
        epsilon = try XCTUnwrap(status.jobs.first { $0.id == "e" })
        XCTAssertFalse(epsilon.enabled)
        XCTAssertTrue(status.isPausedByGameMode(epsilon))
        XCTAssertEqual(epsilon.indicator(pausedByGameMode: status.isPausedByGameMode(epsilon)),
                       .pausedByGameMode, "paused by game mode shows orange")

        // ...and restores it on off, back to active in both engine and UI.
        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertEqual(fixture.job("e")?["enabled"] as? Bool, true)
        status = engine.status()
        epsilon = try XCTUnwrap(status.jobs.first { $0.id == "e" })
        XCTAssertTrue(epsilon.enabled)
        XCTAssertEqual(epsilon.indicator(pausedByGameMode: status.isPausedByGameMode(epsilon)), .active)
    }

    // MARK: b) idempotent

    func testTurnOnIsIdempotent() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine

        let first = engine.turnOn()
        XCTAssertTrue(first.ok, first.output)
        let stateAfterFirst = try Data(contentsOf: fixture.env.stateFile)
        let callsAfterFirst = fixture.calls

        let second = engine.turnOn()
        XCTAssertTrue(second.ok)
        XCTAssertTrue(second.output.contains("game mode is already on"), second.output)
        XCTAssertTrue(second.output.contains(fixture.env.stateFile.path))
        XCTAssertEqual(try Data(contentsOf: fixture.env.stateFile), stateAfterFirst, "state unchanged")
        XCTAssertEqual(fixture.calls, callsAfterFirst, "no additional hermes calls")
    }

    // MARK: c) dry run

    func testTurnOnDryRunChangesNothing() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
            jobFixture("c", "Gamma", enabled: false, state: "paused"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 50, lastTick: now - 10, colimaPending: false,
            pending: [QueueJob(id: "z", name: "Zeta", order: 0, due: now + 60, attempts: 0)]
        ))
        let engine = fixture.engine

        let result = engine.turnOn(dryRun: true)
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("mode: game mode on (dry run)"), result.output)
        XCTAssertTrue(result.output.contains("free memory before:"), result.output)
        XCTAssertTrue(result.output.contains("plan  pause Alpha (a)"), result.output)
        XCTAssertTrue(result.output.contains("plan  pause Beta (b)"), result.output)
        XCTAssertTrue(result.output.contains("plan  adopt 1 pending restore job(s)"), result.output)
        XCTAssertTrue(result.output.contains("plan  stop colima"), result.output)
        XCTAssertTrue(result.output.contains("(dry run: nothing changed)"), result.output)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path), "no state written")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.env.queueFile.path), "queue untouched")
        let jobs = fixture.readJobs()
        XCTAssertEqual(jobs[0]["enabled"] as? Bool, true)
        XCTAssertEqual(jobs[1]["enabled"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.callsLog.path), "no hermes calls")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.selfLog.path), "no guard spawned")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path), "colima still running")
        XCTAssertFalse(fixture.colimaLogText.contains("stop"))
    }

    // MARK: d) llama-server unload

    /// Unload tests exercise the real process table; never kill a developer's live local model.
    private func skipIfHostHasLocalModels() throws {
        let running = ProcessTable.localModelProcesses()
        if !running.isEmpty {
            throw XCTSkip("quit \(running.count) running local model process(es) before running unload tests")
        }
    }

    func testTurnOnKillsFakeLlamaServer() throws {
        try skipIfHostHasLocalModels()
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        XCTAssertTrue(SettingsStore.save(fixture.env, ConsoleSettings()), "unloadModels defaults on")

        let llamaPath = fixture.root.appendingPathComponent("llama-server")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: llamaPath.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: llamaPath.path)

        let process = Process()
        process.executableURL = llamaPath
        process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let pid = process.processIdentifier

        let visible = fixture.waitUntil(timeout: 2) {
            ProcessTable.snapshot().contains { $0.pid == pid && $0.path.contains("llama-server") }
        }
        XCTAssertTrue(visible, "fake llama-server should be visible in the process table")

        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("unload models: ok (1 killed)"), result.output)

        let dead = fixture.waitUntil(timeout: 3) { !ProcessTable.isRunning(pid) }
        XCTAssertTrue(dead, "fake llama-server should be terminated")
        let guardSpawned = fixture.waitUntil { fixture.selfLogText.contains("--guard") }
        XCTAssertTrue(guardSpawned, "guard should be spawned: \(fixture.selfLogText)")
    }

    // MARK: P3: model reload wording matches what `off` actually restores

    func testModelReloadWordingMatchesOffBehaviour() throws {
        let zh = UserCopy.timeoutReminderBody(hours: 2, language: .zh)
        let en = UserCopy.timeoutReminderBody(hours: 2, language: .en)
        XCTAssertTrue(zh.contains("本地模型需按需重新加载"), zh)
        XCTAssertTrue(en.contains("reloaded on demand"), en)
        XCTAssertFalse(zh.contains("恢复定时任务和本地模型"), "reminder must not promise automatic model restore: \(zh)")
        XCTAssertFalse(en.contains("restore scheduled tasks and local models"), en)
        XCTAssertTrue(UserCopy.timeoutReminderTitle(.zh).contains("提醒"))
        XCTAssertFalse(UserCopy.timeoutReminderTitle(.en).isEmpty)

        try skipIfHostHasLocalModels()
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        XCTAssertTrue(SettingsStore.save(fixture.env, ConsoleSettings()), "unloadModels defaults on")
        let llamaPath = fixture.root.appendingPathComponent("llama-server")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: llamaPath.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: llamaPath.path)
        let model = Process()
        model.executableURL = llamaPath
        model.arguments = ["30"]
        try model.run()
        defer { if model.isRunning { model.terminate() } }
        let modelPID = model.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            ProcessTable.localModelProcesses().contains { $0.id.pid == modelPID }
        })

        let on = fixture.engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(fixture.waitUntil(timeout: 3) { !ProcessTable.isRunning(modelPID) },
                      "turnOn unloads the local model")
        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(off.output.contains(UserCopy.modelsNotRestoredNote), off.output)
        XCTAssertFalse(ProcessTable.isRunning(modelPID), "off never relaunches unloaded models")
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    // MARK: d2) Splash unload

    private func launch(_ path: String, _ args: [String]) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
        return p
    }

    func testTurnOnUnloadsSplashServerAndEngine() throws {
        try skipIfHostHasLocalModels()
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        XCTAssertTrue(SettingsStore.save(fixture.env, ConsoleSettings()), "unloadModels defaults on")
        let serverPath = try fixture.makeSleeper(named: "python3")
        let enginePath = try fixture.makeSleeper(named: "splash")
        let server = try launch(serverPath, [
            "-u", "-P", "-m", "server.server", "/models/x", "--model", "m",
            "--binary", enginePath, "--port", "8099", "--serve-record", "/tmp/r.json",
        ])
        let engine = try launch(enginePath, ["serve-native", "/models/x"])
        defer {
            for p in [server, engine] where p.isRunning { p.terminate(); p.waitUntilExit() }
        }
        let serverPID = server.processIdentifier
        let enginePID = engine.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            let detected = ProcessTable.localModelProcesses()
            return detected.contains { $0.id.pid == serverPID && $0.role == .splashServer }
                && detected.contains { $0.id.pid == enginePID && $0.role == .splashEngine }
        }, "fake Splash server and engine should be detected")

        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("unload models: ok (2 killed)"), result.output)
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            !ProcessTable.isRunning(serverPID) && !ProcessTable.isRunning(enginePID)
        }, "fake Splash server and engine should be terminated")
    }

    func testSplashLookalikesAreNotDetectedOrKilled() throws {
        try skipIfHostHasLocalModels()
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        XCTAssertTrue(SettingsStore.save(fixture.env, ConsoleSettings()), "unloadModels defaults on")
        let splashLookalike = try launch(try fixture.makeSleeper(named: "splash"), ["serve", "--port", "9"])
        let pythonLookalike = try launch(try fixture.makeSleeper(named: "python3"), [
            "-m", "other.server", "--serve-record", "r", "--binary", "b",
        ])
        defer {
            for p in [splashLookalike, pythonLookalike] where p.isRunning { p.terminate(); p.waitUntilExit() }
        }
        let sPID = splashLookalike.processIdentifier
        let pPID = pythonLookalike.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            let detected = ProcessTable.localModelProcesses()
            return ProcessTable.isRunning(sPID) && ProcessTable.isRunning(pPID)
                && !detected.contains { $0.id.pid == sPID || $0.id.pid == pPID }
        }, "lookalikes must not match the Splash signatures")

        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("skip  no local model processes"), result.output)
        XCTAssertTrue(ProcessTable.isRunning(sPID) && ProcessTable.isRunning(pPID), "lookalikes must survive")
    }

    func testDryRunSplashPlansUnloadWithoutKilling() throws {
        try skipIfHostHasLocalModels()
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([])
        XCTAssertTrue(SettingsStore.save(fixture.env, ConsoleSettings()), "unloadModels defaults on")
        let enginePath = try fixture.makeSleeper(named: "splash")
        let engine = try launch(enginePath, ["serve-native", "/models/x"])
        defer { if engine.isRunning { engine.terminate(); engine.waitUntilExit() } }
        let pid = engine.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            ProcessTable.localModelProcesses().contains { $0.id.pid == pid && $0.role == .splashEngine }
        })
        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertTrue(dry.output.contains("plan  unload 1 local model process(es)"), dry.output)
        XCTAssertTrue(ProcessTable.isRunning(pid), "dry run must not kill anything")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
    }

    // MARK: rollback on pause failure

    func testTurnOnRollsBackWhenAnyPauseFails() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
        ])
        setTestEnv("HOSTILE_FAIL_PAUSE_ID", "b")
        defer { setTestEnv("HOSTILE_FAIL_PAUSE_ID", nil) }

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, result.output)
        XCTAssertTrue(result.output.contains("pause Alpha (a)"), result.output)
        XCTAssertTrue(result.output.contains("error  could not pause Beta (b)"), result.output)
        XCTAssertTrue(result.output.contains("rollback: resuming the job(s) paused by this failed run"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path), "no state on failed turnOn")

        let calls = fixture.calls
        XCTAssertTrue(calls.contains("cron resume a"), "the job paused by the failed run must be resumed: \(calls)")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true, "the job that failed to pause is still enabled")
    }

    // MARK: e) colima stop

    func testTurnOnStopsRunningColimaAndHandlesMissingColima() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([])
        let engine = fixture.engine

        XCTAssertEqual(ProcessRunner.colimaStatus(fixture.env), 0)
        let result = engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("colima stopped"), result.output)

        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertTrue(state.colimaStopped)
        XCTAssertNotEqual(ProcessRunner.colimaStatus(fixture.env), 0)
        XCTAssertTrue(fixture.colimaLogText.contains("stop"))

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        let colimaRestarted = fixture.waitUntil(timeout: 3) {
            FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path)
        }
        XCTAssertTrue(colimaRestarted, "off --now should start colima in the background")

        // Second run with colima not installed: must not crash or warn-fail.
        let env2 = HermesEnv(hermesHome: fixture.env.hermesHome, hermesBin: fixture.hermesPath, colimaBin: nil)
        let engine2 = GameEngine(env: env2, selfExecutable: fixture.selfPath)
        let result2 = engine2.turnOn()
        XCTAssertTrue(result2.ok, result2.output)
        XCTAssertTrue(result2.output.contains("colima not installed"), result2.output)
        let state2 = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertFalse(state2.colimaStopped)
    }

    // MARK: f) turnOff --now

    func testTurnOffNowResumesExactlyPausedJobs() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
            jobFixture("c", "Gamma", enabled: false, state: "paused", pausedAt: "2026-01-01T00:00:00+08:00"),
            jobFixture("d", "Delta"),
        ])
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)

        // User re-enables Beta while game mode is on.
        try fixture.setJobEnabled(id: "b", enabled: true, state: "scheduled")

        let result = engine.turnOff(now: true)
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("== game mode off =="), result.output)
        XCTAssertTrue(result.output.contains("resume Alpha (a)"), result.output)
        XCTAssertTrue(result.output.contains("resume Delta (d)"), result.output)
        XCTAssertTrue(result.output.contains("skip  Beta (already active)"), result.output)
        XCTAssertTrue(result.output.contains("state cleared"), result.output)
        XCTAssertTrue(result.output.contains("free memory now:"), result.output)

        let calls = fixture.calls
        XCTAssertTrue(calls.contains("cron resume a"), calls)
        XCTAssertTrue(calls.contains("cron resume d"), calls)
        XCTAssertFalse(calls.contains("cron resume b"), "manually re-enabled job must not be resumed again: \(calls)")
        XCTAssertFalse(calls.contains("cron resume c"), "originally disabled job must stay untouched: \(calls)")

        let jobs = fixture.readJobs()
        let byID = Dictionary(uniqueKeysWithValues: jobs.map { ($0["id"] as? String ?? "", $0) })
        XCTAssertEqual(byID["a"]?["enabled"] as? Bool, true)
        XCTAssertEqual(byID["d"]?["enabled"] as? Bool, true)
        XCTAssertEqual(byID["b"]?["enabled"] as? Bool, true)
        XCTAssertEqual(byID["c"]?["enabled"] as? Bool, false)
        XCTAssertNil(byID["c"]?["paused_reason"])

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
    }

    // MARK: g) default turnOff writes staggered queue and spawns worker

    func testTurnOffDefaultWritesStaggeredQueueAndSpawnsWorker() throws {
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "1")
        defer { setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil) }

        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
        ])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)

        let before = Date().timeIntervalSince1970
        let result = engine.turnOff(now: false)
        let after = Date().timeIntervalSince1970
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("== game mode off =="), result.output)
        XCTAssertTrue(result.output.contains("restore queue: 2 job(s), colima already up"), result.output)
        XCTAssertTrue(result.output.contains("background worker armed"), result.output)
        XCTAssertTrue(result.output.contains("game-mode off --now"), result.output)
        XCTAssertTrue(result.output.contains("state cleared"), result.output)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertEqual(queue.version, 2)
        XCTAssertFalse(queue.colimaPending)
        XCTAssertEqual(queue.pending.count, 2)
        XCTAssertEqual(queue.pending.map { $0.id }, ["a", "b"])
        XCTAssertEqual(queue.pending.map { $0.order }, [0, 1])
        XCTAssertEqual(queue.pending[0].due - queue.started, 1.0, accuracy: 0.01)
        XCTAssertEqual(queue.pending[1].due - queue.started, 2.0, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(queue.started, before - 1)
        XCTAssertLessThanOrEqual(queue.started, after + 1)
        XCTAssertEqual(queue.lastTick, queue.started)

        let workerSpawned = fixture.waitUntil { fixture.selfLogText.contains("--restore-worker") }
        XCTAssertTrue(workerSpawned, "worker should be spawned: \(fixture.selfLogText)")

        let report = engine.status()
        XCTAssertEqual(report.pending, 2)
        XCTAssertFalse(report.workerRunning)
    }

    func testTurnOffDefaultWithNothingToResumeSkipsWorker() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        try fixture.setJobEnabled(id: "a", enabled: true, state: "scheduled")

        let result = engine.turnOff(now: false)
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("no paused jobs left to restore"), result.output)
        XCTAssertTrue(result.output.contains("state cleared"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
        XCTAssertFalse(fixture.selfLogText.contains("--restore-worker"))
    }

    // MARK: colima queue flag on default turnOff

    func testTurnOffDefaultQueuesColimaRestore() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
        ])
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("colima stopped"), on.output)

        let result = engine.turnOff(now: false)
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("restore queue: 2 job(s), colima queued"), result.output)
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertTrue(queue.colimaPending)
        XCTAssertEqual(queue.pending.count, 2)
    }

    // MARK: adoption / flush

    func testTurnOnAdoptsPendingQueue() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
            jobFixture("b", "Beta"),
        ])
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 100, lastTick: now - 20, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 10, attempts: 0)]
        ))
        let engine = fixture.engine

        let result = engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("adopted 1 pending restore job(s)"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
        XCTAssertFalse(fixture.calls.contains("cron pause a"), "adopted job is already paused")

        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs, [
            PausedJob(id: "a", name: "Alpha"),
            PausedJob(id: "b", name: "Beta"),
        ])

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(fixture.calls.contains("cron resume a"))
        XCTAssertTrue(fixture.calls.contains("cron resume b"))
    }

    func testOffNowWithoutStateFlushesPendingQueue() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 100, lastTick: now - 20, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 5, attempts: 0)]
        ))
        let engine = fixture.engine
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))

        let result = engine.turnOff(now: true)
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("resume Alpha (a)"), result.output)
        XCTAssertTrue(result.output.contains("restore queue cleared (1 resumed)"), result.output)
        XCTAssertTrue(fixture.calls.contains("cron resume a"))
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))

        let again = engine.resumeQueueNow()
        XCTAssertTrue(again.ok)
        XCTAssertEqual(again.output, "no restore queue")
    }

    func testResumeQueueNowSkipsAlreadyEnabledAndResumesColima() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        let now = Date().timeIntervalSince1970
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: true, state: "scheduled"),
            jobFixture("b", "Beta", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 100, lastTick: now - 20, colimaPending: true,
            pending: [
                QueueJob(id: "a", name: "Alpha", order: 0, due: now - 5, attempts: 0),
                QueueJob(id: "b", name: "Beta", order: 1, due: now - 4, attempts: 0),
                QueueJob(id: "gone", name: "Gone", order: 2, due: now - 3, attempts: 0),
            ]
        ))
        let engine = fixture.engine

        let result = engine.resumeQueueNow()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("skip  Alpha (already active)"), result.output)
        XCTAssertTrue(result.output.contains("skip  Gone (no longer exists)"), result.output)
        XCTAssertTrue(result.output.contains("resume Beta (b)"), result.output)
        XCTAssertTrue(result.output.contains("restore queue cleared (1 resumed)"), result.output)
        XCTAssertTrue(result.output.contains("colima starting in background"), result.output)

        let calls = fixture.calls
        XCTAssertFalse(calls.contains("cron resume a"), "already-enabled job must not be resumed: \(calls)")
        XCTAssertTrue(calls.contains("cron resume b"), calls)
        XCTAssertFalse(calls.contains("cron resume gone"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))

        let colimaStarted = fixture.waitUntil { FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path) }
        XCTAssertTrue(colimaStarted)
    }

    // MARK: P2-B item 2: identity-first scanning, fake snapshot races and per-signal re-check

    func testLocalModelProcessesRejectsIdentityChangedBetweenScanAndBind() {
        let fake = FakeProcessTable()
        let pid: Int32 = 5101
        let splashPath = "/tmp/gc-fake/splash"
        fake.add(id: ProcessTable.ProcIdentity(pid: pid, path: splashPath, startSec: 100, startUsec: 2),
                 args: [splashPath, "serve-native", "/m"])
        FakeProcessTable.install(fake)
        defer { FakeProcessTable.restore() }
        // Path changes between scanning the identity and re-verifying it after argv classification.
        fake.onIdentity = { pid, call in
            guard call == 2 else { return }
            fake.mutate(pid) { proc in
                proc.id = ProcessTable.ProcIdentity(pid: proc.id.pid, path: "/tmp/gc-fake/other",
                                                    startSec: proc.id.startSec,
                                                    startUsec: proc.id.startUsec)
            }
        }
        XCTAssertTrue(ProcessTable.localModelProcesses().isEmpty,
                      "a process whose path changed after the scan must not bind to the old role")
    }

    func testLocalModelProcessesRejectsReusedPidWithNewStartTime() {
        let fake = FakeProcessTable()
        let pid: Int32 = 5102
        let path = "/tmp/gc-fake/splash"
        fake.add(id: ProcessTable.ProcIdentity(pid: pid, path: path, startSec: 100, startUsec: 1),
                 args: [path, "serve-native", "/m"])
        FakeProcessTable.install(fake)
        defer { FakeProcessTable.restore() }
        fake.onIdentity = { pid, call in
            guard call == 2 else { return }
            fake.mutate(pid) { proc in
                proc.id = ProcessTable.ProcIdentity(pid: proc.id.pid, path: proc.id.path,
                                                    startSec: 101, startUsec: 1)
            }
        }
        XCTAssertTrue(ProcessTable.localModelProcesses().isEmpty,
                      "the same path with a new start time is a new process (pid reuse)")
        fake.onIdentity = nil
        let stable = ProcessTable.localModelProcesses()
        XCTAssertEqual(stable.map { $0.id.pid }, [pid])
        XCTAssertEqual(stable.first?.role, .splashEngine)
    }

    func testUnloadSendsKillOnlyWhenSameIdentitySurvivesTerm() throws {
        let fixture = try makeFixture(colima: false)
        let fake = FakeProcessTable()
        let pid: Int32 = 5103
        let python = "/tmp/gc-fake/python3"
        let engine = "/tmp/gc-fake/splash"
        fake.add(id: ProcessTable.ProcIdentity(pid: pid, path: python, startSec: 200, startUsec: 1),
                 args: [python, "-u", "-P", "-m", "server.server", "/m", "--model", "m",
                        "--binary", engine, "--port", "8099", "--serve-record", "/tmp/r.json"])
        FakeProcessTable.install(fake)
        defer { FakeProcessTable.restore() }
        // The process exits on TERM: no KILL may be sent to a pid that no longer matches.
        fake.onSignal = { pid, sig in
            if sig == SIGTERM { fake.mutate(pid) { $0.alive = false } }
        }
        var logs: [String] = []
        fixture.engine.unloadLocalModels { logs.append($0) }
        XCTAssertEqual(fake.signals.map { $0.sig }, [SIGTERM],
                       "TERM exit must not be followed by KILL")
        XCTAssertTrue(logs.contains { $0.contains("unload models: ok (1 killed)") },
                      logs.joined(separator: "\n"))
    }

    // MARK: P2-B item 3: manual termination binds identity and reports unconfirmed exit

    func testTerminateRejectsSamePathWithDifferentStartTime() throws {
        let fixture = try makeFixture(colima: false)
        let exe = try fixture.makeSleeper(named: "python3")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        try proc.run()
        let pid = proc.processIdentifier
        defer {
            if ProcessTable.isRunning(pid) { kill(pid, SIGKILL) }
            proc.waitUntilExit()
        }
        var captured: ProcessTable.ProcIdentity?
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            captured = ProcessTable.identity(of: pid)
            return captured.map { !$0.path.isEmpty && $0.startSec > 0 } ?? false
        })
        let id = try XCTUnwrap(captured)

        XCTAssertEqual(GameEngine.terminate(pid: pid, expectedPath: id.path,
                                            startSec: id.startSec + 1, startUsec: id.startUsec,
                                            observeExit: 0.1), .identityMismatch)
        XCTAssertTrue(ProcessTable.isRunning(pid), "a changed start time must not be signalled")
        XCTAssertEqual(GameEngine.terminate(pid: pid, expectedPath: id.path,
                                            startSec: id.startSec, startUsec: id.startUsec + 1,
                                            observeExit: 0.1), .identityMismatch)
        XCTAssertTrue(ProcessTable.isRunning(pid))
        XCTAssertEqual(GameEngine.terminate(pid: pid, expectedPath: id.path,
                                            startSec: id.startSec, startUsec: id.startUsec,
                                            observeExit: 1.0), .exited)
        XCTAssertFalse(ProcessTable.isRunning(pid))
    }

    func testTerminateReportsStillRunningWhenProcessIgnoresTerm() throws {
        let fixture = try makeFixture(colima: false)
        let ready = fixture.root.appendingPathComponent("stubborn.ready")
        let src = fixture.root.appendingPathComponent("stubborn.c")
        let exe = fixture.root.appendingPathComponent("python3").path
        let code = """
        #include <signal.h>
        #include <stdio.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            (void)argc;
            signal(SIGTERM, SIG_IGN);
            FILE *f = argv[1] ? fopen(argv[1], "w") : NULL;
            if (f) { fputs("ready", f); fclose(f); }
            for (;;) pause();
            return 0;
        }
        """
        try code.write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-O0", "-x", "c", src.path, "-o", exe]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0, "cc failed building the stubborn stub")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = [ready.path]
        try proc.run()
        let pid = proc.processIdentifier
        defer {
            if ProcessTable.isRunning(pid) { kill(pid, SIGKILL) }
            proc.waitUntilExit()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            FileManager.default.fileExists(atPath: ready.path)
        }, "stub must install its TERM handler before we signal")
        let id = try XCTUnwrap(ProcessTable.identity(of: pid))
        let started = Date()
        let result = GameEngine.terminate(pid: pid, expectedPath: id.path,
                                          startSec: id.startSec, startUsec: id.startUsec,
                                          observeExit: 0.25)
        XCTAssertEqual(result, .stillRunning,
                       "a TERM-ignoring process must not be reported as ended")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
        XCTAssertTrue(ProcessTable.isRunning(pid))
    }
}
