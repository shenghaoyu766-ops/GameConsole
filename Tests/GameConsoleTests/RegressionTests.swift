import XCTest
import Foundation
@testable import GameConsoleCore

/// Regression tests for the adversarial-review findings (adoption, unreadable files, guard
/// re-enable, corrupt state/queue, permanent resume failure).
final class RegressionTests: GameConsoleTestCase {

    func testAdoptedQueueSurvivesFailedTurnOn() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
            jobFixture("b", "Beta"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: true,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now + 60, attempts: 0)]
        ))
        setTestEnv("HOSTILE_FAIL_PAUSE_ID", "b")
        defer { setTestEnv("HOSTILE_FAIL_PAUSE_ID", nil) }

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, result.output)
        XCTAssertNil(JobStore.loadState(fixture.env), "failed turnOn must not leave a state file")
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env), "adopted queue must survive a failed turnOn")
        XCTAssertEqual(queue.pending.map { $0.id }, ["a"])
        XCTAssertTrue(queue.colimaPending, "adopted colima_pending must survive a failed turnOn")
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true, "rolled back pause")
    }

    func testAdoptedColimaPendingKeepsStoppedFlag() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: true,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now + 60, attempts: 0)]
        ))

        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs.map { $0.id }, ["a"])
        XCTAssertTrue(state.colimaStopped, "colima was stopped by game mode before adoption")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
    }

    func testOffNowKeepsColimaPendingWhenJobResumeAlsoFails() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "now", pausedJobs: [PausedJob(id: "a", name: "Alpha")],
            colimaStopped: true
        )))
        try FileManager.default.removeItem(atPath: try XCTUnwrap(fixture.colimaPath))
        setTestEnv("HOSTILE_FAIL_ID", "a")
        defer { setTestEnv("HOSTILE_FAIL_ID", nil) }

        let result = fixture.engine.turnOff(now: true)
        XCTAssertTrue(result.ok, result.output)
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertTrue(queue.colimaPending, "a failed colima spawn must remain in the retry queue")
        XCTAssertEqual(queue.pending.map(\.id), ["a"])
    }

    func testTurnOffAbortsWhenRestoreWorkerCannotBeConfirmedStopped() throws {
        let fixture = try makeFixture(colima: false)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(on: true, since: "now")))
        let held = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(held.lockNonBlocking())
        defer { held.release() }

        let result = fixture.engine.turnOff(now: true)
        XCTAssertFalse(result.ok, result.output)
        XCTAssertTrue(result.output.contains("restore worker did not stop"), result.output)
        XCTAssertNotNil(JobStore.loadState(fixture.env), "state must remain when worker stop is uncertain")
    }

    func testTurnOnAndFlushAbortWhenRestoreWorkerCannotBeConfirmedStopped() throws {
        let first = try makeFixture(colima: false)
        let stamp = Date().timeIntervalSince1970
        first.writeQueue(RestoreQueue(started: stamp, lastTick: stamp, colimaPending: false, pending: []))
        let firstLock = try XCTUnwrap(FileLock(path: first.env.workerLockFile))
        XCTAssertTrue(firstLock.lockNonBlocking())
        let on = first.engine.turnOn()
        firstLock.release()
        XCTAssertFalse(on.ok, on.output)
        XCTAssertTrue(on.output.contains("restore worker did not stop"), on.output)
        XCTAssertNotNil(JobStore.loadQueue(first.env))

        let second = try makeFixture(colima: false)
        second.writeQueue(RestoreQueue(started: stamp, lastTick: stamp, colimaPending: false, pending: []))
        let secondLock = try XCTUnwrap(FileLock(path: second.env.workerLockFile))
        XCTAssertTrue(secondLock.lockNonBlocking())
        let flush = second.engine.resumeQueueNow()
        secondLock.release()
        XCTAssertFalse(flush.ok, flush.output)
        XCTAssertTrue(flush.output.contains("restore worker did not stop"), flush.output)
        XCTAssertNotNil(JobStore.loadQueue(second.env))
    }

    func testTurnOffAbortsWhenJobsUnreadable() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        XCTAssertTrue(fixture.engine.turnOn().ok)

        try "not json".write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        let result = fixture.engine.turnOff(now: true)
        XCTAssertFalse(result.ok, "must not clear state while jobs.json is unreadable")
        XCTAssertNotNil(JobStore.loadState(fixture.env), "state kept for a retry")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, nil)
    }

    func testGuardRepausesManuallyReenabledJob() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a"])

        // Simulate the user resuming the game-mode-paused job while game mode is still on.
        try fixture.setJobEnabled(id: "a", enabled: true, state: "scheduled")
        XCTAssertFalse(engine.guardSyncOnce())
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false, "guard must re-pause an enabled job")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a"])
    }

    func testWorkerParksThenDropsPermanentResumeFailure() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        setTestEnv("HOSTILE_FAIL_ID", "a")
        defer { setTestEnv("HOSTILE_FAIL_ID", nil) }

        let engine = fixture.engine
        let jobs = JobStore.loadJobs(fixture.env)
        let now = 1_000_000.0
        var job = QueueJob(id: "a", name: "Alpha", order: 0, due: now, attempts: 0)
        for _ in 0..<6 {
            job = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: jobs, now: now))
        }
        XCTAssertEqual(job.parks, 1)
        XCTAssertEqual(job.due, now + 3600, accuracy: 0.0001)
        for _ in 0..<5 {
            job = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: jobs, now: now))
        }
        XCTAssertNil(engine.workerHandleDueJob(job, jobs: jobs, now: now),
                     "second park cycle must remove the job instead of looping forever")
        XCTAssertTrue(fixture.queueLogText.contains("permanently failed"), fixture.queueLogText)
    }

    // MARK: P3: permanent failure notice carries the job id and a working manual command

    func testPermanentFailureNoticeCarriesJobIDAndWorkingManualCommand() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        setTestEnv("HOSTILE_FAIL_ID", "a")
        defer { setTestEnv("HOSTILE_FAIL_ID", nil) }

        let received = XCTestExpectation(description: "permanent failure notification")
        let locked = LockedArray<[String: String]>(repeating: [:], count: 1)
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: .gameConsoleRestoreFailed, object: nil, queue: nil
        ) { note in
            if let info = note.userInfo as? [String: String] {
                locked.set(0, info)
                received.fulfill()
            }
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        let engine = fixture.engine
        let jobs = JobStore.loadJobs(fixture.env)
        let now = 1_000_000.0
        var job = QueueJob(id: "a", name: "Alpha", order: 0, due: now, attempts: 0)
        for _ in 0..<6 {
            job = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: jobs, now: now))
        }
        for _ in 0..<5 {
            job = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: jobs, now: now))
        }
        XCTAssertNil(engine.workerHandleDueJob(job, jobs: jobs, now: now),
                     "the 12th failure removes the job from the queue")
        wait(for: [received], timeout: 5)

        let info = locked.values[0]
        XCTAssertEqual(info["id"], "a")
        XCTAssertEqual(info["name"], "Alpha")
        XCTAssertEqual(info["manual"], "hermes cron resume a")
        let notice = ScheduledTaskRestoreFailure(userInfo: info)
        for language in [UserCopy.Language.zh, .en] {
            let body = UserCopy.restoreFailureBody(name: notice.name, id: notice.id,
                                                   manual: notice.manual, language: language)
            XCTAssertTrue(body.contains("Alpha"), body)
            XCTAssertTrue(body.contains("a"), body)
            XCTAssertTrue(body.contains("hermes cron resume a"), body)
            XCTAssertFalse(body.contains("off --now"),
                           "off --now cannot restore a job already removed from the queue: \(body)")
        }
        XCTAssertTrue(UserCopy.manualResumeHint(jobID: "provider:demo").contains("provider:demo"))
        XCTAssertTrue(fixture.queueLogText.contains("resume Alpha (a) permanently failed"), fixture.queueLogText)
        XCTAssertTrue(fixture.queueLogText.contains("hermes cron resume a"), fixture.queueLogText)

        // The old hint (`off --now`) is a no-op once the job left the queue...
        let stale = engine.resumeQueueNow()
        XCTAssertTrue(stale.ok, stale.output)
        XCTAssertTrue(stale.output.contains("no restore queue"), stale.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false, "off --now cannot bring the job back")

        // ...while the suggested manual entry really resumes the job.
        setTestEnv("HOSTILE_FAIL_ID", nil)
        let manual = ProcessRunner.runAndWait(fixture.hermesPath, args: ["cron", "resume", "a"], env: fixture.env)
        XCTAssertEqual(manual.status, 0, manual.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
    }

    func testCorruptQueueDecodeIsStrict() {
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"name\":\"A\"}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[\"x\"]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{}".utf8)))
        let ok = JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"name\":\"A\"}]}".utf8))
        XCTAssertEqual(ok?.pending.map { $0.id }, ["a"])
    }

    func testCorruptStateIsRejectedAndRecoverable() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        try "garbage".write(to: fixture.env.stateFile, atomically: true, encoding: .utf8)

        let onResult = fixture.engine.turnOn()
        XCTAssertFalse(onResult.ok)
        XCTAssertTrue(onResult.output.contains("unreadable"), onResult.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "turnOn refused before touching jobs")

        let offResult = fixture.engine.turnOff(now: false)
        XCTAssertTrue(offResult.ok, offResult.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
    }

    // MARK: - Adversarial-review regression tests

    func testDecodeStateIsStrictAndDedupes() {
        XCTAssertNil(JobStore.decodeState(Data("{}".utf8)), "state without on/paused_jobs is corrupt")
        XCTAssertNil(JobStore.decodeState(Data("{\"on\":\"yes\",\"paused_jobs\":[]}".utf8)))
        XCTAssertNil(JobStore.decodeState(Data("{\"on\":true}".utf8)))
        XCTAssertNil(JobStore.decodeState(Data("{\"on\":true,\"paused_jobs\":[null]}".utf8)))
        XCTAssertNil(JobStore.decodeState(Data("{\"on\":true,\"paused_jobs\":[{\"name\":\"A\"}]}".utf8)))

        let dup = Data("{\"on\":true,\"paused_jobs\":[{\"id\":\"a\",\"name\":\"A\"},{\"id\":\"a\",\"name\":\"A2\"},{\"id\":\"b\",\"name\":\"B\"}]}".utf8)
        let state = JobStore.decodeState(dup)
        XCTAssertEqual(state?.pausedJobs.map { $0.id }, ["a", "b"])
        XCTAssertEqual(state?.pausedJobs.first?.name, "A")
    }

    func testDecodeQueueToleratesDuplicateIds() throws {
        let data = Data("{\"pending\":[{\"id\":\"a\",\"name\":\"A\",\"order\":0},{\"id\":\"a\",\"name\":\"A2\",\"order\":1},{\"id\":\"b\",\"name\":\"B\",\"order\":2}]}".utf8)
        let queue = try XCTUnwrap(JobStore.decodeQueue(data))
        XCTAssertEqual(queue.pending.map { $0.id }, ["a", "b"])
        XCTAssertEqual(queue.pending.first?.name, "A")
        // Still strict about non-object entries.
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\"},\"junk\"]}".utf8)))
    }

    func testDuplicateJobIdsAreCollapsedAtIngestion() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"), jobFixture("a", "Alpha Dup"), jobFixture("b", "Beta"),
        ])
        let engine = fixture.engine
        let jobs = try XCTUnwrap(JobStore.loadJobsChecked(fixture.env))
        XCTAssertEqual(jobs.map { $0.id }, ["a", "b"])
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a", "b"])
        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true)
    }

    func testCorruptProtectFileBlocksTurnOn() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        try "not-json".write(to: fixture.env.protectFile, atomically: true, encoding: .utf8)

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, "must refuse to pause jobs when protect file is unreadable")
        XCTAssertTrue(result.output.contains("protect file is unreadable"), result.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertNil(JobStore.loadState(fixture.env))

        XCTAssertFalse(fixture.engine.setProtected(jobID: "a", name: "Alpha", protected: true),
                       "setProtected must report failure instead of overwriting a corrupt file")
    }

    func testDryRunDoesNotSpawnGuardWhenAlreadyOn() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        XCTAssertTrue(fixture.engine.turnOn().ok)
        _ = fixture.waitUntil { fixture.selfLogText.contains("--guard") }
        let before = fixture.selfLogText.components(separatedBy: "--guard").count - 1
        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertTrue(dry.output.contains("plan  re-arm guard"), dry.output)
        Thread.sleep(forTimeInterval: 0.15)
        let after = fixture.selfLogText.components(separatedBy: "--guard").count - 1
        XCTAssertEqual(after, before, "dry run must not spawn a guard")
    }

    func testTurnOnWorksWithoutHermesJobs() throws {
        // Open-source / standalone use: Hermes is optional. Without cron/jobs.json the console
        // must still enter game mode (models + colima), skip the cron guard, and restore cleanly.
        let fixture = try makeFixture(colima: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.jobsFile.path))
        let on = fixture.engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("Hermes cron not found"), on.output)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.count, 0)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertFalse(fixture.selfLogText.contains("--guard"), "no cron guard should be spawned without jobs.json")

        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
    }

    func testOffToleratesJobsFileDisappearing() throws {
        // Hermes uninstalled while game mode is on: `off` must still clear state and return ok.
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        XCTAssertTrue(fixture.engine.turnOn().ok)
        try FileManager.default.removeItem(at: fixture.env.jobsFile)
        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
    }

    func testRollbackResumeFailureIsQueued() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha"), jobFixture("b", "Beta")])
        setTestEnv("HOSTILE_FAIL_PAUSE_ID", "b")
        setTestEnv("HOSTILE_FAIL_ID", "a")
        defer {
            setTestEnv("HOSTILE_FAIL_PAUSE_ID", nil)
            setTestEnv("HOSTILE_FAIL_ID", nil)
        }
        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, result.output)
        XCTAssertNil(JobStore.loadState(fixture.env))
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env), "failed rollback resume must be queued")
        XCTAssertEqual(queue.pending.map { $0.id }, ["a"])
        XCTAssertTrue(result.output.contains("queued for retry"), result.output)
    }

    // MARK: - P1 (v1.4.3) regression tests

    /// Writes a custom agent catalog with one hook provider and a hook script that logs its
    /// arguments, optionally snapshots the state file and can fail its pause call.
    @discardableResult
    private func writeHookProvider(_ fixture: TestFixture, id: String = "demo",
                                   name: String = "Demo Agent", pauseExit: Int = 0,
                                   snapshotStateTo snapshot: URL? = nil) throws -> URL {
        let hook = fixture.root.appendingPathComponent("hook-\(id).sh").path
        let hookLog = fixture.root.appendingPathComponent("hook-\(id).log")
        var script = "#!/bin/sh\necho \"$@\" >> '\(hookLog.path)'\n"
        if let snapshot {
            script += "cp \"$HERMES_HOME/state/game-mode.json\" '\(snapshot.path)' 2>/dev/null || true\n"
        }
        script += "if [ \"${1:-}\" = pause ]; then exit \(pauseExit); fi\nexit 0\n"
        try script.write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        try FileManager.default.createDirectory(at: fixture.env.stateDir, withIntermediateDirectories: true)
        let catalog: [String: Any] = [
            "version": 1,
            "replace_builtin": true,
            "providers": [[
                "id": id, "name": name, "kind": "scheduler",
                "commands": [hook],
                "pause": [hook, "pause"],
                "resume": [hook, "resume"],
            ]],
        ]
        let data = try JSONSerialization.data(withJSONObject: catalog)
        try data.write(to: fixture.env.agentCatalogFile)
        return hookLog
    }

    // Item 1: adopted colima_pending must survive a guard start failure.
    func testAdoptedColimaPendingSurvivesGuardStartFailure() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: true,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now + 60, attempts: 0)]
        ))
        let missingSelf = fixture.root.appendingPathComponent("missing-self").path
        let broken = GameEngine(env: fixture.env, selfExecutable: missingSelf)
        let on = broken.turnOn()
        XCTAssertFalse(on.ok, on.output)
        XCTAssertTrue(on.output.contains("could not start guard"), on.output)
        let state = try XCTUnwrap(JobStore.loadState(fixture.env), "state must be kept for off to restore")
        XCTAssertTrue(state.colimaStopped, "adopted colima_pending must be persisted in the interim state")
        XCTAssertEqual(state.pausedJobs.map { $0.id }, ["a"])

        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path)
        }, "off must still start colima recorded as stopped: \(fixture.colimaLogText)")
        XCTAssertTrue(fixture.colimaLogText.contains("start"), fixture.colimaLogText)
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    // Item 3: state is durable before the second pause item runs, and a failed pre-write aborts.
    func testTurnOnPersistsPausedJobsBeforeHooksRun() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let snapshot = fixture.root.appendingPathComponent("state-snapshot.json")
        let hookLog = try writeHookProvider(fixture, pauseExit: 1, snapshotStateTo: snapshot)
        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("warn  could not pause Demo Agent (provider:demo)"), result.output)
        let observedData = try Data(contentsOf: snapshot)
        let observed = try XCTUnwrap(JobStore.decodeState(observedData),
                                     "state file must already exist when the second pause item runs")
        XCTAssertEqual(observed.pausedJobs.map { $0.id }, ["a"], "first paused job persisted before hooks ran")
        let hookCalls = fixture.readText(hookLog)
        XCTAssertTrue(hookCalls.contains("pause"), hookCalls)
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs.map { $0.id }, ["a"])

        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
    }

    func testTurnOnAbortsBeforePausingWhenStateWriteFails() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        defer { JobStore.testFailSaveState = nil }
        JobStore.testFailSaveState = { _ in true }

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, result.output)
        XCTAssertTrue(result.output.contains("could not write state file; nothing changed"), result.output)
        XCTAssertFalse(fixture.calls.contains("cron pause a"),
                       "no job may be touched when state cannot be persisted: \(fixture.calls)")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertFalse(fixture.selfLogText.contains("--guard"))
    }

    // Item 4: a colima start that exits non-zero must keep the restore responsibility.
    func testOffNowKeepsColimaPendingWhenStartFails() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let failingColima = #"""
        #!/bin/sh
        RUN="$HERMES_HOME/fake-colima.running"
        LOG="$HERMES_HOME/fake-colima.log"
        case "${1:-status}" in
          status) if [ -f "$RUN" ]; then exit 0; else exit 1; fi ;;
          start) echo "start" >> "$LOG"; exit 1 ;;
          stop) echo "stop" >> "$LOG"; rm -f "$RUN"; exit 0 ;;
          *) exit 2 ;;
        esac
        """#
        try failingColima.write(toFile: try XCTUnwrap(fixture.colimaPath), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: try XCTUnwrap(fixture.colimaPath))
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(try XCTUnwrap(JobStore.loadState(fixture.env)).colimaStopped)

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(fixture.colimaLogText.contains("start"), "off must try to start colima")
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env),
                                  "a colima start that exits 1 must stay queued for retry")
        XCTAssertTrue(queue.colimaPending)
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    func testFlushQueueKeepsColimaPendingWhenStartFails() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        let failingColima = #"""
        #!/bin/sh
        LOG="$HERMES_HOME/fake-colima.log"
        case "${1:-status}" in
          status) exit 1 ;;
          start) echo "start" >> "$LOG"; exit 1 ;;
          *) exit 2 ;;
        esac
        """#
        try failingColima.write(toFile: try XCTUnwrap(fixture.colimaPath), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: try XCTUnwrap(fixture.colimaPath))
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(started: now, lastTick: now, colimaPending: true, pending: []))
        let result = fixture.engine.resumeQueueNow()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("colima did not come up yet"), result.output)
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env), "flush must keep the colima retry pending")
        XCTAssertTrue(queue.colimaPending)
    }

    // Item 4: stopWorker confirmation must happen before colima is touched.
    func testOffNowDoesNotStartColimaWhenRestoreWorkerLockBusy() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        let held = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(held.lockNonBlocking())
        defer { held.release() }

        let off = engine.turnOff(now: true)
        XCTAssertFalse(off.ok, off.output)
        XCTAssertTrue(off.output.contains("restore worker did not stop"), off.output)
        XCTAssertFalse(fixture.colimaLogText.contains("start"), "colima must not be started when aborting")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path))
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertTrue(state.colimaStopped)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false)
    }

    // Item 8: a state file that cannot be removed must fail the off instead of claiming success.
    func testOffNowFailsAndKeepsQueueWhenStateCannotBeRemoved() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        setTestEnv("HOSTILE_FAIL_ID", "a")
        JobStore.testFailDeleteFile = { url in url.path == fixture.env.stateFile.path }
        defer {
            setTestEnv("HOSTILE_FAIL_ID", nil)
            JobStore.testFailDeleteFile = nil
        }

        let off = engine.turnOff(now: true)
        XCTAssertFalse(off.ok, "off must report failure when the state file cannot be removed")
        XCTAssertTrue(off.output.contains("state file could not be removed"), off.output)
        XCTAssertFalse(off.output.contains("state cleared"), off.output)
        XCTAssertNotNil(JobStore.loadState(fixture.env), "state must stay for a retry")
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env), "the retry queue must be kept")
        XCTAssertEqual(queue.pending.map { $0.id }, ["a"])
        XCTAssertFalse(fixture.selfLogText.contains("--restore-worker"), "worker must not be started")
    }

    // Item 9: protect list applies to hook providers even without a jobs.json.
    func testProviderHookProtectedByIdWithoutJobsFile() throws {
        let fixture = try makeFixture(colima: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.jobsFile.path))
        let hookLog = try writeHookProvider(fixture)
        XCTAssertTrue(JobStore.saveProtect(fixture.env,
                                           ProtectList(protectedIds: ["provider:demo"], protectedNames: [])))
        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertFalse(dry.output.contains("plan  pause Demo Agent (provider:demo)"),
                       "dry-run preview must skip a protected hook: \(dry.output)")

        let on = fixture.engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(fixture.readText(hookLog).contains("pause"), "protected hook must not be paused")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.count, 0)
    }

    func testProviderHookProtectedByNameWithoutJobsFile() throws {
        let fixture = try makeFixture(colima: false)
        let hookLog = try writeHookProvider(fixture, name: "Demo Agent")
        XCTAssertTrue(JobStore.saveProtect(fixture.env,
                                           ProtectList(protectedIds: [], protectedNames: ["Demo Agent"])))
        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertFalse(dry.output.contains("plan  pause Demo Agent (provider:demo)"), dry.output)

        let on = fixture.engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(fixture.readText(hookLog).contains("pause"), "protected hook must not be paused")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.count, 0)
    }

    func testCorruptProtectFileBlocksTurnOnWithoutJobsFile() throws {
        let fixture = try makeFixture(colima: false)
        let hookLog = try writeHookProvider(fixture)
        try FileManager.default.createDirectory(at: fixture.env.stateDir, withIntermediateDirectories: true)
        try "not-json".write(to: fixture.env.protectFile, atomically: true, encoding: .utf8)

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, "corrupt protect file must abort even without jobs.json")
        XCTAssertTrue(result.output.contains("protect file is unreadable"), result.output)
        XCTAssertFalse(fixture.readText(hookLog).contains("pause"))
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    // MARK: - P2 (v1.4.3) regression tests

    // Item 1: no side effects may run before the restore worker is confirmed stopped.
    func testTurnOnHasNoSideEffectsWhenWorkerLockBusyWithStaleStateAndBadQueue() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(on: false, since: "stale")))
        try Data("not-json{{{".utf8).write(to: fixture.env.queueFile)
        let held = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(held.lockNonBlocking())
        defer {
            held.release()
            setTestEnv("HOSTILE_FAIL_PAUSE_ID", nil)
        }

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, result.output)
        XCTAssertTrue(result.output.contains("restore worker did not stop"), result.output)
        let state = try XCTUnwrap(JobStore.loadState(fixture.env), "on:false state must not be deleted")
        XCTAssertFalse(state.on)
        XCTAssertEqual(fixture.readText(fixture.env.queueFile), "not-json{{{",
                       "corrupt queue must not be moved before the worker is confirmed stopped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueBadFile.path))
        XCTAssertFalse(fixture.colimaLogText.contains("stop"), "colima must not be touched")
        XCTAssertFalse(fixture.colimaLogText.contains("start"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path))
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "no job may be paused")
    }

    func testFlushDoesNotMoveBadQueueWhenWorkerLockBusy() throws {
        let fixture = try makeFixture(colima: false)
        try Data("garbage".utf8).write(to: fixture.env.queueFile)
        let held = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(held.lockNonBlocking())
        defer { held.release() }

        let result = fixture.engine.resumeQueueNow()
        XCTAssertFalse(result.ok, result.output)
        XCTAssertTrue(result.output.contains("restore worker did not stop"), result.output)
        XCTAssertEqual(fixture.readText(fixture.env.queueFile), "garbage")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueBadFile.path))
    }

    // Item 2: flush must re-read jobs after stopping the worker so a job the worker just
    // enabled is not resumed a second time from the stale snapshot.
    func testFlushReReadsJobsAfterStopAndDoesNotResumeJobEnabledMeanwhile() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 5, attempts: 0)]
        ))
        GameEngine.testBeforeStopWorker = {
            // Simulate an in-flight worker that resumed A (one resume call) and enabled it
            // between the flush's pre-read and the worker stop.
            try? fixture.setJobEnabled(id: "a", enabled: true, state: "scheduled")
            let existing = (try? String(contentsOf: fixture.callsLog, encoding: .utf8)) ?? ""
            try? (existing + "cron resume a\n").write(to: fixture.callsLog, atomically: true, encoding: .utf8)
        }
        defer { GameEngine.testBeforeStopWorker = nil }

        let result = fixture.engine.resumeQueueNow()
        XCTAssertTrue(result.ok, result.output)
        let resumeCount = fixture.calls.components(separatedBy: "cron resume a").count - 1
        XCTAssertEqual(resumeCount, 1, "A must be resumed exactly once: \(fixture.calls)")
        XCTAssertTrue(result.output.contains("skip  Alpha (already active)"), result.output)
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testOffWithCorruptJobsStillRestoresColimaOnlyState() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        var s = ConsoleSettings()
        s.pauseCron = false
        s.unloadModels = false
        s.stopColima = true
        s.quitAgentApps = false
        s.staggeredRestore = false
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
        try "not json".write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s", pausedJobs: [], colimaStopped: true)))
        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path)
        }, "colima must be started even when jobs.json is corrupt: \(off.output)")
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testFlushWithCorruptJobsStillRestoresHookOnlyQueue() throws {
        let fixture = try makeFixture(colima: false)
        let hookLog = try writeHookProvider(fixture)
        try "not json".write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                        pending: [QueueJob(id: "provider:demo", name: "Demo Agent", order: 0,
                                                           due: now - 5, attempts: 0)]))
        let result = fixture.engine.resumeQueueNow()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(fixture.readText(hookLog).contains("resume"), fixture.readText(hookLog))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    // Item 11: protect field validation, same-name unprotect, protected hook panel entry.
    func testProtectFileWrongTypesAreCorrupt() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let badPayloads = [
            #"{"protected_ids":"provider:demo","protected_names":[]}"#,
            #"{"protected_ids":["a"],"protected_names":"Alpha"}"#,
            #"{"protected_ids":[1],"protected_names":[]}"#,
            #"{"protected_ids":["a"],"protected_names":[true]}"#,
        ]
        for payload in badPayloads {
            try payload.write(to: fixture.env.protectFile, atomically: true, encoding: .utf8)
            XCTAssertNil(JobStore.loadProtectChecked(fixture.env), "wrong type must be corrupt: \(payload)")
            let on = fixture.engine.turnOn()
            XCTAssertFalse(on.ok, on.output)
            XCTAssertTrue(on.output.contains("protect file is unreadable"), on.output)
            XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
            XCTAssertNil(JobStore.loadState(fixture.env))
            XCTAssertFalse(fixture.engine.setProtected(jobID: "a", name: "Alpha", protected: true))
        }
        try #"{"protected_ids":["a"],"protected_names":["Alpha"]}"#.write(to: fixture.env.protectFile, atomically: true, encoding: .utf8)
        XCTAssertNotNil(JobStore.loadProtectChecked(fixture.env))
    }

    func testSameNameJobsProtectUnprotectAndReenter() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha"), jobFixture("b", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.setProtected(jobID: "a", name: "Alpha", protected: true))
        XCTAssertTrue(engine.setProtected(jobID: "b", name: "Alpha", protected: true))
        var list = JobStore.loadProtect(fixture.env)
        XCTAssertEqual(Set(list.protectedIds), ["a", "b"])
        XCTAssertEqual(list.protectedNames, ["Alpha"])

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(fixture.calls.contains("cron pause a"), "both same-name jobs are protected")
        XCTAssertFalse(fixture.calls.contains("cron pause b"))
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs ?? [], [])
        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)

        XCTAssertTrue(engine.setProtected(jobID: "a", name: "Alpha", protected: false))
        list = JobStore.loadProtect(fixture.env)
        XCTAssertEqual(list.protectedIds, ["b"])
        XCTAssertEqual(list.protectedNames, ["Alpha"], "name still needed by protected id b")
        XCTAssertTrue(engine.setProtected(jobID: "b", name: "Alpha", protected: false))
        list = JobStore.loadProtect(fixture.env)
        XCTAssertTrue(list.protectedIds.isEmpty)
        XCTAssertTrue(list.protectedNames.isEmpty, "no independent protected ID needs the name anymore")

        let onAgain = engine.turnOn()
        XCTAssertTrue(onAgain.ok, onAgain.output)
        XCTAssertTrue(fixture.calls.contains("cron pause a"), fixture.calls)
        XCTAssertTrue(fixture.calls.contains("cron pause b"), fixture.calls)
        XCTAssertEqual(Set(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id } ?? []), ["a", "b"])
    }

    func testUnprotectingOneOfTwoSameNameJobsWithoutShieldingOtherReleasesName() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha"), jobFixture("b", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.setProtected(jobID: "a", name: "Alpha", protected: true))
        XCTAssertTrue(engine.setProtected(jobID: "a", name: "Alpha", protected: false))
        let list = JobStore.loadProtect(fixture.env)
        XCTAssertTrue(list.protectedIds.isEmpty)
        XCTAssertTrue(list.protectedNames.isEmpty, "unprotected namesake b does not keep the name shield")
    }

    func testProtectedHookHasPanelRowAndCanBeUnprotectedThenPausedOnReentry() throws {
        let fixture = try makeFixture(colima: false)
        let hookLog = try writeHookProvider(fixture)
        let engine = fixture.engine
        XCTAssertTrue(engine.setProtected(jobID: "provider:demo", name: "Demo Agent", protected: true))
        var status = engine.status()
        XCTAssertTrue(status.jobs.contains { $0.id == "provider:demo" && $0.name == "Demo Agent" },
                      "protected hook must have a panel row so it can be unprotected: \(status.jobs)")
        XCTAssertTrue(status.protectedIds.contains("provider:demo"))

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(fixture.readText(hookLog).contains("pause"), "protected hook stays unpaused")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs ?? [], [])
        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)

        status = engine.status()
        XCTAssertTrue(status.jobs.contains { $0.id == "provider:demo" },
                      "protected hook row must still be available while game mode is off")
        XCTAssertTrue(engine.setProtected(jobID: "provider:demo", name: "Demo Agent", protected: false))
        status = engine.status()
        XCTAssertFalse(status.jobs.contains { $0.id == "provider:demo" },
                       "unprotected hook without pause state must not keep a row")
        XCTAssertFalse(status.protectedIds.contains("provider:demo"))

        let onAgain = engine.turnOn()
        XCTAssertTrue(onAgain.ok, onAgain.output)
        XCTAssertTrue(fixture.readText(hookLog).contains("pause"), "unprotected hook must be paused on re-entry")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["provider:demo"])
    }

    // Item 12: a cron job whose id collides with the provider hook prefix is never paused via cron.
    func testCronJobWithProviderPrefixCollisionStaysOnHookBackend() throws {
        let fixture = try makeFixture(colima: false)
        let hookLog = try writeHookProvider(fixture)
        try fixture.writeJobs([jobFixture("provider:demo", "Cron Demo")])
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("conflicts with provider hook id prefix"), on.output)
        XCTAssertTrue(fixture.readText(hookLog).contains("pause"), fixture.readText(hookLog))
        XCTAssertFalse(fixture.calls.contains("cron pause provider:demo"),
                       "cron job with provider prefix must be refused, not paused via cron: \(fixture.calls)")
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs, [PausedJob(id: "provider:demo", name: "Demo Agent")])

        XCTAssertFalse(engine.guardSyncOnce())
        XCTAssertFalse(fixture.calls.contains("cron pause provider:demo"),
                       "guard must also skip the conflicting cron job: \(fixture.calls)")

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(fixture.readText(hookLog).contains("resume"), fixture.readText(hookLog))
        XCTAssertFalse(fixture.calls.contains("cron resume provider:demo"), fixture.calls)
    }

    // Item 18: spawn failures keep state/queue and return non-zero for first/again on and off.
    func testGuardAndWorkerSpawnFailuresReturnNonZeroAndPreserveState() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let missing = fixture.root.appendingPathComponent("missing-self").path
        let engine = GameEngine(env: fixture.env, selfExecutable: missing)

        let firstOn = engine.turnOn()
        XCTAssertFalse(firstOn.ok, firstOn.output)
        XCTAssertTrue(firstOn.output.contains("could not start guard"), firstOn.output)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a"],
                       "state kept after guard spawn failure")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false)

        let secondOn = engine.turnOn()
        XCTAssertFalse(secondOn.ok, "re-arm guard failure on an already-on state must not return ok: \(secondOn.output)")
        XCTAssertTrue(secondOn.output.contains("already on"), secondOn.output)
        XCTAssertTrue(secondOn.output.contains("could not be started"), secondOn.output)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a"])

        let off = engine.turnOff(now: false)
        XCTAssertFalse(off.ok, "worker creation failure after queuing must return non-zero: \(off.output)")
        XCTAssertTrue(off.output.contains("could not start restore worker"), off.output)
        XCTAssertFalse(off.output.contains("state cleared"), off.output)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a"],
                       "state restored when the worker cannot be created")
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env), "restore queue must be kept")
        XCTAssertEqual(queue.pending.map { $0.id }, ["a"])
    }

    func testOffNowSpawnFailureWithFailedResumeKeepsStateAndQueue() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let missing = fixture.root.appendingPathComponent("missing-self").path
        let engine = GameEngine(env: fixture.env, selfExecutable: missing)
        let on = engine.turnOn()
        XCTAssertFalse(on.ok, on.output) // guard spawn already fails; state still records paused a
        setTestEnv("HOSTILE_FAIL_ID", "a")
        defer { setTestEnv("HOSTILE_FAIL_ID", nil) }
        let off = engine.turnOff(now: true)
        XCTAssertFalse(off.ok, off.output)
        XCTAssertTrue(off.output.contains("could not start restore worker"), off.output)
        XCTAssertNotNil(JobStore.loadState(fixture.env))
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertEqual(queue.pending.map { $0.id }, ["a"])
    }
}
