import Foundation

/// User-facing reminder and notification copy shared by the core engine, the CLI and the UI.
/// Kept in `GameConsoleCore` so the wording is testable and stays in sync with what `off`
/// actually restores: paused jobs, colima and the Hermes gateway — never local models, whose
/// launch arguments are not saved, so they must be reloaded on demand.
public enum UserCopy {
    /// Resolved interface language: "zh" for Chinese, anything else renders English.
    public enum Language: String, Sendable {
        case zh
        case en
    }
    public static func language(_ code: String) -> Language {
        code == "zh" ? .zh : .en
    }

    // MARK: Timeout reminder
    public static func timeoutReminderTitle(_ language: Language) -> String {
        language == .zh ? "游戏模式提醒" : "Game Mode Reminder"
    }
    public static func timeoutReminderBody(hours: Int, language: Language) -> String {
        if language == .zh {
            return "游戏模式已开启 \(hours) 小时，记得退出游戏模式并恢复定时任务；本地模型需按需重新加载。"
        }
        return "Game mode has been on for \(hours) h — remember to exit game mode and restore scheduled tasks; local models must be reloaded on demand."
    }

    // MARK: Scheduled task restore failure (permanent)
    public static func restoreFailureTitle(_ language: Language) -> String {
        language == .zh ? "定时任务恢复失败" : "Scheduled task restore failed"
    }
    /// `manual` is the working manual recovery entry (e.g. `hermes cron resume <id>`). The old
    /// `game-mode off --now` hint is deliberately gone: the job was already removed from the
    /// restore queue, so `off --now` cannot bring it back.
    public static func restoreFailureBody(name: String, id: String, manual: String,
                                          language: Language) -> String {
        let shownName = name.isEmpty ? id : name
        let shownID = id.isEmpty ? shownName : id
        if language == .zh {
            return "\(shownName)（\(shownID)）未能自动恢复，已从恢复队列移除。请手动恢复：\(manual)"
        }
        return "\(shownName) (\(shownID)) could not be restored and was removed from the restore queue. Resume it manually: \(manual)"
    }
    /// Default manual recovery entry for a job id (cron id or `provider:<id>` hook).
    public static func manualResumeHint(jobID: String) -> String {
        if jobID.hasPrefix("provider:") {
            return "run the resume hook for \(jobID) in game-mode-agents.json"
        }
        return "hermes cron resume \(jobID)"
    }

    // MARK: Restore scope
    /// Printed by `game-mode off` once the state was cleared: models stay unloaded.
    public static let modelsNotRestoredNote =
        "note  local models are not relaunched automatically; reload them on demand"
}

/// Payload of the `gameConsoleRestoreFailed` distributed notification: the job id, its name and
/// the working manual recovery entry.
public struct ScheduledTaskRestoreFailure: Equatable, Sendable {
    public let id: String
    public let name: String
    public let manual: String
    public init(id: String, name: String, manual: String) {
        self.id = id
        self.name = name
        self.manual = manual.isEmpty ? UserCopy.manualResumeHint(jobID: id) : manual
    }
    /// Accepts notification userInfo from the worker (`id`, `name`, optional `manual`). Missing
    /// fields fall back to the id and to the default manual entry for that id.
    public init(userInfo: [AnyHashable: Any]?) {
        let id = (userInfo?["id"] as? String) ?? ""
        let name = (userInfo?["name"] as? String) ?? id
        let manual = (userInfo?["manual"] as? String) ?? ""
        self.init(id: id, name: name.isEmpty ? id : name, manual: manual)
    }
    public var userInfo: [String: String] {
        ["id": id, "name": name, "manual": manual]
    }
}
