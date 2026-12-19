import AppKit

/// Application delegate. The class itself is non-isolated so `main.swift` can construct it
/// from top-level code; the delegate callbacks (which AppKit invokes on the main thread and
/// which the SDK annotates as main-actor) do the UI setup.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: DashboardModel?
    private var statusBarController: StatusBarController?
    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = DashboardModel()
        self.model = model
        statusBarController = StatusBarController(model: model)
        model.start()
    }
    @MainActor
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
