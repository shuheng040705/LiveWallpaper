import XCTest
import simd
@testable import LiveWallpaper

final class ParticleAndNoiseTests: XCTestCase {

    // MARK: - In-Memory SceneSource

    private final class InMemorySceneSource: SceneSource {
        private let files: [String: Data]

        init(_ jsonObjects: [String: Any]) {
            var map: [String: Data] = [:]
            for (path, obj) in jsonObjects {
                if let data = obj as? Data {
                    map[path] = data
                } else if let data = try? JSONSerialization.data(withJSONObject: obj) {
                    map[path] = data
                }
            }
            self.files = map
        }

        func data(for relativePath: String) -> Data? {
            files[relativePath.replacingOccurrences(of: "\\", with: "/")]
        }

        var allPaths: [String] { Array(files.keys) }
    }

    // MARK: - WENoise Tests

    func testWENoiseDeterminism() {
        let coords: [(Double, Double, Double)] = [
            (0.0, 0.0, 0.0),
            (1.25, -3.5, 7.75),
            (-42.1, 13.37, -0.001),
            (128.9, 255.4, 511.6)
        ]
        for (x, y, z) in coords {
            let a = WENoise.perlin(x, y, z)
            let b = WENoise.perlin(x, y, z)
            XCTAssertEqual(a, b, "perlin must be deterministic for (\(x), \(y), \(z))")
        }

        let p = SIMD3<Float>(3.25, -4.5, 1.75)
        XCTAssertEqual(WENoise.perlinVec3(p), WENoise.perlinVec3(p))
        XCTAssertEqual(WENoise.curl(p), WENoise.curl(p))
    }

    func testWENoiseBoundednessAndVariation() {
        var minVal = Double.greatestFiniteMagnitude
        var maxVal = -Double.greatestFiniteMagnitude
        for ix in -5...5 {
            for iy in -5...5 {
                let v = WENoise.perlin(Double(ix) * 0.37, Double(iy) * 0.43, 0.19)
                XCTAssertTrue(v.isFinite)
                XCTAssertGreaterThanOrEqual(v, -1.5)
                XCTAssertLessThanOrEqual(v, 1.5)
                minVal = min(minVal, v)
                maxVal = max(maxVal, v)
            }
        }
        XCTAssertGreaterThan(maxVal - minVal, 0.1, "Perlin noise should vary across coordinates")
    }

    func testWENoiseNonTrappingOnNonFiniteAndHugeCoordinates() {
        let edgeInputs: [(Double, Double, Double)] = [
            (.nan, 0, 0),
            (0, .nan, 0),
            (0, 0, .nan),
            (.nan, .nan, .nan),
            (.infinity, 1.0, 2.0),
            (-.infinity, 1.0, 2.0),
            (1.0, .infinity, -.infinity),
            (1e20, -1e20, 1e30),
            (Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude, 0)
        ]
        for (x, y, z) in edgeInputs {
            let v = WENoise.perlin(x, y, z)
            XCTAssertTrue(v.isFinite, "perlin(\(x), \(y), \(z)) should return a finite value, got \(v)")
        }

        let vecInputs: [SIMD3<Float>] = [
            SIMD3(.nan, 0, 0),
            SIMD3(.infinity, -.infinity, 1),
            SIMD3(1e20, -1e20, 1e30),
            SIMD3(Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, 0)
        ]
        for p in vecInputs {
            let pv = WENoise.perlinVec3(p)
            XCTAssertTrue(pv.x.isFinite && pv.y.isFinite && pv.z.isFinite, "perlinVec3(\(p)) must be finite")
            let cv = WENoise.curl(p)
            XCTAssertTrue(cv.x.isFinite && cv.y.isFinite && cv.z.isFinite, "curl(\(p)) must be finite")
        }
    }

    // MARK: - ParticleParser Tests

