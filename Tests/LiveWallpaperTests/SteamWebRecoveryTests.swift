import XCTest
import Combine
import Security
import WebKit
@testable import LiveWallpaper

final class SteamWebRecoveryTests: XCTestCase {
    private let account = "76561198000000001"
    private let domain = "SteamRecovery." + UUID().uuidString
    private lazy var settings = UserDefaults(suiteName: domain)!

    override func tearDown() {
        settings.removePersistentDomain(forName: domain)
        super.tearDown()
    }

    private func login(_ suffix: String) -> HTTPCookie {
        HTTPCookie(properties: [.name: "steamLoginSecure", .value: account + "%7C%7C" + suffix,
            .domain: ".steamcommunity.com", .path: "/", .secure: "TRUE",
            .expires: Date().addingTimeInterval(3600)])!
    }

    @MainActor
    func testEarlyLossRetiresSnapshotButAllowsSteamToRenewAfterFailedBackup() async throws {
        let browser = WKWebsiteDataStore.nonPersistent()
        let jar = browser.httpCookieStore
        let old = login("old"), fresh = login("fresh")
        let csrf = try XCTUnwrap(HTTPCookie(properties: [.name: "sessionid", .value: "fixture",
            .domain: ".steamcommunity.com", .path: "/", .secure: "TRUE",
            .expires: Date().addingTimeInterval(3600)]))
        await jar.setCookie(old)
        await jar.setCookie(csrf)
        let backup = expectation(description: "Background backup unavailable")
        let recovered = expectation(description: "Steam issues the replacement cookie")
        var attempts = 0
        let session = SteamWebSession(cookieStore: { jar }, defaults: settings,
            loadSilently: { XCTFail("Do not replay the removed login"); return [old, csrf] },
            saveSilently: { cookies in
                if SteamSubscription.communityLoginCookie(in: cookies)?.value == old.value { backup.fulfill() }
                return false
            }, loadWorkshop: {
                attempts += 1
                let current = await jar.allCookies()
                XCTAssertNil(SteamSubscription.communityLoginCookie(in: current))
                await jar.setCookie(fresh)
                return true
            })
        await session.resumeRememberedSession()
        await fulfillment(of: [backup], timeout: 2)
        XCTAssertTrue(session.isAuthenticated)
        let observation = session.$isAuthenticated.removeDuplicates().dropFirst().sink { signedIn in
            if signedIn { recovered.fulfill() }
        }
        await jar.deleteCookie(old)
        await fulfillment(of: [recovered], timeout: 4)
        observation.cancel()
        XCTAssertEqual(session.steamID64, account)
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(settings.bool(forKey: "steamWebWebsiteSignedOut"))
        XCTAssertTrue(settings.bool(forKey: "steamWebCredentialSnapshotInvalidated"))
        let current = await jar.allCookies()
        XCTAssertEqual(SteamSubscription.communityLoginCookie(in: current)?.value, fresh.value)
    }

    @MainActor
    func testLoadedAnonymousPageRetriesWithLimitThenReconnectCanResume() async throws {
        let browser = WKWebsiteDataStore.nonPersistent()
        settings.set(account, forKey: "steamWebLastAuthenticatedAccount")
        let exhausted = expectation(description: "Last scheduled attempt")
        var attempts = 0
        let fresh = login("new")
        let session = SteamWebSession(cookieStore: { browser.httpCookieStore }, defaults: settings,
            retryDelays: [0.02, 0.03], loadWorkshop: {
                attempts += 1
                if attempts == 3 { exhausted.fulfill() }
                if attempts == 4 { await browser.httpCookieStore.setCookie(fresh) }
                return true
            })
        await session.resumeRememberedSession()
        await fulfillment(of: [exhausted], timeout: 2)
        try await Task.sleep(for: .milliseconds(100))
        await session.resumeRememberedSession()
        XCTAssertEqual(attempts, 3)
        XCTAssertFalse(session.isAuthenticated)
        await session.resumeAfterInterruption()
        XCTAssertTrue(session.isAuthenticated)
        XCTAssertEqual(attempts, 4)
    }

