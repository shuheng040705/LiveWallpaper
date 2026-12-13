import Foundation
import AVFoundation
import Metal
import CoreVideo

/// SceneScript controls media transport independently of system sleep and layer visibility.
protocol SceneVideoPlayback: AnyObject {
    var duration: Double { get }
    var currentTime: Double { get }
    var isPlaying: Bool { get }
    var playbackRate: Double { get set }
    func seek(seconds: Double)
    func setPlaying(_ enabled: Bool)
}

/// A controller first aligns the players by seeking and trimming their rates.
/// Once clocks are within half a source frame, sample the same media timestamp.
/// Independent loops, intentional offsets and rate changes must remain independent.
struct VideoSampleClock {
    let seconds: Double
    let duration: Double
    let frame: Double
    let rate: Float
    let sought: Bool

    func canShareTime(with other: Self) -> Bool {
        guard sought || other.sought, rate > 0, rate == other.rate,
              frame.isFinite, frame > 0, abs(frame - other.frame) < 0.00001,
              duration > 0, other.duration > 0, abs(duration - other.duration) < frame / 2,
              seconds >= 0, other.seconds >= 0 else { return false }
        return abs(seconds - other.seconds) <= frame / 2
    }
}

/// 视频纹理(WE 把 MP4 嵌进 .tex 当动态贴图)的逐帧实时播放。
/// AVPlayer 无限循环 + 静音播放 → AVPlayerItemVideoOutput 取 CVPixelBuffer
/// → CVMetalTextureCache 零拷贝转 MTLTexture,每帧由渲染循环调 currentTexture() 拉取。
///
/// 失败兜底:取不到帧时返回上一帧;从未成功则返回首帧静态纹理(decode 阶段已备好)。
final class VideoTexture: SceneVideoPlayback {
    private let player: AVPlayer
    private let output: AVPlayerItemVideoOutput
    private var loopObserver: NSObjectProtocol?   // 播到结尾 → seek 回 0 重播(手动循环)
    private var textureCache: CVMetalTextureCache?
    private let device: MTLDevice

    private var lastTexture: MTLTexture       // 至少有首帧静态兜底
    private var lastRetention: (CVMetalTexture, CVPixelBuffer)? = nil   // 持有 lastTexture 底层 IOSurface 的父对象
    private var isPaused = false
    private var layerVisible = true
    private let trace = WPEnv.vars["WP_DBG_VIDEO"] != nil
    private var requestedPlay = true
    private var speed: Float = 1
    private var sought = false
    private var frameInterval: Double = 0
    private(set) var displayedTime: Double?
    private var shouldPlay: Bool { !isPaused && layerVisible && requestedPlay && speed > 0 }
    private func updateTransport() {
        if shouldPlay { player.playImmediately(atRate: speed) }
        else { player.pause() }
    }

