import AppKit
import GameConsoleCore
import SwiftUI

// MARK: - Native glass material

/// Hosts an `NSVisualEffectView` so the panel uses the real macOS popover material in
/// both light and dark mode instead of a painted background.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = false
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
    }
}

// MARK: - Card chrome

/// Translucent card: semantic primary tint at low opacity plus a hairline stroke, so it
/// reads correctly on both light and dark glass.
struct CardBackground: ViewModifier {
    var radius: CGFloat = 12
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(shape.fill(Color.primary.opacity(0.045))).clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.8))
    }
}

extension View {
    func card(radius: CGFloat = 12) -> some View {
        modifier(CardBackground(radius: radius))
    }
}

struct RowDivider: View {
    var leading: CGFloat = 22
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 0.7).padding(.leading, leading)
    }
}

// MARK: - Section header

struct SectionHeader: View {
    let title: String
    var detail: String?
    var trailingHint: String?
    init(_ title: String, detail: String? = nil, trailingHint: String? = nil) {
        self.title = title
        self.detail = detail
        self.trailingHint = trailingHint
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
            if let detail, !detail.isEmpty {
                Text(detail).font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            if let trailingHint, !trailingHint.isEmpty {
                Text(trailingHint).font(.system(size: 10.5, weight: .regular)).foregroundStyle(.tertiary)
            }
        }.padding(.horizontal, 2)
    }
}

// MARK: - Flow layout (meta chips)

/// Minimal left-to-right layout that wraps onto a new line instead of truncating.
struct FlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widestLine: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            widestLine = max(widestLine, x + size.width)
            lineHeight = max(lineHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: min(widestLine, maxWidth), height: y + lineHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            lineHeight = max(lineHeight, size.height)
            x += size.width + spacing
        }
    }
}

// MARK: - Ring gauge

enum GaugeKind {
    case cpu
    case gpu
    case memory
}

/// Drives a gauge value with a short, self-terminating 0.5 s spring (30 fps). SwiftUI's
/// `.animation(_:value:)` / `.contentTransition(.numericText)` kept the display link alive for
/// the whole panel-open session on macOS 27 (~8–24 % CPU); a plain timer only runs while animating.
final class GaugeAnimator: ObservableObject {
    @Published var value: Double?
    private var timer: Timer?
    private var startValue = 0.0
    private var targetValue = 0.0
    private var startTime = Date()
    static let duration = 0.5
    func animate(to newValue: Double?) {
        timer?.invalidate()
        timer = nil
        guard let newValue else {
            value = nil
            return
        }
        let from = value ?? newValue
        if from == newValue {
            value = newValue
            return
        }
        startValue = from
        targetValue = newValue
        startTime = Date()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] timer in
            self?.tick(timer) ?? timer.invalidate()
        }
        t.tolerance = 0.004
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    private func tick(_ timer: Timer) {
        let elapsed = Date().timeIntervalSince(startTime)
        let progress = min(1, max(0, elapsed / Self.duration))
        if progress >= 1 {
            value = targetValue
            timer.invalidate()
            self.timer = nil
            return
        }
        let interpolated = startValue + (targetValue - startValue) * Self.springProgress(progress)
        value = min(100, max(0, interpolated))
    }
    func stop() {
        timer?.invalidate()
        timer = nil
    }
    /// Damped spring normalized to 0...1 over `duration` (response 0.5 s, damping 0.86).
    static func springProgress(_ progress: Double) -> Double {
        guard progress > 0 else { return 0 }
        if progress >= 1 { return 1 }
        let response = 0.5
        let damping = 0.86
        let t = progress * response
        let omega = 2 * Double.pi / response
        let omegaD = omega * (1 - damping * damping).squareRoot()
        let decay = exp(-damping * omega * t)
        return 1 - decay * (cos(omegaD * t) + (damping * omega / omegaD) * sin(omegaD * t))
    }
}

