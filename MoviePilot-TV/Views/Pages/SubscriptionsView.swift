import Combine
import SwiftUI

/// 「订阅」Tab：顶部切换订阅、日历和历史。订阅是一行摘要加六列海报墙，每张卡的左下角写这部现在怎么样；
/// 日历按播出日期排；历史是已完成的订阅，左下角写还在下载还是已完成，试看单独一栏。
/// 三处的卡片都一样：按下打开订阅状态面板，长按给详情和其他操作。
@MainActor
struct SubscriptionsView: View {
  @ObservedObject private var apiService: APIService
  private let isSelected: Bool
  @StateObject private var viewModel: SubscriptionsViewModel
  @StateObject private var history: SubscriptionHistoryViewModel
  @StateObject private var subscribers: SubscriberBadges
  @Environment(\.scenePhase) private var scenePhase

  @State private var selectedSubscribe: SubscriptionEditorRequest?
  /// 正在看状态的订阅。
  @State private var statusCard: SubscriptionCardItem?
  /// 状态面板关掉后再做的事：打开编辑面板或进详情页都要等它收完。
  @State private var afterStatusDismiss: (() -> Void)?
  /// 正在确认要不要删的历史记录。
  @State private var deletingCard: SubscriptionCardItem?
  @State private var historyRetryCount = 0
  @StateObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var notificationManager: NotificationManager

  init(apiService: APIService, isSelected: Bool = true) {
    self.apiService = apiService
    _navigationCoordinator = StateObject(wrappedValue: ImageNavigationCoordinator(apiService: apiService))
    self.isSelected = isSelected
    _viewModel = StateObject(wrappedValue: SubscriptionsViewModel(apiService: apiService))
    _history = StateObject(wrappedValue: SubscriptionHistoryViewModel(apiService: apiService))
    _subscribers = StateObject(wrappedValue: SubscriberBadges(apiService: apiService))
  }

