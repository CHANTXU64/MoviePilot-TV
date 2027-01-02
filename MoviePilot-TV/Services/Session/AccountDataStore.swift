import Combine
import Foundation

/// 账号偏好的写入性质。由仓库统一控制已核实、待核对、首次未核实与实例失效四种状态下的资格。
enum AccountPreferenceWritePolicy {
  /// 用户主动修改的偏好、手动选轨/选版以及手动清除记忆。实例有效即可保存。
  case userIntent
  /// 自动迁移旧键、完整站点域裁剪、读选轨记忆时的身份合并回写、坏选版自动淘汰。仅在归属已核实后执行。
  case maintenance
  /// 显式例外：设置页读到服务器过滤规则列表后，立即清除已不存在的硬/软过滤规则 ID。
  /// 搜索会直接使用保存的规则 ID（缺失硬规则会排除全部结果），不能只在设置页回退显示，
  /// 因此待核对与首次未核实期间仍允许清除，实例失效时拒绝。
  case reconcileActiveFilter
}

/// 试看分区的写入性质。
/// `.userIntent` 与 `.sentReceipt` 当前共享相同的写入资格（分区已打开且实例有效即可落盘），拆成两档只为显式区分写入来源。
enum AccountTrialWritePolicy {
  /// 用户主动取消试看意图与保存试看规则。分区已打开且实例有效时允许。
  case userIntent
  /// 已发出的创建/补搜写入收到的明确回执、阻塞步骤与失败原因。分区已打开且实例有效时允许。
  case sentReceipt
  /// 试看对账推进产生的本地状态维护（新建/删除凭据、下载跟踪、结局与过滤组标记）。仅在归属已核实后执行。
  case maintenance
}

