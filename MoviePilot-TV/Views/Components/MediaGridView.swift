import SwiftUI

@MainActor
final class GridPreloadDebouncer {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private struct TaskKey: Hashable {
    let listIdentity: GridListIdentity
    let itemID: MediaInfo.ID
  }

  private var tasks: [TaskKey: Task<Void, Never>] = [:]

  func schedule(
    for item: MediaInfo,
    listIdentity: GridListIdentity,
    stackID: UUID,
    apiService: APIService,
    delayMs: Int = 300,
    preloadAction: @escaping @MainActor (APIService, MediaInfo, UUID) -> Void = { api, item, stackID in
      api.mediaPreloader.preloadFocusedCandidateIfNeeded(for: item, stackID: stackID)
    }
  ) {
    let key = TaskKey(listIdentity: listIdentity, itemID: item.id)
    tasks[key]?.cancel()

    tasks[key] = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(delayMs))
      guard !Task.isCancelled, let self else { return }

      tasks.removeValue(forKey: key)
      guard apiService.isValid else { return }
      preloadAction(apiService, item, stackID)
    }
  }

  func cancel(itemID: MediaInfo.ID, listIdentity: GridListIdentity) {
    let key = TaskKey(listIdentity: listIdentity, itemID: itemID)
    tasks.removeValue(forKey: key)?.cancel()
  }

  /// 列表更新回调可能晚于新卡片获焦；只清理更旧代际，避免误取消新代际的同 ID 任务。
  func cancelTasks(olderThan currentIdentity: GridListIdentity) {
    let staleKeys = tasks.keys.filter {
      $0.listIdentity != currentIdentity
        && $0.listIdentity.generation <= currentIdentity.generation
    }
    for key in staleKeys {
      tasks.removeValue(forKey: key)?.cancel()
    }
  }

  func cancelAll() {
    tasks.values.forEach { $0.cancel() }
    tasks.removeAll()
  }
}

// MARK: - EquatableView 包装器
// 当父视图 body 重新求值（如 Paginator 状态变化）时，
// `.equatable()` 通过稳定列表位置和图片配置短路，跳过 MediaCard 子树的 body 求值。
// 注意：grid 的 body 不读 @FocusState 的值，避免每次焦点移动触发整个 grid body 重新求值。
// 焦点处理保留在 per-card 的 onFocus 回调中（由 MediaCard 内部的 @FocusState 驱动）。

private struct GridCardView: View, Equatable {
  @EnvironmentObject private var apiService: APIService
  let listIdentity: GridListIdentity
  let item: MediaInfo
  let itemIndex: Int
  let itemCount: Int
  let imageConfigurationIdentity: String
  let loadsImages: Bool
  let onTap: () -> Void
  let onFocus: (Bool) -> Void

  static func == (lhs: GridCardView, rhs: GridCardView) -> Bool {
    lhs.listIdentity == rhs.listIdentity
      && lhs.item.id == rhs.item.id
      && lhs.item.title == rhs.item.title && lhs.item.year == rhs.item.year
      && lhs.item.isCollection == rhs.item.isCollection && lhs.item.vote_average == rhs.item.vote_average
      && lhs.itemIndex == rhs.itemIndex
      && lhs.itemCount == rhs.itemCount
      && lhs.imageConfigurationIdentity == rhs.imageConfigurationIdentity
      && lhs.loadsImages == rhs.loadsImages
  }

  var body: some View {
    MediaCard(
      title: item.title ?? "",
      posterUrl: item.imageURLs(using: apiService).poster,
      posterFallbackUrl: item.imageURLs(using: apiService).posterFallback,
      typeText: item.displayTypeText,
      ratingText: item.vote_average.map { String(format: "%.1f", $0) },
      libraryQuery: MediaStatusQuery(item),
      bottomLeftText: nil,
      bottomLeftSecondaryText: nil,
      source: MediaSource.from(mediaInfo: item),
      loadsImage: loadsImages,
      action: onTap,
      onFocus: onFocus
    )
  }
}

private struct GridCardViewWithMenu<MenuContent: View>: View, Equatable {
  @EnvironmentObject private var apiService: APIService
  let listIdentity: GridListIdentity
  let item: MediaInfo
  let itemIndex: Int
  let itemCount: Int
  let imageConfigurationIdentity: String
  let loadsImages: Bool
  let onTap: () -> Void
  let onFocus: (Bool) -> Void
  let menuBuilder: (MediaInfo) -> MenuContent

