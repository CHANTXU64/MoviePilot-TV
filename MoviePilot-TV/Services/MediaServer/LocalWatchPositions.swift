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
    /// MP 目录和节目书签，纯本地和已关联服务器的电影都可恢复。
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

  private func readLibrary() throws -> Library {
    try account.readDecoded(Library.self, for: storage) ?? [:]
  }

  private var saved: Library { (try? readLibrary()) ?? [:] }

  /// 按账号限制所有来源的未完成记录，避免失效分区留下无界书签。
  static let maximumPositions = 512
  private func save(_ library: Library, newestKey: String) -> Bool {
    guard storage == .localWatchPositions else { return account.save(library, for: storage) }
    let count = library.values.reduce(0) { $0 + $1.count }
    var kept = library
    if count > Self.maximumPositions {
      var oldest: [(String, String, Date)] = []
      for (source, positions) in library {
        for (key, position) in positions where source != server || key != newestKey {
          oldest.append((source, key, position.updatedAt ?? .distantPast))
        }
      }
      for (source, key, _) in oldest.sorted(by: { $0.2 < $1.2 }).prefix(count - Self.maximumPositions) {
        kept[source]?[key] = nil
        if kept[source]?.isEmpty == true { kept[source] = nil }
      }
    }
    return account.save(kept, for: storage)
  }
  var all: [String: Position] { saved[server] ?? [:] }

  func matching(_ itemID: String, identity: String) -> [String: Position] {
    all.filter { $0.value.context?.itemID == itemID && $0.value.context?.identity == identity }
  }

  @discardableResult
  func record(_ progress: WatchProgress, context: Context? = nil,
    replacing old: (server: String, key: String)? = nil) -> Bool {
    guard !server.isEmpty, !progress.itemID.isEmpty, progress.positionSeconds.isFinite,
      progress.positionSeconds >= 0, progress.durationSeconds.map({ $0.isFinite && $0 > 0 }) ?? true else { return false }
    guard var library = try? readLibrary() else { return false }
    var positions = library[server] ?? [:]
    if let date = positions[progress.itemID]?.updatedAt, date > progress.playedAt { return false }
    let seconds = progress.completed ? nil : PlaybackResumePolicy.resumePosition(
      positionSeconds: progress.positionSeconds, durationSeconds: progress.durationSeconds)
    if let seconds {
      positions[progress.itemID] = Position(seconds: seconds, duration: progress.durationSeconds,
        updatedAt: progress.playedAt, context: context)
    } else if positions.removeValue(forKey: progress.itemID) == nil && !(progress.completed && old != nil) { return true }
    if let old, old.server != server, let previous = library[old.server]?[old.key],
      (previous.updatedAt ?? .distantPast) <= progress.playedAt {
      library[old.server]?[old.key] = nil
      if library[old.server]?.isEmpty == true { library[old.server] = nil }
    }
    library[server] = positions.isEmpty ? nil : positions
    return save(library, newestKey: progress.itemID)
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

  /// 换盘后不再把旧位置列为这部电影的续播入口。原盘放回时仍可按原时间轴取回进度。
  func detachBookmark(_ key: String, matching position: Position) -> Bool {
    var library = saved
    guard position.context?.discBookmark != nil, library[server]?[key] == position else { return false }
    library[server]?[key]?.context = nil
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
