import XCTest
import Foundation
import Darwin
@testable import GameConsoleCore

final class HelperTests: GameConsoleTestCase {

    func testWritePIDRetriesPartialWrites() {
        let expected = Array("12345\n".utf8)
        var output: [UInt8] = []
        XCTAssertTrue(FileLock.writeAll(expected) { pointer, remaining in
            let count = min(2, remaining)
            output.append(contentsOf: UnsafeRawBufferPointer(start: pointer, count: count))
            return count
        })
        XCTAssertEqual(output, expected)
    }

    // MARK: P2: writePID/readPID must not leave a truncated or garbage pid record

    func testWritePIDHandlesEINTRThenSucceeds() throws {
        let fixture = try makeFixture(colima: false)
        let lock = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        var attempts = 0
        FileLock.testWrite = { fd, pointer, count in
            attempts += 1
            if attempts == 1 {
                errno = EINTR
                return -1
            }
            return write(fd, pointer, count)
        }
        defer { FileLock.testWrite = nil }
        XCTAssertTrue(lock.writePID("4321"))
        XCTAssertEqual(attempts, 2, "EINTR must be retried, not treated as failure")
        XCTAssertEqual(try String(contentsOf: fixture.env.workerLockFile, encoding: .utf8), "4321\n")
        lock.release()
    }

    func testWritePIDFailsAndReleasesLockOnZeroWriteShortWriteAndTruncateFailure() throws {
        let fixture = try makeFixture(colima: false)
        defer {
            FileLock.testWrite = nil
            FileLock.testTruncate = nil
        }

        // Zero write: reported as failure, lock released.
        let zeroLock = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(zeroLock.lockNonBlocking())
        FileLock.testWrite = { _, _, _ in 0 }
        XCTAssertFalse(zeroLock.writePID("77"))
        XCTAssertEqual(FileLock.probeState(path: fixture.env.workerLockFile), .free,
                       "lock must be released when the pid cannot be written")
        FileLock.testWrite = nil

        // Short write followed by ENOSPC: still a failure, lock released.
        let shortLock = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(shortLock.lockNonBlocking())
        var calls = 0
        FileLock.testWrite = { _, _, _ in
            calls += 1
            if calls == 1 { return 2 }
            errno = ENOSPC
            return -1
        }
        XCTAssertFalse(shortLock.writePID("12345"))
        XCTAssertEqual(calls, 2, "a partial write must be completed before reporting failure")
        XCTAssertEqual(FileLock.probeState(path: fixture.env.workerLockFile), .free)
        FileLock.testWrite = nil

        // Truncation failure: reported as failure and lock released.
        let truncLock = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(truncLock.lockNonBlocking())
        FileLock.testTruncate = { _ in -1 }
        XCTAssertFalse(truncLock.writePID("99"))
        XCTAssertEqual(FileLock.probeState(path: fixture.env.workerLockFile), .free)
        FileLock.testTruncate = nil

        // A fresh lock can still be taken after those failures.
        let fresh = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(fresh.lockExclusive(timeout: 0.2))
        fresh.release()
    }

    func testReadPIDRequiresACompleteValidRecord() throws {
        let fixture = try makeFixture(colima: false)
        let engine = fixture.engine
        let url = fixture.env.workerLockFile
        try "12345\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(engine.readPID(url), 12345)
        try "12345".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(engine.readPID(url), 12345)
        for bad in ["", " 12345\n", "12345 \n", "12345\n678", "12x", "0\n", "1\n", "99999999999999\n", "-5\n"] {
            try bad.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertNil(engine.readPID(url), "must reject malformed pid record: \(bad.debugDescription)")
        }
    }

    // MARK: Sampler pure helpers

    func testPerProcessCPUPercentMath() {
        XCTAssertEqual(Sampler.computeCPUPercent(prevNs: 0, currNs: 1_000_000_000, deltaWallSeconds: 2), 50, accuracy: 0.0001)
        XCTAssertEqual(Sampler.computeCPUPercent(prevNs: 2_000_000_000, currNs: 3_000_000_000, deltaWallSeconds: 1), 100, accuracy: 0.0001)
        XCTAssertEqual(Sampler.computeCPUPercent(prevNs: 0, currNs: 2_000_000_000, deltaWallSeconds: 1), 200, accuracy: 0.0001)
        XCTAssertEqual(Sampler.computeCPUPercent(prevNs: 5, currNs: 10, deltaWallSeconds: 0), 0)
        XCTAssertEqual(Sampler.computeCPUPercent(prevNs: 10, currNs: 5, deltaWallSeconds: 1), 0)
    }

    func testGPUStatsParsing() {
        let stats = Sampler.parseGPUStats([
            "Device Utilization %": 42,
            "In use system memory": 1024,
            "Alloc system memory": 99999,
        ])
        XCTAssertEqual(stats.pct, 42)
        XCTAssertEqual(stats.memBytes, 1024)

        let ns = Sampler.parseGPUStats([
            "Device Utilization %": NSNumber(value: 77),
            "In use system memory": NSNumber(value: 8_850_145_280),
        ])
        XCTAssertEqual(ns.pct, 77)
        XCTAssertEqual(ns.memBytes, 8_850_145_280)

        let empty = Sampler.parseGPUStats([:])
        XCTAssertNil(empty.pct)
        XCTAssertNil(empty.memBytes)

        let capped = Sampler.parseGPUStats(["Device Utilization %": 150])
        XCTAssertEqual(capped.pct, 100)

        // Older Intel/AMD accelerators expose GPU Activity instead of Device Utilization.
        let legacy = Sampler.parseGPUStats(["GPU Activity(%)": 23, "In use system memory": 512])
        XCTAssertEqual(legacy.pct, 23)
        XCTAssertEqual(legacy.memBytes, 512)
    }

