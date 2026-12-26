import Combine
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
    XCTAssertEqual(loaded.realignment(from: loading, focusedRow: "episodes"), .row("episodes"))
    XCTAssertEqual(loading.realignment(from: loaded, focusedRow: "credits"), .row("credits"))
    XCTAssertNil(loaded.realignment(from: loading, focusedRow: "season"))
    XCTAssertEqual(empty.firstVisibleRow, "episodes")
    XCTAssertEqual(empty.realignment(from: loading, focusedRow: "episodes"), .row("episodes"))
    XCTAssertEqual(loading.realignment(from: empty, focusedRow: "episodes"), .row("episodes"))
    XCTAssertNil(empty.realignment(from: loading, focusedRow: "credits"))
    XCTAssertNil(loaded.realignment(from: loaded, focusedRow: "episodes"))
  }

  func testRapidMovesAndLongGapsDoNotQueueDateAnimations() {
    XCTAssertTrue(SubscriptionCalendarLayout.animatesMove(distance: 148, elapsed: nil))
    XCTAssertTrue(SubscriptionCalendarLayout.animatesMove(distance: 182, elapsed: .milliseconds(310)))
    XCTAssertFalse(SubscriptionCalendarLayout.animatesMove(distance: 148, elapsed: .milliseconds(80)))
    XCTAssertFalse(SubscriptionCalendarLayout.animatesMove(distance: 1062, elapsed: .seconds(1)))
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

  private func presentationProbe(in controller: UIViewController) -> PresentationReadyAction.Controller? {
    if let action = controller as? PresentationReadyAction.Controller { return action }
    for child in controller.children {
      if let action = presentationProbe(in: child) { return action }
    }
    return nil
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

  func testCalendarKeepsDistanceBetweenWeeksWhenBothScrollTargetsAreAtTheEnd() throws {
    typealias Layout = SubscriptionCalendarLayout
    let first = "2026-12-26", next = "2027-01-02"
    let schedule = try schedule(dates: [first, next])
    XCTAssertEqual(Layout.stripOffset(of: first, in: schedule), Layout.stripOffset(of: next, in: schedule))
    let distance = Layout.stripLocation(of: next, in: schedule).start - Layout.stripLocation(of: first, in: schedule).start
    XCTAssertEqual(distance, Layout.weekWidth + Layout.weekSpacing)
    XCTAssertFalse(Layout.animatesMove(distance: distance, elapsed: nil))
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
    _ content: Content, run: (UIWindow) async throws -> Void
  ) async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView:
      NavigationStack { content }
        .environmentObject(APIService.isolatedTestingInstance())
        .environment(\.scenePhase, .active))
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await wait { UIFocusSystem.focusSystem(for: window)?.focusedItem != nil }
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
    try await wait { focusFrame(in: window).map { isVisible($0, in: window) } == true }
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
        if hasTarget { targetFocused = true }
      }
    ))
    .onChange(of: model.enabled) { _, enabled in model.applied = enabled }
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
private final class CalendarFixture: ObservableObject {
  @Published var schedule: SubscriptionCalendarSchedule
  @Published var request: String?
  @Published var showSheet = false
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

private struct CalendarHost: View {
  @ObservedObject var model: CalendarFixture
  @FocusState private var requested: String?

  var body: some View {
    VStack {
      Button("订阅分段") {}
        .focused($requested, equals: "segment")
        .onChange(of: requested) { _, id in model.segmentFocused = id == "segment" }
      SubscriptionCalendarView(schedule: model.schedule, isCovered: model.showSheet) { item, _, selected in
        MediaCard(title: item.id, dimsPoster: !selected, loadsImage: false, action: {}, onFocus: { active in
          if active { model.actual = item.id } else if item.id == model.actual { model.actual = nil }
        })
        .focused($requested, equals: item.id)
        .disabled(model.disabledCard == item.id)
      }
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
