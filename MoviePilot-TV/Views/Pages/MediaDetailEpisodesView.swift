import SwiftUI

/// 详情页「剧集」行：行头选季（和剧集组），下面是这一季的单集卡片。
/// 应用内播放可用时，能播的集按下即播，其余的打开单集面板；长按总是打开单集面板，播放、试看和取消试看都在里面。
struct MediaDetailEpisodesView: View {
  @EnvironmentObject private var apiService: APIService
  let media: MediaInfo
  let tmdbID: Int
  let subscriptionSeasons: SubscribeSeasonViewModel?
  /// 按集播放和试看；没有应用内播放时为 nil，按下单集只看简介。
  let playback: EpisodePlaybackSource?
  /// TMDB 跳转指定的默认顺序季号。
  var initialSeason: Int? = nil
  /// 默认显示的季和停在哪一集（看过的剧停在接着看的那一集），见 `MediaDetailViewModel.episodeRowHint`。
  var rowHint: EpisodeRowHint? = nil
  /// 详情页「继续播放」指向服务器上还没有的下一集时，请本行打开那一集的面板。
  var panelRequest: EpisodePanelRequest? = nil
  /// 「继续播放」用的默认顺序季目录（`MediaDetailViewModel.episodeSeasons`）：有时本行按它显示季，两边看到的季一样。
  var defaultSeasons: [TmdbSeason]? = nil
  var onDefaultSeasonsLoaded: (([TmdbSeason]) -> Void)? = nil
  /// 入库查询还没结束时，展开页也需要知道应该继续查。
  var seriesSource = SubscribeSeasonRequest.FavoriteSeries.known(nil)
  var showsSeasonPanel = true
  var separateSeason: WatchMarkTarget?
  let allowsRequests: Bool
  let isContentVisible: Bool
  /// 第一页底部只露出卡片：本行是第二页首行时，行头在翻到第二页后才出现，与其他行一致。
  let showsHeader: Bool
  let onExpand: (MediaEpisodeGridRequest) -> Void
  /// 当前季变化时通知详情页：豆瓣评论和豆瓣推荐要按新季重新解析。
  var onSeasonChange: ((Int?) -> Void)? = nil
  /// 本行是否报不出默认顺序的季号（见 `EpisodeBrowser.cannotReportSeason`）：详情页据此决定豆瓣按钮还等不等季号。
  var onCannotReportSeasonChange: ((Bool) -> Void)? = nil

  var body: some View {
    if let subscriptionSeasons {
      SharedEpisodeGroupView(seasons: subscriptionSeasons) { groupID in
        shelf(groupID: groupID, groupMenu: nil, catalog: subscriptionSeasons.episodeGroupCatalog) {
          subscriptionSeasons.selectedGroupId = ""
        }
      }
    } else {
      LocalEpisodeGroupView(apiService: apiService, tmdbID: tmdbID, isActive: allowsRequests && isContentVisible) {
        groupID, groupMenu, catalog in
        shelf(groupID: groupID, groupMenu: groupMenu, catalog: catalog) { groupMenu.selection.wrappedValue = "" }
      }
    }
  }

  private func shelf(
    groupID: String?, groupMenu: EpisodeGroupMenu?, catalog: EpisodeGroupCatalog, showDefaultSeasons: @escaping () -> Void
  ) -> some View {
    EpisodeBrowser(
      media: media, tmdbID: tmdbID, groupID: groupID, groupMenu: groupMenu,
      catalog: catalog, allowsRequests: allowsRequests, seasonMarkActive: allowsRequests && isContentVisible,
      playback: playback,
      trial: apiService.sessionScope.episodeTrial,
      layout: .shelf(showsHeader: showsHeader, onExpand: onExpand),
      initialSeason: groupID == nil ? initialSeason : nil,
      rowHint: rowHint,
      panelRequest: panelRequest,
      defaultSeasons: defaultSeasons,
      onDefaultSeasonsLoaded: onDefaultSeasonsLoaded,
      seriesSource: seriesSource,
      hasSeasonPanel: showsSeasonPanel && subscriptionSeasons != nil,
      separateSeason: separateSeason,
      showDefaultSeasons: showDefaultSeasons,
      onSeasonChange: onSeasonChange,
      onCannotReportSeasonChange: onCannotReportSeasonChange
    )
  }
}

struct MediaEpisodeGridView: View {
  @EnvironmentObject private var apiService: APIService
  let request: MediaEpisodeGridRequest
  let imageLifecycle: PageImageLifecycle
  let allowsRequests: Bool
  @State private var lookedUpSeries: FavoriteTarget?

  var body: some View {
    LocalEpisodeGroupView(
      apiService: apiService,
      tmdbID: request.tmdbID, isActive: allowsRequests,
      initialGroupID: request.initialEpisodeGroup
    ) { groupID, groupMenu, catalog in
      EpisodeBrowser(
        media: request.mediaInfo, tmdbID: request.tmdbID, groupID: groupID, groupMenu: groupMenu,
        catalog: catalog, allowsRequests: allowsRequests, seasonMarkActive: allowsRequests,
        playback: request.playback,
        trial: apiService.sessionScope.episodeTrial,
        layout: .grid(imageLifecycle),
        initialSeason: groupID == request.initialEpisodeGroup ? request.initialSeason : nil,
        initialEpisodeOffset: groupID == request.initialEpisodeGroup ? request.initialEpisodeOffset : nil,
        defaultSeasons: request.defaultSeasons,
        seriesSource: resolvedSource
      )
    }
    .task(id: allowsRequests) {
      guard allowsRequests, case .lookup = request.seriesSource else { return }
      let target = await apiService.sessionScope.favorites.favoriteSeries(for: request.mediaInfo, source: request.seriesSource)
      guard !Task.isCancelled else { return }
      lookedUpSeries = target
    }
  }

  private var resolvedSource: SubscribeSeasonRequest.FavoriteSeries {
    if case .lookup = request.seriesSource { return .known(lookedUpSeries) }
    return request.seriesSource
  }
}

/// 详情页沿用分季订阅的剧集组选择。两行共享季表，单集请求可独立进行。
private struct SharedEpisodeGroupView<Content: View>: View {
  @ObservedObject var seasons: SubscribeSeasonViewModel
  let content: (String?) -> Content

  var body: some View {
    content(trimmedNonEmpty([seasons.selectedGroupId]))
  }
}

/// 没有分季订阅时，剧集组由本行自己查询和选择。
private struct LocalEpisodeGroupView<Content: View>: View {
  @ObservedObject private var apiService: APIService
  let tmdbID: Int
  let isActive: Bool
  let content: (String?, EpisodeGroupMenu, EpisodeGroupCatalog) -> Content

  @State private var catalog: EpisodeGroupCatalog
  @State private var selectedGroupID: String

  init(
    apiService: APIService, tmdbID: Int, isActive: Bool, initialGroupID: String? = nil,
    content: @escaping (String?, EpisodeGroupMenu, EpisodeGroupCatalog) -> Content
  ) {
    self.apiService = apiService
    _catalog = State(initialValue: EpisodeGroupCatalog(apiService: apiService))
    self.tmdbID = tmdbID
    self.isActive = isActive
    self.content = content
    _selectedGroupID = State(initialValue: initialGroupID ?? "")
  }

  var body: some View {
    let session = apiService.sessionSnapshot()
    content(
      trimmedNonEmpty([selectedGroupID]),
      EpisodeGroupMenu(catalog: catalog, selection: $selectedGroupID),
      catalog
    )
    .task(id: isActive ? catalog.loadKey(session: session) : nil) {
      guard isActive, apiService.isSessionUnchanged(from: session) else { return }
      try? await catalog.load(tmdbID: tmdbID, apiService: apiService)
    }
  }
}

private enum EpisodeLoadState<Value> {
  case loading
  case failed(String)
  case loaded(Value)
}

/// 行头右侧的控件。
private enum EpisodeHeaderControl: Hashable {
  case page, seasonRetry, availabilityRetry, seasonMark, group, expand
}

private enum EpisodeBrowserLayout {
  case shelf(showsHeader: Bool, onExpand: (MediaEpisodeGridRequest) -> Void)
  case grid(PageImageLifecycle)

  func episodePages(count: Int) -> [Range<Int>] {
    switch self {
    case .shelf: DetailPageRanges.episodeShelf(count: count)
    case .grid: DetailPageRanges.ranges(count: count, size: 100)
    }
  }
}

