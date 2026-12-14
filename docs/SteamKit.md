# SteamKit 原生下载

在 LiveWallpaper 的「设置 → 创意工坊下载」中选择「SteamKit 原生下载」。首次使用时点「扫码登录」，也可以在首次下载时扫码。请用拥有 Wallpaper Engine 的账号，在 Steam 手机应用的 Steam 令牌中扫码并核对登录请求。

若希望复用授权，可在扫码窗口中先填写 Steam 登录名。若扫码后未识别出登录名，可在同一设置页补填。登录名只用于匹配本机授权。留空时可能需要再次扫码。授权失效时请重新扫码并重试任务。登录授权由随包组件在本机独立保存，清空登录名不会撤销授权。应用不会读取 SteamCMD 或 Windows Steam 的登录数据。请勿将二维码或授权文件附在问题报告中。

## 下载行为

- 每个任务在入队时固定下载方式。SteamKit 不要求启动 Windows Steam、Wine 或 SteamCMD，失败时不会自动改用另一种方式。
- 下载组件为 [DepotDownloader 3.4.0](https://github.com/SteamRE/DepotDownloader/tree/DepotDownloader_3.4.0)。通过 SteamKit2 访问工坊项目，单任务最多并行下载 6 个分块。重试时复用相同暂存目录并校验已有数据，能复用的进度取决于组件保留的文件。
- 下载成功且通过本地壁纸完整性检查才导入。取消或失败不会把暂存目录作为已安装壁纸显示。
- 网页订阅授权独立于扫码登录。已有网页授权时沿用原有订阅流程。原生下载暂不自动更新已安装壁纸。

## 启动与连接复用

- 优先使用 SteamKit 的默认服务器和有效期内的 Steam 服务器目录缓存。旧目录在后台刷新，目录接口不可用时仍可尝试连接。
- 已设置登录名时，打开壁纸库会预连接。每个后台进程一次处理一个工坊编号，使用单独的任务目录。最多保留一个空闲连接，空闲 180 秒退出。并行任务无需等待其他壁纸传输完成。
- 连接和登录阶段最多等待 25 秒，出现二维码后给用户最多 240 秒。等待清单期间 60 秒没有输出会中止。传输期间单独计算无进度超时。失败或取消后丢弃当前连接，切换账号后不会复用旧账号连接。
- 日志只记录阶段和耗时。提交任务耗时从下载线程取得任务算起，到发出工坊编号为止，不含后续获取清单和传输文件耗时。

## 开发验证

构建脚本在 .build 下准备 .NET SDK 9.0.321（校验 SHA-512），从固定的 DepotDownloader 3.4.0 提交导出源码，应用 tools/DepotDownloader-worker.patch 并构建独立的 macOS 组件。源码、修改和许可证随应用打包。首次构建需联网获取 SDK、源码与 NuGet 依赖，运行时无需单独安装 .NET。

```sh
NO_DEPLOY=1 bash build.sh release
codesign --verify --deep --strict LiveWallpaper.app
LW_TEST_STEAMKIT_EXE="$PWD/LiveWallpaper.app/Contents/Helpers/DepotDownloader" swift test --filter SteamKitDownloadTests
```

网络测试使用独立临时目录，收到二维码并检查定位图案后即取消。其余测试使用模拟下载器，覆盖参数、状态解析、取消和导入。实际下载需在应用里授权，再选择一个尚未安装的工坊项目，确认任务完成且壁纸可用。

完成应用内授权后，可设置环境变量 `LW_STEAMKIT_IMPORT_ID` 为自己已安装的工坊编号，再执行 `swift test --filter testLiveSteamKitImportIfRequested`。可同时设置第二个不同的编号 `LW_STEAMKIT_SECOND_ID` 来测试连续下载。此测试使用 /Applications/LiveWallpaper.app 内的组件和已授权的 SteamKit 账号，通过真实下载队列导入临时库，不修改订阅。请勿与同一编号的实际下载同时执行。测试会在发现已有暂存内容时跳过。
