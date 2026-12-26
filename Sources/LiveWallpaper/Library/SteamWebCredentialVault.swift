import Foundation
import Security
import LocalAuthentication

/// Steam 社区网页授权的持久凭据库。
///
/// WKWebsiteDataStore.default() 会持久化普通 Cookie，但 Steam 的 `sessionid` 常是会话 Cookie；
/// WebKit 网站进程重建、系统清理网站数据或应用升级后，它可能先于 `steamLoginSecure` 消失。
/// 用户明确完成网页授权后把最小认证 Cookie 集合保存到钥匙串。后台恢复仅使用无需交互的钥匙串权限。
///
/// 注意：延长的是本机 Cookie 的保留时间，不是 Steam 服务端令牌寿命。Steam 主动吊销令牌后，
/// 请求仍会返回 authenticationRequired，已拒绝的快照随即停止使用，下次显式授权时清理。
enum SteamWebCredentialVault {
    struct StoredCookie: Codable, Equatable {
        let name: String
        let value: String
        let domain: String
        let path: String
        let secure: Bool
        let httpOnly: Bool
        let expires: Date?
    }

    private static let service = "com.a55555.livewallpaper.steam-web-session"
    private static let account = "steamcommunity-cookies-v1"
    private static let retainedNames = [
        "sessionid", "steamLoginSecure", "steamRememberLogin", "steamMachineAuth", "browserid"
    ]

    static func save(cookies: [HTTPCookie], interactive: Bool) -> Bool {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard let data = encodeSnapshot(cookies: cookies) else {
            // 调用方要求保存空集合时，必须同时清除旧认证快照，不能让已被服务端拒绝的 token 留下来复活。
            return clear(interactive: interactive)
        }
        let dpStatus = upsert(data: data, useDataProtection: true, interactive: interactive)
        if dpStatus == errSecSuccess {
            if interactive {
                // 迁移成功后清理旧文件钥匙串中的历史副本，避免双写分叉。
                _ = legacyAccess(interactive: true) { deleteItem(useDataProtection: false, interactive: true) }
            }
            return true
        }
        if dpStatus == errSecMissingEntitlement {
            let legacyStatus = legacyAccess(interactive: interactive) {
                upsert(data: data, useDataProtection: false, interactive: interactive)
            }
            if legacyStatus != errSecSuccess {
                Log.write("SteamWebCredentialVault: Legacy keychain save failed (\(legacyStatus))")
            }
            return legacyStatus == errSecSuccess
        }
        let mode = interactive ? "save" : "background save"
        Log.write("SteamWebCredentialVault: Keychain \(mode) failed (\(dpStatus))")
        return false
    }

