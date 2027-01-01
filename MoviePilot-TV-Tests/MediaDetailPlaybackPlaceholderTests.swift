import Combine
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

  func testPendingCardPushFromTabKeepsFirstButtonWhenSubscriptionReplacesLoading() async throws {
    try await verifyDetailPush(canSubscribe: true)
  }

  func testPendingCardPushFallsBackToDetailInfoWithoutSubscriptionOrSearch() async throws {
    try await verifyDetailPush(canSubscribe: false)
  }

  /// 完整详情和批查都未返回时，从带标签栏的上一页真正入栈。直接把详情挂在根上测不出转场占焦。
  private func verifyDetailPush(canSubscribe: Bool) async throws {
    struct Source: View {
      @ObservedObject var coordinator: ImageNavigationCoordinator
      let item: MediaInfo
      var body: some View {
        TabView {
          NavigationStack(path: $coordinator.path) {
            Button("进入详情") { coordinator.push(item) }
              .navigationDestination(for: ImageNavigationEntry.self) { ImageNavigationDestination(entry: $0) }
          }
          .tabItem { Text("推荐") }
          Text("设置").tabItem { Text("设置") }
        }
      }
    }

    let service = makeService(version: "v3.3.10")
    if !canSubscribe {
      service.currentUserForTesting = Token(
        access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "search": false, "subscribe": false], user_id: 1,
        user_name: "viewer", avatar: nil)
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    }
    let item = movie(title: "入口焦点")
    let query = try XCTUnwrap(MediaStatusQuery(item))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.holdCardStatus = true
      $0.holdDetail = true
    }
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: Source(coordinator: coordinator, item: item)
      .environmentObject(coordinator)
      .environmentObject(NotificationManager(manager: service.fixtureManager))
      .environmentObject(MediaActionHandler(apiService: service))
      .environmentObject(service)
      .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      stub.releaseCardStatus()
      coordinator.retire()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func navigation(in controller: UIViewController) -> UINavigationController? {
      if let nav = controller as? UINavigationController { return nav }
      for child in controller.children {
        if let nav = navigation(in: child) { return nav }
      }
      return nil
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    let ready = await waitUntil { system.focusedItem != nil && navigation(in: host) != nil }
    XCTAssertTrue(ready)
    let nav = try XCTUnwrap(navigation(in: host))
    let read = Task { try? await service.mediaCardStatus(for: query) }
    defer { read.cancel() }
    let waiting = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(waiting)
    let source = try XCTUnwrap(nav.topViewController)
    coordinator.push(item)
    var waitedForTransition = false
    let entered = await waitUntil {
      guard let top = nav.topViewController, top !== source else { return false }
      if nav.transitionCoordinator?.isAnimated == true { waitedForTransition = true }
      guard let focused = system.focusedItem else { return false }
      return top.contains(focused) && focused.frame.midY > window.bounds.midY
    }
    XCTAssertTrue(entered)
    XCTAssertFalse(waitedForTransition, "普通详情的系统入栈动画不能扣住上一页的焦点")
    let first = try XCTUnwrap(system.focusedItem)
    XCTAssertLessThan(first.frame.minX, 140)
    try await Task.sleep(for: .milliseconds(320))
    XCTAssertTrue(stub.hasHeldCardStatus)
    let settled = try XCTUnwrap(system.focusedItem)
    XCTAssertTrue(nav.topViewController?.contains(settled) == true)
    if canSubscribe {
      XCTAssertTrue(first === settled, "加载态应原位变成订阅，不能重建按钮导致高亮闪断")
    } else {
      XCTAssertTrue(first !== settled)
      XCTAssertGreaterThan(settled.frame.width, 150, "无订阅和搜索权限时应聚焦其他信息")
    }
  }

  func testOtherInfoKeepsFocusUntilCreditsCanReceiveIt() async throws {
    try await checkOtherInfoEntry(.credits)
  }

  func testOtherInfoCanEnterDoubanCommentsBeforePreloadedMovieCredits() async throws {
    try await checkOtherInfoEntry(.discussion, preloaded: true, lateCast: true)
  }

  func testLastDiscussionRowDisappearingReturnsToHeroBeforeCreditsArrive() async throws {
    try await checkOtherInfoEntry(.discussion, preloaded: true, lateCast: true, emptyDiscussion: true)
  }

  func testEmptyDiscussionKeepsContentPageWhenRecommendationsRemain() async throws {
    try await checkOtherInfoEntry(.discussion, preloaded: true, emptyDiscussion: true)
  }

  func testOtherInfoEntersDoubanCommentsWhenPreloadedMovieHasNoCredits() async throws {
    try await checkOtherInfoEntry(.discussion, preloaded: true)
  }

  func testOtherInfoCanEnterRecommendationsWithoutCredits() async throws {
    try await checkOtherInfoEntry(.recommendations)
  }

  func testOtherInfoCanEnterDiscussionStatusBeforeRecommendations() async throws {
    try await checkOtherInfoEntry(.discussion)
  }

  func testOtherInfoCanEnterEpisodeRowWithoutSubscribePermission() async throws {
    try await checkOtherInfoEntry(.episodes)
  }

  private enum FirstRow { case credits, recommendations, discussion, episodes }

  private func checkOtherInfoEntry(
    _ row: FirstRow, preloaded: Bool = false, lateCast: Bool = false, emptyDiscussion: Bool = false
  ) async throws {
    let service = makeService(version: "v3.3.10")
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": false, "subscribe": false], user_id: 1,
      user_name: "viewer", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    service.accountData.setBool(row == .discussion, for: .doubanComments)
    service.accountData.setBool(false, for: .doubanRecommendations)
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.holdCredits = true
      $0.hasRecommendation = row == .recommendations || (row == .discussion && !lateCast)
      $0.holdEmptyDiscussion = emptyDiscussion
      $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
    }
    let media = MediaInfo(
      tmdb_id: 1, source: "themoviedb", title: "其他信息", type: row == .episodes ? "电视剧" : "电影")
    let route = preloaded ? doubanMovieTarget(using: service, title: "其他信息") : media
    let entry = ImageNavigationEntry(route: .media(route))
    let coordinator = ImageNavigationCoordinator(
      apiService: service, initialEntry: entry, startsInitialMediaLoad: false)
    coordinator.setStackForeground(true)
    let task = MediaPreloadTask(partialMedia: route, apiService: service)
    if preloaded {
      task.fullDetail = media
      task.isDetailReady = true
    }
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = CardFocusWindow(windowScene: scene)
    let presses = PassthroughSubject<Void, Never>()
    var pressCount = 0
    let host = UIHostingController(rootView: NavigationStack {
      MediaDetailContainerView(
        media: route, preloadTask: task, routeID: entry.id, imageLifecycle: coordinator.lifecycle(for: entry))
        .buttonStyle(DetailHeaderPress(presses: presses, onPress: { pressCount += 1 }))
    }
    .environmentObject(coordinator)
    .environmentObject(NotificationManager(manager: service.fixtureManager))
    .environmentObject(MediaActionHandler(apiService: service))
    .environmentObject(service)
    .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      stub.release(.comments)
      stub.release(.credits)
      task.cancel()
      coordinator.retire()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    let appeared = await waitUntil { system.focusedItem != nil }
    XCTAssertTrue(appeared)
    if preloaded {
      let comments = await waitUntil { stub.requestedComments }
      XCTAssertTrue(comments)
      await settle()
    } else {
      task.fullDetail = media
      task.isDetailReady = true
    }
    let waiting = await waitUntil { stub.isHeld(.credits) && (system.focusedItem?.frame.width ?? 0) > 150 }
    XCTAssertTrue(waiting)
    let button = try XCTUnwrap(system.focusedItem)
    let width: CGFloat = switch row {
    case .credits: PersonCard.imageSize.width
    case .recommendations: MediaCard.defaultPosterSize.width
    case .discussion: DoubanDiscussionCard.cardWidth
    case .episodes: EpisodeCardLayout.stillSize.width
    }
    if row == .credits {
      presses.send()
      await settle()
      XCTAssertTrue(system.focusedItem === button, "没有任何可用行时留在首屏")
      stub.release(.credits)
    }
    let available = await waitUntil { window.card(width: width) != nil }
    XCTAssertTrue(available, "应能进入已有的 \(row)，无需等待其他行")
    await settle()
    XCTAssertTrue(system.focusedItem === button, "首行就绪不能自动翻页")
    presses.send()
    XCTAssertEqual(pressCount, row == .credits ? 2 : 1)
    let entered = await waitUntil { system.focusedItem != nil && system.focusedItem !== button }
    XCTAssertTrue(entered, "主动确认应进入 \(row)")
    XCTAssertEqual(try XCTUnwrap(system.focusedItem).frame.width, width, accuracy: 1)
    if row != .credits {
      XCTAssertTrue(stub.isHeld(.credits))
      let selected = try XCTUnwrap(system.focusedItem)
      if emptyDiscussion {
        let scroll = try XCTUnwrap(window.detailScroll)
        let paged = await waitUntil { scroll.contentOffset.y > window.bounds.height * 0.9 }
        XCTAssertTrue(paged)
        XCTAssertTrue(stub.isHeld(.comments))
        stub.release(.comments)
        let recovered = await waitUntil {
          guard window.card(width: width) == nil, window.detailFocusIsVisible else { return false }
          if lateCast { return system.focusedItem === button && abs(scroll.contentOffset.y) < 1 }
          return system.focusedItem?.frame.width == MediaCard.defaultPosterSize.width && scroll.contentOffset.y > 0
        }
        XCTAssertTrue(recovered, "整行撤掉后，有推荐就留在第二页，否则回到首屏")
        XCTAssertTrue(stub.requests().contains { $0.path.hasPrefix("/api/v1/douban/reviews/1234/") })
        if lateCast {
          stub.release(.credits)
          let loaded = await waitUntil { window.card(width: PersonCard.imageSize.width) != nil }
          XCTAssertTrue(loaded)
          await settle()
          XCTAssertTrue(system.focusedItem === button)
          XCTAssertEqual(scroll.contentOffset.y, 0, accuracy: 1)
        }
        return
      }
      stub.release(.credits)
      if lateCast {
        let inserted = await waitUntil { window.card(width: PersonCard.imageSize.width) != nil }
        XCTAssertTrue(inserted)
      }
      await settle()
      XCTAssertTrue(system.focusedItem === selected, "演员请求完成不能抢走当前焦点")
      if lateCast {
        let visible = await waitUntil { window.detailFocusIsVisible && system.focusedItem === selected }
        XCTAssertTrue(visible, "翻页中途迟到的演员行不能挤走短评")
      }
    }
  }

  func testHeaderPrefersPlayableTargetAndSkipsMissingActions() {
    for subscribe in [false, true] {
      for search in [false, true] {
        XCTAssertEqual(MediaDetailView.headerFocus(showsPlay: true, canSubscribe: subscribe, canSearch: search), .play)
        XCTAssertEqual(MediaDetailView.headerFocus(showsPlay: false, canSubscribe: subscribe, canSearch: search),
          subscribe ? .subscribe : (search ? .search : .otherInfo))
      }
    }
  }

  func testLibraryHintKeepsFirstPlayFocusThroughConfirmation() async throws {
    try await checkInitialFocus(.libraryHint)
  }

  func testQuickOpenKeepsFirstPlayFocusThroughConfirmation() async throws {
    try await checkInitialFocus(.fastBatch)
  }

  func testRejectedPlayHintLeavesFocusOnFirstRemainingButton() async throws {
    try await checkInitialFocus(.rejectedHint)
  }

  func testPreloadedTMDBMovieKeepsHeroWhenDoubanCommentsBeatCreditsAndPlayIsRemoved() async throws {
    try await checkInitialFocus(.doubanMovie)
  }

  func testSlowBatchDoesNotTakeFocusBackWhenPlayArrivesAfterSubscription() async throws {
    try await checkInitialFocus(.slowBatch)
  }

  func testFullDetailLookupFinishingBeforeCardBatchKeepsFocusedButton() async throws {
    try await checkInitialFocus(.earlyDetail)
  }

  private enum PlayEntry { case libraryHint, rejectedHint, fastBatch, slowBatch, earlyDetail, doubanMovie }

  private func checkInitialFocus(_ entryPoint: PlayEntry) async throws {
    let quickOpen = entryPoint == .fastBatch || entryPoint == .slowBatch || entryPoint == .earlyDetail
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.holdCardStatus = quickOpen
      $0.mediaServers = entryPoint == .rejectedHint ? "[]" : Self.embyServerJSON
      $0.existsResponse = entryPoint == .earlyDetail
        ? Self.existsJSON(itemID: nil) : Self.existsJSON(itemID: "m1", server: "Emby")
    }
    let service = makeService(version: quickOpen || entryPoint == .doubanMovie ? "v3.3.10" : "v3.2.6")
    var movie = movie(title: "播放优先")
    if entryPoint == .doubanMovie {
      movie = doubanMovieTarget(using: service, title: "播放优先")
      _ = try await service.mediaCardStatus(for: XCTUnwrap(movie.sourceCardStatusQuery))
      stub.configure {
        $0.holdExists = true
        $0.holdCredits = true
        $0.existsResponse = Self.existsJSON(itemID: nil)
      }
    } else if quickOpen {
      let query = try XCTUnwrap(MediaStatusQuery(movie))
      Task { _ = try? await service.mediaCardStatus(for: query) }
      let started = await waitUntil { stub.hasHeldCardStatus }
      XCTAssertTrue(started)
    } else {
      movie.libraryItemHint = MediaServerItemRef(itemID: "m1", server: "Emby")
    }
    defer { stub.releaseCardStatus() }
    let entry = ImageNavigationEntry(route: .media(movie))
    let coordinator = ImageNavigationCoordinator(
      apiService: service, initialEntry: entry, startsInitialMediaLoad: false)
    coordinator.setStackForeground(true)
    let task = MediaPreloadTask(partialMedia: movie, apiService: service)
    task.isSubscribed = false
    if entryPoint == .doubanMovie {
      task.fullDetail = self.movie(title: "播放优先")
      task.isDetailReady = true
    }
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = CardFocusWindow(windowScene: scene)
    let notifications = NotificationManager(manager: service.fixtureManager)
    var press: (() -> Void)?
    let host = UIHostingController(rootView: NavigationStack {
      let page = MediaDetailContainerView(
        media: movie, preloadTask: task, routeID: entry.id, imageLifecycle: coordinator.lifecycle(for: entry))
      if entryPoint == .rejectedHint {
        page.buttonStyle(FocusedButtonTrigger { press = $0 })
      } else {
        page
      }
    }
    .onAppear { if entryPoint == .fastBatch { stub.releaseCardStatus() } }
    .environmentObject(coordinator)
    .environmentObject(notifications)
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
    let entered = await waitUntil { frame().map { $0.midY > window.bounds.midY } == true }
    XCTAssertTrue(entered)
    let first = try XCTUnwrap(system.focusedItem)
    XCTAssertLessThan(try XCTUnwrap(frame()).minX, 140, "首焦点应在最左侧按钮")
    if entryPoint == .doubanMovie {
      defer {
        stub.release(.exists)
        stub.release(.credits)
      }
      let ready = await waitUntil { stub.isHeld(.exists) && stub.isHeld(.credits) && stub.requestedComments }
      XCTAssertTrue(ready)
      await settle()
      XCTAssertTrue(system.focusedItem === first)
      XCTAssertNotNil(window.card(width: DoubanDiscussionCard.cardWidth))
      stub.release(.exists)
      let changed = await waitUntil {
        system.focusedItem !== first && frame().map {
          $0.minX < 140 && $0.midY > window.bounds.midY && $0.maxY < window.bounds.maxY
        } == true
      }
      XCTAssertTrue(changed, "播放占位消失后应停在首屏最左侧按钮，实际 \(String(describing: frame()))")
      await settle()
      XCTAssertTrue(stub.isHeld(.credits))
      let comment = try XCTUnwrap(window.card(width: DoubanDiscussionCard.cardWidth))
      XCTAssertFalse(system.focusedItem === comment)
      window.focus(comment)
      let entered = await waitUntil { system.focusedItem === comment }
      XCTAssertTrue(entered, "演员请求未完成也能主动下移到短评")
      // 在首轮翻页接近结束时插入演员行，原来的短评卡会从首行变为第二行。
      let scroll = try XCTUnwrap(window.detailScroll)
      let paged = await waitUntil { scroll.contentOffset.y > window.bounds.height * 0.93 }
      XCTAssertTrue(paged)
      stub.release(.credits)
      let inserted = await waitUntil { window.card(width: PersonCard.imageSize.width) != nil }
      XCTAssertTrue(inserted)
      await settle()
      XCTAssertTrue(system.focusedItem === comment, "晚到的演员行不能抢走短评焦点")
      let visible = await waitUntil {
        window.detailFocusIsVisible && system.focusedItem === comment && scroll.contentOffset.y > window.bounds.height
      }
      XCTAssertTrue(visible, "短评应完整可见，实际偏移 \(scroll.contentOffset.y)")
      return
    }
    if entryPoint == .earlyDetail {
      // 完整详情补齐年份后要单独查库；让它先返回，卡片批查继续挂起。
      task.fullDetail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "播放优先", type: "电影", year: "2026")
      task.isDetailReady = true
      let checked = await waitUntil { stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") } }
      XCTAssertTrue(checked)
      XCTAssertTrue(system.focusedItem === first)
      try await Task.sleep(for: .milliseconds(320))
      XCTAssertTrue(stub.hasHeldCardStatus)
      XCTAssertTrue(system.focusedItem === first)
      return
    }
    if entryPoint == .rejectedHint {
      let canPress = await waitUntil { press != nil }
      XCTAssertTrue(canPress)
      try XCTUnwrap(press)()
      XCTAssertTrue(notifications.isShowing)
      XCTAssertTrue(notifications.message.contains("正在准备播放"))
      XCTAssertTrue(system.focusedItem === first)
    }
    if entryPoint == .slowBatch {
      // 让快开窗口结束，首位已成为订阅按钮后再返回入库命中。
      try await Task.sleep(for: .milliseconds(320))
      XCTAssertTrue(system.focusedItem === first)
      XCTAssertTrue(stub.hasHeldCardStatus)
      stub.releaseCardStatus()
    }
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    task.fullDetail = movie
    task.isDetailReady = true
    let checked = await waitUntil { stub.requests().contains { $0.path.hasSuffix("/setting/MediaServers") } }
    XCTAssertTrue(checked, "应已开始核实播放来源")
    if entryPoint == .rejectedHint {
      let fellBack = await waitUntil {
        system.focusedItem !== first && frame().map { $0.minX < 140 && $0.midY > window.bounds.midY } == true
      }
      XCTAssertTrue(fellBack, "没有可播服务器时应落在首个可用操作，实际焦点 \(String(describing: frame()))")
      return
    }
    if entryPoint == .slowBatch {
      let inserted = await waitUntil { frame().map { $0.minX > 170 } == true }
      XCTAssertTrue(inserted, "迟到的播放按钮应插在当前订阅按钮的左侧")
    } else {
      try await Task.sleep(for: .milliseconds(420))
      XCTAssertLessThan(try XCTUnwrap(frame()).minX, 140)
    }
    XCTAssertTrue(system.focusedItem === first, "确认可播时焦点应保持在同一个按钮上")
    task.isSubscribed = true
    try await Task.sleep(for: .milliseconds(420))
    XCTAssertTrue(system.focusedItem === first, "订阅状态更新不应重建焦点按钮")
    XCTAssertFalse(stub.requests().contains { $0.path.contains("/mediaserver/play/") }, "Hero 跳转停用时不读取专用深链")
    if quickOpen {
      XCTAssertEqual(stub.batches().count, 1)
      XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    }
  }

  // MARK: - 可见卡片与详情页共用的入库状态

  func testVisiblePostersShowCheckBeforeRatingWithoutMovingTheStar() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "已入库")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.holdCardStatus = true }
    defer { stub.releaseCardStatus() }

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let cards = HStack(spacing: 44) {
      MediaCard(title: "有评分", typeText: "电影", ratingText: "8.5", libraryQuery: query)
      MediaCard(title: "没有评分", typeText: "电影", libraryQuery: query)
      MediaCard(title: "不查询", typeText: "电影", ratingText: "8.5")
    }
    .disabled(true)
    .environmentObject(service)
    .environment(\.scenePhase, .active)
    window.rootViewController = UIHostingController(rootView: cards)
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func capture(_ name: String) throws -> CGImage {
      let size = CGSize(width: 900, height: 520)
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.preferredRange = .standard
      let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        window.drawHierarchy(in: window.bounds.offsetBy(
          dx: size.width / 2 - window.bounds.midX, dy: size.height / 2 - window.bounds.midY), afterScreenUpdates: true)
      }
      let attachment = XCTAttachment(image: image)
      attachment.name = name
      attachment.lifetime = .keepAlways
      add(attachment)
      return try XCTUnwrap(image.cgImage)
    }
    func markColumns(_ bitmap: CGImage, green: Bool) throws -> Set<Int> {
      let data = try XCTUnwrap(bitmap.dataProvider?.data)
      let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
      guard bitmap.bitsPerPixel == 32 else { throw XCTSkip("需要 32 位图像采样") }
      var columns: Set<Int> = []
      for row in 0..<145 {
        for x in 0..<bitmap.width {
          let offset = row * bitmap.bytesPerRow + x * 4
          let b = Int(bytes[offset]), g = Int(bytes[offset + 1]), r = Int(bytes[offset + 2])
          if green ? g > max(r, b) + 35 : min(r, g) > b + 55 { columns.insert(x) }
        }
      }
      return columns
    }
    let sent = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(sent)
    let before = try capture("CardWaiting")
    stub.releaseCardStatus()
    let loaded = await waitUntil { service.sessionScope.mediaCardStatuses.cachedValue(for: query) != nil }
    XCTAssertTrue(loaded)
    try await Task.sleep(for: .milliseconds(350))
    let after = try capture("CardInLibrary")
    XCTAssertEqual(stub.batches().flatMap { $0 }.count, 1)
    let checks = try markColumns(after, green: true)
    let stars = try markColumns(after, green: false)
    XCTAssertTrue(try markColumns(before, green: true).isEmpty)
    XCTAssertEqual(try markColumns(before, green: false), stars)
    let firstStar = try XCTUnwrap(stars.min())
    XCTAssertTrue(checks.contains { $0 < firstStar })
    XCTAssertTrue(checks.contains { (450..<600).contains($0) })
    XCTAssertFalse(checks.contains { $0 >= 600 })
  }

  func testBatchOwnerRequires328AndEarlierVersionsKeepSingleLookup() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    for version in ["v3.2.6", "v3.2.7", "v3.2.8"] {
      let service = makeService(version: version)
      let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "归属", type: "电视剧")
      let query = try XCTUnwrap(MediaStatusQuery(detail))
      let before = stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count
      stub.configure {
        $0.mediaServers = Self.embyServerJSON
        $0.cardResponse = version == "v3.2.8" ? nil : #"[{"item_id":"item-1","subscribed":false}]"#
        $0.existsResponse = Self.existsJSON(itemID: "item-1", server: "Emby")
      }
      _ = try await service.mediaCardStatus(for: query)
      let model = makeViewModel(detail: detail, apiService: service)
      XCTAssertTrue(model.showsPlayButtonPlaceholder)
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertEqual(model.episodePlayback?.libraryItem?.server, "Emby")
      XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count - before,
        version == "v3.2.8" ? 0 : 1)
    }
  }

  func testReplacingServerUnderSameNameInvalidatesCachedLibraryID() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "换服")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.mediaServers = Self.embyServerJSON }
    let coordinator = service.sessionScope.playbackCoordinator
    let first = try await coordinator.playbackServerCatalog()
    let original = try XCTUnwrap(first.server(named: "Emby"))
    _ = try await service.mediaCardStatus(for: query)
    let model = makeViewModel(detail: detail, apiService: service)
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    stub.configure { $0.mediaServers = Self.embyServerJSON.replacingOccurrences(of: "127.0.0.1:1", with: "127.0.0.1:2") }
    service.mediaServerConfigCache.invalidateAll()
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    let updated = try await coordinator.playbackServerCatalog()
    XCTAssertNotEqual(original.destination, updated.server(named: "Emby")?.destination)
    XCTAssertNil(service.sessionScope.mediaCardStatuses.cachedValue(for: query))
    XCTAssertTrue(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
  }

  func testManualWatchStartsLookupWhenSameVersionIsConfirmedWithoutPlayback() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.3.9")
    var state = service.session
    state.backendVersion = state.backendVersion.pending
    service.configureFixture(state, cookies: [])
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "入库剧", type: "电视剧")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "show", server: "Emby")
    }
    let model = MediaDetailViewModel(detail: show, apiService: service, allowsLibraryJump: false)
    defer { model.cancelForPop() }
    model.applyFullDetail(show)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertFalse(service.canUseWatchMarks)
    XCTAssertNil(model.watchMarkOwnerRequest)
    XCTAssertTrue(stub.requests().allSatisfy { !$0.path.hasSuffix("/mediaserver/exists") })
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.9")
    let ready = await waitUntil { model.watchMarkOwnerRequest != nil }
    XCTAssertTrue(ready)
    await model.prepareWatchMarkOwner()
    XCTAssertEqual(model.watchMarkTarget?.item.itemID, "show")
    XCTAssertNil(model.inAppPlaybackTarget)
  }

  func testManualWatchUsesLookupBeforeFavoritesWhenPlaybackOff() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.3.9")
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "入库剧", type: "电视剧")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "show", server: "Emby")
    }
    let model = MediaDetailViewModel(detail: show, apiService: service, allowsLibraryJump: false)
    defer { model.cancelForPop() }
    model.applyFullDetail(show)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertNil(model.favoriteTarget)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/setting/MediaServers") })
    await model.prepareWatchMarkOwner()
    let mark = try XCTUnwrap(service.sessionScope.watchMarks.bound(model.watchMarkTarget))
    XCTAssertEqual(mark.item.itemID, "show")
    XCTAssertEqual(mark.item.server, "Emby")
    XCTAssertEqual(mark.kind, .series)
    XCTAssertEqual(model.favoriteSeriesSource.target?.requestID, mark.item.requestID)
  }

  func testManualWatchUnconfirmedOlderCardRequiresSameLibraryItem() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "剧集", type: "电视剧")
    for id in ["e1", "other"] {
      let service = makeService(version: "v3.3.9")
      let stub = DetailPlaceholderURLProtocol.stub
      stub.configure {
        $0.mediaServers = Self.embyServerJSON
        $0.existsResponse = Self.existsJSON(itemID: id, server: "Emby")
      }
      _ = try await service.sessionScope.playbackCoordinator.playbackServerCatalog(waitForConnections: false)
      let model = MediaDetailViewModel(detail: show, apiService: service,
        libraryJumpSnapshot: embySnapshot(confirmedByNavigation: false), allowsLibraryJump: false)
      defer { model.cancelForPop() }
      model.applyFullDetail(show)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertNil(model.favoriteTarget)
      XCTAssertEqual(model.watchMarkTarget?.item.itemID, id == "e1" ? id : nil)
      XCTAssertEqual(model.favoriteSeriesSource.target?.itemID, id == "e1" ? id : nil)
    }
  }

  func testUnpinnedFavoriteRechecksAfterReplacementAndRemovalWithPlaybackOff() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.4.0")
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "换服", type: "电视剧")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "old", server: "Emby")
    }
    let coordinator = service.sessionScope.playbackCoordinator
    _ = try await coordinator.playbackServerCatalog(waitForConnections: false)
    let model = MediaDetailViewModel(detail: show, apiService: service, allowsLibraryJump: false)
    defer { model.cancelForPop() }
    model.applyFullDetail(show)
    await model.waitForMediaServerCheckForTesting()
    let original = try XCTUnwrap(model.favoriteTarget)
    XCTAssertEqual(original.itemID, "old")
    let changed = Self.embyServerJSON.replacingOccurrences(of: "127.0.0.1:1", with: "127.0.0.1:2")
    for (config, server, id) in [(changed, "Emby", "new"), (Self.plexServerJSON, "Plex", "123")] {
      stub.configure {
        $0.mediaServers = config
        $0.existsResponse = Self.existsJSON(itemID: id, server: server)
      }
      let catalog = try await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
      await model.waitForMediaServerCheckForTesting()
      let current = try XCTUnwrap(model.favoriteTarget)
      XCTAssertEqual(current.server, server)
      XCTAssertEqual(current.itemID, id)
      XCTAssertNotEqual(current.destination, original.destination)
      XCTAssertEqual(current.destination, catalog.server(named: server)?.destination)
      XCTAssertEqual(model.favoriteSeriesSource.target?.requestID, current.requestID)
      XCTAssertNil(model.inAppPlaybackTarget)
    }
    XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, 3)
  }

  func testSinglePlayableOwnerCanDisproveItsFavoriteWhenStrictMatchingIsRequired() async throws {
    let service = makeService(version: "v3.4.0")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = #"[{"name":"Emby","type":"emby","enabled":true},{"name":"不可播","type":" ","enabled":true}]"#
      $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
      $0.existsResponse = Self.existsJSON(itemID: "gone", server: "Emby")
    }
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    XCTAssertEqual(catalog.playable.map(\.name), ["Emby"])
    XCTAssertTrue(catalog.requiresStrictMatch)
    let detail = movie(title: "文件已删除")
    let model = makeViewModel(detail: detail, apiService: service)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertTrue(stub.requests().contains { $0.path.hasSuffix("/mediaserver/detail") })
    XCTAssertNil(model.favoriteTarget)
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertFalse(model.offersMovieUpgrade)
    XCTAssertNil(model.buildSubscribeRequest().addRequest.best_version)
  }

  func testMappingRechecksOnlyMatchingSourceMisses() async throws {
    let service = makeService(version: "v3.3.10")
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
    let other = MediaInfo(tmdb_id: 1234, source: "themoviedb", title: "来源", type: "电视剧", season: 2)
    let key = try XCTUnwrap(MediaStatusQuery(source))
    let otherKey = try XCTUnwrap(MediaStatusQuery(other))
    DetailPlaceholderURLProtocol.stub.configure { $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"# }
    _ = try await service.mediaCardStatus(for: key)
    _ = try await service.mediaCardStatus(for: otherKey)
    let scope = service.sessionScope
    XCTAssertNotNil(scope.mediaCardStatuses.cachedValue(for: key))
    let model = makeViewModel(detail: source, apiService: service)
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.mediaServers = Self.embyServerJSON }
    model.applyFullDetail(source)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    stub.configure { $0.cardResponse = #"[{"item_id":"mapped","server":"Emby","subscribed":false}]"# }
    let mapping = try await service.fetchMediaMapping(identity: try XCTUnwrap(source.identity), type: "电视剧", season: 2)
    XCTAssertEqual(mapping?.tmdb_id, 5678)
    XCTAssertNotNil(scope.mediaCardStatuses.cachedValue(for: otherKey))
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNotNil(model.inAppPlaybackTarget, "映射补齐后，已打开的来源详情也应重新核对播放")
    XCTAssertEqual(scope.mediaCardStatuses.cachedValue(for: key)?.item?.itemID, "mapped")
    XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, 1)
  }

  func testLateMappingFindsFavoriteWithoutStartingPlayback() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.4.0")
    defer { _ = service.accountData.setMediaServerSelection(.all) }
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
    }
    let model = MediaDetailViewModel(detail: source, apiService: service, allowsLibraryJump: false)
    viewModels.append(model)
    model.applyFullDetail(source)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.favoriteTarget)
    model.setLibraryPageActive(false)
    XCTAssertTrue(service.accountData.setMediaServerSelection(.only(["Emby"])))
    await settle()
    let count = stub.batches().count
    stub.configure { $0.cardResponse = #"[{"item_id":"mapped","server":"Emby","subscribed":false}]"# }
    _ = try await service.fetchMediaMapping(identity: try XCTUnwrap(source.identity), type: "电视剧", season: 2)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(stub.batches().count, count)
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.favoriteTarget?.itemID, "mapped")
    model.setLibraryPageActive(false)
    XCTAssertTrue(service.accountData.setMediaServerSelection(.all))
    await settle()
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.favoriteTarget?.itemID, "mapped")
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, 1)
  }

  func testMappingAfterFailedCardReadStillRefreshesTheOpenDetail() async throws {
    let service = makeService(version: "v3.3.10")
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "未缓存", type: "电影")
    let key = try XCTUnwrap(MediaStatusQuery(source))
    let identity = try XCTUnwrap(source.identity)
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = "[]"
    }
    let failed = try? await service.mediaCardStatus(for: key)
    XCTAssertNil(failed)
    let model = makeViewModel(detail: source, apiService: service)
    model.applyFullDetail(source)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertNil(service.sessionScope.mediaCardStatuses.cachedValue(for: key))
    stub.configure { $0.cardResponse = nil }
    service.sessionScope.mappingDidResolve(identity: identity, type: "tv")
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(stub.batches().count, 1, "相同编号的电视剧映射不影响电影")
    service.sessionScope.mappingDidResolve(identity: identity, type: "movie")
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(stub.batches().count, 2)
    XCTAssertNotNil(model.inAppPlaybackTarget)
  }

  func testMappingRechecksSourceSeasonBeforeAndAfterWholeSeriesDetail() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    for (beforeDetail, type) in [(true, "电视剧"), (false, "电视剧"), (true, "tv"), (false, "剧集")] {
      stub.reset()
      let api = makeService(version: "v3.4.0")
      let card = MediaInfo(douban_id: "1234", source: "douban", title: "简称", type: type, season: 2)
      let detail = MediaInfo(douban_id: "1234", source: "douban", title: "完整剧名", type: "电视剧")
      let identity = try XCTUnwrap(card.identity)
      stub.configure { $0.mediaServers = Self.embyServerJSON }
      let model = makeViewModel(detail: card, apiService: api)
      if beforeDetail {
        _ = try await api.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)
      }
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      if !beforeDetail {
        XCTAssertNil(model.inAppPlaybackTarget)
        let url = try XCTUnwrap(stub.requests().first { $0.path.hasSuffix("/mediaserver/exists") })
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "season" }?.value, "2")
        _ = try await api.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)
        await model.waitForMediaServerCheckForTesting()
      }
      let query = try XCTUnwrap(stub.batches().first?.first)
      XCTAssertEqual(stub.batches().count, 1)
      XCTAssertEqual(query["title"] as? String, "完整剧名")
      XCTAssertEqual(query["season"] as? Int, 2)
      XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "item-1234")
      XCTAssertNotNil(model.inAppPlaybackTarget)
      model.cancelForPop()
    }
  }

  func testWholeSeriesDetailReusesSameSourceSeasonBeforePreloadReadsCachedMapping() async throws {
    let api = makeService(version: "v3.4.0")
    let card = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
    let detail = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.mediaServers = Self.embyServerJSON }
    _ = try await api.fetchMediaMapping(identity: XCTUnwrap(card.identity), type: "电视剧", season: 2)
    _ = try await api.mediaCardStatus(for: XCTUnwrap(MediaStatusQuery(card)))

    // 详情已预载，页面创建时就拿到整剧。映射在页面创建前已经存好，不会再有新通知。
    let model = MediaDetailViewModel(detail: detail, routeMedia: card, apiService: api, allowsLibraryJump: false)
    defer { model.cancelForPop() }
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "item-1234")
    XCTAssertNotNil(model.inAppPlaybackTarget)
    XCTAssertEqual(stub.batches().count, 1)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
  }

  func testCachedMappingChecksFullTitleWithoutWaitingForPreloadOrRepeatingRequests() async throws {
    let api = makeService(version: "v3.4.0")
    let card = MediaInfo(douban_id: "1234", source: "douban", title: "简称", type: "电视剧", season: 2)
    let detail = MediaInfo(douban_id: "1234", source: "douban", title: "完整剧名", type: "电视剧", year: "2025")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":"short","server":"Emby"}]"#
    }
    let mapping = try await api.fetchMediaMapping(identity: XCTUnwrap(card.identity), type: "电视剧", season: 2)
    XCTAssertEqual(mapping?.tmdb_id, 5678)
    _ = try await api.mediaCardStatus(for: XCTUnwrap(MediaStatusQuery(card)))
    stub.configure { $0.cardResponse = #"[{"item_id":"full","server":"Emby"}]"# }

    let preload = MediaPreloadTask(partialMedia: card, apiService: api)
    defer { preload.cancel() }
    preload.fullDetail = detail
    preload.start(mode: .baseDetailOnly)
    let model = makeViewModel(detail: card, apiService: api)
    model.preloadTask = preload
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(preload.backendConfirmedTMDBTarget)
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "full")
    XCTAssertNotNil(model.inAppPlaybackTarget)

    preload.resumeAuxiliaryLoads()
    let resolved = await waitUntil { preload.backendConfirmedTMDBTarget?.tmdb_id == 5678 }
    XCTAssertTrue(resolved)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/media/mapping") }.count, 1)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertEqual(stub.batches().count, 2)
    let query = try XCTUnwrap(stub.batches().last?.first)
    XCTAssertEqual(query["season"] as? Int, 2)
    XCTAssertEqual(query["title"] as? String, "完整剧名")
    XCTAssertEqual(query["year"] as? String, "2025")
  }

  func testMappedDetailFollowsReplacementBatchAfterCredentialChange() async throws {
    let api = makeService(version: "v3.4.0")
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
    let query = try XCTUnwrap(MediaStatusQuery(source))
    let preload = MediaPreloadTask(partialMedia: source, apiService: api)
    preload.setTMDBResolutionForTesting(try await MediaActionHandler.sharedTMDBTarget(for: source, apiService: api))
    XCTAssertNotNil(preload.backendConfirmedTMDBTarget)
    let model = makeViewModel(detail: source, apiService: api)
    model.preloadTask = preload
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.holdCardStatus = true
      $0.cardResponse = #"[{"item_id":"old","server":"Emby"}]"#
    }
    defer { stub.releaseCardStatus() }
    let card = Task { try await api.mediaCardStatus(for: query) }
    let started = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(started)
    card.cancel()
    _ = await card.result
    let scope = api.sessionScope
    XCTAssertFalse(scope.mediaCardStatuses.hasWaiters(for: query))
    model.applyFullDetail(source)
    let joined = await waitUntil { scope.mediaCardStatuses.hasWaiters(for: query) }
    XCTAssertTrue(joined)
    scope.credentialChanged()
    stub.configure {
      $0.holdCardStatus = false
      $0.cardResponse = #"[{"item_id":"new","server":"Emby"}]"#
    }
    stub.releaseCardStatus()
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(stub.batches().count, 2)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "new")
    XCTAssertNotNil(model.inAppPlaybackTarget)
  }

  func testEnablingPlaybackRechecksMappedSeasonInsteadOfReusingOldBadge() async throws {
    let api = makeService(version: "v3.4.0")
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let card = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
    let detail = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":"old","server":"Emby"}]"#
    }
    _ = try await api.fetchMediaMapping(identity: XCTUnwrap(card.identity), type: "电视剧", season: 2)
    _ = try await api.mediaCardStatus(for: XCTUnwrap(MediaStatusQuery(card)))
    let model = MediaDetailViewModel(detail: detail, routeMedia: card, apiService: api, allowsLibraryJump: false)
    defer { model.cancelForPop() }
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertEqual(stub.batches().count, 1)
    // 关着应用内播放时只为收藏查一次入库。
    let lookups = { stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count }
    XCTAssertEqual(lookups(), 1)
    stub.configure { $0.cardResponse = #"[{"item_id":"new","server":"Emby"}]"# }
    PlaybackPreferences.setInAppPlaybackEnabled(true)
    let refreshed = await waitUntil { model.inAppPlaybackTarget != nil }
    XCTAssertTrue(refreshed)
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "new")
    XCTAssertEqual(stub.batches().compactMap { $0.first?["season"] as? Int }, [2, 2])
    XCTAssertEqual(lookups(), 1, "打开播放后按来源映射走批查，不再单独查入库")
    XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/media/mapping") }.count, 1)
  }

  func testMappedSourceNeverUsesAnotherSeasonsCardHit() async throws {
    let api = makeService(version: "v3.4.0")
    let card = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
    let detail = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 3)
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":"season2","server":"Emby"}]"#
    }
    _ = try await api.fetchMediaMapping(identity: XCTUnwrap(card.identity), type: "电视剧", season: 2)
    _ = try await api.mediaCardStatus(for: XCTUnwrap(MediaStatusQuery(card)))
    let model = MediaDetailViewModel(detail: detail, routeMedia: card, apiService: api)
    defer { model.cancelForPop() }
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertEqual(stub.batches().count, 1)
    XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/media/mapping") }.count, 1)
    stub.configure { $0.cardResponse = #"[{"item_id":"season3","server":"Emby"}]"# }
    api.sessionScope.mappingDidResolve(identity: try XCTUnwrap(card.identity), type: "tv")
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(stub.batches().compactMap { $0.first?["season"] as? Int }, [2, 3])
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "season3")
  }

  func testChangingEditionClearsCardHitsAndMissesWithoutPlaybackCatalog() async throws {
    let api = makeService(version: "v3.4.0")
    let key = try XCTUnwrap(MediaStatusQuery(movie(title: "本地库")))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.cardResponse = #"[{"item_id":"local42","server":"MoviePilot Local"}]"# }
    let original = try await api.mediaCardStatus(for: key)
    XCTAssertEqual(original.item?.itemID, "local42")
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    stub.configure { $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"# }
    let lite = try await api.mediaCardStatus(for: key)
    XCTAssertNil(lite.item)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    stub.configure { $0.cardResponse = #"[{"item_id":"local43","server":"MoviePilot Local"}]"# }
    let restored = try await api.mediaCardStatus(for: key)
    XCTAssertEqual(restored.item?.itemID, "local43")
    XCTAssertEqual(stub.batches().count, 3)
  }

  func testSourceMappingDuringPreloadRechecksBatchOnlyOnSupportedVersions() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    for (version, canRecheck) in [("v3.2.18", false), ("v3.3.0", false), ("v3.3.1", true), ("v3.3.1-1", true)] {
      stub.reset()
      let service = makeService(version: version)
      let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电视剧", season: 2)
      let key = try XCTUnwrap(MediaStatusQuery(source))
      stub.configure {
        $0.mediaServers = Self.embyServerJSON
        $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
      }
      _ = try await service.mediaCardStatus(for: key)
      let model = makeViewModel(detail: source, apiService: service)
      let mapping = try await service.fetchMediaMapping(identity: try XCTUnwrap(source.identity), type: "电视剧", season: 2)
      XCTAssertEqual(mapping?.tmdb_id, 5678, version)
      XCTAssertEqual(service.sessionScope.mediaCardStatuses.cachedValue(for: key) == nil, canRecheck, version)
      stub.configure { $0.cardResponse = nil }
      XCTAssertEqual(stub.batches().count, 1)
      XCTAssertNil(model.inAppPlaybackTarget)
      model.applyFullDetail(source)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertEqual(stub.batches().count, canRecheck ? 2 : 1, version)
      XCTAssertEqual(model.inAppPlaybackTarget != nil, canRecheck, version)
      XCTAssertEqual(
        stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, canRecheck ? 0 : 1, version)
      model.cancelForPop()
    }
  }

  func testSessionInvalidationRejectsLateBatchAndFreshSessionHasNoBadge() async throws {
    let service = makeService(version: "v3.3.10")
    let movie = movie(title: "账户切换")
    let query = try XCTUnwrap(MediaStatusQuery(movie))
    let oldCache = service.sessionScope.mediaCardStatuses
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.holdCardStatus = true }
    defer { stub.releaseCardStatus() }
    let loading = Task { try await service.mediaCardStatus(for: query) }
    let started = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(started)
    service.invalidate()
    stub.releaseCardStatus()
    let received = try? await loading.value
    XCTAssertNil(received)
    XCTAssertNil(oldCache.cachedValue(for: query))
    let next = makeService(version: "v3.3.10")
    XCTAssertFalse(makeViewModel(detail: movie, apiService: next).showsPlayButtonPlaceholder)
  }

  func testConfirmedTMDBHandoffCanKeepCardLayoutButCannotUseSourceItemToPlay() async throws {
    let service = makeService(version: "v3.3.10")
    let source = MediaInfo(douban_id: "1", source: "douban", title: "来源", type: "电影")
    let query = try XCTUnwrap(MediaStatusQuery(source))
    _ = try await service.mediaCardStatus(for: query)
    let target = MediaActionHandler.carryingCardLayout(
      from: source, to: MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 35))
    let model = makeViewModel(detail: target, apiService: service)
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    DetailPlaceholderURLProtocol.stub.configure { $0.mediaServers = Self.embyServerJSON }
    model.applyFullDetail(target)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    let single = try XCTUnwrap(DetailPlaceholderURLProtocol.stub.requests().first { $0.path.hasSuffix("/mediaserver/exists") })
    let params = URLComponents(url: single, resolvingAgainstBaseURL: false)?.queryItems
    XCTAssertEqual(params?.first { $0.name == "media_id" }?.value, "35")
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(target)) as? [String: Any])
    XCTAssertNil(payload["sourceCardStatusQuery"])
  }

  func testLibraryBadgeDoesNotGrantPlaybackWhenPlaybackIsOff() async throws {
    let service = makeService(version: "v3.3.10")
    let movie = movie(title: "关闭播放")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "new", server: "Emby")
      $0.playLinks = ["new": Self.embyPlayJSON(itemID: "new")]
    }
    let query = try XCTUnwrap(MediaStatusQuery(movie))
    let status = try await service.mediaCardStatus(for: query)
    XCTAssertNotNil(status.item)
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let model = makeViewModel(detail: movie, apiService: service)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    model.applyFullDetail(movie)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.inAppPlaybackTarget)
    XCTAssertTrue(stub.requests().contains { $0.path.hasSuffix("/mediaserver/play/new") })
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/play/item-1") })
  }

  func testVisibleCardsShareBatchWithDetailAndKeepServerAndSeason() async throws {
    let service = makeService(version: "v3.3.10")
    let cards = (1...53).map {
      MediaInfo(tmdb_id: $0, source: "themoviedb", title: "片名 + & #中文", type: "电视剧", year: "2025", season: 2)
    }
    let keys = try cards.map { try XCTUnwrap(MediaStatusQuery($0)) }
    let loads = (keys + keys).map { key in Task { try await service.mediaCardStatus(for: key) } }
    for (index, load) in loads.enumerated() {
      let result = try await load.value
      XCTAssertEqual(result.item?.itemID, "item-\(index % keys.count + 1)")
      XCTAssertEqual(result.item?.server, "Emby")
    }
    let stub = DetailPlaceholderURLProtocol.stub
    let batches = stub.batches()
    XCTAssertEqual(batches.flatMap { $0 }.count, 53)
    XCTAssertTrue(batches.allSatisfy { (1...50).contains($0.count) })
    XCTAssertLessThan(batches.count, 53)
    let first = try XCTUnwrap(batches.first?.first)
    XCTAssertEqual(first["media_source"] as? String, "themoviedb")
    XCTAssertEqual(first["season"] as? Int, 2)
    XCTAssertEqual(first["year"] as? String, "2025")
    XCTAssertEqual(first["mtype"] as? String, "电视剧")
    XCTAssertEqual(first["title"] as? String, "片名 + & #中文")
    stub.configure { $0.mediaServers = Self.embyServerJSON }
    let model = makeViewModel(detail: cards[0], apiService: service)
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    XCTAssertNil(model.inAppPlaybackTarget)
    model.applyFullDetail(cards[0])
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "item-1")
    let singleLookups = stub.requests().filter { url in
      guard url.path.hasSuffix("/mediaserver/exists") else { return false }
      let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      return params.contains(URLQueryItem(name: "mtype", value: "电视剧"))
    }
    XCTAssertTrue(singleLookups.isEmpty, "批量命中后不应另查电视剧：\(singleLookups)")
    XCTAssertEqual(stub.batches().count, batches.count)
  }

  func testMixedBatchGivesFreshDetailsTheirOwnTimeoutBudget() {
    let now = ContinuousClock.now
    let old = now.advanced(by: .milliseconds(20))
    let fresh = now.advanced(by: .seconds(8))
    XCTAssertEqual(MediaStatusBatcher.requestTimeout(deadlines: [fresh, old], now: now), 5)
    XCTAssertEqual(MediaStatusBatcher.requestTimeout(deadlines: [old], now: now), 0.02, accuracy: 0.001)
    XCTAssertEqual(MediaStatusBatcher.requestTimeout(deadlines: [now], now: now), 0)
  }

  func testDetailReservesQueuedCardBeforeItsViewTaskRuns() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "排队时点入")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let gate = SharedResult<Void>()
    let batcher = service.sessionScope.mediaStatusBatcher
    batcher.beforeDispatchForTesting = { _ = try? await gate.wait() }
    defer {
      batcher.beforeDispatchForTesting = nil
      gate.complete(with: .success(()))
    }
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.mediaServers = Self.embyServerJSON }
    let card = Task { try await service.mediaCardStatus(for: query) }
    let queued = await waitUntil { gate.waiterCount == 1 }
    XCTAssertTrue(queued)
    card.cancel()
    _ = try? await card.value
    XCTAssertTrue(stub.batches().isEmpty)
    let model = makeViewModel(detail: detail, apiService: service)
    XCTAssertTrue(model.settlingCardStatus)
    gate.complete(with: .success(()))
    let sent = await waitUntil { !stub.batches().isEmpty }
    XCTAssertTrue(sent, "详情页已接手，不能在视图任务启动前丢弃")
    await model.settleCardStatus()
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNotNil(model.inAppPlaybackTarget)
    XCTAssertEqual(stub.batches().count, 1)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
  }

  func testHiddenJumpWithoutPlaybackSkipsAllDetailLibraryRequests() async throws {
    let service = makeService(version: "v3.3.10")
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let detail = movie(title: "不跳转")
    let model = MediaDetailViewModel(detail: detail, apiService: service,
      libraryJumpSnapshot: embySnapshot(confirmedByNavigation: true), allowsLibraryJump: false)
    defer { model.cancelForPop() }
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.libraryJumpState, .hidden)
    XCTAssertFalse(DetailPlaceholderURLProtocol.stub.requests().contains { $0.path.contains("/mediaserver/") })
  }

  func testFastOpenJoinsCardReadAfterCardDisappears() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "快速进入")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.holdCardStatus = true
    }
    defer { stub.releaseCardStatus() }
    let card = Task { try await service.mediaCardStatus(for: query) }
    let started = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(started)
    card.cancel()
    _ = try? await card.value
    let model = makeViewModel(detail: detail, apiService: service)
    XCTAssertTrue(model.settlingCardStatus)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    let reveal = Task { await model.settleCardStatus() }
    await Task.yield()
    stub.releaseCardStatus()
    await reveal.value
    XCTAssertFalse(model.settlingCardStatus)
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    XCTAssertNil(model.inAppPlaybackTarget)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNotNil(model.inAppPlaybackTarget)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    XCTAssertEqual(stub.batches().count, 1)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
  }

  func testDetailMissBeforeCardWaitOwnsTheLoadingButtonEvenAfterLateCardHit() async throws {
    let service = makeService(version: "v3.3.10")
    let item = movie(title: "先查完整详情")
    let query = try XCTUnwrap(MediaStatusQuery(item))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.holdCardStatus = true }
    defer { stub.releaseCardStatus() }
    let card = Task { try await service.mediaCardStatus(for: query) }
    let started = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(started)
    let model = makeViewModel(detail: item, apiService: service)
    XCTAssertTrue(model.settlingCardStatus)
    // 先等单条查询结束，再启动页面的短等待，避免依赖模拟器是否能在 150ms 内完成请求。
    model.applyFullDetail(MediaInfo(tmdb_id: 1, source: "themoviedb", title: item.title, type: "电影", year: "2026"))
    await model.waitForMediaServerCheckForTesting()
    XCTAssertTrue(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertEqual(model.cardButtonState, .fallback)
    stub.releaseCardStatus()
    let hit = try await card.value
    XCTAssertNotNil(hit.item)
    await model.settleCardStatus()
    XCTAssertEqual(model.cardButtonState, .fallback)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    XCTAssertNil(model.inAppPlaybackTarget)
  }

  func testSlowBatchReleasesHeroAndStaysSharedThroughNextVisit() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "卡片慢回")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.holdCardStatus = true
    }
    defer { stub.releaseCardStatus() }
    let card = Task { try await service.mediaCardStatus(for: query) }
    let started = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(started)
    let model = makeViewModel(detail: detail, apiService: service)
    let reveal = Task { await model.settleCardStatus() }
    model.applyFullDetail(detail)
    await reveal.value
    XCTAssertFalse(model.settlingCardStatus)
    XCTAssertTrue(stub.hasHeldCardStatus)
    try await Task.sleep(for: .milliseconds(480))
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    stub.releaseCardStatus()
    let late = try await card.value
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNotNil(late.item)
    XCTAssertNotNil(model.inAppPlaybackTarget)
    let next = makeViewModel(detail: detail, apiService: service)
    XCTAssertTrue(next.showsPlayButtonPlaceholder)
    next.applyFullDetail(detail)
    await next.waitForMediaServerCheckForTesting()
    XCTAssertNotNil(next.inAppPlaybackTarget)
    XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertEqual(stub.batches().count, 1)
  }

  func testPopDuringCardReadFreezesHeroAndFailedBatchStillAllowsDetailCheck() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "转场")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.holdCardStatus = true
      $0.cardResponse = "[]"
      $0.existsResponse = Self.existsJSON(itemID: "m1", server: "Emby")
    }
    defer { stub.releaseCardStatus() }
    let card = Task { try await service.mediaCardStatus(for: query) }
    let started = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(started)
    let outgoing = makeViewModel(detail: detail, apiService: service)
    let reveal = Task { await outgoing.settleCardStatus() }
    await Task.yield()
    outgoing.cancelForPop()
    let current = makeViewModel(detail: detail, apiService: service)
    current.applyFullDetail(detail)
    stub.releaseCardStatus()
    await reveal.value
    _ = try? await card.value
    await current.waitForMediaServerCheckForTesting()
    XCTAssertTrue(outgoing.settlingCardStatus)
    XCTAssertFalse(outgoing.showsPlayButtonPlaceholder)
    XCTAssertNotNil(current.inAppPlaybackTarget)
    XCTAssertNil(service.sessionScope.mediaCardStatuses.cachedValue(for: query))
  }

  func testCardMissIsCachedButBrokenBatchIsRetriedAndCannotCrossAccounts() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = movie(title: "未入库")
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    let stub = DetailPlaceholderURLProtocol.stub
    for invalid in ["[]", "[{}]", #"{"success":false,"data":[{"item_id":"bad"}]}"#] {
      stub.configure { $0.cardResponse = invalid }
      do {
        _ = try await service.mediaCardStatus(for: query)
        XCTFail("不能把批量失败记为未入库")
      } catch {}
      XCTAssertNil(service.sessionScope.mediaCardStatuses.cachedValue(for: query))
    }
    stub.configure { $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"# }
    let miss = try await service.mediaCardStatus(for: query)
    XCTAssertNil(miss.item)
    let model = makeViewModel(detail: detail, apiService: service)
    XCTAssertFalse(model.showsPlayButtonPlaceholder)
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "just-added", server: "Emby")
    }
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNotNil(model.inAppPlaybackTarget, "卡片缓存的未命中不能挡住刚入库的影片")
    XCTAssertTrue(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    stub.configure { $0.cardResponse = nil }
    let another = makeService(version: "v3.3.10")
    let found = try await another.mediaCardStatus(for: query)
    XCTAssertNotNil(found.item)
    let cached = try await service.mediaCardStatus(for: query)
    XCTAssertNil(cached.item)
    XCTAssertEqual(stub.batches().count, 5)
  }

  func testCardStatusUsesVersionGateAndCannotCrossIdentityOrSeason() async throws {
    let service = makeService(version: "v3.3.10")
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "同名", type: "电视剧", season: 1)
    let query = try XCTUnwrap(MediaStatusQuery(detail))
    for version: String? in [nil, "custom", "v3.2.0"] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      XCTAssertFalse(service.supportsMediaStatusMapping)
      let result = try? await service.mediaCardStatus(for: query)
      XCTAssertNil(result)
    }
    XCTAssertTrue(DetailPlaceholderURLProtocol.stub.batches().isEmpty)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.1")
    let first = try await service.mediaCardStatus(for: query)
    XCTAssertNotNil(first.item)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    _ = try await service.mediaCardStatus(for: query)
    let otherSeason = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "同名", type: "电视剧", season: 2)
    let otherSource = MediaInfo(douban_id: "1", source: "douban", title: "同名", type: "电视剧", season: 1)
    for item in [otherSeason, otherSource] {
      let model = makeViewModel(detail: item, apiService: service)
      XCTAssertFalse(model.showsPlayButtonPlaceholder)
      XCTAssertNil(service.sessionScope.mediaCardStatuses.cachedValue(for: try XCTUnwrap(MediaStatusQuery(item))))
    }
    let model = makeViewModel(detail: detail, apiService: service)
    XCTAssertTrue(model.showsPlayButtonPlaceholder)
    model.applyFullDetail(otherSeason)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.episodePlayback?.libraryItem)
    XCTAssertTrue(DetailPlaceholderURLProtocol.stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertNil(MediaStatusQuery(MediaInfo(source: "douban", media_id: "0", title: "零", type: "电影")))
    XCTAssertNil(MediaStatusQuery(MediaInfo(title: "歌", type: "音乐")))
    XCTAssertNil(MediaStatusQuery(MediaInfo(title: "合集", type: "电影", collection_id: 1)))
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
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder, "没有核对结论前只保留播放占位")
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

    XCTAssertFalse(viewModel.awaitsMovieLibrary)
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
    // 该类型不提供播放，但仍会查入库以决定 App 跳转。
    await viewModel.waitForMediaServerCheckForTesting()
    XCTAssertFalse(viewModel.showsPlayButtonPlaceholder)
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

  func testLibraryChangeDiscardsOnlyMatchingPendingLookupIncludingTMDBAlias() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    let api = makeService(version: "v3.3.10")
    let detail = MediaInfo(tmdb_id: 1, douban_id: "1234", source: "douban", title: "测试剧", type: "电视剧")
    for type in ["movie", "tv"] {
      stub.reset()
      stub.configure {
        $0.holdExists = true
        $0.existsResponse = Self.existsJSON(itemID: "old", server: "Emby")
      }
      let pending = Task { try await api.fetchMediaServerItemRef(media: detail) }
      let held = await waitUntil { stub.isHeld(.exists) }
      XCTAssertTrue(held)
      stub.configure {
        $0.holdExists = false
        $0.existsResponse = Self.existsJSON(itemID: "new", server: "Emby")
      }
      api.sessionScope.libraryContentChanged(.work(type: type, identities: [.init(source: "themoviedb", mediaId: "1")]))
      stub.release(.exists)
      let result = try await pending.value
      XCTAssertEqual(result?.itemID, type == "tv" ? "new" : "old")
      XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, type == "tv" ? 2 : 1)
    }
  }

  func testFailedLibraryLookupRetriesOnceOnReturnAndOnlyRefreshesMatchingShow() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsStatus = 502
    }
    let api = makeService(version: "v3.3.10")
    let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "测试剧", type: "电视剧")
    let model = makeViewModel(detail: detail, apiService: api)
    func reads() -> Int { stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count }
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.episodePlayback?.libraryItem)
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 1)
    stub.configure {
      $0.existsStatus = 200
      $0.existsResponse = Self.existsJSON(itemID: "show", server: "Emby")
    }
    model.setLibraryPageActive(false)
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 2)
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "show")
    XCTAssertFalse(model.retryFailedLibraryLookup())

    let identity = try XCTUnwrap(detail.identity)
    api.sessionScope.libraryContentChanged(.work(type: "movie", identities: [identity]))
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 2, "同号电影不能刷新剧集")
    model.setLibraryPageActive(false)
    for _ in 0..<2 { api.sessionScope.libraryContentChanged(.work(type: "tv", identities: [identity])) }
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 2)
    stub.configure { $0.existsResponse = Self.existsJSON(itemID: "new", server: "Emby") }
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 3)
    XCTAssertEqual(model.episodePlayback?.libraryItem?.itemID, "new")
    stub.configure { $0.existsResponse = Self.existsJSON(itemID: nil) }
    api.sessionScope.libraryContentChanged(.files)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 4)
    XCTAssertNil(model.episodePlayback?.libraryItem)
    XCTAssertNil(model.inAppPlaybackTarget)
  }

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
      if index == 0 {
        model.applyFullDetail(detail)
      } else {
        XCTAssertTrue(model.hasCheckedTrailerLibrary)
        service.settingsForTesting = settings
        XCTAssertFalse(model.hasCheckedTrailerLibrary, "撤销旧库目标时同步停止预告片查询，不能等下一轮主线程")
      }
      let ready = await waitUntil {
        model.hasCheckedTrailerLibrary && self.preplayParts(model.libraryAppURL).metadataKey == "/library/metadata/\(id)"
      }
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

  func testSelectedProxyCardKeepsPlaybackAndConfirmedJumpWhenGlobalHitIsExcluded() async throws {
    let service = makeService(version: "v3.4.0")
    defer { _ = service.accountData.setMediaServerSelection(.all) }
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = #"[{"name":"Emby","type":"emby","enabled":true},{"name":"其他","type":"emby","enabled":true}]"#
      $0.existsResponse = Self.existsJSON(itemID: "other", server: "其他")
    }
    XCTAssertTrue(service.accountData.setMediaServerSelection(.only(["Emby"])))
    let catalog = try await service.sessionScope.playbackCoordinator.playbackServerCatalog()
    let selected = try XCTUnwrap(catalog.server(named: "Emby"))
    XCTAssertEqual(selected.access, .moviePilot)
    let hint = MediaServerItemRef(itemID: "e1", server: selected.name, origin: .server(selected.destination))
    for (kind, directHint) in [("Movie", true), ("Series", true), ("Movie", false), ("Series", false)] {
      stub.configure { $0.itemDetail = #"{"item_id":"e1","item_type":"\#(kind)","title":"同片","tmdb_id":"1","can_play":true}"# }
      service.sessionScope.playbackCoordinator.serverPoolForTesting.scope.items.invalidate(server: selected.identity)
      var detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "同片", type: kind == "Movie" ? "电影" : "电视剧")
      detail.libraryCardServer = selected.name
      detail.libraryCardDestination = selected.destination
      let isChild = !directHint && kind == "Series"
      if isChild { detail.librarySeriesHint = .confirmed("e1") }
      let snapshot = isChild ? nil : embySnapshot(confirmedByNavigation: true)
      let model = makeViewModel(detail: detail, apiService: service, libraryItemHint: directHint ? hint : nil,
        libraryJumpSnapshot: snapshot)
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertEqual(model.libraryAppURL, snapshot?.appLink)
      if kind == "Movie" { XCTAssertEqual(model.inAppPlaybackTarget?.libraryItemRef, hint) }
      else { XCTAssertEqual(model.episodePlayback?.libraryItem, hint) }
      model.cancelForPop()
    }
    let reads = stub.requests().filter { $0.path.hasSuffix("/mediaserver/detail") }
    XCTAssertFalse(reads.isEmpty)
    for url in reads {
      let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
      XCTAssertEqual(params?.first { $0.name == "server" }?.value, "Emby")
      XCTAssertEqual(params?.first { $0.name == "itemid" }?.value, "e1")
    }
    XCTAssertEqual(playLinkRequestCount(), 0)
  }

  func testExcludedCardOwnerKeepsGlobalStatusWithoutRepeatingLibraryReads() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    for kind in ["电影", "电视剧"] {
      for multiple in [false, true] {
        stub.reset()
        let service = makeService(version: "v3.4.0")
        defer { _ = service.accountData.setMediaServerSelection(.all) }
        stub.configure {
          $0.mediaServers = #"[{"name":"外部","type":"emby","enabled":true},{"name":"甲","type":"jellyfin","enabled":true},{"name":"乙","type":"emby","enabled":true}]"#
          $0.cardResponse = #"[{"item_id":"outside","server":"外部","subscribed":false}]"#
        }
        XCTAssertTrue(service.accountData.setMediaServerSelection(.only(multiple ? ["甲", "乙"] : ["甲"])))
        let detail = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "其他服务器的作品", type: kind)
        let query = try XCTUnwrap(MediaStatusQuery(detail))
        let hit = try await service.mediaCardStatus(for: query)
        XCTAssertEqual(hit.item?.server, "外部")
        let model = makeViewModel(detail: detail, apiService: service)
        model.applyFullDetail(detail)
        await model.waitForMediaServerCheckForTesting()
        XCTAssertNil(model.inAppPlaybackTarget)
        XCTAssertNil(model.favoriteTarget)
        XCTAssertEqual(service.sessionScope.mediaCardStatuses.cachedValue(for: query), hit)
        XCTAssertEqual(stub.batches().count, 1)
        XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
        XCTAssertEqual(playLinkRequestCount(), 0)
        model.cancelForPop()
      }
    }
  }

  func testDirectReturnToDetailRestoresSelectedFavoriteOwnerWithoutHome() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    for playback in [false, true] {
      for warmCache in [false, true] {
        UserDefaults.standard.set(playback, forKey: PlaybackPreferences.inAppPlaybackKey)
        let service = makeService(version: "v3.4.0")
        defer { _ = service.accountData.setMediaServerSelection(.all) }
        stub.configure {
          $0.mediaServers = #"[{"name":"Emby","type":"emby","enabled":true},{"name":"备用","type":"emby","enabled":true}]"#
          $0.clients = "[]"
          $0.existsResponse = Self.existsJSON(itemID: "show", server: "Emby")
          $0.itemDetail = #"{"item_id":"show","item_type":"Series","title":"回到详情","tmdb_id":"1"}"#
        }
        let coordinator = service.sessionScope.playbackCoordinator
        let original = try await coordinator.playbackServerCatalog(waitForConnections: false)
        let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "回到详情", type: "电视剧")
        let model = makeViewModel(detail: show, apiService: service)
        model.applyFullDetail(show)
        await model.waitForMediaServerCheckForTesting()
        model.setLibraryPageActive(false)
        XCTAssertTrue(service.accountData.setMediaServerSelection(.disabled))
        if !warmCache { service.mediaServerConfigCache.invalidateAll() }
        XCTAssertTrue(service.accountData.setMediaServerSelection(warmCache ? .all : .only(["Emby"])))
        await settle()
        model.setLibraryPageActive(true)
        await model.waitForMediaServerCheckForTesting()
        let owner = try XCTUnwrap(coordinator.favoriteCatalog?.server(named: "Emby"))
        XCTAssertNotEqual(owner.destination, original.server(named: "Emby")?.destination)
        XCTAssertEqual(model.favoriteTarget?.destination, owner.destination)
        XCTAssertEqual(model.favoriteTarget?.serverType, .emby)
        XCTAssertFalse(model.libraryCardNeedsReopen)
        XCTAssertNotNil(service.sessionScope.watchMarks.bound(model.watchMarkTarget))
        model.cancelForPop()
      }
    }
  }

  func testRestoredLibraryCardRequiresReopeningBeforeFavoritingTheSameID() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.4.0")
    defer { _ = service.accountData.setMediaServerSelection(.all) }
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.clients = "[]"
      $0.existsResponse = Self.existsJSON(itemID: "e1", server: "Emby")
    }
    let coordinator = service.sessionScope.playbackCoordinator
    _ = try await coordinator.playbackServerCatalog(waitForConnections: false)
    let detail = movie(title: "原卡片")
    let card = embySnapshot(confirmedByNavigation: true)
    let model = makeViewModel(detail: detail, apiService: service, libraryJumpSnapshot: card)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    let original = try XCTUnwrap(model.favoriteTarget?.destination)
    XCTAssertFalse(model.libraryCardNeedsReopen)
    model.setLibraryPageActive(false)
    XCTAssertTrue(service.accountData.setMediaServerSelection(.disabled))
    XCTAssertNil(model.favoriteTarget)
    XCTAssertFalse(model.libraryCardNeedsReopen)
    XCTAssertTrue(service.accountData.setMediaServerSelection(.all))
    await settle()
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertTrue(model.libraryCardNeedsReopen)
    XCTAssertNil(model.favoriteTarget)
    XCTAssertNil(model.libraryAppURL)
    let reopened = makeViewModel(detail: detail, apiService: service, libraryJumpSnapshot: card)
    let current = try XCTUnwrap(reopened.favoriteTarget?.destination)
    XCTAssertNotEqual(current, original)
    XCTAssertEqual(current, coordinator.favoriteCatalog?.server(named: "Emby")?.destination)
    XCTAssertFalse(reopened.libraryCardNeedsReopen)
    model.cancelForPop()
    reopened.cancelForPop()
  }

  func testHiddenDetailRechecksOnlyFinalServerSelectionOnReturn() async throws {
    let service = makeService()
    defer { _ = service.accountData.setMediaServerSelection(.all) }
    let detail = movie(title: "切换服务器")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.mediaServers = Self.twoEmbyServersJSON }
    let model = makeViewModel(detail: detail, apiService: service)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    func reads() -> Int { stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count }
    XCTAssertEqual(reads(), 1)
    model.setLibraryPageActive(false)
    for selected in [[], ["Emby"], ["Emby2"]] {
      XCTAssertTrue(service.accountData.setMediaServerSelection(.only(Set(selected))))
      await settle()
    }
    XCTAssertEqual(reads(), 1)
    model.setLibraryPageActive(true)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(reads(), 2)
  }

  /// 配置名不能证明同号条目的归属。多台 Emby 启用时，未确认的卡片不能按条目号逐台查跳转链接。
  func testTVSelectionWithdrawsOldCardLinkAndBlocksUnscopedPlayQueries() async throws {
    let service = makeService()
    defer { _ = service.accountData.setMediaServerSelection(.all) }
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyAndJellyfinServerJSON
      $0.playLinks["e1"] = Self.embyPlayJSON(itemID: "e1")
    }
    let model = makeViewModel(detail: movie(title: "电影"), apiService: service,
      libraryJumpSnapshot: embySnapshot(confirmedByNavigation: true))
    XCTAssertNotNil(model.libraryAppURL)
    XCTAssertTrue(service.accountData.setMediaServerSelection(.only(["Jellyfin"])))
    XCTAssertNil(model.libraryAppURL)
    let excluded = await service.resolveMediaServerAppURL(serverName: "Emby", itemID: "e1")
    XCTAssertNil(excluded.url)
    XCTAssertTrue(service.accountData.setMediaServerSelection(.only(["Emby"])))
    let legacy = await service.resolveMediaServerAppURL(serverName: "Emby", itemID: "e1")
    XCTAssertNil(legacy.url)
    XCTAssertEqual(playLinkRequestCount(), 0)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    let scoped = await service.resolveMediaServerAppURL(serverName: "Emby", itemID: "e1")
    XCTAssertNotNil(scoped.url)
    XCTAssertEqual(playLinkRequestCount(), 1)
    let link = try XCTUnwrap(DetailPlaceholderURLProtocol.stub.requests().last { $0.path.hasSuffix("/play/e1") })
    XCTAssertEqual(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
      [URLQueryItem(name: "server", value: "Emby")])
  }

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
    XCTAssertNotNil(viewModel.inAppPlaybackTarget, "单服保留按下时重试的入口")
    XCTAssertFalse(viewModel.offersMovieUpgrade, "仅按片名识别、服务器不可达，播放线索不能确认入库")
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

  // MARK: - 收藏

  /// 从媒体库卡片进来只认那张卡。其他入口以入库查询为准，说在本地库才能收藏。
  func testFavoriteFollowsTheCardOrTheLibraryLookup() async throws {
    let local = LibraryJumpSnapshot(
      server: "MoviePilot Local", serverType: .local, itemID: "local1", appLink: nil, isConfirmedByNavigation: true)
    let cases: [(card: LibraryJumpSnapshot?, exists: String?, expected: String?)] = [
      (local, "Emby", "local1"),
      (embySnapshot(confirmedByNavigation: true), "MoviePilot Local", "e1"),
      (nil, "MoviePilot Local", "found"),
      (nil, "Emby", "found"),
      (nil, nil, nil),
    ]
    let stub = DetailPlaceholderURLProtocol.stub
    for (index, item) in cases.enumerated() {
      stub.reset()
      stub.configure {
        $0.mediaServers = Self.embyServerJSON
        $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
        $0.existsResponse = Self.existsJSON(itemID: item.exists == nil ? nil : "found", server: item.exists)
      }
      let detail = movie(title: "收藏 \(index)")
      let model = makeViewModel(detail: detail, apiService: makeService(version: "v3.4.0"), libraryJumpSnapshot: item.card)
      XCTAssertEqual(model.favoriteTarget?.itemID, item.card?.itemID, "查到之前：第 \(index) 组")
      XCTAssertEqual(model.showsFavoriteWhileLoading, item.card != nil)
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertEqual(model.favoriteTarget?.server, item.card?.server ?? item.exists)
      XCTAssertEqual(model.favoriteTarget?.itemID, item.expected, "第 \(index) 组")
    }
  }

  func testExpandingSeasonsAndEpisodesBeforeLibraryCheckCanStillResolveFavorites() async {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.4.0")
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "分季剧", type: "电视剧")
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "series-1", server: "Emby")
    }
    let model = makeViewModel(detail: show, apiService: service)
    model.applyFullDetail(show)
    XCTAssertNil(model.favoriteTarget)
    let season = SubscribeSeasonRequest(mediaInfo: show, initialSeason: nil, initialEpisodeGroup: nil,
      seriesSource: model.favoriteSeriesSource)
    let episodes = MediaEpisodeGridRequest(mediaInfo: show, tmdbID: 1, initialSeason: 1,
      initialEpisodeGroup: nil, initialEpisodeOffset: nil, seriesSource: model.favoriteSeriesSource)
    let favorites = service.sessionScope.favorites
    let first = await favorites.favoriteSeries(for: season.mediaInfo, source: season.seriesSource)
    let second = await favorites.favoriteSeries(for: episodes.mediaInfo, source: episodes.seriesSource)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(first?.itemID, "series-1")
    XCTAssertEqual(second?.server, "Emby")
    XCTAssertEqual(first, second)
    XCTAssertEqual(model.favoriteSeriesSource, .known(first))
  }

  func testExpandingDuringEditionChangeCanLookUpTheNewLibrary() async {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.4.0")
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "分季剧", type: "电视剧")
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: "old", server: PlaybackServer.localName)
    }
    let model = makeViewModel(detail: show, apiService: service)
    model.applyFullDetail(show)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.favoriteTarget?.itemID, "old")
    DetailPlaceholderURLProtocol.stub.configure {
      $0.existsResponse = Self.existsJSON(itemID: "new", server: "Emby")
    }
    // 分季面板盖住详情时由面板查新库。不要让详情的后台查询和面板竞速。
    model.setLibraryPageActive(false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    XCTAssertNil(model.favoriteTarget)
    let source = model.favoriteSeriesSource
    XCTAssertEqual(source, .lookup())
    let result = await service.sessionScope.favorites.favoriteSeries(for: show, source: source)
    XCTAssertEqual(result?.server, "Emby")
    XCTAssertEqual(result?.itemID, "new")
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    XCTAssertEqual(model.favoriteSeriesSource, .known(nil))
    // 旧版仍支持手动标记。回到详情并查完归属后，分季入口只认新库。
    model.setLibraryPageActive(true)
    let ready = await waitUntil { model.watchMarkTarget?.item.itemID == "new" }
    XCTAssertTrue(ready)
    XCTAssertNil(model.favoriteTarget)
    XCTAssertEqual(model.favoriteSeriesSource.target?.requestID, result?.requestID)
    model.cancelForPop()
  }

  func testExpandingAfterANegativeLibraryCheckDoesNotRequestAnotherCopy() async {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let service = makeService(version: "v3.4.0")
    let show = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "分季剧", type: "电视剧")
    let model = makeViewModel(detail: show, apiService: service)
    model.applyFullDetail(show)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.favoriteSeriesSource, .known(nil))
    DetailPlaceholderURLProtocol.stub.configure {
      $0.existsResponse = Self.existsJSON(itemID: "other", server: "Emby")
    }
    let result = await service.sessionScope.favorites.favoriteSeries(for: show, source: model.favoriteSeriesSource)
    XCTAssertNil(result)
    XCTAssertEqual(DetailPlaceholderURLProtocol.stub.requests().filter { $0.path == "/api/v1/mediaserver/exists" }.count, 1)
  }

  func testOpeningAnExternalEpisodeDoesNotOfferTheLocalShowAsAFavorite() async {
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
      $0.existsResponse = Self.existsJSON(itemID: "localSeries", server: "MoviePilot Local")
    }
    var route = MediaInfo(tmdb_id: 1, source: "themoviedb", title: "同名剧集", type: "电视剧")
    route.libraryCardServer = "Emby"
    let model = makeViewModel(detail: route, apiService: makeService(version: "v3.4.0"))
    model.applyFullDetail(route)
    XCTAssertEqual(model.favoriteSeriesSource, .known(nil))
    await model.waitForMediaServerCheckForTesting()
    XCTAssertNil(model.favoriteTarget?.itemID)
    XCTAssertEqual(model.favoriteSeriesSource, .known(nil))
  }

  func testRejectedTitleRecognitionCannotFavoriteTheOriginalFile() throws {
    var route = movie(title: "同名电影")
    route.nameRecognitionCheck = try XCTUnwrap(NameRecognitionCheck(
      origin: MediaRecognitionOrigin(identity: nil, title: "同名电影", year: "2010", type: "电影"),
      originYear: "2010", tmdbID: 1, tmdbType: "电影"))
    let local = LibraryJumpSnapshot(
      server: PlaybackServer.localName, serverType: .local, itemID: "local1", appLink: nil, isConfirmedByNavigation: false)
    let model = makeViewModel(detail: route, apiService: makeService(version: "v3.4.0"), libraryJumpSnapshot: local)
    XCTAssertEqual(model.favoriteTarget?.itemID, "local1")
    model.applyFullDetail(MediaInfo(tmdb_id: 1, source: "themoviedb", title: "同名电影", type: "电影", year: "2024"))
    XCTAssertNil(model.favoriteTarget?.itemID)
  }

  func testFavoriteStaysHiddenOnOlderAndLiteBackends() async throws {
    let local = LibraryJumpSnapshot(
      server: "MoviePilot Local", serverType: .local, itemID: "local1", appLink: nil, isConfirmedByNavigation: true)
    let service = makeService(version: "v3.3.10")
    let model = makeViewModel(detail: movie(title: "旧版"), apiService: service, libraryJumpSnapshot: local)
    XCTAssertNil(model.favoriteTarget?.itemID)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0", APP_EDITION: "lite")
    XCTAssertNil(model.favoriteTarget?.itemID)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    XCTAssertEqual(model.favoriteTarget?.itemID, "local1")
  }

  /// 收藏不属于播放功能，关掉应用内播放也要查出影片在不在本地库。
  func testFavoriteIsStillFoundWithInAppPlaybackTurnedOff() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    DetailPlaceholderURLProtocol.stub.configure {
      $0.cardResponse = #"[{"item_id":null,"subscribed":false}]"#
      $0.existsResponse = Self.existsJSON(itemID: "found", server: "MoviePilot Local")
    }
    let detail = movie(title: "关闭播放")
    let model = MediaDetailViewModel(
      detail: detail, apiService: makeService(version: "v3.4.0"), allowsLibraryJump: false)
    viewModels.append(model)
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.favoriteTarget?.itemID, "found")
  }

  // MARK: - 已入库电影的「洗版」

  func testMovieSubscriptionChecksLibraryBeforeMemberPlaybackIsSupported() async {
    let stub = DetailPlaceholderURLProtocol.stub
    for (version, allowed) in [("v3.3.0", true), ("v3.3.1", true), ("v3.3.1", false)] {
      stub.reset()
      let api = makeService(version: version)
      api.currentUserForTesting = Token(
        access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true, "subscribe": allowed], user_id: 2, user_name: "member", avatar: nil)
      api.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      XCTAssertEqual(api.backendVersion.confirmed, MoviePilotVersion(version))
      XCTAssertFalse(api.playbackAvailability.canReadMediaRows)
      XCTAssertEqual(api.accessPolicy.canSubscribe(to: "电影"), allowed)
      stub.configure { $0.existsResponse = Self.existsJSON(itemID: "e1", server: "Emby") }
      let detail = movie(title: "旧版普通账号")
      let model = makeViewModel(detail: detail, apiService: api)
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertEqual(model.offersMovieUpgrade, allowed, version)
      XCTAssertEqual(model.buildSubscribeRequest().addRequest.best_version, allowed ? 1 : nil)
      XCTAssertFalse(model.awaitsMovieLibrary)
      XCTAssertNil(model.inAppPlaybackTarget)
      XCTAssertEqual(model.libraryJumpState, .hidden)
      let paths = stub.requests().map(\.path).filter { $0.contains("/mediaserver/") || $0.contains("/system/setting/") }
      XCTAssertEqual(paths, allowed ? ["/api/v1/mediaserver/exists"] : [])
    }
  }

  func testMovieUpgradeUsesCachedAndLateMappingWithoutPlayback() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let stub = DetailPlaceholderURLProtocol.stub
    let detail = MediaInfo(douban_id: "1234", source: "douban", title: "来源电影", type: "电影")
    let identity = try XCTUnwrap(detail.identity)
    for version in ["v3.3.10", "v3.4.1"] {
      for cached in [true, false] {
        stub.reset()
        let api = makeService(version: version)
        stub.configure {
          $0.movieMapping = true
          $0.cardResponse = #"[{"item_id":"mapped","server":"Emby"}]"#
          $0.mediaServers = Self.embyServerJSON
        }
        if cached {
          _ = try await api.fetchMediaMapping(identity: identity, type: "电影")
        }
        let model = MediaDetailViewModel(detail: detail, apiService: api, allowsLibraryJump: false)
        defer { model.cancelForPop() }
        model.applyFullDetail(detail)
        await model.waitForMediaServerCheckForTesting()
        if !cached {
          XCTAssertFalse(model.offersMovieUpgrade)
          _ = try await api.fetchMediaMapping(identity: identity, type: "电影")
          await model.waitForMediaServerCheckForTesting()
        }
        XCTAssertTrue(model.offersMovieUpgrade, "\(version), cached=\(cached)")
        let request = model.buildSubscribeRequest().addRequest
        XCTAssertEqual(request.best_version, 1)
        XCTAssertEqual(request.best_version_full, 0)
        XCTAssertEqual(request.media_source, "douban")
        XCTAssertEqual(request.media_id, "1234")
        XCTAssertNil(model.inAppPlaybackTarget)
        XCTAssertEqual(stub.batches().count, 1)
        XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, cached ? 0 : 1)
        if api.canUseFavorites {
          XCTAssertEqual(model.favoriteTarget?.itemID, "mapped")
        } else {
          XCTAssertFalse(stub.requests().contains { $0.path.hasSuffix("/setting/MediaServers") })
        }
        stub.configure { $0.cardResponse = #"[{"subscribed":false}]"# }
        await model.refreshMovieLibraryForSubscription()?.value
        XCTAssertEqual(stub.batches().count, 2, "回前台重新查映射后的条目")
        XCTAssertFalse(model.offersMovieUpgrade)
        XCTAssertNil(model.buildSubscribeRequest().addRequest.best_version)
      }
    }
  }

  func testLibraryMovieOffersUpgradeAndOtherMoviesKeepDefaultSubscription() async {
    let cases: [(exists: String, status: Int, present: Bool)] = [
      (Self.existsJSON(itemID: "e1", server: "Emby"), 200, true),
      (Self.existsJSON(itemID: nil), 200, false),
      (Self.existsJSON(itemID: nil), 500, false),
    ]
    for item in cases {
      DetailPlaceholderURLProtocol.stub.reset()
      DetailPlaceholderURLProtocol.stub.configure {
        $0.mediaServers = Self.embyServerJSON
        $0.existsStatus = item.status
        $0.existsResponse = item.exists
      }
      let model = makeViewModel(detail: movie(title: "电影"), apiService: makeService())
      XCTAssertTrue(model.awaitsMovieLibrary)
      model.applyFullDetail(movie(title: "电影"))
      XCTAssertTrue(model.awaitsMovieLibrary, "入库没有结论前按钮继续转圈")
      await model.waitForMediaServerCheckForTesting()
      XCTAssertFalse(model.awaitsMovieLibrary)
      XCTAssertEqual(model.offersMovieUpgrade, item.present, item.exists)
      let request = model.buildSubscribeRequest().addRequest
      XCTAssertEqual(request.best_version, item.present ? 1 : nil)
      XCTAssertEqual(request.best_version_full, item.present ? 0 : nil)
    }
  }

  /// 豆瓣等来源的电影先按来源查不到，映射补齐后再查一次才命中。两次之间不能停转，否则按钮会变两次。
  func testMappedMovieKeepsWaitingForTheSecondLibraryLookup() async throws {
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电影")
    let service = makeService(version: "v3.3.10")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":"mapped","server":"Emby","subscribed":false}]"#
      $0.holdCardStatus = true
    }
    let model = makeViewModel(detail: source, apiService: service)
    model.applyFullDetail(source)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.movieLibrary, .absent)
    service.sessionScope.mappingDidResolve(identity: try XCTUnwrap(source.identity), type: "movie")
    XCTAssertTrue(model.awaitsMovieLibrary, "映射一到就重新等待，和订阅补查之间没有空档")
    let held = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(held)
    stub.releaseCardStatus()
    await model.waitForMediaServerCheckForTesting()
    XCTAssertFalse(model.awaitsMovieLibrary)
    XCTAssertTrue(model.offersMovieUpgrade)
  }

  func testMappedMovieRecheckSharesFirstLookupDeadlineAndAcceptsLateHit() async throws {
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电影")
    let service = makeService(version: "v3.3.10")
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.holdCardStatus = true
      $0.cardResponse = #"[{"item_id":"late","server":"Emby","subscribed":false}]"#
    }
    let model = makeViewModel(detail: source, apiService: service)
    let started = ContinuousClock.now
    model.applyFullDetail(source)
    await model.waitForMediaServerCheckForTesting()
    try await Task.sleep(until: started + .milliseconds(1500), clock: .continuous)
    service.sessionScope.mappingDidResolve(identity: try XCTUnwrap(source.identity), type: "movie")
    XCTAssertTrue(model.awaitsMovieLibrary)
    let held = await waitUntil { stub.hasHeldCardStatus }
    XCTAssertTrue(held)
    let deadline = started + MediaDetailViewModel.movieLibraryWait + .milliseconds(750)
    let ended = await waitUntil(timeout: ContinuousClock.now.duration(to: deadline)) { !model.awaitsMovieLibrary }
    XCTAssertTrue(ended, "首屏等待上限包含来源映射补查")
    XCTAssertFalse(model.offersMovieUpgrade)
    stub.releaseCardStatus()
    await model.waitForMediaServerCheckForTesting()
    XCTAssertEqual(model.buildSubscribeRequest().best_version, 1)
  }

  func testSubscriptionEndAndForegroundDiscoveryPublishPlaybackWithoutDuplicateLookups() async throws {
    for subscriptionEnded in [true, false] {
      let stub = DetailPlaceholderURLProtocol.stub
      let api = makeService(version: "v3.3.10")
      let detail = movie(title: "刚入库")
      let model = makeViewModel(detail: detail, apiService: api)
      let preload = MediaPreloadTask(partialMedia: detail, apiService: api)
      defer { preload.cancel() }
      preload.isSubscribed = subscriptionEnded
      model.preloadTask = preload
      stub.configure {
        $0.mediaServers = Self.embyServerJSON
        $0.existsResponse = Self.existsJSON(itemID: nil)
      }
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertNil(model.inAppPlaybackTarget)
      let before = stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count
      stub.configure { $0.existsResponse = Self.existsJSON(itemID: "movie", server: "Emby") }
      if subscriptionEnded {
        preload.isSubscribed = false
      } else {
        model.refreshMovieLibraryOnActivation()
      }
      await model.waitForMediaServerCheckForTesting()
      XCTAssertEqual(model.inAppPlaybackTarget?.libraryItemRef?.itemID, "movie")
      XCTAssertTrue(model.offersMovieUpgrade)
      XCTAssertEqual(stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count, before + 1)
    }
  }

  func testMovieSubscriptionCompletionAndForegroundRefreshUpdateUpgradeSilently() async throws {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let detail = movie(title: "入库变化")
    let service = makeService()
    let stub = DetailPlaceholderURLProtocol.stub
    let model = makeViewModel(detail: detail, apiService: service)
    let preload = MediaPreloadTask(partialMedia: detail, apiService: service)
    defer { preload.cancel() }
    model.preloadTask = preload
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    model.settleMovieButton()
    XCTAssertFalse(model.offersMovieUpgrade)
    var states: [MediaDetailViewModel.MovieLibraryState] = []
    let observer = model.$movieLibrary.sink { states.append($0) }
    defer { observer.cancel() }
    preload.isSubscribed = true
    stub.configure {
      $0.holdSubscription = true
      $0.existsResponse = Self.existsJSON(itemID: "new", server: "Emby")
    }
    let check = Task { await model.refreshSubscriptionStatus() }
    let held = await waitUntil { stub.isHeld(.subscription) }
    XCTAssertTrue(held)
    stub.release(.subscription)
    let refreshed = await check.value
    XCTAssertTrue(refreshed)
    XCTAssertFalse(model.isSubscribed)
    let upgraded = await waitUntil { model.offersMovieUpgrade }
    XCTAssertTrue(upgraded)
    XCTAssertEqual(model.buildSubscribeRequest().best_version, 1)

    func activate() async {
      var lookup: Task<Void, Never>?
      await MediaDetailView.refreshActiveSubscriptionStatusOnSceneActivation(
        scenePhase: .active, refreshUnsubscribedMovie: { lookup = model.refreshMovieLibraryForSubscription() },
        shouldRefresh: { MediaDetailView.shouldRefreshActiveSubscriptionStatus(preloadTask: preload, viewModel: model) },
        refresh: { XCTFail("未订阅时不额外轮询订阅") })
      await lookup?.value
    }
    stub.configure { $0.existsStatus = 500 }
    await activate()
    XCTAssertTrue(model.offersMovieUpgrade, "查库失败不撤回上次结果")
    stub.configure {
      $0.existsStatus = 200
      $0.existsResponse = Self.existsJSON(itemID: nil)
    }
    await activate()
    XCTAssertFalse(model.offersMovieUpgrade)
    XCTAssertNil(model.buildSubscribeRequest().best_version)
    XCTAssertFalse(states.contains(.checking))
    XCTAssertNil(model.inAppPlaybackTarget)

    stub.configure {
      $0.holdExists = true
      $0.existsResponse = Self.existsJSON(itemID: "late", server: "Emby")
    }
    let late = try XCTUnwrap(model.refreshMovieLibraryForSubscription())
    let checking = await waitUntil { stub.isHeld(.exists) }
    XCTAssertTrue(checking)
    model.cancelForPop()
    stub.release(.exists)
    await late.value
    XCTAssertFalse(model.offersMovieUpgrade, "出栈后不再发布迟到的入库状态")
  }

  /// 按钮已经写了「订阅」，之后才查到入库：不再转圈，直接换成「洗版」，表单跟着变。
  func testSettledMovieButtonSwitchesToUpgradeWithoutSpinningAgain() async throws {
    let source = MediaInfo(douban_id: "1234", source: "douban", title: "来源", type: "电影")
    let service = makeService(version: "v3.3.10")
    DetailPlaceholderURLProtocol.stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.cardResponse = #"[{"item_id":"mapped","server":"Emby","subscribed":false}]"#
    }
    let model = makeViewModel(detail: source, apiService: service)
    model.applyFullDetail(source)
    await model.waitForMediaServerCheckForTesting()
    model.settleMovieButton()
    XCTAssertFalse(model.offersMovieUpgrade)
    var states: [MediaDetailViewModel.MovieLibraryState] = []
    let observer = model.$movieLibrary.sink { states.append($0) }
    defer { observer.cancel() }
    service.sessionScope.mappingDidResolve(identity: try XCTUnwrap(source.identity), type: "movie")
    await model.waitForMediaServerCheckForTesting()
    XCTAssertTrue(model.offersMovieUpgrade)
    XCTAssertEqual(model.buildSubscribeRequest().best_version, 1)
    XCTAssertFalse(states.contains(.checking), "停转后重查不能再转起来")
    XCTAssertEqual(states.filter { $0 == .present }.count, 1, "只换一次字")
  }

  func testSlowLibraryLookupChangesOnlyTheNextSubscription() async throws {
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.holdExists = true
      $0.holdSubscription = true
      $0.existsResponse = Self.existsJSON(itemID: "late", server: "Emby")
    }
    let detail = movie(title: "慢")
    let service = makeService()
    let model = makeViewModel(detail: detail, apiService: service)
    let preload = MediaPreloadTask(partialMedia: detail, apiService: service)
    defer { preload.cancel() }
    model.preloadTask = preload
    model.applyFullDetail(detail)
    let ended = await waitUntil(timeout: MediaDetailViewModel.movieLibraryWait + .seconds(3)) {
      !model.awaitsMovieLibrary
    }
    XCTAssertTrue(ended)
    model.settleMovieButton()
    XCTAssertFalse(model.offersMovieUpgrade)
    XCTAssertNil(model.buildSubscribeRequest().best_version)
    var form: Subscribe?
    var forms = 0
    func press() -> Task<Void, Never>? {
      MediaDetailView.startHeaderSubscribeAction(
        viewModel: model, isSubscribed: false, isCurrent: { true },
        showUnsubscribeConfirm: { XCTFail("不应取消订阅") }, startSubscribe: { forms += 1; form = $0 })
    }
    let action = try XCTUnwrap(press())
    XCTAssertNil(press(), "查重任务启动前就要挡住连按")
    let refreshing = await waitUntil { stub.isHeld(.subscription) }
    XCTAssertTrue(refreshing)
    stub.release(.exists)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertTrue(model.offersMovieUpgrade)
    XCTAssertNil(press(), "按钮换字不能让第二次按下覆盖原意图")
    stub.release(.subscription)
    await action.value
    XCTAssertEqual(forms, 1)
    let request = try XCTUnwrap(form).addRequest
    XCTAssertNil(request.best_version)
    XCTAssertNil(request.best_version_full)
    XCTAssertEqual(model.buildSubscribeRequest().addRequest.best_version, 1)
    let next = try XCTUnwrap(press())
    let heldAgain = await waitUntil { stub.isHeld(.subscription) }
    XCTAssertTrue(heldAgain)
    stub.release(.subscription)
    await next.value
    XCTAssertEqual(forms, 2)
    XCTAssertEqual(form?.addRequest.best_version, 1)
  }

  func testMovieHeaderAbandonsHeldCheckOnFocusLossAndNavigationReset() async throws {
    let service = makeService()
    let media = movie(title: "离开订阅按钮")
    let preload = MediaPreloadTask(partialMedia: media, apiService: service)
    preload.fullDetail = media
    preload.isSubscribed = false
    preload.isDetailReady = true
    let entry = ImageNavigationEntry(route: .media(media))
    let navigation = ImageNavigationCoordinator(
      apiService: service, initialEntry: entry, startsInitialMediaLoad: false)
    navigation.setStackForeground(true)
    let presses = PassthroughSubject<Void, Never>()
    let detail = MediaDetailView(
      apiService: service, detail: media, preloadTask: preload, isContentReady: .constant(true),
      routeID: entry.id, pageMediaID: media.id, imageLifecycle: navigation.lifecycle(for: entry))
    let host = UIHostingController(rootView: detail
      .buttonStyle(DetailHeaderPress(presses: presses, onPress: {}))
      .environmentObject(navigation)
      .environmentObject(NotificationManager(manager: service.fixtureManager))
      .environmentObject(MediaActionHandler(apiService: service))
      .environmentObject(service)
      .environment(\.scenePhase, .active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    let stub = DetailPlaceholderURLProtocol.stub
    defer {
      stub.release(.subscription)
      preload.cancel()
      navigation.retire()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    let ready = await waitUntil { system.focusedItem != nil && preload.hasFinishedDirectSubscriptionCheck }
    XCTAssertTrue(ready)
    await settle()
    let button = try XCTUnwrap(system.focusedItem)
    stub.configure { $0.holdSubscription = true }
    var results = 0
    let observer = preload.$isSubscribed.dropFirst().sink { _ in results += 1 }
    defer { observer.cancel() }
    for reset in [false, true] {
      presses.send()
      let started = await waitUntil { stub.isHeld(.subscription) }
      guard started else { return XCTFail("重新聚焦后应能立即发起查重") }
      if reset {
        NotificationCenter.default.post(name: .imageNavigationPresentationWillReset, object: service)
      } else {
        let modal = UIHostingController(rootView: Button("其他操作") {})
        modal.modalPresentationStyle = .overFullScreen
        host.present(modal, animated: false)
        let left = await waitUntil { system.focusedItem != nil && system.focusedItem !== button }
        XCTAssertTrue(left)
        await settle()
        modal.dismiss(animated: false)
        let returned = await waitUntil { system.focusedItem === button && host.presentedViewController == nil }
        XCTAssertTrue(returned)
      }
      stub.release(.subscription)
      await settle()
      XCTAssertEqual(results, 0, "失效的查重不应在回到原按钮后发布结果")
      XCTAssertNil(host.presentedViewController)
    }
  }

  func testCancelledHeaderPreparationCannotReleaseNewAction() async throws {
    let model = makeViewModel(detail: movie(title: "取消确认"), apiService: makeService())
    var resume: CheckedContinuation<Void, Never>?
    let first = try XCTUnwrap(model.startHeaderSubscription {
      await withCheckedContinuation { resume = $0 }
    })
    let waiting = await waitUntil { resume != nil }
    XCTAssertTrue(waiting)
    model.cancelHeaderSubscription()
    var finish: CheckedContinuation<Void, Never>?
    let second = model.startHeaderSubscription {
      await withCheckedContinuation { finish = $0 }
    }
    resume?.resume()
    await first.value
    let running = await waitUntil { finish != nil }
    XCTAssertTrue(running)
    XCTAssertNil(model.startHeaderSubscription { XCTFail("旧任务退出不能让第三次按下插队") })
    finish?.resume()
    await second?.value
    XCTAssertTrue(first.isCancelled)
  }

  func testCancelledHeaderCheckReleasesButtonWithoutPresentingForm() async throws {
    let detail = movie(title: "查重取消")
    let service = makeService()
    let model = makeViewModel(detail: detail, apiService: service)
    let preload = MediaPreloadTask(partialMedia: detail, apiService: service)
    defer { preload.cancel() }
    model.preloadTask = preload
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.holdSubscription = true }
    var forms = 0
    func press() -> Task<Void, Never>? {
      MediaDetailView.startHeaderSubscribeAction(
        viewModel: model, isSubscribed: false, isCurrent: { true },
        showUnsubscribeConfirm: { XCTFail("不应取消订阅") }, startSubscribe: { _ in forms += 1 })
    }
    let first = try XCTUnwrap(press())
    let held = await waitUntil { stub.isHeld(.subscription) }
    XCTAssertTrue(held)
    first.cancel()
    let second = press()
    XCTAssertNotNil(second, "取消查重后立即返回按钮，不必等旧请求释放")
    model.cancelForPop()
    stub.release(.subscription)
    await first.value
    await second?.value
    XCTAssertEqual(forms, 0)
    XCTAssertNil(press())
  }

  /// 关掉应用内播放后仍要知道电影有没有入库。首页卡片已确认的直接用，不多发请求。
  func testMovieUpgradeWorksWithInAppPlaybackOff() async {
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure { $0.existsResponse = Self.existsJSON(itemID: "e1", server: "Emby") }
    for snapshot in [nil, embySnapshot(confirmedByNavigation: true)] {
      let before = stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count
      let detail = movie(title: "关闭播放")
      let model = MediaDetailViewModel(
        detail: detail, apiService: makeService(version: "v3.3.10"), libraryJumpSnapshot: snapshot,
        allowsLibraryJump: false)
      viewModels.append(model)
      model.applyFullDetail(detail)
      await model.waitForMediaServerCheckForTesting()
      XCTAssertNil(model.inAppPlaybackTarget)
      XCTAssertTrue(model.offersMovieUpgrade)
      let after = stub.requests().filter { $0.path.hasSuffix("/mediaserver/exists") }.count
      XCTAssertEqual(after - before, snapshot == nil ? 1 : 0)
    }
  }

  /// 刚入库的片子 MoviePilot 还没同步到，查询说没有，首页卡片已确认的结论不能被它改回去。
  func testConfirmedHomeCardKeepsUpgradeWhenLookupMisses() async {
    let stub = DetailPlaceholderURLProtocol.stub
    stub.configure {
      $0.mediaServers = Self.embyServerJSON
      $0.existsResponse = Self.existsJSON(itemID: nil)
    }
    let detail = movie(title: "刚入库")
    let model = makeViewModel(
      detail: detail, apiService: makeService(), libraryJumpSnapshot: embySnapshot(confirmedByNavigation: true))
    var states: [MediaDetailViewModel.MovieLibraryState] = []
    let observer = model.$movieLibrary.removeDuplicates().sink { states.append($0) }
    defer { observer.cancel() }
    model.applyFullDetail(detail)
    await model.waitForMediaServerCheckForTesting()
    XCTAssertTrue(stub.requests().contains { $0.path.hasSuffix("/mediaserver/exists") })
    XCTAssertEqual(states, [.present])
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

  private func makeService(version: String = "v3.2.6") -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = Self.mpBase
    service.tokenForTesting = "mp-token"
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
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

  private func doubanMovieTarget(using service: APIService, title: String) -> MediaInfo {
    let source = MediaInfo(tmdb_id: 1, douban_id: "1234", source: "douban", title: title, type: "电影")
    let key = SystemViewModel.defaultOpenTMDBDetailKey
    let saved = UserDefaults.standard.object(forKey: key)
    defer { UserDefaults.standard.set(saved, forKey: key) }
    UserDefaults.standard.set(true, forKey: key)
    let target = MediaActionHandler.detailOpening(for: source, using: service).media
    XCTAssertEqual(target.tmdbRouteOrigin?.source, "douban")
    return target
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

/// 焦点留在同一按钮时，加载完成会换掉 action。每次按下都取当时的按钮配置。
private struct DetailHeaderPress: PrimitiveButtonStyle {
  let presses: PassthroughSubject<Void, Never>
  let onPress: () -> Void

  func makeBody(configuration: Configuration) -> some View {
    Button { configuration.trigger() } label: {
      configuration.label.background(Reader(presses: presses, action: {
        onPress()
        configuration.trigger()
      }))
    }
    .buttonStyle(.automatic)
  }

  private struct Reader: View {
    let presses: PassthroughSubject<Void, Never>
    let action: () -> Void
    @Environment(\.isFocused) private var focused

    var body: some View {
      Color.clear.onReceive(presses) { if focused { action() } }
    }
  }
}

private final class DetailPlaceholderStub: @unchecked Sendable {
  struct Scenario {
    var mediaServers = "[]"
    var clients: String?
    var failsMediaServerConfig = false
    var cardResponse: String?
    var holdCardStatus = false
    var holdDetail = false
    var movieMapping = false
    var holdCredits = false
    var holdEmptyDiscussion = false
    var hasRecommendation = false
    var holdExists = false
    var itemDetail: String?
    var holdSubscription = false
    var existsStatus = 200
    var existsResponse = #"{"success":true,"data":{"item":{}}}"#
    var playLinks: [String: String] = [:]
    var playLinkStatus = 200
  }

  private let lock = NSLock()
  private var scenario = Scenario()
  private var recorded: [URL] = []
  private var cardBatches: [[[String: Any]]] = []
  enum Pending { case card, credits, comments, exists, subscription }
  private var held: [Pending: () -> Void] = [:]

  func recordBatch(_ batch: [[String: Any]]) { lock.withLock { cardBatches.append(batch) } }
  func batches() -> [[[String: Any]]] { lock.withLock { cardBatches } }

  func hold(_ request: Pending, _ send: @escaping () -> Void) { lock.withLock { held[request] = send } }
  func isHeld(_ request: Pending) -> Bool { lock.withLock { held[request] != nil } }
  func release(_ request: Pending) {
    let send = lock.withLock { held.removeValue(forKey: request) }
    send?()
  }

  var hasHeldCardStatus: Bool { isHeld(.card) }
  var requestedComments: Bool { requests().contains { $0.path.hasPrefix("/api/v1/douban/interests/1234/") } }
  func releaseCardStatus() { release(.card) }

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    scenario = Scenario()
    recorded = []
    cardBatches = []
    held = [:]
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
    if scenario.holdEmptyDiscussion {
      let empty = #"{"success":true,"data":{"start":0,"count":0,"total":0,"items":[]}}"#
      if url.path.hasPrefix("/api/v1/douban/interests/1234/") {
        Self.stub.hold(.comments) { self.respond(statusCode: 200, body: empty) }
        return
      }
      if url.path.hasPrefix("/api/v1/douban/reviews/1234/") {
        respond(statusCode: 200, body: empty)
        return
      }
    }
    if url.path.hasPrefix("/api/v1/douban/interests/1234/") {
      respond(statusCode: 200, body: """
        {"success":true,"data":{"start":0,"count":1,"total":1,
         "items":[{"id":"c1","comment":"短评","rating":4.0,"vote_count":1,"author":{"name":"用户"}}]}}
        """)
      return
    }
    if scenario.holdDetail && url.path == "/api/v1/media/1" { return }
    if scenario.hasRecommendation && url.path.hasPrefix("/api/v1/tmdb/recommend/1/") {
      let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
      respond(statusCode: 200, body: params?.first(where: { $0.name == "page" })?.value == "1"
        ? #"[{"tmdb_id":2,"title":"推荐影片","type":"电影","source":"themoviedb"}]"# : "[]")
      return
    }
    if scenario.holdCredits && url.path.hasPrefix("/api/v1/tmdb/credits/1/") {
      let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
      guard params?.first(where: { $0.name == "page" })?.value == "1" else {
        respond(statusCode: 200, body: "[]")
        return
      }
      Self.stub.hold(.credits) {
        self.respond(statusCode: 200, body: scenario.hasRecommendation
          ? "[]" : #"[{"source":"themoviedb","id":"55","name":"演员"}]"#)
      }
      return
    }
    if scenario.holdExists && url.path == "/api/v1/mediaserver/exists" {
      Self.stub.hold(.exists) { self.respond(statusCode: scenario.existsStatus, body: scenario.existsResponse) }
      return
    }
    if scenario.holdSubscription && url.path.hasPrefix("/api/v1/subscribe/media/") {
      Self.stub.hold(.subscription) { self.respond(statusCode: 200, body: "{}") }
      return
    }
    if url.path == "/api/v1/mediaserver/clients", let clients = scenario.clients {
      respond(statusCode: 200, body: clients)
    } else if url.path == "/api/v1/system/setting/MediaServers" {
      if scenario.failsMediaServerConfig {
        respond(statusCode: 500, body: #"{"detail":"MediaServers unavailable"}"#)
      } else {
        respond(statusCode: 200, body: #"{"value":\#(scenario.mediaServers)}"#)
      }
    } else if url.path == "/api/v1/media/mapping", scenario.movieMapping {
      respond(statusCode: 200, body: """
        {"success":true,"data":{"media_source":"douban","media_id":"1234","type":"movie",
         "tmdb_id":5678,"tmdb_type":"movie"}}
        """)
    } else if url.path == "/api/v1/media/mapping" {
      respond(statusCode: 200, body: """
        {"success":true,"data":{"media_source":"douban","media_id":"1234","type":"tv","season":2,
         "tmdb_id":5678,"tmdb_type":"tv","tmdb_season":2}}
        """)
    } else if url.path == "/api/v1/media/status", request.httpMethod == "POST",
      let data = request.readBodyForTesting(),
      let batch = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    {
      Self.stub.recordBatch(batch)
      let results = batch.map { ["item_id": "item-" + ($0["media_id"] as? String ?? ""), "server": "Emby"] }
      let body = scenario.cardResponse ?? String(decoding: try! JSONSerialization.data(withJSONObject: results), as: UTF8.self)
      if scenario.holdCardStatus {
        Self.stub.hold(.card) { self.respond(statusCode: 200, body: body) }
      } else {
        respond(statusCode: 200, body: body)
      }
    } else if url.path == "/api/v1/mediaserver/detail", let item = scenario.itemDetail {
      respond(statusCode: 200, body: item)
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
