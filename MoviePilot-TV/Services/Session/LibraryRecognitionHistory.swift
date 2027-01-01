import CryptoKit
import Foundation

struct LibraryRecognitionInput {
  let title: String
  let year: String?
  let type: String?
  let id: String
  /// 媒体库条目没有来源身份，名称识别的反向缓存按片名、年份和类型记。
  var origin: MediaRecognitionOrigin? {
    MediaRecognitionOrigin(identity: nil, title: title, year: year, type: type)
  }

  init(_ item: MediaServerPlayItem, resume: Bool = false, seriesTitle: String? = nil) {
    if item.needsSeriesTitle {
      title = seriesTitle ?? ""
      year = nil
      type = item.type
    } else if resume {
      // 继续观看剧集的副标题是季集和集名，不是年份。
      let info = ContinueWatchingDisplay.mediaInfo(title: item.title, type: item.type, subtitle: item.subtitle)
      title = info.title ?? item.title
      year = info.year
      type = info.type
    } else {
      // Plex「最近添加」的整剧标题带「共 N 季」，媒体库里没有；去掉才搜得到，两处也共用一条记录。
      title = item.serverType == .plex
        ? item.title.replacingOccurrences(of: #"\s+共\d+季$"#, with: "", options: .regularExpression) : item.title
      year = item.subtitle
      type = item.type
    }
    id = item.playbackItemID ?? item.raw_id?.value.nilIfBlank ?? ""
  }

  func key(_ namespace: String) -> String {
    LibraryRecognitionHistory.digest([namespace, id, title, year ?? "", type ?? ""])
  }
}

/// 识别历史属于账号。只记录输入摘要和识别结论，标题、服务器地址不落盘。
@MainActor
final class LibraryRecognitionHistory {
  nonisolated deinit {}

  struct Entry: Codable, Equatable {
    var addedAt: Date
    var checkedAt: Date?
    var tmdbID: Int?

    static let cutoff: TimeInterval = 30 * 86400

    /// 满 30 天后仍允许一次真正的查询。只有那次查询明确未匹配，才停止自动识别。
    func shouldCheck(at now: Date) -> Bool {
      guard let checkedAt, checkedAt <= now else { return true }
      if tmdbID != nil { return now.timeIntervalSince(checkedAt) >= 7 * 86400 }
      let day: TimeInterval = 86400
      let age = now.timeIntervalSince(addedAt)
      if age >= Self.cutoff { return checkedAt.timeIntervalSince(addedAt) < Self.cutoff }
      let interval = age < day ? 3600 : (age < 7 * day ? day : 7 * day)
      return now.timeIntervalSince(checkedAt) >= interval
    }
  }

  static func digest(_ fields: [String]) -> String {
    let input = fields.map { "\($0.utf8.count):\($0)" }.joined()
    return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
  }

  private var entries: [String: Entry] = [:]
  private var failures: [String: Date] = [:]
  private var loaded = false
  private var dirty = false
  private static let capacity = 4096
  #if TESTING
    var now: () -> Date = Date.init
  #else
    private let now: () -> Date = Date.init
  #endif

  private func load(_ account: AccountDataScope) {
    guard !loaded, account.hasPreferenceAccount else { return }
    do {
      if let data = try account.readData(for: .libraryRecognitionHistory) {
        let existing = try JSONDecoder().decode([String: Entry].self, from: data)
        // 旧记录可能只表示在列表中出现过，没有实际的识别结果。
        entries.merge(existing.filter { $0.value.checkedAt != nil }) { current, _ in current }
      }
      loaded = true
    } catch {
      Logger.warning("媒体库识别记录暂时无法读取，保留原文件")
    }
  }

  /// 只读历史。没有服务器添加时间时，从第一次明确得到识别结果起算。
  func match(_ key: String, account: AccountDataScope) -> Int? {
    load(account)
    guard let entry = entries[key], let checked = entry.checkedAt,
      (0..<Entry.cutoff).contains(now().timeIntervalSince(checked)) else { return nil }
    return entry.tmdbID
  }

  private func candidate(_ key: String, addedAt: Date?, now: Date) -> Entry {
    var entry = entries[key] ?? Entry(addedAt: now)
    if let addedAt, addedAt <= now { entry.addedAt = addedAt }
    return entry
  }

  private func saveIfNeeded(_ account: AccountDataScope) {
    guard dirty, loaded else { return }
    if entries.count > Self.capacity {
      let oldest = entries.sorted { ($0.value.checkedAt ?? $0.value.addedAt) < ($1.value.checkedAt ?? $1.value.addedAt) }
      for (key, _) in oldest.prefix(entries.count - Self.capacity) {
        entries[key] = nil
        failures[key] = nil
      }
    }
    guard let data = try? JSONEncoder().encode(entries) else { return }
    if account.setData(data, for: .libraryRecognitionHistory, policy: .maintenance, notifyPreferenceChange: false) {
      dirty = false
    }
  }

  func shouldCheck(_ key: String, addedAt: Date? = nil) -> Bool {
    let date = now()
    if let failed = failures[key], date >= failed, date.timeIntervalSince(failed) < 300 { return false }
    return candidate(key, addedAt: addedAt, now: date).shouldCheck(at: date)
  }

  /// 最后一次复查必须真正发起，不能沿用同名卡片在截止日前留下的空结果。
  func needsFreshResult(_ key: String, addedAt: Date?) -> Bool {
    let date = now()
    let entry = candidate(key, addedAt: addedAt, now: date)
    return entry.checkedAt != nil || date.timeIntervalSince(entry.addedAt) >= Entry.cutoff
  }

  func hasConfirmedMiss(_ key: String) -> Bool {
    guard let entry = entries[key] else { return false }
    return entry.checkedAt != nil && entry.tmdbID == nil
  }

  func failed(_ key: String) { failures[key] = now() }

  func record(_ tmdbID: Int?, key: String, addedAt: Date? = nil, account: AccountDataScope) {
    guard account.hasPreferenceAccount else { return }
    load(account)
    failures[key] = nil
    let date = now()
    var entry = candidate(key, addedAt: addedAt, now: date)
    entry.checkedAt = date
    entry.tmdbID = tmdbID
    entries[key] = entry
    dirty = true
    saveIfNeeded(account)
  }

  func forgetMatch(_ key: String, account: AccountDataScope) {
    load(account)
    guard entries[key]?.tmdbID != nil else { return }
    entries[key] = nil
    dirty = true
    saveIfNeeded(account)
  }
}
