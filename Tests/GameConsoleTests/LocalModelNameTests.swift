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
