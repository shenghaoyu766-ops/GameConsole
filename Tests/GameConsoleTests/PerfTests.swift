import XCTest
@testable import GameConsoleCore

final class PerfTests: XCTestCase {
    func testSamplePanelTimingBudget() {
        let sampler = Sampler()
        _ = sampler.samplePanel(limit: 16)
        var best = Double.greatestFiniteMagnitude
        for _ in 0..<20 {
            let start = Date()
            _ = sampler.samplePanel(limit: 16)
            best = min(best, Date().timeIntervalSince(start) * 1000)
        }
        print(String(format: "PERF samplePanel best ms: %.2f", best))
        XCTAssertLessThan(best, 60.0, "samplePanel should stay well under a 60 ms tick budget")
    }

    func testSampleSystemTimingBudget() {
        let sampler = Sampler()
        var best = Double.greatestFiniteMagnitude
        for _ in 0..<20 {
            let start = Date()
            _ = sampler.sampleSystem()
            best = min(best, Date().timeIntervalSince(start) * 1000)
        }
        print(String(format: "PERF sampleSystem best ms: %.2f", best))
        XCTAssertLessThan(best, 60.0)
    }

    func testBaseNameEdgeCases() {
        XCTAssertEqual(ProcessTable.baseName("/usr/bin/llama-server"), "llama-server")
        XCTAssertEqual(ProcessTable.baseName("llama-server"), "llama-server")
        XCTAssertEqual(ProcessTable.baseName("/"), "/")
        XCTAssertEqual(ProcessTable.baseName(""), "")
        XCTAssertEqual(ProcessTable.baseName("/a/b/"), "/a/b/")
        XCTAssertEqual(ProcessTable.baseName("/Users/测试 目录/程序"), "程序")
    }
}
