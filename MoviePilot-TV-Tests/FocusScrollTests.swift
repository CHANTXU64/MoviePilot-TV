import Combine
import Kingfisher
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class FocusScrollTests: XCTestCase {
  func testHorizontalCorrectionOnlyMovesTheMissingPartAndRespectsBounds() {
    func offset(_ left: CGFloat, width: CGFloat = 256, contentWidth: CGFloat = 3000) -> CGFloat? {
      HorizontalFocusVisibility.offset(
        revealing: CGRect(x: left, y: 0, width: width, height: 384),
        in: CGRect(x: 400, y: 0, width: 1000, height: 500),
        contentWidth: contentWidth)
    }
    XCTAssertNil(offset(400))
    XCTAssertNil(offset(1144))
    XCTAssertNil(offset(598))
    XCTAssertEqual(offset(378), 378)
    XCTAssertEqual(offset(1200), 456)
    XCTAssertEqual(offset(2400), 1656)
    XCTAssertEqual(offset(-10), 0)
    XCTAssertEqual(offset(2800), 2000)
    XCTAssertNil(offset(100, contentWidth: 980))
    XCTAssertNil(offset(600, width: 1100))
  }

  func testVisibleCardDoesNotTriggerASecondScrollForDecorativePadding() {
    let viewport = CGRect(x: 400, y: 0, width: 1000, height: 500)
    func correction(_ x: CGFloat) -> CGFloat? {
      HorizontalFocusVisibility.offset(
        revealing: CGRect(x: x, y: 0, width: 256, height: 384),
        in: viewport, contentWidth: 3000, inset: 81)
    }
    XCTAssertNil(correction(400))
    XCTAssertNil(correction(1144))
    XCTAssertNil(correction(1144.25))
    XCTAssertEqual(correction(350), 269)
    XCTAssertEqual(correction(1200), 537)
  }

  func testNativeRowTargetIsConsumedOnceAndNeverScrollsPastTheEnds() {
    let scroll = FocusRowScroll()
    // SwiftUI 持有行为的值副本，焦点通知和系统滚动必须看到同一次请求。
    let behavior = scroll.behavior
    scroll.behavior.prepare(.center(1258))
    XCTAssertFalse(behavior.wasConsumed)
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400), 778)
    XCTAssertTrue(scroll.behavior.wasConsumed)
    XCTAssertNil(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400))
    scroll.behavior.prepare(.center(210))
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400), 0)
    scroll.behavior.prepare(.center(4150))
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400), 3440)
    scroll.behavior.prepare(.center(550))
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 700), 0)
  }

  func testRapidFocusReversalReplacesNativeTargetAndExitDropsIt() {
    let scroll = FocusRowScroll()
    let behavior = scroll.behavior
    scroll.behavior.prepare(.center(2010))
    scroll.behavior.prepare(.center(1570))
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 1080, contentHeight: 4100), 1030)
    scroll.behavior.prepare(.center(2010))
    scroll.cancel()
    XCTAssertNil(behavior.takeOffset(viewportHeight: 1080, contentHeight: 4100))
  }

  func testSameRowMovePreservesOnlyAnAlreadyAppliedCenter() {
    let scroll = FocusRowScroll()
    let target = scroll.behavior
    scroll.prepareMove(from: "grid", to: "grid", position: .center(920))
    XCTAssertNil(target.takeOffset(viewportHeight: 960, contentHeight: 4400))
    XCTAssertFalse(target.wasConsumed)

    scroll.prepareMove(from: "grid", to: "shelf", position: .center(1500))
    scroll.prepareMove(from: "shelf", to: "shelf", position: nil)
    XCTAssertNil(target.takeOffset(viewportHeight: 960, contentHeight: 4400))
    XCTAssertFalse(target.wasConsumed, "未执行的对齐仍需由页面补位")

    scroll.prepareMove(from: "grid", to: "shelf", position: .center(1500))
    XCTAssertEqual(target.takeOffset(viewportHeight: 960, contentHeight: 4400), 1020)
    scroll.prepareMove(from: "shelf", to: "shelf", position: nil)
    XCTAssertTrue(target.wasConsumed, "横向换卡不应再触发纵向补位")
    scroll.prepareMove(from: "shelf", to: "first", position: nil)
    XCTAssertFalse(target.wasConsumed)
  }

  func testSameRowMoveRenewsOnlyTheAlreadyAppliedTarget() {
    let scroll = FocusRowScroll()
    let target = scroll.behavior
    scroll.prepareMove(from: "a", to: "b", position: .center(1500))
    XCTAssertEqual(target.takeOffset(viewportHeight: 960, contentHeight: 4400), 1020)

    // 下一轮主队列执行 move 之前，同行横移触发系统重算。保留搜索页的底边标记。
    scroll.prepareMove(from: "b", to: "b", position: .bottom(1520 + 720 / 2))
    XCTAssertTrue(target.wasConsumed)
    XCTAssertEqual(target.takeOffset(viewportHeight: 960, contentHeight: 4400), 920)
    XCTAssertNil(target.takeOffset(viewportHeight: 960, contentHeight: 4400))
    scroll.prepareMove(from: "b", to: "b", position: .center(1550))
    scroll.prepareMove(from: "b", to: "b", position: .center(1560))
    XCTAssertEqual(target.takeOffset(viewportHeight: 960, contentHeight: 4400), 1080)
    scroll.prepareMove(from: "b", to: "b", position: .center(1560))
    scroll.prepareMove(from: "b", to: "c", position: .center(1900))
    XCTAssertFalse(target.wasConsumed)
    XCTAssertEqual(target.takeOffset(viewportHeight: 960, contentHeight: 4400), 1420)
  }

  func testRowTargetsSurvivePreloadedCardsPastBothHorizontalEdges() async throws {
    let model = RowMotionFixture()
    let scroll = FocusRowScroll()
    try await withWindow(RowMotionHost(model: model, scroll: scroll)) { _ in
      try await wait { !model.midpoints.isEmpty }
      @MainActor func card(_ row: Int, x: CGFloat) -> CGRect {
        CGRect(x: x, y: model.center(of: row) - 40, width: 160, height: 80)
      }
      let left = card(2, x: -600)
      let right = card(3, x: 2600)
      let target = scroll.behavior
      scroll.prepareTarget(from: left, to: right, vertical: true)
      XCTAssertEqual(target.takeOffset(viewportHeight: 540, contentHeight: 2000), model.center(of: 3) - 270)
      scroll.prepareTarget(from: right, to: card(3, x: 2800), vertical: false)
      XCTAssertEqual(target.takeOffset(viewportHeight: 540, contentHeight: 2000), model.center(of: 3) - 270)
      scroll.prepareTarget(from: right, to: left, vertical: true)
      XCTAssertEqual(target.takeOffset(viewportHeight: 540, contentHeight: 2000), model.center(of: 2) - 270)
      scroll.prepareTarget(from: left, to: card(-1, x: 0), vertical: true)
      XCTAssertFalse(target.wasConsumed)
      XCTAssertNil(target.takeOffset(viewportHeight: 540, contentHeight: 2000))
    }
  }

  func testSameRowMoveWithoutRecalculationDoesNotStartAnotherScroll() async throws {
    let model = RowMotionFixture()
    let scroll = FocusRowScroll()
    try await withWindow(RowMotionHost(model: model, scroll: scroll)) { _ in
      try await wait { !model.midpoints.isEmpty }
      let original = try XCTUnwrap(model.midpoints.last)
      let center = model.center(of: 6)
      scroll.prepareMove(from: 5, to: 6, position: .center(center))
      XCTAssertNotNil(scroll.behavior.takeOffset(viewportHeight: 540, contentHeight: 2000))
      scroll.prepareMove(from: 6, to: 6, position: .center(center))
      model.row = 6
      try await wait { model.applied == 6 }
      XCTAssertNil(scroll.behavior.takeOffset(viewportHeight: 540, contentHeight: 2000))
      // 未实际执行系统滚动，任何位移都来自多余的 scrollTo。
      try await Task.sleep(for: .milliseconds(420))
      XCTAssertEqual(try XCTUnwrap(model.midpoints.last), original, accuracy: 1)
    }
  }

  func testLeavingDuringDecelerationDoesNotWaitForOldIdleOnReturn() async {
    let scroll = FocusRowScroll()
    var visits: [String] = []
    scroll.phaseChanged(.decelerating)
    scroll.cancel()
    scroll.schedule(waitForIdle: true) { visits.append("before") }
    XCTAssertTrue(scroll.isWaitingForIdle, "短暂失焦不应中断减速")
    scroll.reset()
    scroll.schedule(waitForIdle: true) { visits.append("after") }
    await nextMainTurn()
    XCTAssertEqual(visits, ["after"])
    scroll.phaseChanged(.idle)
    await nextMainTurn()
    XCTAssertEqual(visits, ["after"])
  }

  func testRowScrollReplacesPendingMovesAndCancelsOnExit() async {
    let scroll = FocusRowScroll()
    var visited: [Int] = []
    scroll.schedule { visited.append(1) }
    scroll.schedule { visited.append(2) }
    scroll.schedule { visited.append(3) }
    XCTAssertTrue(visited.isEmpty)
    await nextMainTurn()
    XCTAssertEqual(visited, [3])
    scroll.schedule { visited.append(4) }
    scroll.cancel()
    await nextMainTurn()
    XCTAssertEqual(visited, [3])
  }

  func testReentryAtFirstRowDuringDecelerationDoesNotScrollBackThroughEveryRow() async {
    let scroll = FocusRowScroll()
    var visited: [String] = []
    scroll.phaseChanged(.decelerating)
    scroll.schedule(waitForIdle: true) { visited.append("continue") }
    await nextMainTurn()
    scroll.schedule { visited.append("latest") }
    await nextMainTurn()
    XCTAssertTrue(visited.isEmpty)
    XCTAssertTrue(scroll.isWaitingForIdle)
    scroll.schedule { visited.append("grid") }
    scroll.phaseChanged(.idle)
    await nextMainTurn()
    XCTAssertEqual(visited, ["grid"])
    XCTAssertFalse(scroll.isWaitingForIdle)
    scroll.phaseChanged(.decelerating)
    scroll.schedule { visited.append("continue") }
    await nextMainTurn()
    XCTAssertEqual(visited, ["grid", "continue"], "正常上移不等滚动停稳")
  }

  private func nextMainTurn() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  func testMovingAgainDuringRowScrollCentersOnlyTheLastTarget() async throws {
    let model = RowMotionFixture()
    try await withWindow(RowMotionHost(model: model)) { _ in
      try await wait { model.midpoints.count > 0 }
      let far = model.center(of: 7)
      let final = model.center(of: 2)
      model.row = 7
      try await wait { model.midpoints.last.map { $0 > final + 1 && $0 < far - 1 } == true }
      model.row = 2
      try await wait {
        model.applied == 2 && model.midpoints.last.map { abs($0 - final) <= 1 } == true && !model.scrolling
      }
      XCTAssertEqual(try XCTUnwrap(model.midpoints.last), final, accuracy: 1)
    }
  }

  func testContinuousRowMovesReachTheLastRowWithoutAnotherPress() async throws {
    let model = RowMotionFixture()
    try await withWindow(RowMotionHost(model: model)) { _ in
      try await wait { !model.midpoints.isEmpty }
      // 每段动画未完成时再次换行，最后一次请求之后不补发定位。
      for row in 3...6 {
        model.row = row
        if row != 6 { try await Task.sleep(for: .milliseconds(215)) }
      }
      let final = model.center(of: 6)
      try await wait {
        model.applied == 6 && model.midpoints.last.map { abs($0 - final) <= 1 } == true && !model.scrolling
      }
      let path = model.midpoints.map { String(format: "%.0f", $0) }.joined(separator: " ")
      let attachment = XCTAttachment(string: path)
      attachment.name = "连续换行的可见范围中点（pt）"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
  }

  private func gridLibraries(count: Int) throws -> [MediaLibrary] {
    let server = MediaLibraryServer(name: "测试", destination: PlaybackServer.Destination())
    return try (1...count).map { index in
      // 空库仍展示大卡片，不会为测试网格预读下面的海报。
      let data = Data(#"{"id":"\#(index)","name":"库\#(index)","item_count":0}"#.utf8)
      return MediaLibrary(server: server, info: try JSONDecoder().decode(MediaServerLibrary.self, from: data))
    }
  }

  func testSearchRowsContinueCenteringAfterImmediateSidewaysMove() async throws {
    for inset: CGFloat in [0, 360] {
      let model = SearchMotionFixture()
      try await withWindow(SearchMotionHost(model: model, inset: inset)) { window in
        try await wait { model.focus == 0 }
        // 系统先把按钮移入视口，下一轮主队列才会补齐居中。两段之间也可能暂时报告 idle。
        @MainActor func waitForCenter(_ id: Int) async throws {
          try await wait("目标 \(id)，留白 \(inset)，偏移 \(model.y)，焦点 \(String(describing: focusFrame(in: window)))") {
            guard model.focus == id, !model.moving, let frame = focusFrame(in: window) else { return false }
            return abs(frame.midY - window.bounds.midY) <= 1
          }
          await nextMainTurn()
          XCTAssertEqual(model.focus, id)
          XCTAssertEqual(try XCTUnwrap(focusFrame(in: window)).midY, window.bounds.midY, accuracy: 1)
        }
        model.request = 6
        try await waitForCenter(6)
        model.request = 0
        try await wait { model.focus == 0 && !model.moving && model.y <= 1 }
        model.request = 6
        try await wait { model.focus == 6 }
        model.request = 7
        try await waitForCenter(7)
      }
    }
  }

  func testSearchReturnsToTopWhenFocusComesBackToFirstRow() async throws {
    // 减弱动态效果时不改系统的滚动终点，由页面自己滚回。
    for reduceMotion in [false, true] {
      let model = SearchMotionFixture()
      let host = SearchMotionHost(model: model, inset: 360)
        .environment(\._accessibilityReduceMotion, reduceMotion)
      try await withWindow(host) { window in
        try await wait { model.focus == 0 && !model.moving && focusFrame(in: window) != nil }
        let top = try XCTUnwrap(focusFrame(in: window)).midY
        for lower in [2, 6] {
          model.request = lower
          try await wait("目标 \(lower)，减弱动态效果 \(reduceMotion)，偏移 \(model.y)") {
            guard model.focus == lower, !model.moving, let frame = focusFrame(in: window) else { return false }
            return abs(frame.midY - window.bounds.midY) <= 1
          }
          model.request = 0
          try await wait("从 \(lower) 返回，减弱动态效果 \(reduceMotion)，偏移 \(model.y)，焦点 \(String(describing: focusFrame(in: window)))") {
            guard model.focus == 0, !model.moving, let frame = focusFrame(in: window) else { return false }
            return abs(frame.midY - top) <= 1
          }
        }
      }
    }
  }

  func testSearchShelvesExposeNextScreenBeforeScrolling() async throws {
    let api = APIService.isolatedTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: api)
    let movies = (1...40).map { (index: Int) in MediaInfo(tmdb_id: index, title: "海报\(index)", type: "电影") }
    let people = try (1...40).map { index in
      let json = #"{"id":"\#(index)","name":"人物\#(index)"}"#
      return try JSONDecoder().decode(Person.self, from: Data(json.utf8))
    }
    let trending = ResultRow(
      title: nil, rowId: "trending", items: movies, subscriptionHandler: SubscriptionHandler(apiService: api),
      tail: .none, loadsPageImages: false,
      onLoadMore: { _ in }, onRetry: {}, onShareTapped: { _ in }
    )
    .environmentObject(coordinator)
    .environmentObject(MediaActionHandler(apiService: api))
    .environmentObject(api)
    try await withWindow(trending) { window in
      try await checkMountedCards(window, width: 256, count: movies.count)
    }
    let persons = PersonResultRow(
      title: "演职人员", rowId: "persons", items: people, tail: .retry, loadsPageImages: false,
      onLoadMore: { _ in }, onRetry: {}
    )
    .environmentObject(coordinator)
    .environmentObject(api)
    try await withWindow(persons) { window in
      try await checkMountedCards(window, width: 210, count: people.count)
    }
  }

  func testBestResultsKeepColumnOrderAndLastOddCardAtTop() async throws {
    for count in [3, 11, 12] {
      let entries = (1...count).map { BestResultItem.media(MediaInfo(tmdb_id: $0, title: "卡\($0)", type: "电影")) }
      var frames: [Int: CGRect] = [:]
      let content = FocusedCardScrollView {
        BestResultColumns(items: entries, anchorID: nil, usesFocusWindow: true) { index, _, _ in
          Button {} label: { Color.blue.frame(width: 500, height: 190) }
            .buttonStyle(.plain)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames[index] = $0 }
        }
      }
      try await withWindow(content) { _ in
        try await wait { frames.count == count }
        let first = try XCTUnwrap(frames[0])
        for i in 0..<count {
          let frame = try XCTUnwrap(frames[i])
          let rows = count <= 3 ? 1 : 2
          XCTAssertEqual(frame.minX - first.minX, CGFloat(i / rows) * 526, accuracy: 1)
          XCTAssertEqual(frame.minY - first.minY, CGFloat(i % rows) * 216, accuracy: 1)
        }
      }
    }
  }

  func testBestResultsLoadBothPostersInEveryVisibleColumn() async throws {
    for (count, anchor, optimized, expected) in [
      (3, nil, true, 0..<3), (8, nil, true, 0..<8), (12, nil, true, 0..<8),
      (12, 1, true, 0..<8), (12, 10, true, 4..<12), (11, 10, true, 4..<11),
      (12, nil, false, 0..<12),
    ] as [(Int, Int?, Bool, Range<Int>)] {
      let items = (1...count).map { BestResultItem.media(MediaInfo(tmdb_id: $0, title: "卡\($0)", type: "电影")) }
      var loads: [Int: Bool] = [:]
      let row = FocusedCardScrollView {
        BestResultColumns(items: items, anchorID: anchor.map { items[$0].id }, usesFocusWindow: optimized) {
          index, _, nearby in
          BestResultCard(title: "卡\(index)", loadsImage: nearby, action: {})
            .onAppear { loads[index] = nearby }
        }
      }
      try await withWindow(row) { _ in
        try await wait { loads.count == count }
        XCTAssertEqual(loads.filter(\.value).keys.sorted(), Array(expected))
      }
    }
  }

  func testPlayerStillRowMountsLateCurrentItemAndBothNeighbors() async throws {
    let cards = (0..<100).map { DiscTitleCard(title: .init(id: $0, durationSeconds: 120), systemImage: "film") }
    let coordinator = FocusCoordinator(initial: "cards")
    let tab = VideoPlayer.ViewState.Focus.supplementTabs
    let content = VStack {
      Button("标题") {}
        .coordinatedFocus(tab)
      VideoPlayer.PosterCollectionView(
        data: cards[10..<90], currentElementID: 71, badge: { _ in nil }, title: \.displayTitle, action: { _ in }
      )
      .coordinatedFocus("cards")
    }
    .environmentObject(coordinator)
    .ignoresSafeArea(.container, edges: .horizontal)
    try await withWindow(content, makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let scroll = try XCTUnwrap(horizontalScroll(in: window))
      let stride = StillCardLayout.size.width + StillCardLayout.spacing
      let inset = StillCardLayout.rowInset
      @MainActor func index(_ item: any UIFocusItem) -> Int? {
        guard let frame = HorizontalFocusVisibility.frame(of: item, in: scroll),
          abs(frame.width - StillCardLayout.size.width) <= 1 else { return nil }
        return 10 + Int(((frame.minX - inset) / stride).rounded())
      }
      @MainActor func focused() -> Int? { system.focusedItem.flatMap(index) }
      @MainActor func mounted() -> [Int] { cardsInScroll(scroll).compactMap(index) }
      try await wait("打开后实际焦点 \(String(describing: focused()))，挂载 \(mounted())") {
        focused() == 71 && abs(scroll.contentOffset.x - 61 * stride) < 1
      }
      XCTAssertTrue(Set(mounted()).isSuperset(of: [70, 71, 72]))
      XCTAssertFalse(mounted().contains(10))
      // 离开在播项超过一屏，回到同一标签再进入，面板不重新挂载。
      let host = try XCTUnwrap(window as? CardFocusWindow)
      for next in 72...83 {
        let item = try XCTUnwrap(
          cardsInScroll(scroll).first { index($0) == next }, "目标 \(next)，挂载 \(mounted())")
        host.target = item
        system.requestFocusUpdate(to: host)
        system.updateFocusIfNeeded()
        try await wait("请求 \(next)，实际 \(String(describing: focused()))") { focused() == next }
        host.target = nil
        // 模拟连续输入；一次主队列让步可能仍在同一帧里。
        try await Task.sleep(for: .milliseconds(40))
      }
      try await wait { !mounted().contains(71) }
      coordinator.focus(tab)
      try await wait { coordinator.focusedIDs.contains(tab) && mounted().contains(71) }
      coordinator.focus("cards")
      try await wait("重入后实际焦点 \(String(describing: focused()))") {
        focused() == 71 && abs(scroll.contentOffset.x - 61 * stride) < 1
      }
    }
  }

  private func horizontalScroll(
    in view: UIView, minWidth: CGFloat = UIScreen.main.bounds.width, maxWidth: CGFloat = .infinity
  ) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.contentSize.width > minWidth, scroll.contentSize.width <= maxWidth {
      return scroll
    }
    for child in view.subviews {
      if let scroll = horizontalScroll(in: child, minWidth: minWidth, maxWidth: maxWidth) { return scroll }
    }
    return nil
  }

  private func cardsInScroll(_ scroll: UIScrollView) -> [any UIFocusItem] {
    CardFocusWindow.cards(in: scroll)
  }

  private func checkMountedCards(_ window: UIWindow, width: CGFloat, count: Int) async throws {
    let scroll = try XCTUnwrap(horizontalScroll(in: window))
    let items = cardsInScroll(scroll)
    XCTAssertLessThan(items.count, count)
    XCTAssertGreaterThan(items.count, Int((window.bounds.width / (width + 40)).rounded(.up)), "预挂载到屏外，\(items.map(\.frame))")
  }

  func testReplacingSearchPagesResetsFarOffsetForSameSizeResults() async throws {
    let service = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: FocusSearchService.self).current
    }
    let api = try XCTUnwrap(service as? FocusSearchService)
    api.replaceSessionForTesting(baseURL: "https://focus-search.invalid", token: "test",
      currentUser: Token(access_token: "test", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], user_id: 302, user_name: "test", avatar: nil))
    let suite = "BestResults.\(UUID())"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
    preferences.set(MemoryOptimizationMode.enabled.rawValue, forKey: MemoryOptimizationSettings.modeKey)
    defer { preferences.removePersistentDomain(forName: suite) }
    let cache = KingfisherManager.shared.cache
    let processors: [any ImageProcessor] = [
      ResizingImageProcessor(referenceSize: CGSize(width: 100, height: 150), mode: .aspectFill),
      MediaCard.posterProcessor(for: MediaCard.defaultPosterSize),
    ]
    let images = try ["film", "tv"].map { try XCTUnwrap(UIImage(systemName: $0)) }
    defer {
      for url in api.posters.values {
        for processor in processors {
          cache.removeImage(forKey: api.imageSource(for: url).cacheKey, processorIdentifier: processor.identifier, fromDisk: false)
        }
      }
    }
    for (i, query) in ["第一批", "第二批"].enumerated() {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
      api.posters[query] = url
      for processor in processors {
        try await cache.store(images[i], forKey: api.imageSource(for: url).cacheKey,
          processorIdentifier: processor.identifier, toDisk: false)
      }
    }
    let coordinator = ImageNavigationCoordinator(apiService: api)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let search = SearchViewModel(apiService: api)
    search.mediaSearchSource = .bangumi
    search.query = "第一批"
    await search.submitCurrentSearch()
    let first = try XCTUnwrap(search.moviePaginator)
    XCTAssertEqual(first.items.count, 40)
    XCTAssertEqual(search.bestResults.count, 12)
    let results = VStack {
      Button("搜索框") {}
      UnifiedSearchResult(viewModel: search, imageLifecycle: coordinator.rootLifecycle,
        subscriptionHandler: SubscriptionHandler(apiService: api), onShareTapped: { _ in })
    }
    .environmentObject(coordinator)
    .environmentObject(MediaActionHandler(apiService: api))
    .environmentObject(api)
    .defaultAppStorage(preferences)
    try await withWindow(results, makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
      let host = try XCTUnwrap(window as? CardFocusWindow)
      @MainActor func best() -> UIScrollView? {
        self.horizontalScroll(in: window, minWidth: 3000, maxWidth: 3400)
      }
      @MainActor func loaded(_ scroll: UIScrollView, image: UIImage) -> [Int] {
        imageViews(in: scroll).compactMap { surface in
          guard surface.image === image, surface.lastInstallFadeDuration == 0 else { return nil }
          return Int(surface.convert(surface.bounds, to: scroll).midX / 526)
        }.sorted()
      }
      let initialBest = try XCTUnwrap(best())
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
      let last = try XCTUnwrap(cardsInScroll(initialBest).max { $0.frame.midX < $1.frame.midX })
      host.focus(last)
      try await wait("最佳结果未进入末列") {
        initialBest.contentOffset.x > 1000 && loaded(initialBest, image: images[0]) == [2, 2, 3, 3, 4, 4, 5, 5]
      }
      let field = try XCTUnwrap(headerItems(in: host).first?.item)
      XCTAssertFalse(initialBest.contains(field))
      host.focus(field)
      try await wait { system.focusedItem === field }
      XCTAssertGreaterThan(initialBest.contentOffset.x, 1000)
      let original = try XCTUnwrap(horizontalScroll(in: window, minWidth: 8000))
      original.setContentOffset(CGPoint(x: 5000, y: 0), animated: false)
      try await wait { original.contentOffset.x > 4000 }
      search.query = "第二批"
      await search.submitCurrentSearch()
      let replacement = try XCTUnwrap(search.moviePaginator)
      XCTAssertNotEqual(first.listID, replacement.listID)
      XCTAssertEqual(replacement.items.count, first.items.count)
      XCTAssertEqual(search.bestResults.count, 12)
      try await wait("最佳结果换词后未恢复首屏，偏移 \(best()?.contentOffset.x ?? -1)") {
        guard let scroll = best() else { return false }
        return abs(scroll.contentOffset.x + scroll.adjustedContentInset.left) < 1
          && loaded(scroll, image: images[1]) == [0, 0, 1, 1, 2, 2, 3, 3]
          && loaded(scroll, image: images[0]).isEmpty
      }
      let current = { @MainActor in self.horizontalScroll(in: window, minWidth: 8000) }
      try await wait("换词后 x=\(current()?.contentOffset.x ?? -1)，留白 \(current()?.adjustedContentInset.left ?? -1)") {
        guard let scroll = current() else { return false }
        return abs(scroll.contentOffset.x + scroll.adjustedContentInset.left) < 1
      }
    }
  }

  private func imageViews(in view: UIView) -> [PageManagedImageView] {
    if let surface = view as? PageManagedImageView { return [surface] }
    return view.subviews.flatMap { imageViews(in: $0) }
  }

  func testSwitchingHomeServersAfterDeepScrollRestartsWithFirstVisibleImages() async throws {
    let api = APIService.isolatedTestingInstance()
    api.baseURLForTesting = "https://home-images.invalid"
    let navigation = ImageNavigationCoordinator(apiService: api)
    navigation.setStackForeground(true)
    defer { navigation.retire() }
    let cache = KingfisherManager.shared.cache
    for continuing in [false, true] {
      let processor: any ImageProcessor = continuing
        ? DownsamplingImageProcessor(size: ContinueWatchingCard.stillSize)
        : MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
      let model = HomeServerFixture()
      var items: [String: [MediaServerPlayItem]] = [:]
      var images: [String: [UIImage]] = [:]
      var keys: [String] = []
      defer {
        for key in keys { cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false) }
      }
      for server in ["A", "B"] {
        for i in 0..<18 {
          // 两台服务器的条目编号可以重叠，只有图片地址不同。
          let item = MediaServerPlayItem(id: "\(i)", title: "\(server)-\(i)", type: "电影",
            image: "https://image.invalid/\(UUID()).jpg")
          items[server, default: []].append(item)
          let url = try XCTUnwrap(api.getMediaServerPosterImageURL(
            image: item.image, useCookies: nil,
            cardPosterPixelWidth: continuing ? nil : MediaServerPosterCard.posterPixelWidth))
          let key = api.imageSource(for: url).cacheKey
          keys.append(key)
          let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            (server == "A" ? UIColor.red : UIColor.blue).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
          }
          try await cache.store(image, forKey: key, processorIdentifier: processor.identifier, toDisk: false)
          images[server, default: []].append(image)
        }
      }
      let row = HomeServerHost(model: model, home: HomeViewModel(apiService: api), items: items, continuing: continuing)
        .frame(width: 1760)
        .environmentObject(MediaActionHandler(apiService: api))
        .environmentObject(NotificationManager(manager: api.fixtureManager))
        .environmentObject(navigation)
        .environmentObject(api)
        .environment(\.pageImageLifecycle, navigation.rootLifecycle)
      try await withWindow(row, makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
        let host = try XCTUnwrap(window as? CardFocusWindow)
        let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
        let original = try XCTUnwrap(horizontalScroll(in: host))
        let last = try XCTUnwrap(cardsInScroll(original).max { $0.frame.minX < $1.frame.minX })
        host.focus(last)
        try await wait("未滚到横排后段") {
          system.focusedItem === last && original.contentOffset.x > 2000
            && self.imageViews(in: original).contains { $0.image === images["A"]?.last }
        }
        try await wait("尾卡尚未进入可见区") {
          guard let rect = HorizontalFocusVisibility.frame(of: last, in: original) else { return false }
          return original.bounds.contains(rect) && !original.isScrollAnimating
        }
        let picker = try XCTUnwrap(headerItems(in: host).last)
        XCTAssertFalse(original.contains(picker.item))
        XCTAssertTrue(picker.item.canBecomeFocused)
        host.focus(picker.item)
        // Picker 可以重新生成内部的焦点对象，按行头实际位置判断。
        @MainActor func pickerIsFocused() -> Bool {
          guard let frame = focusFrame(in: host), let item = system.focusedItem,
            let scroll = horizontalScroll(in: host) else { return false }
          return !scroll.contains(item) && picker.frame.intersects(frame)
        }
        try await wait("选择器 \(picker.frame)，实际焦点 \(String(describing: focusFrame(in: host)))") {
          pickerIsFocused()
        }
        for server in ["B", "A"] {
          model.server = server
          let expected = try XCTUnwrap(images[server])
          @MainActor func state() -> String {
            guard let scroll = horizontalScroll(in: host) else { return "没有横排" }
            let sources = imageViews(in: scroll).compactMap { view in
              expected.firstIndex { $0 === view.image }
            }
            return "\(continuing ? "继续观看" : "最近添加") \(server)，偏移 \(scroll.contentOffset.x)，已显示 \(sources.sorted())"
          }
          try await wait(state()) {
            guard let scroll = self.horizontalScroll(in: host),
              abs(scroll.contentOffset.x + scroll.adjustedContentInset.left) < 1 else { return false }
            let visible = self.imageViews(in: scroll).filter {
              let rect = $0.convert($0.bounds, to: scroll)
              return scroll.bounds.contains(CGPoint(x: rect.midX, y: rect.midY))
            }.sorted { $0.convert($0.bounds, to: scroll).minX < $1.convert($1.bounds, to: scroll).minX }
            return visible.count >= (continuing ? 4 : 6)
              && zip(visible, expected).allSatisfy { $0.image === $1 && $0.lastInstallFadeDuration == 0 }
          }
          XCTAssertTrue(pickerIsFocused(), "服务器变更后焦点离开选择器 \(String(describing: focusFrame(in: host)))")
        }
      }
    }
  }

  func testHomeHasFocusTargetsPastViewportBeforeScrollingCatchesUp() async throws {
    let libraries = try gridLibraries(count: 12)
    let model = HomeShelfFixture()
    let host = HomeShelfHost(libraries: libraries, model: model)
    try await withWindow(host) { window in
      try await wait { model.actual == .continueWatching }
      let rows = libraries.map { HomeRow.library($0.id) }
      // 首屏只有继续观看和最近添加，预读成功的前两库都应该已经能接焦点。
      try await wait("屏外已就绪的库没有进入焦点树") {
        model.mounted.contains(rows[0]) && model.mounted.contains(rows[1])
      }
      XCTAssertFalse(model.active.contains(rows[1]), "预挂载不应把远处的图片和显示请求一起启动")
      XCTAssertFalse(model.mounted.contains(rows[9]), "不能一次挂满全部库")
      for row in [HomeRow.latest, .libraryCard(libraries[0].id), .libraryCard(libraries[3].id)] + Array(rows.prefix(5)) {
        guard model.mounted.contains(row) else {
          XCTFail("快速向下经过 \(String(describing: model.actual)) 时，下一行尚未挂载")
          return
        }
        model.request = row
        try await wait { model.actual == row }
        XCTAssertNotNil(UIFocusSystem.focusSystem(for: window)?.focusedItem)
      }
      try await assertVisible(in: window)
      try await wait { model.active.contains(rows[4]) && model.active.contains(rows[3]) && !model.active.contains(rows[0]) }
      XCTAssertTrue(model.mounted.contains(rows[3]))
      XCTAssertTrue(model.mounted.contains(rows[5]))
      XCTAssertFalse(model.mounted.contains(rows[10]))
      for row in rows.prefix(4).reversed() {
        XCTAssertTrue(model.mounted.contains(row))
        model.request = row
        try await wait { model.actual == row }
      }
      try await assertVisible(in: window)
      try await wait { model.active.contains(rows[0]) && !model.active.contains(rows[4]) }
    }
  }

  func testHomeGridStaysBetweenLatestAndShelvesAfterScrollingToBottom() async throws {
    let libraries = try gridLibraries(count: 4)
    let model = HomeShelfFixture()
    try await withWindow(HomeShelfHost(libraries: libraries, model: model)) { window in
      let first = HomeRow.libraryCard(libraries[0].id)
      let second = HomeRow.libraryCard(libraries[3].id)
      try await wait { model.actual == .continueWatching }
      for library in libraries {
        let row = HomeRow.library(library.id)
        try await wait { model.mounted.contains(row) }
        model.request = row
        try await wait { model.actual == row }
      }
      try await assertVisible(in: window)
      try await wait { !model.active.contains(.library(libraries[0].id)) }
      XCTAssertFalse(model.active.contains(first) || model.active.contains(second), "屏外大卡片不应继续请求封面")
      guard model.mounted.contains(first), model.mounted.contains(second) else {
        return XCTFail("到列表底部后，两排大卡片必须仍在焦点树内，才能从海报区直接上移")
      }
      for row in [HomeRow.library(libraries[2].id), .library(libraries[1].id), .library(libraries[0].id),
        second, first, .latest, first, second] {
        try await wait { model.mounted.contains(row) }
        model.request = row
        try await wait { model.actual == row }
        if row == first || row == second {
          try await wait("大卡片 \(row) 未居中，实际焦点框 \(String(describing: self.focusFrame(in: window)))") {
            guard let frame = self.focusFrame(in: window) else { return false }
            return abs(frame.midY - window.bounds.midY) < 1
          }
        }
      }
    }
  }

  func testHomeWithoutSummaryRowsReturnsToLibraryTitleFromShelves() async throws {
    let libraries = try gridLibraries(count: 4)
    let first = HomeRow.libraryCard(libraries[0].id)
    let second = HomeRow.libraryCard(libraries[3].id)
    let shelf = HomeRow.library(libraries[0].id)
    for margin: CGFloat in [0, 157] {
      let model = HomeShelfFixture()
      let host = HomeShelfHost(libraries: libraries, model: model, showsSummaryRows: false)
        .contentMargins(.top, margin, for: .scrollContent)
      try await withWindow(host) { window in
        try await wait { model.actual == first && !model.scrolling && model.y <= -margin }
        let top = model.y
        let initial = try XCTUnwrap(focusFrame(in: window))
        for row in [second, shelf, second] {
          try await wait { model.mounted.contains(row) }
          let before = model.y
          model.request = row
          try await wait { model.actual == row && !model.scrolling && abs(model.y - before) > 1 }
          XCTAssertGreaterThan(model.y, top + 1)
          XCTAssertTrue(window.bounds.contains(try XCTUnwrap(focusFrame(in: window))))
        }
        model.request = first
        try await wait("顶部留白 \(margin)，回顶偏移 \(model.y)，标题完整时 \(top)") {
          model.actual == first && !model.scrolling && abs(model.y - top) < 1
        }
        // 等过补滚动画，避免只抓到焦点经过页顶的一帧。
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(model.y, top, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(focusFrame(in: window)).minY, initial.minY, accuracy: 1)
      }
    }
  }

  func testSystemHomeScrollMatchesUnmodifiedScrollView() async throws {
    let libraries = try gridLibraries(count: 9)
    @MainActor func secondRowOffset(mode: HomeScrollMode?) async throws -> CGFloat {
      let model = LibraryGridFixture()
      model.height = 840
      var offset: CGFloat?
      try await withWindow(LibraryGridHost(libraries: libraries, model: model, mode: mode)) { window in
        try await wait { model.actual == "1" && model.mounted.contains("4") }
        model.request = "4"
        try await wait { model.actual == "4" }
        // 系统可为完整可见的第二排留出余量。等过补滚动画，比较最终落点。
        try await Task.sleep(for: .milliseconds(450))
        try await wait { !model.scrolling }
        try await assertVisible(in: window)
        let y = model.y
        offset = y
        model.request = "7"
        try await wait { model.actual == "7" && model.y > y + 1 && !model.scrolling }
        try await assertVisible(in: window)
      }
      return try XCTUnwrap(offset)
    }

    let baseline = try await secondRowOffset(mode: nil)
    let native = try await secondRowOffset(mode: .system)
    XCTAssertEqual(native, baseline, accuracy: 1)
  }

  func testSystemHomeScrollReturnsToTopIncludingFirstRowHeader() async throws {
    let libraries = try gridLibraries(count: 9)
    let model = LibraryGridFixture()
    model.height = 1080
    let host = LibraryGridHost(
      libraries: libraries, model: model, mode: .system, firstRow: .libraryCard(libraries[0].id), headerHeight: 140
    )
    .contentMargins(.top, 157, for: .scrollContent)
    try await withWindow(host) { _ in
      try await wait { model.actual == "1" && !model.scrolling && model.y < 0 }
      let top = model.y
      model.request = "4"
      try await wait { model.actual == "4" && !model.scrolling && model.y > top + 1 }
      model.request = "1"
      try await wait("回到首行要露出完整标题，实际偏移 \(model.y)，页顶 \(top)") {
        model.actual == "1" && !model.scrolling && abs(model.y - top) < 1
      }
    }
  }

  func testGridKeepsCenterWhenMovingAcrossTheNewRow() async throws {
    let libraries = try gridLibraries(count: 9)
    let card = MediaLibraryCard.size.height
    for height in [card + 20, 840] {
      let model = LibraryGridFixture()
      model.height = height
      try await withWindow(LibraryGridHost(libraries: libraries, model: model)) { window in
        try await wait { model.actual == "1" }
        let center = card * 1.5 + DetailExpansionGridLayout.columnSpacing - height / 2
        @MainActor func check(_ id: String) async throws {
          try await wait("窗口高 \(height)，卡 \(id)，实际位置 \(model.y)，期望 \(center)") {
            model.actual == id && !model.scrolling && abs(model.y - center) < 1
          }
          let frame = try XCTUnwrap(focusFrame(in: window))
          XCTAssertEqual(frame.midY, window.bounds.midY, accuracy: 1)
        }
        model.request = "4"
        try await check("4")
        model.request = "1"
        try await wait { model.actual == "1" && !model.scrolling && model.y < 1 }
        model.request = "4"
        try await wait { model.actual == "4" }
        model.request = "5"
        try await check("5")
        model.request = "6"
        try await check("6")

        // 向下滚动尚未结束就反向回到中排，随即横移。旧动画的结束不能取消新目标。
        model.request = "7"
        try await wait { model.actual == "7" && model.y > center + 2 }
        model.request = "4"
        try await wait { model.actual == "4" }
        model.request = "5"
        try await check("5")
      }
    }
  }

  func testLibraryGridKeepsPreviousLineAvailableWhenLastLineComesIntoView() async throws {
    let libraries = try gridLibraries(count: 4)
    let model = LibraryGridFixture()
    try await withWindow(LibraryGridHost(libraries: libraries, model: model)) { window in
      try await wait { model.mounted.contains("4") }
      for _ in 0..<4 {
        model.request = "4"
        try await wait { model.actual == "4" && model.y > MediaLibraryCard.size.height }
        try await assertVisible(in: window)
        XCTAssertEqual(model.mounted, ["1", "2", "3", "4"], "末排只有一张时，上面一排仍能接住快速上移")
        model.request = "1"
        try await wait("反向上移后焦点 \(model.actual ?? "-")，y=\(model.y)，滚动中 \(model.scrolling)") {
          model.actual == "1" && model.y < 1
        }
        try await assertVisible(in: window)
      }
    }
  }

  func testPosterGridOnlyRedirectsFromCardsAboveTheGapInTheLastRow() {
    func redirected(_ itemCount: Int) -> [Int] {
      (0..<itemCount).filter {
        GridLastRowRedirector.isAboveGap(index: $0, itemCount: itemCount, columnCount: 6)
      }
    }
    XCTAssertEqual(redirected(14), [8, 9, 10, 11])
    XCTAssertEqual(redirected(7), [1, 2, 3, 4, 5])
    XCTAssertEqual(redirected(11), [5])
    // 最后一排排满，或者只有一排。
    XCTAssertEqual(redirected(12), [])
    XCTAssertEqual(redirected(4), [])
  }

  func testMediaLibraryCardCanFocusBeforeImageActivationAndRespectsRetention() async throws {
    let model = LibraryImageFixture()
    try await withWindow(LibraryImageHost(model: model)) { window in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let card = try XCTUnwrap(system.focusedItem)
      try await wait { model.active == false }
      model.nearby = true
      try await wait { model.active == true }
      model.nearby = false
      try await wait { model.observedOffscreen }
      XCTAssertEqual(model.active, true, "关闭内存优化后，滚出预载范围的图片保持激活")
      model.server = "other"
      try await wait { model.active == false }
      model.retain = false
      model.nearby = true
      try await wait { model.active == true }
      model.nearby = false
      try await wait { model.active == false }
      XCTAssertTrue(system.focusedItem === card, "图片范围变化不应移除可聚焦按钮")
    }
  }

  func testEpisodeBrowserKeepsBrowsedPageAfterFocusLeavesAndProgressChanges() async throws {
    try await withEpisodeBrowser { model, host in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
      let stride = EpisodeCardLayout.stillSize.width + EpisodeCardLayout.spacing
      @MainActor func shelf() -> UIScrollView? { self.horizontalScroll(in: host) }
      let otherRow = try XCTUnwrap(system.focusedItem)
      // 用户还没进过本行，新的续播位置可以替换旧提示。
      for episode in [5, 13] {
        model.hint = EpisodeRowHint(season: 1, episodeNumber: episode)
        try await wait("第 \(episode) 集没有定位，x=\(shelf()?.contentOffset.x ?? -1)") {
          guard let scroll = shelf() else { return false }
          return abs(scroll.contentOffset.x - CGFloat(episode - 1) * stride) < 1
        }
      }
      try await visitEpisode(15, model: model, host: host)
      let scroll = try XCTUnwrap(shelf())
      let before = scroll.contentOffset.x

      // 焦点先离开第 15 集，再收到同页、跨页、跨季的进度。
      for hint in [
        EpisodeRowHint(season: 1, episodeNumber: 5),
        EpisodeRowHint(season: 1, episodeNumber: 56),
        EpisodeRowHint(season: 2, episodeNumber: 7),
      ] {
        model.hint = hint
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(system.focusedItem === otherRow)
        XCTAssertEqual(model.season, 1)
        XCTAssertTrue(shelf() === scroll, "提示不能换掉正在浏览的页")
        XCTAssertEqual(shelf()?.contentOffset.x ?? -1, before, accuracy: 1)
      }

      // 自定义组有独立的集序。切回默认顺序时按最新提示进入第二季第 7 集。
      model.groups.selectedGroupId = "alternate"
      try await wait { model.season == nil && shelf() != nil && shelf() !== scroll }
      model.groups.selectedGroupId = ""
      try await wait { model.season == 2 && abs((shelf()?.contentOffset.x ?? -1) - 6 * stride) < 1 }

      // 已经停在续播集上时，聚焦它也算浏览。只有重新进入详情才采用下一条提示。
      try await visitEpisode(7, model: model, host: host)
      model.hint = EpisodeRowHint(season: 1, episodeNumber: 9)
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(model.season, 2)
      model.pageID += 1
      try await wait { model.season == 1 && abs((shelf()?.contentOffset.x ?? -1) - 8 * stride) < 1 }
    }
  }

  func testEpisodeBrowserKeepsBrowsedSeasonWhenEarlierSeasonArrives() async throws {
    try await withEpisodeBrowser(partial: true) { model, host in
      try await visitEpisode(1, model: model, host: host)
      // 最初只有第二季。进度查询补齐第一季时，还没有返回具体的续播集。
      model.seasons = model.groups.mediaInfo.season_info ?? []
      try await Task.sleep(for: .milliseconds(200))
      XCTAssertEqual(model.season, 2, "补齐季目录不能跳回第一季")
      model.pageID += 1
      try await wait { model.season == 1 }
    }
  }

  func testEpisodeBrowserUsesResumePageWithinNavigationSeason() async throws {
    try await withEpisodeBrowser(episodeCount: 40, initialSeason: 2) { model, host in
      model.hint = EpisodeRowHint(season: 2, episodeNumber: 30)
      let stride = EpisodeCardLayout.stillSize.width + EpisodeCardLayout.spacing
      try await wait("已指定第 2 季，仍应在 21–40 集这一页定位到第 30 集") {
        abs((self.horizontalScroll(in: host)?.contentOffset.x ?? -1) - 9 * stride) < 1
      }
      XCTAssertEqual(model.season, 2)
    }
  }

  func testExpandingMergedTailUsesBrowsedEpisodeAcrossGridBoundary() async throws {
    try await withEpisodeBrowser(episodeCount: 105) { model, host in
      model.hint = EpisodeRowHint(season: 1, episodeNumber: 99)
      let stride = EpisodeCardLayout.stillSize.width + EpisodeCardLayout.spacing
      try await wait {
        abs((self.horizontalScroll(in: host)?.contentOffset.x ?? -1) - 18 * stride) < 1
      }
      // 81–105 集这一页的第 23 张卡片是第 103 集，和续播位置分属展开网格的两页。
      try await visitEpisode(23, model: model, host: host)
      let expand = try XCTUnwrap(headerItems(in: host).last?.item)
      model.press = nil
      host.focus(expand)
      try await wait { model.press != nil }
      try XCTUnwrap(model.press)()
      let offset = try XCTUnwrap(model.expanded?.initialEpisodeOffset)
      XCTAssertEqual(offset, 102)
      XCTAssertEqual(DetailPageRanges.current(count: 105, size: 100, offset: offset), 100..<105)
    }
  }

  /// 七季加集数范围和展开，一行放得下，不改成下拉菜单。
  func testSevenSeasonsStayAsChipsNextToThePagePickerAndExpandButton() async throws {
    try await withEpisodeBrowser(seasonCount: 7) { model, host in
      let header = try self.headerItems(in: host).map(\.frame)
      XCTAssertEqual(header.count, 9, "\(header)")
      XCTAssertGreaterThanOrEqual(try XCTUnwrap(header.first).minX, 80)
      XCTAssertLessThanOrEqual(try XCTUnwrap(header.last).maxX, host.bounds.width - 80)
      for (left, right) in zip(header, header.dropFirst()) { XCTAssertGreaterThan(right.minX, left.maxX) }
    }
  }

  /// 横排上方的按钮位置，从左到右。
  private func headerItems(in window: CardFocusWindow) throws -> [(item: any UIFocusItem, frame: CGRect)] {
    typealias Item = (item: any UIFocusItem, frame: CGRect)
    @MainActor func leaves(_ container: any UIFocusItemContainer) -> [Item] {
      container.focusItems(in: container.coordinateSpace.bounds).flatMap { item -> [Item] in
        // 菜单按钮本身可聚焦，内部承载标题的视图不能接收焦点。
        let children = item.canBecomeFocused ? [] : item.focusItemContainer.map(leaves) ?? []
        return children.isEmpty ? [(item, container.coordinateSpace.convert(item.frame, to: window))] : children
      }
    }
    let items = leaves(try XCTUnwrap(window.rootViewController?.view.focusItemContainer))
    // 最右边那个按钮所在的一排，不含单集卡片和上方的「演员」。
    let row = try XCTUnwrap(items.map(\.frame).filter { $0.height < 100 && $0.maxX <= window.bounds.width }.max { $0.maxX < $1.maxX })
    return items.filter { abs($0.frame.midY - row.midY) < 5 }.sorted { $0.frame.minX < $1.frame.minX }
  }

  private func withEpisodeBrowser(
    partial: Bool = false, seasonCount: Int = 2, episodeCount: Int = 80, initialSeason: Int? = nil,
    run: (EpisodeBrowseFixture, CardFocusWindow) async throws -> Void
  ) async throws {
    let api = APIService.isolatedTestingInstance {
      APIService.testingManager(configuration: $0, type: EpisodeFocusService.self).current
    }
    try XCTUnwrap(api as? EpisodeFocusService).episodeCount = episodeCount
    let rows = (1...seasonCount).map { #"{"season_number":\#($0),"episode_count":\#(episodeCount)}"# }
    let seasons = try JSONDecoder().decode(
      [TmdbSeason].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
    let media = MediaInfo(tmdb_id: 123, title: "剧集定位", type: "电视剧", season_info: seasons)
    let groups = SubscribeSeasonViewModel(mediaInfo: media, apiService: api)
    let model = EpisodeBrowseFixture(groups: groups, seasons: seasons, partial: partial)
    defer { model.press = nil }
    let content = EpisodeBrowseHost(model: model, initialSeason: initialSeason)
      .environmentObject(NotificationManager(manager: api.fixtureManager))
      .environmentObject(api)
    try await withWindow(content, makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
      let host = try XCTUnwrap(window as? CardFocusWindow)
      try await wait {
        model.outside && model.season == (initialSeason ?? (partial ? 2 : 1)) && self.horizontalScroll(in: host) != nil
      }
      try await run(model, host)
    }
  }

  private func visitEpisode(_ number: Int, model: EpisodeBrowseFixture, host: CardFocusWindow) async throws {
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
    let otherRow = try XCTUnwrap(system.focusedItem)
    let stride = EpisodeCardLayout.stillSize.width + EpisodeCardLayout.spacing
    let scroll = try XCTUnwrap(horizontalScroll(in: host))
    let x = 81 + CGFloat(number - 1) * stride
    let card = try XCTUnwrap(cardsInScroll(scroll).first {
      guard let frame = HorizontalFocusVisibility.frame(of: $0, in: scroll) else { return false }
      return abs(frame.minX - x) < 1 && abs(frame.width - EpisodeCardLayout.stillSize.width) < 1
    })
    host.target = card
    system.requestFocusUpdate(to: host)
    system.updateFocusIfNeeded()
    try await wait { system.focusedItem === card && !model.outside }
    host.target = otherRow
    system.requestFocusUpdate(to: host)
    system.updateFocusIfNeeded()
    try await wait { model.outside && system.focusedItem === otherRow }
    host.target = nil
  }

  func testEpisodeWindowLandsOnResumeTargetWithinSecondPageAndKeepsBothNeighbors() async throws {
    let model = DetailShelfFixture(end: 100)
    let width = EpisodeCardLayout.stillSize.width
    try await withWindow(EpisodeResumeHost(model: model)) { window in
      model.request = -1
      try await wait { model.actual == -1 && model.mounted[50] == 0 }
      XCTAssertNil(model.mounted[82], "远处的单集不应全部挂载")
      model.resume = 82
      try await wait("续播偏移 \(model.offset)，焦点 \(String(describing: model.actual))，已挂载 \(model.mounted.keys.sorted())") {
        abs(model.offset - 32 * (width + EpisodeCardLayout.spacing)) < 1
      }
      XCTAssertEqual(model.anchor, "1-82")
      XCTAssertEqual(model.mounted[81], 31)
      XCTAssertEqual(model.mounted[83], 33)
      XCTAssertNil(model.mounted[50])
      XCTAssertEqual(model.actual, -1, "续播滚动不应抢走行头焦点")
      _ = try XCTUnwrap(model.mounted[82])
      for id in [82, 83, 82, 81] {
        model.request = id
        try await wait { model.actual == id }
        try await assertVisible(in: window)
        XCTAssertNotNil(model.mounted[id + 1])
        XCTAssertNotNil(model.mounted[id - 1])
      }
      model.resume = 55
      try await wait { model.anchor == "1-81" }
      model.request = -1
      try await wait { model.actual == -1 }
      try await Task.sleep(for: .milliseconds(150))
      XCTAssertNil(model.mounted[55], "用户已经选集，迟到的观看进度不能把横排拉回去")
      XCTAssertEqual(model.anchor, "1-81")
    }
  }

  func testReviewWindowStaysOnLastCardWhenAnotherPageArrives() async throws {
    let model = DetailShelfFixture(end: 60)
    let width = DoubanDiscussionCard.cardWidth
    try await withWindow(DetailShelfHost(model: model, width: width)) { window in
      for id in 50..<60 {
        try await wait("移动前应已挂载 \(id)") { model.mounted[id] != nil }
        model.request = id
        try await wait { model.actual == id }
      }
      try await assertVisible(in: window)
      model.end = 150
      try await wait { model.mounted[60] == 10 }
      XCTAssertEqual(model.actual, 59)
      XCTAssertNil(model.mounted[149])
      for id in [60, 59] {
        model.request = id
        try await wait { model.actual == id }
        try await assertVisible(in: window)
      }
    }
  }

  func testHorizontalScrollFinishesBeforeRevealingARepositionedCard() async throws {
    let model = ShelfMotionFixture()
    try await withWindow(ShelfMotionHost(model: model)) { window in
      try await wait { model.focused }
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let item = try XCTUnwrap(system.focusedItem)
      model.start = true
      try await wait { model.x > 100 && model.x < 550 }
      // 同一张卡的位置在滚动中变化，允许原动画先到 600，再把焦点卡带回可见范围。
      model.leading = 40
      try await wait("只滚到了 \(model.farthest)") { model.farthest >= 599 }
      try await wait("焦点卡未回到横排内，位置 \(model.x)") { model.x <= 41 }
      XCTAssertTrue(system.focusedItem === item)
    }
  }

  func testDetailSeasonEntryMovesFromHeaderToFirstCardAndKeepsHorizontalMovesAtTop() async throws {
    try await withSeasonEntry { model, window in
      model.request = .play
      try await wait { model.actual == .play }
      try await Task.sleep(for: .milliseconds(450))
      XCTAssertEqual(model.y, 0, accuracy: 1)
      model.request = .subscribe
      try await wait { model.actual == .subscribe }
      model.enter = true
      try await wait("分季订阅应落在实际季卡上，当前焦点 \(String(describing: model.actual)) y=\(model.y)") {
        guard let frame = self.focusFrame(in: window) else { return false }
        return model.actual == .seasons && frame.midX < window.bounds.midX && frame.width > 180
          && frame.minY >= 0 && frame.maxY <= window.bounds.maxY && model.y > 0
      }
      XCTAssertFalse(model.enter)
    }
  }

  func testDetailSeasonEntryFinishesWithoutHeaderFocusCallback() async throws {
    try await withSeasonEntry { model, window in
      model.request = .play
      try await wait { model.actual == .play }
      model.enter = true
      try await wait { model.actual == .seasons }
      XCTAssertFalse(model.enter, "分季区获焦时应自行结束交接，不能等下一帧才停止请求")
      let card = try XCTUnwrap(UIFocusSystem.focusSystem(for: window)?.focusedItem)
      try await Task.sleep(for: .milliseconds(150))
      XCTAssertTrue(UIFocusSystem.focusSystem(for: window)?.focusedItem === card)
    }
  }

  func testDetailReturnsToHeroAfterSeasonSheetAndRapidPageReversals() async throws {
    try await withSeasonEntry { model, window in
      model.enter = true
      try await wait("进入第二页，\(model.scrollTrace)") {
        model.actual == .seasons && !model.moving && abs(model.y - 790) <= 1
      }
      model.sheet = true
      try await wait { sheetOwnsFocus(in: window) }
      XCTAssertFalse(model.seasons.isSeasonSubscribed(1))
      model.seasons.seasonSubscriptions[1] = SeasonSubscriptionSummary(id: 1, season: 1, episodeGroup: nil)
      model.seasons.subscribedSeasons.insert(1)
      XCTAssertTrue(model.seasons.isSeasonSubscribed(1))
      model.sheet = false
      try await wait { window.rootViewController?.presentedViewController == nil && model.actual == .seasons }
      model.request = .play
      try await wait("关面板后返回头部，\(model.scrollTrace)") {
        model.actual == .play && !model.moving && abs(model.y) <= 1
      }
      model.enter = true
      try await wait { model.actual == .seasons && model.y > 1 && model.y < 789 }
      model.request = .subscribe
      try await wait("翻页中途反向后头部应置顶，\(model.scrollTrace)") {
        model.actual == .subscribe && !model.moving && abs(model.y) <= 1
      }
      try await Task.sleep(for: .milliseconds(550))
      XCTAssertEqual(model.y, 0, accuracy: 1)
    }
  }

  func testDetailCentersNonFirstRowWhenEnteringFromHero() async throws {
    try await withSeasonEntry { model, window in
      // 首行插入期间占有布局但暂时不可聚焦，从 Hero 直接进入下一行。
      model.disablesFirstRow = true
      model.request = .credits
      try await wait { model.actual == .credits && model.y > 0 }
      try await assertDetailRowCentered(model, in: window)
    }
  }

  func testDetailCentersNextRowDuringPageTransition() async throws {
    try await withSeasonEntry { model, window in
      model.enter = true
      try await wait { model.actual == .seasons && model.y > 1 && model.y < 789 }
      model.request = .credits
      try await wait { model.actual == .credits }
      try await assertDetailRowCentered(model, in: window)
    }
  }

  private func assertDetailRowCentered(
    _ model: SeasonEntryFixture, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    // 页内标题和留白的动画独立于滚动，不能在两段动画中途取样。
    try await Task.sleep(for: .milliseconds(550))
    try await wait("等待翻页停稳，\(model.scrollTrace)", file: file, line: line) { !model.moving }
    let frame = try XCTUnwrap(focusFrame(in: window), file: file, line: line)
    XCTAssertEqual(model.actual, .credits, file: file, line: line)
    XCTAssertEqual(frame.midY, window.bounds.midY, accuracy: 1,
      "偏移 \(model.y)，\(model.scrollTrace)", file: file, line: line)
  }

  func testDetailRapidMovesKeepTheLatestRowWithinTheContentPage() async throws {
    try await withSeasonEntry { model, window in
      model.enter = true
      try await wait { model.actual == .seasons && !model.moving && abs(model.y - 790) <= 1 }
      model.request = .credits
      try await wait { model.actual == .credits && model.y > 800 }
      model.enter = true
      try await wait("回到分季应该带回页顶，\(model.scrollTrace)") {
        model.actual == .seasons && !model.moving && abs(model.y - 790) <= 1
      }
      model.request = nil
      await nextMainTurn()
      model.request = .credits
      try await wait("下行应居中，\(model.scrollTrace)") {
        guard let frame = focusFrame(in: window) else { return false }
        return model.actual == .credits && !model.moving && abs(frame.midY - window.bounds.midY) <= 1
      }
    }
  }

  func testDetailSeasonEntryDefersWhileContentIsDisabled() async throws {
    try await withSeasonEntry { model, _ in
      model.entryLoading = true
      model.enter = true
      // 页面加载期第二页尚不可聚焦。等待时间超过就绪后的整个重试窗口。
      try await Task.sleep(for: .milliseconds(1250))
      XCTAssertTrue(model.enter)
      XCTAssertEqual(model.actual, .subscribe)
      model.entryLoading = false
      try await wait { model.actual == .seasons && !model.enter }
    }
  }

  func testDetailSeasonEntryWaitsForDataAndCancelsWhenUserMovesRight() async throws {
    try await withSeasonEntry { model, _ in
      model.seasons.isLoading = true
      model.enter = true
      try await Task.sleep(for: .milliseconds(120))
      XCTAssertEqual(model.actual, .subscribe)
      model.request = .play
      try await wait { model.actual == .play && !model.enter }
      model.seasons.isLoading = false
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(model.actual, .play)
      XCTAssertEqual(model.y, 0, accuracy: 1)
      model.request = .subscribe
      try await wait { model.actual == .subscribe }
      model.seasons.isLoading = true
      model.enter = true
      try await Task.sleep(for: .milliseconds(120))
      model.seasons.isLoading = false
      try await wait { model.actual == .seasons && !model.enter }
    }
  }

  func testDetailSeasonEntryReachesRetryInsteadOfAnUnrelatedRow() async throws {
    try await withSeasonEntry { model, window in
      model.seasons.seasonLoadError = "加载失败"
      model.enter = true
      try await wait { model.actual == .seasons && !model.enter }
      let frame = try XCTUnwrap(self.focusFrame(in: window))
      XCTAssertLessThan(frame.height, 180)
    }
  }

  func testSeasonGridBottomRedirectReachesUnknownSeasonSeparatelyFromSpecials() async throws {
    let api = APIService.isolatedTestingInstance()
    let seasons = try JSONDecoder().decode([TmdbSeason].self,
      from: Data(#"[{"season_number":1},{"season_number":0},{}]"#.utf8))
    let model = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(title: "分季网格", type: "电视剧", season_info: seasons), apiService: api)
    let navigation = ImageNavigationCoordinator(apiService: api)
    let content = SubscribeSeasonContentView(
      viewModel: model, layout: .grid(navigation.rootLifecycle), loadsImages: false, allowsEpisodeGroupRequests: false)
      .environmentObject(navigation)
      .environmentObject(NotificationManager(manager: api.fixtureManager))
      .environmentObject(api)
    try await withWindow(content, makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
      let host = try XCTUnwrap(window as? CardFocusWindow)
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
      let scroll = try XCTUnwrap(horizontalScroll(in: window, minWidth: 0))
      let items = cardsInScroll(scroll).filter(\.canBecomeFocused)
      let cards = items.filter { $0.frame.height > 200 }.sorted { $0.frame.midX < $1.frame.midX }
      XCTAssertEqual(cards.count, 3, "\(items.map(\.frame))")
      guard cards.count == 3 else { return }
      let bottom = try XCTUnwrap(items.last { $0.frame.height == 1 })
      for (target, expected) in [(cards[0], cards[0]), (cards[1], cards[1]), (bottom, cards[2])] {
        host.target = target
        system.requestFocusUpdate(to: host)
        system.updateFocusIfNeeded()
        host.target = nil
        try await wait("焦点应落在 \(expected.frame)") { system.focusedItem === expected }
      }
    }
  }

  func testSeasonShelfRetriesAnInterruptedFocusWriteUnderModal() async throws {
    try await withSeasonEntry { model, window in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let root = try XCTUnwrap(window.rootViewController)
      // 模拟就绪检查刚刚通过、焦点请求提交时已被模态盖住。只让第一次写入赶上遮挡。
      model.request = .play
      try await wait { model.actual == .play }
      model.keepsShelfEnabled = true
      let modal = UIHostingController(rootView: Button("遮挡") {})
      modal.modalPresentationStyle = .overFullScreen
      root.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }
      model.enter = true
      try await wait { presentationProbe(in: root)?.isCheckingPresentation == true }
      let action = try XCTUnwrap(presentationProbe(in: root))
      let send = try XCTUnwrap(action.action)
      send()
      await nextMainTurn()
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertTrue(sheetOwnsFocus(in: window))
      XCTAssertTrue(model.enter)
      modal.dismiss(animated: false)
      try await wait("分季交接未结束") { !model.enter }
      XCTAssertEqual(model.actual, .seasons, "解除遮挡后应重新进入季卡，\(model.scrollTrace)")
      guard model.actual == .seasons else { return }
      let landed = try XCTUnwrap(system.focusedItem)
      try await wait { !model.moving && abs(model.y - 790) <= 1 }
      XCTAssertTrue(system.focusedItem === landed)
    }
  }

  func testDetailCancelsPendingSeasonEntryUnderModalAndAllowsAnotherPress() async throws {
    let api = APIService.isolatedTestingInstance {
      $0.protocolClasses = [FocusDetailURLProtocol.self]
      return APIService.testingManager(configuration: $0).current
    }
    api.replaceSessionForTesting(baseURL: "https://focus-detail.invalid", token: "test",
      currentUser: Token(access_token: "test", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: [UserPermissionKey.subscribe.rawValue: true], user_id: 302, user_name: "test", avatar: nil))
    let seasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(#"[{"season_number":1}]"#.utf8))
    let media = MediaInfo(title: "详情分季交接", type: "电视剧", season_info: seasons)
    let task = MediaPreloadTask(partialMedia: media, apiService: api)
    task.fullDetail = media
    task.isDetailReady = true
    let shelf = SubscribeSeasonViewModel(mediaInfo: media, apiService: api)
    XCTAssertTrue(shelf.isAwaitingSeasonData)
    task.seasonViewModel = shelf
    let navigation = ImageNavigationCoordinator(apiService: api)
    var changes: [Bool] = []
    var press: (() -> Void)?
    var detail = MediaDetailView(apiService: api, detail: media, preloadTask: task,
      isContentReady: .constant(true), routeID: UUID(), pageMediaID: media.id, imageLifecycle: navigation.rootLifecycle)
    detail.seasonFocusChangedForTesting = { changes.append($0) }
    let content = detail
      .buttonStyle(FocusedButtonTrigger { press = $0 })
      .environmentObject(navigation)
      .environmentObject(NotificationManager(manager: api.fixtureManager))
      .environmentObject(MediaActionHandler(apiService: api))
      .environmentObject(api)
    try await withWindow(content) { window in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let root = try XCTUnwrap(window.rootViewController)
      try await wait { press != nil }
      let hero = try XCTUnwrap(system.focusedItem)
      try XCTUnwrap(press)()
      try await wait("分季加载中应保留请求 \(changes)") { changes == [true] }
      let modal = UIHostingController(rootView: Button("遮挡") {})
      modal.modalPresentationStyle = .overFullScreen
      root.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }
      try await wait("离开订阅按钮应取消请求 \(changes)") { changes == [true, false] }
      await shelf.loadData()
      XCTAssertFalse(shelf.isAwaitingSeasonData)
      task.isSeasonDataLoaded = true
      await nextMainTurn()
      XCTAssertTrue(sheetOwnsFocus(in: window))
      modal.dismiss(animated: false)
      try await wait { root.presentedViewController == nil && system.focusedItem === hero && press != nil }
      try await Task.sleep(for: .milliseconds(550))
      XCTAssertTrue(system.focusedItem === hero, "旧请求不应在关弹窗后抢焦")
      try XCTUnwrap(press)()
      try await wait("再次按下应进入季卡 \(changes)") {
        guard let frame = focusFrame(in: window) else { return false }
        return changes == [true, false, true, false] && system.focusedItem !== hero &&
          frame.height > 200 && window.bounds.contains(frame)
      }
    }
  }

  func testDetailCanFocusEmptySeasonStatusFromCollapsedPreview() async throws {
    try await withSeasonEntry(state: .empty) { model, window in
      try await wait { model.collapsedHeight == 0 }
      model.enter = true
      try await wait("空态未获焦，\(model.scrollTrace)，\(String(describing: self.focusFrame(in: window)))") {
        model.actual == .seasons && !model.enter && !model.moving && abs(model.y - 790) <= 1
      }
      try await Task.sleep(for: .milliseconds(550))
      XCTAssertEqual(model.actual, .seasons, "\(model.scrollTrace)")
      XCTAssertEqual(model.y, 790, accuracy: 1)
      let frame = try XCTUnwrap(focusFrame(in: window))
      XCTAssertTrue(window.bounds.contains(frame))
      model.request = .play
      try await wait { model.actual == .play && !model.moving && abs(model.y) <= 1 }
      try await Task.sleep(for: .milliseconds(550))
      XCTAssertEqual(model.actual, .play)
      XCTAssertEqual(model.y, 0, accuracy: 1)
    }
  }

  func testDetailCollapsedSeasonDoesNotRestartScrollOnRapidMoveToCredits() async throws {
    for state in [SeasonContent.empty, .loading] {
      try await withSeasonEntry(state: state) { model, window in
        try await wait { model.collapsedHeight == 0 }
        model.request = .episodes
        try await wait { model.actual == .episodes && model.y > 1 && model.y < 789 }
        model.request = .credits
        try await wait { model.actual == .credits }
        try await assertDetailRowCentered(model, in: window)
        XCTAssertGreaterThan(try XCTUnwrap(model.seasonHeights.last), 0)
        XCTAssertEqual(model.seasonHeights.count, 1, "\(state) 分季占位高度变化 \(model.seasonHeights)")
        XCTAssertTrue(model.realignments.isEmpty, "\(state) 重复定位 \(model.realignments)，\(model.scrollTrace)")
        XCTAssertEqual(model.scrollTos.filter { $0 == .row("credits") }.count,
          model.nativeCreditsTarget ? 0 : 1, "\(model.scrollTos)，\(model.scrollTrace)")
      }
    }
  }

  func testDetailPlaceholderResizingKeepsFirstRowWithoutAnotherScrollTo() async throws {
    try await withSeasonEntry(state: .empty) { model, _ in
      model.request = .episodes
      try await wait {
        model.actual == .episodes && !model.moving && abs(model.y - 790) <= 1 && !model.seasonHeights.isEmpty
      }
      let before = model.scrollTos
      let height = try XCTUnwrap(model.seasonHeights.last)
      for increase: CGFloat in [80, 40] {
        model.placeholderPadding = increase
        try await wait { model.seasonHeights.last == height + increase }
        await nextMainTurn()
        XCTAssertEqual(model.actual, .episodes)
        XCTAssertEqual(model.y, 790, accuracy: 1)
        XCTAssertEqual(model.scrollTos, before, "\(model.scrollTrace)")
      }
      XCTAssertTrue(model.realignments.isEmpty)
    }
  }

  private enum SeasonContent { case cards, empty, loading }

  private func withSeasonEntry(
    state: SeasonContent = .cards,
    _ run: (SeasonEntryFixture, UIWindow) async throws -> Void
  ) async throws {
    let api = APIService.isolatedTestingInstance()
    let seasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(
      #"[{"season_number":1,"name":"第一季"},{"season_number":2,"name":"第二季"}]"#.utf8))
    let model = SeasonEntryFixture(SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(title: "分季入口", type: "电视剧", season_info: state == .cards ? seasons : []), apiService: api))
    if state == .cards { await model.seasons.loadData() }
    if state == .empty {
      // 无媒体标识时季接口直接返回空列表，走完真实加载流程后才显示空态。
      XCTAssertNil(model.seasons.mediaInfo.identity)
      await model.seasons.loadData()
      XCTAssertFalse(model.seasons.hasSeasonLoadError)
      XCTAssertTrue(model.seasons.seasonInfos.isEmpty)
    }
    XCTAssertEqual(model.seasons.showsLoadingState, state == .loading)
    let content = SeasonEntryHost(model: model)
      .environmentObject(ImageNavigationCoordinator(apiService: api))
      .environmentObject(NotificationManager(manager: api.fixtureManager))
      .environmentObject(api)
    try await withWindow(content) { window in
      model.request = .subscribe
      try await wait("未停在分季订阅，焦点 \(String(describing: model.actual)) y=\(model.y)") {
        model.actual == .subscribe && abs(model.y) < 1
      }
      try await run(model, window)
    }
  }

  /// 续播在第四季第 17 集，横排到达末端时，首屏下移落在左侧的第 16 集。
  func testDetailShellPagesToMultiSeasonEpisodesNearResumePosition() async throws {
    try await withDetailShell(
      rows: ["episodes", "credits", "files", "similar"], push: true, makeWindow: { CardFocusWindow(windowScene: $0) }
    ) { _, row, header in
      if row == "episodes" {
        FirstEpisodeShelf(showsHeader: header)
      } else {
        DetailShellRow(name: row)
      }
    } run: { model, window in
      let host = try XCTUnwrap(window as? CardFocusWindow)
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
      try await wait { model.button == .play && self.horizontalScroll(in: host) != nil }
      let scroll = try XCTUnwrap(pageScroll(in: host))
      let shelf = try XCTUnwrap(horizontalScroll(in: host))
      let stride = EpisodeCardLayout.stillSize.width + EpisodeCardLayout.spacing
      try await wait { shelf.contentOffset.x > 14 * stride && !shelf.isScrollAnimating }
      let episode = try XCTUnwrap(cardsInScroll(shelf).first {
        guard let frame = HorizontalFocusVisibility.frame(of: $0, in: shelf) else { return false }
        return abs(frame.minX - (81 + 15 * stride)) < 1
      })
      host.target = episode
      system.requestFocusUpdate(to: host)
      system.updateFocusIfNeeded()
      host.target = nil
      try await wait { model.row == "episodes" && model.showsContentPage && system.focusedItem === episode }
      @MainActor func y() -> CGFloat { scroll.contentOffset.y + scroll.adjustedContentInset.top }
      try await wait { y() > 1 && !scroll.isDecelerating && !scroll.isScrollAnimating }
      XCTAssertEqual(y(), UIScreen.main.bounds.height * 0.94, accuracy: 1)
      XCTAssertTrue(system.focusedItem === episode)

      model.entry = DetailRowEntry(row: "credits")
      try await wait("换行后应改为居中，实际 \(model.rowCenters)") {
        guard model.row == "credits", let center = model.rowCenters["credits"] else { return false }
        return abs(center - window.bounds.midY) <= 1
      }
      model.request = .play
      try await wait { model.button == .play && !model.showsContentPage && abs(y()) <= 1 }
    }
  }

  func testDetailShellFocusesThePreferredButtonThenPagesToEachRowAndBack() async throws {
    try await withDetailShell { model, window in
      let scroll = try XCTUnwrap(pageScroll(in: window))
      @MainActor func y() -> CGFloat { scroll.contentOffset.y + scroll.adjustedContentInset.top }
      let contentTop = UIScreen.main.bounds.height * 0.94
      try await wait("首焦点应落在页面指定的按钮，实际 \(String(describing: model.button))") { model.button == .play }
      XCTAssertEqual(y(), 0, accuracy: 1)

      model.entry = DetailRowEntry(row: "first")
      try await wait("首行应连标题一起置顶，焦点 \(model.row ?? "-") y=\(y())") {
        model.row == "first" && model.showsContentPage && abs(y() - contentTop) <= 1
      }
      XCTAssertEqual(model.heroFocusCount, 1)

      model.entry = DetailRowEntry(row: "second")
      // 页内标题和留白的动画独立于滚动，不能在两段动画中途取样。
      try await Task.sleep(for: .milliseconds(550))
      try await wait("其余行应连标题一起居中，焦点 \(model.row ?? "-") \(model.rowCenters)") {
        guard model.row == "second", let center = model.rowCenters["second"] else { return false }
        return abs(center - window.bounds.midY) <= 1
      }

      model.request = .play
      try await wait("回到头部应翻回首屏并置顶，焦点 \(String(describing: model.button)) y=\(y())") {
        model.button == .play && !model.showsContentPage && abs(y()) <= 1
      }
      XCTAssertEqual(model.heroFocusCount, 2)
    }
  }

  /// 焦点停在顶部 Tab 栏时，第二页不能接焦点；停在任何一个头部按钮上都可以。
  func testDetailShellOnlyOpensRowsWhileTheHeaderHasFocus() async throws {
    try await withDetailShell { model, _ in
      try await wait { model.button == .play }
      model.focusesTab = true
      try await wait { model.button == nil && model.isTabFocused }
      model.entry = DetailRowEntry(row: "first")
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertNil(model.row)
      XCTAssertFalse(model.showsContentPage)
      XCTAssertTrue(model.isTabFocused)

      model.focusesTab = false
      model.accessoryRequest = .favorite
      try await wait { model.accessory == .favorite }
      model.entry = DetailRowEntry(row: "first")
      try await wait("焦点在辅助按钮上时应能进第二页") { model.row == "first" && model.showsContentPage }
    }
  }

  func testDetailShellReturnsAfterModalWhenAllRowsDisappear() async throws {
    try await withEmptyDetailUnderModal { model, window, modal, scroll, _ in
      try await Task.sleep(for: .milliseconds(250))
      XCTAssertTrue(sheetOwnsFocus(in: window))
      XCTAssertTrue(model.showsContentPage)
      modal.dismiss(animated: false)
      try await wait("关面板后回到首屏") {
        model.button == .play && !model.showsContentPage && abs(scroll.contentOffset.y) < 1
      }
      model.request = .search
      try await wait { model.button == .search }
      try await Task.sleep(for: .milliseconds(250))
      XCTAssertEqual(model.button, .search, "恢复完成后横移不应被拉回播放按钮")
    }
  }

  func testDetailShellKeepsReplacementRowsOnScreenWhenModalCloses() async throws {
    try await withEmptyDetailUnderModal { model, window, modal, scroll, probe in
      model.visibleRows = ["replacement", "extra", "other"]
      try await wait { model.rowCenters["replacement"] != nil && !probe.isCheckingPresentation }
      XCTAssertTrue(sheetOwnsFocus(in: window))
      modal.dismiss(animated: false)
      try await wait { model.row == "replacement" }
      // 焦点可以已经在新行上，而旧的返顶动画还在把这一行推到屏外。
      try await Task.sleep(for: .milliseconds(1400))
      XCTAssertTrue(model.showsContentPage)
      XCTAssertEqual(model.row, "replacement")
      XCTAssertEqual(scroll.contentOffset.y, window.bounds.height * 0.94, accuracy: 1)
      XCTAssertTrue(window.bounds.contains(try XCTUnwrap(focusFrame(in: window))))
    }
  }

  func testDetailShellRapidReplacementKeepsFocusVisible() async throws {
    try await withDetailShell { model, window in
      try await wait { model.button == .play }
      let probe = try XCTUnwrap(presentationProbe(in: try XCTUnwrap(window.rootViewController)))
      let scroll = try XCTUnwrap(pageScroll(in: window))
      model.entry = DetailRowEntry(row: "first")
      try await wait { model.row == "first" && scroll.contentOffset.y > window.bounds.height * 0.93 }
      model.visibleRows = []
      let deadline = ContinuousClock.now + .seconds(1)
      while !probe.isCheckingPresentation && model.showsContentPage && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
      }
      XCTAssertTrue(probe.isCheckingPresentation || !model.showsContentPage)
      model.visibleRows = ["replacement", "extra", "other"]
      try await wait { model.rowCenters["replacement"] != nil }
      try await Task.sleep(for: .milliseconds(1600))
      XCTAssertFalse(probe.isCheckingPresentation)
      XCTAssertTrue(window.bounds.contains(try XCTUnwrap(focusFrame(in: window))))
      if model.showsContentPage {
        XCTAssertNotNil(model.row)
        XCTAssertEqual(scroll.contentOffset.y, window.bounds.height * 0.94, accuracy: 1)
      } else {
        XCTAssertNotNil(model.button)
        XCTAssertEqual(scroll.contentOffset.y, 0, accuracy: 1)
      }
    }
  }

  func testDetailShellKeepsImmediateSidewaysMoveAfterLongModal() async throws {
    try await withEmptyDetailUnderModal { model, window, modal, scroll, probe in
      // 等遮挡检查降频，在播放首次获焦时立即横移，不等页顶滚动完成。
      try await Task.sleep(for: .milliseconds(1500))
      XCTAssertTrue(sheetOwnsFocus(in: window))
      model.onPlayFocus = { [weak model] in model?.request = .search }
      modal.dismiss(animated: false)
      try await wait { model.button == .search }
      try await wait { abs(scroll.contentOffset.y) < 1 && !probe.isCheckingPresentation }
      XCTAssertEqual(model.button, .search)
      XCTAssertFalse(model.showsContentPage)
    }
  }

  func testDetailShellExpiredReturnDoesNotRestartOnActivation() async throws {
    try await withEmptyDetailUnderModal { model, _, modal, _, probe in
      // 故意让首选按钮持续不可达，直到实际重试上限耗尽。
      model.disablesPlay = true
      modal.dismiss(animated: false)
      try await wait { !modal.isBeingDismissed && modal.presentingViewController == nil }
      XCTAssertTrue(probe.isCheckingPresentation)
      try await wait(timeout: .seconds(6)) { !probe.isCheckingPresentation }
      model.disablesPlay = false
      model.request = .search
      try await wait { model.button == .search }
      model.foreground = false
      try await Task.sleep(for: .milliseconds(250))
      model.foreground = true
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertEqual(model.button, .search)
      XCTAssertFalse(probe.isCheckingPresentation)
    }
  }

  private func withEmptyDetailUnderModal(
    _ run: (DetailShellFixture, UIWindow, UIViewController, UIScrollView, PresentationReadyAction.Controller)
      async throws -> Void
  ) async throws {
    try await withDetailShell { model, window in
      try await wait { model.button == .play }
      let root = try XCTUnwrap(window.rootViewController)
      let scroll = try XCTUnwrap(pageScroll(in: window))
      let probe = try XCTUnwrap(presentationProbe(in: root))
      model.entry = DetailRowEntry(row: "first")
      try await wait { model.row == "first" && scroll.contentOffset.y > window.bounds.height * 0.93 }
      let modal = UIHostingController(rootView: Button("面板") {})
      modal.modalPresentationStyle = .overFullScreen
      root.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }
      model.visibleRows = []
      try await wait { probe.isCheckingPresentation }
      try await run(model, window, modal, scroll, probe)
    }
  }

  func testDetailShellMovingToNextRowSupersedesPendingRealignment() async throws {
    try await withDetailShell { model, window in
      try await wait { model.button == .play }
      let scroll = try XCTUnwrap(pageScroll(in: window))
      model.entry = DetailRowEntry(row: "first")
      try await wait { model.row == "first" && scroll.contentOffset.y > 1 && scroll.contentOffset.y < 850 }
      model.visibleRows = ["new", "first", "second", "third", "last"]
      try await wait { model.rowCenters["new"] != nil }
      model.entry = DetailRowEntry(row: "second")
      try await wait { model.row == "second" && abs((model.rowCenters["second"] ?? -1) - window.bounds.midY) < 1 }
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertEqual(model.row, "second")
      XCTAssertEqual(try XCTUnwrap(model.rowCenters["second"]), window.bounds.midY, accuracy: 1)
    }
  }

  func testDetailPageMoveDropsOnlyDeferredAlignmentBeforeIdle() async {
    let scroll = FocusRowScroll()
    for phase in [ScrollPhase.animating, .decelerating] {
      var calls: [String] = []
      scroll.phaseChanged(phase)
      scroll.schedulePageMove(waitForIdle: true) { calls.append("insert") }
      XCTAssertTrue(scroll.isWaitingForIdle)
      scroll.prepareMove(from: "old", to: "new", position: .top(120))
      scroll.schedulePageMove(waitForIdle: false) { calls.append("user") }
      await nextMainTurn()
      XCTAssertEqual(calls, ["user"])
      XCTAssertEqual(scroll.behavior.takeOffset(viewportHeight: 540, contentHeight: 2000), 120)
      scroll.phaseChanged(.idle)
      await nextMainTurn()
      XCTAssertEqual(calls, ["user"], "停稳后不再执行旧的重排")
    }
  }

  func testDetailShellAllowsDownFromPlayEvenWhenSearchIsPreferred() async throws {
    try await withDetailShell { model, _ in
      try await wait { model.button == .play }
      model.preferred = .search
      model.request = .search
      try await wait { model.button == .search }
      model.request = .play
      try await wait { model.button == .play }
      model.entry = DetailRowEntry(row: "first")
      try await wait { model.row == "first" && model.showsContentPage }
    }
  }

  func testDetailShellKeepsHeroWhenFocusedPlaybackOptionsDisappear() async throws {
    try await withDetailShell { model, window in
      try await wait { model.button == .play }
      model.showsOptions = true
      await nextMainTurn()
      model.accessoryRequest = .playbackOptions
      try await wait { model.accessory == .playbackOptions }
      model.showsOptions = false
      try await wait { model.button != nil || model.accessory == .favorite }
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertFalse(model.showsContentPage)
      XCTAssertEqual(try XCTUnwrap(pageScroll(in: window)).contentOffset.y, 0, accuracy: 1)
    }
  }

  func testDetailShellReturningDuringRowInsertionCancelsRealignment() async throws {
    try await withDetailShell { model, window in
      try await wait { model.button == .play }
      let scroll = try XCTUnwrap(pageScroll(in: window))
      model.entry = DetailRowEntry(row: "first")
      try await wait { model.row == "first" && scroll.contentOffset.y > 1 && scroll.contentOffset.y < 850 }
      model.visibleRows = ["new", "first", "second", "third"]
      try await wait { model.rowCenters["new"] != nil }
      model.request = .search
      try await wait { model.button == .search && !model.showsContentPage && abs(scroll.contentOffset.y) < 1 }
      try await Task.sleep(for: .milliseconds(600))
      XCTAssertEqual(scroll.contentOffset.y, 0, accuracy: 1)
      XCTAssertEqual(model.button, .search)
    }
  }

  func testDetailShellReturnsToPlayOnlyForItsOwnPlayback() async throws {
    try await withDetailShell { model, _ in
      try await wait { model.button == .play }
      @MainActor func moveToSearch() async throws {
        model.request = nil
        await nextMainTurn()
        model.request = .search
        try await wait { model.button == .search }
      }

      try await moveToSearch()
      let other = PlaybackFocusTarget.detailHeader(routeID: UUID())
      model.handoff.target = other
      model.ended += 1
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertEqual(model.handoff.target, other, "别的详情页起播，不由本页处理")
      XCTAssertEqual(model.button, .search)

      model.handoff.target = .detailHeader(routeID: model.routeID)
      model.ended += 1
      try await wait("播放结束应回到「播放」") { model.handoff.target == nil && model.button == .play }

      // 焦点到位后补写要再过一帧才撤掉，等它撤掉再移走。
      try await Task.sleep(for: .milliseconds(300))
      try await moveToSearch()
      model.canReturnToPlay = false
      model.handoff.target = .detailHeader(routeID: model.routeID)
      model.ended += 1
      try await wait { model.handoff.target == nil }
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertEqual(model.button, .search, "「播放」已不在时焦点留在原处")
    }
  }

  /// 「其他信息」把焦点交给真实的演职员行：第一次落在第一位，之后回到上次停留的那位，切到职员后从头开始。
  func testOtherInfoEntersTheRealCreditsRowAtTheBrowsedPerson() async throws {
    let people = try JSONDecoder().decode([Person].self, from: JSONSerialization.data(
      withJSONObject: (1...12).map { ["id": "\($0)", "name": "人物 \($0)"] }))
    try await withDetailShell(rows: ["credits"], makeWindow: { CardFocusWindow(windowScene: $0) }) { model, _, showsHeader in
      DetailCreditsRow(
        cast: people, crew: Array(people.prefix(9)), kind: model.creditKind,
        selection: Binding(get: { model.creditKind }, set: { model.creditKind = $0 }),
        castTail: .none, showsHeader: showsHeader, loadMoreCast: { model.focusedCast = $0 }, onRetryCast: {},
        onOpen: { _ in })
    } run: { model, window in
      let host = try XCTUnwrap(window as? CardFocusWindow)
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let stride = PersonCard.imageSize.width + 40
      @MainActor func enter() { model.entry = DetailRowEntry(row: "credits") }
      @MainActor func leave() async throws {
        model.request = nil
        await nextMainTurn()
        model.request = .play
        try await wait("应回到头部") { model.button == .play && !model.showsContentPage }
        model.focusedCast = nil
      }
      try await wait { model.button == .play }

      enter()
      try await wait("第一次应落在第一位演员，实际 \(model.focusedCast ?? "-")") {
        model.focusedCast == people[0].id && model.row == "credits" && model.showsContentPage
      }
      let scroll = try XCTUnwrap(horizontalScroll(in: window))
      host.target = try XCTUnwrap(cardsInScroll(scroll).first {
        guard let frame = HorizontalFocusVisibility.frame(of: $0, in: scroll) else { return false }
        return abs(frame.midX - (81 + PersonCard.imageSize.width / 2 + 3 * stride)) < 5
      })
      system.requestFocusUpdate(to: host)
      system.updateFocusIfNeeded()
      host.target = nil
      try await wait("应移到第四位演员，实际 \(model.focusedCast ?? "-")") { model.focusedCast == people[3].id }

      try await leave()
      enter()
      try await wait("再次进入应回到第四位演员，实际 \(model.focusedCast ?? "-")") {
        model.focusedCast == people[3].id && model.showsContentPage
      }

      try await leave()
      model.creditKind = .crew
      await nextMainTurn()
      enter()
      try await wait("切到职员后应从第一位开始，焦点 \(String(describing: focusFrame(in: window)))") {
        guard let frame = focusFrame(in: window) else { return false }
        return model.row == "credits" && model.focusedCast == nil
          && abs(frame.midX - (81 + PersonCard.imageSize.width / 2)) < 5 && frame.height > 200
      }
    }
  }

  private func withDetailShell(
    _ run: (DetailShellFixture, UIWindow) async throws -> Void
  ) async throws {
    try await withDetailShell(rows: ["first", "second", "third"]) { _, name, showsHeader in
      VStack(alignment: .leading) {
        if showsHeader { Text(name) }
        DetailShellRow(name: name)
      }
    } run: { try await run($0, $1) }
  }

  private func withDetailShell<Row: View>(
    rows: [String], push: Bool = false,
    makeWindow: (UIWindowScene) -> UIWindow = { UIWindow(windowScene: $0) },
    @ViewBuilder row: @escaping (DetailShellFixture, String, Bool) -> Row,
    run: (DetailShellFixture, UIWindow) async throws -> Void
  ) async throws {
    let api = APIService.isolatedTestingInstance()
    let navigation = ImageNavigationCoordinator(apiService: api)
    // 外壳只给栈顶的页面写焦点。
    navigation.setStackForeground(true)
    let entry = try navigation.push(JSONDecoder().decode(Person.self, from: Data(#"{"id":"1"}"#.utf8)))
    let model = DetailShellFixture(routeID: entry.id)
    let content = DetailShellHost(model: model, imageLifecycle: navigation.rootLifecycle, rowNames: rows, rowContent: row)
      .environmentObject(navigation)
      .environmentObject(api)
    if push {
      try await withWindow(PushTestDetail(page: content), makeWindow: makeWindow) { try await run(model, $0) }
    } else {
      try await withWindow(content, makeWindow: makeWindow) { try await run(model, $0) }
    }
  }

  private func pageScroll(in view: UIView) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.contentSize.height > UIScreen.main.bounds.height { return scroll }
    return view.subviews.lazy.compactMap { self.pageScroll(in: $0) }.first
  }

  func testOnlyChangesAboveTheCurrentRowNeedRealignment() {
    let before = DetailContentLayout(rows: ["doubanDiscussion", "recommendations"])
    let after = DetailContentLayout(rows: ["credits"] + before.rows)
    let appended = DetailContentLayout(rows: before.rows + ["similar"])
    XCTAssertEqual(after.realignment(from: before, focusedRow: "doubanDiscussion"), .row("doubanDiscussion"))
    XCTAssertEqual(before.realignment(from: after, focusedRow: "doubanDiscussion"), .row("doubanDiscussion"))
    XCTAssertNil(appended.realignment(from: before, focusedRow: "doubanDiscussion"))
    XCTAssertNil(before.realignment(from: after, focusedRow: "credits"))
    XCTAssertNil(after.realignment(from: before, focusedRow: nil))
  }

  func testLateSeasonsMoveEpisodesEvenWhenAllRowNamesStayTheSame() {
    let rows = ["season", "episodes", "credits"]
    let loading = DetailContentLayout(rows: rows, seasonHeight: 200)
    let loaded = DetailContentLayout(rows: rows, seasonHeight: 590)
    let empty = DetailContentLayout(rows: rows, seasonHeight: 200, seasonUnavailable: true)
    let expanding = DetailContentLayout(rows: rows, seasonHeight: 100, seasonUnavailable: true)
    XCTAssertNil(empty.realignment(from: expanding, focusedRow: "episodes"))
    XCTAssertEqual(empty.realignment(from: expanding, focusedRow: "credits"), .row("credits"))
    XCTAssertEqual(loaded.realignment(from: loading, focusedRow: "episodes"), .row("episodes"))
    XCTAssertEqual(loading.realignment(from: loaded, focusedRow: "credits"), .row("credits"))
    XCTAssertNil(loaded.realignment(from: loading, focusedRow: "season"))
    XCTAssertEqual(empty.firstVisibleRow, "episodes")
    XCTAssertEqual(empty.realignment(from: loading, focusedRow: "episodes"), .row("episodes"))
    XCTAssertEqual(loading.realignment(from: empty, focusedRow: "episodes"), .row("episodes"))
    XCTAssertNil(empty.realignment(from: loading, focusedRow: "credits"))
    XCTAssertNil(loaded.realignment(from: loaded, focusedRow: "episodes"))
  }

  func testRapidDateChangesAnimateBothRowsAndSettleAfterReversing() async throws {
    typealias Layout = SubscriptionCalendarLayout
    let dates = (1...17).map { String(format: "2026-12-%02d", $0) }
    let model = CalendarFixture(try schedule(today: dates[3], dates: dates))
    try await withWindow(CalendarHost(model: model), makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
      try await wait { model.ready && model.selection == dates[3] }
      let host = try XCTUnwrap(window as? CardFocusWindow)
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let stripWidth = Layout.stripLocation(of: dates[3], in: model.schedule).width
      let strip = try XCTUnwrap(horizontalScroll(in: window, maxWidth: stripWidth + 1))
      let shelf = try XCTUnwrap(horizontalScroll(in: window, minWidth: stripWidth + 1))
      @MainActor func stripX(_ index: Int) -> CGFloat { Layout.stripOffset(of: dates[index], in: model.schedule) }
      @MainActor func shelfX(_ index: Int) -> CGFloat { Layout.shelfOffset(of: dates[index], in: model.schedule) }
      @MainActor func select(_ index: Int) throws {
        let start = Layout.stripLocation(of: dates[index], in: model.schedule).start
        let item = try XCTUnwrap(cardsInScroll(strip).first {
          guard let frame = HorizontalFocusVisibility.frame(of: $0, in: strip) else { return false }
          return abs(frame.minX - start) < 1 && frame.size == Layout.chipSize
        })
        host.target = item
        system.requestFocusUpdate(to: host)
        system.updateFocusIfNeeded()
        host.target = nil
      }

      @MainActor func x(_ row: UIScrollView) -> CGFloat { row.contentOffset.x + row.adjustedContentInset.left }

      try select(3)
      try await wait("初始日期未对齐，\(x(strip))，\(x(shelf))") {
        abs(x(strip) - stripX(3)) < 1 && abs(x(shelf) - shelfX(3)) < 1
      }
      try select(4)
      try await wait("第一步未滚动，\(x(strip))，\(x(shelf))") {
        model.selection == dates[4] && x(strip) > stripX(3) + 1 && x(shelf) > shelfX(3) + 1
      }
      // 趁上一步还在动再换一天。两排都应经过两个目标之间的位置，不能直接跳到终点。
      try select(5)
      var stripMoved = false
      var shelfMoved = false
      try await wait("第二步缺少过渡，日期条 \(stripMoved)，海报 \(shelfMoved)，\(model.focusDescription)", timeout: .seconds(1)) {
        stripMoved = stripMoved || (stripX(4) + 1..<stripX(5) - 1).contains(x(strip))
        shelfMoved = shelfMoved || (shelfX(4) + 1..<shelfX(5) - 1).contains(x(shelf))
        return stripMoved && shelfMoved
      }
      try select(4)
      try await wait { model.selection == dates[4] }
      try await Task.sleep(for: .milliseconds(500))
      XCTAssertEqual(x(strip), stripX(4), accuracy: 1)
      XCTAssertEqual(x(shelf), shelfX(4), accuracy: 1)
      let frame = try XCTUnwrap(focusFrame(in: window))
      XCTAssertEqual(frame.size, Layout.chipSize)
      XCTAssertTrue(window.bounds.contains(frame))
    }
  }

  func testCalendarAnimatesPastEmptyDaysButRespectsLongJumpsAndReduceMotion() {
    typealias Layout = SubscriptionCalendarLayout
    XCTAssertNotNil(Layout.dateAnimation(from: "2026-12-27", to: "2026-12-28", reduceMotion: false))
    XCTAssertNotNil(Layout.dateAnimation(from: "2027-01-01", to: "2026-12-29", reduceMotion: false))
    XCTAssertNil(Layout.dateAnimation(from: "2026-12-28", to: "2026-12-27", reduceMotion: true))
    XCTAssertNil(Layout.dateAnimation(from: "2026-12-27", to: "2027-01-18", reduceMotion: false))
  }

  func testCalendarUsesPreviousNeighborThenEmptyTodayWhenDayDisappears() throws {
    let original = try schedule()
    let reduced = try schedule(excluding: [5])
    let last = SubscriptionCalendarSelection(date: "2026-12-27", card: "2026-12-27|5")
    let previous = last.updated(from: original, to: reduced)
    XCTAssertEqual(previous, SubscriptionCalendarSelection(date: "2026-12-27", card: "2026-12-27|4"))
    let emptyToday = try schedule(excluding: [1, 2, 4, 5])
    XCTAssertEqual(previous.updated(from: reduced, to: emptyToday),
      SubscriptionCalendarSelection(date: emptyToday.today, card: emptyToday.today))
  }

  func testCalendarTodayFollowsMidnightEvenWhenYesterdayStillHasUpdates() throws {
    let old = try schedule()
    let new = try schedule(today: "2026-12-25")
    let strip = SubscriptionCalendarSelection(date: old.today, card: nil)
    XCTAssertEqual(strip.updated(from: old, to: new), SubscriptionCalendarSelection(date: new.today, card: nil))

    let poster = SubscriptionCalendarSelection(date: old.today, card: "2026-12-24|2")
    XCTAssertEqual(poster.updated(from: old, to: old), poster)
    let empty = try schedule(today: "2026-12-26")
    XCTAssertEqual(poster.updated(from: old, to: empty), SubscriptionCalendarSelection(date: empty.today, card: empty.today))
  }

  func testCalendarResumesOnFirstPosterOfNewTodayAfterMidnight() async throws {
    let dates = ["2026-12-24", "2026-12-24", "2026-12-25", "2026-12-25"]
    let model = CalendarFixture(try schedule(dates: dates))
    try await withCalendar(model) { window in
      try await focus("2026-12-24|2", model: model, window: window)
      model.phase = .inactive
      try await wait { model.appliedPhase == .inactive }
      model.schedule = try schedule(today: "2026-12-25", dates: dates)
      try await wait { model.visibleToday == "2026-12-25" }
      model.phase = .active
      try await wait(model.focusDescription) {
        model.selection == "2026-12-25" && model.actual == "2026-12-25|3"
      }
      try await assertVisible(in: window)
    }
  }

  func testCalendarMidnightUpdatesSelectionWithoutTakingFocusFromSegment() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      try await focus("2026-12-24|1", model: model, window: window)
      model.request = "segment"
      try await wait { model.segmentFocused && model.actual == nil }
      model.schedule = try schedule(today: "2026-12-25")
      try await wait(model.focusDescription) { model.selection == "2026-12-25" }
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertTrue(model.segmentFocused)
      XCTAssertNil(model.actual)
    }
  }

  func testCalendarKeepsTheFocusedAiringAcrossMidnightThenUsesItsNeighbor() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.schedule = try schedule(today: "2026-12-25")
      try await wait { model.visibleToday == "2026-12-25" }
      XCTAssertEqual(model.selection, "2026-12-27")
      XCTAssertEqual(model.actual, "2026-12-27|4")

      model.schedule = try schedule(today: "2026-12-25", excluding: [4])
      try await wait { model.actual == "2026-12-27|5" }
      XCTAssertEqual(model.selection, "2026-12-27")
      model.schedule = try schedule(today: "2026-12-25", excluding: [4, 5])
      try await wait { model.actual == "2026-12-25|3" && model.selection == "2026-12-25" }
      try await assertVisible(in: window)
    }
  }

  func testCalendarRefreshDoesNotTakeFocusBackFromSegment() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.request = "segment"
      try await wait { model.segmentFocused && model.actual == nil }
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let segment = try XCTUnwrap(system.focusedItem)
      model.schedule = try schedule(excluding: [4, 5])
      try await wait { model.selection == "2026-12-24" }
      // 给呈现回调机会执行，确认新日期生效后焦点也没有被拉回。
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertTrue(system.focusedItem === segment)
      XCTAssertTrue(model.segmentFocused)
      XCTAssertNil(model.actual)
    }
  }

  func testCalendarRestoresNeighborWhenRefreshRemovesCardWithOpenAlert() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      let original = "2026-12-27|4"
      try await focus(original, model: model, window: window)
      model.alert = original
      try await wait { sheetOwnsFocus(in: window) && model.actual == nil }
      model.schedule = try schedule(excluding: [4])
      try await wait { model.alertOwnerRemoved }
      // 系统版本决定拆除卡片时是否立即收起它呈现的确认框。
      window.rootViewController?.presentedViewController?.dismiss(animated: false)
      let neighbor = "2026-12-27|5"
      try await wait(model.focusDescription) {
        window.rootViewController?.presentedViewController == nil && model.actual == neighbor
      }
      try await assertSettled(neighbor, model: model, window: window)
    }
  }

  func testCalendarRestoresNeighborWhenCardDisappearsDuringAlertDismissal() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      let original = "2026-12-27|4"
      try await focus(original, model: model, window: window)
      model.alert = original
      try await wait { model.cardAlertPresented && sheetOwnsFocus(in: window) && model.actual == nil }
      let alert = try XCTUnwrap(window.rootViewController?.presentedViewController)
      // 模拟确认后先撤销 SwiftUI 绑定，订阅刷新在 UIKit 退场中到达。
      model.alert = nil
      try await wait { !model.cardAlertPresented }
      await nextMainTurn()
      XCTAssertTrue(alert.isBeingDismissed)
      XCTAssertNil(model.actual)
      model.schedule = try schedule(excluding: [4])
      try await wait(model.focusDescription) {
        window.rootViewController?.presentedViewController == nil && model.actual == "2026-12-27|5"
      }
      try await assertSettled("2026-12-27|5", model: model, window: window)
    }
  }

  func testClosingCardAlertDoesNotGiveUnrelatedModalAClaimOnCalendarFocus() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      let original = "2026-12-27|4"
      try await focus(original, model: model, window: window)
      model.alert = original
      try await wait { model.cardAlertPresented && sheetOwnsFocus(in: window) }
      model.alert = nil
      try await wait(model.focusDescription) {
        window.rootViewController?.presentedViewController == nil && model.actual == original
      }
      model.request = "segment"
      try await wait { model.segmentFocused && model.actual == nil }

      // 用户已经离开日历。另一个弹窗打开时，排期更新只能改变历史选择。
      let modal = UIHostingController(rootView: Button("其他操作") {})
      modal.modalPresentationStyle = .overFullScreen
      window.rootViewController?.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }
      model.schedule = try schedule(excluding: [4, 5])
      try await wait { model.selection == model.schedule.today }
      XCTAssertTrue(sheetOwnsFocus(in: window))
      modal.dismiss(animated: false)
      try await wait(model.focusDescription) { model.segmentFocused }
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertTrue(model.segmentFocused)
      XCTAssertNil(model.actual)
    }
  }

  func testRemovingFocusedCardBehindSheetRestoresOnlyOnDismissal() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.showSheet = true
      try await wait { sheetOwnsFocus(in: window) }
      model.schedule = try schedule(excluding: [4])
      try await wait { model.sheetCount == 5 }
      XCTAssertTrue(sheetOwnsFocus(in: window))
      model.showSheet = false
      try await wait(model.focusDescription) {
        window.rootViewController?.presentedViewController == nil && model.actual == "2026-12-27|5"
      }
      XCTAssertEqual(model.selection, "2026-12-27")
      try await assertVisible(in: window)
    }
  }

  func testInactiveScenePausesCalendarRestoreUntilSheetClosesAndSceneReturns() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.showSheet = true
      try await wait { sheetOwnsFocus(in: window) }
      model.schedule = try schedule(excluding: [4])
      try await wait { model.sheetCount == 5 }
      model.phase = .inactive
      try await wait { model.appliedPhase == .inactive }
      model.showSheet = false
      try await wait { window.rootViewController?.presentedViewController == nil }
      try await Task.sleep(for: .milliseconds(1100))
      model.phase = .active
      try await wait(model.focusDescription) { model.actual == "2026-12-27|5" && model.selection == "2026-12-27" }
      try await assertVisible(in: window)
    }
  }

  func testCalendarRestoresNeighborAfterUIKitModalOutlastsRetryWindow() async throws {
    let model = CalendarFixture(try schedule())
    let neighbor = "2026-12-27|5"
    model.disabledCard = neighbor
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.phase = .inactive
      try await wait { model.appliedPhase == .inactive }
      model.schedule = try schedule(excluding: [4])
      try await wait { model.actual != "2026-12-27|4" }
      model.request = "2026-12-25|3"
      try await wait { model.actual == "2026-12-25|3" }
      XCTAssertEqual(model.selection, "2026-12-27")

      // 页面已回到前台，但 UIKit 弹层仍在，日历自己的面板状态看不到它。
      let modal = UIHostingController(rootView: Button("遮挡") {})
      modal.modalPresentationStyle = .overFullScreen
      window.rootViewController?.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }
      model.disabledCard = nil
      model.phase = .active
      try await wait { model.appliedPhase == .active }
      try await Task.sleep(for: .milliseconds(1350))
      XCTAssertTrue(sheetOwnsFocus(in: window))
      modal.dismiss(animated: false)
      try await wait(model.focusDescription) { model.actual == neighbor }
      try await assertSettled(neighbor, model: model, window: window)
    }
  }

  func testCalendarFollowsActualFocusAfterAnUnreachableRestoreTimesOut() async throws {
    // 第一格和可以操作的海报都属于 25 日。系统可能保留海报，也可能落到首个日期按钮。
    let date = "2026-12-25"
    let model = CalendarFixture(try schedule(today: date, excluding: [1, 2]))
    model.disabledCard = "2026-12-27|5"
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.phase = .inactive
      try await wait { model.appliedPhase == .inactive }
      model.schedule = try schedule(today: date, excluding: [1, 2, 4])
      try await wait { model.actual != "2026-12-27|4" }
      // 交接未完成时，系统已把焦点落到另一张可以操作的海报上。
      model.request = "2026-12-25|3"
      try await wait { model.actual == "2026-12-25|3" }
      XCTAssertEqual(model.selection, "2026-12-27")
      model.phase = .active
      try await wait(model.focusDescription) { model.selection == date }
      let frame = try XCTUnwrap(focusFrame(in: window))
      XCTAssertTrue(window.bounds.contains(frame))
      if let card = model.actual {
        XCTAssertEqual(card, "2026-12-25|3")
        XCTAssertTrue(isVisible(frame, in: window))
      } else {
        typealias Layout = SubscriptionCalendarLayout
        let cell = Layout.stripLocation(of: date, in: model.schedule)
        let inset = (window.bounds.width - Layout.visibleWidth) / 2
        XCTAssertEqual(frame.size, Layout.chipSize)
        XCTAssertEqual(frame.minX, inset + cell.start - Layout.stripOffset(of: date, in: model.schedule), accuracy: 1)
      }
    }
  }

  func testCalendarDateStripRestoresCachedPostersAfterUnmountAcrossSeveralDays() async throws {
    let dates = ["2026-12-24", "2026-12-25", "2026-12-26"]
    let model = CalendarFixture(try schedule(dates: dates.flatMap { Array(repeating: $0, count: 8) }))
    let processor = MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
    let cache = KingfisherManager.shared.cache
    let api = APIService.isolatedTestingInstance()
    var posters: [String: UIImage] = [:]
    defer {
      for url in model.posterURLs.values {
        cache.removeImage(forKey: api.imageSource(for: url).cacheKey, processorIdentifier: processor.identifier, fromDisk: false)
      }
    }
    for day in model.schedule.days {
      for item in day.items {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
          UIColor.blue.setFill()
          context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        try await cache.store(image, forKey: api.imageSource(for: url).cacheKey,
          processorIdentifier: processor.identifier, toDisk: false)
        model.posterURLs[item.id] = url
        posters[item.id] = image
      }
    }
    try await withWindow(CalendarHost(model: model), makeWindow: { CardFocusWindow(windowScene: $0) }) { window in
      let host = try XCTUnwrap(window as? CardFocusWindow)
      try await wait { model.ready && model.selection == dates.first }
      let strip = try XCTUnwrap(horizontalScroll(in: host, minWidth: 800, maxWidth: 2400))
      let buttons = cardsInScroll(strip).filter { $0.canBecomeFocused }.sorted { $0.frame.minX < $1.frame.minX }
      XCTAssertEqual(buttons.count, dates.count)
      guard buttons.count == dates.count else { return }
      for day in [2, 0, 1, 2, 0] {
        host.focus(buttons[day])
        try await wait(model.focusDescription) { model.selection == dates[day] }
        let first = try XCTUnwrap(model.schedule.days[day].items.first?.id)
        let image = try XCTUnwrap(posters[first])
        XCTAssertTrue(imageViews(in: host).contains { $0.image === image && $0.lastInstallFadeDuration == 0 })
        try await focus(first, model: model, window: window)
        try await assertSettled(first, model: model, window: window)
        let visible = try XCTUnwrap(imageViews(in: host).first { $0.image === image })
        XCTAssertTrue(host.bounds.intersects(visible.convert(visible.bounds, to: host)))
        if day != 1 {
          let opposite = try XCTUnwrap(model.schedule.days[2 - day].items.first?.id)
          XCTAssertFalse(imageViews(in: host).contains { $0.image === posters[opposite] })
        }
      }
    }
  }

  func testCalendarFocusMovesBeyondFirstViewportAndReverses() async throws {
    let model = CalendarFixture(try schedule(sameDay: true))
    try await withCalendar(model) { window in
      try await focus("2026-12-24|1", model: model, window: window)
      // 每步只等焦点接住，不等上一段滚动结束就反向。
      for index in [12, 2, 13, 3, 14, 2] {
        let id = "2026-12-24|\(index)"
        model.request = id
        try await wait { model.actual == id }
      }
      try await assertSettled("2026-12-24|2", model: model, window: window)
    }
  }

  func testSameCalendarCardStaysVisibleAfterEarlierCardsChangeWithoutChangingIdealOffset() async throws {
    let today = "2026-12-24", next = "2026-12-25"
    let dates = Array(repeating: today, count: 5) + Array(repeating: next, count: 18)
    let original = try schedule(excluding: [6, 7, 8, 9, 10], dates: dates)
    let refreshed = try schedule(excluding: [19, 20, 21, 22, 23], dates: dates)
    let id = "\(next)|11"
    XCTAssertEqual(
      SubscriptionCalendarLayout.shelfOffset(of: next, showing: id, in: original),
      SubscriptionCalendarLayout.shelfOffset(of: next, showing: id, in: refreshed))
    let model = CalendarFixture(original)
    try await withCalendar(model) { window in
      try await focus("\(today)|1", model: model, window: window)
      try await focus(id, model: model, window: window)
      try await assertSettled(id, model: model, window: window)
      model.schedule = refreshed
      try await wait { model.firstTomorrow == "\(next)|6" }
      try await assertSettled(id, model: model, window: window)
      model.schedule = original
      try await wait { model.firstTomorrow == id }
      try await assertSettled(id, model: model, window: window)
    }
  }

  func testCalendarRefreshWhileSheetIsOpenCanReplaceThePendingNeighbor() async throws {
    let model = CalendarFixture(try schedule())
    try await withCalendar(model) { window in
      try await focus("2026-12-27|4", model: model, window: window)
      model.showSheet = true
      try await wait { sheetOwnsFocus(in: window) }
      model.schedule = try schedule(excluding: [4])
      try await wait { model.sheetCount == 5 }
      model.schedule = try schedule(excluding: [4, 5])
      try await wait { model.sheetCount == 4 }
      XCTAssertTrue(sheetOwnsFocus(in: window))
      model.showSheet = false
      try await wait(model.focusDescription) {
        window.rootViewController?.presentedViewController == nil
          && model.actual == "2026-12-24|1" && model.selection == "2026-12-24"
      }
      try await assertVisible(in: window)
    }
  }

  func testNewPlaybackCancelsOldRestoreAndReturnsToItsOwnTarget() async throws {
    let model = PlaybackFixture()
    try await withWindow(PlaybackHost(model: model)) { window in
      try await wait { model.actual == "A" }
      model.handoff.target = .homeMedia(ownerID: model.owner, itemID: "A")
      model.ended += 1
      try await wait { model.pending == "A" && model.handoff.target == nil }

      model.handoff.target = .homeMedia(ownerID: model.owner, itemID: "B")
      try await wait { model.pending == nil }
      XCTAssertEqual(model.actual, "A")
      model.enabled = true
      model.ended += 1
      try await wait { model.handoff.target == nil && model.pending == nil && model.actual == "B" }
      XCTAssertNotNil(UIFocusSystem.focusSystem(for: window)?.focusedItem)
    }
  }

  func testInitialFocusReachesTargetAfterLongModal() async throws {
    let model = InitialFocusFixture()
    try await withWindow(InitialFocusHost(model: model, hasTarget: true)) { window in
      let root = try XCTUnwrap(window.rootViewController)
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let previous = try XCTUnwrap(system.focusedItem)
      let modal = UIHostingController(rootView: Button("遮挡") {})
      modal.modalPresentationStyle = .overFullScreen
      root.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }
      let action = try XCTUnwrap(presentationProbe(in: root))
      model.enabled = true
      try await wait { action.isCheckingPresentation }
      try await Task.sleep(for: .milliseconds(3300))
      XCTAssertTrue(sheetOwnsFocus(in: window))
      XCTAssertEqual(model.attempts, 0)
      modal.dismiss(animated: false)
      try await wait { model.claimed && !action.isCheckingPresentation }
      XCTAssertGreaterThan(model.attempts, 0)
      XCTAssertNotNil(system.focusedItem)
      XCTAssertFalse(system.focusedItem === previous)
    }
  }

  func testLastInitialFocusAttemptStillConfirmsRealFocus() async throws {
    let model = InitialFocusFixture()
    try await withWindow(InitialFocusHost(model: model, hasTarget: true, focusOnAttempt: 90)) { window in
      let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      let original = try XCTUnwrap(system.focusedItem)
      model.enabled = true
      try await wait(timeout: .seconds(6)) { model.claimed }
      XCTAssertEqual(model.attempts, 90)
      XCTAssertNotNil(system.focusedItem)
      XCTAssertFalse(system.focusedItem === original)
      let probe = try XCTUnwrap(presentationProbe(in: try XCTUnwrap(window.rootViewController)))
      try await wait { !probe.isCheckingPresentation }
    }
  }

  func testUnreachableInitialTargetStopsCheckingWhilePageIsStillVisible() async throws {
    let model = InitialFocusFixture()
    try await withWindow(InitialFocusHost(model: model, hasTarget: false)) { window in
      model.enabled = true
      try await wait { model.attempts > 0 }
      let root = try XCTUnwrap(window.rootViewController)
      let action = try XCTUnwrap(presentationProbe(in: root))
      XCTAssertTrue(action.isCheckingPresentation)
      try await wait(timeout: .seconds(6)) { !action.isCheckingPresentation }
      XCTAssertTrue(action.view.window === window)
      XCTAssertFalse(model.claimed)
      let previous = model.attempts
      model.enabled = false
      try await wait { !model.applied }
      model.enabled = true
      try await wait { model.attempts > previous }
    }
  }

  func testDeferredFocusWaitsForModalDismissalThenMovesFocusAndStops() async throws {
    let model = DeferredFocusFixture()
    try await withRootWindow(DeferredFocusHost(model: model)) { window in
      try await wait { model.actual == .serverURL }
      let root = try XCTUnwrap(window.rootViewController)
      let action = try XCTUnwrap(presentationProbe(in: root))
      let modal = UIHostingController(rootView: Button("键盘或说明") {})
      modal.modalPresentationStyle = .overFullScreen
      root.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }

      model.pending = .submit
      try await wait { action.isCheckingPresentation }
      try await Task.sleep(for: .milliseconds(1200))
      XCTAssertTrue(sheetOwnsFocus(in: window))
      XCTAssertEqual(model.pending, .submit)

      modal.dismiss(animated: false)
      try await wait { model.actual == .submit && model.pending == nil && !action.isCheckingPresentation }
    }
  }

  func testDeferredFocusClearsPendingSubmitWhenFormBecomesInvalid() async throws {
    let model = DeferredFocusFixture()
    try await withRootWindow(DeferredFocusHost(model: model)) { window in
      try await wait { model.actual == .serverURL }
      let root = try XCTUnwrap(window.rootViewController)
      let action = try XCTUnwrap(presentationProbe(in: root))
      let modal = UIHostingController(rootView: Button("键盘") {})
      modal.modalPresentationStyle = .overFullScreen
      root.present(modal, animated: false)
      try await wait { sheetOwnsFocus(in: window) }

      model.pending = .submit
      try await wait { action.isCheckingPresentation }
      model.canSubmit = false
      try await wait { model.pending == nil && !action.isCheckingPresentation }

      modal.dismiss(animated: false)
      try await wait { root.presentedViewController == nil && model.actual == .serverURL }
      XCTAssertNil(model.pending)
      XCTAssertFalse(action.isCheckingPresentation)
    }
  }

  func testDeferredFocusRetriesUntilTargetIsFocusableAndStopsAtLimit() async throws {
    let retryModel = DeferredFocusFixture()
    retryModel.submitFocusable = false
    try await withRootWindow(DeferredFocusHost(model: retryModel, maximumAttempts: 24)) { window in
      try await wait { retryModel.actual == .serverURL }
      let action = try XCTUnwrap(presentationProbe(in: try XCTUnwrap(window.rootViewController)))
      retryModel.pending = .submit
      try await wait { action.isCheckingPresentation }
      try await Task.sleep(for: .milliseconds(150))
      XCTAssertEqual(retryModel.pending, .submit)
      XCTAssertEqual(retryModel.actual, .serverURL)

      retryModel.submitFocusable = true
      try await wait { retryModel.actual == .submit && retryModel.pending == nil && !action.isCheckingPresentation }
    }

    let exhaustModel = DeferredFocusFixture()
    exhaustModel.submitFocusable = false
    try await withRootWindow(DeferredFocusHost(model: exhaustModel, maximumAttempts: 6)) { window in
      try await wait { exhaustModel.actual == .serverURL }
      let action = try XCTUnwrap(presentationProbe(in: try XCTUnwrap(window.rootViewController)))
      exhaustModel.pending = .submit
      try await wait { action.isCheckingPresentation }
      try await wait { exhaustModel.pending == nil && !action.isCheckingPresentation }
      XCTAssertEqual(exhaustModel.actual, .serverURL)
    }
  }

  func testDeferredFocusPausesWhileInactiveAndResumesWhenActive() async throws {
    let model = DeferredFocusFixture()
    model.phase = .inactive
    try await withRootWindow(DeferredFocusHost(model: model)) { window in
      try await wait { model.actual == .serverURL && model.appliedPhase == .inactive }
      let action = try XCTUnwrap(presentationProbe(in: try XCTUnwrap(window.rootViewController)))
      model.pending = .submit
      try await Task.sleep(for: .milliseconds(150))
      XCTAssertEqual(model.actual, .serverURL)
      XCTAssertEqual(model.pending, .submit)
      XCTAssertFalse(action.isCheckingPresentation)

      model.phase = .active
      try await wait { model.actual == .submit && model.pending == nil && !action.isCheckingPresentation }
    }
  }

  func testCalendarKeepsDistanceBetweenWeeksWhenBothScrollTargetsAreAtTheEnd() throws {
    typealias Layout = SubscriptionCalendarLayout
    let first = "2026-12-26", next = "2027-01-02"
    let schedule = try schedule(dates: [first, next])
    XCTAssertEqual(Layout.stripOffset(of: first, in: schedule), Layout.stripOffset(of: next, in: schedule))
    let distance = Layout.stripLocation(of: next, in: schedule).start - Layout.stripLocation(of: first, in: schedule).start
    XCTAssertEqual(distance, Layout.weekWidth + Layout.weekSpacing)
    XCTAssertNil(Layout.dateAnimation(from: first, to: next, reduceMotion: false))
  }

  func testNativeFocusCoordinatesWithNestedOffset() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    let scroll = UIScrollView(frame: CGRect(x: 51, y: 78, width: 900, height: 600))
    scroll.contentSize = CGSize(width: 3000, height: 600)
    let host = UIView(frame: CGRect(x: 150, y: 42, width: 1200, height: 400))
    let button = UIButton(type: .system)
    button.frame = CGRect(x: 244, y: 135, width: 310, height: 70)
    button.setTitle("原生按钮", for: .normal)
    host.addSubview(button)
    scroll.addSubview(host)
    controller.view.addSubview(scroll)
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await wait { system.focusedItem === button }
    let item = try XCTUnwrap(system.focusedItem)
    let frame = try XCTUnwrap(HorizontalFocusVisibility.frame(of: item, in: scroll))
    XCTAssertEqual(frame, CGRect(x: 394, y: 177, width: 310, height: 70))
  }

  private func schedule(
    today: String = "2026-12-24", excluding: Set<Int> = [], sameDay: Bool = false,
    dates customDates: [String]? = nil
  ) throws -> SubscriptionCalendarSchedule {
    let dates = customDates ?? (sameDay ? Array(repeating: today, count: 15) :
      ["2026-12-24", "2026-12-24", "2026-12-25", "2026-12-27", "2026-12-27", "2026-12-28"])
    var cards: [SubscriptionCardItem] = []
    var datesByTarget: [SubscriptionCalendarTarget: [SubscriptionAiring]] = [:]
    for (index, date) in dates.enumerated() where !excluding.contains(index + 1) {
      let id = index + 1
      let data = Data(#"{"id":\#(id),"name":"卡片\#(id)","type":"电影","media_source":"tmdb","media_id":"\#(id)","state":"R"}"#.utf8)
      let sub = try JSONDecoder().decode(Subscribe.self, from: data)
      cards.append(SubscriptionCardItem(subscribe: sub, status: .checking, trial: nil))
      datesByTarget[try XCTUnwrap(sub.calendarTarget)] = [SubscriptionAiring(date: date, episodes: [])]
    }
    return SubscriptionCalendarSchedule(cards: cards, airings: datesByTarget, today: today)
  }

  private func withCalendar(_ model: CalendarFixture, run: (UIWindow) async throws -> Void) async throws {
    try await withWindow(CalendarHost(model: model)) { window in
      try await wait { model.ready && model.selection != nil }
      try await run(window)
    }
  }

  private func withWindow<Content: View>(
    _ content: Content, makeWindow: (UIWindowScene) -> UIWindow = { UIWindow(windowScene: $0) },
    run: (UIWindow) async throws -> Void
  ) async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = makeWindow(scene)
    let host = FocusScrollHost(rootView:
      NavigationStack { content }
        .environmentObject(APIService.isolatedTestingInstance())
        .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    // 新模拟器首次绘制可能同步编译图形管线，界面出现后再开始计焦点超时。
    try await wait("测试窗口未完成首次显示", timeout: .seconds(45)) { host.appeared }
    try await wait("测试窗口未取得初始焦点") { UIFocusSystem.focusSystem(for: window)?.focusedItem != nil }
    try await run(window)
  }

  /// 不套 NavigationStack 的根窗口，用来覆盖登录页和账号表单这类非导航栈场景。
  private func withRootWindow<Content: View>(
    _ content: Content,
    run: (UIWindow) async throws -> Void
  ) async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = FocusScrollHost(rootView: content)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await wait("测试窗口未完成首次显示", timeout: .seconds(45)) { host.appeared }
    try await wait("测试窗口未取得初始焦点") { UIFocusSystem.focusSystem(for: window)?.focusedItem != nil }
    try await run(window)
  }

  private func focus(_ id: String, model: CalendarFixture, window: UIWindow) async throws {
    model.request = id
    try await wait("请求 \(id)，实际 \(model.actual ?? "-")，日期 \(model.selection ?? "-")") {
      model.actual == id && model.selection == String(id.prefix(10))
    }
    try await assertVisible(in: window)
  }

  private func sheetOwnsFocus(in window: UIWindow) -> Bool {
    guard let modal = window.rootViewController?.presentedViewController,
      modal.transitionCoordinator == nil,
      let item = UIFocusSystem.focusSystem(for: window)?.focusedItem
    else { return false }
    return modal.contains(item)
  }

  private func focusFrame(in window: UIWindow) -> CGRect? {
    guard let item = UIFocusSystem.focusSystem(for: window)?.focusedItem else { return nil }
    if let view = item as? UIView { return view.convert(view.bounds, to: window) }
    var environment = item.parentFocusEnvironment
    while let current = environment, current.focusItemContainer == nil {
      environment = current.parentFocusEnvironment
    }
    return environment?.focusItemContainer?.coordinateSpace.convert(item.frame, to: window)
  }

  private func isVisible(_ frame: CGRect, in window: UIWindow) -> Bool {
    let viewport = window.bounds.insetBy(dx: (window.bounds.width - 1760) / 2, dy: 0)
    return frame.width >= 250 && viewport.contains(frame)
  }

  private func assertVisible(in window: UIWindow) async throws {
    try await wait("焦点框 \(String(describing: focusFrame(in: window)))，窗口 \(window.bounds)") {
      focusFrame(in: window).map { isVisible($0, in: window) } == true
    }
  }

  private func assertSettled(
    _ id: String, model: CalendarFixture, window: UIWindow, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    // 覆盖整段换天动画，避免只抓到某一帧经过屏内。
    try await Task.sleep(for: .milliseconds(400))
    let first = try XCTUnwrap(focusFrame(in: window), file: file, line: line)
    for _ in 0..<4 {
      try await Task.sleep(for: .milliseconds(50))
      let frame = try XCTUnwrap(focusFrame(in: window), file: file, line: line)
      XCTAssertEqual(model.actual, id, file: file, line: line)
      XCTAssertEqual(model.selection, String(id.prefix(10)), file: file, line: line)
      XCTAssertTrue(isVisible(frame, in: window), "\(id) 停在 \(frame)", file: file, line: line)
      XCTAssertEqual(frame.midX, first.midX, accuracy: 1, file: file, line: line)
    }
  }

  private func wait(
    _ message: @autoclosure () -> String = "未等到预期焦点或可见范围",
    timeout: Duration = .seconds(3),
    file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertTrue(condition(), message(), file: file, line: line)
  }
}

