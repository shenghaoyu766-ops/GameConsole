import GameConsoleCore
import SwiftUI

// MARK: - DashboardView

/// Root SwiftUI panel. Fixed 392 pt width; height is driven by content so the popover can
/// size itself through `NSHostingController.sizingOptions = [.preferredContentSize]`.
struct DashboardView: View {
    @ObservedObject var model: DashboardModel
    var body: some View {
        Group {
            if model.showingSettings {
                SettingsView(model: model)
            } else {
                dashboard
            }
        }.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12).frame(width: 392)
        .fixedSize(horizontal: false, vertical: true).background(
            VisualEffectView(material: .popover, blendingMode: .behindWindow).ignoresSafeArea()
        ).environment(\.appLanguage, model.language).alert(
            lang.pick("结束进程？", "End process?"),
            isPresented: Binding(
                get: { model.killCandidate != nil },
                set: { if !$0 { model.cancelKill() } }
            )
        ) {
            Button(lang.pick("取消", "Cancel"), role: .cancel) { model.cancelKill() }
            Button(lang.pick("结束", "End"), role: .destructive) { model.confirmKill() }
        } message: {
            if let proc = model.killCandidate {
                Text(lang.pick("将结束 \(proc.name)（PID \(proc.pid)）。未保存的工作可能丢失。",
                               "This will end \(proc.name) (PID \(proc.pid)). Unsaved work may be lost."))
            }
        }
    }
    private var lang: AppLanguage { model.language }
    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 13) {
            header
            gauges
            metaChips
            actions
            jobsSection
            modelsSection
            processesSection
            if !model.actionOutput.isEmpty {
                logSection
            }
            footer
        }
    }
    // MARK: Header
    private var tileTint: Color {
        model.isGameOn ? .green : .accentColor
    }
    private var header: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tileTint.opacity(0.15))
                .frame(width: 34, height: 34).overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(tileTint.opacity(0.22), lineWidth: 0.8)
                ).overlay(
                    Image(systemName: model.isGameOn ? "gamecontroller.fill" : "gamecontroller")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(tileTint)
                )
            Text("Game Console").font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(.primary).fixedSize()
            Text("v1.4.2").font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 1.5)
                .background(Capsule().fill(Color.primary.opacity(0.055))).fixedSize()
            Spacer(minLength: 4)
            statusPill
            HeaderIconButton(systemName: "arrow.clockwise", label: lang.pick("立即刷新", "Refresh now")) {
                model.refreshAll()
            }
            HeaderIconButton(systemName: "gearshape", label: lang.pick("设置", "Settings")) {
                model.openSettings()
            }
        }
    }
    @ViewBuilder
    private var statusPill: some View {
        if model.isGameOn {
            HStack(spacing: 5) {
                Circle().fill(Color.green).frame(width: 6, height: 6)
                Text(lang.pick("游戏模式", "Game Mode")).font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.green)
            }.padding(.horizontal, 9).padding(.vertical, 4.5)
            .background(Capsule().fill(Color.green.opacity(0.14)))
            .overlay(Capsule().strokeBorder(Color.green.opacity(0.28), lineWidth: 0.8)).fixedSize()
        } else {
            Text(lang.pick("正常", "Normal")).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 4.5)
                .background(Capsule().fill(Color.primary.opacity(0.055))).fixedSize()
        }
    }
    // MARK: Hero gauges
    private var gauges: some View {
        HStack(alignment: .top, spacing: 2) {
            RingGauge(title: "CPU", value: model.metrics.cpuPct, precision: 1, kind: .cpu)
            RingGauge(title: "GPU", value: model.metrics.gpuPct.map(Double.init), kind: .gpu)
            RingGauge(title: lang.pick("内存", "Memory"),
                      value: model.metrics.memUsedPct.map(Double.init), kind: .memory)
        }.frame(maxWidth: .infinity)
    }
    // MARK: Meta chips
    private var metaChips: some View {
        FlowLayout(spacing: 5, lineSpacing: 4) {
            chip("\(lang.pick("GPU 内存", "GPU Memory")) \(Fmt.gpuMemory(model.metrics.gpuMemBytes))", color: .secondary)
            dotSeparator
            chip("Swap \(swapText)", color: .secondary)
            dotSeparator
            colimaChip
            if model.status.hasPendingWork {
                dotSeparator
                chip(queueChipText, color: .orange)
            }
        }.padding(.horizontal, 2)
    }
    private var swapText: String {
        let trimmed = model.metrics.swapUsed.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "—" : trimmed
    }
    @ViewBuilder
    private var colimaChip: some View {
        if !model.colimaInstalled {
            chip(lang.pick("colima 未安装", "colima not installed"), color: .secondary)
        } else {
            switch model.metrics.colimaActivity {
            case .running:
                chip(lang.pick("colima 运行中", "colima running"), color: .orange)
            case .stopped:
                chip(lang.pick("colima 已停", "colima stopped"), color: .secondary)
            case .unknown:
                chip(lang.pick("colima 状态未知", "colima unknown"), color: .secondary)
            }
        }
    }
    private func chip(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: 10.5, weight: .medium)).foregroundStyle(color).fixedSize()
    }
    private var queueChipText: String {
        var parts: [String] = []
        if model.status.pending > 0 { parts.append("\(model.status.pending)") }
        if model.status.colimaPending { parts.append("colima") }
        if model.status.gatewayPending { parts.append(lang.pick("网关", "gateway")) }
        let detail = parts.isEmpty ? "\(model.status.pending)" : parts.joined(separator: " · ")
        return "\(lang.pick("恢复排队", "Restore queue")) \(detail)"
    }
    private var dotSeparator: some View {
        Text("·").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.tertiary).fixedSize()
    }
    // MARK: Primary action
    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    model.toggleGameMode()
                } label: {
                    Label(
                        model.isGameOn ? lang.pick("退出游戏模式", "Exit Game Mode")
                                       : lang.pick("进入游戏模式", "Enter Game Mode"),
                        systemImage: model.isGameOn ? "arrow.uturn.backward" : "gamecontroller"
                    ).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 7).contentShape(Rectangle())
                }.buttonStyle(PrimaryButtonStyle(color: model.isGameOn ? .blue : .green)).disabled(model.busy)
            }
            if model.status.state == nil && model.status.hasPendingWork {
                Button {
                    model.resumeQueueNow()
                } label: {
                    Label(lang.pick("立即恢复全部", "Restore All Now"), systemImage: "arrow.uturn.backward")
                        .font(.system(size: 12, weight: .semibold)).frame(maxWidth: .infinity)
                        .padding(.vertical, 1)
                }.buttonStyle(.bordered).controlSize(.regular).tint(.orange).disabled(model.busy)
            }
            if model.busy {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(model.stage?.displayLabel(lang) ?? lang.pick("执行中…", "Working…"))
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 10).padding(.vertical, 7).card(radius: 9)
            }
        }
    }
    // MARK: Jobs
    private var jobsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeader(lang.pick("定时任务", "Scheduled Tasks"),
                          detail: lang.pick("\(model.status.jobs.count) 项", "\(model.status.jobs.count) jobs"))
            let jobs = model.status.jobs
            if jobs.isEmpty {
                emptyRow(lang.pick("暂无定时任务", "No scheduled tasks"))
            } else if jobs.count > 4 {
                ScrollView(.vertical, showsIndicators: true) {
                    jobsList(jobs)
                }.frame(height: 156).card()
            } else {
                jobsList(jobs).card()
            }
        }
    }
    private func jobsList(_ jobs: [JobInfo]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(jobs.enumerated()), id: \.element.id) { index, job in
                JobRow(
                    job: job,
                    pausedByGameMode: isPausedByGameMode(job),
                    isProtected: model.isProtected(job),
                    disabled: model.busy,
                    onToggleProtect: { model.toggleProtect(job) }
                )
                if index < jobs.count - 1 {
                    RowDivider()
                }
            }
        }
    }
    private func isPausedByGameMode(_ job: JobInfo) -> Bool {
        guard let state = model.status.state, state.on, !job.enabled else { return false }
        return state.pausedJobs.contains { $0.id == job.id }
    }
    // MARK: Local models
    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeader(lang.pick("本地模型", "Local Models"),
                          detail: lang.pick("\(model.metrics.llama.count) 个 runner", "\(model.metrics.llama.count) runners"))
            let runners = Array(model.metrics.llama.prefix(3))
            if runners.isEmpty {
                emptyRow(lang.pick("无运行中的本地模型", "No running local models"))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(runners.enumerated()), id: \.element.id) { index, runner in
                        HStack(spacing: 8) {
                            Text(runner.name).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                .truncationMode(.middle).help(runner.path)
                            Spacer(minLength: 6)
                            Text(Fmt.bytes(runner.rssBytes))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary).fixedSize()
                        }.padding(.horizontal, 10).padding(.vertical, 5.5)
                        if index < runners.count - 1 {
                            RowDivider(leading: 10)
                        }
                    }
                }.card()
            }
        }
    }
    // MARK: Top processes
    private var processesSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeader(lang.pick("占用最高", "Top Processes"),
                          trailingHint: lang.pick("当前用户 · 可一键结束", "Current user · one-click end"))
            let procs = Array(model.topProcs.prefix(3))
            if procs.isEmpty {
                emptyRow(lang.pick("采样中…", "Sampling…"))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(procs.enumerated()), id: \.element.id) { index, proc in
                        ProcessRow(proc: proc, disabled: model.busy) {
                            model.requestTerminate(proc)
                        }
                        if index < procs.count - 1 {
                            RowDivider(leading: 10)
                        }
                    }
                }.card()
            }
        }
    }
    // MARK: Action log
    private var logSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeader(lang.pick("最近操作", "Recent Actions"))
            Text(model.actionOutput).font(.system(size: 10, weight: .regular, design: .monospaced))
                .foregroundStyle(.secondary).lineLimit(5).truncationMode(.tail).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 8).card()
        }
    }
    // MARK: Footer
    private var footer: some View {
        VStack(spacing: 8) {
            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 0.8)
            HStack(spacing: 8) {
                QuitButton()
                Spacer(minLength: 8)
                Text("game-mode on | off | status")
                    .font(.system(size: 9.5, weight: .regular, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(1).fixedSize()
            }.padding(.horizontal, 2)
        }.padding(.top, 1)
    }
    // MARK: Shared bits
    private func emptyRow(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
            .card()
    }
}

