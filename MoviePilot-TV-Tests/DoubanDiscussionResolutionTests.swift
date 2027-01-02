import XCTest

@testable import MoviePilot_TV

/// 详情页解析豆瓣条目的顺序与分季规则：
/// 详情自带 → IMDb 编号搜索 → 后端名称识别；解析不到就说明原因，不发评论请求。
@MainActor
final class DoubanDiscussionResolutionTests: XCTestCase {
  private var service: APIService!

  override func setUp() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DoubanResolutionStubURLProtocol.self))
    DoubanResolutionStubURLProtocol.reset()

    let account = makeAccount(token: "douban-resolution-token")
    service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "http://douban-resolution.local",
      token: account.access_token,
      currentUser: account
    )
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.1")
    setDoubanFeatureToggles(comments: true, recommendations: true)
  }

  private func makeAccount(token: String) -> Token {
    Token(
      access_token: token,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 901,
      user_name: "douban-resolution-user",
      avatar: nil
    )
  }

  private func refreshSession(switchingServer: Bool) {
    let previous = service.session
    let settings = service.settings
    let account = makeAccount(token: "another-session-token")
    service.replaceSessionForTesting(
      baseURL: switchingServer ? "http://other-douban-resolution.local" : service.baseURL,
      token: account.access_token,
      currentUser: account
    )
    // 两台服务器支持相同的映射接口，避免因后端版本未知而跳过请求。
    if switchingServer { service.settingsForTesting = settings }
    XCTAssertNotEqual(service.session.credentialID, previous.credentialID)
    XCTAssertEqual(service.session.instanceID == previous.instanceID, !switchingServer)
  }

  override func tearDown() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: true)
    APIService.removeURLProtocolForTesting(DoubanResolutionStubURLProtocol.self)
    service = nil
  }

  // MARK: - 解析规则

  /// IMDb 反查只对电影和第一季剧集可信：豆瓣剧集按季分条目，IMDb 一个剧集编号只对应第一季。
  func testIMDbLookupOnlyTrustedForMoviesAndFirstSeason() {
    XCTAssertTrue(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "电影", season: nil))
    XCTAssertTrue(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "电影", season: 3))
    XCTAssertTrue(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "电视剧", season: nil))
    XCTAssertTrue(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "电视剧", season: 1))
    XCTAssertFalse(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "电视剧", season: 0))
    XCTAssertFalse(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "电视剧", season: 2))
    XCTAssertFalse(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "音乐", season: nil))
    XCTAssertFalse(DoubanDiscussionLookupPlan.shouldTryIMDb(mediaType: "合集", season: 1))
  }

  func testIMDbIDNormalizationAndSeasonSuffix() {
    XCTAssertEqual(DoubanDiscussionLookupPlan.normalizedIMDbID("TT0111161"), "tt0111161")
    XCTAssertEqual(DoubanDiscussionLookupPlan.normalizedIMDbID(" tt4574334 "), "tt4574334")
    XCTAssertNil(DoubanDiscussionLookupPlan.normalizedIMDbID("0111161"))
    XCTAssertNil(DoubanDiscussionLookupPlan.normalizedIMDbID("tt"))
    XCTAssertNil(DoubanDiscussionLookupPlan.normalizedIMDbID("   "))
    XCTAssertNil(DoubanDiscussionLookupPlan.normalizedIMDbID(nil))

    XCTAssertEqual(DoubanDiscussionLookupPlan.seasonSuffix(2), " 第2季")
    XCTAssertEqual(DoubanDiscussionLookupPlan.seasonSuffix(1), " 第1季")
    XCTAssertNil(DoubanDiscussionLookupPlan.seasonSuffix(0))
    XCTAssertNil(DoubanDiscussionLookupPlan.seasonSuffix(nil))
  }

  /// 胶囊季号：特别篇不渲染成「第0季」，负季号不渲染。
  func testDoubanSeasonPrefixUsesSpecialsLabel() {
    XCTAssertEqual(DoubanDiscussionAvailability.seasonPrefix(0), "特别篇")
    XCTAssertEqual(DoubanDiscussionAvailability.seasonPrefix(2), "第2季")
    XCTAssertNil(DoubanDiscussionAvailability.seasonPrefix(-1))
    XCTAssertNil(DoubanDiscussionAvailability.seasonPrefix(nil))
  }

  /// 区块入口只看后端版本和媒体类型；有没有豆瓣条目由解析决定。
  func testCanLoadRequiresVersionAndSupportedMediaType() {
    XCTAssertTrue(DoubanDiscussionAvailability.canLoad(mediaType: "电影", backendVersion: BackendVersion("v3.2.1")))
    XCTAssertTrue(DoubanDiscussionAvailability.canLoad(mediaType: "电视剧", backendVersion: BackendVersion("v3.3.0")))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: "电影", backendVersion: BackendVersion("v3.2.0")))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: "电影", backendVersion: BackendVersion(nil)))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: "音乐", backendVersion: BackendVersion("v3.2.1")))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: nil, backendVersion: BackendVersion("v3.2.1")))
  }

  // MARK: - 解析顺序

  /// 详情自带豆瓣 ID 时不再发任何解析请求。
  func testDetailDoubanIDWinsWithoutAnyLookup() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      douban_id: "1292052", source: "douban", title: "肖申克的救赎", type: "电影")
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertTrue(viewModel.hasDoubanDiscussionSource)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
  }

  /// 没有详情豆瓣 ID 时先按 IMDb 直查，命中就不再走名称识别。
  func testIMDbLookupRunsBeforeRecognition() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(lookups.imdbCalls, ["tt0111161"])
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
  }

  /// IMDb 查不到（确认没有或请求失败）时回落到后端名称识别。
  func testRecognitionFallbackWhenIMDbMisses() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success(nil)
    lookups.recognitionResult = .success("26359270")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(lookups.imdbCalls, ["tt0111161"])
    XCTAssertEqual(lookups.recognitionCalls.count, 1)
    XCTAssertEqual(lookups.recognitionCalls.first?.title, "肖申克的救赎")
    XCTAssertEqual(lookups.recognitionCalls.first?.year, "1994")
    XCTAssertEqual(lookups.recognitionCalls.first?.type, "电影")
    XCTAssertNil(lookups.recognitionCalls.first?.season)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
  }

  /// 第 2 季不走 IMDb（IMDb 只对应第一季），直接按片名+季识别。
  func testSecondSeasonSkipsIMDbAndRecognizesWithSeason() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 2
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 2 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertEqual(lookups.recognitionCalls.first?.season, 2)
    XCTAssertNil(lookups.recognitionCalls.first?.year, "没有该季首播年时不能拿整剧年份去卡")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26853828"])
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.typeName, "电视剧")
  }

  /// 第 2 季已知该季首播年时，识别请求带上那一季的年份，用来区分同名剧。
  func testSecondSeasonRecognitionCarriesSeasonAirYear() async throws {
    let seasons = try JSONDecoder().decode(
      [TmdbSeason].self,
      from: Data(#"[{"season_number":2,"air_date":"2017-10-27"}]"#.utf8))
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success(nil)
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 2,
      season_info: seasons
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 2 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(lookups.recognitionCalls.first?.season, 2)
    XCTAssertEqual(lookups.recognitionCalls.first?.year, "2017")
  }

  /// 第一季仍按 IMDb 直查（IMDb 的剧集编号对应豆瓣第一季条目）。
  func testFirstSeasonUsesIMDbLookup() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(lookups.imdbCalls, ["tt4574334"])
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
  }

  /// 三个来源都没有结果：留着这一栏说明没找到，不发评论请求。
  func testNoResolutionExplainsAndRequestsNothing() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("解析结束") { lookups.recognitionCalls.count == 1 }
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertFalse(viewModel.hasDoubanDiscussionSource)
    XCTAssertTrue(viewModel.isDoubanDiscussionSectionVisible)
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .unmatched)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.reviewCalls.isEmpty)
  }

  /// 电影首次确认没有豆瓣条目后，再次进入页面不能重复解析（缓存过期后会重查后端）。
  func testMovieNotFoundIsNotReResolvedOnEveryLoad() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("首次解析得出结论") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }
    let imdbCalls = lookups.imdbCalls.count
    let recognitionCalls = lookups.recognitionCalls.count
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .unmatched)

    viewModel.loadDoubanDiscussionIfNeeded()
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertEqual(lookups.imdbCalls.count, imdbCalls, "确认没有条目后不能每次进页面都重新识别")
    XCTAssertEqual(lookups.recognitionCalls.count, recognitionCalls)
    XCTAssertFalse(viewModel.isResolvingDoubanSource)
  }

  /// 豆瓣搜索出错、后端按片名也没找到：结论是没找到，不能提示加载失败让用户反复重试。
  func testSearchFailureWithoutNameMatchExplainsInsteadOfOfferingRetry() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .failure(DoubanDirectError.status(400))
    lookups.recognitionResult = .success(nil)
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("得出没找到的结论") { viewModel.doubanRowState(for: .comment) == .unmatched }

    XCTAssertEqual(lookups.recognitionCalls.count, 1)
    XCTAssertEqual(viewModel.doubanRowState(for: .review), .unmatched)
    XCTAssertTrue(viewModel.hasDoubanComments, "要留着这一栏说明原因")
    XCTAssertTrue(viewModel.isDoubanDiscussionSectionVisible)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)

    setDoubanFeatureToggles(comments: false, recommendations: true)
    XCTAssertFalse(viewModel.hasDoubanComments, "关掉短评开关后不显示说明")
  }

  /// 第 1 季没找到，切到第 2 季：解析期间这一栏留在原位显示加载中，不会消失再出现。
  func testSeasonChangeAfterNotFoundKeepsSectionLoading() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季没找到") { viewModel.doubanRowState(for: .comment) == .unmatched }

    lookups.recognitionResult = .success("26853828")
    lookups.delay = .milliseconds(200)
    viewModel.doubanSeasonDidChange(2)
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .loading)

    try await waitUntil("第 2 季短评") { viewModel.doubanRowState(for: .comment) == .ready }
  }

  /// 空结论只沿用识别负缓存的有效期：1 小时内重入不重查，超过后允许重查。
  func testNotFoundMarkExpiresAfterNegativeCacheLifetime() async throws {
    final class Clock {
      var now = Date()
    }
    let clock = Clock()
    let lookups = FakeDoubanLookups()
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = MediaDetailViewModel(
      detail: movie, apiService: service, doubanLookups: lookups, now: { clock.now })

    viewModel.applyFullDetail(movie)
    try await waitUntil("首次确认没有") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    // 有效期内：重入不重查。
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(lookups.recognitionCalls.count, 1)

    // 超过 1 小时：负缓存已过期，允许重新解析。
    clock.now = clock.now.addingTimeInterval(3601)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("过期后重新解析") { lookups.recognitionCalls.count == 2 }
  }

  /// 解析出错不是「确认没有」：再次激活页面仍会自动重试。
  func testResolutionFailureIsRetriedOnNextLoad() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .failure(URLError(.timedOut))
    lookups.recognitionResult = .failure(URLError(.timedOut))
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("首次解析失败") {
      !viewModel.isResolvingDoubanSource && viewModel.doubanRowState(for: .comment) == .failed
    }
    let imdbCalls = lookups.imdbCalls.count

    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("再次激活时自动重试") { lookups.imdbCalls.count > imdbCalls }
  }

  /// 确认没有条目的季切走再切回来：不重复解析，保持当前内容。
  func testNotFoundSeasonIsNotReResolvedAfterSwitchingBack() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季确认没有") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    lookups.recognitionResult = .success("26853828")
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季解析成功") {
      lookups.recognitionCalls.count == 2 && !viewModel.isResolvingDoubanSource
    }

    viewModel.doubanSeasonDidChange(1)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(lookups.recognitionCalls.count, 2, "确认没有的季切回来不能重复解析")
    XCTAssertFalse(viewModel.isResolvingDoubanSource)
  }

  /// 换媒体要清掉「没有条目」的记忆，不能挡住新条目。
  func testNotFoundMarkIsClearedWhenDetailChanges() async throws {
    let lookups = FakeDoubanLookups()
    let first = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let second = MediaInfo(
      tmdb_id: 680,
      imdb_id: "tt0110912",
      source: "themoviedb",
      title: "低俗小说",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: first, lookups: lookups)

    viewModel.applyFullDetail(first)
    try await waitUntil("第 1 条确认没有") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    viewModel.applyFullDetail(second)
    try await waitUntil("第 2 条重新解析") { lookups.imdbCalls.count >= 2 }
  }

  /// 详情补全后出现豆瓣 ID：之前「确认没有」的结论不能继续挡住新的可用来源。
  func testNotFoundMarkDoesNotBlockSourceAppearingLater() async throws {
    let lookups = FakeDoubanLookups()
    let initial = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: initial, lookups: lookups)

    viewModel.applyFullDetail(initial)
    try await waitUntil("首次确认没有") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    // 同身份补全详情：新增详情自带的豆瓣 ID，不再走识别。
    let refreshed = MediaInfo(
      tmdb_id: 278,
      douban_id: "1292052",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    viewModel.applyFullDetail(refreshed)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("用补全后的豆瓣 ID 拉短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "1292052" }
    }
  }

  /// 别的入口确认了 TMDB → 豆瓣映射后，带着旧「查空」结论的详情页重入要能加载短评。
  func testNotFoundMarkPicksUpConfirmedMappingOnReentry() async throws {
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let lookups = FakeDoubanLookups()
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("首次确认没有") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    // 模拟另一个入口（豆瓣卡片 → TMDB）刚确认了这条关系。
    await service.mediaMappingStore.record(
      MediaMapping(
        media_source: "douban", media_id: "1292052", type: "movie",
        season: nil, tmdb_id: 278, tmdb_type: "movie", tmdb_season: nil),
      source: "douban", mediaID: "1292052", mediaType: "movie",
      requestedSeason: nil, serverKey: "http://douban-resolution.local")

    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("用确认映射加载短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "1292052" }
    }
  }

  /// 切回查空的季会沿用另一季短评：页面重入仍要按当前选中季复查映射，不能被兜底内容挡住。
  func testFallbackContentStillRechecksMappingForSelectedSeason() async throws {
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    // 第 1 季查空，第 2 季解析成功并展示短评。
    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季查空") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }
    lookups.recognitionResult = .success("22222222")
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "22222222" }
    }

    // 切回第 1 季：沿用第 2 季短评，第 1 季仍是「查空」结论。
    viewModel.doubanSeasonDidChange(1)
    // 等切回时那次复查结束（此时还没有映射），确保下面验证的是页面重入路径的复查。
    try await Task.sleep(for: .milliseconds(200))

    // 另一个入口确认了第 1 季的映射。
    await service.mediaMappingStore.record(
      MediaMapping(
        media_source: "douban", media_id: "11111111", type: "tv",
        season: 1, tmdb_id: 66732, tmdb_type: "tv", tmdb_season: 1),
      source: "douban", mediaID: "11111111", mediaType: "tv",
      requestedSeason: 1, serverKey: "http://douban-resolution.local")

    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("按当前季的确认映射加载短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "11111111" }
    }
  }

  /// 连续切换两个查空的季：前一季在途的复查不能吞掉后一季的复查。
  func testRecheckTargetFollowsSelectedSeason() async throws {
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季查空") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季查空") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 2
    }

    // 确认第 2 季的映射。
    await service.mediaMappingStore.record(
      MediaMapping(
        media_source: "douban", media_id: "22222222", type: "tv",
        season: 2, tmdb_id: 66732, tmdb_type: "tv", tmdb_season: 2),
      source: "douban", mediaID: "22222222", mediaType: "tv",
      requestedSeason: 2, serverKey: "http://douban-resolution.local")

    // 同一轮里连续切换：第 1 季的复查还在途，第 2 季必须能替换它。
    viewModel.doubanSeasonDidChange(1)
    viewModel.doubanSeasonDidChange(2)

    try await waitUntil("第 2 季用确认映射加载") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "22222222" }
    }
  }

  /// 第 1 季有短评、第 2 季首次查空后保留第 1 季内容：确认第 2 季映射后重入要按第 2 季加载。
  func testFallbackAfterFirstMissRechecksMappingForSelectedSeason() async throws {
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("11111111")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "11111111" }
    }

    // 第 2 季首次解析：识别不到，保留第 1 季短评。
    lookups.recognitionResult = .success(nil)
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季查空") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }
    XCTAssertTrue(viewModel.hasDoubanComments, "第 1 季短评应继续展示")

    await service.mediaMappingStore.record(
      MediaMapping(
        media_source: "douban", media_id: "22222222", type: "tv",
        season: 2, tmdb_id: 66732, tmdb_type: "tv", tmdb_season: 2),
      source: "douban", mediaID: "22222222", mediaType: "tv",
      requestedSeason: 2, serverKey: "http://douban-resolution.local")

    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("按第 2 季映射加载") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "22222222" }
    }
  }

  /// 兜底内容还在、查空结论已过期：重入要重新解析，不能一直用兜底内容。
  func testExpiredMissWithFallbackReResolvesOnLoad() async throws {
    final class Clock {
      var now = Date()
    }
    let clock = Clock()
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("11111111")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = MediaDetailViewModel(
      detail: detail, apiService: service, doubanLookups: lookups, now: { clock.now })

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "11111111" }
    }

    lookups.recognitionResult = .success(nil)
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季查空") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    clock.now = clock.now.addingTimeInterval(3601)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("过期后重新解析第 2 季") { lookups.recognitionCalls.count == 2 }
  }

  /// 第 1 季查空、第 2 季解析失败后切回第 1 季：不能留着第 2 季的失败卡。
  func testSwitchingBackToNotFoundSeasonClearsFailureCard() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季查空") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    lookups.recognitionResult = .failure(URLError(.timedOut))
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季失败") {
      viewModel.doubanRowState(for: .comment) == .failed
    }

    viewModel.doubanSeasonDidChange(1)
    XCTAssertEqual(
      viewModel.doubanRowState(for: .comment), .unmatched,
      "切回查空的季只说明没找到，不能留着上一季的失败卡")
  }

  /// 第 1 季失败后切到第 2 季，第 2 季没回来就切回第 1 季：要重新解析第 1 季，评论区不能静默消失。
  func testSwitchingBackToFailedSeasonWhileOtherSeasonIsResolvingRetries() async throws {
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .failure(URLError(.timedOut))
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季失败") { viewModel.doubanRowState(for: .comment) == .failed }

    lookups.delay = .milliseconds(300)
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季识别开始") { lookups.recognitionCalls.last?.season == 2 }

    lookups.recognitionResult = .success("11111111")
    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("重新解析第 1 季") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "11111111" }
    }
  }

  /// 豆瓣详情页的剧集（条目标着第 1 季、页面没有选季）重新进入：不清空评论重拉。
  func testDoubanDetailTVReentryKeepsLoadedComments() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      douban_id: "26359270", source: "douban", title: "怪奇物语", type: "电视剧", year: "2016",
      season: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.loadDoubanDiscussionIfNeeded()
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1, "重入不重拉短评")
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 后端版本不满足时连解析都不做：不发 IMDb 请求，也不发识别请求。
  func testVersionGateSkipsResolutionEntirely() async throws {
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0")
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertFalse(viewModel.hasDoubanDiscussionSource)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  // MARK: - 切季与跳转目标

  /// 剧集行切到第 2 季：跳到名称识别，按第 2 季重新解析，评论换成新一季的豆瓣条目。
  func testSeasonChangeReResolvesForNewSeason() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "26359270")

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["26359270", "26853828"]
    }

    XCTAssertEqual(lookups.imdbCalls, ["tt4574334"], "第 2 季不再走 IMDb")
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [2])
    XCTAssertEqual(
      viewModel.doubanJumpTarget?.douban_id, "26359270",
      "普通 TMDB 页的「豆瓣」按钮固定在第一次识别成功的条目")
    XCTAssertEqual(viewModel.doubanJumpTarget?.source, "douban")
    XCTAssertEqual(viewModel.doubanJumpTarget?.media_id, "26359270")
    XCTAssertEqual(viewModel.doubanJumpTarget?.type, "电视剧")
    XCTAssertNil(viewModel.doubanJumpTarget?.poster_path, "跳转目标不带旧页面图片")
  }

  /// 剧集行加载时会把进入时的季报一遍，与正在解析的季相同就不重置。
  func testSeasonChangeWithSameSeasonDoesNotReset() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.doubanSeasonDidChange(1)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
    XCTAssertEqual(lookups.imdbCalls, ["tt4574334"])
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 电视剧在剧集行报出实际季之前不解析：没有季号的查询分不出第一季和第二季，
  /// 等剧集行报上来后按那一季解析一次。
  func testTVWaitsForReportedSeasonBeforeResolving() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success(nil)
    lookups.recognitionResult = .success("11111111")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(lookups.imdbCalls.isEmpty, "季还没报上来时不做无季解析")
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)

    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("第 1 季解析") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["11111111"]
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [1])
  }

  func testSeasonChangeUsesDetailDoubanIDOnlyForItsOwnSeason() async throws {
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      douban_id: "26359270",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      season: 1,
      rawPayload: ["number_of_seasons": .int(2)]
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    XCTAssertEqual(viewModel.doubanChipTitle(for: .comment), "第1季 短评 1")

    DoubanResolutionStubURLProtocol.commentIDs = ["season2"]
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季短评") {
      viewModel.doubanChipTitle(for: .comment) == "第2季 短评 1"
        && viewModel.doubanCommentsPaginator.items.first?.body == "短评 season2"
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270", "26853828"])

    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("切回时恢复第 1 季已缓存的短评") {
      viewModel.doubanChipTitle(for: .comment) == "第1季 短评 1"
        && viewModel.doubanCommentsPaginator.items.first?.body == "短评 c1"
    }
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270", "26853828"])
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [2])
  }

  func testDetailDoubanSeasonLoadsWithoutEpisodeSeasonAndYieldsToLaterSelection() async throws {
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732, douban_id: "26359270", title: "怪奇物语", type: "电视剧", season: 1,
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(tmdb_id: 66732, source: "themoviedb", title: "怪奇物语", type: "电视剧")
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: nil, routeMedia: routeMedia)
    viewModel.applyFullDetail(detail)
    viewModel.episodeRowCannotReportSeasonDidChange(true)

    try await waitUntil("剧集行报不出季时仍加载详情给的第 1 季") {
      viewModel.doubanChipTitle(for: .comment) == "第1季 短评 1"
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)

    viewModel.episodeRowCannotReportSeasonDidChange(false)
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("剧集行恢复后切到第 2 季") {
      viewModel.doubanChipTitle(for: .comment) == "第2季 短评 1"
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270", "26853828"])
  }

  func testUnscopedDetailDoubanIDRemainsFallbackAfterSeasonSelection() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732, douban_id: "26359270", source: "themoviedb", title: "怪奇物语", type: "电视剧",
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(
      tmdb_id: 66732, source: "themoviedb", title: "怪奇物语", type: "电视剧", season: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: nil, routeMedia: routeMedia)
    viewModel.applyFullDetail(detail)

    try await waitUntil("第 1 季查不到匹配时仍显示详情条目") {
      viewModel.doubanChipTitle(for: .comment) == "短评 1"
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [1])
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])

    lookups.recognitionResult = .success("26853828")
    DoubanResolutionStubURLProtocol.commentIDs = ["season2"]
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季可匹配时换掉详情条目") {
      viewModel.doubanChipTitle(for: .comment) == "第2季 短评 1"
        && viewModel.doubanCommentsPaginator.items.first?.body == "短评 season2"
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [1, 2])
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270", "26853828"])

    // 再切回第 1 季：仍应使用详情自带的不分季条目，不能继续显示第 2 季的评论。
    lookups.recognitionResult = .success(nil)
    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("切回第 1 季仍显示详情条目") {
      viewModel.doubanChipTitle(for: .comment) == "短评 1"
        && viewModel.doubanCommentsPaginator.items.first?.body == "短评 c1"
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [1, 2, 1])
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID),
      ["26359270", "26853828"])
  }

  /// 从第 2 季进来、第一次切到第 1 季：同样要回到详情自带的未分季条目，而不是保留第 2 季。
  func testUnscopedDetailDoubanIDIsFallbackWhenStartingFromSecondSeason() async throws {
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732, douban_id: "26359270", source: "themoviedb", title: "怪奇物语", type: "电视剧",
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(
      tmdb_id: 66732, source: "themoviedb", title: "怪奇物语", type: "电视剧", season: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: nil, routeMedia: routeMedia)
    viewModel.applyFullDetail(detail)

    try await waitUntil("从第 2 季进来先显示第 2 季条目") {
      viewModel.doubanChipTitle(for: .comment) == "第2季 短评 1"
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [2])
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26853828"])

    lookups.recognitionResult = .success(nil)
    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("首次切到第 1 季显示详情条目") {
      viewModel.doubanChipTitle(for: .comment) == "短评 1"
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [2, 1])
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26853828", "26359270"])
  }

  /// 详情自带未分季条目当兜底时：有效期内的重入只复查映射，不能每次重新识别。
  func testUnscopedFallbackDoesNotReResolveOnEveryLoad() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      douban_id: "26359270",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      rawPayload: ["number_of_seasons": .int(2)]
    )
    let routeMedia = MediaInfo(
      tmdb_id: 66732, source: "themoviedb", title: "怪奇物语", type: "电视剧", season: 1)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: nil, routeMedia: routeMedia)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季落到详情条目") {
      viewModel.doubanChipTitle(for: .comment) == "短评 1"
    }
    let recognitionCalls = lookups.recognitionCalls.count

    viewModel.loadDoubanDiscussionIfNeeded()
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertEqual(lookups.recognitionCalls.count, recognitionCalls, "有效期内重入不能重新识别")
    XCTAssertFalse(viewModel.isResolvingDoubanSource)
  }

  /// 第 2 季的兜底条目和另一季识别出同一个豆瓣 ID：切回第 2 季不能把带季号的结果当成兜底。
  func testSameIDFromOtherSeasonIsNotTreatedAsDisplayedFallback() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      douban_id: "26359270",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      rawPayload: ["number_of_seasons": .int(2)]
    )
    let routeMedia = MediaInfo(
      tmdb_id: 66732, source: "themoviedb", title: "怪奇物语", type: "电视剧", season: 2)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: nil, routeMedia: routeMedia)

    // 第 2 季查空，落回详情自带的未分季条目。
    viewModel.applyFullDetail(detail)
    try await waitUntil("第 2 季落到详情条目") {
      viewModel.doubanChipTitle(for: .comment) == "短评 1"
    }

    // 第 1 季识别回同一个豆瓣 ID，条目带第 1 季标签。
    lookups.recognitionResult = .success("26359270")
    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("第 1 季识别成功") {
      viewModel.doubanChipTitle(for: .comment) == "第1季 短评 1"
    }

    // 切回第 2 季：应重新按第 2 季解析并回到未分季兜底，不能把第 1 季的结果当成兜底。
    lookups.recognitionResult = .success(nil)
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("切回第 2 季重新落回兜底") {
      viewModel.doubanChipTitle(for: .comment) == "短评 1"
    }
    XCTAssertEqual(lookups.recognitionCalls.map(\.season), [2, 1, 2])
  }

  // MARK: - 失败与重试

  /// 两个来源都出错时不算「确认没有」：评论区块显示可重试的失败卡，点重试能重新解析。
  func testResolutionFailureShowsRetryableCardAndRetrySucceeds() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .failure(URLError(.notConnectedToInternet))
    lookups.recognitionResult = .failure(URLError(.timedOut))
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("解析失败") { viewModel.doubanRowState(for: .comment) == .failed }

    XCTAssertTrue(viewModel.hasDoubanComments, "失败时要给出可重试的入口，而不是整块消失")
    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)

    lookups.imdbResult = .success("1292052")
    viewModel.retryDoubanDiscussion()
    try await waitUntil("重试成功") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .ready)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
  }

  /// 换季重解析期间行继续挂在视图里（焦点不丢），解析完成后原地换成新季内容。
  func testSeasonChangeKeepsRowsMountedWhileReResolving() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    lookups.delay = .milliseconds(200)
    viewModel.doubanSeasonDidChange(2)
    // 解析还没完成：行还在，旧内容也还在（没有整行删除）。
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)

    try await waitUntil("第 2 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["26359270", "26853828"]
    }
    XCTAssertEqual(lookups.recognitionCalls.first?.season, 2)
  }

  /// 其他来源的详情页（不是 TMDB 页、也没有豆瓣 ID）保持原样：不解析、不发请求。
  func testNonDoubanCapablePageDoesNotResolve() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      bangumi_id: 1234,
      imdb_id: "tt0111161",
      source: "bangumi",
      title: "测试动画",
      type: "电视剧"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertFalse(viewModel.hasDoubanComments)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  // MARK: - 季号标签与失败恢复

  /// 多季剧集的短评/影评胶囊前面带季号；单季剧集不加。
  func testChipTitleCarriesSeasonForMultiSeasonShow() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      douban_id: "26853828",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      season: 2,
      rawPayload: ["number_of_seasons": .int(2)]
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(viewModel.doubanChipTitle(for: .comment), "第2季 短评 1")
    XCTAssertEqual(viewModel.doubanChipTitle(for: .review), "第2季 影评")
  }

  /// 切季解析失败：保留上一季已经加载好的评论，不隐藏、也不换成失败卡。
  func testSeasonChangeFailureKeepsPreviousSeasonContent() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    viewModel.selectDoubanDiscussion(.review)
    try await waitUntil("第 1 季影评") { viewModel.doubanReviewsPaginator.items.count == 1 }

    lookups.recognitionResult = .failure(URLError(.timedOut))
    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(250))

    XCTAssertFalse(viewModel.isResolvingDoubanSource)
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .ready)
    XCTAssertEqual(viewModel.doubanRowState(for: .review), .ready)
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertEqual(viewModel.doubanReviewsPaginator.items.count, 1)
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.count, 1, "沿用上一季内容，没有重发短评请求")
  }

  /// 换季出错时保留上一季内容；重新进入页面要再试一次这一季，不能一直停在上一季。
  func testReentryRetriesSeasonThatFailedWhileKeepingPreviousContent() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    lookups.recognitionResult = .failure(URLError(.timedOut))
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季出错") {
      lookups.recognitionCalls.count == 1 && !viewModel.isResolvingDoubanSource
    }
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1, "出错时保留第 1 季内容")

    lookups.recognitionResult = .success("26853828")
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("重新进入后第 2 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "26853828" }
    }
  }

  /// 豆瓣推荐不随季刷新：切季后保持第一次加载的内容。
  func testSeasonChangeDoesNotRefetchRecommendations() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("首屏") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.count, 1)

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["26359270", "26853828"]
    }

    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.count, 1, "推荐不随季重拉")
    XCTAssertEqual(viewModel.doubanRecommendPaginator.items.count, 2)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
  }

  /// 豆瓣推荐首屏失败后放开记录，下一次触发能重新请求。
  func testDoubanRecommendationsRetryAfterFirstPageFailure() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    DoubanResolutionStubURLProtocol.failRecommend = true
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("推荐首屏失败") {
      DoubanResolutionStubURLProtocol.recommendCalls.count == 1
        && viewModel.doubanRecommendPaginator.hasError
        && !viewModel.hasDoubanRecommendations
    }

    DoubanResolutionStubURLProtocol.failRecommend = false
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("重试成功") { viewModel.doubanRecommendPaginator.items.count == 2 }
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.count, 2)
  }

  /// 旧代际的推荐请求完成时不能清掉当前代际的货架标记。
  /// 直接推进分页器代际（等价于页面重置后的新一轮刷新）：旧请求被取消后其完成回调仍会跑到，
  /// 没有 `listIdentity` 守卫时会看到「空列表 + 还能翻页」而把新代际的 `hasDoubanRecommendationsSource` 清掉。
  func testStaleRecommendCompletionDoesNotHideNewShelf() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    DoubanResolutionStubURLProtocol.recommendDelay = .milliseconds(400)
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 次推荐发出") {
      DoubanResolutionStubURLProtocol.recommendCalls.count == 1
    }
    XCTAssertTrue(viewModel.hasDoubanRecommendations)

    // 新一轮刷新：分页代际推进并取消第 1 次请求；新请求仍在途（400ms）。
    viewModel.doubanRecommendPaginator.startRefresh()
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(viewModel.hasDoubanRecommendations, "旧代际的完成回调不能清掉当前代际的货架标记")
  }

  /// 换季被门禁挡住时也要取消在途解析：旧季结果不能落到新季页面，之后要能按新季重来。
  func testBlockedSeasonChangeDropsStaleResolution() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    // 第 2 季解析还在跑（200ms），此时在门禁不满足的情况下切到第 3 季。
    lookups.delay = .milliseconds(200)
    viewModel.doubanSeasonDidChange(2)
    viewModel.doubanSeasonDidChange(3, allowsRequests: false)
    try await Task.sleep(for: .milliseconds(350))

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"],
      "第 2 季的迟到结果不能写进第 3 季页面")

    // 门禁恢复后按第 3 季重新解析。
    lookups.recognitionResult = .success("11111111")
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("按第 3 季解析") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["26359270", "11111111"]
    }
  }

  /// 换到豆瓣上没有的季：保留上一季条目，但之后每次进入页面不能重复识别。
  func testMissAfterSeasonChangeDoesNotReResolveOnEveryLoad() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success(nil)
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季查不到") { !viewModel.isResolvingDoubanSource }
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"],
      "查不到时保留上一季的评论")
    let imdbCallsAfterMiss = lookups.imdbCalls.count
    let recognitionCallsAfterMiss = lookups.recognitionCalls.count

    viewModel.loadDoubanDiscussionIfNeeded()
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(200))

    XCTAssertEqual(lookups.imdbCalls.count, imdbCallsAfterMiss, "不能每次进入页面都重新识别")
    XCTAssertEqual(lookups.recognitionCalls.count, recognitionCallsAfterMiss)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)
  }

  /// 换季后当前分类（自动切过去的影评）为空、短评有内容：要自动切回短评，不能整块隐藏。
  func testSeasonChangeKeepsSectionWhenCurrentKindIsEmpty() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    // 第 1 季：短评为空、影评 1 条（进页面后会自动改看影评）。
    DoubanResolutionStubURLProtocol.commentIDs = []
    DoubanResolutionStubURLProtocol.reviewIDs = ["r1"]
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("自动改看影评") {
      viewModel.doubanDiscussionKind == .review
        && viewModel.doubanReviewsPaginator.items.count == 1
    }

    // 第 2 季：影评为空、短评 1 条。
    DoubanResolutionStubURLProtocol.commentIDs = ["c9"]
    DoubanResolutionStubURLProtocol.reviewIDs = []
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("自动切回短评") {
      viewModel.doubanDiscussionKind == .comment
        && viewModel.doubanCommentsPaginator.items.count == 1
    }
    XCTAssertTrue(viewModel.isDoubanDiscussionSectionVisible, "有新内容时区块不能整块隐藏")
  }

  // MARK: - 会话与设置门禁

  /// IMDb 直查期间会话变了：不能拿新会话接着走后端识别，结果整轮作废。
  func testSessionChangeDuringResolutionDiscardsResult() async throws {
    try await checkResolutionDuringSessionUpdate(switchingServer: true)
  }

  func testSameAccountTokenRefreshDuringResolutionContinuesToComments() async throws {
    try await checkResolutionDuringSessionUpdate(switchingServer: false)
  }

  private func checkResolutionDuringSessionUpdate(switchingServer: Bool) async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success(nil)
    lookups.recognitionResult = .success("1292052")
    lookups.onIMDbCall = { [weak self] in
      self?.refreshSession(switchingServer: switchingServer)
    }
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("IMDb 查询后解析结束") {
      !lookups.imdbCalls.isEmpty && !viewModel.isResolvingDoubanSource
    }

    XCTAssertEqual(lookups.imdbCalls, ["tt0111161"])
    if !switchingServer {
      try await waitUntil("换票后继续加载短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
      XCTAssertEqual(lookups.recognitionCalls.count, 1)
      XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
      XCTAssertEqual(viewModel.doubanJumpButtonState, .ready)
      return
    }
    XCTAssertTrue(lookups.recognitionCalls.isEmpty, "换会话后不能再走后端识别")
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertFalse(viewModel.hasDoubanComments)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .unavailable, "解析被作废后按钮不能一直转圈")
  }

  /// 推荐分页遇到设置关闭按取消处理，不能把「功能关掉」当成豆瓣没有更多内容。
  func testRecommendationPaginationTreatsDisabledAsCancellation() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("推荐首屏") { viewModel.doubanRecommendPaginator.items.count == 2 }

    setDoubanFeatureToggles(comments: true, recommendations: false)
    await viewModel.doubanRecommendPaginator.loadMore(
      viewModel.doubanRecommendPaginator.items.last?.id)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.count, 1, "关掉时不再请求")
    XCTAssertTrue(viewModel.doubanRecommendPaginator.hasMore, "不能当成终页")
    XCTAssertEqual(viewModel.doubanRecommendPaginator.items.count, 2)

    setDoubanFeatureToggles(comments: true, recommendations: true)
    await viewModel.doubanRecommendPaginator.loadMore(
      viewModel.doubanRecommendPaginator.items.last?.id)
    try await waitUntil("接着翻第二页") { viewModel.doubanRecommendPaginator.items.count == 4 }
  }

  /// 豆瓣推荐路径只接受纯数字 ID：带分隔符时直接拒绝，不能在重建路径时被拆成多段。
  func testDoubanRecommendationRejectsIDWithSeparators() async throws {
    let items = try await service.fetchDoubanRecommendations(doubanID: "12/34", typeName: "电影")

    XCTAssertTrue(items.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recommendCalls.isEmpty)
  }

  /// 详情页「推荐」行的豆瓣来源与豆瓣推荐货架共用同一份路径规则。
  func testMediaRecommendationsRejectDoubanIDWithSeparators() async throws {
    let detail = MediaInfo(
      douban_id: "12/34", source: "douban", title: "测试条目", type: "电影")
    let items = try await service.fetchMediaRecommendations(detail: detail)

    XCTAssertTrue(items.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recommendCalls.isEmpty)
  }

  /// 类型段里的 `/` 同样不能经路径重建拆段。
  func testDoubanRecommendationRejectsTypeWithSeparator() {
    XCTAssertNil(APIService.doubanRecommendPath(doubanID: "1292052", typeName: "电/影"))
    XCTAssertNil(APIService.doubanRecommendPath(doubanID: "0", typeName: "电影"), "0 表示没有豆瓣编号")
    XCTAssertEqual(
      APIService.doubanRecommendPath(doubanID: "1292052", typeName: "电影"),
      "douban/recommend/1292052/%E7%94%B5%E5%BD%B1")
  }

  /// 设置变化通知只刷新显示，不能把后台详情页拉起来发请求。
  /// 先关开关并应用完整详情：通知若错误地在这里发起加载，`hasAppliedFullDetail` 不会再挡住它。
  func testSettingsNotificationDoesNotStartRequests() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("开关关着时不发请求") {
      !viewModel.isResolvingDoubanSource && lookups.imdbCalls.isEmpty
    }

    // 重新打开开关后只发通知、不激活页面：不能在后台页面开始解析。
    setDoubanFeatureToggles(comments: true, recommendations: true)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recommendCalls.isEmpty)

    // 对照：同一页面重新激活时确实会发请求，证明上面的「无请求」是通知没有触发加载，
    // 而不是这个页面本来就不会请求。
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("页面激活后补发解析") { !lookups.imdbCalls.isEmpty }
  }

  // MARK: - Hero 豆瓣按钮状态

  /// 版本/类型/开关不支持时隐藏；解析开始前和解析中都转圈，解析好才可点；换季重解析保持可点。
  func testDoubanJumpButtonStateFollowsAvailability() async throws {
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0")
    let oldVersion = makeViewModel(detail: movie, lookups: FakeDoubanLookups())
    XCTAssertEqual(oldVersion.doubanJumpButtonState, .hidden)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.1")
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let togglesOff = makeViewModel(detail: movie, lookups: FakeDoubanLookups())
    XCTAssertEqual(togglesOff.doubanJumpButtonState, .hidden)
    setDoubanFeatureToggles(comments: true, recommendations: true)

    let doubanPage = makeViewModel(
      detail: MediaInfo(douban_id: "1292052", source: "douban", title: "肖申克的救赎", type: "电影"),
      lookups: FakeDoubanLookups())
    XCTAssertEqual(doubanPage.doubanJumpButtonState, .hidden)

    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    lookups.delay = .milliseconds(200)
    let viewModel = makeViewModel(detail: movie, lookups: lookups)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending, "完整详情没到、解析还没开始时就转圈")

    viewModel.applyFullDetail(movie)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending, "解析中转圈")
    try await waitUntil("解析完成") { viewModel.doubanJumpButtonState == .ready }

    // 换季重解析期间继续指向上一个条目，保持可点。
    let tvLookups = FakeDoubanLookups()
    tvLookups.imdbResult = .success("26359270")
    let tv = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let tvViewModel = makeViewModel(detail: tv, lookups: tvLookups)
    tvViewModel.applyFullDetail(tv)
    try await waitUntil("剧集解析完成") { tvViewModel.doubanJumpButtonState == .ready }

    tvLookups.delay = .milliseconds(200)
    tvLookups.recognitionResult = .success("26853828")
    tvViewModel.doubanSeasonDidChange(2)
    XCTAssertEqual(tvViewModel.doubanJumpButtonState, .ready, "换季重解析期间仍指向第 1 季")
  }

  /// 页面离场时只取消解析、不清等待状态：转场中这一页还会渲染
  /// `PresentationTransitionRetention.duration` 那么久，「豆瓣」按钮要停在转圈那一帧。
  func testCancelForPopKeepsDoubanJumpButtonPending() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    lookups.delay = .milliseconds(300)
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending)
    // 替身在发结果前先记下调用：等到这一步才说明直查真的发出去了，取消发生在请求在途时。
    try await waitUntil("IMDb 直查在途") { lookups.imdbCalls.count == 1 }

    viewModel.cancelForPop()

    XCTAssertTrue(viewModel.isResolvingDoubanSource, "出栈不清等待状态，按钮停在转圈那一帧")
    // 被取消的解析随后结束，也不能把转圈落成不可用。
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertTrue(viewModel.isResolvingDoubanSource)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending)
  }

  /// 短评首屏还在加载时出栈：行状态停在加载中，不把取消分页当成失败卡。
  func testCancelForPopKeepsDoubanRowLoading() async throws {
    DoubanResolutionStubURLProtocol.interestDelay = .milliseconds(400)
    defer { DoubanResolutionStubURLProtocol.interestDelay = nil }

    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("短评首屏在途") {
      DoubanResolutionStubURLProtocol.interestCalls.count == 1
        && viewModel.doubanRowState(for: .comment) == .loading
    }

    viewModel.cancelForPop()

    XCTAssertEqual(
      viewModel.doubanRowState(for: .comment), .loading, "取消分页不翻成失败卡")
  }

  /// 短评已有内容、下一页还在加载时出栈：尾部加载指示停在最后一帧，不随取消消失。
  func testCancelForPopKeepsDoubanTailLoading() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    // 声明还有 3 条：首屏只回 1 条，保留「还有下一页」。
    DoubanResolutionStubURLProtocol.interestTotal = 3
    defer { DoubanResolutionStubURLProtocol.interestTotal = nil }
    viewModel.applyFullDetail(movie)
    try await waitUntil("短评首屏") { viewModel.doubanCommentsPaginator.items.count == 1 }

    DoubanResolutionStubURLProtocol.interestDelay = .milliseconds(400)
    defer { DoubanResolutionStubURLProtocol.interestDelay = nil }
    let nextPage = Task { await viewModel.doubanCommentsPaginator.loadMore() }
    try await waitUntil("下一页在途") { viewModel.doubanIsLoadingMore(for: .comment) }

    viewModel.cancelForPop()

    XCTAssertTrue(
      viewModel.doubanIsLoadingMore(for: .comment), "取消分页不撤掉尾部加载指示")
    nextPage.cancel()
    _ = await nextPage.value
  }

  /// 出栈后迟到的季号回报：不重启识别，也不改掉退场时的等待态。
  func testDoubanSeasonChangeAfterPopDoesNotRestartResolution() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.delay = .milliseconds(300)
    let tv = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: tv, lookups: lookups)

    viewModel.applyFullDetail(tv)
    try await waitUntil("IMDb 直查在途") { lookups.imdbCalls.count == 1 }
    let imdbCalls = lookups.imdbCalls.count

    viewModel.cancelForPop()
    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(250))

    XCTAssertEqual(lookups.imdbCalls.count, imdbCalls, "退场后不再起新的直查")
    XCTAssertTrue(lookups.recognitionCalls.isEmpty, "退场后不再起名称识别")
    XCTAssertTrue(viewModel.isResolvingDoubanSource, "退场时的等待态不被迟到回调改掉")
  }

  /// 电视剧等剧集行报季：等的时候转圈；剧集行报不出季号（没有季、选着剧集组）时不再转，报上季号后照常解析。
  func testDoubanJumpButtonWaitsForEpisodeRowSeason() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    let tv = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016"
    )
    let viewModel = makeViewModel(detail: tv, lookups: lookups)
    viewModel.applyFullDetail(tv)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending, "等剧集行报季时转圈")
    XCTAssertTrue(lookups.imdbCalls.isEmpty, "没有季号时不解析")

    viewModel.episodeRowCannotReportSeasonDidChange(true)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .unavailable, "剧集行报不出季号时不一直转")

    viewModel.episodeRowCannotReportSeasonDidChange(false)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending, "季目录重新读取时恢复等待")

    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("报季后解析完成") { viewModel.doubanJumpButtonState == .ready }
  }

  /// 详情换成不同 TMDB 编号的剧集后，旧剧留下的「剧集行报不出季号」自动失效且拒绝旧编号迟到回调；
  /// 豆瓣按钮恢复等待而不是直接灰掉。
  func testApplyingDifferentMediaResetsEpisodeRowCannotReportSeason() async throws {
    let lookups = FakeDoubanLookups()
    let firstTV = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016"
    )
    let secondTV = MediaInfo(
      tmdb_id: 94997,
      imdb_id: "tt11198330",
      source: "themoviedb",
      title: "龙之家族",
      type: "电视剧",
      year: "2022"
    )
    let viewModel = makeViewModel(detail: firstTV, lookups: lookups)
    viewModel.applyFullDetail(firstTV)
    viewModel.episodeRowCannotReportSeasonDidChange(true, tmdbID: 66732)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .unavailable)

    viewModel.applyFullDetail(secondTV)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending, "换不同 TMDB 编号后不能沿用旧剧的无法报季状态")

    // 旧剧集行实例迟到的回调不能污染新剧集。
    viewModel.episodeRowCannotReportSeasonDidChange(true, tmdbID: 66732)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .pending)
  }

  /// 同一个 TMDB 编号下仅身份变化或作废来源时，剧集行（.id(episodeTMDBID)）不会重建也不会重报；
  /// 必须保留该编号对应的「剧集行报不出季号」结论，防止豆瓣按钮重新开始无限转圈。
  func testSameTMDBIdentityChangeAndRouteOriginInvalidationKeepEpisodeRowCannotReportSeason() async throws {
    let lookups = FakeDoubanLookups()
    let initialTV = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      media_id: "66732-card",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016"
    )
    let refreshedSameTMDB = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      media_id: "66732",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016"
    )
    XCTAssertNotEqual(initialTV.identity, refreshedSameTMDB.identity)
    let viewModel = makeViewModel(detail: initialTV, lookups: lookups)
    viewModel.applyFullDetail(initialTV)
    viewModel.episodeRowCannotReportSeasonDidChange(true, tmdbID: 66732)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .unavailable)

    // 路径 1：身份变化但 TMDB 编号未变，剧集行不会重建。
    viewModel.applyFullDetail(refreshedSameTMDB)
    XCTAssertEqual(
      viewModel.doubanJumpButtonState, .unavailable,
      "同一 TMDB 编号身份变化时剧集行不会重报，不能把豆瓣按钮打回转圈")

    // 路径 2：作废来源触发 resetDoubanDiscussion()，但 TMDB 编号未变。
    let mismatchedOrigin = TMDBRouteOrigin(
      source: "douban", mediaID: "26359270", sourceType: "电视剧",
      tmdbID: 99999, tmdbType: "tv", tmdbSeason: nil)
    viewModel.setTMDBRouteOrigin(mismatchedOrigin)
    viewModel.applyFullDetail(refreshedSameTMDB)
    XCTAssertEqual(
      viewModel.doubanJumpButtonState, .unavailable,
      "作废来源后 TMDB 编号未变，剧集行不会重报，豆瓣按钮必须继续保持不可用而非无限转圈")
  }

  /// 首次解析失败：按钮从转圈变成不可用（灰掉），不会一直转。
  func testDoubanJumpButtonBecomesUnavailableAfterFailure() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .failure(URLError(.notConnectedToInternet))
    lookups.recognitionResult = .failure(URLError(.timedOut))
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("解析失败") { viewModel.doubanJumpButtonState == .unavailable }
  }

  /// 确认没有豆瓣条目时，顶部按钮要变成不可用，不能一直转圈。
  func testDoubanJumpButtonBecomesUnavailableWhenNoEntryFound() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success(nil)
    lookups.recognitionResult = .success(nil)
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("确认没有条目") { viewModel.doubanJumpButtonState == .unavailable }
    XCTAssertFalse(viewModel.isResolvingDoubanSource)
  }

  /// 点失败卡上的重试：重新解析期间区块保持显示、状态卡是加载中，焦点不会掉出去。
  func testRetryingFailedResolutionKeepsSectionLoading() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .failure(URLError(.notConnectedToInternet))
    lookups.recognitionResult = .failure(URLError(.timedOut))
    let movie = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影",
      year: "1994"
    )
    let viewModel = makeViewModel(detail: movie, lookups: lookups)

    viewModel.applyFullDetail(movie)
    try await waitUntil("解析失败") { viewModel.doubanRowState(for: .comment) == .failed }

    lookups.imdbResult = .success("1292052")
    lookups.delay = .milliseconds(200)
    viewModel.retryDoubanDiscussion()

    XCTAssertTrue(viewModel.hasDoubanComments, "重试期间区块不能消失")
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .loading)

    try await waitUntil("重试成功") { viewModel.doubanRowState(for: .comment) == .ready }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
  }

  /// 换季时开关关着、之后才打开：已有条目的季和当前季不一致时要重新解析。
  func testEnablingTogglesAfterSeasonChangeReResolves() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    setDoubanFeatureToggles(comments: false, recommendations: false)
    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1, "开关关着时不解析")

    setDoubanFeatureToggles(comments: true, recommendations: true)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("按第 2 季重新解析") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["26359270", "26853828"]
    }
  }

  /// 当前分类是影评、短评开关关着时换了季：重新打开开关并激活页面后要按影评补拉，
  /// 不能只拉短评把影评留在 idle（视图会一直显示「正在加载影评…」且没有重试入口）。
  func testReenabledCommentsLoadsCurrentReviewKind() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    // 第 1 季短评为空、影评 1 条：进页面后自动改看影评。
    DoubanResolutionStubURLProtocol.commentIDs = []
    DoubanResolutionStubURLProtocol.reviewIDs = ["r1"]
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("自动改看影评") {
      viewModel.doubanDiscussionKind == .review
        && viewModel.doubanReviewsPaginator.items.count == 1
    }

    // 关掉短评开关后换季：解析成功会清空「已请求分类」，影评不会被补发。
    setDoubanFeatureToggles(comments: false, recommendations: true)
    DoubanResolutionStubURLProtocol.commentIDs = ["c9"]
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季解析完成") {
      !viewModel.isResolvingDoubanSource && lookups.recognitionCalls.count == 1
    }

    setDoubanFeatureToggles(comments: true, recommendations: true)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("按影评补拉第 2 季") {
      DoubanResolutionStubURLProtocol.reviewCalls.contains { $0.doubanID == "26853828" }
    }
    XCTAssertEqual(viewModel.doubanDiscussionKind, .review)
    XCTAssertNotEqual(viewModel.doubanRowState(for: .review), .idle)
  }

  // MARK: - 晚到的设置与翻页

  /// 后端版本号还没到时先记下剧集行报的季，版本一到就按这一季解析。
  func testSeasonReportedBeforeVersionArrivesResolvesAfterVersionLoads() async throws {
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: nil)
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    viewModel.doubanSeasonDidChange(1)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(lookups.imdbCalls.isEmpty, "版本没到时不能发请求")

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.1")
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("版本到后按第 1 季解析") {
      viewModel.doubanCommentsPaginator.items.count == 1
    }
    XCTAssertEqual(lookups.imdbCalls, ["tt4574334"])
  }

  /// 推荐货架翻第二页时仍用第一页那一条目，不接新季的推荐。
  func testRecommendationsPageTwoKeepsFirstSeasonSource() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    lookups.recognitionResult = .success("26853828")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("首屏") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季短评") {
      DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID) == ["26359270", "26853828"]
    }

    await viewModel.doubanRecommendPaginator.loadMore(
      viewModel.doubanRecommendPaginator.items.last?.id)
    try await waitUntil("推荐第二页") {
      viewModel.doubanRecommendPaginator.items.count == 4
    }
    let recommendCalls = DoubanResolutionStubURLProtocol.recommendCalls
    XCTAssertEqual(recommendCalls.map(\.doubanID), ["26359270", "26359270"])
    XCTAssertEqual(recommendCalls.map(\.page), [1, 2])
  }

  /// 主标题只命中临界年份时不能立刻返回，要等别名查询有没有同年条目。
  func testRecognizeDoubanIDPrefersExactYearAcrossAliasQueries() async throws {
    DoubanResolutionStubURLProtocol.searchBodiesByQuery = [
      "归途": DoubanSearchStub.body([("归途", "电影", "2023", "111")]),
      "Return": DoubanSearchStub.body([("Return", "电影", "2024", "222")]),
    ]

    let doubanID = try await service.recognizeDoubanID(
      title: "归途", aliases: ["Return"], year: "2024", type: "电影", season: nil)

    XCTAssertEqual(doubanID, "222")
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.searchCalls.map(\.title), ["归途", "Return"])
  }

  // MARK: - 名称识别请求

  /// 名称识别把片名、年份和季号拼进查询词，并锁定豆瓣来源。
  func testRecognizeDoubanIDBuildsSeasonAwareDoubanQuery() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "26853828", type: "电视剧", title: "怪奇物语 第二季")

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2016", type: "电视剧", season: 2)

    XCTAssertEqual(doubanID, "26853828")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.count, 1)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.first?.title, "怪奇物语 2016 第2季")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.first?.mediaSource, "douban")
  }

  /// 后端识别筛掉了豆瓣「片名2」式的分季条目：改用搜索拿候选，按已知片名加季号挑出第 2 季，
  /// 第一季条目不能拿来凑数。
  func testRecognizeDoubanIDFindsNumberedSeasonThroughSearch() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("胜者即是正义", "电视剧", "2012", "10463953"),
      ("胜者即是正义2", "电视剧", "2013", "23997724"),
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "胜者即是正义", aliases: ["リーガル・ハイ"], year: "2013", type: "电视剧", season: 2)

    XCTAssertEqual(doubanID, "23997724")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.count, 1)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.searchCalls.first?.title, "胜者即是正义")
  }

  /// 电影不拆「片名2」：续集「战狼2」不能当成「战狼」。
  func testRecognizeDoubanIDRejectsMovieSequel() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("战狼2", "电影", "2016", "26363254")
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "战狼", year: "2015", type: "电影", season: nil)

    XCTAssertNil(doubanID)
  }

  /// 第一季请求不能接受「片名2」；只有第二季条目时不凑数。
  func testRecognizeDoubanIDRejectsNumberedSeasonForFirstSeason() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("胜者即是正义2", "电视剧", "2013", "23997724")
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "胜者即是正义", year: "2012", type: "电视剧", season: 1)

    XCTAssertNil(doubanID)
  }

  /// TMDB 别名里同时收录「胜者即是正义」和「胜者即是正义2」：找第 1 季时，后端识别和搜索都只给出
  /// 「胜者即是正义2」（2013，和第一季只差一年）。它和别名完全相同，也要认出是第 2 季、拒绝，不能拿第二季的评论凑数。
  func testRecognizeDoubanIDFirstSeasonRejectsSecondSeasonEvenWhenItIsAnAlias() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "23997724", type: "电视剧", title: "胜者即是正义2", year: "2013")
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("胜者即是正义2", "电视剧", "2013", "23997724")
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "胜者即是正义", aliases: ["胜者即是正义2"], year: "2012", type: "电视剧", season: 1)

    XCTAssertNil(doubanID)
  }

  /// 标点写法不同（TMDB「99.9 -刑事专业律师-」、豆瓣「99.9：刑事专业律师 第一季」）也能对上。
  func testRecognizeDoubanIDMatchesTitleIgnoringPunctuation() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("99.9：刑事专业律师 第一季", "电视剧", "2016", "26838327"),
      ("99.9：刑事专业律师 第二季", "电视剧", "2018", "27077231"),
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "99.9 -刑事专业律师-", year: "2016", type: "电视剧", season: 1)

    XCTAssertEqual(doubanID, "26838327")
  }

  /// 第 2 季取不到季首播年时不带年份，只带季号。
  func testRecognizeDoubanIDOmitsYearWhenSeasonYearUnknown() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "26853828", type: "电视剧", title: "怪奇物语 第二季")

    _ = try await service.recognizeDoubanID(
      title: "怪奇物语", year: nil, type: "电视剧", season: 2)

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recognizeCalls.first?.title, "怪奇物语 第2季")
  }

  /// 第一季保留整剧首播年（豆瓣第一季条目的年份就是它），用来区分同名剧。
  func testRecognizeDoubanIDKeepsShowYearForFirstSeason() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "26359270", type: "电视剧", title: "怪奇物语")

    _ = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2016", type: "电视剧", season: 1)

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recognizeCalls.first?.title, "怪奇物语 2016 第1季")
  }

  /// 电影没有季号：走搜索接口拿候选，按已知类型和年份挑选同名不同年的另一部。
  func testRecognizeDoubanIDMatchesMovieByYearThroughSearch() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("同名电影", "电影", "1980", "999"),
      ("肖申克的救赎", "电影", "1994", "1292052"),
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "肖申克的救赎", year: "1994", type: "电影", season: nil)

    XCTAssertEqual(doubanID, "1292052")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.searchCalls.first?.title, "肖申克的救赎")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.searchCalls.first?.mediaSource, "douban")
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recognizeCalls.isEmpty)
  }

  /// 后端豆瓣搜索是包含匹配：同年但片名只是被包含的另一部作品不能被选中。
  func testRecognizeDoubanIDRejectsContainedTitleWithSameYear() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("归途之夜", "电影", "1994", "111"),
      ("归途", "电影", "1994", "222"),
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "归途", year: "1994", type: "电影", season: nil)

    XCTAssertEqual(doubanID, "222")
  }

  /// 只用原名/别名收录的条目：主标题查空后按别名再查一次才拿到。
  func testRecognizeDoubanIDQueriesAliasWhenMainTitleMisses() async throws {
    DoubanResolutionStubURLProtocol.searchBodiesByQuery = [
      "肖申克的救赎": DoubanSearchStub.body([]),
      "The Shawshank Redemption": DoubanSearchStub.body([
        ("The Shawshank Redemption", "电影", "1994", "1292052")
      ]),
    ]

    let doubanID = try await service.recognizeDoubanID(
      title: "肖申克的救赎", aliases: ["The Shawshank Redemption"], year: "1994",
      type: "电影", season: nil)

    XCTAssertEqual(doubanID, "1292052")
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.searchCalls.map(\.title),
      ["肖申克的救赎", "The Shawshank Redemption"])
  }

  /// 候选没有类型时不能当成匹配。
  func testRecognizeDoubanIDRejectsCandidateWithoutType() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("肖申克的救赎", nil, "1994", "333"),
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "肖申克的救赎", year: "1994", type: "电影", season: nil)

    XCTAssertNil(doubanID)
  }

  /// 特别篇（第 0 季）没有可靠的豆瓣对应关系：不查询，直接说明没找到，而不是拿第一季凑数。
  func testSpecialsSeasonSkipsResolution() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("26359270")
    let detail = MediaInfo(
      tmdb_id: 66732,
      imdb_id: "tt4574334",
      source: "themoviedb",
      title: "怪奇物语",
      type: "电视剧",
      year: "2016",
      season: 0
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .unmatched)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  /// 电影的候选类型不符或年份都对不上时不凑数。
  func testRecognizeDoubanIDRejectsMismatchedMovieSearchCandidates() async throws {
    DoubanResolutionStubURLProtocol.searchBody = DoubanSearchStub.body([
      ("另一部剧", "电视剧", "1994", "111"),
      ("肖申克的救赎", "电影", "2010", "222"),
    ])

    let doubanID = try await service.recognizeDoubanID(
      title: "肖申克的救赎", year: "1994", type: "电影", season: nil)

    XCTAssertNil(doubanID)
  }

  /// 带季号识别返回了别的作品（片名对不上）时不用它。
  func testRecognizeDoubanIDRejectsDifferentTitleFromRecognition() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "999", type: "电视剧", title: "另一部剧 第二季")

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2016", type: "电视剧", season: 2)

    XCTAssertNil(doubanID)
  }

  /// 识别结果类型与详情页不一致（同名电影/剧集）时不用它。
  func testRecognizeDoubanIDRejectsTypeMismatch() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "1292052", type: "电影", title: "肖申克的救赎")

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2016", type: "电视剧", season: 1)

    XCTAssertNil(doubanID)
  }

  /// 识别回包标题写明的季和请求的不是同一季：去掉季后缀的片名虽然一致，也不能采信。
  func testRecognizeDoubanIDRejectsDifferentSeasonFromRecognition() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "11111111", type: "电视剧", title: "怪奇物语 第1季", year: "2017", season: 1)

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2017", type: "电视剧", season: 2)

    XCTAssertNil(doubanID)
  }

  /// 标题写的是这一季、但 `media_info.season` 明确是另一季：冲突回包不能采信。
  func testRecognizeDoubanIDRejectsConflictingSeasonField() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "11111111", type: "电视剧", title: "怪奇物语 第2季", year: "2017", season: 1)

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2017", type: "电视剧", season: 2)

    XCTAssertNil(doubanID)
  }

  /// 识别没结果时走搜索兜底：候选标题写第 2 季、`season` 字段却是第 1 季，同样不采信（和识别入口同一个检查）。
  func testSearchDoubanIDRejectsConflictingSeasonField() async throws {
    DoubanResolutionStubURLProtocol.searchBody = Data(
      #"""
      {"success":true,"data":[{"id":"11111111","douban_id":"11111111","title":"怪奇物语 第2季","type":"电视剧",
       "year":"2017","season":1,"media_source":"douban","media_id":"11111111"}]}
      """#.utf8)

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2017", type: "电视剧", season: 2)

    XCTAssertNil(doubanID)
  }

  /// 搜索词去掉写明的季号：后端会给搜到的电视剧全部补上搜索词里的「第N季」，带季号搜会让片名里的季号失真。
  /// 别名去掉季号后和片名相同时只搜一次。
  func testSearchDoubanIDDropsSeasonSuffixFromQueries() async throws {
    _ = try await service.recognizeDoubanID(
      title: "胜者即是正义", aliases: ["胜者即是正义 第一季", "Legal High Season 2"], year: "2012",
      type: "电视剧", season: 1)

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.searchCalls.map(\.title), ["胜者即是正义", "Legal High"])
  }

  /// TMDB 原名真有季号后再跟年份的写法（TMDB 259602「毛骗 第二季 (2011)」，只有第 2、3 季）：
  /// 先去年份才去得掉季号；比对候选也用去掉年份的片名，搜到的「毛骗 第二季」要能选中。
  func testSearchDoubanIDDropsSeasonSuffixFollowedByYear() async throws {
    DoubanResolutionStubURLProtocol.searchBody = Data(
      #"""
      {"success":true,"data":[{"id":"6082561","douban_id":"6082561","title":"毛骗 第二季","type":"电视剧",
       "year":"2011","season":2,"media_source":"douban","media_id":"6082561"}]}
      """#.utf8)

    let doubanID = try await service.recognizeDoubanID(
      title: "毛骗 第二季 (2011)", year: "2011", type: "电视剧", season: 2)

    XCTAssertEqual(DoubanResolutionStubURLProtocol.searchCalls.map(\.title), ["毛骗"])
    XCTAssertEqual(doubanID, "6082561")
  }

  /// 同一季的识别回包仍然可用。
  func testRecognizeDoubanIDAcceptsMatchingSeasonFromRecognition() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "22222222", type: "电视剧", title: "怪奇物语 第2季", year: "2017", season: 2)

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2017", type: "电视剧", season: 2)

    XCTAssertEqual(doubanID, "22222222")
  }

  // MARK: - 设置开关

  /// 两个开关都关：连豆瓣条目都不解析，不发 IMDb、识别或评论/推荐请求。
  func testBothFeatureTogglesOffSkipResolutionEntirely() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertFalse(viewModel.hasDoubanComments)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recommendCalls.isEmpty)
  }

  /// 只关评论：推荐照常加载，评论不发请求。
  func testCommentsDisabledStillLoadsRecommendations() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("豆瓣推荐") { viewModel.doubanRecommendPaginator.items.count == 2 }

    XCTAssertFalse(viewModel.hasDoubanComments)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "1292052" })
  }

  /// 只关推荐：评论照常加载，推荐不发请求。
  func testRecommendationsDisabledStillLoadsComments() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertFalse(viewModel.hasDoubanRecommendations)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recommendCalls.isEmpty)
  }

  /// 非 TMDB 来源的详情页保持原样：不加豆瓣推荐行和豆瓣跳转，标题也不改。
  /// 即使这条豆瓣条目带着 TMDB 编号，页面主来源仍是豆瓣，「推荐」行本来就可能取豆瓣推荐。
  func testNonTMDBDetailPageKeepsOriginalRows() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 129,
      douban_id: "1292052",
      source: "douban",
      title: "肖申克的救赎",
      type: "电影"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertFalse(viewModel.hasDoubanRecommendations)
    XCTAssertNil(viewModel.doubanJumpTarget)
    XCTAssertEqual(viewModel.recommendationsShelfTitle, "推荐")
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
  }

  /// 默认打开时，评论和推荐都按同一份解析结果请求：评论用 start 分页，推荐用 page 分页。
  func testBothFeaturesLoadFromResolvedDoubanSource() async throws {
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278,
      imdb_id: "tt0111161",
      source: "themoviedb",
      title: "肖申克的救赎",
      type: "电影"
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("评论和推荐都到") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "1292052")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.first?.doubanID, "1292052")
    XCTAssertEqual(viewModel.recommendationsShelfTitle, "TMDB推荐")
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.first?.typeName, "电影")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.first?.page, 1)
  }

  private func setDoubanFeatureToggles(comments: Bool, recommendations: Bool) {
    service.accountData.setBool(comments, for: .doubanComments)
    service.accountData.setBool(recommendations, for: .doubanRecommendations)
  }

  // MARK: - 来源条目（豆瓣 / Bangumi / AniList 卡片）

  /// 两个豆瓣开关都关：从豆瓣卡片进来的页面仍直接用来源条目，显示短评、影评、推荐和「豆瓣」按钮。
  func testRouteDoubanSourceShowsContentAndButtonWithTogglesOff() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "肖申克的救赎", type: "电影")
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: routeOrigin())

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评和推荐") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }

    XCTAssertTrue(viewModel.hasDoubanDiscussionSource)
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .ready)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.first?.doubanID, "1292052")
  }

  /// 来源条目的完整详情自带别的豆瓣 ID 时，以来源条目为准，跳过「详情自带」这一步。
  func testRouteDoubanSourceOverridesDetailDoubanID() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278, douban_id: "1111111", source: "themoviedb",
      title: "肖申克的救赎", type: "电影")
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: routeOrigin(mediaID: "2222222"))

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "2222222")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["2222222"])
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 豆瓣请求用来源类型：来源是电视剧、TMDB 目标是电影时仍按「电视剧」请求。
  func testRouteDoubanSourceUsesSourceTypeForRequests() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "肖申克的救赎", type: "电影")
    let origin = routeOrigin(mediaID: "3333333", sourceType: "tv", tmdbType: "movie")
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "3333333")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.typeName, "电视剧")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.first?.typeName, "电视剧")
  }

  /// 开关关着切到别的季：不反向识别，不换条目，已显示的来源内容保留。
  func testRouteDoubanSeasonChangeWithTogglesOffKeepsSourceContent() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评和推荐") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)
  }

  /// 来源页切到详情自带条目的另一季、两个开关都关着：详情 ID 不能把已在屏幕上的来源内容换掉。
  func testDetailDoubanIDCannotReplaceRouteContentWhenTogglesOff() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2,
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: origin, routeMedia: routeMedia)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    XCTAssertEqual(viewModel.doubanChipTitle(for: .comment), "第1季 短评 1")

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(200))

    XCTAssertEqual(
      viewModel.doubanChipTitle(for: .comment), "第1季 短评 1",
      "没有消费者的详情条目不能替换来源内容")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
  }

  /// 推荐首屏失败后切到详情自带条目的另一季：不能为了重试推荐把已显示的来源短评换掉。
  func testFailedRecommendationDoesNotReplaceVisibleRouteComments() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    DoubanResolutionStubURLProtocol.failRecommend = true
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2,
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: origin, routeMedia: routeMedia)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评和推荐失败") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.hasError
        && !viewModel.hasDoubanRecommendations
    }
    XCTAssertTrue(viewModel.hasDoubanComments)

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(200))

    XCTAssertEqual(viewModel.doubanChipTitle(for: .comment), "第1季 短评 1")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052"])
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recommendCalls.count, 1,
      "推荐重试不能替掉当前短评来源")

    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("重新激活后重试推荐") {
      DoubanResolutionStubURLProtocol.recommendCalls.count == 2
    }
    XCTAssertEqual(viewModel.doubanChipTitle(for: .comment), "第1季 短评 1")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
  }

  /// 来源短评加载失败、失败卡还在屏幕上：切到详情自带豆瓣条目的季，不能为了推荐重试把可重试的失败卡换掉。
  func testRouteCommentFailureCardSurvivesSeasonChangeForRecommendRetry() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    DoubanResolutionStubURLProtocol.failRecommend = true
    DoubanResolutionStubURLProtocol.failInterest = true
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2,
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: origin, routeMedia: routeMedia)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评失败卡且推荐失败") {
      viewModel.doubanRowState(for: .comment) == .failed
        && viewModel.doubanRecommendPaginator.hasError
    }

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(200))

    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .failed, "失败卡仍在，可以重试")
    XCTAssertFalse(DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "999" })
    XCTAssertFalse(DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "999" })
  }

  /// 来源短评和影评都为空时没有内容可保护：推荐失败后切季应允许详情条目接手并重试推荐。
  func testFailedRecommendationCanRetryWhenRouteCommentsAreEmpty() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    DoubanResolutionStubURLProtocol.failRecommend = true
    DoubanResolutionStubURLProtocol.commentIDs = []
    DoubanResolutionStubURLProtocol.reviewIDs = []
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2,
      rawPayload: ["number_of_seasons": .int(2)])
    let routeMedia = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: origin, routeMedia: routeMedia)

    viewModel.applyFullDetail(detail)
    // 短评回空后会自动去拉影评：等两边都结算、区块隐藏后再切季，否则影评加载中会被来源内容保护拦住。
    try await waitUntil("来源短评影评为空且推荐失败") {
      viewModel.doubanCommentsPaginator.items.isEmpty
        && !viewModel.isDoubanDiscussionSectionVisible
        && viewModel.doubanRecommendPaginator.hasError
        && !viewModel.hasDoubanRecommendations
    }

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("推荐按详情条目重试") {
      DoubanResolutionStubURLProtocol.recommendCalls.count == 2
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.last?.doubanID, "999")
  }

  /// 只开推荐开关：从豆瓣卡片进来切季后仍不反向识别，评论保持来源条目。
  func testRouteDoubanSeasonChangeWithOnlyRecommendationsOnDoesNotResolve() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评和推荐") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
  }

  /// 没有确认季（整剧映射）时只在第 1 季直接用来源 ID；切到第 2 季按新季识别，切回第 1 季不再识别。
  func testRouteDoubanWithoutConfirmedSeasonOnlyUsesSeasonOne() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: nil)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")

    DoubanResolutionStubURLProtocol.commentIDs = ["season2"]
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季识别结果") {
      viewModel.doubanCommentsPaginator.items.first?.body == "短评 season2"
    }
    XCTAssertEqual(lookups.recognitionCalls.count, 1)
    XCTAssertEqual(lookups.recognitionCalls.first?.season, 2)
    XCTAssertEqual(
      viewModel.doubanJumpTarget?.douban_id, "1292052",
      "来源页的「豆瓣」按钮固定指向卡片条目")

    viewModel.doubanSeasonDidChange(1)
    XCTAssertEqual(lookups.recognitionCalls.count, 1, "切回来源季不应再识别")
    try await waitUntil("切回来源季后恢复来源短评") {
      viewModel.doubanCommentsPaginator.items.first?.body == "短评 c1"
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052", "2222222"])
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
  }

  /// 切到别的季没查到、又切回来源季：同一条来源内容已经显示，不应清空重拉。
  func testReturningToSourceSeasonKeepsAlreadyLoadedComments() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success(nil)
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季识别完成") { lookups.recognitionCalls.count == 1 }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1, "没查到时应保留来源内容")

    viewModel.doubanSeasonDidChange(1)
    try await Task.sleep(for: .milliseconds(200))

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.interestCalls.count, 1,
      "同一条来源内容不应重新拉取")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertTrue(viewModel.hasDoubanComments)
  }

  /// 确认季是第 1 季时，切到第 2 季会按新季识别；切回第 1 季直接用来源 ID，不再发识别请求。
  func testRouteDoubanSeasonChangeReResolvesThenReturnsToSource() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    DoubanResolutionStubURLProtocol.commentIDs = ["season2"]
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季识别结果") {
      viewModel.doubanCommentsPaginator.items.first?.body == "短评 season2"
    }
    XCTAssertEqual(lookups.recognitionCalls.count, 1)

    viewModel.doubanSeasonDidChange(1)
    XCTAssertEqual(lookups.recognitionCalls.count, 1, "切回来源季不应再识别")
    try await waitUntil("切回来源季后恢复来源短评") {
      viewModel.doubanCommentsPaginator.items.first?.body == "短评 c1"
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["1292052", "2222222"])
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
  }

  /// 预载命中、第一次应用完整详情时编号就不一致：来源作废，按钮撤掉，分页器清空。
  func testFirstFullDetailMismatchInvalidatesRouteOrigin() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let fullDetail = MediaInfo(
      tmdb_id: 279, source: "themoviedb", title: "另一部电影", type: "电影")
    let origin = routeOrigin(
      source: "bangumi", mediaID: "456", sourceType: "movie", tmdbID: 278, tmdbType: "movie")
    let viewModel = makeViewModel(detail: fullDetail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(fullDetail)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertNil(viewModel.sourceJumpTarget)
    XCTAssertNil(viewModel.doubanJumpTarget)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .hidden)
    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
    XCTAssertTrue(viewModel.sourceRecommendPaginator.items.isEmpty)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 同一个 TMDB 编号的电影和剧集算不同条目，不能复用来源信息。
  func testSameTMDBIDWithDifferentTypeInvalidatesRouteOrigin() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let fullDetail = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "同一编号的剧", type: "电视剧")
    let origin = routeOrigin(tmdbID: 278, tmdbType: "movie")
    let viewModel = makeViewModel(detail: fullDetail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(fullDetail)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertNil(viewModel.sourceJumpTarget)
    XCTAssertEqual(viewModel.doubanJumpButtonState, .hidden)
  }

  /// 完整详情不是 TMDB 来源时，即使 TMDB 编号相同也撤掉来源，不能只隐藏货架却留下按钮/请求。
  func testNonTMDBFullDetailInvalidatesRouteOrigin() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let fullDetail = MediaInfo(
      tmdb_id: 278, source: "douban", title: "同名电影", type: "电影")
    let origin = routeOrigin(
      source: "bangumi", mediaID: "456", sourceType: "movie", tmdbID: 278, tmdbType: "movie")
    let viewModel = makeViewModel(
      detail: fullDetail, lookups: FakeDoubanLookups(), origin: origin)

    viewModel.applyFullDetail(fullDetail)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertNil(viewModel.sourceJumpTarget)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.sourceRecommendCalls.isEmpty)
  }

  /// 完整详情的来源是 TMDB 的常见写法时，不能把合法来源误作废。
  func testTMDBDetailSourceVariantsKeepRouteOrigin() {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    for source in ["themoviedb", "tmdb", " TheMovieDB "] {
      let detail = MediaInfo(
        tmdb_id: 278, source: source, title: "同名电影", type: "电影")
      let origin = routeOrigin(
        source: "bangumi", mediaID: "456", sourceType: "movie", tmdbID: 278,
        tmdbType: "movie")
      let viewModel = makeViewModel(
        detail: detail, lookups: FakeDoubanLookups(), origin: origin)

      viewModel.applyFullDetail(detail)

      XCTAssertNotNil(viewModel.tmdbRouteOrigin, source)
      XCTAssertNotNil(viewModel.sourceJumpTarget, source)
    }
  }

  /// 来源推荐/来源按钮只在 TMDB 详情页生效；非 TMDB 页即使带着来源也不能发请求或显示按钮。
  func testSourceRecommendationsRequireTMDBDetailPage() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let detail = MediaInfo(
      tmdb_id: 278, source: "douban", title: "同名电影", type: "电影")
    let viewModel = makeViewModel(detail: detail, lookups: FakeDoubanLookups())
    viewModel.applyFullDetail(detail)
    viewModel.setTMDBRouteOrigin(
      routeOrigin(
        source: "bangumi", mediaID: "456", sourceType: "movie", tmdbID: 278,
        tmdbType: "movie"))

    viewModel.loadSourceRecommendationsIfNeeded()
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertNil(viewModel.sourceJumpTarget)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.sourceRecommendCalls.isEmpty)
  }

  /// 来源按钮和推荐路径共用正整数校验：带符号或零的来源 ID 不显示按钮。
  func testSourceJumpTargetRejectsNonCanonicalNumericID() {
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧")
    let viewModel = makeViewModel(
      detail: detail, lookups: FakeDoubanLookups(),
      origin: routeOrigin(
        source: "bangumi", mediaID: "+123", sourceType: "tv", tmdbID: 100, tmdbType: "tv"))

    XCTAssertNil(viewModel.sourceJumpTarget)
  }

  /// 作废后才到的旧解析结果被丢弃，不会给新条目挂上来源内容。
  func testStaleRouteResolutionAfterInvalidationIsDropped() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.imdbResult = .success("1292052")
    let detail = MediaInfo(
      tmdb_id: 278, imdb_id: "tt0111161", source: "themoviedb",
      title: "肖申克的救赎", type: "电影")
    let origin = routeOrigin(
      source: "bangumi", mediaID: "456", sourceType: "movie", tmdbID: 278, tmdbType: "movie")
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)
    var didReplaceDetail = false
    lookups.onIMDbCall = {
      guard !didReplaceDetail else { return }
      didReplaceDetail = true
      // 换条目时把反向识别也关掉，避免新页面再起一轮解析干扰断言。
      self.setDoubanFeatureToggles(comments: false, recommendations: false)
      viewModel.applyFullDetail(
        MediaInfo(tmdb_id: 279, source: "themoviedb", title: "另一部电影", type: "电影"))
    }

    viewModel.applyFullDetail(detail)
    try await waitUntil("旧识别已返回") { didReplaceDetail }
    try await Task.sleep(for: .milliseconds(200))

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
    XCTAssertNil(viewModel.doubanJumpTarget)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  /// Bangumi / AniList 卡片：推荐行、来源按钮和请求路径都按来源条目走，不受豆瓣开关控制。
  func testSourceRecommendationsAndJumpButtonFollowRouteOrigin() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let cases: [(source: String, id: String, title: String, pathPrefix: String)] = [
      ("bangumi", "456", "Bangumi推荐", "/api/v1/bangumi/recommend/456"),
      ("anilist", "789", "AniList推荐", "/api/v1/anilist/recommend/789"),
    ]
    for item in cases {
      let lookups = FakeDoubanLookups()
      let detail = MediaInfo(
        tmdb_id: 500, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
      let origin = routeOrigin(
        source: item.source, mediaID: item.id, sourceType: "tv", tmdbID: 500,
        tmdbType: "tv", tmdbSeason: 1)
      let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

      viewModel.applyFullDetail(detail)
      try await waitUntil("\(item.source) 推荐") {
        viewModel.sourceRecommendPaginator.items.count == 2
      }

      XCTAssertEqual(viewModel.sourceRecommendationsShelfTitle, item.title)
      XCTAssertTrue(viewModel.hasSourceRecommendations)
      XCTAssertEqual(viewModel.sourceJumpButtonTitle, item.source == "bangumi" ? "Bangumi" : "AniList")
      XCTAssertEqual(viewModel.sourceJumpTarget?.identity?.source, item.source)
      XCTAssertEqual(viewModel.sourceJumpTarget?.media_id, item.id)
      XCTAssertEqual(
        DoubanResolutionStubURLProtocol.sourceRecommendCalls.last?.path, item.pathPrefix)
      XCTAssertEqual(DoubanResolutionStubURLProtocol.sourceRecommendCalls.last?.page, 1)
      XCTAssertFalse(viewModel.hasDoubanComments)
    }
  }

  /// 从豆瓣卡片进来时没有来源推荐行和 Bangumi/AniList 按钮；豆瓣推荐仍按来源显示。
  func testDoubanRouteDoesNotShowSourceRecommendationsOrSourceJumpButton() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "肖申克的救赎", type: "电影")
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: routeOrigin())

    viewModel.applyFullDetail(detail)
    try await waitUntil("豆瓣推荐") { viewModel.doubanRecommendPaginator.items.count == 2 }

    XCTAssertNil(viewModel.sourceRecommendationsShelfTitle)
    XCTAssertFalse(viewModel.hasSourceRecommendations)
    XCTAssertNil(viewModel.sourceJumpButtonTitle)
    XCTAssertNil(viewModel.sourceJumpTarget)
    XCTAssertTrue(viewModel.sourceRecommendPaginator.items.isEmpty)
  }

  /// 两张来源卡片共用一个预载任务时，页面按各自入栈目标里的来源显示，不读预载任务的 partialMedia。
  func testSharedPreloadTaskKeepsEachRouteOrigin() {
    let sharedTarget = MediaInfo(
      tmdb_id: 500, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let preloadTask = MediaPreloadTask(partialMedia: sharedTarget, apiService: service)
    let bangumiViewModel = makeViewModel(
      detail: sharedTarget,
      lookups: FakeDoubanLookups(),
      origin: routeOrigin(
        source: "bangumi", mediaID: "456", sourceType: "tv", tmdbID: 500,
        tmdbType: "tv", tmdbSeason: 1))
    let anilistViewModel = makeViewModel(
      detail: sharedTarget,
      lookups: FakeDoubanLookups(),
      origin: routeOrigin(
        source: "anilist", mediaID: "789", sourceType: "tv", tmdbID: 500,
        tmdbType: "tv", tmdbSeason: 1))
    bangumiViewModel.preloadTask = preloadTask
    anilistViewModel.preloadTask = preloadTask

    XCTAssertEqual(bangumiViewModel.sourceJumpButtonTitle, "Bangumi")
    XCTAssertEqual(bangumiViewModel.sourceJumpTarget?.bangumi_id, 456)
    XCTAssertEqual(anilistViewModel.sourceJumpButtonTitle, "AniList")
    XCTAssertEqual(anilistViewModel.sourceJumpTarget?.anilist_id, 789)
  }

  /// 短评开关关着时 S1 → S2 → S1，再打开短评开关：仍按 S1 的来源条目处理，不按 S2 识别。
  func testRouteDoubanReturnsToSourceSeasonBeforeTogglesTurnOn() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }
    viewModel.doubanSeasonDidChange(2)
    viewModel.doubanSeasonDidChange(1)

    setDoubanFeatureToggles(comments: true, recommendations: false)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)
  }

  /// 页面打开期间关掉短评开关：在途反向识别作废，但已经显示的来源内容保留。
  func testTurningCommentsOffKeepsDisplayedRouteContent() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "肖申克的救赎", type: "电影")
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: routeOrigin())

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    setDoubanFeatureToggles(comments: false, recommendations: false)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertTrue(viewModel.hasDoubanComments)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)
  }

  /// 在 S2 反向识别成功后，豆瓣推荐第 2 页仍请求 S1 的来源条目；推荐开关关着时行也不消失。
  func testRouteDoubanRecommendationPaginationStaysOnSourceEntry() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源推荐第一页") {
      viewModel.doubanRecommendPaginator.items.count == 2
    }

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第 2 季识别结果") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "2222222" }
    }
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertTrue(viewModel.hasDoubanRecommendations, "固定条目来自来源时不看推荐开关")

    let lastID = try XCTUnwrap(viewModel.doubanRecommendPaginator.items.last?.id)
    await viewModel.doubanRecommendPaginator.loadMore(lastID)
    try await waitUntil("推荐第二页") {
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.page == 2 }
    }

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recommendCalls.last?.doubanID, "1292052",
      "第二页仍属于第一次固定下来的来源条目")
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
  }

  /// 后续 apply 在同一个 TMDB 编号上发生电影/剧集翻转时，来源作废后要重新走普通解析。
  func testLaterFullDetailTypeFlipInvalidatesRouteAndResolvesNormally() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("1111111")
    let movie = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "测试电影", type: "电影")
    let origin = routeOrigin(mediaID: "1292052", sourceType: "movie", tmdbID: 278, tmdbType: "movie")
    let viewModel = makeViewModel(detail: movie, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(movie)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    let tv = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "同一编号的剧", type: "电视剧", season: 1)
    viewModel.applyFullDetail(tv)
    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("作废后按普通页识别") {
      viewModel.doubanJumpTarget?.douban_id == "1111111"
    }

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertNil(viewModel.sourceJumpTarget)
    XCTAssertEqual(lookups.recognitionCalls.count, 1)
  }

  /// 普通 TMDB 页共用一个预载任务时，不读任务里另一张卡片的来源季。
  func testNormalPageDoesNotReadSharedPreloadTaskSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("1111111")
    let sharedTarget = MediaInfo(
      tmdb_id: 500, source: "themoviedb", title: "测试剧", type: "电视剧")
    var taskTarget = sharedTarget
    taskTarget.tmdbRouteOrigin = routeOrigin(
      mediaID: "111", sourceType: "tv", tmdbID: 500, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let preloadTask = MediaPreloadTask(partialMedia: taskTarget, apiService: service)
    let viewModel = makeViewModel(detail: sharedTarget, lookups: lookups, origin: nil)
    viewModel.preloadTask = preloadTask

    viewModel.applyFullDetail(sharedTarget)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(lookups.recognitionCalls.isEmpty, "普通页没有季时不能借用预载任务的来源季")

    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("按第一季识别") {
      viewModel.doubanJumpTarget?.douban_id == "1111111"
    }
    XCTAssertEqual(lookups.recognitionCalls.first?.season, 1)
  }

  /// 整剧映射只有来源季、没有确认 TMDB 季时，不拿来源季选季，也不显示来源内容。
  func testWholeSeriesMappingWithSourceSeasonTwoDoesNotSelectOrUseIt() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
    XCTAssertEqual(
      viewModel.doubanJumpTarget?.douban_id, "123",
      "来源页的按钮固定指向卡片条目，但不显示来源内容")

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.recommendCalls.isEmpty)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 短评关、推荐开时切到第二季，重新激活详情不能绕过开关去反向识别。
  func testReactivationWithCommentsOffDoesNotReverseRecognizeSeason() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv",
      tmdbSeason: 1, sourceSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评和推荐") {
      viewModel.doubanCommentsPaginator.items.count == 1
        && viewModel.doubanRecommendPaginator.items.count == 2
    }

    viewModel.doubanSeasonDidChange(2)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
    XCTAssertEqual(viewModel.doubanCommentsPaginator.items.count, 1)
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.count, 1)
  }

  /// 第二季识别在途时关掉短评会取消；重新打开短评并激活详情后应重新识别，而不是停在上一季。
  func testReenablingCommentsRetriesCanceledSeasonRecognition() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    lookups.delay = .milliseconds(300)
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv",
      tmdbSeason: 1, sourceSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第二季识别开始") { lookups.recognitionCalls.count == 1 }

    setDoubanFeatureToggles(comments: false, recommendations: false)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")

    setDoubanFeatureToggles(comments: true, recommendations: false)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("重新识别第二季") { lookups.recognitionCalls.count == 2 }
    try await waitUntil("第二季结果") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "2222222" }
    }
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
  }

  /// 卡片自带 tmdb_id 的第二季：完整详情应用后后台确认到第 3 季，切到第 3 季直接使用来源。
  func testCardTMDBIDConfirmsSeasonInBackground() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("后台确认第 3 季") {
      viewModel.tmdbRouteOrigin?.tmdbSeason == 3
    }
    XCTAssertEqual(viewModel.tmdbRouteOrigin?.needsSeasonConfirmation, false)
    XCTAssertEqual(
      viewModel.doubanJumpTarget?.douban_id, "123",
      "来源页的「豆瓣」按钮固定指向卡片条目")
    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)

    viewModel.doubanSeasonDidChange(3)
    try await waitUntil("第 3 季来源内容") {
      viewModel.doubanCommentsPaginator.items.count == 1
    }
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "123")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "123")
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 确认结果到达时当前季正好是确认季：直接换成来源条目，不改选季。
  func testCardTMDBIDConfirmationAppliesWhenCurrentSeasonMatches() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("当前季直接换成来源") {
      viewModel.doubanCommentsPaginator.items.count == 1
    }

    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "123")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "123")
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 后台确认结果编号或类型对不上时不算确认。
  func testCardTMDBIDSeasonConfirmationMismatchKeepsUnconfirmed() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":999,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(250))

    XCTAssertNil(viewModel.tmdbRouteOrigin?.tmdbSeason)
    XCTAssertEqual(viewModel.tmdbRouteOrigin?.needsSeasonConfirmation, true)
  }

  /// 后台确认遇到临时失败时放开标记，页面重新激活可以再确认一次。
  func testRouteSeasonConfirmationRetriesAfterTransientFailure() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data("not-json".utf8)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 654321, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "770011", sourceType: "tv", tmdbID: 654321, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("失败后放开确认标记") {
      !viewModel.hasRequestedRouteSeasonConfirmationForTesting
    }
    XCTAssertNil(viewModel.tmdbRouteOrigin?.tmdbSeason)

    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"770011","type":"tv",
       "season":2,"tmdb_id":654321,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("重新确认到第 3 季") {
      viewModel.tmdbRouteOrigin?.tmdbSeason == 3
    }
    XCTAssertEqual(viewModel.tmdbRouteOrigin?.needsSeasonConfirmation, false)
  }

  /// 后台季确认的任务还没执行就换了服务器：不能拿新会话把旧页面的映射查询发出去。
  func testRouteSeasonConfirmationDoesNotRequestAfterSessionChange() async throws {
    try await checkQueuedSeasonConfirmation(switchingServer: true)
  }

  func testQueuedSeasonConfirmationContinuesAfterSameAccountTokenRefresh() async throws {
    try await checkQueuedSeasonConfirmation(switchingServer: false)
  }

  private func checkQueuedSeasonConfirmation(switchingServer: Bool) async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"770011","type":"tv",
       "season":2,"tmdb_id":654321,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 654321, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "770011", sourceType: "tv", tmdbID: 654321, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    XCTAssertTrue(viewModel.hasRequestedRouteSeasonConfirmationForTesting, "确认任务已排队")
    refreshSession(switchingServer: switchingServer)

    if !switchingServer {
      try await waitUntil("换票后确认到第 3 季") { viewModel.tmdbRouteOrigin?.tmdbSeason == 3 }
      XCTAssertEqual(DoubanResolutionStubURLProtocol.mappingCallCount, 1)
      XCTAssertEqual(viewModel.tmdbRouteOrigin?.needsSeasonConfirmation, false)
      return
    }
    try await waitUntil("换服务器后结束旧确认") {
      !viewModel.hasRequestedRouteSeasonConfirmationForTesting
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.mappingCallCount, 0)
    XCTAssertNil(viewModel.tmdbRouteOrigin?.tmdbSeason)
  }

  /// 来源作废后晚到的后台确认结果被丢弃。
  func testCardTMDBIDSeasonConfirmationDroppedAfterInvalidation() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    DoubanResolutionStubURLProtocol.mappingDelay = .milliseconds(300)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    viewModel.applyFullDetail(
      MediaInfo(
        tmdb_id: 999, source: "themoviedb", title: "另一部剧", type: "电视剧"))
    try await Task.sleep(for: .milliseconds(450))

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertNil(viewModel.doubanJumpTarget)
  }

  /// 短评开着时，反查结果等于来源 ID 会标成来源条目；之后关开关内容仍保留。
  /// 反查结果即使等于来源 ID，也按反查处理，继续受开关控制。
  func testReverseLookupMatchingSourceIDStaysSwitchControlled() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: true)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("123")
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 2)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("反查命中") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "123" }
    }
    try await waitUntil("反查推荐") {
      viewModel.doubanRecommendPaginator.items.count == 2
    }

    setDoubanFeatureToggles(comments: false, recommendations: false)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertFalse(viewModel.hasDoubanComments, "反查结果不能按来源条目保留")
    XCTAssertFalse(viewModel.hasDoubanRecommendations)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "123")
  }

  /// 来源用不上当前季时，详情自带豆瓣 ID 只有明确属于当前季才采用。
  func testDetailDoubanIDUsedOnlyForItsSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("1111111")
    let detail = MediaInfo(
      tmdb_id: 456, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第二季自带豆瓣 ID") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "999" }
    }
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "123")

    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("第一季跳过不属于本季的详情 ID") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "1111111" }
    }
    XCTAssertEqual(lookups.recognitionCalls.first?.season, 1)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "123")
  }

  /// 特别篇（第 0 季）的胶囊沿用全应用的「特别篇」，不能显示成「第0季」。
  func testDoubanChipTitleLabelsSeasonZeroAsSpecials() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧",
      season: 0, rawPayload: ["number_of_seasons": .int(2)])
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv", tmdbSeason: 0)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("特别篇来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(viewModel.doubanChipTitle(for: .comment), "特别篇 短评 1")
  }

  /// 后台确认晚到时不改剧集行已经选好的季，也不把来源内容塞进当前季。
  func testLateSeasonConfirmationDoesNotChangeSelectedSeason() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    DoubanResolutionStubURLProtocol.mappingDelay = .milliseconds(300)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("后台确认完成") {
      viewModel.tmdbRouteOrigin?.tmdbSeason == 3
    }

    XCTAssertTrue(viewModel.doubanCommentsPaginator.items.isEmpty)
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "123")
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  /// 从豆瓣卡片进来的页面：「豆瓣」按钮从首屏起固定指向卡片条目，切季和反查成功都不变。
  func testSourceDoubanButtonFixedToCardFromFirstScreen() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "1292052", sourceType: "电视剧", tmdbID: 100, tmdbType: "tv",
      tmdbSeason: 1, sourceSeason: 1)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    XCTAssertEqual(viewModel.doubanJumpButtonState, .ready)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.doubanSeasonDidChange(2)
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")

    setDoubanFeatureToggles(comments: true, recommendations: false)
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("第二季反查成功") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "2222222" }
    }
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "1292052")
  }

  /// 确认结果晚到时清掉这一季的旧结论：用户切回这一季仍然能用来源条目。
  func testLateSeasonConfirmationClearsOldSeasonConclusion() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    DoubanResolutionStubURLProtocol.mappingDelay = .milliseconds(700)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success(nil)
    lookups.delay = .milliseconds(200)
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(350))
    lookups.delay = .seconds(2)
    viewModel.doubanSeasonDidChange(4)
    try await waitUntil("后台确认完成") {
      viewModel.tmdbRouteOrigin?.tmdbSeason == 3
    }
    viewModel.doubanSeasonDidChange(3)
    try await waitUntil("切回第 3 季使用来源") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "123" }
    }
  }

  /// 已确认第 3 季时，第 2 季反查到同一个豆瓣 ID 也不能冒充来源条目，仍受开关控制。
  func testConfirmedSeasonConflictReverseLookupStaysSwitchControlled() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: true)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("123")
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 2)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: 3, sourceSeason: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 2 季反查") {
      DoubanResolutionStubURLProtocol.interestCalls.contains { $0.doubanID == "123" }
    }

    setDoubanFeatureToggles(comments: false, recommendations: false)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertFalse(viewModel.hasDoubanComments, "冲突季的反查结果不能按来源条目保留")
    XCTAssertFalse(viewModel.hasDoubanRecommendations)
  }

  /// 同一季后端确认晚到：推荐从反查条目换成卡片条目，关掉推荐开关仍显示。
  func testLateSeasonConfirmationReplacesRecommendationSource() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: true)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    DoubanResolutionStubURLProtocol.mappingDelay = .milliseconds(400)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("反查推荐先加载") {
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "2222222" }
    }
    try await waitUntil("后台确认完成") {
      viewModel.tmdbRouteOrigin?.tmdbSeason == 3
    }
    try await waitUntil("推荐换成卡片条目") {
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "123" }
    }

    setDoubanFeatureToggles(comments: false, recommendations: false)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertTrue(viewModel.hasDoubanRecommendations, "已确认来源季的推荐不受开关影响")
  }

  /// 推荐先锁定了别的季的反查条目：第一次用上来源条目时替换一次，之后切季不再变。
  func testFirstRouteUseReplacesRecognitionPinnedRecommendationOnce() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: true)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("2222222")
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 1)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: 2, sourceSeason: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 1 季反查条目的推荐先加载") {
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "2222222" }
        && viewModel.doubanRecommendPaginator.items.first?.title == "推荐 2222222 1-1"
    }

    try await waitUntil("第 1 季短评") { viewModel.doubanCommentsPaginator.items.first?.body == "短评 c1" }
    DoubanResolutionStubURLProtocol.commentIDs = ["source"]
    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("切到来源季后推荐换成卡片条目") {
      viewModel.doubanCommentsPaginator.items.first?.body == "短评 source"
        && DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "123" }
        && viewModel.doubanRecommendPaginator.items.first?.title == "推荐 123 1-1"
    }

    // 再切到别的季并反查成功：推荐已经锁定卡片条目，不再换。
    viewModel.doubanSeasonDidChange(3)
    try await waitUntil("第 3 季反查完成") {
      lookups.recognitionCalls.last?.season == 3 && viewModel.doubanCommentsPaginator.items.first?.body == "短评 c1"
    }
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["2222222", "123"])
    XCTAssertEqual(viewModel.doubanRecommendPaginator.items.first?.title, "推荐 123 1-1",
      "短评切回反查结果时，推荐仍绑定来源卡片，即使两个条目都有缓存")
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recommendCalls.filter { $0.doubanID == "2222222" }.count, 1,
      "锁定来源条目后切季不再按反查条目重拉推荐")

    setDoubanFeatureToggles(comments: false, recommendations: false)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(viewModel.hasDoubanRecommendations, "锁定来源条目的推荐不受开关影响")
  }

  /// 只开推荐开关时，详情自带的当前季豆瓣 ID 也能加载推荐；短评开关只拦反查。
  func testDetailCurrentSeasonIDLoadsRecommendationsWithCommentsOff() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2)
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("详情本季 ID 加载推荐") {
      viewModel.doubanRecommendPaginator.items.count == 2
    }

    XCTAssertTrue(
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "999" })
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertFalse(viewModel.hasDoubanComments)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
  }

  /// 入栈媒体不带季号、剧集行首次报季时才走到解析：短评关、推荐开也能用详情自带的第 2 季 ID。
  func testReportedSeasonUsesDetailCurrentSeasonIDWithCommentsOff() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: true)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, douban_id: "999", source: "themoviedb",
      title: "测试剧", type: "电视剧", season: 2)
    let routeMedia = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups, origin: origin, routeMedia: routeMedia)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty, "没有季号前先等剧集行")

    viewModel.doubanSeasonDidChange(2)
    try await waitUntil("报季后加载详情本季 ID 的推荐") {
      viewModel.doubanRecommendPaginator.items.count == 2
    }
    XCTAssertTrue(
      DoubanResolutionStubURLProtocol.recommendCalls.contains { $0.doubanID == "999" })
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)

    let detailRecommendCalls = DoubanResolutionStubURLProtocol.recommendCalls
      .filter { $0.doubanID == "999" }.count
    viewModel.doubanSeasonDidChange(1)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recommendCalls.filter { $0.doubanID == "999" }.count,
      detailRecommendCalls,
      "详情 ID 不属于这一季且不允许反查时不能发请求")
    XCTAssertEqual(viewModel.doubanRecommendPaginator.items.count, 2)
    XCTAssertTrue(viewModel.hasDoubanRecommendations)
  }

  /// 后端版本晚到时不能耗掉唯一一次季确认：能力就绪后再补查一次。
  func testSeasonConfirmationWaitsForBackendVersion() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv",
       "season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}
      """.utf8)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    let origin = routeOrigin(
      mediaID: "123", sourceType: "tv", tmdbID: 456, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2, needsSeasonConfirmation: true)
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertNil(viewModel.tmdbRouteOrigin?.tmdbSeason, "版本未知时确认不能算已请求")

    // 版本变化本身不能让页面发请求：补查只走视图在 allowsRequests 下调用的加载入口。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertNil(viewModel.tmdbRouteOrigin?.tmdbSeason, "设置变化不能绕过页面门禁直接发起确认")

    // 视图的 onChange(canLoadDoubanDiscussion) 在版本到达后调用这个入口。
    viewModel.loadDoubanDiscussionIfNeeded()
    try await waitUntil("版本到达后补查季") {
      viewModel.tmdbRouteOrigin?.tmdbSeason == 3
    }
  }

  /// 作废时豆瓣推荐分页器也要清空。
  func testInvalidationClearsDoubanRecommendations() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 278, source: "themoviedb", title: "测试电影", type: "电影")
    let origin = routeOrigin()
    let viewModel = makeViewModel(detail: detail, lookups: lookups, origin: origin)

    viewModel.applyFullDetail(detail)
    try await waitUntil("来源推荐") {
      viewModel.doubanRecommendPaginator.items.count == 2
    }
    XCTAssertTrue(viewModel.hasDoubanRecommendations)

    viewModel.applyFullDetail(
      MediaInfo(tmdb_id: 279, source: "themoviedb", title: "另一部电影", type: "电影"))
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertNil(viewModel.tmdbRouteOrigin)
    XCTAssertTrue(viewModel.doubanRecommendPaginator.items.isEmpty)
    XCTAssertFalse(viewModel.hasDoubanRecommendations)
  }

  /// 来源作废后不能再从预载任务里读另一张卡片的季。
  func testInvalidatedPageDoesNotReadSharedPreloadTaskSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    let lookups = FakeDoubanLookups()
    lookups.recognitionResult = .success("1111111")
    let detail = MediaInfo(
      tmdb_id: 500, source: "themoviedb", title: "测试剧", type: "电视剧")
    let taskMedia = MediaInfo(
      tmdb_id: 500, source: "themoviedb", title: "测试剧", type: "电视剧", season: 2)
    var taskMediaWithOrigin = taskMedia
    taskMediaWithOrigin.tmdbRouteOrigin = routeOrigin(
      mediaID: "111", sourceType: "tv", tmdbID: 500, tmdbType: "tv",
      tmdbSeason: nil, sourceSeason: 2)
    let preloadTask = MediaPreloadTask(partialMedia: taskMediaWithOrigin, apiService: service)
    let viewModel = makeViewModel(
      detail: detail, lookups: lookups,
      origin: routeOrigin(
        mediaID: "222", sourceType: "tv", tmdbID: 499, tmdbType: "tv",
        tmdbSeason: nil, sourceSeason: 2))
    viewModel.preloadTask = preloadTask

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(viewModel.tmdbRouteOrigin)

    viewModel.doubanSeasonDidChange(1)
    try await waitUntil("作废后按第一季识别") {
      viewModel.doubanJumpTarget?.douban_id == "1111111"
    }
    XCTAssertEqual(lookups.recognitionCalls.first?.season, 1)
  }

  // MARK: - 后端确认关系反查

  /// 已确认「豆瓣 S2 → TMDB S3」：普通 TMDB 页打开第 3 季直接用这个豆瓣编号，不再走 IMDb 和片名识别。
  func testConfirmedSeasonMappingResolvesDoubanWithoutOtherLookups() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping()
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("确认关系反查短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "123")
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)

    // 和 IMDb / 片名识别一样按反向识别处理，不是来源条目：关掉豆瓣开关后不再显示。
    setDoubanFeatureToggles(comments: false, recommendations: false)
    XCTAssertFalse(viewModel.hasDoubanComments)
  }

  /// 跨类型确认关系（豆瓣剧集 → TMDB 电影）：反查后按豆瓣条目自己的类型请求短评，不套用 TMDB 页的“电影”。
  func testCrossTypeMappingUsesTheDoubanSourceType() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":null,"tmdb_id":456,"tmdb_type":"movie","tmdb_season":null}}"#
        .utf8)
    let seeded = try await service.fetchMediaMapping(
      identity: MediaIdentity(source: "douban", mediaId: "123"), type: "电视剧", season: nil)
    XCTAssertEqual(seeded?.tmdb_type, "movie")
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "测试片", type: "电影")
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("跨类型反查短评") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "123")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.typeName, "电视剧")
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 请求明确 S2、回包却是整剧（season: null）：`tmdb_season` 只是提示，不能当 S3 的分季确认。
  func testWholeShowEchoDoesNotResolveAReverseSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping(echoSeason: nil)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("整剧回包不确认分季") { lookups.recognitionCalls.count == 1 }

    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
  }

  /// 请求和回包都没有来源季时，`tmdb_season` 只是提示，不能反查选定某一季的豆瓣条目。
  func testWholeShowRequestWithNoSeasonEvidenceDoesNotResolveAReverseSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping(requestSeason: nil, echoSeason: nil)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("整剧提示不反查") { lookups.recognitionCalls.count == 1 }

    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
  }

  /// 确认关系只对应它确认的那一季：第 2 季不命中，仍按名称识别。
  func testConfirmedMappingDoesNotResolveAnotherSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping()
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 2)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("第 2 季走名称识别") { lookups.recognitionCalls.count == 1 }

    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
  }

  /// 整剧关系（`tmdb_season == nil`）不进反向索引，不能被某一季当成对应关系。
  func testConfirmedWholeShowMappingDoesNotResolveSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping(tmdbSeason: nil)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("整剧关系不反查") { lookups.recognitionCalls.count == 1 }

    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  /// 同一季有两个不同豆瓣编号时不猜，仍按名称识别。
  func testConflictingConfirmedMappingsAreNotUsed() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping()
    try await seedConfirmedMapping(
      mediaID: "456", requestSeason: 3, echoSeason: 3, tmdbID: 456, tmdbSeason: 3)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("冲突时不反查") { lookups.recognitionCalls.count == 1 }

    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  /// 共享识别门禁关掉（低于 v3.2.7）后，即使本机已有确认关系也不反查。
  func testConfirmedMappingLookupRequiresSharedMappingVersion() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("门禁关掉后走名称识别") { lookups.recognitionCalls.count == 1 }

    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
  }

  /// 特别篇：后端明确确认过 TMDB 第 0 季时才用反查；确认关系本身就是证据。
  func testConfirmedSpecialsMappingResolvesSpecialSeason() async throws {
    setDoubanFeatureToggles(comments: true, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping(requestSeason: 0, echoSeason: 0, tmdbSeason: 0)
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 0)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("特别篇反查") { viewModel.doubanCommentsPaginator.items.count == 1 }

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.doubanID, "123")
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 豆瓣开关都关时不反查，也不发任何识别请求。
  func testNoConfirmedMappingLookupWhenBothDoubanTogglesAreOff() async throws {
    setDoubanFeatureToggles(comments: false, recommendations: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    try await seedConfirmedMapping()
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 3)
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await Task.sleep(for: .milliseconds(150))

    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertFalse(viewModel.hasDoubanComments)
  }

  // MARK: - 辅助

  /// 用 `GET /media/mapping` 的生产入口写下一条确认关系，供反查使用。
  private func seedConfirmedMapping(
    mediaID: String = "123",
    requestSeason: Int? = 2,
    echoSeason: Int? = 2,
    tmdbID: Int = 456,
    tmdbSeason: Int? = 3
  ) async throws {
    let tmdbSeasonJSON = tmdbSeason.map(String.init) ?? "null"
    let echoSeasonJSON = echoSeason.map(String.init) ?? "null"
    DoubanResolutionStubURLProtocol.mappingBody = Data(
      """
      {"success":true,"data":{"media_source":"douban","media_id":"\(mediaID)","type":"tv",
       "season":\(echoSeasonJSON),"tmdb_id":\(tmdbID),"tmdb_type":"tv","tmdb_season":\(tmdbSeasonJSON)}}
      """.utf8)
    let mapping = try await service.fetchMediaMapping(
      identity: MediaIdentity(source: "douban", mediaId: mediaID),
      type: "电视剧",
      season: requestSeason)
    XCTAssertEqual(mapping?.tmdb_id, tmdbID)
  }

  private func makeViewModel(detail: MediaInfo, lookups: FakeDoubanLookups) -> MediaDetailViewModel {
    MediaDetailViewModel(detail: detail, apiService: service, doubanLookups: lookups)
  }

  private func makeViewModel(
    detail: MediaInfo,
    lookups: FakeDoubanLookups,
    origin: TMDBRouteOrigin?,
    routeMedia: MediaInfo? = nil
  ) -> MediaDetailViewModel {
    let viewModel = MediaDetailViewModel(
      detail: detail, routeMedia: routeMedia, apiService: service, doubanLookups: lookups)
    viewModel.setTMDBRouteOrigin(origin)
    return viewModel
  }

  private func routeOrigin(
    source: String = "douban",
    mediaID: String = "1292052",
    sourceType: String = "电影",
    tmdbID: Int = 278,
    tmdbType: String = "movie",
    tmdbSeason: Int? = nil,
    sourceSeason: Int? = nil,
    needsSeasonConfirmation: Bool = false
  ) -> TMDBRouteOrigin {
    TMDBRouteOrigin(
      source: source, mediaID: mediaID, sourceType: sourceType, tmdbID: tmdbID,
      tmdbType: tmdbType, tmdbSeason: tmdbSeason, sourceSeason: sourceSeason,
      needsSeasonConfirmation: needsSeasonConfirmation)
  }

  private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(5),
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: @MainActor () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("等待超时：\(description)", file: file, line: line)
  }
}