private struct EpisodeBrowser: View {
  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var notificationManager: NotificationManager
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  let media: MediaInfo
  let tmdbID: Int
  let groupID: String?
  let groupMenu: EpisodeGroupMenu?
  let catalog: EpisodeGroupCatalog
  let allowsRequests: Bool
  /// 翻回首屏时保留剧集行和预载结果，取消尚未发出的观看标记。
  let seasonMarkActive: Bool
  /// 按集播放和试看；nil 时按下单集只看简介。
  let playback: EpisodePlaybackSource?
  /// 卡片和单集面板跟着试看进度变化。
  @ObservedObject var trial: EpisodeTrialService
  let layout: EpisodeBrowserLayout
  var initialSeason: Int? = nil
  var initialEpisodeOffset: Int? = nil
  /// 默认显示的季和停在哪一集，只用于默认顺序（剧集组的季号不同）。只在用户还没碰过本行时采用（见 `appliedHint`）。
  var rowHint: EpisodeRowHint? = nil
  /// 请本行打开某一集的面板（默认顺序下）：先换到那一季，集列表到了再打开。
  var panelRequest: EpisodePanelRequest? = nil
  /// 默认顺序的季目录（和「继续播放」用的同一份）；有时优先用它，不再自己补读季列表。
  var defaultSeasons: [TmdbSeason]? = nil
  var onDefaultSeasonsLoaded: (([TmdbSeason]) -> Void)? = nil
  var seriesSource = SubscribeSeasonRequest.FavoriteSeries.known(nil)
  var hasSeasonPanel = false
  var separateSeason: WatchMarkTarget?
  @State private var resolvedSeason: (child: FavoriteChild, target: WatchMarkTarget)?
  /// 切回默认分季（不选剧集组）：`panelRequest` 指的是默认顺序里的集，选着剧集组时先切回来。
  var showDefaultSeasons: (() -> Void)? = nil
  /// 当前季变化时通知外面（详情页用它重新解析豆瓣条目）。
  var onSeasonChange: ((Int?) -> Void)? = nil
  /// `cannotReportSeason` 变化时通知外面。
  var onCannotReportSeasonChange: ((Bool) -> Void)? = nil

  @State private var storedGroup = GroupState(id: nil)
  /// 等集列表到了再打开面板的那一集。
  @State private var pendingPanel: EpisodeRowHint?
  /// 选着剧集组时来的 `panelRequest`：切回默认分季后再打开。
  @State private var panelAfterGroupReset: EpisodeRowHint?
  /// 横排已采用的默认位置。顶部「继续播放」始终使用最新的观看进度。
  @State private var appliedHint: EpisodeRowHint?
  @FocusState private var focus: EpisodeRowFocus?
  @FocusState private var focusedSeason: Int?
  @FocusState private var focusedHeaderControl: EpisodeHeaderControl?
  /// 这一行的实例身份。同一部剧的货架行和展开的剧集页是两个实例，焦点只能交回起播的那一个。
  @State private var focusOwnerID = UUID()
  /// 播放结束后等着补写焦点的那一集（见 `playbackFocusReturn`）。
  @State private var focusRestore = PlaybackFocusRestore<EpisodeRowFocus>()
  /// 打开着单集面板的那一集。面板由本行弹出，内容随本行的播放状态和试看进度实时变化。
  @State private var panelEpisode: MoviePilotEpisode?
  @State private var panelRead: EpisodePanelRead?
  /// 起播时的复核只找到了按号候选，等全屏准备界面退场后再展示。
  @State private var pendingConfirmation: (
    episode: MoviePilotEpisode, context: EpisodePlaybackContext, availability: EpisodeAvailability,
    candidates: [EpisodeFileCandidate]
  )?
  /// 面板关掉后要做的事：全屏播放器不能叠在面板上起播，先关面板再播。
  @State private var afterPanelDismiss: (() -> Void)?
  @State private var streamOffer: TrialStreamClient.Offer?
  @State private var streamReturnEpisode: MoviePilotEpisode?
  /// 按下「试看」到服务给出结果之间的集（试看键），期间再按不重复发起。
  @State private var startingTrials: Set<String> = []
  /// 试看时发现自动添加的试看规则组被删了，弹窗说明一次。
  @State private var showsTrialGroupDeletedAlert = false
  /// 按下「取消试看」到服务给出结果之间的试看订阅。
  @State private var cancellingTrials: Set<Int> = []

  private struct GroupState {
    let id: String?
    var loadedSeasons: [TmdbSeason]?
    var seasonLoad: EpisodeLoadState<Void>?
    var seasonRetry = 0
    /// 用户选季、翻页或首次聚焦单集后确定的季。自动定位到续播集不算用户选择。
    var selectedSeason: Int?
    var episodeStates: [Int: EpisodeLoadState<[MoviePilotEpisode]>] = [:]
    var episodeRetries: [Int: Int] = [:]
    var episodePageOffsets: [Int: Int] = [:]
    var availability: [Int: SeasonAvailability] = [:]
    var discs: [Int: DiscInventory] = [:]
    var availabilityRetries: [Int: Int] = [:]
    /// 后台补查查到新结果的次数：变了就重读播放状态，不强制重读服务器。
    var availabilityUpdates = 0
    var recheck: (episode: MoviePilotEpisode, file: ServerFileRef?)?
  }

  /// 一季每集能不能播。`source` 变了（入库条目、应用内播放开关）就作废重查。
  private struct SeasonAvailability {
    let source: EpisodePlaybackSource
    /// nil 表示第一次查、还没有结果。
    var results: [MoviePilotEpisode.ID: EpisodeAvailability]?
    /// 能播的集在服务器上的文件时长（秒），TMDB 没给时长时用来补上。
    var serverRuntimes: [MoviePilotEpisode.ID: Double] = [:]
    var combinedLabels: [MoviePilotEpisode.ID: String] = [:]
    var candidates: [Int: [EpisodeFileCandidate]] = [:]
    var canSupplementEpisodes = false
    /// 看过一部分的集看到了哪里（0…1），卡片上画已播放进度条。
    var watchProgress: [MoviePilotEpisode.ID: Double] = [:]
    /// 应用内播放不可用（版本不支持、设置里关了、没有能播放的服务器）：不显示播放和试看。
    var isOffered = true
    /// 重查期间沿用上次的结果，按钮显示加载中，焦点不跳。
    var load = PlaybackPanelLoad.ready
    var pendingFiles = PendingEpisodeFiles()
    var issues = EpisodeReadIssues()
    /// 上次查询用的重试次数：重试次数变大时强制重读服务器。
    var retry = 0
  }

  // 切换剧集组时只更换数据，不重建剧集组按钮，保留遥控器焦点。
  private var group: GroupState {
    get { storedGroup.id == groupID ? storedGroup : GroupState(id: groupID) }
    nonmutating set { storedGroup = newValue }
  }

  private struct SeasonRequest: Equatable {
    let groupID: String?
    let retry: Int
    let session: APIServiceSessionSnapshot
  }

  private struct EpisodeRequest: Equatable {
    let groupID: String?
    let season: Int?
    let retry: Int
    let session: APIServiceSessionSnapshot
  }

  private struct AvailabilityRequest: Equatable {
    let transferNames: [String]
    let groupID: String?
    let season: Int
    let episodeCount: Int
    let episodeRetry: Int
    let retry: Int
    let update: Int
    let source: EpisodePlaybackSource
    let session: APIServiceSessionSnapshot
  }

  // MARK: 季

  private var detailSeasons: [TmdbSeason] {
    guard groupID == nil else { return [] }
    return MediaDetailEpisodeSeasons.selectable(media.season_info ?? [])
  }

  private var needsSeasonLookup: Bool {
    groupID != nil || (defaultSeasons == nil && MediaDetailEpisodeSeasons.needsLookup(detailSeasons, media: media))
  }

  private var seasons: [TmdbSeason] {
    if let groupID {
      return MediaDetailEpisodeSeasons.selectable(catalog.seasonsByGroup[groupID] ?? [])
    }
    return defaultSeasons ?? group.loadedSeasons ?? detailSeasons
  }

  /// 本行报不出默认顺序的季号：选着剧集组，或季目录已有结论（读完或读失败）却没有一季可选。
  /// 季目录还在读、或会话未就绪还没开始读时不算，之后仍可能报上来。
  private var cannotReportSeason: Bool {
    guard groupID == nil else { return true }
    guard seasonNumber == nil else { return false }
    guard needsSeasonLookup else { return true }
    switch group.seasonLoad {
    case .loaded, .failed: return true
    case .loading, nil: return false
    }
  }

  private var defaultMenuSeasons: [TmdbSeason]? {
    let defaults = groupID == nil ? seasons : defaultSeasons ?? MediaDetailEpisodeSeasons.selectable(media.season_info ?? [])
    return MediaDetailEpisodeSeasons.needsLookup(defaults, media: media) ? nil : defaults
  }

  private var showsSupplementalSeasonRetry: Bool {
    guard !detailSeasons.isEmpty, groupID != nil || defaultSeasons == nil else { return false }
    switch group.seasonLoad {
    case .failed: return true
    case .loaded: return MediaDetailEpisodeSeasons.needsLookup(seasons, media: media)
    case .loading, nil: return false
    }
  }

  private var seasonOptions: [EpisodeSeasonOption] {
    seasons.compactMap { season in
      season.season_number.map { EpisodeSeasonOption(id: $0, title: seasonName(season, number: $0), number: $0) }
    }
  }

