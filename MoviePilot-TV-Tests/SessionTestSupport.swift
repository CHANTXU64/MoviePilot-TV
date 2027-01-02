#if !TESTING
  #error("Hosted tests require the Testing configuration to isolate App data and Keychain.")
#endif

import Foundation
import XCTest

@testable import MoviePilot_TV

extension SubscribeSheetViewModel {
  /// 直接布置当前账号的记录。跨换票的用例从实际入口取得编辑请求。
  convenience init(subscribe: Subscribe, isNewSubscription: Bool = false, apiService: APIService) {
    self.init(request: SubscriptionEditorRequest(subscribe: subscribe, origin: apiService.subscriptionOrigin,
      isNewSubscription: isNewSubscription), apiService: apiService)
  }
}

struct APIServicePersistenceSnapshot {
  private static let keychainService = "MoviePilot-TV"
  private static let legacyAccounts = ["accessToken", "currentUser", "username", "password"]

  let accountDefaults: [String: Any]
  let accountKeychain: [String: String]
  let marker: Data?
  let keychainRecord: String?
  let defaultsRecord: String?
  let loginDraftMarker: Data?
  let loginDraftKeychainRecord: String?
  let loginDraftDefaultsRecord: String?
  let serverURL: String?
  let username: String?
  let password: String?
  let legacyKeychainValues: [String: String]
  let legacyDefaultsValues: [String: String]

