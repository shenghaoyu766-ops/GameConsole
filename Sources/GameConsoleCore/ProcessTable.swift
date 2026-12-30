import Foundation
import Darwin

/// One process-table row read via libproc.
struct ProcEntry {
    let pid: Int32
    let path: String
    let name: String
    let cpuNs: UInt64
    let rssBytes: UInt64
}

/// Thin libproc wrappers. Never spawns a subprocess.
enum ProcessTable {
    static func allPIDs() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        guard got > 0 else { return [] }
        return Array(pids.prefix(Int(got)))
    }
    static func path(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return path(of: pid, buffer: &buffer)
    }
    private static func path(of pid: Int32, buffer: inout [CChar]) -> String {
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return "" }
        return String(cString: buffer)
    }
    /// Last path component without NSString bridging (hot path in process snapshots).
    static func baseName(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let start = path.index(after: slash)
        return start < path.endIndex ? String(path[start...]) : path
    }
    static func name(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buffer, 256)
        guard n > 0 else { return "" }
        return String(cString: buffer)
    }
    /// ri_user_time / ri_system_time are mach absolute ticks, not nanoseconds: convert with the
    /// host timebase (24 MHz, 125/3 ns per tick on Apple Silicon).
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (UInt64(max(tb.numer, 1)), UInt64(max(tb.denom, 1)))
    }()
    static func ticksToNanos(_ ticks: UInt64) -> UInt64 {
        let tb = timebase
        return (ticks / tb.denom) * tb.numer + (ticks % tb.denom) * tb.numer / tb.denom
    }
    /// Cumulative CPU time (user+system, nanoseconds) and physical footprint (bytes).
    static func cpuAndMemory(of pid: Int32) -> (cpuNs: UInt64, rssBytes: UInt64)? {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, rebound)
            }
        }
        guard rc == 0 else { return nil }
        return (ticksToNanos(info.ri_user_time + info.ri_system_time), info.ri_phys_footprint)
    }
    /// True when the pid exists and is not a zombie.
    static func isRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard rc > 0 else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }
    /// Snapshot of all other processes (excludes pid <= 0 and our own pid).
    static func snapshot() -> [ProcEntry] {
        let me = getpid()
        var out: [ProcEntry] = []
        out.reserveCapacity(256)
        var buffer = [CChar](repeating: 0, count: 4096)
        for pid in allPIDs() where pid > 0 && pid != me {
            guard let usage = cpuAndMemory(of: pid) else { continue }
            let p = path(of: pid, buffer: &buffer)
            let n = p.isEmpty ? name(of: pid) : baseName(p)
            out.append(ProcEntry(pid: pid, path: p, name: n, cpuNs: usage.cpuNs, rssBytes: usage.rssBytes))
        }
        return out
    }
    /// Path + basename for every other process, reusing one path buffer (no rusage).
    static func scanPaths() -> [(pid: Int32, path: String, name: String)] {
        let me = getpid()
        var out: [(pid: Int32, path: String, name: String)] = []
        out.reserveCapacity(256)
        var buffer = [CChar](repeating: 0, count: 4096)
        for pid in allPIDs() where pid > 0 && pid != me {
            let p = path(of: pid, buffer: &buffer)
            if !p.isEmpty { out.append((pid, p, baseName(p))) }
        }
        return out
    }
    /// Identity (pid + resolved path + start time) of a local model process, for safe
    /// SIGTERM/SIGKILL re-verification against pid reuse.
    struct ProcIdentity: Equatable {
        let pid: Int32
        let path: String
        let startSec: UInt64
        let startUsec: UInt64
    }
    enum ModelRole { case runner, splashServer, splashEngine }
    struct ModelProc {
        let id: ProcIdentity
        let role: ModelRole
        let ppid: Int32
    }
    /// Splash's native inference engine: executable named `splash` started as `splash serve-native`.
    /// Path-independent so App, Homebrew and source installs all match.
    static func isSplashEngine(path: String, args: [String]) -> Bool {
        baseName(path) == "splash" && args.contains("serve-native")
    }
    /// Splash's Python server (`python -m server.server ... --binary ... --serve-record ...`).
    static func isSplashServer(args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "server.server"), i > 0, args[i - 1] == "-m" else { return false }
        return args.contains("--binary") && args.contains("--serve-record")
    }
    /// Display name for a local model engine (the model name when resolvable); nil otherwise.
    static func localModelEngineName(pid: Int32, path: String, name: String) -> String? {
        if name == "llama-server" {
            return LocalModelName.llamaServerName(args: arguments(of: pid)) ?? name
        }
        guard name == "splash" else { return nil }
        let args = arguments(of: pid)
        guard isSplashEngine(path: path, args: args) else { return nil }
        return LocalModelName.splashName(args: args) ?? "Splash"
    }
    /// Every process game mode unloads: Ollama/llama.cpp `llama-server` runners, Splash servers
    /// and Splash engines. Only the action path calls this (argv reads are limited to candidates).
    static func localModelProcesses() -> [ModelProc] {
        var out: [ModelProc] = []
        for p in scanPaths() {
            let role: ModelRole?
            if p.name == "llama-server" {
                role = .runner
            } else if p.name == "splash" {
                role = isSplashEngine(path: p.path, args: arguments(of: p.pid)) ? .splashEngine : nil
            } else if p.name.lowercased().hasPrefix("python") {
                role = isSplashServer(args: arguments(of: p.pid)) ? .splashServer : nil
            } else {
                role = nil
            }
            if let role, let id = identity(of: p.pid) {
                out.append(ModelProc(id: id, role: role, ppid: parentPID(of: p.pid)))
            }
        }
        return out
    }
    static func parentPID(of pid: Int32) -> Int32 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return rc > 0 ? Int32(info.pbi_ppid) : 0
    }
    static func processGroup(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return rc > 0 ? Int32(info.pbi_pgid) : nil
    }
    /// Self plus the parent chain (never targeted by optional graceful agent quit).
    static func ancestorPIDs() -> Set<Int32> {
        var out: Set<Int32> = [getpid()]
        var cur = getppid()
        var hops = 0
        while cur > 1 && hops < 64 {
            guard out.insert(cur).inserted else { break }
            let next = parentPID(of: cur)
            if next <= 0 || next == cur { break }
            cur = next
            hops += 1
        }
        return out
    }
    static func isLlamaServer(path: String) -> Bool {
        !path.isEmpty && baseName(path) == "llama-server"
    }
    static func identity(of pid: Int32) -> ProcIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard rc > 0 else { return nil }
        return ProcIdentity(
            pid: pid,
            path: path(of: pid),
            startSec: UInt64(info.pbi_start_tvsec),
            startUsec: UInt64(info.pbi_start_tvusec)
        )
    }
    /// True when the pid still refers to the exact process captured in `identity` (same path and
    /// start time, and not a zombie).
    static func matches(_ id: ProcIdentity) -> Bool {
        guard isRunning(id.pid), let now = ProcessTable.identity(of: id.pid) else { return false }
        return now.path == id.path
            && now.startSec == id.startSec
            && now.startUsec == id.startUsec
    }
    // MARK: - Command lines (KERN_PROCARGS2)
    /// Raw argv of a process via sysctl(KERN_PROCARGS2). Same-user processes only; [] otherwise.
    static func arguments(of pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return [] }
        return parseProcArgs(Array(buffer.prefix(size)))
    }
    /// Parse a KERN_PROCARGS2 buffer: int32 argc, exec_path\0, padding \0s, then argc argv strings.
    static func parseProcArgs(_ bytes: [UInt8]) -> [String] {
        guard bytes.count >= 4 else { return [] }
        let argc: Int32 = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc < 4096 else { return [] }
        var idx = 4
        while idx < bytes.count && bytes[idx] != 0 { idx += 1 }
        while idx < bytes.count && bytes[idx] == 0 { idx += 1 }
        var args: [String] = []
        while args.count < Int(argc) && idx < bytes.count {
            var end = idx
            while end < bytes.count && bytes[end] != 0 { end += 1 }
            args.append(String(decoding: bytes[idx..<end], as: UTF8.self))
            idx = end + 1
        }
        return args
    }
}
