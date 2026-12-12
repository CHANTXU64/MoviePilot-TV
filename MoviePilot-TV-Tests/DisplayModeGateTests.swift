import XCTest

@testable import MoviePilot_TV

/// 起播遮挡的规则：播放器就绪就揭开，不等系统的「正在切换」标记；准备期间转圈，切换期间纯黑，
/// 切完很快就绪时直接揭开、不再转圈；标记卡住或播放器一直不就绪都有上限。
@MainActor
final class DisplayModeGateTests: XCTestCase {
  private final class FakeDisplay: DisplayModeSwitching {
    var isDisplayCriteriaMatchingEnabled = true
    var isDisplayModeSwitchInProgress = false
  }

  private final class Flag {
    var value = false
  }

  /// 记下遮挡样子的每次变化。
  private final class Covers {
    var shown: [StartupCover] = []
  }

  private let timing = DisplayModeGate.Timing(
    loadingResumeDelay: .milliseconds(300), blankLimit: .seconds(3), loadingTimeout: .seconds(3),
    poll: .milliseconds(10))
  private let clock = ContinuousClock()

  func testWaitsForPlayerThenRevealsWithoutExtraDelay() async {
    let display = FakeDisplay()
    let settled = Flag()
    Task {
      try? await Task.sleep(for: .milliseconds(100))
      settled.value = true
    }
    let covers = Covers()
    let start = clock.now
    await DisplayModeGate.wait(for: display, timing: timing, show: { covers.shown.append($0) }) { settled.value }
    let elapsed = start.duration(to: clock.now)

    XCTAssertTrue(settled.value, "播放器就绪前不揭开")
    XCTAssertLessThan(elapsed, .seconds(1), "就绪就揭开，不再多留等切换的时间")
    XCTAssertEqual(covers.shown, [], "没有切换时一直是准备中的转圈")
  }

  /// 开了「匹配内容」时播放器一就绪就返回，不再多轮询（曾固定多等 200ms）。用调用次数判断，不依赖墙钟。
  func testReturnsOnFirstSettledCheckWithMatchingEnabled() async {
    let display = FakeDisplay()
    display.isDisplayCriteriaMatchingEnabled = true
    var checks = 0
    await DisplayModeGate.wait(for: display, timing: timing) {
      checks += 1
      return true
    }
    XCTAssertEqual(checks, 1)
  }

  /// 实机：电视 59.94Hz 播 29.97 帧，系统报「正在切换」两三秒，引擎认定没真切换先开播。
  /// 播放器就绪就揭开，不能等标记清掉，否则声音先播一两秒才见画面。
  func testRevealsWhenPlayerSettlesWhileSwitchFlagStillOn() async {
    let display = FakeDisplay()
    display.isDisplayModeSwitchInProgress = true
    let settled = Flag()
    Task {
      try? await Task.sleep(for: .milliseconds(100))
      settled.value = true
    }
    let covers = Covers()
    let start = clock.now
    await DisplayModeGate.wait(for: display, timing: timing, show: { covers.shown.append($0) }) { settled.value }

    XCTAssertTrue(display.isDisplayModeSwitchInProgress, "标记还亮着")
    XCTAssertLessThan(start.duration(to: clock.now), .seconds(1), "揭开只看播放器")
    XCTAssertEqual(covers.shown, [.blank], "标记亮着时盖纯黑")
  }

  /// 切换期间纯黑；切完播放器随即就绪就直接揭开，中间不再出转圈。
  func testSwitchBlanksThenRevealsWithoutSpinner() async {
    let display = FakeDisplay()
    let settled = Flag()
    let covers = Covers()
    Task {
      try? await Task.sleep(for: .milliseconds(50))
      display.isDisplayModeSwitchInProgress = true
      try? await Task.sleep(for: .milliseconds(200))
      display.isDisplayModeSwitchInProgress = false
      settled.value = true
    }
    await DisplayModeGate.wait(for: display, timing: timing, show: { covers.shown.append($0) }) { settled.value }

    XCTAssertTrue(settled.value)
    XCTAssertEqual(covers.shown, [.blank])
  }

  /// 切完了播放器还没就绪（远端慢），过一会儿纯黑换回转圈，不让人对着纯黑干等。
  func testSpinnerReturnsWhenStillLoadingAfterSwitch() async {
    let display = FakeDisplay()
    let covers = Covers()
    let settled = Flag()
    Task {
      display.isDisplayModeSwitchInProgress = true
      try? await Task.sleep(for: .milliseconds(100))
      display.isDisplayModeSwitchInProgress = false
      try? await Task.sleep(for: .milliseconds(600))
      settled.value = true
    }
    await DisplayModeGate.wait(for: display, timing: timing, show: { covers.shown.append($0) }) { settled.value }

    XCTAssertTrue(settled.value)
    XCTAssertEqual(covers.shown, [.blank, .loading])
  }

