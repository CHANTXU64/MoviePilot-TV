import Combine
import XCTest

@testable import MoviePilot_TV

@MainActor
final class HomeViewModelMediaServerSnapshotTests: XCTestCase {
  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(HomeMediaServerSnapshotURLProtocol.self))
    HomeMediaServerSnapshotURLProtocol.stub.reset()
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(HomeMediaServerSnapshotURLProtocol.self)
    HomeMediaServerSnapshotURLProtocol.stub.reset()
    super.tearDown()
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://home-snapshot-tests.local"
    service.tokenForTesting = "snapshot-token"
    service.currentUserForTesting = Token(
      access_token: "snapshot-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: true,
      ],
      user_name: "snapshot-admin",
      avatar: nil
    )
    return service
  }

  func testCompletionRespectsCatalogAndEachServersOrdering() async throws {
    let service = makeService()
    service.currentUserForTesting = Token(
      access_token: "snapshot-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: ["discovery": true], user_id: 12, user_name: "snapshot-admin", avatar: nil)
    let scope = service.accountData
    await scope.store.searchSuggestions.prepare(accountKey: try XCTUnwrap(scope.searchAccount?.key))
    let first = (1...6).map { "系列乙\($0)" }
    let second = (1...6).map { "系列甲\($0)" }
    let stub = HomeMediaServerSnapshotURLProtocol.stub
    stub.setLatestResult(server: "plex", .success(second))
    stub.setLatestResult(server: "emby", .success(first))
    let model = HomeViewModel(apiService: service)
    await model.refreshData()
    XCTAssertEqual(model.latestMediaServers, ["emby", "plex"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("系列"), Array((first + second).prefix(10)))
    model.selectedLatestMediaServer = "plex"
    await model.refreshData()
    XCTAssertEqual(scope.suggestionSnapshot.matches("系列"), Array((first + second).prefix(10)))
  }

  func testLatestPollingPublishesOnlyChangedCards() async throws {
    let model = HomeViewModel(apiService: makeService())
    let stub = HomeMediaServerSnapshotURLProtocol.stub
    await model.loadData()
    let first = try XCTUnwrap(model.latestMedia.first)
    XCTAssertEqual(first.title, "Emby Latest")
    let before = stub.requestPaths().count
    var changes = 0
    let observation = model.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }

    await model.refreshData(includeContinueWatching: false)
    XCTAssertTrue(stub.requestPaths().dropFirst(before).contains("/api/v1/mediaserver/latest"))
    XCTAssertEqual(changes, 0)

    stub.setLatestResult(server: "emby", .success(["改名"]))
    await model.refreshData(includeContinueWatching: false)
    XCTAssertGreaterThan(changes, 0)
    XCTAssertEqual(model.latestMedia.first?.id, first.id)
    XCTAssertEqual(model.latestMedia.first?.title, "改名")

    changes = 0
    stub.setLatestResult(server: "emby", .success([]))
    await model.refreshData(includeContinueWatching: false)
    XCTAssertGreaterThan(changes, 0)
    XCTAssertTrue(model.latestMedia.isEmpty)
  }

  func testAutomaticPollingUsesFixedCatalogLifetimeButAlwaysFetchesLatest() async {
    let api = makeService()
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.1")
    XCTAssertTrue(api.supportsLocalMediaServer)
    let model = HomeViewModel(apiService: api)
    let start = Date()
    api.mediaServerCacheTimeForTesting = start
    let stub = HomeMediaServerSnapshotURLProtocol.stub
    func reads(_ path: String) -> Int { stub.requestPaths().filter { $0.hasSuffix(path) }.count }
    await model.loadData()
    for elapsed in [10, 100, 299] {
      api.mediaServerCacheTimeForTesting = start.addingTimeInterval(TimeInterval(elapsed))
      await model.refreshData(includeContinueWatching: false)
    }
    XCTAssertEqual(reads("/system/setting/MediaServers"), 1)
    XCTAssertEqual(reads("/mediaserver/clients"), 1)
    XCTAssertEqual(reads("/mediaserver/latest"), 8)
    XCTAssertEqual(reads("/mediaserver/playing"), 2)
    api.mediaServerCacheTimeForTesting = start.addingTimeInterval(301)
    await model.refreshData(includeContinueWatching: false)
    XCTAssertEqual(reads("/system/setting/MediaServers"), 2, "读缓存不能续期")
    XCTAssertEqual(reads("/mediaserver/clients"), 2)
    XCTAssertEqual(reads("/mediaserver/playing"), 2)
    await model.refreshData()
    XCTAssertEqual(reads("/system/setting/MediaServers"), 3, "主动刷新应跳过缓存")
    XCTAssertEqual(reads("/mediaserver/clients"), 3)
    XCTAssertEqual(reads("/mediaserver/playing"), 4)
  }

  func testPollingRetriesFailedConfigurationButNotForAnOfflineLibrary() async {
    let api = makeService()
    let model = HomeViewModel(apiService: api)
    let stub = HomeMediaServerSnapshotURLProtocol.stub
    func configReads() -> Int { stub.requestPaths().filter { $0.hasSuffix("/system/setting/MediaServers") }.count }
    await model.loadData()
    stub.setMediaServersResult(.httpStatus500)
    await model.refreshData()
    await model.refreshData(includeContinueWatching: false)
    XCTAssertNotNil(model.catalogFailureReason, "配置强刷失败，旧配置不能冒充恢复")
    XCTAssertEqual(configReads(), 3)
    stub.setMediaServersResult(.success)
    stub.setLatestResult(server: "emby", .httpStatus500)
    for _ in 0..<3 { await model.refreshData(includeContinueWatching: false) }
    XCTAssertNil(model.catalogFailureReason)
    XCTAssertTrue(model.latestLoadFailed)
    XCTAssertEqual(configReads(), 4, "最近添加失败只需重试列表")
    stub.setLatestResult(server: "emby", .success(["恢复"]))
    await model.refreshData(includeContinueWatching: false)
    XCTAssertFalse(model.latestLoadFailed)
    XCTAssertEqual(model.latestMedia.first?.title, "恢复")
  }

  func testLatestPollingSkipsRepeatedCatalogFailureAndPublishesRecovery() async {
    let api = makeService()
    let model = HomeViewModel(apiService: api)
    let stub = HomeMediaServerSnapshotURLProtocol.stub
    await model.loadData()
    var changes = 0
    let observation = model.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }

    stub.setMediaServersResult(.httpStatus500)
    api.mediaServerCacheTimeForTesting = Date().addingTimeInterval(301)
    await model.refreshData(includeContinueWatching: false)
    XCTAssertGreaterThan(changes, 0)
    XCTAssertNotNil(model.catalogFailureReason)
    XCTAssertNotNil(model.latestSelectedFailure)
    XCTAssertEqual(model.latestMedia.first?.title, "Emby Latest")

    changes = 0
    await model.refreshData(includeContinueWatching: false)
    XCTAssertEqual(changes, 0)

    stub.setMediaServersResult(.success)
    await model.refreshData(includeContinueWatching: false)
    XCTAssertGreaterThan(changes, 0)
    XCTAssertNil(model.catalogFailureReason)
    XCTAssertNil(model.latestSelectedFailure)
    changes = 0
    await model.refreshData(includeContinueWatching: false)
    XCTAssertEqual(changes, 0)
  }

  func testLatestPollingOnlyPersistsRealCompletionChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [HomeMediaServerSnapshotURLProtocol.self]
    let manager = SessionManager(
      store: SessionStore(defaults: defaults, keychain: TestKeychain()),
      sessionConfiguration: configuration, searchSuggestionURL: root)
    let service = manager.current
    service.replaceSessionForTesting(
      baseURL: "https://home-snapshot-tests.local", token: "snapshot-token",
      currentUser: Token(access_token: "snapshot-token", token_type: "bearer", super_user: FlexibleBool(true),
                         permissions: ["discovery": true], user_id: 15, user_name: "snapshot-admin", avatar: nil))
    let scope = service.accountData
    let key = try XCTUnwrap(scope.searchAccount?.key)
    let store = scope.store.searchSuggestions
    await store.prepare(accountKey: key)
    let stub = HomeMediaServerSnapshotURLProtocol.stub
    stub.setLatestResult(server: "emby", .success(["星球甲", "星球乙", "星球甲", "MOV2356"]))
    stub.setLatestResult(server: "plex", .success(["星球丙", "星球乙"]))
    scope.collectSearchNames(["星球乙"], tier: .personal)
    let model = HomeViewModel(apiService: service)
    await model.loadData()
    await store.persistNow()
    let file = try XCTUnwrap(store.fileURL(for: key))
    let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
    await model.refreshData(includeContinueWatching: false)
    await store.persistNow()
    XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, stamp)
    XCTAssertEqual(scope.suggestionSnapshot.matches("星球"), ["星球乙", "星球甲", "星球丙"])

    stub.setLatestResult(server: "emby", .success(["星球丁", "星球甲"]))
    await model.refreshData(includeContinueWatching: false)
    await store.persistNow()
    let reopened = SearchSuggestionStore(storageURL: root)
    await reopened.prepare(accountKey: key)
    XCTAssertEqual(reopened.snapshot(accountKey: key).matches("星球"), ["星球乙", "星球丁", "星球甲", "星球丙"])
  }

  func testLatestTitlesExcludeDeviceNamesFromCompletionOnly() async throws {
    let service = makeService()
    service.currentUserForTesting = Token(
      access_token: "snapshot-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: ["discovery": true], user_id: 11, user_name: "snapshot-admin", avatar: nil)
    let scope = service.accountData
    let key = try XCTUnwrap(scope.searchAccount?.key)
    await scope.store.searchSuggestions.prepare(accountKey: key)
    let titles = ["MOV2356", "IMG_20261220_123456", "视频.mp4", "2046", "生日快乐"]
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .success(titles))
    let model = HomeViewModel(apiService: service)
    await model.refreshData()
    XCTAssertEqual(model.latestMedia.map(\.title), titles)
    XCTAssertEqual(scope.suggestionSnapshot.matches("20"), ["2046"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("生日"), ["生日快乐"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("mov"), [])
    XCTAssertEqual(scope.suggestionSnapshot.matches("视频"), [])
  }

  func testServerFailureKeepsPreviousSnapshotWhileOthersUpdate() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()
    XCTAssertEqual(viewModel.latestMediaServers, ["emby", "plex"])
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .httpStatus500)
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "plex", .success(["Plex New"]))
    await viewModel.refreshData()

    // 失败服务器保留上一轮卡片
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])
    // 成功服务器正常更新为新结果
    viewModel.selectedLatestMediaServer = "plex"
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Plex New"])
  }

  func testServerNetworkErrorKeepsPreviousSnapshot() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .networkError)
    await viewModel.refreshData()

    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])
  }

  func testServerSuccessEmptyClearsOnlyThatServer() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .success([]))
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "plex", .success(["Plex New"]))
    await viewModel.refreshData()

    // 成功空响应才清空该服务器
    XCTAssertTrue(viewModel.latestMedia.isEmpty)
    viewModel.selectedLatestMediaServer = "plex"
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Plex New"])
  }

  func testServerCancellationKeepsPreviousSnapshot() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])

    let latestRequestsBefore = HomeMediaServerSnapshotURLProtocol.stub.requestPaths().filter {
      $0 == "/api/v1/mediaserver/latest"
    }.count
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .cancelled)
    await viewModel.refreshData()

    // 取消不发布，旧快照保持不变
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])
    XCTAssertGreaterThan(
      HomeMediaServerSnapshotURLProtocol.stub.requestPaths().filter {
        $0 == "/api/v1/mediaserver/latest"
      }.count,
      latestRequestsBefore
    )
  }

  func testFirstLoadFailureShowsNoCards() async throws {
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .httpStatus500)
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "plex", .networkError)

    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()

    // 服务器列表成功，但没有可用卡片
    XCTAssertEqual(viewModel.latestMediaServers, ["emby", "plex"])
    XCTAssertTrue(viewModel.latestMedia.isEmpty)
  }

  func testServerFailureSetsLoadFailedFlag() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()
    XCTAssertFalse(viewModel.latestLoadFailed)

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .httpStatus500)
    await viewModel.refreshData()

    XCTAssertTrue(viewModel.latestLoadFailed)
  }

  func testAllServersSuccessClearsLoadFailedFlag() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .httpStatus500)
    await viewModel.refreshData()
    XCTAssertTrue(viewModel.latestLoadFailed)

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .success(["Emby New"]))
    await viewModel.refreshData()

    XCTAssertFalse(viewModel.latestLoadFailed)
  }

  func testServerCancellationDoesNotSetLoadFailed() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()
    XCTAssertFalse(viewModel.latestLoadFailed)

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .cancelled)
    await viewModel.refreshData()

    XCTAssertFalse(viewModel.latestLoadFailed)
  }

  /// 一台服务器失败或恢复、另一台被取消时，`latestLoadFailed` 与 `latestFailures` 始终一致。
  func testPartialCancellationKeepsLatestLoadFailedAligned() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .httpStatus500)
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "plex", .cancelled)
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.latestFailures, ["emby": .read("服务器暂时不可用，请稍后再试")])
    XCTAssertTrue(viewModel.latestLoadFailed)

    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "emby", .success(["Emby New"]))
    HomeMediaServerSnapshotURLProtocol.stub.setLatestResult(server: "plex", .cancelled)
    await viewModel.refreshData()
    XCTAssertTrue(viewModel.latestFailures.isEmpty)
    XCTAssertFalse(viewModel.latestLoadFailed)
  }

  /// 读不到服务器配置时整行都没刷新：已显示的每台服务器都提示刷新失败，卡片保留。
  func testConfigFailureAfterSuccessMarksEveryShownServer() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    XCTAssertNil(viewModel.latestSelectedFailure)

    HomeMediaServerSnapshotURLProtocol.stub.setMediaServersResult(.httpStatus500)
    await viewModel.refreshData()

    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])
    let reason = HomeViewModel.RowFailure.read("服务器暂时不可用，请稍后再试")
    XCTAssertEqual(viewModel.latestFailures, ["emby": reason, "plex": reason])

    HomeMediaServerSnapshotURLProtocol.stub.setMediaServersResult(.success)
    await viewModel.refreshData()
    XCTAssertTrue(viewModel.latestFailures.isEmpty)
  }

  func testMediaServerConfigFailureSetsLoadFailedFlag() async throws {
    HomeMediaServerSnapshotURLProtocol.stub.setMediaServersResult(.httpStatus500)

    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()

    XCTAssertTrue(viewModel.latestLoadFailed)
  }

  func testSubscriptionsFailureSetsAndClearsLoadFailedFlag() async throws {
    let service = makeService()
    let viewModel = SubscriptionsViewModel(apiService: service)

    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertFalse(viewModel.subscriptionsLoadFailed)

    HomeMediaServerSnapshotURLProtocol.stub.setSubscribeResult(.httpStatus500)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertTrue(viewModel.subscriptionsLoadFailed)
    XCTAssertEqual(viewModel.subscriptionsLoadError, "服务器暂时不可用，请稍后再试")

    HomeMediaServerSnapshotURLProtocol.stub.setSubscribeResult(.success)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertFalse(viewModel.subscriptionsLoadFailed)
  }
}

