import Kingfisher
import SwiftUI

struct SubscribeSeasonView: View {
  @EnvironmentObject private var apiService: APIService
  @StateObject private var viewModel: SubscribeSeasonViewModel
  @ObservedObject var imageLifecycle: PageImageLifecycle
  /// 能收藏单季的本地剧集条目，查到之前为 nil。
  @State private var favoriteSeries: FavoriteTarget?
  private let seriesSource: SubscribeSeasonRequest.FavoriteSeries

  init(
    apiService: APIService,
    mediaInfo: MediaInfo,
    initialSeason: Int? = nil,
    initialEpisodeGroup: String? = nil,
    seriesSource: SubscribeSeasonRequest.FavoriteSeries = .lookup,
    imageLifecycle: PageImageLifecycle
  ) {
    self.imageLifecycle = imageLifecycle
    self.seriesSource = seriesSource
    _viewModel = StateObject(
      wrappedValue: SubscribeSeasonViewModel(
        mediaInfo: mediaInfo,
        initialSeason: initialSeason,
        initialEpisodeGroup: initialEpisodeGroup,
        apiService: apiService
      ))
  }

  var body: some View {
    SubscribeSeasonContentView(viewModel: viewModel, layout: .grid(imageLifecycle), favoriteSeries: favoriteSeries)
      .task { await viewModel.loadSeasonManagementData() }
      .task {
        let favorites = apiService.sessionScope.favorites
        switch seriesSource {
        case .known(let itemID): favoriteSeries = itemID
        case .lookup: favoriteSeries = await favorites.favoriteSeries(for: viewModel.mediaInfo)
        }
      }
  }
}

enum SeasonLayout {
  case shelf
  case grid(PageImageLifecycle)
}

extension SubscribeSeasonViewModel {
  var seasonShelfHasHeaderControls: Bool {
    EpisodeGroupMenu.isVisible(in: episodeGroupCatalog) || seasonInfos.count > 10
  }

  /// Hero 预览没有行头。进入内容页后，即使分季数据为空，剧集组菜单仍能接住焦点。
  func seasonShelfHasFocusTarget(showsHeader: Bool) -> Bool {
    if showsHeader && seasonShelfHasHeaderControls { return true }
    return !showsLoadingState && (hasSeasonLoadError || !seasonInfos.isEmpty)
  }
}

/// 季订阅弹窗和数据刷新跟随所属页面。详情页可以独立增删分季行，不影响已打开的表单和确认框。
struct SeasonSubscriptionPresentation: View {
  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var notificationManager: NotificationManager
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject var viewModel: SubscribeSeasonViewModel
  let allowsEpisodeGroupRequests: Bool

  /// 提示框对应的那一季已经在取消试看：只说明，不再提供取消。
  private var noticeIsCancelling: Bool {
    viewModel.episodeTrialNoticeSeason.map(viewModel.isSeasonCancellingTrial) == true
  }

