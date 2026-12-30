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
