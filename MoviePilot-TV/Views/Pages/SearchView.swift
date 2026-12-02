import SwiftUI

struct SearchView: View {
  private let isSelected: Bool
  @StateObject private var viewModel: SearchViewModel
  @ObservedObject private var apiService: APIService
  @StateObject private var navigationCoordinator: ImageNavigationCoordinator
  @StateObject private var trending = SearchTrendingModel()
  @ObservedObject private var searchHistory = SearchHistoryStore.shared
  @ObservedObject private var suggestionStore = SearchSuggestionStore.shared
  @State private var subscriptionHandler: SubscriptionHandler
  @State private var trendingScrollPosition: String?
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var topShelfManager: TopShelfManager

  init(apiService: APIService, isSelected: Bool = true) {
    self.apiService = apiService
    _viewModel = StateObject(wrappedValue: SearchViewModel(apiService: apiService))
    _navigationCoordinator = StateObject(wrappedValue: ImageNavigationCoordinator(apiService: apiService))
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    self.isSelected = isSelected
  }

  /// 定义可用的搜索类型
  private var availableSearchTypes: [SearchType] {
    viewModel.availableSearchTypes
  }

  /// 资源与字幕是手动检索，标签下面给一行站点筛选和搜索按钮。
  private var showsActionRow: Bool {
    viewModel.searchType == .resource || viewModel.searchType == .subtitle
  }

  /// 热门行取的是主屏货架当前那一档；用户关掉货架时用默认档。
  private var trendingRequest: SearchTrendingModel.Request? {
    guard let profileKey = apiService.profileKey else { return nil }
    let selection =
      topShelfManager.selection
      ?? TopShelfSelectionPolicy.resolve(saved: nil, shelves: RecommendViewModel.allShelves)
    guard let selection else { return nil }
    return SearchTrendingModel.Request(
      shelfID: selection.id,
      title: selection.title,
      requestPath: selection.requestPath,
      isSubscriptionShare: selection.isSubscriptionShare,
      profileKey: profileKey
    )
  }

  /// 进入聚合标签、搜索框为空时取一次热门；换账号或换货架后 key 变化，作废重取。
  private struct TrendingTaskKey: Equatable {
    let request: SearchTrendingModel.Request?
    let showsTrending: Bool
  }