// MARK: - PrimaryButtonStyle

/// Prominent fill that keeps its colour even when the popover window is not key, so opening the
/// panel never needs to steal app focus from a game.
struct PrimaryButtonStyle: ButtonStyle {
    let color: Color
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color.opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1.0) : 0.45))
            ).contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - JobRow

struct JobRow: View {
    let job: JobInfo
    let pausedByGameMode: Bool
    let isProtected: Bool
    let disabled: Bool
    let onToggleProtect: () -> Void
    @Environment(\.appLanguage) private var language
    private var dotColor: Color {
        if pausedByGameMode { return .orange }
        if job.enabled && !job.isPaused { return .green }
        return Color.secondary.opacity(0.45)
    }
    private var timeText: String {
        if pausedByGameMode, let schedule = job.scheduleDisplay, !schedule.isEmpty {
            return schedule
        }
        return JobTime.shortLabel(for: job)
    }
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 6.5, height: 6.5)
            Text(job.name).font(.system(size: 12, weight: .medium))
                .foregroundStyle(job.isPaused && !pausedByGameMode ? .secondary : .primary).lineLimit(1)
                .truncationMode(.middle).help(job.name)
            Spacer(minLength: 6)
            Text(timeText).font(.system(size: 11, weight: .regular)).monospacedDigit()
                .foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Button(action: onToggleProtect) {
                Image(systemName: isProtected ? "shield.fill" : "shield")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isProtected ? Color.orange : Color.secondary).frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.45 : 1)
            .help(language.pick("游戏模式下保护此任务（不暂停）", "Protect this task in game mode (never pause)"))
            .accessibilityLabel(isProtected
                ? language.pick("取消保护 \(job.name)", "Unprotect \(job.name)")
                : language.pick("保护 \(job.name)", "Protect \(job.name)"))
        }.padding(.horizontal, 10).padding(.vertical, 5)
    }
}

// MARK: - ProcessRow

struct ProcessRow: View {
    let proc: ProcSample
    let disabled: Bool
    let onTerminate: () -> Void
    @Environment(\.appLanguage) private var language
    private var cpuColor: Color {
        if proc.cpuPct >= 60 { return .orange }
        if proc.cpuPct >= 20 { return .primary }
        return .secondary
    }
    var body: some View {
        HStack(spacing: 8) {
            Text(proc.name).font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .help(proc.name)
            Spacer(minLength: 6)
            Text("\(Int(proc.cpuPct.rounded()))%")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced)).monospacedDigit()
                .foregroundStyle(cpuColor).frame(minWidth: 34, alignment: .trailing)
            Text(Fmt.bytes(proc.rssBytes)).font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary).frame(minWidth: 54, alignment: .trailing)
            KillButton(disabled: disabled, label: language.pick("结束 \(proc.name)", "End \(proc.name)"), action: onTerminate)
        }.padding(.horizontal, 10).padding(.vertical, 5.5)
    }
}