import XCTest
import Darwin
@testable import LiveWallpaper

final class WallpaperPropertiesSafetyTests: XCTestCase {

    // MARK: - WallpaperProperty.sliderRange & Number Formatting Safety

    func testSliderRangeNeverTrapsOnNonFiniteInvertedZeroWidthOrHugeBounds() {
        let cases: [(min: Double, max: Double, step: Double)] = [
            (.infinity, 1.0, 0.01),
            (-.infinity, 1.0, 0.01),
            (-.infinity, .infinity, .infinity),
            (.nan, .nan, .nan),
            (10.0, 2.0, 0.5),
            (5.0, 5.0, 0.0),
            (5.0, 5.0, -0.25),
            (Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude),
            (-Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude, 0.0)
        ]

        for c in cases {
            var prop = WallpaperProperty(id: "s", type: .slider, label: "S", order: 0)
            prop.sliderMin = c.min
            prop.sliderMax = c.max
            prop.sliderStep = c.step

            let range = prop.sliderRange
            XCTAssertTrue(range.lowerBound.isFinite, "lowerBound must be finite for \(c)")
            XCTAssertTrue(range.upperBound.isFinite, "upperBound must be finite for \(c)")
            XCTAssertLessThan(range.lowerBound, range.upperBound, "range must be non-empty for \(c)")
        }

        // Inverted finite bounds swap cleanly
        var inverted = WallpaperProperty(id: "inv", type: .slider, label: "Inv", order: 0)
        inverted.sliderMin = 10.0
        inverted.sliderMax = 2.0
        XCTAssertEqual(inverted.sliderRange, 2.0...10.0)
    }

    func testPropertyFormattingHandlesNonFiniteAndHugeDoublesWithoutTrapping() throws {
        let store = WallpaperPropertyStore.shared
        let testID = "safety-test-\(UUID().uuidString)"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lw-props-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            store.invalidateProperties(in: tempDir)
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults.standard.removeObject(forKey: "wp.\(testID).num")
        }

        let prop = WallpaperProperty(id: "num", type: .slider, label: "Num", order: 0)

        let dangerousValues: [Double] = [
            .infinity,
            -.infinity,
            .nan,
            Double.greatestFiniteMagnitude,
            -Double.greatestFiniteMagnitude,
            1e30,
            -1e30,
            Double(Int.max),
            Double(Int.min)
        ]

        for val in dangerousValues {
            store.setValue(.number(val), forID: testID, propertyKey: "num")
            // Exercises private formatNumber(_:) via valueAsString(_:) inside conditionMet
            _ = store.conditionMet("num.value == 1", forID: testID, allProps: [prop], folderURL: tempDir)
            _ = store.conditionMet("num.value", forID: testID, allProps: [prop], folderURL: tempDir)
        }

        // Integer-valued double matches integer RHS ("3"), fractional retains decimal ("3.5")
        store.setValue(.number(3.0), forID: testID, propertyKey: "num")
        XCTAssertTrue(store.conditionMet("num.value == 3", forID: testID, allProps: [prop], folderURL: tempDir))

