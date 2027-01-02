import Kingfisher
import SwiftUI

struct SubscribeSeasonView: View {
  @EnvironmentObject private var apiService: APIService
  @StateObject private var viewModel: SubscribeSeasonViewModel
  @ObservedObject var imageLifecycle: PageImageLifecycle
  /// 能收藏单季的媒体库剧集条目，查到之前为 nil。
  @State private var favoriteSeries: FavoriteTarget?
  private let seriesSource: SubscribeSeasonRequest.FavoriteSeries

  init(
    apiService: APIService,
    mediaInfo: MediaInfo,
    initialSeason: Int? = nil,
    initialEpisodeGroup: String? = nil,
    seriesSource: SubscribeSeasonRequest.FavoriteSeries = .lookup(),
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
        let target = await favorites.favoriteSeries(for: viewModel.mediaInfo, source: seriesSource)
        guard !Task.isCancelled else { return }
        favoriteSeries = target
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
  /// 能收藏单季的媒体库剧集条目。
  var favoriteSeries: FavoriteTarget?
  var onSeasonTap: ((TmdbSeason) -> Void)? = nil
  var onMoreTapped: (() -> Void)? = nil

  @Environment(\.scenePhase) private var scenePhase
  /// 打开着季面板的那一季：按下季卡片打开，订阅、取消订阅都在面板里。
  @State var selectedSeasonDetail: SeasonCard? = nil
  #if TESTING
    /// Sheet 不继承外层的按钮样式，在面板内部挂载按键探针。
    var decorateSeasonSheetForTesting: ((SeasonDetailSheet) -> AnyView)?
  #endif
  /// 季面板关掉后要做的事：订阅表单、取消确认不能叠在面板上弹出，先关面板再弹。
  @State private var pendingSeasonAction: (card: SeasonCard, action: SeasonDetailSheet.Action)?
  @State private var seasonPageOffset = 0
  @FocusState private var focusedSeasonId: String?
  @FocusState private var focusedStatus: Bool
  @Environment(\.isEnabled) private var isEnabled

  /// 详情页只请求焦点，不反向清空它。用货架的实际获焦状态确认交接，避免误认写入的请求值。
  @FocusState private var shelfHasFocus: Bool
  @FocusState private var shelfHeaderHasFocus: Bool

  @ViewBuilder
  private var seasonEntryAction: some View {
    if let seasonEntry, seasonEntry.wrappedValue, isEnabled, !viewModel.isAwaitingSeasonData {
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
    let refresh = viewModel.pendingGroupRefresh
    Group {
      switch layout {
      case .shelf:
        VStack(spacing: 0) {
          shelfHeader
          if viewModel.seasonInfos.isEmpty || viewModel.hasSeasonLoadError {
            status
          } else {
            shelf
              .environment(\.cardImageRetention, .episodeShelf)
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
    .onChange(of: viewModel.selectedGroupId) { _, _ in seasonPageOffset = 0 }
    .task(id: refresh) {
      guard let refresh, viewModel.pendingGroupRefresh == refresh else { return }
      await viewModel.fetchSeasons()
    }
    .background {
      if hostsSubscriptionActions {
        SeasonSubscriptionPresentation(viewModel: viewModel, allowsEpisodeGroupRequests: allowsEpisodeGroupRequests)
      }
    }
    .onReceive(apiService.navigationResets) { _ in
      pendingSeasonAction = nil
      selectedSeasonDetail = nil
    }
    .onChange(of: selectedSeasonDetail != nil && selectedSeasonDetail?.current(in: viewModel) == nil, initial: true) { _, expired in
      if expired { selectedSeasonDetail = nil }
    }
    .sheet(item: $selectedSeasonDetail, onDismiss: runAfterSeasonSheetDismiss) { card in
      if let current = card.current(in: viewModel) {
        let sheet = SeasonDetailSheet(
          season: current.season, mediaInfo: viewModel.mediaInfo, panel: seasonPanel(for: current.season),
          favorites: apiService.sessionScope.favorites, watchMarks: apiService.sessionScope.watchMarks,
          favoriteChild: viewModel.isAwaitingSeasonData ? nil : current.favoriteChild(series: favoriteSeries, viewModel: viewModel)
        ) { action in
          pendingSeasonAction = (current, action)
          selectedSeasonDetail = nil
        }
        #if TESTING
          if let decorateSeasonSheetForTesting { decorateSeasonSheetForTesting(sheet) } else { sheet }
        #else
          sheet
        #endif
      }
    }
  }

  /// 货架、网格和季面板共用卡片身份，缺号、特别篇和重复季号各自独立。
  struct SeasonCard: Identifiable {
    let id: String
    let season: TmdbSeason
    let group: String
    private let hasUniqueNumber: Bool

    /// 季表刷新可能补全资料或改变排序。只有同组且新旧季表中季号都唯一时才按季号更新面板。
    func current(in model: SubscribeSeasonViewModel) -> Self? {
      guard group == model.selectedGroupId, !model.hasSeasonLoadError else { return nil }
      let seasons = model.seasonInfos
      if seasons.contains(season) { return self }
      guard hasUniqueNumber, let number = season.subscriptionSeason else { return nil }
      let matches = seasons.indices.filter { seasons[$0].subscriptionSeason == number }
      guard matches.count == 1, let index = matches.first else { return nil }
      return Self(seasons[index], group: group, index: index, hasUniqueNumber: true)
    }

    func favoriteChild(series: FavoriteTarget?, viewModel: SubscribeSeasonViewModel) -> FavoriteChild? {
      guard group == viewModel.selectedGroupId else { return nil }
      return .season(season, series: series, media: viewModel.mediaInfo, group: group, seasons: viewModel.seasonInfos)
    }

    init(_ season: TmdbSeason, group: String, index: Int, hasUniqueNumber: Bool = false) {
      self.season = season
      self.group = group
      self.hasUniqueNumber = hasUniqueNumber
      let number = season.season_number.map(String.init) ?? "missing"
      id = "season:\(group):\(number):\(index)"
    }
  }

  func seasonCards(_ seasons: ArraySlice<TmdbSeason>) -> [SeasonCard] {
    let counts = viewModel.seasonInfos.reduce(into: [Int: Int]()) { counts, season in
      if let number = season.subscriptionSeason { counts[number, default: 0] += 1 }
    }
    return seasons.indices.map { index in
      let season = seasons[index]
      return SeasonCard(season, group: viewModel.selectedGroupId, index: index,
        hasUniqueNumber: season.subscriptionSeason.flatMap { counts[$0] } == 1)
    }
  }

  private func expandedGrid(imageLifecycle: PageImageLifecycle) -> some View {
    let allSeasons = viewModel.hasSeasonLoadError ? [] : viewModel.seasonInfos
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
    episodeGroupMenu.control(defaultSeasons: viewModel.defaultSeasonInfos)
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

    // 卡片只显示状态，不写「订阅」这类操作提示：按下和长按都打开季面板，在面板里订阅或取消。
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
      // 和「已订阅」一起放不下时不写集数。
      bottomLeftShorterTexts: statusText.map { [$0] } ?? [],
      bottomLeftSecondaryText: panel.subscriptionBadge,
      source: nil,
      showBadges: showBadges,
      loadsImage: loadsImages,
      action: { selectedSeasonDetail = card },
      onFocus: onFocus
    )
    .cardLongPress { selectedSeasonDetail = card }
  }

  /// 卡片角标和季面板共享同一季的状态。未知季只展示元数据。
  func seasonPanel(for season: TmdbSeason) -> SeasonDetailSheet.Panel {
    guard let seasonNumber = season.subscriptionSeason else { return .init() }
    let isSubscribed = viewModel.isSeasonSubscribed(seasonNumber)
    let isHeldByTrial = viewModel.isSeasonHeldByEpisodeTrial(seasonNumber)
    let isCancellingTrial = viewModel.isSeasonCancellingTrial(seasonNumber)
    let isProcessing = viewModel.isSeasonSubscribing(seasonNumber)
    var panel = SeasonDetailSheet.Panel(
      libraryStatus: viewModel.getStatusText(season: seasonNumber), isInLibrary: viewModel.isSeasonInLibrary(seasonNumber))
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
    // 可以先看季简介，等当前编排的状态核对完成再提供订阅操作。
    if viewModel.isAwaitingSeasonData { panel.action = nil }
    panel.isProcessing = isProcessing
    if isProcessing || isCancellingTrial { panel.subscriptionBadge = isHeldByTrial ? "取消试看中" : "处理中" }
    return panel
  }

  /// 面板退出和订阅复核期间都可能换组或更新季表，只执行按下时的那一季和操作。
  private func runAfterSeasonSheetDismiss() {
    guard let pending = pendingSeasonAction else { return }
    pendingSeasonAction = nil
    guard let card = pending.card.current(in: viewModel), let number = card.season.subscriptionSeason,
      seasonPanel(for: card.season).action == pending.action else { return }
    switch pending.action {
    case .subscribe, .unsubscribe:
      let source = navigationCoordinator.sourceToken()
      viewModel.startSeasonAction(season: card.season, isSubscribed: pending.action == .unsubscribe) {
        navigationCoordinator.isCurrent(source) && selectedSeasonDetail == nil && pendingSeasonAction == nil
          && !viewModel.isAwaitingSeasonData && card.current(in: viewModel) != nil
      }
    case .cancelTrial:
      viewModel.episodeTrialNoticeSeason = number
    }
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
    /// 媒体库里至少有这一季的一部分，收藏和已看按钮先占住位置。
    var isInLibrary = false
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
  var watchMarks: ManualWatchMarks?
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
          ChildFavoriteButton(
            favorites: favorites, child: favoriteChild, expected: panel.isInLibrary, watchMarks: watchMarks)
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
