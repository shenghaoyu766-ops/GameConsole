import Foundation
import Darwin

/// Resolves human-readable model names for local model engine processes.
enum LocalModelName {
    /// `llama-server --model <path>` / `-m <path>` / `--model=<path>`.
    static func llamaServerName(args: [String]) -> String? {
        guard let path = argumentValue(after: ["--model", "--model-path", "-m"], in: args) else { return nil }
        return displayName(forPath: path)
    }
    /// Splash native engine: `splash serve-native <model>` (or an explicit `--model` flag).
    static func splashName(args: [String]) -> String? {
        if let path = argumentValue(after: ["--model", "-m"], in: args) {
            return displayName(forPath: path)
        }
        guard let i = args.firstIndex(of: "serve-native"), i + 1 < args.count else { return nil }
        let candidate = args[i + 1]
        guard !candidate.hasPrefix("-"), looksLikeModelPath(candidate) else { return nil }
        return displayName(forPath: candidate)
    }
    /// GGUF/Splash file basename minus extension, or the Ollama `name:tag` for blob paths.
    static func displayName(forPath path: String) -> String? {
        if let ollama = OllamaModelCatalog.modelName(forBlobPath: path) { return ollama }
        var name = URL(fileURLWithPath: path).lastPathComponent
        let lower = name.lowercased()
        for ext in [".gguf", ".safetensors", ".ggml", ".bin"] where lower.hasSuffix(ext) {
            name = String(name.dropLast(ext.count))
            break
        }
        guard !name.isEmpty, name != "/", !name.hasPrefix("sha256-") else { return nil }
        return name
    }
    private static func argumentValue(after flags: [String], in args: [String]) -> String? {
        for (i, arg) in args.enumerated() where flags.contains(arg) && i + 1 < args.count {
            let value = args[i + 1]
            if !value.isEmpty, !value.hasPrefix("-") { return value }
        }
        for arg in args {
            for flag in flags where arg.hasPrefix(flag + "=") {
                let value = String(arg.dropFirst(flag.count + 1))
                if !value.isEmpty { return value }
            }
        }
        return nil
    }
    private static func looksLikeModelPath(_ path: String) -> Bool {
        if OllamaModelCatalog.blobDigest(fromPath: path) != nil { return true }
        let lower = path.lowercased()
        if [".gguf", ".safetensors", ".ggml", ".bin"].contains(where: { lower.hasSuffix($0) }) { return true }
        return FileManager.default.fileExists(atPath: path)
    }
}

/// Maps Ollama's `models/blobs/sha256-*` model weights back to `name:tag` using the manifest
/// links (`manifests/` legacy or `manifests-v2/` in Ollama 0.40+). Read-only, in-process.
enum OllamaModelCatalog {
    private static let lock = NSLock()
    private static var digestToName: [String: String] = [:]
    private static var loaded = false
    private static var lastLoad = Date.distantPast
    /// Positive AND negative cache entries expire after this interval so renaming or deleting a
    /// manifest is picked up within `cacheTTL` even while the same blob stays loaded (previously a
    /// positive hit was returned forever, keeping a stale tag name).
    static let cacheTTL: TimeInterval = 60
    /// Test seams (never set in production code): fake clock and manifest root.
    static var testNow: (() -> Date)?
    static var testModelsRoot: URL?
    static func resetCacheForTests() {
        lock.lock()
        defer { lock.unlock() }
        digestToName = [:]
        loaded = false
        lastLoad = .distantPast
    }

    static func modelName(forBlobPath path: String) -> String? {
        guard let digest = blobDigest(fromPath: path) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let now = testNow?() ?? Date()
        if !loaded || now.timeIntervalSince(lastLoad) >= Self.cacheTTL {
            loadLocked(now: now)
        }
        return digestToName[digest]
    }
    static func blobDigest(fromPath path: String) -> String? {
        let base = URL(fileURLWithPath: path).lastPathComponent
        guard base.hasPrefix("sha256-") else { return nil }
        let hex = String(base.dropFirst("sha256-".count))
        guard hex.count >= 16, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return "sha256:" + hex
    }
    /// `ollama.com/library/qwen3-embedding/0.6b` -> `qwen3-embedding:0.6b`;
    /// `modelscope.cn/unsloth/Qwen3.5-9B-GGUF/Q4_K_M` -> `unsloth/Qwen3.5-9B-GGUF:Q4_K_M`.
    static func manifestDisplayName(relativePath: String) -> String? {
        var parts = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 3 else { return nil }
        parts.removeFirst() // registry host
        if parts.first == "library" { parts.removeFirst() }
        guard parts.count >= 2 else { return nil }
        let tag = parts.removeLast()
        return parts.joined(separator: "/") + ":" + tag
    }
    static func modelLayerDigests(fromManifestData data: Data) -> [String] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let layers = obj["layers"] as? [[String: Any]] else { return [] }
        let all = layers.compactMap { $0["digest"] as? String }
        let model = layers
            .filter { (($0["mediaType"] as? String) ?? "").hasSuffix(".image.model") }
            .compactMap { $0["digest"] as? String }
        return model.isEmpty ? all : model
    }
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    private static func loadLocked(now: Date) {
        lastLoad = now
        digestToName = [:]
        let fm = FileManager.default
        let base: URL
        if let testRoot = testModelsRoot {
            base = testRoot
        } else if let envBase = ProcessInfo.processInfo.environment["OLLAMA_MODELS"], !envBase.isEmpty {
            base = URL(fileURLWithPath: (envBase as NSString).expandingTildeInPath)
        } else {
            base = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ollama/models")
        }
        for dirName in ["manifests", "manifests-v2"] {
            // `FileManager.enumerator` yields real paths (/private/var/...); canonicalize the root
            // with realpath(3) so the prefix comparison matches (URL.resolvingSymlinksInPath keeps
            // the /var form on macOS).
            let root = URL(fileURLWithPath: Self.realPath(base.appendingPathComponent(dirName).path))
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
                  let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                 options: []) else { continue }
            let prefix = root.path + "/"
            for case let url as URL in enumerator {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
                guard url.path.hasPrefix(prefix) else { continue }
                let rel = String(url.path.dropFirst(prefix.count))
                guard let display = manifestDisplayName(relativePath: rel),
                      let data = try? Data(contentsOf: url) else { continue }
                for digest in modelLayerDigests(fromManifestData: data) {
                    if let existing = digestToName[digest],
                       (existing.count, existing) <= (display.count, display) { continue }
                    digestToName[digest] = display
                }
            }
        }
        loaded = true
    }
}