    func testParticleParserParsesMinimalSpec() {
        let materialJSON: [String: Any] = [
            "passes": [
                [
                    "blending": "additive",
                    "textures": ["particle/spark"],
                    "constantshadervalues": [
                        "ui_editor_properties_overbright": 2.5
                    ]
                ]
            ]
        ]
        let particleJSON: [String: Any] = [
            "maxcount": 42,
            "starttime": 1.5,
            "material": "materials/spark.json",
            "emitter": [
                [
                    "name": "sphererandom",
                    "rate": 12.0,
                    "origin": "10 20 0",
                    "distancemin": 5,
                    "distancemax": 50,
                    "instantaneous": 3
                ]
            ],
            "initializer": [
                ["name": "lifetimerandom", "min": 1.0, "max": 3.0],
                ["name": "sizerandom", "min": 8.0, "max": 16.0, "exponent": 2.0],
                ["name": "velocityrandom", "min": "-10 -20 0", "max": "10 20 0"],
                ["name": "colorrandom", "min": "0 128 255", "max": "255 255 255"],
                ["name": "alpharandom", "min": 0.2, "max": 0.9]
            ],
            "operator": [
                ["name": "movement", "gravity": "0 -100 0", "drag": 0.5],
                ["name": "alphafade", "fadeintime": 0.2, "fadeouttime": 0.3],
                ["name": "sizechange", "startvalue": 0.5, "endvalue": 1.5, "starttime": 0.1, "endtime": 0.9],
                ["name": "turbulence", "scale": 0.01, "speedmin": 20, "speedmax": 40]
            ],
            "renderer": [
                ["name": "sprite", "orientation": "upright"]
            ]
        ]
        let source = InMemorySceneSource([
            "materials/spark.json": materialJSON,
            "materials/particle/spark.tex": Data([1, 2, 3, 4])
        ])

        guard let desc = ParticleParser.build(from: particleJSON, source: source) else {
            return XCTFail("Expected ParticleParser.build to succeed")
        }

        XCTAssertEqual(desc.maxCount, 42)
        XCTAssertEqual(desc.rate, 12.0, accuracy: 1e-4)
        XCTAssertEqual(desc.startTime, 1.5, accuracy: 1e-4)
        XCTAssertFalse(desc.isBox)
        XCTAssertEqual(desc.emitterOrigin, SIMD3<Float>(10, 20, 0))
        XCTAssertEqual(desc.distanceMinVec.x, 5, accuracy: 1e-4)
        XCTAssertEqual(desc.distanceMaxVec.x, 50, accuracy: 1e-4)
        XCTAssertEqual(desc.emitterInstantaneous, 3)

        XCTAssertEqual(desc.lifetimeMin, 1.0, accuracy: 1e-4)
        XCTAssertEqual(desc.lifetimeMax, 3.0, accuracy: 1e-4)
        XCTAssertEqual(desc.sizeMin, 8.0, accuracy: 1e-4)
        XCTAssertEqual(desc.sizeMax, 16.0, accuracy: 1e-4)
        XCTAssertEqual(desc.sizeExponent, 2.0, accuracy: 1e-4)
        XCTAssertTrue(desc.hasVelRandom)
        XCTAssertEqual(desc.velMin, SIMD3<Float>(-10, -20, 0))
        XCTAssertEqual(desc.velMax, SIMD3<Float>(10, 20, 0))
        XCTAssertEqual(desc.alphaMin, 0.2, accuracy: 1e-4)
        XCTAssertEqual(desc.alphaMax, 0.9, accuracy: 1e-4)

        XCTAssertEqual(desc.gravity, SIMD3<Float>(0, -100, 0))
        XCTAssertEqual(desc.drag, 0.5, accuracy: 1e-4)
        XCTAssertTrue(desc.hasAlphaFade)
        XCTAssertEqual(desc.fadeInTime, 0.2, accuracy: 1e-4)
        XCTAssertEqual(desc.fadeOutTime, 0.3, accuracy: 1e-4)
        XCTAssertTrue(desc.hasSizeChange)
        XCTAssertEqual(desc.sizeChangeStart, 0.5, accuracy: 1e-4)
        XCTAssertEqual(desc.sizeChangeEnd, 1.5, accuracy: 1e-4)
        XCTAssertTrue(desc.hasTurbulence)

        XCTAssertTrue(desc.orientationUpright)
        XCTAssertEqual(desc.blend, .additive)
        XCTAssertEqual(desc.overbright, 2.5, accuracy: 1e-4)
        XCTAssertEqual(desc.textureName, "particle/spark")
        XCTAssertEqual(desc.texturePath, "materials/particle/spark.tex")
    }

    func testParticleParserReturnsNilWithoutEmitterAndSupportsRenderers() {
        let emptySource = InMemorySceneSource([:])
        XCTAssertNil(ParticleParser.build(from: ["maxcount": 10], source: emptySource))

        let ropeJSON: [String: Any] = [
            "maxcount": 16,
            "emitter": [["name": "boxrandom", "rate": 8]],
            "renderer": [["name": "ropetrail", "subdivision": 3, "segments": 5, "uvscale": 2.0]]
        ]
        guard let ropeDesc = ParticleParser.build(from: ropeJSON, source: emptySource) else {
            return XCTFail("Expected rope emitter to parse")
        }
        XCTAssertTrue(ropeDesc.isBox)
        XCTAssertTrue(ropeDesc.isRope)
        XCTAssertTrue(ropeDesc.isRopeTrail)
        XCTAssertEqual(ropeDesc.ropeSubdivision, 3)
        XCTAssertEqual(ropeDesc.ropeSegments, 5)
        XCTAssertEqual(ropeDesc.ropeUVScale, 2.0, accuracy: 1e-4)
    }

    // MARK: - ParticleSimulator Determinism & NaN Safety

