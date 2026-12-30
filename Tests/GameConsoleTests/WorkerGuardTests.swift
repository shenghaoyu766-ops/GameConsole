import XCTest
import Foundation
@testable import GameConsoleCore

final class WorkerGuardTests: GameConsoleTestCase {

    // MARK: g) worker end-to-end: resumes due jobs, starts colima, skips active jobs

    func testWorkerCompletesQueueStartsColimaAndSkipsAlreadyActive() throws {
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "1")
        defer { setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil) }

        let fixture = try makeFixture(colima: true, colimaRunning: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha"),
            jobFixture("b", "Beta"),
            jobFixture("c", "Gamma", enabled: false, state: "paused", pausedAt: "2026-01-01T00:00:00+08:00"),
        ])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        XCTAssertTrue(engine.turnOff(now: false).ok)

        let now = Date().timeIntervalSince1970
        var queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        queue.colimaPending = true
        queue.lastTick = now
        for i in queue.pending.indices { queue.pending[i].due = now - 2 }
        fixture.writeQueue(queue)

        // User re-enables Beta in the meantime.
        try fixture.setJobEnabled(id: "b", enabled: true, state: "scheduled")

        let rc = runWorkerInBackground(engine, timeout: 15)
        XCTAssertEqual(rc, 0, "worker should finish the queue and exit 0")

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("c")?["enabled"] as? Bool, false)

        let calls = fixture.calls
        XCTAssertTrue(calls.contains("cron resume a"), calls)
        XCTAssertFalse(calls.contains("cron resume b"), "already-active job must not be resumed: \(calls)")
        XCTAssertFalse(calls.contains("cron resume c"))

        let log = fixture.queueLogText
        XCTAssertTrue(log.contains("worker start"), log)
        XCTAssertTrue(log.contains("colima: starting"), log)
        XCTAssertTrue(log.contains("colima: up"), log)
        XCTAssertTrue(log.contains("resume Alpha ok"), log)
        XCTAssertTrue(log.contains("Beta (already active)"), log)
        XCTAssertTrue(log.contains("queue complete"), log)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path))
        XCTAssertTrue(engine.workerLockIsFree(), "worker lock must be released on exit")
    }

    // MARK: h) sleep-gap re-stagger

    func testWakeRestaggerPureHelper() {
        var queue = RestoreQueue(
            version: 2, started: 0, lastTick: 100, colimaPending: false,
            pending: [
                QueueJob(id: "b", name: "Beta", order: 1, due: 150, attempts: 3),
                QueueJob(id: "a", name: "Alpha", order: 0, due: 120, attempts: 2),
                QueueJob(id: "c", name: "Gamma", order: 2, due: 200, attempts: 5),
            ]
        )
        GameEngine.applyWakeRestagger(&queue, now: 1000, staggerBase: 10)
        XCTAssertEqual(queue.pending.map { $0.id }, ["a", "b", "c"])
        XCTAssertEqual(queue.pending.map { $0.due }, [1010, 1020, 1030])
        XCTAssertEqual(queue.pending.map { $0.attempts }, [0, 0, 0])
        XCTAssertEqual(queue.lastTick, 100, "helper only touches pending")
    }

    func testWorkerRestaggersAfterSleepGap() throws {
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "1")
        defer { setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil) }

        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
            jobFixture("b", "Beta", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 300, lastTick: now - 200, colimaPending: false,
            pending: [
                QueueJob(id: "a", name: "Alpha", order: 0, due: now - 150, attempts: 3),
                QueueJob(id: "b", name: "Beta", order: 1, due: now - 140, attempts: 2),
            ]
        ))
        let engine = fixture.engine

        let start = Date()
        let rc = runWorkerInBackground(engine, timeout: 15)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(rc, 0)

        // The queue was already overdue, but the sleep gap re-staggers it to now+1s / now+2s.
        XCTAssertGreaterThan(elapsed, 0.8, "jobs must not be resumed immediately after a wake gap")
        let log = fixture.queueLogText
        XCTAssertTrue(log.contains("wake detected (gap"), log)
        XCTAssertTrue(log.contains("re-staggered 2 job(s)"), log)
        XCTAssertTrue(log.contains("resume Alpha ok"), log)
        XCTAssertTrue(log.contains("resume Beta ok"), log)
        XCTAssertTrue(log.contains("queue complete"), log)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
    }

    // MARK: i) retry and park

    func testWorkerRetriesThenParksAfterSixFailures() throws {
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

        for attempt in 1...5 {
            let next = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: jobs, now: now))
            XCTAssertEqual(next.attempts, attempt)
            XCTAssertEqual(next.due, now + 30, accuracy: 0.0001)
            XCTAssertEqual(next.id, "a")
            XCTAssertEqual(next.name, "Alpha")
            XCTAssertEqual(next.order, 0)
            job = next
        }
        let parked = try XCTUnwrap(engine.workerHandleDueJob(job, jobs: jobs, now: now))
        XCTAssertEqual(parked.attempts, 0, "attempts reset when parked")
        XCTAssertEqual(parked.parks, 1)
        XCTAssertEqual(parked.due, now + 3600, accuracy: 0.0001)

        let calls = fixture.calls
        let resumeCalls = calls.components(separatedBy: "cron resume a").count - 1
        XCTAssertEqual(resumeCalls, 6)
        XCTAssertTrue(fixture.queueLogText.contains("failed 6 times; parked"), fixture.queueLogText)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false, "failed resume leaves job paused")
    }

    // MARK: worker edge cases

    func testWorkerDropsQueueWhenGameModeReenabled() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 1, attempts: 0)]
        ))
        JobStore.saveState(fixture.env, GameState(on: true, since: "2026-12-18T21:00:00+08:00"))

        let rc = fixture.engine.runRestoreWorker()
        XCTAssertEqual(rc, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
        XCTAssertTrue(fixture.queueLogText.contains("game mode re-enabled; dropping the restore queue"), fixture.queueLogText)
    }

    func testWorkerMovesCorruptQueueToBadFile() throws {
        let fixture = try makeFixture(colima: false)
        try Data("not-json{{{".utf8).write(to: fixture.env.queueFile)

        let rc = fixture.engine.runRestoreWorker()
        XCTAssertEqual(rc, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
        XCTAssertEqual(fixture.readText(fixture.env.queueBadFile), "not-json{{{")
        XCTAssertTrue(fixture.queueLogText.contains("queue unreadable"), fixture.queueLogText)
    }

    func testWorkerExitsWhenAnotherWorkerHoldsTheLock() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 1, attempts: 0)]
        ))
        let held = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(held.lockNonBlocking())
        defer { held.release() }

        let rc = fixture.engine.runRestoreWorker()
        XCTAssertEqual(rc, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.env.queueFile.path), "queue untouched")
        XCTAssertFalse(fixture.queueLogText.contains("worker start"))
    }

    func testRestoreWorkerDoesNotHoldOpLockAcrossColimaStart() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        setTestEnv("FAKE_COLIMA_START_DELAY", "1")
        defer { setTestEnv("FAKE_COLIMA_START_DELAY", nil) }
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(started: now, lastTick: now, colimaPending: true, pending: []))
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = fixture.engine.runRestoreWorker()
            done.signal()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 3) { fixture.colimaLogText.contains("start") })
        let opLock = try XCTUnwrap(FileLock(path: fixture.env.opLockFile))
        XCTAssertTrue(opLock.lockNonBlocking(), "colima start must run outside the operation lock")
        opLock.release()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
    }

    // MARK: l) guard

    func testGuardPausesNewlyAddedJobAndAppendsState() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)

        try fixture.appendJob(jobFixture("n", "New Job", enabled: true, state: "scheduled"))
        XCTAssertFalse(engine.guardSyncOnce(), "game mode still on -> guard stays alive")

        var state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs, [
            PausedJob(id: "a", name: "Alpha"),
            PausedJob(id: "n", name: "New Job"),
        ])
        XCTAssertEqual(fixture.job("n")?["enabled"] as? Bool, false)
        XCTAssertEqual(fixture.job("n")?["state"] as? String, "paused")
        XCTAssertTrue(fixture.calls.contains("cron pause n"))
        XCTAssertTrue(fixture.actionLogText.contains("guard pause New Job (n)"), fixture.actionLogText)

        // Second pass: nothing new, no duplicate entries, no extra pause call.
        XCTAssertFalse(engine.guardSyncOnce())
        state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs.count, 2)
        let nPauses = fixture.calls.components(separatedBy: "cron pause n").count - 1
        XCTAssertEqual(nPauses, 1)

        // Protected job and disabled job are left alone.
        engine.setProtected(jobID: "p", name: "Protected", protected: true)
        try fixture.appendJob(jobFixture("p", "Protected", enabled: true, state: "scheduled"))
        try fixture.appendJob(jobFixture("r", "Resting", enabled: false, state: "paused", pausedAt: "2026-01-01T00:00:00+08:00"))
        XCTAssertFalse(engine.guardSyncOnce())
        state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs.map { $0.id }, ["a", "n"])
        XCTAssertEqual(fixture.job("p")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("r")?["enabled"] as? Bool, false)
        XCTAssertFalse(fixture.calls.contains("cron pause p"))
        XCTAssertFalse(fixture.calls.contains("cron pause r"))

        // Game mode off: state gone, guard reports it should exit.
        JobStore.deleteFile(fixture.env.stateFile)
        XCTAssertTrue(engine.guardSyncOnce())
    }

    func testGuardPauseFailureLeavesStateUnchanged() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)

        setTestEnv("HOSTILE_FAIL_PAUSE_ID", "f")
        defer { setTestEnv("HOSTILE_FAIL_PAUSE_ID", nil) }
        try fixture.appendJob(jobFixture("f", "Failed", enabled: true, state: "scheduled"))

        XCTAssertFalse(engine.guardSyncOnce())
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs.map { $0.id }, ["a"])
        XCTAssertEqual(fixture.job("f")?["enabled"] as? Bool, true)
        XCTAssertTrue(fixture.calls.contains("cron pause f"))
        XCTAssertTrue(fixture.actionLogText.contains("could not pause Failed (f)"), fixture.actionLogText)
    }

    func testGuardExitsWhenNoStateExists() throws {
        let fixture = try makeFixture(colima: false)
        XCTAssertTrue(fixture.engine.guardSyncOnce())
    }

    func testGuardMissingStateWaitsForOpLockBeforeRollingBack() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        let engine = fixture.engine
        engine.guardPendingJobs = [PausedJob(id: "a", name: "Alpha")]
        let lock = try XCTUnwrap(FileLock(path: fixture.env.opLockFile))
        XCTAssertTrue(lock.lockExclusive(timeout: 1))
        let done = DispatchSemaphore(value: 0)
        let result = LockedArray<Bool>(repeating: false, count: 1)
        DispatchQueue.global().async {
            result.set(0, engine.guardSyncOnce())
            done.signal()
        }
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertFalse(fixture.calls.contains("cron resume a"), "rollback must wait for the operation lock")
        lock.release()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(result.values[0])
        XCTAssertTrue(fixture.calls.contains("cron resume a"))
    }

    func testGuardWaitsForOpLockAndDoesNotPauseDuringOff() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)
        try fixture.appendJob(jobFixture("b", "Beta", enabled: true, state: "scheduled"))

        // Simulate `off --now` holding the op lock, resuming jobs and deleting state.
        let lock = try XCTUnwrap(FileLock(path: fixture.env.opLockFile))
        XCTAssertTrue(lock.lockExclusive(timeout: 1))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            JobStore.deleteFile(fixture.env.stateFile)
            lock.release()
        }
        let started = Date()
        let exited = engine.guardSyncOnce()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "guard should wait for the op lock, not give up")
        XCTAssertTrue(exited, "state is gone -> guard exits")
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true,
                       "guard must not pause a job while off is in progress")
        XCTAssertFalse(fixture.calls.contains("cron pause b"))
    }

    // MARK: P1 regressions: guard cross-session state, rollback re-enable, worker merge

    func testGuardStaysWhenStateRewrittenOnWhileWaitingForLock() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        let engine = fixture.engine
        engine.guardPendingJobs = [PausedJob(id: "a", name: "Alpha")]
        let lock = try XCTUnwrap(FileLock(path: fixture.env.opLockFile))
        XCTAssertTrue(lock.lockExclusive(timeout: 1))
        let done = DispatchSemaphore(value: 0)
        let result = LockedArray<Bool>(repeating: true, count: 1)
        DispatchQueue.global().async {
            result.set(0, engine.guardSyncOnce())
            done.signal()
        }
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertFalse(fixture.calls.contains("cron resume a"), "rollback must wait for the operation lock")
        // Simulate a new `on` writing on=true while the old guard waits for the lock.
        XCTAssertTrue(JobStore.saveState(fixture.env,
                                         GameState(on: true, since: "2026-12-30T20:00:00+08:00")))
        lock.release()
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        XCTAssertFalse(result.values[0], "state is still on -> the old guard must stay alive")
        XCTAssertFalse(fixture.calls.contains("cron resume a"),
                       "must not resume a guard job while game mode is on: \(fixture.calls)")
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(state.pausedJobs, [PausedJob(id: "a", name: "Alpha")],
                       "pending guard job must be merged into the new state")
        XCTAssertTrue(engine.guardPendingJobs.isEmpty)
    }

    func testGuardRollbackSkipsReenabledJob() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: true, state: "scheduled"),
            jobFixture("b", "Beta", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let engine = fixture.engine
        engine.guardPendingJobs = [PausedJob(id: "a", name: "Alpha"), PausedJob(id: "b", name: "Beta")]

        let exited = engine.guardSyncOnce()
        XCTAssertTrue(exited)
        XCTAssertFalse(fixture.calls.contains("cron resume a"),
                       "a job the user re-enabled must be left alone: \(fixture.calls)")
        XCTAssertTrue(fixture.calls.contains("cron resume b"), fixture.calls)
        XCTAssertTrue(fixture.actionLogText.contains("skipped 1 job(s)"), fixture.actionLogText)
    }

    func testWorkerPreservesJobAppendedByGuardDuringTick() throws {
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "1")
        setTestEnv("FAKE_COLIMA_START_DELAY", "1")
        defer {
            setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil)
            setTestEnv("FAKE_COLIMA_START_DELAY", nil)
            setTestEnv("HOSTILE_FAIL_ID", nil)
        }
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
            jobFixture("x", "Xray", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: true,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 2, attempts: 0)]
        ))
        let engine = fixture.engine
        let done = DispatchSemaphore(value: 0)
        let rcBox = LockedArray<Int32>(repeating: -99, count: 1)
        DispatchQueue.global().async {
            rcBox.set(0, engine.runRestoreWorker())
            done.signal()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 5) { fixture.colimaLogText.contains("start") },
                      "worker must be inside the lock-free colima start")

        // While the worker only holds its snapshot, a guard rollback (failed resume) appends x.
        setTestEnv("HOSTILE_FAIL_ID", "x")
        engine.guardPendingJobs = [PausedJob(id: "x", name: "Xray")]
        XCTAssertTrue(engine.guardSyncOnce(), "no state -> guard rolls back")
        XCTAssertTrue(try XCTUnwrap(JobStore.loadQueue(fixture.env)).pending.contains { $0.id == "x" },
                      "guard appended x while the worker was mid-tick")
        setTestEnv("HOSTILE_FAIL_ID", nil)

        XCTAssertEqual(done.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(rcBox.values[0], 0)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("x")?["enabled"] as? Bool, true,
                       "a job appended by the guard during the worker tick must not be lost")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
    }

    func testWorkerRetriesWhenQueueRemovalFails() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 1, attempts: 0)]
        ))
        var failedOnce = false
        JobStore.testFailDeleteFile = { url in
            guard url.path == fixture.env.queueFile.path, !failedOnce else { return false }
            failedOnce = true
            return true
        }
        defer { JobStore.testFailDeleteFile = nil }

        let rc = runWorkerInBackground(fixture.engine, timeout: 15)
        XCTAssertEqual(rc, 0)
        XCTAssertTrue(fixture.queueLogText.contains("could not remove restore queue"), fixture.queueLogText)
        XCTAssertTrue(fixture.queueLogText.contains("queue complete"), fixture.queueLogText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
    }
}
