import Foundation

enum WorkshopDownloadBackend: String, CaseIterable {
    case steamKit = "SteamKit 原生下载"
    case windowsSteam = "Windows Steam"
    case steamCMD = "SteamCMD"

    static let preferenceKey = "workshopDownloadBackend"
    static func preferred(in defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: preferenceKey) ?? "") ?? .windowsSteam
    }
}

/// 每个任务在入队时固定下载方式；登录和暂存目录按后端隔离。
final class WorkshopDownloader: ObservableObject {
    static let shared = WorkshopDownloader(backend: .preferred())
    @Published private(set) var backend: WorkshopDownloadBackend
    private let findClient: (URL, String?) -> CrossOverSteamClient.ActiveContext?

    func selectBackend(_ value: WorkshopDownloadBackend) {
        precondition(Thread.isMainThread)
        guard backend != value else { return }
        kitPool.reset()
        backend = value
        UserDefaults.standard.set(value.rawValue, forKey: WorkshopDownloadBackend.preferenceKey)
        if value == .steamCMD {
            prewarm()
        } else {
            keepsConnectionsAlive = false
            connectionTimer?.cancel()
            connectionTimer = nil
            maintainConnections()
        }
    }

    private let stagingDirectoryOverride: URL?
    private let executableOverride: URL?
    private let libraryDirectoryOverride: URL?
    private let accountOverride: String?
    private let loginCacheSource: URL?
    struct Timeouts {
        var login: TimeInterval = 90
        var commandStart: TimeInterval = 60
        var noProgress: TimeInterval = 180
        var retryDelay: TimeInterval = 2
        var connectionCheck: TimeInterval = 15
        var reconnectDelay: TimeInterval = 30
    }
    private let timeouts: Timeouts
    init(backend: WorkshopDownloadBackend = .windowsSteam,
         findClient: @escaping (URL, String?) -> CrossOverSteamClient.ActiveContext? = {
             CrossOverSteamClient.activeContext(for: $0, expectedSteamID64: $1)
         },
         stagingDirectory: URL? = nil, executable: URL? = nil, libraryDirectory: URL? = nil, account: String? = nil,
         timeouts: Timeouts = Timeouts(), loginCacheSource: URL? = nil) {
        self.backend = backend
        self.findClient = findClient
        stagingDirectoryOverride = stagingDirectory
        executableOverride = executable
        libraryDirectoryOverride = libraryDirectory
        self.timeouts = timeouts
        accountOverride = account
        self.loginCacheSource = loginCacheSource ?? (executable == nil
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Steam")
            : nil)
    }
    private let appID = "431960"
    static let simultaneousDownloads = 3
    var maximumConcurrentDownloads: Int { Self.simultaneousDownloads }

    struct Job: Identifiable, Equatable {
        let id: String          // workshop id
        var title: String
        var state: State = .queued
        var startTime: Date?    // 开始下载的时刻(算已用时间)
        var totalBytes: Int64 = 0       // 网页抓的目标大小;完成时被 steamcmd 真实值覆盖
        var attempt = 1
        var elapsed: TimeInterval = 0   // 完成时的真实耗时

        // 仅使用 Steam 自己报告的下载字节和速率；patch 的 24B 文件头不是一个下载块。
        var downloadedBytes: Int64 = 0
        var logTotal: Int64 = 0
        var liveSpeedMBps: Double = 0
        var lastSampleTime: Date?
        var speedSampleTime: Date?
        var phaseStartedAt: Date?
        var phase: Phase = .queued
        var backend: WorkshopDownloadBackend = .windowsSteam
        var kitFraction: Double?
        var needsSubscription = false
        var expectedSteamID64: String?

        enum State: Equatable { case queued, connecting, downloading, done, cancelled, failed(String) }
        enum Phase: Equatable {
            case queued
            case subscribing
            case waitingForSteamClient
            case steamClientDownloading
            case startingDownloader
            case connectingSteam, resolvingWorkshop
            case updatingDownloader
            case waitingForDownloader
            case authenticating
            case preparing
            case transferring
            case installing
            case reconnecting
        }

        /// 完成时的平均速度 MB/s(真实:总字节 ÷ 真实耗时)。
        var avgSpeedMBps: Double {
            guard elapsed > 0.1, totalBytes > 0 else { return 0 }
            return Double(totalBytes) / 1_048_576 / elapsed
        }
        var effectiveTotal: Int64 { state == .done ? totalBytes : (logTotal > 0 ? logTotal : totalBytes) }
        /// Steam 日志没有报告字节进度时使用不确定进度，不从预分配文件或 patch 文件头猜百分比。
        var fraction: Double? {
            if let kitFraction { return min(kitFraction, 0.99) }
            guard downloadedBytes > 0, effectiveTotal > 0 else { return nil }
            return min(0.99, Double(downloadedBytes) / Double(effectiveTotal))
        }
        var sizeMB: Double { Double(effectiveTotal) / 1_048_576 }
        var effectiveDownloadedBytes: Int64 { downloadedBytes }
        var downloadedMB: Double { Double(downloadedBytes) / 1_048_576 }

        /// 首页 hero/卡片使用的短状态，避免准备阶段一律显示“下载中”造成假卡观感。
        var compactStatus: String {
            switch state {
            case .queued:
                return phase == .subscribing ? "正在订阅" : "排队中"
            case .connecting:
                switch phase {
                case .queued: return "排队中"
                case .subscribing: return "正在订阅"
                case .waitingForSteamClient: return "等待 Steam"
                case .steamClientDownloading: return "Steam 下载"
                case .startingDownloader: return "启动服务"
                case .connectingSteam: return "连接 Steam"
                case .resolvingWorkshop: return "获取壁纸清单"
                case .updatingDownloader: return "更新 SteamCMD"
                case .waitingForDownloader: return "等待连接通道"
                case .authenticating: return "Steam 登录"
                case .preparing: return "连接 CDN"
                case .transferring: return "准备传输"
                case .installing: return "安装中"
                case .reconnecting: return "断线重连"
                }
            case .downloading:
                if phase == .installing { return "安装中" }
                return fraction.map { String(format: "%d%%", Int($0 * 100)) } ?? "下载中"
            case .done:
                return "已完成"
            case .cancelled:
                return "已取消"
            case .failed:
                return "失败"
            }
        }
    }

    @Published private(set) var jobs: [Job] = []
    @Published var loginExpired = false   // 检测到账号登录失效 → UI 弹「重新登录」提醒
    @Published private(set) var connectedSessionCount = 0
    @Published private(set) var preparingConnection = false

