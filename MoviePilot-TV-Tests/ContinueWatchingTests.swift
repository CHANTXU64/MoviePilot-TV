import Combine
import XCTest

@testable import MoviePilot_TV

/// 媒体库页「继续观看」的角标派生与进度解码。
@MainActor
final class ContinueWatchingDisplayTests: XCTestCase {
  func testProgressOnlyDrawsForPositiveFinitePercent() {
    XCTAssertNil(ContinueWatchingDisplay.progress(percent: nil))
    XCTAssertNil(ContinueWatchingDisplay.progress(percent: 0))
    XCTAssertNil(ContinueWatchingDisplay.progress(percent: -3))
    XCTAssertNil(ContinueWatchingDisplay.progress(percent: .nan))
    XCTAssertNil(ContinueWatchingDisplay.progress(percent: .infinity))
    XCTAssertEqual(ContinueWatchingDisplay.progress(percent: 45.5) ?? -1, 0.455, accuracy: 0.0001)
    XCTAssertEqual(ContinueWatchingDisplay.progress(percent: 100), 1)
    XCTAssertEqual(ContinueWatchingDisplay.progress(percent: 150), 1, "后端异常值不撑破进度条")
  }

  /// 聚焦时剧照向下长出，标题必须跟着下移让开（同 MediaCard）。间距取大了这个偏移会算成 0，
  /// 标题就钉在原地不动——这正是间距沿用单集卡 18pt 时出现的问题。
  func testFocusedTitleMovesDownWithTheEnlargedStill() {
    let offset = PosterCardFocus.focusedTextOffset(
      forImageSize: ContinueWatchingCard.stillSize, stackSpacing: ContinueWatchingCard.titleSpacing)
    XCTAssertGreaterThan(offset, 0, "聚焦时标题要跟着剧照下移")
    XCTAssertEqual(
      offset,
      PosterCardFocus.focusedVerticalGrowth(forImageSize: ContinueWatchingCard.stillSize) - 5,
      accuracy: 0.001, "聚焦后标题与放大后的剧照底边留 5pt，同 MediaCard")
  }

  func testEpisodeTextCoversEachServerSubtitleFormat() {
    // Emby、Jellyfin、极空间等：「S2:5 - 集名」
    XCTAssertEqual(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "S2:5 - 集名"), "第 2 季第 5 集")
    // Plex：「S2:E5 - 集名」
    XCTAssertEqual(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "S2:E5 - 集名"), "第 2 季第 5 集")
    XCTAssertEqual(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "S0:1 - 花絮"), "特别篇第 1 集")
    XCTAssertEqual(
      ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "  s10:e12 - 集名  "), "第 10 季第 12 集")
    XCTAssertEqual(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "S1:2"), "第 1 季第 2 集")
  }

  func testEpisodeTextAbsentWhenNumbersMissingOrNotSeries() {
    // 服务器没给季号集号时，后端拼出来的是「SNone:None」
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "SNone:None - 集名"))
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "S2:None - 集名"))
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: nil))
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "   "))
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: "电视剧", subtitle: "2024"))
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: "电影", subtitle: "S2:5 - 集名"))
    XCTAssertNil(ContinueWatchingDisplay.episodeText(type: nil, subtitle: "S2:5 - 集名"))
  }

  func testOnlyMovieSubtitleIsUsedAsYear() {
    let movie = ContinueWatchingDisplay.mediaInfo(title: "某片", type: "电影", subtitle: "2024")
    XCTAssertEqual(movie.year, "2024")
    let episode = ContinueWatchingDisplay.mediaInfo(title: "某剧", type: "电视剧", subtitle: "S2:5 - 集名")
    XCTAssertEqual(episode.title, "某剧")
    XCTAssertNil(episode.year, "剧集副标题是季集和集名，不能当年份送去识别")
    // 绿联的剧集副标题是剧名，同样不当年份。
    XCTAssertNil(ContinueWatchingDisplay.mediaInfo(title: "某剧", type: "电视剧", subtitle: "某剧").year)
  }

  /// 飞牛和绿联的电影副标题是「电影」「视频」这类类型名，不是年份；当年份传会让严格匹配落空，
  /// 退回识别时还会把类型名拼进查询串。
  func testNonYearMovieSubtitleIsNotSentAsYear() {
    for subtitle in ["电影", "视频", "剧集", nil, "  ", "2024-01-01", "tt1234567"] {
      XCTAssertNil(
        ContinueWatchingDisplay.mediaInfo(title: "某片", type: "电影", subtitle: subtitle).year,
        subtitle ?? "nil")
    }
    XCTAssertEqual(ContinueWatchingDisplay.mediaInfo(title: "某片", type: "电影", subtitle: " 1998 ").year, "1998")
  }

  func testPercentDecodesWithoutBreakingSparseBatch() throws {
    let items = try JSONDecoder().decode(
      [MediaServerPlayItem].self,
      from: Data(
        """
        [
          {"id":"full","title":"某剧","type":"电视剧","subtitle":"S2:5 - 集名","percent":45.5,
           "item_id":"e1","server_type":"emby"},
          {"id":"null","title":"某片","percent":null},
          {"id":"missing","title":"另一片"},
          {"id":"bad","title":"坏值","percent":"45"}
        ]
        """.utf8))

    XCTAssertEqual(items.count, 4, "个别条目给不出进度数字时不拖垮整批")
    XCTAssertEqual(items[0].percent, 45.5)
    XCTAssertNil(items[1].percent)
    XCTAssertNil(items[2].percent)
    XCTAssertNil(items[3].percent)
    // 「最近添加」没有 percent 键，照常解码。
    XCTAssertEqual(items[2].title, "另一片")
  }
}

