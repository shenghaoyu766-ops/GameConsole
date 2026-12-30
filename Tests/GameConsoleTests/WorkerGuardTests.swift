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
        // Jobs must still be waiting on their new due times (the second job is due ~2 s after the
        // wake), not resume immediately from the stale overdue rows.
        XCTAssertGreaterThan(elapsed, 1.5, "jobs must not be resumed immediately after a wake gap")
        XCTAssertLessThan(elapsed, 10, "re-staggered queue should drain shortly after the last due time")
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

    /// The worker tick must commit the restaggered due/attempts it computed in memory: the merge
    /// only applies `updated` entries to rows that exist in the snapshot, so recording the
    /// restaggered jobs in the tick delta is what keeps the new due on disk.
    func testRestaggeredJobsInDeltaSurviveCommitMerge() throws {
        let fixture = try makeFixture(colima: false)
        let now = 1_000_000.0
        let stale = RestoreQueue(
            version: 2, started: now - 300, lastTick: now - 200, colimaPending: false,
            pending: [
                QueueJob(id: "a", name: "Alpha", order: 0, due: now - 150, attempts: 3),
                QueueJob(id: "b", name: "Beta", order: 1, due: now - 140, attempts: 2),
            ]
        )
        fixture.writeQueue(stale)

        var restaggered = stale
        GameEngine.applyWakeRestagger(&restaggered, now: now, staggerBase: 1)
        var updated: [String: QueueJob] = [:]
        for job in restaggered.pending { updated[job.id] = job }
        let snapshot = RestoreQueue(
            version: 2, started: stale.started, lastTick: stale.lastTick, colimaPending: false,
            pending: stale.pending.map { QueueJob(id: $0.id, name: "", order: 0, due: 0, attempts: 0) }
        )
        let outcome = fixture.engine.commitWorkerTick(
            snapshot: snapshot, removed: [], updated: updated,
            clearedColima: false, clearedGateway: false
        )
        guard case .saved(let merged) = outcome else {
            XCTFail("restaggered delta should save, got \(outcome)")
            return
        }
        XCTAssertEqual(merged.pending.map { $0.due }, [now + 1, now + 2])
        XCTAssertEqual(merged.pending.map { $0.attempts }, [0, 0])
        let disk = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertEqual(disk.pending.map { $0.due }, [now + 1, now + 2],
                       "the committed queue must keep the restaggered due, not the stale overdue row")
        XCTAssertEqual(disk.pending.map { $0.attempts }, [0, 0],
                       "the restaggered attempts reset must be persisted too")
    }

    /// End-to-end proof through the real worker: the tick after a wake gap persists the
    /// restaggered queue (new due, attempts reset) before the first resume is allowed to run.
    func testWorkerPersistsRestaggeredQueueBeforeResuming() throws {
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "2")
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
        let rcBox = LockedArray<Int32>(repeating: -99, count: 1)
        let finished = LockedArray<Bool>(repeating: false, count: 1)
        let thread = Thread {
            rcBox.set(0, engine.runRestoreWorker())
            finished.set(0, true)
        }
        thread.start()

        var observed: RestoreQueue?
        let observeDeadline = Date().addingTimeInterval(15)
        while Date() < observeDeadline {
            if let disk = JobStore.loadQueue(fixture.env),
               disk.pending.count == 2,
               disk.pending.allSatisfy({ $0.attempts == 0 }) {
                observed = disk
                break
            }
            if finished.values[0] { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let queue = try XCTUnwrap(observed,
                                  "worker must persist the restaggered due/attempts before resuming")

        XCTAssertEqual(queue.pending.map { $0.id }, ["a", "b"])
        XCTAssertGreaterThan(queue.pending[0].due, now + 1.0,
                             "first due must be pushed to wake+2s, not the stale overdue value")
        XCTAssertEqual(queue.pending[1].due - queue.pending[0].due, 2.0, accuracy: 0.01,
                       "stagger step of 2 s must be preserved between the two jobs")

        let finishDeadline = Date().addingTimeInterval(20)
        while Date() < finishDeadline && !finished.values[0] {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(finished.values[0], "worker must finish the re-staggered queue")
        XCTAssertEqual(rcBox.values[0], 0)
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

    // MARK: P2: worker lock permanent errors, parent started-vs-ready, child liveness

    private func compile(_ source: String, named name: String, in fixture: TestFixture) throws -> String {
        let src = fixture.root.appendingPathComponent("\(name).c")
        let out = fixture.root.appendingPathComponent(name).path
        try source.write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-O0", "-x", "c", src.path, "-o", out]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0, "cc failed building \(name)")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out)
        return out
    }

    func testWorkerExitsNonZeroWhenOpLockIsDirectoryAndKeepsQueue() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        let queue = RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                 pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 1, attempts: 0)])
        fixture.writeQueue(queue)
        try FileManager.default.createDirectory(at: fixture.env.opLockFile, withIntermediateDirectories: true)

        let rc = fixture.engine.runRestoreWorker()
        XCTAssertNotEqual(rc, 0, "permanent op.lock error must exit non-zero")
        XCTAssertEqual(JobStore.loadQueue(fixture.env), queue, "restore queue must be preserved")
        XCTAssertTrue(fixture.queueLogText.contains("cannot open operation lock"), fixture.queueLogText)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false, "no side effects on permanent error")
    }

    func testWorkerExitsNonZeroWhenWorkerLockIsDirectoryAndKeepsQueue() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        let queue = RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                 pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 1, attempts: 0)])
        fixture.writeQueue(queue)
        try FileManager.default.createDirectory(at: fixture.env.workerLockFile, withIntermediateDirectories: true)

        let rc = fixture.engine.runRestoreWorker()
        XCTAssertNotEqual(rc, 0, "unopenable role lock must exit non-zero")
        XCTAssertEqual(JobStore.loadQueue(fixture.env), queue, "restore queue must be preserved")
        XCTAssertTrue(fixture.queueLogText.contains("cannot open worker lock"), fixture.queueLogText)
    }

    func testWorkerContinuesAfterBriefOpLockContention() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([
            jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-12-18T20:00:00+08:00"),
        ])
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                        pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 1, attempts: 0)]))
        let holder = try XCTUnwrap(FileLock(path: fixture.env.opLockFile))
        XCTAssertTrue(holder.lockExclusive(timeout: 0.2))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { holder.release() }

        let rc = runWorkerInBackground(fixture.engine, timeout: 15)
        XCTAssertEqual(rc, 0, "a transient busy lock must be retried, not treated as fatal")
        XCTAssertTrue(fixture.waitUntil(timeout: 3) { fixture.job("a")?["enabled"] as? Bool == true })
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testSpawnRestoreWorkerDistinguishesFailedStartedAndReady() throws {
        let fixture = try makeFixture(colima: false)
        let missing = fixture.root.appendingPathComponent("missing-worker").path
        XCTAssertEqual(GameEngine(env: fixture.env, selfExecutable: missing)
                        .spawnRestoreWorkerAndConfirm(timeout: 0.2), .failed)

        // The fixture self script exits immediately without taking the role lock: started != ready.
        let scriptResult = fixture.engine.spawnRestoreWorkerAndConfirm(timeout: 0.3)
        if case .ready = scriptResult {
            XCTFail("a script that never takes the worker lock must not be reported ready: \(scriptResult)")
        }
        if case .started = scriptResult {} else { XCTFail("expected .started, got \(scriptResult)") }

        let readyWorker = try compile("""
        #include <sys/file.h>
        #include <fcntl.h>
        #include <unistd.h>
        #include <stdio.h>
        #include <stdlib.h>
        int main(void) {
            const char *home = getenv("HERMES_HOME");
            char path[4096];
            snprintf(path, sizeof path, "%s/state/game-mode-restore.lock", home);
            int fd = open(path, O_CREAT | O_RDWR, 0600);
            if (fd < 0) return 3;
            if (flock(fd, LOCK_EX | LOCK_NB) != 0) return 2;
            char buf[32];
            int n = snprintf(buf, sizeof buf, "%d\\n", getpid());
            ftruncate(fd, 0);
            write(fd, buf, n);
            for (;;) pause();
            return 0;
        }
        """, named: "fake-ready-worker", in: fixture)
        let readyEngine = GameEngine(env: fixture.env, selfExecutable: readyWorker)
        let result = readyEngine.spawnRestoreWorkerAndConfirm(timeout: 1.0)
        guard case .ready(let pid) = result else {
            XCTFail("expected .ready for a worker that took the lock, got \(result)")
            return
        }
        XCTAssertEqual(readyEngine.workerLockState(), .busy)
        kill(pid, SIGKILL)
        _ = fixture.waitUntil(timeout: 2) { !ProcessTable.isRunning(pid) }
    }

    func testStopWorkerWaitsForTermIgnoringChildAndPreventsLateResult() throws {
        let fixture = try makeFixture(colima: false)
        let ready = fixture.root.appendingPathComponent("worker-child-ready")
        let marker = fixture.root.appendingPathComponent("worker-child-marker")
        let exe = try compile("""
        #include <sys/file.h>
        #include <fcntl.h>
        #include <signal.h>
        #include <unistd.h>
        #include <stdio.h>
        #include <stdlib.h>
        int main(void) {
            setpgid(0, 0);
            const char *home = getenv("HERMES_HOME");
            char path[4096];
            snprintf(path, sizeof path, "%s/state/game-mode-restore.lock", home);
            int fd = open(path, O_CREAT | O_RDWR, 0600);
            if (fd < 0) return 3;
            if (flock(fd, LOCK_EX | LOCK_NB) != 0) return 2;
            char buf[32];
            int n = snprintf(buf, sizeof buf, "%d\\n", getpid());
            ftruncate(fd, 0);
            write(fd, buf, n);
            pid_t child = fork();
            if (child == 0) {
                close(fd);
                signal(SIGTERM, SIG_IGN);
                signal(SIGINT, SIG_IGN);
                const char *readyPath = getenv("GC_CHILD_READY");
                const char *markerPath = getenv("GC_CHILD_MARKER");
                FILE *f = fopen(readyPath, "w");
                if (f) { fprintf(f, "%d %d\\n", getppid(), getpid()); fclose(f); }
                usleep(1200000);
                FILE *m = fopen(markerPath, "w");
                if (m) { fputs("late", m); fclose(m); }
                _exit(0);
            }
            for (;;) pause();
            return 0;
        }
        """, named: "fake-worker-with-child", in: fixture)
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: exe)
        worker.arguments = ["--restore-worker"]
        var env = ProcessInfo.processInfo.environment
        env["HERMES_HOME"] = fixture.home.path
        env["GC_CHILD_READY"] = ready.path
        env["GC_CHILD_MARKER"] = marker.path
        worker.environment = env
        try worker.run()
        defer {
            if worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
            worker.waitUntilExit()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            FileManager.default.fileExists(atPath: ready.path)
        }, "fake worker child must be running")
        let parts = fixture.readText(ready).split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int32($0) }
        XCTAssertEqual(parts.count, 2, fixture.readText(ready))
        let childPID = parts[1]
        let engine = GameEngine(env: fixture.env, selfExecutable: exe)
        let stopStarted = Date()
        XCTAssertTrue(engine.stopWorker(waitUpTo: 0.3),
                      "stopWorker must kill the verified TERM-ignoring child before reporting success")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(stopStarted), 0.25,
                                    "stopWorker must wait for the child instead of returning when the lock clears")
        XCTAssertFalse(ProcessTable.isRunning(childPID), "child must be gone when stopWorker returns true")
        Thread.sleep(forTimeInterval: 1.4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "child must not be able to write a late result after stop")
    }

    func testCancelActiveSyncChildrenStopsTermIgnoringProcess() throws {
        let fixture = try makeFixture(colima: false)
        let marker = fixture.root.appendingPathComponent("late-result")
        let script = fixture.root.appendingPathComponent("stubborn-hook.sh")
        try "#!/bin/sh\ntrap '' TERM\nsleep 1\necho late > '\(marker.path)'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let done = DispatchSemaphore(value: 0)
        let resultBox = LockedArray<RunResult>(repeating: RunResult(status: -1, output: ""), count: 1)
        DispatchQueue.global().async {
            resultBox.set(0, ProcessRunner.runAndWait(script.path, args: [], env: fixture.env, timeout: 5))
            done.signal()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 3) { !ProcessRunner.activeSyncChildPIDs().isEmpty },
                      "sync child must be registered")
        XCTAssertTrue(ProcessRunner.cancelActiveSyncChildren(grace: 0.2),
                      "cancel must confirm every registered child exited")
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "cancelled hook must not write a late result")
    }

    // Item 3: worker persists hook progress per item; aborted hook resume with a failed queue
    // write must be flushed on stop and `on` must not treat the resumed hook as still paused.
    func testWorkerPersistsHookProgressAndOnReReadsQueueAfterHandshake() throws {
        let fixture = try makeFixture(colima: false)
        _ = fixture.engine // ensure fixture settings (unloadModels=false) are written
        let testBundle = Bundle(for: type(of: self)).bundleURL
        let binary = testBundle.deletingLastPathComponent().appendingPathComponent("GameConsole").path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary), "missing built CLI at \(binary)")

        let alphaLog = fixture.root.appendingPathComponent("alpha.log")
        let betaLog = fixture.root.appendingPathComponent("beta.log")
        let betaMarker = fixture.root.appendingPathComponent("beta.resuming")
        let alpha = fixture.root.appendingPathComponent("hook-alpha.sh")
        let beta = fixture.root.appendingPathComponent("hook-beta.sh")
        try """
        #!/bin/sh
        echo "$1" >> '\(alphaLog.path)'
        if [ "$1" = resume ]; then chmod 555 "$HERMES_HOME/state"; fi
        exit 0
        """.write(to: alpha, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        echo "$1" >> '\(betaLog.path)'
        if [ "$1" = resume ]; then
          echo started > '\(betaMarker.path)'
          exec sleep 30
        fi
        echo done >> '\(betaLog.path)'
        exit 0
        """.write(to: beta, atomically: true, encoding: .utf8)
        for script in [alpha, beta] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        let catalog: [String: Any] = [
            "version": 1,
            "replace_builtin": true,
            "providers": [
                ["id": "alpha", "name": "Alpha Hook", "kind": "scheduler",
                 "commands": [alpha.path], "pause": [alpha.path, "pause"], "resume": [alpha.path, "resume"]],
                ["id": "beta", "name": "Beta Hook", "kind": "scheduler",
                 "commands": [beta.path], "pause": [beta.path, "pause"], "resume": [beta.path, "resume"]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.env.agentCatalogFile)

        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: false,
            pending: [
                QueueJob(id: "provider:alpha", name: "Alpha Hook", order: 0, due: now - 10, attempts: 0),
                QueueJob(id: "provider:beta", name: "Beta Hook", order: 1, due: now - 10, attempts: 0),
            ]
        ))
        let engine = GameEngine(env: fixture.env, selfExecutable: binary)
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: binary)
        worker.arguments = ["--restore-worker"]
        var workerEnv = ProcessInfo.processInfo.environment
        workerEnv["HERMES_HOME"] = fixture.home.path
        workerEnv["GAMECONSOLE_STAGGER_SECONDS"] = "1"
        worker.environment = workerEnv
        try worker.run()
        defer {
            if worker.isRunning { kill(worker.processIdentifier, SIGKILL) }
            worker.waitUntilExit()
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.env.stateDir.path)
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 8) {
            FileManager.default.fileExists(atPath: betaMarker.path)
        }, "worker must resume alpha then block on beta: \(fixture.queueLogText)")
        XCTAssertEqual(fixture.readText(alphaLog).trimmingCharacters(in: .whitespacesAndNewlines), "resume")
        // Restore write access so the worker's exit flush can persist the alpha removal.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.env.stateDir.path)

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            fixture.readText(alphaLog).contains("pause")
        }, "alpha must be paused again by on after the handshake: \(fixture.readText(alphaLog)) | \(on.output)")
        let alphaLines = fixture.readText(alphaLog).split(separator: "\n").map(String.init)
        XCTAssertEqual(alphaLines.filter { $0 == "resume" }.count, 1, "alpha resumed exactly once: \(alphaLines)")
        XCTAssertEqual(alphaLines.filter { $0 == "pause" }.count, 1, "alpha must be paused by the new on: \(alphaLines)")
        XCTAssertFalse(fixture.readText(betaLog).contains("done"), "blocked beta resume must be cancelled: \(fixture.readText(betaLog))")
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(Set(state.pausedJobs.map { $0.id }), ["provider:alpha", "provider:beta"])
        XCTAssertNil(JobStore.loadQueue(fixture.env))
        XCTAssertTrue(fixture.waitUntil(timeout: 3) { !worker.isRunning })
    }

    // MARK: P2: guard session choice + restart rearm

    func testOldGuardHonorsNewSessionChoiceAndDoesNotPauseRestoredJobs() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        let engine = fixture.engine
        // Session 1: guard captured with cron guarding enabled.
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s1", guardEnabled: true, sessionId: "session-1")))
        XCTAssertFalse(engine.guardSyncOnce())
        XCTAssertEqual(engine.guardSessionID, "session-1")

        // Intermediate off + new on with cron disabled: job a was restored and is enabled.
        try fixture.setJobEnabled(id: "a", enabled: true, state: "scheduled")
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s2", guardEnabled: false, sessionId: "session-2")))
        XCTAssertTrue(engine.guardSyncOnce(), "old guard must exit when the new session disabled cron guarding")
        XCTAssertFalse(fixture.calls.contains("cron pause a"),
                       "old guard must not pause jobs under a disabled-guard session: \(fixture.calls)")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
    }

    func testOldGuardRollsBackPendingJobsWhenNewSessionDisabledGuard() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        let engine = fixture.engine
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s1", guardEnabled: true, sessionId: "session-1")))
        XCTAssertFalse(engine.guardSyncOnce())
        engine.guardPendingJobs = [PausedJob(id: "a", name: "Alpha")]
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s2", guardEnabled: false, sessionId: "session-2")))
        XCTAssertTrue(engine.guardSyncOnce())
        XCTAssertTrue(fixture.calls.contains("cron resume a"), "pending job of the old session must be restored: \(fixture.calls)")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs ?? [], [])
    }

    func testGuardChoiceTogglesAcrossSessions() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused", pausedAt: "2026-01-01T00:00:00+08:00")])
        // Session 1 enabled, session 2 disabled, session 3 enabled again (old guard skips off).
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s1", guardEnabled: true, sessionId: "s1")))
        let guard1 = fixture.engine
        XCTAssertFalse(guard1.guardSyncOnce())
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s2", guardEnabled: false, sessionId: "s2")))
        XCTAssertTrue(guard1.guardSyncOnce(), "old guard exits on disabled new session")

        let guard2 = fixture.engine
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s2", guardEnabled: false, sessionId: "s2")))
        XCTAssertTrue(guard2.guardSyncOnce(), "a guard for a disabled session must not stay alive")
        XCTAssertEqual(guard2.guardSessionID, "s2")
        XCTAssertFalse(fixture.calls.contains("cron pause a"))

        // Session 3 enabled again: a guard for it pauses newly enabled jobs.
        try fixture.setJobEnabled(id: "a", enabled: true, state: "scheduled")
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s3", guardEnabled: true, sessionId: "s3")))
        let guard3 = fixture.engine
        XCTAssertFalse(guard3.guardSyncOnce())
        XCTAssertTrue(fixture.calls.contains("cron pause a"), fixture.calls)
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.map { $0.id }, ["a"])
    }

    func testTurnOnAlreadyOnDoesNotReArmGuardForSessionThatDisabledCron() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        savePauseCronEnabled(fixture)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s", guardEnabled: false, sessionId: "s-disabled")))
        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("game mode is already on"), on.output)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertFalse(fixture.selfLogText.contains("--guard"),
                       "current preference must not add a guard to an old disabled session")
        XCTAssertTrue(engine.rearmGuardIfNeeded())
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertFalse(fixture.selfLogText.contains("--guard"))
    }

    private func savePauseCronEnabled(_ fixture: TestFixture, pauseCron: Bool = true) {
        var s = ConsoleSettings()
        s.pauseCron = pauseCron
        s.unloadModels = false
        s.stopColima = false
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
    }

    func testRearmGuardIfNeededAfterRestartAndFailure() throws {
        // Normal re-arm: state still on with guard enabled and no guard process running.
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        savePauseCronEnabled(fixture)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(
            on: true, since: "s", guardEnabled: true, sessionId: "restart-session")))
        let engine = fixture.engine
        XCTAssertTrue(engine.rearmGuardIfNeeded())
        XCTAssertTrue(fixture.waitUntil(timeout: 2) { fixture.selfLogText.contains("--guard") },
                      "restart must re-arm the guard for an enabled session: \(fixture.selfLogText)")

        // Failure must be reported (not ok) and leave the state intact.
        let missing = fixture.root.appendingPathComponent("no-such-self").path
        let broken = GameEngine(env: fixture.env, selfExecutable: missing)
        XCTAssertFalse(broken.rearmGuardIfNeeded(), "failed guard restart must not report success")
        XCTAssertNotNil(JobStore.loadState(fixture.env))
        XCTAssertTrue(fixture.actionLogText.contains("guard is not running and could not be started"),
                      fixture.actionLogText)

        // The persisted session disabled cron: never re-arm, even if current preferences enable it.
        let second = try makeFixture(colima: false)
        try second.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        savePauseCronEnabled(second, pauseCron: true)
        XCTAssertTrue(JobStore.saveState(second.env, GameState(
            on: true, since: "s", guardEnabled: false, sessionId: "disabled-session")))
        XCTAssertTrue(second.engine.rearmGuardIfNeeded())
        let again = second.engine.turnOn()
        XCTAssertTrue(again.ok, again.output)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertFalse(second.selfLogText.contains("--guard"), second.selfLogText)
    }


    // MARK: P2: jobs.json missing/corrupt backoff and hook-only workers

    func testWorkerKeepsDueCronJobWhenJobsMissingThenResumesOnceWhenItReappears() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                        pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 5, attempts: 0)]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.jobsFile.path))
        let engine = fixture.engine
        let done = DispatchSemaphore(value: 0)
        let rcBox = LockedArray<Int32>(repeating: -99, count: 1)
        DispatchQueue.global().async {
            rcBox.set(0, engine.runRestoreWorker())
            done.signal()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            fixture.queueLogText.contains("jobs.json unreadable")
        }, fixture.queueLogText)
        XCTAssertEqual(JobStore.loadQueue(fixture.env)?.pending.map { $0.id }, ["a"],
                       "an unconfirmable cron job must be kept while jobs.json is missing")
        XCTAssertFalse(fixture.calls.contains("cron resume a"))

        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(rcBox.values[0], 0)
        XCTAssertEqual(fixture.calls.components(separatedBy: "cron resume a").count - 1, 1,
                       "job must be resumed exactly once after jobs.json returns: \(fixture.calls)")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testWorkerKeepsDueCronJobWhenJobsCorruptThenResumesOnceWhenFixed() throws {
        let fixture = try makeFixture(colima: false)
        try "not json {{{".write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                        pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now - 5, attempts: 0)]))
        let engine = fixture.engine
        let done = DispatchSemaphore(value: 0)
        let rcBox = LockedArray<Int32>(repeating: -99, count: 1)
        DispatchQueue.global().async {
            rcBox.set(0, engine.runRestoreWorker())
            done.signal()
        }
        XCTAssertTrue(fixture.waitUntil(timeout: 3) {
            fixture.queueLogText.contains("jobs.json unreadable")
        }, fixture.queueLogText)
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertEqual(JobStore.loadQueue(fixture.env)?.pending.map { $0.id }, ["a"])
        XCTAssertFalse(fixture.calls.contains("cron resume a"))

        try fixture.writeJobs([jobFixture("a", "Alpha", enabled: false, state: "paused")])
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(rcBox.values[0], 0)
        XCTAssertEqual(fixture.calls.components(separatedBy: "cron resume a").count - 1, 1,
                       "job must be resumed exactly once: \(fixture.calls)")
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testWorkerResumesHookWithoutReadingCorruptJobsFile() throws {
        let fixture = try makeFixture(colima: false)
        _ = fixture.engine
        let hookLog = fixture.root.appendingPathComponent("hook-provider.log")
        let hook = fixture.root.appendingPathComponent("hook-provider.sh")
        try "#!/bin/sh\necho \"$1\" >> '\(hookLog.path)'\nexit 0\n"
            .write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let catalog: [String: Any] = [
            "version": 1, "replace_builtin": true,
            "providers": [["id": "demo", "name": "Demo Hook", "kind": "scheduler",
                           "commands": [hook.path], "pause": [hook.path, "pause"],
                           "resume": [hook.path, "resume"]]],
        ]
        try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.env.agentCatalogFile)
        try "not json".write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: false,
                                        pending: [QueueJob(id: "provider:demo", name: "Demo Hook", order: 0,
                                                           due: now - 5, attempts: 0)]))
        let rc = runWorkerInBackground(fixture.engine, timeout: 15)
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(fixture.readText(hookLog).trimmingCharacters(in: .whitespacesAndNewlines), "resume")
        XCTAssertFalse(fixture.queueLogText.contains("jobs.json unreadable"),
                       "a hooks-only queue must not read or report jobs.json: \(fixture.queueLogText)")
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }
}
