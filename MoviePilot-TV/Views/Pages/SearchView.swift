import SwiftUI

struct SearchView: View {
  private let isSelected: Bool
  @StateObject private var viewModel: SearchViewModel
  @StateObject private var mediaSources: MediaSourceOptionsModel
  @ObservedObject private var apiService: APIService
  @StateObject private var navigationCoordinator: ImageNavigationCoordinator
  @State private var subscriptionHandler: SubscriptionHandler
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler

  init(apiService: APIService, isSelected: Bool = true) {
    self.apiService = apiService
    _viewModel = StateObject(wrappedValue: SearchViewModel(apiService: apiService))
    _mediaSources = StateObject(wrappedValue: MediaSourceOptionsModel(apiService: apiService))
    _navigationCoordinator = StateObject(wrappedValue: ImageNavigationCoordinator(apiService: apiService))
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
    self.isSelected = isSelected
  }

  // 焦点管理枚举：定义页面内可获得焦点的区域
  enum Field: Hashable {
    case searchType(SearchType)
    case site(Int)  // 站点筛选按钮
    case mediaSource
  }
  @FocusState private var focusedField: Field?
  @State private var lastFocusedField: Field?

  private var visibleFilterSearchType: SearchType {
    switch focusedField ?? lastFocusedField {
    case .searchType(let type):
      return type
    case .site:
      return viewModel.searchType == .subtitle ? .subtitle : .resource
    case .mediaSource:
      return .unified
    case nil:
      return viewModel.searchType
    }
  }

  private var shouldShowSiteFilter: Bool {
    visibleFilterSearchType == .resource || visibleFilterSearchType == .subtitle
  }

  private var shouldShowMediaSourceFilter: Bool {
    visibleFilterSearchType == .unified
  }

  /// 定义可用的搜索类型
  private var availableSearchTypes: [SearchType] {
    viewModel.availableSearchTypes
  }

  /// 从搜索栏或结果列表移进页眉时，停在当前选中的搜索类型上。
  private func focusSearchType() {
    focusedField = .searchType(viewModel.searchType)
  }

  /// 搜索页眉：包含搜索类型切换组和站点过滤器
  @ViewBuilder
  private var searchHeader: some View {
    VStack(spacing: 0) {
      // 焦点重定向：捕获从系统原生搜索栏向下的焦点
      FocusRedirector(isEnabled: focusedField == nil, redirect: focusSearchType)

      HStack(spacing: 30) {
        ZStack(alignment: .trailing) {
          // 聚合搜索来源按钮放在左侧，不影响中间搜索类型按钮的位置。
          if shouldShowMediaSourceFilter {
            Menu {
              Picker("搜索来源", selection: $viewModel.mediaSearchSource) {
                Text("默认").tag(MediaSearchSource?.none)
                ForEach(mediaSources.options(including: viewModel.mediaSearchSource)) { option in
                  Text(option.title).tag(Optional(option.source))
                }
              }
              .pickerStyle(.inline)
            } label: {
              HStack(spacing: 8) {
                Image(systemName: AppSymbol.mediaSource)
                Text("搜索来源：\(viewModel.mediaSearchSource.map(mediaSources.title(for:)) ?? "默认")")
              }
              .font(.caption)
              .foregroundColor(.primary)
            }
            .menuStyle(.button)
            .controlSize(.small)
            .focused($focusedField, equals: .mediaSource)
            .transition(.move(edge: .trailing).combined(with: .opacity))
          }
        }
        .frame(width: 300, alignment: .trailing)

        // 搜索类型按钮组
        HStack(spacing: 20) {
          ForEach(availableSearchTypes.indices, id: \.self) { index in
            let type = availableSearchTypes[index]
            Button(action: {
              viewModel.searchType = type
              Task { await viewModel.autoSearch() }
            }) {
              HStack(spacing: 8) {
                Image(systemName: AppSymbol.search)
                Text(type.rawValue)
              }
            }
            .focused($focusedField, equals: .searchType(type))
            .foregroundColor(.primary)

            if index < availableSearchTypes.count - 1 {
              Divider()
                .frame(height: 36)
            }
          }
        }

        ZStack(alignment: .leading) {
          // 资源与字幕共用当前页面的站点选择。
          if shouldShowSiteFilter {
            // 站点改了只影响下一次点搜索，不自动重搜。
            SearchSiteSelectionMenu(viewModel: viewModel.siteFilter) {
              HStack(spacing: 8) {
                Image(systemName: AppSymbol.site)
                Text(viewModel.siteFilter.siteButtonLabel)
              }
              .font(.caption)
              .foregroundColor(.primary)
            }
            .controlSize(.small)
            .focused($focusedField, equals: .site(0))
            .transition(.move(edge: .leading).combined(with: .opacity))
          }
        }
        .frame(width: 300, alignment: .leading)
      }
      .frame(maxWidth: .infinity)
      .animation(.snappy, value: shouldShowSiteFilter)
      .animation(.snappy, value: shouldShowMediaSourceFilter)
      .padding(.vertical, 0)

      // 焦点重定向：捕获从下方结果列表向上的焦点
      FocusRedirector(isEnabled: focusedField == nil, redirect: focusSearchType)
    }
  }

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      Group {
        if viewModel.searchType == .resource, let search = viewModel.pagedSearch {
          PagedResourceResultsView(search: search, onCancel: { viewModel.cancelPagedSearch() }) {
            searchHeader
          }
        } else if viewModel.searchType == .subtitle, let search = viewModel.subtitleSearch {
          SubtitleResultsBody(
            search: search, imageLifecycle: navigationCoordinator.rootLifecycle,
            onCancel: { viewModel.cancelSubtitleSearch() }
          ) {
            searchHeader
          }
        } else if viewModel.isLoading {
          VStack {
            searchHeader
            Spacer()
            if viewModel.searchType == .resource {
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
              // 与分页搜索一致：搜索类型按钮不在中线，单独成焦点区，往下按才能落到居中的「取消」。
              .frame(maxWidth: .infinity)
              .focusSection()
            } else {
              ProgressView()
            }
            Spacer()
          }
        } else {
          switch viewModel.searchType {
          case .resource:
            if viewModel.hasSearched {
              TorrentsResultView(
                result: viewModel.resourceResults,
                emptyDescription: viewModel.resourceErrorMessage,
                header: { searchHeader }
              )
            } else {
              VStack {
                searchHeader
                Spacer()
              }
            }
          case .subtitle:
            VStack {
              searchHeader
              Spacer()
            }
          case .unified:
            UnifiedSearchResult(
              viewModel: viewModel,
              imageLifecycle: navigationCoordinator.rootLifecycle,
              header: { searchHeader },
              onShareTapped: { share in
                guard apiService.accessPolicy.canViewShares else { return }
                subscriptionHandler.forkSheetRequest = share
              }
            )
          }
        }
      }
      .navigationDestination(for: ImageNavigationEntry.self) { entry in
        ImageNavigationDestination(entry: entry)
      }
      .onReceive(apiService.navigationResets) { _ in
        subscriptionHandler.cancelPresentation()
        subscriptionHandler = SubscriptionHandler(apiService: apiService)
      }
      .mediaSubscriptionAlerts(using: subscriptionHandler)