  var body: some View {
    let fileTargets = calendarFileTargets
    NavigationStack(path: $navigationCoordinator.path) {
      grid
        .task(id: isSelected) {
          // 成为当前 Tab 时加载，之后每 10 秒刷新一次，跟上状态变化。切走时任务取消，轮询不再在后台空转。
          guard isSelected else { return }
          await viewModel.loadData()

          while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
            guard !Task.isCancelled else { break }
            await SessionOperation.$isBackground.withValue(true) {
              await viewModel.refreshSubscriptions(forceRefresh: true)
            }
          }
        }
        .task(id: pollsDownloads) {
          guard let pollsDownloads else { return }
          // 看日历时也要先读一次：从没读到过就点开正在下载的那部，面板会先写成「没有合适资源」。
          await viewModel.refreshDownloads()

          while pollsDownloads, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
            guard !Task.isCancelled else { break }
            await SessionOperation.$isBackground.withValue(true) {
              await viewModel.refreshDownloads()
            }
          }
        }
        // 更新日期第一次可能要等一两分钟，单独读，不挡列表和轮询。
        .task(id: isSelected ? viewModel.calendarKey : nil) {
          guard isSelected else { return }
          await SessionOperation.$isBackground.withValue(true) {
            // 刚加的订阅还没有日期，这时读失败要隔一会儿再读，不然它的状态一直空着；几次都不行就等下次进来。
            for delay in [0, 60, 120, 240] {
              try? await Task.sleep(for: .seconds(delay))
              guard !Task.isCancelled, await !viewModel.loadCalendar() else { return }
            }
          }
        }
        .task(id: fileTargets) {
          await SessionOperation.$isBackground.withValue(true) {
            await viewModel.loadCalendarFiles(fileTargets)
          }
        }
        // 每次进来读一遍最新的：切到历史、从别的 Tab 或后台回来。
        // 在订阅里找不到了才会来历史找，没人停在这里等它完成，所以不轮询。
        .task(id: showsHistory ? historyRetryCount : nil) {
          guard showsHistory else { return }
          // 没读到就隔一会儿再读，几次都不行就等「重试」或下次进来。按「重试」从头再来，不和这里的重读撞上。
          for delay in [0, 10, 30, 60] {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            guard await !SessionOperation.$isBackground.withValue(delay > 0, operation: { await history.load() })
            else { return }
          }
        }
        .task(id: subscriberNames) {
          guard let subscriberNames else { return }
          await SessionOperation.$isBackground.withValue(true) {
            await subscribers.load(names: subscriberNames)
          }
        }
        .onReceive(viewModel.$downloads, perform: history.updateDownloads)
        .onReceive(
          viewModel.episodeTrials.$credentials.map(EpisodeTrialHold.holds(in:)).removeDuplicates(),
          perform: viewModel.updateTrialHolds
        )
        .onReceive(apiService.navigationResets) { _ in
          selectedSubscribe = nil
          afterStatusDismiss = nil
          statusCard = nil
          deletingCard = nil
        }
        .subscriptionHistoryDeletionAlert($deletingCard, onConfirm: deleteRecord)
        .sheet(item: $statusCard, onDismiss: runAfterStatusDismiss) { card in
          SubscriptionStatusSheet(
            apiService: apiService,
            viewModel: viewModel,
            history: history,
            card: card,
            onDetail: { subscribe in closeStatus { navigateToDetail(for: subscribe) } },
            onEdit: { subscribe in
              let request = editorRequest(for: subscribe)
              closeStatus { selectedSubscribe = request }
            },
            onDeleteRecord: { closeStatus { deleteRecord(card) } }
          )
        }
        // 编辑订阅 Sheet
        .sheet(item: $selectedSubscribe) { selection in
          SubscribeSheet(apiService: apiService, request: selection)
        }
        .navigationDestination(for: ImageNavigationEntry.self) { entry in
          ImageNavigationDestination(entry: entry)
        }
    }
    .environment(\.pageImageLifecycle, navigationCoordinator.rootLifecycle)
    .environmentObject(navigationCoordinator)
    .onAppear {
      updateStackForeground()
    }
    .onChange(of: isSelected) { _, _ in
      updateStackForeground()
    }
    .onChange(of: scenePhase) { _, _ in
      updateStackForeground()
    }
  }

  /// 旧版 MoviePilot 没有更新日期，不显示「日历」。
  private var modes: [SubscriptionsPageMode] {
    viewModel.supportsCalendar ? [.list, .calendar, .history] : [.list, .history]
  }
  private var mode: SubscriptionsPageMode { modes.contains(viewModel.pageMode) ? viewModel.pageMode : .list }

  /// 要不要每 10 秒读一次下载进度；不在这个 Tab 时为空。日历的卡片不写下载进度，打开状态面板才用得到。
  private var pollsDownloads: Bool? {
    isSelected ? mode != .calendar || statusCard != nil : nil
  }

  /// 要标出来的订阅者；不在这个 Tab 时为空。
  private var subscriberNames: Set<String>? {
    isSelected ? viewModel.subscriberNames.union(history.subscriberNames) : nil
  }

  private var showsHistory: Bool { isSelected && scenePhase == .active && mode == .history }

  private var calendarFileTargets: [SubscriptionEpisodeFilesTarget] {
    isSelected && scenePhase == .active && mode == .calendar ? viewModel.calendarFileTargets : []
  }

  /// 海报墙只接受更新的列表。订阅和历史轮流用同一个海报墙，换回来的那份要先换新代际，
  /// 否则图片不加载，也只显示前几排。
  private func select(mode newMode: SubscriptionsPageMode) {
    if newMode == .history, mode != .history { history.renewListIdentity() }
    if newMode != .history, mode == .history { viewModel.renewListIdentity() }
    viewModel.select(pageMode: newMode)
  }

  /// 三个分段共用一个海报墙，日历放在它的页头里：分段控件始终是同一个，切换时焦点不丢。
  private var grid: some View {
    let isHistory = mode == .history
    let items = isHistory ? history.cards : viewModel.cards
    return PosterGrid(
      imageLifecycle: navigationCoordinator.rootLifecycle,
      listIdentity: isHistory ? history.listIdentity : viewModel.listIdentity,
      items: items,
      isLoading: isHistory ? history.isLoading : viewModel.showsLoadingPlaceholder,
      isLoadingMore: false,
      // 有记录时由筛选栏下面的提示和重试处理。
      hasError: isHistory ? history.loadError != nil && !history.hasRecords : viewModel.subscriptionsLoadFailed,
      failureReason: isHistory ? history.loadError : viewModel.subscriptionsLoadError,
      emptyText: isHistory
        ? "还没有完成的订阅。完成后会移到这里，没下载完的也能看到进度。"
        : "还没有订阅。在影片详情页订阅后，可以在这里看到它现在怎么样。",
      onRetry: isHistory ? retryHistory : retry,
      onLoadMore: { _ in },
      showsItems: mode != .calendar,
      header: { header },
      card: { item, index, onFocus in
        if let record = item.history {
          historyCard(item, record: record, itemIndex: index, itemCount: items.count, onFocus: onFocus)
        } else {
          card(item, itemIndex: index, itemCount: items.count, onFocus: onFocus)
        }
      }
    )
  }

  private func historyCard(
    _ item: SubscriptionCardItem, record: SubscriptionHistoryRecord, itemIndex: Int, itemCount: Int,
    onFocus: @escaping (Bool) -> Void
  ) -> some View {
    SubscriptionHistoryCard(
      card: item,
      subscriber: subscribers.badge(for: item.subscribe),
      itemIndex: itemIndex,
      itemCount: itemCount,
      imageConfigurationIdentity: apiService.imageConfigurationIdentity,
      canViewDetails: viewModel.canViewDetails,
      canSubscribe: apiService.accessPolicy.canSubscribe,
      sourceDetailTitle: sourceDetailTitle(for: item.subscribe),
      takesFocus: history.focusTarget == item.id,
      isConfirmingDeletion: deletingCard?.id == item.id,
      onOpen: { statusCard = item },
      onViewDetail: { navigateToDetail(for: item.subscribe) },
      onViewSourceDetail: { navigateToSourceDetail(for: item.subscribe) },
      onResubscribe: { resubscribe(record) },
      onDelete: { deletingCard = item },
      onFocus: { isFocused in
        if isFocused { history.cardFocused(item.id) }
        onFocus(isFocused)
      }
    )
    .equatable()
  }

  private func card(
    _ item: SubscriptionCardItem, airing: SubscriptionCalendarItem? = nil, loadsImage: Bool = true,
    dimsPoster: Bool = false, itemIndex: Int = 0, itemCount: Int = 0, onFocus: @escaping (Bool) -> Void = { _ in }
  ) -> some View {
    SubscriptionGridCard(
      item: item,
      airing: airing,
      subscriber: subscribers.badge(for: item.subscribe),
      loadsImage: loadsImage,
      dimsPoster: dimsPoster,
      viewModel: viewModel,
      listIdentity: viewModel.listIdentity,
      itemIndex: itemIndex,
      itemCount: itemCount,
      imageConfigurationIdentity: apiService.imageConfigurationIdentity,
      canViewDetails: viewModel.canViewDetails,
      canCancelTrial: viewModel.canCancelEpisodeTrial,
      sourceDetailTitle: sourceDetailTitle(for: item.subscribe),
      onOpen: { statusCard = $0 },
      onEdit: presentEditSheet,
      onViewDetail: navigateToDetail,
      onViewSourceDetail: navigateToSourceDetail,
      onFocus: onFocus
    )
    .equatable()
  }

  private var hasSubscriptions: Bool {
    !viewModel.movieSubscriptions.isEmpty || !viewModel.tvSubscriptions.isEmpty
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 20) {
      IconSegmentedPicker(
        title: "订阅视图",
        options: modes.map { .init(value: $0, title: $0.title, symbol: $0.symbol) },
        selection: Binding(get: { mode }, set: select(mode:))
      )
      // 整行当作焦点区域：分段只占中间一段，从左右两边的标签或卡片过来也要能进。
      .frame(maxWidth: .infinity)
      .alignmentGuide(.subscriptionsPageMode) { $0[VerticalAlignment.center] }
      .focusSection()
      switch mode {
      case .list:
        if hasSubscriptions {
          SubscriptionSummaryBar(
            summary: viewModel.summary, selection: viewModel.group,
            subscribers: subscribers.badges(for: viewModel.subscriberNames),
            onSelect: viewModel.select(group:), onSelectFilter: viewModel.select(filter:))
          staleNotice(viewModel.subscriptionsLoadError, onRetry: retry)
        }
      case .calendar:
        if hasSubscriptions { staleNotice(viewModel.subscriptionsLoadError, onRetry: retry) }
        calendar
      case .history:
        if history.hasRecords {
          SubscriptionSummaryBar(
            summary: history.summary, selection: history.group,
            subscribers: subscribers.badges(for: history.subscriberNames),
            onSelect: history.select(group:), onSelectFilter: history.select(filter:))
          staleNotice(history.loadError, onRetry: retryHistory)
        }
      }
    }
    // 画在分段后面：左边是日历选中的月份，右边是连按播放键的提示，都不能聚焦。
    .backgroundPreferenceValue(
      SubscriptionCalendarTitleKey.self, alignment: Alignment(horizontal: .center, vertical: .subscriptionsPageMode)
    ) { title in
      if let title {
        HStack {
          Text(title.monthText)
            .font(.title3.bold())
            .contentTransition(.numericText())
          Spacer()
          PlayPauseDoublePressHint(text: "回到今天")
            .font(.caption)
            .foregroundStyle(.secondary)
            .opacity(title.showsHint ? 1 : 0)
            .accessibilityHidden(!title.showsHint)
        }
        .alignmentGuide(.subscriptionsPageMode) { $0[VerticalAlignment.center] }
        .animation(.default, value: title)
      }
    }
    // 摘要的光晕会进入下方海报，页头画在网格上面。
    .zIndex(1)
  }

  /// 刷新失败：保留旧列表并提示。一条都没读到时由海报墙的失败提示和重试处理。
  @ViewBuilder
  private func staleNotice(_ error: String?, onRetry: @escaping () -> Void) -> some View {
    if let error {
      HStack {
        Text("当前显示的是旧数据。\(error)")
          .font(.body)
          .foregroundColor(.secondary)
        Button("重试", action: onRetry)
      }
      .focusSection()
    }
  }

  @ViewBuilder
  private var calendar: some View {
    if !hasSubscriptions {
      if viewModel.isLoading {
        calendarMessage { ProgressView() }
      } else if let error = viewModel.subscriptionsLoadError {
        calendarMessage {
          Text(error)
          Button("重试", action: retry)
        }
      } else {
        calendarMessage { Text("还没有订阅。在影片详情页订阅后，可以在这里看到哪天更新。") }
      }
    } else {
      switch viewModel.calendar {
      case .loading:
        calendarMessage {
          ProgressView()
          Text("正在读取更新日期。第一次要逐部查询，可能要等一两分钟。")
        }
      case .failed:
        calendarMessage {
          Text("更新日期加载失败")
          Button("重试") { Task { await viewModel.loadCalendar() } }
        }
      case .loaded(let schedule) where schedule.isEmpty:
        calendarMessage { Text("最近一个月和接下来三个月都没有更新") }
      case .loaded(let schedule):
        SubscriptionCalendarView(
          schedule: schedule,
          isActive: isSelected && navigationCoordinator.path.isEmpty,
          isCovered: statusCard != nil || selectedSubscribe != nil || afterStatusDismiss != nil
        ) { item, loadsImage, isSelectedDay in
          card(item.card, airing: item, loadsImage: loadsImage, dimsPoster: !isSelectedDay)
        }
      }
    }
  }

  private func calendarMessage(@ViewBuilder content: () -> some View) -> some View {
    VStack(spacing: 24, content: content)
      .font(.body)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, minHeight: 500)
      // 整块当作焦点区域：从分段往下按能进到「重试」。
      .focusSection()
  }

  private func retry() {
    Task { await viewModel.refreshSubscriptions(forceRefresh: true) }
  }

  private func retryHistory() { historyRetryCount += 1 }

  private func sourceDetailTitle(for subscribe: Subscribe) -> String? {
    guard SystemViewModel.shouldDefaultOpenTMDBDetail,
      apiService.supportsTMDBRecognitionReporting
    else { return nil }
    return MediaDetailMenuPolicy.alternateDetailSourceTitle(
      for: subscribe.navigationMediaInfo(), defaultOpenTMDBDetail: true)
  }

  // MARK: - 动作

  /// 订阅和读到它时的凭据要一起取，不能隔着面板收起的动画。
  private func editorRequest(for subscribe: Subscribe) -> SubscriptionEditorRequest {
    SubscriptionEditorRequest(subscribe: subscribe, origin: viewModel.subscriptionOrigin)
  }

  private func presentEditSheet(for subscribe: Subscribe) {
    selectedSubscribe = editorRequest(for: subscribe)
  }

  /// 先关状态面板，收完再执行。对哪条订阅执行，按下时就定好。
  private func closeStatus(then action: @escaping () -> Void) {
    guard statusCard != nil else { return }
    afterStatusDismiss = action
    statusCard = nil
  }

  private func resubscribe(_ record: SubscriptionHistoryRecord) {
    Task {
      do {
        _ = try await history.resubscribe(record)
      } catch is CancellationError {
        return
      } catch {
        let message = APIError.subscriptionFailureText(error, fallback: "重新订阅失败，请重试")
        notificationManager.show(message: message, type: .error)
      }
    }
  }

  private func deleteRecord(_ card: SubscriptionCardItem) {
    guard let record = card.history else { return }
    Task {
      do {
        let result = try await history.delete(record)
        guard !result.success else { return }
        showFailure(
          nil,
          fallback: MediaIdentifier.normalizedString(result.message) ?? SubscriptionHistoryDeletion.failureMessage)
      } catch {
        showFailure(error, fallback: SubscriptionHistoryDeletion.failureMessage)
      }
    }
  }

  private func showFailure(_ error: Error?, fallback: String) {
    guard !(error is CancellationError) else { return }
    notificationManager.show(message: APIError.failureText(error, fallback: fallback), type: .error)
  }

  private func runAfterStatusDismiss() {
    let action = afterStatusDismiss
    afterStatusDismiss = nil
    action?()
  }

  private func navigateToDetail(for subscribe: Subscribe) {
    // 订阅列表的 navigationMediaInfo() 不含海报（poster_path 为 nil），
    // 必须显式携带订阅海报，否则冷加载阶段详情背景没有海报兜底。
    let sourceToken = navigationCoordinator.sourceToken()
    let posterSources = MediaDetailPlaceholderImage.subscribePosterSources(for: subscribe)
    Task { @MainActor in
      await mediaActionHandler.openMediaDetail(
        subscribe.navigationMediaInfo(),
        in: navigationCoordinator,
        sourceToken: sourceToken,
        loadingPosterURL: subscribe.imageURLs(using: apiService).poster,
        sourcePosterSources: posterSources
      )
    }
  }

  /// 订阅记录保留了自己的来源身份；长按菜单用它直接打开原来源详情，不受默认 TMDB 跳转影响。
  private func navigateToSourceDetail(for subscribe: Subscribe) {
    navigationCoordinator.push(
      subscribe.navigationMediaInfo(),
      loadingPosterURL: subscribe.imageURLs(using: apiService).poster,
      sourcePosterSources: MediaDetailPlaceholderImage.subscribePosterSources(for: subscribe)
    )
  }

  private func updateStackForeground() {
    navigationCoordinator.setStackPresentation(isSelected: isSelected, scenePhase: scenePhase)
  }
}