  var body: some View {
    let session = apiService.sessionSnapshot()
    Color.clear
      .allowsHitTesting(false)
      .task(id: allowsEpisodeGroupRequests ? viewModel.episodeGroupCatalog.loadKey(session: session) : nil) {
        guard allowsEpisodeGroupRequests, apiService.isSessionUnchanged(from: session) else { return }
        try? await viewModel.loadEpisodeGroups()
      }
      .onReceive(apiService.navigationResets) { _ in
        viewModel.sheetSubscribe = nil
        viewModel.showUnsubscribeConfirm = nil
        viewModel.episodeTrialNoticeSeason = nil
      }
      .sheet(item: $viewModel.sheetSubscribe) { subscribe in
        SubscribeSheet(apiService: apiService, subscribe: subscribe, isNewSubscription: true) {
          Task {
            await viewModel.checkSeasonsStatus()
            await viewModel.checkSubscriptionStatus(forceRefresh: true)
          }
        }
      }
      .alert(
        SubscriptionCancelConfirmation.title,
        isPresented: Binding(
          get: { viewModel.showUnsubscribeConfirm != nil },
          set: { if !$0 { viewModel.showUnsubscribeConfirm = nil } }
        ),
        // 按钮拿到的是打开确认框时的那一份：点按时确认框可能已经先把状态清掉了。
        presenting: viewModel.showUnsubscribeConfirm
      ) { confirmed in
        Button("取消", role: .cancel) {}
        Button(SubscriptionCancelConfirmation.confirmButtonTitle, role: .destructive) {
          Task { await viewModel.unsubscribeSeason(confirmed) }
        }
      } message: { confirmed in
        Text(viewModel.unsubscribeConfirmationMessage(for: confirmed))
      }
      .episodeTrialNotice(
        isPresented: Binding(
          get: { viewModel.episodeTrialNoticeSeason != nil },
          set: { if !$0 { viewModel.episodeTrialNoticeSeason = nil } }
        ),
        context: .manage, isCancelling: noticeIsCancelling, canCancel: viewModel.canCancelEpisodeTrial
      ) {
        guard let season = viewModel.episodeTrialNoticeSeason else { return }
        Task { await viewModel.cancelEpisodeTrial(season: season) }
      }
      .onChange(of: scenePhase) { _, phase in
        guard phase == .active else { return }
        Task {
          // 前台恢复同时重查"每季入库状态"：后台期间媒体库可能已变化，陈旧
          // availability 不只让角标过时，还会作为 best_version 默认进入新建订阅。
          await viewModel.checkSeasonsStatus()
          await viewModel.checkSubscriptionStatus(forceRefresh: true)
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .subscriptionDidUpdate)) { update in
        guard update.object as? SubscribeSeasonViewModel !== viewModel else { return }
        Task {
          await viewModel.checkSubscriptionStatus(forceRefresh: true)
        }
      }
      .task { await viewModel.followEpisodeTrials() }
      .task { await viewModel.followEpisodeTrialReadiness() }
      .onChange(of: viewModel.errorMessage, initial: true) { _, newValue in
        if let message = newValue {
          notificationManager.show(message: message, type: .error)
          viewModel.errorMessage = nil
        }
      }
  }
}

struct SubscribeSeasonContentView: View {
  private static let seasonPageSize = 100

  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var apiService: APIService
  @ObservedObject var viewModel: SubscribeSeasonViewModel
  var layout: SeasonLayout = .shelf
  var title: String? = nil
  var showBadges: Bool = true
  var loadsImages: Bool = true
  var seasonEntry: Binding<Bool>?
  var hostsSubscriptionActions = true
  var allowsEpisodeGroupRequests = true
  /// 能收藏单季的本地剧集条目。
  var favoriteSeries: FavoriteTarget?
  var onSeasonTap: ((TmdbSeason) -> Void)? = nil
  var onMoreTapped: (() -> Void)? = nil

  @Environment(\.scenePhase) private var scenePhase
  /// 打开着季面板的那一季：按下季卡片打开，订阅、取消订阅都在面板里。
  @State private var selectedSeasonDetail: SeasonCard?
  /// 季面板关掉后要做的事：订阅表单、取消确认不能叠在面板上弹出，先关面板再弹。
  @State private var afterSeasonSheetDismiss: (() -> Void)?
  @State private var seasonPageOffset = 0
  @FocusState private var focusedSeasonId: String?
  @FocusState private var focusedStatus: Bool
  @Environment(\.isEnabled) private var isEnabled

  /// 详情页只请求焦点，不反向清空它。用货架的实际获焦状态确认交接，避免误认写入的请求值。
  @FocusState private var shelfHasFocus: Bool
  @FocusState private var shelfHeaderHasFocus: Bool

  @ViewBuilder
  private var seasonEntryAction: some View {
    if let seasonEntry, seasonEntry.wrappedValue, isEnabled, !viewModel.showsLoadingState {
      PresentationReadyAction(
        isEnabled: scenePhase == .active,
        requiresNavigationTop: true,
        contentFocusMatches: shelfHasFocus,
        onContentFocus: { seasonEntry.wrappedValue = false },
        maximumAttempts: 30,
        onAttemptsExhausted: { seasonEntry.wrappedValue = false }
      ) {
        guard seasonEntry.wrappedValue, !shelfHasFocus else { return }
        if !viewModel.hasSeasonLoadError, let first = viewModel.seasonInfos.first {
          focusedSeasonId = SeasonCard(first, group: viewModel.selectedGroupId, index: 0).id
        } else {
          focusedStatus = true
        }
      }
    }
  }

