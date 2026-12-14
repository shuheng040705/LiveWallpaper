import SwiftUI
import AppKit

/// 嵌入主窗口的设置页。原生 macOS「系统设置」风格:Form + 分组 Section + LabeledContent,
/// 自动获得圆角分组、左标题右控件的系统外观。配色使用系统强调色,不再硬编码品牌色。
struct SettingsForm: View {
    let actions: LibraryActions
    var currentItem: WallpaperItem?

    @State private var showSteamLogin = false
    @State private var steamAccount = PreferencesStore.shared.steamAccount
    @State private var subscribedSummary = "检测你账号订阅的全部工坊壁纸,可批量下载"
    @ObservedObject private var downloader = WorkshopDownloader.shared
    @ObservedObject private var steamWebSession = SteamWebSession.shared

    var body: some View {
        Form {
            Section {
                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("外观")
                        Text("仅更改应用界面，不影响桌面壁纸。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    AppearancePicker()
                }
            }
            nowPlayingSection
            playbackSection
            displaySection
            qualitySection
            generalSection
            soundSection
            rotationSection
            workshopSection
            foldersSection
            aboutSection
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showSteamLogin) {
            SteamLoginSheet(onDone: { steamAccount = PreferencesStore.shared.steamAccount })
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryPlaybackChanged)) { _ in
            isPausedMirror = actions.isPaused()
        }
        .onAppear {
            isPausedMirror = actions.isPaused()
            refreshFilesystemStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshFilesystemStatus()
        }
        .task {
            await steamWebSession.resumeRememberedSession()
            subscribedSummary = await SteamSubscriptions.summaryLine()
            refreshFilesystemStatus()
        }
    }

    private func refreshFilesystemStatus() {
        steamCMDAvailable = WorkshopDownloader.shared.isSteamCMDAvailable
        windowsSteamAvailable = CrossOverSteamClient.activeContext(for: PreferencesStore.shared.libraryRoot, expectedSteamID64: steamWebSession.steamID64) != nil
        libraryPathOK = FileManager.default.fileExists(atPath: libraryPath)
    }

    // MARK: - 通用行辅助(标题 + 可选副标题 + 右侧控件)

    @ViewBuilder
    private func row<Control: View>(_ title: String, _ subtitle: String? = nil,
                                    @ViewBuilder control: () -> Control) -> some View {
        LabeledContent {
            control()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder
    private func toggleRow(_ title: String, _ subtitle: String? = nil,
                           _ binding: Binding<Bool>, _ onChange: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .onChange(of: binding.wrappedValue) { v in onChange(v) }
    }

    // MARK: - 当前壁纸预览

    @State private var thumb: NSImage?
    @State private var thumbRequestedID: String?

    private var nowPlayingSection: some View {
        Section {
            HStack(spacing: 14) {
                GalleryImage(image: thumb)
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator))

                VStack(alignment: .leading, spacing: 4) {
                    Text(currentItem == nil ? "未设置壁纸" : (isPausedMirror ? "已暂停" : "正在播放"))
                        .font(.caption.weight(.semibold)).foregroundStyle(currentItem == nil ? .secondary : Color.accentColor)
                    Text(currentItem?.title ?? "从壁纸库选一张吧")
                        .font(.headline).lineLimit(2)
                    if let type = currentItem?.type {
                        Label(type.displayName, systemImage: type.gallerySymbol)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
            .onAppear(perform: loadThumb)
            .id(currentItem?.id)
        }
    }

    private func loadThumb() {
        thumb = nil
        let requestedID = currentItem?.id
        thumbRequestedID = requestedID
        guard let requestedID, let url = currentItem?.previewURL else { return }
        ThumbnailCache.shared.thumbnail(for: url) { img in
            guard self.thumbRequestedID == requestedID, self.currentItem?.id == requestedID else { return }
            self.thumb = img
        }
    }

    // MARK: - 播放控制

    private var playbackSection: some View {
        Section("播放控制") {
            HStack(spacing: 10) {
                // 标题读的是引擎实时状态 actions.isPaused(),但那不是 SwiftUI 可观察的来源 —— 点击
                // 只改引擎状态、不触发任何视图失效 → 按钮文字/图标纹丝不动(点了像没反应)。
                // 用一个 @State 镜像状态,点击后同步过来,视图才会重画。
                Button {
                    actions.onTogglePause()
                    isPausedMirror = actions.isPaused()
                } label: {
                    Label(isPausedMirror ? "继续" : "暂停",
                          systemImage: isPausedMirror ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                Button { actions.onNext() } label: {
                    Label("换一张", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
                Button(role: .destructive) { actions.onClear() } label: {
                    Label("关闭壁纸", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    // MARK: - 显示与渲染

    @State private var mainScreenOnly = PreferencesStore.shared.mainScreenOnly
    @State private var parallax = PreferencesStore.shared.parallaxStrength
    @State private var frameCap = PreferencesStore.shared.frameRateCap
    @State private var showIcons = DesktopIcons.isVisible
    @State private var canReadDesktopIcons = AXIsProcessTrusted()

    private var displaySection: some View {
        Section("显示与渲染") {
            toggleRow("仅主显示器", "多显示器时只在主屏显示壁纸", $mainScreenOnly) {
                actions.onMainScreenOnlyChanged($0)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("台前调度下的桌面互动")
                Text("有窗口在台前时，点壁纸会显示桌面，点中互动区也会触发互动。桌面已显示时可直接互动，点击左侧缩略图切回应用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            row("场景动效强度", "调整场景壁纸的视差 / 漂浮幅度") {
                HStack(spacing: 8) {
                    Slider(value: $parallax, in: 0...1.6)
                        .frame(width: 170)
                        .onChange(of: parallax) { v in PreferencesStore.shared.parallaxStrength = v }
                    Text(parallax < 0.05 ? "关" : String(format: "%.0f%%", parallax * 100))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
            row("动画帧率上限", "壁纸是后台动效,越低越省 CPU / 电(30 已很流畅)") {
                Picker("", selection: $frameCap) {
                    Text("省电 15").tag(15)
                    Text("平衡 30").tag(30)
                    Text("流畅 60").tag(60)
                    Text("不限").tag(0)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: frameCap) { v in PreferencesStore.shared.frameRateCap = v }
            }
            toggleRow("显示桌面图标", "关闭可获得更干净的壁纸效果(会重启访达)", $showIcons) {
                DesktopIcons.setVisible($0)
            }
            if showIcons && WallpaperDesktopInput.stageManagerEnabled && !canReadDesktopIcons {
                row("操作桌面文件", "按住 Shift 可以点击桌面图标。为 LiveWallpaper 开启辅助功能后，即可直接点击图标。") {
                    Button("辅助功能设置…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            canReadDesktopIcons = AXIsProcessTrusted()
        }
    }

    // MARK: - 画质 / 性能

    @State private var metalFX = PreferencesStore.shared.metalFXEnabled
    @State private var renderScale = PreferencesStore.shared.renderScale
    @State private var presentScale = PreferencesStore.shared.presentScale
    @State private var fxaa = PreferencesStore.shared.fxaaEnabled
    @State private var scaleMode = PreferencesStore.shared.wallpaperScaleMode
    @State private var syncPresent = PreferencesStore.shared.syncPresent
    @State private var compositeMaxFrames = PreferencesStore.shared.compositeMaxFrames
    @State private var textureQuality = PreferencesStore.shared.textureQuality

    private var qualitySection: some View {
        Section("画质 / 性能") {
            toggleRow("MetalFX 升采样", "低分辨率渲染 + 升采样到全屏(省 GPU,画质优于双线性)", $metalFX) {
                PreferencesStore.shared.metalFXEnabled = $0
            }
            row("渲染分辨率", "越低越省 GPU;100% = 原生") {
                HStack(spacing: 8) {
                    Slider(value: $renderScale, in: 0.5...1.0, step: 0.05)
                        .frame(width: 170)
                        .onChange(of: renderScale) { v in PreferencesStore.shared.renderScale = v }
                    Text(String(format: "%.0f%%", renderScale * 100))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
            row("呈现分辨率", "唯一能降 WindowServer(系统合成器)占用的项:越低越省 GPU;100% = 原生") {
                HStack(spacing: 8) {
                    // ⚠ onChange 每挪一格(0.05)就触发一次 onAssetsPathChanged = **整张壁纸全量重载**
                    //   (主线程同步解析 pkg + 解码全部贴图,重场景秒级;多屏还要 ×屏数)。从 50% 拖到
                    //   100% 就是 10 次全量重载,期间 UI 完全冻结。
                    //   → 拖动过程只写偏好并更新数字,松手(onEditingChanged 结束)才真正重载一次。
                    Slider(value: $presentScale, in: 0.5...1.0, step: 0.05) { editing in
                        if !editing { actions.onAssetsPathChanged() }   // 松手才重载
                    }
                        .frame(width: 170)
                        .onChange(of: presentScale) { v in
                            PreferencesStore.shared.presentScale = v
                        }
                    Text(String(format: "%.0f%%", presentScale * 100))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
            toggleRow("FXAA 抗锯齿", "呈现时做一次快速抗锯齿,边缘更平滑(开销很低)", $fxaa) {
                PreferencesStore.shared.fxaaEnabled = $0
            }
            row("屏幕适配", "屏幕比例 ≠ 壁纸时:填满裁切 / 留黑边 / 拉伸 / 自适应") {
                Picker("", selection: $scaleMode) {
                    Text("填满").tag(0); Text("黑边").tag(1); Text("拉伸").tag(2); Text("自适应").tag(3)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: scaleMode) { v in
                    PreferencesStore.shared.wallpaperScaleMode = v
                    actions.onAssetsPathChanged()
                }
            }
            toggleRow("同步呈现(修内屏撕裂)", "内屏(120Hz ProMotion)出现横向分带 / 撕裂时开启；使用垂直同步双缓冲，需重启壁纸生效", $syncPresent) {
                PreferencesStore.shared.syncPresent = $0
                actions.onAssetsPathChanged()
            }
            row("合成层最大帧数", "带特效的层渲满 N 帧后冻结省 GPU;∞ = 不限(音频 / 水波等需 ∞)") {
                Picker("", selection: $compositeMaxFrames) {
                    Text("∞").tag(0); Text("1").tag(1); Text("2").tag(2)
                    Text("3").tag(3); Text("5").tag(5); Text("8").tag(8); Text("13").tag(13)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: compositeMaxFrames) { v in PreferencesStore.shared.compositeMaxFrames = v }
            }
            row("纹理质量", "大纹理上限:低 512px / 中 1024px / 高 原始") {
                Picker("", selection: $textureQuality) {
                    Text("低").tag(0); Text("中").tag(1); Text("高").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: textureQuality) { v in
                    PreferencesStore.shared.textureQuality = v
                    actions.onAssetsPathChanged()
                }
            }
        }
    }

    // MARK: - 通用

    @State private var loginEnabled = LoginItem.isEnabled
    /// 「暂停/继续」按钮标题的可观察镜像(引擎状态本身不是 SwiftUI 数据源)。
    @State private var isPausedMirror = false
    @State private var powerEnabled = PreferencesStore.shared.occlusionPauseEnabled
    @State private var occlusionThreshold = PreferencesStore.shared.occlusionThreshold
    @State private var reportGaps = PreferencesStore.shared.reportRenderGaps

    private var generalSection: some View {
        Section("通用") {
            toggleRow("开机自动启动", "登录时自动在后台运行", $loginEnabled) {
                actions.onLoginChanged($0); loginEnabled = LoginItem.isEnabled
            }
            toggleRow("遮挡时自动暂停", "桌面被全屏 / 窗口遮挡时暂停渲染省电", $powerEnabled) {
                actions.onPowerChanged($0)
            }
            toggleRow("渲染缺口报错", "开发/纠错用:每次切换壁纸时,弹窗列出该壁纸没能正确渲染的项(特效/贴图/合成层等)", $reportGaps) {
                PreferencesStore.shared.reportRenderGaps = $0
            }
            row("暂停遮挡阈值", "遮挡达此比例即停渲染;「仅全屏」只在真正全屏时停") {
                Picker("", selection: $occlusionThreshold) {
                    Text("仅全屏").tag(0)
                    Text("90%").tag(90)
                    Text("75%").tag(75)
                    Text("50%").tag(50)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!powerEnabled)
                .onChange(of: occlusionThreshold) { v in PreferencesStore.shared.occlusionThreshold = v }
            }
        }
        .onAppear {
            loginEnabled = LoginItem.isEnabled
            powerEnabled = PreferencesStore.shared.occlusionPauseEnabled   // 重开设置窗时反映真实状态
            isPausedMirror = actions.isPaused()
        }
    }

    // MARK: - 声音

    @State private var muted = PreferencesStore.shared.isMuted
    @State private var volume = PreferencesStore.shared.volume
    @State private var audioReactive = PreferencesStore.shared.audioReactiveEnabled

    private var soundSection: some View {
        Section("声音") {
            toggleRow("音频反应总开关", "允许已单独开启“音频响应”的壁纸采集系统播放声音；不会使用摄像头或麦克风", $audioReactive) {
                PreferencesStore.shared.audioReactiveEnabled = $0
                actions.onAssetsPathChanged()   // 重载壁纸:开→重新采集,关→停采集(replayd/coreaudiod 闲置)
            }
            toggleRow("壁纸静音", "关闭壁纸的媒体声音，包括点击时播放的语音", $muted) { actions.onMuteChanged($0) }
            row("音量") {
                HStack(spacing: 8) {
                    Slider(value: $volume, in: 0...1).frame(width: 170)
                        .disabled(muted)
                        .onChange(of: volume) { v in actions.onVolumeChanged(v) }
                    Text("\(Int(volume * 100))%")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
                .opacity(muted ? 0.4 : 1)
            }
        }
    }

    // MARK: - 自动轮换

    @State private var rotEnabled = PreferencesStore.shared.rotationEnabled
    @State private var rotInterval = PreferencesStore.shared.rotationIntervalMinutes
    @State private var rotShuffle = PreferencesStore.shared.rotationShuffle
    @State private var rotFavOnly = PreferencesStore.shared.rotationFavoritesOnly
    private let intervals = [5, 15, 30, 60, 180]

    private var rotationSection: some View {
        Section("自动轮换") {
            toggleRow("开启自动轮换", "每隔一段时间自动更换桌面壁纸", $rotEnabled) {
                PreferencesStore.shared.rotationEnabled = $0; actions.onRotationChanged()
            }
            if rotEnabled {
                row("更换间隔") {
                    Picker("", selection: $rotInterval) {
                        ForEach(intervals, id: \.self) { m in
                            Text(m < 60 ? "\(m) 分钟" : "\(m/60) 小时").tag(m)
                        }
                    }
                    .labelsHidden().fixedSize()
                    .onChange(of: rotInterval) { v in PreferencesStore.shared.rotationIntervalMinutes = v; actions.onRotationChanged() }
                }
                toggleRow("随机顺序", "关闭则按列表顺序依次切换", $rotShuffle) {
                    PreferencesStore.shared.rotationShuffle = $0
                }
                toggleRow("仅轮换收藏", "只在收藏 ♥ 的壁纸之间切换", $rotFavOnly) {
                    PreferencesStore.shared.rotationFavoritesOnly = $0
                }
            }
        }
    }

    // MARK: - 创意工坊下载

    @AppStorage(SteamKitDownload.accountKey) private var kitName = ""
    @State private var windowsSteamAvailable = false
    @State private var steamCMDAvailable = WorkshopDownloader.shared.isSteamCMDAvailable

    private var workshopSection: some View {
        Section("创意工坊下载") {
            Picker("下载方式", selection: Binding(get: { downloader.backend }, set: downloader.selectBackend)) {
                ForEach(WorkshopDownloadBackend.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            if downloader.backend == .steamKit {
                row("SteamKit · DepotDownloader", downloader.kitStatus.isEmpty
                    ? "使用拥有 Wallpaper Engine 的账号扫码登录，无需启动 Windows Steam 或 SteamCMD。"
                    : downloader.kitStatus) {
                    if downloader.kitSigningIn {
                        Button("取消连接") { downloader.cancelSteamKitLogin() }
                    } else {
                        Button(kitName.isEmpty ? "扫码登录" : "重新扫码") { downloader.connectSteamKit() }
                            .disabled(!downloader.kitAvailable || downloader.kitBusy)
                    }
                }
                row("Steam 登录名", "用于匹配本机保存的授权。留空时下次下载重新扫码。") {
                    TextField("请输入账号登录名", text: $kitName).frame(width: 160).disabled(downloader.kitBusy)
                }
            } else if downloader.backend == .windowsSteam {
                row("Wallpaper Engine 工坊", "用相同账号登录 Steam 社区和 CrossOver 的 Windows Steam。下载完成后自动加入当前壁纸库，不会自动切换到 SteamCMD。") {
                    Text(windowsSteamAvailable ? "已检测到客户端" : "请检查客户端和账号")
                        .foregroundStyle(windowsSteamAvailable ? .green : .orange)
                }
            } else {
                row("SteamCMD",
                    steamCMDAvailable ? "已安装,可直接下载工坊壁纸"
                                      : "未安装(终端:brew install --cask steamcmd)") {
                    Image(systemName: steamCMDAvailable ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(steamCMDAvailable ? .green : .orange)
                }
                row("SteamCMD 下载账号",
                    steamDownloadStatus) {
                    Button(steamAccount == nil ? "登录" : "重新登录") { showSteamLogin = true }
                }
            }
            row("Steam 网页订阅授权", steamWebStatus) {
                if steamWebSession.isChecking {
                    ProgressView().controlSize(.small)
                } else if steamWebSession.isAuthenticated {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if steamWebSession.websiteUnavailable {
                    Button("重试连接") { Task { await steamWebSession.resumeRememberedSession() } }
                } else {
                    Button("授权…") {
                        SteamWebLoginWindowController.shared.authorize { _ in
                            steamWebSession.refresh()
                        }
                    }
                }
            }
            row("我的 Steam 订阅", subscribedSummary) {
                Button("查看…") {
                    // 改为打开独立可缩放的 NSWindow(取代原 sheet,sheet 无法拖边改大小)。
                    NotificationCenter.default.post(name: .showSubscriptions, object: nil)
                }
            }
        }
    }

    private var steamWebStatus: String {
        if steamWebSession.isChecking { return "正在检查 Steam 社区会话" }
        if steamWebSession.isAuthenticated { return "Steam 社区已登录，可管理壁纸订阅" }
        if steamWebSession.websiteUnavailable { return "暂时无法连接 Steam 社区，恢复连接后可重新检查登录状态" }
        return "需要登录 Steam 社区才能管理壁纸订阅"
    }

    private var steamDownloadStatus: String {
        guard let steamAccount else { return "匿名只能下载部分旧壁纸；登录后可下载新壁纸" }
        if downloader.loginExpired {
            return "账号 \(steamAccount) 需要重新登录 SteamCMD 才能下载"
        }
        return "账号 \(steamAccount) 已保存；仅用于 SteamCMD 下载"
    }

    // MARK: - 资源目录

    @State private var libraryPath = PreferencesStore.shared.libraryRoot.path
    @State private var libraryPathOK = FileManager.default.fileExists(atPath: PreferencesStore.shared.libraryRoot.path)
    @State private var assetsPath = PreferencesStore.shared.weAssetsPath ?? (BuiltinAssets.shared.root?.path ?? "")
    @State private var assetsOK = BuiltinAssets.shared.isAvailable

    private var foldersSection: some View {
        Section("资源目录") {
            folderBlock("壁纸库目录", "从这里扫描你导入的壁纸",
                        path: libraryPath, ok: libraryPathOK) {
                if let p = chooseFolder() {
                    libraryPath = p
                    libraryPathOK = FileManager.default.fileExists(atPath: p)
                    PreferencesStore.shared.libraryRoot = URL(fileURLWithPath: p)
                    actions.onLibraryRootChanged()
                }
            }
            folderBlock("Wallpaper Engine 资源目录", "场景壁纸的粒子贴图、着色器从这里读取",
                        path: assetsPath.isEmpty ? "(未找到)" : assetsPath, ok: assetsOK,
                        warning: assetsOK ? nil : "未找到,场景粒子会用程序化替代") {
                if let p = chooseFolder() {
                    assetsPath = p
                    PreferencesStore.shared.weAssetsPath = p
                    BuiltinAssets.shared.resolveRoot()
                    assetsOK = BuiltinAssets.shared.isAvailable
                    actions.onAssetsPathChanged()
                }
            }
        }
    }

    private func folderBlock(_ title: String, _ subtitle: String, path: String, ok: Bool,
                             warning: String? = nil, choose: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ok ? .green : .orange)
                Text(path)
                    .font(.caption.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
                Button("选择…", action: choose)
            }
            if let warning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 关于

    private var aboutSection: some View {
        Section {
            row("Live Wallpaper", "版本 1.0 · 原生 macOS 动态壁纸") {
                Button(role: .destructive) { actions.onQuit() } label: {
                    Label("退出", systemImage: "power")
                }
            }
        }
    }

    // MARK: - helpers

    private func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
