import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MediaPreloadPermissionTests: XCTestCase {
  func testNavigatedDetailRetriesPastPreloadLimitWithoutPublishingCardSeasons() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    configureStandardSubscriber(service)

    let cardSeasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(#"[{"season_number":7}]"#.utf8))
    let media = MediaInfo(tmdb_id: 125, title: "卡片标题", type: "电视剧", season_info: cardSeasons)
    let preloader = service.mediaPreloader
    let owner = UUID()
    let task = try XCTUnwrap(preloader.acquireNavigation(for: media, owner: owner))
    defer { preloader.tearDown() }

    try await waitUntil("前台详情进入第 1 次重试") { task.detailRetryNumber == 1 }
    XCTAssertNil(task.fullDetail)
    XCTAssertNil(task.seasonViewModel)
    XCTAssertFalse(task.isDetailReady)
    XCTAssertFalse(stub.requestPaths().contains("/api/v1/mediaserver/notexists"))

    try await waitUntil("前台详情进入第 2 次重试", timeoutNanoseconds: 4_000_000_000) {
      task.detailRetryNumber == 2
    }
    try await waitUntil("前台详情进入第 3 次重试", timeoutNanoseconds: 5_000_000_000) {
      task.detailRetryNumber == 3
    }

    try await waitUntil("前台详情跨过预载上限后恢复", timeoutNanoseconds: 14_000_000_000) {
      task.isDetailReady && task.isSeasonDataLoaded
    }
    XCTAssertEqual(task.fullDetail?.title, "完整详情")
    XCTAssertEqual(task.seasonViewModel?.seasonInfos.compactMap(\.season_number), [2, 3])
    XCTAssertNil(task.detailRetryNumber)
    XCTAssertFalse(task.isDetailFailed)
  }

  func testNavigatedDetailStopsOnClientErrorAndExplainsReason() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    configureStandardSubscriber(service)

    let media = MediaInfo(tmdb_id: 126, title: "不存在的详情", type: "电视剧")
    let preloader = service.mediaPreloader
    let task = try XCTUnwrap(preloader.acquireNavigation(for: media, owner: UUID()))
    defer { preloader.tearDown() }

    try await waitUntil("4xx 直接终止") { task.isDetailFailed }
    XCTAssertNil(task.detailRetryNumber)
    XCTAssertEqual(task.detailFailureReason, "Not Found")
    try await Task.sleep(for: .milliseconds(1700))
    XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/126" }.count, 1)
    XCTAssertTrue(preloader.preload(for: media) === task, "仍被导航持有的终态任务不重建")
  }

  func testDetailUsesHTTPStatusInsteadOfBusinessMessageForRetries() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    configureStandardSubscriber(service)
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }

    for status in [200, 404, 408, 429, 500, 502] {
      let id = 1000 + status
      let media = MediaInfo(tmdb_id: id, title: "测试影片", type: "电影")
      let task = try XCTUnwrap(preloader.acquireNavigation(for: media, owner: UUID()))
      try await waitUntil("详情重试或结束", timeoutNanoseconds: 4_000_000_000) {
        task.isDetailFailed || task.isDetailReady
      }
      let retries = [408, 429, 500, 502].contains(status)
      XCTAssertEqual(task.isDetailFailed, !retries)
      XCTAssertEqual(task.fullDetail?.title, retries ? "恢复后的详情" : nil)
      if status == 200 { XCTAssertEqual(task.detailFailureReason, "500: 无法识别影片") }
      XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/\(id)" }.count, retries ? 2 : 1)
    }
  }

  func testReadRetryDoesNotClassifyEveryTransportErrorAsTemporary() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    configureStandardSubscriber(service)
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()

    for code: URLError.Code in [.serverCertificateUntrusted, .secureConnectionFailed, .badServerResponse] {
      stub.failNext("/api/v1/dashboard/storage", with: code)
      do {
        _ = try await service.fetchStorage()
        XCTFail("传输失败不应返回存储数据")
      } catch let error as APIError {
        guard case .networkError(let cause) = error else { return XCTFail("\(error)") }
        XCTAssertEqual((cause as? URLError)?.code, code)
        XCTAssertFalse(error.isTemporary, "\(code)")
        XCTAssertNil(error.temporaryFailure)
        XCTAssertNil(VerificationFailure(error))
      }
    }

    stub.failNext("/api/v1/media/456", with: .serverCertificateUntrusted)
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let media = MediaInfo(tmdb_id: 456, title: "卡片", type: "电影")
    let task = try XCTUnwrap(preloader.acquireNavigation(for: media, owner: UUID()))
    try await waitUntil("详情重试结束", timeoutNanoseconds: 4_000_000_000) {
      task.isDetailReady || task.isDetailFailed
    }
    XCTAssertEqual(task.fullDetail?.title, "Limited Movie")
    XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/456" }.count, 2)

    stub.failNext("/api/v1/media/groups/123", with: .badServerResponse)
    let catalog = EpisodeGroupCatalog(apiService: service)
    try await catalog.load(tmdbID: 123, apiService: service)
    XCTAssertTrue(catalog.hasOnlyDefaultOrder)
    XCTAssertFalse(catalog.hasLoadFailed)
    XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/groups/123" }.count, 2)
  }

  func testDetailRetryPolicySeparatesTransientAndPermanentErrors() {
    let retryable: [Error] = [
      CancellationError(),
      APIError.networkError(URLError(.timedOut)),
      APIError.httpStatus(statusCode: 502, message: nil),
      APIError.httpStatus(statusCode: 500, message: nil),
      APIError.httpStatus(statusCode: 429, message: nil),
    ]
    for error in retryable {
      XCTAssertTrue(MediaPreloadTask.canRetryDetail(after: error), "\(error)")
    }
    let permanent: [Error] = [
      APIError.networkError(URLError(.cancelled)),
      APIError.networkError(CancellationError()),
      APIError.invalidURL,
      APIError.decodingError(URLError(.cannotDecodeContentData)),
      APIError.authenticationChallenge(statusCode: 403, message: "无权访问"),
      APIError.credentialsRejected,
      APIError.mfaUnsupported,
      APIError.unauthorized,
      APIError.unknown,
      APIError.httpStatus(statusCode: 404, message: nil),
      APIError.httpStatus(statusCode: 422, message: nil),
      APIError.serverMessage("500 部影片未识别"),
      APIError.serverMessage("Request failed"),
    ]
    for error in permanent {
      XCTAssertFalse(MediaPreloadTask.canRetryDetail(after: error), "\(error)")
    }
    XCTAssertEqual(
      MediaPreloadTask.detailFailureReason(for: APIError.authenticationChallenge(statusCode: 403, message: nil)),
      "HTTP 403"
    )
  }

  func testPoppingRetryingDetailReactivatesSourceAndCancelsRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    configureStandardSubscriber(service)

    let preloader = service.mediaPreloader
    let navigation = ImageNavigationCoordinator(apiService: service)
    navigation.setStackForeground(true)
    let source = navigation.push(ResourceSearchRequest(
      keyword: "来源页面", type: nil, area: nil, title: nil,
      year: nil, season: nil, mediaInfo: nil, sites: nil
    ))
    let sourceLifecycle = navigation.lifecycle(for: source)
    let media = MediaInfo(tmdb_id: 125, title: "待重试详情", type: "电视剧")
    let detail = navigation.push(media)
    let detailLifecycle = navigation.lifecycle(for: detail)
    let task = try XCTUnwrap(navigation.preloadTask(for: detail))
    defer { preloader.tearDown() }
    try await waitUntil("详情进入重试") { task.detailRetryNumber == 1 }
    XCTAssertEqual(sourceLifecycle.phase, .adjacent)

    navigation.path.removeLast()

    XCTAssertEqual(navigation.topEntryID, source.id)
    XCTAssertEqual(sourceLifecycle.phase, .active)
    XCTAssertTrue(detailLifecycle.isRemoved)
    XCTAssertTrue(preloader.isFocusPreloadSuppressed(for: media.id, stackID: navigation.id))

    try await Task.sleep(for: .milliseconds(1600))
    XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/125" }.count, 1)
    XCTAssertNil(task.fullDetail)
    XCTAssertNil(preloader.getTask(for: media))
  }

  func testRestrictedUserTvDetailDoesNotWaitForHiddenSeasonRow() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let preloadTask = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 123, title: "Limited Show", type: "电视剧"),
      apiService: service
    )
    let viewModel = MediaDetailViewModel(
      detail: MediaInfo(tmdb_id: 123, title: "Limited Show", type: "电视剧"),
      apiService: service
    )
    viewModel.preloadTask = preloadTask

    viewModel.applyFullDetail(
      MediaInfo(tmdb_id: 123, title: "Limited Show", type: "电视剧")
    )

    try await waitUntil("first row ready without hidden season row") {
      viewModel.isFirstRowReady
    }
  }

  func testRestrictedUserTvPreloadDoesNotRequestSeasonSubscriptionState() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 123, title: "Limited Show", type: "电视剧"),
      apiService: service
    )
    task.start()

    try await waitUntil("detail ready") {
      task.isDetailReady
    }
    try await Task.sleep(nanoseconds: 300_000_000)

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/mediaserver/notexists"))
    XCTAssertFalse(paths.containsSubscribeListPath)
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/tmdb/123/") })
    XCTAssertNil(task.seasonViewModel)
    XCTAssertFalse(task.isSeasonDataLoaded)
  }

  func testPreloadWarmsEpisodesForSimplifiedSingleSeasonOnly() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    for enabled in [true, false] {
      stub.reset()
      let suite = "SingleSeasonPreload.\(UUID())"
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let service = APIService.testingInstance(defaults: defaults)
      configureStandardSubscriber(service)
      SystemViewModel(apiService: service).simplifySingleSeason = enabled
      let task = MediaPreloadTask(
        partialMedia: MediaInfo(tmdb_id: 127, title: "单季详情", type: "电视剧"), apiService: service)
      task.start()
      defer { task.cancel() }
      try await waitUntil("季订阅状态") { task.isSeasonDataLoaded }
      if enabled {
        try await waitUntil("集行预览") { stub.requestPaths().contains("/api/v1/tmdb/127/2") }
        XCTAssertEqual(task.seasonViewModel?.detailSeasonPresentation().singleSeason?.season_number, 2)
      } else {
        XCTAssertEqual(task.seasonViewModel?.detailSeasonPresentation(), .shelf)
      }
      XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/groups/127" }.count, enabled ? 1 : 0)
      XCTAssertEqual(stub.requestPaths().filter { $0.hasPrefix("/api/v1/tmdb/127/") }.count, enabled ? 1 : 0)
    }
  }

  func testSingleSeasonActionStopsWhen340RequiresTVPermission() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    let api = APIService.isolatedTestingInstance()
    configureStandardSubscriber(api, features: ["subscribe.tv": false, "subscribe.movie": true])
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    let task = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 127, title: "单季详情", type: "电视剧"), apiService: api)
    task.start()
    defer { task.cancel() }
    try await waitUntil("单季订阅就绪") {
      task.isSeasonDataLoaded && task.seasonViewModel?.detailSeasonPresentation().singleSeason != nil
    }
    let seasons = try XCTUnwrap(task.seasonViewModel)
    let season = try XCTUnwrap(seasons.detailSeasonPresentation().singleSeason)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    XCTAssertTrue(api.accessPolicy.canSubscribe)
    XCTAssertNil(task.seasonViewModel)
    XCTAssertNil(seasons.detailSeasonPresentation().singleSeason)
    XCTAssertNil(seasons.startSeasonAction(season: season, isSubscribed: false, isCurrent: { true }))
  }

  func testSamePreloadResumesSeasonAndMovieChecksWhenOldVersionIsConfirmed() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    let api = APIService.isolatedTestingInstance()
    configureStandardSubscriber(api, features: ["subscribe.tv": false, "subscribe.movie": false])
    let old = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    api.settingsForTesting = old
    var pending = api.session
    pending.backendVersion = pending.backendVersion.pending
    api.installBaseSettings(nil, state: pending, failure: nil)

    let show = MediaPreloadTask(partialMedia: MediaInfo(tmdb_id: 124, title: "预览剧集", type: "电视剧"), apiService: api)
    let movie = MediaPreloadTask(partialMedia: MediaInfo(tmdb_id: 456, title: "电影", type: "电影"), apiService: api)
    show.start()
    movie.start()
    defer { show.cancel(); movie.cancel() }
    try await waitUntil("待核实时只预览剧集") {
      stub.requestPaths().contains("/api/v1/tmdb/124/2") && movie.isSubscribed == false
    }
    XCTAssertNil(show.seasonViewModel)
    XCTAssertFalse(stub.requestPaths().containsSubscribeListPath)
    XCTAssertFalse(stub.requestPaths().contains { $0.hasPrefix("/api/v1/subscribe/media/") })

    api.settingsForTesting = old
    try await waitUntil("同一详情补查分季和电影订阅状态") {
      show.isSeasonDataLoaded && movie.hasFinishedDirectSubscriptionCheck
    }
    let original = try XCTUnwrap(show.seasonViewModel)
    XCTAssertEqual(original.seasonInfos.count, 3)
    XCTAssertTrue(stub.requestPaths().containsSubscribeListPath)
    XCTAssertTrue(stub.requestPaths().contains { $0.hasPrefix("/api/v1/subscribe/media/") })
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.9")
    XCTAssertTrue(show.seasonViewModel === original)

    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    XCTAssertNil(show.seasonViewModel)
    XCTAssertFalse(show.isSeasonDataLoaded)
    api.settingsForTesting = old
    try await waitUntil("重新获得权限后更新分季") { show.isSeasonDataLoaded }
    XCTAssertFalse(show.seasonViewModel === original)
    XCTAssertEqual(stub.requestPaths().filter { $0 == "/api/v1/media/124" }.count, 1)
  }

  func testCancelledPreloadDoesNotResumeSeasonCheckAfterVersionConfirmation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    stub.reset()
    let api = APIService.isolatedTestingInstance()
    configureStandardSubscriber(api, features: ["subscribe.tv": false])
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    let show = MediaPreloadTask(partialMedia: MediaInfo(tmdb_id: 124, title: "预览剧集", type: "电视剧"), apiService: api)
    show.start()
    try await waitUntil("受限时预览剧集") { stub.requestPaths().contains("/api/v1/tmdb/124/2") }
    show.cancel()
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertNil(show.seasonViewModel)
    XCTAssertFalse(stub.requestPaths().containsSubscribeListPath)
  }

  func testPreloadWarmsOneSeasonOnlyWhenEpisodesAreTheFirstRow() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }
    let stub = MediaPreloadPermissionURLProtocol.stub
    let episodePath = "/api/v1/tmdb/124/1"

    for (canSubscribe, tvDisabled) in [(false, false), (true, false), (false, true)] {
      stub.reset()
      let service = APIService.isolatedTestingInstance()
      let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
      defer { snapshot.restore(to: service) }
      if canSubscribe || tvDisabled {
        configureStandardSubscriber(service, features: ["subscribe.tv": !tvDisabled])
        service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
      } else {
        configureLimitedUser(service)
      }
      let cardSeasons = try JSONDecoder().decode(
        [TmdbSeason].self, from: Data(#"[{"season_number":1}]"#.utf8)
      )
      let task = MediaPreloadTask(
        partialMedia: MediaInfo(
          tmdb_id: 124, title: "预览剧集", type: "电视剧", season: 1, season_info: cardSeasons
        ),
        apiService: service
      )
      task.start()
      defer { task.cancel() }

      if canSubscribe {
        try await waitUntil("分季订阅行已就绪") { task.isSeasonDataLoaded }
        XCTAssertEqual(task.seasonViewModel?.seasonInfos.count, 3)
        XCTAssertFalse(stub.requestPaths().contains { $0.hasPrefix("/api/v1/tmdb/124/") })
      } else {
        try await waitUntil("剧集首行已发起预载") { stub.requestPaths().contains(episodePath) }
        let episodes = try await service.fetchTmdbEpisodes(tmdbID: 124, season: 1, episodeGroup: nil)
        XCTAssertEqual(episodes.map(\.name), ["第一季第一集"])
        XCTAssertEqual(stub.requestPaths().filter { $0.hasPrefix("/api/v1/tmdb/124/") }, [episodePath])
      }
    }
  }

  func testRestrictedSeasonStatusRefreshDoesNotRequestSubscribeSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 123, title: "Limited Show", type: "电视剧"),
      apiService: service
    )

    let didRefresh = await viewModel.checkSubscriptionStatus(forceRefresh: true)

    XCTAssertFalse(didRefresh)
    XCTAssertTrue(viewModel.seasonSubscriptions.isEmpty)
    XCTAssertTrue(viewModel.subscribedSeasons.isEmpty)
    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.containsSubscribeListPath)
  }

  func testRestrictedUserMoviePreloadDoesNotRequestSubscriptionLookup() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 456, title: "Limited Movie", type: "电影"),
      apiService: service
    )
    task.start()

    try await waitUntil("detail ready") {
      task.isDetailReady
    }
    try await Task.sleep(nanoseconds: 300_000_000)

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/subscribe/media/") })
  }

  func testFailedTMDBRecognitionFromFallbackSourceFinishesLoadingState() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(
        mediaid_prefix: "bangumi",
        media_id: "987",
        title: "无法识别的 Bangumi 条目",
        type: "电视剧"
      ),
      apiService: service
    )
    task.start()
    defer { task.cancel() }

    try await waitUntil("TMDB recognition finishes") {
      task.isTmdbRecognitionFinished && task.isDetailReady
    }

    XCTAssertNil(task.tmdbId)
    XCTAssertEqual(task.fullDetail?.bangumi_id, 987)
  }

  // MARK: - F-221：partial 跳过识别后，full detail 补出 douban 身份须重评并落定终态

  func testFullDetailAddedDoubanIdentitySettlesRecognitionWhenNoMatch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(
        mediaid_prefix: "custom",
        media_id: "fixture-221a",
        title: "AAA 无法识别的自定义条目",
        type: "电视剧"
      ),
      apiService: service
    )
    task.start()
    defer { task.cancel() }

    // 修复前：partial custom（canJumpToTMDB=false）跳过识别，finished 永不落定 → 此处超时失败。
    // full detail 补出 douban_id 后补识别并落定 finished，Header TMDB 按钮不再永久转圈。
    try await waitUntil("full-detail douban recognition settles to finished") {
      task.isDetailReady && task.isTmdbRecognitionFinished
    }

    XCTAssertNil(task.tmdbId)
    XCTAssertEqual(task.fullDetail?.douban_id, "db-221a")
  }

  func testFullDetailAddedDoubanIdentityRecognitionPopulatesTmdbId() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureLimitedUser(service)

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(
        mediaid_prefix: "custom",
        media_id: "fixture-221b",
        title: "BBB 可识别的自定义条目",
        type: "电视剧"
      ),
      apiService: service
    )
    task.start()
    defer { task.cancel() }

    // 补识别命中 search（BBB → tmdb 221）时填值，Header 按钮直接可跳。
    try await waitUntil("full-detail douban recognition fills tmdbId") {
      task.isDetailReady && task.isTmdbRecognitionFinished && task.tmdbId == 221
    }

    XCTAssertEqual(task.tmdbId, 221)
    XCTAssertEqual(task.fullDetail?.douban_id, "db-221b")
  }

  func testSubscriptionHandlerDoesNotOpenSheetWhenLookupFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    MediaPreloadPermissionURLProtocol.stub.setSubscriptionLookupStatusCode(500)
    configureStandardSubscriber(service)

    let handler = SubscriptionHandler(apiService: service)
    handler.handleSubscribe(
      MediaInfo(tmdb_id: 456, title: "查询失败", type: "电影"),
      expectedSubscribed: false
    )

    try await waitUntil("subscription handler finishes lookup") {
      handler.editorRequest != nil || handler.notificationSerial > 0
    }
    XCTAssertNil(handler.editorRequest)
    XCTAssertEqual(handler.notificationMessage, "服务器暂时不可用，请稍后再试")
  }

  func testMoviePreloadKeepsKnownSubscriptionStateWhenLookupFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    MediaPreloadPermissionURLProtocol.stub.setSubscriptionLookupStatusCode(500)
    configureStandardSubscriber(service)

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 456, title: "查询失败", type: "电影"),
      apiService: service
    )
    task.isSubscribed = true
    task.start()
    defer { task.cancel() }

    try await waitUntil("subscription lookup is requested") {
      MediaPreloadPermissionURLProtocol.stub.requestPaths().contains {
        $0.hasPrefix("/api/v1/subscribe/media/")
      }
    }
    try await Task.sleep(nanoseconds: 50_000_000)

    XCTAssertEqual(task.isSubscribed, true)
  }

  func testSubscriptionStatusPermissionFailureKeepsSessionWithoutRelogin() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    MediaPreloadPermissionURLProtocol.stub.setSubscriptionLookupStatusCode(403)
    configureStandardSubscriber(service)
    setStoredCredential(account: "username", value: "subscriber")
    setStoredCredential(account: "password", value: "stale-password")

    do {
      _ = try await service.checkSubscription(
        media: MediaInfo(tmdb_id: 456, title: "Subscriber Movie", type: "电影")
      )
      XCTFail("Expected subscription status permission failure to be surfaced.")
    } catch APIError.confirmedForbidden(let statusCode, _) {
      XCTAssertEqual(statusCode, 403)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "subscriber-token")
    XCTAssertEqual(service.currentUser?.user_name, "subscriber")

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0.hasPrefix("/api/v1/subscribe/media/") }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  func testStandardSubscriberTvPreloadRequestsSeasonAvailabilityWithoutSuperUser() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureStandardSubscriber(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.1")

    let task = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 123, title: "Subscriber Show", type: "电视剧"),
      apiService: service
    )
    task.start()

    try await waitUntil("season data ready") {
      task.isSeasonDataLoaded
    }
    try await Task.sleep(nanoseconds: 300_000_000)

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/mediaserver/notexists"))
    XCTAssertTrue(paths.containsSubscribeListPath)
    XCTAssertNotNil(task.seasonViewModel)
  }

  func testSeasonAvailabilityPermissionFailureKeepsSessionWithoutReplay() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    MediaPreloadPermissionURLProtocol.stub.setSeasonAvailabilityStatusCode(403)
    configureStandardSubscriber(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    do {
      _ = try await service.checkSeasonsNotExists(
        mediaInfo: MediaInfo(tmdb_id: 123, title: "Subscriber Show", type: "电视剧")
      )
      XCTFail("Expected season availability permission failure to surface")
    } catch APIError.confirmedForbidden(let statusCode, _) {
      XCTAssertEqual(statusCode, 403)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "subscriber-token")
    XCTAssertEqual(service.currentUser?.user_name, "subscriber")

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/mediaserver/notexists" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  func testSeasonAvailabilityPermissionFailureKeepsStatusUnknownAndDoesNotDefaultBestVersion()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    MediaPreloadPermissionURLProtocol.stub.setSeasonAvailabilityStatusCode(403)
    configureStandardSubscriber(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    let viewModel = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 123, title: "Subscriber Show", type: "电视剧"),
      apiService: service
    )

    await viewModel.checkSeasonsStatus()
    viewModel.prepareSubscription(seasonNumber: 1)

    XCTAssertFalse(viewModel.isSeasonAvailabilityLoaded)
    XCTAssertTrue(viewModel.seasonsNotExisted.isEmpty)
    XCTAssertNil(viewModel.getStatusText(season: 1))
    let sheetSubscribe = try XCTUnwrap(viewModel.sheetSubscribe)
    XCTAssertNil(sheetSubscribe.best_version)
    XCTAssertNil(sheetSubscribe.best_version_full)
    XCTAssertEqual(service.token, "subscriber-token")
    XCTAssertEqual(service.currentUser?.user_name, "subscriber")

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/mediaserver/notexists" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  func testSuperUserActionAPIsDoNotApplyLocalPermissionGate() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureStandardSubscriber(service)

    let history = TransferHistory(
      id: 77,
      title: "Subscriber History",
      type: "电影",
      seasons: nil,
      episodes: nil,
      category: nil,
      src: "/downloads/movie.mkv",
      dest: nil,
      src_storage: "local",
      dest_storage: nil,
      mode: "move",
      status: FlexibleBool(false),
      errmsg: nil,
      src_fileitem: FileItem(name: "movie.mkv", path: "/downloads/movie.mkv", type: "file", size: nil),
      dest_fileitem: nil,
      date: nil
    )
    let form = ReorganizeForm(
      fileitem: nil,
      logid: history.id,
      target_storage: nil,
      transfer_type: nil,
      target_path: "",
      min_filesize: 0,
      scrape: nil,
      from_history: true
    )

    _ = try? await service.deleteTransferHistory(
      item: history,
      deleteSource: false,
      deleteDest: false
    )
    _ = try? await service.aiRedoTransferHistory(id: history.id)
    _ = try? await service.manualTransfer(
      form: form,
      background: false
    )

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/history/transfer"))
    XCTAssertTrue(paths.contains("/api/v1/history/transfer/\(history.id)/ai-redo"))
    XCTAssertTrue(paths.contains("/api/v1/transfer/manual"))
  }

  func testStandardUserHiddenAdminSurfacesDoNotRequestSuperUserEndpoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureStandardSubscriber(service)

    let statusViewModel = StatusViewModel(apiService: service)
    await statusViewModel.refreshAllData()

    let homeViewModel = HomeViewModel(apiService: service)
    await homeViewModel.refreshData()

    let downloadViewModel = DownloadTaskViewModel(apiService: service)
    await downloadViewModel.initialLoad()

    let transferViewModel = TransferHistoryViewModel(apiService: service)
    await transferViewModel.refresh()

    XCTAssertNil(statusViewModel.statistic)
    XCTAssertNil(statusViewModel.storage)
    XCTAssertNil(statusViewModel.downloader)
    XCTAssertTrue(homeViewModel.latestMedia.isEmpty)
    XCTAssertTrue(homeViewModel.latestMediaServers.isEmpty)
    XCTAssertTrue(downloadViewModel.clients.isEmpty)
    XCTAssertTrue(downloadViewModel.downloads.isEmpty)
    XCTAssertTrue(transferViewModel.items.isEmpty)

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/dashboard/") })
    XCTAssertFalse(paths.contains("/api/v1/system/setting/MediaServers"))
    XCTAssertFalse(paths.contains("/api/v1/mediaserver/latest"))
    XCTAssertFalse(paths.contains("/api/v1/history/transfer"))
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/download/") })
  }

  func testManageUserEntrypointsRequestDownloadButNotDashboardOrLatestMediaEndpoints()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureManageUser(service)

    let statusViewModel = StatusViewModel(apiService: service)
    await statusViewModel.refreshAllData()

    let homeViewModel = HomeViewModel(apiService: service)
    await homeViewModel.refreshData()

    let downloadViewModel = DownloadTaskViewModel(apiService: service)
    await downloadViewModel.initialLoad()

    XCTAssertNil(statusViewModel.statistic)
    XCTAssertNil(statusViewModel.storage)
    XCTAssertNil(statusViewModel.downloader)
    XCTAssertTrue(homeViewModel.latestMediaServers.isEmpty)
    XCTAssertTrue(homeViewModel.latestMedia.isEmpty)
    XCTAssertEqual(downloadViewModel.clients.map(\.name), ["qbittorrent"])
    XCTAssertEqual(downloadViewModel.selectedClient, "qbittorrent")

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/dashboard/") })
    XCTAssertFalse(paths.contains("/api/v1/system/setting/MediaServers"))
    XCTAssertFalse(paths.contains("/api/v1/mediaserver/latest"))
    XCTAssertTrue(paths.contains("/api/v1/download/clients"))
    XCTAssertTrue(paths.contains { $0 == "/api/v1/download" || $0 == "/api/v1/download/" })
  }

  func testSuperUserEntrypointsRequestDashboardDownloadAndLatestMediaEndpoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureSuperUser(service)

    let statusViewModel = StatusViewModel(apiService: service)
    await statusViewModel.refreshAllData()

    let homeViewModel = HomeViewModel(apiService: service)
    await homeViewModel.refreshData()

    let downloadViewModel = DownloadTaskViewModel(apiService: service)
    await downloadViewModel.initialLoad()

    XCTAssertEqual(statusViewModel.statistic?.movie_count, 2)
    XCTAssertEqual(statusViewModel.statistic?.tv_count, 3)
    XCTAssertEqual(statusViewModel.storage?.total_storage, 100)
    XCTAssertEqual(statusViewModel.storage?.used_storage, 40)
    XCTAssertEqual(statusViewModel.downloader?.download_speed, 7)
    XCTAssertEqual(homeViewModel.latestMediaServers, ["emby"])
    XCTAssertEqual(homeViewModel.latestMedia.map(\.title), ["Latest Movie"])
    XCTAssertEqual(downloadViewModel.clients.map(\.name), ["qbittorrent"])
    XCTAssertEqual(downloadViewModel.selectedClient, "qbittorrent")

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/dashboard/statistic"))
    XCTAssertTrue(paths.contains("/api/v1/dashboard/storage"))
    XCTAssertTrue(paths.contains("/api/v1/dashboard/downloader"))
    XCTAssertTrue(paths.contains("/api/v1/system/setting/MediaServers"))
    XCTAssertTrue(paths.contains("/api/v1/mediaserver/latest"))
    XCTAssertTrue(paths.contains("/api/v1/download/clients"))
    XCTAssertTrue(paths.contains { $0 == "/api/v1/download" || $0 == "/api/v1/download/" })
  }

  func testNoSearchUserResourceActionsDoNotRequestSearchOrDownloadEndpoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(MediaPreloadPermissionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = MediaPreloadPermissionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    MediaPreloadPermissionURLProtocol.stub.reset()
    configureNoSearchUser(service)

    let settingsViewModel = SystemViewModel(apiService: service)
    settingsViewModel.defaultSearchSites = [1, 2]
    defer { settingsViewModel.defaultSearchSites = [] }

    let resourceViewModel = ResourceResultViewModel(keyword: "Blocked", apiService: service)
    await resourceViewModel.search()

    let addDownloadViewModel = AddDownloadViewModel(
      torrent: TorrentInfo(
        site: nil,
        site_name: nil,
        site_order: nil,
        title: "blocked.torrent",
        description: nil,
        enclosure: nil,
        page_url: nil,
        size: 1,
        seeders: nil,
        peers: nil,
        pubdate: nil,
        uploadvolumefactor: 1,
        downloadvolumefactor: 1,
        pri_order: nil,
        labels: nil,
        volume_factor: nil
      ),
      apiService: service
    )
    await addDownloadViewModel.loadData()

    let siteFilterViewModel = SiteFilterViewModel(apiService: service)
    await siteFilterViewModel.loadSites()

    let normalizedSites = await SystemViewModel.defaultSiteQuery(for: .resource, apiService: service)

    XCTAssertTrue(resourceViewModel.results.isEmpty)
    XCTAssertTrue(addDownloadViewModel.downloaders.isEmpty)
    XCTAssertTrue(addDownloadViewModel.directories.isEmpty)
    XCTAssertTrue(siteFilterViewModel.availableSites.isEmpty)
    XCTAssertNil(normalizedSites)

    let paths = MediaPreloadPermissionURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/search/") })
    XCTAssertFalse(paths.contains("/api/v1/system/setting/public/IndexerSites"))
    XCTAssertFalse(paths.contains("/api/v1/site/rss"))
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/download") })
  }

  private func configureLimitedUser(_ service: APIService) {
    service.baseURLForTesting = "https://preload-permission-tests.local"
    service.tokenForTesting = "limited-token"
    service.currentUserForTesting = Token(
      access_token: "limited-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_name: "limited",
      avatar: nil
    )
  }

  private func configureStandardSubscriber(_ service: APIService, features: [String: Bool] = [:]) {
    service.baseURLForTesting = "https://preload-permission-tests.local"
    service.tokenForTesting = "subscriber-token"
    service.currentUserForTesting = Token(
      access_token: "subscriber-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: false,
      ],
      features: features, user_id: 17,
      user_name: "subscriber",
      avatar: nil
    )
  }

  private func configureManageUser(_ service: APIService) {
    service.baseURLForTesting = "https://preload-permission-tests.local"
    service.tokenForTesting = "manage-token"
    service.currentUserForTesting = Token(
      access_token: "manage-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: false,
        UserPermissionKey.search.rawValue: false,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: true,
      ],
      user_name: "manager",
      avatar: nil
    )
  }

  private func configureSuperUser(_ service: APIService) {
    service.baseURLForTesting = "https://preload-permission-tests.local"
    service.tokenForTesting = "super-token"
    service.currentUserForTesting = Token(
      access_token: "super-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: true,
      ],
      user_name: "admin",
      avatar: nil
    )
  }

  private func configureNoSearchUser(_ service: APIService) {
    service.baseURLForTesting = "https://preload-permission-tests.local"
    service.tokenForTesting = "no-search-token"
    service.currentUserForTesting = Token(
      access_token: "no-search-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: false,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_name: "no-search",
      avatar: nil
    )
  }

  private func waitUntil(
    _ description: String,
    timeoutNanoseconds: UInt64 = 1_500_000_000,
    predicate: @escaping @MainActor () -> Bool
  ) async throws {
    let start = ContinuousClock.now
    while !predicate() {
      if start.duration(to: .now) > .nanoseconds(Int64(timeoutNanoseconds)) {
        XCTFail("Timed out waiting for \(description)")
        return
      }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }

  private func setStoredCredential(account: String, value: String) {
    if KeychainHelper.shared.save(value, service: "MoviePilot-TV", account: account) {
      UserDefaults.standard.removeObject(forKey: account)
    } else {
      UserDefaults.standard.set(value, forKey: account)
    }
  }
}