    @MainActor
    func testWakeDetectsLostLoginWithoutWebKitObserverCallback() async {
        let browser = WKWebsiteDataStore.nonPersistent()
        let old = login("old"), fresh = login("fresh")
        await browser.httpCookieStore.setCookie(old)
        var attempts = 0
        let session = SteamWebSession(cookieStore: { browser.httpCookieStore }, defaults: settings,
            loadWorkshop: {
                attempts += 1
                await browser.httpCookieStore.setCookie(fresh)
                return true
            })
        await session.prepareForWorkshop()
        browser.httpCookieStore.remove(session)
        await browser.httpCookieStore.deleteCookie(old)
        XCTAssertTrue(session.isAuthenticated)
        await session.resumeAfterInterruption()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(session.isAuthenticated)
        XCTAssertFalse(session.isChecking)
    }

    @MainActor
    func testExplicitLogoutCancelsRetryAndSurvivesWakeAndRelaunch() async throws {
        let browser = WKWebsiteDataStore.nonPersistent()
        settings.set(account, forKey: "steamWebLastAuthenticatedAccount")
        var attempts = 0
        let session = SteamWebSession(cookieStore: { browser.httpCookieStore }, defaults: settings,
            retryDelays: [0.05], loadWorkshop: { attempts += 1; return false })
        await session.resumeRememberedSession()
        XCTAssertTrue(session.websiteUnavailable)
        session.updateFromWebsite(cookies: [], afterLogout: true)
        try await Task.sleep(for: .milliseconds(120))
        await session.resumeAfterInterruption()
        let fresh = SteamWebSession(cookieStore: { browser.httpCookieStore }, defaults: settings,
            loadSilently: { XCTFail("Explicit logout must block snapshot restoration"); return [] },
            loadWorkshop: { XCTFail("Explicit logout must block automatic navigation"); return false })
        await fresh.resumeAfterInterruption()
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(fresh.isAuthenticated)
    }

    @MainActor
    func testLogoutCookieRemovalBeforeRedirectStillBlocksRecovery() async {
        let browser = WKWebsiteDataStore.nonPersistent()
        let old = login("old")
        await browser.httpCookieStore.setCookie(old)
        let session = SteamWebSession(cookieStore: { browser.httpCookieStore }, defaults: settings,
            loadWorkshop: { XCTFail("Interrupted logout must stay signed out"); return true })
        await session.prepareForWorkshop()
        session.logoutPending = true
        await browser.httpCookieStore.deleteCookie(old)
        let signedIn = await withCheckedContinuation { result in
            session.refresh { result.resume(returning: $0) }
        }
        XCTAssertFalse(signedIn)
        session.logoutPending = false // the final redirect failed
        await session.resumeAfterInterruption()
        XCTAssertTrue(settings.bool(forKey: "steamWebWebsiteSignedOut"))
    }

    @MainActor
    func testLogoutRequiresSteamOriginAndPost() throws {
        func logout(_ address: String, method: String = "POST") throws -> Bool {
            var request = URLRequest(url: try XCTUnwrap(URL(string: address)))
            request.httpMethod = method
            return SteamWorkshopBrowser.isLogoutRequest(request)
        }
        XCTAssertTrue(try logout("https://steamcommunity.com/login/logout/"))
        XCTAssertTrue(try logout("https://store.steampowered.com/login/logout"))
        XCTAssertFalse(try logout("https://steamcommunity.com/login/logout/", method: "GET"))
        XCTAssertFalse(try logout("https://steamcommunity.com.example.org/login/logout"))
        XCTAssertFalse(try logout("https://steamcommunity.com/login/home/"))
    }

    func testLegacyAccessRestoresPromptPolicyEvenOnFailure() {
        var before: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&before), errSecSuccess)
        let status = SteamWebCredentialVault.legacyAccess(interactive: false) {
            var allowed: DarwinBoolean = true
            XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
            XCTAssertFalse(allowed.boolValue)
            return errSecInteractionNotAllowed
        }
        XCTAssertEqual(status, errSecInteractionNotAllowed)
        var after: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&after), errSecSuccess)
        XCTAssertEqual(before.boolValue, after.boolValue)
    }
}