  private var seasonNumber: Int? {
    MediaDetailEpisodeSeasons.current(
      selected: group.selectedSeason ?? initialSeason,
      preferred: groupID == nil ? media.season ?? appliedHint?.season : nil,
      available: seasons.compactMap(\.season_number)
    )
  }

  /// 要打开面板的那一集所在季的集列表到了没有。
  private var pendingPanelLoaded: Bool {
    guard let hint = pendingPanel, case .loaded = group.episodeStates[hint.season] else { return false }
    return true
  }

  /// 要打开面板的那一集打不开了：那一季的集列表读失败，或全部季读完了也没有那一季。
  private var pendingPanelUnreachable: Bool {
    guard let hint = pendingPanel else { return false }
    if case .failed? = group.episodeStates[hint.season] { return true }
    switch group.seasonLoad {
    case .loaded?, .failed?: return !seasons.contains { $0.season_number == hint.season }
    default: return false
    }
  }

  /// 换到 `hint` 那一季，集列表到了打开那一集的面板。
  private func presentEpisode(_ episode: MoviePilotEpisode) {
    panelRead = EpisodePanelRead(apiService.sessionScope.playbackCoordinator.beginPanelRead())
    panelEpisode = episode
  }

  private func openPanel(_ hint: EpisodeRowHint) {
    if seasonNumber != hint.season { group.selectedSeason = hint.season }
    pendingPanel = hint
    openPendingPanel()
  }

  private func openPendingPanel() {
    guard let hint = pendingPanel, case .loaded(let episodes) = group.episodeStates[hint.season] else { return }
    // 集列表到了：找得到就打开，找不到（列表变了）就作罢，不留着等以后突然弹出来。
    pendingPanel = nil
    if let episode = hint.episode(in: episodes) { presentEpisode(episode) }
  }

  /// 本行要停的那一集（提示指向的、在当前显示的季里的那一集）。
  private var hintedEpisode: MoviePilotEpisode? {
    guard groupID == nil, let hint = appliedHint, hint.season == seasonNumber,
      case .loaded(let episodes) = displayState(for: hint.season)
    else { return nil }
    return hint.episode(in: episodes)
  }

  private func seasonName(_ season: TmdbSeason, number: Int) -> String {
    if groupID != nil, let name = trimmedNonEmpty([season.name]) {
      return SeasonDisplayFormatter.localizedLabel(name)
    }
    return SeasonDisplayFormatter.name(seasonNumber: number, rawName: season.name)
  }

  // MARK: 行内容

  /// 当前季的全部单集，或还没有单集时的状态。
  private enum RowContent {
    case episodes([MoviePilotEpisode])
    case status(ShelfStatusCard.Status, retry: (() -> Void)?)
  }

  /// 切组的第一帧早于加载任务。仅用同组、同季的有效缓存布置卡片和续播锚点。
  private func displayState(for season: Int) -> EpisodeLoadState<[MoviePilotEpisode]>? {
    let state = group.episodeStates[season]
    switch state {
    case .loaded, .failed: return state
    case .loading, nil:
      guard allowsRequests, apiService.isSessionUnchanged(from: catalog.owner),
        group.episodeRetries[season, default: 0] == 0,
        let cached = apiService.cachedTmdbEpisodes(tmdbID: tmdbID, season: season, episodeGroup: groupID)
      else { return state }
      return .loaded(MoviePilotEpisode.list(cached, season: season))
    }
  }

  private var rowContent: RowContent {
    guard let seasonNumber else {
      switch group.seasonLoad {
      case .failed(let message):
        return .status(.failed(message), retry: retrySeasonList)
      case .loaded:
        return .status(.empty("暂无分季信息"), retry: retrySeasonList)
      case .loading, nil:
        return .status(.loading("正在加载分季信息…"), retry: nil)
      }
    }
    let retry = { group.episodeRetries[seasonNumber, default: 0] += 1 }
    switch displayState(for: seasonNumber) {
    case .loaded(let episodes) where !episodes.isEmpty:
      return .episodes(episodes)
    case .loaded:
      // MoviePilot 读 TMDB 失败时也返回空列表，给一个重试入口。
      return .status(.empty("暂未取得剧集信息"), retry: retry)
    case .failed(let message):
      return .status(.failed(message), retry: retry)
    case .loading, nil:
      return .status(.loading("正在加载剧集…"), retry: nil)
    }
  }

  /// 当前页的内容。
  private var pageContent: EpisodeShelfContent {
    switch rowContent {
    case .episodes(let episodes): .episodes(visibleEpisodes(episodes))
    case .status(let status, let retry): .status(status, retry: retry)
    }
  }

  /// 行头右边是否真有可聚焦控件；条件与行头渲染共用，门禁和画面不会不一致。
  private var hasFocusableHeaderControls: Bool {
    showsEpisodePagePicker || showsSupplementalSeasonRetry || showsAvailabilityRetry
      || groupMenu?.isVisible == true || showsExpandButton || seasonMarkTarget != nil
  }

  private var showsEpisodePagePicker: Bool {
    guard seasonNumber != nil, case .episodes(let episodes) = rowContent else { return false }
    return layout.episodePages(count: episodes.count).count > 1
  }

  private var showsAvailabilityRetry: Bool {
    guard let seasonNumber, let state = currentAvailability(season: seasonNumber) else { return false }
    return state.results?.values.contains(where: \.canRetryLibraryRead) == true
  }

  private func episodePage(count: Int, season: Int) -> Range<Int> {
    let hintedOffset = hintedEpisode.flatMap { $0.seasonNumber == season ? $0.index : nil }
    let initialOffset = season == initialSeason ? initialEpisodeOffset : nil
    return DetailPageRanges.page(
      containing: group.episodePageOffsets[season] ?? initialOffset ?? hintedOffset ?? 0, in: layout.episodePages(count: count))
  }

  private func visibleEpisodes(_ episodes: [MoviePilotEpisode]) -> ArraySlice<MoviePilotEpisode> {
    guard let seasonNumber else { return episodes[...] }
    return episodes[episodePage(count: episodes.count, season: seasonNumber)]
  }

  private var showsExpandButton: Bool {
    let loadedCount: Int
    if case .episodes(let episodes) = rowContent {
      loadedCount = episodes.count
    } else {
      loadedCount = 0
    }
    return MediaDetailEpisodeSeasons.canExpand(seasons: seasons, loadedEpisodeCount: loadedCount)
  }

