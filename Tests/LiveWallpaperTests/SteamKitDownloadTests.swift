import XCTest
import Combine
@testable import LiveWallpaper

final class SteamKitDownloadTests: XCTestCase {
    func testArgumentsAndSelection() throws {
        let url = URL(fileURLWithPath: "/tmp/folder with space")
        let args = try SteamKitDownload.arguments(id: "1234567890", destination: url, account: nil)
        XCTAssertTrue(args.contains("-qr"))
        XCTAssertFalse(args.contains("-username"))
        XCTAssertTrue(args.contains("-validate"))
        XCTAssertTrue(args.contains(url.path))
        XCTAssertTrue(args.contains("431960"))
        XCTAssertTrue(args.contains("-pubfile"))
        XCTAssertFalse(args.contains("-password"))
        XCTAssertThrowsError(try SteamKitDownload.arguments(id: "../123456", destination: url, account: nil))
        let login = try SteamKitDownload.arguments(id: nil, destination: url, account: nil)
        XCTAssertTrue(login.contains("-manifest-only"))
        XCTAssertFalse(login.contains("-pubfile"))
        let known = try SteamKitDownload.arguments(id: "1234567890", destination: url, account: "test_user")
        XCTAssertTrue(known.contains("-username"))
        XCTAssertFalse(known.contains("-qr"))
        let prefs = try XCTUnwrap(UserDefaults(suiteName: "kit-test-" + UUID().uuidString))
        prefs.set(WorkshopDownloadBackend.steamKit.rawValue, forKey: WorkshopDownloadBackend.preferenceKey)
        XCTAssertEqual(WorkshopDownloadBackend.preferred(in: prefs), .steamKit)
        prefs.removeObject(forKey: WorkshopDownloadBackend.preferenceKey)
    }

    func testFragmentsProgressAndExpiryWithoutNewline() {
        var parser = SteamKitDownload.Parser()
        var events: [SteamKitDownload.Event] = []
        let lines = "Using Steam3 suggested CellID: 4\r\n 42.50% sample.mp4\nEnter account password for "
        for byte in lines.utf8 { parser.consume(Data([byte])) { events.append($0) } }
        XCTAssertEqual(events, [.connected, .progress(0.425), .expired])
        XCTAssertTrue(parser.expired)
        XCTAssertFalse(parser.completed)
    }

    func testQRWithSplitUTF8AndQuietZone() {
        var parser = SteamKitDownload.Parser()
        var codes: [[[Bool]]] = []
        let code = (0..<29).map { row in String(repeating: row == 4 ? "██" : "  ", count: 29) }.joined(separator: "\n")
        let input = "Use the Steam Mobile App to sign in with this QR code:\n" + code + "\n"
        for byte in input.utf8 {
            parser.consume(Data([byte])) { if case .qr(let pixels) = $0 { codes.append(pixels) } }
        }
        XCTAssertEqual(codes.count, 1)
        XCTAssertEqual(codes.first?.first?.first, false)
        XCTAssertEqual(codes.first?[4].first, true)
    }