private extension Array where Element == String {
  var containsSubscribeListPath: Bool {
    contains { $0 == "/api/v1/subscribe" || $0 == "/api/v1/subscribe/" }
  }
}

private struct MediaPreloadPermissionServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let serverURLDefaults: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?
  let usernameKeychain: String?
  let usernameDefaults: String?
  let passwordKeychain: String?
  let passwordDefaults: String?
  let persistence: APIServicePersistenceSnapshot

  @MainActor
  static func capture(service: APIService) -> MediaPreloadPermissionServiceSnapshot {
    MediaPreloadPermissionServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser"),
      usernameKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "username"),
      usernameDefaults: UserDefaults.standard.string(forKey: "username"),
      passwordKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "password"),
      passwordDefaults: UserDefaults.standard.string(forKey: "password"),
      persistence: service.persistenceSnapshotForTesting()
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.replaceSessionForTesting(
      baseURL: baseURL,
      token: token,
      currentUser: currentUser
    )
    service.restorePersistenceSnapshotForTesting(persistence)
    restoreUserDefaultsString(serverURLDefaults, forKey: "serverURL")
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
    restoreCredential(account: "username", keychainValue: usernameKeychain, defaultsValue: usernameDefaults)
    restoreCredential(account: "password", keychainValue: passwordKeychain, defaultsValue: passwordDefaults)
  }

  @MainActor
  private func restoreUserDefaultsString(_ value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(
        keychainValue,
        service: "MoviePilot-TV",
        account: account
      )
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }
    restoreUserDefaultsString(defaultsValue, forKey: account)
  }
}