/// 首次焦点可能早于展示动画结束，短用例也要等宿主就绪后再读几何和拆窗。
@MainActor
final class FocusScrollHost<Content: View>: UIHostingController<Content> {
  nonisolated deinit {}
  private(set) var appeared = false

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    appeared = true
  }
}

@MainActor
func presentationProbe(in controller: UIViewController) -> PresentationReadyAction.Controller? {
  if let action = controller as? PresentationReadyAction.Controller { return action }
  for child in controller.children {
    if let action = presentationProbe(in: child) { return action }
  }
  return nil
}

final class CardFocusWindow: UIWindow {
  nonisolated deinit {}

  var detailScroll: UIScrollView? {
    func find(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.contentSize.height > bounds.height * 1.5 { return scroll }
      for child in view.subviews {
        if let scroll = find(in: child) { return scroll }
      }
      return nil
    }
    return find(in: self)
  }

  var detailFocusIsVisible: Bool {
    guard let scroll = detailScroll, let item = UIFocusSystem.focusSystem(for: self)?.focusedItem,
      scroll.contains(item), let frame = HorizontalFocusVisibility.frame(of: item, in: scroll)
    else { return false }
    return scroll.bounds.contains(frame)
  }

  weak var target: (any UIFocusItem)?
  override var preferredFocusEnvironments: [any UIFocusEnvironment] {
    if let target { return [target] }
    return super.preferredFocusEnvironments
  }

