import XCTest
import Foundation
@testable import GameConsoleCore

/// Regression tests for the sampling fixes: short-window CPU reuse, 5 s refresh tolerance,
/// GPU read throttling + EMA, and VM-statistics memory math.
final class SamplerQualityTests: XCTestCase {

    func testSampleWindowClassification() {
        XCTAssertEqual(Sampler.sampleWindow(elapsed: 0), .reuse)
        XCTAssertEqual(Sampler.sampleWindow(elapsed: 0.01), .reuse)
        XCTAssertEqual(Sampler.sampleWindow(elapsed: 0.25), .compute)
        XCTAssertEqual(Sampler.sampleWindow(elapsed: 5.4), .compute,
                       "5 s refresh interval with timer tolerance must still compute")
        XCTAssertEqual(Sampler.sampleWindow(elapsed: 15.1), .reset)
    }

    func testMemoryPercentMath() {
        let normal = Sampler.memoryPercent(free: 36, inactive: 28, total: 100)
        XCTAssertEqual(normal?.free, 64)
        XCTAssertEqual(normal?.used, 36)

        let partial = Sampler.memoryPercent(free: 1, inactive: 1, total: 3)
        XCTAssertEqual(partial?.free, 67)
        XCTAssertEqual(partial?.used, 33)

        let full = Sampler.memoryPercent(free: 120, inactive: 20, total: 100)
        XCTAssertEqual(full?.free, 100)
        XCTAssertEqual(full?.used, 0)

        XCTAssertNil(Sampler.memoryPercent(free: 10, inactive: 10, total: 0))
    }

    func testGPUSmoothingEMA() {
        XCTAssertEqual(Sampler.smoothedGPU(previous: nil, raw: 42, alpha: 0.4), 42, accuracy: 0.0001)
        XCTAssertEqual(Sampler.smoothedGPU(previous: 20, raw: 30, alpha: 0.4), 24, accuracy: 0.0001)
        XCTAssertEqual(Sampler.smoothedGPU(previous: nil, raw: 150, alpha: 0.4), 100, accuracy: 0.0001)
        XCTAssertEqual(Sampler.smoothedGPU(previous: 10, raw: -5, alpha: 0.4), 6, accuracy: 0.0001)
    }

    func testCPUShortWindowReusesCachedValueAndMemoryIsUsedPercent() throws {
        let sampler = Sampler()
        sampler.sampleCPUOnly()
        Thread.sleep(forTimeInterval: 0.35)
        let first = sampler.sampleSystem()
        let prime = try XCTUnwrap(first.cpuPct, "a primed baseline yields a CPU reading")
        XCTAssertTrue((0.0...100.0).contains(prime))
        let firstMemUsed = try XCTUnwrap(first.memUsedPct)
        let firstMemFree = try XCTUnwrap(first.freeMemPct)
        XCTAssertEqual(firstMemUsed + firstMemFree, 100)

        // Second call must never produce a nil/out-of-range CPU reading; short-window reuse is
        // tested deterministically via sampleWindow above (host timing can exceed 0.2 s on CI).
        let second = sampler.sampleSystem()
        let secondCPU = try XCTUnwrap(second.cpuPct)
        XCTAssertTrue((0.0...100.0).contains(secondCPU))
    }

    func testGPUThrottleReusesRecentReading() throws {
        let sampler = Sampler()
        let first = sampler.sampleSystem()
        guard let firstGPU = first.gpuPct else {
            throw XCTSkip("No GPU utilization statistics on this host")
        }
        XCTAssertTrue((0...100).contains(firstGPU))
        let started = Date()
        let second = sampler.sampleSystem()
        if Date().timeIntervalSince(started) < 0.9 {
            XCTAssertEqual(second.gpuPct, firstGPU, "consecutive reads within 1 s reuse the cached GPU value")
        }
    }

    // MARK: P3: UInt64 conversion boundary (2^64 is representable as Double, UInt64(2^64) traps)

    func testParseGPUStatsRejectsTwoToThe64AndAcceptsNextDown() {
        let twoTo64: Double = 18_446_744_073_709_551_616.0
        XCTAssertEqual(twoTo64, Double(UInt64.max), "precondition: Double(UInt64.max) rounds up to 2^64")
        XCTAssertNil(Sampler.parseGPUStats(["In use system memory": twoTo64]).memBytes,
                     "2^64 is not convertible to UInt64 and must not trap")
        XCTAssertNil(Sampler.parseGPUStats(["In use system memory": NSNumber(value: UInt64.max)]).memBytes,
                     "NSNumber(UInt64.max).doubleValue rounds to 2^64 -> rejected")
        let below = twoTo64.nextDown
        let parsed = Sampler.parseGPUStats(["In use system memory": below])
        XCTAssertEqual(parsed.memBytes, UInt64(below))
        XCTAssertEqual(parsed.memBytes, 18_446_744_073_709_549_568)
        XCTAssertNil(Sampler.parseGPUStats(["Device Utilization %": twoTo64]).pct)
    }

