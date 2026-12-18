import Combine
import Foundation

/// 账号本地数据的写入性质。由仓库统一控制已核实、待核对、首次未核实与实例失效四种状态下的资格。
enum AccountDataWritePolicy {
  /// 用户主动修改的偏好、手动清除记忆、试看取消意图、试看规则保存，以及已发写入的明确回执。
  case userIntent
  /// 自动迁移旧键、完整站点域裁剪、读选轨记忆时的身份合并回写、坏选版自动淘汰，
  /// 以及试看对账推进产生的本地状态维护。仅在归属已核实且无待迁移任务时允许。
  case maintenance
  /// 显式例外：设置页读到服务器过滤规则列表后，立即清除已不存在的硬/软过滤规则 ID。
  /// 搜索会直接使用保存的规则 ID（缺失硬规则会排除全部结果），不能只在设置页回退显示，
  /// 因此待核对与首次未核实期间仍允许清除，实例失效时拒绝。
  case reconcileActiveFilter
}

/// 账号偏好项标识，集中维护磁盘键名与旧版迁移规则。
/// 当前 10 项保持既有按 `profileKey` 分区的磁盘键名，阶段 6 迁入 `AccountIdentity` 分区时只改此处。
enum AccountPreferenceID: Hashable, CaseIterable {
  case homeLatestMediaServer
  case homeContinueWatchingServer
  case defaultSearchSites
  case defaultSubtitleSearchSites
  case defaultMediaSearchSource
  case hardFilterRuleID
  case softFilterRuleID
  case trackSettings
  case trackMemory
  case playbackVersionMemory

  func storageKey(profileKey: String) -> String {
    switch self {
    case .homeLatestMediaServer: "home.latestMedia.selectedServer.v2_\(profileKey)"
    case .homeContinueWatchingServer: "home.continueWatching.selectedServer.v1_\(profileKey)"
    case .defaultSearchSites: "defaultSearchSites_\(profileKey)"
    case .defaultSubtitleSearchSites: "defaultSubtitleSearchSites_\(profileKey)"
    case .defaultMediaSearchSource: "defaultMediaSearchSource_\(profileKey)"
    case .hardFilterRuleID: "selectedCustomFilterRuleId_\(profileKey)"
    case .softFilterRuleID: "selectedSoftFilterRuleId_\(profileKey)"
    case .trackSettings: "playback.trackSettings.\(profileKey)"
    case .trackMemory: "playback.trackMemory.\(profileKey)"
    case .playbackVersionMemory: "playback.versionMemory.\(profileKey)"
    }
  }

  fileprivate func legacyMigrationKey(baseURL: String, username: String?) -> String? {
    switch self {
    case .homeLatestMediaServer:
      return "home.latestMedia.selectedServer.v1"
    case .defaultSearchSites, .defaultSubtitleSearchSites, .defaultMediaSearchSource,
      .hardFilterRuleID, .softFilterRuleID:
      guard let username, !username.isEmpty else { return nil }
      let prefix: String
      switch self {
      case .defaultSearchSites: prefix = "defaultSearchSites"
      case .defaultSubtitleSearchSites: prefix = "defaultSubtitleSearchSites"
      case .defaultMediaSearchSource: prefix = "defaultMediaSearchSource"
      case .hardFilterRuleID: prefix = "selectedCustomFilterRuleId"
      case .softFilterRuleID: prefix = "selectedSoftFilterRuleId"
      default: return nil
      }
      return "\(prefix)_\(baseURL)_\(username)"
    case .homeContinueWatchingServer, .trackSettings, .trackMemory, .playbackVersionMemory:
      return nil
    }
  }
}

/// 跨会话的账号本地数据仓库，由 `SessionManager` 持有。
/// 统一负责账号偏好存储底层、试看分区迁移调度与按 `AccountIdentity` 清理本机数据。
@MainActor
final class AccountDataStore {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  struct TrialPartitionPreparation {
    let upgradedFromLegacy: Bool
    let migrationCompleted: Bool
  }

