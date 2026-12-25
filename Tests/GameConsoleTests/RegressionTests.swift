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
}
