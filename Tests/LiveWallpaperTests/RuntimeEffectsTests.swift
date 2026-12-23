import XCTest
@testable import LiveWallpaper

final class RuntimeEffectsTests: XCTestCase {
    private func request(_ values: [String: Int], texture: String? = nil) -> RuntimeEffectRequest {
        RuntimeEffectRequest([
            "file": "effects/custom/effect.json",
            "passes": [
                ["combos": values, "textures": [NSNull(), (texture as Any?) ?? NSNull()]] as [String: Any],
                ["combos": ["MODE": 2]]
            ]
        ])
    }

    func testSingleVariantMustCoverAllRequestedCombos() {
        let def = WEEffectChain.EffectDef(variants: [
            .init(combos: ["MODE": "2", "BANDS": "16"], passes: []),
            .init(combos: ["MODE": "1", "BANDS": "64"], passes: [])
        ])
        XCTAssertTrue(request(["BANDS": 64]).needsTranslation(in: ["custom": def]))
        XCTAssertFalse(request(["BANDS": 16]).needsTranslation(in: ["custom": def]))
        XCTAssertTrue(request(["BANDS": 16]).needsTranslation(in: [:]))
    }

    func testContentAndSlotOccupancyInvalidateCache() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("shaders"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = FolderSceneSource(root: folder)
        let stage = folder.appendingPathComponent("shaders/test.frag")
        func key(_ texture: String?, version: String = "a") throws -> String {
            let batch = try ShaderCompiler.Batch(requests: [request([:], texture: texture)],
                paths: Set(source.allPaths), source: source, version: version)
            return try ShaderCompiler.digest(batch.encoded())
        }
        try Data("a".utf8).write(to: stage)
        let original = try key("cover")
        XCTAssertEqual(original, try key("other"))
        XCTAssertNotEqual(original, try key(nil))
        XCTAssertNotEqual(original, try key("cover", version: "b"))
        try Data("b".utf8).write(to: stage)
        XCTAssertNotEqual(original, try key("cover"))
        XCTAssertNil(source.boundedData(for: "shaders/test.frag", limit: 0))
        XCTAssertNil(source.boundedData(for: "../shaders/test.frag", limit: 64))
    }

    func testSceneScopeBindsMaterialDefaultsAndRespectsSceneTextures() throws {
        let pass = try JSONDecoder().decode(WEEffectChain.PassDef.self, from: Data(#"""
        {"materialTextures":[null,"coast","wind"],"uniformMeta":{"g_Texture1":{"combo":"ENABLE"}}}
        """#.utf8))
        let effect: [String: Any] = [
            "file": "effects/custom/effect.json",
            "passes": [["textures": [NSNull(), "override"] as [Any]]]
        ]
        let overlay = RuntimeEffects(entries: [RuntimeEffectRequest(effect): .init(key: "@runtime/0/custom", passes: [pass])])
        func parse() throws -> LayerEffect {
            try XCTUnwrap(SceneDocument.parseEffects([effect], keepWENamed: true).first)
        }
        try RuntimeEffects.$current.withValue(overlay) {
            let parsed = try parse()
            XCTAssertEqual(parsed.weName, "custom")
            XCTAssertEqual(parsed.shaderKey, "@runtime/0/custom")
            XCTAssertEqual(parsed.weAux, [1: "override", 2: "wind"])
            XCTAssertEqual(parsed.weCombos["ENABLE"], "1")
        }
        let original = try parse()
        XCTAssertEqual(original.shaderKey, "custom")
        XCTAssertEqual(original.weAux, [1: "override"])
    }

    func testMalformedVariantDoesNotDiscardOtherEffects() throws {
        let output = try JSONDecoder().decode(ShaderCompiler.Output.self, from: Data(#"""
        {"sources":{},"errors":[],"variants":{"0":[{"bind":"invalid"}],"1":[{"shader":"valid"}]}}
        """#.utf8))
        XCTAssertNil(output.variants["0"]?.passes)
        XCTAssertEqual(output.variants["1"]?.passes?.first?.shader, "valid")
    }

    func testUnsafeReflectedBufferOffsetsAreRejected() {
        func valid(_ offset: Int, _ count: Int?, _ stride: Int?) -> Bool {
            WEEffectChain.validRuntimeUniform(.init(name: "g_AudioSpectrum64Left", offset: offset,
                                                    type: "float", array: count, arrayStride: stride))
        }
        XCTAssertTrue(valid(64, 64, 16))
        XCTAssertFalse(valid(1, nil, nil))
        XCTAssertFalse(valid(-1, nil, nil))
        XCTAssertFalse(valid(1024, Int.max, 16))
        XCTAssertFalse(valid(64000, 256, 16))
        XCTAssertFalse(valid(0, 16, -1))
    }
}
