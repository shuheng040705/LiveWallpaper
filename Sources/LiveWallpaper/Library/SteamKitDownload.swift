import Foundation
import Darwin

/// DepotDownloader owns its login store. Do not read it, forward credentials from
/// other Steam clients, or include process output (including login QR) in logs.
enum SteamKitDownload {
    static var executable: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DepotDownloader")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static let accountKey = "steamKitLoginName"
    static var home: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LiveWallpaper/SteamKit", isDirectory: true)
    }

    enum Event: Equatable {
        case qr([[Bool]]), connecting, authenticating, reconnecting, connected, account(String), resolving, preparing, progress(Double), expired
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.@+\-]{0,126}$"#, options: .regularExpression) != nil
            && !name.contains(where: { $0.isWhitespace })
    }

    static func arguments(id: String?, destination: URL, account: String?) throws -> [String] {
        var args = ["-app", "431960", "-dir", destination.path,
                    "-loginid", String(UInt32.random(in: 1...UInt32.max)), "-remember-password"]
        if let id {
            guard WallpaperUninstallPolicy.isSteamWorkshopID(id), UInt64(id) != nil else {
                throw Failure("无效的工坊编号")
            }
            args += ["-pubfile", id, "-validate", "-max-downloads", "6"]
        } else {
            // Login check only. Do not download a game or subscribe to any item.
            args += ["-os", "windows", "-manifest-only"]
        }
        if let account, validName(account) { args += ["-username", account] }
        else { args.append("-qr") }
        return args
    }

    struct Parser {
        private var pending = Data()
        private var rows: [[Bool]]?
        private var signedIn = false
        private(set) var error: Failure?
        private(set) var completed = false
        private(set) var ready = false
        private(set) var done = false
        private(set) var expired = false
        private(set) var waitingForScan = false

        mutating func consume(_ bytes: Data, emit: (Event) -> Void) {
            pending.append(bytes)
            while let end = pending.firstIndex(of: 10) {
                var line = String(decoding: pending[..<end], as: UTF8.self)
                pending.removeSubrange(...end)
                if line.last == "\r" { line.removeLast() }
                parse(line, emit: emit)
            }
            // Interactive prompts are not newline terminated. Never submit a password.
            if pending.count > 65536 { error = Failure("SteamKit 输出异常"); pending.removeAll() }
            if !pending.isEmpty, String(decoding: pending, as: UTF8.self).contains("Enter account password") {
                rejectLogin(emit)
            }
        }

        private mutating func rejectLogin(_ emit: (Event) -> Void) {
            guard !expired else { return }
            expired = true
            error = Failure("SteamKit 登录已过期，请重新扫码后重试")
            emit(.expired)
        }

        private mutating func parse(_ line: String, emit: (Event) -> Void) {
            if line.contains("Use the Steam Mobile App to sign in with this QR code:") {
                rows = []; waitingForScan = true; return
            }
            if rows != nil {
                let chars = Array(line)
                guard (42...370).contains(chars.count), chars.count.isMultiple(of: 2),
                      chars.allSatisfy({ $0 == " " || $0 == "█" }),
                      rows?.first?.count ?? (chars.count / 2) == chars.count / 2 else {
                    rows = nil; error = Failure("登录二维码格式异常，请重新连接"); return
                }
                rows?.append(stride(from: 0, to: chars.count, by: 2).map { chars[$0] == "█" })
                if let matrix = rows, matrix.count == chars.count / 2 {
                    rows = nil
                    let background = matrix[0][0]
                    emit(.qr(matrix.map { row in row.map { $0 != background } }))
                }
                return
            }
            if line.contains("Success! Next time"), let part = line.components(separatedBy: "-username ").dropFirst().first,
               let name = part.split(separator: " ").first, SteamKitDownload.validName(String(name)) {
                emit(.account(String(name)))
            }
            if line == "LW_READY" { ready = true; return }
            if line == "LW_DONE" { done = true; return }
            if line == "LW_ERROR" { error = error ?? Failure("Steam 未能获取该壁纸，请重试"); return }
            if line == "LW_ITEM" { emit(.resolving); return }
            if line.contains("Connection to Steam failed") || line.contains("Lost connection to Steam") {
                emit(.reconnecting); return
            }
            if line.hasPrefix("Connecting to Steam3...") || line.hasPrefix("Logging '") {
                emit(.authenticating); return
            }
            if line.contains("Enter account password") || line.contains("Access token was rejected") ||
                line.contains("InvalidPassword") || line.contains("AccountLogonDenied") {
                rejectLogin(emit)
            } else if line.contains("Using Steam3 suggested CellID:") || line.contains("Got AppInfo for 431960") {
                if !signedIn { signedIn = true; waitingForScan = false; emit(.connected) }
            } else if line.hasPrefix("Downloading depot") && !line.contains("manifest") {
                emit(.preparing)
            } else if line.hasPrefix("Total downloaded:") {
                completed = true
            } else if line.contains("Unable to locate manifest ID") || line.contains("does not have access") ||
                        line.contains("AccessDenied") || line.contains("Insufficient privileges") {
                error = Failure("工坊内容不可用，请确认账号拥有 Wallpaper Engine 且可以访问该壁纸")
            } else if line.contains("Unable to get steam3 credentials") || line.contains("Could not connect to Steam") || line.contains("Failed to authenticate with Steam") {
                error = Failure("Steam 连接或认证失败，请检查网络并重试")
            } else if let mark = line.firstIndex(of: "%"), line.distance(from: line.startIndex, to: mark) <= 8,
                      let value = Double(line[..<mark].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")),
                      (0...100).contains(value) {
                emit(.progress(value / 100))
            }
        }
    }

    /// A private pipe with one reader. No raw terminal output leaves the parser.
    final class Channel {
        let process = Process()
        private let output = Pipe()
        private let input = Pipe()
        private let launched = ProcessInfo.processInfo.systemUptime

        init(executable: URL, args: [String], profile: URL, directory: URL) throws {
            for folder in [profile, directory] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                       attributes: [.posixPermissions: 0o700])
            }
            process.executableURL = executable
            process.arguments = args
            process.currentDirectoryURL = profile
            var env = ProcessInfo.processInfo.environment
            for key in ["HOME", "XDG_DATA_HOME", "DOTNET_CLI_HOME"] { env[key] = profile.path }
            process.environment = env
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try process.run()
        }

        func send(_ id: String) throws {
            guard WallpaperUninstallPolicy.isSteamWorkshopID(id), UInt64(id) != nil else {
                throw Failure("无效的工坊编号")
            }
            try input.fileHandleForWriting.write(contentsOf: Data((id + "\n").utf8))
        }

        func close() {
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                for _ in 0..<20 where process.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }

        enum Goal { case login, ready, item, standalone }
        func read(_ goal: Goal, cancelled: () -> Bool, emit: (Event) -> Void,
                  connectionLimit: TimeInterval = 25) throws {
            var parser = Parser()
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let start = ProcessInfo.processInfo.systemUptime
            var activity = start
            var authenticated = goal == .item
            var transferring = false
            if !authenticated { emit(.connecting) }
            while true {
                if cancelled() { throw CancellationError() }
                let now = ProcessInfo.processInfo.systemUptime
                if !authenticated {
                    let limit = parser.waitingForScan ? 240 : connectionLimit
                    guard now - launched < limit else {
                        throw Failure(parser.waitingForScan ? "扫码超时，请重试" : "连接 Steam 超时，请检查网络后重试")
                    }
                } else if now - activity > (transferring ? 900 : 60) {
                    throw Failure(transferring ? "传输数据超时" : "等待 Steam 返回下载清单超时，请重试")
                }
                let result = poll(&descriptor, 1, 200)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw Failure("无法读取下载状态")
                }
                if result == 0 { continue }
                let bytes = output.fileHandleForReading.availableData
                if bytes.isEmpty { break }
                activity = now
                parser.consume(bytes) { event in
                    if event == .connected { authenticated = true }
                    if event == .preparing { transferring = true }
                    emit(event)
                }
                if let error = parser.error { throw error }
                if goal == .ready && parser.ready { return }
                if goal == .login && authenticated { return }
                if goal == .item && parser.done {
                    guard parser.completed else { throw Failure("Steam 未确认下载完成，未导入") }
                    return
                }
            }
            if cancelled() { throw CancellationError() }
            if goal == .standalone && parser.completed {
                process.waitUntilExit()
                if process.terminationStatus == 0 { return }
            }
            throw Failure("SteamKit 连接中断，请检查网络、账号授权或重试")
        }
    }

    static func run(executable: URL, id: String?, destination: URL, account: String?, profile: URL = home,
                    started: (Process) -> Void, cancelled: () -> Bool, emit: (Event) -> Void) throws {
        guard !cancelled() else { throw CancellationError() }
        let args = try arguments(id: id, destination: destination, account: account)
        let channel = try Channel(executable: executable, args: args, profile: profile, directory: destination)
        defer { channel.close() }
        started(channel.process)
        try channel.read(id == nil ? .login : .standalone, cancelled: cancelled, emit: emit)
    }
}

