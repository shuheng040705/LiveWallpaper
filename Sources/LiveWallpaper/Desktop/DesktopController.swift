import AppKit

/// 管理每块屏幕的桌面窗口,以及当前壁纸的渲染器集合。
final class DesktopController {
    /// 壁纸覆盖整个屏幕。台前调度过场可能只改变 Dock 占用的 visibleFrame，
    /// 此时要沿用正在播放的渲染器和桌面窗口。
    private struct DisplayTarget: Equatable {
        let id: CGDirectDisplayID?
        let frame: CGRect
        let scale: CGFloat
        let mode: Int32?
        let maximumFPS: Int

        init(_ screen: NSScreen) {
            id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            frame = screen.frame
            scale = screen.backingScaleFactor
            mode = id.flatMap { CGDisplayCopyDisplayMode($0)?.ioDisplayModeID }
            maximumFPS = screen.maximumFramesPerSecond
        }
    }

    private var windows: [DesktopWindow] = []
    private var displayTargets: [DisplayTarget] = []
    /// Keep each renderer paired with its screen for per-display occlusion checks.
    private var renderers: [(r: WallpaperRenderer, screenFrame: CGRect)] = []
    private(set) var current: WallpaperItem?
    private(set) var isPaused = false
    private(set) var isPausedByUser = false
    private var isPausedByPower = false
    private var occludedScreenFrames: [CGRect] = []
    /// 审计修复(#6):屏幕参数变更防抖用的 pending work item。插拔屏/分辨率切换瞬间系统会连发多条
    ///   didChangeScreenParameters 通知,逐条全量 rebuild 既浪费又会黑闪多次;这里合并到 0.3s 后跑一次。
    private var screenChangeWork: DispatchWorkItem?
    /// 每次 apply/rebuild 递增。异步加载完成后据此判断本轮是否已被后续切换取代(过期回调不 start)。
    private var applyGeneration = 0