  static func cards(in scroll: UIScrollView) -> [any UIFocusItem] {
    @MainActor func leaves(_ container: any UIFocusItemContainer, bounds: CGRect) -> [any UIFocusItem] {
      container.focusItems(in: bounds).flatMap { item -> [any UIFocusItem] in
        if let nested = item.focusItemContainer {
          let children = leaves(nested, bounds: nested.coordinateSpace.bounds)
          if !children.isEmpty { return children }
        }
        return [item]
      }
    }
    guard let container = scroll.focusItemContainer else { return [] }
    return leaves(container, bounds: CGRect(origin: .zero, size: scroll.contentSize))
  }

  func card(width: CGFloat) -> (any UIFocusItem)? {
    func find(_ view: UIView) -> (any UIFocusItem)? {
      if let scroll = view as? UIScrollView,
        let item = Self.cards(in: scroll).first(where: { $0.canBecomeFocused && abs($0.frame.width - width) < 1 }) {
        return item
      }
      for child in view.subviews {
        if let item = find(child) { return item }
      }
      return nil
    }
    return find(self)
  }

  func focus(_ item: any UIFocusItem) {
    target = item
    let system = UIFocusSystem.focusSystem(for: self)
    system?.requestFocusUpdate(to: self)
    system?.updateFocusIfNeeded()
    target = nil
  }
}

