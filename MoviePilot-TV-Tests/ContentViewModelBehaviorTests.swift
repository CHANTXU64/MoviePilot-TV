import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class ContentViewModelBehaviorTests: XCTestCase {
  func testRootRebindsAutomaticMemoryPolicyWhenSessionChanges() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }
    await ContentViewModelURLProtocol.stub.reset()
    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.3.5")
    let defaults = UserDefaults.standard
    let mode = defaults.object(forKey: MemoryOptimizationSettings.modeKey)
    let playback = defaults.object(forKey: PlaybackPreferences.inAppPlaybackKey)
    let originalPolicy = DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop
    let persistence = APIServicePersistenceSnapshot.capture()
    defer {
      defaults.set(mode, forKey: MemoryOptimizationSettings.modeKey)
      defaults.set(playback, forKey: PlaybackPreferences.inAppPlaybackKey)
      KingfisherCachePolicy.apply(memoryOptimizationEnabled: originalPolicy)
      DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop = originalPolicy
      persistence.restore()
    }
    defaults.set(MemoryOptimizationMode.automatic.rawValue, forKey: MemoryOptimizationSettings.modeKey)
    PlaybackPreferences.setInAppPlaybackEnabled(true)
    DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop = false
    let manager = APIService.isolatedManager()
    let model = ContentViewModel(manager: manager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model.prepareStartupIfNeeded()
    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .background)
      .environmentObject(TopShelfNavigationRouter(store: nil))
      .environmentObject(TopShelfManager(manager: manager, store: nil))
      .environmentObject(NotificationManager(manager: manager)))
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
    try await waitUntil("登录前默认节省内存") { DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop }
    let admin = Token(
      access_token: "admin", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    let check = AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5"))
    manager.replaceSession(
      baseURL: "https://memory.content-view-model-tests.local", token: admin.access_token,
      currentUser: admin, username: nil, password: nil, persist: false, check: check)
    try await waitUntil("管理员可以播放，原根视图应停用自动内存优化") {
      !DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop
    }
    let viewer = token("admin", userID: 1, userName: "admin")
    try manager.acceptProbe(from: manager.current, credential: manager.session.credentialID, user: viewer, check: check)
    try await waitUntil("权限撤回后应重新启用自动内存优化") {
      DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop
    }
  }

  func testAccountPermissionWarningUsesPersistedUserOnInitialization() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.testingInstance().fixtureManager
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
    }

    service.baseURLForTesting = "https://permission-warning.content-view-model-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = token(
      "limited-token",
      userName: "limited-user",
      permissions: ["discovery": false, "search": false, "subscribe": false, "manage": true]
    )

    viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())

    XCTAssertNotNil(viewModel?.accountPermissionWarning)
  }

  func testPrepareStartupRefreshesPersistedPermissionsOnSameAppVersion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://startup-permission.content-view-model-tests.local"
    service.tokenForTesting = "persisted-token"
    service.currentUserForTesting = token(
      "persisted-token",
      userName: "stale-user",
      permissions: ["discovery": true, "search": false, "subscribe": false, "manage": false]
    )

    viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    XCTAssertTrue(viewModel?.isLoggedIn == true)
    XCTAssertTrue(viewModel?.isPreparingStartupSession == true)
    await viewModel?.prepareStartupIfNeeded()

    XCTAssertEqual(service.currentUser?.user_name, "refreshed-user")
    XCTAssertFalse(viewModel?.isPreparingStartupSession == true)
    XCTAssertFalse(service.accessPolicy.canExplore)
    XCTAssertTrue(service.accessPolicy.canSearchResources)
    let paths = await ContentViewModelURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
  }

  func testStartupReloginFinishesBeforeAuthenticatedSettingsLoad() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    await ContentViewModelURLProtocol.stub.rejectSettingsToken("expired-token")
    await ContentViewModelURLProtocol.stub.setCurrentUserStatusCode(401)
    await ContentViewModelURLProtocol.stub.setHoldLoginResponses(true)
    let sessionRoot = APIService.testingInstance().fixtureManager
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    _ = KeychainHelper.shared.save(
      "startup-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save(
      "startup-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.removeObject(forKey: markerKey)
    let expiredUser = token("expired-token", userName: "expired-user")
    service.replaceSessionForTesting(
      baseURL: "https://startup-order.content-view-model-tests.local",
      token: expiredUser.access_token,
      currentUser: expiredUser
    )
    service.setStoredCredentialsForTesting(
      username: "startup-user", password: "startup-password")

    viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    for _ in 0..<50 { await Task.yield() }

    var paths = await ContentViewModelURLProtocol.stub.requestPaths()
    let expiredSettingsCount = await ContentViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/system/global",
      authorization: "Bearer expired-token"
    )
    XCTAssertEqual(expiredSettingsCount, 0)
    XCTAssertEqual(service.token, "expired-token")

    let prepareTask = Task { @MainActor in
      await viewModel?.prepareStartupIfNeeded()
    }
    await ContentViewModelURLProtocol.stub.waitForLoginRequest()
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    for _ in 0..<50 { await Task.yield() }
    let preparingExpiredSettingsCount = await ContentViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/system/global",
      authorization: "Bearer expired-token"
    )
    XCTAssertEqual(preparingExpiredSettingsCount, 0)
    await ContentViewModelURLProtocol.stub.releaseLoginResponses()
    await prepareTask.value

    XCTAssertEqual(service.token, "fresh-startup-token")
    XCTAssertEqual(service.currentUser?.user_name, "startup-user")
    paths = await ContentViewModelURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
    let freshSettingsCount = await ContentViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/system/global/user",
      authorization: "Bearer fresh-startup-token"
    )
    XCTAssertEqual(freshSettingsCount, 1)
  }

  func testPrepareStartupRequiresReauthenticationForRejectedTokenWithoutCredentials()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    await ContentViewModelURLProtocol.stub.setCurrentUserStatusCode(401)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://startup-token-only.content-view-model-tests.local"
    service.tokenForTesting = "expired-token"
    service.currentUserForTesting = nil

    viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()

    XCTAssertNil(service.token)
    XCTAssertNil(service.currentUser)
    XCTAssertFalse(viewModel?.isLoggedIn == true)
    XCTAssertEqual(service.fixtureManager.loginDraft?.serverURL, "https://startup-token-only.content-view-model-tests.local")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .missingCredentials)
  }

  func testAccountPermissionWarningClearsWhenCurrentUserRegainsRecommendedPermissions() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
    }

    service.baseURLForTesting = "https://permission-warning.content-view-model-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = nil

    viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    service.currentUserForTesting = token(
      "limited-token",
      userName: "limited-user",
      permissions: ["discovery": false, "search": false, "subscribe": false, "manage": true]
    )

    try await waitUntil("expected limited user to show account permission warning") {
      viewModel?.accountPermissionWarning != nil
    }

    service.currentUserForTesting = token(
      "full-token",
      userName: "full-user",
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": false]
    )

    try await waitUntil("expected full permission user to clear account permission warning") {
      viewModel?.accountPermissionWarning == nil
    }
  }

  func testAccountPermissionWarningReappearsForDifferentStableUserID() async throws {
    let sessionRoot = APIService.testingInstance().fixtureManager
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
    }
    let permissions = [
      "discovery": false,
      "search": false,
      "subscribe": false,
      "manage": true,
    ]
    let accountA = token(
      "limited-a",
      userID: 1,
      userName: "same-name",
      permissions: permissions
    )
    service.replaceSessionForTesting(
      baseURL: "https://permission-profile.content-view-model-tests.local",
      token: accountA.access_token,
      currentUser: accountA
    )
    viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let accountAWarningID = try XCTUnwrap(viewModel?.accountPermissionWarning?.id)

    viewModel?.accountPermissionWarning = nil
    let accountB = token(
      "limited-b",
      userID: 2,
      userName: "same-name",
      permissions: permissions
    )
    service.replaceSessionForTesting(
      baseURL: "https://permission-profile.content-view-model-tests.local",
      token: accountB.access_token,
      currentUser: accountB
    )

    let accountBWarning = try XCTUnwrap(viewModel?.accountPermissionWarning)
    XCTAssertNotEqual(accountBWarning.id, accountAWarningID)
  }

  func testBackendVersionWarningRechecksAfterServerAndTokenChange() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      warningDefaults.removePersistentDomain(forName: warningSuite)
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://compatible.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    viewModel = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())

    await viewModel?.prepareStartupIfNeeded()

    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v3.0.10-1")
    XCTAssertNil(viewModel?.backendVersionWarning)

    service.baseURLForTesting = "https://ancient.content-view-model-tests.local"
    service.tokenForTesting = "token-b"
    service.currentUserForTesting = token("token-b", userName: "second-user")

    try await waitUntil("expected backend warning to reload from old backend") {
      service.settings?.BACKEND_VERSION == "v3.0.3"
        && viewModel?.backendVersionWarning?.backendVersion == "v3.0.3"
    }

    XCTAssertEqual(viewModel?.backendVersionWarning?.backendVersion, "v3.0.3")
    XCTAssertEqual(viewModel?.backendVersionWarning?.title, "MoviePilot 后端版本过低")

    // 用户已确认继续使用后，同一后端版本的前台刷新不得重新弹出。
    let displayed = try XCTUnwrap(viewModel?.backendVersionWarningPresentation)
    viewModel?.acknowledgeBackendVersionWarning(displayed)
    service.settingsForTesting = nil
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("expected dismissed backend warning to stay dismissed") {
      service.settings?.BACKEND_VERSION == "v3.0.3"
    }
    XCTAssertNil(viewModel?.backendVersionWarning)

    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.2")
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("a different exact version must be assessed after acknowledgement") {
      viewModel?.backendVersionWarning?.backendVersion == "v3.0.2"
    }
    XCTAssertNotEqual(viewModel?.backendVersionWarning?.id, displayed.warning.id)
  }

  func testLegacyAcknowledgementMigratesWithoutShowingWarningAgain() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }
    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let marker = UserDefaults.standard.string(forKey: markerKey)
    let suite = "ContentViewModelMigration.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(marker, forKey: markerKey)
      defaults.removePersistentDomain(forName: suite)
    }
    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://ancient.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    let key = "acknowledgedBackendVersionWarnings"
    defaults.set([service.baseURL: ["3.0.3|v3.0.10-1", "3.0.3|v3.0.10"]], forKey: key)
    let model = ContentViewModel(
      manager: service.fixtureManager, warningDefaults: defaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model.prepareStartupIfNeeded()
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v3.0.3")
    XCTAssertNil(model.backendVersionWarning, "旧格式确认记录迁移后仍应压住过低提示")
    let migrated = defaults.dictionary(forKey: key) as? [String: [String]]
    XCTAssertEqual(migrated?[service.baseURL], ["v3.0.3"])
  }

  func testAcknowledgedBackendVersionWarningDoesNotReappearAfterAppRelaunch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
      warningDefaults.removePersistentDomain(forName: warningSuite)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://ancient.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    viewModel = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertEqual(viewModel?.backendVersionWarning?.backendVersion, "v3.0.3")

    let displayedWarning = try XCTUnwrap(viewModel?.backendVersionWarningPresentation)
    viewModel?.acknowledgeBackendVersionWarning(displayedWarning)
    viewModel = nil
    let restoredDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    viewModel = ContentViewModel(manager: service.fixtureManager, warningDefaults: restoredDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()

    XCTAssertNil(viewModel?.backendVersionWarning)

    service.settingsForTesting = nil
    service.setStoredCredentialsForTesting(username: "startup-user", password: "startup-password")
    _ = try await service.fixtureManager.reloginStoredSession()
    try await waitUntil("renewal should finish loading settings with the new token") {
      service.settings?.BACKEND_VERSION == "v3.0.3"
    }
    await ContentViewModelURLProtocol.stub.waitForUserSettings()
    let refreshedRequests = await ContentViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/system/global/user", authorization: "Bearer fresh-startup-token")
    XCTAssertGreaterThan(refreshedRequests, 0, "续期后必须用新 token 重新检查版本")
    XCTAssertNil(viewModel?.backendVersionWarning, "续期不应让已确认的警告重弹")

    viewModel = nil
    viewModel = ContentViewModel(
      manager: service.fixtureManager, warningDefaults: restoredDefaults, appVersion: "v0.3.2",
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertNil(viewModel?.backendVersionWarning, "TV 端更新但兼容门槛不变时不应重弹")

    viewModel = nil
    service.baseURLForTesting = "https://other-ancient.content-view-model-tests.local"
    viewModel = ContentViewModel(
      manager: service.fixtureManager, warningDefaults: restoredDefaults, appVersion: "v0.3.2",
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertEqual(viewModel?.backendVersionWarning?.backendVersion, "v3.0.3")

    viewModel = nil
    service.baseURLForTesting = "https://ancient.content-view-model-tests.local"
    viewModel = ContentViewModel(
      manager: service.fixtureManager,
      warningDefaults: restoredDefaults,
      appVersion: "v0.3.3",
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry(extraVersions: ["v3.0.7", "v3.1.0"])
    )
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertNil(viewModel?.backendVersionWarning, "新增其他兼容版本后，同一后端版本的已确认提示不应重弹")

    viewModel = nil
    service.baseURLForTesting = "https://other-ancient.content-view-model-tests.local"
    viewModel = ContentViewModel(
      manager: service.fixtureManager, warningDefaults: restoredDefaults, appVersion: "v0.3.3",
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry(extraVersions: ["v3.0.3"]))
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v3.0.3")
    XCTAssertNil(viewModel?.backendVersionWarning, "该版本登记后，未确认过的服务器也不再提示")
  }

  func testBackendUpgradeClearsVisibleWarningAfterForegroundRefresh() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
      warningDefaults.removePersistentDomain(forName: warningSuite)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://ancient.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    viewModel = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertEqual(viewModel?.backendVersionWarning?.backendVersion, "v3.0.3")

    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.10-1")
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("backend upgrade should clear the visible warning") {
      service.settings?.BACKEND_VERSION == "v3.0.10-1"
        && viewModel?.backendVersionWarning == nil
    }
    XCTAssertNil(viewModel?.backendVersionWarning)
  }

  func testVisibleWarningStaysOpenDuringRenewalAndClearsAfterBackendUpgrade() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
      warningDefaults.removePersistentDomain(forName: warningSuite)
      Task { await ContentViewModelURLProtocol.stub.releaseSettingsResponses() }
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://ancient.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    viewModel = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()
    XCTAssertEqual(viewModel?.backendVersionWarning?.backendVersion, "v3.0.3")

    await ContentViewModelURLProtocol.stub.setHoldSettingsResponses(true)
    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.10-1")
    service.settingsForTesting = nil
    service.setStoredCredentialsForTesting(username: "startup-user", password: "startup-password")
    _ = try await service.fixtureManager.reloginStoredSession()
    for _ in 0..<200 {
      let requests = await ContentViewModelURLProtocol.stub.requestCount(
        path: "/api/v1/system/global/user", authorization: "Bearer fresh-startup-token")
      if requests > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let renewedRequests = await ContentViewModelURLProtocol.stub.requestCount(
      path: "/api/v1/system/global/user", authorization: "Bearer fresh-startup-token")
    XCTAssertGreaterThan(renewedRequests, 0)
    XCTAssertEqual(viewModel?.backendVersionWarning?.backendVersion, "v3.0.3")

    await ContentViewModelURLProtocol.stub.releaseSettingsResponses()
    try await waitUntil("renewal should clear the warning after the backend upgrade") {
      service.settings?.BACKEND_VERSION == "v3.0.10-1"
        && viewModel?.backendVersionWarning == nil
    }
  }

  func testTransientSettingsFailureDoesNotWarn() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    await ContentViewModelURLProtocol.stub.setFailSettingsTransport(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    var viewModel: ContentViewModel?
    defer {
      viewModel = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://compatible.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await viewModel?.prepareStartupIfNeeded()

    let requests = await ContentViewModelURLProtocol.stub.requestPaths()
    XCTAssertEqual(requests.filter { $0 == "/api/v1/system/global" }.count, 1)
    // 首次 settings 失败：不弹窗，也不把版本检查记成已完成的终态。
    XCTAssertNil(viewModel?.backendVersionWarning)
    XCTAssertNil(viewModel?.pendingBackendVersionWarning)

    // 网络恢复后前台刷新成功：登记版本，仍然不弹窗。
    await ContentViewModelURLProtocol.stub.setFailSettingsTransport(false)
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("expected settings to reload after foreground refresh") {
      service.settings?.BACKEND_VERSION == "v3.0.10-1"
    }
    XCTAssertNil(viewModel?.backendVersionWarning)
    XCTAssertTrue(viewModel?.isLoggedIn == true)
  }

  func testForegroundRefreshClearsPendingWarningAfterBackendUpgrade() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.3")
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    var model: ContentViewModel?
    defer {
      model = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
      warningDefaults.removePersistentDomain(forName: warningSuite)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://pending-warning.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    model = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model?.prepareStartupIfNeeded()
    let displayed = try XCTUnwrap(model?.backendVersionWarningPresentation)
    XCTAssertEqual(displayed.warning.backendVersion, "v3.0.3")

    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.2")
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("old backend warning should be queued") {
      model?.pendingBackendVersionWarning?.warning.backendVersion == "v3.0.2"
    }
    model?.acknowledgeBackendVersionWarning(displayed)
    XCTAssertNil(model?.backendVersionWarning)
    XCTAssertEqual(model?.pendingBackendVersionWarning?.warning.backendVersion, "v3.0.2")

    // 不挂载呈现协调器，保持关闭转场期间尚未展示 pending 的状态。
    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.10-1")
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("foreground refresh should observe the backend upgrade") {
      service.settings?.BACKEND_VERSION == "v3.0.10-1"
        && model?.pendingBackendVersionWarning == nil
    }
    XCTAssertNil(model?.backendVersionWarning)
    XCTAssertNil(model?.pendingBackendVersionWarning)
    XCTAssertTrue(model?.isLoggedIn == true)
    model?.presentPendingBackendVersionWarning()
    XCTAssertNil(model?.backendVersionWarning, "已升级的后端不能再展示过期的队列警告")
  }

  func testDisplayedBackendWarningAcknowledgesOnlyItsOwnVersionAfterForegroundRefresh() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }

    await ContentViewModelURLProtocol.stub.reset()
    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.3")
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
      warningDefaults.removePersistentDomain(forName: warningSuite)
    }

    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    let baseURL = "https://warning-presentation.content-view-model-tests.local"
    service.baseURLForTesting = baseURL
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    let model = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model.prepareStartupIfNeeded()
    let unknown = try XCTUnwrap(model.backendVersionWarning)
    XCTAssertEqual(unknown.backendVersion, "v3.0.3")
    model.accountPermissionWarning = nil

    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .active)
      .environmentObject(TopShelfNavigationRouter(store: nil))
      .environmentObject(TopShelfManager(manager: service.fixtureManager, store: nil))
      .environmentObject(NotificationManager(manager: service.fixtureManager)))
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
    try await waitUntil("below-minimum alert should be shown", timeout: 5) {
      host.presentedViewController?.title == unknown.title
    }
    XCTAssertEqual((host.presentedViewController as? UIAlertController)?.message, unknown.message)

    await ContentViewModelURLProtocol.stub.setBackendVersionOverride("v3.0.2")
    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    try await waitUntil("new version should wait behind the displayed alert") {
      model.pendingBackendVersionWarning?.warning.backendVersion == "v3.0.2"
    }
    XCTAssertEqual(host.presentedViewController?.title, unknown.title)
    XCTAssertEqual((host.presentedViewController as? UIAlertController)?.message, unknown.message)
    XCTAssertEqual(model.backendVersionWarning, unknown)

    let displayed = try XCTUnwrap(model.backendVersionWarningPresentation)
    model.acknowledgeBackendVersionWarning(displayed)
    try await waitUntil("the new warning should appear after the first alert closes", timeout: 5) {
      host.presentedViewController?.title == "MoviePilot 后端版本过低"
        && model.backendVersionWarning?.backendVersion == "v3.0.2"
    }
    XCTAssertEqual((host.presentedViewController as? UIAlertController)?.message,
      model.backendVersionWarning?.message)
    model.acknowledgeBackendVersionWarning(displayed)
    XCTAssertEqual(model.backendVersionWarning?.backendVersion, "v3.0.2",
      "旧弹窗的迟到关闭回调不能关闭新警告")
    let recorded = try XCTUnwrap(
      warningDefaults.dictionary(forKey: "acknowledgedBackendVersionWarnings") as? [String: [String]]
    )
    XCTAssertTrue(recorded[baseURL]?.contains(unknown.id) == true)
    XCTAssertFalse(recorded[baseURL]?.contains(model.backendVersionWarning?.id ?? "") == true)
  }

  func testProductionRegisteredVersionDoesNotWarnAtStartup() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(ContentViewModelURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(ContentViewModelURLProtocol.self) }
    await ContentViewModelURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = ContentViewModelServiceSnapshot.capture(service: service)
    let markerKey = APIService.sessionRefreshAppVersionKey
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    let warningSuite = "ContentViewModelBehaviorTests.\(UUID().uuidString)"
    let warningDefaults = try XCTUnwrap(UserDefaults(suiteName: warningSuite))
    var model: ContentViewModel?
    defer {
      model = nil
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
      warningDefaults.removePersistentDomain(forName: warningSuite)
    }
    clearCredential(account: "username")
    clearCredential(account: "password")
    UserDefaults.standard.set(AppVersionInfo.currentAppVersion(), forKey: markerKey)
    service.baseURLForTesting = "https://registered.content-view-model-tests.local"
    service.tokenForTesting = "token-a"
    service.currentUserForTesting = token("token-a", userName: "first-user")
    service.settingsForTesting = nil

    model = ContentViewModel(manager: service.fixtureManager, warningDefaults: warningDefaults)
    await model?.prepareStartupIfNeeded()
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v3.0.10-1")
    XCTAssertNil(model?.backendVersionWarning, "源码核对后登记的版本不提示")
    XCTAssertNil(model?.pendingBackendVersionWarning)
    XCTAssertTrue(model?.isLoggedIn == true)
  }

  func testMalformedBackendVersionDoesNotWarn() {
    XCTAssertNil(ContentViewModel.backendVersionWarning(for: "v2.beta.14"))
    XCTAssertNil(ContentViewModel.backendVersionWarning(for: nil))
    XCTAssertEqual(
      ContentViewModel.backendVersionWarning(for: "v2.15.5")?.title, "MoviePilot 后端版本过低")
  }

  private func token(
    _ value: String,
    userID: Int? = nil,
    userName: String,
    permissions: [String: Bool] = ["discovery": true]
  ) -> Token {
    Token(
      access_token: value,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: permissions,
      user_id: userID,
      user_name: userName,
      avatar: nil
    )
  }

  private func clearCredential(account: String) {
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    UserDefaults.standard.removeObject(forKey: account)
  }

  private func restoreUserDefaultsString(_ value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  private func waitUntil(
    _ failureMessage: String,
    timeout: TimeInterval = 2,
    condition: @MainActor @escaping () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(condition(), failureMessage)
  }
}

