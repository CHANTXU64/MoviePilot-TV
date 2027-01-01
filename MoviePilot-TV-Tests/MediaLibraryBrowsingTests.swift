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
    let plexShow = try XCTUnwrap(item(#"{"item_id":"10","item_type":"Show","title":"旧剧"}"#))
    XCTAssertEqual(plexShow.type, "电视剧")
    XCTAssertEqual(plexShow.playbackKind, .series)
    XCTAssertNil(try item(#"{"item_id":"6","item_type":"Video","title":"分段","media_type":"电影"}"#), "非飞牛的 Video 不能当成独立正片")

    let fn = try self.library(serverType: "trimemedia")
    let fnVideo = try XCTUnwrap(MediaServerPlayItem(
      try decode(MediaServerBrowseItem.self, #"{"item_id":"6","item_type":"Video","title":"家庭录像","media_type":"未知"}"#),
      in: fn.info))
    XCTAssertEqual(fnVideo.type, "电影")
    XCTAssertEqual(fnVideo.playbackKind, .movie, "飞牛没归类的视频按影片处理，缺或未知媒体类型时兜底电影")
  }

  func testIndependentVideosOptIntoMixedLibrariesOnly() throws {
    let item = try decode(MediaServerBrowseItem.self,
      #"{"item_id":"v","item_type":"Video","media_type":"电影","title":"片段","thumb":"/thumb"}"#)
    let extra = try decode(MediaServerBrowseItem.self,
      #"{"item_id":"t","item_type":"Video","extra_type":"Trailer","title":"预告片"}"#)
    for server in ["emby", "jellyfin"] {
      let mixed = try library(type: "未知", serverType: server, count: 0)
      XCTAssertNil(MediaServerPlayItem(item, in: mixed.info))
      let enabled = mixed.includingIndependentVideos(true)
      XCTAssertEqual(enabled.itemTypes, "Movie,Series,Video")
      XCTAssertNil(enabled.info.itemCount)
      let video = try XCTUnwrap(MediaServerPlayItem(item, in: enabled.info))
      XCTAssertEqual(video.playbackKind, .video)
      XCTAssertEqual(video.image, "/thumb")
      XCTAssertEqual(video.playbackItemID, "v")
      XCTAssertNil(MediaServerPlayItem(extra, in: enabled.info))
      XCTAssertEqual(enabled.includingIndependentVideos(false), mixed)
    }
    for library in try [library(), library(type: "电视剧"), library(type: "合集"), library(type: "未知", serverType: "plex")] {
      XCTAssertEqual(library.includingIndependentVideos(true), library)
      XCTAssertNil(MediaServerPlayItem(item, in: library.info))
    }
  }

  func testVideoPreferenceUpdatesLoadedLibraryAndBrowseRequest() async throws {
    let preferences = LibraryMoviePreferences.shared
    let previous = preferences.showsIndependentVideos
    defer { preferences.showsIndependentVideos = previous }
    preferences.showsIndependentVideos = false
    let api = makeService()
    let list = MediaLibraryListModel(apiService: api)
    stub.respond("/library", #"[{"id":"clips","name":"短片","type":"未知","server_type":"emby","item_count":0}]"#)
    await list.load([server()])
    let original = try XCTUnwrap(list.visibleLibraries.first)
    XCTAssertEqual(original.itemTypes, "Movie,Series")
    preferences.showsIndependentVideos = true
    let current = try XCTUnwrap(list.visibleLibraries.first)
    XCTAssertEqual(current.id, original.id)
    stub.respond("/browse", Self.page(1..<3, type: "Video", hasMore: false))
    let browse = MediaLibraryBrowseViewModel(request: .init(library: current), apiService: api)
    await browse.paginator.refresh()
    XCTAssertEqual(stub.queries("/browse").last?["item_type"], "Movie,Series,Video")
    XCTAssertEqual(browse.paginator.items.map(\.playbackKind), [.video, .video])
    preferences.showsIndependentVideos = false
    XCTAssertEqual(list.visibleLibraries.first, original)
    XCTAssertEqual(stub.queries("/library").count, 1)
  }

  func testIndependentVideoShelfIgnoresMovieCountAndSeparatesCachedRows() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let mixed = try library(type: "未知", count: 0)
    let enabled = mixed.includingIndependentVideos(true)
    XCTAssertTrue(model.isHidden(mixed))
    XCTAssertFalse(model.isHidden(enabled))
    stub.respond("/browse", Self.page(0..<1, type: "Video", hasMore: false))
    await model.load(enabled)
    XCTAssertEqual(stub.queries("/browse").last?["item_type"], "Movie,Series,Video")
    XCTAssertEqual(model.row(for: enabled).items.first?.playbackKind, .video)
    XCTAssertTrue(model.row(for: mixed).items.isEmpty)
    XCTAssertTrue(model.isHidden(mixed))
    stub.respond("/browse", Self.page(0..<0, hasMore: false))
    model.setNeedsReload()
    await model.load(enabled)
    XCTAssertTrue(model.isHidden(enabled))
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

  func testPositiveRecognitionRechecksAfterWeekAndExpiresAfterThirtyDays() {
    let api = makeService()
    let account = api.accountData
    let history = api.sessionScope.libraryRecognition
    let key = UUID().uuidString
    defer { history.forgetMatch(key, account: account) }
    let start = Date()
    history.now = { start }
    history.record(123, key: key, account: account)
    history.now = { start.addingTimeInterval(7 * 86400 - 1) }
    XCTAssertFalse(history.shouldCheck(key))
    XCTAssertEqual(history.match(key, account: account), 123)
    history.now = { start.addingTimeInterval(7 * 86400) }
    XCTAssertTrue(history.shouldCheck(key))
    history.now = { start.addingTimeInterval(30 * 86400) }
    XCTAssertNil(history.match(key, account: account))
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

  func testNameIndexGatesAndMatchesTheFilteredLibraryOnlyOnDemand() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    stub.respond("/browse", Self.page(0..<2, hasMore: false))
    stub.respond("/browse/index", #"""
      {"success":true,"data":{"entries":[{"letter":"A","offset":12,"item_id":"012"},
        {"letter":"A","offset":15,"item_id":"015"},{"letter":"#","offset":-1,"item_id":"x"},null]}}
      """#)
    XCTAssertNil(model.indexQuery)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    model.select(sort: .name)
    XCTAssertNil(model.indexQuery)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.6")
    model.toggleDirection()
    model.select(genre: "动作+喜剧")
    model.select(year: 2024)
    model.select(watchState: .unplayed)
    model.search("  A+B & C  ")
    try await waitUntil { model.paginator.items.count == 2 }
    XCTAssertTrue(stub.queries("/browse/index").isEmpty)
    let query = try XCTUnwrap(model.indexQuery)
    let index = try await model.loadIndex(for: query)
    XCTAssertEqual(index.entries.map(\.itemID), ["012"])
    let sent = try XCTUnwrap(stub.queries("/browse/index").first)
    XCTAssertEqual(sent, [
      "server": "家里", "library_id": "7", "item_type": "Movie", "sort_order": "desc",
      "genre": "动作+喜剧", "year": "2024", "played_filter": "unplayed", "keyword": "A+B & C",
    ])
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    do {
      _ = try await service.fetchLibraryIndex(query)
      XCTFail("版本回退后不应读取索引")
    } catch is CancellationError {}
    XCTAssertEqual(stub.queries("/browse/index").count, 1)
  }

  func testNameIndexRejectsMissingOrOldVersionsAndUnsupportedLibraries() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    stub.respond("/browse", Self.page(0..<2, hasMore: false))
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 2 }
    var query = try XCTUnwrap(model.indexQuery)
    query.parentID = "box"
    XCTAssertFalse(service.canReadLibraryIndex(query))
    query.parentID = nil
    let trimemedia = MediaLibraryBrowseViewModel(
      request: .init(library: try library(serverType: "trimemedia")), apiService: service)
    trimemedia.select(sort: .name)
    XCTAssertNil(trimemedia.indexQuery)
    let versions: [(String?, Bool)] = [
      ("v3.3.5", false), ("v3.3.6", true), ("v3.3.6-1", true), ("v3.3.7", true), (nil, false), ("dev", false),
    ]
    for (version, supported) in versions {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      XCTAssertEqual(service.canReadLibraryIndex(query), supported, version ?? "nil")
      XCTAssertEqual(model.indexQuery != nil, supported, version ?? "nil")
      if !supported {
        do {
          _ = try await service.fetchLibraryIndex(query)
          XCTFail("不支持索引时不应发出请求")
        } catch is CancellationError {}
      }
    }
    XCTAssertTrue(stub.queries("/browse/index").isEmpty)
  }

  func testNameIndexReuseIsLimitedToCurrentFiltersAndVersion() async throws {
    let service = makeService()
    stub.respond("/browse", Self.page(0..<2, hasMore: false))
    stub.respond("/browse/index", #"{"entries":[{"letter":"M","offset":0,"item_id":"0"}]}"#)
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 2 }
    let query = try XCTUnwrap(model.indexQuery)
    let index = try await model.loadIndex(for: query)
    _ = try await model.jump(to: XCTUnwrap(index.entries.first), in: query)
    _ = try await model.loadIndex(for: query)
    XCTAssertEqual(stub.queries("/browse/index").count, 1)
    model.select(year: 2024)
    XCTAssertNil(model.nameIndex)
    _ = try await model.loadIndex(for: XCTUnwrap(model.indexQuery))
    XCTAssertEqual(stub.queries("/browse/index").last?["year"], "2024")
    XCTAssertNotNil(model.nameIndex)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    XCTAssertNil(model.nameIndex)
  }

  func testStartingLetterIncludesLaterLettersAndKeepsFiltersWhenStartingOver() async throws {
    stub.handler = { path, query in
      if path == "/browse/index" {
        return #"{"entries":[{"letter":"M","offset":2,"item_id":"2"},{"letter":"N","offset":3,"item_id":"3"}]}"#
      }
      let descending = query["sort_order"] == "desc"
      let titles = descending ? ["Zoo", "Noon", "Moon", "Life", "Air"] : ["Air", "Life", "Moon", "Noon", "Zoo"]
      let start = Int(query["start_index"] ?? "") ?? 0
      let end = min(start + 2, titles.count)
      let items = (start..<end).map { id in
        #"{"item_id":"\#(id)","item_type":"Movie","title":"\#(titles[id])"}"#
      }
      return #"{"items":[\#(items.joined(separator: ","))],"has_more":\#(end < titles.count),"next_start_index":\#(end)}"#
    }
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: makeService())
    model.select(sort: .name)
    model.select(genre: "科幻")
    model.select(watchState: .unplayed)
    try await waitUntil { model.paginator.items.first?.title == "Air" }
    let query = try XCTUnwrap(model.indexQuery)
    let index = try await model.loadIndex(for: query)
    let first = try XCTUnwrap(index.entries.first)
    _ = try await model.jump(to: first, in: query)
    await model.paginator.loadMore()
    XCTAssertEqual(model.startingLetter, "M")
    XCTAssertEqual(model.paginator.items.map(\.title), ["Moon", "Noon", "Zoo"])
    _ = try await model.jump(to: XCTUnwrap(index.entries.last), in: query)
    XCTAssertEqual(model.startingLetter, "N")
    XCTAssertEqual(model.paginator.items.map(\.title), ["Noon", "Zoo"])
    model.browseFromBeginning()
    try await waitUntil { model.paginator.items.first?.title == "Air" }
    XCTAssertNil(model.startingLetter)
    XCTAssertEqual(model.indexQuery, query)
    let restarted = try XCTUnwrap(stub.queries("/browse").last)
    XCTAssertEqual(restarted["start_index"], "0")
    XCTAssertEqual(restarted["genre"], "科幻")
    XCTAssertEqual(restarted["played_filter"], "unplayed")
    XCTAssertEqual(stub.queries("/browse/index").count, 1)

    _ = try await model.jump(to: first, in: query)
    model.toggleDirection()
    try await waitUntil { model.paginator.items.first?.title == "Zoo" }
    XCTAssertNil(model.startingLetter)
    _ = try await model.jump(to: first, in: XCTUnwrap(model.indexQuery))
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), ["Moon", "Life", "Air"])
    XCTAssertEqual(stub.queries("/browse").last?["sort_order"], "desc")
  }

  func testLosingOnlyLetterSupportRestoresLibraryFromBeginning() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      return Self.page(start..<(start + 3), hasMore: false)
    }
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let query = try XCTUnwrap(model.indexQuery)
    _ = try await model.jump(to: .init(letter: "M", offset: 103, itemID: "103"), in: query)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    try await waitUntil { model.paginator.items.first?.title == "片0" }
    XCTAssertNil(model.indexQuery)
    XCTAssertNil(model.startingLetter)
    XCTAssertFalse(model.paginator.isRetired)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.6-1")
    XCTAssertEqual(model.indexQuery, query)
    XCTAssertEqual(stub.queries("/browse").compactMap { $0["start_index"] }, ["0", "103", "0"])
  }

  func testStaleLetterJumpRefreshesPositionThenContinuesForward() async throws {
    stub.handler = { path, query in
      if path == "/browse/index" {
        let offset = query["refresh"] == "true" ? 103 : 101
        return #"{"data":{"entries":[{"letter":"M","offset":\#(offset),"item_id":"103"}]},"success":true}"#
      }
      let start = Int(query["start_index"] ?? "") ?? 0
      if start == 103 { return Self.page(103..<107, hasMore: true, next: 115) }
      return Self.page(start..<(start + 3), hasMore: start != 115)
    }
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let query = try XCTUnwrap(model.indexQuery)
    let index = try await model.loadIndex(for: query)
    let focus = try await model.jump(to: XCTUnwrap(index.entries.first), in: query)
    XCTAssertEqual(model.paginator.items.first?.id, focus)
    XCTAssertEqual(model.paginator.items.first?.title, "片103")
    XCTAssertEqual(stub.queries("/browse/index").map { $0["refresh"] }, [nil, "true"])
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), ["片103", "片104", "片105", "片106", "片115", "片116", "片117"])
    XCTAssertFalse(model.paginator.hasMore)
    XCTAssertEqual(model.startingLetter, "M")
    model.browseFromBeginning()
    try await waitUntil { model.paginator.items.first?.title == "片0" }
    XCTAssertNil(model.startingLetter)
  }

  func testWholePageLetterJumpTrimsLeadingItemsAndUsesNextFullPage() async throws {
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      return Self.page(start..<(start + 48), hasMore: start < 144)
    }
    let model = MediaLibraryBrowseViewModel(
      request: .init(library: try library(serverType: "mediavault")), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 48 }
    let query = try XCTUnwrap(model.indexQuery)
    _ = try await model.jump(to: .init(letter: "M", offset: 103, itemID: "103"), in: query)
    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").compactMap { $0["start_index"] }, ["0", "96", "144"])
    XCTAssertEqual(model.paginator.items.map(\.title), (103..<192).map { "片\($0)" })
  }

  func testWholePageJumpUsesActualPositionWhenTargetMovesWithinFirstPage() async throws {
    stub.respond("/browse", Self.page(0..<48, hasMore: true))
    let model = MediaLibraryBrowseViewModel(
      request: .init(library: try library(serverType: "mediavault")), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 48 }
    let query = try XCTUnwrap(model.indexQuery)
    stub.respond("/browse", Self.page([99] + Array(0..<47), hasMore: true))
    _ = try await model.jump(to: .init(letter: "A", offset: 0, itemID: "0"), in: query)
    XCTAssertEqual(model.paginator.items.first?.title, "片0")
    XCTAssertEqual(model.startingLetter, "A")
    model.browseFromBeginning()
    try await waitUntil { model.paginator.items.first?.title == "片99" }
    XCTAssertNil(model.startingLetter)

    stub.respond("/browse", Self.page(0..<48, hasMore: true))
    _ = try await model.jump(to: .init(letter: "A", offset: 1, itemID: "0"), in: query)
    XCTAssertEqual(model.paginator.items.first?.title, "片0")
    XCTAssertEqual(model.startingLetter, "A")
  }

  func testWholePageJumpKeepsSkippedPrefixOutAfterWatchingUntilStartingOver() async throws {
    let service = makeService()
    let finished = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<192).filter { !finished.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0
      let limit = Int(query["limit"] ?? "") ?? 48
      let offset = start / limit * limit
      let page = remaining.dropFirst(offset).prefix(limit)
      return Self.page(page, hasMore: offset + page.count < remaining.count)
    }
    let model = MediaLibraryBrowseViewModel(
      request: .init(library: try library(serverType: "mediavault")), apiService: service)
    model.select(sort: .name)
    model.select(watchState: .unplayed)
    try await waitUntil { model.paginator.items.count == 48 }
    let query = try XCTUnwrap(model.indexQuery)
    model.lastFocusedItemID = try await model.jump(to: .init(letter: "M", offset: 103, itemID: "103"), in: query)
    finished.insert(103)
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { model.paginator.items.first?.watchText == "已看" }
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (103...144).map { "片\($0)" })
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (103..<192).map { "片\($0)" })
    model.browseFromBeginning()
    try await waitUntil { model.paginator.items.first?.title == "片0" }
    await model.paginator.loadMore()
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0...144).filter { $0 != 103 }.map { "片\($0)" })
  }

  func testUnresolvedIndexLeavesCurrentGridAndCursorIntact() async throws {
    stub.respond("/browse", Self.page(0..<3, hasMore: true, next: 10))
    stub.respond("/browse/index", #"{"entries":[{"letter":"M","offset":100,"item_id":"100"}]}"#)
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let query = try XCTUnwrap(model.indexQuery)
    let original = model.paginator.listIdentity
    do {
      _ = try await model.jump(to: .init(letter: "M", offset: 100, itemID: "100"), in: query)
      XCTFail("不应接受条目与索引不符的页")
    } catch is MediaLibraryBrowseViewModel.IndexChanged {}
    XCTAssertEqual(stub.queries("/browse/index").count, 1)
    XCTAssertEqual(original, model.paginator.listIdentity)
    XCTAssertNil(model.startingLetter)
    stub.respond("/browse", Self.page(10..<12, hasMore: false))
    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").last?["start_index"], "10")
    XCTAssertEqual(model.paginator.items.map(\.title), ["片0", "片1", "片2", "片10", "片11"])
  }

  func testMissingLetterAfterReindexKeepsPostersAndPublishesUpdatedLetters() async throws {
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    stub.respond("/browse/index", #"{"entries":[{"letter":"N","offset":0,"item_id":"0"}]}"#)
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let original = model.paginator.listIdentity
    do {
      _ = try await model.jump(to: .init(letter: "M", offset: 48, itemID: "48"), in: XCTUnwrap(model.indexQuery))
      XCTFail("重算后 M 已消失，不能跳到别的字母")
    } catch is MediaLibraryBrowseViewModel.IndexChanged {}
    XCTAssertEqual(model.nameIndex?.entries.map(\.letter), ["N"])
    XCTAssertEqual(model.paginator.listIdentity, original)
    XCTAssertEqual(stub.queries("/browse/index").map { $0["refresh"] }, ["true"])
  }

  func testIndexRetryKeepsTheSameFocusedButtonThroughSecondFailure() async throws {
    stub.respond("/browse/index", nil)
    try await withIndexBar { model, window, probe in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      try await self.waitUntil { window.targets.count == 2 && probe.renderedAction == .idle }
      let retry = try XCTUnwrap(window.targets.max { $0.frame.midY < $1.frame.midY })
      let beginning = try XCTUnwrap(window.targets.first { $0 !== retry })
      probe.press = nil
      window.focus(retry)
      try await self.waitUntil { system.focusedItem === retry && probe.press != nil }
      let gate = self.stub.holdNextBrowse()
      defer { gate.signal() }
      try XCTUnwrap(probe.press)()
      try await self.waitUntil { self.stub.queries("/browse/index").count == 2 && probe.renderedAction == .refresh }
      XCTAssertEqual(probe.loading, "正在重新读取首字母索引")
      XCTAssertTrue(system.focusedItem === retry)
      gate.signal()
      // 等索引栏渲染完这次失败，确保下一次重试会触发新的 .task(id:)。
      try await self.waitUntil { probe.renderedAction == .idle }
      XCTAssertTrue(system.focusedItem === retry)
      XCTAssertNil(model.nameIndex)
      self.stub.respond("/browse/index", #"{"entries":[{"letter":"Z","offset":48,"item_id":"48"}]}"#)
      try XCTUnwrap(probe.press)()
      try await self.waitUntil { model.nameIndex != nil && probe.loading == nil && system.focusedItem === beginning }
      XCTAssertEqual(self.stub.queries("/browse/index").map { $0["refresh"] }, [nil, "true", "true"])
    }
  }

  func testDownWhileJumpingEntersOnlyTheNewFirstPoster() async throws {
    stub.respond("/browse/index", #"{"entries":[{"letter":"Z","offset":48,"item_id":"48"}]}"#)
    try await withIndexBar(showPosters: true) { model, window, probe in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      try await self.waitUntil { model.nameIndex != nil && window.targets.filter { $0.frame.height > 10 }.count >= 5 }
      let z = try XCTUnwrap(window.targets.filter { $0.frame.height > 10 }.max { $0.frame.midX < $1.frame.midX })
      window.focus(z)
      try await self.waitUntil { system.focusedItem === z }
      let gate = self.stub.holdNextBrowse()
      defer { gate.signal() }
      self.stub.respond("/browse", Self.page(48..<51, hasMore: false))
      probe.indexRequest = .init(
        query: try XCTUnwrap(model.indexQuery), action: .jump(try XCTUnwrap(model.nameIndex?.entries.first)))
      try await self.waitUntil {
        self.stub.queries("/browse").last?["start_index"] == "48" && window.targets.contains { $0.frame.height == 1 }
      }
      XCTAssertEqual(probe.loading, "正在定位到 Z")
      window.focus(try XCTUnwrap(window.targets.first { $0.frame.height == 1 }))
      try await self.waitUntil { system.focusedItem === z }
      XCTAssertTrue(probe.entered.isEmpty)
      gate.signal()
      try await self.waitUntil {
        model.startingLetter == "Z" && probe.focusedPoster == model.paginator.items.first?.id
          && system.focusedItem != nil && system.focusedItem !== z
      }
      XCTAssertEqual(model.paginator.items.first?.title, "片48")
      let id = try XCTUnwrap(model.paginator.items.first?.id)
      XCTAssertEqual(probe.entered, [id])
      let firstPoster = try XCTUnwrap(system.focusedItem)
      XCTAssertEqual(firstPoster.frame.width, MediaCard.defaultPosterSize.width, accuracy: 1)
      window.focus(z)
      try await self.waitUntil { system.focusedItem === z && window.targets.contains { $0.frame.height == 1 } }
      window.focus(try XCTUnwrap(window.targets.first { $0.frame.height == 1 }))
      try await self.waitUntil { system.focusedItem === firstPoster && probe.entered == [id, id] }
    }
  }

  func testChangingYearDuringLetterJumpNeverUsesThePreviousOffset() async throws {
    stub.respond("/browse/index", #"{"entries":[{"letter":"M","offset":48,"item_id":"48"}]}"#)
    try await withIndexBar { model, _, probe in
      try await self.waitUntil { model.nameIndex != nil && probe.loading == nil }
      let oldQuery = try XCTUnwrap(model.indexQuery)
      let entry = try XCTUnwrap(model.nameIndex?.entries.first)
      let jump = MediaLibraryIndexBar.Request(query: oldQuery, action: .jump(entry))
      let gate = self.stub.holdNextBrowse()
      defer { gate.signal() }
      self.stub.respond("/browse", Self.page(48..<51, hasMore: false))
      probe.indexRequest = jump
      try await self.waitUntil { self.stub.queries("/browse").last?["start_index"] == "48" }

      self.stub.respond("/browse", Self.page(80..<83, hasMore: false))
      self.stub.respond("/browse/index", #"{"entries":[{"letter":"M","offset":96,"item_id":"96"}]}"#)
      model.select(year: 2024)
      let newQuery = try XCTUnwrap(model.indexQuery)
      // 新视图可以先于旧视图的退出回调读到父级状态。
      XCTAssertEqual(MediaLibraryIndexBar.action(for: newQuery, request: jump), .load)
      try await self.waitUntil {
        model.paginator.items.first?.title == "片80" && model.nameIndex?.entries.first?.offset == 96
          && probe.indexRequest?.query == newQuery && probe.loading == nil
      }
      gate.signal()
      XCTAssertNil(model.startingLetter)
      XCTAssertEqual(self.stub.queries("/browse/index").map { $0["year"] }, [nil, "2024"])
      XCTAssertEqual(self.stub.queries("/browse").filter { $0["year"] == "2024" }.map { $0["start_index"] }, ["0"])

      self.stub.respond("/browse", Self.page(96..<99, hasMore: false))
      probe.indexRequest = .init(query: newQuery, action: .jump(try XCTUnwrap(model.nameIndex?.entries.first)))
      try await self.waitUntil { model.startingLetter == "M" && probe.loading == nil }
      XCTAssertEqual(model.paginator.items.first?.title, "片96")
      XCTAssertEqual(self.stub.queries("/browse").map { $0["start_index"] }, ["0", "48", "0", "96"])
      XCTAssertTrue(probe.entered.isEmpty)
    }
  }

  private func withIndexBar(
    showPosters: Bool = false,
    _ check: (MediaLibraryBrowseViewModel, IndexFocusWindow, IndexProbe) async throws -> Void
  ) async throws {
    let service = makeService()
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let probe = IndexProbe()
    let bar = IndexBarHost(service: service, model: model, probe: probe, showPosters: showPosters)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = IndexFocusWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: bar)
    window.makeKeyAndVisible()
    defer {
      probe.press = nil
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await check(model, window, probe)
  }

  func testSavedNameSortKeepsHeaderHeightAndFocusWhileFirstPageAndIndexLoad() async throws {
    let service = makeService()
    let request = MediaLibraryBrowseRequest(library: try library())
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    stub.respond("/filters", #"{"genres":[],"years":[]}"#)
    stub.respond("/browse/index", #"{"entries":[{"letter":"M","offset":1,"item_id":"1"}]}"#)
    let original = MediaLibraryBrowseViewModel(request: request, apiService: service)
    original.select(sort: .name)
    try await waitUntil { original.paginator.items.count == 3 }
    let model = MediaLibraryBrowseViewModel(request: request, apiService: service)
    XCTAssertEqual(model.options.sort, .name)
    let gate = stub.holdNextBrowse()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: LibraryControlsHost(service: service, model: model))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      gate.signal()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitUntil { self.stub.queries("/browse/index").count == 1 && system.focusedItem != nil }
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 3 }
    XCTAssertNil(model.nameIndex)
    let focused = try XCTUnwrap(system.focusedItem)
    let loadingHeight = host.sizeThatFits(in: window.bounds.size).height
    XCTAssertGreaterThan(loadingHeight, 0)
    XCTAssertLessThan(loadingHeight, window.bounds.height / 2)
    gate.signal()
    try await waitUntil { model.nameIndex?.entries.first?.letter == "M" }
    window.layoutIfNeeded()
    XCTAssertEqual(host.sizeThatFits(in: window.bounds.size).height, loadingHeight, accuracy: 0.5)
    XCTAssertTrue(system.focusedItem === focused)
    XCTAssertEqual(stub.queries("/browse/index").count, 1)
    model.select(year: 2024)
    try await waitUntil { model.nameIndex != nil && self.stub.queries("/browse/index").last?["year"] == "2024" }
    XCTAssertEqual(stub.queries("/browse/index").count, 2)
  }

  func testTopShelfOpensWithLoadedInlineIndex() async throws {
    try await checkTopShelfWithInlineIndex(holdResponse: false)
  }

  func testTopShelfDoesNotWaitForInlineIndex() async throws {
    try await checkTopShelfWithInlineIndex(holdResponse: true)
  }

  private func checkTopShelfWithInlineIndex(holdResponse: Bool) async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    let app = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    stub.respond("/browse/index", #"{"entries":[{"letter":"S","offset":1,"item_id":"1"}]}"#)
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let gate = holdResponse ? stub.holdNextBrowse() : nil
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: LibraryControlsHost(service: service, model: model))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      gate?.signal()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitUntil {
      self.stub.queries("/browse/index").count == 1 && (holdResponse || model.nameIndex != nil)
    }
    XCTAssertNil(host.presentedViewController)
    XCTAssertEqual(self.stub.queries("/browse").count, 1)
    let payload = TopShelfRoutePayload(
      entryOrigin: .recommend, source: "themoviedb", mediaID: nil, mediaIDPrefix: nil, tmdbID: 42,
      doubanID: nil, bangumiID: nil, anilistID: nil, imdbID: nil, tvdbID: nil, title: "推荐",
      type: "电影", year: "2026", season: nil, posterPath: nil, collectionID: nil, overview: nil, voteAverage: nil)
    app.handleTopShelfURL(try TopShelfDeepLink.url(for: payload), router: TopShelfNavigationRouter(store: nil))
    try await waitUntil { host.presentedViewController == nil }
    app.advanceTopShelfHandoff()
    XCTAssertEqual(app.recommendNavigation.path.count, 1)
    XCTAssertEqual(model.paginator.items.map(\.title), ["片0", "片1", "片2"])
  }

  func testSupersededLetterCannotReplaceGridBeforeTaskCancellation() async throws {
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 3 }
    let query = try XCTUnwrap(model.indexQuery)
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    stub.respond("/browse", Self.page(48..<50, hasMore: false))
    var isCurrent = true
    let jump = Task {
      try await model.jump(to: .init(letter: "S", offset: 48, itemID: "48"), in: query, isCurrent: { isCurrent })
    }
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    isCurrent = false
    gate.signal()
    do {
      _ = try await jump.value
      XCTFail("外部导航已接管，不应再替换媒体库列表")
    } catch is CancellationError {}
    XCTAssertEqual(model.paginator.items.map(\.title), ["片0", "片1", "片2"])
    XCTAssertNil(model.startingLetter)
  }

  func testChangingSearchInvalidatesPendingIndexJump() async throws {
    stub.respond("/browse", Self.page(0..<2, hasMore: false))
    stub.respond("/browse/index", #"{"entries":[{"letter":"S","offset":48,"item_id":"48"}]}"#)
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: makeService())
    model.select(sort: .name)
    try await waitUntil { model.paginator.items.count == 2 }
    let query = try XCTUnwrap(model.indexQuery)
    let index = try await model.loadIndex(for: query)
    let entry = try XCTUnwrap(index.entries.first)
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    stub.respond("/browse", Self.page(48..<50, hasMore: false))
    let jump = Task { try await model.jump(to: entry, in: query) }
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    stub.respond("/browse", Self.page(7..<8, hasMore: false))
    model.search("新范围")
    try await waitUntil { model.paginator.items.first?.title == "片7" }
    gate.signal()
    do {
      _ = try await jump.value
      XCTFail("失效的定位不能接管新列表")
    } catch is CancellationError {}
    XCTAssertEqual(model.paginator.items.map(\.title), ["片7"])
    XCTAssertNil(model.startingLetter)
  }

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

  func testBrowsingDoesNotRefreshCatalogOrDisplaceRecognitionHistory() async throws {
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
    stub.respond("/browse", Self.page(48..<96, hasMore: false))
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.count, 96)
    XCTAssertTrue(account.data(for: .libraryRecognitionHistory) == stored, "浏览不改写已识别记录")
    model.search("片")
    try await waitUntil { self.stub.queries("/browse").count == 3 && !model.paginator.isLoading }
    XCTAssertTrue(stub.queries(path).isEmpty, "打开、翻页和搜索都只读内容，不先核对服务器")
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
        onOpenCollection: {}, onFocus: { _ in })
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

  func testServerIsRecheckedOnlyAfterAReadFailsOrTheWholeLibraryIsEmpty() async throws {
    let path = "/api/v1/system/setting/MediaServers"
    let replaced = #"{"value":[{"name":"家里","type":"plex","enabled":true}]}"#
    for body in [nil, Self.page(0..<0, hasMore: false)] {
      stub.reset()
      fixture = makeFixture()
      let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: makeService())
      stub.respond("/browse", Self.page(0..<3, hasMore: false))
      stub.respond("/filters", #"{"success":true,"data":{}}"#)
      await model.loadInitialData()
      try await waitUntil { model.paginator.items.count == 3 }
      stub.respond("/browse", body)
      if body == nil { model.search("电影") } else { model.paginator.startRefresh() }
      try await waitUntil { self.stub.queries(path).count == 1 }
      XCTAssertFalse(model.paginator.isRetired, "服务器没换，只是读不到或没有内容")
      stub.respond(path, replaced)
      model.paginator.startRefresh()
      try await waitUntil { model.paginator.isRetired }
      XCTAssertTrue(model.paginator.items.isEmpty)
    }

    stub.reset()
    fixture = makeFixture()
    let filtered = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: makeService())
    stub.respond("/browse", Self.page(0..<0, hasMore: false))
    filtered.search("没有的片")
    try await waitUntil { !self.stub.queries("/browse").isEmpty && !filtered.paginator.isLoading }
    XCTAssertTrue(stub.queries(path).isEmpty, "搜不到内容是正常结果")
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

  func testReadsWholePagesAdvancesPastShortNextStartIndex() async throws {
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let start = Int(query["start_index"] ?? "") ?? 0
      let limit = Int(query["limit"] ?? "") ?? 48
      if start / limit == 0 { return Self.page(0..<30, hasMore: true, next: 30) }
      return Self.page(48..<60, hasMore: false)
    }
    let model = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try library(serverType: "mediavault")), apiService: makeService())
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 30 }
    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, ["0", "48"])
    XCTAssertEqual(model.paginator.items.count, 42)
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testSixDirectoryPagesPauseWithoutLosingTheNextMovieOrRestarting() async throws {
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      if start < 288 { return Self.page(start..<(start + 48), type: "Directory", hasMore: true) }
      return Self.page(288..<289, hasMore: false)
    }
    let model = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try library(serverType: "trimemedia")), apiService: makeService())
    await model.loadInitialData()
    try await waitUntil { !model.paginator.isFirstLoading }
    XCTAssertEqual(stub.queries("/browse").count, 6)
    XCTAssertTrue(model.paginator.needsContinuation)
    XCTAssertTrue(model.paginator.hasMore)
    await model.paginator.startLoadMoreOrRetryAfterError().value
    XCTAssertEqual(model.paginator.items.map(\.title), ["片288"])
    XCTAssertEqual(stub.queries("/browse").last?["start_index"], "288")
    XCTAssertFalse(model.paginator.needsContinuation)
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testManualContinuationRetainsPostersAndRetryAtFailedOffset() async throws {
    try await checkManualContinuationFailure(initialCount: 48)
  }

  func testManualContinuationCanRetryBeforeFirstVisibleMovie() async throws {
    try await checkManualContinuationFailure(initialCount: 0)
  }

  private func checkManualContinuationFailure(initialCount: Int) async throws {
    let failedOffset = initialCount + 6 * 48
    stub.handler = { path, query in
      guard path == "/browse" else { return nil }
      let start = Int(query["start_index"] ?? "") ?? 0
      if start < initialCount { return Self.page(0..<initialCount, hasMore: true) }
      if start < failedOffset { return Self.page(start..<(start + 48), type: "Directory", hasMore: true) }
      return nil
    }
    let model = MediaLibraryBrowseViewModel(
      request: .init(library: try library(serverType: "trimemedia")), apiService: makeService())
    let paginator = model.paginator
    await model.loadInitialData()
    try await waitUntil { !paginator.isLoading && (paginator.needsContinuation || !paginator.items.isEmpty) }
    if initialCount > 0 { await paginator.loadMore() }
    XCTAssertTrue(paginator.needsContinuation)
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let load = paginator.startLoadMoreOrRetryAfterError()
    try await waitUntil { self.stub.queries("/browse").last?["start_index"] == String(failedOffset) }
    XCTAssertTrue(paginator.needsContinuation)
    XCTAssertFalse(paginator.isFirstLoading)
    XCTAssertTrue(paginator.isLoadingMore)
    gate.signal()
    await load.value
    XCTAssertTrue(paginator.hasError)
    XCTAssertTrue(paginator.needsContinuation)
    XCTAssertEqual(paginator.items.count, initialCount)
    XCTAssertNotNil(paginator.loadFailureReason)
    stub.handler = nil
    stub.respond("/browse", Self.page(failedOffset..<(failedOffset + 2), hasMore: false))
    await paginator.startRetryAfterError().value
    XCTAssertFalse(paginator.hasError)
    XCTAssertFalse(paginator.needsContinuation)
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(stub.queries("/browse").last?["start_index"], String(failedOffset))
    XCTAssertEqual(paginator.items.count, initialCount + 2)
    XCTAssertEqual(paginator.items.last?.title, "片\(failedOffset + 1)")
  }

  func testDirectoryPagesDoNotHideFollowingMovies() async throws {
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

  func testFinishedTitlesStayInUnplayedListMarkedAsPlayed() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    let finished = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<100).filter { !finished.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0
      return Self.page(
        remaining.dropFirst(start).prefix(48), hasMore: start + 48 < remaining.count, total: remaining.count)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let list = model.paginator.listIdentity
    let before = model.paginator.items.map(\.id)
    let updates = service.sessionScope.playbackCoordinator.watchStateUpdates

    // 焦点停在看完的那部上，写回时没有给出条目编号。
    model.lastFocusedItemID = before[5]
    finished.insert(5)
    updates.send(.unknown)
    try await waitUntil { model.paginator.items[5].watchText == "已看" }
    // 连续播放看完的另一部，焦点不在它上面。
    finished.insert(20)
    updates.send(WatchStateChange(tmdbID: 100, itemIDs: ["20"], serverName: "家里"))
    try await waitUntil { model.paginator.items[20].watchText == "已看" }

    XCTAssertEqual(model.paginator.items.map(\.id), before, "看完的留在原位，别的卡片不挪动")
    XCTAssertEqual(model.paginator.listIdentity, list)
    XCTAssertEqual(model.paginator.items.filter { $0.watchText == "已看" }.map(\.id), [before[5], before[20]])
    XCTAssertEqual(model.lastFocusedItemID, before[5])

    await model.paginator.loadMore()
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<100).map { "片\($0)" }, "后面的一部不漏")

    model.paginator.startRefresh()
    try await waitUntil { !model.paginator.isLoading && model.paginator.listIdentity != list && !model.paginator.items.isEmpty }
    XCTAssertFalse(model.paginator.items.contains { ["5", "20"].contains($0.item_id?.value) }, "重新读取后才消失")
  }

  func testMarkingUnwatchedAndUndoInPlayedFilterPreserveFocusAndPagination() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    let changed = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<100).filter { !changed.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0
      let limit = Int(query["limit"] ?? "") ?? 48
      return Self.page(remaining.dropFirst(start).prefix(limit), played: Set(remaining),
        hasMore: start + limit < remaining.count, total: remaining.count)
    }
    model.select(watchState: .played)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let initial = model.paginator.items.map(\.id)
    model.lastFocusedItemID = initial[5]
    let updates = service.sessionScope.playbackCoordinator.watchStateUpdates
    func update(_ number: Int) {
      updates.send(WatchStateChange(tmdbID: nil, itemIDs: [String(number)], serverName: "家里"))
    }
    changed.insert(5)
    update(5)
    try await waitUntil { model.paginator.items[5].played == false }
    XCTAssertNil(model.paginator.items[5].watchText)
    changed.remove(5)
    update(5)
    try await waitUntil { model.paginator.items[5].played == true }
    // MP 已经移除第 14 项，但手动标记的响应还在路上。分页不能按旧偏移量读走下一页。
    let coordinator = service.sessionScope.playbackCoordinator
    let write = try coordinator.beginWatchMark(.init(tmdbID: nil, itemIDs: ["14"], serverName: "家里"),
      on: server().destination)
    changed.insert(14)
    let count = stub.queries("/browse").count
    let loading = Task { await model.paginator.loadMore() }
    try await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(stub.queries("/browse").count, count)
    XCTAssertEqual(model.paginator.items.map(\.id), initial)
    coordinator.finishWatchMark(write)
    await loading.value
    try await waitUntil { model.paginator.items[14].played == false }
    XCTAssertEqual(model.lastFocusedItemID, initial[5])
    XCTAssertEqual(model.paginator.items.prefix(initial.count).map(\.id), initial)
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<100).map { "片\($0)" })
  }

  func testPlayedPageDoesNotSkipBoundaryWhenMembershipCheckFails() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: .init(library: try library()), apiService: service)
    let changed = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<100).filter { !changed.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0
      let limit = Int(query["limit"] ?? "") ?? 48
      if changed.contains(14), start == 0 { return nil }
      return Self.page(remaining.dropFirst(start).prefix(limit), played: Set(remaining),
        hasMore: start + limit < remaining.count, total: remaining.count)
    }
    model.select(watchState: .played)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    changed.insert(14)
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: nil, itemIDs: ["14"], serverName: "家里"))
    await model.paginator.loadMore()
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<100).map { "片\($0)" })
  }

  func testTitlePushedToTheNextPageIsNotMarkedAsPlayed() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    let added = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let all = (added.contains(200) ? [200] : []) + Array(0..<100)
      let start = Int(query["start_index"] ?? "") ?? 0, limit = Int(query["limit"] ?? "") ?? 0
      return Self.page(all.dropFirst(start).prefix(limit), hasMore: start + limit < all.count)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }

    // 焦点停在第一页最后一部上，期间服务器新添了一部，把它挤到了第二页。
    model.lastFocusedItemID = model.paginator.items[47].id
    added.insert(200)
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertNil(model.paginator.items[47].watchText)

    await model.paginator.loadMore()
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<100).map { "片\($0)" })
  }

  /// Vyo 只认页码，后端用「起点 ÷ 每页条数」换算，不管零头。
  func testPageNumberedServersReadTheRightPageAfterPlayback() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try library(serverType: "mediavault")), apiService: service)
    let finished = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<240).filter { !finished.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0, limit = min(Int(query["limit"] ?? "") ?? 0, 100)
      let items = remaining.dropFirst(start / limit * limit).prefix(limit)
      return Self.page(items, hasMore: start + items.count < remaining.count)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    for _ in 0..<3 { await model.paginator.loadMore() }
    XCTAssertEqual(model.paginator.items.count, 192)

    /// 重读完才返回。
    func returnFromPlayback(at index: Int) async throws {
      let count = stub.queries("/browse").count
      model.lastFocusedItemID = model.paginator.items[index].id
      service.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
      try await waitUntil { self.stub.queries("/browse").count == count + 1 }
      try await Task.sleep(for: .milliseconds(80))
    }
    // 只看了一会儿的不能标成已看，每一页的头尾都算。
    for index in [0, 47, 48, 95, 96, 143, 144, 191] {
      try await returnFromPlayback(at: index)
      XCTAssertNil(model.paginator.items[index].watchText, "第 \(index + 1) 部")
    }
    finished.insert(100)
    try await returnFromPlayback(at: 100)
    XCTAssertEqual(model.paginator.items[100].watchText, "已看")
    // 少了一部，后面几页的位置都错开一位。
    for index in [96, 143, 144, 191] {
      try await returnFromPlayback(at: index)
      XCTAssertNil(model.paginator.items[index].watchText, "看完一部后的第 \(index + 1) 部")
    }

    while model.paginator.hasMore { await model.paginator.loadMore() }
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<240).map { "片\($0)" }, "接着往下翻不漏")
  }

  func testPageNumberedServerNarrowMarginReadsAdjacentPageBeforeMarkingPlayed() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: try library(serverType: "mediavault")), apiService: service)
    let inserted = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let extra = inserted.contains(1) ? Array(1000..<1010) : []
      let all = extra + Array(0..<200)
      let start = Int(query["start_index"] ?? "") ?? 0, limit = min(Int(query["limit"] ?? "") ?? 0, 100)
      let offset = start / limit * limit
      let items = all.dropFirst(offset).prefix(limit)
      return Self.page(items, hasMore: offset + items.count < all.count)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.count, 96)

    // 第 2 页末尾那部在前面新入库 10 部后被挤到下标 105，单页 [0, 100) 盖不住，需补读相邻一页。
    inserted.insert(1)
    let count = stub.queries("/browse").count
    model.lastFocusedItemID = model.paginator.items[95].id
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(.unknown)
    try await waitUntil { self.stub.queries("/browse").count >= count + 2 }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertNil(model.paginator.items[95].watchText, "被新入库挤到相邻页的未看片不能误标已看")
  }

  func testLetterJumpRechecksOffsetAfterUnplayedTitleMovesOut() async throws {
    try await checkLetterJumpDuringWatchUpdate(wholePages: false, jumpReturnsFirst: false)
  }

  func testWholePageLetterJumpWaitsForDelayedWatchCheckBeforeReplacingGrid() async throws {
    try await checkLetterJumpDuringWatchUpdate(wholePages: true, jumpReturnsFirst: true)
  }

  private func checkLetterJumpDuringWatchUpdate(wholePages: Bool, jumpReturnsFirst: Bool) async throws {
    let service = makeService()
    let finished = StubNumbers()
    stub.handler = { path, query in
      if path == "/browse/index" {
        let offset = finished.contains(5) ? 95 : 96
        return #"{"entries":[{"letter":"M","offset":\#(offset),"item_id":"96"}]}"#
      }
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<150).filter { !finished.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0
      let limit = Int(query["limit"] ?? "") ?? 48
      let offset = wholePages ? start / limit * limit : start
      return Self.page(remaining.dropFirst(offset).prefix(limit), hasMore: offset + limit < remaining.count)
    }
    let model = MediaLibraryBrowseViewModel(
      request: .init(library: try library(serverType: wholePages ? "mediavault" : "emby")), apiService: service)
    model.select(sort: .name)
    model.select(watchState: .unplayed)
    try await waitUntil { model.paginator.items.count == 48 }
    let query = try XCTUnwrap(model.indexQuery)
    let index = try await model.loadIndex(for: query)
    let entry = try XCTUnwrap(index.entries.first)
    let pageGate = stub.holdNextBrowse()
    let watchGate = jumpReturnsFirst ? stub.holdNextBrowse() : nil
    defer {
      pageGate.signal()
      watchGate?.signal()
    }
    let jump = Task { try await model.jump(to: entry, in: query) }
    try await waitUntil { self.stub.queries("/browse").last?["start_index"] == "96" }
    finished.insert(5)
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: 100, itemIDs: ["5"], serverName: "家里"))
    if let watchGate {
      try await waitUntil { self.stub.queries("/browse").last?["start_index"] == "0" }
      pageGate.signal()
      try await Task.sleep(for: .milliseconds(60))
      XCTAssertNil(model.startingLetter)
      XCTAssertEqual(model.paginator.items.first?.title, "片0")
      watchGate.signal()
    } else {
      try await waitUntil { model.paginator.items[5].watchText == "已看" }
      pageGate.signal()
    }
    let focused = try await jump.value
    XCTAssertEqual(focused, model.paginator.items.first?.id)
    XCTAssertEqual(model.startingLetter, "M")
    XCTAssertEqual(stub.queries("/browse/index").map { $0["refresh"] }, [nil, "true"])
    XCTAssertEqual(stub.queries("/browse").last?["start_index"], wholePages ? "48" : "95")
    for _ in 0..<2 where model.paginator.hasMore { await model.paginator.loadMore() }
    XCTAssertFalse(model.paginator.hasMore)
    XCTAssertEqual(model.paginator.items.map(\.title), (96..<150).map { "片\($0)" })
  }

  func testNextPageReturningBeforeWatchStateCheckDoesNotSkipBoundaryTitle() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    let finished = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<100).filter { !finished.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0, limit = Int(query["limit"] ?? "") ?? 0
      return Self.page(remaining.dropFirst(start).prefix(limit), hasMore: start + limit < remaining.count)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }

    // 5 号已在服务器移出未看列表；先发出第二页请求（49…96），再启动观看状态核对并卡住它，
    // 让第二页先返回，核对后完成；翻页必须等核对调完游标后重读，不漏 48 号。
    finished.insert(5)
    let pageGate = stub.holdNextBrowse()
    let watchGate = stub.holdNextBrowse()
    defer {
      pageGate.signal()
      watchGate.signal()
    }
    let next = Task { await model.paginator.loadMore() }
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: 100, itemIDs: ["5"], serverName: "家里"))
    try await waitUntil { self.stub.queries("/browse").count == 3 }
    // 第二页先返回，观看状态核对尚未完成。
    pageGate.signal()
    try await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(model.paginator.items.count, 48, "观看状态核对未结束前不能先接受旧偏移的下一页")
    watchGate.signal()
    await next.value
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<100).map { "片\($0)" }, "第 48 号不能漏掉")
  }

  func testTitleFinishedWhileTheNextPageLoadsDoesNotSkipAnother() async throws {
    let service = makeService()
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: try library()), apiService: service)
    let finished = StubNumbers()
    stub.handler = { path, query in
      guard path == "/browse" else { return #"{"success":true,"data":{}}"# }
      let remaining = (0..<100).filter { !finished.contains($0) }
      let start = Int(query["start_index"] ?? "") ?? 0, limit = Int(query["limit"] ?? "") ?? 0
      return Self.page(remaining.dropFirst(start).prefix(limit), hasMore: start + limit < remaining.count)
    }
    model.select(watchState: .unplayed)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }

    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let next = Task { await model.paginator.loadMore() }
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    finished.insert(5)
    service.sessionScope.playbackCoordinator.watchStateUpdates.send(
      WatchStateChange(tmdbID: 100, itemIDs: ["5"], serverName: "家里"))
    try await waitUntil { model.paginator.items[5].watchText == "已看" }
    gate.signal()
    await next.value
    await model.paginator.loadMore()
    XCTAssertEqual(model.paginator.items.map(\.title), (0..<100).map { "片\($0)" })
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

  private func memberService() -> APIService {
    let api = makeService()
    api.currentUserForTesting = Token(
      access_token: "library-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 21, user_name: "library-member", avatar: nil)
    return api
  }

  private func refreshEdition(_ edition: MoviePilotEdition, on api: APIService) async throws {
    stub.respond("/api/v1/system/global", edition == .lite
      ? #"{"success":true,"data":{"BACKEND_VERSION":"v3.4.0","APP_EDITION":"lite"}}"#
      : #"{"success":true,"data":{"BACKEND_VERSION":"v3.4.0"}}"#)
    stub.respond("/api/v1/system/global/user", #"{"success":true,"data":{}}"#)
    _ = try await api.fetchSettings()
    XCTAssertEqual(api.backendEdition, edition)
  }

  func testLateLiteCatalogCannotReplaceStandardLibraryAfterSwitch() async throws {
    let api = memberService()
    try await refreshEdition(.lite, on: api)
    let coordinator = api.sessionScope.playbackCoordinator
    stub.respond("/clients", "[]")
    let gate = stub.holdNextClients()
    defer { gate.signal() }
    let first = Task { try await coordinator.playbackServerCatalog() }
    try await waitUntil { self.stub.queries("/clients").count == 1 }
    stub.respond("/clients", #"[{"name":"MoviePilot Local","type":"local"}]"#)
    try await refreshEdition(.standard, on: api)
    let fresh = try await coordinator.playbackServerCatalog()
    let local = try XCTUnwrap(fresh.browsableServers.first)
    gate.signal()
    let late = try await first.value
    let cached = try await coordinator.playbackServerCatalog()
    XCTAssertEqual(late, fresh)
    XCTAssertEqual(cached, fresh)
    XCTAssertEqual(local.name, "MoviePilot Local")
    XCTAssertTrue(api.canBrowseLibrary(on: local))
    XCTAssertEqual(stub.queries("/clients").count, 2)
  }

  func testLocalIndexStateIsPerLibraryAndClearsOnRefresh() async throws {
    let api = memberService()
    try await refreshEdition(.standard, on: api)
    let list = MediaLibraryListModel(apiService: api)
    stub.respond("/clients", #"[{"name":"家里","type":"emby"},{"name":"MoviePilot Local","type":"local"}]"#)
    stub.respond("/library", """
      [{"id":"a","name":"新库","type":"mixed","index_state":"indexing"},
       {"id":"b","name":"离线库","type":"mixed","server_type":"Local","index_state":"offline"},
       {"id":"c","name":"电影","type":"mixed","server_type":"emby","index_state":"offline","item_count":2},
       {"id":"d","name":"其他","type":"mixed","index_state":"future"}]
      """)
    await list.loadForSettings()
    let local = list.libraries.filter { $0.server.name == "MoviePilot Local" && !$0.isFavorites }
    XCTAssertEqual(local.count, 4)
    XCTAssertEqual(local.first { $0.info.id == "a" }?.indexState, .indexing)
    XCTAssertEqual(local.first { $0.info.id == "b" }?.indexState, .offline)
    XCTAssertNil(local.first { $0.info.id == "c" }?.info.indexState)
    XCTAssertNil(local.first { $0.info.id == "c" }?.indexState)
    XCTAssertNil(local.first { $0.info.id == "d" }?.indexState)
    XCTAssertFalse(list.libraries.contains { $0.server.name == "家里" && $0.indexState != nil })
    let rows = MediaLibraryRowsModel(apiService: api)
    XCTAssertEqual(Set(rows.prefetchWindow(in: local, after: nil).libraries.map(\.info.id)), ["c", "d"])
    stub.respond("/library", #"[{"id":"b","name":"离线库","type":"mixed","item_count":6}]"#)
    await list.loadForSettings(forceRefresh: true)
    let recovered = try XCTUnwrap(list.libraries.first { $0.server.name == "MoviePilot Local" && $0.info.id == "b" })
    XCTAssertNil(recovered.indexState)
    XCTAssertEqual(recovered.info.itemCount, 6)
    XCTAssertFalse(rows.isHidden(recovered))
  }

  func testLocalBrowseDropsInitialIndexWarningAfterLoadingContent() async throws {
    let api = memberService()
    try await refreshEdition(.standard, on: api)
    let list = MediaLibraryListModel(apiService: api)
    stub.respond("/clients", #"[{"name":"MoviePilot Local","type":"local"}]"#)
    stub.respond("/library", """
      [{"id":"a","name":"新库","type":"mixed","index_state":"indexing"},
       {"id":"b","name":"离线库","type":"mixed","index_state":"offline"}]
      """)
    stub.respond("/filters", #"{"success":true,"data":{"genres":["动作"]}}"#)
    await list.loadForSettings()
    for id in ["a", "b"] {
      let library = try XCTUnwrap(list.libraries.first { $0.info.id == id })
      let model = MediaLibraryBrowseViewModel(request: .init(library: library), apiService: api)
      XCTAssertTrue(model.emptyText.contains(id == "a" ? "索引" : "离线"))
      stub.respond("/browse", Self.page(0..<2, hasMore: false))
      await model.loadInitialData()
      try await waitUntil { model.paginator.items.count == 2 }
      stub.respond("/browse", Self.page(0..<0, hasMore: false))
      model.search("没有这个标题")
      try await waitUntil { model.paginator.items.isEmpty && !model.paginator.isFirstLoading }
      XCTAssertFalse(model.paginator.hasError)
      XCTAssertEqual(model.emptyText, "没有符合条件的内容")
    }
  }

  func testLocalLibraryRetiresAndReturnsWithNewDestinationAcrossEditions() async throws {
    let api = memberService()
    let servers = #"[{"name":"家里","type":"emby"},{"name":"MoviePilot Local","type":"local"}]"#
    try await refreshEdition(.standard, on: api)
    let list = MediaLibraryListModel(apiService: api)
    let home = HomeViewModel(apiService: api)
    let standardScope = home.mediaRowScope
    stub.respond("/clients", servers)
    stub.respond("/library", #"[{"id":"7","name":"电影","type":"电影"}]"#)
    await list.loadForSettings()
    let external = try XCTUnwrap(list.libraries.first { $0.server.name == "家里" })
    let local = try XCTUnwrap(list.libraries.first { $0.server.name == "MoviePilot Local" })
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: local), apiService: api)
    stub.respond("/browse", Self.page(0..<48, hasMore: true, next: 48))
    stub.respond("/filters", #"{"success":true,"data":{"genres":["动作"]}}"#)
    await model.loadInitialData()
    try await waitUntil { model.paginator.items.count == 48 }
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let load = Task { await model.paginator.loadMore() }
    try await waitUntil { self.stub.queries("/browse").count == 2 }

    let favorites = try XCTUnwrap(list.libraries.first(where: \.isFavorites))
    let initial = list.editingSessionID
    stub.respond("/clients", #"[{"name":"家里","type":"emby"}]"#)
    try await refreshEdition(.lite, on: api)
    XCTAssertNotEqual(standardScope, home.mediaRowScope)
    XCTAssertNotEqual(initial, list.editingSessionID)
    XCTAssertTrue(model.paginator.isRetired)
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertTrue(model.filters.genres.isEmpty)
    XCTAssertFalse(api.canBrowseLibrary(on: local.server))
    XCTAssertTrue(api.canBrowseLibrary(on: external.server))
    XCTAssertEqual(list.libraries, [external, favorites])
    await list.loadForSettings()
    XCTAssertEqual(list.libraries, [external, favorites])
    XCTAssertEqual(stub.queries("/clients").count, 2)

    stub.respond("/clients", servers)
    stub.respond("/library", #"[{"id":"8","name":"新库","type":"电影"}]"#)
    let previous = list.editingSessionID
    try await refreshEdition(.standard, on: api)
    XCTAssertNotEqual(previous, list.editingSessionID)
    XCTAssertEqual(standardScope, home.mediaRowScope)
    await list.loadForSettings()
    gate.signal()
    await load.value
    XCTAssertTrue(model.paginator.isRetired)
    XCTAssertTrue(model.paginator.items.isEmpty)
    XCTAssertFalse(api.canBrowseLibrary(on: local.server))
    XCTAssertEqual(list.libraries.first?.server, external.server)
    let fresh = try XCTUnwrap(list.libraries.first { $0.server.name == "MoviePilot Local" })
    XCTAssertNotEqual(fresh.server.destination, local.server.destination)
    XCTAssertEqual(fresh.name, "新库")
    XCTAssertTrue(api.canBrowseLibrary(on: fresh.server))
    XCTAssertEqual(stub.queries("/clients").count, 3)

    let session = list.editingSessionID
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0-1")
    await list.loadForSettings()
    XCTAssertEqual(list.editingSessionID, session)
    XCTAssertEqual(stub.queries("/clients").count, 3)
    XCTAssertTrue(api.canBrowseLibrary(on: fresh.server))

    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    XCTAssertFalse(api.canBrowseLibrary(on: fresh.server))
    XCTAssertTrue(api.canBrowseLibrary(on: external.server))
    await list.loadForSettings()
    XCTAssertEqual(list.libraries.map(\.server), [external.server], "旧版本不能接纳残留的本地库配置")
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

    await model.paginator.loadMore()
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, ["0", "60", "108"])
    XCTAssertEqual(model.paginator.items.count, 45, "重复的条目只留一个")
    XCTAssertFalse(model.paginator.hasMore)
  }

  func testNonemptyFiltersSharedAcrossPagesWithinTheSameLibrary() async throws {
    stub.handler = { _, _ in #"{"genres":["动作"],"years":[2024]}"# }
    let api = makeService()
    for id in ["7", "7", "8"] {
      let filters = try await api.fetchMediaServerFilters(server: server(), libraryID: id)
      XCTAssertEqual(filters.years, [2024])
    }
    XCTAssertEqual(stub.queries("/filters").count, 2)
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

  func testCollectionsIgnoreFilters() async throws {
    stub.handler = { path, _ in path == "/browse" ? Self.page(0..<3, hasMore: false, total: 3) : #"{"success":true,"data":{}}"# }
    let service = makeService()
    let plex = try library(serverType: "plex")
    let model = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: plex), apiService: service)
    await model.loadInitialData()
    model.select(watchState: .unplayed)
    try await waitUntil { !model.paginator.isLoading && !model.paginator.items.isEmpty }

    let boxSet = try decode(MediaServerBrowseItem.self, #"{"item_id":"9","item_type":"BoxSet","title":"系列"}"#)
    let item = try XCTUnwrap(MediaServerPlayItem(boxSet, in: plex.info))
    let collection = MediaLibraryBrowseViewModel(
      request: MediaLibraryBrowseRequest(library: plex, collection: item), apiService: service)
    XCTAssertFalse(collection.supportsFiltering)
    collection.select(sort: .name)
    XCTAssertNil(collection.indexQuery)
    await collection.loadInitialData()
    try await waitUntil { !collection.paginator.isLoading && !collection.paginator.items.isEmpty }
    let query = try XCTUnwrap(stub.queries("/browse").last)
    XCTAssertEqual(query["parent_id"], "9")
    XCTAssertNil(query["played_filter"])
    XCTAssertNil(query["item_type"])
    XCTAssertEqual(query["sort_by"], "premiere_date")
    XCTAssertEqual(query["sort_order"], "asc")
    let beforeCollectionOps = stub.queries("/browse").count
    collection.select(genre: "喜剧")
    collection.search("星")
    collection.reset()
    XCTAssertEqual(stub.queries("/browse").count, beforeCollectionOps, "合集不响应筛选和重置")
    let reopened = MediaLibraryBrowseViewModel(request: MediaLibraryBrowseRequest(library: plex), apiService: service)
    XCTAssertEqual(reopened.options.watchState, .unplayed, "合集调用不会覆盖库的筛选偏好")
  }

  // MARK: - 首页的行

  func testColdLibraryRowsPrepareTwoVisibleShelvesBeforeFocusReachesThem() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let first = try library("1"), second = try library("2"), third = try library("3")
    let libraries = [first, try library("0", count: 0), second, third, try library("4")]
    stub.respond("/browse", Self.page(0..<8, hasMore: false))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let start = model.prefetchWindow(in: libraries, after: nil)
    let preload = Task { await model.prefetch(start) }
    try await waitUntil {
      self.stub.queries("/browse").count == 2 &&
        (model.row(for: first).isLoaded || model.row(for: second).isLoaded)
    }
    XCTAssertNotEqual(model.row(for: first).isLoaded, model.row(for: second).isLoaded, "一个库慢不挡另一个库")
    gate.signal()
    await preload.value
    XCTAssertEqual(model.row(for: first).shownItems.count, 5)
    XCTAssertTrue(model.row(for: second).showsMore)
    XCTAssertEqual(model.prefetchWindow(in: libraries, after: nil), start, "内容到达不应自行推进预读范围")
    await model.load(first)
    await model.prefetch(model.prefetchWindow(in: libraries, after: first.id))
    XCTAssertFalse(model.row(for: third).shownItems.isEmpty)
    XCTAssertEqual(stub.queries("/browse").compactMap { $0["library_id"] }.sorted(), ["1", "2", "3"])
    await model.prefetch(model.prefetchWindow(in: libraries, after: second.id))
    await model.prefetch(model.prefetchWindow(in: libraries, after: first.id))
    XCTAssertEqual(stub.queries("/browse").count, 4, "反向移动复用已加载的行")
  }

  func testShelfPrefetchSkipsDiscoveredEmptyRowsAndDropsOldWindowOnReload() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let libraries = try ["1", "2", "3", "4"].map { try library($0) }
    stub.handler = { _, query in
      Self.page(0..<(query["library_id"] == "1" ? 0 : 6), hasMore: false)
    }
    await model.prefetch(model.prefetchWindow(in: libraries, after: nil))
    XCTAssertTrue(model.isHidden(libraries[0]))
    await model.prefetch(model.prefetchWindow(in: libraries, after: nil))
    XCTAssertTrue(model.row(for: libraries[2]).isLoaded)
    let pending = model.prefetchWindow(in: libraries, after: libraries[1].id)
    model.setNeedsReload()
    await model.prefetch(pending)
    XCTAssertFalse(model.row(for: libraries[3]).isLoaded)
    XCTAssertEqual(stub.queries("/browse").count, 3, "换轮后不能用旧的窗口启动请求")
    await model.prefetch(model.prefetchWindow(in: libraries, after: libraries[1].id))
    XCTAssertTrue(model.row(for: libraries[3]).isLoaded)
    XCTAssertEqual(stub.queries("/browse").count, 4, "已有内容的行等进入显示范围才重读")
  }

  func testRetryStartedBeforeANewRoundCannotOverwriteIt() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let library = try library()
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    model.retry(library)
    try await waitUntil { self.stub.queries("/browse").count == 1 }
    stub.respond("/browse", Self.page(8..<10, hasMore: false))
    model.setNeedsReload()
    await model.load(library)
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片8", "片9"])
    gate.signal()
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片8", "片9"])
    await model.prefetch(library)
    await model.load(library)
    XCTAssertEqual(stub.queries("/browse").count, 2)
  }

  func testLateFailureDoesNotReplaceARowAlreadyLoadedInTheSameRound() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let unknown = try library(count: nil), known = try library(count: 3)
    stub.respond("/browse", nil)
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let prefetch = Task { await model.prefetch(unknown) }
    try await waitUntil { self.stub.queries("/browse").count == 1 }
    stub.respond("/browse", Self.page(0..<3, hasMore: false))
    await model.load(known)
    gate.signal()
    await prefetch.value
    XCTAssertNil(model.row(for: known).failure)
    XCTAssertEqual(model.row(for: known).items.count, 3)
  }

  func testLeavingPrefetchWindowStopsUnneededBrowseAndAllowsFreshLoad() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let library = try library()
    stub.respond("/browse", Self.page(0..<20, type: "Folder", hasMore: true))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let window = model.prefetchWindow(in: [library], after: nil)
    let prefetch = Task { await model.prefetch(window) }
    try await waitUntil { self.stub.queries("/browse").count == 1 }
    prefetch.cancel()
    await prefetch.value
    try await waitUntil { self.stub.cancelledBrowses == 1 }
    XCTAssertFalse(model.row(for: library).isLoaded)
    XCTAssertNil(model.row(for: library).failure)

    stub.respond("/browse", Self.page(6..<8, hasMore: false))
    gate.signal()
    await model.load(library)
    XCTAssertEqual(stub.queries("/browse").map { $0["start_index"] }, ["0", "0"])
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片6", "片7"])
  }

  func testRowCoalescesConcurrentPrefetchAndLoadAndDropsStaleSuccess() async throws {
    let model = MediaLibraryRowsModel(apiService: makeService())
    let library = try library()
    stub.respond("/browse", Self.page(0..<2, hasMore: false))
    let gate = stub.holdNextBrowse()
    defer { gate.signal() }
    let first = Task { await model.prefetch(library) }
    try await waitUntil { self.stub.queries("/browse").count == 1 }
    let second = Task { await model.load(library) }
    try await waitUntil { model.waitingForRow(library) == 2 }
    first.cancel()
    await first.value
    XCTAssertEqual(model.waitingForRow(library), 1)
    XCTAssertEqual(stub.cancelledBrowses, 0, "显示行仍在等待，移出预读窗口不能取消共享请求")
    XCTAssertEqual(stub.queries("/browse").count, 1, "同库同轮同数量应合并在途请求")
    gate.signal()
    await second.value
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片0", "片1"])

    // 被较新的数量更新或重试取代后，较早的慢成功回包不能覆盖较新的成功结果。
    stub.respond("/browse", Self.page(0..<1, hasMore: false))
    let staleGate = stub.holdNextBrowse()
    defer { staleGate.signal() }
    let stale = Task { await model.load(try self.library(count: 101)) }
    try await waitUntil { self.stub.queries("/browse").count == 2 }
    stub.respond("/browse", Self.page(10..<12, hasMore: false))
    await model.load(try self.library(count: 102))
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片10", "片11"])
    staleGate.signal()
    try await stale.value
    XCTAssertEqual(model.row(for: library).items.map(\.title), ["片10", "片11"], "慢返回的旧成功不能覆盖较新结果")
  }

  func testRetiringOneServerDiscardsOnlyItsCachedLibraryRows() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    let rows = MediaLibraryRowsModel(apiService: api)
    let removed = try library()
    let kept = try library(on: server("异地"))
    stub.respond("/browse", Self.page(0..<2, hasMore: false))
    await rows.load(removed)
    await rows.load(kept)
    XCTAssertEqual(rows.row(for: removed).items.count, 2)
    XCTAssertTrue(api.accountData.setMediaServerSelection(.only(["异地"])))
    XCTAssertTrue(rows.row(for: removed).items.isEmpty)
    XCTAssertEqual(rows.row(for: kept).items.count, 2)
    rows.setNeedsReload()
    XCTAssertTrue(api.accountData.setMediaServerSelection(.all))
    let current = api.sessionScope.playbackCoordinator.serverPoolForTesting.catalog(in: LibraryStub.configurations)
    let restored = try library(on: XCTUnwrap(current.browsableServers.first { $0.name == "家里" }))
    XCTAssertNotEqual(removed.server, restored.server)
    await rows.load(restored)
    XCTAssertTrue(rows.row(for: removed).items.isEmpty)
    XCTAssertEqual(rows.row(for: restored).items.count, 2)
  }

  func testRowsScanPastDirectoryPagesAndReprobeUnknownCountOnNewRound() async throws {
    let rows = MediaLibraryRowsModel(apiService: makeService())
    let fn = try library(serverType: "trimemedia", count: nil)
    stub.handler = { _, query in
      let start = Int(query["start_index"] ?? "") ?? 0
      return start == 0
        ? Self.page(0..<20, type: "Directory", hasMore: true)
        : Self.page(20..<23, hasMore: false)
    }
    await rows.load(fn)
    XCTAssertFalse(rows.isHidden(fn), "前 20 条全是目录但后面有影片时不能隐藏")
    XCTAssertEqual(rows.row(for: fn).items.map(\.title), ["片20", "片21", "片22"])

    // 连续多页全是非影片但服务端仍 hasMore 时，也不能当成空库藏掉。
    let another = try library("8", serverType: "trimemedia", count: nil)
    stub.handler = { _, _ in Self.page(0..<20, type: "Directory", hasMore: true) }
    await rows.load(another)
    XCTAssertFalse(rows.isHidden(another))
    XCTAssertTrue(rows.row(for: another).showsMore)

    // 没有 item_count 的空库在当前轮隐藏，新一轮 reload 时应恢复可探测。
    let empty = try library("9", count: nil)
    stub.handler = { _, _ in Self.page(0..<0, hasMore: false) }
    await rows.load(empty)
    XCTAssertTrue(rows.isHidden(empty))
    rows.setNeedsReload()
    XCTAssertFalse(rows.isHidden(empty))
  }

  func testMediaServerSelectionLimitsHomeLibrariesAndPollingBeforeRequests() async throws {
    let api = makeService()
    defer {
      _ = api.accountData.setMediaServerSelection(.all)
      api.accountData.setString(nil, for: .homeLatestMediaServer)
      api.accountData.setString(nil, for: .homeContinueWatchingServer)
    }
    let settings = SystemViewModel(apiService: api)
    let names = (1...30).map { "服\($0)" }
    let entries = names.map { #"{"name":"\#($0)","type":"emby","enabled":true}"# }
      + [#"{"name":"停用","type":"emby","enabled":false}"#]
    stub.respond("/api/v1/system/setting/MediaServers", #"{"value":[\#(entries.joined(separator: ","))]}"#)
    stub.handler = { path, query in
      guard let name = query["server"] else { return nil }
      if path == "/library" { return #"[{"id":"1","name":"电影","type":"电影"}]"# }
      return #"[{"id":"7","title":"\#(name)","server_type":"emby","type":"电影"}]"#
    }
    await settings.loadMediaServerOptions()
    XCTAssertEqual(settings.mediaServerOptions.map(\.name), names)
    XCTAssertEqual(settings.mediaServerSelection, .all)
    XCTAssertTrue(stub.queries("/library").isEmpty)
    XCTAssertTrue(settings.selectMediaServers(.disabled))
    XCTAssertTrue(settings.setMediaServer("服28", enabled: true))
    XCTAssertTrue(settings.setMediaServer("服3", enabled: true))
    let home = HomeViewModel(apiService: api)
    let list = MediaLibraryListModel(apiService: api)
    await home.loadData()
    await list.load(home.mediaLibraryServers)
    XCTAssertEqual(home.latestMediaServers, ["服3", "服28"])
    XCTAssertEqual(home.continueWatchingServers, ["服3", "服28"])
    XCTAssertEqual(list.visibleLibraries.map(\.server.name), ["服3", "服28"])
    for path in ["/latest", "/playing", "/library"] {
      XCTAssertEqual(stub.queries(path).compactMap { $0["server"] }.sorted(), ["服28", "服3"], path)
    }
    let old = try XCTUnwrap(home.mediaLibraryServers.first)
    home.selectedLatestMediaServer = old.name
    home.selectedContinueWatchingServer = old.name
    XCTAssertEqual(home.latestMedia.first?.title, "服3")
    let previous = home.mediaRowScope
    XCTAssertTrue(settings.setMediaServer(old.name, enabled: false))
    XCTAssertNotEqual(home.mediaRowScope, previous)
    XCTAssertFalse(api.canBrowseLibrary(on: old))
    XCTAssertEqual(home.latestMedia.map(\.title), ["服28"])
    XCTAssertEqual(home.continueWatching.map(\.title), ["服28"])
    XCTAssertEqual(list.libraries.map(\.server.name), ["服28"])
    await home.refreshData(includeContinueWatching: false)
    XCTAssertEqual(stub.queries("/latest").count, 3)
    XCTAssertEqual(stub.queries("/latest").last?["server"], "服28")
    XCTAssertEqual(stub.queries("/playing").count, 2)
    XCTAssertTrue(settings.selectMediaServers(.disabled))
    await home.loadData()
    XCTAssertTrue(home.noSelectedMediaServersAvailable)
    XCTAssertTrue(home.latestMedia.isEmpty && home.continueWatching.isEmpty && list.libraries.isEmpty)
    XCTAssertEqual(stub.queries("/latest").count, 3)
    XCTAssertEqual(stub.queries("/playing").count, 2)
    await settings.loadMediaServerOptions()
    XCTAssertEqual(settings.mediaServerOptions.map(\.name), names)
    XCTAssertTrue(settings.selectMediaServers(.all))
    let restored = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
    XCTAssertEqual(restored.readableServerNames, names)
    XCTAssertNotEqual(restored.browsableServers.first?.destination, old.destination)
  }

  func testServerSelectionRechecksReadAccessAfterConfirmingOlderVersion() async throws {
    stub.respond("/api/v1/system/global", #"{"success":true,"data":{"BACKEND_VERSION":"v3.2.5"}}"#)
    stub.respond("/api/v1/system/global/user", #"{"success":true,"data":{}}"#)
    for admin in [true, false] {
      let api = admin ? makeService() : memberService()
      api.settingsForTesting = nil
      var pending = api.session
      pending.backendVersion = BackendVersion("v3.4.0").pending
      api.configureFixture(pending, cookies: [])
      XCTAssertTrue(api.playbackAvailability.canReadMediaRows)
      let path = "/api/v1/system/setting/MediaServers"
      let before = stub.queries(path).count
      let servers = try await api.playbackServers(forceRefresh: true, requireComplete: true)
      XCTAssertEqual(api.backendVersion, BackendVersion("v3.2.5"))
      XCTAssertEqual(api.playbackAvailability.canReadMediaRows, admin)
      XCTAssertEqual(servers.map(\.name), admin ? LibraryStub.configurations.map(\.name) : [])
      XCTAssertEqual(stub.queries(path).count - before, admin ? 1 : 0)
      XCTAssertTrue(stub.queries("/clients").isEmpty)
    }
  }

  func testSelectionRequiresRealEditionWhenOnlyCachedVersionIsAvailable() async throws {
    let api = makeService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    let cases: [(Bool, String?)] = [
      (true, nil), (true, "v3.3.9"), (true, "v3.4.0"), (false, "v3.3.9"), (false, "v3.4.0")
    ]
    for (admin, cached) in cases {
      if !admin { _ = memberService() }
      api.settingsForTesting = nil
      var pending = api.session
      pending.backendVersion = BackendVersion(cached).pending
      api.configureFixture(pending, cookies: [])
      XCTAssertNil(api.loadedSettings)
      XCTAssertTrue(api.playbackAvailability.canReadMediaRows)
      stub.respond("/clients", #"[{"name":"家里","type":"emby"},{"name":"MoviePilot Local","type":"local"}]"#)
      stub.respond("/api/v1/system/global", nil)
      let model = SystemViewModel(apiService: api)
      await model.loadMediaServerOptions()
      guard case .failed = model.mediaServerState else { return XCTFail("未确认发行版时不能生成名单") }
      XCTAssertFalse(model.setMediaServer("家里", enabled: false))
      XCTAssertEqual(model.mediaServerSelection, .all)
      stub.respond("/api/v1/system/global", #"{"success":true,"data":{"BACKEND_VERSION":"v3.4.0"}}"#)
      stub.respond("/api/v1/system/global/user", #"{"success":true,"data":{}}"#)
      await model.loadMediaServerOptions()
      XCTAssertTrue(api.supportsLocalMediaServer)
      XCTAssertTrue(model.setMediaServer("家里", enabled: false))
      XCTAssertTrue(model.mediaServerSelection.contains(PlaybackServer.localName))
      XCTAssertTrue(model.selectMediaServers(.all))
    }
  }

  func testMemberSelectionSurvivesUnavailableServerAndDropsLateLibraries() async throws {
    let api = memberService()
    defer { _ = api.accountData.setMediaServerSelection(.all) }
    try await refreshEdition(.standard, on: api)
    let settings = SystemViewModel(apiService: api)
    let local = PlaybackServer.localName
    stub.respond("/clients", #"[{"name":"家里","type":"emby"},{"name":"MoviePilot Local","type":"local"}]"#)
    stub.respond("/library", #"[{"id":"7","name":"电影","type":"电影"}]"#)
    await settings.loadMediaServerOptions()
    XCTAssertEqual(settings.mediaServerOptions.map(\.name), ["家里", local])
    XCTAssertTrue(settings.setMediaServer("家里", enabled: false))
    XCTAssertEqual(settings.mediaServerSelection, .excluding(["家里"]))
    let list = MediaLibraryListModel(apiService: api)
    let gate = stub.holdNextLibrary()
    defer { gate.signal() }
    let load = Task { await list.loadForSettings() }
    try await waitUntil { self.stub.queries("/library").count == 1 }
    XCTAssertEqual(stub.queries("/library").first?["server"], local)
    XCTAssertTrue(settings.selectMediaServers(.only(["暂时离线"])))
    gate.signal()
    await load.value
    XCTAssertTrue(list.libraries.isEmpty)
    XCTAssertTrue(list.failures.isEmpty)
    await list.loadForSettings()
    XCTAssertTrue(list.libraries.isEmpty)
    await settings.loadMediaServerOptions()
    XCTAssertEqual(settings.mediaServerSelection, .only(["暂时离线"]))
    XCTAssertTrue(settings.setMediaServer("家里", enabled: true))
    XCTAssertEqual(settings.mediaServerSelection, .only(["暂时离线", "家里"]))
    await list.loadForSettings()
    XCTAssertEqual(list.libraries.filter { !$0.isFavorites }.map(\.server.name), ["家里"])
    XCTAssertEqual(stub.queries("/library").compactMap { $0["server"] }, [local, "家里"])
    XCTAssertTrue(stub.queries("/api/v1/system/setting/MediaServers").isEmpty)
  }

  func testSettingsRetryForceRefreshesServerCatalogAndLibraryCache() async throws {
    let api = makeService()
    stub.respond("/library", #"{"success":true,"data":[{"id":"1","name":"电影","type":"电影"}]}"#)
    let list = MediaLibraryListModel(apiService: api)
    await list.loadForSettings()
    let initialLibraryQueries = stub.queries("/library").count
    XCTAssertEqual(list.settingsState, .loaded)

    // 普通再次打开复用缓存。
    list.restartEditingSession()
    await list.loadForSettings()
    XCTAssertEqual(stub.queries("/library").count, initialLibraryQueries)

    // 点击重试强制刷新服务器目录与库缓存。
    stub.respond("/library", #"{"success":true,"data":[{"id":"1","name":"电影","type":"电影"},{"id":"2","name":"剧集","type":"电视剧"}]}"#)
    list.restartEditingSession(forceRefresh: true)
    await list.loadForSettings()
    XCTAssertGreaterThan(stub.queries("/library").count, initialLibraryQueries)
    XCTAssertEqual(Set(list.libraries.map(\.info.id)), ["1", "2"])
  }

  func testEmptyRowIsReadAgainOnceTheLibraryCountIsKnown() async throws {
    let rows = MediaLibraryRowsModel(apiService: makeService())
    let unknown = try library(count: nil), known = try library(count: 1)
    stub.respond("/browse", Self.page(0..<0, hasMore: false))
    await rows.load(unknown)
    XCTAssertTrue(rows.isHidden(unknown))
    XCTAssertFalse(rows.isHidden(known))
    stub.respond("/browse", Self.page(0..<1, hasMore: false))
    await rows.load(known)
    XCTAssertEqual(rows.row(for: known).items.map(\.title), ["片0"])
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
    XCTAssertFalse(list.isLoading)
  }

  func testTemporaryFailureKeepsLibrariesUntilTheServerIsRemoved() async throws {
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
    await list.load([other])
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
    // 服务器变了，页面任务先取消上一次读取再开始新的。
    old.cancel()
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

@MainActor
private final class IndexProbe: ObservableObject {
  nonisolated deinit {}
  @Published var indexRequest: MediaLibraryIndexBar.Request?
  var renderedAction: MediaLibraryIndexBar.Action?
  var loading: String? { (indexRequest?.action ?? .load).loadingLabel }
  var press: (() -> Void)?
  var entered: [String] = []
  var focusedPoster: String?
}

private struct IndexBarHost: View {
  let service: APIService
  @ObservedObject var model: MediaLibraryBrowseViewModel
  @ObservedObject var probe: IndexProbe
  let showPosters: Bool
  @FocusState private var focusedPoster: String?

  var body: some View {
    VStack(spacing: 20) {
      if let query = model.indexQuery {
        MediaLibraryIndexBar(
          apiService: service, viewModel: model, query: query, indexRequest: $probe.indexRequest,
          onEnterGrid: { id in
            probe.entered.append(id)
            focusedPoster = id
          })
          .id(query)
          .buttonStyle(FocusedButtonTrigger { probe.press = $0 })
          .onChange(of: MediaLibraryIndexBar.action(for: query, request: probe.indexRequest), initial: true) { _, action in
            probe.renderedAction = action
          }
      }
      if showPosters {
        LazyVGrid(columns: MediaCard.defaultGridColumns) {
          ForEach(model.paginator.items) { item in
            Button {} label: {
              Text(item.title)
                .frame(width: MediaCard.defaultPosterSize.width, height: MediaCard.defaultPosterSize.height)
            }
            .buttonStyle(PosterCardButtonStyle())
            .focused($focusedPoster, equals: item.id)
          }
        }
        .onChange(of: focusedPoster) { _, id in probe.focusedPoster = id }
      }
    }
    .environment(\.colorScheme, showPosters ? .light : .dark)
    .environment(\.dynamicTypeSize, .accessibility5)
  }
}

private final class IndexFocusWindow: UIWindow {
  nonisolated deinit {}
  private weak var target: (any UIFocusItem)?
  override var preferredFocusEnvironments: [any UIFocusEnvironment] {
    if let target { return [target] }
    return super.preferredFocusEnvironments
  }

  func focus(_ item: any UIFocusItem) {
    target = item
    let system = UIFocusSystem.focusSystem(for: self)
    system?.requestFocusUpdate(to: self)
    system?.updateFocusIfNeeded()
    target = nil
  }

  var targets: [any UIFocusItem] {
    func leaves(_ container: any UIFocusItemContainer) -> [any UIFocusItem] {
      container.focusItems(in: container.coordinateSpace.bounds).flatMap { item -> [any UIFocusItem] in
        if let nested = item.focusItemContainer {
          let children = leaves(nested)
          if !children.isEmpty { return children }
        }
        return item.canBecomeFocused ? [item] : []
      }
    }
    guard let container = rootViewController?.view.focusItemContainer else { return [] }
    return leaves(container)
  }
}

private struct LibraryControlsHost: View {
  let service: APIService
  let model: MediaLibraryBrowseViewModel
  @FocusState private var control: MediaLibraryBrowseControls.Control?

  var body: some View {
    VStack(spacing: 20) {
      MediaLibraryBrowseControls(
        apiService: service, viewModel: model, searchText: .constant(""), focusedControl: $control,
        onEnterGrid: { _ in XCTFail("加载索引不能抢占焦点") })
    }
  }
}

/// 回包里已经看完的条目，读取和写入不在同一个线程。
private final class StubNumbers: @unchecked Sendable {
  private let lock = NSLock()
  private var values = Set<Int>()
  func insert(_ value: Int) { lock.withLock { _ = values.insert(value) } }
  func remove(_ value: Int) { lock.withLock { _ = values.remove(value) } }
  func contains(_ value: Int) -> Bool { lock.withLock { values.contains(value) } }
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
  private var browseGates: [DispatchSemaphore] = []
  private var cancellations = 0
  var cancelledBrowses: Int { lock.withLock { cancellations } }
  func recordBrowseCancellation() { lock.withLock { cancellations += 1 } }
  private var libraryGate: DispatchSemaphore?
  private var clientsGate: DispatchSemaphore?

  func holdNextClients() -> DispatchSemaphore {
    let gate = DispatchSemaphore(value: 0)
    lock.withLock { clientsGate = gate }
    return gate
  }

  func takeClientsGate() -> DispatchSemaphore? {
    lock.withLock {
      defer { clientsGate = nil }
      return clientsGate
    }
  }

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
    lock.withLock { browseGates.append(gate) }
    return gate
  }

  func takeGate() -> DispatchSemaphore? {
    lock.withLock {
      guard !browseGates.isEmpty else { return nil }
      return browseGates.removeFirst()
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
      browseGates = []
      cancellations = 0
      libraryGate = nil
      clientsGate = nil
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
    case "/browse", "/browse/index": Self.stub.takeGate()
    case "/library": Self.stub.takeLibraryGate()
    case "/clients": Self.stub.takeClientsGate()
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

  override func stopLoading() {
    delayedResponse?.cancel()
    if delayedResponse != nil, request.url?.lastPathComponent == "browse" {
      Self.stub.recordBrowseCancellation()
    }
  }
}