@MainActor
private final class FocusSearchService: APIService {
  nonisolated deinit {}
  var posters: [String: URL] = [:]

  override func searchMedia(
    query: String, page: Int, count: Int?, source: MediaSearchSource?
  ) async throws -> [MediaInfo] {
    guard page == 1 else { return [] }
    let base = query == "第一批" ? 100 : 200
    return (0..<40).map { index in
      MediaInfo(tmdb_id: base + index, title: "\(query)\(index)", type: "电影", poster_path: posters[query]?.absoluteString)
    }
  }
}

@MainActor
private final class SearchMotionFixture: ObservableObject {
  @Published var request: Int?
  var focus: Int?
  var moving = false
  var y: CGFloat = 0
}

private struct SearchMotionHost: View {
  @ObservedObject var model: SearchMotionFixture
  let inset: CGFloat
  @FocusState private var focused: Int?

  var body: some View {
    SearchResultScroll(firstRow: "0") { layout in
      VStack(spacing: 0) {
        ForEach(0..<7) { row in
          HStack {
            ForEach(0..<2) { column in
              Button("结果 \(row)-\(column)") {}
                .focused($focused, equals: row * 2 + column)
            }
          }
          .frame(height: 320)
          .scrollRow(String(row), layout: layout)
        }
      }
    }
    .contentMargins(.top, inset, for: .scrollContent)
    .frame(height: 840)
    .onScrollPhaseChange { _, phase in model.moving = phase.isScrolling }
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in model.y = y }
    .onChange(of: model.request) { _, request in focused = request }
    .onChange(of: focused, initial: true) { _, id in model.focus = id }
  }
}

