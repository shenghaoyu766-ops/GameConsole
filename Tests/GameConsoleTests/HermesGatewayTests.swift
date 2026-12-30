import XCTest
import Foundation
import Darwin
@testable import GameConsoleCore

/// Hermes gateway LaunchAgent handling: keep the gateway offline for the whole game session
/// instead of letting launchd KeepAlive revive it and push "Gateway online" seconds later.
final class HermesGatewayTests: GameConsoleTestCase {

    private struct Stubs {
        let plist: URL
        let launchctl: URL
        let loaded: URL
        let log: URL
        let failBootstrap: URL
        let failBootout: URL
    }

    private func writeEmptyCatalog(_ fixture: TestFixture) throws {
        try FileManager.default.createDirectory(at: fixture.env.stateDir, withIntermediateDirectories: true)
        let json = #"{"version":1,"replace_builtin":true,"providers":[]}"#
        try Data(json.utf8).write(to: fixture.env.agentCatalogFile)
    }

    private func saveSettings(_ fixture: TestFixture, quitAgents: Bool,
                              staggered: Bool = false) {
        var s = ConsoleSettings()
        s.pauseCron = false
        s.unloadModels = false
        s.stopColima = false
        s.quitAgentApps = quitAgents
        s.staggeredRestore = staggered
        s.staggerSeconds = 1
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
    }