  var body: some View {
    let session = apiService.sessionSnapshot()
    let requestedSeason = seasonNumber
    let markRequest = seasonMarkRequest
    // 选着自定义剧集组时 seasonNumber 是组内序号，不是豆瓣季号：这时报 nil（详情页会忽略），
    // 切回默认编排时 nil → 真实季号会再触发一次，即使季号数字没变也不会漏报。
    let reportedSeason = groupID == nil ? requestedSeason : nil
    let availabilityRequest = allowsRequests ? makeAvailabilityRequest(session: session) : nil
    Group {
      switch layout {
      case .grid(let imageLifecycle):
        expandedGrid(imageLifecycle: imageLifecycle)
      case .shelf(let showsHeader, let onExpand):
        EpisodeShelf(
          seasons: seasonOptions, season: seasonNumber, content: pageContent, groupID: groupID,
          hintedEpisodeID: hintedEpisode?.id, seasonChipLimit: groupMenu == nil ? .standard : .crowdedShelf,
          showsHeader: showsHeader, hasControls: hasFocusableHeaderControls,
          focus: $focus, focusedSeason: $focusedSeason,
          onSelectSeason: { group.selectedSeason = $0 },
          onBrowse: { if group.selectedSeason != $0.seasonNumber { group.selectedSeason = $0.seasonNumber } }
        ) { episodeOffset in
          shelfControls(episodeOffset: episodeOffset, onExpand: onExpand)
        } card: { episode, loadsImage in
          episodeCard(episode, stillSize: EpisodeCardLayout.stillSize, loadsImage: loadsImage)
        }
      }
    }
    .task(id: markRequest) {
      guard let markRequest else { resolvedSeason = nil; return }
      let target = await SessionOperation.$isBackground.withValue(true) {
        await apiService.sessionScope.watchMarks.resolveSeason(markRequest)
      }
      guard !Task.isCancelled, canPublish(session) else { return }
      resolvedSeason = target.map { (markRequest, $0) }
    }
    .task(id: allowsRequests && needsSeasonLookup
      ? SeasonRequest(groupID: groupID, retry: group.seasonRetry, session: session) : nil) {
      await loadSeasonsIfNeeded(session: session)
    }
    .task(
      id: allowsRequests ? EpisodeRequest(
        groupID: groupID,
        season: requestedSeason,
        retry: requestedSeason.map { group.episodeRetries[$0, default: 0] } ?? 0,
        session: session
      ) : nil
    ) {
      await loadEpisodesIfNeeded(season: requestedSeason, session: session)
    }
    .task(id: allowsRequests && playback != nil && apiService.backendVersion.confirmed != nil) {
      if allowsRequests, playback != nil { await trial.prepareAvailability(retry: true) }
    }
    .task(id: availabilityRequest) {
      await loadAvailability(availabilityRequest)
    }
    .task(id: availabilityRequest) {
      guard let request = availabilityRequest, canPublish(request.session) else { return }
      let coordinator = apiService.sessionScope.playbackCoordinator
      group.discs[request.season] = coordinator.cachedDiscs(for: media, season: request.season, group: groupID)
      await coordinator.loadDiscHints(for: media, season: request.season, group: groupID)
      guard !Task.isCancelled, request == availabilityRequest, canPublish(request.session) else { return }
      group.discs[request.season] = coordinator.cachedDiscs(for: media, season: request.season, group: groupID)
    }
    .onReceive(apiService.sessionScope.playbackCoordinator.discSearch.changes) {
      guard let request = availabilityRequest, canPublish(request.session) else { return }
      group.discs[request.season] = apiService.sessionScope.playbackCoordinator.cachedDiscs(
        for: media, season: request.season, group: groupID)
    }
    // 一集一个刷新任务：一集开始或结束试看时，别的集的刷新不会被取消重来。
    .background {
      ForEach(allowsRequests ? polledTrialRequests : [], id: \.key) { request in
        TrialPollTask(request: request, service: trial)
      }
    }
    // initial: 首帧也要上报：导航季号在季目录里不存在时，剧集行会回退到实际存在的季，
    // 只在「变化」时上报会让豆瓣解析继续用那个失效的导航季。
    .onChange(of: reportedSeason, initial: true) { _, newSeason in
      onSeasonChange?(newSeason)
    }
    .onChange(of: cannotReportSeason, initial: true) { _, cannotReport in
      onCannotReportSeasonChange?(cannotReport)
    }
    .onChange(of: panelEpisode) { previous, episode in
      group.recheck = nil
      if let episode {
        if entry(for: episode)?.needsSeasonSupplement != false,
          currentAvailability(season: episode.seasonNumber)?.canSupplementEpisodes == true {
          group.recheck = (episode, nil)
        }
        // 打开面板才补查全部副本。关掉时取消仍在进行的补查，卡片恢复自己的时限。
        group.availabilityUpdates += 1
      } else if let previous, let state = currentAvailability(season: previous.seasonNumber),
        state.load.isReading || state.load.blocksControls {
        group.availabilityUpdates += 1
      }
    }
    .fullScreenCover(item: $streamOffer, onDismiss: restoreTrialFocus) { offer in
      TrialPlayerView(api: apiService, service: trial, offer: offer) { failed in
        guard streamOffer?.id == offer.id else { return }
        streamOffer = nil
        if failed, apiService.isSessionUnchanged(from: offer.snapshot) {
          notificationManager.show(message: "暂时无法边下边播，仍会继续跟踪入库", type: .info)
        }
      }
    }
    .sheet(item: $panelEpisode, onDismiss: runAfterPanelDismiss) { episode in
      panel(for: episode)
    }
    .background(PresentationReadyAction(
      isEnabled: pendingConfirmation != nil && allowsRequests, requiresNavigationTop: true,
      action: presentConfirmation))
    .alert(EpisodeTrialFilterProvisioning.Notice.deletedTitle, isPresented: $showsTrialGroupDeletedAlert) {
      // 用户自己关掉才算提示过（Menu 键走取消按钮）；页面离开、被外部跳转关掉的，下次试看再说明。
      Button("好", role: .cancel) { trial.markFilterGroupDeletedNoticed() }
    } message: {
      Text(
        EpisodeTrialFilterProvisioning.Notice.deletedAlert(
          hasOtherGroups: trial.rule.filterGroups?.contains { $0 != EpisodeTrialFilterProvisioning.groupName } == true))
    }
    // 试看确认入库或发现持续冲突时，按刚更新的索引重读整季，补齐同一资源包里的邻集和时长。
    // 重读后试看的进度交给 `libraryRechecked` 处理。
    .onChange(of: libraryUpdates) { old, new in
      // 换季、换剧集组或集列表刚加载完时，这一季的读取本来就会开始，不另外重读。
      guard new.season == old.season, new.groupID == old.groupID, let oldKeys = old.keys, let newKeys = new.keys,
        !newKeys.isSubset(of: oldKeys)
      else { return }
      reloadAvailability()
    }
    .onReceive(apiService.sessionScope.playbackCoordinator.evidenceUpdates) { updated in
      guard updated == tmdbID else { return }
      reloadAvailability()
    }
    // 播放结束、进度写回之后重读：卡片上的已播放进度跟着更新。播的是别的片时不动。
    .onReceive(apiService.sessionScope.playbackCoordinator.watchStateUpdates) { change in
      guard change.concerns(tmdbID: tmdbID, itemID: playback?.libraryItem?.itemID) else { return }
      reloadAvailability()
    }
    .onReceive(apiService.navigationResets) { _ in
      afterPanelDismiss = nil
      pendingConfirmation = nil
      pendingPanel = nil
      panelEpisode = nil
      showsTrialGroupDeletedAlert = false
    }
    .onChange(of: panelRequest?.id) { _, _ in
      guard let request = panelRequest else { return }
      guard groupID == nil else {
        panelAfterGroupReset = request.hint
        showDefaultSeasons?()
        return
      }
      openPanel(request.hint)
    }
    .onChange(of: groupID) { _, id in
      if id == nil { appliedHint = rowHint }
      guard id == nil, let hint = panelAfterGroupReset else {
        panelAfterGroupReset = nil
        return
      }
      panelAfterGroupReset = nil
      openPanel(hint)
    }
    .onChange(of: pendingPanelLoaded) { _, _ in openPendingPanel() }
    // 打不开就作罢，不留着等之后重试成功时突然弹出来（集行上照常显示读取失败和重试）。
    .onChange(of: pendingPanelUnreachable) { _, unreachable in
      if unreachable { pendingPanel = nil }
    }
    .onChange(of: rowHint, initial: true) { _, hint in
      guard
        EpisodeShelfHeader.adoptsRowHint(
          hint, applied: appliedHint, focusesCard: focus != nil, focusesSeason: focusedSeason != nil,
          focusesHeaderControl: focusedHeaderControl != nil, hasSelectedSeason: group.selectedSeason != nil)
      else { return }
      appliedHint = hint
    }
    // 播放结束或取消后回到起播的那一集。
    .playbackFocusReturn(
      $focusRestore, focused: focus, focus: $focus, isEnabled: allowsRequests,
      canRestore: { target in
        guard case .episode(let id) = target, case .episodes(let episodes) = rowContent else { return false }
        return visibleEpisodes(episodes).contains { $0.id == id }
      },
      match: { target in
        guard case .episode(let owner, let series, let id) = target, owner == focusOwnerID, series == tmdbID
        else { return nil }
        return .episode(id)
      }
    )
  }

  // MARK: 行头

  private var seasonMarkRequest: FavoriteChild? {
    // 分季面板里有同样的按钮。
    guard allowsRequests, !hasSeasonPanel, !usesHeroScope,
      let number = seasonNumber, let season = seasons.first(where: { $0.season_number == number }),
      let series = seriesSource.target,
      apiService.sessionScope.watchMarks.bound(.init(item: series, kind: .series)) != nil else { return nil }
    return .season(season, series: series, media: media, group: groupID, seasons: seasons)
  }

  /// 默认顺序只有一季时复用首屏核实的分季结果。展开页仍可单独标记。
  private var usesHeroScope: Bool {
    guard case .shelf = layout, groupID == nil else { return false }
    return MediaDetailEpisodeSeasons.only(seasons, media: media) != nil
  }

  private var seasonMarkTarget: WatchMarkTarget? {
    if usesHeroScope {
      guard allowsRequests, !hasSeasonPanel, let separateSeason,
        case .librarySeason(let number, _) = separateSeason.seriesScope, number == seasonNumber else { return nil }
      return apiService.sessionScope.watchMarks.bound(separateSeason)
    }
    guard let resolvedSeason, resolvedSeason.child == seasonMarkRequest else { return nil }
    return apiService.sessionScope.watchMarks.bound(resolvedSeason.target)
  }

  @ViewBuilder
  private var seasonMarkButton: some View {
    if let target = seasonMarkTarget {
      SeasonWatchMarkButton(marks: apiService.sessionScope.watchMarks, target: target, active: seasonMarkActive)
        .focused($focusedHeaderControl, equals: .seasonMark)
    }
  }