        store.setValue(.number(3.5), forID: testID, propertyKey: "num")
        XCTAssertTrue(store.conditionMet("num.value == 3.5", forID: testID, allProps: [prop], folderURL: tempDir))
        XCTAssertFalse(store.conditionMet("num.value == 3", forID: testID, allProps: [prop], folderURL: tempDir))
    }

    // MARK: - WallpaperUninstallPolicy Safety

    func testIsSteamWorkshopIDRequiresStrictASCIIDigitsOnly() {
        XCTAssertTrue(WallpaperUninstallPolicy.isSteamWorkshopID("123456"))
        XCTAssertTrue(WallpaperUninstallPolicy.isSteamWorkshopID("3773793721"))

        // Empty / too short
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID(""))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("12345"))

        // Non-ASCII Unicode digits (Arabic-Indic, Persian, Fullwidth, Devanagari)
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("١٢٣٤٥٦"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("۱۲۳۴۵۶"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("１２３４５６"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("१२३४५६"))

        // Newlines, whitespace, NUL, and path traversal
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("123456\n"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("\n123456"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("123456\r\n"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID(" 123456"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("123456\0"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("../123456"))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID("123456/.."))
        XCTAssertFalse(WallpaperUninstallPolicy.isSteamWorkshopID(".."))
    }

    func testIsSafeLibraryChildRejectsEscapingSymlinks() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("lw-uninstall-safety-\(UUID().uuidString)", isDirectory: true)
        let libraryRoot = base.appendingPathComponent("library", isDirectory: true)
        let validChild = libraryRoot.appendingPathComponent("123456", isDirectory: true)
        let nestedChild = validChild.appendingPathComponent("nested", isDirectory: true)
        let outsideDir = base.appendingPathComponent("outside", isDirectory: true)

        try fm.createDirectory(at: nestedChild, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let escapingSymlink = libraryRoot.appendingPathComponent("999999", isDirectory: true)
        try fm.createSymbolicLink(at: escapingSymlink, withDestinationURL: outsideDir)

        let rootSymlink = libraryRoot.appendingPathComponent("888888", isDirectory: true)
        try fm.createSymbolicLink(at: rootSymlink, withDestinationURL: libraryRoot)

        let nestedSymlink = libraryRoot.appendingPathComponent("777777", isDirectory: true)
        try fm.createSymbolicLink(at: nestedSymlink, withDestinationURL: nestedChild)

        XCTAssertTrue(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: validChild, libraryRoot: libraryRoot))
        XCTAssertFalse(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: libraryRoot, libraryRoot: libraryRoot))
        XCTAssertFalse(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: nestedChild, libraryRoot: libraryRoot))
        XCTAssertFalse(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: outsideDir, libraryRoot: libraryRoot))

        // Symlinks escaping library root, pointing to root itself, or pointing deeper than direct child must be rejected
        XCTAssertFalse(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: escapingSymlink, libraryRoot: libraryRoot))
        XCTAssertFalse(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: rootSymlink, libraryRoot: libraryRoot))
        XCTAssertFalse(WallpaperUninstallPolicy.isSafeLibraryChild(folderURL: nestedSymlink, libraryRoot: libraryRoot))
    }

    // MARK: - FolderWatcher Lifecycle & FD Safety

    func testFolderWatcherRapidRestartStopAndDeallocDoesNotCloseForeignFDs() throws {
        let fm = FileManager.default
        let watchDir = fm.temporaryDirectory.appendingPathComponent("lw-watcher-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: watchDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: watchDir) }

        // Open a canary pipe whose FDs must remain untouched across FolderWatcher start/restart/stop/dealloc cycles.
        var pipeFDs: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&pipeFDs), 0)
        defer {
            if pipeFDs[0] >= 0 { close(pipeFDs[0]) }
            if pipeFDs[1] >= 0 { close(pipeFDs[1]) }
        }

        do {
            var watcher: FolderWatcher? = FolderWatcher(url: watchDir, onChange: {})
            for _ in 0..<12 {
                watcher?.start()
            }
            watcher?.stop()
            watcher?.stop() // idempotent
            watcher?.start()
            watcher = nil   // dealloc while watching
        }

        // Also ensure starting on a non-existent directory fails cleanly without trapping
        let missingWatcher = FolderWatcher(
            url: watchDir.appendingPathComponent("does-not-exist-\(UUID().uuidString)"),
            onChange: {}
        )
        missingWatcher.start()
        missingWatcher.stop()

        // Drain main RunLoop briefly so async DispatchSource cancel handlers execute close(rawFD)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertNotEqual(fcntl(pipeFDs[0], F_GETFD), -1, "Canary read FD should still be open")
        XCTAssertNotEqual(fcntl(pipeFDs[1], F_GETFD), -1, "Canary write FD should still be open")
    }

    // MARK: - BuiltinAssets Path Traversal Rejection

    func testBuiltinAssetsRejectsPathTraversalLeadingSlashAndNulBytes() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("lw-builtin-assets-\(UUID().uuidString)", isDirectory: true)
        let assetsRoot = sandbox.appendingPathComponent("assets", isDirectory: true)
        let shadersDir = assetsRoot.appendingPathComponent("shaders", isDirectory: true)
        let materialsDir = assetsRoot.appendingPathComponent("materials", isDirectory: true)
        let fontsDir = assetsRoot.appendingPathComponent("fonts", isDirectory: true)

        try fm.createDirectory(at: shadersDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: materialsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: fontsDir, withIntermediateDirectories: true)

        let secretTex = sandbox.appendingPathComponent("secret.tex")
        let secretSidecar = sandbox.appendingPathComponent("secret.tex-json")
        let secretShader = sandbox.appendingPathComponent("secret.frag")
        let secretFont = sandbox.appendingPathComponent("secret.ttf")
        try Data("SECRET_TEX".utf8).write(to: secretTex)
        try Data("SECRET_JSON".utf8).write(to: secretSidecar)
        try Data("SECRET_SHADER".utf8).write(to: secretShader)
        try Data("SECRET_FONT".utf8).write(to: secretFont)

        try Data("OK_TEX".utf8).write(to: materialsDir.appendingPathComponent("ok.tex"))
        try Data("OK_JSON".utf8).write(to: materialsDir.appendingPathComponent("ok.tex-json"))
        try Data("void main() {}".utf8).write(to: shadersDir.appendingPathComponent("ok.frag"))
        try Data("OK_FONT".utf8).write(to: fontsDir.appendingPathComponent("ok.ttf"))

        let savedPath = PreferencesStore.shared.weAssetsPath
        defer {
            PreferencesStore.shared.weAssetsPath = savedPath
            BuiltinAssets.shared.resolveRoot()
            try? fm.removeItem(at: sandbox)
        }

        PreferencesStore.shared.weAssetsPath = assetsRoot.path
        BuiltinAssets.shared.resolveRoot()

        let assets = BuiltinAssets.shared
        // If test bundle does not override with bundled assets, verify positive reads work against our temp root
        if assets.root?.standardizedFileURL == assetsRoot.standardizedFileURL {
            XCTAssertEqual(assets.textureData(forReference: "ok"), Data("OK_TEX".utf8))
            XCTAssertEqual(assets.textureSidecar(forReference: "ok"), Data("OK_JSON".utf8))
            XCTAssertEqual(assets.shaderSource("ok.frag"), "void main() {}")
            XCTAssertEqual(assets.fontData(forReference: "fonts/ok.ttf"), Data("OK_FONT".utf8))
        }

        let maliciousPaths = [
            "../secret",
            "../../secret",
            "../secret.frag",
            "../../secret.frag",
            "../secret.ttf",
            "materials/../../secret",
            "..\\secret",
            "..\\..\\secret.frag",
            "/etc/hosts",
            secretShader.path,
            secretTex.path,
            secretFont.path,
            "ok\0.frag",
            "ok\0",
            "\0",
            "",
            "..",
            "."
        ]

        for bad in maliciousPaths {
            XCTAssertNil(assets.textureData(forReference: bad), "textureData must reject: \(bad.debugDescription)")
            XCTAssertNil(assets.textureSidecar(forReference: bad), "textureSidecar must reject: \(bad.debugDescription)")
            XCTAssertNil(assets.shaderSource(bad), "shaderSource must reject: \(bad.debugDescription)")
            XCTAssertNil(assets.fontData(forReference: bad), "fontData must reject: \(bad.debugDescription)")
        }
    }
}