  private func performSeasonAction(_ season: TmdbSeason, isSubscribed: Bool) {
    let source = navigationCoordinator.sourceToken()
    viewModel.startSeasonAction(season: season, isSubscribed: isSubscribed) {
      navigationCoordinator.isCurrent(source) && selectedSeasonDetail == nil && afterSeasonSheetDismiss == nil
    }
  }

  static func performSeasonPrimaryAction(
    season: TmdbSeason,
    isSubscribed: Bool,
    onSeasonTap _: ((TmdbSeason) -> Void)?,
    showUnsubscribeConfirm: (Int) -> Void,
    prepareSubscription: (Int) -> Void
  ) {
    guard let seasonNumber = season.subscriptionSeason else { return }
    if isSubscribed {
      showUnsubscribeConfirm(seasonNumber)
    } else {
      prepareSubscription(seasonNumber)
    }
  }

  var body: some View {
    Group {
      switch layout {
      case .shelf:
        VStack(spacing: 0) {
          shelfHeader
          if viewModel.seasonInfos.isEmpty || viewModel.isLoading || viewModel.hasSeasonLoadError {
            status
          } else {
            shelf
          }
        }
        .focusLiftRow(cardImageSize: MediaCard.defaultPosterSize)
        .focused($shelfHasFocus)
        .onChange(of: shelfHasFocus) { _, focused in
          if focused, seasonEntry?.wrappedValue == true { seasonEntry?.wrappedValue = false }
        }
        .background { seasonEntryAction }
      case .grid(let imageLifecycle):
        expandedGrid(imageLifecycle: imageLifecycle)
      }
    }
    .background {
      if hostsSubscriptionActions {
        SeasonSubscriptionPresentation(viewModel: viewModel, allowsEpisodeGroupRequests: allowsEpisodeGroupRequests)
      }
    }
    .onReceive(apiService.navigationResets) { _ in
      afterSeasonSheetDismiss = nil
      selectedSeasonDetail = nil
    }
    .sheet(item: $selectedSeasonDetail, onDismiss: runAfterSeasonSheetDismiss) { card in
      let season = card.season
      let favorites = apiService.sessionScope.favorites
      SeasonDetailSheet(
        season: season, mediaInfo: viewModel.mediaInfo, panel: seasonPanel(for: season),
        favorites: favorites, favoriteChild: card.favoriteChild(series: favoriteSeries, viewModel: viewModel)
      ) { action in
        performPanelAction(action, on: season)
      }
    }
  }

  /// 货架、网格和季面板共用卡片身份，缺号、特别篇和重复季号各自独立。
  struct SeasonCard: Identifiable {
    let id: String
    let season: TmdbSeason
    let group: String

    func favoriteChild(series: FavoriteTarget?, viewModel: SubscribeSeasonViewModel) -> FavoriteChild? {
      guard let series, let number = season.subscriptionSeason, group == viewModel.selectedGroupId else { return nil }
      guard !group.isEmpty else { return FavoriteChild(series: series, season: number) }
      let ref = MediaServerItemRef(itemID: series.itemID, server: series.server,
        origin: series.destination.map(LibraryItemOrigin.server) ?? .current)
      guard let context = EpisodePlaybackContext(media: viewModel.mediaInfo, episodeGroup: group,
        seasons: viewModel.seasonInfos.compactMap(\.subscriptionSeason), libraryItem: ref) else { return nil }
      return FavoriteChild(series: series, season: number, groupSeason: .init(context: context, count: season.episode_count))
    }

    init(_ season: TmdbSeason, group: String, index: Int) {
      self.season = season
      self.group = group
      let number = season.season_number.map(String.init) ?? "missing"
      id = "season:\(group):\(number):\(index)"
    }
  }

