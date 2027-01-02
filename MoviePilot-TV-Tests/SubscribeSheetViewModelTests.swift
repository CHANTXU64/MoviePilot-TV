import Combine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class SubscribeSheetViewModelTests: XCTestCase {
  private let autoSearchKey = AccountPreferenceID.autoSearchNewSubscriptions.storageKey(
    profileKey: "http://subscribe-sheet-tests.local|user:1")

  func testTotalEpisodeTextKeepsZeroAndTreatsNegativeAsNil() {
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 44, name: "自动集数", type: "电视剧"),
      apiService: APIService.isolatedTestingInstance()
    )

    XCTAssertEqual(viewModel.totalEpisodeText, "")

    viewModel.totalEpisodeText = "-1"
    XCTAssertNil(viewModel.subscribe.total_episode)

    viewModel.totalEpisodeText = "abc"
    XCTAssertNil(viewModel.subscribe.total_episode)

    viewModel.totalEpisodeText = "0"
    XCTAssertEqual(viewModel.subscribe.total_episode, 0)

    viewModel.totalEpisodeText = "12"
    XCTAssertEqual(viewModel.subscribe.total_episode, 12)

    viewModel.totalEpisodeText = ""
    XCTAssertNil(viewModel.subscribe.total_episode)
  }

  func testSubscribeModeMapsToBestVersionFieldsOnlyWhenChosen() {
    var tv = Subscribe(id: 45, name: "订阅方式", type: "电视剧")
    // 电视剧没开洗版却残留全集标记：显示为普通订阅，但不主动改写。
    tv.best_version = 0
    tv.best_version_full = 1
    let viewModel = SubscribeSheetViewModel(subscribe: tv, apiService: APIService.isolatedTestingInstance())

    XCTAssertEqual(viewModel.subscribeMode, .normal)
    XCTAssertEqual(viewModel.subscribe.best_version_full, 1)
    XCTAssertEqual(viewModel.subscribeModeOptions.map(\.title), ["普通订阅", "分集洗版", "全集洗版"])

    viewModel.subscribeMode = .bestVersionFull
    XCTAssertEqual(viewModel.subscribe.best_version, 1)
    XCTAssertEqual(viewModel.subscribe.best_version_full, 1)
    XCTAssertEqual(viewModel.subscribeModeTitle, "全集洗版")

    viewModel.subscribeMode = .bestVersion
    XCTAssertEqual(viewModel.subscribe.best_version, 1)
    XCTAssertEqual(viewModel.subscribe.best_version_full, 0)

    viewModel.subscribeMode = .normal
    XCTAssertEqual(viewModel.subscribe.best_version, 0)
    XCTAssertEqual(viewModel.subscribe.best_version_full, 0)

    var movie = Subscribe(id: 46, name: "电影洗版", type: "电影")
    movie.best_version = 1
    movie.best_version_full = 1
    let movieModel = SubscribeSheetViewModel(subscribe: movie, apiService: APIService.isolatedTestingInstance())
    // 电影没有全集洗版：开着洗版就显示「洗版」。
    XCTAssertEqual(movieModel.subscribeMode, .bestVersion)
    XCTAssertEqual(movieModel.subscribeModeOptions.map(\.title), ["普通订阅", "洗版"])
    XCTAssertEqual(movieModel.subscribeModeTitle, "洗版")
  }

  /// 验证加载失败时，面板只在无法重试时把主按钮换成「关闭」。
  func testNonRetryableLoadFailureRequiresClosing() {
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: nil, name: "重开", type: "电影"), isNewSubscription: true,
      apiService: APIService.isolatedTestingInstance())
    XCTAssertFalse(viewModel.mustClose)

    viewModel.loadErrorMessage = "订阅准备失败，请重试。"
    viewModel.canRetryLoad = true
    XCTAssertFalse(viewModel.mustClose)

    viewModel.loadErrorMessage = "订阅没有准备完成，请关闭后重新打开。"
    viewModel.canRetryLoad = false
    XCTAssertTrue(viewModel.mustClose)

    viewModel.loadErrorMessage = nil
    XCTAssertFalse(viewModel.mustClose)
  }

  func testEditInfoUsesSavedProgressAndState() {
    var tv = Subscribe(id: 48, name: "已有订阅", type: "电视剧")
    tv.total_episode = 6
    tv.lack_episode = 3
    tv.state = "S"
    let viewModel = SubscribeSheetViewModel(subscribe: tv, apiService: APIService.isolatedTestingInstance())
    XCTAssertEqual(viewModel.progressText, "已有 3 / 6 集")
    XCTAssertEqual(viewModel.savedState, .paused)

    // 正在改的设置不影响固定信息，保存前仍按原记录显示。
    viewModel.subscribe.total_episode = 10
    XCTAssertEqual(viewModel.progressText, "已有 3 / 6 集")

    // 缺失集数异常时限定在 0…总集数。
    var odd = tv
    odd.lack_episode = 9
    odd.state = "P"
    let oddModel = SubscribeSheetViewModel(subscribe: odd, apiService: APIService.isolatedTestingInstance())
    XCTAssertEqual(oddModel.progressText, "已有 0 / 6 集")
    XCTAssertEqual(oddModel.savedState, .pending)

    var movie = Subscribe(id: 49, name: "电影", type: "电影")
    movie.state = "R"
    let movieModel = SubscribeSheetViewModel(subscribe: movie, apiService: APIService.isolatedTestingInstance())
    XCTAssertNil(movieModel.progressText)
    XCTAssertEqual(movieModel.savedState, .active)
  }

  func testEpisodeRangeTextShowsFullRange() {
    var tv = Subscribe(id: 47, name: "集数范围", type: "电视剧")
    let viewModel = SubscribeSheetViewModel(subscribe: tv, apiService: APIService.isolatedTestingInstance())
    XCTAssertNil(viewModel.episodeRangeText)

    tv.total_episode = 6
    viewModel.subscribe = tv
    XCTAssertEqual(viewModel.episodeRangeText, "1–6 集")

    viewModel.subscribe.start_episode = 0
    XCTAssertEqual(viewModel.episodeRangeText, "1–6 集")

    viewModel.subscribe.start_episode = 3
    XCTAssertEqual(viewModel.episodeRangeText, "3–6 集")

    // 开始集数越界时照实写出，和要保存的值一致；不写成「9–6 集」，也不悄悄改成「1–6 集」。
    viewModel.subscribe.start_episode = 9
    XCTAssertEqual(viewModel.episodeRangeText, "第 9 集起，共 6 集")
    XCTAssertEqual(viewModel.subscribe.start_episode, 9)

    viewModel.subscribe.type = "电影"
    XCTAssertNil(viewModel.episodeRangeText)
  }

  func testAutoSearchNewSubscriptionsDefaultsToEnabled() {
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    UserDefaults.standard.removeObject(forKey: autoSearchKey)
    defer { restoreUserDefaultsValue(originalValue, forKey: autoSearchKey) }

    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let viewModel = SystemViewModel(apiService: service)
    XCTAssertTrue(viewModel.autoSearchNewSubscriptions)
    XCTAssertNil(UserDefaults.standard.object(forKey: autoSearchKey))
    viewModel.autoSearchNewSubscriptions = false
    XCTAssertFalse(service.accountData.bool(for: .autoSearchNewSubscriptions))
  }

  func testSubscriptionHandlerDistinguishesNewAndExistingEditors() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/998901",
      json: "{}"
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/998902",
      json: #"{"id":998902,"name":"已有订阅","type":"电影","tmdbid":998902}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let handler = SubscriptionHandler(apiService: service)
    handler.handleSubscribe(
      MediaInfo(tmdb_id: 998_901, title: "新增订阅", type: "电影"),
      expectedSubscribed: false
    )
    try await waitUntil("new subscription editor opens") {
      handler.editorRequest != nil
    }
    XCTAssertEqual(handler.editorRequest?.isNewSubscription, true)
    XCTAssertEqual(handler.editorRequest?.subscribe.apiMediaId, "tmdb:998901")

    await handler.fetchSubscriptionAndShowEditor(subId: 998_902)
    XCTAssertEqual(handler.editorRequest?.isNewSubscription, false)
    XCTAssertEqual(handler.editorRequest?.subscribe.id, 998_902)
  }

  /// 名称识别出的编号可能是同名的另一部：不据此显示已订阅，也不按它做媒体级删除。
  func testSubscriptionHandlerIgnoresNameRecognizedTmdbIdForStatusAndDeletion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let preloader = MediaPreloader(apiService: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/fallback-douban",
      json: #"{"douban_id":"fallback-douban","title":"回退取消订阅","type":"电影"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/fallback-douban",
      json: "{}"
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/998903",
      json: #"{"id":998903,"name":"回退取消订阅","type":"电影","tmdbid":998903}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let media = MediaInfo(
      douban_id: "fallback-douban",
      title: "回退取消订阅",
      type: "电影"
    )
    let preloadTask = preloader.preload(for: media)
    preloadTask.tmdbId = 998_903
    try await waitUntil("preloaded subscription state is ready") {
      preloadTask.isSubscribed != nil
    }
    XCTAssertEqual(preloadTask.isSubscribed, false)

    let handler = SubscriptionHandler(apiService: service, mediaPreloader: preloader)
    handler.handleSubscribe(media, expectedSubscribed: false)
    try await waitUntil("subscribe editor appears") {
      handler.editorRequest != nil
    }
    XCTAssertNil(handler.editorRequest?.subscribe.tmdbid)
    XCTAssertNil(handler.unsubscribeConfirmationMessage)

    let tmdbLookupCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET",
      path: "/api/v1/subscribe/media/998903"
    )
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE",
      path: "/api/v1/subscribe/media/998903"
    )
    XCTAssertEqual(tmdbLookupCount, 0)
    XCTAssertEqual(deleteCount, 0)
  }

  func testSubscriptionHandlerKeepsSubscribedStateWhenExactDeleteTargetIsUnavailable()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let preloader = MediaPreloader(apiService: service)
    defer { preloader.clearAll() }
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/cross-source-douban",
      json:
        #"{"douban_id":"cross-source-douban","title":"跨来源订阅","type":"电影","year":"2026"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/search",
      json: "[]"
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/recognize",
      json: #"{"media_info":null}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/cross-source-douban",
      json: "{}"
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/cross-source-douban",
      matchingQuery: ["year": "2026", "mtype": "电影"],
      json:
        #"{"id":998908,"name":"跨来源订阅","type":"电影","tmdbid":998908,"media_source":"themoviedb","media_id":"998908"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let media = MediaInfo(
      douban_id: "cross-source-douban",
      title: "跨来源订阅",
      type: "电影"
    )
    XCTAssertNil(media.year)
    let preloadTask = preloader.preload(for: media)
    try await waitUntil("metadata lookup marks cross-source subscription as subscribed") {
      preloadTask.isSubscribed == true && preloadTask.isTmdbRecognitionFinished
    }
    XCTAssertEqual(preloadTask.fullDetail?.year, "2026")
    XCTAssertNil(preloadTask.tmdbId)

    let handler = SubscriptionHandler(apiService: service, mediaPreloader: preloader)
    handler.handleSubscribe(media, expectedSubscribed: true)
    try await waitUntil("missing exact delete target is reported") {
      handler.notificationType == .error
        && handler.notificationMessage
          == "《跨来源订阅》取消订阅失败：无法确认是哪条订阅，请到订阅列表里取消。"
    }

    XCTAssertEqual(preloadTask.isSubscribed, true)
    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(method: "DELETE")
    XCTAssertEqual(deleteRequestCount, 0)
    let lookupQueries = await SubscribeSheetURLProtocol.stub.requestQueries(
      method: "GET",
      path: "/api/v1/subscribe/media/cross-source-douban"
    )
    XCTAssertEqual(
      lookupQueries.filter { $0["year"] == "2026" && $0["mtype"] == "电影" }.count,
      2,
      "预加载和菜单状态复查都必须使用详情补出的年份"
    )
    XCTAssertTrue(lookupQueries.allSatisfy { $0["media_source"] == "douban" })
    XCTAssertTrue(
      lookupQueries.contains { $0["year"] == nil && $0["mtype"] == "电影" },
      "精确删除定位应使用电影类型但关闭年份元数据回退"
    )
  }

  /// 非标准类型可能按同号媒体命中另一条订阅，不能据此删除任一来源的记录。
  func testSubscriptionHandlerRejectsNonMovieEvenWithRepeatedRecordID()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let preloader = MediaPreloader(apiService: service)
    defer { preloader.clearAll() }
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/998907",
      json: #"{"tmdb_id":998907,"title":"统一身份取消订阅","type":"纪录片","year":"2026"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/998907",
      json: #"{"id":998907,"name":"统一身份取消订阅","type":"纪录片","tmdbid":998907,"media_source":"thetvdb","media_id":"778902"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let media = MediaInfo(
      tmdb_id: 998_907,
      title: "统一身份取消订阅",
      type: "纪录片",
      year: "2026"
    )
    let preloadTask = preloader.preload(for: media)
    try await waitUntil("preloaded canonical subscription state is ready") {
      preloadTask.isSubscribed == true
    }

    let handler = SubscriptionHandler(apiService: service, mediaPreloader: preloader)
    handler.handleSubscribe(media, expectedSubscribed: true)
    try await waitUntil("无法确认订阅时给出反馈") {
      handler.notificationSerial > 0 || handler.unsubscribeConfirmationMessage != nil
    }
    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    handler.confirmUnsubscribe()
    XCTAssertEqual(preloadTask.isSubscribed, true)
    let deletes = await SubscribeSheetURLProtocol.stub.requestCount(method: "DELETE")
    XCTAssertEqual(deletes, 0)
    let lookupQueries = await SubscribeSheetURLProtocol.stub.requestQueries(
      method: "GET",
      path: "/api/v1/subscribe/media/998907"
    )
    XCTAssertTrue(
      lookupQueries.contains { $0["year"] == nil && $0["mtype"] == nil },
      "纪录片不携带视频年份/类型兜底参数"
    )
    XCTAssertEqual(lookupQueries.last?["media_source"], "themoviedb")
    XCTAssertEqual(lookupQueries.last?["title"], "统一身份取消订阅")
    XCTAssertNil(lookupQueries.last?["year"])
    XCTAssertNil(lookupQueries.last?["mtype"])
  }

  /// 原来源和 TMDB 各有一条电影订阅时，快捷菜单按 TMDB 显示，取消也必须删 TMDB 那条。
  func testMappedQuickCancelPrefersTargetRecordWhenBothSourcesSubscribed() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/456",
      json: #"{"id":701,"name":"目标电影","type":"电影","tmdbid":456,"media_source":"themoviedb","media_id":"456"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/123",
      json: #"{"id":702,"name":"来源电影","type":"电影","doubanid":"123","media_source":"douban","media_id":"123"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "DELETE", path: "/api/v1/subscribe/701",
      json: #"{"success":true}"#)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "DELETE", path: "/api/v1/subscribe/702",
      json: #"{"success":true}"#)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let target = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "来源电影", type: "电影")

    let handler = SubscriptionHandler(apiService: service)
    handler.handleSubscribe(
      target, expectedSubscribed: true, movieMappingSource: source)
    try await waitUntil("mapped unsubscribe confirmation appears") {
      handler.unsubscribeConfirmationMessage != nil
    }
    handler.confirmUnsubscribe()
    try await waitUntil("target subscription record is deleted") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "DELETE", path: "/api/v1/subscribe/701") == 1
    }

    let targetDeletes = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/701")
    let sourceDeletes = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/702")
    XCTAssertEqual(targetDeletes, 1)
    XCTAssertEqual(sourceDeletes, 0)
    let sourceLookups = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/media/123")
    XCTAssertEqual(sourceLookups, 0, "目标记录已定位，不应再查原来源记录")
  }

  /// 状态命中跨来源记录 701 后，严格定位若只能找到原来源 702，不能换一条删除。
  func testMappedQuickCancelDoesNotFallBackToDifferentRecordAfterStatusHit() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    // 状态查询通过跨来源映射命中 701，但响应没有 tmdbid，严格归一会拒绝它。
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/456",
      json: #"{"id":701,"name":"跨来源目标","type":"电影","media_source":"douban","media_id":"123"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/123",
      json: #"{"id":702,"name":"来源电影","type":"电影","doubanid":"123","media_source":"douban","media_id":"123"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "DELETE", path: "/api/v1/subscribe/701",
      json: #"{"success":true}"#)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "DELETE", path: "/api/v1/subscribe/702",
      json: #"{"success":true}"#)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let target = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "来源电影", type: "电影")

    let handler = SubscriptionHandler(apiService: service)
    handler.handleSubscribe(
      target, expectedSubscribed: true, movieMappingSource: source)
    try await waitUntil("different record is rejected") {
      handler.notificationType == .error
        && handler.notificationMessage
          == "《来源电影》取消订阅失败：无法确认是哪条订阅，请到订阅列表里取消。"
    }

    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    let targetDeletes = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/701")
    let sourceDeletes = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/702")
    XCTAssertEqual(targetDeletes, 0)
    XCTAssertEqual(sourceDeletes, 0)
  }

  func testSubscriptionHandlerKeepsCachedStateWhenDeleteFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let preloader = MediaPreloader(apiService: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/998904",
      json: #"{"tmdb_id":998904,"title":"取消失败","type":"电影"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/998904",
      json: #"{"id":998904,"name":"取消失败","type":"电影","tmdbid":998904,"media_source":"themoviedb","media_id":"998904"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "DELETE",
      path: "/api/v1/subscribe/media/998904",
      json: #"{"success":false,"message":"后端拒绝取消"}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "DELETE",
      path: "/api/v1/subscribe/998904",
      json: #"{"success":false,"message":"后端拒绝取消"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let media = MediaInfo(
      tmdb_id: 998_904,
      title: "取消失败",
      type: "电影"
    )
    let preloadTask = preloader.preload(for: media)
    preloadTask.isSubscribed = true

    let handler = SubscriptionHandler(apiService: service, mediaPreloader: preloader)
    handler.handleSubscribe(media, expectedSubscribed: true)
    try await waitUntil("unsubscribe confirmation appears") {
      handler.unsubscribeConfirmationMessage != nil
    }
    handler.confirmUnsubscribe()
    try await waitUntil("unsubscribe failure appears") {
      handler.notificationType == .error
        && handler.notificationMessage == "《取消失败》取消订阅失败。"
    }

    XCTAssertEqual(preloadTask.isSubscribed, true)
  }

  func testMovieMenuWithoutDetailPreloadRechecksBeforeConfirmingCancellation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "http://subscribe-sheet-tests.local", token: "member",
      currentUser: Token(
        access_token: "member", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "subscribe": true],
        features: ["discovery.explore": false, "subscribe.movie": false],
        user_id: 34, user_name: "viewer", avatar: nil))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let media = MediaInfo(tmdb_id: 456, title: "已订阅的电影", type: "电影")
    await stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/456",
      json: #"{"id":701,"name":"已订阅的电影","type":"电影","tmdbid":456}"#)
    let handler = SubscriptionHandler(apiService: service)
    XCTAssertNil(service.mediaPreloader.preloadFocusedCandidateIfNeeded(for: media))
    XCTAssertFalse(handler.isSubscribedForMenu(media))
    handler.handleSubscribe(media, expectedSubscribed: handler.isSubscribedForMenu(media))
    try await waitUntil("菜单提示状态变化") { handler.notificationSerial == 1 }
    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    XCTAssertNil(handler.editorRequest)
    XCTAssertTrue(handler.isSubscribedForMenu(media))
    XCTAssertFalse(handler.isSubscribedForMenu(MediaInfo(douban_id: "456", type: "电影")))
    XCTAssertFalse(handler.isSubscribedForMenu(MediaInfo(tmdb_id: 456, type: "电影", season: 2)))

    handler.handleSubscribe(media, expectedSubscribed: handler.isSubscribedForMenu(media))
    try await waitUntil("复核后进入确认") { handler.unsubscribeConfirmationMessage != nil }
    let beforeConfirmation = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(beforeConfirmation, 0)
    handler.confirmUnsubscribe()
    try await waitUntil("确认后更新菜单") { !handler.isSubscribedForMenu(media) }
    let deletes = await stub.requestCount(method: "DELETE", path: "/api/v1/subscribe/701")
    XCTAssertEqual(deletes, 1)
    XCTAssertNil(service.mediaPreloader.peekTask(for: media))
    let details = await stub.requestCount(method: "GET", path: "/api/v1/media/456")
    XCTAssertEqual(details, 0)

    handler.updatePreloadedSubscription(
      afterSaving: Subscribe(id: 702, name: "已订阅的电影", type: "电影", tmdbid: 456))
    XCTAssertTrue(handler.isSubscribedForMenu(media))
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "other", currentUser: subscriberToken(userID: 35, accessToken: "other"))
    XCTAssertFalse(handler.isSubscribedForMenu(media))
  }

  func testMissingOrUnknownMenuTypeCannotDeleteAllSubscriptionsForMediaID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "http://subscribe-sheet-tests.local", token: "member",
      currentUser: subscriberToken(userID: 34, accessToken: "member"))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    await stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/456",
      json: #"{"id":701,"name":"类型缺失","type":"电影","tmdbid":456}"#)
    for type: String? in [nil, "  ", "未知", "unknown", "纪录片"] {
      let item = MediaInfo(tmdb_id: 456, title: "类型缺失", type: type)
      let handler = SubscriptionHandler(apiService: service)
      for attempt in 1...2 {
        handler.handleSubscribe(item, expectedSubscribed: handler.isSubscribedForMenu(item))
        try await waitUntil("复查状态后给出反馈") {
          handler.notificationSerial == attempt || handler.unsubscribeConfirmationMessage != nil
        }
        XCTAssertNil(handler.unsubscribeConfirmationMessage)
        handler.confirmUnsubscribe()
      }
      XCTAssertTrue(handler.notificationMessage.contains("联系管理员"))
    }
    let deletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(deletes, 0)
  }

  func testMovieMenuObservesConvertedSubscriptionAndInvalidationAcrossHandlers() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "http://subscribe-sheet-tests.local", token: "member",
      currentUser: Token(
        access_token: "member", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "subscribe": true],
        features: ["discovery.explore": false, "subscribe.movie": false], user_id: 34,
        user_name: "viewer", avatar: nil))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let movie = MediaInfo(douban_id: "456", title: "跨来源电影", type: "电影")
    let converted = MediaInfo(tmdb_id: 123, title: "跨来源电影", type: "电影")
    let handler = SubscriptionHandler(apiService: service)
    let other = SubscriptionHandler(apiService: service)
    await stub.respond(method: "GET", path: "/api/v1/subscribe/media/456", json: "{}")
    handler.handleSubscribe(movie, expectedSubscribed: false)
    try await waitUntil("原来源打开了订阅面板") { handler.editorRequest != nil }
    let request = try XCTUnwrap(handler.editorRequest)
    let serverRow = #"{"id":712,"name":"跨来源电影","type":"电影","tmdbid":123,"media_source":"tmdb","media_id":"123"}"#
    for path in ["/api/v1/subscribe", "/api/v1/subscribe/"] {
      await stub.respond(method: "POST", path: path, json: #"{"success":true,"data":{"id":712}}"#)
    }
    await stub.respond(method: "GET", path: "/api/v1/subscribe/712", json: serverRow)
    let editor = SubscribeSheetViewModel(request: request, apiService: service)
    let loaded = await editor.loadData()
    XCTAssertTrue(loaded)
    await editor.filterGroupTask?.value
    var updates = 0
    let observation = other.objectWillChange.sink { updates += 1 }
    defer { observation.cancel() }
    let saved = await editor.save { saved in
      handler.updatePreloadedSubscription(afterSaving: saved, requested: request.subscribe)
    }
    XCTAssertTrue(saved)
    XCTAssertTrue(other.isSubscribedForMenu(movie))
    XCTAssertTrue(other.isSubscribedForMenu(converted))
    XCTAssertFalse(other.isSubscribedForMenu(MediaInfo(tmdb_id: 456, type: "电影")))
    XCTAssertGreaterThan(updates, 0)
    XCTAssertNil(service.mediaPreloader.peekTask(for: movie))
    await stub.respond(method: "GET", path: "/api/v1/subscribe/media/456", json: serverRow)
    handler.handleSubscribe(movie, expectedSubscribed: handler.isSubscribedForMenu(movie))
    try await waitUntil("原来源不能凭显示身份删除 TMDB 记录") { handler.notificationSerial > 0 }
    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    XCTAssertEqual(handler.notificationType, .error)
    XCTAssertTrue(handler.notificationMessage.contains("联系管理员"))
    let prematureDeletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(prematureDeletes, 0)
    let unrelated = MediaInfo(tmdb_id: 555, type: "电影")
    let another = Subscribe(id: 713, name: "另一部", type: "电影", tmdbid: 555)
    handler.updatePreloadedSubscription(afterSaving: another)
    _ = try await service.updateSubscriptionStatus(id: 712, state: "S")
    _ = try await service.searchSubscription(id: 713)
    var changed = another
    changed.include = "1080p"
    _ = try await service.saveSubscription(original: another, draft: changed)
    XCTAssertTrue(other.isSubscribedForMenu(movie))
    XCTAssertTrue(other.isSubscribedForMenu(converted))
    XCTAssertTrue(other.isSubscribedForMenu(unrelated))
    let afterSaving = updates
    let deleted = try await service.deleteSubscription(id: 712)
    XCTAssertTrue(deleted)
    XCTAssertGreaterThan(updates, afterSaving)
    XCTAssertFalse(other.isSubscribedForMenu(movie))
    XCTAssertFalse(other.isSubscribedForMenu(converted))
    XCTAssertTrue(other.isSubscribedForMenu(unrelated))
    var moved = changed
    moved.media_source = "themoviedb"
    moved.media_id = "556"
    _ = try await service.saveSubscription(original: changed, draft: moved)
    XCTAssertFalse(other.isSubscribedForMenu(unrelated))
  }

  func testSubscriptionHandlerDoesNotTurnDisplayedSubscribeIntoDelete() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let preloader = MediaPreloader(apiService: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/998905",
      json: #"{"id":998905,"name":"远端已订阅","type":"电影","tmdbid":998905}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let media = MediaInfo(tmdb_id: 998_905, title: "远端已订阅", type: "电影")
    let preloadTask = preloader.preload(for: media)
    preloadTask.cancel()
    preloadTask.isSubscribed = false
    // 菜单已显示“订阅”后，预加载状态在用户点击前更新为已订阅。
    preloadTask.isSubscribed = true

    let handler = SubscriptionHandler(apiService: service, mediaPreloader: preloader)
    handler.handleSubscribe(media, expectedSubscribed: false)
    try await waitUntil("changed subscription state is reported") {
      handler.notificationMessage == "订阅状态已变化，请重新操作。"
    }

    XCTAssertEqual(preloadTask.isSubscribed, true)
    XCTAssertNil(handler.editorRequest)
    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE",
      path: "/api/v1/subscribe/media/998905"
    )
    XCTAssertEqual(deleteRequestCount, 0)
  }

  func testSubscriptionHandlerDoesNotTurnDisplayedSubscribedIntoAdd() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let preloader = MediaPreloader(apiService: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/998906",
      json: "{}"
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let media = MediaInfo(tmdb_id: 998_906, title: "远端已取消", type: "电影")
    let preloadTask = preloader.preload(for: media)
    preloadTask.cancel()
    preloadTask.isSubscribed = true
    // 菜单已显示“已订阅”后，预加载状态在用户点击前更新为未订阅。
    preloadTask.isSubscribed = false

    let handler = SubscriptionHandler(apiService: service, mediaPreloader: preloader)
    handler.handleSubscribe(media, expectedSubscribed: true)
    try await waitUntil("changed subscription state is reported") {
      handler.notificationMessage == "订阅状态已变化，请重新操作。"
    }

    XCTAssertEqual(preloadTask.isSubscribed, false)
    XCTAssertNil(handler.editorRequest)
    XCTAssertNil(handler.unsubscribeConfirmationMessage)
    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE",
      path: "/api/v1/subscribe/media/998906"
    )
    XCTAssertEqual(deleteRequestCount, 0)
  }

  func testSavePathOptionsRemoveEmptyAndDuplicatePaths() {
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 1, name: "目录测试", type: "电影"),
      apiService: APIService.isolatedTestingInstance()
    )
    viewModel.directories = [
      DownloadDirectory(
        name: "目录 A", storage: "local", download_path: "/downloads", save_path: "/downloads",
        priority: nil, media_type: nil, media_category: nil),
      DownloadDirectory(
        name: "目录 A 重复", storage: "local", download_path: "/downloads", save_path: "/downloads",
        priority: nil, media_type: nil, media_category: nil),
      DownloadDirectory(
        name: "空目录", storage: "local", download_path: "", save_path: "",
        priority: nil, media_type: nil, media_category: nil),
      DownloadDirectory(
        name: "目录 B", storage: "local", download_path: "/media", save_path: "/media",
        priority: nil, media_type: nil, media_category: nil),
    ]

    XCTAssertEqual(viewModel.ruleOptions.savePaths.map(\.value), ["/downloads", "/media"])
  }

  func testEditingSeasonOrEpisodeGroupRequiresResetConfirmation() {
    let viewModel = identityResetViewModel(
      subscribe: Subscribe(
        id: 61,
        name: "已有订阅",
        type: "电视剧",
        season: 1,
        episode_group: "group-a"
      )
    )

    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.season = 2
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.season = 1
    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.episode_group = "group-b"
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.episode_group = nil
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)
  }

  func testEditingNonIdentityFieldsDoesNotRequireResetConfirmation() {
    let viewModel = identityResetViewModel(
      subscribe: Subscribe(
        id: 62,
        name: "已有订阅",
        type: "电影",
        season: 1,
        keyword: "旧关键词",
        total_episode: 12
      )
    )

    viewModel.subscribe.name = "改名"
    viewModel.subscribe.keyword = "新关键词"
    viewModel.subscribe.total_episode = 24
    viewModel.subscribe.sites = [1, 2]
    viewModel.subscribe.quality = "WEB-DL"

    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)
  }

  func testEditingMediaIdentityFieldsRequiresResetConfirmation() {
    let viewModel = identityResetViewModel(
      subscribe: Subscribe(
        id: 63,
        name: "已有订阅",
        type: "电影",
        media_source: "tmdb",
        media_id: "123456"
      )
    )

    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.media_id = "654321"
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.media_id = "123456"
    viewModel.subscribe.media_source = "douban"
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.media_source = "tmdb"
    viewModel.subscribe.type = "电视剧"
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    viewModel.subscribe.type = "电影"
    viewModel.subscribe.music_type = "album"
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)
  }

  func testNewSubscriptionNeverRequiresResetConfirmation() {
    let viewModel = identityResetViewModel(
      subscribe: Subscribe(name: "新增订阅", type: "电视剧", season: 1),
      isNewSubscription: true
    )

    viewModel.subscribe.season = 2
    viewModel.subscribe.media_source = "tmdb"
    viewModel.subscribe.media_id = "123456"

    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)
  }

  func testIdentityResetConfirmationFollowsBackendVersion() {
    for version in ["v3.2.0", "v3.2.0-1", "v3.2.1", " V3.2.0 \n"] {
      XCTAssertTrue(
        SubscribeIdentityResetConfirmation.backendResetsProgress(version: BackendVersion(version)),
        version
      )
    }
    for version in ["v3.1.9", "v3.1.9-1", "v3.0.4"] {
      XCTAssertFalse(
        SubscribeIdentityResetConfirmation.backendResetsProgress(version: BackendVersion(version)),
        version
      )
    }
    for version in [nil, "", "unknown", "v3.2.0-beta"] {
      XCTAssertTrue(
        SubscribeIdentityResetConfirmation.backendResetsProgress(version: BackendVersion(version)),
        version ?? "nil"
      )
    }

    let service = APIService.testingInstance()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.9")
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 70, name: "版本门禁", type: "电视剧", season: 1),
      apiService: service
    )
    viewModel.subscribe.season = 2
    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0")
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0-1")
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "not-a-version")
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    service.settingsForTesting = nil
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)
  }

  func testIdentityResetWarningDistinguishesUnconfirmedAndConfirmedVersions() {
    for version in [BackendVersion("v3.1.9").pending, BackendVersion("v3.2.0").pending, .unknown, BackendVersion("dev")] {
      XCTAssertTrue(SubscribeIdentityResetConfirmation.backendResetsProgress(version: version))
      let warning = SubscribeIdentityResetConfirmation.text(for: version)
      XCTAssertEqual(warning.title, "修改季或剧集组可能会重置进度")
      XCTAssertTrue(warning.message.contains("MoviePilot 可能会清空该订阅已有的下载进度"))
    }
    let confirmed = SubscribeIdentityResetConfirmation.text(for: BackendVersion("v3.2.0"))
    XCTAssertEqual(confirmed.title, "修改季或剧集组会重置进度")
    XCTAssertTrue(confirmed.message.contains("MoviePilot 会清空该订阅已有的下载进度"))
  }

  func testFillingLegacyMediaFieldsWarnsButOnlyChangingTargetDropsMenuAlias() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    await SubscribeSheetURLProtocol.stub.reset()
    let api = APIService.isolatedTestingInstance()
    api.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(api)
    let original = Subscribe(id: 781, name: "旧订阅", type: "电影", tmdbid: 123_460)
    let key = try XCTUnwrap(SessionScope.MenuSubscription(original.navigationMediaInfo()))
    api.sessionScope.confirmedMenuSubscriptions[key] = 781
    let editor = SubscribeSheetViewModel(subscribe: original, apiService: api)
    editor.subscribe.media_source = "tmdb"
    editor.subscribe.media_id = "123460"
    XCTAssertTrue(editor.willResetSubscriptionProgressOnSave)
    let filled = editor.subscribe
    XCTAssertEqual(filled.identity, original.identity)
    let first = try await api.saveSubscription(original: original, draft: filled)
    XCTAssertTrue(first.success)
    XCTAssertEqual(api.sessionScope.confirmedMenuSubscriptions[key], 781)

    editor.subscribe.media_id = "654321"
    let second = try await api.saveSubscription(original: filled, draft: editor.subscribe)
    XCTAssertTrue(second.success)
    XCTAssertNil(api.sessionScope.confirmedMenuSubscriptions[key])
  }

  func testSuccessfulSaveMovesIdentityBaselineForward() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0")
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 781, name: "身份变更", type: "电视剧", season: 1, tmdbid: 123_460),
      apiService: service
    )
    viewModel.subscribe.season = 2
    XCTAssertTrue(viewModel.willResetSubscriptionProgressOnSave)

    let didSave = await viewModel.save()

    XCTAssertTrue(didSave)
    XCTAssertFalse(viewModel.willResetSubscriptionProgressOnSave)
  }

  func testSavedSubscriptionUpdatesMatchingPreloadedTask() {
    let service = APIService.detailTestingInstance()
    let handler = SubscriptionHandler(apiService: service)
    let preloader = service.mediaPreloader
    defer { preloader.clearAll() }

    let media = MediaInfo(
      tmdb_id: 991_001,
      title: "预加载同步",
      type: "电影",
      collection_id: 1
    )
    let task = preloader.preload(for: media)

    XCTAssertNil(task.isSubscribed)
    XCTAssertTrue(
      handler.updatePreloadedSubscription(
        afterSaving: Subscribe(
          name: "预加载同步",
          type: "电影",
          tmdbid: 991_001,
          mediaid: "tmdb:991001"
        )
      )
    )
    XCTAssertEqual(task.isSubscribed, true)
  }

  func testFirstSaveOfNewDraftCrossingResetBoundaryStillChecksWriteProtocol() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let editor = await prepareNewSubscription(id: 777, name: "首次保存", tmdbID: 123456, apiService: service)
    editor.subscribe.media_source = "tmdb"
    editor.subscribe.media_id = "123456"
    XCTAssertFalse(editor.willResetSubscriptionProgressOnSave)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.0")
    let changedProtocol = await editor.save(from: BackendVersion("v2.15.6").pending)
    XCTAssertFalse(changedProtocol)
    XCTAssertEqual(editor.errorMessage, "服务器已更新，请重新操作")
    let sameProtocol = await editor.save(from: BackendVersion("v3.1.9").pending)
    XCTAssertTrue(sameProtocol)
    XCTAssertTrue(editor.didWriteInLastSave)
    let puts = await SubscribeSheetURLProtocol.stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
    XCTAssertEqual(puts, 1)
  }

  func testSaveNewSubscriptionSkipsSearchWhenAutoSearchSettingIsDisabled() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsValue(originalValue, forKey: autoSearchKey)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    service.accountData.setBool(false, for: .autoSearchNewSubscriptions)

    let viewModel = await prepareNewSubscription(
      id: 777,
      name: "关闭自动搜索",
      tmdbID: 123456,
      apiService: service
    )
    await SubscribeSheetURLProtocol.stub.reset()

    let didSave = await viewModel.save()

    XCTAssertTrue(didSave)
    let statusRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/777")
    let searchRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/search/777")
    XCTAssertEqual(statusRequestCount, 1)
    XCTAssertEqual(searchRequestCount, 0)
  }

  func testSaveNewSubscriptionSearchesByDefault() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsValue(originalValue, forKey: autoSearchKey)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    UserDefaults.standard.removeObject(forKey: autoSearchKey)

    let viewModel = await prepareNewSubscription(
      id: 778,
      name: "默认自动搜索",
      tmdbID: 123457,
      apiService: service
    )
    await SubscribeSheetURLProtocol.stub.reset()

    let didSave = await viewModel.save()

    XCTAssertTrue(didSave)
    let statusRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/778")
    let searchRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/search/778")
    XCTAssertEqual(statusRequestCount, 1)
    XCTAssertEqual(searchRequestCount, 1)
  }

  func testSaveExistingSubscriptionSearchesWhenNewSubscriptionAutoSearchIsDisabled() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsValue(originalValue, forKey: autoSearchKey)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    service.accountData.setBool(false, for: .autoSearchNewSubscriptions)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 779, name: "已有订阅", type: "电影", tmdbid: 123458),
      isNewSubscription: false,
      apiService: service
    )

    let didSave = await viewModel.save()

    XCTAssertTrue(didSave)
    let statusRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/779")
    let searchRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/search/779")
    XCTAssertEqual(statusRequestCount, 0)
    XCTAssertEqual(searchRequestCount, 1)
  }

  func testSavePublishesSubscriptionUpdateOnceAfterFollowUpSearchFinishes() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(path: "/api/v1/subscribe/search/780")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let notifications = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 780, name: "等待搜索完成", type: "电影", tmdbid: 123_459),
      apiService: service
    )
    let saveTask = Task { await viewModel.save() }
    try await waitUntil("follow-up search starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "POST", path: "/api/v1/subscribe/search/780") == 1
    }

    XCTAssertEqual(notifications.count(), 0)

    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe/search/780")
    let didSave = await saveTask.value
    XCTAssertTrue(didSave)
    XCTAssertEqual(notifications.count(), 1)
  }

  func testSaveCallbackOnlyUpdatesMenuInTheSessionThatSaved() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    let path = "/api/v1/subscribe/search/780"
    for switchAccount in [false, true] {
      let service = APIService.isolatedTestingInstance()
      service.baseURLForTesting = "http://subscribe-sheet-tests.local"
      configureSubscriber(service)
      let handler = SubscriptionHandler(apiService: service)
      let media = MediaInfo(tmdb_id: 123_459, type: "电影")
      let editor = SubscribeSheetViewModel(
        subscribe: Subscribe(id: 780, name: "等待搜索完成", type: "电影", tmdbid: 123_459),
        apiService: service)
      await stub.reset()
      await stub.suspend(path: path)
      let save = Task {
        await editor.save { saved in handler.updatePreloadedSubscription(afterSaving: saved) }
      }
      try await waitUntil("订阅已保存，正在搜索") { await stub.requestCount(method: "POST", path: path) == 1 }
      XCTAssertTrue(editor.didWriteInLastSave)
      if switchAccount {
        service.replaceSessionForTesting(
          baseURL: service.baseURL, token: "other", currentUser: subscriberToken(userID: 35, accessToken: "other"))
      }
      await stub.release(path: path)
      let saved = await save.value
      XCTAssertTrue(saved)
      XCTAssertEqual(handler.isSubscribedForMenu(media), !switchAccount)
      XCTAssertNil(editor.errorMessage)
      let reads = await stub.requestCount(method: "GET", path: "/api/v1/subscribe/780")
      XCTAssertEqual(reads, 0, "换账号或正常完成都不应补查")
    }
  }

  func testConcurrentSaveCallsSendOnlyOneMutationRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(path: "/api/v1/subscribe")
    defer {
      Task { await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe") }
    }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 789, name: "防止重复保存", type: "电影", tmdbid: 123_468),
      apiService: service
    )
    let firstSave = Task { await viewModel.save() }
    try await waitUntil("first save request starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "PUT", path: "/api/v1/subscribe") == 1
    }

    let duplicateResult = await viewModel.save()
    XCTAssertFalse(duplicateResult)
    XCTAssertTrue(viewModel.isSaving)
    let countWhileFirstSaveIsPending = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe")
    XCTAssertEqual(countWhileFirstSaveIsPending, 1)

    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe")
    let firstSaveResult = await firstSave.value
    XCTAssertTrue(firstSaveResult)
    let finalSaveRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe")
    XCTAssertEqual(finalSaveRequestCount, 1)
  }

  func testReturningWhileSavingSkipsRollbackAndShowsSuccessAfterSave() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsValue(originalValue, forKey: autoSearchKey)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    service.accountData.setBool(false, for: .autoSearchNewSubscriptions)

    let notifications = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionSaveDidComplete,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = await prepareNewSubscription(
      id: 788,
      name: "返回时保存",
      tmdbID: 123_467,
      apiService: service
    )
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(path: "/api/v1/subscribe")
    let saveTask = Task { await viewModel.save() }
    try await waitUntil("save request starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "PUT", path: "/api/v1/subscribe") == 1
    }

    XCTAssertTrue(viewModel.isSaving)
    let wasSavingOnDismiss = viewModel.isSaving

    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe")
    let didSave = await saveTask.value
    XCTAssertTrue(didSave)
    XCTAssertTrue(viewModel.isSaved)
    XCTAssertFalse(viewModel.isSaving)
    XCTAssertEqual(notifications.count(), 0)

    await viewModel.cancel(wasSavingOnDismiss: wasSavingOnDismiss)
    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/788")
    XCTAssertEqual(deleteRequestCount, 0)
    XCTAssertEqual(notifications.count(), 1)
  }

  func testCancelNewSubscriptionPublishesOnlyAfterRollbackDeleteSucceeds() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let notifications = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = await prepareNewSubscription(
      id: 781,
      name: "取消新订阅",
      tmdbID: 123_460,
      apiService: service
    )
    await SubscribeSheetURLProtocol.stub.reset()

    await viewModel.cancel()

    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/781")
    XCTAssertEqual(deleteRequestCount, 1)
    XCTAssertEqual(notifications.count(), 1)
  }

  func testCancelNewSubscriptionDoesNotRollbackAfterAccountSwitch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(path: "/api/v1/subscribe/status/801")
    let accountA = subscriberToken(userID: 1, accessToken: "account-a")
    service.replaceSessionForTesting(
      baseURL: "http://subscribe-sheet-tests.local",
      token: accountA.access_token,
      currentUser: accountA
    )

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(
        id: nil,
        name: "跨账号取消",
        type: "电影",
        tmdbid: 123_461
      ),
      isNewSubscription: true,
      apiService: service
    )
    let loadTask = Task { await viewModel.loadData() }
    try await waitUntil("new subscription pause request starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "PUT", path: "/api/v1/subscribe/status/801") == 1
    }

    let accountB = subscriberToken(userID: 2, accessToken: "account-b")
    service.replaceSessionForTesting(
      baseURL: "http://subscribe-sheet-tests.local",
      token: accountB.access_token,
      currentUser: accountB
    )
    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe/status/801")
    _ = await loadTask.value
    await viewModel.cancel()

    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/801")
    XCTAssertEqual(deleteRequestCount, 0)
  }

  func testMemberRuleGroupFailureKeepsExistingSelectionAndAllowsSavingOtherSettings() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    try await stub.storeEditableSubscription(
      json: #"{"id":790,"name":"已有订阅","type":"电影","tmdbid":100,"filter_groups":["组二","组一"]}"#)
    await stub.respond(method: "GET", path: "/api/v1/site/rss",
      json: #"[{"id":1,"name":"站点一","is_active":true}]"#)
    await stub.respond(method: "GET", path: "/api/v1/rule/groups", json: #"{"success":false,"message":"暂不可用"}"#)
    let original = try await service.fetchSubscription(id: 790)
    let editor = SubscribeSheetViewModel(subscribe: original, apiService: service)
    let loaded = await editor.loadData()
    await editor.filterGroupTask?.value
    XCTAssertTrue(loaded)
    XCTAssertNil(editor.loadErrorMessage)
    XCTAssertEqual(editor.filterGroupWarning, "规则组加载失败，已保留原值，其他设置可保存。")
    XCTAssertFalse(editor.canEditFilterGroups)
    XCTAssertEqual(editor.sites.map(\.id), [1])
    editor.subscribe.include = "2160p"
    let saved = await editor.save()
    XCTAssertTrue(saved)
    let updated = try await service.fetchSubscription(id: 790)
    XCTAssertEqual(updated.filter_groups, ["组二", "组一"])
    XCTAssertEqual(updated.include, "2160p")
  }

  func testRetryMemberRuleGroupsOnlyReloadsGroupsAndDoesNotRecreateSubscription() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let endpoint = "/api/v1/rule/groups"
    await stub.setRuleGroupStatus(500)
    let editor = await prepareNewSubscription(id: 802, name: "新增订阅", tmdbID: 100, apiService: service)
    XCTAssertEqual(editor.filterGroupWarning, "原规则组已保留，其他设置可保存。服务器暂时不可用，请稍后再试")
    editor.subscribe.include = "保留草稿"
    await stub.setRuleGroupStatus(200)
    editor.retryFilterGroups()
    await editor.filterGroupTask?.value
    XCTAssertNil(editor.filterGroupWarning)
    XCTAssertTrue(editor.canEditFilterGroups)
    XCTAssertEqual(editor.filterGroups.map(\.name), ["订阅规则"])
    XCTAssertEqual(editor.subscribe.include, "保留草稿")
    let posts = await postCount()
    let groups = await stub.requestCount(method: "GET", path: endpoint)
    let sites = await stub.requestCount(method: "GET", path: "/api/v1/site/rss")
    XCTAssertEqual(posts, 1)
    XCTAssertEqual(groups, 2)
    XCTAssertEqual(sites, 1)
    await editor.cancel()
  }

  func testRuleGroupRetrySurvivesRenewalButCannotCrossAccountRoundTrip() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    let endpoint = "/api/v1/rule/groups"
    for switchAway in [false, true] {
      await stub.reset()
      let service = APIService.isolatedTestingInstance()
      let base = "http://subscribe-sheet-tests.local"
      service.replaceSessionForTesting(
        baseURL: base, token: "first", currentUser: subscriberToken(userID: 1, accessToken: "first"))
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
      let editor = SubscribeSheetViewModel(
        subscribe: Subscribe(id: 781, name: "电影", type: "电影", tmdbid: 100), apiService: service)
      await stub.setRuleGroupStatus(500)
      await editor.loadData()
      await editor.filterGroupTask?.value
      XCTAssertNotNil(editor.filterGroupWarning)
      editor.subscribe.include = "保留草稿"
      if switchAway {
        service.replaceSessionForTesting(
          baseURL: base, token: "other", currentUser: subscriberToken(userID: 2, accessToken: "other"))
      }
      service.replaceSessionForTesting(
        baseURL: base, token: "renewed", currentUser: subscriberToken(userID: 1, accessToken: "renewed"))
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
      await stub.setRuleGroupStatus(200)
      editor.retryFilterGroups()
      await editor.filterGroupTask?.value
      let count = await stub.requestCount(method: "GET", path: endpoint)
      XCTAssertEqual(count, switchAway ? 1 : 2)
      XCTAssertEqual(editor.canEditFilterGroups, !switchAway)
      XCTAssertEqual(editor.subscribe.include, "保留草稿")
    }
  }

  func testPreparedSubscriptionRevalidatesPausedRowAfterRenewalBeforeResumeOrRollback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    for action in ["save", "cancel", "changed", "switchBack"] {
      await stub.reset()
      let service = APIService.isolatedTestingInstance()
      let base = "http://subscribe-sheet-tests.local"
      service.replaceSessionForTesting(
        baseURL: base, token: "first", currentUser: subscriberToken(userID: 1, accessToken: "first"))
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
      await stub.setRuleGroupStatus(500)
      let editor = await prepareNewSubscription(id: 805, name: "换票", tmdbID: 8051, apiService: service)
      XCTAssertNotNil(editor.filterGroupWarning)
      if action == "switchBack" {
        service.replaceSessionForTesting(
          baseURL: base, token: "other", currentUser: subscriberToken(userID: 2, accessToken: "other"))
      }
      service.replaceSessionForTesting(
        baseURL: base, token: "renewed", currentUser: subscriberToken(userID: 1, accessToken: "renewed"))
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
      await stub.setRuleGroupStatus(200)
      editor.retryFilterGroups()
      await editor.filterGroupTask?.value
      if action == "changed" {
        await stub.respond(
          method: "GET", path: "/api/v1/subscribe/805",
          json: #"{"id":805,"name":"其他电影","type":"电影","tmdbid":8052,"state":"S"}"#)
      }
      if action != "cancel" {
        let saved = await editor.save()
        XCTAssertEqual(saved, action == "save", action)
      }
      await editor.cancel()
      let status = await stub.requestQueries(method: "PUT", path: "/api/v1/subscribe/status/805")
      XCTAssertEqual(status.compactMap { $0["state"] }, action == "save" ? ["S", "R"] : ["S"], action)
      let deletes = await stub.requestCount(method: "DELETE", path: "/api/v1/subscribe/805")
      let updates = await stub.requestCount(method: "PUT")
      let posts = await postCount()
      XCTAssertEqual(posts, 1)
      XCTAssertEqual(deletes, action == "cancel" ? 1 : 0, action)
      XCTAssertEqual(updates, action == "save" ? 3 : 1, action)
    }
  }

  func testRuleGroupRenewalWhileLoadingKeepsApplicableResult() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let base = "http://subscribe-sheet-tests.local"
    service.replaceSessionForTesting(
      baseURL: base, token: "first", currentUser: subscriberToken(userID: 1, accessToken: "first"))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let path = "/api/v1/rule/groups"
    await stub.suspend(path: path)
    let editor = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 781, name: "电影", type: "电影", tmdbid: 100), apiService: service)
    await editor.loadData()
    try await waitUntil("规则组请求已开始") { await stub.requestCount(method: "GET", path: path) == 1 }
    let pending = try XCTUnwrap(editor.filterGroupTask)
    service.replaceSessionForTesting(
      baseURL: base, token: "renewed", currentUser: subscriberToken(userID: 1, accessToken: "renewed"))
    await stub.release(path: path)
    await pending.value
    XCTAssertFalse(editor.filterGroups.isEmpty)
    XCTAssertTrue(editor.canEditFilterGroups)
    XCTAssertNil(editor.filterGroupWarning)
    let count = await stub.requestCount(method: "GET", path: path)
    XCTAssertEqual(count, 1)
  }

  func testPendingMemberRulesDoNotBlockFormRetryOrPublishAfterAccountSwitch() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let path = "/api/v1/rule/groups"
    await stub.suspend(path: path)
    let editor = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 781, name: "电影", type: "电影", tmdbid: 100), apiService: service)
    await stub.respond(method: "GET", path: "/api/v1/site/rss", json: #"{"success":false,"message":"站点暂不可用"}"#)
    let first = await editor.loadData()
    XCTAssertFalse(first)
    XCTAssertTrue(editor.canRetryLoad)
    await stub.respond(method: "GET", path: "/api/v1/site/rss", json: "[]")
    var continued = false
    let retry = Task { continued = await editor.reloadBeforeContinuing() }
    try await waitUntil("规则组请求已开始") { await stub.requestCount(method: "GET", path: path) == 1 }
    try await waitUntil("不等规则组就能继续保存") { continued }
    XCTAssertFalse(editor.isLoading)
    XCTAssertFalse(editor.canEditFilterGroups)
    let pending = try XCTUnwrap(editor.filterGroupTask)
    let saved = await editor.save()
    XCTAssertTrue(saved)
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "other", currentUser: subscriberToken(userID: 35, accessToken: "other"))
    await stub.release(path: path)
    await pending.value
    await retry.value
    XCTAssertNil(editor.filterGroupWarning)
    XCTAssertTrue(editor.filterGroups.isEmpty)
    XCTAssertFalse(editor.canEditFilterGroups)
  }

  func testCancelledRuleGroupLoadDoesNotBecomeRetryableFailure() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let path = "/api/v1/rule/groups"
    await stub.suspend(path: path)
    let editor = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 781, name: "电影", type: "电影", tmdbid: 100), apiService: service)
    await editor.loadData()
    try await waitUntil("规则组请求已开始") { await stub.requestCount(method: "GET", path: path) == 1 }
    let pending = try XCTUnwrap(editor.filterGroupTask)
    await editor.cancel()
    await stub.release(path: path)
    await pending.value
    XCTAssertTrue(pending.isCancelled)
    XCTAssertNil(editor.filterGroupWarning)
    XCTAssertNil(editor.loadErrorMessage)
    XCTAssertFalse(editor.canEditFilterGroups)
  }

  func testMemberRuleGroupsWaitForVersionAndPreserveSelectionAcrossRecovery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    var subscription = Subscribe(id: 781, name: "订阅", type: "电影", tmdbid: 100)
    subscription.filter_groups = ["原有规则"]
    let editor = SubscribeSheetViewModel(subscribe: subscription, apiService: service)
    await editor.loadData()
    await editor.filterGroupTask?.value
    XCTAssertTrue(editor.canEditFilterGroups)
    XCTAssertFalse(editor.filterGroups.isEmpty)

    service.settingsForTesting = nil
    XCTAssertTrue(editor.filterGroups.isEmpty)
    XCTAssertFalse(editor.canEditFilterGroups)
    XCTAssertFalse(editor.canRetryFilterGroups)
    XCTAssertTrue(editor.filterGroupWarning?.contains("版本待核实") == true)
    XCTAssertEqual(editor.subscribe.filter_groups, ["原有规则"])

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    XCTAssertTrue(editor.canEditFilterGroups)
    XCTAssertTrue(editor.filterGroups.isEmpty)
    XCTAssertNil(editor.filterGroupWarning)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    await editor.filterGroupTask?.value
    XCTAssertTrue(editor.canEditFilterGroups)
    XCTAssertFalse(editor.filterGroups.isEmpty)
    XCTAssertEqual(editor.subscribe.filter_groups, ["原有规则"])
    let queries = await stub.requestCount(method: "GET", path: "/api/v1/rule/groups")
    XCTAssertEqual(queries, 2)
  }

  func testLegacyMemberCanClearSavedGroupsWithoutQueryingGroupOptions() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    var subscription = Subscribe(id: 781, name: "旧订阅", type: "电影", tmdbid: 100)
    subscription.filter_groups = ["原有规则"]
    let editor = SubscribeSheetViewModel(subscribe: subscription, apiService: service)
    await editor.loadData()
    XCTAssertTrue(editor.canEditFilterGroups)
    XCTAssertEqual(editor.subscribe.filter_groups, ["原有规则"])
    editor.subscribe.filter_groups = SubscribeRuleChoices.filterGroups(
      current: editor.subscribe.filter_groups, selected: [], optionOrder: editor.filterGroups.map(\.name))
    XCTAssertEqual(editor.subscribe.filter_groups, [])
    let saved = await editor.save()
    XCTAssertTrue(saved)
    var body = await stub.requestBody(method: "PUT", path: "/api/v1/subscribe")
    if body == nil {
      body = await stub.requestBody(method: "PUT", path: "/api/v1/subscribe/")
    }
    let update = try JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any]
    XCTAssertEqual(update?["filter_groups"] as? [String], [])
    let queries = await stub.requestCount(method: "GET", path: "/api/v1/rule/groups")
    XCTAssertEqual(queries, 0)
  }

  func testLoadDataSkipsFilterGroupsForStandardUserWithSubscribePermission() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    service.tokenForTesting = "standard-user"
    service.currentUserForTesting = Token(
      access_token: "standard-user",
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: false,
        UserPermissionKey.search.rawValue: false,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_name: "standard",
      avatar: nil)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 780, name: "普通订阅账号", type: "电影", tmdbid: 123459),
      isNewSubscription: false,
      apiService: service
    )

    await viewModel.loadData()

    XCTAssertTrue(viewModel.filterGroups.isEmpty)
    let filterGroupsRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/system/setting/UserFilterRuleGroups")
    XCTAssertEqual(filterGroupsRequestCount, 0)
  }

  func testAdminRuleGroupFailureKeepsFormAndRetryOnlyLoadsGroups() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSuperSubscriber(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let path = "/api/v1/system/setting/UserFilterRuleGroups"
    await stub.respond(method: "GET", path: path, json: #"{"success":false,"message":"不可用"}"#)
    var existing = Subscribe(id: 789, name: "管理员", type: "电影", tmdbid: 103)
    existing.filter_groups = ["已有规则"]
    let editor = SubscribeSheetViewModel(subscribe: existing, apiService: service)
    let loaded = await editor.loadData()
    await editor.filterGroupTask?.value
    XCTAssertTrue(loaded)
    XCTAssertNil(editor.loadErrorMessage)
    XCTAssertNotNil(editor.filterGroupWarning)
    editor.subscribe.include = "2160p"
    await stub.respond(method: "GET", path: path, json: #"{"value":[{"name":"已有规则"}]}"#)
    editor.retryFilterGroups()
    await editor.filterGroupTask?.value
    XCTAssertEqual(editor.filterGroups.map(\.name), ["已有规则"])
    XCTAssertEqual(editor.subscribe.filter_groups, ["已有规则"])
    XCTAssertEqual(editor.subscribe.include, "2160p")
    XCTAssertNil(editor.filterGroupWarning)
    let siteRequests = await stub.requestCount(method: "GET", path: "/api/v1/site/rss")
    XCTAssertEqual(siteRequests, 1)
  }

  func testLoadDataLoadsFilterGroupsForSuperUserWithSubscribePermission() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSuperSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 783, name: "超管订阅账号", type: "电影", tmdbid: 123462),
      isNewSubscription: false,
      apiService: service
    )

    await viewModel.loadData()

    await viewModel.filterGroupTask?.value
    XCTAssertEqual(viewModel.filterGroups.map(\.name), ["普通规则组"])
    let filterGroupsRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/system/setting/UserFilterRuleGroups")
    XCTAssertEqual(filterGroupsRequestCount, 1)
  }

  func testLoadDataSkipsEpisodeGroupsForAniListWithAuxiliaryTMDBID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(
        id: 784,
        name: "AniList 辅助 TMDB",
        type: "电视剧",
        tmdbid: 817_002,
        anilistid: 154_587,
        media_source: "anilist",
        media_id: "154587"
      ),
      apiService: service
    )

    await viewModel.loadData()

    XCTAssertNil(viewModel.loadErrorMessage)
    XCTAssertTrue(viewModel.episodeGroups.isEmpty)
    let requestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/media/groups/817002")
    XCTAssertEqual(requestCount, 0)
  }

  func testLoadDataLoadsEpisodeGroupsForLegacyTMDBSubscriptionWithoutSource() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/groups/817003",
      json: #"[{"id":"group-a","name":"官方排序","group_count":2,"episode_count":24}]"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(
        id: 785,
        name: "旧 TMDB 订阅",
        type: "电视剧",
        tmdbid: 817_003
      ),
      apiService: service
    )

    await viewModel.loadData()

    XCTAssertNil(viewModel.loadErrorMessage)
    XCTAssertEqual(viewModel.episodeGroups.map(\.name), ["官方排序"])
    let requestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/media/groups/817003")
    XCTAssertEqual(requestCount, 1)
  }

  func testLoadDataSkipsEpisodeGroupsForNonPositiveTMDBIDs() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    for tmdbID in [0, -1] {
      let viewModel = SubscribeSheetViewModel(
        subscribe: Subscribe(
          id: 786,
          name: "非法 TMDB ID",
          type: "电视剧",
          tmdbid: tmdbID
        ),
        apiService: service
      )

      await viewModel.loadData()

      XCTAssertNil(viewModel.loadErrorMessage)
      XCTAssertTrue(viewModel.episodeGroups.isEmpty)
    }

    let zeroRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/media/groups/0")
    let negativeRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/media/groups/-1")
    XCTAssertEqual(zeroRequestCount, 0)
    XCTAssertEqual(negativeRequestCount, 0)
  }

  func testLoadDataLoadsEpisodeGroupsForV3TMDBIdentityWithoutLegacyTmdbId() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/media/groups/817004",
      json: #"[{"id":"group-b","name":"播出顺序","group_count":1,"episode_count":10}]"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(
        id: 787,
        name: "v3 TMDB 订阅",
        type: "电视剧",
        media_source: "themoviedb",
        media_id: "817004"
      ),
      apiService: service
    )

    await viewModel.loadData()

    XCTAssertNil(viewModel.loadErrorMessage)
    XCTAssertEqual(viewModel.episodeGroups.map(\.name), ["播出顺序"])
    let requestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/media/groups/817004")
    XCTAssertEqual(requestCount, 1)
  }

  func testRestoringDefaultDownloaderClearsPreviouslySelectedDownloader() async throws {
    try await checkSubscriptionEdit(
      // 下载器选「默认」时，规则设置行把空选择记为未指定。
      edit: { $0.subscribe.downloader = nil },
      check: { body, saved in
        XCTAssertTrue(body["downloader"] is NSNull)
        XCTAssertNil(saved.downloader)
        XCTAssertEqual(saved.media_category_id, "category-a")
      }
    )
  }

  func testUnchangedCategoryKeepsStableIdentityWhenSavingAnotherField() async throws {
    try await checkSubscriptionEdit(
      edit: { $0.subscribe.keyword = "2160p" },
      check: { body, saved in
        XCTAssertNil(body["media_category_id"])
        XCTAssertEqual(saved.media_category_id, "category-a")
        XCTAssertEqual(saved.media_category, "电影/类别 A")
        XCTAssertEqual(saved.keyword, "2160p")
      }
    )
  }

  func testUnrelatedEditDoesNotResubmitDeletedCategoryReference() async throws {
    try await checkSubscriptionEdit(
      initialCategoryID: "deleted-category",
      edit: { $0.subscribe.keyword = "2160p" },
      check: { body, saved in
        XCTAssertEqual(Set(body.keys), ["id", "keyword"])
        XCTAssertEqual(saved.media_category_id, "deleted-category")
        XCTAssertEqual(saved.keyword, "2160p")
      })
  }

  func testEditingCategoryPathReplacesPreviouslySelectedStableCategory() async throws {
    try await checkSubscriptionEdit(
      edit: { $0.mediaCategoryText = "电影/类别 B" },
      check: { body, saved in
        XCTAssertFalse(body.keys.contains("media_category_id"))
        XCTAssertNil(saved.media_category_id)
        XCTAssertEqual(saved.media_category, "电影/类别 B")
      }
    )
  }

  func testClearingCategoryPathClearsPreviouslySelectedStableCategory() async throws {
    try await checkSubscriptionEdit(
      edit: { $0.mediaCategoryText = "" },
      check: { body, saved in
        XCTAssertFalse(body.keys.contains("media_category_id"))
        XCTAssertTrue(body["media_category"] is NSNull)
        XCTAssertNil(saved.media_category_id)
        XCTAssertNil(saved.media_category)
      }
    )
  }

  func testUnchangedEmptyCategoryTextPreservesStableIDWhenTheOriginalPathIsNull() async throws {
    try await checkSubscriptionEdit(
      initialCategoryPath: nil,
      edit: { viewModel in
        // 走输入框真实的确认路径：内容未改，确认键仍会回写一次原文本。
        let coordinator = SheetTextFieldRepresentable.Coordinator(
          text: Binding(
            get: { viewModel.mediaCategoryText },
            set: { viewModel.mediaCategoryText = $0 }))
        let field = NoBlurTextField()
        field.text = viewModel.mediaCategoryText
        _ = coordinator.textFieldShouldReturn(field)
      },
      check: { body, saved in
        XCTAssertEqual(Set(body.keys), ["id"])
        XCTAssertEqual(saved.media_category_id, "category-a")
      }
    )
  }

  func testRestoringCategoryAfterClearingDoesNotEraseOriginalIdentity() async throws {
    try await checkSubscriptionEdit(
      edit: {
        $0.mediaCategoryText = ""
        $0.mediaCategoryText = "电影/类别 A"
      },
      check: { body, saved in
        XCTAssertNil(body["media_category_id"])
        XCTAssertNil(body["media_category"])
        XCTAssertEqual(saved.media_category_id, "category-a")
        XCTAssertEqual(saved.media_category, "电影/类别 A")
      })
  }

  private func checkSubscriptionEdit(
    initialCategoryPath: String? = "电影/类别 A",
    initialCategoryID: String = "category-a",
    edit: (SubscribeSheetViewModel) -> Void,
    check: ([String: Any], Subscribe) -> Void
  ) async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SubscribeSheetURLProtocol.stub.reset()
    let initial: [String: Any] = [
      "id": 790, "name": "已有分类订阅", "type": "电影",
      "media_source": "themoviedb", "media_id": "100", "downloader": "downloader-a",
      "media_category_id": initialCategoryID,
      "media_category": initialCategoryPath.map { $0 as Any } ?? NSNull(),
    ]
    try await SubscribeSheetURLProtocol.stub.storeEditableSubscription(
      json: String(decoding: JSONSerialization.data(withJSONObject: initial), as: UTF8.self)
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let original = try await service.fetchSubscription(id: 790)
    XCTAssertEqual(original.downloader, "downloader-a")
    XCTAssertEqual(original.media_category_id, initialCategoryID)
    let viewModel = SubscribeSheetViewModel(subscribe: original, apiService: service)
    edit(viewModel)
    let didSave = await viewModel.save()
    XCTAssertTrue(didSave)

    var capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
      method: "PUT", path: "/api/v1/subscribe/"
    )
    if capturedBody == nil {
      capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
        method: "PUT", path: "/api/v1/subscribe"
      )
    }
    let body = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(capturedBody)) as? [String: Any]
    )
    let saved = try await service.fetchSubscription(id: 790)
    check(body, saved)
  }

  func testSearchIntervalInputSavesHoursAndClearsToSystemDefault() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let path = "/api/v1/subscribe"
    await stub.respond(method: "PUT", path: path, json: #"{"success":true}"#)
    await stub.respond(method: "PUT", path: path + "/", json: #"{"success":true}"#)
    await stub.respond(method: "POST", path: path + "/search/788", json: #"{"success":true}"#)
    let editor = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 788, name: "测试", type: "电影"), apiService: service)

    editor.searchIntervalText = "8761"
    let invalid = await editor.save()
    XCTAssertFalse(invalid)
    let writes = await stub.requestCount(method: "PUT")
    XCTAssertEqual(writes, 0)

    for text in ["10", ""] {
      editor.searchIntervalText = text
      let saved = await editor.save()
      XCTAssertTrue(saved)
      var body = await stub.requestBody(method: "PUT", path: path)
      if body == nil { body = await stub.requestBody(method: "PUT", path: path + "/") }
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(body)) as? [String: Any])
      if text.isEmpty {
        XCTAssertTrue(json["search_interval"] is NSNull)
      } else {
        XCTAssertEqual(json["search_interval"] as? Int, 10)
      }
    }
  }

  func testSaveExistingSubscriptionSendsNullForClearedInclude() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT",
      path: "/api/v1/subscribe/",
      json: #"{"success":true}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/788",
      json: #"{"id":788,"name":"清空包含词","type":"电影","include":null}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    // 生产中可编辑的现有订阅都来自后端响应解码；保存只回传读到的键。
    let existing = try JSONDecoder().decode(
      Subscribe.self,
      from: Data(#"{"id":788,"name":"清空包含词","type":"电影","include":"WEB-DL"}"#.utf8)
    )
    let viewModel = SubscribeSheetViewModel(
      subscribe: existing,
      apiService: service
    )
    viewModel.subscribe.include = nil

    let didSave = await viewModel.save()
    XCTAssertTrue(didSave)

    var capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
      method: "PUT",
      path: "/api/v1/subscribe/"
    )
    if capturedBody == nil {
      capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
        method: "PUT",
        path: "/api/v1/subscribe"
      )
    }
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(capturedBody)) as? [String: Any])
    XCTAssertTrue(json["include"] is NSNull)

    let reread = try await service.fetchSubscription(id: 788)
    XCTAssertNil(reread.include)
  }

  func testSaveExistingSubscriptionSendsEmptyArraysForClearedSitesAndFilterGroups() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT",
      path: "/api/v1/subscribe/",
      json: #"{"success":true}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/789",
      json: #"{"id":789,"name":"清空站点","type":"电影","sites":[],"filter_groups":[]}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(
        id: 789,
        name: "清空站点",
        type: "电影",
        sites: [3, 5],
        filter_groups: ["组A"]
      ),
      apiService: service
    )
    viewModel.subscribe.sites = []
    viewModel.subscribe.filter_groups = []

    let didSave = await viewModel.save()
    XCTAssertTrue(didSave)

    var capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
      method: "PUT",
      path: "/api/v1/subscribe/"
    )
    if capturedBody == nil {
      capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
        method: "PUT",
        path: "/api/v1/subscribe"
      )
    }
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(capturedBody)) as? [String: Any])
    XCTAssertEqual((json["sites"] as? [Any])?.count, 0)
    XCTAssertEqual((json["filter_groups"] as? [Any])?.count, 0)
    XCTAssertFalse(json["sites"] is NSNull)
    XCTAssertFalse(json["filter_groups"] is NSNull)

    let reread = try await service.fetchSubscription(id: 789)
    XCTAssertEqual(reread.sites ?? [], [])
    XCTAssertEqual(reread.filter_groups ?? [], [])
  }

  func testLoadDataShowsOnlyActiveSites() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/site/rss",
      json:
        #"[{"id":1,"name":"启用站点","is_active":true},{"id":2,"name":"停用站点","is_active":false}]"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 780, name: "站点过滤", type: "电影", tmdbid: 123459),
      apiService: service
    )
    await viewModel.loadData()

    XCTAssertEqual(viewModel.sites.map(\.name), ["启用站点"])
  }

  func testLoadDataForNewSubscriptionDoesNotForceUnsetBestVersionToZero() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(
        id: nil,
        name: "默认配置新订阅",
        type: "电视剧",
        season: 1,
        doubanid: "douban-new",
        mediaid: "douban:douban-new"
      ),
      isNewSubscription: true,
      apiService: service
    )

    await viewModel.loadData()

    var capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
      method: "POST",
      path: "/api/v1/subscribe/"
    )
    if capturedBody == nil {
      capturedBody = await SubscribeSheetURLProtocol.stub.requestBody(
        method: "POST",
        path: "/api/v1/subscribe"
      )
    }
    let body = try XCTUnwrap(capturedBody)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let postCountWithSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST",
      path: "/api/v1/subscribe/"
    )
    let postCountWithoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST",
      path: "/api/v1/subscribe"
    )
    XCTAssertEqual(postCountWithSlash + postCountWithoutSlash, 1)
    XCTAssertFalse(json.keys.contains("best_version"))
    XCTAssertFalse(json.keys.contains("best_version_full"))
    XCTAssertEqual(json["mediaid"] as? String, "douban:douban-new")
  }

  func testLoadDataUsesFinalLookupAndEditsExistingSubscriptionWithoutPosting() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/123456",
      json: #"{"id":812,"name":"已有订阅","type":"电影","tmdbid":123456}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/812",
      json: #"{"id":812,"name":"已有订阅","type":"电影","tmdbid":123456,"state":"R"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "复用旧订阅", type: "电影", tmdbid: 123456),
      isNewSubscription: true,
      apiService: service
    )

    await viewModel.loadData()
    await viewModel.cancel()

    let lookupRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/media/123456")
    let postCountWithoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe")
    let postCountWithSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/")
    let pauseRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/812")
    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/812")
    XCTAssertEqual(lookupRequestCount, 1)
    XCTAssertEqual(postCountWithoutSlash + postCountWithSlash, 0)
    XCTAssertEqual(pauseRequestCount, 0)
    XCTAssertEqual(deleteRequestCount, 0)
    XCTAssertFalse(viewModel.isNewSubscription)
    XCTAssertEqual(viewModel.subscribe.id, 812)
  }

  func testLoadDataAsksToWaitWhenSeasonIsHeldByEpisodeTrial() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/123480",
      json: #"{"id":814,"name":"试看中","type":"电视剧","tmdbid":123480,"season":2}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/814",
      json: #"{"id":814,"name":"试看中","type":"电视剧","tmdbid":123480,"season":2,"state":"S","filter":"tv-episode-trial-1800000000-a"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    try recordLocalTrial(
      service,
      #"{"id":814,"name":"试看中","type":"电视剧","tmdbid":123480,"season":2,"state":"S","filter":"tv-episode-trial-1800000000-a"}"#)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "试看中", type: "电视剧", season: 2, tmdbid: 123480),
      isNewSubscription: true,
      apiService: service
    )

    let loaded = await viewModel.loadData()
    await viewModel.cancel()

    let postCount =
      await SubscribeSheetURLProtocol.stub.requestCount(method: "POST", path: "/api/v1/subscribe/")
      + SubscribeSheetURLProtocol.stub.requestCount(method: "POST", path: "/api/v1/subscribe")
    let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/814")
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/814")
    XCTAssertFalse(loaded)
    XCTAssertTrue(viewModel.isHeldByEpisodeTrial)
    XCTAssertTrue(viewModel.canCancelEpisodeTrial, "普通账号能取消本人在这台设备发起的试看，关闭弹窗不自动取消")
    XCTAssertNil(viewModel.loadErrorMessage)
    XCTAssertTrue(viewModel.isNewSubscription)
    XCTAssertNil(viewModel.subscribe.id)
    XCTAssertEqual([postCount, pauseCount, deleteCount], [0, 0, 0])
  }

  func testSeasonHeldByACancellingTrialSaysSo() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let trial = #"{"id":817,"name":"取消中","type":"电视剧","tmdbid":123483,"season":2,"state":"S","filter":"tv-episode-trial-1800000000-c"}"#
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/subscribe/media/123483", json: trial)
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/subscribe/817", json: trial)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureTrialAdmin(service)
    try recordLocalTrial(service, trial, cancelling: true)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "取消中", type: "电视剧", season: 2, tmdbid: 123483),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    XCTAssertFalse(loaded)
    XCTAssertTrue(viewModel.isHeldByEpisodeTrial)
    XCTAssertTrue(viewModel.isHeldTrialCancelling, "提示框显示「正在取消试看」，不再提供取消")
    await viewModel.cancel()
  }

  func testCancellingEpisodeTrialReleasesSeasonThenPreparesSubscriptionAgain() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let trial = #"{"id":816,"name":"试看中","type":"电视剧","tmdbid":123482,"season":2,"state":"S","filter":"tv-episode-trial-1800000000-c","include":"WEB","username":"subscribe-sheet-admin"}"#
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123482", json: #"{"id":816,"tmdbid":123482,"season":2}"#)
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/subscribe/816", json: trial)
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/subscribe/", json: "[\(trial)]")
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/subscribe", json: "[\(trial)]")
    await SubscribeSheetURLProtocol.stub.respond(method: "DELETE", path: "/api/v1/subscribe/816", json: #"{"success":true}"#)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureTrialAdmin(service)
    try recordLocalTrial(service, trial)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "试看中", type: "电视剧", season: 2, tmdbid: 123482),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    XCTAssertFalse(loaded)
    XCTAssertTrue(viewModel.isHeldByEpisodeTrial)
    XCTAssertTrue(viewModel.canCancelEpisodeTrial)

    let release = viewModel.cancelEpisodeTrialAndContinue()
    XCTAssertFalse(viewModel.isHeldByEpisodeTrial, "提示标记同步放下，关提示框不会关掉订阅面板")
    XCTAssertTrue(viewModel.isReleasingEpisodeTrial)
    await release?.value

    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/816")
    let lookupCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/media/123482")
    XCTAssertEqual(deleteCount, 1)
    XCTAssertEqual(lookupCount, 2, "取消后重新查询并准备订阅")
    XCTAssertFalse(viewModel.isReleasingEpisodeTrial)
    await viewModel.cancel()
  }

  /// 按已有订阅打开的就是本机正在试看的订阅（复用分享时 MoviePilot 按季去重拿回了它）：只提示等试看结束，不进编辑。
  func testOpeningTheLocalTrialSubscriptionForEditingAsksToWait() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureTrialAdmin(service)
    let json =
      #"{"id":818,"name":"试看中","type":"电视剧","tmdbid":123484,"season":2,"state":"S","filter":"tv-episode-trial-1800000000-f"}"#
    try recordLocalTrial(service, json)

    let viewModel = SubscribeSheetViewModel(
      subscribe: try JSONDecoder().decode(Subscribe.self, from: Data(json.utf8)),
      isNewSubscription: false,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    await viewModel.cancel()

    XCTAssertFalse(loaded)
    XCTAssertTrue(viewModel.isHeldByEpisodeTrial)
    XCTAssertFalse(viewModel.canCancelEpisodeTrial, "编辑的就是试看订阅，取消后没有可编辑的，只提示等试看结束")
    let writes =
      await SubscribeSheetURLProtocol.stub.requestCount(method: "PUT")
      + SubscribeSheetURLProtocol.stub.requestCount(method: "DELETE")
    XCTAssertEqual(writes, 0)
  }

  /// 别的设备留下的试看订阅没有本机凭据，按普通订阅处理：打开来编辑，不拦着，也不取消。
  func testOtherDevicesTrialOpensAsAnOrdinarySubscription() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123483", json: #"{"id":817,"tmdbid":123483,"season":1}"#)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/817",
      json: #"{"id":817,"name":"别处的试看","type":"电视剧","tmdbid":123483,"season":1,"state":"S","filter":"tv-episode-trial-1800000000-d"}"#)
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/media/groups/123483", json: "[]")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureTrialAdmin(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "别处的试看", type: "电视剧", season: 1, tmdbid: 123483),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    XCTAssertTrue(loaded)
    XCTAssertFalse(viewModel.isHeldByEpisodeTrial)
    XCTAssertFalse(viewModel.isNewSubscription, "按已有订阅打开编辑")
    XCTAssertEqual(viewModel.subscribe.id, 817)
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(method: "DELETE")
    XCTAssertEqual(deleteCount, 0)
  }

  /// 新增时后端按季去重拿回了别的设备的试看订阅：不是本次新建的，按已有订阅编辑，不暂停也不回滚。
  func testCreatedReceiptForOtherDevicesTrialIsEditedNotRolledBack() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123485", json: "{}")
    let createResponse = #"{"success":true,"message":"订阅已存在","data":{"id":819}}"#
    await SubscribeSheetURLProtocol.stub.respond(method: "POST", path: "/api/v1/subscribe", json: createResponse)
    await SubscribeSheetURLProtocol.stub.respond(method: "POST", path: "/api/v1/subscribe/", json: createResponse)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/819",
      json: #"{"id":819,"name":"别处的试看","type":"电视剧","tmdbid":123485,"season":1,"state":"S","filter":"tv-episode-trial-1800000000-f"}"#)
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/media/groups/123485", json: "[]")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureTrialAdmin(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "别处的试看", type: "电视剧", season: 1, tmdbid: 123485),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    await viewModel.cancel()

    let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/819")
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/819")
    XCTAssertTrue(loaded)
    XCTAssertFalse(viewModel.isNewSubscription)
    XCTAssertFalse(viewModel.isHeldByEpisodeTrial)
    XCTAssertEqual(pauseCount, 0)
    XCTAssertEqual(deleteCount, 0)
  }

  /// 准备一次新增：发“新增”前的订阅列表、“新增”拿回的 ID 和按 ID 读回的样子都由调用方给。
  private func stubCreate(
    tmdbID: Int, existingList: String, returnedID: Int, readBack: String
  ) async {
    await SubscribeSheetURLProtocol.stub.reset()
    for path in ["/api/v1/subscribe", "/api/v1/subscribe/"] {
      await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: path, json: existingList)
      await SubscribeSheetURLProtocol.stub.respond(
        method: "POST", path: path, json: #"{"success":true,"message":"新增订阅成功","data":{"id":\#(returnedID)}}"#)
    }
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/\(tmdbID)", json: "{}")
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/\(returnedID)", json: readBack)
    await SubscribeSheetURLProtocol.stub.respond(method: "GET", path: "/api/v1/media/groups/\(tmdbID)", json: "[]")
  }

  private func postCount() async -> Int {
    let withSlash = await SubscribeSheetURLProtocol.stub.requestCount(method: "POST", path: "/api/v1/subscribe/")
    let withoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(method: "POST", path: "/api/v1/subscribe")
    return withSlash + withoutSlash
  }

  func testNewSubscriptionSurfacesRejectionAndKeepsUnknownReceiptSeparate() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    for (response, expected) in [
      (#"{"success":false,"message_i18n":"  站点无权限  ","message":"forbidden"}"#, "站点无权限"),
      (#"{"success":false,"message_i18n":" ","message":"已存在"}"#, "已存在"),
      (#"{"success":false,"message":"https://service.local/?token=hidden"}"#, "订阅准备失败，请重试。"),
      (#"{"message":"已存在"}"#, APIError.unconfirmedWriteText),
    ] {
      await stubCreate(tmdbID: 123490, existingList: "[]", returnedID: 830, readBack: "{}")
      for path in ["/api/v1/subscribe", "/api/v1/subscribe/"] {
        await SubscribeSheetURLProtocol.stub.respond(method: "POST", path: path, json: response)
      }
      let model = SubscribeSheetViewModel(
        subscribe: Subscribe(name: "测试订阅", type: "电视剧", season: 1, tmdbid: 123490),
        isNewSubscription: true, apiService: service)
      let loaded = await model.loadData()
      XCTAssertFalse(loaded)
      XCTAssertEqual(model.loadErrorMessage, expected)
      XCTAssertEqual(model.mustClose, expected == APIError.unconfirmedWriteText)
      XCTAssertNil(model.subscribe.id)
      let submitted = await postCount()
      XCTAssertEqual(submitted, 1)
    }
  }

  func testCreateReturningAnExistingSubscriptionEditsItWithoutPausingOrRollingBack() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let existing = #"{"id":830,"name":"已有订阅","type":"电视剧","tmdbid":123490,"season":1,"state":"R","username":"subscribe-sheet"}"#
    await stubCreate(tmdbID: 123490, existingList: "[\(existing)]", returnedID: 830, readBack: existing)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "已有订阅", type: "电视剧", season: 1, tmdbid: 123490),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    await viewModel.cancel()

    let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/830")
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/830")
    XCTAssertTrue(loaded)
    XCTAssertFalse(viewModel.isNewSubscription, "改为编辑原本就有的订阅")
    XCTAssertEqual(viewModel.subscribe.id, 830)
    XCTAssertEqual(viewModel.subscribe.state, "R", "原本就有的订阅不被暂停")
    XCTAssertEqual(pauseCount, 0)
    XCTAssertEqual(deleteCount, 0, "关面板不删原本就有的订阅")
  }

  func testCreateReturningANewIDIsPausedAndRolledBack() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let other = #"{"id":830,"name":"别的剧","type":"电视剧","tmdbid":999,"season":1,"state":"R","username":"subscribe-sheet"}"#
    let created = #"{"id":831,"name":"新订阅","type":"电视剧","tmdbid":123491,"season":1,"state":"N","username":"subscribe-sheet"}"#
    await stubCreate(tmdbID: 123491, existingList: "[\(other)]", returnedID: 831, readBack: created)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "新订阅", type: "电视剧", season: 1, tmdbid: 123491),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()
    await viewModel.cancel()

    let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/831")
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/831")
    XCTAssertTrue(loaded)
    XCTAssertTrue(viewModel.isNewSubscription)
    XCTAssertEqual(pauseCount, 1, "本次新建的照常暂停")
    XCTAssertEqual(deleteCount, 1, "关面板回滚本次新建的")
  }

  func testSubscriptionListFailureStopsBeforeCreating() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await stubCreate(tmdbID: 123492, existingList: "[]", returnedID: 832, readBack: "{}")
    await SubscribeSheetURLProtocol.stub.fail(method: "GET", path: "/api/v1/subscribe", status: 504)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "列表读不到", type: "电视剧", season: 1, tmdbid: 123492),
      isNewSubscription: true,
      apiService: service
    )
    let loaded = await viewModel.loadData()

    let posts = await postCount()
    XCTAssertFalse(loaded)
    XCTAssertEqual(posts, 0, "读不到已有订阅就不新增")
    XCTAssertTrue(viewModel.canRetryLoad)
    XCTAssertEqual(viewModel.loadErrorMessage, "服务器暂时不可用，请稍后再试")
    XCTAssertNil(viewModel.subscribe.id)
  }

  func testCreateReturningASubscriptionThisAccountCannotSeeIsLeftAlone() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    for (type, season, subject) in [("电视剧", 1, "这一季"), ("电影", nil, "这部电影")] as [(String, Int?, String)] {
      // MoviePilot 对当前账号无权查看的订阅返回空对象。
      await stubCreate(tmdbID: 123493, existingList: "[]", returnedID: 833, readBack: "{}")
      service.baseURLForTesting = "http://subscribe-sheet-tests.local"
      configureSubscriber(service)

      let viewModel = SubscribeSheetViewModel(
        subscribe: Subscribe(name: "别人的订阅", type: type, season: season, tmdbid: 123493),
        isNewSubscription: true,
        apiService: service
      )
      let loaded = await viewModel.loadData()
      await viewModel.cancel()

      let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
        method: "PUT", path: "/api/v1/subscribe/status/833")
      let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
        method: "DELETE", path: "/api/v1/subscribe/833")
      XCTAssertFalse(loaded)
      XCTAssertEqual(viewModel.loadErrorMessage, subject + "已有订阅，但当前账号无法查看或修改它。")
      XCTAssertTrue(viewModel.mustClose)
      XCTAssertEqual(pauseCount, 0)
      XCTAssertEqual(deleteCount, 0)
    }
  }

  func testCreatedReceiptForEpisodeTrialRowIsNeitherEditedNorRolledBack() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    // 查询时还没有试看订阅，新增时后端按季去重拿回了刚建好的试看订阅。
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123481", json: "{}")
    let createResponse = #"{"success":true,"message":"订阅已存在","data":{"id":815}}"#
    await SubscribeSheetURLProtocol.stub.respond(method: "POST", path: "/api/v1/subscribe", json: createResponse)
    await SubscribeSheetURLProtocol.stub.respond(method: "POST", path: "/api/v1/subscribe/", json: createResponse)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/815",
      json: #"{"id":815,"name":"刚开始试看","type":"电视剧","tmdbid":123481,"season":1,"state":"S","filter":"tv-episode-trial-1800000000-b"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    try recordLocalTrial(
      service,
      #"{"id":815,"name":"刚开始试看","type":"电视剧","tmdbid":123481,"season":1,"state":"S","filter":"tv-episode-trial-1800000000-b"}"#)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "刚开始试看", type: "电视剧", season: 1, tmdbid: 123481),
      isNewSubscription: true,
      apiService: service
    )

    let loaded = await viewModel.loadData()
    await viewModel.cancel()

    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/815")
    let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/815")
    XCTAssertFalse(loaded)
    XCTAssertTrue(viewModel.isHeldByEpisodeTrial)
    XCTAssertNil(viewModel.subscribe.id)
    XCTAssertEqual(pauseCount, 0, "认出是试看订阅之前不暂停")
    XCTAssertEqual(deleteCount, 0)
  }

  func testLoadDataDoesNotPostWhenFinalLookupFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe/media/123457")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "查询失败", type: "电影", tmdbid: 123457),
      isNewSubscription: true,
      apiService: service
    )

    await viewModel.loadData()

    let postCountWithoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe")
    let postCountWithSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/")
    XCTAssertEqual(postCountWithoutSlash + postCountWithSlash, 0)
    XCTAssertTrue(viewModel.canRetryLoad)
    XCTAssertEqual(viewModel.loadErrorMessage, "订阅准备失败，请重试。")
  }

  func testLoadDataDoesNotPostWithoutAResolvableMediaIdentity() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "缺少媒体标识", type: "电影"),
      isNewSubscription: true,
      apiService: service
    )

    await viewModel.loadData()

    let postCountWithoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe")
    let postCountWithSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/")
    XCTAssertEqual(postCountWithoutSlash + postCountWithSlash, 0)
    XCTAssertTrue(viewModel.canRetryLoad)
    XCTAssertEqual(viewModel.loadErrorMessage, "暂时无法确认订阅状态，请重试。")
  }

  func testConcurrentLoadDataCallsUseOneLookupAndOnePost() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(
      path: "/api/v1/subscribe/media/123459")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "并发重试", type: "电影", tmdbid: 123459),
      isNewSubscription: true,
      apiService: service
    )
    let firstLoad = Task { await viewModel.loadData() }
    try await waitUntil("first subscription lookup starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/subscribe/media/123459") == 1
    }

    let duplicateLoad = Task { await viewModel.loadData() }
    _ = await duplicateLoad.value

    XCTAssertTrue(viewModel.isLoading)
    let lookupCountWhileSuspended = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/media/123459")
    XCTAssertEqual(lookupCountWhileSuspended, 1)

    await SubscribeSheetURLProtocol.stub.release(
      path: "/api/v1/subscribe/media/123459")
    _ = await firstLoad.value

    let finalLookupCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/media/123459")
    let postCountWithoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe")
    let postCountWithSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/")
    XCTAssertEqual(finalLookupCount, 1)
    XCTAssertEqual(postCountWithoutSlash + postCountWithSlash, 1)
    XCTAssertFalse(viewModel.isLoading)
  }

  func testDismissDuringPostRollsBackReturnedSubscriptionExactlyOnce() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(method: "POST", path: "/api/v1/subscribe")
    await SubscribeSheetURLProtocol.stub.respond(
      method: "POST",
      path: "/api/v1/subscribe",
      json: #"{"success":true,"message":"任意展示文案","data":{"id":813}}"#
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/813",
      json: #"{"id":813,"name":"晚到创建","type":"电影","tmdbid":123458,"state":"R"}"#)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "晚到创建", type: "电影", tmdbid: 123458),
      isNewSubscription: true,
      apiService: service
    )
    let loadTask = Task { await viewModel.loadData() }
    try await waitUntil("subscription POST starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "POST", path: "/api/v1/subscribe") == 1
    }

    await viewModel.cancel()
    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe")
    _ = await loadTask.value
    await viewModel.cancel()

    let pauseRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/813")
    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/813")
    XCTAssertEqual(pauseRequestCount, 0)
    XCTAssertEqual(deleteRequestCount, 1)
  }

  /// 新增请求还没返回时关掉面板，返回的却是同季的试看订阅：不能把它当成刚建的订阅暂停或回滚删掉。
  func testDismissDuringPostKeepsReturnedEpisodeTrialRow() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123482", json: "{}")
    await SubscribeSheetURLProtocol.stub.suspend(method: "POST", path: "/api/v1/subscribe")
    await SubscribeSheetURLProtocol.stub.respond(
      method: "POST", path: "/api/v1/subscribe",
      json: #"{"success":true,"message":"订阅已存在","data":{"id":816}}"#)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/816",
      json: #"{"id":816,"name":"晚到试看","type":"电视剧","tmdbid":123482,"season":1,"state":"S","filter":"tv-episode-trial-1800000000-c"}"#)
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "晚到试看", type: "电视剧", season: 1, tmdbid: 123482),
      isNewSubscription: true,
      apiService: service
    )
    let loadTask = Task { await viewModel.loadData() }
    try await waitUntil("subscription POST starts") {
      await SubscribeSheetURLProtocol.stub.requestCount(method: "POST", path: "/api/v1/subscribe") == 1
    }
    await viewModel.cancel()
    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe")
    _ = await loadTask.value
    await viewModel.cancel()

    let pauseCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/816")
    let deleteCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/816")
    XCTAssertEqual(pauseCount, 0)
    XCTAssertEqual(deleteCount, 0)
  }

  func testNewSubscriptionLoadStopsWhenPauseFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT",
      path: "/api/v1/subscribe/status/801",
      json: #"{"success":false,"message":"暂停订阅失败"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "暂停失败", type: "电影", tmdbid: 8801),
      isNewSubscription: true,
      apiService: service
    )
    await viewModel.loadData()

    XCTAssertEqual(viewModel.subscribe.id, 801)
    XCTAssertEqual(viewModel.loadErrorMessage, "暂停订阅失败")
    let firstDetailRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/801")
    let siteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/site/rss")
    XCTAssertEqual(firstDetailRequestCount, 1, "暂停前先读一遍，认清不是试看订阅")
    XCTAssertEqual(siteRequestCount, 0)
    XCTAssertTrue(viewModel.canRetryLoad)

    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT",
      path: "/api/v1/subscribe/status/801",
      json: #"{"success":true}"#
    )
    await viewModel.loadData()

    let postCountWithoutSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe")
    let postCountWithSlash = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/")
    let pauseRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/801")
    let finalDetailRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "GET", path: "/api/v1/subscribe/801")
    XCTAssertEqual(postCountWithoutSlash + postCountWithSlash, 1)
    XCTAssertEqual(pauseRequestCount, 2)
    XCTAssertEqual(finalDetailRequestCount, 2, "重试不再重读认领，只在暂停后读一次")
    XCTAssertNil(viewModel.loadErrorMessage)
    XCTAssertFalse(viewModel.canRetryLoad)
  }

  func testPendingLoadDataDoesNotPublishOptionsAfterSubscribePermissionIsRestricted()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.suspend(path: "/api/v1/system/setting/UserFilterRuleGroups")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSuperSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 782, name: "权限降级", type: "电影", tmdbid: 123461),
      isNewSubscription: false,
      apiService: service
    )

    let loadTask = Task { await viewModel.loadData() }
    try await waitUntil("filter groups request started") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/system/setting/UserFilterRuleGroups") == 1
    }

    let pending = try XCTUnwrap(viewModel.filterGroupTask)
    let loaded = await loadTask.value
    XCTAssertTrue(loaded)
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertFalse(viewModel.canEditFilterGroups)
    configureNoSubscribeUser(service)
    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/system/setting/UserFilterRuleGroups")
    await pending.value

    XCTAssertTrue(viewModel.sites.isEmpty)
    XCTAssertTrue(viewModel.downloaders.isEmpty)
    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertTrue(viewModel.filterGroups.isEmpty)
  }

  func testSubscribeSheetLoadDoesNotRequestOptionsWithoutPermission() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureNoSubscribeUser(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 781, name: "无订阅权限", type: "电影", tmdbid: 123460),
      isNewSubscription: false,
      apiService: service
    )
    await viewModel.loadData()

    XCTAssertTrue(viewModel.sites.isEmpty)
    XCTAssertTrue(viewModel.downloaders.isEmpty)
    XCTAssertTrue(viewModel.directories.isEmpty)
    XCTAssertTrue(viewModel.filterGroups.isEmpty)

    let requestCount = await SubscribeSheetURLProtocol.stub.totalRequestCount()
    XCTAssertEqual(requestCount, 0)
  }

  func testSaveFailurePublishesErrorMessage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 784, name: "保存失败", type: "电影", tmdbid: 123463),
      isNewSubscription: false,
      apiService: service
    )

    let didSave = await viewModel.save()

    XCTAssertFalse(didSave)
    XCTAssertFalse(viewModel.isSaved)
    XCTAssertEqual(viewModel.errorMessage, "暂时无法保存订阅，请稍后重试。")
  }

  func testSaveWithoutResolvedBackendVersionPromptsRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    // 设置请求失败/超时：版本未解析时不能猜 v2 全量替换或 v3 稀疏变更。
    service.settingsForTesting = nil

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 785, name: "版本未知", type: "电影", tmdbid: 123464),
      isNewSubscription: false,
      apiService: service
    )

    let didSave = await viewModel.save()

    XCTAssertFalse(didSave)
    XCTAssertFalse(viewModel.isSaved)
    XCTAssertEqual(viewModel.errorMessage, "无法确认 MoviePilot 版本，这次操作没有执行。请检查服务器版本和网络连接。")
    let putCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe")
    XCTAssertEqual(putCount, 0)
  }

  func testSaveBusinessFailurePublishesBackendMessage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT",
      path: "/api/v1/subscribe",
      json: #"{"success":false,"message":"订阅参数冲突"}"#
    )
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 779, name: "保存业务失败", type: "电影", tmdbid: 123458),
      apiService: service
    )

    let didSave = await viewModel.save()
    XCTAssertFalse(didSave)
    XCTAssertFalse(viewModel.isSaved)
    XCTAssertEqual(viewModel.errorMessage, "订阅参数冲突")
  }

  func testLoadDataFailurePublishesErrorMessage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer {
      snapshot.restore(to: service)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/site/rss")
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 785, name: "配置失败", type: "电影", tmdbid: 123464),
      isNewSubscription: false,
      apiService: service
    )

    await viewModel.loadData()

    XCTAssertEqual(viewModel.loadErrorMessage, "订阅设置没有加载完整，请重试。")
    XCTAssertTrue(viewModel.canRetryLoad)
  }

  func testSavedSubscriptionIsNotRolledBackWhenResumeReturnsFalse() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let viewModel = await prepareNewSubscription(
      id: 786,
      name: "启用失败",
      tmdbID: 123465,
      apiService: service
    )
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT",
      path: "/api/v1/subscribe/status/786",
      json: #"{"success":false}"#
    )

    let didSave = await viewModel.save()
    XCTAssertTrue(didSave)
    XCTAssertTrue(viewModel.isSaved)
    XCTAssertEqual(
      viewModel.errorMessage,
      "订阅已保存，但暂时未能启用。你可以稍后在订阅页面重试。"
    )
    let searchRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/search/786")
    XCTAssertEqual(searchRequestCount, 0)

    await viewModel.cancel()

    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/786")
    XCTAssertEqual(deleteRequestCount, 0)
  }

  func testSavedSubscriptionIsNotRolledBackWhenSearchThrows() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    defer {
      snapshot.restore(to: service)
      restoreUserDefaultsValue(originalValue, forKey: autoSearchKey)
    }

    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    service.accountData.setBool(true, for: .autoSearchNewSubscriptions)

    let notifications = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    let viewModel = await prepareNewSubscription(
      id: 787,
      name: "搜索失败",
      tmdbID: 123466,
      apiService: service
    )
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe/search/787")

    let didSave = await viewModel.save()
    XCTAssertTrue(didSave)
    XCTAssertTrue(viewModel.isSaved)
    XCTAssertEqual(
      viewModel.errorMessage,
      "订阅已保存，但没有开始搜索。你可以稍后手动搜索。"
    )
    XCTAssertEqual(notifications.count(), 1)

    await viewModel.cancel()

    let deleteRequestCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "DELETE", path: "/api/v1/subscribe/787")
    XCTAssertEqual(deleteRequestCount, 0)
  }

  // MARK: - 保存后重试、出错后重新加载

  /// 准备一条已建好、已暂停的新订阅，并打开自动搜索。
  private func prepareRetryCase(
    id: Int, name: String, tmdbID: Int, expectsRedirect: Bool = false,
    features: [String: Bool] = [:]
  ) async -> (SubscribeSheetViewModel, APIService, () -> Void) {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    let service = APIService.isolatedTestingInstance { configuration in
      // URLProtocol 拒绝跟随后仍要等到资源超时，仅缩短模拟跳转的用例。
      if expectsRedirect { configuration.timeoutIntervalForResource = 1 }
      return APIService.testingManager(configuration: configuration).current
    }
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    let originalValue = UserDefaults.standard.object(forKey: autoSearchKey)
    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service, features: features)
    service.accountData.setBool(true, for: .autoSearchNewSubscriptions)
    let viewModel = await prepareNewSubscription(
      id: id, name: name, tmdbID: tmdbID, apiService: service)
    let cleanup = {
      snapshot.restore(to: service)
      self.restoreUserDefaultsValue(originalValue, forKey: self.autoSearchKey)
      APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self)
    }
    return (viewModel, service, cleanup)
  }

  func testInvalidCreationReceiptRequiresCheckingListWithoutPausingDeletingOrResending() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    for body in [#"{"success":true}"#, #"{"success":true,"data":{"id":0}}"#,
      #"{"success":true,"data":{"id":-1}}"#, #"{"data":{"id":800}}"#, "{"] {
      await stub.reset()
      await stub.respond(method: "GET", path: "/api/v1/subscribe", json: "[]")
      await stub.respond(method: "GET", path: "/api/v1/subscribe/media/123480", json: "{}")
      for path in ["/api/v1/subscribe", "/api/v1/subscribe/"] {
        await stub.respond(method: "POST", path: path, json: body)
      }
      let model = SubscribeSheetViewModel(
        subscribe: Subscribe(name: "创建待核对", type: "电影", tmdbid: 123480),
        isNewSubscription: true, apiService: service)
      let updates = NotificationCounter()
      let observer = NotificationCenter.default.addObserver(
        forName: .subscriptionDidUpdate, object: nil, queue: nil
      ) { _ in updates.increment() }
      defer { NotificationCenter.default.removeObserver(observer) }
      let loaded = await model.loadData()
      XCTAssertFalse(loaded, body)
      XCTAssertEqual(model.loadErrorMessage, APIError.unconfirmedWriteText, body)
      XCTAssertTrue(model.mustClose)
      await model.cancel()
      XCTAssertEqual(updates.count(), 1)
      for method in ["POST", "PUT", "DELETE"] {
        let count = await stub.requestCount(method: method)
        XCTAssertEqual(count, method == "POST" ? 1 : 0, method)
      }
      await stub.respond(method: "GET", path: "/api/v1/subscribe", json: #"[{"id":800,"name":"创建待核对"}]"#)
      let list = try await service.fetchSubscriptions()
      XCTAssertEqual(list.first?.id, 800)
    }
  }

  func testUnconfirmedCreationInvalidatesSubscriptionCacheAndNotifiesWithoutDeleting() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    await stub.respond(method: "GET", path: "/api/v1/subscribe/media/123480", json: "{}")
    await stub.redirectCreate()
    let model = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "创建待核对", type: "电影", tmdbid: 123480),
      isNewSubscription: true, apiService: service)
    let updates = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate, object: nil, queue: nil
    ) { _ in updates.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }
    let loaded = await model.loadData()
    XCTAssertFalse(loaded)
    XCTAssertTrue(try XCTUnwrap(model.loadErrorMessage).contains("操作可能已经生效"))
    XCTAssertEqual(updates.count(), 1)
    await model.cancel()
    let deletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(deletes, 0)
    await stub.respond(method: "GET", path: "/api/v1/subscribe", json: #"[{"id":800,"name":"创建待核对"}]"#)
    let list = try await service.fetchSubscriptions()
    XCTAssertEqual(list.first?.id, 800)
  }

  func testUnconfirmedSubscriptionActionsRefreshListWithoutReplayingWrites() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let model = SubscriptionsViewModel(apiService: service)
    let stub = SubscribeSheetURLProtocol.stub
    let path = "/api/v1/subscribe"
    for (action, method, suffix, initial, expected) in [
      ("暂停", "PUT", "/status/782", "R", "S"), ("恢复", "PUT", "/status/782", "S", "R"),
      ("重置", "POST", "/reset/782", "R", "S"), ("搜索", "POST", "/search/782", "S", "R"),
      ("取消", "DELETE", "/782", "R", ""),
    ] {
      await stub.reset()
      await stub.respond(method: "GET", path: path, json: #"[{"id":782,"type":"电影","state":"\#(initial)"}]"#)
      await model.loadData()
      let item = try XCTUnwrap(model.movieSubscriptions.first)
      XCTAssertEqual(item.state, initial)
      let updated = expected.isEmpty ? "[]" : #"[{"id":782,"type":"电影","state":"\#(expected)"}]"#
      await stub.respond(method: "GET", path: path, json: updated)
      await stub.redirectWrite(method: method, path: path + suffix)
      let updates = SubscribeSheetNotificationCounter()
      let observer = NotificationCenter.default.addObserver(forName: .subscriptionDidUpdate, object: nil, queue: nil) {
        _ in updates.increment()
      }
      defer { NotificationCenter.default.removeObserver(observer) }

      do {
        switch action {
        case "取消": _ = try await model.deleteSubscribe(subscribe: item)
        case "搜索": _ = try await model.searchSubscribe(subscribe: item)
        case "重置": _ = try await model.resetSubscribe(subscribe: item)
        default: _ = try await model.toggleSubscribeStatus(subscribe: item)
        }
        XCTFail("不能把 \(action) 的 303 当作成功")
      } catch APIError.untrustedRedirect {
        XCTAssertEqual(updates.count(), 1, action)
      }
      try await waitUntil("核对\(action)后的列表") {
        expected.isEmpty ? model.movieSubscriptions.isEmpty : model.movieSubscriptions.first?.state == expected
      }
      let refreshed = try await service.fetchSubscriptions()
      XCTAssertEqual(refreshed.first?.state, expected.isEmpty ? nil : expected)
      let writes = await stub.requestCount(method: method, path: path + suffix)
      let total = await stub.totalRequestCount()
      XCTAssertEqual(writes, 1, action)
      XCTAssertEqual(total, 3, "初始列表、一次\(action)和一次只读核对")
    }
  }

  func testUnconfirmedDeleteAfterAccountSwitchCannotRefreshNewAccount() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let path = "/api/v1/subscribe/782"
    await stub.redirectWrite(method: "DELETE", path: path)
    await stub.suspend(path: path)
    let updates = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(forName: .subscriptionDidUpdate, object: nil, queue: nil) {
      _ in updates.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let oldRequest = Task { try await service.deleteSubscription(id: 782) }
    try await waitUntil("原账号删除请求发出") {
      await stub.requestCount(method: "DELETE", path: path) == 1
    }
    let next = subscriberToken(userID: 2, accessToken: "account-b")
    service.replaceSessionForTesting(baseURL: service.baseURL, token: next.access_token, currentUser: next)
    await stub.release(path: path)
    do {
      _ = try await oldRequest.value
      XCTFail("旧会话结果必须被取消")
    } catch is CancellationError {}
    XCTAssertEqual(updates.count(), 0)
  }

  func testUnconfirmedPostSaveActionsPublishOnlyOneRefresh() async throws {
    for (method, action) in [("PUT", "status"), ("POST", "search")] {
      let (model, _, cleanup) = await prepareRetryCase(id: 798, name: "保存后核对", tmdbID: 123478)
      defer { cleanup() }
      let stub = SubscribeSheetURLProtocol.stub
      await stub.reset()
      let path = "/api/v1/subscribe/\(action)/798"
      await stub.redirectWrite(method: method, path: path)
      let updates = SubscribeSheetNotificationCounter()
      let observer = NotificationCenter.default.addObserver(forName: .subscriptionDidUpdate, object: nil, queue: nil) {
        _ in updates.increment()
      }
      defer { NotificationCenter.default.removeObserver(observer) }
      let saved = await model.save()
      XCTAssertTrue(saved)
      XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("操作可能已经生效"))
      if action == "search" {
        XCTAssertTrue(model.mustClose)
        let repeated = await model.save()
        XCTAssertFalse(repeated)
      }
      XCTAssertEqual(updates.count(), 1, action)
      let writes = await stub.requestCount(method: method, path: path)
      XCTAssertEqual(writes, 1, action)
    }
  }

  func testUnconfirmedEditRefreshesExistingSubscriptionWithoutReplayingSave() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance { configuration in
      configuration.timeoutIntervalForResource = 1
      return APIService.testingManager(configuration: configuration).current
    }
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    let stub = SubscribeSheetURLProtocol.stub
    for savedBefore in [false, true] {
      await stub.reset()
      let model = SubscribeSheetViewModel(
        subscribe: Subscribe(id: 782, name: "已有订阅", type: "电影", tmdbid: 123461), apiService: service)
      if savedBefore {
        model.subscribe.resolution = "1080p"
        let saved = await model.save()
        XCTAssertTrue(saved)
        await stub.reset()
      }

      await stub.respond(method: "GET", path: "/api/v1/subscribe", json: #"[{"id":782,"resolution":"1080p"}]"#)
      let before = try await service.fetchSubscriptions(forceRefresh: true)
      XCTAssertEqual(before.first?.resolution, "1080p")
      let updates = SubscribeSheetNotificationCounter()
      let observer = NotificationCenter.default.addObserver(
        forName: .subscriptionDidUpdate, object: nil, queue: nil
      ) { _ in updates.increment() }
      defer { NotificationCenter.default.removeObserver(observer) }
      await stub.redirectSave()
      model.subscribe.resolution = "4K"
      let saved = await model.save()
      XCTAssertFalse(saved)
      XCTAssertFalse(model.didWriteInLastSave)
      XCTAssertEqual(model.isSaved, savedBefore)
      XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("操作可能已经生效"))
      XCTAssertEqual(updates.count(), 1)

      await stub.respond(method: "GET", path: "/api/v1/subscribe", json: #"[{"id":782,"resolution":"4K"}]"#)
      let after = try await service.fetchSubscriptions()
      XCTAssertEqual(after.first?.resolution, "4K")
      await model.cancel()
      let requestCount = await stub.totalRequestCount()
      XCTAssertEqual(requestCount, 3, "两次查询和一次保存，不重发、不搜索、不删除")
    }
  }

  func testLateCreationReceiptRechecksTargetBeforePauseOrRollback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let stub = SubscribeSheetURLProtocol.stub
    let path = "/api/v1/subscribe"
    let pause = path + "/status/833"
    let record = path + "/833"
    for stage in ["准备", "关闭", "创建者变化", "暂停中", "未变"] {
      let service = APIService.isolatedTestingInstance()
      service.baseURLForTesting = "http://subscribe-sheet-tests.local"
      configureSubscriber(service)
      let row = #"{"id":833,"name":"新订阅","type":"电影","tmdbid":8331,"state":"S","date":"first","username":"subscribe-sheet"}"#
      await stubCreate(tmdbID: 8331, existingList: "[]", returnedID: 833, readBack: row)
      let held = stage == "暂停中" ? pause : path
      let method = stage == "暂停中" ? "PUT" : "POST"
      await stub.suspend(method: method, path: held)
      let editor = SubscribeSheetViewModel(
        subscribe: Subscribe(name: "新订阅", type: "电影", tmdbid: 8331),
        isNewSubscription: true, apiService: service)
      let loading = Task { await editor.loadData() }
      try await waitUntil("订阅请求已发出") { await stub.requestCount(method: method, path: held) == 1 }
      if stage == "关闭" { await editor.cancel() }
      let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
      service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
      if stage != "未变" {
        let changed = switch stage {
        case "暂停中": row.replacingOccurrences(of: "first", with: "second")
        case "创建者变化": row.replacingOccurrences(of: "subscribe-sheet", with: "another")
        default: row.replacingOccurrences(of: "8331", with: "8332")
        }
        await stub.respond(method: "GET", path: record, json: changed)
      }
      await stub.release(path: held)
      let loaded = await loading.value
      XCTAssertEqual(loaded, stage == "未变", stage)
      await editor.filterGroupTask?.value
      await editor.cancel()
      let posts = await postCount()
      let pauses = await stub.requestCount(method: "PUT", path: pause)
      let deletes = await stub.requestCount(method: "DELETE", path: record)
      XCTAssertEqual(posts, 1, stage)
      XCTAssertEqual(pauses, stage == "暂停中" || stage == "未变" ? 1 : 0, stage)
      XCTAssertEqual(deletes, stage == "未变" ? 1 : 0, stage)
    }
  }

  func testLateEditReceiptCannotAuthorizeSearchOrAnotherSaveAgainstReusedID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let row = Subscribe(id: 831, name: "原电影", type: "电影", date: "first", tmdbid: 8311)
    let editor = SubscribeSheetViewModel(subscribe: row, apiService: service)
    editor.subscribe.include = "2160p"
    let path = "/api/v1/subscribe"
    let record = path + "/831"
    await stub.suspend(method: "PUT", path: path)
    let save = Task { await editor.save() }
    try await waitUntil("保存请求已发送") { await stub.requestCount(method: "PUT", path: path) == 1 }
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    await stub.respond(method: "GET", path: record,
      json: #"{"id":831,"name":"原电影","type":"电影","date":"second","tmdbid":8311}"#)
    await stub.release(path: path)
    let saved = await save.value
    XCTAssertTrue(saved)
    XCTAssertTrue(editor.isSaved)
    XCTAssertTrue(editor.errorMessage?.contains("已保存") == true)
    editor.subscribe.include = "1080p"
    let changed = await editor.save()
    XCTAssertFalse(changed)
    let writes = await stub.requestCount(method: "PUT", path: path)
    let searches = await stub.requestCount(method: "POST", path: path + "/search/831")
    let reads = await stub.requestCount(method: "GET", path: record)
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(searches, 0)
    XCTAssertEqual(reads, 2)
  }

  func testSuccessfulReceiptAcrossRenewalRechecksBeforeActivationAndSearch() async throws {
    for stage in ["保存后变更", "启用后变更", "保存后未变", "已启用且关闭自动搜索"] {
      let (editor, service, cleanup) = await prepareRetryCase(id: 832, name: "保存", tmdbID: 8321)
      defer { cleanup() }
      let stub = SubscribeSheetURLProtocol.stub
      await stub.reset()
      let path = "/api/v1/subscribe"
      let activation = path + "/status/832"
      let alreadyActivated = stage == "启用后变更"
      let skipSearch = stage == "已启用且关闭自动搜索"
      if skipSearch { service.accountData.setBool(false, for: .autoSearchNewSubscriptions) }
      let matches = stage == "保存后未变" || skipSearch
      let held = alreadyActivated ? activation : path
      await stub.suspend(method: "PUT", path: held)
      let save = Task { await editor.save() }
      try await waitUntil("等待写入") { await stub.requestCount(method: "PUT", path: held) == 1 }
      let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
      service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
      let record = path + "/832"
      let state = alreadyActivated || skipSearch ? "R" : "S"
      await stub.respond(method: "GET", path: record,
        json: #"{"id":832,"type":"电影","tmdbid":\#(matches ? 8321 : 8322),"state":"\#(state)"}"#)
      await stub.release(path: held)
      let saved = await save.value
      XCTAssertTrue(saved, stage)
      XCTAssertTrue(editor.isSaved, stage)
      XCTAssertEqual(editor.errorMessage == nil, matches, stage)
      let writes = await stub.requestCount(method: "PUT", path: path)
      let reads = await stub.requestCount(method: "GET", path: record)
      let activations = await stub.requestCount(method: "PUT", path: activation)
      let searches = await stub.requestCount(method: "POST", path: path + "/search/832")
      XCTAssertEqual(writes, 1, stage)
      XCTAssertEqual(reads, 1, stage)
      XCTAssertEqual(activations, (alreadyActivated || matches) && !skipSearch ? 1 : 0, stage)
      XCTAssertEqual(searches, matches && !skipSearch ? 1 : 0, stage)
    }
  }

  func testRenewalWhileSaveIsInFlightDoesNotReclaimOrDeleteNewSubscription() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 806, name: "换票中保存", tmdbID: 8061)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    let path = "/api/v1/subscribe"
    let owner = service.sessionScope
    await stub.suspend(method: "PUT", path: path)
    let save = Task { await editor.save() }
    try await waitUntil("保存请求已发送") { await stub.requestCount(method: "PUT", path: path) == 1 }
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    await stub.interrupt(path: path)
    let saved = await save.value
    XCTAssertFalse(saved)
    XCTAssertTrue(service.sessionScope === owner)
    let beforeDismiss = await stub.totalRequestCount()
    await editor.cancel()
    let afterDismiss = await stub.totalRequestCount()
    let deletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(afterDismiss, beforeDismiss)
    XCTAssertEqual(deletes, 0)
  }

  func testUnconfirmedSavePreservesNewSubscriptionOnDismiss() async throws {
    let (model, _, cleanup) = await prepareRetryCase(id: 798, name: "保存待核对", tmdbID: 123478, expectsRedirect: true)
    defer { cleanup() }
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.redirectSave()
    let updates = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate, object: nil, queue: nil
    ) { _ in updates.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }

    let result = await model.save()
    XCTAssertFalse(result)
    XCTAssertFalse(model.isSaved)
    XCTAssertFalse(model.didWriteInLastSave)
    XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("操作可能已经生效"))
    XCTAssertEqual(updates.count(), 1, "订阅列表要重新核对服务器上的记录")
    await model.cancel(wasSavingOnDismiss: model.isSaving)

    let deletes = await SubscribeSheetURLProtocol.stub.requestCount(method: "DELETE")
    let count = await SubscribeSheetURLProtocol.stub.totalRequestCount()
    XCTAssertEqual(deletes, 0, "用户退出核对保存结果时不能回滚")
    XCTAssertEqual(count, 1, "只提交保存，不自动启用、搜索或删除")
  }

  func testRejectedSaveStillRollsBackNewSubscriptionOnDismiss() async throws {
    let (model, _, cleanup) = await prepareRetryCase(id: 798, name: "保存被拒绝", tmdbID: 123478)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    await stub.fail(method: "PUT", path: "/api/v1/subscribe", status: 429)
    let saved = await model.save()
    XCTAssertFalse(saved)
    XCTAssertEqual(model.errorMessage, "请求过于频繁，这次操作没有执行，请稍后再试")
    await model.cancel()
    let deletes = await stub.requestCount(method: "DELETE", path: "/api/v1/subscribe/798")
    XCTAssertEqual(deletes, 1)
  }

  func testMissingSaveReceiptDoesNotRollBackNewSubscription() async throws {
    for status in [-1, 504, 200] {
      let (model, _, cleanup) = await prepareRetryCase(id: 798, name: "保存待核对", tmdbID: 123478)
      defer { cleanup() }
      let stub = SubscribeSheetURLProtocol.stub
      await stub.reset()
      await stub.fail(method: "PUT", path: "/api/v1/subscribe", status: status)
      let updates = SubscribeSheetNotificationCounter()
      let observer = NotificationCenter.default.addObserver(forName: .subscriptionDidUpdate, object: nil, queue: nil) {
        _ in updates.increment()
      }
      defer { NotificationCenter.default.removeObserver(observer) }

      let saved = await model.save()
      XCTAssertFalse(saved)
      XCTAssertFalse(model.isSaved)
      XCTAssertEqual(model.errorMessage, APIError.unconfirmedWriteText)
      await model.cancel()
      let saves = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
      let total = await stub.totalRequestCount()
      XCTAssertEqual(saves, 1)
      XCTAssertEqual(total, 1, "不能启用、搜索或回滚")
      XCTAssertEqual(updates.count(), 1)
    }
  }

  func testMissingSearchReceiptPreventsSecondSubmission() async throws {
    for status in [504, 200] {
      let (model, _, cleanup) = await prepareRetryCase(id: 791, name: "搜索待核对", tmdbID: 123470)
      defer { cleanup() }
      let stub = SubscribeSheetURLProtocol.stub
      await stub.reset()
      let path = "/api/v1/subscribe/search/791"
      await stub.fail(method: "POST", path: path, status: status)
      let updates = SubscribeSheetNotificationCounter()
      let observer = NotificationCenter.default.addObserver(forName: .subscriptionDidUpdate, object: nil, queue: nil) {
        _ in updates.increment()
      }
      defer { NotificationCenter.default.removeObserver(observer) }

      let saved = await model.save()
      XCTAssertTrue(saved)
      XCTAssertTrue(model.isSaved)
      XCTAssertTrue(model.mustClose)
      XCTAssertEqual(model.errorMessage, "订阅已保存。搜索时" + APIError.unconfirmedWriteText)
      let retried = await model.save()
      XCTAssertFalse(retried)
      let submissions = await stub.requestCount(method: "POST", path: path)
      XCTAssertEqual(submissions, 1)
      XCTAssertEqual(updates.count(), 1)
    }
  }

  func testConfirmedRetryAfterRedirectResumesNewSubscription() async throws {
    let (model, _, cleanup) = await prepareRetryCase(id: 799, name: "再次保存", tmdbID: 123479, expectsRedirect: true)
    defer { cleanup() }
    await SubscribeSheetURLProtocol.stub.redirectSave()
    let first = await model.save()
    XCTAssertFalse(first)
    await SubscribeSheetURLProtocol.stub.reset()
    let second = await model.save()
    XCTAssertTrue(second)
    XCTAssertTrue(model.isSaved)
    XCTAssertNil(model.errorMessage)
    let resumes = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/799")
    XCTAssertEqual(resumes, 1, "不能因跳转丢掉新建凭据，导致重试保存成功后订阅仍处于暂停状态")
  }

  func testRetryAfterSearchFailureOnlyRepeatsSearch() async throws {
    let (viewModel, service, cleanup) = await prepareRetryCase(id: 791, name: "搜索重试", tmdbID: 123470)
    defer { cleanup() }
    let menu = SubscriptionHandler(apiService: service)
    let media = MediaInfo(tmdb_id: 123470, type: "电影")
    let onSave: (Subscribe) -> Void = { menu.updatePreloadedSubscription(afterSaving: $0) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe/search/791")
    let firstSave = await viewModel.save(onSave: onSave)
    XCTAssertTrue(firstSave)
    XCTAssertTrue(viewModel.didWriteInLastSave)
    XCTAssertEqual(viewModel.errorMessage, "订阅已保存，但没有开始搜索。你可以稍后手动搜索。")

    // 再按「重试」：已经保存、启用过，只补做搜索。
    XCTAssertTrue(menu.isSubscribedForMenu(media))
    await SubscribeSheetURLProtocol.stub.reset()
    let retried = await viewModel.save(onSave: onSave)
    XCTAssertTrue(retried)
    XCTAssertTrue(menu.isSubscribedForMenu(media))
    XCTAssertNil(service.mediaPreloader.peekTask(for: media))
    XCTAssertFalse(viewModel.didWriteInLastSave)
    XCTAssertNil(viewModel.errorMessage)
    let saveCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe")
    let resumeCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/791")
    let searchCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "POST", path: "/api/v1/subscribe/search/791")
    XCTAssertEqual(saveCount, 0)
    XCTAssertEqual(resumeCount, 0)
    XCTAssertEqual(searchCount, 1)
  }

  func testNewSubscriptionRenewalDuringSearchKeepsSheetAndRestoresMenu() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(
      id: 814, name: "正在搜索", tmdbID: 8141,
      features: ["discovery.explore": false, "subscribe.movie": false])
    defer { cleanup() }
    XCTAssertFalse(service.accessPolicy.canViewDetails)
    XCTAssertFalse(service.accessPolicy.canViewMovieSubscriptions)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let source = Subscribe(name: "正在搜索", type: "电影", doubanid: "88141")
    let menu = SubscriptionHandler(apiService: service)
    var callbacks = 0
    let onSave: (Subscribe) -> Void = { saved in
      callbacks += 1
      menu.updatePreloadedSubscription(afterSaving: saved, requested: source)
    }
    let record = "/api/v1/subscribe/814"
    await stub.respond(method: "GET", path: record,
      json: #"{"id":814,"type":"电影","tmdbid":8141,"state":"R","last_update":"今天"}"#)
    let save = try await renewDuringSearch(editor, service: service, id: 814, onSave: onSave)
    let saved = await save.value
    XCTAssertTrue(saved)
    XCTAssertTrue(editor.isSaved)
    XCTAssertTrue(editor.errorMessage?.contains("无法确认搜索是否已提交") == true)
    XCTAssertTrue(editor.errorMessage?.contains("请联系管理员核对") == true)
    XCTAssertTrue(editor.mustClose)
    XCTAssertEqual(callbacks, 1)
    XCTAssertTrue(menu.isSubscribedForMenu(source.navigationMediaInfo()))
    XCTAssertTrue(menu.isSubscribedForMenu(MediaInfo(tmdb_id: 8141, type: "电影")))
    let activations = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe/status/814")
    XCTAssertEqual(activations, 1)
    await assertNoSearchReplay(editor, id: 814)
  }

  func testNewSubscriptionRenewalRefreshesPreloadedSourceWithoutMatchingOtherTypes() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 816, name: "原来源", tmdbID: 8161)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let source = Subscribe(name: "原来源", type: "电影", doubanid: "88161")
    let card = MediaInfo(douban_id: "88161", type: "电影")
    let otherCards = [
      MediaInfo(tmdb_id: 8161, type: "电视剧"), MediaInfo(tmdb_id: 8161),
      MediaInfo(douban_id: "88161", type: "电影", season: 2),
    ]
    let menu = SubscriptionHandler(apiService: service)
    for item in [card] + otherCards {
      service.mediaPreloader.preload(for: item, startImmediately: false).isSubscribed = false
    }
    let guess = service.mediaPreloader.preload(
      for: MediaInfo(douban_id: "99161", type: "电影"), startImmediately: false)
    guess.tmdbId = 8161
    guess.isSubscribed = false
    await stub.respond(method: "GET", path: "/api/v1/subscribe/816",
      json: #"{"id":816,"type":"电影","tmdbid":8161,"state":"R"}"#)
    let save = try await renewDuringSearch(editor, service: service, id: 816) { saved in
      menu.updatePreloadedSubscription(afterSaving: saved, requested: source)
    }
    _ = await save.value
    XCTAssertTrue(editor.mustClose)
    XCTAssertTrue(menu.isSubscribedForMenu(card))
    XCTAssertTrue(menu.isSubscribedForMenu(MediaInfo(tmdb_id: 8161, type: "电影")))
    for other in otherCards {
      XCTAssertEqual(service.mediaPreloader.peekTask(for: other)?.isSubscribed, false)
    }
    XCTAssertEqual(guess.isSubscribed, false, "名称识别猜到的同号电影不能标为已订阅")
    await assertNoSearchReplay(editor, id: 816)
  }

  func testEditedSubscriptionRenewalDuringSearchRestoresMenuWithoutCallback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let item = Subscribe(id: 815, name: "暂停中", type: "电影", state: "S", tmdbid: 8151)
    let menu = SubscriptionHandler(apiService: service)
    let source = Subscribe(name: item.name, type: "电影", doubanid: "88151")
    menu.updatePreloadedSubscription(afterSaving: item, requested: source)
    // 列表卡片可能只带旧式 ID，已有的预载结果优先于菜单记录。
    let cards = [MediaInfo(tmdb_id: 8151, type: "电影"), MediaInfo(douban_id: "88151", type: "电影")]
    let unrelated = MediaInfo(tmdb_id: 8151, type: "电视剧")
    for card in cards + [unrelated] {
      service.mediaPreloader.preload(for: card, startImmediately: false).isSubscribed = false
    }
    let editor = SubscribeSheetViewModel(subscribe: item, apiService: service)
    await editor.loadData()
    await editor.filterGroupTask?.value
    editor.subscribe.include = "2160p"
    await stub.respond(method: "GET", path: "/api/v1/subscribe/815",
      json: #"{"id":815,"type":"电影","tmdbid":8151,"state":"S","include":"2160p"}"#)
    // 从订阅列表打开编辑面板时没有 onSave。暂停状态也不能据此推断搜索是否提交。
    let save = try await renewDuringSearch(editor, service: service, id: 815)
    let saved = await save.value
    XCTAssertTrue(saved)
    XCTAssertTrue(editor.isSaved)
    XCTAssertTrue(editor.errorMessage?.contains("无法确认搜索是否已提交") == true)
    XCTAssertTrue(editor.errorMessage?.contains("请到订阅列表核对") == true)
    XCTAssertTrue(editor.mustClose)
    XCTAssertTrue(menu.isSubscribedForMenu(item.navigationMediaInfo()))
    XCTAssertTrue(menu.isSubscribedForMenu(source.navigationMediaInfo()))
    for card in cards { XCTAssertTrue(menu.isSubscribedForMenu(card)) }
    XCTAssertEqual(service.mediaPreloader.peekTask(for: unrelated)?.isSubscribed, false)
    let activations = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe/status/815")
    XCTAssertEqual(activations, 0)
    await assertNoSearchReplay(editor, id: 815)
  }

  func testRenewalDuringSearchDoesNotRestoreUnverifiedOrReassignedRecord() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 818, name: "核对目标", tmdbID: 8181)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let menu = SubscriptionHandler(apiService: service)
    await stub.respond(method: "GET", path: "/api/v1/subscribe/818",
      json: #"{"id":818,"type":"电影","tmdbid":8181,"username":"other","state":"R"}"#)
    let save = try await renewDuringSearch(editor, service: service, id: 818) { _ in
      XCTFail("变更归属的记录不能交给原订阅回调")
    }
    _ = await save.value
    XCTAssertTrue(editor.mustClose)
    XCTAssertNotNil(editor.errorMessage)
    XCTAssertFalse(menu.isSubscribedForMenu(MediaInfo(tmdb_id: 8181, type: "电影")))
    await assertNoSearchReplay(editor, id: 818)
  }

  func testClosingDuringSearchVerificationDoesNotAnnounceSuccessOrRollBack() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 820, name: "关闭面板", tmdbID: 8201)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let record = "/api/v1/subscribe/820"
    await stub.respond(method: "GET", path: record, json: "{}")
    await stub.suspend(method: "GET", path: record)
    let successes = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionSaveDidComplete, object: nil, queue: nil
    ) { _ in successes.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }
    let save = try await renewDuringSearch(editor, service: service, id: 820) { _ in
      XCTFail("未能核实订阅时不能恢复菜单")
    }
    try await waitUntil("等待核对请求返回前就能关闭面板") {
      await stub.requestCount(method: "GET", path: record) == 1
    }
    XCTAssertTrue(editor.mustClose)
    XCTAssertNotNil(editor.errorMessage)
    await editor.cancel(wasSavingOnDismiss: editor.isSaving)
    await stub.release(path: record)
    _ = await save.value
    XCTAssertEqual(successes.count(), 0)
    XCTAssertTrue(service.sessionScope.confirmedMenuSubscriptions.isEmpty)
    await assertNoSearchReplay(editor, id: 820)
  }

  func testSwitchAccountDuringSearchRecoveryDropsLateRecord() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 819, name: "切换账号", tmdbID: 8191)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let record = "/api/v1/subscribe/819"
    await stub.respond(method: "GET", path: record,
      json: #"{"id":819,"type":"电影","tmdbid":8191,"state":"R"}"#)
    await stub.suspend(method: "GET", path: record)
    let updates = SubscribeSheetNotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .subscriptionDidUpdate, object: nil, queue: nil
    ) { _ in updates.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }
    let save = try await renewDuringSearch(editor, service: service, id: 819) { _ in
      XCTFail("不能在切换账号后回写旧订阅")
    }
    try await waitUntil("正在核对已保存的订阅") {
      await stub.requestCount(method: "GET", path: record) == 1
    }
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "other", currentUser: subscriberToken(userID: 35, accessToken: "other"))
    let menu = SubscriptionHandler(apiService: service)
    await stub.release(path: record)
    _ = await save.value
    XCTAssertEqual(updates.count(), 0)
    XCTAssertFalse(menu.isSubscribedForMenu(MediaInfo(tmdb_id: 8191, type: "电影")))
    await assertNoSearchReplay(editor, id: 819)
  }

  private func renewDuringSearch(
    _ editor: SubscribeSheetViewModel, service: APIService, id: Int,
    onSave: ((Subscribe) -> Void)? = nil
  ) async throws -> Task<Bool, Never> {
    let stub = SubscribeSheetURLProtocol.stub
    let search = "/api/v1/subscribe/search/\(id)"
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("renewed"))
    await stub.suspend(method: "POST", path: search)
    let save = Task { await editor.save(onSave: onSave) }
    try await waitUntil("保存后已提交搜索请求") {
      await stub.requestCount(method: "POST", path: search) == 1
    }
    XCTAssertTrue(editor.isSaved)
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "renewed", currentUser: renewed)
    await stub.interrupt(path: search)
    return save
  }

  private func assertNoSearchReplay(_ editor: SubscribeSheetViewModel, id: Int) async {
    let repeated = await editor.save()
    XCTAssertFalse(repeated)
    await editor.cancel()
    let stub = SubscribeSheetURLProtocol.stub
    let lookups = await stub.requestCount(method: "GET", path: "/api/v1/subscribe/\(id)")
    let saves = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
    let submissions = await stub.requestCount(method: "POST", path: "/api/v1/subscribe/search/\(id)")
    let deletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(lookups, 1)
    XCTAssertEqual(saves, 1)
    XCTAssertEqual(submissions, 1)
    XCTAssertEqual(deletes, 0)
  }

  func testSearchOnlyRetryAfterRenewalVerifiesRunningRecordAndKeepsBothMenuAliases() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 813, name: "换票后搜索", tmdbID: 8131)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let menu = SubscriptionHandler(apiService: service)
    let movie = MediaInfo(tmdb_id: 8131, type: "电影")
    let source = Subscribe(name: "换票后搜索", type: "电影", doubanid: "88131")
    let onSave: (Subscribe) -> Void = { menu.updatePreloadedSubscription(afterSaving: $0, requested: source) }
    let search = "/api/v1/subscribe/search/813"
    await stub.fail(path: search)
    _ = await editor.save(onSave: onSave)
    XCTAssertTrue(editor.errorMessage?.contains("搜索") == true)
    XCTAssertTrue(menu.isSubscribedForMenu(movie))
    XCTAssertTrue(menu.isSubscribedForMenu(source.navigationMediaInfo()))
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    XCTAssertTrue(menu.isSubscribedForMenu(movie))
    let record = "/api/v1/subscribe/813"
    await stub.reset()
    for state in ["S", "R"] {
      await stub.respond(method: "GET", path: record,
        json: #"{"id":813,"type":"电影","tmdbid":8131,"state":"\#(state)"}"#)
      let result = await editor.save(onSave: onSave)
      let running = state == "R"
      XCTAssertEqual(result, running)
      // 暂停的订阅也仍然存在，菜单状态继续显示，只有运行中的记录允许补搜。
      XCTAssertTrue(menu.isSubscribedForMenu(movie))
      XCTAssertTrue(menu.isSubscribedForMenu(source.navigationMediaInfo()))
      let searches = await stub.requestCount(method: "POST", path: search)
      XCTAssertEqual(searches, running ? 1 : 0)
    }
    let writes = await stub.requestCount(method: "PUT")
    XCTAssertEqual(writes, 0, "不能擅自重启已被其他设备暂停的订阅")
  }

  func testRenewalDuringActivationKeepsRetryAndAcceptsServerDerivedFields() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 807, name: "补启用", tmdbID: 8071)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    editor.mediaCategoryText = "电影/动作"
    let activate = "/api/v1/subscribe/status/807"
    await stub.suspend(method: "PUT", path: activate)
    let save = Task { await editor.save() }
    try await waitUntil("已保存，正在启用") { await stub.requestCount(method: "PUT", path: activate) == 1 }
    XCTAssertTrue(editor.isSaved)
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    await stub.interrupt(path: activate)
    let persisted = await save.value
    XCTAssertTrue(persisted)
    XCTAssertTrue(editor.errorMessage?.contains("启用") == true, "启用未确认时面板应留在可重试状态")
    let beforeRetry = await stub.requestCount(method: "PUT", path: activate)
    XCTAssertEqual(beforeRetry, 1)
    let searches = await stub.requestCount(method: "POST")
    XCTAssertEqual(searches, 0)
    await stub.respond(method: "GET", path: "/api/v1/subscribe/807", json: #"""
      {"id":807,"name":"补启用","type":"电影","tmdbid":8071,"state":"S",
       "media_category":"电影/动作","media_category_id":"action","last_update":"2026-12-16 10:01:00"}
      """#)
    let retried = await editor.save()
    XCTAssertTrue(retried)
    XCTAssertNil(editor.errorMessage)
    XCTAssertFalse(editor.didWriteInLastSave)
    let reads = await stub.requestCount(method: "GET", path: "/api/v1/subscribe/807")
    let writes = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
    let statuses = await stub.requestQueries(method: "PUT", path: activate)
    let afterRetry = await stub.requestCount(method: "POST", path: "/api/v1/subscribe/search/807")
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(statuses.compactMap { $0["state"] }, ["R", "R"])
    XCTAssertEqual(afterRetry, 1)
  }

  func testRenewalAfterActivationCommittedOnlySearchesAndRestoresMenu() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 812, name: "启用已生效", tmdbID: 8121)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let menu = SubscriptionHandler(apiService: service)
    let media = MediaInfo(tmdb_id: 8121, type: "电影")
    let onSave: (Subscribe) -> Void = { menu.updatePreloadedSubscription(afterSaving: $0) }
    let path = "/api/v1/subscribe/status/812"
    await stub.suspend(method: "PUT", path: path)
    let save = Task { await editor.save(onSave: onSave) }
    try await waitUntil("正在启用") { await stub.requestCount(method: "PUT", path: path) == 1 }
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    await stub.interrupt(path: path)
    _ = await save.value
    XCTAssertNotNil(editor.errorMessage)
    XCTAssertFalse(menu.isSubscribedForMenu(media))

    let record = "/api/v1/subscribe/812"
    await stub.respond(method: "GET", path: record,
      json: #"{"id":812,"name":"启用已生效","type":"电影","tmdbid":8121,"state":"R","last_update":"今天"}"#)
    let retried = await editor.save(onSave: onSave)
    XCTAssertTrue(retried)
    XCTAssertNil(editor.errorMessage)
    XCTAssertFalse(editor.didWriteInLastSave)
    XCTAssertTrue(menu.isSubscribedForMenu(media))
    let reads = await stub.requestCount(method: "GET", path: record)
    let updates = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
    let activations = await stub.requestCount(method: "PUT", path: path)
    let searches = await stub.requestCount(method: "POST", path: "/api/v1/subscribe/search/812")
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(updates, 1)
    XCTAssertEqual(activations, 1)
    XCTAssertEqual(searches, 1)
  }

  func testResumeAfterRenewalRejectsChangedTargetAndDoesNotRewriteDraft() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 808, name: "保留暂停", tmdbID: 8081)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    await stub.respond(method: "PUT", path: "/api/v1/subscribe/status/808", json: #"{"success":false}"#)
    _ = await editor.save()
    XCTAssertTrue(editor.isSaved)
    XCTAssertNotNil(editor.errorMessage)
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    await stub.reset()
    for row in [
      #"{"id":808,"type":"电影","tmdbid":8081,"media_source":"douban","media_id":"8081","state":"S"}"#,
      #"{"id":808,"type":"电影","tmdbid":8081,"season":2,"state":"S"}"#,
      #"{"id":808,"type":"电影","tmdbid":8081,"username":"other","state":"S"}"#,
      #"{"id":808,"type":"电影","tmdbid":8081,"episode_group":"other","state":"S"}"#,
      #"{"id":808,"type":"电影","tmdbid":8081,"state":"P"}"#,
      #"{"id":808,"type":"电影","tmdbid":8888,"state":"R"}"#,
      #"{"id":808,"type":"电影","tmdbid":8081,"username":"other","state":"R"}"#,
      #"{"id":808,"type":"电视剧","tmdbid":8081,"state":"S"}"#,
    ] {
      await stub.respond(method: "GET", path: "/api/v1/subscribe/808", json: row)
      let result = await editor.save()
      XCTAssertFalse(result)
      XCTAssertTrue(editor.errorMessage?.contains("无法核实启用状态") == true)
    }
    editor.subscribe.include = "准备继续改写"
    await stub.respond(method: "GET", path: "/api/v1/subscribe/808",
      json: #"{"id":808,"name":"保留暂停","type":"电影","tmdbid":8081,"state":"S","include":"他处修改"}"#)
    let rewritten = await editor.save()
    XCTAssertFalse(rewritten)
    await editor.cancel()
    let writes = await stub.requestCount(method: "PUT")
    let searches = await stub.requestCount(method: "POST")
    let deletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(writes + searches + deletes, 0)
  }

  func testRetryingActivationDoesNotAuthorizeLaterFullWriteOverRemoteChanges() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 810, name: "跨设备", tmdbID: 8101)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let status = "/api/v1/subscribe/status/810"
    await stub.respond(method: "PUT", path: status, json: #"{"success":false}"#)
    _ = await editor.save()
    XCTAssertTrue(editor.isSaved)
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    let path = "/api/v1/subscribe/810"
    await stub.respond(method: "GET", path: path,
      json: #"{"id":810,"name":"跨设备","type":"电影","tmdbid":8101,"state":"S","include":"另一台设备"}"#)
    let retry = await editor.save()
    XCTAssertTrue(retry)
    XCTAssertNotNil(editor.errorMessage)
    let attempts = await stub.requestCount(method: "PUT", path: status)
    XCTAssertEqual(attempts, 2)
    editor.subscribe.exclude = "新草稿"
    let updated = await editor.save()
    XCTAssertFalse(updated)
    let reads = await stub.requestCount(method: "GET", path: path)
    let writes = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
    XCTAssertEqual(reads, 2, "仅补启用时核对过身份，改写仍须核对完整记录")
    XCTAssertEqual(writes, 1, "v2 整条写入不能覆盖其他设备的修改")
  }

  func testEditAfterRenewedActivationAndSearchFailureRecognizesConfirmedRunningState() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 811, name: "启用后修改", tmdbID: 8111)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let status = "/api/v1/subscribe/status/811"
    await stub.respond(method: "PUT", path: status, json: #"{"success":false}"#)
    _ = await editor.save()
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    let path = "/api/v1/subscribe/811"
    await stub.respond(method: "GET", path: path,
      json: #"{"id":811,"name":"启用后修改","type":"电影","tmdbid":8111,"state":"S"}"#)
    await stub.respond(method: "PUT", path: status, json: #"{"success":true}"#)
    await stub.fail(path: "/api/v1/subscribe/search/811")
    _ = await editor.save()
    XCTAssertTrue(editor.errorMessage?.contains("搜索") == true)
    await stub.reset()
    await stub.respond(method: "GET", path: path,
      json: #"{"id":811,"name":"启用后修改","type":"电影","tmdbid":8111,"state":"R"}"#)
    editor.subscribe.exclude = "新草稿"
    let updated = await editor.save()
    XCTAssertTrue(updated)
    XCTAssertNil(editor.errorMessage)
    let reads = await stub.requestCount(method: "GET", path: path)
    let writes = await stub.requestCount(method: "PUT", path: "/api/v1/subscribe")
    let activations = await stub.requestCount(method: "PUT", path: status)
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(activations, 0)
  }

  func testRollbackAfterRenewalStillChecksEntirePausedRow() async throws {
    let (editor, service, cleanup) = await prepareRetryCase(id: 809, name: "保留他处修改", tmdbID: 8091)
    defer { cleanup() }
    let stub = SubscribeSheetURLProtocol.stub
    await stub.reset()
    let renewed = try XCTUnwrap(service.currentUser?.withoutPersistedAccessToken().withRestoredAccessToken("new"))
    service.replaceSessionForTesting(baseURL: service.baseURL, token: "new", currentUser: renewed)
    let path = "/api/v1/subscribe/809"
    await stub.respond(method: "GET", path: path,
      json: #"{"id":809,"name":"保留他处修改","type":"电影","tmdbid":8091,"state":"S","include":"其他设备设置"}"#)
    await editor.cancel()
    let reads = await stub.requestCount(method: "GET", path: path)
    let deletes = await stub.requestCount(method: "DELETE")
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(deletes, 0)
  }

  func testRetryAfterResumeFailureResumesWithoutSavingAgain() async throws {
    let (viewModel, service, cleanup) = await prepareRetryCase(id: 792, name: "启用重试", tmdbID: 123471)
    defer { cleanup() }
    let menu = SubscriptionHandler(apiService: service)
    let media = MediaInfo(tmdb_id: 123471, type: "电影")
    let onSave: (Subscribe) -> Void = { menu.updatePreloadedSubscription(afterSaving: $0) }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "PUT", path: "/api/v1/subscribe/status/792", json: #"{"success":false}"#)
    _ = await viewModel.save(onSave: onSave)
    XCTAssertEqual(
      viewModel.errorMessage, "订阅已保存，但暂时未能启用。你可以稍后在订阅页面重试。")

    XCTAssertTrue(menu.isSubscribedForMenu(media))
    await SubscribeSheetURLProtocol.stub.reset()
    let retried = await viewModel.save(onSave: onSave)
    XCTAssertTrue(retried)
    XCTAssertTrue(menu.isSubscribedForMenu(media))
    XCTAssertNil(service.mediaPreloader.peekTask(for: media))
    XCTAssertNil(viewModel.errorMessage)
    let saveCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe")
    let resumeCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe/status/792")
    XCTAssertEqual(saveCount, 0)
    XCTAssertEqual(resumeCount, 1)
  }

  func testRetryAfterSaveWritesAgainOnlyWhenSettingsChanged() async throws {
    let (viewModel, _, cleanup) = await prepareRetryCase(id: 793, name: "保存后又改", tmdbID: 123472)
    defer { cleanup() }

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe/search/793")
    _ = await viewModel.save()
    XCTAssertNotNil(viewModel.errorMessage)

    viewModel.subscribe.resolution = "4K|2160p|x2160"
    await SubscribeSheetURLProtocol.stub.reset()
    let retried = await viewModel.save()
    XCTAssertTrue(retried)
    XCTAssertTrue(viewModel.didWriteInLastSave)
    let saveCount = await SubscribeSheetURLProtocol.stub.requestCount(
      method: "PUT", path: "/api/v1/subscribe")
    XCTAssertEqual(saveCount, 1)
  }

  func testReloadDoesNotContinueAfterSheetClosedDuringLoad() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123473", json: "{}")
    await SubscribeSheetURLProtocol.stub.suspend(path: "/api/v1/subscribe/media/123473")

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "加载中关闭", type: "电影", tmdbid: 123473),
      isNewSubscription: true,
      apiService: service
    )
    let reload = Task { await viewModel.reloadBeforeContinuing() }
    try await waitUntil("查询发出") {
      await SubscribeSheetURLProtocol.stub.requestCount(
        method: "GET", path: "/api/v1/subscribe/media/123473") == 1
    }
    // 用户按 Menu 关掉 Sheet。
    await viewModel.cancel()
    await SubscribeSheetURLProtocol.stub.release(path: "/api/v1/subscribe/media/123473")

    let canContinue = await reload.value
    XCTAssertFalse(canContinue)
    // 关掉后没有出错信息，但也不能当成加载成功接着订阅。
    XCTAssertNil(viewModel.loadErrorMessage)
    let postCount = await SubscribeSheetURLProtocol.stub.requestCount(method: "POST")
    XCTAssertEqual(postCount, 0)
  }

  func testReloadDoesNotContinueWhenExistingSubscriptionFound() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    // 第一次查询失败。
    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe/media/123474")
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "重试查到已有", type: "电影", tmdbid: 123474),
      isNewSubscription: true,
      apiService: service
    )
    let firstLoad = await viewModel.loadData()
    XCTAssertFalse(firstLoad)
    XCTAssertTrue(viewModel.canRetryLoad)

    // 按「订阅」触发重新加载，这次查到已经订阅过。
    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123474",
      json: #"{"id":814,"name":"重试查到已有","type":"电影","tmdbid":123474}"#)
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/814",
      json: #"{"id":814,"name":"重试查到已有","type":"电影","tmdbid":123474,"state":"R"}"#)
    let canContinue = await viewModel.reloadBeforeContinuing()

    XCTAssertFalse(canContinue)
    XCTAssertFalse(viewModel.isNewSubscription)
    XCTAssertEqual(viewModel.subscribe.id, 814)
  }

  func testReloadContinuesAfterSuccessfulRetry() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SubscribeSheetURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SubscribeSheetURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = SubscribeSheetServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    await SubscribeSheetURLProtocol.stub.reset()
    service.baseURLForTesting = "http://subscribe-sheet-tests.local"
    configureSubscriber(service)

    await SubscribeSheetURLProtocol.stub.fail(path: "/api/v1/subscribe/media/123475")
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: "重试成功", type: "电影", tmdbid: 123475),
      isNewSubscription: true,
      apiService: service
    )
    _ = await viewModel.loadData()

    await SubscribeSheetURLProtocol.stub.reset()
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/media/123475", json: "{}")
    for path in ["/api/v1/subscribe", "/api/v1/subscribe/"] {
      await SubscribeSheetURLProtocol.stub.respond(
        method: "POST", path: path, json: #"{"success":true,"data":{"id":815}}"#)
    }
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET", path: "/api/v1/subscribe/815",
      json: #"{"id":815,"name":"重试成功","type":"电影","tmdbid":123475,"state":"S"}"#)
    let canContinue = await viewModel.reloadBeforeContinuing()

    XCTAssertTrue(canContinue)
    XCTAssertTrue(viewModel.isNewSubscription)
    XCTAssertEqual(viewModel.subscribe.id, 815)
    XCTAssertNil(viewModel.loadErrorMessage)
  }

  private func restoreUserDefaultsValue(_ value: Any?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  private func prepareNewSubscription(
    id: Int,
    name: String,
    tmdbID: Int,
    apiService: APIService
  ) async -> SubscribeSheetViewModel {
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/media/\(tmdbID)",
      json: "{}"
    )
    let createResponse = #"{"success":true,"data":{"id":\#(id)}}"#
    await SubscribeSheetURLProtocol.stub.respond(
      method: "POST",
      path: "/api/v1/subscribe",
      json: createResponse
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "POST",
      path: "/api/v1/subscribe/",
      json: createResponse
    )
    await SubscribeSheetURLProtocol.stub.respond(
      method: "GET",
      path: "/api/v1/subscribe/\(id)",
      json: #"{"id":\#(id),"name":"\#(name)","type":"电影","tmdbid":\#(tmdbID),"state":"S"}"#
    )

    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(name: name, type: "电影", tmdbid: tmdbID),
      isNewSubscription: true,
      apiService: apiService
    )
    let loaded = await viewModel.loadData()
    // 调用方会重置请求记录，先等独立加载的规则组选项读取完毕。
    await viewModel.filterGroupTask?.value
    XCTAssertTrue(loaded)
    XCTAssertEqual(viewModel.subscribe.id, id)
    XCTAssertNil(viewModel.loadErrorMessage)
    return viewModel
  }

  private func waitUntil(
    _ description: String,
    timeout: TimeInterval = 2,
    condition: @escaping () async -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if await condition() { return }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for \(description)")
  }

  private func identityResetViewModel(
    subscribe: Subscribe,
    isNewSubscription: Bool = false,
    backendVersion: String? = "v3.2.0"
  ) -> SubscribeSheetViewModel {
    let service = APIService.testingInstance()
    if let backendVersion {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion)
    }
    return SubscribeSheetViewModel(
      subscribe: subscribe,
      isNewSubscription: isNewSubscription,
      apiService: service
    )
  }

  private func configureSubscriber(_ service: APIService, features: [String: Bool] = [:]) {
    service.tokenForTesting = "subscribe-sheet-user"
    service.currentUserForTesting = Token(
      access_token: "subscribe-sheet-user",
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: false,
      ],
      features: features,
      user_id: 1,
      user_name: "subscribe-sheet",
      avatar: nil
    )
    // 正常加载完设置的会话；未解析版本的用例会在需要时显式清空。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
  }

  /// 能发起试看的管理员：有用户 ID，试看服务才有本机存储。
  private func configureTrialAdmin(_ service: APIService) {
    service.tokenForTesting = "subscribe-sheet-trial-admin"
    service.currentUserForTesting = Token(
      access_token: "subscribe-sheet-trial-admin",
      token_type: "Bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: 7,
      user_name: "subscribe-sheet-admin",
      avatar: nil
    )
  }

  /// 把这条订阅记成本机正在试看的订阅。
  private func recordLocalTrial(_ service: APIService, _ json: String, cancelling: Bool = false) throws {
    let row = try JSONDecoder().decode(Subscribe.self, from: Data(json.utf8))
    let id = try XCTUnwrap(row.id)
    let target = EpisodeTrialTarget(
      identity: try XCTUnwrap(row.identity), season: row.season ?? 0, episodeGroup: nil,
      seasonKey: "sheet-test|\(id)", episodeKey: "sheet-test|\(id)|1", episodeNumber: 1, title: row.name)
    var credential = EpisodeTrialCredential(
      marker: try XCTUnwrap(row.filter), target: target, owner: row.username ?? "subscribe-sheet")
    credential.subscriptionID = id
    credential.fingerprints = [try EpisodeTrialTemporarySubscription.fingerprint(row)]
    credential.cancelRequested = cancelling
    let trials = service.sessionScope.episodeTrial
    try trials.recordCredentialForTesting(credential)
    addTeardownBlock { @MainActor in trials.clearStoredStateForTesting() }
  }

  private func configureSuperSubscriber(_ service: APIService) {
    service.tokenForTesting = "subscribe-sheet-super-user"
    service.currentUserForTesting = Token(
      access_token: "subscribe-sheet-super-user",
      token_type: "Bearer",
      super_user: FlexibleBool(true),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: true,
      ],
      user_name: "subscribe-sheet-admin",
      avatar: nil
    )
  }

  private func configureNoSubscribeUser(_ service: APIService) {
    service.tokenForTesting = "subscribe-sheet-no-subscribe"
    service.currentUserForTesting = Token(
      access_token: "subscribe-sheet-no-subscribe",
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: false,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_name: "subscribe-sheet-no-subscribe",
      avatar: nil
    )
  }

  private func subscriberToken(userID: Int, accessToken: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "Bearer",
      super_user: FlexibleBool(false),
      permissions: [UserPermissionKey.subscribe.rawValue: true],
      user_id: userID,
      user_name: "subscriber-\(userID)",
      avatar: nil
    )
  }
}

private final class SubscribeSheetNotificationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func count() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }

  func increment() {
    lock.lock()
    defer { lock.unlock() }
    value += 1
  }
}

private struct SubscribeSheetServiceSnapshot {
  let baseURL: String
  let serverURLDefaults: String?
  let token: String?
  let currentUser: Token?
  let settings: GlobalSettings?
  let useImageCache: Bool
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?

  @MainActor
  static func capture(service: APIService) -> SubscribeSheetServiceSnapshot {
    SubscribeSheetServiceSnapshot(
      baseURL: service.baseURL,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      token: service.token,
      currentUser: service.currentUser,
      settings: service.settings,
      useImageCache: service.useImageCache,
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser")
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.baseURLForTesting = baseURL
    service.tokenForTesting = token
    service.currentUserForTesting = currentUser
    service.settingsForTesting = settings
    service.useImageCache = useImageCache

    restoreDefaults(value: serverURLDefaults, forKey: "serverURL")
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
  }

  @MainActor
  private func restoreDefaults(value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(keychainValue, service: "MoviePilot-TV", account: account)
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }
    restoreDefaults(value: defaultsValue, forKey: account)
  }
}

private actor SubscribeSheetURLProtocolStub {
  private struct QueryResponseOverride {
    let matchingQuery: [String: String]
    let data: Data
  }

  private var requestCounts: [String: Int] = [:]
  private var requestQueriesByEndpoint: [String: [[String: String]]] = [:]
  private var requestBodies: [String: Data] = [:]
  private var responseOverrides: [String: Data] = [:]
  private var queryResponseOverrides: [String: [QueryResponseOverride]] = [:]
  private var interrupted: Set<String> = []
  private var suspendedPaths: Set<String> = []
  /// 只停住这个方法的请求，例如只停“新增”、不停同一路径的列表读取。
  private var suspendedEndpoints: Set<String> = []
  private var failedPaths: Set<String> = []
  private var endpointFailures: [String: Int] = [:]
  private var redirectsSave = false
  private var redirectedWrite: String?
  private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var editableSubscription: [String: Any]?
  private var ruleGroupStatus = 200

  func setRuleGroupStatus(_ status: Int) {
    ruleGroupStatus = status
  }

  func reset() {
    requestCounts.removeAll()
    requestQueriesByEndpoint.removeAll()
    requestBodies.removeAll()
    responseOverrides.removeAll()
    queryResponseOverrides.removeAll()
    interrupted.removeAll()
    suspendedPaths.removeAll()
    suspendedEndpoints.removeAll()
    failedPaths.removeAll()
    endpointFailures.removeAll()
    redirectsSave = false
    redirectedWrite = nil
    editableSubscription = nil
    ruleGroupStatus = 200
    let pendingWaiters = waiters.values.flatMap { $0 }
    waiters.removeAll()
    pendingWaiters.forEach { $0.resume() }
  }

  func suspend(path: String) {
    suspendedPaths.insert(path)
  }

  func suspend(method: String, path: String) {
    suspendedEndpoints.insert("\(method) \(path)")
  }

  /// 换票不再主动取消旧请求。显式模拟传输中断，确保覆盖写入没有回执的分支。
  func interrupt(path: String) {
    interrupted.insert(path)
    release(path: path)
  }

  func release(path: String) {
    suspendedPaths.remove(path)
    suspendedEndpoints = suspendedEndpoints.filter { !$0.hasSuffix(" \(path)") }
    let pendingWaiters = waiters.removeValue(forKey: path) ?? []
    pendingWaiters.forEach { $0.resume() }
  }

  func redirectSave() { redirectsSave = true }
  func redirectCreate() { redirectWrite(method: "POST", path: "/api/v1/subscribe") }
  func redirectWrite(method: String, path: String) { redirectedWrite = "\(method) \(path)" }

  func fail(path: String) {
    failedPaths.insert(path)
  }

  func fail(method: String, path: String, status: Int) {
    endpointFailures["\(method) \(path)"] = status
  }

  func respond(method: String, path: String, json: String) {
    responseOverrides["\(method) \(path)"] = Data(json.utf8)
  }

  func storeEditableSubscription(json: String) throws {
    editableSubscription = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    )
  }

  // 按官方 v3.1.0 schema 与分类解析器的 PUT 语义维护离线状态；不访问真实后端。
  private func editableSubscriptionResponse(method: String, path: String) throws -> Data? {
    guard var stored = editableSubscription else { return nil }
    if method == "GET", path == "/api/v1/subscribe/790" {
      return try JSONSerialization.data(withJSONObject: stored)
    }
    guard method == "PUT", path == "/api/v1/subscribe/" || path == "/api/v1/subscribe"
    else { return nil }
    var update = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: try XCTUnwrap(requestBodies["PUT \(path)"])
      ) as? [String: Any]
    )
    if update["downloader"] as? String == "" {
      update.removeValue(forKey: "downloader")
    }
    let categories = ["category-a": "电影/类别 A", "category-b": "电影/类别 B"]
    if let id = update["media_category_id"] {
      if let id = id as? String {
        guard let path = categories[id] else {
          return Data(#"{"success":false,"message":"订阅分类设置无效，请重新选择分类后重试"}"#.utf8)
        }
        update["media_category"] = path
      } else {
        update["media_category_id"] = NSNull()
        update["media_category"] = NSNull()
      }
    } else if update.keys.contains("media_category") {
      // 仅路径写入保留为兼容路径，后端不会反向猜测新的稳定 ID。
      update["media_category_id"] = NSNull()
    }
    stored.merge(update) { _, new in new }
    editableSubscription = stored
    return Data(#"{"success":true}"#.utf8)
  }

  func respond(
    method: String,
    path: String,
    matchingQuery: [String: String],
    json: String
  ) {
    queryResponseOverrides["\(method) \(path)", default: []].append(
      QueryResponseOverride(matchingQuery: matchingQuery, data: Data(json.utf8))
    )
  }

  func requestCount(method: String, path: String) -> Int {
    requestCounts["\(method) \(path)", default: 0]
  }

  func requestCount(method: String) -> Int {
    requestCounts.reduce(into: 0) { total, request in
      if request.key.hasPrefix("\(method) ") {
        total += request.value
      }
    }
  }

  func requestQueries(method: String, path: String) -> [[String: String]] {
    requestQueriesByEndpoint["\(method) \(path)", default: []]
  }

  func totalRequestCount() -> Int {
    requestCounts.values.reduce(0, +)
  }

  func requestBody(method: String, path: String) -> Data? {
    requestBodies["\(method) \(path)"]
  }

  func response(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
    let method = request.httpMethod ?? "GET"
    let path = request.url?.path ?? ""
    let endpoint = "\(method) \(path)"
    requestCounts[endpoint, default: 0] += 1
    let query = Dictionary(
      uniqueKeysWithValues: (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
        .queryItems ?? []).map { ($0.name, $0.value ?? "") }
    )
    requestQueriesByEndpoint[endpoint, default: []].append(query)
    if let body = requestBodyData(from: request) {
      requestBodies["\(method) \(path)"] = body
    }
    if let status = endpointFailures[endpoint] {
      if status == -1 { throw URLError(.timedOut) }
      return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
    }
    if failedPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
      // 明确拒绝的请求允许用户重试，不能用 URLProtocol 的传输失败模拟。
      return (HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!,
        Data(#"{"detail":"请求失败"}"#.utf8))
    }
    if suspendedPaths.contains(path) || suspendedEndpoints.contains(endpoint) {
      await withCheckedContinuation { continuation in
        waiters[path, default: []].append(continuation)
      }
      if interrupted.remove(path) != nil { throw URLError(.cancelled) }
    }

    if endpoint == redirectedWrite {
      return (HTTPURLResponse(url: request.url!, statusCode: 303, httpVersion: nil, headerFields: nil)!, Data())
    }
    if redirectsSave, endpoint == "PUT /api/v1/subscribe" {
      let target = "http://subscribe-sheet-tests.local/api/v1/subscribe/result"
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 303, httpVersion: nil, headerFields: ["Location": target])!
      return (response, Data())
    }
    let data: Data
    if let storedResponse = try editableSubscriptionResponse(method: method, path: path) {
      data = storedResponse
    } else if let queryResponseOverride = queryResponseOverrides[endpoint]?.first(where: { override in
      override.matchingQuery.allSatisfy { query[$0.key] == $0.value }
    }) {
      data = queryResponseOverride.data
    } else if let responseOverride = responseOverrides[endpoint] {
      data = responseOverride
    } else {
      switch (method, path) {
      case ("GET", "/api/v1/site/rss"):
        data = #"[]"#.data(using: .utf8)!
      case ("GET", "/api/v1/download/clients"):
        data = #"[]"#.data(using: .utf8)!
      case ("GET", "/api/v1/download/paths"):
        data = #"[]"#.data(using: .utf8)!
      case ("GET", "/api/v1/rule/groups"):
        data = Data(#"{"success":true,"data":{"rule_groups":[{"name":"订阅规则"}]}}"#.utf8)
      case ("GET", "/api/v1/system/setting/UserFilterRuleGroups"):
        data = #"{"value":[{"name":"普通规则组"}]}"#.data(using: .utf8)!
      case ("GET", "/api/v1/subscribe/"), ("GET", "/api/v1/subscribe"):
        data = #"[]"#.data(using: .utf8)!
      case ("POST", "/api/v1/subscribe/"), ("POST", "/api/v1/subscribe"):
        data = #"{"success":true,"data":{"id":801}}"#.data(using: .utf8)!
      case ("GET", "/api/v1/subscribe/801"):
        data =
          #"{"id":801,"name":"默认配置新订阅","type":"电视剧","season":1,"doubanid":"douban-new","mediaid":"douban:douban-new","state":"S"}"#
          .data(using: .utf8)!
      case (_, let path) where path.hasPrefix("/api/v1/subscribe"):
        data = #"{"success":true}"#.data(using: .utf8)!
      default:
        throw URLError(.badServerResponse)
      }
    }

    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: path == "/api/v1/rule/groups" ? ruleGroupStatus : 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    return (response, data)
  }

  private func requestBodyData(from request: URLRequest) -> Data? {
    if let body = request.httpBody {
      return body
    }

    guard let stream = request.httpBodyStream else {
      return nil
    }

    stream.open()
    defer { stream.close() }

    let bufferSize = 4096
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
    defer { buffer.deallocate() }

    var data = Data()
    while true {
      let count = stream.read(buffer, maxLength: bufferSize)
      if count > 0 {
        data.append(buffer, count: count)
      } else {
        break
      }
    }
    return data.isEmpty ? nil : data
  }
}

private final class SubscribeSheetURLProtocol: URLProtocol {
  static let stub = SubscribeSheetURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "subscribe-sheet-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = SubscribeSheetURLProtocolTaskContext(
      request: request,
      clientBox: SubscribeSheetURLProtocolClientBox(protocolInstance: self, client: client)
    )
    loadingTask = SubscribeSheetURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: SubscribeSheetURLProtocolTaskContext)
    -> Task<Void, Never>
  {
    Task {
      do {
        let (response, data) = try await Self.stub.response(for: context.request)
        guard !Task.isCancelled else { return }
        context.clientBox.succeed(response: response, data: data)
      } catch {
        guard !Task.isCancelled else { return }
        context.clientBox.fail(error)
      }
    }
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class SubscribeSheetURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: SubscribeSheetURLProtocolClientBox

  init(request: URLRequest, clientBox: SubscribeSheetURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class SubscribeSheetURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(response: HTTPURLResponse, data: Data) {
    if let location = response.value(forHTTPHeaderField: "Location"), let target = URL(string: location) {
      client?.urlProtocol(protocolInstance, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
      return
    }
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}