    func testParticleSimulatorSteppingIsDeterministic() {
        var desc = ParticleEmitterDesc(
            maxCount: 32,
            rate: 30,
            emitterOrigin: SIMD3(100, 200, 0),
            directions: SIMD3(1, 1, 0),
            distanceMin: 5,
            distanceMax: 40,
            startTime: 0
        )
        desc.distanceMinVec = SIMD3(5, 5, 0)
        desc.distanceMaxVec = SIMD3(40, 40, 0)
        desc.hasVelRandom = true
        desc.velMin = SIMD3(-50, -50, 0)
        desc.velMax = SIMD3(50, 50, 0)
        desc.gravity = SIMD3(0, -90, 0)
        desc.drag = 0.25
        desc.hasAlphaFade = true
        desc.fadeInTime = 0.2
        desc.fadeOutTime = 0.3
        desc.hasSizeChange = true
        desc.sizeChangeStart = 0.5
        desc.sizeChangeEnd = 2.0

        let simA = ParticleSimulator(desc: desc, seed: 0x1234_5678)
        let simB = ParticleSimulator(desc: desc, seed: 0x1234_5678)

        for stepIdx in 0..<45 {
            let t = Float(stepIdx) * (1.0 / 30.0)
            simA.step(dt: 1.0 / 30.0, time: t)
            simB.step(dt: 1.0 / 30.0, time: t)
        }

        let instA = simA.instances()
        let instB = simB.instances()
        XCTAssertGreaterThan(instA.count, 0)
        XCTAssertEqual(instA.count, instB.count)
        for (a, b) in zip(instA, instB) {
            XCTAssertEqual(a.center, b.center)
            XCTAssertEqual(a.size, b.size)
            XCTAssertEqual(a.rotation, b.rotation)
            XCTAssertEqual(a.color, b.color)
            XCTAssertEqual(a.aspect, b.aspect)
        }
    }

    func testParticleSimulatorProducesNoNaNsWithZeroLifeAndInvertedMinMax() {
        let modes: [(isBox: Bool, flags: UInt32, isRope: Bool)] = [
            (false, 0, false), // 2D sphere
            (false, 4, false), // 3D perspective sphere
            (true,  0, false), // box
            (false, 0, true)   // rope
        ]

        for mode in modes {
            var desc = ParticleEmitterDesc(
                maxCount: 24,
                rate: 60,
                emitterOrigin: SIMD3(50, 50, 0),
                directions: SIMD3(1, 1, 0),
                distanceMin: 80,
                distanceMax: 10,
                startTime: 0
            )
            desc.isBox = mode.isBox
            desc.particleFlags = mode.flags
            desc.isRope = mode.isRope
            desc.emitterInstantaneous = 10
            // Pathological: zero lifetime + inverted/negative distance, size, and alpha ranges
            desc.lifetimeMin = 0
            desc.lifetimeMax = 0
            desc.distanceMinVec = SIMD3(100, 100, 50)
            desc.distanceMaxVec = SIMD3(-20, -10, -5)
            desc.sizeMin = 40
            desc.sizeMax = 10
            desc.alphaMin = 1.0
            desc.alphaMax = 0.2
            desc.hasAlphaFade = true
            desc.fadeInTime = 0.5
            desc.fadeOutTime = 0.5
            desc.hasSizeChange = true
            desc.sizeChangeStart = 1.0
            desc.sizeChangeEnd = 0.2
            desc.hasAlphaChange = true
            desc.hasColorChange = true

            let sim = ParticleSimulator(desc: desc, seed: 99)
            // Step with tiny dt so zero-life particles clamped to 0.0001 stay alive for inspection,
            // plus normal dt steps so they recycle cleanly.
            for stepIdx in 0..<20 {
                let dt: Float = (stepIdx == 0) ? 0.00001 : 0.016
                sim.step(dt: dt, time: Float(stepIdx) * 0.016)
                for inst in sim.instances() {
                    XCTAssertTrue(inst.center.x.isFinite && inst.center.y.isFinite, "Non-finite center: \(inst.center)")
                    XCTAssertTrue(inst.size.isFinite, "Non-finite size: \(inst.size)")
                    XCTAssertTrue(inst.rotation.isFinite, "Non-finite rotation: \(inst.rotation)")
                    XCTAssertTrue(inst.aspect.isFinite, "Non-finite aspect: \(inst.aspect)")
                    XCTAssertTrue(
                        inst.color.x.isFinite && inst.color.y.isFinite && inst.color.z.isFinite && inst.color.w.isFinite,
                        "Non-finite color: \(inst.color)"
                    )
                }
                if mode.isRope {
                    for v in sim.ropeVertices() {
                        XCTAssertTrue(v.pos.x.isFinite && v.pos.y.isFinite)
                        XCTAssertTrue(v.uv.x.isFinite && v.uv.y.isFinite)
                        XCTAssertTrue(v.color.x.isFinite && v.color.y.isFinite && v.color.z.isFinite && v.color.w.isFinite)
                    }
                }
            }
        }
    }

    func testParticleSimulatorWarmupIgnoresNonFiniteAndNegativeDurations() {
        let desc = ParticleEmitterDesc(
            maxCount: 10,
            rate: 10,
            emitterOrigin: .zero,
            directions: SIMD3(1, 1, 0),
            distanceMin: 0,
            distanceMax: 10,
            startTime: 0
        )
        let sim = ParticleSimulator(desc: desc, seed: 7)
        sim.warmup(seconds: .nan)
        sim.warmup(seconds: .infinity)
        sim.warmup(seconds: -.infinity)
        sim.warmup(seconds: -5)
        XCTAssertEqual(sim.liveCount, 0)
    }
}