private enum HomeLatestResult: Equatable {
  case success([String])
  case httpStatus500
  case networkError
  case cancelled
}

private enum HomeMediaServersResult {
  case success
  case httpStatus500
}

private enum HomeSubscribeResult {
  case success
  case httpStatus500
}

private final class HomeMediaServerSnapshotURLProtocolStub: @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var latestResults: [String: HomeLatestResult] = [:]
  private var mediaServersResult: HomeMediaServersResult = .success
  private var subscribeResult: HomeSubscribeResult = .success

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    paths = []
    latestResults = [
      "emby": .success(["Emby Latest"]),
      "plex": .success(["Plex Latest"]),
    ]
    mediaServersResult = .success
    subscribeResult = .success
  }

  func setMediaServersResult(_ result: HomeMediaServersResult) {
    lock.lock()
    defer { lock.unlock() }
    mediaServersResult = result
  }

  func setSubscribeResult(_ result: HomeSubscribeResult) {
    lock.lock()
    defer { lock.unlock() }
    subscribeResult = result
  }

  func setLatestResult(server: String, _ result: HomeLatestResult) {
    lock.lock()
    defer { lock.unlock() }
    latestResults[server] = result
  }

  func requestPaths() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return paths
  }

  func latestResult(for server: String) -> HomeLatestResult? {
    lock.lock()
    defer { lock.unlock() }
    return latestResults[server]
  }

  func mediaServersResultValue() -> HomeMediaServersResult {
    lock.lock()
    defer { lock.unlock() }
    return mediaServersResult
  }

  func subscribeResultValue() -> HomeSubscribeResult {
    lock.lock()
    defer { lock.unlock() }
    return subscribeResult
  }

  func record(path: String) {
    lock.lock()
    defer { lock.unlock() }
    paths.append(path)
  }
}