  private var trendingTaskKey: TrendingTaskKey {
    TrendingTaskKey(
      request: trendingRequest,
      showsTrending: viewModel.searchType == .unified && viewModel.normalizedQuery.isEmpty
    )
  }

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      VStack(spacing: 0) {
        if showsActionRow {
          actionRow
        }
        content
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .navigationDestination(for: ImageNavigationEntry.self) { entry in
        ImageNavigationDestination(entry: entry)
      }
      .onReceive(apiService.navigationResets) { _ in
        subscriptionHandler.cancelPresentation()
        subscriptionHandler = SubscriptionHandler(apiService: apiService)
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
      // 补全只把名字填进搜索框；三个标签共用同一份补全库。
      .searchSuggestions {
        ForEach(viewModel.suggestions, id: \.self) { suggestion in
          Text(suggestion)
            .searchCompletion(suggestion)
        }
      }
      .onSubmit(of: .search) {
        Task { await viewModel.submitCurrentSearch() }
      }
      // 登录账号换了搜索站点来源时重载站点，避免沿用上一个账号的站点列表。
      .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
        if source != .unavailable, isSelected, scenePhase == .active {
          Task { await viewModel.siteFilter.loadSites() }
        }
      }
      .task(id: isSelected && scenePhase == .active) {
        guard isSelected, scenePhase == .active else { return }
        viewModel.normalizeSearchTypeForPermissions()
        // 补全库在后台读盘，读完再按当前搜索框算一次候选。
        await SearchSuggestionStore.shared.prepare()
        viewModel.refreshSuggestions()
        if availableSearchTypes.contains(.resource)
          || availableSearchTypes.contains(.subtitle)
        {
          await viewModel.siteFilter.loadSites()
        }
      }
      .task(id: trendingTaskKey) {
        guard trendingTaskKey.showsTrending, let request = trendingTaskKey.request else { return }
        await trending.load(request)
      }
    }
    .environment(\.pageImageLifecycle, navigationCoordinator.rootLifecycle)
    .environmentObject(navigationCoordinator)
    .environmentObject(subscriptionHandler)
    .onAppear { updateStackForeground() }
    .onChange(of: isSelected) { _, selected in
      updateStackForeground()
      if !selected {
        viewModel.pagedSearch?.deactivate()
      } else {
        viewModel.pagedSearch?.refreshRuleAvailability()
      }
    }
    .onDisappear {
      viewModel.pagedSearch?.deactivate()
    }
    .onChange(of: scenePhase) { _, _ in updateStackForeground() }
    // 设置页清空搜索记录后，正在显示的补全候选要立刻撤下。
    .onChange(of: suggestionStore.revision) { _, _ in viewModel.refreshSuggestions() }
  }

  // MARK: - 操作行

  /// 站点筛选与「搜索资源／搜索字幕」。改了站点不重搜，按下按钮才生效。
  private var actionRow: some View {
    HStack(spacing: 44) {
      SearchSiteSelectionMenu(viewModel: viewModel.siteFilter) {
        HStack(spacing: 8) {
          Image(systemName: AppSymbol.site)
          Text(viewModel.siteFilter.siteButtonLabel)
        }
        .font(.caption)
        .foregroundColor(.primary)
      }
      .controlSize(.small)

      Button {
        Task { await viewModel.submitCurrentSearch() }
      } label: {
        Label(viewModel.searchType.submitTitle, systemImage: AppSymbol.search)
      }
      .disabled(!viewModel.canSubmitSearch)
    }
    .padding(.top, 34)
    .padding(.bottom, 6)
    .focusSection()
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
        onCancel: { viewModel.cancelPagedSearch() }
      ) {
        EmptyView()
      }
    } else if viewModel.resourceIsLoading {
      resourceProgress
    } else if viewModel.resourceHasSearched {
      TorrentsResultView(
        result: viewModel.resourceResults,
        emptyDescription: viewModel.resourceErrorMessage
      ) {
        EmptyView()
      }
    } else {
      recentSearches
    }
  }

  @ViewBuilder
  private var subtitleContent: some View {
    if let search = viewModel.subtitleSearch {
      SubtitleResultsBody(
        search: search,
        imageLifecycle: navigationCoordinator.rootLifecycle,
        onCancel: { viewModel.cancelSubtitleSearch() }
      ) {
        EmptyView()
      }
    } else {
      recentSearches
    }
  }

  // MARK: - 热门海报行

  @ViewBuilder
  private var trendingContent: some View {
    if trending.isLoading {
      VStack(spacing: 0) {
        Spacer()
        ProgressView()
        Spacer()
      }
      .frame(maxWidth: .infinity)
    } else if let message = trending.errorMessage {
      trendingFailure(message)
    } else if !trending.items.isEmpty, let request = trendingRequest {
      trendingRow(request)
    } else {
      searchPlaceholder
    }
  }

  private func trendingRow(_ request: SearchTrendingModel.Request) -> some View {
    // 订阅分享那一档在主屏也按普通媒体展示，这里同样只进详情，不弹复用订阅。
    ResultRow(
      title: request.title,
      rowId: "trending",
      items: trending.items,
      isLoadingMore: false,
      loadsPageImages: true,
      onLoadMore: { _ in },
      scrollPosition: $trendingScrollPosition,
      onShareTapped: { _ in }
    )
    .padding(.top, 20)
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

      Button("重试") {
        guard let request = trendingRequest else { return }
        Task { await trending.reload(request) }
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 40)
    .focusSection()
  }

  // MARK: - 最近搜索

  /// 资源与字幕标签还没搜过时显示最近搜索；点一条直接按当前标签检索。
  @ViewBuilder
  private var recentSearches: some View {
    let terms = searchHistory.terms(for: apiService.profileKey)
    if terms.isEmpty {
      searchPlaceholder
    } else {
      VStack(alignment: .leading, spacing: 12) {
        Text("最近搜索")
          .font(.callout)
          .bold()
          .foregroundStyle(.secondary)
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 20) {
            ForEach(terms, id: \.self) { term in
              Button(term) {
                Task { await viewModel.applyRecentSearch(term) }
              }
            }
          }
          .padding(.vertical, 10)
        }
        .scrollClipDisabled()
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.top, 40)
      .focusSection()
    }
  }

  /// 不支持分页的旧版资源搜索没有自己的会话，进度由页面显示。
  private var resourceProgress: some View {
    VStack(spacing: 20) {
      Spacer()
      ProgressView(viewModel.searchProgressText)
      if viewModel.searchProgress > 0 {
        ProgressView(value: viewModel.searchProgress, total: 100)
          .progressViewStyle(.linear)
          .frame(width: 360)
      }
      Button("取消") {
        viewModel.cancelResourceSearch()
      }
      Spacer()
    }
    .frame(maxWidth: .infinity)
    .focusSection()
  }

  /// 还没开始检索时的占位；不放置可聚焦控件，避免焦点停在按了没反应的地方。
  private var searchPlaceholder: some View {
    Color.clear
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func updateStackForeground() {
    navigationCoordinator.setStackPresentation(isSelected: isSelected, scenePhase: scenePhase)
  }

}
// MARK: - 聚合搜索结果
struct UnifiedSearchResult: View {
  @ObservedObject var viewModel: SearchViewModel
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let onShareTapped: (SubscribeShare) -> Void

