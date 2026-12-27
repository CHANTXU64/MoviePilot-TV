import XCTest

@testable import MoviePilot_TV

@MainActor
final class PermissionScopedLoadViewModelTests: XCTestCase {
  func testAddDownloadPendingLoadDoesNotPublishOptionsAfterSearchPermissionIsRestricted()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.suspend(
      path: "/api/v1/download/paths")
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureSearchUser(service)

    let viewModel = AddDownloadViewModel(torrent: Self.torrentFixture(), apiService: service)
    let loadTask = Task { await viewModel.loadData() }
    try await waitUntil("directories request started") {
      await PermissionScopedLoadURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/download/paths") == 1
    }

    configureNoSearchUser(service)
    await PermissionScopedLoadURLProtocol.stub.release(
      path: "/api/v1/download/paths")
    await loadTask.value

    XCTAssertTrue(viewModel.downloaders.isEmpty)
    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertNil(viewModel.selectedDownloader)
    XCTAssertNil(viewModel.selectedDirectory)
  }

  func testSiteFilterPendingLoadDoesNotPublishSitesAfterSearchPermissionIsRestricted()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.suspend(path: "/api/v1/site")
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureSearchUser(service)

    let viewModel = SiteFilterViewModel(apiService: service)
    viewModel.selectedSites = [1]
    let loadTask = Task { await viewModel.loadSites() }
    try await waitUntil("sites request started") {
      await PermissionScopedLoadURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/site") == 1
    }

    configureNoSearchUser(service)
    await PermissionScopedLoadURLProtocol.stub.release(path: "/api/v1/site")
    await loadTask.value

    XCTAssertTrue(viewModel.availableSites.isEmpty)
    XCTAssertNil(viewModel.selectedSites)
  }

  func testSiteFilterSessionRefreshCancellationKeepsSelectionWhenPermissionRemains()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let persistenceSnapshot = APIServicePersistenceSnapshot.capture()
    defer { persistenceSnapshot.restore() }
    let service = APIService.isolatedTestingInstance()

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.suspend(path: "/api/v1/site")
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureSearchUser(service)

    let viewModel = SiteFilterViewModel(apiService: service)
    viewModel.selectedSites = [1]
    let loadTask = Task { await viewModel.loadSites() }
    try await waitUntil("sites request started") {
      await PermissionScopedLoadURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/site") == 1
    }

    service.tokenForTesting = "search-user-refreshed"
    await PermissionScopedLoadURLProtocol.stub.release(path: "/api/v1/site")
    await loadTask.value

    XCTAssertEqual(viewModel.selectedSites, [1])
  }

  func testReorganizePendingLoadDoesNotPublishConfigAfterManagePermissionIsRestricted()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.suspend(
      path: "/api/v1/system/setting/public/Storages")
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureManageUser(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.4")

    let viewModel = ReorganizeViewModel(logIds: [], fileItem: nil, apiService: service)
    let loadTask = Task { await viewModel.loadConfig() }
    try await waitUntil("storages request started") {
      await PermissionScopedLoadURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/system/setting/public/Storages") == 1
    }

    configureSearchUser(service)
    await PermissionScopedLoadURLProtocol.stub.release(
      path: "/api/v1/system/setting/public/Storages")
    await loadTask.value

    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertTrue(viewModel.storages.isEmpty)
    XCTAssertEqual(viewModel.targetDirectoryOptions.map(\.value), [""])
    let directoryRequests = await PermissionScopedLoadURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/storage/directories")
    XCTAssertEqual(directoryRequests, 1, "整理目录走结构化接口，不回退公开配置")
  }

  /// v3.3.5 起 `/storage/directories` 要求「管理 + 文件管理」，而从整理记录提交只要求
  /// 「管理 + 历史记录」。目录 403 只清空目录选项，存储列表和「自动」目标仍可用，
  /// 不能把整个整理面板判为加载失败。
  func testReorganizeDirectoryPermissionFailureKeepsStoragesAndAutomaticTarget()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.fail(
      path: "/api/v1/storage/directories", statusCode: 403)
    service.baseURLForTesting = "http://permission-scoped-load.local"
    // 真实组合：管理开启、文件管理单独关闭，但历史记录可用；入口按历史权限打开。
    configureManageUser(service, features: ["manage.filemanager": false])
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")

    let viewModel = ReorganizeViewModel(logIds: [1], fileItem: nil, apiService: service)
    await viewModel.loadConfig()

    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertEqual(viewModel.storages.map(\.name), ["local"])
    XCTAssertNil(viewModel.loadErrorMessage)
    XCTAssertEqual(viewModel.targetDirectoryOptions.map(\.value), [""])
    XCTAssertFalse(viewModel.targetStorageOptions.isEmpty)

    let directoryRequests = await PermissionScopedLoadURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/storage/directories")
    XCTAssertEqual(directoryRequests, 1)
  }

  /// 只容忍权限拒绝；临时故障仍应整页报错并提供重试，不能悄悄变成“没有目录”。
  func testReorganizeDirectoryTemporaryFailureStillSurfacesRetryableError() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.fail(
      path: "/api/v1/storage/directories", statusCode: 503)
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureManageUser(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")

    let viewModel = ReorganizeViewModel(logIds: [], fileItem: nil, apiService: service)
    await viewModel.loadConfig()

    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertTrue(viewModel.storages.isEmpty)
    XCTAssertNotNil(viewModel.loadErrorMessage)
  }

  /// 取消任一并发请求都不能发布加载结果，也不能写成加载失败。
  func testReorganizeCancelledLoadDoesNotPublishOrShowError() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.suspend(
      path: "/api/v1/system/setting/public/Storages")
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureManageUser(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")

    let viewModel = ReorganizeViewModel(logIds: [], fileItem: nil, apiService: service)
    let loadTask = Task { await viewModel.loadConfig() }
    try await waitUntil("storages request started") {
      await PermissionScopedLoadURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/system/setting/public/Storages") == 1
    }

    loadTask.cancel()
    await PermissionScopedLoadURLProtocol.stub.release(
      path: "/api/v1/system/setting/public/Storages")
    await loadTask.value

    XCTAssertTrue(viewModel.storages.isEmpty)
    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertNil(viewModel.loadErrorMessage)
  }

  /// 失败回包到达前整理入口的权限条件已变化（从文件管理切到被关闭的历史记录）：
  /// 不能再把错误写进页面。只改表单、不切会话，确保真的走到失败分支的 guard。
  func testReorganizeFailureAfterTransferPermissionChangesDoesNotPublishError()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionScopedLoadURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(PermissionScopedLoadURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = PermissionScopedServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await PermissionScopedLoadURLProtocol.stub.reset()
    await PermissionScopedLoadURLProtocol.stub.fail(
      path: "/api/v1/storage/directories", statusCode: 503)
    await PermissionScopedLoadURLProtocol.stub.suspend(
      path: "/api/v1/storage/directories")
    service.baseURLForTesting = "http://permission-scoped-load.local"
    configureManageUser(service, features: ["manage.history": false])
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")

    let viewModel = ReorganizeViewModel(logIds: [], fileItem: nil, apiService: service)
    let loadTask = Task { await viewModel.loadConfig() }
    try await waitUntil("directory request started") {
      await PermissionScopedLoadURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/storage/directories") == 1
    }

    // 文件管理可用时入口已放行；切到历史记录后 canTransfer 变为 false，但不换会话。
    viewModel.form.logid = 1
    await PermissionScopedLoadURLProtocol.stub.release(
      path: "/api/v1/storage/directories")
    await loadTask.value

    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertTrue(viewModel.storages.isEmpty)
    XCTAssertNil(viewModel.loadErrorMessage)
  }

  private func configureSearchUser(_ service: APIService) {
    service.tokenForTesting = "search-user"
    service.currentUserForTesting = Token(
      access_token: "search-user",
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: false,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_name: "search-user",
      avatar: nil
    )
  }

  private func configureNoSearchUser(_ service: APIService) {
    service.tokenForTesting = "no-search-user"
    service.currentUserForTesting = Token(
      access_token: "no-search-user",
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: false,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_name: "no-search-user",
      avatar: nil
    )
  }

  private func configureManageUser(
    _ service: APIService, features: [String: Bool] = [:]
  ) {
    service.tokenForTesting = "manage-user"
    service.currentUserForTesting = Token(
      access_token: "manage-user",
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: false,
        UserPermissionKey.search.rawValue: false,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: true,
      ],
      features: features,
      user_name: "manage-user",
      avatar: nil
    )
  }

  private static func torrentFixture() -> TorrentInfo {
    TorrentInfo(
      site: 1,
      site_name: "站点",
      site_order: nil,
      title: "测试资源",
      description: nil,
      enclosure: "https://example.com/test.torrent",
      page_url: nil,
      size: 1024,
      seeders: nil,
      peers: nil,
      pubdate: nil,
      uploadvolumefactor: 1,
      downloadvolumefactor: 1,
      pri_order: nil,
      labels: nil,
      volume_factor: nil
    )
  }

  private func waitUntil(
    _ description: String,
    timeout: TimeInterval = 2,
    condition: @escaping () async -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if await condition() { return }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for \(description)")
  }
}