    static func loadCookies(interactive: Bool) -> [HTTPCookie]? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        var query = baseQuery(useDataProtection: true, interactive: interactive)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let dpStatus = SecItemCopyMatching(query as CFDictionary, &result)
        if dpStatus == errSecSuccess {
            guard let data = result as? Data else { return nil }
            return decodeSnapshot(data)
        }
        if dpStatus == errSecItemNotFound || dpStatus == errSecMissingEntitlement {
            var legacyQuery = baseQuery(useDataProtection: false, interactive: interactive)
            legacyQuery[kSecReturnData as String] = true
            legacyQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            var legacyResult: CFTypeRef?
            let legacyStatus = legacyAccess(interactive: interactive) {
                SecItemCopyMatching(legacyQuery as CFDictionary, &legacyResult)
            }
            if legacyStatus == errSecItemNotFound { return [] }
            if legacyStatus == errSecSuccess, let data = legacyResult as? Data {
                return decodeSnapshot(data)
            }
            Log.write("SteamWebCredentialVault: Keychain load failed (\(legacyStatus))")
            return nil
        }
        Log.write("SteamWebCredentialVault: Keychain load failed (\(dpStatus))")
        return nil
    }

    private static func clear(interactive: Bool) -> Bool {
        let dpStatus = deleteItem(useDataProtection: true, interactive: interactive)
        let dpOK = dpStatus == errSecSuccess || dpStatus == errSecItemNotFound || dpStatus == errSecMissingEntitlement
        if !dpOK {
            let mode = interactive ? "delete" : "background delete"
            Log.write("SteamWebCredentialVault: Keychain \(mode) failed (\(dpStatus))")
        }
        let legacyStatus = legacyAccess(interactive: interactive) {
            deleteItem(useDataProtection: false, interactive: interactive)
        }
        let legacyOK = legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound
        if !legacyOK {
            Log.write("SteamWebCredentialVault: Keychain legacy delete failed (\(legacyStatus))")
        }
        return dpOK && legacyOK
    }

    // Ad-hoc builds lack a data-protection access group. The file keychain's
    // prompt policy is process-wide, so serialize even interactive legacy calls.
    // Keep this scope synchronous and short. Never request UI on a failed ACL.
    private static let legacyLock = NSLock()
    static func legacyAccess(interactive: Bool, operation: () -> OSStatus) -> OSStatus {
        legacyLock.lock()
        defer { legacyLock.unlock() }
        if interactive { return operation() }
        var allowed: DarwinBoolean = false
        let status = SecKeychainGetUserInteractionAllowed(&allowed)
        guard status == errSecSuccess else { return status }
        guard allowed.boolValue else { return operation() }
        let disabled = SecKeychainSetUserInteractionAllowed(false)
        guard disabled == errSecSuccess else { return disabled }
        defer {
            if SecKeychainSetUserInteractionAllowed(true) != errSecSuccess {
                Log.write("SteamWebCredentialVault: could not restore keychain UI policy")
            }
        }
        return operation()
    }

    private static func upsert(data: Data, useDataProtection: Bool, interactive: Bool) -> OSStatus {
        let identity = baseQuery(useDataProtection: useDataProtection, interactive: interactive)
        var attributes: [String: Any] = [kSecValueData as String: data]
        if useDataProtection {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = identity
            for (key, value) in attributes { item[key] = value }
            return SecItemAdd(item as CFDictionary, nil)
        }
        return status
    }

    private static func deleteItem(useDataProtection: Bool, interactive: Bool) -> OSStatus {
        let query = baseQuery(useDataProtection: useDataProtection, interactive: interactive)
        return SecItemDelete(query as CFDictionary)
    }

    private static func baseQuery(useDataProtection: Bool, interactive: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if useDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        if useDataProtection && !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        return query
    }

    /// 纯函数入口供测试。仅保存 Steam Community 的最小认证 Cookie 集，不保存表单、密码或其它站点数据。
    static func encodeSnapshot(cookies: [HTTPCookie]) -> Data? {
        let stored = cookies.compactMap { cookie -> StoredCookie? in
            let domain = cookie.domain.lowercased()
            guard domain == "steamcommunity.com" || domain.hasSuffix(".steamcommunity.com"),
                  retainedNames.contains(where: { cookie.name == $0 || cookie.name.hasPrefix($0) }),
                  !cookie.value.isEmpty else { return nil }
            return StoredCookie(
                name: cookie.name,
                value: cookie.value,
                domain: cookie.domain,
                path: cookie.path.isEmpty ? "/" : cookie.path,
                secure: cookie.isSecure,
                httpOnly: cookie.isHTTPOnly,
                expires: cookie.expiresDate
            )
        }
        // 允许只保存 steamRememberLogin/steamMachineAuth/browserid。服务端明确拒绝旧认证令牌时，
        // 我们会删除 sessionid/steamLoginSecure，但保留“记住此设备”，让官方登录页尽量自动恢复账号。
        guard !stored.isEmpty else { return nil }
        return try? JSONEncoder().encode(stored)
    }

    /// 恢复会话 Cookie 时给其本地保留期，Steam 已设置的到期时间仍然生效。
    static func decodeSnapshot(_ data: Data, now: Date = Date()) -> [HTTPCookie] {
        guard let stored = try? JSONDecoder().decode([StoredCookie].self, from: data) else { return [] }
        let localRetention = now.addingTimeInterval(365 * 24 * 60 * 60)
        return stored.compactMap { item in
            if let expiry = item.expires, expiry <= now { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: item.name,
                .value: item.value,
                .domain: item.domain,
                .path: item.path,
                .secure: item.secure ? "TRUE" : "FALSE",
                // 只为原本没有到期时间的会话 Cookie 设置本机保留期。
                .expires: item.expires ?? localRetention,
            ]
            if item.httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            return HTTPCookie(properties: properties)
        }
    }
}
