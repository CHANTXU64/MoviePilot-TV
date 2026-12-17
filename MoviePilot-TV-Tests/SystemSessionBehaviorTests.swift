import XCTest
import Kingfisher

@testable import MoviePilot_TV

@MainActor
final class SystemSessionBehaviorTests: XCTestCase {
  func testRefreshStoredSessionAfterAppUpdateClearsTokenAndReloginsOnce() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "stale-token"
    service.currentUserForTesting = nil
    UserDefaults.standard.removeObject(forKey: markerKey)
    _ = KeychainHelper.shared.save("test-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save("test-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("test-user", forKey: "username")
    UserDefaults.standard.set("test-password", forKey: "password")
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let firstResult = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.0"
    )
    let secondResult = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.0"
    )

    XCTAssertEqual(firstResult, .refreshed)
    XCTAssertEqual(secondResult, .alreadyRefreshed)
    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.currentUser?.user_name, "test-user")
    XCTAssertNil(effectiveCredential(account: "username"))
    XCTAssertNil(effectiveCredential(account: "password"))
    let persistence = service.persistenceSnapshotForTesting()
    XCTAssertEqual(persistence.username, "test-user")
    XCTAssertEqual(persistence.password, "test-password")
    XCTAssertEqual(UserDefaults.standard.string(forKey: markerKey), "v0.4.0")

    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(
      paths.filter { $0 == "/api/v1/login/access-token" },
      ["/api/v1/login/access-token"]
    )
  }

  func testRefreshStoredSessionRequiresReauthenticationWhenCredentialsAreRejected() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "stale-token"
    service.currentUserForTesting = Token(
      access_token: "stale-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_name: "stale-user",
      avatar: nil
    )
    UserDefaults.standard.removeObject(forKey: markerKey)
    _ = KeychainHelper.shared.save("test-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save("test-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("test-user", forKey: "username")
    UserDefaults.standard.set("test-password", forKey: "password")
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let logoutNotifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionDidLogout,
      object: nil,
      queue: nil
    ) { _ in
      logoutNotifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.1"
    )

    XCTAssertEqual(result, .refreshFailed)
    XCTAssertNil(service.token)
    XCTAssertNil(service.currentUser)
    XCTAssertEqual(service.fixtureManager.loginDraft?.serverURL, "https://session-refresh-tests.local")
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "test-user")
    XCTAssertEqual(service.fixtureManager.loginDraft?.password, "test-password")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .credentialsRejected)
    let logoutNotificationCount = logoutNotifications.count()
    XCTAssertEqual(logoutNotificationCount, 0)
    XCTAssertNil(UserDefaults.standard.string(forKey: markerKey))
    XCTAssertNil(effectiveCredential(account: "username"))
    XCTAssertNil(effectiveCredential(account: "password"))
  }

  func testRefreshStoredSessionKeepsExistingSessionWhenStoredCredentialsAreMissing() async throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "existing-token"
    service.currentUserForTesting = Token(
      access_token: "existing-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_name: "existing-user",
      avatar: nil
    )
    UserDefaults.standard.removeObject(forKey: markerKey)
    clearCredential(account: "username")
    clearCredential(account: "password")
    service.setStoredCredentialsForTesting(username: nil, password: nil)

    let logoutNotifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionDidLogout,
      object: nil,
      queue: nil
    ) { _ in
      logoutNotifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.2"
    )

    XCTAssertEqual(result, .skippedWithoutCredentials)
    XCTAssertEqual(service.token, "existing-token")
    XCTAssertEqual(service.currentUser?.user_name, "existing-user")
    XCTAssertEqual(logoutNotifications.count(), 0)
    XCTAssertEqual(UserDefaults.standard.string(forKey: markerKey), "v0.4.2")
  }

  func testRefreshStoredSessionKeepsActiveUserWithoutAccessibleFeature() async throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "stored-token"
    service.currentUserForTesting = noFeatureToken(accessToken: "stored-token")
    UserDefaults.standard.removeObject(forKey: markerKey)
    clearCredential(account: "username")
    clearCredential(account: "password")
    service.setStoredCredentialsForTesting(username: nil, password: nil)

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.3"
    )

    XCTAssertEqual(result, .skippedWithoutCredentials)
    XCTAssertEqual(service.token, "stored-token")
    XCTAssertEqual(service.currentUser?.user_name, "limited")
  }

  func testRefreshStoredSessionKeepsStoredUserWithoutAccessibleFeatureWhenVersionAlreadyRefreshed()
    async throws
  {
    let client = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: client)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    let service = makeStoredSessionService(
      currentUserJSON:
        #"{"access_token":"","token_type":"bearer","super_user":false,"permissions":{"discovery":false,"search":false,"subscribe":false,"manage":false},"user_name":"limited","avatar":null}"#
    )
    UserDefaults.standard.set("v0.4.0", forKey: markerKey)

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.0"
    )

    XCTAssertEqual(result, .alreadyRefreshed)
    XCTAssertEqual(service.token, "stored-token")
    XCTAssertEqual(service.currentUser?.user_name, "limited")
  }

  func testRefreshStoredSessionReloginsStoredLegacyUserWithoutPermissions() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "stored-token"
    service.currentUserForTesting = nil
    UserDefaults.standard.removeObject(forKey: markerKey)
    persistStoredCurrentUserJSON(legacyUserJSON(accessToken: "stored-token"))
    _ = KeychainHelper.shared.save("test-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save("test-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("test-user", forKey: "username")
    UserDefaults.standard.set("test-password", forKey: "password")
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.5"
    )

    XCTAssertEqual(result, .refreshed)
    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.currentUser?.user_name, "test-user")
    XCTAssertNil(effectiveCredential(account: "username"))
    XCTAssertNil(effectiveCredential(account: "password"))
    let persistence = service.persistenceSnapshotForTesting()
    XCTAssertEqual(persistence.username, "test-user")
    XCTAssertEqual(persistence.password, "test-password")
  }

  func testRefreshStoredSessionReloginsActiveLegacyUserWithoutPermissions() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "stored-token"
    service.currentUserForTesting = legacyToken(accessToken: "stored-token")
    UserDefaults.standard.removeObject(forKey: markerKey)
    _ = KeychainHelper.shared.save("test-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save("test-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("test-user", forKey: "username")
    UserDefaults.standard.set("test-password", forKey: "password")
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.6"
    )

    XCTAssertEqual(result, .refreshed)
    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.currentUser?.user_name, "test-user")
    XCTAssertNil(effectiveCredential(account: "username"))
    XCTAssertNil(effectiveCredential(account: "password"))
    let persistence = service.persistenceSnapshotForTesting()
    XCTAssertEqual(persistence.username, "test-user")
    XCTAssertEqual(persistence.password, "test-password")
  }

  func testRefreshStoredSessionAcceptsReloginWithoutAccessibleFeature()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginNoAccessibleFeatureResponse(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "stale-token"
    service.currentUserForTesting = Token(
      access_token: "stale-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_name: "stale-user",
      avatar: nil
    )
    UserDefaults.standard.removeObject(forKey: markerKey)
    _ = KeychainHelper.shared.save("test-user", service: "MoviePilot-TV", account: "username")
    _ = KeychainHelper.shared.save("test-password", service: "MoviePilot-TV", account: "password")
    UserDefaults.standard.set("test-user", forKey: "username")
    UserDefaults.standard.set("test-password", forKey: "password")
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.4"
    )

    XCTAssertEqual(result, .refreshed)
    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.currentUser?.user_name, "locked")
  }

  func testRefreshStoredSessionRestoresUserContextWhenVersionAlreadyRefreshed() async throws {
    let client = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: client)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    let service = makeStoredSessionService(
      currentUserJSON:
        #"{"access_token":"stored-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":false,"subscribe":false,"manage":false},"user_name":"limited","avatar":null}"#
    )
    UserDefaults.standard.set("v0.4.0", forKey: markerKey)

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.0"
    )

    XCTAssertEqual(result, .alreadyRefreshed)
    XCTAssertEqual(service.token, "stored-token")
    XCTAssertEqual(service.currentUser?.user_name, "limited")
    XCTAssertTrue(service.accessPolicy.canExplore)
    XCTAssertFalse(service.accessPolicy.canSearchResources)
    XCTAssertFalse(service.accessPolicy.canSubscribe)
    XCTAssertFalse(service.accessPolicy.canViewStatus)
    XCTAssertFalse(service.currentUser?.canRequestSuperUserEndpoints ?? false)
  }

  func testRefreshStoredSessionRestoresUserContextFromTokenlessUnifiedRecord() async throws {
    let client = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: client)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    let service = makeStoredSessionService(
      currentUserJSON:
        #"{"access_token":"","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":false,"subscribe":false,"manage":false},"user_name":"limited","avatar":null}"#
    )
    UserDefaults.standard.set("v0.4.0", forKey: markerKey)

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.0"
    )

    XCTAssertEqual(result, .alreadyRefreshed)
    XCTAssertEqual(service.currentUser?.access_token, "stored-token")
    XCTAssertEqual(service.currentUser?.user_name, "limited")
    XCTAssertTrue(service.accessPolicy.canExplore)
    XCTAssertFalse(service.accessPolicy.canSubscribe)
  }

  func testRefreshStoredSessionRecoversTokenOnlySessionFromCurrentUserEndpoint() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    let markerKey = "lastSessionRefreshAppVersion"
    let originalMarker = UserDefaults.standard.string(forKey: markerKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsString(originalMarker, forKey: markerKey)
    }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    service.tokenForTesting = "token-only"
    service.currentUserForTesting = nil
    UserDefaults.standard.removeObject(forKey: markerKey)
    clearCredential(account: "currentUser")
    clearCredential(account: "username")
    clearCredential(account: "password")
    service.setStoredCredentialsForTesting(username: nil, password: nil)

    let result = await service.refreshStoredSessionAfterAppUpdateIfNeeded(
      appVersion: "v0.4.7"
    )

    XCTAssertEqual(result, .refreshed)
    XCTAssertEqual(service.token, "token-only")
    XCTAssertEqual(service.currentUser?.access_token, "token-only")
    XCTAssertEqual(service.currentUser?.user_name, "token-only-user")
    XCTAssertTrue(service.accessPolicy.canExplore)
    XCTAssertTrue(service.accessPolicy.canSearchResources)
    XCTAssertFalse(service.accessPolicy.canSubscribe)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }, ["/api/v1/user/current"])
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
    XCTAssertEqual(UserDefaults.standard.string(forKey: markerKey), "v0.4.7")
  }

  func testPersistedCurrentUserDefaultsFallbackDoesNotDuplicateAccessToken() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.currentUserForTesting = Token(
      access_token: "sensitive-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_name: "fallback-user",
      avatar: nil
    )

    XCTAssertFalse(UserDefaults.standard.string(forKey: "currentUser")?.contains("sensitive-token") ?? false)
  }

  func persistStoredCurrentUserJSON(_ json: String) {
    if !KeychainHelper.shared.save(json, service: "MoviePilot-TV", account: "currentUser") {
      UserDefaults.standard.set(json, forKey: "currentUser")
    }
  }

  func makeStoredSessionService(currentUserJSON: String) -> APIService {
    UserDefaults.standard.set(
      Data(#"{"revision":7,"storage":"userDefaults"}"#.utf8),
      forKey: "sessionMarker.v2"
    )
    UserDefaults.standard.set(
      """
      {"revision":7,"baseURL":"https://session-refresh-tests.local","token":"stored-token","currentUser":\(currentUserJSON),"username":null,"password":null,"imageNamespace":"stored-test"}
      """,
      forKey: "sessionRecord.v2"
    )
    return APIService.testingInstance()
  }

  func sessionToken(userId: Int, accessToken: String, userName: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
      user_id: userId,
      user_name: userName,
      avatar: nil
    )
  }

  private func noFeatureToken(accessToken: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": false,
      ],
      user_name: "limited",
      avatar: nil
    )
  }

  private func noFeatureUserJSON(accessToken: String) -> String {
    """
    {"access_token":"\(accessToken)","token_type":"bearer","super_user":false,"permissions":{"discovery":false,"search":false,"subscribe":false,"manage":false},"user_name":"limited","avatar":null}
    """
  }

  private func legacyToken(accessToken: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: nil,
      user_name: "legacy",
      avatar: nil
    )
  }

  private func legacyUserJSON(accessToken: String) -> String {
    """
    {"access_token":"\(accessToken)","token_type":"bearer","super_user":false,"user_name":"legacy","avatar":null}
    """
  }

  func testAPIServiceLogoutClearsMediaPreloaderCache() async throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.replaceSessionForTesting(
      baseURL: "https://logout.local", token: "cached",
      currentUser: sessionToken(userId: 1, accessToken: "cached", userName: "viewer"))
    let preloader = service.mediaPreloader
    preloader.clearAll()
    defer { preloader.clearAll() }

    let media = MediaInfo(title: "登出缓存清理", type: "collection", collection_id: 9_001)
    _ = preloader.preload(for: media)

    XCTAssertNotNil(preloader.peekTask(for: media))

    service.fixtureManager.logout()

    try await waitUntil {
      preloader.peekTask(for: media) == nil
    }
  }

  func testReloginRefreshesDisplayedSystemInfoForSameProfile() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://session-refresh-tests.local"
    let currentUser = sessionToken(
      userId: 1,
      accessToken: "old-token",
      userName: "test-user"
    )
    service.tokenForTesting = currentUser.access_token
    service.currentUserForTesting = currentUser
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let originalUIIdentity = service.session.instanceID
    let viewModel = SystemViewModel(apiService: service)
    viewModel.serverURL = service.baseURL
    viewModel.username = "旧用户"
    viewModel.backendVersion = "v2.14.9"

    await viewModel.relogin()

    guard case .succeeded(let finishedAt) = viewModel.refreshOutcome else {
      return XCTFail("刷新成功后应记录成功终态，实际 \(String(describing: viewModel.refreshOutcome))")
    }
    XCTAssertLessThanOrEqual(abs(finishedAt.timeIntervalSinceNow), 5)
    XCTAssertEqual(viewModel.refreshOutcomeText(at: finishedAt), "已刷新 · 刚刚")
    XCTAssertEqual(viewModel.serverURL, "https://session-refresh-tests.local")
    XCTAssertEqual(viewModel.username, "test-user")
    XCTAssertEqual(viewModel.backendVersion, "v2.15.5")
    XCTAssertEqual(service.session.instanceID, originalUIIdentity)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
    XCTAssertGreaterThanOrEqual(paths.filter { $0 == "/api/v1/system/global" }.count, 1)
  }

  func testReloginReturnsWithoutMutatingStateWhenRefreshIsAlreadyRunning() async {
    let viewModel = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    viewModel.isRefreshing = true
    let kept = CredentialRefreshOutcome.succeeded(finishedAt: Date(timeIntervalSince1970: 1_000))
    viewModel.refreshOutcome = kept

    await viewModel.relogin()

    XCTAssertTrue(viewModel.isRefreshing)
    XCTAssertEqual(viewModel.refreshOutcome, kept)
  }

  /// 成功态的文案随时间推进：刚刷完是「刚刚」，之后交给相对时间表达。
  /// 用固定时刻传入 `now`，不依赖真实时钟，避免用例随运行速度抖动。
  func testSuccessfulRefreshTextMovesFromJustNowToRelativeTime() {
    let viewModel = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    let finishedAt = Date(timeIntervalSince1970: 1_000_000)
    viewModel.refreshOutcome = .succeeded(finishedAt: finishedAt)

    XCTAssertEqual(viewModel.refreshOutcomeText(at: finishedAt), "已刷新 · 刚刚")
    XCTAssertEqual(
      viewModel.refreshOutcomeText(at: finishedAt.addingTimeInterval(59)), "已刷新 · 刚刚")
    // 只断言“含有分钟前”，不钉死具体字形：RelativeDateTimeFormatter 的本地化输出
    // 属于 OS 资产，18.5 / 26.5 / 27.x 三版本矩阵上漂移就会假失败。
    let fiveMinutes = viewModel.refreshOutcomeText(at: finishedAt.addingTimeInterval(300))
    XCTAssertEqual(fiveMinutes?.hasPrefix("已刷新 · "), true)
    XCTAssertEqual(fiveMinutes?.contains("5"), true)
    XCTAssertEqual(fiveMinutes?.contains("分钟前"), true)
  }

  /// 进行中这一行只显示转圈，不叠加上一次的结论文案。
  func testRefreshingHidesPreviousOutcomeText() {
    let viewModel = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    viewModel.refreshOutcome = .failed(.unreachable)
    XCTAssertEqual(viewModel.refreshOutcomeText(at: Date()), "无法连接服务器 · 按下重试")

    viewModel.isRefreshing = true

    XCTAssertNil(viewModel.refreshOutcomeText(at: Date()))
  }

  /// 行内文案必须按原因分流：不可重试的失败不能挂「按下重试」，
  /// 否则用户会照着提示反复按同一个按钮、永远得到同一个失败。
  func testOutcomeTextNeverOffersRetryForUnrecoverableFailures() {
    let viewModel = SystemViewModel(apiService: APIService.isolatedTestingInstance())

    for failure in [CredentialRefreshFailure.credentialsRejected, .mfaRequired, .noStoredCredentials,
      .sessionExpired] {
      viewModel.refreshOutcome = .failed(failure)
      let text = viewModel.refreshOutcomeText(at: Date())
      XCTAssertEqual(failure.isRetryable, false)
      XCTAssertEqual(text?.contains("按下重试"), false, "\(failure) 不该提示按下重试：\(text ?? "nil")")
      XCTAssertEqual(text?.contains("请重新登录"), true, "\(failure) 应引导去登录：\(text ?? "nil")")
    }

    // 地址、返回内容类失败再按一次不会变，也不该把人引向登录页。
    viewModel.refreshOutcome = .failed(.unretryable("服务器返回异常"))
    XCTAssertEqual(
      viewModel.refreshOutcomeText(at: Date()), "服务器返回异常 · 检查服务器或代理")

    // 跳转被拒绝：行内只留短句，完整说明进左侧预览；同样不可重试。
    let refused = CredentialRefreshFailure.redirectRefused(
      "服务器反复跳转，已停止请求。请检查服务器地址或反向代理配置。")
    viewModel.refreshOutcome = .failed(refused)
    XCTAssertEqual(refused.isRetryable, false)
    XCTAssertEqual(refused.shortText, "跳转被拒绝")
    XCTAssertEqual(refused.reasonSentence, refused.reasonText)
    XCTAssertTrue(refused.guidance.contains("退出登录"))
    XCTAssertEqual(CredentialRefreshFailure.unreachable.reasonSentence, "无法连接服务器。")
    XCTAssertEqual(refused.reasonText, "服务器反复跳转，已停止请求。请检查服务器地址或反向代理配置。")
    XCTAssertEqual(viewModel.refreshOutcomeText(at: Date()), "跳转被拒绝 · 检查服务器或代理")

    // 服务端拒绝可能随时间变化（例如限频），仍算可重试。
    for failure in [CredentialRefreshFailure.unreachable, .timedOut, .serverUnavailable,
      .rejected("MoviePilot 版本未知")] {
      viewModel.refreshOutcome = .failed(failure)
      let text = viewModel.refreshOutcomeText(at: Date())
      XCTAssertEqual(failure.isRetryable, true)
      XCTAssertEqual(text?.contains("按下重试"), true, "\(failure) 应提示按下重试：\(text ?? "nil")")
    }

    // 限流要等窗口过去，不能催着用户连点。
    viewModel.refreshOutcome = .failed(.rateLimited)
    XCTAssertEqual(viewModel.refreshOutcomeText(at: Date()), "请求频繁 · 稍后再试")
  }

  /// 不可重试的失败必须真的从 `relogin()` 入口走到行内文案，而不只是纯函数成立。
  func testReloginFailureWithoutStoredCredentialsDoesNotOfferRetry() async {
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stored-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    // 清掉已保存的用户名/密码：reloginStoredSession 会直接抛「未找到保存的凭据」。
    service.setStoredCredentialsForTesting(username: nil, password: nil)

    let viewModel = SystemViewModel(apiService: service)
    await viewModel.relogin()

    XCTAssertEqual(viewModel.refreshOutcome, .failed(.noStoredCredentials))
    let text = viewModel.refreshOutcomeText(at: Date())
    XCTAssertEqual(text?.contains("按下重试"), false)
    XCTAssertEqual(text?.contains("请重新登录"), true)
  }

  /// 失败原因要短到能放进一行，且区分「值得重试」和「该去登录」两类。
  func testWriteFailureSeparatesLocalChecksFromMissingReceipts() {
    for error: APIError in [.requestRejected("订阅已变化"), .invalidURL, .credentialsUnavailable, .backendVersionUnavailable] {
      XCTAssertEqual(APIError.WriteFailure(error), .notSent)
    }
    for error: APIError in [.networkError(URLError(.timedOut)), .invalidResponse("缺少回执"), .unknown] {
      XCTAssertEqual(APIError.WriteFailure(error), .unknown)
    }
    XCTAssertEqual(APIError.WriteFailure(APIError.serverMessage("500: 保存失败")), .businessFailure)
  }

  func testRefreshFailureClassifiesErrorsIntoActionableShortReasons() {
    let network = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.networkError(network)), .unreachable)
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.networkError(network)).shortText, "无法连接服务器")
    XCTAssertTrue(CredentialRefreshFailure(error: APIError.networkError(network)).isRetryable)

    let timedOut = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.networkError(timedOut)), .timedOut)
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.httpStatus(statusCode: 502, message: nil)), .serverUnavailable)

    // 凭据被拒重试同样的密码没有意义，不能只给一个「按下重试」。
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.credentialsRejected), .credentialsRejected)
    XCTAssertFalse(CredentialRefreshFailure(error: APIError.credentialsRejected).isRetryable)
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.mfaUnsupported), .mfaRequired)
    XCTAssertFalse(CredentialRefreshFailure(error: APIError.mfaUnsupported).isRetryable)
    // 缺凭据是类型化错误，不靠匹配后端文案。
    XCTAssertEqual(
      CredentialRefreshFailure(error: APIError.credentialsUnavailable), .noStoredCredentials)

    for status in [401, 403, 404, 405, 409, 422] {
      let failure = CredentialRefreshFailure(error: APIError.httpStatus(statusCode: status, message: "429: 稍后重试"))
      XCTAssertEqual(failure, .unretryable("服务器拒绝登录"))
      XCTAssertEqual(failure.recoveryText, "检查服务器或代理")
    }
    for message in ["5 分钟内不允许重复登录", "429: 稍后再试", "408", " 500: 内部错误"] {
      XCTAssertEqual(CredentialRefreshFailure(error: APIError.serverMessage(message)),
        .rejected(message.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    // 裸 DecodingError 不是网络问题，也不是重按一次就能好的失败。
    let decoding = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad"))
    XCTAssertEqual(CredentialRefreshFailure(error: decoding), .unretryable("服务器返回异常"))

    // 地址无效由本机决定，重试同一个按钮只会得到同一个结果。
    XCTAssertEqual(
      CredentialRefreshFailure(error: APIError.invalidURL), .unretryable("服务器地址无效"))
    XCTAssertFalse(CredentialRefreshFailure(error: APIError.invalidURL).isRetryable)
    // `unknown` 只在保存的凭据无法编码时出现：问题在凭据，引导重新输入，不让人去查服务器。
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.unknown), .noStoredCredentials)

    // token 失效不是「没保存凭据」：凭据还在，只是会话过期了，按会话过期引导重新登录。
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.unauthorized), .sessionExpired)
    XCTAssertEqual(CredentialRefreshFailure(error: APIError.unauthorized).shortText, "登录已失效")
    XCTAssertFalse(CredentialRefreshFailure(error: APIError.unauthorized).isRetryable)

    // 业务 403 的空白文案不能拼出「 · 按下重试」。
    XCTAssertEqual(
      CredentialRefreshFailure(error: APIError.confirmedForbidden(statusCode: 403, message: "   ")),
      .rejected("无权访问"))
  }

  /// 失败日志只留结构化摘要：URL 里的凭据、查询参数和服务端正文都不能写进本地日志。
  func testFailureLogDescriptionOmitsURLQueryAndServerText() {
    let url = URL(string: "https://alice:s3cret@example.com:3000/api/v1/login?token=abc123")!
    let networkError = NSError(
      domain: NSURLErrorDomain,
      code: NSURLErrorCannotConnectToHost,
      userInfo: [
        NSURLErrorFailingURLErrorKey: url,
        "NSErrorFailingURLStringKey": url.absoluteString,
      ])
    let networkText = SystemViewModel.logDescription(of: APIError.networkError(networkError))
    XCTAssertEqual(networkText, "networkError(NSURLErrorDomain -1004)")

    let serverText = SystemViewModel.logDescription(
      of: APIError.httpStatus(statusCode: 500, message: "内部错误 alice"))
    XCTAssertEqual(serverText, "httpStatus(500)")
    XCTAssertEqual(SystemViewModel.logDescription(of: APIError.serverMessage("500: 内部错误 alice")), "serverMessage")
    XCTAssertFalse(serverText.contains("alice"))

    XCTAssertEqual(
      SystemViewModel.logDescription(of: APIError.credentialsRejected), "credentialsRejected")
  }

  /// 预览说明是「原因。动作」拼起来的，动作里不能再复述原因。
  func testFailureGuidanceDoesNotRepeatTheShortReason() {
    let failures: [CredentialRefreshFailure] = [
      .unretryable("服务器返回异常"),
      .unretryable("服务器拒绝登录"),
      .sessionExpired,
      .noStoredCredentials,
    ]
    for failure in failures {
      XCTAssertFalse(
        failure.guidance.contains(failure.shortText),
        "\(failure) 的说明重复了原因：\(failure.guidance)")
    }
  }

  /// 没有状态码的业务文案行内截短，完整原文留给预览栏和 VoiceOver。
  /// 登录接口不产生这类文案（带状态码的走上面的分类），这里只钉住截短规则本身。
  func testLongServerMessageIsShortenedInlineButKeptInFull() {
    let failure = CredentialRefreshFailure(
      error: APIError.serverMessage("5 分钟内不允许重复登录"))
    XCTAssertEqual(failure, .rejected("5 分钟内不允许重复登录"))
    XCTAssertEqual(failure.reasonText, "5 分钟内不允许重复登录")
    XCTAssertEqual(failure.shortText, "5 分钟内不允许…")

    let viewModel = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    viewModel.refreshOutcome = .failed(failure)
    XCTAssertEqual(viewModel.refreshOutcomeText(at: Date()), "5 分钟内不允许… · 按下重试")
  }

  /// Apple TV 用遥控器按，提示里不能说「点」。
  func testFailureTextsUseRemotePressWording() {
    let failures: [CredentialRefreshFailure] = [
      .unreachable, .timedOut, .serverUnavailable, .rejected("MoviePilot 版本未知"), .rateLimited,
      .credentialsRejected, .mfaRequired, .noStoredCredentials, .sessionExpired,
      .unretryable("服务器地址无效"),
    ]
    for failure in failures {
      XCTAssertFalse(failure.recoveryText.contains("点"), "\(failure)：\(failure.recoveryText)")
      XCTAssertFalse(failure.guidance.contains("点"), "\(failure)：\(failure.guidance)")
    }
  }

  /// 真实登录请求带状态码失败时，从 `relogin()` 入口按状态码给下一步，会话不被清掉。
  func testReloginHTTPFailuresShowStatusSpecificNextStep() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    let cases: [(status: Int, body: String, expected: CredentialRefreshFailure, text: String)] = [
      // 地址或反代路径错了。
      (404, #"{"detail":"Not Found"}"#, .unretryable("服务器拒绝登录"), "服务器拒绝登录 · 检查服务器或代理"),
      // 代理认证或访问控制挡住，返回的是 HTML 页面。
      (403, "<html><body>Forbidden</body></html>", .unretryable("服务器拒绝登录"),
        "服务器拒绝登录 · 检查服务器或代理"),
      // 代理自己的 401，文案不是 MoviePilot 的「用户名或密码错误」。
      (401, #"{"detail":"Unauthorized"}"#, .unretryable("服务器拒绝登录"),
        "服务器拒绝登录 · 检查服务器或代理"),
      // 代理等不到上游。
      (408, "", .timedOut, "连接超时 · 按下重试"),
      (429, #"{"message":"500: 限流"}"#, .rateLimited, "请求频繁 · 稍后再试"),
      (500, #"{"message":"429: 出错"}"#, .serverUnavailable, "服务器暂不可用 · 按下重试"),
      (502, "", .serverUnavailable, "服务器暂不可用 · 按下重试"),
      (200, #"{"success":false,"message":"429: 维护"}"#, .rejected("429: 维护"), "429: 维护 · 按下重试"),
    ]
    for testCase in cases {
      await SessionRefreshURLProtocol.stub.reset()
      await SessionRefreshURLProtocol.stub.setLoginFailure(
        statusCode: testCase.status, json: testCase.body)
      let sessionRoot = APIService.isolatedManager()
      var service: APIService { sessionRoot.current }
      let snapshot = SystemSessionServiceSnapshot.capture(service: service)
      defer { snapshot.restore(to: service) }
      let user = sessionToken(userId: 1, accessToken: "stored-token", userName: "test-user")
      service.replaceSessionForTesting(
        baseURL: "https://session-refresh-tests.local",
        token: user.access_token,
        currentUser: user
      )
      service.setStoredCredentialsForTesting(username: "test-user", password: "saved-password")

      let viewModel = SystemViewModel(apiService: service)
      await viewModel.relogin()

      XCTAssertEqual(viewModel.refreshOutcome, .failed(testCase.expected), "HTTP \(testCase.status)")
      XCTAssertEqual(
        viewModel.refreshOutcomeText(at: Date()), testCase.text, "HTTP \(testCase.status)")
      XCTAssertEqual(service.token, "stored-token", "HTTP \(testCase.status) 不该清掉会话")
    }
  }

  /// 同账号自动续期后也要清掉旧凭据下的刷新结果。
  func testSameAccountRenewalClearsPreviousRefreshOutcome() {
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let user = sessionToken(userId: 1, accessToken: "stored-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    let viewModel = SystemViewModel(apiService: service)
    viewModel.refreshOutcome = .succeeded(finishedAt: Date())

    let renewed = sessionToken(userId: 1, accessToken: "renewed-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: renewed.access_token,
      currentUser: renewed
    )

    XCTAssertNil(viewModel.refreshOutcome)
  }

  /// 手动刷新在途时，同账号自动续期已经把会话推进了一代：
  /// 迟到的 503 不能再写到新会话上（只比对账号身份的判定会漏掉这条路径）。
  func testLateReloginFailureDoesNotPublishAfterSessionAdvances() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 503)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let user = sessionToken(userId: 1, accessToken: "stored-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let viewModel = SystemViewModel(apiService: service)
    let refreshTask = Task { await viewModel.relogin() }
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    // 同账号续期只更换凭据，页面仍持有原实例。
    let renewed = sessionToken(userId: 1, accessToken: "renewed-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: renewed.access_token,
      currentUser: renewed
    )
    await SessionRefreshURLProtocol.stub.releaseLoginResponses()
    await refreshTask.value

    XCTAssertNil(viewModel.refreshOutcome)
    XCTAssertNil(viewModel.refreshOutcomeText(at: Date()))
  }

  /// 登出后上一次刷新的结论必须消失：它描述的是已经结束的会话。
  func testLogoutClearsPreviousRefreshOutcome() {
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stored-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )

    let viewModel = SystemViewModel(apiService: service)
    viewModel.refreshOutcome = .succeeded(finishedAt: Date())

    service.fixtureManager.logout()

    XCTAssertNil(viewModel.refreshOutcome)
    XCTAssertNil(viewModel.refreshOutcomeText(at: Date()))
  }

  /// 刷新在途时登出：晚到的结果不能写回，也不能把取消报成网络失败。
  /// 终态写入发生在 await 之后，必须按发起时的会话代际复核。
  func testInFlightReloginDoesNotWriteOutcomeAfterLogout() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let user = sessionToken(userId: 1, accessToken: "stored-token", userName: "test-user")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    let viewModel = SystemViewModel(apiService: service)
    let refreshTask = Task { await viewModel.relogin() }
    // 等登录请求真的发出，确认刷新确实在途，再登出制造交错。
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    service.fixtureManager.logout()
    await SessionRefreshURLProtocol.stub.releaseLoginResponses()
    await refreshTask.value

    // 会话已结束：既不能留下「已刷新」，也不能把取消/失效报成网络失败。
    XCTAssertNil(viewModel.refreshOutcome)
    XCTAssertNil(viewModel.refreshOutcomeText(at: Date()))
  }

  func waitUntil(
    timeout: TimeInterval = 1,
    pollInterval: UInt64 = 10_000_000,
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)

    while Date() < deadline {
      if condition() {
        return
      }
      try await Task.sleep(nanoseconds: pollInterval)
    }

    XCTAssertTrue(condition())
  }

  func restoreUserDefaultsString(_ value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  func restoreUserDefaultsArray(_ value: [Any]?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  func effectiveCredential(account: String) -> String? {
    KeychainHelper.shared.read(service: "MoviePilot-TV", account: account)
      ?? UserDefaults.standard.string(forKey: account)
  }

  func clearCredential(account: String) {
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    UserDefaults.standard.removeObject(forKey: account)
  }
}