  func seasonCards(_ seasons: ArraySlice<TmdbSeason>) -> [SeasonCard] {
    seasons.indices.map { SeasonCard(seasons[$0], group: viewModel.selectedGroupId, index: $0) }
  }

  private func expandedGrid(imageLifecycle: PageImageLifecycle) -> some View {
    let allSeasons = viewModel.isLoading || viewModel.hasSeasonLoadError ? [] : viewModel.seasonInfos
    let page = DetailPageRanges.current(
      count: allSeasons.count, size: Self.seasonPageSize, offset: seasonPageOffset
    )
    let seasons = allSeasons[page]
    let cards = seasonCards(seasons)
    return DetailExpansionGrid(
      columns: MediaCard.defaultGridColumns,
      itemIDs: cards.map(\.id),
      imageLifecycle: imageLifecycle,
      cardFocus: $focusedSeasonId,
      firstFocus: cards.first?.id,
      lastFocus: cards.last?.id
    ) {
      DetailExpansionHeader(title: "订阅   \(viewModel.mediaInfo.title ?? "")") {
        if allSeasons.count > Self.seasonPageSize || episodeGroupMenu.isVisible {
          HStack(spacing: 20) {
            Spacer(minLength: 0)
            if allSeasons.count > Self.seasonPageSize {
              seasonPagePicker(allSeasons, page: page)
            }
            episodeGroupPicker
          }
          .focusSection()
        }
      }
    } status: {
      // 独立的季订阅页是整页：加载转圈改由外层 pageLoadingOverlay 居中；详情页里的分季区块仍原位转圈。
      if !viewModel.showsLoadingState {
        status
      }
    } card: { index, onFocus in
      seasonCard(cards[index], onFocus: onFocus)
        .focused($focusedSeasonId, equals: cards[index].id)
    }
    .pageLoadingOverlay(viewModel.showsLoadingState)
  }

  private func seasonPagePicker(_ seasons: [TmdbSeason], page: Range<Int>) -> some View {
    ShelfMenuPicker(
      title: "季数范围",
      selection: Binding(get: { page.lowerBound }, set: { seasonPageOffset = $0 }),
      options: DetailPageRanges.ranges(count: seasons.count, size: Self.seasonPageSize).map { range in
        PickerOption(title: Self.seasonPageTitle(range, numbers: seasons[range].map(\.season_number)), value: range.lowerBound)
      }
    )
    .fixedSize(horizontal: true, vertical: false)
  }

  /// 季数范围的名字。特别篇排在最后（见 `SeasonDisplayOrder`），不计入季号范围，单独写在后面。
  /// 正片季号对不上（不递增、缺季号）时按位置写「第 x–y 项」。
  static func seasonPageTitle(_ range: Range<Int>, numbers: [Int?]) -> String {
    let regular = numbers.filter { $0 != 0 }
    guard regular.count < numbers.count, !regular.isEmpty else {
      return DetailPageRanges.title(for: range, numbers: numbers, unit: "季")
    }
    let regularRange = range.lowerBound..<(range.lowerBound + regular.count)
    let title = DetailPageRanges.title(for: regularRange, numbers: regular, unit: "季")
    return title.hasPrefix("第 ") ? DetailPageRanges.title(for: range, numbers: [], unit: "季") : "\(title) · 特别篇"
  }

  private var episodeGroupMenu: EpisodeGroupMenu {
    EpisodeGroupMenu(catalog: viewModel.episodeGroupCatalog, selection: $viewModel.selectedGroupId)
  }

  private var episodeGroupPicker: some View {
    episodeGroupMenu
      .control(defaultSeasons: viewModel.defaultSeasonInfos)
      .onChange(of: viewModel.selectedGroupId) { _, _ in
        seasonPageOffset = 0
        Task { await viewModel.fetchSeasons() }
      }
  }

  /// 控件不上移，聚焦的海报长高后靠这段留白隔开；只有文字标题时标题自己上移，不用补。
  private var headerControlClearance: CGFloat {
    guard viewModel.seasonShelfHasHeaderControls else { return 0 }
    return PosterCardFocus.extraTopClearance(forImageSize: MediaCard.defaultPosterSize, existingInset: 25)
  }