  @State private var scrollPosition: String?

  init(
    viewModel: SearchViewModel,
    imageLifecycle: PageImageLifecycle,
    onShareTapped: @escaping (SubscribeShare) -> Void
  ) {
    self.viewModel = viewModel
    self.imageLifecycle = imageLifecycle
    self.onShareTapped = onShareTapped
  }

  private var hasAnyResults: Bool {
    viewModel.unifiedHasAnyResults
  }

  /// 结果行行尾状态：直接读分页器的实时值，搜索页没有出栈转场，不需要冻结。
  private static func rowTail<Item: Identifiable>(for paginator: Paginator<Item>?) -> DetailShelfTail {
    guard let paginator else { return .none }
    return .resolve(isLoadingMore: paginator.isLoadingMore, hasError: paginator.hasError)
  }

  @ViewBuilder
  private func mediaResultRow(
    title: String,
    rowId: String,
    items: [MediaInfo],
    paginator: Paginator<MediaInfo>?
  ) -> some View {
    if !items.isEmpty {
      ResultRow(
        title: title,
        rowId: rowId,
        items: items,
        tail: Self.rowTail(for: paginator),
        loadsPageImages: true,
        onLoadMore: { focusedId in
          Task { await paginator?.loadMore(focusedId) }
        },
        onRetry: { paginator?.startRetryAfterError() },
        scrollPosition: $scrollPosition,
        onShareTapped: onShareTapped
      )
      .id(rowId)
    }
  }

  /// 失败与空结果是两个状态：失败给出可重试的提示，不再显示成「没有结果」。
  @ViewBuilder
  private func statusContent() -> some View {
    if let message = viewModel.unifiedErrorMessage {
      EmptyDataView(
        title: "聚合搜索失败",
        systemImage: AppSymbol.search,
        description: message,
        actionTitle: "重试",
        action: { Task { await viewModel.retryUnifiedSearch() } }
      )
      .padding(.top, 50)
    } else if viewModel.unifiedHasSearched && !hasAnyResults {
      ContentUnavailableView {
        Label(
          "没有找到“\(viewModel.unifiedQuery)”相关结果",
          systemImage: AppSymbol.search
        )
      }
      .padding(.top, 50)
    } else {
      // 最佳结果
      let bestResults = viewModel.bestResults
      if !bestResults.isEmpty {
        BestResultRow(
          title: "最佳结果",
          items: bestResults,
          loadsPageImages: true,
          scrollPosition: $scrollPosition,
          onShareTapped: onShareTapped
        )
        .id("best")
      }
    }
  }