  @MainActor
  private static var accountKeys: [String] {
    let store = SessionStore()
    var ids = store.index.accounts.map(\.id)
    if let raw = store.defaults.stringArray(forKey: SessionStore.migrationKey)?.last,
      let id = UUID(uuidString: raw), !ids.contains(id) { ids.append(id) }
    return [SessionStore.indexKey, SessionStore.migrationKey, SessionStore.legacyConsentKey]
      + ids.flatMap { [SessionStore.recordKey($0), SessionStore.markerKey($0)] }
      + store.defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(SessionStore.consentPrefix) }
  }

  @MainActor
  static func capture() -> APIServicePersistenceSnapshot {
    let keys = accountKeys
    let accountDefaults = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
      UserDefaults.standard.object(forKey: key).map { (key, $0) }
    })
    let accountKeychain = Dictionary(uniqueKeysWithValues: keys.compactMap { key -> (String, String)? in
      guard key.hasPrefix("sessionRecord.") else { return nil }
      return KeychainHelper.shared.read(service: keychainService, account: key).map { (key, $0) }
    })
    let keychainRecord = KeychainHelper.shared.read(
      service: keychainService,
      account: "sessionRecord.v2"
    )
    let defaultsRecord = UserDefaults.standard.string(forKey: "sessionRecord.v2")
    let active = SessionStore.recordKey(SessionStore().index.restoreID)
    let credentials = (accountKeychain[active] ?? accountDefaults[active] as? String ?? keychainRecord ?? defaultsRecord)
      .flatMap { $0.data(using: .utf8) }
      .flatMap { try? JSONDecoder().decode(StoredSessionCredentials.self, from: $0) }
    return APIServicePersistenceSnapshot(
      accountDefaults: accountDefaults, accountKeychain: accountKeychain,
      marker: UserDefaults.standard.data(forKey: "sessionMarker.v2"),
      keychainRecord: keychainRecord,
      defaultsRecord: defaultsRecord,
      loginDraftMarker: UserDefaults.standard.data(forKey: "loginDraftMarker.v1"),
      loginDraftKeychainRecord: KeychainHelper.shared.read(
        service: keychainService,
        account: "loginDraft.v1"
      ),
      loginDraftDefaultsRecord: UserDefaults.standard.string(forKey: "loginDraft.v1"),
      serverURL: UserDefaults.standard.string(forKey: "serverURL"),
      username: credentials?.username,
      password: credentials?.password,
      legacyKeychainValues: Dictionary(
        uniqueKeysWithValues: legacyAccounts.compactMap { account in
          KeychainHelper.shared.read(service: keychainService, account: account)
            .map { (account, $0) }
        }
      ),
      legacyDefaultsValues: Dictionary(
        uniqueKeysWithValues: legacyAccounts.compactMap { account in
          UserDefaults.standard.string(forKey: account).map { (account, $0) }
        }
      )
    )
  }

  /// 仅在独立测试 App 的存储内清空 fixture，避免测试实例继承上一用例的会话。
  @MainActor
  static func clearAccountSlots() {
    for key in accountKeys {
      UserDefaults.standard.removeObject(forKey: key)
      if key.hasPrefix("sessionRecord.") {
        _ = KeychainHelper.shared.delete(service: keychainService, account: key)
      }
    }
  }

  @MainActor
  static func clearForTesting() {
    clearAccountSlots()
    UserDefaults.standard.removeObject(forKey: "sessionMarker.v2")
    UserDefaults.standard.removeObject(forKey: "sessionRecord.v2")
    UserDefaults.standard.removeObject(forKey: "loginDraftMarker.v1")
    UserDefaults.standard.removeObject(forKey: "loginDraft.v1")
    UserDefaults.standard.removeObject(forKey: "serverURL")
    _ = KeychainHelper.shared.delete(service: keychainService, account: "sessionRecord.v2")
    _ = KeychainHelper.shared.delete(service: keychainService, account: "loginDraft.v1")
    for account in legacyAccounts {
      _ = KeychainHelper.shared.delete(service: keychainService, account: account)
      UserDefaults.standard.removeObject(forKey: account)
    }
  }

  @MainActor
  func restore() {
    Self.clearAccountSlots()
    for (key, value) in accountDefaults { UserDefaults.standard.set(value, forKey: key) }
    for (key, value) in accountKeychain {
      _ = KeychainHelper.shared.save(value, service: Self.keychainService, account: key)
    }
    if let serverURL {
      UserDefaults.standard.set(serverURL, forKey: "serverURL")
    } else {
      UserDefaults.standard.removeObject(forKey: "serverURL")
    }

    if let marker {
      UserDefaults.standard.set(marker, forKey: "sessionMarker.v2")
    } else {
      UserDefaults.standard.removeObject(forKey: "sessionMarker.v2")
    }

    if let keychainRecord {
      _ = KeychainHelper.shared.save(
        keychainRecord,
        service: "MoviePilot-TV",
        account: "sessionRecord.v2"
      )
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "sessionRecord.v2")
    }

    if let defaultsRecord {
      UserDefaults.standard.set(defaultsRecord, forKey: "sessionRecord.v2")
    } else {
      UserDefaults.standard.removeObject(forKey: "sessionRecord.v2")
    }

    if let loginDraftMarker {
      UserDefaults.standard.set(loginDraftMarker, forKey: "loginDraftMarker.v1")
    } else {
      UserDefaults.standard.removeObject(forKey: "loginDraftMarker.v1")
    }

    if let loginDraftKeychainRecord {
      _ = KeychainHelper.shared.save(
        loginDraftKeychainRecord,
        service: "MoviePilot-TV",
        account: "loginDraft.v1"
      )
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: "loginDraft.v1")
    }

    if let loginDraftDefaultsRecord {
      UserDefaults.standard.set(loginDraftDefaultsRecord, forKey: "loginDraft.v1")
    } else {
      UserDefaults.standard.removeObject(forKey: "loginDraft.v1")
    }

    for account in Self.legacyAccounts {
      if let value = legacyKeychainValues[account] {
        _ = KeychainHelper.shared.save(value, service: "MoviePilot-TV", account: account)
      } else {
        _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
      }
      if let value = legacyDefaultsValues[account] {
        UserDefaults.standard.set(value, forKey: account)
      } else {
        UserDefaults.standard.removeObject(forKey: account)
      }
    }
  }
}

private struct StoredSessionCredentials: Decodable {
  let username: String?
  let password: String?
}

