import Foundation

/// 按当前 MP 账号、来源和内容编号保存可续播的位置。单文件（例如录像）直接用文件编号，
/// 同一条目下有多个时间轴时由调用方提供独立编号，并用 context 将其归到同一条目。
@MainActor
struct LocalWatchPositions {
  nonisolated struct Context: Codable, Equatable, Sendable {
    let itemID: String
    let identity: String
    let sourceID: String?
    let label: String?
    let title: String?
    var partition: String?
    var independent: Bool?
    var readsDirectory: Bool?
    /// 纯 MP 原盘的续播书签。旧位置和其他来源无需此字段。
    var discBookmark: Data?
  }

  nonisolated struct Position: Codable, Equatable, Sendable {
    let seconds: Double
    let duration: Double?
    var updatedAt: Date?
    var context: Context?

    var fraction: Double? {
      PlaybackResumePolicy.progressFraction(positionSeconds: seconds, durationSeconds: duration)
    }
  }

  let account: AccountDataScope
  let server: String
  // 调用方可以沿用已有的账号偏好键和 [服务器: [文件: 位置]] 存储格式。
  var storage: AccountPreferenceID = .localWatchPositions

  private typealias Library = [String: [String: Position]]
  static func contains(serverPrefix: String, account: AccountDataScope) -> Bool {
    account.decoded(Library.self, for: .localWatchPositions)?.keys.contains { $0.hasPrefix(serverPrefix) } == true
  }

  private var saved: Library { account.decoded(Library.self, for: storage) ?? [:] }
  var all: [String: Position] { saved[server] ?? [:] }

  func latest(for itemID: String, identity: String) -> Position? {
    all.values.filter { $0.context?.itemID == itemID && $0.context?.identity == identity }
      .max { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }
  }

  @discardableResult
  func record(_ progress: WatchProgress, context: Context? = nil) -> Bool {
    guard !server.isEmpty, !progress.itemID.isEmpty, progress.positionSeconds.isFinite,
      progress.positionSeconds >= 0, progress.durationSeconds.map({ $0.isFinite && $0 > 0 }) ?? true else { return false }
    var library = saved
    var positions = library[server] ?? [:]
    if let date = positions[progress.itemID]?.updatedAt, date > progress.playedAt { return false }
    let seconds = progress.completed ? nil : PlaybackResumePolicy.resumePosition(
      positionSeconds: progress.positionSeconds, durationSeconds: progress.durationSeconds)
    if let seconds {
      positions[progress.itemID] = Position(seconds: seconds, duration: progress.durationSeconds,
        updatedAt: progress.playedAt, context: context)
    } else if positions.removeValue(forKey: progress.itemID) == nil { return true }
    library[server] = positions.isEmpty ? nil : positions
    return account.save(library, for: storage, policy: .userIntent)
  }

  /// 只移除首页入口。下次主动从详情页播放仍可续播并生成新书签。
  func hideBookmarks(_ keys: [String]) -> Bool {
    var library = saved
    guard !keys.isEmpty, var positions = library[server] else { return false }
    for key in keys {
      guard positions[key]?.context?.discBookmark != nil else { return false }
      positions[key]?.context?.discBookmark = nil
    }
    library[server] = positions
    return account.save(library, for: storage)
  }

  /// 只在来源给出完整清单时调用。缺页或查询失败不能作为删除依据。
  func removeAll(except ids: Set<String>) {
    var library = saved
    guard let positions = library[server] else { return }
    let kept = positions.filter { ids.contains($0.key) }
    guard kept.count < positions.count else { return }
    library[server] = kept.isEmpty ? nil : kept
    account.save(library, for: storage, policy: .maintenance)
  }
}
