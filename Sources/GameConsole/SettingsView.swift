import GameConsoleCore
import SwiftUI

/// Settings page shown inside the same popover (replaces the dashboard while active).
/// Rows in 游戏模式 and 采样与性能 carry a `?` help button; 通用 rows do not.
struct SettingsView: View {
    @ObservedObject var model: DashboardModel
    @State private var showResetConfirm = false
    @State private var showHelp = false
    @State private var helpTitle = ""
    @State private var helpMessage = ""
    private var lang: AppLanguage { model.language }
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.4.2"
    }
    private var projectURL: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "GCProjectURL") as? String, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            if let note = model.settingsNote {
                Text(note).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2)
            }
            gameModeSection
            samplingSection
            generalSection
            aboutFooter
        }.alert(helpTitle, isPresented: $showHelp) {
            Button(lang.pick("知道了", "Got it"), role: .cancel) {}
        } message: { Text(helpMessage) }
    }
    private var header: some View {
        HStack(spacing: 8) {
            HeaderIconButton(systemName: "chevron.left", label: lang.pick("返回", "Back")) { model.closeSettings() }
            Text(lang.pick("设置", "Settings"))
                .font(.system(size: 16, weight: .bold, design: .rounded)).foregroundStyle(.primary)
            Spacer(minLength: 4)
        }
    }
    // MARK: Sections
    private var gameModeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(lang.pick("游戏模式", "Game Mode"))
            VStack(spacing: 0) {
                toggleRow(lang.pick("暂停定时任务", "Pause scheduled tasks"),
                          help: help(.pauseCron), isOn: model.settingBinding(\.pauseCron))
                divider
                toggleRow(lang.pick("卸载本地模型", "Unload local models"),
                          help: help(.unloadModels), isOn: model.settingBinding(\.unloadModels))
                divider
                toggleRow(lang.pick("停止 colima", "Stop colima"),
                          help: help(.stopColima), isOn: model.settingBinding(\.stopColima))
                divider
                toggleRow(lang.pick("优雅退出本地 Agent", "Quit local agents gracefully"),
                          help: help(.quitAgentApps), isOn: model.settingBinding(\.quitAgentApps))
                divider
                toggleRow(lang.pick("错峰恢复", "Staggered restore"),
                          help: help(.staggeredRestore), isOn: model.settingBinding(\.staggeredRestore))
                divider
                settingRow(lang.pick("恢复间隔", "Restore interval"),
                           help: help(.staggerSeconds), disabled: !model.settings.staggeredRestore) {
                    segmented(model.settingBinding(\.staggerSeconds), width: 150, options: [
                        (30, lang.pick("30 秒", "30s")), (60, lang.pick("60 秒", "60s")), (120, lang.pick("120 秒", "120s")),
                    ])
                }
                divider
                settingRow(lang.pick("超时提醒", "Timeout reminder"), help: help(.reminderHours)) {
                    segmented(model.settingBinding(\.reminderHours), width: 150, options: [
                        (0, lang.pick("关闭", "Off")), (2, lang.pick("2 小时", "2 h")), (4, lang.pick("4 小时", "4 h")),
                    ])
                }
                divider
                toggleRow(lang.pick("恢复失败时通知", "Notify on restore failure"),
                          help: help(.notifyRestoreFailure), isOn: model.settingBinding(\.notifyRestoreFailure))
            }.card()
        }
    }
    private var samplingSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(lang.pick("采样与性能", "Sampling & Performance"))
            VStack(spacing: 0) {
                toggleRow(lang.pick("开启 CPU 常驻采样", "Enable resident CPU sampling"),
                          help: help(.residentCPUSampling), isOn: model.settingBinding(\.residentCPUSampling))
                divider
                settingRow(lang.pick("面板刷新间隔", "Panel refresh interval"), help: help(.refreshInterval)) {
                    segmented(model.settingBinding(\.refreshInterval), width: 112, options: [
                        (1.0, "1s"), (2.0, "2s"), (5.0, "5s"),
                    ])
                }
                divider
                toggleRow(lang.pick("结束进程前确认", "Confirm before ending processes"),
                          help: help(.confirmBeforeKill), isOn: model.settingBinding(\.confirmBeforeKill))
            }.card()
        }
    }
    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(lang.pick("通用", "General"))
            VStack(spacing: 0) {
                settingRow(lang.pick("登录时自动启动", "Launch at login"),
                           subtitle: lang.pick("下次登录生效", "Takes effect at next login")) {
                    Toggle("", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel(lang.pick("登录时自动启动", "Launch at login"))
                }
                divider
                settingRow(lang.pick("界面语言", "Language")) {
                    Picker("", selection: model.settingBinding(\.language)) {
                        ForEach(AppLanguage.allCases) { option in
                            Text(option.pickerLabel(ui: lang)).tag(option.rawValue)
                        }
                    }.labelsHidden().pickerStyle(.menu).controlSize(.small).frame(width: 122)
                    .accessibilityLabel(lang.pick("界面语言", "Language"))
                }
                divider
                resetRow
            }.card()
        }
    }
    private var aboutFooter: some View {
        HStack(spacing: 8) {
            Text("Game Console v\(version) · MIT")
                .font(.system(size: 10, weight: .regular, design: .monospaced)).foregroundStyle(.tertiary)
            Spacer(minLength: 6)
            if let url = projectURL {
                Link("GitHub", destination: url).font(.system(size: 10.5, weight: .medium))
                    .help(url.absoluteString)
            }
        }.padding(.horizontal, 2)
    }
    // MARK: Rows
    private var divider: some View { RowDivider(leading: 10) }
    private var resetRow: some View {
        Button { showResetConfirm = true } label: {
            Text(lang.pick("重置所有设置", "Reset all settings"))
                .font(.system(size: 12.5, weight: .medium)).foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 8)
        .alert(lang.pick("重置所有设置？", "Reset all settings?"), isPresented: $showResetConfirm) {
            Button(lang.pick("取消", "Cancel"), role: .cancel) {}
            Button(lang.pick("重置", "Reset"), role: .destructive) { model.resetSettings() }
        } message: {
            Text(lang.pick("所有偏好设置将恢复默认值；不会退出游戏模式或改动登录项。",
                           "All preferences return to their defaults. Game mode state and the login item are not changed."))
        }
    }
    private func toggleRow(_ title: String, help: String?, isOn: Binding<Bool>) -> some View {
        settingRow(title, help: help) {
            Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .accessibilityLabel(title)
        }
    }
    private func settingRow<Control: View>(
        _ title: String,
        help: String? = nil,
        subtitle: String? = nil,
        disabled: Bool = false,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.primary)
                    if let help {
                        Button {
                            helpTitle = title
                            helpMessage = help
                            showHelp = true
                        } label: {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                                .frame(width: 18, height: 18).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(lang.pick("说明", "About"))
                        .accessibilityLabel("\(lang.pick("关于", "About")) \(title)")
                    }
                }
                if let subtitle {
                    Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            control().disabled(disabled).opacity(disabled ? 0.45 : 1)
        }.padding(.horizontal, 10).padding(.vertical, 7)
    }
    private func segmented<T: Hashable>(
        _ selection: Binding<T>,
        width: CGFloat,
        options: [(T, String)]
    ) -> some View {
        Picker("", selection: selection) {
            ForEach(Array(options.enumerated()), id: \.offset) { pair in
                Text(pair.element.1).tag(pair.element.0)
            }
        }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: width)
    }
    // MARK: Help texts
    private enum HelpKey {
        case pauseCron, unloadModels, stopColima, quitAgentApps, staggeredRestore, staggerSeconds
        case reminderHours, notifyRestoreFailure, residentCPUSampling, refreshInterval, confirmBeforeKill
    }
    private func help(_ key: HelpKey) -> String {
        switch key {
        case .pauseCron:
            return lang.pick("开启游戏模式时暂停 Hermes 定时任务，并运行 game-mode-agents.json 中配置的本地任务适配器；退出时恢复。",
                             "Pause Hermes scheduled tasks and run local task hooks configured in game-mode-agents.json while game mode is on; restore them on exit.")
        case .unloadModels:
            return lang.pick("进入游戏模式时结束 llama-server 和 Splash 的本地模型进程，释放内存和显存；退出后不会自动重新启动，需按需重新加载。",
                             "Stop local model processes (llama-server and Splash) when game mode starts to free memory and GPU memory; they are not relaunched on exit — reload them on demand.")
        case .stopColima:
            return lang.pick("进入游戏模式时停止正在运行的 colima 虚拟机，退出时重新启动。",
                             "Stop the running colima VM when game mode starts and start it again on exit.")
        case .quitAgentApps:
            return lang.pick("默认关闭。开启后向检测到的本地 Agent 桌面应用/CLI 发送优雅退出请求，不强制结束，可能中断未保存工作；受 launchd 托管的 Hermes 网关会先卸载并保持离线，退出游戏模式时重新加载；其他退出的应用不会自动重开；云端任务不受影响。",
                             "Off by default. Gracefully asks detected local agent apps/CLIs to quit; never force-kills, may interrupt unsaved work; a launchd-managed Hermes gateway is unloaded and kept offline until game mode ends, then reloaded; other quit apps are not relaunched; cloud tasks are untouched.")
        case .staggeredRestore:
            return lang.pick("退出游戏模式时逐个恢复任务，避免同时恢复造成 CPU/磁盘占用突增。",
                             "Restore tasks one by one when leaving game mode to avoid a CPU/disk spike.")
        case .staggerSeconds:
            return lang.pick("错峰恢复时相邻任务之间的等待时间。",
                             "Delay between consecutive tasks during staggered restore.")
        case .reminderHours:
            return lang.pick("游戏模式开启满 2 或 4 小时后在右上角提醒退出；关闭则不提醒。",
                             "Show a top-right reminder after game mode has been on for 2 or 4 hours; Off disables it.")
        case .notifyRestoreFailure:
            return lang.pick("后台恢复多次重试失败时在右上角提醒。",
                             "Show a top-right reminder if background restore keeps failing after retries.")
        case .residentCPUSampling:
            return lang.pick("面板关闭时每秒读取 CPU 计数器，打开面板立即显示占用；会增加少量能耗（约 +0.014% CPU）。",
                             "Read CPU counters once per second while the panel is closed so CPU shows immediately on open; costs a little energy (~+0.014% CPU).")
        case .refreshInterval:
            return lang.pick("面板打开时仪表与进程列表的刷新间隔；不影响关闭后的待机功耗。",
                             "Refresh interval for gauges and processes while the panel is open; idle power is unaffected.")
        case .confirmBeforeKill:
            return lang.pick("点击“结束”时先确认进程名和 PID，再结束进程。",
                             "Ask for confirmation with the process name and PID before ending a process.")
        }
    }
}
