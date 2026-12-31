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
