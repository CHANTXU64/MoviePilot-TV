import Foundation

/// 按上次结果选择检查间隔。记录和节流跨页面及 App 重启保留。
nonisolated struct VersionCheckSchedule: Codable, Equatable, Sendable {
  static let regularInterval: TimeInterval = 3 * 60 * 60
  static let retryInterval: TimeInterval = 60 * 60

  /// 本次检查的结论。`settled` 表示远端结果已确定（包括 404、清单里没有本机版本），按常规间隔再查；
  /// `retrySoon` 表示网络失败、数据无效或安装包还没上传，较早重查。
  enum Outcome: String, Codable, Sendable {
    case settled
    case retrySoon
  }

  let checkedAt: Date
  let outcome: Outcome

  func recentOutcome(at now: Date) -> Outcome? {
    let elapsed = now.timeIntervalSince(checkedAt)
    let interval = outcome == .settled ? Self.regularInterval : Self.retryInterval
    return elapsed >= 0 && elapsed < interval ? outcome : nil
  }
}