/// 「继续观看」行按服务器加载、快照保留和按下目标。走真实 `refreshData()` 入口。
@MainActor
final class HomeContinueWatchingRowTests: XCTestCase {
  private var persistedSelectionKey: String?
  private var latestSelectionKey: String?

  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(HomeContinueWatchingURLProtocol.self))
    HomeContinueWatchingURLProtocol.stub.reset()
    UserDefaults.standard.removeObject(forKey: PlaybackPreferences.inAppPlaybackKey)
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(HomeContinueWatchingURLProtocol.self)
    HomeContinueWatchingURLProtocol.stub.reset()
    UserDefaults.standard.removeObject(forKey: PlaybackPreferences.inAppPlaybackKey)
    if let latestSelectionKey { UserDefaults.standard.removeObject(forKey: latestSelectionKey) }
    if let persistedSelectionKey {
      UserDefaults.standard.removeObject(forKey: persistedSelectionKey)
    }
    super.tearDown()
  }

  private func makeService(backendVersion: String = "v3.2.6", admin: Bool = true, discovery: Bool = true) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://home-continue-watching-tests.local"
    service.tokenForTesting = "cw-token"
    service.currentUserForTesting = Token(
      access_token: "cw-token",
      token_type: "bearer",
      super_user: FlexibleBool(admin),
      permissions: [
        UserPermissionKey.discovery.rawValue: discovery,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: true,
      ],
      user_id: 7,
      user_name: "cw-admin",
      avatar: nil
    )
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion)
    service.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(apiService: $0, mediaServerSession: HomeContinueWatchingURLProtocol.session)
    }
    service.accountData.setData(nil, for: .libraryRecognitionHistory)
    latestSelectionKey = service.profileKey.map { "home.latestMedia.selectedServer.v2_\($0)" }
    persistedSelectionKey = service.profileKey.map { "home.continueWatching.selectedServer.v1_\($0)" }
    if let latestSelectionKey { UserDefaults.standard.removeObject(forKey: latestSelectionKey) }
    if let persistedSelectionKey {
      UserDefaults.standard.removeObject(forKey: persistedSelectionKey)
    }
    return service
  }

  private func switchAccount(from service: APIService) {
    let persistence = APIServicePersistenceSnapshot.capture()
    defer { persistence.restore() }
    // 同一用户只换 token 会保留页面，切换用户编号才会让旧客户端失效。
    let other = Token(
      access_token: "another-token", token_type: "bearer",
      super_user: service.currentUser?.super_user, permissions: service.currentUser?.permissions,
      user_id: 8, user_name: "cw-other", avatar: nil)
    service.fixtureManager.replaceSession(
      baseURL: service.baseURL, token: other.access_token, currentUser: other,
      username: other.user_name, password: nil, persist: false)
    XCTAssertFalse(service.isValid)
  }

  func testMissingServersOnlyChangeDisplayUntilTheListRecovers() async throws {
    let service = makeService()
    let latestKey = try XCTUnwrap(latestSelectionKey)
    let continueKey = try XCTUnwrap(persistedSelectionKey)
    let model = HomeViewModel(apiService: service)
    await model.refreshData()
    model.selectedLatestMediaServer = "jellyfin"
    model.selectedContinueWatchingServer = "jellyfin"
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setServersBody(HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    await model.refreshData()
    XCTAssertEqual(model.selectedLatestMediaServer, "emby")
    XCTAssertEqual(model.selectedContinueWatchingServer, "emby")
    XCTAssertEqual(UserDefaults.standard.string(forKey: latestKey), "jellyfin")
    XCTAssertEqual(UserDefaults.standard.string(forKey: continueKey), "jellyfin")
    stub.setServersBody(HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: true))
    await model.refreshData()
    XCTAssertEqual(model.selectedLatestMediaServer, "jellyfin")
    XCTAssertEqual(model.selectedContinueWatchingServer, "jellyfin")
  }

  func testOnlyDiscsWatchedWithinAWeekLeadContinueWatching() throws {
    let now = Date()
    func disc(_ id: String, daysAgo: Double?) throws -> MediaServerPlayItem {
      let media = MediaInfo(tmdb_id: 42, title: "电影", type: "电影")
      let inventory = DiscInventory(work: try XCTUnwrap(DiscWork(media)), entries: [], partial: false)
      return MediaServerPlayItem(disc: DiscHomeCard(id: id, title: "电影", label: "蓝光原盘", media: media,
        inventory: inventory, episode: nil, watchedAt: daysAgo.map { now.addingTimeInterval(-$0 * 24 * 3600) }), percent: 10)
    }
    let remote = try [disc("remote1", daysAgo: nil), disc("remote2", daysAgo: nil)]
    func order(_ discs: [MediaServerPlayItem]) -> [String] {
      HomeViewModel.merging(discs, into: remote, now: now).map(\.id)
    }
    XCTAssertEqual(order(try [disc("a", daysAgo: 1), disc("b", daysAgo: 2)]), ["a", "remote1", "remote2", "b"])
    XCTAssertEqual(order(try [disc("a", daysAgo: 8), disc("b", daysAgo: 9)]), ["remote1", "remote2", "a", "b"],
      "很久没看的盘不占第一个位置")
    XCTAssertEqual(order(try [disc("a", daysAgo: nil)]), ["remote1", "remote2", "a"])
    XCTAssertEqual(order([]), ["remote1", "remote2"])
  }

  func testRowReadsPlayingEndpointPerServerAndSwitchesSelection() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)

    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatchingServers, ["emby", "jellyfin"])
    XCTAssertEqual(viewModel.selectedContinueWatchingServer, "emby")
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)

    let playingRequests = HomeContinueWatchingURLProtocol.stub.requestQueries().filter {
      $0.path == "/api/v1/mediaserver/playing"
    }
    XCTAssertEqual(Set(playingRequests.map { $0.server }), ["emby", "jellyfin"])
    XCTAssertTrue(playingRequests.allSatisfy { $0.count == "20" })

    viewModel.selectedContinueWatchingServer = "jellyfin"
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某片"])
  }

  func testServerFailureKeepsPreviousSnapshotAndOnlyFlagsThisRow() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])

    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .httpStatus500)
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"], "失败服务器保留上一轮卡片")
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
    XCTAssertFalse(viewModel.latestLoadFailed, "另一行读成功，不跟着报失败")
    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .read("服务器暂时不可用，请稍后再试"), "服务器出错按普通失败提示，可以重试")
    XCTAssertNil(viewModel.latestSelectedFailure)
  }

  private static let bindingInvalidDetail = "媒体服务器账号绑定已失效，请重新绑定"

  /// MoviePilot v3.3.0 起，绑定失效时 `/mediaserver/playing` 回 403。行里要说清楚是绑定失效（重试没用），
  /// 而且只算在那台服务器上：切到正常的服务器不带提示。
  func testBindingInvalidForbiddenIsReportedOnlyForThatServer() async throws {
    let service = makeService(backendVersion: "v3.3.2")
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .forbidden(Self.bindingInvalidDetail))

    await viewModel.refreshData()

    XCTAssertEqual(viewModel.selectedContinueWatchingServer, "emby")
    XCTAssertTrue(viewModel.continueWatching.isEmpty)
    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .bindingInvalid)
    XCTAssertEqual(viewModel.continueWatchingFailures, ["emby": .bindingInvalid])
    XCTAssertNil(viewModel.latestSelectedFailure, "「最近添加」不受影响")

    viewModel.selectedContinueWatchingServer = "jellyfin"
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某片"])
    XCTAssertNil(viewModel.continueWatchingSelectedFailure, "正常的服务器不带失败提示")
  }

  /// 反代、WAF 等其他 403 不能叫用户去重新绑定。
  func testOtherForbiddenIsNotTreatedAsBindingInvalid() async throws {
    let service = makeService(backendVersion: "v3.3.2")
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .forbidden("Forbidden"))

    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .other)
  }

  /// 绑定失效提示要同时满足版本门禁和文案匹配：v3.3.0 起这个端点才会这样回，已解析的更低版本仍走普通提示。
  func testBindingInvalidHintIsVersionGated() {
    let forbidden = APIError.confirmedForbidden(statusCode: 403, message: Self.bindingInvalidDetail)
    let cases: [(version: String?, expected: HomeViewModel.RowFailure)] = [
      ("v3.3.0", .bindingInvalid),
      ("v3.3.2", .bindingInvalid),
      ("v3.4.0", .bindingInvalid),
      ("v3.2.16", .other),
      ("v3.2.18", .other),
      (nil, .other),
      ("custom-build", .other),
    ]
    XCTAssertEqual(HomeViewModel.rowFailure(for: forbidden, version: BackendVersion("v3.3.0").pending), .other)
    for entry in cases {
      XCTAssertEqual(
        HomeViewModel.rowFailure(for: forbidden, version: BackendVersion(entry.version)), entry.expected,
        "版本 \(entry.version ?? "未知")")
    }
  }

  /// 门禁要真的接进读取链路：同样的 403 文案，已解析的旧版本只给普通失败提示。
  func testBindingInvalidHintFallsBackOnOlderBackend() async throws {
    let service = makeService(backendVersion: "v3.2.18")
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .forbidden(Self.bindingInvalidDetail))

    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .other)
  }

  /// 取消不改提示；重新绑定后读成功，提示消失。
  func testBindingFailureKeptOnCancellationAndClearedBySuccess() async throws {
    let service = makeService(backendVersion: "v3.3.2")
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .forbidden(Self.bindingInvalidDetail))
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .bindingInvalid)

    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .cancelled)
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .bindingInvalid, "取消不算结果")

    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .success)
    await viewModel.refreshData()
    XCTAssertNil(viewModel.continueWatchingSelectedFailure)
    XCTAssertTrue(viewModel.continueWatchingFailures.isEmpty)
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])
  }

  /// 首轮读服务器配置失败：这一行没有服务器、不显示，也就没有「重试」。轮询读回配置时要补读这一行，
  /// 不能只恢复「最近添加」。
  func testPollingRecoversRowAfterFirstConfigFailure() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setConfigFails(true)
    await viewModel.loadData()
    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty)
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)

    HomeContinueWatchingURLProtocol.stub.setConfigFails(false)
    await viewModel.refreshData(includeContinueWatching: false)

    XCTAssertEqual(viewModel.latestMediaServers, ["emby", "jellyfin"])
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby", "jellyfin"], "轮询读回配置时补读「继续观看」")
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)
  }

  /// 首轮读服务器配置失败后，轮询读回空配置（所有服务器停用）：两行的失败态都要清除，
  /// 不能因为启用列表前后都是空数组就跳过补读、让页面一直停在「加载失败，请重试」。
  func testPollingClearsFailureWhenConfigRecoversEmpty() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setConfigFails(true)
    await viewModel.loadData()
    XCTAssertTrue(viewModel.latestLoadFailed)
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty)

    let playingBefore = requestCount(path: "/api/v1/mediaserver/playing")
    HomeContinueWatchingURLProtocol.stub.setConfigFails(false)
    HomeContinueWatchingURLProtocol.stub.setServersBody(#"{"value":[]}"#)
    await viewModel.refreshData(includeContinueWatching: false)

    XCTAssertTrue(viewModel.latestMediaServers.isEmpty)
    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty)
    XCTAssertFalse(viewModel.latestLoadFailed)
    XCTAssertFalse(viewModel.continueWatchingLoadFailed, "配置恢复为空列表后应清除全页失败态")
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/playing"), playingBefore, "没有启用服务器时不请求 playing")
  }

  /// 先成功读到空配置、之后一次配置请求失败：轮询读回空列表后，两行的失败态都要清除，
  /// 不能因为启用列表前后都是空数组就跳过补读、让页面一直停在「加载失败，请重试」。
  func testPollingClearsFailureAfterEmptyConfigWasReadBefore() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setServersBody(#"{"value":[]}"#)
    await viewModel.loadData()
    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty)
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)

    HomeContinueWatchingURLProtocol.stub.setConfigFails(true)
    await viewModel.refreshData()
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
    XCTAssertTrue(viewModel.latestLoadFailed)

    let playingBefore = requestCount(path: "/api/v1/mediaserver/playing")
    HomeContinueWatchingURLProtocol.stub.setConfigFails(false)
    await viewModel.refreshData(includeContinueWatching: false)

    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty)
    XCTAssertFalse(viewModel.continueWatchingLoadFailed, "配置恢复为空列表后应清除这一行的失败态")
    XCTAssertFalse(viewModel.latestLoadFailed)
    XCTAssertEqual(
      requestCount(path: "/api/v1/mediaserver/playing"), playingBefore, "没有启用服务器时补读也不请求 playing")
  }

  /// 配置读取失败会把已显示的每台服务器都标成普通失败；轮询读回同一份配置后补读一次，
  /// 让行头的「刷新失败」自动消失，恢复后不再每轮重读。
  func testPollingReReadsRowAfterConfigFailure() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    XCTAssertNil(viewModel.continueWatchingSelectedFailure)

    HomeContinueWatchingURLProtocol.stub.setConfigFails(true)
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .read("服务器暂时不可用，请稍后再试"))

    HomeContinueWatchingURLProtocol.stub.setConfigFails(false)
    await viewModel.refreshData(includeContinueWatching: false)
    XCTAssertNil(viewModel.continueWatchingSelectedFailure, "轮询读到配置后补读这一行")

    let playingAfterRecovery = requestCount(path: "/api/v1/mediaserver/playing")
    await viewModel.refreshData(includeContinueWatching: false)
    XCTAssertEqual(
      requestCount(path: "/api/v1/mediaserver/playing"), playingAfterRecovery, "失败态清掉后轮询不再重读这一行")
  }

  /// 上一轮报了绑定失效，用户在网页重绑后点重试但这次配置读取失败：
  /// 本轮没到服务器核对，应按配置读取失败提示，不再继续显示旧的绑定失效。
  func testConfigFailureAfterBindingInvalidReplacesWithReadFailure() async throws {
    let service = makeService(backendVersion: "v3.3.2")
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .forbidden(Self.bindingInvalidDetail))
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .bindingInvalid)

    HomeContinueWatchingURLProtocol.stub.setConfigFails(true)
    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatchingSelectedFailure, .read("服务器暂时不可用，请稍后再试"))
    XCTAssertEqual(viewModel.continueWatchingFailures, ["emby": .read("服务器暂时不可用，请稍后再试"), "jellyfin": .read("服务器暂时不可用，请稍后再试")])
  }

  /// 多台服务器里一台失败或恢复、另一台被取消时，`continueWatchingLoadFailed` 与 `continueWatchingFailures` 保持一致。
  func testPartialCancellationKeepsLoadFailedAlignedWithFailures() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)

    // 正常 -> emby 失败、jellyfin 取消：行级标记与按服务器字典同步置位。
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .httpStatus500)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "jellyfin", .cancelled)
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatchingFailures, ["emby": .read("服务器暂时不可用，请稍后再试")])
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)

    // emby 恢复成功、jellyfin 仍被取消：已无失败服务器，行级标记一并清除。
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .success)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "jellyfin", .cancelled)
    await viewModel.refreshData()
    XCTAssertTrue(viewModel.continueWatchingFailures.isEmpty)
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)
  }

  /// 停用的服务器从选择器里移除，它的失败记录一起移除。
  func testDisabledServerFailureIsDropped() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "jellyfin", .networkError)
    await viewModel.refreshData()
    XCTAssertEqual(viewModel.continueWatchingFailures, ["jellyfin": .read("网络连接不可用，请检查网络")])

    HomeContinueWatchingURLProtocol.stub.setServersBody(
      HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"])
    XCTAssertTrue(viewModel.continueWatchingFailures.isEmpty)
  }

  func testSuccessEmptyClearsOnlyThatServer() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .successEmpty)
    await viewModel.refreshData()

    XCTAssertTrue(viewModel.continueWatching.isEmpty, "成功空响应才清空该服务器")
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)
    viewModel.selectedContinueWatchingServer = "jellyfin"
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某片"])
  }

  func testCancellationKeepsSnapshotAndDoesNotFlagFailure() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .cancelled)
    await viewModel.refreshData()

    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)
  }

  func testPlayingRowFailureDoesNotAffectLatestRow() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "emby", .httpStatus500)
    HomeContinueWatchingURLProtocol.stub.setPlayingResult(server: "jellyfin", .networkError)
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)

    await viewModel.refreshData()

    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])
    XCTAssertFalse(viewModel.latestLoadFailed)
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
    XCTAssertTrue(viewModel.continueWatching.isEmpty)
  }

  private func embyDestination(_ service: APIService) throws -> PlaybackServer.Destination {
    try XCTUnwrap(service.sessionScope.playbackCoordinator.serverPoolForTesting.currentServer(named: "emby")?.destination)
  }

  func testPressPlaysInAppOnPlayableServer() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(
      viewModel.continueWatchingAction(for: item, server: "emby"),
      .play(.serverEpisode(serverName: "emby", itemID: "e1", destination: try embyDestination(service))))
  }

  func testAmbiguousContinueWatchingCardsKeepDetailInsteadOfPlayingAnUnverifiedFile() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    for entry in [
      #"{"server_type":"emby","type":"电影","id":"raw-only"}"#,
      #"{"server_type":"emby","type":"电视剧","item_type":"Series","item_id":"s1"}"#,
      #"{"server_type":"emby","type":"电视剧","item_type":"Season","item_id":"s2"}"#,
      #"{"server_type":"plex","type":"电影","item_id":"42"}"#,
    ] {
      let item = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(entry.utf8))
      XCTAssertEqual(viewModel.continueWatchingAction(for: item, server: "emby"), .detail)
    }
  }

  func testAuditLateConfigurationDoesNotReorderNewerWatchState() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setPlayingBody(server: "emby", Self.itemsBody([("a", 10), ("b", 20)]))
    await viewModel.refreshData()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let before = Self.configReads()
    stub.gateNextConfigRead(gate)
    let slow = Task { await viewModel.refreshData() }
    try await waitUntil { Self.configReads() > before }
    stub.setPlayingBody(server: "emby", Self.itemsBody([("b", 40), ("a", 10)]))
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "b"], "新请求先完成")
    let count = Self.playingReads(server: "emby")
    gate.signal()
    await slow.value
    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "b"], "旧配置回来之后")
    XCTAssertEqual(Self.playingReads(server: "emby"), count)
  }

  func testAuditWatchStateRefreshRemovesDisabledLatestSelector() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setLatestResult(server: "emby", .success)
    stub.setLatestResult(server: "jellyfin", .success)
    await viewModel.refreshData()
    viewModel.selectedLatestMediaServer = "jellyfin"
    XCTAssertFalse(viewModel.latestMedia.isEmpty)
    stub.setServersBody(HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"])
    XCTAssertEqual(viewModel.latestMediaServers, ["emby"])
    XCTAssertEqual(viewModel.selectedLatestMediaServer, "emby")
    XCTAssertFalse(viewModel.latestMedia.isEmpty)
    await viewModel.refreshData(includeContinueWatching: false)
    XCTAssertEqual(viewModel.latestMediaServers, ["emby"])
    XCTAssertFalse(viewModel.latestMedia.isEmpty)
  }

  func testWatchStateRefreshReloadsLatestOnceWhenSameNameServerWasReplaced() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setLatestResult(server: "emby", .success)
    await viewModel.refreshData()
    viewModel.selectedLatestMediaServer = "emby"
    let oldLatest = try XCTUnwrap(viewModel.latestMedia.first)
    let oldResume = try XCTUnwrap(viewModel.continueWatching.first)
    let original = try embyDestination(service)
    XCTAssertEqual(oldLatest.homeDestination, original)
    XCTAssertEqual(viewModel.continueWatchingAction(for: oldResume, server: "emby"),
      .play(.serverEpisode(serverName: "emby", itemID: "e1", destination: original)))
    let latestReads = requestCount(path: "/api/v1/mediaserver/latest")
    stub.setServersBody(
      #"{"value":[{"name":"emby","type":"emby","enabled":true,"config":{"host":"http://new.local","apikey":"new"}}]}"#)
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/latest"), latestReads + 1)
    XCTAssertEqual(viewModel.latestMedia.map(\.title), ["Emby Latest"])
    XCTAssertEqual(viewModel.latestMediaServers, ["emby"])
    let replacement = try embyDestination(service)
    XCTAssertNotEqual(replacement, original)
    XCTAssertEqual(viewModel.latestMedia.first?.homeDestination, replacement)
    let fresh = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(oldResume.id, fresh.id)
    XCTAssertEqual(viewModel.continueWatchingAction(for: oldResume, server: "emby"), .detail)
    XCTAssertEqual(viewModel.continueWatchingAction(for: fresh, server: "emby"),
      .play(.serverEpisode(serverName: "emby", itemID: "e1", destination: replacement)))
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/latest"), latestReads + 1, "目录未变时不重复读另一行")
  }

  func testContinueWatchingOnlyRefreshFollowsAccessChangesUnderTheSameName() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    XCTAssertEqual(Self.configReads(), 1, "首页两行只读一次配置")
    XCTAssertEqual(viewModel.inAppPlayableServers, ["emby"])

    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setServersBody(#"{"value":[{"name":"emby","type":"jellyfin","enabled":true}]}"#)
    stub.setPlayingBody(
      server: "emby", #"[{"id":"j1","item_id":"j1","title":"新片","type":"电影","server_type":"jellyfin"}]"#)
    await viewModel.refreshContinueWatching()
    let jellyfin = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(viewModel.continueWatchingAction(for: jellyfin, server: "emby"), .detail)
    XCTAssertTrue(viewModel.inAppPlayableServers.isEmpty)

    stub.setServersBody(
      #"{"value":[{"name":"emby","type":"emby","enabled":true,"config":{"host":"http://new.local","apikey":"changed"}}]}"#)
    stub.setPlayingBody(
      server: "emby", #"[{"id":"m2","item_id":"m2","title":"新片","type":"电影","server_type":"emby"}]"#)
    await viewModel.refreshContinueWatching()
    let emby = try XCTUnwrap(viewModel.continueWatching.first)
    let action = viewModel.continueWatchingAction(for: emby, server: "emby")
    XCTAssertEqual(action, .play(.serverItem(serverName: "emby", itemID: "m2", destination: try embyDestination(service), fileOnly: true)))
    XCTAssertEqual(Self.configReads(), 3)
    guard case .play(let target) = action else { return }
    let coordinator = service.sessionScope.playbackCoordinator
    var hosts: [String] = []
    coordinator.serverPoolForTesting.connectionOverrideForTesting = { configuration in
      hosts.append(configuration.config?.candidateBaseURLs.first?.host ?? "")
      throw PlaybackError.notFound
    }
    coordinator.play(target)
    await coordinator.resolveTaskForTesting?.value
    XCTAssertEqual(hosts, ["new.local"], "按下卡片应连接新配置指定的服务器")
  }

  func testLateFullRefreshCannotRestoreOldContinueWatchingAccess() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    stub.gateFirstPlaying(server: "emby", gate)
    let old = Task { await viewModel.refreshData() }
    try await waitUntil { Self.playingReads(server: "emby") > 0 }
    stub.setServersBody(#"{"value":[{"name":"emby","type":"jellyfin","enabled":true}]}"#)
    stub.setPlayingBody(
      server: "emby", #"[{"id":"j1","item_id":"j1","title":"新片","type":"电影","server_type":"jellyfin"}]"#)
    await viewModel.refreshContinueWatching()
    gate.signal()
    await old.value

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(item.title, "新片")
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"])
    XCTAssertEqual(viewModel.continueWatchingAction(for: item, server: "emby"), .detail)
    XCTAssertTrue(viewModel.inAppPlayableServers.isEmpty)
  }

  func testLatePlayingResponseCannotClearNewerConfigFailure() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    stub.gateFirstPlaying(server: "emby", gate)
    let slow = Task { await viewModel.refreshContinueWatching() }
    try await waitUntil { Self.playingReads(server: "emby") > 0 }
    stub.setConfigFails(true)
    await viewModel.refreshContinueWatching()
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
    gate.signal()
    await slow.value
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
    XCTAssertTrue(viewModel.continueWatching.isEmpty)
    stub.setConfigFails(false)
    await viewModel.refreshData(includeContinueWatching: false)
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)
    XCTAssertFalse(viewModel.continueWatching.isEmpty)
  }

  func testLatePageRefreshCannotReorderTheNewerWatchStateRefresh() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setPlayingBody(server: "emby", Self.itemsBody([("a", 10), ("b", 20)]))
    await viewModel.refreshData()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    stub.gateFirstPlaying(server: "emby", gate)
    let slow = Task { await viewModel.refreshData() }
    try await waitUntil { Self.playingReads(server: "emby") == 2 }
    stub.setPlayingBody(server: "emby", Self.itemsBody([("b", 40), ("a", 10)]))
    await viewModel.refreshContinueWatching()
    gate.signal()
    await slow.value
    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "b"])
    XCTAssertEqual(viewModel.continueWatching.last?.percent, 40)
  }

  func testPollingReplacesFirstPendingContinueWatchingReadWhenServerChanges() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    stub.gateFirstPlaying(server: "emby", gate)
    let slow = Task { await viewModel.refreshData() }
    try await waitUntil { Self.playingReads(server: "emby") == 1 }
    stub.setServersBody(HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    stub.setPlayingBody(server: "emby", Self.resumeBody(percent: 64))
    service.mediaServerCacheTimeForTesting = Date().addingTimeInterval(301)
    await viewModel.refreshData(includeContinueWatching: false)
    gate.signal()
    await slow.value
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"])
    XCTAssertEqual(viewModel.continueWatching.first?.percent, 64)
  }

  func testPollingReloadsSameNameServerAndDropsOldItemsOnFailure() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    XCTAssertFalse(viewModel.continueWatching.isEmpty)
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setServersBody(
      #"{"value":[{"name":"emby","type":"emby","enabled":true,"config":{"host":"http://new.local","apikey":"new"}},{"name":"jellyfin","type":"jellyfin","enabled":true}]}"#)
    stub.setPlayingResult(server: "emby", .httpStatus500)
    service.mediaServerCacheTimeForTesting = Date().addingTimeInterval(301)
    await viewModel.refreshData(includeContinueWatching: false)
    XCTAssertEqual(Self.playingReads(server: "emby"), 2)
    XCTAssertTrue(viewModel.continueWatching.isEmpty, "新服务器失败时不能从旧服务器保留同名卡片")
    XCTAssertTrue(viewModel.continueWatchingLoadFailed)
  }

  /// 电影没有剧集上下文可补，直接播这份文件。
  func testMovieResumePlaysServerItemWithoutEpisodeContext() async throws {
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby",
      #"[{"id":"m1","item_id":"m1","title":"某片","type":"电影","subtitle":"2024","percent":30,"server_type":"emby"}]"#)
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(item.type, "电影")
    XCTAssertEqual(
      viewModel.continueWatchingAction(for: item, server: "emby"),
      .play(.serverItem(serverName: "emby", itemID: "m1", destination: try embyDestination(service), fileOnly: true)))
  }

  /// 角标图标必须标出按下真正会做什么，不能一律画播放图标。
  func testBadgeIconMatchesWhatPressDoes() {
    XCTAssertEqual(
      HomeViewModel.ContinueWatchingAction.play(.serverItem(serverName: "emby", itemID: "x")).badgeIcon,
      AppSymbol.play)
    XCTAssertNil(HomeViewModel.ContinueWatchingAction.detail.badgeIcon, "打开详情页不带图标，同 MediaCard")
  }

  /// 两行各有自己的服务器选择：继续观看的按下目标必须用条目所在的那台，不能跟着「最近添加」的选择。
  func testResumeActionUsesItsOwnServerNotLatestSelection() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    viewModel.selectedLatestMediaServer = "jellyfin"

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(viewModel.selectedContinueWatchingServer, "emby")
    XCTAssertEqual(
      viewModel.continueWatchingAction(for: item, server: viewModel.selectedContinueWatchingServer),
      .play(.serverEpisode(serverName: "emby", itemID: "e1", destination: try embyDestination(service))))
  }

  func testHiddenRowsDistinguishUnreadableCatalogFromEmptyAndRecoverOnRetry() async throws {
    let service = makeService(backendVersion: "v3.3.10")
    let account = service.accountData
    defer {
      account.setData(nil, for: .showContinueWatching)
      account.setData(nil, for: .showLatestMedia)
    }
    account.setBool(false, for: .showLatestMedia)
    account.setBool(false, for: .showContinueWatching)
    let model = HomeViewModel(apiService: service)
    let stub = HomeContinueWatchingURLProtocol.stub
    stub.setServersBody(#"{"unexpected":true}"#)
    await model.loadData()
    XCTAssertTrue(model.mediaLibraryServers.isEmpty)
    XCTAssertNotNil(model.catalogFailureReason?.nilIfBlank)
    XCTAssertFalse(model.showsLoadingPlaceholder)

    stub.setServersBody(HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: true))
    await model.refreshData()
    XCTAssertNil(model.catalogFailureReason)
    XCTAssertFalse(model.mediaLibraryServers.isEmpty)

    stub.setServersBody(#"{"value":[]}"#)
    await model.refreshData()
    XCTAssertNil(model.catalogFailureReason)
    XCTAssertTrue(model.mediaLibraryServers.isEmpty)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/playing"), 0)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/latest"), 0)
  }

  func testHidingLastRowClearsCatalogFailureOnlyWhenBrowsingIsUnavailable() async throws {
    let service = makeService(backendVersion: "v3.2.9")
    let account = service.accountData
    defer {
      account.setData(nil, for: .showContinueWatching)
      account.setData(nil, for: .showLatestMedia)
    }
    let model = HomeViewModel(apiService: service)
    let endpoint = "/api/v1/system/setting/MediaServers"
    HomeContinueWatchingURLProtocol.stub.setServersBody(#"{"unexpected":true}"#)
    await model.loadData()
    XCTAssertNotNil(model.catalogFailureReason)
    account.setBool(false, for: .showLatestMedia)
    XCTAssertNotNil(model.catalogFailureReason)
    account.setBool(false, for: .showContinueWatching)
    await model.loadData()
    XCTAssertNil(model.catalogFailureReason)
    XCTAssertFalse(model.latestLoadFailed)
    XCTAssertFalse(model.continueWatchingLoadFailed)
    XCTAssertEqual(requestCount(path: endpoint), 1)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.10")
    await model.loadData()
    XCTAssertNotNil(model.catalogFailureReason)
    XCTAssertEqual(requestCount(path: endpoint), 2)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    XCTAssertNil(model.catalogFailureReason)
  }

  func testHiddenRowsSkipReadsWithoutLosingLibraryCatalog() async throws {
    let service = makeService(backendVersion: "v3.3.10")
    let account = service.accountData
    defer {
      account.setData(nil, for: .showContinueWatching)
      account.setData(nil, for: .showLatestMedia)
    }
    account.setBool(false, for: .showLatestMedia)
    account.setBool(false, for: .showContinueWatching)
    let model = HomeViewModel(apiService: service)
    await model.loadData()
    await model.refreshContinueWatching()
    await model.refreshData(includeContinueWatching: false)
    XCTAssertFalse(model.mediaLibraryServers.isEmpty)
    XCTAssertFalse(model.showsLoadingPlaceholder)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/playing"), 0)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/latest"), 0)

    account.setBool(true, for: .showContinueWatching)
    await model.loadData()
    XCTAssertFalse(model.continueWatching.isEmpty)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/latest"), 0)
    let reads = requestCount(path: "/api/v1/mediaserver/playing")
    account.setBool(false, for: .showContinueWatching)
    account.setBool(true, for: .showLatestMedia)
    await model.loadData()
    XCTAssertTrue(model.continueWatching.isEmpty)
    XCTAssertTrue(model.continueWatchingServers.isEmpty)
    XCTAssertFalse(model.latestMediaServers.isEmpty)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/playing"), reads)
  }

  /// 定时轮询不重读「继续观看」：Jellyfin 后端会为每条续播条目向媒体服务器探测一次封面。
  func testPeriodicRefreshSkipsContinueWatching() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    let playingBefore = requestCount(path: "/api/v1/mediaserver/playing")
    let latestBefore = requestCount(path: "/api/v1/mediaserver/latest")

    await viewModel.refreshData(includeContinueWatching: false)

    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/playing"), playingBefore, "轮询不得重读继续观看")
    XCTAssertGreaterThan(requestCount(path: "/api/v1/mediaserver/latest"), latestBefore, "最近添加照常轮询")
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"], "快照保持不变")
  }

  private func requestCount(path: String) -> Int {
    HomeContinueWatchingURLProtocol.stub.requestQueries().filter { $0.path == path }.count
  }

  func testPressFallsBackToDetailWhenInAppPlaybackUnavailable() async throws {
    // v3.2.6 以前没有应用内播放，详情仍可打开。
    let service = makeService(backendVersion: "v3.2.5")
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(viewModel.continueWatchingAction(for: item, server: "emby"), .detail)
  }

  func testSeriesUsesDetailWhenInAppPlaybackIsDisabledOrUnsupported() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    let plex = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(
      #"{"server_type":"Plex","type":"电视剧","item_type":"Show","item_id":"1"}"#.utf8))
    let emby = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(
      #"{"server_type":"Emby","type":"电视剧","item_type":"Series","item_id":"s1"}"#.utf8))
    XCTAssertEqual(viewModel.continueWatchingAction(for: plex, server: "plex"), .detail)
    XCTAssertEqual(viewModel.continueWatchingAction(for: emby, server: "emby"), .detail)
    PlaybackPreferences.setInAppPlaybackEnabled(false)
    XCTAssertEqual(viewModel.continueWatchingAction(for: emby, server: "emby"), .detail)
    XCTAssertTrue(viewModel.canOpenMediaLibrary(emby))
    XCTAssertTrue(viewModel.canOpenMediaLibrary(plex))
  }

  func testPressOpensDetailWhenServerHasNoDeepLink() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    viewModel.selectedContinueWatchingServer = "jellyfin"

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(viewModel.continueWatchingAction(for: item, server: "jellyfin"), .detail)
  }

  func testLatestRequiresDiscoveryFrom340ButPlayingStillLoads() async throws {
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    let service = makeService(backendVersion: "v3.3.10", admin: false, discovery: false)
    let model = HomeViewModel(apiService: service)
    await model.loadData()
    XCTAssertFalse(model.latestMedia.isEmpty)
    let scope = model.mediaRowScope
    let reads = requestCount(path: "/api/v1/mediaserver/latest")
    XCTAssertGreaterThan(reads, 0)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    XCTAssertNotEqual(scope, model.mediaRowScope)
    XCTAssertTrue(model.latestMedia.isEmpty)
    await model.refreshData()
    await model.refreshData(includeContinueWatching: false)
    XCTAssertEqual(requestCount(path: "/api/v1/mediaserver/latest"), reads)
    XCTAssertTrue(model.latestMediaServers.isEmpty)
    XCTAssertFalse(model.latestLoadFailed)
    XCTAssertFalse(model.continueWatching.isEmpty)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    await model.refreshData()
    XCTAssertFalse(model.latestMedia.isEmpty)
  }

  func testNonAdminBefore332HidesBothMediaServerRows() async throws {
    let service = makeService(admin: false)
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    XCTAssertTrue(viewModel.latestMediaServers.isEmpty)
    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty, "低于 v3.3.2 不展示媒体库行")
    XCTAssertTrue(viewModel.continueWatching.isEmpty)
    XCTAssertFalse(viewModel.continueWatchingLoadFailed)
  }

  /// 首页卡片按下做什么只跟「应用内播放」走：开着时「继续观看」接着看、「最近添加」打开详情页，
  /// 关掉后两行都跳到媒体服务器 App。没有单独的首页开关。
  func testHomeCardPressFollowsInAppPlaybackSetting() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertEqual(
      viewModel.continueWatchingAction(for: item, server: "emby"),
      .play(.serverEpisode(serverName: "emby", itemID: "e1", destination: try embyDestination(service))))

    PlaybackPreferences.setInAppPlaybackEnabled(false)
    XCTAssertEqual(viewModel.continueWatchingAction(for: item, server: "emby"), .detail)
  }

  func testSelectionPersistsAcrossViewModels() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    viewModel.selectedContinueWatchingServer = "jellyfin"

    let restored = HomeViewModel(apiService: service)
    XCTAssertEqual(restored.selectedContinueWatchingServer, "jellyfin")
    await restored.refreshData()
    XCTAssertEqual(restored.continueWatching.map(\.title), ["某片"])
  }

  /// 再次进入媒体库页要重读「继续观看」：在别的设备上看了一集再回来，这一行不能一直是旧的。
  /// 它不跟轮询，所以页面重新激活是唯一的纠正时机之一。
  func testReactivatingPageRereadsContinueWatching() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.loadData()
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])
    let before = requestCount(path: "/api/v1/mediaserver/playing")

    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby",
      #"[{"id":"e2","item_id":"e2","title":"某剧 下一集","type":"电视剧","subtitle":"S2:6 - 集名","percent":10,"server_type":"emby"}]"#)
    await viewModel.loadData()

    XCTAssertGreaterThan(requestCount(path: "/api/v1/mediaserver/playing"), before, "再次进入页面要重读")
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧 下一集"])
  }

  /// 进度写回完成后的重读只碰「继续观看」和服务器配置，不重读「最近添加」和订阅（它们由轮询负责）。
  func testWatchStateRefreshOnlyReadsContinueWatching() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    let before = HomeContinueWatchingURLProtocol.stub.requestQueries().count

    await viewModel.refreshContinueWatching()

    let added = HomeContinueWatchingURLProtocol.stub.requestQueries().dropFirst(before)
    XCTAssertFalse(added.isEmpty, "要真的重读一次")
    XCTAssertTrue(
      added.allSatisfy {
        $0.path == "/api/v1/mediaserver/playing" || $0.path == "/api/v1/system/setting/MediaServers"
      },
      "多读了别的接口：\(added.map(\.path))")
  }

  /// 退出播放后重读：服务器把刚播的那条排到第一位，页面还在显示时不照搬，卡留在原位、只换进度。
  /// 照搬会让聚焦的卡从第 3 位跳到第 1 位、悬在屏幕外。
  func testRefreshWhileShownKeepsTheShownOrder() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("a", 10), ("b", 20), ("c", 30)]))
    await viewModel.loadData()
    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "b", "c"])

    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("c", 70), ("a", 10), ("b", 20)]))
    await viewModel.refreshContinueWatching()

    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "b", "c"], "页面显示期间不挪动已显示的卡")
    XCTAssertEqual(viewModel.continueWatching.last?.percent, 70, "进度要换成新的")
  }

  /// 页面显示期间：看完的那条移除，新出现的接在末尾，其余不动。
  func testRefreshWhileShownDropsFinishedAndAppendsNewItems() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("a", 10), ("b", 20), ("c", 30)]))
    await viewModel.loadData()

    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("d", 5), ("c", 30), ("a", 10)]))
    await viewModel.refreshContinueWatching()

    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "c", "d"])
  }

  /// 再次进入页面（和手动重试一样走 `refreshData`）时按服务器顺序排：刚播的那条到第一位。
  func testReenteringThePageAppliesTheServerOrder() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("a", 10), ("b", 20), ("c", 30)]))
    await viewModel.loadData()
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("c", 70), ("a", 10), ("b", 20)]))
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["a", "b", "c"])

    await viewModel.loadData()

    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["c", "a", "b"])
  }

  /// 聚焦的卡被刷掉时交给原位置后面那张，后面没有就交给前面那张；卡还在或没有焦点时不换。
  func testFocusMovesToTheNeighborOfARemovedCard() {
    XCTAssertEqual(HomeRowFocus.neighbor(of: "b", from: ["a", "b", "c"], in: ["a", "c"]), "c")
    XCTAssertEqual(HomeRowFocus.neighbor(of: "c", from: ["a", "b", "c"], in: ["a", "b"]), "b")
    XCTAssertEqual(
      HomeRowFocus.neighbor(of: "b", from: ["a", "b", "c", "d"], in: ["a", "d"]), "d", "跳过同时被刷掉的卡")
    XCTAssertEqual(HomeRowFocus.neighbor(of: "c", from: ["a", "b", "c"], in: ["a", "b", "d"]), "b", "新接在末尾的不算相邻")
    XCTAssertNil(HomeRowFocus.neighbor(of: "a", from: ["a"], in: []))
    XCTAssertNil(HomeRowFocus.neighbor(of: "b", from: ["a", "b"], in: ["b", "a"]), "卡还在，不换焦点")
    XCTAssertNil(HomeRowFocus.neighbor(of: nil, from: ["a", "b"], in: ["b"]), "焦点不在这一行，不抢焦点")
  }

  /// 页面显示期间看完一集、服务器换成下一集（单集 id 变了，并按最近播放排到第一位）：
  /// 新的那集占旧卡的位置，既不接到末尾，也不跳到第一位。
  func testRefreshWhileShownPutsTheNextEpisodeInTheFinishedEpisodesSlot() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("b", 20, "剧乙"), ("a1", 90, "剧甲"), ("c", 30, "剧丙")]))
    await viewModel.loadData()

    HomeContinueWatchingURLProtocol.stub.setPlayingBody(
      server: "emby", Self.itemsBody([("a2", 1, "剧甲"), ("b", 20, "剧乙"), ("c", 30, "剧丙")]))
    await viewModel.refreshContinueWatching()

    XCTAssertEqual(viewModel.continueWatching.map(\.item_id?.value), ["b", "a2", "c"])
  }

  /// 换集占位的边界：同一部剧多出几集时最近播放的那集占位；旧的那集还在时不占位；
  /// 电影、类型未知、标题不同或没有标题的不算同一部剧；新条目重复时同一张卡只占一个位置。
  func testKeepingShownOrderEpisodeSlotBoundaries() {
    func item(_ id: String, _ title: String, type: String? = "电视剧") -> MediaServerPlayItem {
      MediaServerPlayItem(id: id, title: title, type: type)
    }
    func order(_ fresh: [MediaServerPlayItem], shown: [MediaServerPlayItem]) -> [String?] {
      HomeViewModel.keepingShownOrder(fresh, shown: shown).map(\.raw_id?.value)
    }
    let a1 = item("a1", "剧甲"), b = item("b", "剧乙")

    XCTAssertEqual(
      order([item("a3", "剧甲"), b, item("a2", "剧甲")], shown: [a1, b]), ["a3", "b", "a2"],
      "服务器顺序靠前的是最近播放的，由它占位，其余接末尾")
    XCTAssertEqual(order([item("a2", "剧甲"), a1, b], shown: [a1, b]), ["a1", "b", "a2"], "旧的那集还在，两张都留")
    XCTAssertEqual(
      order([item("m2", "某片", type: "电影"), b], shown: [item("m1", "某片", type: "电影"), b]), ["b", "m2"],
      "电影不按标题合并")
    XCTAssertEqual(order([item("x", "剧丁"), b], shown: [a1, b]), ["b", "x"], "不同的剧不占位")
    XCTAssertEqual(order([item("n2", " "), b], shown: [item("n1", ""), b]), ["b", "n2"], "没有标题认不出是哪部剧")
    XCTAssertEqual(
      order([item("n2", "None"), b], shown: [item("n1", "None"), b]), ["b", "n2"],
      "缺剧名时适配器给的 \"None\" 也认不出是哪部剧")
    XCTAssertEqual(
      order([item("u2", "剧戊", type: nil), b], shown: [item("u1", "剧戊", type: nil), b]), ["b", "u2"],
      "类型未知不当剧集")
    XCTAssertEqual(
      order([item("u2", "剧戊"), b], shown: [item("u1", "剧戊", type: nil), b]), ["b", "u2"],
      "一边类型未知也不合并")
    let a2 = item("a2", "剧甲")
    XCTAssertEqual(
      order([item("a3", "剧甲"), item("a3", "剧甲"), item("a4", "剧甲")], shown: [a1, a2]), ["a3", "a4"],
      "重复的新条目只占一个位置")
  }

  /// 聚焦的卡换成同一部剧的下一集时焦点交给新的那集；其他情况仍交给相邻卡。
  func testFocusFollowsTheNextEpisodeOfTheFocusedCard() {
    func item(_ id: String, _ title: String) -> MediaServerPlayItem {
      MediaServerPlayItem(id: id, title: title, type: "电视剧")
    }
    let a1 = item("a1", "剧甲"), a2 = item("a2", "剧甲"), b = item("b", "剧乙"), c = item("c", "剧丙")

    XCTAssertEqual(
      HomeRowFocus.target(of: a1.id, from: [a1, b, c], in: [a2, b, c], followsEpisodes: true), a2.id)
    XCTAssertEqual(
      HomeRowFocus.target(of: a1.id, from: [a1, b, c], in: [b, c, item("d", "剧丁")], followsEpisodes: true),
      b.id, "整部剧没了，交给相邻卡")
    XCTAssertEqual(
      HomeRowFocus.target(of: a1.id, from: [a1, b, c], in: [a2, b, c], followsEpisodes: false), b.id,
      "「最近添加」或换了服务器：不跟同名剧，交给相邻卡")
    let m1 = MediaServerPlayItem(id: "m1", title: "某片", type: "电影")
    XCTAssertEqual(
      HomeRowFocus.target(of: m1.id, from: [a1, m1], in: [a2], followsEpisodes: true), a2.id,
      "聚焦的卡没了、相邻位置被下一集接替：交给那集，不丢焦点")
    XCTAssertEqual(
      HomeRowFocus.target(of: m1.id, from: [m1, a1, c], in: [a2, c], followsEpisodes: true), a2.id,
      "不越过被下一集接替的相邻位置")
    XCTAssertNil(
      HomeRowFocus.target(of: b.id, from: [a1, b, c], in: [a2, b, c], followsEpisodes: true), "聚焦的卡还在，不换焦点")
    XCTAssertNil(
      HomeRowFocus.target(of: nil, from: [a1, b], in: [a2, b], followsEpisodes: true), "焦点不在这一行，不抢焦点")
  }

  /// 同一部剧的两张卡同时换集：排序后各自的焦点交给占了自己位置的那集，不交给同名的另一张。
  func testFocusFollowsTheEpisodeThatTookTheSlotWhenTwoCardsOfAShowChange() {
    func item(_ id: String, _ title: String) -> MediaServerPlayItem {
      MediaServerPlayItem(id: id, title: title, type: "电视剧")
    }
    let a1 = item("a1", "剧甲"), b = item("b", "剧乙"), a2 = item("a2", "剧甲"), c = item("c", "剧丙")
    let shown = [a1, b, a2, c]

    for serverOrder in [["a3", "a4", "b", "c"], ["a4", "a3", "b", "c"]] {
      let fresh = serverOrder.map { $0 == "b" ? b : $0 == "c" ? c : item($0, "剧甲") }
      let ordered = HomeViewModel.keepingShownOrder(fresh, shown: shown)
      XCTAssertEqual(ordered.count, 4)
      XCTAssertEqual(ordered[1].id, b.id)
      XCTAssertEqual(ordered[3].id, c.id)
      XCTAssertEqual(
        HomeRowFocus.target(of: a1.id, from: shown, in: ordered, followsEpisodes: true), ordered[0].id,
        "服务器顺序 \(serverOrder)：a1 的焦点给占了第 1 位的那集")
      XCTAssertEqual(
        HomeRowFocus.target(of: a2.id, from: shown, in: ordered, followsEpisodes: true), ordered[2].id,
        "服务器顺序 \(serverOrder)：a2 的焦点给占了第 3 位的那集")
    }
  }

  private static func itemsBody(_ items: [(id: String, percent: Int)]) -> String {
    itemsBody(items.map { ($0.id, $0.percent, "剧 \($0.id)") })
  }

  private static func itemsBody(_ items: [(id: String, percent: Int, title: String)]) -> String {
    let entries = items.map {
      #"{"id":"\#($0.id)","item_id":"\#($0.id)","title":"\#($0.title)","type":"电视剧","subtitle":"S1:1 - 集名","percent":\#($0.percent),"server_type":"emby"}"#
    }
    return "[" + entries.joined(separator: ",") + "]"
  }

  /// 服务器读不到条目身份时退回按标题、年份识别（电影的四位数字副标题仍是年份）。
  func testDetailIdentityFallsBackToTitleWhenServerUnreadable() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    viewModel.selectedContinueWatchingServer = "jellyfin"
    let item = try XCTUnwrap(viewModel.continueWatching.first)

    // 这台服务器没有配置，读不到条目。
    let info = await viewModel.mediaServerSearchInfo(for: item, server: "jellyfin")
    XCTAssertNil(info?.tmdb_id)
    XCTAssertEqual(info?.title, "某片")
    XCTAssertEqual(info?.year, "2024")
  }

  /// 首屏加载被切 Tab 打断（最近添加已到、继续观看还在读）后再次进入：数据齐了就必须结束 Loading。
  /// 按「进来时数组是否为空」决定要不要关，会让转圈永远停不下来，轮询也关不掉。
  func testInterruptedFirstLoadEndsLoadingOnReentry() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateFirstPlaying(server: "emby", gate)

    let first = Task { await viewModel.loadData() }
    try await waitUntil { !viewModel.latestMedia.isEmpty }
    first.cancel()
    gate.signal()
    await first.value
    XCTAssertTrue(viewModel.isLoading, "首屏被打断，转圈还挂着")

    await viewModel.loadData()
    XCTAssertFalse(viewModel.isLoading, "这一轮跑完就要结束 Loading")
    XCTAssertFalse(viewModel.continueWatching.isEmpty)
  }

  /// 并发刷新时最新结果胜出：页面激活、手动重试、进度写回通知三个入口可能同时在读，
  /// 慢的旧请求不得把新进度覆盖回去——这一行不跟轮询，覆盖错了会一直显示旧进度。
  func testConcurrentRefreshKeepsTheNewestProgress() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateFirstPlaying(server: "emby", gate)
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(server: "emby", Self.resumeBody(percent: 20))

    let slow = Task { await viewModel.refreshContinueWatching() }
    try await waitUntil { Self.playingReads(server: "emby") >= 1 }
    // 播放结束、进度写回完成后变成 60%。
    HomeContinueWatchingURLProtocol.stub.setPlayingBody(server: "emby", Self.resumeBody(percent: 60))
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(
      viewModel.continueWatching.first?.percent, 60,
      "servers=\(viewModel.continueWatchingServers) selected=\(viewModel.selectedContinueWatchingServer) count=\(viewModel.continueWatching.count) failed=\(viewModel.continueWatchingLoadFailed) embyReads=\(Self.playingReads(server: "emby")) configReads=\(Self.configReads())")

    gate.signal()
    await slow.value
    XCTAssertEqual(viewModel.continueWatching.first?.percent, 60, "慢的旧请求不得覆盖新进度")
  }

  /// 识别期间换了账号：必须终止整个操作，不能拿旧账号的媒体标题向新会话发识别请求。
  /// 身份读不到（这台服务器没配置）才退回按标题，两者不是一回事。
  func testIdentityResolutionAbortsWhenSessionChanges() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()
    viewModel.selectedContinueWatchingServer = "jellyfin"
    let item = try XCTUnwrap(viewModel.continueWatching.first)
    let configReadsBefore = Self.configReads()

    // 让身份读取停在读服务器配置那一步，期间换账号。
    service.mediaServerConfigCache.invalidateAll()
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateNextConfigRead(gate)
    let pending = Task { await viewModel.mediaServerSearchInfo(for: item, server: "jellyfin") }
    try await waitUntil { Self.configReads() > configReadsBefore }
    switchAccount(from: service)
    gate.signal()

    let info = await pending.value
    XCTAssertNil(info, "会话变了要终止，不是退回标题识别")
  }

  /// 旧加载任务还没收尾就重新进入页面（快速切 Tab）：这一轮跑完同样要结束 Loading。
  /// 靠「已加载过」门闩提前返回会绕过关闭 Loading 的那一步，转圈永久停留。
  func testReenteringBeforeTheCancelledLoadFinishesStillEndsLoading() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateFirstPlaying(server: "emby", gate)

    let first = Task { await viewModel.loadData() }
    try await waitUntil { !viewModel.latestMedia.isEmpty }
    first.cancel()
    // 不等旧任务收尾就重新进入。
    await viewModel.loadData()
    XCTAssertFalse(viewModel.isLoading, "旧任务还没收尾，重新进入这一轮跑完也要结束 Loading")
    gate.signal()
    await first.value
  }

  /// 刷新期间停用了一台服务器：旧请求不得拿最新条目配自己那份旧服务器列表，把已停用的服务器放回选择器。
  /// 服务器列表和条目必须属于同一次读取。
  func testConcurrentRefreshDoesNotResurrectADisabledServer() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateFirstPlaying(server: "emby", gate)

    let slow = Task { await viewModel.refreshContinueWatching() }
    try await waitUntil { Self.playingReads(server: "emby") >= 1 }

    // 期间停用了 jellyfin。配置到期后的轮询把新列表写回会话缓存。
    HomeContinueWatchingURLProtocol.stub.setServersBody(
      HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    service.mediaServerCacheTimeForTesting = Date().addingTimeInterval(301)
    await viewModel.refreshData(includeContinueWatching: false)
    await viewModel.refreshContinueWatching()
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"])

    gate.signal()
    await slow.value
    XCTAssertEqual(
      viewModel.continueWatchingServers, ["emby"], "旧请求不得把已停用的服务器放回选择器")
  }

  /// 读条目期间换了账号：不发布旧会话读到的结果。
  func testSessionChangeDuringRowRefreshDoesNotPublish() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateFirstPlaying(server: "emby", gate)

    let pending = Task { await viewModel.refreshContinueWatching() }
    try await waitUntil { Self.playingReads(server: "emby") >= 1 }
    switchAccount(from: service)
    gate.signal()
    await pending.value

    XCTAssertTrue(viewModel.continueWatching.isEmpty, "换了账号就不发布旧会话读到的条目")
    XCTAssertTrue(viewModel.continueWatchingServers.isEmpty)
  }

  /// 在 Web 端停用一台服务器后重新进入媒体库页：两行的可选服务器必须一致。
  /// 继续观看若读缓存配置就会拿到上一轮的旧列表，而它不跟轮询，不一致会一直留着。
  func testBothRowsAgreeOnServersAfterConfigChanges() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.loadData()
    XCTAssertEqual(viewModel.latestMediaServers, ["emby", "jellyfin"])
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby", "jellyfin"])

    HomeContinueWatchingURLProtocol.stub.setServersBody(
      HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    await viewModel.loadData()

    XCTAssertEqual(viewModel.latestMediaServers, ["emby"])
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"], "两行必须共用同一次配置读取的结果")
  }

  /// 页面一直开着、在 Web 端停用了当前选中的服务器：轮询发现启用的服务器变了，「继续观看」要跟着整行重读，
  /// 不能留着已停用服务器的卡片（按下去协调器读到新配置，找不到这台服务器）。配置没再变时轮询仍不读这一行。
  func testPollingFollowsServerConfigChangesInContinueWatching() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.loadData()
    viewModel.selectedContinueWatchingServer = "jellyfin"
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby", "jellyfin"])

    HomeContinueWatchingURLProtocol.stub.setServersBody(
      HomeContinueWatchingURLProtocol.serversBody(jellyfinEnabled: false))
    service.mediaServerCacheTimeForTesting = Date().addingTimeInterval(301)
    await viewModel.refreshData(includeContinueWatching: false)

    XCTAssertEqual(viewModel.latestMediaServers, ["emby"])
    XCTAssertEqual(viewModel.continueWatchingServers, ["emby"], "两行的可选服务器必须一致")
    XCTAssertEqual(viewModel.selectedContinueWatchingServer, "emby")
    XCTAssertEqual(viewModel.continueWatching.map(\.title), ["某剧"])

    let playingReads = requestCount(path: "/api/v1/mediaserver/playing")
    await viewModel.refreshData(includeContinueWatching: false)
    XCTAssertEqual(
      requestCount(path: "/api/v1/mediaserver/playing"), playingReads, "配置没变时轮询不读继续观看")
  }

  /// 首屏：某台服务器的「继续观看」很慢时，「最近添加」已经能显示就不整页转圈，继续观看读到后再出现。
  func testSlowContinueWatchingDoesNotHoldTheFirstScreen() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    XCTAssertTrue(viewModel.showsLoadingPlaceholder, "还什么都没有时整页转圈")
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateFirstPlaying(server: "emby", gate)

    let load = Task { await viewModel.loadData() }
    try await waitUntil { !viewModel.latestMediaServers.isEmpty }
    XCTAssertTrue(viewModel.isLoading, "继续观看还在读，首轮没跑完")
    XCTAssertFalse(viewModel.showsLoadingPlaceholder, "已有能显示的行，不等继续观看")
    XCTAssertTrue(viewModel.continueWatching.isEmpty)

    gate.signal()
    await load.value
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.continueWatching.isEmpty)
  }

  /// 再次进入页面是后台刷新：即使上一轮什么内容都没有（空态），也不回到整页转圈，空态保留到新结果到达。
  func testReenteringThePageRefreshesWithoutTheLoadingPlaceholder() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    HomeContinueWatchingURLProtocol.stub.setServersBody(#"{"value":[]}"#)
    await viewModel.loadData()
    XCTAssertFalse(viewModel.showsLoadingPlaceholder)
    XCTAssertTrue(viewModel.latestMediaServers.isEmpty && viewModel.continueWatchingServers.isEmpty)

    // 让再次进入的那一轮停在读配置那一步。
    var changes = 0
    let observation = viewModel.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }
    service.mediaServerConfigCache.invalidateAll()
    let gate = DispatchSemaphore(value: 0)
    HomeContinueWatchingURLProtocol.stub.gateNextConfigRead(gate)
    let configReadsBefore = Self.configReads()
    let reentry = Task { await viewModel.loadData() }
    try await waitUntil { Self.configReads() > configReadsBefore }
    XCTAssertFalse(viewModel.isLoading, "再次进入不回到首轮加载状态")
    XCTAssertFalse(viewModel.showsLoadingPlaceholder, "再次进入不整页转圈")
    gate.signal()
    await reentry.value
    XCTAssertEqual(changes, 0, "回到媒体库且结果相同时，不再通知卡片刷新")
  }

  private static func resumeBody(percent: Int) -> String {
    #"[{"id":"e1","item_id":"e1","title":"某剧","type":"电视剧","subtitle":"S2:5 - 集名","percent":\#(percent),"server_type":"emby"}]"#
  }

  private static func playingReads(server: String) -> Int {
    HomeContinueWatchingURLProtocol.stub.requestQueries().filter {
      $0.path == "/api/v1/mediaserver/playing" && $0.server == server
    }.count
  }

  private static func configReads() -> Int {
    HomeContinueWatchingURLProtocol.stub.requestQueries().filter {
      $0.path == "/api/v1/system/setting/MediaServers"
    }.count
  }

  private func waitUntil(
    _ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for _ in 0..<400 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("等待条件超时", file: file, line: line)
  }

  /// 媒体服务器没给剧照时，用标题识别出的 TMDB 背景图（详情页同一张）补上；同一身份重复报缺图不再重新识别。
  func testMissingStillFallsBackToTmdbBackdrop() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertNil(item.imageURLs(using: service).image, "这条没有剧照")

    HomeContinueWatchingURLProtocol.stub.setMediaSearchBody(
      #"[{"tmdb_id":209867,"source":"themoviedb","media_id":"209867","title":"某剧","type":"电视剧","year":"2024"}]"#)
    HomeContinueWatchingURLProtocol.stub.setMediaDetailBody(
      path: "/api/v1/media/209867",
      #"{"tmdb_id":209867,"source":"themoviedb","media_id":"209867","title":"某剧","type":"电视剧","backdrop_path":"https://image.tmdb.org/t/p/original/cw-backdrop.jpg"}"#)

    viewModel.loadContinueWatchingPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: true)
    try await waitUntil {
      viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby") != nil
    }

    let url = try XCTUnwrap(
      viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby"))
    XCTAssertTrue(url.absoluteString.contains("cw-backdrop.jpg"), "用的是详情页那张背景图")
    XCTAssertTrue(
      url.absoluteString.hasPrefix("https://image.tmdb.org/t/p/original/"), "与详情页 Hero 同一个 URL，共享 MP 缓存")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 1)
    XCTAssertEqual(requestCount(path: "/api/v1/media/209867"), 1)

    // 「最近添加」的海报和这张背景图共用同一次详情请求。
    _ = try? await service.cachedTmdbPosterPath(tmdbID: 209867, type: "电视剧")
    XCTAssertEqual(requestCount(path: "/api/v1/media/209867"), 1, "海报与背景图共用一次详情请求")

    // 清掉两层会话缓存后再报一次：若没有调用点去重，会重新识别并新增搜索请求。
    service.sessionScope.libraryRecognitionCache.invalidateAll()
    service.sessionScope.tmdbArtworkCache.invalidateAll()
    viewModel.loadContinueWatchingPosterFallback(for: item, server: "emby")
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 1, "同一身份只识别一次")
  }

  /// 标题识别不出 TMDB 的条目不补图，卡片保持占位（同「最近添加」的兜底口径）。
  func testUnrecognizedResumeItemKeepsPlaceholder() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    XCTAssertNil(item.imageURLs(using: service).image)

    viewModel.loadContinueWatchingPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: true)
    try await waitUntil { requestCount(path: "/api/v1/media/recognize") > 0 }
    try await Task.sleep(for: .milliseconds(50))

    XCTAssertNil(viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby"))
  }

  /// 抽取共享补图 store 后，「最近添加」的海报兜底仍能按标题识别补上。
  func testLatestRowStillFallsBackToTmdbPoster() async throws {
    let service = makeService()
    let latestSelectionKey = service.profileKey.map { "home.latestMedia.selectedServer.v2_\($0)" }
    defer {
      if let latestSelectionKey { UserDefaults.standard.removeObject(forKey: latestSelectionKey) }
    }
    let viewModel = HomeViewModel(apiService: service)
    viewModel.selectedLatestMediaServer = "emby"
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.latestMedia.first)
    XCTAssertNil(item.imageURLs(cardPosterPixelWidth: 384, using: service).image, "这条没有海报")

    HomeContinueWatchingURLProtocol.stub.setMediaSearchBody(
      #"[{"tmdb_id":123,"source":"themoviedb","media_id":"123","title":"Emby Latest","type":"电影"}]"#)
    HomeContinueWatchingURLProtocol.stub.setMediaDetailBody(
      path: "/api/v1/media/123",
      #"{"tmdb_id":123,"source":"themoviedb","media_id":"123","title":"Emby Latest","type":"电影","poster_path":"https://image.tmdb.org/t/p/original/latest-poster.jpg"}"#)

    viewModel.loadPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: false)
    try await waitUntil { viewModel.posterFallbackURL(for: item, server: "emby") != nil }

    let url = try XCTUnwrap(viewModel.posterFallbackURL(for: item, server: "emby"))
    XCTAssertTrue(url.absoluteString.contains("latest-poster.jpg"), "用的是 TMDB 海报")
    XCTAssertTrue(url.absoluteString.hasPrefix("https://image.tmdb.org/t/p/w500/"))
    let source = try XCTUnwrap(viewModel.posterFallbackSource(for: item, server: "emby"))
    XCTAssertEqual(source, .mediaPoster("https://image.tmdb.org/t/p/original/latest-poster.jpg"))

    // 切换图片代理后，补图地址与详情入口来源都应按新代理重算。
    service.useImageCache = true
    let proxiedCardURL = try XCTUnwrap(viewModel.posterFallbackURL(for: item, server: "emby"))
    let proxiedEntryURL = try XCTUnwrap(source.resolveURLs(using: service).first)
    XCTAssertEqual(proxiedCardURL, proxiedEntryURL)
    XCTAssertTrue(proxiedEntryURL.absoluteString.contains("/api/v1/system/cache/image"))
  }

  /// 按片名补的海报被证实认错：已经显示的那张要清掉，重找时不能因为身份没变就当成已经找到。
  func testRejectedNameRecognitionClearsLatestPosterFallback() async throws {
    let service = makeService()
    let latestSelectionKey = service.profileKey.map { "home.latestMedia.selectedServer.v2_\($0)" }
    defer {
      if let latestSelectionKey { UserDefaults.standard.removeObject(forKey: latestSelectionKey) }
    }
    let viewModel = HomeViewModel(apiService: service)
    viewModel.selectedLatestMediaServer = "emby"
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.latestMedia.first)
    HomeContinueWatchingURLProtocol.stub.setMediaSearchBody(
      #"[{"tmdb_id":123,"source":"themoviedb","media_id":"123","title":"Emby Latest","type":"电影"}]"#)
    HomeContinueWatchingURLProtocol.stub.setMediaDetailBody(
      path: "/api/v1/media/123",
      #"{"tmdb_id":123,"source":"themoviedb","media_id":"123","title":"Emby Latest","type":"电影","poster_path":"https://image.tmdb.org/t/p/original/latest-poster.jpg"}"#)

    viewModel.loadPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: false)
    try await waitUntil { viewModel.posterFallbackURL(for: item, server: "emby") != nil }
    let searchesBeforeReject = requestCount(path: "/api/v1/media/search")

    // 豆瓣等按来源身份记的认错和首页卡片无关：补好的海报不动。
    let doubanOrigin = MediaRecognitionOrigin(
      identity: MediaIdentity(source: "douban", mediaId: "1"), title: nil, year: nil, type: nil)
    let doubanCheck = try XCTUnwrap(
      NameRecognitionCheck(origin: doubanOrigin, originYear: "2020", tmdbID: 123, tmdbType: "电影"))
    await service.rejectNameRecognition(doubanCheck, serverKey: service.baseURL)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNotNil(viewModel.posterFallbackURL(for: item, server: "emby"), "别的来源认错不影响首页")

    let origin = MediaRecognitionOrigin(identity: nil, title: item.title, year: item.subtitle, type: item.type)
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: origin, originYear: "2020", tmdbID: 123, tmdbType: "电影"))
    await service.rejectNameRecognition(check, serverKey: service.baseURL)

    try await waitUntil { viewModel.posterFallbackURL(for: item, server: "emby") == nil }
    // 排除这部后重新识别，没有别的结果：不能把那张错图补回来。
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), searchesBeforeReject)
    await viewModel.focusCard(item, server: "emby", origin: nil)
    try await waitUntil { requestCount(path: "/api/v1/media/search") > searchesBeforeReject }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(viewModel.posterFallbackURL(for: item, server: "emby"))
  }

  /// 首页「继续观看」补图保留原始背景路径，切换图片代理后卡片与详情入口占位都按新配置解析。
  func testContinueWatchingFallbackSourceReResolvesWhenImageProxyChanges() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    HomeContinueWatchingURLProtocol.stub.setMediaSearchBody(
      #"[{"tmdb_id":209867,"source":"themoviedb","media_id":"209867","title":"某剧","type":"电视剧","year":"2024"}]"#)
    HomeContinueWatchingURLProtocol.stub.setMediaDetailBody(
      path: "/api/v1/media/209867",
      #"{"tmdb_id":209867,"source":"themoviedb","media_id":"209867","title":"某剧","type":"电视剧","backdrop_path":"https://image.tmdb.org/t/p/original/cw-backdrop.jpg"}"#)

    viewModel.loadContinueWatchingPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: true)
    try await waitUntil {
      viewModel.continueWatchingPosterFallbackSource(for: item, server: "emby") != nil
    }

    let source = try XCTUnwrap(viewModel.continueWatchingPosterFallbackSource(for: item, server: "emby"))
    XCTAssertEqual(source, .backdrop("https://image.tmdb.org/t/p/original/cw-backdrop.jpg"))
    let directURL = try XCTUnwrap(viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby"))
    XCTAssertTrue(directURL.absoluteString.hasPrefix("https://image.tmdb.org/t/p/original/"))

    service.useImageCache = true
    let proxiedCardURL = try XCTUnwrap(viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby"))
    let proxiedEntryURL = try XCTUnwrap(source.resolveURLs(using: service).first)
    XCTAssertEqual(proxiedCardURL, proxiedEntryURL)
    XCTAssertTrue(proxiedEntryURL.absoluteString.contains("/api/v1/system/cache/image"))
  }

  /// 撤销超管权限清空「最近添加」时，已缓存的补图结果也要一并清掉，与「继续观看」一致。
  func testRevokingSuperUserClearsLatestPosterFallbacks() async throws {
    let service = makeService()
    let latestSelectionKey = service.profileKey.map { "home.latestMedia.selectedServer.v2_\($0)" }
    defer {
      if let latestSelectionKey { UserDefaults.standard.removeObject(forKey: latestSelectionKey) }
    }
    let viewModel = HomeViewModel(apiService: service)
    viewModel.selectedLatestMediaServer = "emby"
    HomeContinueWatchingURLProtocol.stub.setLatestResult(server: "emby", .success)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.latestMedia.first)
    HomeContinueWatchingURLProtocol.stub.setMediaSearchBody(
      #"[{"tmdb_id":123,"source":"themoviedb","media_id":"123","title":"Emby Latest","type":"电影"}]"#)
    HomeContinueWatchingURLProtocol.stub.setMediaDetailBody(
      path: "/api/v1/media/123",
      #"{"tmdb_id":123,"source":"themoviedb","media_id":"123","title":"Emby Latest","type":"电影","poster_path":"https://image.tmdb.org/t/p/original/latest-poster.jpg"}"#)

    viewModel.loadPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: false)
    try await waitUntil { viewModel.posterFallbackURL(for: item, server: "emby") != nil }

    // 切为非超管权限后刷新：两行都应清空各自的补图缓存。
    let nonAdmin = Token(
      access_token: "non-admin-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: 1,
      user_name: "normal",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://home-continue-watching.local",
      token: nonAdmin.access_token,
      currentUser: nonAdmin
    )
    await viewModel.refreshData()

    XCTAssertTrue(viewModel.latestMedia.isEmpty)
    XCTAssertNil(viewModel.posterFallbackURL(for: item, server: "emby"), "清空最近添加时应同步清掉补图缓存")
  }

  /// 补图写回必须在状态变更前发出 `objectWillChange`，满足 ObservableObject 契约。
  func testPosterFallbackPublishesObjectWillChangeBeforeMutation() async throws {
    let service = makeService()
    let viewModel = HomeViewModel(apiService: service)
    await viewModel.refreshData()

    let item = try XCTUnwrap(viewModel.continueWatching.first)
    HomeContinueWatchingURLProtocol.stub.setMediaSearchBody(
      #"[{"tmdb_id":209867,"source":"themoviedb","media_id":"209867","title":"某剧","type":"电视剧","year":"2024"}]"#)
    HomeContinueWatchingURLProtocol.stub.setMediaDetailBody(
      path: "/api/v1/media/209867",
      #"{"tmdb_id":209867,"source":"themoviedb","media_id":"209867","title":"某剧","type":"电视剧","backdrop_path":"https://image.tmdb.org/t/p/original/cw-backdrop.jpg"}"#)

    var observedURLAtWillChange: [URL?] = []
    let cancellable = viewModel.objectWillChange.sink {
      observedURLAtWillChange.append(viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby"))
    }
    defer { cancellable.cancel() }

    viewModel.loadContinueWatchingPosterFallback(for: item, server: "emby")
    XCTAssertEqual(requestCount(path: "/api/v1/media/search"), 0, "缺图不得单独触发标题识别")
    await viewModel.focusCard(item, server: "emby", origin: nil, resume: true)
    try await waitUntil {
      viewModel.continueWatchingPosterFallbackURL(for: item, server: "emby") != nil
    }

    XCTAssertEqual(observedURLAtWillChange.count, 1)
    XCTAssertNil(observedURLAtWillChange.first ?? nil, "objectWillChange 必须在写回新 URL 之前发出")
  }

  /// 源码守卫（只证明接线，不代表 UI 行为）：卡片必须同时拿到兜底 URL 和缺图回调，否则补图永远不会发生。
  func testContinueWatchingCardWiresFallbackInSource() throws {
    let source = try Self.homeViewSource()
    let start = try XCTUnwrap(source.range(of: "private func continueWatchingCard("))
    let body = source[start.upperBound...]
    let end = try XCTUnwrap(body.range(of: "\n  }"))
    let call = body[..<end.lowerBound]
    XCTAssertTrue(call.contains("ContinueWatchingCard("))
    XCTAssertTrue(call.contains("fallbackURL: images.fallback"), "缺图时要有替代图")
    let callback = try XCTUnwrap(call.range(of: "onImageUnavailable:"))
    XCTAssertTrue(call[callback.upperBound...].contains("loadContinueWatchingPosterFallback("), "缺图时要能触发补图")
  }

  /// 刷新信号的接线（源码守卫，不代表真机验收）：数据刷新等进度写回完成，焦点恢复仍用播放器刚关那个信号。
  func testContinueWatchingRefreshWaitsForProgressWriteBackInSource() throws {
    let source = try Self.homeViewSource()
    let rowStart = try XCTUnwrap(source.range(of: "private struct MediaSectionView"))
    let page = String(source[..<rowStart.lowerBound])
    let row = String(source[rowStart.lowerBound...])

    XCTAssertTrue(
      page.contains(".onReceive(apiService.sessionScope.playbackCoordinator.watchStateUpdates)"),
      "数据刷新要等停止上报和进度写回发完")
    XCTAssertTrue(page.contains("await viewModel.refreshContinueWatching()"))
    XCTAssertFalse(
      page.contains(".onChange(of: playbackEndedGeneration)"),
      "播放器刚关时进度还没写回媒体服务器，那时读会拿到旧进度，而这一行不跟轮询")
    XCTAssertTrue(row.contains(".playbackFocusReturn("), "焦点恢复仍用播放器刚关那个信号（共享的起播焦点交接）")
  }

  private static func homeViewSource() throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    return try String(
      contentsOf: root.appendingPathComponent("MoviePilot-TV/Views/Pages/HomeView.swift"), encoding: .utf8)
  }
}

private enum HomePlayingResult {
  case success
  case successEmpty
  case httpStatus500
  case networkError
  case cancelled
  /// 业务 403，按 MoviePilot `localized_http_exception_handler` 真实响应体返回 `{"success": false, "message": ...}`。
  /// `/user/current` 照常成功，APIService 判为 `confirmedForbidden`。
  case forbidden(String)
}

private enum HomeLatestRowResult {
  case success
  case empty
}

private struct HomePlayingRequest: Equatable {
  let path: String
  let server: String?
  let count: String?
}

private final class HomeContinueWatchingURLProtocolStub: @unchecked Sendable {
  private let lock = NSLock()
  private var requests: [HomePlayingRequest] = []
  private var playingResults: [String: HomePlayingResult] = [:]
  private var playingBodies: [String: String] = [:]
  private var latestResults: [String: HomeLatestRowResult] = [:]
  /// 每台服务器第一次 playing 请求的门：用来造「旧请求慢、新请求快」的并发场景。
  private var playingFirstGates: [String: DispatchSemaphore] = [:]
  private var playingSeen: Set<String> = []
  private var configGate: DispatchSemaphore?
  private var configFails = false
  private var serversBody: String?
  private var mediaSearchBody: String?
  private var mediaDetailBodies: [String: String] = [:]

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    requests = []
    playingResults = ["emby": .success, "jellyfin": .success]
    playingBodies = [:]
    latestResults = [:]
    playingFirstGates = [:]
    playingSeen = []
    configGate = nil
    configFails = false
    serversBody = nil
    mediaSearchBody = nil
    mediaDetailBodies = [:]
  }

  func setMediaSearchBody(_ json: String) {
    lock.lock()
    defer { lock.unlock() }
    mediaSearchBody = json
  }

  /// 搜索识别只请求一次：取走后就按未命中处理，用来断言同一身份不会重复识别。
  func takeMediaSearchBody() -> String? {
    lock.lock()
    defer { lock.unlock() }
    let body = mediaSearchBody
    mediaSearchBody = nil
    return body
  }

  func setMediaDetailBody(path: String, _ json: String) {
    lock.lock()
    defer { lock.unlock() }
    mediaDetailBodies[path] = json
  }

  func mediaDetailBody(for path: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return mediaDetailBodies[path]
  }

  func setServersBody(_ json: String) {
    lock.lock()
    defer { lock.unlock() }
    serversBody = json
  }

  func takeServersBody() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return serversBody
  }

  func setPlayingBody(server: String, _ json: String) {
    lock.lock()
    defer { lock.unlock() }
    playingBodies[server] = json
  }

  func gateFirstPlaying(server: String, _ gate: DispatchSemaphore) {
    lock.lock()
    defer { lock.unlock() }
    playingSeen.remove(server)
    playingFirstGates[server] = gate
  }

  func setConfigFails(_ fails: Bool) {
    lock.lock()
    defer { lock.unlock() }
    configFails = fails
  }

  func configShouldFail() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return configFails
  }

  func gateNextConfigRead(_ gate: DispatchSemaphore) {
    lock.lock()
    defer { lock.unlock() }
    configGate = gate
  }

  func takeConfigGate() -> DispatchSemaphore? {
    lock.lock()
    defer { lock.unlock() }
    let gate = configGate
    configGate = nil
    return gate
  }

  /// 请求到达时就定格结果和响应体（慢请求返回的是它出发时的数据），门只推迟响应。
  func beginPlayingResponse(
    for server: String
  ) -> (result: HomePlayingResult, body: String?, gate: DispatchSemaphore?) {
    lock.lock()
    defer { lock.unlock() }
    let first = !playingSeen.contains(server)
    playingSeen.insert(server)
    let gate = first ? playingFirstGates.removeValue(forKey: server) : nil
    return (playingResults[server] ?? .successEmpty, playingBodies[server], gate)
  }

  func setPlayingResult(server: String, _ result: HomePlayingResult) {
    lock.lock()
    defer { lock.unlock() }
    playingResults[server] = result
  }

  func setLatestResult(server: String, _ result: HomeLatestRowResult) {
    lock.lock()
    defer { lock.unlock() }
    latestResults[server] = result
  }

  func latestResult(for server: String) -> HomeLatestRowResult {
    lock.lock()
    defer { lock.unlock() }
    return latestResults[server] ?? .empty
  }

  func record(_ request: HomePlayingRequest) {
    lock.lock()
    defer { lock.unlock() }
    requests.append(request)
  }

  func requestQueries() -> [HomePlayingRequest] {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }
}

