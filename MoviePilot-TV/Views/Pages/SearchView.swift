import SwiftUI
import UIKit

struct SearchView: View {
  private let isSelected: Bool
  @StateObject private var viewModel: SearchViewModel
  @ObservedObject private var apiService: APIService
  @StateObject private var navigationCoordinator: ImageNavigationCoordinator
  @StateObject private var trending: SearchTrendingModel
  @ObservedObject private var searchHistory: SearchHistoryStore
  @ObservedObject private var suggestionStore: SearchSuggestionStore
  @State private var subscriptionHandler: SubscriptionHandler
  /// 组词检测的接线是否已确认过一次，见 `.onReceive` 里那行日志。
  @State private var didLogCompositionWiring = false
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var topShelfManager: TopShelfManager

  init(apiService: APIService, isSelected: Bool = true) {
    self.apiService = apiService
    searchHistory = apiService.accountData.store.searchHistory
    suggestionStore = apiService.accountData.store.searchSuggestions
    _viewModel = StateObject(wrappedValue: SearchViewModel(apiService: apiService))
    _navigationCoordinator = StateObject(wrappedValue: ImageNavigationCoordinator(apiService: apiService))
    _trending = StateObject(wrappedValue: SearchTrendingModel(apiService: apiService))
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    self.isSelected = isSelected
  }

  /// 定义可用的搜索类型
  private var availableSearchTypes: [SearchType] {
    viewModel.availableSearchTypes
  }

  /// 热门行取的是主屏货架当前那一档；用户关掉货架时用默认档。
  private var trendingRequest: SearchTrendingModel.Request? {
    guard let profileKey = apiService.profileKey else { return nil }
    let selection =
      topShelfManager.selection
      ?? TopShelfSelectionPolicy.resolve(saved: nil, shelves: RecommendViewModel.allShelves)
    guard let selection, apiService.accessPolicy.canPublish(selection) else { return nil }
    return SearchTrendingModel.Request(
      shelfID: selection.id,
      title: selection.title,
      requestPath: selection.requestPath,
      isSubscriptionShare: selection.isSubscriptionShare,
      profileKey: profileKey,
      selection: selection
    )
  }

  /// 进入聚合标签、搜索框为空时取一次热门；换账号或换货架后 key 变化，作废重取。
  /// 前台标记也在 key 里：页面在后台时货架变了只作废不请求，切回来再取。
  private struct TrendingTaskKey: Equatable {
    let request: SearchTrendingModel.Request?
    let showsTrending: Bool
    let isForeground: Bool
  }

  private var trendingTaskKey: TrendingTaskKey {
    TrendingTaskKey(
      request: trending.requestToLoad(trendingRequest),
      showsTrending: viewModel.searchType == .unified && viewModel.normalizedQuery.isEmpty,
      isForeground: isSelected && scenePhase == .active
    )
  }

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      // 每种状态都是一个滚动区，站点那一行放在滚动区最上面。
      // 系统搜索页只推动内容里的滚动区，键盘和范围栏随它收起，并在它顶部垫出键盘那块高度；
      // 放在滚动区外的控件不跟着动，会停在键盘展开时的位置；
      // 有的状态有滚动区、有的没有，切换状态时内容起点不同，整页会上下跳。
      content
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .navigationDestination(for: ImageNavigationEntry.self) { entry in
        ImageNavigationDestination(entry: entry)
      }
      .onReceive(apiService.navigationResets) { _ in
        subscriptionHandler.cancelPresentation()
        subscriptionHandler = SubscriptionHandler(apiService: apiService)
        deactivateManualSearches()
      }
      .mediaSubscriptionAlerts(using: subscriptionHandler)

