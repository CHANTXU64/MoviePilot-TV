import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfNavigationRouterTests: XCTestCase {
  func testRoutePayloadMapsEveryPreservedIdentityFieldToMediaInfo() throws {
    let payload = routePayload(sessionID: "session-a")

    let media = try XCTUnwrap(TopShelfNavigationRouter.media(from: payload))

    XCTAssertEqual(media.source, payload.source)
    XCTAssertEqual(media.media_id, payload.mediaID)
    XCTAssertEqual(media.mediaid_prefix, payload.mediaIDPrefix)
    XCTAssertEqual(media.tmdb_id, payload.tmdbID)
    XCTAssertEqual(media.douban_id, payload.doubanID)
    XCTAssertEqual(media.bangumi_id, payload.bangumiID)
    XCTAssertEqual(media.anilist_id, payload.anilistID)
    XCTAssertEqual(media.imdb_id, payload.imdbID)
    XCTAssertEqual(media.tvdb_id, payload.tvdbID)
    XCTAssertEqual(media.title, payload.title)
    XCTAssertEqual(media.type, payload.type)
    XCTAssertEqual(media.year, payload.year)
    XCTAssertEqual(media.season, payload.season)
    XCTAssertEqual(media.poster_path, payload.posterPath)
    XCTAssertEqual(media.overview, payload.overview)
    XCTAssertEqual(media.vote_average, payload.voteAverage)
    XCTAssertEqual(media.collection_id, payload.collectionID)
  }

  func testDeepLinkCannotSupplyLocalFilePoster() throws {
    let original = try TopShelfDeepLink.url(for: routePayload(sessionID: "session-a"))
    let encoded = try JSONEncoder().encode(routePayload(sessionID: "session-a"))
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    json["posterPath"] = "file:///private/example.jpg"
    let payload = try JSONDecoder().decode(
      TopShelfRoutePayload.self, from: JSONSerialization.data(withJSONObject: json)
    )
    let router = TopShelfNavigationRouter(store: nil)
    XCTAssertTrue(router.handle(original))
    XCTAssertTrue(router.handle(try TopShelfDeepLink.url(for: payload)))
    XCTAssertNil(router.pendingRoute?.media.poster_path)
    XCTAssertNil(router.pendingRoute?.localPosterURL)
  }

  func testSameURLCanBeHandledAgainAfterItsEventIsConsumed() throws {
    let router = TopShelfNavigationRouter()
    let url = try TopShelfDeepLink.url(for: routePayload(sessionID: "session-a"))

    XCTAssertTrue(router.handle(url))
    let first = try XCTUnwrap(router.pendingRoute)
    router.consume(id: first.id)
    XCTAssertNil(router.pendingRoute)

    XCTAssertTrue(router.handle(url))
    let second = try XCTUnwrap(router.pendingRoute)
    XCTAssertNotEqual(second.id, first.id)
  }

  func testConsumingOlderEventDoesNotClearNewerEvent() throws {
    let router = TopShelfNavigationRouter()
    XCTAssertTrue(
      router.handle(try TopShelfDeepLink.url(for: routePayload(sessionID: "session-a"))))
    let firstID = try XCTUnwrap(router.pendingRoute?.id)
    XCTAssertTrue(
      router.handle(try TopShelfDeepLink.url(for: routePayload(sessionID: "session-b"))))
    let secondID = try XCTUnwrap(router.pendingRoute?.id)

    router.consume(id: firstID)

    XCTAssertEqual(router.pendingRoute?.id, secondID)
  }

  func testInvalidURLDoesNotReplacePendingEvent() throws {
    let router = TopShelfNavigationRouter()
    XCTAssertTrue(
      router.handle(try TopShelfDeepLink.url(for: routePayload(sessionID: "session-a"))))
    let event = router.pendingRoute

    XCTAssertFalse(router.handle(try XCTUnwrap(URL(string: "moviepilot-tv://other/media"))))
    XCTAssertEqual(router.pendingRoute?.id, event?.id)
  }

  func testRecommendationCannotOpenWhenOnlyExploreIsRevoked() throws {
    var payload = routePayload(sessionID: "same")
    payload.accountKey = "0011223344556677"
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))
    let decision = TopShelfNavigationPolicy.decision(
      for: route, isPreparingStartupSession: false, isLoggedIn: true, currentSessionID: "same",
      currentAccountKey: "0011223344556677", canViewDetails: false, visibleTabs: [.home, .recommend, .explore, .system])
    XCTAssertEqual(decision.rejection, .detailAccessDenied)
    let allowed = TopShelfNavigationPolicy.decision(
      for: route, isPreparingStartupSession: false, isLoggedIn: true, currentSessionID: "same",
      currentAccountKey: "0011223344556677", canViewDetails: true, visibleTabs: [.home, .recommend, .system])
    XCTAssertEqual(allowed.disposition, .open)
  }

  func testNavigationPolicyPreviewsMatchingSavedSessionWhileStartupIsPending() {
    var payload = routePayload(sessionID: "session-a")
    payload.accountKey = "0011223344556677"
    let route = PendingTopShelfRoute(payload: payload)!

    XCTAssertEqual(
      TopShelfNavigationPolicy.disposition(
        for: route,
        isPreparingStartupSession: true,
        isLoggedIn: true,
        currentSessionID: "session-a", currentAccountKey: "0011223344556677",
        canViewDetails: true,
        visibleTabs: [.home, .recommend, .explore, .system]
      ),
      .preview
    )
    XCTAssertEqual(
      TopShelfNavigationPolicy.disposition(
        for: route,
        isPreparingStartupSession: false,
        isLoggedIn: true,
        currentSessionID: "session-a", currentAccountKey: "0011223344556677",
        canViewDetails: true,
        visibleTabs: [.home, .recommend, .explore, .system]
      ),
      .open
    )
    XCTAssertEqual(
      TopShelfNavigationPolicy.disposition(
        for: route,
        isPreparingStartupSession: false,
        isLoggedIn: true,
        currentSessionID: "session-b",
        canViewDetails: true,
        visibleTabs: [.home, .recommend, .explore, .system]
      ),
      .discard
    )
    XCTAssertEqual(
      TopShelfNavigationPolicy.disposition(
        for: route,
        isPreparingStartupSession: false,
        isLoggedIn: true,
        currentSessionID: "session-a", currentAccountKey: "0011223344556677",
        canViewDetails: true,
        visibleTabs: [.home, .system]
      ),
      .discard
    )
    XCTAssertEqual(
      TopShelfNavigationPolicy.disposition(
        for: route,
        isPreparingStartupSession: false,
        isLoggedIn: false,
        currentSessionID: "session-a", currentAccountKey: "0011223344556677",
        canViewDetails: true,
        visibleTabs: [.home, .system]
      ),
      .discard
    )
  }

  /// 主屏卡片比会话活得久：同一账号换了会话号（改权限、重登、切服后重新生成的 namespace）时，
  /// 旧卡片仍要能打开详情，不能因为随机 UUID 变了就整排卡片一起失效。
  func testSameAccountCardStaysOpenAfterSessionRotation() throws {
    var payload = routePayload(sessionID: "session-from-yesterday")
    payload.accountKey = "0011223344556677"
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))

    let decision = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: false,
      isLoggedIn: true,
      currentSessionID: "session-today",
      currentAccountKey: "0011223344556677",
      canViewDetails: true,
      visibleTabs: [.home, .recommend, .explore, .system]
    )

    XCTAssertEqual(decision.disposition, .open)
    XCTAssertNil(decision.rejection)
  }

  func testCardFromAnotherAccountIsRejectedAsForeign() throws {
    var payload = routePayload(sessionID: "session-a")
    payload.accountKey = "0011223344556677"
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))

    let decision = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: false,
      isLoggedIn: true,
      currentSessionID: "session-a",
      currentAccountKey: "8899001122334455",
      canViewDetails: true,
      visibleTabs: [.home, .recommend, .explore, .system]
    )

    XCTAssertEqual(decision.disposition, .discard)
    XCTAssertEqual(decision.rejection, .foreignAccount)
  }

  /// 旧卡片不含可核对的账号键，会话号相同也不再允许打开。
  func testLegacyCardWithoutAccountKeyCannotUseSessionID() throws {
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: routePayload(sessionID: "session-a")))

    let expired = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: false,
      isLoggedIn: true,
      currentSessionID: "session-b",
      currentAccountKey: "0011223344556677",
      canViewDetails: true,
      visibleTabs: [.home, .recommend, .explore, .system]
    )
    XCTAssertEqual(expired.disposition, .discard)
    XCTAssertEqual(expired.rejection, .staleSession)

    let matching = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: false,
      isLoggedIn: true,
      currentSessionID: "session-a",
      currentAccountKey: "0011223344556677",
      canViewDetails: true,
      visibleTabs: [.home, .recommend, .explore, .system]
    )
    XCTAssertEqual(matching.disposition, .discard)
    XCTAssertEqual(matching.rejection, .staleSession)
  }

  func testAccountKeyIsStableOpaqueAndAccountScoped() throws {
    let key = try XCTUnwrap(TopShelfAccountKey.make(from: "https://media.local|user:901"))
    XCTAssertEqual(key.count, 16)
    XCTAssertEqual(key, TopShelfAccountKey.make(from: " https://media.local|user:901 "))
    XCTAssertNotEqual(key, TopShelfAccountKey.make(from: "https://media.local|user:902"))
    XCTAssertNotEqual(key, TopShelfAccountKey.make(from: "https://other.local|user:901"))
    XCTAssertFalse(key.contains("user"))
    XCTAssertNil(TopShelfAccountKey.make(from: " "))
    XCTAssertNil(TopShelfAccountKey.make(from: nil))
  }

  func testDeepLinkPreservesAccountKeyAcrossEncoding() throws {
    var payload = routePayload(sessionID: "session-a")
    payload.accountKey = "0011223344556677"

    let url = try TopShelfDeepLink.url(for: payload)

    XCTAssertEqual(TopShelfDeepLink.payload(from: url)?.accountKey, "0011223344556677")
  }

  /// 冷启动只有令牌、用户资料还没恢复时，当前账号标识为空。这时不能把卡片当过期消费掉，
  /// 否则随后恢复出同一账号，详情也不会再打开；启动校验结束后仍无法判定才按过期处理。
  func testPolicyWaitsForAccountRecoveryBeforeExpiringTheCard() throws {
    var payload = routePayload(sessionID: "session-before-restore")
    payload.accountKey = "0011223344556677"
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))

    let waiting = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: true,
      isLoggedIn: true,
      currentSessionID: "session-current",
      currentAccountKey: nil,
      canViewDetails: true,
      visibleTabs: [.home, .recommend, .explore, .system]
    )
    XCTAssertEqual(waiting.disposition, .wait)
    XCTAssertNil(waiting.rejection)

    let expired = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: false,
      isLoggedIn: true,
      currentSessionID: "session-current",
      currentAccountKey: nil,
      canViewDetails: true,
      visibleTabs: [.home, .recommend, .explore, .system]
    )
    XCTAssertEqual(expired.disposition, .discard)
    XCTAssertEqual(expired.rejection, .staleSession)
  }

  /// `.wait` 不是丢弃：目标 Tab 只是启动校验期间还没出现，等条件成熟会重新判定。
  /// 携带拒绝原因会让调用方把一个仍然有效的入口上报成过期，触发不必要的货架重建。
  func testWaitingForTabAvailabilityCarriesNoRejection() throws {
    var payload = routePayload(sessionID: "session-a")
    payload.accountKey = "0011223344556677"
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))

    let waiting = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: true,
      isLoggedIn: true,
      currentSessionID: "session-a",
      currentAccountKey: "0011223344556677",
      canViewDetails: true,
      visibleTabs: [.home, .system]
    )
    XCTAssertEqual(waiting.disposition, .wait)
    XCTAssertNil(waiting.rejection, "等待中的入口不能带拒绝原因")

    // 启动校验结束仍不可见才是真正的拒绝，这时必须带原因。
    let rejected = TopShelfNavigationPolicy.decision(
      for: route,
      isPreparingStartupSession: false,
      isLoggedIn: true,
      currentSessionID: "session-a",
      currentAccountKey: "0011223344556677",
      canViewDetails: true,
      visibleTabs: [.home, .system]
    )
    XCTAssertEqual(rejected.disposition, .discard)
    XCTAssertEqual(rejected.rejection, .tabUnavailable)
  }

  private func routePayload(sessionID: String) -> TopShelfRoutePayload {
    TopShelfRoutePayload(
      sessionID: sessionID, entryOrigin: .recommend,
      source: "plugin-source",
      mediaID: "plugin:42",
      mediaIDPrefix: "plugin",
      tmdbID: 42,
      doubanID: "db-42",
      bangumiID: 142,
      anilistID: 242,
      imdbID: "tt0000042",
      tvdbID: 342,
      title: "测试媒体",
      type: "电影",
      year: "2026",
      season: 2,
      posterPath: "/poster.jpg",
      collectionID: 442,
      overview: "缓存简介",
      voteAverage: 8.5
    )
  }
}