  /// 切完很快就绪，不换回转圈。
  func testNoSpinnerWhenSettlingSoonAfterSwitch() async {
    let display = FakeDisplay()
    let covers = Covers()
    let settled = Flag()
    var timing = timing
    timing.loadingResumeDelay = .seconds(1)
    Task {
      display.isDisplayModeSwitchInProgress = true
      try? await Task.sleep(for: .milliseconds(100))
      display.isDisplayModeSwitchInProgress = false
      try? await Task.sleep(for: .milliseconds(50))
      settled.value = true
    }
    await DisplayModeGate.wait(for: display, timing: timing, show: { covers.shown.append($0) }) { settled.value }

    XCTAssertEqual(covers.shown, [.blank])
  }

  /// 标记卡住不清：纯黑到上限后换回转圈，继续等播放器。
  func testStuckSwitchFlagFallsBackToSpinner() async {
    let display = FakeDisplay()
    display.isDisplayModeSwitchInProgress = true
    let settled = Flag()
    var timing = timing
    timing.blankLimit = .milliseconds(200)
    Task {
      try? await Task.sleep(for: .milliseconds(500))
      settled.value = true
    }
    let covers = Covers()
    await DisplayModeGate.wait(for: display, timing: timing, show: { covers.shown.append($0) }) { settled.value }

    XCTAssertTrue(settled.value, "标记卡住时仍等播放器就绪")
    XCTAssertEqual(covers.shown, [.blank, .loading])
  }

  /// 读不到显示管理器（没有前台窗口）：一直按准备中的转圈盖着，播放器就绪就揭开。
  func testWithoutDisplayKeepsSpinnerUntilPlayerSettles() async {
    let settled = Flag()
    Task {
      try? await Task.sleep(for: .milliseconds(100))
      settled.value = true
    }
    let covers = Covers()
    let start = clock.now
    await DisplayModeGate.wait(for: nil, timing: timing, show: { covers.shown.append($0) }) { settled.value }

    XCTAssertTrue(settled.value, "播放器就绪前不揭开")
    XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
    XCTAssertEqual(covers.shown, [], "没有显示管理器时不会出现纯黑")
  }

  func testGivesUpWhenPlayerNeverSettles() async {
    let display = FakeDisplay()
    display.isDisplayModeSwitchInProgress = true
    let short = DisplayModeGate.Timing(
      blankLimit: .seconds(30), loadingTimeout: .milliseconds(300), poll: .milliseconds(10))
    let start = clock.now
    await DisplayModeGate.wait(for: display, timing: short) { false }
    let elapsed = start.duration(to: clock.now)

    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(300), "到超时才放弃")
    XCTAssertLessThan(elapsed, .seconds(2), "超时后交给播放器自己的界面，标记亮着也不再等")
  }

  /// 遮挡在首帧备好、且引擎不再为电视切换显示模式压住起播时才揭开；出错或播完不等。
  func testPlayerSettlesOnFirstFrameAfterDisplaySwitch() {
    func settled(_ status: AetherPlayer.Status, firstFrame: Bool = true, awaitingSwitch: Bool = false) -> Bool {
      DisplayModeGate.isSettled(status: status, hasFirstFrame: firstFrame, isAwaitingDisplaySwitch: awaitingSwitch)
    }
    XCTAssertFalse(settled(.loading), "载入中")
    XCTAssertFalse(settled(.idle), "还没开始载入")
    XCTAssertFalse(settled(.playing, firstFrame: false), "首帧还没备好，揭开会露出黑屏")
    XCTAssertFalse(settled(.paused, awaitingSwitch: true), "引擎在等电视切换，揭开会看到切换时的闪烁")
    XCTAssertTrue(settled(.playing))
    XCTAssertTrue(settled(.paused))
    XCTAssertTrue(settled(.failed, firstFrame: false), "出错交给失败流程")
    XCTAssertTrue(settled(.ended, firstFrame: false))
  }

  func testCancellationStopsWaiting() async {
    let display = FakeDisplay()
    display.isDisplayModeSwitchInProgress = true
    let slow = DisplayModeGate.Timing(blankLimit: .seconds(30), loadingTimeout: .seconds(30), poll: .milliseconds(10))
    let start = clock.now
    let task = Task { await DisplayModeGate.wait(for: display, timing: slow) { false } }
    try? await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await task.value

    XCTAssertLessThan(start.duration(to: clock.now), .seconds(5), "退出播放时立即停止等待")
  }
}