  @ViewBuilder
  private func shelfControls(episodeOffset: Int?, onExpand: @escaping (MediaEpisodeGridRequest) -> Void) -> some View {
    // 只有剧集组的名字可能很长，可以截短，其余按钮的文字都要完整。
    seasonMarkButton
      .fixedSize(horizontal: true, vertical: false)
    episodePagePicker
      .focused($focusedHeaderControl, equals: .page)
    supplementalSeasonRetry
      .fixedSize(horizontal: true, vertical: false)
      .focused($focusedHeaderControl, equals: .seasonRetry)
    availabilityRetry
      .fixedSize(horizontal: true, vertical: false)
      .focused($focusedHeaderControl, equals: .availabilityRetry)
    groupMenu?.control(defaultSeasons: defaultMenuSeasons)
      .focused($focusedHeaderControl, equals: .group)
    if showsExpandButton {
      Button("展开") {
        onExpand(MediaEpisodeGridRequest(
          mediaInfo: media, tmdbID: tmdbID, initialSeason: seasonNumber,
          initialEpisodeGroup: groupID, initialEpisodeOffset: episodeOffset, playback: playback,
          defaultSeasons: defaultSeasons, seriesSource: seriesSource
        ))
      }
      .fixedSize(horizontal: true, vertical: false)
      .accessibilityLabel("展开剧集")
      .focused($focusedHeaderControl, equals: .expand)
    }
  }

  private var gridHeader: some View {
    DetailExpansionHeader(
      title: media.cleanedTitle ?? media.title ?? "剧集", cardImageSize: EpisodeCardLayout.gridStillSize
    ) {
      HStack(spacing: 20) {
        if let seasonNumber {
          EpisodeSeasonPicker(
            options: seasonOptions, selection: seasonNumber, limit: .grid, showsMenuTitle: false,
            focused: $focusedSeason, onSelect: { group.selectedSeason = $0 })
            // 同详情页的行头：先排选季，右边挤的时候只截短剧集组的名字。
            .layoutPriority(1)
        }
        Spacer(minLength: 0)
        seasonMarkButton
          .fixedSize(horizontal: true, vertical: false)
        episodePagePicker
        supplementalSeasonRetry
          .fixedSize(horizontal: true, vertical: false)
        availabilityRetry
          .fixedSize(horizontal: true, vertical: false)
        groupMenu?.control(defaultSeasons: defaultMenuSeasons)
      }
      .font(.callout)
      .focusSection()
    }
  }

  @ViewBuilder
  private var supplementalSeasonRetry: some View {
    if showsSupplementalSeasonRetry {
      Button("重试分季", systemImage: AppSymbol.retry, action: retrySeasonList)
    }
  }

  /// 媒体服务器读取失败通常整季每一集都一样（比如服务器连不上），在行头提示一次，不在每张卡上都盖警告。
  /// 具体原因在单集面板里。
  @ViewBuilder
  private var availabilityRetry: some View {
    if showsAvailabilityRetry, let seasonNumber {
      Button("重试播放状态", systemImage: AppSymbol.warning) {
        retryAvailability(season: seasonNumber)
      }
      .accessibilityLabel("重试播放状态")
    }
  }

  @ViewBuilder
  private var episodePagePicker: some View {
    if showsEpisodePagePicker, let seasonNumber, case .episodes(let episodes) = rowContent {
      EpisodePageRangePicker(
        episodes: episodes, pages: layout.episodePages(count: episodes.count),
        offset: episodePage(count: episodes.count, season: seasonNumber).lowerBound
      ) { offset in
        group.selectedSeason = seasonNumber
        group.episodePageOffsets[seasonNumber] = offset
      }
    }
  }

