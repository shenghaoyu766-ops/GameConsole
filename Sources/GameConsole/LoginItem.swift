import Foundation

/// Manages the per-user LaunchAgent that starts the app at login. Toggling writes/removes the plist
/// only — the change takes effect at the next login, no launchctl subprocess is needed.
enum LoginItem {
    static var label: String {
        Bundle.main.bundleIdentifier ?? "com.gameconsole.app"
    }
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        if !enabled {
            guard fm.fileExists(atPath: plistURL.path) else { return true }
            do {
                try fm.removeItem(at: plistURL)
                return true
            } catch {
                return false
            }
        }
        do {
            try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "LimitLoadToSessionType": "Aqua",
                "ProgramArguments": ["/usr/bin/open", "-g", "-a", Bundle.main.bundlePath],
                "RunAtLoad": true,
                "KeepAlive": false,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
