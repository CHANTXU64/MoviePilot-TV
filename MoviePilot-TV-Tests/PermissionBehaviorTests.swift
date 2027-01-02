import XCTest

@testable import MoviePilot_TV

@MainActor
final class PermissionVisibleEntryTests: XCTestCase {
  func testVisibleTabsExposeEntryForEachGrantedPermission() {
    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: permissionBehaviorToken(granted: [.discovery])),
      [.search, .recommend, .explore, .system]
    )
    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: permissionBehaviorToken(granted: [.search])),
      [.search, .system]
    )
    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: permissionBehaviorToken(granted: [.subscribe])),
      [.subscriptions, .system]
    )
    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: permissionBehaviorToken(granted: [.library])),
      [.home, .system]
    )
    XCTAssertEqual(
      ContentViewModel.visibleTabs(for: permissionBehaviorToken(granted: [.manage])),
      [.status, .system]
    )
  }

  func testMediaContextMenuSubscribeAndSearchEntriesArePermissionGuardedInSource() throws {
    let source = try permissionBehaviorSource("MoviePilot-TV/Views/Components/MediaContextMenu.swift")

    XCTAssertTrue(
      source.contains(
        "if apiService.accessPolicy.canViewShares, !item.isCollection, item.type != \"音乐\", let share = item.subscribeShare"
      ),
      "长按菜单“复用订阅”只对有订阅分享权限的非合集、非音乐条目显示。"
    )
    XCTAssertTrue(source.contains("if !item.isCollection {"), "合集不应显示订阅或搜索入口。")
    let gate = try XCTUnwrap(source.range(of: "if canSubscribeMedia, item.type != \"音乐\" {"))
    let end = try XCTUnwrap(source[gate.upperBound...].range(of: "\n      }"))
    XCTAssertTrue(
      containsTokensInOrder(source[gate.upperBound..<end.lowerBound], [
        "let subscribed = subscriptionHandler.isSubscribedForMenu(subscribeItem)",
        "Button {", "subscriptionHandler.handleSubscribe(", "expectedSubscribed: subscribed",
      ]),
      "订阅菜单应在权限判断内读取状态，并将显示时的意图交给订阅处理器。"
    )
    XCTAssertTrue(
      source.contains("if canSearchResources {\n        Button"),
      "长按菜单“搜索资源”必须在 search 权限门之后。"
    )
  }

  func testHomeRecentMediaSearchEntryRequiresSearchPermissionInSource() throws {
    let source = try permissionBehaviorSource("MoviePilot-TV/Views/Pages/HomeView.swift")
    // 「最近添加」和「继续观看」共用这个菜单组件。门必须紧贴按钮：只查「按钮之前某处出现过
    // accessPolicy.canSearchResources」会被组件自己的计算属性定义满足，删掉门也照样通过。
    XCTAssertTrue(
      source.contains(
        "private var canSearchResources: Bool {\n    apiService.accessPolicy.canSearchResources\n  }"),
      "首页媒体卡菜单的搜索门必须来自 search 权限。"
    )
    XCTAssertTrue(
      source.contains("if canSearchResources {\n      Button"),
      "首页最近添加/继续观看长按菜单显示“搜索资源”前必须在 search 权限门之后。"
    )
  }

  func testMediaDetailHeaderSubscribeAndSearchEntriesArePermissionGuardedInSource() throws {
    let source = try permissionBehaviorSource("MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    XCTAssertTrue(
      source.contains("if canSubscribeMedia {"),
      "详情页 Header 的订阅/分季订阅按钮必须在 subscribe 权限门之后。"
    )
    XCTAssertTrue(
      source.contains("apiService.accessPolicy.canSubscribe(to: viewModel.detail.subscriptionRequestType) && !viewModel.detail.isCollection"),
      "合集详情不应显示订阅入口。"
    )
    let buttons = try XCTUnwrap(sourceBlock(startingWith: "private var heroButtons:", in: source))
    let search = try XCTUnwrap(sourceBlock(startingWith: "if canSearchResources {", in: buttons))
    let subtitles = try XCTUnwrap(sourceBlock(startingWith: "if canSearchSubtitles {", in: search))
    let sites = "SearchSiteSelectionMenuItems(viewModel: viewModel.siteFilter)"
    XCTAssertTrue(containsTokensInOrder(search, ["submission(for: .resource)", sites, "if canSearchSubtitles {"]))
    XCTAssertTrue(containsTokensInOrder(subtitles, ["submission(for: .subtitle)", sites]))
    XCTAssertFalse(buttons.replacingOccurrences(of: search, with: "").contains("SearchSiteSelectionMenuItems("),
      "详情页站点筛选必须跟随 search 权限。")
  }

  func testTvSeasonSubscriptionEntryDoesNotRequireTMDBInSource() throws {
    let detailSource = try permissionBehaviorSource("MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    let preloaderSource = try permissionBehaviorSource("MoviePilot-TV/ViewModels/MediaPreloader.swift")
    let viewModelSource = try permissionBehaviorSource("MoviePilot-TV/ViewModels/MediaDetailViewModel.swift")

    XCTAssertFalse(
      detailSource.contains(#"type == "电视剧" && viewModel.detail.tmdb_id != nil"#),
      "电视剧分季订阅入口不应只对 TMDB 详情开放。"
    )
    XCTAssertFalse(
      detailSource.contains(#"detail.type == "电视剧" && detail.tmdb_id != nil"#),
      "详情页 Header 的分季订阅动作不应只对 TMDB 详情开放。"
    )
    XCTAssertFalse(
      preloaderSource.contains(#"guard detail.tmdb_id != nil else { return }"#),
      "预加载分季订阅数据不应只对 TMDB 详情开放。"
    )
    XCTAssertFalse(
      viewModelSource.contains(#"fullDetail.type == "电视剧" && fullDetail.tmdb_id != nil"#),
      "详情页首行就绪判断不应只对 TMDB 详情开放。"
    )
  }

  func testTorrentDownloadEntryUsesDownloadPolicyInSource() throws {
    let source = try permissionBehaviorSource("MoviePilot-TV/Views/Components/TorrentCard.swift")

    XCTAssertTrue(
      source.contains("apiService.accessPolicy.canAddDownload"),
      "种子下载入口必须基于添加下载权限计算可用状态。"
    )
    XCTAssertTrue(
      source.contains(".contextMenu {\n        if canAddDownload {"),
      "种子卡片长按菜单只在有添加下载权限时显示“下载”。"
    )
    XCTAssertTrue(
      source.contains(".onTapGesture {\n        guard canAddDownload else { return }"),
      "种子卡片点击打开下载弹窗前必须再次检查添加下载权限。"
    )
  }
}

@MainActor
final class PermissionGrantedBehaviorTests: XCTestCase {
  func testSubscriptionHandlerOpensMovieSheetAndTVSeasonFlowWithSubscribePermission()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])

      let handler = SubscriptionHandler(apiService: service)

      handler.handleSubscribe(
        MediaInfo(tmdb_id: 901, title: "可订阅电影", type: "电影"),
        expectedSubscribed: false
      )
      try await permissionBehaviorWaitUntil("movie subscribe sheet opens") {
        handler.editorRequest != nil
      }

      XCTAssertEqual(handler.editorRequest?.subscribe.name, "可订阅电影")
      XCTAssertEqual(handler.editorRequest?.subscribe.type, "电影")
      let subscriptionLookupCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/media/901"
      )
      XCTAssertEqual(subscriptionLookupCount, 1)

      handler.handleSubscribe(
        MediaInfo(tmdb_id: 902, title: "可分季订阅剧集", type: "电视剧"),
        expectedSubscribed: false
      )

      XCTAssertEqual(handler.tvSubscribeRequest?.mediaInfo.title, "可分季订阅剧集")
    }
  }

  func testSubscriptionHandlerDirectlySubscribesUnknownAndRejectsCollection() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])

      let unknownHandler = SubscriptionHandler(apiService: service)
      unknownHandler.handleSubscribe(
        MediaInfo(tmdb_id: 903, title: "可直接订阅的未知类型", type: "未知"),
        expectedSubscribed: false
      )
      try await permissionBehaviorWaitUntil("unknown subscribe sheet opens") {
        unknownHandler.editorRequest != nil
      }

      XCTAssertEqual(unknownHandler.editorRequest?.subscribe.type, "未知")
      XCTAssertNil(unknownHandler.tvSubscribeRequest)
      let unknownLookupCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/media/903"
      )
      XCTAssertEqual(unknownLookupCount, 1)

      let collectionHandler = SubscriptionHandler(apiService: service)
      collectionHandler.handleSubscribe(
        MediaInfo(
          tmdb_id: 904,
          title: "不可订阅的合集",
          type: "系列",
          collection_id: 90
        ),
        expectedSubscribed: false
      )
      try await Task.sleep(nanoseconds: 100_000_000)

      XCTAssertNil(collectionHandler.editorRequest)
      XCTAssertNil(collectionHandler.tvSubscribeRequest)
      let collectionLookupCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/media/904"
      )
      XCTAssertEqual(collectionLookupCount, 0)
    }
  }

  func testSubscriptionHandlerForksAndFetchesEditorWithSubscribePermission()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])

      let handler = SubscriptionHandler(apiService: service)
      let notifications = PermissionNotificationCounter()
      let observer = NotificationCenter.default.addObserver(
        forName: .subscriptionDidUpdate,
        object: nil,
        queue: nil
      ) { _ in
        notifications.increment()
      }
      defer { NotificationCenter.default.removeObserver(observer) }

      let forkedId = await handler.fork(share: try PermissionBehaviorFixtures.subscribeShare())
      XCTAssertEqual(notifications.count(), 1)

      await handler.fetchSubscriptionAndShowEditor(subId: 7001)

      XCTAssertEqual(forkedId, 7001)
      XCTAssertNil(handler.forkErrorMessage)
      XCTAssertEqual(handler.notificationSerial, 0)
      XCTAssertEqual(handler.editorRequest?.subscribe.id, 7001)
      XCTAssertEqual(handler.editorRequest?.subscribe.name, "订阅")
      let forkRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "POST",
        path: "/api/v1/subscribe/fork"
      )
      let fetchRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/7001"
      )
      XCTAssertEqual(forkRequestCount, 1)
      XCTAssertEqual(fetchRequestCount, 1)
      XCTAssertEqual(notifications.count(), 1)
    }
  }

  func testForkedEditorDoesNotContinueUnderAnotherAccount() async throws {
    try await withPermissionBehaviorBackend { service in
      let accountA = Token(
        access_token: "account-a-token",
        token_type: "bearer",
        super_user: FlexibleBool(false),
        permissions: permissionBehaviorPermissions([.subscribe]),
        user_id: 1,
        user_name: "account-a",
        avatar: nil
      )
      service.replaceSessionForTesting(
        baseURL: "http://permission-behavior-tests.local",
        token: accountA.access_token,
        currentUser: accountA
      )
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.10-1")
      let handler = SubscriptionHandler(apiService: service)
      let forkResult = await handler.fork(share: try PermissionBehaviorFixtures.subscribeShare())
      let forkedId = try XCTUnwrap(forkResult)

      let accountB = Token(
        access_token: "account-b-token",
        token_type: "bearer",
        super_user: FlexibleBool(false),
        permissions: permissionBehaviorPermissions([.subscribe]),
        user_id: 2,
        user_name: "account-b",
        avatar: nil
      )
      service.replaceSessionForTesting(
        baseURL: "http://permission-behavior-tests.local",
        token: accountB.access_token,
        currentUser: accountB
      )
      await handler.fetchSubscriptionAndShowEditor(subId: forkedId)

      XCTAssertNil(handler.editorRequest)
      let fetchRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/7001"
      )
      XCTAssertEqual(fetchRequestCount, 0)
    }
  }

  func testSubscriptionHandlerShowsBusinessReasonWhenForkFails() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])
      await PermissionBehaviorURLProtocol.stub.setForkResponse(
        #"{"success":false,"message_i18n":"已存在同名订阅","message":"duplicate"}"#
      )

      let handler = SubscriptionHandler(apiService: service)
      let notifications = PermissionNotificationCounter()
      let observer = NotificationCenter.default.addObserver(
        forName: .subscriptionDidUpdate,
        object: nil,
        queue: nil
      ) { _ in
        notifications.increment()
      }
      defer { NotificationCenter.default.removeObserver(observer) }

      let forkedId = await handler.fork(share: try PermissionBehaviorFixtures.subscribeShare())

      XCTAssertNil(forkedId)
      XCTAssertEqual(handler.forkErrorMessage, "复用订阅《复用分享》失败。已存在同名订阅")
      XCTAssertEqual(handler.notificationSerial, 0)
      XCTAssertEqual(notifications.count(), 0)
    }
  }

  func testSubscriptionHandlerReportsUnconfirmedForkWhenResponseHasNoId() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])
      await PermissionBehaviorURLProtocol.stub.setForkResponse(
        #"{"success":true,"data":{}}"#
      )

      let handler = SubscriptionHandler(apiService: service)
      let forkedId = await handler.fork(share: try PermissionBehaviorFixtures.subscribeShare())

      XCTAssertNil(forkedId)
      XCTAssertEqual(handler.forkErrorMessage, "复用订阅《复用分享》时，" + APIError.unconfirmedWriteText)
      XCTAssertEqual(handler.notificationSerial, 0)
    }
  }

  func testSubscribeSeasonActionPreparesSubscriptionWithSubscribePermission()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])

      let viewModel = SubscribeSeasonViewModel(
        mediaInfo: MediaInfo(tmdb_id: 7003, title: "可分季订阅", type: "电视剧"),
        apiService: service
      )

      await SubscribeSeasonViewModel.performSeasonPrimaryAction(
        season: try permissionBehaviorSeason(number: 1),
        isSubscribed: false,
        refreshSubscribedState: { seasonNumber in
          guard await viewModel.checkSubscriptionStatus(forceRefresh: true) else { return nil }
          return viewModel.isSeasonSubscribed(seasonNumber)
        },
        showUnsubscribeConfirm: { _ in XCTFail("Unsubscribed an unsubscribed season") },
        prepareSubscription: { viewModel.prepareSubscription(seasonNumber: $0) }
      )

      let requests = await PermissionBehaviorURLProtocol.stub.requestCount(method: "GET", path: "/api/v1/subscribe/")
      XCTAssertEqual(requests, 1)
      XCTAssertEqual(viewModel.sheetSubscribe?.name, "可分季订阅")
      XCTAssertEqual(viewModel.sheetSubscribe?.type, "电视剧")
      XCTAssertEqual(viewModel.sheetSubscribe?.season, 1)
    }
  }

  func testRecommendAndExploreLoadWithDiscoveryPermission() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.discovery])

      let recommend = RecommendViewModel(apiService: service)
      let explore = ExploreViewModel(apiService: service)

      try await permissionBehaviorWaitUntil("recommend request starts") {
        await PermissionBehaviorURLProtocol.stub.requestCount(
          method: "GET",
          pathPrefix: "/api/v1/recommend/"
        ) > 0
      }
      try await permissionBehaviorWaitUntil("discover request starts") {
        await PermissionBehaviorURLProtocol.stub.requestCount(
          method: "GET",
          pathPrefix: "/api/v1/discover/"
        ) > 0
      }

      XCTAssertNotNil(recommend.paginator)
      XCTAssertNotNil(explore.paginator)
      XCTAssertEqual(
        explore.availableSources,
        DiscoverSource.allCases.filter { $0 != .subscriptionShare }
      )
    }
  }

  func testExploreSubscriptionShareLoadsWithDiscoveryAndSubscribePermissions()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.discovery, .subscribe])

      let explore = ExploreViewModel(apiService: service)
      XCTAssertTrue(explore.availableSources.contains(.subscriptionShare))

      explore.selectedSource = .subscriptionShare

      try await permissionBehaviorWaitUntil("subscription share request starts") {
        await PermissionBehaviorURLProtocol.stub.requestCount(
          method: "GET",
          path: "/api/v1/subscribe/shares"
        ) > 0
      }

      XCTAssertNotNil(explore.paginator)
    }
  }

  func testResourceSearchPublishesResultsWithSearchPermission() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.search])

      let resourceViewModel = ResourceResultViewModel(
        keyword: "有搜索权限",
        sites: "1",
        apiService: service
      )
      await resourceViewModel.search()

      try await permissionBehaviorWaitUntil("resource search result publishes") {
        !resourceViewModel.isLoading && resourceViewModel.results.count == 1
      }

      XCTAssertEqual(resourceViewModel.results.first?.torrent_info?.title, "有搜索权限结果")
      let streamRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/search/title/stream"
      )
      let fallbackRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/search/title"
      )
      XCTAssertEqual(streamRequestCount, 1)
      XCTAssertEqual(fallbackRequestCount, 1)
    }
  }
}

