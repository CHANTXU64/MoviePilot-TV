import XCTest

@testable import MoviePilot_TV

/// 详情页解析豆瓣条目的顺序与分季规则：
/// 详情自带 → IMDb 直查 → 后端名称识别；解析不到就整块不显示，也不发评论请求。
@MainActor
final class DoubanDiscussionResolutionTests: XCTestCase {
  private var service: APIService!
  private var account: Token!

  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(DoubanResolutionStubURLProtocol.self))
    DoubanResolutionStubURLProtocol.reset()

    account = Token(
      access_token: "douban-resolution-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 901,
      user_name: "douban-resolution-user",
      avatar: nil
    )
    service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "http://douban-resolution.local",
      token: account.access_token,
      currentUser: account
    )
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.1")
    setDoubanFeatureToggles(comments: true, recommendations: true)
  }

  override func tearDown() {
    setDoubanFeatureToggles(comments: true, recommendations: true)
    APIService.removeURLProtocolForTesting(DoubanResolutionStubURLProtocol.self)
    service = nil
    account = nil
    super.tearDown()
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

  /// 区块入口只看后端版本和媒体类型；有没有豆瓣条目由解析决定。
  func testCanLoadRequiresVersionAndSupportedMediaType() {
    XCTAssertTrue(DoubanDiscussionAvailability.canLoad(mediaType: "电影", backendVersion: "v3.2.1"))
    XCTAssertTrue(DoubanDiscussionAvailability.canLoad(mediaType: "电视剧", backendVersion: "v3.3.0"))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: "电影", backendVersion: "v3.2.0"))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: "电影", backendVersion: nil))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: "音乐", backendVersion: "v3.2.1"))
    XCTAssertFalse(DoubanDiscussionAvailability.canLoad(mediaType: nil, backendVersion: "v3.2.1"))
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
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26853828"])
    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.first?.typeName, "电视剧")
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

  /// 三个来源都没有结果：整块不显示，也不发评论请求。
  func testNoResolutionHidesSectionAndRequestsNothing() async throws {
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
    XCTAssertFalse(viewModel.isDoubanDiscussionSectionVisible)
    XCTAssertEqual(viewModel.doubanRowState(for: .comment), .idle)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.interestCalls.isEmpty)
    XCTAssertTrue(DoubanResolutionStubURLProtocol.reviewCalls.isEmpty)
  }

  /// 后端版本不满足时连解析都不做：不发 IMDb 请求，也不发识别请求。
  func testVersionGateSkipsResolutionEntirely() async throws {
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.0")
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
    XCTAssertEqual(viewModel.doubanJumpTarget?.douban_id, "26853828")
    XCTAssertEqual(viewModel.doubanJumpTarget?.source, "douban")
    XCTAssertEqual(viewModel.doubanJumpTarget?.media_id, "26853828")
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

  /// 进入时导航没有季号（直接打开 TMDB 剧集详情），剧集行报上第一季不算换季，不重新解析。
  func testSeasonReportAfterOpenWithoutSeasonDoesNotReset() async throws {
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
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.doubanSeasonDidChange(1)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
  }

  /// 详情自带豆瓣 ID 的页面：切季不重新解析，豆瓣条目与季无关。
  func testSeasonChangeIgnoredWhenDetailCarriesDoubanID() async throws {
    let lookups = FakeDoubanLookups()
    let detail = MediaInfo(
      tmdb_id: 66732,
      douban_id: "26359270",
      source: "douban",
      title: "怪奇物语",
      type: "电视剧",
      season: 1
    )
    let viewModel = makeViewModel(detail: detail, lookups: lookups)

    viewModel.applyFullDetail(detail)
    try await waitUntil("短评第一页") { viewModel.doubanCommentsPaginator.items.count == 1 }

    viewModel.doubanSeasonDidChange(2)
    try await Task.sleep(for: .milliseconds(100))

    XCTAssertEqual(DoubanResolutionStubURLProtocol.interestCalls.map(\.doubanID), ["26359270"])
    XCTAssertTrue(lookups.imdbCalls.isEmpty)
    XCTAssertTrue(lookups.recognitionCalls.isEmpty)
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

  // MARK: - 名称识别请求

  /// 名称识别把片名、年份和季号拼进查询词，并锁定豆瓣来源。
  func testRecognizeDoubanIDBuildsSeasonAwareDoubanQuery() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "26853828", type: "电视剧")

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2016", type: "电视剧", season: 2)

    XCTAssertEqual(doubanID, "26853828")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.count, 1)
    // 按季识别不带整剧首播年：豆瓣分季条目的年份是那一季的，后端要求严格相等。
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.first?.title, "怪奇物语 第2季")
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recognizeCalls.first?.mediaSource, "douban")
  }

  /// 电影没有季号，识别时仍然带年份，帮助区分同名片。
  func testRecognizeDoubanIDKeepsYearForMovieQuery() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "1292052", type: "电影")

    _ = try await service.recognizeDoubanID(
      title: "肖申克的救赎", year: "1994", type: "电影", season: nil)

    XCTAssertEqual(
      DoubanResolutionStubURLProtocol.recognizeCalls.first?.title, "肖申克的救赎 1994")
  }

  /// 识别结果类型与详情页不一致（同名电影/剧集）时不用它。
  func testRecognizeDoubanIDRejectsTypeMismatch() async throws {
    DoubanResolutionStubURLProtocol.recognizeBody = RecognizeDoubanStub.body(
      doubanID: "1292052", type: "电影")

    let doubanID = try await service.recognizeDoubanID(
      title: "怪奇物语", year: "2016", type: "电视剧", season: 1)

    XCTAssertNil(doubanID)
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
    XCTAssertEqual(DoubanResolutionStubURLProtocol.recommendCalls.first?.doubanID, "1292052")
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

  /// 设置开关直接写 UserDefaults：SetUp 是非隔离的，不能用 MainActor 的 SystemViewModel。
  private nonisolated func setDoubanFeatureToggles(comments: Bool, recommendations: Bool) {
    UserDefaults.standard.set(comments, forKey: "detailDoubanComments")
    UserDefaults.standard.set(recommendations, forKey: "detailDoubanRecommendations")
  }

  // MARK: - 辅助

  private func makeViewModel(detail: MediaInfo, lookups: FakeDoubanLookups) -> MediaDetailViewModel {
    MediaDetailViewModel(detail: detail, apiService: service, doubanLookups: lookups)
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
    let year: String?
    let type: String?
    let season: Int?
  }

  var imdbResult: Result<String?, Error> = .success(nil)
  var recognitionResult: Result<String?, Error> = .success(nil)
  /// 人为拉长解析，用来观察解析期间的界面状态。
  var delay: Duration?
  private(set) var imdbCalls: [String] = []
  private(set) var recognitionCalls: [RecognitionCall] = []

  func doubanID(imdbID: String) async throws -> String? {
    imdbCalls.append(imdbID)
    if let delay { try await Task.sleep(for: delay) }
    return try imdbResult.get()
  }

  func doubanID(title: String, year: String?, type: String?, season: Int?) async throws -> String? {
    recognitionCalls.append(RecognitionCall(title: title, year: year, type: type, season: season))
    if let delay { try await Task.sleep(for: delay) }
    return try recognitionResult.get()
  }
}