  private func expandedGrid(imageLifecycle: PageImageLifecycle) -> some View {
    let content = pageContent
    let episodes = Array(content.episodes)
    return DetailExpansionGrid(
      columns: EpisodeCardLayout.gridColumns,
      itemIDs: episodes.map { "\(groupID ?? ""):\($0.id)" },
      imageLifecycle: imageLifecycle,
      cardFocus: $focus,
      firstFocus: episodes.first.map { .episode($0.id) },
      lastFocus: episodes.last.map { .episode($0.id) }
    ) {
      gridHeader
    } status: {
      if case .status(let status, let retry) = content {
        EpisodeShelfStatusRow(status: status, focus: $focus, stillSize: EpisodeCardLayout.gridStillSize, retry: retry)
          .padding()
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    } card: { index, onFocus in
      episodeCard(episodes[index], stillSize: EpisodeCardLayout.gridStillSize, onFocus: onFocus)
    }
    // 集列表晚到时，把状态卡上的焦点交给第一集。
    .onChange(of: episodes.first?.id) { _, firstID in
      guard let firstID, focus == .status else { return }
      focus = .episode(firstID)
    }
  }

  // MARK: 卡片行

  private func episodeCard(
    _ episode: MoviePilotEpisode,
    stillSize: CGSize,
    loadsImage: Bool = true,
    onFocus: ((Bool) -> Void)? = nil
  ) -> some View {
    let entry = entry(for: episode)
    let canPlayDisc = gapDisc(episode, entry: entry) != nil
    return EpisodeCard(
      episode: displayed(episode),
      stillURL: apiService.getSeasonPosterURL(posterPath: episode.stillPath, mediaPosterPath: nil),
      stillSize: stillSize,
      loadsImage: loadsImage,
      status: canPlayDisc ? .playable : entry?.cardStatus,
      watchProgress: entry == nil ? nil : currentAvailability(season: episode.seasonNumber)?.watchProgress[episode.id],
      accessibilityStatus: canPlayDisc ? "可播放蓝光原盘" : entry?.accessibilityStatus,
      onSelect: { select(episode) },
      onPlayPause: { playPause(episode) },
      onShowDetails: { presentEpisode(episode) },
      onFocus: onFocus
    )
    .focused($focus, equals: .episode(episode.id))
  }

  // MARK: 播放与试看

  /// 显示用的这一集：TMDB 没给时长时，用服务器上这一集文件的时长补上。只用于卡片和单集面板的显示，
  /// 播放、试看等操作仍用原来的这一集。
  private func displayed(_ episode: MoviePilotEpisode) -> MoviePilotEpisode {
    let state = currentAvailability(season: episode.seasonNumber)
    var display = episode.fillingRuntime(serverSeconds: state?.serverRuntimes[episode.id])
    display.combinedLabel = state?.combinedLabels[episode.id]
    return display
  }

  private func currentAvailability(season: Int) -> SeasonAvailability? {
    guard let playback, let state = group.availability[season], state.source == playback else { return nil }
    return state
  }

  private func playbackContext(_ source: EpisodePlaybackSource) -> EpisodePlaybackContext? {
    source.context(media: media, episodeGroup: groupID, seasons: seasons.compactMap(\.season_number))
  }

  /// 这一季里正在试看的集：试看订阅下载提交后就删掉了，同一季可以有几集同时在下载、整理。
  /// 本行显示着时由本行按页面的间隔刷新它们的进度（见 `EpisodeTrialService.poll`），卡片正中的进度跟得上，
  /// 入库时也不会在用户看着这一季时弹离页提示；单集面板开着的那一集由面板刷新，不重复请求。
  private var polledTrialRequests: [EpisodeTrialRequest] {
    guard let seasonNumber, case .loaded(let episodes) = group.episodeStates[seasonNumber] else { return [] }
    var keys = Set<String>()
    // TMDB 偶尔重复给同一集：按试看的键去重，ForEach 的标识不能重复。
    return episodes.filter { $0.id != panelEpisode?.id && entry(for: $0)?.trial.isInProgress == true }
      .compactMap(trialRequest(for:))
      .filter { keys.insert($0.key).inserted }
  }

  /// 当前这一季里试看已入库或需要重新核对的集。集列表还没加载好时 `keys` 为 nil。
  private var libraryUpdates: LibraryUpdates {
    guard let seasonNumber, case .loaded(let episodes) = group.episodeStates[seasonNumber] else {
      return LibraryUpdates(season: seasonNumber, groupID: groupID, keys: nil)
    }
    let keys = episodes.compactMap(trialKey(for:))
    let updates = trial.readyEpisodes(among: keys).union(keys.filter { trial.progress[$0] == .concluded(.libraryConflict) })
    return LibraryUpdates(season: seasonNumber, groupID: groupID, keys: updates)
  }

  private struct LibraryUpdates: Equatable {
    let season: Int?
    let groupID: String?
    let keys: Set<String>?
  }

  private func trialRequest(for episode: MoviePilotEpisode) -> EpisodeTrialRequest? {
    EpisodeTrialRequest(media: media, episode: episode, episodeGroup: groupID, libraryItem: playback?.libraryItem)
  }

  /// 一集的试看键，与按它建的请求的 `key` 相同。
  private func trialKey(for episode: MoviePilotEpisode) -> String? {
    EpisodeTrialRequest.key(tmdbID: tmdbID, episode: episode, episodeGroup: groupID)
  }

  private func discOption(_ episode: MoviePilotEpisode) -> DiscInventory? {
    guard apiService.canReadLocalDisc, let inventory = knownDiscs(season: episode.seasonNumber),
      !inventory.candidates(for: episode).isEmpty else { return nil }
    return inventory
  }

  private func knownDiscs(season: Int) -> DiscInventory? {
    group.discs[season].flatMap { $0.work.group == groupID ? $0 : nil }
  }

  /// 单集面板里的蓝光原盘。借用管理员登录时要从本人媒体库里的这一集打开，没有就不列。
  private func discSearch(
    for episode: MoviePilotEpisode, entry: EpisodeEntry, choice: EpisodePlaybackChoice
  ) -> DiscSearch? {
    guard playback != nil else { return nil }
    let target: PlaybackTarget? = if entry.canLocateDisc, choice.file?.isManualOnly != true {
      queued(episode, choice: choice).map { .episode($0, accepting: entry.panelPlaybackAcceptance) }
    } else { nil }
    return DiscSearch(
      apiService, media: media, episode: episode, group: groupID, known: knownDiscs(season: episode.seasonNumber),
      serverTarget: target)
  }

  /// 一集的入口状态；没有应用内播放时为 nil（按下和长按都只看简介）。
  private func entry(for episode: MoviePilotEpisode) -> EpisodeEntry? {
    guard playback != nil else { return nil }
    let state = currentAvailability(season: episode.seasonNumber)
    if state?.isOffered == false && discOption(episode) == nil { return nil }
    var snapshot = EpisodeTrialSnapshot()
    // 账号和版本的限制先说：换哪一集都一样，用户要知道缺的是什么。
    let accountReason = trial.unavailableReason
    var block: EpisodeTrialBlock? = .unsupported(accountReason ?? EpisodeTrialAvailability.missingIdentityMessage)
    if let key = trialKey(for: episode) {
      let seasonKey = EpisodeTrialRequest.seasonKey(
        tmdbID: tmdbID, season: episode.seasonNumber, episodeGroup: groupID)
      snapshot = trial.snapshot(key: key, seasonKey: seasonKey)
      snapshot.isStarting = startingTrials.contains(key)
      if accountReason == nil, media.identity != nil {
        block = EpisodeEntry.notAiredDate(episode.airDate).map(EpisodeTrialBlock.notAired)
      }
    }
    return EpisodeEntry(
      availability: state?.results?[episode.id], isCheckingAvailability: state?.results == nil,
      trial: snapshot, trialBlock: block, canCancelTrial: trial.canCancelTrial,
      allowsSeasonDateOffset: groupID == nil && catalog.hasOnlyDefaultOrder)
  }

  private func gapDisc(_ episode: MoviePilotEpisode, entry: EpisodeEntry?) -> DiscInventory? {
    guard let entry, let disc = discOption(episode),
      disc.fillsGap(episode, entry: entry, hasServer: currentAvailability(season: episode.seasonNumber)?.isOffered != false)
    else { return nil }
    return disc
  }

  private func select(_ episode: MoviePilotEpisode) {
    let entry = entry(for: episode)
    if let disc = gapDisc(episode, entry: entry) {
      play(episode, accepting: .confirmedOnly, disc: disc)
    } else if case .stream(let id) = entry?.primaryAction {
      presentStream(episode, id: id)
    } else if entry?.primaryAction == .play {
      play(episode, accepting: .confirmedOnly)
    } else {
      presentEpisode(episode)
    }
  }

  /// 遥控器播放键（见 `EpisodeEntry.playPauseAction`）。没有应用内播放时不响应。
  private func playPause(_ episode: MoviePilotEpisode) {
    let entry = entry(for: episode)
    if let disc = gapDisc(episode, entry: entry) {
      play(episode, accepting: .confirmedOnly, disc: disc)
      return
    }
    switch entry?.playPauseAction {
    case .stream(let id): presentStream(episode, id: id)
    case .play: play(episode, accepting: .confirmedOnly)
    case .openPanel: presentEpisode(episode)
    case .explain(let message): notificationManager.show(message: message, type: .info)
    case nil: break
    }
  }

  private func performPanelAction(
    _ button: EpisodeEntry.PanelButton, on episode: MoviePilotEpisode, entry: EpisodeEntry, choice: EpisodePlaybackChoice
  ) {
    switch button {
    case .play:
      // 按此刻面板上的说明给许可，关掉面板后原样交给起播。
      let acceptance = entry.panelPlaybackAcceptance
      let snapshot = apiService.sessionSnapshot()
      afterPanelDismiss = {
        guard apiService.isSessionUnchanged(from: snapshot) else { return }
        play(episode, accepting: acceptance, choice: choice)
      }
      panelEpisode = nil
    case .stream(let id):
      afterPanelDismiss = { presentStream(episode, id: id) }
      panelEpisode = nil
    case .startTrial:
      // 进度显示在卡片正中，不用开着面板等：关掉面板，焦点回到这张卡。
      panelEpisode = nil
      startTrial(episode)
    case .cancelTrial(let id): cancelTrial(id)
    case .recheck:
      panelRead = EpisodePanelRead(apiService.sessionScope.playbackCoordinator.beginPanelRead())
      group.recheck = (episode, choice.file?.id)
      retryAvailability(season: episode.seasonNumber)
    case .trialUnavailable: break
    }
  }

  private func presentStream(_ episode: MoviePilotEpisode, id: UUID) {
    guard streamOffer == nil, allowsRequests, entry(for: episode)?.primaryAction == .stream(id),
      let key = trialKey(for: episode), let offer = trial.streamOffer(key), offer.id == id,
      apiService.isSessionUnchanged(from: offer.snapshot) else { return }
    streamReturnEpisode = episode
    streamOffer = offer
  }

  private func restoreTrialFocus() {
    if let episode = streamReturnEpisode, case .episodes(let episodes) = rowContent,
      episodes.contains(where: { $0.id == episode.id }) {
      focus = .episode(episode.id)
    }
    streamReturnEpisode = nil
  }

  private func runAfterPanelDismiss() {
    let action = afterPanelDismiss
    afterPanelDismiss = nil
    action?()
  }

  /// 按集起播：带上这一集所在那一季的集列表，播放器里能接着播上一集、下一集。
  /// 明确改选文件或轨道时，冻结媒体服务器目标与面板里选中的那一份。
  private func play(
    _ episode: MoviePilotEpisode, accepting acceptance: EpisodeMatchAcceptance, choice: EpisodePlaybackChoice? = nil,
    disc: DiscInventory? = nil
  ) {
    guard let queued = queued(episode, choice: choice) else { return }
    // 播放器盖上之后退出时，焦点要回到这一集。
    let coordinator = apiService.sessionScope.playbackCoordinator
    playbackFocusHandoff.play(
      returningTo: .episode(ownerID: focusOwnerID, seriesID: tmdbID, id: episode.id), on: coordinator
    ) {
      if let disc {
        guard discOption(episode) == disc, let target = disc.target(queued) else {
          coordinator.inform("蓝光原盘有变化，请重新选择")
          return
        }
        coordinator.play(target, media: media)
        return
      }
      coordinator.playEpisodeFromDetail(queued, accepting: acceptance, availability: entry(for: episode)?.availability) {
        availability, candidates in
        pendingConfirmation = (episode, queued.context, availability, candidates)
      }
    }
  }

  private func queued(_ episode: MoviePilotEpisode, choice: EpisodePlaybackChoice? = nil) -> QueuedEpisode? {
    guard let playback, let context = playbackContext(playback),
      case .loaded(let list) = group.episodeStates[episode.seasonNumber] else { return nil }
    let selection = choice ?? EpisodePlaybackChoice(
      file: episode.tmdbEpisodeID.flatMap { currentAvailability(season: episode.seasonNumber)?.candidates[$0]?.first },
      isFileChosen: false, pick: nil)
    return QueuedEpisode.fromDetail(context: context, episode: episode, seasonEpisodes: list, choice: selection)
  }

  /// 单集面板里选了蓝光原盘再按「播放」。
  private func playDisc(_ disc: DiscPlayback, for episode: MoviePilotEpisode) {
    let snapshot = apiService.sessionSnapshot()
    afterPanelDismiss = {
      guard apiService.isSessionUnchanged(from: snapshot), let queued = queued(episode) else { return }
      playbackFocusHandoff.play(
        returningTo: .episode(ownerID: focusOwnerID, seriesID: tmdbID, id: episode.id),
        on: apiService.sessionScope.playbackCoordinator
      ) {
        disc.start(queued)
      }
    }
    panelEpisode = nil
  }

  private func presentConfirmation() {
    guard let pending = pendingConfirmation else { return }
    pendingConfirmation = nil
    let episode = pending.episode
    guard panelEpisode == nil, apiService.isSessionUnchanged(from: catalog.owner),
      let playback, playbackContext(playback) == pending.context, seasonNumber == episode.seasonNumber,
      case .loaded(let list) = group.episodeStates[episode.seasonNumber], list.contains(episode),
      var state = currentAvailability(season: episode.seasonNumber)
    else { return }
    // 整季更新可能晚于播放界面退场，只补仍在等待的这一集，不能覆盖更新的查询结果。
    if case .cached(_, true) = state.results?[episode.id], let id = episode.tmdbEpisodeID {
      state.results?[episode.id] = pending.availability
      state.candidates[id] = pending.candidates
      group.availability[episode.seasonNumber] = state
    }
    presentEpisode(episode)
  }

  /// 发起试看（从面板发起，面板已经关了）。结果显示在卡片上；卡片上看不出结果时（比如这一季已有订阅）
  /// 另外提示，这时又打开了这一集的面板就由面板说明。
  private func startTrial(_ episode: MoviePilotEpisode) {
    guard let request = trialRequest(for: episode), startingTrials.insert(request.key).inserted else { return }
    let service = trial
    let session = apiService.sessionSnapshot()
    Task { @MainActor in
      let result = await service.start(request)
      startingTrials.remove(request.key)
      if service.needsFilterGroupDeletedNotice(for: request.key), apiService.isSessionUnchanged(from: session),
        panelEpisode == nil
      {
        showsTrialGroupDeletedAlert = true
      }
      // 创建没确认时卡片上不再显示试看中（服务不跟它），说明可以重新试看。
      let unconfirmed = service.snapshot(key: request.key, seasonKey: request.seasonKey).isSubmissionUnconfirmed
      guard apiService.isSessionUnchanged(from: session), panelEpisode?.id != episode.id,
        let message = unconfirmed ? EpisodeEntry.unconfirmedSubmissionMessage : EpisodeEntry.startFeedback(result)
      else { return }
      notificationManager.show(message: message, type: .info)
    }
  }

  private func cancelTrial(_ subscriptionID: Int) {
    guard cancellingTrials.insert(subscriptionID).inserted else { return }
    let service = trial
    let session = apiService.sessionSnapshot()
    Task { @MainActor in
      let outcome = await service.cancelTrial(subscriptionID: subscriptionID)
      cancellingTrials.remove(subscriptionID)
      guard let message = outcome.failureMessage, apiService.isSessionUnchanged(from: session) else { return }
      notificationManager.show(message: message, type: .error)
    }
  }

  private func reloadAvailability() {
    if let panelEpisode, let read = panelRead {
      let load = currentAvailability(season: panelEpisode.seasonNumber)?.load
      read.update(load) { apiService.sessionScope.playbackCoordinator.beginPanelRead() }
    }
    group.availabilityUpdates += 1
  }

  private func retryAvailability(season: Int) {
    guard currentAvailability(season: season)?.load.blocksControls != true else { return }
    group.availabilityRetries[season, default: 0] += 1
  }

  private func episodeFavorite(for episode: MoviePilotEpisode) -> FavoriteChild? {
    guard allowsRequests, let favoriteSeries = seriesSource.target, let id = episode.tmdbEpisodeID,
      case .loaded(let list) = group.episodeStates[episode.seasonNumber] else { return nil }
    let browse = playback == nil || !apiService.playbackAvailability.offers(mediaType: media.type)
      || currentAvailability(season: episode.seasonNumber)?.isOffered == false
    return FavoriteChild(series: favoriteSeries, season: episode.seasonNumber,
      episode: .init(seriesID: tmdbID, id: id, listing: browse ? list : nil, groupID: groupID))
  }

  @ViewBuilder
  private func panel(for episode: MoviePilotEpisode) -> some View {
    let entry = entry(for: episode) ?? EpisodeEntry(availability: nil)
    let request = trialRequest(for: episode)
    // 只在可能有试看要跟的时候刷新进度：已经能播、或不能试看时不请求后端。
    let pollsTrial = request != nil && !entry.offersPlayback
      && (entry.availability?.allowsTrial == true || entry.trial.isTracked || entry.trial.progress != nil)
    let availability = currentAvailability(season: episode.seasonNumber)
    let candidates = episode.tmdbEpisodeID.flatMap { availability?.candidates[$0] } ?? []
    let numbers: [Int: Int] = if candidates.count > 1, candidates.contains(where: { $0.coverage.count > 1 }),
      case .loaded(let episodes) = group.episodeStates[episode.seasonNumber] {
      EpisodePlaybackLookup.episodeNumbers(in: episodes)
    } else { [:] }
    EpisodeActionSheet(
      episode: displayed(episode),
      seriesTitle: media.cleanedTitle ?? media.title,
      entry: entry,
      isCancellingTrial: entry.trial.subscriptionID.map(cancellingTrials.contains) ?? false,
      load: availability?.load ?? .ready,
      pendingFiles: availability?.pendingFiles ?? .init(),
      incompleteServers: availability?.issues.servers(for: episode.tmdbEpisodeID) ?? [], retry: availability?.retry ?? 0,
      candidates: candidates, episodeNumbers: numbers,
      onSelectFile: { panelRead?.selectedTracks = apiService.sessionScope.playbackCoordinator.beginPanelRead() },
      canReadDiscTitles: apiService.canOfferDiscSearch,
      discSearch: { discSearch(for: episode, entry: entry, choice: $0) },
      onPlayDisc: { playDisc($0, for: episode) },
      loadFile: { file in
        guard let panelRead, let playback, let context = playbackContext(playback) else { return nil }
        return await panelRead.details { read in
          await apiService.sessionScope.playbackCoordinator.episodeFileDetails(
            for: episode, context: context, candidate: file, panel: read)
        }
      },
      onRemember: { file in
        guard let playback, let context = playbackContext(playback) else { throw PlaybackError.notFound }
        let coordinator = apiService.sessionScope.playbackCoordinator
        panelRead = EpisodePanelRead(coordinator.beginPanelRead())
        try await coordinator.setRemembered(file, context: context, episode: episode, remember: !file.remembered)
      },
      onAction: { performPanelAction($0, on: episode, entry: entry, choice: $1) },
      favorites: apiService.sessionScope.favorites, watchMarks: apiService.sessionScope.watchMarks,
      favoriteChild: episodeFavorite(for: episode)
    )
    .id(apiService.sessionSnapshot())
    .task(id: pollsTrial ? request?.key : nil) {
      guard pollsTrial, let request else { return }
      await trial.poll(request)
    }
  }

  // MARK: 加载

  private func retrySeasonList() {
    group.seasonLoad = .loading
    group.seasonRetry += 1
  }

  private func canPublish(_ session: APIServiceSessionSnapshot) -> Bool {
    !Task.isCancelled && apiService.isSessionUnchanged(from: catalog.owner)
      && apiService.isSessionUnchanged(from: session)
  }

  private func loadSeasonsIfNeeded(session: APIServiceSessionSnapshot) async {
    guard allowsRequests, needsSeasonLookup, canPublish(session) else { return }
    if case .loaded = group.seasonLoad, !seasons.isEmpty { return }
    let forceRefresh = group.seasonRetry > 0
    group.seasonLoad = .loading
    do {
      if let groupID {
        try await catalog.loadSeasons(groupID: groupID, apiService: apiService, forceRefresh: forceRefresh)
      } else {
        let result = try await MediaDetailEpisodeSeasons.fetch(
          media: media, forceRefresh: forceRefresh, apiService: apiService
        )
        guard canPublish(session) else { return }
        group.loadedSeasons = result
        onDefaultSeasonsLoaded?(result)
      }
      guard canPublish(session) else { return }
      group.seasonLoad = .loaded(())
    } catch {
      guard canPublish(session) else { return }
      group.seasonLoad = .failed(APIError.readFailureText(error, fallback: "分季信息加载失败"))
    }
  }

  private func makeAvailabilityRequest(session: APIServiceSessionSnapshot) -> AvailabilityRequest? {
    guard let playback, let seasonNumber, case .loaded(let episodes) = group.episodeStates[seasonNumber],
      !episodes.isEmpty
    else { return nil }
    return AvailabilityRequest(
      transferNames: EpisodePlaybackContext.transferNames(for: media),
      groupID: groupID, season: seasonNumber, episodeCount: episodes.count,
      episodeRetry: group.episodeRetries[seasonNumber, default: 0],
      retry: group.availabilityRetries[seasonNumber, default: 0], update: group.availabilityUpdates, source: playback,
      session: session)
  }

  /// 查这一季每集能不能播：一季一次，在各台能播放的服务器上读这部剧的集（协调器缓存一分钟）。
  /// 重试时强制重读，期间沿用上次的结果。查之前就已试看入库的集，这次查到确认没有了，交给试看服务不再当作能播。
  private func loadAvailability(_ request: AvailabilityRequest?) async {
    guard let request, canPublish(request.session),
      case .loaded(let episodes) = group.episodeStates[request.season],
      let context = playbackContext(request.source)
    else { return }
    let previous = currentAvailability(season: request.season)
    let forceRefresh = request.retry > (previous?.retry ?? 0)
    let panel = panelEpisode.flatMap { episodes.contains($0) ? $0 : nil }
    var pending = previous ?? SeasonAvailability(source: request.source)
    let reloading = previous?.results != nil && (panel == nil || forceRefresh || previous?.load.isRetrying == true)
    pending.load = reloading ? .refreshing : .reading(retry: false)
    group.availability[request.season] = pending
    let readyBeforeCheck = trial.readyEpisodes(among: episodes.compactMap(trialKey(for:)))
    func publish(_ lookup: EpisodePlaybackLookup?, partial: Bool) {
      guard canPublish(request.session) else { return }
      var state = SeasonAvailability(source: request.source, retry: request.retry)
      state.load = pending.load.publishing(partial: partial)
      if let lookup {
        let results = lookup.availability
        state.results = Dictionary(zip(episodes.map(\.id), results), uniquingKeysWith: { first, _ in first })
        state.combinedLabels = lookup.combinedLabels
        state.pendingFiles = lookup.pendingFiles
        state.candidates = lookup.keepingPending(from: previous?.candidates ?? [:])
        // 还没返回的服务器不在部分结果里。读完前沿用上一轮的缺口，面板的「重新读取」不会撤下又加回来。
        state.issues = partial && previous?.results != nil ? previous?.issues ?? .init()
          : EpisodeReadIssues(servers: lookup.incompleteServers, parts: lookup.missingParts)
        state.canSupplementEpisodes = lookup.canSupplementEpisodes
        state.serverRuntimes = Dictionary(
          zip(episodes.map(\.id), lookup.serverRuntimeSeconds).compactMap { id, seconds in seconds.map { (id, $0) } },
          uniquingKeysWith: { first, _ in first })
        state.watchProgress = Dictionary(
          zip(episodes.map(\.id), lookup.watchProgress).compactMap { id, value in value.map { (id, $0) } },
          uniquingKeysWith: { first, _ in first })
        if !partial {
          let rechecked = zip(episodes, results).compactMap { episode, availability in
            trialKey(for: episode).map { ($0, availability) }
          }
          trial.libraryRechecked(
            Dictionary(rechecked, uniquingKeysWith: { first, _ in first }), readyBeforeCheck: readyBeforeCheck)
        }
      } else {
        state.results = [:]
        state.isOffered = false
      }
      group.availability[request.season] = state
    }
    let recheck = group.recheck.flatMap { episodes.contains($0.episode) ? $0 : nil }
    let lookup = await apiService.sessionScope.playbackCoordinator.episodePlaybackLookup(
      for: episodes, context: context, forceRefresh: forceRefresh,
      checking: recheck?.episode, checkingFile: recheck?.file, panel: panel == nil ? nil : panelRead?.listing
    ) { update in
      if previous?.results != nil {
        guard let id = panel?.tmdbEpisodeID, update.candidates[id]?.isEmpty == false else { return }
      }
      publish(update, partial: true)
    }
    publish(lookup, partial: false)
  }

  private func loadEpisodesIfNeeded(season: Int?, session: APIServiceSessionSnapshot) async {
    guard allowsRequests, let season, canPublish(session) else { return }
    if case .loaded(let episodes) = group.episodeStates[season], !episodes.isEmpty { return }
    let retry = group.episodeRetries[season, default: 0]
    group.episodeStates[season] = .loading
    do {
      let result = try await apiService.fetchTmdbEpisodes(
        tmdbID: tmdbID, season: season, episodeGroup: groupID, forceRefresh: retry > 0
      )
      guard canPublish(session) else { return }
      group.episodeStates[season] = .loaded(MoviePilotEpisode.list(result, season: season))
    } catch {
      guard canPublish(session) else { return }
      group.episodeStates[season] = .failed(APIError.readFailureText(error, fallback: "剧集加载失败"))
    }
  }
}

/// 剧集行的季列表规则，单独拆出便于测试。
enum MediaDetailEpisodeSeasons {
  static func tmdbID(for media: MediaInfo) -> Int? {
    guard media.type == "电视剧", media.identity?.source == "themoviedb" else { return nil }
    return MediaIdentifier.validNumericIdentifier(media.tmdb_id)
  }

