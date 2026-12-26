import XCTest

@testable import MoviePilot_TV

final class TMDBDetailPreloadTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  private let settingKey = "preloadTMDBDetails"

  @MainActor
  func testPreloadSettingDefaultsOnAndPersistsChanges() {
    let originalValue = UserDefaults.standard.object(forKey: settingKey)
    defer {
      if let originalValue {
        UserDefaults.standard.set(originalValue, forKey: settingKey)
      } else {
        UserDefaults.standard.removeObject(forKey: settingKey)
      }
    }

    UserDefaults.standard.removeObject(forKey: settingKey)
    let viewModel = SystemViewModel(apiService: fixtureClient)

    XCTAssertTrue(viewModel.preloadTMDBDetails)
    XCTAssertTrue(SystemViewModel.shouldPreloadTMDBDetails)

    viewModel.preloadTMDBDetails = false
    XCTAssertFalse(SystemViewModel.shouldPreloadTMDBDetails)
  }

  @MainActor
  func testTMDBJumpTargetKeepsImagesOutOfPartialObjectAndEntryCarriesPoster() async throws {
    let source = MediaInfo(
      douban_id: "1295644",
      title: "这个杀手不太冷",
      type: "电影",
      poster_path: "https://example.com/douban-poster.jpg",
      backdrop_path: "https://example.com/douban-backdrop.jpg"
    )

    let target = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(for: source, targetTmdbId: 101)
    let resolvedTarget = try XCTUnwrap(target)
    let entry = ImageNavigationEntry(
      route: .media(resolvedTarget),
      loadingPosterURL: source.imageURLs(using: fixtureClient).poster
    )

    XCTAssertEqual(resolvedTarget.tmdb_id, 101)
    XCTAssertNil(resolvedTarget.poster_path)
    XCTAssertNil(resolvedTarget.backdrop_path)
    XCTAssertEqual(entry.loadingPosterURL, source.imageURLs(using: fixtureClient).poster)
  }

  /// 来源季直用规则：确认季优先；整剧关系下，来源明确带季的只用同一季号，避免第二季填第一季。
  func testRouteOriginSeasonRules() {
    func origin(
      tmdbType: String, tmdbSeason: Int? = nil, sourceSeason: Int? = nil
    ) -> TMDBRouteOrigin {
      TMDBRouteOrigin(
        source: "douban", mediaID: "123", sourceType: tmdbType, tmdbID: 456,
        tmdbType: tmdbType, tmdbSeason: tmdbSeason, sourceSeason: sourceSeason)
    }

    let movie = origin(tmdbType: "movie", sourceSeason: 2)
    XCTAssertTrue(movie.canUseSourceSeason(1))
    XCTAssertTrue(movie.canUseSourceSeason(2))

    let confirmed = origin(tmdbType: "tv", tmdbSeason: 3, sourceSeason: 2)
    XCTAssertTrue(confirmed.canUseSourceSeason(3))
    XCTAssertFalse(confirmed.canUseSourceSeason(2))
    XCTAssertFalse(confirmed.canUseSourceSeason(1))

    let seasonTwo = origin(tmdbType: "tv", sourceSeason: 2)
    XCTAssertFalse(seasonTwo.canUseSourceSeason(1), "第二季来源不能填第一季")
    XCTAssertFalse(seasonTwo.canUseSourceSeason(2), "未确认季时第二季来源不能直接使用")
    XCTAssertFalse(seasonTwo.canUseSourceSeason(3))

    let seasonOne = origin(tmdbType: "tv", sourceSeason: 1)
    XCTAssertTrue(seasonOne.canUseSourceSeason(1))
    XCTAssertFalse(seasonOne.canUseSourceSeason(2))

    let wholeShow = origin(tmdbType: "tv")
    XCTAssertTrue(wholeShow.canUseSourceSeason(1))
    XCTAssertFalse(wholeShow.canUseSourceSeason(2))

    let specials = origin(tmdbType: "tv", sourceSeason: 0)
    XCTAssertFalse(specials.canUseSourceSeason(0))
    XCTAssertFalse(specials.canUseSourceSeason(1))
  }

  /// 完整详情丢季时才用卡片季查询映射；详情自带季或身份/类型不一致时仍用详情。
  func testMappingMediaOnlyFallsBackToCardSeasonWhenDetailDropsIt() {
    let detail = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let card = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    XCTAssertEqual(
      MediaActionHandler.mappingMedia(for: detail, card: card).id, card.id)

    var detailWithSeason = detail
    detailWithSeason = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 1)
    XCTAssertEqual(
      MediaActionHandler.mappingMedia(for: detailWithSeason, card: card).id,
      detailWithSeason.id)

    let otherType = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电影", season: 2)
    XCTAssertEqual(
      MediaActionHandler.mappingMedia(for: detail, card: otherType).id, detail.id)
  }

  /// 来源信息只用于本机导航：不参与 id/相等判断，也不编码进请求体。
  @MainActor
  func testRouteOriginDoesNotAffectIdentityOrEncoding() throws {
    let base = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试电影", type: "电影", year: "2026")
    var withOrigin = base
    withOrigin.tmdbRouteOrigin = TMDBRouteOrigin(
      source: "douban", mediaID: "123", sourceType: "movie", tmdbID: 456,
      tmdbType: "movie", tmdbSeason: nil)

    XCTAssertEqual(base.id, withOrigin.id)
    XCTAssertEqual(base, withOrigin)

    let data = try JSONEncoder().encode(withOrigin)
    let decoded = try JSONDecoder().decode(MediaInfo.self, from: data)
    XCTAssertNil(decoded.tmdbRouteOrigin)
    XCTAssertEqual(decoded.id, base.id)
  }

  /// 冷态长按自带 tmdb_id 的豆瓣卡片：目标带来源信息；只有条目没有编号时才用预载名称识别的裸 tmdbId。
  @MainActor
  func testItemTMDBIDCarriesRouteOriginButBarePreloadIDDoesNot() async throws {
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")
    let handler = MediaActionHandler(apiService: fixtureClient)

    let direct = await handler.getTMDBJumpTarget(for: item)
    let both = await handler.getTMDBJumpTarget(for: item, targetTmdbId: 789)
    let bareItem = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")
    let bare = await handler.getTMDBJumpTarget(for: bareItem, targetTmdbId: 789)

    XCTAssertEqual(direct?.tmdb_id, 456)
    XCTAssertEqual(direct?.tmdbRouteOrigin?.source, "douban")
    XCTAssertEqual(direct?.tmdbRouteOrigin?.mediaID, "123")
    XCTAssertEqual(direct?.tmdbRouteOrigin?.tmdbID, 456)
    XCTAssertEqual(both?.tmdb_id, 456, "条目自带的已确认编号优先于预载裸编号")
    XCTAssertEqual(both?.tmdbRouteOrigin?.source, "douban")
    XCTAssertEqual(bare?.tmdb_id, 789)
    XCTAssertNil(bare?.tmdbRouteOrigin, "名称识别/预载给出的裸 tmdbId 不能挂来源")
  }

  /// 后端映射的预载目标（含不带来源信息的插件映射）直接复用；名称识别的目标
  /// 只有条目自身也没有编号时才可复用，不能压过条目自带的已确认 tmdb_id。
  func testPreloadedTargetReuseRules() {
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")
    XCTAssertFalse(
      MediaActionHandler.canReusePreloadedTarget(isBackendConfirmed: false, confirmedMedia: item))
    XCTAssertTrue(
      MediaActionHandler.canReusePreloadedTarget(isBackendConfirmed: true, confirmedMedia: item))

    let itemWithoutTMDBID = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")
    XCTAssertTrue(
      MediaActionHandler.canReusePreloadedTarget(
        isBackendConfirmed: false, confirmedMedia: itemWithoutTMDBID))
  }

  /// 完整详情带 TMDB 编号但丢了卡片季时，来源信息仍保留卡片季，不按整剧填第一季。
  @MainActor
  func testFullDetailTMDBIDKeepsCardSourceSeason() async throws {
    let detail = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban",
      title: "测试剧", type: "电视剧")
    let card = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)

    let target = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(
      for: detail,
      routeSourceSeason: MediaActionHandler.routeSourceSeason(for: detail, card: card))

    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertTrue(origin.needsSeasonConfirmation)
    XCTAssertFalse(origin.canUseSourceSeason(1))
  }

  /// Bangumi / AniList 的季确认没有消费者，不应触发后台映射查询。
  @MainActor
  func testAniListCardDoesNotNeedSeasonConfirmation() async throws {
    let item = MediaInfo(
      tmdb_id: 456, anilist_id: 8, source: "anilist", media_id: "8",
      title: "测试剧", type: "电视剧", season: 2)

    let target = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdbRouteOrigin?.sourceSeason, 2)
    XCTAssertEqual(target?.tmdbRouteOrigin?.needsSeasonConfirmation, false)
  }

  /// 条目自带 tmdb_id 的剧集卡片也要保留来源季，避免第二季卡片填第一季。
  @MainActor
  func testTVItemTMDBIDCarriesSourceSeason() async throws {
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)

    let target = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(for: item)

    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertTrue(origin.needsSeasonConfirmation)
    XCTAssertFalse(origin.canUseSourceSeason(1))
    XCTAssertFalse(origin.canUseSourceSeason(2))
  }

  /// 非法的来源原生 ID（如 `"0"`）不能挂来源，也不能拿去请求豆瓣接口。
  @MainActor
  func testZeroSourceIDDoesNotCarryRouteOrigin() async throws {
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "0", source: "douban", media_id: "0",
      title: "测试电影", type: "电影")

    let target = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertNil(target?.tmdbRouteOrigin)
  }

  /// 插件等非豆瓣/Bangumi/AniList 来源自带 tmdb_id 时也不挂来源。
  @MainActor
  func testNonBuiltInSourceTMDBIDDoesNotCarryRouteOrigin() async throws {
    let item = MediaInfo(
      tmdb_id: 456, mediaid_prefix: "myplugin", media_id: "x-1",
      title: "插件电影", type: "电影")

    let target = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertNil(target?.tmdbRouteOrigin)
  }

  @MainActor
  func testTMDBPreloadTargetRequiresSettingSourceAndSettledDetail() {
    let douban = MediaInfo(
      douban_id: "1295644",
      title: "这个杀手不太冷",
      type: "电影",
      poster_path: "https://example.com/douban-poster.jpg"
    )

    XCTAssertNil(
      MediaDetailContainerView.tmdbPreloadTarget(
        for: douban,
        fullDetail: douban,
        recognizedTmdbId: 101,
        isEnabled: false
      )
    )
    XCTAssertNil(
      MediaDetailContainerView.tmdbPreloadTarget(
        for: douban,
        fullDetail: nil,
        recognizedTmdbId: 101,
        isEnabled: true
      )
    )
    XCTAssertNil(
      MediaDetailContainerView.tmdbPreloadTarget(
        for: MediaInfo(tmdb_id: 101, title: "TMDB", type: "电影"),
        fullDetail: MediaInfo(tmdb_id: 101, title: "TMDB", type: "电影"),
        recognizedTmdbId: 101,
        isEnabled: true
      )
    )

    let bangumi = MediaInfo(
      bangumi_id: 265,
      title: "新世纪福音战士",
      type: "电视剧",
      poster_path: "https://example.com/bangumi-poster.jpg"
    )
    let bangumiTarget = MediaDetailContainerView.tmdbPreloadTarget(
      for: bangumi,
      fullDetail: nil,
      recognizedTmdbId: 890,
      isEnabled: true
    )
    XCTAssertNil(bangumiTarget)
  }

  @MainActor
  func testAniListUsesSameTMDBRecognitionFlowAsDoubanAndBangumi() async throws {
    let anilist = try JSONDecoder().decode(
      MediaInfo.self,
      from: Data(
        """
        {
          "anilist_id": 154587,
          "source": "anilist",
          "title": "葬送的芙莉莲",
          "type": "电视剧",
          "year": "2023"
        }
        """.utf8
      )
    )

    XCTAssertEqual(anilist.apiMediaId, "anilist:154587")
    XCTAssertTrue(anilist.canJumpToTMDB)

    let preloadTarget = MediaDetailContainerView.tmdbPreloadTarget(
      for: anilist,
      fullDetail: anilist,
      recognizedTmdbId: 209_867,
      isEnabled: true
    )
    let jumpTarget = await MediaActionHandler(apiService: fixtureClient).getTMDBJumpTarget(
      for: anilist,
      targetTmdbId: 209_867
    )

    XCTAssertEqual(preloadTarget?.tmdb_id, 209_867)
    XCTAssertEqual(jumpTarget?.tmdb_id, 209_867)
    XCTAssertEqual(preloadTarget?.id, jumpTarget?.id)
  }

  @MainActor
  func testTMDBPreloadUsesFullDetailIDAndMatchesJumpTarget() {
    let source = MediaInfo(
      douban_id: "1295644",
      title: "旧标题",
      year: "2023"
    )
    let fullDetail = MediaInfo(
      tmdb_id: 101,
      douban_id: "1295644",
      title: "完整标题",
      type: "电视剧",
      year: "2024",
      season: 1
    )

    let preloadTarget = MediaDetailContainerView.tmdbPreloadTarget(
      for: source,
      fullDetail: fullDetail,
      recognizedTmdbId: nil,
      isEnabled: true
    )
    let jumpTarget = MediaActionHandler.tmdbJumpTarget(for: fullDetail, tmdbId: 101)

    XCTAssertEqual(preloadTarget?.id, jumpTarget.id)
    XCTAssertEqual(preloadTarget?.title, jumpTarget.title)
    XCTAssertEqual(preloadTarget?.type, jumpTarget.type)
    XCTAssertEqual(preloadTarget?.year, jumpTarget.year)
    XCTAssertEqual(preloadTarget?.season, jumpTarget.season)
  }

  /// 跨来源手动跳「TMDB详情页」：来源季号没有映射确认，不能默认变成 TMDB 季；
  /// TMDB 主身份的卡片季号本身就是 TMDB 季，照常沿用。
  @MainActor
  func testCrossSourceJumpDropsUnconfirmedSourceSeason() {
    let doubanSeason = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "跨来源剧集", type: "电视剧", year: "2026", season: 2)
    let crossSource = MediaActionHandler.tmdbJumpTarget(for: doubanSeason, tmdbId: 456)

    XCTAssertEqual(crossSource.identity?.source, "themoviedb", "目标身份已经切到 TMDB")
    XCTAssertNil(crossSource.season, "来源季号未经映射确认，不能当成 TMDB 季")
    let wholeSeries = MediaInfo(tmdb_id: 456, source: "themoviedb", type: "电视剧")
    XCTAssertNil(
      MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: crossSource),
      "剧集行不能按未确认的来源季选季")

    let tmdbSeason = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "TMDB 剧集", type: "电视剧", year: "2026",
      season: 3)
    XCTAssertEqual(
      MediaActionHandler.tmdbJumpTarget(for: tmdbSeason, tmdbId: 456).season, 3,
      "TMDB 主身份的季号就是 TMDB 季")
  }

  func testSystemViewExposesTMDBPreloadToggleAndDescription() throws {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(
      contentsOf: repositoryRoot.appendingPathComponent("MoviePilot-TV/Views/Pages/SystemView.swift")
    )

    XCTAssertTrue(source.contains("预加载 TMDB 详情"))
    XCTAssertTrue(source.contains("viewModel.preloadTMDBDetails"))
    XCTAssertTrue(source.contains("case (.root, .preloadTMDBDetails):"))
  }
}