@MainActor
private var apiServiceProtocolClasses: [AnyClass] = []

@MainActor
extension APIService {
  /// 仅用于测试明确持有管理器的客户端。验证释放行为时直接检查 sessionManager。
  var fixtureManager: SessionManager {
    guard let sessionManager else { preconditionFailure("测试必须持有客户端所属的会话管理器") }
    return sessionManager
  }

  var storedCredentialsForTesting: (username: String?, password: String?) {
    (fixtureManager.storedUsername, fixtureManager.storedPassword)
  }

  var baseURLForTesting: String {
    get { baseURL }
    set {
      replaceSessionForTesting(baseURL: newValue, token: token, currentUser: currentUser)
    }
  }

  var tokenForTesting: String? {
    get { token }
    set {
      replaceSessionForTesting(baseURL: baseURL, token: newValue, currentUser: currentUser)
    }
  }

  var currentUserForTesting: Token? {
    get { currentUser }
    set {
      replaceSessionForTesting(baseURL: baseURL, token: token, currentUser: newValue)
    }
  }

  /// 生命周期与图片测试需要真实的详情访问权限，不能依赖测试宿主残留的账号。
  static func detailTestingInstance(userID: Int = 42) -> APIService {
    let service = isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "https://detail-tests.local", token: "test-token",
      currentUser: Token(
        access_token: "test-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], user_id: userID, user_name: "viewer", avatar: nil))
    return service
  }

  static func testingManager(
    configuration: URLSessionConfiguration, type: APIService.Type = APIService.self
  ) -> SessionManager {
    let manager = SessionManager(sessionConfiguration: configuration, serviceType: type)
    TestSessionLifetime.shared.hold(manager)
    return manager
  }

  static func isolatedManager(mediaStores: ServerMediaStores = ServerMediaStores()) -> SessionManager {
    let persistence = APIServicePersistenceSnapshot.capture()
    APIServicePersistenceSnapshot.clearForTesting()
    defer { persistence.restore() }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = apiServiceProtocolClasses
    return SessionManager(sessionConfiguration: configuration, mediaStores: mediaStores)
  }

  static func testingInstance() -> APIService {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = apiServiceProtocolClasses
    return testingManager(configuration: configuration).current
  }

  static func testingInstance(defaults: UserDefaults) -> APIService {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = apiServiceProtocolClasses
    let manager = SessionManager(
      store: SessionStore(defaults: defaults, keychain: TestKeychain()), sessionConfiguration: configuration)
    TestSessionLifetime.shared.hold(manager)
    return manager.current
  }

  static func isolatedTestingInstance() -> APIService {
    isolatedTestingInstance { testingManager(configuration: $0).current }
  }

  static func isolatedTestingInstance(
    make: @MainActor (URLSessionConfiguration) -> APIService
  ) -> APIService {
    let persistence = APIServicePersistenceSnapshot.capture()
    APIServicePersistenceSnapshot.clearForTesting()
    defer { persistence.restore() }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = apiServiceProtocolClasses
    return make(configuration)
  }

  static func installURLProtocolForTesting(_ protocolClass: URLProtocol.Type) -> Bool {
    guard !apiServiceProtocolClasses.contains(where: { $0 == protocolClass }) else {
      return true
    }
    apiServiceProtocolClasses.append(protocolClass)
    return true
  }

  static func removeURLProtocolForTesting(_ protocolClass: URLProtocol.Type) {
    apiServiceProtocolClasses.removeAll { $0 == protocolClass }
  }

  func replaceSessionForTesting(
    baseURL: String,
    token: String?,
    currentUser: Token?,
    username: String? = nil,
    password: String? = nil,
    cookies: [HTTPCookie] = []
  ) {
    replaceSessionWithoutPersistingServerURL(
      baseURL: baseURL, token: token, currentUser: currentUser,
      username: username, password: password, cookies: cookies)
    fixtureManager.loginDraft = nil
  }

  func setStoredCredentialsForTesting(username: String?, password: String?) {
    replaceSessionWithoutPersistingServerURL(
      baseURL: baseURL, token: token, currentUser: currentUser,
      username: username, password: password, cookies: [])
  }

  private func replaceSessionWithoutPersistingServerURL(
    baseURL: String,
    token: String?,
    currentUser: Token?,
    username: String?,
    password: String?,
    cookies: [HTTPCookie]
  ) {
    fixtureManager.configureFixture(
      baseURL: baseURL, token: token, currentUser: currentUser,
      username: username, password: password, cookies: cookies)
  }

  func persistenceSnapshotForTesting() -> APIServicePersistenceSnapshot {
    APIServicePersistenceSnapshot.capture()
  }

  func restorePersistenceSnapshotForTesting(_ snapshot: APIServicePersistenceSnapshot) {
    snapshot.restore()
  }
}

final class NotificationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func count() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }

  func increment() {
    lock.lock()
    defer { lock.unlock() }
    value += 1
  }
}