  static func == (lhs: GridCardViewWithMenu, rhs: GridCardViewWithMenu) -> Bool {
    lhs.listIdentity == rhs.listIdentity
      && lhs.item.id == rhs.item.id
      && lhs.item.title == rhs.item.title && lhs.item.year == rhs.item.year
      && lhs.item.isCollection == rhs.item.isCollection && lhs.item.vote_average == rhs.item.vote_average
      && lhs.itemIndex == rhs.itemIndex
      && lhs.itemCount == rhs.itemCount
      && lhs.imageConfigurationIdentity == rhs.imageConfigurationIdentity
      && lhs.loadsImages == rhs.loadsImages
  }

  var body: some View {
    MediaCard(
      title: item.title ?? "",
      posterUrl: item.imageURLs(using: apiService).poster,
      posterFallbackUrl: item.imageURLs(using: apiService).posterFallback,
      typeText: item.displayTypeText,
      ratingText: item.vote_average.map { String(format: "%.1f", $0) },
      libraryQuery: MediaStatusQuery(item),
      bottomLeftText: nil,
      bottomLeftSecondaryText: nil,
      source: MediaSource.from(mediaInfo: item),
      loadsImage: loadsImages,
      action: onTap,
      onFocus: onFocus
    )
    .contextMenu {
      menuBuilder(item)
    }
  }
}

// MARK: - PosterGrid

/// 最后一排没排满时，从上一排空位上方往下按，正下方没有卡片，焦点会停住不动。接住后交给最后一张。
/// 单独成一个视图，焦点每移动一次只重新求值这里。
struct GridLastRowRedirector: View {
  @FocusState.Binding var focusedItemID: String?
  /// 已挂载的卡片，顺序同网格。
  let itemIDs: [String]
  let columnCount: Int

  /// 在倒数第二排、正下方没有卡片。
  static func isAboveGap(index: Int, itemCount: Int, columnCount: Int) -> Bool {
    index + columnCount >= itemCount && index / columnCount < (itemCount - 1) / columnCount
  }

  private var isEnabled: Bool {
    guard let focusedItemID, let index = itemIDs.firstIndex(of: focusedItemID) else { return false }
    return Self.isAboveGap(index: index, itemCount: itemIDs.count, columnCount: columnCount)
  }

  var body: some View {
    FocusRedirector(isEnabled: isEnabled) { focusedItemID = itemIDs.last }
  }
}

/// 六列海报墙的骨架：页头、首屏失败与空态、只挂载焦点附近的卡片和图片、触底加载更多。
/// 卡片的样子、按下和聚焦后做什么由使用方给。`card` 最外层要用 `.equatable()`，网格重新求值时才能跳过没变的卡片。
struct PosterGrid<Item: Identifiable, Header: View, Card: View>: View where Item.ID == String {
  @EnvironmentObject private var apiService: APIService
  @ObservedObject var imageLifecycle: PageImageLifecycle
  private var memoryOptimization = MemoryOptimizationSettings()
  let listIdentity: GridListIdentity
  let items: [Item]
  let isLoading: Bool
  let isLoadingMore: Bool
  /// 首屏加载失败：空网格没有卡片可触底，只能给一个可聚焦的恢复入口。
  let hasError: Bool
  let failureReason: String?
  let emptyText: String
  let onRetry: () -> Void
  let onLoadMore: (Item.ID?) -> Void
  let onContinueLoading: (() -> Void)?
  let loadMoreThreshold: Int
  /// 关掉时聚焦卡片不触发预读和加载更多。
  let allowsRequests: Bool
  /// 关掉时只有页头：页头里换成了别的内容（订阅页的日历），下面的海报墙、转圈和空态都不显示。
  let showsItems: Bool
  /// 卡片获焦、失焦都会调用，不管页面是否还在前台。
  let onFocusChange: (Item, GridListIdentity, Bool) -> Void
  /// 页面在前台时卡片获焦。
  let onFocused: (Item, GridListIdentity) -> Void
  let header: Header
  let card: (Item, Int, @escaping (Bool) -> Void) -> Card
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  /// 只用来把焦点交给最后一张；body 不读它的值。
  @FocusState private var focusedItemID: String?
  @StateObject private var domRetention: GridDOMRetentionController
  @StateObject private var imageRetention: GridImageLifecycleController