      // 系统搜索框：提示文字随当前搜索类型变化。
      .searchable(
        text: $viewModel.query,
        placement: .automatic,
        prompt: viewModel.searchType.searchPrompt
      )
      // 类型标签放进系统范围栏：键盘 → 范围栏 → 结果的顺序由系统负责。
      .searchScopes($viewModel.searchType) {
        ForEach(availableSearchTypes) { type in
          Text(type.scopeTitle).tag(type)
        }
      }
      // 补全只填入名称；资源和字幕仍由用户提交。
      .searchSuggestions {
        ForEach(viewModel.suggestions, id: \.self) { suggestion in
          Text(suggestion)
            .searchCompletion(suggestion)
        }
      }
      .onSubmit(of: .search) {
        Task { await viewModel.submitCurrentSearch() }
      }
      .task(id: trendingTaskKey) { [key = trendingTaskKey] in
        // 后台时不取：用户身份请求失败会拉起认证恢复，错误却得投到一个看不见的页面上。
        guard key.showsTrending, key.isForeground, let request = key.request
        else { return }
        await trending.load(request)
      }
      // 版本补核完成或服务器升级后站点来源会变（如 `.unverifiedSite`/`.rss` → `.site`），
      // 这时要按新来源重取一次站点列表，否则搜索页一直用着旧档位。
      .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
        if source != .unavailable, isSelected, scenePhase == .active {
          Task { await viewModel.siteFilter.loadSites() }
        }
      }
      // 站点列表按前台取：非选中 Tab 挂载时不该发请求，切回搜索页或回前台时补取一次。
      .task(id: isSelected && scenePhase == .active) {
        guard isSelected, scenePhase == .active else { return }
        viewModel.normalizeSearchTypeForPermissions()
        if availableSearchTypes.contains(.resource) || availableSearchTypes.contains(.subtitle) {
          await viewModel.siteFilter.loadSites()
        }
      }
      .task {
        // 补全库在后台读盘，读完再按当前搜索框算一次候选。
        await suggestionStore.prepare(accountKey: apiService.accountData.searchAccount?.key)
        viewModel.refreshSuggestions()
      }
    }
    .environment(\.pageImageLifecycle, navigationCoordinator.rootLifecycle)
    .environmentObject(navigationCoordinator)
    .onAppear { updateStackForeground() }
    .onChange(of: isSelected) { _, _ in updateStackForeground() }
    .onChange(of: scenePhase) { _, _ in updateStackForeground() }
    .onChange(of: navigationCoordinator.path.isEmpty) { _, atRoot in
      viewModel.isSearchRootVisible = atRoot
    }
    .onDisappear { suspendSearches() }
    // 设置页清空搜索记录后，正在显示的补全候选要立刻撤下。
    .onChange(of: apiService.accountData.searchAccount) { _, _ in viewModel.refreshSuggestions() }
    .onChange(of: apiService.accountData.recentSearches) { _, _ in viewModel.refreshSuggestions() }
    .onChange(of: suggestionStore.revision) { _, _ in viewModel.refreshSuggestions() }

    // 系统搜索框组词（拼音还没选字）时有标记文字；SwiftUI 的绑定值分不出来，只能从输入框本身读。
    .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidChangeNotification)) {
      note in
      guard let field = searchField(from: note) else { return }
      // 这条接不上就等于没有组词保护，会退回“拼音也算搜索词”的老行为，而且看不出来。
      // 连通时记一次，排查时以日志里有没有这一行为准。
      if !didLogCompositionWiring {
        didLogCompositionWiring = true
        Logger.info("[Search] 组词检测已接通")
      }
      viewModel.updateQueryComposition(
        isComposing: field.markedTextRange != nil, text: field.text)
    }
    // 结束编辑时组词一定结束了。点补全候选等由代码改值的路径不会发上面那条通知，
    // 不在这里收尾，“组词中”会一直挂着，聚合搜索的所有入口都被挡住。
    .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) {
      note in
      guard let field = searchField(from: note) else { return }
      viewModel.updateQueryComposition(isComposing: false, text: field.text)
    }
  }

  /// 通知来自当前页面的系统搜索框时返回它；别的输入框、或搜索页不在前台时返回 nil。
  private func searchField(from note: Notification) -> UITextField? {
    guard isSelected, let field = note.object as? UITextField, field.isInsideSearchBar else {
      return nil
    }
    return field
  }

  // MARK: - 操作行

  /// 「搜索资源／搜索字幕」与站点筛选。改了站点不重搜，按下按钮才生效。
  /// 焦点区占满整行：从下面任意位置上移都能落到这一行。
  private var actionRow: some View {
    VStack(spacing: 10) {
      searchControls
      if let summary = viewModel.submittedSearchSummary {
        Text(summary)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var searchControls: some View {
    HStack(spacing: 44) {
      Button {
        Task { await viewModel.submitCurrentSearch() }
      } label: {
        Label(viewModel.isWaitingForSearchSites ? "正在加载站点…" : viewModel.searchType.submitTitle,
          systemImage: AppSymbol.search)
      }
      .disabled(!viewModel.canSubmitSearch)

      SearchSiteSelectionMenu(viewModel: viewModel.siteFilter) {
        HStack(spacing: 8) {
          Image(systemName: AppSymbol.site)
          Text(viewModel.siteFilter.siteButtonLabel)
        }
        .font(.caption)
        .foregroundColor(.primary)
      }
      .controlSize(.small)
    }
    .frame(maxWidth: .infinity)
    .padding(.bottom, 6)
    .focusSection()
  }

  /// 一行词条按钮：放得下就居中，放不下改成横向滚动。
  private func termChips(_ terms: [String], action: @escaping (String) -> Void) -> some View {
    ViewThatFits(in: .horizontal) {
      termChipStack(terms, action: action)
      ScrollView(.horizontal, showsIndicators: false) {
        termChipStack(terms, action: action)
      }
      .scrollClipDisabled()
    }
  }

  private func termChipStack(_ terms: [String], action: @escaping (String) -> Void) -> some View {
    HStack(spacing: 20) {
      ForEach(terms, id: \.self) { term in
        Button(term) { action(term) }
      }
    }
    .padding(.vertical, 10)
  }

  // MARK: - 内容区

  @ViewBuilder
  private var content: some View {
    switch viewModel.searchType {
    case .unified: unifiedContent
    case .resource: resourceContent
    case .subtitle: subtitleContent
    }
  }

  @ViewBuilder
  private var unifiedContent: some View {
    if viewModel.normalizedQuery.isEmpty {
      trendingContent
    } else {
      UnifiedSearchResult(
        viewModel: viewModel,
        imageLifecycle: navigationCoordinator.rootLifecycle,
        subscriptionHandler: subscriptionHandler,
        onShareTapped: { share in
          guard apiService.accessPolicy.canViewShares else { return }
          subscriptionHandler.forkSheetRequest = share
        }
      )
    }
  }

  @ViewBuilder
  private var resourceContent: some View {
    if let search = viewModel.pagedSearch {
      PagedResourceResultsView(
        search: search,
        onCancel: { viewModel.cancelPagedSearch() },
        headerScrollsWithContent: true
      ) {
        actionRow
      }
    } else if viewModel.resourceIsLoading {
      resourceProgress
    } else if viewModel.resourceHasSearched {
      TorrentsResultView(
        result: viewModel.resourceResults,
        emptyDescription: viewModel.resourceErrorMessage
      ) {
        actionRow
      }
    } else {
      preSearchContent
    }
  }

  @ViewBuilder
  private var subtitleContent: some View {
    if let search = viewModel.subtitleSearch {
      SubtitleResultsBody(
        search: search,
        imageLifecycle: navigationCoordinator.rootLifecycle,
        onCancel: { viewModel.cancelSubtitleSearch() },
        // 切到别的搜索范围只是把本视图换下去，字幕搜索要继续跑。
        stopsSearchOnDisappear: false,
        headerScrollsWithContent: true
      ) {
        actionRow
      }
    } else {
      preSearchContent
    }
  }

  // MARK: - 热门海报行

  /// 搜索框为空时显示主屏货架选的那一档；货架关掉时用默认档。
  /// 搜索页自己取第一页：主屏货架只在缓存过期时才请求，读它的结果多数时候是空的。
  /// 和聚合结果一样放进滚动区：打第一个字从热门行换成结果时，内容起点不变。
  private var trendingContent: some View {
    ScrollView(.vertical) {
      trendingBody
        .frame(maxWidth: .infinity)
    }
  }

  private var trendingMessage: String? {
    guard let request = trendingRequest else { return nil }
    return trending.interruptedRequest == request ? "热门内容加载中断" : trending.errorMessage
  }

  @ViewBuilder
  private var trendingBody: some View {
    // 有内容就先把内容留住：刷新失败只在上面加一行提示和重试，不把已经看到的一排清掉。
    if !trending.items.isEmpty, trendingRequest != nil {
      VStack(spacing: 0) {
        if let message = trendingMessage {
          trendingFailureLine(message)
        }
        trendingRow
      }
    } else if trending.isLoading {
      ProgressView()
        .padding(.top, 60)
    } else if let message = trendingMessage {
      trendingFailure(message)
    } else {
      searchPlaceholder
    }
  }

  private var trendingRow: some View {
    // 订阅分享那一档在主屏也按普通媒体展示，这里同样只进详情，不弹复用订阅。
    // 热门行不显示行标题：搜索框为空时它就是这一页唯一的内容。
    ResultRow(
      title: nil,
      rowId: "trending",
      items: trending.items,
      subscriptionHandler: subscriptionHandler,
      // 热门行只取第一页，没有加载更多，也就不会出现行尾的加载或重试。
      tail: .none,
      loadsPageImages: true,
      onLoadMore: { _ in },
      onRetry: {},
      onShareTapped: { _ in }
    )
  }

  /// 热门加载失败要能看见并重试，不能静默留白。
  private func trendingFailure(_ message: String) -> some View {
    VStack(spacing: 24) {
      HStack(spacing: 12) {
        Image(systemName: AppSymbol.warning)
        Text(message)
      }
      .font(.callout)
      .foregroundColor(.secondary)

      trendingRetryButton
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 40)
    .focusSection()
  }

  /// 已经有内容时失败只在上面加这一行：内容不清空，重试入口照样在。
  private func trendingFailureLine(_ message: String) -> some View {
    HStack(spacing: 16) {
      Image(systemName: AppSymbol.warning)
      Text(message)
      trendingRetryButton
    }
    .font(.callout)
    .foregroundColor(.secondary)
    .frame(maxWidth: .infinity)
    .padding(.top, 24)
    .focusSection()
  }

  private var trendingRetryButton: some View {
    Button("重试") {
      guard let request = trendingRequest else { return }
      trending.requestRetry(request)
    }
    // 换账号或货架失效时没有可重取的目标，别留一个按了没反应的按钮。
    .disabled(trendingRequest == nil || trending.isLoading)
  }

  // MARK: - 最近搜索

  /// 资源与字幕标签还没搜过时显示最近搜索；点一条直接按当前标签检索。
  @ViewBuilder
  private var recentSearches: some View {
    let terms = apiService.accountData.recentSearches
    if terms.isEmpty {
      searchPlaceholder
    } else {
      // 和上面的站点、搜索按钮一样居中。
      VStack(spacing: 12) {
        Text("最近搜索")
          .font(.callout)
          .bold()
          .foregroundStyle(.secondary)
        termChips(terms) { term in
          Task { await viewModel.applyRecentSearch(term) }
        }
        .disabled(viewModel.isWaitingForSearchSites)
      }
      .frame(maxWidth: .infinity)
      .padding(.top, 24)
      .focusSection()
    }
  }

  /// 不支持分页的旧版资源搜索没有自己的会话，进度由页面显示。
  private var resourceProgress: some View {
    ScrollView(.vertical) {
      VStack(spacing: 0) {
        actionRow
        VStack(spacing: 20) {
          ProgressView(viewModel.searchProgressText)
          if viewModel.searchProgress > 0 {
            ProgressView(value: viewModel.searchProgress, total: 100)
              .progressViewStyle(.linear)
              .frame(width: 360)
          }
          Button("取消") {
            viewModel.cancelResourceSearch()
          }
        }
        .padding(.top, 40)
        .frame(maxWidth: .infinity)
        .focusSection()
      }
    }
  }

  /// 资源、字幕还没搜过：站点那一行加最近搜索。
  private var preSearchContent: some View {
    ScrollView(.vertical) {
      VStack(spacing: 0) {
        actionRow
        recentSearches
      }
    }
  }

  /// 还没开始检索时的占位；不放置可聚焦控件，避免焦点停在按了没反应的地方。
  private var searchPlaceholder: some View {
    Color.clear
      .frame(maxWidth: .infinity, minHeight: 0, maxHeight: 0)
  }

  /// 停掉资源与字幕搜索。切到别的搜索范围时它们照常跑，结果视图已经不在屏幕上，
  /// 视图自己的停搜（退后台、导航重置、离场）都不会触发，由页面在这里统一收口；
  /// 视图还在时两边都会调到，`deactivate()` 对已停的搜索不起作用。
  private func deactivateManualSearches() {
    viewModel.pagedSearch?.deactivate()
    viewModel.subtitleSearch?.deactivate()
    viewModel.deactivateResourceStream()
  }

  private func updateStackForeground() {
    navigationCoordinator.setStackPresentation(isSelected: isSelected, scenePhase: scenePhase)
    if isSelected && scenePhase == .active {
      viewModel.resumeAutoSearch()
      viewModel.pagedSearch?.refreshRuleAvailability()
    } else {
      suspendSearches()
    }
  }

  private func suspendSearches() {
    viewModel.pauseAutoSearch()
    deactivateManualSearches()
    // 离页前仍未恢复的热门行，允许下次进入时重新加载。
    if let request = trending.interruptedRequest { trending.requestRetry(request) }
  }

}
// MARK: - 聚合搜索结果
struct UnifiedSearchResult: View {
  @ObservedObject var viewModel: SearchViewModel
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let subscriptionHandler: SubscriptionHandler
  let onShareTapped: (SubscribeShare) -> Void

  /// 结果行行尾状态：直接读分页器的实时值，搜索页没有出栈转场，不需要冻结。
  private static func rowTail<Item: Identifiable>(for paginator: Paginator<Item>?) -> DetailShelfTail {
    guard let paginator else { return .none }
    // 退役的分页器不再加载，也不给重试入口：行尾只该是空的。
    guard !paginator.isRetired else { return .none }
    return .resolve(isLoadingMore: paginator.isLoadingMore, hasError: paginator.hasError)
  }

  @ViewBuilder
  private func mediaResultRow(
    _ rowLayout: SearchRowLayout,
    title: String,
    rowId: String,
    items: [MediaInfo],
    paginator: Paginator<MediaInfo>?,
    isUpdating: Bool = false
  ) -> some View {
    if !items.isEmpty {
      ResultRow(
        title: title,
        rowId: rowId,
        items: items,
        subscriptionHandler: subscriptionHandler,
        tail: Self.rowTail(for: paginator),
        loadsPageImages: true,
        isUpdating: isUpdating,
        onLoadMore: { focusedId in
          viewModel.noteUnifiedResultFocused()
          Task { await viewModel.loadMore(paginator, focusedID: focusedId) }
        },
        onRetry: { Task { await viewModel.retryRow(paginator) } },
        onShareTapped: onShareTapped
      )
      // 新结果实际换入时，横排偏移和挂载范围一起重置。旧结果保留和同一列表追加不重置。
      .id(paginator?.listID)
      .scrollRow(rowId, layout: rowLayout)
    }
  }

  /// 状态与结果行在同一滚动区内顺序布局，长文案可换行，按钮留出聚焦放大的空间。
  @ViewBuilder
  private var searchStatus: some View {
    if viewModel.isUnifiedPending {
      if visibleRowIDs.isEmpty { ProgressView().padding(.vertical, 16) }
    } else if let message = viewModel.unifiedRetryMessage {
      if viewModel.unifiedHasAnyResults {
        retryNotice(message, button: "重试")
      }
    } else if let message = viewModel.installedShareRetryMessage {
      retryNotice(message, button: "重试分享")
    } else if let hint = viewModel.unifiedEmptyResultHint, viewModel.canRetryShare {
      retryNotice(hint, button: "重试分享")
    } else if let message = viewModel.unifiedEmptyResultHint ?? viewModel.unifiedPartialFailureMessage {
      Text(message)
        .font(.callout)
        .foregroundStyle(viewModel.unifiedEmptyResultHint == nil ? Color.orange : Color.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 12)
    }
  }

  private func retryNotice(_ message: String, button: String) -> some View {
    HStack(spacing: 32) {
      Text(message)
        .font(.callout)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
      Button(button) { Task { await viewModel.retryUnifiedSearch() } }
        .controlSize(.small)
        .fixedSize()
    }
    .padding(.vertical, 24)
    .padding(.horizontal, 32)
    .frame(maxWidth: .infinity)
    .focusSection()
  }

  @ViewBuilder
  private func statusContent(_ rowLayout: SearchRowLayout, isUpdating: Bool) -> some View {
    if let message = viewModel.unifiedRetryMessage, !viewModel.unifiedHasAnyResults {
      EmptyDataView(
        title: viewModel.unifiedErrorMessage == nil ? "搜索中断" : "聚合搜索失败",
        systemImage: AppSymbol.search,
        description: message,
        actionTitle: "重试",
        action: { Task { await viewModel.retryUnifiedSearch() } }
      )
      .padding(.top, 50)
    } else {
      // 最佳结果
      let bestResults = viewModel.bestResults
      if !bestResults.isEmpty {
        BestResultRow(
          title: "最佳结果",
          items: bestResults,
          subscriptionHandler: subscriptionHandler,
          searchID: viewModel.moviePaginator?.listID,
          loadsPageImages: true,
          isUpdating: isUpdating,
          onShareTapped: onShareTapped,
          onItemFocused: { viewModel.noteUnifiedResultFocused() }
        )
        .id(viewModel.moviePaginator?.listID)
        .scrollRow("best", layout: rowLayout)
      }
    }
  }

  /// 当前显示出来的结果行，按页面上的先后顺序。
  private var visibleRowIDs: [String] {
    var rows: [String] = []
    if !viewModel.bestResults.isEmpty { rows.append("best") }
    if !(viewModel.subscriptionSharePaginator?.items.isEmpty ?? true) { rows.append("shares") }
    if !(viewModel.moviePaginator?.items.isEmpty ?? true) { rows.append("movies") }
    if !(viewModel.tvPaginator?.items.isEmpty ?? true) { rows.append("tv") }
    if !(viewModel.collectionPaginator?.items.isEmpty ?? true) { rows.append("collections") }
    if !(viewModel.personPaginator?.items.isEmpty ?? true) { rows.append("persons") }
    return rows
  }

  var body: some View {
    SearchResultScroll(firstRow: visibleRowIDs.first) { layout in
      VStack(spacing: 0) {
        searchStatus
        resultRows(layout)
      }
    }
  }

  private func resultRows(_ rowLayout: SearchRowLayout) -> some View {
    // 新一轮检索还在跑、屏幕上是上一轮的卡片：只在最上面那一行的标题上给加载指示。
    let firstRow = rowLayout.firstRow
    let showsUpdating = viewModel.isUnifiedRefreshing
    return VStack(spacing: 30) {
      statusContent(rowLayout, isUpdating: showsUpdating && firstRow == "best")

      // 订阅分享结果行
      mediaResultRow(
        rowLayout, title: "订阅分享",
        rowId: "shares",
        items: viewModel.subscriptionSharePaginator?.items ?? [],
        paginator: viewModel.subscriptionSharePaginator,
        isUpdating: showsUpdating && firstRow == "shares"
      )

      // 电影、电视剧、系列结果行
      mediaResultRow(
        rowLayout, title: "电影",
        rowId: "movies",
        items: viewModel.moviePaginator?.items ?? [],
        paginator: viewModel.moviePaginator,
        isUpdating: showsUpdating && firstRow == "movies"
      )

      mediaResultRow(
        rowLayout, title: "电视剧",
        rowId: "tv",
        items: viewModel.tvPaginator?.items ?? [],
        paginator: viewModel.tvPaginator,
        isUpdating: showsUpdating && firstRow == "tv"
      )

      mediaResultRow(
        rowLayout, title: "系列",
        rowId: "collections",
        items: viewModel.collectionPaginator?.items ?? [],
        paginator: viewModel.collectionPaginator,
        isUpdating: showsUpdating && firstRow == "collections"
      )

      // 人物结果行
      let personPaginator = viewModel.personPaginator
      let personResults = personPaginator?.items ?? []
      if !personResults.isEmpty {
        PersonResultRow(
          title: "演职人员",
          rowId: "persons",
          items: personResults,
          tail: Self.rowTail(for: viewModel.personPaginator),
          loadsPageImages: true,
          isUpdating: showsUpdating && firstRow == "persons",
          onLoadMore: { focusedId in
            viewModel.noteUnifiedResultFocused()
            Task { await viewModel.loadMore(personPaginator, focusedID: focusedId) }
          },
          onRetry: { Task { await viewModel.retryRow(personPaginator) } }
        )
        .id(personPaginator?.listID)
        .scrollRow("persons", layout: rowLayout)
      }
    }
  }
}

struct SearchResultScroll<Content: View>: View {
  let firstRow: String?
  @ViewBuilder let content: (SearchRowLayout) -> Content

  /// 焦点所在的结果行；焦点不在任何结果行里（回到搜索框、范围栏）时为 nil。
  @FocusState private var focusedRow: String?
  @State private var rowScroll = FocusRowScroll()
  /// 居中标记的高度，按系统给滚动区垫的高度算，见 `centerMarkerHeight(for:)`。
  @State private var centerMarkerHeight: CGFloat = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// 系统搜索页给结果滚动区顶部垫了键盘和范围栏那块高度（实测 684pt），键盘收起后也不撤，
  /// SwiftUI 只把下面剩的那一条（实测 335pt）当成可视区域，`.center` 会把行放到屏幕底部。
  ///
  /// 每行中线上挂一个以中线为中心、看不见的标记，滚动时把标记底边对齐可视区域底边。
  /// 标记高度取「垫的高度 + 可视高度 - 底部内边距」，底边对齐后行中线正好落在整屏正中，
  /// 和行本身多高无关。没有垫高时标记等于可视高度，也是居中。
  private static func centerMarkerHeight(for geometry: ScrollGeometry) -> CGFloat {
    max(0, geometry.contentInsets.top + geometry.containerSize.height - geometry.contentInsets.bottom)
  }

  private var rowLayout: SearchRowLayout {
    SearchRowLayout(
      scroll: rowScroll, focusedRow: $focusedRow, firstRow: firstRow, markerHeight: centerMarkerHeight)
  }

  /// 焦点换到某一行时把整行滚到屏幕正中，和详情页一致。
  ///
  /// 系统只滚到刚好露出焦点，焦点行贴在屏幕底部、下一行完全看不见，再往下按会猛跳一大段。
  /// 第一行不居中：键盘收起后系统不让内容顶部高过收起的搜索栏，居中会先上去再被系统拉回来。
  /// 从下面回到第一行时滚回页顶，让键盘重新展开；键盘收着时上方只有居中的范围栏，靠边的卡片按上到不了。
  /// 从搜索框或范围栏下来时本来就在页顶，交给系统。
  /// 和详情页一样不在末尾留空白，靠后的行居中时由滚动区停在末尾。
  private func scrollToFocusedRow(_ row: String, from previous: String?, proxy: ScrollViewProxy) {
    let isFirst = row == firstRow
    if isFirst, previous == nil { return rowScroll.cancel() }
    rowScroll.move(proxy, to: row, anchor: isFirst ? .top : .bottom, reduceMotion: reduceMotion)
  }

  var body: some View {
    ScrollViewReader { proxy in
      resultsScrollView
        // 焦点回到搜索框或范围栏时为 nil，再下来也算换行。
        .onChange(of: focusedRow) { previous, row in
          guard let row else {
            rowScroll.cancel()
            return
          }
          rowScroll.schedule {
            guard focusedRow == row else { return }
            scrollToFocusedRow(row, from: previous, proxy: proxy)
          }
        }
        .onDisappear { rowScroll.reset() }
    }
  }

  private var resultsScrollView: some View {
    ScrollView(.vertical) {
      content(rowLayout)
        .background(rowScroll.trackedContentMarker)
    }
    .scrollTargetBehavior(rowScroll.behavior)
    .onScrollPhaseChange { _, phase in rowScroll.phaseChanged(phase) }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .onScrollGeometryChange(for: CGFloat.self) { geometry in
      Self.centerMarkerHeight(for: geometry)
    } action: { _, height in
      centerMarkerHeight = height
    }
    .focusSection()
  }
}

struct SearchRowLayout {
  let scroll: FocusRowScroll
  let focusedRow: FocusState<String?>.Binding
  let firstRow: String?
  let markerHeight: CGFloat
}

extension View {
  func scrollRow(_ row: String, layout: SearchRowLayout) -> some View {
    focused(layout.focusedRow, equals: row)
      .background {
        if row == layout.firstRow {
          layout.scroll.pageMarker(row)
        } else {
          layout.scroll.bottomAlignedRowMarker(
            row, centered: layout.markerHeight > 0, height: layout.markerHeight)
        }
      }
  }
}

// MARK: - 媒体/系列结果行
struct ResultRow: View {
  @EnvironmentObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  /// 为 nil 时不显示行标题（搜索页的热门行）。
  let title: String?
  let rowId: String
  let items: [MediaInfo]
  let subscriptionHandler: SubscriptionHandler
  let tail: DetailShelfTail
  let loadsPageImages: Bool
  /// 新一轮检索还在跑、这一行显示的仍是上一轮的卡片：标题上给一个加载指示。
  var isUpdating: Bool = false
  let onLoadMore: (MediaInfo.ID?) -> Void
  let onRetry: () -> Void
  let onShareTapped: (SubscribeShare) -> Void
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler

  @FocusState private var focusedItemId: MediaInfo.ID?
  @State private var imageAnchorId: MediaInfo.ID?
  /// 预加载防抖任务：避免快速滚动时触发过多无效请求
  @State private var preloadDebounceTask: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let title {
        HStack(spacing: 10) {
          Text(title)
            .font(.callout)
            .bold()
            .foregroundStyle(.secondary)
            .focusLiftHeaderPart()
          if isUpdating {
            // 转圈挂在标题这一行上：出现和消失都不改变行高，卡片不会被推上推下。
            SizedProgressView(diameter: 18)
              .accessibilityLabel("正在检索")
          }
        }
        .padding(.leading, 8)
      }

      FocusedCardScrollView {
        HStack(spacing: 40) {
          let anchor = focusedItemId ?? imageAnchorId
          let anchorIndex = anchor.flatMap { id in items.firstIndex { $0.id == id } }
          FocusShelfCards(items: items, anchorID: anchor, width: MediaCard.defaultPosterSize.width) { index, item in
            MediaCard(
              title: item.cleanedTitle ?? "",
              posterUrl: item.imageURLs(using: apiService).poster,
              posterFallbackUrl: item.imageURLs(using: apiService).posterFallback,
              typeText: item.displayTypeText,
              ratingText: item.vote_average.map { String(format: "%.1f", $0) },
              libraryQuery: MediaStatusQuery(item),
              bottomLeftText: nil,
              bottomLeftSecondaryText: nil,
              source: MediaSource.from(mediaInfo: item),
              loadsImage: loadsPageImages
                && ImageLoadWindow.containsHorizontalItem(
                  at: index,
                  itemCount: items.count,
                  anchorIndex: anchorIndex,
                  cardKind: .media,
                  usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
                ),
              action: {
                if let share = item.subscribeShare {
                  onShareTapped(share)
                } else {
                  preloadDebounceTask?.cancel()
                  let sourceToken = navigationCoordinator.sourceToken()
                  Task { @MainActor in
                    await mediaActionHandler.openMediaDetail(
                      item,
                      in: navigationCoordinator,
                      sourceToken: sourceToken,
                      loadingPosterURL: item.imageURLs(using: apiService).poster
                    )
                  }
                }
              }
            )
            .focused($focusedItemId, equals: item.id)
            .mediaContextMenu(item: item, subscriptionHandler: subscriptionHandler)
          }

          switch tail {
          case .loading:
            RowLoadingTail(height: 384)
          case .retry:
            // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
            ShelfRetryTail(height: 384) {
              // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
              if let lastId = items.last?.id {
                focusedItemId = lastId
              }
              onRetry()
            }
          case .none:
            EmptyView()
          }
        }
        .padding(.top, 25)
        .padding(.bottom, 30)
        .onChange(of: focusedItemId) { _, newId in
          // 预加载触发：聚焦后延迟 ~300ms，防止快速滚动时浪费请求
          preloadDebounceTask?.cancel()
          if let newId = newId, let item = items.first(where: { $0.id == newId }) {
            imageAnchorId = newId
            apiService.mediaPreloader.focusDidMove(to: newId, stackID: navigationCoordinator.id)
            // 只有带 collection_id 的合集走 CollectionDetailView，不预加载普通详情。
            // collection-like type 但缺少 collection_id 时仍按普通媒体处理，和 Web 保持一致。
            if item.shouldPreloadDetail {
              preloadDebounceTask = Task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                apiService.mediaPreloader.preloadFocusedCandidateIfNeeded(
                  for: item,
                  stackID: navigationCoordinator.id
                )
              }
            }
            // 分页加载
            onLoadMore(newId)
          }
        }
      }
      .scrollClipDisabled()
      .focusSection()
    }
    .focusLiftRow(cardImageSize: MediaCard.defaultPosterSize)
    .onDisappear { preloadDebounceTask?.cancel() }
  }
}

