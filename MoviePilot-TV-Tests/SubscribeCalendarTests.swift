import XCTest

@testable import MoviePilot_TV

/// 订阅日历的日期、季集文字、入库状态和日期范围。界面用的是临时数据，这里只测与数据来源无关的规则。
@MainActor
final class SubscribeCalendarTests: XCTestCase {
  private func day(_ year: Int, _ month: Int, _ day: Int) throws -> SubscribeCalendarDay {
    try XCTUnwrap(SubscribeCalendarDay(year: year, month: month, day: day))
  }

  private func event(
    id: String = "1", title: String = "示例", mediaType: String = "电视剧", season: Int? = 1,
    episodes: [Int] = [1], airDay: SubscribeCalendarDay, state: SubscribeCalendarLibraryState = .none
  ) -> SubscribeCalendarEvent {
    SubscribeCalendarEvent(
      id: id, subscribeID: 1, title: title, mediaType: mediaType, season: season, episodeNumbers: episodes,
      episodeTitle: nil, airDay: airDay, posterPath: nil, libraryState: state)
  }

  // MARK: - 日期

  func testParsesOnlyStrictDateOnlyStrings() throws {
    XCTAssertEqual(SubscribeCalendarDay(isoString: "2026-12-08"), try day(2026, 12, 8))
    XCTAssertEqual(SubscribeCalendarDay(isoString: "2028-02-29"), try day(2028, 2, 29))
    for invalid in ["", "2026-02-30", "2026-13-01", "2026-1-05", "2026-12-08T00:00:00", "２０２６-12-08", "abcd-ef-gh"] {
      XCTAssertNil(SubscribeCalendarDay(isoString: invalid), invalid)
    }
    XCTAssertNil(SubscribeCalendarDay(isoString: nil))
  }

  func testDayArithmeticCrossesMonthAndYearBoundaries() throws {
    let newYearsEve = try day(2026, 12, 31)
    XCTAssertEqual(newYearsEve.adding(days: 1), try day(2027, 1, 1))
    XCTAssertEqual(try day(2028, 3, 1).adding(days: -1), try day(2028, 2, 29))
    XCTAssertEqual(newYearsEve.days(to: try day(2027, 1, 30)), 30)
    XCTAssertEqual(try day(2027, 1, 30).days(to: newYearsEve), -30)
    XCTAssertLessThan(newYearsEve, try day(2027, 1, 1))
  }

  func testWeekdayAndRelativeTexts() throws {
    let today = try day(2026, 12, 8)
    XCTAssertEqual(today.weekdayText, "周二")
    XCTAssertEqual(try day(2026, 12, 13).weekdayText, "周日")
    XCTAssertEqual(today.relativeText(to: today), "今天")
    XCTAssertEqual(today.adding(days: 1).relativeText(to: today), "明天")
    XCTAssertEqual(today.adding(days: -1).relativeText(to: today), "昨天")
    XCTAssertNil(today.adding(days: 2).relativeText(to: today))
    XCTAssertEqual(today.dateText(relativeTo: today), "12月8日")
    XCTAssertEqual(try day(2027, 1, 3).dateText(relativeTo: today), "2027年1月3日")
    XCTAssertEqual(today.monthText, "2026年12月")
  }

  // MARK: - 入库状态（与 Web 订阅日历一致）

