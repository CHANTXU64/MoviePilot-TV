import Combine
import XCTest

@testable import MoviePilot_TV

@MainActor
private func drainDetailSearchDefaultsNotifications() async {
  await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
    DispatchQueue.main.async {
      continuation.resume()
    }
  }
}

private func restoreDetailSearchDefaultsArray(_ value: [Any]?, forKey key: String) {
  if let value {
    UserDefaults.standard.set(value, forKey: key)
  } else {
    UserDefaults.standard.removeObject(forKey: key)
  }
}

final class MediaDetailViewHeaderActionTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  /// Hero「TMDB」的选择顺序：完整详情有编号用完整详情；否则卡片有编号用卡片；
  /// 两边都没有则仍用完整详情（按完整详情的片名识别）。
  @MainActor
  func testHeroTMDBTargetMediaSelectionOrder() {
    let detailWithID = MediaInfo(
      tmdb_id: 456, title: "完整详情", type: "电视剧")
    let cardWithID = MediaInfo(tmdb_id: 789, title: "卡片", type: "电视剧")
    XCTAssertEqual(
      MediaDetailView.heroTMDBTargetMedia(detail: detailWithID, card: cardWithID).tmdb_id, 456)

    let detailWithoutID = MediaInfo(title: "完整详情", type: "电视剧")
    XCTAssertEqual(
      MediaDetailView.heroTMDBTargetMedia(detail: detailWithoutID, card: cardWithID).tmdb_id, 789)

    let cardWithoutID = MediaInfo(title: "卡片", type: "电视剧")
    let selected = MediaDetailView.heroTMDBTargetMedia(
      detail: detailWithoutID, card: cardWithoutID)
    XCTAssertEqual(selected.title, "完整详情")
    XCTAssertNil(selected.tmdb_id)
  }

  /// 预载名称目标不能压过完整详情里的有效编号。
  @MainActor
  func testPreloadedNameTargetDoesNotOverrideFullDetailID() {
    let fullDetail = MediaInfo(
      tmdb_id: 456, title: "完整详情", type: "电视剧")
    let nameTarget = MediaInfo(
      tmdb_id: 209867, title: "名称识别", type: "电视剧")

    XCTAssertNil(
      MediaDetailView.heroPreloadedJumpTarget(
        preloadedTarget: nameTarget, isBackendConfirmed: false, targetMedia: fullDetail))
  }

  /// 插件映射按设计不带来源信息，但它是后端确认的目标：照样复用，确认的季号保留。
  @MainActor
  func testHeroReusesBackendConfirmedPluginTargetWithoutRouteOrigin() {
    let fullDetail = MediaInfo(
      tmdb_id: 456, mediaid_prefix: "myplugin", media_id: "x-1", title: "插件剧", type: "电视剧")
    var preloaded = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "映射目标", type: "电视剧", season: 3)
    preloaded.tmdbSeasonHint = 3

    let reused = MediaDetailView.heroPreloadedJumpTarget(
      preloadedTarget: preloaded, isBackendConfirmed: true, targetMedia: fullDetail)

    XCTAssertEqual(reused?.tmdbSeasonHint, 3)
    XCTAssertNil(reused?.tmdbRouteOrigin)
  }

  /// 预载已有带来源的映射目标时，Hero 直接复用，不再重新识别。
  @MainActor
  func testHeroPreloadedMappingTargetIsReused() {
    let targetMedia = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "卡片", type: "电视剧")
    var preloaded = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "映射目标", type: "电视剧", season: 3)
    preloaded.tmdbSeasonHint = 3
    preloaded.tmdbRouteOrigin = TMDBRouteOrigin(
      source: "douban", mediaID: "123", sourceType: "tv", tmdbID: 456,
      tmdbType: "tv", tmdbSeason: 3)

    let reused = MediaDetailView.heroPreloadedJumpTarget(
      preloadedTarget: preloaded, isBackendConfirmed: true, targetMedia: targetMedia)

    XCTAssertEqual(reused?.id, preloaded.id)
    XCTAssertEqual(reused?.tmdbRouteOrigin?.source, "douban")
    XCTAssertEqual(reused?.tmdbSeasonHint, preloaded.tmdbSeasonHint)
  }

  @MainActor
  func testMediaDetailViewModelForwardsSiteFilterChangesToParent() {
    let client = fixtureClient
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    defer { snapshot.restore(to: client) }

    let detail = MediaInfo(
      tmdb_id: 209_867,
      anilist_id: 154_587,
      source: "anilist",
      title: "葬送的芙莉莲",
      type: "电视剧"
    )
    let viewModel = MediaDetailViewModel(detail: detail, apiService: client)
    let changeReceived = expectation(description: "父 VM 收到 siteFilter 变化")
    let cancellable = viewModel.objectWillChange.sink { _ in
      changeReceived.fulfill()
    }
    defer { cancellable.cancel() }

    viewModel.siteFilter.selectedSites = [1]

    wait(for: [changeReceived], timeout: 1)
  }

  @MainActor
  func testSettingsHotUpdateDetailSitesWithoutOverwritingPageOverride() async throws {
    let service = APIService.isolatedTestingInstance()
    let account = Token(
      access_token: "detail-search-defaults",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        "discovery": false,
        "search": true,
        "subscribe": false,
        "manage": false,
        "admin": false,
      ],
      user_id: 302,
      user_name: "detail-search-defaults",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://detail-search-defaults.local",
      token: account.access_token,
      currentUser: account
    )
    let profileKey = try XCTUnwrap(service.profileKey)
    let sitesKey = "defaultSearchSites_\(profileKey)"
    let previousSites = UserDefaults.standard.array(forKey: sitesKey)
    defer { restoreDetailSearchDefaultsArray(previousSites, forKey: sitesKey) }
    UserDefaults.standard.set([1], forKey: sitesKey)

    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "详情筛选热更新",
      type: "电影"
    )
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    let settings = SystemViewModel(apiService: service)

    XCTAssertNil(viewModel.siteFilter.selectedSites)
    XCTAssertEqual(viewModel.siteFilter.siteButtonLabel, "默认")
    XCTAssertEqual(viewModel.siteFilter.siteQuery(for: .resource), .sites("1"))
    settings.defaultSearchSites = [2]
    await drainDetailSearchDefaultsNotifications()
    XCTAssertEqual(viewModel.siteFilter.siteQuery(for: .resource), .sites("2"))

    viewModel.siteFilter.selectedSites = [9]
    settings.defaultSearchSites = [9]
    await drainDetailSearchDefaultsNotifications()

    settings.defaultSearchSites = [3]
    await drainDetailSearchDefaultsNotifications()
    XCTAssertEqual(viewModel.siteFilter.selectedSites, [9])
  }

  @MainActor
  func testViewModelInitSynchronouslyInstallsBackdropAsBackground() {
    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "测试电影",
      poster_path: "/poster.jpg",
      backdrop_path: "/backdrop.jpg"
    )

    let viewModel = MediaDetailViewModel(detail: detail, apiService: fixtureClient)

    XCTAssertEqual(viewModel.backgroundUrl, URL(string: "/backdrop.jpg"))
    XCTAssertFalse(viewModel.isUsingPosterAsBackdrop)
  }

  @MainActor
  func testViewModelInitFallsBackToPosterWhenNoBackdrop() {
    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "测试电影",
      poster_path: "/poster.jpg",
      backdrop_path: nil
    )

    let viewModel = MediaDetailViewModel(detail: detail, apiService: fixtureClient)

    XCTAssertEqual(viewModel.backgroundUrl, URL(string: "/poster.jpg"))
    XCTAssertTrue(viewModel.isUsingPosterAsBackdrop)
  }

  @MainActor
  func testViewModelInitLeavesBackgroundNilWhenNoImages() {
    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "测试电影",
      poster_path: nil,
      backdrop_path: nil
    )

    let viewModel = MediaDetailViewModel(detail: detail, apiService: fixtureClient)

    XCTAssertNil(viewModel.backgroundUrl)
    XCTAssertFalse(viewModel.isUsingPosterAsBackdrop)
  }

  @MainActor
  func testApplyFullDetailWithSameDetailKeepsInstalledBackground() {
    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "测试电影",
      poster_path: "/poster.jpg",
      backdrop_path: "/backdrop.jpg"
    )
    let viewModel = MediaDetailViewModel(detail: detail, apiService: fixtureClient)

    viewModel.applyFullDetail(detail)

    XCTAssertEqual(viewModel.backgroundUrl, URL(string: "/backdrop.jpg"))
    XCTAssertFalse(viewModel.isUsingPosterAsBackdrop)
  }

  @MainActor
  func testViewModelInitUsesImageCacheProxyForHttpBackdrop() {
    let client = fixtureClient
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    defer { snapshot.restore(to: client) }
    client.baseURLForTesting = "http://moviepilot.local"
    client.useImageCache = true

    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "测试电影",
      poster_path: nil,
      backdrop_path: "https://example.com/backdrop.jpg"
    )

    let viewModel = MediaDetailViewModel(detail: detail, apiService: client)

    XCTAssertEqual(
      viewModel.backgroundUrl,
      URL(string: "http://moviepilot.local/api/v1/system/cache/image?url=https%3A%2F%2Fexample.com%2Fbackdrop.jpg")
    )
    XCTAssertFalse(viewModel.isUsingPosterAsBackdrop)
  }

  @MainActor
  func testViewModelInitFallsBackToHttpPosterViaImageCacheProxy() {
    let client = fixtureClient
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    defer { snapshot.restore(to: client) }
    client.baseURLForTesting = "http://moviepilot.local"
    client.useImageCache = true

    let detail = MediaInfo(
      tmdb_id: 1,
      source: "themoviedb",
      title: "测试电影",
      poster_path: "https://example.com/poster.jpg",
      backdrop_path: nil
    )

    let viewModel = MediaDetailViewModel(detail: detail, apiService: client)

    XCTAssertEqual(
      viewModel.backgroundUrl,
      URL(string: "http://moviepilot.local/api/v1/system/cache/image?url=https%3A%2F%2Fexample.com%2Fposter.jpg")
    )
    XCTAssertTrue(viewModel.isUsingPosterAsBackdrop)
  }

  @MainActor
  func testDetailCardEqualityIncludesImageConfiguration() {
    let media = MediaInfo(title: "Card", poster_path: "/poster.jpg")
    let initial = DetailCardView(
      item: media,
      showBadges: false,
      loadsImage: true,
      imageConfigurationIdentity: "config-a",
      onTap: {}
    )
    let unchanged = DetailCardView(
      item: media,
      showBadges: false,
      loadsImage: true,
      imageConfigurationIdentity: "config-a",
      onTap: {}
    )
    let changed = DetailCardView(
      item: media,
      showBadges: false,
      loadsImage: true,
      imageConfigurationIdentity: "config-b",
      onTap: {}
    )

    XCTAssertEqual(initial, unchanged)
    XCTAssertNotEqual(initial, changed)

    let unloaded = DetailCardView(
      item: media,
      showBadges: false,
      loadsImage: false,
      imageConfigurationIdentity: "config-a",
      onTap: {}
    )
    XCTAssertNotEqual(initial, unloaded)
  }

  @MainActor
  func testHeaderSubscribeKeepsAniListIdentityAndPrefersFullDetailTMDB() throws {
    let detail = MediaInfo(
      tmdb_id: 209_867,
      anilist_id: 154_587,
      source: "anilist",
      title: "葬送的芙莉莲",
      type: "电视剧"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: fixtureClient)
    preloadTask.tmdbId = 999_999

    let viewModel = MediaDetailViewModel(detail: detail, apiService: fixtureClient)
    viewModel.preloadTask = preloadTask

    let request = viewModel.buildSubscribeRequest(season: 1).addRequest
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
    )

    XCTAssertEqual(json["tmdbid"] as? Int, 209_867)
    XCTAssertEqual(json["anilistid"] as? Int, 154_587)
    XCTAssertEqual(json["media_source"] as? String, "anilist")
    XCTAssertEqual(json["media_id"] as? String, "154587")
    XCTAssertEqual(json["mediaid"] as? String, "anilist:154587")
  }

  @MainActor
  func testHeaderUnsubscribeConfirmationUsesSharedFormatWithoutSeasonOrEpisodeGroup() {
    let detail = MediaInfo(title: "孤独摇滚", type: "电视剧", season: 1)

    XCTAssertEqual(
      SubscriptionCancelConfirmation.headerMessage(for: detail),
      "是否取消《孤独摇滚》订阅？"
    )
  }

  /// 详情页只有明确的电影能直接取消。电视剧走分季面板，其他类型不能从同号电影推断归属。
  @MainActor
  func testHeaderRejectsAmbiguousTypesEvenWhenLookupWouldReturnAMovie() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    let stub = DetailHeaderSubscriptionURLProtocol.stub
    await stub.reset()
    await stub.setCustomLookupPayload(
      tmdbId: 998_877, json: #"{"id":7001,"type":"电影","tmdbid":998877}"#)
    for type: String? in [nil, "", "未知", "纪录片", "电视剧", "tv"] {
      let detail = MediaInfo(tmdb_id: 998_877, title: "同号条目", type: type)
      let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
      let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
      XCTAssertNil(confirmation, "不能按同号电影删除 \(type ?? "空类型")")
    }
    let lookups = await stub.lookupRequestCount(tmdbId: 998_877)
    XCTAssertEqual(lookups, 0)
  }

  /// 即使有同名剧集的识别编号，剧集也不能从头部绕过分季流程。
  @MainActor
  func testSeriesHeaderCannotCancelByRecognizedTmdbId() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setMinimalSubscriptionPayload(tmdbId: 998_877)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let detail = MediaInfo(
      douban_id: "detail-header-douban",
      title: "详情页取消订阅",
      type: "电视剧",
      year: "2026"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.tmdbId = 998_877
    preloadTask.isSubscribed = true
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(confirmation)

    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()
    let fallbackLookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 998_877
    )
    XCTAssertTrue(deletedMediaRequests.isEmpty)
    XCTAssertEqual(fallbackLookupCount, 0)
  }

  /// 电影名称识别出的编号可能是同名同年的另一部：详情页取消不按它查找，也不按它删除。
  @MainActor
  func testMovieCancelIgnoresNameRecognizedTmdbId() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setMinimalSubscriptionPayload(tmdbId: 998_877)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(
      douban_id: "detail-header-douban",
      title: "详情页取消订阅",
      type: "电影",
      year: "2026"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.tmdbId = 998_877
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask
    XCTAssertNil(viewModel.buildSubscribeRequest().tmdbid)

    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(confirmation)

    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()
    let fallbackLookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 998_877
    )
    XCTAssertEqual(deletedSubscriptionIDs, [])
    XCTAssertTrue(deletedMediaRequests.isEmpty)
    XCTAssertEqual(fallbackLookupCount, 0)
  }

  @MainActor
  func testCancelSubscriptionReportsFailureWhileSubscriptionStillExists() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setDeleteSucceeds(false)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: 998_877, title: "取消失败", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.isSubscribed = true
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    await DetailHeaderSubscriptionURLProtocol.stub.setCustomLookupPayload(
      tmdbId: 998_877, json: #"{"id":7001,"type":"电影","tmdbid":998877}"#)
    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    let verified = try XCTUnwrap(confirmation)
    let didCancel = await viewModel.cancelSubscription(confirmation: verified)
    let attempted = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    XCTAssertEqual(attempted, [7001])

    XCTAssertFalse(didCancel)
    XCTAssertEqual(preloadTask.isSubscribed, true)
  }

  @MainActor
  func testCancelSubscriptionDoesNotRefreshUnderAnotherAccount() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let persistenceSnapshot = APIServicePersistenceSnapshot.capture()
    defer { persistenceSnapshot.restore() }
    let service = APIService.isolatedTestingInstance()

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    let gate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: 998_878,
      id: 7004,
      waitFor: gate
    )
    service.replaceSessionForTesting(
      baseURL: "http://detail-header-subscription-tests.local",
      token: "account-a-token",
      currentUser: detailHeaderSubscriptionToken(userID: 1, accessToken: "account-a-token")
    )

    let detail = MediaInfo(tmdb_id: 998_878, title: "切号取消订阅", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.isSubscribed = true
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    let cancelTask = Task { @MainActor in try? await viewModel.prepareHeaderUnsubscribeConfirmation() }
    await gate.waitForWaiter()
    service.replaceSessionForTesting(
      baseURL: "http://detail-header-subscription-tests.local",
      token: "account-b-token",
      currentUser: detailHeaderSubscriptionToken(userID: 2, accessToken: "account-b-token")
    )
    await gate.open()
    let confirmation = await cancelTask.value
    XCTAssertNil(confirmation)

    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 998_878
    )
    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()
    XCTAssertEqual(lookupCount, 1)
    XCTAssertTrue(deletedSubscriptionIDs.isEmpty)
    XCTAssertTrue(deletedMediaRequests.isEmpty)
  }

  /// 复查返回的是另一来源的剧集，不能删响应里的记录，也不能按请求媒体批量删除。
  @MainActor
  func testHeaderRejectsMismatchedSubscriptionAndDisablesMetadataFallback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let detail = MediaInfo(
      douban_id: "detail-header-title-fallback-douban",
      title: "标题兜底订阅",
      type: "电影"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(confirmation)

    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()

    XCTAssertEqual(deletedSubscriptionIDs, [])
    XCTAssertTrue(deletedMediaRequests.isEmpty)
    XCTAssertEqual(preloadTask.isSubscribed, true)
    let queries = await DetailHeaderSubscriptionURLProtocol.stub.lookupQueries(
      mediaId: "detail-header-title-fallback-douban")
    XCTAssertEqual(queries, [["media_source": "douban", "mtype": "电影"]])
  }

  /// 按媒体查询只返回记录编号时，不能证明类型和来源。
  @MainActor
  func testCancelSubscriptionRejectsUnresolvedLookupEvenWithSubscriptionID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let detail = MediaInfo(
      douban_id: "detail-header-minimal-alias-douban",
      title: "原始 ID 最小响应",
      type: "电影"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.tmdbId = 998_877
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(confirmation)

    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()
    let guessedLookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 998_877
    )

    XCTAssertTrue(deletedSubscriptionIDs.isEmpty)
    XCTAssertTrue(deletedMediaRequests.isEmpty)
    XCTAssertEqual(guessedLookupCount, 0)
  }

  /// 版本未知时仍须严格核实类型和归属，不能用同号剧集的记录编号。
  @MainActor
  func testCancelSubscriptionWithUnknownBackendVersionDoesNotFallBackToSubscriptionID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    service.settingsForTesting = nil

    let detail = MediaInfo(
      douban_id: "detail-header-title-fallback-douban",
      title: "标题兜底订阅",
      type: "电影"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(confirmation)
    let queries = await DetailHeaderSubscriptionURLProtocol.stub.lookupQueries(
      mediaId: "detail-header-title-fallback-douban")
    XCTAssertEqual(queries, [["media_source": "douban", "mtype": "电影"]])

    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()

    XCTAssertEqual(deletedSubscriptionIDs, [])
    XCTAssertEqual(deletedMediaRequests.map(\.path), [])
  }

  /// 普通状态查询保留原查询身份。响应中的遗留编号只表示返回了身份信息。
  @MainActor
  func testFetchSubscriptionLookupKeepsQueryIdentityWithLegacyID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setCustomLookupPayload(
      tmdbId: 112_233,
      json: #"{"id":7201,"name":"Invalid lookup","type":"电视剧","season":1,"tmdbid":0,"mediaid":"tmdb:0"}"#
    )
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let lookup = try await service.fetchSubscriptionLookup(
      media: MediaInfo(tmdb_id: 112_233, type: "电视剧")
    )

    XCTAssertEqual(lookup?.id, 7201)
    XCTAssertEqual(lookup?.mediaId, "tmdb:112233")
    XCTAssertEqual(lookup?.isResolvedMediaId, true)
  }

  @MainActor
  func testFetchSubscriptionLookupKeepsQueryIdentityRegardlessOfResponseIdentity() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    // 这些响应形态覆盖 canonical 成对身份、空 canonical、专用 ID、遗留 `mediaid` 与负值。
    // 即使响应里提供了另一个来源的编号，查询身份也不随之改变。
    let cases: [(queryId: Int, payload: String, expectsResolvedIdentity: Bool)] = [
      (
        112_234,
        #"{"id":7202,"tmdbid":445566,"anilistid":778899,"media_source":"anilist","media_id":"778899","mediaid":"tmdb:445566"}"#,
        true
      ),
      (
        112_235,
        #"{"id":7203,"tmdbid":445567,"anilistid":778900,"media_source":"anilist","media_id":""}"#,
        true
      ),
      (
        112_236,
        #"{"id":7204,"anilistid":778901}"#,
        true
      ),
      (
        112_237,
        #"{"id":7205,"tmdbid":0,"mediaid":"tmdb:445568"}"#,
        true
      ),
      (
        112_238,
        #"{"id":7206,"tmdbid":-1,"mediaid":"tmdb:445569"}"#,
        true
      ),
      (
        112_239,
        #"{"id":7207,"name":"Minimal","type":"电视剧","season":1}"#,
        false
      ),
    ]

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    for testCase in cases {
      await DetailHeaderSubscriptionURLProtocol.stub.setCustomLookupPayload(
        tmdbId: testCase.queryId,
        json: testCase.payload
      )
    }
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    for testCase in cases {
      let lookup = try await service.fetchSubscriptionLookup(
        media: MediaInfo(tmdb_id: testCase.queryId, type: "电视剧")
      )
      XCTAssertEqual(lookup?.mediaId, "tmdb:\(testCase.queryId)")
      XCTAssertEqual(lookup?.isResolvedMediaId, testCase.expectsResolvedIdentity)
    }
  }

  @MainActor
  func testCancelSubscriptionDeletesBangumiLookupBySubscriptionIDWhenNoTMDBFallback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(
      bangumi_id: 12_345,
      title: "Bangumi 详情页取消订阅",
      type: "电影"
    )
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = preloadTask

    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    let verified = try XCTUnwrap(confirmation)
    await viewModel.cancelSubscription(confirmation: verified)

    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()

    XCTAssertEqual(deletedSubscriptionIDs, [7001])
    XCTAssertTrue(deletedMediaRequests.isEmpty)
    XCTAssertEqual(preloadTask.isSubscribed, false)
  }

  @MainActor
  func testPreloadRefreshBypassesStaleFallbackStatusCacheAfterRemoteCompletion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let tmdbMedia = MediaInfo(tmdb_id: 776_655, type: "电影")
    let cachedSubscriptionStatus = try await service.checkSubscription(media: tmdbMedia)
    XCTAssertTrue(cachedSubscriptionStatus)

    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: 776_655, id: nil)

    let preloadTask = MediaPreloadTask(
      partialMedia: MediaInfo(tmdb_id: 776_655, title: "详情页远端完成", type: "电影"),
      apiService: service
    )
    preloadTask.isSubscribed = true

    await preloadTask.refreshSubscriptionStatus()

    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 776_655
    )

    XCTAssertEqual(preloadTask.isSubscribed, false)
    XCTAssertEqual(lookupCount, 2)
  }

  @MainActor
  func testDetailReadyHandlerWaitsForBackgroundPreparation() async {
    let fullDetail = MediaInfo(tmdb_id: 776_654, title: "尚未准备完成", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: fullDetail, apiService: fixtureClient)
    preloadTask.fullDetail = fullDetail

    let viewModel = MediaDetailViewModel(
      detail: MediaInfo(title: "占位详情", type: "电影"),
      apiService: fixtureClient
    )
    viewModel.preloadTask = preloadTask

    _ = await MediaDetailView.applyReadyPreloadedDetail(
      from: preloadTask,
      to: viewModel,
      hasRefreshedSubscription: true
    )

    XCTAssertEqual(viewModel.detail.title, "占位详情")
  }

  @MainActor
  func testNewDetailRechecksAnEarlierNegativeForSameMovieAndSameSeries() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = DetailHeaderSubscriptionURLProtocol.stub
    await stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    let movie = MediaInfo(tmdb_id: 776_657, title: "同名电影", type: "电影", year: "2020")
    let series = MediaInfo(tmdb_id: 776_658, title: "同名剧集", type: "电视剧")
    let old = try await service.checkSubscription(media: movie)
    let oldList = try await service.fetchSubscriptions()
    XCTAssertFalse(old)
    XCTAssertTrue(oldList.isEmpty)
    await stub.setResolvedSubscription(tmdbId: 776_657, id: 7005)
    await stub.setSubscriptionSnapshot([
      Subscribe(id: 7006, name: "同名剧集", type: "电视剧", season: 1, tmdbid: 776_658)
    ])

    for detail in [movie, series] {
      let preload = MediaPreloadTask(partialMedia: detail, apiService: service)
      preload.fullDetail = detail
      preload.isDetailReady = true
      if detail.type == "电影" {
        _ = await preload.refreshDirectSubscription(for: detail)
        XCTAssertEqual(preload.isSubscribed, false)
      } else {
        let seasons = SubscribeSeasonViewModel(mediaInfo: detail, apiService: service)
        preload.seasonViewModel = seasons
        _ = await seasons.checkSubscriptionStatus()
        XCTAssertTrue(seasons.subscribedSeasons.isEmpty)
      }
      let model = MediaDetailViewModel(detail: detail, apiService: service)
      model.preloadTask = preload
      _ = await MediaDetailView.applyReadyPreloadedDetail(from: preload, to: model, hasRefreshedSubscription: false)
      if detail.type == "电影" { XCTAssertTrue(model.isSubscribed) }
      else { XCTAssertTrue(preload.seasonViewModel?.subscribedSeasons.contains(1) == true) }
    }
    let movies = await stub.lookupRequestCount(tmdbId: 776_657)
    let lists = await stub.subscriptionSnapshotRequestCount()
    XCTAssertEqual(movies, 2)
    XCTAssertEqual(lists, 2)
  }

  @MainActor
  func testInitialDetailSharesPreloadButActiveRefreshAndFallbackHintsReadAgain() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let stub = DetailHeaderSubscriptionURLProtocol.stub
    await stub.reset()
    await stub.setResolvedSubscription(tmdbId: 776_656, id: 7004)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    let detail = MediaInfo(tmdb_id: 776_656, title: "同名", type: "电影", year: "2020")
    let preload = MediaPreloadTask(partialMedia: detail, apiService: service)
    preload.fullDetail = detail
    preload.isDetailReady = true
    _ = await preload.refreshDirectSubscription(for: detail)
    let model = MediaDetailViewModel(detail: detail, apiService: service)
    model.preloadTask = preload
    _ = await MediaDetailView.applyReadyPreloadedDetail(from: preload, to: model, hasRefreshedSubscription: false)
    let initial = await stub.lookupRequestCount(tmdbId: 776_656)
    XCTAssertEqual(initial, 1)
    await stub.setResolvedSubscription(tmdbId: 776_656, id: nil)
    _ = try await service.checkSubscription(media: .init(tmdb_id: 776_656, title: "同名", type: "电影", year: "2021"))
    _ = try await service.checkSubscription(media: .init(tmdb_id: 776_656, title: "改名", type: "电影", year: "2020"))
    _ = await model.refreshSubscriptionStatus()
    let refreshed = await stub.lookupRequestCount(tmdbId: 776_656)
    XCTAssertEqual(refreshed, 4)
    XCTAssertEqual(preload.isSubscribed, false)

    // 即便同一个预载对象还在，第二个详情页也不能继承第一次交接的核验时间。
    await stub.setResolvedSubscription(tmdbId: 776_656, id: 7005)
    let reopened = MediaDetailViewModel(detail: detail, apiService: service)
    reopened.preloadTask = preload
    _ = await MediaDetailView.applyReadyPreloadedDetail(from: preload, to: reopened, hasRefreshedSubscription: false)
    let afterReentry = await stub.lookupRequestCount(tmdbId: 776_656)
    XCTAssertEqual(afterReentry, 5)
    XCTAssertEqual(preload.isSubscribed, true)
  }

  @MainActor
  func testDetailReadyHandlerRefreshesSubscriptionWhenPreloadCompletesAfterViewAppears()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: 776_656, id: 7004)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let tmdbMedia = MediaInfo(tmdb_id: 776_656, type: "电影")
    let cachedSubscriptionStatus = try await service.checkSubscription(media: tmdbMedia)
    XCTAssertTrue(cachedSubscriptionStatus)

    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: 776_656, id: nil)

    let fullDetail = MediaInfo(tmdb_id: 776_656, title: "详情页后完成", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: fullDetail, apiService: service)
    preloadTask.fullDetail = fullDetail
    preloadTask.isDetailReady = true
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(
      detail: MediaInfo(title: "占位详情", type: "电影"),
      apiService: service
    )
    viewModel.preloadTask = preloadTask

    let didRefreshSubscription = await MediaDetailView.applyReadyPreloadedDetail(
      from: preloadTask,
      to: viewModel,
      hasRefreshedSubscription: false
    )

    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 776_656
    )

    XCTAssertTrue(didRefreshSubscription)
    XCTAssertEqual(viewModel.detail.title, "详情页后完成")
    XCTAssertEqual(preloadTask.isSubscribed, false)
    XCTAssertEqual(lookupCount, 2)
  }

  @MainActor
  func testDetailReadyHandlerKeepsRetryPendingWhenSubscriptionRefreshFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_657
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.failLookup(tmdbId: tmdbId)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let fullDetail = MediaInfo(tmdb_id: tmdbId, title: "订阅查询失败", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: fullDetail, apiService: service)
    preloadTask.fullDetail = fullDetail
    preloadTask.isDetailReady = true
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(
      detail: MediaInfo(title: "占位详情", type: "电影"),
      apiService: service
    )
    viewModel.preloadTask = preloadTask

    let didRefreshSubscription = await MediaDetailView.applyReadyPreloadedDetail(
      from: preloadTask,
      to: viewModel,
      hasRefreshedSubscription: false
    )

    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: tmdbId
    )
    XCTAssertFalse(didRefreshSubscription)
    XCTAssertEqual(preloadTask.isSubscribed, true)
    XCTAssertEqual(lookupCount, 1)
  }

  /// 订阅状态查回来之前按钮按加载中显示；查到后结束等待。
  @MainActor
  func testDirectSubscriptionStatusPendingUntilFirstCheckSucceeds() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_658
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: tmdbId, id: 7005)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: tmdbId, title: "订阅状态晚到", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)
    XCTAssertTrue(preloadTask.isDirectSubscriptionStatusPending, "还没查过时按加载中")

    let didRefresh = await preloadTask.refreshDirectSubscription(for: detail)
    XCTAssertTrue(didRefresh)
    XCTAssertEqual(preloadTask.isSubscribed, true)
    XCTAssertFalse(preloadTask.isDirectSubscriptionStatusPending)
  }

  /// 第一次查询失败时结束等待，按钮不会一直转圈。
  @MainActor
  func testDirectSubscriptionStatusStopsPendingWhenFirstCheckFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_659
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.failLookup(tmdbId: tmdbId)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: tmdbId, title: "订阅状态查询失败", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)

    let didRefresh = await preloadTask.refreshDirectSubscription(for: detail)
    XCTAssertFalse(didRefresh)
    XCTAssertNil(preloadTask.isSubscribed)
    XCTAssertFalse(preloadTask.isDirectSubscriptionStatusPending, "查询失败后不再转圈")
  }

  /// 第一次查询被取消（例如同账号重登作废了在途请求）时也结束等待，按钮不会一直转圈。
  @MainActor
  func testDirectSubscriptionStatusStopsPendingWhenFirstCheckIsCancelled() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_660
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: tmdbId, id: 7006)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: tmdbId, title: "订阅状态查询被取消", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: service)

    let check = Task { await preloadTask.refreshDirectSubscription(for: detail) }
    check.cancel()
    let didRefresh = await check.value
    XCTAssertFalse(didRefresh)
    XCTAssertNil(preloadTask.isSubscribed, "被取消的查询不写订阅状态")
    XCTAssertFalse(preloadTask.isDirectSubscriptionStatusPending, "查询被取消后不再转圈")
  }

  /// 转场中这一页还会渲染 `PresentationTransitionRetention.duration` 那么久：
  /// 出栈清理只取消任务，头部不能从「已订阅」翻回「订阅」。
  @MainActor
  func testCancelForPopKeepsSubscribedHeaderDuringExitTransition() {
    let detail = MediaInfo(tmdb_id: 776_661, title: "已订阅电影", type: "电影")
    let preloadTask = MediaPreloadTask(partialMedia: detail, apiService: fixtureClient)
    preloadTask.isSubscribed = true

    let viewModel = MediaDetailViewModel(detail: detail, apiService: fixtureClient)
    viewModel.preloadTask = preloadTask

    viewModel.cancelForPop()

    XCTAssertTrue(viewModel.preloadTask === preloadTask, "出栈不清展示所读的预载任务")
    XCTAssertTrue(viewModel.isSubscribed)
    XCTAssertEqual(
      MediaDetailView.headerSubscribeButtonTitle(
        isSubscribed: viewModel.isSubscribed, detail: detail),
      "已订阅")
  }

  /// 首次订阅查询在途时退场：预载器在取消任务前冻结等待态，
  /// 迟到的查询结果也不能再改写展示状态。
  @MainActor
  func testReleaseNavigationFreezesPendingSubscriptionWhileRequestInFlight() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_662
    let gate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: tmdbId, id: 7007, waitFor: gate)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: tmdbId, title: "查询途中出栈", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let owner = UUID()
    let task = try XCTUnwrap(
      preloader.acquireNavigation(for: detail, owner: owner, startImmediately: false))
    XCTAssertTrue(task.isDirectSubscriptionStatusPending)

    // 查询真的在途时才出栈：冻结同步早于取消，取消也早于结果回来。
    let check = Task { await task.refreshDirectSubscription(for: detail) }
    await gate.waitForWaiter()
    preloader.releaseNavigation(
      for: detail, owner: owner, stackID: UUID(), size: CGSize(width: 1920, height: 1080))

    // 放行查询：结果回到已离场的任务，不能再把按钮写成别的样子。
    await gate.open()
    let didRefresh = await check.value
    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: tmdbId)
    XCTAssertEqual(lookupCount, 1, "查询确实发出过")
    XCTAssertFalse(didRefresh)
    XCTAssertNil(task.isSubscribed, "离场后的查询结果不写订阅状态")
    XCTAssertTrue(task.isDirectSubscriptionStatusPending, "取消前已冻结，按钮停在最后一帧")
  }

  /// 在途查询被取消后，「查过至少一次」落成 true：没有冻结值按钮这时就会停转。
  @MainActor
  func testReleaseNavigationFreezesPendingSubscriptionWhenCancelledQuerySettles() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_664
    let gate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: tmdbId, id: 7009, waitFor: gate)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: tmdbId, title: "取消收尾后仍在等", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let owner = UUID()
    let task = try XCTUnwrap(
      preloader.acquireNavigation(for: detail, owner: owner, startImmediately: false))
    XCTAssertTrue(task.isDirectSubscriptionStatusPending)

    let check = Task { await task.refreshDirectSubscription(for: detail) }
    await gate.waitForWaiter()
    preloader.releaseNavigation(
      for: detail, owner: owner, stackID: UUID(), size: CGSize(width: 1920, height: 1080))

    // 取消会直接结束这次请求；先等它收尾，再放行门控，避免响应抢在取消前面到达。
    check.cancel()
    _ = await check.value
    await gate.open()

    XCTAssertTrue(task.hasFinishedDirectSubscriptionCheck, "取消收尾确实落定了")
    XCTAssertTrue(task.isDirectSubscriptionStatusPending, "冻结值让按钮停在最后一帧")
  }

  /// 同一任务还被另一个页面持有时释放其中一个 owner：不冻结、不取消，共享任务照常收尾。
  @MainActor
  func testReleasingOneOwnerDoesNotFreezeSharedPreloadTask() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 776_663
    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: tmdbId, id: 7008)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let detail = MediaInfo(tmdb_id: tmdbId, title: "两个页面共用", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let firstOwner = UUID()
    let secondOwner = UUID()
    let task = try XCTUnwrap(
      preloader.acquireNavigation(for: detail, owner: firstOwner, startImmediately: false))
    XCTAssertTrue(
      preloader.acquireNavigation(for: detail, owner: secondOwner, startImmediately: false) === task,
      "同一媒体共用一份预载任务")

    preloader.releaseNavigation(
      for: detail, owner: firstOwner, stackID: UUID(), size: CGSize(width: 1920, height: 1080))

    // 仍被另一个 owner 持有：取消的查询收尾照常落定，不能被冻结挡住。
    let check = Task { await task.refreshDirectSubscription(for: detail) }
    check.cancel()
    _ = await check.value
    XCTAssertFalse(task.isDirectSubscriptionStatusPending, "共享任务不能被冻结")
  }

  @MainActor
  func testSubscriptionUpdateRefreshesPinnedPreloadTaskWithoutRefreshingPosterWallCache()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let preloader = MediaPreloader(apiService: service)
    preloader.clearAll()
    defer { preloader.clearAll() }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let pinnedGate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: 661_001,
      id: nil,
      waitFor: pinnedGate
    )

    let pinnedMedia = MediaInfo(
      tmdb_id: 661_001,
      title: "当前详情页",
      type: "电影"
    )
    let posterWallMedia = MediaInfo(
      tmdb_id: 661_002,
      title: "海报墙缓存",
      type: "电影"
    )

    preloader.preload(for: pinnedMedia).cancel()
    preloader.preload(for: posterWallMedia).cancel()
    preloader.pin(key: pinnedMedia.id)

    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)

    await pinnedGate.waitForWaiter()
    try await Task.sleep(nanoseconds: 50_000_000)
    await pinnedGate.open()

    let pinnedLookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 661_001
    )
    let posterWallLookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 661_002
    )

    XCTAssertEqual(pinnedLookupCount, 1)
    XCTAssertEqual(posterWallLookupCount, 0)
  }

  @MainActor
  func testCheckSubscriptionAcceptsMinimalSubscriptionPayload() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setMinimalSubscriptionPayload(tmdbId: 554_433)
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let status = try await service.checkSubscription(
      media: MediaInfo(tmdb_id: 554_433, type: "电视剧")
    )

    XCTAssertTrue(status)
  }

  @MainActor
  func testSubscriptionMutationClearsCachedStatusAndSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let tmdbId = 884_422
    let subscriptionId = 9301
    let media = MediaInfo(tmdb_id: tmdbId, type: "电视剧")

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(
      tmdbId: tmdbId,
      id: subscriptionId
    )
    await DetailHeaderSubscriptionURLProtocol.stub.setSubscriptionSnapshot([
      Subscribe(id: subscriptionId, name: "缓存失效订阅", type: "电视剧", season: 1, tmdbid: tmdbId)
    ])
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let cachedStatus = try await service.checkSubscription(media: media)
    let cachedSubscriptions = try await service.fetchSubscriptions(forceRefresh: true)

    XCTAssertTrue(cachedStatus)
    XCTAssertEqual(cachedSubscriptions.map(\.id), [subscriptionId])

    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(tmdbId: tmdbId, id: nil)
    await DetailHeaderSubscriptionURLProtocol.stub.setSubscriptionSnapshot([])

    let didDelete = try await service.deleteSubscription(id: subscriptionId)

    XCTAssertTrue(didDelete)
    let deletedSubscriptionIDs = await DetailHeaderSubscriptionURLProtocol.stub.deletedSubscriptionIDs()
    XCTAssertEqual(deletedSubscriptionIDs, [subscriptionId])

    let refreshedStatus = try await service.checkSubscription(media: media)
    let refreshedSubscriptions = try await service.fetchSubscriptions()
    let lookupRequestCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: tmdbId
    )

    XCTAssertFalse(refreshedStatus)
    XCTAssertTrue(refreshedSubscriptions.isEmpty)
    XCTAssertEqual(lookupRequestCount, 2)
  }

  @MainActor
  func testCheckSubscriptionRetriesWhenGenerationChangesBeforeResponseReturns() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    let gate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: 665_544,
      id: 9101,
      waitFor: gate
    )
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(
      tmdbId: 665_544,
      id: nil
    )
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let media = MediaInfo(tmdb_id: 665_544, type: "电影")
    let staleCheck = Task {
      try await service.checkSubscription(media: media)
    }
    await gate.waitForWaiter()

    _ = try await service.deleteSubscription(id: 9101)
    await gate.open()

    let status = try await staleCheck.value
    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 665_544
    )

    XCTAssertFalse(status)
    XCTAssertEqual(lookupCount, 2)
  }

  @MainActor
  func testForcedSubscriptionStatusRefreshPreventsOlderResponseFromReplacingCache() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    let staleGate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: 665_545,
      id: nil,
      waitFor: staleGate
    )
    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: 665_545,
      id: 9102
    )
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let media = MediaInfo(tmdb_id: 665_545, type: "电影")
    let staleCheck = Task {
      try await service.checkSubscription(media: media)
    }
    await staleGate.waitForWaiter()

    let refreshedStatus = try await service.checkSubscription(
      media: media,
      forceRefresh: true
    )
    await staleGate.open()

    // 被取代的旧请求不能返回自己的旧结果，而是跟随同 key 的最新结果。
    let staleCallerStatus = try await staleCheck.value
    XCTAssertTrue(staleCallerStatus)

    let cachedStatus = try await service.checkSubscription(media: media)
    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 665_545
    )

    XCTAssertTrue(refreshedStatus)
    XCTAssertTrue(cachedStatus)
    XCTAssertEqual(lookupCount, 2)
  }

  @MainActor
  func testCachedSubscriptionReadDoesNotCancelForcedRefresh() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    let refreshGate = DetailHeaderSubscriptionAsyncGate()
    await DetailHeaderSubscriptionURLProtocol.stub.setResolvedSubscription(
      tmdbId: 665_546,
      id: nil
    )
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)

    let media = MediaInfo(tmdb_id: 665_546, type: "电影")
    let initialStatus = try await service.checkSubscription(media: media)
    XCTAssertFalse(initialStatus)

    await DetailHeaderSubscriptionURLProtocol.stub.enqueueResolvedSubscription(
      tmdbId: 665_546,
      id: 9103,
      waitFor: refreshGate
    )
    let forcedRefresh = Task {
      try await service.checkSubscription(media: media, forceRefresh: true)
    }
    await refreshGate.waitForWaiter()

    let statusDuringRefresh = try await service.checkSubscription(media: media)
    XCTAssertFalse(statusDuringRefresh)
    await refreshGate.open()
    let refreshedStatus = try await forcedRefresh.value
    let cachedStatus = try await service.checkSubscription(media: media)
    XCTAssertTrue(refreshedStatus)
    XCTAssertTrue(cachedStatus)

    let lookupCount = await DetailHeaderSubscriptionURLProtocol.stub.lookupRequestCount(
      tmdbId: 665_546
    )
    XCTAssertEqual(lookupCount, 2)
  }

  @MainActor
  func testDeleteSubscriptionEncodesMediaIdAsSinglePathSegment() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(DetailHeaderSubscriptionURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = DetailHeaderSubscriptionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await DetailHeaderSubscriptionURLProtocol.stub.reset()
    service.baseURLForTesting = "http://detail-header-subscription-tests.local"
    configureDetailHeaderSubscriptionAccess(service)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let success = try await service.deleteSubscription(
      mediaId: "custom:abc/def value",
      season: nil
    )

    let deletedMediaRequests = await DetailHeaderSubscriptionURLProtocol.stub.deletedMediaRequests()
    XCTAssertTrue(success)
    XCTAssertEqual(deletedMediaRequests.map(\.absoluteString), [
      "http://detail-header-subscription-tests.local/api/v1/subscribe/media/abc%2Fdef%20value?media_source=custom"
    ])
  }

  @MainActor
  func testSubscribedHeaderActionShowsUnsubscribeConfirmation() {
    var didShowUnsubscribeConfirm = false
    var didStartSubscribe = false

    MediaDetailView.performHeaderSubscribeAction(
      isSubscribed: true,
      showUnsubscribeConfirm: {
        didShowUnsubscribeConfirm = true
      },
      startSubscribe: {
        didStartSubscribe = true
      }
    )

    XCTAssertTrue(didShowUnsubscribeConfirm)
    XCTAssertFalse(didStartSubscribe)
  }

  @MainActor
  func testMovieHeaderSubscribeTitleOnlyShowsSubscriptionState() {
    let detail = MediaInfo(title: "电影", type: "电影")

    XCTAssertEqual(MediaDetailView.headerSubscribeButtonTitle(isSubscribed: false, detail: detail), "订阅")
    XCTAssertEqual(MediaDetailView.headerSubscribeButtonTitle(isSubscribed: true, detail: detail), "已订阅")
  }

  @MainActor
  func testSubscribedHeaderActionSkipsUnsubscribeConfirmationWhenRefreshFindsRemoteCompletion()
    async
  {
    var didRefresh = false
    var didShowUnsubscribeConfirm = false
    var didStartSubscribe = false

    await MediaDetailView.performHeaderSubscribeAction(
      isSubscribed: true,
      refreshSubscribedState: {
        didRefresh = true
        return false
      },
      showUnsubscribeConfirm: {
        didShowUnsubscribeConfirm = true
      },
      startSubscribe: {
        didStartSubscribe = true
      }
    )

    XCTAssertTrue(didRefresh)
    XCTAssertFalse(didShowUnsubscribeConfirm)
    XCTAssertFalse(didStartSubscribe)
  }

  @MainActor
  func testUnsubscribedHeaderActionSkipsActionWhenRefreshFindsExistingSubscription()
    async
  {
    var didRefresh = false
    var didShowUnsubscribeConfirm = false
    var didStartSubscribe = false

    await MediaDetailView.performHeaderSubscribeAction(
      isSubscribed: false,
      refreshSubscribedState: {
        didRefresh = true
        return true
      },
      showUnsubscribeConfirm: {
        didShowUnsubscribeConfirm = true
      },
      startSubscribe: {
        didStartSubscribe = true
      }
    )

    XCTAssertTrue(didRefresh)
    XCTAssertFalse(didShowUnsubscribeConfirm)
    XCTAssertFalse(didStartSubscribe)
  }

  @MainActor
  func testUnsubscribedHeaderActionStartsSubscribeFlowAfterRefreshConfirmsMissingSubscription()
    async
  {
    var didRefresh = false
    var didShowUnsubscribeConfirm = false
    var didStartSubscribe = false

    await MediaDetailView.performHeaderSubscribeAction(
      isSubscribed: false,
      refreshSubscribedState: {
        didRefresh = true
        return false
      },
      showUnsubscribeConfirm: {
        didShowUnsubscribeConfirm = true
      },
      startSubscribe: {
        didStartSubscribe = true
      }
    )

    XCTAssertTrue(didRefresh)
    XCTAssertFalse(didShowUnsubscribeConfirm)
    XCTAssertTrue(didStartSubscribe)
  }

  @MainActor
  func testHeaderActionSkipsActionWhenRefreshFails()
    async
  {
    var didRefresh = false
    var didShowUnsubscribeConfirm = false
    var didStartSubscribe = false

    await MediaDetailView.performHeaderSubscribeAction(
      isSubscribed: true,
      refreshSubscribedState: {
        didRefresh = true
        return nil
      },
      showUnsubscribeConfirm: {
        didShowUnsubscribeConfirm = true
      },
      startSubscribe: {
        didStartSubscribe = true
      }
    )

    XCTAssertTrue(didRefresh)
    XCTAssertFalse(didShowUnsubscribeConfirm)
    XCTAssertFalse(didStartSubscribe)
  }

  @MainActor
  func testSeasonSubscribeSectionExplainsMissingSeasonsWithFixedHeaderTitle() {
    let detail = MediaInfo(title: "无分季剧集", type: "电视剧")

    XCTAssertTrue(
      MediaDetailView.isSeasonInformationUnavailable(
        canSubscribeMedia: true,
        detail: detail,
        isSeasonDataLoaded: true,
        seasonCount: 0,
        hasSeasonLoadError: false
      )
    )
    XCTAssertTrue(
      MediaDetailView.shouldShowSeasonSubscriptionSection(canSubscribeMedia: true, detail: detail)
    )
    XCTAssertEqual(
      MediaDetailView.headerSubscribeButtonTitle(isSubscribed: false, detail: detail),
      "分季订阅"
    )
  }

  @MainActor
  func testSeasonSubscribeSectionStaysVisibleWhenSeasonLoadFails() {
    let detail = MediaInfo(title: "分季加载失败剧集", type: "电视剧")

    XCTAssertFalse(
      MediaDetailView.isSeasonInformationUnavailable(
        canSubscribeMedia: true,
        detail: detail,
        isSeasonDataLoaded: true,
        seasonCount: 0,
        hasSeasonLoadError: true
      )
    )
    XCTAssertTrue(
      MediaDetailView.shouldShowSeasonSubscriptionSection(canSubscribeMedia: true, detail: detail)
    )
    XCTAssertEqual(
      MediaDetailView.headerSubscribeButtonTitle(isSubscribed: false, detail: detail),
      "分季订阅"
    )
  }

  @MainActor
  func testSeasonSubscribeSectionStaysVisibleAfterLoadErrorBannerIsDismissed() {
    let detail = MediaInfo(title: "分季错误提示关闭剧集", type: "电视剧")
    let seasonViewModel = SubscribeSeasonViewModel(mediaInfo: detail, apiService: fixtureClient)
    seasonViewModel.seasonLoadError = "分季信息加载失败"
    seasonViewModel.errorMessage = "网络错误"

    seasonViewModel.errorMessage = nil

    XCTAssertTrue(seasonViewModel.hasSeasonLoadError)
    XCTAssertTrue(
      MediaDetailView.shouldShowSeasonSubscriptionSection(canSubscribeMedia: true, detail: detail)
    )
    XCTAssertFalse(
      MediaDetailView.isSeasonInformationUnavailable(
        canSubscribeMedia: true,
        detail: detail,
        isSeasonDataLoaded: true,
        seasonCount: 0,
        hasSeasonLoadError: seasonViewModel.hasSeasonLoadError
      )
    )
  }

  @MainActor
  func testSeasonSubscribeSectionStaysVisibleWhileLoadingOrWhenSeasonsExist() {
    let detail = MediaInfo(title: "有分季剧集", type: "电视剧")

    XCTAssertTrue(
      MediaDetailView.shouldShowSeasonSubscriptionSection(canSubscribeMedia: true, detail: detail)
    )
    XCTAssertTrue(
      MediaDetailView.shouldShowSeasonSubscriptionSection(canSubscribeMedia: true, detail: detail)
    )
    XCTAssertEqual(
      MediaDetailView.headerSubscribeButtonTitle(isSubscribed: false, detail: detail),
      "分季订阅"
    )
  }

  /// 默认详情入口等 TMDB 目标期间，来源页的共享预载可能已经把来源分季拉回来；
  /// 这时按钮不能停转，否则目标页重新加载分季时会变成「加载完又加载」两次变化。
  @MainActor
  func testHeaderSubscribeKeepsSpinningWhileAwaitingDetailTargetEvenIfSeasonDataLoaded() {
    XCTAssertTrue(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: false,
        isEntryLoading: true,
        isAwaitingDetailTarget: true,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: false,
        isSeasonDataLoaded: true,
        hasSeasonLoadError: false,
        isDetailFailed: false
      )
    )
  }

  @MainActor
  func testHeaderSubscribeLoadingIconFollowsSeasonAndFailureStates() {
    let base = (
      isDirect: false,
      isEntryLoading: false,
      isAwaitingDetailTarget: false,
      isDirectSubscriptionStatusPending: false,
      isSeasonLoading: false,
      isSeasonDataLoaded: true,
      hasSeasonLoadError: false,
      isDetailFailed: false
    )
    // 不等目标、分季已加载：定稿
    XCTAssertFalse(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: base.isDirect,
        isEntryLoading: base.isEntryLoading,
        isAwaitingDetailTarget: base.isAwaitingDetailTarget,
        isDirectSubscriptionStatusPending: base.isDirectSubscriptionStatusPending,
        isSeasonLoading: base.isSeasonLoading,
        isSeasonDataLoaded: base.isSeasonDataLoaded,
        hasSeasonLoadError: base.hasSeasonLoadError,
        isDetailFailed: base.isDetailFailed
      )
    )
    // 分季加载中：转圈
    XCTAssertTrue(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: false,
        isEntryLoading: false,
        isAwaitingDetailTarget: false,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: true,
        isSeasonDataLoaded: false,
        hasSeasonLoadError: false,
        isDetailFailed: false
      )
    )
    // 分季加载失败：不转，显示警告图标
    XCTAssertFalse(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: false,
        isEntryLoading: false,
        isAwaitingDetailTarget: false,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: false,
        isSeasonDataLoaded: false,
        hasSeasonLoadError: true,
        isDetailFailed: false
      )
    )
    // 等目标期间来源详情失败：不代表目标会失败，继续转圈
    XCTAssertTrue(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: false,
        isEntryLoading: true,
        isAwaitingDetailTarget: true,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: false,
        isSeasonDataLoaded: true,
        hasSeasonLoadError: false,
        isDetailFailed: true
      )
    )
    // 目标落定后详情仍失败：停转，显示失败提示
    XCTAssertFalse(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: false,
        isEntryLoading: true,
        isAwaitingDetailTarget: false,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: false,
        isSeasonDataLoaded: true,
        hasSeasonLoadError: false,
        isDetailFailed: true
      )
    )
    // 直订：页面加载中、订阅状态查询中分别转圈，都完成后定稿
    XCTAssertTrue(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: true,
        isEntryLoading: true,
        isAwaitingDetailTarget: false,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: false,
        isSeasonDataLoaded: false,
        hasSeasonLoadError: false,
        isDetailFailed: false
      )
    )
    XCTAssertTrue(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: true,
        isEntryLoading: false,
        isAwaitingDetailTarget: false,
        isDirectSubscriptionStatusPending: true,
        isSeasonLoading: false,
        isSeasonDataLoaded: false,
        hasSeasonLoadError: false,
        isDetailFailed: false
      )
    )
    XCTAssertFalse(
      MediaDetailView.headerSubscribeShowsLoadingIcon(
        isDirect: true,
        isEntryLoading: false,
        isAwaitingDetailTarget: false,
        isDirectSubscriptionStatusPending: false,
        isSeasonLoading: false,
        isSeasonDataLoaded: true,
        hasSeasonLoadError: false,
        isDetailFailed: false
      )
    )
  }

  /// 嵌套 seasonViewModel 的加载态变化必须冒泡到 MediaPreloadTask，详情页顶部按钮才会刷新。
  @MainActor
  func testPreloadTaskForwardsSeasonViewModelChanges() {
    let detail = MediaInfo(tmdb_id: 100_083, title: "转发观察", type: "电视剧")
    let task = MediaPreloadTask(partialMedia: detail, apiService: nil)
    let season = SubscribeSeasonViewModel(mediaInfo: detail, apiService: fixtureClient)
    task.seasonViewModel = season

    let forwarded = expectation(description: "seasonViewModel 变化转发到 preloadTask")
    let cancellable = task.objectWillChange.sink { _ in forwarded.fulfill() }
    defer { cancellable.cancel() }
    season.isLoading = true
    wait(for: [forwarded], timeout: 1)
  }

  func testOtherInfoOnlyDependsOnSubscribeAndSearchActions() {
    XCTAssertTrue(
      MediaDetailView.shouldShowOtherInfo(
        canSubscribeMedia: false,
        canSearchResources: false
      )
    )
    XCTAssertFalse(
      MediaDetailView.shouldShowOtherInfo(
        canSubscribeMedia: true,
        canSearchResources: false
      )
    )
    XCTAssertFalse(
      MediaDetailView.shouldShowOtherInfo(
        canSubscribeMedia: false,
        canSearchResources: true
      )
    )
  }

  @MainActor
  func testSeasonSubscribeSectionStaysVisibleWhileRetryingAfterLoadError() {
    let detail = MediaInfo(title: "重试分季剧集", type: "电视剧")

    XCTAssertTrue(
      MediaDetailView.shouldShowSeasonSubscriptionSection(canSubscribeMedia: true, detail: detail)
    )
    XCTAssertFalse(
      MediaDetailView.isSeasonInformationUnavailable(
        canSubscribeMedia: true,
        detail: detail,
        isSeasonDataLoaded: true,
        seasonCount: 0,
        hasSeasonLoadError: false,
        isSeasonLoading: true
      )
    )
  }

  @MainActor
  func testUnsubscribedHeaderActionStartsSubscribeFlow() {
    var didShowUnsubscribeConfirm = false
    var didStartSubscribe = false

    MediaDetailView.performHeaderSubscribeAction(
      isSubscribed: false,
      showUnsubscribeConfirm: {
        didShowUnsubscribeConfirm = true
      },
      startSubscribe: {
        didStartSubscribe = true
      }
    )

    XCTAssertFalse(didShowUnsubscribeConfirm)
    XCTAssertTrue(didStartSubscribe)
  }

  @MainActor
  private func configureDetailHeaderSubscriptionAccess(_ service: APIService) {
    let user = detailHeaderSubscriptionToken(userID: 1, accessToken: "detail-header-subscription-token")
    service.replaceSessionForTesting(baseURL: service.baseURL, token: user.access_token, currentUser: user)
  }

  @MainActor
  private func detailHeaderSubscriptionToken(userID: Int, accessToken: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: [
        UserPermissionKey.discovery.rawValue: true,
        UserPermissionKey.search.rawValue: true,
        UserPermissionKey.subscribe.rawValue: true,
        UserPermissionKey.manage.rawValue: false,
      ],
      user_id: userID,
      user_name: "detail-header-\(userID)",
      avatar: nil
    )
  }
}

private struct DetailHeaderSubscriptionServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let serverURLDefaults: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?

  @MainActor
  static func capture(service: APIService) -> DetailHeaderSubscriptionServiceSnapshot {
    DetailHeaderSubscriptionServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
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

    if let serverURLDefaults {
      UserDefaults.standard.set(serverURLDefaults, forKey: "serverURL")
    } else {
      UserDefaults.standard.removeObject(forKey: "serverURL")
    }
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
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
    if let defaultsValue {
      UserDefaults.standard.set(defaultsValue, forKey: account)
    } else {
      UserDefaults.standard.removeObject(forKey: account)
    }
  }
}

private struct DetailHeaderSubscriptionQueuedStatus: Sendable {
  let tmdbId: Int
  let id: Int?
  let gate: DetailHeaderSubscriptionAsyncGate?
}

private actor DetailHeaderSubscriptionAsyncGate {
  private var isOpen = false
  private var waiterCount = 0
  private var waitContinuations: [CheckedContinuation<Void, Never>] = []
  private var waiterContinuations: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    waiterCount += 1
    waiterContinuations.forEach { $0.resume() }
    waiterContinuations.removeAll()

    guard !isOpen else { return }
    await withCheckedContinuation { continuation in
      waitContinuations.append(continuation)
    }
  }

  func waitForWaiter() async {
    guard waiterCount == 0 else { return }
    await withCheckedContinuation { continuation in
      waiterContinuations.append(continuation)
    }
  }

  func open() {
    isOpen = true
    waitContinuations.forEach { $0.resume() }
    waitContinuations.removeAll()
    waiterContinuations.forEach { $0.resume() }
    waiterContinuations.removeAll()
  }
}

