import XCTest

@testable import MoviePilot_TV

@MainActor
final class SlowSourceMonitorTests: XCTestCase {
  /// 用假时钟推进的播放过程。`play` 和 `stall` 都推进时钟，画面只在 `play` 时走。
  @MainActor
  private final class Screening {
    nonisolated deinit {}
    var isShortOfData = true
    private(set) var notices = 0
    private var now = ContinuousClock.now
    private var position = 0.0
    private(set) lazy var monitor = SlowSourceMonitor(
      isShortOfData: { [unowned self] in isShortOfData }, notify: { [unowned self] in notices += 1 })

    func play(_ seconds: Double) {
      monitor.update(.running, at: now)
      monitor.playbackAdvanced(to: position)
      position += seconds
      now += .seconds(seconds)
      monitor.playbackAdvanced(to: position)
    }

    func stall(_ seconds: Double = 0.2, as playback: SlowSourceMonitor.Playback = .stalled) {
      monitor.update(playback, at: now)
      now += .seconds(seconds)
    }
  }

  func testThirdConsecutiveStallNotifiesOncePerFile() {
    let screening = Screening()
    for expected in [0, 0, 1, 1, 1, 1] {
      screening.play(5)
      screening.stall()
      XCTAssertEqual(screening.notices, expected)
    }

    screening.monitor.reset()
    for expected in [1, 1, 2] {
      screening.play(5)
      screening.stall()
      XCTAssertEqual(screening.notices, expected, "换了文件重新数")
    }
  }

  func testStallsMoreThanAMinuteApartAreNotConsecutive() {
    let screening = Screening()
    for _ in 0..<6 {
      screening.play(61)
      screening.stall()
    }
    XCTAssertEqual(screening.notices, 0)

    // 间隔不到一分钟就连着算，不要求三次都在同一分钟里。
    for _ in 0..<2 {
      screening.play(59)
      screening.stall()
    }
    XCTAssertEqual(screening.notices, 1)
  }

  func testStallWithDataAtHandIsNotTheNetwork() {
    let screening = Screening()
    screening.isShortOfData = false
    for _ in 0..<6 {
      screening.play(5)
      screening.stall()
    }
    XCTAssertEqual(screening.notices, 0, "数据到了却放不动，是解码跟不上")
  }

  func testWaitingAfterSeekReloadOrPauseIsNotAStall() {
    let screening = Screening()
    screening.stall()
    for _ in 0..<6 {
      screening.play(5)
      screening.stall(as: .interrupted)
      screening.stall()
    }
    XCTAssertEqual(screening.notices, 0)
  }

  func testDisconnectionIsLeftToItsOwnMessage() {
    let screening = Screening()
    for _ in 0..<6 {
      screening.play(5)
      // 断线时先是缓冲用完，过一会才知道在重连；重连后重新缓冲也属于这一次。
      screening.stall()
      screening.stall(as: .disconnected)
      screening.stall()
    }
    XCTAssertEqual(screening.notices, 0)
  }

  func testDisconnectDuringBriefRecoveryKeepsThePreviousStall() {
    let screening = Screening()
    screening.play(5)
    screening.stall()
    screening.play(0.2)
    screening.stall()
    screening.stall(as: .disconnected)
    screening.play(5)
    screening.stall()
    XCTAssertEqual(screening.notices, 0)
    screening.play(5)
    screening.stall()
    XCTAssertEqual(screening.notices, 1, "续卡没增加次数，断线时也不该扣掉前一次")
  }

  func testEarlyClockSamplesCannotStartAnotherTimerDuringBuffering() async throws {
    let screening = Screening()
    screening.play(5)
    screening.stall(19.9)
    screening.play(5)
    screening.stall()
    // 恢复时位置先到，界面还没收到缓冲结束的事件。
    for position in [10.0, 10.6] {
      screening.monitor.playbackAdvanced(to: position)
      screening.stall()
    }
    XCTAssertEqual(screening.notices, 0)
    screening.monitor.reset()
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(screening.notices, 0, "换文件后旧计时器也不能弹出提示")
  }

  func testOneStallIsCountedOnceWhileBufferingFlickers() {
    let screening = Screening()
    screening.play(5)
    for _ in 0..<6 {
      screening.stall()
      screening.play(0.2)
    }
    XCTAssertEqual(screening.notices, 0)
  }

  func testBriefPlaybackResumesStallTimerWithoutCountingAnotherStall() async throws {
    let screening = Screening()
    screening.play(5)
    screening.stall(10)
    screening.play(0.2)
    screening.stall(9.9)
    screening.play(0.2)
    screening.stall()
    XCTAssertEqual(screening.notices, 0, "短暂恢复不增加卡顿次数，播放时间也不算卡顿")
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(screening.notices, 1, "缺数据的时间累计满 20 秒仍要提示")
  }

  func testLongStallNotifiesWithoutWaitingForTheThird() async throws {
    let screening = Screening()
    screening.play(5)
    screening.stall(19.9)
    screening.play(5)
    screening.stall()
    XCTAssertEqual(screening.notices, 0, "一分钟内累计还没卡满 20 秒")
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(screening.notices, 1)
  }

  func testRecoveringBeforeTheLimitCancelsTheNotice() async throws {
    let screening = Screening()
    screening.play(5)
    screening.stall(19.9)
    screening.play(5)
    screening.stall()
    screening.play(5)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(screening.notices, 0)
  }

  func testStallDurationOnlyAddsUpWithinAMinute() {
    var history = PlaybackStallHistory()
    let start = ContinuousClock.now
    XCTAssertEqual(history.begin(at: start), .seconds(20))
    history.end(at: start + .seconds(15))
    XCTAssertEqual(history.begin(at: start + .seconds(30)), .seconds(5))
    history.end(at: start + .seconds(31))
    XCTAssertEqual(history.begin(at: start + .seconds(100)), .seconds(20))
  }
}
