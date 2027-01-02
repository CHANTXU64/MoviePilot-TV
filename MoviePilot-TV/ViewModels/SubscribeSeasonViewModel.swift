import Combine
import Foundation

struct SeasonSubscriptionSummary: Equatable, Hashable {
  let id: Int
  let season: Int
  let episodeGroup: String?
  /// 本机试看一集用的临时订阅占着这一季：标成「试看中」，按季取消订阅时改为取消试看。
  /// 别的设备留下的试看订阅按普通订阅处理。
  let trialState: EpisodeTrialState?
  /// 订阅的创建时间和归属账号。MoviePilot 会把删掉的最大 ID 分给下一条新订阅，取消前靠它们认出是不是同一条。
  var createdAt: String?
  var owner: String?

  /// 这一季全部正式订阅（不含本机的试看订阅）的身份，单独建的摘要只有自己。
  /// 按季删除会把它们一起删掉，确认后有增减就不能照原样删。
  var seasonMembers: Set<Member> = []

  /// 认一条订阅用的身份。MoviePilot 会把删掉的最大 ID 分给下一条新订阅，ID 之外还要看剧集组、创建时间和归属账号。
  struct Member: Hashable {
    let id: Int
    let episodeGroup: String?
    let createdAt: String?
    let owner: String?
  }

  /// 这条是正式订阅，同一季另一个剧集组还有本机的试看订阅（页面上只显示正式订阅）。
  /// 取消时只能按订阅 ID 删这一条：按季删除不分剧集组，会把试看订阅一起删掉，也不会先停搜索。
  var sharesSeasonWithTrial = false

  var isEpisodeTrial: Bool { trialState != nil }

  init(id: Int, season: Int, episodeGroup: String?, trialState: EpisodeTrialState? = nil) {
    self.id = id
    self.season = season
    self.episodeGroup = Self.normalizedEpisodeGroup(episodeGroup)
    self.trialState = trialState
    seasonMembers = [member]
  }

  init?(subscribe: Subscribe, trialState: EpisodeTrialState? = nil) {
    guard let id = subscribe.id, let season = subscribe.season else { return nil }
    self.init(id: id, season: season, episodeGroup: subscribe.episode_group, trialState: trialState)
    createdAt = subscribe.date
    owner = subscribe.username
    seasonMembers = [member]
  }

  /// 刷新后读到的还是确认框里那一条订阅：ID 一样不够，剧集组、创建时间和归属账号也要一样。
  func isSameSubscription(as other: SeasonSubscriptionSummary) -> Bool {
    member == other.member
  }

  private var member: Member { Member(id: id, episodeGroup: episodeGroup, createdAt: createdAt, owner: owner) }

  /// 这一季的正式订阅只有这一条。
  var isOnlySeasonMember: Bool { seasonMembers == [member] }

  /// 取消时按季删除，会把这一季的正式订阅全部删掉；同季有本机试看时只删这一条。
  var deletesWholeSeason: Bool { !sharesSeasonWithTrial }

  static func indexBySeason(
    from subscriptions: [Subscribe], matching media: MediaInfo
  ) -> [Int: SeasonSubscriptionSummary] {
    indexBySeason(from: subscriptions, matching: media) { _ in nil }
  }

  static func indexBySeason(
    from subscriptions: [Subscribe], matching media: MediaInfo,
    trialState: (Subscribe) throws -> EpisodeTrialState?
  ) rethrows -> [Int: SeasonSubscriptionSummary] {
    var summaries: [Int: SeasonSubscriptionSummary] = [:]
    var trialSeasons: Set<Int> = []
    var members: [Int: Set<Member>] = [:]

    for subscription in subscriptions where matches(subscription, media: media) {
      guard let summary = SeasonSubscriptionSummary(subscribe: subscription, trialState: try trialState(subscription))
      else { continue }
      if summary.isEpisodeTrial {
        trialSeasons.insert(summary.season)
      } else {
        members[summary.season, default: []].insert(summary.member)
      }
      // 不同剧集组可以各有一条：正式订阅优先显示，试看订阅只在这一季没有正式订阅时出现。
      if summaries[summary.season].map({ $0.isEpisodeTrial && !summary.isEpisodeTrial }) ?? true {
        summaries[summary.season] = summary
      }
    }
    for season in trialSeasons where summaries[season]?.isEpisodeTrial == false {
      summaries[season]?.sharesSeasonWithTrial = true
    }
    for (season, identities) in members { summaries[season]?.seasonMembers = identities }

    return summaries
  }

  func groupDisplayName(episodeGroups: [EpisodeGroup]) -> String {
    SubscriptionCancelConfirmation.episodeGroupDisplayName(
      episodeGroup,
      episodeGroups: episodeGroups
    )
  }

  func statusDisplayText(episodeGroups: [EpisodeGroup]) -> String {
    "\(isEpisodeTrial ? "试看中" : "已订阅") · \(groupDisplayName(episodeGroups: episodeGroups))"
  }

