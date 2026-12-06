import XCTest
@testable import LiveWallpaper

// NOTE: In Sources/LiveWallpaper/Scene/AudioCapture.swift, `AudioCapture.init()`,
// `AudioCapture.process(_:)`, and `AudioCapture.movetowards(_:_:_:)` are currently `private`,
// so direct PCM buffer injection (silence / pure sine / high-frequency sine through FFT)
// cannot be invoked from the test target without changing their visibility to `internal`.
// These tests cover all currently accessible `AudioCapture` APIs and spectrum invariants
// deterministically without touching system audio hardware or TCC permissions.
final class AudioCaptureTests: XCTestCase {

    func testBandCountConstantsMatchWallpaperEngineSpec() {
        XCTAssertEqual(AudioCapture.bandCount, 64)
        XCTAssertEqual(AudioCapture.spectrumBands, 16)
    }

    func testIdleSpectrumHasExpectedSizesAndNormalizedZeroValues() {
        let capture = AudioCapture.shared
        let bands64 = capture.bands
        let bands32 = capture.spectrum32
        let bands16 = capture.spectrum16
        let level = capture.level

        XCTAssertEqual(bands64.count, 64)
        XCTAssertEqual(bands32.count, 32)
        XCTAssertEqual(bands16.count, 16)

        for v in bands64 + bands32 + bands16 + [level] {
            XCTAssertTrue(v.isFinite, "Spectrum value must be finite, got \(v)")
            XCTAssertGreaterThanOrEqual(v, 0, "Spectrum value must be non-negative, got \(v)")
            XCTAssertLessThanOrEqual(v, 1, "Spectrum value must not exceed 1, got \(v)")
        }

        if WPEnv.vars["WP_TEST_BANDS"] == nil {
            XCTAssertTrue(bands64.allSatisfy { $0 == 0 })
            XCTAssertTrue(bands32.allSatisfy { $0 == 0 })
            XCTAssertTrue(bands16.allSatisfy { $0 == 0 })
            XCTAssertEqual(level, 0)
        }
    }

    func testReleaseOnIdleDoesNotUnderflowOrCorruptSpectrum() {
        let capture = AudioCapture.shared
        capture.release()
        capture.release()

        XCTAssertEqual(capture.bands.count, 64)
        XCTAssertEqual(capture.spectrum32.count, 32)
        XCTAssertEqual(capture.spectrum16.count, 16)
        if WPEnv.vars["WP_TEST_BANDS"] == nil {
            XCTAssertTrue(capture.bands.allSatisfy { $0 == 0 })
            XCTAssertTrue(capture.spectrum32.allSatisfy { $0 == 0 })
            XCTAssertTrue(capture.spectrum16.allSatisfy { $0 == 0 })
            XCTAssertEqual(capture.level, 0)
        }
    }

    func testConcurrentSpectrumReadsAreThreadSafe() {
        let capture = AudioCapture.shared
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.audiocapture.concurrent", attributes: .concurrent)

        for _ in 0..<8 {
            group.enter()
            queue.async {
                for _ in 0..<200 {
                    let b64 = capture.bands
                    let b32 = capture.spectrum32
                    let b16 = capture.spectrum16
                    let lvl = capture.level
                    XCTAssertEqual(b64.count, 64)
                    XCTAssertEqual(b32.count, 32)
                    XCTAssertEqual(b16.count, 16)
                    XCTAssertTrue(lvl.isFinite && lvl >= 0 && lvl <= 1)
                }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
    }

    func testEffectChainAudioSpectrumPickMatchesBandCounts() {
        let s16 = [Float](repeating: 0.25, count: 16)
        let s32 = [Float](repeating: 0.5, count: 32)
        let s64 = [Float](repeating: 0.75, count: 64)
        let spec = WEEffectChain.AudioSpectrum(s16: s16, s32: s32, s64: s64)

        XCTAssertEqual(spec.pick(16), s16)
        XCTAssertEqual(spec.pick(32), s32)
        XCTAssertEqual(spec.pick(64), s64)
        XCTAssertEqual(spec.pick(8), [])
    }
}
