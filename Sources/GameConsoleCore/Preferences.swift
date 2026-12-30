import Foundation

// Persistent console preferences shared by the app and the CLI.
// Stored as JSON in `<HERMES_HOME>/state/game-console-settings.json`; missing fields take defaults
// so newer/older versions can read each other's files. Unknown values are normalised on load/save.

public struct ConsoleSettings: Codable, Equatable, Sendable {
    public var pauseCron: Bool = true
    public var unloadModels: Bool = true
    public var stopColima: Bool = true
    public var quitAgentApps: Bool = false
    public var staggeredRestore: Bool = true
    public var staggerSeconds: Int = 60
    public var reminderHours: Int = 0
    public var notifyRestoreFailure: Bool = true
    public var residentCPUSampling: Bool = false
    public var refreshInterval: Double = 2
    public var confirmBeforeKill: Bool = false
    public var language: String = "system"
    public static let staggerChoices = [30, 60, 120]
    public static let reminderChoices = [0, 2, 4]
    public static let refreshChoices = [1.0, 2.0, 5.0]
    public static let languageChoices = ["system", "zh", "en"]
    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ConsoleSettings()
        pauseCron = (try? c.decodeIfPresent(Bool.self, forKey: .pauseCron)) ?? d.pauseCron
        unloadModels = (try? c.decodeIfPresent(Bool.self, forKey: .unloadModels)) ?? d.unloadModels
        stopColima = (try? c.decodeIfPresent(Bool.self, forKey: .stopColima)) ?? d.stopColima
        quitAgentApps = (try? c.decodeIfPresent(Bool.self, forKey: .quitAgentApps)) ?? d.quitAgentApps
        staggeredRestore = (try? c.decodeIfPresent(Bool.self, forKey: .staggeredRestore)) ?? d.staggeredRestore
        staggerSeconds = (try? c.decodeIfPresent(Int.self, forKey: .staggerSeconds)) ?? d.staggerSeconds
        reminderHours = (try? c.decodeIfPresent(Int.self, forKey: .reminderHours)) ?? d.reminderHours
        notifyRestoreFailure = (try? c.decodeIfPresent(Bool.self, forKey: .notifyRestoreFailure)) ?? d.notifyRestoreFailure
        residentCPUSampling = (try? c.decodeIfPresent(Bool.self, forKey: .residentCPUSampling)) ?? d.residentCPUSampling
        refreshInterval = (try? c.decodeIfPresent(Double.self, forKey: .refreshInterval)) ?? d.refreshInterval
        confirmBeforeKill = (try? c.decodeIfPresent(Bool.self, forKey: .confirmBeforeKill)) ?? d.confirmBeforeKill
        language = (try? c.decodeIfPresent(String.self, forKey: .language)) ?? d.language
    }
    /// Coerces every field into a supported value; hand-edited files never break the UI/engine.
    public func normalized() -> ConsoleSettings {
        var s = self
        if !Self.staggerChoices.contains(s.staggerSeconds) { s.staggerSeconds = 60 }
        if !Self.reminderChoices.contains(s.reminderHours) { s.reminderHours = 0 }
        if !Self.refreshChoices.contains(s.refreshInterval) { s.refreshInterval = 2 }
        if !Self.languageChoices.contains(s.language) { s.language = "system" }
        return s
    }
}

public enum SettingsStore {
    /// Test-only hook: when set, `save` delegates here instead of writing the settings file, so
    /// tests can force a save failure while state/other writes still succeed.
    static var testSaveOverride: ((HermesEnv, ConsoleSettings) -> Bool)?
    public static func load(_ env: HermesEnv) -> ConsoleSettings {
        guard let data = try? Data(contentsOf: env.settingsFile) else { return ConsoleSettings() }
        return ((try? JSONDecoder().decode(ConsoleSettings.self, from: data)) ?? ConsoleSettings()).normalized()
    }
    @discardableResult
    public static func save(_ env: HermesEnv, _ settings: ConsoleSettings) -> Bool {
        if let override = testSaveOverride { return override(env, settings) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(settings.normalized()) else { return false }
        do {
            try FileManager.default.createDirectory(at: env.stateDir, withIntermediateDirectories: true)
            try data.write(to: env.settingsFile, options: .atomic)
            return true
        } catch {
            return false
        }
    }
    /// Persist a settings mutation BEFORE publishing it to the UI: on success the new value is
    /// returned; on failure the caller keeps the previously persisted value (the engine reads
    /// the file, so a published-but-unsaved toggle would disagree with what actually runs).
    public static func updating(_ env: HermesEnv, current: ConsoleSettings,
                                _ transform: (inout ConsoleSettings) -> Void)
        -> (settings: ConsoleSettings, saved: Bool, changed: Bool) {
        var next = current
        transform(&next)
        next = next.normalized()
        guard next != current else { return (current, true, false) }
        if save(env, next) { return (next, true, true) }
        return (current, false, false)
    }
}

public extension HermesEnv {
    var settingsFile: URL { stateDir.appendingPathComponent("game-console-settings.json") }
    /// Optional user-authored agent/task provider catalog (merges over built-ins).
    var agentCatalogFile: URL { stateDir.appendingPathComponent("game-mode-agents.json") }
}

public extension Notification.Name {
    /// Posted cross-process when the restore worker permanently gives up on a paused job.
    static let gameConsoleRestoreFailed = Notification.Name("com.gameconsole.app.restoreFailed")
}
