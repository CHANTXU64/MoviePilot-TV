import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SessionPlaintextConsentTests: XCTestCase {
  private let server = "https://session-refresh-tests.local"
  private let keychain = TestKeychain()
  private lazy var defaults: UserDefaults = {
    let suite = "SessionPlaintextConsentTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return UserDefaults(suiteName: suite)!
  }()

  private func launch() -> APIService {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    let store = SessionStore(defaults: defaults, keychain: keychain)
    let manager = SessionManager(store: store, sessionConfiguration: configuration)
    addTeardownBlock { @MainActor in _ = manager }
    return manager.current
  }

  private func install(
    _ service: APIService, id: Int? = 1, admin: Bool = false, url: String? = nil,
    token: String = "token", password: String = "secret"
  ) {
    let user = Token(
      access_token: token, token_type: "bearer", super_user: FlexibleBool(admin),
      permissions: ["search": true], user_id: id, user_name: "viewer", avatar: nil)
    service.sessionManager.replaceSession(
      baseURL: url ?? server, token: token, currentUser: user, username: "viewer",
      password: password, persist: true, verifiedPermissions: true,
      source: .renewal, check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
  }

  private func respond(_ service: APIService, allow: Bool) throws {
    let request = try XCTUnwrap(service.sessionManager.pendingPlaintextConsent)
    service.sessionManager.respondToPlaintextConsent(request, allow: allow)
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
  }

  private func login(_ service: APIService) async {
    let model = LoginViewModel(manager: service.sessionManager)
    model.serverURL = server + "/"
    model.username = "test-user"
    model.password = "test-password"
    let success = await model.login()
    XCTAssertTrue(success)
    XCTAssertNil(service.sessionManager.loginDraft)
  }

  private func assertNoPlaintext(file: StaticString = #filePath, line: UInt = #line) {
    for key in ["sessionRecord.v2", "accessToken", "currentUser", "password"] {
      XCTAssertNil(defaults.object(forKey: key), key, file: file, line: line)
    }
    let json = defaults.string(forKey: "loginDraft.v1") ?? ""
    XCTAssertFalse(json.contains("password"), file: file, line: line)
  }

  func testPresentedConsentUsesLiveScopeAndQueuesPermissionWarning() async throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    let model = ContentViewModel(manager: service.sessionManager, warningDefaults: defaults)
    let host = UIHostingController(rootView: Color.clear
      .modifier(SessionAlerts(viewModel: model))
      .environment(\.scenePhase, .active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func waitForAlert(containing text: String) async throws -> UIAlertController {
      let deadline = ContinuousClock.now.advanced(by: .seconds(5))
      while ContinuousClock.now < deadline {
        if let alert = host.presentedViewController as? UIAlertController,
          alert.message?.contains(text) == true, !alert.isBeingPresented, !alert.isBeingDismissed
        {
          return alert
        }
        try await Task.sleep(for: .milliseconds(30))
      }
      XCTFail("未呈现包含「\(text)」的弹窗")
      throw URLError(.timedOut)
    }

    install(service, admin: true)
    let adminAlert = try await waitForAlert(containing: "此服务器上所有账号")
    XCTAssertEqual(Set(adminAlert.actions.compactMap(\.title)), ["明文保存", "不保存"])
    XCTAssertEqual(adminAlert.actions.first(where: { $0.title == "不保存" })?.style, .cancel)
    // 外部入口要能等到弹窗关闭，交接期间保留问题，既不代答也不阻断导航。
    let prompt = try XCTUnwrap(service.sessionManager.pendingPlaintextConsent)
    let payload = TopShelfRoutePayload(
      sessionID: service.session.imageNamespace, entryOrigin: .recommend,
      accountKey: service.session.account?.shelfKey, source: "themoviedb", mediaID: nil, mediaIDPrefix: nil, tmdbID: 42,
      doubanID: nil, bangumiID: nil, anilistID: nil, imdbID: nil, tvdbID: nil,
      title: "测试影片", type: "电影", year: nil, season: nil, posterPath: nil,
      collectionID: nil, overview: nil, voteAverage: nil)
    model.handleTopShelfURL(
      try TopShelfDeepLink.url(for: payload), router: TopShelfNavigationRouter(store: nil))
    XCTAssertTrue(model.needsTopShelfResume)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while host.presentedViewController != nil && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(30))
    }
    XCTAssertNil(host.presentedViewController)
    XCTAssertEqual(service.sessionManager.pendingPlaintextConsent, prompt)
    assertNoPlaintext()
    let route = try XCTUnwrap(model.topShelfRoute)
    model.advanceTopShelfHandoff()
    XCTAssertEqual(model.recommendNavigation.topEntryID, route.id)
    model.finishTopShelfOpening(id: route.id)
    _ = try await waitForAlert(containing: "此服务器上所有账号")

    install(service, id: 2)
    let ordinaryAlert = try await waitForAlert(containing: "当前账号的密码")
    XCTAssertFalse(ordinaryAlert.message?.contains("所有账号") == true)
    try respond(service, allow: false)
    let warning = try XCTUnwrap(model.accountPermissionWarning)
    let permissionAlert = try await waitForAlert(containing: warning.message)
    XCTAssertEqual(permissionAlert.title, warning.title)
  }

  func testLoginFailureToSaveDoesNotResurrectUndeletableCredentialsWhenUnanswered() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    keychain.canWrite = true
    install(service, id: 8, token: "old")
    let oldMarker = try XCTUnwrap(service.sessionManager.store.loadMarker())
    keychain.canWrite = false
    keychain.canDelete = false

    await login(service)
    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.storedCredentialsForTesting.password, "test-password")
    XCTAssertNotNil(service.sessionManager.pendingPlaintextConsent)
    XCTAssertNotNil(keychain.items["sessionRecord.v2"])
    let marker = try XCTUnwrap(service.sessionManager.store.loadMarker())
    XCTAssertGreaterThan(marker.revision, oldMarker.revision)
    XCTAssertEqual(marker.storage, .tombstone)
    assertNoPlaintext()

    let restarted = launch()
    XCTAssertFalse(restarted.isLoggedIn)
    let model = LoginViewModel(manager: restarted.sessionManager)
    XCTAssertEqual(model.serverURL, server)
    XCTAssertEqual(model.username, "test-user")
    XCTAssertEqual(model.password, "")
    XCTAssertTrue(model.showsUnsavedSessionNotice)
  }

  func testLoginAllowsSavingLatestCredentialsAndSettingsRevokeWithoutLogout() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    await login(service)
    let originalSettings = SystemViewModel(apiService: service)
    XCTAssertEqual(originalSettings.storageDescription, "仅本次登录有效")
    let prompt = try XCTUnwrap(service.sessionManager.pendingPlaintextConsent)
    XCTAssertFalse(prompt.isServerWide)
    install(service, token: "new", password: "new-secret")
    // 权限已变，保存提示沿用同一次登录，设置页则随客户端重建。
    let settings = SystemViewModel(apiService: service)
    XCTAssertEqual(service.sessionManager.pendingPlaintextConsent, prompt)
    let snapshot = service.sessionSnapshot()
    service.sessionManager.respondToPlaintextConsent(prompt, allow: true)
    XCTAssertEqual(originalSettings.storageDescription, "未登录")
    XCTAssertEqual(originalSettings.plaintextPermission, .none)
    XCTAssertNil(originalSettings.storageLocation)
    originalSettings.revokePlaintextConsent(for: snapshot)
    XCTAssertEqual(settings.storageLocation, .userDefaults, "旧页面不能撤回当前页面的授权")
    XCTAssertEqual(settings.storageDescription, "明文保存")
    XCTAssertEqual(settings.plaintextPermission, .account)
    XCTAssertNil(defaults.object(forKey: "loginDraft.v1"))
    let record = try XCTUnwrap(defaults.string(forKey: "sessionRecord.v2"))
    let saved = try JSONDecoder().decode(StoredSessionRecord.self, from: Data(record.utf8))
    XCTAssertEqual(saved.token, "new")
    XCTAssertEqual(saved.password, "new-secret")
    XCTAssertEqual(saved.currentUser?.access_token, "")

    settings.revokePlaintextConsent(for: snapshot)
    XCTAssertTrue(service.isSessionUnchanged(from: snapshot))
    XCTAssertEqual(service.token, "new")
    XCTAssertEqual(settings.plaintextPermission, .none)
    XCTAssertEqual(settings.storageDescription, "仅本次登录有效")
    assertNoPlaintext()
    let restarted = launch()
    XCTAssertFalse(restarted.isLoggedIn)
    XCTAssertEqual(restarted.sessionManager.loginDraft?.reason, .sessionNotSaved)
    await login(restarted)
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
  }

  func testDeclineAllowsBackgroundRenewalWithoutPromptUntilNextLogin() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    await login(service)
    try respond(service, allow: false)
    _ = try await service.sessionManager.reloginStoredSession()
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()
    let restarted = launch()
    XCTAssertFalse(restarted.isLoggedIn)
    await login(restarted)
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
    try respond(restarted, allow: false)
    install(restarted, id: 2)
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
  }

  func testLoginPageAsksAgainAfterLogoutAndReauthenticationInSameProcess() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    await login(service)
    try respond(service, allow: false)
    _ = try await service.sessionManager.reloginStoredSession()
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)

    service.sessionManager.logout()
    await login(service)
    assertNoPlaintext()
    try respond(service, allow: true)
    service.sessionManager.revokePlaintextConsent(for: service.sessionSnapshot())
    service.sessionManager.requireReauthentication(reason: .mfaUnsupported)
    let form = LoginViewModel(manager: service.sessionManager)
    XCTAssertTrue(form.showsMFAUnsupportedNotice)
    XCTAssertEqual(form.username, "test-user")
    XCTAssertEqual(form.password, "")
    await login(service)
    assertNoPlaintext()
    XCTAssertNotNil(service.sessionManager.pendingPlaintextConsent)
  }

  func testDeclineOrRevokeKeepsCurrentSessionInMemoryIfKeychainRecoversDuringRenewal() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    for revoke in [false, true] {
      let sessionRoot = launch().sessionManager!
      var service: APIService { sessionRoot.current }
      keychain.canWrite = false
      await login(service)
      try respond(service, allow: revoke)
      if revoke { service.sessionManager.revokePlaintextConsent(for: service.sessionSnapshot()) }
      keychain.canWrite = true
      _ = try await service.sessionManager.reloginStoredSession()
      XCTAssertTrue(service.isLoggedIn)
      XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
      XCTAssertEqual(service.sessionManager.storageLocation, .tombstone)
      XCTAssertFalse(launch().isLoggedIn)
    }
  }

  func testPermissionRefreshFailureAsksAndDeclineSurvivesAnotherRelogin() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    keychain.canWrite = true
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    await login(service)
    let settings = SystemViewModel(apiService: service)
    XCTAssertEqual(settings.storageDescription, "钥匙串保存")
    keychain.canWrite = false
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.currentUser?.user_name, "token-only-user")
    XCTAssertEqual(settings.storageDescription, "未登录", "旧页面不跟随已撤权的新实例")
    XCTAssertEqual(SystemViewModel(apiService: service).storageDescription, "仅本次登录有效")
    try respond(service, allow: false)
    _ = try await service.sessionManager.reloginStoredSession()
    XCTAssertEqual(service.currentUser?.user_name, "test-user")
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()
    XCTAssertFalse(launch().isLoggedIn)
  }

  func testPermissionVerificationCanRequestConsentWithoutReplacingTheSession() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    keychain.canWrite = true
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    let user = Token(
      access_token: "old-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 1, user_name: "token-only-user", avatar: nil)
    service.sessionManager.replaceSession(
      baseURL: server, token: user.access_token, currentUser: user,
      username: "viewer", password: "secret", persist: true,
      check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    let snapshot = service.sessionSnapshot()
    XCTAssertNil(service.sessionManager.recordFormatVersion)
    keychain.canWrite = false
    await service.refreshCurrentUserForStartup()
    XCTAssertTrue(service.isSessionUnchanged(from: snapshot))
    assertNoPlaintext()
    try respond(service, allow: true)
    let restored = launch()
    XCTAssertEqual(restored.sessionManager.recordFormatVersion, StoredSessionRecord.featurePermissionsVersion)
    XCTAssertEqual(restored.currentUser, user)
  }

  func testPersonalConsentSurvivesLogoutAndIsScopedToNormalizedServerAndUserID() throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    install(service, url: "  \(server)/mp/  ")
    try respond(service, allow: true)
    service.sessionManager.logout()
    let restarted = launch()
    install(restarted, url: server + "/mp")
    XCTAssertNil(restarted.sessionManager.pendingPlaintextConsent)
    XCTAssertEqual(restarted.sessionManager.storageLocation, .userDefaults)
    install(restarted, id: 2, url: server + "/mp")
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()
    install(restarted, url: server + "/other")
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()
    install(restarted, url: "https://other.local/mp")
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()
  }

  func testServerConsentIsInheritedAndOnlyAdministratorCanRevokeIt() throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    install(service, admin: true)
    XCTAssertTrue(try XCTUnwrap(service.sessionManager.pendingPlaintextConsent).isServerWide)
    try respond(service, allow: true)
    service.sessionManager.logout()
    let restarted = launch()
    install(restarted, id: 2)
    let settings = SystemViewModel(apiService: restarted.sessionManager.current)
    XCTAssertEqual(settings.plaintextPermission, .inherited)
    XCTAssertNil(restarted.sessionManager.pendingPlaintextConsent)
    restarted.sessionManager.revokePlaintextConsent(for: restarted.sessionManager.current.sessionSnapshot())
    XCTAssertEqual(settings.plaintextPermission, .inherited)
    XCTAssertNotNil(defaults.object(forKey: "sessionRecord.v2"))
    install(restarted, id: 2, url: "https://other.local")
    XCTAssertNotNil(restarted.sessionManager.pendingPlaintextConsent)
    install(restarted, admin: true)
    XCTAssertEqual(settings.plaintextPermission, .none, "旧页面不能获得新管理员的撤回权限")
    let adminSettings = SystemViewModel(apiService: restarted.sessionManager.current)
    XCTAssertEqual(adminSettings.plaintextPermission, .server)
    restarted.sessionManager.revokePlaintextConsent(for: restarted.sessionManager.current.sessionSnapshot())
    XCTAssertEqual(adminSettings.plaintextPermission, .none)
    assertNoPlaintext()
    let afterRevocation = launch()
    XCTAssertFalse(afterRevocation.isLoggedIn)
    install(afterRevocation, id: 2)
    XCTAssertNotNil(afterRevocation.sessionManager.pendingPlaintextConsent)
  }

  func testStaleConfirmationCannotGrantAnotherSessionOrExpandScope() throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    install(service)
    let first = try XCTUnwrap(service.sessionManager.pendingPlaintextConsent)
    install(service, id: 2)
    install(service)
    service.sessionManager.respondToPlaintextConsent(first, allow: true)
    assertNoPlaintext()
    let ordinary = try XCTUnwrap(service.sessionManager.pendingPlaintextConsent)
    install(service, admin: true)
    service.sessionManager.respondToPlaintextConsent(ordinary, allow: true)
    assertNoPlaintext()
    XCTAssertTrue(try XCTUnwrap(service.sessionManager.pendingPlaintextConsent).isServerWide)
    try respond(service, allow: true)
    let old = service.sessionSnapshot()
    service.sessionManager.logout()
    install(service, admin: true)
    service.sessionManager.revokePlaintextConsent(for: old)
    XCTAssertEqual(service.sessionManager.plaintextPermission, .server)
  }

  func testKeychainRecoveryRemovesPlaintextAndRevokingLeavesSecureRecord() throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    install(service)
    try respond(service, allow: true)
    let restored = launch()
    XCTAssertEqual(restored.token, "token")
    XCTAssertNil(restored.sessionManager.pendingPlaintextConsent)
    XCTAssertEqual(restored.sessionManager.storageLocation, .userDefaults)
    keychain.canWrite = true
    install(restored, token: "updated")
    XCTAssertEqual(restored.sessionManager.storageLocation, .keychain)
    XCTAssertEqual(restored.sessionManager.plaintextPermission, .account)
    assertNoPlaintext()
    restored.sessionManager.revokePlaintextConsent(for: restored.sessionManager.current.sessionSnapshot())
    let restarted = launch()
    XCTAssertEqual(restarted.token, "updated")
    XCTAssertEqual(restarted.sessionManager.plaintextPermission, .none)
  }

  func testRevokingWhileInKeychainAllowsSecureStorageAfterTransientFailure() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    await login(service)
    try respond(service, allow: true)
    keychain.canWrite = true
    _ = try await service.sessionManager.reloginStoredSession()
    XCTAssertEqual(service.sessionManager.storageLocation, .keychain)
    service.sessionManager.revokePlaintextConsent(for: service.sessionSnapshot())

    keychain.canWrite = false
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.sessionManager.storageLocation, .tombstone)
    XCTAssertNotNil(service.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()

    keychain.canWrite = true
    _ = try await service.sessionManager.reloginStoredSession()
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
    XCTAssertEqual(service.sessionManager.storageLocation, .keychain)
    assertNoPlaintext()
    let restarted = launch()
    XCTAssertEqual(restarted.token, "fresh-token")
    XCTAssertEqual(restarted.sessionManager.plaintextPermission, .none)
  }

  func testUnreadableKeychainDoesNotFallBackToStaleCopyEvenWithConsent() throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    install(service)
    try respond(service, allow: true)
    keychain.canWrite = true
    install(service, token: "secure")
    defaults.set(keychain.items["sessionRecord.v2"], forKey: "sessionRecord.v2")
    keychain.canRead = false
    keychain.canWrite = false
    let restarted = launch()
    XCTAssertFalse(restarted.isLoggedIn)
    assertNoPlaintext()
    install(restarted)
    XCTAssertNil(restarted.sessionManager.pendingPlaintextConsent)
    XCTAssertEqual(restarted.sessionManager.storageLocation, .userDefaults)
  }

  private func seedPlaintextRecord() {
    defaults.set(Data(#"{"revision":4,"storage":"userDefaults"}"#.utf8), forKey: "sessionMarker.v2")
    defaults.set(
      """
      {"revision":4,"baseURL":"\(server)","token":"legacy","username":"viewer","password":"secret",
       "currentUser":{"access_token":"","token_type":"bearer","user_id":1,"user_name":"viewer",
       "super_user":false,"permissions":{"search":true}},"imageNamespace":"images"}
      """, forKey: "sessionRecord.v2")
  }

  func testUpgradeMigratesOldPlaintextToKeychainWithoutPromptOrPermissionChange() {
    seedPlaintextRecord()
    keychain.canWrite = true
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    XCTAssertEqual(service.token, "legacy")
    XCTAssertEqual(service.session.imageNamespace, "images")
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
    XCTAssertNil(service.sessionManager.recordFormatVersion)
    XCTAssertEqual(service.sessionManager.storageLocation, .keychain)
    assertNoPlaintext()
    XCTAssertEqual(launch().storedCredentialsForTesting.password, "secret")
  }

  func testUpgradeWithoutKeychainAsksBeforeKeepingAnyPlaintext() throws {
    seedPlaintextRecord()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    XCTAssertEqual(service.token, "legacy")
    assertNoPlaintext()
    try respond(service, allow: false)
    XCTAssertEqual(service.storedCredentialsForTesting.password, "secret")
    assertNoPlaintext()
    let restarted = launch()
    XCTAssertFalse(restarted.isLoggedIn)
    XCTAssertEqual(restarted.sessionManager.loginDraft?.username, "viewer")
    XCTAssertNil(restarted.sessionManager.loginDraft?.password)
  }

  func testUnansweredUpgradeDoesNotRestoreOldPlaintextAfterRestart() {
    seedPlaintextRecord()
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    XCTAssertNotNil(service.sessionManager.pendingPlaintextConsent)
    XCTAssertEqual(service.token, "legacy")
    assertNoPlaintext()

    let restarted = launch()
    XCTAssertFalse(restarted.isLoggedIn)
    XCTAssertEqual(restarted.sessionManager.loginDraft?.reason, .sessionNotSaved)
    XCTAssertEqual(restarted.sessionManager.loginDraft?.username, "viewer")
    XCTAssertNil(restarted.sessionManager.loginDraft?.password)
  }

  func testLegacyTokenWithoutUserWaitsForVerifiedIdentityBeforeAsking() async throws {
    await SessionRefreshURLProtocol.stub.reset()
    defaults.set(server, forKey: "serverURL")
    defaults.set("token-only", forKey: "accessToken")
    defaults.set("secret", forKey: "password")
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    XCTAssertNil(service.sessionManager.pendingPlaintextConsent)
    assertNoPlaintext()
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.currentUser?.user_id, 1)
    try respond(service, allow: true)
    XCTAssertEqual(launch().token, "token-only")
  }

  func testLoginDraftNeverStoresPlaintextPasswordEvenWithConsentOrFailedDeletion() throws {
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    install(service)
    try respond(service, allow: true)
    keychain.items["loginDraft.v1"] = #"{"serverURL":"old","username":"old","password":"old","reason":"missingCredentials"}"#
    keychain.canDelete = false
    service.sessionManager.requireReauthentication(reason: .credentialsRejected)
    XCTAssertNil(service.storedCredentialsForTesting.password)
    service.sessionManager.updateLoginDraft(serverURL: server, username: "edited", password: "new-secret")
    assertNoPlaintext()
    let restarted = launch()
    XCTAssertNil(restarted.token)
    XCTAssertEqual(restarted.sessionManager.loginDraft?.username, "edited")
    XCTAssertEqual(restarted.sessionManager.loginDraft?.serverURL, server)
    XCTAssertNil(restarted.sessionManager.loginDraft?.password)
    XCTAssertEqual(restarted.sessionManager.loginDraft?.reason, .credentialsRejected)
  }

  func testUpgradeScrubsLegacyDraftWhenKeychainWriteFails() {
    defaults.set(Data(#"{"revision":4,"storage":"userDefaults"}"#.utf8), forKey: "loginDraftMarker.v1")
    defaults.set(
      #"{"serverURL":"https://example.local","username":"old","password":"secret","reason":"missingCredentials"}"#,
      forKey: "loginDraft.v1")
    let sessionRoot = launch().sessionManager!
    var service: APIService { sessionRoot.current }
    XCTAssertEqual(service.sessionManager.loginDraft?.username, "old")
    XCTAssertNil(service.sessionManager.loginDraft?.password)
    assertNoPlaintext()
  }

  func testCorruptUnmarkedDraftCannotExposeAnOlderPasswordAfterCleanup() {
    keychain.items["loginDraft.v1"] = #"{"serverURL":"old","username":"old","password":"old","reason":"missingCredentials"}"#
    keychain.canDelete = false
    defaults.set("corrupt", forKey: "loginDraft.v1")
    XCTAssertNil(launch().sessionManager.loginDraft)
    XCTAssertNil(defaults.object(forKey: "loginDraft.v1"))
    XCTAssertNil(launch().sessionManager.loginDraft)
  }
}

final class TestKeychain: SessionKeychain {
  nonisolated deinit {}
  var items: [String: String] = [:]
  var canRead = true
  var canWrite = false
  var canDelete = true

  func read(service: String, account: String) -> String? {
    canRead ? items[account] : nil
  }

  func save(_ value: String, service: String, account: String) -> Bool {
    guard canWrite else { return false }
    items[account] = value
    return true
  }

  func delete(service: String, account: String) -> Bool {
    guard canDelete else { return false }
    items.removeValue(forKey: account)
    return true
  }
}
