import SwiftUI
import Combine

/// 共享映射、按需查找或名称识别得到的 TMDB 目标，连同请求时的原来源身份。
struct TMDBTargetResolution {
  let origin: MediaIdentity
  let target: MediaInfo
  /// 只靠片名、年份猜出，后端没有确认过这层关系。
  var isNameRecognized = false
}

/// 默认详情入口的目标选择。只在共享映射与按需识别/上报 API 可用（后端 v3.2.9 起），
/// 且条目解析后的主来源是豆瓣、Bangumi、AniList 时改道；
/// 合集、音乐、主来源是 TMDB 或插件等其他来源的条目保持原样。
nonisolated enum TMDBDetailOpenPolicy {
  private static let reroutablePrimarySources: Set<String> = ["douban", "bangumi", "anilist"]

  enum Decision: Equatable {
    /// 条目自己带着可用的 TMDB 编号，直接打开，不再识别。
    case openTMDB(Int)
    /// 先按后端共享映射/按需查找确认 TMDB。
    case recognize
    /// 打开原条目。
    case openSource
  }

  /// 条目带来源季号时，只有后端确认了 TMDB 季的目标才能用；否则回原来源页，不替用户猜一季。
  static func targetKeepsConfirmedSeason(_ target: MediaInfo, for item: MediaInfo) -> Bool {
    guard MediaIdentifier.normalizedTMDBType(item.type) == "tv",
      let season = item.season, season >= 0
    else { return true }
    return target.tmdbSeasonHint != nil
  }

  static func decision(
    for item: MediaInfo,
    isEnabled: Bool,
    hasRecognitionReporting: Bool
  ) -> Decision {
    // 默认打开 TMDB 详情要求共享映射和能把识别结果写回共享表的按需识别 API。
    // 低于 v3.2.9、版本读不出或无法解析时不启用，避免为了跳转退回名称识别去直查 TMDB。
    guard isEnabled, hasRecognitionReporting, item.shouldPreloadDetail else { return .openSource }
    // 只按解析后的主来源改道：插件条目即使带辅助豆瓣 ID 也留在自己的详情页。
    guard let primarySource = item.identity?.source,
      reroutablePrimarySources.contains(primarySource),
      item.type != "音乐"
    else { return .openSource }
    if let tmdbId = MediaIdentifier.validNumericIdentifier(item.tmdb_id) {
      return .openTMDB(tmdbId)
    }
    return .recognize
  }
}

/// 一次识别动作的发布来源：进度、未识别弹窗和跳转共用同一份页面归属。
/// 来源 token 失效（离页、切换 Tab、目标交接）后，旧动作不再能发布任何用户可见结果。
@MainActor
struct MediaActionSource {
  weak var coordinator: ImageNavigationCoordinator?
  let token: ImageNavigationSourceToken

  var isCurrent: Bool {
    coordinator?.isCurrent(token) ?? false
  }
}

/// 识别动作的归属单位。Handler 只按它统计进度；弹窗发布前再核对来源是否仍有效。
@MainActor
final class MediaActionAttempt {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let id = UUID()
  let source: MediaActionSource?
  fileprivate var isFinished = false

  init(source: MediaActionSource?) {
    self.source = source
  }

  var canPublish: Bool {
    !isFinished && (source?.isCurrent ?? true)
  }
}

