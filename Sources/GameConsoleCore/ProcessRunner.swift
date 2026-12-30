import Foundation
import Darwin

struct RunResult {
    let status: Int32
    let output: String
}

/// Child-process plumbing: synchronous capture with timeout/process-group cleanup, and detached
/// posix_spawn helpers.
enum ProcessRunner {
    /// Detached children are spawned in their own process group with stdio on /dev/null.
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
    /// A synchronous child is launched as its own process-group leader (pgid == pid) so a timeout
    /// or cancellation can TERM/KILL the group (including TERM-ignoring descendants) and one
    /// escaped grandchild can never keep an inherited pipe open forever.
    private final class SyncChild {
        let pid: pid_t
        let pgid: pid_t
        init(pid: pid_t) {
            self.pid = pid
            self.pgid = pid
        }
    }
    private static let syncLock = NSLock()
    private static var activeSync: [Int32: SyncChild] = [:]
    private static func registerSync(_ child: SyncChild) {
        syncLock.lock()
        activeSync[child.pid] = child
        syncLock.unlock()
    }
    private static func unregisterSync(_ child: SyncChild) {
        syncLock.lock()
        if activeSync[child.pid] === child { activeSync[child.pid] = nil }
        syncLock.unlock()
    }
    private static func activeSyncChildren() -> [SyncChild] {
        syncLock.lock()
        defer { syncLock.unlock() }
        return Array(activeSync.values)
    }
    private static func isActive(_ child: SyncChild) -> Bool {
        syncLock.lock()
        defer { syncLock.unlock() }
        return activeSync[child.pid] === child
    }
    /// pids of synchronous child processes currently running (hooks, hermes, colima, ...).
    static func activeSyncChildPIDs() -> [Int32] {
        syncLock.lock()
        defer { syncLock.unlock() }
        return Array(activeSync.keys)
    }
    private static func groupAlive(_ pgid: pid_t) -> Bool {
        guard pgid > 1 else { return false }
        if kill(-pgid, 0) == 0 { return true }
        return errno == EPERM
    }
    private static func childGone(_ child: SyncChild) -> Bool {
        !isActive(child) && !groupAlive(child.pgid)
    }
    /// Cancel every active synchronous child (its whole process group) and wait until they are
    /// confirmed gone. Sends SIGTERM to the group first, escalates to SIGKILL after `grace`, and
    /// returns true only when no registered child and no member of its group is still alive.
    @discardableResult
    static func cancelActiveSyncChildren(grace: TimeInterval = 1.0) -> Bool {
        let children = activeSyncChildren()
        guard !children.isEmpty else { return true }
        for child in children where isActive(child) {
            kill(-child.pgid, SIGTERM)
            kill(child.pid, SIGTERM)
        }
        let termDeadline = Date().addingTimeInterval(grace)
        while Date() < termDeadline && children.contains(where: { !childGone($0) }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        for child in children where !childGone(child) {
            kill(-child.pgid, SIGKILL)
            kill(child.pid, SIGKILL)
        }
        let killDeadline = Date().addingTimeInterval(1.0)
        while Date() < killDeadline && children.contains(where: { !childGone($0) }) {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return children.allSatisfy { childGone($0) }
    }
    /// Resolve a command exactly like availability detection does (`HermesEnv.resolveCommand`):
    /// path-like values expand `~` and must be executable; bare names are searched in PATH only.
    /// Returns nil instead of falling back to a relative (cwd) path.
    static func resolveExecutable(_ executable: String, pathEnv: String?) -> String? {
        HermesEnv.resolveCommand(executable, pathEnv: pathEnv)
    }
    // MARK: - Bounded synchronous output capture
    private static let maxSyncOutputBytes = 1 << 20
    private static let syncTermGrace: TimeInterval = 0.5
    private static let syncKillGrace: TimeInterval = 0.5
    private static let syncDrainGrace: TimeInterval = 0.5

    private final class SyncOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var stopped = false
        private let limit: Int
        init(limit: Int) { self.limit = limit }
        func requestStop() {
            lock.lock()
            stopped = true
            lock.unlock()
        }
        var stopRequested: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }
        func append(_ chunk: ArraySlice<UInt8>) {
            lock.lock()
            if data.count < limit {
                data.append(contentsOf: chunk.prefix(limit - data.count))
            }
            lock.unlock()
        }
        func text() -> String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
    private static func exitStatus(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        if signal == 0 { return (status >> 8) & 0xff }
        return 128 + signal
    }
    /// Run to completion, capturing stdout+stderr in its own process group. Output is drained on
    /// a bounded background reader (limit 1 MiB, pipe read end closed on timeout) so inherited
    /// pipes cannot pin a thread/file descriptor forever. On timeout the whole group gets SIGTERM,
    /// then SIGKILL after a short grace, and the direct child is reaped with a bounded wait.
    static func runAndWait(_ executable: String, args: [String] = [], env: HermesEnv, timeout: TimeInterval = 60) -> RunResult {
        let childEnv = env.childEnvironment()
        guard let exe = resolveExecutable(executable, pathEnv: childEnv["PATH"]) else {
            return RunResult(status: 127, output: "error: command not found or not executable: \(executable)")
        }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            return RunResult(status: 127, output: "failed to create output pipe for \(exe)")
        }
        let readFD = fds[0]
        let writeFD = fds[1]
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        posix_spawn_file_actions_addclose(&actions, readFD)
        if writeFD > 2 { posix_spawn_file_actions_addclose(&actions, writeFD) }
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attr, 0)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        for sig in [SIGPIPE, SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGCHLD] {
            sigaddset(&defaultSignals, sig)
        }
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)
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
        close(writeFD)
        guard rc == 0, pid > 0 else {
            close(readFD)
            let reason = rc == 0 ? "unknown error" : String(cString: strerror(rc))
            return RunResult(status: 127, output: "failed to launch \(exe): \(reason)")
        }
        let child = SyncChild(pid: pid)
        registerSync(child)
        defer { unregisterSync(child) }
        let output = SyncOutput(limit: maxSyncOutputBytes)
        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                if output.stopRequested { break }
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 50)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 { continue }
                if pfd.revents & Int16(POLLIN) != 0 {
                    let n = read(readFD, &buffer, buffer.count)
                    if n > 0 {
                        output.append(buffer[0..<n])
                        continue
                    }
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                if pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                    let n = read(readFD, &buffer, buffer.count)
                    if n > 0 {
                        output.append(buffer[0..<n])
                        continue
                    }
                    break
                }
            }
            close(readFD)
            readerDone.signal()
        }
        var status: Int32 = 0
        var reaped = false
        func reapNonBlocking() {
            guard !reaped else { return }
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { reaped = true }
            else if r < 0 && errno == ECHILD { reaped = true }
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        var timedOut = false
        while true {
            reapNonBlocking()
            if reaped { break }
            if Date() >= deadline {
                timedOut = true
                break
            }
            usleep(5_000)
        }
        if timedOut {
            // Phase 1: TERM the whole group (leader plus descendants that may hold the pipe).
            kill(-child.pgid, SIGTERM)
            kill(child.pid, SIGTERM)
            let termDeadline = Date().addingTimeInterval(syncTermGrace)
            while Date() < termDeadline {
                reapNonBlocking()
                if reaped && !groupAlive(child.pgid) { break }
                usleep(10_000)
            }
            // Phase 2: KILL the group if the leader or any descendant ignored TERM.
            if !reaped || groupAlive(child.pgid) {
                kill(-child.pgid, SIGKILL)
                kill(child.pid, SIGKILL)
                let killDeadline = Date().addingTimeInterval(syncKillGrace)
                while Date() < killDeadline {
                    reapNonBlocking()
                    if reaped && !groupAlive(child.pgid) { break }
                    usleep(10_000)
                }
            }
            reapNonBlocking()
            if !reaped { ChildReaper.shared.track(pid) }
            // Close the read end promptly so a surviving writer cannot keep the reader blocked.
            output.requestStop()
            _ = readerDone.wait(timeout: .now() + 0.5)
        } else {
            // Normal exit: bounded drain window, then stop the reader and close the read end.
            if readerDone.wait(timeout: .now() + syncDrainGrace) != .success {
                output.requestStop()
                _ = readerDone.wait(timeout: .now() + 0.5)
            }
        }
        let text = output.text()
        if timedOut {
            return RunResult(status: 124, output: text + "\n(timed out after \(Int(timeout))s)")
        }
        return RunResult(status: exitStatus(status), output: text)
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
