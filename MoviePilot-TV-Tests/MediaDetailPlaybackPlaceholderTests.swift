import Foundation
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaDetailPlaybackPlaceholderTests: XCTestCase {
  private static let mpBase = "https://mp.detail-placeholder.local"
  private var services: [APIService] = []
  private var viewModels: [MediaDetailViewModel] = []
  private var savedInAppPlayback: Any?

  override func setUp() async throws {
    try await super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailPlaceholderURLProtocol.self))
    DetailPlaceholderURLProtocol.stub.reset()
    // 详情页读真实的本机开关：固定为开，结束后还原。
    savedInAppPlayback = UserDefaults.standard.object(forKey: PlaybackPreferences.inAppPlaybackKey)
    UserDefaults.standard.set(true, forKey: PlaybackPreferences.inAppPlaybackKey)
  }

  override func tearDown() async throws {
    // 核对、相关内容等后台任务随页面出栈停止，不跑到下一个用例里。
    viewModels.forEach { $0.cancelForPop() }
    viewModels = []
    services = []
    APIService.removeURLProtocolForTesting(DetailPlaceholderURLProtocol.self)
    DetailPlaceholderURLProtocol.stub.reset()
    if let savedInAppPlayback {
      UserDefaults.standard.set(savedInAppPlayback, forKey: PlaybackPreferences.inAppPlaybackKey)
    } else {
      UserDefaults.standard.removeObject(forKey: PlaybackPreferences.inAppPlaybackKey)
    }
    try await super.tearDown()
  }

  func testHeaderPrefersPlayableTargetAndSkipsMissingActions() {
    for subscribe in [false, true] {
      for search in [false, true] {
        XCTAssertEqual(MediaDetailView.headerFocus(canPlay: true, canSubscribe: subscribe, canSearch: search), .play)
        XCTAssertEqual(MediaDetailView.headerFocus(canPlay: false, canSubscribe: subscribe, canSearch: search),
          subscribe ? .subscribe : (search ? .search : .otherInfo))
      }
    }
  }

  func testDetailHandsUntouchedFocusFromSubscriptionToLeadingPlayAfterConfirmation() async throws {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "m1", server: "Emby")
    }
    let service = makeService()
    var movie = movie(title: "播放优先")
    movie.libraryItemHint = MediaServerItemRef(itemID: "m1", server: "Emby")
    let entry = ImageNavigationEntry(route: .media(movie))
    let coordinator = ImageNavigationCoordinator(
      apiService: service, initialEntry: entry, startsInitialMediaLoad: false)
    coordinator.setStackForeground(true)
    let task = MediaPreloadTask(partialMedia: movie, apiService: service)
    task.fullDetail = movie
    task.isSubscribed = false
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: NavigationStack {
      MediaDetailContainerView(
        media: movie, preloadTask: task, routeID: entry.id, imageLifecycle: coordinator.lifecycle(for: entry))
    }
    .environmentObject(coordinator)
    .environmentObject(NotificationManager(manager: service.fixtureManager))
    .environmentObject(MediaActionHandler(apiService: service))
    .environmentObject(service)
    .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      coordinator.retire()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    func frame() -> CGRect? {
      guard let item = system.focusedItem else { return nil }
      if let view = item as? UIView { return view.convert(view.bounds, to: window) }
      var parent = item.parentFocusEnvironment
      while let current = parent, current.focusItemContainer == nil {
        parent = current.parentFocusEnvironment
      }
      return parent?.focusItemContainer?.coordinateSpace.convert(item.frame, to: window)
    }
    let entered = await waitUntil { frame().map { $0.minX > 170 && $0.midY > window.bounds.midY } == true }
    XCTAssertTrue(entered, "加载期间保留可聚焦的订阅按钮，实际焦点 \(String(describing: frame()))")
    let subscription = try XCTUnwrap(system.focusedItem)
    task.isDetailReady = true
    let transferred = await waitUntil {
      system.focusedItem !== subscription && frame().map { $0.minX < 140 && $0.midY > window.bounds.midY } == true
    }
    XCTAssertTrue(transferred, "确认可播后首焦点应在最左侧播放按钮，实际焦点 \(String(describing: frame()))")
    let play = try XCTUnwrap(system.focusedItem)
    task.isSubscribed = true
    try await Task.sleep(for: .milliseconds(420))
    XCTAssertTrue(system.focusedItem === play, "订阅状态更新不应重建播放按钮")
  }

  // MARK: - 播放占位

  /// 回前台刷新到新的后端版本时，完整详情还没应用，不能提前发起入库核对。
  func testSettingsRefreshBeforeFullDetailDoesNotStartLibraryCheck() async {
    let service = makeService()
    let viewModel = makeViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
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
    let viewModel = makeViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    viewModel.applyFullDetail(movie(title: "占位电影"))

    let cleared = await waitUntil { !viewModel.showsPlayButtonPlaceholder }
    XCTAssertTrue(cleared, "核对失败后播放按钮应回到隐藏状态，不能一直显示加载中")
    XCTAssertNil(viewModel.inAppPlaybackTarget)
    XCTAssertTrue(
      DetailPlaceholderURLProtocol.stub.requests().contains {
        $0.path == "/api/v1/system/setting/MediaServers"
      }, "要确实走到读服务器配置这一步，而不是因为不提供播放直接收起")
  }

  /// 详情最终加载失败时结束待定占位；已经确认的播放目标不受影响。
  func testDetailFailureEndsPendingPlaceholders() {
    let service = makeService()
    let viewModel = makeViewModel(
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
    let viewModel = makeViewModel(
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
    let viewModel = makeViewModel(
      detail: MediaInfo(title: "纪录片", type: "纪录片"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "d1", server: "Emby"))
    XCTAssertFalse(viewModel.showsPlayButtonPlaceholder)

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
    let viewModel = makeViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)

    let ready = await waitUntil {
      viewModel.libraryJumpState.url != nil && viewModel.episodePlayback?.libraryItem != nil
    }
    XCTAssertTrue(ready, "先要拿到一次确认结果")
    let confirmedURL = viewModel.libraryAppURL
    let confirmedSource = viewModel.episodePlayback
    XCTAssertNotNil(viewModel.libraryJumpState.url)

    DetailPlaceholderURLProtocol.stub.configure { $0.existsStatus = 500 }
    let existsReads = DetailPlaceholderURLProtocol.stub.requests().filter {
      $0.path == "/api/v1/mediaserver/exists"
    }.count
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    let reread = await waitUntil {
      DetailPlaceholderURLProtocol.stub.requests().filter {
        $0.path == "/api/v1/mediaserver/exists"
      }.count > existsReads
    }
    XCTAssertTrue(reread)
    await settle()

    XCTAssertEqual(viewModel.libraryAppURL, confirmedURL)
    XCTAssertNotNil(viewModel.libraryJumpState.url)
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
    let viewModel = makeViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
    XCTAssertTrue(ready)

    DetailPlaceholderURLProtocol.stub.configure { $0.existsResponse = Self.existsJSON(itemID: nil) }
    let existsReads = DetailPlaceholderURLProtocol.stub.requests().filter {
      $0.path == "/api/v1/mediaserver/exists"
    }.count
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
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

  /// 重新核对时取播放地址临时失败（500）：没有得出结论，已经可点的链接保留。
  func testTransientPlayLinkFailureKeepsReadyLink() async throws {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "tv1", server: "Emby")
      $0.playLinks["tv1"] = Self.embyPlayJSON(itemID: "tv1")
    }
    let service = makeService()
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "测试剧", type: "电视剧")
    let viewModel = makeViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
    XCTAssertTrue(ready)
    let confirmedURL = try XCTUnwrap(viewModel.libraryAppURL)

    DetailPlaceholderURLProtocol.stub.configure { $0.playLinkStatus = 500 }
    let playReads = playLinkRequestCount()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    let reread = await waitUntil { self.playLinkRequestCount() > playReads }
    XCTAssertTrue(reread, "要确实重新取了一次播放地址")
    await settle()

    XCTAssertEqual(
      viewModel.libraryJumpState,
      .ready(confirmedURL, item: MediaServerItemRef(itemID: "tv1", server: "Emby")))
  }

  /// 重新核对时取播放地址回 `success:false`「未找到播放地址」：后端连不上媒体服务器时也这样回，
  /// 和条目确实不在分不开，按没有结论处理，已经可点的链接保留。
  func testPlayLinkNotFoundMessageKeepsReadyLink() async throws {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "tv1", server: "Emby")
      $0.playLinks["tv1"] = Self.embyPlayJSON(itemID: "tv1")
    }
    let service = makeService()
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "测试剧", type: "电视剧")
    let viewModel = makeViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
    XCTAssertTrue(ready)
    let confirmedURL = try XCTUnwrap(viewModel.libraryAppURL)

    DetailPlaceholderURLProtocol.stub.configure {
      $0.playLinks["tv1"] = #"{"success":false,"message":"未找到播放地址","data":null}"#
    }
    let playReads = playLinkRequestCount()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    let reread = await waitUntil { self.playLinkRequestCount() > playReads }
    XCTAssertTrue(reread, "要确实重新取了一次播放地址")
    await settle()

    XCTAssertEqual(
      viewModel.libraryJumpState,
      .ready(confirmedURL, item: MediaServerItemRef(itemID: "tv1", server: "Emby")))
  }

  /// 同一台服务器重新入库后条目编号变化。新条目的播放地址请求失败时，旧链接也必须收起。
  func testRequestFailureForAnotherItemDoesNotKeepOldLink() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "tv1", server: "Emby")
      $0.playLinks["tv1"] = Self.embyPlayJSON(itemID: "tv1")
    }
    let service = makeService()
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "测试剧", type: "电视剧")
    let viewModel = makeViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
    XCTAssertTrue(ready)
    XCTAssertEqual(viewModel.libraryJumpState.item, MediaServerItemRef(itemID: "tv1", server: "Emby"))

    DetailPlaceholderURLProtocol.stub.configure {
      $0.existsResponse = Self.existsJSON(itemID: "e2", server: "Emby")
      $0.playLinkStatus = 500
    }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    let hidden = await waitUntil { viewModel.libraryJumpState == .hidden }
    XCTAssertTrue(hidden)
    XCTAssertTrue(DetailPlaceholderURLProtocol.stub.requests().contains { $0.path == "/api/v1/mediaserver/play/e2" })

    XCTAssertNil(viewModel.libraryAppURL)
  }

  func testOpenDetailRechecksPlaybackLinkAcrossEditionsAtSameVersion() async throws {
    let service = makeService()
    let standard = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    let lite = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    service.settingsForTesting = lite
    let detail = movie(title: "电影")
    let model = makeViewModel(detail: detail, apiService: service)
    for (index, settings) in [lite, standard, lite].enumerated() {
      let id = "raw-\(index)"
      DetailPlaceholderURLProtocol.stub.configure {
        $0.mediaServers = Self.plexServerJSON
        $0.existsResponse = Self.existsJSON(itemID: id, server: "Plex")
        $0.playLinks[id] = Self.plexPlayJSON(itemID: id)
      }
      if index == 0 { model.applyFullDetail(detail) }
      else { service.settingsForTesting = settings }
      let ready = await waitUntil { self.preplayParts(model.libraryAppURL).metadataKey == "/library/metadata/\(id)" }
      XCTAssertTrue(ready)
      let link = try XCTUnwrap(DetailPlaceholderURLProtocol.stub.requests().last { $0.path.hasSuffix("/play/\(id)") })
      let query = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
      XCTAssertEqual(query, index == 1 ? [URLQueryItem(name: "server", value: "Plex")] : [])
    }
  }

  func testRestoredVersionDoesNotScopePlayLinkUntilStandardEditionIsKnown() async throws {
    var pending = makeService().session
    pending.backendVersion = BackendVersion("v3.4.0").pending
    let service = APIService.isolatedTestingInstance {
      APIService(state: pending, sessionConfiguration: $0, cookies: [],
        mediaStores: ServerMediaStores(), accountData: AccountDataStore())
    }
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v3.4.0")
    XCTAssertNil(service.loadedSettings)
    DetailPlaceholderURLProtocol.stub.configure { $0.playLinks["e2"] = Self.embyPlayJSON(itemID: "e2") }
    let lite = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    let standard = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    for (settings, scoped) in [(nil, false), (lite, false), (standard, true)] as [(GlobalSettings?, Bool)] {
      if let settings { service.settingsForTesting = settings }
      _ = try await service.fetchMediaServerPlayLink(itemID: "e2", server: "Emby")
      let url = try XCTUnwrap(DetailPlaceholderURLProtocol.stub.requests().last)
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      XCTAssertEqual(query, scoped ? [URLQueryItem(name: "server", value: "Emby")] : [])
    }
  }

  func testPlayLinkScopesItemIDToServerFrom340() async throws {
    let service = makeService()
    DetailPlaceholderURLProtocol.stub.configure { $0.playLinks["e2"] = Self.embyPlayJSON(itemID: "e2") }
    let name = "客厅 + & #?=100%"
    for (version, edition, scoped) in [
      ("v3.3.10", nil, false), ("v3.4.0", nil, true), ("v3.4.0", "lite", false),
      ("v3.4.0-1", "lite", false), ("v3.4.0-1", nil, true), ("dev", nil, false),
    ] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version, APP_EDITION: edition)
      let link = try await service.fetchMediaServerPlayLink(itemID: "e2", server: name)
      XCTAssertNotNil(link.appURL(serverType: .emby))
      let url = try XCTUnwrap(DetailPlaceholderURLProtocol.stub.requests().last)
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      XCTAssertEqual(query, scoped ? [URLQueryItem(name: "server", value: name)] : [])
    }
  }

  /// 配置名不能证明同号条目的归属。多台 Emby 启用时，未确认的卡片不能按条目号逐台查跳转链接。
  func testMultipleEmbyServersWithoutConnectedServerIDSkipPlayLinkLookup() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.twoEmbyServersJSON
      $0.existsResponse = Self.existsJSON(itemID: "e2", server: "Emby2")
      $0.playLinks["e2"] = Self.embyPlayJSON(itemID: "e2")
    }
    let detail = movie(title: "同名电影")
    let viewModel = makeViewModel(
      detail: detail, apiService: makeService(), libraryJumpSnapshot: embySnapshot(confirmedByNavigation: false))
    XCTAssertEqual(viewModel.libraryJumpState, .pending)
    viewModel.applyFullDetail(detail)
    let unavailable = await waitUntil { viewModel.libraryJumpState == .unavailable }
    XCTAssertTrue(unavailable)
    XCTAssertEqual(playLinkRequestCount(), 0)
    XCTAssertNil(viewModel.libraryAppURL)
  }

  /// 重新核对时播放地址正常返回、却只能打开 App 首页：这是确定的结论，按原语义收起。
  func testHomeOnlyPlayLinkOnRecheckHidesJump() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-123", server: "Plex")
      $0.playLinks["raw-123"] = Self.plexPlayJSON(itemID: "raw-123")
    }
    let service = makeService()
    let viewModel = makeViewModel(detail: movie(title: "Plex 电影"), apiService: service)
    viewModel.applyFullDetail(movie(title: "Plex 电影"))
    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
    XCTAssertTrue(ready)

    DetailPlaceholderURLProtocol.stub.configure {
      $0.playLinks["raw-123"] = Self.plexHomeOnlyPlayJSON(itemID: "raw-123")
    }
    let playReads = playLinkRequestCount()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    let reread = await waitUntil { self.playLinkRequestCount() > playReads }
    XCTAssertTrue(reread)
    await settle()

    XCTAssertEqual(viewModel.libraryJumpState, .hidden)
  }

  // MARK: - 首页快照

  func testEmbySnapshotKeepsItemIDAndDeepLink() throws {
    let item = try decodeItem(
      #"{"item_id":"e1","title":"Emby 电影","type":"电影","link":"http://emby.local/web/index.html#!/item?id=e1&serverId=srv","server_id":"srv","server_type":"emby"}"#)
    let snapshot = try XCTUnwrap(
      HomeViewModel(apiService: makeService()).libraryJumpSnapshot(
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
        canRequestSuperUserEndpoints: true, backendVersion: BackendVersion("v3.2.6")),
      "Plex 的 raw_id 不能进入播放线索")

    let snapshot = try XCTUnwrap(
      HomeViewModel(apiService: makeService()).libraryJumpSnapshot(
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
        canRequestSuperUserEndpoints: true, backendVersion: BackendVersion("v3.2.6")),
      "e1")
  }

  func testBarePlexHomeIsNotAnItemLink() throws {
    let item = try decodeItem(
      #"{"id":"raw-123","title":"Plex 电影","type":"电影","link":"https://plex.local/web/index.html","server_type":"plex"}"#)
    let snapshot = try XCTUnwrap(
      HomeViewModel(apiService: makeService()).libraryJumpSnapshot(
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
    let viewModel = makeViewModel(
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
    let viewModel = makeViewModel(
      detail: detail,
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "tv1", server: "Emby"),
      libraryJumpSnapshot: LibraryJumpSnapshot(
        server: "Emby", serverType: .emby, itemID: "tv1",
        appLink: URL(string: "emby://items?serverId=srv&itemId=tv1"),
        isConfirmedByNavigation: false))
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.applyFullDetail(detail)

    let playbackChecked = await waitUntil {
      guard let item = viewModel.episodePlayback?.libraryItem, case .server = item.origin else { return false }
      return item.itemID == "tv1" && item.server == "Emby"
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
      server: "Plex", serverType: .plex, itemID: "raw-123", appLink: nil, isConfirmedByNavigation: false)
    let viewModel = makeViewModel(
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
      server: "Emby", serverType: .emby, itemID: "m1",
      appLink: URL(string: "emby://items?serverId=srv&itemId=m1"),
      isConfirmedByNavigation: true)
    let viewModel = makeViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "m1", server: "Emby"),
      libraryJumpSnapshot: snapshot)
    XCTAssertNotNil(viewModel.libraryJumpState.url)

    viewModel.applyFullDetail(movie(title: "占位电影"))
    await settle()

    XCTAssertNotNil(viewModel.libraryJumpState.url)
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
    let viewModel = makeViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "占位电影"))
    await settle()

    XCTAssertNotNil(viewModel.libraryJumpState.url)
    XCTAssertEqual(viewModel.libraryAppURL, snapshot.appLink)
  }

  /// /exists 返回另一台服务器的条目、取那份条目的链接又失败时，已确认的卡片链接同样保留。
  func testConfirmedSnapshotSurvivesFailedOtherServerLink() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.plexServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "raw-123", server: "Plex")
      $0.playLinkStatus = 500
    }
    let service = makeService()
    let snapshot = embySnapshot(confirmedByNavigation: true)
    let viewModel = makeViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "占位电影"))
    let requested = await waitUntil {
      DetailPlaceholderURLProtocol.stub.requests().contains { $0.path == "/api/v1/mediaserver/play/raw-123" }
    }
    XCTAssertTrue(requested)
    await settle()

    XCTAssertNotNil(viewModel.libraryJumpState.url)
    XCTAssertEqual(viewModel.libraryAppURL, snapshot.appLink)
  }

  // MARK: - 跳转快照的确认

  /// 导航时已确认属于当前作品：首帧可点，不需要再查。
  func testConfirmedSnapshotShowsJumpReadyBeforeCheck() {
    let snapshot = plexSnapshot(confirmedByNavigation: true)
    let service = makeService()
    let viewModel = makeViewModel(
      detail: movie(title: "占位电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    XCTAssertNotNil(viewModel.libraryJumpState.url)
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
    let viewModel = makeViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: plexSnapshot(confirmedByNavigation: false))

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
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
    let viewModel = makeViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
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
      server: "Plex", serverType: .plex, itemID: "raw-123", appLink: nil, isConfirmedByNavigation: false)
    let viewModel = makeViewModel(
      detail: movie(title: "Plex 电影"),
      apiService: service,
      libraryJumpSnapshot: snapshot)
    XCTAssertEqual(viewModel.libraryJumpState, .pending)

    viewModel.applyFullDetail(movie(title: "Plex 电影"))

    let ready = await waitUntil { viewModel.libraryJumpState.url != nil }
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
      server: "Plex", serverType: .plex, itemID: "raw-123", appLink: nil, isConfirmedByNavigation: false)
    let viewModel = makeViewModel(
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

  private func playLinkRequestCount() -> Int {
    DetailPlaceholderURLProtocol.stub.requests().filter {
      $0.path.hasPrefix("/api/v1/mediaserver/play/")
    }.count
  }

  private func makeViewModel(
    detail: MediaInfo,
    apiService: APIService,
    libraryItemHint: MediaServerItemRef? = nil,
    libraryJumpSnapshot: LibraryJumpSnapshot? = nil
  ) -> MediaDetailViewModel {
    let viewModel = MediaDetailViewModel(
      detail: detail, apiService: apiService,
      libraryItemHint: libraryItemHint, libraryJumpSnapshot: libraryJumpSnapshot)
    viewModels.append(viewModel)
    return viewModel
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = Self.mpBase
    service.tokenForTesting = "mp-token"
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    // 媒体服务器请求走本地替身（一律连不上），不向本机端口发起真实连接；也不直连 TMDB。
    service.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(
        apiService: $0, mediaServerSession: DetailPlaceholderOfflineMediaServerURLProtocol.session,
        isEnabledInSettings: { true }, tmdbDirectory: DetailPlaceholderOfflineTmdbDirectory())
    }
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
      appLink: URL(string: "emby://items?serverId=srv&itemId=e1"),
      isConfirmedByNavigation: confirmedByNavigation)
  }

  private func plexSnapshot(confirmedByNavigation: Bool) -> LibraryJumpSnapshot {
    LibraryJumpSnapshot(
      server: "Plex",
      serverType: .plex,
      itemID: "raw-123",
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
    var playLinkStatus = 200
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
      if scenario.playLinkStatus != 200 {
        respond(statusCode: scenario.playLinkStatus, body: #"{"detail":"play unavailable"}"#)
      } else if let body = scenario.playLinks[itemID] {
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

/// 媒体服务器一律连不上：详情页核对走到连媒体服务器这一步时，不发起真实连接。
private final class DetailPlaceholderOfflineMediaServerURLProtocol: URLProtocol {
  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DetailPlaceholderOfflineMediaServerURLProtocol.self]
    return URLSession(configuration: configuration)
  }()

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
  }

  override func stopLoading() {}
}

/// 测试不直接请求 TMDB。
private struct DetailPlaceholderOfflineTmdbDirectory: TmdbEpisodeDirectory {
  func findEpisodes(source: String, value: String, access: TmdbAccess?, deadline: ContinuousClock.Instant?)
    async throws -> [TmdbFoundEpisode]
  {
    throw TmdbDirectError.unreachable
  }

  func seasonEpisodes(
    tvID: Int, season: Int, language: String, access: TmdbAccess?, deadline: ContinuousClock.Instant?
  ) async throws -> [TmdbEpisode] {
    throw TmdbDirectError.unreachable
  }

  func originalLanguage(tvID: Int, access: TmdbAccess?, deadline: ContinuousClock.Instant?) async throws -> String? {
    throw TmdbDirectError.unreachable
  }
}
