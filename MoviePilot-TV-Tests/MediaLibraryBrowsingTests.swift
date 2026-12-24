import Combine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaLibraryBrowsingTests: XCTestCase {
  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(LibraryURLProtocol.self))
    LibraryURLProtocol.stub.reset()
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(LibraryURLProtocol.self)
    LibraryURLProtocol.stub.reset()
    super.tearDown()
  }

  private var stub: LibraryStub { LibraryURLProtocol.stub }

  private lazy var fixture = makeFixture()
  private func makeService() -> APIService { fixture.service }

  private func makeFixture() -> (service: APIService, servers: [MediaLibraryServer]) {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://library-tests.local"
    service.tokenForTesting = "library-token"
    service.currentUserForTesting = Token(
      access_token: "library-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: ["discovery": true], user_id: 21, user_name: "library-admin", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.7")
    // 同一账号的设置在用例之间共用，先清掉上一个用例留下的。
    for id in [AccountPreferenceID.mediaLibraryVisibility, .mediaLibraryOrder, .mediaLibraryBrowse] {
      service.accountData.setData(nil, for: id)
    }
    let catalog = service.sessionScope.playbackCoordinator.serverPoolForTesting.catalog(in: LibraryStub.configurations)
    return (service, catalog.browsableServers)
  }

  private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
  }

  private func server(_ name: String = "家里") -> MediaLibraryServer {
    fixture.servers.first { $0.name == name }!
  }

  private func library(
    _ id: String = "7", type: String = "电影", serverType: String = "emby", count: Int? = 100,
    on server: MediaLibraryServer? = nil
  ) throws -> MediaLibrary {
    let info = try decode(MediaServerLibrary.self, #"""
      {"id":"\#(id)","name":"库\#(id)","type":"\#(type)","item_count":\#(count.map(String.init) ?? "null"),
       "server_type":"\#(serverType)","server_id":"abc","link":"http://emby.local/web/index.html#!/videos?serverId=abc"}
      """#)
    return MediaLibrary(server: server ?? self.server(), info: info)
  }

  /// 回包在网络线程上生成，不能绑在主线程上。
  nonisolated private static func page(
    _ ids: some Sequence<Int>, type: String = "Movie", played: Set<Int> = [], hasMore: Bool, next: Int? = nil, total: Int = 0
  ) -> String {
    let items = ids.map {
      #"{"item_id":"\#($0)","item_type":"\#(type)","title":"片\#($0)","media_type":"电影","played":\#(played.contains($0))}"#
    }
    return #"{"success":true,"data":{"items":[\#(items.joined(separator: ","))],"total_count":\#(total),"has_more":\#(hasMore)"#
      + (next.map { #","next_start_index":\#($0)"# } ?? "") + "}}"
  }

  private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
    for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), line: line)
  }

  // MARK: - 解码和条目

  func testLibraryListDropsMusicAndBrokenEntries() async throws {
    stub.respond("/library", #"""
      {"success":true,"data":[
        {"id":3,"name":"国内电影","type":"电影","item_count":12,"server_type":"Plex","image":"","image_list":["a.jpg",null]},
        {"id":"4","name":"歌","type":"音乐"},{"name":"没有编号"},{"id":"5","name":"杂项","type":"未知"}]}
      """#)
    let service = makeService()
    let libraries = try await service.fetchMediaServerLibraries(server: server())
    XCTAssertEqual(libraries.map(\.id), ["3", "5"])
    XCTAssertEqual(libraries.map(\.kind), [.movie, .mixed])
    XCTAssertEqual(libraries[0].serverType, .plex)
    XCTAssertNil(libraries[0].image, "空地址当作没有封面")
    XCTAssertEqual(libraries[0].posters, ["a.jpg"])
    XCTAssertEqual(stub.queries("/library").first?["hidden"], "true")

    service.sessionScope.invalidateAllCaches()
    _ = try await service.fetchMediaServerLibraries(server: server())
    XCTAssertEqual(stub.queries("/library").count, 2, "清空接口缓存后重新读")
  }

  func testUgreenLibrariesNeedTheConnectionThatSeparatesThem() async throws {
    stub.handler = { _, query in
      query["server"] == "内部"
        ? #"{"success":true,"data":[{"id":"1","name":"电影","type":"电影","server_type":"ugreen","image_list":["a.jpg"]}]}"#
        : #"{"success":true,"data":[{"id":"1","item_id":"1","name":"电影","type":"电影","server_type":"ugreen","image":"a.jpg"}]}"#
    }
    let service = makeService()
    let shared = try await service.fetchMediaServerLibraries(server: server("内部"))
    XCTAssertEqual(shared.map(\.id), [], "几个库读到的是同一批内容，不列出来")
    let separate = try await service.fetchMediaServerLibraries(server: server("媒体库服务"))
    XCTAssertEqual(separate.map(\.id), ["1"])
  }

  func testBrowseItemBecomesPosterItemWithLibraryServerIdentity() throws {
    let library = try library(serverType: "plex")
    func item(_ json: String) throws -> MediaServerPlayItem? {
      MediaServerPlayItem(try decode(MediaServerBrowseItem.self, json), in: library.info)
    }
    let show = try XCTUnwrap(item(
      #"{"item_id":88,"item_type":"Series","title":"剧","year":2024,"media_type":"电视剧","poster":"p.jpg","played":false,"unplayed_count":3}"#))
    XCTAssertEqual(show.item_id?.value, "88")
    XCTAssertEqual(show.raw_id?.value, "88", "Plex 的条目深链靠它")
    XCTAssertEqual(show.title, "剧")
    XCTAssertEqual(show.subtitle, "2024")
    XCTAssertEqual(show.watchText, "3 集未看")
    XCTAssertEqual(show.server_id?.value, "abc")
    XCTAssertEqual(show.server_type, .plex)
    XCTAssertEqual(try item(#"{"item_id":"1","item_type":"Movie","title":"片","played":true,"unplayed_count":0}"#)?.watchText, "已看")
    XCTAssertNil(try item(#"{"item_id":"1","item_type":"Movie","title":"片"}"#)?.watchText)
    let collection = try XCTUnwrap(item(#"{"item_id":"9","item_type":"BoxSet","title":"系列"}"#))
    XCTAssertTrue(collection.isCollection)
    XCTAssertEqual(collection.type, "合集")
    XCTAssertNil(try item(#"{"item_id":"1","item_type":"Folder","title":"文件夹"}"#))

    let season = try XCTUnwrap(item(
      #"{"item_id":"5","item_type":"Season","title":"第 3 季","series_name":"剧","year":2024,"media_type":"电视剧"}"#))
    XCTAssertEqual(season.title, "剧")
    XCTAssertNil(season.subtitle, "这一季的年份不是剧的首播年份")
    let video = try XCTUnwrap(item(#"{"item_id":"6","item_type":"Video","title":"家庭录像","media_type":"电影"}"#))
    XCTAssertEqual(video.playbackKind, .movie, "没归类的视频按影片处理")
  }

  func testVersionGateOpensFromBrowseRelease() {
    func canBrowse(_ version: String?, admin: Bool = true) -> Bool {
      InAppPlaybackAvailability(canRequestSuperUserEndpoints: admin, backendVersion: BackendVersion(version))
        .canBrowseLibraries
    }
    XCTAssertFalse(canBrowse(nil))
    XCTAssertFalse(canBrowse("v3.2.9"))
    XCTAssertTrue(canBrowse("v3.2.10"))
    XCTAssertFalse(canBrowse("v3.2.10", admin: false), "普通账号还读不到首页的媒体服务器内容")
    XCTAssertTrue(canBrowse("v3.3.2", admin: false))
  }

  // MARK: - 请求参数

  func testQuerySendsOnlySelectedConditions() throws {
    var options = MediaLibraryBrowseOptions()
    var query = MediaServerBrowseQuery(server: server(), libraryID: "7", itemTypes: "Movie", options: options, limit: 48)
    XCTAssertEqual(query.params.compactMapValues { $0 }, [
      "server": "家里", "library_id": "7", "item_type": "Movie", "sort_by": "date_created", "sort_order": "desc",
      "start_index": "0", "limit": "48",
    ])
    options.select(.name)
    XCTAssertTrue(options.isAscending, "按名称从 A 开始")
    options.genre = "动作"
    options.year = 2024
    options.watchState = .unplayed
    query.options = options
    query.keyword = "星"
    let params = query.params.compactMapValues { $0 }
    XCTAssertEqual(params["sort_order"], "asc")
    XCTAssertEqual(params["genre"], "动作")
    XCTAssertEqual(params["year"], "2024")
    XCTAssertEqual(params["played_filter"], "unplayed")
    XCTAssertEqual(params["keyword"], "星")
  }

  func testTrimemediaNeverSendsItemType() throws {
    XCTAssertNil(try library(serverType: "trimemedia").itemTypes)
    XCTAssertEqual(try library(type: "未知").itemTypes, "Movie,Series")
    XCTAssertEqual(try library(type: "合集").itemTypes, "BoxSet")
  }

  func testLegacyRecognitionHistoryKeepsOnlyCheckedTitlesOnNextWrite() throws {
    let api = makeService()
    let account = api.accountData
    defer { account.setData(nil, for: .libraryRecognitionHistory) }
    typealias Entry = LibraryRecognitionHistory.Entry
    let now = Date()
    let added = now.addingTimeInterval(-40 * 86400)
    let old = [
      "listed": Entry(addedAt: added),
      "matched": Entry(addedAt: added, checkedAt: now, tmdbID: 123),
      "stopped": Entry(addedAt: added, checkedAt: now),
    ]
    let original = try JSONEncoder().encode(old)
    account.setData(original, for: .libraryRecognitionHistory)
    let history = api.sessionScope.libraryRecognition
    XCTAssertEqual(history.match("matched", account: account), 123)
    XCTAssertFalse(history.shouldCheck("stopped"))
    XCTAssertTrue(history.shouldCheck("listed"))
    XCTAssertEqual(account.data(for: .libraryRecognitionHistory), original, "只读历史不改写文件")
    history.record(nil, key: "new", account: account)
    let data = try XCTUnwrap(account.data(for: .libraryRecognitionHistory))
    let saved = try JSONDecoder().decode([String: Entry].self, from: data)
    XCTAssertEqual(Set(saved.keys), ["matched", "stopped", "new"])
    XCTAssertEqual(saved["matched"]?.tmdbID, 123)
    XCTAssertEqual(saved["stopped"]?.shouldCheck(at: now.addingTimeInterval(86400)), false)
  }

  func testRecognitionUsesFirstResultAndBacksOffWithoutStoppingOnTransportFailure() throws {
    let api = makeService()
    let account = api.accountData
    account.setData(nil, for: .libraryRecognitionHistory)
    defer { account.setData(nil, for: .libraryRecognitionHistory) }
    let history = api.sessionScope.libraryRecognition
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let day: TimeInterval = 86400
    func advance(_ seconds: TimeInterval) { history.now = { start.addingTimeInterval(seconds) } }
    advance(0)
    XCTAssertTrue(history.shouldCheck("first"))
    history.record(nil, key: "first", account: account)
    advance(3599)
    XCTAssertFalse(history.shouldCheck("first"))
    advance(3600)
    XCTAssertTrue(history.shouldCheck("first"))
    advance(2 * day)
    history.record(nil, key: "first", account: account)
    advance(3 * day - 1)
    XCTAssertFalse(history.shouldCheck("first"))
    advance(3 * day)
    XCTAssertTrue(history.shouldCheck("first"))
    advance(8 * day)
    history.record(nil, key: "first", account: account)
    advance(15 * day - 1)
    XCTAssertFalse(history.shouldCheck("first"))
    advance(15 * day)
    XCTAssertTrue(history.shouldCheck("first"))
    advance(30 * day)
    history.failed("first")
    XCTAssertFalse(history.shouldCheck("first"))
    advance(30 * day + 300)
    XCTAssertTrue(history.shouldCheck("first"))
    history.record(nil, key: "first", account: account)
    advance(90 * day)
    XCTAssertFalse(history.shouldCheck("first"))
    XCTAssertTrue(history.shouldCheck("old"), "首次发现的老视频仍允许一次识别")
    history.record(nil, key: "old", addedAt: start, account: account)
    XCTAssertFalse(history.shouldCheck("old"))
    XCTAssertTrue(history.shouldCheck("renamed"))
  }

  // MARK: - 浏览页

  func testReplacingServerStopsOldPageAndDoesNotMixLibraries() async throws {
    let service = makeService()
    let library = try library()
    stub.respond("/browse", Self.page(0..<48, hasMore: true, next: 48))
    stub.respond("/filters", #"{"success":true,"data":{"genres":["动作"]}}"#)
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: library), apiService: service)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let old = library.server.destination
    stub.respond("/browse", Self.page(48..<70, hasMore: false))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let load = Task { await model.paginator.loadMore() }
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    let pool = service.sessionScope.playbackCoordinator.serverPoolForTesting
    let changed = pool.catalog(in: [MediaServerConf(name: "家里", type: "plex", enabled: FlexibleBool(true))])
    XCTAssertNotEqual(changed.browsableServers.first?.destination, old)
    gate.signal()
    await load.value
    XCTAssertTrue(model.paginator.isRetired)
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertTrue(model.filters.genres.isEmpty)
    model.search("电影")
    await model.loadInitialData()
    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").count, 2)
    XCTAssertEqual(stub.queries("/filters").count, 1)
  }

  func testPagingDoesNotRefreshCatalogOrDisplaceRecognitionHistory() async throws {
    let api = makeService()
    let account = api.accountData
    defer { account.setData(nil, for: .libraryRecognitionHistory) }
    let history = LibraryRecognitionHistory.Entry(addedAt: .distantPast, checkedAt: Date(timeIntervalSince1970: 123), tmdbID: 123)
    let stored = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: (0..<4096).map { ("old-\($0)", history) }))
    account.setData(stored, for: .libraryRecognitionHistory)
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: api)
    let path = "/api/v1/system/setting/MediaServers"
    stub.respond("/filters", #"{"success":true,"data":{"genres":["动作"]}}"#)
    stub.respond("/browse", Self.page(0..<48, hasMore: true, next: 48))
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let first = stub.queries(path).count
    XCTAssertGreaterThan(first, 0)
    stub.respond("/browse", Self.page(48..<96, hasMore: false))
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.count, 96)
    XCTAssertEqual(stub.queries(path).count, first, "翻页只读内容")
    XCTAssertTrue(account.data(for: .libraryRecognitionHistory) == stored, "浏览不改写已识别记录")
    model.paginator.startRefresh()
    try await waitUntil { self.stub.queries("/browse").count == 3 }
    XCTAssertEqual(stub.queries(path).count, first + 1, "主动刷新重新核对目录")
  }

  func testGridCardStopsFocusWorkUnderPushedCollectionAndReactivatesOnPop() throws {
    let api = makeService()
    let home = HomeViewModel(apiService: api)
    let library = try library()
    let item = try XCTUnwrap(MediaServerPlayItem(
      try decode(MediaServerBrowseItem.self,
        #"{"item_id":"1","item_type":"Movie","title":"片名","media_type":"电影"}"#), in: library.info))
    let navigation = ImageNavigationCoordinator(apiService: api)
    defer { navigation.retire() }
    navigation.setStackPresentation(isSelected: true, scenePhase: .active)
    let entry = navigation.push(MediaLibraryBrowseRequest(library: library))
    let lifecycle = navigation.lifecycle(for: entry)
    let list = GridListIdentity.make()
    func card() -> MediaLibraryGridCard {
      MediaLibraryGridCard(
        viewModel: home, item: item, library: library, listIdentity: list, itemIndex: 0, itemCount: 1,
        imageConfigurationIdentity: api.imageConfigurationIdentity, pagePhase: lifecycle.phase,
        onPlay: { _ in }, onOpenCollection: {}, onFocus: { _ in })
    }
    let visible = card()
    XCTAssertTrue(visible.body.isPageActive)
    let collection = try XCTUnwrap(MediaServerPlayItem(
      try decode(MediaServerBrowseItem.self,
        #"{"item_id":"9","item_type":"BoxSet","title":"合集"}"#), in: library.info))
    navigation.push(MediaLibraryBrowseRequest(library: library, collection: collection))
    XCTAssertTrue(navigation.isStackInteractive)
    let covered = card()
    XCTAssertNotEqual(visible, covered)
    XCTAssertFalse(covered.body.isPageActive)
    navigation.path.removeLast()
    XCTAssertEqual(card(), visible)
    XCTAssertTrue(card().body.isPageActive)
  }

  func testSearchRechecksServerEvenWhileHomePollingIsPaused() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    stub.respond("/filters", #"{"success":true,"data":{}}"#)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 3 }
    stub.respond("/api/v1/system/setting/MediaServers", #"{"value":[{"name":"家里","type":"plex","enabled":true}]}"#)
    model.search("电影")
    try await waitUntil { model.paginator.isRetired }
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertEqual(stub.queries("/browse").count, 1, "旧库编号不能交给同名的新服务器")
  }

  func testShortPageFollowsSmallerForwardCursorWithoutSkippingTitles() async throws {
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let start = Int(query["start_index"] ?? "") ?? 0
      return start == 0 ? Self.page(0..<30, hasMore: true, next: 30) : Self.page(start..<60, hasMore: false)
    }
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: makeService())
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 30 }
    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, ["0", "30"])
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<60).map { "片\($0)" })
  }

  func testFiveDirectoryPagesDoNotHideFollowingMovies() async throws {
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      if start < 240 { return Self.page(start..<(start + 48), type: "Directory", hasMore: true) }
      return Self.page(240..<243, hasMore: false)
    }
    let model = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try library(serverType: "trimemedia")), apiService: makeService())
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isFirstLoading }
    XCTAssertEqual(model.paginator.items.map(\.title), ["片240", "片241", "片242"])
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testDirectoryScanCanContinueFromSavedOffsetAfterBoundedEmptyBatch() async throws {
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      return start < 336 ? Self.page(start..<(start + 48), type: "Directory", hasMore: true)
        : Self.page(336..<338, hasMore: false)
    }
    let model = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try library(serverType: "trimemedia")), apiService: makeService())
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isFirstLoading }
    XCTAssertTrue(model.paginator.needsContinuation)
    XCTAssertTrue(model.paginator.hasMore)
    XCTAssertFalse(model.paginator.hasError)
    await model.paginator.startLoadMoreOrRetryAfterError().value
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, (0..<8).map { String($0 * 48) })
    XCTAssertEqual(model.paginator.items.map(\.title), ["片336", "片337"])
    XCTAssertFalse(model.paginator.hasMore)
    XCTAssertFalse(model.paginator.needsContinuation)
  }

  func testUnplayedRemovalKeepsDeepFocusTargetMountedAndImagesEnabled() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let start = Int(query["start_index"] ?? "") ?? 0
      return Self.page(start..<(start + 48), hasMore: start == 0, total: 96)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    await model.paginator.loadMore()
    let list = model.paginator.listIdentity
    let before = model.paginator.items.map(\.id)
    let columns = MediaCard.defaultGridColumns.count
    let dom = GridDOMRetentionController(listIdentity: list, itemIDs: before, columnCount: columns)
    let lifecycle = PageImageLifecycle()
    let images = GridImageLifecycleController(
      listIdentity: list, itemIDs: before, columnCount: columns, imageLifecycle: lifecycle)
    images.pageImageStackStateDidChange(
      PageImageStackState(isInteractive: true, isForeground: true, releaseEpoch: lifecycle.stackReleaseEpoch))
    dom.setStackInteractive(true)
    dom.setViewActive(true)
    let finished = before[49]
    let next = before[50]
    model.lastFocusedItemID = finished
    XCTAssertTrue(dom.cardFocusChanged(listIdentity: list, itemID: finished, itemIndex: 49, isFocused: true))
    XCTAssertTrue(images.cardFocusChanged(listIdentity: list, itemID: finished, itemIndex: 49, isFocused: true))
    var target: String?
    let subscription = model.focusHandovers.sink { target = $0.next }
    defer { subscription.cancel() }
    model.setPageActive(false)
    stub.handler = { _, _ in Self.page((48..<96).filter { $0 != 49 }, hasMore: false, total: 95) }
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: 100, itemIDs: ["49"], serverName: "家里"))
    try await waitUntil { model.countText == "95 部" }
    model.setPageActive(true)
    let after = model.paginator.items.map(\.id)
    XCTAssertEqual(target, next)
    XCTAssertEqual(model.lastFocusedItemID, next)
    dom.reconcile(listIdentity: model.paginator.listIdentity, itemIDs: after, retaining: model.lastFocusedItemID)
    images.reconcile(listIdentity: model.paginator.listIdentity, itemIDs: after, retaining: model.lastFocusedItemID)
    let mounted = after.prefix(dom.retainedItemCount(for: after.count, listIdentity: list))
    XCTAssertEqual(mounted.firstIndex(of: next), 49)
    XCTAssertTrue(images.allowsImages(listIdentity: list, itemIndex: 49))
    XCTAssertFalse(dom.cardFocusChanged(listIdentity: list, itemID: finished, itemIndex: 49, isFocused: true))
    XCTAssertTrue(dom.cardFocusChanged(listIdentity: list, itemID: next, itemIndex: 49, isFocused: true))
    dom.reconcile(listIdentity: list.advanced(), itemIDs: after, retaining: next)
    XCTAssertEqual(dom.retainedItemLimit, 24, "重置筛选仍应从顶部开始")
  }

  func testCompletedMovieIsRemovedAfterFocusMovesBeforeWriteback() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    stub.respond("/browse", Self.page(0..<48, hasMore: true, next: 48, total: 60))
    stub.respond("/filters", #"{"success":true,"data":{}}"#)
    model.setPageActive(true)
    await model.loadInitialData()
    model.select(watchState: .unplayed)
    try await waitUntil { model.paginator.items.count == 48 }
    model.lastFocusedItemID = model.paginator.items[6].id
    let focused = model.lastFocusedItemID
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      let remaining = (0..<60).filter { $0 != 5 }
      return Self.page(remaining.dropFirst(start).prefix(48), hasMore: start + 48 < 59, total: 59)
    }
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: 100, itemIDs: ["5"], serverName: "家里"))
    try await waitUntil { model.countText == "59 部" }
    XCTAssertFalse(model.paginator.items.contains { $0.item_id?.value == "5" })
    XCTAssertEqual(model.lastFocusedItemID, focused)
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<60).filter { $0 != 5 }.map { "片\($0)" })
  }

  func testAnotherServersMatchingItemIDDoesNotRefreshOrRemoveTheCard() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    stub.respond("/browse", Self.page(0..<10, hasMore: false, total: 10))
    stub.respond("/filters", #"{"success":true,"data":{}}"#)
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 10 }
    model.setPageActive(true)
    model.lastFocusedItemID = model.paginator.items[5].id
    let count = stub.queries("/browse").count
    stub.respond("/browse", Self.page(0..<5, hasMore: false, total: 5))
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: 100, itemIDs: ["5"], serverName: "异地"))
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(stub.queries("/browse").count, count)
    XCTAssertEqual(model.paginator.items.count, 10)
  }

  func testVersionDowngradeClosesLoadedLibrary() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    stub.respond("/filters", #"{"success":true,"data":{}}"#)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 3 }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    XCTAssertTrue(model.paginator.isRetired)
    XCTAssertTrue(model.paginator.items.isEmpty)
    model.search("电影")
    await model.loadInitialData()
    XCTAssertEqual(stub.queries("/browse").count, 1)
  }

  func testPagingFollowsServerPositionAndSkipsPagesWithoutTitles() async throws {
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{"genres":["动作"],"years":[2024]}}"# }
      switch query["start_index"] {
      // 服务端去掉了一部分条目，下一页的位置不等于已显示的条数。
      case "0": return Self.page(0..<40, hasMore: true, next: 60)
      case "60": return Self.page(0..<5, type: "Folder", hasMore: true)
      case "108": return Self.page(39..<45, hasMore: false)
      default: return nil
      }
    }
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: makeService())
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }
    XCTAssertEqual(model.filters.genres, ["动作"])
    XCTAssertEqual(model.countText, "100 部", "没有筛选时用库自己的数量")

    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, ["0", "60", "108"])
    XCTAssertEqual(model.paginator.items.count, 45, "重复的条目只留一个")
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testEmptyFilterOptionsAreReadAgain() async throws {
    stub.handler = { path, _ in
      path == "/browse" ? Self.page(0..<3, hasMore: false) : #"{"success":true,"data":{"genres":[],"years":[]}}"#
    }
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: makeService())
    await model.loadInitialData()
    stub.handler = { path, _ in
      path == "/browse" ? Self.page(0..<3, hasMore: false) : #"{"success":true,"data":{"genres":["动作"],"years":[2024]}}"#
    }
    await model.loadInitialData()
    XCTAssertEqual(model.filters.genres, ["动作"], "后端读不到媒体服务器时也回空表，下次再读")
    await model.loadInitialData()
    XCTAssertEqual(stub.queries("/filters").count, 2)
  }

  func testReturningFromPlaybackUpdatesTheCardInPlace() async throws {
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      return query["start_index"] == "0" ? Self.page(0..<48, hasMore: true, next: 48) : Self.page(48..<60, hasMore: false)
    }
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    model.setPageActive(true)
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }
    await model.paginator.loadMore()
    let identity = model.paginator.listIdentity
    XCTAssertNil(model.paginator.items[50].watchText)

    model.lastFocusedItemID = model.paginator.items[50].id
    stub.handler = { _, _ in Self.page(48..<60, played: [50], hasMore: false) }
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { model.paginator.items[50].watchText == "已看" }
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, ["0", "48", "48"], "只重读那张卡所在的一页")
    XCTAssertEqual(model.paginator.items.count, 60)
    XCTAssertEqual(model.paginator.listIdentity, identity, "列表没有重来，位置不变")
  }

  func testFinishedTitleLeavesUnplayedListWhenPageReturns() async throws {
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      return Self.page(0..<48, hasMore: true, next: 48, total: 60)
    }
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }
    var handovers: [(removed: String, next: String)] = []
    let subscription = model.focusHandovers.sink { handovers.append($0) }
    defer { subscription.cancel() }

    // 详情页盖在上面时看完：服务器的列表里少了第 5 部，后面的都前移一位。
    let finished = model.paginator.items[5].id, next = model.paginator.items[6].id
    model.lastFocusedItemID = finished
    model.setPageActive(false)
    stub.handler = { _, query in
      let list = (0..<60).filter { $0 != 5 }
      let start = Int(query["start_index"] ?? "") ?? 0
      return Self.page(list.dropFirst(start).prefix(48), hasMore: start + 48 < 59, next: start + 48, total: 59)
    }
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { model.countText == "59 部" }
    XCTAssertTrue(model.paginator.items.contains { $0.id == finished }, "还没回到这一页，先留着")

    model.setPageActive(true)
    XCTAssertFalse(model.paginator.items.contains { $0.id == finished })
    XCTAssertEqual(handovers.map(\.removed), [finished])
    XCTAssertEqual(handovers.map(\.next), [next], "焦点交给后面一张")

    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").last?["start_index"], "47")
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<60).filter { $0 != 5 }.map { "片\($0)" }, "下一页一个不漏")
  }

  func testChangingConditionsRestartsFromTopAndRemembersThemPerLibrary() async throws {
    stub.handler = { path, query in
      path == "/browse" ? Self.page(0..<3, hasMore: false, total: query["genre"] == nil ? 100 : 3) : #"{"success":true,"data":{}}"#
    }
    let service = makeService()
    let library = try library()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: library), apiService: service)
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }
    XCTAssertFalse(model.canReset)

    model.select(genre: "动作")
    model.search("  星  ")
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }
    let last = try XCTUnwrap(stub.queries("/browse").last)
    XCTAssertEqual(last["genre"], "动作")
    XCTAssertEqual(last["keyword"], "星")
    XCTAssertEqual(last["start_index"], "0")
    XCTAssertEqual(model.countText, "3 部")
    XCTAssertTrue(model.canReset)

    let reopened = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: library), apiService: service)
    XCTAssertEqual(reopened.options.genre, "动作")
    XCTAssertEqual(reopened.keyword, "", "搜索词不保存")
    let other = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try self.library("8")), apiService: service)
    XCTAssertEqual(other.options, MediaLibraryBrowseOptions())

    reopened.reset()
    XCTAssertFalse(reopened.canReset)
    let afterReset = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: library), apiService: service)
    XCTAssertEqual(afterReset.options, MediaLibraryBrowseOptions())
  }

  func testFilteredCountIsHiddenForPlexAndCollectionsIgnoreFilters() async throws {
    stub.handler = { path, _ in path == "/browse" ? Self.page(0..<3, hasMore: false, total: 3) : #"{"success":true,"data":{}}"# }
    let service = makeService()
    let plex = try library(serverType: "plex")
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: plex), apiService: service)
    await model.loadInitialData()
    model.select(watchState: .unplayed)
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }
    XCTAssertNil(model.countText)

    let boxSet = try decode(MediaServerBrowseItem.self, #"{"item_id":"9","item_type":"BoxSet","title":"系列"}"#)
    let item = try XCTUnwrap(MediaServerPlayItem(boxSet, in: plex.info))
    let collection = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: plex, collection: item), apiService: service)
    XCTAssertFalse(collection.supportsFiltering)
    await collection.loadInitialData()
    try await waitUntil { !collection.paginator.isLoading && !collection.paginator.items.isEmpty }
    let query = try XCTUnwrap(stub.queries("/browse").last)
    XCTAssertEqual(query["parent_id"], "9")
    XCTAssertNil(query["played_filter"])
    XCTAssertNil(query["item_type"])
    XCTAssertEqual(query["sort_by"], "premiere_date")
    XCTAssertEqual(query["sort_order"], "asc")
    XCTAssertEqual(collection.countText, "3 部")
  }

  // MARK: - 首页的行

  func testPrefetchSharesRowReadAndCannotOverwriteANewerGeneration() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let library = try library()
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let prefetch = Task { await model.prefetch(library) }
    try await waitUntil { self.stub.queries("/browse").count == 1 }
    let visible = Task { await model.load(library) }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(stub.queries("/browse").count, 1)
    stub.respond("/browse", Self.page(8..<10, hasMore: false))
    model.setNeedsReload()
    await model.load(library)
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片8", "片9"])
    gate.signal()
    await prefetch.value
    await visible.value
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片8", "片9"])
    await model.load(library)
    XCTAssertEqual(stub.queries("/browse").count, 2)
  }

  func testNewLibraryCountReplacesPendingPrefetchWithinSameGeneration() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let before = try library(count: 3)
    let after = try library(count: 4)
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let prefetch = Task { await model.prefetch(before) }
    try await waitUntil { self.stub.queries("/browse").count == 1 }
    stub.respond("/browse", Self.page(0..<4, hasMore: false))
    await model.load(after)
    gate.signal()
    await prefetch.value
    XCTAssertEqual(model.row(for: after).libraryCount, 4)
    XCTAssertEqual(model.row(for: after).items.map(\.title), ["片0", "片1", "片2", "片3"])
    await model.load(after)
    XCTAssertEqual(stub.queries("/browse").count, 2)
  }

  func testUnknownLibrarySizeOnlyHidesAnEmptyRowForTheCurrentVisit() async throws {
    let rows = MediaLibraryRowsModel(apiService: makeService())
    let unknown = try library(count: nil)
    stub.respond("/browse", Self.page(0..<0, hasMore: false))
    await rows.load(unknown)
    XCTAssertTrue(rows.isHidden(unknown))
    rows.setNeedsReload()
    XCTAssertFalse(rows.isHidden(unknown))
    stub.respond("/browse", Self.page(0..<1, hasMore: false))
    await rows.prefetch(unknown)
    XCTAssertEqual(rows.row(for: unknown).items.map(\.title), ["片0"])
    XCTAssertFalse(rows.isHidden(unknown))
    await rows.load(unknown)
    XCTAssertEqual(stub.queries("/browse").count, 2, "新一轮预取和可见行共用请求")
  }

  func testLibraryListDoesNotReportRetiredServerAsFailure() async throws {
    let api = makeService()
    let list = MediaLibraryListModel(apiService: api)
    let old = server()
    let other = server("异地")
    stub.respond("/library", #"{"success":true,"data":[{"id":"17","name":"电影","type":"电影"}]}"#)
    _ = api.sessionScope.playbackCoordinator.serverPoolForTesting.catalog(
      in: LibraryStub.configurations.filter { $0.name != old.name })
    await list.load([old, other])
    XCTAssertTrue(list.failures.isEmpty)
    XCTAssertEqual(list.libraries.map(\.server), [other])
    XCTAssertFalse(list.hasMultipleServers)
    XCTAssertFalse(list.isLoading)
  }

  func testLastLibraryResponseAfterServerRemovalDropsOldLibrariesAndFailure() async throws {
    let api = makeService()
    let list = MediaLibraryListModel(apiService: api)
    let old = server(), other = server("异地")
    let body = #"{"success":true,"data":[{"id":"17","name":"电影","type":"电影"}]}"#
    stub.respond("/library", body)
    await list.load([old])
    api.sessionScope.mediaServerLibrariesCache.invalidate(old)
    stub.respond("/library", nil)
    await list.load([old])
    XCTAssertEqual(list.libraries.map(\.server), [old], "暂时失败仍保留上次读到的库")
    XCTAssertEqual(list.failures.map(\.server), [old.name])

    stub.respond("/library", body)
    _ = try await api.fetchMediaServerLibraries(server: other)
    let reads = stub.queries("/library").count
    let gate = stub.holdNextLibrary()
    defer { gate.signal() }
    let retry = Task { await list.load([old, other]) }
    try await waitUntil { self.stub.queries("/library").count > reads && list.libraries.map(\.server) == [old, other] }
    XCTAssertTrue(list.hasMultipleServers)
    _ = api.sessionScope.playbackCoordinator.serverPoolForTesting.catalog(
      in: LibraryStub.configurations.filter { $0.name != old.name })
    gate.signal()
    await retry.value

    XCTAssertEqual(list.libraries.map(\.server), [other])
    XCTAssertTrue(list.failures.isEmpty)
    XCTAssertFalse(list.hasMultipleServers)
  }

  func testEarlierLibraryLoadCannotRestoreRemovedServers() async throws {
    let list = MediaLibraryListModel(apiService: makeService())
    let first = server(), second = server("异地")
    stub.respond("/library", #"{"success":true,"data":[{"id":"1","name":"电影","type":"电影"}]}"#)
    let gate = stub.holdNextLibrary()
    defer { gate.signal() }
    let old = Task { await list.load([first]) }
    try await waitUntil { self.stub.queries("/library").count == 1 }
    await list.load([second])
    XCTAssertEqual(list.libraries.map(\.server), [second])
    gate.signal()
    await old.value
    XCTAssertEqual(list.libraries.map(\.server), [second])
  }

  func testSettingsLoadDoesNotPublishAfterSessionInvalidation() async throws {
    let api = makeService()
    let list = MediaLibraryListModel(apiService: api)
    stub.respond("/library", #"{"success":true,"data":[]}"#)
    let gate = stub.holdNextLibrary()
    defer { gate.signal() }
    let load = Task { await list.loadForSettings() }
    try await waitUntil { !self.stub.queries("/library").isEmpty }
    api.invalidate()
    gate.signal()
    await load.value
    XCTAssertTrue(list.isLoading)
    XCTAssertEqual(list.settingsState, .loading, "已失效的页面不再发布读取完成或错误状态")
    XCTAssertTrue(list.failures.isEmpty)
  }

  func testRowsHideEmptyLibrariesAndKeepItemsWhenReloadFails() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let library = try library()
    XCTAssertTrue(model.isHidden(try self.library(count: 0)), "空库不占一行")
    XCTAssertFalse(model.isHidden(library), "还没读过，先占位")

    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    await model.load(library)
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片0", "片1", "片2"])
    await model.load(library)
    XCTAssertEqual(stub.queries("/browse").count, 1, "同一轮不重复读")

    stub.respond("/browse", nil)
    model.setNeedsReload()
    await model.load(library)
    XCTAssertEqual(model.row(for: library).items.count, 3)
    XCTAssertNotNil(model.row(for: library).failure)

    stub.respond("/browse", Self.page(0..<0, hasMore: false))
    model.retry(library)
    try await waitUntil { model.isHidden(library) }
    XCTAssertFalse(model.isHidden(try self.library(count: 101, on: library.server)), "数量变了再试一次")
  }

  func testRowEndsWithMoreOnlyWhenSomethingIsLeftOut() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let library = try library()

    stub.respond("/browse", Self.page(0..<6, hasMore: false))
    await model.load(library)
    XCTAssertFalse(model.row(for: library).showsMore)
    XCTAssertEqual(model.row(for: library).shownItems.count, 6, "放得下就全部列出")

    stub.respond("/browse", Self.page(0..<7, hasMore: false))
    model.setNeedsReload()
    await model.load(library)
    XCTAssertTrue(model.row(for: library).showsMore)
    XCTAssertEqual(model.row(for: library).shownItems.map(\.title), (0..<5).map { "片\($0)" })
    XCTAssertEqual(model.row(for: library).nextItem?.title, "片5")

    // 取回来的大多是文件夹，去掉后不满一行，但库里还有别的。
    stub.respond("/browse", Self.page(0..<3, hasMore: true))
    model.setNeedsReload()
    await model.load(library)
    XCTAssertTrue(model.row(for: library).showsMore)
    XCTAssertEqual(model.row(for: library).shownItems.count, 3)
    XCTAssertNil(model.row(for: library).nextItem)
  }

  // MARK: - 开关、顺序和多台服务器

  func testListKeepsOtherServersWhenOneFailsAndAppliesSavedOrder() async throws {
    let home = server("家里"), remote = server("异地")
    stub.handler = { path, query in
      guard path == "/library", query["server"] == "家里" else { return nil }
      return #"{"success":true,"data":[{"id":"1","name":"电影","type":"电影"},{"id":"2","name":"剧","type":"电视剧"}]}"#
    }
    let service = makeService()
    let model = MediaLibraryListModel(apiService: service)
    XCTAssertTrue(model.isLoading)
    await model.load([home, remote])
    XCTAssertFalse(model.isLoading)
    XCTAssertTrue(model.hasMultipleServers)
    XCTAssertEqual(model.libraries.map(\.id), ["家里|1", "家里|2"])
    XCTAssertEqual(model.failures.map(\.server), ["异地"])
    XCTAssertTrue(model.isDefaultOrder)

    let settings = MediaLibraryListModel(apiService: service)
    await settings.load([home, remote])
    settings.saveOrder(["家里|2", "家里|1"])
    settings.setEnabled(false, for: "家里|1")
    XCTAssertEqual(settings.orderedLibraries.map(\.id), ["家里|2", "家里|1"])
    XCTAssertEqual(model.visibleLibraries.map(\.id), ["家里|2"], "设置里改完，首页立即跟着变")

    // 异地恢复后，它的库排在最后；家里的顺序不变。
    stub.handler = { path, query in
      guard path == "/library" else { return nil }
      let id = query["server"] == "家里" ? "1" : "9"
      return #"{"success":true,"data":[{"id":"\#(id)","name":"库","type":"电影"}]}"#
    }
    await settings.load([home, remote])
    XCTAssertEqual(settings.failures, [])
    XCTAssertEqual(settings.orderedLibraries.map(\.id), ["家里|2", "家里|1", "异地|9"], "已读过的库在缓存期内不重读")

    settings.resetOrder()
    XCTAssertTrue(settings.isDefaultOrder)
    XCTAssertFalse(settings.isEnabled("家里|1"), "恢复顺序不改开关")
  }
}

private final class LibraryStub: @unchecked Sendable {
  static let configurations = ["家里", "异地", "内部", "媒体库服务"].map {
    MediaServerConf(name: $0, type: "emby", enabled: FlexibleBool(true))
  }
  typealias Handler = @Sendable (String, [String: String]) -> String?

  private let lock = NSLock()
  private var recorded: [(path: String, query: [String: String])] = []
  private var fixed: [String: String?] = [:]
  private var custom: Handler?
  private var nextGate: DispatchSemaphore?
  private var libraryGate: DispatchSemaphore?

  func holdNextLibrary() -> DispatchSemaphore {
    let gate = DispatchSemaphore(value: 0)
    lock.withLock { libraryGate = gate }
    return gate
  }

  func takeLibraryGate() -> DispatchSemaphore? {
    lock.withLock {
      defer { libraryGate = nil }
      return libraryGate
    }
  }

  func holdNextBrowse() -> DispatchSemaphore {
    let gate = DispatchSemaphore(value: 0)
    lock.withLock { nextGate = gate }
    return gate
  }

  func takeGate() -> DispatchSemaphore? {
    lock.withLock {
      defer { nextGate = nil }
      return nextGate
    }
  }

  /// 按路径（`/mediaserver` 之后的部分）和参数给回包；nil 表示 502。
  var handler: Handler? {
    get { lock.withLock { custom } }
    set { lock.withLock { custom = newValue } }
  }

  func respond(_ path: String, _ body: String?) { lock.withLock { fixed[path] = .some(body) } }

  func reset() {
    lock.withLock {
      recorded = []
      fixed = [:]
      custom = nil
      nextGate = nil
      libraryGate = nil
    }
  }

  func queries(_ path: String) -> [[String: String]] {
    lock.withLock { recorded.filter { $0.path == path }.map(\.query) }
  }

  func body(_ path: String, _ query: [String: String]) -> String? {
    let (handler, body) = lock.withLock { () -> (Handler?, String?) in
      recorded.append((path, query))
      if path == "/api/v1/system/setting/MediaServers" {
        let servers = Self.configurations.map { #"{"name":"\#($0.name)","type":"emby","enabled":true}"# }
        return (nil, fixed[path] ?? #"{"value":[\#(servers.joined(separator: ","))]}"#)
      }
      return (custom, fixed[path] ?? nil)
    }
    return handler.map { $0(path, query) } ?? body
  }
}

private final class LibraryURLProtocol: URLProtocol {
  static let stub = LibraryStub()
  private var delayedResponse: DispatchWorkItem?

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "library-tests.local" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let path = url.path.replacingOccurrences(of: "/api/v1/mediaserver", with: "")
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    let gate: DispatchSemaphore? = switch path {
    case "/browse": Self.stub.takeGate()
    case "/library": Self.stub.takeLibraryGate()
    default: nil
    }
    let body = Self.stub.body(path, query)
    if let gate {
      let reply = DispatchWorkItem { [weak self] in self?.respond(url, body: body) }
      delayedResponse = reply
      DispatchQueue.global().async(execute: DispatchWorkItem {
        _ = gate.wait(timeout: .now() + 8)
        reply.perform()
      })
    } else {
      respond(url, body: body)
    }
  }

  private func respond(_ url: URL, body: String?) {
    let response = HTTPURLResponse(
      url: url, statusCode: body == nil ? 502 : 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data((body ?? #"{"message":"媒体服务器连接失败"}"#).utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() { delayedResponse?.cancel() }
}