// MARK: - 替身

@MainActor
private final class FakeDoubanLookups: DoubanDiscussionLookups {
  struct RecognitionCall: Equatable {
    let title: String
    let aliases: [String]
    let year: String?
    let type: String?
    let season: Int?
  }

  var imdbResult: Result<String?, Error> = .success(nil)
  var recognitionResult: Result<String?, Error> = .success(nil)
  /// 人为拉长解析，用来观察解析期间的界面状态。
  var delay: Duration?
  /// IMDb 直查期间执行（用来模拟会话变化）。
  var onIMDbCall: (() -> Void)?
  private(set) var imdbCalls: [String] = []
  private(set) var recognitionCalls: [RecognitionCall] = []

  func doubanID(imdbID: String) async throws -> String? {
    imdbCalls.append(imdbID)
    onIMDbCall?()
    if let delay { try await Task.sleep(for: delay) }
    return try imdbResult.get()
  }

  func doubanID(
    title: String, aliases: [String], year: String?, type: String?, season: Int?
  ) async throws -> String? {
    recognitionCalls.append(
      RecognitionCall(title: title, aliases: aliases, year: year, type: type, season: season))
    if let delay { try await Task.sleep(for: delay) }
    return try recognitionResult.get()
  }
}

private enum DoubanSearchStub {
  /// 每条是（片名, 类型或 nil, 年份, 豆瓣 ID）。
  static func body(_ items: [(String, String?, String, String)]) -> Data {
    let objects = items.map { title, type, year, doubanID in
      let typeField = type.map { "\"type\":\"\($0)\"," } ?? ""
      return """
      {"id":"\(doubanID)","douban_id":"\(doubanID)","title":"\(title)",
       \(typeField)"year":"\(year)","media_source":"douban","media_id":"\(doubanID)"}
      """
    }
    return Data(
      """
      {"success":true,"data":[\(objects.joined(separator: ","))]}
      """.utf8)
  }
}

