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

  /// 清空或后台读盘完成时递增；已打开的搜索页据此把正在显示的补全候选立即撤下、
  /// 设置页据此重算记录摘要。收集本身不递增，浏览页面不该让搜索页反复重算。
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
    flushDelayNanoseconds: UInt64 = 4_000_000_000,
    writeDelayNanoseconds: UInt64 = 0
  ) {
    self.storageURL = storageURL
    self.flushDelayNanoseconds = flushDelayNanoseconds
    self.writeDelayNanoseconds = writeDelayNanoseconds
  }

  // MARK: - 读取

  /// 首次使用前把盘上的记录读进内存；反复调用只读一次。
  func prepare() async {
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
    for (profileKey, names) in pendingNames {
      var bucket = merged[profileKey] ?? [:]
      _ = merge(names, into: &bucket, at: Date())
      trimIfNeeded(&bucket)
      merged[profileKey] = bucket
    }
    pendingNames = [:]
    byProfile = merged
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

  /// 这个账号有没有补全记录（含还没读盘时先收下的名字）。设置页据此决定是否显示「无记录」。
  func hasRecords(profileKey: String?) -> Bool {
    guard let profileKey else { return false }
    return !(byProfile[profileKey]?.isEmpty ?? true) || !(pendingNames[profileKey]?.isEmpty ?? true)
  }

  /// 只给测试用：还没读盘时先收下的名字条数。
  func pendingNameCount(profileKey: String) -> Int {
    pendingNames[profileKey]?.count ?? 0
  }

  // MARK: - 记录

  /// 写入的最终落点，**不判断会话**：生产代码请走下面的 `using:` 入口。
  /// 直接入口只留给已自行确认过写入资格的调用方和测试。
  func record(_ names: [String], profileKey: String?) {
    guard let profileKey else { return }
    let cleaned = names.compactMap(Self.normalizedName)
    guard !cleaned.isEmpty else { return }

    guard loaded else {
      // 待处理也走去重与容量上限：读盘一直失败时不能无限堆积，也不能每批都重试读坏文件。
      var pending = pendingNames[profileKey] ?? []
      var seen = Set(pending.map { $0.lowercased() })
      for name in cleaned where seen.insert(name.lowercased()).inserted {
        pending.append(name)
      }
      if pending.count > Self.maximumCount {
        pending = Array(pending.suffix(Self.maximumCount))
      }
      pendingNames[profileKey] = pending
      // 没进过搜索页也可能在浏览推荐/探索/详情时收集到名字；这里补一次读盘，
      // 读完后 `finishLoading` 会并入 pending 并排写盘，否则这批名字重启就丢。
      // 已经确认读失败的话不再自动重试，等页面主动 `prepare()`。
      if loadingTask == nil, !loadFailed { Task { await self.prepare() } }
      return
    }
    var bucket = byProfile[profileKey] ?? [:]
    guard merge(cleaned, into: &bucket, at: Date()) else { return }
    trimIfNeeded(&bucket)
    byProfile[profileKey] = bucket
    scheduleFlush()
  }

  // MARK: - 自动收集（浏览页面）

  /// 浏览页面读到什么就收什么，属于自动维护性写入：待核对或首次未核实时只读不写。
  ///
  /// 本库会在超过上限时淘汰最久没出现的条目并覆写磁盘，这部分数据归原账号所有，
  /// 待核对期间不得自动淘汰或覆写；收口在这里，调用点不再各自判断会话状态。
  /// `invalidate()` 只改有效性、不清 `session`，所以失效检查也要并进来，
  /// 否则显式传冻结 `profileKey` 的调用方会绕过实例失效。
  /// 可注入，回归用它构造「会话不允许维护账号」的场景，不必伪造整个会话。
  var canCollectAutomatically: (APIService) -> Bool = {
    $0.isValid && $0.session.canMaintainAccount
  }

  /// `profileKey` 由调用方在请求发起时冻结：回调里现读会把旧账号页面读到的名字写进新账号；
  /// 省略即按当前账号收。
  func record(_ names: [String], using apiService: APIService, profileKey: String? = nil) {
    guard canCollectAutomatically(apiService) else { return }
    record(names, profileKey: profileKey ?? apiService.profileKey)
  }

  func recordMedia(_ items: [MediaInfo], using apiService: APIService, profileKey: String? = nil) {
    record(items.compactMap(\.cleanedTitle), using: apiService, profileKey: profileKey)
  }

  func recordPersons(_ items: [Person], using apiService: APIService, profileKey: String? = nil) {
    record(items.compactMap(\.name), using: apiService, profileKey: profileKey)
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
  func clear(profileKey: String?) async -> Bool {
    guard let profileKey else { return false }
    await prepare()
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
      guard self.byProfile[profileKey] != nil || self.pendingNames[profileKey] != nil else {
        outcome.value = true
        return
      }
      var next = self.byProfile
      next[profileKey] = nil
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
      self.byProfile[profileKey] = nil
      self.pendingNames[profileKey] = nil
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
  /// 没读盘前 `byProfile` 还是空的，此时落盘会把盘上（含其他账号）的记录覆盖掉，一律不写。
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
      let snapshot = self.byProfile
      await Task.detached(priority: .utility) {
        if writeDelay > 0 { try? await Task.sleep(nanoseconds: writeDelay) }
        _ = Self.writeToDisk(snapshot, url)
      }.value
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
