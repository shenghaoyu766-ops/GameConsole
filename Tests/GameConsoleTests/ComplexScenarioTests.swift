import XCTest
import Foundation
@testable import GameConsoleCore

/// Deterministic stress/edge scenarios: scope matrix, randomized job/settings cycles, hostile
/// filesystem environments, unicode paths, corrupt settings and queue adoption stress.
final class ComplexScenarioTests: GameConsoleTestCase {

    private func save(_ fixture: TestFixture, _ mutate: (inout ConsoleSettings) -> Void) {
        var s = ConsoleSettings()
        s.unloadModels = false
        mutate(&s)
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
    }

    func testScopeMatrixAcrossAllOnOffCycles() throws {
        for bits in 0..<8 {
            let fixture = try makeFixture(colima: true, colimaRunning: true)
            let pauseCron = bits & 1 != 0
            let notifyRestoreFailure = bits & 2 != 0
            let stopColima = bits & 4 != 0
            try fixture.writeJobs([
                jobFixture("a", "Alpha"),
                jobFixture("b", "Beta", enabled: false),
                jobFixture("c", "Gamma"),
            ])
            let engine = fixture.engine
            XCTAssertTrue(engine.setProtected(jobID: "c", name: "Gamma", protected: true))
            save(fixture) { s in
                s.pauseCron = pauseCron
                s.notifyRestoreFailure = notifyRestoreFailure
                s.stopColima = stopColima
                s.staggeredRestore = false
            }

            let on = engine.turnOn()
            XCTAssertTrue(on.ok, "bits=\(bits): \(on.output)")
            XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, false, "disabled job must stay disabled")
            XCTAssertEqual(fixture.job("c")?["enabled"] as? Bool, true, "protected job must stay enabled")
            let state = JobStore.loadState(fixture.env)
            XCTAssertNotNil(state, "turnOn should write state for bits=\(bits)")
            if pauseCron {
                XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, false, "bits=\(bits)")
                XCTAssertEqual(state?.pausedJobs.map(\.id), ["a"], "bits=\(bits)")
                XCTAssertTrue(fixture.waitUntil { fixture.selfLogText.contains("--guard") }, "guard expected bits=\(bits)")
            } else {
                XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "cron disabled bits=\(bits)")
                XCTAssertEqual(state?.pausedJobs.count, 0, "bits=\(bits)")
                XCTAssertTrue(on.output.contains("Hermes cron disabled in settings"), on.output)
                Thread.sleep(forTimeInterval: 0.08)
                XCTAssertFalse(fixture.selfLogText.contains("--guard"), "no guard when cron disabled")
            }
            XCTAssertTrue(on.output.contains("model unload disabled in settings"), on.output)
            if stopColima {
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path), "bits=\(bits)")
                XCTAssertTrue(fixture.colimaLogText.contains("stop"), "bits=\(bits)")
            } else {
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path), "bits=\(bits)")
                XCTAssertFalse(fixture.colimaLogText.contains("stop"), "bits=\(bits)")
                XCTAssertTrue(on.output.contains("colima stop disabled in settings"), on.output)
            }

            let off = engine.turnOff(now: true)
            XCTAssertTrue(off.ok, "bits=\(bits): \(off.output)")
            XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "restored bits=\(bits)")
            XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, false, "bits=\(bits)")
            XCTAssertEqual(fixture.job("c")?["enabled"] as? Bool, true, "bits=\(bits)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path), "bits=\(bits)")
            XCTAssertNil(JobStore.loadQueue(fixture.env), "bits=\(bits)")
            if stopColima {
                XCTAssertTrue(fixture.waitUntil { FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path) },
                              "colima restored bits=\(bits)")
            } else {
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path), "colima untouched bits=\(bits)")
            }
        }
    }

    func testRandomizedScopeAndJobCycles() throws {
        var rng = LCG(seed: 0xC0FFEE)
        for iteration in 0..<16 {
            let fixture = try makeFixture(colima: true, colimaRunning: rng.next() % 2 == 0)
            let count = Int(rng.next() % 7)
            var jobs: [[String: Any]] = []
            var protected: Set<String> = []
            var initiallyEnabled: [String: Bool] = [:]
            for i in 0..<count {
                let id = "job\(i)"
                let enabled = rng.next() % 3 != 0
                jobs.append(jobFixture(id, "Task \(i)", enabled: enabled))
                initiallyEnabled[id] = enabled
                if i > 0 && rng.next() % 4 == 0 { protected.insert(id) }
            }
            try fixture.writeJobs(jobs)
            let engine = fixture.engine
            for id in protected {
                XCTAssertTrue(engine.setProtected(jobID: id, name: "Task \(id.dropFirst(3))", protected: true))
            }
            let pauseCron = rng.next() % 5 != 0
            let stopColima = rng.next() % 3 != 0
            let notifyRestoreFailure = rng.next() % 2 == 0
            let colimaInitiallyRunning = FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path)
            save(fixture) { s in
                s.pauseCron = pauseCron
                s.stopColima = stopColima
                s.notifyRestoreFailure = notifyRestoreFailure
                s.staggeredRestore = false
                s.staggerSeconds = [30, 60, 120][Int(rng.next() % 3)]
                s.reminderHours = [0, 2, 4][Int(rng.next() % 3)]
                s.refreshInterval = [1.0, 2.0, 5.0][Int(rng.next() % 3)]
            }

            let on = engine.turnOn()
            XCTAssertTrue(on.ok, "iter=\(iteration): \(on.output)")
            let expectedPaused = pauseCron
                ? initiallyEnabled.filter { $0.value && !protected.contains($0.key) }.map(\.key).sorted()
                : []
            let state = JobStore.loadState(fixture.env)
            XCTAssertEqual(state?.pausedJobs.map(\.id).sorted(), expectedPaused, "iter=\(iteration)")
            for (id, wasEnabled) in initiallyEnabled {
                let now = fixture.job(id)?["enabled"] as? Bool
                if expectedPaused.contains(id) {
                    XCTAssertEqual(now, false, "iter=\(iteration) \(id)")
                } else {
                    XCTAssertEqual(now, wasEnabled, "iter=\(iteration) \(id)")
                }
            }
            let runningAfterOn = FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path)
            XCTAssertEqual(runningAfterOn, stopColima ? false : colimaInitiallyRunning, "iter=\(iteration)")

            let off = engine.turnOff(now: true)
            XCTAssertTrue(off.ok, "iter=\(iteration): \(off.output)")
            for (id, wasEnabled) in initiallyEnabled {
                XCTAssertEqual(fixture.job(id)?["enabled"] as? Bool, wasEnabled, "restored iter=\(iteration) \(id)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path), "iter=\(iteration)")
            XCTAssertNil(JobStore.loadQueue(fixture.env), "iter=\(iteration)")
            if colimaInitiallyRunning {
                XCTAssertTrue(fixture.waitUntil { FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path) },
                              "iter=\(iteration)")
            }
        }
    }

    func testUnicodeAndSpaceHomeEnvironment() throws {
        let names = ["主目录 home ñ 测试", "hermes 状态 space", "目录-Δ-2026"]
        for name in names {
            let fixture = try makeFixture(colima: true, colimaRunning: true, homeName: name)
            try fixture.writeJobs([jobFixture("a", "Alpha"), jobFixture("b", "Beta")])
            save(fixture) { s in
                s.language = "zh"
                s.staggeredRestore = false
                s.staggerSeconds = 30
            }
            let engine = fixture.engine
            let loaded = SettingsStore.load(fixture.env)
            XCTAssertEqual(loaded.language, "zh")
            XCTAssertTrue(engine.turnOn().ok)
            XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.count, 2)
            XCTAssertTrue(engine.status().state?.on == true)
            XCTAssertTrue(engine.turnOff(now: true).ok)
            XCTAssertNil(JobStore.loadState(fixture.env))
            XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        }
    }

    func testReadOnlyStateDirRollsBackAndFailsCleanly() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha"), jobFixture("b", "Beta")])
        let stateDir = fixture.env.stateDir
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stateDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stateDir.path) }

        var settings = ConsoleSettings()
        settings.staggeredRestore = false
        XCTAssertFalse(SettingsStore.save(fixture.env, settings), "save must fail on a read-only state dir")

        let on = fixture.engine.turnOn()
        XCTAssertFalse(on.ok)
        XCTAssertTrue(on.output.contains("could not open operation lock"), on.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "nothing may change on a read-only state dir")
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true)
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        XCTAssertFalse(fixture.selfLogText.contains("--guard"), "guard must not start")
    }

    func testSettingsHostileInputsAndNormalizationMatrix() throws {
        let fixture = try makeFixture(colima: false)
        // Invalid UTF-8 → defaults.
        try Data([0xff, 0xfe, 0x00, 0x7b]).write(to: fixture.env.settingsFile)
        XCTAssertEqual(SettingsStore.load(fixture.env), ConsoleSettings())
        // Wrong JSON types for every field → defaults, not a crash.
        let wrong = Data("""
        {"pauseCron":"no","unloadModels":1,"stopColima":null,"staggeredRestore":"x",
         "staggerSeconds":"60","reminderHours":2.5,"notifyRestoreFailure":0,
         "residentCPUSampling":"true","refreshInterval":"2","confirmBeforeKill":[],"language":42}
        """.utf8)
        try wrong.write(to: fixture.env.settingsFile)
        XCTAssertEqual(SettingsStore.load(fixture.env), ConsoleSettings())
        // Unknown fields are ignored, valid fields kept, invalid choices normalised.
        let mixed = Data("""
        {"pauseCron":false,"staggerSeconds":45,"reminderHours":4,"refreshInterval":1,
         "language":"en","futureField":{"nested":true},"unloadModels":true}
        """.utf8)
        try mixed.write(to: fixture.env.settingsFile)
        let loaded = SettingsStore.load(fixture.env)
        XCTAssertFalse(loaded.pauseCron)
        XCTAssertTrue(loaded.unloadModels)
        XCTAssertEqual(loaded.staggerSeconds, 60)
        XCTAssertEqual(loaded.reminderHours, 4)
        XCTAssertEqual(loaded.refreshInterval, 1)
        XCTAssertEqual(loaded.language, "en")

        // Round-trip every supported choice combination subset.
        for stagger in ConsoleSettings.staggerChoices {
            for reminder in ConsoleSettings.reminderChoices {
                for refresh in ConsoleSettings.refreshChoices {
                    for lang in ConsoleSettings.languageChoices {
                        var s = ConsoleSettings()
                        s.pauseCron = (stagger == 60)
                        s.staggerSeconds = stagger
                        s.reminderHours = reminder
                        s.refreshInterval = refresh
                        s.language = lang
                        XCTAssertTrue(SettingsStore.save(fixture.env, s))
                        XCTAssertEqual(SettingsStore.load(fixture.env), s)
                    }
                }
            }
        }
        // Settings path is a directory → save fails, load falls back to defaults.
        try? FileManager.default.removeItem(at: fixture.env.settingsFile)
        try FileManager.default.createDirectory(at: fixture.env.settingsFile, withIntermediateDirectories: true)
        XCTAssertFalse(SettingsStore.save(fixture.env, ConsoleSettings()))
        XCTAssertEqual(SettingsStore.load(fixture.env), ConsoleSettings())
    }

    func testQueueAdoptionStressWithDuplicatesAndOrder() throws {
        let fixture = try makeFixture(colima: false)
        var jobs: [[String: Any]] = []
        for i in 0..<10 { jobs.append(jobFixture("j\(i)", "Job \(i)")) }
        try fixture.writeJobs(jobs)
        var pending: [QueueJob] = []
        for i in stride(from: 9, through: 0, by: -1) {
            pending.append(QueueJob(id: "j\(i)", name: "Job \(i)", order: i, due: 0, attempts: 0))
        }
        pending.append(QueueJob(id: "j0", name: "Job 0", order: 0, due: 0, attempts: 0))
        pending.append(QueueJob(id: "j4", name: "Job 4", order: 4, due: 0, attempts: 2))
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(started: now, lastTick: now, colimaPending: false, pending: pending))

        let engine = fixture.engine
        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        let state = JobStore.loadState(fixture.env)
        XCTAssertEqual(state?.pausedJobs.count, 10, "duplicates must collapse to unique ids")
        XCTAssertEqual(Set(state?.pausedJobs.map(\.id) ?? []), Set((0..<10).map { "j\($0)" }))
        XCTAssertNil(JobStore.loadQueue(fixture.env), "adopted queue must be cleared after state is durable")
        for i in 0..<10 {
            XCTAssertEqual(fixture.job("j\(i)")?["enabled"] as? Bool, true, "adopted jobs stay enabled")
        }
        XCTAssertTrue(engine.turnOff(now: true).ok)
        XCTAssertNil(JobStore.loadState(fixture.env))
        for i in 0..<10 { XCTAssertEqual(fixture.job("j\(i)")?["enabled"] as? Bool, true) }
    }

    func testRearmSpawnsWorkerForPendingQueue() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 120, lastTick: now - 100, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now + 30, attempts: 0)]
        ))
        let engine = fixture.engine
        XCTAssertTrue(engine.rearmRestoreWorkerIfNeeded())
        XCTAssertTrue(fixture.waitUntil { fixture.selfLogText.contains("--restore-worker") })
        XCTAssertEqual(fixture.selfLogText.split(separator: "\n").filter { $0 == "--restore-worker" }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.env.queueFile.path), "rearm must not touch the queue")
    }

    func testRearmSkipsWhenWorkerIsAlive() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now - 120, lastTick: now - 100, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now + 30, attempts: 0)]
        ))
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: "/bin/sh")
        worker.arguments = ["-c", "while :; do sleep 1; done", "--restore-worker"]
        try worker.run()
        defer {
            worker.terminate()
            worker.waitUntilExit()
        }
        try FileManager.default.createDirectory(at: fixture.env.stateDir, withIntermediateDirectories: true)
        try "\(worker.processIdentifier)\n".write(to: fixture.env.workerLockFile, atomically: true, encoding: .utf8)
        let engine = GameEngine(env: fixture.env, selfExecutable: "/bin/sh")
        XCTAssertTrue(fixture.waitUntil { engine.workerRunning() }, "fixture worker must look alive")
        XCTAssertFalse(engine.rearmRestoreWorkerIfNeeded(), "a live worker must never be duplicated")
        XCTAssertFalse(fixture.selfLogText.contains("--restore-worker"))
    }

    func testRearmSkipsWhenGameModeStateExistsOrQueueEmpty() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        let queue = RestoreQueue(
            version: 2, started: now - 120, lastTick: now - 100, colimaPending: false,
            pending: [QueueJob(id: "a", name: "Alpha", order: 0, due: now + 30, attempts: 0)]
        )
        fixture.writeQueue(queue)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(on: true, since: "2026-12-19T00:00:00+08:00")))
        XCTAssertFalse(fixture.engine.rearmRestoreWorkerIfNeeded(), "game mode on must not arm a restore worker")
        JobStore.deleteFile(fixture.env.stateFile)
        fixture.writeQueue(RestoreQueue(
            version: 2, started: now, lastTick: now, colimaPending: false, pending: []
        ))
        XCTAssertFalse(fixture.engine.rearmRestoreWorkerIfNeeded(), "empty queue needs no worker")
        XCTAssertFalse(fixture.selfLogText.contains("--restore-worker"))
    }

    func testConcurrentTurnOnIsSerialized() throws {
        let fixture = try makeFixture(colima: false)
        try fixture.writeJobs([jobFixture("a", "Alpha"), jobFixture("b", "Beta")])
        save(fixture) { $0.staggeredRestore = false }
        let results = LockedArray<Bool>(repeating: false, count: 2)
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            let engine = fixture.engine
            results.set(i, engine.turnOn().ok)
        }
        XCTAssertEqual(results.values, [true, true])
        let pauses = fixture.calls.split(separator: "\n").filter { $0 == "cron pause a" }
        let pausesB = fixture.calls.split(separator: "\n").filter { $0 == "cron pause b" }
        XCTAssertEqual(pauses.count, 1, "job a paused exactly once: \(fixture.calls)")
        XCTAssertEqual(pausesB.count, 1, "job b paused exactly once: \(fixture.calls)")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.count, 2)
        XCTAssertTrue(fixture.engine.turnOff(now: true).ok)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertEqual(fixture.job("b")?["enabled"] as? Bool, true)
    }
}

/// Deterministic 64-bit LCG for repeatable randomized scenarios.
private struct LCG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
}
