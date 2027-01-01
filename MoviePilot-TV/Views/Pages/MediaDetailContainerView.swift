import SwiftUI

nonisolated enum MediaDetailPresentationStyle: Hashable {
  case standard
  case direct

  var usesLoadingTransition: Bool { self == .standard }
}

/// 头部操作和指定目标的跳转按钮分别判断可用性。
nonisolated enum MediaDetailLoadingCover {
  enum ContentEntry { case loading, ready, unavailable }

  /// 分季选卡和「其他信息」会把焦点交给第二页，图标、无障碍提示和按下动作共用这个状态。
  static func contentEntry(
    headerLoading: Bool, contentPageLoading: Bool, allowsRequests: Bool, failed: Bool
  ) -> ContentEntry {
    if failed { return .unavailable }
    if headerLoading || contentPageLoading { return .loading }
    return allowsRequests ? .ready : .unavailable
  }

  static func waitsForHeader(
    contentPageLoading: Bool, hasAppliedDetail: Bool, awaitingTarget: Bool, failed: Bool
  ) -> Bool {
    awaitingTarget || failed || (contentPageLoading && !hasAppliedDetail)
  }

  static func isReady(
    fullDetailLoaded: Bool,
    usesLoadingTransition: Bool,
    wasPreloaded: Bool,
    detailReady: Bool,
    contentReady: Bool
  ) -> Bool {
    guard fullDetailLoaded else { return false }
    if !usesLoadingTransition { return contentReady }
    return wasPreloaded || (detailReady && contentReady)
  }
}

/// 媒体详情的容器视图。
/// 入口采用渐进渲染：立即渲染 MediaDetailView（完整详情未到先用卡片媒体），
/// 标题原地显示、固定按钮胶囊在但文案透明不可按、可变槽位就地占位；就绪后仅可变内容淡入，
/// 标题的位置变化只来自真实文本撑高。
/// 不再用整块交叉淡入的遮罩盖住文字。
struct MediaDetailContainerView: View {
  let media: MediaInfo
  let routeID: UUID
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let presentationStyle: MediaDetailPresentationStyle
  let allowsRequests: Bool
  /// 默认详情入口正在确认 TMDB 目标：只显示来源海报和骨架，页面级请求等目标落定再启动。
  let isAwaitingDetailTarget: Bool
  /// 这一页替换掉的来源条目（只在页面创建时起作用）。
  let replacedSource: MediaInfo?
  let onInitialContentReady: () -> Void
  let onEntryFocusReady: () -> Void

  /// 预加载任务：在 init 中立即获取/创建，确保首帧就有数据
  /// 非 Optional，消除 if let 条件分支导致的视图结构变化
  @State private var preloadTask: MediaPreloadTask

  init(
    media: MediaInfo,
    preloadTask: MediaPreloadTask,
    routeID: UUID,
    imageLifecycle: PageImageLifecycle,
    presentationStyle: MediaDetailPresentationStyle = .standard,
    allowsRequests: Bool = true,
    isAwaitingDetailTarget: Bool = false,
    replacedSource: MediaInfo? = nil,
    onInitialContentReady: @escaping () -> Void = {},
    onEntryFocusReady: @escaping () -> Void = {}
  ) {
    self.media = media
    self.routeID = routeID
    self.imageLifecycle = imageLifecycle
    self.presentationStyle = presentationStyle
    self.allowsRequests = allowsRequests
    self.isAwaitingDetailTarget = isAwaitingDetailTarget
    self.replacedSource = replacedSource
    self.onInitialContentReady = onInitialContentReady
    self.onEntryFocusReady = onEntryFocusReady
    // task 由导航 entry 在 Push 时取得；转场重求值不能创建无 owner task。
    preloadTask.cancelImageWarm()
    _preloadTask = State(wrappedValue: preloadTask)
  }