  var body: some View {
    ScrollView(.vertical) {
      VStack(spacing: 30) {
        // 加载中不清空已有结果，只在原位置显示进度，避免每打一个字页面就闪一下。
        if viewModel.isUnifiedPending || viewModel.isUnifiedSearching {
          ProgressView()
            .padding(.top, 40)
        }

        statusContent()

        // 订阅分享结果行
        mediaResultRow(
          title: "订阅分享",
          rowId: "shares",
          items: viewModel.subscriptionSharePaginator?.items ?? [],
          paginator: viewModel.subscriptionSharePaginator
        )

        // 电影、电视剧、系列结果行
        mediaResultRow(
          title: "电影",
          rowId: "movies",
          items: viewModel.moviePaginator?.items ?? [],
          paginator: viewModel.moviePaginator
        )

        mediaResultRow(
          title: "电视剧",
          rowId: "tv",
          items: viewModel.tvPaginator?.items ?? [],
          paginator: viewModel.tvPaginator
        )

        mediaResultRow(
          title: "系列",
          rowId: "collections",
          items: viewModel.collectionPaginator?.items ?? [],
          paginator: viewModel.collectionPaginator
        )

        // 人物结果行
        let personResults = viewModel.personPaginator?.items ?? []
        if !personResults.isEmpty {
          PersonResultRow(
            title: "演职人员",
            rowId: "persons",
            items: personResults,
            tail: Self.rowTail(for: viewModel.personPaginator),
            loadsPageImages: true,
            onLoadMore: { focusedId in
              Task { await viewModel.personPaginator?.loadMore(focusedId) }
            },
            onRetry: { viewModel.personPaginator?.startRetryAfterError() },
            scrollPosition: $scrollPosition
          )
          .id("persons")
        }
      }
      .scrollTargetLayout()
    }
    .scrollPosition(id: $scrollPosition, anchor: .center)
    .animation(.snappy, value: scrollPosition)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .focusSection()
  }
}

// MARK: - 媒体/系列结果行
private struct ResultRow: View {
  @EnvironmentObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  let title: String
  let rowId: String
  let items: [MediaInfo]
  let tail: DetailShelfTail
  let loadsPageImages: Bool
  let onLoadMore: (MediaInfo.ID?) -> Void
  let onRetry: () -> Void
  @Binding var scrollPosition: String?
  let onShareTapped: (SubscribeShare) -> Void
  @EnvironmentObject var subscriptionHandler: SubscriptionHandler
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler

  @FocusState private var focusedItemId: MediaInfo.ID?
  @State private var imageAnchorId: MediaInfo.ID?
  /// 预加载防抖任务：避免快速滚动时触发过多无效请求
  @State private var preloadDebounceTask: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title)
        .font(.callout)
        .bold()
        .foregroundStyle(.secondary)
        .focusLiftHeaderPart()
        .padding(.leading, 8)

      ScrollView(.horizontal, showsIndicators: false) {
        LazyHStack(spacing: 40) {
          ForEach(Array(items.enumerated()), id: \.element.id) { entry in
            let index = entry.offset
            let item = entry.element
            MediaCard(
              title: item.cleanedTitle ?? "",
              posterUrl: item.imageURLs(using: apiService).poster,
              posterFallbackUrl: item.imageURLs(using: apiService).posterFallback,
              typeText: item.displayTypeText,
              ratingText: item.vote_average.map { String(format: "%.1f", $0) },
              bottomLeftText: nil,
              bottomLeftSecondaryText: nil,
              source: MediaSource.from(mediaInfo: item),
              loadsImage: loadsPageImages
                && ImageLoadWindow.containsHorizontalItem(
                  at: index,
                  itemCount: items.count,
                  anchorIndex: imageAnchorId.flatMap { id in
                    items.firstIndex(where: { $0.id == id })
                  },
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
            .mediaContextMenu(
              item: item
            )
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
            scrollPosition = rowId
            onLoadMore(newId)
          }
        }
      }
      .scrollClipDisabled()
      .focusSection()
    }
    .focusLiftRow(cardImageSize: MediaCard.defaultPosterSize)
  }
}

