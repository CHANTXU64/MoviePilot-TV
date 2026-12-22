import Kingfisher
import XCTest

@testable import MoviePilot_TV

@MainActor
final class TokenPermissionCompatibilityTests: XCTestCase {
  func testKnownStandardUserCannotRequestSuperUserEndpoints() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["manage": true],
      user_name: "ordinary",
      avatar: nil
    )

    XCTAssertFalse(token.canRequestSuperUserEndpoints)
  }

  func testStandardUserOnlyAccessesExplicitlyGrantedPermissions() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": true,
        "search": true,
        "subscribe": false,
        "manage": false,
      ],
      user_name: "limited",
      avatar: nil
    )

    XCTAssertTrue(token.canAccess(.discovery))
    XCTAssertTrue(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertFalse(token.canAccess(.manage))
  }

  func testStandardUserWithEmptyPermissionsHasNoFeatureAccess() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [:],
      user_name: "test",
      avatar: nil
    )

    XCTAssertFalse(token.canAccess(.discovery))
    XCTAssertFalse(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertFalse(token.canAccess(.manage))
    XCTAssertFalse(token.hasLoginAccessibleFeature)
  }

  func testStandardUserWithPartialPermissionsDoesNotFallbackForMissingKeys() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": false],
      user_name: "partial",
      avatar: nil
    )

    XCTAssertFalse(token.canAccess(.discovery))
    XCTAssertFalse(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertFalse(token.canAccess(.manage))
    XCTAssertFalse(token.hasLoginAccessibleFeature)
  }

  func testUnknownPermissionWithoutVisibleTVFeatureDoesNotAllowLogin() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "admin": true,
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": false,
      ],
      user_name: "admin-only",
      avatar: nil
    )

    XCTAssertFalse(token.hasLoginAccessibleFeature)
  }

  func testManageOnlyPermissionAllowsLogin() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": true,
      ],
      user_name: "manage-only",
      avatar: nil
    )

    XCTAssertTrue(token.canAccess(.manage))
    XCTAssertTrue(token.hasLoginAccessibleFeature)
  }

  func testManageOnlyPermissionShowsRecommendedContentPermissionWarning() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": true,
      ],
      user_name: "manage-only",
      avatar: nil
    )

    XCTAssertEqual(token.missingRecommendedContentPermissions, [.discovery, .search, .subscribe])

    let warning = AccountPermissionWarning.warning(for: token)
    XCTAssertEqual(warning?.missingPermissions, [.discovery, .search, .subscribe])
    XCTAssertTrue(warning?.message.contains("页面布局或焦点可能不完整") == true)
  }

  func testRecommendedContentPermissionsDoNotShowWarning() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": true,
        "search": true,
        "subscribe": true,
        "manage": false,
      ],
      user_name: "content-user",
      avatar: nil
    )

    XCTAssertTrue(token.missingRecommendedContentPermissions.isEmpty)
    XCTAssertNil(AccountPermissionWarning.warning(for: token))
  }

  func testSuperUserCanRequestSuperUserEndpoints() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: [:],
      user_name: "admin",
      avatar: nil
    )

    XCTAssertTrue(token.canRequestSuperUserEndpoints)
    XCTAssertTrue(token.canAccess(.discovery))
    XCTAssertTrue(token.canAccess(.search))
    XCTAssertTrue(token.canAccess(.subscribe))
    XCTAssertTrue(token.canAccess(.manage))
    XCTAssertTrue(token.hasLoginAccessibleFeature)
  }

  func testMissingPermissionPayloadHasNoFeatureAccess() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: nil,
      permissions: nil,
      user_name: "legacy",
      avatar: nil
    )

    XCTAssertFalse(token.canRequestSuperUserEndpoints)
    XCTAssertFalse(token.canAccess(.discovery))
    XCTAssertFalse(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertFalse(token.canAccess(.manage))
    XCTAssertFalse(token.hasLoginAccessibleFeature)
  }

  func testMissingCurrentUserShowsOnlyUngatedTabs() {
    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: nil),
      [.home, .system]
    )
  }

  func testLoggedOutServiceDoesNotDefaultAllowProtectedFeatures() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.tokenForTesting = nil
    service.currentUserForTesting = nil

    XCTAssertFalse(service.accessPolicy.canSubscribe)
    XCTAssertFalse(service.accessPolicy.canViewStatus)
  }

  func testStoredUserWithoutAccessibleFeatureDoesNotDefaultAllowBeforeSessionRefresh() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.currentUserForTesting = nil
    service.tokenForTesting = "stored-token"
    persistLoginPermissionStoredCurrentUser(
      """
      {"access_token":"stored-token","token_type":"bearer","super_user":false,"permissions":{"discovery":false,"search":false,"subscribe":false,"manage":false},"user_name":"locked","avatar":null}
      """
    )

    XCTAssertFalse(service.accessPolicy.canExplore)
    XCTAssertFalse(service.accessPolicy.canSearchResources)
    XCTAssertFalse(service.accessPolicy.canSubscribe)
    XCTAssertFalse(service.accessPolicy.canViewStatus)
  }

  func testContentTabsFollowGrantedPermissions() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": false, "search": true],
      user_name: "searcher",
      avatar: nil
    )

    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: token),
      [.home, .search, .system]
    )
  }

  func testManagePermissionShowsStatusTab() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": true,
      ],
      user_name: "manager",
      avatar: nil
    )

    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: token),
      [.home, .status, .system]
    )
  }

  func testLoginAcceptsStandardUserWithoutAnyFunctionalPermission() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(LoginPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(LoginPermissionURLProtocol.self) }

    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    LoginPermissionURLProtocol.stub.reset()
    service.baseURLForTesting = "https://login-permission-tests.local"
    service.tokenForTesting = nil
    service.currentUserForTesting = nil

    let token = try await service.fixtureManager.login(username: "locked", password: "password")

    XCTAssertEqual(token.access_token, "limited-token")
    XCTAssertFalse(token.hasLoginAccessibleFeature)
    XCTAssertFalse(token.canAccess(.discovery))
    XCTAssertFalse(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertFalse(token.canAccess(.manage))
    XCTAssertEqual(service.token, "limited-token")
    XCTAssertEqual(service.currentUser?.user_name, "locked")
  }

  func testLoginAcceptsStandardUserWithEmptyPermissionsPayload() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(LoginPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(LoginPermissionURLProtocol.self) }

    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    LoginPermissionURLProtocol.stub.reset()
    LoginPermissionURLProtocol.stub.permissionsPayload = "{}"
    service.baseURLForTesting = "https://login-permission-tests.local"
    service.tokenForTesting = nil
    service.currentUserForTesting = nil

    let token = try await service.fixtureManager.login(username: "default-user", password: "password")

    XCTAssertEqual(token.permissions, [:])
    XCTAssertFalse(token.hasLoginAccessibleFeature)
    XCTAssertEqual(service.token, "limited-token")
    XCTAssertEqual(service.currentUser?.permissions, [:])
  }

  func testLoginAcceptsManageOnlyUser() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(LoginPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(LoginPermissionURLProtocol.self) }

    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    LoginPermissionURLProtocol.stub.reset()
    LoginPermissionURLProtocol.stub.permissionsPayload = """
      {
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": true
      }
      """
    service.baseURLForTesting = "https://login-permission-tests.local"
    service.tokenForTesting = nil
    service.currentUserForTesting = nil

    let token = try await service.fixtureManager.login(username: "manage-user", password: "password")

    XCTAssertEqual(token.access_token, "limited-token")
    XCTAssertFalse(token.canAccess(.discovery))
    XCTAssertFalse(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertTrue(token.canAccess(.manage))
    XCTAssertNotNil(service.token)
    XCTAssertNotNil(service.currentUser)
  }

  func testLoginSeparatesFeaturesAndIgnoresMalformedCategories() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(LoginPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(LoginPermissionURLProtocol.self) }

    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    LoginPermissionURLProtocol.stub.reset()
    LoginPermissionURLProtocol.stub.permissionsPayload = """
      {
        "discovery": true,
        "search": "true",
        "subscribe": 1,
        "manage": null,
        "features": { "discovery.recommend": true },
        "future_permission": [true]
      }
      """
    service.baseURLForTesting = "https://login-permission-tests.local"
    service.tokenForTesting = nil
    service.currentUserForTesting = nil

    let token = try await service.fixtureManager.login(username: "web-user", password: "password")

    XCTAssertEqual(token.permissions, ["discovery": true])
    XCTAssertTrue(token.canAccess(.discovery))
    XCTAssertFalse(token.canAccess(.search))
    XCTAssertFalse(token.canAccess(.subscribe))
    XCTAssertFalse(token.canAccess(.manage))
  }

  func testCurrentUserRecoveryKeepsNestedFeaturePermissions() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(LoginPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(LoginPermissionURLProtocol.self) }

    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = LoginPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    LoginPermissionURLProtocol.stub.reset()
    LoginPermissionURLProtocol.stub.permissionsPayload = """
      {
        "discovery": true,
        "search": false,
        "features": { "discovery.recommend": true }
      }
      """
    service.baseURLForTesting = "https://login-permission-tests.local"
    service.tokenForTesting = "stored-token"
    service.currentUserForTesting = nil

    await service.refreshCurrentUserForStartup()

    XCTAssertEqual(service.currentUser?.permissions, ["discovery": true, "search": false])
    XCTAssertEqual(service.currentUser?.userPermissions.flags?.features, ["discovery.recommend": true])
    XCTAssertEqual(service.currentUser?.user_name, "refreshed-user")
  }

  func testSuperUserSeesAllContentTabs() {
    let token = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: [:],
      user_name: "admin",
      avatar: nil
    )

    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: token),
      [.home, .subscriptions, .recommend, .explore, .search, .status, .system]
    )
  }

  func testSelectedTabFallsBackWhenCurrentTabBecomesHidden() {
    XCTAssertEqual(
      ContentViewModel.resolvedSelectedTab(
        .status,
        visibleTabs: [.home, .search, .system]
      ),
      .home
    )

    XCTAssertEqual(
      ContentViewModel.resolvedSelectedTab(
        .system,
        visibleTabs: [.home, .search, .system]
      ),
      .system
    )
  }
}