private final class HomeContinueWatchingURLProtocol: URLProtocol {
  static let stub = HomeContinueWatchingURLProtocolStub()
  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [HomeContinueWatchingURLProtocol.self]
    return URLSession(configuration: configuration)
  }()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "home-continue-watching-tests.local" || request.url?.host == "emby.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    // 直连媒体服务器不可用，继续观看仍能按标题识别。避免向局域网发出真实请求。
    if url.host == "emby.local" {
      client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      return
    }
    let server = queryItem(named: "server", in: url)
    Self.stub.record(
      HomePlayingRequest(path: url.path, server: server, count: queryItem(named: "count", in: url)))

    switch url.path {
    case "/api/v1/system/setting/MediaServers" where Self.stub.configShouldFail():
      respond(statusCode: 500, body: #"{"message":"server unavailable"}"#)
    case "/api/v1/system/setting/MediaServers":
      respond(
        statusCode: 200,
        body: Self.stub.takeServersBody() ?? Self.serversBody(jellyfinEnabled: true),
        after: Self.stub.takeConfigGate()
      )
    case "/api/v1/mediaserver/clients":
      respond(statusCode: 200, body: #"[{"name":"emby","type":"emby"}]"#)
    case "/api/v1/mediaserver/playing":
      let name = server ?? ""
      let snapshot = Self.stub.beginPlayingResponse(for: name)
      switch snapshot.result {
      case .success:
        respond(
          statusCode: 200, body: snapshot.body ?? Self.playingItems(server: name), after: snapshot.gate)
      case .successEmpty:
        respond(statusCode: 200, body: "[]")
      case .httpStatus500:
        respond(statusCode: 500, body: #"{"message":"server unavailable"}"#)
      case .networkError:
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      case .cancelled:
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
      case .forbidden(let message):
        let body = try! JSONSerialization.data(
          withJSONObject: ["success": false, "message": message, "data": NSNull()])
        respond(statusCode: 403, body: String(decoding: body, as: UTF8.self))
      }
    case "/api/v1/user/current":
      // 403 后 APIService 用它核对 token：与测试登录的管理员一致，token 仍有效。
      respond(
        statusCode: 200,
        body:
          #"{"id":7,"name":"cw-admin","is_superuser":true,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
      )
    case "/api/v1/mediaserver/latest":
      switch Self.stub.latestResult(for: server ?? "") {
      case .success:
        respond(
          statusCode: 200,
          body: #"[{"id":"\#(server ?? "")-latest","title":"Emby Latest","server_type":"\#(server ?? "")"}]"#)
      case .empty:
        respond(statusCode: 200, body: "[]")
      }
    case "/api/v1/media/search":
      respond(statusCode: 200, body: Self.stub.takeMediaSearchBody() ?? "[]")
    case "/api/v1/media/recognize":
      // 与 default 一致：识别接口没有桩时按未命中处理。
      respond(statusCode: 200, body: "[]")
    case let path where path.hasPrefix("/api/v1/media/"):
      respond(statusCode: 200, body: Self.stub.mediaDetailBody(for: path) ?? "[]")
    default:
      respond(statusCode: 200, body: "[]")
    }
  }

  override func stopLoading() {}

  static func serversBody(jellyfinEnabled: Bool) -> String {
    #"{"value":[{"name":"emby","type":"emby","enabled":true,"config":{"host":"http://emby.local","apikey":"k"}},{"name":"jellyfin","type":"jellyfin","enabled":\#(jellyfinEnabled)}]}"#
  }

  private static func playingItems(server: String) -> String {
    if server == "emby" {
      return
        #"[{"id":"e1","item_id":"e1","title":"某剧","type":"电视剧","subtitle":"S2:5 - 集名","percent":45.5,"server_type":"emby"}]"#
    }
    return
      #"[{"id":"j1","item_id":"j1","title":"某片","type":"电影","subtitle":"2024","percent":10,"server_type":"jellyfin"}]"#
  }

  private func queryItem(named name: String, in url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .first { $0.name == name }?
      .value
  }

  /// 等门放行再回包。在别的队列上等，不卡住加载线程上排在后面的其他请求。
  private func respond(statusCode: Int, body: String, after gate: DispatchSemaphore?) {
    guard let gate else { return respond(statusCode: statusCode, body: body) }
    DispatchQueue.global().async {
      _ = gate.wait(timeout: .now() + 10)
      self.respond(statusCode: statusCode, body: body)
    }
  }

  private func respond(statusCode: Int, body: String) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
/// 补图缓存的去重、身份切换、写回和清理。两行补图共用这段时序，单独钉住。
@MainActor
final class ImageFallbackStoreTests: XCTestCase {
  private struct TestIdentity: Equatable {
    let id: String
  }

  private func url(_ name: String) -> URL {
    URL(string: "https://image.local/\(name).jpg")!
  }

  func testSameIdentityFoundOnce() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let identity = TestIdentity(id: "1")
    let ticket = try XCTUnwrap(store.beginLoad(key: "k", identity: identity))
    XCTAssertTrue(store.apply(url: url("a"), for: ticket))
    XCTAssertEqual(store.url(for: "k"), url("a"))
    XCTAssertNil(store.beginLoad(key: "k", identity: identity), "同一身份已有图就不再找")
  }

  func testChangedIdentityResolvesAgainAndNilClears() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let first = try XCTUnwrap(store.beginLoad(key: "k", identity: TestIdentity(id: "1")))
    XCTAssertTrue(store.apply(url: url("a"), for: first))

    let second = try XCTUnwrap(
      store.beginLoad(key: "k", identity: TestIdentity(id: "2")), "身份变了要按新身份重找")
    XCTAssertTrue(store.apply(url: nil, for: second))
    XCTAssertNil(store.url(for: "k"))
  }

  func testUnchangedResultDoesNotRedraw() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let ticket = try XCTUnwrap(store.beginLoad(key: "k", identity: TestIdentity(id: "1")))
    XCTAssertTrue(store.apply(url: url("a"), for: ticket))
    XCTAssertFalse(store.apply(url: url("a"), for: ticket), "结果没变不重复通知")
  }

  func testStaleIdentityResultIsDropped() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let old = try XCTUnwrap(store.beginLoad(key: "k", identity: TestIdentity(id: "1")))
    XCTAssertNotNil(store.beginLoad(key: "k", identity: TestIdentity(id: "2")))
    XCTAssertFalse(store.apply(url: url("stale"), for: old), "旧身份的结果不写回")
    XCTAssertNil(store.url(for: "k"))
  }

  /// 清掉后同一身份马上重找：清图前发出、晚返回的那次不能把旧图写回，也不能盖掉重找的结果。
  func testForgottenLoadCannotWriteBackEvenWithSameIdentity() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let identity = TestIdentity(id: "1")
    let stale = try XCTUnwrap(store.beginLoad(key: "k", identity: identity))
    XCTAssertTrue(store.forget { $0 == identity })
    let fresh = try XCTUnwrap(store.beginLoad(key: "k", identity: identity))

    XCTAssertFalse(store.apply(url: url("wrong"), for: stale), "清图前的取图作废")
    XCTAssertNil(store.url(for: "k"))
    XCTAssertTrue(store.apply(url: url("right"), for: fresh))
    XCTAssertFalse(store.apply(url: url("wrong"), for: stale))
    XCTAssertEqual(store.url(for: "k"), url("right"))
  }

  func testClearDropsStateAndAllowsLoadingAgain() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let identity = TestIdentity(id: "1")
    let ticket = try XCTUnwrap(store.beginLoad(key: "k", identity: identity))
    XCTAssertTrue(store.apply(url: url("a"), path: "/a.jpg", for: ticket))
    XCTAssertEqual(store.path(for: "k"), "/a.jpg")
    store.clear()
    XCTAssertNil(store.url(for: "k"))
    XCTAssertNil(store.path(for: "k"))
    XCTAssertNotNil(store.beginLoad(key: "k", identity: identity), "clear 后可以重新找")
    XCTAssertFalse(store.apply(url: url("a"), for: ticket), "clear 前的取图写不回")
  }

  func testPathTracksRawSourceAndClearsWithNilURL() throws {
    var store = ImageFallbackStore<TestIdentity>()
    let ticket = try XCTUnwrap(store.beginLoad(key: "k", identity: TestIdentity(id: "1")))
    XCTAssertTrue(store.apply(url: url("a"), path: "/first.jpg", for: ticket))
    XCTAssertEqual(store.path(for: "k"), "/first.jpg")
    XCTAssertFalse(store.apply(url: url("a"), path: "/first.jpg", for: ticket))
    XCTAssertTrue(store.apply(url: url("a"), path: "/second.jpg", for: ticket))
    XCTAssertEqual(store.path(for: "k"), "/second.jpg")
    XCTAssertTrue(store.apply(url: url("a"), path: "", for: ticket))
    XCTAssertNil(store.path(for: "k"), "空路径不会写入原始路径缓存")
    XCTAssertTrue(store.apply(url: nil, path: "/ignored.jpg", for: ticket))
    XCTAssertNil(store.path(for: "k"))
  }
}