  @MainActor
  static func tmdbPreloadTarget(
    for sourceMedia: MediaInfo,
    fullDetail: MediaInfo?,
    recognizedTmdbId: Int?,
    jumpTarget: MediaInfo? = nil,
    isEnabled: Bool = SystemViewModel.shouldPreloadTMDBDetails
  ) -> MediaInfo? {
    guard isEnabled,
      MediaIdentifier.validNumericIdentifier(sourceMedia.tmdb_id) == nil,
      sourceMedia.canJumpToTMDB,
      let fullDetail
    else {
      return nil
    }

    if let jumpTarget { return jumpTarget }
    guard let tmdbId =
      MediaIdentifier.validNumericIdentifier(recognizedTmdbId)
      ?? MediaIdentifier.validNumericIdentifier(fullDetail.tmdb_id)
    else { return nil }
    return MediaActionHandler.tmdbJumpTarget(for: fullDetail, tmdbId: tmdbId)
  }

  var body: some View {
    MediaDetailContainerContent(
      media: media,
      preloadTask: preloadTask,
      routeID: routeID,
      imageLifecycle: imageLifecycle,
      presentationStyle: presentationStyle,
      allowsRequests: allowsRequests,
      isAwaitingDetailTarget: isAwaitingDetailTarget,
      replacedSource: replacedSource,
      onInitialContentReady: onInitialContentReady,
      onEntryFocusReady: onEntryFocusReady
    )
  }
}

/// 内部辅助视图：通过 @ObservedObject 监听 MediaPreloadTask 的 @Published 属性变化，驱动 UI 刷新
private struct MediaDetailContainerContent: View {
  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  let media: MediaInfo
  @ObservedObject var preloadTask: MediaPreloadTask
  let routeID: UUID
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let presentationStyle: MediaDetailPresentationStyle
  let allowsRequests: Bool
  let isAwaitingDetailTarget: Bool
  let replacedSource: MediaInfo?
  let onInitialContentReady: () -> Void
  let onEntryFocusReady: () -> Void

  /// 第二页首行内容是否已就绪（由 MediaDetailView 回写）
  @State private var isContentReady = false
  /// 记录首次出现时数据是否已预加载完毕（在 init 中设置，确保第一帧就生效）
  @State private var wasPreloaded: Bool

  init(
    media: MediaInfo,
    preloadTask: MediaPreloadTask,
    routeID: UUID,
    imageLifecycle: PageImageLifecycle,
    presentationStyle: MediaDetailPresentationStyle,
    allowsRequests: Bool,
    isAwaitingDetailTarget: Bool,
    replacedSource: MediaInfo?,
    onInitialContentReady: @escaping () -> Void,
    onEntryFocusReady: @escaping () -> Void
  ) {
    self.media = media
    self.preloadTask = preloadTask
    self.routeID = routeID
    self.imageLifecycle = imageLifecycle
    self.presentationStyle = presentationStyle
    self.allowsRequests = allowsRequests
    self.isAwaitingDetailTarget = isAwaitingDetailTarget
    self.replacedSource = replacedSource
    self.onInitialContentReady = onInitialContentReady
    self.onEntryFocusReady = onEntryFocusReady
    _isContentReady = State(
      initialValue: presentationStyle == .direct && preloadTask.fullDetail != nil
    )
    // 在 init 中判断，确保第一帧 isReady 就正确。
    // 确认期间详情页先用来源卡片信息初始化；来源预载已就绪也必须等目标落定、完整详情应用后再揭示，
    // 否则会在加载封面撤掉的那一帧先露出卡片版内容。
    _wasPreloaded = State(
      initialValue: isAwaitingDetailTarget ? false : preloadTask.isDetailReady)
  }