@MainActor
private struct ContentViewModelServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let loginDraft: LoginDraft?
  let settings: GlobalSettings?
  let serverURLDefaults: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?
  let usernameKeychain: String?
  let usernameDefaults: String?
  let passwordKeychain: String?
  let passwordDefaults: String?
  let persistence: APIServicePersistenceSnapshot

  @MainActor
  static func capture(service: APIService) -> ContentViewModelServiceSnapshot {
    ContentViewModelServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      loginDraft: service.fixtureManager.loginDraft,
      settings: service.settings,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser"),
      usernameKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "username"),
      usernameDefaults: UserDefaults.standard.string(forKey: "username"),
      passwordKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "password"),
      passwordDefaults: UserDefaults.standard.string(forKey: "password"),
      persistence: service.persistenceSnapshotForTesting()
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.replaceSessionForTesting(
      baseURL: baseURL,
      token: token,
      currentUser: currentUser
    )
    service.fixtureManager.loginDraft = loginDraft
    service.settingsForTesting = settings
    service.restorePersistenceSnapshotForTesting(persistence)
    restoreDefaults(value: serverURLDefaults, forKey: "serverURL")
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
    restoreCredential(account: "username", keychainValue: usernameKeychain, defaultsValue: usernameDefaults)
    restoreCredential(account: "password", keychainValue: passwordKeychain, defaultsValue: passwordDefaults)
  }

  @MainActor
  private func restoreDefaults(value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(keychainValue, service: "MoviePilot-TV", account: account)
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }
    restoreDefaults(value: defaultsValue, forKey: account)
  }
}

