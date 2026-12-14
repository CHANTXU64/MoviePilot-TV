import SwiftUI

struct ContentView: View {
  /// 测试可注入真实根 ViewModel；App 入口不传，由 `RealAppContentView` 自己创建。
  private let injectedViewModel: ContentViewModel?

  init() {
    injectedViewModel = nil
  }

  init(viewModel: ContentViewModel) {
    injectedViewModel = viewModel
  }

  var body: some View {
    #if DEBUG
    // UI 预览分支先于真实根状态创建，预览目录不会读写用户的登录态、Top Shelf 或缓存。
    if UIPreviewMode.isEnabled() {
      PreviewCatalogView(initialSceneID: UIPreviewMode.sceneID())
    } else {
      realContent
    }
    #else
    realContent
    #endif
  }

  @ViewBuilder
  private var realContent: some View {
    if let injectedViewModel {
      RealAppContentView(viewModel: injectedViewModel)
    } else {
      RealAppContentView()
    }
  }
}

/// 真实 App 根视图。Debug 的 UI 预览目录也需要复用同一套真实 Tab/启动逻辑，
/// 因此从 `ContentView` 中拆出，避免预览另写一份根容器导致与线上结构漂移。
struct RealAppContentView: View {
  @StateObject private var viewModel: ContentViewModel
  private var memoryOptimization = MemoryOptimizationSettings()
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var topShelfNavigationRouter: TopShelfNavigationRouter
  @EnvironmentObject private var topShelfManager: TopShelfManager
  @EnvironmentObject private var notificationManager: NotificationManager

  init(viewModel: @autoclosure @escaping () -> ContentViewModel = ContentViewModel()) {
    _viewModel = StateObject(wrappedValue: viewModel())
  }

