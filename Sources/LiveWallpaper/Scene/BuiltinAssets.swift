import Foundation

/// Wallpaper Engine 本体自带的共享资源(粒子贴图、内置着色器),不随用户下载的壁纸分发,
/// 而是放在 WE 安装目录的 assets/ 下、且是**已解包**的普通文件树。
/// 用作纹理/着色器解析的回退源:壁纸 pkg 里找不到时来这里找。
///
/// 关键路径规律(实测):粒子贴图引用 "particle/fog/fog1" → assets/materials/particle/fog/fog1.tex
/// (即 ref 解析为 materials/<ref>.tex)。assets 下无 textures/ 目录,所有 .tex 都在 materials/ 里。
final class BuiltinAssets {
    static let shared = BuiltinAssets()

    private let lock = NSLock()
    private var _root: URL?    // assets/ 根
    private var texIndex: [String: String] = [:]   // basename "fog1.tex" -> 相对 assets/ 的路径
    private var indexed = false

    var root: URL? { lock.withLock { _root } }

    private init() { resolveRoot() }

    /// (重新)确定 assets 根目录。设置页改了路径后调用。
    func resolveRoot() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // 0) app 包内打包的 assets(无需任何系统权限,优先,避免「文稿」TCC 弹窗);
        // 1) 设置里指定的;2) ~/Documents/assets;3) CrossOver bottle 里的 WE 本体。
        var candidates: [String] = []
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("assets").path {
            candidates.append(bundled)
        }
        candidates.append(contentsOf: [
            PreferencesStore.shared.weAssetsPath,
            "\(home)/Documents/assets",
            "\(home)/Library/Application Support/CrossOver/Bottles/Steam/drive_c/Program Files (x86)/Steam/steamapps/common/wallpaper_engine/assets"
        ].compactMap { $0 })
        let resolved = candidates.first { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        lock.lock()
        _root = resolved
        texIndex.removeAll()
        indexed = false
        lock.unlock()
        Log.write("BuiltinAssets: root = \(resolved?.path ?? "NOT FOUND")")
    }

    /// 当前根是否有效(供设置页显示状态)。
    var isAvailable: Bool { lock.withLock { _root != nil } }

    /// 规范化并校验外部传入的相对路径:拒绝空路径、前导 `/`、NUL 字节及任何 `..` 路径段。
    private static func sanitizeRelativePath(_ raw: String) -> String? {
        let cleaned = raw.replacingOccurrences(of: "\\", with: "/")
        guard !cleaned.isEmpty,
              !cleaned.hasPrefix("/"),
              !cleaned.contains("\0") else { return nil }
        let parts = cleaned.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains("..") else { return nil }
        return cleaned
    }

    /// 在指定根目录下构造安全子路径 URL,并验证标准化后仍严格位于该目录内。
    private static func safeURL(under base: URL, relativePath: String) -> URL? {
        guard let cleaned = sanitizeRelativePath(relativePath) else { return nil }
        let baseStd = base.standardizedFileURL.path
        let prefix = baseStd.hasSuffix("/") ? baseStd : baseStd + "/"
        let candidate = base.appendingPathComponent(cleaned).standardizedFileURL
        guard candidate.path.hasPrefix(prefix) else { return nil }
        return candidate
    }

    /// 解析一个纹理引用(如 "particle/fog/fog1" 或基名 "snowflake")到 .tex 字节。
    func textureData(forReference ref: String) -> Data? {
        guard let root, let cleaned = Self.sanitizeRelativePath(ref) else { return nil }
        // 1) materials/<ref>.tex(主要规律)
        if let u = Self.safeURL(under: root, relativePath: "materials/\(cleaned).tex"),
           let d = try? Data(contentsOf: u) { return d }
        // 2) <ref>.tex(以防个别引用已含前缀)
        if let u = Self.safeURL(under: root, relativePath: "\(cleaned).tex"),
           let d = try? Data(contentsOf: u) { return d }
        // 3) 按基名在索引里找(覆盖 nature/rain1 写成 rain1 之类)
        let base = (cleaned as NSString).lastPathComponent
        guard !base.isEmpty, base != ".", base != ".." else { return nil }
        if let hit = lookupIndexedPath(forBasename: base + ".tex"),
           let u = Self.safeURL(under: hit.root, relativePath: hit.rel) {
            return try? Data(contentsOf: u)
        }
        return nil
    }

