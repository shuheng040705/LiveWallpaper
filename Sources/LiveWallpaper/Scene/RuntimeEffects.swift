import Foundation
import CryptoKit
import Metal

/// A request identifies one scene permutation. Texture names and animated uniform
/// values are deliberately excluded: only slot occupancy affects preprocessing.
struct RuntimeEffectRequest: Hashable, Codable {
    let name: String
    var combos: [String: String] = [:]
    var slots: [[Int]] = []
    var passCombos: [[String: String]] = []

    init(_ effect: [String: Any]) {
        name = SceneDocument.weEffectName(effect["file"] as? String ?? "")
        for pass in effect["passes"] as? [[String: Any]] ?? [] {
            let overrides = (pass["combos"] as? [String: Any] ?? [:]).mapValues { value in
                (value as? NSNumber).map { String($0.intValue) } ?? "\(value)"
            }
            passCombos.append(overrides)
            combos.merge(overrides) { _, latest in latest }
            let textures = pass["textures"] as? [Any] ?? []
            slots.append(textures.indices.filter {
                !(VecParse.unwrap(textures[$0]) as? String ?? "").isEmpty
            })
        }
    }

    func needsTranslation(in manifest: [String: WEEffectChain.EffectDef]) -> Bool {
        guard let effect = manifest[name] else {
            // Keep the established basename fallback for copies of built-in effects.
            return !SceneDocument.isEffectTranspiled(name)
        }
        if combos.isEmpty { return !effect.variants.contains { $0.combos.isEmpty } }
        // A single variant must satisfy the request. Matching values independently
        // across different variants is insufficient (e.g. blend mode + FFT size).
        return !effect.variants.contains { variant in
            combos.allSatisfy { key, value in
                variant.combos[key] == value || (value == "0" && variant.combos[key] == nil)
            } && variant.combos.allSatisfy { key, value in
                combos[key] == value || (combos[key] == nil && value == "0")
            }
        }
    }
}

struct RuntimeEffects {
    typealias Pass = WEEffectChain.PassDef
    struct Entry {
        let key: String
        let passes: [Pass]
    }
    var entries: [RuntimeEffectRequest: Entry] = [:]
    var errors: [String] = []
    var libraries: [String: MTLLibrary] = [:]
    var pipelines: [String: MTLRenderPipelineState] = [:]

    // Only scoped to synchronous parsing, just like VecParse.overrides. The resulting
    // document owns immutable resources. Other screens and previews never see them.
    @TaskLocal static var current = RuntimeEffects()

    static func resolve(objects: [[String: Any]], source: SceneSource) -> RuntimeEffects {
        guard WPEnv.vars["WP_NO_RUNTIME_FX"] == nil,
              let tools = Bundle.main.resourceURL?.appendingPathComponent("ShaderCompiler"),
              let version = try? String(contentsOf: tools.appendingPathComponent("version"), encoding: .utf8),
              let manifest = WEEffectChain.bundled?.effects else { return .init() }
        var requests: [RuntimeEffectRequest] = []
        var seen = Set<RuntimeEffectRequest>()
        for object in objects {
            for effect in object["effects"] as? [[String: Any]] ?? [] {
                let request = RuntimeEffectRequest(effect)
                guard !request.name.isEmpty, request.needsTranslation(in: manifest),
                      seen.insert(request).inserted else { continue }
                requests.append(request)
            }
        }
        guard !requests.isEmpty else { return .init() }
        let paths = Set(source.allPaths)
        requests.removeAll { !paths.contains("effects/\($0.name)/effect.json") }
        guard !requests.isEmpty else { return .init() }
        do {
            let batch = try ShaderCompiler.Batch(requests: requests, paths: paths, source: source, version: version)
            let result = try ShaderCompiler.compile(batch, tools: tools)
            for error in result.errors { Log.write("RuntimeFX: \(error)") }
            guard let device = MTLCreateSystemDefaultDevice(), let validator = WEEffectChain(device: device) else {
                return .init()
            }
            var overlay = RuntimeEffects(errors: result.errors)
            for (i, request) in requests.enumerated() {
                guard let variant = result.variants[String(i)] else { continue }
                guard let passes = variant.passes else {
                    let error = "Invalid pass metadata: \(request.name)"
                    overlay.errors.append(error)
                    Log.write("RuntimeFX: \(error)")
                    continue
                }
                guard validator.prepareRuntime(passes, sources: result.sources, into: &overlay) else {
                    overlay.errors.append("Metal pipeline failed: \(request.name)")
                    Log.write("RuntimeFX: rejected Metal pipeline \(request.name)")
                    continue
                }
                let key = "@runtime/\(i)/\(request.name)"
                overlay.entries[request] = Entry(key: key, passes: passes)
                Log.write("RuntimeFX: ready \(request.name) \(request.combos) passes=\(passes.count)")
            }
            return overlay
        } catch {
            Log.write("RuntimeFX: \(error), keeping bundled effects")
            return .init(errors: [String(describing: error)])
        }
    }
}

enum ShaderCompiler {
    private static let lock = NSLock()
    private enum Failure: Error { case sizeLimit, timeout, worker(Int32, String), invalidOutput }

    struct Batch: Encodable {
        let version: String
        let requests: [RuntimeEffectRequest]
        var files: [String: String] = [:]
        var headers: [String: String] = [:]