private enum RecognizeDoubanStub {
  static func body(
    doubanID: String, type: String, title: String, year: String? = nil, season: Int? = nil
  ) -> Data {
    let yearField = year.map { "\"year\":\"\($0)\"," } ?? ""
    let seasonField = season.map { "\"season\":\($0)," } ?? ""
    return Data(
      """
      {"success":true,"data":{"media_info":{
        "douban_id":"\(doubanID)","type":"\(type)","title":"\(title)",\(yearField)\(seasonField)
        "media_source":"douban","media_id":"\(doubanID)"
      }}}
      """.utf8)
  }
}

private final class DoubanResolutionStubURLProtocol: URLProtocol {
  struct InterestCall: Equatable {
    let doubanID: String
    let typeName: String
    let start: Int?
  }

  struct RecognizeCall: Equatable {
    let title: String?
    let mediaSource: String?
  }

  struct SearchCall: Equatable {
    let title: String?
    let mediaSource: String?
  }

  struct RecommendCall: Equatable {
    let doubanID: String
    let typeName: String
    let page: Int?
  }

  struct SourceRecommendCall: Equatable {
    let path: String
    let page: Int?
  }

  nonisolated(unsafe) static var recognizeBody: Data?
  nonisolated(unsafe) static var searchBody: Data?
  nonisolated(unsafe) static var searchBodiesByQuery: [String: Data] = [:]
  /// 短评/影评首屏返回的条目：空数组表示服务端确认为空。
  nonisolated(unsafe) static var commentIDs: [String] = ["c1"]
  nonisolated(unsafe) static var reviewIDs: [String] = ["r1"]
  nonisolated(unsafe) static var failRecommend = false
  /// 短评首屏返回 500（失败卡、可重试）。
  nonisolated(unsafe) static var failInterest = false
  nonisolated(unsafe) static var recommendDelay: Duration?
  /// 短评/影评首屏请求人为拉长，用来观察加载中的行状态。
  nonisolated(unsafe) static var interestDelay: Duration?
  /// 短评/影评声明的总数：大于返回条数时保留「还有下一页」，用来驱动尾部分页加载。
  nonisolated(unsafe) static var interestTotal: Int?
  nonisolated(unsafe) static var mappingBody: Data?
  nonisolated(unsafe) static var mappingDelay: Duration?
  nonisolated(unsafe) static var interestCalls: [InterestCall] = []
  nonisolated(unsafe) static var reviewCalls: [InterestCall] = []
  nonisolated(unsafe) static var recognizeCalls: [RecognizeCall] = []
  nonisolated(unsafe) static var searchCalls: [SearchCall] = []
  nonisolated(unsafe) static var recommendCalls: [RecommendCall] = []
  nonisolated(unsafe) static var mappingCallCount = 0
  nonisolated(unsafe) static var sourceRecommendCalls: [SourceRecommendCall] = []