  /// 打开详情时剧集行先选哪一季。所有入口（卡片、Top Shelf 深链、跳转目标）和焦点预载共用这条规则：
  /// 路由媒体是同一部 TMDB 剧集时，先用映射或识别给出的选季提示；没有提示就用它自带的季号，
  /// TMDB 主身份的季号本身就是 TMDB 季。完整详情通常不带季号，所以要从路由媒体取。
  /// 其他主来源的季号是来源季，不能直接当 TMDB 季，只有映射确认后写进提示的才用。
  static func navigationSeason(for detail: MediaInfo, routeMedia: MediaInfo) -> Int? {
    guard let routeID = tmdbID(for: routeMedia), routeID == tmdbID(for: detail),
      let season = routeMedia.tmdbSeasonHint ?? routeMedia.season, season >= 0
    else { return nil }
    return season
  }

  /// 打开详情时剧集行先选哪一季。
  ///
  /// 只使用映射确认/导航给出的 TMDB 季；没有确认季时不拿来源卡片的季猜 TMDB 季。
  /// 来源季 ≥ 2 的卡片需要等后端确认（见 `MediaDetailViewModel`）后再按确认季使用。
  static func initialSeason(for detail: MediaInfo, routeMedia: MediaInfo) -> Int? {
    navigationSeason(for: detail, routeMedia: routeMedia)
  }

