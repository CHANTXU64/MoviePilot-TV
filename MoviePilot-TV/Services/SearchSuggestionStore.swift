import Combine
import CryptoKit
import Foundation

/// 每个已核实的账号有独立的补全缓存。分区只在首次使用时读取，登出清理与写盘串行。
@MainActor
final class SearchSuggestionStore: ObservableObject {
  nonisolated deinit {}

  @Published private(set) var revision = 0
  static let maximumCount = SuggestionTier.allCases.reduce(0) { $0 + $1.capacity }
  private static let pendingDeletionKey = "MP_SEARCH_PENDING_LOGOUT_DELETIONS"
  private let deletionDefaults: UserDefaults?
  private var pendingDeletions: Set<String>
  private let storageURL: URL?
  #if TESTING
    var flushDelayNanoseconds: UInt64
  #else
    private let flushDelayNanoseconds: UInt64
  #endif
  private let writeDelayNanoseconds: UInt64
  private(set) var diskReadAttempts = 0

  private final class Partition {
    nonisolated deinit {}

    var index = SearchSuggestionIndex()
    var loaded = false
    var failed = false
    var loading: Task<SearchSuggestionIndex?, Never>?
    var dirty = false
    var detailLoads = Set<UUID>()
    var related: [@MainActor () async -> Void] = []
    var preparing: Task<Void, Never>?
    var flush: Task<Void, Never>?
    var writing: Task<Bool, Never>?

    var isCollecting: Bool { !detailLoads.isEmpty || preparing != nil }

    func cancelFlush() {
      flush?.cancel()
      flush = nil
    }

    func cancelRelated() {
      preparing?.cancel()
      preparing = nil
      related.removeAll()
    }
  }

  private var partitions: [String: Partition] = [:]

  init(
    storageURL: URL? = SearchSuggestionStore.defaultStorageURL,
    deletionDefaults: UserDefaults? = nil,
    flushDelayNanoseconds: UInt64 = 30_000_000_000,
    writeDelayNanoseconds: UInt64 = 0
  ) {
    self.storageURL = storageURL
    self.deletionDefaults = storageURL == nil ? nil : deletionDefaults
    pendingDeletions = Set(self.deletionDefaults?.stringArray(forKey: Self.pendingDeletionKey) ?? [])
    self.flushDelayNanoseconds = flushDelayNanoseconds
    self.writeDelayNanoseconds = writeDelayNanoseconds
  }

  /// v1 混存的名字没有类型、来源和等级，无法可靠分档。独立于用户主动提交的搜索历史。
  nonisolated static let defaultStorageURL = FileManager.default.urls(
    for: .cachesDirectory, in: .userDomainMask
  ).first?.appendingPathComponent("SearchSuggestions", isDirectory: true)

  func fileURL(for key: String) -> URL? {
    guard let storageURL else { return nil }
    let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    return storageURL.appendingPathComponent(digest + ".json")
  }

  private func partition(_ key: String) -> Partition {
    if let existing = partitions[key] { return existing }
    let state = Partition()
    partitions[key] = state
    return state
  }

  func prepare(accountKey: String?) async {
    // 先固定请求分区，切换期间完成的旧清理不能重新打开已释放的账号。
    let requested = accountKey.map(partition)
    for key in pendingDeletions {
      let cleared = await clear(accountKey: key, logoutOnly: true)
      if cleared, key != accountKey, let state = partitions[key], !state.dirty {
        discardInactivePartition(key, state)
      }
    }
    guard let key = accountKey, let requested, partitions[key] === requested,
      !pendingDeletions.contains(key) else { return }
    await load(key, requested)
  }

  private func load(_ key: String, _ state: Partition) async {
    guard !state.loaded, partitions[key] === state, !pendingDeletions.contains(key) else { return }
    let read: Task<SearchSuggestionIndex?, Never>
    if let current = state.loading {
      read = current
    } else {
      let url = fileURL(for: key)
      diskReadAttempts += 1
      read = Task.detached(priority: .utility) { Self.read(url) }
      state.loading = read
    }
    let result = await read.value
    guard !state.loaded, state.loading == read else { return }
    state.loading = nil
    guard var loaded = result else {
      state.failed = true
      return
    }
    state.failed = false
    // 读盘期间的入库也有独立分档和容量上限。磁盘损坏时保留这些名字，不能覆盖原文件。
    if state.dirty { loaded.merge(state.index.snapshot) }
    state.index = loaded
    state.loaded = true
    revision &+= 1
    if state.dirty { scheduleFlush(key, state) }
  }

  /// 切换会话时，等离开的账号写完再释放；快速切回不能丢掉新记录。
  private func release(accountKey key: String) {
    guard let state = partitions[key] else { return }
    // 先结束旧页面的所有收集，再把最后一次保存排到已有写盘之后。
    state.cancelFlush()
    state.cancelRelated()
    state.detailLoads.removeAll()
    let job = enqueue(key, state, .release)
    Task {
      await finish(job, state)
      discardInactivePartition(key, state)
    }
  }