@MainActor
final class PermissionDirectGuardTests: XCTestCase {
  func testSubscriptionHandlerDoesNotOpenSheetNavigateOrRequestWithoutSubscribePermission()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.search])

      let handler = SubscriptionHandler(apiService: service)

      handler.handleSubscribe(
        MediaInfo(tmdb_id: 901, title: "电影", type: "电影"),
        expectedSubscribed: false
      )
      handler.handleSubscribe(
        MediaInfo(tmdb_id: 902, title: "剧集", type: "电视剧"),
        expectedSubscribed: false
      )
      try await Task.sleep(nanoseconds: 100_000_000)

      XCTAssertNil(handler.editorRequest)
      XCTAssertNil(handler.tvSubscribeRequest)
      let subscriptionLookupCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        pathPrefix: "/api/v1/subscribe/media/"
      )
      XCTAssertEqual(subscriptionLookupCount, 0)
    }
  }

  func testSubscriptionHandlerDoesNotForkOrFetchEditorWithoutSubscribePermission() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.search])

      let handler = SubscriptionHandler(apiService: service)
      let forkedId = await handler.fork(share: try PermissionBehaviorFixtures.subscribeShare())
      await handler.fetchSubscriptionAndShowEditor(subId: 7001)

      XCTAssertNil(forkedId)
      XCTAssertNil(handler.editorRequest)
      let forkRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "POST",
        path: "/api/v1/subscribe/fork"
      )
      let fetchRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/7001"
      )
      XCTAssertEqual(forkRequestCount, 0)
      XCTAssertEqual(fetchRequestCount, 0)
    }
  }

  func testSubscribeSeasonActionDoesNotOpenSheetWithoutSubscribePermission()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.search])

      let viewModel = SubscribeSeasonViewModel(
        mediaInfo: MediaInfo(tmdb_id: 7003, title: "无权限分季", type: "电视剧"),
        apiService: service
      )
      viewModel.seasonSubscriptions = [
        1: SeasonSubscriptionSummary(id: 7101, season: 1, episodeGroup: nil)
      ]
      viewModel.subscribedSeasons = [1]

      await SubscribeSeasonViewModel.performSeasonPrimaryAction(
        season: try permissionBehaviorSeason(number: 1),
        isSubscribed: false,
        refreshSubscribedState: { seasonNumber in
          let didRefresh = await viewModel.checkSubscriptionStatus(forceRefresh: true)
          guard didRefresh else { return nil }
          return viewModel.isSeasonSubscribed(seasonNumber)
        },
        showUnsubscribeConfirm: { _ in XCTFail("Should not show unsubscribe confirmation") },
        prepareSubscription: { viewModel.prepareSubscription(seasonNumber: $0) }
      )

      XCTAssertNil(viewModel.sheetSubscribe)
      XCTAssertTrue(viewModel.subscribedSeasons.isEmpty)
      let subscriptionListCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/"
      )
      XCTAssertEqual(subscriptionListCount, 0)
    }
  }

  func testSourceRefreshChecksDiscoveryPermissionForOrdinaryAndForcedReads() async throws {
    try await withPermissionBehaviorBackend { service in
      for allowed in [false, true] {
        configurePermissionBehaviorUser(service, granted: allowed ? [.discovery] : [.subscribe])
        let recommend = RecommendViewModel(apiService: service)
        let explore = ExploreViewModel(apiService: service)
        for (index, refresh) in [false, true].enumerated() {
          await explore.refreshSources(forceRefresh: refresh)
          await recommend.refreshSources(forceRefresh: refresh)
          for path in ["/api/v1/discover/source", "/api/v1/recommend/source"] {
            let count = await PermissionBehaviorURLProtocol.stub.requestCount(method: "GET", path: path)
            XCTAssertEqual(count, allowed ? index + 1 : 0, path)
          }
        }
      }
    }
  }

  func testRecommendAndExploreDoNotLoadWhenDirectlyCreatedWithoutDiscoveryPermission()
    async throws
  {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.subscribe])

      let recommend = RecommendViewModel(apiService: service)
      let explore = ExploreViewModel(apiService: service)
      try await Task.sleep(nanoseconds: 300_000_000)

      XCTAssertNil(recommend.paginator)
      XCTAssertNil(explore.paginator)
      let recommendRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        pathPrefix: "/api/v1/recommend/"
      )
      let discoverRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        pathPrefix: "/api/v1/discover/"
      )
      let popularRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/popular"
      )
      let shareRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/shares"
      )
      XCTAssertEqual(recommendRequestCount, 0)
      XCTAssertEqual(discoverRequestCount, 0)
      XCTAssertEqual(popularRequestCount, 0)
      XCTAssertEqual(shareRequestCount, 0)
    }
  }

  func testExploreHidesSubscriptionShareSourceWithoutSubscribePermission() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.discovery])

      let explore = ExploreViewModel(apiService: service)
      XCTAssertFalse(explore.availableSources.contains(.subscriptionShare))

      explore.selectedSource = .subscriptionShare
      try await Task.sleep(nanoseconds: 300_000_000)

      XCTAssertNil(explore.paginator)
      let shareRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        path: "/api/v1/subscribe/shares"
      )
      XCTAssertEqual(shareRequestCount, 0)
    }
  }

  func testResourceSearchDoesNotStartWithoutSearchPermission() async throws {
    try await withPermissionBehaviorBackend { service in
      configurePermissionBehaviorUser(service, granted: [.discovery])

      let resourceViewModel = ResourceResultViewModel(keyword: "无搜索权限", apiService: service)
      await resourceViewModel.search()

      XCTAssertFalse(resourceViewModel.isLoading)
      XCTAssertTrue(resourceViewModel.results.isEmpty)
      let searchRequestCount = await PermissionBehaviorURLProtocol.stub.requestCount(
        method: "GET",
        pathPrefix: "/api/v1/search/"
      )
      XCTAssertEqual(searchRequestCount, 0)
    }
  }
}