    func testResidentCPUPrimeMakesFirstSampleImmediate() {
        let sampler = Sampler()
        sampler.sampleCPUOnly()
        Thread.sleep(forTimeInterval: 1.05)
        let metrics = sampler.sampleSystem()
        XCTAssertNotNil(metrics.cpuPct, "a primed baseline must yield a reading on the first panel sample")
        if let cpu = metrics.cpuPct { XCTAssertTrue((0...100).contains(cpu)) }
    }

    func testHermesEnvPathsAndChildEnvironment() {
        let env = HermesEnv(
            hermesHome: URL(fileURLWithPath: "/tmp/gc-home"),
            hermesBin: "/tmp/gc-home/bin/hermes",
            colimaBin: nil
        )
        XCTAssertEqual(env.jobsFile.path, "/tmp/gc-home/cron/jobs.json")
        XCTAssertEqual(env.stateFile.path, "/tmp/gc-home/state/game-mode.json")
        let child = env.childEnvironment()
        XCTAssertEqual(child["HERMES_HOME"], "/tmp/gc-home")
        XCTAssertEqual(child["HERMES_BIN"], "/tmp/gc-home/bin/hermes")
        let path = child["PATH"] ?? ""
        XCTAssertTrue(path.contains("/opt/homebrew/bin"), path)
        XCTAssertTrue(path.contains("/usr/local/bin"), path)
        XCTAssertTrue(path.contains("/.local/bin"), path)
    }

    func testExecutableResolutionExpandsTildeAndRequiresExecutable() throws {
        let fm = FileManager.default
        let fixture = try makeFixture(colima: false)
        let name = ".gc-resolve-\(UUID().uuidString.prefix(8).lowercased())"
        let file = fm.homeDirectoryForCurrentUser.appendingPathComponent(name)
        try "#!/bin/sh\necho tilde-ok\nexit 0\n".write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        defer { try? fm.removeItem(at: file) }

        XCTAssertEqual(HermesEnv.resolveCommand("~/" + name, pathEnv: "/usr/bin:/bin"), file.path)
        XCTAssertTrue(AgentCatalog.executableExists("~/" + name, env: fixture.env))
        let run = ProcessRunner.runAndWait("~/" + name, args: [], env: fixture.env)
        XCTAssertEqual(run.status, 0, run.output)
        XCTAssertTrue(run.output.contains("tilde-ok"), run.output)
        XCTAssertNil(HermesEnv.resolveCommand("~/" + name + "-missing", pathEnv: "/usr/bin:/bin"))

        // Paths must be executable files: directories and non-executable files do not resolve.
        XCTAssertNil(HermesEnv.resolveCommand("~", pathEnv: "/usr/bin:/bin"))
        XCTAssertNil(HermesEnv.resolveCommand("/nonexistent/gc-missing", pathEnv: "/usr/bin:/bin"))
        XCTAssertFalse(AgentCatalog.executableExists("/nonexistent/gc-missing", env: fixture.env))
        let plain = fixture.root.appendingPathComponent("not-executable")
        try "#!/bin/sh\nexit 0\n".write(to: plain, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plain.path)
        XCTAssertNil(HermesEnv.resolveCommand(plain.path, pathEnv: "/usr/bin:/bin"))
        XCTAssertFalse(AgentCatalog.executableExists(plain.path, env: fixture.env))
        let notExec = ProcessRunner.runAndWait(plain.path, args: [], env: fixture.env)
        XCTAssertEqual(notExec.status, 127, notExec.output)
        XCTAssertTrue(notExec.output.contains("not found or not executable"), notExec.output)
    }

