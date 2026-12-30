import Combine
import Foundation
import SwiftUI
@preconcurrency import GameConsoleCore

// MARK: - Menu bar appearance

enum MenuTint: Equatable {
    case normal
    case green
}

/// Runs a main-actor closure on the main thread. Every caller is a main-queue callback
/// (timers added to RunLoop.main, DispatchQueue.main.async, engine progress blocks).
func onMain(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(body)
        }
    }
}

// MARK: - DashboardModel

/// Single source of truth for the menu-bar item and the SwiftUI dashboard.
///
/// Energy rules:
/// - All metrics come from the in-process `Sampler`; this layer never spawns subprocesses.
/// - Panel closed: no timers and no sampling; `JobStore` posts a distributed notification when
///   `game-mode.json` changes and the icon flips only when the on/off state changes.
/// - Panel open: ONE `samplePanel` call per 2 s tick (single process-table snapshot: metrics +
///   llama/colima detection + top-process CPU% delta) plus `engine.status()`; process sampling
///   stops as soon as the panel closes.
/// - Refreshes never overlap (`refreshing` flag); a request that arrives mid-flight is coalesced
///   into one follow-up pass. Sampling continues while a game-mode action is busy.
@MainActor
final class DashboardModel: ObservableObject {
    // MARK: Published state
    @Published private(set) var metrics = SystemMetrics()
    @Published private(set) var topProcs: [ProcSample] = []
    @Published private(set) var status = StatusReport(
        state: nil, pending: 0, workerRunning: false, jobs: [],
        protectedIds: [], protectedNames: []
    )
    @Published private(set) var busy = false
    @Published private(set) var stage: ProgressStage?
    @Published private(set) var actionOutput = ""
    @Published private(set) var panelOpen = false
    /// Settings page replaces the dashboard inside the same popover.
    @Published private(set) var showingSettings = false
    /// Persistent preferences shared with the CLI (`game-console-settings.json`).
    @Published private(set) var settings: ConsoleSettings
    @Published private(set) var launchAtLogin: Bool
    /// Error text for the settings page (e.g. settings could not be saved).
    @Published private(set) var settingsNote: String?
    /// Process awaiting confirmation before termination when 结束进程前确认 is on.
    @Published private(set) var killCandidate: ProcSample?
    static let residentCPUDefaultsKey = "residentCPUSampling"
    /// Supplied by the status-bar controller: true while the popover is actually on screen.
    var panelVisibleProvider: (() -> Bool)?
    /// Menu-bar item inputs. Not @Published: updating them must not invalidate the hidden
    /// SwiftUI dashboard (that redraw cost is the difference between ~0.02% and ~0.003% idle CPU).
    /// Icon-only by design — no live G/C title, so the status item never changes width.
    private(set) var menuTint: MenuTint = .normal
    /// Invoked on the main thread when any of the menu-bar properties changed.
    var onMenuAppearanceChange: (() -> Void)?
    private var menuGameOn = false
    // MARK: Dependencies & constants
    private let sampler = Sampler()
    private let engine: GameEngine
    /// Serial queue that owns every `Sampler` call so delta baselines never race.
    private let samplingQueue = DispatchQueue(
        label: "com.gameconsole.app.sampling",
        qos: .userInitiated
    )
    /// Processes that are never offered for one-click termination.
    private static let systemCriticalNames: Set<String> = [
        "WindowServer", "loginwindow", "Dock", "Finder",
        "SystemUIServer", "ControlCenter", "NotificationCenter", "kernel_task"
    ]
    // MARK: Timers & refresh flags
    private var activeTimer: Timer?    // panel-open cadence (settings.refreshInterval)
    private var residentTimer: DispatchSourceTimer?  // 1 s CPU-only baseline while closed (opt-in)
    private var modeObserver: NSObjectProtocol?
    private var restoreFailObserver: NSObjectProtocol?
    private var lastReminderKey = ""
    private var started = false
    private var refreshing = false
    private var pendingRefresh = false
    private var fastPrimeScheduled = false
    private var fastPrimeAttempts = 0
    // MARK: Init
    init(env: HermesEnv = .current()) {
        self.engine = GameEngine(env: env)
        var initial = SettingsStore.load(env)
        // One-time migration from the v1.1.0 UserDefaults-only resident toggle.
        if !FileManager.default.fileExists(atPath: env.settingsFile.path),
           UserDefaults.standard.bool(forKey: Self.residentCPUDefaultsKey) {
            initial.residentCPUSampling = true
            SettingsStore.save(env, initial)
        }
        self.settings = initial.normalized()
        self.launchAtLogin = LoginItem.isEnabled
    }
    // MARK: Derived state
    var language: AppLanguage {
        AppLanguage(rawValue: settings.language) ?? .system
    }
    func loc(_ zh: String, _ en: String) -> String {
        language.pick(zh, en)
    }
    var isGameOn: Bool {
        if panelOpen { return status.state?.on == true }
        return menuGameOn
    }
    /// False when colima is not installed at all (as opposed to installed but stopped).
    var colimaInstalled: Bool { engine.env.colimaBin != nil }
    // MARK: Lifecycle
    /// Done at launch: applies the current mode and listens for mode changes posted by any
    /// process (the CLI or this app's engine) — no idle polling timer at all.
    func start() {
        guard !started else { return }
        started = true
        apply(status: engine.status())
        _ = engine.rearmRestoreWorkerIfNeeded()
        if !engine.rearmGuardIfNeeded() {
            actionOutput = loc("守护进程未能自动启动，请运行 game-mode on 重新启用。",
                               "Guard could not be restarted automatically; run `game-mode on` to re-arm.")
        }
        updateMenuAppearance()
        if modeObserver == nil {
            modeObserver = DistributedNotificationCenter.default().addObserver(
                forName: .gameConsoleModeChanged, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.modeChangedExternally()
                }
            }
        }
        if restoreFailObserver == nil {
            restoreFailObserver = DistributedNotificationCenter.default().addObserver(
                forName: .gameConsoleRestoreFailed, object: nil, queue: .main
            ) { [weak self] note in
                let info = note.userInfo
                MainActor.assumeIsolated {
                    self?.handleRestoreFailure(info)
                }
            }
        }
        // One cheap baseline prime at launch so the first panel open has a CPU delta even when
        // resident sampling is off; no timer is added.
        samplingQueue.async { [sampler] in sampler.sampleCPUOnly() }
        updateResidentTimer()
    }
    /// Called by the popover delegate when the panel opens.
    func panelOpened() {
        guard !panelOpen else { return }
        panelOpen = true
        topProcs = []
        fastPrimeScheduled = false
        fastPrimeAttempts = 0
        refreshAll()
        startActiveTimer()
        updateResidentTimer()
    }
    /// Called by the popover delegate when the panel closes.
    func panelClosed() {
        guard panelOpen else { return }
        panelOpen = false
        showingSettings = false
        fastPrimeScheduled = false
        fastPrimeAttempts = 0
        stopActiveTimer()
        refreshClosed()
        updateResidentTimer()
    }
    // MARK: Settings
    func openSettings() {
        guard !showingSettings else { return }
        showingSettings = true
        // The settings page has no live gauges: stop sampling entirely while it is open.
        stopActiveTimer()
    }
    func closeSettings() {
        guard showingSettings else { return }
        showingSettings = false
        if panelOpen {
            refreshAll()
            startActiveTimer()
        }
    }
    /// Two-way SwiftUI binding for one field of `settings` (saved on every change).
    func settingBinding<T>(_ keyPath: WritableKeyPath<ConsoleSettings, T>) -> Binding<T> {
        Binding(
            get: { [weak self] in self?.settings[keyPath: keyPath] ?? ConsoleSettings()[keyPath: keyPath] },
            set: { [weak self] newValue in self?.updateSettings { $0[keyPath: keyPath] = newValue } }
        )
    }
    func updateSettings(_ transform: (inout ConsoleSettings) -> Void) {
        let old = settings
        let outcome = SettingsStore.updating(engine.env, current: old, transform)
        guard outcome.saved else {
            // A failed save must roll the UI back to the persisted settings: the engine keeps
            // reading the old file, so showing the new toggle would misreport what will run.
            settings = outcome.settings
            settingsNote = loc("设置保存失败：无法写入状态目录",
                               "Could not save settings: state folder is not writable")
            return
        }
        settingsNote = nil
        let next = outcome.settings
        guard next != old else { return }
        settings = next
        if next.refreshInterval != old.refreshInterval, panelOpen, !showingSettings {
            startActiveTimer()
        }
        updateResidentTimer()
        if next.reminderHours != old.reminderHours {
            syncReminder(state: status.state)
        } else if next.language != old.language {
            syncReminder(state: status.state)
        }
    }
    func resetSettings() {
        updateSettings { $0 = ConsoleSettings() }
    }
    func setLaunchAtLogin(_ on: Bool) {
        let ok = LoginItem.setEnabled(on)
        launchAtLogin = LoginItem.isEnabled
        if !ok || launchAtLogin != on {
            settingsNote = loc("无法修改登录项：LaunchAgents 目录不可写",
                               "Could not update the login item: LaunchAgents folder is not writable")
        } else {
            settingsNote = nil
        }
    }
    /// Resident CPU sampling only runs while the panel is closed; open-panel sampling already
    /// refreshes the baseline, so keeping both would only waste wakeups.
    private func updateResidentTimer() {
        let shouldRun = settings.residentCPUSampling && !panelOpen && started
        if shouldRun {
            guard residentTimer == nil else { return }
            let sampler = self.sampler
            // Same serial queue as panel sampling: delta baselines never race each other.
            let timer = DispatchSource.makeTimerSource(queue: samplingQueue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(120))
            timer.setEventHandler { sampler.sampleCPUOnly() }
            timer.resume()
            residentTimer = timer
            samplingQueue.async { sampler.sampleCPUOnly() }
        } else if let timer = residentTimer {
            timer.cancel()
            residentTimer = nil
        }
    }
    /// Schedules/cancels the one-shot timeout reminder and remembers the last key so the 2 s
    /// panel refresh does not re-schedule an identical notification.
    private func syncReminder(state: GameState?) {
        let hours = settings.reminderHours
        let on = state?.on == true && hours > 0
        let since = state?.since ?? ""
        let key = on ? "\(since)|\(hours)|\(settings.language)" : "off"
        guard key != lastReminderKey else { return }
        lastReminderKey = key
        guard on, let date = JobTime.parse(since) else {
            Notifier.shared.cancelTimeout()
            return
        }
        Notifier.shared.scheduleTimeout(
            hours: hours, since: date,
            title: loc("游戏模式提醒", "Game Mode Reminder"),
            body: loc("游戏模式已开启 \(hours) 小时，记得退出并恢复定时任务和本地模型。",
                      "Game mode has been on for \(hours) h — remember to exit and restore scheduled tasks and local models.")
        )
    }
    private func handleRestoreFailure(_ info: [AnyHashable: Any]?) {
        guard settings.notifyRestoreFailure else { return }
        let jobID = (info?["id"] as? String) ?? ""
        let name = (info?["name"] as? String) ?? jobID
        Notifier.shared.notify(
            id: "com.gameconsole.app.restore.\(jobID)",
            title: loc("定时任务恢复失败", "Scheduled task restore failed"),
            body: loc("\(name) 未能自动恢复。请运行 game-mode off --now 或手动恢复该任务。",
                      "\(name) could not be restored automatically. Run `game-mode off --now` or resume it manually.")
        )
    }
    // MARK: Timers
    private func modeChangedExternally() {
        if panelOpen {
            refreshAll()
            return
        }
        let report = engine.status()
        menuGameOn = report.state?.on == true
        updateMenuAppearance()
        syncReminder(state: report.state)
    }
    private func startActiveTimer() {
        activeTimer?.invalidate()
        let interval = max(1, settings.refreshInterval)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            onMain { self?.activeTick() }
        }
        timer.tolerance = min(0.4, interval * 0.2)
        RunLoop.main.add(timer, forMode: .common)
        activeTimer = timer
    }
    private func stopActiveTimer() {
        activeTimer?.invalidate()
        activeTimer = nil
    }
    private func activeTick() {
        guard panelOpen, !showingSettings else { return }
        if let provider = panelVisibleProvider, !provider() {
            // Safety net: a dismissal path that skipped the delegate callback must not leave
            // the 2 s sampling loop running.
            panelClosed()
            return
        }
        refreshAll()
    }
    // MARK: Refresh
    /// Full refresh while the panel is open: system metrics, top processes and engine status.
    /// Runs even while a game-mode action is busy so the gauges keep showing the live effect.
    /// Falls back to the closed-panel refresh if the panel is no longer open, so process
    /// sampling can never outlive the panel.
    func refreshAll() {
        guard panelOpen else {
            refreshClosed()
            return
        }
        guard !refreshing else {
            pendingRefresh = true
            return
        }
        refreshing = true
        pendingRefresh = false
        let sampler = self.sampler
        let engine = self.engine
        samplingQueue.async { [weak self] in
            let (metrics, procs, topReset) = sampler.samplePanel(limit: 16)
            let status = engine.status()
            onMain {
                guard let self else { return }
                self.apply(metrics: metrics)
                self.mergeTopProcesses(procs, reset: topReset)
                self.apply(status: status)
                self.finishRefresh()
            }
        }
    }
    /// Closed-panel refresh: one tiny state-file read on the main thread (no sampling, no queue
    /// hop) and the status item is only touched if the game-mode on/off state actually flipped.
    func refreshClosed() {
        guard !panelOpen else { return }
        applyClosed(gameOn: engine.isGameModeOn())
    }
    private func finishRefresh() {
        refreshing = false
        guard pendingRefresh else { return }
        pendingRefresh = false
        if panelOpen {
            refreshAll()
        } else {
            refreshClosed()
        }
    }
    // MARK: Applying samples
    private func apply(metrics newMetrics: SystemMetrics) {
        // A reset/stale CPU baseline returns nil; keep the last shown value until the fast
        // follow-up sample (~250 ms) supplies the new delta instead of flashing an em dash.
        var merged = newMetrics
        if merged.cpuPct == nil { merged.cpuPct = metrics.cpuPct }
        if merged.freeMemPct == nil { merged.freeMemPct = metrics.freeMemPct }
        if merged.memUsedPct == nil { merged.memUsedPct = metrics.memUsedPct }
        // GPU pct and GPU memory are a device-paired cache owned by Sampler; never backfill
        // them independently or device B's load can be shown with device A's memory.
        if metrics != merged { metrics = merged }
        if panelOpen, newMetrics.cpuPct == nil { scheduleFastPrime() }
    }
    /// When the CPU baseline had to be re-established, take a second sample shortly afterwards
    /// so the first real value appears in ~250 ms instead of waiting for the regular refresh.
    private func scheduleFastPrime() {
        guard panelOpen, !showingSettings, !fastPrimeScheduled, fastPrimeAttempts < 5 else { return }
        fastPrimeScheduled = true
        fastPrimeAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.fastPrimeScheduled = false
            guard self.panelOpen, !self.showingSettings else { return }
            self.refreshAll()
        }
    }
    private func apply(status newStatus: StatusReport) {
        if status != newStatus { status = newStatus }
        menuGameOn = newStatus.state?.on == true
        updateMenuAppearance()
        syncReminder(state: newStatus.state)
    }
    /// Closed-panel update: touches only non-published menu-bar state.
    private func applyClosed(gameOn: Bool) {
        menuGameOn = gameOn
        updateMenuAppearance()
    }
    /// Filters system-critical processes and our own executable. Remembers the last non-empty
    /// list so the panel does not flicker to "采样中…" when a delta sample comes back empty.
    private func mergeTopProcesses(_ samples: [ProcSample], reset: Bool) {
        if reset {
            // Fresh baseline (first tick after open / wake): stale percentages must not linger.
            if !topProcs.isEmpty { topProcs = [] }
            return
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let filtered = samples.filter { proc in
            if proc.pid == ownPID { return false }
            if proc.name.caseInsensitiveCompare("GameConsole") == .orderedSame { return false }
            return !Self.systemCriticalNames.contains(proc.name)
        }
        guard !filtered.isEmpty else { return }
        if topProcs != filtered { topProcs = filtered }
    }
    private func updateMenuAppearance() {
        // Same outline symbol in both modes (the .fill variant renders blank in the menu bar);
        // green tint signals game mode.
        let tint: MenuTint = menuGameOn ? .green : .normal
        guard menuTint != tint else { return }
        menuTint = tint
        onMenuAppearanceChange?()
    }
    // MARK: Actions
    private func progressHandler() -> (ProgressStage) -> Void {
        { [weak self] newStage in
            onMain { self?.setStage(newStage) }
        }
    }
    private func runAction(_ work: @escaping (GameEngine, @escaping (ProgressStage) -> Void) -> ActionResult) {
        guard !busy else { return }
        let engine = self.engine
        let progress = progressHandler()
        beginAction()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = work(engine, progress)
            onMain { self?.finishAction(result) }
        }
    }
    func toggleGameMode() {
        let turningOff = isGameOn
        runAction { engine, progress in
            turningOff ? engine.turnOff(now: false, progress: progress)
                : engine.turnOn(dryRun: false, progress: progress)
        }
    }
    func resumeQueueNow() {
        runAction { engine, progress in engine.resumeQueueNow(progress: progress) }
    }
    func isProtected(_ job: JobInfo) -> Bool {
        status.protectedIds.contains(job.id) || status.protectedNames.contains(job.name)
    }
    private var pendingProtect: Set<String> = []
    func toggleProtect(_ job: JobInfo) {
        guard !busy, !pendingProtect.contains(job.id) else { return }
        pendingProtect.insert(job.id)
        let engine = self.engine
        let makeProtected = !isProtected(job)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = engine.setProtected(jobID: job.id, name: job.name, protected: makeProtected)
            let fresh = engine.status()
            onMain {
                guard let self else { return }
                self.pendingProtect.remove(job.id)
                self.apply(status: fresh)
                if !ok {
                    self.actionOutput = self.loc("无法修改保护 \(job.name)（操作被占用或写入失败）",
                                                 "Could not change protection for \(job.name) (busy or write failed)")
                }
            }
        }
    }
    func requestTerminate(_ proc: ProcSample) {
        guard !busy else { return }
        if settings.confirmBeforeKill {
            killCandidate = proc
        } else {
            terminateProcess(proc)
        }
    }
    func confirmKill() {
        guard let proc = killCandidate else { return }
        killCandidate = nil
        terminateProcess(proc)
    }
    func cancelKill() {
        killCandidate = nil
    }
    func terminateProcess(_ proc: ProcSample) {
        guard !busy else { return }
        let pid = proc.pid
        let name = proc.name
        let path = proc.path
        let startSec = proc.startSec
        let startUsec = proc.startUsec
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = GameEngine.terminate(pid: pid, expectedPath: path,
                                              startSec: startSec, startUsec: startUsec)
            onMain {
                guard let self else { return }
                switch result {
                case .exited:
                    self.topProcs.removeAll { $0.pid == pid }
                    self.actionOutput = self.loc("已结束 \(name)", "Ended \(name)")
                case .stillRunning:
                    self.actionOutput = self.loc("已发送结束请求给 \(name)",
                                                 "End request sent to \(name)")
                case .identityMismatch:
                    self.actionOutput = self.loc("\(name) 已退出或已变为其他进程",
                                                 "\(name) exited or is a different process")
                case .signalFailed:
                    self.actionOutput = self.loc("无法结束 \(name)", "Could not end \(name)")
                }
                self.refreshAll()
            }
        }
    }
    // MARK: Action helpers
    private func beginAction() {
        busy = true
        stage = nil
    }
    private func setStage(_ newStage: ProgressStage) {
        if stage != newStage { stage = newStage }
    }
    private func finishAction(_ result: ActionResult) {
        busy = false
        stage = nil
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = text.count > 800 ? String(text.suffix(800)) : text
        if clipped.isEmpty {
            actionOutput = result.ok ? loc("完成", "Done") : loc("操作失败", "Action failed")
        } else {
            actionOutput = clipped
        }
        refreshAll()
    }
}