extension SteamKitDownload {
    /// Keep at most one idle connection. Parallel jobs lease their own channel.
    final class WorkerPool {
        private final class Worker {
            let channel: Channel
            let account: String
            let root: URL
            let warmup = DispatchGroup()
            var warmupError: Error?
            init(executable: URL, account: String, root: URL, profile: URL) throws {
                self.account = account
                self.root = root
                guard validName(account) else { throw Failure("请重新扫码登录") }
                let args = ["-app", "431960", "-lw-worker", "-username", account, "-remember-password",
                            "-dir", root.path, "-loginid", String(UInt32.random(in: 1...UInt32.max)),
                            "-validate", "-max-downloads", "6"]
                channel = try Channel(executable: executable, args: args, profile: profile, directory: root)
            }

            func retire() {
                warmup.notify(queue: .global(qos: .utility)) { self.channel.close() }
            }
        }

        private let lock = NSLock()
        private var idle: Worker?
        private var generation = 0
        private var lease = 0
        private var active = 0
        private let lifetime: TimeInterval
        init(lifetime: TimeInterval = 180) { self.lifetime = lifetime }

        func reset() {
            lock.lock()
            generation += 1
            let old = idle
            idle = nil
            lock.unlock()
            old?.retire()
        }

        private func park(_ worker: Worker) {
            // Called with lock held. A previous timer must never stop a new lease.
            idle = worker
            lease += 1
            let expected = lease
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lifetime) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let expired = self.lease == expected ? self.idle : nil
                if expired != nil { self.idle = nil }
                self.lock.unlock()
                expired?.retire()
            }
        }

        func prewarm(executable: URL, account: String, root: URL, profile: URL) {
            lock.lock()
            let ticket = generation
            lock.unlock()
            DispatchQueue.global(qos: .utility).async {
                self.lock.lock()
                guard ticket == self.generation, self.active == 0, self.idle == nil else {
                    self.lock.unlock(); return
                }
                guard let worker = try? Worker(executable: executable, account: account, root: root, profile: profile) else {
                    self.lock.unlock(); return
                }
                worker.warmup.enter()
                self.park(worker)
                self.lock.unlock()
                let start = ProcessInfo.processInfo.systemUptime
                do {
                    try worker.channel.read(.ready, cancelled: {
                        self.lock.lock(); defer { self.lock.unlock() }
                        return self.generation != ticket
                    }, emit: { _ in })
                    Log.write("SteamKit: 预连接就绪，耗时 \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
                } catch {
                    worker.warmupError = error
                    self.lock.lock()
                    let unused = self.idle === worker
                    if unused { self.idle = nil }
                    self.lock.unlock()
                    if unused { worker.retire() }
                }
                worker.warmup.leave()
            }
        }

        func download(executable: URL, account: String, id: String, directory: URL, profile: URL,
                      track: (Process?) -> Void, cancelled: () -> Bool, emit: (Event) -> Void) throws {
            guard !cancelled(), WallpaperUninstallPolicy.isSteamWorkshopID(id),
                  directory.lastPathComponent == id else { throw CancellationError() }
            let root = directory.deletingLastPathComponent()
            let start = ProcessInfo.processInfo.systemUptime
            lock.lock()
            let ticket = generation
            var cached = idle
            idle = nil
            active += 1
            lock.unlock()
            defer { lock.lock(); active -= 1; lock.unlock() }
            if let w = cached, w.account != account || w.root.path != root.path || !w.channel.process.isRunning {
                w.retire()
                cached = nil
            }
            let worker = try cached ?? Worker(executable: executable, account: account, root: root, profile: profile)
            var success = false
            track(worker.channel.process)
            defer {
                track(nil)
                lock.lock()
                let keep = success && generation == ticket && idle == nil && worker.channel.process.isRunning
                if keep { park(worker) }
                lock.unlock()
                if !keep { worker.retire() }
            }
            if cached != nil {
                emit(.connecting)
                while worker.warmup.wait(timeout: .now() + 0.2) == .timedOut {
                    if cancelled() { throw CancellationError() }
                }
                if let error = worker.warmupError { throw error }
                emit(.connected)
            } else {
                try worker.channel.read(.ready, cancelled: cancelled, emit: emit)
            }
            guard !cancelled() else { throw CancellationError() }
            try worker.channel.send(id)
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            Log.write("SteamKit: \(cached == nil ? "新建连接" : "复用连接")，提交任务耗时 \(ms) ms")
            try worker.channel.read(.item, cancelled: cancelled, emit: emit)
            success = !cancelled()
        }
    }
}
