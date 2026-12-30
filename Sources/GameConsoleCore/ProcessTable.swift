import Foundation
import Darwin

/// One process-table row read via libproc.
struct ProcEntry {
    let pid: Int32
    let path: String
    let name: String
    let cpuNs: UInt64
    let rssBytes: UInt64
    let startSec: UInt64
    let startUsec: UInt64
}

/// Injectable process-table view. Tests replace `ProcessTable.source` with a fake snapshot to
/// exercise scan/identity races and signal gating without touching real processes.
struct ProcSource {
    var allPIDs: () -> [Int32]
    var identity: (Int32) -> ProcessTable.ProcIdentity?
    var arguments: (Int32) -> [String]
    var isRunning: (Int32) -> Bool
    var parentPID: (Int32) -> Int32
    var processGroup: (Int32) -> Int32?
    var usage: (Int32) -> (cpuNs: UInt64, rssBytes: UInt64)?
    var path: (Int32) -> String
    var name: (Int32) -> String
    var signal: (Int32, Int32) -> Int32
}

/// Thin libproc wrappers. Never spawns a subprocess.
enum ProcessTable {
    static func allPIDs() -> [Int32] { source.allPIDs() }
    static func path(of pid: Int32) -> String { source.path(pid) }
    /// Last path component without NSString bridging (hot path in process snapshots).
    static func baseName(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let start = path.index(after: slash)
        return start < path.endIndex ? String(path[start...]) : path
    }
    static func name(of pid: Int32) -> String { source.name(pid) }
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
    /// Converts a rusage record into the sampler's (cpuNs, rssBytes) pair. `rssBytes` is the
    /// resident set size (`ri_resident_size`): the panel and README label this value "RSS" and
    /// resident size matches it, while `ri_phys_footprint` also counts compressed and IOKit
    /// memory and differs markedly for model runners with mapped weights.
    static func usageSample(from info: rusage_info_v2) -> (cpuNs: UInt64, rssBytes: UInt64) {
        (ticksToNanos(info.ri_user_time + info.ri_system_time), info.ri_resident_size)
    }
    /// Cumulative CPU time (user+system, nanoseconds) and resident set size (bytes).
    static func cpuAndMemory(of pid: Int32) -> (cpuNs: UInt64, rssBytes: UInt64)? {
        source.usage(pid)
    }
    /// True when the pid exists and is not a zombie.
    static func isRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return source.isRunning(pid)
    }
    /// Snapshot of all other processes (excludes pid <= 0 and our own pid).
    static func snapshot() -> [ProcEntry] {
        let me = getpid()
        let src = source
        var out: [ProcEntry] = []
        out.reserveCapacity(256)
        for pid in src.allPIDs() where pid > 0 && pid != me {
            guard let usage = src.usage(pid), let id = src.identity(pid) else { continue }
            let p = id.path
            let n = p.isEmpty ? src.name(pid) : baseName(p)
            out.append(ProcEntry(pid: pid, path: p, name: n, cpuNs: usage.cpuNs,
                                 rssBytes: usage.rssBytes, startSec: id.startSec,
                                 startUsec: id.startUsec))
        }
        return out
    }
    /// Complete non-empty identity for every other live process, captured BEFORE any path or
    /// argv classification. Presenting the identity (pid + path + start time) as the primary
    /// key lets callers re-verify the exact same instance before binding or signalling it.
    struct ScanEntry {
        let identity: ProcIdentity
        let name: String
    }
    static func scanIdentities() -> [ScanEntry] {
        let me = getpid()
        let src = source
        var out: [ScanEntry] = []
        out.reserveCapacity(256)
        for pid in src.allPIDs() where pid > 0 && pid != me {
            guard let id = src.identity(pid), !id.path.isEmpty, id.startSec > 0 else { continue }
            out.append(ScanEntry(identity: id, name: baseName(id.path)))
        }
        return out
    }
    /// Path + basename for every other process. Kept for callers that only need display paths;
    /// action paths must use `scanIdentities()` so classification is bound to an identity.
    static func scanPaths() -> [(pid: Int32, path: String, name: String)] {
        scanIdentities().map { ($0.identity.pid, $0.identity.path, $0.name) }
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
    /// Path-independent so App, Homebrew and source installs all match. `serve-native` must be in
    /// the subcommand slot (immediately after argv[0]): `splash inspect serve-native` is not it.
    static func isSplashEngine(path: String, args: [String]) -> Bool {
        guard baseName(path) == "splash", args.count >= 2 else { return false }
        return args[1] == "serve-native"
    }
    /// Checks that a `--binary` value points at a Splash engine/binary directory (or binary
    /// named splash), not an unrelated executable given as an ordinary argument value.
    static func isSplashBinaryValue(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let trimmed = value.hasSuffix("/") ? String(value.dropLast()) : value
        let base = baseName(trimmed).lowercased()
        if base == "splash" || base.hasPrefix("splash") { return true }
        let components = trimmed.lowercased().split(separator: "/")
        if components.contains("splash.app") || components.contains("splash") { return true }
        return false
    }
    /// Splash's Python server (`python -m server.server ... --binary <splash engine> --serve-record ...`).
    /// Only the interpreter's own option position counts: `-m` must be parsed as a Python option
    /// (optionally clustered with `-u`/`-P`), and `--binary` must carry a Splash engine path.
    static func isSplashServer(args: [String]) -> Bool {
        guard !args.isEmpty else { return false }
        var tokens = args
        if let first = tokens.first, isPythonInterpreterName(baseName(first)) {
            tokens.removeFirst()
        }
        // Parse Python options up to the entry point (module, script, -c, -, --).
        var i = 0
        var module: String?
        var afterModuleIndex = 0
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--" { return false }
            if tok == "-" || !tok.hasPrefix("-") { return false } // script/stdin/positional entry
            if tok.hasPrefix("--") {
                // Long options with an explicit value do not change -m detection; skip.
                i += 1
                continue
            }
            // Short option cluster (e.g. -uP, -uPm, -m).
            let flags = Array(tok.dropFirst())
            var f = 0
            var foundModule: String?
            var consumedNext = false
            while f < flags.count {
                let flag = flags[f]
                if flag == "c" {
                    return false // inline code has no server module
                } else if flag == "m" {
                    let rest = String(flags[(f + 1)...])
                    if !rest.isEmpty {
                        foundModule = rest
                        afterModuleIndex = i + 1
                    } else if i + 1 < tokens.count {
                        foundModule = tokens[i + 1]
                        afterModuleIndex = i + 2
                    } else {
                        return false
                    }
                    break
                } else if ["W", "X", "Q"].contains(flag) {
                    if f + 1 >= flags.count { consumedNext = true }
                    break
                }
                f += 1
            }
            if let foundModule {
                module = foundModule
                i = afterModuleIndex
                break
            }
            i += consumedNext ? 2 : 1
        }
        guard module == "server.server" else { return false }
        // Remaining arguments after the module: require --binary <splash> and --serve-record.
        var binaryValue: String?
        var hasServeRecord = false
        var k = i
        while k < tokens.count {
            let tok = tokens[k]
            if tok == "--binary" {
                if k + 1 < tokens.count {
                    binaryValue = tokens[k + 1]
                    k += 2
                    continue
                }
                return false
            }
            if tok.hasPrefix("--binary=") {
                binaryValue = String(tok.dropFirst("--binary=".count))
            } else if tok == "--serve-record" || tok.hasPrefix("--serve-record=") {
                hasServeRecord = true
            }
            k += 1
        }
        return hasServeRecord && binaryValue.map(isSplashBinaryValue) == true
    }
    private static func isPythonInterpreterName(_ base: String) -> Bool {
        let lower = base.lowercased()
        return lower.hasPrefix("python")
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
    /// Identity is captured first and re-verified after argv classification, so exec/PID reuse
    /// between the scan and the binding cannot attach an old role to a new process. A process
    /// whose rusage cannot be read (macOS refuses `proc_pid_rusage` for processes owned by other
    /// users) is not manageable — sampling, the panel and unload all use the same scope and skip
    /// it instead of counting an unkillable row.
    static func localModelProcesses() -> [ModelProc] {
        let src = source
        var out: [ModelProc] = []
        for entry in scanIdentities() {
            let name = entry.name
            let id = entry.identity
            guard src.usage(id.pid) != nil else { continue }
            let role: ModelRole?
            if name == "llama-server" {
                role = .runner
            } else if name == "splash" {
                let args = src.arguments(id.pid)
                role = isSplashEngine(path: id.path, args: args) ? .splashEngine : nil
            } else if name.lowercased().hasPrefix("python") {
                let args = src.arguments(id.pid)
                role = isSplashServer(args: args) ? .splashServer : nil
            } else {
                role = nil
            }
            guard let role, matches(id) else { continue }
            out.append(ModelProc(id: id, role: role, ppid: src.parentPID(id.pid)))
        }
        return out
    }
    static func parentPID(of pid: Int32) -> Int32 { source.parentPID(pid) }
    static func processGroup(of pid: Int32) -> Int32? { source.processGroup(pid) }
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
        source.identity(pid)
    }
    /// True when the pid still refers to the exact process captured in `identity` (same path and
    /// start time, and not a zombie).
    static func matches(_ id: ProcIdentity) -> Bool {
        guard isRunning(id.pid), let now = identity(of: id.pid) else { return false }
        return now.path == id.path
            && now.startSec == id.startSec
            && now.startUsec == id.startUsec
    }
    /// Re-verify the exact identity and then deliver `signal` to that pid. Returns false without
    /// signalling when the process exited or its identity changed.
    @discardableResult
    static func sendSignal(_ signal: Int32, to id: ProcIdentity) -> Bool {
        guard matches(id) else { return false }
        return source.signal(id.pid, signal) == 0
    }
    // MARK: - Command lines (KERN_PROCARGS2)
    /// Raw argv of a process via sysctl(KERN_PROCARGS2). Same-user processes only; [] otherwise.
    static func arguments(of pid: Int32) -> [String] {
        source.arguments(pid)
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
    // MARK: - Real libproc implementation + injectable source
    private static func realAllPIDs() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        guard got > 0 else { return [] }
        return Array(pids.prefix(Int(got)))
    }
    private static func realPath(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return "" }
        return String(cString: buffer)
    }
    private static func realName(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buffer, 256)
        guard n > 0 else { return "" }
        return String(cString: buffer)
    }
    private static func realUsage(of pid: Int32) -> (cpuNs: UInt64, rssBytes: UInt64)? {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, rebound)
            }
        }
        guard rc == 0 else { return nil }
        return usageSample(from: info)
    }
    private static func realIsRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard rc > 0 else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }
    private static func realParentPID(of pid: Int32) -> Int32 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return rc > 0 ? Int32(info.pbi_ppid) : 0
    }
    private static func realProcessGroup(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return rc > 0 ? Int32(info.pbi_pgid) : nil
    }
    private static func realIdentity(of pid: Int32) -> ProcIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard rc > 0 else { return nil }
        return ProcIdentity(
            pid: pid,
            path: realPath(of: pid),
            startSec: UInt64(info.pbi_start_tvsec),
            startUsec: UInt64(info.pbi_start_tvusec)
        )
    }
    private static func realArguments(of pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return [] }
        return parseProcArgs(Array(buffer.prefix(size)))
    }
    static let realSource = ProcSource(
        allPIDs: { realAllPIDs() },
        identity: { realIdentity(of: $0) },
        arguments: { realArguments(of: $0) },
        isRunning: { realIsRunning($0) },
        parentPID: { realParentPID(of: $0) },
        processGroup: { realProcessGroup(of: $0) },
        usage: { realUsage(of: $0) },
        path: { realPath(of: $0) },
        name: { realName(of: $0) },
        signal: { pid, sig in kill(pid, sig) }
    )
    /// Mutable snapshot source (tests swap in a fake and restore `.realSource`).
    static var source: ProcSource = realSource
}