// MARK: - 人物结果行
struct PersonResultRow: View {
  @EnvironmentObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  let title: String
  let rowId: String
  let items: [Person]
  let tail: DetailShelfTail
  let loadsPageImages: Bool
  /// 新一轮检索还在跑、这一行显示的仍是上一轮的卡片：标题上给一个加载指示。
  var isUpdating: Bool = false
  let onLoadMore: (Person.ID?) -> Void
  let onRetry: () -> Void
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  @FocusState private var focusedItemId: Person.ID?
  @State private var imageAnchorId: Person.ID?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        Text(title)
          .font(.callout)
          .bold()
          .foregroundStyle(.secondary)
          .focusLiftHeaderPart()
        if isUpdating {
          // 转圈挂在标题这一行上：出现和消失都不改变行高，卡片不会被推上推下。
          SizedProgressView(diameter: 18)
            .accessibilityLabel("正在检索")
        }
      }
      .padding(.leading, 8)

      FocusedCardScrollView {
        HStack(spacing: 40) {
          let anchor = focusedItemId ?? imageAnchorId
          let anchorIndex = anchor.flatMap { id in items.firstIndex { $0.id == id } }
          FocusShelfCards(items: items, anchorID: anchor, width: PersonCard.imageSize.width) { index, item in
            PersonCard(
              person: item,
              loadsImage: loadsPageImages
                && ImageLoadWindow.containsHorizontalItem(
                  at: index,
                  itemCount: items.count,
                  anchorIndex: anchorIndex,
                  cardKind: .person,
                  usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
                )
            ) {
              navigationCoordinator.push(item)
            }
            .focused($focusedItemId, equals: item.id)
            .compositingGroup()
            .contextMenu {
              Button {
                navigationCoordinator.push(item)
              } label: {
                Label("详情", systemImage: AppSymbol.details)
              }
            }
          }

          switch tail {
          case .loading:
            RowLoadingTail(height: 315)
          case .retry:
            // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
            ShelfRetryTail(height: 315) {
              // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
              if let lastId = items.last?.id {
                focusedItemId = lastId
              }
              onRetry()
            }
          case .none:
            EmptyView()
          }
        }
        .padding(.top, 25)
        .padding(.bottom, 30)
        .onChange(of: focusedItemId) { _, newId in
          if let newId = newId {
            imageAnchorId = newId
            apiService.mediaPreloader.focusDidMove(
              to: "person:\(newId)",
              stackID: navigationCoordinator.id
            )
            onLoadMore(newId)
          }
        }
      }
      .scrollClipDisabled()
      .focusSection()
    }
    .focusLiftRow(cardImageSize: PersonCard.imageSize)
  }
}

