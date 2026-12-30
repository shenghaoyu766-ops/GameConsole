import Foundation
import Darwin

/// Hermes installs its gateway as the user LaunchAgent `ai.hermes.gateway`. Sending SIGTERM to
/// the gateway process is not enough to keep it off during game mode: launchd KeepAlive revives
/// it a few seconds later and Hermes pushes "Gateway online" to connected devices. Unloading the
/// LaunchAgent prevents that restart; bootstrapping the same plist brings it back on game-mode off.
enum HermesGateway {
    enum SuspendOutcome: Equatable {
        case notManaged
        case notRunning
        case suspended
        case failed(String)
        /// The service may or may not be unloaded (probe timed out / errored after bootout).
        case unconfirmed(String)
    }

    /// Three-state launchctl probe: loaded, confirmed absent (113), or unknown (timeout,
    /// missing/not-executable launchctl, permission error, unexpected status). Unknown must
    /// never be treated as "not running".
    enum LoadState: Equatable {
        case loaded
        case absent
        case unknown(String)
    }

    enum ResumeOutcome: Equatable {
        case resumed
        case alreadyRunning
        case notManaged
        case failed(String)
    }

    /// The LaunchAgent plist to manage. Only the real `~/.hermes` installation is managed by
    /// default; sandboxed test HERMES_HOME directories must set GAMECONSOLE_GATEWAY_PLIST
    /// explicitly so tests never touch the developer's real gateway.
    static func plistURL(env: HermesEnv) -> URL? {
        if let raw = ProcessInfo.processInfo.environment["GAMECONSOLE_GATEWAY_PLIST"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            if raw.isEmpty { return nil }
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let realHermes = home.appendingPathComponent(".hermes")
            .resolvingSymlinksInPath().standardizedFileURL.path
        let targetHome = env.hermesHome
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard targetHome == realHermes else { return nil }
        return home.appendingPathComponent("Library/LaunchAgents/ai.hermes.gateway.plist")
    }

    static func label(_ env: HermesEnv) -> String {
        let raw = ProcessInfo.processInfo.environment["GAMECONSOLE_GATEWAY_LABEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "ai.hermes.gateway" : raw
    }

    static func launchctlPath(_ env: HermesEnv) -> String {
        let raw = ProcessInfo.processInfo.environment["GAMECONSOLE_LAUNCHCTL_BIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "/bin/launchctl" : (raw as NSString).expandingTildeInPath
    }

    static func isManaged(_ env: HermesEnv) -> Bool {
        guard let plist = plistURL(env: env) else { return false }
        return FileManager.default.fileExists(atPath: plist.path)
    }

    static func serviceTarget(_ env: HermesEnv) -> String {
        "gui/\(getuid())/\(label(env))"
    }

    /// Seconds to wait for launchctl state to settle (tests shorten this via the environment).
    static func settleTimeout() -> TimeInterval {
        let raw = ProcessInfo.processInfo.environment["GAMECONSOLE_GATEWAY_TIMEOUT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let value = TimeInterval(raw), value > 0 { return max(0.2, value) }
        return 15
    }

    static func loadState(_ env: HermesEnv) -> LoadState {
        guard isManaged(env) else { return .absent }
        let result = ProcessRunner.runAndWait(
            launchctlPath(env), args: ["print", serviceTarget(env)], env: env, timeout: 10
        )
        if result.status == 0 { return .loaded }
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.status == 113 || detail.contains("Could not find service") { return .absent }
        if result.status == 124 { return .unknown("launchctl print timed out") }
        if result.status == 127 { return .unknown("could not run launchctl: \(detail)") }
        if detail.localizedCaseInsensitiveContains("not permitted")
            || detail.localizedCaseInsensitiveContains("permission denied") {
            return .unknown("permission error: \(detail)")
        }
        return .unknown(detail.isEmpty ? "launchctl print failed (status \(result.status))"
                         : "launchctl print failed (status \(result.status)): \(detail.prefix(120))")
    }

    static func isLoaded(_ env: HermesEnv) -> Bool {
        loadState(env) == .loaded
    }

    /// Unload the LaunchAgent so KeepAlive cannot relaunch the gateway while game mode is on.
    /// Returns `.suspended` only after `launchctl print` confirms the service is gone.
    static func suspend(_ env: HermesEnv) -> SuspendOutcome {
        guard isManaged(env) else { return .notManaged }
        switch loadState(env) {
        case .absent:
            return .notRunning
        case .unknown(let why):
            return .failed("could not determine gateway state: \(why)")
        case .loaded:
            break
        }
        let result = ProcessRunner.runAndWait(
            launchctlPath(env), args: ["bootout", serviceTarget(env)], env: env, timeout: 20
        )
        let deadline = Date().addingTimeInterval(settleTimeout())
        var lastUnknown: String?
        while true {
            switch loadState(env) {
            case .absent:
                return .suspended
            case .loaded:
                lastUnknown = nil
            case .unknown(let why):
                lastUnknown = why
            }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        if let lastUnknown {
            return .unconfirmed("could not confirm gateway state: \(lastUnknown)")
        }
        return .failed(errorSummary(result, fallback: "launchctl bootout did not stop the service"))
    }

    /// Reload the LaunchAgent plist and let RunAtLoad start the gateway again.
    static func resume(_ env: HermesEnv) -> ResumeOutcome {
        guard let plist = plistURL(env: env),
              FileManager.default.fileExists(atPath: plist.path) else { return .notManaged }
        switch loadState(env) {
        case .loaded:
            return .alreadyRunning
        case .unknown(let why):
            return .failed("could not determine gateway state: \(why)")
        case .absent:
            break
        }
        let result = ProcessRunner.runAndWait(
            launchctlPath(env), args: ["bootstrap", "gui/\(getuid())", plist.path],
            env: env, timeout: 20
        )
        let deadline = Date().addingTimeInterval(settleTimeout())
        while Date() < deadline {
            switch loadState(env) {
            case .loaded:
                return .resumed
            case .absent, .unknown:
                break
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return .failed(errorSummary(result, fallback: "launchctl bootstrap did not load the service"))
    }

    private static func errorSummary(_ result: RunResult, fallback: String) -> String {
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty { return "\(fallback) (status \(result.status))" }
        return String(detail.prefix(160))
    }
}
