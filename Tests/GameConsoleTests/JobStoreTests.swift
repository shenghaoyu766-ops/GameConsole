import XCTest
import Foundation
@testable import GameConsoleCore

final class JobStoreTests: GameConsoleTestCase {

    func testDecodeOldV023StateFormat() throws {
        let old = """
        {
          "on": true,
          "since": "2026-12-01T10:00:00+08:00",
          "paused_jobs": [{"name": "Model Refresh", "id": "model-refresh"}],
          "models_before": ["qwen3"],
          "colima_stopped": true,
          "hermes_hidden": false,
          "free_after": "91"
        }
        """
        let state = try XCTUnwrap(JobStore.decodeState(Data(old.utf8)))
        XCTAssertTrue(state.on)
        XCTAssertEqual(state.since, "2026-12-01T10:00:00+08:00")
        XCTAssertEqual(state.pausedJobs, [PausedJob(id: "model-refresh", name: "Model Refresh")])
        XCTAssertTrue(state.colimaStopped)
        XCTAssertNil(state.freeBefore)
        XCTAssertEqual(state.freeAfter, 91)
    }

    func testStateRoundTripAndV2Shape() throws {
        let fixture = try makeFixture(colima: false)
        let state = GameState(
            on: true,
            since: "2026-12-18T21:30:00+08:00",
            pausedJobs: [PausedJob(id: "a", name: "Alpha"), PausedJob(id: "b", name: "Beta")],
            colimaStopped: true,
            freeBefore: 42,
            freeAfter: 68
        )
        JobStore.saveState(fixture.env, state)
        let loaded = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertEqual(loaded, state)

        let data = try Data(contentsOf: fixture.env.stateFile)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["version"] as? Int, 2)
        XCTAssertEqual(obj["on"] as? Bool, true)
        XCTAssertEqual(obj["since"] as? String, "2026-12-18T21:30:00+08:00")
        XCTAssertEqual(obj["colima_stopped"] as? Bool, true)
        XCTAssertEqual(obj["free_before"] as? Int, 42)
        XCTAssertEqual(obj["free_after"] as? Int, 68)
        let paused = try XCTUnwrap(obj["paused_jobs"] as? [[String: Any]])
        XCTAssertEqual(paused.count, 2)
        XCTAssertEqual(paused[0]["id"] as? String, "a")
        XCTAssertEqual(paused[0]["name"] as? String, "Alpha")