struct SystemSessionServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let loginDraft: LoginDraft?
  let storedUsername: String?
  let storedPassword: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?
  let settings: GlobalSettings?
  let useImageCache: Bool
  let usernameKeychain: String?
  let passwordKeychain: String?
  let usernameDefaults: String?
  let passwordDefaults: String?
  let persistence: APIServicePersistenceSnapshot

  @MainActor
  static func capture(service: APIService) -> SystemSessionServiceSnapshot {
    SystemSessionServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      loginDraft: service.fixtureManager.loginDraft,
      storedUsername: service.storedCredentialsForTesting.username,
      storedPassword: service.storedCredentialsForTesting.password,
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(
        service: "MoviePilot-TV",
        account: "currentUser"
      ),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser"),
      settings: service.settings,
      useImageCache: service.useImageCache,
      usernameKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "username"),
      passwordKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "password"),
      usernameDefaults: UserDefaults.standard.string(forKey: "username"),
      passwordDefaults: UserDefaults.standard.string(forKey: "password"),
      persistence: service.persistenceSnapshotForTesting()
    )
  }

  @MainActor
  func restore(to service: APIService) {
    let service = service.fixtureManager.current
    service.replaceSessionForTesting(
      baseURL: baseURL,
      token: token,
      currentUser: currentUser,
      username: storedUsername,
      password: storedPassword
    )
    service.fixtureManager.loginDraft = loginDraft
    service.settingsForTesting = settings
    service.useImageCache = useImageCache
    service.restorePersistenceSnapshotForTesting(persistence)
    restoreCredential(
      account: "accessToken",
      keychainValue: tokenKeychain,
      defaultsValue: tokenDefaults
    )
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
    restoreCredential(
      account: "username",
      keychainValue: usernameKeychain,
      defaultsValue: usernameDefaults
    )
    restoreCredential(
      account: "password",
      keychainValue: passwordKeychain,
      defaultsValue: passwordDefaults
    )
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(keychainValue, service: "MoviePilot-TV", account: account)
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }

    if let defaultsValue {
      UserDefaults.standard.set(defaultsValue, forKey: account)
    } else {
      UserDefaults.standard.removeObject(forKey: account)
    }
  }
}

extension URLRequest {
  nonisolated func discRangeForTesting(size: Int) -> Range<Int>? {
    guard let value = value(forHTTPHeaderField: "Range"),
      let match = value.wholeMatch(of: /bytes=([0-9]+)-([0-9]+)/),
      let start = Int(match.output.1), let last = Int(match.output.2), start <= last, last < size else { return nil }
    return start..<(last + 1)
  }

  /// URLSession 可能把正文转换为一次性流。替身收到请求时立即读取，避免等到断言时流已关闭。
  nonisolated func readBodyForTesting() -> Data? {
    if let body = httpBody {
      return body
    }
    guard let stream = httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data.isEmpty ? nil : data
  }
}