  static func needsLookup(_ seasons: [TmdbSeason], media: MediaInfo) -> Bool {
    if seasons.isEmpty { return true }
    guard let expected = media.reportedSeasonCount else { return false }
    // 第 0 季是特别篇，不计入 TMDB 的常规季总数。
    return seasons.count(where: { ($0.season_number ?? 0) > 0 }) < expected
  }

  /// 整部剧只有这一季时返回它。季目录还不完整时不算。
  static func only(_ seasons: [TmdbSeason], media: MediaInfo) -> TmdbSeason? {
    seasons.count == 1 && !needsLookup(seasons, media: media) ? seasons.first : nil
  }

  static func fetch(
    media: MediaInfo, forceRefresh: Bool, apiService: APIService
  ) async throws -> [TmdbSeason] {
    let seasons = try await apiService.getMediaSeasons(
      media: media, allSeasons: true, forceRefresh: forceRefresh
    )
    return catalog(seasons, media: media)
  }

  /// 默认顺序的季目录：MoviePilot 给的全部季并上详情里的季。集列表行和「继续播放」共用这一份。
  static func catalog(_ all: [TmdbSeason], media: MediaInfo) -> [TmdbSeason] {
    selectable(all + (media.season_info ?? []))
  }

  static func canExpand(seasons: [TmdbSeason], loadedEpisodeCount: Int) -> Bool {
    seasons.count > 1 || loadedEpisodeCount > 10 || (seasons.first?.episode_count ?? 0) > 10
  }

  /// 去掉缺季号、负季号和重复季号，按 `SeasonDisplayOrder` 排（特别篇第 0 季在最后，与分季订阅一致）。
  static func selectable(_ seasons: [TmdbSeason]) -> [TmdbSeason] {
    var seen: Set<Int> = []
    return SeasonDisplayOrder.sorted(seasons.filter {
      guard let number = $0.season_number, number >= 0 else { return false }
      return seen.insert(number).inserted
    })
  }

  /// 当前显示的季：用户选过的 → 详情指定的季 → 第一个正片季 → 第一季（只有特别篇时）。
  static func current(selected: Int?, preferred: Int?, available: [Int]) -> Int? {
    if let selected, available.contains(selected) { return selected }
    if let preferred, available.contains(preferred) { return preferred }
    return available.first(where: { $0 > 0 }) ?? available.first
  }

  static func menuGroups(_ options: [EpisodeSeasonOption]) -> [ShelfMenuOptionGroup<Int>] {
    let size = 50
    guard options.count > size else { return [] }

    // 特别篇在最后（见 `SeasonDisplayOrder`），单独成组，不计入季号范围。
    let regular = options.filter { $0.number != 0 }
    var groups: [ShelfMenuOptionGroup<Int>] = []
    for range in DetailPageRanges.ranges(count: regular.count, size: size) {
      let first = regular[range.lowerBound]
      let last = regular[range.upperBound - 1]
      let title: String
      if let start = first.number, let end = last.number, start != end || range.count == 1 {
        title = start == end ? "第 \(start) 季" : "第 \(start)–\(end) 季"
      } else {
        title = range.count == 1 ? first.title : "\(first.title) – \(last.title)"
      }
      groups.append(ShelfMenuOptionGroup(id: first.id, title: title, options: regular[range].map(\.choice)))
    }
    for special in options where special.number == 0 {
      groups.append(ShelfMenuOptionGroup(id: special.id, title: nil, options: [special.choice]))
    }
    return groups
  }
}

/// 页面显示期间刷新一集的试看进度（见 `EpisodeTrialService.poll`）。不占位置、不能聚焦，只承载任务的生命周期。
private struct TrialPollTask: View {
  let request: EpisodeTrialRequest
  let service: EpisodeTrialService

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .task { await service.poll(request) }
  }
}
