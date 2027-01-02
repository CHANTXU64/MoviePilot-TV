import Combine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfLaunchBehaviorTests: XCTestCase {
  private var persistence: APIServicePersistenceSnapshot?

  override func setUp() async throws {
    try await super.setUp()
    persistence = APIServicePersistenceSnapshot.capture()
    CostlyModalPresentation.reset()
    XCTAssertTrue(APIService.installURLProtocolForTesting(TopShelfLaunchURLProtocol.self))
    TopShelfLaunchURLProtocol.reset()
  }

  override func tearDown() async throws {
    CostlyModalPresentation.reset()
    TopShelfLaunchURLProtocol.reset()
    APIService.removeURLProtocolForTesting(TopShelfLaunchURLProtocol.self)
    if let persistence {
      persistence.restore()
      XCTAssertEqual(UserDefaults.standard.string(forKey: "serverURL"), persistence.serverURL)
      XCTAssertEqual(UserDefaults.standard.data(forKey: "sessionMarker.v2"), persistence.marker)
    }
    persistence = nil
    try await super.tearDown()
  }

  func testColdLinkBuildsDetailBeforeSlowSessionCheckWithoutStartingMediaRequests() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let currentUserRequested = expectation(description: "启动校验已挂起")
    let prematureDetail = expectation(description: "会话校验前不得加载详情")
    prematureDetail.isInverted = true
    TopShelfLaunchURLProtocol.observe(
      currentUser: { currentUserRequested.fulfill() },
      detail: {
        prematureDetail.fulfill()
      })
    let startup = Task { await viewModel.prepareStartupIfNeeded() }
    await fulfillment(of: [currentUserRequested], timeout: 3)

    let router = TopShelfNavigationRouter(store: nil)
    XCTAssertTrue(router.handle(try TopShelfDeepLink.url(for: payload())))
    let route = try XCTUnwrap(router.pendingRoute)
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    router.consume(id: route.id)
    let coordinator = viewModel.recommendNavigation
    XCTAssertTrue(viewModel.canPresentContent)
    XCTAssertTrue(viewModel.isPreparingStartupSession)
    XCTAssertEqual(coordinator.path.count, 1, "第一棵导航树已经包含详情，无需页面出现后 push")
    let preload = try XCTUnwrap(coordinator.preloadTask(for: route.navigationEntry))
    XCTAssertNil(preload.fullDetail)
    await fulfillment(of: [prematureDetail], timeout: 0.15)

    let detailRequested = expectation(description: "验证完成后加载目标详情")
    TopShelfLaunchURLProtocol.observe(currentUser: {}, detail: { detailRequested.fulfill() })
    TopShelfLaunchURLProtocol.releaseCurrentUser()
    await startup.value
    XCTAssertFalse(viewModel.isPreparingStartupSession)
    XCTAssertEqual(viewModel.topShelfRoute?.id, route.id)
    coordinator.startDeferredMediaLoads()
    await fulfillment(of: [detailRequested], timeout: 3)
    XCTAssertEqual(TopShelfLaunchURLProtocol.detailRequestCount, 1)
    coordinator.path.removeLast()
    XCTAssertTrue(coordinator.lifecycle(for: route.navigationEntry).isRemoved)
  }

  func testDirectDetailAppliesCoreResponseBeforeBackgroundOrFirstRowIsReady() async throws {
    let service = makeService()
    let partial = MediaInfo(tmdb_id: 42, title: "本地标题", type: "电影")
    let full = MediaInfo(tmdb_id: 42, title: "完整标题", type: "电影", overview: "已经取得的简介")
    let preload = MediaPreloadTask(partialMedia: partial, apiService: service)
    preload.fullDetail = full
    let viewModel = MediaDetailViewModel(detail: partial, apiService: service)
    viewModel.preloadTask = preload
    defer {
      viewModel.cancelForPop()
      preload.cancel()
    }

    _ = await MediaDetailView.applyReadyPreloadedDetail(
      from: preload, to: viewModel, hasRefreshedSubscription: true
    )
    XCTAssertEqual(viewModel.detail.title, partial.title, "普通入口保留等待背景的规则")
    _ = await MediaDetailView.applyReadyPreloadedDetail(
      from: preload, to: viewModel, hasRefreshedSubscription: true,
      requiresBackgroundReady: false
    )
    XCTAssertFalse(preload.isDetailReady)
    XCTAssertFalse(viewModel.isFirstRowReady)
    XCTAssertEqual(viewModel.detail.title, full.title)
    XCTAssertEqual(viewModel.detail.overview, full.overview)
    XCTAssertFalse(MediaDetailPresentationStyle.direct.usesLoadingTransition)
    XCTAssertTrue(MediaDetailPresentationStyle.standard.usesLoadingTransition)
  }

  func testColdNavigationRendersDetailBeforeAnyNetworkResponse() async throws {
    let service = makeService()
    let imageURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("top-shelf-preview-\(UUID()).jpg")
    let poster = UIGraphicsImageRenderer(size: CGSize(width: 608, height: 900)).image { context in
      UIColor(red: 0.08, green: 0.22, blue: 0.42, alpha: 1).setFill()
      context.fill(CGRect(x: 0, y: 0, width: 608, height: 900))
      UIColor(red: 0.25, green: 0.55, blue: 0.7, alpha: 1).setFill()
      context.fill(CGRect(x: 150, y: 160, width: 300, height: 580))
    }
    try XCTUnwrap(poster.jpegData(compressionQuality: 0.9)).write(to: imageURL)
    defer { try? FileManager.default.removeItem(at: imageURL) }
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload(), localPosterURL: imageURL
      ))
    let presentation = TabView(selection: .constant(1)) {
      Text("媒体库根页").tabItem { Text("媒体库") }.tag(0)
      RecommendView(
        isSelected: true,
        navigationCoordinator: ImageNavigationCoordinator(
          apiService: service, initialEntry: route.navigationEntry, startsInitialMediaLoad: false),
        allowsRequests: false)
        .tabItem { Text("推荐") }.tag(1)
    }
    .environmentObject(service)
    .environmentObject(MediaActionHandler(apiService: service))
    .environment(\.scenePhase, .active)
    let host = UIHostingController(rootView: presentation)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(500))
    host.view.layoutIfNeeded()
    let navigation = try XCTUnwrap(navigationControllers(in: host).first)
    XCTAssertEqual(navigation.viewControllers.count, 2, "正式导航首屏已包含推荐根页和目标详情")
    XCTAssertEqual(TopShelfLaunchURLProtocol.detailRequestCount, 0)
    let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: screenshot)
    attachment.name = "TopShelf-cold-detail-awaiting-session"
    attachment.lifetime = .keepAlways
    add(attachment)
    let pixel = try samplePixel(of: screenshot, at: CGPoint(x: 1500, y: 250))
    XCTAssertGreaterThan(Int(pixel[2]), Int(pixel[0]) + 15, "蓝色本地海报应替代空灰背景")
  }

  private func navigationControllers(in controller: UIViewController) -> [UINavigationController] {
    (controller as? UINavigationController).map { [$0] }
      ?? controller.children.flatMap {
        navigationControllers(in: $0)
      }
  }

  func testExternalRoutePreparesTargetStackBeforeSelectingItsTab() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.selectedTab = .home
    for origin in [TopShelfEntryOrigin.recommend, .explore] {
      let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload(origin: origin)))
      let target = model.navigation(for: route.targetTab)
      let other = model.navigation(for: route.targetTab == .explore ? .recommend : .explore)
      let otherPathCount = other.path.count
      var countAtSelection: Int?
      let observer = model.$selectedTab.dropFirst().sink { tab in
        if tab == route.targetTab { countAtSelection = target.path.count }
      }
      XCTAssertEqual(model.acceptTopShelfRoute(route), .preview)
      XCTAssertEqual(countAtSelection, 1)
      XCTAssertEqual(target.topEntryID, route.id)
      XCTAssertEqual(other.path.count, otherPathCount)
      observer.cancel()
      model.finishTopShelfOpening(id: route.id)
      target.path.removeLast()
      XCTAssertEqual(model.selectedTab, route.targetTab, "返回入口所属根页")
    }
    service.fixtureManager.logout()
    XCTAssertEqual(model.selectedTab, .home)
  }

  func testSelectedTabSurvivesTokenRefreshAndFallsBackWhenPermissionIsRevoked() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.selectedTab = .explore
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "renewed", currentUser: service.currentUser
    )
    XCTAssertEqual(model.selectedTab, .explore)
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "renewed",
      currentUser: Token(
        access_token: "renewed", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": false], user_id: 901, user_name: "launch-user", avatar: nil
      )
    )
    XCTAssertFalse(model.visibleTabs.contains(.explore))
    XCTAssertEqual(model.selectedTab, .home)
  }

  private func tabController(in controller: UIViewController) -> UITabBarController? {
    if let tabs = controller as? UITabBarController { return tabs }
    return controller.children.compactMap { tabController(in: $0) }.first
  }

  func testVoiceOverNamesIconTabsWithoutChangingSelection() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.selectedTab = .system
    func root(voiceOver: Bool) -> some View {
      MainContentView(viewModel: model, apiService: service, voiceOverEnabled: voiceOver)
        .environmentObject(service)
        .environment(\.scenePhase, .active)
    }
    let host = UIHostingController(rootView: root(voiceOver: false))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    await waitUntil { self.tabController(in: host)?.tabBar.selectedItem != nil }
    let tabs = try XCTUnwrap(tabController(in: host))
    let bar = tabs.tabBar
    let iconTitles = ["", "媒体库", "直播", "推荐", "探索", ""]
    XCTAssertEqual(bar.items?.map { $0.title ?? "" }, iconTitles)
    XCTAssertTrue(bar.selectedItem === bar.items?.last)

    host.rootView = root(voiceOver: true)
    func buttonLabels(in view: UIView) -> [String] {
      let label = view.canBecomeFocused ? view.accessibilityLabel : nil
      return [label].compactMap { $0 } + view.subviews.flatMap { buttonLabels(in: $0) }
    }
    await waitUntil {
      let labels = buttonLabels(in: bar)
      return labels.contains("搜索") && labels.contains("设置")
    }
    let items = try XCTUnwrap(bar.items)
    XCTAssertEqual(items.first?.accessibilityLabel, "搜索")
    XCTAssertEqual(items.last?.accessibilityLabel, "设置")
    XCTAssertTrue(buttonLabels(in: bar).contains("搜索"))
    XCTAssertTrue(buttonLabels(in: bar).contains("设置"))
    XCTAssertNotNil(items.first?.image)
    XCTAssertNotNil(items.last?.image)
    XCTAssertEqual(bar.selectedItem?.title, "设置")

    host.rootView = root(voiceOver: false)
    await waitUntil { bar.items?.map { $0.title ?? "" } == iconTitles }
    XCTAssertTrue(tabController(in: host) === tabs)
    XCTAssertEqual(bar.items?.map { $0.title ?? "" }, iconTitles)
    XCTAssertTrue(bar.selectedItem === bar.items?.last)
    XCTAssertEqual(model.selectedTab, .system)
  }

  func testMainTabBarSelectsRecommendationOnExternalOpenAndAfterReturningToRoot() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.selectedTab = .explore
    // 会话准备期间使用正式 Tab 树，不启动页面请求。
    func root(_ phase: ScenePhase) -> some View {
      MainContentView(viewModel: model, apiService: service, voiceOverEnabled: false)
        .environmentObject(service)
        .environment(\.scenePhase, phase)
    }
    let host = TopShelfFocusTestHost(rootView: root(.active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(400))
    let tabs = try XCTUnwrap(tabController(in: host))
    let items = try XCTUnwrap(tabs.tabBar.items)
    XCTAssertEqual(items.map { $0.title ?? "" }, ["", "媒体库", "直播", "推荐", "探索", ""])
    XCTAssertNotNil(items.first?.image)
    XCTAssertNotNil(items.last?.image)
    XCTAssertEqual(tabs.selectedTab?.title, "探索")
    XCTAssertEqual(tabs.tabBar.selectedItem?.title, "探索")
    let focusTarget = UIButton(type: .system)
    focusTarget.setTitle("探索内容焦点", for: .normal)
    focusTarget.frame = CGRect(x: 700, y: 500, width: 400, height: 100)
    // 启动门下探索内容尚未建立，在正式 Tab 容器中放置内容焦点 fixture。
    tabs.view.addSubview(focusTarget)
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(200))
    let focusSystem = try XCTUnwrap(UIFocusSystem(for: focusTarget))
    host.contentFocus = focusTarget
    focusSystem.requestFocusUpdate(to: host)
    focusSystem.updateFocusIfNeeded()
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertTrue(focusTarget.isFocused, "外部入口前焦点必须位于内容内：\(UIFocusDebugger.checkFocusability(for: focusTarget))")
    host.rootView = root(.background)
    try await Task.sleep(for: .milliseconds(100))
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { _ = model.acceptTopShelfRoute(route) }
    host.rootView = root(.active)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue(tabController(in: host) === tabs, "外部打开保留 Tab 容器和其他页面")
    XCTAssertEqual(tabs.selectedTab?.title, "推荐")
    XCTAssertEqual(tabs.tabBar.selectedItem?.title, "推荐", "内容切换时原生 Tab 栏必须同步")
    host.contentFocus = nil
    focusTarget.removeFromSuperview()
    let navigation = try XCTUnwrap(navigationControllers(in: try XCTUnwrap(tabs.selectedViewController)).first)
    XCTAssertEqual(navigation.viewControllers.count, 2)
    navigation.popViewController(animated: false)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(navigation.viewControllers.count, 1)
    XCTAssertEqual(tabs.selectedTab?.title, "推荐")
    XCTAssertEqual(tabs.tabBar.selectedItem?.title, "推荐", "返回根页无需上移焦点才更新 Tab")
    let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: screenshot)
    attachment.name = "TopShelf-returned-root-tab-selection"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertEqual(TopShelfLaunchURLProtocol.detailRequestCount, 0)
  }

  private func samplePixel(of image: UIImage, at point: CGPoint) throws -> [UInt8] {
    let pixel = try XCTUnwrap(
      image.cgImage?.cropping(
        to: CGRect(
          x: point.x * image.scale, y: point.y * image.scale, width: 1, height: 1
        )))
    var bytes = [UInt8](repeating: 0, count: 4)
    let context = try XCTUnwrap(
      CGContext(
        data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
          | CGImageAlphaInfo.premultipliedLast.rawValue
      ))
    context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return bytes
  }

  func testFirstExternalOpenFromBackgroundHomeKeepsDetailAndFocusesHero() async throws {
    try await assertExternalOpenFocus(coldStart: false, origin: .explore)
  }

  func testBackgroundDuringSlowRefreshHoldsNoFileLocksAndRejectsLateResult() async throws {
    let service = makeService()
    TopShelfLaunchURLProtocol.automaticallyRespondToCurrentUser()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model.prepareStartupIfNeeded()
    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }
    let store = TopShelfSharedStore(containerURL: directory)
    let item = MediaInfo(tmdb_id: 42, title: "已发布", type: "电影", poster_path: "https://image.local/42.jpg")
    let waiting = expectation(description: "刷新正在等待慢请求")
    let backgroundApplied = expectation(description: "视图已进入后台")
    let cancelledRequestReturned = expectation(description: "后台取消传递至原任务")
    let foregroundRefresh = expectation(description: "返回前台后恢复刷新")
    var time = Date()
    var shouldWait = false
    var observeResume = false
    var requests = 0
    var pending: CheckedContinuation<[MediaInfo], Never>?
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: store,
      fetchSources: { [] }, fetchRecommendations: { _ in
        requests += 1
        guard shouldWait else {
          if observeResume { foregroundRefresh.fulfill() }
          return [item]
        }
        let result: [MediaInfo] = await withCheckedContinuation { continuation in
          pending = continuation
          waiting.fulfill()
        }
        if Task.isCancelled { cancelledRequestReturned.fulfill() }
        return result
      }, fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif") },
      storeToken: { _, _ in true }, notifyChange: {}, now: { time })
    await manager.refreshNow()
    let original = try XCTUnwrap(store.loadState())
    let originalFiles = try TopShelfTestArtwork.resourceFiles(in: directory)
    time += TopShelfSnapshot.freshness
    shouldWait = true
    let notifications = NotificationManager(manager: service.fixtureManager)
    let router = TopShelfNavigationRouter(store: nil)
    func content(_ phase: ScenePhase) -> some View {
      ContentView(viewModel: model)
        .environment(\.scenePhase, phase)
        .environmentObject(notifications)
        .environmentObject(manager)
        .environmentObject(router)
        .onChange(of: phase) { _, phase in
          if phase == .background { backgroundApplied.fulfill() }
        }
    }
    let host = UIHostingController(rootView: content(.active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      manager.setSynchronizationDeferred(true)
      pending?.resume(returning: [])
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    await fulfillment(of: [waiting], timeout: 3)
    XCTAssertEqual(try TopShelfTestArtwork.heldFileLocks(in: directory), [])
    host.rootView = content(.background)
    await fulfillment(of: [backgroundApplied], timeout: 3)
    XCTAssertEqual(try TopShelfTestArtwork.heldFileLocks(in: directory), [])
    let requestCount = requests
    shouldWait = false
    await manager.refreshNow()
    XCTAssertEqual(requests, requestCount, "后台不能启动另一轮刷新")
    pending?.resume(returning: [item])
    pending = nil
    await fulfillment(of: [cancelledRequestReturned], timeout: 3)
    let preparations = directory.appendingPathComponent("Library/Caches/TopShelf/preparations")
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !(try FileManager.default.contentsOfDirectory(atPath: preparations.path)).isEmpty,
      ContinuousClock.now < deadline
    {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: preparations.path).isEmpty)
    XCTAssertEqual(try store.loadState(), original)
    let remaining = try TopShelfTestArtwork.resourceFiles(in: directory)
    XCTAssertTrue(originalFiles.allSatisfy { remaining[$0.key] == $0.value })
    observeResume = true
    host.rootView = content(.active)
    await fulfillment(of: [foregroundRefresh], timeout: 3)
    let resumeDeadline = ContinuousClock.now.advanced(by: .seconds(3))
    while manager.status != .ready, ContinuousClock.now < resumeDeadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(manager.status, .ready)
  }

  func testColdExternalOpenFocusesHeroAfterSessionPreparation() async throws {
    try await assertExternalOpenFocus(coldStart: true)
  }

  private func assertExternalOpenFocus(coldStart: Bool, origin: TopShelfEntryOrigin = .recommend) async throws {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
      user_id: 901, user_name: "launch-user", avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://top-shelf-launch.local", token: user.access_token, currentUser: user
    )
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let notifications = NotificationManager(manager: service.fixtureManager)
    let topShelfManager = TopShelfManager(manager: service.fixtureManager, store: nil)
    let router = TopShelfNavigationRouter(store: nil)
    if !coldStart {
      TopShelfLaunchURLProtocol.automaticallyRespondToCurrentUser()
      await model.prepareStartupIfNeeded()
      model.selectedTab = .home
    }
    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .active)
      .environmentObject(notifications)
      .environmentObject(topShelfManager)
      .environmentObject(router))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.windowLevel = .alert + 1
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(400))
    for attempt in 0..<2 {
      window.isHidden = true
      host.rootView = ContentView(viewModel: model)
        .environment(\.scenePhase, .background)
        .environmentObject(notifications)
        .environmentObject(topShelfManager)
        .environmentObject(router)
      try await Task.sleep(for: .milliseconds(100))
      let url = try TopShelfDeepLink.url(for: payload(type: "电视剧", origin: origin))
      // 走与 onOpenURL 相同的真实入口：深链未激活时立即交接，让 TabView 首次挂载即停在目标 Tab。
      model.handleTopShelfURL(url, router: router)
      let eventID = try XCTUnwrap(model.topShelfRoute?.id)
      let targetTab: ContentViewModel.Tab = origin == .explore ? .explore : .recommend
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertTrue(model.isOpeningTopShelf, "后台收到有效入口即开始导航交接")
      XCTAssertNil(router.pendingRoute, "深链到达即消费，目标 Tab 与详情栈先就位")
      XCTAssertEqual(model.selectedTab, targetTab, "未激活也已切到入口所属 Tab")
      XCTAssertEqual(model.navigation(for: targetTab).path.count, 1, "未激活也已建好详情栈")
      func containsOpeningOverlay(in view: UIView) -> Bool {
        view.accessibilityIdentifier == "top-shelf-opening"
          || view.subviews.contains(where: containsOpeningOverlay)
      }
      XCTAssertFalse(containsOpeningOverlay(in: host.view), "Top Shelf 不应先盖全屏加载页")
      host.rootView = ContentView(viewModel: model)
        .environment(\.scenePhase, .active)
        .environmentObject(notifications)
        .environmentObject(topShelfManager)
        .environmentObject(router)
      window.makeKeyAndVisible()
      if coldStart && attempt == 0 {
        try await Task.sleep(for: .milliseconds(200))
        TopShelfLaunchURLProtocol.releaseCurrentUser(fullPermissions: true)
      }
      func presentationChecks(in controller: UIViewController) -> [PresentationReadyAction.Controller] {
        (controller as? PresentationReadyAction.Controller).map { [$0] }
          ?? controller.children.flatMap { presentationChecks(in: $0) }
      }
      let deadline = ContinuousClock.now.advanced(by: .seconds(3))
      var focusStuckOnTabBarAfterHandoff = false
      while ContinuousClock.now < deadline {
        if let tabs = tabController(in: host),
          let selected = tabs.selectedViewController,
          let navigation = navigationControllers(in: selected).first,
          navigation.viewControllers.count == 2,
          !model.isOpeningTopShelf,
          let focused = UIFocusSystem(for: window)?.focusedItem as? UIView,
          focused.isDescendant(of: tabs.tabBar)
        {
          focusStuckOnTabBarAfterHandoff = true
        }
        if model.topShelfRoute?.id == eventID, !model.isPreparingStartupSession,
          let selected = tabController(in: host)?.selectedViewController,
          let navigation = navigationControllers(in: selected).first,
          navigation.viewControllers.count == 2,
          let focused = UIFocusSystem(for: window)?.focusedItem,
          navigation.topViewController?.contains(focused) == true,
          presentationChecks(in: host).allSatisfy({ !$0.isCheckingPresentation })
        { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      XCTAssertFalse(focusStuckOnTabBarAfterHandoff, "交接完成后焦点不得停在 Tab 栏（激活瞬间短暂闪动是已接受限制）")
      XCTAssertFalse(model.isOpeningTopShelf, "目标实际呈现后必须完成导航交接")
      XCTAssertTrue(presentationChecks(in: host).allSatisfy { !$0.isCheckingPresentation },
        "Hero 已取得焦点后不得驻留逐帧重试")
      XCTAssertFalse(model.isPreparingStartupSession)
      XCTAssertNil(router.pendingRoute,
        "window key=\(window.isKeyWindow) hidden=\(window.isHidden); loggedIn=\(model.isLoggedIn); permissionAlert=\(String(describing: model.accountPermissionWarning)); versionAlert=\(String(describing: model.backendVersionWarning)); presented=\(String(describing: host.presentedViewController)); children=\(host.children)")
      XCTAssertEqual(model.topShelfRoute?.id, eventID, "重复点击同一媒体仍须交接本次事件")
      let tabs = try XCTUnwrap(tabController(in: host))
      XCTAssertEqual(model.selectedTab, origin == .explore ? .explore : .recommend)
      XCTAssertEqual(tabs.selectedTab?.title, origin == .explore ? "探索" : "推荐")
      let navigation = try XCTUnwrap(navigationControllers(in: try XCTUnwrap(tabs.selectedViewController)).first)
      XCTAssertEqual(navigation.viewControllers.count, 2, "首次外部打开必须保留详情")
      let detail = try XCTUnwrap(navigation.topViewController)
      let focused = try XCTUnwrap(UIFocusSystem(for: window)?.focusedItem)
      XCTAssertTrue(
        detail.contains(focused),
        "焦点应位于详情 Hero：\(String(describing: focused))"
      )
      var environment: (any UIFocusEnvironment)? = focused
      while environment != nil && environment?.focusItemContainer == nil {
        environment = environment?.parentFocusEnvironment
      }
      let coordinates = try XCTUnwrap(environment?.focusItemContainer?.coordinateSpace)
      let focusFrame = coordinates.convert(focused.frame, to: window)
      XCTAssertGreaterThan(focusFrame.midY, window.bounds.height * 0.5, "焦点应位于 Hero 底部操作区")
      XCTAssertLessThan(focusFrame.midY, window.bounds.height)
      XCTAssertLessThan(focusFrame.midX, window.bounds.width * 0.5, "焦点应位于 Hero 左侧主操作区")
      let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      let attachment = XCTAttachment(image: screenshot)
      attachment.name = "TopShelf-\(coldStart ? "cold" : "background")-Hero-focus-\(attempt + 1)"
      attachment.lifetime = .keepAlways
      add(attachment)
      if attempt == 1 {
        navigation.popViewController(animated: false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(navigation.viewControllers.count, 1)
        XCTAssertEqual(tabs.selectedTab?.title, origin == .explore ? "探索" : "推荐")
        XCTAssertNil(router.pendingRoute, "返回后不能重新消费旧入口")
        XCTAssertNil(model.topShelfRoute, "原生 pop 必须清除外部呈现状态")
        service.replaceSessionForTesting(
          baseURL: service.baseURL, token: user.access_token,
          currentUser: Token(
            access_token: user.access_token, token_type: "bearer", super_user: FlexibleBool(false),
            permissions: ["discovery": true], user_id: 901, user_name: "launch-user", avatar: nil))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.exploreNavigation.path.count, 0)
        XCTAssertEqual(model.recommendNavigation.path.count, 0, "权限变化不能重开已返回的外部详情")
      }
    }
  }

  /// 主屏卡片和 App 里的媒体卡片走同一套流程：卡片那张图先垫着，详情照常请求。
  func testPublishedCardOpensWithItsShelfImageAndLoadsDetailLikeAnyOtherCard() async throws {
    let service = makeService()
    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = TopShelfSharedStore(containerURL: directory)
    let summary = MediaInfo(
      tmdb_id: 42, title: "摘要标题", type: "电影", poster_path: "https://images.local/poster.jpg")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: store,
      fetchSources: { [] }, fetchRecommendations: { _ in [summary] },
      fetchDetail: { _ in
        MediaInfo(
          tmdb_id: 42, title: "完整标题", type: "电影", backdrop_path: "https://images.local/backdrop.jpg")
      },
      fetchImage: { _ in
        TopShelfImageResource(data: TopShelfTestArtwork.landscapeData(), fileExtension: "jpg")
      }, storeToken: { _, _ in true }, notifyChange: {})
    await manager.refreshNow()
    let item = try XCTUnwrap(try store.loadState()?.snapshot?.items.first)
    service.mediaPreloader.clearAll()

    let router = TopShelfNavigationRouter(store: TopShelfSharedStore(containerURL: directory))
    XCTAssertTrue(router.handle(item.displayURL))
    let route = try XCTUnwrap(router.pendingRoute)
    let poster = try XCTUnwrap(route.localPosterURL)
    XCTAssertTrue(FileManager.default.fileExists(atPath: poster.path))
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.openExternal(route.navigationEntry, startsMediaLoad: false)
    let task = try XCTUnwrap(coordinator.preloadTask(for: route.navigationEntry))
    XCTAssertNil(task.fullDetail, "主屏不替详情页存详情")
    XCTAssertNotNil(coordinator.lifecycle(for: route.navigationEntry).detailPlaceholder)
    let requested = expectation(description: "打开后照常请求详情")
    TopShelfLaunchURLProtocol.observe(currentUser: {}, detail: { requested.fulfill() })
    coordinator.startDeferredMediaLoads()
    await fulfillment(of: [requested], timeout: 3)
    coordinator.path.removeLast()

    try FileManager.default.removeItem(at: poster)
    XCTAssertTrue(router.handle(item.displayURL))
    XCTAssertNil(router.pendingRoute?.localPosterURL, "图片被系统清理后仍能打开，只是没有垫图")
  }

  /// 点开的正好是焦点正在预载的那部片：旧任务随旧页面释放，新页面接着用那次请求。
  func testExternalOpenOfFocusedCandidateStillLoadsDetail() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let stack = viewModel.recommendNavigation
    stack.setStackForeground(true)
    let summary = try XCTUnwrap(TopShelfNavigationRouter.media(from: payload()))
    TopShelfLaunchURLProtocol.holdDetailResponses()
    let requested = expectation(description: "焦点详情请求挂起")
    TopShelfLaunchURLProtocol.observe(currentUser: {}, detail: { requested.fulfill() })
    let focused = try XCTUnwrap(
      service.mediaPreloader.preloadFocusedCandidateIfNeeded(for: summary, stackID: stack.id))
    await fulfillment(of: [requested], timeout: 3)
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    let opened = try XCTUnwrap(stack.preloadTask(for: route.navigationEntry))
    XCTAssertFalse(opened === focused)
    TopShelfLaunchURLProtocol.observe(currentUser: {}, detail: {})
    stack.startDeferredMediaLoads()
    try await Task.sleep(for: .milliseconds(100))
    TopShelfLaunchURLProtocol.releaseDetailResponse()
    await waitUntil(timeout: 3) { opened.fullDetail != nil }
    XCTAssertEqual(opened.fullDetail?.tmdb_id, 42)
    XCTAssertNil(focused.fullDetail)
    XCTAssertEqual(TopShelfLaunchURLProtocol.detailRequestCount, 1)
    stack.path.removeLast()
  }

  func testExternalOpenClearsDeepStackButSubsequentDetailPushKeepsNormalBackOrder() throws {
    let service = makeService()
    let viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let first = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    let oldStack = ImageNavigationCoordinator(
      apiService: service, initialEntry: first.navigationEntry, startsInitialMediaLoad: false
    )
    oldStack.push(MediaInfo(tmdb_id: 43, title: "旧第二层", type: "电影"))
    oldStack.push(MediaInfo(tmdb_id: 44, title: "旧第三层", type: "电影"))
    XCTAssertEqual(oldStack.path.count, 3)
    let latest = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(latest), .preview)
    XCTAssertEqual(oldStack.path.count, 3)
    let root = oldStack.rootLifecycle
    oldStack.openExternal(latest.navigationEntry, startsMediaLoad: false)
    let stack = oldStack
    XCTAssertTrue(stack.rootLifecycle === root)
    XCTAssertFalse(root.isRemoved)
    XCTAssertEqual(stack.path.count, 1)
    let child = stack.push(MediaInfo(tmdb_id: 45, title: "新第二层", type: "电影"))
    XCTAssertEqual(child.presentationStyle, .standard)
    XCTAssertEqual(stack.path.count, 2)
    stack.path.removeLast()
    XCTAssertEqual(stack.path.count, 1)
    XCTAssertFalse(stack.lifecycle(for: latest.navigationEntry).isRemoved)
    stack.path.removeLast()
    XCTAssertEqual(stack.path.count, 0, "Top Shelf 目标只需再返回一次即到推荐根页")
  }

  func testExternalOpenPreservesOtherTabStackAndReplacesRecommendationWithoutEmptyPath() throws {
    let service = makeService()
    let viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    let recommend = ImageNavigationCoordinator(
      apiService: service, initialEntry: route.navigationEntry, startsInitialMediaLoad: false)
    let search = ImageNavigationCoordinator(
      apiService: service, initialEntry: route.navigationEntry, startsInitialMediaLoad: false)
    _ = recommend.push(route.media)
    _ = search.push(route.media)
    let searchCount = search.path.count
    var observed: [Int] = []
    let subscription = recommend.$path.dropFirst().sink { observed.append($0.count) }
    defer { subscription.cancel() }
    let next = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    _ = viewModel.acceptTopShelfRoute(next)
    XCTAssertEqual(search.path.count, searchCount)
    XCTAssertEqual(recommend.path.count, 2)
    recommend.openExternal(next.navigationEntry, startsMediaLoad: false)
    XCTAssertEqual(observed, [1], "替换时不发布空栈中间态")
    XCTAssertEqual(search.path.count, searchCount)
    recommend.path.removeLast()
    XCTAssertEqual(recommend.path.count, 0)
  }

  func testNewExternalEventReplacesPresentationAndLogoutRevokesCachedPreview() throws {
    let service = makeService()
    let viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let first = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    let second = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(first), .preview)
    XCTAssertEqual(viewModel.acceptTopShelfRoute(second), .preview)
    XCTAssertEqual(viewModel.topShelfRoute?.id, second.id)
    viewModel.finishTopShelfOpening(id: first.id)
    XCTAssertTrue(viewModel.isOpeningTopShelf, "旧页面完成不能解除新目标的优先级")
    viewModel.finishTopShelfOpening(id: second.id)
    XCTAssertFalse(viewModel.isOpeningTopShelf)

    // 退出登录在设置里操作，那时启动核对早已结束。
    viewModel.isPreparingStartupSession = false
    service.fixtureManager.logout()
    XCTAssertNil(viewModel.topShelfRoute)
    XCTAssertFalse(viewModel.canPresentContent)
    XCTAssertEqual(viewModel.acceptTopShelfRoute(second), .wait, "没登录时先等用户选好账号")
    XCTAssertTrue(viewModel.recommendNavigation.path.isEmpty)
  }

  func testDeniedCardRequestsAnotherWithdrawalAndShowsPermissionNotice() async throws {
    let service = makeService()
    TopShelfLaunchURLProtocol.automaticallyRespondToCurrentUser()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    await model.prepareStartupIfNeeded()
    let card = try TopShelfDeepLink.url(for: payload())
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "subscribe": true, "search": true], features: ["discovery.explore": false],
        user_id: 901, user_name: "launch-user", avatar: nil))
    model.accountPermissionWarning = nil

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: directory)
    }
    let store = TopShelfSharedStore(containerURL: directory)
    var reloads = 0
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: store, fetchSources: { [] },
      fetchRecommendations: { _ in XCTFail("无详情权限时不应重拉卡片"); return [] },
      storeToken: { _, _ in true }, notifyChange: { reloads += 1 })
    let notices = NotificationManager(manager: service.fixtureManager)
    let router = TopShelfNavigationRouter(store: nil)
    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .background)
      .environmentObject(notices)
      .environmentObject(manager)
      .environmentObject(router))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    await waitUntil { reloads > 0 }
    XCTAssertGreaterThan(reloads, 0)
    let afterWithdrawal = reloads
    XCTAssertEqual(model.handleTopShelfURL(card, router: router), .rejected(.detailAccessDenied))
    await waitUntil { notices.isShowing }
    XCTAssertEqual(notices.message, "当前账号没有查看详情的权限")
    XCTAssertGreaterThan(reloads, afterWithdrawal)
    XCTAssertNil(try store.loadState()?.snapshot)
    XCTAssertNil(model.topShelfRoute)
  }

  func testDetailRevocationDuringRecommendationHandoffReportsDeniedAndClearsBothStacks() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.isPreparingStartupSession = false
    let route = try XCTUnwrap(PendingTopShelfRoute(
      payload: payload()))
    XCTAssertEqual(model.acceptTopShelfRoute(route), .open)
    let retired = model.recommendNavigation
    XCTAssertEqual(retired.topEntryID, route.id)
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], features: ["discovery.explore": false],
        user_id: 901, user_name: "launch-user", avatar: nil))
    XCTAssertTrue(model.visibleTabs.contains(.recommend))
    XCTAssertTrue(retired.path.isEmpty)
    XCTAssertTrue(model.recommendNavigation.path.isEmpty)
    XCTAssertNil(model.topShelfRoute)
    XCTAssertFalse(model.isOpeningTopShelf)
    XCTAssertEqual(model.topShelfRejection?.rejection, .detailAccessDenied)
    XCTAssertEqual(model.disposition(for: route), .discard)
  }

  func testPermissionRefreshRevokesOpeningAndRetiresItsOldStack() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload(origin: .explore)))
    XCTAssertEqual(model.acceptTopShelfRoute(route), .preview)
    model.isPreparingStartupSession = false
    let retired = model.exploreNavigation
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": false, "search": true, "subscribe": false, "manage": false],
        user_id: 901, user_name: "launch-user", avatar: nil))
    XCTAssertFalse(retired === model.exploreNavigation)
    XCTAssertEqual(retired.path.count, 0)
    XCTAssertNil(model.exploreNavigation.topEntryID)
    XCTAssertNil(model.topShelfRoute)
    XCTAssertFalse(model.isOpeningTopShelf)
    model.finishTopShelfOpening(id: route.id)
    model.endTopShelfPresentation(id: route.id)
    XCTAssertNil(model.topShelfRoute, "旧呈现和返回回调不能复活已失效的入口")
    XCTAssertEqual(model.selectedTab, .home)
  }

  func testCancellingOpeningReleasesTargetAndRejectsLateCompletion() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload(origin: .explore)))
    model.prepareTopShelfRoute(route)
    XCTAssertTrue(model.isOpeningTopShelf)
    XCTAssertEqual(model.selectedTab, .home)
    XCTAssertEqual(model.acceptTopShelfRoute(route), .preview)
    let task = try XCTUnwrap(model.exploreNavigation.preloadTask(for: route.navigationEntry))
    model.cancelTopShelfOpening()
    XCTAssertNil(model.topShelfRoute)
    XCTAssertFalse(model.isOpeningTopShelf)
    XCTAssertEqual(model.exploreNavigation.path.count, 0)
    XCTAssertNil(service.mediaPreloader.peekTask(for: route.media))
    model.finishTopShelfOpening(id: route.id)
    XCTAssertFalse(model.isOpeningTopShelf)
    _ = task
  }

  /// 贵弹窗开着时放弃新到的入口，只撤销这个入口自己的交接：上一次已经打开的 Top Shelf 详情
  /// 就在弹窗下面（`topShelfRoute` 还指着它），不能被一起重置。
  func testCostlyModalDropsPendingRouteWithoutResettingPreviouslyOpenedDetail() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let opened = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(model.acceptTopShelfRoute(opened), .preview)
    model.finishTopShelfOpening(id: opened.id)
    XCTAssertEqual(model.recommendNavigation.topEntryID, opened.id)

    let token = CostlyModalToken()
    CostlyModalPresentation.register(token)
    defer { CostlyModalPresentation.unregister(token) }
    let opening = model.handleTopShelfURL(
      try TopShelfDeepLink.url(for: payload(tmdbID: 43)), router: router)

    XCTAssertEqual(opening, .interrupted, "贵弹窗开着时放弃新入口")
    XCTAssertNil(router.pendingRoute)
    XCTAssertEqual(model.topShelfRoute?.id, opened.id, "上一次入口的状态不受影响")
    XCTAssertEqual(model.recommendNavigation.topEntryID, opened.id, "弹窗下面的详情页不能被重置")
    XCTAssertEqual(model.recommendNavigation.path.count, 1)
  }

  func testOpeningWatchdogWaitsForStartupInsteadOfSelectingHiddenTab() async throws {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": false], user_id: 901, user_name: "launch-user", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "https://top-shelf-launch.local", token: user.access_token, currentUser: user)
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    XCTAssertTrue(model.isPreparingStartupSession)
    XCTAssertFalse(model.visibleTabs.contains(.recommend))
    model.scenePhaseDidChange(.active)
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    model.prepareTopShelfRoute(route)
    XCTAssertTrue(model.isOpeningTopShelf)
    XCTAssertEqual(model.acceptTopShelfRoute(route), .wait)
    XCTAssertEqual(model.selectedTab, .home)
    XCTAssertNil(model.recommendNavigation.topEntryID)
    // 看门狗超时窗口过去后，未入栈的等待路由不得被提前解除，也不得选中尚不可见的 Tab。
    try await Task.sleep(for: ContentViewModel.topShelfOpeningTimeout + .milliseconds(200))
    XCTAssertTrue(model.isOpeningTopShelf, "未入栈的等待路由不能被看门狗提前解除")
    XCTAssertEqual(model.selectedTab, .home, "不得选中尚不可见的推荐 Tab")
    XCTAssertNil(model.recommendNavigation.topEntryID)
    model.cancelTopShelfOpening()
    XCTAssertFalse(model.isOpeningTopShelf)
  }

  /// 交接期间 TabView 回前台时把选择回写成上次的 Tab：入口已入栈就立刻校正回去（目标栈不在前台时详情
  /// 出现不了、焦点只能停在 Tab 栏）；还在等启动准备时不切；交接完成后再切走才算用户离开入口。
  func testTabWriteBackDuringOpeningIsCorrectedImmediately() throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(model.acceptTopShelfRoute(route), .preview)
    XCTAssertTrue(model.isOpeningTopShelf)

    model.selectedTab = .home
    model.topShelfTabSelectionDidChange(to: .home)
    XCTAssertEqual(model.selectedTab, .recommend, "交接期间的回写立刻校正回入口所属 Tab")
    XCTAssertEqual(model.topShelfRoute?.id, route.id, "回写不能当成用户离开入口")
    XCTAssertEqual(model.recommendNavigation.topEntryID, route.id)

    model.finishTopShelfOpening(id: route.id)
    model.selectedTab = .home
    model.topShelfTabSelectionDidChange(to: .home)
    XCTAssertEqual(model.selectedTab, .home, "交接完成后切走是用户的选择")
    XCTAssertNil(model.topShelfRoute)
  }

  func testTabChangeWhileRouteWaitsForStartupIsLeftAlone() throws {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": false], user_id: 901, user_name: "launch-user", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "https://top-shelf-launch.local", token: user.access_token, currentUser: user)
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    XCTAssertTrue(model.isPreparingStartupSession)
    // 启动准备期间目标 Tab 还不可见：入口等待，不入栈。
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    model.prepareTopShelfRoute(route)
    XCTAssertEqual(model.acceptTopShelfRoute(route), .wait)
    XCTAssertTrue(model.needsTopShelfResume)
    XCTAssertFalse(model.needsTopShelfResumePolling, "启动校验期间只能等待的入口不逐帧轮询")
    model.selectedTab = .system
    model.topShelfTabSelectionDidChange(to: .system)
    XCTAssertEqual(model.selectedTab, .system, "未入栈时不切 Tab（目标不可见时也不退回首页）")
    XCTAssertTrue(model.isOpeningTopShelf, "也不放弃等待中的入口")
    model.cancelTopShelfOpening()
  }

  /// 深链在后台就入栈，目标页要等回到前台才能呈现、取得焦点：硬超时只在场景激活期间计时。
  /// 后台停留超过超时也不能结束交接（那时焦点还停在 Tab 栏，按 Menu 会退出 App）；回到前台后重新计满。
  func testOpeningWatchdogOnlyCountsWhileSceneIsActive() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.scenePhaseDidChange(.background)
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(model.acceptTopShelfRoute(route), .preview)
    try await Task.sleep(for: ContentViewModel.topShelfOpeningTimeout + .milliseconds(200))
    XCTAssertTrue(model.isOpeningTopShelf, "后台停留超过超时也不能结束交接")
    model.scenePhaseDidChange(.active)
    let partial = ContentViewModel.topShelfOpeningTimeout * 0.6
    try await Task.sleep(for: partial)
    XCTAssertTrue(model.isOpeningTopShelf, "回前台后重新计满超时")
    try await Task.sleep(for: partial)
    XCTAssertFalse(model.isOpeningTopShelf, "回前台后仍按超时兜底")
    model.endTopShelfPresentation(id: route.id)
  }

  func testOpeningWatchdogFinishesUnpresentedDetailAndCorrectsTab() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.scenePhaseDidChange(.active)
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(model.acceptTopShelfRoute(route), .preview)
    XCTAssertEqual(model.selectedTab, .recommend)
    XCTAssertTrue(model.isOpeningTopShelf)
    // 模拟 TabView 在交接期把 selection 回写成首页，且详情始终不触发 appear。
    model.selectedTab = .home
    try await Task.sleep(for: ContentViewModel.topShelfOpeningTimeout + .milliseconds(200))
    XCTAssertFalse(model.isOpeningTopShelf, "首次建栈不触发 appear 时看门狗必须兜底完成")
    XCTAssertEqual(model.selectedTab, .recommend, "兜底完成后校正回入口所属 Tab")
    XCTAssertEqual(model.topShelfRoute?.id, route.id)
    model.endTopShelfPresentation(id: route.id)
    XCTAssertNil(model.topShelfRoute)
  }

  func testTabWriteBackDuringOpeningKeepsRouteUntilHandoffFinishes() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let host = UIHostingController(rootView: MainContentView(viewModel: model, apiService: service, voiceOverEnabled: false)
      .environmentObject(service).environment(\.scenePhase, .active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(300))
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { _ = model.acceptTopShelfRoute(route) }
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertTrue(model.isOpeningTopShelf)
    // 交接期 TabView 回写首页：不能当成用户切走而清掉正在打开的路由。
    model.selectedTab = .home
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(model.topShelfRoute?.id, route.id, "交接期回写不清除正在打开的路由")
    XCTAssertTrue(model.isOpeningTopShelf)
    model.finishTopShelfOpening(id: route.id)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(model.selectedTab, .recommend, "交接完成后校正回目标 Tab")
    // 交接完成后用户再切走，才结束外部呈现。
    model.selectedTab = .home
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertNil(model.topShelfRoute, "交接完成后切走才结束外部呈现")
    XCTAssertFalse(model.isOpeningTopShelf)
  }

  func testRootAlertIsCancelledBeforePendingExploreRouteIsPresented() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .active)
      .environmentObject(router)
      .environmentObject(TopShelfManager(manager: service.fixtureManager, store: nil))
      .environmentObject(NotificationManager(manager: service.fixtureManager)))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(200))
    model.backendVersionWarning = BackendVersionWarning(backendVersion: "v3.0.3", registry: BackendCompatibilityTestFixtures.registry())
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNotNil(host.presentedViewController)
    // 走真实深链入口：安全弹窗（版本提示）被取消，但交接须等关闭转场结束，不得提前入栈。
    model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload(origin: .explore)), router: router)
    // 入口交给 ViewModel 后就消费了路由事件，待办只剩 `topShelfRoute` 一份。
    let id = try XCTUnwrap(model.topShelfRoute?.id)
    XCTAssertNil(router.pendingRoute)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    var observedCancellation = false
    while ContinuousClock.now < deadline {
      if !model.isOpeningTopShelf, model.exploreNavigation.path.count == 1 { break }
      if host.presentedViewController != nil, model.topShelfRoute?.id == id {
        observedCancellation = true
        XCTAssertTrue(model.isOpeningTopShelf)
        XCTAssertEqual(model.exploreNavigation.path.count, 0, "等关闭转场结束才建栈")
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertTrue(observedCancellation, "必须观察到接收入口后的弹窗关闭阶段")
    XCTAssertNil(model.backendVersionWarning)
    XCTAssertNil(host.presentedViewController)
    XCTAssertNil(router.pendingRoute)
    XCTAssertEqual(model.topShelfRoute?.id, id)
    XCTAssertEqual(model.selectedTab, .explore)
    XCTAssertEqual(model.exploreNavigation.path.count, 1)
    XCTAssertFalse(model.isOpeningTopShelf)
    model.isPreparingStartupSession = false
    service.fixtureManager.logout()
    XCTAssertNil(model.topShelfRoute)
  }

  /// 入口先被安全弹窗挂起、随后贵弹窗才登记：交接必须当场放弃，关掉弹窗也不能补跳。
  /// 这条走 ContentView 的呈现轮询接线，删掉 `preflight:` 接线会直接转挂。
  func testParkedHandoffIsAbandonedWhenCostlyModalAppears() async throws {
    CostlyModalPresentation.reset()
    let service = makeService()
    let model = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let host = UIHostingController(
      rootView: ContentView(viewModel: model)
        .environment(\.scenePhase, .active)
        .environmentObject(router)
        .environmentObject(TopShelfManager(manager: service.fixtureManager, store: nil))
        .environmentObject(NotificationManager(manager: service.fixtureManager)))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      CostlyModalPresentation.reset()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(200))
    // 安全弹窗挡着：入口到达后只能挂起
    host.present(UIViewController(), animated: false)
    try await Task.sleep(for: .milliseconds(100))
    model.handleTopShelfURL(
      try TopShelfDeepLink.url(for: payload()), router: router)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertNotNil(model.topShelfRoute)
    XCTAssertTrue(model.needsTopShelfResume, "入口应当停在等弹窗关闭")
    XCTAssertTrue(model.needsTopShelfResumePolling, "被弹窗挂起的入口要逐帧等呈现就绪")
    XCTAssertEqual(model.recommendNavigation.path.count, 0)

    // 贵弹窗登记：轮询的预检必须在弹窗仍然开着时就放弃这次交接
    let costlyToken = CostlyModalToken()
    CostlyModalPresentation.register(costlyToken)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertNil(model.topShelfRoute, "贵弹窗一出现就放弃，不能等它关闭")
    XCTAssertFalse(model.isOpeningTopShelf)

    // 关掉弹窗也不再补跳
    CostlyModalPresentation.unregister(costlyToken)
    host.dismiss(animated: false)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(model.recommendNavigation.path.count, 0, "取消后关掉弹窗不补跳")
  }

  func testCostlyModalCancelsTopShelfJumpAndKeepsSheet() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .active)
      .environmentObject(router)
      .environmentObject(TopShelfManager(manager: service.fixtureManager, store: nil))
      .environmentObject(NotificationManager(manager: service.fixtureManager)))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      CostlyModalPresentation.reset()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(200))
    // 模拟订阅编辑/Fork 这类贵弹窗正在呈现：真实模态 + 贵弹窗令牌注册。
    let costlyToken = CostlyModalToken()
    host.present(UIViewController(), animated: false)
    CostlyModalPresentation.register(costlyToken)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNotNil(host.presentedViewController)
    model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload()), router: router)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNotNil(host.presentedViewController, "贵弹窗不得被深链强制关闭")
    XCTAssertNil(router.pendingRoute, "贵弹窗开着时取消跳转，不留 pending 监听")
    XCTAssertEqual(model.recommendNavigation.path.count, 0, "不建详情栈")
    XCTAssertFalse(model.isOpeningTopShelf, "取消后不留交接状态")
    XCTAssertNil(model.topShelfRoute)
    // 跳转已取消：关完面板也不会补跳。
    CostlyModalPresentation.unregister(costlyToken)
    host.dismiss(animated: false)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(model.recommendNavigation.path.count, 0, "取消后关面板也不补跳")
    XCTAssertFalse(model.isOpeningTopShelf)
    service.fixtureManager.logout()
    XCTAssertNil(model.topShelfRoute)
  }

  func testRealSubscribeSheetCancelsTopShelfJumpAndKeepsSheet() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    // 纯宿主隔离验证真实 SubscribeSheet 的自注册与取消跳转。不用 ContentView 宿主：
    // 其启动任务会抢先呈现版本提示，占用 host 的呈现位导致订阅面板呈现不上（测试假象）。
    let host = UIHostingController(rootView: Color.clear)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      CostlyModalPresentation.reset()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(200))
    // 呈现真实订阅编辑面板（与详情页同一 SubscribeSheet），验证其自注册贵弹窗标记。
    let sheet = UIHostingController(rootView: SubscribeSheet(
      apiService: service,
      subscribe: Subscribe(id: 9001, name: "订阅保护测试", type: "电影", season: nil, tmdbid: 42),
      isNewSubscription: true).environmentObject(service))
    host.present(sheet, animated: false)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(CostlyModalPresentation.isPresenting, "真实订阅面板应注册贵弹窗标记")
    XCTAssertNotNil(host.presentedViewController)
    model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload()), router: router)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertNotNil(host.presentedViewController, "订阅面板不得被 Top Shelf 强制关闭")
    XCTAssertNil(router.pendingRoute, "贵弹窗开着时取消跳转，不留 pending 监听")
    XCTAssertEqual(model.recommendNavigation.path.count, 0)
    XCTAssertFalse(model.isOpeningTopShelf, "取消后不留交接状态")
    service.fixtureManager.logout()
  }

  func testRealSubscribeSheetCloseReleasesRegistrationAndTopShelfCompletes() async throws {
    let service = makeService()
    let model = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let host = UIHostingController(rootView: Color.clear)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      CostlyModalPresentation.reset()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(200))
    // 内联呈现（测试不持强引用）：关闭后宿主控制器与令牌释放，验证登记自动失效、Top Shelf 恢复。
    host.present(UIHostingController(rootView: SubscribeSheet(
      apiService: service,
      subscribe: Subscribe(id: 9002, name: "关闭注销测试", type: "电影", season: nil, tmdbid: 42),
      isNewSubscription: true).environmentObject(service)), animated: false)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(CostlyModalPresentation.isPresenting, "呈现时应注册")
    host.dismiss(animated: false)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertFalse(CostlyModalPresentation.isPresenting, "面板关闭后登记须释放，不得残留卡死 Top Shelf")
    model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload()), router: router)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertNil(router.pendingRoute, "登记释放后 Top Shelf 须正常交接")
    XCTAssertEqual(model.recommendNavigation.path.count, 1)
    service.fixtureManager.logout()
  }

  func testCostlyRegistrationHealsWhenOwnerDeallocated() {
    CostlyModalPresentation.reset()
    var token: CostlyModalToken? = CostlyModalToken()
    CostlyModalPresentation.register(token!)
    XCTAssertTrue(CostlyModalPresentation.isPresenting)
    // 模拟视图被直接销毁、注销回调未触发：令牌释放后弱引用置空，登记须自动愈合。
    token = nil
    XCTAssertFalse(CostlyModalPresentation.isPresenting, "令牌释放后登记须自动失效，不得卡死 Top Shelf")
  }

  /// 同一账号的有效权限变化会重建导航栈。目标 Tab 仍可访问时要在新栈里续接用户的点击，
  /// 否则路由还在等待旧页面呈现，用户既看不到目标页，也退不出等待状态。
  func testPermissionRefreshRehandsOffCardIntoNewStack() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    let retired = viewModel.recommendNavigation
    XCTAssertEqual(retired.path.count, 1)
    XCTAssertTrue(viewModel.isOpeningTopShelf)

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    await waitUntil { viewModel.recommendNavigation.path.count == 1 }

    XCTAssertFalse(retired === viewModel.recommendNavigation, "会话身份变化会整棵换栈")
    XCTAssertTrue(retired.path.isEmpty)
    XCTAssertEqual(viewModel.recommendNavigation.path.count, 1, "新栈里要重新交接同一个详情入口")
    let rehanded = try XCTUnwrap(viewModel.topShelfRoute)
    XCTAssertNotEqual(rehanded.id, route.id, "换栈续接必须换新入口身份，旧栈迟到的回调不能取消新交接")
    XCTAssertEqual(rehanded.payload, route.payload, "续接的是同一次点击")
    XCTAssertEqual(viewModel.recommendNavigation.topEntryID, rehanded.id)
    XCTAssertTrue(viewModel.isOpeningTopShelf)
    XCTAssertNil(viewModel.topShelfRejection, "能继续打开就不该提示失败")
  }

  /// 续接主屏入口要用新 `SessionScope` 的预载器。若沿用旧预载器，任务会随旧作用域取消，
  /// 新导航栈虽然有目标页，却没有可接管的预载任务。
  func testRehandoffRunsAfterSessionScopeIsReplaced() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    await waitUntil { viewModel.recommendNavigation.path.count == 1 }

    XCTAssertFalse(viewModel.needsTopShelfResume)
    XCTAssertNotNil(
      viewModel.recommendNavigation.topEntryID,
      "续接后的入口仍在当前会话的导航栈里")
    let media = try XCTUnwrap(TopShelfNavigationRouter.media(from: route.payload))
    XCTAssertNotNil(
      service.mediaPreloader.peekTask(for: media),
      "续接后的预载任务必须挂在当前会话的预载器上，不能留在随旧作用域被取消的那一份")
  }

  /// 启动核对期间已经显示出来的详情，核对后权限变了、主界面要重建，也接着打开。
  func testDetailShownDuringStartupCheckReopensAfterPermissionRefresh() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    viewModel.finishTopShelfOpening(id: route.id)

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    await waitUntil { viewModel.recommendNavigation.path.count == 1 }

    XCTAssertEqual(viewModel.topShelfRoute?.payload, route.payload)
    XCTAssertEqual(viewModel.recommendNavigation.topEntryID, viewModel.topShelfRoute?.id)
    XCTAssertEqual(viewModel.selectedTab, .recommend)
    viewModel.cancelTopShelfOpening()
  }

  /// 已呈现过的交接不能被权限刷新重放。
  func testCompletedHandoffIsNotReplayedOnPermissionRefresh() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    viewModel.isPreparingStartupSession = false
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .open)
    viewModel.finishTopShelfOpening(id: route.id)
    XCTAssertFalse(viewModel.isOpeningTopShelf)
    viewModel.selectedTab = .home

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    await settleMainQueue()

    XCTAssertEqual(viewModel.recommendNavigation.path.count, 0, "已完成的交接不能被重放")
    XCTAssertFalse(viewModel.isOpeningTopShelf)
    XCTAssertFalse(viewModel.needsTopShelfResume)
    XCTAssertNil(viewModel.topShelfRoute, "已完成交接的旧入口要随旧栈结束")
    XCTAssertEqual(viewModel.selectedTab, .home, "不是交接中的旧入口不能再影响 Tab 选择")
  }

  /// 同一次点击只能有一份待办：入口交给 ViewModel 后必须消费路由事件，
  /// 且任何重复推进都不能重建已经建好的详情生命周期（`openExternal` 会释放旧栈再 prepare，
  /// 路径形状和 `topEntryID` 都看不出差别，只能用生命周期实例判断）。
  func testHandoffConsumesRouterEventExactlyOnce() throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let cardPayload = payload()

    XCTAssertEqual(
      viewModel.handleTopShelfURL(try TopShelfDeepLink.url(for: cardPayload), router: router),
      .accepted)
    XCTAssertNil(router.pendingRoute, "入口交给 ViewModel 后路由事件必须被消费")

    let coordinator = viewModel.recommendNavigation
    let pushedID = try XCTUnwrap(coordinator.topEntryID)
    let media = try XCTUnwrap(TopShelfNavigationRouter.media(from: cardPayload))
    let entry = ImageNavigationEntry(id: pushedID, route: .media(media))
    let lifecycle = coordinator.lifecycle(for: entry)

    viewModel.advanceTopShelfHandoff()

    XCTAssertTrue(
      coordinator.lifecycle(for: entry) === lifecycle,
      "重复推进不能重建已入栈的详情生命周期")
    XCTAssertEqual(coordinator.path.count, 1)
  }

  /// 交接还没结束、用户已经点进子页面时，回前台不能把原卡片当成"还没入栈"再入栈一次，
  /// 否则 `openExternal` 会把两层路径换成一层，子页面的生命周期被释放。
  func testResumeDoesNotReplayCardAlreadyCoveredByChildPage() throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)

    let coordinator = viewModel.recommendNavigation
    XCTAssertEqual(coordinator.path.count, 1)
    // 焦点交接尚未完成，用户已经进入下一层
    coordinator.push(MediaInfo(tmdb_id: 99, title: "子页面", type: "电影"))
    XCTAssertEqual(coordinator.path.count, 2)
    XCTAssertFalse(viewModel.needsTopShelfResume, "入口已在栈里，不能再被判成待续接")

    viewModel.scenePhaseDidChange(.active)

    XCTAssertEqual(coordinator.path.count, 2, "回前台不能把子页面顶掉")
    XCTAssertNotEqual(coordinator.topEntryID, route.id)
    XCTAssertFalse(viewModel.isOpeningTopShelf, "被子页面覆盖之后交接应当结束，不能挂死")
  }

  /// 冷启动时序：会话发布时同步换好入口身份（旧回调立刻失效），异步续接只负责入栈，
  /// 启动完成路径已经入栈后不能再建一遍详情生命周期。
  func testSessionChangeRenewsIdentitySynchronouslyAndPushesOnce() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))

    let renewed = try XCTUnwrap(viewModel.topShelfRoute)
    XCTAssertNotEqual(renewed.id, route.id, "身份必须在会话发布时同步换新，不能等异步任务")
    // 旧栈迟到的回调必须已经失效
    viewModel.finishTopShelfOpening(id: route.id)
    XCTAssertTrue(viewModel.isOpeningTopShelf, "旧入口的呈现完成回调不能结束新交接")
    viewModel.endTopShelfPresentation(id: route.id)
    XCTAssertEqual(viewModel.topShelfRoute?.id, renewed.id, "旧入口的返回回调不能清掉新交接")

    // 启动完成路径先入栈（异步续接还没跑）
    XCTAssertEqual(viewModel.acceptTopShelfRoute(renewed), .preview)
    XCTAssertEqual(viewModel.recommendNavigation.path.count, 1)
    let media = try XCTUnwrap(TopShelfNavigationRouter.media(from: renewed.payload))
    let entry = ImageNavigationEntry(id: renewed.id, route: .media(media))
    let lifecycle = viewModel.recommendNavigation.lifecycle(for: entry)

    // 异步续接跑完不能再入栈一次
    await settleMainQueue()
    XCTAssertEqual(viewModel.recommendNavigation.path.count, 1)
    XCTAssertEqual(viewModel.recommendNavigation.topEntryID, renewed.id)
    XCTAssertTrue(
      viewModel.recommendNavigation.lifecycle(for: entry) === lifecycle,
      "异步续接不能重建已经入栈的详情生命周期")
  }

  /// 已完成的入口不代表任何在途交接，换账号时不能重新打开。
  func testCompletedHandoffIsNotReopenedWhenTheAccountChanges() throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    viewModel.isPreparingStartupSession = false
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .open)
    viewModel.finishTopShelfOpening(id: route.id)

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "other-token",
      currentUser: Token(
        access_token: "other-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], user_id: 902, user_name: "other-user", avatar: nil))

    XCTAssertNil(viewModel.topShelfRoute)
    XCTAssertNil(viewModel.topShelfRejection, "已完成的入口不该在换账号时提示失败")
  }

  /// 入口已被子页面覆盖、但看门狗还没到时换栈：交接在语义上已经结束，
  /// 不能把用户已经离开的原卡片在新栈里重新打开。
  func testSessionChangeDoesNotReplayHandoffCoveredByChildPage() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    XCTAssertTrue(viewModel.isOpeningTopShelf)

    // 交接还没收到 `didPresent`/看门狗，用户已经点进下一层。
    viewModel.recommendNavigation.push(MediaInfo(tmdb_id: 99, title: "子页面", type: "电影"))
    XCTAssertEqual(viewModel.recommendNavigation.path.count, 2)

    // 同账号权限变化：整棵换栈，但已离开的入口不能续接。
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    // 换栈后的续接在下一个主线程任务里执行，等它跑完再看新栈有没有被重放。
    await settleMainQueue()

    XCTAssertNil(viewModel.topShelfRoute, "被子页面覆盖的入口必须随换栈结束")
    XCTAssertFalse(viewModel.isOpeningTopShelf)
    XCTAssertEqual(viewModel.recommendNavigation.path.count, 0, "不能在新栈重放已离开的入口")
    XCTAssertFalse(viewModel.needsTopShelfResume)
    XCTAssertNil(viewModel.topShelfRejection, "用户自己走开的入口不该提示失败")
    XCTAssertEqual(viewModel.selectedTab, .home, "旧栈整棵换掉，和已完成的交接一样回到首页")
  }

  /// 入口已被子页面覆盖时换账号：同样不能重新打开。
  func testAccountChangeDoesNotReopenCoveredHandoff() throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    viewModel.recommendNavigation.push(MediaInfo(tmdb_id: 99, title: "子页面", type: "电影"))

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "other-token",
      currentUser: Token(
        access_token: "other-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], user_id: 902, user_name: "other-user", avatar: nil))

    XCTAssertNil(viewModel.topShelfRoute)
    XCTAssertFalse(viewModel.isOpeningTopShelf)
    XCTAssertNil(
      viewModel.topShelfRejection,
      "用户已经离开的入口在换账号时不该提示失败")
    XCTAssertEqual(viewModel.selectedTab, .home, "换账号不能停在旧账号入口所属的 Tab")
  }

  /// 预检必须在模态/转场判定之前执行：贵弹窗期间也要能取消交接，且取消后本帧不再继续。
  func testPresentationReadyRunsPreflightBeforeModalCheck() throws {
    var preflights = 0
    var actions = 0
    var editingGates = 0
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let root = UIViewController()
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    let controller = PresentationReadyAction.Controller()
    root.addChild(controller)
    controller.view.frame = root.view.bounds
    root.view.addSubview(controller.view)
    controller.didMove(toParent: root)
    controller.cancelsEditing = true
    controller.canCancelEditing = {
      editingGates += 1
      return true
    }
    controller.preflight = {
      preflights += 1
      return false
    }
    controller.action = { actions += 1 }

    let modal = UIViewController()
    root.present(modal, animated: false)
    XCTAssertNotNil(root.presentedViewController, "模态必须已经呈现")

    controller.checkPresentation()

    XCTAssertEqual(preflights, 1, "预检必须在模态检查之前执行")
    XCTAssertEqual(editingGates, 0, "预检必须在 endEditing 门禁之前执行")
    XCTAssertEqual(actions, 0, "预检返回 false 时本帧不再继续")
  }

  /// 预检返回 false 时必须短路本帧动作；这里没有模态，排除被模态检查顺带挡住的可能。
  func testPresentationReadyStopsFrameWhenPreflightCancels() throws {
    var preflights = 0
    var actions = 0
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let root = UIViewController()
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    let controller = PresentationReadyAction.Controller()
    root.addChild(controller)
    controller.view.frame = root.view.bounds
    root.view.addSubview(controller.view)
    controller.didMove(toParent: root)
    controller.viewDidAppear(false)
    controller.preflight = {
      preflights += 1
      return false
    }
    controller.action = { actions += 1 }

    controller.checkPresentation()

    XCTAssertEqual(preflights, 1)
    XCTAssertEqual(actions, 0, "预检返回 false 时本帧不再执行动作")
  }

  /// 卡片被子页面覆盖后用户切走 Tab：交接到此结束，超时兜底也不能把 Tab 抢回来。
  func testTabSwitchAfterChildPageEndsHandoffWithoutSnappingBack() throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    XCTAssertEqual(viewModel.selectedTab, .recommend)

    viewModel.recommendNavigation.push(MediaInfo(tmdb_id: 99, title: "子页面", type: "电影"))
    viewModel.selectedTab = .home
    viewModel.topShelfTabSelectionDidChange(to: .home)

    XCTAssertEqual(viewModel.selectedTab, .home, "不能把用户切走的 Tab 抢回来")
    XCTAssertFalse(viewModel.isOpeningTopShelf, "覆盖后切走 Tab 应当结束交接")
    XCTAssertNil(viewModel.topShelfRoute)
  }

  /// 取消编辑必须在调用点做动态门禁：轮询已经在跑时，弹窗登记变化不会触发 SwiftUI 重算。
  func testReadyActionSkipsEndEditingWhileCostlyModalRegistered() {
    XCTAssertTrue(
      PresentationReadyAction.shouldCancelEditing(cancelsEditing: true, canCancelEditing: nil))
    XCTAssertFalse(
      PresentationReadyAction.shouldCancelEditing(
        cancelsEditing: true, canCancelEditing: { false }))
    XCTAssertTrue(
      PresentationReadyAction.shouldCancelEditing(
        cancelsEditing: true, canCancelEditing: { true }))
    XCTAssertFalse(
      PresentationReadyAction.shouldCancelEditing(
        cancelsEditing: false, canCancelEditing: { true }))
  }

  /// 贵弹窗（订阅/Fork）登记有效时，挂起的入口必须放弃，不能插到弹窗下面。
  func testCostlyModalAbandonsParkedHandoff() async throws {
    CostlyModalPresentation.reset()
    defer { CostlyModalPresentation.reset() }
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)

    // 换到看不到目标 Tab 的会话：入口挂起等启动校验，而不是继续播放在旧栈里。
    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": false, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    await settleMainQueue()
    XCTAssertTrue(viewModel.needsTopShelfResume)

    let token = CostlyModalToken()
    CostlyModalPresentation.register(token)
    viewModel.advanceTopShelfHandoff()

    XCTAssertNil(viewModel.topShelfRoute)
    XCTAssertFalse(viewModel.isOpeningTopShelf)
  }

  /// 入口已经入栈、只等呈现：贵弹窗不该结束这次交接（用户在详情页打开订阅面板）。
  func testCostlyModalDoesNotAbandonHandoffAlreadyInStack() throws {
    CostlyModalPresentation.reset()
    defer { CostlyModalPresentation.reset() }
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    XCTAssertEqual(viewModel.recommendNavigation.topEntryID, route.id)

    let token = CostlyModalToken()
    CostlyModalPresentation.register(token)
    viewModel.advanceTopShelfHandoff()

    XCTAssertEqual(viewModel.topShelfRoute?.id, route.id, "已入栈的交接不受贵弹窗影响")
    XCTAssertTrue(viewModel.isOpeningTopShelf)
  }

  /// 换栈后目标 Tab 暂时不可见：先挂起，不能提前入栈把 `canPresentContent` 顶成真。
  func testRehandoffWaitsWhenTargetTabIsNotVisibleYet() async throws {
    let service = makeService()
    let viewModel = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let route = try XCTUnwrap(
      PendingTopShelfRoute(
        payload: payload()))
    XCTAssertEqual(viewModel.acceptTopShelfRoute(route), .preview)
    XCTAssertEqual(viewModel.selectedTab, .recommend)

    service.replaceSessionForTesting(
      baseURL: service.baseURL, token: "launch-token",
      currentUser: Token(
        access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": false, "search": true, "subscribe": true, "manage": true],
        user_id: 901, user_name: "launch-user", avatar: nil))
    await settleMainQueue()

    XCTAssertEqual(viewModel.visibleTabs.first, .search)
    XCTAssertEqual(viewModel.selectedTab, .home, "目标标签暂不可见时应回到媒体库")
    XCTAssertEqual(viewModel.recommendNavigation.path.count, 0, "目标 Tab 不可见时不能入栈")
    XCTAssertTrue(viewModel.needsTopShelfResume)
    XCTAssertTrue(viewModel.isOpeningTopShelf)
  }

  func testRootNavigationPopRetiresDeferredTaskAndKeepsOrdinaryPushStyle() throws {
    let service = makeService()
    let route = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    let coordinator = ImageNavigationCoordinator(
      apiService: service,
      initialEntry: route.navigationEntry,
      startsInitialMediaLoad: false
    )
    let lifecycle = coordinator.lifecycle(for: route.navigationEntry)
    coordinator.path.removeLast()
    XCTAssertEqual(coordinator.path.count, 0)
    XCTAssertTrue(lifecycle.isRemoved)
    coordinator.startDeferredMediaLoads()
    XCTAssertEqual(TopShelfLaunchURLProtocol.detailRequestCount, 0)
    let ordinary = coordinator.push(
      ResourceSearchRequest(
        keyword: "普通入口", type: nil, area: nil, title: nil,
        year: nil, season: nil, mediaInfo: nil, sites: nil
      ))
    XCTAssertEqual(ordinary.presentationStyle, .standard)
    coordinator.path.removeLast()
  }

  func testReplacingWholeNavigationTreeReleasesOldOwnersWithoutCancellingNewOwner() throws {
    let service = makeService()
    let oldRoute = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    let newRoute = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    var oldStack: ImageNavigationCoordinator? = ImageNavigationCoordinator(
      apiService: service, initialEntry: oldRoute.navigationEntry, startsInitialMediaLoad: false
    )
    let oldLifecycle = try XCTUnwrap(oldStack?.lifecycle(for: oldRoute.navigationEntry))
    weak var task = oldStack?.preloadTask(for: oldRoute.navigationEntry)
    var newStack: ImageNavigationCoordinator? = ImageNavigationCoordinator(
      apiService: service, initialEntry: newRoute.navigationEntry, startsInitialMediaLoad: false
    )
    let newLifecycle = try XCTUnwrap(newStack?.lifecycle(for: newRoute.navigationEntry))
    XCTAssertNotNil(task)
    XCTAssertTrue(newStack?.preloadTask(for: newRoute.navigationEntry) === task)

    oldStack = nil
    XCTAssertTrue(oldLifecycle.isRemoved)
    XCTAssertFalse(oldLifecycle.keepsActivePageImages)
    XCTAssertFalse(newLifecycle.isRemoved)
    XCTAssertTrue(service.mediaPreloader.peekTask(for: newRoute.media) === task)

    newStack = nil
    XCTAssertTrue(newLifecycle.isRemoved)
    XCTAssertNil(service.mediaPreloader.peekTask(for: newRoute.media))
    XCTAssertNil(task)
  }

  func testAcceptedExternalEventImmediatelyRejectsLateActionsFromRetainedOldStack() throws {
    let service = makeService()
    let viewModel = ContentViewModel(manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let oldRoute = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))
    let oldStack = ImageNavigationCoordinator(
      apiService: service, initialEntry: oldRoute.navigationEntry, startsInitialMediaLoad: false
    )
    oldStack.setStackForeground(true)
    let source = oldStack.sourceToken()
    let lifecycle = oldStack.lifecycle(for: oldRoute.navigationEntry)
    let nextRoute = try XCTUnwrap(PendingTopShelfRoute(payload: payload()))

    XCTAssertEqual(viewModel.acceptTopShelfRoute(nextRoute), .preview)
    XCTAssertEqual(oldStack.path.count, 1, "广播不清除其他 Tab 的导航路径")
    XCTAssertFalse(lifecycle.isRemoved)
    XCTAssertNil(oldStack.push(nextRoute.media, ifCurrent: source))
    oldStack.resetDetailHistory()
    XCTAssertTrue(lifecycle.isRemoved)
    XCTAssertEqual(oldStack.path.count, 0)
    XCTAssertNotNil(service.mediaPreloader.peekTask(for: oldRoute.media), "目标栈已取得同媒体的新 owner")
    oldStack.setStackPresentation(isSelected: true, scenePhase: .active)
    XCTAssertTrue(oldStack.isStackInteractive, "根页可继续交互，但旧详情动作不能复用")
    XCTAssertFalse(oldStack.rootLifecycle.isRemoved)
    XCTAssertNil(oldStack.push(nextRoute.media, ifCurrent: source))
    oldStack.startDeferredMediaLoads()
    XCTAssertEqual(TopShelfLaunchURLProtocol.detailRequestCount, 0)

    let newStack = ImageNavigationCoordinator(
      apiService: service, initialEntry: nextRoute.navigationEntry, startsInitialMediaLoad: false
    )
    XCTAssertEqual(newStack.path.count, 1)
    XCTAssertFalse(newStack.lifecycle(for: nextRoute.navigationEntry).isRemoved)
    XCTAssertNotNil(service.mediaPreloader.peekTask(for: nextRoute.media))
  }

  /// 卡片只看现在是谁在用，跟当初是谁的推荐无关。
  func testCardOpensAccordingToCurrentViewersAccess() throws {
    let rows: [(permissions: [String: Bool], features: [String: Bool], tab: ContentViewModel.Tab?)] = [
      (["discovery": true], [:], .recommend),
      (["discovery": true], ["discovery.recommend": false], .explore),
      (["discovery": true], ["discovery.explore": false], nil),
      (["discovery": false, "search": true], [:], nil),
    ]
    for row in rows {
      let service = makeService(permissions: row.permissions, features: row.features)
      let model = ContentViewModel(
        manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
      model.isPreparingStartupSession = false
      let url = try TopShelfTestArtwork.olderVersionLink(
        for: payload(), sessionID: "someone-else", accountKey: "8899001122334455")
      let opening = model.handleTopShelfURL(url, router: TopShelfNavigationRouter(store: nil))
      guard let tab = row.tab else {
        XCTAssertEqual(opening, .rejected(.detailAccessDenied), "\(row)")
        XCTAssertEqual(model.topShelfRejection?.rejection, .detailAccessDenied)
        XCTAssertNil(model.topShelfRoute)
        continue
      }
      XCTAssertEqual(opening, .accepted, "\(row)")
      XCTAssertEqual(model.selectedTab, tab, "\(row)")
      XCTAssertEqual(model.navigation(for: tab).topEntryID, model.topShelfRoute?.id)
      model.cancelTopShelfOpening()
    }
  }

  /// 已登录但账号资料没读到：是没连上服务器，不能说成没有权限，也不能因此撤下货架。
  func testCardReportsMissingAccountInsteadOfDeniedAccess() throws {
    let service = APIService.isolatedTestingInstance()
    service.replaceSessionForTesting(
      baseURL: "https://top-shelf-launch.local", token: "launch-token", currentUser: nil)
    let model = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.isPreparingStartupSession = false
    XCTAssertEqual(
      model.handleTopShelfURL(
        try TopShelfDeepLink.url(for: payload()), router: TopShelfNavigationRouter(store: nil)),
      .rejected(.accountUnavailable))
    XCTAssertEqual(model.topShelfRejection?.rejection, .accountUnavailable)
    XCTAssertNil(model.topShelfRoute)
  }

  /// 还在确认 TMDB 条目时，来源详情先返回也不套用：不为马上要换掉的页面发请求，内容也不会连换两次。
  func testSourceDetailIsNotAppliedWhileTMDBTargetIsPending() async throws {
    let service = makeService(permissions: ["discovery": true, "search": true, "subscribe": true, "manage": false])
    let stack = ImageNavigationCoordinator(apiService: service)
    defer { stack.retire() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123", title: "测试电影", type: "电影")
    let entry = ImageNavigationEntry(route: .media(source), presentationStyle: .direct)
    var pending: CheckedContinuation<Void, Never>?
    stack.openExternal(entry, startsMediaLoad: true) {
      await withCheckedContinuation { pending = $0 }
      return nil
    }
    let host = UIHostingController(rootView: TabView {
      RecommendView(isSelected: true, navigationCoordinator: stack)
    }
    .environmentObject(service)
    .environmentObject(MediaActionHandler(apiService: service))
    .environment(\.scenePhase, .active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      pending?.resume()
      window.isHidden = true
      window.rootViewController = nil
      previousKeyWindow?.makeKey()
    }
    await waitUntil(timeout: 5) { pending != nil && stack.preloadTask(for: entry)?.fullDetail != nil }
    XCTAssertNotNil(stack.preloadTask(for: entry)?.fullDetail)
    XCTAssertTrue(stack.isResolvingDetailTarget(entryID: entry.id))
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(TopShelfLaunchURLProtocol.paths(containing: "subscribe/media"), [])

    // 确认不出 TMDB 条目，留在来源页：这时才套用来源详情。
    pending?.resume()
    pending = nil
    await waitUntil(timeout: 3) { !TopShelfLaunchURLProtocol.paths(containing: "subscribe/media").isEmpty }
    XCTAssertFalse(TopShelfLaunchURLProtocol.paths(containing: "subscribe/media").isEmpty)
  }

  func testCardFollowsDefaultTMDBDetailSettingLikeCardsInTheApp() async throws {
    let key = "defaultOpenTMDBDetail"
    let previous = UserDefaults.standard.object(forKey: key)
    defer { UserDefaults.standard.set(previous, forKey: key) }
    let card = payload(tmdbID: 42, doubanID: "123")
    for enabled in [true, false] {
      UserDefaults.standard.set(enabled, forKey: key)
      let service = makeService(backendVersion: "v3.3.5")
      let model = ContentViewModel(
        manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
      model.isPreparingStartupSession = false
      XCTAssertEqual(
        model.handleTopShelfURL(
          try TopShelfDeepLink.url(for: card), router: TopShelfNavigationRouter(store: nil)), .accepted)
      let route = try XCTUnwrap(model.topShelfRoute)
      let opened = try XCTUnwrap(model.recommendNavigation.detailTarget(for: route.navigationEntry))
      XCTAssertEqual(opened.identity?.source, enabled ? "themoviedb" : "douban")
      model.cancelTopShelfOpening()
    }
  }

  /// 确认 TMDB 条目要等页面真正到前台才做；中途页面被切走，回来重新确认，不留在原来源。
  func testTMDBConfirmationWaitsForForegroundAndRestartsAfterInterruption() async throws {
    let service = APIService.detailTestingInstance()
    let stack = ImageNavigationCoordinator(apiService: service)
    defer { stack.retire() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123", title: "测试电影", type: "电影")
    let target = MediaInfo(tmdb_id: 42, source: "themoviedb", title: "测试电影", type: "电影")
    let entry = ImageNavigationEntry(route: .media(source), presentationStyle: .direct)
    var attempts = 0
    var pending: CheckedContinuation<Void, Never>?
    stack.openExternal(entry, startsMediaLoad: true) {
      attempts += 1
      if attempts == 1 { await withCheckedContinuation { pending = $0 } }
      return Task.isCancelled ? nil : target
    }
    await settleMainQueue()
    XCTAssertEqual(attempts, 0, "还在后台时不确认")
    XCTAssertTrue(stack.isResolvingDetailTarget(entryID: entry.id))

    stack.setStackPresentation(isSelected: true, scenePhase: .active)
    await waitUntil { pending != nil }
    XCTAssertEqual(attempts, 1)
    stack.setStackPresentation(isSelected: false, scenePhase: .active)
    pending?.resume()
    await settleMainQueue()
    XCTAssertEqual(stack.detailTarget(for: entry)?.douban_id, "123")
    XCTAssertTrue(stack.isResolvingDetailTarget(entryID: entry.id), "被切走不算确认失败")

    stack.setStackPresentation(isSelected: true, scenePhase: .active)
    await waitUntil { stack.detailTarget(for: entry)?.tmdb_id == 42 }
    XCTAssertEqual(attempts, 2)
    XCTAssertEqual(stack.detailTarget(for: entry)?.tmdb_id, 42)
  }

  func testPlaybackFailureAlertGivesWayToTopShelfCard() async throws {
    TopShelfLaunchURLProtocol.automaticallyRespondToCurrentUser()
    let service = makeService(permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true])
    let manager = service.fixtureManager
    let model = ContentViewModel(manager: manager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    let router = TopShelfNavigationRouter(store: nil)
    let host = UIHostingController(rootView: ContentView(viewModel: model)
      .environment(\.scenePhase, .active)
      .environmentObject(router)
      .environmentObject(TopShelfManager(manager: manager, store: nil))
      .environmentObject(NotificationManager(manager: manager)))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
      manager.logout()
    }
    await waitUntil(timeout: 3) { !model.isPreparingStartupSession && host.view.window != nil }
    XCTAssertFalse(model.isPreparingStartupSession)
    XCTAssertNil(PresentationReadyAction.firstPresentedModal())
    let coordinator = manager.current.sessionScope.playbackCoordinator
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.2")
    coordinator.play(media: nil) { throw PlaybackError.disabledInSettings }
    await waitUntil(timeout: 3) { host.presentedViewController?.presentedViewController != nil }
    XCTAssertNotNil(coordinator.failure, "全屏界面确认错误之前不能提前退出")
    XCTAssertNotNil(host.presentedViewController?.presentedViewController, "错误弹窗在本次起播界面中显示")
    XCTAssertTrue(PresentationReadyAction.isModalPresenting)
    XCTAssertEqual(
      model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload(origin: .explore)), router: router), .accepted)
    await waitUntil(timeout: 4) { model.exploreNavigation.path.count == 1 && !model.isOpeningTopShelf }
    XCTAssertFalse(PresentationReadyAction.isModalPresenting)
    XCTAssertEqual(model.exploreNavigation.path.count, 1)
    XCTAssertEqual(model.exploreNavigation.topEntryID, model.topShelfRoute?.id)
    XCTAssertNil(model.topShelfRejection)
  }

  func testUnclosableAlertGivesUpAfterFiveSecondsAndNextCardStillOpens() async throws {
    let service = makeService()
    let model = ContentViewModel(
      manager: service.fixtureManager, compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.isPreparingStartupSession = false
    model.scenePhaseDidChange(.active)
    let host = UIViewController()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    host.present(UIViewController(), animated: false)
    await waitUntil { host.presentedViewController != nil }
    let router = TopShelfNavigationRouter(store: nil)
    XCTAssertEqual(model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload()), router: router), .accepted)
    XCTAssertNil(model.recommendNavigation.topEntryID)
    try await Task.sleep(for: ContentViewModel.topShelfOpeningTimeout + .milliseconds(300))
    XCTAssertTrue(model.isOpeningTopShelf, "弹窗关得慢也继续等")
    await waitUntil(timeout: 4) { !model.isOpeningTopShelf }
    XCTAssertEqual(model.topShelfRejection?.rejection, .timedOut)
    XCTAssertNil(model.topShelfRoute)

    host.dismiss(animated: false)
    await waitUntil { host.presentedViewController == nil }
    XCTAssertEqual(
      model.handleTopShelfURL(try TopShelfDeepLink.url(for: payload(tmdbID: 43)), router: router), .accepted)
    XCTAssertEqual(model.recommendNavigation.topEntryID, model.topShelfRoute?.id)
    model.cancelTopShelfOpening()
  }

  /// 让排到主线程的续接收尾任务（`Task { @MainActor }`）有机会执行。
  private func settleMainQueue() async {
    for _ in 0..<20 { await Task.yield() }
  }

  private func waitUntil(
    timeout: TimeInterval = 1, _ condition: @MainActor () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
      try? await Task.sleep(for: .milliseconds(2))
    }
  }

  private func makeService(
    permissions: [String: Bool] = ["discovery": true, "search": false, "subscribe": false, "manage": false],
    features: [String: Bool] = [:], backendVersion: String? = nil
  ) -> APIService {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "launch-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: permissions, features: features, user_id: 901, user_name: "launch-user", avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://top-shelf-launch.local", token: user.access_token, currentUser: user
    )
    if let backendVersion { service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion) }
    return service
  }

  private func payload(
    tmdbID: Int? = 42, doubanID: String? = nil, type: String = "电影", season: Int? = nil,
    origin: TopShelfEntryOrigin = .recommend
  ) -> TopShelfRoutePayload {
    TopShelfRoutePayload(
      entryOrigin: origin, source: doubanID == nil ? "themoviedb" : "douban",
      mediaID: nil, mediaIDPrefix: nil, tmdbID: tmdbID, doubanID: doubanID, bangumiID: nil,
      anilistID: nil, imdbID: nil, tvdbID: nil, title: "本地标题", type: type,
      year: "2026", season: season, posterPath: nil, collectionID: nil,
      overview: "本地简介", voteAverage: 8.5
    )
  }
}