/// 订阅卡片的标识：直接用订阅编号的十进制字符串，不能带 `Optional(...)` 包装。
nonisolated enum SubscribeFocusID {
  static func value(for id: Int?) -> String? {
    id.map(String.init)
  }
}

// MARK: - 子视图

private extension VerticalAlignment {
  private enum SubscriptionsPageMode: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
  }

  /// 分段那一行的中线，两侧的月份和提示跟它对齐。
  static let subscriptionsPageMode = VerticalAlignment(SubscriptionsPageMode.self)
}

private extension SubscriptionsPageMode {
  var title: String {
    switch self {
    case .list: "订阅"
    case .calendar: "日历"
    case .history: "历史"
    }
  }

  var symbol: String {
    switch self {
    case .list: AppSymbol.tabSubscriptions
    case .calendar: AppSymbol.subscriptionCalendar
    case .history: AppSymbol.subscriptionHistory
    }
  }
}

/// 一张订阅卡，订阅和日历共用。网格重新求值时，内容和位置没变的卡片直接跳过。
private struct SubscriptionGridCard: View, Equatable {
  let card: SubscriptionCardItem
  /// 在日历里时是哪天的哪几集：左下角写集数和有没有下载，不写订阅的状态。
  let airing: SubscriptionCalendarItem?
  /// 右上角标出是谁订的；空表示不标。
  let subscriber: SubscriberBadge?
  let loadsImage: Bool
  let dimsPoster: Bool
  let viewModel: SubscriptionsViewModel
  let listIdentity: GridListIdentity
  let itemIndex: Int
  let itemCount: Int
  let imageConfigurationIdentity: String
  let canViewDetails: Bool
  let canCancelTrial: Bool
  /// 默认进 TMDB 详情时，另给一个打开原来源详情的入口。
  let sourceDetailTitle: String?
  let onOpen: (SubscriptionCardItem) -> Void
  let onEdit: (Subscribe) -> Void
  let onViewDetail: (Subscribe) -> Void
  let onViewSourceDetail: (Subscribe) -> Void
  let onFocus: (Bool) -> Void

