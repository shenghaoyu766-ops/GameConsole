import XCTest
import Foundation
@testable import GameConsoleCore

/// Read-only entry points (`on --dry-run`, `status`) must not create or touch any file.
final class ZeroWriteTests: XCTestCase {
    private var cleanup: [URL] = []

    override func tearDown() {
        for url in cleanup {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        cleanup.removeAll()
        super.tearDown()
    }

    private func makeEmptyHome() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GameConsoleZeroWrite-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        cleanup.append(root)
        return home
    }

    private func makeEnv(home: URL) -> HermesEnv {
        HermesEnv(hermesHome: home, hermesBin: "/nonexistent/hermes", colimaBin: nil)
    }

    /// `find`-style snapshot with type, size and mtime for the root and every descendant.
    private func snapshot(_ root: URL) -> [String] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
                                      .contentModificationDateKey]
        func row(_ url: URL, _ label: String) -> String {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let kind: String
            if values?.isSymbolicLink == true {
                kind = "link"
            } else if values?.isDirectory == true {
                kind = "dir"
            } else {
                kind = "file"
            }
            let size = values?.fileSize ?? -1
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? -1
            return "\(label) kind=\(kind) size=\(size) mtime=\(String(format: "%.9f", mtime))"
        }
        var rows = [row(root, ".")]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: []
        ) else { return rows }
        for case let url as URL in enumerator {
            let prefix = root.path + "/"
            let rel = url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.path
            rows.append(row(url, rel))
        }
        return rows.sorted()
    }

    func testDryRunOnEmptyHermesHomeWritesNothing() throws {
        let home = try makeEmptyHome()
        let env = makeEnv(home: home)
        let engine = GameEngine(env: env, selfExecutable: "/bin/sh")

        let before = snapshot(home)
        let result = engine.turnOn(dryRun: true)
        let after = snapshot(home)

        XCTAssertTrue(result.ok, result.output)
        XCTAssertTrue(result.output.contains("(dry run: nothing changed)"), result.output)
        XCTAssertEqual(after, before, "dry-run must not create, delete or modify any file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.stateDir.path), "no state/ directory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.opLockFile.path), "no op lock file")
    }

    func testDryRunWithMissingHermesHomeDoesNotCreateIt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GameConsoleZeroWrite-\(UUID().uuidString)")
        cleanup.append(root)
        let home = root.appendingPathComponent("missing-home")
        let env = makeEnv(home: home)

        let result = GameEngine(env: env, selfExecutable: "/bin/sh").turnOn(dryRun: true)

        XCTAssertTrue(result.ok, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path), "HERMES_HOME must not be created")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "parent must not be created")
    }

    func testDryRunSucceedsWithReadOnlyHermesHome() throws {
        let home = try makeEmptyHome()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)
        }
        let env = makeEnv(home: home)
        let before = snapshot(home)

        let result = GameEngine(env: env, selfExecutable: "/bin/sh").turnOn(dryRun: true)

        XCTAssertTrue(result.ok, result.output)
        XCTAssertEqual(snapshot(home), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.stateDir.path))
    }

    func testStatusWritesNothing() throws {
        let home = try makeEmptyHome()
        let env = makeEnv(home: home)
        let engine = GameEngine(env: env, selfExecutable: "/bin/sh")

        let before = snapshot(home)
        let report = engine.status()

        XCTAssertNil(report.state)
        XCTAssertEqual(snapshot(home), before, "status must be read-only")
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.stateDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.opLockFile.path))
    }
}