@MainActor
private func withPermissionBehaviorBackend(
  operation: (APIService) async throws -> Void
) async throws {
  XCTAssertTrue(APIService.installURLProtocolForTesting(PermissionBehaviorURLProtocol.self))
  defer { APIService.removeURLProtocolForTesting(PermissionBehaviorURLProtocol.self) }

  let service = APIService.isolatedTestingInstance()
  let snapshot = PermissionBehaviorServiceSnapshot.capture(service: service)
  defer { snapshot.restore(to: service) }

  await PermissionBehaviorURLProtocol.stub.reset()
  service.baseURLForTesting = "http://permission-behavior-tests.local"
  try await operation(service)
}

private func permissionBehaviorSource(_ relativePath: String) throws -> String {
  let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
  let url = repoRoot.appendingPathComponent(relativePath)
  return try String(contentsOf: url)
}

@MainActor
private func permissionBehaviorSeason(number: Int) throws -> TmdbSeason {
  let data = """
    {
      "episode_count": 12,
      "name": "Season \(number)",
      "overview": "",
      "season_number": \(number),
      "vote_average": 0
    }
    """.data(using: .utf8)!
  return try JSONDecoder().decode(TmdbSeason.self, from: data)
}

@MainActor
private func configurePermissionBehaviorUser(
  _ service: APIService,
  granted permissions: Set<UserPermissionKey>
) {
  service.tokenForTesting = "permission-behavior-token"
  service.currentUserForTesting = Token(
    access_token: "permission-behavior-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: permissionBehaviorPermissions(permissions),
    user_id: 1,
    user_name: "permission-behavior",
    avatar: nil
  )
  service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.10-1")
}