  @EnvironmentObject private var notificationManager: NotificationManager
  @State private var unsubscribeTarget: Subscribe?
  @State private var resetTarget: Subscribe?
  @State private var showsEpisodeTrialNotice = false

  init(
    item: SubscriptionCardItem, airing: SubscriptionCalendarItem?, subscriber: SubscriberBadge?,
    loadsImage: Bool, dimsPoster: Bool,
    viewModel: SubscriptionsViewModel, listIdentity: GridListIdentity,
    itemIndex: Int, itemCount: Int, imageConfigurationIdentity: String,
    canViewDetails: Bool, canCancelTrial: Bool, sourceDetailTitle: String?,
    onOpen: @escaping (SubscriptionCardItem) -> Void, onEdit: @escaping (Subscribe) -> Void,
    onViewDetail: @escaping (Subscribe) -> Void, onViewSourceDetail: @escaping (Subscribe) -> Void,
    onFocus: @escaping (Bool) -> Void
  ) {
    card = item
    self.airing = airing
    self.subscriber = subscriber
    self.loadsImage = loadsImage
    self.dimsPoster = dimsPoster
    self.viewModel = viewModel
    self.listIdentity = listIdentity
    self.itemIndex = itemIndex
    self.itemCount = itemCount
    self.imageConfigurationIdentity = imageConfigurationIdentity
    self.canViewDetails = canViewDetails
    self.canCancelTrial = canCancelTrial
    self.sourceDetailTitle = sourceDetailTitle
    self.onOpen = onOpen
    self.onEdit = onEdit
    self.onViewDetail = onViewDetail
    self.onViewSourceDetail = onViewSourceDetail
    self.onFocus = onFocus
  }

