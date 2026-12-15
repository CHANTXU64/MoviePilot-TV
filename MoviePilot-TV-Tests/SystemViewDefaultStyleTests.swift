import UIKit
import XCTest

@testable import MoviePilot_TV

final class SystemViewDefaultStyleTests: XCTestCase {
  func testTopShelfSelectionHasIndependentRootSectionInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let start = try XCTUnwrap(source.range(of: "private var recommendationPage:"))
    let end = try XCTUnwrap(source.range(of: "private var topShelfSelectionOptions:"))
    let recommendationPage = source[start.lowerBound..<end.lowerBound]
    XCTAssertFalse(recommendationPage.contains("topShelfManager"))
    XCTAssertFalse(recommendationPage.contains("Picker("))
    XCTAssertTrue(source.contains("section(\"Apple TV 主屏\")"))
    XCTAssertTrue(source.contains("\"主屏显示内容\""))
    let rootStart = try XCTUnwrap(source.range(of: "private var rootPage:"))
    let rootEnd = try XCTUnwrap(source.range(of: "private var connectionPage:"))
    XCTAssertTrue(source[rootStart.lowerBound..<rootEnd.lowerBound].contains("topShelfSettings"))
  }

  func testTopShelfSettingsLeadsRootSettingsSectionsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let rootStart = try XCTUnwrap(source.range(of: "private var rootPage:"))
    let rootEnd = try XCTUnwrap(source.range(of: "private var connectionPage:"))
    let rootPage = source[rootStart.lowerBound..<rootEnd.lowerBound]
    let topShelf = try XCTUnwrap(rootPage.range(of: "topShelfSettings"))
    let subscriptions = try XCTUnwrap(rootPage.range(of: "if canConfigureSubscriptions"))
    let recommendation = try XCTUnwrap(rootPage.range(of: "section(\"推荐页\")"))

    XCTAssertLessThan(topShelf.lowerBound, subscriptions.lowerBound)
    XCTAssertLessThan(topShelf.lowerBound, recommendation.lowerBound)
  }

  func testSystemViewDoesNotUsePrivateSettingsImplementation() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains("struct SystemView: View"))
    XCTAssertFalse(source.contains("TVSettingsView("))
    XCTAssertFalse(source.contains("PrivateTVSettings"))
    XCTAssertFalse(source.contains("TVSettingKit"))
    XCTAssertFalse(source.contains("_TSK"))
  }

  func testBackendVersionObserverDefersInitialSessionReplayUntilStartup() throws {
    let source = try Self.source(at: "MoviePilot-TV/ViewModels/ContentViewModel.swift")
    let sessionPublisher = try XCTUnwrap(source.range(of: "apiService.$session"))
    let store = try XCTUnwrap(
      source.range(
        of: ".store(in: &cancellables)",
        range: sessionPublisher.upperBound..<source.endIndex
      )
    )
    let subscription = source[sessionPublisher.lowerBound..<store.upperBound]

    XCTAssertTrue(
      subscription.contains(
        "session.token != nil, self.didPrepareStartup, !self.isRefreshingStartupSession"
      )
    )
  }

  func testStatusTabSelectionDrivesAuthoritativeTransferHistoryRefresh() throws {
    let contentSource = try Self.source(at: "MoviePilot-TV/Views/ContentView.swift")
    let statusSource = try Self.source(at: "MoviePilot-TV/Views/Pages/StatusView.swift")
    let historySource = try Self.source(
      at: "MoviePilot-TV/Views/Pages/TransferHistoryView.swift"
    )

    XCTAssertTrue(contentSource.contains("StatusView(isSelected: selectedTab == .status)"))
    XCTAssertTrue(statusSource.contains("TransferHistoryView("))
    XCTAssertTrue(statusSource.contains("viewModel: transferHistoryViewModel"))
    XCTAssertTrue(statusSource.contains("keepsRowsMounted: TransferHistoryView.shouldMountRows("))
    XCTAssertTrue(historySource.contains(".task(id: isSelected)"))
    XCTAssertTrue(historySource.contains("await Self.runAutoRefresh("))
  }

  func testRecommendTabSelectionDrivesSuccessEmptyReactivation() throws {
    let contentSource = try Self.source(at: "MoviePilot-TV/Views/ContentView.swift")
    let recommendSource = try Self.source(at: "MoviePilot-TV/Views/Pages/RecommendView.swift")

    XCTAssertNotNil(contentSource.range(
      of: #"RecommendView\(\s*isSelected: selectedTab == \.recommend[,)]"#,
      options: .regularExpression
    ))
    XCTAssertTrue(recommendSource.contains(".task(id: isSelected)"))
    XCTAssertTrue(recommendSource.contains("guard isSelected else { return }"))
    XCTAssertTrue(recommendSource.contains("await viewModel.refreshSources()"))
  }

  func testTransferHistoryMutationIntentsCarryTheirSourceSession() throws {
    let source = try Self.source(
      at: "MoviePilot-TV/Views/Pages/TransferHistoryView.swift"
    )

    XCTAssertTrue(source.contains("let sourceSession = viewModel.captureMutationSession()"))
    XCTAssertTrue(source.contains("TransferHistoryItemMutationIntent("))
    XCTAssertTrue(source.contains("TransferHistoryBatchMutationIntent("))
    XCTAssertTrue(source.contains("sourceSession: intent.sourceSession"))
    XCTAssertTrue(source.contains("sourceSession: sourceSession"))
  }

  func testSystemViewKeepsConnectionAppInfoAndChangelogEntryPoints() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let viewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/SystemViewModel.swift")

    XCTAssertTrue(source.contains("\"连接与APP信息\""))
    XCTAssertTrue(source.contains("\"连接\""))
    XCTAssertTrue(source.contains("\"APP 信息\""))
    XCTAssertTrue(source.contains("\"版本更新历史\""))
    XCTAssertTrue(source.contains("row(\"版本更新历史\", showsDisclosure: true)"))
    XCTAssertTrue(source.contains("push(.changelog)"))
    XCTAssertTrue(source.contains("\"MoviePilot TV APP\""))
    XCTAssertTrue(source.contains("密码安全提示：请勿将 MoviePilot 密码与其他服务共用"))
    XCTAssertTrue(source.contains("Apple 钥匙串不可用时，本 App 会自动降级为明文持久化密码"))
    XCTAssertTrue(viewModelSource.contains("已登录（Apple 钥匙串安全存储）"))
    XCTAssertTrue(viewModelSource.contains("已登录（密码明文非安全存储）"))
    XCTAssertFalse(source.contains("\"连接与版本\""))
  }

  func testUpdateNoticeOnlyChecksWhenSettingsTabIsSelectedInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains(".onChange(of: isSelected)"))
    XCTAssertTrue(source.contains("guard isSelected, updateNotice == nil else { return }"))
    XCTAssertTrue(source.contains("AppChangelog.markPresented(entry)"))
    XCTAssertTrue(source.contains("presenting: updateNotice"))
  }

  func testChangelogSheetUsesSharedReadingSheetInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains("ReadingSheet(title: entry.version, blocks: Self.changelogBlocks(entry))"))
    XCTAssertTrue(source.contains("value: \"\\(entry.releaseDate) · MoviePilot \\(entry.compatibleMoviePilotVersion)\""))
  }

  /// 更新历史详情：发布日期在最前，空小节不出现，条目带「•」前缀。
  func testChangelogBlocksListDateThenNonEmptySections() {
    let entry = AppChangelogEntry(
      version: "v9.9.9",
      releaseDate: "2026-11-03",
      compatibleMoviePilotVersion: "v3.2.3",
      highlights: ["亮点"],
      updates: [],
      fixes: ["修复一", "修复二"],
      optimizations: []
    )
    let blocks = SystemView.changelogBlocks(entry)
    XCTAssertEqual(blocks.map { String($0.text.characters) }, ["2026-11-03", "更新内容", "• 亮点", "修复", "• 修复一", "• 修复二"])
    XCTAssertEqual(blocks.map(\.style), [.secondary, .heading, .secondary, .heading, .secondary, .secondary])
  }

  func testReleaseWorkflowUsesMainChangelogAsReleaseNotesSource() throws {
    let source = try Self.source(at: ".agents/prompts/release.md")

    XCTAssertTrue(source.contains("## 更新内容"))
    XCTAssertTrue(source.contains("### 新增功能"))
    XCTAssertFalse(source.contains("## 主要更新"))
    XCTAssertTrue(source.contains("### 兼容版本"))
    XCTAssertTrue(
      source.contains("自 v0.100.0 起，摘要（`highlights`）不写兼容 MoviePilot 版本。")
    )
    XCTAssertTrue(source.contains("写成：`兼容 MoviePilot 后端 v最低 至 v最高。`"))
    XCTAssertTrue(
      source.contains("`compatibleMoviePilotVersion` 仍然只保存最高版本这一个版本号。")
    )
    XCTAssertTrue(source.contains("`highlights` → `更新内容` 标题下最前面的摘要条目"))
    XCTAssertTrue(source.contains("新版本信息未提交并推送到 `main` 前，不得创建 GitHub Release"))
    XCTAssertTrue(source.contains("保持文字和顺序一致"))
  }

  func testSearchSettingsAndHeaderKeepPermissionAndLayoutContract() throws {
    let systemSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let searchSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SearchView.swift")

    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["case .mediaSourceSelection:", "if canConfigureRecommendations {"]
      )
    )
    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["case .siteSelection:", "if canConfigureSearch {"]
      )
    )
    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["if canConfigureRecommendations {", "section(\"聚合搜索\")"]
      )
    )
    // 搜索页、资源搜索、字幕搜索三个分区在设置页里的先后顺序。
    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["section(\"聚合搜索\")", "section(\"资源搜索\")", "section(\"字幕搜索\")"]
      )
    )
    // 搜索类型放进系统范围栏，提示文字与操作行都跟当前标签走；页面不再提供来源选择。
    XCTAssertTrue(searchSource.contains(".searchScopes($viewModel.searchType)"))
    XCTAssertTrue(searchSource.contains("prompt: viewModel.searchType.searchPrompt"))
    // 站点那一行要放进各结果滚动区的 header：放在滚动区外，键盘收起时它不跟着动，上面会空出一大块。
    for resultView in ["PagedResourceResultsView(", "TorrentsResultView(", "SubtitleResultsBody("] {
      XCTAssertTrue(
        containsTokensInOrder(searchSource, [resultView, "actionRow", "}"]),
        "\(resultView) 的 header 要带上站点那一行")
    }
    XCTAssertTrue(searchSource.contains("private var preSearchContent: some View"))
    XCTAssertTrue(searchSource.contains(".disabled(!viewModel.canSubmitSearch)"))
    XCTAssertTrue(searchSource.contains("Text(type.scopeTitle).tag(type)"))
    // 范围栏的候选必须来自按权限过滤后的列表，不能写死三种。
    XCTAssertTrue(searchSource.contains("ForEach(availableSearchTypes)"))
    // 切搜索范围只是把字幕结果视图换下去，搜索本身要继续跑；停搜由页面级生命周期负责。
    XCTAssertTrue(searchSource.contains("stopsSearchOnDisappear: false"))
    XCTAssertFalse(searchSource.contains("mediaSources"))
    XCTAssertFalse(searchSource.contains("visibleFilterSearchType"))
  }

  func testSubscriptionCompatibilityChecklistTracksPermissionContractRisk() throws {
    let source = try Self.source(at: "docs/subscription-compatibility-checklist.md")

    XCTAssertTrue(source.contains("## 订阅权限与快照"))
    XCTAssertTrue(source.contains("permissions.subscribe"))
    XCTAssertTrue(source.contains("GET /subscribe/"))
    XCTAssertTrue(source.contains("普通用户与超级用户"))
    XCTAssertTrue(source.contains("不要把“过滤异常记录”当成长期契约"))
    XCTAssertTrue(source.contains("best_version"))
    XCTAssertTrue(source.contains("完整 PUT"))
    XCTAssertTrue(source.contains("订阅写入、状态修改、搜索、重置、删除和 Fork"))
    XCTAssertTrue(source.contains("MoviePilot v2.15.3 起"))
    XCTAssertTrue(source.contains("同一媒体同一季可以存在不同剧集组的订阅"))
    XCTAssertTrue(source.contains("这与后端已按剧集组区分查重/存在性的行为并不对称"))
  }

  func testSubscribeSeasonViewHidesAvailabilityBadgeWhenStatusTextIsNil() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SubscribeSeasonView.swift")

    XCTAssertTrue(source.contains("let bottomLeft = statusText.map"))
    XCTAssertTrue(source.contains("bottomLeftText: bottomLeft"))
  }

  func testSystemViewExitHandlersOnlyRunWhenSettingsTabIsActiveInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(
      source.contains("isEnabled: !topShelfPresentation.blocksInteraction && isSelected && isActive && page == .root")
    )
    XCTAssertTrue(
      source.contains(
        "&& !showAppInfo && updateNotice == nil && selectedDetail == nil"
      )
    )
    XCTAssertTrue(source.contains("&& !showLogoutConfirmation"))
    XCTAssertTrue(source.contains("guard windowHasNoPresentedContent() else { return }"))
    XCTAssertTrue(source.contains(".systemSettingsExitCommand("))
    XCTAssertTrue(source.contains("page != .root"))
  }

  func testLogViewerPageFiltersLevelAndTimeThenShowsLogCardsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/LogViewerView.swift")

    XCTAssertTrue(source.contains("Toggle(\"记录日志\", isOn: $viewModel.isRecordingEnabled)"))
    XCTAssertTrue(source.contains("Picker(\"级别\", selection: $viewModel.levelFilter)"))
    XCTAssertTrue(source.contains("Picker(\"时间\", selection: $viewModel.timeFilter)"))
    XCTAssertTrue(source.contains(".pickerStyle(.menu)"))
    XCTAssertTrue(source.contains("HStack(spacing: 24)"))
    XCTAssertTrue(source.contains(".focusSection()"))
    XCTAssertNotNil(source.range(of: "equals: .logDownRedirector"))
    XCTAssertNotNil(
      source.range(
        of: "focusedItem.wrappedValue == .logRecording\n                || focusedItem.wrappedValue == .logDownRedirector"
      )
    )
    XCTAssertNotNil(source.range(of: ".focusEffectDisabled()"))
    XCTAssertNotNil(source.range(of: "focusedItem.wrappedValue = .logLevelFilter"))
    XCTAssertNil(source.range(of: "UIFocusGuide"))
    XCTAssertNil(source.range(of: "onMoveCommand"))
    XCTAssertNil(source.range(of: "prefersDefaultFocus"))
    XCTAssertNil(source.range(of: "@Namespace"))
    let levelPicker = try XCTUnwrap(source.range(of: "Picker(\"级别\", selection: $viewModel.levelFilter)"))
    let timePicker = try XCTUnwrap(source.range(of: "Picker(\"时间\", selection: $viewModel.timeFilter)"))
    XCTAssertLessThan(levelPicker.lowerBound, timePicker.lowerBound)
    XCTAssertTrue(source.contains("ScrollView(.vertical)"))
    XCTAssertTrue(source.contains("LazyVStack(alignment: .leading, spacing: 28)"))
    XCTAssertTrue(source.contains("var body: some View {\n    ScrollView(.vertical)"))
    XCTAssertTrue(source.contains(".lineLimit(6)"))
    XCTAssertTrue(source.contains("@ObservedObject var viewModel: LogViewerViewModel"))
    XCTAssertTrue(source.contains("struct LogRecordDetailSheet: View"))
    XCTAssertTrue(source.contains("ReadingSheet("))
    XCTAssertFalse(source.contains("@StateObject"))
    XCTAssertFalse(source.contains(".sheet("))
    XCTAssertTrue(source.contains("Text(record.message)"))
    XCTAssertTrue(source.contains(".font(.caption.bold())"))
    XCTAssertFalse(source.contains("record.fileName"))
    XCTAssertFalse(source.contains("record.function"))
    XCTAssertFalse(source.contains("record.line"))
    XCTAssertFalse(source.contains("全部"))

    let emptyStateMatches = source.components(separatedBy: "没有符合条件的日志")
    XCTAssertEqual(emptyStateMatches.count - 1, 1)
  }

  func testSystemViewExposesLogViewerAtBottomOfRootPageInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let rootStart = try XCTUnwrap(source.range(of: "private var rootPage:"))
    let rootEnd = try XCTUnwrap(source.range(of: "private var connectionPage:"))
    let rootPage = source[rootStart.lowerBound..<rootEnd.lowerBound]

    XCTAssertFalse(rootPage.contains("section(\"诊断\")"))
    XCTAssertTrue(rootPage.contains("section(\"连接与APP信息\")"))
    XCTAssertTrue(rootPage.contains("\"查看日志\""))
    XCTAssertTrue(rootPage.contains("push(.logs)"))
    XCTAssertTrue(source.contains("if page == .logs"))
    XCTAssertNotNil(source.range(of: "LogViewerView("))
    XCTAssertTrue(source.contains("viewModel: logViewerViewModel"))
    XCTAssertNotNil(source.range(of: "focusedItem: $focusedItem"))
    XCTAssertTrue(source.contains("selectedRecord: selectedLogRecordBinding"))
    XCTAssertTrue(source.contains("@StateObject private var logViewerViewModel"))
    XCTAssertNotNil(source.range(of: ".sheet(item: $selectedDetail)"))
    XCTAssertNotNil(source.range(of: "selectedDetail = .changelog(entry)"))
    XCTAssertNotNil(source.range(of: "case .log(let record):"))
    XCTAssertNotNil(source.range(of: "LogRecordDetailSheet(record: record)"))
    XCTAssertNil(source.range(of: ".sheet(item: $selectedLogRecord)"))
    XCTAssertNil(source.range(of: ".sheet(item: $selectedChangelogEntry)"))
    XCTAssertFalse(source.contains("isPresentingLogDetail"))
    XCTAssertFalse(source.contains("case logEntry"))
    XCTAssertNil(source.range(of: "equals: .logEntry"))
    XCTAssertNotNil(source.range(of: "target = .logRecording"))
    XCTAssertTrue(source.contains("case logRecording"))

    let section = try XCTUnwrap(rootPage.range(of: "section(\"连接与APP信息\")"))
    let changelog = try XCTUnwrap(rootPage.range(of: "push(.changelog)"))
    let logs = try XCTUnwrap(rootPage.range(of: "push(.logs)"))
    XCTAssertLessThan(section.lowerBound, changelog.lowerBound)
    XCTAssertLessThan(changelog.lowerBound, logs.lowerBound)
  }

  func testAppBootstrapsPersistentLoggingOutsideTestsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/App/MoviePilot-TVApp.swift")

    XCTAssertTrue(source.contains("Self.bootstrapLogging()"))
    XCTAssertTrue(source.contains("NSClassFromString(\"XCTestCase\") == nil"))
    XCTAssertTrue(source.contains("PersistentLogHandler(store: .shared)"))
    XCTAssertTrue(source.contains("MultiplexLogHandler"))
    XCTAssertTrue(source.contains("PersistentLogStore.shared.pruneExpired()"))
  }

  func testSystemViewRefreshButtonStaysFocusableWhileRefreshing() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let viewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/SystemViewModel.swift")

    XCTAssertFalse(source.contains(".disabled(viewModel.isRefreshing)"))
    XCTAssertTrue(viewModelSource.contains("guard !isRefreshing else { return }"))
  }

  /// 刷新凭据的结果必须落在按钮那一行内，不能退回下方另起一行的「最近状态」。
  func testRefreshCredentialOutcomeRendersInsideTheButtonRowInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    // 结果有产出处，并且真的被按钮行引用（定义本身算一次，所以至少要出现两次）。
    XCTAssertGreaterThanOrEqual(
      source.components(separatedBy: "refreshCredentialValue").count - 1, 2,
      "刷新结论必须有产出处和按钮行内的使用处")

    // 旧的「最近状态」staticRow 必须已经移除，否则会出现两处结论。
    XCTAssertFalse(source.contains("\"最近状态\""))

    // 失败用现成的「图标 + 文本」标签表达，不再把「刷新失败」写成字。
    XCTAssertTrue(source.contains("SheetInfoTag(systemImage: AppSymbol.failure"))

    // 相对时间要跟时钟走；.everyMinute 固定在分钟边界，不会随 body 重算重新锚定。
    XCTAssertTrue(source.contains("TimelineView(.everyMinute)"))

    // 标题优先保宽只给这一行开；共享 row 的其它行仍是同优先级，动态长标题不会挤掉右侧状态。
    XCTAssertTrue(source.contains("prioritizesTitle: true"))
    XCTAssertTrue(source.contains(".layoutPriority(prioritizesTitle ? 1 : 0)"))

    // VoiceOver 读不到左侧预览栏，失败的下一步要接到这一行的提示上。
    XCTAssertTrue(source.contains(".accessibilityHint(refreshAccessibilityHint)"))
    XCTAssertTrue(source.contains("return failure.guidance"))
  }

  func testMissingPersistedFilterRuleDoesNotDisplayAsNoFilter() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains("guard let ruleId else { return \"不过滤\" }"))
    XCTAssertTrue(
      source.contains("return viewModel.customFilterRules.first(where: { $0.id == ruleId })?.name ?? \"规则未加载\"")
    )
    XCTAssertFalse(source.contains("?.name ?? \"不过滤\""))
  }

  func testLogoutRequiresConfirmationAlert() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains("@State private var showLogoutConfirmation = false"))
    XCTAssertTrue(source.contains("showLogoutConfirmation = true"))
    XCTAssertTrue(source.contains(".alert(\"退出登录\", isPresented: $showLogoutConfirmation)"))
    XCTAssertTrue(source.contains("Button(\"确认退出登录\", role: .destructive)"))
    XCTAssertTrue(source.contains("viewModel.logout()"))
    XCTAssertFalse(source.contains("APIService.shared.logout()"))
  }

  func testSettingsPreviewUsesGlassLogoAsset() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains("Image(\"SettingsLogoGlass\")"))
    XCTAssertFalse(source.contains("Image(\"App Icon\")"))
  }

  func testPreviewKeepsSettingsListAtOriginalLeadingPosition() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")

    XCTAssertTrue(source.contains("private static let previewWidth: CGFloat = 600"))
    XCTAssertTrue(source.contains("private static let horizontalPadding: CGFloat = 240"))
    XCTAssertTrue(source.contains("private static let columnSpacing: CGFloat = 210"))
    XCTAssertFalse(source.contains("private static let columnSpacing: CGFloat = 270"))
  }

  /// 会话切换时的清理已由 `SessionScope` 生命周期保证，行为回归见
  /// `SessionResourceIsolationTests.testMediaPreloaderPreservesSameAccountRefreshAndClearsAccountSwitchSynchronously`；
  /// 这里只保留“预载缓存不得自建并行淘汰机制”的接线守卫。
  func testMediaPreloaderKeepsNoParallelCacheEvictionInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/ViewModels/MediaPreloader.swift")

    XCTAssertFalse(source.contains("maxCacheSize"))
    XCTAssertFalse(source.contains("accessOrder"))
    XCTAssertFalse(source.contains("evictIfNeeded"))
  }

  func testMediaDetailHeaderFocusOnlyTargetsVisiblePermittedActionsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    let containerSource = try Self.source(
      at: "MoviePilot-TV/Views/Pages/MediaDetailContainerView.swift"
    )

    XCTAssertTrue(source.contains("@ObservedObject private var apiService = APIService.shared"))
    XCTAssertTrue(source.contains("private var canJumpToTMDB: Bool"))
    XCTAssertTrue(source.contains("private var preferredHeaderFocus: ButtonField?"))
    XCTAssertTrue(source.contains("if presentationStyle == .standard, !hasAppeared {"))
    XCTAssertTrue(source.contains("if let preferredHeaderFocus {"))
    XCTAssertFalse(source.contains("isFocusEnabled"))
    XCTAssertFalse(source.contains("requestPreferredHeaderFocus"))
    XCTAssertFalse(source.contains(".defaultFocus($focusedButton, preferredHeaderFocus)"))
    XCTAssertTrue(source.contains("private var shouldShowOtherInfo: Bool"))
    XCTAssertTrue(source.contains("case play, subscribe, search, otherInfo"))
    // 播放按钮只在可应用内播放时出现，焦点目标随之存在。
    XCTAssertTrue(source.contains("let playbackTarget = viewModel.inAppPlaybackTarget"))
    XCTAssertTrue(
      source.contains("if playbackTarget != nil || viewModel.showsPlayButtonPlaceholder {"))
    XCTAssertFalse(source.contains("equals: .tmdbJump"))
    XCTAssertTrue(source.contains(".focused($focusedButton, equals: .otherInfo)"))
    // 渐进渲染：加载期头部按钮仍可聚焦（保证焦点进详情页、Menu 能 pop 而非退出 App），
    // 但 action 门禁忽略按下；只有第二页内容用 disabled 挡焦点。
    XCTAssertTrue(source.contains("guard allowsRequests, !isEntryLoading else { return }"))
    // 第二页内容在加载期、以及第一页显示时焦点不在头部按钮上（例如停在 Tab 栏）时退出焦点树。
    // 头部按钮有两个焦点来源，TMDB 和跳转媒体库走 `focusedAuxiliaryHeader`，漏一个就会锁死第二页。
    XCTAssertTrue(source.contains("private var locksContentPage: Bool"))
    XCTAssertTrue(source.contains("!showContentPage && focusedButton == nil && focusedAuxiliaryHeader == nil"))
    XCTAssertTrue(source.contains(".focused($focusedAuxiliaryHeader, equals: .tmdb)"))
    XCTAssertTrue(source.contains(".focused($focusedAuxiliaryHeader, equals: .library)"))
    XCTAssertEqual(
      source.components(separatedBy: ".disabled(isEntryLoading || locksContentPage)").count - 1, 1)
    // 加载期被 disabled 的位置逐条登记：订阅、搜索菜单按钮和 TMDB 按钮保持可聚焦，焦点照样能进详情页。
    // 按 `.disabled(...)` 的完整参数比对，不依赖条件的书写顺序或换行；新增一处就会失败。
    var entryLoadingDisables: [String] = []
    var searchStart = source.startIndex
    while let open = source.range(of: ".disabled(", range: searchStart..<source.endIndex) {
      var depth = 1
      var index = open.upperBound
      while index < source.endIndex, depth > 0 {
        if source[index] == "(" { depth += 1 } else if source[index] == ")" { depth -= 1 }
        index = source.index(after: index)
      }
      let argument = String(source[open.upperBound..<source.index(before: index)])
      if argument.contains("isEntryLoading") { entryLoadingDisables.append(argument) }
      searchStart = index
    }
    XCTAssertEqual(
      entryLoadingDisables.sorted(),
      [
        "isEntryLoading || locksContentPage",  // 第二页内容
        "playbackTarget == nil || isEntryLoading || !allowsRequests",  // 播放
        "!isDoubanButtonReady || isEntryLoading",  // 豆瓣
        "isEntryLoading || !allowsRequests",  // 来源跳转
        "libraryAppURL == nil || isEntryLoading || !allowsRequests",  // 跳转媒体库
        "!allowsRequests || isEntryLoading",  // 搜索菜单里的菜单项，菜单按钮本身仍可聚焦
      ].sorted(),
      "加载期新增 disabled 前先确认焦点仍能进详情页，再登记到这里")
    // 搜索菜单的 disabled 只挂在菜单项上：挪到外层菜单按钮，加载期按钮就失去焦点资格。
    let searchItemsDisabled = try XCTUnwrap(source.range(of: ".disabled(!allowsRequests || isEntryLoading)"))
    let afterSearchItems = source[searchItemsDisabled.upperBound...]
      .drop(while: { $0.isWhitespace })
    XCTAssertTrue(afterSearchItems.hasPrefix("} label: {"), "disabled 必须紧接在搜索菜单内容的末尾")
    XCTAssertTrue(
      afterSearchItems.dropFirst("} label: {".count).drop(while: { $0.isWhitespace })
        .hasPrefix("Image(systemName: AppSymbol.searchMenu)"),
      "紧随其后的是搜索菜单按钮本身")
    XCTAssertTrue(containerSource.contains("isEntryLoading: !isReady"))
    XCTAssertFalse(containerSource.contains(".allowsHitTesting(!isReady)"))
    XCTAssertFalse(containerSource.contains("isLoadingFocusAnchorFocused"))
    XCTAssertFalse(containerSource.contains(".focusable(!isReady)"))
    XCTAssertFalse(containerSource.contains(".disabled(!isReady)"))
  }

  func testMediaDetailSeasonInformationButtonStaysEnabled() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    // 目标分支把直接订阅门禁收口到 blocksHeaderSubscribe（取消中或订阅状态仍在等结论）。
    XCTAssertTrue(source.contains("!Self.blocksHeaderSubscribe("))
    XCTAssertTrue(source.contains("return isUnsubscribing || preloadTask.isDirectSubscriptionStatusPending"))
    XCTAssertFalse(
      source.contains(".disabled(detail.canDirectlySubscribe && viewModel.isUnsubscribing)")
    )
    XCTAssertTrue(
      source.contains("if detail.canDirectlySubscribe && viewModel.isUnsubscribing")
    )
    XCTAssertFalse(source.contains("|| isSeasonInformationUnavailable"))
    XCTAssertFalse(source.contains(".opacity(isSeasonInformationUnavailable"))
    XCTAssertTrue(source.contains("分季信息加载失败"))
    XCTAssertTrue(source.contains("暂无分季信息"))
  }

  func testLoginViewUsesSettingsLogoNotificationAndStableLoadingLabel() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/LoginView.swift")

    XCTAssertTrue(source.contains("@EnvironmentObject private var notificationManager: NotificationManager"))
    XCTAssertTrue(source.contains("Image(\"SettingsLogoGlass\")"))
    XCTAssertTrue(
      source.contains("LoadingIcon(systemImage: AppSymbol.account, isLoading: viewModel.isLoading)"))
    XCTAssertTrue(source.contains("Text(viewModel.isLoading ? \"登录中\" : \"登录\")"))
    XCTAssertTrue(source.contains("guard !viewModel.isLoading else { return }"))
    XCTAssertFalse(
      source.contains(
        ".disabled(viewModel.isLoading || viewModel.serverURL.isEmpty"
      )
    )
    XCTAssertTrue(source.contains("notificationManager.show(message: message, type: .error)"))
    XCTAssertFalse(source.contains("Image(systemName: \"film.stack.fill\")"))
    XCTAssertFalse(source.contains("Text(errorMessage)"))
    XCTAssertFalse(source.contains(".foregroundColor(.red)"))
  }

  func testHomeMediaHeaderPickerRowIsFocusSection() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/HomeView.swift")
    let start = try XCTUnwrap(source.range(of: "private struct MediaSectionView"))
    let end = try XCTUnwrap(source.range(of: "private struct MediaServerSearchMenuItems", range: start.upperBound..<source.endIndex))
    let mediaSection = String(source[start.lowerBound..<end.lowerBound])

    XCTAssertTrue(mediaSection.contains("Picker(\"服务器\", selection: $selectedServer)"))
    XCTAssertTrue(
      containsTrimmedLineSequence(
        mediaSection,
        [".padding(.horizontal, 8)", ".focusSection()"]
      )
    )
  }

  /// 订阅列表的电影/电视剧和试看菜单都要保留记录来源的直接详情入口。
  func testSubscriptionMenusKeepOriginalSourceEntry() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SubscriptionsView.swift")

    XCTAssertTrue(source.contains("private func navigateToSourceDetail"))
    XCTAssertTrue(source.contains("onViewSourceDetail: navigateToSourceDetail"))
    XCTAssertEqual(source.components(separatedBy: "if let sourceDetailTitle").count - 1, 2)
    XCTAssertTrue(source.contains("navigationCoordinator.push("))
    XCTAssertTrue(source.contains("subscribe.navigationMediaInfo()"))
  }

  @MainActor
  func testSubscriptionCancellationFailureUsesGlobalNotification() throws {
    let subscriptionsSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SubscriptionsView.swift")
    let detailSource = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    let failureMessage = SubscriptionCancelConfirmation.failureMessage

    XCTAssertEqual(failureMessage, "取消订阅失败，请重试")
    XCTAssertTrue(subscriptionsSource.contains("guard try await viewModel.deleteSubscribe(subscribe: item) else"))
    XCTAssertTrue(subscriptionsSource.contains("message: SubscriptionCancelConfirmation.failureMessage"))
    XCTAssertTrue(
      detailSource.contains("guard await viewModel.cancelSubscription(confirmation: confirmation) else")
    )
    XCTAssertTrue(detailSource.contains("message: SubscriptionCancelConfirmation.failureMessage"))
  }

  /// 除了 AppSymbol.swift，源码里不直接写 SF Symbols 图标名。只检查源码写法，不代表图标的实际显示。
  /// 两种写法都查：传给 `systemName:` / `systemImage:` / `icon:` 的字面量（含单个单词的图标名），
  /// 以及任何位置出现、在当前系统确实是图标的带点名字（如三元表达式里的 `"plus.circle"`）。
  func testAllSymbolsComeFromAppSymbolInSource() throws {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let appRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("MoviePilot-TV")
    let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil))
    var checked = 0
    for case let url as URL in enumerator where url.pathExtension == "swift" {
      guard url.lastPathComponent != "AppSymbol.swift" else { continue }
      let source = try String(contentsOf: url, encoding: .utf8)
      let message = "\(url.lastPathComponent) 里直接写了图标名，请改用 AppSymbol。"
      XCTAssertFalse(source.contains(#/(systemName|systemImage|icon)\s*:\s*"[a-z0-9]/#), message)
      let bareSymbols = source.matches(of: #/"([a-z0-9]+(?:\.[a-z0-9]+)+)"/#)
        .map { String($0.1) }
        .filter { UIImage(systemName: $0) != nil }
      XCTAssertEqual(bareSymbols, [], message)
      checked += 1
    }
    XCTAssertGreaterThan(checked, 50)
  }

  /// AppSymbol 里每个图标名在当前系统都能取到图标。不同意思可以共用一个图标，这里不检查重复。
  func testAppSymbolNamesAreResolvableInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Components/AppSymbol.swift")
    let names = source.matches(of: #/static let (\w+) = "([^"]+)"/#)
      .map { (constant: String($0.1), symbol: String($0.2)) }
    XCTAssertGreaterThan(names.count, 50)

    for name in names {
      XCTAssertNotNil(UIImage(systemName: name.symbol), "AppSymbol.\(name.constant)（\(name.symbol)）取不到图标。")
    }
  }

  func testSheetFeedbackAndLoadingStateUseSharedPatterns() throws {
    let sheetStyleSource = try Self.source(at: "MoviePilot-TV/Views/Components/SheetStyles.swift")
    let subscribeSheetSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/SubscribeSheet.swift")
    let subscribePanelSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/SubscribePanel.swift")
    let subscribeViewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/SubscribeSheetViewModel.swift")
    let reorganizeSheetSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/ReorganizeSheet.swift")
    let reorganizeViewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/ReorganizeViewModel.swift")
    let addDownloadSheetSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/AddDownloadSheet.swift")
    let addDownloadViewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/AddDownloadViewModel.swift")
    let transferSource = try Self.source(at: "MoviePilot-TV/Views/Pages/TransferHistoryView.swift")
    let subscriptionModifierSource = try Self.source(at: "MoviePilot-TV/Views/Components/SubscriptionModifier.swift")
    let forkSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/ForkSubscribeSheet.swift")

    XCTAssertFalse(sheetStyleSource.contains("struct SheetFeedbackView: View"))
    XCTAssertTrue(sheetStyleSource.contains("struct SheetActionButton: View"))
    XCTAssertTrue(sheetStyleSource.contains("guard !isLoading else { return }"))
    XCTAssertTrue(sheetStyleSource.contains(".disabled(isDisabled && !closesSheet)"))
    XCTAssertFalse(sheetStyleSource.contains(".disabled(isLoading || isDisabled)"))
    XCTAssertTrue(subscribePanelSource.contains("SheetActionButton("))
    XCTAssertTrue(reorganizeSheetSource.contains("SheetActionButton("))
    XCTAssertTrue(addDownloadSheetSource.contains("SheetActionButton("))
    // 出错提示统一用同一个组件，放在主按钮上方。
    let subtitleSheetSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/SubtitleDownloadSheet.swift")
    for source in [
      addDownloadSheetSource, reorganizeSheetSource, subscribePanelSource, forkSource, subtitleSheetSource,
    ] {
      XCTAssertTrue(source.contains("SheetRetryingMessage("))
      XCTAssertFalse(source.contains("feedbackMessage:"))
    }
    XCTAssertTrue(forkSource.contains("SheetActionButton("))
    XCTAssertTrue(forkSource.contains("SheetCompactPanel {"))
    XCTAssertTrue(subscribePanelSource.contains("title: isNew ? \"订阅\" : \"保存\""))
    XCTAssertTrue(subscribeSheetSource.contains("@State private var isSaveAttemptInFlight = false"))
    XCTAssertTrue(subscribeSheetSource.contains("isSaving: isSaveAttemptInFlight"))
    XCTAssertTrue(subscribeSheetSource.contains("guard !isSaveAttemptInFlight else { return }"))
    // 出错时按钮不换不藏：保存后失败不再把主按钮换成「关闭」。
    XCTAssertFalse(subscribePanelSource.contains("title: \"关闭\""))
    XCTAssertTrue(reorganizeSheetSource.contains("title: \"开始整理\""))
    XCTAssertTrue(addDownloadSheetSource.contains("title: \"下载\""))
    XCTAssertTrue(forkSource.contains("title: \"复用订阅\""))
    XCTAssertFalse([subscribeSheetSource, subscribePanelSource, reorganizeSheetSource, addDownloadSheetSource, forkSource].contains { $0.contains("失败，重试") })
    XCTAssertFalse(subscribeSheetSource.contains("NotificationManager"))
    XCTAssertFalse(subscribePanelSource.contains("NotificationManager"))
    XCTAssertFalse(reorganizeSheetSource.contains("NotificationManager"))
    XCTAssertFalse(addDownloadSheetSource.contains("NotificationManager"))
    XCTAssertFalse(addDownloadSheetSource.contains(".onChange(of: viewModel.errorMessage"))
    XCTAssertTrue(subscribeViewModelSource.contains("guard !isSaving else { return false }"))
    XCTAssertTrue(reorganizeViewModelSource.contains("guard !isSubmitting else { return false }"))
    XCTAssertTrue(
      reorganizeViewModelSource.contains("guard !isPreviewing, !isSubmitting else { return .notGenerated }")
    )
    XCTAssertTrue(reorganizeSheetSource.contains("(await viewModel.preview()).shouldPresent"))
    XCTAssertTrue(addDownloadViewModelSource.contains("guard !isSubmitting else { return }"))
    XCTAssertTrue(forkSource.contains("guard !isForking else { return }"))
    XCTAssertTrue(addDownloadViewModelSource.contains("下载设置没有加载完成，请重试。"))
    XCTAssertTrue(addDownloadViewModelSource.contains("暂时无法添加下载，请稍后重试。"))
    XCTAssertFalse(addDownloadViewModelSource.contains("error.localizedDescription"))
    XCTAssertTrue(transferSource.contains("notificationManager.show(message: message, type: .error)"))
    XCTAssertTrue(subscriptionModifierSource.contains("notificationManager.show(message: handler.notificationMessage, type: handler.notificationType)"))
    XCTAssertFalse(subscriptionModifierSource.contains(".alert(alertTitle, isPresented: $showAlert)"))
    XCTAssertTrue(forkSource.contains("subscriptionHandler.forkErrorMessage"))
  }

  func testReorganizeSheetUsesSheetRowSourceButtonPreviewSheetAndBackgroundSubmit() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Sheets/ReorganizeSheet.swift")

    XCTAssertTrue(
      containsTokensInOrder(source, ["case .mediaSource:", "SheetPicker(", "case .mediaId:"])
    )
    XCTAssertTrue(source.contains("sources.options(including: viewModel.mediaSource).map"))
    XCTAssertTrue(
      source.contains(
        "viewModel.isEpisodeGroupsLoading ? \"正在加载…\" : nil"
      )
    )
    XCTAssertFalse(source.contains("Picker(\"媒体来源\""))
    XCTAssertFalse(source.contains("private var sourceButtons: some View"))
    XCTAssertFalse(source.contains(".disabled((viewModel.form.type_name ?? \"\").isEmpty)"))
    let idFieldSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/ManualMediaSearchSheet.swift")
    XCTAssertTrue(source.contains("ManualMediaIdField("))
    XCTAssertTrue(idFieldSource.contains("var placeholder = \"自动判断\""))
    XCTAssertFalse(idFieldSource.contains("留空自动识别"))
    XCTAssertTrue(idFieldSource.contains("Image(systemName: AppSymbol.search)"))
    XCTAssertTrue(idFieldSource.contains(".accessibilityLabel(\"搜索媒体\")"))
    XCTAssertFalse(idFieldSource.contains("Label(\"搜索媒体\", systemImage: \"magnifyingglass\")"))
    XCTAssertTrue(source.contains(".sheet(isPresented: $showPreview)"))
    XCTAssertTrue(
      containsTokensInOrder(
        source,
        ["viewModel.mutationRetryMessage = nil", "dismiss()"]
      )
    )
    XCTAssertTrue(source.contains("private struct ReorganizePreviewSheet: View"))
    XCTAssertFalse(source.contains("@FocusState private var focusedPreviewIndex: Int?"))
    XCTAssertFalse(source.contains(".focusable()"))
    XCTAssertFalse(source.contains(".focused($focusedPreviewIndex, equals: index)"))
    XCTAssertTrue(source.contains("Button(action: {})"))
    XCTAssertTrue(source.contains(".buttonStyle(TextCardButtonStyle())"))
    XCTAssertFalse(source.contains(".scaleEffect(isFocused"))
    XCTAssertTrue(source.contains("color: item.success == false ? .red : .primary"))
    XCTAssertFalse(source.contains("color: item.success == false ? .red : .green"))
    XCTAssertTrue(
      source.contains(".contentMargins(.horizontal, Self.horizontalPadding, for: .scrollContent)"))
    XCTAssertFalse(source.contains(".scrollClipDisabled()"))
    XCTAssertFalse(source.contains(".padding(20)"))
    XCTAssertTrue(source.contains("Text(\"整理预览\")"))
    XCTAssertFalse(source.contains("Label(\"整理预览\""))
    XCTAssertFalse(source.contains("Button(\"关闭\")"))
    XCTAssertFalse(source.contains("确认整理前后的文件路径"))
    XCTAssertFalse(
      containsTrimmedLineSequence(source, ["Text(value.formatted())", ".font("])
    )
    XCTAssertFalse(containsTrimmedLineSequence(source, ["Text(name)", ".font("]))
    XCTAssertFalse(
      containsTrimmedLineSequence(source, ["Image(systemName: icon)", ".font("])
    )
    XCTAssertFalse(
      containsTrimmedLineSequence(
        source,
        ["Image(systemName: AppSymbol.arrowRight)", ".font("]
      )
    )
    XCTAssertTrue(containsTrimmedLineSequence(source, ["Text(\"整理预览\")", ".font(.title3.bold())"]))
    XCTAssertTrue(source.contains("HStack(spacing: 16)"))
    XCTAssertTrue(
      containsTrimmedLineSequence(source, [".padding(14)", ".padding(.leading, 10)"])
    )
    XCTAssertTrue(source.contains(".padding(.top, ReadingSheetLayout.verticalPadding)"))
    XCTAssertTrue(source.contains("width: ReadingSheetLayout.sheetWidth"))
    XCTAssertTrue(source.contains("manualTransferPreviewFileName(from: item.source)"))
    XCTAssertTrue(source.contains("title: \"开始整理\""))
    XCTAssertTrue(source.contains("loadingTitle: viewModel.isLoading ? \"加载中\" : \"整理中\""))
    XCTAssertFalse(source.contains("title: \"加入整理队列\""))
    XCTAssertFalse(source.contains("loadingTitle: \"加入中\""))
    XCTAssertFalse(source.contains("title: \"立即整理\""))
    XCTAssertTrue(source.contains("submit(background: true)"))
    XCTAssertFalse(source.contains("submit(background: false)"))
    XCTAssertTrue(idFieldSource.contains("showMediaSearch = false"))
  }

  func testManualMediaSearchSheetKeepsSearchExplicitAndFocusable() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Sheets/ManualMediaSearchSheet.swift")

    XCTAssertTrue(source.contains("NavigationStack {"))
    // 不放大标题，顶部是整行的「片名」输入框和「搜索」。
    XCTAssertFalse(source.contains("Text(\"查询 \\(viewModel.source.title) ID\")"))
    XCTAssertTrue(source.contains("SheetInlineTextField(title: \"片名\", text: $viewModel.keyword)"))
    XCTAssertFalse(source.contains("Text(\"搜索 \\(viewModel.source.title) 媒体\")"))
    XCTAssertFalse(source.contains("placeholder: \"输入标题后搜索\""))
    XCTAssertTrue(source.contains(".focusSection()"))
    XCTAssertFalse(source.contains("Button(\"关闭\")"))
    XCTAssertEqual(source.components(separatedBy: "viewModel.search()").count - 1, 1)
    XCTAssertTrue(
      containsTokensInOrder(
        source,
        [
          "private func startSearch() {",
          "guard !viewModel.isLoading else { return }",
          "searchTask?.cancel()",
          "searchTask = Task { await viewModel.search() }",
        ]
      )
    )
    XCTAssertFalse(source.contains(".disabled(viewModel.isLoading)"))
    XCTAssertTrue(source.contains("private var searchRevision = 0"))
    XCTAssertTrue(source.contains("searchRevision &+= 1"))
    XCTAssertTrue(source.contains("items = []"))
    XCTAssertTrue(source.contains("guard !title.isEmpty else {"))
    XCTAssertTrue(source.contains("guard searchRevision == revision else { return }"))
    XCTAssertTrue(
      containsTokensInOrder(
        source,
        ["if searchRevision == revision {", "isLoading = false"]
      )
    )
    XCTAssertFalse(
      source.contains(
        "keyword.trimmingCharacters(in: .whitespacesAndNewlines) == title"
      )
    )
    XCTAssertFalse(
      source.contains(
        "viewModel.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty"
      )
    )
    XCTAssertFalse(source.contains(".onSubmit"))
    XCTAssertTrue(source.contains("source: viewModel.source"))
    XCTAssertTrue(source.contains("GridItem(.fixed(500), spacing: 36)"))
    XCTAssertFalse(source.contains(".padding(36)"))
    XCTAssertTrue(source.contains(".contentMargins(.vertical, 28, for: .scrollContent)"))
    XCTAssertFalse(source.contains(".scrollClipDisabled()"))
    XCTAssertEqual(
      source.components(separatedBy: ".padding(.horizontal, 56)").count - 1,
      2
    )
    XCTAssertFalse(source.contains(".padding(.horizontal, 40)"))
    XCTAssertTrue(
      containsTrimmedLineSequence(
        source,
        [".padding(.top, 52)", "}", ".frame(width: 1148, height: 820)"]
      )
    )
    XCTAssertFalse(source.contains(".frame(width: 1120, height: 780)"))
    XCTAssertFalse(source.contains(".frame(width: 1140, height: 820)"))
    XCTAssertFalse(source.contains(".frame(width: 1200, height: 820)"))
    XCTAssertFalse(source.contains(".frame(width: 1400, height: 820)"))
    XCTAssertTrue(source.contains(".onDisappear {"))
    XCTAssertTrue(source.contains("viewModel.presentationDidDisappear()"))
    XCTAssertTrue(source.contains("viewModel.presentationDidAppear()"))
  }

  @MainActor
  func testManualMediaSearchClearsExistingResultsForEmptySubmission() async {
    let viewModel = ManualMediaSearchViewModel(source: .themoviedb)
    viewModel.items = [MediaInfo(tmdb_id: 42, title: "旧结果")]
    viewModel.keyword = "  "

    await viewModel.search()

    XCTAssertTrue(viewModel.items.isEmpty)
    XCTAssertFalse(viewModel.isLoading)
  }

  @MainActor
  func testManualMediaSearchDismissalKeepsResultsUntilTransitionCompletes() async throws {
    let viewModel = ManualMediaSearchViewModel(source: .themoviedb)
    viewModel.items = [MediaInfo(tmdb_id: 42, title: "旧结果")]
    viewModel.isLoading = true

    viewModel.presentationDidDisappear(retention: .milliseconds(20))

    XCTAssertEqual(viewModel.items.map(\.tmdb_id), [42])
    XCTAssertTrue(viewModel.isLoading)

    await waitUntil("manual media search dismissal cleanup") {
      viewModel.items.isEmpty && !viewModel.isLoading
    }

    XCTAssertTrue(viewModel.items.isEmpty)
    XCTAssertFalse(viewModel.isLoading)
  }

  @MainActor
  func testManualMediaSearchRapidReappearanceCancelsPendingCleanup() async throws {
    let viewModel = ManualMediaSearchViewModel(source: .themoviedb)
    viewModel.items = [MediaInfo(tmdb_id: 42, title: "旧结果")]
    viewModel.isLoading = true

    viewModel.presentationDidDisappear(retention: .milliseconds(20))
    viewModel.presentationDidAppear()
    await settleAsyncWindow()

    XCTAssertEqual(viewModel.items.map(\.tmdb_id), [42])
    XCTAssertFalse(viewModel.isLoading)
  }

  func testHorizontalLoadMoreIndicatorsAlignToPosterArea() throws {
    let detailSource = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    // 媒体卡片行（推荐 / 豆瓣推荐 / 类似）的加载尾巴在共用货架里；人物卡片行仍在详情页。
    let shelfSource = try Self.source(at: "MoviePilot-TV/Views/Components/DetailMediaShelf.swift")
    let searchSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SearchView.swift")

    XCTAssertTrue(shelfSource.contains("RowLoadingTail(height: 384)"))
    XCTAssertTrue(detailSource.contains("RowLoadingTail(height: 315)"))
    XCTAssertTrue(searchSource.contains("RowLoadingTail(height: 384)"))
    XCTAssertTrue(searchSource.contains("RowLoadingTail(height: 315)"))
  }

  func testSeasonLoadFailureUsesRetryAndGlobalNotification() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SubscribeSeasonView.swift")

    XCTAssertTrue(source.contains("@EnvironmentObject private var notificationManager: NotificationManager"))
    XCTAssertTrue(source.contains("viewModel.hasSeasonLoadError"))
    XCTAssertTrue(source.contains("Button"))
    XCTAssertTrue(source.contains("重试"))
    XCTAssertTrue(source.contains("await viewModel.retryLoadData()"))
    XCTAssertTrue(source.contains("notificationManager.show(message: message, type: .error)"))
    XCTAssertFalse(source.contains("// Error Banner"))
  }

  func testMediaDetailKeepsFirstRowPeekAndShortContentScrollRange() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    // 第一页底部露出第二页首行。
    XCTAssertTrue(source.contains(".frame(height: UIScreen.main.bounds.height * 0.94)"))
    // 第二页至少一屏高：短内容也能滚到第二页顶部；内容末尾就是滚动区末尾，按行滚动到底时停住，
    // 不再在末尾垫一屏空白。
    XCTAssertTrue(source.contains(".frame(minHeight: UIScreen.main.bounds.height, alignment: .top)"))
    XCTAssertFalse(
      containsTrimmedLineSequence(
        source,
        ["Color.clear", ".frame(height: UIScreen.main.bounds.height)"]
      )
    )
  }

  func testMediaDetailNavigationUsesUnifiedImageLifecycleInSource() throws {
    let detailSource = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    let menuSource = try Self.source(at: "MoviePilot-TV/Views/Components/MediaContextMenu.swift")

    XCTAssertTrue(detailSource.contains("@ObservedObject var imageLifecycle: PageImageLifecycle"))
    XCTAssertTrue(detailSource.contains("navigationCoordinator.push(destination)"))
    XCTAssertTrue(menuSource.contains("mediaActionHandler.openMediaDetail("))
    XCTAssertTrue(menuSource.contains("in: navigationCoordinator"))
    XCTAssertFalse(detailSource.contains("navigationPath.count"))
    XCTAssertFalse(detailSource.contains("scheduleBackgroundReleaseAfterNavigationStarts"))
    XCTAssertFalse(menuSource.contains("onDidNavigate"))
  }

  func testMediaDetailRestoredContentFocusDoesNotScrollToTopAgain() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    XCTAssertTrue(source.contains("guard focused, !showContentPage else { return }"))
  }

  func testMediaGridPinsTopRowsWithoutContainerFocusReset() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Components/MediaGridView.swift")
    let windowSource = try Self.source(at: "MoviePilot-TV/Services/ImageLoadWindow.swift")

    XCTAssertTrue(
      containsTokensInOrder(
        source,
        ["onFocus: { isFocused in", "handleFocus("]
      )
    )
    XCTAssertFalse(source.contains("@FocusState private var focusedGridItemID"))
    XCTAssertFalse(source.contains("scheduleImageAnchorReset"))
    XCTAssertTrue(windowSource.contains("gridPinnedTopRowCount = 2"))
  }

  func testLoadingCoverReadinessRequiresFullDetailAndFirstRow() {
    XCTAssertFalse(
      MediaDetailLoadingCover.isReady(
        fullDetailLoaded: false, usesLoadingTransition: true, wasPreloaded: false,
        detailReady: true, contentReady: true
      )
    )
    XCTAssertFalse(
      MediaDetailLoadingCover.isReady(
        fullDetailLoaded: true, usesLoadingTransition: true, wasPreloaded: false,
        detailReady: true, contentReady: false
      )
    )
    XCTAssertTrue(
      MediaDetailLoadingCover.isReady(
        fullDetailLoaded: true, usesLoadingTransition: true, wasPreloaded: false,
        detailReady: true, contentReady: true
      )
    )
  }

  func testLoadingCoverPreloadedSkipsFirstRowAndDirectWaitsForAppliedDetail() {
    // 预载命中：有完整详情即就绪，不等首行内容，直出真实页。
    XCTAssertTrue(
      MediaDetailLoadingCover.isReady(
        fullDetailLoaded: true, usesLoadingTransition: true, wasPreloaded: true,
        detailReady: false, contentReady: false
      )
    )
    XCTAssertFalse(
      MediaDetailLoadingCover.isReady(
        fullDetailLoaded: true, usesLoadingTransition: false, wasPreloaded: false,
        detailReady: false, contentReady: false
      )
    )
    XCTAssertTrue(
      MediaDetailLoadingCover.isReady(
        fullDetailLoaded: true, usesLoadingTransition: false, wasPreloaded: false,
        detailReady: false, contentReady: true
      )
    )
  }

  func testDetailEntryProgressiveRenderWiringInSource() throws {
    let view = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")
    let container = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailContainerView.swift")

    // 渐进渲染：容器立即渲染详情页，完整详情未到先用卡片媒体；不再整块遮罩交叉淡入。
    XCTAssertTrue(
      container.contains("isAwaitingDetailTarget ? media : (preloadTask.fullDetail ?? media)"))
    XCTAssertTrue(container.contains("guard !isAwaitingDetailTarget else { return false }"))
    XCTAssertTrue(container.contains("allowsPageRequests: !isAwaitingDetailTarget"))
    XCTAssertTrue(container.contains("isEntryLoading: !isReady"))
    XCTAssertTrue(container.contains("MediaDetailLoadingCover.isReady("))
    XCTAssertFalse(container.contains("MediaLoadingView("))
    // 加载期标题不额外上移：只保留内容就绪后真实文本撑高带来的那一次位移。
    XCTAssertFalse(view.contains("entryTitleOffset"))
    XCTAssertFalse(view.contains("withAnimation(.easeOut(duration: 0.45)) { entryTitleOffset = 0 }"))
    // 按钮加载期胶囊在、文案透明、action 门禁不可按（但仍可聚焦保返回导航）；就绪后文案淡入。
    XCTAssertTrue(view.contains(".opacity(isEntryLoading ? 0.35 : 1)"))
    XCTAssertTrue(view.contains("guard allowsRequests, !isEntryLoading else { return }"))
    XCTAssertTrue(view.contains(".transition(.opacity)"))
    XCTAssertTrue(view.contains("if viewModel.hasAppliedFullDetail {"))
    XCTAssertTrue(view.contains(".disabled(isEntryLoading || locksContentPage)"))
    XCTAssertTrue(view.contains(".accessibilityHidden(isEntryLoading || locksContentPage)"))
    XCTAssertTrue(view.contains("guard allowsRequests, presentationStyle == .direct, let detail else { return }"))
    XCTAssertTrue(view.contains("viewModel.applyFullDetail(detail)"))
    // 可变槽位就地占位，行高对齐真实 caption；加载感用占位上的斜向高光扫过，不用加载图标。
    XCTAssertTrue(view.contains("placeholderLine(width:"))
    XCTAssertTrue(view.contains("UIFont.preferredFont(forTextStyle: .caption1).lineHeight"))
    XCTAssertTrue(view.contains("PlaceholderShimmer"))
    XCTAssertTrue(view.contains("TimelineView(.animation)"))
    XCTAssertTrue(view.contains("timeline.date.timeIntervalSinceReferenceDate / 2.0"))
    XCTAssertTrue(view.contains(".white.opacity(0.5)"))
    XCTAssertTrue(view.contains(".fill(Color.white.opacity(0.18))"))
    // 入口压暗跟着背景占位/大图走：占位显示时 0.22，大图解码后撤掉，第二页不用这层。
    XCTAssertTrue(view.contains("MediaDetailBackgroundPresentation.dimOpacity("))
    XCTAssertTrue(view.contains("backdrop: backdropPresentation,"))
    XCTAssertFalse(view.contains(".opacity(isEntryLoading ? 0.22 : 0)"))
    XCTAssertTrue(view.contains(".mask(content)"))
    XCTAssertTrue(view.contains("accessibilityReduceMotion"))
    // 不预填卡片简介/评分。
    XCTAssertFalse(container.contains("media.overview"))
    XCTAssertFalse(container.contains("media.vote_average"))
  }

  func testDelayedRecognitionProgressStaysLightAndNonBlockingInSource() throws {
    let indicators = try Self.source(
      at: "MoviePilot-TV/Views/Components/LoadingIndicators.swift")
    let modifier = try Self.source(
      at: "MoviePilot-TV/Views/Components/MediaActionModifier.swift")

    XCTAssertEqual(DelayedProgressOverlay.delay, .milliseconds(800))
    XCTAssertTrue(indicators.contains("struct DelayedProgressOverlay"))
    XCTAssertTrue(indicators.contains(".allowsHitTesting(false)"))
    XCTAssertTrue(indicators.contains(#"accessibilityLabel("正在识别媒体信息")"#))
    XCTAssertTrue(modifier.contains("DelayedProgressOverlay(isActive: handler.isRecognizingTmdb)"))
    XCTAssertFalse(modifier.contains(#"BlockingProgressOverlay(text: "正在识别媒体信息…")"#))
    XCTAssertFalse(modifier.contains("mediaDetailPreparingOverlay"))
  }

  func testSystemViewModelRechecksPermissionBeforePublishingCustomRules() throws {
    let source = try Self.source(at: "MoviePilot-TV/ViewModels/SystemViewModel.swift")

    XCTAssertTrue(source.contains("let rules = try await apiService.fetchCustomFilterRules()"))
    XCTAssertTrue(source.contains("guard apiService.canRequestSuperUserEndpoints else {"))
    XCTAssertTrue(source.contains("customFilterRules = rules"))
  }

  func testSystemViewScopesLocalFeatureSettingsByPermission() throws {
    let viewSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let viewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/SystemViewModel.swift")

    XCTAssertTrue(viewSource.contains("@ObservedObject private var apiService: APIService"))
    XCTAssertTrue(viewSource.contains("apiService: APIService = .shared"))
    XCTAssertTrue(viewSource.contains("private var canConfigureSubscriptions: Bool"))
    XCTAssertTrue(viewSource.contains("private var canConfigureSearch: Bool"))
    XCTAssertTrue(viewSource.contains("private var canConfigureCustomFilters: Bool"))
    XCTAssertTrue(viewSource.contains("apiService.canRequestSuperUserEndpoints"))
    XCTAssertTrue(viewSource.contains("if canConfigureSubscriptions {"))
    XCTAssertTrue(viewSource.contains("if canConfigureSearch {"))
    XCTAssertTrue(viewSource.contains("if canConfigureCustomFilters {"))
    XCTAssertFalse(viewSource.contains("guard canConfigureSearch else { return }"))
    XCTAssertTrue(viewSource.contains("guard canConfigureCustomFilters else { return }"))
    XCTAssertTrue(viewModelSource.contains("guard apiService.canAccess(.search) else {"))
  }

  func testRecommendBackendCompatibilityScansShelvesIndependently() throws {
    let source = try Self.source(at: "MoviePilot-TV-Tests/BackendCompatibilityTests.swift")

    XCTAssertTrue(source.contains("for shelf in RecommendViewModel.allShelves {"))
    XCTAssertTrue(source.contains("\"recommend shelf \\(shelf.title)\""))
    XCTAssertFalse(source.contains("\"recommend shelves\""))
  }

  func testFilterRuleGroupsCompatibilityProbeUsesSuperUserRequirement() throws {
    let source = try Self.source(at: "MoviePilot-TV-Tests/BackendCompatibilityTests.swift")
    let start = try XCTUnwrap(source.range(of: "\"filter-rule groups\"", options: .backwards))
    let end = try XCTUnwrap(source.range(of: "\"custom filter rules\"", range: start.upperBound..<source.endIndex))
    let probe = String(source[start.lowerBound..<end.lowerBound])

    XCTAssertTrue(probe.contains("requirement: .superUser"))
    XCTAssertFalse(probe.contains("requirement: .permission(.subscribe)"))
  }

  @MainActor
  private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(1),
    file: StaticString = #filePath,
    line: UInt = #line,
    condition: @MainActor () -> Bool
  ) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
      if clock.now >= deadline {
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
        return
      }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  @MainActor
  private func settleAsyncWindow() async {
    try? await Task.sleep(for: .milliseconds(75))
  }

  private static func source(at path: String) throws -> String {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    let sourceURL = repositoryRoot.appendingPathComponent(path)
    return try String(contentsOf: sourceURL)
  }
}
