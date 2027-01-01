import SwiftUI
import XCTest

@testable import MoviePilot_TV

final class PlaybackSkipTests: XCTestCase {
  private func resolve(
    _ chapters: [(Double, String?)], markers: [PlaybackMarker] = [], duration: Double = 1440
  ) -> [MediaSegment] {
    let source = ServerMediaSource(
      id: "selected", chapters: chapters.map { ServerChapter(name: $1, startSeconds: $0) }, markers: markers)
    return MediaSegment.resolve(source: source, duration: duration)
  }

  func testTypedMarkersWinIndependentlyAndUseHalfOpenIntervals() {
    let intro = PlaybackMarker(kind: .intro, startSeconds: 0.5, endSeconds: 93)
    let chapters = [(0.0, "Intro"), (90.0, "Part A"), (1300.0, "ED")]
    let result = resolve(chapters, markers: [intro, intro])
    XCTAssertEqual(result, [.intro(start: 0.5, end: 93), .credits(start: 1300)])
    XCTAssertEqual(result.first?.contains(0.5, duration: 1440), true)
    XCTAssertEqual(result.first?.contains(93, duration: 1440), false)
    XCTAssertEqual(result.last?.contains(1440, duration: 1440), false)
    XCTAssertEqual(resolve(chapters, markers: [
      .init(kind: .credits, startSeconds: 1340, endSeconds: nil),
      .init(kind: .credits, startSeconds: 1320, endSeconds: nil),
    ]), [.intro(start: 0, end: 90), .credits(start: 1320)])
  }