        init(requests: [RuntimeEffectRequest], paths: Set<String>, source: SceneSource, version: String) throws {
            self.version = version
            self.requests = requests
            guard requests.count <= 48 else { throw Failure.sizeLimit }
            let definitions = Set(requests.map { "effects/\($0.name)/effect.json" })
            var remaining = 8 << 20
            for path in paths {
                let shader = path.hasPrefix("shaders/") && ["vert", "frag", "h", "glsl"].contains((path as NSString).pathExtension)
                let material = path.hasPrefix("materials/") && path.hasSuffix(".json")
                guard shader || material || definitions.contains(path) else { continue }
                guard path.utf8.count <= 512, files.count < 2048,
                      let data = source.boundedData(for: path, limit: min(remaining, 1 << 20)) else {
                    throw Failure.sizeLimit
                }
                remaining -= data.count
                files["pkg/" + path] = String(decoding: data, as: UTF8.self)
                // TEX0FORMAT depends only on the .tex header, never its pixel bytes.
                if !shader, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    for pass in json["passes"] as? [[String: Any]] ?? [] {
                        guard let name = (pass["textures"] as? [Any])?.first as? String else { continue }
                        let ref = "materials/\(name).tex"
                        if paths.contains(ref), let bytes = source.boundedData(for: ref, limit: 64, prefixOnly: true) {
                            headers[ref] = bytes.map { String(format: "%02x", $0) }.joined()
                        }
                    }
                }
            }
        }

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    struct Output: Decodable {
        // A workshop effect with unsupported pass metadata must not hide
        // unrelated effects that translated successfully in the same batch.
        struct Variant: Decodable {
            let passes: [RuntimeEffects.Pass]?
            init(from decoder: Decoder) throws {
                passes = try? [RuntimeEffects.Pass](from: decoder)
            }
        }
        let variants: [String: Variant]
        let sources: [String: String]
        let errors: [String]
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func compile(_ batch: Batch, tools: URL) throws -> Output {
        let data = try batch.encoded()
        let key = digest(data)
        let fm = FileManager.default
        let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.a55555.livewallpaper/ShaderCompiler")
        let file = cache.appendingPathComponent(key + ".json")
        // Concurrent previews of the same wallpaper share cold compilations.
        lock.lock()
        defer { lock.unlock() }
        let saved = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let (result, _) = try? decode(file, requests: batch.requests.count),
           result.errors.isEmpty || (saved?.timeIntervalSinceNow ?? -.infinity) > -3600 {
            Log.write("RuntimeFX: cache hit \(key.prefix(12))")
            return result
        }
        Log.write("RuntimeFX: compile \(key.prefix(12)) requests=\(batch.requests.count)")
        let work = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        try data.write(to: work.appendingPathComponent("input.json"))
        try run(tools: tools, work: work)
        let (output, raw) = try decode(work.appendingPathComponent("output.json"), requests: batch.requests.count)
        do {
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try raw.write(to: file, options: .atomic)
            trim(cache)
        } catch { Log.write("RuntimeFX: cache write failed \(error)") }
        return output
    }

    private static func decode(_ file: URL, requests: Int) throws -> (Output, Data) {
        let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= 16 << 20 else { throw Failure.sizeLimit }
        let data = try Data(contentsOf: file)
        let output = try JSONDecoder().decode(Output.self, from: data)
        guard output.variants.count + output.errors.count == requests,
              output.variants.keys.allSatisfy({ (0..<requests).contains(Int($0) ?? -1) }) else {
            throw Failure.invalidOutput
        }
        for variant in output.variants.values {
            for pass in variant.passes ?? [] {
                for stage in [pass.vert, pass.frag].compactMap({ $0 }) where output.sources[stage.metal] == nil {
                    throw Failure.invalidOutput
                }
            }
        }
        for (key, text) in output.sources where key != "runtime-\(digest(Data(text.utf8))).metal" {
            throw Failure.invalidOutput
        }
        return (output, data)
    }

    private static func trim(_ cache: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: cache,
            includingPropertiesForKeys: Array(keys)) else { return }
        let entries = files.filter { $0.pathExtension == "json" }.map { ($0, try? $0.resourceValues(forKeys: keys)) }
        var total = 0
        for (file, info) in entries.sorted(by: { ($0.1?.contentModificationDate ?? .distantPast) > ($1.1?.contentModificationDate ?? .distantPast) }) {
            total += info?.fileSize ?? 0
            if total > 128 << 20 { try? FileManager.default.removeItem(at: file) }
        }
    }

    private static func run(tools: URL, work: URL) throws {
        // Foundation can shorten /private/var to /var. The sandbox compares
        // kernel paths, so canonicalize both *existing* directories with realpath.
        func canonical(_ url: URL) throws -> URL {
            guard let path = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
            defer { free(path) }
            return URL(fileURLWithPath: String(cString: path))
        }
        let tools = try canonical(tools)
        let work = try canonical(work)
        let process = Process()
        process.currentDirectoryURL = work
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-D", "TOOLS=\(tools.path)", "-D", "WORK=\(work.path)",
                             "-f", tools.appendingPathComponent("shader_worker.sb").path,
                             tools.appendingPathComponent("bin/python3.12").path, "-ISB",
                             tools.appendingPathComponent("we_runtime.py").path]
        process.environment = ["HOME": work.path, "TMPDIR": work.path, "PATH": tools.appendingPathComponent("bin").path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let diagnostics = work.appendingPathComponent("stderr")
        try Data().write(to: diagnostics)
        let stderr = try FileHandle(forWritingTo: diagnostics)
        defer { try? stderr.close() }
        process.standardError = stderr
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + 20) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw Failure.timeout
        }
        guard process.terminationStatus == 0 else {
            let handle = try FileHandle(forReadingFrom: diagnostics)
            defer { try? handle.close() }
            let detail = String(decoding: try handle.read(upToCount: 1024) ?? Data(), as: UTF8.self)
            throw Failure.worker(process.terminationStatus, detail)
        }
    }
}
