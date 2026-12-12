import Combine
import Foundation

/// 搜索补全库：只存名字字符串，即媒体的中文显示名（`cleanedTitle`）和人名。
///
/// 不存原名、编号和类型：补全只需要「能补出这个名字」，选中后填进搜索框即可。
/// 按 `profileKey` 分开存；`profileKey` 为 nil 时不记录也不显示。
/// 名字不分大小写去重，每条记录最近一次出现时间，用于排序和淘汰。
@MainActor
final class SearchSuggestionStore: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  static let shared = SearchSuggestionStore()

  /// 只在清空时递增；已打开的搜索页据此把正在显示的补全候选立即撤下。
  /// 收集本身不递增，浏览页面不该让搜索页反复重算。
  @Published private(set) var revision = 0

  /// 单账号上限。满了淘汰最久没出现的；不按时间过期，几周前看到的也要能补出来。
  static let maximumCount = 5000
  /// 搜索框下方最多显示几条。
  static let suggestionLimit = 10

  /// 一条补全记录：显示名 + 最近一次出现时间。
  nonisolated struct Record: Codable, Sendable {
    var name: String
    var lastSeen: Date
  }

  private var byProfile: [String: SearchSuggestionBucket] = [:]
  private var loaded = false
  private var loadingTask: Task<[String: SearchSuggestionBucket], Never>?
  /// 还没读完盘时先收下名字，读完后一并并入，避免用空库覆盖已有记录。
  private var pendingNames: [String: [String]] = [:]
  private var writeTask: Task<Void, Never>?
  private var flushTask: Task<Void, Never>?
  private let storageURL: URL?
  private let flushDelayNanoseconds: UInt64

  /// `storageURL` 与写盘延迟可注入：测试用临时文件和更短的攒批窗口，
  /// 避免碰到真实账号的记录，也不用等 4 秒。
  init(
    storageURL: URL? = SearchSuggestionStore.defaultStorageURL,
    flushDelayNanoseconds: UInt64 = 4_000_000_000
  ) {
    self.storageURL = storageURL
    self.flushDelayNanoseconds = flushDelayNanoseconds
  }

  // MARK: - 读取

  /// 首次使用前把盘上的记录读进内存；反复调用只读一次。
  func prepare() async {
    guard !loaded else { return }
    if let loadingTask {
      let payload = await loadingTask.value
      finishLoading(payload)
      return
    }
    let url = storageURL
    let task = Task.detached(priority: .utility) { Self.readFromDisk(url) }
    loadingTask = task
    let payload = await task.value
    loadingTask = nil
    finishLoading(payload)
  }

  private func finishLoading(_ payload: [String: SearchSuggestionBucket]) {
    guard !loaded else { return }
    var merged = payload
    for (profileKey, names) in pendingNames {
      var bucket = merged[profileKey] ?? [:]
      // 读盘后整份写回，不需要看这次有没有新名字。
      _ = merge(names, into: &bucket, at: Date())
      merged[profileKey] = bucket
    }
    pendingNames = [:]
    byProfile = merged
    loaded = true
    if !merged.isEmpty { scheduleFlush() }
  }

  // MARK: - 查询

  /// 按搜索词给出补全候选：开头匹配排在包含匹配前面，同一档内按最近一次出现时间从新到旧。
  func suggestions(
    for query: String,
    profileKey: String?,
    limit: Int = SearchSuggestionStore.suggestionLimit
  ) -> [String] {
    let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !normalizedQuery.isEmpty, let profileKey, let bucket = byProfile[profileKey] else {
      return []
    }
    var prefixMatches: [Record] = []
    var containsMatches: [Record] = []
    for (key, record) in bucket {
      guard key.contains(normalizedQuery) else { continue }
      if key.hasPrefix(normalizedQuery) {
        prefixMatches.append(record)
      } else {
        containsMatches.append(record)
      }
    }
    // 同一批收集到的名字 lastSeen 完全相同，只比时间会退化成字典遍历顺序；
    // 用名字本身做稳定的次级排序，不额外增加落盘字段。
    func isOrderedBefore(_ lhs: Record, _ rhs: Record) -> Bool {
      if lhs.lastSeen != rhs.lastSeen { return lhs.lastSeen > rhs.lastSeen }
      return lhs.name.lowercased() < rhs.name.lowercased()
    }
    prefixMatches.sort(by: isOrderedBefore)
    containsMatches.sort(by: isOrderedBefore)
    return (prefixMatches + containsMatches).prefix(limit).map(\.name)
  }

  // MARK: - 记录

  func record(_ names: [String], profileKey: String?) {
    guard let profileKey else { return }
    let cleaned = names.compactMap(Self.normalizedName)
    guard !cleaned.isEmpty else { return }

    guard loaded else {
      pendingNames[profileKey, default: []].append(contentsOf: cleaned)
      // 没进过搜索页也可能在浏览推荐/探索/详情时收集到名字；这里补一次读盘，
      // 读完后 `finishLoading` 会并入 pending 并排写盘，否则这批名字重启就丢。
      if loadingTask == nil { Task { await self.prepare() } }
      return
    }
    var bucket = byProfile[profileKey] ?? [:]
    guard merge(cleaned, into: &bucket, at: Date()) else { return }
    trimIfNeeded(&bucket)
    byProfile[profileKey] = bucket
    scheduleFlush()
  }

  /// `profileKey` 由调用方在建立分页器时冻结：分页器不校验会话，
  /// 回调里现读会把旧账号页面加载到的名字写进新账号。
  func recordMedia(_ items: [MediaInfo], profileKey: String?) {
    record(items.compactMap(\.cleanedTitle), profileKey: profileKey)
  }

  func recordPersons(_ items: [Person], profileKey: String?) {
    record(items.compactMap(\.name), profileKey: profileKey)
  }

  /// 清空必须先把盘上的记录读进来：否则本次启动没读过盘时会漏删，
  /// 或者拿着空快照写盘，把其他账号的记录一起删掉。
  func clear(profileKey: String?) async {
    guard let profileKey else { return }
    await prepare()
    var didChange = false
    if pendingNames[profileKey] != nil {
      pendingNames[profileKey] = nil
      didChange = true
    }
    if byProfile[profileKey] != nil {
      byProfile[profileKey] = nil
      didChange = true
    }
    guard didChange else { return }
    revision &+= 1
    flushNow()
    // 清空要等真的落盘：登出后 App 可能马上退出，只是排队会在下次启动读回旧记录。
    await waitForPendingWrites()
  }

  /// 把攒着的改动立刻写盘并等它落完：登出清理和测试要确认数据真的到了盘上。
  func persistNow() async {
    // 没读盘前的一批还在 pending 里，先读盘并入再写，否则会写出空库。
    await prepare()
    flushTask?.cancel()
    flushTask = nil
    flush()
    await waitForPendingWrites()
  }

  /// 等待已排队的写盘完成。
  func waitForPendingWrites() async {
    await writeTask?.value
  }

  /// 「清除搜索记录」用：立即落盘，不等攒批。
  private func flushNow() {
    flushTask?.cancel()
    flushTask = nil
    flush()
  }

  // MARK: - 内部

  private func merge(_ names: [String], into bucket: inout SearchSuggestionBucket, at time: Date) -> Bool {
    var didChange = false
    for display in names {
      let key = display.lowercased()
      if var existing = bucket[key] {
        // 时间变化也要重算排序，所以一律视为变化。
        existing.name = display
        existing.lastSeen = time
        bucket[key] = existing
      } else {
        bucket[key] = Record(name: display, lastSeen: time)
      }
      didChange = true
    }
    return didChange
  }

  private func trimIfNeeded(_ bucket: inout SearchSuggestionBucket) {
    guard bucket.count > Self.maximumCount else { return }
    let kept = bucket.sorted { $0.value.lastSeen > $1.value.lastSeen }.prefix(Self.maximumCount)
    bucket = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
  }

  /// 攒一批再写：一行卡片就写一次盘会把主线程和磁盘都拖垮。
  private func scheduleFlush() {
    flushTask?.cancel()
    let delay = flushDelayNanoseconds
    flushTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: delay)
      guard !Task.isCancelled, let self else { return }
      self.flushTask = nil
      self.flush()
    }
  }

  /// 写盘串在上一次之后，避免旧快照后落盘把新记录盖回去。
  /// 没读盘前 `byProfile` 还是空的，此时落盘会把盘上（含其他账号）的记录覆盖掉，一律不写。
  private func flush() {
    guard loaded else { return }
    let snapshot = byProfile
    let url = storageURL
    let previous = writeTask
    writeTask = Task.detached(priority: .utility) {
      await previous?.value
      Self.writeToDisk(snapshot, url)
    }
  }

  private static func normalizedName(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  // MARK: - 磁盘

  /// tvOS 不允许 App 写 Application Support，只能放 Caches；系统清理缓存时补全库会跟着清空，可以接受。
  nonisolated static let defaultStorageURL: URL? = {
    guard let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else { return nil }
    return directory.appendingPathComponent("SearchSuggestions.json", isDirectory: false)
  }()

  private nonisolated static func readFromDisk(_ url: URL?) -> [String: SearchSuggestionBucket] {
    guard let url, let data = try? Data(contentsOf: url) else { return [:] }
    do {
      let payload = try JSONDecoder().decode(SearchSuggestionPayload.self, from: data)
      guard payload.version == 1 else { return [:] }
      return payload.profiles
    } catch {
      Logger.error("[SearchSuggestions] 读取失败: \(error)")
      return [:]
    }
  }

  private nonisolated static func writeToDisk(_ payload: [String: SearchSuggestionBucket], _ url: URL?) {
    guard let url else { return }
    do {
      let data = try JSONEncoder().encode(SearchSuggestionPayload(version: 1, profiles: payload))
      try data.write(to: url, options: .atomic)
    } catch {
      Logger.error("[SearchSuggestions] 写入失败: \(error)")
    }
  }
}

/// 一个账号一份补全记录，键是规范化后的名字（去首尾空白、小写）。
private typealias SearchSuggestionBucket = [String: SearchSuggestionStore.Record]

/// 补全库的落盘格式。
nonisolated private struct SearchSuggestionPayload: Codable, Sendable {
  var version: Int
  var profiles: [String: SearchSuggestionBucket]
}
