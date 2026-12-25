import AppKit
import SwiftUI

/// Owns the menu-bar status item and the popover hosting the SwiftUI dashboard.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let model: DashboardModel
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let hosting: NSHostingController<DashboardView>
    // Last tint written to the status item, so AppKit is only touched on real changes.
    private var lastTint: MenuTint?
    // Outside-click dismissal. Popover behavior is .applicationDefined: .transient closes on
    // mouse-down in races with the status-button action and does not fire while our accessory
    // app is inactive, whereas activating the app would steal focus from a fullscreen game.
    private var outsideMouseMonitor: Any?
    private var appActivationObserver: NSObjectProtocol?
    private var shownAt = Date.distantPast
    init(model: DashboardModel) {
        self.model = model
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.hosting = NSHostingController(rootView: DashboardView(model: model))
        super.init()
        configureStatusItem()
        configurePopover()
        bindModel()
        model.panelVisibleProvider = { [weak self] in self?.popover.isShown ?? false }
        syncStatusItem()
    }
    // MARK: Setup
    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseUp])
        button.imagePosition = .imageOnly
        button.toolTip = "Game Console"
        button.setAccessibilityLabel("Game Console")
    }
    private func configurePopover() {
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.contentSize = NSSize(width: 392, height: 640)
    }
    private func bindModel() {
        // Called on the main thread by the model only when the menu-bar appearance changed; the
        // model keeps these properties non-published so the hidden SwiftUI view is not invalidated.
        model.onMenuAppearanceChange = { [weak self] in
            self?.syncStatusItem()
        }
    }
    // MARK: Status item
    /// Applies the model's menu-bar icon/tint (icon only — no title text), skipping unchanged values.
    private func syncStatusItem() {
        guard let button = statusItem.button else { return }
        let tint = model.menuTint
        if tint != lastTint {
            lastTint = tint
            let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            let base = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: "Game Console")
            if tint == .green {
                // Palette-tinted non-template image: contentTintColor on a template status-item
                // image renders blank on this macOS, so bake the green into the symbol.
                let green = configuration.applying(NSImage.SymbolConfiguration(paletteColors: [.systemGreen]))
                button.image = base?.withSymbolConfiguration(green)
                button.image?.isTemplate = false
                button.contentTintColor = nil
            } else {
                button.image = base?.withSymbolConfiguration(configuration)
                button.image?.isTemplate = true
                button.contentTintColor = nil
            }
            button.setAccessibilityLabel(tint == .green
                ? model.loc("Game Console — 游戏模式", "Game Console — Game Mode")
                : model.loc("Game Console — 正常", "Game Console — Normal"))
        }
    }
    // MARK: Popover
    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            // Ignore a quick second click (double-click habit) so the panel does not flash away
            // right after opening; clicks on the icon still close it after the grace period.
            if Date().timeIntervalSince(shownAt) < 0.75 { return }
            popover.performClose(sender)
            return
        }
        showPopover()
    }
    private func showPopover() {
        guard let button = statusItem.button else { return }
        // Fit the popover to the SwiftUI content so the footer is never clipped; the hosting
        // controller keeps it in sync afterwards via preferredContentSize.
        let fitting = hosting.sizeThatFits(in: NSSize(width: 392, height: 2400))
        if fitting.height > 120 {
            popover.contentSize = NSSize(width: 392, height: min(fitting.height, 1400))
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    // MARK: NSPopoverDelegate
    func popoverWillShow(_ notification: Notification) {
        shownAt = Date()
        startOutsideDismissMonitors()
        model.panelOpened()
    }
    func popoverDidClose(_ notification: Notification) {
        stopOutsideDismissMonitors()
        model.panelClosed()
    }
    // MARK: Outside-click dismissal
    private func startOutsideDismissMonitors() {
        stopOutsideDismissMonitors()
        outsideMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            let location = NSEvent.mouseLocation
            DispatchQueue.main.async {
                self?.dismissIfClickOutside(at: location)
            }
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isOtherApp = app == nil || app?.processIdentifier != ProcessInfo.processInfo.processIdentifier
            guard isOtherApp else { return }
            // A physical icon click can briefly re-activate the previous app on macOS 27; ignore
            // activation changes during the show grace period (outside mouse-downs still close).
            DispatchQueue.main.async {
                guard let self, Date().timeIntervalSince(self.shownAt) >= 0.5 else { return }
                self.closeFromOutside()
            }
        }
    }
    private func stopOutsideDismissMonitors() {
        if let monitor = outsideMouseMonitor {
            NSEvent.removeMonitor(monitor)
            outsideMouseMonitor = nil
        }
        if let observer = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appActivationObserver = nil
        }
    }
    private func dismissIfClickOutside(at location: NSPoint) {
        guard popover.isShown else { return }
        if let rect = statusButtonRectInScreen(), rect.contains(location) { return }
        if let window = popover.contentViewController?.view.window, window.frame.contains(location) {
            return
        }
        closeFromOutside()
    }
    private func closeFromOutside() {
        guard popover.isShown else { return }
        popover.performClose(nil)
    }
    private func statusButtonRectInScreen() -> CGRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        let rectInWindow = button.convert(button.bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }
}
