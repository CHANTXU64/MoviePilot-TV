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
    let target = SubscriptionCalendarTarget(
      id: id, type: id == 2 ? "电影" : "电视剧",
      identity: MediaIdentity(source: "themoviedb", mediaId: id == 2 ? "200" : "100"),
      season: id == 2 ? nil : 1, episodeGroup: nil)
    return .loaded([target: days.map { SubscriptionAiring(date: $0.0, episodes: $0.1) }])
  }

  private func status(
    _ subscribe: Subscribe, downloads: [SubscriptionDownloadTask]? = [], airings: SubscriptionAirings = .unavailable
  ) -> SubscriptionStatus {
    .resolve(subscribe, downloads: downloads, airings: airings, now: now)
  }

  func testClockFollowsGivenTimeZone() {
    let shanghai = TimeZone(secondsFromGMT: 8 * 3600)!
    let losAngeles = TimeZone(secondsFromGMT: -8 * 3600)!
    XCTAssertEqual(SubscriptionCalendarClock.key(for: now, timeZone: shanghai), today)
    XCTAssertEqual(SubscriptionCalendarClock.timeText(now, timeZone: shanghai), "20:00")
    // 同一时刻在不同时区落到对应本地日期与时分：2026-12-23T16:30:00Z 在东八区是 24 日 00:30，在西八区仍是 23 日 08:30。
    let midnightEdge = SubscriptionActivityEvent.date(from: "2026-12-23T16:30:00Z")!
    XCTAssertEqual(SubscriptionCalendarClock.key(for: midnightEdge, timeZone: shanghai), "2026-12-24")
    XCTAssertEqual(SubscriptionCalendarClock.timeText(midnightEdge, timeZone: shanghai), "00:30")
    XCTAssertEqual(SubscriptionCalendarClock.key(for: midnightEdge, timeZone: losAngeles), "2026-12-23")
    XCTAssertEqual(SubscriptionCalendarClock.timeText(midnightEdge, timeZone: losAngeles), "08:30")
    let texts = [0, 1, 2, 3, 4, 6, 7].map {
      SubscriptionCalendarClock.upcomingText(SubscriptionCalendarClock.key(byAdding: $0, to: today)!, today: today)
    }
    XCTAssertEqual(texts, ["今天", "明天", "后天", "大后天", "周一", "周三", "12月31日"])
    XCTAssertEqual(SubscriptionCalendarClock.pastDayText("2025-12-23", today: today), "2025年12月23日")
    XCTAssertEqual(SubscriptionCalendarClock.pastDayTitle("2026-12-21", today: today), "12月21日 周一")
    let days = [-3, -2, -1, 0, 1, 2, 3].map {
      SubscriptionCalendarClock.dayText(SubscriptionCalendarClock.key(byAdding: $0, to: today)!, today: today)
    }
    XCTAssertEqual(days, ["周一", "前天 周二", "昨天 周三", "今天 周四", "明天 周五", "后天 周六", "周日"])
    XCTAssertEqual(SubscriptionCalendarClock.dayText("2027-01-01", today: today, showsMonth: true), "1月 周五")
    XCTAssertEqual(
      SubscriptionCalendarClock.dayText("2027-01-01", today: "2026-12-30", showsMonth: true), "后天 周五", "放不下就不写月份")
    let title = SubscriptionCalendarClock.dayTitle("2026-12-22", today: today)
    XCTAssertEqual([title.main, title.detail], ["12月22日", "前天 周二"])
    // 每周从周一开始：12 月 21 日到 27 日是本周。
    let weeks = ["2026-12-07", "2026-12-20", "2026-12-21", "2026-12-27", "2026-12-28", "2027-01-10"].map {
      SubscriptionCalendarClock.weekText($0, today: today)
    }
    XCTAssertEqual(weeks, ["2 周前", "上周", "本周", "本周", "下周", "2 周后"])
    // 12 月 24 日是周四：12 月 14 日到 20 日是上周。
    let past = [
      "2026-12-24", "2026-12-23", "2026-12-22", "2026-12-21", "2026-12-18", "2026-12-17", "2026-12-14", "2026-12-13",
      "2026-12-01", "2026-11-23", "2026-10-31", "2026-01-01", "2025-12-25", "2025-12-24", "2024-11-30",
    ].map { SubscriptionCalendarClock.agoText($0, today: today) }
    XCTAssertEqual(past, [
      "今天", "昨天", "前天", "3 天前", "6 天前", "上周", "上周", "2 周前",
      "3 周前", "上个月", "2 个月前", "11 个月前", "1 年前", "1 年前", "2 年前",
    ])
    XCTAssertEqual(SubscriptionCalendarClock.agoText("2026-12-01", today: "2026-12-31"), "4 周前", "同一个月里不说几个月前")
  }

  // MARK: - 状态

  func testMissingAiredEpisodesAreReported() throws {
    let airings = loaded([("2026-12-17", [6]), ("2026-12-24", [7]), ("2026-12-31", [8])])
    // 1–4 已下载，5、6 播过了没有；7 今天播，不算缺。
    XCTAssertEqual(
      status(try show(["note": [1, 2, 3, 4], "lack_episode": 8]), airings: airings),
      .noResource(missing: SubscriptionMissingEpisodes.exact([5, 6])))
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
    XCTAssertEqual(missing, .atLeast(2, through: 6))
  }

  func testUnidentifiedEpisodesCannotFillAContinuousPrefixInAdditionToKnownEpisodes() throws {
    let partial = try show(["note": [5], "lack_episode": 8])
    let dates = loaded([("2026-12-17", [5]), ("2026-12-31", [6])])
    XCTAssertEqual(status(partial, airings: dates), .noResource(missing: .atLeast(1, through: 5)))
    let item = card(partial, .checking)
    let day = try XCTUnwrap(SubscriptionCalendarItem(
      card: item, airing: airing("2026-12-16", [1]), today: today))
    XCTAssertTrue(day.isEstimated)
    XCTAssertEqual(day.statusText, "推测已下载")
    XCTAssertEqual(day.missingCount, 0)
    let gap = try XCTUnwrap(SubscriptionCalendarItem(
      card: item, airing: airing("2026-12-16", [4]), today: today))
    XCTAssertEqual(gap.statusText, "推测未下载")
    XCTAssertEqual(gap.state, .missing)
    XCTAssertEqual(SubscriptionCalendarItem(
      card: item, airing: airing("2026-12-17", [5]), today: today)?.state, .obtained)
    XCTAssertNil(SubscriptionEpisodeGrid(partial, airDates: [:], obtained: [1], today: today))
    let grid = try XCTUnwrap(SubscriptionEpisodeGrid(
      partial, airDates: [:], obtained: [1, 3, 4], missing: .atLeast(1, through: 5), today: today))
    XCTAssertEqual(grid.cells.prefix(5).map(\.state), [.obtained, .overdue, .obtained, .obtained, .obtained])

    let laterStart = try show(["start_episode": 3, "note": [5, 8], "lack_episode": 7])
    XCTAssertEqual(status(laterStart, airings: dates), .noResource(missing: .atLeast(1, through: 5)))
    let estimate = try XCTUnwrap(SubscriptionCalendarItem(
      card: card(laterStart, .checking), airing: airing("2026-12-16", [2, 3, 4, 5]), today: today))
    XCTAssertEqual(estimate.episodes, [3, 4, 5])
    XCTAssertEqual(estimate.statusText, "推测缺 1 集")
    let complete = try show(["lack_episode": 0])
    XCTAssertEqual(status(complete, airings: dates), .waiting(hasVersion: true))
  }

  func testPausedExplanationAndResetConfirmationDescribeSideEffects() throws {
    let paused = try show(["state": "S", "best_version": 1])
    let explanation = SubscriptionStatusExplanation(card(paused, .paused), latestSearch: nil)
    XCTAssertTrue(explanation.detail.contains("手动搜索"))
    XCTAssertTrue(explanation.detail.contains("已有下载不受影响"))
    let reset = SubscriptionResetConfirmation.message(for: paused)
    XCTAssertTrue(reset.contains("《某剧》第 1 季"))
    XCTAssertTrue(reset.contains("订阅会同时启用"))
    XCTAssertTrue(reset.contains("总集数将恢复自动更新"))
    XCTAssertTrue(reset.contains("洗版进度"))
    XCTAssertFalse(SubscriptionResetConfirmation.message(for: try movie()).contains("总集数"))
    let active = SubscriptionResetConfirmation.message(for: try show())
    XCTAssertFalse(active.contains("启用"))
    XCTAssertFalse(active.contains("洗版"))
  }

  /// 播出过的都有了、后面还没定档：搜不到是正常的，不能报成没有资源。
  func testNothingFoundIsFineWhenEverythingAiredHasArrived() throws {
    let search: [String: Any] = ["state": "completed", "submitted_count": 0]
    let airings = loaded([("2026-12-17", [6])])
    XCTAssertEqual(
      status(try show(["note": Array(1...6), "lack_episode": 6, "execution_status": search]), airings: airings),
      .waiting(hasVersion: false))
    XCTAssertEqual(
      status(try show(["note": Array(1...5), "lack_episode": 7, "execution_status": search]), airings: airings),
      .noResource(missing: SubscriptionMissingEpisodes.exact([6])))
    // 一个日期都没查到的可能早就播完了，照样提醒。
    XCTAssertEqual(
      status(try show(["note": Array(1...5), "lack_episode": 7, "execution_status": search]), airings: loaded([])),
      .noResource(missing: nil))
  }

  func testBestVersionCountsAsDownloaded() throws {
    let airings = loaded([("2026-12-17", [2])])
    let subscribe = try show([
      "total_episode": 2, "lack_episode": 0, "best_version": 1, "episode_priority": ["1": 90, "2": 80],
    ])
    XCTAssertEqual(status(subscribe, airings: airings), .waiting(hasVersion: true))
  }

  /// 洗版刚下好一个版本，下载器里已没有任务：搜索记录还在，也要说明已经有一个版本。
  func testBestVersionStaysDownloadedAfterItsDownloadFinishes() throws {
    let search: [String: Any] = ["state": "completed", "submitted_count": 1]
    let film = try movie(["best_version": 1, "current_priority": 90, "execution_status": search])
    XCTAssertEqual(status(film), .waiting(hasVersion: true))
    let series = try show([
      "total_episode": 2, "lack_episode": 0, "best_version": 1, "episode_priority": ["1": 90, "2": 80],
      "execution_status": search,
    ])
    XCTAssertEqual(status(series), .waiting(hasVersion: true))
    XCTAssertEqual(status(try movie(["execution_status": search])), .waiting(hasVersion: false))
  }

  func testMovieStatusFollowsReleaseDate() throws {
    XCTAssertEqual(
      status(try movie(), airings: loaded([("2026-12-26", [])], id: 2)), .upcoming(day: "后天", episodes: []))
    // 过去的日期可能是院线首映日，搜到 0 个也不判没有合适资源。
    let zeroSearch = try movie(["execution_status": ["state": "completed", "submitted_count": 0]])
    for subscribe in [try movie(), zeroSearch] {
      XCTAssertEqual(status(subscribe, airings: loaded([("2026-12-20", [])], id: 2)), .waiting(hasVersion: false))
    }
    // 上映超过一个月，日期已不在查询范围里：搜到 0 个要提醒。
    XCTAssertEqual(status(try movie(), airings: loaded([], id: 2)), .waiting(hasVersion: false))
    XCTAssertEqual(status(zeroSearch, airings: loaded([], id: 2)), .noResource(missing: nil))
  }

  /// 从第 6 集开始订、还没下载：面板只算要下的 7 集，卡片和 Web 一样写 5/12。
  func testWantedProgressSkipsEpisodesBeforeStart() throws {
    let late = SubscriptionEpisodeProgress(try show(["total_episode": 12, "start_episode": 6, "lack_episode": 7]))
    XCTAssertEqual(late.wanted?.completed, 0)
    XCTAssertEqual(late.wanted?.total, 7)
    XCTAssertEqual(late.text, "5/12 集")
    let full = SubscriptionEpisodeProgress(try show(["total_episode": 12, "start_episode": 1, "lack_episode": 5]))
    XCTAssertEqual(full.wanted?.completed, 7)
    XCTAssertEqual(full.wanted?.total, 12)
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
    // 播过的没下到，又是因为搜索出错：要说出错的原因。播过的都有了就不用提。
    let aired = loaded([("2026-12-17", [6]), ("2026-12-31", [7])])
    let failed: [String: Any] = ["state": "failed", "error": "站点登录失效"]
    XCTAssertEqual(try search(failed, airings: aired), .searchFailed(reason: "站点登录失效"))
    XCTAssertEqual(
      status(try show(["note": Array(1...6), "lack_episode": 6, "execution_status": failed]), airings: aired),
      .upcoming(day: "12月31日", episodes: [7]))
    // 洗版的电影下好了一个版本，搜索记录还是「添加过下载」。
    let washing = try movie([
      "best_version": 1, "current_priority": 90, "execution_status": ["state": "completed", "submitted_count": 1],
    ])
    XCTAssertEqual(status(washing, airings: loaded([("2026-12-01", [])], id: 2)), .waiting(hasVersion: true))
  }

  /// 缺哪些集只看更新日期：暂停和搜索中也一样，不然面板里的缺集会跟着状态消失。
  func testMissingEpisodesDoNotDependOnStatus() throws {
    let airings = loaded([("2026-12-17", [6]), ("2026-12-31", [7])])
    let expected = SubscriptionMissingEpisodes.exact([5, 6])
    for fields in [[:], ["state": "S"], ["execution_status": ["state": "running"]]] as [[String: Any]] {
      let subscribe = try show(["note": [1, 2, 3, 4], "lack_episode": 8].merging(fields) { $1 })
      XCTAssertEqual(SubscriptionMissingEpisodes(of: subscribe, airings: airings, now: now), expected)
    }
    XCTAssertNil(SubscriptionMissingEpisodes(of: try show(), airings: .failed, now: now))
    XCTAssertNil(SubscriptionMissingEpisodes(
      of: try show(["note": Array(1...6), "lack_episode": 6]), airings: airings, now: now))
    XCTAssertNil(SubscriptionMissingEpisodes(of: try movie(), airings: loaded([("2026-12-17", [])], id: 2), now: now))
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

  /// 试看的订阅一直是暂停的（`S`），要写它搜到、下到哪一步。
  func testTrialStatusIgnoresThePausedState() throws {
    func trial(_ execution: [String: Any]? = nil, downloads: [SubscriptionDownloadTask]? = []) throws -> SubscriptionStatus {
      let subscribe = try show([
        "state": "S", "season": 2, "start_episode": 5, "total_episode": 5, "lack_episode": 1,
        "filter": EpisodeTrialTemporarySubscription.markerPrefix + "abc",
      ].merging(execution.map { ["execution_status": $0] } ?? [:]) { $1 })
      return .resolve(trial: subscribe, downloads: downloads, now: now)
    }
    func download(_ episode: String) throws -> SubscriptionDownloadTask {
      try task(["type": "电视剧", "tmdbid": 100, "season": "S02", "episode": episode], ["progress": 45])
    }
    XCTAssertEqual(try trial(), .searching, "刚建好马上就会搜索")
    XCTAssertEqual(try trial(["state": "running", "phase": "searching"]), .searching)
    XCTAssertEqual(try trial(["state": "running", "phase": "queued"]), .queued(resumesAt: nil))
    XCTAssertEqual(try trial(["state": "completed", "submitted_count": 1]), .submitted)
    XCTAssertEqual(try trial(["state": "completed", "submitted_count": 0]), .noResource(missing: nil))
    XCTAssertEqual(try trial(["state": "failed", "error": "站点登录失效"]), .searchFailed(reason: "站点登录失效"))
    XCTAssertEqual(
      try trial(["state": "completed", "submitted_count": 1], downloads: [try download("E05")]).text(isMovie: false),
      "下载中 45%")
    XCTAssertEqual(try trial(downloads: [try download("E06")]), .searching, "同一季别的集在下载不算")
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
    XCTAssertTrue(try task([
      "type": "电视剧", "title": "某剧", "media_source": "douban", "media_id": "100", "season": "S01",
    ]).belongs(to: target), "跨来源未查到映射时可以按片名、类型和季号显示进度")
    let other: [String: Any] = ["type": "电视剧", "title": "某剧", "media_source": "douban", "media_id": "900"]
    XCTAssertFalse(try task(other).belongs(to: target), "剧集跨来源按片名匹配须有明确季号")
    XCTAssertFalse(try task(other.merging(["season": 2]) { $1 }).belongs(to: target))
    XCTAssertFalse(try task(["title": "某剧", "season": 1, "media_source": "douban", "media_id": "900"])
      .belongs(to: target), "类型缺失时不能跨来源按片名匹配")
    XCTAssertTrue(try task(["title": "某片", "type": "电影", "media_source": "douban", "media_id": "900"])
      .belongs(to: movie()))
    XCTAssertThrowsError(try decode(SubscriptionDownloadTask.self, ["title": "手动添加的种子"]))

    // 试看只看自己那一集；整季的任务没写集号，照样算。
    let trial = try show(["start_episode": 5, "filter": EpisodeTrialTemporarySubscription.markerPrefix + "abc"])
    let media: [String: Any] = ["type": "电视剧", "tmdbid": 100, "season": "S01"]
    for (episode, belongs) in [("E05", true), ("E01-E08", true), ("E06", false), ("", true)] {
      let task = try task(media.merging(["episode": episode]) { $1 })
      XCTAssertEqual(task.belongs(to: trial), belongs, episode)
      XCTAssertTrue(task.belongs(to: target), "普通订阅不看集号")
    }
  }

  func testCrossSourceDownloadNeverFallsBackToTitleWhenMappingsDisagree() throws {
    let target = try show(["media_source": "douban", "media_id": "321"])
    var download = try task(["type": "电视剧", "title": "某剧", "tmdbid": 100, "season": 1])
    XCTAssertTrue(download.belongs(to: target))
    func mapping(_ id: String, _ tmdb: Int) -> MediaMapping {
      MediaMapping(media_source: "douban", media_id: id, type: "tv", season: 1,
        tmdb_id: tmdb, tmdb_type: "tv", tmdb_season: 1)
    }
    download.mappings = SubscriptionDownloadMappings([mapping("321", 200)])
    XCTAssertFalse(download.belongs(to: target), "订阅明确对应另一部 TMDB 剧")
    download.mappings = SubscriptionDownloadMappings([mapping("654", 100)])
    XCTAssertFalse(download.belongs(to: target), "下载反查明确对应另一个豆瓣条目")
    download.mappings = SubscriptionDownloadMappings([mapping("321", 100), mapping("654", 100)])
    XCTAssertFalse(download.belongs(to: target), "反查有歧义")
    var reverse = try task(["type": "电视剧", "title": "某剧", "media_source": "douban", "media_id": "321", "season": 1])
    reverse.mappings = SubscriptionDownloadMappings([mapping("321", 200)])
    XCTAssertFalse(reverse.belongs(to: try show()))
  }

  func testSeriesMappingsCanExcludeConflictsButCannotConfirmASeason() throws {
    let target = try show()
    var download = try task(["type": "电视剧", "title": "某剧", "media_source": "douban", "media_id": "321", "season": 1])
    func mapping(_ tmdb: Int, sourceSeason: Int? = nil, tmdbSeason: Int? = nil) -> MediaMapping {
      MediaMapping(media_source: "douban", media_id: "321", type: "tv", season: sourceSeason,
        tmdb_id: tmdb, tmdb_type: "tv", tmdb_season: tmdbSeason)
    }
    for conflict in [mapping(999), mapping(999, sourceSeason: 1), mapping(999, tmdbSeason: 1)] {
      download.mappings = SubscriptionDownloadMappings([conflict])
      XCTAssertFalse(download.belongs(to: target))
    }
    download.mappings = SubscriptionDownloadMappings([mapping(999, sourceSeason: 2)])
    XCTAssertTrue(download.belongs(to: target), "其他季的映射不影响当前季")
    download.mappings = SubscriptionDownloadMappings([mapping(100, tmdbSeason: 2)])
    XCTAssertTrue(download.belongs(to: target), "仍可按片名和季号匹配")
    XCTAssertFalse(download.belongs(to: try show(["season": 2])), "缺来源季时不能跨季认领")
    XCTAssertFalse(download.belongs(to: try show(["name": "别名"])), "整剧关系不足以按别名认领")
    download.mappings = SubscriptionDownloadMappings([mapping(999), mapping(100, sourceSeason: 1, tmdbSeason: 2)])
    XCTAssertTrue(download.belongs(to: try show(["season": 2, "name": "别名"])), "优先使用已确认的分季关系")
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
    let summary = SubscriptionListSummary(cards: cards, filter: .init())
    XCTAssertEqual(summary.tiles.map(\.title), ["全部", "没有合适资源", "搜索和下载", "等待中"])
    XCTAssertEqual(summary.tiles.map(\.count), [4, 1, 1, 2])
    XCTAssertEqual(summary.types, [.all, .tv, .movie])
    XCTAssertEqual(summary.tiles.map(\.needsAttention), [false, true, false, false])
    XCTAssertEqual(cards.map(\.typeText), ["电视剧", "电视剧", "试看", "电影"])
    XCTAssertEqual(SubscriptionListSummary(cards: cards, filter: .init(type: .movie)).tiles.map(\.count), [1, 1])
    XCTAssertEqual(cards[0].subtitle, "第 1 季 · 0/12 集")
    XCTAssertEqual(cards[3].subtitle, "2025")
  }

  // MARK: - 日历

  private func schedule(_ cards: [SubscriptionCardItem], _ airings: [Int: [SubscriptionAiring]]) -> SubscriptionCalendarSchedule {
    let targets = cards.compactMap { $0.subscribe.calendarTarget }
    return SubscriptionCalendarSchedule(
      cards: cards, airings: Dictionary(uniqueKeysWithValues: targets.map { ($0, airings[$0.id] ?? []) }), today: today)
  }

  private func airing(_ date: String, _ episodes: [Int] = [], titles: [Int: String] = [:]) -> SubscriptionAiring {
    SubscriptionAiring(date: date, episodes: episodes, titles: titles)
  }

  func testCalendarCardsSayWhichEpisodesAndWhetherTheyArrived() throws {
    let subscribe = try show(["start_episode": 3, "note": [3, 4, 9], "lack_episode": 7])
    func item(_ subscribe: Subscribe, _ airing: SubscriptionAiring) -> SubscriptionCalendarItem? {
      SubscriptionCalendarItem(card: card(subscribe, .checking), airing: airing, today: today)
    }
    // 起始集之前的集不要，整天都在起始集之前就没有这张卡。
    XCTAssertNil(item(subscribe, airing("2026-12-10", [1, 2])))
    let cases: [(SubscriptionAiring, episodes: String, status: String?, state: SubscriptionCalendarItem.State)] = [
      (airing("2026-12-11", [2, 3]), "第 1 季第 3 集", "已下载", .obtained),
      (airing("2026-12-18", [4, 5]), "第 1 季第 4-5 集", "缺 1 集", .missing),
      (airing("2026-12-23", [6]), "第 1 季第 6 集", "未下载", .missing),
      (airing(today, [7, 8, 10]), "第 1 季第 7-8、10 集", nil, .upcoming),
      (airing(today, [9]), "第 1 季第 9 集", "已下载", .obtained),
    ]
    for (airing, episodes, status, state) in cases {
      let item = try XCTUnwrap(item(subscribe, airing))
      XCTAssertEqual(item.episodeText, episodes)
      XCTAssertEqual(item.statusText, status, episodes)
      XCTAssertEqual(item.state, state, episodes)
    }
    // 只有一集时才写集名。
    XCTAssertEqual(item(subscribe, airing(today, [7], titles: [7: "归途"]))?.episodeTitle, "归途")
    XCTAssertNil(item(subscribe, airing(today, [7, 8], titles: [7: "归途"]))?.episodeTitle)

    // 放不下时依次改用的短句：先去掉季号，几集的再只写数量。
    XCTAssertEqual(item(subscribe, airing(today, [7]))?.shorterEpisodeTexts, ["第 7 集"])
    XCTAssertEqual(item(subscribe, airing(today, [7, 8, 10]))?.shorterEpisodeTexts, ["第 7-8、10 集", "更新 3 集"])
    XCTAssertEqual(item(try movie(), airing("2026-12-26"))?.shorterEpisodeTexts, [])

    XCTAssertEqual(item(try movie(), airing("2026-12-26"))?.episodeText, "上映")
    XCTAssertEqual(item(try movie(), airing("2026-12-20"))?.state, .upcoming)
    XCTAssertNil(item(try movie(), airing("2026-12-20"))?.statusText)
    XCTAssertEqual(
      item(try movie(["best_version": 1, "current_priority": 90]), airing("2026-12-20"))?.state, .obtained)
  }

  /// 有更新的一周七天都在，整周没有更新的收成一段；每月第一天标出月份；今天没有更新也有一格。
  func testCalendarStripShowsWholeWeeks() throws {
    let cards = [card(try show(), .checking), card(try movie(), .checking)]
    let schedule = schedule(
      cards, [1: [airing("2026-12-20", [1]), airing("2026-12-29", [2])], 2: [airing("2027-01-31")]])
    XCTAssertEqual(schedule.days.map(\.date), ["2026-12-20", today, "2026-12-29", "2027-01-31"])
    XCTAssertEqual(schedule.days.map(\.items.count), [1, 0, 1, 1])
    XCTAssertEqual(schedule.days[1].focusIDs, [today], "没有更新的今天也要能停焦点")
    XCTAssertEqual(schedule.days[2].focusIDs, schedule.days[2].items.map(\.id))
    XCTAssertEqual(
      schedule.strip.map(\.id),
      ["2026-12-14", "2026-12-21", "2026-12-28", "gap-2027-01-25", "2027-01-25"])
    XCTAssertEqual(schedule.strip[3], .gap(weeks: 3, id: "2027-01-25"))
    let weeks = schedule.strip.compactMap { element -> [SubscriptionCalendarSchedule.StripDay]? in
      if case .week(let days) = element { days } else { nil }
    }
    XCTAssertEqual(weeks.map(\.count), [7, 7, 7, 7])
    XCTAssertEqual(weeks.joined().filter(\.hasUpdates).map(\.date), schedule.days.map(\.date))
    XCTAssertEqual(weeks.joined().filter(\.startsMonth).map(\.date), ["2027-01-01"])
  }

  func testCalendarLeavesOutTrialsAndKnowsWhenItIsEmpty() throws {
    let trial = card(try show(), .checking, trial: .active)
    XCTAssertTrue(schedule([trial], [1: [airing(today, [7])]]).isEmpty)
    XCTAssertTrue(schedule([card(try show(), .checking)], [1: []]).isEmpty)
    XCTAssertFalse(schedule([card(try show(), .checking)], [1: [airing(today, [7])]]).isEmpty)
  }

  /// 位置是算出来的，和实际排版用同一组尺寸。
  func testCalendarPositionsFollowDaysAndCards() throws {
    let cards = try (1...8).map { card(try show(["id": $0]), .checking) }
    // 后面还有很多天，两排都不会滚到头。
    let later = (1...20).compactMap { SubscriptionCalendarClock.key(byAdding: $0, to: today) }.map { airing($0, [8]) }
    var airings = Dictionary(uniqueKeysWithValues: (1...8).map { ($0, [airing(today, [7])] + later) })
    airings[1]?.insert(airing("2026-12-17", [6]), at: 0)
    airings[2]?.insert(airing("2026-12-17", [6]), at: 0)
    let schedule = schedule(cards, airings)
    typealias Layout = SubscriptionCalendarLayout
    let twoCards = Layout.cardWidth * 2 + Layout.cardSpacing
    XCTAssertEqual(Layout.shelfOffset(of: "2026-12-17", in: schedule), 0)
    XCTAssertEqual(Layout.shelfOffset(of: today, in: schedule), twoCards + Layout.daySpacing)
    // 一屏六张：第六张不用动，第八张再往右两张。
    let items = schedule.days[1].items
    XCTAssertEqual(
      Layout.shelfOffset(of: today, showing: items[5].id, in: schedule), Layout.shelfOffset(of: today, in: schedule))
    XCTAssertEqual(
      Layout.shelfOffset(of: today, showing: items[7].id, in: schedule),
      Layout.shelfOffset(of: today, in: schedule) + 2 * (Layout.cardWidth + Layout.cardSpacing))
    // 选中的日期左边留两天：上周四在那一周的第四格，本周四再往右一整周。
    let day = Layout.chipSize.width + Layout.chipSpacing
    XCTAssertEqual(Layout.stripOffset(of: "2026-12-17", in: schedule), Layout.weekPadding + day)
    XCTAssertEqual(
      Layout.stripOffset(of: today, in: schedule), Layout.weekWidth + Layout.weekSpacing + Layout.weekPadding + day)

    // 后面没几天时停在尽头，不露出空白；放得下就不滚。
    let last = try XCTUnwrap(schedule.days.last)
    let shelfWidth = CGFloat(schedule.days.count - 1) * Layout.daySpacing
      + schedule.days.map { Layout.dayWidth(itemCount: $0.items.count) }.reduce(0, +)
    XCTAssertEqual(
      Layout.shelfOffset(of: last.date, showing: last.items[7].id, in: schedule), shelfWidth - Layout.visibleWidth)
    let end = Layout.stripOffset(of: last.date, in: schedule)
    XCTAssertEqual(end, Layout.stripOffset(of: schedule.days[schedule.days.count - 2].date, in: schedule))
    let short = self.schedule([cards[0]], [1: [airing("2026-12-22", [6]), airing(today, [7])]])
    XCTAssertEqual(Layout.stripOffset(of: today, in: short), 0)
    XCTAssertEqual(Layout.shelfOffset(of: today, in: short), 0)
    XCTAssertEqual(SubscriptionCalendarTitle(month: "2027-01-31", showsHint: true).monthText, "2027年1月")
  }

  // MARK: - 状态面板

  private func event(_ kind: String, _ status: String, at time: String, counts: [String: Int] = [:], details: [String: Any] = [:])
    throws -> SubscriptionActivityEvent {
    try decode(SubscriptionActivityEvent.self, [
      "event_id": "\(kind)-\(time)", "kind": kind, "status": status, "started_at": time, "counts": counts, "details": details,
    ])
  }

  func testDeferredLibraryChecksKeepTheirReasonsSeparateFromRejectedResources() throws {
    let offline = "部分媒体库暂不可用，暂缓判断缺失"
    let indexing = "媒体库索引正在更新，暂缓判断缺失"
    let events = [
      try event("refresh", "not_submitted", at: "2026-12-24T11:00:00Z", details: ["reason": offline]),
      try event("refresh", "not_submitted", at: "2026-12-24T10:00:00Z", counts: ["related": 2], details: ["reason": indexing]),
      try event("refresh", "empty", at: "2026-12-24T09:00:00Z", counts: ["related": 2]),
      try event("refresh", "not_submitted", at: "2026-12-24T08:00:00Z", counts: ["qualified": 1], details: ["reason": offline]),
    ]
    let days = SubscriptionActivityDay.days(
      from: events, subscribedBy: nil, now: now, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
    let rows = try XCTUnwrap(days.first?.rows)
    XCTAssertEqual(rows.map(\.text), ["检查了 2 次新资源，没有添加下载", "检查了新资源，没有添加下载", "检查了新资源，找到的都不合适"])
    XCTAssertEqual(rows.map(\.notes), [[offline], [indexing], []])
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
    let days = SubscriptionActivityDay.days(
      from: events, subscribedBy: "妈妈", now: now, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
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
    let exact = SubscriptionStatus.noResource(missing: SubscriptionMissingEpisodes.exact([23, 24]))
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), exact), latestSearch: search).detail,
      "第 23、24 集已经播出，还没有下载到。最近一次搜索找到 12 个资源，都不符合订阅条件。MoviePilot 会继续自动检查。")
    let counted = SubscriptionStatus.noResource(missing: .atLeast(2, through: 6))
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), counted), latestSearch: nil).detail,
      "至少有 2 集已经播出，还没有下载到。MoviePilot 会继续自动检查。")
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), .upcoming(day: "今天", episodes: [6])), latestSearch: nil).headline,
      "今天更新第 6 集")
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try movie(), .waiting(hasVersion: false)), latestSearch: search).detail,
      "最近一次搜索找到 12 个资源，都不符合订阅条件。有合适的资源后会自动下载。")
    XCTAssertEqual(
      SubscriptionStatusExplanation(card(try show(), .searchFailed(reason: "站点登录失效")), latestSearch: nil).detail,
      "站点登录失效")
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
    XCTAssertEqual(
      SubscriptionStatusSheet.actions(
        for: .completed(knowsDownloads: true), isHistory: true, canViewDetails: true, canSubscribe: true),
      [.detail, .resubscribe, .deleteRecord])
    XCTAssertEqual(
      SubscriptionStatusSheet.actions(
        for: .completed(knowsDownloads: true), isHistory: true, isTrial: true, canViewDetails: true, canSubscribe: true),
      [.detail, .deleteRecord], "试看的记录只有一集，不能照它重新订阅")
  }

  func testEpisodeGridStates() throws {
    let dates = [1: "2026-12-10", 2: "2026-12-17", 3: today, 4: "2026-12-31"]
    let grid = try XCTUnwrap(SubscriptionEpisodeGrid(
      try show(["total_episode": 5, "lack_episode": 4, "note": [1]]), airDates: dates, obtained: nil, today: today))
    XCTAssertEqual(grid.cells.map(\.state), [.obtained, .overdue, .airingToday, .upcoming, .upcoming])

    // 库里原有的集只知道数量：没核对文件前或文件接口没返回任何额外集时不画，核对后按实际的集画。
    let inLibrary = try show(["total_episode": 5, "lack_episode": 3])
    XCTAssertNil(SubscriptionEpisodeGrid(inLibrary, airDates: dates, obtained: nil, today: today))
    XCTAssertNil(SubscriptionEpisodeGrid(inLibrary, airDates: dates, obtained: [], today: today), "空文件列表不能画成全缺")
    XCTAssertEqual(
      SubscriptionEpisodeGrid(inLibrary, airDates: dates, obtained: [1, 2], today: today)?.cells.prefix(2).map(\.state),
      [.obtained, .obtained])

    // 查不到播出日期时，左栏说缺的集也要画成缺的。
    let undated = SubscriptionEpisodeGrid(
      try show(["total_episode": 5, "lack_episode": 3, "note": [1, 2]]), airDates: [:], obtained: nil,
      missing: SubscriptionMissingEpisodes.exact([3, 4]), today: today)
    XCTAssertEqual(undated?.cells.map(\.state), [.obtained, .obtained, .overdue, .overdue, .upcoming])
  }

  private func grid(total: Int, missing: Set<Int>, aired: Int, airingToday: Int? = nil) throws -> SubscriptionEpisodeGrid {
    let recorded = (1...aired).filter { !missing.contains($0) }
    var dates = Dictionary(uniqueKeysWithValues: (1...aired).map { ($0, "2026-12-01") })
    airingToday.map { dates[$0] = today }
    return try XCTUnwrap(SubscriptionEpisodeGrid(
      try show(["total_episode": total, "lack_episode": total - recorded.count, "note": recorded]), airDates: dates,
      obtained: nil, today: today))
  }

  /// 60 集以内每集一格；再多的格子只列最近两行，早先缺的集另外列出来，不会看不到。
  func testLongShowsListMissingEpisodesApart() throws {
    let short = try grid(total: 60, missing: [2], aired: 50)
    XCTAssertEqual(short.cells.count, 60)
    XCTAssertFalse(short.isPartial)
    XCTAssertNil(short.missing)

    let conan = try grid(
      total: 1200, missing: [35, 220, 520, 700, 701, 702, 703, 911, 1040], aired: 1186, airingToday: 1187)
    XCTAssertTrue(conan.isPartial)
    XCTAssertEqual(conan.cells.map(\.id), Array(1181...1200))
    XCTAssertEqual(conan.missing?.episodes.count, 9)
    XCTAssertEqual(conan.missing?.rows, [[35...35, 220...220, 520...520, 700...703, 911...911, 1040...1040]])
    XCTAssertEqual(conan.missing?.hiddenCount, 0)

    // 缺得太散时只列两行，第二行末尾留出「还有 N 集」的位置。
    let naruto = try grid(
      total: 1000, missing: Set((1...990).filter { $0 % 9 == 0 }), aired: 990, airingToday: 991)
    XCTAssertEqual(naruto.missing?.rows.map(\.count), [10, 8])
    XCTAssertEqual(naruto.missing?.hiddenCount, 92)

    // 正好放满两行时不用留位置。
    let full = try grid(total: 100, missing: Set((1...20).map { $0 * 2 }), aired: 100)
    XCTAssertEqual(full.missing?.rows.map(\.count), [10, 10])
    XCTAssertEqual(full.missing?.hiddenCount, 0)

    XCTAssertNil(try grid(total: 1000, missing: [], aired: 990).missing)
  }

  /// 最近两行从整行开始，最近播出的一集前面有已播的集，都播完了就是最后两行。
  func testLongShowsListRowsAroundLatestEpisode() throws {
    let cases: [(total: Int, aired: Int, cells: ClosedRange<Int>)] = [
      (1200, 1, 1...20), (1200, 14, 1...20), (1200, 1184, 1171...1190), (1200, 1185, 1181...1200),
      (1200, 1200, 1181...1200), (1195, 1195, 1181...1195), (61, 61, 51...61),
    ]
    for (total, aired, cells) in cases {
      XCTAssertEqual(try grid(total: total, missing: [], aired: aired).cells.map(\.id), Array(cells), "\(aired)/\(total)")
    }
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
    let explanation = Text(
      "第 1–3、5、7 集等 12 集已经播出，还没有下载到。最近一次搜索找到 12 个资源，都不符合订阅条件。MoviePilot 会继续自动检查。"
    ).font(.caption)
    let detail = height(Text(String(repeating: "站点请求超时；", count: 50)).font(.caption)
      .lineLimit(SubscriptionStatusSheet.detailLineLimit))
    XCTAssertLessThanOrEqual(height(explanation), detail, "平时的说明不能被截断")
    let text = title + 16 + caption * 2 + 8 + 32 + headline + 12 + detail
    let available = ReadingSheetLayout.sheetHeight - ReadingSheetLayout.verticalPadding * 2
    XCTAssertLessThanOrEqual(text + 24 + button * 4 + 20 * 3, available)
  }
}