/// 剧照加载失败且补图为空时，卡片重新进入图片窗口要再次请求补图。
final class ContinueWatchingCardFallbackTests: XCTestCase {
  func testNeedsFallbackRequestCoversFailedStillAndMissingFallback() {
    let still = URL(string: "https://example.com/still.jpg")
    let fallback = URL(string: "https://example.com/fallback.jpg")

    XCTAssertTrue(
      ContinueWatchingCard.needsFallbackRequest(
        stillURL: nil, imageLoadFailed: false, fallbackURL: nil, loadsImage: true),
      "没有剧照地址时要找补图"
    )
    XCTAssertTrue(
      ContinueWatchingCard.needsFallbackRequest(
        stillURL: still, imageLoadFailed: true, fallbackURL: nil, loadsImage: true),
      "剧照地址存在但加载失败、补图仍为空时，重新进入窗口要再试"
    )
    XCTAssertFalse(
      ContinueWatchingCard.needsFallbackRequest(
        stillURL: still, imageLoadFailed: false, fallbackURL: nil, loadsImage: true),
      "剧照还没失败，不要提前找补图"
    )
    XCTAssertFalse(
      ContinueWatchingCard.needsFallbackRequest(
        stillURL: still, imageLoadFailed: true, fallbackURL: fallback, loadsImage: true),
      "已有补图不再重复请求"
    )
    XCTAssertFalse(
      ContinueWatchingCard.needsFallbackRequest(
        stillURL: still, imageLoadFailed: true, fallbackURL: nil, loadsImage: false),
      "不在图片窗口时不请求"
    )
  }
}

private extension DispatchSemaphore {
  /// 在后台等门，不阻塞调用方的 MainActor。
  func waitAsync() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        self.wait()
        continuation.resume()
      }
    }
  }
}