private actor DetailHeaderSubscriptionURLProtocolStub {
  private var resolvedSubscriptionsByTMDBID: [Int: Int?] = [:]
  private var queuedStatusesByTMDBID: [Int: [DetailHeaderSubscriptionQueuedStatus]] = [:]
  private var lookupCountsByTMDBID: [Int: Int] = [:]
  private var lookupQueriesByMediaID: [String: [[String: String]]] = [:]
  private var failedLookupTMDBIDs: Set<Int> = []
  private var minimalPayloadTMDBIDs: Set<Int> = []
  private var customLookupPayloadsByTMDBID: [Int: String] = [:]
  private var deletedIDs: [Int] = []
  private var mediaDeleteRequests: [DetailHeaderSubscriptionMediaDeleteRequest] = []
  private var subscriptionSnapshot: [Subscribe] = []
  private var subscriptionSnapshotGate: DetailHeaderSubscriptionAsyncGate?
  private var subscriptionSnapshotRequests = 0
  private var deleteSucceeds = true

  func reset() {
    resolvedSubscriptionsByTMDBID = [
      776_655: 7002,
      998_877: 7001,
    ]
    queuedStatusesByTMDBID.removeAll()
    lookupCountsByTMDBID.removeAll()
    lookupQueriesByMediaID.removeAll()
    failedLookupTMDBIDs.removeAll()
    minimalPayloadTMDBIDs.removeAll()
    customLookupPayloadsByTMDBID.removeAll()
    deletedIDs.removeAll()
    mediaDeleteRequests.removeAll()
    subscriptionSnapshot.removeAll()
    subscriptionSnapshotGate = nil
    subscriptionSnapshotRequests = 0
    deleteSucceeds = true
  }

  func setMinimalSubscriptionPayload(tmdbId: Int) {
    resolvedSubscriptionsByTMDBID[tmdbId] = 7003
    minimalPayloadTMDBIDs.insert(tmdbId)
  }

  func setResolvedSubscription(tmdbId: Int, id: Int?) {
    resolvedSubscriptionsByTMDBID[tmdbId] = id
  }

  func setDeleteSucceeds(_ succeeds: Bool) {
    deleteSucceeds = succeeds
  }

  func failLookup(tmdbId: Int) {
    failedLookupTMDBIDs.insert(tmdbId)
  }

  func setCustomLookupPayload(tmdbId: Int, json: String) {
    customLookupPayloadsByTMDBID[tmdbId] = json
  }

  func setSubscriptionSnapshot(_ subscriptions: [Subscribe]) {
    subscriptionSnapshot = subscriptions
  }

  func setSubscriptionSnapshotGate(_ gate: DetailHeaderSubscriptionAsyncGate?) {
    subscriptionSnapshotGate = gate
  }

  func subscriptionSnapshotRequestCount() -> Int {
    subscriptionSnapshotRequests
  }

  func enqueueResolvedSubscription(
    tmdbId: Int,
    id: Int?,
    waitFor gate: DetailHeaderSubscriptionAsyncGate? = nil
  ) {
    queuedStatusesByTMDBID[tmdbId, default: []].append(
      DetailHeaderSubscriptionQueuedStatus(tmdbId: tmdbId, id: id, gate: gate)
    )
  }

  func lookupRequestCount(tmdbId: Int) -> Int {
    lookupCountsByTMDBID[tmdbId, default: 0]
  }

  func lookupQueries(mediaId: String) -> [[String: String]] {
    lookupQueriesByMediaID[mediaId, default: []]
  }

  func deletedSubscriptionIDs() -> [Int] {
    deletedIDs
  }

  func deletedMediaRequests() -> [DetailHeaderSubscriptionMediaDeleteRequest] {
    mediaDeleteRequests
  }

  func response(for request: URLRequest) async throws -> DetailHeaderSubscriptionStubResponse {
    guard let url = request.url else { throw URLError(.badURL) }
    let path = url.path
    let method = request.httpMethod ?? "GET"

    if method == "GET", path == "/api/v1/subscribe/" || path == "/api/v1/subscribe" {
      subscriptionSnapshotRequests += 1
      if let subscriptionSnapshotGate {
        await subscriptionSnapshotGate.wait()
      }
      return DetailHeaderSubscriptionStubResponse(
        statusCode: 200, data: try SubscribeResponseFixture.data(for: subscriptionSnapshot))
    }

    if method == "GET", path.hasPrefix("/api/v1/subscribe/media/") {
      let mediaId = url.lastPathComponent
      let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      let query = Dictionary(
        uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") }
      )
      lookupQueriesByMediaID[mediaId, default: []].append(query)
      let mediaSource = query["media_source"]

      if mediaSource == "douban" {
        if mediaId.contains("detail-header-title-fallback-douban"),
          let id = resolvedSubscriptionsByTMDBID[998_877] ?? nil
        {
          return try jsonResponse(#"{"id":\#(id),"name":"标题兜底订阅","type":"电视剧","season":1,"tmdbid":998877}"#)
        }
        if mediaId.contains("detail-header-minimal-alias-douban"),
          let id = resolvedSubscriptionsByTMDBID[998_877] ?? nil
        {
          return try jsonResponse(#"{"id":\#(id)}"#)
        }
        return try jsonResponse("{}")
      }

      if mediaSource == "bangumi" {
        if mediaId == "12345",
          let id = resolvedSubscriptionsByTMDBID[998_877] ?? nil
        {
          return try jsonResponse(#"{"id":\#(id),"name":"Bangumi 订阅","type":"电影","bangumiid":12345}"#)
        }
        return try jsonResponse("{}")
      }

      let tmdbId = (mediaSource == "themoviedb" || mediaSource == "tmdb")
        ? Int(mediaId)
        : nil
      if let tmdbId {
        lookupCountsByTMDBID[tmdbId, default: 0] += 1
        if failedLookupTMDBIDs.contains(tmdbId) {
          throw URLError(.notConnectedToInternet)
        }
        if let customPayload = customLookupPayloadsByTMDBID[tmdbId] {
          return try jsonResponse(customPayload)
        }
        if var queuedStatuses = queuedStatusesByTMDBID[tmdbId],
          !queuedStatuses.isEmpty
        {
          let queuedStatus = queuedStatuses.removeFirst()
          queuedStatusesByTMDBID[tmdbId] = queuedStatuses
          if let gate = queuedStatus.gate {
            await gate.wait()
          }
          if let id = queuedStatus.id {
            return try jsonResponse(#"{"id":\#(id),"name":"详情页取消订阅","type":"电视剧","season":1,"tmdbid":\#(queuedStatus.tmdbId)}"#)
          }
          return try jsonResponse("{}")
        }
      }
      if let tmdbId, let id = resolvedSubscriptionsByTMDBID[tmdbId] ?? nil {
        if minimalPayloadTMDBIDs.contains(tmdbId) {
          return try jsonResponse(#"{"id":\#(id)}"#)
        }
        return try jsonResponse(#"{"id":\#(id),"name":"详情页取消订阅","type":"电视剧","season":1,"tmdbid":\#(tmdbId)}"#)
      }
      return try jsonResponse("{}")
    }

    if method == "DELETE",
      path.hasPrefix("/api/v1/subscribe/"),
      !path.hasPrefix("/api/v1/subscribe/media/"),
      let id = path.split(separator: "/").last.flatMap({ Int($0) })
    {
      if deleteSucceeds,
        let tmdbId = resolvedSubscriptionsByTMDBID.first(where: { $0.value == id })?.key
      {
        resolvedSubscriptionsByTMDBID[tmdbId] = nil
      }
      deletedIDs.append(id)
      return try jsonResponse(#"{"success":\#(deleteSucceeds)}"#)
    }

    if method == "DELETE", path.hasPrefix("/api/v1/subscribe/media/") {
      let mediaId = url.lastPathComponent
      let mediaSource = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?
        .first(where: { $0.name == "media_source" })?
        .value
      if deleteSucceeds,
        mediaSource == "themoviedb" || mediaSource == "tmdb",
        let tmdbId = Int(mediaId)
      {
        resolvedSubscriptionsByTMDBID[tmdbId] = nil
      } else if deleteSucceeds, mediaSource == "douban",
        mediaId.contains("detail-header-title-fallback-douban")
          || mediaId.contains("detail-header-minimal-alias-douban")
      {
        // 后端按身份匹配删除：这两个豆瓣身份背后映射的订阅也必须一并消失，
        // 否则删除后的状态复查会重新读到同一家订阅。
        resolvedSubscriptionsByTMDBID[998_877] = nil
      }
      mediaDeleteRequests.append(
        DetailHeaderSubscriptionMediaDeleteRequest(
          path: path,
          query: url.query,
          absoluteString: url.absoluteString
        )
      )
      return try jsonResponse(#"{"success":\#(deleteSucceeds)}"#)
    }

    throw URLError(.badServerResponse)
  }

  private func jsonResponse(_ json: String) throws -> DetailHeaderSubscriptionStubResponse {
    guard let data = json.data(using: .utf8) else {
      throw URLError(.badServerResponse)
    }
    return DetailHeaderSubscriptionStubResponse(statusCode: 200, data: data)
  }

  private func jsonResponse<T: Encodable>(_ value: T) throws -> DetailHeaderSubscriptionStubResponse {
    let data = try JSONEncoder().encode(value)
    return DetailHeaderSubscriptionStubResponse(statusCode: 200, data: data)
  }
}

private struct DetailHeaderSubscriptionStubResponse {
  let statusCode: Int
  let data: Data
}

private struct DetailHeaderSubscriptionMediaDeleteRequest: Equatable {
  let path: String
  let query: String?
  let absoluteString: String
}

private final class DetailHeaderSubscriptionURLProtocol: URLProtocol {
  static let stub = DetailHeaderSubscriptionURLProtocolStub()

  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "detail-header-subscription-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = DetailHeaderSubscriptionURLProtocolTaskContext(
      request: request,
      clientBox: DetailHeaderSubscriptionURLProtocolClientBox(
        protocolInstance: self,
        client: client
      )
    )

    loadingTask = DetailHeaderSubscriptionURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: DetailHeaderSubscriptionURLProtocolTaskContext)
    -> Task<Void, Never>
  {
    Task {
      do {
        let stubResponse = try await DetailHeaderSubscriptionURLProtocol.stub.response(
          for: context.request)
        guard !Task.isCancelled else { return }
        context.clientBox.succeed(request: context.request, stubResponse: stubResponse)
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

private final class DetailHeaderSubscriptionURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: DetailHeaderSubscriptionURLProtocolClientBox

  init(request: URLRequest, clientBox: DetailHeaderSubscriptionURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class DetailHeaderSubscriptionURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(request: URLRequest, stubResponse: DetailHeaderSubscriptionStubResponse) {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: stubResponse.statusCode,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
      )
    else {
      fail(URLError(.badServerResponse))
      return
    }

    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: stubResponse.data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}
