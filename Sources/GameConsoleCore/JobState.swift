import Foundation

/// Presentation-level job state shared by the dashboard and tests, derived from the same
/// `enabled`-first semantics the engine uses (stale `paused_at` / `state: "paused"` markers on an
/// enabled job never make it look disabled).
public enum JobIndicator: Equatable, Sendable {
    /// Enabled and runnable by the scheduler (green dot).
    case active
    /// Disabled / paused by the user (gray dot).
    case disabled
    /// Disabled and recorded in the active game-mode state (orange dot).
    case pausedByGameMode
}

public extension JobInfo {
    func indicator(pausedByGameMode: Bool) -> JobIndicator {
        if pausedByGameMode { return .pausedByGameMode }
        return isPaused ? .disabled : .active
    }
}

public extension StatusReport {
    /// True when game mode paused this job: the job must be disabled AND recorded in the active
    /// state's paused job list. An enabled job with stale pause markers is never "paused by game
    /// mode" because the engine treats it as enabled.
    func isPausedByGameMode(_ job: JobInfo) -> Bool {
        guard let state, state.on, !job.enabled else { return false }
        return state.pausedJobs.contains { $0.id == job.id }
    }
}