private struct PermissionScopedServiceSnapshot {
  let baseURL: String
  let serverURLDefaults: String?
  let token: String?
  let currentUser: Token?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?

  @MainActor
  static func capture(service: APIService) -> PermissionScopedServiceSnapshot {
    PermissionScopedServiceSnapshot(
      baseURL: service.baseURL,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      token: service.token,
      currentUser: service.currentUser,
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser")
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.baseURLForTesting = baseURL
    service.tokenForTesting = token
    service.currentUserForTesting = currentUser
    restoreDefaults(value: serverURLDefaults, forKey: "serverURL")
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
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

private actor PermissionScopedLoadURLProtocolStub {
  private var requestCounts: [String: Int] = [:]
  private var suspendedPaths: Set<String> = []
  private var failedPaths: [String: Int] = [:]
  private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  func reset() {
    requestCounts.removeAll()
    suspendedPaths.removeAll()
    failedPaths.removeAll()
    let pendingWaiters = waiters.values.flatMap { $0 }
    waiters.removeAll()
    pendingWaiters.forEach { $0.resume() }
  }

  func suspend(path: String) {
    suspendedPaths.insert(path)
  }

  func fail(path: String, statusCode: Int) {
    failedPaths[path] = statusCode
  }

  func release(path: String) {
    suspendedPaths.remove(path)
    let pendingWaiters = waiters.removeValue(forKey: path) ?? []
    pendingWaiters.forEach { $0.resume() }
  }

  func requestCount(method: String, path: String) -> Int {
    requestCounts["\(method) \(path)", default: 0]
  }

  func response(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
    let method = request.httpMethod ?? "GET"
    let path = request.url?.path ?? ""
    requestCounts["\(method) \(path)", default: 0] += 1
    if suspendedPaths.contains(path) {
      await withCheckedContinuation { continuation in
        waiters[path, default: []].append(continuation)
      }
    }

    let data: Data
    switch (method, path) {
    case ("GET", "/api/v1/site"):
      data = #"[{"id":1,"name":"站点A","domain":null,"url":null,"downloader":null,"is_active":true}]"#
        .data(using: .utf8)!
    case ("GET", "/api/v1/download/clients"):
      data = #"[{"name":"qbittorrent","type":"qbittorrent","enabled":true}]"#
        .data(using: .utf8)!
    case ("GET", "/api/v1/download/paths"):
      data = #"{"success":true,"data":[{"name":"电影","storage":"local","download_path":"/downloads","save_path":"/downloads"}]}"#
        .data(using: .utf8)!
    case ("GET", "/api/v1/system/setting/public/Storages"):
      data = #"{"value":[{"name":"local","type":"local"}]}"#.data(using: .utf8)!
    case ("GET", "/api/v1/storage/directories"):
      data = #"{"success":true,"data":[{"name":"电影库","library_path":"/media/movie","library_storage":"local","transfer_type":"move"}]}"#
        .data(using: .utf8)!
    default:
      throw URLError(.badServerResponse)
    }

    let statusCode = failedPaths[path] ?? 200
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: statusCode,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    return (response, data)
  }
}

private final class PermissionScopedLoadURLProtocol: URLProtocol {
  static let stub = PermissionScopedLoadURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "permission-scoped-load.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = PermissionScopedURLProtocolTaskContext(
      request: request,
      clientBox: PermissionScopedURLProtocolClientBox(protocolInstance: self, client: client)
    )
    loadingTask = Self.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: PermissionScopedURLProtocolTaskContext)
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

private final class PermissionScopedURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: PermissionScopedURLProtocolClientBox

  init(request: URLRequest, clientBox: PermissionScopedURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class PermissionScopedURLProtocolClientBox: @unchecked Sendable {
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