  /// 当前这请求的延迟回包；`stopLoading()` 撤销它。
  private var pendingDelivery: DispatchWorkItem?
  /// 回包交付与取消共用一把串行锁：`stopLoading()` 返回后不能再有 client 回调。
  private let deliveryLock = NSLock()
  private var isStopped = false

  private static let lock = NSLock()

  private static func milliseconds(_ duration: Duration) -> Int {
    Int(duration.components.seconds * 1000)
      + Int(duration.components.attoseconds / 1_000_000_000_000_000)
  }

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    mappingCallCount = 0
    recognizeBody = nil
    interestCalls = []
    reviewCalls = []
    recognizeCalls = []
    searchCalls = []
    searchBody = nil
    searchBodiesByQuery = [:]
    commentIDs = ["c1"]
    reviewIDs = ["r1"]
    recommendCalls = []
    sourceRecommendCalls = []
    failRecommend = false
    failInterest = false
    recommendDelay = nil
    interestDelay = nil
    interestTotal = nil
    mappingBody = nil
    mappingDelay = nil
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "douban-resolution.local"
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
    var statusCode = 200
    let payload: Data
    if path.hasPrefix("/api/v1/douban/interests/") {
      let components = path.split(separator: "/").map(String.init)
      // /api/v1/douban/interests/{doubanID}/{type}
      let doubanID = components.count > 4 ? components[4] : ""
      let typeName = components.count > 5 ? components[5] : ""
      Self.recordInterest(
        InterestCall(
          doubanID: doubanID,
          typeName: typeName,
          start: Self.queryValue("start", in: url).flatMap(Int.init)),
        isReview: false
      )
      if Self.failInterest {
        statusCode = 500
        payload = Data(#"{"success":false,"message":"interest boom"}"#.utf8)
      } else {
        payload = Self.commentPage(ids: Self.commentIDs)
      }
    } else if path.hasPrefix("/api/v1/douban/reviews/") {
      let components = path.split(separator: "/").map(String.init)
      let doubanID = components.count > 4 ? components[4] : ""
      let typeName = components.count > 5 ? components[5] : ""
      Self.recordInterest(
        InterestCall(doubanID: doubanID, typeName: typeName, start: nil), isReview: true)
      payload = Self.reviewPage(ids: Self.reviewIDs)
    } else if path.hasPrefix("/api/v1/douban/recommend/") {
      let components = path.split(separator: "/").map(String.init)
      // /api/v1/douban/recommend/{doubanID}/{type}
      let doubanID = components.count > 4 ? components[4] : ""
      let typeName = components.count > 5 ? components[5] : ""
      Self.recordRecommend(
        RecommendCall(
          doubanID: doubanID,
          typeName: typeName,
          page: Self.queryValue("page", in: url).flatMap(Int.init)
        ))
      if Self.failRecommend {
        statusCode = 500
        payload = Data(#"{"success":false,"message":"recommend boom"}"#.utf8)
      } else {
        let page = Self.queryValue("page", in: url).flatMap(Int.init) ?? 1
        payload = Data(
          """
          {"success":true,"data":[
            {"id":"d\(page)-1","tmdb_id":\(page * 10 + 1),"title":"推荐 \(doubanID) \(page)-1",
             "type":"电影","media_source":"themoviedb"},
            {"id":"d\(page)-2","tmdb_id":\(page * 10 + 2),"title":"推荐 \(doubanID) \(page)-2",
             "type":"电影","media_source":"themoviedb"}
          ]}
          """.utf8)
      }
    } else if path.hasPrefix("/api/v1/bangumi/recommend/")
      || path.hasPrefix("/api/v1/anilist/recommend/")
    {
      Self.recordSourceRecommend(
        SourceRecommendCall(
          path: path,
          page: Self.queryValue("page", in: url).flatMap(Int.init)
        ))
      let page = Self.queryValue("page", in: url).flatMap(Int.init) ?? 1
      payload = Data(
        """
        {"success":true,"data":[
          {"id":"s\(page)-1","tmdb_id":\(page * 10 + 601),"title":"来源推荐 \(page)-1",
           "type":"电影","media_source":"themoviedb"},
          {"id":"s\(page)-2","tmdb_id":\(page * 10 + 602),"title":"来源推荐 \(page)-2",
           "type":"电影","media_source":"themoviedb"}
        ]}
        """.utf8)
    } else if path.hasPrefix("/api/v1/media/mapping") {
      Self.recordMapping()
      payload = Self.mappingBody ?? Data(#"{"success":true,"data":null}"#.utf8)
    } else if path.hasPrefix("/api/v1/media/search") {
      Self.recordSearch(
        SearchCall(
          title: Self.queryValue("title", in: url),
          mediaSource: Self.queryValue("media_source", in: url)
            ?? Self.queryValue("source", in: url)
        ))
      let title = Self.queryValue("title", in: url) ?? ""
      payload =
        Self.searchBodiesByQuery[title] ?? Self.searchBody
        ?? Data(#"{"success":true,"data":[]}"#.utf8)
    } else if path.hasPrefix("/api/v1/media/recognize") {
      Self.recordRecognize(
        RecognizeCall(
          title: Self.queryValue("title", in: url),
          mediaSource: Self.queryValue("media_source", in: url)
            ?? Self.queryValue("source", in: url)
        ))
      payload = Self.recognizeBody ?? Data(#"{"success":true,"data":{}}"#.utf8)
    } else {
      payload = Data(#"{"success":true,"data":[]}"#.utf8)
    }

    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    let deliver = { [self] in
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: payload)
      client?.urlProtocolDidFinishLoading(self)
    }
    if let delay = Self.interestDelay, path.hasPrefix("/api/v1/douban/interests/") {
      schedule(deliver, afterMilliseconds: Self.milliseconds(delay))
    } else if let delay = Self.recommendDelay, path.hasPrefix("/api/v1/douban/recommend/") {
      schedule(deliver, afterMilliseconds: Self.milliseconds(delay))
    } else if let delay = Self.mappingDelay, path.hasPrefix("/api/v1/media/mapping") {
      schedule(deliver, afterMilliseconds: Self.milliseconds(delay))
    } else {
      deliver()
    }
  }

  /// 延迟回包要被 `stopLoading()` 撤销：请求已取消后不能再给 client 回调。
  private func schedule(_ deliver: @escaping () -> Void, afterMilliseconds milliseconds: Int) {
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      // 与 stopLoading 共用同一把锁：已经进入交付时取消会等它结束；
      // 取消先拿到锁时这里直接放弃，不会在停止加载后再回调 client。
      self.deliveryLock.lock()
      defer { self.deliveryLock.unlock() }
      guard !self.isStopped, self.pendingDelivery?.isCancelled == false else { return }
      self.pendingDelivery = nil
      deliver()
    }
    deliveryLock.lock()
    guard !isStopped else {
      deliveryLock.unlock()
      return
    }
    pendingDelivery = item
    deliveryLock.unlock()
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: item)
  }

  override func stopLoading() {
    deliveryLock.lock()
    defer { deliveryLock.unlock() }
    isStopped = true
    pendingDelivery?.cancel()
    pendingDelivery = nil
  }

  private static func recordInterest(_ call: InterestCall, isReview: Bool) {
    lock.lock()
    defer { lock.unlock() }
    if isReview {
      reviewCalls.append(call)
    } else {
      interestCalls.append(call)
    }
  }

  private static func recordMapping() {
    lock.lock()
    defer { lock.unlock() }
    mappingCallCount += 1
  }

  private static func recordRecommend(_ call: RecommendCall) {
    lock.lock()
    defer { lock.unlock() }
    recommendCalls.append(call)
  }

  private static func recordSourceRecommend(_ call: SourceRecommendCall) {
    lock.lock()
    defer { lock.unlock() }
    sourceRecommendCalls.append(call)
  }

  private static func recordSearch(_ call: SearchCall) {
    lock.lock()
    defer { lock.unlock() }
    searchCalls.append(call)
  }

  private static func recordRecognize(_ call: RecognizeCall) {
    lock.lock()
    defer { lock.unlock() }
    recognizeCalls.append(call)
  }

  private static func commentPage(ids: [String]) -> Data {
    let items = ids.map {
      """
      {"id":"\($0)","comment":"短评 \($0)","rating":4.0,"vote_count":1,
       "create_time":"2024-01-01T10:00:00","author":{"name":"用户"}}
      """
    }
    return Data(
      """
      {"success":true,"data":{"start":0,"count":\(ids.count),"total":\(Self.interestTotal ?? ids.count),
       "items":[\(items.joined(separator: ","))]}}
      """.utf8)
  }

  private static func reviewPage(ids: [String]) -> Data {
    let items = ids.map {
      """
      {"id":"\($0)","title":"影评 \($0)","abstract":"摘要","rating":4.0,
       "create_time":"2024-02-02T10:00:00","author":{"name":"作者"}}
      """
    }
    return Data(
      """
      {"success":true,"data":{"start":0,"count":\(ids.count),"total":\(Self.interestTotal ?? ids.count),
       "items":[\(items.joined(separator: ","))]}}
      """.utf8)
  }

  private static func queryValue(_ name: String, in url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?.first(where: { $0.name == name })?.value
  }
}