  @ViewBuilder
  private var shelfHeader: some View {
    if let title {
      let content = HStack {
        Text(title)
          .font(.callout)
          .bold()
          .foregroundStyle(.secondary)
          .focusLiftHeaderPart()

        Spacer()

        HStack(spacing: 20) {
          episodeGroupPicker
          if viewModel.seasonInfos.count > 10 {
            Button("展开") { onMoreTapped?() }
          }
        }
      }
      .padding(.horizontal, 89)
      .padding(.bottom, headerControlClearance)

      if viewModel.seasonShelfHasHeaderControls {
        content.focusSection().focused($shelfHeaderHasFocus)
      } else {
        content
      }
    }
  }

  @ViewBuilder
  private var status: some View {
    if viewModel.showsLoadingState {
      FirstLoadIndicator()
    } else if let message = viewModel.seasonLoadError {
      VStack(spacing: 16) {
        Image(systemName: AppSymbol.warning)
          .font(.system(size: 48))
          .foregroundColor(.secondary)
        Text(message)
          .foregroundColor(.secondary)
        Button {
          Task { await viewModel.retryLoadData() }
        } label: {
          HStack(spacing: 8) {
            Image(systemName: AppSymbol.retry)
            Text("重试")
          }
        }
        .focused($focusedStatus)
      }
      .frame(maxWidth: .infinity, minHeight: 200)
      .focusSection()
    } else {
      let empty = VStack(spacing: 16) {
        Image(systemName: AppSymbol.noResults)
          .font(.system(size: 48))
          .foregroundColor(.gray)
        Text("未查询到季集信息")
          .foregroundColor(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: 200)
      // 空态只接「分季订阅」的显式跳转。容器获焦先于 focusedStatus 更新，
      // 交接结束时要保留已落焦的控件，单独聚焦行头菜单则无需增加停靠点。
      if (shelfHasFocus && !shelfHeaderHasFocus) || seasonEntry?.wrappedValue == true {
        empty.focusable().focused($focusedStatus)
      } else {
        empty
      }
    }
  }

  private var shelf: some View {
    FocusedCardScrollView(inset: 81) {
      HStack(spacing: 40) {
        let displayCount = min(10, viewModel.seasonInfos.count)
        ForEach(seasonCards(viewModel.seasonInfos.prefix(displayCount))) { card in
          seasonCard(card)
            .focused($focusedSeasonId, equals: card.id)
        }
        if viewModel.seasonInfos.count > 10 {
          viewAllCard(nextSeason: viewModel.seasonInfos[displayCount])
            .focused($focusedSeasonId, equals: "more")
        }
      }
      .padding(.horizontal, 81)
      .padding(.top, 25)
      .padding(.bottom, 30)
    }
    .scrollClipDisabled()
    .focusSection()
  }

  @ViewBuilder
  private func seasonCard(
    _ card: SeasonCard,
    onFocus: ((Bool) -> Void)? = nil
  ) -> some View {
    let season = card.season
    let panel = seasonPanel(for: season)

    let title = SeasonDisplayFormatter.cardTitle(
      seasonNumber: season.season_number,
      rawName: season.name,
      airDate: season.air_date
    )
    let statusText = panel.libraryStatus
    let episodeCount = season.episode_count ?? 0
    let bottomLeft = statusText.map { "\(episodeCount) 集 · \($0)" }

    // 卡片只显示状态，不写「订阅」这类操作提示：按下打开季面板，在面板里订阅或取消。
    MediaCard(
      title: title,
      posterUrl: apiService.getSeasonPosterURL(
        posterPath: season.poster_path,
        mediaPosterPath: viewModel.mediaInfo.poster_path
      ),
      typeText: nil,
      ratingText: (season.vote_average ?? 0) > 0
        ? String(format: "%.1f", season.vote_average!) : nil,
      bottomLeftText: bottomLeft,
      bottomLeftSecondaryText: panel.subscriptionBadge,
      source: nil,
      showBadges: showBadges,
      loadsImage: loadsImages,
      action: { selectedSeasonDetail = card },
      onFocus: onFocus
    )
    .compositingGroup()
    .contextMenu {
      if let action = panel.action {
        switch action {
        case .cancelTrial:
          Button(role: .destructive) {
            guard !panel.isProcessing, let seasonNumber = season.subscriptionSeason else { return }
            viewModel.episodeTrialNoticeSeason = seasonNumber
          } label: {
            Label(EpisodeTrialHoldNotice.cancelTitle, systemImage: AppSymbol.unsubscribe)
          }
        case .unsubscribe:
          Button(role: .destructive) {
            guard !panel.isProcessing else { return }
            performSeasonAction(season, isSubscribed: true)
          } label: {
            Label("取消订阅", systemImage: AppSymbol.unsubscribe)
          }
        case .subscribe:
          Button {
            performSeasonAction(season, isSubscribed: false)
          } label: {
            Label("订阅", systemImage: AppSymbol.subscribe)
          }
        }
      }
    }
  }

  /// 卡片角标、长按菜单和季面板共享同一季的状态。未知季只展示元数据。
  func seasonPanel(for season: TmdbSeason) -> SeasonDetailSheet.Panel {
    guard let seasonNumber = season.subscriptionSeason else { return .init() }
    let isSubscribed = viewModel.isSeasonSubscribed(seasonNumber)
    let isHeldByTrial = viewModel.isSeasonHeldByEpisodeTrial(seasonNumber)
    let isCancellingTrial = viewModel.isSeasonCancellingTrial(seasonNumber)
    let isProcessing = viewModel.isSeasonSubscribing(seasonNumber)
    var panel = SeasonDetailSheet.Panel(libraryStatus: viewModel.getStatusText(season: seasonNumber))
    if isHeldByTrial {
      panel.subscriptionBadge = "试看中"
      panel.subscriptionStatus = isCancellingTrial ? "正在取消试看" : "试看中"
      if viewModel.canCancelEpisodeTrial, !isCancellingTrial { panel.action = .cancelTrial }
    } else if isSubscribed {
      panel.subscriptionBadge = "已订阅"
      panel.subscriptionStatus = viewModel.subscriptionStatusText(for: seasonNumber) ?? "已订阅"
      panel.action = .unsubscribe
    } else {
      panel.action = .subscribe
    }
    panel.isProcessing = isProcessing
    if isProcessing || isCancellingTrial { panel.subscriptionBadge = isHeldByTrial ? "取消试看中" : "处理中" }
    return panel
  }

  /// 面板里的操作：先关面板，关掉后再弹订阅表单或取消确认。按下时的意图原样交出，状态变了由下游拒绝。
  private func performPanelAction(_ action: SeasonDetailSheet.Action, on season: TmdbSeason) {
    guard let seasonNumber = season.subscriptionSeason else { return }
    switch action {
    case .subscribe:
      afterSeasonSheetDismiss = { performSeasonAction(season, isSubscribed: false) }
    case .unsubscribe:
      afterSeasonSheetDismiss = { performSeasonAction(season, isSubscribed: true) }
    case .cancelTrial:
      afterSeasonSheetDismiss = { viewModel.episodeTrialNoticeSeason = seasonNumber }
    }
    selectedSeasonDetail = nil
  }

  private func runAfterSeasonSheetDismiss() {
    let action = afterSeasonSheetDismiss
    afterSeasonSheetDismiss = nil
    action?()
  }

  @ViewBuilder
  private func viewAllCard(nextSeason: TmdbSeason) -> some View {
    MoreCard(
      titleText: "查看全部",
      posterUrl: apiService.getSeasonPosterURL(
        posterPath: nextSeason.poster_path,
        mediaPosterPath: viewModel.mediaInfo.poster_path
      ),
      loadsImage: loadsImages,
      action: {
        onMoreTapped?()
      }
    )
  }
}

/// 季面板：统一阅读 Sheet 的两栏形式（与单集面板一致）。按下季卡片打开。
///
/// 左栏是这一季的固定信息（剧名、首播日期、集数、评分）、入库和订阅状态，最下面是订阅或取消、收藏的按钮；
/// 右栏是季简介，长简介可以往下翻。不放海报：卡片上已经有这一季的海报。
struct SeasonDetailSheet: View {
  enum Action: Equatable {
    case subscribe
    case unsubscribe
    case cancelTrial
  }

