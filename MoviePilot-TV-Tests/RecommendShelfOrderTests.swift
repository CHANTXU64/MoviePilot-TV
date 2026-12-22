import XCTest

@testable import MoviePilot_TV

@MainActor
final class RecommendShelfOrderTests: XCTestCase {
  private nonisolated static let profile = "http://recommend-order.local|user:502"
  private nonisolated static let visibilityKey = AccountPreferenceID.recommendVisibility.storageKey(profileKey: profile)
  private nonisolated static let orderKey = AccountPreferenceID.recommendOrder.storageKey(profileKey: profile)

  override func setUp() {
    super.setUp()
    UserDefaults.standard.removeObject(forKey: Self.visibilityKey)
    UserDefaults.standard.removeObject(forKey: Self.orderKey)
    RecommendOrderURLProtocol.reset()
    XCTAssertTrue(APIService.installURLProtocolForTesting(RecommendOrderURLProtocol.self))
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(RecommendOrderURLProtocol.self)
    UserDefaults.standard.removeObject(forKey: Self.visibilityKey)
    UserDefaults.standard.removeObject(forKey: Self.orderKey)
    super.tearDown()
  }

  func testSavedOrderDrivesFilteredShelvesAndSurvivesReopen() async throws {
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    await viewModel.refreshSources(selectShelf: false)
    let reordered = ["recommend/douban_movie_hot", "recommend/tmdb_trending"]
    viewModel.saveShelfOrder(reordered)
    XCTAssertEqual(viewModel.filteredShelves.prefix(2).map(\.id), reordered)
    XCTAssertEqual(storedOrder.prefix(2).map { $0 }, reordered)

    let reopened = RecommendViewModel(selectShelf: false, apiService: makeService())
    await reopened.refreshSources(selectShelf: false)
    XCTAssertEqual(reopened.filteredShelves.prefix(2).map(\.id), reordered)
  }

  /// 「恢复默认顺序」只在顺序被改过时可按：移动后不是默认，移回原位或恢复后又是默认。
  func testDefaultShelfOrderStateFollowsMoves() async throws {
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    await viewModel.refreshSources(selectShelf: false)
    XCTAssertTrue(viewModel.isDefaultShelfOrder)
    let natural = viewModel.orderedShelves.map(\.id)

    viewModel.saveShelfOrder(ContentOrdering.moving(natural, from: 0, to: 2))
    XCTAssertFalse(viewModel.isDefaultShelfOrder)

    viewModel.saveShelfOrder(natural)
    XCTAssertTrue(viewModel.isDefaultShelfOrder, "移回原位后与默认一致")

    viewModel.saveShelfOrder(ContentOrdering.moving(natural, from: 3, to: 0))
    viewModel.resetShelfOrder()
    XCTAssertTrue(viewModel.isDefaultShelfOrder)
    XCTAssertEqual(viewModel.orderedShelves.map(\.id), natural)
  }

  func testPluginUninstallDuringReorderKeepsGhostSlotAndNewSourcesAppend() async throws {
    RecommendOrderURLProtocol.setSources("""
      [
        {"name":"插件A","api_path":"plugin/a","type":"Movies"},
        {"name":"插件B","api_path":"plugin/b","type":"Movies"}
      ]
      """)
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    await viewModel.refreshSources(selectShelf: false)
    // 用户把两个插件提到最前。
    viewModel.saveShelfOrder(["plugin/a", "plugin/b"] + RecommendViewModel.allShelves.map(\.id))
    XCTAssertEqual(viewModel.orderedShelves.prefix(2).map(\.id), ["plugin/a", "plugin/b"])

    // A 卸载期间把 B 移到内置货架之后；A 的槽位必须保留。
    RecommendOrderURLProtocol.setSources("""
      [{"name":"插件B","api_path":"plugin/b","type":"Movies"}]
      """)
    await viewModel.refreshSources(selectShelf: false)
    var visible = viewModel.orderedShelves.map(\.id)
    visible.removeAll { $0 == "plugin/b" }
    visible.insert("plugin/b", at: 2)
    viewModel.saveShelfOrder(visible)
    XCTAssertEqual(storedOrder.first, "plugin/a")
    XCTAssertEqual(storedOrder[3], "plugin/b")

    // A 重装后回到原槽位；新插件 C 追加末尾且默认开启。
    RecommendOrderURLProtocol.setSources("""
      [
        {"name":"插件A","api_path":"plugin/a","type":"Movies"},
        {"name":"插件B","api_path":"plugin/b","type":"Movies"},
        {"name":"插件C","api_path":"plugin/c","type":"Movies"}
      ]
      """)
    await viewModel.refreshSources(selectShelf: false)
    XCTAssertEqual(viewModel.orderedShelves.first?.id, "plugin/a")
    XCTAssertEqual(viewModel.orderedShelves[3].id, "plugin/b")
    XCTAssertEqual(viewModel.orderedShelves.last?.id, "plugin/c")
    XCTAssertEqual(viewModel.enableConfig["plugin/c"], true)
  }

