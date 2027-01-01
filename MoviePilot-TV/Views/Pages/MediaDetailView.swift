import SwiftUI

struct MediaDetailView: View {
  @StateObject private var viewModel: MediaDetailViewModel
  @State private var subscriptionHandler: SubscriptionHandler
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var notificationManager: NotificationManager
  @ObservedObject private var apiService: APIService
  /// 预加载任务：订阅状态、TMDB 识别、分季信息的唯一数据源
  @ObservedObject var preloadTask: MediaPreloadTask
  /// 预期首行加载完毕后回写。已经展示的其他行可以先接焦点。
  @Binding var isContentReady: Bool
  let routeID: UUID
  /// 本页面实例创建时呈现的媒体身份。目标交接会重建详情子树：
  /// 来源页实例保留来源 id，新目标页实例保留目标 id，用它区分“被替换的旧页”和“交接后的新页”。
  let pageMediaID: MediaInfo.ID
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let presentationStyle: MediaDetailPresentationStyle
  let initialEpisodeSeason: Int?

  private var hasResolvedBackground: Bool {
    pageRequestsAllowed && (viewModel.hasAppliedFullDetail || viewModel.isBuiltFromFullDetail)
  }

  /// 首屏大图：完整详情已应用、不在等 TMDB 目标、且最终背景是 backdrop 时才画。
  /// 地址始终取当前已应用详情的 `backgroundUrl`：默认 TMDB 详情回退来源时自然用来源的大图。
  private var heroBackdropURL: URL? {
    guard hasResolvedBackground, !viewModel.isUsingPosterAsBackdrop else { return nil }
    return viewModel.backgroundUrl
  }

  private var finalPosterURLs: [URL] {
    let images = viewModel.detail.imageURLs(using: apiService)
    return MediaDetailPlaceholderImage.urls(primary: images.poster, fallback: images.posterFallback)
  }

  private var backgroundRequest: MediaDetailBackgroundRequest {
    MediaDetailBackgroundRequest(
      configuration: apiService.imageConfigurationIdentity,
      backdropURL: heroBackdropURL,
      posterURLs: finalPosterURLs,
      allowsRequests: pageRequestsAllowed,
      hasResolvedDetail: hasResolvedBackground,
      detailFailed: preloadTask.isDetailFailed
    )
  }

  let allowsRequests: Bool
  /// 页面级请求（详情应用、订阅刷新、豆瓣、来源推荐、站点筛选）是否允许。
  /// 默认详情入口确认 TMDB 目标期间为 false，目标落定后再启动，避免为将被替换的来源页白跑请求。
  let allowsPageRequests: Bool
  /// 默认详情入口正在确认 TMDB 目标。来源页的共享预载可能已经带回来源分季数据；
  /// 头部订阅按钮要保持加载态，目标页重新加载分季时不能出现「加载完又加载」。
  let isAwaitingDetailTarget: Bool
  private let isContainerLoading: Bool
  /// 播放、直接订阅等头部操作不必等第二页首行。
  private var isEntryLoading: Bool {
    MediaDetailLoadingCover.waitsForHeader(
      contentPageLoading: isContainerLoading, hasAppliedDetail: viewModel.hasAppliedFullDetail,
      awaitingTarget: isAwaitingDetailTarget, failed: preloadTask.isDetailFailed)
  }
  /// 无障碍值用：详情加载失败后 isEntryLoading 仍为 true（没拿到完整详情），但画面已显示失败，不能再读「加载中」。
  private var isEntryStillLoading: Bool { isEntryLoading && !preloadTask.isDetailFailed }