@MainActor
private final class HomeShelfFixture: ObservableObject {
  nonisolated deinit {}
  @Published var request: HomeRow?
  var actual: HomeRow?
  var y: CGFloat = 0
  var scrolling = false
  var mounted: Set<HomeRow> = []
  var active: Set<HomeRow> = []
}

private struct HomeShelfHost: View {
  let libraries: [MediaLibrary]
  @ObservedObject var model: HomeShelfFixture
  var showsSummaryRows = true
  @FocusState private var focused: HomeRow?
  @FocusState private var requested: HomeRow?
  @State private var scroll = FocusRowScroll()
  @StateObject private var rows = MediaLibraryRowsModel(apiService: .isolatedTestingInstance())

  private func card(_ row: HomeRow, active: Bool = true) -> some View {
    MediaCard(title: "卡片", loadsImage: false, action: {}, onFocus: { active in
      if active { model.actual = row } else if model.actual == row { model.actual = nil }
    })
      .focused($requested, equals: row)
      .focused($focused, equals: row)
      .frame(width: 400, height: 520)
      .onAppear { model.mounted.insert(row) }
      .onChange(of: active, initial: true) { _, value in
        if value { model.active.insert(row) } else { model.active.remove(row) }
      }
      .onDisappear {
        model.mounted.remove(row)
        model.active.remove(row)
      }
  }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        HomeScrollRows {
          VStack(spacing: 30) {
            if showsSummaryRows {
              card(.continueWatching)
                .background { scroll.rowMarker(HomeRow.continueWatching, centered: false) }
              card(.latest)
                .background { scroll.rowMarker(HomeRow.latest) }
            }
          }
          VStack(alignment: .leading, spacing: 0) {
            Text("我的媒体库").font(.callout).bold()
            MediaLibraryCardRows(libraries: Array(libraries.prefix(4)), rowScroll: scroll) { library, nearby in
              let row = HomeRow.libraryCard(library.id)
              MediaLibraryCard(library: library, showsServerName: false, loadsImage: nearby) {}
                .onChange(of: nearby, initial: true) { _, active in
                  if active { model.active.insert(row) } else { model.active.remove(row) }
                }
                .focused($requested, equals: row)
                .focused($focused, equals: row)
                .onAppear { model.mounted.insert(row) }
                .onDisappear { model.mounted.remove(row) }
            }
            .padding(.vertical, 25)
            .focusSection()
          }
          HomeLibraryShelves(libraries: libraries, focusedRow: $focused) { library, active in
            FocusedCardScrollView {
              card(.library(library.id), active: active)
            }
            .focusSection()
            .background { scroll.rowMarker(HomeRow.library(library.id)) }
          }
        }
        .background(scroll.trackedContentMarker)
      }
      .homeScrollTarget(.current, scroll: scroll)
      .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in model.y = y }
      .onScrollPhaseChange { _, phase in
        scroll.phaseChanged(phase)
        model.scrolling = phase.isScrolling
      }
      .background {
        HomeRowScroller(
          focusedRow: $focused, proxy: proxy, mode: .current,
          firstRow: showsSummaryRows ? .continueWatching : .libraryCard(libraries[0].id),
          libraries: libraries, libraryRows: rows, isPageActive: true, rowScroll: scroll)
      }
    }
    .frame(width: 1760, height: 920)
    .onChange(of: model.request) { _, row in requested = row }
    .onChange(of: focused) { _, row in
      if case .libraryCard = row { model.actual = row }
    }
  }
}

