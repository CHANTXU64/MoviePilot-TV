import Combine
import Foundation

/// 弹窗可能晚于详情请求完成才创建。记录和读取时的凭据必须一起传递。
struct SubscriptionEditorRequest: Identifiable {
  let subscribe: Subscribe
  let origin: SubscriptionWriteTarget.Origin
  let isNewSubscription: Bool
  var id: Int? { subscribe.id }

  init(subscribe: Subscribe, origin: SubscriptionWriteTarget.Origin, isNewSubscription: Bool = false) {
    self.subscribe = subscribe
    self.origin = origin
    self.isNewSubscription = isNewSubscription && subscribe.id == nil
  }
}

@MainActor
class SubscribeSheetViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit { filterGroupTask?.cancel() }

  @Published var subscribe: Subscribe
  /// 记录和核实它的凭据一起更新。写入回执可能在换票后才到，仍归发出请求的凭据。
  private var baseline: (row: Subscribe, origin: SubscriptionWriteTarget.Origin)
  private var original: Subscribe { baseline.row }
  @Published var sites: [Site] = []
  @Published var downloaders: [DownloaderConf] = []
  @Published var directories: [DownloadDirectory] = []
  private enum RuleGroupOptions {
    case idle, pendingVersion, loading, ready([FilterRuleGroup]), failed(String?)
  }
  @Published private var ruleGroupOptions: RuleGroupOptions = .idle
  private(set) var filterGroupTask: Task<Void, Never>?
  private var ruleAccessObservation: AnyCancellable?

  var filterGroups: [FilterRuleGroup] {
    guard case .ready(let groups) = ruleGroupOptions else { return [] }
    return groups
  }

  var canEditFilterGroups: Bool {
    if case .ready = ruleGroupOptions { return true }
    return false
  }

  var canRetryFilterGroups: Bool {
    if case .failed = ruleGroupOptions { return true }
    return false
  }

  var filterGroupWarning: String? {
    if case .pendingVersion = ruleGroupOptions {
      return "服务器版本待核实，暂时无法选择优先级规则组，已保留原设置。"
    }
    guard case .failed(let reason) = ruleGroupOptions else { return nil }
    if let reason { return "原规则组已保留，其他设置可保存。" + reason }
    return "规则组加载失败，已保留原值，其他设置可保存。"
  }
  @Published var episodeGroups: [EpisodeGroup] = []
  @Published var isLoading = false
  @Published var isSaving = false
  @Published var isSaved = false
  private enum SaveIssue {
    case failure(String)
    case searchUnconfirmed(String)
  }
  @Published private var saveIssue: SaveIssue?
  var errorMessage: String? {
    switch saveIssue {
    case .failure(let message), .searchUnconfirmed(let message): message
    case nil: nil
    }
  }
  @Published var loadErrorMessage: String?
  @Published var canRetryLoad = false
  /// 这一季正被试看订阅占着。Sheet 用系统提示框告知后关闭，等试看结束再订阅。
  @Published private(set) var isHeldByEpisodeTrial = false
  /// 正在取消占着这一季的试看订阅，之后接着准备订阅。
  @Published private(set) var isReleasingEpisodeTrial = false
  private var heldTrialSubscriptionID: Int?
  /// 占着这一季的试看正在取消：提示框只说明进度，不再提供取消。
  @Published private(set) var isHeldTrialCancelling = false

  // 最后一次查询确认不存在时才保持为新订阅；查到既有记录后切换为编辑。
  @Published private(set) var isNewSubscription: Bool
  /// 新增流程已经准备好可编辑的订阅：本次新建并暂停的，或者确认原本就有、改为编辑的（那条不会被暂停）。
  private var hasPreparedSubscription = false
  private struct CreatedSubscriptionReceipt {
    let id: Int
    let profileKey: String
    var credentialID: UUID
    /// 发“新增”之前当前账号能看到的订阅。后端按季去重，“新增”拿回的 ID 在这里面就是原本就有的订阅。
    let preexistingIDs: Set<Int>
    /// 认领前不能暂停或删除。保存结果待核对时仍持有回执，供用户重试成功后启用，但退出不能自动删除。
    enum Phase { case unclaimed, claimed, saveUnconfirmed }
    var phase: Phase = .unclaimed
  }
  // 仅在最后一次查询明确不存在后，绑定本次 POST 返回的 ID、账号与会话。
  private var createdSubscriptionReceipt: CreatedSubscriptionReceipt?
  private var shouldRollbackCreatedSubscription = false
  private var isRollingBackCreatedSubscription = false
  // 用户在保存期间返回时，保存成功后只提示一次。
  private var shouldNotifySaveSuccessAfterDismiss = false

  private let apiService: APIService
  // 同一面板可跨同账号换票。切号再切回会创建新作用域，不能继续操作旧面板。
  private weak var owner: SessionScope?
  private var ownsCurrentSession: Bool {
    guard let owner else { return false }
    return apiService.isValid && owner === apiService.sessionScope
  }

  let resolutionOptions = SubscribeRuleChoices.resolution

  var seasonOptions: [Int] {
    Array(0...100)
  }

  var totalEpisodeText: String {
    get { subscribe.total_episode.map(String.init) ?? "" }
    // 总集数只接受非负整数；空白、非法文本和负数都恢复为后端的自动值 nil。
    set { subscribe.total_episode = Int(newValue).flatMap { $0 >= 0 ? $0 : nil } }
  }

  /// 订阅方式：沿用 Web「选择订阅方式」的三种说法，映射到 `best_version` / `best_version_full`。
  enum SubscribeMode: Hashable {
    case normal
    case bestVersion
    case bestVersionFull
  }

  private var isTV: Bool { subscribe.type == "电视剧" }

  /// 电视剧：普通订阅 / 分集洗版 / 全集洗版；其他类型只有普通订阅 / 洗版（与 Web 一致）。
  var subscribeModeOptions: [(title: String, value: SubscribeMode)] {
    isTV
      ? [("普通订阅", .normal), ("分集洗版", .bestVersion), ("全集洗版", .bestVersionFull)]
      : [("普通订阅", .normal), ("洗版", .bestVersion)]
  }

  /// 只在用户选择时写回；打开后不改动直接保存，两个字段保持原值。
  var subscribeMode: SubscribeMode {
    get {
      guard subscribe.best_version == 1 else { return .normal }
      return isTV && subscribe.best_version_full == 1 ? .bestVersionFull : .bestVersion
    }
    set {
      switch newValue {
      case .normal:
        subscribe.best_version = 0
        subscribe.best_version_full = 0
      case .bestVersion:
        subscribe.best_version = 1
        subscribe.best_version_full = 0
      case .bestVersionFull:
        subscribe.best_version = 1
        subscribe.best_version_full = 1
      }
    }
  }

  var subscribeModeTitle: String {
    let mode = subscribeMode
    return subscribeModeOptions.first { $0.value == mode }?.title ?? "普通订阅"
  }

  /// 集数范围，例如「1–6 集」「3–6 集」；没有总集数时不显示。
  /// 开始集数没填或为 0 时从 1 算（后端同样按 1 处理）；超出 1…总集数时照实写出，
  /// 不改成别的范围，免得和实际保存的开始集数对不上。
  var episodeRangeText: String? {
    guard isTV, let total = subscribe.total_episode, total > 0 else { return nil }
    let start = subscribe.start_episode.flatMap { $0 == 0 ? nil : $0 } ?? 1
    return (1...total).contains(start) ? "\(start)–\(total) 集" : "第 \(start) 集起，共 \(total) 集"
  }

  /// 编辑订阅的进度，例如「已有 3 / 6 集」，按已保存的记录算，不随正在改的设置变化。
  /// 与 Web 订阅卡一致：已有 = 总集数 − 缺失集数，限定在 0…总集数；没有总集数时不显示。
  var progressText: String? {
    guard original.type == "电视剧", let total = original.total_episode, total > 0 else {
      return nil
    }
    let downloaded = min(max(total - (original.lack_episode ?? 0), 0), total)
    return "已有 \(downloaded) / \(total) 集"
  }

  /// 订阅状态，与 Web 订阅卡一致：S 已暂停、P 待定中，其余为订阅中。按已保存的记录。
  enum SavedState {
    case active, paused, pending

    var title: String {
      switch self {
      case .active: "订阅中"
      case .paused: "已暂停"
      case .pending: "待定中"
      }
    }

    var systemImage: String {
      switch self {
      case .active: AppSymbol.subscriptionActive
      case .paused: AppSymbol.subscriptionPaused
      case .pending: AppSymbol.subscriptionPending
      }
    }
  }

  var savedState: SavedState {
    switch original.state {
    case "S": .paused
    case "P": .pending
    default: .active
    }
  }

  /// 站点摘要：不选表示使用默认站点；选了一个显示站点名，找不到名字或选了多个时显示数量。
  /// 菜单行和设置标签共用这一套规则，只是文案不同。
  func sitesSummary(empty: String = "默认", count: (Int) -> String = { "已选 \($0) 个" }) -> String {
    SubscribeRuleChoices.sitesSummary(subscribe.sites, sites: sites, empty: empty, count: count)
  }

  /// 规则类设置行的可选值。
  var ruleOptions: SubscribeRuleOptions {
    SubscribeRuleOptions(
      sites: sites, downloaders: downloaders, savePaths: DownloadDirectory.choices(directories, for: .subscription),
      filterGroups: filterGroups)
  }

  /// 分辨率的显示名；值不在选项里时照原样显示。
  var resolutionTitle: String? {
    guard let value = MediaIdentifier.normalizedString(subscribe.resolution) else { return nil }
    return resolutionOptions.first { $0.value == value }?.title ?? value
  }

  var mediaCategoryText: String {
    get { subscribe.media_category ?? "" }
    set {
      // 输入框确认时会回写原文本；内容未变时不能顺带清掉隐藏的分类 ID。
      guard newValue != mediaCategoryText else { return }
      subscribe.media_category = newValue.isEmpty ? nil : newValue
      subscribe.media_category_id =
        subscribe.media_category == nil ? nil : original.media_category_id
    }
  }

  /// 身份字段与 `SubscriptionWriteDTO` 的差量写入一致。新建订阅不确认。
  /// 编辑身份时，只有本轮已确认低于 v3.2.0 才跳过进度重置提示。保存前仍要核对写入条件。
  var willResetSubscriptionProgressOnSave: Bool {
    guard !isNewSubscription, (subscribe.id ?? 0) > 0 else { return false }
    return SubscribeIdentityResetConfirmation.requirement(original: original, draft: subscribe) == .subscriptionIdentity
      && SubscribeIdentityResetConfirmation.backendResetsProgress(version: apiService.backendVersion)
  }

  private static let searchIntervalMinimumVersion = "v3.0.0"
  @Published private(set) var supportsSearchInterval = false

  // 非法输入留在原框里供修改，只有清空才表示恢复系统默认。
  @Published private var invalidIntervalText: String?

  var searchIntervalText: String {
    get { invalidIntervalText ?? subscribe.search_interval.map(String.init) ?? "" }
    set {
      let text = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
      if text.isEmpty {
        subscribe.search_interval = nil
      } else if let hours = Int(text), (1...8760).contains(hours) {
        subscribe.search_interval = hours
      } else {
        invalidIntervalText = newValue
        return
      }
      invalidIntervalText = nil
    }
  }

  var searchIntervalError: String? {
    invalidIntervalText == nil ? nil : "搜索周期请填 1 到 8760 的整数，或留空。"
  }

  var hasUnsupportedIntervalEdit: Bool {
    !supportsSearchInterval && (invalidIntervalText != nil || subscribe.search_interval != original.search_interval)
  }

  func discardUnsupportedIntervalEdit() {
    guard hasUnsupportedIntervalEdit, !isSaving, !mustClose else { return }
    invalidIntervalText = nil
    subscribe.search_interval = original.search_interval
    if case .failure = saveIssue { saveIssue = nil }
  }

  var saveVersion: BackendVersion { apiService.backendVersion }

  init(request: SubscriptionEditorRequest, apiService: APIService) {
    self.subscribe = request.subscribe
    self.baseline = (request.subscribe, request.origin)
    self.isNewSubscription = request.isNewSubscription
    self.apiService = apiService
    self.owner = apiService.sessionScope
    apiService.backendVersionChanges.prepend(apiService.backendVersion)
      .map { $0.supportsReading(Self.searchIntervalMinimumVersion) }
      .removeDuplicates()
      .assign(to: &$supportsSearchInterval)
    ruleAccessObservation = apiService.ruleAccessChanges.sink { [weak self] _ in
      guard let self, ownsCurrentSession, !shouldRollbackCreatedSubscription else { return }
      if case .idle = ruleGroupOptions { return }
      filterGroupTask?.cancel()
      filterGroupTask = nil
      updateFilterGroups(from: self.apiService.sessionSnapshot())
    }
  }

  /// 返回这次是否真正加载完成（订阅已就绪、选项已加载）。
  /// 失败、被取消、会话变了、Sheet 已关闭要回滚时都返回 false，调用方不能只看有没有错误信息。
  @discardableResult
  func loadData() async -> Bool {
    guard !isLoading, ownsCurrentSession else { return false }
    if case .loading = ruleGroupOptions { return false }
    guard apiService.accessPolicy.canSubscribe,
      !isNewSubscription || apiService.accessPolicy.canSubscribe(to: subscribe.type)
    else {
      if isNewSubscription { loadErrorMessage = "当前账号没有这类订阅的权限" }
      clearLoadedOptions()
      return false
    }
    loadErrorMessage = nil
    canRetryLoad = false
    ruleGroupOptions = .idle
    let sessionSnapshot = apiService.sessionSnapshot()
    isLoading = true
    defer { isLoading = false }

    // 1. 如果是新订阅，最后确认不存在后再执行“创建 -> 暂停 -> 获取”序列
    if isNewSubscription && !hasPreparedSubscription {
      do {
        let prepared = try await apiService.withVerifiedMutation {
          guard !shouldRollbackCreatedSubscription else { return false }
          return try await prepareNewSubscription(from: sessionSnapshot)
        }
        guard prepared else { return false }
      } catch is CancellationError {
        clearLoadedOptions()
        return false
      } catch {
        guard canPublishLoadResult(from: sessionSnapshot) else { return false }
        let cause = (error as? PreparationWriteFailure)?.cause ?? error
        Logger.error("订阅准备失败（\(APIError.diagnosticCategory(cause))）")
        canRetryLoad = subscribe.id == nil || currentCreatedSubscriptionReceipt() != nil
        let fallback = canRetryLoad ? "订阅准备失败，请重试。" : "订阅没有准备完成，请关闭后重新打开。"
        if let write = error as? PreparationWriteFailure {
          if createdSubscriptionReceipt == nil, APIError.WriteFailure(write.cause) == .unknown {
            canRetryLoad = false
          }
          loadErrorMessage = APIError.subscriptionFailureText(write.cause, fallback: fallback)
        } else {
          loadErrorMessage = APIError.readFailureText(error, fallback: fallback)
        }
        return false
      }
    }

    // 2. 加载配置选项
    do {
      if !isNewSubscription, try !canEditSubscription(original) { return false }
      async let sitesTask = apiService.fetchSitesOptions()
      async let downloadersTask = apiService.fetchDownloadClientsOptions()
      async let directoriesTask = apiService.fetchDownloadDirectoriesOptions()

      let (s, d, dir) = try await (sitesTask, downloadersTask, directoriesTask)
      try apiService.validateSessionSnapshot(sessionSnapshot)
      guard canPublishLoadResult(from: sessionSnapshot), !shouldRollbackCreatedSubscription else {
        clearLoadedOptions()
        return false
      }
      self.sites = s.filter { $0.is_active?.value == true }
      self.downloaders = d
      self.directories = dir

      if subscribe.type == "电视剧",
        let tmdbId = Self.tmdbEpisodeGroupID(from: subscribe)
      {
        let groups = try await apiService.fetchEpisodeGroups(tmdbId: tmdbId)
        guard canPublishLoadResult(from: sessionSnapshot) else {
          clearLoadedOptions()
          return false
        }
        self.episodeGroups = groups
      }
    } catch {
      clearLoadedOptions()
      guard canPublishLoadResult(from: sessionSnapshot), !Task.isCancelled, !(error is CancellationError)
      else { return false }
      Logger.error("Failed to load subscription options: \(error)")
      canRetryLoad = true
      loadErrorMessage = APIError.readFailureText(error, fallback: "订阅设置没有加载完整，请重试。")
      return false
    }
    // 管理员与普通账号都只等待必需选项。规则组的读取端点由 APIService 按权限选择。
    updateFilterGroups(from: sessionSnapshot)
    return true
  }

  private func updateFilterGroups(from snapshot: APIServiceSessionSnapshot) {
    switch apiService.accessPolicy.ruleAccess {
    case .available: loadFilterGroups(from: snapshot)
    case .pendingVersion: ruleGroupOptions = .pendingVersion
    case .unavailable:
      // 已确认的旧版没有查询入口，仍可手动选「默认规则」清空已有选择。
      ruleGroupOptions = .ready([])
    }
  }

  func retryFilterGroups() {
    guard canRetryFilterGroups, !isSaving, ownsCurrentSession else { return }
    loadFilterGroups(from: apiService.sessionSnapshot())
  }

  private func loadFilterGroups(from snapshot: APIServiceSessionSnapshot) {
    guard canPublishLoadResult(from: snapshot), apiService.accessPolicy.canReadRules,
      !Task.isCancelled, !shouldRollbackCreatedSubscription else { return }
    ruleGroupOptions = .loading
    filterGroupTask = Task { [weak self, apiService] in
      defer { if !Task.isCancelled { self?.filterGroupTask = nil } }
      do {
        try apiService.validateSessionSnapshot(snapshot)
        let groups = try await apiService.fetchFilterRuleGroupsOptions()
        try apiService.validateSessionSnapshot(snapshot)
        guard let self else { return }
        guard canPublishLoadResult(from: snapshot), !shouldRollbackCreatedSubscription,
          apiService.accessPolicy.canReadRules else {
          ruleGroupOptions = .idle
          return
        }
        ruleGroupOptions = .ready(groups)
      } catch {
        guard let self, !Task.isCancelled else { return }
        guard ownsCurrentSession, apiService.accessPolicy.canSubscribe else {
          clearLoadedOptions()
          return
        }
        guard !shouldRollbackCreatedSubscription, apiService.accessPolicy.canReadRules else {
          ruleGroupOptions = .idle
          return
        }
        // 允许单独重试，避免用户为了重新加载而关闭面板，触发新建订阅的回滚。
        Logger.warning("订阅面板的优先级规则组加载失败")
        ruleGroupOptions = .failed(APIError.readFailureReason(error))
      }
    }
  }

  /// 加载无法重试，或再次保存可能重复提交搜索时，面板只允许关闭。
  var mustClose: Bool {
    if case .searchUnconfirmed = saveIssue { return true }
    return loadErrorMessage != nil && !canRetryLoad
  }

  /// 出错后按「订阅」「订阅设置」时先重新加载。只有真正加载完成、并且没有从新增变成编辑
  /// （重新查询发现这部片已经订阅过）时才返回 true，调用方才接着做原来的操作。
  func reloadBeforeContinuing() async -> Bool {
    let wasNew = isNewSubscription
    guard await loadData() else { return false }
    return isNewSubscription == wasNew
  }

  /// 准备订阅时只有创建、暂停会写入。两次写入前后的查询失败不能用来判断写入是否生效。
  private struct PreparationWriteFailure: Error {
    let cause: Error
  }

  private func preparationWrite<Value>(_ operation: () async throws -> Value) async throws -> Value {
    do {
      return try await operation()
    } catch where !(error is CancellationError) {
      throw PreparationWriteFailure(cause: error)
    }
  }

  private func prepareNewSubscription(from sessionSnapshot: APIServiceSessionSnapshot) async throws -> Bool {
    if createdSubscriptionReceipt != nil {
      guard let receipt = currentCreatedSubscriptionReceipt() else {
        loadErrorMessage = "登录状态已变化，" + verificationHint
        return false
      }
      if shouldRollbackCreatedSubscription {
        await rollbackCreatedSubscriptionIfNeeded()
        clearLoadedOptions()
        return false
      }
      guard try await prepareCreatedSubscription(id: receipt.id, from: sessionSnapshot) else {
        return false
      }
    } else {
      let media = subscribe.navigationMediaInfo()
      guard media.apiMediaId != nil else {
        canRetryLoad = true
        loadErrorMessage = "暂时无法确认订阅状态，请重试。"
        return false
      }
      // 后端按季去重，“新增”可能拿回原本就有的订阅。先记下当前账号能看到的订阅，拿回的 ID 在里面就不是
      // 本次新建的，不暂停也不回滚。读不到就不新增，按加载失败处理，可以重试。
      let preexistingIDs = Set(try await apiService.fetchSubscriptions(forceRefresh: true).compactMap(\.id))
      guard canPublishLoadResult(from: sessionSnapshot), !shouldRollbackCreatedSubscription else {
        clearLoadedOptions()
        return false
      }

      // 该查询不读取状态缓存；查询与 POST 之间不再插入其他异步步骤。
      let existing = try await apiService.fetchSubscriptionLookup(
        media: media,
        season: subscribe.season
      )
      guard canPublishLoadResult(from: sessionSnapshot) else {
        clearLoadedOptions()
        return false
      }
      guard !shouldRollbackCreatedSubscription else {
        clearLoadedOptions()
        return false
      }

      if let existing {
        let origin = apiService.subscriptionOrigin
        let fullSubscribe = try await apiService.fetchSubscription(id: existing.id)
        guard canPublishLoadResult(from: sessionSnapshot), !shouldRollbackCreatedSubscription
        else {
          clearLoadedOptions()
          return false
        }
        guard try canEditSubscription(fullSubscribe) else { return false }
        self.subscribe = fullSubscribe
        baseline = (fullSubscribe, origin)
        isNewSubscription = false
        hasPreparedSubscription = true
      } else {
        let origin = apiService.subscriptionOrigin
        var requested = subscribe
        let creator = apiService.currentUserName
        guard let credential = origin.verifiedCredential, let profileKey = apiService.profileKey else {
          canRetryLoad = true
          loadErrorMessage = "暂时无法创建订阅，请重试。"
          return false
        }
        let newId = try await preparationWrite {
          try await apiService.addSubscription(request: requested.addRequest)
        }
        guard canPublishLoadResult(from: sessionSnapshot) else {
          clearLoadedOptions()
          return false
        }

        self.subscribe.id = newId
        requested.id = newId
        requested.username = creator
        baseline = (requested, origin)
        createdSubscriptionReceipt = CreatedSubscriptionReceipt(
          id: newId,
          profileKey: profileKey,
          credentialID: credential,
          preexistingIDs: preexistingIDs
        )
        if shouldRollbackCreatedSubscription {
          await rollbackCreatedSubscriptionIfNeeded()
          clearLoadedOptions()
          return false
        }
        guard try await prepareCreatedSubscription(id: newId, from: sessionSnapshot) else {
          return false
        }
      }
    }
    return true
  }

  private func canPublishLoadResult(from snapshot: APIServiceSessionSnapshot) -> Bool {
    apiService.isSessionUnchanged(from: snapshot) && apiService.accessPolicy.canSubscribe
  }

  /// v3 订阅主身份是 `media_source` + `media_id`；剧集组接口仍要 TMDB 数字 ID。
  /// 从 identity 取正整数，兼容旧响应里只有 `tmdbid` 的记录。
  static func tmdbEpisodeGroupID(from subscribe: Subscribe) -> Int? {
    guard subscribe.identity?.source == "themoviedb",
      let mediaId = subscribe.identity?.mediaId
    else {
      return nil
    }
    return MediaIdentifier.validNumericIdentifier(Int(mediaId))
  }

  private func currentCreatedSubscriptionReceipt() -> CreatedSubscriptionReceipt? {
    guard let receipt = createdSubscriptionReceipt,
      subscribe.id == receipt.id,
      apiService.profileKey == receipt.profileKey,
      ownsCurrentSession, receipt.credentialID == apiService.session.credentialID
    else {
      return nil
    }
    return receipt
  }

  private var verificationHint: String {
    apiService.accessPolicy.canViewSubscriptionList(for: subscribe.type)
      ? "请到订阅列表核对。" : "请联系管理员核对。"
  }

  private var activationFailureMessage: String {
    apiService.accessPolicy.canViewSubscriptionList(for: subscribe.type)
      ? "订阅已保存，但暂时未能启用。你可以稍后在订阅页面重试。"
      : "订阅已保存，但暂时未能启用。请重试或联系管理员核对。"
  }

  private func recheckOriginal(id: Int) async throws -> Subscribe {
    guard let target = SubscriptionWriteTarget(original, origin: baseline.origin), target.id == id else {
      throw APIError.requestRejected("无法确认订阅，" + verificationHint)
    }
    return try await apiService.recheckSubscription(target)
  }

  /// 只补启用或搜索时，服务端可能已重算缺集数或补齐分类 ID。身份核对只用于本次操作，
  /// 不能更新整份回执，否则之后改写设置时会跳过完整记录核对。
  private func revalidatePreparedReceipt(
    from snapshot: APIServiceSessionSnapshot, followUpOnly: Bool = false
  ) async throws {
    guard let receipt = createdSubscriptionReceipt, hasPreparedSubscription, receipt.phase != .unclaimed,
      ownsCurrentSession, apiService.profileKey == receipt.profileKey, subscribe.id == receipt.id
    else { throw APIError.requestRejected("无法确认新建的订阅，" + verificationHint) }
    let row = try await recheckOriginal(id: receipt.id)
    try apiService.validateSessionSnapshot(snapshot)
    let changed = APIError.requestRejected("订阅状态已变化，" + verificationHint)
    guard !row.hasEpisodeTrialMarker else { throw changed }
    if followUpOnly {
      // 换票时启用可能已在后端生效。只认领已达成的运行状态，不把这次核对当作改写授权。
      switch row.state {
      case "S" where !hasResumedCreatedSubscription: break
      case "R": hasResumedCreatedSubscription = true
      default: throw changed
      }
      return
    }
    var expected = original
    if hasResumedCreatedSubscription { expected.state = "R" }
    guard row.state == (hasResumedCreatedSubscription ? "R" : "S"),
      row == expected else { throw changed }
    createdSubscriptionReceipt?.credentialID = apiService.session.credentialID
  }

  private func prepareCreatedSubscription(
    id: Int,
    from snapshot: APIServiceSessionSnapshot
  ) async throws -> Bool {
    guard let receipt = createdSubscriptionReceipt, receipt.id == id else { return false }
    if receipt.phase == .unclaimed {
      switch try await claimCreatedSubscription(receipt) {
      case .stop: return false
      case .existing: return true
      case .created: break
      }
      if shouldRollbackCreatedSubscription {
        await rollbackCreatedSubscriptionIfNeeded()
        clearLoadedOptions()
        return false
      }
    }
    guard let claimed = currentCreatedSubscriptionReceipt(), claimed.id == id else { throw OwnershipUnconfirmed.pending }
    let pauseResult = try await preparationWrite {
      try await apiService.withCheckedSubscriptionStep(credential: claimed.credentialID) {
        try await apiService.updateSubscriptionStatus(id: id, state: "S")
      }
    }
    guard pauseResult.success else {
      canRetryLoad = true
      loadErrorMessage =
        MediaIdentifier.normalizedString(pauseResult.message)
        ?? "订阅没有准备完成，请重试。"
      return false
    }
    guard canPublishLoadResult(from: snapshot) else {
      clearLoadedOptions()
      return false
    }
    if shouldRollbackCreatedSubscription {
      await rollbackCreatedSubscriptionIfNeeded()
      clearLoadedOptions()
      return false
    }

    let origin = apiService.subscriptionOrigin
    let fullSubscribe: Subscribe
    if currentCreatedSubscriptionReceipt() == nil {
      // 暂停回执跨过了换票。用暂停前读到的记录复查，不能拿另一条记录当作本次创建的草稿。
      fullSubscribe = try await recheckOriginal(id: id)
      guard !fullSubscribe.hasEpisodeTrialMarker, fullSubscribe.state == "S" else {
        throw APIError.requestRejected("无法确认新建的订阅，" + verificationHint)
      }
    } else {
      fullSubscribe = try await apiService.fetchSubscription(id: id)
    }
    guard canPublishLoadResult(from: snapshot) else {
      clearLoadedOptions()
      return false
    }
    if shouldRollbackCreatedSubscription {
      await rollbackCreatedSubscriptionIfNeeded()
      clearLoadedOptions()
      return false
    }
    self.subscribe = fullSubscribe
    baseline = (fullSubscribe, origin)
    hasPreparedSubscription = true
    return true
  }

  private enum CreatedSubscriptionClaim {
    /// 本次新建的，接着暂停、读回。
    case created
    /// 后端按季去重拿回的已有订阅，已改为编辑它。
    case existing
    /// 不能继续（会话变了、面板要关、这一季正在试看，或拿回的订阅当前账号看不到）。
    case stop
  }

  /// “新增”拿回的这条订阅是什么。只有 `created` 是本次新建的，才能暂停、回滚删除。
  private enum CreatedRow {
    case created(Subscribe)
    /// 本机正在试看的订阅。
    case localTrial(EpisodeTrialState)
    /// 原本就有的订阅：在发“新增”前的列表里，或带试看标记（别的设备留下的）。
    case existing(Subscribe)
    /// 读不到：不存在，或当前账号无权查看（MoviePilot 对普通用户只返回自己的订阅，别人的返回空对象）。
    case inaccessible
  }

  /// 创建只返回编号。暂停和回滚都要先读到这条记录，换票时还要核对最初请求的媒体和季。
  private func readCreatedRow(_ receipt: CreatedSubscriptionReceipt) async throws -> CreatedRow {
    let origin = apiService.subscriptionOrigin
    guard let credential = origin.verifiedCredential else { throw OwnershipUnconfirmed.pending }
    let result = try await apiService.fetchSubscriptionIfPresent(id: receipt.id)
    try apiService.validateSessionSnapshot(origin.snapshot)
    guard apiService.subscriptionOrigin == origin, ownsCurrentSession, apiService.accessPolicy.canSubscribe,
      createdSubscriptionReceipt?.id == receipt.id, subscribe.id == receipt.id,
      apiService.profileKey == receipt.profileKey else { throw OwnershipUnconfirmed.pending }
    guard let row = result else { return .inaccessible }
    if let state = try episodeTrials.checkedTrialState(of: row) { return .localTrial(state) }
    if row.hasEpisodeTrialMarker || receipt.preexistingIDs.contains(receipt.id) { return .existing(row) }
    if receipt.credentialID != credential {
      guard let target = SubscriptionWriteTarget(original, origin: baseline.origin),
        target.matchesCreation(row, administrator: apiService.accessPolicy.isAdministrator)
      else { throw APIError.requestRejected("无法确认新建的订阅，" + verificationHint) }
      createdSubscriptionReceipt?.credentialID = credential
    }
    return .created(row)
  }

  /// 先读一遍“新增”拿回的订阅。后端按季去重，拿回的可能是原本就有的：它不是本次创建的，放下回执，
  /// 不暂停也不回滚。本机正在试看的提示这一季正在试看；其他已有订阅按已有订阅打开编辑；读不到的不能继续。
  private func claimCreatedSubscription(_ receipt: CreatedSubscriptionReceipt) async throws -> CreatedSubscriptionClaim {
    let id = receipt.id
    switch try await readCreatedRow(receipt) {
    case .localTrial(let state):
      createdSubscriptionReceipt = nil
      subscribe.id = nil
      showEpisodeTrialInProgress(id: id, state: state)
      return .stop
    case .existing(let row):
      createdSubscriptionReceipt = nil
      subscribe = row
      baseline = (row, apiService.subscriptionOrigin)
      isNewSubscription = false
      hasPreparedSubscription = true
      return .existing
    case .inaccessible:
      createdSubscriptionReceipt = nil
      subscribe.id = nil
      clearLoadedOptions()
      canRetryLoad = false
      loadErrorMessage = (isTV ? "这一季" : "这部电影") + "已有订阅，但当前账号无法查看或修改它。"
      return .stop
    case .created(let row):
      baseline = (row, apiService.subscriptionOrigin)
      createdSubscriptionReceipt?.phase = .claimed
      return .created
    }
  }

  private var episodeTrials: EpisodeTrialService { apiService.sessionScope.episodeTrial }

  /// 后端按季去重，复用分享也可能拿到本机正在试看的临时订阅。此时只提示，不能进入编辑。
  /// 改写规则会让试看服务判定用户已接管。原样保存又可能让用户想保留的订阅在试看结束时被清理。
  private func canEditSubscription(_ row: Subscribe) throws -> Bool {
    guard let state = try episodeTrials.checkedTrialState(of: row) else { return true }
    showEpisodeTrialInProgress(id: row.id, state: state)
    return false
  }

  private func showEpisodeTrialInProgress(id: Int?, state: EpisodeTrialState) {
    heldTrialSubscriptionID = id
    isHeldTrialCancelling = state == .cancelling
    isHeldByEpisodeTrial = true
  }

  func acknowledgeEpisodeTrialHold() {
    isHeldByEpisodeTrial = false
  }

  /// 当前账号能否取消自己发起的试看订阅。只在新增订阅时提供：取消后接着准备的是这次新增；
  /// 编辑的就是那条试看订阅时，取消后没有可编辑的了，只提示等试看结束。
  var canCancelEpisodeTrial: Bool {
    isNewSubscription && heldTrialSubscriptionID != nil && episodeTrials.canCancelTrial
  }

  /// 「取消试看，继续订阅」：先取消占着这一季的试看订阅，再重新准备这次订阅；失败时可以重试。
  /// 只做到准备好订阅面板，订阅仍要用户自己按。提示标记同步放下，关提示框时不会连带关掉订阅面板。
  @discardableResult
  func cancelEpisodeTrialAndContinue() -> Task<Void, Never>? {
    guard canCancelEpisodeTrial, let id = heldTrialSubscriptionID, !isReleasingEpisodeTrial else { return nil }
    isHeldByEpisodeTrial = false
    heldTrialSubscriptionID = nil
    isReleasingEpisodeTrial = true
    return Task { await releaseEpisodeTrial(id: id) }
  }

  /// 等试看订阅真正删掉了才接着准备这次订阅；搜索还没停下来时提示稍后重试，试看服务在后台接着收尾。
  private func releaseEpisodeTrial(id: Int) async {
    let snapshot = apiService.sessionSnapshot()
    let outcome = await episodeTrials.cancelTrial(subscriptionID: id)
    isReleasingEpisodeTrial = false
    guard canPublishLoadResult(from: snapshot), !shouldRollbackCreatedSubscription else { return }
    switch outcome {
    case .done:
      await loadData()
    case .pending:
      canRetryLoad = true
      loadErrorMessage = EpisodeTrialHoldNotice.cancelPending
    case .blocked, .failed:
      canRetryLoad = true
      loadErrorMessage = outcome.failureMessage
    }
  }

  private func clearLoadedOptions() {
    sites = []
    downloaders = []
    directories = []
    ruleGroupOptions = .idle
    episodeGroups = []
  }

  /// 最近一次 `save()` 是否真的写入了订阅（发了保存请求）。
  /// 已保存后只补做启用、搜索时为 false。
  @Published private(set) var didWriteInLastSave = false
  /// 本次新建的订阅已经启用过；保存后重试时不再重复启用。
  private var hasResumedCreatedSubscription = false

  /// 保存订阅，然后启用（仅本次新建的）并搜索。
  ///
  /// 已经保存成功、只是后面的启用或搜索失败时，再调用不会重新保存：设置没改过就只补做没完成的步骤；
  /// 保存后又改了设置，才只写这次的改动。
  func save(from version: BackendVersion? = nil, onSave: ((Subscribe) -> Void)? = nil) async -> Bool {
    guard !isSaving, !mustClose, searchIntervalError == nil, !shouldRollbackCreatedSubscription, ownsCurrentSession,
      createdSubscriptionReceipt == nil || hasPreparedSubscription else { return false }
    let savedDraft = subscribe
    // 本次新建且尚未保存的暂停记录没有历史进度，首次保存只需核对写入协议。
    let isFreshDraft = isNewSubscription && !isSaved && createdSubscriptionReceipt?.phase == .claimed
    let requirement = isFreshDraft ? MutationRequirement.subscription
      : SubscribeIdentityResetConfirmation.requirement(original: original, draft: savedDraft)
    guard let target = SubscriptionWriteTarget(original, origin: baseline.origin),
      savedDraft.id == target.id else {
      saveIssue = .failure("订阅信息不完整，无法保存。")
      return false
    }
    isSaving = true
    defer { isSaving = false }
    saveIssue = nil
    didWriteInLastSave = false

    // 首次原地核实可能刚打开本机试看分区。检查原订阅，不能用编辑后的字段绕过占用。
    func canSave() throws -> Bool {
      try ownsCurrentSession && !shouldRollbackCreatedSubscription && target.matches(original)
        && canEditSubscription(original)
    }
    do {
      // 本次新建的订阅由 saveVerified 核对完整创建回执，换票后只需读取一次。
      if createdSubscriptionReceipt != nil {
        return try await apiService.withVerifiedMutation(requiring: requirement, from: version) {
          guard try canSave() else { return false }
          return await saveVerified(id: target.id, draft: savedDraft, onSave: onSave)
        }
      }
      return try await apiService.withVerifiedSubscription(
        target, requiring: requirement, from: version, isCurrent: canSave) { id in
        await saveVerified(id: id, draft: savedDraft, onSave: onSave)
      } ?? false
    } catch is CancellationError {
      return false
    } catch {
      saveIssue = .failure(APIError.readFailureText(error, fallback: error.localizedDescription))
      return false
    }
  }

  private func saveVerified(id: Int, draft savedDraft: Subscribe, onSave: ((Subscribe) -> Void)?) async -> Bool {
    let snapshot = apiService.sessionSnapshot()
    var credential = apiService.session.credentialID
    let needsWrite = !isSaved || savedDraft != original
    let ownsCreatedSubscription = createdSubscriptionReceipt != nil
    var verifiedSavedRecord = false
    // 启用或搜索中可能切号，已受理的保存仍返回成功，只有原会话能接收写入的那份草稿。
    defer {
      if didWriteInLastSave || verifiedSavedRecord, apiService.session.credentialID == credential,
        canPublishLoadResult(from: snapshot)
      {
        onSave?(original)
      }
    }
    do {
      guard apiService.accessPolicy.canSubscribe, let profileKey = apiService.profileKey else {
        return false
      }
      if savedDraft.search_interval != original.search_interval,
        !apiService.backendVersion.confirmedSupports(Self.searchIntervalMinimumVersion) {
        throw BackendChanged.server
      }
      if ownsCreatedSubscription, currentCreatedSubscriptionReceipt() == nil {
        try await revalidatePreparedReceipt(from: snapshot, followUpOnly: !needsWrite)
        // 首次保存的回调可能因凭据变化被丢弃，复核后再发布。
        verifiedSavedRecord = !needsWrite
      }
      if needsWrite {
        let origin = apiService.subscriptionOrigin
        let result: (success: Bool, message: String?)
        do {
          result = try await apiService.saveSubscription(original: original, draft: savedDraft)
          guard apiService.isSessionUnchanged(from: snapshot) else { throw CancellationError() }
        } catch {
          // 同一凭据也会丢回执。关闭面板时不能删除可能已保存的订阅。
          if !isSaved, APIError.WriteFailure(error) == .unknown {
            createdSubscriptionReceipt?.phase = .saveUnconfirmed
          }
          guard !(error is CancellationError), canPublishLoadResult(from: snapshot) else { return false }
          Logger.error("Failed to save subscription: \(error)")
          saveIssue = .failure(APIError.failureText(error, fallback: "暂时无法保存订阅，请稍后重试。"))
          return false
        }
        guard result.success else {
          saveIssue = .failure(MediaIdentifier.normalizedString(result.message) ?? "暂时无法保存订阅，请稍后重试。")
          return false
        }

        baseline = (savedDraft, origin)
        isSaved = true
        didWriteInLastSave = true
        publishDeferredSaveSuccessIfNeeded()
      }
      // 启用或搜索结果未知时，订阅 API 已通知列表核对，不再重复强刷。
      var needsRefresh = true
      defer {
        if needsRefresh, canPublishLoadResult(from: snapshot) {
          NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
        }
      }

      // 成功回执只确认刚刚发出的那一步。换票后，启用和搜索都要先确认原编号仍指向已保存的记录。
      func canContinue() async -> Bool {
        guard canPublishLoadResult(from: snapshot) else { return false }
        guard apiService.session.credentialID != credential else { return true }
        do {
          if ownsCreatedSubscription {
            try await revalidatePreparedReceipt(from: snapshot, followUpOnly: true)
          } else {
            _ = try await recheckOriginal(id: id)
          }
          credential = apiService.session.credentialID
          verifiedSavedRecord = true
          return true
        } catch {
          if canPublishLoadResult(from: snapshot) {
            saveIssue = .failure("订阅已保存，无法核实当前订阅，后续操作未执行。" + verificationHint)
          }
          return false
        }
      }

      if ownsCreatedSubscription, !(await canContinue()) { return true }
      // 核对时服务器可能已经返回运行状态，不能再发一次启用。
      if ownsCreatedSubscription, !hasResumedCreatedSubscription {
        do {
          let result = try await apiService.withCheckedSubscriptionStep(credential: credential) {
            try await apiService.updateSubscriptionStatus(id: id, state: "R")
          }
          try apiService.validateSessionSnapshot(snapshot)
          guard result.success else {
            saveIssue = .failure(MediaIdentifier.normalizedString(result.message) ?? activationFailureMessage)
            return true
          }
          hasResumedCreatedSubscription = true
        } catch is CancellationError {
          if ownsCurrentSession, apiService.session.credentialID != credential {
            saveIssue = .failure("订阅已保存，登录凭据已刷新，尚未确认是否启用。请重试以核对状态并启用。")
          }
          return true
        } catch APIError.writeNotSent {
          if ownsCurrentSession {
            saveIssue = .failure("订阅已保存，登录已自动恢复，还没有启用。请重试以启用。")
          }
          return true
        } catch {
          needsRefresh = APIError.WriteFailure(error) != .unknown
          Logger.error("Failed to resume saved subscription \(id): \(error)")
          saveIssue = .failure(APIError.failureText(
            error, fallback: activationFailureMessage, prefix: "订阅已保存。启用时"))
          return true
        }
      }

      guard !ownsCreatedSubscription || apiService.accountData.bool(for: .autoSearchNewSubscriptions),
        await canContinue() else { return true }
      let aliases = owner?.confirmedMenuSubscriptions.compactMap { $0.value == id ? $0.key : nil } ?? []
      do {
        let submitted = try await SessionOperation.$isBackground.withValue(
          ownsCreatedSubscription || SessionOperation.isBackground
        ) {
          try await apiService.withCheckedSubscriptionStep(credential: credential) {
            try await apiService.searchSubscription(id: id)
          }
        }
        try apiService.validateSessionSnapshot(snapshot)
        if !submitted {
          saveIssue = .failure("订阅已保存，但没有开始搜索。你可以稍后手动搜索。")
        }
      } catch is CancellationError {
        if ownsCurrentSession, apiService.profileKey == profileKey, apiService.accessPolicy.canSubscribe {
          let renewed = apiService.session.credentialID != credential
          let reason = renewed ? "登录凭据已刷新，" : ""
          saveIssue = .searchUnconfirmed("订阅已保存。" + reason + "无法确认搜索是否已提交。" + verificationHint)
          if renewed {
            await restoreSavedSubscription(id: id, aliases: aliases, onSave: onSave)
          }
        }
      } catch APIError.writeNotSent {
        if ownsCurrentSession, apiService.profileKey == profileKey, apiService.accessPolicy.canSubscribe {
          saveIssue = .failure("订阅已保存，登录已自动恢复，没有开始搜索。你可以稍后手动搜索。")
          await restoreSavedSubscription(id: id, aliases: aliases, onSave: onSave)
        }
      } catch {
        let unconfirmed = APIError.WriteFailure(error) == .unknown
        needsRefresh = !unconfirmed
        Logger.error("Failed to search saved subscription \(id): \(error)")
        let message = APIError.failureText(
          error, fallback: "订阅已保存，但没有开始搜索。你可以稍后手动搜索。", prefix: "订阅已保存。搜索时")
        saveIssue = unconfirmed ? .searchUnconfirmed(message) : .failure(message)
      }
      return true
    } catch is CancellationError {
      return false
    } catch {
      Logger.error("Failed to save subscription: \(error)")
      guard canPublishLoadResult(from: snapshot) else { return false }
      let fallback = ownsCreatedSubscription && !needsWrite
        ? "订阅已保存，无法核实启用状态，" + verificationHint
        : "暂时无法保存订阅，请稍后重试。"
      saveIssue = .failure(APIError.readFailureText(error, fallback: fallback))
      return false
    }
  }

  /// 只核实保存的订阅。运行或暂停状态都不能证明某次搜索是否已被接收。
  private func restoreSavedSubscription(
    id: Int, aliases: [SessionScope.MenuSubscription], onSave: ((Subscribe) -> Void)?
  ) async {
    let snapshot = apiService.sessionSnapshot()
    do {
      try Task.checkCancellation()
      let row = try await recheckOriginal(id: id)
      try apiService.validateSessionSnapshot(snapshot)
      guard ownsCurrentSession, !row.hasEpisodeTrialMarker else { return }
      owner?.restoreMenuSubscription(row, aliases: aliases)
      onSave?(row)
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    } catch is CancellationError {
      return
    } catch {
      Logger.warning("登录凭据刷新后未能核实已保存的订阅")
    }
  }

  func cancel(wasSavingOnDismiss: Bool = false) async {
    filterGroupTask?.cancel()
    if wasSavingOnDismiss || isSaving {
      shouldNotifySaveSuccessAfterDismiss = true
      if isSaved {
        publishDeferredSaveSuccessIfNeeded()
      }
      return
    }
    guard !isSaved else { return }
    shouldRollbackCreatedSubscription = true
    await rollbackCreatedSubscriptionIfNeeded()
  }

  private func rollbackCreatedSubscriptionIfNeeded() async {
    await SessionOperation.$isBackground.withValue(true) { await rollbackIfVerified() }
  }

  private func rollbackIfVerified() async {
    guard apiService.session.canMaintainAccount, !isRollingBackCreatedSubscription, !isSaved, ownsCurrentSession,
      let receipt = createdSubscriptionReceipt, receipt.phase != .saveUnconfirmed,
      apiService.accessPolicy.canSubscribe
    else {
      return
    }
    isRollingBackCreatedSubscription = true
    defer { isRollingBackCreatedSubscription = false }

    do {
      // 还没认清的回执先读一遍：只删确认是本次新建的那条；原本就有的、试看订阅、读不到的都不删。
      if receipt.phase == .unclaimed {
        guard case .created = try await readCreatedRow(receipt) else {
          createdSubscriptionReceipt = nil
          return
        }
      } else if currentCreatedSubscriptionReceipt() == nil {
        try await revalidatePreparedReceipt(from: apiService.sessionSnapshot())
      }
      guard let checked = currentCreatedSubscriptionReceipt(), checked.id == receipt.id else { return }
      let deleted = try await apiService.withCheckedSubscriptionStep(credential: checked.credentialID) {
        try await apiService.deleteSubscription(id: checked.id)
      }
      guard deleted, currentCreatedSubscriptionReceipt()?.id == receipt.id else { return }
      createdSubscriptionReceipt = nil
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    } catch is CancellationError {
      return
    } catch {
      Logger.error("Failed to roll back subscription \(receipt.id): \(error)")
    }
  }

  private func publishDeferredSaveSuccessIfNeeded() {
    guard shouldNotifySaveSuccessAfterDismiss else { return }
    shouldNotifySaveSuccessAfterDismiss = false
    guard ownsCurrentSession, !mustClose else { return }
    NotificationCenter.default.post(name: .subscriptionSaveDidComplete, object: apiService)
  }
}
