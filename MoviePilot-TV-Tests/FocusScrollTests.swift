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
    scroll.behavior.prepare(center: 1258)
    XCTAssertFalse(behavior.wasConsumed)
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400), 778)
    XCTAssertTrue(scroll.behavior.wasConsumed)
    XCTAssertNil(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400))
    scroll.behavior.prepare(center: 210)
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400), 0)
    scroll.behavior.prepare(center: 4150)
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 4400), 3440)
    scroll.behavior.prepare(center: 550)
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 960, contentHeight: 700), 0)
  }

  func testRapidFocusReversalReplacesNativeTargetAndExitDropsIt() {
    let scroll = FocusRowScroll()
    let behavior = scroll.behavior
    scroll.behavior.prepare(center: 2010)
    scroll.behavior.prepare(center: 1570)
    XCTAssertEqual(behavior.takeOffset(viewportHeight: 1080, contentHeight: 4100), 1030)
    scroll.behavior.prepare(center: 2010)
    scroll.cancel()
    XCTAssertNil(behavior.takeOffset(viewportHeight: 1080, contentHeight: 4100))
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

  func testLibraryGridKeepsPreviousLineAvailableWhenLastLineComesIntoView() async throws {
    let server = MediaLibraryServer(name: "测试", destination: PlaybackServer.Destination())
    let libraries = try (1...4).map { index in
      let data = Data(#"{"id":"\#(index)","name":"库\#(index)"}"#.utf8)
      return MediaLibrary(server: server, info: try JSONDecoder().decode(MediaServerLibrary.self, from: data))
    }
    let model = LibraryGridFixture()
    try await withWindow(LibraryGridHost(libraries: libraries, model: model)) { window in
      try await wait { model.mounted.contains("4") }
      model.request = "4"
      try await wait { model.actual == "4" && model.y > MediaLibraryCard.size.height }
      try await assertVisible(in: window)
      XCTAssertEqual(model.mounted, ["1", "2", "3", "4"], "末排只有一张时，上面一排仍能接住快速上移")
      model.request = "1"
      try await wait { model.actual == "1" && model.y < 1 }
      try await assertVisible(in: window)
    }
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

  func testEpisodeWindowLandsOnResumeTargetWithinSecondPageAndKeepsBothNeighbors() async throws {
    let model = DetailShelfFixture(end: 100)
    let width = EpisodeCardLayout.stillSize.width
    try await withWindow(DetailShelfHost(model: model, width: width)) { window in
      model.request = -1
      try await wait { model.actual == -1 && model.mounted[50] == 0 }
      XCTAssertNil(model.mounted[82], "远处的单集不应全部挂载")
      model.resume = 82
      try await wait("续播偏移 \(model.offset)，焦点 \(String(describing: model.actual))，已挂载 \(model.mounted.keys.sorted())") {
        abs(model.offset - 32 * (width + EpisodeCardLayout.spacing)) < 1
      }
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

@MainActor
private final class LibraryGridFixture: ObservableObject {
  @Published var request: String?
  var actual: String?
  var mounted: Set<String> = []
  var y: CGFloat = 0
}

private struct LibraryGridHost: View {
  let libraries: [MediaLibrary]
  @ObservedObject var model: LibraryGridFixture
  @FocusState private var focused: String?

  var body: some View {
    ScrollView {
      MediaLibraryCardRows(libraries: libraries) { library in
        MediaLibraryCard(library: library, showsServerName: false) {}
          .focused($focused, equals: library.info.id)
          .onAppear { model.mounted.insert(library.info.id) }
          .onDisappear { model.mounted.remove(library.info.id) }
      }
    }
    // 独立测试窗口没有 tvOS 左右安全区，按三列实际宽度居中；高度只露出一排。
    .frame(
      width: DetailExpansionGridLayout.width(
        columnWidth: MediaLibraryCard.size.width, columnCount: MediaLibraryCard.columnCount),
      height: MediaLibraryCard.size.height + 20
    )
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in model.y = y }
    .onChange(of: model.request) { _, id in focused = id }
    .onChange(of: focused) { _, id in model.actual = id }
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
  @Published var request: Int?
  var actual: Int?
  var mounted: [Int: Int] = [:]
  var offset: CGFloat = 0

  init(end: Int) { self.end = end }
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
      ScrollViewReader { proxy in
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
        .onChange(of: model.resume) { _, id in
          guard let id else { return }
          anchor = id
          Task { @MainActor in
            proxy.scrollTo(id, anchor: EpisodeCardLayout.leadingScrollAnchor(cardWidth: width))
          }
        }
        .onChange(of: model.request) { _, id in focus = id }
        .onChange(of: focus, initial: true) { _, id in
          if let id, id != -1 { anchor = id }
          model.actual = id
        }
      }
    }
    .ignoresSafeArea(.container, edges: .horizontal)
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
  @State private var scroll = FocusRowScroll()

  var body: some View {
    VStack {
      Button("固定焦点") {}
      ScrollViewReader { proxy in
        ScrollView {
          VStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { index in
              Text("行 \(index)").frame(height: model.height)
                .background { scroll.rowMarker(index) }
            }
          }
          .background(scroll.trackedContentMarker)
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