@MainActor
private final class TopShelfFocusTestHost<Content: View>: UIHostingController<Content> {
  weak var contentFocus: UIView?
  override var preferredFocusEnvironments: [UIFocusEnvironment] {
    contentFocus.map { [$0] } ?? super.preferredFocusEnvironments
  }
}

private final class TopShelfLaunchURLProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var pendingUser: TopShelfLaunchURLProtocol?
  nonisolated(unsafe) private static var detailCount = 0
  nonisolated(unsafe) private static var onCurrentUser: (@Sendable () -> Void)?
  nonisolated(unsafe) private static var onDetail: (@Sendable () -> Void)?
  nonisolated(unsafe) private static var onDetailCancelled: (@Sendable () -> Void)?
  nonisolated(unsafe) private static var onRecognition: (@Sendable () -> Void)?
  nonisolated(unsafe) private static var pendingRecognition: TopShelfLaunchURLProtocol?
  nonisolated(unsafe) private static var pendingDetail: TopShelfLaunchURLProtocol?
  nonisolated(unsafe) private static var holdsDetails = false
  nonisolated(unsafe) private static var automaticCurrentUser = false
  nonisolated(unsafe) private static var imageCount = 0
  nonisolated(unsafe) private static var requestedPaths: [String] = []

  static func paths(containing text: String) -> [String] {
    lock.withLock { requestedPaths.filter { $0.contains(text) } }
  }

  static var imageRequestCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return imageCount
  }

  static func holdDetailResponses() {
    lock.lock()
    defer { lock.unlock() }
    holdsDetails = true
  }

  static func releaseDetailResponse() {
    lock.lock()
    let request = pendingDetail
    pendingDetail = nil
    holdsDetails = false
    lock.unlock()
    request?.respond(
      """
      {"tmdb_id":42,"title":"晚到的旧详情","type":"电影","backdrop_path":"https://top-shelf-launch.local/hero.jpg"}
      """)
  }

  static var detailRequestCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return detailCount
  }

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    pendingUser = nil
    detailCount = 0
    onCurrentUser = nil
    onDetail = nil
    onDetailCancelled = nil
    onRecognition = nil
    pendingRecognition = nil
    pendingDetail = nil
    holdsDetails = false
    automaticCurrentUser = false
    imageCount = 0
    requestedPaths = []
  }

  static func observe(
    currentUser: @escaping @Sendable () -> Void, detail: @escaping @Sendable () -> Void
  ) {
    lock.lock()
    defer { lock.unlock() }
    onCurrentUser = currentUser
    onDetail = detail
  }

  static func observeDetailCancellation(_ callback: @escaping @Sendable () -> Void) {
    lock.lock()
    defer { lock.unlock() }
    onDetailCancelled = callback
  }

  static func interruptRecognition() {
    lock.lock()
    let request = pendingRecognition
    onRecognition = nil
    pendingRecognition = nil
    lock.unlock()
    if let request { request.client?.urlProtocol(request, didFailWithError: URLError(.cancelled)) }
  }

  static func holdRecognitionResponse(_ callback: @escaping @Sendable () -> Void) {
    lock.lock()
    defer { lock.unlock() }
    onRecognition = callback
  }

  static func automaticallyRespondToCurrentUser() {
    lock.lock()
    automaticCurrentUser = true
    lock.unlock()
  }

  static func releaseCurrentUser(fullPermissions: Bool = false) {
    lock.lock()
    let request = pendingUser
    pendingUser = nil
    lock.unlock()
    request?.respond(
      """
      {"id":901,"name":"launch-user","is_superuser":false,"permissions":{"discovery":true,"search":\(fullPermissions),"subscribe":\(fullPermissions),"manage":\(fullPermissions)}}
      """)
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "top-shelf-launch.local"
  }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let path = request.url!.path
    Self.lock.lock()
    Self.requestedPaths.append(path)
    if path == "/api/v1/user/current", Self.automaticCurrentUser {
      Self.lock.unlock()
      respond("""
        {"id":901,"name":"launch-user","is_superuser":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}
        """)
      return
    }
    if path == "/api/v1/user/current" {
      Self.pendingUser = self
      let callback = Self.onCurrentUser
      Self.lock.unlock()
      callback?()
      return
    }
    if path == "/api/v1/media/search" {
      if let callback = Self.onRecognition {
        Self.pendingRecognition = self
        Self.lock.unlock()
        callback()
      } else {
        Self.lock.unlock()
        respond(#"[{"tmdb_id":42,"title":"本地标题","type":"电影","year":"2026","source":"themoviedb"}]"#)
      }
      return
    }
    let isDetail = path.hasPrefix("/api/v1/media/")
    if isDetail { Self.detailCount += 1 }
    if path == "/hero.jpg" { Self.imageCount += 1 }
    let callback = isDetail ? Self.onDetail : nil
    if isDetail && Self.holdsDetails {
      Self.pendingDetail = self
      Self.lock.unlock()
      callback?()
      return
    }
    Self.lock.unlock()
    callback?()
    if isDetail {
      respond("{\"tmdb_id\":42,\"title\":\"远端详情\",\"type\":\"电影\",\"source\":\"themoviedb\"}")
    } else if path.hasPrefix("/api/v1/system/global") {
      respond("{\"BACKEND_VERSION\":\"v3.0.10-1\"}")
    } else {
      respond("[]")
    }
  }

  override func stopLoading() {
    Self.lock.lock()
    if Self.pendingUser === self { Self.pendingUser = nil }
    if Self.pendingRecognition === self { Self.pendingRecognition = nil }
    let callback = Self.pendingDetail === self ? Self.onDetailCancelled : nil
    if Self.pendingDetail === self { Self.pendingDetail = nil }
    Self.lock.unlock()
    callback?()
  }

  private func respond(_ text: String) {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(text.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