// MARK: - 人物结果行
private struct PersonResultRow: View {
  @EnvironmentObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  let title: String
  let rowId: String
  let items: [Person]
  let tail: DetailShelfTail
  let loadsPageImages: Bool
  let onLoadMore: (Person.ID?) -> Void
  let onRetry: () -> Void
  @Binding var scrollPosition: String?
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  @FocusState private var focusedItemId: Person.ID?
  @State private var imageAnchorId: Person.ID?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title)
        .font(.callout)
        .bold()
        .foregroundStyle(.secondary)
        .focusLiftHeaderPart()
        .padding(.leading, 8)

      ScrollView(.horizontal, showsIndicators: false) {
        LazyHStack(spacing: 40) {
          ForEach(Array(items.enumerated()), id: \.element.id) { entry in
            let index = entry.offset
            let item = entry.element
            PersonCard(
              person: item,
              loadsImage: loadsPageImages
                && ImageLoadWindow.containsHorizontalItem(
                  at: index,
                  itemCount: items.count,
                  anchorIndex: imageAnchorId.flatMap { id in
                    items.firstIndex(where: { $0.id == id })
                  },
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
            scrollPosition = rowId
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
private struct BestResultRow: View {
  @EnvironmentObject private var apiService: APIService
  private var memoryOptimization = MemoryOptimizationSettings()
  let title: String
  let items: [BestResultItem]
  let loadsPageImages: Bool
  @Binding var scrollPosition: String?
  let onShareTapped: (SubscribeShare) -> Void
  @EnvironmentObject var subscriptionHandler: SubscriptionHandler
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @FocusState private var focusedItemId: String?
  @State private var imageAnchorId: String?
  /// 预加载防抖任务：避免快速滚动时触发过多无效请求
  @State private var preloadDebounceTask: Task<Void, Never>?

  private var gridRows: [GridItem] {
    if items.count <= 3 {
      return [GridItem(.fixed(190))]
    } else {
      return [GridItem(.fixed(190), spacing: 26), GridItem(.fixed(190))]
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title)
        .font(.callout)
        .bold()
        .foregroundStyle(.secondary)
        .padding(.leading, 8)

      ScrollView(.horizontal, showsIndicators: false) {
        LazyHGrid(rows: gridRows, spacing: 26) {
          ForEach(Array(items.enumerated()), id: \.element.id) { entry in
            let index = entry.offset
            let item = entry.element
            let loadsImage = loadsPageImages
              && ImageLoadWindow.containsHorizontalItem(
                at: index,
                itemCount: items.count,
                anchorIndex: imageAnchorId.flatMap { id in
                  items.firstIndex(where: { $0.id == id })
                },
                cardKind: .media,
                usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
              )
            switch item {
            case .media(let media):
              let subtitle = BestResultCard.mediaSubtitle(for: media)

              BestResultCard(
                title: media.cleanedTitle ?? "",
                type: media.displayTypeText,
                posterUrl: media.imageURLs(using: apiService).poster,
                posterFallbackUrl: media.imageURLs(using: apiService).posterFallback,
                subtitle: subtitle,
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
              .mediaContextMenu(
                item: media
              )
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
          scrollPosition = "best"
        }
      }
    }
    .padding(.top, 0)
  }
}