private enum RecognizeDoubanStub {
  static func body(doubanID: String, type: String) -> Data {
    Data(
      """
      {"success":true,"data":{"media_info":{
        "douban_id":"\(doubanID)","type":"\(type)","title":"测试条目",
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

  struct RecommendCall: Equatable {
    let doubanID: String
    let typeName: String
    let page: Int?
  }

  nonisolated(unsafe) static var recognizeBody: Data?
  nonisolated(unsafe) static var interestCalls: [InterestCall] = []
  nonisolated(unsafe) static var reviewCalls: [InterestCall] = []
  nonisolated(unsafe) static var recognizeCalls: [RecognizeCall] = []
  nonisolated(unsafe) static var recommendCalls: [RecommendCall] = []

  private static let lock = NSLock()

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    recognizeBody = nil
    interestCalls = []
    reviewCalls = []
    recognizeCalls = []
    recommendCalls = []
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
      payload = Data(
        """
        {"success":true,"data":{"start":0,"count":1,"total":1,"items":[
          {"id":"c1","comment":"短评","rating":4.0,"vote_count":1,
           "create_time":"2024-01-01T10:00:00","author":{"name":"用户"}}
        ]}}
        """.utf8)
    } else if path.hasPrefix("/api/v1/douban/reviews/") {
      let components = path.split(separator: "/").map(String.init)
      let doubanID = components.count > 4 ? components[4] : ""
      let typeName = components.count > 5 ? components[5] : ""
      Self.recordInterest(
        InterestCall(doubanID: doubanID, typeName: typeName, start: nil), isReview: true)
      payload = Data(
        """
        {"success":true,"data":{"start":0,"count":1,"total":1,"items":[
          {"id":"r1","title":"影评","abstract":"摘要","rating":4.0,
           "create_time":"2024-02-02T10:00:00","author":{"name":"作者"}}
        ]}}
        """.utf8)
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
      payload = Data(
        """
        {"success":true,"data":[
          {"id":"d1","tmdb_id":13,"title":"推荐一","type":"电影","media_source":"themoviedb"},
          {"id":"d2","tmdb_id":14,"title":"推荐二","type":"电影","media_source":"themoviedb"}
        ]}
        """.utf8)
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
      statusCode: 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: payload)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func recordInterest(_ call: InterestCall, isReview: Bool) {
    lock.lock()
    defer { lock.unlock() }
    if isReview {
      reviewCalls.append(call)
    } else {
      interestCalls.append(call)
    }
  }

  private static func recordRecommend(_ call: RecommendCall) {
    lock.lock()
    defer { lock.unlock() }
    recommendCalls.append(call)
  }

  private static func recordRecognize(_ call: RecognizeCall) {
    lock.lock()
    defer { lock.unlock() }
    recognizeCalls.append(call)
  }

  private static func queryValue(_ name: String, in url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?.first(where: { $0.name == name })?.value
  }
}
