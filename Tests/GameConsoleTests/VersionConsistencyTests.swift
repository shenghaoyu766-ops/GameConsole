import XCTest
import Foundation
@testable import GameConsoleCore

/// Every hardcoded version literal must match Info.plist's CFBundleShortVersionString.
final class VersionConsistencyTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func readSource(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    func testHardcodedVersionsMatchInfoPlist() throws {
        let plistURL = repoRoot.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let version = try XCTUnwrap(plist["CFBundleShortVersionString"] as? String)
        XCTAssertFalse(version.isEmpty)

        XCTAssertEqual(CLI.version, "GameConsole \(version)",
                       "CLI.version must match Info.plist")

        let cliSource = try readSource("Sources/GameConsoleCore/CLI.swift")
        XCTAssertEqual(firstCapture(#"static let version = "GameConsole ([^"]+)""#, in: cliSource),
                       version, "CLI.swift literal must match Info.plist")

        let dashboard = try readSource("Sources/GameConsole/DashboardView.swift")
        XCTAssertEqual(firstCapture(#"Text\("v([^"]+)"\)"#, in: dashboard),
                       version, "DashboardView.swift hardcoded version must match Info.plist")

        let settings = try readSource("Sources/GameConsole/SettingsView.swift")
        XCTAssertEqual(
            firstCapture(#"CFBundleShortVersionString"\) as\? String \?\? "([^"]+)""#, in: settings),
            version, "SettingsView.swift fallback version must match Info.plist"
        )
    }
}
