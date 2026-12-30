import Foundation
import Dispatch
import Darwin

// MARK: - Guard: pauses jobs added/enabled while game mode is on

extension GameEngine {
    /// Long-running event loop (launched as `game-mode --guard`). Never returns.
    public func runGuard() -> Int32 {
        ensureStateDir()
        let opened = FileLock.openLockState(path: env.guardLockFile)
        guard let lock = opened.lock else {
            JobStore.actionLog(env, ["guard: cannot open guard lock: \(String(cString: strerror(opened.errno)))"])
            return 1
        }
        switch lock.lockNonBlockingState() {
        case .acquired:
            break
        case .busy:
            return 0 // another guard is already watching
        case .error:
            JobStore.actionLog(env, ["guard: guard lock error: \(String(cString: strerror(errno)))"])
            return 1
        }
        guard lock.writePID(String(getpid())) else {
            JobStore.actionLog(env, ["guard: could not write guard pid"])
            return 1
        }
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
        // Take the op lock BEFORE inspecting state: `on`/`off` hold this lock while they rewrite
        // the state and pause/resume jobs, so any pre-lock snapshot can be stale once we own it
        // (e.g. an old guard waking up after a new `on`).
        guard let lock = FileLock(path: env.opLockFile), lock.lockExclusive(timeout: 10) else {
            return false // guardPendingJobs is kept and retried on the next pass
        }
        defer { lock.release() }
        if !fm.fileExists(atPath: env.stateFile.path) {
            return rollbackPendingAndExit()
        }
        guard let freshState = JobStore.loadState(env) else {
            appendAction(["guard: state file unreadable; waiting"])
            return false
        }
        if !freshState.on { return rollbackPendingAndExit() }
        let stateGuardEnabled = freshState.guardEnabled ?? true
        if guardSessionID == nil {
            guardSessionID = freshState.sessionId
            guardEntryGuardEnabled = stateGuardEnabled
        } else if guardSessionID != freshState.sessionId {
            // A new `on` session started while this guard was alive (possibly skipping a
            // previous off). Honour the new session's recorded choice, not the current prefs.
            if !stateGuardEnabled {
                // The new session opted out of cron guarding: roll back our own pending jobs and
                // exit without pausing anything in the new session. Keep the old session id so
                // rollbackPendingAndExit still recognizes the session change.
                return rollbackPendingAndExit()
            }
            guardSessionID = freshState.sessionId
            guardEntryGuardEnabled = stateGuardEnabled
        }
        if guardEntryGuardEnabled == false { return true }
        var lines: [String] = []
        // Hermes is optional: a missing jobs.json means there is no cron integration to guard.
        if fm.fileExists(atPath: env.jobsFile.path) {
            if let jobs = JobStore.loadJobsChecked(env) {
                if let protect = JobStore.loadProtectChecked(env) {
                    let pendingIds = Set(guardPendingJobs.map { $0.id })
                    // Any enabled, unprotected job must be paused while game mode is on — including
                    // one that the user re-enabled manually after the guard already paused it.
                    // Cron jobs whose id collides with the provider-hook prefix are skipped: they
                    // are ambiguous and must never be paused via the wrong backend.
                    let targets = jobs.filter { job in
                        job.enabled && !ProviderHook.isProviderJob(job.id)
                            && !JobStore.isProtected(job, protect) && !pendingIds.contains(job.id)
                    }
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
                } else {
                    lines.append("guard: protect file unreadable; will retry")
                }
            } else {
                lines.append("guard: jobs.json unreadable; will retry")
            }
        }
        // Merge all guard-pending jobs into the state under the op lock so `off` restores them —
        // whether they were paused in this pass or in an earlier one before a new `on` reset state.
        if !guardPendingJobs.isEmpty {
            let base = JobStore.loadState(env) ?? freshState
            _ = mergeGuardPending(into: base, lines: &lines)
        }
        if !lines.isEmpty { appendAction(lines) }
        return false
    }
    /// Appends `guardPendingJobs` to `state` (dedupe by id) and saves it. Clears the pending list
    /// on success; keeps it (for the next pass) when the state write failed.
    @discardableResult
    private func mergeGuardPending(into state: GameState, lines: inout [String]) -> Bool {
        guard !guardPendingJobs.isEmpty else { return true }
        var fresh = state
        var existing = Set(fresh.pausedJobs.map { $0.id })
        var added = 0
        for pj in guardPendingJobs where !existing.contains(pj.id) {
            fresh.pausedJobs.append(pj)
            existing.insert(pj.id)
            added += 1
        }
        guard added > 0 else {
            guardPendingJobs = []
            return true
        }
        if JobStore.saveState(env, fresh) {
            guardPendingJobs = []
            return true
        }
        lines.append("guard: could not save state; will retry")
        return false
    }
    /// Resume any guard-pending jobs before exiting. Caller holds the op lock. State is re-read
    /// here so a new `on` that started while we waited keeps the guard alive. Only jobs that are
    /// still disabled are resumed (a job the user re-enabled is left alone). If a resume fails,
    /// hand the jobs to the restore queue; if even that fails keep them pending and retry (false).
    private func rollbackPendingAndExit() -> Bool {
        if let state = JobStore.loadState(env), state.on {
            let stateGuardEnabled = state.guardEnabled ?? true
            let sessionChanged = guardSessionID != nil && state.sessionId != guardSessionID
            if sessionChanged && !stateGuardEnabled {
                // New session disabled the guard: resume our own pending jobs (if they are still
                // disabled) and exit, never merging them into the new session's state.
                guardSessionID = state.sessionId
                guardEntryGuardEnabled = false
                return resumePendingAndExit()
            }
            if guardSessionID == nil || sessionChanged {
                guardSessionID = state.sessionId
                guardEntryGuardEnabled = stateGuardEnabled
            }
            if guardEntryGuardEnabled == false {
                // This session was entered with cron guarding disabled: nothing to guard.
                return true
            }
            // A new `on` started while we were waiting: keep guarding and merge instead of exiting.
            var lines: [String] = []
            _ = mergeGuardPending(into: state, lines: &lines)
            if !lines.isEmpty { appendAction(lines) }
            return false
        }
        return resumePendingAndExit()
    }
    /// Resume guard-pending jobs that are still disabled and exit (or keep them pending for a
    /// retry when the resume queue cannot be written).
    private func resumePendingAndExit() -> Bool {
        guard !guardPendingJobs.isEmpty else { return true }
        var lines: [String] = []
        let pending = guardPendingJobs
        guardPendingJobs = []
        let jobs = JobStore.loadJobsChecked(env)
        var toResume: [PausedJob] = []
        var skipped = 0
        for pj in pending {
            if !ProviderHook.isProviderJob(pj.id), let jobs {
                if let job = jobs.first(where: { $0.id == pj.id }) {
                    if job.enabled {
                        skipped += 1 // user re-enabled it: do not touch
                        continue
                    }
                } else {
                    skipped += 1 // job no longer exists: nothing to resume
                    continue
                }
            }
            toResume.append(pj)
        }
        let failed = resumeCandidates(toResume) { msg in lines.append("guard: \(msg)") }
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
        lines.append("guard: game mode off; resumed \(toResume.count - failed.count) job(s)")
        if skipped > 0 { lines.append("guard: skipped \(skipped) job(s) already re-enabled or removed") }
        appendAction(lines)
        return true
    }
}