  private static func matches(_ subscription: Subscribe, media: MediaInfo) -> Bool {
    guard subscription.type == "电视剧" else { return false }

    let mediaId = media.apiMediaId
    if let source = subscription.media_source, !source.isEmpty,
      let subscriptionMediaId = subscription.media_id, !subscriptionMediaId.isEmpty
    {
      let prefix = source == "themoviedb" ? "tmdb" : source
      return mediaId == "\(prefix):\(subscriptionMediaId)"
    }
    if let legacyMediaId = subscription.mediaid, !legacyMediaId.isEmpty {
      return mediaId == legacyMediaId
    }
    if let mediaTMDBId = media.tmdb_id, mediaTMDBId != 0,
      let subscriptionTMDBId = subscription.tmdbid, subscriptionTMDBId != 0
    {
      return mediaTMDBId == subscriptionTMDBId
    }
    if let mediaDoubanId = media.douban_id, !mediaDoubanId.isEmpty,
      let subscriptionDoubanId = subscription.doubanid, !subscriptionDoubanId.isEmpty
    {
      return mediaDoubanId == subscriptionDoubanId
    }
    if let mediaBangumiId = media.bangumi_id, mediaBangumiId != 0,
      let subscriptionBangumiId = subscription.bangumiid, subscriptionBangumiId != 0
    {
      return mediaBangumiId == subscriptionBangumiId
    }
    if let mediaAniListId = media.anilist_id, mediaAniListId != 0,
      let subscriptionAniListId = subscription.anilistid, subscriptionAniListId != 0
    {
      return mediaAniListId == subscriptionAniListId
    }
    return false
  }