  init(
    imageLifecycle: PageImageLifecycle,
    listIdentity: GridListIdentity,
    items: [Item],
    isLoading: Bool,
    isLoadingMore: Bool,
    hasError: Bool,
    failureReason: String?,
    emptyText: String = "暂无数据",
    onRetry: @escaping () -> Void,
    onLoadMore: @escaping (Item.ID?) -> Void,
    onContinueLoading: (() -> Void)? = nil,
    loadMoreThreshold: Int = 24,
    allowsRequests: Bool = true,
    showsItems: Bool = true,
    onFocusChange: @escaping (Item, GridListIdentity, Bool) -> Void = { _, _, _ in },
    onFocused: @escaping (Item, GridListIdentity) -> Void = { _, _ in },
    @ViewBuilder header: () -> Header,
    @ViewBuilder card: @escaping (Item, Int, @escaping (Bool) -> Void) -> Card
  ) {
    self.imageLifecycle = imageLifecycle
    self.listIdentity = listIdentity
    self.items = items
    self.isLoading = isLoading
    self.isLoadingMore = isLoadingMore
    self.hasError = hasError
    self.failureReason = failureReason
    self.emptyText = emptyText
    self.onRetry = onRetry
    self.onLoadMore = onLoadMore
    self.onContinueLoading = onContinueLoading
    self.loadMoreThreshold = loadMoreThreshold
    self.allowsRequests = allowsRequests
    self.showsItems = showsItems
    self.onFocusChange = onFocusChange
    self.onFocused = onFocused
    self.header = header()
    self.card = card
    _domRetention = StateObject(
      wrappedValue: GridDOMRetentionController(
        listIdentity: listIdentity,
        itemIDs: items.map(\.id),
        columnCount: MediaCard.defaultGridColumns.count
      )
    )
    _imageRetention = StateObject(
      wrappedValue: GridImageLifecycleController(
        listIdentity: listIdentity,
        itemIDs: items.map(\.id),
        columnCount: MediaCard.defaultGridColumns.count,
        imageLifecycle: imageLifecycle
      )
    )
  }

  /// 页头与网格之间 `VStack` 已有 20pt，这里补足到海报聚焦后需要的距离。
  private static var gridTopInset: CGFloat {
    PosterCardFocus.extraTopClearance(forImageSize: MediaCard.defaultPosterSize, existingInset: 20)
  }

  private func continuationFooter(_ load: @escaping () -> Void) -> some View {
    VStack(spacing: 12) {
      if hasError && !isLoadingMore {
        Text(failureReason ?? "加载更多内容失败，请重试。")
          .font(.body)
          .foregroundStyle(.secondary)
      }
      Button {
        guard !isLoadingMore else { return }
        if hasError { onRetry() } else { load() }
      } label: {
        HStack(spacing: 12) {
          if isLoadingMore { ProgressView().controlSize(.small) }
          Text(isLoadingMore ? "正在加载" : hasError ? "重试" : "继续加载")
        }
      }
    }
    .frame(maxWidth: .infinity, minHeight: 120)
    .padding(.bottom, 20)
    .focusSection()
  }

