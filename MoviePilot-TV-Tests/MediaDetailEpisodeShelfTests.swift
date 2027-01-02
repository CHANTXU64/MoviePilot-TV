import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaDetailEpisodeShelfTests: XCTestCase {
  private func season(_ number: Int?, episodeCount: Int? = nil) -> TmdbSeason {
    var fields = [String: Int]()
    fields["season_number"] = number
    fields["episode_count"] = episodeCount
    return try! JSONDecoder().decode(
      TmdbSeason.self,
      from: JSONSerialization.data(withJSONObject: fields))
  }

  /// 剧集行初始季：同一部 TMDB 剧集时提示优先，没有提示用 TMDB 主身份自带的季号；
  /// 完整详情不带季号也不影响。其他主来源的季号是来源季，不当 TMDB 季。
  func testNavigationSeasonUsesHintThenTMDBPrimarySeason() {
    let wholeSeries = MediaInfo(tmdb_id: 456, source: "themoviedb", type: "电视剧")
    func tmdbRoute(season: Int?, hint: Int? = nil, tmdbID: Int = 456) -> MediaInfo {
      var media = MediaInfo(tmdb_id: tmdbID, source: "themoviedb", type: "电视剧", season: season)
      media.tmdbSeasonHint = hint
      return media
    }

    XCTAssertEqual(
      MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: tmdbRoute(season: 3)), 3,
      "TMDB 卡片没有提示时用自带季号")
    XCTAssertEqual(
      MediaDetailEpisodeSeasons.navigationSeason(
        for: wholeSeries, routeMedia: tmdbRoute(season: 3, hint: 1)), 1,
      "明确的提示优先")
    XCTAssertEqual(
      MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: tmdbRoute(season: 0)), 0,
      "第 0 季也是明确的季")
    XCTAssertNil(
      MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: tmdbRoute(season: -1)))
    XCTAssertNil(
      MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: tmdbRoute(season: nil)))
    XCTAssertNil(
      MediaDetailEpisodeSeasons.navigationSeason(
        for: wholeSeries, routeMedia: tmdbRoute(season: 3, tmdbID: 789)),
      "不是同一部剧不沿用")

    let doubanSeason = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123", type: "电视剧", season: 2)
    XCTAssertNil(
      MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: doubanSeason),
      "豆瓣卡片的季号是来源季，不当 TMDB 季")
    let movie = MediaInfo(tmdb_id: 456, source: "themoviedb", type: "电影", season: 2)
    XCTAssertNil(MediaDetailEpisodeSeasons.navigationSeason(for: movie, routeMedia: movie))
  }

  /// 主屏推荐卡片的深链只带 season、没有提示：完整详情到了以后仍停在卡片那一季。
  func testTopShelfSeasonCardKeepsSeasonAfterFullDetail() throws {
    let payload = TopShelfRoutePayload(
      entryOrigin: .recommend, source: "themoviedb",
      mediaID: nil, mediaIDPrefix: nil, tmdbID: 456, doubanID: nil, bangumiID: nil,
      anilistID: nil, imdbID: nil, tvdbID: nil, title: "测试剧", type: "电视剧",
      year: "2026", season: 3, posterPath: nil, collectionID: nil)
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload))
    XCTAssertNil(route.media.tmdbSeasonHint)
    let fullDetail = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")

    XCTAssertEqual(
      MediaDetailEpisodeSeasons.navigationSeason(for: fullDetail, routeMedia: route.media), 3)
  }

  func testSelectableSeasonsPutSpecialsLastAndDropInvalidOrDuplicate() {
    let result = MediaDetailEpisodeSeasons.selectable(
      [season(2), season(0), season(nil), season(-1), season(1), season(2)])
    XCTAssertEqual(result.compactMap(\.season_number), [1, 2, 0])
  }

  func testSeasonDisplayOrderPutsSpecialsThenMissingNumbersLast() {
    let result = SeasonDisplayOrder.sorted([season(nil), season(0), season(3), season(1)])
    XCTAssertEqual(result.map(\.season_number), [1, 3, 0, nil])
  }

  func testCurrentSeasonPrefersUserChoiceThenDetailSeasonThenFirstRegularSeason() {
    XCTAssertEqual(MediaDetailEpisodeSeasons.current(selected: 2, preferred: 3, available: [0, 1, 2, 3]), 2)
    XCTAssertEqual(MediaDetailEpisodeSeasons.current(selected: 9, preferred: 3, available: [0, 1, 2, 3]), 3)
    XCTAssertEqual(MediaDetailEpisodeSeasons.current(selected: nil, preferred: nil, available: [0, 1, 2]), 1)
    XCTAssertEqual(MediaDetailEpisodeSeasons.current(selected: nil, preferred: nil, available: [0]), 0)
    XCTAssertNil(MediaDetailEpisodeSeasons.current(selected: nil, preferred: 1, available: []))
  }

  /// 来源卡片的季优先于媒体库最新季；确认过 TMDB 季时仍以确认季为准。
  func testInitialSeasonOnlyUsesConfirmedNavigationSeason() {
    let detail = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")
    var unconfirmed = detail
    unconfirmed.tmdbRouteOrigin = TMDBRouteOrigin(
      source: "douban", mediaID: "123", sourceType: "tv", tmdbID: 456,
      tmdbType: "tv", tmdbSeason: nil, sourceSeason: 2)

    XCTAssertNil(
      MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: unconfirmed),
      "未确认季时不能用来源卡片的第 2 季选季")
    XCTAssertNil(MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: detail))

    var confirmed = unconfirmed
    confirmed.tmdbSeasonHint = 3
    XCTAssertEqual(
      MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: confirmed), 3,
      "确认季优先")

    let otherDetail = MediaInfo(
      tmdb_id: 789, source: "themoviedb", title: "另一部剧", type: "电视剧")
    XCTAssertNil(
      MediaDetailEpisodeSeasons.initialSeason(for: otherDetail, routeMedia: confirmed),
      "详情不是同一部剧时不能用导航季")

    var movie = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "电影", type: "电影")
    movie.tmdbRouteOrigin = TMDBRouteOrigin(
      source: "douban", mediaID: "123", sourceType: "movie", tmdbID: 1,
      tmdbType: "movie", tmdbSeason: nil, sourceSeason: 2)
    XCTAssertNil(MediaDetailEpisodeSeasons.initialSeason(for: movie, routeMedia: movie))
  }

  func testRowHintFindsEpisodeByTMDBIDThenByNumber() {
    let episodes = MoviePilotEpisode.list(
      [TmdbEpisode(id: 501, episodeNumber: 1), TmdbEpisode(id: 502, episodeNumber: 2), TmdbEpisode(id: nil, episodeNumber: 3)],
      season: 2)
    XCTAssertEqual(EpisodeRowHint(season: 2, tmdbEpisodeID: 502, episodeNumber: 9).episode(in: episodes)?.index, 1)
    XCTAssertEqual(EpisodeRowHint(season: 2, tmdbEpisodeID: 999, episodeNumber: 3).episode(in: episodes)?.index, 2)
    XCTAssertNil(EpisodeRowHint(season: 1, episodeNumber: 3).episode(in: episodes), "季对不上不停")
    XCTAssertNil(EpisodeRowHint(season: 2).episode(in: episodes), "只指定季时不停在某一集")
  }

  func testSeasonPageTitleListsSpecialsAfterTheRegularRange() {
    XCTAssertEqual(SubscribeSeasonContentView.seasonPageTitle(0..<3, numbers: [1, 2, 3]), "1–3 季")
    XCTAssertEqual(SubscribeSeasonContentView.seasonPageTitle(100..<103, numbers: [101, 102, 0]), "101–102 季 · 特别篇")
    XCTAssertEqual(SubscribeSeasonContentView.seasonPageTitle(100..<103, numbers: [102, 101, 0]), "第 101–103 项")
  }

  func testLeadingScrollAnchorKeepsTheSafeAreaMargin() {
    let anchor = EpisodeCardLayout.leadingScrollAnchor(cardWidth: 410, rowWidth: 1920)
    XCTAssertEqual(anchor.x * (1920 - 410), 81, accuracy: 0.001, "滚到最左边后卡片左边留 81pt")
  }

  func testExpandIsAvailableForMultipleSeasonsOrMoreThanTenEpisodes() {
    XCTAssertFalse(MediaDetailEpisodeSeasons.canExpand(seasons: [season(1, episodeCount: 10)], loadedEpisodeCount: 10))
    XCTAssertTrue(MediaDetailEpisodeSeasons.canExpand(seasons: [season(1, episodeCount: 11)], loadedEpisodeCount: 0))
    XCTAssertTrue(MediaDetailEpisodeSeasons.canExpand(seasons: [season(1)], loadedEpisodeCount: 11))
    XCTAssertTrue(MediaDetailEpisodeSeasons.canExpand(seasons: [season(1), season(2)], loadedEpisodeCount: 0))
  }

  /// 行头左边只有文字标题时没有选季按钮，下移要跳过行头直接进集卡片。
  func testHeaderShowsSeasonControlsOnlyWithMoreThanOneKnownSeason() {
    XCTAssertTrue(EpisodeShelfHeader.showsSeasonControls(seasonNumber: 1, seasonCount: 2))
    XCTAssertTrue(EpisodeShelfHeader.showsSeasonControls(seasonNumber: 0, seasonCount: 3))
    XCTAssertFalse(EpisodeShelfHeader.showsSeasonControls(seasonNumber: 1, seasonCount: 1))
    XCTAssertFalse(EpisodeShelfHeader.showsSeasonControls(seasonNumber: 1, seasonCount: 0))
    XCTAssertFalse(EpisodeShelfHeader.showsSeasonControls(seasonNumber: nil, seasonCount: 3))
  }

  /// 跳过行头后停在本行当前看着的那一集（聚焦过的单集，或开始浏览前的续播位置）；
  /// 它不在当前页时停当前页第一集，不写一个本页没有的焦点值。
  func testHeaderFocusEntryStopsAtThePreferredEpisodeOrTheFirstOfThePage() {
    let episodes = MoviePilotEpisode.list(
      (1...60).map { TmdbEpisode(id: 500 + $0, episodeNumber: $0) }, season: 1)
    let page = episodes[50..<60]

    let rowID = EpisodeShelfHeader.RowID(groupID: nil, firstEpisodeID: page.first?.id)
    let anchor = EpisodeShelfHeader.Anchor(rowID: rowID, episodeID: episodes[55].id)
    XCTAssertEqual(
      EpisodeShelfHeader.entryTarget(rowID: rowID, anchor: nil, hintedID: nil, page: page), episodes[50].id)
    XCTAssertEqual(
      EpisodeShelfHeader.entryTarget(rowID: rowID, anchor: anchor, hintedID: nil, page: page), episodes[55].id)
    XCTAssertEqual(
      EpisodeShelfHeader.entryTarget(rowID: rowID, anchor: nil, hintedID: episodes[3].id, page: page),
      episodes[50].id, "目标不在当前页时停当前页第一集")
    XCTAssertNil(
      EpisodeShelfHeader.entryTarget(rowID: rowID, anchor: anchor, hintedID: nil, page: episodes[0..<0]))
  }

  func testHeaderFocusRejectsAnOldGroupAnchorEvenWhenEpisodeIDsStillMatch() {
    let episodes = MoviePilotEpisode.list(
      (1...10).map { TmdbEpisode(id: 500 + $0, episodeNumber: $0) }, season: 1)
    let page = episodes[...]
    let oldGroup = EpisodeShelfHeader.RowID(groupID: "previous", firstEpisodeID: page.first?.id)
    let newGroup = EpisodeShelfHeader.RowID(groupID: "current", firstEpisodeID: page.first?.id)
    let oldAnchor = EpisodeShelfHeader.Anchor(rowID: oldGroup, episodeID: episodes[8].id)

    XCTAssertEqual(
      EpisodeShelfHeader.entryTarget(rowID: newGroup, anchor: oldAnchor, hintedID: nil, page: page),
      episodes[0].id)
  }

  /// 观看进度更新时，焦点停在行头按钮上也不能把横排拉走。
  func testRowHintIsIgnoredWhileUserIsOnTheRow() {
    let applied = EpisodeRowHint(season: 1, episodeNumber: 3)
    let next = EpisodeRowHint(season: 1, episodeNumber: 4)
    func adopts(
      _ hint: EpisodeRowHint?, card: Bool = false, season: Bool = false, header: Bool = false,
      selectedSeason: Bool = false
    ) -> Bool {
      EpisodeShelfHeader.adoptsRowHint(
        hint, applied: applied, focusesCard: card, focusesSeason: season, focusesHeaderControl: header,
        hasSelectedSeason: selectedSeason)
    }

    XCTAssertTrue(adopts(next), "尚未浏览的横排可跟随最新观看进度")
    XCTAssertFalse(adopts(applied), "提示没变时不重复采用")
    XCTAssertFalse(adopts(next, card: true))
    XCTAssertFalse(adopts(next, season: true))
    XCTAssertFalse(adopts(next, header: true), "操作行头按钮时横排不跟着观看进度移动")
    XCTAssertFalse(adopts(next, selectedSeason: true), "已有浏览位置，离开横排也不再跟随")
  }

  func testSingleSeasonHeroEntersEpisodesAtTheBrowseOrResumeAnchorEvenWithoutAHeader() {
    for hasControls in [true, false] {
      XCTAssertTrue(EpisodeShelfHeader.prefersEpisode(
        showsHeader: false, seasonNumber: 1, seasonCount: 1, hasHeaderControls: hasControls))
      XCTAssertFalse(EpisodeShelfHeader.prefersEpisode(
        showsHeader: false, seasonNumber: 1, seasonCount: 2, hasHeaderControls: hasControls))
    }
  }

  /// 只有行头右边有按钮、左边没有选季控件时，移进这一行才跳过行头。
  func testFocusDownRedirectOnlyWhenTheHeaderHasControlsButNoSeasonPicker() {
    XCTAssertTrue(EpisodeShelfHeader.prefersEpisode(showsHeader: true, seasonNumber: 1, seasonCount: 1, hasHeaderControls: true))
    XCTAssertTrue(EpisodeShelfHeader.prefersEpisode(showsHeader: true, seasonNumber: nil, seasonCount: 3, hasHeaderControls: true))
    XCTAssertFalse(
      EpisodeShelfHeader.prefersEpisode(showsHeader: true, seasonNumber: 1, seasonCount: 1, hasHeaderControls: false),
      "行头只有文字标题时本来就直接进卡片")
    XCTAssertFalse(
      EpisodeShelfHeader.prefersEpisode(showsHeader: true, seasonNumber: 1, seasonCount: 2, hasHeaderControls: true),
      "有选季控件时照常进入行头")
  }

  /// 移进这一行时由系统默认焦点直接落到入口那一集，不在落地后用代码转交（转交会让系统补滚一次，
  /// 盖掉详情页的按行滚动）。锚点由横排自己持有，随 `.id` 重建清空后再报给行容器。
  /// 只钉住接线，Focus Engine 的实际落点和重建时序仍需模拟器/真机验收。
  func testEpisodeShelfEntersThroughDefaultFocusInSource() throws {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let source = try String(
      contentsOf: repositoryRoot.appendingPathComponent("MoviePilot-TV/Views/Components/EpisodeShelf.swift"),
      encoding: .utf8)
    let start = try XCTUnwrap(source.range(of: "struct EpisodeShelf<Controls: View, Card: View>: View {"))
    let end = try XCTUnwrap(source.range(of: "private var header: some View {", range: start.upperBound..<source.endIndex))
    let shelf = source[start.lowerBound..<end.lowerBound]

    XCTAssertFalse(shelf.contains("FocusRedirector("), "不再落地后用代码转交焦点")
    XCTAssertTrue(
      shelf.contains(".focusLiftRow(cardImageSize: EpisodeCardLayout.stillSize)")
        && shelf.contains(".defaultFocus(focus, defaultFocus, priority: .userInitiated)"),
      "用户移进这一行由系统默认焦点落到入口那一集")

    let contentStart = try XCTUnwrap(source.range(of: "private var row: some View {"))
    let statusStart = try XCTUnwrap(
      source.range(of: "case .status", range: contentStart.upperBound..<source.endIndex))
    let episodeRow = source[contentStart.upperBound..<statusStart.lowerBound]
    XCTAssertTrue(
      shelf.contains("EpisodeShelfHeader.RowID(groupID: groupID, firstEpisodeID: content.episodes.first?.id)")
        && episodeRow.contains(".id(rowID)"),
      "横排以当前剧集组和页首集为身份，组或页改变时重建")
    XCTAssertTrue(
      episodeRow.contains("else if rowAnchor?.rowID == rowID") && episodeRow.contains("rowAnchor = nil"),
      "横排上报空锚点时只清除同一横排的副本")

    let rowStart = try XCTUnwrap(source.range(of: "struct EpisodeShelfRow<Card: View>: View {"))
    let rowEnd = try XCTUnwrap(source.range(of: "var body: some View {", range: rowStart.upperBound..<source.endIndex))
    XCTAssertTrue(
      source[rowStart.upperBound..<rowEnd.lowerBound].contains("@State private var imageAnchorID"),
      "锚点跟着横排的身份走，换页、换剧集组重建时清空")
    XCTAssertFalse(source.contains("$rowAnchor"), "行容器只读副本，不把锚点写回横排")
  }

  func testSeasonChipLimitFollowsWhatElseIsInTheHeader() {
    func seasons(_ count: Int) -> [String] { (1..<count).map { "第 \($0) 季" } + ["特别篇"] }
    for (limit, count) in [(SeasonChipLimit.standard, 7), (.grid, 5), (.crowdedShelf, 4)] {
      XCTAssertTrue(limit.allows(seasons(count)), "\(limit)")
      XCTAssertFalse(limit.allows(seasons(count + 1)), "\(limit)：特别篇也算一季")
      let longNames = Array(repeating: "东海篇 · 罗格镇与颠倒山之前的故事", count: 3)
      XCTAssertFalse(limit.allows(longNames), "\(limit)")
    }
  }

  func testLargeSeasonMenuGroupsKeepSpecialsAndEverySeasonReachable() {
    let special = EpisodeSeasonOption(id: 0, title: "特别篇", number: 0)
    let regular = (1...1_003).map { EpisodeSeasonOption(id: $0, title: "第 \($0) 季", number: $0) }
    XCTAssertTrue(MediaDetailEpisodeSeasons.menuGroups(regular.prefix(49) + [special]).isEmpty)
    XCTAssertEqual(MediaDetailEpisodeSeasons.menuGroups(regular.prefix(50) + [special]).count, 2)

    let groups = MediaDetailEpisodeSeasons.menuGroups(regular + [special])
    XCTAssertEqual(groups.first?.title, "第 1–50 季")
    XCTAssertEqual(groups.dropLast().last?.title, "第 1001–1003 季")
    XCTAssertNil(groups.last?.title, "特别篇单独一组，放在最后")
    XCTAssertTrue(groups.allSatisfy { $0.options.count <= 50 })
    XCTAssertEqual(groups.flatMap(\.options).map(\.value), Array(1...1_003) + [0])
  }

  func testLibraryMenuUsesSeasonNumbersInsteadOfOffsetsAndKeepsUnnumberedSeasons() {
    var choices = (0..<51).map { EpisodeSeasonOption(id: $0, title: "正片", number: $0 + 1) }
    choices.append(.init(id: 51, title: "花絮", number: nil))
    choices.append(.init(id: 52, title: "特别篇", number: 0))
    let groups = MediaDetailEpisodeSeasons.menuGroups(choices)
    XCTAssertEqual(groups.first?.title, "第 1–50 季")
    XCTAssertEqual(groups.last?.options.map(\.value), [52])
    XCTAssertEqual(groups.flatMap(\.options).map(\.value), Array(0...52))
  }

  func testEpisodePagesCoverAllEpisodesAndExpansionOpensTheContainingRange() {
    for count in 0...130 {
      let pages = DetailPageRanges.episodeShelf(count: count)
      XCTAssertEqual(pages.flatMap { $0 }, Array(0..<count))
    }
    let count = 226
    let shelfPages = DetailPageRanges.episodeShelf(count: count)
    let gridPages = DetailPageRanges.ranges(count: count, size: 100)

    XCTAssertEqual(gridPages.flatMap { $0 }, Array(0..<count))
    XCTAssertEqual(shelfPages[7], 140..<160)
    XCTAssertEqual(
      DetailPageRanges.current(count: count, size: 100, offset: shelfPages[7].lowerBound),
      100..<200
    )
    XCTAssertEqual(DetailPageRanges.current(count: 51, size: 50, offset: 150), 50..<51)
    XCTAssertEqual(DetailPageRanges.current(count: 0, size: 50, offset: 3), 0..<0)
  }

  /// 最后不到 7 集并进前一页，续播到最后几集也停在合并后的那一页。
  func testEpisodeShelfMergesAShortLastPage() {
    XCTAssertEqual(DetailPageRanges.episodeShelf(count: 6), [0..<6])
    XCTAssertEqual(DetailPageRanges.episodeShelf(count: 26), [0..<26])
    XCTAssertEqual(DetailPageRanges.episodeShelf(count: 27), [0..<20, 20..<27])
    let pages = DetailPageRanges.episodeShelf(count: 45)
    XCTAssertEqual(pages, [0..<20, 20..<45])
    XCTAssertEqual(DetailPageRanges.page(containing: 44, in: pages), 20..<45)
    XCTAssertEqual(DetailPageRanges.page(containing: 19, in: pages), 0..<20)
    XCTAssertEqual(DetailPageRanges.page(containing: 90, in: pages), 20..<45)
  }

  func testPageTitleMatchesOriginalEpisodeNumbersOrUsesPositionsWhenUnordered() {
    let episodes = [101, 102, 103, 105, 104].enumerated().map { index, number in
      MoviePilotEpisode(TmdbEpisode(id: nil, episodeNumber: number), season: 1, index: index)
    }
    XCTAssertEqual(DetailPageRanges.title(for: 0..<3, numbers: episodes[0..<3].map(\.episodeNumber), unit: "集"), "101–103 集")
    XCTAssertEqual(DetailPageRanges.title(for: 3..<5, numbers: episodes[3..<5].map(\.episodeNumber), unit: "集"), "第 4–5 项")
  }

  func testCardTextFallsBackWithoutNameOrMetadata() {
    let full = MoviePilotEpisode(
      TmdbEpisode(id: 1, episodeNumber: 3, name: " 暗流 ", airDate: "2024-03-02", runtime: 46),
      season: 1, index: 2)
    XCTAssertEqual(full.eyebrow(includesRuntime: true), "第 3 集 · 46 分钟 · 2024-03-02")
    XCTAssertEqual(full.eyebrow(includesRuntime: false), "第 3 集 · 2024-03-02")
    XCTAssertEqual(full.runtimeText, "46 分钟")
    XCTAssertEqual(full.metadata, ["46 分钟", "2024-03-02"])
    XCTAssertEqual(full.displayTitle, "暗流")
    XCTAssertEqual(full.cardTitle, "第 3 集 · 暗流")

    let bare = MoviePilotEpisode(
      TmdbEpisode(id: nil, episodeNumber: 5, name: "  ", runtime: 0), season: 1, index: 4)
    XCTAssertEqual(bare.eyebrow(includesRuntime: true), "第 5 集")
    XCTAssertNil(bare.runtimeText)
    XCTAssertEqual(bare.displayTitle, "第 5 集")
  }

  func testLibraryCardShowsOnlyTheDateFromEmbyPremiereTimestamp() throws {
    let timestamp = "2007-01-08T16:00:00.0000000Z"
    let data = Data("""
      {"Id":"e3","Type":"Episode","SeriesId":"show","ParentIndexNumber":1,"IndexNumber":3,
       "RunTimeTicks":28200000000,"PremiereDate":"\(timestamp)"}
      """.utf8)
    let file = try JSONDecoder().decode(EmbyItem.self, from: data).serverItem()
    let series = LibrarySeries(server: .init(name: "Emby", destination: .init()), id: "show")
    let directory = LibraryEpisodeDirectory(series: series, read: .init(items: [file]))
    let episode = MoviePilotEpisode(library: try XCTUnwrap(directory.rows.first), index: 0)

    XCTAssertEqual(episode.eyebrow(includesRuntime: false), "第 3 集 · 2007-01-08")
    XCTAssertEqual(episode.eyebrow(includesRuntime: true), "第 3 集 · 47 分钟 · 2007-01-08")
    XCTAssertEqual(episode.metadata, ["47 分钟", "2007-01-08"])
    XCTAssertEqual(episode.airDate, timestamp)
  }

  func testCardOmitsUnrecognizedAirDate() {
    let episode = MoviePilotEpisode(
      TmdbEpisode(id: 1, episodeNumber: 3, airDate: "16:00:00", runtime: 47), season: 1, index: 2)
    XCTAssertEqual(episode.eyebrow(includesRuntime: false), "第 3 集")
    XCTAssertEqual(episode.metadata, ["47 分钟"])
  }

  func testFocusedPlatterLinesUpWithScaledStill() {
    for width in [EpisodeCardLayout.stillSize.width, EpisodeCardLayout.gridStillSize.width] {
      XCTAssertEqual(
        width + 2 * EpisodeCardLayout.platterHorizontalInset,
        width * PosterCardFocus.focusedScale(forWidth: width),
        accuracy: 0.001)
    }
  }

  func testEpisodeGroupMenuStartsWithDefaultOrderAndShowsGroupCounts() throws {
    let group = try JSONDecoder().decode(
      EpisodeGroup.self,
      from: Data(#"{"id":"group-a","name":"播出顺序","group_count":3,"episode_count":22}"#.utf8))
    let options = EpisodeGroupPickerOptions.make(
      [group], defaultSeasons: [season(0, episodeCount: 2), season(1, episodeCount: 12)])

    XCTAssertEqual(options.map(\.value), ["", "group-a"])
    XCTAssertEqual(options.map(\.detail), ["2 季 · 14 集", "3 季 · 22 集"])
  }

  func testDefaultGroupMenuOmitsUnknownCounts() {
    XCTAssertNil(EpisodeGroupPickerOptions.make([], defaultSeasons: nil).first?.detail)
    XCTAssertNil(EpisodeGroupPickerOptions.make([], defaultSeasons: []).first?.detail)
    XCTAssertEqual(
      EpisodeGroupPickerOptions.make([], defaultSeasons: [season(1), season(2, episodeCount: 8)]).first?.detail,
      "2 季")
  }

  func testGroupsWithZeroSeasonsOrEpisodesMoveBehindPopulatedGroupsInOriginalOrder() throws {
    let groups = try JSONDecoder().decode([EpisodeGroup].self, from: Data("""
      [
        {"id":"zero-seasons","name":"season4","group_count":0,"episode_count":8},
        {"id":"full-a","name":"Story Arc","group_count":5,"episode_count":66},
        {"id":"zero-episodes","name":"Director's Cut Seasons","group_count":1,"episode_count":0},
        {"id":"full-b","name":"Seasons","group_count":5,"episode_count":170}
      ]
      """.utf8))
    let mixed = EpisodeGroupPickerOptions.make(groups, defaultSeasons: [season(1, episodeCount: 0)])
    XCTAssertEqual(mixed.map(\.value), ["full-a", "full-b", "", "zero-seasons", "zero-episodes"])
    XCTAssertEqual(mixed.map(\.title), ["故事线", "季", "默认", "第 4 季", "导演剪辑版"])

    let emptyGroups = [groups[0], groups[2]]
    let allEmpty = EpisodeGroupPickerOptions.make(emptyGroups, defaultSeasons: [season(1, episodeCount: 0)])
    XCTAssertEqual(allEmpty.map(\.value), ["", "zero-seasons", "zero-episodes"])
  }

  func testEpisodeGroupTitlesOnlyShowOrderWhenTheOriginalNameIncludesIt() {
    for name in ["Digital", "DVD", "Blu-ray", "Bluray", "Production", "TV"] {
      XCTAssertFalse(EpisodeGroupDisplayFormatter.name(name).contains("顺序"), name)
      let orderName = "\(name) Order"
      XCTAssertTrue(EpisodeGroupDisplayFormatter.name(orderName).contains("顺序"), orderName)
    }
  }

  func testLongGroupMenuTitleUsesTheTitleLineAndKeepsCountsSeparate() {
    let option = PickerOption(title: "Director's Cut Seasons\nSpecial Edition", value: "cut", detail: "1 季 · 0 集")
    let title = option.singleLineMenuTitle
    XCTAssertTrue(title.hasSuffix("…"))
    XCTAssertFalse(title.contains("\n"))
    XCTAssertFalse(title.contains("1 季 · 0 集"))
    XCTAssertEqual(option.detail, "1 季 · 0 集")
    XCTAssertEqual(option.title, "Director's Cut Seasons\nSpecial Edition")
  }
}