actor SessionRefreshURLProtocolStub {
  private var discListings: [String: Data] = [:]
  private var discFiles: [String: Data] = [:]

  func respondToDiscDownload(_ file: DiscFileItem, bytes: Data) throws {
    try respondToDiscList(file.path, items: [file])
    discFiles[file.path] = bytes
  }
  private(set) var discRequests: [String] = []

  func respondToDiscList(_ path: String, items: [DiscFileItem]) throws {
    discListings[path] = try JSONEncoder().encode(items)
  }

  func readCachePolicy(for path: String) -> URLRequest.CachePolicy? {
    requests.last { $0.httpMethod == "GET" && $0.url?.path == "/api/v1" + path }?.cachePolicy
  }

  func queries(_ path: String) -> [[String: String]] {
    requests.compactMap { request in
      guard let url = request.url, url.path == "/api/v1" + path else { return nil }
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      return items.reduce(into: [:]) { $0[$1.name] = $1.value }
    }
  }

  func calls(under prefix: String) -> [String] {
    requests.compactMap { request in
      guard let path = request.url?.path, path.hasPrefix("/api/v1" + prefix) else { return nil }
      return (request.httpMethod ?? "GET") + " " + path
    }
  }

  private var requests: [URLRequest] = []
  private var sheetBodies: [String: [Data]] = [:]

  func recordedBodies(_ path: String) -> [Data] {
    sheetBodies["/api/v1" + path] ?? []
  }

  private(set) var missingSeasonQueryBodies: [Data] = []
  private(set) var lastLoginName: String?
  private(set) var lastLoginPassword: String?
  private var responses: [String: (Int, Data, [String: String])] = [:]
  private var loginResponses: [String: Data] = [:]
  private var heldPath: String?
  private var heldMethod: String?
  private var heldAuthorization: String?
  private var release: CheckedContinuation<Void, Never>?

  func respond(_ path: String, status: Int = 200, json: String = "{}", headers: [String: String] = [:]) {
    responses["/api/v1" + path] = (status, Data(json.utf8), headers)
  }

  func respond(_ path: String, data: Data, headers: [String: String]) {
    responses["/api/v1" + path] = (200, data, headers)
  }

  func respondToLogin(username: String, json: String) {
    loginResponses[username] = Data(json.utf8)
  }

  func holdNext(_ path: String, method: String? = nil, authorization: String? = nil) {
    heldPath = "/api/v1" + path
    heldMethod = method
    heldAuthorization = authorization
  }

  func resumeHeld(holdingNext path: String? = nil) {
    heldPath = path.map { "/api/v1" + $0 }
    heldMethod = nil
    heldAuthorization = nil
    release?.resume()
    release = nil
  }
  private var loginFailureStatusCode: Int?
  private var loginFailureJSON = #"{"detail":"用户名或密码错误"}"#
  private var loginFailureHeaders: [String: String] = [:]
  private var loginTransportErrorCode: URLError.Code?
  private var loginNoAccessibleFeatureResponse = false
  private var holdLoginResponses = false
  private var loginWaiters: [CheckedContinuation<Void, Never>] = []
  private var holdUnauthorizedResponses = false
  private var unauthorizedWaiters: [CheckedContinuation<Void, Never>] = []
  private var resourceCookie: String?
  private var unauthorizedPath: String?
  private var unauthorizedStatusCode = 401
  private var currentUserFailureStatusCode: Int?
  private var currentUserFailureJSON = #"{"detail":"token校验不通过"}"#
  private var currentUserFailureHeaders: [String: String] = [:]
  private var heldCurrentUserRequest: Int?
  private var currentUserWaiters: [CheckedContinuation<Void, Never>] = []

  func reset() {
    requests.removeAll()
    sheetBodies.removeAll()
    discListings.removeAll()
    discFiles.removeAll()
    discRequests.removeAll()
    missingSeasonQueryBodies.removeAll()
    lastLoginName = nil
    lastLoginPassword = nil
    responses.removeAll()
    loginResponses.removeAll()
    resumeHeld()
    loginFailureStatusCode = nil
    loginFailureJSON = #"{"detail":"用户名或密码错误"}"#
    loginFailureHeaders = [:]
    loginTransportErrorCode = nil
    loginNoAccessibleFeatureResponse = false
    holdLoginResponses = false
    loginWaiters.forEach { $0.resume() }
    loginWaiters.removeAll()
    holdUnauthorizedResponses = false
    unauthorizedWaiters.forEach { $0.resume() }
    unauthorizedWaiters.removeAll()
    resourceCookie = nil
    unauthorizedPath = nil
    unauthorizedStatusCode = 401
    currentUserFailureStatusCode = nil
    currentUserFailureJSON = #"{"detail":"token校验不通过"}"#
    currentUserFailureHeaders = [:]
    heldCurrentUserRequest = nil
    currentUserWaiters.forEach { $0.resume() }
    currentUserWaiters.removeAll()
  }

  func setLoginFailure(
    statusCode: Int?,
    json: String = #"{"detail":"用户名或密码错误"}"#,
    headers: [String: String] = [:]
  ) {
    loginFailureStatusCode = statusCode
    loginFailureJSON = json
    loginFailureHeaders = headers
  }

  func setLoginTransportError(_ code: URLError.Code?) {
    loginTransportErrorCode = code
  }

  func setCurrentUserFailure(
    statusCode: Int?,
    json: String = #"{"detail":"token校验不通过"}"#,
    headers: [String: String] = [:]
  ) {
    currentUserFailureStatusCode = statusCode
    currentUserFailureJSON = json
    currentUserFailureHeaders = headers
  }

  func setLoginNoAccessibleFeatureResponse(_ enabled: Bool) {
    loginNoAccessibleFeatureResponse = enabled
  }

  func setHoldLoginResponses(_ enabled: Bool) {
    holdLoginResponses = enabled
  }

  func waitForLoginRequest() async {
    await waitForRequest(path: "/api/v1/login/access-token")
  }

  func releaseLoginResponses() {
    holdLoginResponses = false
    loginWaiters.forEach { $0.resume() }
    loginWaiters.removeAll()
  }

  func setHoldUnauthorizedResponses(_ enabled: Bool) {
    holdUnauthorizedResponses = enabled
  }

  func releaseUnauthorizedResponses() {
    holdUnauthorizedResponses = false
    unauthorizedWaiters.forEach { $0.resume() }
    unauthorizedWaiters.removeAll()
  }

  /// 指定从 reset 起的第几次请求，避免靠重试延迟区分初次探测与后台重试。
  func holdCurrentUserResponse(onRequest number: Int = 1) {
    heldCurrentUserRequest = number
  }

  func releaseCurrentUserResponses() {
    heldCurrentUserRequest = nil
    currentUserWaiters.forEach { $0.resume() }
    currentUserWaiters.removeAll()
  }

  func waitForRequest(path: String, count: Int = 1) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while requests.filter({ $0.url?.path == path }).count < count {
      guard ContinuousClock.now < deadline else {
        XCTFail("未等到第 \(count) 次请求 \(path)")
        return
      }
      await Task.yield()
    }
  }

  func setResourceCookie(_ cookie: String?) {
    resourceCookie = cookie
  }

  func setUnauthorizedPath(_ path: String?, statusCode: Int = 401) {
    unauthorizedPath = path
    unauthorizedStatusCode = statusCode
  }

  func requestPaths() -> [String] {
    requests.map { $0.url?.path ?? "" }
  }

  func header(named name: String, forPath path: String) -> String? {
    requests.last(where: { $0.url?.path == path })?.value(forHTTPHeaderField: name)
  }

  func response(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
    requests.append(request)
    guard let url = request.url else {
      throw URLError(.badURL)
    }

    if url.path == "/api/v1/storage/download", !discFiles.isEmpty, let body = request.readBodyForTesting() {
      let path = try JSONDecoder().decode(DiscFileItem.Input.self, from: body).path
      if let bytes = discFiles[path] {
        let range = request.discRangeForTesting(size: bytes.count)
        var headers = ["Content-Length": String(range?.count ?? bytes.count), "ETag": "\"disc-1\""]
        if let range { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(bytes.count)" }
        if let http = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206, httpVersion: nil, headerFields: headers) {
          return (http, range.map { bytes.subdata(in: $0) } ?? bytes)
        }
      }
    }
    if url.path == "/api/v1/storage/agent/list" || url.path == "/api/v1/storage/list",
      !discListings.isEmpty, let body = request.readBodyForTesting() {
      let path = try JSONDecoder().decode(DiscFileItem.Input.self, from: body).path
      discRequests.append(path)
      if let data = discListings[path], let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
        return (response, data)
      }
    }
    if url.path == "/api/v1/mediaserver/notexists", let body = request.readBodyForTesting() {
      missingSeasonQueryBodies.append(body)
    }
    if (url.path == "/api/v1/download" || url.path.hasPrefix("/api/v1/download/") || url.path.hasPrefix("/api/v1/transfer/manual")),
      let body = request.readBodyForTesting() {
      sheetBodies[url.path, default: []].append(body)
    }
    let isLogin = url.path == "/api/v1/login/access-token"
    var loginResponse: (Int, Data, [String: String])?
    if isLogin, let body = request.readBodyForTesting() {
      var form = URLComponents()
      form.percentEncodedQuery = String(decoding: body, as: UTF8.self)
      lastLoginName = form.queryItems?.first { $0.name == "username" }?.value
      lastLoginPassword = form.queryItems?.first { $0.name == "password" }?.value
      if let lastLoginName, let data = loginResponses[lastLoginName] { loginResponse = (200, data, [:]) }
    }
    if isLogin, holdLoginResponses {
      await withCheckedContinuation { continuation in
        loginWaiters.append(continuation)
      }
    }
    if let (code, body, headers) = loginResponse ?? responses[url.path] {
      if heldPath == url.path, heldMethod == nil || heldMethod == request.httpMethod,
        heldAuthorization == nil || heldAuthorization == request.value(forHTTPHeaderField: "Authorization") {
        heldPath = nil
        await withCheckedContinuation { release = $0 }
      }
      if code < 0 { throw URLError(code == -1 ? .timedOut : URLError.Code(rawValue: code)) }
      let http = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
      return (http, body)
    }
    if !isLogin, unauthorizedPath.map({ url.path.hasPrefix($0) }) == true,
      holdUnauthorizedResponses
    {
      await withCheckedContinuation { continuation in
        unauthorizedWaiters.append(continuation)
      }
    }
    if url.path == "/api/v1/user/current", let heldCurrentUserRequest,
      requests.filter({ $0.url?.path == url.path }).count == heldCurrentUserRequest
    {
      self.heldCurrentUserRequest = nil
      await withCheckedContinuation { continuation in
        currentUserWaiters.append(continuation)
      }
    }
    if isLogin, let loginTransportErrorCode {
      throw URLError(loginTransportErrorCode)
    }

    let rejectsCurrentToken = unauthorizedPath.map({ url.path.hasPrefix($0) }) == true
      && request.value(forHTTPHeaderField: "Authorization") != "Bearer fresh-token"
    let statusCode = if url.path == "/api/v1/user/current", let currentUserFailureStatusCode {
      currentUserFailureStatusCode
    } else if rejectsCurrentToken {
      unauthorizedStatusCode
    } else if isLogin {
      loginFailureStatusCode ?? 200
    } else {
      200
    }
    var headers = ["Content-Type": "application/json"]
    if isLogin, statusCode != 200 {
      headers.merge(loginFailureHeaders) { _, new in new }
    }
    if url.path == "/api/v1/user/current", statusCode != 200 {
      headers.merge(currentUserFailureHeaders) { _, new in new }
    }
    if isLogin, statusCode == 200, let resourceCookie {
      headers["Set-Cookie"] = "\(resourceCookie); Path=/api/v1; HttpOnly"
    }
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: nil,
      headerFields: headers
    )!
    let data: Data
    if url.path == "/api/v1/user/current", currentUserFailureStatusCode != nil {
      data = currentUserFailureJSON.data(using: .utf8)!
    } else if isLogin, loginFailureStatusCode != nil {
      data = loginFailureJSON.data(using: .utf8)!
    } else if url.path == "/api/v1/user/current" {
      data =
        #"{"id":1,"name":"token-only-user","email":null,"is_active":true,"is_superuser":false,"avatar":null,"is_otp":false,"permissions":{"discovery":true,"search":true,"subscribe":false,"manage":false},"settings":{}}"#
        .data(using: .utf8)!
    } else if url.path == "/api/v1/search/title/stream", statusCode == 200 {
      data = Data("data: {\"type\":\"done\",\"text\":\"恢复后的搜索\"}\n\n".utf8)
    } else if url.path == "/api/v1/dashboard/storage" {
      data = #"{"total_storage":100,"used_storage":40}"#.data(using: .utf8)!
    } else if url.path == "/api/v1/system/global" {
      data = #"{"success":true,"data":{"BACKEND_VERSION":"v2.15.5"}}"#.data(using: .utf8)!
    } else if statusCode == 401 || statusCode == 403 {
      data = #"{"success":false,"message":"unauthorized"}"#.data(using: .utf8)!
    } else if loginNoAccessibleFeatureResponse {
      data =
        #"{"access_token":"fresh-token","token_type":"bearer","super_user":false,"permissions":{"discovery":false,"search":false,"subscribe":false,"manage":false},"user_id":2,"user_name":"locked","avatar":null}"#
        .data(using: .utf8)!
    } else {
      data =
        #"{"access_token":"fresh-token","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true},"user_id":1,"user_name":"test-user","avatar":null}"#
        .data(using: .utf8)!
    }
    return (response, data)
  }
}

