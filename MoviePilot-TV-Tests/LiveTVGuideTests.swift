import Foundation
import XCTest

@testable import MoviePilot_TV

/// 节目单的时间轴、每行怎么切格子，以及上下左右移动时瞄准哪个时间。
@MainActor
final class LiveTVGuideTests: XCTestCase {
  nonisolated deinit {}

  private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return calendar
  }()

  private func time(_ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: hour, minute: minute))!
  }

  private func program(_ title: String, _ start: Date, _ end: Date) -> LiveTVProgram {
    LiveTVProgram(title: title, subtitle: nil, overview: nil, category: nil, start: start, end: end)
  }

  private func axis(now: Date, until end: Date? = nil) -> LiveGuideAxis {
    LiveGuideAxis(now: now, guideEnd: end, calendar: calendar)
  }

  func testLogoFallbackKeepsChannelNumberAndLocalName() {
    XCTAssertEqual(LiveTVLogo.initials("CCTV-5+ 体育赛事"), "5+")
    XCTAssertEqual(LiveTVLogo.initials("CCTV4K"), "4K")
    XCTAssertEqual(LiveTVLogo.initials("cctv-4k"), "4K")
    XCTAssertEqual(LiveTVLogo.initials("cetv1"), "1")
    XCTAssertEqual(LiveTVLogo.initials("广东卫视"), "广东")
    XCTAssertNil(LiveTVLogo.initials("  "))
  }

  func testAxisStartsAtCurrentHalfHourAndFollowsGuideLength() {
    let short = axis(now: time(19, 47))
    XCTAssertEqual(short.start, time(19, 30))
    XCTAssertEqual(short.end, time(22, 30), "没有节目单时占满一屏就够")
    XCTAssertEqual(axis(now: time(10, 10), until: time(20, 5)).end, time(20, 30))
    let long = axis(now: time(10), until: time(10).addingTimeInterval(7 * 86400))
    XCTAssertEqual(long.end.timeIntervalSince(long.start), LiveGuideAxis.span)
    XCTAssertEqual(CGFloat(long.slots.count) * LiveGuideMetrics.slotWidth, long.totalWidth)
    XCTAssertEqual(long.date(atX: long.x(for: time(12, 15))), time(12, 15))
  }

  func testRowWithoutGuideIsSplitIntoSteps() {
    let axis = axis(now: time(19, 40))
    let cells = LiveGuideRowMath.cells(for: [], axis: axis)
    XCTAssertGreaterThan(cells.count, 1)
    XCTAssertEqual(cells.first?.range.start, axis.start)
    XCTAssertEqual(cells.last?.range.end, axis.end)
    XCTAssertTrue(zip(cells, cells.dropFirst()).allSatisfy { $0.range.end == $1.range.start })
  }

  func testRowFillsGapsAndDropsCoveredPrograms() {
    let axis = axis(now: time(19), until: time(23))
    let cells = LiveGuideRowMath.cells(
      for: [
        program("早就开始", time(18), time(20)), program("被盖住", time(19), time(19, 30)),
        program("后一个", time(21), time(22)),
      ], axis: axis)
    XCTAssertEqual(cells.compactMap(\.program?.title), ["早就开始", "后一个"])
    let spans = LiveGuideRowMath.spans(cells, axis: axis)
    XCTAssertEqual(spans.first?.x, 0, "已经开始的节目从左边缘画起")
    XCTAssertEqual(spans.last?.maxX, axis.totalWidth)
    XCTAssertTrue(zip(spans, spans.dropFirst()).allSatisfy { abs($0.maxX - $1.x) < 0.5 }, "空档都补上了")
  }

  func testVerticalMoveLandsOnSameTime() {
    let axis = axis(now: time(19), until: time(23))
    let cells = LiveGuideRowMath.cells(
      for: [program("甲", time(19), time(20)), program("乙", time(20), time(23))], axis: axis)
    XCTAssertEqual(LiveGuideRowMath.index(coveringOrNearest: time(19, 59), in: cells), 0)
    XCTAssertEqual(LiveGuideRowMath.index(coveringOrNearest: time(20), in: cells), 1)
    XCTAssertEqual(LiveGuideRowMath.index(coveringOrNearest: time(20).addingTimeInterval(-0.4), in: cells), 0)
    XCTAssertNil(LiveGuideRowMath.index(coveringOrNearest: time(20), in: []))
  }

  func testAnchorStaysLiveUntilUserPicksLaterTime() {
    let now = time(19, 40)
    XCTAssertEqual(LiveGuideAnchor.focused(start: time(19), visibleStart: time(19, 30), now: now), .live)
    XCTAssertEqual(LiveGuideAnchor.focused(start: time(21), visibleStart: time(19, 30), now: now), .at(time(21)))
    XCTAssertEqual(
      LiveGuideAnchor.focused(start: time(20), visibleStart: time(22), now: now), .at(time(22)), "只露出后半截的节目取屏幕左边缘")
    XCTAssertEqual(LiveGuideAnchor.at(time(19)).resolved(now: now), now, "选的时间过去了就回到现在")
  }

  func testEntryFromTabCorrectsLandingWithoutOverridingDirectionalNavigation() {
    XCTAssertTrue(LiveGuideViewController.shouldRestoreAnchor(heading: .down, isFirstEntry: true, isReturning: false))
    XCTAssertFalse(LiveGuideViewController.shouldRestoreAnchor(heading: .right, isFirstEntry: true, isReturning: false))
    XCTAssertTrue(LiveGuideViewController.shouldRestoreAnchor(heading: [], isFirstEntry: false, isReturning: true))
    XCTAssertFalse(LiveGuideViewController.shouldRestoreAnchor(heading: .down, isFirstEntry: false, isReturning: true))
  }

  func testOnlyHorizontalMovesInGridChangeAnchor() {
    func sets(_ heading: UIFocusHeading, isRedirect: Bool = false, cameFromGrid: Bool = true) -> Bool {
      LiveGuideViewController.moveSetsAnchor(heading: heading, isRedirect: isRedirect, cameFromGrid: cameFromGrid)
    }
    XCTAssertTrue(sets(.right))
    XCTAssertTrue(sets(.left))
    XCTAssertFalse(sets(.down))
    XCTAssertFalse(sets([]))
    XCTAssertFalse(sets(.right, isRedirect: true))
    XCTAssertFalse(sets(.right, cameFromGrid: false))
  }

  // MARK: 直播进度条

  func testRailSpansProgramOnScreen() {
    let programs = [
      program("新闻", time(19), time(19, 30)), program("天气", time(19, 30), time(20)),
    ]
    let live = LiveTVRail(programs: programs, position: time(19, 45), depth: 5 * 60, now: time(19, 45))
    XCTAssertEqual(live.start, time(19, 30))
    XCTAssertEqual(live.end, time(20))
    XCTAssertEqual(live.playhead, 0.5)
    XCTAssertEqual(live.liveEdge, 0.5, "后半段还没播")
    XCTAssertEqual(live.availableFrom, 1.0 / 3, accuracy: 0.001)
    XCTAssertEqual(live.date(at: 0.5), time(19, 45))

    let earlier = LiveTVRail(programs: programs, position: time(19, 15), depth: 40 * 60, now: time(19, 45))
    XCTAssertEqual(earlier.start, time(19), "倒退到上一个节目，进度条换成那个节目")
    XCTAssertEqual(earlier.playhead, 0.5)
    XCTAssertEqual(earlier.liveEdge, 1)
  }

  func testRailWithoutGuideShowsLastHalfHour() {
    let rail = LiveTVRail(programs: [], position: time(19, 30), depth: 20 * 60, now: time(19, 45))
    XCTAssertEqual(rail.start, time(19, 15))
    XCTAssertEqual(rail.playhead, 0.5)
    XCTAssertEqual(rail.liveEdge, 1)
    XCTAssertEqual(rail.availableFrom, 1.0 / 3, accuracy: 0.001)
  }

  func testScrollStopsWithPreviousRowPeeking() {
    func resting(_ y: CGFloat, rows: CGFloat = 20) -> CGFloat {
      LiveGuideRowMath.restingOffset(y, rowHeight: 100, peek: 50, contentHeight: rows * 100, viewport: 780)
    }
    XCTAssertEqual(resting(-30), 0)
    XCTAssertEqual(resting(0), 0)
    XCTAssertEqual(resting(20), 0)
    XCTAssertEqual(resting(30), 50)
    XCTAssertEqual(resting(175), 150)
    // 翻到底时上面同样露出一点，最后一行整行露出来。
    XCTAssertEqual(resting(5000), 1250)
    XCTAssertEqual(resting(60, rows: 7), 0)
    XCTAssertEqual(resting(60, rows: 8), 50)
  }

  func testRevealsProgramShowingOnlyItsEdge() throws {
    let long = LiveGuideSpan(x: 0, width: 1000)
    XCTAssertNil(LiveGuideRowMath.offsetToReveal(long, offset: 200, viewport: 800, minimumVisible: 200, maxOffset: 5000))
    let offset = try XCTUnwrap(
      LiveGuideRowMath.offsetToReveal(long, offset: 950, viewport: 800, minimumVisible: 200, maxOffset: 5000))
    XCTAssertLessThan(offset, 950)
  }
}