  struct Panel: Equatable {
    var libraryStatus: String?
    var subscriptionBadge: String?
    var subscriptionStatus: String?
    /// nil 表示只能看（比如试看中但当前账号不能取消）。
    var action: Action?
    var isProcessing = false
  }

  let season: TmdbSeason
  let mediaInfo: MediaInfo
  var panel = Panel()
  var favorites: MediaFavorites?
  /// 这一季在对应媒体库里的条目，nil 时没有收藏按钮。
  var favoriteChild: FavoriteChild?
  var onAction: (Action) -> Void = { _ in }

  @FocusState private var focusesAction: Bool

  var body: some View {
    ReadingSheet(
      title: SeasonDisplayFormatter.name(seasonNumber: season.season_number, rawName: season.name),
      blocks: Self.blocks(for: season),
      focusesBodyByDefault: panel.action == nil,
      size: .compact
    ) {
      sidebar
    }
    // 挂在整个面板上：只挂在左栏时，打开面板的默认焦点仍会落到右上的正文。
    .defaultFocus($focusesAction, panel.action != nil)
  }

  /// 正文是季简介；没有简介时写明，不留空白页。
  static func blocks(for season: TmdbSeason) -> [ReadingBlock] {
    guard let overview = SeasonDisplayFormatter.nonEmpty(season.overview) else {
      return [ReadingBlock("暂无简介", style: .secondary)]
    }
    return ReadingSheetLayout.paragraphs(AttributedString(overview)).map { ReadingBlock($0) }
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      info
      Spacer(minLength: 24)
      VStack(spacing: 20) {
        if let action = panel.action {
          actionButton(action)
        }
        if let favorites, let favoriteChild {
          ChildFavoriteButton(favorites: favorites, child: favoriteChild)
        }
      }
    }
  }