@MainActor
private func persistLoginPermissionStoredCurrentUser(_ json: String) {
  _ = KeychainHelper.shared.save(
    json,
    service: "MoviePilot-TV",
    account: "currentUser"
  )
  UserDefaults.standard.set(json, forKey: "currentUser")
}

private struct LoginPermissionServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let serverURLDefaults: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?
  let persistence: APIServicePersistenceSnapshot

  @MainActor
  static func capture(service: APIService) -> LoginPermissionServiceSnapshot {
    LoginPermissionServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser"),
      persistence: service.persistenceSnapshotForTesting()
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.baseURLForTesting = baseURL
    service.tokenForTesting = token
    service.currentUserForTesting = currentUser
    service.restorePersistenceSnapshotForTesting(persistence)
    restoreUserDefaultsString(serverURLDefaults, forKey: "serverURL")
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
  }

  @MainActor
  private func restoreUserDefaultsString(_ value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(
        keychainValue,
        service: "MoviePilot-TV",
        account: account
      )
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }
    restoreUserDefaultsString(defaultsValue, forKey: account)
  }
}

private final class LoginPermissionURLProtocolStub: @unchecked Sendable {
  var permissionsPayload = """
    {
      "discovery": false,
      "search": false,
      "subscribe": false,
      "manage": false
    }
    """

