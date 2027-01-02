import SwiftUI

struct ContentView: View {
  @StateObject private var viewModel: ContentViewModel
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var topShelfNavigationRouter: TopShelfNavigationRouter
  @EnvironmentObject private var topShelfManager: TopShelfManager
  @EnvironmentObject private var notificationManager: NotificationManager
  @Environment(\.accountBook) private var accountBook
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  @State private var spinnerSpots = AccountSpinnerSpots()

  init(viewModel: @autoclosure @escaping () -> ContentViewModel) {
    _viewModel = StateObject(wrappedValue: viewModel())
  }

  var body: some View {
    ZStack {
      if let accountBook, accountBook.awaitsLaunchSelection {
        AccountPickerView(book: accountBook)
      } else if viewModel.canPresentContent {
        let client = viewModel.sessionManager.current
        MainContentView(viewModel: viewModel, apiService: client, voiceOverEnabled: voiceOverEnabled)
          .environmentObject(client)
          .environmentObject(notificationManager.sender(for: client))
          .id(viewModel.sessionInstanceID)
      } else if viewModel.isAwaitingRoot {
        StartupWaitView()
      } else if let accountBook, !accountBook.accounts.isEmpty {
        // 退出登录、移除当前账号或需要重新登录时，先回到这台 Apple TV 上的账号列表。
        AccountPickerView(book: accountBook)
      } else {
        LoginView(manager: viewModel.sessionManager)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(AppBackground())
    .background { ScreenHold(viewModel: viewModel, spinnerSpots: spinnerSpots) }
    .environment(\.accountSpinnerSpots, spinnerSpots)
    .environment(\.focusEmphasisEnabled, viewModel.focusEmphasisEnabled)
    .environment(\.topShelfPresentation, TopShelfOpeningContext(
      routeID: viewModel.topShelfRoute?.id,
      blocksInteraction: viewModel.isOpeningTopShelf,
      didPresent: { viewModel.finishTopShelfOpening(id: $0) }
    ))
    .task(id: viewModel.startupRequest) {
      updateTopShelfPriority()
      if accountBook?.awaitsLaunchSelection != true { topShelfManager.start() }
      await viewModel.prepareStartupIfNeeded()
    }
    .onChange(of: accountBook?.awaitsLaunchSelection) { _, waiting in
      if waiting == false {
        updateTopShelfPriority()
        topShelfManager.start()
      }
    }
    .task(id: scenePhase == .active) {
      guard scenePhase == .active else { return }
      await KingfisherCachePolicy.runDiskCacheMaintenance()
    }
    .background {
      SessionMemoryPolicy(apiService: viewModel.sessionManager.current)
        .id(viewModel.sessionInstanceID)
    }
    .onOpenURL { url in
      // 深链常在 App 尚未激活时到达；立即交接，让 TabView 首次挂载即停在目标 Tab，避免弹回媒体库。
      viewModel.handleTopShelfURL(url, router: topShelfNavigationRouter)
      updateTopShelfPriority()
    }
    .onChange(of: viewModel.topShelfRejection) { _, signal in
      switch signal?.rejection {
      case .detailAccessDenied:
        // 系统可能仍展示撤权前的卡片，再次通知它撤下。
        topShelfManager.reloadShelfAfterDeniedLink()
        notificationManager.showDetailAccessDenied()
      case .accountUnavailable:
        notificationManager.show(message: "暂时读不到账号信息，请检查 MoviePilot 连接后重试", type: .warning)
      case .timedOut:
        notificationManager.show(message: "暂时无法打开，请重新选择主屏卡片", type: .warning)
      case .costlyModal, nil: break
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
    .modifier(SessionAlerts(viewModel: viewModel))
    .fullScreenCover(item: $viewModel.accountForm) { request in
      if let accountBook {
        AccountSignInView(
          book: accountBook,
          mode: request.mode,
          onCancel: { viewModel.accountForm = nil },
          onFinish: { viewModel.accountForm = nil }
        )
        .background(AppBackground())
      }
    }
    .withNotification()
  }

  private func updateTopShelfPriority() {
    topShelfManager.setSynchronizationDeferred(
      scenePhase != .active || viewModel.isPreparingStartupSession || viewModel.isOpeningTopShelf
    )
  }
}

/// 核对账号期间的底层画面。打开 App 直接恢复账号时看得到它，平时很快就过去，等得久了才显示转圈。
private struct StartupWaitView: View {
  @State private var isSlow = false

  var body: some View {
    ProgressView()
      .accessibilityLabel("正在核对账号")
      .opacity(isSlow ? 1 : 0)
      .task {
        try? await Task.sleep(for: .seconds(1))
        if !Task.isCancelled { isSlow = true }
      }
  }
}

/// 登录成功可能同时产生保存、权限和版本提示。根视图一次只交给系统一个弹窗，
/// 等前一个弹窗或其他页面的模态真正关闭后，再呈现仍属于当前会话的提示。
struct SessionAlerts: ViewModifier {
  @ObservedObject private var viewModel: ContentViewModel
  @ObservedObject private var manager: SessionManager
  @Environment(\.scenePhase) private var scenePhase
  @State private var presented: Prompt?

  init(viewModel: ContentViewModel) {
    self.viewModel = viewModel
    manager = viewModel.sessionManager
  }

  private enum Prompt: Equatable {
    case consent(PlaintextConsentRequest)
    case permission(AccountPermissionWarning)
    case version(BackendVersionWarningPresentation)
    case update(CompatibilityUpdateNotice)
    case trialTrackingStopped
    case serverBinding

    var title: String {
      switch self {
      case .consent: "允许明文保存登录信息吗？"
      case .permission(let warning): warning.title
      case .version(let presentation): presentation.warning.title
      case .update(let notice): notice.title
      case .trialTrackingStopped: "已停止跟踪试看进度"
      case .serverBinding: "还没绑定媒体服务器账号"
      }
    }

    var message: String {
      switch self {
      case .consent:
        return "钥匙串不可用。当前账号的密码和登录令牌将以明文保存在这台 Apple TV 上，有泄露风险。若不保存，下次需重新登录。"
      case .permission(let warning): return warning.message
      case .version(let presentation): return presentation.warning.message
      case .update(let notice): return notice.message
      case .trialTrackingStopped: return "管理员账号不可用，已停止跟踪本次试看进度。已提交的下载不受影响。"
      case .serverBinding:
        return "可以正常播放，但观看进度可能和家人混在一起。想分开记录，请在 MoviePilot 网页打开「个人信息」，在「账号绑定」下点「绑定媒体服务器账号」。"
      }
    }
  }

  private var prompts: [Prompt] {
    // 主屏入口等待根弹窗关闭才能入栈。只收起弹窗，登录信息的保存决定仍留在管理器中。
    guard viewModel.firstUseGuide == nil, !viewModel.isOpeningTopShelf, !manager.awaitsLaunchSelection,
      !manager.manualSwitch else { return [] }
    // 先完成启动核对，避免对已经失效的登录询问保存决定。
    let consent = viewModel.isPreparingStartupSession ? nil : manager.pendingPlaintextConsent
    return [
      consent.map(Prompt.consent),
      viewModel.offersFirstUseGuide ? nil : viewModel.accountPermissionWarning.map(Prompt.permission),
      viewModel.backendVersionWarningPresentation.map(Prompt.version),
      viewModel.trialTrackingStopped ? Prompt.trialTrackingStopped : nil,
      viewModel.remindsServerBinding && !viewModel.offersFirstUseGuide ? Prompt.serverBinding : nil,
      viewModel.compatibilityUpdateNotice.map(Prompt.update),
    ].compactMap { $0 }
  }

  private struct UpdateCheck: Equatable {
    let connection: CompatibilityUpdateNotice.Connection
    // 长时间留在前台时，切换任意标签都能重查。服务层合并在途请求并限制检查频率。
    let tab: ContentViewModel.Tab
  }

  private var updateCheck: UpdateCheck? {
    guard scenePhase == .active, !manager.awaitsLaunchSelection, !manager.manualSwitch,
      let connection = viewModel.compatibilityConnection else { return nil }
    return UpdateCheck(connection: connection, tab: viewModel.selectedTab)
  }

  func body(content: Content) -> some View {
    let check = updateCheck
    return content
      .task(id: check) {
        if let check { await viewModel.checkCompatibilityUpdate(for: check.connection) }
      }
      .background(PresentationReadyAction(
        isEnabled: scenePhase == .active && presented == nil && viewModel.firstUseGuide == nil
          && (!prompts.isEmpty || viewModel.offersFirstUseGuide),
        action: {
          if let prompt = prompts.first { presented = prompt }
          else if viewModel.pendingBackendVersionWarning == nil { viewModel.openGuide(automatic: true) }
        }
      ))
      .sheet(item: $viewModel.firstUseGuide) { guide in
        FirstUseGuideSheet(guide: guide, root: viewModel)
      }
      .onChange(of: prompts) { _, current in
        if let presented, !current.contains(presented) { self.presented = nil }
      }
      .alert(
        presented?.title ?? "",
        isPresented: Binding(get: { presented != nil }, set: { if !$0 { presented = nil } }),
        presenting: presented
      ) { prompt in
        switch prompt {
        case .consent(let request):
          Button("不保存", role: .cancel) { manager.respondToPlaintextConsent(request, allow: false) }
          Button("明文保存", role: .destructive) { manager.respondToPlaintextConsent(request, allow: true) }
        case .permission(let warning):
          Button("继续使用", role: .cancel) { viewModel.acknowledgeAccountPermissionWarning(warning) }
        case .version(let presentation):
          Button("继续使用", role: .cancel) { viewModel.acknowledgeBackendVersionWarning(presentation) }
        case .update(let notice):
          Button("知道了", role: .cancel) { viewModel.acknowledgeCompatibilityUpdate(notice) }
        case .trialTrackingStopped:
          Button("知道了", role: .cancel) { viewModel.trialTrackingStopped = false }
        case .serverBinding:
          Button("知道了", role: .cancel) { viewModel.remindsServerBinding = false }
        }
      } message: { prompt in
        Text(prompt.message)
      }
  }
}

struct MainContentView: View {
  private let apiService: APIService
  private let voiceOverEnabled: Bool
  @ObservedObject var viewModel: ContentViewModel
  private var initialTopShelfRoute: PendingTopShelfRoute? { viewModel.topShelfRoute }
  @State private var mediaActionHandler: MediaActionHandler

  init(viewModel: ContentViewModel, apiService: APIService, voiceOverEnabled: Bool) {
    self.viewModel = viewModel
    self.apiService = apiService
    self.voiceOverEnabled = voiceOverEnabled
    _mediaActionHandler = State(initialValue: MediaActionHandler(apiService: apiService))
  }

  @State private var checkTask: Task<Void, Never>?
  @Environment(\.scenePhase) private var scenePhase

  private var selectedTab: ContentViewModel.Tab { viewModel.selectedTab }
  private var allowsRequests: Bool {
    !viewModel.isPreparingStartupSession && !viewModel.defersHomeForFirstUseGuide
  }

  /// tvOS 的原生标签栏从标题读取按钮名称，VoiceOver 开启时提供完整标题。
  @ViewBuilder
  private func iconTabLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
    if voiceOverEnabled {
      Label(title, systemImage: systemImage)
    } else {
      Image(systemName: systemImage)
    }
  }

  var body: some View {
    TabView(selection: $viewModel.selectedTab) {
      if viewModel.visibleTabs.contains(.search) {
        Tab(value: ContentViewModel.Tab.search) {
          if allowsRequests { SearchView(apiService: apiService, isSelected: selectedTab == .search) }
        } label: {
          iconTabLabel("搜索", systemImage: AppSymbol.search)
        }
        .accessibilityLabel("搜索")
      }

      if viewModel.visibleTabs.contains(.home) {
        Tab("媒体库", systemImage: AppSymbol.tabHome, value: ContentViewModel.Tab.home) {
          if allowsRequests { HomeView(apiService: apiService, isSelected: selectedTab == .home) }
        }
      }

      if viewModel.visibleTabs.contains(.liveTV) {
        Tab("直播", systemImage: AppSymbol.tabLiveTV, value: ContentViewModel.Tab.liveTV) {
          if allowsRequests {
            LiveTVView(apiService: apiService, isSelected: selectedTab == .liveTV, store: viewModel.liveTV)
          }
        }
      }

      if viewModel.visibleTabs.contains(.subscriptions) {
        Tab("订阅", systemImage: AppSymbol.tabSubscriptions, value: ContentViewModel.Tab.subscriptions) {
          if allowsRequests { SubscriptionsView(apiService: apiService, isSelected: selectedTab == .subscriptions) }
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
      if viewModel.visibleTabs.contains(.status) {
        Tab("状态", systemImage: AppSymbol.tabStatus, value: ContentViewModel.Tab.status) {
          if allowsRequests { StatusView(apiService: apiService, isSelected: selectedTab == .status) }
        }
      }
      Tab(value: ContentViewModel.Tab.system) {
        if allowsRequests {
          SystemView(
            isSelected: selectedTab == .system, apiService: apiService, liveTV: viewModel.liveTV,
            versionChecks: viewModel.versionChecks,
            pendingPage: $viewModel.pendingSettingsPage, accountForm: $viewModel.accountForm,
            isGuidePresented: viewModel.firstUseGuide != nil,
            openGuide: { viewModel.openGuide(automatic: false) })
        }
      } label: {
        iconTabLabel("设置", systemImage: AppSymbol.tabSettings)
      }
      .accessibilityLabel("设置")
    }
    .foregroundColor(.primary)
    .onChange(of: initialTopShelfRoute?.id) { _, id in
      if id != nil {
        mediaActionHandler.cancelPresentation()
        mediaActionHandler = MediaActionHandler(apiService: apiService)
      }
    }
    .onChange(of: selectedTab) { _, tab in
      viewModel.topShelfTabSelectionDidChange(to: tab)
      checkTask?.cancel()
      checkTask = Task {
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled, allowsRequests else { return }
        apiService.validateTokenSilently(.tabChange)
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active, allowsRequests { apiService.validateTokenSilently() }
    }
    .onDisappear { checkTask?.cancel() }
    .mediaActionAlerts()
    .background {
      if allowsRequests, scenePhase == .active {
        TrialStreamDetection(api: apiService, inSettings: selectedTab == .system)
      }
    }
    .playbackPresentation(apiService.sessionScope.playbackCoordinator)
    .environmentObject(mediaActionHandler)
  }

}

/// 只重绑依赖当前权限、版本的内存策略，根视图的启动任务不随实例重启。
private struct SessionMemoryPolicy: View {
  @ObservedObject var apiService: APIService
  private var settings = MemoryOptimizationSettings()

  var body: some View {
    Color.clear
      .allowsHitTesting(false)
      .onChange(of: settings.isEnabled(using: apiService), initial: true) { _, enabled in
        KingfisherCachePolicy.apply(memoryOptimizationEnabled: enabled)
        DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop = enabled
      }
  }
}

/// 随主界面的会话重建，回到前台时重新挂载。等待账号和版本确认后再检测。
struct TrialStreamDetection: View {
  @ObservedObject var api: APIService
  let inSettings: Bool

  private struct Key: Equatable {
    let credential: UUID
    let restriction: TrialStreamClient.Detection?
  }

  var body: some View {
    Color.clear
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .task(id: Key(credential: api.session.credentialID, restriction: TrialStreamClient.restriction(api))) {
        guard !Task.isCancelled else { return }
        await api.sessionScope.episodeTrial.detectStreaming()
      }
      .task(id: inSettings) {
        guard inSettings, !Task.isCancelled else { return }
        await api.sessionScope.episodeTrial.detectStreaming()
      }
  }
}
