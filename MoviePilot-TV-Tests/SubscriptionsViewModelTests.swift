import Combine
import XCTest

@testable import MoviePilot_TV

/// 订阅页和状态面板怎么读数据：辅助数据读不到不影响列表，旧版 MoviePilot 不发它没有的请求。
@MainActor
final class SubscriptionsViewModelTests: XCTestCase {
  /// 2026-12-24 20:00（上海时间）。
  private let now = Date(timeIntervalSince1970: 1_798_113_600)

  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscriptionPageURLProtocol.self))
    stub.reset()
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(SubscriptionPageURLProtocol.self)
    stub.reset()
    super.tearDown()
  }

  private var stub: SubscriptionPageStub { SubscriptionPageURLProtocol.stub }

  private func makeService(version: String = "v3.3.7", permissions: [String: Bool] = ["subscribe": true, "manage": true])
    -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://subscription-page-tests.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(permissions["manage"] == true),
      permissions: permissions, user_id: 31, user_name: "me", avatar: nil)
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
      return query["start"] == "2026-11-24"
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
      viewModel.card(id: "1")?.status, .noResource(missing: SubscriptionMissingEpisodes(numbers: [5], isExact: true)))
    let windows = stub.queries("/subscribe/calendar").map { [$0["start"], $0["end"]] }
    XCTAssertEqual(windows, [["2026-11-24", "2027-02-25"], ["2027-02-25", "2027-03-24"]], "接口一次最多给 93 天")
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
      viewModel.card(id: "1")?.status, .noResource(missing: SubscriptionMissingEpisodes(numbers: [5], isExact: true)))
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

  /// 电影日历日期从 v3.3.6 起才是数字发行日；更低版本是院线首映日，过去日期在卡片和日历上都不应报缺资源。
  func testMovieCalendarPastDateRequiresDigitalReleaseVersion() async {
    let activeMovie =
      #"{"id":2,"name":"某片","type":"电影","year":"2026","media_source":"tmdb","media_id":"200","state":"R","execution_status":{"state":"completed","submitted_count":0}}"#
    for (version, treatsAsOverdue) in [
      ("v3.2.1", false), ("v3.3.5", false), ("v3.3.6", true), ("v3.3.6-1", true), ("v3.3.7", true),
    ] {
      stub.reset()
      stub.respond("/subscribe", #"{"success":true,"data":[\#(activeMovie)]}"#)
      stub.handler = { path, query in
        guard path == "/subscribe/calendar" else { return nil }
        return query["start"] == "2026-11-24"
          ? #"{"success":true,"data":{"total":1,"items":[{"date":"2026-12-20","subscribe":{"id":2}}]}}"#
          : #"{"success":true,"data":{"total":0,"items":[]}}"#
      }
      let viewModel = makeViewModel(makeService(version: version))
      await viewModel.loadData()
      await viewModel.loadCalendar()
      XCTAssertEqual(
        viewModel.card(id: "2")?.status,
        treatsAsOverdue ? .noResource(missing: nil) : .waiting(hasVersion: false),
        version)
      guard case .loaded(let schedule) = viewModel.calendar else {
        XCTFail("应加载日历: \(version)")
        continue
      }
      let calendarItem = schedule.days.first { $0.date == "2026-12-20" }?.items.first
      XCTAssertEqual(calendarItem?.state, treatsAsOverdue ? .missing : .upcoming, version)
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
    viewModel.select(type: .movie)
    XCTAssertEqual(viewModel.cards.map(\.id), ["2"])
    stub.respond("/subscribe", #"{"success":true,"data":[\#(Self.show)]}"#)
    await viewModel.refreshSubscriptions(forceRefresh: true)
    XCTAssertEqual(viewModel.typeFilter, .all)
    XCTAssertEqual(viewModel.cards.map(\.id), ["1"])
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
    return SubscriptionStatusSheetViewModel(apiService: service, subscriber: nil, now: { now })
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

  /// 编号越大越新，都是 12 月 23 日完成的。
  nonisolated private static func record(_ id: Int, type: String = "电影") -> String {
    #"""
    {"id":\#(id),"name":"片\#(id)","type":"\#(type)","year":"2025","media_source":"tmdb","media_id":"\#(id)",
     "date":"2026-12-23 10:00:00","username":"me","total_episode":0,"unknown_setting":{"keep":[1,2.5,null]}}
    """#
  }

  /// 按服务器上现有的编号分页，和后端一样每次按页码切。
  private func serveMovieHistory(_ ids: [Int]) {
    stub.handler = { path, query in
      guard path == "/subscribe/history/电影", let page = Int(query["page"] ?? ""), let count = Int(query["count"] ?? "")
      else { return nil }
      let records = ids.dropFirst((page - 1) * count).prefix(count).map { Self.record($0) }
      return #"{"success":true,"data":[\#(records.joined(separator: ","))]}"#
    }
  }

  private func makeHistory(_ service: APIService) -> SubscriptionHistoryViewModel {
    let now = now
    return SubscriptionHistoryViewModel(apiService: service, now: { now })
  }

  private func ids(_ history: SubscriptionHistoryViewModel) -> [Int] { history.cards.compactMap { $0.history?.id } }

  /// 往下翻一页：聚焦最后一张。
  private func loadNextPage(_ history: SubscriptionHistoryViewModel) async throws {
    let requests = stub.queries("/subscribe/history/电影").count
    history.loadMore(history.cards.last?.id)
    try await waitUntil { self.stub.queries("/subscribe/history/电影").count > requests && !history.isLoadingMore }
  }

  private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition())
  }

  func testHistoryShowsDownloadsUntilTheyFinish() async throws {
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

  func testHistoryFollowsTheAccountsTypes() async {
    let service = makeService(permissions: ["subscribe": true])
    XCTAssertEqual(makeHistory(service).types, [.tv, .movie])
    let none = makeHistory(makeService(permissions: ["subscribe": false]))
    XCTAssertTrue(none.types.isEmpty)
    await none.load()
    XCTAssertTrue(stub.queries("/subscribe/history/电视剧").isEmpty, "没有权限时不请求")
  }

  func testHistoryPagesStayCompleteAfterDeleting() async throws {
    let all = Array((1...70).reversed())
    serveMovieHistory(all)
    stub.respond("/subscribe/history/70", #"{"success":true,"data":{"status":"deleted"}}"#)
    stub.respond("/subscribe/history/69", #"{"success":true}"#)
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    XCTAssertEqual(ids(history), Array(all.prefix(30)))
    XCTAssertEqual(history.cards[0].subtitle, "2025 · 昨天")

    // 删掉两条，后面的整体前移，接着翻不能漏。
    history.cardFocused("history-70")
    for id in [70, 69] {
      serveMovieHistory(all.filter { $0 < id })
      let record = try XCTUnwrap(history.card(id: "history-\(id)")?.history)
      let result = try await history.delete(record)
      XCTAssertTrue(result.success)
      XCTAssertEqual(history.focusTarget, "history-\(id - 1)", "焦点落到补上来的那张")
      history.cardFocused("history-\(id - 1)")
      XCTAssertNil(history.focusTarget)
    }
    XCTAssertEqual(stub.requests("/subscribe/history/70").map(\.method), ["DELETE"])

    // 第一页末尾补进来的旧记录接在后面，不能当成新完成的插到前面。
    await history.load()
    XCTAssertEqual(ids(history), Array(all[2..<32]))

    try await loadNextPage(history)
    try await loadNextPage(history)
    XCTAssertEqual(ids(history), Array(all[2...]))
    let requests = stub.queries("/subscribe/history/电影").count
    history.loadMore(history.cards.last?.id)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(stub.queries("/subscribe/history/电影").count, requests, "到底后不再请求")
  }

  func testHistoryPicksUpNewlyFinishedWithoutLosingItsPlace() async throws {
    serveMovieHistory(Array((1...40).reversed()))
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    let identity = history.listIdentity
    serveMovieHistory(Array((1...42).reversed()))
    await history.load()
    XCTAssertEqual(ids(history), Array((11...42).reversed()))
    XCTAssertEqual(history.listIdentity, identity)
    try await loadNextPage(history)
    XCTAssertEqual(ids(history), Array((1...42).reversed()))

    // 新的超过一页，和已读的接不上，重新读。
    serveMovieHistory(Array((1...100).reversed()))
    await history.load()
    try await waitUntil { !history.isLoading }
    XCTAssertEqual(ids(history), Array((71...100).reversed()))
    XCTAssertNotEqual(history.listIdentity, identity)
  }

  /// 在别处删掉的（网页、MoviePilot 自动清理），再进来时也要消失；往下翻不能因此漏掉。
  func testHistoryDropsRecordsRemovedElsewhere() async throws {
    let all = Array((1...100).reversed())
    serveMovieHistory(all)
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    try await loadNextPage(history)
    XCTAssertEqual(ids(history), Array(all[0..<60]))
    let identity = history.listIdentity

    let kept = all.filter { ![99, 90].contains($0) }
    serveMovieHistory([101] + kept)
    await history.load()
    XCTAssertEqual(ids(history).prefix(30), ([101] + kept).prefix(30))
    XCTAssertEqual(history.listIdentity, identity, "对得上就不重新加载")
    while history.cards.count < 99 { try await loadNextPage(history) }
    XCTAssertEqual(ids(history), [101] + kept)

    serveMovieHistory([])
    await history.load()
    XCTAssertTrue(history.cards.isEmpty)
    XCTAssertFalse(history.isLoading)
  }

  /// 第一页没读到时，再进来要能自己恢复；还读不到时失败提示一直在，「重试」上的焦点不丢。
  func testHistoryRecoversAfterTheFirstPageFails() async throws {
    for recovered in [[2, 1], []] {
      stub.handler = nil
      let history = makeHistory(makeService())
      history.select(.movie)
      await history.load()
      XCTAssertTrue(history.hasError)
      var sawLoading = false
      let observation = history.objectWillChange.sink { sawLoading = sawLoading || history.isLoading }
      await history.load()
      XCTAssertTrue(history.hasError)
      XCTAssertFalse(sawLoading)
      XCTAssertFalse(history.isLoading)
      observation.cancel()

      serveMovieHistory(recovered)
      await history.load()
      try await waitUntil { !history.isLoading }
      XCTAssertFalse(history.hasError)
      XCTAssertEqual(ids(history), recovered)
    }
  }

  /// 往下翻失败时，新完成的照样出现在最前面。
  func testHistoryPicksUpNewlyFinishedAfterPagingFails() async throws {
    serveMovieHistory(Array((1...40).reversed()))
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    stub.handler = nil
    try await loadNextPage(history)
    XCTAssertTrue(history.hasError)
    serveMovieHistory(Array((1...41).reversed()))
    await history.load()
    XCTAssertEqual(ids(history).first, 41)
    try await loadNextPage(history)
    XCTAssertEqual(ids(history), Array((1...41).reversed()))
  }

  /// 订阅和历史的两类轮流用同一个海报墙，换回哪一份都要能接管，否则图片不加载、只显示前几排。
  func testEveryListCanTakeThePosterWallBack() async {
    respondWithLists()
    let service = makeService()
    let viewModel = makeViewModel(service)
    let history = makeHistory(service)
    await viewModel.loadData()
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
    history.select(.movie)
    await history.load()
    assertTakesOver(history.listIdentity, "电影")
    history.select(.tv)
    assertTakesOver(history.listIdentity, "换回电视剧")
    viewModel.renewListIdentity()
    assertTakesOver(viewModel.listIdentity, "回订阅")
    history.renewListIdentity()
    assertTakesOver(history.listIdentity, "再进历史")
  }

  func testHistoryDeletionFailureKeepsTheRecord() async throws {
    serveMovieHistory([1])
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    let record = try XCTUnwrap(history.cards.first?.history)
    stub.respond("/subscribe/history/1", #"{"success":false,"message":"无权删除该订阅历史"}"#)
    let result = try await history.delete(record)
    XCTAssertFalse(result.success)
    XCTAssertEqual(result.message, "无权删除该订阅历史")
    XCTAssertEqual(ids(history), [1])

    // 不知道删没删掉时重新读。
    stub.respond("/subscribe/history/1", nil)
    serveMovieHistory([])
    do {
      _ = try await history.delete(record)
      XCTFail("没有回执应报错")
    } catch {}
    try await waitUntil { !history.isLoading }
    XCTAssertTrue(history.cards.isEmpty)
  }

  /// 在别处已经删掉的记录，MoviePilot 会回 404：重新读一遍，卡片才会消失。
  func testDeletingARecordRemovedElsewhereRefreshesTheList() async throws {
    serveMovieHistory([2, 1])
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    let record = try XCTUnwrap(history.cards.first?.history)
    serveMovieHistory([1])
    stub.missingPath = "/subscribe/history/2"
    do {
      _ = try await history.delete(record)
      XCTFail("没有这条记录应报错")
    } catch {}
    try await waitUntil { !history.isLoading }
    XCTAssertEqual(ids(history), [1])
  }

  /// 和 Web 一样把整条记录原样交回去，TV 不认识的设置也在。
  func testResubscribeSendsTheWholeRecord() async throws {
    serveMovieHistory([7])
    stub.respond("/subscribe", #"{"success":true,"data":{"id":12}}"#)
    let service = makeService()
    let history = makeHistory(service)
    history.select(.movie)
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

  /// 正在重新订阅时不能吞掉同条记录的删除；无法定位列表的未知类型记录也不能静默报删除成功。
  func testHistoryResubscribeDoesNotBlockDeletionAndUnknownTypeFailsClosed() async throws {
    serveMovieHistory([7])
    stub.respond("/subscribe", #"{"success":true,"data":{"id":12}}"#)
    stub.respond("/subscribe/history/7", #"{"success":true,"data":{"status":"deleted"}}"#)
    let history = makeHistory(makeService())
    history.select(.movie)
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

    let unknown = try JSONDecoder().decode(SubscriptionHistoryRecord.self, from: Data(Self.record(99, type: "音乐").utf8))
    let rejected = try await history.delete(unknown)
    XCTAssertFalse(rejected.success)
    XCTAssertTrue(stub.requests("/subscribe/history/99").isEmpty)
  }

  /// 切回历史重读第一页在途时，若并发刷新已完成或会话已失效，迟到的旧响应不能覆写新列表。
  func testHistoryFirstPageIgnoresStaleResponseAfterRefreshAndSessionInvalidation() async throws {
    serveMovieHistory([2, 1])
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    XCTAssertEqual(ids(history), [2, 1])

    let refreshGate = SubscriptionPageGate()
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/history/电影", refreshGate.claimOnce() else { return nil }
      return { refreshGate.wait() }
    }
    defer { refreshGate.release() }

    let staleLoad = Task { await history.load() }
    try await waitUntil { refreshGate.isHeld }

    serveMovieHistory([3, 2, 1])
    history.retry()
    try await waitUntil { !history.isLoading && self.ids(history) == [3, 2, 1] }

    refreshGate.release()
    await staleLoad.value
    XCTAssertFalse(refreshGate.didTimeout, "并发刷新应在旧请求释放前完成")
    XCTAssertEqual(ids(history), [3, 2, 1], "旧第一页不能覆盖已完成的重新刷新")

    // 会话失效后迟到的第一页也不能写回。
    stub.beforeRespond = nil
    serveMovieHistory([2, 1])
    let invalidatedService = makeService()
    let invalidatedHistory = makeHistory(invalidatedService)
    invalidatedHistory.select(.movie)
    await invalidatedHistory.load()
    XCTAssertEqual(ids(invalidatedHistory), [2, 1])

    let sessionGate = SubscriptionPageGate()
    serveMovieHistory([4, 3, 2, 1])
    stub.beforeRespond = { request in
      guard request.path == "/subscribe/history/电影", sessionGate.claimOnce() else { return nil }
      return { sessionGate.wait() }
    }
    defer { sessionGate.release() }

    let staleSessionLoad = Task { await invalidatedHistory.load() }
    try await waitUntil { sessionGate.isHeld }
    invalidatedService.invalidate()
    sessionGate.release()
    await staleSessionLoad.value
    XCTAssertFalse(sessionGate.didTimeout)
    XCTAssertEqual(ids(invalidatedHistory), [2, 1], "会话失效后旧响应不能写入")
  }

  func testHistoryPanelReadsActivityByHistoryID() async throws {
    stub.respond("/subscribe/1/activity", Self.activity(1...3, next: "older"))
    let now = now
    let panel = SubscriptionStatusSheetViewModel(
      apiService: makeService(), subscriber: nil, isHistory: true, now: { now })
    let subscribe = try subscribe()
    await panel.load(subscribe)
    await panel.loadMore(subscribe)
    XCTAssertEqual(stub.queries("/subscribe/1/activity").map { $0["history"] }, ["true", "true"])
    XCTAssertTrue(stub.queries("/subscribe/files/1").isEmpty)
  }

  /// 翻页出错后，若外部把历史删成不足一页或全部删空，对账应清除错误态并停止多余翻页；
  /// 本地把残余条目删空时，若此前翻页出错未确认到底，应重新刷新。
  func testHistoryReconcileToShortOrEmptyPageClearsPagingErrorAndStopsLoadingMore() async throws {
    serveMovieHistory(Array((1...40).reversed()))
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()

    stub.handler = nil
    try await loadNextPage(history)
    XCTAssertTrue(history.hasError)

    // 外部删成 20 条（不足一页）：清掉旧翻页错误且已到底，聚焦末尾不再多发 page=1。
    serveMovieHistory(Array((1...20).reversed()))
    await history.load()
    XCTAssertEqual(ids(history), Array((1...20).reversed()))
    XCTAssertFalse(history.hasError)
    let requestsAfterShort = stub.queries("/subscribe/history/电影").count
    history.loadMore(history.cards.last?.id)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(stub.queries("/subscribe/history/电影").count, requestsAfterShort, "不足一页对账后不应再请求")

    // 翻页失败后外部删空：不能把合法空态显示成加载失败。
    serveMovieHistory(Array((1...40).reversed()))
    history.retry()
    try await waitUntil { !history.isLoading && self.ids(history).count == 30 }
    stub.handler = nil
    try await loadNextPage(history)
    XCTAssertTrue(history.hasError)
    serveMovieHistory([])
    await history.load()
    XCTAssertTrue(history.cards.isEmpty)
    XCTAssertFalse(history.hasError)

    // 翻页连续失败到终态后在本地删光当前页，应重新刷新确认服务端状态。
    let single = makeHistory(makeService())
    single.select(.movie)
    serveMovieHistory(Array((1...31).reversed()))
    await single.load()
    stub.handler = nil
    for _ in 0..<3 { try await loadNextPage(single) }
    XCTAssertTrue(single.hasError)
    serveMovieHistory([1])
    for id in ids(single) {
      stub.respond("/subscribe/history/\(id)", #"{"success":true}"#)
      let record = try XCTUnwrap(single.card(id: "history-\(id)")?.history)
      _ = try await single.delete(record)
    }
    try await waitUntil { !single.isLoading && !single.hasError && self.ids(single) == [1] }
  }

  /// 异常服务端反复返回同一批已知记录时，历史翻页应在上限处停止，不陷入死循环。
  func testHistoryPagingStopsWhenServerRepeatsKnownPages() async throws {
    let repeated = Array((1...30).reversed()).map { Self.record($0) }.joined(separator: ",")
    stub.respond("/subscribe/history/电影", #"{"success":true,"data":[\#(repeated)]}"#)
    let history = makeHistory(makeService())
    history.select(.movie)
    await history.load()
    XCTAssertEqual(ids(history).count, 30)

    try await loadNextPage(history)
    let totalRequests = stub.queries("/subscribe/history/电影").count
    XCTAssertEqual(totalRequests, 21, "首次 1 次加最多连续跳过 20 页重复后应停止")
    history.loadMore(history.cards.last?.id)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(stub.queries("/subscribe/history/电影").count, totalRequests, "达到上限判到底后不再请求")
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
