import Foundation
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaDetailPlaybackPlaceholderTests: XCTestCase {
  private static let mpBase = "https://mp.detail-placeholder.local"
  private var services: [APIService] = []

  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailPlaceholderURLProtocol.self))
    DetailPlaceholderURLProtocol.stub.reset()
  }

  override func tearDown() {
    services = []
    APIService.removeURLProtocolForTesting(DetailPlaceholderURLProtocol.self)
    DetailPlaceholderURLProtocol.stub.reset()
    super.tearDown()
  }

  // MARK: - 播放占位

  /// 回前台刷新到新的后端版本时，完整详情还没应用，不能提前发起入库核对。
  func testSettingsRefreshBeforeFullDetailDoesNotStartLibraryCheck() async {
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    await settle()

    XCTAssertTrue(
      DetailPlaceholderURLProtocol.stub.requests().isEmpty, "完整详情应用前不应发起入库核对")
    XCTAssertNil(viewModel.inAppPlaybackTarget)
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder, "没有核对结论前只保留禁用占位")
  }

  /// 读不到媒体服务器配置时核对任务已经结束，首帧占位也必须结束。
  func testFailedLibraryCheckEndsPlayPlaceholder() async {
    DetailPlaceholderURLProtocol.stub.configure { $0.failsMediaServerConfig = true }
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    viewModel.applyFullDetail(movie(title: "占位电影"))

    let cleared = await waitUntil { !viewModel.showsPlayButtonPlaceholder }
    XCTAssertTrue(cleared, "核对失败后播放按钮应回到隐藏状态，不能一直显示加载中")
    XCTAssertNil(viewModel.inAppPlaybackTarget)
  }

  /// 详情最终加载失败时结束待定占位；已经确认的播放目标不受影响。
  func testDetailFailureEndsPendingPlaceholders() {
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"),
      libraryJumpSnapshot: plexSnapshot(confirmedByNavigation: false))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.detailLoadDidFail()

    XCTAssertFalse(viewModel.showsPlayButtonPlaceholder)
    XCTAssertEqual(viewModel.libraryJumpState, .unavailable, "加载态必须结束，按钮保留不可用态")
  }

  /// 完整详情缺身份：既没有播放条目也没有可核对的入库状态，占位必须结束。
  func testMissingIdentityEndsPlaceholders() async {
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "无身份"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"),
      libraryJumpSnapshot: plexSnapshot(confirmedByNavigation: false))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    viewModel.applyFullDetail(MediaInfo(title: "无身份", type: "电影"))
    await settle()

    XCTAssertFalse(viewModel.showsPlayButtonPlaceholder)
    XCTAssertEqual(viewModel.libraryJumpState, .unavailable)
  }

  /// 媒体类型不支持应用内播放：核对结束时收起播放占位。
  func testUnsupportedMediaTypeEndsPlayPlaceholder() async {
    let service = makeService()
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
    }
    let viewModel = MediaDetailViewModel(
      detail: MediaInfo(title: "纪录片", type: "纪录片"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "d1", server: "Emby"))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    viewModel.applyFullDetail(MediaInfo(tmdb_id: 1, source: "themoviedb", title: "纪录片", type: "纪录片"))

    let cleared = await waitUntil { !viewModel.showsPlayButtonPlaceholder }
    XCTAssertTrue(cleared)
    XCTAssertNil(viewModel.inAppPlaybackTarget)
  }

  /// 来源页详情失败但还在等 TMDB 目标：不能当成目标页失败，占位继续保留。
  func testAwaitingDetailTargetKeepsPlaceholdersWhenSourceDetailFails() {
    XCTAssertFalse(
      MediaDetailView.shouldEndPlaceholdersOnDetailFailure(
        isDetailFailed: true, isAwaitingDetailTarget: true))
    XCTAssertTrue(
      MediaDetailView.shouldEndPlaceholdersOnDetailFailure(
        isDetailFailed: true, isAwaitingDetailTarget: false))
    XCTAssertFalse(
      MediaDetailView.shouldEndPlaceholdersOnDetailFailure(
        isDetailFailed: false, isAwaitingDetailTarget: false))
  }

  // MARK: - 入库核对失败时保留已确认结果

  /// /exists 抛错不等于未入库：普通详情页已确认的跳转链接和剧集播放来源都要保留。
  func testExistsFailureKeepsConfirmedJumpAndEpisodeSource() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "tv1", server: "Emby")
      $0.playLinks["tv1"] = Self.embyPlayJSON(itemID: "tv1")
    }
    let service = makeService()
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "测试剧", type: "电视剧")
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)

    let ready = await waitUntil {
      viewModel.libraryJumpState == .ready && viewModel.episodePlayback?.libraryItem != nil
    }
    XCTAssertTrue(ready, "先要拿到一次确认结果")
    let confirmedURL = viewModel.libraryAppURL
    let confirmedSource = viewModel.episodePlayback
    XCTAssertEqual(viewModel.libraryJumpState, .ready)

    DetailPlaceholderURLProtocol.stub.configure { $0.existsStatus = 500 }
    let existsReads = DetailPlaceholderURLProtocol.stub.requests().filter {
      $0.path == "/api/v1/mediaserver/exists"
    }.count
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    let reread = await waitUntil {
      DetailPlaceholderURLProtocol.stub.requests().filter {
        $0.path == "/api/v1/mediaserver/exists"
      }.count > existsReads
    }
    XCTAssertTrue(reread)
    await settle()

    XCTAssertEqual(viewModel.libraryAppURL, confirmedURL)
    XCTAssertEqual(viewModel.libraryJumpState, .ready)
    XCTAssertEqual(viewModel.episodePlayback, confirmedSource)
  }

  /// 合法返回未入库：走原有的无结果分支，跳转收起、剧集播放来源退回「不在库」。
  func testNotInLibraryEndsJumpAndClearsEpisodeSource() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "tv1", server: "Emby")
      $0.playLinks["tv1"] = Self.embyPlayJSON(itemID: "tv1")
    }
    let service = makeService()
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "测试剧", type: "电视剧")
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    let ready = await waitUntil { viewModel.libraryJumpState == .ready }
    XCTAssertTrue(ready)

    DetailPlaceholderURLProtocol.stub.configure { $0.existsResponse = Self.existsJSON(itemID: nil) }
    let existsReads = DetailPlaceholderURLProtocol.stub.requests().filter {
      $0.path == "/api/v1/mediaserver/exists"
    }.count
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    _ = await waitUntil {
      DetailPlaceholderURLProtocol.stub.requests().filter {
        $0.path == "/api/v1/mediaserver/exists"
      }.count > existsReads
    }
    await settle()

    XCTAssertEqual(viewModel.libraryJumpState, .hidden)
    XCTAssertNil(viewModel.libraryAppURL)
    XCTAssertEqual(viewModel.episodePlayback?.libraryItem, nil)
  }

  // MARK: - 首页快照

  func testEmbySnapshotKeepsItemIDAndDeepLink() throws {
    let item = try decodeItem(
      #"{"item_id":"e1","title":"Emby 电影","type":"电影","link":"http://emby.local/web/index.html#!/item?id=e1&serverId=srv","server_id":"srv","server_type":"emby"}"#)
    let snapshot = try XCTUnwrap(
      HomeViewModel.libraryJumpSnapshot(
        for: item, server: "Emby", confirmedByNavigation: true))

    XCTAssertEqual(snapshot.itemID, "e1")
    XCTAssertEqual(snapshot.appLink?.absoluteString, "emby://items?serverId=srv&itemId=e1")
    XCTAssertTrue(snapshot.isConfirmedByNavigation)
    XCTAssertTrue(snapshot.matches(MediaServerItemRef(itemID: "e1", server: "Emby")))
    XCTAssertFalse(snapshot.matches(MediaServerItemRef(itemID: "e1", server: "Plex")))
  }

  func testPlexRawIDStaysOnJumpSide() throws {
    let item = try decodeItem(
      #"{"id":"raw-123","title":"Plex 电影","type":"电影","link":"https://plex.local/web/index.html#!/media/srv/com.plexapp.plugins.library","server_type":"plex"}"#)

    XCTAssertNil(
      HomeViewModel.inAppPlaybackItemID(
        item, server: "Plex", playableServers: ["Plex"],
        canRequestSuperUserEndpoints: true, backendVersion: "v3.2.6"),
      "Plex 的 raw_id 不能进入播放线索")

    let snapshot = try XCTUnwrap(
      HomeViewModel.libraryJumpSnapshot(
        for: item, server: "Plex", confirmedByNavigation: false))
    XCTAssertEqual(snapshot.itemID, "raw-123")
    XCTAssertEqual(snapshot.serverType, .plex)
    let parts = preplayParts(snapshot.appLink)
    XCTAssertEqual(parts.metadataKey, "/library/metadata/raw-123")
    XCTAssertEqual(parts.server, "srv")
    XCTAssertFalse(snapshot.isConfirmedByNavigation)
  }

  func testEmbyItemIDIsThePlaybackCandidate() throws {
    let item = try decodeItem(
      #"{"item_id":"e1","title":"Emby 电影","type":"电影","link":"http://emby.local/web/index.html#!/item?id=e1&serverId=srv","server_id":"srv","server_type":"emby"}"#)
    XCTAssertEqual(
      HomeViewModel.inAppPlaybackItemID(
        item, server: "Emby", playableServers: ["Emby"],
        canRequestSuperUserEndpoints: true, backendVersion: "v3.2.6"),
      "e1")
  }

  func testBarePlexHomeIsNotAnItemLink() throws {
    let item = try decodeItem(
      #"{"id":"raw-123","title":"Plex 电影","type":"电影","link":"https://plex.local/web/index.html","server_type":"plex"}"#)
    let snapshot = try XCTUnwrap(
      HomeViewModel.libraryJumpSnapshot(
        for: item, server: "Plex", confirmedByNavigation: false))
    XCTAssertNil(snapshot.appLink, "裸 plex:// 只打开 App 首页，不能当成条目深链")
  }

  /// 同名识别进来的 Emby 卡片：/exists 返回未入库时，跳转不能用自己的播放线索和快照
  /// 「对上」而发布原卡片链接。
  func testNameRecognizedEmbySnapshotDoesNotEnableLinkWhenNotInLibrary() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: nil)
    }
    let service = makeService()
    let snapshot = embySnapshot(confirmedByNavigation: false)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "同名电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "e1", server: "Emby"),
      libraryJumpSnapshot: snapshot)
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.applyFullDetail(movie(title: "同名电影"))
    await settle()

    XCTAssertEqual(viewModel.libraryJumpState, .unavailable)
    XCTAssertNil(viewModel.libraryAppURL)
    XCTAssertFalse(
      DetailPlaceholderURLProtocol.stub.requests().contains {
        $0.path.hasPrefix("/api/v1/mediaserver/play/")
      }, "没有入库条目时不应按卡片编号去查播放链接")
  }

  /// 同名识别的 Emby 卡片在 /exists 抛错时同样不能启用；播放侧仍可用合法播放线索核对，
  /// 且失败回退不向跳转侧发 /play 请求。
  func testNameRecognizedEmbyKeepsLinkUnavailableWhenExistsFails() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsStatus = 500
    }
    let service = makeService()
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "同名剧", type: "电视剧")
    let viewModel = MediaDetailViewModel(
      detail: detail,
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "tv1", server: "Emby"),
      libraryJumpSnapshot: LibraryJumpSnapshot(
        server: "Emby", serverType: .emby, itemID: "tv1", link: nil,
        serverID: "srv", rawID: nil,
        appLink: URL(string: "emby://items?serverId=srv&itemId=tv1"),
        isConfirmedByNavigation: false))
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.applyFullDetail(detail)

    let playbackChecked = await waitUntil {
      viewModel.episodePlayback?.libraryItem == MediaServerItemRef(itemID: "tv1", server: "Emby")
    }
    XCTAssertTrue(playbackChecked, "合法的首页播放线索应继续走原核对流程")
    XCTAssertEqual(viewModel.libraryJumpState, .unavailable)
    XCTAssertNil(viewModel.libraryAppURL)
    XCTAssertFalse(
      DetailPlaceholderURLProtocol.stub.requests().contains {
        $0.path.hasPrefix("/api/v1/mediaserver/play/")
      }, "失败回退的跳转侧不应发 /play 请求")
  }

  /// /play 只解析出 App 首页链接（裸 plex://）时不能发布为可点。
  func testPlexHomeOnlyPlayLinkNeverBecomesReady() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-123", server: "Plex")
      $0.playLinks["raw-123"] = Self.plexHomeOnlyPlayJSON(itemID: "raw-123")
    }
    let service = makeService()
    let snapshot = LibraryJumpSnapshot(
      server: "Plex", serverType: .plex, itemID: "raw-123", link: nil,
      serverID: nil, rawID: "raw-123", appLink: nil, isConfirmedByNavigation: false)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ended = await waitUntil { viewModel.libraryJumpState == .unavailable }
    XCTAssertTrue(ended)
    XCTAssertNil(viewModel.libraryAppURL, "裸 plex:// 只打开 App 首页，不能当成条目链接")
  }

  /// 入库查询失败时，导航时已确认的卡片深链保持可点，不被失败结果收掉。
  func testConfirmedSnapshotStaysReadyWhenExistsFails() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsStatus = 500
    }
    let service = makeService()
    let snapshot = LibraryJumpSnapshot(
      server: "Emby", serverType: .emby, itemID: "m1", link: nil,
      serverID: "srv", rawID: nil,
      appLink: URL(string: "emby://items?serverId=srv&itemId=m1"),
      isConfirmedByNavigation: true)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"),
      libraryJumpSnapshot: snapshot)
    XCTAssertEqual(viewModel.libraryJumpState, .ready)

    viewModel.applyFullDetail(movie(title: "占位电影"))
    await settle()

    XCTAssertEqual(viewModel.libraryJumpState, .ready)
    XCTAssertEqual(viewModel.libraryAppURL, snapshot.appLink)
  }

  /// /exists 返回另一台服务器的条目、而那台又不支持跳转时，导航时确认过的卡片链接不能被收掉。
  func testConfirmedSnapshotSurvivesUnsupportedOtherServer() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyAndJellyfinServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "j1", server: "Jellyfin")
    }
    let service = makeService()
    let snapshot = embySnapshot(confirmedByNavigation: true)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "占位电影"))
    await settle()

    XCTAssertEqual(viewModel.libraryJumpState, .ready)
    XCTAssertEqual(viewModel.libraryAppURL, snapshot.appLink)
  }

  /// /exists 返回另一台服务器的条目、取那份条目的链接又失败时，已确认的卡片链接同样保留。
  func testConfirmedSnapshotSurvivesFailedOtherServerLink() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.twoEmbyServersJSON
      $0.existsResponse = Self.existsJSON(itemID: "e2", server: "Emby2")
    }
    let service = makeService()
    let snapshot = embySnapshot(confirmedByNavigation: true)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "占位电影"))
    await settle()

    XCTAssertEqual(viewModel.libraryJumpState, .ready)
    XCTAssertEqual(viewModel.libraryAppURL, snapshot.appLink)
  }

  // MARK: - 跳转快照的确认

  /// 导航时已确认属于当前作品：首帧可点，不需要再查。
  func testConfirmedSnapshotShowsJumpReadyBeforeCheck() {
    let snapshot = plexSnapshot(confirmedByNavigation: true)
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    XCTAssertEqual(viewModel.libraryJumpState, .ready)
    XCTAssertEqual(viewModel.libraryAppURL, snapshot.appLink)
    XCTAssertTrue(DetailPlaceholderURLProtocol.stub.requests().isEmpty)
  }

  /// 同名识别进来的 Plex 卡片：条目和服务器对得上时可以直接复用精确的 preplay，
  /// 不再按条目编号逐台查 `/mediaserver/play`。
  func testMatchingPlexPreplayIsReusedWithoutPlayQuery() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-123", server: "Plex")
    }
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: plexSnapshot(confirmedByNavigation: false))

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ready = await waitUntil { viewModel.libraryJumpState == .ready }
    XCTAssertTrue(ready)
    XCTAssertEqual(viewModel.libraryAppURL, plexSnapshot(confirmedByNavigation: false).appLink)
    XCTAssertFalse(
      DetailPlaceholderURLProtocol.stub.requests().contains {
        $0.path.hasPrefix("/api/v1/mediaserver/play/")
      }, "快照对得上时不应再查 /mediaserver/play")
  }

  /// 快照和入库条目对不上（同名不同条目）：不能采用卡片链接，回到原有条目链接查询。
  func testMismatchedSnapshotFallsBackToItemLinkQuery() async {
    let snapshot = plexSnapshot(confirmedByNavigation: false)
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-999", server: "Plex")
      $0.playLinks["raw-999"] = Self.plexPlayJSON(itemID: "raw-999")
    }
    let service = makeService()
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ready = await waitUntil { viewModel.libraryJumpState == .ready }
    XCTAssertTrue(ready)
    XCTAssertNotEqual(viewModel.libraryAppURL, snapshot.appLink)
    XCTAssertTrue(
      viewModel.libraryAppURL?.absoluteString.contains("raw-999") == true,
      "应采用入库条目 raw-999 的查询结果")
    XCTAssertTrue(
      DetailPlaceholderURLProtocol.stub.requests().contains {
        $0.path == "/api/v1/mediaserver/play/raw-999"
      })
  }

  /// 卡片没有可用深链（裸 plex://）：继续走原有的条目链接查询，查到后才可点。
  func testPlexWithoutItemLinkWaitsForItemLinkQuery() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-123", server: "Plex")
      $0.playLinks["raw-123"] = Self.plexPlayJSON(itemID: "raw-123")
    }
    let service = makeService()
    let snapshot = LibraryJumpSnapshot(
      server: "Plex", serverType: .plex, itemID: "raw-123", link: nil,
      serverID: nil, rawID: "raw-123", appLink: nil, isConfirmedByNavigation: false)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ready = await waitUntil { viewModel.libraryJumpState == .ready }
    XCTAssertTrue(ready)
    let parts = preplayParts(viewModel.libraryAppURL)
    XCTAssertEqual(parts.metadataKey, "/library/metadata/raw-123")
    XCTAssertEqual(parts.server, "srv")
  }

  /// 条目链接查询失败：跳转占位结束为「不可用」，不能一直停在加载中。
  func testFailedItemLinkQueryEndsPendingJump() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-123", server: "Plex")
    }
    let service = makeService()
    let snapshot = LibraryJumpSnapshot(
      server: "Plex", serverType: .plex, itemID: "raw-123", link: nil,
      serverID: nil, rawID: "raw-123", appLink: nil, isConfirmedByNavigation: false)
    let viewModel = MediaDetailViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ended = await waitUntil { viewModel.libraryJumpState == .unavailable }
    XCTAssertTrue(ended, "取链接失败后必须结束加载态")
    XCTAssertNil(viewModel.libraryAppURL)
  }

  // MARK: - 辅助

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = Self.mpBase
    service.tokenForTesting = "mp-token"
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    services.append(service)
    return service
  }

  private func movie(title: String) -> MediaInfo {
    MediaInfo(tmdb_id: 1, source: "themoviedb", title: title, type: "电影")
  }

  private func embySnapshot(confirmedByNavigation: Bool) -> LibraryJumpSnapshot {
    LibraryJumpSnapshot(
      server: "Emby",
      serverType: .emby,
      itemID: "e1",
      link: nil,
      serverID: "srv",
      rawID: nil,
      appLink: URL(string: "emby://items?serverId=srv&itemId=e1"),
      isConfirmedByNavigation: confirmedByNavigation)
  }

  private func plexSnapshot(confirmedByNavigation: Bool) -> LibraryJumpSnapshot {
    LibraryJumpSnapshot(
      server: "Plex",
      serverType: .plex,
      itemID: "raw-123",
      link: nil,
      serverID: "srv",
      rawID: "raw-123",
      appLink: URL(
        string: "plex://preplay?metadataKey=%2Flibrary%2Fmetadata%2Fraw-123&server=srv"),
      isConfirmedByNavigation: confirmedByNavigation)
  }

  private func decodeItem(_ json: String) throws -> MediaServerPlayItem {
    try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(json.utf8))
  }

  private func preplayParts(_ url: URL?) -> (metadataKey: String?, server: String?) {
    guard let url = url,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return (nil, nil) }
    var query: [String: String] = [:]
    for item in components.queryItems ?? [] {
      query[item.name] = item.value
    }
    return (query["metadataKey"], query["server"])
  }

  private static let embyServerJSON =
    #"[{"name":"Emby","type":"emby","enabled":true,"config":{"host":"http://127.0.0.1:1","apikey":"key"}}]"#
  private static let embyAndJellyfinServerJSON =
    #"[{"name":"Emby","type":"emby","enabled":true,"config":{"host":"http://127.0.0.1:1","apikey":"key"}},{"name":"Jellyfin","type":"jellyfin","enabled":true,"config":{"host":"http://127.0.0.1:1","apikey":"key"}}]"#
  private static let twoEmbyServersJSON =
    #"[{"name":"Emby","type":"emby","enabled":true,"config":{"host":"http://127.0.0.1:1","apikey":"key"}},{"name":"Emby2","type":"emby","enabled":true,"config":{"host":"http://127.0.0.1:1","apikey":"key"}}]"#
  private static let plexServerJSON =
    #"[{"name":"Plex","type":"plex","enabled":true,"config":{"host":"http://127.0.0.1:1"}}]"#

  private static func existsJSON(itemID: String?, server: String? = nil) -> String {
    guard let itemID else {
      return #"{"success":true,"data":{"item":{}}}"#
    }
    return #"{"success":true,"data":{"item":{"id":"\#(itemID)","server":"\#(server ?? "")"}}}"#
  }

  private static func embyPlayJSON(itemID: String) -> String {
    #"{"url":"http://127.0.0.1:1/web/index.html#!/item?id=\#(itemID)&serverId=srv","item_id":"\#(itemID)","server_id":"srv"}"#
  }

  private static func plexHomeOnlyPlayJSON(itemID: String) -> String {
    #"{"url":"http://plex.local/web/index.html","item_id":"\#(itemID)","server_id":"srv"}"#
  }

  private static func plexPlayJSON(itemID: String) -> String {
    #"{"url":"http://plex.local/web/index.html#!/server/srv/details?key=%2Flibrary%2Fmetadata%2F\#(itemID)","item_id":"\#(itemID)","server_id":"srv"}"#
  }

  /// 设置变化经 `receive(on: DispatchQueue.main)` 和异步核对任务投递，这里让主队列和任务都跑完。
  private func settle() async {
    for _ in 0..<6 {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async { continuation.resume() }
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
  }

  private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
  }
}

