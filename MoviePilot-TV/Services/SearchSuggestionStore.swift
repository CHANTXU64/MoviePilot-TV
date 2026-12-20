import Combine
import Foundation

/// 搜索补全库：只存名字字符串，即媒体的中文显示名（`cleanedTitle`）和人名。
///
/// 不存原名、编号和类型：补全只需要「能补出这个名字」，选中后填进搜索框即可。
/// 按 AccountIdentity.key 分区；不认领仅按地址和用户编号保存的旧记录。
/// 名字不分大小写去重，每条记录最近一次出现时间，用于排序和淘汰。
@MainActor
final class SearchSuggestionStore: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 读盘、清空或首次收集名字时通知搜索和设置页。后续浏览不反复触发重算。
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

  private var byAccount: [String: SearchSuggestionBucket] = [:]
  /// 登出后即使写盘中断，也不能再读取该账号上一次登录留下的名字。
  private static let pendingDeletionKey = "MP_SEARCH_PENDING_LOGOUT_DELETIONS"
  private let deletionDefaults: UserDefaults?
  private var pendingDeletions: Set<String>
  private var loaded = false
  /// 盘上有文件但读不出来。这时既不能当成空库，也不能拿新库覆盖原文件。
  private var loadFailed = false
  /// 只给测试用：真正发起过几次读盘。用来确认读失败后不会每收集一批就重读坏文件。
  private(set) var diskReadAttempts = 0
  private var loadingTask: Task<DiskRead, Never>?
  /// 还没读完盘时先收下名字，读完后一并并入，避免用空库覆盖已有记录。
  private var pendingNames: [String: [String]] = [:]
  private var writeTask: Task<Void, Never>?
  private var flushTask: Task<Void, Never>?
  private let storageURL: URL?
  private let flushDelayNanoseconds: UInt64
  /// 真正写盘前的人为延迟，只给测试用来把“写盘期间又收到记录”这个窗口撑开。
  private let writeDelayNanoseconds: UInt64

  /// `storageURL` 与写盘延迟可注入：测试用临时文件和更短的攒批窗口，
  /// 避免碰到真实账号的记录，也不用等 4 秒。
  init(
    storageURL: URL? = SearchSuggestionStore.defaultStorageURL,
    deletionDefaults: UserDefaults? = nil,
    flushDelayNanoseconds: UInt64 = 4_000_000_000,
    writeDelayNanoseconds: UInt64 = 0
  ) {
    self.storageURL = storageURL
    self.deletionDefaults = storageURL == nil ? nil : deletionDefaults
    pendingDeletions = Set(self.deletionDefaults?.stringArray(forKey: Self.pendingDeletionKey) ?? [])
    self.flushDelayNanoseconds = flushDelayNanoseconds
    self.writeDelayNanoseconds = writeDelayNanoseconds
  }

  // MARK: - 读取

  /// 首次使用前把盘上的记录读进内存；反复调用只读一次。
  func prepare() async {
    await loadIfNeeded()
    guard loaded else { return }
    for key in pendingDeletions {
      await clear(accountKey: key, logoutOnly: true)
    }
  }

  private func loadIfNeeded() async {
    guard !loaded else { return }
    if let loadingTask {
      finishLoading(await loadingTask.value)
      return
    }
    let url = storageURL
    diskReadAttempts += 1
    let task = Task.detached(priority: .utility) { Self.readFromDisk(url) }
    loadingTask = task
    let read = await task.value
    loadingTask = nil
    finishLoading(read)
  }

  private func finishLoading(_ read: DiskRead) {
    guard !loaded else { return }
    var merged: [String: SearchSuggestionBucket]
    switch read {
    case .failed:
      // 读不出盘上已有的记录时不能当成空库：之后清除会假成功，写盘还会把别的账号覆盖掉。
      // 保持未加载状态，下次再试；这期间既不写盘，也不宣称清空成功。
      loadFailed = true
      Logger.error("[SearchSuggestions] 补全库读取失败，暂不写盘")
      return
    case .missing:
      merged = [:]
    case .loaded(let payload):
      merged = payload
    }
    loadFailed = false
    let hasPendingNames = !pendingNames.isEmpty
    for (accountKey, names) in pendingNames {
      var bucket = merged[accountKey] ?? [:]
      _ = merge(names, into: &bucket, at: Date())
      trimIfNeeded(&bucket)
      merged[accountKey] = bucket
    }
    pendingNames = [:]
    byAccount = merged
    loaded = true
    // 读盘是后台完成的：设置页可能早就显示过「无记录」，这里要让它重算一次。
    revision &+= 1
    // 只有读盘前收下了新名字才需要写回；单纯读盘不重写整份文件。
    if hasPendingNames { scheduleFlush() }
  }

  // MARK: - 查询

  /// 按搜索词给出补全候选：开头匹配排在包含匹配前面，同一档内按最近一次出现时间从新到旧。
  func suggestions(
    for query: String,
    accountKey: String?,
    limit: Int = SearchSuggestionStore.suggestionLimit
  ) -> [String] {
    let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !normalizedQuery.isEmpty, let accountKey,
      !pendingDeletions.contains(accountKey), let bucket = byAccount[accountKey] else {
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

  /// 这个账号有没有补全记录（含还没读盘时先收下的名字）。设置页据此决定是否显示「无记录」。
  func hasRecords(accountKey: String?) -> Bool {
    guard let accountKey, !pendingDeletions.contains(accountKey) else { return false }
    return !(byAccount[accountKey]?.isEmpty ?? true) || !(pendingNames[accountKey]?.isEmpty ?? true)
  }

  /// 只给测试用：还没读盘时先收下的名字条数。
  func pendingNameCount(accountKey: String) -> Int {
    pendingNames[accountKey]?.count ?? 0
  }

  // MARK: - 记录

  /// 由 AccountDataScope 核实当前实例和自动收集资格。
  func record(_ names: [String], accountKey: String?) {
    guard let accountKey, !pendingDeletions.contains(accountKey) else { return }
    let cleaned = names.compactMap(Self.normalizedName)
    guard !cleaned.isEmpty else { return }

    guard loaded else {
      // 待处理也走去重与容量上限：读盘一直失败时不能无限堆积，也不能每批都重试读坏文件。
      var pending = pendingNames[accountKey] ?? []
      var seen = Set(pending.map { $0.lowercased() })
      for name in cleaned where seen.insert(name.lowercased()).inserted {
        pending.append(name)
      }
      if pending.count > Self.maximumCount {
        pending = Array(pending.suffix(Self.maximumCount))
      }
      pendingNames[accountKey] = pending
      // 没进过搜索页也可能在浏览推荐/探索/详情时收集到名字；这里补一次读盘，
      // 读完后 `finishLoading` 会并入 pending 并排写盘，否则这批名字重启就丢。
      // 已经确认读失败的话不再自动重试，等页面主动 `prepare()`。
      if loadingTask == nil, !loadFailed { Task { await self.prepare() } }
      return
    }
    var bucket = byAccount[accountKey] ?? [:]
    let wasEmpty = bucket.isEmpty
    guard merge(cleaned, into: &bucket, at: Date()) else { return }
    trimIfNeeded(&bucket)
    byAccount[accountKey] = bucket
    if wasEmpty { revision &+= 1 }
    scheduleFlush()
  }

  /// 登出要先同步登记再切走会话。清理完成前隐藏旧记录，也暂停该分区的新收集。
  func markForLogoutDeletion(accountKey: String) {
    pendingNames[accountKey] = nil
    guard pendingDeletions.insert(accountKey).inserted else { return }
    deletionDefaults?.set(pendingDeletions.sorted(), forKey: Self.pendingDeletionKey)
    revision &+= 1
  }

  /// 同一进程内重新确认账号时也续清，避免只有打开搜索页才恢复收集。
  func resumeLogoutDeletionIfNeeded(accountKey: String) {
    guard pendingDeletions.contains(accountKey) else { return }
    Task { await clear(accountKey: accountKey, logoutOnly: true) }
  }

  private func finishLogoutDeletion(accountKey: String) {
    guard pendingDeletions.remove(accountKey) != nil else { return }
    if pendingDeletions.isEmpty {
      deletionDefaults?.removeObject(forKey: Self.pendingDeletionKey)
    } else {
      deletionDefaults?.set(pendingDeletions.sorted(), forKey: Self.pendingDeletionKey)
    }
  }

  /// 清空必须先把盘上的记录读进来：否则本次启动没读过盘时会漏删，
  /// 或者拿着空快照写盘，把其他账号的记录一起删掉。
  ///
  /// 先写盘、成功后再改内存：写失败时内存保持原样，用户再点一次还能重来。
  /// 反过来先删内存再写，失败后第二次点会因为“内存里已经没有了”直接返回，
  /// 重启后旧名字又会从盘上读回来。
  ///
  /// 必须串到同一条写盘链上：并发的两次清除各拿一份旧快照各写一次，
  /// 后写的那个会把先删掉的账号整份带回来（内存和盘上各剩一个账号）。
  /// - Returns: 是否已经确认落盘；没有配置存储路径也算成功。
  @discardableResult
  func clear(accountKey: String?, logoutOnly: Bool = false) async -> Bool {
    guard let accountKey else { return false }
    await loadIfNeeded()
    guard !loadFailed else {
      // 盘上原来有什么都读不出来，就无从确认“已经清干净了”，更不能拿内存覆盖原文件。
      Logger.error("[SearchSuggestions] 读不到盘上已有的记录，清除未完成")
      return false
    }

    // 不取消排着的攒批写盘：它轮到执行时才取快照，不会写回已删的账号；
    // 取消反而会把其他账号还没落盘的新名字一起丢掉。
    let previous = writeTask
    let outcome = CommitOutcome()
    let job = Task { @MainActor [weak self] in
      // 轮到这一次时再取快照，而不是排队前就取好。
      await previous?.value
      guard let self else { return }
      // 启动与页面可能同时续清。排队期间若已清完，不能再删除后来收集的名字。
      if logoutOnly && !self.pendingDeletions.contains(accountKey) {
        outcome.value = true
        return
      }
      guard self.byAccount[accountKey] != nil || self.pendingNames[accountKey] != nil else {
        self.finishLogoutDeletion(accountKey: accountKey)
        outcome.value = true
        return
      }
      var next = self.persistableAccounts()
      next[accountKey] = nil
      let url = self.storageURL
      let writeDelay = self.writeDelayNanoseconds
      let written = await Task.detached(priority: .utility) {
        if writeDelay > 0 { try? await Task.sleep(nanoseconds: writeDelay) }
        return Self.writeToDisk(next, url)
      }.value
      guard written else {
        Logger.error("[SearchSuggestions] 清除记录未写入磁盘，保留内存中的记录以便重试")
        return
      }
      // 只摘掉目标账号，不能整份换成写盘前那份快照：
      // 写盘期间别的账号可能刚收进新名字，整份覆盖会把它们丢掉。
      self.byAccount[accountKey] = nil
      self.pendingNames[accountKey] = nil
      self.finishLogoutDeletion(accountKey: accountKey)
      self.revision &+= 1
      outcome.value = true
    }
    writeTask = job
    await job.value
    return outcome.value
  }

  /// `clear` 的结论要带回主 actor，走不了 Task 的返回值。
  private final class CommitOutcome {
    var value = false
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
  /// 没读盘前 `byAccount` 还是空的，此时落盘会把盘上（含其他账号）的记录覆盖掉，一律不写。
  ///
  /// 快照要在**轮到这一次时**才取（不是入队时）：排队期间可能正好清空了某个账号，
  /// 入队时取好的旧快照会在清除之后把那个账号的名字又写回盘上，重启就复活了。
  private func flush() {
    guard loaded else { return }
    let url = storageURL
    let writeDelay = writeDelayNanoseconds
    let previous = writeTask
    writeTask = Task { @MainActor [weak self] in
      await previous?.value
      guard let self else { return }
      let snapshot = self.persistableAccounts()
      await Task.detached(priority: .utility) {
        if writeDelay > 0 { try? await Task.sleep(nanoseconds: writeDelay) }
        _ = Self.writeToDisk(snapshot, url)
      }.value
    }
  }

  /// 清理失败后，别的账号触发写盘也不能把已登出分区的名字写回去。
  private func persistableAccounts() -> [String: SearchSuggestionBucket] {
    var snapshot = byAccount
    for key in pendingDeletions { snapshot[key] = nil }
    return snapshot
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

  /// 读盘结果。缺文件是正常情况（首次启动），读失败不能当成空库。
  private nonisolated enum DiskRead: Sendable {
    case missing
    case loaded([String: SearchSuggestionBucket])
    case failed
  }

  private nonisolated static func readFromDisk(_ url: URL?) -> DiskRead {
    guard let url else { return .missing }
    guard let data = try? Data(contentsOf: url) else {
      // 文件不存在是正常情况；存在却读不出来才算失败。
      return FileManager.default.fileExists(atPath: url.path) ? .failed : .missing
    }
    do {
      let payload = try JSONDecoder().decode(SearchSuggestionPayload.self, from: data)
      guard payload.version == 1 else {
        Logger.error("[SearchSuggestions] 落盘版本不支持: \(payload.version)")
        return .failed
      }
      return .loaded(payload.profiles)
    } catch {
      Logger.error("[SearchSuggestions] 读取失败: \(error)")
      return .failed
    }
  }

  private nonisolated static func writeToDisk(
    _ payload: [String: SearchSuggestionBucket], _ url: URL?
  ) -> Bool {
    guard let url else { return true }
    do {
      let data = try JSONEncoder().encode(SearchSuggestionPayload(version: 1, profiles: payload))
      try data.write(to: url, options: .atomic)
      return true
    } catch {
      Logger.error("[SearchSuggestions] 写入失败: \(error)")
      return false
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
