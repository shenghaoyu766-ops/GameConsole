import Foundation
import Darwin

public final class GameEngine {
    public let env: HermesEnv
    let selfExecutable: String
    /// Jobs paused by the guard that are not yet recorded in the state file (retried across
    /// lock contention / write failures instead of being dropped).
    var guardPendingJobs: [PausedJob] = []
    /// Session captured by a guard instance (state.sessionId / persisted guardEnabled) so a new
    /// `on` session's choice is honoured instead of the current preference.
    var guardSessionID: String?
    var guardEntryGuardEnabled: Bool?
    /// Test-only hook invoked right before flush/turnOn stop the restore worker (lets tests
    /// simulate in-flight worker progress between the pre-read and the stop).
    static var testBeforeStopWorker: (() -> Void)?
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
        let stateOutcome = JobStore.loadStateOutcome(env)
        let queueOutcome = JobStore.loadQueueOutcome(env)
        let state: GameState?
        let stateStatus: StatusLoadState
        switch stateOutcome {
        case .ok(let s):
            state = s
            stateStatus = .ok
        case .missing:
            state = nil
            stateStatus = .missing
        case .corrupt:
            state = nil
            stateStatus = .corrupt
        case .ioError(let why):
            state = nil
            stateStatus = .unreadable(why)
        }
        var pending = 0
        var colimaPending = false
        var gatewayPending = false
        let queueStatus: StatusLoadState
        switch queueOutcome {
        case .ok(let q):
            pending = q.pending.count
            colimaPending = q.colimaPending
            gatewayPending = q.gatewayPending
            queueStatus = .ok
        case .missing:
            queueStatus = .missing
        case .corrupt:
            queueStatus = .corrupt
        case .ioError(let why):
            queueStatus = .unreadable(why)
        }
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
        // Protected hook providers need a panel row too, otherwise the user has no way to
        // unprotect them (they are not paused, so they never appear in state.pausedJobs).
        let protectedIdsSet = Set(protect.protectedIds)
        let protectedNamesSet = Set(protect.protectedNames)
        for provider in AgentCatalog.load(env).providers where provider.isHook {
            let id = ProviderHook.jobID(provider.id)
            let isProtected = protectedIdsSet.contains(id) || protectedNamesSet.contains(provider.name)
            if isProtected && !allJobs.contains(where: { $0.id == id }) {
                let paused = state?.pausedJobs.contains(where: { $0.id == id }) ?? false
                allJobs.append(JobInfo(id: id, name: provider.name, enabled: !paused,
                                       state: paused ? "paused" : "scheduled",
                                       scheduleDisplay: "custom hook"))
            }
        }
        return StatusReport(
            state: state,
            pending: pending,
            workerRunning: workerRunning(),
            jobs: allJobs,
            protectedIds: protectedIdsSet,
            protectedNames: protectedNamesSet,
            stateStatus: stateStatus,
            queueStatus: queueStatus,
            colimaState: ProcessRunner.colimaState(env),
            colimaPending: colimaPending,
            gatewayPending: gatewayPending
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
    /// Called at app launch: if a persisted game-mode session was entered with the cron guard
    /// enabled and the guard is no longer running (e.g. after a reboot), start it again. Uses
    /// the session's recorded choice, never the current preference. Returns false on failure.
    @discardableResult
    public func rearmGuardIfNeeded() -> Bool {
        let fm = FileManager.default
        guard let state = JobStore.loadState(env), state.on else { return true }
        let entryGuardEnabled = state.guardEnabled ?? true
        guard entryGuardEnabled, fm.fileExists(atPath: env.jobsFile.path) else { return true }
        if guardRunning() { return true }
        let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--guard"], env: env)
        guard pid > 0 else {
            appendAction(["error  guard is not running and could not be started; run \"game-mode on\" to re-arm"])
            return false
        }
        appendAction(["guard was not running after restart; re-armed"])
        return true
    }
    // MARK: - Worker spawn
    enum WorkerSpawnResult: Equatable {
        /// The worker process could not be created (invalid executable, spawn failure).
        case failed
        /// A process was created but it has not (yet) confirmed ownership of the worker role lock.
        case started(pid: pid_t)
        /// The worker acquired the role lock and wrote its pid: it is actually ready.
        case ready(pid: pid_t)
    }
    /// Spawn the restore worker and distinguish "process created" from "worker is ready"
    /// (role lock held with a valid pid). Never reports `.ready` just because spawn returned a pid.
    @discardableResult
    func spawnRestoreWorkerAndConfirm(timeout: TimeInterval = 0.6) -> WorkerSpawnResult {
        let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--restore-worker"], env: env)
        guard pid > 0 else { return .failed }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if workerRunning() { return .ready(pid: pid) }
            if !ProcessTable.isRunning(pid) { return .started(pid: pid) }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return workerRunning() ? .ready(pid: pid) : .started(pid: pid)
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
            let stateExistsBefore = fm.fileExists(atPath: env.stateFile.path)
            var corruptState = false
            switch JobStore.loadStateOutcome(env) {
            case .ok(let existing) where existing.on:
                var out = ["game mode is already on (state: \(env.stateFile.path)). run \"game-mode off\" first."]
                // Re-arm only when the session was entered with the cron guard enabled:
                // flipping the preference later must not add a guard to an old session.
                let entryGuardEnabled = existing.guardEnabled ?? settings.pauseCron
                if !guardRunning(), entryGuardEnabled, fm.fileExists(atPath: env.jobsFile.path) {
                    if dryRun {
                        out.append("plan  re-arm guard")
                    } else {
                        let pid = ProcessRunner.spawnDetached(selfExecutable, args: ["--guard"], env: env)
                        out.append(pid > 0 ? "guard was not running; re-armed" : "error  guard was not running and could not be started")
                        if pid <= 0 {
                            appendAction(["error  guard was not running and could not be started"])
                            return ActionResult(ok: false, output: out.joined(separator: "\n"))
                        }
                    }
                }
                return ActionResult(ok: true, output: out.joined(separator: "\n"))
            case .ok:
                break // stale on:false state cleaned after the worker stop
            case .missing:
                break
            case .corrupt:
                corruptState = true
            case .ioError(let why):
                return ActionResult(ok: false, output: "error: could not read state file \(env.stateFile.path): \(why); nothing changed.")
            }
            // Hermes is optional: without cron/jobs.json (or with cron disabled in settings) the
            // console still unloads local models and stops colima. Only a present-but-unreadable
            // jobs file aborts the run.
            let cronFileExists = fm.fileExists(atPath: env.jobsFile.path)
            let hasHermesJobs = settings.pauseCron && cronFileExists
            let availableHooks = settings.pauseCron
                ? hookProviders.filter { AgentCatalog.isAvailable($0, env: env) }
                : []
            func loadJobsAndProtect() -> (jobs: [JobInfo], protect: ProtectList, error: String?)? {
                let loadedJobs: [JobInfo]
                if hasHermesJobs {
                    guard let loaded = JobStore.loadJobsChecked(env) else {
                        return ( [], ProtectList(), "error: could not read \(env.jobsFile.path); nothing changed.")
                    }
                    loadedJobs = loaded
                } else {
                    loadedJobs = []
                }
                // The protect list shields cron jobs AND custom hook providers: validate it
                // whenever anything can be paused, even without a Hermes jobs.json.
                let loadedProtect: ProtectList
                if hasHermesJobs || !availableHooks.isEmpty {
                    guard let lp = JobStore.loadProtectChecked(env) else {
                        return ( [], ProtectList(), "error: protect file is unreadable: \(env.protectFile.path); nothing changed.")
                    }
                    loadedProtect = lp
                } else {
                    loadedProtect = ProtectList()
                }
                return (loadedJobs, loadedProtect, nil)
            }
            // Read-only validation happens BEFORE stopping the worker or mutating anything.
            let preResult = loadJobsAndProtect()
            guard let preValidated = preResult, preValidated.error == nil else {
                return ActionResult(ok: false, output: preResult?.error ?? "error: could not validate inputs")
            }
            var jobs = preValidated.jobs
            var protect = preValidated.protect

            // Read the restore queue (read-only) for planning/validation before any side effect.
            func readAdoptedQueue() -> (exists: Bool, adopted: [PausedJob], colima: Bool, gateway: Bool, unreadable: Bool, readError: String?) {
                let exists = fm.fileExists(atPath: env.queueFile.path)
                guard exists else { return (false, [], false, false, false, nil) }
                switch JobStore.loadQueueOutcome(env) {
                case .ok(let q):
                    let list = dedupePaused(q.pending.sorted { $0.order < $1.order }
                        .map { PausedJob(id: $0.id, name: $0.name) })
                    return (true, list, q.colimaPending, q.gatewayPending, false, nil)
                case .corrupt:
                    return (true, [], false, false, true, nil)
                case .missing:
                    return (false, [], false, false, false, nil)
                case .ioError(let why):
                    return (true, [], false, false, false, why)
                }
            }
            var queueInfo = readAdoptedQueue()
            var adopted = queueInfo.adopted
            var adoptedColimaPending = queueInfo.colima
            var adoptedGatewayPending = queueInfo.gateway
            var queueUnreadable = queueInfo.unreadable
            var queueExists = queueInfo.exists
            if let readError = queueInfo.readError {
                return ActionResult(ok: false, output: "error: could not read restore queue \(env.queueFile.path): \(readError); nothing changed.")
            }
            if corruptState {
                let base = "error: state file is unreadable: \(env.stateFile.path)"
                if dryRun { return ActionResult(ok: false, output: base + ". Run \"game-mode off\" to clear it.") }
                if stateExistsBefore {
                    guard stopWorker(waitUpTo: 1.5) else {
                        log("warn  restore worker did not stop; state left untouched")
                        return finish(false)
                    }
                }
                if let moved = moveToBad(env.stateFile, badBase: env.stateBadFile) {
                    return ActionResult(ok: false, output: "\(base); moved the corrupt file to \(moved.path).")
                }
                return ActionResult(ok: false, output: "\(base); could not move it aside; nothing changed.")
            }
            let sampler = Sampler()
            let before = sampler.freeMemoryPercent()
            let beforeStr = before.map { "\($0)%" } ?? "unknown"
            if dryRun {
                let dryProtectedIds = Set(protect.protectedIds)
                let dryProtectedNames = Set(protect.protectedNames)
                let dryAdoptedIds = Set(adopted.map { $0.id })
                let dryTargets = jobs.filter { job in
                    job.enabled
                        && !ProviderHook.isProviderJob(job.id)
                        && !JobStore.isProtected(job, ids: dryProtectedIds, names: dryProtectedNames)
                        && !dryAdoptedIds.contains(job.id)
                }
                for job in jobs where job.enabled && ProviderHook.isProviderJob(job.id) {
                    log("warn  cron job \(job.name) (\(job.id)) conflicts with provider hook id prefix; skipping cron pause")
                }
                log("mode: game mode on (dry run)")
                log("free memory before: \(beforeStr)")
                if let warning = catalog.warning { log("warn  \(warning)") }
                if !settings.pauseCron {
                    log("skip  Hermes cron disabled in settings")
                } else if !cronFileExists {
                    log("skip  Hermes cron not found (jobs.json absent)")
                }
                for job in dryTargets { log("plan  pause \(job.name) (\(job.id))") }
                if settings.pauseCron {
                    for p in availableHooks {
                        let id = ProviderHook.jobID(p.id)
                        if !dryAdoptedIds.contains(id) && !dryProtectedIds.contains(id) && !dryProtectedNames.contains(p.name) {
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
                    if managedGateway {
                        switch HermesGateway.loadState(env) {
                        case .loaded:
                            log("plan  suspend Hermes gateway (launchd)")
                        case .absent:
                            break
                        case .unknown(let why):
                            log("warn  could not determine Hermes gateway state: \(why)")
                        }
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
            // Confirm the restore worker is gone BEFORE any side effect (stale state cleanup,
            // bad queue move, job pause). Aborting here must leave everything untouched.
            GameEngine.testBeforeStopWorker?()
            if stateExistsBefore || queueExists {
                guard stopWorker(waitUpTo: 1.5) else {
                    log("warn  restore worker did not stop; state and queue left untouched")
                    return finish(false)
                }
            }
            func failAfterStop(_ message: String) -> ActionResult {
                log(message)
                rearmWorkerIfQueueExists(log: log)
                return finish(false)
            }
            // Handshake: the worker may have committed progress (per-item hook resume, queue
            // removal) while we were stopping it. Re-read state/jobs/queue before deciding what
            // to pause and adopt so a resumed hook is never treated as still paused.
            if fm.fileExists(atPath: env.stateFile.path) {
                switch JobStore.loadStateOutcome(env) {
                case .ok(let fresh) where fresh.on:
                    return ActionResult(ok: true, output: "game mode is already on (state: \(env.stateFile.path)). run \"game-mode off\" first.")
                case .ok:
                    if !JobStore.deleteFile(env.stateFile) {
                        return failAfterStop("error: could not clear stale state file: \(env.stateFile.path); nothing changed.")
                    }
                case .missing:
                    break
                case .corrupt:
                    if let moved = moveToBad(env.stateFile, badBase: env.stateBadFile) {
                        return failAfterStop("error: state file is unreadable: \(env.stateFile.path); moved the corrupt file to \(moved.path).")
                    }
                    return failAfterStop("error: state file is unreadable: \(env.stateFile.path); could not move it aside.")
                case .ioError(let why):
                    return failAfterStop("error: could not read state file \(env.stateFile.path): \(why); nothing changed.")
                }
            }
            let freshResult = loadJobsAndProtect()
            guard let freshValidated = freshResult, freshValidated.error == nil else {
                return failAfterStop(freshResult?.error ?? "error: could not validate inputs")
            }
            jobs = freshValidated.jobs
            protect = freshValidated.protect
            queueInfo = readAdoptedQueue()
            queueExists = queueInfo.exists
            adopted = queueInfo.adopted
            adoptedColimaPending = queueInfo.colima
            adoptedGatewayPending = queueInfo.gateway
            queueUnreadable = queueInfo.unreadable
            if let readError = queueInfo.readError {
                return failAfterStop("error: could not read restore queue \(env.queueFile.path): \(readError); nothing changed.")
            }
            if queueUnreadable {
                if let moved = moveToBad(env.queueFile) {
                    log("warn  unreadable restore queue moved to \(moved.path)")
                    queueUnreadable = false
                } else {
                    return failAfterStop("error: could not move unreadable restore queue aside: \(env.queueFile.path)")
                }
            }
            let protectedIds = Set(protect.protectedIds)
            let protectedNames = Set(protect.protectedNames)
            let adoptedIds = Set(adopted.map { $0.id })
            for job in jobs where job.enabled && ProviderHook.isProviderJob(job.id) {
                log("warn  cron job \(job.name) (\(job.id)) conflicts with provider hook id prefix; skipping cron pause")
            }
            let targets = jobs.filter { job in
                job.enabled
                    && !ProviderHook.isProviderJob(job.id)
                    && !JobStore.isProtected(job, ids: protectedIds, names: protectedNames)
                    && !adoptedIds.contains(job.id)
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
            let since = nowISO()
            var current = GameState(on: true, since: since, pausedJobs: dedupePaused(adopted),
                                    colimaStopped: adoptedColimaPending, freeBefore: before, freeAfter: nil,
                                    gatewaySuspended: adoptedGatewayPending,
                                    guardEnabled: settings.pauseCron,
                                    sessionId: UUID().uuidString)
            // Persist state BEFORE touching any job: an interruption while pausing (Ctrl-C,
            // crash, power loss) still leaves every adopted obligation recorded and restorable.
            progress?(.writingState)
            guard JobStore.saveState(env, current) else {
                log("error  could not write state file; nothing changed")
                return finish(false)
            }
            var pausedOK: [PausedJob] = []
            func rollbackPaused(_ paused: [PausedJob]) -> ActionResult {
                log("rollback: resuming the job(s) paused by this failed run")
                rollbackResume(paused, log: log)
                if !JobStore.deleteFile(env.stateFile) {
                    log("warn  could not remove state file after rollback: \(env.stateFile.path)")
                }
                rearmWorkerIfQueueExists(log: log)
                return finish(false)
            }
            func persistPaused() -> Bool {
                current.pausedJobs = dedupePaused(adopted + pausedOK.filter { !adoptedIds.contains($0.id) })
                if JobStore.saveState(env, current) { return true }
                log("error  could not record paused jobs in state file; rolling back")
                return false
            }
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
                    return rollbackPaused(pausedOK)
                }
                guard persistPaused() else { return rollbackPaused(pausedOK) }
            }
            if settings.pauseCron {
                for p in availableHooks {
                    let id = ProviderHook.jobID(p.id)
                    if adoptedIds.contains(id) || protectedIds.contains(id) || protectedNames.contains(p.name) {
                        continue
                    }
                    progress?(.pausingJobs)
                    if ProviderHook.pause(p, env: env) {
                        log("pause \(p.name) (\(id))")
                        pausedOK.append(PausedJob(id: id, name: p.name))
                        guard persistPaused() else { return rollbackPaused(pausedOK) }
                    } else {
                        log("warn  could not pause \(p.name) (\(id))")
                    }
                }
            }
            let pausedJobs = dedupePaused(adopted + pausedOK.filter { !adoptedIds.contains($0.id) })
            current.pausedJobs = pausedJobs
            if queueExists && !JobStore.deleteFile(env.queueFile) {
                // The adopted obligations are already durable in the state; a leftover queue only
                // means the next worker/turnOn may re-adopt them (idempotent dedupe).
                log("warn  could not remove the adopted restore queue: \(env.queueFile.path)")
            }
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
            var partialFailure = false
            if settings.quitAgentApps {
                let managedGateway = HermesGateway.isManaged(env)
                func rollbackGatewayFlag() {
                    gatewaySuspended = adoptedGatewayPending
                    var rolled = current
                    rolled.gatewaySuspended = adoptedGatewayPending
                    if saveStateWithRetry(rolled) {
                        current.gatewaySuspended = adoptedGatewayPending
                    } else {
                        // Conservative: leave the persisted flag set so `off` still
                        // resumes the gateway instead of leaving it down untracked.
                        gatewaySuspended = true
                        log("warn  could not roll back state after failed gateway suspend; keeping the gateway flagged suspended")
                    }
                }
                if managedGateway {
                    switch HermesGateway.loadState(env) {
                    case .absent:
                        log("skip  Hermes gateway not running")
                    case .unknown(let why):
                        log("warn  could not determine Hermes gateway state: \(why)")
                    case .loaded:
                        var marked = current
                        marked.gatewaySuspended = true
                        // Record the suspension BEFORE unloading launchd: never bootout the gateway
                        // without a durable restore record.
                        if JobStore.saveState(env, marked) {
                            current.gatewaySuspended = true
                            gatewaySuspended = true
                            progress?(.suspendingGateway)
                            switch HermesGateway.suspend(env) {
                            case .suspended:
                                log("suspend Hermes gateway (launchd)")
                            case .notRunning:
                                log("skip  Hermes gateway not running")
                                rollbackGatewayFlag()
                            case .notManaged:
                                log("warn  Hermes gateway is not managed by launchd")
                                rollbackGatewayFlag()
                            case .failed(let why):
                                log("warn  could not suspend Hermes gateway: \(why)")
                                switch HermesGateway.loadState(env) {
                                case .loaded:
                                    rollbackGatewayFlag()
                                case .absent:
                                    log("suspend Hermes gateway (launchd)")
                                case .unknown(let probeWhy):
                                    log("warn  gateway state unknown after failed suspend (\(probeWhy)); keeping it flagged suspended for verification")
                                    gatewaySuspended = true
                                }
                            case .unconfirmed(let why):
                                log("warn  could not confirm Hermes gateway suspension: \(why); keeping it flagged suspended for verification")
                                gatewaySuspended = true
                            }
                        } else {
                            log("warn  could not record Hermes gateway suspension in state; leaving the gateway running")
                            partialFailure = true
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
            func markColimaStopped() {
                colimaStopped = true
                guard !current.colimaStopped else { return }
                current.colimaStopped = true
                if !saveStateWithRetry(current) {
                    log("warn  could not record the stopped colima in state")
                }
            }
            func stopColimaNow() -> Bool {
                progress?(.stoppingColima)
                if ProcessRunner.colimaStop(env) {
                    markColimaStopped()
                    log("colima stopped")
                    return true
                }
                log("warn  colima stop failed; leaving it running")
                return false
            }
            if !settings.stopColima {
                if adoptedColimaPending {
                    if env.colimaBin != nil, case .stopped = ProcessRunner.colimaState(env) {
                        markColimaStopped()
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
                switch ProcessRunner.colimaState(env) {
                case .running:
                    _ = stopColimaNow()
                case .stopped:
                    markColimaStopped()
                    log("colima already stopped")
                case .unknown(let why):
                    log("warn  could not determine colima state: \(why); trying to stop it")
                    _ = stopColimaNow()
                case .notInstalled:
                    log("warn  colima not installed; dropping pending colima restore")
                }
            } else {
                switch ProcessRunner.colimaState(env) {
                case .running:
                    _ = stopColimaNow()
                case .stopped:
                    log("skip  colima not running")
                case .unknown(let why):
                    log("warn  could not determine colima state: \(why); trying to stop it")
                    _ = stopColimaNow()
                case .notInstalled:
                    log("warn  colima not installed; skipping VM stop")
                }
            }
            let after = sampler.freeMemoryPercent()
            let finalState = GameState(on: true, since: since, pausedJobs: pausedJobs,
                                       colimaStopped: colimaStopped, freeBefore: before, freeAfter: after,
                                       gatewaySuspended: gatewaySuspended,
                                       guardEnabled: current.guardEnabled,
                                       sessionId: current.sessionId)
            if !JobStore.saveState(env, finalState) {
                log("warn  could not update state after the model/colima step")
            }
            log("state written: \(env.stateFile.path)")
            log("free memory after: \(after.map { "\($0)%" } ?? "unknown")")
            log("ready. launch the game; \"game-mode off\" when you are done.")
            return finish(!partialFailure)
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
            /// Shared ending for every successful `off`: state cleared plus the reminder that
            /// local models stay unloaded (`off` never relaunches them).
            func logStateCleared() {
                log("state cleared")
                log("free memory now: \(freeMemoryString())")
                log(UserCopy.modelsNotRestoredNote)
            }
            func handleNotOn(prefix: String, nothingMessage: String? = nil) -> ActionResult {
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
                return ActionResult(ok: true, output: nothingMessage ?? prefix)
            }
            let stateOutcome = JobStore.loadStateOutcome(env)
            if case .ioError(let why) = stateOutcome {
                let message = "error: could not read state file \(env.stateFile.path): \(why); state kept — try again."
                appendAction([message])
                return ActionResult(ok: false, output: message)
            }
            if case .missing = stateOutcome {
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
            if case .corrupt = stateOutcome {
                guard stopWorker(waitUpTo: 1.5) else {
                    let message = "warn  restore worker did not stop; state and queue left untouched"
                    appendAction([message])
                    return ActionResult(ok: false, output: message)
                }
                guard let moved = moveToBad(env.stateFile, badBase: env.stateBadFile) else {
                    let message = "error: could not move unreadable state file aside: \(env.stateFile.path); try again."
                    appendAction([message])
                    return ActionResult(ok: false, output: message)
                }
                let note = "warn  unreadable state file moved to \(moved.path); check `hermes cron list` for jobs it may have paused."
                let result = handleNotOn(prefix: note)
                appendAction([note])
                return result
            }
            guard case .ok(let loadedState) = stateOutcome else {
                return ActionResult(ok: false, output: "error: could not read state file: \(env.stateFile.path)")
            }
            let state: GameState
            if loadedState.on {
                state = loadedState
            } else {
                guard stopWorker(waitUpTo: 1.5) else {
                    log("warn  restore worker did not stop; state and queue left untouched")
                    return finish(false)
                }
                guard JobStore.deleteFile(env.stateFile) else {
                    let message = "error: could not remove state file: \(env.stateFile.path); try again."
                    appendAction([message])
                    return ActionResult(ok: false, output: message)
                }
                return handleNotOn(prefix: "game mode is not on;", nothingMessage: "game mode is not on; nothing to restore.")
            }
            let needsCronLookup = state.pausedJobs.contains { !ProviderHook.isProviderJob($0.id) }
            let jobs: [JobInfo]
            if needsCronLookup {
                switch JobStore.loadJobsResult(env) {
                case .ok(let loaded):
                    jobs = loaded
                case .missing:
                    jobs = []
                case .corrupt:
                    return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path); state kept — try again.")
                case .ioError(let why):
                    return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path): \(why); state kept — try again.")
                }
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
            // Confirm the restore worker is gone BEFORE any side effect (colima start, gateway
            // resume, state removal): aborting here must leave the system untouched.
            guard stopWorker(waitUpTo: 1.5) else {
                log("warn  restore worker did not stop; state and queue left untouched")
                return finish(false)
            }
            // Put the state file back when the worker cannot be created, so neither the restore
            // obligations nor the queued work are lost and a retry can pick them up.
            func restoreStateAfterWorkerSpawnFailure() {
                if JobStore.saveState(env, state) {
                    log("warn  state file restored; queue kept for a retry")
                } else {
                    log("warn  could not restore state file; queue kept — use: game-mode off --now")
                }
            }
            var colimaPending = false
            if state.colimaStopped {
                if env.colimaBin != nil {
                    if immediate {
                        progress?(.startingColima)
                        if !startColimaAndVerify(log: log) { colimaPending = true }
                    } else {
                        colimaPending = true
                    }
                } else {
                    log("warn  colima missing; was it uninstalled?")
                }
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
                                 due: start + GameEngine.staggerOffset(base: base, index: index), attempts: 0)
                    }
                    let queue = RestoreQueue(version: 2, started: start, lastTick: start,
                                             colimaPending: colimaPending, pending: pending,
                                             gatewayPending: gatewayPending)
                    if JobStore.saveQueue(env, queue) {
                        guard JobStore.deleteFile(env.stateFile) else {
                            log("error  restore queue saved but the state file could not be removed: \(env.stateFile.path); try again")
                            return finish(false)
                        }
                        let spawn = spawnRestoreWorkerAndConfirm(timeout: 0.4)
                        switch spawn {
                        case .failed:
                            restoreStateAfterWorkerSpawnFailure()
                            log("error  could not start restore worker; state and queue kept — try again")
                            return finish(false)
                        case .started, .ready:
                            log("warn  \(failed.count) job(s) could not resume now; queued for retry")
                            logStateCleared()
                            return finish(true)
                        }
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
                        guard JobStore.deleteFile(env.stateFile) else {
                            log("error  restore queue saved but the state file could not be removed: \(env.stateFile.path); try again")
                            return finish(false)
                        }
                        let spawn = spawnRestoreWorkerAndConfirm(timeout: 0.4)
                        let pendingItems = [colimaPending ? "colima" : nil, gatewayPending ? "Hermes gateway" : nil]
                            .compactMap { $0 }.joined(separator: " + ")
                        switch spawn {
                        case .failed:
                            restoreStateAfterWorkerSpawnFailure()
                            log("error  could not start restore worker; state and queue kept — try again")
                            return finish(false)
                        case .started, .ready:
                            log("warn  \(pendingItems) restore failed; queued for retry")
                            logStateCleared()
                            return finish(true)
                        }
                    }
                    log("error  could not write the retry queue; state kept — try again")
                    return finish(false)
                }
                guard JobStore.deleteFile(env.stateFile) else {
                    log("error  could not remove state file: \(env.stateFile.path); try again")
                    return finish(false)
                }
                if !JobStore.deleteFile(env.queueFile) {
                    log("warn  could not remove stale restore queue: \(env.queueFile.path)")
                }
                logStateCleared()
                return finish(true)
            }
            if candidates.isEmpty && !colimaPending && !gatewayPending {
                guard JobStore.deleteFile(env.stateFile) else {
                    log("error  could not remove state file: \(env.stateFile.path); try again")
                    return finish(false)
                }
                if !JobStore.deleteFile(env.queueFile) {
                    log("warn  could not remove stale restore queue: \(env.queueFile.path)")
                }
                log("no paused jobs left to restore")
                logStateCleared()
                return finish(true)
            }
            let start = nowEpoch()
            let base = staggerBase()
            let pending = candidates.enumerated().map { index, pj in
                QueueJob(id: pj.id, name: pj.name, order: index,
                         due: start + GameEngine.staggerOffset(base: base, index: index), attempts: 0)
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
            guard JobStore.deleteFile(env.stateFile) else {
                log("error  restore queue saved but the state file could not be removed: \(env.stateFile.path); worker not started — try again")
                return finish(false)
            }
            let spawn = spawnRestoreWorkerAndConfirm(timeout: 0.4)
            switch spawn {
            case .failed:
                restoreStateAfterWorkerSpawnFailure()
                log("error  could not start restore worker; state and queue kept — try again")
                return finish(false)
            case .ready:
                log("background worker armed (ready; survives sleep; re-staggers after a wake-up)")
                log("(use \"game-mode off --now\" to resume everything instantly)")
            case .started:
                log("background worker armed (survives sleep; re-staggers after a wake-up)")
                log("note  restore worker started; waiting for it to confirm the role lock")
                log("(use \"game-mode off --now\" to resume everything instantly)")
            }
            logStateCleared()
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
        // Handshake BEFORE any side effect: stop the worker, then re-read the queue and jobs so
        // a job the worker just resumed is not resumed a second time from a stale snapshot.
        GameEngine.testBeforeStopWorker?()
        guard stopWorker(waitUpTo: 1.5) else {
            log("warn  restore worker did not stop; queue left untouched")
            return finish(false)
        }
        guard fm.fileExists(atPath: env.queueFile.path) else {
            log("restore queue cleared (0 resumed)")
            return finish(true)
        }
        let queue: RestoreQueue
        switch JobStore.loadQueueOutcome(env) {
        case .ok(let q):
            queue = q
        case .missing:
            log("restore queue cleared (0 resumed)")
            return finish(true)
        case .corrupt:
            if let moved = moveToBad(env.queueFile) {
                let message = "restore queue unreadable; moved to \(moved.path)"
                appendAction([message])
                return ActionResult(ok: true, output: message)
            }
            let message = "error: restore queue unreadable and could not be moved aside: \(env.queueFile.path)"
            appendAction([message])
            return ActionResult(ok: false, output: message)
        case .ioError(let why):
            rearmWorkerIfQueueExists(log: log)
            return ActionResult(ok: false, output: "error: could not read restore queue \(env.queueFile.path): \(why); queue kept — try again.")
        }
        let needsCronLookup = queue.pending.contains { !ProviderHook.isProviderJob($0.id) }
        let jobs: [JobInfo]
        if needsCronLookup {
            switch JobStore.loadJobsResult(env) {
            case .ok(let loaded):
                jobs = loaded
            case .missing:
                jobs = []
            case .corrupt:
                rearmWorkerIfQueueExists(log: log)
                return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path); restore queue kept — try again.")
            case .ioError(let why):
                rearmWorkerIfQueueExists(log: log)
                return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path): \(why); restore queue kept — try again.")
            }
        } else {
            jobs = []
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
        // Verify job state once more immediately before actually resuming.
        var verifiedJobs = jobs
        if needsCronLookup {
            switch JobStore.loadJobsResult(env) {
            case .ok(let fresh):
                verifiedJobs = fresh
            case .missing:
                verifiedJobs = []
            case .corrupt, .ioError:
                rearmWorkerIfQueueExists(log: log)
                return ActionResult(ok: false, output: "error: could not read \(env.jobsFile.path); restore queue kept — try again.")
            }
        }
        var jobByID: [String: JobInfo] = [:]
        for job in verifiedJobs where jobByID[job.id] == nil {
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
            if env.colimaBin != nil {
                progress?(.startingColima)
                if !startColimaAndVerify(log: log) { colimaStillPending = true }
            } else {
                log("warn  colima not installed; dropping colima from queue")
            }
        }
        if !failed.isEmpty || colimaStillPending || gatewayStillPending {
            let start = nowEpoch()
            let base = staggerBase()
            let pending = failed.enumerated().map { index, pj in
                QueueJob(id: pj.id, name: pj.name, order: index,
                         due: start + GameEngine.staggerOffset(base: base, index: index), attempts: 0)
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
        guard JobStore.deleteFile(env.queueFile) else {
            log("error  could not remove restore queue: \(env.queueFile.path); try again")
            return finish(false)
        }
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
                // Drop the name shield unless another independently protected ID still maps to
                // that name (same-name siblings shielded by their own ids keep it; a mere
                // unprotected namesake does not).
                var nameByID: [String: String] = [:]
                for job in JobStore.loadJobs(env) where nameByID[job.id] == nil {
                    nameByID[job.id] = job.name
                }
                for provider in AgentCatalog.load(env).providers where provider.isHook {
                    let id = ProviderHook.jobID(provider.id)
                    if nameByID[id] == nil { nameByID[id] = provider.name }
                }
                let neededByAnotherProtectedID = list.protectedIds.contains { nameByID[$0] == name }
                if !neededByAnotherProtectedID {
                    list.protectedNames.removeAll { $0 == name }
                }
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
    /// Result of a manual end request: only `.exited` means the process was observed gone.
    public enum TerminateResult: Equatable, Sendable {
        case exited
        case stillRunning
        case identityMismatch
        case signalFailed
    }
    /// Identity-bound manual termination: verifies the exact pid + path + start time before
    /// signalling, then observes the process for `observeExit` seconds. A TERM-ignoring process
    /// is reported as `.stillRunning` (UI shows "request sent"), never as "ended".
    public static func terminate(pid: Int32, expectedPath: String,
                                 startSec: UInt64, startUsec: UInt64,
                                 observeExit: TimeInterval = 0.5) -> TerminateResult {
        guard pid > 1, pid != getpid(), !expectedPath.isEmpty, startSec > 0 else {
            return .identityMismatch
        }
        let identity = ProcessTable.ProcIdentity(pid: pid, path: expectedPath,
                                                 startSec: startSec, startUsec: startUsec)
        guard ProcessTable.matches(identity) else { return .identityMismatch }
        if kill(pid, SIGTERM) != 0 {
            return errno == ESRCH ? .identityMismatch : .signalFailed
        }
        let deadline = Date().addingTimeInterval(max(0, observeExit))
        while true {
            if !ProcessTable.matches(identity) { return .exited }
            if Date() >= deadline { return .stillRunning }
            Thread.sleep(forTimeInterval: 0.02)
        }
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
    static let maxStaggerSeconds = 3600
    func staggerBase() -> Int {
        let raw = ProcessInfo.processInfo.environment["GAMECONSOLE_STAGGER_SECONDS"]
        if let parsed = raw.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            return min(max(1, parsed), Self.maxStaggerSeconds)
        }
        return min(max(1, SettingsStore.load(env).staggerSeconds), Self.maxStaggerSeconds)
    }
    /// Overflow-safe stagger offset: Double multiplication never overflows Int even for huge
    /// environment values; the base is capped and index stays small.
    static func staggerOffset(base: Int, index: Int) -> Double {
        let capped = min(max(1, base), maxStaggerSeconds)
        return Double(capped) * Double(max(0, index) + 1)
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
    /// Move an unparseable file aside to a unique `.bad` backup. Existing backups are never
    /// deleted; the move result is checked and the destination is returned on success (nil when
    /// the source could not be moved and must stay where it is).
    @discardableResult
    func moveToBad(_ url: URL, badBase: URL? = nil) -> URL? {
        let fm = FileManager.default
        let base = badBase ?? env.queueBadFile
        if base == url { return nil }
        var destination = base
        var suffix = 1
        while fm.fileExists(atPath: destination.path) {
            guard suffix <= 1000 else { return nil }
            destination = URL(fileURLWithPath: base.path + ".\(suffix)")
            suffix += 1
        }
        do {
            try fm.moveItem(at: url, to: destination)
            return destination
        } catch {
            return nil
        }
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
            switch JobStore.loadQueueOutcome(env) {
            case .ok(let q):
                existingPending = q.pending
                existingColimaPending = q.colimaPending
                existingGatewayPending = q.gatewayPending
                existingStarted = q.started
            case .corrupt:
                guard moveToBad(env.queueFile) != nil else { return false }
            case .ioError:
                return false
            case .missing:
                break
            }
        }
        let existingIds = Set(existingPending.map { $0.id })
        let nextOrder = (existingPending.map { $0.order }.max() ?? -1) + 1
        var pending = existingPending
        var offset = 0
        for pj in failed where !existingIds.contains(pj.id) {
            let order = nextOrder + offset
            pending.append(QueueJob(id: pj.id, name: pj.name, order: order,
                                    due: start + GameEngine.staggerOffset(base: base, index: order), attempts: 0))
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
        for p in firstPhase { ProcessTable.sendSignal(SIGTERM, to: p.id) }
        let termDeadline = Date().addingTimeInterval(2.0)
        while Date() < termDeadline && procs.contains(where: { ProcessTable.matches($0.id) }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let survivors = procs.filter { ProcessTable.matches($0.id) }
        for p in survivors { ProcessTable.sendSignal(SIGKILL, to: p.id) }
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
    /// Persist the state with a short retry loop for rollback paths where losing the write would
    /// leave the state claiming a restore obligation that is no longer real (or vice versa).
    func saveStateWithRetry(_ state: GameState, attempts: Int = 3) -> Bool {
        for attempt in 0..<max(1, attempts) {
            if JobStore.saveState(env, state) { return true }
            if attempt + 1 < attempts { Thread.sleep(forTimeInterval: 0.05) }
        }
        return false
    }
    /// Seconds to wait for a detached `colima start` to actually bring the VM up before falling
    /// back to the retry queue instead of trusting the spawn alone.
    static let colimaStartVerifyTimeout: TimeInterval = 1.0
    /// Spawns `colima start` detached and verifies the VM is really running (colima status exits
    /// 0) before clearing the restore responsibility. Returns true only when colima is confirmed up.
    func startColimaAndVerify(log: (String) -> Void) -> Bool {
        guard let colimaBin = env.colimaBin else { return false }
        guard ProcessRunner.spawnDetached(colimaBin, args: ["start"], env: env) > 0 else {
            log("warn  could not start colima now; queued for retry")
            return false
        }
        log("colima starting in background (VM boot takes ~1 min)")
        let deadline = Date().addingTimeInterval(Self.colimaStartVerifyTimeout)
        while true {
            if ProcessRunner.colimaStatus(env) == 0 { return true }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        log("warn  colima did not come up yet; queued for retry")
        return false
    }
    /// Three-state worker lock probe: `.error` (unreadable lock file) must never be treated as free.
    func workerLockState() -> FileLock.State {
        FileLock.probeState(path: env.workerLockFile)
    }
    func workerLockIsFree() -> Bool {
        workerLockState() == .free
    }
    func readPID(_ url: URL) -> Int32? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        // Require one complete, valid record: digits with an optional single trailing newline.
        // Rejects garbage, partial/multiple lines and whitespace-padded data.
        var body = text
        if body.hasSuffix("\n") { body.removeLast() }
        guard !body.isEmpty, body.count <= 10,
              body.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
              let value = Int32(body), value > 1 else { return nil }
        return value
    }
    /// Liveness check that never takes the worker's lock (which could make it exit on startup).
    /// A lock file that cannot be probed is treated as busy (safe side).
    func workerRunning() -> Bool {
        if workerLockState() == .error { return true }
        return validRolePID(env.workerLockFile, role: "--restore-worker") != nil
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
    /// True when the pid still is the exact process captured in `identity` (same executable,
    /// start time) and its argv still carries `role` — required before escalating to SIGKILL.
    func isSameRoleProcess(_ identity: ProcessTable.ProcIdentity, role: String) -> Bool {
        guard ProcessTable.matches(identity) else { return false }
        return ProcessTable.arguments(of: identity.pid).contains(role)
    }
    /// Live processes in `pgid` that were started at or after the worker's own start time
    /// (`workerStart`). Used to confirm that no orphaned synchronous child (e.g. a hook that
    /// ignores SIGTERM) survives after the worker lock was released.
    func liveProcessGroupMembers(pgid: Int32, workerStart: ProcessTable.ProcIdentity?) -> [ProcessTable.ProcIdentity] {
        let me = getpid()
        var out: [ProcessTable.ProcIdentity] = []
        for pid in ProcessTable.allPIDs() where pid > 1 && pid != me {
            guard ProcessTable.processGroup(of: pid) == pgid,
                  let id = ProcessTable.identity(of: pid), ProcessTable.matches(id) else { continue }
            if let workerStart {
                if id.startSec < workerStart.startSec { continue }
                if id.startSec == workerStart.startSec && id.startUsec < workerStart.startUsec { continue }
            }
            out.append(id)
        }
        return out
    }
    /// Kill a running restore worker (its whole process group, so orphaned hermes/colima children
    /// die too) and wait for its lock. Retries briefly if the worker holds the lock before its
    /// PID has been written, and never signals a process that is not our worker. Success also
    /// requires that no process in the worker's process group is still alive: a child that
    /// ignores SIGTERM keeps the group alive after the worker lock was released.
    @discardableResult
    func stopWorker(waitUpTo: TimeInterval = 1.5) -> Bool {
        let initial = workerLockState()
        if initial == .error { return false }
        if initial == .free { return true }
        let pidDeadline = Date().addingTimeInterval(min(0.4, waitUpTo))
        var target: (pid: Int32, identity: ProcessTable.ProcIdentity)?
        while Date() < pidDeadline {
            let state = workerLockState()
            if state == .free { return true }
            if state == .error { return false }
            if let p = validRolePID(env.workerLockFile, role: "--restore-worker"),
               let id = ProcessTable.identity(of: p) {
                target = (p, id)
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if target == nil,
           let p = validRolePID(env.workerLockFile, role: "--restore-worker"),
           let id = ProcessTable.identity(of: p) {
            target = (p, id)
        }
        guard let target else {
            // No verifiable worker pid yet: only report success when the lock really is free.
            return workerLockState() == .free
        }
        let isGroupLeader = ProcessTable.processGroup(of: target.pid) == target.pid
        func stopped() -> Bool {
            guard workerLockState() == .free else { return false }
            guard isGroupLeader else { return true }
            return liveProcessGroupMembers(pgid: target.pid, workerStart: target.identity).isEmpty
        }
        func killGroup(_ signal: Int32) {
            if isGroupLeader { kill(-target.pid, signal) }
        }
        killGroup(SIGTERM)
        kill(target.pid, SIGTERM)
        let deadline = Date().addingTimeInterval(waitUpTo)
        while Date() < deadline {
            if stopped() { return true }
            if workerLockState() == .error { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if stopped() { return true }
        let afterWait = workerLockState()
        if afterWait == .error { return false }
        if afterWait == .free {
            // The worker exited on SIGTERM but a synchronous child in its group survived:
            // confirm/kill the verified group members before declaring the worker stopped.
            let survivors = isGroupLeader
                ? liveProcessGroupMembers(pgid: target.pid, workerStart: target.identity) : []
            if survivors.isEmpty { return true }
            for member in survivors where ProcessTable.matches(member) {
                kill(member.pid, SIGKILL)
            }
            let hardDeadline = Date().addingTimeInterval(0.5)
            while Date() < hardDeadline {
                if stopped() { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return stopped()
        }
        // Escalate only when the pid is still the exact worker process we signalled: a reused
        // pid (old worker exited, unrelated process took its pid) must never be killed.
        if isSameRoleProcess(target.identity, role: "--restore-worker") {
            killGroup(SIGKILL)
            kill(target.pid, SIGKILL)
            let hardDeadline = Date().addingTimeInterval(0.5)
            while Date() < hardDeadline {
                if stopped() { return true }
                if workerLockState() == .error { return false }
                Thread.sleep(forTimeInterval: 0.05)
            }
        } else if let live = validRolePID(env.workerLockFile, role: "--restore-worker"),
                  let liveID = ProcessTable.identity(of: live),
                  isSameRoleProcess(liveID, role: "--restore-worker") {
            // A fresh worker took the lock while the old one exited: signal it once (identity was
            // verified just now), never escalate against a process we did not capture.
            if ProcessTable.processGroup(of: live) == live { kill(-live, SIGTERM) }
            kill(live, SIGTERM)
            let retryDeadline = Date().addingTimeInterval(min(waitUpTo, 0.5))
            while Date() < retryDeadline {
                if stopped() { return true }
                if workerLockState() == .error { return false }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        // Final confirmation: lock free AND (for a group leader) no surviving group members.
        if stopped() { return true }
        if workerLockState() == .free, isGroupLeader {
            let survivors = liveProcessGroupMembers(pgid: target.pid, workerStart: target.identity)
            if !survivors.isEmpty {
                for member in survivors where ProcessTable.matches(member) { kill(member.pid, SIGKILL) }
                let hardDeadline = Date().addingTimeInterval(0.5)
                while Date() < hardDeadline {
                    if stopped() { return true }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            return stopped()
        }
        return workerLockState() == .free && stopped()
    }
}