    func testBareCommandNeverResolvesFromWorkingDirectory() throws {
        let fm = FileManager.default
        let fixture = try makeFixture(colima: false)
        let dir = fixture.root.appendingPathComponent("cwd stub")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stubName = "gcresolve-\(UUID().uuidString.prefix(8).lowercased())"
        let stub = dir.appendingPathComponent(stubName)
        try "#!/bin/sh\necho stub-ran\nexit 0\n".write(to: stub, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let oldCwd = fm.currentDirectoryPath
        XCTAssertTrue(fm.changeCurrentDirectoryPath(dir.path))
        defer { _ = fm.changeCurrentDirectoryPath(oldCwd) }

        // A bare command is searched in PATH only — ./<name> in the working directory never wins.
        XCTAssertNil(HermesEnv.resolveCommand(stubName, pathEnv: "/usr/bin:/bin"))
        XCTAssertFalse(AgentCatalog.executableExists(stubName, env: fixture.env))
        let refused = ProcessRunner.runAndWait(stubName, args: [], env: fixture.env)
        XCTAssertEqual(refused.status, 127, refused.output)
        XCTAssertTrue(refused.output.contains("not found or not executable"), refused.output)
        XCTAssertFalse(refused.output.contains("stub-ran"), refused.output)
        XCTAssertEqual(ProcessRunner.spawnDetached(stubName, args: [], env: fixture.env), -1)
        let missing = "gcdmissing-\(UUID().uuidString.prefix(8).lowercased())"
        XCTAssertNil(HermesEnv.resolveCommand(missing, pathEnv: "/usr/bin:/bin"))
        XCTAssertEqual(ProcessRunner.runAndWait(missing, args: [], env: fixture.env).status, 127)

        // With the directory on PATH, detection and execution both find it.
        let oldPath = ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", dir.path, 1)
        defer {
            if let oldPath { setenv("PATH", oldPath, 1) } else { unsetenv("PATH") }
        }
        XCTAssertEqual(HermesEnv.resolveCommand(stubName, pathEnv: dir.path), stub.path)
        XCTAssertTrue(AgentCatalog.executableExists(stubName, env: fixture.env))
        let viaPath = ProcessRunner.runAndWait(stubName, args: [], env: fixture.env)
        XCTAssertEqual(viaPath.status, 0, viaPath.output)
        XCTAssertTrue(viaPath.output.contains("stub-ran"), viaPath.output)
    }

    func testByteFormatting() {
        XCTAssertEqual(Sampler.formatBytes(0), "0 B")
        XCTAssertEqual(Sampler.formatBytes(1023), "1023 B")
        XCTAssertEqual(Sampler.formatBytes(2048), "2.0 KB")
        XCTAssertEqual(Sampler.formatBytes(12_897_485), "12.3 MB")
        XCTAssertEqual(Sampler.formatBytes(1_288_490_189), "1.20 GB")
    }

    func testColimaProcessDetection() {
        XCTAssertTrue(Sampler.isColimaProcess(path: "/Users/x/.colima/_lima/colima/qemu-system-aarch64"))
        XCTAssertFalse(Sampler.isColimaProcess(path: "/opt/homebrew/bin/limactl"),
                       "a bare limactl path proves nothing about Colima")
        XCTAssertFalse(Sampler.isColimaProcess(path: "/Users/x/.lima/default/qemu-system-aarch64"))
        XCTAssertFalse(Sampler.isColimaProcess(path: "/opt/homebrew/Cellar/lima/bin/qemu-system-x86_64"))
        XCTAssertFalse(Sampler.isColimaProcess(path: "/usr/bin/sleep"))
        XCTAssertFalse(Sampler.isColimaProcess(path: ""))
    }

    // MARK: P2-B item 8: limactl must be classified from argv + Colima instance evidence

    func testColimaLimactlClassificationUsesInstanceEvidence() throws {
        let fixture = try makeFixture(colima: false)
        let fm = FileManager.default
        let home = fixture.home.appendingPathComponent("fakehome")
        try fm.createDirectory(at: home.appendingPathComponent(".colima/_lima/colima"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: home.appendingPathComponent(".colima/_lima/colima/lima.yaml"))
        try fm.createDirectory(at: home.appendingPathComponent(".lima/default"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: home.appendingPathComponent(".lima/default/lima.yaml"))
        let limactl = "/opt/homebrew/bin/limactl"

        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "limactl", path: limactl,
                                              args: ["limactl", "start", "--name=colima"], home: home),
                       .running, "colima instance with config/pidfile evidence is running")
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "limactl", path: limactl,
                                              args: ["limactl", "start", "--name", "colima"], home: home),
                       .running)
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "limactl", path: limactl,
                                              args: ["limactl", "start", "--name", "default"], home: home),
                       .stopped, "standalone Lima instance is not Colima")
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "limactl", path: limactl,
                                              args: ["limactl", "hostagent", "--pidfile",
                                                     home.appendingPathComponent(".lima/default/ha.pid").path],
                                              home: home),
                       .stopped)
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "sleep", path: "/bin/sleep",
                                              args: ["sleep", "30"], home: home), .stopped)
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "limactl", path: limactl,
                                              args: [], home: home), .unknown,
                       "bare limactl without argv evidence is unknown, not running")
        let emptyHome = fixture.home.appendingPathComponent("emptyhome")
        try fm.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "limactl", path: limactl,
                                              args: ["limactl", "start", "--name=colima"], home: emptyHome),
                       .unknown, "missing Colima instance evidence must show unknown")
        XCTAssertEqual(Sampler.colimaActivity(forProcessName: "qemu-system-aarch64",
                                              path: "/Users/x/.colima/_lima/colima/qemu-system-aarch64",
                                              args: [], home: home), .running,
                       "a process path inside ~/.colima is definitive")
    }

    func testSamplerUsesColimaProcessActivityFromFakeTable() {
        let fake = FakeProcessTable()
        let pid: Int32 = 6001
        fake.add(id: ProcessTable.ProcIdentity(pid: pid, path: "/opt/homebrew/bin/limactl",
                                               startSec: 300, startUsec: 1),
                 args: ["limactl", "start", "--name", "default"], cpuNs: 1, rssBytes: 1)
        FakeProcessTable.install(fake)
        defer { FakeProcessTable.restore() }
        XCTAssertEqual(Sampler().sampleSystem().colimaActivity, .stopped)
        fake.mutate(pid) { $0.args = [] }
        XCTAssertEqual(Sampler().sampleSystem().colimaActivity, .unknown)
    }

    func testSamplerIsInProcessAndSmoke() {
        let sampler = Sampler()
        let first = sampler.sampleSystem()
        XCTAssertNil(first.cpuPct, "first CPU sample has no delta yet")
        XCTAssertNotNil(first.freeMemPct)
        if let free = first.freeMemPct { XCTAssertTrue((0...100).contains(free)) }
        XCTAssertFalse(first.swapUsed.isEmpty)
        XCTAssertTrue(sampler.samplePanel(limit: 5).top.isEmpty, "first process sample has no delta yet")

        // Delta sampling needs a ≥1 s window for process CPU% (and stays <5 s to be fresh).
        Thread.sleep(forTimeInterval: 1.1)
        let second = sampler.samplePanel(limit: 5)
        XCTAssertNotNil(second.metrics.cpuPct)
        if let cpu = second.metrics.cpuPct { XCTAssertTrue((0...100).contains(cpu)) }
        if let gpu = second.metrics.gpuPct { XCTAssertTrue((0...100).contains(gpu)) }
        XCTAssertLessThanOrEqual(second.top.count, 5)
        for proc in second.top {
            XCTAssertGreaterThan(proc.cpuPct, 0)
            XCTAssertGreaterThan(proc.pid, 0)
            XCTAssertGreaterThan(proc.rssBytes, 0)
        }
    }

    func testSamplerListsSplashEngineButNotItsServer() throws {
        let fixture = try makeFixture(colima: false)
        let serverPath = try fixture.makeSleeper(named: "python3")
        let enginePath = try fixture.makeSleeper(named: "splash")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: serverPath)
        server.arguments = ["-u", "-P", "-m", "server.server", "/m", "--model", "m",
                            "--binary", enginePath, "--port", "8099", "--serve-record", "/tmp/r.json"]
        try server.run()
        let engine = Process()
        engine.executableURL = URL(fileURLWithPath: enginePath)
        engine.arguments = ["serve-native", "/m"]
        try engine.run()
        defer {
            for p in [server, engine] where p.isRunning { p.terminate(); p.waitUntilExit() }
            try? FileManager.default.removeItem(at: fixture.root)
        }
        let sPID = server.processIdentifier, ePID = engine.processIdentifier
        XCTAssertTrue(fixture.waitUntil(timeout: 2) {
            ProcessTable.isRunning(sPID) && ProcessTable.isRunning(ePID)
        })
        let system = Sampler().sampleSystem()
        let row = system.llama.first { $0.pid == ePID }
        XCTAssertEqual(row?.name, "Splash")
        XCTAssertFalse(system.llama.contains { $0.pid == sPID }, "the Python server wrapper holds no model weights")
        let panel = Sampler().samplePanel(limit: 0).metrics
        XCTAssertTrue(panel.llama.contains { $0.pid == ePID && $0.name == "Splash" })
        XCTAssertFalse(panel.llama.contains { $0.pid == sPID })
    }

    // MARK: CLI

    func testLlamaServerAndArgvParsing() {
        XCTAssertTrue(ProcessTable.isLlamaServer(path: "/Applications/Ollama.app/Contents/Resources/llama-server"))
        XCTAssertFalse(ProcessTable.isLlamaServer(path: "/Users/x/projects/llama-server/.venv/bin/python"))
        XCTAssertFalse(ProcessTable.isLlamaServer(path: "/tmp/llama-server-wrapper"))
        XCTAssertFalse(ProcessTable.isLlamaServer(path: ""))

        let appEngine = "/Applications/Splash.app/Contents/Resources/splash/engine/splash"
        let brewEngine = "/opt/homebrew/Cellar/splash/1.8.1/libexec/engine/splash"
        XCTAssertTrue(ProcessTable.isSplashEngine(path: appEngine, args: [appEngine, "serve-native", "/m"]))
        XCTAssertTrue(ProcessTable.isSplashEngine(path: brewEngine, args: [brewEngine, "serve-native", "/m"]))
        XCTAssertFalse(ProcessTable.isSplashEngine(path: appEngine, args: [appEngine, "serve", "--model", "m"]))
        XCTAssertFalse(ProcessTable.isSplashEngine(path: "/Applications/Splash.app/Contents/MacOS/Splash", args: ["x", "serve-native"]))
        XCTAssertFalse(ProcessTable.isSplashEngine(path: "/bin/sleep", args: ["/bin/sleep", "serve-native"]))
        XCTAssertFalse(ProcessTable.isSplashEngine(path: "", args: ["serve-native"]))
        // P2-B item 1: serve-native must be in the splash subcommand slot.
        XCTAssertFalse(ProcessTable.isSplashEngine(path: appEngine, args: [appEngine, "inspect", "serve-native"]))
        XCTAssertFalse(ProcessTable.isSplashEngine(path: appEngine, args: [appEngine, "serve", "serve-native"]))

        let serverArgs = [
            "/opt/homebrew/Cellar/splash/1.8.1/libexec/python/bin/python3",
            "-u", "-P", "-m", "server.server", "/models/x", "--model", "m",
            "--binary", brewEngine, "--port", "8099", "--serve-record", "/tmp/r.json",
        ]
        XCTAssertTrue(ProcessTable.isSplashServer(args: serverArgs))
        // P2-B item 1: -m must be in the interpreter option position and --binary must be Splash.
        XCTAssertTrue(ProcessTable.isSplashServer(args: [
            "python3", "-u", "-P", "-m", "server.server", "/models/x", "--model", "m",
            "--binary", "/Applications/Splash.app/Contents/Resources/splash",
            "--port", "8099", "--serve-record", "/tmp/r.json",
        ]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: [
            "python3", "tool.py", "-m", "server.server", "--binary", "other", "--serve-record", "r",
        ]), "a script-mode python's -m argument is not the interpreter module option")
        XCTAssertFalse(ProcessTable.isSplashServer(args: [
            "python3", "tool.py", "-m", "server.server", "--binary", brewEngine, "--serve-record", "r",
        ]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: [
            "python3", "-m", "server.server", "--binary", "other", "--serve-record", "r",
        ]), "--binary must point at a Splash engine/binary directory")
        XCTAssertFalse(ProcessTable.isSplashServer(args: [
            "python3", "-u", "-P", "-m", "server.server", "--binary", "/usr/bin/true",
            "--serve-record", "r",
        ]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: ["python3", "-m", "other.server", "--serve-record", "r", "--binary", "b"]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: ["python3", "server.server", "--serve-record", "r", "--binary", "b"]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: ["python3", "-m", "server.server", "--binary", "b"]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: ["python3", "-m", "server.server", "--serve-record", "r"]))
        XCTAssertFalse(ProcessTable.isSplashServer(args: []))

        var bytes: [UInt8] = []
        var argc = Int32(2)
        withUnsafeBytes(of: &argc) { bytes.append(contentsOf: $0) }
        bytes += Array("/x/GameConsole\0\0".utf8)
        bytes += Array("--restore-worker\0--flag\0".utf8)
        XCTAssertEqual(ProcessTable.parseProcArgs(bytes), ["--restore-worker", "--flag"])
        XCTAssertEqual(ProcessTable.parseProcArgs([]), [])
        XCTAssertEqual(ProcessTable.parseProcArgs([0, 0, 0, 0]), [])
    }

    func testIsCLIInvocation() {
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/usr/local/bin/game-mode", args: []))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "game-mode", args: ["status"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/Applications/GameConsole.app/Contents/MacOS/GameConsole", args: ["on"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["off"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["status"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["--help"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["-h"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["--version"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["-v"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["--guard"]))
        XCTAssertTrue(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["--restore-worker"]))
        XCTAssertFalse(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: []))
        XCTAssertFalse(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["bogus"]))
        XCTAssertFalse(CLI.isCLIInvocation(argv0: "/x/GameConsole", args: ["--bogus"]))
    }

    func testCLIRunExitCodes() {
        XCTAssertEqual(CLI.run(args: ["--version"]), 0)
        XCTAssertEqual(CLI.run(args: ["-v"]), 0)
        XCTAssertEqual(CLI.run(args: ["--help"]), 0)
        XCTAssertEqual(CLI.run(args: ["-h"]), 0)
        XCTAssertEqual(CLI.run(args: []), 0)
        XCTAssertEqual(CLI.run(args: ["on", "--bogus"]), 2)
        XCTAssertEqual(CLI.run(args: ["off", "--bogus"]), 2)
        XCTAssertEqual(CLI.run(args: ["bogus"]), 2)
        XCTAssertEqual(CLI.stageLabel(.pausingJobs), "pausing jobs")
        XCTAssertEqual(CLI.stageLabel(.unloadingModels), "unloading models")
        XCTAssertEqual(CLI.stageLabel(.stoppingColima), "stopping colima")
        XCTAssertEqual(CLI.stageLabel(.writingState), "writing state")
        XCTAssertEqual(CLI.stageLabel(.startingGuard), "starting guard")
        XCTAssertEqual(CLI.stageLabel(.resumingJobs), "resuming jobs")
        XCTAssertEqual(CLI.stageLabel(.startingColima), "starting colima")
        XCTAssertEqual(CLI.stageLabel(.flushingQueue), "flushing restore queue")
    }

    func testCLIArgumentShapeValidation() {
        // Empty-string arguments are rejected with exit 2 for every command (public and internal)
        // before any dispatch/side effect: `on ""` must never run a real turn-on.
        let emptyCases: [[String]] = [
            ["on", ""], ["off", ""], ["status", ""], ["--help", ""], ["--version", ""],
            ["--guard", ""], ["--restore-worker", ""], [""], ["", "on"], ["off", "--now", ""],
        ]
        for args in emptyCases {
            guard case .failure(.emptyArgument) = CLI.parse(args: args) else {
                XCTFail("empty argument must fail parsing: \(args)")
                continue
            }
            XCTAssertEqual(CLI.run(args: args), 2, "\(args) must exit 2 without side effects")
        }
        // Internal commands accept no extra arguments at all (previously even --dry-run was ignored).
        for args in [["--guard", "--dry-run"], ["--restore-worker", "--dry-run"],
                     ["--guard", "extra"], ["--restore-worker", "--now"]] {
            guard case .failure(.unexpectedArgument) = CLI.parse(args: args) else {
                XCTFail("internal command with extra args must fail: \(args)")
                continue
            }
            XCTAssertEqual(CLI.run(args: args), 2, "\(args) must exit 2")
        }
        // Wrong flags keep their existing meaning (exit 2), and repeats stay idempotent.
        XCTAssertEqual(CLI.parse(args: ["on", "--now"]), .failure(.unknownFlag("--now")))
        XCTAssertEqual(CLI.run(args: ["on", "--now"]), 2)
        XCTAssertEqual(CLI.parse(args: ["off", "--dry-run"]), .failure(.unknownFlag("--dry-run")))
        XCTAssertEqual(CLI.run(args: ["off", "--dry-run"]), 2)
        XCTAssertEqual(CLI.parse(args: ["on", "--dry-run", "--dry-run"]), .success(.on(dryRun: true)))
        XCTAssertEqual(CLI.parse(args: ["on"]), .success(.on(dryRun: false)))
        XCTAssertEqual(CLI.parse(args: ["off", "--now", "--now"]), .success(.off(now: true)))
        XCTAssertEqual(CLI.parse(args: ["off"]), .success(.off(now: false)))
        XCTAssertEqual(CLI.parse(args: ["status"]), .success(.status))
        XCTAssertEqual(CLI.parse(args: ["status", "extra"]), .failure(.unexpectedArgument("extra")))
        XCTAssertEqual(CLI.parse(args: ["--help"]), .success(.help))
        XCTAssertEqual(CLI.parse(args: ["--version"]), .success(.version))
        XCTAssertEqual(CLI.parse(args: ["--guard"]), .success(.guardWorker))
        XCTAssertEqual(CLI.parse(args: ["--restore-worker"]), .success(.restoreWorker))
        XCTAssertEqual(CLI.parse(args: []), .success(.help))
        XCTAssertEqual(CLI.parse(args: ["bogus"]), .failure(.unknownCommand("bogus")))
    }

    // MARK: Termination / spawn

    func testTerminateRefusesUnsafePids() {
        XCTAssertFalse(GameEngine.terminate(pid: 0))
        XCTAssertFalse(GameEngine.terminate(pid: 1))
        XCTAssertFalse(GameEngine.terminate(pid: -5))
        XCTAssertFalse(GameEngine.terminate(pid: getpid()))
        XCTAssertFalse(GameEngine.terminate(pid: 999_999))
    }

    func testSpawnDetachedRunsChildWithArgs() throws {
        let fixture = try makeFixture(colima: false)
        let pid = ProcessRunner.spawnDetached(fixture.selfPath, args: ["--guard", "--flag"], env: fixture.env)
        XCTAssertGreaterThan(pid, 0)
        let logged = fixture.waitUntil { fixture.selfLogText.contains("--guard --flag") }
        XCTAssertTrue(logged, "detached child should run and log its args: \(fixture.selfLogText)")
    }

    // MARK: P2-B item 4: sync timeout must clean up the whole process group and close the pipe

    func testSyncTimeoutKillsProcessGroupAndClosesInheritedPipe() throws {
        let fixture = try makeFixture(colima: false)
        let ready = fixture.root.appendingPathComponent("grandchild.pid")
        let parentMarker = fixture.root.appendingPathComponent("parent.term")
        let src = fixture.root.appendingPathComponent("stubborn-group.c")
        let exe = fixture.root.appendingPathComponent("stubborn-group").path
        let code = """
        #include <fcntl.h>
        #include <signal.h>
        #include <stdio.h>
        #include <unistd.h>
        static const char *parent_marker;
        static void on_term(int sig) {
            (void)sig;
            int fd = open(parent_marker, O_WRONLY | O_CREAT, 0644);
            if (fd >= 0) { write(fd, "term", 4); close(fd); }
            _exit(0);
        }
        int main(int argc, char **argv) {
            parent_marker = argc > 2 ? argv[2] : NULL;
            pid_t child = fork();
            if (child == 0) {
                signal(SIGTERM, SIG_IGN);
                if (argc > 1) {
                    FILE *f = fopen(argv[1], "w");
                    if (f) { fprintf(f, "%d\\n", getpid()); fclose(f); }
                }
                for (;;) pause();
            }
            signal(SIGTERM, on_term);
            for (;;) pause();
        }
        """
        try code.write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-O0", "-x", "c", src.path, "-o", exe]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0, "cc failed building the timeout stub")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe)

        let started = Date()
        let result = ProcessRunner.runAndWait(exe, args: [ready.path, parentMarker.path],
                                              env: fixture.env, timeout: 0.6)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(result.status, 124, result.output)
        XCTAssertTrue(result.output.contains("timed out after"), result.output)
        XCTAssertLessThan(elapsed, 0.6 + 2.2, "timeout cleanup must be bounded (elapsed \(elapsed))")
        XCTAssertGreaterThanOrEqual(elapsed, 0.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parentMarker.path),
                      "the parent must receive TERM and exit during the first cleanup phase")
        let text = fixture.readText(ready).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try XCTUnwrap(Int32(text), "grandchild must have recorded its pid: \(text)")
        XCTAssertTrue(fixture.waitUntil(timeout: 2) { !ProcessTable.isRunning(childPID) },
                      "TERM-ignoring grandchild holding the pipe must be killed with its group")
        XCTAssertFalse(ProcessTable.isRunning(childPID))
    }

    // MARK: Worker lock probing / identity-bound escalation

    func testUnreadableWorkerLockIsTreatedAsError() throws {
        let fixture = try makeFixture(colima: false)
        XCTAssertTrue(JobStore.saveState(fixture.env, GameState(on: true, since: "now")))
        let lockURL = fixture.env.workerLockFile
        try "12345\n".write(to: lockURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockURL.path)
        }
        let engine = fixture.engine
        XCTAssertEqual(engine.workerLockState(), .error)
        XCTAssertTrue(engine.workerRunning(), "an unreadable lock must be treated as busy")
        XCTAssertFalse(engine.stopWorker(waitUpTo: 0.2), "stopWorker must fail closed on an unreadable lock")
        let off = engine.turnOff(now: true)
        XCTAssertFalse(off.ok, off.output)
        XCTAssertTrue(off.output.contains("restore worker did not stop"), off.output)
        XCTAssertNotNil(JobStore.loadState(fixture.env), "state must remain when worker liveness is unknown")
    }

    func testStopWorkerDoesNotKillReusedPid() throws {
        let fixture = try makeFixture(colima: false)
        let ready = fixture.root.appendingPathComponent("worker-ready")
        // A stand-in "worker": ignores SIGTERM, then execs into an unrelated process keeping the
        // same pid while the lock file still points at it (pid-reuse stand-in).
        let src = fixture.root.appendingPathComponent("reexec-worker.c")
        let exe = fixture.root.appendingPathComponent("fake-restore-worker").path
        let code = """
        #include <signal.h>
        #include <stdio.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            (void)argc; (void)argv;
            signal(SIGTERM, SIG_IGN);
            FILE *f = fopen("\(ready.path)", "w");
            if (f) { fputs("ready", f); fclose(f); }
            usleep(200000);
            char *args[] = {"/bin/sleep", "30", NULL};
            execv("/bin/sleep", args);
            return 1;
        }
        """
        try code.write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-O0", "-x", "c", src.path, "-o", exe]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0, "cc failed building the fake worker")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe)

        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: exe)
        worker.arguments = ["--restore-worker"]
        try worker.run()
        let pid = worker.processIdentifier
        defer {
            if ProcessTable.isRunning(pid) { kill(pid, SIGKILL) }
            worker.waitUntilExit()
            try? FileManager.default.removeItem(at: ready)
        }
        try FileManager.default.createDirectory(at: fixture.env.stateDir, withIntermediateDirectories: true)
        try "\(pid)\n".write(to: fixture.env.workerLockFile, atomically: true, encoding: .utf8)
        let held = try XCTUnwrap(FileLock(path: fixture.env.workerLockFile))
        XCTAssertTrue(held.lockNonBlocking())
        defer { held.release() }
        let engine = GameEngine(env: fixture.env, selfExecutable: exe)
        XCTAssertTrue(fixture.waitUntil(timeout: 2) { FileManager.default.fileExists(atPath: ready.path) },
                      "fixture worker must have installed its TERM trap")
        XCTAssertEqual(engine.validRolePID(fixture.env.workerLockFile, role: "--restore-worker"), pid,
                       "fixture process must look like the restore worker first")

        let stopped = engine.stopWorker(waitUpTo: 0.5)
        XCTAssertFalse(stopped, "the lock is still held, so stopWorker must not report success")
        XCTAssertTrue(ProcessTable.isRunning(pid), "a pid that changed identity must not be KILLed")
        XCTAssertEqual(ProcessTable.path(of: pid), "/bin/sleep",
                       "fixture process should have exec'd into the unrelated binary")
    }

    // MARK: P2: status precision, pending services and exit codes

    private func writeFakeColima(_ fixture: TestFixture, body: String) throws -> String {
        let path = fixture.root.appendingPathComponent("colima-script-\(UUID().uuidString.prefix(6))").path
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testStatusReportsColimaOnlyAndMixedPendingWork() throws {
        let fixture = try makeFixture(colima: false)
        let now = Date().timeIntervalSince1970
        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: true,
                                        pending: []))
        var report = fixture.engine.status()
        XCTAssertEqual(report.pending, 0)
        XCTAssertTrue(report.colimaPending)
        XCTAssertFalse(report.gatewayPending)
        XCTAssertTrue(report.hasPendingWork)
        var built = CLI.buildStatusLines(report: report, env: fixture.env, metrics: SystemMetrics(freeMemPct: 50))
        XCTAssertTrue(built.lines.contains { $0.contains("0 jobs pending") && $0.contains("colima restore pending") },
                      built.lines.joined(separator: "\n"))

        fixture.writeQueue(RestoreQueue(version: 2, started: now, lastTick: now, colimaPending: true,
                                        pending: [
                                            QueueJob(id: "a", name: "Alpha", order: 0, due: now + 60, attempts: 0),
                                            QueueJob(id: "b", name: "Beta", order: 1, due: now + 60, attempts: 0),
                                        ], gatewayPending: true))
        report = fixture.engine.status()
        XCTAssertEqual(report.pending, 2)
        XCTAssertTrue(report.colimaPending)
        XCTAssertTrue(report.gatewayPending)
        XCTAssertTrue(report.hasPendingWork)
        built = CLI.buildStatusLines(report: report, env: fixture.env, metrics: SystemMetrics(freeMemPct: 50))
        let queueLine = built.lines.first { $0.hasPrefix("restore queue:") } ?? ""
        XCTAssertTrue(queueLine.contains("2 pending"), queueLine)
        XCTAssertTrue(queueLine.contains("colima restore pending"), queueLine)
        XCTAssertTrue(queueLine.contains("Hermes gateway restore pending"), queueLine)
        XCTAssertFalse(built.hasUnknown)
    }

    func testStatusDiagnosesCorruptStateAndQueueAndCLIExitsNonZero() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        let oldHome = ProcessInfo.processInfo.environment["HERMES_HOME"]
        let oldColima = ProcessInfo.processInfo.environment["GAMECONSOLE_COLIMA_BIN"]
        setTestEnv("HERMES_HOME", fixture.home.path)
        setTestEnv("GAMECONSOLE_COLIMA_BIN", try XCTUnwrap(fixture.colimaPath))
        setTestEnv("HERMES_BIN", fixture.hermesPath)
        defer {
            setTestEnv("HERMES_HOME", oldHome)
            setTestEnv("GAMECONSOLE_COLIMA_BIN", oldColima)
            setTestEnv("HERMES_BIN", nil)
        }
        try "garbage".write(to: fixture.env.stateFile, atomically: true, encoding: .utf8)
        try "garbage".write(to: fixture.env.queueFile, atomically: true, encoding: .utf8)
        let report = fixture.engine.status()
        XCTAssertEqual(report.stateStatus, .corrupt)
        XCTAssertEqual(report.queueStatus, .corrupt)
        XCTAssertNil(report.state)
        XCTAssertEqual(report.colimaState, .stopped)
        let built = CLI.buildStatusLines(report: report, env: fixture.env, metrics: SystemMetrics(freeMemPct: 50))
        XCTAssertTrue(built.hasUnknown)
        XCTAssertFalse(built.lines.contains { $0.hasPrefix("mode: normal") },
                       "corrupt state must not be reported as normal: \(built.lines)")
        XCTAssertTrue(built.lines.contains { $0.contains("mode: unknown") && $0.contains("corrupt") }, built.lines.joined(separator: "\n"))
        XCTAssertTrue(built.lines.contains { $0.contains("restore queue: corrupt") }, built.lines.joined(separator: "\n"))
        XCTAssertEqual(CLI.runStatus(), 1, "corrupt state/queue must exit non-zero")
    }

    func testStatusColimaTimeoutAndInvalidBinaryAreUnknownAndExitNonZero() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        let oldHome = ProcessInfo.processInfo.environment["HERMES_HOME"]
        let oldColima = ProcessInfo.processInfo.environment["GAMECONSOLE_COLIMA_BIN"]
        setTestEnv("HERMES_HOME", fixture.home.path)
        setTestEnv("HERMES_BIN", fixture.hermesPath)
        defer {
            setTestEnv("HERMES_HOME", oldHome)
            setTestEnv("GAMECONSOLE_COLIMA_BIN", oldColima)
            setTestEnv("HERMES_BIN", nil)
        }
        // 124 timeout status -> unknown, never "stopped".
        let timeoutColima = try writeFakeColima(fixture, body: "#!/bin/sh\nexit 124\n")
        let envTimeout = HermesEnv(hermesHome: fixture.home, hermesBin: fixture.hermesPath, colimaBin: timeoutColima)
        let timeoutReport = GameEngine(env: envTimeout, selfExecutable: fixture.selfPath).status()
        guard case .unknown(let why) = timeoutReport.colimaState else {
            XCTFail("124 must be unknown, got \(timeoutReport.colimaState)")
            return
        }
        XCTAssertTrue(why.contains("timed out"), why)
        let builtTimeout = CLI.buildStatusLines(report: timeoutReport, env: envTimeout, metrics: SystemMetrics(freeMemPct: 50))
        XCTAssertTrue(builtTimeout.hasUnknown)
        XCTAssertTrue(builtTimeout.lines.contains { $0.contains("colima: unknown") }, builtTimeout.lines.joined(separator: "\n"))
        setTestEnv("GAMECONSOLE_COLIMA_BIN", timeoutColima)
        XCTAssertEqual(CLI.runStatus(), 1, "colima timeout must exit non-zero")

        // 127 not executable / missing -> unknown.
        let missing = fixture.root.appendingPathComponent("missing-colima").path
        let envMissing = HermesEnv(hermesHome: fixture.home, hermesBin: fixture.hermesPath, colimaBin: missing)
        let missingReport = GameEngine(env: envMissing, selfExecutable: fixture.selfPath).status()
        guard case .unknown(let missingWhy) = missingReport.colimaState else {
            XCTFail("127 must be unknown, got \(missingReport.colimaState)")
            return
        }
        XCTAssertTrue(missingWhy.contains("not found or not executable"), missingWhy)
        setTestEnv("GAMECONSOLE_COLIMA_BIN", missing)
        XCTAssertEqual(CLI.runStatus(), 1, "missing colima binary must exit non-zero")

        // Normal: colima not installed is known and exits 0 with missing state/queue.
        let envNone = HermesEnv(hermesHome: fixture.home, hermesBin: fixture.hermesPath, colimaBin: nil)
        let normalReport = GameEngine(env: envNone, selfExecutable: fixture.selfPath).status()
        XCTAssertEqual(normalReport.colimaState, .notInstalled)
        let builtNormal = CLI.buildStatusLines(report: normalReport, env: envNone, metrics: SystemMetrics(freeMemPct: 50))
        XCTAssertFalse(builtNormal.hasUnknown)
        XCTAssertTrue(builtNormal.lines.contains("colima: not installed"), builtNormal.lines.joined(separator: "\n"))
        XCTAssertTrue(builtNormal.lines.contains("mode: normal"))
        setTestEnv("GAMECONSOLE_COLIMA_BIN", missing)
        XCTAssertEqual(CLI.runStatus(), 1)
    }

    func testTurnOnWithColimaStatusUnknownDoesNotClaimNotRunning() throws {
        let fixture = try makeFixture(colima: true, colimaRunning: false)
        try fixture.writeJobs([])
        let script = try writeFakeColima(fixture, body: """
        #!/bin/sh
        case "${1:-status}" in
          status) exit 124 ;;
          stop) echo stop >> "$HERMES_HOME/fake-colima.log"; exit 1 ;;
          *) exit 2 ;;
        esac
        """)
        let env = HermesEnv(hermesHome: fixture.home, hermesBin: fixture.hermesPath, colimaBin: script)
        let result = GameEngine(env: env, selfExecutable: fixture.selfPath).turnOn()
        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("could not determine colima state"), result.output)
        XCTAssertFalse(result.output.contains("skip  colima not running"), result.output)
        XCTAssertTrue(result.output.contains("colima stop failed"), result.output)
        let state = try XCTUnwrap(JobStore.loadState(env))
        XCTAssertFalse(state.colimaStopped, "unknown colima status must not be recorded as stopped")
        XCTAssertTrue(fixture.waitUntil(timeout: 2) { fixture.colimaLogText.contains("stop") })
    }
}