  let defaults: UserDefaults
  private let shelfStore: TopShelfSharedStore?

  init(defaults: UserDefaults = .standard, shelfStore: TopShelfSharedStore? = nil) {
    self.defaults = defaults
    self.shelfStore = shelfStore
  }

  func hasOutgoingTrialJournal(for account: AccountIdentity) -> Bool {
    EpisodeTrialStorage.hasOutgoingJournal(for: account, defaults: defaults)
  }

  func hasTrialData(for account: AccountIdentity) -> Bool {
    EpisodeTrialStorage.hasData(for: account, defaults: defaults)
  }

  func prepareTrialPartition(
    for account: AccountIdentity, ownership: inout AccountOwnership
  ) -> TrialPartitionPreparation {
    ownership.bindTrialMigration(to: account)
    let freshFallback = account.owner == .unsupported
      && !EpisodeTrialStorage.hasData(for: account, defaults: defaults)
    var upgradedFromLegacy = false
    if let source = ownership.trialMigration?.source {
      upgradedFromLegacy = source.hasPrefix(EpisodeTrialStorage.legacyPrefix)
      if EpisodeTrialStorage.migrate(from: source, to: account, defaults: defaults) {
        ownership.trialMigration = nil
      } else {
        return TrialPartitionPreparation(upgradedFromLegacy: upgradedFromLegacy, migrationCompleted: false)
      }
    }
    // 不把退出或重登前遗留的整个分区转交给后来拿到同一编号的人。
    if freshFallback, ownership.trialMigration == nil {
      ownership.migrationSource = account.trialKey
    }
    return TrialPartitionPreparation(upgradedFromLegacy: upgradedFromLegacy, migrationCompleted: true)
  }

  /// 按账号归属清理本机数据（试看分区、已绑定迁移来源、未完成迁出回滚与主屏账号数据）。
  /// 仍按 `profileKey` 分区的偏好不在此清除，避免误删同编号的其他 owner，留到阶段 6 迁入归属分区后补齐。
  func clearAccount(
    _ account: AccountIdentity,
    ownership: AccountOwnership,
    afterTrialCleared: (AccountOwnership, _ affectsAccount: (AccountIdentity?) -> Bool) -> Void
  ) throws {
    var updatedOwnership = ownership
    let affected = try EpisodeTrialStorage.clear(account, ownership: &updatedOwnership, defaults: defaults)
    afterTrialCleared(updatedOwnership) { current in
      guard let current else { return false }
      return affected.contains(current.trialKey)
    }
    try shelfStore?.clearAccount(account.shelfKey)
  }
}

/// 绑定到单个 `APIService` 实例的账号数据访问入口。
/// 实例失效后一律拒绝读写；待核对与首次未核实时按写入性质分流，业务不再手拼存储键或直接判断 `canMaintainAccount`。
@MainActor
final class AccountDataScope {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  struct OpenedTrialPartition {
    let account: AccountIdentity
    let credentials: [EpisodeTrialCredential]
  }

  private weak var apiService: APIService?
  let store: AccountDataStore
  private let preferenceChangeSubject = PassthroughSubject<AccountPreferenceID, Never>()

  /// 按偏好键发布的变更流。供消费方按需订阅，避免无关偏好触发整屏刷新。
  var preferenceChanges: AnyPublisher<AccountPreferenceID, Never> {
    preferenceChangeSubject.eraseToAnyPublisher()
  }

  func changes(for ids: Set<AccountPreferenceID>) -> AnyPublisher<AccountPreferenceID, Never> {
    preferenceChangeSubject.filter { ids.contains($0) }.eraseToAnyPublisher()
  }

  init(apiService: APIService, store: AccountDataStore) {
    self.apiService = apiService
    self.store = store
  }

  private var validService: APIService? {
    guard let apiService, apiService.isValid else { return nil }
    return apiService
  }

  /// 当前实例是否存在可用的偏好分区；实例失效或未登录时为 nil。
  var preferencePartitionID: String? {
    validService?.profileKey
  }