    @MainActor
    func testJobInstallsAndRejectsIncompleteAndMissingManifest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let exe = root.appendingPathComponent("fake-depot")
        let script = #"""
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
          case "$1" in
            -dir) shift; dir="$1" ;;
            -pubfile) shift; id="$1" ;;
            -app) shift; [ "$1" = "431960" ] || exit 1 ;;
          esac
          shift
        done
        echo "Using Steam3 suggested CellID: 1"
        echo LW_READY
        root="$dir"
        while read -r id; do
        dir="$root/$id"
        echo LW_ITEM
        mkdir -p "$dir/.DepotDownloader"
        echo '{"file":"scene.json","type":"scene"}' > "$dir/project.json"
        if [ "$id" != "1234567891" ]; then echo mock > "$dir/scene.pkg"; fi
        echo " 75.00% scene.pkg"
        if [ "$id" = "1234567892" ]; then echo "Unable to locate manifest ID"; exit 0; fi
        if [ "$id" = "1234567893" ]; then exec sleep 45; fi
        echo "Total downloaded: 5 bytes"
        echo LW_DONE
        done
        """#
        try script.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let library = root.appendingPathComponent("library")
        let downloader = WorkshopDownloader(backend: .steamKit, findClient: { _, _ in
            XCTFail("Windows Steam was queried"); return nil
        }, stagingDirectory: root.appendingPathComponent("stage"), executable: exe, libraryDirectory: library, account: "demo")
        defer { downloader.shutdown() }
        for id in 1234567890...1234567893 {
            downloader.enqueue(id: String(id), title: "fixture")
        }
        for _ in 0..<200 {
            if let job = downloader.jobs.first(where: { $0.id == "1234567893" }), job.kitFraction != nil {
                downloader.requestCancel(id: job.id); break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        for _ in 0..<200 {
            if downloader.jobs.count == 4 && !downloader.jobs.contains(where: { WorkshopDownloader.isActive($0.state) }) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(downloader.jobs.count, 4)
        guard downloader.jobs.count == 4 else { return }
        XCTAssertEqual(downloader.jobs[0].state, .done)
        XCTAssertTrue(LocalWallpaperProbe.isReady(at: library.appendingPathComponent("1234567890")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent("1234567890/.DepotDownloader").path))
        for i in 1...2 {
            if case .failed = downloader.jobs[i].state {} else { XCTFail("Unexpected success") }
        }
        XCTAssertEqual(downloader.jobs[3].state, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path), ["1234567890"])
    }

    func testWorkerReuseAndIdleShutdown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let exe = root.appendingPathComponent("worker")
        try """
        #!/bin/sh
        echo LW_READY
        while read -r id; do
          echo LW_ITEM
          echo 'Total downloaded: 12 bytes'
          echo LW_DONE
        done
        """.write(to: exe, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let pool = SteamKitDownload.WorkerPool(lifetime: 0.4)
        defer { pool.reset() }
        var processes = [Process]()
        pool.prewarm(executable: exe, account: "test", root: root, profile: root)
        Thread.sleep(forTimeInterval: 0.1)
        for (i, name) in ["test", "test", "different"].enumerated() {
            let id = String(1234567890 + i)
            try pool.download(executable: exe, account: name, id: id, directory: root.appendingPathComponent(id),
                              profile: root, track: { if let p = $0 { processes.append(p) } },
                              cancelled: { false }, emit: { _ in })
        }
        XCTAssertEqual(processes.count, 3)
        XCTAssertTrue(processes[0] === processes[1])
        XCTAssertFalse(processes[1] === processes[2])
        for _ in 0..<40 where processes.contains(where: { $0.isRunning }) { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(processes.allSatisfy { !$0.isRunning })
    }

    func testStartupDeadlineAndPhaseEvents() throws {
        var parser = SteamKitDownload.Parser()
        var events: [SteamKitDownload.Event] = []
        let output = "Connecting to Steam3...Connection to Steam failed. Trying again (#1)...\nConnecting to Steam3... Done!\nLW_READY\nLW_ITEM\n"
        parser.consume(Data(output.utf8)) { events.append($0) }
        XCTAssertTrue(parser.ready)
        XCTAssertEqual(events, [.reconnecting, .authenticating, .resolving])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try SteamKitDownload.Channel(executable: URL(fileURLWithPath: "/bin/sleep"), args: ["10"], profile: root, directory: root)
        defer { c.close() }
        XCTAssertThrowsError(try c.read(.ready, cancelled: { false }, emit: { _ in }, connectionLimit: 0.25)) {
            XCTAssertTrue($0.localizedDescription.contains("超时"))
        }
    }

    /// Explicitly opt in with an installed workshop ID. Use only the installed
    /// helper's normal SteamKit authorization and never touch the real library.
    @MainActor
    func testLiveSteamKitImportIfRequested() async throws {
        guard let id = ProcessInfo.processInfo.environment["LW_STEAMKIT_IMPORT_ID"],
              WallpaperUninstallPolicy.isSteamWorkshopID(id) else {
            throw XCTSkip("Optional authenticated SteamKit download")
        }
        let prefs = UserDefaults(suiteName: "com.a55555.livewallpaper")
        let account = try XCTUnwrap(prefs?.string(forKey: SteamKitDownload.accountKey))
        guard SteamKitDownload.validName(account) else { return XCTFail("Please log in through LiveWallpaper") }
        let helper = URL(fileURLWithPath: "/Applications/LiveWallpaper.app/Contents/Helpers/DepotDownloader")
        let fm = FileManager.default
        let library = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: library) }
        let downloader = WorkshopDownloader(backend: .steamKit, findClient: { _, _ in
            XCTFail("Windows Steam was queried"); return nil
        }, executable: helper, libraryDirectory: library, account: account)
        defer { downloader.shutdown() }
        let second = ProcessInfo.processInfo.environment["LW_STEAMKIT_SECOND_ID"]
        nextItem: for id in [id, second].compactMap({ $0 }) {
            guard WallpaperUninstallPolicy.isSteamWorkshopID(id) else { return XCTFail("Invalid ID") }
            let stage = try XCTUnwrap(fm.urls(for: .cachesDirectory, in: .userDomainMask).first)
                .appendingPathComponent("com.a55555.livewallpaper/SteamWorkshop/SteamKit/Items/" + id)
            guard !fm.fileExists(atPath: stage.path) else { throw XCTSkip("Existing staged download") }
            downloader.enqueue(id: id, title: "SteamKit import test")
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<1200 {
                if let job = downloader.jobs.first(where: { $0.id == id }), !WorkshopDownloader.isActive(job.state) {
                    XCTAssertEqual(job.backend, .steamKit)
                    guard job.state == .done else { return XCTFail("SteamKit import failed: \(job.state)") }
                    let imported = library.appendingPathComponent(id)
                    XCTAssertTrue(LocalWallpaperProbe.isReady(at: imported))
                    XCTAssertFalse(fm.fileExists(atPath: imported.appendingPathComponent(".DepotDownloader").path))
                    let bytes = try XCTUnwrap(CrossOverSteamClient.directoryContentSize(imported))
                    XCTAssertGreaterThan(bytes, 0)
                    print("SteamKit live import verified: \(bytes) bytes in \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
                    continue nextItem
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTFail("Timed out waiting for SteamKit import")
        }
    }

    func testQRHandshakeIfRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["LW_TEST_STEAMKIT_EXE"] else {
            throw XCTSkip("Optional SteamKit network handshake")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var scanned = false
        do {
            try SteamKitDownload.run(executable: URL(fileURLWithPath: path), id: nil,
                                     destination: dir.appendingPathComponent("data"), account: nil, profile: dir,
                                     started: { _ in }, cancelled: { scanned }) { event in
                guard case .qr(let rows) = event else { return }
                scanned = true
                XCTAssertTrue(rows.count > 28)
                XCTAssertEqual(Array(rows[4][4...10]), [Bool](repeating: true, count: 7))
                XCTAssertEqual(Array(rows[5][4...10]), [true,false,false,false,false,false,true])
            }
        } catch is CancellationError {}
        XCTAssertTrue(scanned)
    }
}