  /// 插件货架移到首位后下线：剩余货架恰好是默认顺序，仍要能恢复默认，清掉它的位置。
  func testDefaultShelfOrderCountsUninstalledPluginPosition() async throws {
    RecommendOrderURLProtocol.setSources("""
      [{"name":"插件A","api_path":"plugin/a","type":"Movies"}]
      """)
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    await viewModel.refreshSources(selectShelf: false)
    let natural = viewModel.orderedShelves.map(\.id)
    viewModel.saveShelfOrder(ContentOrdering.moving(natural, from: natural.count - 1, to: 0))

    RecommendOrderURLProtocol.setSources("[]")
    await viewModel.refreshSources(selectShelf: false)
    XCTAssertEqual(viewModel.orderedShelves.map(\.id), viewModel.shelves.map(\.id))
    XCTAssertFalse(viewModel.isDefaultShelfOrder)

    viewModel.resetShelfOrder()
    XCTAssertTrue(viewModel.isDefaultShelfOrder)
  }

  func testResetOrderRestoresDefaultAndKeepsVisibility() async throws {
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    await viewModel.refreshSources(selectShelf: false)
    viewModel.setShelfEnabled(false, for: "recommend/tmdb_trending")
    XCTAssertEqual(viewModel.enableConfig["recommend/douban_showing"], true)
    viewModel.saveShelfOrder(["recommend/douban_movie_hot", "recommend/tmdb_trending"])
    viewModel.resetShelfOrder()
    XCTAssertTrue(storedOrder.isEmpty)
    XCTAssertEqual(viewModel.orderedShelves.map(\.id), RecommendViewModel.allShelves.map(\.id))
    XCTAssertEqual(viewModel.enableConfig["recommend/tmdb_trending"], false)
  }

  func testReenablingShelfAfterHideAllRecreatesPaginator() async throws {
    let trending = "recommend/tmdb_trending"
    let service = makeService()
    let viewModel = RecommendViewModel(selectShelf: true, apiService: service)
    await viewModel.refreshSources()
    try await waitForItems(in: viewModel)
    XCTAssertEqual(viewModel.selectedShelf?.id, trending)

    // 全部隐藏：选中清空、分页器取消。
    service.accountData.save(
      Dictionary(uniqueKeysWithValues: RecommendViewModel.allShelves.map { ($0.id, false) }), for: .recommendVisibility)
    viewModel.reloadLocalConfig()
    XCTAssertNil(viewModel.selectedShelf)
    XCTAssertNil(viewModel.paginator)

    // 重新启用同一货架：X→nil→X 被去重管道吞掉，必须显式重建分页器。
    viewModel.setShelfEnabled(true, for: trending)
    viewModel.reloadLocalConfig()
    XCTAssertEqual(viewModel.selectedShelf?.id, trending)
    try await waitForItems(in: viewModel)
    XCTAssertEqual(viewModel.paginator?.items.first?.title, "顺序测试电影")
  }

  func testReenablingDifferentShelfAfterHideAllCreatesSinglePaginator() async throws {
    let service = makeService()
    let viewModel = RecommendViewModel(selectShelf: true, apiService: service)
    await viewModel.refreshSources()
    try await waitForItems(in: viewModel)

    service.accountData.save(
      Dictionary(uniqueKeysWithValues: RecommendViewModel.allShelves.map { ($0.id, false) }), for: .recommendVisibility)
    viewModel.reloadLocalConfig()
    XCTAssertNil(viewModel.paginator)

    // 重开一个不同的货架（A→nil→B）：管道单一负责，不得与补偿路径重复创建。
    viewModel.setShelfEnabled(true, for: "recommend/douban_showing")
    viewModel.reloadLocalConfig()
    XCTAssertEqual(viewModel.selectedShelf?.id, "recommend/douban_showing")
    try await waitForItems(in: viewModel)
    try await Task.sleep(for: .milliseconds(300))
    let requests = RecommendOrderURLProtocol.requests.filter {
      $0.url?.path.contains("recommend/douban_showing") == true
    }
    XCTAssertEqual(requests.count, 1, "A→nil→B 不得重复创建分页器")
  }