@MainActor
private final class LibraryGridFixture: ObservableObject {
  @Published var request: String?
  var actual: String?
  var mounted: Set<String> = []
  var height = MediaLibraryCard.size.height + 20
  var y: CGFloat = 0
  var scrolling = false
}

private struct LibraryGridHost: View {
  let libraries: [MediaLibrary]
  @ObservedObject var model: LibraryGridFixture
  var mode: HomeScrollMode? = .centered
  var firstRow: HomeRow = .latest
  var headerHeight: CGFloat = 0
  @State private var rowScroll = FocusRowScroll()
  @StateObject private var rows = MediaLibraryRowsModel(apiService: .isolatedTestingInstance())
  @FocusState private var focused: HomeRow?

  var body: some View {
    ScrollViewReader { proxy in
      let grid = ScrollView {
        MediaLibraryCardRows(libraries: libraries, rowScroll: rowScroll) { library, nearby in
          MediaLibraryCard(library: library, showsServerName: false, loadsImage: nearby) {}
            .focused($focused, equals: .libraryCard(library.id))
            .padding(.top, headerHeight)
            .onAppear { model.mounted.insert(library.info.id) }
            .onDisappear { model.mounted.remove(library.info.id) }
        }
        .background { if mode != nil { rowScroll.trackedContentMarker } }
      }
      .onScrollPhaseChange { _, phase in
        rowScroll.phaseChanged(phase)
        model.scrolling = phase.isScrolling
      }
      if let mode {
        grid.homeScrollTarget(mode, scroll: rowScroll)
          .background {
            HomeRowScroller(
              focusedRow: $focused, proxy: proxy, mode: mode,
              firstRow: firstRow, libraries: libraries,
              libraryRows: rows, isPageActive: true, rowScroll: rowScroll)
          }
      } else {
        grid
      }
    }
    // 独立测试窗口没有 tvOS 左右安全区，按三列实际宽度居中。
    .frame(
      width: DetailExpansionGridLayout.width(
        columnWidth: MediaLibraryCard.size.width, columnCount: MediaLibraryCard.columnCount),
      height: model.height
    )
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in model.y = y }
    .onChange(of: model.request) { _, id in
      if let library = libraries.first(where: { $0.info.id == id }) { focused = .libraryCard(library.id) }
    }
    .onChange(of: focused, initial: true) { _, row in
      if case .libraryCard(let id) = row { model.actual = libraries.first { $0.id == id }?.info.id }
      else { model.actual = nil }
    }
  }
}

