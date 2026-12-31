import Kingfisher
import SwiftUI

/// 详情页「剧集」行：行头选季（和剧集组），下面是这一季的单集卡片。
/// 应用内播放可用时，能播的集按下即播，其余的打开单集面板（试看在面板里）；长按有播放、试看、取消试看和详情。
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
      hasSeasonPanel: subscriptionSeasons != nil,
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

private enum EpisodeRowFocus: Hashable {
  case status
  case episode(MoviePilotEpisode.ID)
}

/// 行头右侧的控件。
private enum EpisodeHeaderControl: Hashable {
  case page, seasonRetry, availabilityRetry, seasonMark, group, expand
}

/// 集行行头的焦点入口规则。
enum EpisodeShelfHeader {
  /// 行头左边画不画选季按钮：没有季号或只有一季时只有文字标题。
  static func showsSeasonControls(seasonNumber: Int?, seasonCount: Int) -> Bool {
    seasonNumber != nil && seasonCount > 1
  }

  /// Hero 下移时，预露的单季集行直接进入续播集或上次浏览的集，不按头部按钮的横坐标猜集号。
  /// 其余行只有行头右侧有控件、左侧没有选季按钮时才需要跳过行头。
  static func prefersEpisode(
    showsHeader: Bool, seasonNumber: Int?, seasonCount: Int, hasHeaderControls: Bool
  ) -> Bool {
    if !showsHeader { return seasonCount == 1 }
    return hasHeaderControls && !showsSeasonControls(seasonNumber: seasonNumber, seasonCount: seasonCount)
  }

  /// 进度只决定初始位置。操作行头期间忽略新提示，浏览单集、选季或翻页后保留用户的位置。
  static func adoptsRowHint(
    _ hint: EpisodeRowHint?, applied: EpisodeRowHint?,
    focusesCard: Bool, focusesSeason: Bool, focusesHeaderControl: Bool, hasSelectedSeason: Bool
  ) -> Bool {
    hint != applied && !focusesCard && !focusesSeason && !focusesHeaderControl && !hasSelectedSeason
  }

  struct RowID: Hashable {
    let groupID: String?
    let firstEpisodeID: MoviePilotEpisode.ID?
  }

  struct Anchor: Equatable {
    let rowID: RowID
    let episodeID: MoviePilotEpisode.ID
  }

  /// 先用当前横排的锚点，再用观看提示。目标不在本页就停在第一集。
  static func entryTarget(
    rowID: RowID, anchor: Anchor?, hintedID: MoviePilotEpisode.ID?, page: ArraySlice<MoviePilotEpisode>
  ) -> MoviePilotEpisode.ID? {
    let currentAnchor = anchor?.rowID == rowID ? anchor?.episodeID : nil
    let preferredID = currentAnchor ?? hintedID
    if let preferredID, page.contains(where: { $0.id == preferredID }) { return preferredID }
    return page.first?.id
  }
}

private struct SeasonOption: Identifiable {
  let id: Int
  let title: String
}

private enum EpisodeBrowserLayout {
  case shelf(showsHeader: Bool, onExpand: (MediaEpisodeGridRequest) -> Void)
  case grid(PageImageLifecycle)

