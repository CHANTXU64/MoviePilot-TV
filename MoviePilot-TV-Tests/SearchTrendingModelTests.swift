import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
private final class TrendingFetchRecorder {
  var paths: [String] = []
}

private actor TrendingGate {
  private var isOpen = false

  func wait() async {
    while !isOpen {
      if Task.isCancelled { return }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  func open() {
    isOpen = true
  }
}

@MainActor
final class SearchTrendingModelTests: XCTestCase {
  private func makeService(
    discovery: Bool = true, subscribe: Bool = false, features: [String: Bool] = [:]
  ) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-trending.local"
    service.tokenForTesting = "trending-token"
    service.currentUserForTesting = Token(
      access_token: "trending-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": discovery, "search": false, "subscribe": subscribe],
      features: features,
      user_id: 11,
      user_name: "trending-user",
      avatar: nil
    )
    return service
  }

  private func makeRequest(
    _ service: APIService,
    path: String = TopShelfSelectionPolicy.defaultShelfID,
    title: String = "流行趋势",
    isSubscriptionShare: Bool = false
  ) -> SearchTrendingModel.Request {
    SearchTrendingModel.Request(
      shelfID: "recommend/tmdb_trending",
      title: title,
      requestPath: path,
      isSubscriptionShare: isSubscriptionShare,
      profileKey: service.profileKey ?? ""
    )
  }

  func testTrendingFetchesTheSelectedShelfOnlyOnce() async throws {
    let service = makeService()
    let recorder = TrendingFetchRecorder()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        recorder.paths.append(path)
        return [MediaInfo(tmdb_id: 1, title: "热门", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    let request = makeRequest(service)
    await model.load(request)
    await model.load(request)

    XCTAssertEqual(recorder.paths, [TopShelfSelectionPolicy.defaultShelfID], "同一档只取一次")
    XCTAssertEqual(model.items.map(\.title), ["热门"])
    XCTAssertNil(model.errorMessage)
  }

  func testPopularTrendingRevocationClearsResultsAndBlocksLegacyRequest() async throws {
    let api = makeService(subscribe: true, features: ["subscribe.share": false])
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    let recorder = TrendingFetchRecorder()
    let model = SearchTrendingModel(apiService: api, fetchRecommend: { path in
      recorder.paths.append(path)
      return [MediaInfo(tmdb_id: 7, title: "热门订阅", type: "电影")]
    })
    let config = ExploreConfiguration(source: .popular)
    var request = makeRequest(api, path: config.apiPath)
    request.selection = TopShelfSelection(exploration: config)
    await model.load(request)
    XCTAssertEqual(model.items.first?.tmdb_id, 7)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    XCTAssertTrue(model.items.isEmpty)
    await model.load(request)
    await model.load(makeRequest(api, path: "/" + config.apiPath))
    XCTAssertEqual(recorder.paths, [config.apiPath])
    XCTAssertTrue(model.items.isEmpty)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    await model.load(request)
    XCTAssertEqual(model.items.first?.tmdb_id, 7)
    XCTAssertEqual(recorder.paths.count, 2)
  }

  func testTrendingUsesSubscriptionSharesForShareShelves() async throws {
    let service = makeService(subscribe: true)
    let recorder = TrendingFetchRecorder()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { _ in
        XCTFail("订阅分享那一档不该走推荐接口")
        return []
      },
      fetchSubscriptionShares: { path in
        recorder.paths.append(path)
        return try JSONDecoder().decode([SubscribeShare].self, from:
          Data(#"[{"tmdbid":2,"share_title":"分享","type":"电影"}]"#.utf8))
      }
    )

    await model.load(
      makeRequest(service, path: "subscribe/shares", isSubscriptionShare: true))

    XCTAssertEqual(recorder.paths, ["subscribe/shares"])
    XCTAssertEqual(model.items.map(\.title), ["分享"])
    await service.accountData.store.searchSuggestions.prepare(accountKey: service.accountData.searchAccount?.key)
    XCTAssertTrue(service.accountData.suggestionSnapshot.matches("分").isEmpty)
  }

  func testTrendingReportsFailureAndRetryLoadsAgain() async throws {
    let service = makeService()
    let recorder = TrendingFetchRecorder()
    var shouldFail = true
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        recorder.paths.append(path)
        if shouldFail { throw URLError(.notConnectedToInternet) }
        return [MediaInfo(tmdb_id: 3, title: "重试成功", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    let request = makeRequest(service)
    await model.load(request)

    XCTAssertEqual(model.errorMessage, "网络连接不可用，请检查网络", "失败要能看见，不能静默隐藏")
    XCTAssertTrue(model.items.isEmpty)

    shouldFail = false
    XCTAssertNil(model.requestToLoad(request))
    model.requestRetry(request)
    await model.load(try XCTUnwrap(model.requestToLoad(request)))

    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.items.map(\.title), ["重试成功"])
    XCTAssertEqual(recorder.paths.count, 2)
  }

  /// 认证恢复或候选登录会取消在途请求并抛 `CancellationError`，此时外层 `Task.isCancelled`
  /// 仍是 false：当失败处理会平白弹一条错误，还会把这一档锁成已加载失败的终态。
  func testTrendingTreatsCancellationAsNotAFailure() async throws {
    let service = makeService()
    var shouldCancel = true
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { _ in
        if shouldCancel { throw CancellationError() }
        return [MediaInfo(tmdb_id: 9, title: "取消后照常取", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    let request = makeRequest(service)
    await model.load(request)

    XCTAssertNil(model.errorMessage, "请求被会话取消不是失败，不能显示错误")
    XCTAssertFalse(model.isLoading)
    XCTAssertTrue(model.items.isEmpty)

    XCTAssertEqual(model.interruptedRequest, request)
    XCTAssertNil(model.requestToLoad(request), "中断后不能循环自动请求")
    model.requestRetry(request)
    shouldCancel = false
    await model.load(try XCTUnwrap(model.requestToLoad(request)))
    XCTAssertNil(model.interruptedRequest)
    XCTAssertEqual(
      model.items.map(\.title), ["取消后照常取"],
      "取消不能把这一档记成已加载，否则再也取不回来")
  }

  func testCancelledRetryAfterFailureDoesNotBlockReentry() async throws {
    let service = makeService()
    var attempts = 0
    let model = SearchTrendingModel(apiService: service, fetchRecommend: { _ in
      attempts += 1
      if attempts == 1 { throw URLError(.timedOut) }
      if attempts == 2 { throw CancellationError() }
      return [MediaInfo(tmdb_id: 8, title: "恢复", type: "电影")]
    })
    let request = makeRequest(service)
    await model.load(request)
    XCTAssertNotNil(model.errorMessage)
    XCTAssertNil(model.requestToLoad(request))
    model.requestRetry(request)
    await model.load(try XCTUnwrap(model.requestToLoad(request)))
    XCTAssertNil(model.errorMessage)
    XCTAssertFalse(model.isLoading)
    await model.load(request)
    XCTAssertEqual(attempts, 3)
    XCTAssertEqual(model.items.map(\.title), ["恢复"])
  }

  func testLeavingDuringRetryCannotRestoreClearedSuggestions() async throws {
    let service = makeService()
    let scope = service.accountData
    await scope.store.searchSuggestions.prepare(accountKey: scope.searchAccount?.key)
    scope.collectSearchNames(["旧片"])
    XCTAssertEqual(scope.suggestionSnapshot.matches("片"), ["旧片"])
    let gate = TrendingGate()
    var attempts = 0
    let model = SearchTrendingModel(apiService: service, fetchRecommend: { _ in
      attempts += 1
      if attempts == 1 { throw URLError(.timedOut) }
      if attempts == 2 { await gate.wait() }
      return [MediaInfo(tmdb_id: 42, title: "新片", type: "电影")]
    })
    let request = makeRequest(service)
    await model.load(request)
    model.requestRetry(request)
    let pending = try XCTUnwrap(model.requestToLoad(request))
    let retry = Task { await model.load(pending) }
    let deadline = Date().addingTimeInterval(2)
    while attempts < 2 && Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
    XCTAssertEqual(attempts, 2)
    retry.cancel()
    let cleared = await scope.clearSearchRecords()
    XCTAssertTrue(cleared)
    await gate.open()
    await retry.value
    XCTAssertNil(model.interruptedRequest, "离页取消不显示 API 中断提示")
    XCTAssertTrue(model.items.isEmpty)
    XCTAssertEqual(scope.suggestionSnapshot.matches("片"), [])
    await model.load(try XCTUnwrap(model.requestToLoad(request)))
    XCTAssertEqual(attempts, 3)
    XCTAssertEqual(scope.suggestionSnapshot.matches("片"), ["新片"])
  }

  func testSharesOfSameFilmProduceOneTrendingCard() async throws {
    let service = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: TrendingShareService.self).current
    }
    service.replaceSessionForTesting(
      baseURL: "https://search-trending.local", token: "token",
      currentUser: Token(
        access_token: "token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "subscribe": true], user_id: 11, user_name: "user", avatar: nil))
    let model = SearchTrendingModel(apiService: service)
    var request = makeRequest(service, path: "subscribe/shares", isSubscriptionShare: true)
    request.selection = TopShelfSelection(exploration: ExploreConfiguration(source: .subscriptionShare))
    await model.load(request)
    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.items.map(\.tmdb_id), [7, 9])
    XCTAssertEqual(Set(model.items.map(\.id)).count, model.items.count)
  }

  /// 刷新失败要保留已经显示的这一排，只在上面加一条错误提示。
  func testTrendingReloadFailureKeepsShownItems() async throws {
    let service = makeService()
    var shouldFail = false
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { _ in
        if shouldFail { throw URLError(.notConnectedToInternet) }
        return [MediaInfo(tmdb_id: 5, title: "保留", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    let request = makeRequest(service)
    await model.load(request)
    XCTAssertEqual(model.items.map(\.title), ["保留"])

    shouldFail = true
    await model.reload(request)

    XCTAssertEqual(model.items.map(\.title), ["保留"], "刷新失败不能把已经在显示的内容清掉")
    XCTAssertEqual(model.errorMessage, "网络连接不可用，请检查网络", "失败仍要有可见提示")
  }

  /// 换了一档以后失败：不能把上一档的卡片留在屏幕上冒充新档。
  func testTrendingSwitchingShelfFailureDropsPreviousItems() async throws {
    let service = makeService()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        if path == "recommend/broken" { throw URLError(.timedOut) }
        return [MediaInfo(tmdb_id: 6, title: "上一档", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    await model.load(makeRequest(service, path: "recommend/good"))
    XCTAssertEqual(model.items.map(\.title), ["上一档"])

    await model.reload(makeRequest(service, path: "recommend/broken", title: "坏档"))
    XCTAssertTrue(model.items.isEmpty, "换档失败不能把上一档的卡片留着")
    XCTAssertEqual(model.errorMessage, "服务器暂时没有响应，请稍后再试")
  }

  /// 换货架时旧内容先撤下，并显示加载中：不能把上一档的海报当成新档。
  func testTrendingSwitchingShelfClearsItemsWhileLoading() async throws {
    let service = makeService()
    let gate = TrendingGate()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        if path == "recommend/slow" { await gate.wait() }
        return [MediaInfo(tmdb_id: 8, title: "上一档", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    await model.load(makeRequest(service, path: "recommend/good"))
    XCTAssertEqual(model.items.map(\.title), ["上一档"])

    let reloadTask = Task { await model.reload(makeRequest(service, path: "recommend/slow")) }
    try await Task.sleep(nanoseconds: 100_000_000)

    XCTAssertTrue(model.items.isEmpty, "换档后不能留着上一档的卡片冒充新档")
    XCTAssertTrue(model.isLoading, "换档期间要能看到加载中")

    await gate.open()
    await reloadTask.value
  }

  /// A → B → A：B 还在路上时切回 A，不能因为“已经加载过 A”而永远空着。
  func testTrendingSwitchingBackToFirstShelfReloads() async throws {
    let service = makeService()
    let gate = TrendingGate()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        if path == "recommend/slow" { await gate.wait() }
        return [MediaInfo(tmdb_id: 9, title: path, type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    let requestA = makeRequest(service, path: "recommend/good-a")
    await model.load(requestA)
    XCTAssertEqual(model.items.map(\.title), ["recommend/good-a"])

    let requestB = makeRequest(service, path: "recommend/slow")
    let bTask = Task { await model.reload(requestB) }
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertTrue(model.items.isEmpty, "切到 B 时先把上一档清掉")

    // B 还没回来就切回 A：必须重新拉，不能因为“已经加载过 A”而空着。
    await model.load(requestA)
    XCTAssertEqual(
      model.items.map(\.title), ["recommend/good-a"],
      "切回上一档要能重新拿到内容")

    await gate.open()
    await bTask.value
  }

  func testTrendingDropsResultsAfterSessionChange() async throws {
    let service = makeService()
    let gate = TrendingGate()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { _ in
        await gate.wait()
        return [MediaInfo(tmdb_id: 4, title: "旧结果", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    let request = makeRequest(service)
    let loadTask = Task { await model.load(request) }
    defer { loadTask.cancel() }

    try await Task.sleep(nanoseconds: 50_000_000)
    service.currentUserForTesting = Token(
      access_token: "another-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: 12,
      user_name: "another",
      avatar: nil
    )
    await gate.open()
    await loadTask.value

    XCTAssertTrue(model.items.isEmpty, "切会话后旧请求的结果不能写进新会话的页面")
    XCTAssertNil(model.errorMessage, "会话变化不是用户可见的加载失败")
  }

  func testTrendingDoesNotFetchWithoutDiscoveryPermission() async throws {
    let service = makeService(discovery: false)
    let recorder = TrendingFetchRecorder()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        recorder.paths.append(path)
        return []
      },
      fetchSubscriptionShares: { _ in [] }
    )

    await model.load(makeRequest(service))

    XCTAssertEqual(recorder.paths, [], "没有推荐权限时不发请求")
    XCTAssertTrue(model.items.isEmpty)
    XCTAssertNil(model.errorMessage, "没有权限不是加载失败")
  }

  /// 切到无权限的货架再切回来：必须能重新取，不能被 `load` 的去重挡住留下永久空白。
  func testSwitchThroughDeniedShelfKeepsAllowedShelfReloadable() async throws {
    // 订阅分享权限关闭：普通推荐档仍有权限，分享档无权限。
    let service = makeService(subscribe: false)
    let recorder = TrendingFetchRecorder()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        recorder.paths.append(path)
        return [MediaInfo(tmdb_id: 1, title: "热门", type: "电影")]
      },
      fetchSubscriptionShares: { path in
        recorder.paths.append(path)
        return try JSONDecoder().decode([SubscribeShare].self, from:
          Data(#"[{"tmdbid":2,"share_title":"分享","type":"电影"}]"#.utf8))
      }
    )

    var allowed = makeRequest(service)
    allowed.selection = TopShelfSelection(
      shelfID: TopShelfSelectionPolicy.defaultShelfID, title: "热门")
    var denied = makeRequest(service, path: "subscribe/shares", isSubscriptionShare: true)
    denied.selection = TopShelfSelection(
      exploration: ExploreConfiguration(source: .subscriptionShare))

    await model.load(allowed)
    XCTAssertEqual(model.items.map(\.title), ["热门"])

    await model.load(denied)
    XCTAssertTrue(model.items.isEmpty, "无权限的档不能留下上一档的卡片")
    XCTAssertNil(model.errorMessage, "没有权限不是加载失败")

    await model.load(allowed)
    XCTAssertEqual(model.items.map(\.title), ["热门"], "切回有权限的档要重新取")
    XCTAssertEqual(
      recorder.paths, [TopShelfSelectionPolicy.defaultShelfID, TopShelfSelectionPolicy.defaultShelfID],
      "只有有权限的那一档真的发过请求")
  }

  /// 功能级权限拆分：关掉推荐、保留探索时，普通推荐档被拦，探索档照常放行。
  func testRecommendShelfRequiresRecommendPermissionWhileExploreShelfIsAllowed() async throws {
    let service = makeService(features: ["discovery.recommend": false])
    let recorder = TrendingFetchRecorder()
    let model = SearchTrendingModel(
      apiService: service,
      fetchRecommend: { path in
        recorder.paths.append(path)
        return [MediaInfo(tmdb_id: 1, title: "探索结果", type: "电影")]
      },
      fetchSubscriptionShares: { _ in [] }
    )

    var recommend = makeRequest(service)
    recommend.selection = TopShelfSelection(
      shelfID: TopShelfSelectionPolicy.defaultShelfID, title: "热门")
    let exploration = ExploreConfiguration(source: .themoviedb)
    var explore = makeRequest(service, path: exploration.apiPath, title: "探索")
    explore.selection = TopShelfSelection(exploration: exploration)

    await model.load(recommend)
    XCTAssertTrue(model.items.isEmpty, "关掉推荐权限后普通推荐档不该出内容")
    XCTAssertTrue(recorder.paths.isEmpty, "没有推荐权限就不该发请求")
    XCTAssertNil(model.errorMessage, "没有权限不是加载失败")

    await model.load(explore)
    XCTAssertEqual(model.items.map(\.title), ["探索结果"], "探索档只看探索权限")
    XCTAssertEqual(recorder.paths, [exploration.apiPath])
  }
}

@MainActor
private final class TrendingShareService: APIService {
  override func fetchSubscriptionShares(path: String, page: Int) async throws -> [SubscribeShare] {
    let body = #"""
      [
        {"id":1,"name":"同一部电影","share_user":"甲","type":"电影","tmdbid":7},
        {"id":2,"name":"同一部电影","share_user":"乙","type":"电影","tmdbid":7},
        {"id":3,"name":"另一部电影","share_user":"甲","type":"电影","tmdbid":9}
      ]
      """#
    return try JSONDecoder().decode([SubscribeShare].self, from: Data(body.utf8))
  }
}
