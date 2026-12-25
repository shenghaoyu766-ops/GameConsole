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
}