  private func actionButton(_ action: Action) -> some View {
    let title: String
    let systemImage: String
    let loadingTitle: String
    switch action {
    case .subscribe:
      title = "订阅"
      systemImage = AppSymbol.subscribe
      loadingTitle = "订阅中"
    case .unsubscribe:
      title = "取消订阅"
      systemImage = AppSymbol.unsubscribe
      loadingTitle = "取消订阅中"
    case .cancelTrial:
      title = EpisodeTrialHoldNotice.cancelTitle
      systemImage = AppSymbol.unsubscribe
      loadingTitle = "取消试看中"
    }
    return SheetActionButton(
      title: title, systemImage: systemImage, loadingTitle: loadingTitle, isLoading: panel.isProcessing,
      focus: $focusesAction
    ) {
      onAction(action)
    }
  }

  private var info: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let title = SeasonDisplayFormatter.nonEmpty(mediaInfo.title) {
        Text(title)
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.bottom, 28)
      }

      // 与其他面板的信息标签同一组件、同一套图标；阅读 Sheet 左栏竖排，字号与豆瓣短评详情一致。
      VStack(alignment: .leading, spacing: 14) {
        if let date = SeasonDisplayFormatter.nonEmpty(season.air_date) {
          SheetInfoTag(systemImage: AppSymbol.time, text: date)
        }
        if let count = season.episode_count {
          SheetInfoTag(systemImage: AppSymbol.episodes, text: "共 \(count) 集")
        }
        if let vote = season.vote_average, vote > 0 {
          SheetInfoTag(systemImage: AppSymbol.rating, text: String(format: "%.1f", vote))
        }
        if let status = SeasonDisplayFormatter.nonEmpty(panel.libraryStatus) {
          SheetInfoTag(systemImage: AppSymbol.libraryStatus, text: status)
        }
        if let status = SeasonDisplayFormatter.nonEmpty(panel.subscriptionStatus) {
          SheetInfoTag(systemImage: AppSymbol.subscribed, text: status)
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .monospacedDigit()
    }
    .accessibilityElement(children: .combine)
  }
}
