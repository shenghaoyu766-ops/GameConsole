import Foundation
import Darwin
import IOKit

/// In-process system sampler. Never launches a subprocess.
public final class Sampler {
    private let lock = NSLock()
    private var prevCPUStates: [UInt32]?
    private var prevCPUTime: Double?
    private var lastCPUPercent: Double?
    private var prevProc: [Int32: (cpuNs: UInt64, path: String, startSec: UInt64, startUsec: UInt64)] = [:]
    private var prevProcTime: Double?
    private var gpuCache = GPUState()
    /// Shortest window that yields a stable CPU delta; shorter refreshes reuse the cached value.
    static let cpuMinWindow = 0.2
    /// Baseline gaps longer than this are stale (covers the 5 s panel-refresh setting tolerance).
    static let staleGap = 15.0
    /// GPU hardware counters need at least this long between reads (faster reads can report 0).
    static let gpuMinInterval = 1.0
    static let gpuEMAAlpha = 0.4
    public init() {}
    /// Cheap in-process sample: CPU, GPU, memory, local model engines, colima VM.
    /// Process lookup is path-only except argv for `llama-server`/`splash` display names and
    /// candidate `limactl` processes.
    public func sampleSystem() -> SystemMetrics {
        lock.lock()
        defer { lock.unlock() }
        let cpu = sampleCPU()
        let gpu = sampleGPU()
        let mem = sampleMemory()
        let swap = sampleSwap()
        var llama: [ProcSample] = []
        var colimaActivity = ColimaActivity.stopped
        for proc in ProcessTable.scanIdentities() {
            if colimaActivity != .running {
                let activity = Self.colimaActivity(pid: proc.identity.pid, name: proc.name,
                                                   path: proc.identity.path)
                if activity == .running {
                    colimaActivity = .running
                } else if activity == .unknown && colimaActivity == .stopped {
                    colimaActivity = .unknown
                }
            }
            if let modelName = ProcessTable.localModelEngineName(
                pid: proc.identity.pid, path: proc.identity.path, name: proc.name
            ) {
                let rss = ProcessTable.cpuAndMemory(of: proc.identity.pid)?.rssBytes ?? 0
                llama.append(ProcSample(pid: proc.identity.pid, name: modelName,
                                        path: proc.identity.path, cpuPct: 0, rssBytes: rss,
                                        startSec: proc.identity.startSec,
                                        startUsec: proc.identity.startUsec))
            }
        }
        return SystemMetrics(
            cpuPct: cpu,
            gpuPct: gpu.pct,
            gpuMemBytes: gpu.memBytes,
            freeMemPct: mem.free,
            memUsedPct: mem.used,
            swapUsed: swap,
            llama: llama,
            colimaRunning: colimaActivity == .running,
            colimaActivity: colimaActivity
        )
    }
    /// Available memory percentage only (no process scan); for quick CLI/engine checks.
    public func freeMemoryPercent() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return sampleMemory().free
    }
    /// Resident CPU mode: refresh only the CPU tick baseline and cached percentage
    /// (no GPU, memory or process scan). Called once per second while the panel is closed
    /// and the user opted in, so opening the panel can show the CPU gauge immediately.
    public func sampleCPUOnly() {
        lock.lock()
        defer { lock.unlock() }
        _ = sampleCPU()
    }
    /// Combined open-panel sample: ONE ProcessTable snapshot feeds metrics, model/colima
    /// detection and the per-process CPU% delta (saves a full process scan every 2 s tick).
    /// `topReset` is true when this call only re-established the CPU baseline (rows are empty).
    public func samplePanel(limit: Int) -> (metrics: SystemMetrics, top: [ProcSample], topReset: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let cpu = sampleCPU()
        let gpu = sampleGPU()
        let mem = sampleMemory()
        let swap = sampleSwap()
        let now = ProcessInfo.processInfo.systemUptime
        let snaps = ProcessTable.snapshot()
        var llama: [ProcSample] = []
        var colimaActivity = ColimaActivity.stopped
        for proc in snaps {
            if colimaActivity != .running {
                let activity = Self.colimaActivity(pid: proc.pid, name: proc.name, path: proc.path)
                if activity == .running {
                    colimaActivity = .running
                } else if activity == .unknown && colimaActivity == .stopped {
                    colimaActivity = .unknown
                }
            }
            if let modelName = ProcessTable.localModelEngineName(pid: proc.pid, path: proc.path, name: proc.name) {
                llama.append(ProcSample(pid: proc.pid, name: modelName, path: proc.path,
                                        cpuPct: 0, rssBytes: proc.rssBytes,
                                        startSec: proc.startSec, startUsec: proc.startUsec))
            }
        }
        let metrics = SystemMetrics(
            cpuPct: cpu,
            gpuPct: gpu.pct,
            gpuMemBytes: gpu.memBytes,
            freeMemPct: mem.free,
            memUsedPct: mem.used,
            swapUsed: swap,
            llama: llama,
            colimaRunning: colimaActivity == .running,
            colimaActivity: colimaActivity
        )
        let top = topProcessesLocked(snaps: snaps, now: now, limit: limit)
        return (metrics, top.rows, top.reset)
    }
    /// Caller must hold `lock`. Returns `reset: true` when the previous baseline was unusable
    /// (first call or a >15 s gap) so the UI can clear stale rows.
    func topProcessesLocked(snaps: [ProcEntry], now: Double, limit: Int) -> (rows: [ProcSample], reset: Bool) {
        guard limit > 0 else { return ([], false) }
        var current: [Int32: (cpuNs: UInt64, path: String, startSec: UInt64, startUsec: UInt64)] = [:]
        current.reserveCapacity(snaps.count)
        for p in snaps {
            current[p.pid] = (p.cpuNs, p.path, p.startSec, p.startUsec)
        }
        guard let prevTime = prevProcTime else {
            prevProc = current
            prevProcTime = now
            return ([], true)
        }
        let dt = now - prevTime
        if dt <= 0 {
            return ([], false)
        }
        if dt < 1.0 {
            // Too short a window (manual refresh right after a tick / click storms): keep the
            // older baseline so the next full tick averages over the real interval.
            return ([], false)
        }
        if dt > Self.staleGap {
            // Stale baseline (panel was closed): re-baseline instead of averaging over hours.
            prevProc = current
            prevProcTime = now
            return ([], true)
        }
        var result: [ProcSample] = []
        for p in snaps {
            // A reused pid with a different start time is a different process: never subtract
            // its CPU counters from the previous instance's baseline.
            guard let old = prevProc[p.pid], old.path == p.path,
                  old.startSec == p.startSec, old.startUsec == p.startUsec else { continue }
            let pct = Self.computeCPUPercent(prevNs: old.cpuNs, currNs: p.cpuNs, deltaWallSeconds: dt)
            guard pct > 0 else { continue }
            result.append(ProcSample(pid: p.pid, name: p.name, path: p.path,
                                     cpuPct: pct, rssBytes: p.rssBytes,
                                     startSec: p.startSec, startUsec: p.startUsec))
        }
        prevProc = current
        prevProcTime = now
        result.sort { $0.cpuPct > $1.cpuPct }
        return (Array(result.prefix(limit)), false)
    }
    // MARK: - CPU
    enum SampleWindow: Equatable { case compute, reuse, reset }
    /// Classify a CPU sampling gap. Tiny gaps reuse the cached value, stale gaps rebaseline,
    /// and only normal windows compute a delta (the 5 s refresh setting tolerates timer slip).
    static func sampleWindow(elapsed: Double) -> SampleWindow {
        if elapsed <= 0 || elapsed < cpuMinWindow { return .reuse }
        if elapsed > staleGap { return .reset }
        return .compute
    }
    private func sampleCPU() -> Double? {
        var numCPU: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPU, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        let statesPerCPU = Int(CPU_STATE_MAX)
        var states: [UInt32] = []
        states.reserveCapacity(Int(numCPU) * statesPerCPU)
        for i in 0..<Int(numCPU) {
            let base = i * statesPerCPU
            guard base + statesPerCPU <= Int(infoCount) else { break }
            // Counters are 32-bit and wrap after ~248 days of uptime; keep them as UInt32 so the
            // per-state delta below survives a wrap.
            states.append(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            states.append(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            states.append(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            states.append(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
        }
        let now = ProcessInfo.processInfo.systemUptime
        let window = prevCPUTime.map { Self.sampleWindow(elapsed: now - $0) } ?? .reset
        switch window {
        case .reuse:
            return lastCPUPercent
        case .reset:
            prevCPUStates = states
            prevCPUTime = now
            return nil
        case .compute:
            guard let prev = prevCPUStates, prev.count == states.count else {
                prevCPUStates = states
                prevCPUTime = now
                return nil
            }
            prevCPUStates = states
            prevCPUTime = now
            var activeDelta: UInt64 = 0
            var totalDelta: UInt64 = 0
            for i in stride(from: 0, to: states.count, by: 4) {
                let du = UInt64(states[i] &- prev[i])
                let dn = UInt64(states[i + 1] &- prev[i + 1])
                let ds = UInt64(states[i + 2] &- prev[i + 2])
                let di = UInt64(states[i + 3] &- prev[i + 3])
                activeDelta += du + dn + ds
                totalDelta += du + dn + ds + di
            }
            guard totalDelta > 0 else { return lastCPUPercent }
            let raw = Double(activeDelta) / Double(totalDelta) * 100.0
            let pct = (min(max(raw, 0), 100) * 10).rounded() / 10
            lastCPUPercent = pct
            return pct
        }
    }
    // MARK: - GPU
    /// One GPU reading from the busiest accelerator, including the accelerator's registry ID.
    struct GPURead: Equatable {
        var deviceID: UInt64?
        var pct: Int?
        var memBytes: UInt64?
    }
    /// Cached GPU pair. pct and memory are always from the same device; switching devices,
    /// a stale gap or a failed read resets the EMA and missing fields together.
    struct GPUState: Equatable {
        var deviceID: UInt64?
        var smoothedPct: Double?
        var displayPct: Int?
        var memBytes: UInt64?
        var lastReadTime: Double?
        init(deviceID: UInt64? = nil, smoothedPct: Double? = nil, displayPct: Int? = nil,
             memBytes: UInt64? = nil, lastReadTime: Double? = nil) {
            self.deviceID = deviceID
            self.smoothedPct = smoothedPct
            self.displayPct = displayPct
            self.memBytes = memBytes
            self.lastReadTime = lastReadTime
        }
    }
    /// True when a hardware read is due (at most once per second; earlier reads reuse the pair).
    static func gpuSampleDue(lastRead: Double?, now: Double) -> Bool {
        guard let lastRead else { return true }
        if now < lastRead { return true }
        return now - lastRead >= gpuMinInterval
    }
    /// Pure cache transition: device-scoped paired values, EMA reset on device change or stale
    /// gap, and a failed read clears the display instead of keeping stale values forever.
    static func gpuState(after read: GPURead?, previous: GPUState?, now: Double) -> GPUState {
        let prev = previous ?? GPUState()
        guard let read, let deviceID = read.deviceID, read.pct != nil || read.memBytes != nil else {
            return GPUState(lastReadTime: now)
        }
        let deviceChanged = prev.deviceID != deviceID
        let stale: Bool
        if let last = prev.lastReadTime {
            stale = now < last || now - last > staleGap
        } else {
            stale = true
        }
        let reset = deviceChanged || stale
        var state = GPUState(deviceID: deviceID,
                             smoothedPct: reset ? nil : prev.smoothedPct,
                             displayPct: reset ? nil : prev.displayPct,
                             memBytes: reset ? nil : prev.memBytes,
                             lastReadTime: now)
        if let pct = read.pct {
            let smoothed = smoothedGPU(previous: state.smoothedPct, raw: Double(pct),
                                       alpha: gpuEMAAlpha)
            state.smoothedPct = smoothed
            state.displayPct = Int(min(max(smoothed, 0), 100).rounded())
        }
        if let mem = read.memBytes { state.memBytes = mem }
        return state
    }
    /// Reads IOAccelerator at most once per second (consecutive reads can report 0) and applies
    /// a light EMA so GPU utilization does not flicker between adjacent samples.
    private func sampleGPU() -> (pct: Int?, memBytes: UInt64?) {
        let now = ProcessInfo.processInfo.systemUptime
        if !Self.gpuSampleDue(lastRead: gpuCache.lastReadTime, now: now) {
            return (gpuCache.displayPct, gpuCache.memBytes)
        }
        let raw = readGPU()
        gpuCache = Self.gpuState(after: raw, previous: gpuCache, now: now)
        return (gpuCache.displayPct, gpuCache.memBytes)
    }
    static func smoothedGPU(previous: Double?, raw: Double, alpha: Double) -> Double {
        let clamped = min(max(raw, 0), 100)
        guard let previous else { return clamped }
        return min(max(previous + alpha * (clamped - previous), 0), 100)
    }
    private func readGPU() -> GPURead {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return GPURead()
        }
        defer { IOObjectRelease(iterator) }
        // Keep pct and mem from the SAME accelerator: pick the busiest one (preferring an entry
        // that carries both values) instead of taking independent maxes.
        var best: (deviceID: UInt64, pct: Int?, memBytes: UInt64?)?
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            if let prop = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                var dict: [String: Any]?
                if let d = prop as? [String: Any] {
                    dict = d
                } else if let nd = prop as? NSDictionary {
                    var d: [String: Any] = [:]
                    for (k, v) in nd { if let key = k as? String { d[key] = v } }
                    dict = d
                }
                if let dict {
                    let stats = Self.parseGPUStats(dict)
                    var entryID: UInt64 = 0
                    if IORegistryEntryGetRegistryEntryID(entry, &entryID) != KERN_SUCCESS { entryID = 0 }
                    let candidate = (deviceID: entryID, pct: stats.pct, memBytes: stats.memBytes)
                    if let current = best {
                        let curPct = current.pct ?? -1
                        let newPct = candidate.pct ?? -1
                        if newPct > curPct
                            || (newPct == curPct && current.memBytes == nil && candidate.memBytes != nil)
                            || (curPct < 0 && newPct < 0 && (candidate.memBytes ?? 0) > (current.memBytes ?? 0)) {
                            best = candidate
                        }
                    } else {
                        best = candidate
                    }
                }
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        guard let best else { return GPURead() }
        return GPURead(deviceID: best.deviceID == 0 ? nil : best.deviceID,
                       pct: best.pct, memBytes: best.memBytes)
    }
    // MARK: - Memory / swap
    /// Available memory percentage (`free + inactive` over physical memory) and its complement
    /// (used %). XNU's `free_count` already includes speculative pages, so speculative must not
    /// be added again. A nil result (host call failed) renders as "—".
    static func memoryPercent(free: UInt64, inactive: UInt64, total: UInt64) -> (free: Int, used: Int)? {
        guard total > 0 else { return nil }
        let available = min(total, free + inactive)
        let raw = Int((Double(available) / Double(total) * 100.0).rounded())
        let freePct = max(0, min(100, raw))
        return (freePct, 100 - freePct)
    }
    /// VM-statistics form of the available-memory formula. `freeCount` is `vm_statistics64.free_count`
    /// (which XNU already populates with speculative pages); `speculativeCount` is accepted only
    /// to document that it must not be added again.
    static func memoryPercent(freeCount: UInt64, speculativeCount: UInt64, inactiveCount: UInt64,
                              pageSize: UInt64, total: UInt64) -> (free: Int, used: Int)? {
        _ = speculativeCount
        let free = freeCount * pageSize
        let inactive = inactiveCount * pageSize
        return memoryPercent(free: free, inactive: inactive, total: total)
    }
    private func sampleMemory() -> (free: Int?, used: Int?) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (nil, nil) }
        let page = UInt64(vm_kernel_page_size)
        guard let pct = Self.memoryPercent(freeCount: UInt64(stats.free_count),
                                           speculativeCount: UInt64(stats.speculative_count),
                                           inactiveCount: UInt64(stats.inactive_count),
                                           pageSize: page,
                                           total: ProcessInfo.processInfo.physicalMemory) else {
            return (nil, nil)
        }
        return (pct.free, pct.used)
    }
    private func sampleSwap() -> String {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return "?" }
        return Self.formatBytes(UInt64(usage.xsu_used))
    }
    // MARK: - Pure helpers (internal for tests)
    static func computeCPUPercent(prevNs: UInt64, currNs: UInt64, deltaWallSeconds: Double) -> Double {
        guard deltaWallSeconds > 0, currNs > prevNs else { return 0 }
        let pct = Double(currNs - prevNs) / 1_000_000_000.0 / deltaWallSeconds * 100.0
        return max(0, pct)
    }
    static func parseGPUStats(_ dict: [String: Any]) -> (pct: Int?, memBytes: UInt64?) {
        func number(_ value: Any?) -> UInt64? {
            guard let value else { return nil }
            if let n = value as? NSNumber {
                let v = n.doubleValue
                guard v.isFinite, v >= 0, v <= Double(UInt64.max) else { return nil }
                return UInt64(v)
            }
            return nil
        }
        let pctRaw = number(dict["Device Utilization %"])
            ?? number(dict["GPU Activity(%)"])
            ?? number(dict["GPU Activity %"])
        let pct = pctRaw.map { Int(min($0, 100)) }
        let mem = number(dict["In use system memory"])
        return (pct, mem)
    }
    static func formatBytes(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        if bytes < 1024 { return "\(bytes) B" }
        if value < mb { return String(format: "%.1f KB", value / kb) }
        if value < gb { return String(format: "%.1f MB", value / mb) }
        return String(format: "%.2f GB", value / gb)
    }
    // MARK: - Colima detection
    /// True only for processes whose path is inside Colima's own data directory. A `limactl`
    /// binary alone proves nothing (standalone Lima instances use the same binary).
    static func isColima(name: String, path: String) -> Bool {
        !path.isEmpty && path.contains("/.colima/")
    }
    static func isColimaProcess(path: String) -> Bool {
        isColima(name: ProcessTable.baseName(path), path: path)
    }
    enum ColimaProcessClass: Equatable {
        case colima
        case notColima
        case unknown
    }
    /// Classifies a single process using path (definitive for Colima's own data dir) and, only
    /// for candidate `limactl` processes, argv plus Colima instance config/pidfile evidence.
    /// Missing evidence yields `.unknown` instead of assuming Colima is running.
    static func classifyColimaProcess(
        name: String, path: String, args: [String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> ColimaProcessClass {
        if !path.isEmpty && path.contains("/.colima/") { return .colima }
        guard name.lowercased() == "limactl" else { return .notColima }
        guard !args.isEmpty else { return .unknown }
        let homePath = home.path
        var tokens = args
        if let first = tokens.first, ProcessTable.baseName(first).lowercased() == "limactl" {
            tokens.removeFirst()
        }
        var instance: String?
        var mentionsColimaPath = false
        var positionals: [String] = []
        var sawCommand = false
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--name" || tok == "--instance" || tok == "--profile" {
                if i + 1 < tokens.count {
                    instance = tokens[i + 1]
                    i += 2
                    continue
                }
            } else if tok.hasPrefix("--name=") {
                instance = String(tok.dropFirst("--name=".count))
            } else if tok.hasPrefix("--instance=") {
                instance = String(tok.dropFirst("--instance=".count))
            } else if tok.hasPrefix("--profile=") {
                instance = String(tok.dropFirst("--profile=".count))
            }
            let expanded = tok.hasPrefix("~") ? homePath + tok.dropFirst() : tok
            if expanded.contains("/.colima/") || expanded.hasPrefix(homePath + "/.colima") {
                mentionsColimaPath = true
                if let range = expanded.range(of: "/_lima/") {
                    let rest = expanded[range.upperBound...]
                    if let comp = rest.split(separator: "/").first, !comp.isEmpty {
                        instance = String(comp)
                    }
                }
            }
            if !tok.hasPrefix("-") && tok != "-" {
                if !sawCommand && !tok.contains("/") {
                    sawCommand = true // first bare token is the limactl subcommand
                } else {
                    positionals.append(tok)
                }
            }
            i += 1
        }
        for token in positionals {
            let expanded = token.hasPrefix("~") ? homePath + token.dropFirst() : token
            if expanded.contains("/.colima/") { mentionsColimaPath = true }
            if expanded.contains("/.lima/"), let range = expanded.range(of: "/.lima/") {
                let rest = expanded[range.upperBound...]
                if let comp = rest.split(separator: "/").first, !comp.isEmpty {
                    instance = String(comp)
                }
            }
            if instance == nil && !expanded.contains("/")
                && !expanded.hasSuffix(".yaml") && !expanded.hasSuffix(".yml") {
                instance = expanded
            }
        }
        if mentionsColimaPath {
            let colimaInstance = instance ?? "colima"
            if hasColimaInstanceEvidence(home: home, instance: colimaInstance, fileExists: fileExists) {
                return .colima
            }
            let referencedExists = args.contains { arg in
                let expanded = arg.hasPrefix("~") ? homePath + arg.dropFirst() : arg
                return expanded.contains("/.colima/") && fileExists(expanded)
            }
            return referencedExists ? .colima : .unknown
        }
        guard let instance else { return .unknown }
        if instance == "colima" {
            return hasColimaInstanceEvidence(home: home, instance: instance, fileExists: fileExists)
                ? .colima : .unknown
        }
        return .notColima
    }
    /// Colima instance evidence: its Lima instance config/pidfile/socket under `~/.colima`, or
    /// the profile's `colima.yaml`/pidfile.
    static func hasColimaInstanceEvidence(
        home: URL, instance: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        let base = home.appendingPathComponent(".colima")
        let limaDir = base.appendingPathComponent("_lima").appendingPathComponent(instance)
        let profileDir = base.appendingPathComponent(instance)
        let candidates = [
            limaDir.appendingPathComponent("lima.yaml").path,
            limaDir.appendingPathComponent("ha.pid").path,
            limaDir.appendingPathComponent("ha.sock").path,
            limaDir.path,
            profileDir.appendingPathComponent("colima.yaml").path,
            profileDir.appendingPathComponent("colima.pid").path,
            profileDir.path,
        ]
        return candidates.contains(where: fileExists)
    }
    /// Panel-level activity for a single process: path check first, argv only for `limactl`.
    static func colimaActivity(pid: Int32, name: String, path: String) -> ColimaActivity {
        if !path.isEmpty && path.contains("/.colima/") { return .running }
        guard name.lowercased() == "limactl" else { return .stopped }
        return colimaActivity(forProcessName: name, path: path,
                              args: ProcessTable.arguments(of: pid))
    }
    /// Testable form that takes argv directly.
    static func colimaActivity(
        forProcessName name: String, path: String, args: [String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> ColimaActivity {
        switch classifyColimaProcess(name: name, path: path, args: args,
                                     home: home, fileExists: fileExists) {
        case .colima: return .running
        case .notColima: return .stopped
        case .unknown: return .unknown
        }
    }
}