  var hasPreferenceAccount: Bool {
    preferencePartitionID != nil
  }

  // MARK: - 账号偏好（当前按 profileKey 分区）

  private func allowsPreferenceWrite(_ policy: AccountDataWritePolicy, service: APIService) -> Bool {
    switch policy {
    case .userIntent, .reconcileActiveFilter:
      return true
    case .maintenance:
      return service.session.canMaintainAccount
    }
  }

  private func resolvedPreferenceKey(for id: AccountPreferenceID) -> (service: APIService, key: String)? {
    guard let service = validService, let profileKey = service.profileKey else { return nil }
    let key = id.storageKey(profileKey: profileKey)
    migrateLegacyPreferenceIfAllowed(id, targetKey: key, service: service)
    return (service, key)
  }

  private func migrateLegacyPreferenceIfAllowed(
    _ id: AccountPreferenceID, targetKey: String, service: APIService
  ) {
    guard service.session.canMaintainAccount,
      store.defaults.object(forKey: targetKey) == nil,
      let legacyKey = id.legacyMigrationKey(
        baseURL: service.baseURL, username: service.currentUser?.user_name)
    else { return }
    let legacyValue: Any?
    if id == .homeLatestMediaServer {
      legacyValue = store.defaults.string(forKey: legacyKey)
    } else {
      legacyValue = store.defaults.object(forKey: legacyKey)
    }
    guard let legacyValue else { return }
    store.defaults.set(legacyValue, forKey: targetKey)
    store.defaults.removeObject(forKey: legacyKey)
  }

  func string(for id: AccountPreferenceID) -> String? {
    guard let (_, key) = resolvedPreferenceKey(for: id) else { return nil }
    return store.defaults.string(forKey: key)
  }

  @discardableResult
  func setString(
    _ value: String?, for id: AccountPreferenceID, policy: AccountDataWritePolicy = .userIntent
  ) -> Bool {
    guard let (service, key) = resolvedPreferenceKey(for: id),
      allowsPreferenceWrite(policy, service: service)
    else { return false }
    if let value {
      store.defaults.set(value, forKey: key)
    } else {
      store.defaults.removeObject(forKey: key)
    }
    preferenceChangeSubject.send(id)
    return true
  }

  func intSet(for id: AccountPreferenceID) -> Set<Int> {
    guard let (_, key) = resolvedPreferenceKey(for: id) else { return [] }
    let array = store.defaults.array(forKey: key) as? [Int] ?? []
    return Set(array)
  }

  @discardableResult
  func setIntSet(
    _ values: Set<Int>, for id: AccountPreferenceID, policy: AccountDataWritePolicy = .userIntent
  ) -> Bool {
    guard let (service, key) = resolvedPreferenceKey(for: id),
      allowsPreferenceWrite(policy, service: service)
    else { return false }
    let sorted = values.sorted()
    if sorted.isEmpty {
      store.defaults.removeObject(forKey: key)
    } else {
      store.defaults.set(sorted, forKey: key)
    }
    preferenceChangeSubject.send(id)
    return true
  }

  func data(for id: AccountPreferenceID) -> Data? {
    guard let (_, key) = resolvedPreferenceKey(for: id) else { return nil }
    return store.defaults.data(forKey: key)
  }

  @discardableResult
  func setData(
    _ data: Data?, for id: AccountPreferenceID, policy: AccountDataWritePolicy = .userIntent
  ) -> Bool {
    guard let (service, key) = resolvedPreferenceKey(for: id),
      allowsPreferenceWrite(policy, service: service)
    else { return false }
    if let data {
      store.defaults.set(data, forKey: key)
    } else {
      store.defaults.removeObject(forKey: key)
    }
    preferenceChangeSubject.send(id)
    return true
  }

  // MARK: - 试看分区（按 AccountIdentity 归属分区）