  private var contentEntry: MediaDetailLoadingCover.ContentEntry {
    // 「其他信息」进当前首行，分季订阅只能进分季行。没有行时等首轮结束再提示空态。
    let waiting = !isContentReady && (!shouldShowOtherInfo || firstVisibleRow.isEmpty)
    return MediaDetailLoadingCover.contentEntry(
      headerLoading: isEntryLoading, contentPageLoading: waiting,
      allowsRequests: allowsRequests, failed: preloadTask.isDetailFailed)
  }
  let entryStatusMessage: String?
  /// 详情页接到首焦点后回调：目标交接期间由它撤掉跨子树存活的焦点宿主。
  let onEntryFocusReady: () -> Void
  private var pageRequestsAllowed: Bool { allowsRequests && allowsPageRequests }
  private var libraryPageActive: Bool {
    pageRequestsAllowed && navigationCoordinator.isStackInteractive && navigationCoordinator.topEntryID == routeID
  }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.openURL) private var openURL
  @State private var showContentPage = false
  @State private var didShowLibraryCardNotice = false
  @State private var seasonRowHeight: CGFloat?
  @State private var requestsSeasonFocus = false
  #if TESTING
    var seasonFocusChangedForTesting: ((Bool) -> Void)?
  #endif
  /// 进入分季行后保留到回到 Hero，避免重试剧集组或迟到的查询撤掉焦点与季面板。
  @State private var keepsSeasonShelf = false
  /// 这一页替换了刚确认完目标的来源页：首帧照来源页摆跳转按钮（来源页有 TMDB 就摆，豆瓣和来源不摆），
  /// 出现后在一次动画里换成本页的，看起来是 TMDB 按钮原位换成豆瓣或来源、或者淡出。
  @State private var showsReplacedSourceButtons: Bool
  /// 被替换的来源页有没有 TMDB 按钮（和来源页的显示条件一致）。
  @State private var replacedSourceShowsTMDB: Bool
  /// 减弱动态效果时不画过渡这一帧，直接显示本页的按钮。
  private var keepsReplacedSourceButtons: Bool { showsReplacedSourceButtons && !reduceMotion }
  /// TMDB 跳转动作的同步防重入标记；预识别期间沿用原有 disabled 门禁。
  /// TMDB 按钮按下后的识别与跳转；离开页面时取消。
  @State private var tmdbJumpTask: Task<Void, Never>?
  @State private var hasRefreshedSubscriptionAfterFullDetail = false
  @State private var heroSeason: (child: FavoriteChild, mark: HeroSeasonMark)?
  @State private var heroSeasonRetry = 0
  @State private var didReleaseAfterPop = false

  // 订阅相关 UI 状态（弹窗开关，纯 UI 逻辑）
  @State private var sheetSubscribe: Subscribe?
  @State private var showUnsubscribeConfirm = false
  @State private var unsubscribeConfirmation: MediaDetailViewModel.UnsubscribeConfirmation?
  /// 当前打开的豆瓣短评/影评详情
  @State private var selectedDoubanDiscussion: DoubanDiscussionEntry?
  /// 「演员 / 职员」行选中的分类。默认演员；演员确认为空、退到职员后记成职员，
  /// 之后演员重新加载（如页面重新激活时重试空结果）也不会让这一行消失或被换掉。
  @State private var selectedCreditKind: MediaDetailCreditKind = .cast
  /// 豆瓣区块的焦点：条目 ID，或没有条目时的状态卡 `doubanStatusFocusID`。
  @FocusState private var focusedDiscussionId: String?
  @State private var discussionAnchorId: String?
  @State private var contentFocusRequest: DetailRowEntry?
  /// 第二页当前含焦点的行，取值与 `firstVisibleRow` 相同。
  @FocusState private var focusedContentRow: String?
  @FocusState private var focusedButton: DetailHeaderButton?
  @State private var singleSeasonAction: Task<Void, Never>?
  @State private var trailerSeason: Int?
  @State private var loadedTrailer: TrailerPlan?
  @State private var presentedTrailer: TrailerPlan?

  private var trailerPlan: TrailerPlan? {
    loadedTrailer?.matching(trailerRequest, using: apiService)
  }

  private var trailerRequest: TrailerRequest? {
    guard pageRequestsAllowed, !isEntryLoading, viewModel.hasCheckedTrailerLibrary,
      apiService.playbackAvailability.offers(mediaType: viewModel.detail.type) else { return nil }
    return TrailerRequest(
      media: viewModel.detail, season: trailerSeason,
      target: viewModel.inAppPlaybackTarget ?? viewModel.movieDiscSearchTarget)
  }
  @FocusState private var focusedAuxiliaryHeader: DetailHeaderAccessory?
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @State private var showsPlaybackOptions = false
  /// 是从蓝光原盘图标打开的。面板里的查找会让头部的「播放」出现或消失，关掉后要给焦点找位置。
  @State private var optionsFromDiscButton = false
  /// 等面板退场再起播，播放界面不能盖在还没关掉的面板上。
  @State private var afterPlaybackOptions: (() -> Void)?

  /// 音乐走独立订阅链，TV 不提供入口：既不能当电影直接订阅，也不能进分季流程（否则是死按钮）。
  private var canSubscribeMedia: Bool {
    apiService.accessPolicy.canSubscribe(to: viewModel.detail.subscriptionRequestType) && !viewModel.detail.isCollection
      && viewModel.detail.type != "音乐"
  }

  private var canSearchResources: Bool {
    apiService.accessPolicy.canSearchResources
  }

  private var canSearchSubtitles: Bool {
    canSearchResources && SubtitleSearchRequest.supportsSubtitleSearch(viewModel.detail)
      && viewModel.detail.identity != nil
  }

  private var canJumpToTMDB: Bool {
    viewModel.detail.canJumpToTMDB
  }

  private var shouldShowOtherInfo: Bool {
    Self.shouldShowOtherInfo(
      canSubscribeMedia: canSubscribeMedia,
      canSearchResources: canSearchResources
    )
  }

  /// 豆瓣短评/影评的入口条件：后端版本 >= v3.2.1、类型是电影或电视剧。
  /// 豆瓣条目由 ViewModel 在进入详情页后解析（详情自带 → IMDb 直查 → 名称识别），这里只看能否开始。
  /// 条件在请求前后都会重新求值，读不出版本时按「隐藏并不可发请求」处理。
  private var canLoadDoubanDiscussion: Bool {
    viewModel.canLoadDoubanDiscussion
  }

  /// 区块实际是否渲染：已解析到豆瓣条目、设置里没关掉，且至少一类处于加载中、失败或有内容。
  private var showsDoubanDiscussionSection: Bool {
    viewModel.hasDoubanComments && viewModel.isDoubanDiscussionSectionVisible
  }

  private var placesDoubanDiscussionBeforeCredits: Bool {
    DoubanDiscussionAvailability.normalizedMediaType(viewModel.detail.type) == "电视剧"
  }

  private static let doubanStatusFocusID = "douban-discussion-status"
  private static let doubanRowStartID = "douban-discussion-row-start"
  /// 豆瓣行「正在识别新一季」那颗转圈的直径，不高于同一行的 `.callout` 文字。
  private static let doubanResolveIndicatorSize: CGFloat = 24

  /// 「演员 / 职员」行实际展示的分类；两类都没有时为 nil，整行不渲染。
  private var creditKind: MediaDetailCreditKind? {
    let actors = viewModel.actorsPaginator
    return MediaDetailCreditKind.resolved(
      selected: selectedCreditKind,
      hasCast: !actors.items.isEmpty,
      hasCrew: !viewModel.uniqueDirectors.isEmpty,
      isCastSettled: !actors.isLoading && (actors.hasError || !actors.hasMore)
    )
  }

  private var settlingHeroButtons: Bool {
    presentationStyle == .standard && viewModel.settlingCardStatus && viewModel.displayedPlaybackTarget == nil
  }

  /// 首焦点跟随实际显示的按钮。片源核对只改变按下后的行为。
  private var showsHeaderPlay: Bool {
    viewModel.displayedPlaybackTarget != nil || viewModel.showsPlayButtonPlaceholder || settlingHeroButtons
  }

  private var preferredHeaderFocus: DetailHeaderButton {
    Self.headerFocus(
      showsPlay: showsHeaderPlay,
      canSubscribe: canSubscribeMedia, canSearch: canSearchResources)
  }

  static func headerFocus(showsPlay: Bool, canSubscribe: Bool, canSearch: Bool) -> DetailHeaderButton {
    if showsPlay { return .play }
    if canSubscribe { return .subscribe }
    return canSearch ? .search : .otherInfo
  }

  private var seasonPresentation: DetailSeasonPresentation {
    guard shouldShowSeasonSubscriptionSection, !isAwaitingDetailTarget, !requestsSeasonFocus,
      !keepsSeasonShelf, let seasons = preloadTask.seasonViewModel,
      seasons.mediaInfo.identity == viewModel.detail.identity
    else { return .shelf }
    return seasons.detailSeasonPresentation(
      episodeSeasons: viewModel.episodeSeasons,
      awaitingFullSeasonList: !preloadTask.isDetailFailed && viewModel.awaitingFullSeasonList)
  }

  /// 行内容与插入动画共用同一份可见性判断。
  private var showsSeasonRow: Bool { shouldShowSeasonSubscriptionSection && seasonPresentation == .shelf }
  private var showsEpisodesRow: Bool { episodeTMDBID != nil }
  private var showsDoubanDiscussionRow: Bool { showsDoubanDiscussionSection }
  private var showsCreditsRow: Bool { creditKind != nil }
  private var showsDoubanRecommendationsRow: Bool {
    viewModel.hasDoubanRecommendations
      && DetailMediaShelf.shows(viewModel.doubanRecommendPaginator)
  }
  private var showsSourceRecommendationsRow: Bool {
    viewModel.hasSourceRecommendations
      && DetailMediaShelf.shows(viewModel.sourceRecommendPaginator)
  }
  private var showsRecommendationsRow: Bool {
    DetailMediaShelf.shows(viewModel.recommendPaginator)
  }
  private var showsSimilarRow: Bool {
    DetailMediaShelf.shows(viewModel.similarPaginator)
  }

  /// 顺序与渲染一致。插入动画只看行的增删，焦点定位还要考虑分季行的实际布局。
  private var contentLayout: DetailContentLayout {
    var rows: [String] = []
    if showsSeasonRow { rows.append("season") }
    if showsEpisodesRow { rows.append("episodes") }
    if placesDoubanDiscussionBeforeCredits && showsDoubanDiscussionRow { rows.append("doubanDiscussion") }
    if showsCreditsRow { rows.append("credits") }
    if !placesDoubanDiscussionBeforeCredits && showsDoubanDiscussionRow { rows.append("doubanDiscussion") }
    if showsDoubanRecommendationsRow { rows.append("doubanRecommendations") }
    if showsSourceRecommendationsRow { rows.append("sourceRecommendations") }
    if showsRecommendationsRow { rows.append("recommendations") }
    if showsSimilarRow { rows.append("similar") }
    return DetailContentLayout(
      rows: rows, seasonHeight: seasonRowHeight, seasonUnavailable: seasonIsPlaceholder)
  }

  private var seasonIsPlaceholder: Bool {
    guard showsSeasonRow else { return true }
    if (requestsSeasonFocus || focusedContentRow == "season") && isSeasonInformationUnavailable { return false }
    return preloadTask.seasonViewModel?.seasonShelfHasFocusTarget(showsHeader: showContentPage) != true
  }

  private var firstVisibleRow: String {
    contentLayout.firstVisibleRow
  }

  private var episodeTMDBID: Int? {
    MediaDetailEpisodeSeasons.tmdbID(for: viewModel.detail)
  }

  private var seasonInfoCount: Int? {
    preloadTask.seasonViewModel?.seasonInfos.count
  }

  private var hasSeasonLoadError: Bool {
    preloadTask.seasonViewModel?.hasSeasonLoadError == true
  }

  private var isSeasonLoading: Bool {
    preloadTask.seasonViewModel?.isLoading == true
  }

  private var shouldShowSeasonSubscriptionSection: Bool {
    Self.shouldShowSeasonSubscriptionSection(canSubscribeMedia: canSubscribeMedia, detail: viewModel.detail)
  }

  private var isSeasonInformationUnavailable: Bool {
    Self.isSeasonInformationUnavailable(
      canSubscribeMedia: canSubscribeMedia,
      detail: viewModel.detail,
      isSeasonDataLoaded: preloadTask.isSeasonDataLoaded,
      seasonCount: seasonInfoCount,
      hasSeasonLoadError: hasSeasonLoadError,
      isSeasonLoading: isSeasonLoading
    )
  }

  private var isSubscribed: Bool {
    if let number = seasonPresentation.singleSeason?.season_number {
      return preloadTask.seasonViewModel?.isSeasonSubscribed(number) == true
    }
    return viewModel.isSubscribed
  }

  struct SubscriptionLabel: Equatable {
    let title: String
    let icon: String
    var loading = false
    var value = ""
  }

  /// 订阅类型、分季快照和剧集组并行加载，确定操作前始终显示同一个标签。
  private var subscriptionLabel: SubscriptionLabel {
    let detail = viewModel.detail
    let waiting = Self.headerSubscribeShowsLoadingIcon(
      isDirect: detail.canDirectlySubscribe,
      isEntryLoading: isEntryLoading,
      isAwaitingDetailTarget: isAwaitingDetailTarget,
      isDirectSubscriptionStatusPending: preloadTask.isDirectSubscriptionStatusPending || awaitsMovieLibrary,
      isSeasonLoading: isSeasonLoading,
      isSeasonDataLoaded: preloadTask.isSeasonDataLoaded,
      hasSeasonLoadError: hasSeasonLoadError,
      isDetailFailed: preloadTask.isDetailFailed
    )
    return Self.subscriptionLabel(
      detail: detail, presentation: seasonPresentation, seasons: preloadTask.seasonViewModel,
      simplifySingleSeason: apiService.accountData.bool(for: .simplifySingleSeason),
      subscribed: isSubscribed, resolving: waiting, unsubscribing: viewModel.isUnsubscribing,
      unavailable: isSeasonInformationUnavailable, contentEntryLoading: contentEntry == .loading,
      upgradesMovie: viewModel.offersMovieUpgrade)
  }

  /// 已订阅的电影写「已订阅」，不用等入库结果。
  private var awaitsMovieLibrary: Bool { !isSubscribed && viewModel.awaitsMovieLibrary }

  static func subscriptionLabel(
    detail: MediaInfo, presentation: DetailSeasonPresentation, seasons: SubscribeSeasonViewModel?,
    simplifySingleSeason: Bool,
    subscribed: Bool, resolving: Bool, unsubscribing: Bool = false, unavailable: Bool = false,
    contentEntryLoading: Bool = false, upgradesMovie: Bool = false
  ) -> SubscriptionLabel {
    if detail.canDirectlySubscribe && unsubscribing {
      return SubscriptionLabel(title: "取消订阅中", icon: AppSymbol.subscribed, loading: true)
    }
    if resolving || presentation == .checking {
      // 关闭简化时，电视剧从卡片阶段就能确定需要选季。
      let title = detail.type == "电视剧" && !simplifySingleSeason ? "分季订阅" : "订阅"
      return SubscriptionLabel(title: title, icon: AppSymbol.subscribe, loading: true)
    }
    // 和表单默认选的订阅方式一致：已经入库的写「洗版」。
    let upgrades = presentation.singleSeason?.subscriptionSeason
      .map { seasons?.isSeasonFullyAvailable($0) == true } ?? upgradesMovie
    let title = headerSubscribeButtonTitle(
      isSubscribed: subscribed, detail: detail, seasonPresentation: presentation, upgrades: upgrades)
    let icon = subscribed ? AppSymbol.subscribed : upgrades ? AppSymbol.bestVersion : AppSymbol.subscribe
    if detail.canDirectlySubscribe { return SubscriptionLabel(title: title, icon: icon) }
    if let season = presentation.singleSeason, let number = season.subscriptionSeason, let seasons {
      let name = SeasonDisplayFormatter.name(seasonNumber: number, rawName: season.name)
      let busy = seasons.isSeasonSubscribing(number)
      if seasons.isSeasonCancellingTrial(number) {
        return SubscriptionLabel(title: "取消试看中", icon: AppSymbol.subscriptionTrial, loading: true, value: name)
      }
      if seasons.isSeasonHeldByEpisodeTrial(number) {
        return SubscriptionLabel(title: "试看中", icon: AppSymbol.subscriptionTrial, loading: busy, value: name)
      }
      if !seasons.hasSubscriptionSnapshot {
        return SubscriptionLabel(title: "重试订阅状态", icon: AppSymbol.retry, loading: busy, value: "订阅状态加载失败")
      }
      return SubscriptionLabel(title: title, icon: icon, loading: busy, value: name)
    }
    if contentEntryLoading {
      return SubscriptionLabel(title: title, icon: AppSymbol.subscribe, loading: true)
    }
    if seasons?.hasSeasonLoadError == true {
      return SubscriptionLabel(title: title, icon: AppSymbol.warning, value: "分季信息加载失败")
    }
    if unavailable {
      return SubscriptionLabel(title: title, icon: AppSymbol.info, value: "暂无分季信息")
    }
    return SubscriptionLabel(title: title, icon: AppSymbol.subscribe)
  }

  private let libraryMovie: LibraryMovie?

  private var heroPlayLabel: HeroPlayLabel? {
    Self.heroPlayLabel(
      isReady: viewModel.isPlayLabelReady || (viewModel.inAppPlaybackTarget == nil && viewModel.movieDisc != nil),
      seriesAction: viewModel.seriesPlayAction,
      movieProgress: viewModel.movieProgress, resumesMovie: viewModel.movieWatchState?.resumes == true
    )
  }

  /// 按钮行里会在加载后改变的内容：播放、跳转媒体库按钮出现，播放写上文字，订阅状态变化，
  /// 以及替换来源页后跳转按钮换成本页的。变化时其余按钮平滑让位。
  private var heroButtonsAnimationKey: HeroButtonsAnimationKey {
    HeroButtonsAnimationKey(
      showsPlay: showsHeaderPlay,
      showsTrailer: trailerPlan != nil,
      playLabel: heroPlayLabel,
      showsFavorite: heroFavorite != nil,
      showsLibraryApp: viewModel.libraryJumpState != .hidden,
      links: heroLinks.map(\.id),
      subscriptionTitle: subscriptionLabel.title,
      showsReplacedSourceButtons: keepsReplacedSourceButtons
    )
  }

  init(
    apiService: APIService,
    detail: MediaInfo,
    routeMedia: MediaInfo? = nil,
    libraryItemHint: MediaServerItemRef? = nil,
    libraryJumpSnapshot: LibraryJumpSnapshot? = nil,
    tmdbRouteOrigin: TMDBRouteOrigin? = nil,
    initialEpisodeSeason: Int? = nil,
    preloadTask: MediaPreloadTask, isContentReady: Binding<Bool>,
    routeID: UUID,
    pageMediaID: MediaInfo.ID,
    imageLifecycle: PageImageLifecycle,
    presentationStyle: MediaDetailPresentationStyle = .standard,
    allowsRequests: Bool = true,
    allowsPageRequests: Bool = true,
    isAwaitingDetailTarget: Bool = false,
    replacedSource: MediaInfo? = nil,
    isEntryLoading: Bool = false,
    entryStatusMessage: String? = nil,
    onEntryFocusReady: @escaping () -> Void = {}
  ) {
    self.apiService = apiService
    libraryMovie = routeMedia?.libraryMovie
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    let vm = MediaDetailViewModel(
      detail: detail,
      routeMedia: routeMedia,
      apiService: apiService,
      libraryItemHint: libraryItemHint,
      libraryJumpSnapshot: libraryJumpSnapshot,
      allowsLibraryJump: false)
    vm.setTMDBRouteOrigin(tmdbRouteOrigin)
    vm.preloadTask = preloadTask
    // 页面创建时传入的就是完整详情（焦点预载命中）、又不在等 TMDB 目标：首帧直接放行大图。
    if !isAwaitingDetailTarget, preloadTask.fullDetail?.id == detail.id {
      vm.markBuiltFromFullDetail()
    }
    _viewModel = StateObject(wrappedValue: vm)
    self.preloadTask = preloadTask
    _isContentReady = isContentReady
    self.routeID = routeID
    self.pageMediaID = pageMediaID
    self.imageLifecycle = imageLifecycle
    self.initialEpisodeSeason = initialEpisodeSeason
    _trailerSeason = State(initialValue: initialEpisodeSeason
      ?? MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: routeMedia ?? detail))
    self.presentationStyle = presentationStyle
    self.isContainerLoading = isEntryLoading
    self.entryStatusMessage = entryStatusMessage
    self.onEntryFocusReady = onEntryFocusReady
    self.allowsRequests = allowsRequests
    self.allowsPageRequests = allowsPageRequests
    self.isAwaitingDetailTarget = isAwaitingDetailTarget
    _showsReplacedSourceButtons = State(initialValue: replacedSource != nil)
    _replacedSourceShowsTMDB = State(initialValue: replacedSource?.canJumpToTMDB == true)
  }

  var body: some View {
    DetailPageShell(
      routeID: routeID,
      imageLifecycle: imageLifecycle,
      background: backgroundRequest,
      presentationStyle: presentationStyle,
      allowsRequests: allowsRequests,
      isHeaderLoading: isEntryLoading,
      isContentLoading: isEntryLoading,
      title: viewModel.detail.cleanedTitle ?? "",
      showsContentPage: $showContentPage,
      focusedButton: $focusedButton,
      focusedAccessory: $focusedAuxiliaryHeader,
      focusedRow: $focusedContentRow,
      rowEntry: contentFocusRequest,
      preferredButton: { preferredHeaderFocus },
      showsPlayButton: showsHeaderPlay,
      hasPlaybackOptions: playbackOptionsTarget != nil,
      canReturnToPlay: { viewModel.displayedPlaybackTarget != nil },
      // 第二页等完整详情应用后再挂载，避免剧集行用卡片数据提前查询。
      contentLayout: { viewModel.hasAppliedFullDetail ? contentLayout : nil },
      onHeroFocus: { keepsSeasonShelf = false },
      onFocusReady: onEntryFocusReady
    ) {
      heroSection
    } rows: { page in
      contentRows(page)
    }
    .onChange(of: focusedContentRow) { _, row in
      if row == "season" { keepsSeasonShelf = true }
    }
    .onChange(of: apiService.imageConfigurationIdentity) { _, _ in
      guard allowsRequests else { return }
      viewModel.refreshBackgroundForImageConfiguration()
    }
    .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
      if pageRequestsAllowed, source != .unavailable { Task { await viewModel.siteFilter.loadSites() } }
    }
    .background {
      if viewModel.hasAppliedFullDetail, shouldShowSeasonSubscriptionSection, let seasons = preloadTask.seasonViewModel {
        SeasonSubscriptionPresentation(
          viewModel: seasons,
          allowsEpisodeGroupRequests: allowsRequests
            && (!preloadTask.preloadsEpisodeGroups || seasons.episodeGroupCatalog.loadRequest > 0))
      }
    }
    .onChange(of: libraryPageActive) { _, active in viewModel.setLibraryPageActive(active) }
    .onChange(of: libraryPageActive && scenePhase == .active && viewModel.libraryCardNeedsReopen, initial: true) { _, needed in
      guard needed, !didShowLibraryCardNotice else { return }
      didShowLibraryCardNotice = true
      notificationManager.show(message: "原媒体库连接已失效。如需收藏，请返回媒体库重新打开此条目。", type: .info)
    }
    .onDisappear {
      viewModel.setLibraryPageActive(false)
      cancelHeaderSubscriptionActions()
      requestsSeasonFocus = false
      tmdbJumpTask?.cancel()
      handleRouteRemovalIfNeeded()
    }
    .onAppear {
      handleRouteRemovalIfNeeded()
      viewModel.setLibraryPageActive(libraryPageActive)
    }
    .onChange(of: imageLifecycle.keepsDetailBackdrop, initial: true) { _, keepsBackground in
      apiService.mediaPreloader.setHeroPresented(
        keepsBackground && !imageLifecycle.isRemoved,
        for: viewModel.detail,
        owner: routeID,
        size: UIScreen.main.bounds.size
      )
    }
    .onChange(of: imageLifecycle.isRemoved) { _, removed in
      if removed {
        handleRouteRemovalIfNeeded()
      }
    }
    .task(id: allowsRequests) {
      guard allowsRequests, !imageLifecycle.isRemoved else { return }
      await viewModel.settleCardStatus()
    }
    .onChange(of: showsHeaderPlay) { _, showsPlay in
      if !showsPlay, focusedButton == .play, navigationCoordinator.topEntryID == routeID {
        focusedButton = preferredHeaderFocus
      }
    }
    .task(id: pageRequestsAllowed) {
      guard pageRequestsAllowed else { return }
      // 会话准备好之前剧集行就报了季号、或完整详情早已应用时，立即补一次解析，不等下方站点和空区刷新。
      viewModel.loadDoubanDiscussionIfNeeded()
      viewModel.loadSourceRecommendationsIfNeeded()
      // 如果 fullDetail 已经就绪（预加载命中），立即应用（网络加载自动在后台启动）
      hasRefreshedSubscriptionAfterFullDetail = await Self.applyReadyPreloadedDetail(
        from: preloadTask,
        to: viewModel,
        hasRefreshedSubscription: hasRefreshedSubscriptionAfterFullDetail,
        requiresBackgroundReady: presentationStyle.usesLoadingTransition
      )
      if presentationStyle == .direct, preloadTask.fullDetail != nil {
        isContentReady = true
      }
      // 刚应用完完整详情或版本等条件晚到时补发一次（已启动时内部幂等跳过）。
      viewModel.loadDoubanDiscussionIfNeeded()
      viewModel.loadSourceRecommendationsIfNeeded()
      if canSearchResources {
        await viewModel.siteFilter.loadSites()
      }
      // 重新激活时自动恢复成功空终态的推荐/相似/演员区域
      await viewModel.refreshSuccessEmptySections()
    }
    .task(id: pageRequestsAllowed) {
      guard pageRequestsAllowed else { return }
      await Self.runActiveSubscriptionRefreshLoop {
        guard Self.shouldRefreshActiveSubscriptionStatus(
          preloadTask: preloadTask,
          viewModel: viewModel
        ) else {
          return
        }
        await viewModel.refreshSubscriptionStatus()
      }
    }
    #if TESTING
    .onChange(of: requestsSeasonFocus) { _, requested in
      seasonFocusChangedForTesting?(requested)
    }
    #endif
    .onChange(of: focusedButton) { _, value in
      if value != .subscribe {
        if value != nil { keepsSeasonShelf = false }
        requestsSeasonFocus = false
        cancelHeaderSubscriptionActions()
      }
    }
    .onChange(of: focusedAuxiliaryHeader) { _, value in
      if value != nil { keepsSeasonShelf = false }
    }
    // 详情最终失败：结束仍在等待的占位。目标页还在确认 TMDB 目标时，来源页失败不代表目标失败，不能提前收起；
    // 确认结束、原位回到来源页（页面不重建）时按当时的失败状态补上。页面出现时失败已经发生也补一次。
    .onChange(
      of: Self.shouldEndPlaceholdersOnDetailFailure(
        isDetailFailed: preloadTask.isDetailFailed, isAwaitingDetailTarget: isAwaitingDetailTarget),
      initial: true
    ) { _, shouldEnd in
      guard shouldEnd else { return }
      viewModel.detailLoadDidFail()
    }
    .onChange(of: scenePhase) { _, phase in
      guard pageRequestsAllowed else { return }
      Task { @MainActor in
        await Self.refreshActiveSubscriptionStatusOnSceneActivation(
          scenePhase: phase,
          refreshUnsubscribedMovie: { viewModel.refreshMovieLibraryForSubscription() },
          shouldRefresh: {
            Self.shouldRefreshActiveSubscriptionStatus(
              preloadTask: preloadTask,
              viewModel: viewModel
            )
          },
          refresh: {
            await viewModel.refreshSubscriptionStatus()
          }
        )
      }
    }
    // 完整详情就绪后应用并完成首行准备（背景图只给缓存命中留一点时间，见 `MediaPreloadTask.loadDetail`）。
    .onChange(of: preloadTask.isDetailReady) { _, isLoaded in
      if isLoaded, pageRequestsAllowed, presentationStyle == .standard {
        Task { @MainActor in
          hasRefreshedSubscriptionAfterFullDetail = await Self.applyReadyPreloadedDetail(
            from: preloadTask,
            to: viewModel,
            hasRefreshedSubscription: hasRefreshedSubscriptionAfterFullDetail
          )
        }
      }
    }
    .onChange(of: preloadTask.fullDetail) { _, detail in
      guard pageRequestsAllowed, presentationStyle == .direct, let detail else { return }
      viewModel.applyFullDetail(detail)
      isContentReady = true
      guard !hasRefreshedSubscriptionAfterFullDetail else { return }
      Task { @MainActor in
        hasRefreshedSubscriptionAfterFullDetail = await viewModel.refreshSubscriptionStatus()
      }
    }
    // 首行就绪后只揭示一次，随后权限变化不让页面退回加载态。
    .onChange(of: viewModel.isFirstRowReady) { _, ready in
      if ready {
        isContentReady = true
      }
    }
    // 应用完整详情时分季可能尚未就绪，加载完成后补查订阅状态。
    .onChange(of: preloadTask.isSeasonDataLoaded) { _, isLoaded in
      if pageRequestsAllowed && isLoaded && canSubscribeMedia && !hasRefreshedSubscriptionAfterFullDetail
        && viewModel.detail.type == "电视剧"
      {
        Task { @MainActor in
          let didRefresh = await viewModel.refreshSubscriptionStatus()
          hasRefreshedSubscriptionAfterFullDetail =
            didRefresh || hasRefreshedSubscriptionAfterFullDetail
        }
      }
    }
    .modifier(TrailerPresentation(
      api: apiService, request: trailerRequest, plan: $loadedTrailer, presented: $presentedTrailer,
      onResult: handleTrailerResult))
    .sheet(item: $sheetSubscribe) { subscribe in
      SubscribeSheet(apiService: apiService, subscribe: subscribe, isNewSubscription: true) {
        // 订阅完成后刷新订阅状态（通过 ViewModel 代理到 preloadTask）
        Task {
          await viewModel.refreshSubscriptionStatus()
        }
      }
    }
    .alert(
      SubscriptionCancelConfirmation.title,
      isPresented: $showUnsubscribeConfirm,
      presenting: unsubscribeConfirmation
    ) { confirmation in
      Button("取消", role: .cancel) { unsubscribeConfirmation = nil }
      Button(SubscriptionCancelConfirmation.confirmButtonTitle, role: .destructive) {
        unsubscribeConfirmation = nil
        Task {
          guard await viewModel.cancelSubscription(confirmation: confirmation) else {
            notificationManager.show(
              message: viewModel.unsubscribeFailureMessage
                ?? SubscriptionCancelConfirmation.failureMessage,
              type: .error
            )
            return
          }
        }
      }
    } message: { confirmation in
      Text(confirmation.message)
    }
    .onReceive(apiService.navigationResets) { _ in
      cancelHeaderSubscriptionActions()
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler(apiService: apiService)
      sheetSubscribe = nil
      showUnsubscribeConfirm = false
      unsubscribeConfirmation = nil
      selectedDoubanDiscussion = nil
      afterPlaybackOptions = nil
      showsPlaybackOptions = false
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
    // 短评/影评详情：正文长文靠段落焦点停靠点驱动纵向滚动，不用浏览器打开豆瓣链接。
    .sheet(item: $selectedDoubanDiscussion) { entry in
      DoubanDiscussionDetailSheet(
        entry: entry,
        avatarURL: apiService.getDoubanCommentAvatarImageUrl(entry.avatar)
      )
    }
    .onReceive(apiService.sessionScope.playbackCoordinator.discSearch.changes) {
      let handingOff = focusedAuxiliaryHeader == .discSearch && !showsHeaderPlay
      viewModel.refreshMovieDiscs()
      if handingOff, showsHeaderPlay, navigationCoordinator.topEntryID == routeID {
        focusedButton = .play
      }
    }
    .onChange(of: viewModel.inAppPlaybackTarget) { old, _ in
      guard old != nil else { return }
      afterPlaybackOptions = nil
      showsPlaybackOptions = false
    }
    .sheet(isPresented: $showsPlaybackOptions, onDismiss: runAfterPlaybackOptions) {
      MoviePlaybackSheet(
        movie: viewModel.detail, inLibrary: viewModel.inAppPlaybackTarget != nil,
        resumes: viewModel.movieWatchState?.resumes == true,
        header: viewModel.moviePlayDecision?.target.movieFile,
        loadFiles: { await viewModel.movieFileOptions(onUpdate: $0) },
        setPreferred: viewModel.movieFilePreferenceWriter,
        watchMarks: apiService.sessionScope.watchMarks,
        searchDisc: movieSearch(for:),
        onPlay: { choice in
          let snapshot = apiService.sessionSnapshot()
          let target = viewModel.inAppPlaybackTarget
          afterPlaybackOptions = {
            guard target != nil, viewModel.inAppPlaybackTarget == target, apiService.isSessionUnchanged(from: snapshot) else { return }
            playbackFocusHandoff.play(
              returningTo: .detailHeader(routeID: routeID), on: apiService.sessionScope.playbackCoordinator
            ) {
              viewModel.playMovie(choice)
            }
          }
          showsPlaybackOptions = false
        },
        onPlayDisc: { disc in
          let snapshot = apiService.sessionSnapshot()
          afterPlaybackOptions = {
            guard apiService.isSessionUnchanged(from: snapshot) else { return }
            playbackFocusHandoff.play(
              returningTo: .detailHeader(routeID: routeID), on: apiService.sessionScope.playbackCoordinator
            ) {
              disc.start()
            }
          }
          showsPlaybackOptions = false
        }
      )
    }
    // 设置为晚到（例如启动后才拿到 BACKEND_VERSION）或详情后到时补发首屏请求；
    // 请求成功后 `loadDoubanDiscussionIfNeeded` 自己不会再重发。
    .onChange(of: canLoadDoubanDiscussion) { _, canLoad in
      guard canLoad, pageRequestsAllowed else { return }
      viewModel.loadDoubanDiscussionIfNeeded()
    }
  }

  @ViewBuilder
  private func contentRows(_ page: DetailPageRows) -> some View {
    // 预览时收起分季占位，连同它和下一行之间的行距。
    let collapsesSeason = !showsSeasonRow || (!showContentPage && seasonIsPlaceholder)
    VStack(alignment: .leading, spacing: collapsesSeason ? 0 : 30) {
      if showsSeasonRow {
        page.row("season") { _ in seasonSubscriptionSection(collapsed: collapsesSeason) }
          .onGeometryChange(for: CGFloat?.self) { [showContentPage] geometry in
            showContentPage ? geometry.size.height.rounded() : nil
          } action: { height in
            seasonRowHeight = height
          }
      }
      VStack(alignment: .leading, spacing: 30) {
        if let episodeTMDBID {
          page.row("episodes") { showsHeader in
            MediaDetailEpisodesView(
              media: viewModel.detail,
              tmdbID: episodeTMDBID,
              subscriptionSeasons: shouldShowSeasonSubscriptionSection
                ? preloadTask.seasonViewModel : nil,
              playback: viewModel.episodePlayback,
              initialSeason: initialEpisodeSeason,
              rowHint: viewModel.episodeRowHint,
              panelRequest: viewModel.episodePanelRequest,
              defaultSeasons: viewModel.episodeSeasons,
              onDefaultSeasonsLoaded: { viewModel.receivedEpisodeSeasons($0, tmdbID: episodeTMDBID) },
              seriesSource: viewModel.favoriteSeriesSource,
              allowsRequests: allowsRequests,
              isContentVisible: showContentPage,
              showsHeader: showsHeader,
              onExpand: { navigationCoordinator.push($0) },
              onSeasonChange: {
                trailerSeason = $0
                viewModel.doubanSeasonDidChange($0, allowsRequests: allowsRequests)
              },
              onCannotReportSeasonChange: {
                viewModel.episodeRowCannotReportSeasonDidChange($0, tmdbID: episodeTMDBID)
              }
            )
            .id(episodeTMDBID)
          }
          .rowInsertion()
        }
        if placesDoubanDiscussionBeforeCredits {
          page.row("doubanDiscussion") { doubanDiscussionSection(showsHeader: $0) }
        }
        page.row("credits") { creditsSection(showsHeader: $0) }
        if !placesDoubanDiscussionBeforeCredits {
          page.row("doubanDiscussion") { doubanDiscussionSection(showsHeader: $0) }
        }
        page.row("doubanRecommendations") { doubanRecommendationsSection(showsHeader: $0) }
        page.row("sourceRecommendations") { sourceRecommendationsSection(showsHeader: $0) }
        page.row("recommendations") { recommendationsSection(showsHeader: $0) }
        page.row("similar") { similarSection(showsHeader: $0) }
      }
    }
  }

  private func runAfterPlaybackOptions() {
    if let action = afterPlaybackOptions {
      afterPlaybackOptions = nil
      return action()
    }
    // 打开面板的按钮还在时，系统自己会把焦点还给它。
    guard optionsFromDiscButton == showsHeaderPlay, navigationCoordinator.topEntryID == routeID else { return }
    if showsHeaderPlay { focusedButton = .play } else { focusedAuxiliaryHeader = .discSearch }
  }

  private func navigateFromSecondPage(to destination: Person) {
    navigationCoordinator.push(destination)
  }

  private func navigateFromSecondPage(to destination: ResourceSearchRequest) {
    navigationCoordinator.push(destination)
  }

  private func navigateFromSecondPage(to destination: SubtitleSearchRequest) {
    navigationCoordinator.push(destination)
  }

  private func navigateFromSecondPage(to destination: SubscribeSeasonRequest) {
    navigationCoordinator.push(destination)
  }

  private func navigateToMediaFromSecondPage(_ media: MediaInfo) {
    let sourceToken = navigationCoordinator.sourceToken()
    Task { @MainActor in
      await mediaActionHandler.openMediaDetail(
        media,
        in: navigationCoordinator,
        sourceToken: sourceToken,
        loadingPosterURL: media.imageURLs(using: apiService).poster
      )
    }
  }

  /// 目标交接会重建详情子树，旧来源页不会走 Pop，需要主动取消页面级任务。
  /// 判定必须用“本页面实例创建时的媒体 id”而不是 `viewModel.detail.id`：
  /// 目标页应用完整详情后 `detail.id` 会从 partial 变成 full，不能拿它和 partial 目标比较，
  /// 否则新页面会在后续 onAppear/onDisappear（打开子页、切 Tab 返回）被误判成旧页并清空状态。
  nonisolated static func shouldCancelReplacedSourcePage(
    hasReplacedTarget: Bool,
    effectiveTargetID: MediaInfo.ID?,
    pageMediaID: MediaInfo.ID
  ) -> Bool {
    hasReplacedTarget && effectiveTargetID != pageMediaID
  }

  private func handleRouteRemovalIfNeeded() {
    if imageLifecycle.isRemoved {
      guard !didReleaseAfterPop else { return }
      didReleaseAfterPop = true
      viewModel.cancelForPop()
      return
    }
    // 目标交接替换整棵详情子树时不会走 Pop；只有被替换的来源页实例需要清理。
    if Self.shouldCancelReplacedSourcePage(
      hasReplacedTarget: navigationCoordinator.hasReplacedDetailTarget(entryID: routeID),
      effectiveTargetID: navigationCoordinator.detailTarget(forEntryID: routeID)?.id,
      pageMediaID: pageMediaID
    ) {
      viewModel.cancelForPop()
    }
  }

  // MARK: - 订阅 UI 操作（业务逻辑委托给 ViewModel）

  /// 详情最终失败时结束占位；确认 TMDB 目标期间的来源页失败不能算到目标页头上。
  static func shouldEndPlaceholdersOnDetailFailure(
    isDetailFailed: Bool, isAwaitingDetailTarget: Bool
  ) -> Bool {
    isDetailFailed && !isAwaitingDetailTarget
  }

  @MainActor
  @discardableResult
  static func applyReadyPreloadedDetail(
    from preloadTask: MediaPreloadTask,
    to viewModel: MediaDetailViewModel,
    hasRefreshedSubscription: Bool,
    requiresBackgroundReady: Bool = true
  ) async -> Bool {
    guard !requiresBackgroundReady || preloadTask.isDetailReady,
      let fullDetail = preloadTask.fullDetail
    else {
      return hasRefreshedSubscription
    }

    viewModel.applyFullDetail(fullDetail)

    guard !hasRefreshedSubscription else {
      return true
    }

    return await viewModel.refreshSubscriptionStatus()
  }

  static let activeSubscriptionRefreshIntervalNanoseconds: UInt64 = 60 * 1_000_000_000

  @MainActor
  static func runActiveSubscriptionRefreshLoop(
    refreshIfNeeded: () async -> Void,
    sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
    isCancelled: () -> Bool = { Task.isCancelled }
  ) async {
    while !isCancelled() {
      await sleep(activeSubscriptionRefreshIntervalNanoseconds)
      guard !isCancelled() else { break }
      await SessionOperation.$isBackground.withValue(true) {
        await refreshIfNeeded()
      }
    }
  }

  @MainActor
  static func shouldRefreshActiveSubscriptionStatus(
    preloadTask: MediaPreloadTask,
    viewModel: MediaDetailViewModel
  ) -> Bool {
    if viewModel.isSubscribed {
      return true
    }
    if let seasonViewModel = preloadTask.seasonViewModel,
      !seasonViewModel.subscribedSeasons.isEmpty
    {
      return true
    }
    return false
  }

  @MainActor
  static func refreshActiveSubscriptionStatusOnSceneActivation(
    scenePhase: ScenePhase,
    refreshUnsubscribedMovie: () -> Void = {},
    shouldRefresh: () -> Bool,
    refresh: () async -> Void
  ) async {
    guard scenePhase == .active else { return }
    if shouldRefresh() {
      await refresh()
    } else {
      refreshUnsubscribedMovie()
    }
  }

  /// 能直接订阅的条目按下订阅时先不动：正在取消订阅，或按钮还在转圈，等订阅状态和电影入库的结论。
  /// 订阅状态没定就照常执行，来源编号查到未订阅、实际已按 TMDB 编号订阅过的条目会打开新建表单。
  /// 入库没定就照常执行，已入库的电影会按普通订阅新建。
  static func blocksHeaderSubscribe(
    detail: MediaInfo, isUnsubscribing: Bool, preloadTask: MediaPreloadTask, awaitsMovieLibrary: Bool = false
  ) -> Bool {
    guard detail.canDirectlySubscribe else { return false }
    return isUnsubscribing || preloadTask.isDirectSubscriptionStatusPending || awaitsMovieLibrary
  }

  static func performHeaderSubscribeAction(
    isSubscribed: Bool,
    showUnsubscribeConfirm: () -> Void,
    startSubscribe: () -> Void
  ) {
    if isSubscribed {
      showUnsubscribeConfirm()
    } else {
      startSubscribe()
    }
  }

  static func performHeaderSubscribeAction(
    isSubscribed: Bool,
    refreshSubscribedState: () async -> Bool?,
    showUnsubscribeConfirm: () async -> Void,
    startSubscribe: () -> Void
  ) async {
    guard await refreshSubscribedState() == isSubscribed, !Task.isCancelled else { return }
    if isSubscribed {
      await showUnsubscribeConfirm()
    } else {
      startSubscribe()
    }
  }

  // Xcode 27.2 的 Release 优化器内联此判断时可能触发 SIL 校验崩溃。
  @inline(never)
  /// 使用季订阅模型的剧。简化时仍由同一模型提供订阅状态、试看和确认框。
  static func shouldShowSeasonSubscriptionSection(canSubscribeMedia: Bool, detail: MediaInfo) -> Bool {
    canSubscribeMedia && detail.type == "电视剧" && !detail.canDirectlySubscribe
  }

  nonisolated static func shouldShowOtherInfo(
    canSubscribeMedia: Bool,
    canSearchResources: Bool
  ) -> Bool {
    !canSubscribeMedia && !canSearchResources
  }

  static func isSeasonInformationUnavailable(
    canSubscribeMedia: Bool,
    detail: MediaInfo,
    isSeasonDataLoaded: Bool,
    seasonCount: Int?,
    hasSeasonLoadError: Bool,
    isSeasonLoading: Bool = false
  ) -> Bool {
    canSubscribeMedia && detail.type == "电视剧" && !detail.canDirectlySubscribe
      && isSeasonDataLoaded && (seasonCount ?? 0) == 0 && !hasSeasonLoadError && !isSeasonLoading
  }

  static func headerSubscribeButtonTitle(
    isSubscribed: Bool, detail: MediaInfo, seasonPresentation: DetailSeasonPresentation = .shelf,
    upgrades: Bool = false
  ) -> String {
    if detail.canDirectlySubscribe || seasonPresentation.singleSeason != nil {
      return isSubscribed ? "已订阅" : upgrades ? "洗版" : "订阅"
    }
    return "分季订阅"
  }

  /// 头部订阅按钮是否显示加载图标。
  ///
  /// 分季按钮在等 TMDB 目标（默认详情入口）期间也算加载：来源页的共享预载可能已经把来源分季拉回来，
  /// 目标页随后还会重新加载目标分季。不能在这中间停转再转，否则就是「加载完又加载」两次变化。
  /// 直订条目在页面就绪、订阅状态和电影入库都有结论前转圈，停转时一次写对。
  nonisolated static func headerSubscribeShowsLoadingIcon(
    isDirect: Bool,
    isEntryLoading: Bool,
    isAwaitingDetailTarget: Bool,
    isDirectSubscriptionStatusPending: Bool,
    isSeasonLoading: Bool,
    isSeasonDataLoaded: Bool,
    hasSeasonLoadError: Bool,
    isDetailFailed: Bool
  ) -> Bool {
    // 等 TMDB 目标期间，来源详情的失败不代表目标会失败：按钮保持转圈；
    // 目标落定后再按当前详情的失败状态决定是否停转。
    if isAwaitingDetailTarget { return true }
    guard !isDetailFailed else { return false }
    if isDirect {
      return isEntryLoading || isDirectSubscriptionStatusPending
    }
    let seasonWaiting =
      isSeasonLoading
      || (!isSeasonDataLoaded && !hasSeasonLoadError && !isDetailFailed)
    return seasonWaiting
  }

  /// 预载目标能直接复用时返回它：后端映射的目标，或条目本身没有编号时的名称目标。
  nonisolated static func heroPreloadedJumpTarget(
    preloadedTarget: MediaInfo?, isBackendConfirmed: Bool, targetMedia: MediaInfo
  ) -> MediaInfo? {
    guard let preloadedTarget,
      MediaActionHandler.canReusePreloadedTarget(
        isBackendConfirmed: isBackendConfirmed, confirmedMedia: targetMedia)
    else { return nil }
    return preloadedTarget
  }

  /// Hero「TMDB」按哪份条目出发：完整详情有编号用完整详情；没有时卡片有编号才用卡片；
  /// 两边都没有则仍用完整详情（按完整详情的片名识别）。
  nonisolated static func heroTMDBTargetMedia(detail: MediaInfo, card: MediaInfo) -> MediaInfo {
    if MediaIdentifier.validNumericIdentifier(detail.tmdb_id) != nil { return detail }
    if MediaIdentifier.validNumericIdentifier(card.tmdb_id) != nil { return card }
    return detail
  }

  private struct HeroButtonsAnimationKey: Equatable {
    let showsPlay: Bool
    let showsTrailer: Bool
    let playLabel: HeroPlayLabel?
    let showsFavorite: Bool
    let showsLibraryApp: Bool
    let links: [HeroLink.ID]
    let subscriptionTitle: String
    let showsReplacedSourceButtons: Bool
  }

  /// 头部「播放」按钮的文字和进度条；进度第一次读完前为 nil，按钮只有播放图标。
  static func heroPlayLabel(
    isReady: Bool, seriesAction: SeriesPlayAction?, movieProgress: Double?, resumesMovie: Bool = false
  ) -> HeroPlayLabel? {
    guard isReady else { return nil }
    if let seriesAction {
      return HeroPlayLabel(
        title: seriesAction.title, progress: seriesAction.progress, accessibilityLabel: seriesAction.accessibilityLabel)
    }
    if resumesMovie || movieProgress != nil {
      return HeroPlayLabel(title: "继续播放", progress: movieProgress, accessibilityLabel: "继续播放")
    }
    return HeroPlayLabel(title: "播放", accessibilityLabel: "播放")
  }

  private func handleTrailerResult(_ plan: TrailerPlan, _ result: TrailerPlan.Result) {
    guard navigationCoordinator.topEntryID == routeID, scenePhase == .active, plan.canPlay(using: apiService) else { return }
    switch result {
    case .youtube(let url, let inAppFailed):
      let reason: String
      if inAppFailed {
        reason = "YouTube 预告片未能在应用内起播，也无法打开 YouTube App"
      } else {
        switch plan.source {
        case .local: reason = "本地预告片无法起播，也无法打开 YouTube App"
        case .youtube: reason = "无法打开 YouTube App"
        }
      }
      openURL(url) { accepted in
        if !accepted && apiService.isSessionUnchanged(from: plan.snapshot) {
          Logger.warning("[Trailer] \(reason)")
          notificationManager.show(message: "\(reason)。请确认已安装 YouTube App。", type: .error)
        }
      }
    case .interrupted:
      notificationManager.show(message: "\(plan.title)播放中断，请重试。", type: .error)
    case .unavailable:
      notificationManager.show(message: "\(plan.title)暂时无法播放，请稍后重试。", type: .error)
    case .finished, .cancelled: break
    }
  }

  /// 首位查询期间只有一个可聚焦的加载按钮。结果出来时原位换标签，避免删除焦点再创建按钮。
  private func heroActionRow<Other: View>(@ViewBuilder other: () -> Other) -> some View {
    let loadingButtonBecameSubscription = presentationStyle == .standard && viewModel.cardButtonState == .fallback
    return HStack(spacing: 20) {
      if loadingButtonBecameSubscription && showsHeaderPlay {
        heroActionButton(play: true)
        playbackOptionsButton
      }
      if loadingButtonBecameSubscription ? canSubscribeMedia : showsHeaderPlay {
        heroActionButton(play: !loadingButtonBecameSubscription)
      }
      if !settlingHeroButtons {
        if !loadingButtonBecameSubscription {
          if showsHeaderPlay { playbackOptionsButton }
          if canSubscribeMedia { heroActionButton(play: false) }
        }
        favoriteButton
        if let (target, lookup) = heroWatchMark {
          WatchMarkButton(marks: apiService.sessionScope.watchMarks, target: target, compact: true,
            disabled: !pageRequestsAllowed || isEntryLoading, lookup: lookup, unavailable: isEntryLoading && preloadTask.isDetailFailed,
            onSaved: { notificationManager.show(message: $0, type: .success) })
            .focused($focusedAuxiliaryHeader, equals: .watchMark)
            .transition(.opacity)
        }
        if let trailerPlan {
          Button {
            guard presentedTrailer == nil, scenePhase == .active, trailerPlan.canPlay(using: apiService) else { return }
            if let url = trailerPlan.externalOnlyURL {
              handleTrailerResult(trailerPlan, .youtube(url))
            } else {
              presentedTrailer = trailerPlan
            }
          } label: {
            Label(trailerPlan.buttonTitle, systemImage: AppSymbol.trailer).foregroundStyle(.primary)
          }
          .accessibilityLabel(trailerPlan.title)
          .accessibilityHint(trailerPlan.accessibilityHint)
          .focused($focusedAuxiliaryHeader, equals: .trailer)
          .transition(.opacity)
        }
        if !showsHeaderPlay, movieSearch(for: nil)?.canSearch == true {
          Button {
            optionsFromDiscButton = true
            showsPlaybackOptions = true
          } label: {
            Image(systemName: AppSymbol.bluRayDisc)
              .foregroundStyle(.primary)
          }
          .buttonBorderShape(.circle)
          .focused($focusedAuxiliaryHeader, equals: .discSearch)
          .transition(.opacity)
          .accessibilityLabel("蓝光原盘")
        }
        other()
      }
    }
    // 按钮行一直都在，收藏状态还没读到、按钮没显示时也由它读取。
    .task(id: pageRequestsAllowed && scenePhase == .active ? viewModel.watchMarkOwnerRequest?.requestID : nil) {
      guard pageRequestsAllowed, scenePhase == .active else { return }
      await viewModel.prepareWatchMarkOwner()
    }
    .task(id: heroSeasonRequest) {
      guard let season = heroSeasonRequest?.season else { return }
      let known = heroSeason?.child == season ? heroSeason?.mark : nil
      if case .season = known { return }
      let marks = apiService.sessionScope.watchMarks
      let mark: HeroSeasonMark
      do {
        mark = try await SessionOperation.$isBackground.withValue(true) { try await marks.onlySeason(season) }
          .map(HeroSeasonMark.season) ?? .series
      } catch {
        mark = known ?? .failed
      }
      guard !Task.isCancelled else { return }
      heroSeason = (season, mark)
    }
    .task(id: favoriteRequest?.requestID) {
      guard let target = favoriteRequest else { return }
      await apiService.sessionScope.favorites.refresh(target)
    }
  }

  /// 只有一季的剧，首屏的已看按钮改哪个条目。
  private enum HeroSeasonMark {
    case season(WatchMarkTarget)
    case series
    /// 没读到媒体库的季列表。不能当成整部剧，否则会连特别篇一起标记。
    case failed
  }

  private struct HeroSeasonRequest: Equatable {
    let season: FavoriteChild
    let retry: Int
  }

  private var heroWatchMark: (target: WatchMarkTarget, lookup: WatchMarkLookup)? {
    guard let series = viewModel.watchMarkTarget else { return nil }
    guard let season = viewModel.onlySeason else { return (series, .done) }
    guard let heroSeason, heroSeason.child == season else { return (series, .loading) }
    switch heroSeason.mark {
    case .season(let target): return (target, .done)
    case .series: return (series, .done)
    case .failed:
      return (series, .failed {
        self.heroSeason = nil
        heroSeasonRetry += 1
      })
    }
  }

  private var heroSeasonRequest: HeroSeasonRequest? {
    guard pageRequestsAllowed, !isEntryLoading, scenePhase == .active, let season = viewModel.onlySeason,
      apiService.sessionScope.watchMarks.bound(.init(item: season.series, kind: .series)) != nil else { return nil }
    return HeroSeasonRequest(season: season, retry: heroSeasonRetry)
  }

  /// 收藏按钮的内容；不能收藏，或入库查询得到的条目还没读到状态时为 nil。
  private var heroFavorite: (itemID: FavoriteTarget, presentation: MediaFavorites.Presentation)? {
    guard let itemID = viewModel.favoriteTarget else { return nil }
    let favorites = apiService.sessionScope.favorites
    guard viewModel.showsFavoriteWhileLoading || favorites.status(of: itemID) != .unknown,
      let presentation = favorites.presentation(of: itemID) else { return nil }
    return (itemID, presentation)
  }

  private var favoriteRequest: FavoriteTarget? {
    pageRequestsAllowed && scenePhase == .active ? viewModel.favoriteTarget : nil
  }

  @ViewBuilder
  private var favoriteButton: some View {
    if let (itemID, presentation) = heroFavorite {
      Button {
        guard allowsRequests, !isEntryLoading else { return }
        let favorites = apiService.sessionScope.favorites
        Task {
          guard let problem = await favorites.perform(
            presentation, on: itemID,
            onSaved: {
              // 已经离开时不提示，免得看着像收藏了下一个页面的影片。
              guard imageLifecycle.phase == .active, imageLifecycle.isStackInteractive else { return }
              notificationManager.show(message: $0, type: .success)
            })
          else { return }
          notificationManager.show(message: problem, type: .error)
        }
      } label: {
        LoadingIcon(systemImage: presentation.systemImage, isLoading: presentation.isLoading)
          .foregroundStyle(.primary)
          .opacity(isEntryLoading ? 0.35 : 1)
      }
      .buttonBorderShape(.circle)
      .focused($focusedAuxiliaryHeader, equals: .favorite)
      .transition(.opacity)
      .accessibilityLabel(presentation.title)
      .accessibilityValue(isEntryStillLoading || presentation.isLoading ? "加载中" : "")
    }
  }

  private func movieSearch(for file: MovieFile?) -> DiscSearch? {
    guard allowsRequests, !isEntryLoading, viewModel.detail.type == "电影" else { return nil }
    let selected = file.map {
      PlaybackTarget.movieFile($0.target(expected: LibraryItemExpectation(media: viewModel.detail)), fallback: nil)
    }
    return DiscSearch(
      apiService, media: viewModel.detail, known: viewModel.movieDisc, serverTarget: selected ?? viewModel.movieServerTarget)
  }

  private var playbackOptionsTarget: PlaybackTarget? {
    viewModel.detail.type == "电影" ? viewModel.displayedPlaybackTarget : nil
  }

  @ViewBuilder
  private var playbackOptionsButton: some View {
    let playbackTarget = playbackOptionsTarget
    // 剧在集列表里逐集选。
    if viewModel.detail.type == "电影" {
      Button {
        guard allowsRequests, !isEntryLoading, playbackTarget != nil else { return }
        if viewModel.inAppPlaybackTarget != nil { viewModel.freezeHeaderSelection() }
        optionsFromDiscButton = false
        showsPlaybackOptions = true
      } label: {
        Image(systemName: AppSymbol.playbackOptions)
          .foregroundStyle(.primary)
          .opacity(isEntryLoading ? 0.35 : 1)
      }
      .buttonBorderShape(.circle)
      .disabled(playbackTarget == nil || isEntryLoading || !allowsRequests)
      .focused($focusedAuxiliaryHeader, equals: .playbackOptions)
      .transition(.opacity)
      .accessibilityLabel("播放选项")
      .accessibilityValue(isEntryStillLoading || playbackTarget == nil ? "加载中" : "")
    }
  }

  private func heroActionButton(play: Bool) -> some View {
    let playbackTarget = viewModel.displayedPlaybackTarget
    let playLabel = settlingHeroButtons ? nil : heroPlayLabel
    let label = subscriptionLabel
    let playTitle = settlingHeroButtons ? "正在查询入库状态" : playLabel?.accessibilityLabel ?? "播放"
    let loading = play ? !allowsRequests || playbackTarget == nil || playLabel == nil : label.loading
    let value = play ? "" : label.value
    let subscribe = play ? nil : headerSubscriptionAction(label: label)
    return Button {
      if play {
        guard !settlingHeroButtons else { return }
        guard allowsRequests, !isEntryLoading, let playbackTarget else {
          notificationManager.show(message: "正在准备播放，请稍候")
          return
        }
        playbackFocusHandoff.play(
          returningTo: .detailHeader(routeID: routeID),
          on: apiService.sessionScope.playbackCoordinator
        ) {
          viewModel.playFromHeader(playbackTarget)
        }
      } else {
        subscribe?()
      }
    } label: {
      HStack(spacing: 0) {
        if play {
          HeroPlayButtonLabel(label: playLabel, checkingLibrary: settlingHeroButtons)
        } else {
          Label {
            Text(label.title).contentTransition(.opacity)
          } icon: {
            LoadingIcon(systemImage: label.icon, isLoading: label.loading)
          }
        }
      }
      .foregroundStyle(.primary)
      .opacity(isEntryLoading ? 0.35 : 1)
    }
    .focused($focusedButton, equals: play ? .play : .subscribe)
    .transition(.opacity)
    .accessibilityLabel(play ? playTitle : label.title)
    .accessibilityValue(isEntryStillLoading || loading ? "加载中" : value)
  }

  /// 容器只观察焦点，按下时需要把焦点交给实际展示的卡片。
  private func enterContentPage() {
    guard contentEntry == .ready else { return }
    let row = firstVisibleRow
    switch row {
    case "doubanDiscussion":
      let entries = viewModel.doubanPaginator(for: viewModel.doubanDiscussionKind).items
      focusedDiscussionId = DetailContentLayout.entryID(in: entries, anchor: discussionAnchorId)
        ?? Self.doubanStatusFocusID
    case "":
      notificationManager.show(message: "暂无其他信息")
    default:
      contentFocusRequest = DetailRowEntry(row: row)
    }
  }

  private func headerSubscriptionAction(label: SubscriptionLabel) -> () -> Void {
    let detail = viewModel.detail
    let presentation = seasonPresentation
    let season = presentation.singleSeason
    let seasons = preloadTask.seasonViewModel
    let subscribed = isSubscribed
    let seasonIntent = seasons?.hasSubscriptionSnapshot == true ? subscribed : nil
    return {
      guard allowsRequests, !isEntryLoading, !isAwaitingDetailTarget, !preloadTask.isDetailFailed else { return }
      if let season, let seasons {
        guard let number = season.subscriptionSeason else { return }
        if seasons.isSeasonCancellingTrial(number) {
          seasons.episodeTrialNoticeSeason = number
          return
        }
        guard !label.loading else { return }
        let source = navigationCoordinator.sourceToken()
        if let action = seasons.startSeasonAction(
          season: season, isSubscribed: seasonIntent,
          isCurrent: {
            navigationCoordinator.isCurrent(source) && preloadTask.seasonViewModel === seasons
              && focusedButton == .subscribe && seasonPresentation.singleSeason == season
          }
        ) {
          singleSeasonAction = action
        }
      } else if !detail.canDirectlySubscribe {
        // 组目录慢时仍可主动选季，不能在查询返回后把这次按下改成订阅。
        guard detail.type == "电视剧", contentEntry == .ready else { return }
        // 在交接前固定分季行，焦点离开按钮和季卡接住焦点的回调顺序不固定。
        keepsSeasonShelf = true
        requestsSeasonFocus = true
      } else {
        guard !Self.blocksHeaderSubscribe(
          detail: detail, isUnsubscribing: viewModel.isUnsubscribing, preloadTask: preloadTask,
          awaitsMovieLibrary: awaitsMovieLibrary)
        else { return }
        handleHeaderSubscribe(isSubscribed: subscribed)
      }
    }
  }

  /// 打开表单就会创建订阅。查重期间到达的入库结果只能影响下一次按下。
  @discardableResult
  static func startHeaderSubscribeAction(
    viewModel: MediaDetailViewModel, isSubscribed: Bool,
    isCurrent: @escaping @MainActor () -> Bool,
    showUnsubscribeConfirm: @escaping @MainActor () async -> Void,
    startSubscribe: @escaping @MainActor (Subscribe) -> Void
  ) -> Task<Void, Never>? {
    let request = isSubscribed ? nil : viewModel.buildSubscribeRequest()
    return viewModel.startHeaderSubscription {
      guard isCurrent() else { return }
      await Self.performHeaderSubscribeAction(
        isSubscribed: isSubscribed,
        refreshSubscribedState: {
          let didRefresh = await viewModel.refreshSubscriptionStatus()
          guard didRefresh, isCurrent() else { return nil }
          return viewModel.isSubscribed
        },
        showUnsubscribeConfirm: showUnsubscribeConfirm,
        startSubscribe: { if let request { startSubscribe(request) } }
      )
    }
  }

  private func cancelHeaderSubscriptionActions() {
    singleSeasonAction?.cancel()
    singleSeasonAction = nil
    viewModel.cancelHeaderSubscription()
  }

  private func handleHeaderSubscribe(isSubscribed: Bool) {
    let source = navigationCoordinator.sourceToken()
    let isCurrent = { @MainActor in
      !Task.isCancelled && navigationCoordinator.isCurrent(source) && focusedButton == .subscribe
        && sheetSubscribe == nil && !showUnsubscribeConfirm && !showsPlaybackOptions && selectedDoubanDiscussion == nil
    }
    guard isCurrent() else { return }
    Self.startHeaderSubscribeAction(
      viewModel: viewModel, isSubscribed: isSubscribed,
      isCurrent: isCurrent,
      showUnsubscribeConfirm: {
        do {
          let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
          guard isCurrent(), viewModel.isSubscribed else { return }
          if let confirmation {
            unsubscribeConfirmation = confirmation
            showUnsubscribeConfirm = true
          } else {
            notificationManager.show(
              message: SubscriptionCancelConfirmation.unresolvedMessage(
                for: viewModel.detail, access: apiService.accessPolicy),
              type: .error
            )
          }
        } catch is CancellationError {
          return
        } catch {
          guard isCurrent() else { return }
          notificationManager.show(message: SubscriptionCancelConfirmation.failureMessage, type: .error)
        }
      },
      startSubscribe: { sheetSubscribe = $0 }
    )
  }

  private var heroSection: some View {
    let detail = viewModel.detail
    return DetailHero(
      title: detail.cleanedTitle ?? "Unknown",
      primaryFacts: MediaMetadataText.primaryLine(for: detail),
      overview: detail.overview,
      // 来源排在最前；这一行加载完才显示，默认 TMDB 详情确认目标期间不会先露出来源页的名字。
      secondaryFacts: MediaMetadataText.secondaryLine(for: detail, fallbackSource: viewModel.routeSource),
      credits: heroCredits,
      isLoading: isEntryLoading,
      isFailed: preloadTask.isDetailFailed,
      statusMessage: entryStatusMessage,
      isVerifyingSignIn: presentationStyle == .direct && !allowsRequests
    ) {
      heroButtons
    }
  }

  private var heroCredits: [DetailHeroCredit] {
    let actors = viewModel.heroTopActors
    let cast = actors.isEmpty
      ? [] : [DetailHeroCredit(id: "cast", label: "主演", names: actors.compactMap(\.name).joined(separator: "、"))]
    return cast + viewModel.heroTopStaff.map {
      DetailHeroCredit(id: "crew:\($0.id)", label: $0.job, names: $0.names.joined(separator: "、"))
    }
  }

  /// 头部的一个跳转链接。只有一个时是按钮，两个起收进一个菜单。
  private struct HeroLink: Identifiable {
    enum ID { case tmdb, douban, source, library }
    let id: ID
    let title: String
    var isLoading = false
    /// 现在按下有没有作用。
    let isReady: Bool
    /// 查过但没有对应条目：按钮或菜单项留在原处，灰着。
    var isMissing = false
    let open: () -> Void

    var note: String? { isMissing ? "没有找到" : isLoading ? "正在查找" : nil }
  }

  private var heroLinks: [HeroLink] {
    var links: [HeroLink] = []
    if canJumpToTMDB {
      // 识别期间也能按，按下后等这次识别的结果。
      links.append(HeroLink(
        id: .tmdb, title: "TMDB", isLoading: isIdentifyingTMDB, isReady: allowsRequests && !isEntryLoading,
        open: openTMDB))
    }
    if !keepsReplacedSourceButtons {
      let douban = viewModel.doubanJumpButtonState
      if douban != .hidden {
        links.append(HeroLink(
          id: .douban, title: "豆瓣", isLoading: douban == .pending,
          isReady: douban == .ready && allowsRequests && !isEntryLoading, isMissing: douban == .unavailable,
          open: { if let target = viewModel.doubanJumpTarget { openLinkedDetail(target) } }))
      }
      // 来源条目：从 Bangumi / AniList 卡片进来时直接打开来源详情页，不随季切换。
      if let target = viewModel.sourceJumpTarget, let title = viewModel.sourceJumpButtonTitle {
        links.append(HeroLink(
          id: .source, title: title, isReady: allowsRequests && !isEntryLoading,
          open: { openLinkedDetail(target) }))
      }
    }
    if let libraryMovie, apiService.playbackAvailability.canReadMediaRows {
      links.append(HeroLink(
        id: .library, title: "媒体库", isReady: allowsRequests, open: { openLibraryDetail(libraryMovie) }))
    }
    // 还在查、没查到的也算在内：按钮不会消失，也不会中途在按钮和菜单之间切换。
    return links
  }

  @ViewBuilder
  private var heroLinkButtons: some View {
    let links = heroLinks
    if links.count > 1 {
      Menu {
        ForEach(links) { link in
          Button(action: link.open) {
            Text(link.title)
            if let note = link.note { Text(note) }
          }
          .disabled(!link.isReady)
        }
      } label: {
        HeroMenuLabel(systemImage: AppSymbol.link)
          .opacity(links.contains(where: \.isReady) ? 1 : 0.35)
      }
      .menuStyle(.button)
      .focused($focusedAuxiliaryHeader, equals: .links)
      .transition(.opacity)
      .accessibilityLabel("打开其他详情页")
      .accessibilityValue(
        links.contains(where: \.isReady) ? "" : (isEntryStillLoading || links.contains(where: \.isLoading) ? "加载中" : "不可用"))
    } else if let link = links.first {
      Button(action: link.open) {
        Label {
          Text(link.title)
        } icon: {
          LoadingIcon(systemImage: AppSymbol.link, isLoading: link.isLoading)
        }
        .foregroundStyle(link.isReady || isEntryLoading ? Color.primary : Color.secondary)
        .opacity(isEntryLoading && !link.isReady ? 0.35 : 1)
      }
      // TMDB 在加载期仍可聚焦，按下由 `openTMDB` 拦住；其他链接等能按了才接焦点。
      .disabled(!link.isReady && link.id != .tmdb)
      .focused($focusedAuxiliaryHeader, equals: .links)
      .accessibilityValue(
        link.isLoading || (!link.isReady && isEntryStillLoading) ? "加载中" : (link.isReady ? "" : "不可用"))
      // 换成另一个链接时旧的淡出、新的淡入，不在原按钮上改字。
      .id(link.id)
      .transition(.opacity)
    }
    if keepsReplacedSourceButtons, replacedSourceShowsTMDB, !canJumpToTMDB {
      // 来源页的 TMDB 按钮：只在替换后的首帧摆着，随即淡出，豆瓣或来源按钮在原位淡入。
      Button(action: {}) {
        Label("TMDB", systemImage: AppSymbol.link)
          .foregroundStyle(.primary)
          .opacity(isEntryLoading ? 0.35 : 1)
      }
      .disabled(true)
      .accessibilityHidden(true)
      .transition(.opacity)
    }
  }

  private func openLinkedDetail(_ target: MediaInfo) {
    guard allowsRequests, !isEntryLoading else { return }
    navigationCoordinator.push(
      target,
      loadingPosterURL: viewModel.detail.imageURLs(using: apiService).poster,
      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(for: viewModel.detail, using: apiService),
      ifCurrent: navigationCoordinator.sourceToken())
  }

  private func openLibraryDetail(_ movie: LibraryMovie) {
    guard allowsRequests else { return }
    let coordinator = apiService.sessionScope.playbackCoordinator
    guard coordinator.libraryMovieServer(movie) != nil else {
      coordinator.inform("媒体库已变更，请返回后重新打开")
      return
    }
    navigationCoordinator.push(movie)
  }

  /// 还没有 TMDB 编号，识别也没结束。
  private var isIdentifyingTMDB: Bool {
    let media = Self.heroTMDBTargetMedia(detail: viewModel.detail, card: preloadTask.partialMedia)
    let tmdbID = MediaIdentifier.validNumericIdentifier(preloadTask.tmdbTarget?.tmdb_id)
      ?? MediaIdentifier.validNumericIdentifier(preloadTask.tmdbId)
      ?? MediaIdentifier.validNumericIdentifier(media.tmdb_id)
    return tmdbID == nil && (!preloadTask.isTmdbRecognitionFinished || preloadTask.isOpenedDetailTMDBPending)
  }

  /// 完整详情有编号用完整详情，没有时卡片有编号才用卡片，两边都没有则按完整详情的片名识别；
  /// 选季通过 mappingMedia 借卡片的季。
  private func openTMDB() {
    guard allowsRequests, !isEntryLoading, tmdbJumpTask == nil else { return }
    let navigationSource = navigationCoordinator.sourceToken()
    let actionSource = MediaActionSource(
      coordinator: navigationCoordinator, token: navigationSource)
    let waitsForIdentification = isIdentifyingTMDB
    // 只有确实在等预载识别时才提前开启识别进度；已有预载目标或 TMDB 编号时不触发进度抖动。
    let attempt = waitsForIdentification
      ? mediaActionHandler.beginRecognition(source: actionSource)
      : nil
    tmdbJumpTask = Task {
      defer {
        tmdbJumpTask = nil
        if let attempt { mediaActionHandler.endRecognition(attempt) }
      }
      // 识别还没结束时等它的结果，不另起一次；按钮一直在转圈。
      if waitsForIdentification { await preloadTask.waitForTMDBIdentification() }
      guard !Task.isCancelled else { return }
      let targetMedia = Self.heroTMDBTargetMedia(
        detail: viewModel.detail, card: preloadTask.partialMedia)
      let target: MediaInfo?
      if let reused = Self.heroPreloadedJumpTarget(
        preloadedTarget: preloadTask.tmdbTarget,
        isBackendConfirmed: preloadTask.backendConfirmedTMDBTarget != nil,
        targetMedia: targetMedia)
      {
        target = reused
      } else if waitsForIdentification,
        preloadTask.isTMDBUnrecognized(
          for: viewModel.detail,
          season: .some(
            MediaActionHandler.mappingMedia(
              for: viewModel.detail, card: preloadTask.partialMedia
            ).season))
      {
        // 刚等完的识别已按当前片名、年份和类型确认没有匹配，直接提示。
        if attempt?.canPublish ?? true {
          mediaActionHandler.showTMDBNotFoundAlert = true
        }
        target = nil
      } else {
        // 编号直接在条目上时按条目身份处理并带来源；否则优先用预载编号，
        // 两边都没有时按完整详情的片名和年份识别（由 getTMDBJumpTarget 按需绑定 source 进度）。
        target = await mediaActionHandler.getTMDBJumpTarget(
          for: targetMedia,
          targetTmdbId: MediaIdentifier.validNumericIdentifier(preloadTask.tmdbId),
          useSharedMapping: !waitsForIdentification,
          mappingMedia: MediaActionHandler.mappingMedia(
            for: viewModel.detail, card: preloadTask.partialMedia),
          routeSourceSeason: MediaActionHandler.routeSourceSeason(
            for: viewModel.detail, card: preloadTask.partialMedia),
          source: actionSource,
          attempt: attempt
        )
      }
      if let target {
        let images = viewModel.detail.imageURLs(using: apiService)
        navigationCoordinator.push(
          target,
          loadingPosterURL: images.poster,
          sourcePosterSources: MediaDetailPlaceholderImage.posterSources(
            for: viewModel.detail, using: apiService),
          ifCurrent: navigationSource
        )
      }
    }
  }

  private var heroButtons: some View {
    heroActionRow {
      heroLinkButtons

      if canSearchResources {
        // 搜索资源、搜索字幕收进一个按钮的菜单；选哪种搜索后在二级菜单里选站点再搜，不用来回切换。
        Menu {
          Group {
            Menu {
              let waiting = viewModel.siteFilter.isWaitingForSites(for: .resource)
              Button {
                guard allowsRequests, !isEntryLoading else { return }
                guard case .sites(let sites) = viewModel.siteFilter.submission(for: .resource),
                  let request = mediaActionHandler.searchResourcesTarget(for: viewModel.detail, sites: sites)
                else { return }
                navigateFromSecondPage(to: request)
              } label: {
                Label(waiting ? "正在加载站点…" : "开始搜索", systemImage: AppSymbol.search)
              }
              .disabled(waiting || !viewModel.detail.hasResourceSearchTarget)
              // 多选：点站点不收起菜单，勾好再按「开始搜索」。
              SearchSiteSelectionMenuItems(viewModel: viewModel.siteFilter)
                .menuActionDismissBehavior(.disabled)
            } label: {
              Label {
                Text("搜索资源")
                Text(viewModel.siteFilter.siteButtonLabel)
              } icon: {
                Image(systemName: AppSymbol.search)
              }
            }
            if canSearchSubtitles {
              Menu {
                let waiting = viewModel.siteFilter.isWaitingForSites(for: .subtitle)
                Button {
                  guard allowsRequests, !isEntryLoading else { return }
                  guard case .sites(let sites) = viewModel.siteFilter.submission(for: .subtitle),
                    let request = mediaActionHandler.subtitleSearchRequest(for: viewModel.detail, sites: sites)
                  else { return }
                  navigateFromSecondPage(to: request)
                } label: {
                  Label(waiting ? "正在加载站点…" : "开始搜索", systemImage: AppSymbol.search)
                }
                .disabled(waiting)
                SearchSiteSelectionMenuItems(viewModel: viewModel.siteFilter)
                  .menuActionDismissBehavior(.disabled)
              } label: {
                Label {
                  Text("搜索字幕")
                  Text(viewModel.siteFilter.siteButtonLabel)
                } icon: {
                  Image(systemName: AppSymbol.searchSubtitles)
                }
              }
            }
          }
          // 加载期按钮仍可聚焦（与其他头部按钮一致），菜单项不可用。
          .disabled(!allowsRequests || isEntryLoading)
        } label: {
          HeroMenuLabel(systemImage: AppSymbol.search)
            .opacity(isEntryLoading ? 0.35 : 1)
        }
        .menuStyle(.button)
        .focused($focusedButton, equals: .search)
        .transition(.opacity)
        .accessibilityLabel("搜索")
        .accessibilityValue(isEntryStillLoading ? "加载中" : "")
      }

      // 没有订阅和搜索权限时始终提供第二页入口；TMDB 跳转不参与兜底判断。
      if shouldShowOtherInfo {
        let entry = contentEntry
        Button(action: enterContentPage) {
          Label {
            Text("其他信息")
          } icon: {
            LoadingIcon(systemImage: AppSymbol.details, isLoading: entry == .loading)
          }
          .foregroundColor(.primary)
          .opacity(entry == .ready ? 1 : 0.35)
        }
        .focused($focusedButton, equals: .otherInfo)
        .transition(.opacity)
        .accessibilityLabel("其他信息")
        .accessibilityValue(entry == .loading ? "加载中" : (entry == .unavailable ? "不可用" : ""))
      }

      /* 暂停 Hero 媒体库跳转。恢复时同步打开初始化中的 allowsLibraryJump。
      let libraryJumpState = viewModel.libraryJumpState
      if libraryJumpState != .hidden {
        // 已入库：打开媒体服务器 App（与媒体库页「跳转媒体库」同一个深链和图标）。
        // 首页带入库快照时首帧先给 pending，深链到了再可点，不在页面就绪后凭空出现。
        let libraryAppURL = libraryJumpState.url
        Button {
          guard allowsRequests, apiService.playbackAvailability.canReadMediaRows, !isEntryLoading, let libraryAppURL else { return }
          openURL(libraryAppURL) { accepted in
            if !accepted {
              notificationManager.show(message: MediaLibraryAppLink.openFailureMessage, type: .error)
            }
          }
        } label: {
          Image(systemName: AppSymbol.openInLibrary)
            .foregroundColor(libraryAppURL != nil ? .primary : .secondary)
            .opacity(isEntryLoading ? 0.35 : 1)
        }
        // 只有图标的按钮用正圆，系统默认是胶囊。
        .buttonBorderShape(.circle)
        .disabled(libraryAppURL == nil || isEntryLoading || !allowsRequests)
        .accessibilityLabel("跳转媒体库")
        .accessibilityValue(
          isEntryStillLoading || libraryJumpState == .pending
            ? "加载中" : (libraryJumpState == .unavailable ? "不可用" : ""))
        .transition(.opacity)
        .focused($focusedAuxiliaryHeader, equals: .library)
      }
      */
    }
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: heroButtonsAnimationKey)
    .onChange(of: subscriptionLabel, initial: true) { _, label in
      if !label.loading { viewModel.settleMovieButton() }
    }
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isEntryLoading)
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: preloadTask.fullDetail != nil)
    // 首帧按来源页摆好，推迟一轮主线程再换成本页的跳转按钮：同一轮改会和首帧合并，看不到动画。
    // 变化走上面的按钮动画。
    .onAppear {
      guard showsReplacedSourceButtons else { return }
      DispatchQueue.main.async { showsReplacedSourceButtons = false }
    }
    // 刚揭示按钮时布局已经确定，不回放隐藏期间的插入和让位动画。
    .transaction(value: settlingHeroButtons) {
      $0.animation = nil
      $0.disablesAnimations = true
    }
  }

  // MARK: - 分季订阅（使用预加载的 SubscribeSeasonViewModel）

  /// 预览时收起不可聚焦的分季占位及其行距，保留分季视图的加载任务。
  private func seasonSubscriptionSection(collapsed: Bool) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if let seasonVM = preloadTask.seasonViewModel {
        // 使用预加载的 SubscribeSeasonViewModel
        SubscribeSeasonContentView(
          viewModel: seasonVM,
          layout: .shelf,
          title: showContentPage ? "分季订阅" : nil,
          showBadges: showContentPage,
          loadsImages: true,
          seasonEntry: $requestsSeasonFocus,
          hostsSubscriptionActions: false,
          favoriteSeries: viewModel.favoriteTarget ?? viewModel.watchMarkTarget?.item,
          onSeasonTap: { season in
            let request = SubscribeSeasonRequest(
              mediaInfo: viewModel.detail,
              initialSeason: season.season_number,
              initialEpisodeGroup: seasonVM.selectedGroupId,
              seriesSource: viewModel.favoriteSeriesSource
            )
            navigateFromSecondPage(to: request)
          },
          onMoreTapped: {
            let request = SubscribeSeasonRequest(
              mediaInfo: viewModel.detail,
              initialSeason: nil,
              initialEpisodeGroup: seasonVM.selectedGroupId,
              seriesSource: viewModel.favoriteSeriesSource
            )
            navigateFromSecondPage(to: request)
          }
        )
      } else {
        // 分季信息尚在加载中
        FirstLoadIndicator(minHeight: nil)
          .padding()
      }
    }
    .frame(height: collapsed ? 0 : nil)
    .opacity(collapsed ? 0 : 1)
    .disabled(collapsed)
    .accessibilityHidden(collapsed)
    .id("seasonSubscriptionSection")
    .rowInsertion()
  }

  private func creditsSection(showsHeader: Bool) -> some View {
    DetailCreditsRow(
      cast: viewModel.actorsPaginator.items,
      crew: viewModel.uniqueDirectors,
      kind: creditKind,
      selection: $selectedCreditKind,
      castTail: viewModel.shelfTail(for: viewModel.actorsPaginator),
      showsHeader: showsHeader,
      loadMoreCast: { await viewModel.actorsPaginator.loadMore($0) },
      onRetryCast: { viewModel.retryShelf(viewModel.actorsPaginator) },
      onOpen: { navigateFromSecondPage(to: $0) }
    )
  }

  /// 豆瓣「短评 / 影评」区块：顶部胶囊切换分类，下面是当前分类的横向卡片。
  /// 入口条件（版本 / 媒体类型 / 能否解析出豆瓣条目）不满足时整块不渲染，也不会发请求。
  @ViewBuilder
  private func doubanDiscussionSection(showsHeader: Bool) -> some View {
    if showsDoubanDiscussionSection {
      let kind = viewModel.doubanDiscussionKind
      let paginator = viewModel.doubanPaginator(for: kind)
      VStack(alignment: .leading, spacing: 0) {
        if showsHeader {
          // 与推荐页货架同一个选择器：焦点从上下相邻行移进来时落到当前选中的分类上。
          HStack(spacing: 20) {
            ShelfPicker(
              items: DoubanDiscussionEntry.Kind.allCases,
              selection: Binding(
                get: { viewModel.doubanDiscussionKind },
                set: { if let option = $0 { viewModel.selectDoubanDiscussion(option) } }
              ),
              title: { viewModel.doubanChipTitle(for: $0) }
            )
            // 换季识别新条目期间，评论行还挂着上一季的内容，用转圈图标提示正在识别新一季。
            if viewModel.isResolvingDoubanSource {
              SizedProgressView(diameter: Self.doubanResolveIndicatorSize)
                .accessibilityLabel("正在加载这一季的豆瓣评论")
            }
          }
          .font(.callout)
          .padding(.leading, 81)
          .transition(.opacity.combined(with: .move(edge: .bottom)))
        }

        ScrollViewReader { proxy in
          FocusedCardScrollView(inset: 81) {
            HStack(spacing: 40) {
              if paginator.items.isEmpty {
                // 加载中 / 失败 / 为空共用同一个状态卡，状态变化时焦点不丢。
                let status = doubanStatus(kind: kind, state: viewModel.doubanRowState(for: kind))
                ShelfStatusCard(
                  status: status,
                  size: CGSize(
                    width: DoubanDiscussionCard.cardWidth, height: DoubanDiscussionCard.cardHeight),
                  emptyIcon: AppSymbol.noComments, failedEmphasis: true, focusStyle: .button
                )
                  .focused($focusedDiscussionId, equals: Self.doubanStatusFocusID)
                if case .failed = status {
                  Button {
                    // 先把焦点交给状态卡：按下后按钮随即消失，焦点不能跟着掉出本区块。
                    focusedDiscussionId = Self.doubanStatusFocusID
                    viewModel.retryDoubanDiscussion()
                  } label: {
                    Label("重试", systemImage: AppSymbol.retry)
                  }
                }
              } else {
                FocusShelfCards(
                  items: paginator.items, anchorID: focusedDiscussionId ?? discussionAnchorId,
                  width: DoubanDiscussionCard.cardWidth
                ) { _, entry in
                  DoubanDiscussionCard(
                    entry: entry,
                    avatarURL: apiService.getDoubanCommentAvatarImageUrl(entry.avatar),
                    onTap: { selectedDoubanDiscussion = entry }
                  )
                  .focused($focusedDiscussionId, equals: entry.id)
                }
                if viewModel.doubanIsLoadingMore(for: kind) {
                  RowLoadingTail(height: DoubanDiscussionCard.cardHeight, footerHeight: 0)
                } else if viewModel.doubanHasError(for: kind) {
                  // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
                  ShelfRetryTail(height: DoubanDiscussionCard.cardHeight, footerHeight: 0) {
                    // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
                    if let lastId = paginator.items.last?.id {
                      focusedDiscussionId = lastId
                    }
                    viewModel.retryDoubanDiscussionNextPage()
                  }
                }
              }
            }
            .padding(.horizontal, 81)
            // 锚点包含左右内边距：滚回开头时保留 81pt 左边距，不让第一张卡贴着屏幕左边。
            .id(Self.doubanRowStartID)
            .padding(.top, 30)
            .padding(.bottom, 40)
          }
          .scrollClipDisabled()
          .focusSection()
          // 切换分类后从头展示，避免沿用上一类的横向滚动位置。
          .onChange(of: kind) { _, _ in
            discussionAnchorId = nil
            proxy.scrollTo(Self.doubanRowStartID, anchor: .leading)
          }
        }
        // 同演员行：滑入中的胶囊画在卡片下面，不挡卡片。
        .zIndex(2)
        .onChange(of: focusedDiscussionId) { _, newId in
          guard let newId, newId != Self.doubanStatusFocusID else { return }
          discussionAnchorId = newId
          Task { await viewModel.doubanPaginator(for: kind).loadMore(newId) }
        }
        // 焦点停在状态卡上时内容到了：把焦点交给第一张卡，状态卡被移除时焦点不会跳出本区块。
        .onChange(of: paginator.items.first?.id) { _, firstId in
          guard let firstId, focusedDiscussionId == Self.doubanStatusFocusID else { return }
          focusedDiscussionId = firstId
        }
      }
      .rowInsertion()
    }
  }

  private func doubanStatus(
    kind: DoubanDiscussionEntry.Kind, state: DoubanDiscussionRowState
  ) -> ShelfStatusCard.Status {
    switch state {
    case .failed: return .failed(kind.failureText)
    case .empty: return .empty(kind.emptyText)
    case .idle, .loading, .ready: return .loading("正在加载\(kind.title)…")
    }
  }

  @ViewBuilder
  private func recommendationsSection(showsHeader: Bool) -> some View {
    DetailMediaShelf(
      title: viewModel.recommendationsShelfTitle,
      paginator: viewModel.recommendPaginator,
      subscriptionHandler: subscriptionHandler,
      tail: viewModel.shelfTail(for: viewModel.recommendPaginator),
      onRetry: { viewModel.retryShelf(viewModel.recommendPaginator) },
      showsHeader: showsHeader,
      imageConfigurationIdentity: apiService.imageConfigurationIdentity,
      onTap: { navigateToMediaFromSecondPage($0) }
    )
  }

  /// 豆瓣推荐：与「类似」同一种货架，放在「TMDB推荐」上面。条目由详情页解析，设置里可以单独关闭。
  @ViewBuilder
  private func doubanRecommendationsSection(showsHeader: Bool) -> some View {
    if viewModel.hasDoubanRecommendations {
      DetailMediaShelf(
        title: "豆瓣推荐",
        paginator: viewModel.doubanRecommendPaginator,
        subscriptionHandler: subscriptionHandler,
        tail: viewModel.shelfTail(for: viewModel.doubanRecommendPaginator),
        onRetry: { viewModel.retryShelf(viewModel.doubanRecommendPaginator) },
        showsHeader: showsHeader,
        imageConfigurationIdentity: apiService.imageConfigurationIdentity,
        onTap: { navigateToMediaFromSecondPage($0) }
      )
    }
  }

  /// 来源推荐（Bangumi / AniList）：与「豆瓣推荐」同一种货架，放在豆瓣推荐下面、「TMDB推荐」上面。
  /// 只在从 Bangumi / AniList 卡片打开的页面出现，不受豆瓣开关控制，也不随季切换。
  @ViewBuilder
  private func sourceRecommendationsSection(showsHeader: Bool) -> some View {
    if viewModel.hasSourceRecommendations, let title = viewModel.sourceRecommendationsShelfTitle {
      DetailMediaShelf(
        title: title,
        paginator: viewModel.sourceRecommendPaginator,
        subscriptionHandler: subscriptionHandler,
        tail: viewModel.shelfTail(for: viewModel.sourceRecommendPaginator),
        onRetry: { viewModel.retryShelf(viewModel.sourceRecommendPaginator) },
        showsHeader: showsHeader,
        imageConfigurationIdentity: apiService.imageConfigurationIdentity,
        onTap: { navigateToMediaFromSecondPage($0) }
      )
    }
  }

  @ViewBuilder
  private func similarSection(showsHeader: Bool) -> some View {
    DetailMediaShelf(
      title: "类似",
      paginator: viewModel.similarPaginator,
      subscriptionHandler: subscriptionHandler,
      tail: viewModel.shelfTail(for: viewModel.similarPaginator),
      onRetry: { viewModel.retryShelf(viewModel.similarPaginator) },
      showsHeader: showsHeader,
      imageConfigurationIdentity: apiService.imageConfigurationIdentity,
      onTap: { navigateToMediaFromSecondPage($0) }
    )
  }
}