@MainActor
private final class LibraryImageFixture: ObservableObject {
  @Published var nearby = false
  @Published var retain = true
  @Published var server = "first"
  var active: Bool?
  var observedOffscreen = false
}

private struct LibraryImageHost: View {
  @ObservedObject var model: LibraryImageFixture

  var body: some View {
    HomeCardImageWindow(nearby: model.nearby, retain: model.retain, server: model.server) { active in
      Button("卡片") {}
        .onChange(of: active, initial: true) { _, value in model.active = value }
    }
    .onChange(of: model.nearby) { _, value in model.observedOffscreen = !value }
  }
}

@MainActor
private final class DetailShelfFixture: ObservableObject {
  @Published var end: Int
  @Published var resume: Int?
  var anchor: String?
  @Published var request: Int?
  var actual: Int?
  var mounted: [Int: Int] = [:]
  var offset: CGFloat = 0

  init(end: Int) { self.end = end }
}

@MainActor
private final class EpisodeFocusService: APIService {
  nonisolated deinit {}
  var episodeCount = 80

  override func getGroupSeasons(groupId: String, forceRefresh: Bool) async throws -> [TmdbSeason] {
    try JSONDecoder().decode([TmdbSeason].self, from: Data(#"[{"season_number":1,"episode_count":80}]"#.utf8))
  }

  override func fetchTmdbEpisodes(
    tmdbID: Int, season: Int, episodeGroup: String?, forceRefresh: Bool
  ) async throws -> [TmdbEpisode] {
    (1...episodeCount).map { TmdbEpisode(id: season * 1000 + $0, episodeNumber: $0) }
  }
}

@MainActor
private final class EpisodeBrowseFixture: ObservableObject {
  nonisolated deinit {}
  @Published var hint: EpisodeRowHint?
  @Published var pageID = 0
  @Published var seasons: [TmdbSeason]
  let groups: SubscribeSeasonViewModel
  var press: (() -> Void)?
  var expanded: MediaEpisodeGridRequest?
  var outside = false
  var season: Int?

  init(groups: SubscribeSeasonViewModel, seasons: [TmdbSeason], partial: Bool) {
    self.groups = groups
    self.seasons = partial ? Array(seasons.suffix(1)) : seasons
  }
}

private struct EpisodeBrowseHost: View {
  @ObservedObject var model: EpisodeBrowseFixture
  let initialSeason: Int?
  @FocusState private var outside: Bool

  var body: some View {
    VStack {
      Button("演员") {}.focused($outside)
      MediaDetailEpisodesView(
        media: model.groups.mediaInfo, tmdbID: 123, subscriptionSeasons: model.groups, playback: nil,
        initialSeason: initialSeason, rowHint: model.hint, defaultSeasons: model.seasons, allowsRequests: true,
        isContentVisible: true, showsHeader: true, onExpand: { model.expanded = $0 },
        onSeasonChange: { model.season = $0 })
        .buttonStyle(FocusedButtonTrigger { model.press = $0 })
        .id(model.pageID)
    }
    .ignoresSafeArea(.container, edges: .horizontal)
    .defaultFocus($outside, true)
    .onChange(of: outside, initial: true) { _, value in model.outside = value }
  }
}

private struct PushTestDetail<Page: View>: View {
  let page: Page
  @State private var pushed = false
  var body: some View {
    Button("媒体库详情") { pushed = true }
      .navigationDestination(isPresented: $pushed) { page }
      .onAppear { pushed = true }
  }
}

private struct FirstEpisodeShelf: View {
  let showsHeader: Bool
  @FocusState private var focus: EpisodeRowFocus?
  @FocusState private var season: Int?
  private let episodes = (0..<19).map {
    MoviePilotEpisode(TmdbEpisode(id: $0, episodeNumber: $0 + 1), season: 4, index: $0)
  }

  var body: some View {
    EpisodeShelf(
      seasons: [1, 4].map { EpisodeSeasonOption(id: $0, title: "第 \($0) 季", number: $0) },
      season: 4, content: .episodes(episodes[...]), groupID: "4", hintedEpisodeID: episodes[16].id,
      showsHeader: showsHeader, hasControls: false, focus: $focus, focusedSeason: $season,
      onSelectSeason: { _ in }, onBrowse: { _ in }
    ) { _ in
      EmptyView()
    } card: { episode, _ in
      EpisodeCard(
        episode: episode, stillURL: nil, stillSize: EpisodeCardLayout.stillSize, loadsImage: false,
        status: .playable, watchProgress: nil, accessibilityStatus: nil,
        onSelect: {}, onPlayPause: {}, onShowDetails: {}, onFocus: nil)
        .focused($focus, equals: .episode(episode.id))
    }
  }
}

private struct EpisodeResumeHost: View {
  @ObservedObject var model: DetailShelfFixture
  @FocusState private var focus: Int?
  private let episodes = (0..<100).map {
    MoviePilotEpisode(TmdbEpisode(id: $0, episodeNumber: $0 + 1), season: 1, index: $0)
  }

  var body: some View {
    VStack {
      Button("行头") {}.focused($focus, equals: -1)
      EpisodeShelfRow(
        episodes: episodes[50..<100],
        focusedEpisodeID: focus.flatMap { $0 < 0 ? nil : episodes[$0].id },
        scrollTargetID: model.resume.map { episodes[$0].id },
        onAnchorChange: { id in model.anchor = id }
      ) { item, _ in
        Button {} label: { Color.blue.frame(width: EpisodeCardLayout.stillSize.width, height: 230) }
          .buttonStyle(.plain)
          .id(item.id)
          .focused($focus, equals: item.index)
          .onAppear { model.mounted[item.index] = item.index - 50 }
          .onDisappear { model.mounted[item.index] = nil }
      }
      .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in model.offset = x }
      .onChange(of: model.request) { _, id in focus = id }
      .onChange(of: focus, initial: true) { _, id in model.actual = id }
    }
    .ignoresSafeArea(.container, edges: .horizontal)
  }
}

private struct DetailShelfHost: View {
  struct Item: Identifiable { let id: Int }
  @ObservedObject var model: DetailShelfFixture
  let width: CGFloat
  @FocusState private var focus: Int?
  @State private var anchor: Int?
  private let items = (0..<150).map(Item.init)

  var body: some View {
    VStack {
      Button("行头") {}.focused($focus, equals: -1)
      FocusedCardScrollView(inset: 81) {
        HStack(spacing: 40) {
          FocusShelfCards(items: items[50..<model.end], anchorID: anchor, width: width) { index, item in
            Button {} label: { Color.blue.frame(width: width, height: 230) }
              .buttonStyle(.plain)
              .focused($focus, equals: item.id)
              .onAppear { model.mounted[item.id] = index }
              .onDisappear { model.mounted[item.id] = nil }
          }
        }
        .padding(.horizontal, 81)
      }
      .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in model.offset = x }
      .onChange(of: model.request) { _, id in focus = id }
      .onChange(of: focus, initial: true) { _, id in
        if let id, id != -1 { anchor = id }
        model.actual = id
      }
    }
    .ignoresSafeArea(.container, edges: .horizontal)
  }
}

