import XCTest
import Foundation
@testable import GameConsoleCore

final class LocalModelNameTests: XCTestCase {

    func testLlamaServerNameFromArguments() {
        XCTAssertEqual(
            LocalModelName.llamaServerName(args: ["llama-server", "--model", "/models/Qwen3-4B-Q4_K_M.gguf"]),
            "Qwen3-4B-Q4_K_M"
        )
        XCTAssertEqual(
            LocalModelName.llamaServerName(args: ["/x/llama-server", "-m", "/x/MyModel.gguf", "--port", "1"]),
            "MyModel"
        )
        XCTAssertEqual(
            LocalModelName.llamaServerName(args: ["llama-server", "--model=/models/foo.gguf"]),
            "foo"
        )
        XCTAssertNil(LocalModelName.llamaServerName(args: ["llama-server", "--port", "8080"]))
    }

    func testSplashModelNameFromArguments() {
        XCTAssertEqual(
            LocalModelName.splashName(args: ["splash", "serve-native", "/models/Qwen4-35B.gguf"]),
            "Qwen4-35B"
        )
        XCTAssertEqual(
            LocalModelName.splashName(args: ["splash", "serve-native", "--model", "/x/foo.gguf"]),
            "foo"
        )
        XCTAssertNil(LocalModelName.splashName(args: ["splash", "serve-native", "/m"]))
        XCTAssertNil(LocalModelName.splashName(args: ["splash", "serve"]))
    }

    func testOllamaManifestPathNaming() {
        XCTAssertEqual(
            OllamaModelCatalog.manifestDisplayName(relativePath: "ollama.com/library/qwen3-embedding/0.6b"),
            "qwen3-embedding:0.6b"
        )
        XCTAssertEqual(
            OllamaModelCatalog.manifestDisplayName(relativePath: "registry.ollama.ai/library/llama3/8b"),
            "llama3:8b"
        )
        XCTAssertEqual(
            OllamaModelCatalog.manifestDisplayName(relativePath: "modelscope.cn/unsloth/Qwen3.5-9B-GGUF/Q4_K_M"),
            "unsloth/Qwen3.5-9B-GGUF:Q4_K_M"
        )
        XCTAssertNil(OllamaModelCatalog.manifestDisplayName(relativePath: "ollama.com/onlytwo"))
    }

    // MARK: P3: positive cache is bounded by TTL

    func testOllamaCatalogCacheExpiresForRenameDeleteAndAliases() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gc-ollama-\(UUID().uuidString)")
        defer {
            OllamaModelCatalog.resetCacheForTests()
            OllamaModelCatalog.testNow = nil
            OllamaModelCatalog.testModelsRoot = nil
            try? fm.removeItem(at: root)
        }
        OllamaModelCatalog.testModelsRoot = root
        var now = Date(timeIntervalSince1970: 1_000)
        OllamaModelCatalog.testNow = { now }
        OllamaModelCatalog.resetCacheForTests()

        let digestHex = String(repeating: "a", count: 64)
        let blob = "/tmp/models/blobs/sha256-\(digestHex)"
        let manifests = root.appendingPathComponent("manifests/ollama.com/library/llama3")
        func writeManifest(tag: String) throws {
            try fm.createDirectory(at: manifests, withIntermediateDirectories: true)
            let body = #"{"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:\#(digestHex)"}]}"#
            try body.write(to: manifests.appendingPathComponent(tag), atomically: true, encoding: .utf8)
        }

        try writeManifest(tag: "8b")
        XCTAssertEqual(OllamaModelCatalog.modelName(forBlobPath: blob), "llama3:8b")

        // Rename while the same blob stays loaded: bounded TTL keeps the old name briefly, then refreshes.
        try fm.removeItem(at: manifests.appendingPathComponent("8b"))
        try writeManifest(tag: "9b")
        now = now.addingTimeInterval(OllamaModelCatalog.cacheTTL - 1)
        XCTAssertEqual(OllamaModelCatalog.modelName(forBlobPath: blob), "llama3:8b",
                       "positive cache hits are bounded by the TTL")
        now = now.addingTimeInterval(2)
        XCTAssertEqual(OllamaModelCatalog.modelName(forBlobPath: blob), "llama3:9b",
                       "renamed tag must be picked up after the TTL")

        // Delete: the old positive entry must not survive the TTL.
        try fm.removeItem(at: manifests.appendingPathComponent("9b"))
        now = now.addingTimeInterval(OllamaModelCatalog.cacheTTL + 1)
        XCTAssertNil(OllamaModelCatalog.modelName(forBlobPath: blob),
                     "deleted manifest must stop resolving after the TTL")

        // Same digest with multiple aliases: deterministic pick, then fall back after deletion.
        try writeManifest(tag: "10b")
        try writeManifest(tag: "2b")
        now = now.addingTimeInterval(OllamaModelCatalog.cacheTTL + 1)
        XCTAssertEqual(OllamaModelCatalog.modelName(forBlobPath: blob), "llama3:2b",
                       "multiple aliases for one digest pick the shortest/lexicographic name")
        try fm.removeItem(at: manifests.appendingPathComponent("2b"))
        now = now.addingTimeInterval(OllamaModelCatalog.cacheTTL + 1)
        XCTAssertEqual(OllamaModelCatalog.modelName(forBlobPath: blob), "llama3:10b")
    }

    func testOllamaBlobDigestAndManifestLayers() {
        let blob = "/Users/x/.ollama/models/blobs/sha256-06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439"
        XCTAssertEqual(OllamaModelCatalog.blobDigest(fromPath: blob),
                       "sha256:06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439")
        XCTAssertNil(OllamaModelCatalog.blobDigest(fromPath: "/models/foo.gguf"))

        let json = """
        {"layers":[
          {"mediaType":"application/vnd.ollama.image.model","digest":"sha256:model"},
          {"mediaType":"application/vnd.ollama.image.template","digest":"sha256:template"}
        ]}
        """
        XCTAssertEqual(OllamaModelCatalog.modelLayerDigests(fromManifestData: Data(json.utf8)),
                       ["sha256:model"])
        XCTAssertTrue(OllamaModelCatalog.modelLayerDigests(fromManifestData: Data("{}".utf8)).isEmpty)
    }
}