    private let startupLock = NSLock()
    private let loginQueue = DispatchQueue(label: "workshop.login", qos: .utility)
    private let workerQueue = DispatchQueue(label: "workshop.worker", qos: .utility, attributes: .concurrent)
    // 只在主线程调度；槽位在实际 worker 退出之后释放，终态通知不能提前释放。
    private var runningSlots: [String: Int] = [:]
    private var authenticationInProgress = false
    // 主线程管理；预连接也占用槽位，不能与下载向同一 stdin 同时写命令。
    private var maintainingSlots: Set<Int> = []
    private var connectionTimer: DispatchSourceTimer?
    private var keepsConnectionsAlive = false
    private var connectionFailures = 0
    private var nextConnectionAttempt = Date.distantPast
    private let lock = NSLock()
    private var processes: [String: Process] = [:]   // 进行中的 steamcmd(供取消)
    private var cancelledSet: Set<String> = []        // 已请求取消的 id
    private var discardingIDs: Set<String> = []
    private var stopping = false
    private var authenticating = false
    private var isStopping: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopping
    }
    private var isAuthenticating: Bool {
        lock.lock(); defer { lock.unlock() }
        return authenticating
    }

    /// 交互式登录会话：两步（密码 → Steam Guard / 手机确认）复用同一个活着的 steamcmd 进程，
    /// 避免输验证码时重新经历 40+ 秒冷启动，并支持流式早停与实时状态反馈。
    private final class InteractiveLoginSession {
        let account: String
        let process: Process
        let input: Pipe
        let outputHandle: FileHandle
        let condition = NSCondition()
        var output = Data()
        var terminated = false
        var cancelled = false
        var scanCursor = 0
        init(account: String, process: Process, input: Pipe, outputHandle: FileHandle) {
            self.account = account
            self.process = process
            self.input = input
            self.outputHandle = outputHandle
        }
    }
    private var activeLoginSession: InteractiveLoginSession? // lock 保护
    private struct ClientRoute {
        let context: CrossOverSteamClient.Context
        let processIdentifier: pid_t
        let logBaseline: UInt64
        let initialManifest: CrossOverSteamClient.ManifestItemState
    }

    /// 每个 worker 有独立 HOME、运行目录、输出与进度日志。
    private final class Session {
        let slot: Int
        let group = DispatchGroup()
        let condition = NSCondition()
        private var storedProcess: Process?
        var process: Process? {
            get { condition.lock(); defer { condition.unlock() }; return storedProcess }
            set { condition.lock(); storedProcess = newValue; condition.unlock() }
        }
        var input: Pipe?
        var output = Data()
        var terminated = false
        var generation = UUID()
        private var storedReady = false
        var ready: Bool {
            get { condition.lock(); defer { condition.unlock() }; return storedReady }
            set { condition.lock(); storedReady = newValue; condition.unlock() }
        }
        private var storedAccount: String?
        var account: String? {
            get { condition.lock(); defer { condition.unlock() }; return storedAccount }
            set { condition.lock(); storedAccount = newValue; condition.unlock() }
        }
        var outputHandle: FileHandle?
        var logsReady = false
        var commandID: String?
        var commandGeneration = UUID()
        var logBaseline: UInt64 = 0
        var lastActivityAt: Date?
        var observedBytes: Int64 = 0
        init(slot: Int) { self.slot = slot }
    }
    private var sessions: [String: Session] = [:] // active item -> session，lock 保护
    private var sessionPool: [Int: Session] = [:] // lock 保护
    private var activeRoots: [String: URL] = [:] // lock 保护
    private func retainedRoot(_ id: String) -> URL { stagingRoot.appendingPathComponent("Items/" + id) }
    private func slotContentRoot(_ slot: Int) -> URL { workerRoot(slot).appendingPathComponent("Content") }
    private func candidateRoots(_ id: String) -> [URL] {
        [retainedRoot(id), stagingRoot] + (0..<maximumConcurrentDownloads).map(slotContentRoot)
    }
    private func itemRoot(_ id: String) -> URL {
        lock.lock(); let active = activeRoots[id]; lock.unlock()
        if let active { return active }
        let fm = FileManager.default
        return candidateRoots(id).first { root in
            fm.fileExists(atPath: root.appendingPathComponent("steamapps/workshop/content/\(appID)/\(id)").path) ||
            fm.fileExists(atPath: root.appendingPathComponent("steamapps/workshop/downloads/\(appID)/\(id)").path) ||
            fm.fileExists(atPath: root.appendingPathComponent("steamapps/workshop/downloads/state_\(appID)_\(appID)_\(id).patch").path)
        } ?? retainedRoot(id)
    }
    private func workerRoot(_ slot: Int) -> URL { stagingRoot.appendingPathComponent("Workers/\(slot)") }
    private func workerHome(_ slot: Int) -> URL { workerRoot(slot).appendingPathComponent("home") }

    /// 稳定暂存目录：网络失败后保留 .patch/chunk，重试时 SteamCMD 可以续传。
    /// 旧实现每次 retry 都删 /tmp/lw_dl_<id>，任何断网都会从 0 开始。
    private var stagingRoot: URL {
        if let stagingDirectoryOverride { return stagingDirectoryOverride }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("com.a55555.livewallpaper/SteamWorkshop", isDirectory: true)
    }

    /// steamcmd 可执行路径(brew cask 的 wrapper)。
    private var steamcmdPath: String? {
        if let executableOverride { return executableOverride.path }
        let candidates = ["/opt/homebrew/bin/steamcmd", "/usr/local/bin/steamcmd"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    var isSteamCMDAvailable: Bool { steamcmdPath != nil }

    var isSelectedBackendAvailable: Bool {
        if backend == .steamKit { return kitAvailable }
        if backend == .steamCMD { return isSteamCMDAvailable }
        return findClient(libraryDirectoryOverride ?? PreferencesStore.shared.libraryRoot,
                          SteamWebSession.shared.steamID64) != nil
    }

    var unavailableMessage: String {
        if backend == .steamKit { return "缺少 SteamKit 下载组件，请重新安装 LiveWallpaper" }
        return backend == .windowsSteam
            ? "请在 CrossOver 启动 Windows Steam，登录与 Steam 社区相同的账号。也可在设置中手动选择 SteamCMD。"
            : "请安装 SteamCMD，或在设置中选择 Windows Steam。"
    }

    /// Homebrew 的 steamcmd 是两层 shell wrapper。直接运行最终二进制，取消时 SIGTERM 才会
    /// 真正送到下载进程，而不是只杀掉外层脚本后留下继续耗带宽的孙进程。
    private var steamcmdBinary: URL? {
        if let executableOverride { return executableOverride }
        guard let wrapper = steamcmdPath else { return nil }
        return Self.resolveSteamCMDBinary(wrapper: URL(fileURLWithPath: wrapper))
    }

    static func resolveSteamCMDBinary(wrapper: URL, fileManager: FileManager = .default) -> URL {
        let resolved = wrapper.resolvingSymlinksInPath()
        let directory = resolved.deletingLastPathComponent()
        // 新版 cask 把 wrapper 放在 .homebrew-command-wrappers/ 中，与 MacOS/ 同级。
        let candidates = [
            directory.appendingPathComponent("MacOS/steamcmd"),
            directory.deletingLastPathComponent().appendingPathComponent("MacOS/steamcmd"),
        ]
        if let binary = candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) }) {
            return binary
        }
        return resolved
    }

    private func makeSteamCMDProcess(arguments: [String], executable override: URL? = nil, home: URL? = nil) -> Process? {
        guard let executable = override ?? steamcmdBinary else { return nil }
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        if let home { env["HOME"] = home.path }

        // 直接运行 Homebrew Cask 内的最终二进制时，补回 steamcmd.sh 设置的动态库环境。
        if executable.lastPathComponent == "steamcmd",
           executable.deletingLastPathComponent().lastPathComponent == "MacOS" {
            let root = executable.deletingLastPathComponent().path
            env["DYLD_LIBRARY_PATH"] = [root, env["DYLD_LIBRARY_PATH"]]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
            env["DYLD_FRAMEWORK_PATH"] = [root, env["DYLD_FRAMEWORK_PATH"]]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
            p.currentDirectoryURL = executable.deletingLastPathComponent()
        }
        p.environment = env
        return p
    }

    /// 未完成(排队/连接/下载中)的任务数,供工具栏角标显示。
    var activeCount: Int { jobs.filter { $0.state == .connecting || $0.state == .downloading }.count }
    var transferringCount: Int { jobs.filter { $0.state == .downloading && $0.phase != .installing }.count }
    var preparingCount: Int { jobs.filter { $0.state == .connecting || $0.phase == .installing }.count }
    var queuedCount: Int { jobs.filter { $0.state == .queued }.count }

    var pendingCount: Int {
        jobs.filter { switch $0.state { case .queued, .connecting, .downloading: return true; default: return false } }.count
    }

    /// 终止 steamcmd。⚠ `Process.terminate()` 只把 SIGTERM 发给**直接子进程**,而 Homebrew 的
    /// `/opt/homebrew/bin/steamcmd` 是 shell wrapper,`steamcmd.sh` 末行用 `$DEBUGGER "$STEAMEXE" "$@"`
    /// (**没有 exec**)把真正的 steamcmd 当孙进程跑 → SIGTERM 只到脚本,真正在下载的进程既不退出也不
    /// 放开管道写端。这里先 SIGTERM 给进程组(子进程默认与我们同组时 kill(-pid) 会误伤自己,故只在
    /// 确认它自成一组时才用),再对直接子进程升级 SIGKILL 兜底。
    private static func killProcessTree(_ p: Process, graceTimeout: TimeInterval = 3) {
        guard p.isRunning else { return }
        let pid = p.processIdentifier
        guard pid > 0 else { return }
        // 若子进程自成进程组(pgid == pid),可以安全地整组终止,覆盖孙进程。
        let pgid = getpgid(pid)
        if pgid == pid { kill(-pid, SIGTERM) } else { p.terminate() }
        // 宽限后升级 SIGKILL(整组优先)。
        _ = waitExit(p, timeout: graceTimeout)
        if p.isRunning {
            if pgid == pid { kill(-pid, SIGKILL) } else { kill(pid, SIGKILL) }
        }
    }

    /// 有限等待进程退出(轮询 isRunning)。返回是否已退出。
    /// 不用 `waitUntilExit()`:它无限阻塞,而 brew wrapper 在等不肯退的孙进程时永远不返回
    /// (见 killProcessTree 注释)——收尾路径必须保证有界,状态机才一定能走到终态。
    private static func waitExit(_ p: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    /// 加入下载队列。`waitForSubscription` 用于首页直下：先立刻显示“正在订阅”，订阅事务
    /// 完成后再由 `beginReservedDownload` 放行，避免先启动 SteamCMD 再与 Steam Client 抢文件。
    func enqueue(
        id: String,
        title: String,
        sizeBytes: Int64 = 0,
        backend override: WorkshopDownloadBackend? = nil,
        expectedSteamID64: String? = nil,
        waitForSubscription: Bool = false
    ) {
        guard WallpaperUninstallPolicy.isSteamWorkshopID(id) else {
            Log.write("WorkshopDownloader: 拒绝无效工坊 ID '\(id)'")
            return
        }
        DispatchQueue.main.async {
            let selected = override ?? self.backend
            if self.libraryDirectoryOverride == nil { SteamSubscriptionRegistry.skipAutomaticDownload(false, id: id) }
            // 复用历史记录，正在下载的同一条目不重复入队。
            if let i = self.jobs.firstIndex(where: { $0.id == id }) {
                switch self.jobs[i].state {
                case .done:
                    // Steam may have removed the files since this history entry finished.
                    let root = self.libraryDirectoryOverride ?? PreferencesStore.shared.libraryRoot
                    guard !LocalWallpaperProbe.isReady(at: root.appendingPathComponent(id)) else { return }
                    fallthrough
                case .failed, .cancelled:
                    self.retryLocked(index: i, waitForSubscription: waitForSubscription,
                                     backend: selected, expectedSteamID64: expectedSteamID64)
                default:
                    break   // 正在排队或传输，复用现有任务。
                }
                return
            }
            var job = Job(id: id, title: title, totalBytes: sizeBytes)
            job.backend = selected
            job.needsSubscription = waitForSubscription
            job.expectedSteamID64 = expectedSteamID64
            if waitForSubscription { job.phase = .subscribing }
            self.jobs.append(job)
            self.pump()
        }
    }

    func beginReservedDownload(id: String, expectedSteamID64: String?, error: String? = nil) {
        DispatchQueue.main.async {
            guard let i = self.jobs.firstIndex(where: { $0.id == id }),
                  self.jobs[i].state == .queued, self.jobs[i].phase == .subscribing else { return }
            if let error {
                self.jobs[i].state = .failed(error)
            } else {
                self.jobs[i].needsSubscription = false
                self.jobs[i].expectedSteamID64 = expectedSteamID64
                self.jobs[i].phase = .queued
            }
            self.pump()
        }
    }

    /// 应用运行期间保留三个登录会话。SteamCMD 自身维护网络心跳；这里修复退出/掉线的空闲槽位。
    func prewarm() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.prewarm() }
            return
        }
        guard !isStopping, backend == .steamCMD else { return }
        keepsConnectionsAlive = true
        if connectionTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + timeouts.connectionCheck,
                           repeating: timeouts.connectionCheck)
            timer.setEventHandler { [weak self] in self?.maintainConnections() }
            connectionTimer = timer
            timer.resume()
        }
        maintainConnections()
    }

    private var wantedAccount: String { accountOverride ?? PreferencesStore.shared.steamAccount ?? "anonymous" }

    private func sessionIsUsable(_ session: Session) -> Bool {
        session.ready && session.account == wantedAccount && !sessionDidTerminate(session) &&
            !Self.outputShowsSessionDisconnect(sessionSnapshot(session))
    }

    private func refreshConnectionStatus() {
        precondition(Thread.isMainThread)
        lock.lock(); let sessions = Array(sessionPool.values); lock.unlock()
        let count = sessions.filter(sessionIsUsable).count
        let preparing = !maintainingSlots.isEmpty
        if connectedSessionCount != count { connectedSessionCount = count }
        if preparingConnection != preparing { preparingConnection = preparing }
    }

    private func pooledSession(_ slot: Int) -> Session {
        precondition(Thread.isMainThread)
        lock.lock()
        if let session = sessionPool[slot] {
            lock.unlock()
            return session
        }
        let session = Session(slot: slot)
        sessionPool[slot] = session
        lock.unlock()
        return session
    }

    private func maintainConnections() {
        precondition(Thread.isMainThread)
        guard !isStopping else { return }
        refreshConnectionStatus()
        if backend != .steamCMD {
            // 手动下载结束或切回 Windows Steam 后释放空闲进程，不打断在途任务。
            for slot in 0..<maximumConcurrentDownloads where !runningSlots.values.contains(slot)
                && !maintainingSlots.contains(slot) {
                lock.lock()
                let session = sessionPool[slot]
                lock.unlock()
                guard let session, session.process != nil else { continue }
                maintainingSlots.insert(slot)
                session.group.enter()
                workerQueue.async {
                    self.shutdownSession(session, graceful: true)
                    session.group.leave()
                    DispatchQueue.main.async {
                        self.maintainingSlots.remove(slot)
                        self.pump()
                        self.maintainConnections()
                    }
                }
            }
            return
        }
        guard keepsConnectionsAlive, !authenticationInProgress, !loginExpired, isSteamCMDAvailable,
              maintainingSlots.isEmpty, Date() >= nextConnectionAttempt else { return }
        // 用户排队的下载优先；一次只预连接一个槽位，避免后台登录挤占初始化通道。
        guard !jobs.contains(where: { $0.state == .queued && $0.phase != .subscribing }) else { return }
        lock.lock(); let poolSnapshot = sessionPool; lock.unlock()
        guard let slot = (0..<maximumConcurrentDownloads).first(where: {
            !runningSlots.values.contains($0) && !(poolSnapshot[$0].map(sessionIsUsable) ?? false)
        }) else { return }
        let session = pooledSession(slot)
        maintainingSlots.insert(slot)
        refreshConnectionStatus()
        session.group.enter()
        workerQueue.async {
            let result = self.ensureSessionReady(for: nil, session: session)
            session.group.leave()
            DispatchQueue.main.async {
                self.maintainingSlots.remove(slot)
                guard !self.isStopping else { return }
                switch result {
                case .success:
                    self.connectionFailures = 0
                    self.nextConnectionAttempt = .distantPast
                    Log.write("WorkshopDownloader: 常驻槽位 \(slot) 已连接")
                case .failure(let reason, _):
                    if !self.authenticationInProgress && !self.isAuthenticating {
                        self.connectionFailures += 1
                        let delay = min(300, self.timeouts.reconnectDelay * pow(2, Double(min(self.connectionFailures - 1, 4))))
                        self.nextConnectionAttempt = Date().addingTimeInterval(delay)
                        Log.write("WorkshopDownloader: 常驻槽位 \(slot) 连接失败，\(Int(delay)) 秒后重试 — \(reason)")
                    }
                }
                self.refreshConnectionStatus()
                self.pump()
                self.maintainConnections()
            }
        }
    }

    func shutdown() {
        kitPool.reset()
        lock.lock(); stopping = true; authenticating = false
        let active = Array(sessionPool.values)
        let runningProcesses = Array(processes.values)
        let loginSession = activeLoginSession
        activeLoginSession = nil
        lock.unlock()
        if let loginSession { teardownLoginSession(loginSession, sendQuit: false) }
        let stopTimers = {
            self.connectionTimer?.cancel()
            self.connectionTimer = nil
            self.stopLogPolling()
            self.connectedSessionCount = 0
            self.preparingConnection = false
        }
        if Thread.isMainThread { stopTimers() }
        else { DispatchQueue.main.async(execute: stopTimers) }
        var seen = Set<ObjectIdentifier>()
        var toTerminate: [Process] = []
        for p in runningProcesses + active.compactMap(\.process) where p.isRunning {
            if seen.insert(ObjectIdentifier(p)).inserted { toTerminate.append(p) }
        }
        for p in toTerminate { Self.killProcessTree(p, graceTimeout: 1.5) }
        let deadline = DispatchTime.now() + .seconds(5)
        for session in active {
            if session.group.wait(timeout: deadline) == .success {
                shutdownSession(session, graceful: false)
            } else if let p = session.process, p.isRunning {
                Self.killProcessTree(p, graceTimeout: 0.5)
            }
        }
    }

    /// 独立运行时只复制一次；各下载不能一起写 Homebrew 的 package/config 或默认 Steam 日志。
    private func prepareWorker(_ session: Session) throws -> URL {
        let fm = FileManager.default
        guard let binary = steamcmdBinary else { throw CocoaError(.fileNoSuchFile) }
        let root = workerRoot(session.slot)
        let home = workerHome(session.slot)
        try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let runtime = root.appendingPathComponent("MacOS")
        var executable = binary
        if executableOverride == nil {
            let source = binary.deletingLastPathComponent()
            let version = "\(source.path)|\((try? fm.attributesOfItem(atPath: binary.path)[.modificationDate]) ?? "")"
            let marker = root.appendingPathComponent("runtime-version")
            if (try? String(contentsOf: marker, encoding: .utf8)) != version {
                try? fm.removeItem(at: runtime)
                try fm.copyItem(at: source, to: runtime)
                try version.write(to: marker, atomically: true, encoding: .utf8)
            }
            executable = runtime.appendingPathComponent("steamcmd")
        }
        if let sourceSteam = loginCacheSource {
            // 沿用用户已授权的缓存凭据，不保存密码，不让 worker 修改用户的 Steam 配置。
            let targetSteam = home.appendingPathComponent("Library/Application Support/Steam")
            try fm.createDirectory(at: targetSteam.appendingPathComponent("config"), withIntermediateDirectories: true)
            // SteamAPI 在 HOME 下查找 macOS 的 IPC helper。缺少入口时会初始化失败，
            // 即使账号缓存完全正确也永远等不到登录；只复用系统助手，配置/日志仍独立。
            for name in ["Steam.AppBundle", "com.valvesoftware.steam.ipctool.plist"] {
                let from = sourceSteam.appendingPathComponent(name), to = targetSteam.appendingPathComponent(name)
                if fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) {
                    try fm.createSymbolicLink(at: to, withDestinationURL: from)
                }
            }
            try Self.seedLoginCache(from: sourceSteam, to: targetSteam)
        }
        let contentRoot = slotContentRoot(session.slot)
        try fm.createDirectory(at: contentRoot, withIntermediateDirectories: true)
        try WorkshopInstallCache.repairManifest(in: contentRoot, appID: appID)
        return executable
    }

    /// SteamCMD refreshes login state inside its isolated home. An ordinary launch
    /// must preserve that state. Only replace it after Steam rejects that copy.
    @discardableResult
    static func seedLoginCache(from source: URL, to target: URL, replacingRejected: Bool = false) throws -> Bool {
        let fm = FileManager.default
        var changed = false
        for name in ["config/config.vdf", "config/loginusers.vdf", "registry.vdf"] {
            let from = source.appendingPathComponent(name)
            let to = target.appendingPathComponent(name)
            guard fm.fileExists(atPath: from.path) else { continue }
            let exists = fm.fileExists(atPath: to.path)
            if exists && (!replacingRejected || fm.contentsEqual(atPath: from.path, andPath: to.path)) { continue }
            let directory = to.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let pending = directory.appendingPathComponent(".login-" + UUID().uuidString)
            defer { try? fm.removeItem(at: pending) }
            try fm.copyItem(at: from, to: pending)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
            if exists {
                _ = try fm.replaceItemAt(to, withItemAt: pending, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: pending, to: to)
            }
            changed = true
        }
        return changed
    }

    private func prepareItem(_ id: String, in session: Session) throws {
        let fm = FileManager.default
        let targetRoot = slotContentRoot(session.slot)
        for source in candidateRoots(id) where source != targetRoot {
            // A committed directory is Steam's source for future delta updates in its own slot.
            // Only the legacy locations and per-item backup are safe to move wholesale.
            let kinds = source == stagingRoot || source == retainedRoot(id) ? ["content", "downloads"] : ["downloads"]
            for kind in kinds {
                let relative = "steamapps/workshop/\(kind)/\(appID)/\(id)"
                let old = source.appendingPathComponent(relative), new = targetRoot.appendingPathComponent(relative)
                if fm.fileExists(atPath: old.path) {
                    guard !fm.fileExists(atPath: new.path) else { continue } // 不覆盖可续传数据
                    try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: old, to: new)
                }
            }
            let folder = source.appendingPathComponent("steamapps/workshop/downloads")
            if let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasSuffix("_\(id).patch") {
                    let destination = targetRoot.appendingPathComponent("steamapps/workshop/downloads/" + file.lastPathComponent)
                    if !fm.fileExists(atPath: destination.path) {
                        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.moveItem(at: file, to: destination)
                    }
                }
            }
        }
    }

    private func removeStagedItem(_ id: String) {
        let fm = FileManager.default
        for root in candidateRoots(id) {
            for kind in ["content", "downloads"] {
                try? fm.removeItem(at: root.appendingPathComponent("steamapps/workshop/\(kind)/\(appID)/\(id)"))
            }
        }
        removePatchFiles(forID: id)
        try? fm.removeItem(at: stagingRoot.appendingPathComponent("SteamKit/Items/" + id))
        try? fm.removeItem(at: retainedRoot(id)) // 只有 Items/<id> 可整体删除；不能删除共享槽位目录
    }

    /// 异步补上网页抓到的目标大小(仅用于进度百分比估算)。下载已先行开始,**不需等它**。
    func updateSize(id: String, bytes: Int64) {
        guard bytes > 0 else { return }
        DispatchQueue.main.async {
            if let i = self.jobs.firstIndex(where: { $0.id == id }), self.jobs[i].totalBytes == 0 {
                self.jobs[i].totalBytes = bytes
            }
        }
    }

    private enum SessionReadyResult {
        case success
        case failure(String, credentialsRejected: Bool = false)
    }

    /// workerQueue 专用；nil 表示后台预连接，不创建下载条目或安装任何内容。
    private func ensureSessionReady(for id: String?, session: Session) -> SessionReadyResult {
        let wantedAccount = self.wantedAccount
        func cancelled() -> Bool { isStopping || (id == nil && isAuthenticating) || id.map(isCancelled) == true }
        func phase(_ value: Job.Phase) { if let id { setPhase(id, value, state: .connecting) } }
        if cancelled() { return .failure("用户取消下载") }
        if sessionIsUsable(session) {
            Log.write("WorkshopDownloader \(id ?? "预连接"): 复用槽位 \(session.slot) 的已登录会话")
            return .success
        }
        phase(.waitingForDownloader)
        while !startupLock.try() {
            if cancelled() { return .failure("用户取消下载") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        defer { startupLock.unlock() }
        if cancelled() { return .failure("下载已取消或服务正在退出") }
        shutdownSession(session, graceful: true)

        do {
            if let id { try FileManager.default.createDirectory(at: itemRoot(id), withIntermediateDirectories: true) }
        } catch {
            return .failure("无法创建下载暂存目录：\(error.localizedDescription)")
        }
        let executable: URL
        do { executable = try prepareWorker(session) }
        catch { return .failure("无法准备独立下载服务：\(error.localizedDescription)") }
        if cancelled() { return .failure("用户取消下载") }
        func launch() -> SessionReadyResult {
            launchSteamCMD(executable, account: wantedAccount, id: id, session: session, allowUpdateRelaunch: true)
        }
        var result = launch()
        if case .failure(_, true) = result, wantedAccount != "anonymous", let loginCacheSource, !cancelled() {
            let target = workerHome(session.slot).appendingPathComponent("Library/Application Support/Steam")
            do {
                let refreshed = try Self.seedLoginCache(from: loginCacheSource, to: target,
                                                        replacingRejected: true)
                if refreshed { result = launch() }
            } catch {
                return .failure("无法恢复 SteamCMD 登录缓存：\(error.localizedDescription)")
            }
        }
        if case .failure(_, true) = result { reportCredentialRejection(for: wantedAccount) }
        return result
    }

    private func reportCredentialRejection(for account: String) {
        DispatchQueue.main.async {
            self.lock.lock(); let active = Array(self.sessionPool.values); self.lock.unlock()
            guard account != "anonymous", self.wantedAccount == account,
                  !active.contains(where: self.sessionIsUsable) else { return }
            self.loginExpired = true
        }
    }

    private func launchSteamCMD(_ executable: URL, account wantedAccount: String, id: String?,
                                session: Session, allowUpdateRelaunch: Bool) -> SessionReadyResult {
        if isStopping || (id == nil && isAuthenticating) || id.map(isCancelled) == true { return .failure("用户取消下载") }
        if let id { setPhase(id, .authenticating, state: .connecting) }
        let log = workerHome(session.slot).appendingPathComponent("Library/Application Support/Steam/logs/bootstrap_log.txt")
        var update = SteamBootstrapUpdate(log: log, start: Date(), idleWindow: timeouts.login)
        guard let p = makeSteamCMDProcess(arguments: [
            "+force_install_dir", slotContentRoot(session.slot).path,
            "+login", wantedAccount
        ], executable: executable, home: workerHome(session.slot)) else {
            return .failure("未安装 SteamCMD")
        }

        let input = Pipe()
        let output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = output

        session.condition.lock()
        session.output.removeAll(keepingCapacity: true)
        session.terminated = false
        let generation = UUID()
        session.generation = generation
        session.condition.unlock()

        let outputHandle = output.fileHandleForReading
        session.outputHandle = outputHandle
        outputHandle.readabilityHandler = { handle in
            let data = handle.availableData
            session.condition.lock()
            guard session.generation == generation else {
                session.condition.unlock()
                handle.readabilityHandler = nil
                return
            }
            if data.isEmpty {
                handle.readabilityHandler = nil
                session.terminated = true
            } else {
                session.output.append(data)
                if session.output.count > 262_144 { session.output.removeFirst(session.output.count - 262_144) }
            }
            session.condition.broadcast()
            session.condition.unlock()
        }
        p.terminationHandler = { _ in
            session.condition.lock()
            guard session.generation == generation else {
                session.condition.unlock()
                return
            }
            session.terminated = true
            session.condition.broadcast()
            session.condition.unlock()
        }

        do {
            try p.run()
        } catch {
            outputHandle.readabilityHandler = nil
            return .failure("SteamCMD 启动失败：\(error.localizedDescription)")
        }
        session.process = p
        session.input = input
        session.account = wantedAccount
        session.ready = false
        // 启动/登录同样属于任务，取消时必须能终止它，而不是等满 90 秒。
        if let id { setProcess(id, p) }
        defer { if let id { setProcess(id, nil) } }

        while true {
            let wasUpdating = update.updating
            update.poll(now: Date())
            if !wasUpdating, update.updating, let id {
                setPhase(id, .updatingDownloader, state: .connecting)
            }
            if isStopping || (id == nil && isAuthenticating) {
                shutdownSession(session, graceful: false)
                return .failure(isStopping ? "下载服务正在退出" : "正在重新登录 SteamCMD")
            }
            if id.map(isCancelled) == true {
                shutdownSession(session, graceful: false)
                return .failure("用户取消下载")
            }
            let snapshot = sessionSnapshot(session)
            if Self.outputShowsLoginSuccess(snapshot), !Self.outputShowsSessionDisconnect(snapshot) {
                session.ready = true
                DispatchQueue.main.async { self.loginExpired = false; self.refreshConnectionStatus() }
                return .success
            }
            if Self.outputShowsRateLimit(snapshot) {
                shutdownSession(session, graceful: false)
                return .failure(Self.rateLimitMessage)
            }
            if Self.outputShowsConnectionFailure(snapshot) {
                shutdownSession(session, graceful: false)
                return .failure("连接 Steam/CDN 失败，请检查网络或代理后重试")
            }
            if Self.outputShowsAuthenticationFailure(snapshot) {
                shutdownSession(session, graceful: false)
                return .failure(wantedAccount == "anonymous" ? "匿名 Steam 会话登录失败" : "SteamCMD 需要重新登录",
                                credentialsRejected: true)
            }
            if Self.outputShowsUnspecifiedLoginFailure(snapshot) {
                shutdownSession(session, graceful: false)
                return .failure("SteamCMD 未能登录，将重新连接")
            }
            if sessionDidTerminate(session) {
                // EOF may arrive just before Foundation observes the process exit.
                let exited = Self.waitExit(p, timeout: 0.3)
                update.poll(now: Date())
                if allowUpdateRelaunch, exited, p.terminationReason == .exit,
                   update.needsRelaunch(afterExit: p.terminationStatus) {
                    shutdownSession(session, graceful: false)
                    Log.write("WorkshopDownloader: SteamCMD 已完成自更新，继续登录")
                    return launchSteamCMD(executable, account: wantedAccount, id: id,
                                          session: session, allowUpdateRelaunch: false)
                }
                let suffix = String(snapshot.suffix(500))
                shutdownSession(session, graceful: false)
                return .failure("SteamCMD 初始化时退出\(suffix.isEmpty ? "" : "：\(suffix)")")
            }
            guard Date() < update.deadline else { break }
            waitForSessionOutput(session, until: min(update.deadline, Date().addingTimeInterval(0.25)))
        }
        shutdownSession(session, graceful: false)
        return .failure(update.updating ? "SteamCMD 更新超时，请检查网络或代理设置" : "SteamCMD 登录超时，请检查网络或代理设置")
    }

    private static func outputShowsLoginSuccess(_ output: String) -> Bool {
        output.contains("Waiting for user info...OK") || output.contains("Logged in OK")
    }

    static func outputShowsAuthenticationFailure(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("Invalid Password") ||
        output.localizedCaseInsensitiveContains("Steam Guard") ||
        output.localizedCaseInsensitiveContains("two-factor") ||
        output.localizedCaseInsensitiveContains("password:") ||
        output.localizedCaseInsensitiveContains("Cached credentials not found")
    }

    private static let rateLimitMessage = "Steam 登录请求过于频繁，请稍后重试"

    private static func outputShowsRateLimit(_ output: String) -> Bool {
        output == rateLimitMessage || output.localizedCaseInsensitiveContains("Rate Limit") ||
        output.localizedCaseInsensitiveContains("RateLimitExceeded")
    }

    private static func outputShowsUnspecifiedLoginFailure(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("FAILED login") || output.localizedCaseInsensitiveContains("Login Failure")
    }

    static func outputShowsConnectionFailure(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("No Connection") ||
        output.localizedCaseInsensitiveContains("Failed to get list of download sources") ||
        output.localizedCaseInsensitiveContains("ERROR (Timeout)")
    }

    static func outputShowsSessionDisconnect(_ output: String) -> Bool {
        let text = output.lowercased()
        let connected = ["waiting for user info...ok", "logged in ok"]
            .compactMap { text.range(of: $0, options: .backwards)?.upperBound }.max() ?? text.startIndex
        let recent = String(text[connected...])
        return outputShowsAuthenticationFailure(recent) || outputShowsConnectionFailure(recent) ||
            outputShowsRateLimit(recent) || outputShowsUnspecifiedLoginFailure(recent) ||
            ["logged off", "logged out", "not logged on", "not logged in", "disconnected from steam"]
                .contains(where: recent.contains)
    }

    private func resetSessionOutput(_ session: Session) {
        session.condition.lock()
        session.output.removeAll(keepingCapacity: true)
        session.condition.unlock()
    }

    private func sessionSnapshot(_ session: Session) -> String {
        session.condition.lock()
        let data = session.output
        session.condition.unlock()
        return String(decoding: data, as: UTF8.self)
    }

    private func sessionDidTerminate(_ session: Session) -> Bool {
        session.condition.lock()
        let terminated = session.terminated
        session.condition.unlock()
        return terminated || session.process?.isRunning != true
    }

    private func waitForSessionOutput(_ session: Session, until deadline: Date) {
        session.condition.lock()
        _ = session.condition.wait(until: deadline)
        session.condition.unlock()
    }

    /// workerQueue 专用。graceful 用于正常退出；取消/超时必须直接终止当前下载。
    private func shutdownSession(_ session: Session, graceful: Bool) {
        guard let p = session.process else {
            session.ready = false
            session.account = nil
            session.input = nil
            return
        }
        if p.isRunning, graceful, let input = session.input,
           let data = "quit\n".data(using: .utf8) {
            try? input.fileHandleForWriting.write(contentsOf: data)
            _ = Self.waitExit(p, timeout: 2)
        }
        if p.isRunning { Self.killProcessTree(p) }
        session.input?.fileHandleForWriting.closeFile()
        session.input = nil
        session.outputHandle?.readabilityHandler = nil
        session.outputHandle = nil
        p.terminationHandler = nil
        session.process = nil
        session.ready = false
        session.account = nil
        session.condition.lock()
        session.generation = UUID()
        session.terminated = true
        session.condition.broadcast()
        session.condition.unlock()
    }

    /// 在 main 线程调:把空闲并发槽位填上排队任务。
    private func pump() {
        guard !isStopping else { return }
        guard !authenticationInProgress else { return }
        lock.lock(); let poolSnapshot = sessionPool; lock.unlock()
        var freeSlots = (0..<maximumConcurrentDownloads).filter {
            !runningSlots.values.contains($0) && !maintainingSlots.contains($0)
        }.sorted {
            let lhs = poolSnapshot[$0].map(sessionIsUsable) ?? false
            let rhs = poolSnapshot[$1].map(sessionIsUsable) ?? false
            return lhs == rhs ? $0 < $1 : lhs
        }
        for i in jobs.indices {
            guard !freeSlots.isEmpty else { break }
            let id = jobs[i].id
            lock.lock(); let discarding = discardingIDs.contains(id); lock.unlock()
            if jobs[i].state == .queued, jobs[i].phase != .subscribing, !discarding, runningSlots[id] == nil {
                // During background login a second cold slot cannot initialize until the first
                // releases startupLock. Leave the job queued so that first session can take it.
                if !maintainingSlots.isEmpty, jobs[i].backend == .steamCMD,
                   poolSnapshot[freeSlots[0]].map(sessionIsUsable) != true {
                    continue
                }
                if jobs[i].backend == .steamKit {
                    // Only one interactive scan at a time. Signed-in jobs use distinct login IDs.
                    guard !kitSigningIn, kitAccount != nil || kitSlots.isEmpty else { continue }
                    kitSlots.insert(id)
                }
                let slot = freeSlots.removeFirst()
                let session = pooledSession(slot)
                lock.lock(); activeRoots[id] = slotContentRoot(slot); lock.unlock()
                session.condition.lock(); session.logsReady = false; session.commandID = nil; session.condition.unlock()
                runningSlots[id] = session.slot
                session.group.enter()
                lock.lock(); sessions[id] = session; lock.unlock()
                jobs[i].state = .connecting
                let job = jobs[i]
                jobs[i].phase = job.backend == .windowsSteam ? .waitingForSteamClient : (job.backend == .steamKit ? .connectingSteam : .startingDownloader)
                jobs[i].startTime = Date()
                workerQueue.async {
                    switch job.backend {
                    case .steamKit: self.downloadWithSteamKit(job)
                    case .windowsSteam: self.downloadWithSteam(job)
                    case .steamCMD: self.download(id: id, session: session)
                    }
                    // 成功后保留登录与 CDN 连接；取消和真正超时已在命令处理路径中关闭。
                    self.lock.lock(); self.sessions.removeValue(forKey: id); self.activeRoots.removeValue(forKey: id); self.lock.unlock()
                    session.group.leave()
                    DispatchQueue.main.async {
                        self.kitSlots.remove(id)
                        self.runningSlots.removeValue(forKey: id)
                        self.refreshConnectionStatus()
                        self.pump()
                        self.maintainConnections()
                    }
                }
            }
        }
        ensureLogPolling()   // 有活跃任务就开始抓 content_log 的真实进度
    }

    private let scanPanel = SteamKitLoginPanel()
    private let loginJobID = "steamkit-login"
    @Published private(set) var kitSigningIn = false
    @Published private(set) var kitStatus = ""
    @Published private var kitSlots = Set<String>()
    private var kitPendingName: String?
    var kitBusy: Bool { kitSigningIn || !kitSlots.isEmpty }
    var kitAvailable: Bool { executableOverride != nil || SteamKitDownload.executable != nil }
    private var kitAccount: String? {
        let value = accountOverride ?? UserDefaults.standard.string(forKey: SteamKitDownload.accountKey)
        return value.flatMap { SteamKitDownload.validName($0) ? $0 : nil }
    }

    private let kitPool = SteamKitDownload.WorkerPool()

    /// Explicit resumption after a restart; never subscribe or replace installed content.
    func resumeSteamKit(id: String) {
        guard backend == .steamKit, WallpaperUninstallPolicy.isSteamWorkshopID(id),
              FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent("SteamKit/Items/" + id).path),
              !LocalWallpaperProbe.isReady(at: (libraryDirectoryOverride ?? PreferencesStore.shared.libraryRoot).appendingPathComponent(id))
        else { return }
        enqueue(id: id, title: "Steam Workshop · " + id, backend: .steamKit)
    }

    func prewarmSteamKit() {
        guard backend == .steamKit, !isStopping, !kitBusy, let account = kitAccount,
              let executable = executableOverride ?? SteamKitDownload.executable else { return }
        kitPool.prewarm(executable: executable, account: account,
                        root: stagingRoot.appendingPathComponent("SteamKit/Items"),
                        profile: stagingDirectoryOverride?.appendingPathComponent("Profile") ?? SteamKitDownload.home)
    }

    func connectSteamKit() {
        precondition(Thread.isMainThread)
        guard !kitBusy, !isStopping, kitAvailable else { return }
        kitPool.reset()
        kitSigningIn = true
        kitStatus = "正在向 Steam 请求登录二维码…"
        let id = loginJobID
        let dir = stagingRoot.appendingPathComponent("SteamKit/Login-\(UUID().uuidString)")
        DispatchQueue.global(qos: .userInitiated).async {
            var message = ""
            do { try self.runSteamKit(job: nil, directory: dir, account: nil) }
            catch { message = self.isCancelled(id) ? "已取消扫码" : error.localizedDescription }
            self.clearTracking(id)
            try? FileManager.default.removeItem(at: dir)
            let result = message
            DispatchQueue.main.async {
                self.scanPanel.close()
                self.kitPendingName = nil
                self.kitSigningIn = false
                if result.isEmpty { self.prewarmSteamKit() }
                if !result.isEmpty {
                    self.kitStatus = result
                    Log.write("SteamKit: 扫码登录未完成")
                }
                self.pump()
            }
        }
    }

    func cancelSteamKitLogin() {
        if kitSigningIn {
            lock.lock(); cancelledSet.insert(loginJobID); lock.unlock()
        }
    }

    private func runSteamKit(job: Job?, directory: URL, account: String?) throws {
        guard let tool = executableOverride ?? SteamKitDownload.executable else {
            throw SteamKitDownload.Failure("缺少原生下载组件，请重新安装 LiveWallpaper")
        }
        let id = job?.id ?? loginJobID
        let profile = stagingDirectoryOverride?.appendingPathComponent("Profile") ?? SteamKitDownload.home
        func receive(_ event: SteamKitDownload.Event) {
            switch event {
            case .connecting, .authenticating, .reconnecting, .resolving:
                if job != nil {
                    let phase: Job.Phase = event == .connecting ? .connectingSteam :
                        event == .authenticating ? .authenticating : event == .reconnecting ? .reconnecting : .resolvingWorkshop
                    self.setPhase(id, phase, state: .connecting)
                }
            case .qr(let matrix):
                if job != nil { self.setPhase(id, .authenticating, state: .connecting) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isCancelled(id) else { return }
                    self.kitStatus = "请使用 Steam 手机应用扫码"
                    self.scanPanel.show(matrix) { [weak self] in
                        guard let self else { return }
                        self.scanPanel.close()
                        if job == nil { self.cancelSteamKitLogin() } else { self.requestCancel(id: id) }
                    }
                }
            case .account(let name):
                DispatchQueue.main.async { self.kitPendingName = name }
            case .connected:
                if self.stagingDirectoryOverride == nil { Log.write("SteamKit: Steam 已确认登录") }
                if job != nil { self.setPhase(id, .resolvingWorkshop, state: .connecting) }
                DispatchQueue.main.async {
                    if account == nil {
                        let entered = self.scanPanel.close()
                        let name = self.kitPendingName ?? entered
                        self.kitPendingName = nil
                        if self.stagingDirectoryOverride == nil {
                            UserDefaults.standard.set(SteamKitDownload.validName(name) ? name : "", forKey: SteamKitDownload.accountKey)
                        }
                        self.kitStatus = SteamKitDownload.validName(name) ? "已登录，可直接下载" : "扫码成功。请填写 Steam 登录名以复用授权"
                    } else { self.kitStatus = "已连接 Steam" }
                }
            case .expired:
                DispatchQueue.main.async {
                    if self.stagingDirectoryOverride == nil {
                        UserDefaults.standard.removeObject(forKey: SteamKitDownload.accountKey)
                    }
                    self.kitStatus = "请重新扫码登录"
                }
            case .preparing:
                if job != nil { self.setPhase(id, .transferring, state: .downloading) }
            case .progress(let fraction):
                DispatchQueue.main.async {
                    guard let i = self.jobs.firstIndex(where: { $0.id == id }), Self.isActive(self.jobs[i].state) else { return }
                    self.jobs[i].state = .downloading
                    self.jobs[i].phase = .transferring
                    self.jobs[i].kitFraction = fraction
                }
            }
        }
        if let account, job != nil {
            try kitPool.download(executable: tool, account: account, id: id, directory: directory, profile: profile,
                                 track: { self.setProcess(id, $0) }, cancelled: { self.isCancelled(id) }, emit: receive)
        } else {
            try SteamKitDownload.run(executable: tool, id: job?.id, destination: directory,
                                     account: account, profile: profile, started: { self.setProcess(id, $0) },
                                     cancelled: { self.isCancelled(id) }, emit: receive)
        }
    }

    private func downloadWithSteamKit(_ job: Job) {
        let start = Date()
        let id = job.id
        let dir = stagingRoot.appendingPathComponent("SteamKit/Items/" + id)
        let account = kitAccount
        defer {
            if account == nil {
                DispatchQueue.main.async { self.scanPanel.close(); self.kitPendingName = nil }
            }
        }
        do {
            try runSteamKit(job: job, directory: dir, account: account)
            guard !isCancelled(id) else { throw CancellationError() }
            setPhase(id, .installing, state: .downloading)
            // Private manifests and partial chunks are for retries, never wallpaper assets.
            let metadata = dir.appendingPathComponent(".DepotDownloader")
            if FileManager.default.fileExists(atPath: metadata.path) { try FileManager.default.removeItem(at: metadata) }
            guard LocalWallpaperProbe.isReady(at: dir), let bytes = CrossOverSteamClient.directoryContentSize(dir), bytes > 0 else {
                throw SteamKitDownload.Failure("下载结果缺少完整壁纸文件，未导入")
            }
            try installDownloaded(from: dir.path, id: id, verifySize: bytes)
            try? FileManager.default.removeItem(at: dir)
            Log.write("SteamKit: 工坊 \(id) 已下载并导入，\(bytes) 字节")
            finish(id, .done, bytes: bytes, elapsed: Date().timeIntervalSince(start))
        } catch {
            if !isCancelled(id) && self.stagingDirectoryOverride == nil {
                Log.write("SteamKit: 任务未完成，耗时 \(Int(Date().timeIntervalSince(start))) 秒，\((error as? SteamKitDownload.Failure)?.message ?? "本机进程或文件错误")")
            }
            finish(id, isCancelled(id) ? .cancelled : .failed(error.localizedDescription))
        }
    }

    private func downloadWithSteam(_ job: Job) {
        let id = job.id
        let start = Date()
        let destination = libraryDirectoryOverride ?? PreferencesStore.shared.libraryRoot
        guard let active = findClient(destination, job.expectedSteamID64) else {
            finish(id, .failed("请启动 CrossOver 的 Windows Steam，确认与社区账号一致后重试"))
            return
        }
        let route = ClientRoute(
            context: active.context, processIdentifier: active.processIdentifier,
            logBaseline: CrossOverSteamClient.fileSize(active.context.workshopLogURL),
            initialManifest: CrossOverSteamClient.manifestItemState(active.context, id: id)
        )
        Log.write("WorkshopDownloader \(id): Windows Steam · \(active.context.bottleName)")
        switch waitForCrossOverSteam(id: id, route: route) {
        case .completed(let bytes):
            guard !isCancelled(id) else { finish(id, .cancelled); return }
            let source = active.context.itemURL(id)
            if destination.resolvingSymlinksInPath().path != active.context.libraryRoot.resolvingSymlinksInPath().path {
                setPhase(id, .installing, state: .downloading)
                do {
                    try installDownloaded(from: source.path, id: id, destination: destination, verifySize: bytes)
                } catch {
                    if isCancelled(id) { finish(id, .cancelled); return }
                    finish(id, .failed("Windows Steam 已下载，导入失败：\(error.localizedDescription)"))
                    return
                }
            }
            Log.write("WorkshopDownloader \(id): Windows Steam 已完成，壁纸已入库")
            finish(id, .done, bytes: bytes, elapsed: Date().timeIntervalSince(start))
        case .cancelled: finish(id, .cancelled)
        case .failed(let reason):
            Log.write("WorkshopDownloader \(id): Windows Steam — \(reason)")
            finish(id, .failed(reason))
        }
    }

    private func download(id: String, session: Session) {
        let t0 = Date()
        guard steamcmdPath != nil else {
            finish(id, .failed("未安装 SteamCMD")); return
        }
        do { try prepareItem(id, in: session) }
        catch { finish(id, .failed("恢复下载暂存失败：\(error.localizedDescription)")); return }
        let downloaded = itemRoot(id)
            .appendingPathComponent("steamapps/workshop/content/\(appID)/\(id)").path
        var lastOut = ""
        var credentialsRejected = false
        var ok = false
        for retry in 1...2 {
            if isCancelled(id) { break }
            setPhase(id, retry == 1 ? .startingDownloader : .preparing, state: .connecting)
            switch ensureSessionReady(for: id, session: session) {
            case .failure(let reason, let rejected):
                lastOut = reason
                credentialsRejected = rejected
            case .success:
                setPhase(id, .preparing, state: .connecting)
                let result = runDownloadCommand(id: id, session: session)
                lastOut = result.output
                // A session can lose its grant mid-transfer. Give a new login a chance
                // to recover from the saved credential before notifying the user.
                credentialsRejected = retry == 2 && !result.succeeded && Self.outputShowsAuthenticationFailure(lastOut)
                    && !Self.outputShowsRateLimit(lastOut) && !Self.outputShowsConnectionFailure(lastOut)
                if credentialsRejected { reportCredentialRejection(for: wantedAccount) }
                if result.succeeded, FileManager.default.fileExists(atPath: downloaded) {
                    ok = true
                }
            }
            if ok || isCancelled(id) || lastOut.contains("File Not Found") ||
                credentialsRejected || Self.outputShowsRateLimit(lastOut) {
                break
            }
            Log.write("WorkshopDownloader \(id): 独立会话第 \(retry) 次下载失败，保留暂存内容重试")
            shutdownSession(session, graceful: false)
            if retry == 1 {
                setPhase(id, .reconnecting, state: .connecting)
                Thread.sleep(forTimeInterval: timeouts.retryDelay)
                DispatchQueue.main.async { if let i = self.jobs.firstIndex(where: { $0.id == id }) { self.jobs[i].attempt = 2 } }
            }
        }

        guard ok else {
            if isCancelled(id) { finish(id, .cancelled); return }   // 取消:保留 tmp,UI 决定保留/删除
            let out = lastOut
            let connectionIssue = out.contains("No Connection") ||
                                  out.contains("Failed to get list of download sources") ||
                                  out.contains("连接 Steam/CDN 超时") ||
                                  out.contains("登录超时")
            let hasAccount = wantedAccount != "anonymous"
            let reason: String
            if out.contains("File Not Found") {
                reason = "工坊条目不存在或已下架"
            } else if Self.outputShowsRateLimit(out) {
                reason = Self.rateLimitMessage
            } else if credentialsRejected && hasAccount {
                reason = "SteamCMD 需要重新登录后重试"
            } else if connectionIssue || Self.outputShowsConnectionFailure(out) || out.contains("连接 Steam/CDN 失败") {
                reason = "连接 Steam CDN 失败，请检查网络或代理后重试（暂存进度已保留）"
            } else if out.contains("下载进度长时间未增长") {
                reason = "下载长时间无响应，已自动重试；暂存进度已保留，可稍后继续"
            } else if !hasAccount {
                reason = "未登录 Steam,新壁纸需先登录账号"
            } else {
                reason = "下载失败(已重试),请检查网络后再试"
            }
            Log.write("WorkshopDownloader \(id): \(reason)\n\(out.suffix(300))")
            finish(id, .failed(reason)); return
        }

        // Steam 的已提交文件仍需保留，供它校验和更新；壁纸库接收独立副本。
        do {
            setPhase(id, .installing, state: .downloading)
            guard !isCancelled(id) else { finish(id, .cancelled); return }
            try installDownloaded(from: downloaded, id: id)
            Log.write("WorkshopDownloader \(id): done → \((libraryDirectoryOverride ?? PreferencesStore.shared.libraryRoot).appendingPathComponent(id).path)")
            finish(id, .done, bytes: Self.parseBytes(lastOut), elapsed: Date().timeIntervalSince(t0))
        } catch {
            finish(id, .failed("安装壁纸失败: \(error.localizedDescription)"))
        }
    }

    private enum CrossOverWaitResult {
        case completed(bytes: Int64)
        case failed(String)
        case cancelled
    }

    /// workerQueue 专用。只读观察 CrossOver Steam，不伪装 WE 的 AppID、不改 ACF。
    /// 等待订阅同步。超时只提示用户，不会自行切换到另一个下载器。
    private func waitForCrossOverSteam(id: String, route: ClientRoute) -> CrossOverWaitResult {
        setPhase(id, .waitingForSteamClient, state: .connecting)
        let claimDeadline = Date().addingTimeInterval(90)
        let ownedDeadline = Date().addingTimeInterval(30 * 60)
        // 历史清单里有记录不代表客户端接管了本次下载。必须观察本次日志或清单变化。
        var claimed = false
        var consecutiveComplete = 0

        while !isCancelled(id) {
            let observation = CrossOverSteamClient.observe(
                route.context,
                id: id,
                logBaseline: route.logBaseline
            )

            if observation.isComplete {
                consecutiveComplete += 1
                if consecutiveComplete >= 2 {
                    return .completed(bytes: observation.manifestState.installedSize ?? 0)
                }
            } else {
                consecutiveComplete = 0
            }

            if !claimed, observation.hasTakenOver(since: route.initialManifest) {
                claimed = true
                Log.write("WorkshopDownloader \(id): CrossOver Steam 已识别该订阅")
            }

            if !CrossOverSteamClient.processIsRunning(route.processIdentifier) {
                return .failed("对应 Steam 客户端已退出")
            }
            if claimed {
                setPhase(
                    id,
                    observation.clientSuspendedAfterBaseline ? .waitingForSteamClient : .steamClientDownloading,
                    state: observation.clientSuspendedAfterBaseline ? .connecting : .downloading
                )
                if Date() >= ownedDeadline {
                    return .failed("Steam 客户端已接管但 30 分钟仍未完成；请检查其下载队列后重试")
                }
            } else if Date() >= claimDeadline {
                // 最后再完整读一次，防止恰好处于 ACF 原子替换窗口。
                Thread.sleep(forTimeInterval: 0.25)
                let final = CrossOverSteamClient.observe(
                    route.context,
                    id: id,
                    logBaseline: route.logBaseline
                )
                if final.isComplete { continue }
                if !final.targetMentionedAfterBaseline,
                   final.manifestState == route.initialManifest {
                    return .failed("Windows Steam 90 秒内未同步此项，请检查工坊订阅和下载队列后重试")
                }
                claimed = true
            }
            Thread.sleep(forTimeInterval: consecutiveComplete > 0 ? 0.25 : 1.5)
        }
        return .cancelled
    }

    private struct DownloadCommandResult {
        var succeeded: Bool
        var output: String
    }

    /// 向本条目独享的会话发送命令；超时只重启本条目。
    private func runDownloadCommand(id: String, session: Session) -> DownloadCommandResult {
        guard WallpaperUninstallPolicy.isSteamWorkshopID(id) else {
            return DownloadCommandResult(succeeded: false, output: "无效的工坊 ID")
        }
        guard session.ready, let p = session.process, p.isRunning,
              let input = session.input,
              let command = "workshop_download_item \(appID) \(id)\n".data(using: .utf8) else {
            return DownloadCommandResult(succeeded: false, output: "SteamCMD 会话未就绪")
        }
        resetSessionOutput(session)
        let logURL = workerHome(session.slot).appendingPathComponent("Library/Application Support/Steam/logs/content_log.txt")
        var workshopLog = WorkshopCommandLog(url: logURL.deletingLastPathComponent().appendingPathComponent("workshop_log.txt"),
                                            app: appID, item: id)
        let installedItem = slotContentRoot(session.slot).appendingPathComponent("steamapps/workshop/content/\(appID)/\(id)")
        let baseline = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        session.condition.lock()
        session.commandID = id; session.commandGeneration = UUID(); session.logBaseline = baseline
        session.observedBytes = 0; session.lastActivityAt = nil; session.logsReady = true
        session.condition.unlock()
        setProcess(id, p)
        do {
            try input.fileHandleForWriting.write(contentsOf: command)
        } catch {
            setProcess(id, nil)
            shutdownSession(session, graceful: false)
            return DownloadCommandResult(succeeded: false, output: "发送 SteamCMD 下载命令失败：\(error.localizedDescription)")
        }

        let startedAt = Date()
        var lastProgressAt = startedAt
        var lastPatchSize = patchSize(forID: id)
        var sawCommandStart = false
        while !isCancelled(id) {
            let output = sessionSnapshot(session)
            workshopLog.poll()
            switch workshopLog.outcome {
            case .installed where FileManager.default.fileExists(atPath: installedItem.appendingPathComponent("project.json").path):
                setProcess(id, nil)
                return DownloadCommandResult(succeeded: true, output: output)
            case .failed(let reason):
                setProcess(id, nil)
                let detail = reason == "Missing game files" ? reason : output + "\n" + reason
                return DownloadCommandResult(succeeded: false, output: detail)
            default: break
            }
            if !sawCommandStart, workshopLog.requested || output.contains("Downloading item \(id)") {
                sawCommandStart = true
                setPhase(id, .preparing, state: .connecting)
            }
            let patch = patchSize(forID: id)
            if patch > 24, patch > lastPatchSize {
                lastPatchSize = patch; lastProgressAt = Date(); sawCommandStart = true
            }
            session.condition.lock(); let activity = session.lastActivityAt; session.condition.unlock()
            if let activity {
                sawCommandStart = true
                lastProgressAt = max(activity, lastProgressAt)
            }
            if Self.outputShowsDownloadSuccess(output, id: id) {
                setProcess(id, nil)
                return DownloadCommandResult(succeeded: true, output: output)
            }
            if Self.outputShowsDownloadFailure(output, id: id) {
                setProcess(id, nil)
                return DownloadCommandResult(succeeded: false, output: output)
            }
            if sessionDidTerminate(session) {
                setProcess(id, nil)
                return DownloadCommandResult(succeeded: false, output: output + "\nSteamCMD 会话意外退出")
            }

            // “有日志”不代表有下载。SteamCMD 遇到代理/CDN 故障会持续打印 Retrying，
            // 旧版因此永远碰不到 10 分钟静默超时。现在按真正的 patch 块是否增长判断。
            let now = Date()
            if let reason = Self.downloadTimeoutReason(
                sawCommandStart: sawCommandStart,
                elapsed: now.timeIntervalSince(startedAt),
                idle: now.timeIntervalSince(lastProgressAt),
                startTimeout: timeouts.commandStart, progressTimeout: timeouts.noProgress
            ) {
                Log.write("WorkshopDownloader \(id): \(reason)，重启本项会话")
                setProcess(id, nil)
                shutdownSession(session, graceful: false)
                return DownloadCommandResult(succeeded: false, output: output + "\n[LiveWallpaper] \(reason)")
            }
            waitForSessionOutput(session, until: Date().addingTimeInterval(0.25))
        }

        setProcess(id, nil)
        shutdownSession(session, graceful: false)
        return DownloadCommandResult(succeeded: false, output: "用户取消下载")
    }

    static func outputShowsDownloadSuccess(_ output: String, id: String) -> Bool {
        output.contains("Success. Downloaded item \(id) ")
    }

    static func outputShowsDownloadFailure(_ output: String, id: String) -> Bool {
        output.contains("ERROR! Download item \(id) failed") ||
        outputShowsAuthenticationFailure(output) || outputShowsConnectionFailure(output) ||
        outputShowsRateLimit(output) || outputShowsUnspecifiedLoginFailure(output)
    }

    static func downloadTimeoutReason(sawCommandStart: Bool, elapsed: TimeInterval, idle: TimeInterval, startTimeout: TimeInterval = 60, progressTimeout: TimeInterval = 180) -> String? {
        if !sawCommandStart, elapsed > startTimeout { return "连接 Steam/CDN 超时" }
        // 第一块一直未到也必须超时；原来 lastChunks > 0 会让零进度任务永远卡住。
        if sawCommandStart, idle > progressTimeout { return "下载进度长时间未增长" }
        return nil
    }

    /// 先在目标卷准备完整副本，再切换库目录。失败时恢复用户原有的壁纸。
    private func installDownloaded(from downloaded: String, id: String, destination: URL? = nil,
                                   verifySize: Int64? = nil) throws {
        let root = destination ?? libraryDirectoryOverride ?? PreferencesStore.shared.libraryRoot
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dest = root.appendingPathComponent(id)
        let fm = FileManager.default
        let pending = dest.deletingLastPathComponent().appendingPathComponent(".installing-" + UUID().uuidString)
        defer { try? fm.removeItem(at: pending) }
        try WorkshopInstallCache.copyToLibrary(from: downloaded, to: pending)
        if let verifySize {
            guard LocalWallpaperProbe.isReady(at: pending),
                  verifySize == 0 || CrossOverSteamClient.directoryContentSize(pending) == verifySize else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard !isCancelled(id) else { throw CocoaError(.userCancelled) }
            if LocalWallpaperProbe.isReady(at: dest) { return }
        }
        var parked: URL?
        do {
            if fm.fileExists(atPath: dest.path) {
                let p = dest.deletingLastPathComponent()
                    .appendingPathComponent(".\(id).replacing-\(UUID().uuidString.prefix(8))")
                try fm.moveItem(at: dest, to: p)
                parked = p
            }
            try fm.moveItem(at: pending, to: dest)
            if let p = parked { try? fm.removeItem(at: p) }   // 新的已就位,旧的可以删了
        } catch {
            // 回滚:把让位的旧壁纸放回原处,保证失败后用户仍有原来那份可用。
            if let p = parked, !fm.fileExists(atPath: dest.path) {
                try? fm.moveItem(at: p, to: dest)
            }
            throw error
        }
    }

    private static func containsControlNewlineOrNul(_ s: String) -> Bool {
        s.contains("\n") || s.contains("\r") || s.contains("\0")
    }

    /// 取消正在进行或等待验证码的交互式登录会话，立即释放后台下载调度。
    func cancelInteractiveLogin() {
        lock.lock()
        let session = activeLoginSession
        activeLoginSession = nil
        let wasAuth = authenticating
        authenticating = false
        lock.unlock()
        if let session {
            teardownLoginSession(session, sendQuit: false)
        }
        if wasAuth {
            DispatchQueue.main.async {
                self.authenticationInProgress = false
                self.pump()
                self.maintainConnections()
            }
        }
    }

    private func teardownLoginSession(_ session: InteractiveLoginSession, sendQuit: Bool) {
        session.condition.lock()
        session.cancelled = !sendQuit
        session.condition.broadcast()
        session.condition.unlock()
        if session.process.isRunning {
            if sendQuit, let q = "quit\n".data(using: .utf8) {
                try? session.input.fileHandleForWriting.write(contentsOf: q)
                try? session.input.fileHandleForWriting.close()
                _ = Self.waitExit(session.process, timeout: 4)
            }
            if session.process.isRunning {
                Self.killProcessTree(session.process, graceTimeout: 0.8)
            }
        }
        try? session.input.fileHandleForWriting.close()
        session.outputHandle.readabilityHandler = nil
        session.process.terminationHandler = nil
    }

    private func abortPrewarmSessionsForLogin() {
        lock.lock()
        let active = Array(sessionPool.values)
        lock.unlock()
        for session in active {
            // 只立刻中断正在预连接/空闲的常驻进程；正在传壁纸的槽位留给 barrier 自然收尾。
            if session.commandID == nil, let p = session.process, p.isRunning {
                Self.killProcessTree(p, graceTimeout: 0.4)
            }
            session.condition.lock()
            session.condition.broadcast()
            session.condition.unlock()
        }
    }

    private func refreshWorkerLoginCaches() {
        guard let sourceSteam = loginCacheSource else { return }
        for slot in 0..<maximumConcurrentDownloads {
            let targetSteam = workerHome(slot).appendingPathComponent("Library/Application Support/Steam")
            _ = try? Self.seedLoginCache(from: sourceSteam, to: targetSteam, replacingRejected: true)
        }
    }

    static func outputShowsGuardCodePrompt(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("Steam Guard code") ||
        output.localizedCaseInsensitiveContains("Two-factor code") ||
        output.localizedCaseInsensitiveContains("Enter the current code") ||
        output.localizedCaseInsensitiveContains("email auth code") ||
        output.localizedCaseInsensitiveContains("Steam Guard") && output.contains(":")
    }

    static func outputShowsMobileConfirmation(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("Waiting for confirmation") ||
        output.localizedCaseInsensitiveContains("confirm the login") ||
        output.localizedCaseInsensitiveContains("Steam Mobile")
    }

    private static func outputShowsInvalidAuthCode(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("Two-factor code mismatch") ||
        output.localizedCaseInsensitiveContains("Invalid Login Auth Code") ||
        output.localizedCaseInsensitiveContains("Two-factor activation code mismatch")
    }

    private static func outputShowsInvalidPassword(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("Invalid Password")
    }

    func login(account: String, password: String, guardCode: String?,
               onStatus: ((String) -> Void)? = nil,
               completion: @escaping (Bool, Bool, String) -> Void) {
        guard steamcmdPath != nil else { completion(false, false, "未安装 SteamCMD"); return }
        if Self.containsControlNewlineOrNul(account)
            || Self.containsControlNewlineOrNul(password)
            || guardCode.map(Self.containsControlNewlineOrNul) == true {
            DispatchQueue.main.async { completion(false, false, "账号、密码或验证码包含非法换行符或空字符") }
            return
        }
        func notifyStatus(_ text: String) {
            guard let onStatus else { return }
            DispatchQueue.main.async { onStatus(text) }
        }
        loginQueue.async {
            // 如果已有同一账号的活跃登录进程在等验证码，直接向其 stdin 写入验证码，
            // 省去二次 40+ 秒 SteamCMD 冷启动与服务器探测。
            var sessionToMonitor: InteractiveLoginSession?
            var reusingLiveSession = false
            if let g = guardCode, !g.isEmpty {
                self.lock.lock()
                if let existing = self.activeLoginSession,
                   existing.account == account,
                   existing.process.isRunning {
                    sessionToMonitor = existing
                    reusingLiveSession = true
                }
                self.lock.unlock()
            }

            if let existing = sessionToMonitor, reusingLiveSession {
                existing.condition.lock()
                existing.scanCursor = existing.output.count
                existing.condition.unlock()
                notifyStatus("正在验证 Steam 令牌验证码…")
                if let d = (guardCode! + "\n").data(using: .utf8) {
                    try? existing.input.fileHandleForWriting.write(contentsOf: d)
                }
            } else {
                // 清理旧的交互式登录会话，立刻打断后台预连接（避免 barrier 干等 60–180 秒）。
                self.lock.lock()
                let stale = self.activeLoginSession
                self.activeLoginSession = nil
                self.authenticating = true
                self.lock.unlock()
                if let stale { self.teardownLoginSession(stale, sendQuit: false) }

                DispatchQueue.main.sync { self.authenticationInProgress = true }
                notifyStatus("正在释放后台下载会话…")
                self.abortPrewarmSessionsForLogin()

                self.workerQueue.sync(flags: .barrier) {
                    self.lock.lock()
                    let active = Array(self.sessionPool.values)
                    self.lock.unlock()
                    // 即将刷新登录凭证，直接快速关闭空闲会话，无需逐个等 2 秒 quit 超时。
                    for session in active { self.shutdownSession(session, graceful: false) }
                }

                notifyStatus("正在启动 SteamCMD 并连接 Steam 服务器…")
                guard let p = self.makeSteamCMDProcess(arguments: ["+login", account]) else {
                    self.finishInteractiveLogin(session: nil, keepAlive: false, success: false,
                                                needGuard: false, message: "未安装 SteamCMD", completion: completion)
                    return
                }
                // 安全:密码与验证码只经 stdin 传递，绝不放进 argv。
                let inPipe = Pipe()
                let outPipe = Pipe()
                p.standardInput = inPipe
                p.standardOutput = outPipe
                p.standardError = outPipe

                let outHandle = outPipe.fileHandleForReading
                let newSession = InteractiveLoginSession(account: account, process: p,
                                                         input: inPipe, outputHandle: outHandle)
                outHandle.readabilityHandler = { handle in
                    let data = handle.availableData
                    newSession.condition.lock()
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        newSession.terminated = true
                    } else {
                        newSession.output.append(data)
                        if newSession.output.count > 262_144 {
                            let drop = newSession.output.count - 262_144
                            newSession.output.removeFirst(drop)
                            newSession.scanCursor = max(0, newSession.scanCursor - drop)
                        }
                    }
                    newSession.condition.broadcast()
                    newSession.condition.unlock()
                }
                p.terminationHandler = { _ in
                    newSession.condition.lock()
                    newSession.terminated = true
                    newSession.condition.broadcast()
                    newSession.condition.unlock()
                }

                do {
                    try p.run()
                } catch {
                    outHandle.readabilityHandler = nil
                    p.terminationHandler = nil
                    self.finishInteractiveLogin(session: nil, keepAlive: false, success: false,
                                                needGuard: false, message: "SteamCMD 启动失败：\(error.localizedDescription)",
                                                completion: completion)
                    return
                }

                self.lock.lock()
                self.activeLoginSession = newSession
                self.lock.unlock()

                var feed = password + "\n"
                if let g = guardCode, !g.isEmpty { feed += g + "\n" }
                if let d = feed.data(using: .utf8) {
                    try? inPipe.fileHandleForWriting.write(contentsOf: d)
                }
                sessionToMonitor = newSession
            }

            guard let session = sessionToMonitor else { return }
            let deadline = Date().addingTimeInterval(self.timeouts.login)
            var notifiedConnecting = false
            var notifiedMobile = false

            while true {
                session.condition.lock()
                let isCancelled = session.cancelled
                let isTerm = session.terminated || !session.process.isRunning
                let dataCopy = session.output
                let cursor = min(session.scanCursor, dataCopy.count)
                session.condition.unlock()

                if isCancelled || self.isStopping {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: false, message: "已取消登录", completion: completion)
                    return
                }

                let fullOut = String(decoding: dataCopy, as: UTF8.self)
                let recentOut = String(decoding: dataCopy.suffix(from: cursor), as: UTF8.self)

                if !notifiedConnecting && fullOut.contains("Logging in user") {
                    notifiedConnecting = true
                    notifyStatus("正在验证账号密码，等待 Steam 响应…")
                }

                if Self.outputShowsLoginSuccess(fullOut) {
                    notifyStatus("登录成功，正在保存凭证…")
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: true,
                                                needGuard: false, message: "登录成功",
                                                accountOnSuccess: account, completion: completion)
                    return
                }

                if Self.outputShowsRateLimit(recentOut) {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: false, message: Self.rateLimitMessage, completion: completion)
                    return
                }

                if Self.outputShowsInvalidAuthCode(recentOut) {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: true, message: "Steam 令牌验证码无效或已过期，请重试",
                                                completion: completion)
                    return
                }

                if Self.outputShowsInvalidPassword(recentOut) {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: false, message: "账号或密码错误，请检查后重试",
                                                completion: completion)
                    return
                }

                if Self.outputShowsConnectionFailure(recentOut) {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: false, message: "连接 Steam 失败，请检查网络或代理后重试",
                                                completion: completion)
                    return
                }

                if Self.outputShowsUnspecifiedLoginFailure(recentOut) {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: false, message: "登录失败，请检查账号密码或令牌状态",
                                                completion: completion)
                    return
                }

                // 第一步检测到需要输入令牌验证码：保持 steamcmd 存活，切到输入界面，输完直接喂进 stdin！
                if guardCode == nil, Self.outputShowsGuardCodePrompt(recentOut), !Self.outputShowsMobileConfirmation(recentOut) {
                    self.finishInteractiveLogin(session: session, keepAlive: true, success: false,
                                                needGuard: true, message: "请输入 Steam 令牌验证码（连接已保持，验证无需重新连接）",
                                                completion: completion)
                    return
                }

                // 检测到手机 Steam App 确认提示：持续等待用户点击确认，确认后直接成功！
                if !notifiedMobile && Self.outputShowsMobileConfirmation(recentOut) {
                    notifiedMobile = true
                    notifyStatus("请在手机 Steam App 上点击「批准」以完成登录…")
                }

                if isTerm {
                    let needGuard = Self.outputShowsGuardCodePrompt(fullOut)
                        || fullOut.localizedCaseInsensitiveContains("Steam Guard")
                        || fullOut.localizedCaseInsensitiveContains("two-factor")
                    let msg = needGuard ? "需要 Steam 令牌验证码" : "登录失败，请检查账号密码"
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: needGuard, message: msg, completion: completion)
                    return
                }

                if Date() >= deadline {
                    self.finishInteractiveLogin(session: session, keepAlive: false, success: false,
                                                needGuard: false,
                                                message: notifiedMobile ? "等待手机 Steam 确认超时，请重试" : "连接 Steam 超时，请检查网络或代理后重试",
                                                completion: completion)
                    return
                }

                session.condition.lock()
                _ = session.condition.wait(until: min(deadline, Date().addingTimeInterval(0.2)))
                session.condition.unlock()
            }
        }
    }

    private func finishInteractiveLogin(session: InteractiveLoginSession?,
                                        keepAlive: Bool,
                                        success: Bool,
                                        needGuard: Bool,
                                        message: String,
                                        accountOnSuccess: String? = nil,
                                        completion: @escaping (Bool, Bool, String) -> Void) {
        if !keepAlive {
            lock.lock()
            if let session, activeLoginSession === session { activeLoginSession = nil }
            authenticating = false
            lock.unlock()
            if let session {
                teardownLoginSession(session, sendQuit: success)
            }
            if success {
                refreshWorkerLoginCaches()
            }
        }
        DispatchQueue.main.async {
            if success, let account = accountOnSuccess {
                PreferencesStore.shared.steamAccount = account
                self.loginExpired = false
                self.connectionFailures = 0
                self.nextConnectionAttempt = .distantPast
            }
            if !keepAlive {
                self.authenticationInProgress = false
                if success && self.backend == .steamCMD {
                    self.prewarm()
                } else {
                    self.pump()
                    self.maintainConnections()
                }
            }
            completion(success, needGuard, message)
        }
    }

    private func setState(_ id: String, _ s: Job.State) {
        DispatchQueue.main.async {
            if let i = self.jobs.firstIndex(where: { $0.id == id }) { self.jobs[i].state = s }
        }
    }

    private func setPhase(_ id: String, _ phase: Job.Phase, state: Job.State? = nil) {
        DispatchQueue.main.async {
            guard let i = self.jobs.firstIndex(where: { $0.id == id }) else { return }
            if self.jobs[i].phase == phase && (state == nil || state == self.jobs[i].state) { return }
            if self.jobs[i].phase != phase { self.jobs[i].phaseStartedAt = Date() }
            self.jobs[i].phase = phase
            if let state { self.jobs[i].state = state }
        }
    }

    private func finish(_ id: String, _ s: Job.State, bytes: Int64 = 0, elapsed: TimeInterval = 0) {
        lock.lock(); let discarding = discardingIDs.contains(id); lock.unlock()
        // 退订会主动丢弃下载，不弹“保留文件”询问；由 discard 等 worker 收尾后统一清理。
        if discarding { return }
        clearTracking(id)
        DispatchQueue.main.async {
            if let i = self.jobs.firstIndex(where: { $0.id == id }) {
                // 一次发布最终状态，避免同一个完成事件触发多次入库扫描。
                var job = self.jobs[i]
                job.state = s
                if case .done = s {
                    job.phase = .installing
                    if bytes > 0 { job.totalBytes = bytes }
                    job.elapsed = elapsed
                }
                self.jobs[i] = job
            }
            self.pump()   // 有空位就启动下一个
            // 保留本次会话的完成记录，由下载中心手动清除。
        }
    }

    /// 从 steamcmd 的 "Success ... (69933475 bytes)" 里解析真实字节数。
    private static func parseBytes(_ s: String) -> Int64 {
        guard let r = s.range(of: #"\(\d+ bytes\)"#, options: .regularExpression) else { return 0 }
        return Int64(String(s[r].filter(\.isNumber))) ?? 0
    }

    /// 请求取消下载:杀掉正在跑的 steamcmd。临时文件保留,由 resolveCancelled 决定去留。
    func requestCancel(id: String) {
        if libraryDirectoryOverride == nil { SteamSubscriptionRegistry.skipAutomaticDownload(true, id: id) }
        lock.lock()
        cancelledSet.insert(id)
        let p = processes[id]
        lock.unlock()
        // ⚠ 不能只 terminate():SIGTERM 到不了真正在下载的孙进程(brew wrapper 不 exec,见 killProcessTree
        //   注释),wrapper 会陪着孙进程一起不退 → download 线程收尾等它时被无限卡住、孙进程继续烧带宽。
        //   杀整棵树;killProcessTree 内含 3s 宽限的同步 sleep,不能在调用方线程(常是主线程)跑,丢后台队列。
        if let p { DispatchQueue.global(qos: .utility).async { Self.killProcessTree(p) } }
        DispatchQueue.main.async {
            // 还在排队没轮到的直接删掉(它不会进 download);正在下的等进程退出后转 .cancelled
            if let i = self.jobs.firstIndex(where: { $0.id == id }), self.jobs[i].state == .queued {
                self.jobs.remove(at: i)
                self.clearTracking(id)
            }
            self.pump()
        }
    }

    /// 退订的确定性收尾：先阻止安装，等本条目的 worker 退出后再清暂存并允许删除库目录。
    /// 普通“取消下载”仍保留原先的保留/删除询问。
    func discard(id: String, completion: @escaping () -> Void) {
        precondition(Thread.isMainThread)
        guard WallpaperUninstallPolicy.isSteamWorkshopID(id) else { completion(); return }
        lock.lock()
        cancelledSet.insert(id)
        discardingIDs.insert(id)
        let process = processes[id]
        let session = sessions[id]
        lock.unlock()
        if let process { DispatchQueue.global(qos: .utility).async { Self.killProcessTree(process) } }
        let cleanup = {
            self.removeStagedItem(id)
            for slot in 0..<self.maximumConcurrentDownloads {
                try? WorkshopInstallCache.repairManifest(in: self.slotContentRoot(slot), appID: self.appID)
            }
            try? WorkshopInstallCache.repairManifest(in: self.stagingRoot, appID: self.appID)
            self.clearTracking(id)
            DispatchQueue.main.async {
                self.jobs.removeAll { $0.id == id }
                self.lock.lock(); self.discardingIDs.remove(id); self.lock.unlock()
                self.pump()
                completion()
            }
        }
        if let session { session.group.notify(queue: workerQueue, execute: cleanup) }
        else { workerQueue.async(execute: cleanup) }
    }

    /// 取消后处理临时文件:keep=保留(若恰好已下完则入库),否则删除。最后移除任务。
    func resolveCancelled(id: String, keep: Bool) {
        loginQueue.async {
            self.lock.lock(); let session = self.sessions[id]; self.lock.unlock()
            session?.group.wait()
            let downloaded = self.itemRoot(id)
                .appendingPathComponent("steamapps/workshop/content/\(self.appID)/\(id)").path
            var installed = false
            if keep, FileManager.default.fileExists(atPath: downloaded + "/project.json") {
                // 与正常完成路径共用 installDownloaded 的让位/回滚:旧代码在这里直接 removeItem(dest)
                // 再 move,move 一失败(磁盘满/权限)旧壁纸已被永久删掉、两头皆空。
                do {
                    try self.installDownloaded(from: downloaded, id: id)
                    installed = true
                    Log.write("WorkshopDownloader \(id): cancelled-but-kept (was complete)")
                } catch {
                    Log.write("WorkshopDownloader \(id): cancelled-but-kept 入库失败: \(error.localizedDescription)(旧壁纸未受影响)")
                }
            }
            if !installed {
                try? FileManager.default.removeItem(atPath: downloaded)
            }
            if !keep {
                self.removeStagedItem(id)
            } else if installed {
                self.removePatchFiles(forID: id)
            }
            self.clearTracking(id)
            DispatchQueue.main.async { self.jobs.removeAll { $0.id == id } }
        }
    }

    /// 清掉所有已完成/失败/取消的任务。
    func clearFinished() {
        DispatchQueue.main.async {
            self.jobs.removeAll {
                switch $0.state { case .done, .failed, .cancelled: return true; default: return false }
            }
        }
    }

    /// 在主线程重新入队。pump 在前一项释放同 ID 的槽位后才会启动下载。
    private func retryLocked(index i: Int, waitForSubscription: Bool,
                             backend: WorkshopDownloadBackend, expectedSteamID64: String?) {
        var j = jobs[i]
        j.backend = backend
        j.kitFraction = nil
        j.expectedSteamID64 = expectedSteamID64
        j.attempt = 1
        j.state = .queued; j.startTime = nil; j.elapsed = 0
        j.needsSubscription = waitForSubscription
        j.phase = waitForSubscription ? .subscribing : .queued
        j.downloadedBytes = 0; j.logTotal = 0
        j.liveSpeedMBps = 0; j.lastSampleTime = nil; j.speedSampleTime = nil; j.phaseStartedAt = nil
        jobs[i] = j
        lock.lock(); cancelledSet.remove(j.id); lock.unlock()
        pump()
    }

    /// 从列表移除一个任务(失败/取消/完成的;若正在下则先杀进程)+ 清临时目录。
    func remove(id: String) {
        DispatchQueue.main.async { self.discard(id: id) {} }
    }


    // MARK: - Steam 的真实字节与速率

    private let logQueue = DispatchQueue(label: "workshop.contentlog")
    private var logTimer: DispatchSourceTimer?
    private struct LogCursor { var offset: UInt64 = 0; var tail = "" }
    private var logCursors: [String: LogCursor] = [:]
    private struct ProgressUpdate {
        let id: String
        let token: UUID
        var samples: [(cur: Int64, tot: Int64)] = []
        var rates: [Double] = []
        var transferring = false
    }

    static func isActive(_ state: Job.State) -> Bool {
        switch state { case .queued, .connecting, .downloading: return true; default: return false }
    }
    private func ensureLogPolling() {
        guard logTimer == nil, jobs.contains(where: { $0.backend == .steamCMD && Self.isActive($0.state) }) else { return }
        let timer = DispatchSource.makeTimerSource(queue: logQueue)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.4)
        timer.setEventHandler { [weak self] in self?.pollLog() }
        logTimer = timer; timer.resume()
    }
    private func stopLogPolling() { logTimer?.cancel(); logTimer = nil }

    private func pollLog() {
        lock.lock(); let active = sessions; lock.unlock()
        var updates: [ProgressUpdate] = []
        var keys = Set<String>()
        for (id, session) in active {
            session.condition.lock()
            let ready = session.logsReady && session.commandID == id
            let token = session.commandGeneration, baseline = session.logBaseline
            session.condition.unlock()
            guard ready else { continue }
            let key = "\(id):\(token)"; keys.insert(key)
            var cursor = logCursors[key] ?? LogCursor(offset: baseline)
            var update = ProgressUpdate(id: id, token: token)
            let url = workerHome(session.slot).appendingPathComponent("Library/Application Support/Steam/logs/content_log.txt")
            if let file = try? FileHandle(forReadingFrom: url) {
                defer { try? file.close() }
                let end = (try? file.seekToEnd()) ?? 0
                if end < cursor.offset { cursor = LogCursor() }
                if end > cursor.offset {
                    try? file.seek(toOffset: cursor.offset)
                    let data = (try? file.read(upToCount: 65_536)) ?? Data()
                    if !data.isEmpty {
                        cursor.offset += UInt64(data.count)
                        var lines = (cursor.tail + String(decoding: data, as: UTF8.self)).components(separatedBy: "\n")
                        cursor.tail = lines.popLast() ?? ""
                        for line in lines {
                            if line.contains("AppID \(appID)"), let sample = Self.parseDownloadLine(line) { update.samples.append(sample) }
                            if let rate = Self.parseDownloadRate(line) { update.rates.append(rate) }
                            if line.contains("Downloading "), line.contains("chunks for depot \(appID)") { update.transferring = true }
                        }
                    }
                }
            }
            session.condition.lock()
            if session.commandID == id, session.commandGeneration == token {
                for sample in update.samples where sample.cur > session.observedBytes {
                    session.observedBytes = sample.cur; session.lastActivityAt = Date()
                }
                if update.rates.contains(where: { $0 > 0 }) { session.lastActivityAt = Date() }
            }
            session.condition.unlock()
            logCursors[key] = cursor; updates.append(update)
        }
        logCursors = logCursors.filter { keys.contains($0.key) }
        DispatchQueue.main.async { self.applyLogSamples(updates) }
    }

    private func applyLogSamples(_ updates: [ProgressUpdate]) {
        let now = Date()
        for update in updates {
            lock.lock(); let session = sessions[update.id]; lock.unlock()
            guard let session else { continue }
            session.condition.lock(); let current = session.commandID == update.id && session.commandGeneration == update.token; session.condition.unlock()
            guard current, let i = jobs.firstIndex(where: { $0.id == update.id && Self.isActive($0.state) }) else { continue }
            if update.transferring || update.rates.contains(where: { $0 > 0 }) {
                if jobs[i].phase != .transferring { jobs[i].phaseStartedAt = now }
                jobs[i].state = .downloading; jobs[i].phase = .transferring
            }
            for sample in update.samples {
                jobs[i].logTotal = sample.tot
                if sample.cur >= jobs[i].downloadedBytes {
                    jobs[i].downloadedBytes = sample.cur; jobs[i].lastSampleTime = now
                }
            }
            if let rate = update.rates.last {
                jobs[i].liveSpeedMBps = rate; jobs[i].speedSampleTime = now
            }
        }
        for i in jobs.indices where Self.isActive(jobs[i].state) {
            if let time = jobs[i].speedSampleTime, now.timeIntervalSince(time) > 90 { jobs[i].liveSpeedMBps = 0 }
        }
        if !jobs.contains(where: { Self.isActive($0.state) }) { stopLogPolling() }
    }

    /// 只把超过固定文件头的增长当活动证据；不假设私有 patch 记录的布局。
    private func patchSize(forID id: String) -> Int {
        let directory = itemRoot(id).appendingPathComponent("steamapps/workshop/downloads")
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let file = files.first(where: { $0.lastPathComponent.hasSuffix("_\(id).patch") }),
              let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber else { return 0 }
        return size.intValue
    }
    private func removePatchFiles(forID id: String) {
        for root in candidateRoots(id) {
            let directory = root.appendingPathComponent("steamapps/workshop/downloads")
            guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.lastPathComponent.hasSuffix("_\(id).patch") { try? FileManager.default.removeItem(at: file) }
        }
    }
    /// Steam 用十进制 Mbps；界面用 MiB/s。只接受明确的当前采样，不读连接数调节里的历史值。
    static func parseDownloadRate(_ line: String) -> Double? {
        guard let range = line.range(of: #"Current download rate: [0-9]+(?:\.[0-9]+)? Mbps"#, options: .regularExpression) else { return nil }
        let value = line[range].dropFirst("Current download rate: ".count).dropLast(" Mbps".count)
        guard let rate = Double(value), rate.isFinite, rate >= 0 else { return nil }
        return rate * 1_000_000 / 8 / 1_048_576
    }

    /// 解析 "… : download <cur>/<tot>, …" 里的 (已下载, 总) 字节。非进度行返回 nil。
    static func parseDownloadLine(_ line: String) -> (cur: Int64, tot: Int64)? {
        guard let r = line.range(of: #"download \d+/\d+"#, options: .regularExpression) else { return nil }
        let parts = line[r].dropFirst("download ".count).split(separator: "/")
        guard parts.count == 2, let cur = Int64(parts[0]), let tot = Int64(parts[1]), tot > 0 else { return nil }
        return (cur, tot)
    }

    /// 解析 "Downloading <N> chunks for depot <appID>" 里的总块数 N。非该行返回 nil。
    static func parseChunkCount(_ line: String, appID: String) -> Int? {
        guard line.contains("chunks for depot \(appID)"),
              let r = line.range(of: #"Downloading \d+ chunks"#, options: .regularExpression) else { return nil }
        return Int(line[r].filter(\.isNumber))
    }

    // MARK: - 共享状态(processes/cancelledSet)线程安全访问

    private func setProcess(_ id: String, _ p: Process?) {
        lock.lock(); if let p { processes[id] = p } else { processes.removeValue(forKey: id) }; lock.unlock()
    }
    private func isCancelled(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return stopping || cancelledSet.contains(id)
    }
    private func clearTracking(_ id: String) {
        lock.lock()
        processes.removeValue(forKey: id)
        cancelledSet.remove(id)
        lock.unlock()
    }
}
