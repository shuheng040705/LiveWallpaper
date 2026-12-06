import AppKit

/// 控制 Finder 桌面图标的显示/隐藏(通过 Finder 的 CreateDesktop 偏好)。
enum DesktopIcons {
    static var isVisible: Bool {
        // Finder 默认显示图标;CreateDesktop=false 表示隐藏。
        let v = UserDefaults(suiteName: "com.apple.finder")?.object(forKey: "CreateDesktop")
        if let b = v as? Bool { return b }
        return true
    }

    static func setVisible(_ visible: Bool) {
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            task.arguments = ["write", "com.apple.finder", "CreateDesktop", "-bool", visible ? "true" : "false"]
            do {
                try task.run()
                task.waitUntilExit()
            } catch {
                Log.write("DesktopIcons: defaults write failed: \(error.localizedDescription)")
                return
            }
            guard task.terminationStatus == 0 else {
                Log.write("DesktopIcons: defaults write exited with status \(task.terminationStatus)")
                return
            }
            // 重启 Finder 使其生效。
            let killer = Process()
            killer.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            killer.arguments = ["Finder"]
            do {
                try killer.run()
                killer.waitUntilExit()
            } catch {
                Log.write("DesktopIcons: killall Finder failed: \(error.localizedDescription)")
                return
            }
            Log.write("DesktopIcons: setVisible(\(visible))")
        }
    }
}