@MainActor
class MediaActionHandler: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 默认打开详情时等待后端确认 TMDB 目标的上限；超过就显示原来源详情页。
  nonisolated static let defaultOpenRecognitionTimeout: Duration = .seconds(5)

  private let apiService: APIService
  private let openRecognitionTimeout: Duration

  private var activeAttempts: [UUID: MediaActionAttempt] = [:]
  private var coordinatorObservations: [UUID: AnyCancellable] = [:]

  #if TESTING
    var activeCoordinatorObservationCountForTesting: Int {
      coordinatorObservations.count
    }
  #endif

  init(
    apiService: APIService,
    openRecognitionTimeout: Duration = MediaActionHandler.defaultOpenRecognitionTimeout
  ) {
    self.apiService = apiService
    self.openRecognitionTimeout = openRecognitionTimeout
  }

  /// 任一识别动作仍在进行。多个动作重叠时保持为真，先结束的动作不会关掉后一个的进度。
  @Published private(set) var isRecognizingTmdb = false
  @Published var showTMDBNotFoundAlert = false
  /// 以 TMDB 为目标的动作识别请求失败（网络、后端、解码）的次数；`MediaActionModifier` 每次增加时弹一条错误提示。
  /// 用计数而不是布尔：连续两次失败也要各提示一次。
  @Published private(set) var tmdbRecognitionFailureCount = 0
  static let tmdbRecognitionFailureMessage = "没能识别 TMDB 条目，请稍后再试"

  func cancelPresentation() {
    showTMDBNotFoundAlert = false
  }

  // MARK: - 识别动作归属

  /// 每次识别各自计数；不做按入口去重。重复导航由各入口的 source token /
  /// 按钮单飞状态拦截，按条目去重反而会把同名不同年份的两张卡合并掉。
  /// 来源页面在登记前已经失效（含协调器已释放）时直接返回已结束的归属对象，不拉起识别进度。
  func beginRecognition(source: MediaActionSource?) -> MediaActionAttempt {
    let attempt = MediaActionAttempt(source: source)
    if let source, !source.isCurrent {
      attempt.isFinished = true
      return attempt
    }
    activeAttempts[attempt.id] = attempt
    observeCoordinatorIfNeeded(source?.coordinator)
    updateRecognitionState()
    return attempt
  }

  /// 当前动作是否仍归属于有效页面；识别进度提前结束后仍可按 `source.isCurrent` 约束后续阶段。
  private func isActionActive(
    source: MediaActionSource?,
    attempt: MediaActionAttempt? = nil
  ) -> Bool {
    (attempt?.canPublish ?? true) && (source?.isCurrent ?? true)
  }

  func reportRecognitionFailure(_ attempt: MediaActionAttempt) {
    if attempt.canPublish, !Task.isCancelled { tmdbRecognitionFailureCount &+= 1 }
  }

  func endRecognition(_ attempt: MediaActionAttempt) {
    guard activeAttempts.removeValue(forKey: attempt.id) != nil else { return }
    attempt.isFinished = true
    updateRecognitionState()
    pruneCoordinatorObservation(stackID: attempt.source?.token.stackID)
  }

  private func updateRecognitionState() {
    let isActive = !activeAttempts.isEmpty
    guard isRecognizingTmdb != isActive else { return }
    isRecognizingTmdb = isActive
  }

  /// 来源栈变化或释放后旧动作失去发布资格：进度撤下，后续不再弹窗或抢先跳转。
  /// 按值类型 `stackID` 捕获而非只依赖弱引用 coordinator：coordinator 在 `deinit` 里触发
  /// `retire()` 发出 `objectWillChange` 时，弱引用已为 nil，按 `stackID` 仍可立即失效并回收订阅。
  private func observeCoordinatorIfNeeded(_ coordinator: ImageNavigationCoordinator?) {
    guard let coordinator else { return }
    let stackID = coordinator.id
    guard coordinatorObservations[stackID] == nil else { return }
    coordinatorObservations[stackID] = coordinator.objectWillChange
      .sink { [weak self] _ in
        Task { @MainActor in
          self?.invalidateAttempts(forStackID: stackID)
        }
      }
  }

  private func invalidateAttempts(forStackID stackID: UUID) {
    let stale = activeAttempts.values.filter { attempt in
      guard let source = attempt.source, source.token.stackID == stackID else { return false }
      return !source.isCurrent
    }
    for attempt in stale {
      endRecognition(attempt)
    }
    pruneCoordinatorObservation(stackID: stackID)
  }

  private func pruneCoordinatorObservation(stackID: UUID?) {
    guard let stackID else { return }
    guard
      !activeAttempts.values.contains(where: {
        $0.source?.token.stackID == stackID
      })
    else { return }
    coordinatorObservations.removeValue(forKey: stackID)?.cancel()
  }

  // MARK: - 打开媒体详情

  /// 打开媒体详情的默认入口：按下立即推入详情页。
  ///
  /// 后端已经给出 TMDB 目标的条目（含焦点预载确认、电影自带编号）同步推入目标，行为不变。
  /// 还需要后端确认的条目先推入原来源详情，确认任务归该导航条目所有：
  /// 确认到就把同一 entry 的呈现目标切到 TMDB；确认不到、失败、超时或离页就保持原来源。
  @discardableResult
  func openMediaDetail(
    _ item: MediaInfo,
    in coordinator: ImageNavigationCoordinator,
    sourceToken: ImageNavigationSourceToken,
    loadingPosterURL: URL? = nil,
    sourcePosterSources: [MediaDetailEntryPosterSource] = []
  ) async -> ImageNavigationEntry? {
    guard !Task.isCancelled, coordinator.isCurrent(sourceToken), apiService.requireDetailAccess() else { return nil }
    let sessionSnapshot = apiService.sessionSnapshot()
    let images = item.imageURLs(using: apiService)
    let posterURL = loadingPosterURL ?? images.poster
    // 卡片的主图加载失败时会改显示原图，且 TMDB 目标会清空图片路径；保留可重算的来源输入，
    // 既能复用卡片正在显示的那张，也能在图片配置刷新后按当前配置重算，不丢失有效入口图。
    let resolvedPosterSources = sourcePosterSources.isEmpty
      ? MediaDetailPlaceholderImage.posterSources(
        for: item, explicitPosterURL: loadingPosterURL, using: apiService)
      : sourcePosterSources
    let isTV = MediaIdentifier.normalizedTMDBType(item.type) == "tv"

    switch TMDBDetailOpenPolicy.decision(
      for: item,
      isEnabled: apiService.accountData.bool(for: .defaultOpenTMDBDetail),
      hasRecognitionReporting: apiService.supportsTMDBRecognitionReporting
    ) {
    case .openSource:
      return pushIfCurrent(item, posterURL: posterURL, sourcePosterSources: resolvedPosterSources,
          sourceToken: sourceToken, in: coordinator)

    case .openTMDB(let tmdbId):
      // 焦点预载已经拿到后端确认的目标：直接入栈并复用同一个预载任务。
      if let target = apiService.mediaPreloader.confirmedTMDBTarget(for: item),
        TMDBDetailOpenPolicy.targetKeepsConfirmedSeason(target, for: item)
      {
        return pushIfCurrent(target, posterURL: posterURL, sourcePosterSources: resolvedPosterSources,
          sourceToken: sourceToken, in: coordinator)
      }
      // 来源季号不能直接当成 TMDB 季：先推入来源页，由后端确认后再切换。
      if isTV, let season = item.season, season >= 0 {
        return pushPendingDetail(
          item,
          in: coordinator,
          sourceToken: sourceToken,
          posterURL: posterURL,
          sourcePosterSources: resolvedPosterSources,
          sessionSnapshot: sessionSnapshot
        )
      }
      // 电影没有 TMDB 季；条目上残留的季号不能带进 TMDB 目标。编号直接来自卡片，视为已确认。
      var target = Self.tmdbJumpTarget(
        for: item, tmdbId: tmdbId,
        season: isTV ? nil : .some(nil))
      target.tmdbRouteOrigin = Self.routeOrigin(for: item, tmdbId: tmdbId)
      return pushIfCurrent(target, posterURL: posterURL, sourcePosterSources: resolvedPosterSources,
          sourceToken: sourceToken, in: coordinator)

    case .recognize:
      // 焦点预载已经拿到后端确认的目标（含没有 tmdb_id 的豆瓣条目）：直接入栈并复用任务。
      if let target = apiService.mediaPreloader.confirmedTMDBTarget(for: item),
        TMDBDetailOpenPolicy.targetKeepsConfirmedSeason(target, for: item)
      {
        return pushIfCurrent(target, posterURL: posterURL, sourcePosterSources: resolvedPosterSources,
          sourceToken: sourceToken, in: coordinator)
      }
      return pushPendingDetail(
        item,
        in: coordinator,
        sourceToken: sourceToken,
        posterURL: posterURL,
        sourcePosterSources: resolvedPosterSources,
        sessionSnapshot: sessionSnapshot
      )
    }
  }

  private func pushPendingDetail(
    _ item: MediaInfo,
    in coordinator: ImageNavigationCoordinator,
    sourceToken: ImageNavigationSourceToken,
    posterURL: URL?,
    sourcePosterSources: [MediaDetailEntryPosterSource],
    sessionSnapshot: APIServiceSessionSnapshot
  ) -> ImageNavigationEntry? {
    guard
      let entry = coordinator.push(
        item,
        loadingPosterURL: posterURL,
        sourcePosterSources: sourcePosterSources,
        ifCurrent: sourceToken,
        awaitsTargetResolution: true
      )
    else { return nil }

    let apiService = self.apiService
    let timeout = self.openRecognitionTimeout
    coordinator.startDetailTargetResolution(entryID: entry.id) {
      // 点击时的会话已失效时不要再发第一段映射查询；任务可能排队到刷新之后才开始。
      guard apiService.isSessionUnchanged(from: sessionSnapshot), !Task.isCancelled else {
        return nil
      }
      let target = await Self.resolveConfirmedTMDBTarget(
        for: item, apiService: apiService, timeout: timeout,
        sessionSnapshot: sessionSnapshot)
      guard apiService.isSessionUnchanged(from: sessionSnapshot), !Task.isCancelled else {
        return nil
      }
      guard let target,
        TMDBDetailOpenPolicy.targetKeepsConfirmedSeason(target, for: item)
      else { return nil }
      return target
    }
    return entry
  }

  /// 所有默认入口的入栈都经过这里：任务已被后一次点击取消时直接放弃。
  private func pushIfCurrent(
    _ target: MediaInfo,
    posterURL: URL?,
    sourcePosterSources: [MediaDetailEntryPosterSource],
    sourceToken: ImageNavigationSourceToken,
    in coordinator: ImageNavigationCoordinator
  ) -> ImageNavigationEntry? {
    guard !Task.isCancelled else { return nil }
    return coordinator.push(
      target, loadingPosterURL: posterURL, sourcePosterSources: sourcePosterSources,
      ifCurrent: sourceToken)
  }

  /// 只向后端要确认过的 TMDB 目标，最多等 `timeout`；不在这里做名称识别。
  private static func resolveConfirmedTMDBTarget(
    for item: MediaInfo,
    apiService: APIService,
    timeout: Duration,
    sessionSnapshot: APIServiceSessionSnapshot
  ) async -> MediaInfo? {
    await withTaskGroup(of: MediaInfo?.self) { group in
      group.addTask {
        (try? await Self.mappedTMDBTarget(
          for: item, apiService: apiService, expectedSession: sessionSnapshot))?.target
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return nil
      }
      let target = await group.next() ?? nil
      group.cancelAll()
      return target
    }
  }

  func searchResourcesTarget(
    for item: MediaInfo, sites: String? = nil
  ) -> ResourceSearchRequest {
    return ResourceSearchRequest(
      keyword: item.apiMediaId ?? "",
      type: item.type,
      area: "title",
      title: item.title ?? "Unknown",
      year: item.year,
      season: item.season,
      mediaInfo: item,
      sites: sites
    )
  }

  func searchResourcesTargetUsingDefaultSites(
    for item: MediaInfo,
    source: MediaActionSource? = nil
  ) async -> ResourceSearchRequest? {
    guard source?.isCurrent ?? true, apiService.accessPolicy.canSearchResources else { return nil }
    let snapshot = apiService.sessionSnapshot()
    let sites = await SystemViewModel.normalizedDefaultSearchSitesString(apiService: apiService)
    guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
      source?.isCurrent ?? true
    else { return nil }
    return searchResourcesTarget(for: item, sites: sites)
  }

  /// 有媒体身份时按精确字幕搜索。季号只沿用条目上已经存在的值，0 保留，缺失不补当前季。
  func subtitleSearchRequest(for item: MediaInfo, sites: String?) -> SubtitleSearchRequest? {
    guard SubtitleSearchRequest.supportsSubtitleSearch(item), let identity = item.identity else {
      return nil
    }
    let season = MediaIdentifier.validSeason(item.season)
    return SubtitleSearchRequest(
      kind: .media(
        source: identity.source,
        mediaId: identity.mediaId,
        type: item.type,
        season: season,
        episode: nil
      ),
      sites: sites,
      displayTitle: item.title,
      mediaInfo: item
    )
  }

  /// 快捷入口共用：外部身份查询与可选 TMDB 识别共用同一段识别进度，并在读取默认站点前结束，
  /// 避免拿到现成编号后仍把站点接口耗时显示成「正在识别媒体信息」。
  func subtitleSearchRequestUsingDefaultSites(
    for item: MediaInfo, recognizeIfNeeded: Bool = false,
    resolveIdentity: (@MainActor () async -> MediaInfo?)? = nil,
    source: MediaActionSource? = nil,
    attempt: MediaActionAttempt? = nil
  ) async -> SubtitleSearchRequest? {
    guard apiService.accessPolicy.canSearchResources, SubtitleSearchRequest.supportsSubtitleSearch(item),
      isActionActive(source: source, attempt: attempt)
    else { return nil }
    let snapshot = apiService.sessionSnapshot()
    var resolvedItem = item
    var target = item
    if let resolveIdentity {
      let ownedAttempt = attempt == nil ? beginRecognition(source: source) : nil
      let activeAttempt = attempt ?? ownedAttempt
      defer {
        if let ownedAttempt { endRecognition(ownedAttempt) }
      }
      guard isActionActive(source: source, attempt: activeAttempt) else { return nil }
      if let resolved = await resolveIdentity() {
        resolvedItem = resolved
        target = resolved
      }
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
        isActionActive(source: source, attempt: activeAttempt)
      else { return nil }
      guard SubtitleSearchRequest.supportsSubtitleSearch(resolvedItem) else { return nil }
      if recognizeIfNeeded, resolvedItem.identity == nil,
        let recognized = await getTMDBJumpTarget(
          for: resolvedItem, notifyWhenUnrecognized: false, useSharedMapping: false,
          source: source, attempt: activeAttempt)
      {
        target = recognized
      }
    } else if recognizeIfNeeded, item.identity == nil,
      let recognized = await getTMDBJumpTarget(
        for: item, notifyWhenUnrecognized: false, useSharedMapping: false,
        source: source, attempt: attempt)
    {
      target = recognized
    }
    guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
      isActionActive(source: source, attempt: attempt)
    else { return nil }
    let sites = await SystemViewModel.normalizedDefaultSubtitleSearchSitesString(apiService: apiService)
    guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
      isActionActive(source: source, attempt: attempt)
    else { return nil }
    return subtitleSearchRequest(for: target, sites: sites)
      ?? Self.titleSubtitleSearchRequest(keyword: resolvedItem.title ?? "", sites: sites)
  }

  /// 媒体服务器条目（「最近添加」「继续观看」）搜索前识别：
  /// 外部身份查询与 TMDB 识别共用同一段识别进度，返回前立刻结束；
  /// 这样后续读取默认站点时不再把站点接口耗时显示成「正在识别媒体信息」。
  func recognizeMediaServerTarget(
    for item: MediaInfo,
    resolveIdentity: (@MainActor () async -> MediaInfo?)? = nil,
    notifyWhenUnrecognized: Bool = false,
    useSharedMapping: Bool = false,
    source: MediaActionSource? = nil,
    sessionSnapshot: APIServiceSessionSnapshot? = nil
  ) async -> (info: MediaInfo, target: MediaInfo?) {
    guard isActionActive(source: source) else { return (item, nil) }
    let snapshot = sessionSnapshot ?? apiService.sessionSnapshot()
    var resolvedInfo = item
    if let resolveIdentity {
      let attempt = beginRecognition(source: source)
      defer { endRecognition(attempt) }
      guard isActionActive(source: source, attempt: attempt) else { return (resolvedInfo, nil) }
      if let resolved = await resolveIdentity() {
        resolvedInfo = resolved
      }
      // 期间换了账号或离开了原页面就终止整个操作：不能拿旧动作继续向后端发识别请求。
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
        isActionActive(source: source, attempt: attempt)
      else {
        return (resolvedInfo, nil)
      }
      let target = await getTMDBJumpTarget(
        for: resolvedInfo,
        notifyWhenUnrecognized: notifyWhenUnrecognized,
        useSharedMapping: useSharedMapping,
        source: source,
        attempt: attempt
      )
      return (resolvedInfo, target)
    }
    guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
      isActionActive(source: source)
    else {
      return (resolvedInfo, nil)
    }
    let target = await getTMDBJumpTarget(
      for: resolvedInfo,
      notifyWhenUnrecognized: notifyWhenUnrecognized,
      useSharedMapping: useSharedMapping,
      source: source
    )
    return (resolvedInfo, target)
  }

  static func titleSubtitleSearchRequest(keyword: String, sites: String?) -> SubtitleSearchRequest? {
    let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !keyword.isEmpty else { return nil }
    return SubtitleSearchRequest(
      kind: .title(keyword: keyword),
      sites: sites,
      displayTitle: keyword,
      mediaInfo: nil
    )
  }

  /// 解析出可用于跳转/搜索的 TMDB 目标。
  ///
  /// - Parameter notifyWhenUnrecognized: 真正无匹配时是否弹「未识别到此媒体的TMDB信息」，识别请求失败时是否提示失败。
  ///   默认 `true`，适用于「TMDB详情页」这类**以 TMDB 为目标**的动作 —— 找不到或查不了都该告诉用户。
  ///   取 `false` 适用于「搜索资源」这类**识别失败可自愈**的调用方：拿不到 ID 会退回按标题
  ///   搜索，避免识别提示与结果跳转同时发生。
  /// - Parameter useSharedMapping: 是否先用非 TMDB 来源到 TMDB 的映射关系（共享映射、按需查找）。
  ///   「搜索资源」这类不依赖 TMDB 目标的入口传 `false`，避免为辅助查询多等。
  /// - Parameter mappingMedia: 查询映射时使用的条目。完整详情只返回整剧时传卡片，保留卡片明确的季；
  ///   名称识别仍用 `item` 的片名和年份。
  /// - Parameter routeSourceSeason: 条目从完整详情拿到 TMDB 编号、但完整详情丢了卡片季时，
  ///   用它保留来源季；只影响来源信息，不替用户猜 TMDB 季。
  func getTMDBJumpTarget(
    for item: MediaInfo,
    targetTmdbId: Int? = nil,
    notifyWhenUnrecognized: Bool = true,
    useSharedMapping: Bool = true,
    mappingMedia: MediaInfo? = nil,
    routeSourceSeason: Int? = nil,
    source: MediaActionSource? = nil,
    attempt: MediaActionAttempt? = nil
  ) async -> MediaInfo? {
    let snapshot = apiService.sessionSnapshot()
    let validTargetTmdbId = MediaIdentifier.validNumericIdentifier(targetTmdbId)
    let validItemTmdbId = MediaIdentifier.validNumericIdentifier(item.tmdb_id)
    // 条目自带的合法 tmdb_id 是后端已确认过的身份，优先于预载名称识别给出的裸编号。
    // 只有条目本身没有编号时才使用 targetTmdbId。
    var tmdbIdToUse: Int?
    var usesItemTmdbId = false
    if let validItemTmdbId {
      tmdbIdToUse = validItemTmdbId
      usesItemTmdbId = true
    } else if let validTargetTmdbId {
      tmdbIdToUse = validTargetTmdbId
    }

    var ownedAttempt: MediaActionAttempt?
    defer {
      if let ownedAttempt { endRecognition(ownedAttempt) }
    }
    var actionAttempt = attempt

    guard isActionActive(source: source, attempt: actionAttempt) else { return nil }

    if tmdbIdToUse == nil {
      let title = item.title?.trimmingCharacters(in: .whitespaces) ?? ""
      // 只有真正需要发映射或名称识别请求时才激活识别进度，避免同步快速路径触发状态抖动。
      guard useSharedMapping || !title.isEmpty else { return nil }
      if actionAttempt == nil {
        let created = beginRecognition(source: source)
        ownedAttempt = created
        actionAttempt = created
      }
      guard isActionActive(source: source, attempt: actionAttempt) else { return nil }

      // 先用映射关系；映射没有结果（含查找失败）时，照旧按名称识别。
      if useSharedMapping {
        do {
          let mappingItem = mappingMedia ?? item
          if let target = try await Self.mappedTMDBTarget(
            for: mappingItem, apiService: apiService)
          {
            guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
              isActionActive(source: source, attempt: actionAttempt)
            else { return nil }
            return target.target
          }
        } catch {
          return nil
        }
        guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
          isActionActive(source: source, attempt: actionAttempt)
        else { return nil }
      }

      // 无标题且映射未命中，不属于"媒体不存在"，直接返回不弹提示。
      guard !title.isEmpty else { return nil }
      do {
        tmdbIdToUse = try await apiService.cachedRecognizedTmdbId(
          title: title,
          year: item.year,
          type: item.type,
          originalTitle: item.original_title,
          season: (mappingMedia ?? item).season,
          origin: MediaRecognitionOrigin(media: item)
        )
      } catch is CancellationError {
        return nil
      } catch {
        // 网络/后端/解码失败不是"媒体不存在"：不弹「未识别」，改为提示识别失败，用户可以再按一次重试。
        Logger.error("TMDB 识别失败: \(error)")
        if notifyWhenUnrecognized, apiService.isSessionUnchanged(from: snapshot),
          !Task.isCancelled, isActionActive(source: source, attempt: actionAttempt)
        {
          tmdbRecognitionFailureCount &+= 1
        }
        return nil
      }
    }

    guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled,
      isActionActive(source: source, attempt: actionAttempt)
    else { return nil }

    guard let tmdbId = tmdbIdToUse else {
      // 识别确实无匹配。「搜索资源」这类调用方会自愈为标题搜索，不弹提示以免拦住跳转。
      // 旧动作在离页或切换 Tab 后才返回时，不能再把弹窗补到新页面上。
      if notifyWhenUnrecognized, isActionActive(source: source, attempt: actionAttempt) {
        showTMDBNotFoundAlert = true
      }
      return nil
    }

    // 条目本身没有 TMDB 编号时，编号来自识别：目标带上类型和选季提示，与预载结果一致。
    if validItemTmdbId == nil,
      let recognized = Self.recognizedTMDBTarget(
        for: item, tmdbId: tmdbId,
        // 完整详情只描述整剧时沿用卡片的季作为选季提示（与预载的名称识别一致）；不挂来源条目。
        season: .some((mappingMedia ?? item).season))
    {
      return recognized.target
    }
    var target = Self.tmdbJumpTarget(for: item, tmdbId: tmdbId)
    if usesItemTmdbId {
      target.tmdbRouteOrigin = Self.routeOrigin(
        for: item, tmdbId: tmdbId, sourceSeason: routeSourceSeason)
    } else {
      // 编号来自名称识别（没有来源身份的条目，例如媒体库卡片）：详情页按年份核对。
      target.nameRecognitionCheck = NameRecognitionCheck(
        origin: MediaRecognitionOrigin(media: item), originYear: item.year,
        originSeason: MediaTitleMatching.sourceSeason(
          title: item.title, season: item.season, isTV: MediaTitleMatching.mediaKind(target.type) == "tv",
          year: item.year),
        tmdbID: tmdbId, tmdbType: target.type)
    }
    return target
  }

  /// 映射关系给出的 TMDB 目标：先查共享映射；没有时，后端能转换的来源再按需查找。
  /// 返回 nil 表示映射这条路没有结果，调用方改用名称识别。默认只抛出取消；
  /// `propagatesFailure` 为 true 时，共享映射和按需查找都失败会把错误抛给调用方，用来区分
  /// 「确认没有映射」和「这次查询失败」。默认 false，保持原有「失败也当没有结果」的调用方行为。
  static func mappedTMDBTarget(
    for item: MediaInfo,
    apiService: APIService,
    expectedSession: APIServiceSessionSnapshot? = nil,
    propagatesFailure: Bool = false
  ) async throws -> TMDBTargetResolution? {
    // 默认入口把点击时的快照传进来：确认任务排队到凭据刷新之后才真正执行时，
    // 不要在子任务里重新取新会话后发出旧动作的请求。
    if let expectedSession,
      !apiService.isSessionUnchanged(from: expectedSession)
    {
      return nil
    }
    let snapshot = expectedSession ?? apiService.sessionSnapshot()
    var queryFailure: Error?
    do {
      if let target = try await sharedTMDBTarget(for: item, apiService: apiService) {
        return target
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      queryFailure = error
      Logger.error("TMDB 共享映射查询失败: \(error)")
    }
    try apiService.validateSessionSnapshot(snapshot)
    guard canMatchTMDB(for: item, apiService: apiService) else {
      if propagatesFailure, let failure = queryFailure { throw failure }
      return nil
    }
    let matched: TMDBTargetResolution?
    do {
      matched = try await matchTMDBTarget(for: item, apiService: apiService)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try apiService.validateSessionSnapshot(snapshot)
      if propagatesFailure {
        Logger.error("TMDB 按需查找失败: \(error)")
        throw error
      }
      Logger.error("TMDB 按需查找失败，改用名称识别: \(error)")
      return nil
    }
    // 共享映射失败、按需查找也没有结果：这次不能断定「没有映射」，让调用方重试。
    if matched == nil, propagatesFailure, let failure = queryFailure { throw failure }
    return matched
  }

  /// 条目能否请后端按需查找；不能时直接按名称识别。
  static func canMatchTMDB(for item: MediaInfo, apiService: APIService) -> Bool {
    guard let request = mappingRequest(for: item) else { return false }
    return apiService.canRequestMediaMappingMatch(
      identity: request.identity, type: request.mediaType, season: request.season)
  }

  /// 来源在后端有内置的 TMDB 转换（豆瓣、Bangumi、AniList）；预载只对这些来源做名称识别。
  static func hasBuiltInTMDBConversion(for item: MediaInfo) -> Bool {
    guard let source = MediaIdentifier.normalizeSource(item.identity?.source) else { return false }
    return APIService.tmdbConvertibleSources.contains(source)
  }

  /// 预载名称识别的结果，与映射结果一样记下原来源身份：电影订阅按精确记录查询和取消，
  /// 分季卡片的季号作为目标页选季提示（目标页没有这一季时按默认季显示）。
  /// `season` 缺省时用条目自己的季号。
  static func recognizedTMDBTarget(
    for item: MediaInfo,
    tmdbId: Int,
    season: Int?? = nil
  ) -> TMDBTargetResolution? {
    guard let request = mappingRequest(for: item) else { return nil }
    let isTV = request.mediaType == "tv"
    let seasonHint =
      isTV ? MediaIdentifier.validSeason(season ?? item.season) : nil
    var target = tmdbJumpTarget(
      for: item, tmdbId: tmdbId, type: isTV ? "电视剧" : "电影", season: .some(seasonHint))
    target.tmdbSeasonHint = seasonHint
    // 编号只凭片名猜出：详情页加载完按年份核对，明显不是同一部的记进反向缓存。
    target.nameRecognitionCheck = NameRecognitionCheck(
      origin: MediaRecognitionOrigin(media: item), originYear: item.year,
      originSeason: isTV
        ? MediaTitleMatching.sourceSeason(
          title: item.title, season: season ?? item.season, isTV: true, year: item.year) : nil,
      tmdbID: tmdbId, tmdbType: request.mediaType)
    return TMDBTargetResolution(origin: request.identity, target: target, isNameRecognized: true)
  }

  /// 共享映射的完整 TMDB 目标；返回 nil 表示没有可用关系。
  static func sharedTMDBTarget(
    for item: MediaInfo,
    apiService: APIService
  ) async throws -> TMDBTargetResolution? {
    guard let request = mappingRequest(for: item),
      let mapping = try await apiService.fetchMediaMapping(
        identity: request.identity, type: request.mediaType, season: request.season)
    else {
      return nil
    }
    return mappingTMDBTarget(for: item, mapping: mapping, request: request)
  }

  /// 按需查找的完整 TMDB 目标；返回 nil 表示后端查找后没有关系。
  private static func matchTMDBTarget(
    for item: MediaInfo,
    apiService: APIService
  ) async throws -> TMDBTargetResolution? {
    guard let request = mappingRequest(for: item),
      let mapping = try await apiService.fetchMediaMappingMatch(
        identity: request.identity, type: request.mediaType, season: request.season)
    else {
      return nil
    }
    return mappingTMDBTarget(for: item, mapping: mapping, request: request)
  }

  private struct MappingRequest {
    let identity: MediaIdentity
    /// 已归一化的 movie / tv，直接用于映射接口，避免带空白/中文别名被 API 归一化丢掉。
    let mediaType: String
    /// 请求时带的来源季号；映射回显它时，给出的 TMDB 季才能拿来给分季卡片选季。
    let season: Int?
  }

  private static func mappingRequest(for item: MediaInfo) -> MappingRequest? {
    guard let identity = item.identity,
      let source = MediaIdentifier.normalizeSource(identity.source),
      source != "themoviedb",
      let mediaId = MediaIdentifier.normalizedString(identity.mediaId),
      let mediaType = MediaIdentifier.normalizedTMDBType(item.type)
    else {
      return nil
    }
    // 负季号是脏数据，按缺失处理，不拿它去查询或回显。
    let season = mediaType == "tv" ? MediaIdentifier.validSeason(item.season) : nil
    return MappingRequest(
      identity: MediaIdentity(source: source, mediaId: mediaId),
      mediaType: mediaType,
      season: season)
  }

  private static func mappingTMDBTarget(
    for item: MediaInfo,
    mapping: MediaMapping,
    request: MappingRequest
  ) -> TMDBTargetResolution? {
    // 只接受与请求身份回显一致、且 TMDB 类型合法的映射，防止把别人的关系当成当前条目的目标。
    // 回显了另一季是别的季的关系，整条不用；回显季号为空是整剧关系（上游同样接受），
    // TMDB 编号可用，但没确认来源季对应 TMDB 哪一季，不带选季提示。
    guard
      MediaMapping.acceptsEcho(
        mapping,
        source: request.identity.source,
        mediaID: request.identity.mediaId,
        mediaType: request.mediaType,
        requestedSeason: request.season)
    else {
      return nil
    }

    let targetType = mapping.tmdb_type == "movie" ? "电影" : "电视剧"
    // 卡片没写季、回包给了具体来源季：这是后端对这个来源条目明确给出的分季关系，按回包算。
    let confirmsSourceSeason = MediaMapping.confirmsSourceSeason(
      mapping, requestedSeason: request.season)
    // 只有剧集映射才有 TMDB 季，负季号按缺失处理（见 `confirmedTMDBSeason`）。
    let targetSeason = confirmsSourceSeason ? mapping.confirmedTMDBSeason : nil
    var target = tmdbJumpTarget(
      for: item, tmdbId: mapping.tmdb_id, type: targetType, season: .some(targetSeason))
    target.tmdbSeasonHint = targetSeason
    // 只有豆瓣 / Bangumi / AniList 的映射才带来源；插件等其他来源走映射时不挂。
    if APIService.tmdbConvertibleSources.contains(request.identity.source) {
      target.tmdbRouteOrigin = TMDBRouteOrigin(
        source: request.identity.source,
        mediaID: request.identity.mediaId,
        sourceType: mapping.type,
        tmdbID: mapping.tmdb_id,
        tmdbType: mapping.tmdb_type,
        tmdbSeason: targetSeason,
        sourceSeason: MediaIdentifier.validSeason(request.season ?? mapping.season)
      )
    }
    return TMDBTargetResolution(origin: request.identity, target: target)
  }

  /// 预载目标能否直接入栈：后端映射（含插件映射，按 `isNameRecognized` 判断，不看来源信息）
  /// 直接复用；名称识别的目标只有在条目自身也没有合法 `tmdb_id` 时才能复用。
  nonisolated static func canReusePreloadedTarget(
    isBackendConfirmed: Bool, confirmedMedia: MediaInfo
  ) -> Bool {
    isBackendConfirmed || MediaIdentifier.validNumericIdentifier(confirmedMedia.tmdb_id) == nil
  }

  /// 查询映射时用哪一份条目：完整详情只返回整剧时保留卡片明确带的季；
  /// 片名、年份等识别信息仍由调用方使用完整详情。
  nonisolated static func mappingMedia(for detail: MediaInfo, card: MediaInfo) -> MediaInfo {
    keepsCardSeason(detail: detail, card: card) ? card : detail
  }

  /// 完整详情丢了卡片季时，来源信息应使用的季；只用于目标来源，不影响 TMDB 选季。
  nonisolated static func routeSourceSeason(for detail: MediaInfo, card: MediaInfo) -> Int? {
    guard keepsCardSeason(detail: detail, card: card) else { return nil }
    return MediaIdentifier.validSeason(card.season)
  }

  /// 完整详情只描述整剧、卡片带明确季，且两者是同一来源条目、同一类型。
  /// 详情带的负季号是脏数据，按缺失处理，不能因此挡住卡片里的有效季。
  /// 类型先归一：详情回包常用「电视剧」，卡片可能用「tv / 剧集」，不能因此丢掉卡片季。
  private nonisolated static func keepsCardSeason(detail: MediaInfo, card: MediaInfo) -> Bool {
    let detailSeason = MediaIdentifier.validSeason(detail.season)
    let cardSeason = MediaIdentifier.validSeason(card.season)
    guard detailSeason == nil, cardSeason != nil,
      detail.identity == card.identity,
      let detailType = normalizedTMDBType(detail.type),
      let cardType = normalizedTMDBType(card.type)
    else { return false }
    return detailType == cardType
  }

  /// 条目自带合法 TMDB 编号时，给导航目标挂上来源身份。
  /// 只在来源是豆瓣 / Bangumi / AniList 时生效；插件等其他来源不挂。
  static func routeOrigin(
    for item: MediaInfo, tmdbId: Int, sourceSeason: Int? = nil
  ) -> TMDBRouteOrigin? {
    guard let identity = item.identity,
      let source = MediaIdentifier.normalizeSource(identity.source),
      APIService.tmdbConvertibleSources.contains(source),
      let mediaID = MediaIdentifier.truthySourceIdentifier(identity.mediaId),
      let sourceType = MediaIdentifier.normalizedString(item.type),
      let tmdbType = normalizedTMDBType(item.type)
    else { return nil }
    // 负季号是脏数据，按缺失处理；电影没有来源季。
    let resolvedSourceSeason: Int? =
      tmdbType == "tv"
      ? MediaIdentifier.validSeason(sourceSeason ?? item.season)
      : nil
    return TMDBRouteOrigin(
      source: source,
      mediaID: mediaID,
      sourceType: sourceType,
      tmdbID: tmdbId,
      tmdbType: tmdbType,
      tmdbSeason: nil,
      sourceSeason: resolvedSourceSeason,
      needsSeasonConfirmation: source == "douban" && tmdbType == "tv"
        && (resolvedSourceSeason ?? 0) >= 2
    )
  }

  /// 卡片/条目类型归一成 TMDB 接口使用的 movie / tv；实现由 `MediaIdentifier` 共用。
  private nonisolated static func normalizedTMDBType(_ type: String?) -> String? {
    MediaIdentifier.normalizedTMDBType(type)
  }

  static func tmdbJumpTarget(
    for item: MediaInfo,
    tmdbId: Int,
    type: String? = nil,
    season: Int?? = nil
  ) -> MediaInfo {
    let resolvedSeason: Int?
    switch season {
    case .some(let value):
      resolvedSeason = value
    case .none:
      // 默认沿用季号只对 TMDB 主身份成立：其它来源的季号是来源季，
      // 换成 TMDB 身份后不能直接当 TMDB 季用（未经映射确认的跨来源目标不带季号）。
      resolvedSeason = item.identity?.source == "themoviedb" ? item.season : nil
    }
    return MediaInfo(
      tmdb_id: tmdbId,
      douban_id: nil,
      bangumi_id: nil,
      imdb_id: nil,
      tvdb_id: nil,
      source: "tmdb",
      mediaid_prefix: nil,
      media_id: nil,
      title: item.title,
      original_title: item.original_title,
      original_name: item.original_name,
      names: item.names,
      type: type ?? item.type,
      year: item.year,
      season: resolvedSeason,
      // 必须将图像路径设为 nil。
      // 此处创建的 MediaInfo 是一个用于导航的“部分对象”。
      // 如果保留旧的 poster/backdrop 路径，新页面在加载完成前会短暂显示旧页面的图像，导致闪烁。
      // 将其设为 nil 可确保新页面在获取到自己的完整详情前不显示任何背景。
      // 加载动画需要复用源海报时，由导航 entry 单独携带。
      // 禁止为复用加载海报而修改这里的 nil，否则会重新引入旧图闪烁。
      poster_path: nil,
      backdrop_path: nil,
      overview: item.overview,
      vote_average: item.vote_average,
      popularity: item.popularity,
      season_info: nil,  // 该信息将在 MediaDetailView 中获取
      collection_id: item.collection_id,
      directors: item.directors,
      actors: item.actors,
      episode_group: item.episode_group,
      runtime: item.runtime,
      release_date: item.release_date,
      original_language: item.original_language,
      production_countries: item.production_countries,
      genres: item.genres,
      category: item.category
    )
  }
}