      // 使用原生搜索栏
      .searchable(text: $viewModel.query, placement: .automatic, prompt: "电影、节目、演职人员等")
      .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
        if source != .unavailable, isSelected, scenePhase == .active {
          Task { await viewModel.siteFilter.loadSites() }
        }
      }
      .task(id: isSelected && scenePhase == .active) {
        guard isSelected, scenePhase == .active else { return }
        viewModel.normalizeSearchTypeForPermissions()
        if viewModel.availableSearchTypes.contains(.resource)
          || viewModel.availableSearchTypes.contains(.subtitle)
        {
          await viewModel.siteFilter.loadSites()
        }
      }
      .task {
        if viewModel.availableSearchTypes.contains(.unified) { await mediaSources.load() }
      }
      .onChange(of: focusedField) { _, newValue in
        if let newValue = newValue {
          lastFocusedField = newValue
        }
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
  }

  private func updateStackForeground() {
    navigationCoordinator.setStackPresentation(isSelected: isSelected, scenePhase: scenePhase)
  }

}

// MARK: - 聚合搜索结果
struct UnifiedSearchResult<Header: View>: View {
  @ObservedObject var viewModel: SearchViewModel
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let header: Header
  let onShareTapped: (SubscribeShare) -> Void

  @State private var scrollPosition: String?

  init(
    viewModel: SearchViewModel,
    imageLifecycle: PageImageLifecycle,
    @ViewBuilder header: () -> Header,
    onShareTapped: @escaping (SubscribeShare) -> Void
  ) {
    self.viewModel = viewModel
    self.imageLifecycle = imageLifecycle
    self.header = header()
    self.onShareTapped = onShareTapped
  }

  private var hasAnyResults: Bool {
    !(viewModel.moviePaginator?.items.isEmpty ?? true)
      || !(viewModel.tvPaginator?.items.isEmpty ?? true)
      || !(viewModel.collectionPaginator?.items.isEmpty ?? true)
      || !(viewModel.personPaginator?.items.isEmpty ?? true)
      || !(viewModel.subscriptionSharePaginator?.items.isEmpty ?? true)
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

  var body: some View {
    ScrollView(.vertical) {
      VStack(spacing: 30) {
        header
          .id("header")

        if !hasAnyResults && viewModel.hasSearched {
          Text(viewModel.emptySearchMessage)
            .font(.callout)
            .foregroundColor(.secondary)
            .padding(.top, 50)
            .focusable()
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
