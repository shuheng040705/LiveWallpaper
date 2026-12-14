import Foundation

/// 首页和已确认订阅入口共用同一下载偏好。Windows Steam 等待网页订阅成功。
enum WorkshopAcquisition {
    static func start(
        id: String,
        title: String,
        sizeBytes: Int64 = 0,
        subscriptionConfirmed: Bool = false
    ) {
        precondition(Thread.isMainThread)
        guard id.allSatisfy(\.isNumber), id.count >= 6 else { return }
        let destination = PreferencesStore.shared.libraryRoot.appendingPathComponent(id, isDirectory: true)
        guard !LocalWallpaperProbe.isReady(at: destination) else { return }

        let downloader = WorkshopDownloader.shared
        let backend = downloader.backend
        let currentSteamID = SteamWebSession.shared.steamID64

        if subscriptionConfirmed {
            SteamSubscriptionRegistry.markSubscribed(id)
            downloader.enqueue(
                id: id,
                title: title,
                sizeBytes: sizeBytes,
                backend: backend,
                expectedSteamID64: currentSteamID
            )
            return
        }

        if backend == .windowsSteam {
            // 先放一个可见占位任务，避免社区请求/网页授权期间按钮看起来“点了没反应”。
            downloader.enqueue(
                id: id,
                title: title,
                sizeBytes: sizeBytes,
                backend: backend,
                expectedSteamID64: currentSteamID,
                waitForSubscription: true
            )
            subscribeThenRelease(id: id)
        } else {
            // 两个独立下载后端无需先完成网页授权。
            downloader.enqueue(id: id, title: title, sizeBytes: sizeBytes, backend: backend)
            if backend == .steamCMD || SteamWebSession.shared.isAuthenticated { subscribeBestEffort(id: id) }
        }
    }

    static func retry(_ job: WorkshopDownloader.Job) {
        if job.needsSubscription {
            start(id: job.id, title: job.title, sizeBytes: job.totalBytes)
        } else {
            WorkshopDownloader.shared.enqueue(
                id: job.id, title: job.title, sizeBytes: job.totalBytes,
                expectedSteamID64: SteamWebSession.shared.steamID64 ?? job.expectedSteamID64
            )
        }
    }

    private static func subscribeThenRelease(id: String, authorizedOnce: Bool = false) {
        func release(_ error: String? = nil) {
            WorkshopDownloader.shared.beginReservedDownload(
                id: id, expectedSteamID64: SteamWebSession.shared.steamID64, error: error
            )
        }
        SteamSubscription.subscribe(id: id) { outcome in
            switch outcome {
            case .success:
                SteamWebSession.shared.refresh { _ in release() }
            case .authenticationRequired:
                guard !authorizedOnce else { release("Steam 社区授权未生效，请重新登录后重试"); return }
                SteamWebSession.shared.clearAuthenticationCookies {
                    SteamWebLoginWindowController.shared.authorize(workshopID: id) { authorized in
                        if authorized {
                            subscribeThenRelease(id: id, authorizedOnce: true)
                        } else {
                            release("已取消 Steam 社区授权，尚未开始下载")
                        }
                    }
                }
            case .failure(let message):
                release("Steam 订阅未确认，\(message)")
            }
        }
    }

    /// SteamCMD 路线不依赖网页 Cookie；订阅失败不能让已经开始的本地下载倒退。
    private static func subscribeBestEffort(id: String, authorizedOnce: Bool = false) {
        SteamSubscription.subscribe(id: id) { outcome in
            switch outcome {
            case .success:
                Log.write("WorkshopAcquisition \(id): 已同步 Steam 订阅")
            case .authenticationRequired:
                guard !authorizedOnce else {
                    Log.write("WorkshopAcquisition \(id): Steam 网页授权后仍未生效，保留本地下载")
                    return
                }
                SteamWebSession.shared.clearAuthenticationCookies {
                    SteamWebLoginWindowController.shared.authorize(workshopID: id) { authorized in
                        if authorized { subscribeBestEffort(id: id, authorizedOnce: true) }
                    }
                }
            case .failure(let message):
                Log.write("WorkshopAcquisition \(id): 本地下载继续，Steam 订阅暂未同步 — \(message)")
            }
        }
    }
}
