import Foundation
import Darwin

// MARK: - Restore worker: staggered, sleep-aware resume queue

extension GameEngine {
    static let sleepGapThreshold: Double = 90
    static let maxResumeAttempts = 6
    /// Acquire the operation lock only for file critical sections. A busy lock is retried without
    /// holding it, so slow gateway, colima, and Hermes work never blocks turn on/off.
    func withRestoreOpLock<T>(_ body: () -> T) -> T {
        while true {
            if let lock = FileLock(path: env.opLockFile), lock.lockNonBlocking() {
                defer { lock.release() }
                return body()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    /// Re-stagger every remaining job after a sleep gap: due = now + base * (i + 1), attempts reset.
    static func applyWakeRestagger(_ queue: inout RestoreQueue, now: Double, staggerBase: Int) {
        let sorted = queue.pending.sorted { $0.order < $1.order }
        queue.pending = sorted.enumerated().map { index, job in
            var copy = job
            copy.due = now + Double(staggerBase * (index + 1))
            copy.attempts = 0
            return copy
        }
    }
    /// Process one job whose due time has passed. Returns the updated job, or nil when it leaves the queue.
    func workerHandleDueJob(_ job: QueueJob, jobs: [JobInfo], now: Double) -> QueueJob? {
        if let providerID = ProviderHook.providerID(from: job.id) {
            if ProviderHook.resume(id: providerID, env: env) {
                JobStore.queueLog(env, "resume \(job.name) ok")
                return nil
            }
            return workerResumeFailed(job, name: job.name, now: now,
                                      manual: "custom provider hook in game-mode-agents.json")
        }
        guard let current = jobs.first(where: { $0.id == job.id }) else {
            JobStore.queueLog(env, "skip  \(job.name) (no longer exists)")
            return nil
        }
        if current.enabled {
            JobStore.queueLog(env, "skip  \(current.name) (already active)")
            return nil
        }
        if ProcessRunner.resumeJob(env: env, id: job.id) {
            JobStore.queueLog(env, "resume \(current.name) ok")
            return nil
        }
        return workerResumeFailed(job, name: current.name, now: now,
                                  manual: "hermes cron resume \(job.id)")
    }
    func workerResumeFailed(_ job: QueueJob, name: String, now: Double, manual: String) -> QueueJob? {
        var updated = job
        updated.attempts += 1
        if updated.attempts >= Self.maxResumeAttempts {
            if updated.parks >= 1 {
                JobStore.queueLog(env, "resume \(name) permanently failed; removed from queue (resume it manually: \(manual))")
                DistributedNotificationCenter.default().postNotificationName(
                    .gameConsoleRestoreFailed, object: nil,
                    userInfo: ["id": job.id, "name": name],
                    deliverImmediately: true
                )
                return nil
            }
            JobStore.queueLog(env, "resume \(name) failed \(updated.attempts) times; parked for an hour")
            updated.due = now + 3600
            updated.attempts = 0
            updated.parks += 1
        } else {
            JobStore.queueLog(env, "resume \(name) failed; retry \(updated.attempts)/\(Self.maxResumeAttempts)")
            updated.due = now + 30
        }
        return updated
    }
    /// Long-running queue worker (launched as `game-mode --restore-worker`).
    public func runRestoreWorker() -> Int32 {
        ensureStateDir()
        guard let lock = FileLock(path: env.workerLockFile) else { return 0 }
        // A quick retry avoids losing the worker to a momentary probe/lock race.
        var acquired = false
        for _ in 0..<4 {
            if lock.lockNonBlocking() { acquired = true; break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        guard acquired else { return 0 }
        lock.writePID(String(getpid()))
        defer { lock.release() }
        let fm = FileManager.default
        JobStore.queueLog(env, "worker start")
        while true {
            // Only a readable state with on == true means game mode was re-enabled.
            let snapshot = withRestoreOpLock { () -> (GameState?, Bool, RestoreQueue?) in
                let state = JobStore.loadState(env)
                let exists = fm.fileExists(atPath: env.queueFile.path)
                let queue = exists ? JobStore.loadQueue(env) : nil
                if let state, state.on {
                    JobStore.deleteFile(env.queueFile)
                }
                return (state, exists, queue)
            }
            if let state = snapshot.0, state.on {
                JobStore.queueLog(env, "game mode re-enabled; dropping the restore queue")
                return 0
            }
            guard snapshot.1 else { return 0 }
            guard var queue = snapshot.2 else {
                withRestoreOpLock {
                    JobStore.deleteFile(env.queueBadFile)
                    try? fm.moveItem(at: env.queueFile, to: env.queueBadFile)
                }
                JobStore.queueLog(env, "queue unreadable; moved to game-mode-restore.bad")
                return 0
            }
            let loopNow = Date().timeIntervalSince1970
            let gap = loopNow - queue.lastTick
            if gap > Self.sleepGapThreshold {
                let count = queue.pending.count
                Self.applyWakeRestagger(&queue, now: loopNow, staggerBase: staggerBase())
                JobStore.queueLog(env, "wake detected (gap \(Int(gap))s); re-staggered \(count) job(s)")
            }
            if queue.gatewayPending {
                switch HermesGateway.resume(env) {
                case .resumed:
                    queue.gatewayPending = false
                    JobStore.queueLog(env, "resume Hermes gateway (launchd) ok")
                case .alreadyRunning:
                    queue.gatewayPending = false
                    JobStore.queueLog(env, "skip  Hermes gateway (already running)")
                case .notManaged:
                    queue.gatewayPending = false
                    JobStore.queueLog(env, "warn  Hermes gateway service not found; dropping gateway from queue")
                case .failed:
                    JobStore.queueLog(env, "Hermes gateway: not up yet, retrying next tick")
                }
            }
            if queue.colimaPending {
                if env.colimaBin != nil {
                    if (ProcessRunner.colimaStatus(env) ?? 1) != 0 {
                        JobStore.queueLog(env, "colima: starting")
                        _ = ProcessRunner.colimaStart(env)
                    }
                    if ProcessRunner.colimaStatus(env) == 0 {
                        queue.colimaPending = false
                        JobStore.queueLog(env, "colima: up")
                    } else {
                        JobStore.queueLog(env, "colima: not up yet, retrying next tick")
                    }
                } else {
                    queue.colimaPending = false
                    JobStore.queueLog(env, "warn  colima not installed; dropping colima from queue")
                }
            }
            // Fresh timestamps after blocking work (colima start can take minutes): a slow tick is
            // not a system sleep and must not re-stagger the queue or reset retry attempts.
            let jobs = JobStore.loadJobsChecked(env)
            let dueNow = Date().timeIntervalSince1970
            let dueJobs = queue.pending.filter { $0.due <= dueNow }.sorted { $0.order < $1.order }
            var remaining = queue.pending.filter { $0.due > dueNow }
            for job in dueJobs {
                if ProviderHook.isProviderJob(job.id) {
                    if let updated = workerHandleDueJob(job, jobs: [], now: Date().timeIntervalSince1970) {
                        remaining.append(updated)
                    }
                } else if let jobs {
                    if let updated = workerHandleDueJob(job, jobs: jobs, now: Date().timeIntervalSince1970) {
                        remaining.append(updated)
                    }
                } else {
                    remaining.append(job)
                }
            }
            if jobs == nil { JobStore.queueLog(env, "jobs.json unreadable; retrying") }
            remaining.sort { $0.order < $1.order }
            queue.pending = remaining
            queue.lastTick = Date().timeIntervalSince1970
            if queue.pending.isEmpty && !queue.colimaPending && !queue.gatewayPending {
                withRestoreOpLock { JobStore.deleteFile(env.queueFile) }
                JobStore.queueLog(env, "queue complete")
                return 0
            }
            if !withRestoreOpLock({ JobStore.saveQueue(env, queue) }) {
                JobStore.queueLog(env, "could not save restore queue; retrying")
            }
            let t = Date().timeIntervalSince1970
            var sleepTime = 15.0
            if let nextDue = queue.pending.map({ $0.due }).min() {
                sleepTime = min(15.0, max(0.5, nextDue - t))
            }
            Thread.sleep(forTimeInterval: sleepTime)
        }
    }
}