  var body: some View {
    let presentedBackendWarning = viewModel.backendVersionWarningPresentation
    return ZStack {
      if viewModel.canPresentContent {
        MainContentView(viewModel: viewModel)
          .id(viewModel.sessionUIIdentity)
      } else if viewModel.isPreparingStartupSession {
        ProgressView("正在准备会话…")
      } else {
        LoginView()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(AppBackground())
    .environment(\.topShelfPresentation, TopShelfOpeningContext(
      routeID: viewModel.topShelfRoute?.id,
      blocksInteraction: viewModel.isOpeningTopShelf,
      didPresent: { viewModel.finishTopShelfOpening(id: $0) }
    ))
    .task {
      updateTopShelfPriority()
      #if DEBUG
      // UI 预览目录不应改写用户桌面 Top Shelf 的共享数据。
      if !UIPreviewMode.isEnabled() {
        topShelfManager.start()
      }
      #else
      topShelfManager.start()
      #endif
      await viewModel.prepareStartupIfNeeded()
    }
    .task(id: scenePhase == .active) {
      guard scenePhase == .active else { return }
      await KingfisherCachePolicy.runDiskCacheMaintenance()
    }
    .onChange(of: memoryOptimization.isEnabled, initial: true) { _, enabled in
      KingfisherCachePolicy.apply(memoryOptimizationEnabled: enabled)
      DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop = enabled
    }
    .onOpenURL { url in
      // 深链常在 App 尚未激活时到达；立即交接，让 TabView 首次挂载即停在目标 Tab，避免弹回媒体库。
      viewModel.handleTopShelfURL(url, router: topShelfNavigationRouter)
      updateTopShelfPriority()
    }
    .onChange(of: viewModel.staleTopShelfSignal) { _, signal in
      // 只有"卡片过期/跨账号"才重建货架：权限不足（tabUnavailable）重建也没用，
      // 反复作废一版有效货架反而会让首页卡片空掉。
      guard let signal, case .stale(let reason) = signal.opening,
        reason == .staleSession || reason == .foreignAccount
      else { return }
      // 主屏设为不显示或当前账号无权显示时只撤下旧卡片，不说"正在更新"。
      if topShelfManager.reloadShelfAfterStaleLink() {
        notificationManager.show(message: "主屏推荐已过期，正在更新", type: .warning)
      }
    }
    .onChange(of: viewModel.isPreparingStartupSession) { _, newValue in
      if !newValue {
        // 启动准备期间只能 preview/wait；准备结束后补一次交接，避免先露出首页。
        viewModel.advanceTopShelfHandoff()
      }
      updateTopShelfPriority()
    }
    .onChange(of: viewModel.isOpeningTopShelf) { _, _ in updateTopShelfPriority() }
    .onChange(of: scenePhase, initial: true) { _, phase in
      viewModel.scenePhaseDidChange(phase)
      updateTopShelfPriority()
    }
    .background(PresentationReadyAction(
      isEnabled: scenePhase == .active && (
        viewModel.needsTopShelfResumePolling || viewModel.pendingBackendVersionWarning != nil
      ),
      cancelsEditing: true,
      // 轮询可能早于 SwiftUI 重算 `isEnabled`，所以取消编辑也要看当前登记：
      // 订阅/Fork 弹窗开着时键盘属于用户，不能被逐帧收掉。
      canCancelEditing: { !CostlyModalPresentation.isPresenting },
      // 贵弹窗一经登记就放弃挂起的入口：这一步在"等转场结束"之前，取消不用等弹窗关闭。
      preflight: { !viewModel.abandonTopShelfHandoffForCostlyModal() },
      action: {
        if viewModel.needsTopShelfResume {
          // 弹窗关闭/转场结束：把挂起的入口交给同一个推进口。
          viewModel.advanceTopShelfHandoff()
          updateTopShelfPriority()
        } else {
          viewModel.presentPendingBackendVersionWarning()
        }
      }
    ))
    .alert(
      presentedBackendWarning?.warning.title ?? "版本提示",
      isPresented: Binding(
        get: { viewModel.backendVersionWarning != nil },
        set: {
          if !$0, let presentation = presentedBackendWarning {
            viewModel.acknowledgeBackendVersionWarning(presentation)
          }
        }),
      presenting: presentedBackendWarning
    ) { presentation in
      Button("继续使用", role: .cancel) {
        viewModel.acknowledgeBackendVersionWarning(presentation)
      }
    } message: { presentation in
      Text(presentation.warning.message)
    }
    .alert(
      viewModel.accountPermissionWarning?.title ?? "权限提示",
      isPresented: Binding(
        get: { viewModel.accountPermissionWarning != nil },
        set: { if !$0, viewModel.accountPermissionWarning != nil { viewModel.accountPermissionWarning = nil } }),
      presenting: viewModel.accountPermissionWarning
    ) { _ in
      Button("继续使用", role: .cancel) { viewModel.accountPermissionWarning = nil }
    } message: { warning in
      Text(warning.message)
    }
    .withNotification()
  }

  private func updateTopShelfPriority() {
    topShelfManager.setSynchronizationDeferred(
      scenePhase != .active || viewModel.isPreparingStartupSession || viewModel.isOpeningTopShelf
    )
  }
}

struct MainContentView: View {
  @ObservedObject var viewModel: ContentViewModel
  private var initialTopShelfRoute: PendingTopShelfRoute? { viewModel.topShelfRoute }
  @State private var mediaActionHandler = MediaActionHandler()
  @State private var checkTask: Task<Void, Never>?
  @Environment(\.scenePhase) private var scenePhase

  private var selectedTab: ContentViewModel.Tab { viewModel.selectedTab }
  private var allowsRequests: Bool { !viewModel.isPreparingStartupSession }

  var body: some View {
    TabView(selection: $viewModel.selectedTab) {
      Tab("媒体库", systemImage: AppSymbol.tabHome, value: ContentViewModel.Tab.home) {
        if allowsRequests { HomeView(isSelected: selectedTab == .home) }
      }

      if viewModel.visibleTabs.contains(.subscriptions) {
        Tab("订阅", systemImage: AppSymbol.tabSubscriptions, value: ContentViewModel.Tab.subscriptions) {
          if allowsRequests { SubscriptionsView(isSelected: selectedTab == .subscriptions) }
        }
      }

      if viewModel.visibleTabs.contains(.recommend) {
        Tab("推荐", systemImage: AppSymbol.tabRecommend, value: ContentViewModel.Tab.recommend) {
          RecommendView(
            isSelected: selectedTab == .recommend,
            navigationCoordinator: viewModel.recommendNavigation,
            allowsRequests: allowsRequests,
            onReturnToRoot: { viewModel.endTopShelfPresentation(id: $0) },
            onOpenSettings: { viewModel.openSettings(.recommendation) }
          )
        }
      }
      if viewModel.visibleTabs.contains(.explore) {
        Tab("探索", systemImage: AppSymbol.tabExplore, value: ContentViewModel.Tab.explore) {
          ExploreView(
            isSelected: selectedTab == .explore,
            navigationCoordinator: viewModel.exploreNavigation,
            allowsRequests: allowsRequests,
            onReturnToRoot: { viewModel.endTopShelfPresentation(id: $0) },
            onOpenSettings: { viewModel.openSettings(.exploreContent) })
        }
      }
      if viewModel.visibleTabs.contains(.search) {
        Tab("搜索", systemImage: AppSymbol.search, value: ContentViewModel.Tab.search) {
          if allowsRequests { SearchView(isSelected: selectedTab == .search) }
        }
      }
      if viewModel.visibleTabs.contains(.status) {
        Tab("状态", systemImage: AppSymbol.tabStatus, value: ContentViewModel.Tab.status) {
          if allowsRequests { StatusView(isSelected: selectedTab == .status) }
        }
      }
      Tab("设置", systemImage: AppSymbol.tabSettings, value: ContentViewModel.Tab.system) {
        if allowsRequests {
          SystemView(isSelected: selectedTab == .system, pendingPage: $viewModel.pendingSettingsPage)
        }
      }
    }
    .foregroundColor(.primary)
    .onChange(of: initialTopShelfRoute?.id) { _, id in
      if id != nil {
        mediaActionHandler.cancelPresentation()
        mediaActionHandler = MediaActionHandler()
      }
    }
    .onChange(of: selectedTab) { _, tab in
      viewModel.topShelfTabSelectionDidChange(to: tab)
      checkTask?.cancel()
      checkTask = Task {
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled, allowsRequests else { return }
        APIService.shared.validateTokenSilently()
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active, allowsRequests { APIService.shared.validateTokenSilently() }
    }
    .onDisappear { checkTask?.cancel() }
    .mediaActionAlerts()
    .playbackPresentation(APIService.shared.sessionScope.playbackCoordinator)
    .environmentObject(mediaActionHandler)
  }

}