  static func == (lhs: SubscriptionGridCard, rhs: SubscriptionGridCard) -> Bool {
    lhs.listIdentity == rhs.listIdentity
      && lhs.card == rhs.card
      && lhs.airing == rhs.airing
      && lhs.subscriber == rhs.subscriber
      && lhs.loadsImage == rhs.loadsImage
      && lhs.dimsPoster == rhs.dimsPoster
      && lhs.itemIndex == rhs.itemIndex
      && lhs.itemCount == rhs.itemCount
      && lhs.imageConfigurationIdentity == rhs.imageConfigurationIdentity
      && lhs.canViewDetails == rhs.canViewDetails
      && lhs.canCancelTrial == rhs.canCancelTrial
      && lhs.sourceDetailTitle == rhs.sourceDetailTitle
  }

  private var apiService: APIService { viewModel.apiService }
  private var item: Subscribe { card.subscribe }
  private var isEpisodeTrial: Bool { card.isTrial }
  private var isCancellingTrial: Bool { card.trial == .cancelling }

  @ViewBuilder
  private var poster: some View {
    if let airing {
      MediaCard(
        title: item.name,
        posterUrl: item.imageURLs(using: apiService).poster,
        typeText: card.typeText,
        bottomLeftText: airing.episodeText,
        bottomLeftShorterTexts: airing.shorterEpisodeTexts,
        bottomLeftSecondaryText: airing.statusText,
        bottomLeftIcon: airing.state == .obtained && !airing.isEstimated ? AppSymbol.subscriptionObtained : nil,
        emphasizesStatus: airing.state == .missing,
        subscriber: subscriber,
        dimsPoster: dimsPoster,
        loadsImage: loadsImage,
        subTitleBelow: card.isMovie ? card.subtitle : airing.episodeTitle,
        action: { onOpen(card) },
        onFocus: onFocus
      )
    } else {
      MediaCard(
        title: item.name,
        posterUrl: item.imageURLs(using: apiService).poster,
        typeText: card.typeText,
        bottomLeftText: isCancellingTrial ? "取消试看中" : card.status.text(isMovie: card.isMovie),
        bottomLeftIcon: isCancellingTrial ? nil : card.status.symbol,
        // 试看没找到资源会自己结束，不用留意。
        emphasizesStatus: !isEpisodeTrial && card.status.needsAttention,
        subscriber: subscriber,
        subTitleBelow: card.subtitle,
        action: {
          if isEpisodeTrial {
            showsEpisodeTrialNotice = true
          } else {
            onOpen(card)
          }
        },
        onFocus: onFocus
      )
    }
  }

