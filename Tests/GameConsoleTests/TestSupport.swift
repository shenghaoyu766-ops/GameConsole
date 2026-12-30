import XCTest
import Foundation
@testable import GameConsoleCore

// MARK: - Fake tools and fixture

final class TestFixture {
    let root: URL
    let home: URL
    let env: HermesEnv
    let hermesPath: String
    let colimaPath: String?
    let selfPath: String
    let selfLog: URL
    let callsLog: URL
    let colimaLog: URL
    let colimaRunningFile: URL

    /// Tests must never unload the developer's real local models. Unless a test explicitly
    /// enables model unloading, first engine access writes fixture settings with it disabled.
    var engine: GameEngine {
        if !FileManager.default.fileExists(atPath: env.settingsFile.path) {
            var s = ConsoleSettings()
            s.unloadModels = false
            _ = SettingsStore.save(env, s)
        }
        return GameEngine(env: env, selfExecutable: selfPath)
    }

    init(root: URL, home: URL, env: HermesEnv, hermesPath: String, colimaPath: String?,
         selfPath: String, selfLog: URL, callsLog: URL, colimaLog: URL, colimaRunningFile: URL) {
        self.root = root
        self.home = home
        self.env = env
        self.hermesPath = hermesPath
        self.colimaPath = colimaPath
        self.selfPath = selfPath
        self.selfLog = selfLog
        self.callsLog = callsLog
        self.colimaLog = colimaLog
        self.colimaRunningFile = colimaRunningFile
    }

    static let fakeHermes = #"""
    #!/usr/bin/env python3
    import datetime, fcntl, json, os, sys

    home = os.environ.get("HERMES_HOME", "")
    cron_dir = os.path.join(home, "cron")
    jobs_path = os.path.join(cron_dir, "jobs.json")
    calls_path = os.path.join(home, "calls.log")

    def log_call(msg):
        with open(calls_path, "a") as f:
            f.write(msg + "\n")

    def load_jobs():
        try:
            with open(jobs_path) as f:
                data = json.load(f)
        except Exception:
            return {"jobs": []}
        if isinstance(data, list):
            return {"jobs": data}
        return data

    def save_jobs(data):
        tmp = jobs_path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(data, f, indent=1)
        os.replace(tmp, jobs_path)

    def main():
        args = sys.argv[1:]
        if len(args) < 3 or args[0] != "cron":
            sys.stderr.write("usage: hermes cron pause|resume|cancel <id>\n")
            return 2
        action, jid = args[1], args[2]
        os.makedirs(cron_dir, exist_ok=True)
        lock_path = os.path.join(cron_dir, ".fake.lock")
        with open(lock_path, "a+") as lockf:
            fcntl.flock(lockf.fileno(), fcntl.LOCK_EX)
            log_call("cron %s %s" % (action, jid))
            data = load_jobs()
            jobs = data.get("jobs", [])
            job = None
            for j in jobs:
                if j.get("id") == jid:
                    job = j
                    break
            if action == "cancel":
                return 0
            if action == "pause":
                if job is None:
                    return 1
                if os.environ.get("HOSTILE_FAIL_PAUSE_ID") == jid:
                    return 1
                job["enabled"] = False
                job["state"] = "paused"
                job["paused_at"] = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
                job["paused_reason"] = "game-mode"
                save_jobs(data)
                return 0
            if action == "resume":
                if job is None:
                    return 1
                if os.environ.get("HOSTILE_FAIL_ID") == jid:
                    return 1
                job["enabled"] = True
                job["state"] = "scheduled"
                job["paused_at"] = None
                job["next_run_at"] = (datetime.datetime.now().astimezone() + datetime.timedelta(seconds=60)).isoformat(timespec="seconds")
                save_jobs(data)
                return 0
            return 2