/// 账号偏好项标识，集中维护磁盘键名与旧版迁移规则。
nonisolated enum AccountPreferenceID: String, Hashable, CaseIterable {
  case homeLatestMediaServer
  case homeContinueWatchingServer
  /// 订阅页停在「订阅」「日历」还是「历史」。
  case subscriptionsPageMode
  case defaultSearchSites
  case defaultSubtitleSearchSites
  case defaultMediaSearchSource
  case hardFilterRuleID
  case softFilterRuleID
  case trackSettings
  case skipIntro, playNextAtCredits, seriesSkipMemory
  case trackMemory
  case playbackVersionMemory
  case episodeFileMemory
  case movieFileMemory
  case lastPlayedMovieFiles
  case lastPlayedSeriesServers
  case bluRaySettings
  case bluRayMemory
  case bluRayPlaylists
  case discSearchResults = "discIndex"
  case bluRayBookmarkKey
  case localWatchPositions
  case recommendVisibility
  case recommendOrder
  case exploreVisibility
  case exploreOrder
  case exploreDefault
  case mediaLibraryVisibility
  case mediaLibraryOrder
  /// 每个库各自的排序和筛选，按库编号存。
  case mediaLibraryBrowse
  case showContinueWatching
  case showLatestMedia
  case autoRecognizeLibraryItems
  case libraryRecognitionHistory
  /// 要不要「直播」页，默认要。
  case showsLiveTVPage
  /// 电视直播收藏的频道。
  case liveTVFavorites
  /// 上次看的直播频道。
  case liveTVLastChannel
  /// Dispatcharr 的录像看到哪里，见 `LocalWatchPositions`。
  case liveTVRecordingPositions
  case topShelfSelection
  case topShelfDisabled
  case topShelfExploration
  case autoSearchNewSubscriptions
  case focusEmphasis
  case simplifySingleSeason
  case doubanComments
  case doubanRecommendations
  /// 用户点过“继续使用”的账号权限提示，保存当时缺少的权限。
  case acknowledgedPermissionWarning

  static let globalKeys: [Self: String] = [
    .recommendVisibility: "MP_RECOMMEND", .recommendOrder: "MP_RECOMMEND_ORDER",
    .exploreVisibility: "MP_EXPLORE_VISIBILITY", .exploreOrder: "MP_EXPLORE_ORDER",
    .exploreDefault: "MP_EXPLORE_DEFAULT", .topShelfSelection: "MP_TOP_SHELF_SELECTION",
    .topShelfDisabled: "MP_TOP_SHELF_DISABLED", .topShelfExploration: "MP_TOP_SHELF_EXPLORATION",
    .autoSearchNewSubscriptions: "autoSearchNewSubscriptions",
    .doubanComments: "detailDoubanComments", .doubanRecommendations: "detailDoubanRecommendations",
  ]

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
    // 改为默认打开后换了键名，旧版存下的开关（含全局的 `focusEmphasisEnabled`）都不再读取。
    case .focusEmphasis: "account.preference.focusEmphasis.v2.\(profileKey)"
    default: "account.preference.\(rawValue).\(profileKey)"
    }
  }

  fileprivate static let legacyHomeKey = "home.latestMedia.selectedServer.v1"

  fileprivate func legacyMigrationKey(baseURL: String, username: String?) -> String? {
    switch self {
    case .homeLatestMediaServer:
      return Self.legacyHomeKey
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
    default:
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
  let playbackMemory: PlaybackMemoryFiles
  private let shelfStore: () throws -> TopShelfSharedStore?
  private struct TrialDeletion: Codable {
    let account: AccountIdentity
    let binding: AccountOwnership.TrialMigration?
  }
  private static let deletionsKey = "episodeTrial.pendingDeletions.v1"
  private var trialDeletions: [String: TrialDeletion] = [:]
  private let updates = PassthroughSubject<(String, Set<AccountPreferenceID>), Never>()
  let mediaServerSelectionChanges = PassthroughSubject<String, Never>()

  let searchHistory: SearchHistoryStore
  let searchSuggestions: SearchSuggestionStore

  init(
    defaults: UserDefaults = .standard, shelfStore: @escaping () throws -> TopShelfSharedStore? = { nil },
    searchSuggestionURL: URL? = nil
  ) {
    searchHistory = SearchHistoryStore(defaults: defaults)
    searchSuggestions = SearchSuggestionStore(storageURL: searchSuggestionURL, deletionDefaults: defaults)
    self.defaults = defaults
    self.shelfStore = shelfStore
    playbackMemory = PlaybackMemoryFiles(defaults: defaults)
    playbackMemory.migrateLegacy()
    if let data = defaults.data(forKey: Self.deletionsKey) {
      do {
        trialDeletions = try JSONDecoder().decode([String: TrialDeletion].self, from: data)
        retryTrialDeletions()
      } catch { Logger.error("[试看] 无法读取待移除记录") }
    }
  }

  func withdrawShelf(for row: StoredAccount) throws -> Bool {
    try shelfStore()?.clearAccount(row.cleanupIdentity?.shelfKey, imageNamespace: row.imageNamespace) == true
  }

  /// 在账号行消失之前固定删除范围。重加后只重试未完成的分区，不清理新写入的偏好和搜索。
  func beginRemoval(of row: StoredAccount) -> Bool {
    let partitions = row.cleanupPartitions.map {
      TrialDeletion(account: AccountIdentity(profileKey: row.profileKey, owner: $0.owner), binding: $0.migration)
    }
    var next = trialDeletions
    for entry in partitions where next[entry.account.trialKey] == nil {
      next[entry.account.trialKey] = entry
    }
    if next.count != trialDeletions.count, !saveTrialDeletions(next) { return false }
    for entry in partitions {
      clearSearchRecords(for: entry.account)
    }
    return clearPreferences(for: row)
  }

  /// 删除意图可读回后才能移除账号行，撤销意图可读回后才能让重加的账号写入新试看。
  private func saveTrialDeletions(_ next: [String: TrialDeletion]) -> Bool {
    if next.isEmpty {
      defaults.removeObject(forKey: Self.deletionsKey)
      guard defaults.object(forKey: Self.deletionsKey) == nil else { return false }
    } else {
      guard let data = try? JSONEncoder().encode(next) else { return false }
      defaults.set(data, forKey: Self.deletionsKey)
      guard defaults.data(forKey: Self.deletionsKey) == data else { return false }
    }
    trialDeletions = next
    return true
  }

  fileprivate func deletionPending(_ account: AccountIdentity) -> Bool {
    trialDeletions[account.trialKey] != nil || trialDeletions.values.contains { $0.binding?.source == account.trialKey }
  }

  private func blocksMigration(to account: AccountIdentity) -> Bool {
    if deletionPending(account) { return true }
    guard !trialDeletions.isEmpty, case .verified = account.owner else { return false }
    let fallback = AccountIdentity(profileKey: account.profileKey, owner: .unsupported)
    return trialDeletions[fallback.trialKey] != nil
      && EpisodeTrialStorage.incomingJournalSources(for: account, defaults: defaults).contains(fallback.trialKey)
  }

  @discardableResult
  func retryTrialDeletions(for profile: String? = nil) -> Set<String> {
    var affected = Set<String>()
    for (key, deletion) in trialDeletions where profile == nil || deletion.account.profileKey == profile {
      var ownership = AccountOwnership(trialMigration: deletion.binding)
      do {
        let cleared = try EpisodeTrialStorage.clear(deletion.account, ownership: &ownership, defaults: defaults)
        var next = trialDeletions
        next[key] = nil
        guard saveTrialDeletions(next) else {
          Logger.warning("[试看] 未能撤销待删除标记，保留分区隔离")
          continue
        }
        affected.formUnion(cleared)
      } catch { Logger.warning("[试看] 账号数据未清理完，稍后重试") }
    }
    return affected
  }

  // MARK: - 偏好通知与升级

  var preferenceUpdates: AnyPublisher<(String, Set<AccountPreferenceID>), Never> {
    updates.eraseToAnyPublisher()
  }

  fileprivate func notify(_ ids: Set<AccountPreferenceID>, for profile: String) {
    updates.send((profile, ids))
  }

  static let migrationKey = "account.preferences.migration.v1"
  fileprivate static let legacyHomeProfile = "account.preferences.legacyHomeProfile"

  /// 非空值锁定首次取得稳定编号的账号，空串表示已完成。中断后只补缺项。
  func migrateGlobalPreferences(to profile: String?) {
    guard let profile else { return }
    if defaults.object(forKey: Self.migrationKey) == nil {
      defaults.set(profile, forKey: Self.migrationKey)
    }
    guard let target = defaults.string(forKey: Self.migrationKey) else { return }
    // 旧首页选择没有用户名。固定首个归属，但仍等核实后才读取和迁移。
    if defaults.object(forKey: AccountPreferenceID.legacyHomeKey) != nil,
      defaults.object(forKey: Self.legacyHomeProfile) == nil {
      defaults.set(target.isEmpty ? profile : target, forKey: Self.legacyHomeProfile)
    }
    if target.isEmpty {
      removeGlobalPreferences()
      return
    }
    guard target == profile else { return }
    var changed = Set<AccountPreferenceID>()
    for (id, key) in AccountPreferenceID.globalKeys {
      let destination = id.storageKey(profileKey: target)
      guard let value = defaults.object(forKey: key) as? NSObject else { continue }
      changed.insert(id)
      guard defaults.object(forKey: destination) == nil else { continue }
      defaults.set(value, forKey: destination)
      guard value.isEqual(defaults.object(forKey: destination)) else {
        Logger.warning("[AccountData] 账号偏好迁移未完成，下次恢复时继续")
        return
      }
    }
    defaults.set("", forKey: Self.migrationKey)
    guard defaults.string(forKey: Self.migrationKey) == "" else { return }
    removeGlobalPreferences()
    if !changed.isEmpty { notify(changed, for: target) }
  }

  private func removeGlobalPreferences() {
    for key in AccountPreferenceID.globalKeys.values where defaults.object(forKey: key) != nil {
      defaults.removeObject(forKey: key)
    }
  }

  /// 迁移中断时，只有原目标能读取尚未复制的全局值。显式关闭和空选择仍以新值为准。
  fileprivate func pendingGlobalKey(for id: AccountPreferenceID, profile: String) -> String? {
    guard let key = AccountPreferenceID.globalKeys[id], defaults.string(forKey: Self.migrationKey) == profile
    else { return nil }
    return key
  }

  fileprivate func preferenceValue(for id: AccountPreferenceID, profile: String) -> Any? {
    if let value = defaults.object(forKey: id.storageKey(profileKey: profile)) { return value }
    guard let key = pendingGlobalKey(for: id, profile: profile) else { return nil }
    return defaults.object(forKey: key)
  }

  func focusEmphasis(forLastUsed row: StoredAccount?) -> Bool {
    guard let row else { return FocusEmphasis.defaultEnabled }
    return preferenceValue(for: .focusEmphasis, profile: row.profileKey) as? Bool ?? FocusEmphasis.defaultEnabled
  }

  func clearPreferences(for row: StoredAccount) -> Bool {
    let profile = row.profileKey
    let ownsHome = defaults.string(forKey: Self.legacyHomeProfile) == profile
    let ownsGlobals = defaults.string(forKey: Self.migrationKey) == profile
    var keys = Set(AccountPreferenceID.allCases.map { $0.storageKey(profileKey: profile) })
    if ownsHome { keys.insert(AccountPreferenceID.legacyHomeKey) }
    if ownsGlobals { keys.formUnion(AccountPreferenceID.globalKeys.values) }
    // 旧键使用服务端返回的用户名，不使用可能属于辅助认证的登录别名。
    for id in AccountPreferenceID.allCases where id != .homeLatestMediaServer {
      if let key = id.legacyMigrationKey(baseURL: row.baseURL, username: row.displayName) { keys.insert(key) }
    }
    defer { notify(Set(AccountPreferenceID.allCases), for: profile) }
    for key in keys { defaults.removeObject(forKey: key) }
    do { try playbackMemory.clear(profile: profile) }
    catch {
      Logger.error("[AccountData] 未能删除账号的播放记忆")
      return false
    }
    // 旧值清空前保留迁移目标，重试时仍能定位未清完的键。
    guard keys.allSatisfy({ defaults.object(forKey: $0) == nil }) else { return false }
    if ownsHome {
      defaults.removeObject(forKey: Self.legacyHomeProfile)
      guard defaults.object(forKey: Self.legacyHomeProfile) == nil else { return false }
    }
    if ownsGlobals {
      defaults.set("", forKey: Self.migrationKey)
      guard defaults.string(forKey: Self.migrationKey) == "" else { return false }
    }
    return true
  }

  /// 目标分区自身正在迁出，或存在明确指向它的未完成迁入日志时，分区均不可打开或写入。
  func hasPendingTrialJournal(for account: AccountIdentity) -> Bool {
    deletionPending(account) || EpisodeTrialStorage.hasOutgoingJournal(for: account, defaults: defaults)
      || EpisodeTrialStorage.incomingJournalSource(for: account, defaults: defaults) != nil
  }

  /// 当前会话是否存在可由 `prepareTrialPartition` 续跑的试看迁移（含已绑定迁移或指向已核实账号的未完成迁入日志）。
  func hasResumableTrialMigration(for state: APIServiceSessionState) -> Bool {
    guard state.canMaintainAccount else { return false }
    if state.pendingTrialMigration != nil { return true }
    if let account = state.account, blocksMigration(to: account) { return true }
    guard let account = state.account, case .verified = account.owner else { return false }
    return EpisodeTrialStorage.incomingJournalSource(for: account, defaults: defaults) != nil
  }

  func hasTrialData(for account: AccountIdentity) -> Bool {
    EpisodeTrialStorage.hasData(for: account, defaults: defaults)
  }

  func prepareTrialPartition(
    for account: AccountIdentity, ownership: inout AccountOwnership
  ) -> TrialPartitionPreparation {
    if blocksMigration(to: account) {
      retryTrialDeletions(for: account.profileKey)
      if blocksMigration(to: account) {
        return TrialPartitionPreparation(upgradedFromLegacy: false, migrationCompleted: false)
      }
    }
    // 1. 核实目标归属后立即绑定尚未定目标的 migrationSource，避免第一份迁入日志重试失败时
    //    把第二来源留在未绑定的 migrationSource 里（否则换账号可能误认领，同账号续期则会丢失）。
    ownership.bindTrialMigration(to: account)
    let freshFallback = account.owner == .unsupported
      && !EpisodeTrialStorage.hasData(for: account, defaults: defaults)
    var upgradedFromLegacy = false
    if case .verified = account.owner {
      // 2. 先完成磁盘上已经固定指向当前已核实目标的未完成迁入日志，再执行已绑定的新迁移（如 .unsupported 反向迁回），
      //    防止新来源先改写目标分区导致旧日志按原值校验跳过凭据并删除来源。
      //    `.unsupported` 分区只按 server+user_id 标识，登出重登无法证明仍是同一账号，不跨登出自动续迁。
      for incoming in EpisodeTrialStorage.incomingJournalSources(for: account, defaults: defaults) {
        if incoming.hasPrefix(EpisodeTrialStorage.legacyPrefix) {
          upgradedFromLegacy = true
        }
        if EpisodeTrialStorage.migrate(from: incoming, to: account, defaults: defaults) {
          if ownership.trialMigration?.source == incoming {
            ownership.trialMigration = nil
          }
        } else {
          if ownership.trialMigration == nil {
            ownership.trialMigration = AccountOwnership.TrialMigration(source: incoming, destination: account.trialKey)
          }
          return TrialPartitionPreparation(upgradedFromLegacy: upgradedFromLegacy, migrationCompleted: false)
        }
      }
    }
    if let source = ownership.trialMigration?.source {
      if source.hasPrefix(EpisodeTrialStorage.legacyPrefix) {
        upgradedFromLegacy = true
      }
      if EpisodeTrialStorage.migrate(from: source, to: account, defaults: defaults) {
        ownership.trialMigration = nil
      } else {
        return TrialPartitionPreparation(upgradedFromLegacy: upgradedFromLegacy, migrationCompleted: false)
      }
    }
    // 不把退出或重登前遗留的整个分区转交给后来拿到同一编号的人；存在未完成迁入/迁出日志时也不绑定来源。
    if freshFallback, ownership.trialMigration == nil, !hasPendingTrialJournal(for: account) {
      ownership.migrationSource = account.trialKey
    }
    return TrialPartitionPreparation(upgradedFromLegacy: upgradedFromLegacy, migrationCompleted: true)
  }
}

/// 绑定到单个 `APIService` 实例的账号数据访问入口。
/// 实例失效后一律拒绝读写；待核对与首次未核实时按写入性质分流，本地存储不再手拼键名或重复判断 `canMaintainAccount`。
@MainActor
final class AccountDataScope {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  struct OpenedTrialPartition {
    let account: AccountIdentity
    let credentials: [EpisodeTrialCredential]
  }

  private enum SkippedPlaybackChoice: Hashable {
    case version(ServerFileRef, String)
    case audio(TrackMemoryStore.SavedAudio)
  }

  private enum FlushTarget {
    /// 首次未核实态无原归属可比对，仅在当前实例内存生效，避免首次核实为其他 owner 后误删共享偏好。
    case memoryOnly
    /// 待核对态记录上次确认的归属，核实为同一账号后自动补写磁盘。
    case verifiedAccount(AccountIdentity)
  }

  private weak var apiService: APIService?
  let store: AccountDataStore
  /// 维护写入不允许时，整个账号实例都跳过已确认失败的选择，包括重开播放器后。
  private var skippedPlaybackChoices: [SkippedPlaybackChoice: FlushTarget] = [:]

  /// 一次批量写入只通知一次。失效实例不能收到同一编号后来发出的更新。
  var preferenceChanges: AnyPublisher<Set<AccountPreferenceID>, Never> {
    store.preferenceUpdates.compactMap { [weak self] profile, ids in
      self?.preferencePartitionID == profile ? ids : nil
    }.eraseToAnyPublisher()
  }

  func changes(for ids: Set<AccountPreferenceID>) -> AnyPublisher<Set<AccountPreferenceID>, Never> {
    preferenceChanges.filter { !$0.isDisjoint(with: ids) }.eraseToAnyPublisher()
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

  /// 本人和管理员代查使用不同分区。待核实、权限撤回及管理员不可用时都不能从磁盘取得记录。
  var transferPartition: String? {
    guard let service = validService, service.session.canMaintainAccount,
      let account = service.session.account else { return nil }
    let source: String
    if service.accessPolicy.canViewHistory { source = "member" }
    else if let admin = service.adminSessionProxy?.transferPartition { source = admin }
    else { return nil }
    return LibraryRecognitionHistory.digest([account.key, source])
  }

  var favoriteMappingFile: URL? {
    guard let service = validService, service.session.canMaintainAccount,
      let account = service.session.account else { return nil }
    let key = LibraryRecognitionHistory.digest([account.key]).replacingOccurrences(of: "/", with: "_")
    return store.playbackMemory.favoriteMappings(profile: account.profileKey, key: key)
  }

  func transferRecords(for key: String) -> TransferRecordFiles? {
    guard let partition = transferPartition, let profile = preferencePartitionID else { return nil }
    let name = LibraryRecognitionHistory.digest([partition, key]).replacingOccurrences(of: "/", with: "_")
    return store.playbackMemory.transferRecords(profile: profile, key: name)
  }

  func playbackMemoryLossDates() -> [AccountPreferenceID: Date] {
    guard let profile = preferencePartitionID else { return [:] }
    return store.playbackMemory.lossDates(profile: profile)
  }

  // MARK: - 搜索记录

  /// 首次核实前没有可读分区。换票待核对仍可读取上次确认的分区，记录用户意图。
  var searchAccount: AccountIdentity? {
    guard let service = validService, service.session.token != nil else { return nil }
    return service.session.account
  }

  var recentSearches: [String] {
    store.searchHistory.terms(for: searchAccount?.key)
  }

  func recordSearch(_ term: String) {
    store.searchHistory.record(term, accountKey: searchAccount?.key)
  }

  /// 只清用户搜过的词。搜索框下方的片名候选来自浏览，退出或移除账号时才清。
  func clearRecentSearches() {
    store.searchHistory.clear(accountKey: searchAccount?.key)
  }

  var suggestionSnapshot: SearchSuggestionSnapshot {
    store.searchSuggestions.snapshot(accountKey: searchAccount?.key)
  }

  var suggestionCollectionAccount: AccountIdentity? {
    guard let service = validService, allowsPreferenceWrite(.maintenance, service: service) else { return nil }
    return service.session.account
  }

  func collectSuggestions(_ names: [SuggestionName], tier: SuggestionTier) {
    guard let account = suggestionCollectionAccount else { return }
    store.searchSuggestions.collect(names, tier: tier, accountKey: account.key)
  }

  // MARK: - 同一台 Apple TV 上连接同一 MoviePilot 的账号共用

  /// 服务器名只在所属 MoviePilot 内有效。切换或删除账号都不改变这台 TV 的选择。
  private var mediaServerSelectionKey: String? {
    guard let service = validService, !service.baseURL.isEmpty else { return nil }
    return "mediaServerSelection." + LibraryRecognitionHistory.digest([service.baseURL])
  }

  /// 沿用已有的数组格式表示「只启用」，排除项另带标记。两种模式共用一个键，切换时不会混用旧名单。
  var mediaServerSelection: MediaServerSelection {
    guard let key = mediaServerSelectionKey, let value = store.defaults.object(forKey: key) else { return .all }
    if let names = value as? [String] { return .only(Set(names)) }
    if let excluded = (value as? [String: [String]])?["excluded"] { return .excluding(Set(excluded)) }
    return .all
  }

  func setMediaServerSelection(_ selection: MediaServerSelection) -> Bool {
    guard let service = validService, hasPreferenceAccount, let key = mediaServerSelectionKey else { return false }
    switch selection {
    case .only(let names): store.defaults.set(names.sorted(), forKey: key)
    case .excluding(let names) where names.isEmpty: store.defaults.removeObject(forKey: key)
    case .excluding(let names): store.defaults.set(["excluded": names.sorted()], forKey: key)
    }
    store.mediaServerSelectionChanges.send(service.baseURL)
    return true
  }

  // MARK: - 账号偏好（当前按 profileKey 分区）

  private func allowsPreferenceWrite(_ policy: AccountPreferenceWritePolicy, service: APIService) -> Bool {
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

  private func legacyPreferenceKey(_ id: AccountPreferenceID, service: APIService) -> String? {
    if id == .homeLatestMediaServer, let target = store.defaults.string(forKey: AccountDataStore.legacyHomeProfile),
      target != service.profileKey { return nil }
    return id.legacyMigrationKey(baseURL: service.baseURL, username: service.currentUser?.user_name)
  }

  private func migrateLegacyPreferenceIfAllowed(
    _ id: AccountPreferenceID, targetKey: String, service: APIService
  ) {
    guard service.session.canMaintainAccount, let legacyKey = legacyPreferenceKey(id, service: service)
    else { return }
    let legacyValue: Any?
    if id == .homeLatestMediaServer {
      legacyValue = store.defaults.string(forKey: legacyKey)
    } else {
      legacyValue = store.defaults.object(forKey: legacyKey)
    }
    guard let legacyValue else { return }
    if store.defaults.object(forKey: targetKey) == nil {
      store.defaults.set(legacyValue, forKey: targetKey)
      guard store.defaults.object(forKey: targetKey) != nil else { return }
    }
    store.defaults.removeObject(forKey: legacyKey)
    if id == .homeLatestMediaServer { store.defaults.removeObject(forKey: AccountDataStore.legacyHomeProfile) }
  }

  /// 仍在等归属核实的旧键不能提前消费。保留显式空选择，让核实后的迁移优先使用新值。
  private func hasLegacyValue(_ id: AccountPreferenceID, service: APIService) -> Bool {
    guard let key = legacyPreferenceKey(id, service: service)
    else { return false }
    return store.defaults.object(forKey: key) != nil
  }

  func string(for id: AccountPreferenceID) -> String? {
    guard let (_, key) = resolvedPreferenceKey(for: id),
      let value = store.defaults.string(forKey: key), !value.isEmpty else { return nil }
    return value
  }

  @discardableResult
  func setString(
    _ value: String?, for id: AccountPreferenceID, policy: AccountPreferenceWritePolicy = .userIntent
  ) -> Bool {
    guard let (service, key) = resolvedPreferenceKey(for: id),
      allowsPreferenceWrite(policy, service: service)
    else { return false }
    if let value {
      store.defaults.set(value, forKey: key)
    } else if hasLegacyValue(id, service: service) {
      store.defaults.set("", forKey: key)
    } else {
      store.defaults.removeObject(forKey: key)
    }
    notifyPreferenceChange(id)
    return true
  }

  /// 完成写入和旧键清理后再发布，避免观察者读到中间状态。
  func notifyPreferenceChange(_ id: AccountPreferenceID) {
    guard let profile = preferencePartitionID else { return }
    store.notify([id], for: profile)
  }

  var focusEmphasisEnabled: Bool {
    bool(for: .focusEmphasis, default: FocusEmphasis.defaultEnabled)
  }

  func bool(for id: AccountPreferenceID, default fallback: Bool = true) -> Bool {
    guard let profile = preferencePartitionID else { return fallback }
    return store.preferenceValue(for: id, profile: profile) as? Bool ?? fallback
  }

  @discardableResult
  func setBool(_ value: Bool, for id: AccountPreferenceID) -> Bool {
    guard let (_, key) = resolvedPreferenceKey(for: id) else { return false }
    if store.defaults.object(forKey: key) as? Bool != value {
      store.defaults.set(value, forKey: key)
      notifyPreferenceChange(id)
    }
    return true
  }

  func decoded<T: Decodable>(_ type: T.Type, for id: AccountPreferenceID) -> T? {
    try? readDecoded(type, for: id)
  }

  /// 读改写时只允许在记录不存在时使用初值，保留暂时不可读或无法解码的原件。
  func readDecoded<T: Decodable>(_ type: T.Type, for id: AccountPreferenceID) throws -> T? {
    guard let data = try readData(for: id) else { return nil }
    return try JSONDecoder().decode(type, from: data)
  }

  @discardableResult
  func save<T: Encodable>(
    _ value: T, for id: AccountPreferenceID, policy: AccountPreferenceWritePolicy = .userIntent
  ) -> Bool {
    guard let data = try? JSONEncoder().encode(value) else { return false }
    return setData(data, for: id, policy: policy)
  }

  /// 同时提交选择、关闭状态和最近一次探索配置，避免观察者读到中间状态。
  func saveTopShelf(
    _ selection: TopShelfSelection?, disabled: Bool, policy: AccountPreferenceWritePolicy
  ) {
    guard let service = validService, let profile = service.profileKey,
      allowsPreferenceWrite(policy, service: service) else { return }
    do {
      let data = try selection.map { try JSONEncoder().encode($0) }
      let exploration = try selection?.exploration.map { try JSONEncoder().encode($0) }
      setData(data, for: .topShelfSelection, policy: policy, notifyPreferenceChange: false)
      store.defaults.set(disabled, forKey: AccountPreferenceID.topShelfDisabled.storageKey(profileKey: profile))
      if let exploration {
        store.defaults.set(exploration, forKey: AccountPreferenceID.topShelfExploration.storageKey(profileKey: profile))
      }
      store.notify([.topShelfSelection, .topShelfDisabled, .topShelfExploration], for: profile)
    } catch { Logger.warning("[AccountData] 无法保存主屏选择") }
  }

  func intSet(for id: AccountPreferenceID) -> Set<Int> {
    guard let (_, key) = resolvedPreferenceKey(for: id) else { return [] }
    let array = store.defaults.array(forKey: key) as? [Int] ?? []
    return Set(array)
  }

  @discardableResult
  func setIntSet(
    _ values: Set<Int>, for id: AccountPreferenceID, policy: AccountPreferenceWritePolicy = .userIntent
  ) -> Bool {
    guard let (service, key) = resolvedPreferenceKey(for: id),
      allowsPreferenceWrite(policy, service: service)
    else { return false }
    let sorted = values.sorted()
    if sorted.isEmpty && !hasLegacyValue(id, service: service) {
      store.defaults.removeObject(forKey: key)
    } else {
      store.defaults.set(sorted, forKey: key)
    }
    notifyPreferenceChange(id)
    return true
  }

  func data(for id: AccountPreferenceID) -> Data? {
    try? readData(for: id)
  }

  /// 修改已有数据时必须能区分尚无记录和文件读取失败。
  func readData(for id: AccountPreferenceID) throws -> Data? {
    guard let profile = preferencePartitionID else { return nil }
    if PlaybackMemoryFiles.fileKinds.contains(id) { return try store.playbackMemory.read(id, profile: profile) }
    return store.preferenceValue(for: id, profile: profile) as? Data
  }

  /// `notifyPreferenceChange` 只给仓库内部的迁移用：迁移发生在读取路径里，通知会让订阅方立刻回读、
  /// 再触发一次迁移。其余写入保持默认，照常发布变更。
  /// 只有明确清空播放记忆时才清除丢失日期。用户删除最后一条记录也仍按用户意图写入。
  @discardableResult
  func setData(
    _ data: Data?, for id: AccountPreferenceID, policy: AccountPreferenceWritePolicy = .userIntent,
    notifyPreferenceChange: Bool = true, clearLossHistory: Bool = false
  ) -> Bool {
    guard let (service, key) = resolvedPreferenceKey(for: id),
      allowsPreferenceWrite(policy, service: service)
    else { return false }
    if PlaybackMemoryFiles.fileKinds.contains(id) {
      guard let profile = service.profileKey,
        store.playbackMemory.save(data, for: id, profile: profile, clearLossHistory: clearLossHistory)
      else { return false }
    } else if let data {
      store.defaults.set(data, forKey: key)
    } else {
      if let profile = service.profileKey, let legacy = store.pendingGlobalKey(for: id, profile: profile) {
        store.defaults.removeObject(forKey: legacy)
      }
      store.defaults.removeObject(forKey: key)
    }
    if notifyPreferenceChange { self.notifyPreferenceChange(id) }
    return true
  }

  func isPlaybackVersionSkipped(_ sourceID: String, for file: ServerFileRef) -> Bool {
    validService != nil && skippedPlaybackChoices[.version(file, sourceID)] != nil
  }

  func isAudioSkipped(_ audio: TrackMemoryStore.SavedAudio) -> Bool {
    validService != nil && skippedPlaybackChoices[.audio(audio)] != nil
  }

  private func skip(_ choice: SkippedPlaybackChoice) -> Bool {
    guard let service = validService, service.profileKey != nil else { return false }
    if skippedPlaybackChoices[choice] == nil {
      skippedPlaybackChoices[choice] = service.session.account.map(FlushTarget.verifiedAccount) ?? .memoryOnly
    }
    return true
  }

  func skipPlaybackVersion(_ sourceID: String, for file: ServerFileRef) -> Bool {
    skip(.version(file, sourceID))
  }

  func skipAudio(_ audio: TrackMemoryStore.SavedAudio) -> Bool {
    skip(.audio(audio))
  }

  /// 只有原音轨随作品合并时才迁移淘汰决定。保留作出决定时的账号归属。
  func moveSkippedAudio(from old: TrackMemoryStore.SavedAudio, to new: TrackMemoryStore.SavedAudio?) {
    guard let target = skippedPlaybackChoices.removeValue(forKey: .audio(old)), let new else { return }
    skippedPlaybackChoices[.audio(new)] = target
  }

  func clearSkippedPlaybackVersions(for file: ServerFileRef? = nil) {
    skippedPlaybackChoices = skippedPlaybackChoices.filter { choice, _ in
      guard case .version(let saved, _) = choice else { return true }
      return file != nil && saved != file
    }
  }

  func clearSkippedAudio(for keys: Set<TrackMemoryStore.Key>? = nil) {
    skippedPlaybackChoices = skippedPlaybackChoices.filter { choice, _ in
      guard case .audio(let saved) = choice else { return true }
      return keys.map { !$0.contains(saved.key) } ?? false
    }
  }

  /// 只补写归属相同、用户尚未改选的记录。首次未核实时没有原归属，保持内存跳过。
  func flushSkippedPlaybackChoicesIfAllowed() {
    for (choice, target) in Array(skippedPlaybackChoices) {
      guard let service = validService, service.session.canMaintainAccount else { return }
      guard case .verifiedAccount(let expected) = target, service.session.account == expected,
        skippedPlaybackChoices[choice] != nil else { continue }
      let done: Bool
      switch choice {
      case .version(let file, let id):
        done = PlaybackVersionStore(accountData: self).removeIfUnchanged(id, for: file)
      case .audio(let audio):
        done = TrackMemoryStore(accountData: self).removeIfUnchanged(audio)
      }
      if done { skippedPlaybackChoices.removeValue(forKey: choice) }
    }
  }

  // MARK: - 试看分区（按 AccountIdentity 归属分区）

  /// 归属已确定且不存在未完成迁入/迁出日志时打开分区并解码凭据。
  /// 凭据损坏时返回 nil，避免业务把分区当成空的而误删仍在进行的试看订阅。
  func openTrialPartition() -> OpenedTrialPartition? {
    guard let service = validService,
      let account = service.session.account,
      service.session.pendingTrialMigration == nil,
      !store.hasPendingTrialJournal(for: account)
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
      !store.hasPendingTrialJournal(for: account)
    else { return false }
    return true
  }

  func canMaintainTrial(for account: AccountIdentity) -> Bool {
    guard let service = validService,
      service.session.canMaintainAccount,
      service.session.account == account,
      service.session.pendingTrialMigration == nil,
      !store.hasPendingTrialJournal(for: account)
    else { return false }
    return true
  }

  func readTrialData(_ slot: EpisodeTrialStorage.Slot, for account: AccountIdentity) -> Data? {
    guard let service = validService, service.session.account == account, !store.deletionPending(account) else { return nil }
    return store.defaults.data(forKey: EpisodeTrialStorage.key(for: account, slot: slot))
  }

  func readTrialFlag(_ slot: EpisodeTrialStorage.Slot, for account: AccountIdentity) -> Bool {
    guard let service = validService, service.session.account == account, !store.deletionPending(account) else { return false }
    return store.defaults.bool(forKey: EpisodeTrialStorage.key(for: account, slot: slot))
  }

  func writeTrialData(
    _ data: Data, to slot: EpisodeTrialStorage.Slot, for account: AccountIdentity,
    policy: AccountTrialWritePolicy
  ) throws {
    guard allowsTrialWrite(policy, for: account) else { throw CancellationError() }
    store.defaults.set(data, forKey: EpisodeTrialStorage.key(for: account, slot: slot))
  }

  /// 同时保存凭据和下载跟踪：先写下载回执再写凭据，两次写入之间中断时不会丢掉跟踪。
  func writeTrialState(
    credentials: Data, downloads: Data?, for account: AccountIdentity,
    policy: AccountTrialWritePolicy = .maintenance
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
    policy: AccountTrialWritePolicy = .maintenance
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

  private func allowsTrialWrite(_ policy: AccountTrialWritePolicy, for account: AccountIdentity) -> Bool {
    switch policy {
    case .userIntent, .sentReceipt:
      return canRecordTrialIntent(for: account)
    case .maintenance:
      return canMaintainTrial(for: account)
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