  var body: some View {
    poster
    .returnsFocus(afterAlert: unsubscribeTarget != nil || resetTarget != nil || showsEpisodeTrialNotice)
    .compositingGroup()
    .contextMenu {
      if isEpisodeTrial {
        detailActions
        if canCancelTrial, !isCancellingTrial {
          Button(role: .destructive) {
            showsEpisodeTrialNotice = true
          } label: {
            Label(EpisodeTrialHoldNotice.cancelTitle, systemImage: AppSymbol.unsubscribe)
          }
        }
      } else {
        actionMenu
      }
    }
    .onReceive(apiService.navigationResets) { _ in
      unsubscribeTarget = nil
      resetTarget = nil
      showsEpisodeTrialNotice = false
    }
    .onChange(of: isEpisodeTrial) { _, isTrial in
      if isTrial { resetTarget = nil }
      if isTrial, unsubscribeTarget != nil {
        unsubscribeTarget = nil
        showsEpisodeTrialNotice = true
      }
    }
    .alert(
      SubscriptionCancelConfirmation.title,
      isPresented: Binding(get: { unsubscribeTarget != nil }, set: { if !$0 { unsubscribeTarget = nil } }),
      presenting: unsubscribeTarget
    ) { target in
      Button("取消", role: .cancel) {}
      Button(SubscriptionCancelConfirmation.confirmButtonTitle, role: .destructive) {
        deleteSubscribe(target)
      }
    } message: { target in
      Text(SubscriptionCancelConfirmation.message(for: target))
    }
    .alert(
      SubscriptionResetConfirmation.title,
      isPresented: Binding(get: { resetTarget != nil }, set: { if !$0 { resetTarget = nil } }),
      presenting: resetTarget
    ) { target in
      Button("取消", role: .cancel) {}
      Button("确认重置", role: .destructive) { resetSubscribe(target) }
    } message: { target in
      Text(SubscriptionResetConfirmation.message(for: target))
    }
    .episodeTrialNotice(
      isPresented: $showsEpisodeTrialNotice, context: .manage, isCancelling: isCancellingTrial,
      canCancel: canCancelTrial
    ) {
      cancelEpisodeTrial()
    }
  }