private final class MediaPreloadPermissionURLProtocolStub: @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []
  private var failures: [String: URLError.Code] = [:]
  private var seasonAvailabilityStatusCode = 200
  private var subscriptionLookupStatusCode = 200

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    paths = []
    failures.removeAll()
    seasonAvailabilityStatusCode = 200
    subscriptionLookupStatusCode = 200
  }

  func setSeasonAvailabilityStatusCode(_ statusCode: Int) {
    lock.lock()
    defer { lock.unlock() }
    seasonAvailabilityStatusCode = statusCode
  }

  func setSubscriptionLookupStatusCode(_ statusCode: Int) {
    lock.lock()
    defer { lock.unlock() }
    subscriptionLookupStatusCode = statusCode
  }

  func requestPaths() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return paths
  }

  func failNext(_ path: String, with code: URLError.Code) {
    lock.withLock { failures[path] = code }
  }

  func response(for request: URLRequest) throws -> (Int, Data) {
    let path = request.url?.path ?? ""
    let failure = lock.withLock {
      paths.append(path)
      return failures.removeValue(forKey: path)
    }
    if let failure { throw URLError(failure) }

    switch path {
    case "/api/v1/media/123":
      return (200, jsonData(#"{"tmdb_id":123,"title":"Limited Show","type":"电视剧"}"#))
    case "/api/v1/media/127":
      return (200, jsonData(#"{"tmdb_id":127,"title":"单季详情","type":"电视剧","season_info":[{"season_number":2}]}"#))
    case "/api/v1/media/groups/127":
      return (200, jsonData("[]"))
    case "/api/v1/tmdb/127/2":
      return (200, jsonData(#"[{"episode_number":1,"name":"唯一一季第一集"}]"#))
    case "/api/v1/media/124":
      return (
        200, jsonData(#"""
          {"tmdb_id":124,"title":"预览剧集","type":"电视剧","season":2,
           "season_info":[{"season_number":0},{"season_number":1},{"season_number":2}]}
          """#)
      )
    case "/api/v1/tmdb/124/1":
      return (200, jsonData(#"[{"episode_number":1,"name":"第一季第一集"}]"#))
    case "/api/v1/tmdb/124/2":
      return (200, jsonData(#"[{"episode_number":1,"name":"第二季第一集"}]"#))
    case "/api/v1/media/125":
      switch requestPaths().filter({ $0 == path }).count {
      case 1, 3: return (500, jsonData("{}"))
      case 2: return (200, jsonData("{}"))
      default:
        return (200, jsonData(#"{"tmdb_id":125,"title":"完整详情","type":"电视剧","season_info":[{"season_number":2},{"season_number":3}]}"#))
      }
    case "/api/v1/media/126":
      return (404, jsonData(#"{"detail":"Not Found"}"#))
    case "/api/v1/media/1200", "/api/v1/media/1404", "/api/v1/media/1408",
      "/api/v1/media/1429", "/api/v1/media/1500", "/api/v1/media/1502":
      let id = Int(path.suffix(4))!
      if requestPaths().filter({ $0 == path }).count == 1 {
        return (id - 1000, jsonData(#"{"success":false,"message":"500: 无法识别影片"}"#))
      }
      return (200, jsonData(#"{"tmdb_id":\#(id),"title":"恢复后的详情","type":"电影"}"#))
    case "/api/v1/media/456":
      return (200, jsonData(#"{"tmdb_id":456,"title":"Limited Movie","type":"电影"}"#))
    case "/api/v1/media/987":
      return (200, jsonData(#"{"bangumi_id":987,"title":"无法识别的 Bangumi 条目","type":"电视剧"}"#))
    case "/api/v1/media/fixture-221a":
      // partial 为 custom（无可识别身份）；full detail 补出 douban_id（canJumpToTMDB 翻 true）但无 TMDB。
      return (200, jsonData(#"{"douban_id":"db-221a","title":"AAA 无法识别的自定义条目","type":"电视剧"}"#))
    case "/api/v1/media/fixture-221b":
      return (200, jsonData(#"{"douban_id":"db-221b","title":"BBB 可识别的自定义条目","type":"电视剧"}"#))
    case "/api/v1/media/search":
      // 仅命中 "BBB 可识别的自定义条目"；AAA/Bangumi 标题不匹配 → 走 no-result。
      return (200, jsonData(#"[{"title":"BBB 可识别的自定义条目","tmdb_id":221,"type":"电视剧"}]"#))
    case "/api/v1/user/current":
      return (
        200,
        jsonData(
          #"{"id":17,"name":"subscriber","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":false}}"#
        )
      )
    case "/api/v1/media/groups/123",
      "/api/v1/media/seasons",
      "/api/v1/subscribe/":
      return (200, jsonData("[]"))
    case "/api/v1/mediaserver/notexists":
      lock.lock()
      let statusCode = seasonAvailabilityStatusCode
      lock.unlock()
      return (statusCode, jsonData("[]"))
    case "/api/v1/system/env":
      return (200, jsonData(#"{"VERSION":"v2.13.14"}"#))
    case "/api/v1/dashboard/statistic":
      return (200, jsonData(#"{"movie_count":2,"tv_count":3,"episode_count":4}"#))
    case "/api/v1/dashboard/storage":
      return (200, jsonData(#"{"total_storage":100,"used_storage":40}"#))
    case "/api/v1/dashboard/downloader":
      return (
        200,
        jsonData(
          #"{"download_speed":7,"upload_speed":1,"download_size":20,"upload_size":2,"free_space":60}"#)
      )
    case "/api/v1/system/setting/MediaServers":
      return (200, jsonData(#"{"value":[{"name":"emby","type":"emby","enabled":true}]}"#))
    case "/api/v1/mediaserver/latest":
      return (
        200,
        jsonData(
          #"""
          [
            {"id":"latest-1","item_id":"latest-1","server_id":"server-1","title":"Latest Movie","subtitle":null,"type":"电影","image":null,"link":null,"use_cookies":false,"server_type":"emby"}
          ]
          """#)
      )
    case "/api/v1/download/clients":
      return (
        200,
        jsonData(#"[{"name":"qbittorrent","type":"qbittorrent","enabled":true}]"#)
      )
    case "/api/v1/download", "/api/v1/download/":
      return (
        200,
        jsonData(
          #"""
          [
            {"hash":"hash","title":"Download Task","state":"downloading","progress":10,"username":"manager"}
          ]
          """#)
      )
    case "/api/v1/download/stop/hash",
      "/api/v1/download/start/hash",
      "/api/v1/download/hash":
      return (200, jsonData(#"{"success":true,"message":"ok"}"#))
    case "/api/v1/system/setting/UserFilterRuleGroups":
      return (200, jsonData(#"{"value":[{"name":"普通规则组"}]}"#))
    case "/api/v1/system/setting/CustomFilterRules":
      return (200, jsonData(#"{"value":[{"id":"allow-all","name":"Allow All"}]}"#))
    default:
      if path.hasPrefix("/api/v1/tmdb/credits/")
        || path.hasPrefix("/api/v1/tmdb/recommend/")
        || path.hasPrefix("/api/v1/tmdb/similar/")
      {
        return (200, jsonData("[]"))
      }
      if path.hasPrefix("/api/v1/subscribe/media/") {
        lock.lock()
        let statusCode = subscriptionLookupStatusCode
        lock.unlock()
        return (statusCode, jsonData(#"{"id":null}"#))
      }
      return (200, jsonData("[]"))
    }
  }

  private func jsonData(_ body: String) -> Data {
    Data(body.utf8)
  }
}

private final class MediaPreloadPermissionURLProtocol: URLProtocol {
  static let stub = MediaPreloadPermissionURLProtocolStub()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "preload-permission-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let (status, data): (Int, Data)
    do {
      (status, data) = try Self.stub.response(for: request)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
      return
    }
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: APIError.invalidURL)
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
