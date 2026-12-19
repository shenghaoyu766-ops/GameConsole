import AppKit
import SwiftUI

/// Lightweight in-app banner + one-shot timeout timer. Works for ad-hoc signed builds where
/// UserNotifications refuses authorization, needs no permissions, and keeps no periodic wakeups:
/// the timer fires once at the deadline and the banner auto-dismisses after 10 s.
@MainActor
final class Notifier {
    static let shared = Notifier()
    private var timeoutTimer: Timer?
    private var hideWork: DispatchWorkItem?
    private var panel: NSPanel?
    func scheduleTimeout(hours: Int, since: Date, title: String, body: String) {
        cancelTimeout()
        let interval = max(1, since.addingTimeInterval(Double(hours) * 3600).timeIntervalSinceNow)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            onMain { self?.showBanner(title: title, body: body) }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        timeoutTimer = timer
    }
    func cancelTimeout() {
        timeoutTimer?.invalidate()
        timeoutTimer = nil
    }
    func notify(id: String, title: String, body: String) {
        showBanner(title: title, body: body)
    }
    private func showBanner(title: String, body: String) {
        hideWork?.cancel()
        let banner = NotificationBanner(title: title, message: body) { [weak self] in
            self?.dismissBanner()
        }
        let hosting = NSHostingView(rootView: banner)
        let size = hosting.fittingSize
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = hosting
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            var y = frame.maxY - size.height - 8
            let topRect = NSRect(x: frame.maxX - size.width - 12, y: y,
                                 width: size.width, height: size.height)
            for window in NSApp.windows where window.isVisible && window !== panel {
                if window.frame.intersects(topRect) {
                    y = min(y, window.frame.minY - size.height - 8)
                }
            }
            panel.setFrame(
                NSRect(x: frame.maxX - size.width - 12, y: max(frame.minY + 8, y),
                       width: size.width, height: size.height),
                display: true
            )
        }
        panel.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in self?.dismissBanner() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }
    private func dismissBanner() {
        hideWork?.cancel()
        hideWork = nil
        panel?.orderOut(nil)
    }
    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 356, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }
}

private struct NotificationBanner: View {
    let title: String
    let message: String
    let onDismiss: () -> Void
    @Environment(\.appLanguage) private var language
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "bell.badge").font(.system(size: 14, weight: .semibold)).foregroundStyle(.orange)
                .frame(width: 26, height: 26).background(Circle().fill(Color.orange.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary)
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }.buttonStyle(.plain).help(language.pick("关闭", "Dismiss"))
        }.padding(12).frame(width: 340, alignment: .leading).background(
            VisualEffectView(material: .popover, blendingMode: .behindWindow)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        ).overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
        ).padding(8).shadow(color: Color.black.opacity(0.18), radius: 10, x: 0, y: 4)
    }
}
