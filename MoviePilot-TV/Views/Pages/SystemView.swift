import Combine
import SwiftUI
import UIKit

struct SystemView: View {
  private static let pageAnimationDuration: TimeInterval = 0.42
  private static let topAnchorID = "SystemSettingsTopAnchor"
  private static let listWidth: CGFloat = 780
  private static let previewWidth: CGFloat = 600
  private static let pageSpacing: CGFloat = 44
  private static let columnSpacing: CGFloat = 210
  private static let horizontalPadding: CGFloat = 240
  private static let previewTopPadding: CGFloat = 160
  private static let contentBottomPadding: CGFloat = 80
  private static let pageEdgeFadeWidth: CGFloat = 44
  private static let pageMaskHeight: CGFloat = 1400
  private static let pageMaskTopOverflow: CGFloat = 160

  private let isSelected: Bool
  private let isGuidePresented: Bool
  private let openGuide: (() -> Void)?

  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.topShelfPresentation) private var topShelfPresentation
  @Environment(\.colorSchemeContrast) private var colorSchemeContrast
  @Environment(\.accountBook) private var accountBook
  @StateObject private var viewModel: SystemViewModel
  @StateObject private var recommendViewModel: RecommendViewModel
  @StateObject private var topShelfExplore: ExploreViewModel
  @StateObject private var exploreContentSources: ExploreViewModel
  @StateObject private var logViewerViewModel: LogViewerViewModel
  @StateObject private var mediaSources: MediaSourceOptionsModel
  @ObservedObject private var moviePreferences = LibraryMoviePreferences.shared
  @StateObject private var mediaLibraries: MediaLibraryListModel
  @State private var mediaServerRetry = 0
  @ObservedObject private var apiService: APIService
  @ObservedObject private var searchHistory: SearchHistoryStore
  private var memoryOptimization: MemoryOptimizationSettings
  private let liveTV: LiveTVStore
  @EnvironmentObject private var topShelfManager: TopShelfManager
  @State private var didLoadSystemInfo = false
  @EnvironmentObject private var notificationManager: NotificationManager
  @State private var showAppInfo = false
  @State private var selectedDetail: SystemSettingsDetailItem?
  @State private var updateNotice: AppChangelogEntry?
  @State private var showLogoutConfirmation = false
  @State private var revokingPlaintext: APIServiceSessionSnapshot?
  #if MPTV_YOUTUBE_IN_APP
  @AppStorage(PlaybackPreferences.forceYouTubeAppKey) private var forceYouTubeApp = false
  #endif
  #if DEBUG || TESTING
  @AppStorage(PlaybackPreferences.discScanDiagnosticsKey) private var discScanDiagnostics = false
  @AppStorage(PlaybackPreferences.nativeVideoFrameDiagnosticsKey) private var nativeVideoFrameDiagnostics = false
  #endif
  @State private var clearingMemory: APIServiceSessionSnapshot?
  @State private var showsEpisodeTrialRule = false
  @State private var showsDiscMappings = false
  @State private var showsLiveTVSource = false
  /// 等待确认的退出登录或移除账号。
  @State private var accountConfirmation: AccountConfirmation?
  /// 添加账号、重新登录表单，由根视图呈现。
  @Binding private var accountForm: AccountFormRequest?
  /// 推荐页内容、探索页来源是否处于排序模式；同一时间只有一个排序页在前台。
  @State private var isOrderingContent = false
  /// 排序模式里当前拿起的行（货架或数据源 id）；拿起时返回键先放下。
  @State private var movingContentID: String?
  /// 等待确认「恢复默认顺序」的页面。
  @State private var orderResetPage: SystemSettingsPage?
  /// 其他页面请求打开的子页（如推荐/探索空页面的「打开设置」）。
  @Binding private var pendingPage: SystemSettingsPage?
  @State private var route: [SystemSettingsPage] = []
  @State private var displayedRoute: [SystemSettingsPage] = []
  @State private var pageOffsetDepth = 0
  @State private var navigationRevision = 0
  @FocusState private var focusedItem: SystemSettingsFocus?
  /// 左侧图标和说明对应的那一行。弹窗、长按菜单、选项菜单打开时焦点不在列表里，这里仍是原来的行。
  @State private var previewedItem: SystemSettingsFocus?

  init(
    isSelected: Bool = true,
    apiService: APIService,
    liveTV: LiveTVStore,
    versionChecks: AppVersionChecks? = nil,
    initialPage: SystemSettingsPage = .root,
    pendingPage: Binding<SystemSettingsPage?> = .constant(nil),
    accountForm: Binding<AccountFormRequest?> = .constant(nil),
    isGuidePresented: Bool = false,
    openGuide: (() -> Void)? = nil
  ) {
    self.isSelected = isSelected
    self.isGuidePresented = isGuidePresented
    self.openGuide = openGuide
    _pendingPage = pendingPage
    _accountForm = accountForm
    self.apiService = apiService
    self.liveTV = liveTV
    searchHistory = apiService.accountData.store.searchHistory
    memoryOptimization = MemoryOptimizationSettings()
    _topShelfExplore = StateObject(wrappedValue: ExploreViewModel(apiService: apiService, sourcePolicy: .topShelf))
    _exploreContentSources = StateObject(wrappedValue: ExploreViewModel(apiService: apiService, sourcePolicy: .contentSettings))
    _mediaSources = StateObject(wrappedValue: MediaSourceOptionsModel(apiService: apiService))
    _mediaLibraries = StateObject(wrappedValue: MediaLibraryListModel(apiService: apiService))
    _viewModel = StateObject(wrappedValue: SystemViewModel(
      apiService: apiService, versionChecks: versionChecks ?? AppVersionChecks()))
    _recommendViewModel = StateObject(wrappedValue: RecommendViewModel(selectShelf: false, apiService: apiService))
    _logViewerViewModel = StateObject(wrappedValue: LogViewerViewModel())
    let pages: [SystemSettingsPage] = initialPage == .root ? [] : [initialPage]
    _route = State(initialValue: pages)
    _displayedRoute = State(initialValue: pages)
    _pageOffsetDepth = State(initialValue: pages.count)
  }

  private var canConfigureSubscriptions: Bool {
    apiService.accessPolicy.canSubscribe
  }

  private var canConfigureSearch: Bool {
    apiService.accessPolicy.canSearchResources
  }

  private var canConfigureExplore: Bool { apiService.accessPolicy.canExplore }

  private var canConfigureLibraryPage: Bool {
    apiService.playbackAvailability.canReadMediaRows && apiService.accountData.hasPreferenceAccount
  }

  private var canConfigureLibraryRecognition: Bool {
    canConfigureLibraryPage && apiService.accessPolicy.canViewDetails
  }
  private var canConfigureMediaLibraries: Bool { apiService.playbackAvailability.canBrowseLibraries }

  private var canConfigureRecommendations: Bool {
    apiService.accessPolicy.canRecommend
  }

  /// 频道进直播页时才载入，没载入时不知道有几个。
  private var liveTVSummary: String {
    guard liveTV.isConfigured else { return "未设置" }
    return liveTV.channels.isEmpty ? "已设置" : "\(liveTV.channels.count) 个频道"
  }

  private var searchHistorySummary: String {
    let count = apiService.accountData.recentSearches.count
    return count > 0 ? "最近搜索 \(count) 条" : "无记录"
  }

  private var canConfigureCustomFilters: Bool {
    canConfigureSearch && apiService.accessPolicy.canReadRules
  }

  private var canConfigureTopShelf: Bool {
    canConfigureExplore && topShelfManager.isAvailableForCurrentBackend
  }

  private var canConfigureSearchHistory: Bool {
    apiService.accessPolicy.canSearch && apiService.accountData.searchAccount != nil
  }

  private var canConfigureSearchPage: Bool {
    settingsAvailability.canConfigureSearchPage
  }

  private var hasPlaybackPreferences: Bool { !viewModel.playbackPreferenceSections.isEmpty }

  private var settingsAvailability: SystemSettingsAvailability {
    SystemSettingsAvailability(
      hasCurrentAccount: accountBook?.currentAccount != nil,
      canConfigureTopShelf: canConfigureTopShelf,
      canConfigureMediaLibraries: canConfigureMediaLibraries,
      canConfigureLibraryRecognition: canConfigureLibraryRecognition,
      canConfigureRecommendations: canConfigureRecommendations,
      canConfigureExplore: canConfigureExplore,
      canViewDetails: apiService.accessPolicy.canViewDetails,
      canSearchMedia: apiService.accessPolicy.canSearchMedia,
      canConfigureSearch: canConfigureSearch,
      canConfigureCustomFilters: canConfigureCustomFilters,
      canConfigureSearchHistory: canConfigureSearchHistory,
      canConfigureSubscriptions: canConfigureSubscriptions,
      canConfigureEpisodeTrial: canConfigureEpisodeTrial,
      hasPlaybackPreferences: hasPlaybackPreferences,
      canConfigureLibraryPage: canConfigureLibraryPage
    )
  }

  /// 试看订阅规则只在试看可用时显示：管理员，且后端版本支持（见 `EpisodeTrialAvailability`）。
  private var canConfigureEpisodeTrial: Bool {
    canConfigureSubscriptions
      && EpisodeTrialAvailability.isAvailable(
        canRequestSuperUserEndpoints: apiService.canRequestSuperUserEndpoints,
        backendVersion: apiService.backendVersion)
  }

  private var selectedLogRecordBinding: Binding<LogRecord?> {
    Binding(
      get: {
        if case .log(let record) = selectedDetail { return record }
        return nil
      },
      set: { record in
        if let record {
          selectedDetail = .log(record)
        } else if case .log = selectedDetail {
          selectedDetail = nil
        }
      }
    )
  }

  private var canShareLogs: Bool {
    isSelected && scenePhase == .active && route.last == .logs && !topShelfPresentation.blocksInteraction
  }

  private func exportLogs() {
    guard canShareLogs, selectedDetail == nil else { return }
    let server = LogExportServer()
    selectedDetail = .logExport(server)
    server.start(logViewerViewModel.makeExportRequest())
  }

  private func closeLogExport() {
    guard case .logExport(let server) = selectedDetail else { return }
    server.stop()
    selectedDetail = nil
  }

  var body: some View {
    let activePage = route.last ?? .root
    let pages = [.root] + displayedRoute
    let shouldCheckVersions = isSelected && scenePhase == .active

    HStack(alignment: .top, spacing: Self.columnSpacing) {
      preview(for: activePage, item: previewedItem)
        .frame(width: Self.previewWidth)
        .padding(.top, Self.previewTopPadding)
        .offset(x: 50, y: -40)

      HStack(alignment: .top, spacing: Self.pageSpacing) {
        ForEach(pages, id: \.self) { page in
          slidingPage(page, isActive: page == activePage)
        }
      }
      .frame(width: Self.listWidth, alignment: .topLeading)
      .frame(maxHeight: .infinity, alignment: .topLeading)
      .offset(x: -CGFloat(pageOffsetDepth) * (Self.listWidth + Self.pageSpacing))
      .mask(alignment: .topLeading) {
        HStack(spacing: 0) {
          LinearGradient(
            colors: [.clear, .black],
            startPoint: .leading,
            endPoint: .trailing
          )
          .frame(width: Self.pageEdgeFadeWidth)

          Rectangle()
            .frame(width: Self.listWidth)

          LinearGradient(
            colors: [.black, .clear],
            startPoint: .leading,
            endPoint: .trailing
          )
          .frame(width: Self.pageEdgeFadeWidth)
        }
        .frame(height: Self.pageMaskHeight)
        .offset(x: -Self.pageEdgeFadeWidth, y: -Self.pageMaskTopOverflow)
      }
    }
    .padding(.horizontal, Self.horizontalPadding)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .ignoresSafeArea(.container, edges: .bottom)
    .onAppear {
      displayedRoute = route
      pageOffsetDepth = route.count
      consumePendingPage()
      presentUpdateNoticeIfNeeded()
    }
    .onReceive(apiService.navigationResets) { _ in
      closeLogExport()
      showAppInfo = false
      orderResetPage = nil
      selectedDetail = nil
      updateNotice = nil
      showLogoutConfirmation = false
      revokingPlaintext = nil
      clearingMemory = nil
      showsEpisodeTrialRule = false
      showsDiscMappings = false
      showsLiveTVSource = false
      accountConfirmation = nil
      accountForm = nil
    }
    .onChange(of: pendingPage) { _, _ in
      consumePendingPage()
    }
    .onChange(of: canShareLogs) { _, active in
      if !active { closeLogExport() }
    }
    .onChange(of: accountBook?.currentAccountID) { _, id in
      guard id != nil else { return }
      if route.last == .connection {
        showLogoutConfirmation = false
        revokingPlaintext = nil
        pop()
      } else if focusedItem == .connection {
        focusedItem = .accounts
      }
    }
    .onChange(of: focusedItem) { _, item in
      if let item { previewedItem = item }
    }
    .onChange(of: isSelected) { _, selected in
      guard selected else {
        previewedItem = nil
        return
      }
      presentUpdateNoticeIfNeeded()
    }
    .task(id: isSelected && canConfigureCustomFilters) {
      guard isSelected, canConfigureCustomFilters else { return }
      await viewModel.loadCustomFilterRules()
    }
    .task(id: shouldCheckVersions) {
      guard shouldCheckVersions else { return }
      if [.playback, .playbackPreferences, .advanced].contains(activePage) { viewModel.reloadPlaybackSettings() }
      await viewModel.checkVersionsIfNeeded()
    }
    .task {
      await viewModel.loadSystemInfo()
      guard !Task.isCancelled else { return }
      didLoadSystemInfo = true
      await viewModel.loadSites()
    }
    .onChange(of: canConfigureLibraryPage) { _, available in
      if !available, route.contains(.librarySettings) {
        if orderResetPage == .mediaLibraries { orderResetPage = nil }
        pop()
      }
    }
    .onChange(of: canConfigureLibraryRecognition) { _, available in
      if !available, route.last == .libraryRecognition { pop() }
    }
    .onChange(of: canConfigureMediaLibraries) { _, available in
      guard !available, route.last == .mediaLibraries else { return }
      if orderResetPage == .mediaLibraries { orderResetPage = nil }
      pop()
    }
    .onChange(of: canConfigureCustomFilters) { _, available in
      guard !available, route.last == .hardFilter || route.last == .softFilter else { return }
      pop()
    }
    .onChange(of: hasPlaybackPreferences) { _, available in
      guard !available, route.last == .playbackPreferences else { return }
      pop()
    }
    .onChange(of: apiService.accessPolicy.canViewDetails) { _, available in
      guard !available, route.last == .detail else { return }
      pop()
    }
    .onChange(of: canConfigureSearchPage) { _, available in
      guard !available, route.last == .search else { return }
      pop()
    }
    .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
      if didLoadSystemInfo, source != .unavailable { Task { await viewModel.loadSites() } }
    }
    .sheet(isPresented: $showAppInfo) {
      appInfoSheet
    }
    .sheet(isPresented: $showsDiscMappings) {
      DiscMappingSheet(api: apiService)
    }
    .sheet(isPresented: $showsEpisodeTrialRule) {
      EpisodeTrialRuleSheet(service: apiService.sessionScope.episodeTrial, apiService: apiService)
    }
    .sheet(isPresented: $showsLiveTVSource) {
      LiveTVSourceSheet(store: liveTV, apiService: apiService)
    }
    .accountConfirmationAlert($accountConfirmation, book: accountBook) { _ in
      // 移除的是其他账号时，那一行消失，焦点交给当前账号。移除当前账号后整个设置页会换掉。
      moveFocus(to: firstItem(on: .accounts))
    }
    .onChange(of: accountConfirmation == nil && accountForm == nil) { _, closed in
      // 从长按菜单打开时，系统记住的焦点是已经消失的菜单，关闭后会落到标签栏，要主动交还给原来的行。
      if closed, let previewedItem { moveFocus(to: previewedItem) }
    }
    .sheet(item: $selectedDetail) { detail in
      // 更新历史和日志详情共用这一个 item sheet，写法与版本更新历史相同。
      switch detail {
      case .changelog(let entry):
        changelogDetailSheet(entry)
      case .license(let notice):
        ThirdPartyLicenseSheet(notice: notice).equatable()
      case .log(let record):
        LogRecordDetailSheet(record: record)
      case .logExport(let server):
        LogExportSheet(server: server) {
          guard canShareLogs, case .logExport(let current) = selectedDetail, current === server else { return }
          server.start(logViewerViewModel.makeExportRequest())
        } close: {
          closeLogExport()
        }
      }
    }
    .alert(
      updateNotice.map { "已更新到 \($0.version)" } ?? "更新提示",
      isPresented: Binding(
        get: { updateNotice != nil },
        set: { if !$0, updateNotice != nil { updateNotice = nil } }),
      presenting: updateNotice
    ) { entry in
      Button("知道了", role: .cancel) {
        AppChangelog.markPresented(entry)
        updateNotice = nil
      }
    } message: { entry in
      Text(AppChangelog.updateNoticeMessage(for: entry)).font(.callout)
    }
    .alert(
      "恢复默认顺序？",
      isPresented: Binding(
        get: { orderResetPage != nil },
        set: { if !$0, orderResetPage != nil { orderResetPage = nil } }),
      presenting: orderResetPage
    ) { page in
      Button("取消", role: .cancel) {}
      Button("恢复默认顺序", role: .destructive) {
        resetOrder(on: page)
      }
    } message: { _ in
      Text("调整过的顺序会被清除，显示和隐藏的设置不受影响。")
    }
    .alert(
      "清除播放记忆？",
      isPresented: Binding(get: { clearingMemory != nil }, set: { if !$0 { clearingMemory = nil } }),
      presenting: clearingMemory
    ) { snapshot in
      Button("清除", role: .destructive) { viewModel.clearPlaybackMemory(for: snapshot) }
      Button("取消", role: .cancel) {}
    } message: { _ in
      Text("将清除当前账号在这台 Apple TV 上为各部影片记住的音轨、字幕、版本、文件、蓝光原盘、画面比例和片头片尾选择。播放进度和各项预设会保留。")
    }
  }

  private func preview(for page: SystemSettingsPage, item: SystemSettingsFocus?) -> some View {
    let statusLines: [SystemViewModel.StatusLine] = switch page {
    case .root, .about: viewModel.versionStatusLines
    case .playback: viewModel.playbackMemoryStatusLine.map { [.init(text: $0)] } ?? []
    default: []
    }

    return VStack(spacing: 0) {
      artwork(for: page, item: item)

      if !statusLines.isEmpty {
        VStack(spacing: 6) {
          ForEach(statusLines.prefix(2), id: \.self) { line in
            Text(line.text)
              .font(.caption)
              .foregroundStyle(line.isIncompatible ? .red : .secondary)
              .multilineTextAlignment(.center)
              .lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: 600)
          }
        }
        .padding(.top, 28)
      }

      if let description = previewText(for: page, focusedItem: item) {
        Text(description)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          // 设置说明都很短，过滤规则列出的条件可能较长，所以留 6 行。状态区出现时只缩小上方间距。
          .lineLimit(6)
          .frame(maxWidth: 600)
          .padding(.top, statusLines.isEmpty ? 58 : 26)
      }
    }
    // 账号页的图标区更高，说明随换页平移，不和正在淡出的账号信息叠在一起。
    .transaction(value: page, Self.animatePreview)
  }

  /// 图标变了才淡入淡出。同一页的图标区高度不变，换图标时下面的说明不跟着上下跳。
  private func artwork(for page: SystemSettingsPage, item: SystemSettingsFocus?) -> some View {
    let artwork = SystemSettingsArtwork.resolve(
      page: page, item: item,
      accountIDs: accountBook?.accounts.map(\.id) ?? [], currentAccountID: accountBook?.currentAccountID)

    return ZStack(alignment: .top) {
      Group {
        switch artwork {
        case .image(let name):
          Image(decorative: name)
            .resizable()
            .scaledToFit()
            .frame(width: 660, height: 440)
        case .account(let id):
          // 账号页再列出服务器、身份和登录信息。
          if let account = accountBook?.account(id) {
            AccountSettingsPreview(account: account, showsDetails: page == .accounts,
              currentVersion: id == accountBook?.currentAccountID ? viewModel.backendVersionText : nil)
          }
        }
      }
      .id(artwork)
      .transition(.opacity)
    }
    .transaction(value: artwork, Self.animatePreview)
    .frame(minHeight: page == .accounts ? 540 : 440, alignment: .top)
  }

  /// 换页时 `updateRoute` 关掉了隐式动画，`.animation` 不会生效，所以直接改事务。
  private static func animatePreview(_ transaction: inout Transaction) {
    transaction.animation = .easeInOut(duration: pageAnimationDuration)
  }

  private var settingsCanHandleExit: Bool {
    !topShelfPresentation.blocksInteraction && isSelected && !isGuidePresented
      && !showAppInfo && updateNotice == nil && selectedDetail == nil
      && !showLogoutConfirmation && clearingMemory == nil && !showsEpisodeTrialRule && !showsDiscMappings
      && !showsLiveTVSource
      && accountConfirmation == nil && accountForm == nil && revokingPlaintext == nil && orderResetPage == nil
  }

  private func slidingPage(_ page: SystemSettingsPage, isActive: Bool) -> some View {
    let handlesExit = settingsCanHandleExit && isActive && page != .root
    return pageView(page, isActive: isActive)
      .frame(width: Self.listWidth, alignment: .top)
      .frame(maxHeight: .infinity, alignment: .top)
      .allowsHitTesting(isActive)
      .accessibilityHidden(!isActive)
      // 修饰符一直挂着，不需要时只传空：按条件拆装会让整页重建，弹窗关闭后焦点和滚动位置都会丢。
      .onExitCommand(perform: handlesExit ? { handleExit() } : nil)
  }

  /// 子页的返回键。弹窗开着或正在关闭时不处理，避免关弹窗的同时退出本页。
  private func handleExit() {
    guard settingsCanHandleExit, !PresentationReadyAction.isModalPresenting else { return }
    // 排序时拿起了一行：返回键先放下，留在本页。
    if movingContentID != nil {
      movingContentID = nil
    } else {
      pop()
    }
  }

  private func pageView(_ page: SystemSettingsPage, isActive: Bool) -> some View {
    ScrollViewReader { scrollProxy in
      Group {
        if page == .logs {
          // 日志页自己用 ScrollView + LazyVStack。再包进外层 VStack 会让卡片一次性全部实例化。
          LogViewerView(
            isRecordingShared: isShared(.logRecording),
            viewModel: logViewerViewModel,
            focusedItem: $focusedItem,
            selectedRecord: selectedLogRecordBinding,
            export: exportLogs
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
          ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 30) {
              // 顶部留白算在锚点里：锚点从内容最上沿开始，滚回顶部时才不会滚过头，列表不会挪一下。
              Color.clear
                .frame(height: 9)
                .id(Self.topAnchorID)

              switch page {
              case .root:
                rootPage
              case .connection:
                connectionPage
              case .accounts:
                if let accountBook {
                  accountsPage(accountBook)
                }
              case .playbackPreferences:
                playbackPreferencesPage
              case .librarySettings:
                if canConfigureLibraryPage { librarySettingsPage }
              case .liveTV:
                liveTVPage
              case .displayAndPages:
                displayAndPagesPage
              case .detail:
                if apiService.accessPolicy.canViewDetails {
                  detailPage
                }
              case .search:
                if canConfigureSearchPage {
                  searchPage
                }
              case .about:
                aboutPage
              case .advanced:
                advancedPage
              case .mediaSourceSelection:
                if apiService.accessPolicy.canSearchMedia {
                  mediaSourceSelectionPage
                }
              case .memoryOptimization:
                memoryOptimizationPage
              case .siteSelection:
                if canConfigureSearch {
                  siteSelectionPage
                }
              case .subtitleSiteSelection:
                if canConfigureSearch {
                  subtitleSiteSelectionPage
                }
              case .hardFilter:
                if canConfigureCustomFilters {
                  filterPage(
                    title: "硬过滤",
                    selectedRuleId: viewModel.selectedHardFilterRuleId,
                    onSelect: { viewModel.selectedHardFilterRuleId = $0 }
                  )
                }
              case .softFilter:
                if canConfigureCustomFilters {
                  filterPage(
                    title: "软过滤",
                    selectedRuleId: viewModel.selectedSoftFilterRuleId,
                    onSelect: { viewModel.selectedSoftFilterRuleId = $0 }
                  )
                }
              case .topShelfSelection:
                if canConfigureExplore { topShelfSelectionPage }
              case .topShelfRecommendations:
                if canConfigureExplore && canConfigureRecommendations { topShelfRecommendationsPage }
              case .topShelfExplore:
                if canConfigureExplore { topShelfExplorePage }
              case .topShelfExploreSources:
                if canConfigureExplore { topShelfExploreSourcesPage }
              case .topShelfExploreField(let id):
                if canConfigureExplore { topShelfExploreFieldPage(id) }
              case .recommendation:
                if canConfigureRecommendations {
                  recommendationPage
                }
              case .exploreContent:
                if canConfigureExplore { exploreContentPage }
              case .libraryRecognition:
                if canConfigureLibraryRecognition { libraryRecognitionPage }
              case .mediaServers:
                if canConfigureLibraryPage { mediaServersPage }
              case .mediaLibraries:
                if canConfigureMediaLibraries { mediaLibrariesPage }
              case .playback:
                playbackPage
              case .changelog:
                changelogPage
              case .licenses:
                licensesPage
              case .logs:
                EmptyView()
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, Self.contentBottomPadding)
          }
        }
      }
      .scrollClipDisabled()
      .background(
        SystemSettingsRootBackObserver(
          // Sheet / Alert 呈现期间禁用 Menu 手势：否则按 Menu 关闭弹层时
          // 会同时触发 scrollTo(top)，随后焦点恢复又滚回原行，形成"先上滑再下滑"。
          isEnabled: settingsCanHandleExit && isActive && page == .root,
          onExitPress: {
            focusedItem = nil
            // 列表滚回顶部，左侧也回到首页默认的样子，不停在已经滚走的那一行。
            previewedItem = nil
            withAnimation(.easeInOut(duration: 0.24)) {
              scrollProxy.scrollTo(Self.topAnchorID, anchor: .top)
            }
          }
        )
      )
    }
  }

  private var rootPage: some View {
    section(nil) {
      // 所有账号都有这一行，不看权限；尚未迁移账号记录时保留「连接」入口。
      if let current = accountBook?.currentAccount {
        Button {
          push(.accounts)
        } label: {
          AccountRowLabel(account: current, avatarSize: 72, accessory: .disclosure)
        }
        .focused($focusedItem, equals: .accounts)
      } else {
        Button {
          push(.connection)
        } label: {
          row("连接", value: viewModel.storageDescription, showsDisclosure: true)
        }
        .focused($focusedItem, equals: .connection)
      }

      if canConfigureTopShelf {
        Button {
          push(.topShelfSelection)
        } label: {
          row(
            "Apple TV 主屏与搜索页推荐", value: visibleTopShelfSelection?.title ?? "主屏不显示",
            showsDisclosure: true)
        }
        .focused($focusedItem, equals: .topShelfRecommendation)
      }

      Button {
        viewModel.reloadPlaybackSettings()
        push(.playback)
      } label: {
        row("播放", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .playbackSettings)

      if hasPlaybackPreferences {
        Button {
          viewModel.reloadPlaybackSettings()
          push(.playbackPreferences)
        } label: {
          row("播放偏好", showsDisclosure: true)
        }
        .focused($focusedItem, equals: .playbackPreferences)
      }

      if canConfigureLibraryPage {
        Button {
          push(.librarySettings)
        } label: {
          row("媒体库", showsDisclosure: true)
        }
        .focused($focusedItem, equals: .librarySettings)
      }

      Button {
        push(.liveTV)
      } label: {
        row("直播", value: viewModel.showsLiveTVPage ? liveTVSummary : "不显示", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .liveTVSettings)

      Button {
        push(.displayAndPages)
      } label: {
        row("页面与显示", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .displayAndPages)

      if apiService.accessPolicy.canViewDetails {
        Button {
          push(.detail)
        } label: {
          row("详情页", showsDisclosure: true)
        }
        .focused($focusedItem, equals: .detailSettings)
      }

      if canConfigureSearchPage {
        Button {
          push(.search)
        } label: {
          row("搜索与订阅", showsDisclosure: true)
        }
        .focused($focusedItem, equals: .searchSettings)
      }

      Button {
        push(.about)
      } label: {
        row("关于", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .about)
    }
    .defaultFocus($focusedItem, accountBook?.currentAccount == nil ? .connection : .accounts)
  }

  private var librarySettingsPage: some View {
    titledPage("媒体库") {
      section("页面内容") {
        Toggle("显示继续观看", isOn: $viewModel.showContinueWatching)
          .font(.body.bold())
          .focused($focusedItem, equals: .showContinueWatching)
        if apiService.accessPolicy.canReadLatestMedia {
          Toggle("显示最近添加", isOn: $viewModel.showLatestMedia)
            .font(.body.bold())
            .focused($focusedItem, equals: .showLatestMedia)
        }
        Button {
          push(.mediaServers)
        } label: {
          row("媒体服务器", value: viewModel.mediaServerSummary, isShared: isShared(.mediaServers), showsDisclosure: true)
        }
        .focused($focusedItem, equals: .mediaServers)
        if canConfigureMediaLibraries {
          Toggle(isOn: $moviePreferences.showsIndependentVideos) {
            SettingTitle("显示独立视频", isShared: isShared(.showIndependentVideos))
          }
          .font(.body.bold())
          .focused($focusedItem, equals: .showIndependentVideos)
          Button {
            openMediaLibrariesPage()
          } label: {
            row("媒体库与顺序", showsDisclosure: true)
          }
          .focused($focusedItem, equals: .mediaLibraries)
        }
      }
      if canConfigureLibraryRecognition {
        section("详情与识别") {
          Button {
            mediaLibraries.restartEditingSession()
            push(.libraryRecognition)
          } label: {
            row("影视信息识别", showsDisclosure: true)
          }
          .focused($focusedItem, equals: .autoRecognizeLibraryItems)
          Toggle(isOn: $moviePreferences.opensLibraryDetail) {
            SettingTitle("默认打开媒体库详情", isShared: isShared(.defaultLibraryDetail))
          }
          .font(.body.bold())
          .focused($focusedItem, equals: .defaultLibraryDetail)
        }
      }
    }
  }

  private var liveTVPage: some View {
    titledPage("直播") {
      section(nil) {
        Toggle("显示直播页", isOn: $viewModel.showsLiveTVPage)
          .font(.body.bold())
          .focused($focusedItem, equals: .showsLiveTVPage)
        if viewModel.showsLiveTVPage {
          Button {
            showsLiveTVSource = true
          } label: {
            row("直播源", value: liveTVSummary, isShared: isShared(.liveTVSource))
          }
          .focused($focusedItem, equals: .liveTVSource)
        }
      }
    }
  }

  private var displayAndPagesPage: some View {
    titledPage("页面与显示") {
      if canConfigureRecommendations || canConfigureExplore {
        section("推荐与探索") {
          if canConfigureRecommendations {
            Button {
              openRecommendationPage()
            } label: {
              row("推荐页内容与顺序", showsDisclosure: true)
            }
            .focused($focusedItem, equals: .recommendation)
          }
          if canConfigureExplore {
            Button {
              openExploreContentPage()
            } label: {
              row("探索页来源与顺序", showsDisclosure: true)
            }
            .focused($focusedItem, equals: .exploreContent)
          }
        }
      }

      section("显示") {
        if colorSchemeContrast == .increased {
          // 系统「增强对比度」打开时一直生效，开关关不掉。
          readOnlySettingRow("聚焦增强显示", value: "已随系统打开", focus: .focusEmphasis)
        } else if !apiService.accountData.hasPreferenceAccount {
          readOnlySettingRow(
            "聚焦增强显示", value: "暂不可用", focus: .focusEmphasis,
            accessibilityHint: "账号信息恢复后才能修改")
        } else {
          Toggle("聚焦增强显示", isOn: $viewModel.focusEmphasisEnabled)
            .font(.body.bold())
            .focused($focusedItem, equals: .focusEmphasis)
        }
      }
    }
  }

  private var detailPage: some View {
    section("详情页") {
      if apiService.supportsTMDBRecognitionReporting {
        Toggle(
          isOn: Binding(
            get: { viewModel.defaultOpenTMDBDetail },
            set: { viewModel.defaultOpenTMDBDetail = $0 }
          )
        ) {
          SettingTitle("默认打开 TMDB 详情", isShared: isShared(.defaultOpenTMDBDetail))
        }
        .font(.body.bold())
        .focused($focusedItem, equals: .defaultOpenTMDBDetail)
      } else {
        backendVersionGatedRow(
          "默认打开 TMDB 详情", minimumVersion: APIService.mediaMappingMatchMinimumVersion,
          focus: .defaultOpenTMDBDetail)
      }

      Toggle(
        isOn: Binding(
          get: { viewModel.preloadTMDBDetails },
          set: { viewModel.preloadTMDBDetails = $0 }
        )
      ) {
        SettingTitle("预加载 TMDB 详情", isShared: isShared(.preloadTMDBDetails))
      }
      .font(.body.bold())
      .focused($focusedItem, equals: .preloadTMDBDetails)

      if canConfigureSubscriptions {
        Toggle("简化单季订阅", isOn: $viewModel.simplifySingleSeason)
          .font(.body.bold())
          .focused($focusedItem, equals: .simplifySingleSeason)
      }

      if DoubanDiscussionAvailability.supports(
        backendVersion: apiService.backendVersion)
      {
        Toggle(
          "豆瓣短评与影评",
          isOn: Binding(
            get: { viewModel.doubanCommentsInDetail },
            set: { viewModel.doubanCommentsInDetail = $0 }
          )
        )
        .font(.body.bold())
        .focused($focusedItem, equals: .doubanCommentsInDetail)

        Toggle(
          "豆瓣推荐",
          isOn: Binding(
            get: { viewModel.doubanRecommendationsInDetail },
            set: { viewModel.doubanRecommendationsInDetail = $0 }
          )
        )
        .font(.body.bold())
        .focused($focusedItem, equals: .doubanRecommendationsInDetail)
      } else {
        backendVersionGatedRow(
          "豆瓣短评与影评", minimumVersion: DoubanDiscussionAvailability.minimumBackendVersion,
          focus: .doubanCommentsInDetail)
        backendVersionGatedRow(
          "豆瓣推荐", minimumVersion: DoubanDiscussionAvailability.minimumBackendVersion,
          focus: .doubanRecommendationsInDetail)
      }
    }
  }

  private var searchPage: some View {
    titledPage("搜索与订阅") {
      if apiService.accessPolicy.canSearchMedia {
        section("聚合搜索") {
          Button {
            push(.mediaSourceSelection)
          } label: {
            row("默认搜索来源", value: mediaSourceButtonLabel, showsDisclosure: true)
          }
          .focused($focusedItem, equals: .mediaSourceSelection)
        }
      }

      if canConfigureSearch {
        section("资源搜索") {
          Button {
            push(.siteSelection)
          } label: {
            row("默认搜索站点", value: siteButtonLabel, showsDisclosure: true)
          }
          .focused($focusedItem, equals: .siteSelection)

          if canConfigureCustomFilters {
            Button {
              push(.hardFilter)
            } label: {
              row("硬过滤", value: selectedHardFilterTitle, showsDisclosure: true)
            }
            .focused($focusedItem, equals: .hardFilter)

            Button {
              push(.softFilter)
            } label: {
              row("软过滤", value: selectedSoftFilterTitle, showsDisclosure: true)
            }
            .focused($focusedItem, equals: .softFilter)

            if viewModel.isLoadingRules {
              row("过滤规则", value: "正在加载…")
                .foregroundStyle(.secondary)
            } else if let reason = viewModel.rulesLoadError {
              retryStatusRow("过滤规则", reason: reason) {
                Task { await viewModel.loadCustomFilterRules() }
              }
            } else if viewModel.customFilterRules.isEmpty {
              row("过滤规则", value: "暂无自定义过滤规则")
                .foregroundStyle(.secondary)
            }
          } else if apiService.accessPolicy.ruleAccess == .pendingVersion {
            row("过滤规则", value: "还没读到 MoviePilot 版本")
              .foregroundStyle(.secondary)
          }
        }

        section("字幕搜索") {
          Button {
            push(.subtitleSiteSelection)
          } label: {
            row("默认搜索站点", value: subtitleSiteButtonLabel, showsDisclosure: true)
          }
          .focused($focusedItem, equals: .subtitleSiteSelection)
        }
      }

      if canConfigureSubscriptions {
        section("订阅") {
          Toggle(
            "新增订阅后立即搜索",
            isOn: Binding(
              get: { viewModel.autoSearchNewSubscriptions },
              set: { viewModel.autoSearchNewSubscriptions = $0 }
            )
          )
          .font(.body.bold())
          .focused($focusedItem, equals: .autoSearch)

          if canConfigureEpisodeTrial {
            Button {
              showsEpisodeTrialRule = true
            } label: {
              EpisodeTrialRuleSummary(service: apiService.sessionScope.episodeTrial) {
                row("试看订阅规则", value: $0)
              }
            }
            .focused($focusedItem, equals: .episodeTrialRule)
          }
        }
      }

      if canConfigureSearchHistory {
        section("搜索记录") {
          Button {
            apiService.accountData.clearRecentSearches()
          } label: {
            row("清除搜索记录", value: searchHistorySummary)
          }
          .focused($focusedItem, equals: .clearSearchRecords)
        }
      }
    }
  }

  private var aboutPage: some View {
    section("关于") {
      Button {
        showAppInfo = true
      } label: {
        row("APP 信息", value: viewModel.appVersion)
      }
      .focused($focusedItem, equals: .appInfo)

      if let openGuide {
        Button(action: openGuide) {
          row("首次使用引导", showsDisclosure: true)
        }
        .focused($focusedItem, equals: .firstUseGuide)
        .disabled(!FirstUseGuide.available(apiService))
      }

      Button {
        push(.changelog)
      } label: {
        row("版本更新历史", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .changelog)

      Button {
        push(.licenses)
      } label: {
        row("第三方软件许可", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .licenses)

      Button {
        push(.logs)
      } label: {
        row("查看日志", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .logs)

      Button {
        viewModel.reloadPlaybackSettings()
        push(.advanced)
      } label: {
        row("高级", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .advanced)
    }
  }

  private var advancedPage: some View {
    section("高级") {
      Button {
        push(.memoryOptimization)
      } label: {
        row(
          "内存优化",
          value: memoryOptimizationTitle(for: memoryOptimization.mode),
          isShared: isShared(.memoryOptimization),
          showsDisclosure: true
        )
      }
      .focused($focusedItem, equals: .memoryOptimization)

      ForEach(viewModel.advancedSettingRows, id: \.self) { item in
        playbackSettingRow(item)
      }
    }
  }

  private var connectionPage: some View {
    let page = VStack(spacing: 38) {
      section("登录凭据") {
        revokePlaintextRow

        Button {
          showLogoutConfirmation = true
        } label: {
          row("退出登录")
        }
        .focused($focusedItem, equals: .logout)
      }

      VStack(alignment: .leading, spacing: 30) {
        Text("登录信息")
          .font(.callout)
          .foregroundStyle(.secondary)

        VStack(spacing: 24) {
          staticRow("登录状态", viewModel.storageDescription)
          staticRow("服务器", viewModel.serverURL.isEmpty ? "未连接" : viewModel.serverURL)
          staticRow("登录用户", viewModel.username.isEmpty ? "未知" : viewModel.username)
          staticRow("MoviePilot 版本", viewModel.backendVersionText)
        }
      }
      .padding(.leading, 16)
    }
    return withPlaintextRevocation(page, on: .connection)
      .alert("退出登录", isPresented: $showLogoutConfirmation) {
        Button("取消", role: .cancel) {}
        Button("确认退出登录", role: .destructive) {
          viewModel.logout()
        }
      } message: {
        Text("确定要退出当前账号吗？")
      }
  }

  /// 账号页左侧显示焦点所在账号的连接信息。
  private func accountsPage(_ book: any AccountBook) -> some View {
    let page = VStack(spacing: 38) {
      section("账号") {
        ForEach(book.accounts) { account in
          let isCurrent = account.id == book.currentAccountID
          Button {
            selectAccount(account, in: book)
          } label: {
            AccountRowLabel(account: account, accessory: isCurrent ? .current : .none)
          }
          .focused($focusedItem, equals: .account(account.id))
          .contextMenu {
            if isCurrent {
              Button {
                accountConfirmation = .logout(account)
              } label: {
                Label("退出登录", systemImage: AppSymbol.signOut)
              }
            } else {
              Button {
                // 等菜单收起再切换，切换期间留住的画面里才不会有菜单。
                // 点下菜单项时系统就不再算有弹窗，`PresentationReadyAction` 会立刻放行，只能按收起动画的时长（约 0.3 秒）等。
                Task {
                  try? await Task.sleep(for: .milliseconds(350))
                  selectAccount(account, in: book)
                }
              } label: {
                Label("切换到此账号", systemImage: AppSymbol.switchAccount)
              }
            }
            Button(role: .destructive) {
              accountConfirmation = .remove(account)
            } label: {
              Label("移除账号", systemImage: AppSymbol.delete)
            }
          }
        }

        Button {
          let server = (book.currentAccount ?? book.lastUsedAccount)?.serverURL
          accountForm = AccountFormRequest(mode: .add(defaultServerURL: server ?? viewModel.serverURL))
        } label: {
          HStack(spacing: 24) {
            Image(systemName: AppSymbol.addAccount)
              .font(.title3)
              .frame(width: 64, height: 64)
            Text("添加账号")
              .font(.body.bold())
            Spacer()
          }
          .padding(.vertical, 6)
        }
        .focused($focusedItem, equals: .addAccount)
      }

      if let current = book.currentAccount {
        section("当前账号") {
          revokePlaintextRow

          Button {
            accountConfirmation = .logout(current)
          } label: {
            row("退出登录")
          }
          .focused($focusedItem, equals: .logout)

          Button(role: .destructive) {
            accountConfirmation = .remove(current)
          } label: {
            row("移除此账号")
          }
          .focused($focusedItem, equals: .removeCurrentAccount)
        }
      }

      if book.accounts.count >= 2 {
        section("启动") {
          Toggle(
            isOn: Binding(
              get: { book.selectsAccountAtLaunch },
              set: { book.selectsAccountAtLaunch = $0 }
            )
          ) {
            SettingTitle("启动时选择账号", isShared: isShared(.selectAccountAtLaunch))
          }
          .font(.body.bold())
          .focused($focusedItem, equals: .selectAccountAtLaunch)
        }
      }
    }
    return withPlaintextRevocation(page, on: .accounts)
  }

  private func selectAccount(_ account: AccountSummary, in book: any AccountBook) {
    guard account.id != book.currentAccountID else { return }
    if let target = book.switchAccount(to: account.id) {
      accountForm = AccountFormRequest(mode: .relogin(target))
    }
  }

  @ViewBuilder
  private var revokePlaintextRow: some View {
    if viewModel.plaintextPermission.canRevoke {
      Button {
        revokingPlaintext = apiService.sessionSnapshot()
      } label: {
        row("不再允许明文保存密码", value: "当前账号")
      }
      .focused($focusedItem, equals: .revokePlaintext)
    }
  }

  /// 「不再允许明文保存密码」的确认和撤回后的焦点。连接页和账号页不会同时出现，各挂一份。
  private func withPlaintextRevocation(_ content: some View, on page: SystemSettingsPage) -> some View {
    content
      .onChange(of: apiService.session.credentialID) { _, _ in revokingPlaintext = nil }
      .onChange(of: viewModel.plaintextPermission.canRevoke) { _, canRevoke in
        // 撤回按钮消失后，焦点明确交给「退出登录」，不让系统落到侧边栏。
        guard !canRevoke, isSelected, route.last == page, apiService.isLoggedIn else { return }
        moveFocus(to: .logout)
      }
      .alert(
        "不再允许明文保存当前账号的密码？",
        isPresented: Binding(get: { revokingPlaintext != nil }, set: { if !$0 { revokingPlaintext = nil } }),
        presenting: revokingPlaintext
      ) { snapshot in
        Button("取消", role: .cancel) {}
        Button("不再允许", role: .destructive) {
          if !viewModel.revokePlaintextConsent(for: snapshot) {
            notificationManager.show(message: "没能保存这项更改，请重试。", type: .error)
          }
        }
      } message: { _ in
        if viewModel.storageLocation == .userDefaults {
          Text("本机保存的当前账号明文密码和登录令牌将被删除，下次需重新登录。")
        } else {
          Text("钥匙串中的登录信息不受影响。")
        }
      }
  }

  private var appInfoSheet: some View {
    VStack(alignment: .leading) {
      Text("MoviePilot TV APP")
        .font(.headline)
        .lineLimit(1)
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 42)

      Divider()
        .padding(.horizontal, 46)
        .padding(.top, 14)

      VStack(spacing: 32) {
        staticRow("作者", "CHANTXU64")
        staticRow("版本", viewModel.appVersion)
        staticRow("最新兼容 MoviePilot 版本", viewModel.latestCompatibleMoviePilotVersion)
        staticRow("GitHub", "CHANTXU64/MoviePilot-TV")
        staticRow("分发协议", "GPL-3.0")
      }
      .padding(.horizontal, 46)
      .padding(.top, 20)
      .padding(.bottom, 46)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  private var changelogPage: some View {
    section("版本更新历史") {
      ForEach(AppChangelog.entries) { entry in
        Button {
          selectedDetail = .changelog(entry)
        } label: {
          row(
            entry.version,
            value: "\(entry.releaseDate) · MoviePilot \(entry.compatibleMoviePilotVersion)",
            showsDisclosure: true
          )
        }
        .focused($focusedItem, equals: .changelogVersion(entry.version))
      }
    }
  }

  private var licensesPage: some View {
    section("第三方软件许可") {
      ForEach(ThirdPartyNotices.all) { notice in
        Button {
          selectedDetail = .license(notice)
        } label: {
          row(notice.name, value: notice.license, showsDisclosure: true)
        }
        .focused($focusedItem, equals: .license(notice.id))
      }
    }
  }

  /// 第三方许可详情的正文：说明在前，许可原文按原样分段接在后面，一个组件有多份原文时各带标题。
  static func licenseBlocks(_ notice: ThirdPartyNotice, bundle: Bundle = .main) -> [ReadingBlock] {
    var blocks = [ReadingBlock("许可：\(notice.license)", style: .secondary)]
    blocks += notice.details.map { ReadingBlock($0) }
    for text in notice.texts {
      blocks.append(.divider)
      if let title = text.title { blocks.append(ReadingBlock(title, style: .heading)) }
      guard let content = ThirdPartyNotices.text(text.resource, in: bundle) else {
        blocks.append(ReadingBlock("许可原文读取失败", style: .secondary))
        continue
      }
      blocks += ReadingSheetLayout.paragraphs(content).map { ReadingBlock($0, style: .secondary) }
    }
    return blocks
  }

  private func changelogDetailSheet(_ entry: AppChangelogEntry) -> some View {
    ReadingSheet(title: entry.version, blocks: Self.changelogBlocks(entry))
  }

  /// 更新历史详情的正文：发布日期在最前，各小节为「小节标题 + • 条目」。
  static func changelogBlocks(_ entry: AppChangelogEntry) -> [ReadingBlock] {
    var blocks = [ReadingBlock(entry.releaseDate, style: .secondary)]
    let sections: [(String, [String])] = [
      ("更新内容", entry.highlights),
      ("新增功能", entry.updates),
      ("修复", entry.fixes),
      ("优化", entry.optimizations),
    ]
    for (title, items) in sections where !items.isEmpty {
      blocks.append(ReadingBlock(title, style: .heading))
      blocks += items.map { ReadingBlock("• \($0)", style: .secondary) }
    }
    return blocks
  }

  private var visibleTopShelfSelection: TopShelfSelection? {
    guard let selection = topShelfManager.selection, apiService.accessPolicy.canPublish(selection) else {
      return nil
    }
    return selection
  }

  private var topShelfSelectionPage: some View {
    section("Apple TV 主屏与搜索页推荐") {
      Button { topShelfManager.select(nil, from: apiService) } label: {
        row("主屏不显示", value: visibleTopShelfSelection == nil ? "已选择" : nil)
      }
      .focused($focusedItem, equals: .topShelfDisabled)
      if canConfigureRecommendations {
        Button { push(.topShelfRecommendations) } label: {
          row("推荐", value: visibleTopShelfSelection?.exploration == nil ? visibleTopShelfSelection?.title : nil,
            showsDisclosure: true)
        }
        .focused($focusedItem, equals: .topShelfModeRecommendation)
      }
      Button {
        topShelfExplore.restoreConfiguration(topShelfManager.savedExploration ?? ExploreConfiguration())
        push(.topShelfExplore)
      } label: {
        row("探索", value: visibleTopShelfSelection?.exploration?.selectedSource.title, showsDisclosure: true)
      }
      .focused($focusedItem, equals: .topShelfModeExplore)
    }
  }

  private var topShelfRecommendationsPage: some View {
    section("主屏推荐") {
      ForEach(topShelfSelectionOptions) { selection in
        Button { topShelfManager.select(selection, from: apiService) } label: {
          row(selection.title, value: visibleTopShelfSelection == selection ? "已选择" : nil)
        }
        .focused($focusedItem, equals: .topShelfSource(selection.shelfID))
      }
    }
    .task { await recommendViewModel.refreshSources(selectShelf: false) }
  }

  private var topShelfExplorePage: some View {
    section("主屏探索") {
      Button { push(.topShelfExploreSources) } label: {
        row("数据源", value: topShelfExplore.selectedSource.title, showsDisclosure: true)
      }
      .focused($focusedItem, equals: .topShelfExploreSource)
      ForEach(topShelfExplore.settingsFields) { field in
        switch field.kind {
        case .choice, .multiChoice:
          Button { push(.topShelfExploreField(field.id)) } label: {
            row(field.title, value: field.summary, showsDisclosure: true)
          }
          .focused($focusedItem, equals: .topShelfExploreField(field.id))
        case .text, .number:
          TextField(field.title, text: Binding(
            get: { field.value.wrappedValue.queryString ?? "" },
            set: { field.value.wrappedValue = $0.isEmpty ? .null
              : (field.kind == .number ? Int($0).map(JSONValue.int) ?? .string($0) : .string($0)) }))
            .focused($focusedItem, equals: .topShelfExploreField(field.id))
        case .toggle:
          Toggle(field.title, isOn: Binding(
            get: { field.value.wrappedValue == .bool(true) },
            set: { field.value.wrappedValue = .bool($0) }))
            .focused($focusedItem, equals: .topShelfExploreField(field.id))
        }
      }
      Button {
        topShelfExplore.restoreConfiguration(ExploreConfiguration(source: topShelfExplore.selectedSource))
      } label: { row("重置筛选") }
        .focused($focusedItem, equals: .topShelfExploreReset)
      Button {
        topShelfManager.select(TopShelfSelection(exploration: topShelfExplore.configuration), from: apiService)
        pop()
      } label: { row("保存") }
        .disabled(!apiService.accessPolicy.canUseExploreSource(topShelfExplore.selectedSource))
        .focused($focusedItem, equals: .topShelfExploreSave)
    }
  }

  private var topShelfExploreSourcesPage: some View {
    section("数据源") {
      ForEach(topShelfExplore.availableSources) { source in
        Button {
          if topShelfExplore.selectedSource.id != source.id {
            topShelfExplore.restoreConfiguration(ExploreConfiguration(source: source))
          }
          pop()
        } label: {
          row(source.title, value: topShelfExplore.selectedSource.id == source.id ? "已选择" : nil)
        }
        .disabled(!apiService.accessPolicy.canUseExploreSource(source))
        .focused($focusedItem, equals: .topShelfExploreSourceOption(source.id))
      }
    }
    .task { await topShelfExplore.refreshSources() }
  }

  @ViewBuilder
  private func topShelfExploreFieldPage(_ id: String) -> some View {
    if let field = topShelfExplore.settingsFields.first(where: { $0.id == id }) {
      section(field.title) {
        if field.kind == .multiChoice {
          Button { field.value.wrappedValue = .array([]) } label: {
            row("全部", value: field.value.wrappedValue.arrayValue?.isEmpty != false ? "已选择" : nil)
          }
          .focused($focusedItem, equals: .topShelfExploreOption(.null))
        } else if !field.options.contains(where: { $0.value == field.value.wrappedValue }) {
          Button {} label: { row(field.summary, value: "已选择") }
            .focused($focusedItem, equals: .topShelfExploreOption(field.value.wrappedValue))
        }
        ForEach(field.options) { option in
          let selected = field.kind == .multiChoice
            ? field.value.wrappedValue.arrayValue?.contains(option.value) == true
            : field.value.wrappedValue == option.value
          Button {
            if field.kind == .multiChoice {
              var values = field.value.wrappedValue.arrayValue ?? []
              if selected { values.removeAll { $0 == option.value } } else { values.append(option.value) }
              field.value.wrappedValue = .array(values)
            } else {
              field.value.wrappedValue = option.value
              pop()
            }
          } label: { row(option.title, value: selected ? "已选择" : nil) }
            .focused($focusedItem, equals: .topShelfExploreOption(option.value))
        }
      }
    }
  }

  private var recommendationPage: some View {
    section("推荐页内容与顺序") {
      catalogStatusRow("内容列表", state: recommendViewModel.sourceCatalogState) {
        recommendViewModel.restartEditingSession()
      }
      orderingToggle(focus: .recommendationOrdering)
      OrderableContentList(
        items: recommendViewModel.orderedShelves,
        title: { $0.title },
        isEnabled: { shelf in recommendViewModel.enableConfig[shelf.id] == true },
        isOrdering: isOrderingContent,
        movingID: $movingContentID,
        onToggle: { shelf, enabled in recommendViewModel.setShelfEnabled(enabled, for: shelf.id) },
        onReorder: { recommendViewModel.saveShelfOrder($0) },
        focus: { .recommendationShelf($0.id) },
        focusedItem: $focusedItem
      )
      resetOrderButton(
        page: .recommendation,
        isDefault: recommendViewModel.isDefaultShelfOrder,
        focus: .recommendationResetOrder)
    }
    .task(id: recommendViewModel.editingSessionID) {
      await recommendViewModel.refreshSources(selectShelf: false)
    }
  }

  private var exploreContentPage: some View {
    section("探索页来源与顺序") {
      catalogStatusRow("来源列表", state: exploreContentSources.sourceCatalogState) {
        exploreContentSources.restartEditingSession()
      }
      orderingToggle(focus: .exploreContentOrdering)
      OrderableContentList(
        items: exploreContentSources.availableSources,
        title: { $0.title },
        isEnabled: { exploreContentSources.sourceVisibility[$0.id] != false },
        isOrdering: isOrderingContent,
        movingID: $movingContentID,
        onToggle: { source, enabled in
          var config = exploreContentSources.sourceVisibility
          config[source.id] = enabled
          exploreContentSources.saveSourceVisibility(config)
        },
        onReorder: { exploreContentSources.saveSourceOrder($0) },
        focus: { .exploreSource($0.id) },
        focusedItem: $focusedItem
      )
      resetOrderButton(
        page: .exploreContent,
        isDefault: exploreContentSources.isDefaultSourceOrder,
        focus: .exploreContentResetOrder)
    }
    .task(id: exploreContentSources.editingSessionID) {
      await exploreContentSources.refreshSources()
    }
  }

  private var libraryRecognitionPage: some View {
    titledPage("影视信息识别") {
      if canConfigureMediaLibraries {
        catalogStatusRow("媒体库列表", state: mediaLibraries.settingsState) {
          mediaLibraries.restartEditingSession(forceRefresh: true)
        }
        ForEach(mediaLibraries.orderedLibraries) { library in
          let title = mediaLibraries.hasMultipleServers && !library.isFavorites
            ? "\(library.name) · \(library.server.name)" : library.name
          let address = apiService.baseURL
          Toggle(isOn: Binding(
            get: { moviePreferences.recognizes(library, baseURL: address) },
            set: { moviePreferences.setRecognition($0, for: library, baseURL: address) }
          )) {
            SettingTitle(title, isShared: isShared(.libraryFolder(library.id)))
          }
          .font(.body.bold())
          .focused($focusedItem, equals: .libraryFolder(library.id))
        }
      }
      Toggle("最近添加与继续观看", isOn: $viewModel.autoRecognizeLibraryItems)
        .font(.body.bold())
        .focused($focusedItem, equals: .legacyRecognition)
    }
    .task(id: mediaLibraries.editingSessionID) {
      if canConfigureMediaLibraries { await mediaLibraries.loadForSettings() }
    }
  }

  private var mediaServersPage: some View {
    let selection = viewModel.mediaServerSelection
    return section("媒体服务器") {
      Button { checkMediaServerSave(viewModel.selectMediaServers(.all)) } label: {
        row("全部启用", value: selection == .all ? "已选择" : nil)
      }
      .focused($focusedItem, equals: .allMediaServers)
      Button { checkMediaServerSave(viewModel.selectMediaServers(.disabled)) } label: {
        row("全部关闭", value: selection == .disabled ? "已选择" : nil)
      }
      .disabled(viewModel.waitingForPlaybackFinish)
      .focused($focusedItem, equals: .noMediaServers)

      if viewModel.waitingForPlaybackFinish {
        row("正在保存播放进度…").foregroundStyle(.secondary)
      } else {
        catalogStatusRow("媒体服务器列表", state: viewModel.mediaServerState) { mediaServerRetry += 1 }
      }
      if viewModel.mediaServerState == .loaded {
        let options = viewModel.mediaServerOptions
        if options.isEmpty {
          row("MoviePilot 中没有可用的媒体服务器").foregroundStyle(.secondary)
        }
        ForEach(options) { server in
          Toggle(isOn: Binding(
            get: { selection.contains(server.name) },
            set: { checkMediaServerSave(viewModel.setMediaServer(server.name, enabled: $0)) }
          )) {
            Text(server.displayName)
              .font(.body.bold())
              .fixedSize(horizontal: false, vertical: true)
          }
          .focused($focusedItem, equals: .mediaServer(server.name))
        }
        let recorded: Set<String> = switch selection {
        case .only(let names), .excluding(let names): names
        }
        let unavailable = recorded.subtracting(options.map(\.name)).sorted()
        ForEach(unavailable, id: \.self) { name in
          Button {
            let saved = viewModel.setMediaServer(name, enabled: !selection.contains(name))
            checkMediaServerSave(saved)
            if saved {
              moveFocus(to: SystemSettingsNavigation.afterRemovingServer(name, available: options.map(\.name), unavailable: unavailable))
            }
          } label: {
            row(name, value: selection.contains(name) ? "暂不可用 · 移除" : "暂不可用 · 取消排除")
          }
          .focused($focusedItem, equals: .mediaServer(name))
        }
      }
    }
    .task(id: mediaServerRetry) { await viewModel.loadMediaServerOptions() }
    .onChange(of: apiService.supportsLocalMediaServer) { mediaServerRetry += 1 }
  }

  private func checkMediaServerSave(_ saved: Bool) {
    guard !saved else { return }
    let savingProgress = apiService.sessionScope.playbackCoordinator.isFinishingPlayback
    notificationManager.show(message: savingProgress ? "正在保存播放进度，请稍后重试" : "未能保存媒体服务器选择，请重试",
      type: savingProgress ? .info : .error)
  }

  private var mediaLibrariesPage: some View {
    section("媒体库与顺序") {
      catalogStatusRow("媒体库列表", state: mediaLibraries.settingsState) {
        mediaLibraries.restartEditingSession(forceRefresh: true)
      }
      if mediaLibraries.settingsState == .loaded, mediaLibraries.orderedLibraries.isEmpty {
        row("没有媒体库")
          .foregroundStyle(.secondary)
      }
      orderingToggle(focus: .mediaLibrariesOrdering)
      OrderableContentList(
        items: mediaLibraries.orderedLibraries,
        title: { mediaLibraries.hasMultipleServers && !$0.isFavorites ? "\($0.name) · \($0.server.name)" : $0.name },
        isEnabled: { mediaLibraries.isEnabled($0.id) },
        isOrdering: isOrderingContent,
        movingID: $movingContentID,
        onToggle: { library, enabled in mediaLibraries.setEnabled(enabled, for: library.id) },
        onReorder: { mediaLibraries.saveOrder($0) },
        focus: { .mediaLibrary($0.id) },
        focusedItem: $focusedItem
      )
      resetOrderButton(
        page: .mediaLibraries,
        isDefault: mediaLibraries.isDefaultOrder,
        focus: .mediaLibrariesResetOrder)
    }
    .task(id: mediaLibraries.editingSessionID) {
      await mediaLibraries.loadForSettings()
    }
  }

  // MARK: - 排序页公共按钮
  // 拿起一行时这些按钮都要禁用：上下滑动只负责移动那一行，焦点不能跳过来（见 `OrderableContentList`）。

  /// 操作和原因分行显示，较长的服务器配置提示也不会挤掉重试操作。
  private func retryStatusRow(_ title: String, reason: String, retry: @escaping () -> Void) -> some View {
    Button(action: retry) {
      VStack(alignment: .leading, spacing: 6) {
        row(title, value: "按下重试")
        Text(reason)
          .font(.callout)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  /// 目录加载中/失败的状态行；失败时可按，换会话编号交给页面任务重新请求。
  @ViewBuilder
  private func catalogStatusRow(
    _ title: String, state: SourceCatalogState, retry: @escaping () -> Void
  ) -> some View {
    switch state {
    case .loading:
      row(title, value: "正在加载…")
        .foregroundStyle(.secondary)
    case .failed(let reason):
      retryStatusRow(title, reason: reason, retry: retry)
        .disabled(movingContentID != nil)
    case .idle, .loaded:
      EmptyView()
    }
  }

  private func orderingToggle(focus: SystemSettingsFocus) -> some View {
    Button {
      isOrderingContent.toggle()
      movingContentID = nil
    } label: {
      row(isOrderingContent ? "完成" : "调整顺序")
    }
    .disabled(movingContentID != nil)
    .focused($focusedItem, equals: focus)
  }

  /// 只在排序模式下出现；已是默认顺序时不可按。
  @ViewBuilder
  private func resetOrderButton(
    page: SystemSettingsPage, isDefault: Bool, focus: SystemSettingsFocus
  ) -> some View {
    if isOrderingContent {
      Button {
        orderResetPage = page
      } label: {
        row("恢复默认顺序")
      }
      .disabled(isDefault || movingContentID != nil)
      .focused($focusedItem, equals: focus)
    }
  }

  private func openRecommendationPage() {
    isOrderingContent = false
    recommendViewModel.restartEditingSession()
    push(.recommendation)
  }

  private func openExploreContentPage() {
    isOrderingContent = false
    exploreContentSources.restartEditingSession()
    push(.exploreContent)
  }

  private func openMediaLibrariesPage() {
    isOrderingContent = false
    mediaLibraries.restartEditingSession()
    push(.mediaLibraries)
  }

  /// 确认后恢复默认顺序；按钮随即变为不可按，焦点移到列表第一行看结果。
  private func resetOrder(on page: SystemSettingsPage) {
    movingContentID = nil
    let target: SystemSettingsFocus
    switch page {
    case .recommendation:
      recommendViewModel.resetShelfOrder()
      guard let first = recommendViewModel.orderedShelves.first else { return }
      target = .recommendationShelf(first.id)
    case .exploreContent:
      exploreContentSources.resetSourceOrder()
      guard let first = exploreContentSources.availableSources.first else { return }
      target = .exploreSource(first.id)
    case .mediaLibraries:
      mediaLibraries.resetOrder()
      guard let first = mediaLibraries.orderedLibraries.first else { return }
      target = .mediaLibrary(first.id)
    default:
      return
    }
    moveFocus(to: target)
  }

  /// 其他页面请求打开的子页：补齐所属父页，再按手动进入的路径滑入目标页。
  private func consumePendingPage() {
    guard let page = pendingPage else { return }
    pendingPage = nil
    guard let targetRoute = SystemSettingsNavigation.pendingRoute(
      for: page, availability: settingsAvailability)
    else { return }
    navigationRevision += 1
    isOrderingContent = false
    movingContentID = nil
    clearingMemory = nil
    let parentRoute = Array(targetRoute.dropLast())
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      route = parentRoute
      displayedRoute = parentRoute
      pageOffsetDepth = parentRoute.count
    }
    if page == .recommendation {
      openRecommendationPage()
    } else if page == .exploreContent {
      openExploreContentPage()
    }
  }

  private var topShelfSelectionOptions: [TopShelfSelection] {
    TopShelfSelectionPolicy.options(
      saved: visibleTopShelfSelection,
      shelves: recommendViewModel.shelves
    ).filter { apiService.accessPolicy.canPublish($0) }
  }

  private var siteSelectionPage: some View {
    siteChoicePage(
      "资源搜索站点",
      selected: viewModel.defaultSearchSites,
      setSelection: { viewModel.defaultSearchSites = $0 },
      toggle: toggleDefaultSearchSite,
      allFocus: .allSites,
      siteFocus: { .site($0) }
    )
  }

  private var subtitleSiteSelectionPage: some View {
    siteChoicePage(
      "字幕搜索站点",
      selected: viewModel.defaultSubtitleSearchSites,
      setSelection: { viewModel.defaultSubtitleSearchSites = $0 },
      toggle: toggleDefaultSubtitleSearchSite,
      allFocus: .allSubtitleSites,
      siteFocus: { .subtitleSite($0) }
    )
  }

  private func siteChoicePage(
    _ title: String,
    selected: Set<Int>,
    setSelection: @escaping (Set<Int>) -> Void,
    toggle: @escaping (Int) -> Void,
    allFocus: SystemSettingsFocus,
    siteFocus: @escaping (Int) -> SystemSettingsFocus
  ) -> some View {
    section(title) {
      Button { setSelection([]) } label: {
        row("全部站点", value: selected.isEmpty ? "已选择" : nil)
      }
      .focused($focusedItem, equals: allFocus)

      if viewModel.isLoadingSites {
        row("站点状态", value: "正在加载…")
          .foregroundStyle(.secondary)
      } else if let siteLoadError = viewModel.siteLoadError {
        retryStatusRow("站点状态", reason: siteLoadError) {
          Task { await viewModel.loadSites() }
        }
      } else if viewModel.availableSites.isEmpty {
        row("站点状态", value: "暂无站点")
          .foregroundStyle(.secondary)
      }

      if viewModel.needsSiteSelection(selected) {
        row("指定站点不可用", value: "请重新选择站点").foregroundStyle(.orange)
      }
      let scope = viewModel.siteChoiceScope
      ForEach(scope.hiddenSelections(selected), id: \.id) { site in
        row(site.label, value: "已选择").foregroundStyle(.secondary)
      }
      if let visible = scope.visibleSelection(selected) {
        Button {
          setSelection(visible)
          let first = viewModel.availableSites.first { visible.contains($0.id) }
          moveFocus(to: first.map { siteFocus($0.id) } ?? allFocus)
        } label: {
          row("去掉不可用的站点", value: "保留 \(visible.count) 个")
        }
      }
      ForEach(viewModel.availableSites, id: \.id) { site in
        Button {
          toggle(site.id)
        } label: {
          row(site.name, value: selected.contains(site.id) ? "已选择" : nil)
        }
        .focused($focusedItem, equals: siteFocus(site.id))
      }
    }
  }

  private var mediaSourceSelectionPage: some View {
    section("默认搜索来源") {
      Button {
        viewModel.defaultMediaSearchSource = nil
      } label: {
        row(
          "默认",
          value: viewModel.defaultMediaSearchSource == nil ? "已选择" : nil
        )
      }
      .focused($focusedItem, equals: .defaultMediaSource)

      ForEach(mediaSources.options(including: viewModel.defaultMediaSearchSource)) { option in
        Button {
          viewModel.defaultMediaSearchSource = option.source
        } label: {
          row(
            option.title,
            value: viewModel.defaultMediaSearchSource == option.source ? "已选择" : nil
          )
        }
        .focused($focusedItem, equals: .mediaSource(option.source))
      }
    }
    .task { await mediaSources.load() }
  }

  private func filterPage(
    title: String,
    selectedRuleId: String?,
    onSelect: @escaping (String?) -> Void
  ) -> some View {
    section(title) {
      Button {
        onSelect(nil)
      } label: {
        row("不过滤", value: selectedRuleId == nil ? "已选择" : nil)
      }
      .focused($focusedItem, equals: filterNoneFocusTarget)

      ForEach(viewModel.customFilterRules, id: \.id) { rule in
        Button {
          onSelect(rule.id)
        } label: {
          row(rule.name, value: selectedRuleId == rule.id ? "已选择" : nil)
        }
        .focused($focusedItem, equals: filterRuleFocusTarget(rule.id))
      }
    }
  }

  /// 设备用不了上采样时右侧显示这一句，完整原因见 `upscaleUnavailableHint` 和聚焦说明。
  private var upscaleUnavailableShort: String {
    #if targetEnvironment(simulator)
    return "模拟器不支持"
    #else
    return "需要 tvOS 26"
    #endif
  }

  private var upscaleUnavailableHint: String {
    #if targetEnvironment(simulator)
    return "这一项只能在真机上用。"
    #else
    return "系统升级到 tvOS 26 就能用。"
    #endif
  }

  @ViewBuilder
  private func trackMenu<Value: Hashable & RawRepresentable>(
    _ title: String, _ path: WritableKeyPath<TrackSettings, Value>, values: [Value], focus: SystemSettingsFocus
  ) -> some View where Value.RawValue == String {
    if let hint = viewModel.trackSettingUnavailableHint {
      readOnlySettingRow(title, value: "暂不可用", focus: focus, accessibilityHint: hint)
    } else {
      Menu {
        Picker(title, selection: Binding(
          get: { viewModel.trackSettings[keyPath: path] },
          set: { viewModel.setTrackSetting(path, to: $0) }
        )) {
          ForEach(values, id: \.self) { value in
            Text(value.rawValue).tag(value)
          }
        }
        .pickerStyle(.inline)
      } label: {
        row(title, value: viewModel.trackSettings[keyPath: path].rawValue)
      }
      .menuOrder(.fixed)
      .focused($focusedItem, equals: focus)
    }
  }

  private func unavailableUpscaleRow(_ title: String, focus: SystemSettingsFocus) -> some View {
    readOnlySettingRow(title, value: upscaleUnavailableShort, focus: focus,
      accessibilityHint: focus.upscaleDescription(unavailableHint: upscaleUnavailableHint))
  }

  private func playbackToggle(_ title: String, isOn: Binding<Bool>, focus: SystemSettingsFocus) -> some View {
    Toggle(isOn: isOn) { SettingTitle(title, isShared: isShared(focus)) }
      .font(.body.bold())
      .focused($focusedItem, equals: focus)
  }

  private var upscaleModeMenu: some View {
    let tuning = viewModel.playbackTuning
    return Menu {
      Picker("处理方式", selection: $viewModel.playbackTuning.animeMode) {
        ForEach(PlaybackTuning.Animation.allCases, id: \.self) { mode in
          Text(mode == .off ? mode.title : "Anime4K · \(mode.title)").tag(mode)
        }
      }
      .pickerStyle(.inline)
      if tuning.animeMode != .off {
        Picker("模型大小", selection: $viewModel.playbackTuning.modelSize) {
          ForEach(PlaybackTuning.ModelSize.allCases, id: \.self) { size in
            Text(size.title).tag(size)
          }
        }
        .pickerStyle(.menu)
      }
    } label: {
      let value = tuning.animeMode == .off ? "标准" : "Anime4K · \(tuning.animeMode.title) · \(tuning.modelSize.title)"
      row("超分模式", value: value, isShared: isShared(.upscaleMode))
    }
    .menuOrder(.fixed)
    .focused($focusedItem, equals: .upscaleMode)
  }

  private var dolbyVisionMenu: some View {
    Menu {
      Toggle("HDR10+ 转杜比视界", isOn: $viewModel.playbackTuning.convertsHDR10PlusToDolbyVision)
      Toggle("P7 FEL 曲线增强", isOn: $viewModel.playbackTuning.foldsDolbyVisionFEL)
    } label: {
      row("杜比视界", value: viewModel.playbackTuning.dolbyVisionSummary, isShared: isShared(.dolbyVision))
    }
    .menuOrder(.fixed)
    .focused($focusedItem, equals: .dolbyVision)
  }

  @State private var streamDetection = TrialStreamClient.Detection.unknown

  private var playbackPage: some View {
    VStack(spacing: 38) {
      playbackSections(viewModel.playbackSettingSections)
      section("试看") {
        Button {
          Task {
            await apiService.sessionScope.episodeTrial.detectStreaming(refreshVersion: true)
          }
        } label: {
          row("边下边播", value: streamDetection.title)
        }
        .accessibilityHint("重新检测边下边播")
        .focused($focusedItem, equals: .trialStreaming)
        .onReceive(apiService.sessionScope.episodeTrial.$streamDetection.removeDuplicates()) { streamDetection = $0 }
      }
    }
  }

  private var playbackPreferencesPage: some View {
    titledPage("播放偏好") {
      playbackSections(viewModel.playbackPreferenceSections)
    }
  }

  private func playbackSections(_ groups: [SystemViewModel.PlaybackSettingSection]) -> some View {
    ForEach(groups) { group in
      section(group.title) {
        ForEach(group.rows, id: \.self) { item in
          playbackSettingRow(item)
        }
      }
    }
  }

  @ViewBuilder
  private func playbackSettingRow(_ item: SystemViewModel.PlaybackSettingRow) -> some View {
    switch item {
    case .versionRequirement:
      if apiService.playbackAvailability.isLibraryPermissionDenied {
        readOnlySettingRow("应用内播放", value: versionRequirementValue, focus: .inAppPlayback)
      } else {
        Button {
          Task { await viewModel.recheckBackendVersion() }
        } label: {
          row("应用内播放", value: versionRequirementValue, showsProgress: viewModel.isCheckingBackendVersion)
        }
        .accessibilityHint("重新检查 MoviePilot 版本")
        .focused($focusedItem, equals: .inAppPlayback)
      }
    case .inAppPlayback:
      Toggle(
        isOn: Binding(
          get: { viewModel.inAppPlaybackEnabled },
          set: { viewModel.inAppPlaybackEnabled = $0 }
        )
      ) {
        SettingTitle("应用内播放", isShared: isShared(.inAppPlayback))
      }
      .font(.body.bold())
      .focused($focusedItem, equals: .inAppPlayback)
    case .discSearchButton:
      DiscSearchModeMenu(
        title: "蓝光原盘查找按钮", coordinator: apiService.sessionScope.playbackCoordinator
      ) { value in
        row("蓝光原盘查找按钮", value: value, isShared: isShared(.discSearchButton))
      }
      .focused($focusedItem, equals: .discSearchButton)
    case .discMappings:
      if apiService.canRequestSuperUserEndpoints {
        let count = apiService.verifiedDiscSettings.mappings.count
        Button {
          showsDiscMappings = true
        } label: {
          row("蓝光目录映射", value: count == 0 ? "未添加" : "\(count) 条", showsDisclosure: true)
        }
        .focused($focusedItem, equals: .discMappings)
      } else {
        readOnlySettingRow("蓝光目录映射", value: "仅管理员可修改", focus: .discMappings)
      }
    case .upscaling:
      if UpscaleAvailability.isSupported {
        playbackToggle("超分辨率", isOn: $viewModel.playbackTuning.upscaling, focus: .upscaling)
      } else {
        unavailableUpscaleRow("超分辨率", focus: .upscaling)
      }
    case .upscaleMode:
      upscaleModeMenu
    case .preferAtmos:
      Menu {
        Picker("超分与全景声", selection: $viewModel.playbackTuning.preferAtmos) {
          Text("优先超分").tag(false)
          Text("优先全景声").tag(true)
        }
        .pickerStyle(.inline)
      } label: {
        row("超分与全景声", value: viewModel.playbackTuning.preferAtmos ? "优先全景声" : "优先超分",
          isShared: isShared(.preferAtmos))
      }
      .menuOrder(.fixed)
      .focused($focusedItem, equals: .preferAtmos)
    case .dolbyVision:
      dolbyVisionMenu
    case .readAhead:
      Menu {
        Picker("网络预读", selection: $viewModel.playbackTuning.readAhead) {
          ForEach(PlaybackTuning.ReadAhead.allCases, id: \.self) { option in
            Text(option.title).tag(option)
          }
        }
        .pickerStyle(.inline)
      } label: {
        row("网络预读", value: viewModel.playbackTuning.readAhead.title, isShared: isShared(.readAhead))
      }
      .menuOrder(.fixed)
      .focused($focusedItem, equals: .readAhead)
    case .nativeVideoFrameRecovery:
      playbackToggle("画面冻结时自动恢复", isOn: $viewModel.playbackTuning.nativeVideoFrameRecovery,
        focus: .nativeVideoFrameRecovery)
    case .fastStart:
      playbackToggle("快速起播和续播", isOn: $viewModel.playbackTuning.fastStart, focus: .fastStart)
    case .losslessSurroundAudio:
      Toggle(
        isOn: Binding(
          get: { viewModel.losslessSurroundAudio },
          set: { viewModel.losslessSurroundAudio = $0 }
        )
      ) {
        SettingTitle("无损环绕声", isShared: isShared(.losslessSurroundAudio))
      }
      .font(.body.bold())
      .focused($focusedItem, equals: .losslessSurroundAudio)
    case .audioLanguage:
      trackMenu("首选音频语言", \.audio, values: TrackSettings.Audio.allCases, focus: .audioLanguage)
    case .subtitleLanguage:
      trackMenu("首选字幕语言", \.subtitle, values: TrackSettings.Subtitle.allCases, focus: .subtitleLanguage)
    case .subtitleMode:
      trackMenu("字幕模式", \.mode, values: TrackSettings.Mode.allCases, focus: .subtitleMode)
    case .defaultTextStyle:
      if !apiService.accountData.hasPreferenceAccount {
        readOnlySettingRow(
          "默认文本样式", value: "暂不可用", focus: .defaultTextStyle,
          accessibilityHint: "账号信息恢复后才能修改")
      } else {
        SubtitleStyleMenu(
          title: "默认文本样式", selection: viewModel.trackSettings.defaultTextStyle,
          supportsEmbedded: true, select: viewModel.selectDefaultTextStyle
        ) { name in
          row("默认文本样式", value: name)
        }
        .focused($focusedItem, equals: .defaultTextStyle)
      }
    case .skip(let kind):
      if let hint = viewModel.trackSettingUnavailableHint {
        readOnlySettingRow(kind.settingTitle, value: "暂不可用", focus: .skip(kind), accessibilityHint: hint)
      } else {
        Menu {
          Picker(kind.settingTitle, selection: Binding(
            get: { viewModel.skipMode(kind) },
            set: { mode in
              if !viewModel.setSkipMode(mode, for: kind) {
                notificationManager.show(message: "未能保存播放偏好，请稍后重试", type: .error)
              }
            }
          )) {
            ForEach(PlaybackSkipMode.allCases, id: \.self) { mode in
              Text(mode.title).tag(mode)
            }
          }
          .pickerStyle(.inline)
        } label: {
          row(kind.settingTitle, value: viewModel.skipMode(kind).title)
        }
        .menuOrder(.fixed)
        .focused($focusedItem, equals: .skip(kind))
      }
    case .clearMemory:
      if !apiService.accountData.hasPreferenceAccount {
        readOnlySettingRow(
          "清除播放记忆", value: "暂不可用", focus: .clearMemory,
          accessibilityHint: "账号信息恢复后才能清除")
      } else {
        Button {
          clearingMemory = apiService.sessionSnapshot()
        } label: {
          row("清除播放记忆")
        }
        .focused($focusedItem, equals: .clearMemory)
      }
    case .moviePilotOnly:
      Toggle(
        isOn: Binding(
          get: { viewModel.moviePilotOnly },
          set: { viewModel.moviePilotOnly = $0 }
        )
      ) {
        SettingTitle("只使用 MoviePilot 播放", isShared: isShared(.moviePilotOnly))
      }
      .font(.body.bold())
      .focused($focusedItem, equals: .moviePilotOnly)
    #if MPTV_YOUTUBE_IN_APP
    case .forceYouTubeApp:
      playbackToggle("用 YouTube App 看预告片", isOn: $forceYouTubeApp, focus: .forceYouTubeApp)
    #endif
    #if DEBUG || TESTING
    case .discScanDiagnostics:
      playbackToggle("显示蓝光扫描", isOn: $discScanDiagnostics, focus: .discScanDiagnostics)
    case .nativeVideoFrameDiagnostics:
      playbackToggle("原生视频帧诊断", isOn: $nativeVideoFrameDiagnostics, focus: .nativeVideoFrameDiagnostics)
    #endif
    }
  }

  private var memoryOptimizationPage: some View {
    section("内存优化") {
      ForEach(MemoryOptimizationMode.allCases) { mode in
        Button {
          memoryOptimization.mode = mode
        } label: {
          row(
            memoryOptimizationTitle(for: mode),
            value: memoryOptimization.mode == mode ? "已选择" : nil
          )
        }
        .accessibilityAddTraits(memoryOptimization.mode == mode ? .isSelected : [])
        .focused($focusedItem, equals: .memoryOptimizationMode(mode))
      }
    }
  }

  private func memoryOptimizationTitle(for mode: MemoryOptimizationMode) -> String {
    guard mode == .automatic else { return mode.title }
    return "自动（\(memoryOptimization.automaticIsEnabled(using: apiService) ? "开启" : "关闭")）"
  }

  private var versionRequirementValue: String {
    if apiService.playbackAvailability.isLibraryPermissionDenied { return "缺少权限" }
    if viewModel.isCheckingBackendVersion { return "正在检查…" }
    if viewModel.backendVersionCheckFailed { return "检查失败，按下重试" }
    if !apiService.playbackAvailability.allowsLibraryAccess && apiService.playbackAvailability.isVersionSupported {
      return "待确认权限"
    }
    return Self.backendVersionRequirement(apiService.playbackAvailability.minimumVersion)
  }

  private var playbackVersionRequirement: (summary: String, detail: String) {
    apiService.playbackAvailability.versionRequirementText(rawVersion: apiService.settings?.BACKEND_VERSION)
  }

  /// 分组标题都不是页名的子页，在最上面写页名。
  private func titledPage<Content: View>(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 38) {
      Text(title)
        .font(.headline)
        .padding(.leading, 16)
        .accessibilityAddTraits(.isHeader)
      content()
    }
  }

  private func section<Content: View>(
    _ title: String?,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading) {
      if let title, !title.isEmpty {
        Text(title)
          .font(.callout)
          .foregroundStyle(.secondary)
          .padding(.leading, 16)
      }
      VStack() {
        content()
          .padding(.horizontal, 10)
      }
    }
  }

  /// 现在不能切换的开关：一行只读设置，右侧写清原因，仍可聚焦，聚焦时左侧的说明照常显示。
  /// 不用禁用的 Toggle：tvOS 上它拿不到焦点，样子也和可用时差不多，看不出区别。
  private func readOnlySettingRow(
    _ title: String,
    value: String,
    focus: SystemSettingsFocus,
    accessibilityHint: String? = nil
  ) -> some View {
    Button {} label: {
      row(title, value: value)
    }
    .focused($focusedItem, equals: focus)
    .accessibilityHint(accessibilityHint.map(Text.init) ?? Text(verbatim: ""))
  }

  /// 后端版本不够、开关不会生效的设置：右侧写需要的 MoviePilot 版本，聚焦时左侧仍说明这一项是做什么的。
  private func backendVersionGatedRow(
    _ title: String,
    minimumVersion: String,
    focus: SystemSettingsFocus
  ) -> some View {
    readOnlySettingRow(title, value: Self.backendVersionRequirement(minimumVersion), focus: focus)
  }

  private static func backendVersionRequirement(_ minimumVersion: String) -> String {
    "需要 MoviePilot \(minimumVersion)"
  }

  private func row(
    _ title: String,
    value: String? = nil,
    isShared: Bool = false,
    showsProgress: Bool = false,
    showsDisclosure: Bool = false
  ) -> some View {
    row(title, isShared: isShared, showsProgress: showsProgress, showsDisclosure: showsDisclosure) {
      if let value { Text(value) }
    }
  }

  /// 右侧内容由调用方给视图。站点名、规则名这类动态长标题和右侧「已选择」同优先级，
  /// SwiftUI 先给短状态分宽、只截断标题。
  private func row<Value: View>(
    _ title: String,
    isShared: Bool = false,
    showsProgress: Bool = false,
    showsDisclosure: Bool = false,
    @ViewBuilder value: () -> Value
  ) -> some View {
    HStack {
      SettingTitle(title, isShared: isShared)
        .font(.body.bold())

      Spacer()

      HStack(spacing: 8) {
        if showsProgress {
          LoadingIcon(systemImage: AppSymbol.loading, isLoading: true)
        }

        value()
          .font(.body.bold())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .multilineTextAlignment(.trailing)
          .truncationMode(.middle)

        if showsDisclosure {
          Image(systemName: AppSymbol.disclosure)
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private func staticRow(_ title: String, _ value: String) -> some View {
    HStack {
      Text(title)
      Spacer()
      Text(value)
        .foregroundStyle(.secondary)
    }
    .font(.body.bold())
    .lineLimit(1)
  }

  private func push(_ page: SystemSettingsPage) {
    navigationRevision += 1
    let nextRoute = route + [page]
    updateRoute(nextRoute, displayedRoute: nextRoute, focusing: firstItem(on: page))

    withAnimation(.easeInOut(duration: Self.pageAnimationDuration)) {
      pageOffsetDepth = nextRoute.count
    }
  }

  private func pop() {
    guard !route.isEmpty else { return }
    isOrderingContent = false
    movingContentID = nil
    clearingMemory = nil

    navigationRevision += 1
    let revision = navigationRevision
    let previousRoute = route
    let poppedPage = route.last ?? .root
    let nextRoute = route.contains(.librarySettings) && !canConfigureLibraryPage ? [] : Array(route.dropLast())
    updateRoute(
      nextRoute, displayedRoute: previousRoute,
      focusing: itemAfterPop(from: poppedPage, to: nextRoute.last ?? .root))

    withAnimation(.easeInOut(duration: Self.pageAnimationDuration)) {
      pageOffsetDepth = nextRoute.count
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + Self.pageAnimationDuration + 0.01) {
      guard navigationRevision == revision else { return }
      displayedRoute = nextRoute
    }
  }

  /// 返回上一页后焦点落在哪一行：进入那个子页的行。
  private func itemAfterPop(from poppedPage: SystemSettingsPage, to page: SystemSettingsPage) -> SystemSettingsFocus {
    SystemSettingsNavigation.focusAfterPop(from: poppedPage, to: page, availability: settingsAvailability)
      ?? firstItem(on: page)
  }

  private func firstItem(on page: SystemSettingsPage) -> SystemSettingsFocus {
    if let staticTarget = SystemSettingsNavigation.firstFocus(
      on: page, availability: settingsAvailability,
      firstLibraryID: page == .libraryRecognition ? mediaLibraries.orderedLibraries.first?.id : nil) {
      return staticTarget
    }

    let target: SystemSettingsFocus
    switch page {
    case .connection:
      target = viewModel.plaintextPermission.canRevoke ? .revokePlaintext : .logout
    case .accounts:
      let account = accountBook?.currentAccount ?? accountBook?.accounts.first
      target = account.map { .account($0.id) } ?? .addAccount
    case .changelog:
      target = AppChangelog.latest.map { .changelogVersion($0.version) } ?? .changelog
    case .licenses:
      target = ThirdPartyNotices.all.first.map { .license($0.id) } ?? .licenses
    case .memoryOptimization:
      target = .memoryOptimizationMode(memoryOptimization.mode)
    case .topShelfSelection:
      target = visibleTopShelfSelection == nil ? .topShelfDisabled
        : (visibleTopShelfSelection?.exploration == nil ? .topShelfModeRecommendation : .topShelfModeExplore)
    case .topShelfRecommendations:
      target = visibleTopShelfSelection.flatMap { $0.exploration == nil ? .topShelfSource($0.shelfID) : nil }
        ?? topShelfSelectionOptions.first.map { .topShelfSource($0.shelfID) } ?? .topShelfModeRecommendation
    case .topShelfExploreSources:
      target = .topShelfExploreSourceOption(topShelfExplore.selectedSource.id)
    case .topShelfExploreField(let id):
      target = topShelfExplore.settingsFields.first(where: { $0.id == id }).map {
        .topShelfExploreOption($0.kind == .multiChoice ? .null : $0.value.wrappedValue)
      } ?? .topShelfExploreSource
    case .root, .librarySettings, .liveTV, .displayAndPages, .detail, .search, .about, .advanced,
      .mediaSourceSelection, .siteSelection, .subtitleSiteSelection, .hardFilter, .softFilter,
      .topShelfExplore, .recommendation, .exploreContent, .libraryRecognition, .mediaServers, .mediaLibraries, .playback,
      .playbackPreferences, .logs:
      target = .accounts
    }

    return target
  }

  private var filterNoneFocusTarget: SystemSettingsFocus {
    switch route.last {
    case .softFilter:
      return .softFilterNone
    case .root, .connection, .accounts, .librarySettings, .liveTV, .displayAndPages, .detail, .search, .about,
      .advanced, .changelog, .licenses, .logs, .mediaSourceSelection, .memoryOptimization,
      .siteSelection, .subtitleSiteSelection, .hardFilter, .playback, .playbackPreferences,
      .recommendation, .exploreContent, .libraryRecognition, .mediaServers, .mediaLibraries,
      .topShelfSelection, .topShelfRecommendations, .topShelfExplore,
      .topShelfExploreSources, .topShelfExploreField, .none:
      return .hardFilterNone
    }
  }

  private func filterRuleFocusTarget(_ ruleId: String) -> SystemSettingsFocus {
    switch route.last {
    case .softFilter:
      return .softFilterRule(ruleId)
    case .root, .connection, .accounts, .librarySettings, .liveTV, .displayAndPages, .detail, .search, .about,
      .advanced, .changelog, .licenses, .logs, .mediaSourceSelection, .memoryOptimization,
      .siteSelection, .subtitleSiteSelection, .hardFilter, .playback, .playbackPreferences,
      .recommendation, .exploreContent, .libraryRecognition, .mediaServers, .mediaLibraries,
      .topShelfSelection, .topShelfRecommendations, .topShelfExplore,
      .topShelfExploreSources, .topShelfExploreField, .none:
      return .hardFilterRule(ruleId)
    }
  }

  private func updateRoute(
    _ nextRoute: [SystemSettingsPage],
    displayedRoute nextDisplayedRoute: [SystemSettingsPage],
    focusing target: SystemSettingsFocus? = nil
  ) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      route = nextRoute
      displayedRoute = nextDisplayedRoute
      // 左侧和页面一起换，不等焦点落定，图标只切换一次。
      if let target { moveFocus(to: target) }
    }
  }

  private func moveFocus(to target: SystemSettingsFocus) {
    previewedItem = target
    DispatchQueue.main.async { focusedItem = target }
  }

  private func presentUpdateNoticeIfNeeded() {
    guard isSelected, updateNotice == nil else { return }
    guard let entry = AppChangelog.pendingUpdate(appVersion: viewModel.appVersion) else { return }
    updateNotice = entry
  }

  private func toggleDefaultSearchSite(_ siteId: Int) {
    var selectedSites = viewModel.defaultSearchSites

    if selectedSites.contains(siteId) {
      selectedSites.remove(siteId)
    } else {
      selectedSites.insert(siteId)
    }

    viewModel.defaultSearchSites = selectedSites
  }

  private func toggleDefaultSubtitleSearchSite(_ siteId: Int) {
    var selectedSites = viewModel.defaultSubtitleSearchSites
    if selectedSites.contains(siteId) {
      selectedSites.remove(siteId)
    } else {
      selectedSites.insert(siteId)
    }
    viewModel.defaultSubtitleSearchSites = selectedSites
  }

  /// 所有账号共用一份的设置，名称后加图标，左侧说明最后再写一句；其余设置都是当前账号自己的。
  /// 只有一个账号，或现在不能改时不标。
  private func isShared(_ item: SystemSettingsFocus) -> Bool {
    item.showsSharedIndicator(
      accountCount: accountBook?.accounts.count ?? 0,
      tmdbDetailSupported: apiService.supportsTMDBRecognitionReporting,
      playbackSupported: viewModel.backendSupportsInAppPlayback,
      upscaleSupported: UpscaleAvailability.isSupported)
  }

  // 日志卡片没有绑定设置行焦点，只有导出弹窗可以在按钮失焦后继续显示这条说明。
  private var showsLogExportHint: Bool {
    if case .logExport = selectedDetail { return true }
    return focusedItem == .logExport
  }

  private func previewText(for page: SystemSettingsPage, focusedItem: SystemSettingsFocus?) -> String? {
    let description = previewDescription(for: page, focusedItem: focusedItem)
    guard let focusedItem, focusedItem != .mediaServers, isShared(focusedItem) else { return description }
    return (description ?? "") + "所有账号共用这项设置。"
  }

  /// 名称能看懂的设置不写说明，只给名称说不清或打开后有代价的设置写一句。
  /// 按行匹配，不看所在页面：把一行挪到别的子页时说明跟着走。
  private func previewDescription(
    for page: SystemSettingsPage,
    focusedItem: SystemSettingsFocus?
  ) -> String? {
    guard let focusedItem else { return pageDescription(for: page) }
    switch focusedItem {
    case .accounts:
      return "每个账号有自己的搜索记录和大部分设置。"
    case .playbackSettings:
      guard viewModel.backendSupportsInAppPlayback else { return playbackVersionRequirement.detail }
      // 应用内播放关着时子页只有这个开关，没有带标题的分组，不列其他内容。
      return SystemSettingsNavigation.joinedList(viewModel.playbackSettingSections.compactMap(\.title))
    case .playbackPreferences, .librarySettings, .displayAndPages, .detailSettings, .searchSettings, .about:
      return SystemSettingsNavigation.rootCategorySummary(for: focusedItem, availability: settingsAvailability)
    case .memoryOptimization:
      return pageDescription(for: .memoryOptimization)
    case .autoRecognizeLibraryItems where !canConfigureMediaLibraries:
      return "最近添加和继续观看的影片缺少影视信息时，按片名自动查找。"
    case .autoRecognizeLibraryItems:
      return "自动为媒体库的影片找到影视信息，并补上缺少的海报。"
    case .libraryFolder:
      return "自动为这个库的影片找到影视信息，并补上缺少的海报。"
    case .showIndependentVideos:
      return "显示既不是电影也不是剧集的视频，比如演唱会、家庭录像。仅支持 Emby 和 Jellyfin。"
    case .mediaServers, .mediaServer:
      return pageDescription(for: .mediaServers)
    case .allMediaServers:
      return "以后新增的服务器也会启用。"
    case .noMediaServers:
      return "只用一两台时，先全部关闭，再打开常用的。以后新增的服务器默认关闭。"
    case .showContinueWatching:
      return "关闭后仍会记录播放进度。"
    case .defaultLibraryDetail:
      return "从媒体库点开影片时，不跳转到 TMDB 详情页。"
    case .legacyRecognition:
      return "影片缺少影视信息时，按片名自动查找。"
    case .focusEmphasis:
      return "给选中的卡片加一圈白边。"
    case .firstUseGuide:
      return "重新选择媒体服务器、蓝光原盘查找和详情页。"
    case .preloadTMDBDetails:
      return "从豆瓣、Bangumi 或 AniList 切换到 TMDB 详情页时更快。"
    case .simplifySingleSeason:
      return "只有一季的电视剧，在详情页顶部就能直接订阅。"
    case .defaultOpenTMDBDetail:
      return "豆瓣、Bangumi 和 AniList 的影片也直接打开 TMDB 详情页。"
    case .doubanCommentsInDetail, .doubanRecommendationsInDetail:
      return "在 TMDB 详情页也显示。"
    case .autoSearch:
      return "只影响在 TV 端新增的订阅。"
    case .episodeTrialRule:
      return "试看一集时使用的站点、规则组和下载设置。"
    case .trialStreaming:
      return streamDetection.detail
    case .liveTVSettings, .liveTVSource:
      return "填写 M3U 播放列表，或者连接 Emby、Dispatcharr，就能在「直播」页看电视频道。"
    case .mediaSourceSelection:
      return pageDescription(for: .mediaSourceSelection)
    case .siteSelection:
      return pageDescription(for: .siteSelection)
    case .subtitleSiteSelection:
      return pageDescription(for: .subtitleSiteSelection)
    case .hardFilter:
      return pageDescription(for: .hardFilter)
    case .softFilter:
      return pageDescription(for: .softFilter)
    case .logs:
      return pageDescription(for: .logs)
    case .advanced:
      return "平时不用改，翻页卡顿或播放出问题时再调整。"
    case .hardFilterRule(let ruleId), .softFilterRule(let ruleId):
      return filterRulePreviewDescription(for: ruleId)
    case .logExport where showsLogExportHint:
      return "导出当前筛选范围内的全部日志。请只在可信局域网内共享。"
    case .license(let id):
      return ThirdPartyNotices.all.first { $0.id == id }?.details.first
    case .audioLanguage where viewModel.trackSettingUnavailableHint != nil,
      .subtitleLanguage where viewModel.trackSettingUnavailableHint != nil,
      .subtitleMode where viewModel.trackSettingUnavailableHint != nil:
      return viewModel.trackSettingUnavailableHint
    case .inAppPlayback:
      guard viewModel.backendSupportsInAppPlayback else {
        if apiService.playbackAvailability.isLibraryPermissionDenied {
          return playbackVersionRequirement.detail
        }
        return playbackVersionRequirement.detail + "按一下重新检查。"
      }
      return viewModel.inAppPlaybackDescription
    case .upscaling, .upscaleMode, .preferAtmos:
      return focusedItem.upscaleDescription(unavailableHint: UpscaleAvailability.isSupported ? nil : upscaleUnavailableHint)
    case .dolbyVision:
      return "电视支持杜比视界、但不支持 HDR10+ 时，可以试试转换。“P7 FEL”只对部分蓝光原盘有用，起播可能变慢。下次播放生效。"
    case .readAhead:
      return "提前多下载一段，网速不稳时不容易卡。会多占流量和空间，下次播放生效。"
    case .nativeVideoFrameRecovery:
      return "画面卡住、进度还在走时，自动恢复播放，可能会短暂停顿。下次播放生效。"
    case .fastStart:
      return "缩短起播和跳转的等待。如果反而变慢或卡顿，可以关闭。"
    #if DEBUG || TESTING
    case .nativeVideoFrameDiagnostics:
      return "下次播放时，对原生解码的 SDR 视频额外采样，记录解码帧输出停顿和恢复。此选项只记录日志，自动恢复需单独开启。"
    case .discScanDiagnostics:
      return "下次打开播放器时，若有蓝光扫描结果，在下方面板显示跳过的播放列表和扫描中止原因。"
    #endif
    case .losslessSurroundAudio:
      return "蓝光音轨按无损多声道播放，需要功放或支持 eARC 的回音壁。只支持 ARC 时会变成双声道。"
    case .audioLanguage, .subtitleLanguage:
      return "手动选过的影片会沿用上次的选择。"
    case .subtitleMode:
      return "“仅强制”只在外语对白等片段显示翻译。"
    case .defaultTextStyle:
      return "“字幕自带样式”会保留字幕的字体、排版和特效。"
    case .skip(let kind):
      if let hint = viewModel.trackSettingUnavailableHint { return hint }
      return kind == .intro
        ? "手动时，出现提示后连按两下播放键跳过。单部剧可以在播放器的「…」里另外设置。"
        : "手动时，出现提示后连按两下播放键看下一集。自动切换可能错过彩蛋，关闭后播完仍可连播。单部剧可以在播放器的「…」里另外设置。"
    case .clearMemory:
      guard apiService.accountData.hasPreferenceAccount else { return "账号信息恢复后才能清除。" }
      return "清除每部影片选过的音轨、字幕和版本等，不影响播放进度。记忆只存在本机，空间不足时可能被系统清理。"
    case .discSearchButton:
      return "有些蓝光原盘不在媒体库里，可以在播放选项中手动查找。选“自动”时，有媒体库经 MoviePilot 播放才显示。选“关”不影响已经找到的原盘。"
    case .discMappings:
      if viewModel.moviePilotOnly, apiService.backendVersion.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion) {
        return "开着“只使用 MoviePilot 播放”时不生效，已有映射会保留。"
      }
      let text = "蓝光原盘找不到或播错时才需要设置，只用于直连 Emby。"
      return apiService.canRequestSuperUserEndpoints ? text : text + "请切换到管理员账号修改，改好后当前账号也能用。"
    case .moviePilotOnly:
      return "Emby 影片播放不正常时，可以打开试试。打开后看不到媒体库自带的预告片和花絮，重启 App 后生效。"
    #if MPTV_YOUTUBE_IN_APP
    case .forceYouTubeApp:
      return "只对 YouTube 预告片有效，媒体库自带的预告片和花絮不受影响。"
    #endif
    case .memoryOptimizationMode(.automatic):
      return "能在应用内播放时关闭，滚动更流畅；其他情况下开启，节省内存。"
    case .memoryOptimizationMode(.disabled):
      return "滚动更流畅，但占用更多内存。"
    case .logout where page == .accounts:
      return "退出后，再次使用要输入密码。"
    case .removeCurrentAccount:
      return "删除这个账号在这台 Apple TV 上的数据。"
    default:
      return pageDescription(for: page)
    }
  }

  /// 首页入口和对应子页共用的说明。
  private func pageDescription(for page: SystemSettingsPage) -> String? {
    switch page {
    case .mediaSourceSelection:
      return "只影响 TV 端。选“默认”时，使用 MoviePilot 的设置。"
    case .siteSelection, .subtitleSiteSelection:
      return "只影响 TV 端。"
    case .hardFilter:
      return "隐藏不符合规则的搜索结果。（只影响 TV 端）"
    case .softFilter:
      return "把不符合规则的搜索结果变灰，排到最后。（只影响 TV 端）"
    case .memoryOptimization:
      return "减少内存占用，往回翻时图片可能要重新加载。"
    case .logs:
      return "最长保留 7 天。"
    case .mediaServers:
      return "关闭的服务器不再用于浏览和播放。同一 MoviePilot 的账号共用这份选择。"
    case .libraryRecognition:
      return "关闭后仍可在媒体库详情中手动选择 TMDB。"
    case .recommendation, .exploreContent, .mediaLibraries:
      return isOrderingContent ? "按一下拿起一行，上下滑动移动，再按一下放下。" : nil
    case .root, .accounts, .connection, .librarySettings, .liveTV, .displayAndPages, .detail, .search, .about,
      .advanced, .playback, .playbackPreferences, .changelog, .licenses,
      .topShelfSelection, .topShelfRecommendations, .topShelfExplore, .topShelfExploreSources, .topShelfExploreField:
      return nil
    }
  }

  private func filterRulePreviewDescription(for ruleId: String) -> String {
    guard let rule = viewModel.customFilterRules.first(where: { $0.id == ruleId }) else {
      return "规则未加载"
    }

    return SystemFilterRulePreview.summary(for: rule) ?? "该规则没有附加过滤条件。"
  }

  private var selectedHardFilterTitle: String {
    selectedFilterTitle(ruleId: viewModel.selectedHardFilterRuleId)
  }

  private var selectedSoftFilterTitle: String {
    selectedFilterTitle(ruleId: viewModel.selectedSoftFilterRuleId)
  }

  private func selectedFilterTitle(ruleId: String?) -> String {
    guard let ruleId else { return "不过滤" }
    return viewModel.customFilterRules.first(where: { $0.id == ruleId })?.name ?? "规则未加载"
  }

  private var siteButtonLabel: String {
    viewModel.siteChoiceLabel(viewModel.defaultSearchSites)
  }

  private var subtitleSiteButtonLabel: String {
    viewModel.siteChoiceLabel(viewModel.defaultSubtitleSearchSites)
  }

  private var mediaSourceButtonLabel: String {
    viewModel.defaultMediaSearchSource.map(mediaSources.title(for:)) ?? "默认"
  }

}

private enum SystemSettingsDetailItem: Identifiable {
  case changelog(AppChangelogEntry)
  case license(ThirdPartyNotice)
  case log(LogRecord)
  case logExport(LogExportServer)

  var id: String {
    switch self {
    case .changelog(let entry):
      return "changelog-\(entry.id)"
    case .license(let notice):
      return "license-\(notice.id)"
    case .log(let record):
      return "log-\(record.id.uuidString)"
    case .logExport(let server):
      return "log-export-\(server.id)"
    }
  }
}

enum SystemSettingsPage: Hashable {
  case root
  case connection
  case accounts
  case librarySettings
  case liveTV
  case displayAndPages
  case detail
  case search
  case about
  case advanced
  case changelog
  case licenses
  case logs
  case mediaSourceSelection
  case memoryOptimization
  case siteSelection
  case subtitleSiteSelection
  case hardFilter
  case softFilter
  case recommendation
  case exploreContent
  case libraryRecognition
  case mediaServers
  case mediaLibraries
  case topShelfSelection
  case topShelfRecommendations
  case topShelfExplore
  case topShelfExploreSources
  case topShelfExploreField(String)
  case playback
  case playbackPreferences
}

struct SystemSettingsAvailability: Equatable {
  var hasCurrentAccount: Bool
  var canConfigureTopShelf: Bool
  var canConfigureMediaLibraries: Bool
  var canConfigureLibraryRecognition: Bool
  var canConfigureRecommendations: Bool
  var canConfigureExplore: Bool
  var canViewDetails: Bool
  var canSearchMedia: Bool
  var canConfigureSearch: Bool
  var canConfigureCustomFilters: Bool
  var canConfigureSearchHistory: Bool
  var canConfigureSubscriptions: Bool
  var canConfigureEpisodeTrial: Bool
  var hasPlaybackPreferences: Bool
  var canConfigureLibraryPage = true

  /// 搜索记录要有搜索权限才显示，不会单独出现，不用另外判断。
  var canConfigureSearchPage: Bool {
    canSearchMedia || canConfigureSearch || canConfigureSubscriptions
  }
}

/// 设置页的纯路由与焦点解析规则：把依赖权限的落点、返回焦点和入口摘要抽出来，方便直接验证。
enum SystemSettingsNavigation {
  static func afterRemovingServer(_ name: String, available: [String], unavailable: [String]) -> SystemSettingsFocus {
    let neighbor = HomeRowFocus.neighbor(of: name, from: unavailable, in: unavailable.filter { $0 != name })
    return (neighbor ?? available.last).map(SystemSettingsFocus.mediaServer) ?? .noMediaServers
  }

  static func pendingRoute(
    for page: SystemSettingsPage,
    availability: SystemSettingsAvailability
  ) -> [SystemSettingsPage]? {
    switch page {
    case .recommendation where availability.canConfigureRecommendations:
      return [.displayAndPages, .recommendation]
    case .exploreContent where availability.canConfigureExplore:
      return [.displayAndPages, .exploreContent]
    default:
      return nil
    }
  }

  static func firstFocus(
    on page: SystemSettingsPage,
    availability: SystemSettingsAvailability, firstLibraryID: String? = nil
  ) -> SystemSettingsFocus? {
    switch page {
    case .root:
      return availability.hasCurrentAccount ? .accounts : .connection
    case .librarySettings:
      return .showContinueWatching
    case .displayAndPages:
      if availability.canConfigureRecommendations { return .recommendation }
      if availability.canConfigureExplore { return .exploreContent }
      return .focusEmphasis
    case .liveTV:
      return .showsLiveTVPage
    case .detail:
      return .defaultOpenTMDBDetail
    case .search:
      if availability.canSearchMedia { return .mediaSourceSelection }
      if availability.canConfigureSearch { return .siteSelection }
      return .autoSearch
    case .about:
      return .appInfo
    case .mediaSourceSelection:
      return .defaultMediaSource
    case .siteSelection:
      return .allSites
    case .subtitleSiteSelection:
      return .allSubtitleSites
    case .hardFilter:
      return .hardFilterNone
    case .softFilter:
      return .softFilterNone
    case .topShelfExplore:
      return .topShelfExploreSource
    case .recommendation:
      return .recommendationOrdering
    case .exploreContent:
      return .exploreContentOrdering
    case .libraryRecognition:
      if availability.canConfigureMediaLibraries, let firstLibraryID { return .libraryFolder(firstLibraryID) }
      return .legacyRecognition
    case .mediaServers:
      return .allMediaServers
    case .mediaLibraries:
      return .mediaLibrariesOrdering
    case .playback:
      return .inAppPlayback
    case .logs:
      return .logRecording
    case .playbackPreferences:
      return .audioLanguage
    case .advanced:
      return .memoryOptimization
    case .connection, .accounts, .changelog, .licenses, .memoryOptimization,
      .topShelfSelection, .topShelfRecommendations, .topShelfExploreSources, .topShelfExploreField:
      return nil
    }
  }

  static func focusAfterPop(
    from poppedPage: SystemSettingsPage,
    to destination: SystemSettingsPage,
    availability: SystemSettingsAvailability
  ) -> SystemSettingsFocus? {
    switch destination {
    case .root:
      switch poppedPage {
      case .connection, .root, .accounts:
        return availability.hasCurrentAccount ? .accounts : .connection
      case .topShelfSelection, .topShelfRecommendations, .topShelfExplore,
        .topShelfExploreSources, .topShelfExploreField:
        return availability.canConfigureTopShelf ? .topShelfRecommendation : firstFocus(on: .root, availability: availability)
      case .playback:
        return .playbackSettings
      case .playbackPreferences:
        return availability.hasPlaybackPreferences ? .playbackPreferences : .playbackSettings
      case .librarySettings, .libraryRecognition, .mediaServers, .mediaLibraries:
        return availability.canConfigureLibraryPage ? .librarySettings : firstFocus(on: .root, availability: availability)
      case .liveTV:
        return .liveTVSettings
      case .displayAndPages, .recommendation, .exploreContent:
        return .displayAndPages
      case .detail:
        return availability.canViewDetails ? .detailSettings : firstFocus(on: .root, availability: availability)
      case .search, .mediaSourceSelection, .siteSelection, .subtitleSiteSelection, .hardFilter, .softFilter:
        return availability.canConfigureSearchPage ? .searchSettings : firstFocus(on: .root, availability: availability)
      case .about, .advanced, .memoryOptimization, .changelog, .licenses, .logs:
        return .about
      }
    case .librarySettings:
      switch poppedPage {
      case .libraryRecognition where availability.canConfigureLibraryRecognition:
        return .autoRecognizeLibraryItems
      case .mediaServers where availability.canConfigureLibraryPage:
        return .mediaServers
      case .mediaLibraries where availability.canConfigureMediaLibraries:
        return .mediaLibraries
      default:
        return firstFocus(on: .librarySettings, availability: availability)
      }
    case .displayAndPages:
      switch poppedPage {
      case .recommendation where availability.canConfigureRecommendations:
        return .recommendation
      case .exploreContent where availability.canConfigureExplore:
        return .exploreContent
      default:
        return firstFocus(on: .displayAndPages, availability: availability)
      }
    case .search:
      switch poppedPage {
      case .mediaSourceSelection where availability.canSearchMedia:
        return .mediaSourceSelection
      case .siteSelection where availability.canConfigureSearch:
        return .siteSelection
      case .subtitleSiteSelection where availability.canConfigureSearch:
        return .subtitleSiteSelection
      case .hardFilter where availability.canConfigureCustomFilters:
        return .hardFilter
      case .softFilter where availability.canConfigureCustomFilters:
        return .softFilter
      default:
        return firstFocus(on: .search, availability: availability)
      }
    case .about:
      switch poppedPage {
      case .changelog: return .changelog
      case .licenses: return .licenses
      case .logs: return .logs
      case .advanced, .memoryOptimization: return .advanced
      default: return firstFocus(on: .about, availability: availability)
      }
    case .topShelfSelection:
      switch poppedPage {
      case .topShelfExplore: return .topShelfModeExplore
      case .topShelfRecommendations where availability.canConfigureRecommendations:
        return .topShelfModeRecommendation
      default: return nil
      }
    case .topShelfExplore:
      switch poppedPage {
      case .topShelfExploreSources: return .topShelfExploreSource
      case .topShelfExploreField(let id): return .topShelfExploreField(id)
      default: return firstFocus(on: .topShelfExplore, availability: availability)
      }
    default:
      return firstFocus(on: destination, availability: availability)
    }
  }

  static func rootCategorySummary(
    for item: SystemSettingsFocus,
    availability: SystemSettingsAvailability
  ) -> String? {
    switch item {
    case .librarySettings:
      var parts = ["页面内容", "媒体服务器"]
      if availability.canConfigureMediaLibraries { parts.append("媒体库与顺序") }
      if availability.canConfigureLibraryRecognition { parts.append("详情与识别") }
      return joinedList(parts)
    case .displayAndPages:
      var parts: [String] = []
      if availability.canConfigureRecommendations { parts.append("推荐") }
      if availability.canConfigureExplore { parts.append("探索") }
      parts.append("聚焦增强显示")
      return joinedList(parts)
    case .playbackPreferences:
      return joinedList(["首选语言", "字幕", "片头片尾"])
    case .detailSettings:
      var parts = ["TMDB 详情"]
      if availability.canConfigureSubscriptions { parts.append("单季订阅") }
      parts += ["豆瓣短评", "豆瓣推荐"]
      return joinedList(parts)
    case .searchSettings:
      var parts: [String] = []
      if availability.canSearchMedia { parts.append("默认来源") }
      if availability.canConfigureSearch { parts.append("搜索站点") }
      if availability.canConfigureCustomFilters { parts.append("过滤规则") }
      if availability.canConfigureSubscriptions { parts.append("新增订阅后立即搜索") }
      if availability.canConfigureEpisodeTrial { parts.append("试看订阅规则") }
      if availability.canConfigureSearchHistory { parts.append("搜索记录") }
      return joinedList(parts)
    case .about:
      return joinedList(["APP 信息", "首次使用引导", "版本更新历史", "第三方软件许可", "日志", "高级选项"])
    default:
      return nil
    }
  }

  static func joinedList(_ items: [String]) -> String? {
    switch items.count {
    case 0: return nil
    case 1: return items[0] + "。"
    default: return items.dropLast().joined(separator: "、") + "和" + items.last! + "。"
    }
  }
}

/// 设置页左侧的图标：每个大类一张，子页沿用所属大类的图；和账号有关的位置换成账号头像。
enum SystemSettingsArtwork: Hashable {
  case image(String)
  case account(AccountSummary.ID)

  static let logo = image("SettingsLogoGlass")

  static func resolve(
    page: SystemSettingsPage,
    item: SystemSettingsFocus?,
    accountIDs: [AccountSummary.ID],
    currentAccountID: AccountSummary.ID?
  ) -> Self {
    let currentAccount = currentAccountID.map(Self.account) ?? .logo
    switch page {
    case .root:
      // 首页停在哪一行，就显示进去以后的图，进出子页时图标不变。
      switch item {
      case .accounts: return currentAccount
      case .topShelfRecommendation: return category(of: .topShelfSelection)
      case .playbackSettings: return category(of: .playback)
      case .playbackPreferences: return category(of: .playbackPreferences)
      case .librarySettings: return category(of: .librarySettings)
      case .liveTVSettings: return category(of: .liveTV)
      case .displayAndPages: return category(of: .displayAndPages)
      case .detailSettings: return category(of: .detail)
      case .searchSettings: return category(of: .search)
      default: return .logo
      }
    case .accounts:
      // 停在某个账号上时显示它；停在其他按钮上，或那个账号刚被移除时，显示当前账号。
      if case .account(let id)? = item, accountIDs.contains(id) { return .account(id) }
      return currentAccount
    default:
      return category(of: page)
    }
  }

  private static func category(of page: SystemSettingsPage) -> Self {
    switch page {
    case .topShelfSelection, .topShelfRecommendations, .topShelfExplore, .topShelfExploreSources,
      .topShelfExploreField:
      return .image("SettingsIconTopShelf")
    case .playback:
      return .image("SettingsIconPlayback")
    case .playbackPreferences:
      return .image("SettingsIconPlaybackPreferences")
    case .librarySettings, .libraryRecognition, .mediaServers, .mediaLibraries:
      return .image("SettingsIconLibrary")
    case .liveTV:
      return .image("SettingsIconLiveTV")
    case .displayAndPages, .recommendation, .exploreContent:
      return .image("SettingsIconDisplayAndPages")
    case .detail:
      return .image("SettingsIconDetail")
    case .search, .mediaSourceSelection, .siteSelection, .subtitleSiteSelection, .hardFilter, .softFilter:
      return .image("SettingsIconSearch")
    case .root, .connection, .accounts, .about, .advanced, .memoryOptimization, .changelog, .licenses, .logs:
      return .logo
    }
  }
}

/// 设置行的名称，所有账号共用的设置后面跟一个多人图标。
struct SettingTitle: View {
  let title: String
  let isShared: Bool

  init(_ title: String, isShared: Bool) {
    self.title = title
    self.isShared = isShared
  }

  var body: some View {
    HStack(spacing: 14) {
      Text(title)
        .lineLimit(1)
      if isShared {
        Image(systemName: AppSymbol.sharedByAccounts)
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityLabel("所有账号共用")
      }
    }
  }
}

enum SystemSettingsFocus: Hashable {
  func showsSharedIndicator(
    accountCount: Int, tmdbDetailSupported: Bool, playbackSupported: Bool, upscaleSupported: Bool
  ) -> Bool {
    guard accountCount > 1 else { return false }
    switch self {
    case .selectAccountAtLaunch, .preloadTMDBDetails, .memoryOptimization, .logRecording, .losslessSurroundAudio,
      .moviePilotOnly, .readAhead, .fastStart, .nativeVideoFrameRecovery, .dolbyVision, .discSearchButton, .mediaServers,
      .defaultLibraryDetail, .showIndependentVideos, .libraryFolder, .liveTVSource:
      return true
    #if MPTV_YOUTUBE_IN_APP
    case .forceYouTubeApp:
      return true
    #endif
    #if DEBUG || TESTING
    case .discScanDiagnostics, .nativeVideoFrameDiagnostics:
      return true
    #endif
    case .defaultOpenTMDBDetail:
      return tmdbDetailSupported
    case .inAppPlayback:
      return playbackSupported
    case .upscaling, .upscaleMode, .preferAtmos:
      return upscaleSupported
    default:
      return false
    }
  }

  func upscaleDescription(unavailableHint: String?) -> String? {
    let summary: String
    switch self {
    case .upscaling:
      summary = "把清晰度较低的 SDR 影片放大到电视分辨率。更耗电，也可能影响全景声。下次播放生效。"
    case .upscaleMode:
      summary = "日常观看选“标准”。Anime4K 是动画算法，对真人影片也会生效。模型越大越耗电，来不及处理会自动降档。"
    case .preferAtmos:
      summary = "有些影片超分后会失去杜比全景声，选择优先保留哪一个。"
    default:
      return nil
    }
    return summary + (unavailableHint ?? "")
  }

  case connection
  case accounts
  case firstUseGuide
  case librarySettings
  case liveTVSettings
  case displayAndPages
  case detailSettings
  case searchSettings
  case about
  case advanced
  case account(AccountSummary.ID)
  case addAccount
  case removeCurrentAccount
  case selectAccountAtLaunch
  case clearSearchRecords
  case changelog
  case changelogVersion(String)
  case licenses
  case license(String)
  case logs
  case logRecording
  case logDownRedirector
  case logLevelFilter
  case logTimeFilter
  case logExport
  case mediaSourceSelection
  case memoryOptimization
  case memoryOptimizationMode(MemoryOptimizationMode)
  case defaultMediaSource
  case mediaSource(MediaSearchSource)
  case siteSelection
  case allSites
  case site(Int)
  case subtitleSiteSelection
  case allSubtitleSites
  case subtitleSite(Int)
  case appInfo
  case autoSearch
  case showContinueWatching
  case showLatestMedia
  case showIndependentVideos
  case autoRecognizeLibraryItems
  case defaultLibraryDetail
  case libraryFolder(String)
  case legacyRecognition
  case episodeTrialRule
  case trialStreaming
  case showsLiveTVPage
  case liveTVSource
  case playbackSettings
  case playbackPreferences
  case inAppPlayback
  case upscaling
  case upscaleMode, preferAtmos, dolbyVision, readAhead, fastStart, nativeVideoFrameRecovery
  #if DEBUG || TESTING
  case discScanDiagnostics, nativeVideoFrameDiagnostics
  #endif
  case losslessSurroundAudio
  case skip(PlaybackSkipKind)
  case audioLanguage, subtitleLanguage, subtitleMode, defaultTextStyle
  case clearMemory
  case moviePilotOnly
  #if MPTV_YOUTUBE_IN_APP
  case forceYouTubeApp
  #endif
  case discSearchButton, discMappings
  case defaultOpenTMDBDetail
  case preloadTMDBDetails
  case focusEmphasis
  case simplifySingleSeason
  case doubanCommentsInDetail
  case doubanRecommendationsInDetail
  case hardFilter
  case softFilter
  case revokePlaintext
  case logout
  case hardFilterNone
  case softFilterNone
  case hardFilterRule(String)
  case softFilterRule(String)
  case recommendation
  case recommendationOrdering
  case recommendationResetOrder
  case exploreContent
  case exploreContentOrdering
  case exploreContentResetOrder
  case mediaServers
  case allMediaServers
  case noMediaServers
  case mediaServer(String)
  case mediaLibraries
  case mediaLibrariesOrdering
  case mediaLibrariesResetOrder
  case mediaLibrary(MediaLibrary.ID)
  case exploreSource(String)
  case topShelfRecommendation
  case topShelfDisabled
  case topShelfModeRecommendation
  case topShelfModeExplore
  case topShelfExploreSource
  case topShelfExploreField(String)
  case topShelfExploreOption(JSONValue)
  case topShelfExploreSourceOption(String)
  case topShelfExploreSave
  case topShelfExploreReset
  case topShelfSource(String)
  case recommendationShelf(String)
}

/// 一个第三方组件的许可详情。单独成一个视图并按组件比较：系统页重绘时组件没变就不重算正文，
/// 许可原文很长（GPL v3 约 35 KB），不必每次都重新读文件、拆焦点块。
private struct ThirdPartyLicenseSheet: View, Equatable {
  let notice: ThirdPartyNotice

  var body: some View {
    ReadingSheet(title: notice.name, blocks: SystemView.licenseBlocks(notice))
  }
}

private struct SystemSettingsRootBackObserver: UIViewRepresentable {
  typealias UIViewType = UIView

  let isEnabled: Bool
  let onExitPress: () -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeUIView(
    context: UIViewRepresentableContext<SystemSettingsRootBackObserver>
  ) -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    context.coordinator.view = view
    return view
  }

  func updateUIView(
    _ uiView: UIView,
    context: UIViewRepresentableContext<SystemSettingsRootBackObserver>
  ) {
    context.coordinator.view = uiView
    context.coordinator.isEnabled = isEnabled
    context.coordinator.onExitPress = onExitPress
    context.coordinator.refresh()
  }

  static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
    coordinator.uninstall()
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    weak var view: UIView?
    var isEnabled = false
    var onExitPress: (() -> Void)?

    private weak var installedWindow: UIWindow?
    private var recognizer: UITapGestureRecognizer?

    func refresh() {
      DispatchQueue.main.async { [weak self] in
        self?.installIfNeeded()
      }
    }

    func installIfNeeded() {
      guard isEnabled, let window = view?.window else {
        uninstall()
        return
      }
      guard installedWindow !== window else { return }

      uninstall()
      let recognizer = UITapGestureRecognizer(target: self, action: #selector(handlePress(_:)))
      recognizer.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
      recognizer.cancelsTouchesInView = false
      recognizer.delegate = self
      window.addGestureRecognizer(recognizer)

      installedWindow = window
      self.recognizer = recognizer
    }

    func uninstall() {
      if let recognizer {
        installedWindow?.removeGestureRecognizer(recognizer)
      }
      installedWindow = nil
      recognizer = nil
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      isEnabled && view?.window != nil
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      true
    }

    @objc private func handlePress(_ recognizer: UITapGestureRecognizer) {
      guard recognizer.state == .ended, isEnabled else { return }
      // 兜底：window 上若有模态呈现（sheet/alert 关闭动画中），Menu 键不属于设置页。
      guard windowHasNoPresentedContent() else { return }
      onExitPress?()
    }

    private func windowHasNoPresentedContent() -> Bool {
      guard let window = view?.window else { return true }
      return window.rootViewController?.presentedViewController == nil
    }
  }
}

enum SystemFilterRulePreview {
  nonisolated static func summary(for rule: CustomRule) -> String? {
    let parts = summaryParts(for: rule)
    guard !parts.isEmpty else { return nil }
    return parts.joined(separator: " · ")
  }

  nonisolated private static func summaryParts(for rule: CustomRule) -> [String] {
    var parts: [String] = []

    if let include = normalized(rule.include?.joined(separator: " ")) {
      parts.append("包含: \(include)")
    }
    if let exclude = normalized(rule.exclude?.joined(separator: " ")) {
      parts.append("排除: \(exclude)")
    }
    if let sizeRange = normalized(rule.size_range) {
      parts.append("大小: \(sizeRange) MB")
    }
    if let seeders = normalized(rule.seeders) {
      parts.append("做种≥\(seeders)")
    }
    if let publishTime = normalized(rule.publish_time) {
      parts.append("发布: \(publishTime)分钟")
    }

    return parts
  }

  nonisolated private static func normalized(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }
}

/// 「试看订阅规则」一行的摘要，跟着当前账号保存的规则变化。
private struct EpisodeTrialRuleSummary<Label: View>: View {
  @ObservedObject var service: EpisodeTrialService
  @ViewBuilder let label: (String) -> Label

  var body: some View {
    label(service.rule.isDefault ? "默认" : "已自定义")
  }
}