  /// 切换账号仅释放内存。写盘失败时保留磁盘上最后成功保存的版本。
  private func discardInactivePartition(_ key: String, _ state: Partition) {
    guard activeKey != key, partitions[key] === state, state.writing == nil, state.flush == nil else { return }
    state.cancelRelated()
    state.loading?.cancel()
    state.loading = nil
    partitions[key] = nil
  }

  private var activeKey: String?
  func activate(_ key: String?) {
    guard key != activeKey || !pendingDeletions.isEmpty else { return }
    if let old = activeKey, old != key { release(accountKey: old) }
    activeKey = key
    Task {
      guard activeKey == key else { return }
      await prepare(accountKey: key)
    }
  }

  func snapshot(accountKey: String?) -> SearchSuggestionSnapshot {
    guard let key = accountKey, !pendingDeletions.contains(key),
      let state = partitions[key], state.loaded else { return .init(rows: []) }
    return state.index.snapshot
  }

  func hasRecords(accountKey: String?) -> Bool {
    guard let key = accountKey, !pendingDeletions.contains(key) else { return false }
    return (partitions[key]?.index.count ?? 0) > 0
  }

  func pendingNameCount(accountKey: String) -> Int {
    guard let state = partitions[accountKey], !state.loaded else { return 0 }
    return state.index.count
  }

  func collect(_ names: [SuggestionName], tier: SuggestionTier, accountKey: String?) {
    guard let key = accountKey, !names.isEmpty, !pendingDeletions.contains(key) else { return }
    let state = partition(key)
    let wasEmpty = state.index.count == 0
    let changed = state.index.add(names, tier: tier)
    if changed {
      state.dirty = true
      if wasEmpty { revision &+= 1 }
    }
    guard state.dirty else { return }
    if state.loaded {
      // 重复轮询不推迟已排队的写盘；上次写入失败的分区仍可借下次收集重试。
      if changed || (state.flush == nil && state.writing == nil) { scheduleFlush(key, state) }
    } else if !state.failed && state.loading == nil && wasEmpty {
      Task { await load(key, state) }
    }
  }

  /// 进详情时，即使新页面还没拿到片名，也让上一页等待落盘的数据避开转场。
  func postponeFlush(accountKey: String?) {
    guard let key = accountKey, let state = partitions[key], state.dirty else { return }
    scheduleFlush(key, state)
  }

  /// 嵌套详情和并发的首批请求共用一个静默窗口。离开账号、显式清除不等首屏。
  func beginDetailLoad(accountKey: String?) -> (@MainActor () -> Void)? {
    guard let key = accountKey, !pendingDeletions.contains(key) else { return nil }
    let state = partition(key)
    let id = UUID()
    state.detailLoads.insert(id)
    state.cancelFlush()
    return { [weak self, weak state] in
      guard let self, let state, state.detailLoads.remove(id) != nil else { return }
      self.scheduleFlush(key, state)
    }
  }

  /// 首屏先处理图片和焦点。关联行按到达顺序处理，分页共用额度，页面退出不用等待。
  func collectRelated(accountKey key: String, _ work: @escaping @MainActor () async -> Void) {
    guard !pendingDeletions.contains(key) else { return }
    let state = partition(key)
    state.related.append(work)
    guard state.preparing == nil else { return }
    state.cancelFlush()
    state.preparing = Task(priority: .utility) { [weak self, weak state] in
      try? await Task.sleep(for: .milliseconds(500))
      guard !Task.isCancelled, let state else { return }
      while !state.related.isEmpty {
        let batch = state.related
        state.related.removeAll()
        for collect in batch {
          await collect()
          guard !Task.isCancelled else { return }
        }
      }
      state.preparing = nil
      self?.scheduleFlush(key, state)
    }
  }

  func markForLogoutDeletion(accountKey key: String) {
    if let state = partitions[key] {
      state.cancelRelated()
      state.index = SearchSuggestionIndex()
      state.dirty = false
      state.cancelFlush()
    }
    guard pendingDeletions.insert(key).inserted else { return }
    deletionDefaults?.set(pendingDeletions.sorted(), forKey: Self.pendingDeletionKey)
    revision &+= 1
  }

  @discardableResult
  func clear(accountKey: String?, logoutOnly: Bool = false) async -> Bool {
    guard let key = accountKey else { return false }
    // 显式清除只删除目标账号的文件，无须先成功解码。读盘或网络失败不会触发这里。
    if logoutOnly && !pendingDeletions.contains(key) { return true }
    let state = partition(key)
    return await finish(enqueue(key, state, .clear(logoutOnly: logoutOnly)), state)
  }