  var body: some View {
    let currentItemIDs = items.map(\.id)
    let retainedItemCount = domRetention.retainedItemCount(
      for: items.count,
      listIdentity: listIdentity
    )

    ScrollView {
      VStack(spacing: 20) {
        header

        if isLoading || !showsItems {
          // 整页加载的转圈由 ScrollView 外层的 pageLoadingOverlay 居中显示。
          EmptyView()
        } else if items.isEmpty {
          if let onContinueLoading {
            continuationFooter(onContinueLoading)
          } else if hasError {
            // 首屏加载失败没有卡片可触底，「加载更多」那条自动重试路径到不了这里。
            VStack(spacing: 12) {
              Text(failureReason ?? "加载失败")
                .font(.body)
                .foregroundStyle(.secondary)
              Button("重试", action: onRetry)
            }
            .frame(maxWidth: .infinity, minHeight: 120)
            .padding(.top, 25)
            // 整块撑满宽度当焦点区域：从上下哪一列按过来都能进到「重试」。
            .focusSection()
          } else {
            HStack {
              Spacer()
              Text(emptyText)
                .foregroundColor(.secondary)
                .padding()
                .focusable()
              Spacer()
            }
          }
        } else {

          LazyVGrid(columns: MediaCard.defaultGridColumns, spacing: 40) {
            ForEach(Array(items.prefix(retainedItemCount).enumerated()), id: \.element.id) {
              entry in
              let index = entry.offset
              let item = entry.element
              card(item, index) { isFocused in
                handleFocus(
                  listIdentity: listIdentity,
                  itemIDs: currentItemIDs,
                  item: item,
                  index: index,
                  itemCount: items.count,
                  isFocused: isFocused
                )
              }
              .focused($focusedItemID, equals: item.id)
              .environment(
                \.gridImageDemandContext,
                GridImageDemandContext(
                  controller: imageRetention,
                  listIdentity: listIdentity,
                  itemIDs: currentItemIDs,
                  itemID: item.id,
                  itemIndex: index
                )
              )
            }
          }
          // `focusSection`：只有几个结果时，从页头右侧的控件往下按也能进到海报，不必正好在海报正上方。
          .id(listIdentity.id)
          .focusSection()
          .padding(.horizontal, -12)
          // 页头画在网格上面；第一排聚焦长高后不能钻到页头下面。
          .padding(.top, Self.gridTopInset)
          .padding(.bottom, 20)

          if let onContinueLoading, retainedItemCount == items.count {
            continuationFooter(onContinueLoading)
          } else {
            GridLastRowRedirector(
              focusedItemID: $focusedItemID,
              itemIDs: Array(currentItemIDs.prefix(retainedItemCount)),
              columnCount: MediaCard.defaultGridColumns.count
            )
          }

          // 加载更多指示器
          if isLoadingMore && onContinueLoading == nil && retainedItemCount == items.count {
            ListLoadingFooter()
          }
        }
      }
    }
    .pageLoadingOverlay(isLoading && showsItems)
    .focusSection()
    .onScrollGeometryChange(
      for: CGFloat.self,
      of: { geometry in
        geometry.contentOffset.y + geometry.contentInsets.top
      },
      action: { _, adjustedOffsetY in
        domRetention.scrollPositionChanged(adjustedOffsetY: adjustedOffsetY)
      }
    )
    .onScrollPhaseChange { _, newPhase in
      domRetention.scrollPhaseChanged(newPhase)
    }
    .onChange(of: memoryOptimization.isEnabled(using: apiService), initial: true) { _, enabled in
      imageRetention.setUsesFocusWindow(enabled)
    }
    .onAppear {
      domRetention.reconcile(listIdentity: listIdentity, itemIDs: items.map(\.id))
      imageRetention.reconcile(listIdentity: listIdentity, itemIDs: items.map(\.id))
      domRetention.setViewActive(true)
      domRetention.setStackInteractive(navigationCoordinator.isStackInteractive)
    }
    .onChange(of: currentItemIDs) { _, newItemIDs in
      domRetention.reconcile(listIdentity: listIdentity, itemIDs: newItemIDs)
      imageRetention.reconcile(listIdentity: listIdentity, itemIDs: newItemIDs)
    }
    .onChange(of: listIdentity) { _, newIdentity in
      let itemIDs = items.map(\.id)
      domRetention.reconcile(listIdentity: newIdentity, itemIDs: itemIDs)
      imageRetention.reconcile(listIdentity: newIdentity, itemIDs: itemIDs)
    }
    .onChange(of: navigationCoordinator.isStackInteractive) { _, isInteractive in
      domRetention.setStackInteractive(isInteractive)
    }
    .onDisappear {
      domRetention.setViewActive(false)
    }
  }

  /// 集中处理焦点变化逻辑（由 per-card @FocusState 驱动，不触发 grid body 重新求值）
  private func handleFocus(
    listIdentity eventIdentity: GridListIdentity,
    itemIDs eventItemIDs: [Item.ID],
    item: Item,
    index: Int,
    itemCount: Int,
    isFocused: Bool
  ) {
    onFocusChange(item, eventIdentity, isFocused)

    // 新列表卡片可能早于 View.onChange 获焦；先同步接管新代际，旧代际会被控制器拒绝。
    imageRetention.reconcileEventSnapshot(
      listIdentity: eventIdentity,
      itemIDs: eventItemIDs
    )
    domRetention.reconcileEventSnapshot(
      listIdentity: eventIdentity,
      itemIDs: eventItemIDs
    )
    // 图片控制器同时验证页面是否可见/可交互；先过这道门，避免隐藏页面的迟到焦点扩张 DOM。
    guard
      imageRetention.cardFocusChanged(
        listIdentity: eventIdentity,
        itemID: item.id,
        itemIndex: index,
        isFocused: isFocused
      )
    else {
      return
    }
    guard
      domRetention.cardFocusChanged(
        listIdentity: eventIdentity,
        itemID: item.id,
        itemIndex: index,
        isFocused: isFocused
      )
    else {
      return
    }

    guard isFocused, allowsRequests else {
      return
    }

    onFocused(item, eventIdentity)

    if index >= itemCount - loadMoreThreshold {
      onLoadMore(item.id)
    }
  }
}