private final class DetailPlaceholderStub: @unchecked Sendable {
  struct Scenario {
    var mediaServers = "[]"
    var failsMediaServerConfig = false
    var existsStatus = 200
    var existsResponse = #"{"success":true,"data":{"item":{}}}"#
    var playLinks: [String: String] = [:]
  }

  private let lock = NSLock()
  private var scenario = Scenario()
  private var recorded: [URL] = []

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    scenario = Scenario()
    recorded = []
  }

  func configure(_ change: (inout Scenario) -> Void) {
    lock.lock()
    defer { lock.unlock() }
    change(&scenario)
  }

  func record(_ url: URL) -> Scenario {
    lock.lock()
    defer { lock.unlock() }
    recorded.append(url)
    return scenario
  }

  func requests() -> [URL] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }
}

private final class DetailPlaceholderURLProtocol: URLProtocol {
  static let stub = DetailPlaceholderStub()
  static let mpHost = "mp.detail-placeholder.local"

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == mpHost
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let scenario = Self.stub.record(url)
    if url.path == "/api/v1/system/setting/MediaServers" {
      if scenario.failsMediaServerConfig {
        respond(statusCode: 500, body: #"{"detail":"MediaServers unavailable"}"#)
      } else {
        respond(statusCode: 200, body: #"{"value":\#(scenario.mediaServers)}"#)
      }
    } else if url.path == "/api/v1/mediaserver/exists" {
      respond(statusCode: scenario.existsStatus, body: scenario.existsResponse)
    } else if url.path.hasPrefix("/api/v1/mediaserver/play/") {
      let itemID = url.lastPathComponent
      if let body = scenario.playLinks[itemID] {
        respond(statusCode: 200, body: body)
      } else {
        respond(statusCode: 404, body: "{}")
      }
    } else {
      respond(statusCode: 404, body: "{}")
    }
  }

  override func stopLoading() {}

  private func respond(statusCode: Int, body: String) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: statusCode, httpVersion: nil,
        headerFields: ["Content-Type": "application/json"])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
