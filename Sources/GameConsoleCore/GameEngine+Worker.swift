import Foundation
import Darwin

// MARK: - Restore worker: staggered, sleep-aware resume queue

extension GameEngine {
    static let sleepGapThreshold: Double = 90
    static let maxResumeAttempts = 6
    /// Acquire the operation lock only for file critical sections. A busy lock is retried without
    /// holding it, so slow gateway, colima, and Hermes work never blocks turn on/off. A permanent
    /// error (op.lock is a directory, permission denied, ...) is logged and returns nil so the
    /// worker exits non-zero while keeping the restore queue intact.
    func withRestoreOpLock<T>(_ body: () -> T) -> T? {
        while true {
            let opened = FileLock.openLockState(path: env.opLockFile)
            guard let lock = opened.lock else {
                JobStore.queueLog(env, "cannot open operation lock \(env.opLockFile.path): \(String(cString: strerror(opened.errno))); exiting")
                return nil
            }
            switch lock.lockNonBlockingState() {
            case .acquired:
                defer { lock.release() }
                return body()
            case .busy:
                lock.release()
                Thread.sleep(forTimeInterval: 0.05)
            case .error:
                let err = errno
                JobStore.queueLog(env, "operation lock error on \(env.opLockFile.path): \(String(cString: strerror(err))); exiting")
                lock.release()
                return nil
            }
        }
    }
    /// Re-stagger every remaining job after a sleep gap: due = now + base * (i + 1), attempts reset.
    static func applyWakeRestagger(_ queue: inout RestoreQueue, now: Double, staggerBase: Int) {
        let sorted = queue.pending.sorted { $0.order < $1.order }
        queue.pending = sorted.enumerated().map { index, job in
            var copy = job
            copy.due = now + GameEngine.staggerOffset(base: staggerBase, index: index)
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
                                      manual: UserCopy.manualResumeHint(jobID: job.id))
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
                                  manual: UserCopy.manualResumeHint(jobID: job.id))
    }
    func workerResumeFailed(_ job: QueueJob, name: String, now: Double, manual: String) -> QueueJob? {
        var updated = job
        updated.attempts += 1
        if updated.attempts >= Self.maxResumeAttempts {
            if updated.parks >= 1 {
                JobStore.queueLog(env, "resume \(name) (\(job.id)) permanently failed; removed from queue (resume it manually: \(manual))")
                // The job is no longer in the restore queue, so `off --now` cannot bring it back:
                // the notice carries the job id and the working manual recovery entry instead.
                let notice = ScheduledTaskRestoreFailure(id: job.id, name: name, manual: manual)
                DistributedNotificationCenter.default().postNotificationName(
                    .gameConsoleRestoreFailed, object: nil,
                    userInfo: notice.userInfo,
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
    /// Outcome of merging one worker tick into the queue currently on disk.
    enum WorkerCommit {
        case saved(RestoreQueue)
        case completed
        case deleteFailed(RestoreQueue)
        case saveFailed(RestoreQueue)
        case stateOn
        case stateOnQueueKept
        case queueMissing
        case queueUnreadable(moved: URL?)
        case queueIOError(String)
    }
    /// Merges this tick's delta (removed/updated jobs, cleared colima/gateway flags) into the
    /// queue currently on disk while holding the op lock, so items appended by the guard during
    /// the worker's lock-free slow steps (colima, gateway, resume) are preserved instead of being
    /// overwritten by a stale snapshot.
    func commitWorkerTick(snapshot: RestoreQueue, removed: Set<String>, updated: [String: QueueJob],
                          clearedColima: Bool, clearedGateway: Bool) -> WorkerCommit {
        let fm = FileManager.default
        if let state = JobStore.loadState(env), state.on {
            return JobStore.deleteFile(env.queueFile) ? .stateOn : .stateOnQueueKept
        }
        guard fm.fileExists(atPath: env.queueFile.path) else { return .queueMissing }
        let current: RestoreQueue
        switch JobStore.loadQueueOutcome(env) {
        case .ok(let q):
            current = q
        case .missing:
            return .queueMissing
        case .corrupt:
            return .queueUnreadable(moved: moveToBad(env.queueFile))
        case .ioError(let why):
            return .queueIOError(why)
        }
        let snapshotIDs = Set(snapshot.pending.map { $0.id })
        var merged: [QueueJob] = []
        var seen = Set<String>()
        for job in current.pending.sorted(by: { $0.order < $1.order }) {
            if snapshotIDs.contains(job.id) && removed.contains(job.id) { continue }
            let record: QueueJob
            if snapshotIDs.contains(job.id), let upd = updated[job.id] {
                record = upd
            } else {
                record = job
            }
            if seen.insert(record.id).inserted { merged.append(record) }
        }
        let newColima = current.colimaPending && !(clearedColima && snapshot.colimaPending)
        let newGateway = current.gatewayPending && !(clearedGateway && snapshot.gatewayPending)
        let stamp = Date().timeIntervalSince1970
        if merged.isEmpty && !newColima && !newGateway {
            if JobStore.deleteFile(env.queueFile) { return .completed }
            let empty = RestoreQueue(version: 2, started: current.started, lastTick: stamp,
                                     colimaPending: newColima, pending: [], gatewayPending: newGateway)
            return .deleteFailed(empty)
        }
        let newQueue = RestoreQueue(version: 2, started: current.started, lastTick: stamp,
                                    colimaPending: newColima, pending: merged,
                                    gatewayPending: newGateway)
        if JobStore.saveQueue(env, newQueue) { return .saved(newQueue) }
        return .saveFailed(newQueue)
    }
    // MARK: - Worker stop request (SIGTERM handler for the real worker process)
    private static let workerStopLock = NSLock()
    private static var workerStopFlag = false
    static func requestWorkerStop() {
        workerStopLock.lock()
        workerStopFlag = true
        workerStopLock.unlock()
    }
    static func workerStopRequested() -> Bool {
        workerStopLock.lock()
        defer { workerStopLock.unlock() }
        return workerStopFlag
    }
    static func clearWorkerStopRequest() {
        workerStopLock.lock()
        workerStopFlag = false
        workerStopLock.unlock()
    }
    /// Sleep up to `seconds` but wake early (bounded by 50 ms slices) when a stop was requested.
    static func workerSleep(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !workerStopRequested() {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return }
            Thread.sleep(forTimeInterval: min(0.05, left))
        }
    }
    /// Long-running queue worker (launched as `game-mode --restore-worker`).
    public func runRestoreWorker() -> Int32 {
        ensureStateDir()
        let openedWorker = FileLock.openLockState(path: env.workerLockFile)
        guard let lock = openedWorker.lock else {
            JobStore.queueLog(env, "cannot open worker lock \(env.workerLockFile.path): \(String(cString: strerror(openedWorker.errno))); exiting")
            return 1
        }
        // A quick retry avoids losing the worker to a momentary probe/lock race.
        var acquired = false
        for _ in 0..<4 {
            switch lock.lockNonBlockingState() {
            case .acquired:
                acquired = true
            case .busy:
                Thread.sleep(forTimeInterval: 0.25)
            case .error:
                let err = errno
                JobStore.queueLog(env, "worker lock error on \(env.workerLockFile.path): \(String(cString: strerror(err))); exiting")
                lock.release()
                return 1
            }
            if acquired { break }
        }
        guard acquired else { return 0 }
        guard lock.writePID(String(getpid())) else {
            JobStore.queueLog(env, "could not write worker pid; exiting")
            return 1
        }
        defer { lock.release() }
        Self.clearWorkerStopRequest()
        var signalSources: [DispatchSourceSignal] = []
        if ProcessInfo.processInfo.arguments.contains("--restore-worker") {
            for sig in [SIGTERM, SIGINT] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                source.setEventHandler {
                    Self.requestWorkerStop()
                    _ = ProcessRunner.cancelActiveSyncChildren(grace: 0.5)
                }
                source.resume()
                signalSources.append(source)
            }
        }
        defer { signalSources.forEach { $0.cancel() } }
        let fm = FileManager.default
        JobStore.queueLog(env, "worker start")
        // In-memory delta that has not reached disk yet (save failure). Kept across retries and
        // flushed before exiting so a succeeded hook is never re-run by `on`/flush.
        var pendingRemoved: Set<String> = []
        var pendingUpdated: [String: QueueJob] = [:]
        var pendingClearedColima = false
        var pendingClearedGateway = false
        var pendingSnapshotIDs: Set<String> = []
        var pendingDeltaActive = false

        func clearPendingDelta() {
            pendingRemoved.removeAll()
            pendingUpdated.removeAll()
            pendingClearedColima = false
            pendingClearedGateway = false
            pendingSnapshotIDs.removeAll()
            pendingDeltaActive = false
        }
        func applyPendingDelta(to q: inout RestoreQueue) {
            guard pendingDeltaActive else { return }
            if !pendingRemoved.isEmpty {
                q.pending.removeAll { pendingRemoved.contains($0.id) }
            }
            if !pendingUpdated.isEmpty {
                q.pending = q.pending.map { pendingUpdated[$0.id] ?? $0 }
            }
            if pendingClearedColima { q.colimaPending = false }
            if pendingClearedGateway { q.gatewayPending = false }
        }
        func deltaSnapshot(_ base: RestoreQueue) -> RestoreQueue {
            RestoreQueue(
                version: 2, started: base.started, lastTick: base.lastTick,
                colimaPending: pendingClearedColima,
                pending: pendingSnapshotIDs.map { QueueJob(id: $0, name: "", order: 0, due: 0, attempts: 0) },
                gatewayPending: pendingClearedGateway
            )
        }
        /// Merge the in-memory delta into the queue on disk under the op lock. Nil = permanent
        /// op lock error (caller exits non-zero keeping the queue).
        func commitPendingDelta(_ base: RestoreQueue, bypassOpLock: Bool = false) -> WorkerCommit? {
            let snapshot = deltaSnapshot(base)
            if bypassOpLock {
                // Exit flush during a stop handshake: turnOn/flush hold the op lock while they
                // wait for our role lock, so waiting for it would deadlock. The merge+write is
                // atomic and the parent only re-reads the queue after we release the role lock.
                return commitWorkerTick(snapshot: snapshot, removed: pendingRemoved, updated: pendingUpdated,
                                        clearedColima: pendingClearedColima, clearedGateway: pendingClearedGateway)
            }
            return withRestoreOpLock {
                commitWorkerTick(snapshot: snapshot, removed: pendingRemoved, updated: pendingUpdated,
                                 clearedColima: pendingClearedColima, clearedGateway: pendingClearedGateway)
            }
        }
        func commitWithRetry(_ base: RestoreQueue, attempts: Int = 3) -> WorkerCommit? {
            var last: WorkerCommit?
            for attempt in 0..<max(1, attempts) {
                guard let outcome = commitPendingDelta(base) else { return nil }
                last = outcome
                switch outcome {
                case .saveFailed:
                    if attempt + 1 < attempts { Thread.sleep(forTimeInterval: 0.05) }
                default:
                    return outcome
                }
            }
            return last
        }
        func logTerminal(_ outcome: WorkerCommit) -> Int32? {
            switch outcome {
            case .stateOn:
                JobStore.queueLog(env, "game mode re-enabled; dropping the restore queue")
                return 0
            case .stateOnQueueKept:
                JobStore.queueLog(env, "game mode re-enabled; could not remove the restore queue")
                return 0
            case .queueMissing:
                return 0
            case .queueUnreadable(let moved):
                if let moved {
                    JobStore.queueLog(env, "queue unreadable; moved to \(moved.path)")
                } else {
                    JobStore.queueLog(env, "queue unreadable; could not move it to game-mode-restore.bad")
                }
                return 0
            case .queueIOError(let why):
                JobStore.queueLog(env, "could not read restore queue \(env.queueFile.path): \(why)")
                return 1
            case .completed:
                JobStore.queueLog(env, "queue complete")
                return 0
            default:
                return nil
            }
        }
        func flushPendingDeltaBeforeExit(_ base: RestoreQueue) {
            guard pendingDeltaActive else { return }
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                guard let outcome = commitPendingDelta(base, bypassOpLock: true) else { return }
                switch outcome {
                case .saved, .completed, .stateOn, .stateOnQueueKept, .queueMissing, .queueUnreadable, .queueIOError, .deleteFailed:
                    clearPendingDelta()
                    return
                case .saveFailed:
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            JobStore.queueLog(env, "could not save restore queue before exit")
        }
        var jobsBackoff: TimeInterval = 1
        var lastJobsUnreadableLog: TimeInterval = 0
        while true {
            if Self.workerStopRequested() { return 0 }
            // Only a readable state with on == true means game mode was re-enabled.
            typealias Snapshot = (state: GameState?, stateNote: String?, stateError: String?,
                                  queueExists: Bool, queueOutcome: JobStore.LoadOutcome<RestoreQueue>?, dropped: Bool)
            guard let snapshot: Snapshot = withRestoreOpLock({ () -> Snapshot in
                var state: GameState? = nil
                var stateNote: String? = nil
                var stateError: String? = nil
                switch JobStore.loadStateOutcome(env) {
                case .ok(let s):
                    state = s
                case .missing:
                    break
                case .corrupt:
                    if let moved = moveToBad(env.stateFile, badBase: env.stateBadFile) {
                        stateNote = "state file unreadable; moved to \(moved.path)"
                    } else {
                        stateNote = "state file unreadable; could not move it aside"
                    }
                case .ioError(let why):
                    stateError = "could not read state file \(env.stateFile.path): \(why); waiting"
                }
                let exists = fm.fileExists(atPath: env.queueFile.path)
                let queueOutcome: JobStore.LoadOutcome<RestoreQueue>? = exists ? JobStore.loadQueueOutcome(env) : nil
                var dropped = true
                if let state, state.on {
                    dropped = JobStore.deleteFile(env.queueFile)
                }
                return (state, stateNote, stateError, exists, queueOutcome, dropped)
            }) else { return 1 }
            if let note = snapshot.stateNote { JobStore.queueLog(env, note) }
            if let stateError = snapshot.stateError {
                JobStore.queueLog(env, stateError)
                return 1
            }
            if let state = snapshot.state, state.on {
                if snapshot.dropped {
                    JobStore.queueLog(env, "game mode re-enabled; dropping the restore queue")
                } else {
                    JobStore.queueLog(env, "game mode re-enabled; could not remove the restore queue")
                }
                return 0
            }
            guard snapshot.queueExists else { return 0 }
            var queue: RestoreQueue
            switch snapshot.queueOutcome {
            case .some(.ok(let q)):
                queue = q
            case .some(.corrupt):
                let movedBox = LockedArray<URL?>(repeating: nil, count: 1)
                let lockOK: Bool = withRestoreOpLock { () -> Bool in
                    movedBox.set(0, moveToBad(env.queueFile))
                    return true
                } ?? false
                guard lockOK else { return 1 }
                if let moved = movedBox.values[0] {
                    JobStore.queueLog(env, "queue unreadable; moved to \(moved.path)")
                } else {
                    JobStore.queueLog(env, "queue unreadable; could not move it to game-mode-restore.bad")
                }
                return 0
            case .some(.ioError(let why)):
                JobStore.queueLog(env, "could not read restore queue \(env.queueFile.path): \(why); keeping it")
                return 1
            case .some(.missing), .none:
                return 0
            }
            // Apply any delta that is still in memory (a previous save failed) so this tick does
            // not re-run a hook that already succeeded.
            applyPendingDelta(to: &queue)
            let snapshotQueue = queue
            pendingSnapshotIDs.formUnion(queue.pending.map { $0.id })
            let loopNow = Date().timeIntervalSince1970
            let gap = loopNow - queue.lastTick
            if gap > Self.sleepGapThreshold {
                let count = queue.pending.count
                Self.applyWakeRestagger(&queue, now: loopNow, staggerBase: staggerBase())
                // Record every restaggered job in this tick's delta. commitWorkerTick re-applies
                // only `updated` entries onto the on-disk rows, so without this the merge keeps
                // the stale overdue due/attempts and the next tick resumes jobs immediately.
                for job in queue.pending { pendingUpdated[job.id] = job }
                if count > 0 { pendingDeltaActive = true }
                JobStore.queueLog(env, "wake detected (gap \(Int(gap))s); re-staggered \(count) job(s)")
            }
            if queue.gatewayPending {
                switch HermesGateway.resume(env) {
                case .resumed:
                    queue.gatewayPending = false
                    pendingClearedGateway = true
                    pendingDeltaActive = true
                    JobStore.queueLog(env, "resume Hermes gateway (launchd) ok")
                case .alreadyRunning:
                    queue.gatewayPending = false
                    pendingClearedGateway = true
                    pendingDeltaActive = true
                    JobStore.queueLog(env, "skip  Hermes gateway (already running)")
                case .notManaged:
                    queue.gatewayPending = false
                    pendingClearedGateway = true
                    pendingDeltaActive = true
                    JobStore.queueLog(env, "warn  Hermes gateway service not found; dropping gateway from queue")
                case .failed:
                    JobStore.queueLog(env, "Hermes gateway: not up yet, retrying next tick")
                }
            }
            if queue.colimaPending {
                switch ProcessRunner.colimaState(env) {
                case .notInstalled:
                    queue.colimaPending = false
                    pendingClearedColima = true
                    pendingDeltaActive = true
                    JobStore.queueLog(env, "warn  colima not installed; dropping colima from queue")
                case .running:
                    queue.colimaPending = false
                    pendingClearedColima = true
                    pendingDeltaActive = true
                    JobStore.queueLog(env, "colima: up")
                case .stopped:
                    JobStore.queueLog(env, "colima: starting")
                    _ = ProcessRunner.colimaStart(env)
                    switch ProcessRunner.colimaState(env) {
                    case .running:
                        queue.colimaPending = false
                        pendingClearedColima = true
                        pendingDeltaActive = true
                        JobStore.queueLog(env, "colima: up")
                    case .notInstalled:
                        queue.colimaPending = false
                        pendingClearedColima = true
                        pendingDeltaActive = true
                        JobStore.queueLog(env, "warn  colima not installed; dropping colima from queue")
                    case .stopped:
                        JobStore.queueLog(env, "colima: not up yet, retrying next tick")
                    case .unknown(let why):
                        JobStore.queueLog(env, "colima: status unknown (\(why)); retrying next tick")
                    }
                case .unknown(let why):
                    JobStore.queueLog(env, "colima: status unknown (\(why)); retrying next tick")
                }
            }
            // Fresh timestamps after blocking work (colima start can take minutes): a slow tick is
            // not a system sleep and must not re-stagger the queue or reset retry attempts.
            // Only read jobs.json when a cron job actually needs cron state; hooks never touch it.
            let needsJobs = queue.pending.contains { !ProviderHook.isProviderJob($0.id) }
            var jobs: [JobInfo] = []
            var jobsUnreadable = false
            if needsJobs {
                switch JobStore.loadJobsResult(env) {
                case .ok(let list):
                    jobs = list
                    jobsBackoff = 1
                case .missing, .corrupt, .ioError:
                    jobsUnreadable = true
                }
            }
            let dueNow = Date().timeIntervalSince1970
            var remaining: [QueueJob] = []
            var interrupted = false
            for job in queue.pending.sorted(by: { $0.order < $1.order }) {
                if job.due > dueNow {
                    remaining.append(job)
                    continue
                }
                if Self.workerStopRequested() {
                    remaining.append(job)
                    interrupted = true
                    break
                }
                let result: QueueJob?
                if ProviderHook.isProviderJob(job.id) {
                    result = workerHandleDueJob(job, jobs: [], now: Date().timeIntervalSince1970)
                } else if !jobsUnreadable {
                    result = workerHandleDueJob(job, jobs: jobs, now: Date().timeIntervalSince1970)
                } else {
                    result = job // cannot confirm: keep the job in the queue
                }
                if Self.workerStopRequested() {
                    // Interrupted while handling this item: leave it unresolved in the queue.
                    remaining.append(job)
                    interrupted = true
                    break
                }
                var changed = false
                if let next = result {
                    remaining.append(next)
                    if next != job {
                        pendingUpdated[next.id] = next
                        pendingSnapshotIDs.insert(job.id)
                        changed = true
                    }
                } else {
                    pendingRemoved.insert(job.id)
                    pendingSnapshotIDs.insert(job.id)
                    changed = true
                }
                if changed {
                    pendingDeltaActive = true
                    // Persist progress after every item so a stop or crash cannot make `on`
                    // treat an already-resumed hook as still paused.
                    guard let outcome = commitWithRetry(snapshotQueue, attempts: 3) else { return 1 }
                    if let code = logTerminal(outcome) { return code }
                    switch outcome {
                    case .saved(let merged):
                        clearPendingDelta()
                        queue = merged
                    case .saveFailed:
                        JobStore.queueLog(env, "could not save restore queue; retrying")
                    case .deleteFailed:
                        JobStore.queueLog(env, "could not remove restore queue; retrying")
                        interrupted = true
                    default:
                        break
                    }
                    if interrupted { break }
                }
            }
            var unreadableSleep: TimeInterval = 0
            if jobsUnreadable {
                let now = Date().timeIntervalSince1970
                if now - lastJobsUnreadableLog >= 60 {
                    JobStore.queueLog(env, "jobs.json unreadable; retrying (backoff \(Int(jobsBackoff))s)")
                    lastJobsUnreadableLog = now
                }
                unreadableSleep = jobsBackoff
                jobsBackoff = min(15, jobsBackoff * 2)
            } else if needsJobs {
                jobsBackoff = 1
            }
            remaining.sort { $0.order < $1.order }
            queue.pending = remaining
            queue.lastTick = Date().timeIntervalSince1970
            if Self.workerStopRequested() {
                flushPendingDeltaBeforeExit(snapshotQueue)
                return 0
            }
            guard let outcome = commitWithRetry(snapshotQueue, attempts: 3) else { return 1 }
            if let code = logTerminal(outcome) { return code }
            switch outcome {
            case .saved(let merged):
                clearPendingDelta()
                queue = merged
            case .saveFailed:
                JobStore.queueLog(env, "could not save restore queue; retrying")
            case .deleteFailed:
                JobStore.queueLog(env, "could not remove restore queue; retrying")
                Thread.sleep(forTimeInterval: 0.2)
                continue
            default:
                break
            }
            let t = Date().timeIntervalSince1970
            var sleepTime = 15.0
            if let nextDue = queue.pending.map({ $0.due }).min() {
                sleepTime = min(15.0, max(0.5, nextDue - t))
            }
            if pendingDeltaActive { sleepTime = min(sleepTime, 0.2) }
            if jobsUnreadable { sleepTime = max(sleepTime, unreadableSleep) }
            Self.workerSleep(sleepTime)
        }
    }
}