  func reset() {
    permissionsPayload = """
      {
        "discovery": false,
        "search": false,
        "subscribe": false,
        "manage": false
      }
      """
  }

  func response(for request: URLRequest) -> (Int, Data) {
    guard let path = request.url?.path else {
      return (404, Data())
    }

    switch path {
    case "/api/v1/system/global":
      return (200, Data(#"{"BACKEND_VERSION":"v3.3.5"}"#.utf8))
    case "/api/v1/login/access-token":
      let body = """
        {
          "access_token": "limited-token",
          "token_type": "bearer",
          "super_user": false,
          "permissions": \(permissionsPayload),
          "user_id": 77,
          "user_name": "locked",
          "avatar": null
        }
        """
      return (200, Data(body.utf8))
    case "/api/v1/user/current":
      let body = """
        {
          "id": 77,
          "name": "refreshed-user",
          "is_superuser": false,
          "avatar": null,
          "permissions": \(permissionsPayload)
        }
        """
      return (200, Data(body.utf8))
    default:
      return (404, Data())
    }
  }
}

private final class LoginPermissionURLProtocol: URLProtocol {
  static let stub = LoginPermissionURLProtocolStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "login-permission-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let (status, data) = Self.stub.response(for: request)
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: APIError.invalidURL)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

extension TokenPermissionCompatibilityTests {
  func testStartupUpgradesOnlyVerifiedPermissionsAndPreservesApplicableCaches() async throws {
    let original = APIServicePersistenceSnapshot.capture()
    APIServicePersistenceSnapshot.clearForTesting()
    XCTAssertTrue(APIService.installURLProtocolForTesting(LoginPermissionURLProtocol.self))
    defer {
      APIService.removeURLProtocolForTesting(LoginPermissionURLProtocol.self)
      original.restore()
    }
    let stub = LoginPermissionURLProtocol.stub
    stub.reset()
    let base = "https://login-permission-tests.local"
    let oldUser = Token(
      access_token: "old-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 77, user_name: "refreshed-user", avatar: nil)
    let old = APIService.testingInstance()
    old.fixtureManager.replaceSession(
      baseURL: base, token: oldUser.access_token, currentUser: oldUser,
      username: nil, password: nil, persist: true,
      check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    let previousID = old.fixtureManager.current.session.imageNamespace
    let apiRoot = APIService.testingInstance().fixtureManager
    var api: APIService { apiRoot.current }
    XCTAssertEqual(api.session.imageNamespace, previousID)
    let protected = try XCTUnwrap(URL(string: base + "/api/v1/system/img/poster"))
    let external = try XCTUnwrap(URL(string: "https://image.tmdb.org/t/p/w500/poster.jpg"))
    let protectedKey = api.imageSource(for: protected).cacheKey
    let externalKey = api.imageSource(for: external).cacheKey
    let previousDownloader = try XCTUnwrap(api.imageDownloader(for: protected))
    let previousScope = api.sessionScope

    func formatVersion() throws -> Int? {
      let snapshot = APIServicePersistenceSnapshot.capture()
      let key = SessionStore.recordKey(try XCTUnwrap(apiRoot.recordID))
      let stored = try XCTUnwrap(snapshot.accountKeychain[key] ?? snapshot.accountDefaults[key] as? String)
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(stored.utf8)) as? [String: Any])
      return json["formatVersion"] as? Int
    }
    api.fixtureManager.replaceSession(
      baseURL: base, token: api.token, currentUser: api.currentUser,
      username: nil, password: nil, persist: true,
      source: .renewal, check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: "v3.3.5")))
    XCTAssertNil(try formatVersion())
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer {
      try? FileManager.default.removeItem(at: folder)
      defaults.removePersistentDomain(forName: suite)
    }
    let store = TopShelfSharedStore(containerURL: folder)
    let manager = TopShelfManager(
      manager: api.fixtureManager, store: store, defaults: defaults, fetchSources: { [] },
      fetchRecommendations: { _ in
        [MediaInfo(tmdb_id: 17, title: "电影", type: "电影", poster_path: "https://images.local/17.jpg")]
      },
      fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true }, notifyChange: {})
    manager.start(refreshImmediately: false)
    await manager.refreshNow()
    let snapshot = try XCTUnwrap(try store.loadState()?.snapshot)
    manager.setSynchronizationDeferred(true)