  private static func normalizedEpisodeGroup(_ episodeGroup: String?) -> String? {
    guard let episodeGroup else { return nil }
    let trimmed = episodeGroup.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// 详情页的分季入口。核对剧集组期间先展示集行，主动要求选季时仍可进入分季行。
enum DetailSeasonPresentation: Equatable {
  case shelf
  case checking
  case single(TmdbSeason)

  var singleSeason: TmdbSeason? {
    if case .single(let season) = self { return season }
    return nil
  }
}

private struct SeasonAvailabilityScope: Equatable {
  let owner: APIServiceSessionSnapshot
  let episodeGroup: String?
}

@MainActor
class SubscribeSeasonViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let mediaInfo: MediaInfo
  // 分季模型也可能被会话预载缓存持有，不能反向延长服务的生命周期。
  private weak var apiService: APIService?

  @Published private var standardSeasonInfos: [TmdbSeason]
  /// 默认编排的季目录（不受剧集组选择影响）：详情页取某一季首播年时用它，不能用组内序号对应的季。
  var defaultOrderingSeasonInfos: [TmdbSeason] { standardSeasonInfos }
  var seasonInfos: [TmdbSeason] {
    if let effectiveEpisodeGroup {
      return episodeGroupCatalog.seasonsByGroup[effectiveEpisodeGroup] ?? []
    }
    return standardSeasonInfos
  }
  @Published private(set) var defaultSeasonInfos: [TmdbSeason]
  let episodeGroupCatalog: EpisodeGroupCatalog
  var episodeGroups: [EpisodeGroup] { episodeGroupCatalog.groups }
  @Published var selectedGroupId: String = "" {
    didSet {
      guard selectedGroupId != oldValue else { return }
      // 切换的同一轮就撤销旧请求。即使连续切回原组，也要重新核对已清空的状态。
      seasonLoadRevision &+= 1
      seasonAvailabilityRevision &+= 1
      pendingGroupRefresh = seasonLoadRevision
      isLoading = false
      // 季表会随选择立即切换，同号的季也不能沿用上一组的入库状态。
      isSeasonAvailabilityLoaded = false
      seasonsNotExisted = [:]
      seasonLoadError = nil
    }
  }
  // 季库状态映射：0-已入库 (Available), 1-部分缺失 (Partial), 2-完全缺失 (Missing)
  @Published var seasonsNotExisted: [Int: Int] = [:]
  @Published var isSeasonAvailabilityLoaded: Bool = false
  @Published var isLoading: Bool = false
  @Published private(set) var pendingGroupRefresh: Int?
  @Published var errorMessage: String?
  @Published var seasonLoadError: String?
  var hasSeasonLoadError: Bool { seasonLoadError != nil }

  /// 已有目录可先预览，首次读取或切组核对完成后再开放操作和焦点交接。
  var isAwaitingSeasonData: Bool {
    !hasLoaded || pendingGroupRefresh != nil || isLoading
  }

  var showsLoadingState: Bool {
    seasonInfos.isEmpty && !hasSeasonLoadError && isAwaitingSeasonData
  }

  // 各季的订阅状态
  @Published private(set) var hasSubscriptionSnapshot = false
  @Published var seasonSubscriptions: [Int: SeasonSubscriptionSummary] = [:]
  @Published var subscribedSeasons: Set<Int> = []
  /// 按到了试看中的季：用系统提示框说明这一季暂时不能取消或另建订阅。
  @Published var episodeTrialNoticeSeason: Int?
  @Published var subscribingSeasons: Set<Int> = []

  // 订阅配置弹窗所需数据
  @Published var sheetSubscribe: Subscribe?
  /// 确认框里要取消的订阅：打开确认框时冻结，确认后只取消这一条显示过的订阅。
  @Published var showUnsubscribeConfirm: SeasonSubscriptionSummary?

  private let initialSeason: Int?
  private var hasLoaded = false
  private var isSeasonManagementContext = false
  private var seasonLoadRevision = 0
  private var seasonAvailabilityRevision = 0
  private var seasonAvailabilityScope: SeasonAvailabilityScope
  private var missingSeasonsAccessObservation: AnyCancellable?
  private var needsAvailabilityRecheck = false

  init(
    mediaInfo: MediaInfo,
    initialSeason: Int? = nil,
    initialEpisodeGroup: String? = nil,
    apiService: APIService
  ) {
    self.mediaInfo = mediaInfo
    self.apiService = apiService
    self.initialSeason = initialSeason
    self.standardSeasonInfos = SeasonDisplayOrder.sorted(mediaInfo.season_info ?? [])
    self.defaultSeasonInfos = SeasonDisplayOrder.sorted(mediaInfo.season_info ?? [])
    self.episodeGroupCatalog = EpisodeGroupCatalog(apiService: apiService)
    let selectedGroupId =
      Self.episodeGroupTMDBID(for: mediaInfo) != nil
      ? (initialEpisodeGroup ?? "")
      : ""
    self.selectedGroupId = selectedGroupId
    self.seasonAvailabilityScope = SeasonAvailabilityScope(
      owner: apiService.sessionSnapshot(),
      episodeGroup: selectedGroupId.isEmpty ? nil : selectedGroupId
    )
    missingSeasonsAccessObservation = apiService.backendVersionChanges
      .map { [weak apiService] _ in apiService?.accessPolicy.canCheckMissingSeasons == true }
      .prepend(apiService.accessPolicy.canCheckMissingSeasons)
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] allowed in
        guard let self else { return }
        if !allowed {
          self.needsAvailabilityRecheck = false
          self.seasonAvailabilityRevision &+= 1
          self.seasonsNotExisted = [:]
          self.isSeasonAvailabilityLoaded = false
        } else if self.isLoading {
          self.needsAvailabilityRecheck = true
        } else if self.hasLoaded {
          Task { [weak self] in
            await self?.checkSeasonsStatus()
          }
        }
      }
  }

  private static func episodeGroupTMDBID(for mediaInfo: MediaInfo) -> Int? {
    guard mediaInfo.identity?.source == "themoviedb" else { return nil }
    return MediaIdentifier.truthyNumericIdentifier(mediaInfo.tmdb_id)
  }

  private var effectiveEpisodeGroup: String? {
    guard Self.episodeGroupTMDBID(for: mediaInfo) != nil, !selectedGroupId.isEmpty else {
      return nil
    }
    return selectedGroupId
  }

  /// 只有 TMDB 主身份有集行和剧集组目录。按季过滤得到的一条记录不能证明整剧只有一季。
  func detailSeasonPresentation(
    episodeSeasons: [TmdbSeason]? = nil, awaitingFullSeasonList: Bool = false
  ) -> DetailSeasonPresentation {
    guard let apiService, apiService.accessPolicy.canSubscribe(to: "电视剧"),
      apiService.accountData.bool(for: .simplifySingleSeason),
      let tmdbID = MediaDetailEpisodeSeasons.tmdbID(for: mediaInfo),
      let primaryID = mediaInfo.identity?.mediaId, Int(primaryID) == tmdbID,
      selectedGroupId.isEmpty, !mediaInfo.reportsEpisodeGroups, trimmedNonEmpty([mediaInfo.episode_group]) == nil,
      !hasSeasonLoadError, !episodeGroupCatalog.hasLoadFailed, episodeGroups.isEmpty,
      standardSeasonInfos.count == 1, let season = standardSeasonInfos.first,
      let number = season.subscriptionSeason,
      !MediaDetailEpisodeSeasons.needsLookup(standardSeasonInfos, media: mediaInfo)
    else { return .shelf }
    if let episodeSeasons {
      guard episodeSeasons.count == 1, episodeSeasons.first?.season_number == number else { return .shelf }
    } else if mediaInfo.season != nil && (mediaInfo.season_info ?? []).isEmpty {
      // 按季查询返回一季时，等待集行的全季目录，不能先给出分季订阅的结论。
      return awaitingFullSeasonList ? .checking : .shelf
    }
    return episodeGroupCatalog.hasNoGroups ? .single(season) : .checking
  }

  private func beginSeasonLoad() -> (revision: Int, episodeGroup: String?) {
    seasonLoadRevision &+= 1
    return (seasonLoadRevision, effectiveEpisodeGroup)
  }

  private func isSeasonLoadCurrent(
    _ load: (revision: Int, episodeGroup: String?),
    snapshot: APIServiceSessionSnapshot
  ) -> Bool {
    isSeasonLoadOwnerCurrent(load)
      && apiService?.isSessionUnchanged(from: snapshot) == true
  }

  private func isSeasonLoadOwnerCurrent(
    _ load: (revision: Int, episodeGroup: String?)
  ) -> Bool {
    seasonLoadRevision == load.revision
      && effectiveEpisodeGroup == load.episodeGroup
  }

  private func validateSeasonLoad(
    _ load: (revision: Int, episodeGroup: String?),
    snapshot: APIServiceSessionSnapshot
  ) throws {
    try Task.checkCancellation()
    guard isSeasonLoadCurrent(load, snapshot: snapshot) else { throw CancellationError() }
  }

  func loadData(forceRefreshSubscriptions: Bool = true) async {
    await loadData(
      forceRefreshSubscriptions: forceRefreshSubscriptions,
      seasonManagement: false
    )
  }

  func loadSeasonManagementData(forceRefreshSubscriptions: Bool = true) async {
    await loadData(
      forceRefreshSubscriptions: forceRefreshSubscriptions,
      seasonManagement: true
    )
  }

  private func loadData(
    forceRefreshSubscriptions: Bool,
    seasonManagement: Bool
  ) async {
    if isSeasonManagementContext != seasonManagement {
      hasLoaded = false
    }
    isSeasonManagementContext = seasonManagement
    guard !hasLoaded else { return }
    await fetchSeasons(forceRefreshSubscriptions: forceRefreshSubscriptions)
  }

  func retryLoadData(forceRefreshSubscriptions: Bool = true) async {
    hasLoaded = false
    await loadData(
      forceRefreshSubscriptions: forceRefreshSubscriptions,
      seasonManagement: isSeasonManagementContext
    )
  }

  func loadEpisodeGroups() async throws {
    guard let apiService, let tmdbID = Self.episodeGroupTMDBID(for: mediaInfo) else { return }
    try await episodeGroupCatalog.load(tmdbID: tmdbID, apiService: apiService)
  }

  func fetchSeasons(forceRefreshSubscriptions: Bool = false) async {
    guard !Task.isCancelled, let apiService else { return }
    let snapshot = apiService.sessionSnapshot()
    let load = beginSeasonLoad()
    hasLoaded = true
    isLoading = true
    seasonLoadError = nil
    defer {
      if seasonLoadRevision == load.revision {
        isLoading = false
      }
    }

    do {
      try await fetchSeasonsInternal(
        forceRefreshSubscriptions: forceRefreshSubscriptions, snapshot: snapshot, load: load)
      try validateSeasonLoad(load, snapshot: snapshot)
    } catch {
      guard isSeasonLoadOwnerCurrent(load) else { return }
      guard !(error is CancellationError), !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else {
        // 切组任务随视图取消，保留待核对的选择供重入时恢复。首次加载由页面或预载器重启。
        if pendingGroupRefresh == nil { hasLoaded = false }
        return
      }
      seasonLoadError = APIError.readFailureText(error)
    }
    if pendingGroupRefresh != nil { pendingGroupRefresh = nil }
  }

  /// 内部核心加载方法：获取分季详情并排序，随后检查入库和订阅状态
  private func fetchSeasonsInternal(
    forceRefreshSubscriptions: Bool,
    snapshot: APIServiceSessionSnapshot,
    load: (revision: Int, episodeGroup: String?)
  ) async throws {
    guard let apiService else { throw CancellationError() }
    try validateSeasonLoad(load, snapshot: snapshot)
    if let episodeGroup = load.episodeGroup {
      try await episodeGroupCatalog.loadSeasons(groupID: episodeGroup, apiService: apiService)
    } else {
      let loadedSeasons: [TmdbSeason]
      if !isSeasonManagementContext, let detailSeasons = mediaInfo.season_info, !detailSeasons.isEmpty {
        loadedSeasons = detailSeasons
      } else {
        // 分季管理页读最新的季；详情里没有分季时（豆瓣、Bangumi 等来源的详情不带 season_info）
        // 和 Web 订阅弹窗一样向统一的季接口要，后端按来源识别后给出季号。
        loadedSeasons = try await apiService.getMediaSeasons(media: mediaInfo)
      }
      try validateSeasonLoad(load, snapshot: snapshot)
      standardSeasonInfos = SeasonDisplayOrder.sorted(loadedSeasons)
      if mediaInfo.season == nil, !standardSeasonInfos.isEmpty {
        defaultSeasonInfos = standardSeasonInfos
      }
    }
    try validateSeasonLoad(load, snapshot: snapshot)

    // 加载完成后，立即检查每季在媒体服务器中的入库状态
    seasonAvailabilityRevision &+= 1
    let availabilityRevision = seasonAvailabilityRevision
    do {
      try await checkSeasonsStatus(
        snapshot: snapshot,
        episodeGroup: load.episodeGroup,
        preserveVisibleState: false,
        isCurrent: {
          self.seasonAvailabilityRevision == availabilityRevision
            && self.isSeasonLoadOwnerCurrent(load)
        }
      )
    } catch is CancellationError {
      // 只是被后来的一次入库检查取代（回到前台、试看的集入库）：入库状态由那次写，接着读订阅状态。
      // 这次加载本身作废时，下面的校验照样中止。
    }
    try validateSeasonLoad(load, snapshot: snapshot)

    // 同时检查各季当前的订阅状态
    if apiService.accessPolicy.canSubscribe(to: "电视剧") {
      do {
        let summaries = try await loadSubscriptionSummaries(
          forceRefresh: forceRefreshSubscriptions
        )
        try validateSeasonLoad(load, snapshot: snapshot)
        applySubscriptionSummaries(summaries)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        try validateSeasonLoad(load, snapshot: snapshot)
        Logger.error("检查季订阅状态失败: \(error)")
        errorMessage = APIError.readFailureText(error)
      }
    } else {
      try validateSeasonLoad(load, snapshot: snapshot)
      applySubscriptionSummaries([:])
    }

    if needsAvailabilityRecheck {
      needsAvailabilityRecheck = false
      seasonAvailabilityRevision &+= 1
      let recheckRevision = seasonAvailabilityRevision
      do {
        try await checkSeasonsStatus(
          snapshot: snapshot,
          episodeGroup: load.episodeGroup,
          preserveVisibleState: false,
          isCurrent: {
            self.seasonAvailabilityRevision == recheckRevision
              && self.isSeasonLoadOwnerCurrent(load)
          }
        )
      } catch is CancellationError {}
    }
  }

  /// 调用后端接口，比对媒体库中已有的集数，确定每一季的完整性
  func checkSeasonsStatus() async {
    guard let apiService else { return }
    let snapshot = apiService.sessionSnapshot()
    let episodeGroup = effectiveEpisodeGroup
    seasonAvailabilityRevision &+= 1
    let revision = seasonAvailabilityRevision
    do {
      try await checkSeasonsStatus(
        snapshot: snapshot,
        episodeGroup: episodeGroup,
        preserveVisibleState: true,
        isCurrent: {
          self.seasonAvailabilityRevision == revision
            && self.effectiveEpisodeGroup == episodeGroup
        }
      )
    } catch is CancellationError {
      return
    } catch {
      guard seasonAvailabilityRevision == revision,
        effectiveEpisodeGroup == episodeGroup,
        apiService.isSessionUnchanged(from: snapshot)
      else { return }
      Logger.error("检查季入库状态失败: \(error)")
    }
  }

  private func checkSeasonsStatus(
    snapshot: APIServiceSessionSnapshot,
    episodeGroup: String?,
    preserveVisibleState: Bool,
    isCurrent: () -> Bool
  ) async throws {
    guard let apiService else { throw CancellationError() }
    guard apiService.isSessionUnchanged(from: snapshot), isCurrent() else {
      throw CancellationError()
    }
    let requestedScope = SeasonAvailabilityScope(
      owner: apiService.sessionSnapshot(),
      episodeGroup: episodeGroup
    )
    let previousScope = seasonAvailabilityScope
    let previousStatuses = seasonsNotExisted
    let previousWasLoaded = isSeasonAvailabilityLoaded
    // 同账号、同剧集组的后台复查保留上一成功快照，成功后再整体替换。
    let canPreserveVisibleState =
      preserveVisibleState
      && previousWasLoaded
      && previousScope == requestedScope

    seasonAvailabilityScope = requestedScope
    if !canPreserveVisibleState {
      isSeasonAvailabilityLoaded = false
      if previousScope != requestedScope {
        seasonsNotExisted = [:]
      }
    }

    guard apiService.accessPolicy.canSubscribe(to: "电视剧"),
      apiService.accessPolicy.canCheckMissingSeasons
    else {
      seasonsNotExisted = [:]
      isSeasonAvailabilityLoaded = false
      return
    }
    needsAvailabilityRecheck = false

    do {
      let result = try await apiService.checkSeasonsNotExists(
        mediaInfo: seasonAvailabilityMedia(episodeGroup: episodeGroup), forDisplay: true
      )
      try Task.checkCancellation()
      guard apiService.isSessionUnchanged(from: snapshot), isCurrent() else {
        throw CancellationError()
      }

      var newStatus: [Int: Int] = [:]

      for item in result {
        // 状态定义映射：
        // 0 -> 已完整入库 (Exists)
        // 1 -> 部分集数缺失 (Partial)
        // 2 -> 整季缺失 (Missing)
        var state = 0
        if item.episodes.isEmpty {
          state = 2
        } else if item.episodes.count < item.total_episode {
          state = 1
        }
        newStatus[item.season] = state
      }
      seasonsNotExisted = newStatus
      isSeasonAvailabilityLoaded = true
      seasonAvailabilityScope = requestedScope
    } catch is CancellationError {
      restoreOrClearAvailabilityAfterInterruption(
        previousScope: previousScope,
        previousStatuses: previousStatuses,
        previousWasLoaded: previousWasLoaded,
        requestedScope: requestedScope,
        requestIsCurrent: isCurrent()
      )
      throw CancellationError()
    } catch {
      let requestIsCurrent = isCurrent()
      guard apiService.isSessionUnchanged(from: snapshot), requestIsCurrent else {
        restoreOrClearAvailabilityAfterInterruption(
          previousScope: previousScope,
          previousStatuses: previousStatuses,
          previousWasLoaded: previousWasLoaded,
          requestedScope: requestedScope,
          requestIsCurrent: requestIsCurrent
        )
        throw CancellationError()
      }
      restoreOrClearAvailabilityAfterInterruption(
        previousScope: previousScope,
        previousStatuses: previousStatuses,
        previousWasLoaded: previousWasLoaded,
        requestedScope: requestedScope,
        requestIsCurrent: true
      )
      Logger.error("检查季入库状态失败: \(error)")
    }
  }

  private func restoreOrClearAvailabilityAfterInterruption(
    previousScope: SeasonAvailabilityScope,
    previousStatuses: [Int: Int],
    previousWasLoaded: Bool,
    requestedScope: SeasonAvailabilityScope,
    requestIsCurrent: Bool
  ) {
    guard let apiService else { return }
    guard requestIsCurrent else { return }

    let currentScope = SeasonAvailabilityScope(
      owner: apiService.sessionSnapshot(),
      episodeGroup: effectiveEpisodeGroup
    )
    guard currentScope == requestedScope, previousScope == requestedScope else {
      seasonsNotExisted = [:]
      isSeasonAvailabilityLoaded = false
      seasonAvailabilityScope = currentScope
      return
    }

    seasonsNotExisted = previousStatuses
    isSeasonAvailabilityLoaded = previousWasLoaded
    seasonAvailabilityScope = previousScope
  }

  func seasonAvailabilityMedia() throws -> MediaInfo {
    try seasonAvailabilityMedia(episodeGroup: effectiveEpisodeGroup)
  }

  private func seasonAvailabilityMedia(episodeGroup: String?) throws -> MediaInfo {
    let encoder = JSONEncoder()
    var payload = try JSONDecoder().decode(
      [String: JSONValue].self,
      from: encoder.encode(mediaInfo)
    )
    payload["episode_group"] = .string(episodeGroup ?? "")
    return try JSONDecoder().decode(MediaInfo.self, from: encoder.encode(payload))
  }

  /// 查询当前媒体所有分季订阅摘要，填充 seasonSubscriptions 和 subscribedSeasons
  @discardableResult
  func checkSubscriptionStatus(
    forceRefresh: Bool = false, verifiedSince: ContinuousClock.Instant? = nil
  ) async -> Bool {
    guard let apiService else { return false }
    guard apiService.accessPolicy.canSubscribe(to: "电视剧") else {
      seasonSubscriptions = [:]
      subscribedSeasons = []
      return false
    }

    do {
      let summaries = try await loadSubscriptionSummaries(forceRefresh: forceRefresh, verifiedSince: verifiedSince)
      applySubscriptionSummaries(summaries)
      return true
    } catch {
      if error is CancellationError {
        return false
      }
      Logger.error("检查季订阅状态失败: \(error)")
      errorMessage = APIError.readFailureText(error)
      return false
    }
  }

  private func refreshSubscriptionSummaries(forceRefresh: Bool, checkingSeason: Int? = nil) async throws {
    applySubscriptionSummaries(
      try await loadSubscriptionSummaries(forceRefresh: forceRefresh, checkingSeason: checkingSeason)
    )
  }

  private func loadSubscriptionSummaries(
    forceRefresh: Bool, checkingSeason: Int? = nil, verifiedSince: ContinuousClock.Instant? = nil
  ) async throws -> [Int: SeasonSubscriptionSummary] {
    guard let apiService else { throw CancellationError() }
    let subscriptions = try await apiService.fetchSubscriptions(forceRefresh: forceRefresh, verifiedSince: verifiedSince)
    let trials = apiService.sessionScope.episodeTrial
    return try SeasonSubscriptionSummary.indexBySeason(from: subscriptions, matching: mediaInfo) {
      // 按季删除还会影响同季未显示的其他剧集组。只核对本次要删除的季。
      if let checkingSeason, $0.season == checkingSeason { return try trials.checkedTrialState(of: $0) }
      return trials.trialState(of: $0)
    }
  }

  private func applySubscriptionSummaries(_ summaries: [Int: SeasonSubscriptionSummary]) {
    hasSubscriptionSnapshot = true
    seasonSubscriptions = summaries
    subscribedSeasons = Set(summaries.keys)
  }

  static func performSeasonPrimaryAction(
    season: TmdbSeason,
    isSubscribed: Bool?,
    refreshSubscribedState: (Int) async -> Bool?,
    showUnsubscribeConfirm: (Int) -> Void,
    prepareSubscription: (Int) -> Void
  ) async {
    guard let seasonNumber = season.subscriptionSeason else { return }
    // 没有订阅快照时只重试查询，不把未知状态当作未订阅。
    guard let latestSubscribedState = await refreshSubscribedState(seasonNumber),
      let isSubscribed, latestSubscribedState == isSubscribed else { return }
    if latestSubscribedState {
      showUnsubscribeConfirm(seasonNumber)
    } else {
      prepareSubscription(seasonNumber)
    }
  }

  private var canPresentSeasonAction: Bool {
    sheetSubscribe == nil && showUnsubscribeConfirm == nil && episodeTrialNoticeSeason == nil
  }

  /// 从季卡或详情页头部按下时就占用这一季。刷新只核实原意图，不能把订阅变成取消，反之亦然。
  @discardableResult
  func startSeasonAction(
    season: TmdbSeason, isSubscribed: Bool?, isCurrent: @escaping @MainActor () -> Bool
  ) -> Task<Void, Never>? {
    guard let apiService, apiService.accessPolicy.canSubscribe(to: "电视剧"), let number = season.subscriptionSeason,
      canPresentSeasonAction,
      subscribingSeasons.insert(number).inserted
    else { return nil }
    let snapshot = apiService.sessionSnapshot()
    let group = effectiveEpisodeGroup
    let heldByTrial = isSeasonHeldByEpisodeTrial(number)
    let fullyAvailable = isSeasonFullyAvailable(number)
    return Task { @MainActor in
      defer { subscribingSeasons.remove(number) }
      await Self.performSeasonPrimaryAction(
        season: season, isSubscribed: isSubscribed,
        refreshSubscribedState: { seasonNumber in
          guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot), isCurrent(),
            await checkSubscriptionStatus(forceRefresh: true),
            !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot), apiService.accessPolicy.canSubscribe(to: "电视剧"),
            isCurrent(), canPresentSeasonAction, effectiveEpisodeGroup == group,
            isSeasonHeldByEpisodeTrial(seasonNumber) == heldByTrial
          else { return nil }
          return isSeasonSubscribed(seasonNumber)
        },
        showUnsubscribeConfirm: { requestUnsubscribe(season: $0) },
        prepareSubscription: { prepareSubscription(seasonNumber: $0, fullyAvailable: fullyAvailable) })
    }
  }

  /// 这一季的集都在媒体库里。没查到入库状态时按不确定处理，不算完整。
  func isSeasonFullyAvailable(_ seasonNumber: Int) -> Bool {
    isSeasonAvailabilityLoaded && (seasonsNotExisted[seasonNumber] ?? 0) == 0
  }

  func prepareSubscription(seasonNumber: Int, fullyAvailable: Bool? = nil) {
    guard apiService?.accessPolicy.canSubscribe(to: "电视剧") == true else { return }
    // 已完整入库的季显式全集洗版；其他情况不传洗版字段，让后端应用默认配置。
    let isFullyAvailable = fullyAvailable ?? isSeasonFullyAvailable(seasonNumber)

    self.sheetSubscribe = Subscribe(
      id: nil,
      name: mediaInfo.title ?? "",
      year: mediaInfo.year,
      type: mediaInfo.type ?? "电视剧",
      season: seasonNumber,
      poster: mediaInfo.poster_path,
      state: "N",
      last_update: nil,
      tmdbid: mediaInfo.tmdb_id,
      doubanid: mediaInfo.douban_id,
      bangumiid: mediaInfo.bangumi_id,
      anilistid: mediaInfo.anilist_id,
      media_source: mediaInfo.identity?.source,
      media_id: mediaInfo.identity?.mediaId,
      best_version: isFullyAvailable ? 1 : nil,
      best_version_full: isFullyAvailable ? 1 : nil,
      episode_group: effectiveEpisodeGroup,
      mediaid: mediaInfo.apiMediaId
    )
  }

  func unsubscribeSeason(_ confirmed: SeasonSubscriptionSummary) async {
    guard let apiService else { return }
    let seasonNumber = confirmed.season
    guard subscribingSeasons.insert(seasonNumber).inserted else { return }
    defer { subscribingSeasons.remove(seasonNumber) }
    // 等结果期间用户可能已经打开了别的季的确认框：只关这一季的。
    func closeConfirmation() {
      if showUnsubscribeConfirm?.season == seasonNumber { showUnsubscribeConfirm = nil }
    }
    let sessionSnapshot = apiService.sessionSnapshot()

    func refresh(beforeDeletion: Bool) async throws -> Bool {
      do {
        try await refreshSubscriptionSummaries(
          forceRefresh: true, checkingSeason: beforeDeletion ? seasonNumber : nil)
        return apiService.isSessionUnchanged(from: sessionSnapshot)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return false }
        let prefix = beforeDeletion ? "无法核对订阅，" : "订阅已取消，但列表刷新失败，"
        errorMessage = prefix + APIError.readFailureText(error)
        return false
      }
    }

    do {
      // 按确认时的最大范围核对删除协议。刷新后可以收窄为按 ID 删除，不能扩大为整季删除。
      try await apiService.withVerifiedMutation(requiring: confirmed.deletesWholeSeason ? .subscription : .fixed) {
        guard try await refresh(beforeDeletion: true) else { return }
        guard let summary = seasonSubscriptions[seasonNumber] else {
          closeConfirmation()
          return
        }
        // 本机的试看订阅要先停搜索再删，交给试看服务；按季删除不会停搜索。
        guard !summary.isEpisodeTrial else {
          closeConfirmation()
          episodeTrialNoticeSeason = seasonNumber
          return
        }
        // 平时和 Web 一样按季删除；同季还有本机试看订阅时只删这条正式订阅，试看留给试看服务收尾。
        // 打开确认框时只删一条的，确认前试看结束了也只删这一条：刷新只能收窄范围，不能扩大成整季删除。
        let deletesWholeSeason = confirmed.deletesWholeSeason && summary.deletesWholeSeason
        // 确认框里说要删哪些就只删哪些，有变化时不动，让用户重新确认。
        // 只删一条：那条在别处被删了（或删了重建、拿回同一个 ID）、这一季现在显示的是另一条。
        // 确认的是整季删除：这一季的正式订阅要和确认时一样，别处又建了（或删了）同季的订阅时不能照原样删；
        // 显示哪一条不影响删除范围，不用比。确认后同季多了本机试看、不能再按季删时，只有这一季只有这一条
        // 正式订阅才改成删它，否则会留下确认要删的其他订阅。
        // 强刷之后、MoviePilot 执行删除之前别处新建的同季订阅仍会被一起删掉（按季删除在服务器上重新挑选）。
        // 这段只有一次请求的时间，还要别人恰好在这一刻给同一季建了另一个剧集组或另一个账号的订阅，
        // 重新订阅即可恢复；为它改成逐条删除要处理部分删除和权限，按已知情况接受。
        let unchanged =
          confirmed.deletesWholeSeason
          ? summary.seasonMembers == confirmed.seasonMembers
            && (summary.deletesWholeSeason || summary.isOnlySeasonMember)
          : summary.isSameSubscription(as: confirmed)
        guard unchanged else {
          closeConfirmation()
          errorMessage = "这一季的订阅刚刚有变化，请确认后重新取消"
          return
        }
        let result: (success: Bool, message: String?)
        if deletesWholeSeason {
          result = try await apiService.deleteSubscriptionResult(media: mediaInfo, season: seasonNumber)
        } else {
          result = try await apiService.deleteSubscriptionResult(id: summary.id)
        }
        guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
        if result.success {
          // 删除已经落到远端；后续列表刷新失败也不能吞掉订阅变更通知。
          closeConfirmation()
          NotificationCenter.default.post(name: .subscriptionDidUpdate, object: self)
          _ = try await refresh(beforeDeletion: false)
        } else {
          errorMessage =
            MediaIdentifier.normalizedString(result.message)
            ?? "取消订阅失败"
        }
      }
    } catch is CancellationError {
      return
    } catch {
      guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
      errorMessage = APIError.failureText(error, fallback: error.localizedDescription)
    }
  }

  // MARK: - UI 状态辅助方法

  /// 根据入库状态返回对应的资产颜色名称
  func getStatusColor(season: Int) -> String {
    guard isSeasonAvailabilityLoaded else { return "gray" }
    guard let state = seasonsNotExisted[season] else { return "green" }
    switch state {
    case 1: return "orange"  // 部分缺失
    case 2: return "red"  // 完全缺失
    default: return "green"  // 已完整入库
    }
  }

  func getStatusText(season: Int) -> String? {
    guard isSeasonAvailabilityLoaded else { return nil }
    guard let state = seasonsNotExisted[season] else { return "已入库" }
    switch state {
    case 1: return "部分缺失"
    case 2: return "缺失"
    default: return "已入库"
    }
  }

  /// 已确认媒体库里至少有这一季的一部分。状态还没读到时为 false。
  func isSeasonInLibrary(_ seasonNumber: Int) -> Bool {
    isSeasonAvailabilityLoaded && seasonsNotExisted[seasonNumber] != 2
  }

  func isSeasonSubscribed(_ seasonNumber: Int) -> Bool {
    seasonSubscriptions[seasonNumber] != nil
  }

  /// 页面显示期间跟着本机试看订阅刷新各季状态：发起、取消、收尾或在别处改过删过而放手后，重新读取订阅列表。
  /// 调用方在页面的 `.task` 里等待它，页面离开、任务取消时返回。
  func followEpisodeTrials() async {
    guard let trials = apiService?.sessionScope.episodeTrial else { return }
    let changes = trials.$credentials.map(EpisodeTrialHold.holds(in:)).removeDuplicates().dropFirst().values
    for await _ in changes {
      await checkSubscriptionStatus(forceRefresh: true)
    }
  }

  /// 页面显示期间试看的集入库时，重查各季入库状态，「缺失」「部分缺失」跟着变。
  /// 调用方在页面的 `.task` 里等待它，页面离开、任务取消时返回。
  func followEpisodeTrialReadiness() async {
    guard let trials = apiService?.sessionScope.episodeTrial else { return }
    // 试看键以 TMDB 编号开头（见 `EpisodeTrialRequest.seasonKey`）；这一页没有 TMDB 编号时任何一集入库都重查。
    let prefix = MediaIdentifier.truthyNumericIdentifier(mediaInfo.tmdb_id).map { "\($0)|" }
    func readyKeys(_ progress: [String: EpisodeTrialProgress]) -> Set<String> {
      Set(progress.filter { $0.value.isReady && prefix.map($0.key.hasPrefix) != false }.keys)
    }
    // 进度一变就记下要重查：查的途中又有集入库（随后可能被详情页重读清掉），查完再补一次。
    let (rechecks, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    var ready = readyKeys(trials.progress)
    let observation = trials.$progress.dropFirst().sink { progress in
      let current = readyKeys(progress)
      if !current.isSubset(of: ready) { continuation.yield() }
      ready = current
    }
    defer {
      observation.cancel()
      continuation.finish()
    }
    for await _ in rechecks {
      await checkSeasonsStatus()
    }
  }

  /// 当前账号能否取消试看订阅（管理员）。
  var canCancelEpisodeTrial: Bool { apiService?.sessionScope.episodeTrial.canCancelTrial == true }

  /// 取消这一季的试看订阅：请求停止搜索，搜索结束后删掉订阅，再刷新各季订阅状态。
  /// 搜索还没停下来时这一季显示「取消试看中」，由试看服务在后台收尾。
  func cancelEpisodeTrial(season seasonNumber: Int) async {
    guard let apiService, let summary = seasonSubscriptions[seasonNumber], summary.isEpisodeTrial else { return }
    subscribingSeasons.insert(seasonNumber)
    defer { subscribingSeasons.remove(seasonNumber) }
    let sessionSnapshot = apiService.sessionSnapshot()
    let outcome = await apiService.sessionScope.episodeTrial.cancelTrial(subscriptionID: summary.id)
    guard apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
    if let message = outcome.failureMessage { errorMessage = message }
    _ = try? await refreshSubscriptionSummaries(forceRefresh: true)
  }

  func isSeasonHeldByEpisodeTrial(_ seasonNumber: Int) -> Bool {
    seasonSubscriptions[seasonNumber]?.isEpisodeTrial == true
  }

  func isSeasonCancellingTrial(_ seasonNumber: Int) -> Bool {
    seasonSubscriptions[seasonNumber]?.trialState == .cancelling
  }

  /// 已订阅的季按下后：正式订阅确认取消；试看中的季只提示，不进入取消流程。
  func requestUnsubscribe(season seasonNumber: Int) {
    if isSeasonHeldByEpisodeTrial(seasonNumber) {
      episodeTrialNoticeSeason = seasonNumber
    } else if let summary = seasonSubscriptions[seasonNumber] {
      showUnsubscribeConfirm = summary
    }
  }

  func isSeasonSubscribing(_ seasonNumber: Int) -> Bool {
    subscribingSeasons.contains(seasonNumber)
  }

  func subscriptionSummary(for seasonNumber: Int) -> SeasonSubscriptionSummary? {
    seasonSubscriptions[seasonNumber]
  }

  func subscriptionGroupText(for seasonNumber: Int) -> String {
    seasonSubscriptions[seasonNumber]?.groupDisplayName(episodeGroups: episodeGroups) ?? "默认剧集组"
  }

  func subscriptionStatusText(for seasonNumber: Int) -> String? {
    seasonSubscriptions[seasonNumber]?.statusDisplayText(episodeGroups: episodeGroups)
  }

  func unsubscribeConfirmationMessage(for seasonNumber: Int) -> String {
    seasonSubscriptions[seasonNumber].map(unsubscribeConfirmationMessage(for:))
      ?? confirmationMessage(season: seasonNumber, groupText: "默认剧集组")
  }

  /// 确认框的说明：按冻结的那条订阅写剧集组，列表刷新了也不变。
  /// 按季删除会一起删掉同季的其他正式订阅（别的剧集组、别的账号），有几条、用哪些剧集组都写出来。
  func unsubscribeConfirmationMessage(for summary: SeasonSubscriptionSummary) -> String {
    let current = summary.groupDisplayName(episodeGroups: episodeGroups)
    guard summary.deletesWholeSeason, summary.seasonMembers.count > 1 else {
      return confirmationMessage(season: summary.season, groupText: current)
    }
    var groups = [current]
    for name in summary.seasonMembers.map({
      SubscriptionCancelConfirmation.episodeGroupDisplayName($0.episodeGroup, episodeGroups: episodeGroups)
    }).sorted() where !groups.contains(name) {
      groups.append(name)
    }
    let base = SubscriptionCancelConfirmation.message(
      title: mediaInfo.cleanedTitle ?? mediaInfo.title ?? "", season: summary.season)
    return "\(base)\n这一季有 \(summary.seasonMembers.count) 条订阅，会一起取消：\(groups.joined(separator: "、"))"
  }

  private func confirmationMessage(season: Int, groupText: String) -> String {
    SubscriptionCancelConfirmation.message(
      title: mediaInfo.cleanedTitle ?? mediaInfo.title ?? "", season: season, episodeGroupText: groupText)
  }
}