    private func makeStubs(_ fixture: TestFixture, loaded: Bool = true) throws -> Stubs {
        let root = fixture.root
        let plist = root.appendingPathComponent("ai.hermes.gateway.plist")
        let launchctl = root.appendingPathComponent("fake-launchctl")
        let loadedFile = root.appendingPathComponent("gateway.loaded")
        let log = root.appendingPathComponent("launchctl.log")
        let failBootstrap = root.appendingPathComponent("fail-bootstrap")
        let failBootout = root.appendingPathComponent("fail-bootout")
        let plistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Label</key><string>com.gameconsole.test.gateway</string></dict></plist>
        """
        try plistXML.write(to: plist, atomically: true, encoding: .utf8)
        let script = #"""
        #!/bin/sh
        STATE="__STATE__"
        LOG="__LOG__"
        echo "$@" >> "$LOG"
        case "${1:-}" in
          print)
            if [ -f "$STATE" ]; then echo "loaded"; exit 0; fi
            echo "Could not find service" >&2
            exit 113
            ;;
          bootout)
            if [ -f "__FAIL_BOOTOUT__" ]; then echo "bootout denied" >&2; exit 5; fi
            rm -f "$STATE"
            exit 0
            ;;
          bootstrap)
            if [ -f "__FAIL_BOOTSTRAP__" ]; then echo "bootstrap denied" >&2; exit 5; fi
            touch "$STATE"
            exit 0
            ;;
        esac
        exit 2
        """#
        .replacingOccurrences(of: "__STATE__", with: loadedFile.path)
        .replacingOccurrences(of: "__LOG__", with: log.path)
        .replacingOccurrences(of: "__FAIL_BOOTSTRAP__", with: failBootstrap.path)
        .replacingOccurrences(of: "__FAIL_BOOTOUT__", with: failBootout.path)
        try script.write(to: launchctl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launchctl.path)
        if loaded { try Data().write(to: loadedFile) }
        setTestEnv("GAMECONSOLE_GATEWAY_PLIST", plist.path)
        setTestEnv("GAMECONSOLE_GATEWAY_LABEL", "com.gameconsole.test.gateway")
        setTestEnv("GAMECONSOLE_LAUNCHCTL_BIN", launchctl.path)
        setTestEnv("GAMECONSOLE_GATEWAY_TIMEOUT", "1")
        return Stubs(plist: plist, launchctl: launchctl, loaded: loadedFile, log: log,
                     failBootstrap: failBootstrap, failBootout: failBootout)
    }

    private func clearStubEnv() {
        for key in ["GAMECONSOLE_GATEWAY_PLIST", "GAMECONSOLE_GATEWAY_LABEL",
                    "GAMECONSOLE_LAUNCHCTL_BIN", "GAMECONSOLE_STAGGER_SECONDS",
                    "GAMECONSOLE_GATEWAY_TIMEOUT"] {
            setTestEnv(key, nil)
        }
    }

    private func launchctlLog(_ stubs: Stubs) -> String {
        (try? String(contentsOf: stubs.log, encoding: .utf8)) ?? ""
    }

    // MARK: Tests

    func testStateAndQueueGatewayFlagsRoundTripAndLegacyDefaults() throws {
        let state = GameState(on: true, since: "2026-12-21T17:00:00+08:00",
                              pausedJobs: [], colimaStopped: false, gatewaySuspended: true)
        let stateData = try XCTUnwrap(JobStore.encodeState(state))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: stateData) as? [String: Any])
        XCTAssertEqual(obj["hermes_gateway_suspended"] as? Bool, true)
        let decoded = try XCTUnwrap(JobStore.decodeState(stateData))
        XCTAssertTrue(decoded.gatewaySuspended)

        let legacyState = #"{"version":2,"on":true,"since":"x","paused_jobs":[],"colima_stopped":false}"#
        let legacyDecoded = try XCTUnwrap(JobStore.decodeState(Data(legacyState.utf8)))
        XCTAssertFalse(legacyDecoded.gatewaySuspended, "old state files default to not suspended")

        let now = Date().timeIntervalSince1970
        let queue = RestoreQueue(version: 2, started: now, lastTick: now,
                                 colimaPending: false, pending: [], gatewayPending: true)
        let queueData = try XCTUnwrap(JobStore.encodeQueue(queue))
        let qobj = try XCTUnwrap(JSONSerialization.jsonObject(with: queueData) as? [String: Any])
        XCTAssertEqual(qobj["hermes_gateway_pending"] as? Bool, true)
        XCTAssertTrue(try XCTUnwrap(JobStore.decodeQueue(queueData)).gatewayPending)

        let legacyQueue = #"{"version":2,"started":1,"last_tick":1,"colima_pending":false,"pending":[]}"#
        let legacyQ = try XCTUnwrap(JobStore.decodeQueue(Data(legacyQueue.utf8)))
        XCTAssertFalse(legacyQ.gatewayPending, "old queue files default to no gateway restore")
    }

    func testDryRunPlansGatewaySuspendWithoutTouchingLaunchd() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)

        let dry = fixture.engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.ok, dry.output)
        XCTAssertTrue(dry.output.contains("plan  suspend Hermes gateway (launchd)"), dry.output)
        XCTAssertTrue(dry.output.contains("(dry run: nothing changed)"), dry.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertFalse(launchctlLog(stubs).contains("bootout"), "dry run must not call bootout")
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    func testOnSuspendsGatewayAndOffBootstrapsItAgain() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("suspend Hermes gateway (launchd)"), on.output)
        XCTAssertTrue(on.output.contains("quit local agents: done") || on.output.contains("no running local agent"), on.output)
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertTrue(state.on)
        XCTAssertTrue(state.gatewaySuspended)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubs.loaded.path),
                       "launchctl bootout must unload the LaunchAgent (so KeepAlive cannot revive it)")
        let afterOn = launchctlLog(stubs)
        XCTAssertTrue(afterOn.contains("bootout gui/\(getuid())/com.gameconsole.test.gateway"), afterOn)
        XCTAssertFalse(afterOn.contains("bootstrap"), "game mode on must never bootstrap the gateway")

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(off.output.contains("resume Hermes gateway (launchd)"), off.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        let afterOff = launchctlLog(stubs)
        XCTAssertTrue(afterOff.contains("bootstrap gui/\(getuid()) \(stubs.plist.path)"), afterOff)
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testFailedBootoutStillLoadedRollsBackPersistedGatewayFlag() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)
        try Data().write(to: stubs.failBootout)

        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("could not suspend Hermes gateway"), result.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertFalse(state.gatewaySuspended, "loaded gateway must not be recorded as suspended")
    }

    func testQuitAgentsDisabledLeavesGatewayRunning() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: false)
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(try XCTUnwrap(JobStore.loadState(fixture.env)).gatewaySuspended)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertFalse(launchctlLog(stubs).contains("bootout"))
        XCTAssertTrue(engine.turnOff(now: true).ok)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
    }

    func testBootstrapFailureQueuesGatewayAndFlushRestoresIt() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true, staggered: true)
        setTestEnv("GAMECONSOLE_STAGGER_SECONDS", "1")
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubs.loaded.path))

        try Data().write(to: stubs.failBootstrap)
        let off = engine.turnOff(now: false)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(off.output.contains("could not resume Hermes gateway"), off.output)
        let queue = try XCTUnwrap(JobStore.loadQueue(fixture.env))
        XCTAssertTrue(queue.gatewayPending)
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertNil(JobStore.loadState(fixture.env), "state is cleared once the retry queue is durable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubs.loaded.path))

        try FileManager.default.removeItem(at: stubs.failBootstrap)
        let flush = engine.resumeQueueNow()
        XCTAssertTrue(flush.ok, flush.output)
        XCTAssertTrue(flush.output.contains("resume Hermes gateway (launchd)"), flush.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    func testWorkerRestoresPendingGatewayAndClearsQueue() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: false)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now,
                                        colimaPending: false, pending: [], gatewayPending: true))
        let rc = runWorkerInBackground(fixture.engine, timeout: 10)
        XCTAssertEqual(rc, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
        XCTAssertTrue(fixture.queueLogText.contains("resume Hermes gateway (launchd) ok"), fixture.queueLogText)
    }

    func testAdoptedQueueKeepsGatewayOffUntilNextOff() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: false)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now,
                                        colimaPending: false, pending: [], gatewayPending: true))
        let engine = fixture.engine

        let dry = engine.turnOn(dryRun: true)
        XCTAssertTrue(dry.output.contains("plan  keep Hermes gateway restore pending"), dry.output)

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(try XCTUnwrap(JobStore.loadState(fixture.env)).gatewaySuspended)
        XCTAssertNil(JobStore.loadQueue(fixture.env))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertFalse(launchctlLog(stubs).contains("bootstrap"), launchctlLog(stubs))

        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    func testSuspendFailureStillLoadedIsNotRecordedAndOffClearsCleanly() throws {
        let fixture = try makeFixture(colima: false)
        defer { clearStubEnv() }
        let stubs = try makeStubs(fixture, loaded: true)
        try Data().write(to: stubs.failBootout)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)
        let engine = fixture.engine

        let on = engine.turnOn()
        XCTAssertTrue(on.ok, on.output)
        XCTAssertTrue(on.output.contains("could not suspend Hermes gateway"), on.output)
        XCTAssertFalse(try XCTUnwrap(JobStore.loadState(fixture.env)).gatewaySuspended)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path),
                      "failed bootout leaves the service loaded")
        let off = engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertFalse(off.output.contains("resume Hermes gateway"), off.output)
        XCTAssertNil(JobStore.loadState(fixture.env))
        XCTAssertNil(JobStore.loadQueue(fixture.env))
    }

    // MARK: P1 regressions: gateway state must be durable before/after launchd changes

    func testGatewayPreWriteFailureSkipsBootoutAndReturnsFailure() throws {
        let fixture = try makeFixture(colima: false)
        defer {
            JobStore.testFailSaveState = nil
            clearStubEnv()
        }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        saveSettings(fixture, quitAgents: true)
        JobStore.testFailSaveState = { $0.gatewaySuspended }

        let result = fixture.engine.turnOn()
        XCTAssertFalse(result.ok, "a gateway suspension that cannot be recorded is a partial failure")
        XCTAssertTrue(result.output.contains("could not record Hermes gateway suspension"), result.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path), "gateway must stay loaded")
        XCTAssertFalse(launchctlLog(stubs).contains("bootout"), "no bootout without a durable restore record")
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertFalse(state.gatewaySuspended, "state must not claim the gateway was suspended")

        JobStore.testFailSaveState = nil
        let off = fixture.engine.turnOff(now: true)
        XCTAssertTrue(off.ok, off.output)
        XCTAssertFalse(off.output.contains("resume Hermes gateway"), off.output)
        XCTAssertNil(JobStore.loadState(fixture.env))
    }

    func testFailedBootoutRollbackWriteFailureKeepsGatewayFlagged() throws {
        let fixture = try makeFixture(colima: false)
        defer {
            JobStore.testFailSaveState = nil
            clearStubEnv()
        }
        let stubs = try makeStubs(fixture, loaded: true)
        try writeEmptyCatalog(fixture)
        var s = ConsoleSettings()
        s.pauseCron = true
        s.unloadModels = false
        s.stopColima = false
        s.quitAgentApps = true
        s.staggeredRestore = false
        s.staggerSeconds = 1
        XCTAssertTrue(SettingsStore.save(fixture.env, s))
        try fixture.writeJobs([jobFixture("a", "Alpha")])
        try Data().write(to: stubs.failBootout)
        var matches = 0
        JobStore.testFailSaveState = { state in
            // Let the paused-jobs write through; fail the rollback write and its retries.
            guard !state.gatewaySuspended, !state.pausedJobs.isEmpty, state.freeAfter == nil else { return false }
            matches += 1
            return matches >= 2
        }

        let result = fixture.engine.turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("could not roll back state after failed gateway suspend"), result.output)
        let state = try XCTUnwrap(JobStore.loadState(fixture.env))
        XCTAssertTrue(state.gatewaySuspended,
                      "conservative: keep the gateway flagged suspended when the rollback write fails")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubs.loaded.path))
        XCTAssertGreaterThanOrEqual(matches, 3, "the rollback write must be retried")
    }
}