  @MainActor
  func testSegmentMarksStayNeutralAndVisibleOnThePlaybackTrack() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    let positions = [0, 50, 150, 250]
    func track(_ scheme: ColorScheme, at seconds: Int) -> some View {
      let marks: [MediaSegment] = [.intro(start: seconds == 0 ? 0 : 100, end: 200), .credits(start: 900)]
      return ProgressView(value: Double(seconds) / 1000)
        .progressViewStyle(CapsuleProgressViewStyle(cornerStyle: .round, segments: marks, fileDuration: 1000))
        .frame(width: 1000, height: 14)
        .foregroundStyle(.primary)
        .frame(width: 1080, height: 60)
        .background(scheme == .dark ? Color.black : Color.white)
        .colorScheme(scheme)
    }
    let view = VStack(spacing: 0) {
      ForEach(positions, id: \.self) { track(.dark, at: $0) }
      ForEach(positions, id: \.self) { track(.light, at: $0) }
    }
    window.rootViewController = UIHostingController(rootView: view)
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(400))
    let bounds = window.bounds
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard
    let size = CGSize(width: 1080, height: CGFloat(positions.count * 2 * 60))
    let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      let frame = bounds.offsetBy(dx: size.width / 2 - bounds.midX, dy: size.height / 2 - bounds.midY)
      window.drawHierarchy(in: frame, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: image)
    attachment.name = "PlaybackSegmentMarks"
    attachment.lifetime = .keepAlways
    add(attachment)
    let bitmap = try XCTUnwrap(image.cgImage)
    let data = try XCTUnwrap(bitmap.dataProvider?.data)
    let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
    guard bitmap.bitsPerPixel == 32 else { return XCTFail("需要 32 位图像采样") }
    // 轨道宽 1000，每秒对应 1 pt。分别在片头前、中、后检查未播区的独立圆点和已播区的连续填充。
    for (index, position) in (positions + positions).enumerated() {
      let row = (30 + index * 60) * bitmap.bytesPerRow
      func green(_ second: Int) -> Int { Int(bytes[row + (40 + second) * 4 + 1]) }
      let background = green(300)
      let played = green(30)
      if position == 0 {
        XCTAssertLessThan(abs(green(3) - background), 25, "零点开场不应在轨道左端留下圆点")
      } else {
        XCTAssertGreaterThan(abs(played - background), 25)
      }
      for second in position == 0 ? [200, 900] : [100, 200, 900] {
        let offset = row + (40 + second) * 4
        let center = green(second)
        XCTAssertGreaterThan(abs(center - background), 25)
        XCTAssertLessThan(abs(Int(bytes[offset]) - center), 30)
        XCTAssertLessThan(abs(Int(bytes[offset + 2]) - center), 30)
        let adjacent = second < position ? played : background
        XCTAssertLessThan(abs(green(second - 6) - adjacent), 20)
        XCTAssertLessThan(abs(green(second + 6) - adjacent), 20)
      }
    }
  }

  func testPromptWindowClampsAtZeroAndDoesNotChangeServerBoundaries() {
    let intro = MediaSegment.intro(start: 0.5, end: 90.5)
    XCTAssertTrue(intro.offersAction(at: 0, duration: 1440))
    XCTAssertFalse(intro.contains(0, duration: 1440))
    XCTAssertFalse(intro.offersAction(at: 88.5, duration: 1440))
    XCTAssertTrue(intro.contains(88.5, duration: 1440))
    for length in [1.0, 2.0] {
      let short = MediaSegment.intro(start: 90, end: 90 + length)
      XCTAssertFalse(short.offersAction(at: 88, duration: 1440))
      XCTAssertFalse(short.offersAction(at: 90, duration: 1440))
    }
    let credits = MediaSegment.credits(start: 1320)
    XCTAssertFalse(credits.offersAction(at: 1318, duration: 1440))
    XCTAssertFalse(credits.offersAction(at: 1319.99, duration: 1440))
    XCTAssertTrue(credits.offersAction(at: 1320, duration: 1440))
    XCTAssertTrue(credits.offersAction(at: 1439.9, duration: 1440))
    XCTAssertFalse(credits.offersAction(at: 1440, duration: 1440))
  }

  func testTooShortMarkersDoNotHideUsableChapters() {
    for end in [11.0, 12.0] {
      let marker = PlaybackMarker(kind: .intro, startSeconds: 10, endSeconds: end)
      XCTAssertEqual(resolve([], markers: [marker]), [])
      XCTAssertEqual(resolve([(20, "OP"), (110, "正片")], markers: [marker]), [.intro(start: 20, end: 110)])
    }
    XCTAssertEqual(resolve([], markers: [.init(kind: .intro, startSeconds: 10, endSeconds: 12.5)]),
      [.intro(start: 10, end: 12.5)])
  }

  func testStrmAssistantPairsOnlyItsOwnMarkersAcrossOrdinaryChapters() {
    XCTAssertEqual(resolve([(182, "IntroEnd#SA"), (92, "IntroStart#SA"), (1320, "CreditsStart#SA")]),
      [.intro(start: 92, end: 182), .credits(start: 1320)])
    XCTAssertEqual(resolve([(0, "IntroStart#sa"), (12, "Chapter 1"), (50, "Part A"), (90, "IntroEnd#SA")]),
      [.intro(start: 0, end: 90)])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (90, "正片"), (1300, "CreditsStart#SA")]), [.credits(start: 1300)])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (90, "IntroEnd")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart"), (90, "IntroEnd#SA")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (301, "IntroEnd#SA")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (60, "IntroEnd#SA"), (90, "IntroStart#SA"), (150, "IntroEnd#SA")]), [])
    XCTAssertEqual(resolve([(0, "OP#SA"), (90, "正片"), (1300, "ED#SA")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (90, "IntroEnd#SA"), (90, "片尾")]), [])
  }

  func testStrmAssistantWinsOverNearbyOPAndEarlierED() {
    for op in [89.5, 91.5] {
      let chapters: [(Double, String?)] = [
        (90, "IntroStart#SA"), (op, "OP"), (180, "IntroEnd#SA"), (181, "Part A"),
        (1260, "ED"), (1320, "CreditsStart#SA"),
      ]
      XCTAssertEqual(resolve(chapters), [.intro(start: 90, end: 180), .credits(start: 1320)])
      XCTAssertEqual(resolve(chapters, markers: [.init(kind: .intro, startSeconds: 88, endSeconds: 178)]),
        [.intro(start: 88, end: 178), .credits(start: 1320)])
      XCTAssertEqual(resolve(chapters, markers: [.init(kind: .credits, startSeconds: 1340, endSeconds: nil)]),
        [.intro(start: 90, end: 180), .credits(start: 1340)])
    }
  }

  func testStrmAssistantSharesTimestampsWithNamesButRejectsOppositeRoles() {
    let chapters: [(Double, String?)] = [
      (0, "Prologue"), (0, "IntroStart#SA"), (90, "IntroEnd#SA"), (90, "Part A"),
      (1320, "Epilogue"), (1320, "CreditsStart#SA"),
    ]
    XCTAssertEqual(resolve(chapters), [.intro(start: 0, end: 90), .credits(start: 1320)])
    XCTAssertEqual(resolve(chapters.reversed()), [.intro(start: 0, end: 90), .credits(start: 1320)])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (0, "ED"), (90, "IntroEnd#SA")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (90, "IntroEnd#SA"), (90, "OP")]), [])
    XCTAssertEqual(resolve([(1300, "IntroEnd#SA"), (1300, "CreditsStart#SA")]), [])
    XCTAssertEqual(resolve([(1300, "OP"), (1300, "CreditsStart#SA")]), [])
    XCTAssertEqual(resolve([(1300, "ED"), (1300, "Epilogue")]), [])
  }

  func testStrmAssistantFallsBackIndependentlyWithoutMixingEndpoints() {
    let ordinary: [(Double, String?)] = [(10, "OP"), (80, "Part A"), (1300, "ED")]
    XCTAssertEqual(resolve(ordinary + [(0, "IntroStart#SA"), (1320, "CreditsStart#SA")]),
      [.intro(start: 10, end: 80), .credits(start: 1320)])
    XCTAssertEqual(resolve(ordinary + [(0, "IntroStart#SA"), (90, "IntroEnd#SA"), (15, "CreditsStart#SA")]),
      [.intro(start: 0, end: 90), .credits(start: 1300)])
    XCTAssertEqual(resolve(ordinary + [
      (0, "IntroStart#SA"), (90, "IntroEnd#SA"), (110, "IntroStart#SA"), (180, "IntroEnd#SA"),
    ]), [.intro(start: 10, end: 80), .credits(start: 1300)])
    XCTAssertEqual(resolve([(0, "OP"), (90, "IntroEnd#SA")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart#SA"), (90, "IntroEnd#SA"), (91, "IntroEnd#SA"),
      (1250, "CreditsStart#SA"), (1330, "CreditsStart#SA")]), [.intro(start: 0, end: 90), .credits(start: 1250)])
  }

  func testInvalidAmbiguousOrOverlappingMarkersCannotTrigger() {
    XCTAssertEqual(resolve([], markers: [
      .init(kind: .intro, startSeconds: 0, endSeconds: nil),
      .init(kind: .intro, startSeconds: 20, endSeconds: 20),
      .init(kind: .intro, startSeconds: -1, endSeconds: 120),
      .init(kind: .intro, startSeconds: 0, endSeconds: 1440),
      .init(kind: .credits, startSeconds: .nan, endSeconds: nil),
      .init(kind: .credits, startSeconds: 300, endSeconds: nil),
    ]), [])
    XCTAssertEqual(resolve([], markers: [
      .init(kind: .intro, startSeconds: 0, endSeconds: 90),
      .init(kind: .intro, startSeconds: 100, endSeconds: 190),
    ]), [])
    XCTAssertEqual(resolve([], markers: [
      .init(kind: .intro, startSeconds: 50, endSeconds: 1320),
      .init(kind: .credits, startSeconds: 1300, endSeconds: nil),
    ]), [])
    XCTAssertEqual(resolve([(0, "Intro"), (90, "正片")], duration: .infinity), [])
  }

  func testMPDoesNotTurnOrphanIntroFollowedByAutomaticChapterIntoSkip() {
    for next in [nil, "", "Chapter 2", "CHAPTER 02", "00:05:00", "章节 2"] {
      XCTAssertEqual(resolve([(0, "Chapter 1"), (92, "Intro"), (300, next), (310, "Part A")]), [])
    }
    XCTAssertEqual(resolve([(0, "OP"), (0, "序幕"), (90, "正文")]), [])
    XCTAssertEqual(resolve([(0, "OP"), (90, "正文"), (120, "OP"), (210, "正文")]), [])
    XCTAssertEqual(resolve([(0, "OP"), (301, "正文"), (400, "ED")]), [])
    XCTAssertEqual(resolve([(0, "OP"), (90, "ED")]), [])
    XCTAssertEqual(resolve([(0, "OP")]), [])
    XCTAssertEqual(resolve([(0, "Intro Start"), (90, "正片")]), [])
    XCTAssertEqual(resolve([(0, "IntroStart"), (90, "Intro End"), (1300, "CreditsStart")]),
      [.intro(start: 0, end: 90), .credits(start: 1300)])
  }

  func testNumberedNamesAndEquivalentMarkersAtSameTime() {
    for name in ["01 OP", "[01] OP", "(01) OP"] {
      XCTAssertEqual(resolve([(0, name), (90, "Part A")]), [.intro(start: 0, end: 90)])
    }
    XCTAssertEqual(resolve([
      (90, "OP"), (90, "Intro"), (180, "Intro End"), (180, "Part A"), (1300, "ED"), (1300, "Credits"),
    ]), [.intro(start: 90, end: 180), .credits(start: 1300)])
    XCTAssertEqual(resolve([(0, "Intro Start"), (90, "Intro End"), (90, "Part A")]), [.intro(start: 0, end: 90)])
    XCTAssertEqual(resolve([(0, "Intro"), (90, "Part A"), (90, "Part B")]), [])
    XCTAssertEqual(resolve([(0, "OP"), (0, "ED"), (90, "Part A")]), [])
    XCTAssertEqual(resolve([(0, "OP"), (0, "IntroStart"), (90, "Part A")]), [])
    XCTAssertEqual(resolve([(0, "OP"), (90, "[02] Chapter 2")]), [])
  }

  /// 被打断后只补完剩下的时间，显示满 5 秒后不再自动出现；呼出控制条或换了文件才重新计时。
  @MainActor
  func testHintShowsForFiveSecondsInTotalUntilControlsAreRevealed() {
    let hint = SegmentHintTimer()
    let intro = MediaSegmentObserver.Action(generation: 1, segment: .intro(start: 0, end: 90))
    let credits = MediaSegmentObserver.Action(generation: 1, segment: .credits(start: 1300))
    let now = ContinuousClock.now
    XCTAssertFalse(hint.accepts(intro, at: now))
    hint.offer(intro, at: now)
    XCTAssertEqual(hint.show(intro, at: now), .seconds(5))
    XCTAssertTrue(hint.accepts(intro, at: now))
    XCTAssertFalse(hint.accepts(credits, at: now))

    hint.offer(nil, at: now + .seconds(2))
    XCTAssertNil(hint.visible)
    XCTAssertFalse(hint.accepts(intro, at: now + .seconds(2)), "被跳转打断不留宽限")
    hint.offer(intro, at: now + .seconds(3))
    XCTAssertEqual(hint.show(intro, at: now + .seconds(3)), .seconds(3))
    hint.expire(at: now + .seconds(6))
    XCTAssertNil(hint.visible)
    XCTAssertTrue(hint.accepts(intro, at: now + .milliseconds(6400)))
    XCTAssertFalse(hint.accepts(intro, at: now + .milliseconds(6500)))

    hint.offer(nil, at: now + .seconds(7))
    hint.offer(intro, at: now + .seconds(8))
    XCTAssertEqual(hint.show(intro, at: now + .seconds(8)), .zero)
    hint.expire(at: now + .seconds(8))
    hint.offer(credits, at: now + .seconds(9))
    XCTAssertEqual(hint.show(credits, at: now + .seconds(9)), .seconds(5), "片头和片尾分开计时")
    hint.offer(intro, at: now + .milliseconds(13500))
    hint.offer(credits, at: now + .seconds(14))
    XCTAssertEqual(hint.show(credits, at: now + .seconds(14)), .zero, "剩不到 1 秒就不再补")

    hint.rearm()
    XCTAssertEqual(hint.show(credits, at: now + .seconds(15)), .seconds(5))
    let next = MediaSegmentObserver.Action(generation: 2, segment: intro.segment)
    hint.expire(at: now + .seconds(20))
    hint.offer(next, at: now + .seconds(21))
    XCTAssertEqual(hint.show(next, at: now + .seconds(21)), .seconds(5))
    hint.offer(nil)
  }

  @MainActor
  func testHintRearmRestartsOnlyTheVisibleSegmentAndInterruptUsesTheNewStart() {
    let hint = SegmentHintTimer()
    let intro = MediaSegmentObserver.Action(generation: 1, segment: .intro(start: 0, end: 90))
    let credits = MediaSegmentObserver.Action(generation: 1, segment: .credits(start: 1300))
    let now = ContinuousClock.now
    hint.offer(intro, at: now)
    hint.show(intro, at: now)
    hint.expire(at: now + .seconds(5))
    hint.offer(nil, at: now + .milliseconds(5100))
    XCTAssertFalse(hint.accepts(intro, at: now + .milliseconds(5200)))
    hint.rearm(at: now + .seconds(6))
    hint.offer(credits, at: now + .seconds(7))
    hint.show(credits, at: now + .seconds(7))
    hint.rearm(at: now + .seconds(11))
    XCTAssertEqual(hint.visible, credits)
    hint.offer(nil, at: now + .seconds(12))
    hint.offer(credits, at: now + .seconds(13))
    XCTAssertEqual(hint.show(credits, at: now + .seconds(13)), .seconds(4))
    hint.expire(at: now + .seconds(17))
    hint.rearm(at: now + .milliseconds(17100))
    XCTAssertFalse(hint.accepts(credits, at: now + .milliseconds(17110)))
    hint.offer(intro, at: now + .seconds(18))
    XCTAssertEqual(hint.show(intro, at: now + .seconds(18)), .zero)
    hint.offer(nil)
  }

  @MainActor
  func testHintRearmCancelsThePreviousExpiration() async throws {
    let hint = SegmentHintTimer()
    let intro = MediaSegmentObserver.Action(generation: 1, segment: .intro(start: 0, end: 90))
    hint.offer(intro)
    defer { hint.offer(nil) }
    hint.show(intro)
    hint.rearm(at: .now - .milliseconds(4800))
    try await Task.sleep(for: .milliseconds(50))
    hint.rearm()
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(hint.visible, intro)
    hint.offer(nil)
    hint.offer(intro)
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(hint.visible, intro)
  }

  func testUnorderedServerNamesAndDuplicateTimestamps() {
    for name in ["ＯＰ", "01. OP", "Opening Credits", "オープニング", "片头曲"] {
      let result = resolve([(90, "Part A"), (0, "Chapter 1"), (0, name), (1310, "エンディング")])
      XCTAssertEqual(result, [.intro(start: 0, end: 90), .credits(start: 1310)])
    }
  }
}