    // MARK: P3: rssBytes is resident set size (not phys_footprint)

    func testRssBytesUsesResidentSizeOnModelAndProcessRows() {
        var info = rusage_info_v2()
        info.ri_resident_size = 111_000
        info.ri_phys_footprint = 999_000
        let sample = ProcessTable.usageSample(from: info)
        XCTAssertEqual(sample.rssBytes, 111_000, "rssBytes must come from ri_resident_size, not footprint")
        XCTAssertNotEqual(sample.rssBytes, info.ri_phys_footprint)

        let fake = FakeProcessTable()
        let pid: Int32 = 7101
        let path = "/opt/homebrew/bin/llama-server"
        let resident: UInt64 = 111_000
        fake.add(id: ProcessTable.ProcIdentity(pid: pid, path: path, startSec: 500, startUsec: 1),
                 args: [path, "--model", "/models/Qwen3-4B.gguf"], cpuNs: 0, rssBytes: resident)
        FakeProcessTable.install(fake)
        defer { FakeProcessTable.restore() }

        let sampler = Sampler()
        let modelRow = sampler.sampleSystem().llama.first { $0.pid == pid }
        XCTAssertEqual(modelRow?.name, "Qwen3-4B")
        XCTAssertEqual(modelRow?.rssBytes, resident, "CLI model row reports the injected resident size")

        _ = sampler.samplePanel(limit: 10) // baseline
        Thread.sleep(forTimeInterval: 1.05)
        fake.mutate(pid) { $0.cpuNs = 1_000_000_000 }
        let panel = sampler.samplePanel(limit: 10)
        XCTAssertEqual(panel.metrics.llama.first { $0.pid == pid }?.rssBytes, resident,
                       "panel model row reports the injected resident size")
        let processRow = panel.top.first { $0.pid == pid }
        XCTAssertNotNil(processRow, "the same process must appear in the top-process rows")
        XCTAssertEqual(processRow?.rssBytes, resident, "panel process row reports the injected resident size")
    }

    // MARK: P3: CLI and panel use the same model sampling scope (path readable, usage denied)

    func testSharedPathModelWithDeniedUsageIsSkippedConsistently() {
        let fake = FakeProcessTable()
        let visiblePID: Int32 = 7201
        let deniedPID: Int32 = 7202
        let path = "/opt/homebrew/bin/llama-server"
        fake.add(id: ProcessTable.ProcIdentity(pid: visiblePID, path: path, startSec: 600, startUsec: 1),
                 args: [path, "--model", "/models/Kept.gguf"], cpuNs: 1_000_000_000, rssBytes: 4096)
        fake.add(id: ProcessTable.ProcIdentity(pid: deniedPID, path: path, startSec: 600, startUsec: 2),
                 args: [path, "--model", "/models/Other.gguf"], cpuNs: 1_000_000_000, rssBytes: 8192)
        // Another user's llama-server: the path and identity are readable, rusage is refused.
        fake.usageDenied = [deniedPID]
        FakeProcessTable.install(fake)
        defer { FakeProcessTable.restore() }

        XCTAssertEqual(fake.procs[deniedPID]?.id.path, path, "precondition: path stays readable")
        let system = Sampler().sampleSystem()
        XCTAssertEqual(system.llama.map { $0.pid }, [visiblePID])
        let panel = Sampler().samplePanel(limit: 10).metrics
        XCTAssertEqual(panel.llama.map { $0.pid }, [visiblePID])
        XCTAssertEqual(system.llama.map { $0.pid }, panel.llama.map { $0.pid },
                       "CLI and panel must agree on which model runners exist")
        XCTAssertEqual(ProcessTable.localModelProcesses().map { $0.id.pid }, [visiblePID],
                       "unload targets the same manageable scope")
    }

    func testParseGPUStatsRejectsNonFiniteValues() {
        XCTAssertNil(Sampler.parseGPUStats(["Device Utilization %": Double.infinity]).pct)
        XCTAssertNil(Sampler.parseGPUStats(["Device Utilization %": Double.nan]).pct)
        XCTAssertNil(Sampler.parseGPUStats(["In use system memory": 1e30]).memBytes)
        let valid = Sampler.parseGPUStats(["Device Utilization %": 150, "In use system memory": 1024])
        XCTAssertEqual(valid.pct, 100)
        XCTAssertEqual(valid.memBytes, 1024)
    }

    // MARK: P2-B item 3: per-process CPU baseline is keyed by start time

