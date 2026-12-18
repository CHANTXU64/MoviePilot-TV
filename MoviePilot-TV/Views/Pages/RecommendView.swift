import SwiftUI

struct RecommendView: View {
  @EnvironmentObject private var apiService: APIService
  let isSelected: Bool
  @ObservedObject var navigationCoordinator: ImageNavigationCoordinator
  var allowsRequests = true
  var onReturnToRoot: (UUID) -> Void = { _ in }
  /// 空页面「打开设置」：跳到设置里推荐页的「货架与顺序」。
  var onOpenSettings: () -> Void = {}
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      Group {
        if allowsRequests {
          RecommendRootContent(apiService: apiService, isSelected: isSelected, onOpenSettings: onOpenSettings)
        } else {
          AppBackground()
        }
      }
      .navigationDestination(for: ImageNavigationEntry.self) { entry in
        ImageNavigationDestination(entry: entry, allowsRequests: allowsRequests)
      }
    }
    .environment(\.pageImageLifecycle, navigationCoordinator.rootLifecycle)
    .environmentObject(navigationCoordinator)
    .onAppear { updateStackForeground() }
    .onChange(of: isSelected) { _, _ in updateStackForeground() }
    .onChange(of: scenePhase) { _, _ in updateStackForeground() }
    .onChange(of: navigationCoordinator.topEntryID) { previous, current in
      if current == nil, let previous { onReturnToRoot(previous) }
    }
    .task(id: allowsRequests) {
      guard allowsRequests else { return }
      navigationCoordinator.startDeferredMediaLoads()
    }
  }

  private func updateStackForeground() {
    navigationCoordinator.setStackPresentation(isSelected: isSelected, scenePhase: scenePhase)
  }
}

/// 推荐根页独立于详情历史，外部打开也保留列表和滚动状态。
private struct RecommendRootContent: View {
  @ObservedObject private var apiService: APIService
  let isSelected: Bool
  let onOpenSettings: () -> Void
  @StateObject private var viewModel: RecommendViewModel
  @State private var subscriptionHandler: SubscriptionHandler

  init(apiService: APIService, isSelected: Bool, onOpenSettings: @escaping () -> Void) {
    self.apiService = apiService
    self.isSelected = isSelected
    self.onOpenSettings = onOpenSettings
    _viewModel = StateObject(wrappedValue: RecommendViewModel(apiService: apiService))
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: apiService))
  }
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  var body: some View {
    Group {
      if let paginator = viewModel.paginator {
        // 主内容槽（网格布局）
        MediaGridView(
          imageLifecycle: navigationCoordinator.rootLifecycle,
          listIdentity: paginator.listIdentity,
          items: paginator.items,
          isLoading: paginator.isFirstLoading,
          isLoadingMore: paginator.isLoadingMore,
          hasError: paginator.hasError,
          failureReason: paginator.loadFailureReason,
          onRetry: { paginator.startRefresh() },
          onLoadMore: { newId in
            paginator.startLoadMoreOrRetryAfterError(newId)
          },
          header: {
            VStack(spacing: 20) {
              // 分类选择器 - 使用 Picker，带 Icon
              CategoryPickerView(
                categories: viewModel.visibleCategories,
                selectedCategory: $viewModel.selectedCategory
              )
                .onChange(of: viewModel.selectedCategory) { _, _ in
                  viewModel.onCategoryChanged()
                }

              // 货架选择器 - 横向滚动 chips
              ShelfPicker(
                items: viewModel.filteredShelves,
                selection: $viewModel.selectedShelf,
                title: \.title
              )
            }
            // 货架光晕会进入下方海报，页头画在网格上面。
            .zIndex(1)
          },
          contextMenu: { item in
            MediaContextMenuItems(
              item: item,
              subscriptionHandler: subscriptionHandler
            )
          }
        )
      } else if viewModel.filteredShelves.isEmpty {
        VStack(spacing: 32) {
          if !viewModel.visibleCategories.isEmpty {
            CategoryPickerView(
              categories: viewModel.visibleCategories,
              selectedCategory: $viewModel.selectedCategory
            )
            .onChange(of: viewModel.selectedCategory) { _, _ in
              viewModel.onCategoryChanged()
            }
          }
          EmptyDataView(
            title: "没有已启用的推荐货架",
            systemImage: AppSymbol.tabRecommend,
            description: "在 设置 → 推荐页 → 货架与顺序 里开启",
            actionTitle: "打开设置",
            action: onOpenSettings)
        }
      } else {
        // 在 Paginator 初始化完成前显示加载指示器
        FirstLoadIndicator(minHeight: nil, maxHeight: .infinity)
      }
    }
    .onReceive(apiService.navigationResets) { _ in
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler(apiService: apiService)
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
    .onAppear { viewModel.reloadLocalConfig() }
    .task(id: isSelected) {
      viewModel.setPageActive(isSelected)
      guard isSelected else { return }
      await viewModel.refreshSources()
    }
  }
}

// MARK: - 分类选择器（使用 Picker，带 Icon）
struct CategoryPickerView: View {
  let categories: [RecommendCategory]
  @Binding var selectedCategory: RecommendCategory

  var body: some View {
    Picker("分类", selection: $selectedCategory) {
      ForEach(categories) { category in
        Label(category.rawValue, systemImage: category.icon)
          .tag(category)
      }
    }
    .pickerStyle(.segmented)
  }
}
