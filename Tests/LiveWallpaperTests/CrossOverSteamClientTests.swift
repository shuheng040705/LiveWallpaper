import XCTest
@testable import LiveWallpaper

final class CrossOverSteamClientTests: XCTestCase {
    func testHistoricalManifestDoesNotClaimNewDownload() {
        let old = CrossOverSteamClient.ManifestItemState(isKnown: true, latestManifest: "10")
        let unchanged = CrossOverSteamClient.Observation(manifestState: old)
        XCTAssertFalse(unchanged.hasTakenOver(since: old))
        XCTAssertTrue(CrossOverSteamClient.Observation(
            manifestState: old, targetMentionedAfterBaseline: true
        ).hasTakenOver(since: old))
        XCTAssertTrue(CrossOverSteamClient.Observation(
            manifestState: .init(isKnown: true, latestManifest: "11")
        ).hasTakenOver(since: old))
    }

    private var temporaryURLs: [URL] = []

    override func tearDown() {
        for url in temporaryURLs { try? FileManager.default.removeItem(at: url) }
        temporaryURLs.removeAll()
        super.tearDown()
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveWallpaper-CrossOverTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryURLs.append(url)
        return url
    }

    func testManifestRequiresInstalledManifestToMatchLatestManifest() {
        let text = #"""
        "AppWorkshop"
        {
            "WorkshopItemsInstalled"
            {
                "3713659808"
                {
                    "size" "6264363"
                    "manifest" "6566464675599861317"
                }
            }
            "WorkshopItemDetails"
            {
                "3713659808"
                {
                    "manifest" "6566464675599861317"
                    "latest_manifest" "6566464675599861317"
                }
                "9999999999"
                {
                    "manifest" "1"
                    "latest_manifest" "2"
                }
            }
        }
        """#

        let current = CrossOverSteamClient.parseManifestItemState(text, id: "3713659808")
        XCTAssertTrue(current.isKnown)
        XCTAssertTrue(current.recordIsCurrent)
        XCTAssertEqual(current.installedSize, 6_264_363)

        let pending = CrossOverSteamClient.parseManifestItemState(text, id: "9999999999")
        XCTAssertTrue(pending.isKnown)
        XCTAssertFalse(pending.isInstalledRecord)
        XCTAssertFalse(pending.recordIsCurrent)
        XCTAssertFalse(CrossOverSteamClient.parseManifestItemState(text, id: "1234567890").isKnown)
    }

    func testTruncatedKeyValuesBlockIsRejected() {
        XCTAssertNil(CrossOverSteamClient.namedBlock("WorkshopItemsInstalled", in:
            #""WorkshopItemsInstalled" { "123" { "manifest" "1" }"#))
    }

    func testContextDerivesMatchingBottleHelperAndRecentSteamID() throws {
        let home = try temporaryDirectory()
        let steam = home.appendingPathComponent(
            "Library/Application Support/CrossOver/Bottles/TestBottle/drive_c/Program Files (x86)/Steam",
            isDirectory: true
        )
        let library = steam.appendingPathComponent("steamapps/workshop/content/431960", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try Data().write(to: steam.appendingPathComponent("steam.exe"))
        let config = steam.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try #""users" { "76561199240849252" { "MostRecent" "1" } }"#
            .data(using: .utf8)!.write(to: config.appendingPathComponent("loginusers.vdf"))

        let helperContents = home.appendingPathComponent(
            "Applications/CrossOver/TestBottle/Steam.app/Contents",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: helperContents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.codeweavers.test.steam",
            "CXHelperAppBottleName": "TestBottle"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: helperContents.appendingPathComponent("Info.plist"))

        let context = CrossOverSteamClient.context(for: library, homeDirectory: home)
        XCTAssertEqual(context?.bottleName, "TestBottle")
        XCTAssertEqual(context?.steamRoot.standardizedFileURL, steam.standardizedFileURL)
        XCTAssertEqual(context?.helperBundleIdentifier, "com.codeweavers.test.steam")
        XCTAssertEqual(context?.steamID64, "76561199240849252")
    }

    func testLocalProbeAndContentSizeRejectHalfInstalledWallpaper() throws {
        let folder = try temporaryDirectory()
        XCTAssertEqual(LocalWallpaperProbe.state(at: folder), .incomplete)

        try #"{"type":"Video","file":"main.mp4"}"#
            .data(using: .utf8)!.write(to: folder.appendingPathComponent("project.json"))
        XCTAssertEqual(LocalWallpaperProbe.state(at: folder), .incomplete)

        try Data(repeating: 7, count: 32).write(to: folder.appendingPathComponent("main.mp4"))
        try Data(repeating: 0, count: 9).write(to: folder.appendingPathComponent(".DS_Store"))
        XCTAssertEqual(LocalWallpaperProbe.state(at: folder), .ready)
        let expected = Int64(32 + Data(#"{"type":"Video","file":"main.mp4"}"#.utf8).count)
        XCTAssertEqual(CrossOverSteamClient.directoryContentSize(folder), expected)
    }

    func testCompletionRequiresMatchingContentSize() {
        let state = CrossOverSteamClient.ManifestItemState(
            isKnown: true,
            isInstalledRecord: true,
            installedManifest: "10",
            latestManifest: "10",
            installedSize: 100
        )
        XCTAssertFalse(CrossOverSteamClient.Observation(
            manifestState: state, projectExists: true, contentSize: 99
        ).isComplete)
        XCTAssertTrue(CrossOverSteamClient.Observation(
            manifestState: state, projectExists: true, contentSize: 100
        ).isComplete)
    }

    func testDefaultAndExplicitDownloadPreferences() throws {
        let suite = "download-policy-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(WorkshopDownloadBackend.preferred(in: defaults), .windowsSteam)
        defaults.set("SteamCMD", forKey: WorkshopDownloadBackend.preferenceKey)
        XCTAssertEqual(WorkshopDownloadBackend.preferred(in: defaults), .steamCMD)
        defaults.set("invalid", forKey: WorkshopDownloadBackend.preferenceKey)
        XCTAssertEqual(WorkshopDownloadBackend.preferred(in: defaults), .windowsSteam)
    }

    @MainActor
    func testOfflineSteamDoesNotStartSteamCMD() throws {
        let root = try temporaryDirectory()
        let cache = root.appendingPathComponent("cache")
        let downloader = WorkshopDownloader(findClient: { _,_ in nil }, stagingDirectory: cache,
            executable: URL(fileURLWithPath: "/usr/bin/false"), libraryDirectory: root)
        defer { downloader.shutdown() }
        let finished = expectation(description: "Windows Steam unavailable")
        let observer = downloader.$jobs.sink { jobs in
            if let job = jobs.first, case .failed(let message) = job.state {
                XCTAssertEqual(job.backend, .windowsSteam)
                XCTAssertTrue(message.contains("Windows Steam"))
                finished.fulfill()
            }
        }
        downloader.prewarm()
        downloader.enqueue(id: "1234567890", title: "offline")
        wait(for: [finished], timeout: 3)
        observer.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertFalse(downloader.preparingConnection)
    }

    @MainActor
    func testFailedSubscriptionDoesNotLaunchEitherBackend() throws {
        let root = try temporaryDirectory()
        let downloader = WorkshopDownloader(findClient: { _, _ in XCTFail("Unexpected client lookup"); return nil },
            stagingDirectory: root.appendingPathComponent("cache"), libraryDirectory: root)
        defer { downloader.shutdown() }
        let finished = expectation(description: "subscription cancelled")
        let observer = downloader.$jobs.sink { jobs in
            if let job = jobs.first, job.state == .failed("cancelled") {
                XCTAssertTrue(job.needsSubscription)
                finished.fulfill()
            }
        }
        downloader.enqueue(id: "1234567890", title: "subscription", waitForSubscription: true)
        downloader.beginReservedDownload(id: "1234567890", expectedSteamID64: nil, error: "cancelled")
        wait(for: [finished], timeout: 3)
        observer.cancel()
    }

    @MainActor
    func testSeparateLibraryImportsOnlyCommittedSteamContent() throws {
        let home = try temporaryDirectory()
        let steam = home.appendingPathComponent("Library/Application Support/CrossOver/Bottles/Test/drive_c/Steam")
        let workshop = steam.appendingPathComponent("steamapps/workshop")
        let library = home.appendingPathComponent("wallpaper")
        let id = "1234567890"
        let item = workshop.appendingPathComponent("content/431960/" + id)
        let fm = FileManager.default
        try fm.createDirectory(at: item, withIntermediateDirectories: true)
        try Data().write(to: steam.appendingPathComponent("steam.exe"))
        let project = Data(#"{"type":"Video","file":"test.mp4"}"#.utf8)
        try project.write(to: item.appendingPathComponent("project.json"))
        let manifest = """
        "WorkshopItemsInstalled" { "\(id)" { "size" "\(project.count + 3)" "manifest" "10" } }
        "WorkshopItemDetails" { "\(id)" { "latest_manifest" "10" } }
        """
        try Data(manifest.utf8).write(to: workshop.appendingPathComponent("appworkshop_431960.acf"))
        let active = try XCTUnwrap(CrossOverSteamClient.activeContext(for: library, roots: [steam], findPID: { _ in getpid() }))
        XCTAssertNil(CrossOverSteamClient.activeContext(for: library, expectedSteamID64: "different",
                                                       roots: [steam], findPID: { _ in getpid() }))
        XCTAssertFalse(CrossOverSteamClient.observe(active.context, id: id, logBaseline: 0).isComplete)
        let downloader = WorkshopDownloader(findClient: { _,_ in active }, libraryDirectory: library)
        defer { downloader.shutdown() }
        let finished = expectation(description: "file committed and imported")
        let observer = downloader.$jobs.sink { jobs in
            if let job = jobs.first, !WorkshopDownloader.isActive(job.state) {
                XCTAssertEqual(job.state, .done)
                finished.fulfill()
            }
        }
        downloader.enqueue(id: id, title: "fixture")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            XCTAssertFalse(fm.fileExists(atPath: library.appendingPathComponent(id).path))
            try? Data([1,2,3]).write(to: item.appendingPathComponent("test.mp4"))
        }
        wait(for: [finished], timeout: 6)
        observer.cancel()
        XCTAssertTrue(LocalWallpaperProbe.isReady(at: item))
        XCTAssertTrue(LocalWallpaperProbe.isReady(at: library.appendingPathComponent(id)))
    }

    @MainActor
    func testLiveWindowsSteamImportIntoTemporaryDirectory() throws {
        guard let id = ProcessInfo.processInfo.environment["LW_STEAM_IMPORT_ID"],
              WallpaperUninstallPolicy.isSteamWorkshopID(id) else {
            throw XCTSkip("需要指定已安装的工坊条目")
        }
        let destination = try temporaryDirectory()
        let client = try XCTUnwrap(CrossOverSteamClient.activeContext(for: destination))
        let original = client.context.itemURL(id)
        let existing = CrossOverSteamClient.observe(client.context, id: id, logBaseline: 0)
        XCTAssertTrue(existing.isComplete)
        guard existing.isComplete else { return }
        let downloader = WorkshopDownloader(libraryDirectory: destination)
        defer { downloader.shutdown() }
        let finished = expectation(description: "real Windows Steam workshop import")
        let observer = downloader.$jobs.sink { jobs in
            if let job = jobs.first, !WorkshopDownloader.isActive(job.state) {
                XCTAssertEqual(job.state, .done)
                XCTAssertEqual(job.backend, .windowsSteam)
                finished.fulfill()
            }
        }
        downloader.enqueue(id: id, title: "installed item", expectedSteamID64: client.context.steamID64)
        wait(for: [finished], timeout: 10)
        observer.cancel()
        let imported = destination.appendingPathComponent(id)
        XCTAssertTrue(LocalWallpaperProbe.isReady(at: imported))
        XCTAssertEqual(CrossOverSteamClient.directoryContentSize(imported), existing.contentSize)
        XCTAssertEqual(CrossOverSteamClient.directoryContentSize(original), existing.contentSize)
        XCTAssertEqual(try Data(contentsOf: imported.appendingPathComponent("project.json")),
                       try Data(contentsOf: original.appendingPathComponent("project.json")))
    }
}