  func testLibraryStatePrefersExactEpisodeNumbers() {
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(
        episodeNumbers: [3, 4], libraryEpisodeCount: 2, libraryEpisodeNumbers: [3, 4]),
      .complete)
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(
        episodeNumbers: [1, 2, 3], libraryEpisodeCount: 2, libraryEpisodeNumbers: [1, 2]),
      .partial)
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(
        episodeNumbers: [1], libraryEpisodeCount: 2, libraryEpisodeNumbers: [2, 3]),
      .none)
  }

  func testLibraryStateFallsBackToEpisodeCountWithoutNumbers() {
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(episodeNumbers: [2], libraryEpisodeCount: 2, libraryEpisodeNumbers: []),
      .complete)
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(
        episodeNumbers: [2, 3], libraryEpisodeCount: 2, libraryEpisodeNumbers: []),
      .partial)
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(episodeNumbers: [3], libraryEpisodeCount: 2, libraryEpisodeNumbers: []),
      .none)
  }

  func testMoviesAndUnknownProgressAreNotInLibrary() {
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(episodeNumbers: [], libraryEpisodeCount: 5, libraryEpisodeNumbers: [1]),
      .none)
    XCTAssertEqual(
      SubscribeCalendarLibraryState.resolve(episodeNumbers: [1], libraryEpisodeCount: 0, libraryEpisodeNumbers: [1]),
      .none)
  }

  // MARK: - 卡片文字

  func testEpisodeTextUsesAppSeasonEpisodeStyle() throws {
    let airDay = try day(2026, 12, 8)
    XCTAssertEqual(event(season: 3, episodes: [5], airDay: airDay).episodeText, "3季 5集")
    XCTAssertEqual(event(season: 3, episodes: [4, 1, 2, 3], airDay: airDay).episodeText, "3季 1-4集")
    XCTAssertEqual(event(season: 3, episodes: [5, 6, 8, 8], airDay: airDay).episodeText, "3季 5-6、8集")
    XCTAssertEqual(event(season: nil, episodes: [7], airDay: airDay).episodeText, "7集")
    XCTAssertEqual(event(season: 2, episodes: [], airDay: airDay).episodeText, "2季")
    XCTAssertEqual(event(mediaType: "电影", season: nil, episodes: [], airDay: airDay).episodeText, "上映")
  }

  func testLibraryTextHidesFutureEpisodesAndMovies() throws {
    let today = try day(2026, 12, 8)
    XCTAssertEqual(event(airDay: today.adding(days: -1), state: .none).libraryText(today: today), "未入库")
    XCTAssertEqual(event(airDay: today, state: .partial).libraryText(today: today), "部分入库")
    XCTAssertEqual(event(airDay: today, state: .complete).libraryText(today: today), "已入库")
    XCTAssertNil(event(airDay: today.adding(days: 1), state: .none).libraryText(today: today))
    // 提前拿到资源的仍然显示出来。
    XCTAssertEqual(event(airDay: today.adding(days: 1), state: .complete).libraryText(today: today), "已入库")
    XCTAssertNil(
      event(mediaType: "电影", season: nil, episodes: [], airDay: today.adding(days: -3)).libraryText(today: today))
  }

  // MARK: - 日期范围与分组

  func testScheduleCoversHistoryWindowAndAtLeastThirtyFutureDays() throws {
    let today = try day(2026, 12, 8)
    let schedule = SubscribeCalendarSchedule(events: [], today: today)
    XCTAssertEqual(schedule.days.first, today.adding(days: -SubscribeCalendarSchedule.historyDays))
    XCTAssertEqual(schedule.days.last, today.adding(days: SubscribeCalendarSchedule.minimumFutureDays))
    XCTAssertEqual(schedule.days.count, 61)
    // 每天连续、不重复。
    for (previous, next) in zip(schedule.days, schedule.days.dropFirst()) {
      XCTAssertEqual(previous.adding(days: 1), next)
    }
  }

  func testScheduleExtendsToLastEventAndDropsEventsBeforeHistoryWindow() throws {
    let today = try day(2026, 12, 8)
    let farFuture = today.adding(days: 90)
    let tooOld = today.adding(days: -31)
    let schedule = SubscribeCalendarSchedule(
      events: [event(id: "future", airDay: farFuture), event(id: "old", airDay: tooOld)], today: today)
    XCTAssertEqual(schedule.days.last, farFuture)
    XCTAssertEqual(schedule.events(on: farFuture).map(\.id), ["future"])
    XCTAssertTrue(schedule.events(on: tooOld).isEmpty)
    XCTAssertFalse(schedule.days.contains(tooOld))
  }

  func testSameDayEventsAreSortedByTitleThenID() throws {
    let today = try day(2026, 12, 8)
    let schedule = SubscribeCalendarSchedule(
      events: [
        event(id: "b", title: "乙", airDay: today), event(id: "c", title: "甲", airDay: today),
        event(id: "a", title: "乙", airDay: today),
      ], today: today)
    XCTAssertEqual(schedule.events(on: today).map(\.id), ["c", "a", "b"])
  }

  /// 临时数据要能看到界面的各种情况，换哪天打开都一样。
  func testPreviewDataCoversTheStatesTheLayoutNeeds() throws {
    let today = try day(2026, 12, 8)
    let events = SubscribeCalendarPreviewData.events(today: today)
    let schedule = SubscribeCalendarSchedule(events: events, today: today)
    XCTAssertGreaterThanOrEqual(schedule.events(on: today).count, 3)
    XCTAssertEqual(Set(events.map(\.libraryState)), [.none, .partial, .complete])
    XCTAssertTrue(events.contains { $0.isMovie && $0.airDay > today })
    XCTAssertTrue(events.contains { $0.posterPath == nil })
    XCTAssertEqual(Set(events.map(\.id)).count, events.count, "日历项 id 不能重复，焦点靠它区分卡片")
  }
}
