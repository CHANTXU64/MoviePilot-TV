import XCTest

@testable import MoviePilot_TV

final class TMDBDetailPreloadTests: XCTestCase {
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
    let viewModel = SystemViewModel()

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

    let target = await MediaActionHandler().getTMDBJumpTarget(for: source, targetTmdbId: 101)
    let resolvedTarget = try XCTUnwrap(target)
    let entry = ImageNavigationEntry(
      route: .media(resolvedTarget),
      loadingPosterURL: source.imageURLs.poster
    )

    XCTAssertEqual(resolvedTarget.tmdb_id, 101)
    XCTAssertNil(resolvedTarget.poster_path)
    XCTAssertNil(resolvedTarget.backdrop_path)
    XCTAssertEqual(entry.loadingPosterURL, source.imageURLs.poster)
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

  /// 冷态长按自带 tmdb_id 的豆瓣卡片：目标带来源信息；传入预载名称识别得到的裸 tmdbId 时不带。
  @MainActor
  func testItemTMDBIDCarriesRouteOriginButBarePreloadIDDoesNot() async throws {
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")
    let handler = MediaActionHandler()

    let direct = await handler.getTMDBJumpTarget(for: item)
    let bare = await handler.getTMDBJumpTarget(for: item, targetTmdbId: 789)

    XCTAssertEqual(direct?.tmdb_id, 456)
    XCTAssertEqual(direct?.tmdbRouteOrigin?.source, "douban")
    XCTAssertEqual(direct?.tmdbRouteOrigin?.mediaID, "123")
    XCTAssertEqual(direct?.tmdbRouteOrigin?.tmdbID, 456)
    XCTAssertEqual(bare?.tmdb_id, 789)
    XCTAssertNil(bare?.tmdbRouteOrigin, "名称识别/预载给出的裸 tmdbId 不能挂来源")
  }

  /// 插件等非豆瓣/Bangumi/AniList 来源自带 tmdb_id 时也不挂来源。
  @MainActor
  func testNonBuiltInSourceTMDBIDDoesNotCarryRouteOrigin() async throws {
    let item = MediaInfo(
      tmdb_id: 456, mediaid_prefix: "myplugin", media_id: "x-1",
      title: "插件电影", type: "电影")

    let target = await MediaActionHandler().getTMDBJumpTarget(for: item)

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
    let jumpTarget = await MediaActionHandler().getTMDBJumpTarget(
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
    XCTAssertTrue(source.contains("case .preloadTMDBDetails:"))
  }
}
