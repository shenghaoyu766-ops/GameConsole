import Foundation
import Darwin

struct RunResult {
    let status: Int32
    let output: String
}

/// Child-process plumbing: synchronous capture with timeout, and detached posix_spawn helpers.
enum ProcessRunner {
    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func set(_ data: Data) {
            lock.lock()
            storage = data
            lock.unlock()
        }
        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }
    /// Reaps detached children so a long-lived app never accumulates zombies.
    private final class ChildReaper {
        static let shared = ChildReaper()
        private let queue = DispatchQueue(label: "com.gameconsole.app.reaper")
        private var sources: [pid_t: DispatchSourceProcess] = [:]
        func track(_ pid: pid_t) {
            queue.async { [weak self] in
                guard let self else { return }
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: self.queue)
                source.setEventHandler { [weak self] in
                    var status: Int32 = 0
                    _ = waitpid(pid, &status, WNOHANG)
                    self?.sources[pid]?.cancel()
                    self?.sources[pid] = nil
                }
                self.sources[pid] = source
                source.resume()
            }
        }
    }
    // MARK: - Active synchronous children
    private static let syncLock = NSLock()
    private static var activeSync: [Int32: Process] = [:]
    private static func registerSync(_ process: Process) {
        syncLock.lock()
        activeSync[process.processIdentifier] = process
        syncLock.unlock()
    }
    private static func unregisterSync(_ pid: Int32) {
        syncLock.lock()
        activeSync[pid] = nil
        syncLock.unlock()
    }
    /// pids of synchronous child processes currently running (hooks, hermes, colima, ...).
    static func activeSyncChildPIDs() -> [Int32] {
        syncLock.lock()
        defer { syncLock.unlock() }
        return Array(activeSync.keys)
    }
    /// Cancel every active synchronous child and wait until they are confirmed gone.
    /// Sends SIGTERM first, escalates to SIGKILL after `grace`, and returns true only when no
    /// registered child is still running.
    @discardableResult
    static func cancelActiveSyncChildren(grace: TimeInterval = 1.0) -> Bool {
        syncLock.lock()
        let processes = Array(activeSync.values)
        syncLock.unlock()
        guard !processes.isEmpty else { return true }
        for p in processes where p.isRunning { kill(p.processIdentifier, SIGTERM) }
        let termDeadline = Date().addingTimeInterval(grace)
        while Date() < termDeadline && processes.contains(where: { $0.isRunning }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for p in processes where p.isRunning { kill(p.processIdentifier, SIGKILL) }
        let killDeadline = Date().addingTimeInterval(1.0)
        while Date() < killDeadline && processes.contains(where: { $0.isRunning }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return !processes.contains(where: { $0.isRunning })
    }
    /// Resolve a command exactly like availability detection does (`HermesEnv.resolveCommand`):
    /// path-like values expand `~` and must be executable; bare names are searched in PATH only.
    /// Returns nil instead of falling back to a relative (cwd) path.
    static func resolveExecutable(_ executable: String, pathEnv: String?) -> String? {
        HermesEnv.resolveCommand(executable, pathEnv: pathEnv)
    }
    /// Run to completion, capturing stdout+stderr (no pipe deadlock), killing on timeout.
    static func runAndWait(_ executable: String, args: [String] = [], env: HermesEnv, timeout: TimeInterval = 60) -> RunResult {
        let childEnv = env.childEnvironment()
        guard let exe = resolveExecutable(executable, pathEnv: childEnv["PATH"]) else {
            return RunResult(status: 127, output: "error: command not found or not executable: \(executable)")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = args
        process.environment = childEnv
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let exitSem = DispatchSemaphore(value: 0)
        let readSem = DispatchSemaphore(value: 0)
        let box = DataBox()
        process.terminationHandler = { _ in exitSem.signal() }
        do {
            try process.run()
        } catch {
            return RunResult(status: 127, output: "failed to launch \(exe): \(error.localizedDescription)")
        }
        let childPID = process.processIdentifier
        registerSync(process)
        defer { unregisterSync(childPID) }
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            box.set(reader.readDataToEndOfFile())
            readSem.signal()
        }
        var timedOut = false
        if exitSem.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exitSem.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exitSem.wait(timeout: .now() + 1)
            }
        }
        process.waitUntilExit()
        let gotOutput = readSem.wait(timeout: .now() + 3) == .success
        let output = gotOutput ? (String(data: box.get(), encoding: .utf8) ?? "") : ""
        if timedOut {
            return RunResult(status: 124, output: output + "\n(timed out after \(Int(timeout))s)")
        }
        return RunResult(status: process.terminationStatus, output: output)
    }
    /// Spawn a child in its own process group with stdio on /dev/null so it survives us.
    @discardableResult
    static func spawnDetached(_ executable: String, args: [String] = [], env: HermesEnv) -> pid_t {
        let childEnv = env.childEnvironment()
        guard let exe = resolveExecutable(executable, pathEnv: childEnv["PATH"]) else { return -1 }
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)
        let argvStrings = [exe] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let envStrings = childEnv.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for p in cArgs { free(p) }
            for p in cEnv { free(p) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, &actions, &attr, &cArgs, &cEnv)
        if rc == 0 && pid > 0 { ChildReaper.shared.track(pid) }
        return rc == 0 ? pid : -1
    }
    // MARK: - Hermes / colima operations
    /// Stop an in-flight run (best effort), then pause the job. Only reports the pause result.
    static func pauseJob(env: HermesEnv, id: String) -> Bool {
        _ = runAndWait(env.hermesBin, args: ["cron", "cancel", id], env: env, timeout: 20)
        let result = runAndWait(env.hermesBin, args: ["cron", "pause", id], env: env, timeout: 40)
        return result.status == 0
    }
    static func resumeJob(env: HermesEnv, id: String) -> Bool {
        let result = runAndWait(env.hermesBin, args: ["cron", "resume", id], env: env, timeout: 40)
        return result.status == 0
    }
    /// Resume either a Hermes cron job or a custom provider pseudo job (`provider:<id>`).
    static func resumePaused(env: HermesEnv, id: String) -> Bool {
        if let providerID = ProviderHook.providerID(from: id) {
            return ProviderHook.resume(id: providerID, env: env)
        }
        return resumeJob(env: env, id: id)
    }
    /// Exit status of `colima status`; nil when no colima binary is configured.
    static func colimaStatus(_ env: HermesEnv) -> Int32? {
        guard let bin = env.colimaBin else { return nil }
        return runAndWait(bin, args: ["status"], env: env, timeout: 30).status
    }
    /// Three-state colima probe. A timeout (124), missing/not-executable binary (127) or any
    /// unexpected failure is `unknown`, never `stopped`.
    static func colimaState(_ env: HermesEnv) -> ColimaState {
        guard let bin = env.colimaBin else { return .notInstalled }
        let result = runAndWait(bin, args: ["status"], env: env, timeout: 30)
        switch result.status {
        case 0:
            return .running
        case 1:
            return .stopped
        case 124:
            return .unknown("colima status timed out")
        case 127:
            return .unknown("colima binary not found or not executable: \(bin)")
        default:
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .unknown(detail.isEmpty ? "colima status failed (status \(result.status))"
                            : "colima status failed (status \(result.status)): \(detail.prefix(120))")
        }
    }
    static func colimaStop(_ env: HermesEnv) -> Bool {
        guard let bin = env.colimaBin else { return false }
        return runAndWait(bin, args: ["stop"], env: env, timeout: 90).status == 0
    }
    static func colimaStart(_ env: HermesEnv) -> Bool {
        guard let bin = env.colimaBin else { return false }
        return runAndWait(bin, args: ["start"], env: env, timeout: 900).status == 0
    }
}
