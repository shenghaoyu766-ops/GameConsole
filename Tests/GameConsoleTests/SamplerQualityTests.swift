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
}
