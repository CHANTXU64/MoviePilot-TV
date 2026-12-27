import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfNavigationRouterTests: XCTestCase {
  func testRoutePayloadMapsEveryPreservedIdentityFieldToMediaInfo() throws {
    let payload = routePayload()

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
    let original = try TopShelfDeepLink.url(for: routePayload())
    let encoded = try JSONEncoder().encode(routePayload())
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
    let url = try TopShelfDeepLink.url(for: routePayload())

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
    XCTAssertTrue(router.handle(try TopShelfDeepLink.url(for: routePayload())))
    let firstID = try XCTUnwrap(router.pendingRoute?.id)
    XCTAssertTrue(router.handle(try TopShelfDeepLink.url(for: routePayload(tmdbID: 43))))
    let secondID = try XCTUnwrap(router.pendingRoute?.id)

    router.consume(id: firstID)

    XCTAssertEqual(router.pendingRoute?.id, secondID)
    XCTAssertEqual(router.pendingRoute?.media.tmdb_id, 43)
  }

  func testInvalidURLDoesNotReplacePendingEvent() throws {
    let router = TopShelfNavigationRouter()
    XCTAssertTrue(router.handle(try TopShelfDeepLink.url(for: routePayload())))
    let event = router.pendingRoute

    XCTAssertFalse(router.handle(try XCTUnwrap(URL(string: "moviepilot-tv://other/media"))))
    XCTAssertEqual(router.pendingRoute?.id, event?.id)
  }

  /// 只看现在是谁在用，行就是全部输入组合。
  func testPolicyDependsOnlyOnCurrentViewer() {
    let rows: [(preparing: Bool, loggedIn: Bool, canView: Bool, expected: TopShelfNavigationDisposition)] = [
      (false, false, false, .wait), (false, false, true, .wait),
      (true, false, false, .wait), (true, false, true, .wait),
      (true, true, false, .wait), (true, true, true, .preview),
      (false, true, false, .discard), (false, true, true, .open),
    ]
    for row in rows {
      XCTAssertEqual(
        TopShelfNavigationPolicy.disposition(
          isPreparingStartupSession: row.preparing, isLoggedIn: row.loggedIn, canViewDetails: row.canView),
        row.expected, "\(row)")
    }
  }

  func testCardOpensInExploreWhenViewerHasNoRecommendationTab() throws {
    let recommend = try XCTUnwrap(PendingTopShelfRoute(payload: routePayload()))
    let explore = try XCTUnwrap(PendingTopShelfRoute(payload: routePayload(origin: .explore)))
    XCTAssertEqual(recommend.targeting([.home, .recommend, .explore, .system]).targetTab, .recommend)
    XCTAssertEqual(explore.targeting([.home, .recommend, .explore, .system]).targetTab, .explore)
    let redirected = recommend.targeting([.home, .explore, .system])
    XCTAssertEqual(redirected.targetTab, .explore)
    XCTAssertEqual(redirected.id, recommend.id)
    XCTAssertEqual(
      redirected.targeting([.home, .recommend, .explore, .system]).targetTab, .recommend,
      "换到能看推荐页的账号后回到卡片原来的位置")
  }

  func testRenewedRouteKeepsTheChosenMediaUnderANewIdentity() throws {
    let image = URL(fileURLWithPath: "/shelf/card.jpg")
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: routePayload(), localPosterURL: image))
    let renewed = route.renewed(for: [.home, .explore, .system])
    XCTAssertNotEqual(renewed.id, route.id)
    XCTAssertEqual(renewed.payload, route.payload)
    XCTAssertEqual(renewed.localPosterURL, image)
    XCTAssertEqual(renewed.targetTab, .explore)
  }

  /// 主屏上还可能留着旧版本发布的卡片，里面多出的账号和会话号不影响打开。
  func testLinkFromOlderVersionIgnoresItsSessionAndAccount() throws {
    let router = TopShelfNavigationRouter(store: nil)
    let url = try TopShelfTestArtwork.olderVersionLink(
      for: routePayload(), sessionID: "session-from-yesterday", accountKey: "8899001122334455")
    XCTAssertTrue(router.handle(url))
    XCTAssertEqual(router.pendingRoute?.payload, routePayload())
  }

  func testLinkCarriesNoAccountOrSession() throws {
    let encoded = try JSONEncoder().encode(routePayload())
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertNil(object["sessionID"])
    XCTAssertNil(object["accountKey"])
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

  private func routePayload(
    origin: TopShelfEntryOrigin = .recommend, tmdbID: Int = 42
  ) -> TopShelfRoutePayload {
    TopShelfRoutePayload(
      entryOrigin: origin,
      source: "plugin-source",
      mediaID: "plugin:42",
      mediaIDPrefix: "plugin",
      tmdbID: tmdbID,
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
