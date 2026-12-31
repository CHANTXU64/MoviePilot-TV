import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class NoticeBannerTests: XCTestCase {
  func testDurationFollowsMessageLengthAndType() {
    XCTAssertEqual(NoticeStyle.duration(for: "订阅成功", type: .success), 3)
    XCTAssertEqual(NoticeStyle.duration(for: "未能切换账号，请重试。", type: .error), 5, "短的失败提示不能一闪而过")
    XCTAssertEqual(NoticeStyle.duration(for: L10n.subtitleLoadFailed, type: .warning), 5)
    XCTAssertEqual(NoticeStyle.duration(for: String(repeating: "字", count: 31), type: .info), 8)
    XCTAssertEqual(NoticeStyle.duration(for: String(repeating: "字", count: 51), type: .info), 12)
  }

  func testStackKeepsTwoNewestAndEachExpiresOnItsOwn() async throws {
    let stack = NoticeStack()
    func shown() -> [String] { stack.notices.map(\.message) }
    stack.present("一", type: .info, duration: 60)
    stack.present("二", type: .info, duration: 0.05)
    XCTAssertEqual(shown(), ["二", "一"], "新的在上面")
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(shown(), ["一"], "上面的到时间，不带走下面的")

    stack.present("三", type: .info, duration: 60)
    stack.present("四", type: .info, duration: 60)
    XCTAssertEqual(shown(), ["四", "三"], "第三条顶掉最旧的")
    stack.clear()
    XCTAssertTrue(shown().isEmpty)
  }

  func testRepeatedMessageOnlyRestartsItsTimer() async throws {
    let stack = NoticeStack()
    stack.present("加载失败", type: .error, duration: 0.05)
    stack.present("加载失败", type: .error, duration: 60)
    XCTAssertEqual(stack.notices.count, 1)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(stack.notices.count, 1, "旧计时不能收走重新计时的提示")
  }

  /// 旧计时已经走完、只等主线程空出来时，同一句话又来了一次。
  func testRepeatAtExpiryKeepsTheNotice() async throws {
    let stack = NoticeStack()
    stack.present("加载失败", type: .error, duration: 0.05)
    try await Task.sleep(for: .milliseconds(10))
    usleep(150_000)
    stack.present("加载失败", type: .error, duration: 60)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(stack.notices.count, 1)
  }

  func testRepeatedMessageMovesToTopAndIsNotEvictedNext() {
    let stack = NoticeStack()
    for message in ["甲", "乙", "甲"] { stack.present(message, type: .info, duration: 60) }
    XCTAssertEqual(stack.notices.map(\.message), ["甲", "乙"])
    stack.present("丙", type: .info, duration: 60)
    XCTAssertEqual(stack.notices.map(\.message), ["丙", "甲"])
    stack.clear()
  }

  /// 最长的几条提示以前横贯屏幕，盖住标签栏。
  func testLongMessageWrapsWithinMaxWidth() {
    let screen = CGSize(width: 1760, height: 960)
    func size(_ message: String) -> CGSize {
      UIHostingController(rootView: NoticeMessage(message: message, type: .warning)).sizeThatFits(in: screen)
    }
    let short = size("订阅成功")
    XCTAssertEqual(short.height, NoticeStyle.cornerRadius * 2, accuracy: 1)
    let long = size("服务器要求跳转，登录验证已暂停。请在设置中核对服务器地址。如需修改地址，请添加账号。修好后下次操作时会自动重试。")
    XCTAssertGreaterThan(long.height, short.height + 60, "应折成三行，不能截断")
  }
}