    func testProcCPUPercentDoesNotCrossStartTimes() {
        let sampler = Sampler()
        let pid: Int32 = 4242
        func entry(startSec: UInt64, cpuNs: UInt64) -> ProcEntry {
            ProcEntry(pid: pid, path: "/usr/bin/python3", name: "python3", cpuNs: cpuNs,
                      rssBytes: 100, startSec: startSec, startUsec: 0)
        }
        let first = sampler.topProcessesLocked(snaps: [entry(startSec: 100, cpuNs: 0)],
                                               now: 1000, limit: 10)
        XCTAssertTrue(first.reset)
        let same = sampler.topProcessesLocked(snaps: [entry(startSec: 100, cpuNs: 2_000_000_000)],
                                              now: 1002, limit: 10)
        XCTAssertEqual(same.rows.count, 1)
        XCTAssertEqual(same.rows[0].cpuPct, 100, accuracy: 0.01)
        XCTAssertEqual(same.rows[0].startSec, 100)

        // Same pid + same path but a new start time: a new python task must not subtract the
        // old instance's CPU counters.
        let replaced = sampler.topProcessesLocked(snaps: [entry(startSec: 101, cpuNs: 4_000_000_000)],
                                                  now: 1004, limit: 10)
        XCTAssertTrue(replaced.rows.isEmpty,
                      "pid reuse with a new start time must not cross-subtract CPU")
        let next = sampler.topProcessesLocked(snaps: [entry(startSec: 101, cpuNs: 5_000_000_000)],
                                              now: 1006, limit: 10)
        XCTAssertEqual(next.rows.count, 1)
        XCTAssertEqual(next.rows[0].cpuPct, 50, accuracy: 0.01)
    }

    // MARK: P2-B item 6: free_count already includes speculative pages

    func testMemoryPercentDoesNotAddSpeculativePagesAgain() {
        let pct = Sampler.memoryPercent(freeCount: 25, speculativeCount: 5, inactiveCount: 20,
                                        pageSize: 4096, total: 100 * 4096)
        XCTAssertEqual(pct?.free, 45, "free_count already includes speculative; (25+20)/100 = 45%")
        XCTAssertEqual(pct?.used, 55)
    }

    // MARK: P2-B item 7: GPU pct/memory paired cache per device

    func testGPUStateIsPairedPerDeviceAndResetsOnStaleAndFailure() {
        let a = Sampler.GPURead(deviceID: 10, pct: 20, memBytes: 4 << 30)
        let s1 = Sampler.gpuState(after: a, previous: nil, now: 100)
        XCTAssertEqual(s1.displayPct, 20)
        XCTAssertEqual(s1.memBytes, 4 << 30)

        // Same device within the window keeps smoothing and an existing paired memory value.
        let s1b = Sampler.gpuState(after: Sampler.GPURead(deviceID: 10, pct: 30, memBytes: nil),
                                   previous: s1, now: 101.2)
        XCTAssertEqual(s1b.displayPct, 24)
        XCTAssertEqual(s1b.memBytes, 4 << 30)

        // Device A → B where B has no memory reading: B's load must not be paired with A's memory.
        let s2 = Sampler.gpuState(after: Sampler.GPURead(deviceID: 11, pct: 80, memBytes: nil),
                                  previous: s1b, now: 102.5)
        XCTAssertEqual(s2.displayPct, 80)
        XCTAssertNil(s2.memBytes, "device B must not inherit device A's GPU memory")

        // Long pause resets EMA and missing fields instead of smoothing across the gap.
        let s3 = Sampler.gpuState(after: Sampler.GPURead(deviceID: 11, pct: 100, memBytes: nil),
                                  previous: s2, now: 200)
        XCTAssertEqual(s3.displayPct, 100, "raw value after a stale gap, not 80 + 0.4 * 20")
        XCTAssertNil(s3.memBytes)

        // Persistent read failure clears the cached pair instead of showing stale values forever.
        let failed = Sampler.gpuState(after: nil, previous: s3, now: 201)
        XCTAssertNil(failed.displayPct)
        XCTAssertNil(failed.memBytes)
        let failedAgain = Sampler.gpuState(after: Sampler.GPURead(deviceID: 11, pct: nil, memBytes: nil),
                                           previous: s3, now: 202)
        XCTAssertNil(failedAgain.displayPct)
        XCTAssertNil(failedAgain.memBytes)

        // Within 1 s the cached pair is reused; after 1 s a fresh hardware read is due.
        XCTAssertFalse(Sampler.gpuSampleDue(lastRead: 100, now: 100.9))
        XCTAssertTrue(Sampler.gpuSampleDue(lastRead: 100, now: 101.1))
        XCTAssertTrue(Sampler.gpuSampleDue(lastRead: nil, now: 5))
    }
}
