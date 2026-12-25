import Foundation
import Dispatch
import Darwin

// MARK: - Guard: pauses jobs added/enabled while game mode is on

extension GameEngine {
    /// Long-running event loop (launched as `game-mode --guard`). Never returns.
    public func runGuard() -> Int32 {
        ensureStateDir()
        guard let lock = FileLock(path: env.guardLockFile) else { return 0 }
        guard lock.lockNonBlocking() else { return 0 }
        lock.writePID(String(getpid()))
        if guardSyncOnce() {
            lock.release()
            return 0
        }
        let queue = DispatchQueue(label: "com.gameconsole.app.guard")
        var pendingSync: DispatchWorkItem?
        func scheduleSync(after delay: TimeInterval) {
            pendingSync?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.guardSyncOnce() { exit(0) }
            }
            pendingSync = item
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
        var sources: [DispatchSourceFileSystemObject] = []
        for dir in [env.cronDir, env.stateDir] {
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename],
                queue: queue
            )
            source.setEventHandler { scheduleSync(after: 0.35) }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.guardSyncOnce() { exit(0) }
        }
        timer.resume()
        withExtendedLifetime((self, lock, sources, timer)) {
            dispatchMain()
        }
    }
    /// One guard pass. Returns true when the guard should exit (game mode is off).
    @discardableResult
    func guardSyncOnce() -> Bool {
        ensureStateDir()
        let fm = FileManager.default
        if !fm.fileExists(atPath: env.stateFile.path) {
            return rollbackPendingAndExit(lockHeld: false)
        }
        guard JobStore.loadState(env) != nil else {
            appendAction(["guard: state file unreadable; waiting"])
            return false
        }
        // Take the op lock BEFORE pausing: an in-progress `off --now` holds this lock while it
        // resumes jobs, so the guard can never race it into re-pausing jobs it just resumed.
        guard let lock = FileLock(path: env.opLockFile), lock.lockExclusive(timeout: 10) else {
            return false // guardPendingJobs is kept and retried on the next pass
        }
        defer { lock.release() }
        if !fm.fileExists(atPath: env.stateFile.path) { return rollbackPendingAndExit(lockHeld: true) }
        guard let freshState = JobStore.loadState(env) else {
            appendAction(["guard: state file unreadable; waiting"])
            return false
        }
        if !freshState.on { return rollbackPendingAndExit(lockHeld: true) }
        // Hermes is optional: a missing jobs.json means there is no cron integration to guard.
        if !fm.fileExists(atPath: env.jobsFile.path) { return false }
        guard let jobs = JobStore.loadJobsChecked(env) else {
            appendAction(["guard: jobs.json unreadable; will retry"])
            return false
        }
        guard let protect = JobStore.loadProtectChecked(env) else {
            appendAction(["guard: protect file unreadable; will retry"])
            return false
        }
        let pendingIds = Set(guardPendingJobs.map { $0.id })
        // Any enabled, unprotected job must be paused while game mode is on — including one that
        // the user re-enabled manually after the guard already paused it.
        let targets = jobs.filter { job in
            job.enabled && !JobStore.isProtected(job, protect) && !pendingIds.contains(job.id)
        }
        var lines: [String] = []
        if !targets.isEmpty {
            let results = pauseJobsConcurrently(targets)
            for (job, ok) in zip(targets, results) {
                if ok {
                    if !guardPendingJobs.contains(where: { $0.id == job.id }) {
                        guardPendingJobs.append(PausedJob(id: job.id, name: job.name))
                    }
                    lines.append("guard pause \(job.name) (\(job.id))")
                } else {
                    lines.append("guard error  could not pause \(job.name) (\(job.id))")
                }
            }
        }
        if !guardPendingJobs.isEmpty {
            var fresh = freshState
            var existing = Set(fresh.pausedJobs.map { $0.id })
            var added = 0
            for pj in guardPendingJobs where !existing.contains(pj.id) {
                fresh.pausedJobs.append(pj)
                existing.insert(pj.id)
                added += 1
            }
            if added > 0 {
                if JobStore.saveState(env, fresh) {
                    guardPendingJobs = []
                } else {
                    lines.append("guard: could not save state; will retry")
                }
            } else {
                guardPendingJobs = []
            }
        }
        if !lines.isEmpty { appendAction(lines) }
        return false
    }
    /// Resume any guard-pending jobs before exiting. If a resume fails, hand the jobs to the
    /// restore queue; if even that fails keep them pending and stay alive to retry (returns false).
    private func rollbackPendingAndExit(lockHeld: Bool) -> Bool {
        var acquiredLock: FileLock?
        if !lockHeld {
            guard let lock = FileLock(path: env.opLockFile), lock.lockExclusive(timeout: 10) else {
                appendAction(["guard: operation lock busy; rollback will retry"])
                return false
            }
            acquiredLock = lock
        }
        defer { acquiredLock?.release() }
        guard !guardPendingJobs.isEmpty else { return true }
        var lines: [String] = []
        let pending = guardPendingJobs
        guardPendingJobs = []
        let failed = resumeCandidates(pending) { msg in lines.append("guard: \(msg)") }
        if !failed.isEmpty {
            if enqueueResumeRetry(failed),
               ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env) > 0 {
                lines.append("guard: \(failed.count) job(s) could not resume; queued for retry")
            } else {
                guardPendingJobs = failed
                lines.append("guard: \(failed.count) job(s) could not resume and could not be queued; will retry")
                appendAction(lines)
                return false
            }
        }
        lines.append("guard: game mode off; resumed \(pending.count - failed.count) job(s)")
        appendAction(lines)
        return true
    }
}