@MainActor
private func permissionBehaviorToken(granted permissions: Set<UserPermissionKey>) -> Token {
  Token(
    access_token: "permission-behavior-token",
    token_type: "bearer",
    super_user: FlexibleBool(false),
    permissions: permissionBehaviorPermissions(permissions),
    user_name: "permission-behavior",
    avatar: nil
  )
}

private func permissionBehaviorPermissions(_ granted: Set<UserPermissionKey>) -> [String: Bool] {
  Dictionary(
    uniqueKeysWithValues: UserPermissionKey.allCases.map {
      ($0.rawValue, granted.contains($0))
    }
  )
}

private final class PermissionNotificationCounter: @unchecked Sendable {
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

@MainActor
private func permissionBehaviorWaitUntil(
  _ description: String,
  timeout: TimeInterval = 2,
  condition: @escaping () async -> Bool
) async throws {
  let deadline = Date().addingTimeInterval(timeout)
  while Date() < deadline {
    if await condition() {
      return
    }
    try await Task.sleep(nanoseconds: 20_000_000)
  }
  XCTFail("Timed out waiting for \(description)")
}

@MainActor
private struct PermissionBehaviorServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let serverURLDefaults: String?
  let accessTokenDefaults: String?
  let currentUserDefaults: String?

  static func capture(service: APIService) -> PermissionBehaviorServiceSnapshot {
    PermissionBehaviorServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      accessTokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser")
    )
  }

  func restore(to service: APIService) {
    service.baseURLForTesting = baseURL
    service.tokenForTesting = token
    service.currentUserForTesting = currentUser
    restoreDefaults(value: serverURLDefaults, forKey: "serverURL")
    restoreDefaults(value: accessTokenDefaults, forKey: "accessToken")
    restoreDefaults(value: currentUserDefaults, forKey: "currentUser")
  }

  private func restoreDefaults(value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }
}