  private func scheduleFlush(_ key: String, _ state: Partition) {
    guard state.loaded, state.dirty, !state.isCollecting,
      partitions[key] === state, !pendingDeletions.contains(key) else { return }
    state.cancelFlush()
    let delay = flushDelayNanoseconds
    state.flush = Task { [weak self, weak state] in
      if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
      guard !Task.isCancelled, let self, let state else { return }
      state.flush = nil
      await self.finish(self.enqueue(key, state, .automatic), state)
    }
  }

  private enum Write: Equatable {
    case automatic, release, immediate
    case clear(logoutOnly: Bool)
  }

  /// 排队后再取快照，保证清除之后的写盘不会恢复旧名字。普通写盘期间新到的数据仍为 dirty。
  private func enqueue(_ key: String, _ state: Partition, _ operation: Write) -> Task<Bool, Never> {
    let previous = state.writing
    let job = Task { @MainActor in
      _ = await previous?.value
      guard partitions[key] === state else { return true }
      let snapshot: SearchSuggestionSnapshot?
      if case .clear(let logoutOnly) = operation {
        if logoutOnly && !pendingDeletions.contains(key) { return true }
        snapshot = nil
      } else {
        guard state.dirty, !pendingDeletions.contains(key) else { return true }
        if operation == .automatic {
          guard !state.isCollecting, state.flush == nil else { return true }
        } else {
          if !state.loaded { await load(key, state) }
          guard state.loaded, state.dirty, !pendingDeletions.contains(key) else { return true }
          // 快速切回时保留新页面的计时，尚未排期的改动恢复正常延迟保存。
          if operation == .release && activeKey == key {
            if state.flush == nil { scheduleFlush(key, state) }
            return true
          }
          state.cancelFlush()
        }
        state.dirty = false
        snapshot = state.index.snapshot
      }
      let url = fileURL(for: key)
      let delay = writeDelayNanoseconds
      let ok = await Task.detached(priority: .utility) {
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        return Self.write(snapshot, url)
      }.value
      guard ok else {
        if snapshot != nil { state.dirty = true }
        return false
      }
      if case .clear = operation {
        state.cancelRelated()
        state.loading?.cancel()
        state.loading = nil
        state.loaded = true
        state.failed = false
        state.cancelFlush()
        state.index = SearchSuggestionIndex()
        state.dirty = false
        if pendingDeletions.remove(key) != nil {
          deletionDefaults?.set(pendingDeletions.sorted(), forKey: Self.pendingDeletionKey)
        }
        revision &+= 1
      }
      return true
    }
    state.writing = job
    return job
  }

  @discardableResult
  private func finish(_ job: Task<Bool, Never>, _ state: Partition) async -> Bool {
    let result = await job.value
    if state.writing == job { state.writing = nil }
    return result
  }

  func persistNow() async {
    await prepare(accountKey: nil)
    for (key, state) in partitions {
      await state.preparing?.value
      if let writing = state.writing { await finish(writing, state) }
      guard partitions[key] === state, state.dirty else { continue }
      await finish(enqueue(key, state, .immediate), state)
    }
  }

  func waitForPendingWrites() async {
    for state in partitions.values { _ = await state.writing?.value }
  }

  private nonisolated struct Payload: Codable {
    let version: Int
    let tiers: [[SuggestionName]]
  }

  private nonisolated static func read(_ url: URL?) -> SearchSuggestionIndex? {
    var index = SearchSuggestionIndex()
    guard let url else { return index }
    do {
      let data = try Data(contentsOf: url)
      let payload = try JSONDecoder().decode(Payload.self, from: data)
      guard payload.version == 2, payload.tiers.count == SuggestionTier.allCases.count else {
        throw CocoaError(.fileReadCorruptFile)
      }
      for (tier, rows) in zip(SuggestionTier.allCases, payload.tiers) {
        index.add(rows, tier: tier)
      }
      return index
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return index
    } catch {
      Logger.error("[SearchSuggestions] 补全库读取失败，暂不写盘")
      return nil
    }
  }

  private nonisolated static func write(_ snapshot: SearchSuggestionSnapshot?, _ url: URL?) -> Bool {
    guard let url else { return true }
    do {
      let manager = FileManager.default
      if let snapshot {
        let tiers = snapshot.rows.map { $0.reversed().compactMap { $0?.value } }
        let data = try JSONEncoder().encode(Payload(version: 2, tiers: tiers))
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
      } else {
        var directory: ObjCBool = false
        if manager.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue {
          throw CocoaError(.fileWriteUnknown)
        }
        try manager.removeItem(at: url)
      }
      return true
    } catch let error as CocoaError where snapshot == nil && error.code == .fileNoSuchFile {
      return true
    } catch {
      Logger.error("[SearchSuggestions] 补全库写入或清除失败")
      return false
    }
  }
}
