import XCTest
import AppKit
@testable import LiveWallpaper

final class PowerManagerTests: XCTestCase {
    private var savedOcclusionPauseEnabled = true

    override func setUp() {
        super.setUp()
        savedOcclusionPauseEnabled = PreferencesStore.shared.occlusionPauseEnabled
    }

    override func tearDown() {
        PreferencesStore.shared.occlusionPauseEnabled = savedOcclusionPauseEnabled
        super.tearDown()
    }

    // MARK: - ScreenFrameKey

    func testScreenFrameKeyEqualityHashingAndRoundTrip() {
        let primary = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let leftSecondary = CGRect(x: -1920, y: 120, width: 1920, height: 1080)
        let sameAsPrimary = CGRect(x: 0, y: 0, width: 2560, height: 1440)

        let k1 = PowerManager.ScreenFrameKey(primary)
        let k2 = PowerManager.ScreenFrameKey(sameAsPrimary)
        let k3 = PowerManager.ScreenFrameKey(leftSecondary)

        XCTAssertEqual(k1, k2)
        XCTAssertEqual(k1.hashValue, k2.hashValue)
        XCTAssertNotEqual(k1, k3)
        XCTAssertEqual(k1.rect, primary)
        XCTAssertEqual(k3.rect, leftSecondary)

        var dict: [PowerManager.ScreenFrameKey: Double] = [:]
        dict[k1] = 0.25
        dict[k3] = 0.75
        XCTAssertEqual(dict.count, 2)
        XCTAssertEqual(dict[k2], 0.25)
        XCTAssertEqual(dict[PowerManager.ScreenFrameKey(leftSecondary)], 0.75)
    }

    func testScreenFrameKeyDistinguishesEveryComponent() {
        let base = PowerManager.ScreenFrameKey(CGRect(x: 10, y: 20, width: 100, height: 200))
        XCTAssertNotEqual(base, PowerManager.ScreenFrameKey(CGRect(x: 11, y: 20, width: 100, height: 200)))
        XCTAssertNotEqual(base, PowerManager.ScreenFrameKey(CGRect(x: 10, y: 21, width: 100, height: 200)))
        XCTAssertNotEqual(base, PowerManager.ScreenFrameKey(CGRect(x: 10, y: 20, width: 101, height: 200)))
        XCTAssertNotEqual(base, PowerManager.ScreenFrameKey(CGRect(x: 10, y: 20, width: 100, height: 201)))
    }

    // MARK: - PowerManager Sleep/Wake vs Occlusion State Separation

    func testSystemSleepPausesAndIsNotClearedBySpaceChangeOrDisablingOcclusion() {
        let desktop = DesktopController()
        let pm = PowerManager(desktop: desktop)
        pm.isEnabled = false // avoid WindowServer occlusion polling during wake evaluate()
        pm.start()
        defer { pm.stop() }

        let nc = NSWorkspace.shared.notificationCenter
        XCTAssertFalse(desktop.isPaused)

        // System sleep pauses desktop
        nc.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(desktop.isPaused)
        XCTAssertFalse(desktop.isPausedByUser)

        // Active space change while asleep must NOT wake/resume desktop
        nc.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertTrue(desktop.isPaused)

        // Toggling occlusion pause off while asleep must NOT resume desktop
        pm.isEnabled = false
        XCTAssertTrue(desktop.isPaused)

        // System wake resumes desktop
        nc.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(desktop.isPaused)
    }

    func testDisplaySleepPausesEvenWhenOcclusionPauseDisabledAndResumesOnDisplayWake() {
        let desktop = DesktopController()
        let pm = PowerManager(desktop: desktop)
        pm.isEnabled = false
        pm.start()
        defer { pm.stop() }

        let nc = NSWorkspace.shared.notificationCenter
        nc.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertTrue(desktop.isPaused)

        nc.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertFalse(desktop.isPaused)
    }

    func testWakeRespectsManualUserPause() {
        let desktop = DesktopController()
        let pm = PowerManager(desktop: desktop)
        pm.isEnabled = false
        pm.start()
        defer { pm.stop() }

        desktop.pause()
        XCTAssertTrue(desktop.isPaused)
        XCTAssertTrue(desktop.isPausedByUser)

        let nc = NSWorkspace.shared.notificationCenter
        nc.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(desktop.isPaused)

        // Waking up must keep desktop paused because the user manually paused it
        nc.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(desktop.isPaused)
        XCTAssertTrue(desktop.isPausedByUser)
    }

    func testSpuriousWakeWithoutPriorSleepDoesNotUnpauseDesktop() {
        let desktop = DesktopController()
        let pm = PowerManager(desktop: desktop)
        pm.isEnabled = false
        pm.start()
        defer { pm.stop() }

        desktop.pauseForPower()
        XCTAssertTrue(desktop.isPaused)

        // PowerManager was never put into pausedBySystemSleep, so didWake is ignored
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(desktop.isPaused)
    }

    func testStopUnregistersNotificationObservers() {
        let desktop = DesktopController()
        let pm = PowerManager(desktop: desktop)
        pm.isEnabled = false
        pm.start()
        pm.stop()

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(desktop.isPaused)
    }

    // MARK: - DesktopController Power/User/Occlusion Invariants

    func testDesktopControllerUserAndPowerPauseIndependence() {
        let desktop = DesktopController()

        desktop.pause()
        XCTAssertTrue(desktop.isPaused)
        XCTAssertTrue(desktop.isPausedByUser)

        desktop.pauseForPower()
        desktop.resumeFromPower()
        // Still paused because user pause is active
        XCTAssertTrue(desktop.isPaused)
        XCTAssertTrue(desktop.isPausedByUser)

        desktop.resume()
        XCTAssertFalse(desktop.isPaused)
        XCTAssertFalse(desktop.isPausedByUser)

        // Applying empty occlusion while power-paused keeps isPaused == true
        desktop.pauseForPower()
        desktop.applyOcclusion(coveredScreenFrames: [])
        XCTAssertTrue(desktop.isPaused)

        desktop.resumeFromPower()
        XCTAssertFalse(desktop.isPaused)
    }

    func testScreenCoverageFractionsAreNormalized() {
        let sampleFrame = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let fractions = PowerManager.screenCoverageFractions(for: [sampleFrame])
        for (_, frac) in fractions {
            XCTAssertTrue(frac.isFinite)
            XCTAssertGreaterThanOrEqual(frac, 0.0)
            XCTAssertLessThanOrEqual(frac, 1.0)
        }
    }
}