/// Tri-ring hero gauge: trimmed gradient ring over a semantic track, big rounded digits.
/// CPU renders one decimal (0.1%); ring fill and digits follow the same 0.5 s spring, driven by
/// `GaugeAnimator` so the animation stops as soon as the value settles.
struct RingGauge: View {
    let title: String
    let value: Double?
    var precision: Int = 0
    let kind: GaugeKind
    @StateObject private var animator = GaugeAnimator()
    private var shownValue: Double? { animator.value ?? value }
    private var fraction: Double {
        guard let shownValue else { return 0 }
        return min(max(shownValue / 100.0, 0), 1)
    }
    private var colors: [Color] {
        switch kind {
        case .cpu:
            return [Color.green, Color.mint]
        case .gpu:
            return [Color.blue, Color.indigo]
        case .memory:
            // Memory now shows used %: low is healthy (green), high usage warns (red).
            let v = shownValue ?? 0
            if v < 45 { return [Color.green, Color.mint] }
            if v <= 70 { return [Color.orange, Color.yellow] }
            return [Color.red, Color.pink]
        }
    }
    private var fillStyle: LinearGradient {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    private var valueText: String? {
        shownValue.map { String(format: "%.\(precision)f", $0) }
    }
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.075), lineWidth: 7)
                Circle().trim(from: 0, to: fraction)
                    .stroke(fillStyle, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                valueLabel
            }.frame(width: 84, height: 84)
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title) \(valueText.map { "\($0)%" } ?? "—")"))
        .onAppear { animator.value = value }
        .onChange(of: value) { _, newValue in animator.animate(to: newValue) }
        .onDisappear { animator.stop() }
    }
    @ViewBuilder
    private var valueLabel: some View {
        if let valueText {
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(valueText)
                    .font(.system(size: precision > 0 ? 19 : 23, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text("%").font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }.frame(width: 68)
        } else {
            Text("—").font(.system(size: 20, weight: .bold, design: .rounded)).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Header icon button

/// Small chrome-free icon button used for the header refresh / settings controls.
struct HeaderIconButton: View {
    let systemName: String
    let label: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(hovering ? Color.primary : Color.secondary).frame(width: 24, height: 24)
                .background(Circle().fill(hovering ? Color.primary.opacity(0.08) : Color.clear))
                .contentShape(Circle())
        }.buttonStyle(.plain).onHover { hovering = $0 }.help(label).accessibilityLabel(label)
    }
}

// MARK: - Small buttons

/// Tiny "结束" pill: secondary at rest, red on hover.
struct KillButton: View {
    let disabled: Bool
    let label: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.appLanguage) private var language
    var body: some View {
        Button(action: action) {
            Text(language.pick("结束", "End")).font(.system(size: 10, weight: .semibold))
                .foregroundStyle(hovering ? Color.red : Color.secondary).padding(.horizontal, 7)
                .padding(.vertical, 2.5).background(
                    Capsule().fill(hovering ? Color.red.opacity(0.13) : Color.primary.opacity(0.055))
                ).overlay(
                    Capsule().strokeBorder(hovering ? Color.red.opacity(0.30) : Color.clear, lineWidth: 0.7)
                ).contentShape(Capsule())
        }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.45 : 1).onHover { hovering = $0 }
        .help(language.pick("结束进程", "End process")).accessibilityLabel(label)
    }
}

/// Plain footer "退出" button with a soft hover pill.
struct QuitButton: View {
    @State private var hovering = false
    @Environment(\.appLanguage) private var language
    var body: some View {
        Button {
            NSApp.terminate(nil)
        } label: {
            Text(language.pick("退出", "Quit")).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.secondary).padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(hovering ? Color.primary.opacity(0.07) : Color.clear))
                .contentShape(Capsule())
        }.buttonStyle(.plain).onHover { hovering = $0 }
        .help(language.pick("退出 Game Console", "Quit Game Console"))
    }
}

// MARK: - Formatting

@MainActor
enum Fmt {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.isAdaptive = true
        formatter.includesUnit = true
        formatter.includesCount = true
        return formatter
    }()
    /// "1.2 GB" / "512 MB" style byte count.
    static func bytes(_ value: UInt64) -> String {
        if value == 0 { return "0 MB" }
        return byteFormatter.string(fromByteCount: Int64(clamping: value))
    }
    /// GPU memory for the meta chip: "<x GB>" when known, "—" when the sample is nil.
    static func gpuMemory(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        let gib = Double(value) / 1_073_741_824.0
        if gib >= 0.1 {
            return String(format: "%.1f GB", gib)
        }
        return bytes(value)
    }
}

/// Parses job timestamps and renders the short "HH:mm" next-run label.
@MainActor
enum JobTime {
    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let plainLocal: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    static func parse(_ raw: String) -> Date? {
        if let date = iso.date(from: raw) { return date }
        if let date = isoFractional.date(from: raw) { return date }
        return plainLocal.date(from: raw)
    }
    /// "HH:mm" from `nextRunAt`, falling back to `scheduleDisplay`, then "—".
    static func shortLabel(for job: JobInfo) -> String {
        if let raw = job.nextRunAt, !raw.isEmpty, let date = parse(raw) {
            return clock.string(from: date)
        }
        if let schedule = job.scheduleDisplay, !schedule.isEmpty {
            return schedule
        }
        return "—"
    }
}

// MARK: - Progress stage labels

extension ProgressStage {
    func displayLabel(_ language: AppLanguage) -> String {
        switch self {
        case .locking: return language.pick("准备中…", "Preparing…")
        case .pausingJobs: return language.pick("暂停定时任务…", "Pausing scheduled tasks…")
        case .unloadingModels: return language.pick("卸载本地模型…", "Unloading local models…")
        case .suspendingGateway: return language.pick("暂停 Hermes 网关…", "Suspending Hermes gateway…")
        case .stoppingColima: return language.pick("停止 colima（约 20 秒）…", "Stopping colima (~20 s)…")
        case .writingState: return language.pick("写入状态…", "Writing state…")
        case .startingGuard: return language.pick("启动守护…", "Starting guard…")
        case .resumingJobs: return language.pick("恢复定时任务…", "Resuming scheduled tasks…")
        case .startingColima: return language.pick("启动 colima…", "Starting colima…")
        case .flushingQueue: return language.pick("恢复队列…", "Flushing restore queue…")
        case .done: return language.pick("完成", "Done")
        }
    }
}