  /// 归属已确定且不存在未完成迁入/迁出日志时打开分区并解码凭据。
  /// 凭据损坏时返回 nil，避免业务把分区当成空的而误删仍在进行的试看订阅。
  func openTrialPartition() -> OpenedTrialPartition? {
    guard let service = validService,
      let account = service.session.account,
      service.session.pendingTrialMigration == nil,
      !store.hasOutgoingTrialJournal(for: account)
    else { return nil }
    let credentialsKey = EpisodeTrialStorage.key(for: account, slot: .credentials)
    let saved: [EpisodeTrialCredential]
    if let data = store.defaults.data(forKey: credentialsKey) {
      do {
        saved = try JSONDecoder().decode([EpisodeTrialCredential].self, from: data)
      } catch {
        Logger.warning("[试看] 暂时无法读取本机试看记录")
        return nil
      }
    } else {
      saved = []
    }
    return OpenedTrialPartition(account: account, credentials: saved)
  }

  func canRecordTrialIntent(for account: AccountIdentity) -> Bool {
    guard let service = validService,
      service.session.account == account,
      service.session.pendingTrialMigration == nil,
      !store.hasOutgoingTrialJournal(for: account)
    else { return false }
    return true
  }

  func canMaintainTrial(for account: AccountIdentity) -> Bool {
    guard let service = validService,
      service.session.canMaintainAccount,
      service.session.account == account,
      service.session.pendingTrialMigration == nil,
      !store.hasOutgoingTrialJournal(for: account)
    else { return false }
    return true
  }

  func readTrialData(_ slot: EpisodeTrialStorage.Slot, for account: AccountIdentity) -> Data? {
    guard let service = validService, service.session.account == account else { return nil }
    return store.defaults.data(forKey: EpisodeTrialStorage.key(for: account, slot: slot))
  }

  func readTrialFlag(_ slot: EpisodeTrialStorage.Slot, for account: AccountIdentity) -> Bool {
    guard let service = validService, service.session.account == account else { return false }
    return store.defaults.bool(forKey: EpisodeTrialStorage.key(for: account, slot: slot))
  }

  func writeTrialData(
    _ data: Data, to slot: EpisodeTrialStorage.Slot, for account: AccountIdentity,
    policy: AccountDataWritePolicy
  ) throws {
    guard allowsTrialWrite(policy, for: account) else { throw CancellationError() }
    store.defaults.set(data, forKey: EpisodeTrialStorage.key(for: account, slot: slot))
  }

  /// 同时保存凭据和下载跟踪：先写下载回执再写凭据，两次写入之间中断时不会丢掉跟踪。
  func writeTrialState(
    credentials: Data, downloads: Data?, for account: AccountIdentity,
    policy: AccountDataWritePolicy = .maintenance
  ) throws {
    guard allowsTrialWrite(policy, for: account) else { throw CancellationError() }
    if let downloads {
      store.defaults.set(downloads, forKey: EpisodeTrialStorage.key(for: account, slot: .downloads))
    }
    store.defaults.set(credentials, forKey: EpisodeTrialStorage.key(for: account, slot: .credentials))
  }

  @discardableResult
  func setTrialFlag(
    _ value: Bool?, for slot: EpisodeTrialStorage.Slot, account: AccountIdentity,
    policy: AccountDataWritePolicy = .maintenance
  ) -> Bool {
    guard allowsTrialWrite(policy, for: account) else { return false }
    let key = EpisodeTrialStorage.key(for: account, slot: slot)
    if let value {
      store.defaults.set(value, forKey: key)
    } else {
      store.defaults.removeObject(forKey: key)
    }
    return true
  }

  private func allowsTrialWrite(_ policy: AccountDataWritePolicy, for account: AccountIdentity) -> Bool {
    switch policy {
    case .userIntent:
      return canRecordTrialIntent(for: account)
    case .maintenance:
      return canMaintainTrial(for: account)
    case .reconcileActiveFilter:
      return false
    }
  }

  #if TESTING
    func clearTrialDataForTesting(for account: AccountIdentity) {
      for slot in EpisodeTrialStorage.Slot.allCases {
        store.defaults.removeObject(forKey: EpisodeTrialStorage.key(for: account, slot: slot))
      }
    }
  #endif
}