// MARK: - MediaGridView

/// 通用媒体网格视图组件
/// 用于展示媒体海报卡片的网格布局，支持分页加载
struct MediaGridView<Header: View, ContextMenu: View>: View {
  @EnvironmentObject private var apiService: APIService
  let imageLifecycle: PageImageLifecycle
  let listIdentity: GridListIdentity
  let items: [MediaInfo]
  let isLoading: Bool
  let isLoadingMore: Bool
  /// 首屏加载失败：空网格没有卡片可触底，只能给一个可聚焦的恢复入口。
  let hasError: Bool
  let failureReason: String?
  let onRetry: () -> Void
  let onLoadMore: (MediaInfo.ID?) -> Void
  let header: Header
  let contextMenu: ((MediaInfo) -> ContextMenu)?
  let onShareTapped: ((SubscribeShare) -> Void)?
  let loadMoreThreshold: Int
  let loadsImages: Bool
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler

  /// 预加载防抖器：引用类型，内部状态变化不会触发 View 刷新
  @State private var preloadDebouncer = GridPreloadDebouncer()

  init(
    imageLifecycle: PageImageLifecycle,
    listIdentity: GridListIdentity,
    items: [MediaInfo],
    isLoading: Bool,
    isLoadingMore: Bool,
    hasError: Bool = false,
    failureReason: String? = nil,
    onRetry: @escaping () -> Void = {},
    onLoadMore: @escaping (MediaInfo.ID?) -> Void,
    loadMoreThreshold: Int = 24,
    loadsImages: Bool = true,
    @ViewBuilder header: () -> Header,
    @ViewBuilder contextMenu: @escaping (MediaInfo) -> ContextMenu,
    onShareTapped: ((SubscribeShare) -> Void)? = nil
  ) {
    self.imageLifecycle = imageLifecycle
    self.listIdentity = listIdentity
    self.items = items
    self.isLoading = isLoading
    self.isLoadingMore = isLoadingMore
    self.hasError = hasError
    self.failureReason = failureReason
    self.onRetry = onRetry
    self.onLoadMore = onLoadMore
    self.loadMoreThreshold = loadMoreThreshold
    self.loadsImages = loadsImages
    self.header = header()
    self.contextMenu = contextMenu
    self.onShareTapped = onShareTapped
  }

  // 无上下文菜单的初始化方法
  init(
    imageLifecycle: PageImageLifecycle,
    listIdentity: GridListIdentity,
    items: [MediaInfo],
    isLoading: Bool,
    isLoadingMore: Bool,
    hasError: Bool = false,
    failureReason: String? = nil,
    onRetry: @escaping () -> Void = {},
    onLoadMore: @escaping (MediaInfo.ID?) -> Void,
    loadMoreThreshold: Int = 24,
    loadsImages: Bool = true,
    @ViewBuilder header: () -> Header,
    onShareTapped: ((SubscribeShare) -> Void)? = nil
  ) where ContextMenu == EmptyView {
    self.imageLifecycle = imageLifecycle
    self.listIdentity = listIdentity
    self.items = items
    self.isLoading = isLoading
    self.isLoadingMore = isLoadingMore
    self.hasError = hasError
    self.failureReason = failureReason
    self.onRetry = onRetry
    self.onLoadMore = onLoadMore
    self.loadMoreThreshold = loadMoreThreshold
    self.loadsImages = loadsImages
    self.header = header()
    self.contextMenu = nil
    self.onShareTapped = onShareTapped
  }