        XCTAssertNil(JobStore.decodeState(Data("not json".utf8)))
        let emptyEnv = HermesEnv(hermesHome: fixture.root, hermesBin: fixture.hermesPath, colimaBin: nil)
        XCTAssertNil(JobStore.loadState(emptyEnv))
    }

    func testProtectListRoundTripAndMatching() throws {
        let fixture = try makeFixture(colima: false)
        let engine = fixture.engine
        engine.setProtected(jobID: "a", name: "Alpha", protected: true)
        engine.setProtected(jobID: "b", name: "Beta", protected: true)

        let list = JobStore.loadProtect(fixture.env)
        XCTAssertEqual(Set(list.protectedIds), ["a", "b"])
        XCTAssertEqual(Set(list.protectedNames), ["Alpha", "Beta"])

        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.env.protectFile)) as? [String: Any])
        XCTAssertEqual(Set(raw["protected_ids"] as? [String] ?? []), ["a", "b"])
        XCTAssertEqual(Set(raw["protected_names"] as? [String] ?? []), ["Alpha", "Beta"])

        let alpha = JobInfo(id: "a", name: "Alpha", enabled: true)
        let renamed = JobInfo(id: "renamed", name: "Alpha", enabled: true)
        let other = JobInfo(id: "z", name: "Zeta", enabled: true)
        XCTAssertTrue(JobStore.isProtected(alpha, list))
        XCTAssertTrue(JobStore.isProtected(renamed, list), "name match")
        XCTAssertFalse(JobStore.isProtected(other, list))

        engine.setProtected(jobID: "a", name: "Alpha", protected: false)
        let after = JobStore.loadProtect(fixture.env)
        XCTAssertEqual(after.protectedIds, ["b"])
        XCTAssertEqual(after.protectedNames, ["Beta"])
        XCTAssertFalse(JobStore.isProtected(alpha, after))
    }

    func testJobInfoDecodeDefaultsAndCorruptJobs() throws {
        let fixture = try makeFixture(colima: false)
        let raw = """
        {"jobs": [
          {"id": "a"},
          {"name": "Only Name"},
          {"id": "c", "name": "C", "enabled": false, "state": "paused",
           "paused_at": "2026-01-01T00:00:00+08:00", "schedule_display": "every 1h"},
          {"id": "d", "name": "D", "enabled": true, "extra_key": 123}
        ]}
        """
        try raw.write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        let jobs = JobStore.loadJobs(fixture.env)
        XCTAssertEqual(jobs.count, 4)

        XCTAssertEqual(jobs[0].id, "a")
        XCTAssertEqual(jobs[0].name, "a", "missing name defaults to id")
        XCTAssertTrue(jobs[0].enabled, "missing enabled defaults to true")

        XCTAssertEqual(jobs[1].name, "Only Name")
        XCTAssertEqual(jobs[1].id, "Only Name", "missing id falls back to a deterministic value (the name)")
        XCTAssertTrue(jobs[1].enabled)

        XCTAssertEqual(jobs[2].id, "c")
        XCTAssertEqual(jobs[2].name, "C")
        XCTAssertFalse(jobs[2].enabled)
        XCTAssertEqual(jobs[2].state, "paused")
        XCTAssertEqual(jobs[2].pausedAt, "2026-01-01T00:00:00+08:00")
        XCTAssertEqual(jobs[2].scheduleDisplay, "every 1h")

        XCTAssertEqual(jobs[3].id, "d")
        XCTAssertTrue(jobs[3].enabled)

        try "not json at all".write(to: fixture.env.jobsFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(JobStore.loadJobs(fixture.env), [])
        XCTAssertNil(JobStore.loadJobsChecked(fixture.env), "corrupt jobs.json must be distinguishable from empty")

        try FileManager.default.removeItem(at: fixture.env.jobsFile)
        XCTAssertEqual(JobStore.loadJobs(fixture.env), [])
        XCTAssertNil(JobStore.loadJobsChecked(fixture.env), "missing jobs.json must be distinguishable from empty")
    }

    func testJobInfoCodableRoundTrip() throws {
        let job = JobInfo(id: "x", name: "X", enabled: false, state: "paused",
                          pausedAt: "2026-01-01T00:00:00+08:00", scheduleDisplay: "every 2h",
                          nextRunAt: "2026-01-02T00:00:00+08:00", script: "run.sh")
        let data = try JSONEncoder().encode(job)
        let decoded = try JSONDecoder().decode(JobInfo.self, from: data)
        XCTAssertEqual(decoded, job)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["paused_at"] as? String, "2026-01-01T00:00:00+08:00")
        XCTAssertEqual(obj["schedule_display"] as? String, "every 2h")
        XCTAssertEqual(obj["next_run_at"] as? String, "2026-01-02T00:00:00+08:00")
    }

    func testRestoreQueueRoundTripAndMissingFields() throws {
        let queue = RestoreQueue(
            version: 2,
            started: 1000,
            lastTick: 1015,
            colimaPending: true,
            pending: [
                QueueJob(id: "a", name: "Alpha", order: 0, due: 1060, attempts: 1),
                QueueJob(id: "b", name: "Beta", order: 1, due: 1120, attempts: 0),
            ]
        )
        let data = try XCTUnwrap(JobStore.encodeQueue(queue))
        XCTAssertEqual(JobStore.decodeQueue(data), queue)

        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["version"] as? Int, 2)
        XCTAssertEqual(obj["last_tick"] as? Double, 1015)
        XCTAssertEqual(obj["colima_pending"] as? Bool, true)
        let pending = try XCTUnwrap(obj["pending"] as? [[String: Any]])
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(pending[0]["due"] as? Double, 1060)
        XCTAssertEqual(pending[0]["attempts"] as? Int, 1)

        let minimal = #"{"pending": [{"id": "a", "name": "Alpha"}, {"id": "b", "order": 2, "due": 123.5, "attempts": 1}]}"#
        let decoded = try XCTUnwrap(JobStore.decodeQueue(Data(minimal.utf8)))
        XCTAssertEqual(decoded.version, 2)
        XCTAssertEqual(decoded.started, 0)
        XCTAssertEqual(decoded.lastTick, 0)
        XCTAssertFalse(decoded.colimaPending)
        XCTAssertEqual(decoded.pending[0], QueueJob(id: "a", name: "Alpha", order: 0, due: 0, attempts: 0))
        XCTAssertEqual(decoded.pending[1], QueueJob(id: "b", name: "b", order: 2, due: 123.5, attempts: 1))

        XCTAssertNil(JobStore.decodeQueue(Data("garbage".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data(#"{"pending": "nope"}"#.utf8)))
    }

    func testEncodingFailureDoesNotWriteStateOrQueue() throws {
        let fixture = try makeFixture(colima: false)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(on: true, since: "now")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        JobStore.deleteFile(fixture.env.stateFile)
        let stamp = Date().timeIntervalSince1970
        let invalidQueue = RestoreQueue(started: stamp, lastTick: .infinity,
                                        colimaPending: false, pending: [])
        XCTAssertFalse(JobStore.saveQueue(fixture.env, invalidQueue))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.queueFile.path))
    }

    // MARK: P2: strict numeric decode validation

    func testDecodeQueueRejectsCorruptNumericAndMissingBounds() {
        let now = Date().timeIntervalSince1970
        // last_tick valid + due "nan": both time comparisons would be false and silently drop.
        let nanDue = "{\"version\":2,\"started\":\(now),\"last_tick\":\(now),\"pending\":[{\"id\":\"a\",\"name\":\"A\",\"order\":0,\"due\":\"nan\",\"attempts\":0}]}"
        XCTAssertNil(JobStore.decodeQueue(Data(nanDue.utf8)), "due=nan must make the queue corrupt")
        let nanTick = "{\"version\":2,\"started\":\(now),\"last_tick\":\"nan\",\"pending\":[]}"
        XCTAssertNil(JobStore.decodeQueue(Data(nanTick.utf8)))
        let infDue = "{\"version\":2,\"started\":1,\"last_tick\":1,\"pending\":[{\"id\":\"a\",\"due\":\"inf\"}]}"
        XCTAssertNil(JobStore.decodeQueue(Data(infDue.utf8)))

        // Negative epoch timestamps are rejected.
        XCTAssertNil(JobStore.decodeQueue(Data("{\"started\":-1,\"last_tick\":10,\"pending\":[]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"started\":10,\"last_tick\":-5,\"pending\":[]}".utf8)))

        // attempts must be non-negative and bounded; Int.max previously overflowed on failure.
        let maxAttempts = "{\"pending\":[{\"id\":\"a\",\"attempts\":\(Int.max)}]}"
        XCTAssertNil(JobStore.decodeQueue(Data(maxAttempts.utf8)), "attempts Int.max must be corrupt")
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"attempts\":-1}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"attempts\":1001}]}".utf8)))
        XCTAssertNotNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"attempts\":1000}]}".utf8)))

        // order / parks ranges and field types.
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"order\":-1}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"order\":1000001}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"parks\":-1}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"parks\":\(Int.max)}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"name\":123}]}".utf8)))
        XCTAssertNil(JobStore.decodeQueue(Data("{\"colima_pending\":\"yes\",\"pending\":[]}".utf8)))
        XCTAssertNotNil(JobStore.decodeQueue(Data("{\"pending\":[{\"id\":\"a\",\"order\":1000000,\"due\":0,\"attempts\":0,\"parks\":1}]}".utf8)))
    }

    func testDecodeQueueLegacyMissingFieldsGetDefaults() throws {
        let legacy = #"{"pending":[{"id":"a"},{"id":"b","order":3,"due":42.5,"attempts":2,"parks":1}]}"#
        let q = try XCTUnwrap(JobStore.decodeQueue(Data(legacy.utf8)))
        XCTAssertEqual(q.version, 2)
        XCTAssertEqual(q.started, 0)
        XCTAssertEqual(q.lastTick, 0)
        XCTAssertFalse(q.colimaPending)
        XCTAssertFalse(q.gatewayPending)
        XCTAssertEqual(q.pending[0], QueueJob(id: "a", name: "a", order: 0, due: 0, attempts: 0, parks: 0))
        XCTAssertEqual(q.pending[1], QueueJob(id: "b", name: "b", order: 3, due: 42.5, attempts: 2, parks: 1))
        let nanFree = Data("{\"on\":true,\"paused_jobs\":[],\"free_before\":\"nan\"}".utf8)
        XCTAssertNil(JobStore.decodeState(nanFree))
        let outOfRange = Data("{\"on\":true,\"paused_jobs\":[],\"free_after\":200}".utf8)
        XCTAssertNil(JobStore.decodeState(outOfRange))
        let negative = Data("{\"on\":true,\"paused_jobs\":[],\"free_before\":-1}".utf8)
        XCTAssertNil(JobStore.decodeState(negative))
    }

    // MARK: P2: I/O error vs corrupt, safe delete, unique bad backups

    func testDeleteFileRefusesDirectoryAndLeavesContents() throws {
        let fixture = try makeFixture(colima: false)
        let dir = fixture.env.queueFile
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sentinel = dir.appendingPathComponent("sentinel.txt")
        try "keep-me".write(to: sentinel, atomically: true, encoding: .utf8)
        XCTAssertFalse(JobStore.deleteFile(dir), "deleteFile must refuse removing a directory")
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep-me")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
    }

    func testMoveToBadCreatesUniqueBackupsAndReportsFailure() throws {
        let fixture = try makeFixture(colima: false)
        let engine = fixture.engine
        try "bad-one".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        let first = engine.moveToBad(fixture.env.queueFile)
        XCTAssertEqual(first, fixture.env.queueBadFile)
        try "bad-two".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        let second = engine.moveToBad(fixture.env.queueFile)
        XCTAssertEqual(second?.path, fixture.env.queueBadFile.path + ".1")
        XCTAssertEqual(fixture.readText(fixture.env.queueBadFile), "bad-one", "old backup must not be deleted")
        XCTAssertEqual(fixture.readText(second!), "bad-two")

        // Move failure must leave the source untouched and report nil.
        try "cannot-move".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.env.stateDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.env.stateDir.path) }
        XCTAssertNil(engine.moveToBad(fixture.env.queueFile), "failed move must return nil")
        XCTAssertEqual(fixture.readText(fixture.env.queueFile), "cannot-move")
    }

    func testCorruptStateMovesToBadButIOErrorKeepsFile() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        // Corrupt decode: turnOn moves the file to a unique .bad backup and aborts.
        try "garbage-state".write(to: fixture.env.stateFile, atomically: true, encoding: .utf8)
        let corrupt = fixture.engine.turnOn()
        XCTAssertFalse(corrupt.ok, corrupt.output)
        XCTAssertTrue(corrupt.output.contains("unreadable"), corrupt.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        XCTAssertEqual(fixture.readText(fixture.env.stateBadFile), "garbage-state")

        // I/O failure (permission denied): file is kept intact, nothing moved.
        try "{\"on\":true,\"paused_jobs\":[]}".write(to: fixture.env.stateFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.env.stateFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.env.stateFile.path) }
        let ioOn = fixture.engine.turnOn()
        XCTAssertFalse(ioOn.ok, ioOn.output)
        XCTAssertTrue(ioOn.output.contains("could not read state file"), ioOn.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.env.stateFile.path), "unreadable file must be kept")
        let ioOff = fixture.engine.turnOff(now: true)
        XCTAssertFalse(ioOff.ok, ioOff.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateBadFile.path + ".1"))
    }

    func testFlushCorruptQueueKeepsUniqueBackupsAndReportsMoveFailure() throws {
        let fixture = try makeFixture(colima: false)
        let engine = fixture.engine
        try "bad-q1".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        let first = engine.resumeQueueNow()
        XCTAssertTrue(first.ok, first.output)
        XCTAssertTrue(first.output.contains("moved to"), first.output)
        XCTAssertEqual(fixture.readText(fixture.env.queueBadFile), "bad-q1")

        try "bad-q2".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        let second = engine.resumeQueueNow()
        XCTAssertTrue(second.ok, second.output)
        XCTAssertEqual(fixture.readText(fixture.env.queueBadFile), "bad-q1", "earlier backup preserved")
        XCTAssertEqual(fixture.readText(URL(fileURLWithPath: fixture.env.queueBadFile.path + ".1")), "bad-q2")

        // Move failure: report failure truthfully and keep the corrupt queue in place.
        try "bad-q3".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.env.stateDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.env.stateDir.path) }
        let failed = engine.resumeQueueNow()
        XCTAssertFalse(failed.ok, failed.output)
        XCTAssertTrue(failed.output.contains("could not be moved aside"), failed.output)
        XCTAssertFalse(failed.output.contains("moved to"), failed.output)
        XCTAssertEqual(fixture.readText(fixture.env.queueFile), "bad-q3")
    }

    // MARK: P3: queue log appends complete short writes and retries EINTR

    func testQueueLogAppendCompletesShortWritesAndRetriesEINTR() throws {
        let fixture = try makeFixture(colima: false)
        defer {
            JobStore.testLogWrite = nil
            JobStore.testLogWriteFailure = nil
        }
        let firstLine = "resume Alpha ok ✅"
        var calls = 0
        JobStore.testLogWrite = { fd, pointer, count in
            calls += 1
            return write(fd, pointer, min(3, count))
        }
        XCTAssertTrue(JobStore.appendLine(fixture.env.queueLog, firstLine))
        XCTAssertGreaterThan(calls, 1, "a short write must be completed across multiple writes")
        XCTAssertEqual(fixture.readText(fixture.env.queueLog), firstLine + "\n")

        // EINTR after a partial write is retried; the line is neither truncated nor duplicated.
        let secondLine = "second line after EINTR"
        var attempts = 0
        JobStore.testLogWrite = { fd, pointer, count in
            attempts += 1
            if attempts == 1 { return write(fd, pointer, min(4, count)) }
            if attempts == 2 {
                errno = EINTR
                return -1
            }
            return write(fd, pointer, count)
        }
        XCTAssertTrue(JobStore.appendLine(fixture.env.queueLog, secondLine))
        XCTAssertGreaterThan(attempts, 2)
        XCTAssertEqual(fixture.readText(fixture.env.queueLog), firstLine + "\n" + secondLine + "\n")

        // A permanent failure is recorded instead of being silently ignored.
        var recorded: (url: URL, error: Int32)?
        JobStore.testLogWriteFailure = { url, error in recorded = (url, error) }
        JobStore.testLogWrite = { _, _, _ in
            errno = ENOSPC
            return -1
        }
        XCTAssertFalse(JobStore.appendLine(fixture.env.queueLog, "dropped"))
        XCTAssertEqual(recorded?.url.path, fixture.env.queueLog.path)
        XCTAssertEqual(recorded?.error, ENOSPC)
        XCTAssertEqual(fixture.readText(fixture.env.queueLog), firstLine + "\n" + secondLine + "\n",
                       "a failed append must not alter the existing log")
    }
}