private enum PermissionBehaviorFixtures {
  @MainActor
  static func subscribeShare() throws -> SubscribeShare {
    let data = Data(
      """
      {
        "id": 88,
        "subscribe_id": 7008,
        "share_title": "复用分享",
        "share_user": "tester",
        "name": "复用分享",
        "year": "2026",
        "type": "电影",
        "tmdbid": 7008
      }
      """.utf8
    )
    return try JSONDecoder().decode(SubscribeShare.self, from: data)
  }

  static func subscriptionSharesData() -> Data {
    Data(
      """
      [
        {
          "id": 88,
          "subscribe_id": 7008,
          "share_title": "可见订阅分享",
          "share_user": "tester",
          "name": "可见订阅分享",
          "year": "2026",
          "type": "电视剧",
          "tmdbid": 7008,
          "count": 3
        }
      ]
      """.utf8
    )
  }

  static func resourceSearchStreamData(title: String) -> Data {
    let event =
      "data: {\"type\":\"append\",\"text\":\"Searching\",\"value\":50,\"items\":["
      + resourceContextJSON(title: title)
      + "]}\n\n"
    return Data(event.utf8)
  }

  static func resourceSearchData(title: String) -> Data {
    Data("[\(resourceContextJSON(title: title))]".utf8)
  }