  /// 预载命中时首帧就可揭示头部。下移由已经挂载的行接焦点。
  private var isReady: Bool {
    // 默认入口还在确认 TMDB 目标：保持来源海报和骨架，目标落定前不揭示任何一版详情。
    guard !isAwaitingDetailTarget else { return false }
    return MediaDetailLoadingCover.isReady(
      fullDetailLoaded: preloadTask.fullDetail != nil,
      usesLoadingTransition: presentationStyle.usesLoadingTransition,
      wasPreloaded: wasPreloaded,
      detailReady: preloadTask.isDetailReady,
      contentReady: isContentReady
    )
  }

  private var loadingStatusMessage: String? {
    if !allowsRequests { return "正在验证登录状态…" }
    // 确认期间的来源详情失败不代表目标失败，不能在加载画面上报错或提示重试。
    if isAwaitingDetailTarget { return nil }
    if preloadTask.isDetailFailed {
      guard let reason = preloadTask.detailFailureReason else { return "无法加载详情，请返回后重试" }
      return "无法加载详情（\(reason)），请返回后重试" }
    return preloadTask.detailRetryNumber.map { "正在重试（第 \($0) 次）…" }
  }

  private var tmdbPreloadTarget: MediaInfo? {
    // 确认期间不预载来源页的辅助目标：目标落定后由目标页自己决定。
    guard !isAwaitingDetailTarget else { return nil }
    return MediaDetailContainerView.tmdbPreloadTarget(
      for: media,
      fullDetail: preloadTask.fullDetail,
      recognizedTmdbId: preloadTask.tmdbId,
      jumpTarget: preloadTask.tmdbTarget
    )
  }

  private var detailForTMDBMatch: MediaInfo? {
    guard allowsRequests, !isAwaitingDetailTarget,
      navigationCoordinator.isStackInteractive,
      navigationCoordinator.topEntryID == routeID, preloadTask.isTmdbRecognitionFinished
    else { return nil }
    return preloadTask.fullDetail
  }

  var body: some View {
    // 渐进渲染：完整详情未到先用卡片媒体，真实内容首帧即可显示稳定部分，
    // 不存在「已显示→闪成占位→闪回」的整块遮罩。
    // 确认期间固定用来源卡片信息，避免来源完整详情先应用、随后又被目标替换。
    let visibleMedia: MediaInfo =
      isAwaitingDetailTarget ? media : (preloadTask.fullDetail ?? media)
    MediaDetailView(
      apiService: apiService,
      detail: visibleMedia,
      routeMedia: media,
      libraryItemHint: media.libraryItemHint,
      libraryJumpSnapshot: media.libraryJumpSnapshot,
      tmdbRouteOrigin: media.tmdbRouteOrigin,
      initialEpisodeSeason: MediaDetailEpisodeSeasons.initialSeason(
        for: visibleMedia, routeMedia: media),
      preloadTask: preloadTask,
      isContentReady: $isContentReady,
      routeID: routeID,
      pageMediaID: media.id,
      imageLifecycle: imageLifecycle,
      presentationStyle: presentationStyle,
      allowsRequests: allowsRequests,
      allowsPageRequests: !isAwaitingDetailTarget,
      isAwaitingDetailTarget: isAwaitingDetailTarget,
      replacedSource: replacedSource,
      isEntryLoading: !isReady,
      entryStatusMessage: loadingStatusMessage,
      onEntryFocusReady: onEntryFocusReady
    )
    .onAppear { reportInitialContentReady() }
    .onChange(of: preloadTask.fullDetail) { _, _ in reportInitialContentReady() }
    .task(id: detailForTMDBMatch?.id) { [detail = detailForTMDBMatch] in
      guard let detail else { return }
      await preloadTask.matchTMDBForOpenedDetail(detail)
    }
    .task(id: tmdbPreloadTarget?.id) {
      guard allowsRequests, let target = tmdbPreloadTarget else { return }
      apiService.mediaPreloader.preloadAuxiliary(
        for: target,
        owner: routeID
      )
    }
  }

  private func reportInitialContentReady() {
    if preloadTask.fullDetail != nil {
      onInitialContentReady()
    }
  }
}