    deinit {
        screenChangeWork?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func start() {
        refreshDesktopWindows()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func screensChanged() {
        // 审计修复(#6):防抖——取消上一次 pending,延迟 0.3s 合并连发的通知,只在最后真正 rebuild 一次。
        screenChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshDesktopWindows() }
        screenChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private var targetScreens: [NSScreen] {
        if PreferencesStore.shared.mainScreenOnly {
            if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first {
                return [primary]
            }
            return []
        }
        return NSScreen.screens
    }

    private func refreshDesktopWindows() {
        let screens = targetScreens
        let targets = screens.map(DisplayTarget.init)
        guard targets != displayTargets else { return }
        displayTargets = targets
        applyGeneration &+= 1
        renderers.forEach { $0.r.stop() }
        renderers.removeAll()
        windows.forEach { $0.orderOut(nil) }
        windows = screens.map { DesktopWindow(screen: $0) }
        Log.write("rebuildWindows: \(windows.count) screen(s)")
        for (i, w) in windows.enumerated() {
            Log.write("  window[\(i)] level=\(w.level.rawValue) frame=\(NSStringFromRect(w.frame)) visible=\(w.isVisible)")
        }
        if let current {
            applyItem(current, preserveUserPause: true, onLoaded: nil)
        }
    }

    /// 应用一张壁纸到所有屏幕。
    /// - Parameter onLoaded: 全部渲染器**加载完成并已 start** 后在主线程回调一次。
    ///   加载改异步后,调用方不能再假定 apply 返回时场景已就绪(渲染缺口弹窗就依赖这个时序)。
    @discardableResult
    func apply(_ item: WallpaperItem, onLoaded: (() -> Void)? = nil) -> String? {
        applyItem(item, preserveUserPause: false, onLoaded: onLoaded)
    }

    @discardableResult
    private func applyItem(_ item: WallpaperItem, preserveUserPause: Bool, onLoaded: (() -> Void)?) -> String? {
        if let reason = item.playbackUnavailableReason { return reason }
        guard !windows.isEmpty else { return "目前没有可用的显示器。" }
        var replacements: [(DesktopWindow, WallpaperRenderer)] = []
        for window in windows {
            guard let renderer = RendererFactory.make(for: item) else {
                return "当前版本无法播放这种壁纸。"
            }
            replacements.append((window, renderer))
        }

        applyGeneration &+= 1
        renderers.forEach { $0.r.stop() }
        renderers.removeAll()
        current = item
        PreferencesStore.shared.lastWallpaperID = item.id
        if preserveUserPause {
            isPausedByPower = false
            occludedScreenFrames = []
            isPaused = isPausedByUser
        } else {
            isPausedByUser = false
            isPausedByPower = false
            occludedScreenFrames = []
            isPaused = false
        }

        Log.write("apply: \(item.title) [\(item.type.rawValue)] file=\(item.fileURL?.path ?? "nil") on \(windows.count) window(s)")
        // Count all screens before the first load: some renderers complete synchronously.
        var pending = replacements.count
        for (window, renderer) in replacements {
            let host = window.hostView(for: item.type)
            host.subviews.forEach { $0.removeFromSuperview() }
            renderer.attach(to: host)
            renderers.append((renderer, window.screen?.frame ?? .zero))
            // 异步加载(审计):原来 attach→load→start 全在主线程同步跑,而 load 要解析 pkg + 解码
            //   全部贴图 —— 实测白泽夢 87 层 **1.88s**,期间主线程完全冻结(菜单栏/设置窗/轮换弹窗
            //   全无响应),多屏还要 ×屏数。改成重活挪到渲染器自己的串行线程,完成后回主线程 start()。
            // ⚠ 用 generation 挡住过期回调:加载期间用户又切了壁纸的话,本轮 renderer 已被 stop(),
            //   此时不能再 start()(SceneRenderer.start 内也有 isStopped 守卫,这里是第二道)。
            let gen = applyGeneration
            renderer.loadAsync(item) { [weak self, weak renderer, weak window] in
                guard let self, self.applyGeneration == gen else { return }
                if let window, !window.isVisible { window.orderFrontRegardless() }
                renderer?.start()
                if self.isPaused { renderer?.pause() }
                pending -= 1
                if pending == 0 {
                    Log.write("apply: 全部 \(self.renderers.count) 个渲染器加载完成")
                    onLoaded?()
                }
            }
        }
        Log.write("apply: \(renderers.count) renderer(s) 已挂载")
        return nil
    }

    /// 当前有几块屏在渲染(PowerManager 据此决定走按屏暂停还是整体暂停)。
    var screenCount: Int { renderers.count }

    /// 当前受管渲染器对应的屏幕 frame 列表(AppKit 坐标)。
    var managedScreenFrames: [CGRect] { renderers.map(\.screenFrame) }

    /// 当前壁纸的渲染缺口(供 UI 弹窗指明没能渲染成功的项)。
    func currentRenderGaps() -> [String] { renderers.first?.r.renderGaps ?? [] }

    func clear() {
        applyGeneration &+= 1
        renderers.forEach { $0.r.stop() }
        renderers.removeAll()
        for window in windows {
            window.orderOut(nil)
            window.contentView?.subviews.forEach { $0.removeFromSuperview() }
        }
        current = nil
        isPausedByUser = false
        isPausedByPower = false
        occludedScreenFrames = []
        isPaused = false
    }

    func pause() {
        isPausedByUser = true
        isPaused = true
        renderers.forEach { $0.r.pause() }
    }

    func resume() {
        isPausedByUser = false
        isPausedByPower = false
        occludedScreenFrames = []
        isPaused = false
        renderers.forEach { $0.r.resume() }
    }

    func togglePause() {
        isPaused ? resume() : pause()
    }

    /// PowerManager 触发的全局暂停（睡眠/锁屏/单屏遮挡），不覆盖用户手动暂停状态。
    func pauseForPower() {
        isPausedByPower = true
        isPaused = true
        renderers.forEach { $0.r.pause() }
    }

    /// PowerManager 解除全局暂停；若用户已手动暂停则保持暂停。
    func resumeFromPower() {
        isPausedByPower = false
        occludedScreenFrames = []
        guard !isPausedByUser else {
            isPaused = true
            return
        }
        isPaused = false
        renderers.forEach { $0.r.resume() }
    }

    /// 按屏应用遮挡暂停(审计 R21)。
    ///
    /// 原来 PowerManager 的检测是**按屏**的(取覆盖率最高的那块屏),而动作是**全局**的
    /// (`renderers.forEach { pause() }`)—— 双显示器下在副屏全屏看视频,主屏完全可见的壁纸
    /// 也被一起冻结。粒度不匹配。这里改成只暂停真正被遮挡的那几块屏的渲染器。
    ///
    /// - Parameter coveredScreenFrames: 被遮挡的屏幕 frame(AppKit 坐标,与 NSScreen.frame 同系)。
    ///   ⚠ 用近似匹配而非精确相等:两次 NSScreen 查询之间浮点值理论上相同,但拿浮点做 Set/== 判等
    ///   过于脆弱(缩放变更、坐标取整都可能差一点点),1pt 容差足够区分不同屏幕。
    func applyOcclusion(coveredScreenFrames: [CGRect]) {
        occludedScreenFrames = coveredScreenFrames
        guard !isPausedByUser && !isPausedByPower else {
            isPaused = true
            return
        }
        func isCovered(_ f: CGRect) -> Bool {
            coveredScreenFrames.contains { c in
                abs(c.origin.x - f.origin.x) <= 1 && abs(c.origin.y - f.origin.y) <= 1
                    && abs(c.width - f.width) <= 1 && abs(c.height - f.height) <= 1
            }
        }
        var pausedCount = 0
        for entry in renderers {
            if isCovered(entry.screenFrame) {
                entry.r.pause()
                pausedCount += 1
            } else {
                entry.r.resume()
            }
        }
        // isPaused 供 UI 显示「已暂停」:只要还有屏在渲染就不算整体暂停。
        isPaused = !renderers.isEmpty && pausedCount == renderers.count
    }

    /// 切换静音并即时应用到正在播放的视频。
    func setMuted(_ muted: Bool) {
        PreferencesStore.shared.isMuted = muted
        renderers.forEach { $0.r.setMuted(muted) }
    }

    /// 设置音量并即时应用。
    func setVolume(_ v: Double) {
        PreferencesStore.shared.volume = v
        renderers.forEach { $0.r.setVolume(v) }
    }

    /// 当前壁纸 id(供轮换/重载用)。
    var currentID: String? { current?.id }

    /// 重新加载当前壁纸(资源目录变更后让 scene 重新解析)。完全重建,会黑闪一下。
    func reloadCurrent() {
        if let c = current { apply(c) }
    }

    /// 就地重载当前壁纸(属性改动后)——不重建窗口/视图,无黑屏。
    func reloadCurrentInPlace() {
        renderers.forEach { $0.r.reloadInPlace() }
    }

    /// 视频填充模式即时应用。
    func setVideoFill(_ fill: Bool) {
        PreferencesStore.shared.videoFill = fill
        renderers.forEach { $0.r.setFillMode(fill) }
    }

    /// 显示器范围变更:重建窗口并重放当前壁纸。
    func setMainScreenOnly(_ on: Bool) {
        PreferencesStore.shared.mainScreenOnly = on
        refreshDesktopWindows()
    }
}
