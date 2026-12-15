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
  private func makeService(discovery: Bool = true, subscribe: Bool = false) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://search-trending.local"
    service.tokenForTesting = "trending-token"
    service.currentUserForTesting = Token(
      access_token: "trending-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": discovery, "search": false, "subscribe": subscribe],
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
        return [MediaInfo(tmdb_id: 2, title: "分享", type: "电影")]
      }
    )

    await model.load(
      makeRequest(service, path: "subscribe/shares", isSubscriptionShare: true))

    XCTAssertEqual(recorder.paths, ["subscribe/shares"])
    XCTAssertEqual(model.items.map(\.title), ["分享"])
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

    XCTAssertEqual(model.errorMessage, "热门内容加载失败。", "失败要能看见，不能静默隐藏")
    XCTAssertTrue(model.items.isEmpty)

    shouldFail = false
    await model.reload(request)

    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.items.map(\.title), ["重试成功"])
    XCTAssertEqual(recorder.paths.count, 2)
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
    XCTAssertEqual(model.errorMessage, "热门内容加载失败。", "失败仍要有可见提示")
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
    XCTAssertEqual(model.errorMessage, "热门内容加载失败。")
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
}
