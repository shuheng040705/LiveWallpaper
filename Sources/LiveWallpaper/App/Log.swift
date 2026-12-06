import Foundation

/// 极简文件日志,写到 ~/Library/Logs/LiveWallpaper/livewallpaper.log,带大小轮转。
enum Log {
    private static let maxLogBytes: UInt64 = 5 * 1024 * 1024
    private static let queue = DispatchQueue(label: "com.a55555.livewallpaper.log")
    private static let directoryURL: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return base.appendingPathComponent("Logs/LiveWallpaper", isDirectory: true)
    }()
    static let url: URL = directoryURL.appendingPathComponent("livewallpaper.log")
    private static let backupURL: URL = directoryURL.appendingPathComponent("livewallpaper.log.old")

    /// 仅在 `queue` 上访问，避免跨线程竞争和每次写日志重复创建 DateFormatter。
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func reset() {
        queue.async {
            ensureDirectory()
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func write(_ message: String) {
        let now = Date()
        queue.async {
            ensureDirectory()
            rotateIfNeeded()
            let line = "[\(dateFormatter.string(from: now))] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    private static func ensureDirectory() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    private static func rotateIfNeeded() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.uint64Value > maxLogBytes else { return }
        try? fm.removeItem(at: backupURL)
        try? fm.moveItem(at: url, to: backupURL)
    }
}