  func testStaleDebouncedShelfDoesNotCreatePaginatorAfterHideAll() async throws {
    let service = makeService()
    let viewModel = RecommendViewModel(selectShelf: true, apiService: service)
    await viewModel.refreshSources()
    try await waitForItems(in: viewModel)

    // 切换货架触发 100ms debounce，在触发前全部隐藏。
    let next = try XCTUnwrap(viewModel.filteredShelves.dropFirst().first)
    viewModel.selectedShelf = next
    service.accountData.save(
      Dictionary(uniqueKeysWithValues: RecommendViewModel.allShelves.map { ($0.id, false) }), for: .recommendVisibility)
    viewModel.reloadLocalConfig()
    XCTAssertNil(viewModel.paginator)

    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNil(viewModel.paginator, "debounce 陈旧触发不得为已隐藏货架重建分页器")
    XCTAssertFalse(
      RecommendOrderURLProtocol.requests.contains { $0.url?.path.contains(next.id) == true },
      "已隐藏货架不得发起媒体请求")
  }

  /// 设置页据 `sourceCatalogState` 提示目录失败；失败时保留已有货架，重试成功后更新。
  func testSourceCatalogStateReportsFailureAndRecovery() async throws {
    RecommendOrderURLProtocol.setSources("""
      [{"name":"插件A","api_path":"plugin/a","type":"Movies"}]
      """)
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    await viewModel.refreshSources(selectShelf: false)
    XCTAssertEqual(viewModel.sourceCatalogState, .loaded)
    XCTAssertTrue(viewModel.shelves.contains { $0.id == "plugin/a" })

    RecommendOrderURLProtocol.setSources("[]", statusCode: 503)
    await viewModel.refreshSources(selectShelf: false)
    XCTAssertEqual(viewModel.sourceCatalogState, .failed("服务器暂时不可用，请稍后再试"))
    XCTAssertTrue(viewModel.shelves.contains { $0.id == "plugin/a" }, "失败时保留已有货架")

    RecommendOrderURLProtocol.setSources("""
      [{"name":"插件B","api_path":"plugin/b","type":"Movies"}]
      """)
    await viewModel.refreshSources(selectShelf: false)
    XCTAssertEqual(viewModel.sourceCatalogState, .loaded)
    XCTAssertTrue(viewModel.shelves.contains { $0.id == "plugin/b" })
  }

  /// 推荐设置页每次进入换会话编号，退场动画期间重开也能让 `.task(id:)` 重新拉目录。
  func testEditingSessionRestartChangesID() {
    let viewModel = RecommendViewModel(selectShelf: false, apiService: makeService())
    let first = viewModel.editingSessionID
    viewModel.restartEditingSession()
    XCTAssertNotEqual(viewModel.editingSessionID, first)
  }

  private var storedOrder: [String] {
    guard let data = UserDefaults.standard.data(forKey: Self.orderKey) else { return [] }
    return (try? JSONDecoder().decode([String].self, from: data)) ?? []
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "recommend-order-test", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 502, user_name: "recommend-order-test", avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://recommend-order.local", token: user.access_token, currentUser: user
    )
    return service
  }

  private func waitForItems(in viewModel: RecommendViewModel) async throws {
    let deadline = Date().addingTimeInterval(5)
    while viewModel.paginator?.items.isEmpty != false, Date() < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertFalse(viewModel.paginator?.items.isEmpty ?? true)
  }
}

private final class RecommendOrderURLProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var sources = "[]"
  nonisolated(unsafe) private static var statusCode = 200
  nonisolated(unsafe) private static var capturedRequests: [URLRequest] = []

  static var requests: [URLRequest] { lock.withLock { capturedRequests } }

  static func reset() {
    lock.withLock {
      sources = "[]"
      statusCode = 200
      capturedRequests = []
    }
  }

  static func setSources(_ json: String, statusCode: Int = 200) {
    lock.withLock {
      sources = json
      self.statusCode = statusCode
    }
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "recommend-order.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let (body, status) = Self.lock.withLock { () -> (String, Int) in
      Self.capturedRequests.append(request)
      if url.path == "/api/v1/recommend/source" {
        return (Self.sources, Self.statusCode)
      }
      return (#"[{"tmdb_id":601,"title":"顺序测试电影","type":"电影"}]"#, 200)
    }
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}