  private static func resourceContextJSON(title: String) -> String {
    #"{"torrent_info":{"site":1,"site_name":"Test Site","site_order":1,"title":"\#(title)","description":"","enclosure":"https://example.test/search-result.torrent","page_url":"https://example.test/search-result","size":1024,"seeders":10,"peers":1,"pubdate":"2026-06-16 10:00:00","uploadvolumefactor":1.0,"downloadvolumefactor":1.0,"pri_order":1,"labels":[],"volume_factor":"1x"}}"#
  }
}

private actor PermissionBehaviorURLProtocolStub {
  private var requestCounts: [String: Int] = [:]
  private var forkResponse = #"{"success":true,"data":{"id":7001}}"#.data(using: .utf8)!

  func reset() {
    requestCounts.removeAll()
    forkResponse = #"{"success":true,"data":{"id":7001}}"#.data(using: .utf8)!
  }

  func setForkResponse(_ json: String) {
    forkResponse = Data(json.utf8)
  }

  func totalRequestCount() -> Int {
    requestCounts.values.reduce(0, +)
  }

  func requestCount(method: String, path: String) -> Int {
    requestCounts["\(method) \(path)", default: 0]
  }

  func requestCount(method: String, pathPrefix: String) -> Int {
    requestCounts.reduce(into: 0) { count, entry in
      let prefix = "\(method) \(pathPrefix)"
      if entry.key.hasPrefix(prefix) {
        count += entry.value
      }
    }
  }

  func response(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
    let method = request.httpMethod ?? "GET"
    guard let url = request.url, let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path else {
      throw URLError(.badURL)
    }
    requestCounts["\(method) \(path)", default: 0] += 1

    let data: Data
    switch (method, path) {
    case ("GET", "/api/v1/subscribe/7001"):
      data = #"{"id":7001,"name":"订阅","type":"电影","tmdbid":7001}"#.data(using: .utf8)!
    case ("GET", "/api/v1/subscribe/"):
      data = #"[]"#.data(using: .utf8)!
    case ("GET", "/api/v1/subscribe/shares"):
      data = PermissionBehaviorFixtures.subscriptionSharesData()
    case ("POST", "/api/v1/subscribe/fork"):
      data = forkResponse
    case ("GET", "/api/v1/search/title/stream"):
      data = PermissionBehaviorFixtures.resourceSearchStreamData(title: "有搜索权限结果")
    case ("GET", "/api/v1/search/title"):
      data = PermissionBehaviorFixtures.resourceSearchData(title: "有搜索权限结果")
    case ("GET", "/api/v1/system/setting/CustomFilterRules"):
      data = #"{"data":{"value":[{"id":"allow-all","name":"Allow All"}]}}"#.data(using: .utf8)!
    case ("GET", "/api/v1/system/global"), ("GET", "/api/v1/system/global/user"):
      data = #"{"TMDB_IMAGE_DOMAIN":"image.tmdb.org"}"#.data(using: .utf8)!
    case let (_, path) where path.hasPrefix("/api/v1/subscribe"):
      data = #"{"success":true}"#.data(using: .utf8)!
    case let (_, path) where path.hasPrefix("/api/v1/download"):
      data = #"{"success":true}"#.data(using: .utf8)!
    case let (_, path) where path.hasPrefix("/api/v1/recommend"):
      data = #"[]"#.data(using: .utf8)!
    case let (_, path) where path.hasPrefix("/api/v1/discover"):
      data = #"[]"#.data(using: .utf8)!
    default:
      data = #"[]"#.data(using: .utf8)!
    }

    let response = HTTPURLResponse(
      url: url,
      statusCode: 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    return (response, data)
  }
}

private final class PermissionBehaviorURLProtocol: URLProtocol {
  static let stub = PermissionBehaviorURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "permission-behavior-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = PermissionBehaviorURLProtocolTaskContext(
      request: request,
      clientBox: PermissionBehaviorURLProtocolClientBox(protocolInstance: self, client: client)
    )
    loadingTask = Self.makeLoadingTask(for: context)
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }

  private static func makeLoadingTask(for context: PermissionBehaviorURLProtocolTaskContext)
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
}

private final class PermissionBehaviorURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: PermissionBehaviorURLProtocolClientBox

  init(request: URLRequest, clientBox: PermissionBehaviorURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class PermissionBehaviorURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(response: HTTPURLResponse, data: Data) {
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}