// MARK: - 最佳结果行

/// 最多 12 张，按列从上往下排。一次挂载所有列，末列只有一张时仍然靠上。
struct BestResultColumns<Card: View>: View {
  let items: [BestResultItem]
  let anchorID: String?
  let usesFocusWindow: Bool
  @ViewBuilder let card: (Int, BestResultItem, Bool) -> Card

  var body: some View {
    let rows = items.count <= 3 ? 1 : 2
    let columns = DetailPageRanges.ranges(count: items.count, size: rows)
    let anchorColumn = anchorID.flatMap { id in items.firstIndex { $0.id == id } }.map { $0 / rows }
    HStack(alignment: .top, spacing: 26) {
      ForEach(columns, id: \.lowerBound) { column in
        let nearby = ImageLoadWindow.containsHorizontalItem(
          at: column.lowerBound / rows, itemCount: columns.count, anchorIndex: anchorColumn,
          cardKind: .bestResultColumn, usesFocusWindow: usesFocusWindow)
        VStack(spacing: 26) {
          ForEach(Array(items[column].enumerated()), id: \.element.id) { entry in
            card(column.lowerBound + entry.offset, entry.element, nearby)
          }
        }
      }
    }
  }
}

private struct BestResultRow: View {
  @EnvironmentObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  let title: String
  let items: [BestResultItem]
  let subscriptionHandler: SubscriptionHandler
  let searchID: UUID?
  let loadsPageImages: Bool
  /// 新一轮检索还在跑、这一行显示的仍是上一轮的卡片：标题上给一个加载指示。
  let isUpdating: Bool
  let onShareTapped: (SubscribeShare) -> Void
  let onItemFocused: () -> Void
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @FocusState private var focusedItemId: String?
  @State private var imageAnchorId: String?
  /// 预加载防抖任务：避免快速滚动时触发过多无效请求
  @State private var preloadDebounceTask: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        Text(title)
          .font(.callout)
          .bold()
          .foregroundStyle(.secondary)
        if isUpdating {
          SizedProgressView(diameter: 18)
            .accessibilityLabel("正在检索")
        }
      }
      .padding(.leading, 8)

      FocusedCardScrollView {
        BestResultColumns(
          items: items, anchorID: focusedItemId ?? imageAnchorId,
          usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
        ) { _, item, nearby in
          let loadsImage = loadsPageImages && nearby
          switch item {
          case .media(let media):
            let subtitle = BestResultCard.mediaSubtitle(for: media)
            let libraryQuery = MediaStatusQuery(media)

            BestResultCard(
              title: media.cleanedTitle ?? "",
              type: media.displayTypeText,
              posterUrl: media.imageURLs(using: apiService).poster,
              posterFallbackUrl: media.imageURLs(using: apiService).posterFallback,
              subtitle: subtitle,
              libraryQuery: libraryQuery,
              knownLibraryHit: libraryQuery.flatMap(apiService.cachedCardHit),
              searchID: searchID,
              loadsImage: loadsImage,
              action: {
                if let share = media.subscribeShare {
                  onShareTapped(share)
                } else {
                  preloadDebounceTask?.cancel()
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
              }
            )
            .focused($focusedItemId, equals: item.id)
            .mediaContextMenu(item: media, subscriptionHandler: subscriptionHandler)
          case .person(let person):
            let sourceStr = MediaMetadataText.sourceTitle(for: person.source)
            let jobOrChar =
              (person.job != nil && !person.job!.isEmpty) ? person.job : person.character
            let subtitleParts = ["人物", jobOrChar, sourceStr].compactMap { $0 }.filter {
              !$0.isEmpty
            }
            let subtitle = subtitleParts.joined(separator: " · ")

            BestResultCard(
              title: person.name ?? "未知",
              type: "人物",
              posterUrl: person.imageURLs(using: apiService).profile,
              subtitle: subtitle,
              loadsImage: loadsImage,
              action: { navigationCoordinator.push(person) }
            )
            .focused($focusedItemId, equals: item.id)
            .compositingGroup()
            .contextMenu {
              Button {
                navigationCoordinator.push(person)
              } label: {
                Label("详情", systemImage: AppSymbol.details)
              }
            }
          }
        }
        .padding(.top, 25)
        .padding(.bottom, 30)
      }
      .scrollClipDisabled()
      .focusSection()
      .onChange(of: focusedItemId) { _, newId in
        // 预加载触发：聚焦后延迟 ~300ms，防止快速滚动时浪费请求
        preloadDebounceTask?.cancel()
        if let newId = newId, let item = items.first(where: { $0.id == newId }) {
          imageAnchorId = newId
          onItemFocused()
          // 仅对媒体类型预加载，人物类型走 PersonDetailView，不需要 MediaPreloader
          if case .media(let media) = item, media.shouldPreloadDetail {
            apiService.mediaPreloader.focusDidMove(
              to: media.id,
              stackID: navigationCoordinator.id
            )
            preloadDebounceTask = Task {
              try? await Task.sleep(for: .milliseconds(300))
              guard !Task.isCancelled else { return }
              apiService.mediaPreloader.preloadFocusedCandidateIfNeeded(
                for: media,
                stackID: navigationCoordinator.id
              )
            }
          } else {
            apiService.mediaPreloader.focusDidMove(
              to: newId,
              stackID: navigationCoordinator.id
            )
          }
        }
      }
    }
    .onDisappear { preloadDebounceTask?.cancel() }
  }
}

private extension UIView {
  /// 只认系统搜索框里的输入框；同一页弹出的 Sheet 里也有 UITextField，不能把它们的组词状态算进来。
  var isInsideSearchBar: Bool {
    var view = superview
    while let current = view {
      if current is UISearchBar { return true }
      view = current.superview
    }
    return false
  }
}