private final class FocusDetailURLProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url, let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data("[]".utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

/// 从当前获焦的原生按钮取得真实 action，不直接写详情页的请求状态。
struct FocusedButtonTrigger: PrimitiveButtonStyle {
  let capture: (@escaping () -> Void) -> Void
  func makeBody(configuration: Configuration) -> some View {
    Button { configuration.trigger() } label: {
      configuration.label.background(TriggerReader(configuration: configuration, capture: capture))
    }
    .buttonStyle(.automatic)
  }

  private struct TriggerReader: View {
    @Environment(\.isFocused) private var focused
    let configuration: PrimitiveButtonStyleConfiguration
    let capture: (@escaping () -> Void) -> Void
    var body: some View {
      Color.clear.onChange(of: focused, initial: true) { _, value in
        if value { capture { configuration.trigger() } }
      }
    }
  }
}

@MainActor
private final class SeasonEntryFixture: ObservableObject {
  nonisolated deinit {}
  enum Target {
    case subscribe, play, seasons, episodes, credits

    var row: String? {
      switch self {
      case .subscribe, .play: nil
      case .seasons: "season"
      case .episodes: "episodes"
      case .credits: "credits"
      }
    }
  }

  let seasons: SubscribeSeasonViewModel
  @Published var request: Target?
  @Published var enter = false
  @Published var entryLoading = false
  @Published var keepsShelfEnabled = false
  @Published var disablesFirstRow = false
  @Published var sheet = false
  @Published var placeholderPadding: CGFloat = 0
  let rows = FocusRowScroll()
  var scrollTos: [DetailScrollDestination] = []
  var nativeCreditsTarget = false
  var moving = false
  var scrollTrace: [String] = []
  var collapsedHeight: CGFloat?
  var seasonHeights: [CGFloat] = []
  var realignments: [DetailScrollDestination] = []
  var actual: Target?
  var y: CGFloat = 0

  init(_ seasons: SubscribeSeasonViewModel) {
    self.seasons = seasons
    rows.onScrollToForTesting = { [weak self] id in
      if let target = id.base as? DetailScrollDestination { self?.scrollTos.append(target) }
    }
  }
}

private struct SeasonEntryHost: View {
  @ObservedObject var model: SeasonEntryFixture
  @FocusState private var requested: SeasonEntryFixture.Target?
  @FocusState private var selected: SeasonEntryFixture.Target?
  @FocusState private var inContent: Bool
  @FocusState private var inHero: Bool
  private var rows: FocusRowScroll { model.rows }
  @State private var showing = false
  @State private var seasonHeight: CGFloat?

  private var seasonShelf: some View {
    SubscribeSeasonContentView(
      viewModel: model.seasons, title: showing ? "分季订阅" : nil, loadsImages: false,
      seasonEntry: $model.enter, allowsEpisodeGroupRequests: false)
  }

  var body: some View {
    let empty = model.seasons.seasonInfos.isEmpty
    let layout = DetailContentLayout(
      rows: empty ? ["season", "episodes", "credits"] : ["season", "credits"],
      seasonHeight: seasonHeight, seasonUnavailable: empty && !model.enter && selected != .seasons)
    let collapsed = !showing && layout.seasonUnavailable
    let locksContent = !model.keepsShelfEnabled && !showing && selected != .subscribe && selected != .play
    ScrollViewReader { proxy in
      ScrollView {
        VStack(spacing: 0) {
          HStack {
            Button("分季订阅") { model.enter = true }
              .focused($requested, equals: .subscribe)
              .focused($selected, equals: .subscribe)
            Button("播放") {}
              .focused($requested, equals: .play)
              .focused($selected, equals: .play)
          }
          .padding(.bottom, 20)
          .frame(height: 790, alignment: .bottom)
          .focusSection()
          .focused($inHero)
          .background { rows.pageMarker(DetailScrollDestination.hero) }
          VStack(spacing: 30) {
            if showing {
              Text("分季入口")
                .font(.title2.bold())
                .padding(.bottom, 10)
                .transition(.opacity)
            }
            VStack(spacing: collapsed ? 0 : 30) {
              seasonShelf
                .padding(.bottom, model.placeholderPadding)
                .frame(height: collapsed ? 0 : nil)
                .opacity(collapsed ? 0 : 1)
                .disabled(collapsed || model.disablesFirstRow)
                .accessibilityHidden(collapsed)
                .rowInsertion()
                .focused($selected, equals: .seasons)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                  if collapsed { model.collapsedHeight = height }
                }
                .onGeometryChange(for: CGFloat?.self) { [showing] geometry in
                  showing ? geometry.size.height.rounded() : nil
                } action: { height in
                  if let height { model.seasonHeights.append(height) }
                  seasonHeight = height
                }
              VStack(spacing: 30) {
                if empty {
                  Button("剧集") {}
                    .focused($requested, equals: .episodes)
                    .focused($selected, equals: .episodes)
                    .frame(height: 320)
                }
                Button("演员") {}
                  .focused($requested, equals: .credits)
                  .focused($selected, equals: .credits)
                  .frame(height: 320)
                  .background { rows.pageRowMarker(DetailScrollDestination.row("credits")) }
              }
            }
            .rowInsertionAnimation(RowInsertionKey(rows: Set(layout.rows)))
            .onChange(of: layout) { old, new in
              guard showing, inContent, let name = selected?.row,
                let target = new.realignment(from: old, focusedRow: name) else { return }
              model.realignments.append(target)
              rows.schedule {
                guard inContent, selected?.row == name else { return }
                target.move(rows, proxy: proxy, firstRow: new.firstVisibleRow, reduceMotion: false)
              }
            }
          }
          .disabled(model.entryLoading || locksContent)
          .padding(.top, showing ? 72 : 0)
          .frame(minHeight: 1500, alignment: .top)
          .background { rows.pageMarker(DetailScrollDestination.content) }
          .focused($inContent)
          .animation(DetailScrollDestination.pageAnimation, value: showing)
        }
        .trackingFocusPages(rows)
      }
      .scrollTargetBehavior(MediaDetailEntryScrollTarget(
        holdsHeroAtTop: !showing && !inContent, rows: rows.behavior))
      .onScrollPhaseChange { _, phase in
        model.moving = phase.isScrolling
        model.scrollTrace.append("\(phase) y=\(model.y)")
        rows.phaseChanged(phase)
      }
      .onChange(of: inHero) { _, focused in
        guard focused else { return }
        showing = false
        rows.schedule {
          guard inHero else { return }
          model.scrollTrace.append("头部 native=\(rows.behavior.wasConsumed)")
          DetailScrollDestination.hero.move(rows, proxy: proxy, firstRow: "season", reduceMotion: false)
        }
      }
      .onChange(of: inContent) { _, focused in
        guard focused, !showing else { return }
        showing = true
        rows.schedule {
          guard inContent else { return }
          model.scrollTrace.append("内容 native=\(rows.behavior.wasConsumed)")
          let target: DetailScrollDestination = selected == .credits ? .row("credits") : .content
          target.move(rows, proxy: proxy, firstRow: layout.firstVisibleRow, reduceMotion: false)
        }
      }
      .onChange(of: selected, initial: true) { old, value in
        model.scrollTrace.append("焦点 \(String(describing: value))")
        model.actual = value
        if old == .subscribe && value != .subscribe { model.enter = false }
        if old?.row != nil, let row = value?.row {
          rows.schedule {
            guard inContent, selected == value else { return }
            if value == .credits { model.nativeCreditsTarget = rows.behavior.wasConsumed }
            model.scrollTrace.append("换行 \(row)")
            DetailScrollDestination.row(row).move(rows, proxy: proxy, firstRow: layout.firstVisibleRow, reduceMotion: false)
          }
        }
      }
      .onChange(of: model.request) { _, value in requested = value }
      .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in model.y = y }
    }
    .frame(width: 1500, height: 840)
    .sheet(isPresented: $model.sheet) { Button("订阅") {} }
  }
}

@MainActor
private final class DetailShellFixture: ObservableObject {
  nonisolated deinit {}
  let routeID: UUID
  let handoff = PlaybackFocusHandoff()
  @Published var request: DetailHeaderButton?
  @Published var entry: DetailRowEntry?
  @Published var focusesTab = false
  @Published var accessoryRequest: DetailHeaderAccessory?
  @Published var preferred = DetailHeaderButton.play
  @Published var showsOptions = false
  @Published var visibleRows: [String]?
  @Published var disablesPlay = false
  @Published var foreground = true
  var onPlayFocus: (() -> Void)?
  @Published var ended = 0
  @Published var creditKind = MediaDetailCreditKind.cast
  var focusedCast: Person.ID?
  var canReturnToPlay = true
  var button: DetailHeaderButton?
  var accessory: DetailHeaderAccessory?
  var row: String?
  var isTabFocused = false
  var showsContentPage = false
  var heroFocusCount = 0
  var rowCenters: [String: CGFloat] = [:]

  init(routeID: UUID) { self.routeID = routeID }
}

/// 真实外壳加最少的内容：三个头部按钮、用例给的几行，和一个代替顶部 Tab 栏的按钮。
private struct DetailShellHost<Row: View>: View {
  @ObservedObject var model: DetailShellFixture
  let imageLifecycle: PageImageLifecycle
  let rowNames: [String]
  @ViewBuilder let rowContent: (DetailShellFixture, String, Bool) -> Row
  @State private var showsContentPage = false
  @FocusState private var button: DetailHeaderButton?
  @FocusState private var accessory: DetailHeaderAccessory?
  @FocusState private var row: String?
  @FocusState private var tab: Bool

  var body: some View {
    let names = model.visibleRows ?? rowNames
    DetailPageShell(
      routeID: model.routeID, imageLifecycle: imageLifecycle,
      background: MediaDetailBackgroundRequest(
        configuration: "", backdropURL: nil, posterURLs: [], allowsRequests: true, hasResolvedDetail: true,
        detailFailed: false),
      allowsRequests: true, isHeaderLoading: false, isContentLoading: false, title: "测试影片",
      showsContentPage: $showsContentPage, focusedButton: $button, focusedAccessory: $accessory, focusedRow: $row,
      rowEntry: model.entry, preferredButton: { model.preferred },
      showsPlayButton: !model.disablesPlay, hasPlaybackOptions: model.showsOptions,
      canReturnToPlay: { model.canReturnToPlay },
      contentLayout: { DetailContentLayout(rows: names) },
      onHeroFocus: { model.heroFocusCount += 1 }
    ) {
      HStack {
        Button("搜索") {}.focused($button, equals: .search)
        Button("播放") {}.disabled(model.disablesPlay).focused($button, equals: .play)
        if model.showsOptions {
          Button("播放选项") {}.focused($accessory, equals: .playbackOptions)
        }
        Button("收藏") {}.focused($accessory, equals: .favorite)
      }
    } rows: { page in
      ForEach(names, id: \.self) { name in
        page.row(name) { rowContent(model, name, $0) }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midY } action: { model.rowCenters[name] = $0 }
      }
    }
    .overlay(alignment: .top) { Button("顶部") {}.focused($tab) }
    .environment(\.playbackEndedGeneration, model.ended)
    .environment(\.playbackFocusHandoff, model.handoff)
    .onChange(of: model.request) { _, value in if let value { button = value } }
    .onChange(of: model.focusesTab) { _, value in tab = value }
    .onChange(of: model.accessoryRequest) { _, value in accessory = value }
    .environment(\.scenePhase, model.foreground ? .active : .inactive)
    .onChange(of: button, initial: true) { _, value in
      model.button = value
      if value == .play { model.onPlayFocus?() }
    }
    .onChange(of: accessory) { _, value in model.accessory = value }
    .onChange(of: row) { _, value in model.row = value }
    .onChange(of: tab) { _, value in model.isTabFocused = value }
    .onChange(of: showsContentPage) { _, value in model.showsContentPage = value }
  }
}

private struct DetailShellRow: View {
  let name: String
  @Environment(\.detailRowEntryID) private var entryID
  @FocusState private var isFocused: Bool

  var body: some View {
    Button(name) {}
      .frame(height: 320)
      .focused($isFocused)
      .onChange(of: entryID) { _, id in if id != nil { isFocused = true } }
  }
}

@MainActor
private final class ShelfMotionFixture: ObservableObject {
  @Published var start = false
  @Published var leading: CGFloat = 20
  var focused = false
  var x: CGFloat = 0
  var farthest: CGFloat = 0
}

private struct ShelfMotionHost: View {
  @ObservedObject var model: ShelfMotionFixture
  @FocusState private var focused: Bool
  @State private var position = ScrollPosition(x: 0)

  var body: some View {
    FocusedCardScrollView(focus: "card", position: model.leading) {
      HStack(spacing: 0) {
        Color.clear.frame(width: model.leading)
        Button("焦点卡") {}.focused($focused)
        Color.clear.frame(width: 1800)
      }
    }
    .frame(width: 900, height: 200)
    .scrollPosition($position)
    .onChange(of: focused, initial: true) { _, value in model.focused = value }
    .onChange(of: model.start) { _, _ in
      withAnimation(.linear(duration: 0.45)) { position.scrollTo(x: 600) }
    }
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
      model.x = x
      model.farthest = max(model.farthest, x)
    }
  }
}

@MainActor
private final class RowMotionFixture: ObservableObject {
  @Published var row: Int?
  let height: CGFloat = 200
  var applied: Int?
  var midpoints: [CGFloat] = []
  var scrolling = false

  func center(of row: Int) -> CGFloat { (CGFloat(row) + 0.5) * height }
}

private struct RowMotionHost: View {
  @ObservedObject var model: RowMotionFixture
  let scroll: FocusRowScroll

  init(model: RowMotionFixture, scroll: FocusRowScroll = FocusRowScroll()) {
    self.model = model
    self.scroll = scroll
  }

  var body: some View {
    VStack {
      Button("固定焦点") {}
      ScrollViewReader { proxy in
        ScrollView {
          VStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { index in
              Text("行 \(index)").frame(height: model.height)
                .background { scroll.pageRowMarker(index) }
            }
          }
          .trackingFocusPages(scroll)
        }
        .scrollTargetBehavior(scroll.behavior)
        .frame(height: 540)
        .onChange(of: model.row) { _, target in
          guard let target else { return }
          scroll.schedule {
            model.applied = target
            scroll.move(proxy, to: target, anchor: .center, reduceMotion: false)
          }
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.midY } action: { _, y in
          model.midpoints.append(y)
        }
        .onScrollPhaseChange { _, phase in model.scrolling = phase.isScrolling }
      }
    }
  }
}

@MainActor
private final class InitialFocusFixture: ObservableObject {
  @Published var enabled = false
  @Published var claimed = false
  var applied = false
  var attempts = 0
}

private struct InitialFocusHost: View {
  @ObservedObject var model: InitialFocusFixture
  let hasTarget: Bool
  var focusOnAttempt = 1
  @FocusState private var targetFocused: Bool

  var body: some View {
    VStack {
      Button("原焦点") {}
      if hasTarget {
        Button("目标") {}
          .disabled(!model.enabled)
          .focused($targetFocused)
      }
    }
    .background(InitialFocusAction(
      isEnabled: model.enabled && !model.claimed, contentFocusMatches: targetFocused,
      onContentFocus: { model.claimed = true },
      action: {
        model.attempts += 1
        if hasTarget, model.attempts >= focusOnAttempt { targetFocused = true }
      }
    ))
    .onChange(of: model.enabled) { _, enabled in model.applied = enabled }
  }
}

@MainActor
private final class DeferredFocusFixture: ObservableObject {
  enum Field: Hashable { case serverURL, submit }
  @Published var pending: Field?
  @Published var canSubmit = true
  @Published var isLoading = false
  @Published var submitFocusable = true
  @Published var phase: ScenePhase = .active
  var actual: Field?
  var appliedPhase: ScenePhase?
}

private struct DeferredFocusHost: View {
  @ObservedObject var model: DeferredFocusFixture
  var maximumAttempts = 30
  @FocusState private var focused: DeferredFocusFixture.Field?

  var body: some View {
    VStack(spacing: 20) {
      Button("服务器地址") {}
        .focused($focused, equals: .serverURL)
      Button("登录") {}
        .disabled(!model.canSubmit || !model.submitFocusable)
        .focused($focused, equals: .submit)
    }
    .onChange(of: model.phase, initial: true) { _, phase in model.appliedPhase = phase }
    .onChange(of: focused) { _, value in model.actual = value }
    .deferredFocus($model.pending, focused: $focused, maximumAttempts: maximumAttempts) { target in
      !model.isLoading && (target != .submit || model.canSubmit)
    }
    .environment(\.scenePhase, model.phase)
  }
}

@MainActor
private final class PlaybackFixture: ObservableObject {
  let owner = UUID()
  let handoff = PlaybackFocusHandoff()
  @Published var enabled = false
  @Published var ended = 0
  var actual: String?
  var pending: String?
}

private struct PlaybackHost: View {
  @ObservedObject var model: PlaybackFixture
  @FocusState private var focus: String?
  @State private var restore = PlaybackFocusRestore<String>()

  var body: some View {
    HStack {
      Button("A") {}.focused($focus, equals: "A")
      Button("B") {}.focused($focus, equals: "B")
    }
    .playbackFocusReturn($restore, focused: focus, focus: $focus, isEnabled: model.enabled) {
      guard case .homeMedia(let owner, let id) = $0, owner == model.owner else { return nil }
      return id
    }
    .onChange(of: restore.pending) { _, pending in model.pending = pending }
    .onChange(of: focus) { _, value in model.actual = value }
    .environment(\.playbackEndedGeneration, model.ended)
    .environment(\.playbackFocusHandoff, model.handoff)
  }
}

@MainActor
private final class HomeServerFixture: ObservableObject {
  @Published var server = "A"
}

private struct HomeServerHost: View {
  @ObservedObject var model: HomeServerFixture
  let home: HomeViewModel
  let items: [String: [MediaServerPlayItem]]
  let continuing: Bool

  var body: some View {
    MediaSectionView(
      content: continuing ? .continueWatching : .latest, title: continuing ? "继续观看" : "最近添加",
      items: items[model.server] ?? [], servers: ["A", "B"], selectedServer: $model.server,
      failure: nil, onRetry: {}, isPageActive: false, loadsPageImages: true, viewModel: home)
  }
}

@MainActor
private final class CalendarFixture: ObservableObject {
  var posterURLs: [String: URL] = [:]
  @Published var schedule: SubscriptionCalendarSchedule
  @Published var request: String?
  @Published var showSheet = false
  @Published var alert: String?
  var alertOwnerRemoved = false
  var cardAlertPresented = false
  @Published var phase: ScenePhase = .active
  var appliedPhase: ScenePhase?
  @Published var disabledCard: String?
  var segmentFocused = false
  var focusDescription: String {
    "海报 \(actual ?? "-")，日期 \(selection ?? "-")，分段栏 \(segmentFocused)"
  }
  var selection: String?
  var actual: String?
  var visibleToday: String?
  var firstTomorrow: String?
  var sheetCount = 0
  @Published var ready = false
  init(_ schedule: SubscriptionCalendarSchedule) { self.schedule = schedule }
}

private struct CalendarCardAlert: ViewModifier {
  let requested: Bool
  @State private var presented = false

  func body(content: Content) -> some View {
    content
      .returnsFocus(afterAlert: presented)
      .onChange(of: requested) { _, value in presented = value }
      .alert("取消订阅", isPresented: $presented) { Button("取消", role: .cancel) {} }
  }
}

private struct CalendarHost: View {
  @ObservedObject var model: CalendarFixture
  @FocusState private var requested: String?

  var body: some View {
    VStack {
      Button("订阅分段") {}
        .focused($requested, equals: "segment")
        .onChange(of: requested) { _, id in model.segmentFocused = id == "segment" }
      SubscriptionCalendarView(schedule: model.schedule, isCovered: model.showSheet) { item, loads, selected in
        MediaCard(title: item.id, posterUrl: model.posterURLs[item.id], dimsPoster: !selected,
          loadsImage: loads && !model.posterURLs.isEmpty, action: {}, onFocus: { active in
          if active { model.actual = item.id } else if item.id == model.actual { model.actual = nil }
        })
        .focused($requested, equals: item.id)
        .disabled(model.disabledCard == item.id)
        .modifier(CalendarCardAlert(requested: model.alert == item.id))
        .onDisappear { if item.id == model.alert { model.alertOwnerRemoved = true } }
      }
      .onPreferenceChange(CardAlertPresentedKey.self) { model.cardAlertPresented = $0 }
      .environment(\.scenePhase, model.phase)
      .onChange(of: model.phase) { _, phase in model.appliedPhase = phase }
      .backgroundPreferenceValue(SubscriptionCalendarTitleKey.self) { title in
        Color.clear.onChange(of: title?.month, initial: true) { _, date in model.selection = date }
      }
    }
    .frame(width: 1760)
    .background(PresentationReadyAction(
      isEnabled: !model.ready, requiresNavigationTop: true, action: { model.ready = true }))
    .onChange(of: model.request) { _, id in requested = id }
    .onChange(of: model.schedule, initial: true) { _, schedule in
      model.visibleToday = schedule.today
      model.firstTomorrow = schedule.days.first(where: { $0.date == "2026-12-25" })?.items.first?.id
    }
    .sheet(isPresented: $model.showSheet) { CalendarSheet(model: model) }
  }
}

// 被面板盖住的页面可能等退场才更新。用当前可见的面板确认每次刷新都已送达。
private struct CalendarSheet: View {
  @ObservedObject var model: CalendarFixture

  var body: some View {
    Button("面板") {}
      .onChange(of: model.phase) { _, phase in model.appliedPhase = phase }
      .onChange(of: model.schedule, initial: true) { _, schedule in
        model.sheetCount = schedule.days.reduce(0) { $0 + $1.items.count }
      }
  }
}