private final class HomeMediaServerSnapshotURLProtocol: URLProtocol {
  static let stub = HomeMediaServerSnapshotURLProtocolStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "home-snapshot-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let path = url.path
    Self.stub.record(path: path)

    switch path {
    case "/api/v1/system/setting/MediaServers":
      switch Self.stub.mediaServersResultValue() {
      case .success:
        respond(
          statusCode: 200,
          body:
            #"{"value":[{"name":"emby","type":"emby","enabled":true},{"name":"plex","type":"plex","enabled":true}]}"#
        )
      case .httpStatus500:
        respond(statusCode: 500, body: #"{"message":"server unavailable"}"#)
      }
    case "/api/v1/mediaserver/latest":
      let server = queryItem(named: "server", in: url) ?? ""
      switch Self.stub.latestResult(for: server) ?? .success([]) {
      case .success(let titles):
        let items = titles.enumerated().map { index, title in
          #"{"id":"\#(server)-\#(index)","title":"\#(title)","server_type":"\#(server)"}"#
        }
        respond(statusCode: 200, body: "[\(items.joined(separator: ","))]")
      case .httpStatus500:
        respond(statusCode: 500, body: #"{"message":"server unavailable"}"#)
      case .networkError:
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      case .cancelled:
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
      }
    case "/api/v1/subscribe", "/api/v1/subscribe/":
      switch Self.stub.subscribeResultValue() {
      case .success:
        respond(statusCode: 200, body: "[]")
      case .httpStatus500:
        respond(statusCode: 500, body: #"{"message":"server unavailable"}"#)
      }
    default:
      respond(statusCode: 200, body: "[]")
    }
  }

  override func stopLoading() {}

  private func queryItem(named name: String, in url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .first { $0.name == name }?
      .value
  }

  private func respond(statusCode: Int, body: String) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