    sys.exit(main())
    """#

    static let fakeColima = #"""
    #!/bin/sh
    H="${HERMES_HOME}"
    RUN="$H/fake-colima.running"
    LOG="$H/fake-colima.log"
    cmd="${1:-status}"
    case "$cmd" in
      status)
        if [ -f "$RUN" ]; then exit 0; else exit 1; fi
        ;;
      start)
        echo "start" >> "$LOG"
        if [ -n "$FAKE_COLIMA_START_DELAY" ]; then sleep "$FAKE_COLIMA_START_DELAY"; fi
        touch "$RUN"
        exit 0
        ;;
      stop)
        echo "stop" >> "$LOG"
        rm -f "$RUN"
        exit 0
        ;;
      *)
        exit 2
        ;;
    esac
    """#

    static func create(colima: Bool, colimaRunning: Bool = false, homeName: String = "home") throws -> TestFixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("GameConsoleTests-\(UUID().uuidString)")
        let home = root.appendingPathComponent(homeName)
        let cron = home.appendingPathComponent("cron")
        try fm.createDirectory(at: cron, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent("state"), withIntermediateDirectories: true)

        let hermesPath = root.appendingPathComponent("hermes").path
        try fakeHermes.write(toFile: hermesPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hermesPath)

        var colimaPath: String? = nil
        if colima {
            let p = root.appendingPathComponent("colima").path
            try fakeColima.write(toFile: p, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p)
            colimaPath = p
        }

        let selfPath = root.appendingPathComponent("self-exe").path
        let selfLog = root.appendingPathComponent("self.log")
        let selfScript = "#!/bin/sh\necho \"$@\" >> '\(selfLog.path)'\nexit 0\n"
        try selfScript.write(toFile: selfPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: selfPath)

        let env = HermesEnv(hermesHome: home, hermesBin: hermesPath, colimaBin: colimaPath)
        let fixture = TestFixture(
            root: root,
            home: home,
            env: env,
            hermesPath: hermesPath,
            colimaPath: colimaPath,
            selfPath: selfPath,
            selfLog: selfLog,
            callsLog: home.appendingPathComponent("calls.log"),
            colimaLog: home.appendingPathComponent("fake-colima.log"),
            colimaRunningFile: home.appendingPathComponent("fake-colima.running")
        )
        if colima && colimaRunning {
            try Data().write(to: fixture.colimaRunningFile)
        }
        return fixture
    }

    /// Compile a tiny pause-loop binary with an exact name so tests can exercise argv-based
    /// process detection (a script would show its interpreter in proc_pidpath).
    func makeSleeper(named name: String) throws -> String {
        let src = root.appendingPathComponent("sleeper-\(name).c")
        let out = root.appendingPathComponent(name).path
        try "#include <unistd.h>\nint main(void) { for (;;) pause(); }\n".write(to: src, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-O0", "-x", "c", src.path, "-o", out]
        try cc.run()
        cc.waitUntilExit()
        guard cc.terminationStatus == 0 else {
            throw NSError(domain: "TestFixture", code: Int(cc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "cc failed building \(name)"])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out)
        return out
    }

    // MARK: jobs.json helpers

    func writeJobs(_ jobs: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: ["jobs": jobs], options: [.prettyPrinted])
        try data.write(to: env.jobsFile, options: .atomic)
    }

    func readJobs() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: env.jobsFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return obj["jobs"] as? [[String: Any]] ?? []
    }

    func appendJob(_ job: [String: Any]) throws {
        var jobs = readJobs()
        jobs.append(job)
        try writeJobs(jobs)
    }

    func updateJob(id: String, _ mutate: (inout [String: Any]) -> Void) throws {
        var jobs = readJobs()
        for i in jobs.indices where (jobs[i]["id"] as? String) == id {
            mutate(&jobs[i])
        }
        try writeJobs(jobs)
    }

    func setJobEnabled(id: String, enabled: Bool, state: String? = nil) throws {
        try updateJob(id: id) { job in
            job["enabled"] = enabled
            if let state { job["state"] = state }
            job["paused_at"] = enabled ? NSNull() : "2026-12-18T20:00:00+08:00"
        }
    }

    func job(_ id: String) -> [String: Any]? {
        readJobs().first { ($0["id"] as? String) == id }
    }

    // MARK: file helpers

    func readText(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    var calls: String { readText(callsLog) }
    var selfLogText: String { readText(selfLog) }
    var queueLogText: String { readText(env.queueLog) }
    var colimaLogText: String { readText(colimaLog) }
    var actionLogText: String { readText(env.actionLog) }

    func writeQueue(_ queue: RestoreQueue) {
        JobStore.saveQueue(env, queue)
    }

    @discardableResult
    func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return condition()
    }
}

/// Fake process table swapped into `ProcessTable.source` for identity/signal ordering tests.
final class FakeProcessTable {
    struct Proc {
        var id: ProcessTable.ProcIdentity
        var args: [String]
        var ppid: Int32
        var alive: Bool
        var cpuNs: UInt64
        var rssBytes: UInt64
    }
    private(set) var procs: [Int32: Proc] = [:]
    private(set) var signals: [(pid: Int32, sig: Int32)] = []
    private(set) var identityCalls: [Int32: Int] = [:]
    /// Pids whose `usage` lookup fails while path/identity stay readable (simulates macOS
    /// `proc_pid_rusage` EPERM for another user's process, e.g. a shared-path llama-server).
    var usageDenied: Set<Int32> = []
    /// Called before an identity is returned; a test can mutate `procs` after the Nth lookup.
    var onIdentity: ((Int32, Int) -> Void)?
    var onSignal: ((Int32, Int32) -> Void)?

    func add(id: ProcessTable.ProcIdentity, args: [String], ppid: Int32 = 1,
             alive: Bool = true, cpuNs: UInt64 = 0, rssBytes: UInt64 = 0) {
        procs[id.pid] = Proc(id: id, args: args, ppid: ppid, alive: alive,
                             cpuNs: cpuNs, rssBytes: rssBytes)
    }
    func mutate(_ pid: Int32, _ body: (inout Proc) -> Void) {
        guard var proc = procs[pid] else { return }
        body(&proc)
        procs[pid] = proc
    }
    var source: ProcSource {
        ProcSource(
            allPIDs: { [weak self] in
                guard let self else { return [] }
                return self.procs.keys.sorted()
            },
            identity: { [weak self] pid in
                guard let self else { return nil }
                let count = (self.identityCalls[pid] ?? 0) + 1
                self.identityCalls[pid] = count
                self.onIdentity?(pid, count)
                guard let proc = self.procs[pid], proc.alive else { return nil }
                return proc.id
            },
            arguments: { [weak self] pid in self?.procs[pid]?.args ?? [] },
            isRunning: { [weak self] pid in self?.procs[pid]?.alive ?? false },
            parentPID: { [weak self] pid in self?.procs[pid]?.ppid ?? 0 },
            processGroup: { [weak self] pid in self?.procs[pid]?.id.pid },
            usage: { [weak self] pid in
                guard let self, let proc = self.procs[pid], !self.usageDenied.contains(pid) else { return nil }
                return (proc.cpuNs, proc.rssBytes)
            },
            path: { [weak self] pid in self?.procs[pid]?.id.path ?? "" },
            name: { [weak self] pid in
                guard let path = self?.procs[pid]?.id.path else { return "" }
                return ProcessTable.baseName(path)
            },
            signal: { [weak self] pid, sig in
                guard let self else { return -1 }
                self.signals.append((pid, sig))
                self.onSignal?(pid, sig)
                return 0
            }
        )
    }
    static func install(_ fake: FakeProcessTable) {
        ProcessTable.source = fake.source
    }
    static func restore() {
        ProcessTable.source = ProcessTable.realSource
    }
}

func jobFixture(_ id: String, _ name: String, enabled: Bool = true,
                state: String? = nil, pausedAt: String? = nil) -> [String: Any] {
    var dict: [String: Any] = ["id": id, "name": name, "enabled": enabled]
    if let state { dict["state"] = state }
    if let pausedAt { dict["paused_at"] = pausedAt }
    return dict
}

func setTestEnv(_ key: String, _ value: String?) {
    if let value {
        setenv(key, value, 1)
    } else {
        unsetenv(key)
    }
}

func runWorkerInBackground(_ engine: GameEngine, timeout: TimeInterval = 20) -> Int32? {
    let sem = DispatchSemaphore(value: 0)
    let box = LockedArray<Int32>(repeating: -99, count: 1)
    let thread = Thread {
        let rc = engine.runRestoreWorker()
        box.set(0, rc)
        sem.signal()
    }
    thread.start()
    guard sem.wait(timeout: .now() + timeout) == .success else { return nil }
    return box.values[0]
}

class GameConsoleTestCase: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func makeFixture(colima: Bool = true, colimaRunning: Bool = false, homeName: String = "home") throws -> TestFixture {
        let fixture = try TestFixture.create(colima: colima, colimaRunning: colimaRunning, homeName: homeName)
        roots.append(fixture.root)
        return fixture
    }
}