  private func cancelEpisodeTrial() {
    Task {
      let outcome = await viewModel.cancelEpisodeTrial(subscribe: item)
      if let message = outcome.failureMessage {
        notificationManager.show(message: message, type: .error)
      } else if outcome == .pending {
        notificationManager.show(message: EpisodeTrialHoldNotice.cancelPending, type: .info)
      }
    }
  }

  private var detailActions: some View {
    SubscriptionDetailActions(
      canViewDetails: canViewDetails, sourceDetailTitle: sourceDetailTitle,
      onViewDetail: { onViewDetail(item) }, onViewSourceDetail: { onViewSourceDetail(item) })
  }

  @ViewBuilder
  private var actionMenu: some View {
    // 1. 编辑订阅
    Button {
      onEdit(item)
    } label: {
      Label("编辑订阅", systemImage: AppSymbol.editSubscription)
    }

    detailActions

    // 3. 搜索订阅
    Button {
      searchSubscribe()
    } label: {
      Label("搜索订阅", systemImage: AppSymbol.search)
    }

    // 4. 启用/暂停
    Button {
      toggleSubscribeStatus()
    } label: {
      if item.state == "S" {
        Label("启用订阅", systemImage: AppSymbol.resume)
      } else {
        Label("暂停订阅", systemImage: AppSymbol.pause)
      }
    }

    // 5. 重置订阅
    Button {
      resetTarget = item
    } label: {
      Label("重置订阅", systemImage: AppSymbol.resetSubscription)
    }

    Divider()

    // 6. 取消订阅
    Button(role: .destructive) {
      unsubscribeTarget = item
    } label: {
      Label("取消订阅", systemImage: AppSymbol.unsubscribe)
    }
  }

