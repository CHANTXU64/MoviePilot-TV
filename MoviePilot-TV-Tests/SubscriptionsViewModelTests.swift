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

    // 下载列表读不到时不留旧进度，也不影响列表。
    stub.respond("/download", nil)
    await viewModel.refreshDownloads()
    XCTAssertEqual(viewModel.card(id: "1")?.status.group, .noResource)
    XCTAssertFalse(viewModel.subscriptionsLoadFailed)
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

  func testOldBackendsAreNotAskedForTheCalendar() async {
    respondWithLists()
    for (version, supported) in [("v2.15.6", false), ("v3.2.0", false), ("v3.2.1", true)] {
      let viewModel = makeViewModel(makeService(version: version))
      await viewModel.loadData()
      XCTAssertEqual(viewModel.calendarKey != nil, supported, version)
      XCTAssertEqual(viewModel.supportsCalendar, supported, version)
      await viewModel.loadCalendar()
      XCTAssertEqual(stub.queries("/subscribe/calendar").isEmpty, !supported, version)
    }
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
    XCTAssertEqual(panel.loadedCount, 3)
    XCTAssertTrue(panel.hasMore)

    await panel.loadMore(subscribe)
    XCTAssertEqual(panel.loadedCount, 5, "两页重合的只算一次")
    XCTAssertFalse(panel.hasMore)

    // 面板开着时重读第一页，已经翻出来的更早活动留着。
    await panel.load(subscribe)
    XCTAssertEqual(panel.loadedCount, 5)
    XCTAssertFalse(panel.hasMore)
  }

  func testPanelReportsActivityFailureAndSkipsOldBackends() async throws {
    let subscribe = try subscribe()
    let panel = makePanel(makeService())
    await panel.load(subscribe)
    guard case .failed = panel.activityState else { return XCTFail("读不到应写明失败") }

    stub.reset()
    let old = makePanel(makeService(version: "v3.1.4"))
    await old.load(subscribe)
    XCTAssertEqual(old.activityState, .unsupported)
    XCTAssertTrue(stub.queries("/subscribe/1/activity").isEmpty)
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
}

private final class SubscriptionPageStub: @unchecked Sendable {
  typealias Handler = @Sendable (String, [String: String]) -> String?

  private let lock = NSLock()
  private var recorded: [(path: String, query: [String: String])] = []
  private var fixed: [String: String] = [:]
  private var custom: Handler?

  /// 按路径（`/api/v1` 之后）和参数给回包；没有设置的路径返回 502。
  var handler: Handler? {
    get { lock.withLock { custom } }
    set { lock.withLock { custom = newValue } }
  }

  func respond(_ path: String, _ body: String?) { lock.withLock { fixed[path] = body } }
  func queries(_ path: String) -> [[String: String]] {
    lock.withLock { recorded.filter { $0.path == path }.map(\.query) }
  }
  func reset() { lock.withLock { (recorded, fixed, custom) = ([], [:], nil) } }

  func body(_ path: String, _ query: [String: String]) -> String? {
    let handler = lock.withLock {
      recorded.append((path, query))
      return custom
    }
    return handler?(path, query) ?? lock.withLock { fixed[path] }
  }
}

private final class SubscriptionPageURLProtocol: URLProtocol {
  static let stub = SubscriptionPageStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "subscription-page-tests.local"
  }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let path = url.path.replacingOccurrences(of: "/api/v1", with: "")
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    let body = Self.stub.body(path, query)
    let response = HTTPURLResponse(
      url: url, statusCode: body == nil ? 502 : 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data((body ?? #"{"message":"读取失败"}"#).utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
