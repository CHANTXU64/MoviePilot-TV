import Combine
import XCTest

@testable import MoviePilot_TV

/// 订阅页和状态面板怎么读数据：辅助数据读不到不影响列表，旧版 MoviePilot 不发它没有的请求。
@MainActor
final class SubscriptionsViewModelTests: XCTestCase {
  /// 2026-12-24 20:00（上海时间）。
  private let now = Date(timeIntervalSince1970: 1_798_113_600)

  private let suite = "SubscriptionsViewModelTests-\(UUID())"
  private var defaults: UserDefaults!

  override func setUp() async throws {
    defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionPageURLProtocol.self))
    stub.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(SubscriptionPageURLProtocol.self)
    stub.reset()
    defaults?.removePersistentDomain(forName: suite)
  }

  private var stub: SubscriptionPageStub { SubscriptionPageURLProtocol.stub }

  private func makeService(
    version: String = "v3.3.7", permissions: [String: Bool] = ["subscribe": true, "manage": true],
    administrator: Bool? = nil, features: [String: Bool] = [:]
  ) -> APIService {
    let service = APIService.testingInstance(defaults: defaults)
    service.baseURLForTesting = "https://subscription-page-tests.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(administrator ?? (permissions["manage"] == true)),
      permissions: permissions, features: features, user_id: 31, user_name: "me", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
    return service
  }

  private func makeViewModel(_ service: APIService) -> SubscriptionsViewModel {
    let now = now
    return SubscriptionsViewModel(apiService: service, now: { now })
  }

  nonisolated private static let show = #"""
    {"id":1,"name":"某剧","type":"电视剧","season":1,"media_source":"tmdb","media_id":"100","state":"R",
     "total_episode":12,"lack_episode":8,"note":[1,2,3,4]}
    """#
  nonisolated private static let movie =
    #"{"id":2,"name":"某片","type":"电影","year":"2025","media_source":"tmdb","media_id":"200","state":"S"}"#

  private func respondWithLists() {
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show),\#(Self.movie)]}"#)
    // 分两段读，第二段只有电影的上映日。
    stub.handler = { path, query in
      guard path == "/subscribe/calendar" else { return nil }
      return query["start"] == "2026-11-23"
        ? #"""
        {"success":true,"data":{"total":3,"items":[
          {"date":"2026-12-17","episodes":[{"episode_number":5}],"subscribe":{"id":1}},
          {"date":"2026-12-24","episodes":[{"episode_number":6,"name":"归途"},{"broken":true}],"subscribe":{"id":1}},
          {"date":"2026-12-25","episodes":[]}
        ]}}
        """#
        : #"{"success":true,"data":{"total":1,"items":[{"date":"2027-03-01","subscribe":{"id":2}}]}}"#
    }
    stub.respond("/download", #"{"success":true,"data":[{"title":"手动添加"},{"media":{"type":"电影","tmdbid":9},"progress":3}]}"#)
  }

  func testCardsCombineListCalendarAndDownloads() async throws {
    respondWithLists()
    let viewModel = makeViewModel(makeService())
    await viewModel.loadData()
    XCTAssertEqual(viewModel.cards.map(\.id), ["2", "1"], "电影和电视剧混排，新的在前")
    XCTAssertEqual(viewModel.cards.map(\.status), [.paused, .checking])

    await viewModel.loadCalendar()
    XCTAssertEqual(
      viewModel.card(id: "1")?.status, .noResource(missing: SubscriptionMissingEpisodes.exact([5])))
    let windows = stub.queries("/subscribe/calendar").map { [$0["start"], $0["end"]] }
    XCTAssertEqual(windows, [["2026-11-23", "2027-02-24"], ["2027-02-24", "2027-03-29"]], "从周一查到周日，接口一次最多给 93 天")
    await viewModel.loadCalendar()
    XCTAssertEqual(stub.queries("/subscribe/calendar").count, 2, "订阅没变就用缓存")
    guard case .loaded(let schedule) = viewModel.calendar else { return XCTFail("日历应已读到") }
    XCTAssertEqual(schedule.days.map(\.date), ["2026-12-17", "2026-12-24", "2027-03-01"])
    XCTAssertEqual(schedule.days[1].items.map(\.episodeTitle), ["归途"])
    XCTAssertEqual(schedule.days[2].items.map(\.card.id), ["2"])

    stub.respond(
      "/download", #"{"success":true,"data":[{"media":{"type":"电视剧","tmdbid":100,"season":"S01"},"progress":42.0}]}"#)
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.text(isMovie: false), "下载中 42%")
    XCTAssertEqual(stub.queries("/download").last?["name"], nil, "不传名称才是全部下载器")

    // 偶尔一次读不到时留着上次的进度，正在看的这一格不能收起。
    viewModel.select(group: .active)
    let filtered = viewModel.listIdentity
    stub.respond("/download", nil)
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.text(isMovie: false), "下载中 42%")
    XCTAssertEqual(viewModel.group, .active)
    XCTAssertEqual(viewModel.listIdentity, filtered)
    XCTAssertFalse(viewModel.subscriptionsLoadFailed)

    stub.respond("/download", #"{"success":true,"data":[]}"#)
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.group, .noResource, "读到了没有任务才算下载结束")
  }

  /// 全部损坏的下载回包不能当成「没有任务」清掉已有进度；全是无媒体的手动种子才是合法空结果。
  func testDownloadsKeepPreviousProgressOnCorruptPayloadAndAcceptManualOnly() async {
    respondWithLists()
    let viewModel = makeViewModel(makeService())
    await viewModel.loadData()
    await viewModel.loadCalendar()

    stub.respond(
      "/download", #"{"success":true,"data":[{"media":{"type":"电视剧","tmdbid":100,"season":"S01"},"progress":42.0}]}"#)
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.text(isMovie: false), "下载中 42%")

    for broken in [#"{"success":true,"data":[{"media":"broken"}]}"#, #"{"success":true,"data":[123]}"#] {
      stub.respond("/download", broken)
      await viewModel.refreshDownloads()
      XCTAssertEqual(viewModel.card(id: "1")?.status.text(isMovie: false), "下载中 42%", broken)
    }

    stub.respond("/download", #"{"success":true,"data":[{"title":"手动添加"},{"media":null}]}"#)
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.group, .noResource)
  }

  /// 缺少季号与第 0 季（特别篇）不能折叠成同一个日历键。
  func testCalendarKeyDistinguishesMissingSeasonFromSeasonZero() async {
    let withoutSeason = #"{"id":1,"name":"某剧","type":"电视剧","media_source":"tmdb","media_id":"100","state":"R"}"#
    let seasonZero = #"{"id":1,"name":"某剧","type":"电视剧","season":0,"media_source":"tmdb","media_id":"100","state":"R"}"#
    stub.respond("/subscribe", #"{"success":true,"data":[\#(withoutSeason)]}"#)
    let viewModel = makeViewModel(makeService())
    await viewModel.loadData()
    let keyWithoutSeason = viewModel.calendarKey

    stub.respond("/subscribe", #"{"success":true,"data":[\#(seasonZero)]}"#)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertNotNil(keyWithoutSeason)
    XCTAssertNotEqual(viewModel.calendarKey, keyWithoutSeason)
  }

  /// 日历按整周显示，露出来的每一天都要查过；同一周里换了一天也要重读。
  func testCalendarQueryCoversWholeWeeksAndChangesDaily() async throws {
    respondWithLists()
    var date = now
    let viewModel = SubscriptionsViewModel(apiService: makeService(), now: { date })
    await viewModel.loadData()
    var queries: Set<SubscriptionCalendarQuery> = []
    for _ in 0..<7 {
      let query = try XCTUnwrap(viewModel.calendarKey)
      queries.insert(query)
      typealias Clock = SubscriptionCalendarClock
      let first = try XCTUnwrap(Clock.key(byAdding: -30, to: query.today).flatMap(Clock.monday(of:)))
      let last = try XCTUnwrap(Clock.key(byAdding: 90, to: query.today).flatMap(Clock.monday(of:)))
      XCTAssertEqual(query.start, first)
      XCTAssertEqual(Clock.days(from: last, to: query.end), 7, "结束日期不含当天")
      date += 24 * 3600
    }
    XCTAssertEqual(queries.count, 7)
  }

  func testCalendarFailureKeepsCardsUsable() async {
    respondWithLists()
    stub.handler = nil
    let viewModel = makeViewModel(makeService())
    await viewModel.loadData()
    XCTAssertEqual(viewModel.calendar, .loading)
    await viewModel.loadCalendar()
    XCTAssertEqual(viewModel.calendar, .failed)
    XCTAssertEqual(viewModel.card(id: "1")?.status, .waiting(hasVersion: false))
    XCTAssertFalse(viewModel.subscriptionsLoadFailed)
  }

  func testChangingSeasonOrSourceNeverBorrowsTheOldCalendarOnFailure() async throws {
    for replacement in [
      Self.show.replacingOccurrences(of: #""season":1"#, with: #""season":2"#),
      Self.show.replacingOccurrences(of: #""media_source":"tmdb""#, with: #""media_source":"douban""#),
      Self.show.replacingOccurrences(of: #""season":1"#, with: #""season":1,"episode_group":"alternate""#),
    ] {
      respondWithLists()
      let model = makeViewModel(makeService())
      await model.loadData()
      await model.loadCalendar()
      XCTAssertEqual(model.card(id: "1")?.status.group, .noResource)
      stub.respond("/subscribe", #"{"success":true,"data":[\#(replacement),\#(Self.movie)]}"#)
      stub.handler = nil
      await model.refreshSubscriptions(forceRefresh: true)
      XCTAssertEqual(model.card(id: "1")?.status, .checking)
      let loaded = await model.loadCalendar()
      XCTAssertFalse(loaded)
      XCTAssertNil(model.missingEpisodes(of: try XCTUnwrap(model.card(id: "1")?.subscribe)))
      guard case .loaded(let calendar) = model.calendar else { return XCTFail("未变化的电影日期应保留") }
      XCTAssertEqual(calendar.days.flatMap(\.items).map(\.card.id), ["2"])
    }
  }

  /// 刚加的订阅要重读更新日期。这时读失败，旧的还显示着，但要再读，不然新的一直没有状态。
  func testCalendarFailureAfterSubscribingAsksForAnotherTry() async {
    respondWithLists()
    let viewModel = makeViewModel(makeService())
    await viewModel.loadData()
    let first = await viewModel.loadCalendar()
    XCTAssertTrue(first)

    let added = #"{"id":3,"name":"新剧","type":"电视剧","season":1,"media_source":"tmdb","media_id":"300","state":"R","total_episode":8,"lack_episode":8}"#
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show),\#(added)]}"#)
    stub.handler = nil
    await viewModel.refreshSubscriptions(forceRefresh: true)
    let failed = await viewModel.loadCalendar()
    XCTAssertFalse(failed)
    XCTAssertEqual(viewModel.card(id: "3")?.status, .checking)
    XCTAssertEqual(viewModel.card(id: "1")?.status.group, .noResource)

    stub.respond("/subscribe/calendar", #"{"success":true,"data":{"total":0,"items":[]}}"#)
    let retried = await viewModel.loadCalendar()
    XCTAssertTrue(retried)
    XCTAssertEqual(viewModel.card(id: "3")?.status, .waiting(hasVersion: false))
  }

  /// 旧的日历请求在订阅列表变化后才返回，不能覆盖新订阅的日历结果，也不能误把新状态打回失败。
  func testStaleCalendarLoadDoesNotOverwriteNewerCalendarKey() async throws {
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show)]}"#)
    stub.respond(
      "/subscribe/calendar",
      #"{"success":true,"data":{"total":1,"items":[{"date":"2026-12-17","episodes":[{"episode_number":5}],"subscribe":{"id":1}}]}}"#
    )
    let viewModel = makeViewModel(makeService())
    await viewModel.loadData()

    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/calendar", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }

    let staleLoad = Task { await viewModel.loadCalendar() }
    try await waitUntil { gate.isHeld }

    let added =
      #"{"id":3,"name":"新剧","type":"电视剧","season":1,"media_source":"tmdb","media_id":"300","state":"R","total_episode":8,"lack_episode":8}"#
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show),\#(added)]}"#)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    await viewModel.loadCalendar()
    XCTAssertEqual(viewModel.card(id: "3")?.status, .waiting(hasVersion: false))

    gate.release()
    _ = await staleLoad.value
    XCTAssertFalse(gate.didTimeout)
    XCTAssertEqual(viewModel.card(id: "3")?.status, .waiting(hasVersion: false), "旧日历不能把新订阅打回检查中")
    XCTAssertEqual(
      viewModel.card(id: "1")?.status, .noResource(missing: SubscriptionMissingEpisodes.exact([5])))
  }

  func testLeavingSubscriptionsLetsTheCalendarFinishForTheNextVisit() async throws {
    respondWithLists()
    let model = makeViewModel(makeService())
    await model.loadData()
    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/calendar", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let first = Task { await model.loadCalendar() }
    try await waitUntil { gate.isHeld }
    first.cancel()
    _ = await first.value
    gate.release()
    try await waitUntil { self.stub.queries("/subscribe/calendar").count == 2 }
    XCTAssertEqual(model.calendar, .loading, "离开的页面不发布迟到结果")
    await model.loadCalendar()
    XCTAssertEqual(stub.queries("/subscribe/calendar").count, 2, "再次进入时接着用同一次日期读取")
    XCTAssertEqual(model.card(id: "1")?.status, .noResource(missing: .exact([5])))
    XCTAssertFalse(gate.didTimeout)
  }

  private func serveIncompleteShows(_ ids: [Int]) {
    let shows = ids.map { id in
      Self.show.replacingOccurrences(of: #""id":1"#, with: #""id":\#(id)"#)
        .replacingOccurrences(of: "[1,2,3,4]", with: "[]")
    }
    stub.respond("/subscribe", "[\(shows.joined(separator: ","))]")
    let items = ids.flatMap { id in
      [4, 5].map { episode in
        #"{"date":"2026-12-1\#(episode)","episodes":[{"episode_number":\#(episode)}],"subscribe":{"id":\#(id)}}"#
      }
    }
    stub.handler = { path, query in
      guard path == "/subscribe/calendar" else { return nil }
      return query["start"] == "2026-11-23"
        ? #"{"total":\#(items.count),"items":[\#(items.joined(separator: ","))]}"#
        : #"{"total":0,"items":[]}"#
    }
  }

  func testCalendarCorrectsEstimatedGapAndSharesVerifiedFilesWithPanel() async throws {
    serveIncompleteShows([1])
    let model = makeViewModel(makeService(version: "v3.2.1"))
    model.select(pageMode: .list)
    await model.loadData()
    await model.loadCalendar()
    XCTAssertTrue(model.calendarFileTargets.isEmpty)
    XCTAssertTrue(stub.queries("/subscribe/files/1").isEmpty)
    model.select(pageMode: .calendar)
    func labels() -> [String] {
      guard case .loaded(let schedule) = model.calendar else { return [] }
      return schedule.days.flatMap(\.items).compactMap(\.statusText)
    }
    XCTAssertEqual(labels(), ["推测已下载", "推测未下载"])
    await model.loadCalendarFiles(model.calendarFileTargets)
    XCTAssertEqual(labels(), ["推测已下载", "推测未下载"], "补查失败仍可看日历")
    XCTAssertEqual(model.card(id: "1")?.status, .noResource(missing: .atLeast(1, through: 5)))
    stub.respond("/subscribe/files/1", #"""
      {"episodes":{"1":{"library":[{}]},"2":{"library":[{}]},"3":{"download":[{}]},"5":{"library":[{"server":"Emby"}]}}}
      """#)
    await model.loadCalendarFiles(model.calendarFileTargets)
    XCTAssertEqual(labels(), ["未下载", "已下载"])
    let card = try XCTUnwrap(model.card(id: "1"))
    XCTAssertEqual(card.status, .noResource(missing: .exact([4])))
    let now = now
    let panel = SubscriptionStatusSheetViewModel(subscriptions: model, subscriber: nil, now: { now })
    await panel.load(card.subscribe)
    XCTAssertEqual(panel.obtainedEpisodes, [1, 2, 3, 5])
    XCTAssertEqual(panel.episodeDisplay(for: card)?.grid.cells[3].state, .overdue)
    XCTAssertEqual(stub.queries("/subscribe/files/1").count, 2, "失败后补查一次，打开面板不重复扫描")
  }

  func testCalendarScansTwoShowsAtOnceAndPublishesEachAsItFinishes() async throws {
    serveIncompleteShows([1, 2, 3])
    let model = makeViewModel(makeService())
    model.select(pageMode: .calendar)
    await model.loadData()
    await model.loadCalendar()
    let first = SubscriptionPageGate()
    let second = SubscriptionPageGate()
    for id in 1...3 {
      stub.respond("/subscribe/files/\(id)", #"{"episodes":{"5":{"library":[{}]}}}"#)
    }
    stub.beforeRespond = { request in
      if request.path == "/subscribe/files/3" { return { first.wait() } }
      if request.path == "/subscribe/files/2" { return { second.wait() } }
      return nil
    }
    defer { first.release(); second.release() }
    let batch = Task { await model.loadCalendarFiles(model.calendarFileTargets) }
    try await waitUntil { first.isHeld && second.isHeld }
    XCTAssertTrue(stub.queries("/subscribe/files/1").isEmpty)
    second.release()
    try await waitUntil { model.card(id: "1")?.obtainedEpisodes == [5] }
    XCTAssertNil(model.card(id: "3")?.obtainedEpisodes)
    XCTAssertEqual(model.card(id: "2")?.obtainedEpisodes, [5])
    first.release()
    await batch.value
    XCTAssertEqual(model.card(id: "3")?.obtainedEpisodes, [5])
    XCTAssertFalse(first.didTimeout || second.didTimeout)
  }

  func testCalendarAndPanelShareTwoFileScansAndCancelQueuedRequests() async throws {
    serveIncompleteShows([1, 2, 3, 4])
    let service = makeService()
    let model = makeViewModel(service)
    model.select(pageMode: .calendar)
    await model.loadData()
    await model.loadCalendar()
    let first = SubscriptionPageGate()
    let second = SubscriptionPageGate()
    let panelScan = SubscriptionPageGate()
    for id in 1...4 {
      stub.respond("/subscribe/files/\(id)", #"{"episodes":{"5":{"library":[{}]}}}"#)
    }
    stub.beforeRespond = { request in
      switch request.path {
      case "/subscribe/files/4": return { first.wait() }
      case "/subscribe/files/3": return { second.wait() }
      case "/subscribe/files/1": return { panelScan.wait() }
      default: return nil
      }
    }
    defer { first.release(); second.release(); panelScan.release() }
    let calendar = Task {
      await SessionOperation.$isBackground.withValue(true) {
        await model.loadCalendarFiles(model.calendarFileTargets)
      }
    }
    try await waitUntil { first.isHeld && second.isHeld }
    let panel = SubscriptionStatusSheetViewModel(subscriptions: model, subscriber: nil)
    let show = try XCTUnwrap(model.card(id: "1")?.subscribe)
    let cancelled = Task { await panel.load(show) }
    try await waitUntil { service.sessionScope.queuedSubscriptionFileScans == 1 }
    cancelled.cancel()
    await cancelled.value
    try await waitUntil { service.sessionScope.queuedSubscriptionFileScans == 0 }
    let reopened = Task { await panel.load(show) }
    try await waitUntil { service.sessionScope.queuedSubscriptionFileScans == 1 }
    XCTAssertTrue(stub.queries("/subscribe/files/1").isEmpty)
    first.release()
    try await waitUntil { panelScan.isHeld }
    XCTAssertTrue(stub.queries("/subscribe/files/2").isEmpty, "先核对已打开的面板")
    second.release()
    try await waitUntil { model.card(id: "2")?.obtainedEpisodes == [5] }
    panelScan.release()
    await reopened.value
    await calendar.value
    XCTAssertEqual(panel.obtainedEpisodes, [5])
    XCTAssertEqual(stub.queries("/subscribe/files/1").count, 1, "日历与面板共享同一次核对")
    XCTAssertFalse(first.didTimeout || second.didTimeout || panelScan.didTimeout)
  }

  func testLateCalendarFileScanCannotRestoreEpisodesAfterReset() async throws {
    serveIncompleteShows([1])
    let model = makeViewModel(makeService())
    model.select(pageMode: .calendar)
    await model.loadData()
    await model.loadCalendar()
    let gate = SubscriptionPageGate()
    stub.respond("/subscribe/files/1", #"{"episodes":{"5":{"library":[{}]}}}"#)
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/files/1", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let scan = Task { await model.loadCalendarFiles(model.calendarFileTargets) }
    try await waitUntil { gate.isHeld }
    let reset = Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[]")
      .replacingOccurrences(of: #""lack_episode":8"#, with: #""lack_episode":12"#)
    stub.respond("/subscribe", "[\(reset)]")
    await model.refreshSubscriptions(forceRefresh: true)
    gate.release()
    await scan.value
    XCTAssertTrue(model.calendarFileTargets.isEmpty)
    XCTAssertNil(model.card(id: "1")?.obtainedEpisodes)
    guard case .loaded(let schedule) = model.calendar else { return XCTFail("应保留播出日期") }
    XCTAssertEqual(schedule.days.flatMap(\.items).compactMap(\.statusText), ["未下载", "未下载"])
    XCTAssertFalse(gate.didTimeout)
  }

  func testPageModeIsRememberedPerAccount() {
    let service = makeService()
    let viewModel = makeViewModel(service)
    XCTAssertEqual(viewModel.pageMode, .list)
    viewModel.select(pageMode: .history)
    XCTAssertEqual(makeViewModel(service).pageMode, .history, "重新打开页面停在上次的分段")

    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["subscribe": true], user_id: 32, user_name: "mom", avatar: nil)
    XCTAssertEqual(makeViewModel(service).pageMode, .list, "别的账号不受影响")
  }

  func testCalendarPermissionDoesNotHideSubscriptionsOrReadDatesAfterUpgrade() async {
    respondWithLists()
    let service = makeService(
      version: "v3.3.10", permissions: ["subscribe": true], features: ["subscribe.calendar": false])
    let model = makeViewModel(service)
    await model.loadData()
    await model.loadCalendar()
    XCTAssertNotNil(model.calendarKey)
    XCTAssertFalse(stub.queries("/subscribe/calendar").isEmpty)
    let reads = stub.queries("/subscribe/calendar").count
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    await model.loadCalendar()
    XCTAssertFalse(model.supportsCalendar)
    XCTAssertNil(model.calendarKey)
    XCTAssertFalse(model.cards.isEmpty)
    XCTAssertEqual(stub.queries("/subscribe/calendar").count, reads)
    XCTAssertTrue(makeViewModel(makeService(version: "v3.4.0", permissions: ["subscribe": true])).supportsCalendar)
    XCTAssertTrue(makeViewModel(makeService(version: "v3.4.0", features: ["subscribe.calendar": false])).supportsCalendar)
  }

  func testOldBackendsAreNotAskedForTheCalendar() async {
    for (version, supported) in [
      ("", false), ("dev", false), ("v2.15.6", false), ("v3.2.0", false), ("v3.2.1", true), ("v3.2.1-1", true),
    ] {
      stub.reset()
      respondWithLists()
      let viewModel = makeViewModel(makeService(version: version))
      await viewModel.loadData()
      XCTAssertEqual(viewModel.calendarKey != nil, supported, version)
      XCTAssertEqual(viewModel.supportsCalendar, supported, version)
      await viewModel.loadCalendar()
      XCTAssertEqual(stub.queries("/subscribe/calendar").isEmpty, !supported, version)
    }
  }

  /// 电影日期可能是院线首映日，哪个版本都一样：刚上映的电影在卡片和日历上都不报缺资源。
  func testRecentlyReleasedMovieIsNotReportedAsMissing() async {
    let activeMovie =
      #"{"id":2,"name":"某片","type":"电影","year":"2026","media_source":"tmdb","media_id":"200","state":"R","execution_status":{"state":"completed","submitted_count":0}}"#
    for version in ["v3.2.1", "v3.3.5", "v3.3.6", "v3.3.7"] {
      stub.reset()
      stub.respond("/subscribe", #"{"success":true,"data":[\#(activeMovie)]}"#)
      stub.handler = { path, query in
        guard path == "/subscribe/calendar" else { return nil }
        return query["start"] == "2026-11-23"
          ? #"{"success":true,"data":{"total":1,"items":[{"date":"2026-12-20","subscribe":{"id":2}}]}}"#
          : #"{"success":true,"data":{"total":0,"items":[]}}"#
      }
      let viewModel = makeViewModel(makeService(version: version))
      await viewModel.loadData()
      await viewModel.loadCalendar()
      XCTAssertEqual(viewModel.card(id: "2")?.status, .waiting(hasVersion: false), version)
      guard case .loaded(let schedule) = viewModel.calendar else {
        XCTFail("应加载日历: \(version)")
        continue
      }
      let calendarItem = schedule.days.first { $0.date == "2026-12-20" }?.items.first
      XCTAssertEqual(calendarItem?.state, .upcoming, version)
    }
  }

  /// 媒体库是共用的：妈妈订的剧由别人手动补下，卡片也写「下载中」。
  func testDownloadsStartedByOthersCountForTheSubscription() async {
    let momsShow =
      #"{"id":1,"name":"某剧","type":"电视剧","season":1,"media_source":"tmdb","media_id":"100","state":"R","username":"mom","total_episode":12,"lack_episode":12}"#
    stub.respond("/subscribe", #"{"success":true,"data":[\#(momsShow)]}"#)
    stub.respond(
      "/download",
      #"{"success":true,"data":[{"media":{"type":"电视剧","media_source":"tmdb","media_id":"100","season":"S01"},"progress":40.0,"username":"me","userid":"31"}]}"#
    )
    let viewModel = makeViewModel(makeService(version: "v3.2.0"))
    await viewModel.loadData()
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.text(isMovie: false), "下载中 40%")
  }

  func testDownloadScopeFiltersSubscriptionsAndHistoryAndDiscardsLateGlobalResults() async throws {
    let service = makeService(administrator: false)
    let model = makeViewModel(service)
    let history = makeHistory(service)
    let observation = model.$downloads.sink { history.updateDownloads($0) }
    defer { observation.cancel() }
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show)]}"#)
    serveHistory(shows: [Self.show])
    await model.loadData()
    await history.load()
    let foreign = #"{"username":"other","media":{"tmdbid":100,"season":"S01"},"progress":40}"#
    stub.respond("/download", "[\(foreign)]")
    await model.refreshDownloads()
    XCTAssertEqual(model.cards.first?.status.text(isMovie: false), "下载中 40%")
    XCTAssertEqual(history.cards.first?.status.text(isMovie: false), "下载中 40%")
    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/download", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let late = Task { await model.refreshDownloads() }
    try await waitUntil { gate.isHeld }
    service.settingsForTesting = nil
    XCTAssertNil(model.downloads)
    XCTAssertEqual(history.cards.first?.status, .completed(knowsDownloads: false))
    gate.release()
    await late.value
    XCTAssertNil(model.downloads)
    for version in ["unknown", "v3.2.10", "v3.2.11"] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      let own = #"{"userid":"me","media":{"tmdbid":100,"season":"S01"},"progress":20}"#
      let byName = #"{"username":"me","media":{"tmdbid":100,"season":"S01"},"progress":30}"#
      stub.respond("/download", "[\(foreign),\(own),\(byName)]")
      await model.refreshDownloads()
      let expected = version == "v3.2.11" ? "下载中 30%" : "下载中 25%"
      XCTAssertEqual(model.cards.first?.status.text(isMovie: false), expected, version)
      XCTAssertEqual(history.cards.first?.status.text(isMovie: false), expected, version)
    }
  }

  func testSubscriptionDownloadsUseConfirmedMappingsInBothDirectionsWithExactSeasons() async {
    let service = makeService()
    let model = makeViewModel(service)
    let source = #"{"id":3,"name":"某剧","type":"电视剧","season":2,"media_source":"douban","media_id":"123"}"#
    stub.respond("/subscribe", "[\(Self.show),\(source)]")
    stub.respond("/download", #"[{"media":{"type":"电视剧","title":"某剧","tmdbid":100,"season":"S01"},"progress":50}]"#)
    await model.loadData()
    await model.refreshDownloads()
    XCTAssertEqual(model.card(id: "3")?.status, .checking)
    for season in [nil, 2] as [Int?] {
      let mapping = MediaMapping(media_source: "douban", media_id: "123", type: "tv", season: season,
        tmdb_id: 100, tmdb_type: "tv", tmdb_season: 1)
      await service.mediaMappingStore.record(mapping, source: "douban", mediaID: "123", mediaType: "tv",
        requestedSeason: 2, serverKey: service.baseURL)
      await model.refreshDownloads()
      XCTAssertEqual(model.card(id: "3")?.status.text(isMovie: false), season == nil ? nil : "下载中 50%")
    }
    stub.respond("/download", #"[{"media":{"type":"电视剧","media_source":"douban","media_id":"123","season":"S02"},"progress":55}]"#)
    await model.refreshDownloads()
    XCTAssertEqual(model.card(id: "1")?.status.text(isMovie: false), "下载中 55%")
    stub.respond("/download", #"[{"media":{"type":"电视剧","title":"某剧","tmdbid":100,"season":"S02"},"progress":55}]"#)
    await model.refreshDownloads()
    XCTAssertEqual(model.card(id: "3")?.status, .checking)
    XCTAssertTrue(stub.requests("/media/mapping").isEmpty)
  }

  func testWholeSeriesMappingExcludesAnotherDownloadWithTheSameTitleAndSeason() async {
    let service = makeService()
    let model = makeViewModel(service)
    stub.respond("/subscribe", #"[{"id":3,"name":"某剧","type":"电视剧","season":1,"media_source":"douban","media_id":"321"}]"#)
    stub.respond("/download", #"[{"media":{"type":"电视剧","title":"某剧","tmdbid":100,"season":"S01"},"progress":55}]"#)
    await model.loadData()
    await model.refreshDownloads()
    XCTAssertEqual(model.card(id: "3")?.status.text(isMovie: false), "下载中 55%")
    let mapping = MediaMapping(media_source: "douban", media_id: "321", type: "tv", season: nil,
      tmdb_id: 999, tmdb_type: "tv", tmdb_season: nil)
    await service.mediaMappingStore.record(mapping, source: "douban", mediaID: "321", mediaType: "tv",
      requestedSeason: 1, serverKey: service.baseURL)
    await model.refreshDownloads()
    XCTAssertEqual(model.card(id: "3")?.status, .checking)
    XCTAssertTrue(stub.requests("/media/mapping").isEmpty)
  }

  func testSelectionReturnsToAllWhenItsTileDisappears() async {
    respondWithLists()
    let viewModel = makeViewModel(makeService(version: "v3.2.0"))
    await viewModel.loadData()
    viewModel.select(group: .paused)
    XCTAssertEqual(viewModel.cards.map(\.id), ["2"])
    let filtered = viewModel.listIdentity

    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show)]}"#)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertNil(viewModel.group)
    XCTAssertEqual(viewModel.cards.map(\.id), ["1"])
    XCTAssertNotEqual(viewModel.listIdentity, filtered)
    XCTAssertNil(viewModel.card(id: "2"), "面板据此知道订阅已经不在了")

    // 只剩电视剧后不能停在电影上。
    respondWithLists()
    await viewModel.refreshSubscriptions(forceRefresh: true)
    viewModel.select(filter: .init(type: .movie))
    XCTAssertEqual(viewModel.cards.map(\.id), ["2"])
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show)]}"#)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertEqual(viewModel.filter, .init())
    XCTAssertTrue(viewModel.summary.types.isEmpty)
    XCTAssertEqual(viewModel.cards.map(\.id), ["1"])
  }

  /// 按订阅者筛选：数量跟着变，选的人没有这种类型就回到全部类型，人没了就回到所有人。
  func testSubscriberFilterNeverLeavesAnEmptyList() async {
    let mine = #"{"id":1,"name":"某剧","type":"电视剧","season":1,"state":"R","username":"me"}"#
    let film = #"{"id":2,"name":"某片","type":"电影","state":"S","username":"me"}"#
    let mothers = #"{"id":3,"name":"别的剧","type":"电视剧","season":1,"state":"S","username":" 妈妈 "}"#
    stub.respond("/subscribe", #"{"success":true,"data":[\#(mine),\#(film),\#(mothers)]}"#)
    let viewModel = makeViewModel(makeService(version: "v3.2.0"))
    await viewModel.loadData()
    XCTAssertEqual(viewModel.subscriberNames, ["me", "妈妈"])

    viewModel.select(filter: .init(type: .movie, subscriber: "妈妈"))
    XCTAssertEqual(viewModel.filter, .init(subscriber: "妈妈"), "妈妈没有电影")
    XCTAssertEqual(viewModel.cards.map(\.id), ["3"])
    XCTAssertEqual(viewModel.summary.tiles.map(\.count), [1, 1])
    XCTAssertEqual(viewModel.summary.types, [.all, .tv], "类型菜单不收起，只列有的")

    viewModel.select(filter: .init(type: .movie, subscriber: "me"))
    XCTAssertEqual(viewModel.cards.map(\.id), ["2"])

    viewModel.select(filter: .init(subscriber: "妈妈"))
    let filtered = viewModel.listIdentity
    stub.respond("/subscribe", #"{"success":true,"data":[\#(mine),\#(film)]}"#)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertNil(viewModel.filter.subscriber)
    XCTAssertEqual(viewModel.cards.map(\.id), ["2", "1"])
    XCTAssertNotEqual(viewModel.listIdentity, filtered)
  }

  /// 正在试看的卡片：左下角写状态，标题下写哪一集，不写整季的进度。别的设备留下的按普通订阅显示。
  func testTrialCardsShowStatusAndEpisode() async {
    let marker = EpisodeTrialTemporarySubscription.markerPrefix + "abc"
    stub.respond("/subscribe", #"""
      {"success":true,"data":[
        {"id":3,"name":"某剧","type":"电视剧","season":2,"media_source":"tmdb","media_id":"100","state":"S",
         "start_episode":5,"total_episode":5,"lack_episode":1,"filter":"\#(marker)"}
      ]}
      """#)
    let viewModel = makeViewModel(makeService(version: "v3.2.0"))
    await viewModel.loadData()
    XCTAssertEqual(viewModel.cards[0].status, .paused)
    XCTAssertEqual(viewModel.cards[0].subtitle, "第 2 季 · 4/5 集")

    viewModel.updateTrialHolds([EpisodeTrialHold(subscriptionID: 3, marker: marker, state: .active)])
    XCTAssertEqual(viewModel.cards[0].typeText, "试看")
    XCTAssertEqual(viewModel.cards[0].status, .searching)
    XCTAssertEqual(viewModel.cards[0].subtitle, "第 2 季第 5 集")
    XCTAssertEqual(viewModel.summary.tiles.map(\.title), ["全部", "搜索和下载"])
  }

  // MARK: - 状态面板

  nonisolated private static func activity(_ ids: ClosedRange<Int>, next: String?) -> String {
    let items = ids.map {
      #"{"event_id":"e\#($0)","kind":"updated","status":"completed","started_at":"2026-12-2\#(4 - $0 % 4)T10:00:00Z","counts":{}}"#
    }
    return #"{"success":true,"data":{"items":[\#(items.joined(separator: ","))],"next_cursor":\#(next.map { "\"\($0)\"" } ?? "null")}}"#
  }

  private func makePanel(_ service: APIService) -> SubscriptionStatusSheetViewModel {
    let now = now
    return SubscriptionStatusSheetViewModel(subscriptions: makeViewModel(service), subscriber: nil, now: { now })
  }

  private func subscribe(_ json: String = SubscriptionsViewModelTests.show) throws -> Subscribe {
    try JSONDecoder().decode(Subscribe.self, from: Data(json.utf8))
  }

  func testPanelReadsActivityInPages() async throws {
    stub.handler = { path, query in
      guard path == "/subscribe/1/activity" else { return nil }
      if query["kind"] == "search" {
        return #"{"success":true,"data":{"items":[{"event_id":"s","kind":"search","status":"empty","started_at":"2026-12-01T10:00:00Z","counts":{"related":12}}]}}"#
      }
      return query["before"] == nil ? Self.activity(1...3, next: "older") : Self.activity(3...5, next: nil)
    }
    let panel = makePanel(makeService())
    XCTAssertEqual(panel.activityState, .loading)
    let subscribe = try subscribe()
    await panel.load(subscribe)
    XCTAssertEqual(panel.activityState, .loaded)
    XCTAssertEqual(panel.latestSearch?.unsuitableCount, 12)
    XCTAssertEqual(rowCount(panel), 3)
    XCTAssertTrue(panel.hasMore)

    await panel.loadMore(subscribe)
    XCTAssertEqual(rowCount(panel), 5, "两页重合的只算一次")
    XCTAssertFalse(panel.hasMore)

    // 面板开着时重读第一页，已经翻出来的更早活动留着。
    await panel.load(subscribe)
    XCTAssertEqual(rowCount(panel), 5)
    XCTAssertFalse(panel.hasMore)
  }

  private func rowCount(_ panel: SubscriptionStatusSheetViewModel) -> Int { panel.days.map(\.rows.count).reduce(0, +) }

  /// 页脚换任务时旧的还没退出，新的要照常往下读；整页都读过时也要接着往下，不然一直转圈。
  func testPanelKeepsPagingAfterItsTaskIsReplaced() async throws {
    stub.handler = { path, query in
      guard path == "/subscribe/1/activity" else { return nil }
      return switch query["before"] {
      case nil: Self.activity(1...3, next: "older")
      case "older": Self.activity(1...3, next: "oldest")
      default: Self.activity(4...5, next: nil)
      }
    }
    let panel = makePanel(makeService())
    let subscribe = try subscribe()
    await panel.load(subscribe)
    let replaced = Task { await panel.loadMore(subscribe) }
    await Task.yield()
    replaced.cancel()
    await panel.loadMore(subscribe)
    await replaced.value
    XCTAssertEqual(panel.cursor, "oldest")
    await panel.loadMore(subscribe)
    XCTAssertEqual(rowCount(panel), 5)
    XCTAssertFalse(panel.hasMore)
  }

  func testPanelReportsActivityFailureAndSkipsOldBackends() async throws {
    let subscribe = try subscribe()
    for version in ["v3.1.5", "v3.1.5-1", "v3.3.7"] {
      stub.reset()
      let panel = makePanel(makeService(version: version))
      await panel.load(subscribe)
      guard case .failed = panel.activityState else { return XCTFail("读不到应写明失败: \(version)") }
      XCTAssertFalse(stub.queries("/subscribe/1/activity").isEmpty, version)
    }

    for version in ["", "dev", "v3.1.4"] {
      stub.reset()
      let old = makePanel(makeService(version: version))
      await old.load(subscribe)
      XCTAssertEqual(old.activityState, .unsupported, version)
      XCTAssertTrue(stub.queries("/subscribe/1/activity").isEmpty, version)
    }
  }

  /// 订阅记录和缺失集数对得上时不用再核对文件；对不上才查。
  func testPanelChecksFilesOnlyWhenEpisodeRecordsDisagree() async throws {
    stub.respond("/subscribe/files/1", #"""
      {"success":true,"data":{"episodes":{"1":{"download":[],"library":[{"path":"/a"}]},"2":{"download":[],"library":[]}}}}
      """#)
    let service = makeService(version: "v3.1.4")
    let panel = makePanel(service)
    await panel.load(try subscribe())
    XCTAssertTrue(stub.queries("/subscribe/files/1").isEmpty)
    await panel.load(try subscribe(Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[2]")))
    XCTAssertEqual(panel.obtainedEpisodes, [1])
  }

  /// 面板开着期间订阅被重置、换季或换来源时，旧的文件核对结果和 TMDB 播出日期必须清空。
  func testPanelClearsStaleEpisodesAndAirDatesWhenSubscriptionResetsOrChangesSource() async throws {
    stub.respond("/subscribe/files/1", #"""
      {"success":true,"data":{"episodes":{"1":{"download":[],"library":[{"path":"/a"}]}}}}
      """#)
    stub.respond("/tmdb/100/1", #"""
      {"success":true,"data":[{"episode_number":1,"air_date":"2026-12-10"},{"episode_number":2,"air_date":"2026-12-17"}]}
      """#)
    let panel = makePanel(makeService(version: "v3.1.4"))
    let inLibrary = try subscribe(Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[2]"))
    await panel.load(inLibrary)
    XCTAssertEqual(panel.obtainedEpisodes, [1])
    XCTAssertEqual(panel.airDates, [1: "2026-12-10", 2: "2026-12-17"])

    // 重置后记录和缺集数对得上，不能残留重置前的已下载集号。
    let resetShow = try subscribe(#"""
      {"id":1,"name":"某剧","type":"电视剧","season":1,"media_source":"tmdb","media_id":"100","state":"R",
       "total_episode":12,"lack_episode":12,"note":[]}
      """#)
    await panel.load(resetShow)
    XCTAssertNil(panel.obtainedEpisodes)
    XCTAssertEqual(panel.airDates, [1: "2026-12-10", 2: "2026-12-17"])

    // 换来源为豆瓣后没有 TMDB 播出日期，旧的日期必须清空。
    let doubanShow = try subscribe(#"""
      {"id":1,"name":"某剧","type":"电视剧","season":1,"media_source":"douban","media_id":"999","state":"R",
       "total_episode":12,"lack_episode":12,"note":[]}
      """#)
    await panel.load(doubanShow)
    XCTAssertTrue(panel.airDates.isEmpty)
  }

  func testChangedEpisodeDetailsInvalidateFilesEvenWhenProgressCountStaysTheSame() async throws {
    let panel = makePanel(makeService(version: "v3.1.4"))
    let original = try subscribe(Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[2]"))
    stub.respond("/subscribe/files/1", #"{"episodes":{"1":{"library":[{}]}}}"#)
    await panel.load(original)
    XCTAssertEqual(panel.obtainedEpisodes, [1])

    var changed = original
    changed.note = .array([.int(5)])
    stub.respond("/subscribe/files/1", nil)
    await panel.load(changed)
    XCTAssertNil(panel.obtainedEpisodes)
    XCTAssertEqual(stub.queries("/subscribe/files/1").count, 2)
  }

  func testPanelKeepsWholeGridDuringSameSeasonRefreshButNeverAcrossTargets() async throws {
    let service = makeService(version: "v3.1.4")
    let panel = makePanel(service)
    let show = try subscribe(Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[]"))
    stub.respond("/subscribe/files/1", #"{"episodes":{"1":{"library":[{}]},"2":{"library":[{}]},"3":{"library":[{}]},"4":{"library":[{}]}}}"#)
    await panel.load(show)
    let old = SubscriptionCardItem(subscribe: show, status: .checking, trial: nil)
    let original = try XCTUnwrap(panel.episodeDisplay(for: old)?.grid)
    var more = show
    more.lack_episode = 7
    let card = SubscriptionCardItem(subscribe: more, status: .checking, trial: nil)
    let gate = SubscriptionPageGate()
    stub.respond("/subscribe/files/1", #"{"episodes":{"1":{"library":[{}]},"2":{"library":[{}]},"3":{"library":[{}]},"4":{"library":[{}]},"5":{"library":[{}]}}}"#)
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/files/1", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let refresh = Task { await panel.load(card.subscribe) }
    try await waitUntil { gate.isHeld }
    XCTAssertEqual(panel.episodeDisplay(for: card)?.grid, original, "总进度增加但文件还没读完时整份保留")
    XCTAssertEqual(panel.episodeDisplay(for: card)?.isPrevious, true)
    var changed = more
    changed.episode_group = "other"
    XCTAssertNil(panel.episodeDisplay(for: .init(subscribe: changed, status: .checking, trial: nil)))
    gate.release()
    await refresh.value
    XCTAssertEqual(panel.episodeDisplay(for: card)?.grid.cells[4].state, .obtained)
    XCTAssertFalse(gate.didTimeout)
  }

  func testPanelKeepsPreviousGridOnFailureAndReplacesItAfterRecovery() async throws {
    serveIncompleteShows([1])
    let model = makeViewModel(makeService())
    await model.loadData()
    await model.loadCalendar()
    let now = now
    let panel = SubscriptionStatusSheetViewModel(subscriptions: model, subscriber: nil, now: { now })
    stub.respond("/subscribe/files/1", #"{"episodes":{"1":{"library":[{}]},"2":{"library":[{}]},"3":{"library":[{}]},"4":{"library":[{}]}}}"#)
    await panel.load(try XCTUnwrap(model.card(id: "1")?.subscribe))
    let first = try XCTUnwrap(model.card(id: "1"))
    let original = try XCTUnwrap(panel.episodeDisplay(for: first)?.grid)
    XCTAssertNotEqual(original.cells[4].state, .obtained)

    let update = Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[]")
      .replacingOccurrences(of: #""lack_episode":8"#, with: #""lack_episode":7"#)
    stub.respond("/subscribe", "[\(update)]")
    stub.respond("/subscribe/files/1", nil)
    await model.refreshSubscriptions(forceRefresh: true)
    let card = try XCTUnwrap(model.card(id: "1"))
    await panel.load(card.subscribe)
    let previous = try XCTUnwrap(panel.episodeDisplay(for: card))
    XCTAssertEqual(previous.grid, original)
    XCTAssertTrue(previous.isPrevious)
    XCTAssertNil(panel.obtainedEpisodes)
    XCTAssertNil(model.card(id: "1")?.obtainedEpisodes)
    var reset = card.subscribe
    reset.lack_episode = 12
    let resetCard = SubscriptionCardItem(subscribe: reset, status: .checking, trial: nil)
    let cleared = try XCTUnwrap(panel.episodeDisplay(for: resetCard))
    XCTAssertFalse(cleared.isPrevious)
    XCTAssertNotEqual(cleared.grid.cells[3].state, .obtained)

    stub.respond("/subscribe/files/1", #"{"episodes":{"1":{"library":[{}]},"2":{"library":[{}]},"3":{"library":[{}]},"4":{"library":[{}]},"5":{"library":[{}]}}}"#)
    await panel.load(card.subscribe)
    let refreshed = try XCTUnwrap(model.card(id: "1"))
    let current = try XCTUnwrap(panel.episodeDisplay(for: refreshed))
    XCTAssertEqual(current.grid.cells[4].state, .obtained)
    XCTAssertFalse(current.isPrevious)
    XCTAssertEqual(refreshed.obtainedEpisodes, [1, 2, 3, 4, 5])
  }

  func testPanelKeepsLastCompleteGridWhenNewFilesOnlyExplainPartOfTheProgress() async throws {
    let model = makeViewModel(makeService())
    let panel = SubscriptionStatusSheetViewModel(subscriptions: model, subscriber: nil)
    let original = try subscribe()
    await panel.load(original)
    let before = try XCTUnwrap(panel.episodeDisplay(for: .init(subscribe: original, status: .checking, trial: nil)))
    let update = Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[]")
      .replacingOccurrences(of: #""lack_episode":8"#, with: #""lack_episode":7"#)
    stub.respond("/subscribe", "[\(update)]")
    stub.respond("/subscribe/files/1", #"{"episodes":{"5":{"library":[{}]}}}"#)
    await model.loadData()
    await panel.load(try XCTUnwrap(model.card(id: "1")?.subscribe))
    let card = try XCTUnwrap(model.card(id: "1"))
    let display = try XCTUnwrap(panel.episodeDisplay(for: card))
    XCTAssertEqual(card.obtainedEpisodes, [5])
    XCTAssertEqual(display.grid, before.grid)
    XCTAssertTrue(display.isPrevious)
    var changed = card.subscribe
    changed.start_episode = 2
    XCTAssertNil(panel.episodeDisplay(for: .init(subscribe: changed, status: .checking, trial: nil)))
  }

  func testPanelScanUpdatesCalendarAndRejectsResultsForThePreviousSeason() async throws {
    serveIncompleteShows([1])
    let model = makeViewModel(makeService())
    await model.loadData()
    await model.loadCalendar()
    let card = try XCTUnwrap(model.card(id: "1"))
    let panel = SubscriptionStatusSheetViewModel(subscriptions: model, subscriber: nil)
    stub.respond("/subscribe/files/1", #"{"episodes":{"5":{"library":[{}]}}}"#)
    await panel.load(card.subscribe)
    guard case .loaded(let calendar) = model.calendar else { return XCTFail("应已读到日历") }
    XCTAssertEqual(calendar.days.flatMap(\.items).last?.statusText, "已下载")
    let second = Self.show.replacingOccurrences(of: #""season":1"#, with: #""season":2"#)
      .replacingOccurrences(of: "[1,2,3,4]", with: "[]")
    stub.respond("/subscribe", "[\(second)]")
    await model.refreshSubscriptions(forceRefresh: true)
    let next = try XCTUnwrap(model.card(id: "1"))
    XCTAssertNil(next.obtainedEpisodes)
    stub.respond("/subscribe/files/1", nil)
    await panel.load(next.subscribe)
    XCTAssertNil(panel.obtainedEpisodes)
    XCTAssertEqual(stub.queries("/subscribe/files/1").count, 2)
  }

  func testOldFilesRequestCannotClearTheNewSeasonsAirDates() async throws {
    stub.respond("/subscribe/files/1", #"{"episodes":{"1":{"library":[{}]}}}"#)
    stub.respond("/tmdb/100/1", #"[{"episode_number":1,"air_date":"2026-12-01"}]"#)
    stub.respond("/tmdb/100/2", #"[{"episode_number":4,"air_date":"2026-12-20"}]"#)
    let panel = makePanel(makeService(version: "v3.1.4"))
    let firstSeason = try subscribe(Self.show.replacingOccurrences(of: "[1,2,3,4]", with: "[2]"))
    let secondSeason = try subscribe(Self.show.replacingOccurrences(of: #""season":1"#, with: #""season":2"#))
    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/files/1", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let previous = Task { await panel.load(firstSeason) }
    try await waitUntil { gate.isHeld }
    await panel.load(secondSeason)
    XCTAssertEqual(panel.airDates, [4: "2026-12-20"])
    previous.cancel()
    gate.release()
    await previous.value
    XCTAssertFalse(gate.didTimeout)
    XCTAssertEqual(panel.airDates, [4: "2026-12-20"])
    XCTAssertNil(panel.obtainedEpisodes)
  }

  /// 活动加载失败后重读能恢复；刷新时单独查最近搜索临时失败，不能清掉已展示的搜索原因。
  func testPanelKeepsLatestSearchWhenSearchSubrequestFailsOnRefreshAndRecoversFromError() async throws {
    let subscribe = try subscribe()
    let panel = makePanel(makeService())
    await panel.load(subscribe)
    guard case .failed = panel.activityState else { return XCTFail("首次失败应进入失败态") }

    stub.handler = { path, query in
      guard path == "/subscribe/1/activity" else { return nil }
      if query["kind"] == "search" {
        return #"{"success":true,"data":{"items":[{"event_id":"s","kind":"search","status":"empty","started_at":"2026-12-01T10:00:00Z","counts":{"related":12}}]}}"#
      }
      return Self.activity(1...2, next: nil)
    }

    await panel.load(subscribe)
    XCTAssertEqual(panel.activityState, .loaded)
    XCTAssertEqual(panel.latestSearch?.unsuitableCount, 12)

    stub.handler = { path, query in
      guard path == "/subscribe/1/activity" else { return nil }
      return query["kind"] == "search" ? nil : Self.activity(1...2, next: nil)
    }
    await panel.load(subscribe)
    XCTAssertEqual(panel.activityState, .loaded)
    XCTAssertEqual(panel.latestSearch?.unsuitableCount, 12, "子请求临时失败不能抹掉已有的搜索原因")
  }

  // MARK: - 历史

  /// 编号越大越新，默认都是 12 月 23 日完成的。
  nonisolated private static func record(
    _ id: Int, type: String = "电影", date: String = "2026-12-23 10:00:00", more: String = ""
  ) -> String {
    #"""
    {"id":\#(id),"name":"片\#(id)","type":"\#(type)","year":"2025","media_source":"tmdb","media_id":"\#(id)",
     "date":"\#(date)","username":"me","total_episode":0,"unknown_setting":{"keep":[1,2.5,null]}\#(more)}
    """#
  }

  /// 试看第 2 季某一集的记录。
  nonisolated private static func trial(_ id: Int, episode: Int, date: String = "2026-12-23 10:00:00") -> String {
    record(
      id, type: "电视剧", date: date,
      more: #","season":2,"start_episode":\#(episode),"filter":"\#(EpisodeTrialTemporarySubscription.markerPrefix)abc""#)
  }

  /// 和后端一样，每种类型按页码切。
  private func serveHistory(movies: [String] = [], shows: [String] = []) {
    stub.handler = { path, query in
      let all = ["/subscribe/history/电影": movies, "/subscribe/history/电视剧": shows]
      guard let records = all[path], let page = Int(query["page"] ?? ""), let count = Int(query["count"] ?? "")
      else { return nil }
      let slice = records.dropFirst((page - 1) * count).prefix(count)
      return #"{"success":true,"data":[\#(slice.joined(separator: ","))]}"#
    }
  }

  private func serveMovieHistory(_ ids: [Int]) { serveHistory(movies: ids.map { Self.record($0) }) }

  private func makeHistory(_ service: APIService) -> SubscriptionHistoryViewModel {
    let now = now
    return SubscriptionHistoryViewModel(apiService: service, now: { now })
  }

  private func ids(_ history: SubscriptionHistoryViewModel) -> [Int] { history.cards.compactMap { $0.history?.id } }

  private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition())
  }

  func testHistoryShowsDownloadsUntilTheyFinish() async throws {
    stub.respond("/subscribe/history/电影", #"{"success":true,"data":[]}"#)
    stub.respond("/subscribe/history/电视剧", #"""
      {"success":true,"data":[
        {"id":1,"name":"某剧","type":"电视剧","season":2,"media_source":"tmdb","media_id":"100","total_episode":0,
         "date":"2026-12-24 08:00:00"},
        {"name":"缺编号","type":"电视剧"},
        {"id":2,"name":"旧剧","type":"电视剧","season":1,"media_source":"tmdb","media_id":"101","date":null}
      ]}
      """#)
    let history = makeHistory(makeService())
    XCTAssertTrue(history.isLoading, "还没开始读时不能显示成空的")
    await history.load()
    XCTAssertFalse(history.isLoading)
    XCTAssertEqual(history.cards.map(\.id), ["history-1", "history-2"], "一条坏数据不拖垮整页，编号和订阅的分开")
    XCTAssertEqual(history.cards.map(\.subtitle), ["第 2 季 · 今天", "第 1 季"])
    XCTAssertEqual(history.cards.map { $0.status.text(isMovie: false) }, [nil, nil], "没读到下载列表前不说已完成")

    let tasks = try JSONDecoder().decode([SubscriptionDownloadTask].self, from: Data(
      #"[{"media":{"type":"电视剧","tmdbid":100,"season":"S02"},"progress":45.2,"left_time":"2时10分5秒"}]"#.utf8))
    history.updateDownloads(tasks)
    XCTAssertEqual(history.cards.map { $0.status.text(isMovie: false) }, ["下载中 45%", "已完成"])
    XCTAssertEqual(
      SubscriptionStatusExplanation(history.cards[0], latestSearch: nil).detail, "还剩 2 小时 10 分。下载完成后会自动整理入库。")
    history.updateDownloads([])
    XCTAssertEqual(history.cards.map { $0.status.text(isMovie: false) }, ["已完成", "已完成"])
  }

  /// 电影和电视剧按完成时间混排；试看不混在里面，单独一栏。
  func testHistoryMergesTypesAndKeepsTrialsApart() async throws {
    serveHistory(
      movies: [Self.record(9, date: "2026-12-22 10:00:00"), Self.record(3, date: "2026-12-01 10:00:00")],
      shows: [
        Self.trial(12, episode: 6, date: "2026-12-24 09:00:00"),
        Self.record(8, type: "电视剧", date: "2026-12-23 10:00:00", more: #","season":1"#),
        Self.trial(7, episode: 5, date: "2026-12-10 10:00:00"),
      ])
    let history = makeHistory(makeService())
    await history.load()
    XCTAssertEqual(ids(history), [8, 9, 3])
    XCTAssertEqual(history.cards.map(\.typeText), ["电视剧", "电影", "电影"])
    XCTAssertEqual(history.summary.tiles.map(\.title), ["订阅", "试看"])
    XCTAssertEqual(history.summary.tiles.map(\.count), [3, 2])
    XCTAssertEqual(history.summary.types, [.all, .tv, .movie])

    let identity = history.listIdentity
    history.select(group: .trial)
    XCTAssertEqual(ids(history), [12, 7])
    XCTAssertEqual(history.cards.map(\.typeText), ["试看", "试看"])
    XCTAssertEqual(history.cards[0].subtitle, "第 2 季第 6 集 · 今天")
    XCTAssertNotEqual(history.listIdentity, identity)
    XCTAssertNotNil(history.card(id: "history-8"), "面板从全部记录里找")

    // 试看都是剧集，选了电影就没有这一栏，回到订阅。
    history.select(filter: .init(type: .movie))
    XCTAssertEqual(history.group, .subscription)
    XCTAssertEqual(ids(history), [9, 3])
    XCTAssertEqual(history.summary.tiles.map(\.count), [2])
  }

  /// 只试看过的，默认那一栏是空的，但还是能切到试看。
  func testHistoryWithOnlyTrialsStillOffersThem() async throws {
    serveHistory(shows: [Self.trial(1, episode: 5)])
    let history = makeHistory(makeService())
    await history.load()
    XCTAssertTrue(history.cards.isEmpty)
    XCTAssertTrue(history.hasRecords)
    XCTAssertEqual(history.summary.tiles.map(\.count), [0, 1])
    history.select(group: .trial)
    let record = try XCTUnwrap(history.cards.first?.history)
    stub.respond("/subscribe/history/1", #"{"success":true}"#)
    _ = try await history.delete(record)
    XCTAssertEqual(history.group, .subscription, "试看删完后这一栏收起")
    XCTAssertFalse(history.hasRecords)
  }

  func testHistoryFollowsTheAccountsTypes() async {
    let none = makeHistory(makeService(permissions: ["subscribe": false]))
    await none.load()
    XCTAssertTrue(stub.queries("/subscribe/history/电视剧").isEmpty, "没有权限时不请求")
    XCTAssertTrue(stub.queries("/subscribe/history/电影").isEmpty)
    XCTAssertFalse(none.isLoading)
  }

  /// 数量要写在筛选栏上，所以每次都读到底；服务器不按页给时也要停得下来。
  func testHistoryReadsEveryPage() async throws {
    let all = Array((1...450).reversed())
    serveMovieHistory(all)
    let history = makeHistory(makeService())
    await history.load()
    XCTAssertEqual(ids(history), all)
    XCTAssertEqual(stub.queries("/subscribe/history/电影").map { $0["page"] }, ["1", "2", "3"])

    // 又完成了一部，在别处删了两部。
    let identity = history.listIdentity
    let changed = [451] + all.filter { ![449, 10].contains($0) }
    serveMovieHistory(changed)
    await history.load()
    XCTAssertEqual(ids(history), changed)
    XCTAssertEqual(history.listIdentity, identity, "重读不换列表，位置不变")

    let repeated = (1...200).reversed().map { Self.record($0) }.joined(separator: ",")
    stub.handler = nil
    stub.respond("/subscribe/history/电影", #"{"success":true,"data":[\#(repeated)]}"#)
    stub.respond("/subscribe/history/电视剧", #"{"success":true,"data":[]}"#)
    let before = stub.queries("/subscribe/history/电影").count
    await history.load()
    XCTAssertEqual(ids(history).count, 200)
    XCTAssertEqual(stub.queries("/subscribe/history/电影").count, before + 2)
  }

  func testHistoryDeletionMovesFocusAndSurvivesAnOlderRead() async throws {
    serveMovieHistory([3, 2, 1])
    for id in 1...3 { stub.respond("/subscribe/history/\(id)", #"{"success":true,"data":{"status":"deleted"}}"#) }
    let history = makeHistory(makeService())
    await history.load()
    XCTAssertEqual(history.cards[0].subtitle, "2025 · 昨天")
    history.cardFocused("history-3")

    // 重读在途时删掉一条，读回来的还是删除前的，不能又冒出来。
    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/history/电影", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let reading = Task { await history.load() }
    try await waitUntil { gate.isHeld }
    let first = try await history.delete(try XCTUnwrap(history.card(id: "history-3")?.history))
    XCTAssertTrue(first.success)
    XCTAssertEqual(stub.requests("/subscribe/history/3").map(\.method), ["DELETE"])
    XCTAssertEqual(history.focusTarget, "history-2", "焦点落到补上来的那张")
    gate.release()
    await reading.value
    XCTAssertFalse(gate.didTimeout)
    XCTAssertEqual(ids(history), [2, 1])

    history.cardFocused("history-1")
    XCTAssertNil(history.focusTarget)
    _ = try await history.delete(try XCTUnwrap(history.card(id: "history-1")?.history))
    XCTAssertEqual(history.focusTarget, "history-2", "删的是最后一张就往前一张")
  }

  /// 第一次没读到时失败提示一直在，「重试」上的焦点不丢；读到过以后再失败，旧的照常显示。
  func testHistoryRecoversAfterFailures() async throws {
    let history = makeHistory(makeService())
    let first = await history.load()
    XCTAssertFalse(first)
    XCTAssertNotNil(history.loadError)
    XCTAssertFalse(history.isLoading)
    var changes: [Bool] = []
    let observation = history.$isLoading.sink { changes.append($0) }
    await history.load()
    XCTAssertFalse(changes.contains(true), "再读时不回到整页转圈")
    observation.cancel()

    // 有一种类型读不到就算没读到，不能只显示一半。
    stub.respond("/subscribe/history/电影", #"{"success":true,"data":[\#(Self.record(1))]}"#)
    let half = await history.load()
    XCTAssertFalse(half)
    XCTAssertFalse(history.hasRecords)

    stub.respond("/subscribe/history/电影", nil)
    serveMovieHistory([2, 1])
    let recovered = await history.load()
    XCTAssertTrue(recovered)
    XCTAssertNil(history.loadError)
    XCTAssertEqual(ids(history), [2, 1])

    stub.handler = nil
    await history.load()
    XCTAssertNotNil(history.loadError)
    XCTAssertEqual(ids(history), [2, 1])

    serveMovieHistory([])
    await history.load()
    XCTAssertNil(history.loadError)
    XCTAssertFalse(history.hasRecords)
  }

  /// 订阅和历史轮流用同一个海报墙，换回哪一份都要能接管，否则图片不加载、只显示前几排。
  func testEveryListCanTakeThePosterWallBack() async {
    serveHistory(movies: [Self.record(1)], shows: [Self.trial(2, episode: 5)])
    let service = makeService()
    let viewModel = makeViewModel(service)
    let history = makeHistory(service)
    let lifecycle = PageImageLifecycle()
    let nodes = GridDOMRetentionController(listIdentity: viewModel.listIdentity, itemIDs: ["a"], columnCount: 6)
    let images = GridImageLifecycleController(
      listIdentity: viewModel.listIdentity, itemIDs: ["a"], columnCount: 6, imageLifecycle: lifecycle)
    func assertTakesOver(_ identity: GridListIdentity, _ name: String) {
      XCTAssertTrue(nodes.reconcile(listIdentity: identity, itemIDs: ["b"]), name)
      XCTAssertTrue(images.reconcile(listIdentity: identity, itemIDs: ["b"]), name)
    }
    history.renewListIdentity()
    await history.load()
    assertTakesOver(history.listIdentity, "进历史")
    history.select(group: .trial)
    assertTakesOver(history.listIdentity, "试看")
    history.select(group: .subscription)
    assertTakesOver(history.listIdentity, "换回订阅")
    viewModel.renewListIdentity()
    assertTakesOver(viewModel.listIdentity, "回订阅页")
    history.renewListIdentity()
    assertTakesOver(history.listIdentity, "再进历史")
  }

  func testHistoryDeletionFailureKeepsTheRecord() async throws {
    serveMovieHistory([1])
    let history = makeHistory(makeService())
    await history.load()
    let record = try XCTUnwrap(history.cards.first?.history)
    stub.respond("/subscribe/history/1", #"{"success":false,"message":"无权删除该订阅历史"}"#)
    let result = try await history.delete(record)
    XCTAssertFalse(result.success)
    XCTAssertEqual(result.message, "无权删除该订阅历史")
    XCTAssertEqual(ids(history), [1])

    // 不知道删没删掉时重新读。
    stub.respond("/subscribe/history/1", nil)
    removeFromServerDuringDelete()
    do {
      _ = try await history.delete(record)
      XCTFail("没有回执应报错")
    } catch { XCTAssertEqual(APIError.WriteFailure(error), .unknown) }
    XCTAssertEqual(stub.requests("/subscribe/history/1").map(\.method), ["DELETE", "DELETE"])
    try await waitUntil { history.cards.isEmpty }
  }

  /// 核对通过后，模拟服务器在处理 DELETE 时移除记录，下一次读才看得到变更。
  private func removeFromServerDuringDelete(keeping movies: [String] = []) {
    let backend = stub
    backend.beforeRespond = { [weak backend] request in
      guard request.method == "DELETE" else { return nil }
      backend?.handler = { path, _ in
        switch path {
        case "/subscribe/history/电影": "[\(movies.joined(separator: ","))]"
        case "/subscribe/history/电视剧": "[]"
        default: nil
        }
      }
      return nil
    }
  }

  func testHistoryDeleteRechecksTheExactArchiveAndStopsOnReadFailure() async throws {
    serveMovieHistory([2, 1])
    let history = makeHistory(makeService())
    await history.load()
    let original = try XCTUnwrap(history.cards.first?.history)
    stub.handler = nil
    do {
      _ = try await history.delete(original)
      XCTFail("核对失败不能删除")
    } catch { XCTAssertEqual(APIError.WriteFailure(error), .notSent) }
    XCTAssertNotNil(history.currentCard(for: original))

    let reused = Self.record(2, date: "2026-12-24 10:00:00")
    serveHistory(movies: [reused, Self.record(1)])
    do {
      _ = try await history.delete(original)
      XCTFail("同媒体、同编号但完成时间不同也不能删除")
    } catch { XCTAssertEqual(APIError.WriteFailure(error), .notSent) }
    try await waitUntil { history.currentCard(for: original) == nil }
    XCTAssertEqual(history.cards.first?.history?.completedDay, "2026-12-24")
    XCTAssertTrue(stub.requests("/subscribe/history/2").isEmpty)
  }

  func testHistoryDeleteStopsWhenLocalRecordChangesDuringVerification() async throws {
    serveMovieHistory([2, 1])
    let history = makeHistory(makeService())
    await history.load()
    let original = try XCTUnwrap(history.cards.first?.history)
    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/history/电影", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let deleting = Task { try await history.delete(original) }
    try await waitUntil { gate.isHeld }
    serveHistory(movies: [Self.record(2).replacingOccurrences(of: #""media_id":"2""#, with: #""media_id":"7""#)])
    await history.load()
    gate.release()
    do {
      _ = try await deleting.value
      XCTFail("迟到的原记录不能授权删除新记录")
    } catch { XCTAssertEqual(APIError.WriteFailure(error), .notSent) }
    XCTAssertFalse(gate.didTimeout)
    XCTAssertTrue(stub.requests("/subscribe/history/2").isEmpty)
    XCTAssertEqual(history.cards.first?.subscribe.media_id, "7")
  }

  func testHistoryDeleteFindsArchiveOnSecondPage() async throws {
    serveMovieHistory(Array((1...201).reversed()))
    stub.respond("/subscribe/history/1", #"{"success":true}"#)
    let history = makeHistory(makeService())
    await history.load()
    let record = try XCTUnwrap(history.card(id: "history-1")?.history)
    let deleted = try await history.delete(record)
    XCTAssertTrue(deleted.success)
    XCTAssertEqual(stub.queries("/subscribe/history/电影").map { $0["page"] }, ["1", "2", "1", "2"])
    XCTAssertEqual(stub.requests("/subscribe/history/1").map(\.method), ["DELETE"])
    XCTAssertNil(history.currentCard(for: record))
  }

  /// 在别处已经删掉的记录，MoviePilot 会回 404：重新读一遍，卡片才会消失。
  func testDeletingARecordRemovedElsewhereRefreshesTheList() async throws {
    serveMovieHistory([2, 1])
    let history = makeHistory(makeService())
    await history.load()
    let record = try XCTUnwrap(history.cards.first?.history)
    removeFromServerDuringDelete(keeping: [Self.record(1)])
    stub.missingPath = "/subscribe/history/2"
    do {
      _ = try await history.delete(record)
      XCTFail("没有这条记录应报错")
    } catch { XCTAssertTrue((error as? APIError)?.isNotFound == true) }
    XCTAssertEqual(stub.requests("/subscribe/history/2").map(\.method), ["DELETE"])
    try await waitUntil { self.ids(history) == [1] }
  }

  /// 和 Web 一样把整条记录原样交回去，TV 不认识的设置也在。
  func testResubscribeSendsTheWholeRecord() async throws {
    serveMovieHistory([7])
    stub.respond("/subscribe", #"{"success":true,"data":{"id":12}}"#)
    let service = makeService()
    let history = makeHistory(service)
    await history.load()
    var notices = 0
    let observer = NotificationCenter.default.publisher(for: .subscriptionSaveDidComplete, object: service).sink { _ in notices += 1 }
    defer { observer.cancel() }
    let succeeded = try await history.resubscribe(try XCTUnwrap(history.cards.first?.history))
    XCTAssertTrue(succeeded)
    XCTAssertEqual(notices, 1)
    let request = try XCTUnwrap(stub.requests("/subscribe").first { $0.method == "POST" })
    XCTAssertEqual(
      try JSONDecoder().decode(JSONValue.self, from: request.body),
      try JSONDecoder().decode(JSONValue.self, from: Data(Self.record(7).utf8)))
    XCTAssertEqual(ids(history), [7], "记录还在")
  }

  func testHistoryResubscribePreservesBusinessRejection() async throws {
    serveMovieHistory([7])
    stub.respond("/subscribe", #"{"success":false,"message":"已存在此订阅"}"#)
    let history = makeHistory(makeService())
    await history.load()
    let record = try XCTUnwrap(history.cards.first?.history)
    do {
      _ = try await history.resubscribe(record)
      XCTFail("拒绝创建时不能当成成功")
    } catch {
      XCTAssertEqual(APIError.subscriptionFailureText(error, fallback: "重新订阅失败"), "已存在此订阅")
      XCTAssertEqual(ids(history), [7])
    }
  }

  /// 正在重新订阅时不能吞掉同条记录的删除。
  func testHistoryResubscribeDoesNotBlockDeletion() async throws {
    serveMovieHistory([7])
    stub.respond("/subscribe", #"{"success":true,"data":{"id":12}}"#)
    stub.respond("/subscribe/history/7", #"{"success":true,"data":{"status":"deleted"}}"#)
    let history = makeHistory(makeService())
    await history.load()
    let record = try XCTUnwrap(history.cards.first?.history)

    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.method == "POST", request.path == "/subscribe" else { return nil }
      return { gate.holdOnce() }
    }
    defer { gate.release() }

    let resubscribeTask = Task { try await history.resubscribe(record) }
    try await waitUntil { gate.isHeld }

    let deleted = try await history.delete(record)
    XCTAssertTrue(deleted.success)
    XCTAssertEqual(stub.requests("/subscribe/history/7").map(\.method), ["DELETE"])
    XCTAssertTrue(history.cards.isEmpty)

    gate.release()
    let resubscribed = try await resubscribeTask.value
    XCTAssertTrue(resubscribed)
    XCTAssertFalse(gate.didTimeout, "删除应在重新订阅仍在途时完成")
  }

  /// 后来又读了一遍，或者会话已经失效，迟到的旧响应不能覆盖。
  func testHistoryIgnoresLateResponses() async throws {
    serveMovieHistory([2, 1])
    let service = makeService()
    let history = makeHistory(service)
    await history.load()

    let gate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/history/电影", gate.claimOnce() else { return nil }
      return { gate.wait() }
    }
    defer { gate.release() }
    let stale = Task { await history.load() }
    try await waitUntil { gate.isHeld }
    serveMovieHistory([3, 2, 1])
    await history.load()
    XCTAssertEqual(ids(history), [3, 2, 1])
    gate.release()
    await stale.value
    XCTAssertFalse(gate.didTimeout, "后一次应在旧请求释放前完成")
    XCTAssertEqual(ids(history), [3, 2, 1])

    let sessionGate = SubscriptionPageGate()
    serveMovieHistory([4, 3, 2, 1])
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/history/电影", sessionGate.claimOnce() else { return nil }
      return { sessionGate.wait() }
    }
    defer { sessionGate.release() }
    let staleSession = Task { await history.load() }
    try await waitUntil { sessionGate.isHeld }
    service.invalidate()
    sessionGate.release()
    await staleSession.value
    XCTAssertFalse(sessionGate.didTimeout)
    XCTAssertEqual(ids(history), [3, 2, 1], "会话失效后旧响应不能写入")
    XCTAssertNil(history.loadError)
  }

  func testHistoryPanelReadsActivityByHistoryID() async throws {
    stub.respond("/subscribe/1/activity", Self.activity(1...3, next: "older"))
    let now = now
    let panel = SubscriptionStatusSheetViewModel(
      subscriptions: makeViewModel(makeService()), subscriber: nil, isHistory: true, now: { now })
    let subscribe = try subscribe()
    await panel.load(subscribe)
    await panel.loadMore(subscribe)
    XCTAssertEqual(stub.queries("/subscribe/1/activity").map { $0["history"] }, ["true", "true"])
    XCTAssertTrue(stub.queries("/subscribe/files/1").isEmpty)
  }
}

private final class SubscriptionPageGate: @unchecked Sendable {
  private let lock = NSLock()
  private let semaphore = DispatchSemaphore(value: 0)
  private var claimed = false
  private var held = false
  private var timedOut = false

  var isHeld: Bool { lock.withLock { held } }
  var didTimeout: Bool { lock.withLock { timedOut } }

  func claimOnce() -> Bool {
    lock.withLock {
      guard !claimed else { return false }
      claimed = true
      return true
    }
  }

  func holdOnce() {
    guard claimOnce() else { return }
    wait()
  }

  func wait() {
    lock.withLock { held = true }
    if semaphore.wait(timeout: .now() + 5) == .timedOut {
      lock.withLock { timedOut = true }
    }
  }

  func release() { semaphore.signal() }
}

private final class SubscriptionPageStub: @unchecked Sendable {
  typealias Handler = @Sendable (String, [String: String]) -> String?
  struct Request {
    let method: String
    let path: String
    let query: [String: String]
    let body: Data
  }

  private let lock = NSLock()
  private var recorded: [Request] = []
  private var fixed: [String: String] = [:]
  private var custom: Handler?
  private var missing: String?
  private var hook: (@Sendable (Request) -> (@Sendable () -> Void)?)?

  /// 返回延迟闭包时，响应会在独立线程等待后再写回，不阻塞其他并发请求。
  var beforeRespond: (@Sendable (Request) -> (@Sendable () -> Void)?)? {
    get { lock.withLock { hook } }
    set { lock.withLock { hook = newValue } }
  }

  /// 这个路径返回 404。
  var missingPath: String? {
    get { lock.withLock { missing } }
    set { lock.withLock { missing = newValue } }
  }

  /// 按路径（`/api/v1` 之后）和参数给回包；没有设置的路径返回 502。
  var handler: Handler? {
    get { lock.withLock { custom } }
    set { lock.withLock { custom = newValue } }
  }

  func respond(_ path: String, _ body: String?) { lock.withLock { fixed[path] = body } }
  func queries(_ path: String) -> [[String: String]] {
    requests(path).map(\.query)
  }
  func requests(_ path: String) -> [Request] { lock.withLock { recorded.filter { $0.path == path } } }
  func reset() { lock.withLock { (recorded, fixed, custom, missing, hook) = ([], [:], nil, nil, nil) } }

  func prepare(_ request: Request) -> (body: String?, statusCode: Int, wait: (@Sendable () -> Void)?) {
    let (handler, hook, missing) = lock.withLock {
      recorded.append(request)
      return (custom, self.hook, self.missing)
    }
    let body = handler?(request.path, request.query) ?? lock.withLock { fixed[request.path] }
    let statusCode = request.path == missing ? 404 : body == nil ? 502 : 200
    return (body, statusCode, hook?(request))
  }
}

private final class SubscriptionPageDeliveryBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stopped = false
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func stop() {
    lock.withLock { stopped = true }
  }

  func deliver(url: URL, statusCode: Int, body: String?) {
    guard !lock.withLock({ stopped }) else { return }
    let response = HTTPURLResponse(
      url: url, statusCode: statusCode, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: Data((body ?? #"{"message":"读取失败"}"#).utf8))
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }
}

private final class SubscriptionPageURLProtocol: URLProtocol {
  static let stub = SubscriptionPageStub()
  private let boxLock = NSLock()
  private var deliveryBox: SubscriptionPageDeliveryBox?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "subscription-page-tests.local"
  }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let path = url.path.replacingOccurrences(of: "/api/v1", with: "")
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    let (body, statusCode, wait) = Self.stub.prepare(.init(
      method: request.httpMethod ?? "GET", path: path, query: query, body: Self.bodyData(request)))
    let box = SubscriptionPageDeliveryBox(protocolInstance: self, client: client)
    boxLock.withLock { deliveryBox = box }
    if let wait {
      DispatchQueue.global().async {
        wait()
        box.deliver(url: url, statusCode: statusCode, body: body)
      }
    } else {
      box.deliver(url: url, statusCode: statusCode, body: body)
    }
  }

  override func stopLoading() {
    boxLock.withLock { deliveryBox }?.stop()
  }

  private static func bodyData(_ request: URLRequest) -> Data {
    guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
    return data
  }
}