  private func searchSubscribe() {
    Task {
      do {
        guard try await viewModel.searchSubscribe(subscribe: item) else {
          showRequestFailure()
          return
        }
      } catch {
        showRequestFailure(error)
      }
    }
  }

  private func toggleSubscribeStatus() {
    Task {
      do {
        let result = try await viewModel.toggleSubscribeStatus(subscribe: item)
        guard result.success else {
          showActionFailure(
            "\(item.state == "S" ? "启用" : "暂停")订阅失败",
            detail: result.message
          )
          return
        }
      } catch {
        showRequestFailure(error)
      }
    }
  }

  private func resetSubscribe(_ item: Subscribe) {
    Task {
      do {
        let result = try await viewModel.resetSubscribe(subscribe: item)
        guard result.success else {
          showActionFailure("重置订阅失败", detail: result.message)
          return
        }
      } catch {
        showRequestFailure(error)
      }
    }
  }

  private func deleteSubscribe(_ item: Subscribe) {
    Task {
      do {
        guard try await viewModel.deleteSubscribe(subscribe: item) else {
          showUnsubscribeFailure()
          return
        }
      } catch is CancellationError {
        return
      } catch {
        showUnsubscribeFailure(error)
      }
    }
  }

  private func showUnsubscribeFailure(_ error: Error? = nil) {
    notificationManager.show(
      message: APIError.failureText(error, fallback: SubscriptionCancelConfirmation.failureMessage), type: .error)
  }

  private func showActionFailure(_ action: String, detail: String?) {
    let message = "《\(item.name)》\(action)"
    notificationManager.show(
      message: MediaIdentifier.normalizedString(detail).map { "\(message)：\($0)" } ?? "\(message)。",
      type: .error
    )
  }

  private func showRequestFailure(_ error: Error? = nil) {
    guard !(error is CancellationError) else { return }
    notificationManager.show(message: APIError.failureText(error, fallback: "订阅请求失败，请稍后重试。"), type: .error)
  }
}

/// 长按菜单里进详情页的一两项，订阅和历史共用。
struct SubscriptionDetailActions: View {
  let canViewDetails: Bool
  let sourceDetailTitle: String?
  let onViewDetail: () -> Void
  let onViewSourceDetail: () -> Void

  var body: some View {
    if canViewDetails {
      Button(action: onViewDetail) {
        Label("详情", systemImage: AppSymbol.details)
      }
      if let sourceDetailTitle {
        Button(action: onViewSourceDetail) {
          Label(sourceDetailTitle, systemImage: AppSymbol.details)
        }
      }
    }
  }
}

extension SubscriptionStatus {
  /// 卡片左下角和状态面板用同一个图标。
  var symbol: String? {
    switch self {
    case .noResource: AppSymbol.subscriptionNoResource
    case .searchFailed: AppSymbol.warning
    case .searching: AppSymbol.search
    case .queued: AppSymbol.subscriptionQueued
    case .downloading(let progress): progress.isPaused ? AppSymbol.pause : AppSymbol.download
    case .submitted: AppSymbol.download
    case .upcoming: AppSymbol.subscriptionUpcoming
    case .paused: AppSymbol.subscriptionPaused
    case .pending: AppSymbol.subscriptionPending
    case .waiting: AppSymbol.subscriptionWaiting
    case .completed(knowsDownloads: true): AppSymbol.subscriptionObtained
    case .checking, .completed: nil
    }
  }
}