  var episodePageSize: Int {
    switch self {
    case .shelf: 50
    case .grid: 100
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
  /// 翻回首屏仍保留剧集行和预载结果，但不能让上一页的核对弹出确认框。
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
  @Environment(\.detailRowEntryID) private var entryID
  @FocusState private var focusedSeason: Int?
  @FocusState private var focusedHeaderControl: EpisodeHeaderControl?
  /// 横排上报的浏览位置，绑定到对应的剧集组和页首集。
  @State private var rowAnchor: EpisodeShelfHeader.Anchor?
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

  private var seasonOptions: [SeasonOption] {
    seasons.compactMap { season in
      season.season_number.map { SeasonOption(id: $0, title: seasonName(season, number: $0)) }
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
      case .loaded(let episodes) = group.episodeStates[hint.season]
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

  private enum RowContent {
    case episodes([MoviePilotEpisode])
    case status(ShelfStatusCard.Status, retry: (() -> Void)?)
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
    switch group.episodeStates[seasonNumber] {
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

  private var firstEpisodeID: MoviePilotEpisode.ID? {
    guard case .episodes(let episodes) = rowContent else { return nil }
    return visibleEpisodes(episodes).first?.id
  }

  private func shelfEntryFocus(showsHeader: Bool) -> EpisodeRowFocus? {
    guard EpisodeShelfHeader.prefersEpisode(
      showsHeader: showsHeader, seasonNumber: seasonNumber, seasonCount: seasonOptions.count,
      hasHeaderControls: hasFocusableHeaderControls)
    else { return nil }
    return headerEntryEpisodeID.map { .episode($0) }
  }

  /// 行头右边是否真有可聚焦控件；条件与行头渲染共用，门禁和画面不会不一致。
  private var hasFocusableHeaderControls: Bool {
    showsEpisodePagePicker || showsSupplementalSeasonRetry || showsAvailabilityRetry
      || groupMenu?.isVisible == true || showsExpandButton || seasonMarkTarget != nil
  }

  private var showsEpisodePagePicker: Bool {
    guard seasonNumber != nil, case .episodes(let episodes) = rowContent else { return false }
    return episodes.count > layout.episodePageSize
  }

  private var showsAvailabilityRetry: Bool {
    guard let seasonNumber, let state = currentAvailability(season: seasonNumber) else { return false }
    return state.results?.values.contains(where: \.canRetryLibraryRead) == true
  }

  private func shelfRowID(for page: ArraySlice<MoviePilotEpisode>) -> EpisodeShelfHeader.RowID {
    EpisodeShelfHeader.RowID(groupID: groupID, firstEpisodeID: page.first?.id)
  }

  private var headerEntryEpisodeID: MoviePilotEpisode.ID? {
    guard case .episodes(let episodes) = rowContent else { return nil }
    let page = visibleEpisodes(episodes)
    return EpisodeShelfHeader.entryTarget(
      rowID: shelfRowID(for: page), anchor: rowAnchor, hintedID: hintedEpisode?.id, page: page)
  }

  private func episodePage(count: Int, season: Int) -> Range<Int> {
    let hintedOffset = hintedEpisode.flatMap { $0.seasonNumber == season ? $0.index : nil }
    let initialOffset = season == initialSeason ? initialEpisodeOffset : hintedOffset
    return DetailPageRanges.current(
      count: count, size: layout.episodePageSize,
      offset: group.episodePageOffsets[season] ?? initialOffset ?? 0
    )
  }

  private func visibleEpisodes(_ episodes: [MoviePilotEpisode]) -> ArraySlice<MoviePilotEpisode> {
    guard let seasonNumber else { return episodes[...] }
    return episodes[episodePage(count: episodes.count, season: seasonNumber)]
  }

  private var visibleEpisodeOffset: Int? {
    guard let seasonNumber, case .episodes(let episodes) = rowContent else { return nil }
    return episodePage(count: episodes.count, season: seasonNumber).lowerBound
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
      case .shelf(let showsHeader, _):
        VStack(alignment: .leading, spacing: 0) {
          if showsHeader {
            shelfHeader
              .transition(.opacity.combined(with: .move(edge: .bottom)))
          }
          shelfContent
            // 同演员行：翻页时行头从卡片位置往上滑入，卡片盖在它上面，不被胶囊挡住。
            .zIndex(2)
        }
        .focusLiftRow(cardImageSize: EpisodeCardLayout.stillSize)
        // 让系统在进入本行时直接选择卡片。落地后再改焦点会触发第二次滚动，盖掉整行定位。
        .defaultFocus($focus, shelfEntryFocus(showsHeader: showsHeader), priority: .userInitiated)
        .onChange(of: entryID) { _, request in
          guard request != nil else { return }
          focus = headerEntryEpisodeID.map { .episode($0) } ?? .status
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
    // 集列表晚到时，状态卡也交给同一个入口。续播集可能在第二页，第一页的首集并未挂载。
    .onChange(of: firstEpisodeID) { _, firstID in
      guard let firstID, focus == .status else { return }
      if case .shelf = layout {
        focus = .episode(headerEntryEpisodeID ?? firstID)
      } else {
        focus = .episode(firstID)
      }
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
      if let rowAnchor, rowAnchor.rowID.groupID != id { self.rowAnchor = nil }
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
    guard allowsRequests, !hasSeasonPanel || seasons.count == 1,
      let number = seasonNumber, let season = seasons.first(where: { $0.season_number == number }),
      let series = seriesSource.target,
      apiService.sessionScope.watchMarks.bound(.init(item: series, kind: .series)) != nil else { return nil }
    return .season(season, series: series, media: media, group: groupID, seasons: seasons)
  }

  private var seasonMarkTarget: WatchMarkTarget? {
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

  private var shelfHeader: some View {
    HStack(spacing: 20) {
      shelfSeasonSelector
      Spacer(minLength: 0)
      HStack(spacing: 20) {
        seasonMarkButton
        episodePagePicker
          .focused($focusedHeaderControl, equals: .page)
        supplementalSeasonRetry
          .focused($focusedHeaderControl, equals: .seasonRetry)
        availabilityRetry
          .focused($focusedHeaderControl, equals: .availabilityRetry)
        groupMenu?.control(defaultSeasons: defaultMenuSeasons)
          .focused($focusedHeaderControl, equals: .group)
        if case .shelf(_, let onExpand) = layout, showsExpandButton {
          Button("展开") {
            onExpand(MediaEpisodeGridRequest(
              mediaInfo: media, tmdbID: tmdbID, initialSeason: seasonNumber,
              initialEpisodeGroup: groupID, initialEpisodeOffset: visibleEpisodeOffset, playback: playback,
              defaultSeasons: defaultSeasons, seriesSource: seriesSource
            ))
          }
          .accessibilityLabel("展开剧集")
          .focused($focusedHeaderControl, equals: .expand)
        }
      }
    }
    .font(.callout)
    .padding(.horizontal, 81)
    .focusSection()
  }

  private var gridHeader: some View {
    DetailExpansionHeader(
      title: media.cleanedTitle ?? media.title ?? "剧集", cardImageSize: EpisodeCardLayout.gridStillSize
    ) {
      HStack(spacing: 20) {
        gridSeasonSelector
          .frame(maxWidth: .infinity, alignment: .leading)
        seasonMarkButton
        episodePagePicker
        supplementalSeasonRetry
        availabilityRetry
        if let groupMenu, groupMenu.isVisible {
          groupMenu.control(defaultSeasons: defaultMenuSeasons)
            .frame(maxWidth: 540, alignment: .trailing)
        }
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
  private var shelfSeasonSelector: some View {
    let options = seasonOptions
    if let seasonNumber,
      EpisodeShelfHeader.showsSeasonControls(seasonNumber: seasonNumber, seasonCount: options.count)
    {
      seasonControls(options, selection: seasonNumber, showsMenuTitle: true)
    } else {
      // 只有独立标题才上移；菜单变体里「剧集」紧贴选季按钮，一起留在原位才不会错位。
      sectionTitle(options.first?.title ?? "剧集")
        .focusLiftHeaderPart()
    }
  }

  @ViewBuilder
  private var gridSeasonSelector: some View {
    if let seasonNumber {
      seasonControls(seasonOptions, selection: seasonNumber, showsMenuTitle: false)
    }
  }

  @ViewBuilder
  private func seasonControls(_ options: [SeasonOption], selection: Int, showsMenuTitle: Bool) -> some View {
    if MediaDetailEpisodeSeasons.fitsChips(titles: options.map(\.title)) {
      // 同一行的季按钮与剧集组都直接参与横向焦点；季名放不下时改用菜单。
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 20) {
          ForEach(options) { option in
            ShelfChip(
              title: option.title, isSelected: selection == option.id,
              isFocused: focusedSeason == option.id
            ) {
              group.selectedSeason = option.id
            }
            .focused($focusedSeason, equals: option.id)
          }
        }
        .fixedSize(horizontal: true, vertical: false)
        seasonMenu(options, selection: selection, showsTitle: showsMenuTitle)
      }
    } else {
      seasonMenu(options, selection: selection, showsTitle: showsMenuTitle)
    }
  }

  private func seasonMenu(_ options: [SeasonOption], selection: Int, showsTitle: Bool) -> some View {
    let choices = options.map { PickerOption(title: $0.title, value: $0.id) }
    return HStack(spacing: 20) {
      if showsTitle { sectionTitle("剧集") }
      ShelfMenuPicker(
        title: "季",
        selection: Binding(get: { selection }, set: { group.selectedSeason = $0 }),
        options: choices,
        groups: MediaDetailEpisodeSeasons.menuGroups(choices)
      )
    }
  }

  @ViewBuilder
  private var episodePagePicker: some View {
    if showsEpisodePagePicker, let seasonNumber, case .episodes(let episodes) = rowContent {
      let page = episodePage(count: episodes.count, season: seasonNumber)
      ShelfMenuPicker(
        title: "集数范围",
        selection: Binding(
          get: { page.lowerBound },
          set: { offset in
            group.selectedSeason = seasonNumber
            group.episodePageOffsets[seasonNumber] = offset
          }
        ),
        options: DetailPageRanges.ranges(count: episodes.count, size: layout.episodePageSize).map { range in
          PickerOption(
            title: DetailPageRanges.title(for: range, numbers: episodes[range].map(\.episodeNumber), unit: "集"),
            value: range.lowerBound
          )
        }
      )
      .fixedSize(horizontal: true, vertical: false)
    }
  }

  private func expandedGrid(imageLifecycle: PageImageLifecycle) -> some View {
    let content = rowContent
    let episodes: [MoviePilotEpisode] =
      if case .episodes(let episodes) = content { Array(visibleEpisodes(episodes)) } else { [] }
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
        statusRow(status, retry: retry, stillSize: EpisodeCardLayout.gridStillSize)
          .padding()
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    } card: { index, onFocus in
      episodeCard(episodes[index], stillSize: EpisodeCardLayout.gridStillSize, onFocus: onFocus)
    }
  }

  @ViewBuilder
  private var shelfContent: some View {
    switch rowContent {
    case .episodes(let episodes):
      let page = visibleEpisodes(episodes)
      let rowID = shelfRowID(for: page)
      let focusedID: MoviePilotEpisode.ID? = if case .episode(let id) = focus { id } else { nil }
      EpisodeShelfRow(
        episodes: page, focusedEpisodeID: focusedID, scrollTargetID: hintedEpisode?.id,
        onAnchorChange: { episodeID in
          if let episodeID {
            rowAnchor = EpisodeShelfHeader.Anchor(rowID: rowID, episodeID: episodeID)
          } else if rowAnchor?.rowID == rowID {
            rowAnchor = nil
          }
        }
      ) { episode, loadsImage in
        episodeCard(episode, stillSize: EpisodeCardLayout.stillSize, loadsImage: loadsImage)
      }
      .id(rowID)
      .onChange(of: focusedID != nil, initial: true) { _, focused in
        guard focused, let season = page.first?.seasonNumber, group.selectedSeason != season else { return }
        group.selectedSeason = season
      }
    case .status(let status, let retry):
      statusRow(status, retry: retry, stillSize: EpisodeCardLayout.stillSize)
        .padding(.horizontal, 81)
        .padding(.top, 25)
        .padding(.bottom, 30)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func statusRow(
    _ status: ShelfStatusCard.Status, retry: (() -> Void)?, stillSize: CGSize
  ) -> some View {
    EpisodeShelfStatusRow(
      status: status,
      statusFocus: $focus,
      stillSize: stillSize,
      onRetry: retry.map { retry in
        {
          // 先把焦点交给状态卡：按下后重试按钮随即消失，焦点不能跟着掉出本行。
          focus = .status
          retry()
        }
      }
    )
    .focusSection()
  }

  private func sectionTitle(_ text: String) -> some View {
    Text(text)
      .bold()
      .foregroundStyle(.secondary)
      .lineLimit(1)
      // 与胶囊、菜单按钮里的文字对齐。
      .padding(.leading, 8)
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
      accessibilityStatus: canPlayDisc ? "可播放本地蓝光原盘" : entry?.accessibilityStatus,
      // 没有应用内播放时长按只有「详情」，和有播放时一样都有长按菜单。
      menuActions: canPlayDisc ? [.play, .details] : entry?.menuActions ?? [.details],
      onSelect: { select(episode) },
      onPlayPause: { playPause(episode) },
      onMenuAction: { perform($0, on: episode) },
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
    guard apiService.canReadLocalDisc, let inventory = group.discs[episode.seasonNumber],
      inventory.work.group == groupID, !inventory.candidates(for: episode).isEmpty else { return nil }
    return inventory
  }

  /// 一集的入口状态；没有应用内播放时为 nil（按下只看简介，长按只有详情）。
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
    case .play: play(episode, accepting: .confirmedOnly)
    case .openPanel: presentEpisode(episode)
    case .explain(let message): notificationManager.show(message: message, type: .info)
    case nil: break
    }
  }

  private func perform(_ action: EpisodeEntry.MenuAction, on episode: MoviePilotEpisode) {
    switch action {
    case .play: select(episode)
    case .startTrial: startTrial(episode)
    case .cancelTrial(let id): cancelTrial(id)
    case .details: presentEpisode(episode)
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

  private func runAfterPanelDismiss() {
    let action = afterPanelDismiss
    afterPanelDismiss = nil
    action?()
  }

  /// 按集起播：带上这一集所在那一季的集列表，播放器里能接着播上一集、下一集。
  /// 明确改选文件或轨道时，冻结媒体服务器目标与面板里选中的那一份。
  private func play(
    _ episode: MoviePilotEpisode, accepting acceptance: EpisodeMatchAcceptance, choice: EpisodePlaybackChoice? = nil,
    disc: DiscInventory? = nil, findDisc: Bool = false
  ) {
    guard let playback, let context = playbackContext(playback),
      case .loaded(let list) = group.episodeStates[episode.seasonNumber]
    else { return }
    // 播放器盖上之后退出时，焦点要回到这一集。
    let coordinator = apiService.sessionScope.playbackCoordinator
    playbackFocusHandoff.play(
      returningTo: .episode(ownerID: focusOwnerID, seriesID: tmdbID, id: episode.id), on: coordinator
    ) {
      let selection = choice ?? EpisodePlaybackChoice(
        file: episode.tmdbEpisodeID.flatMap { currentAvailability(season: episode.seasonNumber)?.candidates[$0]?.first },
        isFileChosen: false, pick: nil)
      let queued = QueuedEpisode.fromDetail(
        context: context, episode: episode, seasonEpisodes: list, choice: selection)
      if findDisc {
        coordinator.findDisc(for: .episode(queued, accepting: acceptance), media: media)
        return
      }
      if let disc {
        guard discOption(episode) == disc, let target = disc.target(queued) else {
          coordinator.inform("原盘已变化，请重新进入详情页")
          return
        }
        coordinator.play(target, media: media)
        return
      }
      coordinator.playEpisodeFromDetail(queued, accepting: acceptance, availability: entry(for: episode)?.availability) {
        availability, candidates in
        pendingConfirmation = (episode, context, availability, candidates)
      }
    }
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

  /// 发起试看（面板和长按菜单都从这里发起，面板已经关了）。结果显示在卡片上；卡片上看不出结果时（比如这一季已有订阅）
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
      discSearch: { choice in
        guard playback != nil else { return nil }
        return DiscSearch(apiService, media: media, episode: episode, group: groupID,
          available: discOption(episode), hasServerItem: entry.canLocateDisc && choice.file?.isManualOnly != true) { inventory in
          let session = apiService.sessionSnapshot()
          afterPanelDismiss = {
            guard apiService.isSessionUnchanged(from: session) else { return }
            play(episode, accepting: entry.panelPlaybackAcceptance, choice: inventory == nil ? choice : nil,
              disc: inventory, findDisc: inventory == nil)
          }
          panelEpisode = nil
        }
      },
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
        state.issues = EpisodeReadIssues(servers: lookup.incompleteServers, parts: lookup.missingParts)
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
  /// 胶囊最多放几季（含特别篇）、标题总字数上限。超过任一项改用下拉菜单：行头一排按钮太长不好看，也不好扫。
  static let maxChipCount = 4
  static let maxChipCharacters = 24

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

  static func fitsChips(titles: [String]) -> Bool {
    titles.count <= maxChipCount && titles.reduce(0) { $0 + $1.count } <= maxChipCharacters
  }

  static func menuGroups(_ options: [PickerOption<Int>]) -> [ShelfMenuOptionGroup<Int>] {
    let size = 50
    guard options.count > size else { return [] }

    // 特别篇在最后（见 `SeasonDisplayOrder`），单独成组，不计入季号范围。
    let regular = options.filter { $0.value != 0 }
    var groups: [ShelfMenuOptionGroup<Int>] = []
    for range in DetailPageRanges.ranges(count: regular.count, size: size) {
      let first = regular[range.lowerBound].value
      let last = regular[range.upperBound - 1].value
      let title = first == last ? "第 \(first) 季" : "第 \(first)–\(last) 季"
      groups.append(ShelfMenuOptionGroup(id: first, title: title, options: Array(regular[range])))
    }
    if let specials = options.first(where: { $0.value == 0 }) {
      groups.append(ShelfMenuOptionGroup(id: specials.value, title: nil, options: [specials]))
    }
    return groups
  }
}

// MARK: - 单集卡片

/// 单集卡片的尺寸。四张卡正好铺满左右 81pt 安全边距之间，第五张只露出一条边，提示还能往右翻。
enum EpisodeCardLayout {
  static let spacing: CGFloat = 40
  static let stillSize = CGSize(width: 410, height: 231)
  private static let gridColumnCount = 4
  static let gridStillSize: CGSize = {
    let posterGridWidth = DetailExpansionGridLayout.width(
      columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count
    )
    let gaps = CGFloat(gridColumnCount - 1) * DetailExpansionGridLayout.columnSpacing
    let width = (posterGridWidth - gaps) / CGFloat(gridColumnCount)
    return CGSize(width: width, height: width * stillSize.height / stillSize.width)
  }()
  static let gridColumns = DetailExpansionGridLayout.columns(width: gridStillSize.width, count: gridColumnCount)
  static let stillCornerRadius: CGFloat = PosterCardFocus.cornerRadius
  /// 剧照和文字之间的距离（未聚焦）。
  static let textGap: CGFloat = 18
  /// 聚焦底板比文字多出的上下留白。
  static let platterVerticalInset: CGFloat = 16
  /// 聚焦底板与放大后剧照之间的缝。
  static let platterGap: CGFloat = 10

  /// 底板左右各伸出多少：正好与放大后的剧照左右两边对齐（剧照聚焦时左右各多出 `focusedGrowth`）。
  static let platterHorizontalInset = PosterCardFocus.focusedGrowth

  /// 把一张卡滚到行的最左边、留出与第一张卡相同的 81pt 安全边距：`scrollTo` 让卡片上 x 比例为 `anchor.x` 的点
  /// 对齐行上同一比例的点，卡片左边 = anchor.x ×（行宽 − 卡宽）。
  static func leadingScrollAnchor(cardWidth: CGFloat, rowWidth: CGFloat = UIScreen.main.bounds.width) -> UnitPoint {
    let travel = rowWidth - cardWidth
    guard travel > 0 else { return .leading }
    return UnitPoint(x: min(1, 81 / travel), y: 0.5)
  }

  /// 聚焦时文字下移多少：让底板顶边落在放大后剧照下方 `platterGap` 处。
  static func focusedTextOffset(stillSize: CGSize) -> CGFloat {
    PosterCardFocus.focusedVerticalGrowth(forImageSize: stillSize) + platterGap + platterVerticalInset - textGap
  }
}

struct EpisodeShelfRow<Card: View>: View {
  @EnvironmentObject private var apiService: APIService
  let episodes: ArraySlice<MoviePilotEpisode>
  let focusedEpisodeID: MoviePilotEpisode.ID?
  /// 行容器决定的初始续播位置。只滚动，不移动焦点。
  /// 图片按它为中心加载，前面的集先不下载。
  var scrollTargetID: MoviePilotEpisode.ID? = nil
  /// 本行当前看着的那一集变了：用户聚焦的单集，或开始浏览前由续播提示指定的单集。
  /// 它也是卡片窗口的中心，行容器据此决定跳过行头后停在哪一集，不会写一个没渲染的卡。
  var onAnchorChange: ((MoviePilotEpisode.ID?) -> Void)? = nil
  @ViewBuilder let card: (MoviePilotEpisode, Bool) -> Card
  private var memoryOptimization = MemoryOptimizationSettings()
  /// 跟着本横排的身份走：换页、换剧集组时横排重建、滚回开头，锚点随之清空，不沿用上一次浏览的位置。
  @State private var imageAnchorID: MoviePilotEpisode.ID?

  var body: some View {
    let anchorID = focusedEpisodeID ?? imageAnchorID ?? scrollTargetID
    let anchorIndex = episodes.firstIndex { $0.id == anchorID }
      .map { $0 - episodes.startIndex }
    ScrollViewReader { proxy in
    FocusedCardScrollView(inset: 81) {
      HStack(alignment: .top, spacing: EpisodeCardLayout.spacing) {
        FocusShelfCards(
          items: episodes, anchorID: anchorID, width: EpisodeCardLayout.stillSize.width,
          spacing: EpisodeCardLayout.spacing
        ) { offset, episode in
          card(episode, ImageLoadWindow.containsHorizontalItem(
            at: offset, itemCount: episodes.count, anchorIndex: anchorIndex, cardKind: .episode,
            usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
          ))
        }
      }
      .padding(.horizontal, 81)
      .padding(.top, 25)
      .padding(.bottom, 30)
    }
    .scrollClipDisabled()
    .focusSection()
    .onChange(of: focusedEpisodeID, initial: true) { _, id in
      if let id { imageAnchorID = id }
    }
    // 在锚点对应的卡片已经挂载后定位。用户已开始选集时，续播提示不能拉走横排。
    .onChange(of: imageAnchorID, initial: true) { _, id in
      onAnchorChange?(id)
      guard let id, id == scrollTargetID, focusedEpisodeID == nil else { return }
      proxy.scrollTo(id, anchor: EpisodeCardLayout.leadingScrollAnchor(cardWidth: EpisodeCardLayout.stillSize.width))
    }
    .onChange(of: scrollTargetID, initial: true) { _, id in
      guard let id, focusedEpisodeID == nil, episodes.contains(where: { $0.id == id }) else { return }
      imageAnchorID = id
    }
    }
  }
}

private struct EpisodeCard: View {
  let episode: MoviePilotEpisode
  let stillURL: URL?
  let stillSize: CGSize
  let loadsImage: Bool
  let status: EpisodeEntry.CardStatus?
  /// 看过一部分时的已播放进度（0…1）。
  let watchProgress: Double?
  let accessibilityStatus: String?
  /// 长按菜单，至少有「详情」。
  let menuActions: [EpisodeEntry.MenuAction]
  let onSelect: () -> Void
  let onPlayPause: () -> Void
  let onMenuAction: (EpisodeEntry.MenuAction) -> Void
  let onFocus: ((Bool) -> Void)?

  @FocusState private var isFocused: Bool

  var body: some View {
    Button(action: onSelect) {
      EpisodeCardContent(
        episode: episode, stillURL: stillURL, isFocused: isFocused,
        stillSize: stillSize, loadsImage: loadsImage, status: status, watchProgress: watchProgress
      )
      .contentShape(.rect)
    }
    .buttonStyle(PosterCardButtonStyle())
    .focusEffectDisabled()
    .focused($isFocused)
    // 放进页头上移的横排时自动参与，见 `FocusLiftRowHeader`。
    .focusLiftCard(isFocused: isFocused)
    .onChange(of: isFocused) { _, focused in onFocus?(focused) }
    .onPlayPauseCommand(perform: onPlayPause)
    // 菜单一直挂着，只换里面的项：状态到了时卡片不重建，焦点不丢。
    .contextMenu {
      ForEach(menuActions, id: \.menuID) { action in
        Button { onMenuAction(action) } label: {
          Label(action.title, systemImage: action.systemImage)
        }
      }
    }
    .accessibilityLabel(episode.cardTitle)
    .accessibilityValue(
      (episode.metadata + [accessibilityStatus, watchProgress.map { "已播放 \(Int(($0 * 100).rounded()))%" }]
        .compactMap { $0 }).joined(separator: "，"))
    .accessibilityActions {
      ForEach(menuActions, id: \.menuID) { action in
        Button(action.title) { onMenuAction(action) }
      }
    }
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

extension EpisodeEntry.MenuAction {
  fileprivate var title: String {
    switch self {
    case .play: "播放"
    case .startTrial: "试看这一集"
    case .cancelTrial: EpisodeTrialHoldNotice.cancelTitle
    case .details: "详情"
    }
  }

  fileprivate var systemImage: String {
    switch self {
    case .play: AppSymbol.play
    case .startTrial: AppSymbol.subscriptionTrial
    case .cancelTrial: AppSymbol.unsubscribe
    case .details: AppSymbol.details
    }
  }

  fileprivate var menuID: String {
    switch self {
    case .play: "play"
    case .startTrial: "startTrial"
    case .cancelTrial(let id): "cancelTrial-\(id)"
    case .details: "details"
    }
  }
}

/// 卡片内容：剧照在上（能播放时角上是播放图标和时长），「第几集 · 日期」、标题、两行简介在下。
/// 聚焦时剧照放大、投影并淡入高光，文字下面出现一块与放大后剧照同宽的底板。
/// 聚焦与按下外观与其他图片卡片共用 `PosterCardFocus`。
struct EpisodeCardContent: View {
  let episode: MoviePilotEpisode?
  var stillURL: URL?
  var isFocused = false
  var stillSize = EpisodeCardLayout.stillSize
  var loadsImage = true
  /// 能不能播、试看到哪一步，画在剧照上（见 `EpisodeCardStatusOverlay`）。
  var status: EpisodeEntry.CardStatus?
  /// 能播放、看过一部分时的已播放进度（0…1）。
  var watchProgress: Double? = nil

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: EpisodeCardLayout.textGap) {
      still
        .posterCardFocusLift(
          isFocused: isFocused, width: stillSize.width, cornerRadius: EpisodeCardLayout.stillCornerRadius)
      EpisodeCardText(
        episode: episode, focusProgress: isFocused ? 1 : 0, stillSize: stillSize,
        // 剧照角上没有显示时长时（不能播、试看中、状态还没读到），时长写在第一行，每张卡正好出现一次。
        showsRuntime: status != .playable
      )
    }
    .frame(width: stillSize.width, alignment: .leading)
    .posterCardFocusAnimation(isFocused: isFocused)
  }

  private var still: some View {
    ZStack {
      Rectangle()
        .fill(Color(white: 0.12))
      Image(systemName: AppSymbol.imagePlaceholder)
        .font(.title3)
        .foregroundStyle(.secondary)
      if episode != nil {
        PageManagedImage(
          url: stillURL,
          processor: DownsamplingImageProcessor(size: stillSize),
          isEnabled: loadsImage,
          participatesInPageLifecycle: true,
          skipsMemoryCache: true
        )
        // 下沿浅渐变每张剧照都铺，不论能不能播：一行里画面相近的剧照不会有的压暗、有的不压暗。
        ImageBadgeScrim.bottomLayer(imageHeight: stillSize.height)
      }
      if let status {
        EpisodeCardStatusOverlay(
          status: status, stillSize: stillSize, runtimeText: episode?.runtimeText, watchProgress: watchProgress,
          isFocused: isFocused)
          .transition(.opacity)
      }
    }
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: status)
    .frame(width: stillSize.width, height: stillSize.height)
    .accessibilityHidden(true)
  }
}

/// 卡片的文字部分。三行都预留行高，所有卡片、状态行一样高。
struct EpisodeCardText: View, Animatable {
  let episode: MoviePilotEpisode?
  nonisolated var focusProgress: CGFloat = 0
  var stillSize = EpisodeCardLayout.stillSize
  /// 第一行是否带时长；能播放的卡片时长在剧照角上，这里不重复。
  var showsRuntime = true

  nonisolated var animatableData: CGFloat {
    get { focusProgress }
    set { focusProgress = newValue }
  }

  /// 弹簧动画会略冲过 0…1，颜色混合和底板透明度只取这个范围。
  private var clampedProgress: Double { Double(min(max(focusProgress, 0), 1)) }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(episode?.eyebrow(includesRuntime: showsRuntime) ?? "第 1 集 · 45 分钟 · 2024-01-01")
        .font(.caption2)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1, reservesSpace: true)
      Text(episode?.displayTitle ?? "剧集标题")
        .font(.caption.bold())
        .foregroundStyle(Color.secondary.mix(with: .primary, by: clampedProgress))
        .lineLimit(1, reservesSpace: true)
      Text(episode.map { $0.displayOverview ?? "暂无简介" } ?? "单集简介\n单集简介")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2, reservesSpace: true)
        .padding(.top, 2)
    }
    .multilineTextAlignment(.leading)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      // 底板只画在背景里往外伸，不改变卡片的布局尺寸。
      RoundedRectangle(cornerRadius: EpisodeCardLayout.stillCornerRadius, style: .continuous)
        .fill(Color.white.opacity(0.18 * clampedProgress))
        .padding(.horizontal, -EpisodeCardLayout.platterHorizontalInset)
        .padding(.vertical, -EpisodeCardLayout.platterVerticalInset)
    }
    .compositingGroup()
    .offset(y: EpisodeCardLayout.focusedTextOffset(stillSize: stillSize) * focusProgress)
  }
}

// MARK: - 状态

/// 行里还没有单集可显示时：剧照大小、可聚焦的状态卡，能重试时按钮在它右侧。
/// 加载中、失败、为空是同一张卡，状态变化时焦点留在原地。下面按卡片文字预留同样高度，内容到了行高不跳。
private struct EpisodeShelfStatusRow: View {
  let status: ShelfStatusCard.Status
  var statusFocus: FocusState<EpisodeRowFocus?>.Binding
  let stillSize: CGSize
  let onRetry: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: EpisodeCardLayout.textGap) {
      HStack(spacing: EpisodeCardLayout.spacing) {
        ShelfStatusCard(
          status: status, size: stillSize,
          focusStyle: .focusable(isFocused: statusFocus.wrappedValue == .status)
        )
          .focused(statusFocus, equals: .status)
        if let onRetry {
          Button("重试", systemImage: AppSymbol.retry, action: onRetry)
        }
      }
      EpisodeCardText(episode: nil, stillSize: stillSize)
        .frame(width: stillSize.width)
        .hidden()
        .accessibilityHidden(true)
    }
  }
}

extension MoviePilotEpisode {
  var episodeLabel: String? {
    combinedLabel ?? episodeNumber.flatMap { $0 >= 0 ? "第 \($0) 集" : nil }
  }

  /// 详情 Sheet 标题：「第 N 集 · 标题」。
  var cardTitle: String {
    let parts = [episodeLabel, trimmedNonEmpty([name])].compactMap { $0 }
    return parts.isEmpty ? "单集详情" : parts.joined(separator: " · ")
  }

  /// 卡片标题：单集名；没有名字时用「第 N 集」。
  var displayTitle: String {
    trimmedNonEmpty([name]) ?? episodeLabel ?? "单集"
  }

  /// 卡片顶行小字：「第 N 集 · 45 分钟 · 2024-01-01」。
  /// 能播放的卡片时长跟着剧照角上的播放图标显示，这一行就不带时长（`includesRuntime` 为 false）。
  func eyebrow(includesRuntime: Bool) -> String {
    [episodeLabel, includesRuntime ? runtimeText : nil, trimmedNonEmpty([airDate])]
      .compactMap { $0 }.joined(separator: " · ")
  }

  /// 时长：「45 分钟」；没有或为 0 时不显示。
  var runtimeText: String? {
    runtimeMinutes.flatMap { $0 > 0 ? "\($0) 分钟" : nil }
  }

  /// 时长与播出日期（读屏用，不分能不能播都读出来）
  var metadata: [String] {
    [runtimeText, trimmedNonEmpty([airDate])].compactMap { $0 }
  }

  var displayOverview: String? {
    trimmedNonEmpty([overview])
  }
}
