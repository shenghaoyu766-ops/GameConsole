import XCTest
import Foundation
@testable import GameConsoleCore

final class SettingsTests: GameConsoleTestCase {

    private func save(_ fixture: TestFixture, _ mutate: (inout ConsoleSettings) -> Void) {
        var s = ConsoleSettings()
        s.unloadModels = false
        mutate(&s)
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
    }

    func testDefaultsAndRoundTrip() throws {
        let fixture = try makeFixture(colima: false)
        let defaults = SettingsStore.load(fixture.env)
        XCTAssertTrue(defaults.pauseCron)
        XCTAssertTrue(defaults.unloadModels)
        XCTAssertTrue(defaults.stopColima)
        XCTAssertFalse(defaults.quitAgentApps)
        XCTAssertTrue(defaults.staggeredRestore)
        XCTAssertEqual(defaults.staggerSeconds, 60)
        XCTAssertEqual(defaults.reminderHours, 0)
        XCTAssertTrue(defaults.notifyRestoreFailure)
        XCTAssertFalse(defaults.residentCPUSampling)
        XCTAssertEqual(defaults.refreshInterval, 2)
        XCTAssertFalse(defaults.confirmBeforeKill)
        XCTAssertEqual(defaults.language, "system")

        save(fixture) { s in
            s.pauseCron = false
            s.unloadModels = false
            s.stopColima = false
            s.quitAgentApps = true
            s.staggeredRestore = false
            s.staggerSeconds = 30
            s.reminderHours = 4
            s.notifyRestoreFailure = false
            s.residentCPUSampling = true
            s.refreshInterval = 5
            s.confirmBeforeKill = true
            s.language = "en"
        }
        let loaded = SettingsStore.load(fixture.env)
        XCTAssertFalse(loaded.pauseCron)
        XCTAssertFalse(loaded.unloadModels)
        XCTAssertFalse(loaded.stopColima)
        XCTAssertTrue(loaded.quitAgentApps)
        XCTAssertFalse(loaded.staggeredRestore)
        XCTAssertEqual(loaded.staggerSeconds, 30)
        XCTAssertEqual(loaded.reminderHours, 4)
        XCTAssertFalse(loaded.notifyRestoreFailure)
        XCTAssertTrue(loaded.residentCPUSampling)
        XCTAssertEqual(loaded.refreshInterval, 5)
        XCTAssertTrue(loaded.confirmBeforeKill)
        XCTAssertEqual(loaded.language, "en")
    }

    func testDecodeMissingAndInvalidFieldsAreSafe() throws {
        let fixture = try makeFixture(colima: false)

        // Missing fields keep their defaults (forward/backward compatible).
        let partial = Data("{\"pauseCron\":false,\"staggerSeconds\":30}".utf8)
        let decoded = try JSONDecoder().decode(ConsoleSettings.self, from: partial)
        XCTAssertFalse(decoded.pauseCron)
        XCTAssertEqual(decoded.staggerSeconds, 30)
        XCTAssertTrue(decoded.unloadModels)
        XCTAssertFalse(decoded.quitAgentApps)
        XCTAssertEqual(decoded.refreshInterval, 2)

        // Unknown values normalise to defaults instead of breaking the UI/engine.
        let invalid = Data("{\"pauseCron\":false,\"staggerSeconds\":999,\"reminderHours\":-1,\"refreshInterval\":0,\"language\":\"fr\"}".utf8)
        let normalised = try JSONDecoder().decode(ConsoleSettings.self, from: invalid).normalized()
        XCTAssertFalse(normalised.pauseCron)
        XCTAssertEqual(normalised.staggerSeconds, 60)
        XCTAssertEqual(normalised.reminderHours, 0)
        XCTAssertEqual(normalised.refreshInterval, 2)
        XCTAssertEqual(normalised.language, "system")

        // Corrupt settings file falls back to defaults.
        try Data("not json".utf8).write(to: fixture.env.settingsFile)
        XCTAssertEqual(SettingsStore.load(fixture.env), ConsoleSettings())
    }

    func testTurnOnRespectsScopeSettings() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        save(fixture) { s in
            s.pauseCron = false
            s.stopColima = false
        }
        let on = fixture.engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("Hermes cron disabled in settings"), on.output)
        XCTAssertTrue(on.output.contains("colima stop disabled in settings"), on.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "cron must stay untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path))
        XCTAssertFalse(fixture.colimaLogText.contains("stop"), "colima must stay untouched")
        XCTAssertEqual(JobStore.loadState(fixture.env)?.pausedJobs.count, 0)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertFalse(fixture.selfLogText.contains("--guard"), "no guard when cron is disabled")

        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
        XCTAssertFalse(fixture.colimaLogText.contains("start"))
    }

    func testDryRunReportsDisabledScopeAndMutatesNothing() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: true)
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        save(fixture) { s in
            s.pauseCron = false
            s.unloadModels = false
            s.stopColima = false
        }
        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertTrue(dry.output.contains("Hermes cron disabled in settings"), dry.output)
        XCTAssertTrue(dry.output.contains("skip model unload (disabled in settings)"), dry.output)
        XCTAssertTrue(dry.output.contains("skip colima stop (disabled in settings)"), dry.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.colimaRunningFile.path))
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertFalse(fixture.colimaLogText.contains("stop"))
    }

    func testStaggerSecondsSettingAndImmediateRestore() throws {
        let fixture = try makeFixture(colima: false)
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil)
        defer { setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil) }
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        let engine = fixture.engine
        XCTAssertTrue(engine.turnOn().ok)

        save(fixture) { $0.staggerSeconds = 30 }
        XCTAssertEqual(engine.staggerBase(), 30, "settings value used when env is absent")

        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "7")
        XCTAssertEqual(engine.staggerBase(), 7, "env override still wins")
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", nil)

        save(fixture) { s in
            s.staggeredRestore = false
            s.staggerSeconds = 30
        }
        let off = engine.turnOff(now: false)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertEqual(fixture.job("a")?["enabled"] as? Bool, true, "immediate restore when staggering is off")
        XCTAssertNil(JobStore.loadQueue(fixture.env), "no restore queue should be created")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.env.stateFile.path))
    }
}
