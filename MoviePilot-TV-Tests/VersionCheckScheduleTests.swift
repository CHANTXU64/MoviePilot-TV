import XCTest

@testable import MoviePilot_TV

/// 两个检查（设置页 App 更新、远端兼容清单）共用同一套间隔。具体数值是产品决定：
/// 改这里要同步 `docs/backend-version-compatibility.md` 里的说明。
final class VersionCheckScheduleTests: XCTestCase {
  func testRegularIntervalIsThreeHours() {
    XCTAssertEqual(VersionCheckSchedule.regularInterval, 3 * 60 * 60)
  }

  func testRetryIntervalIsOneHour() {
    XCTAssertEqual(VersionCheckSchedule.retryInterval, 60 * 60)
  }

  /// `settled` 的重查必须晚于 `retrySoon`：确认过没有更新的情况不该比检查失败更频繁地打远端。
  func testRegularIntervalOutlastsRetryInterval() {
    XCTAssertGreaterThan(VersionCheckSchedule.regularInterval, VersionCheckSchedule.retryInterval)
  }
}