final class SessionRefreshURLProtocol: URLProtocol {
  static let stub = SessionRefreshURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "session-refresh-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = SessionRefreshURLProtocolTaskContext(
      request: request,
      clientBox: SessionRefreshURLProtocolClientBox(protocolInstance: self, client: client)
    )
    loadingTask = SessionRefreshURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: SessionRefreshURLProtocolTaskContext)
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

private final class SessionRefreshURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: SessionRefreshURLProtocolClientBox

  init(request: URLRequest, clientBox: SessionRefreshURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class SessionRefreshURLProtocolClientBox: @unchecked Sendable {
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

/// 旧页面用例只接收客户端。由 XCTest 按用例持有其根对象，避免客户端反向强持有管理器。
private final class TestSessionLifetime: NSObject, XCTestObservation, @unchecked Sendable {
  static let shared = TestSessionLifetime()
  private let lock = NSLock()
  private var managers: [SessionManager] = []

  override init() {
    super.init()
    XCTestObservationCenter.shared.addTestObserver(self)
  }

  func hold(_ manager: SessionManager) {
    lock.withLock { managers.append(manager) }
  }

  func testCaseDidFinish(_ testCase: XCTestCase) {
    let release = { [self] in lock.withLock { managers.removeAll() } }
    if Thread.isMainThread { release() } else { DispatchQueue.main.sync(execute: release) }
  }
}

extension AccountDataScope {
  var hasSearchSuggestions: Bool {
    store.searchSuggestions.hasRecords(accountKey: searchAccount?.key)
  }

  /// 清空这个账号的最近搜索和片名候选，让用例从没有记录开始。
  @discardableResult
  func clearSearchRecords() async -> Bool {
    guard let account = searchAccount else { return false }
    store.searchHistory.clear(accountKey: account.key)
    return await store.searchSuggestions.clear(accountKey: account.key)
  }
}
