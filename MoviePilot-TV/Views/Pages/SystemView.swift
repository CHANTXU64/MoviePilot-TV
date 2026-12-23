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
  @ObservedObject private var apiService: APIService
  @ObservedObject private var searchHistory: SearchHistoryStore
  /// 清空后 `revision` 递增，「清除搜索记录」那一行据此刷新。
  @ObservedObject private var searchSuggestions: SearchSuggestionStore
  private var memoryOptimization: MemoryOptimizationSettings
  @EnvironmentObject private var topShelfManager: TopShelfManager
  @State private var didLoadSystemInfo = false
  @EnvironmentObject private var notificationManager: NotificationManager
  @State private var showAppInfo = false
  @State private var selectedDetail: SystemSettingsDetailItem?
  @State private var updateNotice: AppChangelogEntry?
  @State private var showLogoutConfirmation = false
  @State private var revokingPlaintext: APIServiceSessionSnapshot?
  @State private var clearingMemory: (kind: SystemViewModel.PlaybackMemory, snapshot: APIServiceSessionSnapshot)?
  @State private var showsEpisodeTrialRule = false
  /// 等待确认的退出登录或移除账号。
  @State private var accountConfirmation: AccountConfirmation?
  /// 盖在设置页上的添加账号、重新登录表单。
  @State private var accountForm: AccountFormRequest?
  /// 「货架与顺序」「数据源与顺序」是否处于排序模式；同一时间只有一个排序页在前台。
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
    initialPage: SystemSettingsPage = .root,
    pendingPage: Binding<SystemSettingsPage?> = .constant(nil)
  ) {
    self.isSelected = isSelected
    _pendingPage = pendingPage
    self.apiService = apiService
    searchHistory = apiService.accountData.store.searchHistory
    searchSuggestions = apiService.accountData.store.searchSuggestions
    memoryOptimization = MemoryOptimizationSettings()
    _topShelfExplore = StateObject(wrappedValue: ExploreViewModel(apiService: apiService, sourcePolicy: .topShelf))
    _exploreContentSources = StateObject(wrappedValue: ExploreViewModel(apiService: apiService, sourcePolicy: .contentSettings))
    _mediaSources = StateObject(wrappedValue: MediaSourceOptionsModel(apiService: apiService))
    _viewModel = StateObject(wrappedValue: SystemViewModel(apiService: apiService))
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

  private var canConfigureRecommendations: Bool {
    apiService.accessPolicy.canRecommend
  }

  private var searchHistorySummary: String {
    let count = apiService.accountData.recentSearches.count
    if count > 0 { return "最近搜索 \(count) 条" }
    return apiService.accountData.hasSearchSuggestions ? "有补全记录" : "无记录"
  }

  private var canConfigureCustomFilters: Bool {
    canConfigureSearch && apiService.accessPolicy.canReadRules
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
      showAppInfo = false
      selectedDetail = nil
      updateNotice = nil
      showLogoutConfirmation = false
      revokingPlaintext = nil
      clearingMemory = nil
      showsEpisodeTrialRule = false
      accountConfirmation = nil
      accountForm = nil
    }
    .onChange(of: pendingPage) { _, _ in
      consumePendingPage()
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
      if activePage == .playback { viewModel.reloadPlaybackSettings() }
      async let appUpdate: Void = viewModel.checkAppUpdateIfNeeded()
      async let compatibility: Void = viewModel.checkCompatibilityManifestIfNeeded()
      _ = await (appUpdate, compatibility)
    }
    .task {
      await viewModel.loadSystemInfo()
      guard !Task.isCancelled else { return }
      didLoadSystemInfo = true
      await viewModel.loadSites()
    }
    .onChange(of: apiService.accessPolicy.searchSiteSource) { _, source in
      if didLoadSystemInfo, source != .unavailable { Task { await viewModel.loadSites() } }
    }
    .sheet(isPresented: $showAppInfo) {
      appInfoSheet
    }
    .sheet(isPresented: $showsEpisodeTrialRule) {
      EpisodeTrialRuleSheet(service: apiService.sessionScope.episodeTrial, apiService: apiService)
    }
    .fullScreenCover(item: $accountForm) { request in
      if let accountBook {
        AccountSignInView(
          book: accountBook,
          mode: request.mode,
          onCancel: { accountForm = nil },
          onFinish: { accountForm = nil }
        )
        .background(AppBackground())
      }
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
      Text(clearingMemory.map { "\($0.kind.rawValue)？" } ?? "清除记忆？"),
      isPresented: Binding(get: { clearingMemory != nil }, set: { if !$0 { clearingMemory = nil } }),
      presenting: clearingMemory
    ) { request in
      Button("清除", role: .destructive) { viewModel.clearPlaybackMemory(request.kind, for: request.snapshot) }
      Button("取消", role: .cancel) {}
    } message: { request in
      switch request.kind {
      case .tracks:
        Text("将清除当前账号在这台 Apple TV 上记住的音轨、字幕和文本样式选择。选版记忆、首选语言、字幕模式和默认文本样式会保留。")
      case .versions:
        Text("将清除当前账号在这台 Apple TV 上记住的电影和单集版本，以及整剧选版偏好。下次播放时自动选版，音轨和字幕选择会保留。")
      }
    }
  }

  private func preview(for page: SystemSettingsPage, item: SystemSettingsFocus?) -> some View {
    let statusLines: [String] = switch page {
    case .root: viewModel.versionStatusLines
    case .playback: viewModel.playbackMemoryStatusLine.map { [$0] } ?? []
    default: []
    }

    return VStack(spacing: 0) {
      artwork(for: page, item: item)

      if !statusLines.isEmpty {
        VStack(spacing: 6) {
          ForEach(statusLines.prefix(2), id: \.self) { line in
            Text(line)
              .font(.caption)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
              .lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: 600)
          }
        }
        .padding(.top, 28)
      }

      if let description = previewDescription(for: page, focusedItem: item) {
        Text(description)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          // 最长的根页面说明约 5 行，状态区出现时也保留 5 行，只缩小上方间距，避免说明被截断。
          .lineLimit(5)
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
          Image(name)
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

  private func slidingPage(_ page: SystemSettingsPage, isActive: Bool) -> some View {
    let handlesExit = !topShelfPresentation.blocksInteraction && isSelected && isActive && page != .root
    return pageView(page, isActive: isActive)
      .frame(width: Self.listWidth, alignment: .top)
      .frame(maxHeight: .infinity, alignment: .top)
      .allowsHitTesting(isActive)
      // 修饰符一直挂着，不需要时只传空：按条件拆装会让整页重建，弹窗关闭后焦点和滚动位置都会丢。
      .onExitCommand(perform: handlesExit ? { handleExit() } : nil)
  }

  /// 子页的返回键。弹窗开着或正在关闭时不处理，避免关弹窗的同时退出本页。
  private func handleExit() {
    guard clearingMemory == nil, accountConfirmation == nil, accountForm == nil, revokingPlaintext == nil,
      !PresentationReadyAction.isModalPresenting else { return }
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
            viewModel: logViewerViewModel,
            focusedItem: $focusedItem,
            selectedRecord: selectedLogRecordBinding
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
                    selectedRuleId: viewModel.selectedHardFilterRuleId,
                    onSelect: { viewModel.selectedHardFilterRuleId = $0 }
                  )
                }
              case .softFilter:
                if canConfigureCustomFilters {
                  filterPage(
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
          isEnabled: !topShelfPresentation.blocksInteraction && isSelected && isActive && page == .root
            && !showAppInfo && updateNotice == nil && selectedDetail == nil
            && !showLogoutConfirmation && clearingMemory == nil && !showsEpisodeTrialRule
            && accountConfirmation == nil && accountForm == nil,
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
    VStack(spacing: 38) {
      // 所有账号都有这一组，不看权限。
      if let current = accountBook?.currentAccount {
        section("账号") {
          Button {
            push(.accounts)
          } label: {
            AccountRowLabel(account: current, avatarSize: 72, accessory: .disclosure)
          }
          .focused($focusedItem, equals: .accounts)
        }
        .defaultFocus($focusedItem, .accounts)
      }

      if canConfigureExplore && topShelfManager.isAvailableForCurrentBackend {
        topShelfSettings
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

      if canConfigureRecommendations {
        section("推荐页") {
          Button {
            openRecommendationPage()
          } label: {
            row("货架与顺序", showsDisclosure: true)
          }
          .focused($focusedItem, equals: .recommendation)
        }
      }

      if canConfigureExplore {
        section("探索页") {
          Button {
            openExploreContentPage()
          } label: {
            row("数据源与顺序", showsDisclosure: true)
          }
          .focused($focusedItem, equals: .exploreContent)
        }
      }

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

      section("播放") {
        Button {
          viewModel.reloadPlaybackSettings()
          push(.playback)
        } label: {
          row("播放设置", value: playbackSummary, showsDisclosure: true)
        }
        .focused($focusedItem, equals: .playbackSettings)
      }

      if apiService.accessPolicy.canViewDetails {
        section("详情页") {
          if apiService.supportsTMDBRecognitionReporting {
            Toggle(
              "默认打开 TMDB 详情",
              isOn: Binding(
                get: { viewModel.defaultOpenTMDBDetail },
                set: { viewModel.defaultOpenTMDBDetail = $0 }
              )
            )
            .font(.body.bold())
            .focused($focusedItem, equals: .defaultOpenTMDBDetail)
          } else {
            backendVersionGatedRow(
              "默认打开 TMDB 详情", minimumVersion: APIService.mediaMappingMatchMinimumVersion,
              focus: .defaultOpenTMDBDetail)
          }

          Toggle(
            "预加载 TMDB 详情",
            isOn: Binding(
              get: { viewModel.preloadTMDBDetails },
              set: { viewModel.preloadTMDBDetails = $0 }
            )
          )
          .font(.body.bold())
          .focused($focusedItem, equals: .preloadTMDBDetails)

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

      section("性能") {
        Button {
          push(.memoryOptimization)
        } label: {
          row(
            "内存优化",
            value: memoryOptimizationTitle(for: memoryOptimization.mode),
            showsDisclosure: true
          )
        }
        .focused($focusedItem, equals: .memoryOptimization)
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
              row("规则状态", value: "正在加载…")
                .foregroundStyle(.secondary)
            } else if let reason = viewModel.rulesLoadError {
              retryStatusRow("规则状态", reason: reason) {
                Task { await viewModel.loadCustomFilterRules() }
              }
            } else if viewModel.customFilterRules.isEmpty {
              row("规则状态", value: "暂无自定义过滤规则")
                .foregroundStyle(.secondary)
            }
          } else if apiService.accessPolicy.ruleAccess == .pendingVersion {
            row("规则状态", value: "服务器版本待核实，过滤规则暂不可用")
              .foregroundStyle(.secondary)
          }
        }
      }

      if canConfigureSearch {
        section("字幕搜索") {
          Button {
            push(.subtitleSiteSelection)
          } label: {
            row("默认搜索站点", value: subtitleSiteButtonLabel, showsDisclosure: true)
          }
          .focused($focusedItem, equals: .subtitleSiteSelection)
        }
      }

      // 首页、订阅等浏览入口也会收集名字。清理本机记录仅需有当前账号分区。
      if apiService.accountData.searchAccount != nil {
        section("搜索记录") {
          Button {
            guard let clearing = viewModel.startClearingSearchRecords() else { return }
            Task {
              if !(await clearing.value) {
                notificationManager.show(
                  message: "部分搜索记录未能清除，可以再点一次",
                  type: .warning)
              }
            }
          } label: {
            row("清除搜索记录", value: searchHistorySummary)
          }
          .disabled(viewModel.isClearingSearchRecords)
          .focused($focusedItem, equals: .clearSearchRecords)
        }
      }

      // 当前登录还没有账号记录时，保留「连接」页供用户核对地址和退出登录。
      section(accountBook?.currentAccount == nil ? "连接与APP信息" : "关于") {
        if accountBook?.currentAccount == nil {
          Button {
            push(.connection)
          } label: {
            row("连接", value: viewModel.storageDescription, showsDisclosure: true)
          }
          .focused($focusedItem, equals: .connection)
        }

        Button {
          showAppInfo = true
        } label: {
          row("APP 信息", value: viewModel.appVersion)
        }
        .focused($focusedItem, equals: .appInfo)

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
      Text("任何使用这台 Apple TV 的人都能切换到已保存登录信息的账号。如需限制使用，请在用完后退出登录。")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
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
                selectAccount(account, in: book)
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
            "启动时选择账号",
            isOn: Binding(
              get: { book.selectsAccountAtLaunch },
              set: { book.selectsAccountAtLaunch = $0 }
            )
          )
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
        row("撤回明文保存授权", value: "当前账号")
      }
      .focused($focusedItem, equals: .revokePlaintext)
    }
  }

  /// 「撤回明文保存授权」的确认和撤回后的焦点。连接页和账号页不会同时出现，各挂一份。
  private func withPlaintextRevocation(_ content: some View, on page: SystemSettingsPage) -> some View {
    content
      .onChange(of: apiService.session.credentialID) { _, _ in revokingPlaintext = nil }
      .onChange(of: viewModel.plaintextPermission.canRevoke) { _, canRevoke in
        // 撤回按钮消失后，焦点明确交给「退出登录」，不让系统落到侧边栏。
        guard !canRevoke, isSelected, route.last == page, apiService.isLoggedIn else { return }
        moveFocus(to: .logout)
      }
      .alert(
        "撤回当前账号的明文保存授权？",
        isPresented: Binding(get: { revokingPlaintext != nil }, set: { if !$0 { revokingPlaintext = nil } }),
        presenting: revokingPlaintext
      ) { snapshot in
        Button("取消", role: .cancel) {}
        Button("撤回", role: .destructive) {
          if !viewModel.revokePlaintextConsent(for: snapshot) {
            notificationManager.show(message: "未能撤回明文保存授权，请重试。", type: .error)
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
        staticRow("分发协议", "CC0 1.0 Universal")
      }
      .padding(.horizontal, 46)
      .padding(.top, 20)
      .padding(.bottom, 46)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  private var changelogPage: some View {
    section(nil) {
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
    section(nil) {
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

  private var topShelfSettings: some View {
    section("Apple TV 主屏") {
      Button { push(.topShelfSelection) } label: {
        row("主屏显示内容", value: visibleTopShelfSelection?.title ?? "不显示", showsDisclosure: true)
      }
      .focused($focusedItem, equals: .topShelfRecommendation)
    }
  }

  private var topShelfSelectionPage: some View {
    section(nil) {
      Button { topShelfManager.select(nil, from: apiService) } label: {
        row("不显示", value: visibleTopShelfSelection == nil ? "已选择" : nil)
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
    section(nil) {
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
    section(nil) {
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
        .disabled(topShelfExplore.selectedSource == .subscriptionShare && !apiService.accessPolicy.canViewShares)
        .focused($focusedItem, equals: .topShelfExploreSave)
    }
  }

  private var topShelfExploreSourcesPage: some View {
    section(nil) {
      ForEach(topShelfExplore.availableSources) { source in
        Button {
          if topShelfExplore.selectedSource.id != source.id {
            topShelfExplore.restoreConfiguration(ExploreConfiguration(source: source))
          }
          pop()
        } label: {
          row(source.title, value: topShelfExplore.selectedSource.id == source.id ? "已选择" : nil)
        }
        .disabled(source == .subscriptionShare && !apiService.accessPolicy.canViewShares)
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
    section(nil) {
      catalogStatusRow("货架列表", state: recommendViewModel.sourceCatalogState) {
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
    section(nil) {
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
    default:
      return
    }
    moveFocus(to: target)
  }

  /// 其他页面请求打开的子页：从设置首页进入，和手动进入走同一条路径。
  private func consumePendingPage() {
    guard let page = pendingPage else { return }
    pendingPage = nil
    guard (page == .recommendation && canConfigureRecommendations)
      || (page == .exploreContent && canConfigureExplore) else { return }
    if !route.isEmpty {
      navigationRevision += 1
      movingContentID = nil
      clearingMemory = nil
      updateRoute([], displayedRoute: [])
      pageOffsetDepth = 0
    }
    if page == .recommendation {
      openRecommendationPage()
    } else {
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
      selected: viewModel.defaultSearchSites,
      selectAll: { viewModel.defaultSearchSites = [] },
      toggle: toggleDefaultSearchSite,
      allFocus: .allSites,
      siteFocus: { .site($0) }
    )
  }

  private var subtitleSiteSelectionPage: some View {
    siteChoicePage(
      selected: viewModel.defaultSubtitleSearchSites,
      selectAll: { viewModel.defaultSubtitleSearchSites = [] },
      toggle: toggleDefaultSubtitleSearchSite,
      allFocus: .allSubtitleSites,
      siteFocus: { .subtitleSite($0) }
    )
  }

  private func siteChoicePage(
    selected: Set<Int>,
    selectAll: @escaping () -> Void,
    toggle: @escaping (Int) -> Void,
    allFocus: SystemSettingsFocus,
    siteFocus: @escaping (Int) -> SystemSettingsFocus
  ) -> some View {
    section(nil) {
      Button(action: selectAll) {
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
    section(nil) {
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
    selectedRuleId: String?,
    onSelect: @escaping (String?) -> Void
  ) -> some View {
    section(nil) {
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

  private func trackMenu<Value: Hashable & RawRepresentable>(
    _ title: String, _ path: WritableKeyPath<TrackSettings, Value>, values: [Value], focus: SystemSettingsFocus
  ) -> some View where Value.RawValue == String {
    Menu {
      if !apiService.accountData.hasPreferenceAccount {
        Text("账号信息恢复后才能修改")
      } else {
        Picker(title, selection: Binding(
          get: { viewModel.trackSettings[keyPath: path] },
          set: { viewModel.setTrackSetting(path, to: $0) }
        )) {
          ForEach(values, id: \.self) { value in
            Text(value.rawValue).tag(value)
          }
        }
        .pickerStyle(.inline)
      }
    } label: {
      row(title, value: viewModel.trackSettings[keyPath: path].rawValue)
    }
    .menuOrder(.fixed)
    .focused($focusedItem, equals: focus)
  }

  /// 「播放」设置页，显示哪些行见 `SystemViewModel.playbackSettingRows`。
  private var playbackPage: some View {
    section("播放") {
      ForEach(viewModel.playbackSettingRows, id: \.self) { item in
        switch item {
        case .versionRequirement:
          Button {
            Task { await viewModel.recheckBackendVersion() }
          } label: {
            row("应用内播放", value: versionRequirementValue, showsProgress: viewModel.isCheckingBackendVersion)
          }
          .accessibilityHint("重新检查 MoviePilot 版本")
          .focused($focusedItem, equals: .inAppPlayback)
        case .inAppPlayback:
          Toggle(
            "应用内播放",
            isOn: Binding(
              get: { viewModel.inAppPlaybackEnabled },
              set: { viewModel.inAppPlaybackEnabled = $0 }
            )
          )
          .font(.body.bold())
          .focused($focusedItem, equals: .inAppPlayback)
        case .upscalesFullHDVideo:
          if UpscaleAvailability.isSupported {
            Toggle(
              "1080P 超分",
              isOn: Binding(
                get: { viewModel.upscalesFullHDVideo },
                set: { viewModel.upscalesFullHDVideo = $0 }
              )
            )
            .font(.body.bold())
            .focused($focusedItem, equals: .upscalesFullHDVideo)
          } else {
            readOnlySettingRow(
              "1080P 超分", value: upscaleUnavailableShort, focus: .upscalesFullHDVideo,
              accessibilityHint: upscaleUnavailableHint)
          }
        case .losslessSurroundAudio:
          Toggle(
            "无损环绕声",
            isOn: Binding(
              get: { viewModel.losslessSurroundAudio },
              set: { viewModel.losslessSurroundAudio = $0 }
            )
          )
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
        case .clearTrackMemory, .clearVersionMemory:
          let kind: SystemViewModel.PlaybackMemory = item == .clearTrackMemory ? .tracks : .versions
          let focus: SystemSettingsFocus = kind == .tracks ? .clearTrackMemory : .clearVersionMemory
          if !apiService.accountData.hasPreferenceAccount {
            readOnlySettingRow(
              kind.rawValue, value: "暂不可用", focus: focus,
              accessibilityHint: "账号信息恢复后才能清除")
          } else {
            Button {
              clearingMemory = (kind, apiService.sessionSnapshot())
            } label: {
              row(kind.rawValue)
            }
            .focused($focusedItem, equals: focus)
          }
        case .moviePilotOnly:
          Toggle(
            "只使用 MoviePilot 播放",
            isOn: Binding(
              get: { viewModel.moviePilotOnly },
              set: { viewModel.moviePilotOnly = $0 }
            )
          )
          .font(.body.bold())
          .focused($focusedItem, equals: .moviePilotOnly)
        }
      }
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
    if viewModel.isCheckingBackendVersion { return "正在检查…" }
    if viewModel.backendVersionCheckFailed { return "检查失败，按下重试" }
    return Self.backendVersionRequirement(apiService.playbackAvailability.minimumVersion)
  }

  private var playbackSummary: String {
    guard viewModel.backendSupportsInAppPlayback else {
      return playbackVersionRequirement.summary
    }
    return viewModel.inAppPlaybackEnabled ? "已开启" : "已关闭"
  }

  private var playbackVersionRequirement: (summary: String, detail: String) {
    apiService.playbackAvailability.versionRequirementText(rawVersion: apiService.settings?.BACKEND_VERSION)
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
    showsProgress: Bool = false,
    showsDisclosure: Bool = false
  ) -> some View {
    row(title, showsProgress: showsProgress, showsDisclosure: showsDisclosure) {
      if let value { Text(value) }
    }
  }

  /// 右侧内容由调用方给视图。站点名、规则名这类动态长标题和右侧「已选择」同优先级，
  /// SwiftUI 先给短状态分宽、只截断标题。
  private func row<Value: View>(
    _ title: String,
    showsProgress: Bool = false,
    showsDisclosure: Bool = false,
    @ViewBuilder value: () -> Value
  ) -> some View {
    HStack {
      Text(title)
        .font(.body.bold())
        .lineLimit(1)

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
    let nextRoute = Array(route.dropLast())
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
    if page != .root {
      switch poppedPage {
      case .topShelfExploreSources: return .topShelfExploreSource
      case .topShelfExploreField(let id): return .topShelfExploreField(id)
      case .topShelfExplore: return .topShelfModeExplore
      case .topShelfRecommendations: return .topShelfModeRecommendation
      default: return firstItem(on: page)
      }
    }

    let target: SystemSettingsFocus
    switch poppedPage {
    case .connection, .root:
      target = accountBook?.currentAccount == nil ? .connection : .accounts
    case .accounts:
      target = .accounts
    case .changelog:
      target = .changelog
    case .licenses:
      target = .licenses
    case .mediaSourceSelection:
      target = .mediaSourceSelection
    case .memoryOptimization:
      target = .memoryOptimization
    case .siteSelection:
      target = .siteSelection
    case .subtitleSiteSelection:
      target = .subtitleSiteSelection
    case .hardFilter:
      target = .hardFilter
    case .softFilter:
      target = .softFilter
    case .topShelfSelection, .topShelfRecommendations, .topShelfExplore,
      .topShelfExploreSources, .topShelfExploreField:
      target = .topShelfRecommendation
    case .recommendation:
      target = .recommendation
    case .exploreContent:
      target = .exploreContent
    case .playback:
      target = .playbackSettings
    case .logs:
      target = .logs
    }

    return target
  }

  private func firstItem(on page: SystemSettingsPage) -> SystemSettingsFocus {
    let target: SystemSettingsFocus
    switch page {
    case .root:
      target = .preloadTMDBDetails
    case .connection:
      target = viewModel.plaintextPermission.canRevoke ? .revokePlaintext : .logout
    case .accounts:
      let account = accountBook?.currentAccount ?? accountBook?.accounts.first
      target = account.map { .account($0.id) } ?? .addAccount
    case .changelog:
      target = AppChangelog.latest.map { .changelogVersion($0.version) } ?? .changelog
    case .licenses:
      target = ThirdPartyNotices.all.first.map { .license($0.id) } ?? .licenses
    case .mediaSourceSelection:
      target = .defaultMediaSource
    case .memoryOptimization:
      target = .memoryOptimizationMode(memoryOptimization.mode)
    case .siteSelection:
      target = .allSites
    case .subtitleSiteSelection:
      target = .allSubtitleSites
    case .hardFilter:
      target = .hardFilterNone
    case .softFilter:
      target = .softFilterNone
    case .topShelfSelection:
      target = visibleTopShelfSelection == nil ? .topShelfDisabled
        : (visibleTopShelfSelection?.exploration == nil ? .topShelfModeRecommendation : .topShelfModeExplore)
    case .topShelfRecommendations:
      target = visibleTopShelfSelection.flatMap { $0.exploration == nil ? .topShelfSource($0.shelfID) : nil }
        ?? topShelfSelectionOptions.first.map { .topShelfSource($0.shelfID) } ?? .topShelfModeRecommendation
    case .topShelfExplore:
      target = .topShelfExploreSource
    case .topShelfExploreSources:
      target = .topShelfExploreSourceOption(topShelfExplore.selectedSource.id)
    case .topShelfExploreField(let id):
      target = topShelfExplore.settingsFields.first(where: { $0.id == id }).map {
        .topShelfExploreOption($0.kind == .multiChoice ? .null : $0.value.wrappedValue)
      } ?? .topShelfExploreSource
    case .recommendation:
      target = .recommendationOrdering
    case .exploreContent:
      target = .exploreContentOrdering
    case .playback:
      target = .inAppPlayback
    case .logs:
      target = .logRecording
    }

    return target
  }

  private var filterNoneFocusTarget: SystemSettingsFocus {
    switch route.last {
    case .softFilter:
      return .softFilterNone
    case .root, .connection, .accounts, .changelog, .licenses, .logs, .mediaSourceSelection, .memoryOptimization,
      .siteSelection, .subtitleSiteSelection, .hardFilter, .playback,
      .recommendation, .exploreContent,
      .topShelfSelection, .topShelfRecommendations, .topShelfExplore,
      .topShelfExploreSources, .topShelfExploreField, .none:
      return .hardFilterNone
    }
  }

  private func filterRuleFocusTarget(_ ruleId: String) -> SystemSettingsFocus {
    switch route.last {
    case .softFilter:
      return .softFilterRule(ruleId)
    case .root, .connection, .accounts, .changelog, .licenses, .logs, .mediaSourceSelection, .memoryOptimization,
      .siteSelection, .subtitleSiteSelection, .hardFilter, .playback,
      .recommendation, .exploreContent,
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

  private func previewDescription(
    for page: SystemSettingsPage,
    focusedItem: SystemSettingsFocus?
  ) -> String? {
    if page == .root {
      guard let focusedItem else { return nil }
      switch focusedItem {
      case .autoSearch:
        return "新增订阅后立即开始搜索，无需等待 MoviePilot 稍后自动处理。（只影响 TV 端）"
      case .episodeTrialRule:
        return "试看一集时，临时订阅使用的站点、规则组和下载设置。按当前账号保存在这台 Apple TV 上。"
      case .playbackSettings:
        return "设置应用内播放、画质、音轨和字幕。"
      case .memoryOptimization:
        return memoryOptimizationDescription
      case .focusEmphasis:
        return "海报、剧照、搜索结果这些成排的卡片，遥控器停在哪张，就给哪张加一圈白边，更容易看清。系统打开「增强对比度」时会自动加上。"
      case .preloadTMDBDetails:
        return "打开豆瓣、Bangumi 或 AniList 的详情页后，提前加载对应的 TMDB 详情。"
      case .defaultOpenTMDBDetail:
        return "打开豆瓣、Bangumi 或 AniList 的影片时，直接进入对应的 TMDB 详情页，找不到时仍打开原来的页面。长按卡片可以选择打开原来的页面。"
      case .doubanCommentsInDetail:
        return "在 TMDB 详情页也显示豆瓣上的短评和影评。"
      case .doubanRecommendationsInDetail:
        return "在 TMDB 详情页也显示豆瓣推荐的相关影片。"
      case .mediaSourceSelection:
        return "设置聚合搜索默认使用的媒体来源；未选择时沿用 MoviePilot 后端搜索设置。（只影响 TV 端）"
      case .siteSelection:
        return "设置资源搜索默认使用的站点。（只影响 TV 端）"
      case .subtitleSiteSelection:
        return "设置字幕搜索默认使用的站点。（只影响 TV 端）"
      case .clearSearchRecords:
        return "清空当前账号在这台 Apple TV 上的最近搜索和补全名字，不影响任何搜索结果。"
      case .hardFilter:
        return "在资源搜索结果中，隐藏不符合要求的资源。（只影响 TV 端）"
      case .softFilter:
        return "在资源搜索结果中，将不符合要求的资源灰置于结果末尾。（只影响 TV 端）"
      case .recommendation:
        return "设置推荐页显示哪些货架，以及货架的顺序。"
      case .exploreContent:
        return "设置探索页显示哪些数据源，以及数据源的顺序。"
      case .topShelfRecommendation:
        return "选择 Apple TV 主屏幕显示的内容。"
      case .connection:
        return "查看当前登录状态、服务器地址和后端连接状态。"
      case .accounts:
        return "每个账号有自己的设置、搜索记录和播放记忆。预载详情、内存优化和 1080p 放大、无损环绕声这类设备设置，所有账号共用。"
      case .appInfo:
        return nil
      case .changelog:
        return "查看 MoviePilot TV 各版本的更新摘要、完整改动和后端兼容版本。"
      case .licenses:
        return Self.licensesDescription
      case .logs:
        return "查看本机保存的应用日志，可按级别和时间筛选，最长保留 7 天。"
      case .allSites, .site, .allSubtitleSites, .subtitleSite, .defaultMediaSource, .mediaSource,
        .revokePlaintext, .logout, .account, .addAccount, .removeCurrentAccount, .selectAccountAtLaunch,
        .hardFilterNone, .softFilterNone, .hardFilterRule, .softFilterRule,
        .recommendationShelf, .recommendationOrdering, .recommendationResetOrder,
        .exploreContentOrdering, .exploreContentResetOrder, .exploreSource,
        .topShelfDisabled, .topShelfSource, .changelogVersion, .license,
        .topShelfModeRecommendation, .topShelfModeExplore, .topShelfExploreSource,
        .topShelfExploreField, .topShelfExploreOption, .topShelfExploreSourceOption,
        .topShelfExploreSave, .topShelfExploreReset, .logRecording, .logDownRedirector, .logLevelFilter,
        .inAppPlayback, .memoryOptimizationMode,
        .upscalesFullHDVideo, .losslessSurroundAudio, .audioLanguage, .subtitleLanguage, .subtitleMode,
        .defaultTextStyle, .clearTrackMemory, .clearVersionMemory, .moviePilotOnly,
        .logTimeFilter:
        break
      }
    }

    switch (page, focusedItem) {
    case (.hardFilter, .hardFilterRule(let ruleId)), (.softFilter, .softFilterRule(let ruleId)):
      return filterRulePreviewDescription(for: ruleId)
    case (.hardFilter, .hardFilterNone):
      return "不对资源搜索结果应用硬过滤。（只影响 TV 端）"
    case (.softFilter, .softFilterNone):
      return "不对资源搜索结果应用软过滤。（只影响 TV 端）"
    case (.logs, .logRecording):
      return "关闭后不再把新日志写入本机，已保存的记录仍可查看。"
    case (.licenses, .license(let id)):
      return ThirdPartyNotices.all.first { $0.id == id }?.details.first
    case (.playback, .inAppPlayback):
      guard viewModel.backendSupportsInAppPlayback else {
        return playbackVersionRequirement.detail + "按一下这里重新检查，通过后就能在这里设置。"
      }
      return viewModel.inAppPlaybackDescription
    case (.playback, .upscalesFullHDVideo):
      let summary = "把 1080P 影片放大到电视分辨率，画面更清晰。"
      guard UpscaleAvailability.isSupported else {
        return summary + upscaleUnavailableHint
      }
      return summary + "开启后会换一套解码方式：Apple TV 更耗电，换集时会黑一下，杜比全景声会降成普通环绕声。HDR 片源不受影响。"
    case (.playback, .audioLanguage):
      return "下次播放时优先使用这种语言。选“自动”时优先使用媒体服务器的默认音轨。手动选过音轨的电影或剧集会沿用上次的选择。"
    case (.playback, .subtitleLanguage):
      return "下次播放时优先显示这种语言的字幕。手动选过字幕的电影或剧集会沿用上次的选择。"
    case (.playback, .subtitleMode):
      return "“仅强制”平时不出字幕，只在外语对白等片段显示片源标记的翻译。手动选择的字幕优先于这里的设置。"
    case (.playback, .defaultTextStyle):
      return "“字幕自带样式”会保留字幕的字体、排版和特效，不支持时沿用上次选的系统样式。这里改的是默认样式；播放时也可以切换，改的只对当前这部片生效（剧集是这一部剧）。"
    case (.playback, .clearTrackMemory):
      let summary = "清除当前账号在这台 Apple TV 上记住的音轨、字幕和文本样式选择。下次播放时按首选语言、字幕模式和默认文本样式重新选择。"
      return !apiService.accountData.hasPreferenceAccount ? summary + "账号信息恢复后才能清除。" : summary
    case (.playback, .clearVersionMemory):
      let summary = "手动切换版本后，再次播放同一部电影或同一集时会优先使用上次的版本。清除后恢复自动选版。"
      return !apiService.accountData.hasPreferenceAccount ? summary + "账号信息恢复后才能清除。" : summary
    case (.playback, .moviePilotOnly):
      return "关闭时，本机有同服管理员登录且能确认你的 Emby 绑定用户，就优先直连。打开后，视频只通过 MoviePilot 中转。同一条目包含多个版本时将无法播放。更改后请重启 App。要保存观看进度，请在 MoviePilot 网页的“个人信息”里绑定媒体服务器账号。"
    case (.playback, .losslessSurroundAudio):
      return "蓝光原盘的 TrueHD、DTS-HD 等音轨按无损多声道播放，需要接功放或支持 eARC 的回音壁。音响只支持 ARC 时，打开后会失去环绕声，只剩左右两个声道；不确定请保持关闭。"
    case (.memoryOptimization, .memoryOptimizationMode(let mode)):
      return memoryOptimizationModeDescription(for: mode)
    case (.accounts, .account(let id)):
      guard let book = accountBook else { break }
      if id == book.currentAccountID { return "正在使用的账号。长按可以退出登录或移除。" }
      return book.account(id)?.needsSignIn == true
        ? "选择后输入密码，即可切换到这个账号。长按可移除。"
        : "选择即可切换到这个账号。长按可移除。"
    case (.accounts, .addAccount):
      return "登录同一台或其他 MoviePilot 上的账号，登录成功后切换过去。"
    case (.accounts, .logout):
      return "退出后账号留在列表里，下次使用要重新输入密码。"
    case (.accounts, .removeCurrentAccount):
      return "从这台 Apple TV 删除这个账号的登录信息、设置、搜索记录和播放记忆。"
    case (.accounts, .selectAccountAtLaunch):
      return "打开后，每次打开 App 先选择账号。从主屏卡片打开时不问。"
    default:
      break
    }

    switch page {
    case .root:
      return nil
    case .connection:
      return "查看当前登录状态、服务器地址和后端连接状态。"
    case .accounts:
      return "管理这台 Apple TV 上的 MoviePilot 账号。"
    case .changelog:
      return "查看 MoviePilot TV 各版本的更新摘要、完整改动和后端兼容版本。"
    case .licenses:
      return Self.licensesDescription
    case .logs:
      return "查看本机保存的应用日志，可按级别和时间筛选，最长保留 7 天。"
    case .mediaSourceSelection:
      return "设置聚合搜索默认使用的媒体来源。（只影响 TV 端）"
    case .memoryOptimization:
      return memoryOptimizationDescription
    case .siteSelection:
      return "设置资源搜索默认使用的站点。（只影响 TV 端）"
    case .subtitleSiteSelection:
      return "设置字幕搜索默认使用的站点。（只影响 TV 端）"
    case .hardFilter:
      return "在资源搜索结果中，隐藏不符合要求的资源。（只影响 TV 端）"
    case .softFilter:
      return "在资源搜索结果中，将不符合要求的资源灰置于结果末尾。（只影响 TV 端）"
    case .topShelfSelection, .topShelfRecommendations:
      return "选择 Apple TV 主屏幕显示的内容。"
    case .topShelfExplore, .topShelfExploreSources, .topShelfExploreField:
      return "按这套探索条件更新主屏内容。保存后生效，不影响探索页的筛选。"
    case .recommendation:
      return "设置推荐页显示哪些货架，以及货架的顺序。选「调整顺序」后，按一下拿起一行，上下滑动移动，再按一下放下。"
    case .exploreContent:
      return "设置探索页显示哪些数据源，以及数据源的顺序。选「调整顺序」后，按一下拿起一行，上下滑动移动，再按一下放下。"
    case .playback:
      return "设置应用内播放。"
    }
  }

  private static let licensesDescription = "查看本应用使用的开源软件和它们的许可。"

  private var memoryOptimizationDescription: String {
    "开启后，及时释放暂时看不到的图片，减少内存占用。往回滚动或返回页面时，图片可能需要重新加载。"
  }

  private func memoryOptimizationModeDescription(for mode: MemoryOptimizationMode) -> String {
    switch mode {
    case .automatic:
      return "能在应用内播放时关闭，让浏览更流畅；其他情况下开启。"
    case .enabled:
      return memoryOptimizationDescription
    case .disabled:
      return "保留已加载的图片，滚动和返回页面更流畅，但占用更多内存。"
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
    siteChoiceLabel(viewModel.defaultSearchSites)
  }

  private var subtitleSiteButtonLabel: String {
    siteChoiceLabel(viewModel.defaultSubtitleSearchSites)
  }

  private func siteChoiceLabel(_ sites: Set<Int>) -> String {
    if sites.isEmpty {
      return "全部站点"
    } else if sites.count == 1 {
      if let site = viewModel.availableSites.first(where: { sites.contains($0.id) }) {
        return site.name
      }
      return "1 个站点"
    } else {
      return "\(sites.count) 个站点"
    }
  }

  private var mediaSourceButtonLabel: String {
    viewModel.defaultMediaSearchSource.map(mediaSources.title(for:)) ?? "默认"
  }

}

/// 设置页盖上的账号表单。按目标区分，同一个表单重复打开不换身份。
private struct AccountFormRequest: Identifiable {
  let mode: AccountSignInView.Mode

  var id: String {
    switch mode {
    case .add: "add"
    case .relogin(let account): "relogin-\(account.id.uuidString)"
    }
  }
}

private enum SystemSettingsDetailItem: Identifiable {
  case changelog(AppChangelogEntry)
  case license(ThirdPartyNotice)
  case log(LogRecord)

  var id: String {
    switch self {
    case .changelog(let entry):
      return "changelog-\(entry.id)"
    case .license(let notice):
      return "license-\(notice.id)"
    case .log(let record):
      return "log-\(record.id.uuidString)"
    }
  }
}

enum SystemSettingsPage: Hashable {
  case root
  case connection
  case accounts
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
  case topShelfSelection
  case topShelfRecommendations
  case topShelfExplore
  case topShelfExploreSources
  case topShelfExploreField(String)
  case playback
}

/// 设置页左侧的图标：按页面决定，和账号有关的位置换成账号头像。
/// 给某个二级页换图标：把图片放进 `Assets.xcassets`，再在 `resolve` 里给这个页面加一个分支。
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
      return item == .accounts ? currentAccount : .logo
    case .accounts:
      // 停在某个账号上时显示它；停在其他按钮上，或那个账号刚被移除时，显示当前账号。
      if case .account(let id)? = item, accountIDs.contains(id) { return .account(id) }
      return currentAccount
    default:
      return .logo
    }
  }
}

enum SystemSettingsFocus: Hashable {
  case connection
  case accounts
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
  case episodeTrialRule
  case playbackSettings
  case inAppPlayback
  case upscalesFullHDVideo
  case losslessSurroundAudio
  case audioLanguage, subtitleLanguage, subtitleMode, defaultTextStyle, clearTrackMemory,
    clearVersionMemory
  case moviePilotOnly
  case defaultOpenTMDBDetail
  case preloadTMDBDetails
  case focusEmphasis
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
