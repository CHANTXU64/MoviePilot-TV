import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// 订阅页怎么判断一条订阅「现在怎么样」，以及摘要、最近活动和剧集格子怎么由后端数据得出。
@MainActor
final class SubscriptionStatusTests: XCTestCase {
  /// 2026-12-24 20:00（上海时间），周四。
  private let now = Date(timeIntervalSince1970: 1_798_113_600)
  private let today = "2026-12-24"

  private func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
    try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
  }

  private func show(_ fields: [String: Any] = [:]) throws -> Subscribe {
    try decode(Subscribe.self, [
      "id": 1, "name": "某剧", "type": "电视剧", "year": "2026", "season": 1, "media_source": "tmdb", "media_id": "100",
      "state": "R", "total_episode": 12, "lack_episode": 12, "start_episode": 1, "note": [Int](),
    ].merging(fields) { $1 })
  }

  private func movie(_ fields: [String: Any] = [:]) throws -> Subscribe {
    try decode(Subscribe.self, [
      "id": 2, "name": "某片", "type": "电影", "year": "2025", "media_source": "tmdb", "media_id": "200", "state": "R",
    ].merging(fields) { $1 })
  }

  private func task(_ media: [String: Any], _ fields: [String: Any] = [:]) throws -> SubscriptionDownloadTask {
    try decode(SubscriptionDownloadTask.self, ["media": media, "state": "downloading"].merging(fields) { $1 })
  }

  private func loaded(_ days: [(String, [Int])], id: Int = 1) -> SubscriptionAirings {
    .loaded([id: days.map { SubscriptionAiring(date: $0.0, episodes: $0.1) }])
  }

  private func status(
    _ subscribe: Subscribe, downloads: [SubscriptionDownloadTask]? = [], airings: SubscriptionAirings = .unavailable
  ) -> SubscriptionStatus {
    .resolve(subscribe, downloads: downloads, airings: airings, now: now)
  }

  func testClockUsesShanghaiDays() {
    XCTAssertEqual(SubscriptionCalendarClock.key(for: now), today)
    let texts = [0, 1, 2, 3, 4, 6, 7].map {
      SubscriptionCalendarClock.upcomingText(SubscriptionCalendarClock.key(byAdding: $0, to: today)!, today: today)
    }
    XCTAssertEqual(texts, ["今天", "明天", "后天", "大后天", "周一", "周三", "12月31日"])
    XCTAssertEqual(SubscriptionCalendarClock.pastDayText("2025-12-23", today: today), "2025年12月23日")
    XCTAssertEqual(SubscriptionCalendarClock.pastDayTitle("2026-12-21", today: today), "12月21日 周一")
  }

  // MARK: - 状态

  func testMissingAiredEpisodesAreReported() throws {
    let airings = loaded([("2026-12-17", [6]), ("2026-12-24", [7]), ("2026-12-31", [8])])
    // 1–4 已下载，5、6 播过了没有；7 今天播，不算缺。
    XCTAssertEqual(
      status(try show(["note": [1, 2, 3, 4], "lack_episode": 8]), airings: airings),
      .noResource(missing: SubscriptionMissingEpisodes(numbers: [5, 6], isExact: true)))
    // 播过的都有了，等今天这集。
    XCTAssertEqual(
      status(try show(["note": Array(1...6), "lack_episode": 6]), airings: airings), .upcoming(day: "今天", episodes: [7]))
    // 今天的也提前下好了，等下一集。
    XCTAssertEqual(
      status(try show(["note": Array(1...7), "lack_episode": 5]), airings: airings),
      .upcoming(day: "12月31日", episodes: [8]))
    // 从第 6 集开始订阅，前面的不算缺。
    XCTAssertEqual(
      status(try show(["start_episode": 6, "note": [6], "lack_episode": 6]), airings: airings),
      .upcoming(day: "今天", episodes: [7]))
    // 刚建好还没搜过，不急着说没有资源。
    XCTAssertEqual(status(try show(["state": "N"]), airings: airings).group, .waiting)
  }

  /// 订阅之前媒体库里就有的集不在 `note` 里，只体现在缺失集数上：不能把它们报成没下到。
  func testEpisodesAlreadyInLibraryAreNotReportedMissing() throws {
    let airings = loaded([("2026-12-17", [6]), ("2026-12-31", [7])])
    XCTAssertEqual(
      status(try show(["note": [Int](), "lack_episode": 6]), airings: airings), .upcoming(day: "12月31日", episodes: [7]))
    guard case .noResource(let missing?) = status(try show(["note": [Int](), "lack_episode": 8]), airings: airings) else {
      return XCTFail("播出 6 集只有 4 集，应提示没有合适资源")
    }
    XCTAssertEqual(missing.numbers.count, 2)
    XCTAssertFalse(missing.isExact)
  }

  func testBestVersionCountsAsDownloaded() throws {
    let airings = loaded([("2026-12-17", [2])])
    let subscribe = try show([
      "total_episode": 2, "lack_episode": 0, "best_version": 1, "episode_priority": ["1": 90, "2": 80],
    ])
    XCTAssertEqual(status(subscribe, airings: airings), .waiting(hasVersion: true))
  }

  func testMovieStatusFollowsReleaseDate() throws {
    XCTAssertEqual(
      status(try movie(), airings: loaded([("2026-12-26", [])], id: 2)), .upcoming(day: "后天", episodes: []))
    XCTAssertEqual(status(try movie(), airings: loaded([("2026-12-20", [])], id: 2)), .noResource(missing: nil))
    XCTAssertEqual(status(try movie(), airings: loaded([], id: 2)), .waiting(hasVersion: false))
  }

  func testSearchStates() throws {
    func search(_ fields: [String: Any], airings: SubscriptionAirings = .unavailable, downloads: [SubscriptionDownloadTask]? = [])
      throws -> SubscriptionStatus {
      status(try show(["execution_status": fields]), downloads: downloads, airings: airings)
    }
    XCTAssertEqual(try search(["state": "running", "phase": "searching"]), .searching)
    XCTAssertEqual(try search(["state": "queued"]), .queued(resumesAt: nil))
    XCTAssertEqual(try search(["state": "failed", "error": "站点登录失效"]), .searchFailed(reason: "站点登录失效"))
    // 结束了以 state 为准，残留的阶段不算在搜索。
    XCTAssertEqual(try search(["state": "completed", "phase": "searching"]), .waiting(hasVersion: false))
    // 站点要等一阵才写排队，两分钟内的短暂停顿仍算搜索中。
    XCTAssertEqual(
      try search(["state": "running", "phase": "waiting_site_budget", "next_run_at": "2026-12-24T12:30:00+00:00"]),
      .queued(resumesAt: now.addingTimeInterval(1800)))
    XCTAssertEqual(
      try search(["state": "running", "phase": "waiting_site_budget", "next_run_at": "2026-12-24T12:01:00Z"]), .searching)
    // 旧版没有添加数，不能当成 0；没有更新日期可对照时，0 也可能只是还没播。
    XCTAssertEqual(try search(["state": "completed"], airings: loaded([])), .waiting(hasVersion: false))
    XCTAssertEqual(try search(["state": "completed", "submitted_count": 0]), .waiting(hasVersion: false))
    XCTAssertEqual(
      try search(["state": "completed", "submitted_count": 0], airings: loaded([])), .noResource(missing: nil))
    XCTAssertEqual(try search(["state": "completed", "submitted_count": 2], downloads: nil), .submitted)
  }

  func testStatusPriority() throws {
    let downloading = try task(["type": "电视剧", "media_source": "tmdb", "media_id": "100", "season": "S01"], ["progress": 42.7])
    XCTAssertEqual(status(try show(["state": "S"]), downloads: [downloading]), .paused)
    XCTAssertEqual(status(try show(["state": "P"]), downloads: [downloading]).text(isMovie: false), "下载中 42%")
    XCTAssertEqual(status(try show(["state": "P"]), airings: .loading), .pending)
    XCTAssertEqual(status(try show(), airings: .loading), .checking)
    XCTAssertNil(SubscriptionStatus.checking.text(isMovie: false), "还没读到更新日期时不写结论")
    XCTAssertEqual(status(try show(), airings: loaded([], id: 9)), .checking, "列表比更新日期新")
    XCTAssertEqual(status(try show(), airings: .failed), .waiting(hasVersion: false))
  }

  // MARK: - 下载

  func testDownloadsMatchTheirSubscription() throws {
    let target = try show()
    XCTAssertTrue(try task(["type": "电视剧", "media_source": "tmdb", "media_id": "100", "season": "S01"]).belongs(to: target))
    XCTAssertTrue(try task(["type": "电视剧", "tmdbid": 100, "season": "S01-S03"]).belongs(to: target), "旧版只有 tmdbid")
    XCTAssertTrue(try task(["type": "电视剧", "title": "某剧"]).belongs(to: target), "没有编号时按片名")
    XCTAssertFalse(try task(["type": "电视剧", "tmdbid": 100, "season": 2]).belongs(to: target))
    XCTAssertFalse(try task(["type": "电影", "tmdbid": 100]).belongs(to: target))
    XCTAssertFalse(try task(["type": "电视剧", "tmdbid": 101, "title": "某剧"]).belongs(to: target), "编号不同，片名相同也不算")
    XCTAssertThrowsError(try decode(SubscriptionDownloadTask.self, ["title": "手动添加的种子"]))
  }

  func testDownloadProgressIsWeightedBySize() throws {
    let media: [String: Any] = ["type": "电视剧", "tmdbid": 100]
    let small = try task(media, ["progress": 100, "size": 1000, "left_time": "2时10分5秒"])
    let large = try task(media, ["progress": 20, "size": 3000, "state": "paused"])
    XCTAssertEqual(SubscriptionDownloadProgress([small, large])?.percent, 40)
    XCTAssertEqual(SubscriptionDownloadProgress([small, large])?.isPaused, false)
    XCTAssertEqual(SubscriptionDownloadProgress([small])?.timeLeft, "2 小时 10 分")
    XCTAssertEqual(SubscriptionDownloadProgress([large])?.isPaused, true)
    XCTAssertNil(SubscriptionDownloadProgress([]))
  }

  // MARK: - 摘要

  private func card(_ subscribe: Subscribe, _ status: SubscriptionStatus, trial: EpisodeTrialState? = nil) -> SubscriptionCardItem {
    SubscriptionCardItem(subscribe: subscribe, status: status, trial: trial)
  }

  func testSummaryCountsEachCardOnceAndHidesEmptyTiles() throws {
    let cards = [
      card(try show(), .upcoming(day: "今天", episodes: [7, 8])),
      card(try show(["id": 3, "name": "另一部"]), .noResource(missing: nil)),
      card(try show(["id": 4]), .noResource(missing: nil), trial: .active),
      card(try movie(), .waiting(hasVersion: false)),
    ]
    let summary = SubscriptionSummary(cards: cards, type: .all)
    XCTAssertEqual(summary.tiles.map(\.title), ["全部订阅", "没有合适资源", "搜索和下载", "等待中"])
    XCTAssertEqual(summary.tiles.map(\.count), [4, 1, 1, 2])
    XCTAssertEqual(summary.tiles.map(\.detail), ["剧 3，电影 1", "另一部", "某剧", "今天更新 2 集"])
    XCTAssertTrue(summary.hasBothTypes)
    XCTAssertEqual(SubscriptionSummary(cards: cards, type: .movie).tiles.map(\.count), [1, 1])
    XCTAssertEqual(cards[0].subtitle, "第 1 季 · 0/12 集")
    XCTAssertEqual(cards[3].subtitle, "2025")
  }

  // MARK: - 状态面板

  private func event(_ kind: String, _ status: String, at time: String, counts: [String: Int] = [:], details: [String: Any] = [:])
    throws -> SubscriptionActivityEvent {
    try decode(SubscriptionActivityEvent.self, [
      "event_id": "\(kind)-\(time)", "kind": kind, "status": status, "started_at": time, "counts": counts, "details": details,
    ])
  }

  func testActivityMergesQuietChecksByDay() throws {
    let reason = "匹配到 12 个相关资源，均未通过过滤条件：不符合优先级过滤规则（8）；未包含关键字（4）"
    let events = [
      try event("refresh", "empty", at: "2026-12-24T11:00:00.123456+00:00"),
      try event("search", "empty", at: "2026-12-24T10:00:00+00:00", counts: ["related": 12, "requested_sites": 5], details: ["reason": reason]),
      try event("refresh", "empty", at: "2026-12-24T09:00:00+00:00"),
      // 上海时间已经是 24 日。
      try event("refresh", "completed", at: "2026-12-23T16:30:00Z", counts: ["submitted": 1, "related": 3]),
      try event("status", "completed", at: "2026-12-23T10:00:00Z", details: ["changes": [["field": "state", "before": "R", "after": "S"]]]),
      try event("created", "completed", at: "2026-12-21T10:00:00Z"),
      try event("unknown", "completed", at: "2026-12-21T09:00:00Z"),
    ]
    let days = SubscriptionActivityDay.days(from: events, subscribedBy: "妈妈", now: now)
    XCTAssertEqual(days.map(\.title), ["今天", "昨天", "12月21日 周一"])
    XCTAssertEqual(days[0].rows.map(\.time), ["19:00", "18:00", "00:30"])
    XCTAssertEqual(days[0].rows.map(\.text), [
      "检查了 2 次新资源，没有这部", "搜索了 5 个站点，找到 12 个资源，都不合适", "检查新资源，添加了 1 个下载",
    ])
    XCTAssertEqual(days[0].rows[1].notes, ["不符合优先级过滤规则 8 个", "未包含关键字 4 个"])
    XCTAssertEqual(days[1].rows.map(\.text), ["暂停订阅"])
    XCTAssertEqual(days[2].rows.map(\.text), ["妈妈新建订阅"])
  }

  func testExplanationSaysWhatIsMissingAndWhy() throws {
    let search = try event("search", "empty", at: "2026-12-24T10:00:00Z", counts: ["related": 12])
    let exact = SubscriptionStatus.noResource(missing: SubscriptionMissingEpisodes(numbers: [23, 24], isExact: true))
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), exact), latestSearch: search).detail,
      "第 23、24 集已经播出，还没有下载到。最近一次搜索找到 12 个资源，都不符合订阅条件。MoviePilot 会继续自动检查。")
    let counted = SubscriptionStatus.noResource(missing: SubscriptionMissingEpisodes(numbers: [5, 6], isExact: false))
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), counted), latestSearch: nil).detail,
      "有 2 集已经播出，还没有下载到。MoviePilot 会继续自动检查。")
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), .upcoming(day: "今天", episodes: [6])), latestSearch: nil).headline,
      "今天更新第 6 集")
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try movie(), .waiting(hasVersion: false)), latestSearch: search).detail,
      "最近一次搜索找到 12 个资源，都不符合订阅条件。有合适的资源后会自动下载。")
    XCTAssertEqual(SubscriptionEpisodeText.list([1, 2, 3, 5, 7, 9]), "第 1–3、5、7 集等 6 集")
  }

  func testActionsPutSearchFirstOnlyWhenSomethingIsWrong() {
    XCTAssertEqual(
      SubscriptionStatusSheet.actions(for: .searchFailed(reason: nil), canViewDetails: true, canSubscribe: true).first, .search)
    XCTAssertEqual(
      SubscriptionStatusSheet.actions(for: .paused, canViewDetails: true, canSubscribe: true),
      [.detail, .search, .edit, .toggle])
    XCTAssertEqual(
      SubscriptionStatusSheet.actions(for: .paused, canViewDetails: false, canSubscribe: true), [.search, .edit, .toggle])
  }

  func testEpisodeGridStates() throws {
    let dates = [1: "2026-12-10", 2: "2026-12-17", 3: today, 4: "2026-12-31"]
    let grid = try XCTUnwrap(SubscriptionEpisodeGrid(
      try show(["total_episode": 5, "lack_episode": 4, "note": [1]]), airDates: dates, obtained: nil, today: today))
    XCTAssertEqual(grid.cells.map(\.state), [.obtained, .overdue, .airingToday, .upcoming, .upcoming])

    // 库里原有的集只知道数量：没核对文件前不画，核对后按实际的集画。
    let inLibrary = try show(["total_episode": 5, "lack_episode": 3])
    XCTAssertNil(SubscriptionEpisodeGrid(inLibrary, airDates: dates, obtained: nil, today: today))
    XCTAssertEqual(
      SubscriptionEpisodeGrid(inLibrary, airDates: dates, obtained: [1, 2], today: today)?.cells.prefix(2).map(\.state),
      [.obtained, .obtained])
  }

  /// 几百集的长剧只列当前一段，要包含最近播出的集。
  func testLongShowsOnlyListCurrentEpisodes() throws {
    let recorded = Array(1...300)
    let grid = try XCTUnwrap(SubscriptionEpisodeGrid(
      try show(["total_episode": 400, "lack_episode": 100, "note": recorded]), airDates: [301: "2026-12-20"],
      obtained: nil, today: today))
    XCTAssertEqual(grid.cells.count, 60)
    XCTAssertEqual(grid.cells.first { $0.state == .overdue }?.id, 301)
    XCTAssertEqual(grid.rangeText, "只列出第 254–313 集")
  }

  /// 左栏按最长的内容排也要放得进面板：片名两行、结论两行、原因最长，再加四个按钮。
  func testLongestSidebarFitsTheSheet() throws {
    func height<V: View>(_ view: V) -> CGFloat {
      UIHostingController(rootView: view.frame(width: SubscriptionStatusSheet.sidebarWidth))
        .sizeThatFits(in: CGSize(width: SubscriptionStatusSheet.sidebarWidth, height: 3000)).height
    }
    let button = height(
      SheetActionButton(title: "搜索订阅", systemImage: AppSymbol.search, loadingTitle: "", isLoading: false) {}
        .applySheetStyles())
    let title = height(Text("很长很长很长很长很长很长很长很长很长的片名").font(.headline).lineLimit(2))
    let caption = height(Text("第 1 季").font(.caption))
    let headline = height(Text("没有合适资源").font(.body.bold()))
    let detail = height(
      Text("第 1–3、5、7 集等 12 集已经播出，还没有下载到。最近一次搜索找到 12 个资源，都不符合订阅条件。MoviePilot 会继续自动检查。")
        .font(.caption))
    let text = title + 16 + caption * 2 + 8 + 32 + headline + 12 + detail
    let available = ReadingSheetLayout.sheetHeight - ReadingSheetLayout.verticalPadding * 2
    XCTAssertLessThanOrEqual(text + 24 + button * 4 + 20 * 3, available)
  }
}