    var duration: Double {
        let seconds = player.currentItem?.duration.seconds ?? 0
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }
    var currentTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }
    var isPlaying: Bool { player.timeControlStatus == .playing }
    var playbackRate: Double {
        get { avLock.lock(); defer { avLock.unlock() }; return Double(speed) }
        set {
            guard newValue.isFinite, newValue >= 0, newValue <= 16 else { return }
            avLock.lock(); defer { avLock.unlock() }
            guard Float(newValue) != speed else { return }
            speed = Float(newValue)
            updateTransport()
        }
    }
    func seek(seconds: Double) {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return }
        avLock.lock(); defer { avLock.unlock() }
        sought = true
        let end = duration
        let to = CMTime(seconds: end > 0 ? min(seconds, end) : seconds, preferredTimescale: 60000)
        player.seek(to: to, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func setPlaying(_ enabled: Bool) {
        avLock.lock(); defer { avLock.unlock() }
        guard requestedPlay != enabled || (enabled && speed == 0) else { return }
        requestedPlay = enabled
        if enabled && speed == 0 { speed = 1 }
        updateTransport()
    }
    func setVisible(_ visible: Bool) {
        avLock.lock(); defer { avLock.unlock() }
        guard layerVisible != visible else { return }
        layerVisible = visible
        updateTransport()
        if trace {
            Log.write("VideoTexture: \(ObjectIdentifier(self)) visible=\(visible) rate=\(player.rate) at=\(currentTime)")
        }
    }
    let width: Int
    let height: Int

    // 审计修复 #2:pause/resume/deinit(主线程)与 currentTexture(后台渲染线程)并发访问
    // 同一组 AVFoundation 对象(player/output)。用此锁串行化跨线程访问点,消除数据竞争。
    private let avLock = NSLock()

    /// data: 完整 MP4 字节。fallbackFrame: decode 阶段提的首帧(RGBA8)作初值/兜底。
    init?(data: Data, device: MTLDevice, fallback: MTLTexture, visible: Bool = true) {
        self.layerVisible = visible
        self.device = device
        self.lastTexture = fallback
        self.width = fallback.width
        self.height = fallback.height

        // AVPlayer 需要 URL:写临时文件(VideoTexture 生命周期内保留)。
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lw_vidtex_\(UUID().uuidString).mp4")
        guard (try? data.write(to: tmp)) != nil else { return nil }
        self.tmpURL = tmp

        let item = AVPlayerItem(url: tmp)
        // BGRA 输出,直接喂 Metal(bgra8Unorm)。
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)   // output 绑在**真正播放的** item 上(见下:不再用 AVPlayerLooper)

        // ⚠ 修复「视频卡在兜底帧/打码帧不动」真因:AVPlayerLooper 会**复制** templateItem 生成内部副本来
        //   循环播放,实际播的是副本、而 output 绑在原模板 item 上 → output 永远收不到 pixelBuffer →
        //   hasNewPixelBuffer 恒 false → currentTexture 一直返回静态兜底帧(某些视频首帧是 glitch 打码帧,
        //   就一直显示打码头)。改用普通 AVPlayer + 手动循环(播到结尾 seek 回 0),output 绑在该 item 上能正常收帧。
        let p = AVPlayer(playerItem: item)
        p.isMuted = true                  // 壁纸静音
        p.actionAtItemEnd = .none
        player = p

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        if textureCache == nil {
            try? FileManager.default.removeItem(at: tmp)
            Log.write("VideoTexture: CVMetalTextureCache create failed")
            return nil
        }

        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.avLock.lock()
            self.player.seek(to: .zero)
            self.updateTransport()
            self.avLock.unlock()
        }

        // Track metadata may arrive after the first frame. Until then sample independently.
        Task { [weak self, asset = item.asset] in
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let track = tracks.first, let interval = try? await track.load(.minFrameDuration),
                  interval.isNumeric, interval.seconds > 0 else { return }
            self?.setFrameInterval(interval.seconds)
        }
        if visible { p.play() }
        Log.write("VideoTexture: loaded visible=\(visible) \(width)x\(height) (\(data.count) bytes)")
    }

    private func setFrameInterval(_ seconds: Double) {
        avLock.lock(); defer { avLock.unlock() }
        frameInterval = seconds
    }

    private let tmpURL: URL

    deinit {
        if let ob = loopObserver { NotificationCenter.default.removeObserver(ob) }
        // 审计修复 #2:清理也走同一锁,与可能在途的 currentTexture 互斥。
        avLock.lock()
        isPaused = true
        player.pause()
        pending.removeAll()
        lastRetention = nil
        avLock.unlock()
        try? FileManager.default.removeItem(at: tmpURL)
    }

    // 关键:必须持有 CVMetalTexture 父对象 + 其 CVPixelBuffer,直到 GPU 真正读完该帧。
    // MTLTexture 不 retain 这两者;一旦释放,CVMetalTextureCache 回收底层 IOSurface、
    // AVPlayerItemVideoOutput 的缓冲池复用同一块 surface 写入下一帧 → GPU 正读着旧帧
    // → 几何连续但颜色撕裂(竖直接缝)。
    // 正解:把本帧的 (cvTex, pb) 挂到渲染命令缓冲的 completion handler,GPU 读完才释放。
    private var pending: [(CVMetalTexture, CVPixelBuffer)] = []   // 本帧产出,待 attach

    /// 拉取当前时刻的视频帧 → MTLTexture。无新帧时返回上一帧。线程:渲染循环(后台)。
    func sampleClock(at hostTime: Double) -> VideoSampleClock {
        avLock.lock(); defer { avLock.unlock() }
        return VideoSampleClock(seconds: output.itemTime(forHostTime: hostTime).seconds,
                                duration: duration, frame: frameInterval, rate: player.rate, sought: sought)
    }

    func currentTexture(at hostTime: Double, mediaTime: Double? = nil) -> MTLTexture {
        // 审计修复 #2:整段持锁,保护对 output 的访问及 lastTexture/pending 的读写,
        // 与主线程 pause/resume/deinit 互斥。
        avLock.lock()
        defer { avLock.unlock() }
        let target = mediaTime.map { CMTime(seconds: $0, preferredTimescale: 600000) }
            ?? output.itemTime(forHostTime: hostTime)
        var display = CMTime.invalid
        guard target.isNumeric, output.hasNewPixelBuffer(forItemTime: target),
              let pb = output.copyPixelBuffer(forItemTime: target, itemTimeForDisplay: &display) else {
            return lastTexture
        }
        guard let cache = textureCache else { return lastTexture }

        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cvTexOut: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil,
            .bgra8Unorm, w, h, 0, &cvTexOut)
        guard status == kCVReturnSuccess, let cvTex = cvTexOut,
              let tex = CVMetalTextureGetTexture(cvTex) else {
            return lastTexture
        }
        let retention = (cvTex, pb)
        pending.append(retention)
        if pending.count > 4 { pending.removeFirst() }   // 兜底:attach 没被调到时不无限涨
        lastRetention = retention
        displayedTime = display.isNumeric ? display.seconds : nil
        lastTexture = tex
        return tex
    }

    /// 把本帧产出的视频缓冲挂到命令缓冲的完成回调,GPU 读完才释放(消除撕裂)。
    /// 即使本帧无新 pixelBuffer(复用了 lastTexture),也要保留 lastRetention 直到本帧命令缓冲完成,
    /// 防止前一个命令缓冲完成后 AVFoundation 提前回收 IOSurface 并在 GPU 仍采样 lastTexture 时覆写。
    /// 渲染引擎在 commit 前对每个视频图层调用。
    func attachRetention(to cmd: MTLCommandBuffer) {
        // 与 currentTexture() 对 pending/lastRetention 的读写使用同一把锁。只在锁内完成原子「交换」,
        // completion handler 的注册放在锁外,避免 Metal 驱动调用进入锁区。
        avLock.lock()
        var hold = pending
        pending.removeAll(keepingCapacity: true)
        if hold.isEmpty, let current = lastRetention {
            hold.append(current)
        }
        avLock.unlock()
        guard !hold.isEmpty else { return }
        cmd.addCompletedHandler { _ in _ = hold }   // 闭包持有到 GPU 完成,之后释放
    }

    /// 暂停/恢复(省电)。
    // 审计修复 #2:主线程调用,与后台 currentTexture 共用 player/output → 持锁。
    func pause() { avLock.lock(); isPaused = true; player.pause(); avLock.unlock() }
    func resume() { avLock.lock(); isPaused = false; updateTransport(); avLock.unlock() }
}