    /// 读取一个内置字体(WE assets/fonts/ 下;文本层 font 引用如 "fonts/Atami-Regular.otf"——
    /// 这些字体不在壁纸 pkg 里,而在 WE 本体 assets/fonts/,是时钟/文字显示原版字体的来源)。
    func fontData(forReference ref: String) -> Data? {
        guard let cleaned = Self.sanitizeRelativePath(ref) else { return nil }
        let base = (cleaned as NSString).lastPathComponent
        let validBase = !base.isEmpty && base != "." && base != ".."
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // 字体常不在打包 assets(只打包了 materials/shaders),故搜全部候选根:
        // 选定 root + 打包 + 设置指定 + ~/Documents/assets + CrossOver WE 本体。
        var roots: [String] = []
        if let r = root?.path { roots.append(r) }
        if let b = Bundle.main.resourceURL?.appendingPathComponent("assets").path { roots.append(b) }
        roots.append(contentsOf: [
            PreferencesStore.shared.weAssetsPath,
            "\(home)/Documents/assets",
            "\(home)/Library/Application Support/CrossOver/Bottles/Steam/drive_c/Program Files (x86)/Steam/steamapps/common/wallpaper_engine/assets"
        ].compactMap { $0 })
        for r in roots {
            let ru = URL(fileURLWithPath: r)
            if let u = Self.safeURL(under: ru, relativePath: cleaned),
               let d = try? Data(contentsOf: u) { return d }        // <ref>(含 fonts/ 前缀)
            if validBase,
               let u = Self.safeURL(under: ru, relativePath: "fonts/\(base)"),
               let d = try? Data(contentsOf: u) { return d }        // fonts/<基名>
        }
        return nil
    }

    /// 读取一个内置着色器源码(相对 shaders/,如 "effects/waterflow.frag" 或 "genericimage4.frag")。
    func shaderSource(_ relativePath: String) -> String? {
        guard let root,
              let url = Self.safeURL(under: root.appendingPathComponent("shaders"), relativePath: relativePath) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 读取纹理的精灵表边车(<ref>.tex-json)字节。
    func textureSidecar(forReference ref: String) -> Data? {
        guard let root, let cleaned = Self.sanitizeRelativePath(ref) else { return nil }
        if let u = Self.safeURL(under: root, relativePath: "materials/\(cleaned).tex-json"),
           let d = try? Data(contentsOf: u) { return d }
        if let u = Self.safeURL(under: root, relativePath: "\(cleaned).tex-json"),
           let d = try? Data(contentsOf: u) { return d }
        let base = (cleaned as NSString).lastPathComponent
        guard !base.isEmpty, base != ".", base != ".." else { return nil }
        if let hit = lookupIndexedPath(forBasename: base + ".tex"),
           let u = Self.safeURL(under: hit.root, relativePath: hit.rel + "-json") {
            return try? Data(contentsOf: u)
        }
        return nil
    }

    private func lookupIndexedPath(forBasename base: String) -> (root: URL, rel: String)? {
        var indexedCount: Int? = nil
        let result: (root: URL, rel: String)? = lock.withLock {
            guard let root = _root else { return nil }
            if !indexed {
                indexedCount = buildIndexLocked(root: root)
            }
            guard let rel = texIndex[base] else { return nil }
            return (root, rel)
        }
        if let count = indexedCount {
            Log.write("BuiltinAssets: indexed \(count) builtin textures")
        }
        return result
    }

    private func buildIndexLocked(root: URL) -> Int {
        indexed = true
        let baseLen = root.path.hasSuffix("/") ? root.path.count : root.path.count + 1
        // 扫 materials/(主)+ effects/(内置特效自带的相位/法线/流向贴图,如 waterflow 的 g_Texture2=
        // "effects/waterflowphase"、waterripple 的法线图等。它们引用名是 "effects/<x>",但真实文件埋在
        // effects/<fx>/materials/effects/<x>.tex —— materials/ 下找不到 → 必须把 effects/ 也纳入基名索引,
        // 否则相位/法线槽退白 → 屋檐水流不流、涟漪/晃动等位移类特效在打包后全失效)。materials 先扫,同名以其为准。
        for sub in ["materials", "effects"] {
            let dir = root.appendingPathComponent(sub)
            guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let u as URL in en where u.pathExtension == "tex" {
                let name = u.lastPathComponent
                if texIndex[name] == nil, u.path.count > baseLen {
                    texIndex[name] = String(u.path.dropFirst(baseLen))
                }
            }
        }
        return texIndex.count
    }
}
