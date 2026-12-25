import Foundation
import Darwin

public final class GameEngine {
    public let env: HermesEnv
    let selfExecutable: String
    /// Jobs paused by the guard that are not yet recorded in the state file (retried across
    /// lock contention / write failures instead of being dropped).
    var guardPendingJobs: [PausedJob] = []
    public init(env: HermesEnv = .current()) {
        self.env = env
        self.selfExecutable = Bundle.main.executablePath ?? CommandLine.arguments.first ?? "game-mode"
    }
    public init(env: HermesEnv, selfExecutable: String) {
        self.env = env
        self.selfExecutable = selfExecutable
    }
    // MARK: - Status
    /// Lightweight check for the closed-panel cadence: reads only game-mode.json.
    public func isGameModeOn() -> Bool {
        JobStore.loadState(env)?.on == true
    }
    public func status() -> StatusReport {
        let state = JobStore.loadState(env)
        let pending = JobStore.loadQueue(env)?.pending.count ?? 0
        let jobs = JobStore.loadJobs(env)
        let protect = JobStore.loadProtect(env)
        var allJobs = jobs
        if let state {
            for paused in state.pausedJobs where ProviderHook.isProviderJob(paused.id)
                && !allJobs.contains(where: { $0.id == paused.id }) {
                allJobs.append(JobInfo(id: paused.id, name: paused.name, enabled: false,
                                       state: "paused", scheduleDisplay: "custom hook"))
            }
        }
        return StatusReport(
            state: state,
            pending: pending,
            workerRunning: workerRunning(),
            jobs: allJobs,
            protectedIds: Set(protect.protectedIds),
            protectedNames: Set(protect.protectedNames)
        )
    }
    /// Launches the existing restore worker when a persisted queue has work, game mode is off,
    /// and no worker is alive (e.g. after a reboot/sign-out killed the worker). Reuses the same
    /// queue and single-instance worker lock; idempotent and cheap when no queue exists.
    @discardableResult
    public func rearmRestoreWorkerIfNeeded() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: env.queueFile.path),
              !fm.fileExists(atPath: env.stateFile.path),
              let queue = JobStore.loadQueue(env),
              !queue.pending.isEmpty || queue.colimaPending || queue.gatewayPending,
              !workerRunning() else { return false }
        return ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env) > 0
    }
    // MARK: - Turn on
    public func turnOn(dryRun: Bool = false, progress: ((ProgressStage) -> Void)? = nil) -> ActionResult {
        withOpLock(dryRun: dryRun) {
            progress?(.locking)
            let fm = FileManager.default
            let settings = SettingsStore.load(env)
            let catalog = AgentCatalog.load(env)
            let hookProviders = catalog.providers.filter { $0.isHook }
            var lines: [String] = []
            func log(_ line: String) { lines.append(line) }
            func finish(_ ok: Bool) -> ActionResult {
                appendAction(lines)
                return ActionResult(ok: ok, output: lines.joined(separator: "\n"))
            }
            if fm.fileExists(atPath: env.stateFile.path) {
                if let existing = JobStore.loadState(env), existing.on {
                    var out = ["game mode is already on (state: \(env.stateFile.path)). run \"game-mode off\" first."]
                    if !guardRunning(), settings.pauseCron, fm.fileExists(atPath: env.jobsFile.path) {
                        if dryRun {
                            out.append("plan  re-arm guard")
                        } else {
                            let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--guard"], env: env)
                            out.append(pid > 0 ? "guard was not running; re-armed" : "warn  guard was not running and could not be started")
                        }
                    }
                    return ActionResult(ok: true, output: out.joined(separator: "\n"))
                }
                if JobStore.loadState(env) == nil {
                    return ActionResult(ok: false, output: "error: state file is unreadable: \(env.stateFile.path). Run \"game-mode off\" to clear it.")
                }
                if !dryRun { JobStore.deleteFile(env.stateFile) }
            }
            // Hermes is optional: without cron/jobs.json (or with cron disabled in settings) the
            // console still unloads local models and stops colima. Only a present-but-unreadable
            // jobs file aborts the run.
            let cronFileExists = fm.fileExists(atPath: env.jobsFile.path)
            let hasHermesJobs = settings.pauseCron && cronFileExists
            let jobs: [JobInfo]
            let protect: ProtectList
            if hasHermesJobs {
                guard let loaded = JobStore.loadJobsChecked(env) else {
                    return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path); nothing changed.")
                }
                jobs = loaded
                guard let loadedProtect = JobStore.loadProtectChecked(env) else {
                    return ActionResult(ok: false, output: "error: protect file is unreadable: \(env.protectFile.path); nothing changed.")
                }
                protect = loadedProtect
            } else {
                jobs = []
                protect = ProtectList()
            }
            let protectedIds = Set(protect.protectedIds)
            let protectedNames = Set(protect.protectedNames)
            // Adopt a pending restore queue. The queue file is kept until the new state is
            // durable, so a failed or interrupted turn-on can never orphan those jobs.
            var adopted: [PausedJob] = []
            var adoptedColimaPending = false
            var adoptedGatewayPending = false
            var queueUnreadable = false
            let queueExists = fm.fileExists(atPath: env.queueFile.path)
            if queueExists {
                if let q = JobStore.loadQueue(env) {
                    adopted = dedupePaused(q.pending.sorted { $0.order < $1.order }
                        .map { PausedJob(id: $0.id, name: $0.name) })
                    adoptedColimaPending = q.colimaPending
                    adoptedGatewayPending = q.gatewayPending
                } else {
                    queueUnreadable = true
                }
            }
            if !dryRun && queueExists && !stopWorker(waitUpTo: 1.5) {
                log("warn  restore worker did not stop; state and queue left untouched")
                return finish(false)
            }
            if queueUnreadable && !dryRun {
                moveToBad(env.queueFile)
                log("warn  unreadable restore queue moved to \(env.queueBadFile.path)")
                queueUnreadable = false
            }
            let adoptedIds = Set(adopted.map { $0.id })
            let targets = jobs.filter { job in
                job.enabled
                    && !JobStore.isProtected(job, ids: protectedIds, names: protectedNames)
                    && !adoptedIds.contains(job.id)
            }
            let sampler = Sampler()
            let before = sampler.freeMemoryPercent()
            let beforeStr = before.map { "\($0)%" } ?? "unknown"
            if dryRun {
                log("mode: game mode on (dry run)")
                log("free memory before: \(beforeStr)")
                if let warning = catalog.warning { log("warn  \(warning)") }
                if !settings.pauseCron {
                    log("skip  Hermes cron disabled in settings")
                } else if !cronFileExists {
                    log("skip  Hermes cron not found (jobs.json absent)")
                }
                for job in targets { log("plan  pause \(job.name) (\(job.id))") }
                if settings.pauseCron {
                    for p in hookProviders where AgentCatalog.isAvailable(p, env: env) {
                        let id = ProviderHook.jobID(p.id)
                        if !adoptedIds.contains(id) && !protectedIds.contains(id) && !protectedNames.contains(p.name) {
                            log("plan  pause \(p.name) (\(id))")
                        }
                    }
                }
                if !adopted.isEmpty { log("plan  adopt \(adopted.count) pending restore job(s)") }
                if adoptedColimaPending { log("plan  keep colima restore pending") }
                if adoptedGatewayPending { log("plan  keep Hermes gateway restore pending") }
                if queueUnreadable { log("plan  move unreadable restore queue to .bad") }
                if settings.unloadModels {
                    let modelCount = ProcessTable.localModelProcesses().count
                    if modelCount > 0 { log("plan  unload \(modelCount) local model process(es)") }
                } else {
                    log("plan  skip model unload (disabled in settings)")
                }
                if settings.quitAgentApps {
                    let managedGateway = HermesGateway.isManaged(env)
                    if managedGateway && HermesGateway.isLoaded(env) {
                        log("plan  suspend Hermes gateway (launchd)")
                    }
                    let plan = AgentControl.quitPlan(
                        catalog.providers,
                        excludingProcessProviderIDs: managedGateway ? ["hermes"] : []
                    )
                    log(plan.isEmpty ? "plan  quit local agents: none running"
                        : "plan  quit local agents: \(plan.count) (\(plan.joined(separator: ", ")))")
                } else {
                    log("plan  skip local agent quit (disabled in settings)")
                }
                if settings.stopColima {
                    if ProcessRunner.colimaStatus(env) == 0 { log("plan  stop colima") }
                } else {
                    log("plan  skip colima stop (disabled in settings)")
                }
                log("(dry run: nothing changed)")
                return ActionResult(ok: true, output: lines.joined(separator: "\n"))
            }
            log("== game mode on ==")
            log("free memory before: \(beforeStr)")
            if let warning = catalog.warning { log("warn  \(warning)") }
            if !settings.pauseCron {
                log("skip  Hermes cron disabled in settings")
            } else if !cronFileExists {
                log("skip  Hermes cron not found (jobs.json absent)")
            }
            if !adopted.isEmpty {
                log("adopted \(adopted.count) pending restore job(s)")
            }
            var pausedOK: [PausedJob] = []
            if !targets.isEmpty {
                progress?(.pausingJobs)
                let results = pauseJobsConcurrently(targets)
                var anyFailure = false
                for (job, ok) in zip(targets, results) {
                    if ok {
                        log("pause \(job.name) (\(job.id))")
                        pausedOK.append(PausedJob(id: job.id, name: job.name))
                    } else {
                        log("error  could not pause \(job.name) (\(job.id))")
                        anyFailure = true
                    }
                }
                if anyFailure {
                    log("rollback: resuming the job(s) paused by this failed run")
                    rollbackResume(pausedOK, log: log)
                    rearmWorkerIfQueueExists(log: log)
                    return finish(false)
                }
            }
            if settings.pauseCron {
                for p in hookProviders where AgentCatalog.isAvailable(p, env: env) {
                    let id = ProviderHook.jobID(p.id)
                    if adoptedIds.contains(id) || protectedIds.contains(id) || protectedNames.contains(p.name) {
                        continue
                    }
                    progress?(.pausingJobs)
                    if ProviderHook.pause(p, env: env) {
                        log("pause \(p.name) (\(id))")
                        pausedOK.append(PausedJob(id: id, name: p.name))
                    } else {
                        log("warn  could not pause \(p.name) (\(id))")
                    }
                }
            }
            let pausedJobs = dedupePaused(adopted + pausedOK.filter { !adoptedIds.contains($0.id) })
            let since = nowISO()
            // Persist state as soon as jobs are paused: a later interruption (colima stop, Ctrl-C,
            // crash) still leaves every paused job tracked and restorable.
            progress?(.writingState)
            let interim = GameState(on: true, since: since, pausedJobs: pausedJobs,
                                    colimaStopped: false, freeBefore: before, freeAfter: nil,
                                    gatewaySuspended: adoptedGatewayPending)
            guard JobStore.saveState(env, interim) else {
                log("error  could not write state file; rolling back paused jobs")
                rollbackResume(pausedOK, log: log)
                rearmWorkerIfQueueExists(log: log)
                return finish(false)
            }
            if queueExists { JobStore.deleteFile(env.queueFile) }
            if hasHermesJobs {
                progress?(.startingGuard)
                let guardPID = ProcessRunner.spawnDetached(selfExecutable, args: ["--guard"], env: env)
                if guardPID <= 0 {
                    log("error  could not start guard process; state saved — run \"game-mode on\" again to re-arm the guard, or \"game-mode off\" to restore")
                    return finish(false)
                }
            }
            if settings.unloadModels {
                progress?(.unloadingModels)
                unloadLocalModels(log: log)
            } else {
                log("skip  model unload disabled in settings")
            }
            var gatewaySuspended = adoptedGatewayPending
            if settings.quitAgentApps {
                let managedGateway = HermesGateway.isManaged(env)
                if managedGateway && HermesGateway.isLoaded(env) {
                    gatewaySuspended = true
                    var marked = interim
                    marked.gatewaySuspended = true
                    _ = JobStore.saveState(env, marked)
                    progress?(.suspendingGateway)
                    switch HermesGateway.suspend(env) {
                    case .suspended:
                        log("suspend Hermes gateway (launchd)")
                    case .notRunning:
                        log("skip  Hermes gateway not running")
                    case .notManaged:
                        log("warn  Hermes gateway is not managed by launchd")
                    case .failed(let why):
                        log("warn  could not suspend Hermes gateway: \(why)")
                        if HermesGateway.isLoaded(env) {
                            gatewaySuspended = adoptedGatewayPending
                            marked.gatewaySuspended = adoptedGatewayPending
                            _ = JobStore.saveState(env, marked)
                        }
                    }
                }
                // Launcher-managed Hermes processes are handled above; killing them through
                // AgentControl would let launchd revive the gateway seconds later.
                AgentControl.quitLocalAgents(
                    catalog.providers, log: log,
                    excludingProcessProviderIDs: managedGateway ? ["hermes"] : []
                )
            } else {
                log("skip  local agent quit disabled in settings")
            }
            var colimaStopped = false
            if !settings.stopColima {
                if adoptedColimaPending {
                    if env.colimaBin != nil, (ProcessRunner.colimaStatus(env) ?? 1) != 0 {
                        colimaStopped = true
                        log("colima already stopped")
                    } else {
                        log("warn  colima stop disabled; dropping pending colima restore")
                    }
                } else {
                    log("skip  colima stop disabled in settings")
                }
            } else if env.colimaBin == nil {
                if adoptedColimaPending {
                    log("warn  colima not installed; dropping pending colima restore")
                } else {
                    log("warn  colima not installed; skipping VM stop")
                }
            } else if adoptedColimaPending {
                if ProcessRunner.colimaStatus(env) == 0 {
                    progress?(.stoppingColima)
                    if ProcessRunner.colimaStop(env) {
                        colimaStopped = true
                        log("colima stopped")
                    } else {
                        log("warn  colima stop failed; leaving it running")
                    }
                } else {
                    colimaStopped = true
                    log("colima already stopped")
                }
            } else if ProcessRunner.colimaStatus(env) == 0 {
                progress?(.stoppingColima)
                if ProcessRunner.colimaStop(env) {
                    colimaStopped = true
                    log("colima stopped")
                } else {
                    log("warn  colima stop failed; leaving it running")
                }
            } else {
                log("skip  colima not running")
            }
            let after = sampler.freeMemoryPercent()
            let finalState = GameState(on: true, since: since, pausedJobs: pausedJobs,
                                       colimaStopped: colimaStopped, freeBefore: before, freeAfter: after,
                                       gatewaySuspended: gatewaySuspended)
            if !JobStore.saveState(env, finalState) {
                log("warn  could not update state after the model/colima step")
            }
            log("state written: \(env.stateFile.path)")
            log("free memory after: \(after.map { "\($0)%" } ?? "unknown")")
            log("ready. launch the game; \"game-mode off\" when you are done.")
            return finish(true)
        }
    }
    // MARK: - Turn off
    public func turnOff(now: Bool, progress: ((ProgressStage) -> Void)? = nil) -> ActionResult {
        withOpLock {
            progress?(.locking)
            let fm = FileManager.default
            let settings = SettingsStore.load(env)
            let immediate = now || !settings.staggeredRestore
            var lines: [String] = []
            func log(_ line: String) { lines.append(line) }
            func finish(_ ok: Bool) -> ActionResult {
                appendAction(lines)
                return ActionResult(ok: ok, output: lines.joined(separator: "\n"))
            }
            if !fm.fileExists(atPath: env.stateFile.path) {
                if fm.fileExists(atPath: env.queueFile.path) {
                    if immediate { return flushQueue(progress: progress) }
                    if workerRunning() {
                        return ActionResult(ok: true, output: "game mode is not on; restore worker already running.")
                    }
                    let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
                    return ActionResult(ok: pid > 0,
                                        output: pid > 0 ? "game mode is not on; restore worker re-armed."
                                        : "game mode is not on; could not re-arm restore worker (use: game-mode off --now).")
                }
                return ActionResult(ok: true, output: "game mode is not on; nothing to restore.")
            }
            let loaded = JobStore.loadState(env)
            guard let state = loaded, state.on else {
                let unreadable = (loaded == nil)
                JobStore.deleteFile(env.stateFile)
                if unreadable {
                    appendAction(["warn  unreadable state file removed; check `hermes cron list`"])
                }
                let prefix = unreadable
                    ? "warn  state file was unreadable and has been removed; check `hermes cron list` for jobs it may have paused."
                    : "game mode is not on;"
                if fm.fileExists(atPath: env.queueFile.path) {
                    if immediate { return flushQueue(progress: progress) }
                    if workerRunning() {
                        return ActionResult(ok: true, output: "\(prefix)\nrestore worker already running.")
                    }
                    let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
                    let tail = pid > 0 ? "restore worker re-armed."
                        : "could not re-arm restore worker (use: game-mode off --now)."
                    return ActionResult(ok: pid > 0, output: "\(prefix)\n\(tail)")
                }
                return ActionResult(ok: true, output: unreadable ? prefix : "game mode is not on; nothing to restore.")
            }
            let jobs: [JobInfo]
            if fm.fileExists(atPath: env.jobsFile.path) {
                guard let loaded = JobStore.loadJobsChecked(env) else {
                    return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path); state kept — try again.")
                }
                jobs = loaded
            } else {
                jobs = []
            }
            log("== game mode off ==")
            var jobByID: [String: JobInfo] = [:]
            var orderIndex: [String: Int] = [:]
            for (index, job) in jobs.enumerated() {
                if jobByID[job.id] == nil {
                    jobByID[job.id] = job
                    orderIndex[job.id] = index
                }
            }
            var candidates: [PausedJob] = []
            for paused in state.pausedJobs {
                if ProviderHook.isProviderJob(paused.id) {
                    candidates.append(PausedJob(id: paused.id, name: paused.name))
                    continue
                }
                guard let job = jobByID[paused.id] else {
                    log("skip  \(paused.name) (no longer exists)")
                    continue
                }
                if job.enabled {
                    log("skip  \(job.name) (already active)")
                    continue
                }
                candidates.append(PausedJob(id: paused.id, name: job.name))
            }
            candidates.sort { (orderIndex[$0.id] ?? Int.max) < (orderIndex[$1.id] ?? Int.max) }
            candidates = dedupePaused(candidates)
            var colimaPending = false
            if state.colimaStopped {
                if let colimaBin = env.colimaBin {
                    if immediate {
                        progress?(.startingColima)
                        if ProcessRunner.spawnDetached(colimaBin, args: ["start"], env: env) > 0 {
                            log("colima starting in background (VM boot takes ~1 min)")
                        } else {
                            colimaPending = true
                            log("warn  could not start colima now; queued for retry")
                        }
                    } else {
                        colimaPending = true
                    }
                } else {
                    log("warn  colima missing; was it uninstalled?")
                }
            }
            guard stopWorker(waitUpTo: 1.5) else {
                log("warn  restore worker did not stop; state and queue left untouched")
                return finish(false)
            }
            var gatewayPending = false
            if state.gatewaySuspended {
                switch HermesGateway.resume(env) {
                case .resumed:
                    log("resume Hermes gateway (launchd)")
                case .alreadyRunning:
                    log("skip  Hermes gateway already running")
                case .notManaged:
                    log("warn  Hermes gateway service not found; dropping gateway restore")
                case .failed(let why):
                    gatewayPending = true
                    log("warn  could not resume Hermes gateway: \(why); queued for retry")
                }
            }
            if immediate {
                var failed: [PausedJob] = []
                if candidates.isEmpty {
                    log("no paused jobs left to restore")
                } else {
                    progress?(.resumingJobs)
                    failed = resumeCandidates(candidates, log: log)
                }
                if !failed.isEmpty {
                    let start = nowEpoch()
                    let base = staggerBase()
                    let pending = failed.enumerated().map { index, pj in
                        QueueJob(id: pj.id, name: pj.name, order: index,
                                 due: start + Double(base * (index + 1)), attempts: 0)
                    }
                    let queue = RestoreQueue(version: 2, started: start, lastTick: start,
                                             colimaPending: colimaPending, pending: pending,
                                             gatewayPending: gatewayPending)
                    if JobStore.saveQueue(env, queue) {
                        JobStore.deleteFile(env.stateFile)
                        let workerPID = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
                        log("warn  \(failed.count) job(s) could not resume now; queued for retry")
                        if workerPID <= 0 {
                            log("warn  could not start restore worker; run \"game-mode off --now\" to retry")
                        }
                        log("state cleared")
                        log("free memory now: \(freeMemoryString())")
                        return finish(true)
                    }
                    log("error  could not write the retry queue; state kept — try again")
                    return finish(false)
                }
                if colimaPending || gatewayPending {
                    let stamp = nowEpoch()
                    let queue = RestoreQueue(version: 2, started: stamp, lastTick: stamp,
                                             colimaPending: colimaPending, pending: [],
                                             gatewayPending: gatewayPending)
                    if JobStore.saveQueue(env, queue) {
                        JobStore.deleteFile(env.stateFile)
                        let workerPID = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
                        let pendingItems = [colimaPending ? "colima" : nil, gatewayPending ? "Hermes gateway" : nil]
                            .compactMap { $0 }.joined(separator: " + ")
                        log("warn  \(pendingItems) restore failed; queued for retry")
                        if workerPID <= 0 {
                            log("warn  could not start restore worker; run \"game-mode off --now\" to retry")
                        }
                        log("state cleared")
                        log("free memory now: \(freeMemoryString())")
                        return finish(true)
                    }
                    log("error  could not write the retry queue; state kept — try again")
                    return finish(false)
                }
                JobStore.deleteFile(env.queueFile)
                JobStore.deleteFile(env.stateFile)
                log("state cleared")
                log("free memory now: \(freeMemoryString())")
                return finish(true)
            }
            if candidates.isEmpty && !colimaPending && !gatewayPending {
                JobStore.deleteFile(env.queueFile)
                JobStore.deleteFile(env.stateFile)
                log("no paused jobs left to restore")
                log("state cleared")
                log("free memory now: \(freeMemoryString())")
                return finish(true)
            }
            let start = nowEpoch()
            let base = staggerBase()
            let pending = candidates.enumerated().map { index, pj in
                QueueJob(id: pj.id, name: pj.name, order: index,
                         due: start + Double(base * (index + 1)), attempts: 0)
            }
            let queue = RestoreQueue(version: 2, started: start, lastTick: start,
                                     colimaPending: colimaPending, pending: pending,
                                     gatewayPending: gatewayPending)
            ensureStateDir()
            guard JobStore.saveQueue(env, queue) else {
                log("error  could not write restore queue; state kept — try again")
                return finish(false)
            }
            let gatewaySuffix = state.gatewaySuspended ? ", gateway \(gatewayPending ? "queued" : "up")" : ""
            log("restore queue: \(pending.count) job(s), colima \(colimaPending ? "queued" : "already up")\(gatewaySuffix)")
            // Delete the state before arming the worker: the worker drops the queue if it sees state.
            JobStore.deleteFile(env.stateFile)
            let workerPID = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
            if workerPID > 0 {
                log("background worker armed (survives sleep; re-staggers after a wake-up)")
                log("(use \"game-mode off --now\" to resume everything instantly)")
            } else {
                log("warn  could not start restore worker; run \"game-mode off\" again to re-arm")
            }
            log("state cleared")
            log("free memory now: \(freeMemoryString())")
            return finish(true)
        }
    }
    // MARK: - Queue flush
    public func resumeQueueNow(progress: ((ProgressStage) -> Void)? = nil) -> ActionResult {
        withOpLock {
            flushQueue(progress: progress)
        }
    }
    /// Resume every queued job immediately. Caller must hold the op lock.
    func flushQueue(progress: ((ProgressStage) -> Void)? = nil) -> ActionResult {
        progress?(.flushingQueue)
        let fm = FileManager.default
        var lines: [String] = []
        func log(_ line: String) { lines.append(line) }
        func finish(_ ok: Bool) -> ActionResult {
            appendAction(lines)
            return ActionResult(ok: ok, output: lines.joined(separator: "\n"))
        }
        if !fm.fileExists(atPath: env.queueFile.path) {
            return ActionResult(ok: true, output: "no restore queue")
        }
        guard let queue = JobStore.loadQueue(env) else {
            moveToBad(env.queueFile)
            let message = "restore queue unreadable; moved to \(env.queueBadFile.path)"
            appendAction([message])
            return ActionResult(ok: true, output: message)
        }
        let jobs: [JobInfo]
        if fm.fileExists(atPath: env.jobsFile.path) {
            guard let loaded = JobStore.loadJobsChecked(env) else {
                return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path); restore queue kept — try again.")
            }
            jobs = loaded
        } else {
            jobs = []
        }
        guard stopWorker(waitUpTo: 1.5) else {
            log("warn  restore worker did not stop; queue left untouched")
            return finish(false)
        }
        var gatewayStillPending = false
        if queue.gatewayPending {
            switch HermesGateway.resume(env) {
            case .resumed:
                log("resume Hermes gateway (launchd)")
            case .alreadyRunning:
                log("skip  Hermes gateway already running")
            case .notManaged:
                log("warn  Hermes gateway service not found; dropping gateway restore")
            case .failed(let why):
                gatewayStillPending = true
                log("warn  could not resume Hermes gateway: \(why); will retry")
            }
        }
        var jobByID: [String: JobInfo] = [:]
        for job in jobs where jobByID[job.id] == nil {
            jobByID[job.id] = job
        }
        var toResume: [PausedJob] = []
        for queued in queue.pending.sorted(by: { $0.order < $1.order }) {
            if ProviderHook.isProviderJob(queued.id) {
                toResume.append(PausedJob(id: queued.id, name: queued.name))
                continue
            }
            guard let job = jobByID[queued.id] else {
                log("skip  \(queued.name) (no longer exists)")
                continue
            }
            if job.enabled {
                log("skip  \(job.name) (already active)")
                continue
            }
            toResume.append(PausedJob(id: queued.id, name: job.name))
        }
        var resumed = 0
        var failed: [PausedJob] = []
        if !toResume.isEmpty {
            progress?(.resumingJobs)
            let indexed = Array(toResume.enumerated()).map { ($0.offset, $0.element) }
            let results = LockedArray(repeating: false, count: toResume.count)
            concurrentForEach(indexed, maxConcurrency: 4) { i, pj in
                results.set(i, ProcessRunner.resumePaused(env: self.env, id: pj.id))
            }
            for (pj, ok) in zip(toResume, results.values) {
                if ok {
                    resumed += 1
                    log("resume \(pj.name) (\(pj.id))")
                } else {
                    log("warn  could not resume \(pj.name) (\(pj.id))")
                    failed.append(pj)
                }
            }
        }
        var colimaStillPending = false
        if queue.colimaPending {
            if let colimaBin = env.colimaBin {
                progress?(.startingColima)
                if ProcessRunner.spawnDetached(colimaBin, args: ["start"], env: env) > 0 {
                    log("colima starting in background (VM boot takes ~1 min)")
                } else {
                    log("warn  could not start colima in background")
                    colimaStillPending = true
                }
            } else {
                log("warn  colima not installed; dropping colima from queue")
            }
        }
        if !failed.isEmpty || colimaStillPending || gatewayStillPending {
            let start = nowEpoch()
            let base = staggerBase()
            let pending = failed.enumerated().map { index, pj in
                QueueJob(id: pj.id, name: pj.name, order: index,
                         due: start + Double(base * (index + 1)), attempts: 0)
            }
            let retry = RestoreQueue(version: 2, started: start, lastTick: start,
                                     colimaPending: colimaStillPending, pending: pending,
                                     gatewayPending: gatewayStillPending)
            if JobStore.saveQueue(env, retry) {
                let workerPID = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
                if !failed.isEmpty {
                    log("warn  \(failed.count) job(s) could not resume now; queued for retry")
                }
                if gatewayStillPending {
                    log("warn  Hermes gateway still down; queued for retry")
                }
                if workerPID <= 0 {
                    log("warn  could not start restore worker; run \"game-mode off --now\" to retry")
                }
                return finish(true)
            }
            log("error  could not write retry queue; existing queue kept")
            return ActionResult(ok: false, output: lines.joined(separator: "\n"))
        }
        JobStore.deleteFile(env.queueFile)
        log("restore queue cleared (\(resumed) resumed)")
        return finish(true)
    }
    // MARK: - Protection list
    /// Adds/removes a job from the protect list. Returns false when the op lock is busy or the
    /// file cannot be read/written (the caller surfaces that to the user).
    @discardableResult
    public func setProtected(jobID: String, name: String, protected: Bool) -> Bool {
        ensureStateDir()
        guard let lock = FileLock(path: env.opLockFile), lock.lockExclusive(timeout: 10) else { return false }
        defer { lock.release() }
        guard var list = JobStore.loadProtectChecked(env) else { return false }
        if protected {
            if !list.protectedIds.contains(jobID) { list.protectedIds.append(jobID) }
            if !name.isEmpty && !list.protectedNames.contains(name) { list.protectedNames.append(name) }
        } else {
            list.protectedIds.removeAll { $0 == jobID }
            if !name.isEmpty {
                // Only drop the name shield when no other job shares it.
                let shared = JobStore.loadJobs(env).contains { $0.id != jobID && $0.name == name }
                if !shared { list.protectedNames.removeAll { $0 == name } }
            }
        }
        return JobStore.saveProtect(env, list)
    }
    // MARK: - Process termination
    public static func terminate(pid: Int32) -> Bool {
        guard pid > 1, pid != getpid() else { return false }
        return kill(pid, SIGTERM) == 0
    }
    /// Terminate only if the pid still belongs to the expected executable (guards against pid reuse).
    public static func terminate(pid: Int32, expectedPath: String) -> Bool {
        guard pid > 1, pid != getpid(), !expectedPath.isEmpty else { return false }
        guard ProcessTable.path(of: pid) == expectedPath else { return false }
        return kill(pid, SIGTERM) == 0
    }
    // MARK: - Internal helpers
    func ensureStateDir() {
        ensureDirectory(env.stateDir)
    }
    func nowEpoch() -> Double {
        Date().timeIntervalSince1970
    }
    func nowISO(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone.current
        return formatter.string(from: date)
    }
    func staggerBase() -> Int {
        let raw = ProcessInfo.processInfo.environment["GAMECONSOLE_STAGGER_SECONDS"]
        if let parsed = raw.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            return max(1, parsed)
        }
        return max(1, SettingsStore.load(env).staggerSeconds)
    }
    func withOpLock(_ body: () -> ActionResult) -> ActionResult {
        ensureStateDir()
        guard let lock = FileLock(path: env.opLockFile) else {
            return ActionResult(ok: false, output: "error: could not open operation lock")
        }
        guard lock.lockExclusive(timeout: 20) else {
            return ActionResult(ok: false, output: "another game-mode operation is running")
        }
        defer { lock.release() }
        return body()
    }
    /// Dry-run is strictly read-only: skip the op lock so the state directory and the lock file
    /// are not created as a side effect (FileLock opens its path with O_CREAT).
    func withOpLock(dryRun: Bool, _ body: () -> ActionResult) -> ActionResult {
        dryRun ? body() : withOpLock(body)
    }
    func appendAction(_ lines: [String]) {
        JobStore.actionLog(env, lines)
    }
    func dedupePaused(_ jobs: [PausedJob]) -> [PausedJob] {
        var seen = Set<String>()
        return jobs.filter { seen.insert($0.id).inserted }
    }
    func freeMemoryString() -> String {
        Sampler().freeMemoryPercent().map { "\($0)%" } ?? "unknown"
    }
    func moveToBad(_ url: URL) {
        let fm = FileManager.default
        let bad = env.queueBadFile
        if bad == url { return }
        try? fm.removeItem(at: bad)
        try? fm.moveItem(at: url, to: bad)
    }
    func pauseJobsConcurrently(_ jobs: [JobInfo]) -> [Bool] {
        guard !jobs.isEmpty else { return [] }
        let indexed = Array(jobs.enumerated()).map { ($0.offset, $0.element) }
        let results = LockedArray(repeating: false, count: jobs.count)
        concurrentForEach(indexed, maxConcurrency: 4) { i, job in
            results.set(i, ProcessRunner.pauseJob(env: self.env, id: job.id))
        }
        return results.values
    }
    /// Returns the jobs that could not be resumed.
    func resumeCandidates(_ candidates: [PausedJob], log: (String) -> Void) -> [PausedJob] {
        guard !candidates.isEmpty else { return [] }
        let indexed = Array(candidates.enumerated()).map { ($0.offset, $0.element) }
        let results = LockedArray(repeating: false, count: candidates.count)
        concurrentForEach(indexed, maxConcurrency: 4) { i, pj in
            results.set(i, ProcessRunner.resumePaused(env: self.env, id: pj.id))
        }
        var failed: [PausedJob] = []
        for (pj, ok) in zip(candidates, results.values) {
            if ok {
                log("resume \(pj.name) (\(pj.id))")
            } else {
                log("warn  could not resume \(pj.name) (\(pj.id))")
                failed.append(pj)
            }
        }
        return failed
    }
    /// Resume jobs paused by a failed turn-on / guard rollback. Any job that still cannot be
    /// resumed is persisted into the restore queue (merged with an existing adopted queue) and a
    /// worker is armed — never silently dropped.
    @discardableResult
    func rollbackResume(_ jobs: [PausedJob], log: (String) -> Void) -> [PausedJob] {
        guard !jobs.isEmpty else { return [] }
        let failed = resumeCandidates(jobs, log: log)
        guard !failed.isEmpty else { return [] }
        if enqueueResumeRetry(failed) {
            let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
            log("warn  \(failed.count) job(s) could not resume; queued for retry"
                + (pid > 0 ? "" : " (worker failed to start; run: game-mode off --now)"))
        } else {
            log("error  \(failed.count) job(s) could not resume and the retry queue could not be written: \(failed.map { $0.id }.joined(separator: ","))")
        }
        return failed
    }
    /// Merge `failed` into game-mode-restore.json (an existing queue is preserved and the failed
    /// jobs appended) and write it. Returns false if the merged queue cannot be written.
    func enqueueResumeRetry(_ failed: [PausedJob]) -> Bool {
        let fm = FileManager.default
        let start = nowEpoch()
        let base = staggerBase()
        var existingPending: [QueueJob] = []
        var existingColimaPending = false
        var existingGatewayPending = false
        var existingStarted = start
        if fm.fileExists(atPath: env.queueFile.path) {
            if let q = JobStore.loadQueue(env) {
                existingPending = q.pending
                existingColimaPending = q.colimaPending
                existingGatewayPending = q.gatewayPending
                existingStarted = q.started
            } else {
                moveToBad(env.queueFile)
            }
        }
        let existingIds = Set(existingPending.map { $0.id })
        let nextOrder = (existingPending.map { $0.order }.max() ?? -1) + 1
        var pending = existingPending
        var offset = 0
        for pj in failed where !existingIds.contains(pj.id) {
            let order = nextOrder + offset
            pending.append(QueueJob(id: pj.id, name: pj.name, order: order,
                                    due: start + Double(base * (order + 1)), attempts: 0))
            offset += 1
        }
        pending.sort { $0.order < $1.order }
        let queue = RestoreQueue(version: 2, started: existingStarted, lastTick: start,
                                 colimaPending: existingColimaPending, pending: pending,
                                 gatewayPending: existingGatewayPending)
        return JobStore.saveQueue(env, queue)
    }
    /// If a restore queue is still pending but no worker is alive (e.g. a failed turn-on stopped
    /// it), arm one again and report it.
    func rearmWorkerIfQueueExists(log: (String) -> Void) {
        guard FileManager.default.fileExists(atPath: env.queueFile.path), !workerRunning() else { return }
        let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
        log(pid > 0 ? "restore worker re-armed" : "warn  could not re-arm restore worker (run: game-mode off --now)")
    }
    /// Unloads every known local model process: llama-server runners plus Splash servers/engines.
    /// Splash servers stop their engine gracefully on SIGTERM, so servers and standalone
    /// runners/engines get SIGTERM first; surviving servers/engines are force-killed after 2 s.
    func unloadLocalModels(log: (String) -> Void) {
        let procs = ProcessTable.localModelProcesses()
        if procs.isEmpty {
            log("skip  no local model processes")
            return
        }
        let serverPIDs = Set(procs.filter { $0.role == .splashServer }.map(\.id.pid))
        let firstPhase = procs.filter { p in
            p.role != .splashEngine || !serverPIDs.contains(p.ppid)
        }
        for p in firstPhase where ProcessTable.matches(p.id) { kill(p.id.pid, SIGTERM) }
        let termDeadline = Date().addingTimeInterval(2.0)
        while Date() < termDeadline && procs.contains(where: { ProcessTable.matches($0.id) }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let survivors = procs.filter { ProcessTable.matches($0.id) }
        for p in survivors { kill(p.id.pid, SIGKILL) }
        if !survivors.isEmpty {
            let killDeadline = Date().addingTimeInterval(1.0)
            while Date() < killDeadline && survivors.contains(where: { ProcessTable.matches($0.id) }) {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        let remaining = procs.filter { ProcessTable.matches($0.id) }
        if remaining.isEmpty {
            log("unload models: ok (\(procs.count) killed)")
        } else {
            log("warn  \(remaining.count) local model process(es) still alive")
        }
    }
    func workerLockIsFree() -> Bool {
        guard let lock = FileLock(path: env.workerLockFile) else { return true }
        if lock.lockNonBlocking() {
            lock.release()
            return true
        }
        return false
    }
    func readPID(_ url: URL) -> Int32? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    /// Liveness check that never takes the worker's lock (which could make it exit on startup).
    func workerRunning() -> Bool {
        validRolePID(env.workerLockFile, role: "--restore-worker") != nil
    }
    func guardRunning() -> Bool {
        validRolePID(env.guardLockFile, role: "--guard") != nil
    }
    func sameExecutable(pid: Int32, path: String) -> Bool {
        let other = ProcessTable.path(of: pid)
        guard !other.isEmpty else { return false }
        let a = URL(fileURLWithPath: other).resolvingSymlinksInPath().path
        let b = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return a == b
    }
    /// The pid in a role lock file, only when it is alive, the same binary and carries `role` in
    /// its argv (guards against stale pid files / pid reuse by the menu-bar app).
    func validRolePID(_ url: URL, role: String) -> Int32? {
        guard let pid = readPID(url), pid > 1, pid != getpid(),
              ProcessTable.isRunning(pid), sameExecutable(pid: pid, path: selfExecutable),
              ProcessTable.arguments(of: pid).contains(role) else { return nil }
        return pid
    }
    /// Kill a running restore worker (its whole process group, so orphaned hermes/colima children
    /// die too) and wait for its lock. Retries briefly if the worker holds the lock before its
    /// PID has been written, and never signals a process that is not our worker.
    @discardableResult
    func stopWorker(waitUpTo: TimeInterval = 1.5) -> Bool {
        if workerLockIsFree() { return true }
        let pidDeadline = Date().addingTimeInterval(min(0.4, waitUpTo))
        var pid: Int32?
        while Date() < pidDeadline {
            if workerLockIsFree() { return true }
            if let p = validRolePID(env.workerLockFile, role: "--restore-worker") { pid = p; break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let target = pid ?? validRolePID(env.workerLockFile, role: "--restore-worker") else { return workerLockIsFree() }
        kill(-target, SIGTERM)
        kill(target, SIGTERM)
        let deadline = Date().addingTimeInterval(waitUpTo)
        while Date() < deadline {
            if workerLockIsFree() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let live = validRolePID(env.workerLockFile, role: "--restore-worker") {
            kill(-live, SIGTERM)
            kill(-live, SIGKILL)
            kill(live, SIGKILL)
        } else {
            kill(-target, SIGKILL)
            kill(target, SIGKILL)
        }
        let hardDeadline = Date().addingTimeInterval(0.5)
        while Date() < hardDeadline {
            if workerLockIsFree() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return workerLockIsFree()
    }
}