  var body: some View {
    PosterGrid(
      imageLifecycle: imageLifecycle,
      listIdentity: listIdentity,
      items: items,
      isLoading: isLoading,
      isLoadingMore: isLoadingMore,
      hasError: hasError,
      failureReason: failureReason,
      onRetry: onRetry,
      onLoadMore: onLoadMore,
      loadMoreThreshold: loadMoreThreshold,
      allowsRequests: loadsImages,
      onFocusChange: { item, identity, isFocused in
        preloadDebouncer.cancelTasks(olderThan: identity)
        if !isFocused {
          preloadDebouncer.cancel(itemID: item.id, listIdentity: identity)
        }
      },
      onFocused: preloadDetail,
      header: { header },
      card: { item, index, onFocus in
        if let contextMenu = contextMenu {
          GridCardViewWithMenu(
            listIdentity: listIdentity,
            item: item,
            itemIndex: index,
            itemCount: items.count,
            imageConfigurationIdentity: apiService.imageConfigurationIdentity,
            loadsImages: loadsImages,
            onTap: { handleItemTap(item) },
            onFocus: onFocus,
            menuBuilder: contextMenu
          )
          .equatable()
        } else {
          GridCardView(
            listIdentity: listIdentity,
            item: item,
            itemIndex: index,
            itemCount: items.count,
            imageConfigurationIdentity: apiService.imageConfigurationIdentity,
            loadsImages: loadsImages,
            onTap: { handleItemTap(item) },
            onFocus: onFocus
          )
          .equatable()
        }
      }
    )
    .onChange(of: listIdentity) { _, newIdentity in
      preloadDebouncer.cancelTasks(olderThan: newIdentity)
    }
    .onDisappear {
      preloadDebouncer.cancelAll()
    }
  }

  /// 集中处理卡片点击逻辑
  private func handleItemTap(_ item: MediaInfo) {
    if let share = item.subscribeShare {
      onShareTapped?(share)
    } else {
      preloadDebouncer.cancel(itemID: item.id, listIdentity: listIdentity)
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

  /// 聚焦停留后预载这张卡的详情。
  private func preloadDetail(_ item: MediaInfo, listIdentity eventIdentity: GridListIdentity) {
    apiService.mediaPreloader.focusDidMove(to: item.id, stackID: navigationCoordinator.id)
    preloadDebouncer.cancel(itemID: item.id, listIdentity: eventIdentity)
    if item.shouldPreloadDetail {
      preloadDebouncer.schedule(
        for: item,
        listIdentity: eventIdentity,
        stackID: navigationCoordinator.id,
        apiService: apiService
      )
    }
  }
}

extension MediaGridView where Header == EmptyView {
  init(
    imageLifecycle: PageImageLifecycle,
    listIdentity: GridListIdentity,
    items: [MediaInfo],
    isLoading: Bool,
    isLoadingMore: Bool,
    hasError: Bool = false,
    failureReason: String? = nil,
    onRetry: @escaping () -> Void = {},
    onLoadMore: @escaping (MediaInfo.ID?) -> Void,
    loadMoreThreshold: Int = 24,
    loadsImages: Bool = true,
    @ViewBuilder contextMenu: @escaping (MediaInfo) -> ContextMenu,
    onShareTapped: ((SubscribeShare) -> Void)? = nil
  ) {
    self.init(
      imageLifecycle: imageLifecycle,
      listIdentity: listIdentity,
      items: items,
      isLoading: isLoading,
      isLoadingMore: isLoadingMore,
      hasError: hasError,
      failureReason: failureReason,
      onRetry: onRetry,
      onLoadMore: onLoadMore,
      loadMoreThreshold: loadMoreThreshold,
      loadsImages: loadsImages,
      header: { EmptyView() },
      contextMenu: contextMenu,
      onShareTapped: onShareTapped
    )
  }
}

extension MediaGridView where Header == EmptyView, ContextMenu == EmptyView {
  init(
    imageLifecycle: PageImageLifecycle,
    listIdentity: GridListIdentity,
    items: [MediaInfo],
    isLoading: Bool,
    isLoadingMore: Bool,
    hasError: Bool = false,
    failureReason: String? = nil,
    onRetry: @escaping () -> Void = {},
    onLoadMore: @escaping (MediaInfo.ID?) -> Void,
    loadMoreThreshold: Int = 24,
    loadsImages: Bool = true,
    onShareTapped: ((SubscribeShare) -> Void)? = nil
  ) {
    self.init(
      imageLifecycle: imageLifecycle,
      listIdentity: listIdentity,
      items: items,
      isLoading: isLoading,
      isLoadingMore: isLoadingMore,
      hasError: hasError,
      failureReason: failureReason,
      onRetry: onRetry,
      onLoadMore: onLoadMore,
      loadMoreThreshold: loadMoreThreshold,
      loadsImages: loadsImages,
      header: { EmptyView() },
      onShareTapped: onShareTapped
    )
  }
}