    for payload in [
      #"{"discovery":true}"#,
      #"{"discovery":true,"features":{"discovery.explore":true,"plugin.demo":false,"future":true}}"#,
    ] {
      stub.permissionsPayload = payload
      await api.refreshCurrentUserForStartup()
      XCTAssertEqual(try formatVersion(), 1)
      XCTAssertEqual(api.session.imageNamespace, previousID)
      XCTAssertTrue(api.sessionScope === previousScope)
      XCTAssertEqual(api.imageSource(for: protected).cacheKey, protectedKey)
      XCTAssertEqual(try store.loadState()?.snapshot, snapshot)
    }
    let restored = APIService.testingInstance()
    XCTAssertEqual(restored.currentUser?.userPermissions.flags?.features, [
      "discovery.explore": true, "plugin.demo": false, "future": true,
    ])
    stub.permissionsPayload = #"{"discovery":true,"features":{"discovery.explore":false}}"#
    await api.refreshCurrentUserForStartup()
    XCTAssertFalse(api.accessPolicy.canViewDetails)
    XCTAssertFalse(api.sessionScope === previousScope)
    XCTAssertNotEqual(api.session.imageNamespace, previousID)
    XCTAssertTrue(api.imageDownloader(for: protected) !== previousDownloader)
    XCTAssertEqual(api.imageSource(for: protected).cacheKey, protectedKey)
    XCTAssertEqual(api.imageSource(for: external).cacheKey, externalKey)
    XCTAssertNil(try store.loadState()?.snapshot)
    XCTAssertNil(try store.loadState()?.refreshConfiguration)
    XCTAssertFalse(APIService.testingInstance().accessPolicy.canViewDetails)
  }
}