private actor ContentViewModelURLProtocolStub {
  private var requests: [URLRequest] = []
  private var currentUserStatusCode = 200
  private var rejectedSettingsToken: String?
  private var failSettingsTransport = false
  private var backendVersionOverride: String?
  private var holdSettingsResponses = false
  private var settingsWaiters: [CheckedContinuation<Void, Never>] = []
  private var holdLoginResponses = false
  private var loginWaiters: [CheckedContinuation<Void, Never>] = []

  func reset() {
    requests.removeAll()
    currentUserStatusCode = 200
    rejectedSettingsToken = nil
    failSettingsTransport = false
    backendVersionOverride = nil
    holdSettingsResponses = false
    settingsWaiters.forEach { $0.resume() }
    settingsWaiters.removeAll()
    holdLoginResponses = false
    loginWaiters.forEach { $0.resume() }
    loginWaiters.removeAll()
  }

  func setCurrentUserStatusCode(_ statusCode: Int) {
    currentUserStatusCode = statusCode
  }

  func rejectSettingsToken(_ token: String?) {
    rejectedSettingsToken = token
  }

  func setFailSettingsTransport(_ fail: Bool) {
    failSettingsTransport = fail
  }

  func setBackendVersionOverride(_ version: String?) {
    backendVersionOverride = version
  }

  func setHoldSettingsResponses(_ enabled: Bool) {
    holdSettingsResponses = enabled
  }

  func releaseSettingsResponses() {
    holdSettingsResponses = false
    settingsWaiters.forEach { $0.resume() }
    settingsWaiters.removeAll()
  }

  func setHoldLoginResponses(_ enabled: Bool) {
    holdLoginResponses = enabled
  }

  func waitForLoginRequest() async {
    while !requests.contains(where: { $0.url?.path == "/api/v1/login/access-token" }) {
      await Task.yield()
    }
  }

  func releaseLoginResponses() {
    holdLoginResponses = false
    loginWaiters.forEach { $0.resume() }
    loginWaiters.removeAll()
  }

  func waitForUserSettings() async {
    let deadline = ContinuousClock.now + .seconds(2)
    while requestCount(path: "/api/v1/system/global/user", authorization: "Bearer fresh-startup-token") < 1,
      ContinuousClock.now < deadline { await Task.yield() }
  }

  func requestPaths() -> [String] {
    requests.compactMap { $0.url?.path }
  }

  func requestCount(path: String, authorization: String?) -> Int {
    requests.filter {
      $0.url?.path == path
        && $0.value(forHTTPHeaderField: "Authorization") == authorization
    }.count
  }

  func response(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
    requests.append(request)
    guard let url = request.url else {
      throw URLError(.badURL)
    }
    if url.path == "/api/v1/login/access-token", holdLoginResponses {
      await withCheckedContinuation { continuation in
        loginWaiters.append(continuation)
      }
    }
    if url.path == "/api/v1/system/global/user", holdSettingsResponses {
      await withCheckedContinuation { continuation in
        settingsWaiters.append(continuation)
      }
    }
    if url.path == "/api/v1/system/global", failSettingsTransport {
      throw URLError(.notConnectedToInternet)
    }

    let backendVersion: String
    if let backendVersionOverride {
      backendVersion = backendVersionOverride
    } else {
      switch url.host {
      case "old.content-view-model-tests.local", "other-old.content-view-model-tests.local":
        backendVersion = "v3.0.9"
      case "ancient.content-view-model-tests.local", "other-ancient.content-view-model-tests.local":
        backendVersion = "v3.0.3"
      default:
        backendVersion = "v3.0.10-1"
      }
    }

    let rejectsSettings = rejectedSettingsToken != nil && url.path == "/api/v1/system/global"
      && request.value(forHTTPHeaderField: "Authorization") == rejectedSettingsToken.map {
        "Bearer \($0)"
      }
    let statusCode = if url.path == "/api/v1/user/current" {
      currentUserStatusCode
    } else if rejectsSettings {
      403
    } else {
      200
    }

    let data: Data
    if url.path == "/api/v1/user/current", statusCode == 401 {
      data = #"{"detail":"Not authenticated"}"#.data(using: .utf8)!
    } else if url.path == "/api/v1/user/current", statusCode == 403 {
      data = #"{"detail":"token校验不通过"}"#.data(using: .utf8)!
    } else if statusCode == 403 {
      data = #"{"success":false,"message":"forbidden"}"#.data(using: .utf8)!
    } else if url.path == "/api/v1/login/access-token" {
      data =
        #"{"access_token":"fresh-startup-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":false},"user_id":1,"user_name":"startup-user","avatar":null}"#
        .data(using: .utf8)!
    } else if url.path == "/api/v1/user/current" {
      data =
        #"{"id":1,"name":"refreshed-user","email":null,"is_active":true,"is_superuser":false,"avatar":null,"is_otp":false,"permissions":{"discovery":false,"search":true,"subscribe":false,"manage":false},"settings":{}}"#
        .data(using: .utf8)!
    } else if url.path == "/api/v1/system/global" {
      data =
        #"{"success":true,"data":{"TMDB_IMAGE_DOMAIN":"image.tmdb.org","GLOBAL_IMAGE_CACHE":true,"BACKEND_VERSION":"\#(backendVersion)","FRONTEND_VERSION":"v3.0.10"}}"#
        .data(using: .utf8)!
    } else if url.path == "/api/v1/system/global/user" {
      data =
        #"{"success":true,"data":{"USER_UNIQUE_ID":"content-user","SUBSCRIBE_SHARE_MANAGE":true}}"#
        .data(using: .utf8)!
    } else {
      data = #"{"success":true,"data":{"value":[]}}"#.data(using: .utf8)!
    }

    var headers = ["Content-Type": "application/json"]
    if url.path == "/api/v1/user/current", statusCode == 401 {
      // 这个替身模拟 v3.0.10 之后的后端：令牌被拒是 401 + `WWW-Authenticate: Bearer`。
      headers["WWW-Authenticate"] = "Bearer"
    }
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: nil,
      headerFields: headers
    )!
    return (response, data)
  }
}

private final class ContentViewModelURLProtocol: URLProtocol {
  static let stub = ContentViewModelURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host?.hasSuffix(".content-view-model-tests.local") == true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = ContentViewModelURLProtocolTaskContext(
      request: request,
      clientBox: ContentViewModelURLProtocolClientBox(protocolInstance: self, client: client)
    )
    loadingTask = ContentViewModelURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: ContentViewModelURLProtocolTaskContext)
    -> Task<Void, Never>
  {
    Task {
      do {
        let (response, data) = try await Self.stub.response(for: context.request)
        guard !Task.isCancelled else { return }
        context.clientBox.succeed(response: response, data: data)
      } catch {
        guard !Task.isCancelled else { return }
        context.clientBox.fail(error)
      }
    }
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class ContentViewModelURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: ContentViewModelURLProtocolClientBox

  init(request: URLRequest, clientBox: ContentViewModelURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class ContentViewModelURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(response: HTTPURLResponse, data: Data) {
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}
