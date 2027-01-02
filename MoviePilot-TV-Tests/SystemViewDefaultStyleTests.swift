import UIKit
import XCTest

@testable import MoviePilot_TV

final class SystemViewDefaultStyleTests: XCTestCase {
  func testTopShelfSelectionHasIndependentRootEntryInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let start = try XCTUnwrap(source.range(of: "private var recommendationPage:"))
    let end = try XCTUnwrap(source.range(of: "private var topShelfSelectionOptions:"))
    let recommendationPage = source[start.lowerBound..<end.lowerBound]
    XCTAssertFalse(recommendationPage.contains("topShelfManager"))
    XCTAssertFalse(recommendationPage.contains("Picker("))
    XCTAssertTrue(source.contains("section(\"Apple TV 主屏与搜索页推荐\")"))
    let rootStart = try XCTUnwrap(source.range(of: "private var rootPage:"))
    let rootEnd = try XCTUnwrap(source.range(of: "private var displayAndPagesPage:"))
    let rootPage = source[rootStart.lowerBound..<rootEnd.lowerBound]
    XCTAssertTrue(rootPage.contains("if canConfigureTopShelf"))
    XCTAssertTrue(rootPage.contains("\"Apple TV 主屏与搜索页推荐\""))
    XCTAssertTrue(rootPage.contains("push(.topShelfSelection)"))
  }

  func testTopShelfSettingsLeadsFeatureEntriesOnRootPageInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let rootStart = try XCTUnwrap(source.range(of: "private var rootPage:"))
    let rootEnd = try XCTUnwrap(source.range(of: "private var displayAndPagesPage:"))
    let rootPage = source[rootStart.lowerBound..<rootEnd.lowerBound]
    let topShelf = try XCTUnwrap(rootPage.range(of: "push(.topShelfSelection)"))
    let playback = try XCTUnwrap(rootPage.range(of: "push(.playback)"))
    let displayAndPages = try XCTUnwrap(rootPage.range(of: "push(.displayAndPages)"))
    let search = try XCTUnwrap(rootPage.range(of: "push(.search)"))

    XCTAssertLessThan(topShelf.lowerBound, playback.lowerBound)
    XCTAssertLessThan(topShelf.lowerBound, displayAndPages.lowerBound)
    XCTAssertLessThan(topShelf.lowerBound, search.lowerBound)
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
    let sessionPublisher = try XCTUnwrap(source.range(of: "sessionManager.sessions"))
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

    XCTAssertTrue(contentSource.contains("StatusView(apiService: apiService, isSelected: selectedTab == .status)"))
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
    let activation = try XCTUnwrap(sourceBlock(startingWith: ".task(id: isSelected)", in: recommendSource))
    XCTAssertTrue(containsTokensInOrder(activation, [
      "viewModel.setPageActive(isSelected)", "guard isSelected else { return }",
      "await viewModel.refreshSources(forceRefresh: false)",
    ]))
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

    XCTAssertTrue(source.contains("push(.connection)"))
    XCTAssertTrue(source.contains("push(.about)"))
    XCTAssertTrue(source.contains("\"APP 信息\""))
    XCTAssertTrue(source.contains("\"版本更新历史\""))
    XCTAssertTrue(source.contains("row(\"版本更新历史\", showsDisclosure: true)"))
    XCTAssertTrue(source.contains("push(.changelog)"))
    XCTAssertTrue(source.contains("\"MoviePilot TV APP\""))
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

  func testSearchSettingsAndHeaderKeepPermissionAndLayoutContract() throws {
    let systemSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let searchSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SearchView.swift")

    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["case .search:", "if canConfigureSearchPage {"]
      )
    )
    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["case .mediaSourceSelection:", "if apiService.accessPolicy.canSearchMedia {"]
      )
    )
    XCTAssertTrue(
      containsTokensInOrder(
        systemSource,
        ["case .siteSelection:", "if canConfigureSearch {"]
      )
    )
    // 聚合搜索、资源搜索、字幕搜索、搜索记录在搜索页里的先后顺序。
    let searchStart = try XCTUnwrap(systemSource.range(of: "private var searchPage:"))
    let searchEnd = try XCTUnwrap(systemSource.range(of: "private var aboutPage:"))
    let searchPage = String(systemSource[searchStart.lowerBound..<searchEnd.lowerBound])
    XCTAssertTrue(
      containsTokensInOrder(
        searchPage,
        ["section(\"聚合搜索\")", "section(\"资源搜索\")", "section(\"字幕搜索\")", "section(\"搜索记录\")"]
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

    XCTAssertTrue(source.contains("!topShelfPresentation.blocksInteraction && isSelected"))
    XCTAssertTrue(source.contains("isEnabled: settingsCanHandleExit && isActive && page == .root"))
    XCTAssertTrue(source.contains("let handlesExit = settingsCanHandleExit && isActive && page != .root"))
    XCTAssertTrue(
      source.contains(
        "&& !showAppInfo && updateNotice == nil && selectedDetail == nil"
      )
    )
    XCTAssertTrue(source.contains("&& !showLogoutConfirmation"))
    XCTAssertTrue(source.contains("guard windowHasNoPresentedContent() else { return }"))
    // 返回键处理只切换成空，不按条件拆装修饰符：拆装会让整页重建，弹窗关闭后焦点丢失。
    XCTAssertTrue(source.contains(".onExitCommand(perform: handlesExit ? { handleExit() } : nil)"))
  }

  func testLogViewerPageFiltersLevelAndTimeThenShowsLogCardsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/LogViewerView.swift")

    XCTAssertTrue(source.contains("Toggle(isOn: $viewModel.isRecordingEnabled) {\n            SettingTitle(\"记录日志\""))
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

  func testSystemViewExposesLogViewerAtBottomOfAboutPageInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let rootStart = try XCTUnwrap(source.range(of: "private var rootPage:"))
    let rootEnd = try XCTUnwrap(source.range(of: "private var displayAndPagesPage:"))
    let rootPage = source[rootStart.lowerBound..<rootEnd.lowerBound]
    let aboutStart = try XCTUnwrap(source.range(of: "private var aboutPage:"))
    let aboutEnd = try XCTUnwrap(source.range(of: "private var connectionPage:"))
    let aboutPage = source[aboutStart.lowerBound..<aboutEnd.lowerBound]

    XCTAssertFalse(rootPage.contains("section(\"诊断\")"))
    XCTAssertFalse(aboutPage.contains("section(\"诊断\")"))
    XCTAssertTrue(rootPage.contains("push(.about)"))
    XCTAssertTrue(aboutPage.contains("section(\"关于\")"))
    XCTAssertTrue(aboutPage.contains("\"查看日志\""))
    XCTAssertTrue(aboutPage.contains("push(.logs)"))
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
    XCTAssertTrue(source.contains("case logRecording"))

    let section = try XCTUnwrap(aboutPage.range(of: "section(\"关于\")"))
    let changelog = try XCTUnwrap(aboutPage.range(of: "push(.changelog)"))
    let logs = try XCTUnwrap(aboutPage.range(of: "push(.logs)"))
    XCTAssertLessThan(section.lowerBound, changelog.lowerBound)
    XCTAssertLessThan(changelog.lowerBound, logs.lowerBound)
  }

  @MainActor
  func testMediaServerNamesAndFocusAfterRemovingUnavailableSelection() {
    let available = ["客厅", "书房"]
    let unavailable = ["A", "B", "C"]
    XCTAssertEqual(SystemSettingsNavigation.afterRemovingServer("B", available: available, unavailable: unavailable),
      .mediaServer("C"))
    XCTAssertEqual(SystemSettingsNavigation.afterRemovingServer("C", available: available, unavailable: unavailable),
      .mediaServer("B"))
    XCTAssertEqual(SystemSettingsNavigation.afterRemovingServer("A", available: available, unavailable: ["A"]),
      .mediaServer("书房"))
    XCTAssertEqual(SystemSettingsNavigation.afterRemovingServer("A", available: [], unavailable: ["A"]), .noMediaServers)
    for (type, label) in [("emby", "Emby"), ("JELLYFIN", "Jellyfin"), ("plex", "Plex"), ("local", "本地媒体库"),
      ("trimemedia", "飞牛"), ("mediavault", "Vyo"), ("unknown", "unknown")] {
      let option = SystemViewModel.MediaServerOption(name: "客厅", type: type)
      XCTAssertEqual(option.displayName, "客厅 · " + label)
      XCTAssertEqual(option.id, "客厅")
    }
  }

  @MainActor
  func testSettingsNavigationFirstFocusRespectsPermissions() {
    let full = SystemSettingsAvailability(
      hasCurrentAccount: true,
      canConfigureTopShelf: true,
      canConfigureMediaLibraries: true,
      canConfigureLibraryRecognition: true,
      canConfigureRecommendations: true,
      canConfigureExplore: true,
      canViewDetails: true,
      canSearchMedia: true,
      canConfigureSearch: true,
      canConfigureCustomFilters: true,
      canConfigureSearchHistory: true,
      canConfigureSubscriptions: true,
      canConfigureEpisodeTrial: true,
      hasPlaybackPreferences: true
    )

    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .root, availability: full), .accounts)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .librarySettings, availability: full), .showContinueWatching)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .displayAndPages, availability: full), .recommendation)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .librarySettings, to: .root, availability: full), .librarySettings)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .libraryRecognition, availability: full), .legacyRecognition)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .libraryRecognition, availability: full,
      firstLibraryID: "server|movies"), .libraryFolder("server|movies"))
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .libraryRecognition, to: .librarySettings,
      availability: full), .autoRecognizeLibraryItems)
    for (row, shared) in [(SystemSettingsFocus.autoRecognizeLibraryItems, false), (.legacyRecognition, false),
                          (.showIndependentVideos, true), (.showContinueWatching, false), (.showLatestMedia, false),
      (.mediaServers, true), (.libraryFolder("movies"), true), (.defaultLibraryDetail, true)] {
      XCTAssertEqual(row.showsSharedIndicator(accountCount: 2, tmdbDetailSupported: true,
        playbackSupported: true, upscaleSupported: true), shared)
    }
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .detail, availability: full), .defaultOpenTMDBDetail)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .search, availability: full), .mediaSourceSelection)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .about, availability: full), .appInfo)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .playback, availability: full), .inAppPlayback)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .logs, availability: full), .logRecording)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .advanced, availability: full), .memoryOptimization)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .playbackPreferences, availability: full), .audioLanguage)

    var narrowed = full
    narrowed.hasCurrentAccount = false
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .root, availability: narrowed), .connection)

    narrowed.canConfigureMediaLibraries = false
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .libraryRecognition, availability: narrowed,
      firstLibraryID: "server|movies"), .legacyRecognition)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .librarySettings, availability: narrowed), .showContinueWatching)
    narrowed.canConfigureLibraryRecognition = false
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .displayAndPages, availability: narrowed), .recommendation)
    narrowed.canConfigureRecommendations = false
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .displayAndPages, availability: narrowed), .exploreContent)
    // 主屏、详情页和聚合搜索都跟着探索权限走，要一起关。
    narrowed.canConfigureExplore = false
    narrowed.canConfigureTopShelf = false
    narrowed.canViewDetails = false
    narrowed.canSearchMedia = false
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .displayAndPages, availability: narrowed), .focusEmphasis)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .liveTV, availability: narrowed), .showsLiveTVPage)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .search, availability: narrowed), .siteSelection)
    narrowed.canConfigureSearch = false
    narrowed.canConfigureCustomFilters = false
    narrowed.canConfigureSearchHistory = false
    // 只有订阅权限的账号没有搜索项，也要能进这一页改订阅设置。
    XCTAssertTrue(narrowed.canConfigureSearchPage)
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .search, availability: narrowed), .autoSearch)
    XCTAssertEqual(
      SystemSettingsNavigation.focusAfterPop(from: .search, to: .root, availability: narrowed), .searchSettings)
    narrowed.canConfigureSubscriptions = false
    narrowed.canConfigureEpisodeTrial = false
    XCTAssertFalse(narrowed.canConfigureSearchPage)
  }

  @MainActor
  func testSettingsNavigationFocusAfterPopRestoresEntryOrFallsBack() {
    let full = SystemSettingsAvailability(
      hasCurrentAccount: true,
      canConfigureTopShelf: true,
      canConfigureMediaLibraries: true,
      canConfigureLibraryRecognition: true,
      canConfigureRecommendations: true,
      canConfigureExplore: true,
      canViewDetails: true,
      canSearchMedia: true,
      canConfigureSearch: true,
      canConfigureCustomFilters: true,
      canConfigureSearchHistory: true,
      canConfigureSubscriptions: true,
      canConfigureEpisodeTrial: true,
      hasPlaybackPreferences: true
    )

    // 一级分类页返回首页，焦点回到对应入口。
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .accounts, to: .root, availability: full), .accounts)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .topShelfSelection, to: .root, availability: full), .topShelfRecommendation)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .playback, to: .root, availability: full), .playbackSettings)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .displayAndPages, to: .root, availability: full), .displayAndPages)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .liveTV, to: .root, availability: full), .liveTVSettings)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .detail, to: .root, availability: full), .detailSettings)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .search, to: .root, availability: full), .searchSettings)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .playbackPreferences, to: .root, availability: full), .playbackPreferences)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .about, to: .root, availability: full), .about)

    // 三级页返回二级分类页，焦点回到进入它的那一行。
    XCTAssertEqual(SystemSettingsNavigation.firstFocus(on: .mediaServers, availability: full), .allMediaServers)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .mediaServers, to: .librarySettings, availability: full), .mediaServers)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .mediaLibraries, to: .librarySettings, availability: full), .mediaLibraries)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .recommendation, to: .displayAndPages, availability: full), .recommendation)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .exploreContent, to: .displayAndPages, availability: full), .exploreContent)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .mediaSourceSelection, to: .search, availability: full), .mediaSourceSelection)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .siteSelection, to: .search, availability: full), .siteSelection)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .subtitleSiteSelection, to: .search, availability: full), .subtitleSiteSelection)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .hardFilter, to: .search, availability: full), .hardFilter)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .softFilter, to: .search, availability: full), .softFilter)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .changelog, to: .about, availability: full), .changelog)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .licenses, to: .about, availability: full), .licenses)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .logs, to: .about, availability: full), .logs)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .advanced, to: .about, availability: full), .advanced)
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .memoryOptimization, to: .advanced, availability: full), .memoryOptimization)

    // 权限或账号状态变化后返回，不能停在已经消失的行。
    for hasAccount in [true, false] {
      var noLibrary = full
      noLibrary.canConfigureLibraryPage = false
      noLibrary.hasCurrentAccount = hasAccount
      for page in [SystemSettingsPage.librarySettings, .mediaServers, .mediaLibraries, .libraryRecognition] {
        XCTAssertEqual(
          SystemSettingsNavigation.focusAfterPop(from: page, to: .root, availability: noLibrary),
          hasAccount ? .accounts : .connection)
      }
    }
    var revoked = full
    revoked.canConfigureMediaLibraries = false
    XCTAssertEqual(
      SystemSettingsNavigation.focusAfterPop(from: .mediaLibraries, to: .librarySettings, availability: revoked),
      .showContinueWatching)
    revoked.hasPlaybackPreferences = false
    XCTAssertEqual(
      SystemSettingsNavigation.focusAfterPop(from: .playbackPreferences, to: .root, availability: revoked), .playbackSettings)
    revoked.canConfigureCustomFilters = false
    XCTAssertEqual(
      SystemSettingsNavigation.focusAfterPop(from: .hardFilter, to: .search, availability: revoked),
      .mediaSourceSelection)
    revoked.canConfigureLibraryRecognition = false
    revoked.canConfigureExplore = false
    revoked.canConfigureTopShelf = false
    revoked.canViewDetails = false
    revoked.canSearchMedia = false
    XCTAssertEqual(SystemSettingsNavigation.focusAfterPop(from: .detail, to: .root, availability: revoked), .accounts)
    XCTAssertEqual(
      SystemSettingsNavigation.focusAfterPop(from: .connection, to: .root, availability: full),
      .accounts)
  }

  @MainActor
  func testSettingsNavigationPendingRouteAndSummariesRespectPermissions() {
    let full = SystemSettingsAvailability(
      hasCurrentAccount: true,
      canConfigureTopShelf: true,
      canConfigureMediaLibraries: true,
      canConfigureLibraryRecognition: true,
      canConfigureRecommendations: true,
      canConfigureExplore: true,
      canViewDetails: true,
      canSearchMedia: true,
      canConfigureSearch: true,
      canConfigureCustomFilters: true,
      canConfigureSearchHistory: true,
      canConfigureSubscriptions: true,
      canConfigureEpisodeTrial: true,
      hasPlaybackPreferences: true
    )

    XCTAssertEqual(
      SystemSettingsNavigation.pendingRoute(for: .recommendation, availability: full),
      [.displayAndPages, .recommendation])
    XCTAssertEqual(
      SystemSettingsNavigation.pendingRoute(for: .exploreContent, availability: full),
      [.displayAndPages, .exploreContent])
    XCTAssertNil(SystemSettingsNavigation.pendingRoute(for: .playback, availability: full))

    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .displayAndPages, availability: full),
      "推荐、探索和聚焦增强显示。")
    XCTAssertEqual(SystemSettingsNavigation.rootCategorySummary(for: .librarySettings, availability: full),
      "页面内容、媒体服务器、媒体库与顺序和详情与识别。")
    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .detailSettings, availability: full),
      "TMDB 详情、单季订阅、豆瓣短评和豆瓣推荐。")
    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .searchSettings, availability: full),
      "默认来源、搜索站点、过滤规则、新增订阅后立即搜索、试看订阅规则和搜索记录。")
    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .about, availability: full),
      "APP 信息、首次使用引导、版本更新历史、第三方软件许可、日志和高级选项。")

    var minimal = SystemSettingsAvailability(
      hasCurrentAccount: true,
      canConfigureTopShelf: false,
      canConfigureMediaLibraries: false,
      canConfigureLibraryRecognition: false,
      canConfigureRecommendations: false,
      canConfigureExplore: false,
      canViewDetails: false,
      canSearchMedia: false,
      canConfigureSearch: false,
      canConfigureCustomFilters: false,
      canConfigureSearchHistory: false,
      canConfigureSubscriptions: true,
      canConfigureEpisodeTrial: false,
      hasPlaybackPreferences: false
    )
    XCTAssertNil(SystemSettingsNavigation.pendingRoute(for: .recommendation, availability: minimal))
    XCTAssertNil(SystemSettingsNavigation.pendingRoute(for: .exploreContent, availability: minimal))
    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .displayAndPages, availability: minimal),
      "聚焦增强显示。")
    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .about, availability: minimal),
      "APP 信息、首次使用引导、版本更新历史、第三方软件许可、日志和高级选项。")
    XCTAssertEqual(
      SystemSettingsNavigation.rootCategorySummary(for: .searchSettings, availability: minimal),
      "新增订阅后立即搜索。")
    minimal.canConfigureSubscriptions = false
    XCTAssertNil(SystemSettingsNavigation.rootCategorySummary(for: .searchSettings, availability: minimal))
  }

  func testAppBootstrapsPersistentLoggingOutsideTestsInSource() throws {
    let source = try Self.source(at: "MoviePilot-TV/App/MoviePilot-TVApp.swift")

    XCTAssertTrue(source.contains("Self.bootstrapLogging()"))
    XCTAssertTrue(source.contains("NSClassFromString(\"XCTestCase\") == nil"))
    XCTAssertTrue(source.contains("PersistentLogHandler(store: .shared)"))
    XCTAssertTrue(source.contains("MultiplexLogHandler"))
    XCTAssertTrue(source.contains("PersistentLogStore.shared.pruneExpired()"))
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
    XCTAssertFalse(source.contains("apiService.logout()"))
  }

  @MainActor func testSettingsArtworkFollowsPageAndAccount() {
    let current = UUID()
    let other = UUID()
    func artwork(
      _ page: SystemSettingsPage, _ item: SystemSettingsFocus?, currentAccountID: UUID?
    ) -> SystemSettingsArtwork {
      SystemSettingsArtwork.resolve(
        page: page, item: item, accountIDs: [current, other], currentAccountID: currentAccountID)
    }

    XCTAssertNotNil(UIImage(named: "SettingsLogoGlass"))
    XCTAssertEqual(SystemSettingsArtwork.logo, .image("SettingsLogoGlass"))

    // 设置首页：账号显示头像；停在哪一行，就和进去以后的子页同一张图。
    XCTAssertEqual(artwork(.root, .accounts, currentAccountID: current), .account(current))
    XCTAssertEqual(artwork(.root, nil, currentAccountID: current), .logo)
    XCTAssertEqual(artwork(.root, .about, currentAccountID: current), .logo)
    let categories: [(row: SystemSettingsFocus, image: String, pages: [SystemSettingsPage])] = [
      (.topShelfRecommendation, "SettingsIconTopShelf",
        [.topShelfSelection, .topShelfRecommendations, .topShelfExplore, .topShelfExploreSources,
          .topShelfExploreField("sort")]),
      (.playbackSettings, "SettingsIconPlayback", [.playback]),
      (.playbackPreferences, "SettingsIconPlaybackPreferences", [.playbackPreferences]),
      (.librarySettings, "SettingsIconLibrary",
        [.librarySettings, .libraryRecognition, .mediaServers, .mediaLibraries]),
      (.liveTVSettings, "SettingsIconLiveTV", [.liveTV]),
      (.displayAndPages, "SettingsIconDisplayAndPages", [.displayAndPages, .recommendation, .exploreContent]),
      (.detailSettings, "SettingsIconDetail", [.detail]),
      (.searchSettings, "SettingsIconSearch",
        [.search, .mediaSourceSelection, .siteSelection, .subtitleSiteSelection, .hardFilter, .softFilter]),
    ]
    for category in categories {
      XCTAssertNotNil(UIImage(named: category.image), category.image)
      XCTAssertEqual(artwork(.root, category.row, currentAccountID: current), .image(category.image))
      for page in category.pages {
        XCTAssertEqual(artwork(page, nil, currentAccountID: current), .image(category.image))
      }
    }
    for page: SystemSettingsPage in [.about, .advanced, .memoryOptimization, .changelog, .licenses, .logs] {
      XCTAssertEqual(artwork(page, nil, currentAccountID: current), .logo)
    }

    // 账号页：跟着停留的账号；停在其他按钮上，或那个账号已被移除，显示当前账号。
    XCTAssertEqual(artwork(.accounts, .account(other), currentAccountID: current), .account(other))
    for item: SystemSettingsFocus? in [
      .logout, .removeCurrentAccount, .revokePlaintext, .addAccount, .selectAccountAtLaunch, .account(UUID()), nil,
    ] {
      XCTAssertEqual(artwork(.accounts, item, currentAccountID: current), .account(current))
    }
    XCTAssertEqual(artwork(.accounts, .addAccount, currentAccountID: nil), .logo)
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
      .replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
    let shell = try Self.source(at: "MoviePilot-TV/Views/Components/DetailPageShell.swift")
    let containerSource = try Self.source(
      at: "MoviePilot-TV/Views/Pages/MediaDetailContainerView.swift"
    )

    XCTAssertTrue(source.contains("@ObservedObject private var apiService: APIService"))
    XCTAssertTrue(source.contains("private var canJumpToTMDB: Bool"))
    XCTAssertTrue(source.contains("private var preferredHeaderFocus: DetailHeaderButton"))
    // 首焦点由外壳写，目标在写入时才向页面要，不能提前算好。
    XCTAssertTrue(source.contains("preferredButton: { preferredHeaderFocus },"))
    XCTAssertTrue(shell.contains("let preferredButton: () -> DetailHeaderButton"))
    XCTAssertTrue(shell.contains("presentationStyle == .standard, !hasAppeared,\n        !didReceiveInitialFocus,"))
    XCTAssertTrue(shell.contains("focusedButton.wrappedValue = preferredButton()"))
    for text in [source, shell] {
      XCTAssertFalse(text.contains("isFocusEnabled"))
      XCTAssertFalse(text.contains("requestPreferredHeaderFocus"))
      XCTAssertFalse(text.contains(".defaultFocus("))
    }
    XCTAssertTrue(source.contains("private var shouldShowOtherInfo: Bool"))
    XCTAssertTrue(shell.contains("case play, subscribe, search, otherInfo"))
    // 首焦点与实际按钮共用可见性，原盘也能成为播放目标。核对入库期间只占住焦点。
    XCTAssertTrue(containsTokensInOrder(source, [
      "private var showsHeaderPlay: Bool",
      "viewModel.displayedPlaybackTarget != nil || viewModel.showsPlayButtonPlaceholder || settlingHeroButtons",
      "private var preferredHeaderFocus: DetailHeaderButton", "showsPlay: showsHeaderPlay",
      "if showsHeaderPlay { playbackOptionsButton }",
      "private func heroActionButton(play: Bool)", "let playbackTarget = viewModel.displayedPlaybackTarget",
      "guard !settlingHeroButtons else { return }", "viewModel.playFromHeader(playbackTarget)",
    ]))
    XCTAssertFalse(source.contains("equals: .tmdbJump"))
    XCTAssertTrue(source.contains(".focused($focusedButton, equals: .otherInfo)"))
    // 渐进渲染：加载期头部按钮仍可聚焦（保证焦点进详情页、Menu 能 pop 而非退出 App），
    // 但 action 门禁忽略按下；只有第二页内容用 disabled 挡焦点。
    XCTAssertTrue(source.contains("guard allowsRequests, !isEntryLoading else { return }"))
    // 第二页内容在加载期、以及第一页显示时焦点不在头部按钮上（例如停在 Tab 栏）时退出焦点树。
    // 头部按钮有两个焦点来源，跳转链接和播放选项走 `focusedAuxiliaryHeader`，漏一个就会锁死第二页。
    XCTAssertTrue(shell.contains("isContentLoading || (!showsContentPage && (!didReceiveInitialFocus || !isHeaderFocused))"))
    XCTAssertTrue(shell.contains("focusedButton.wrappedValue != nil || focusedAccessory.wrappedValue != nil"))
    XCTAssertTrue(source.contains("focusedButton: $focusedButton,\n      focusedAccessory: $focusedAuxiliaryHeader,"))
    XCTAssertTrue(source.contains(".focused($focusedAuxiliaryHeader, equals: .links)"))
    XCTAssertTrue(source.contains(".focused($focusedAuxiliaryHeader, equals: .playbackOptions)"))
    XCTAssertFalse(source.contains(".focused($focusedAuxiliaryHeader, equals: .library)"))
    // 加载期被 disabled 的位置逐条登记：订阅、搜索菜单、链接菜单和 TMDB 按钮保持可聚焦，焦点照样能进详情页。
    // 按 `.disabled(...)` 的完整参数比对，不依赖条件的书写顺序或换行；新增一处就会失败。
    XCTAssertEqual(
      Self.disabledArguments(in: source).filter { $0.contains("isEntryLoading") || $0.contains("isReady") }.sorted(),
      [
        "playbackTarget == nil || isEntryLoading || !allowsRequests",  // 播放选项（只有电影有）
        "!link.isReady && link.id != .tmdb",  // 只有一个跳转链接时的按钮，TMDB 仍可聚焦
        "!link.isReady",  // 链接菜单里的菜单项，菜单按钮本身仍可聚焦
        "!allowsRequests || isEntryLoading",  // 搜索菜单里的菜单项，菜单按钮本身仍可聚焦
      ].sorted(),
      "加载期新增 disabled 前先确认焦点仍能进详情页，再登记到这里")
    XCTAssertEqual(
      Self.disabledArguments(in: shell).sorted(),
      [
        "!allowsRequests && presentationStyle == .standard",  // 会话可用之前，普通推入的整页
        "locksContentPage",  // 第二页内容
      ],
      "外壳里新增 disabled 会影响所有详情页，先确认加载期头部按钮仍可聚焦，再登记到这里")
    let hero = try Self.source(at: "MoviePilot-TV/Views/Components/DetailHero.swift")
    XCTAssertEqual(Self.disabledArguments(in: hero), [], "首屏加载期只画占位，不禁用按钮")
    // 搜索菜单的 disabled 只挂在菜单项上：挪到外层菜单按钮，加载期按钮就失去焦点资格。
    let searchItemsDisabled = try XCTUnwrap(source.range(of: ".disabled(!allowsRequests || isEntryLoading)"))
    let afterSearchItems = source[searchItemsDisabled.upperBound...]
      .drop(while: { $0.isWhitespace })
    XCTAssertTrue(afterSearchItems.hasPrefix("} label: {"), "disabled 必须紧接在搜索菜单内容的末尾")
    XCTAssertTrue(
      afterSearchItems.dropFirst("} label: {".count).drop(while: { $0.isWhitespace })
        .hasPrefix("HeroMenuLabel(systemImage: AppSymbol.search)"),
      "紧随其后的是搜索菜单按钮本身")
    XCTAssertTrue(containerSource.contains("isEntryLoading: !isReady"))
    XCTAssertFalse(containerSource.contains(".allowsHitTesting(!isReady)"))
    XCTAssertFalse(containerSource.contains("isLoadingFocusAnchorFocused"))
    XCTAssertFalse(containerSource.contains(".focusable(!isReady)"))
    XCTAssertFalse(containerSource.contains(".disabled(!isReady)"))
  }

  /// 源码里每个 `.disabled(...)` 的完整参数。
  private static func disabledArguments(in source: String) -> [String] {
    var arguments: [String] = []
    var searchStart = source.startIndex
    while let open = source.range(of: ".disabled(", range: searchStart..<source.endIndex) {
      var depth = 1
      var index = open.upperBound
      while index < source.endIndex, depth > 0 {
        if source[index] == "(" { depth += 1 } else if source[index] == ")" { depth -= 1 }
        index = source.index(after: index)
      }
      arguments.append(String(source[open.upperBound..<source.index(before: index)]))
      searchStart = index
    }
    return arguments
  }

  func testMediaDetailSeasonInformationButtonStaysEnabled() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    // 仅在取消订阅或等待订阅状态时禁用直接订阅，分季信息加载失败不影响按钮。
    XCTAssertTrue(source.contains("!Self.blocksHeaderSubscribe("))
    XCTAssertTrue(source.contains("return isUnsubscribing || preloadTask.isDirectSubscriptionStatusPending"))
    XCTAssertFalse(
      source.contains(".disabled(detail.canDirectlySubscribe && viewModel.isUnsubscribing)")
    )
    XCTAssertTrue(
      source.contains("if detail.canDirectlySubscribe && unsubscribing")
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
    XCTAssertFalse(source.contains("(.red)"), "登录失败只用通知说明")
  }

  func testHomeMediaHeaderPickerRowIsFocusSection() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Pages/HomeView.swift")
    let start = try XCTUnwrap(source.range(of: "struct MediaSectionView:"))
    let end = try XCTUnwrap(source.range(of: "struct MediaServerSearchMenuItems", range: start.upperBound..<source.endIndex))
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
    XCTAssertTrue(source.contains("if let sourceDetailTitle"))
    XCTAssertEqual(source.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces) == "detailActions" }.count, 2)
    XCTAssertTrue(source.contains("navigationCoordinator.push("))
    XCTAssertTrue(source.contains("subscribe.navigationMediaInfo()"))
  }

  @MainActor
  func testSubscriptionCancellationFailureUsesGlobalNotificationInSource() throws {
    let subscriptionsSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SubscriptionsView.swift")
    let detailSource = try Self.source(at: "MoviePilot-TV/Views/Pages/MediaDetailView.swift")

    XCTAssertTrue(
      containsTokensInOrder(subscriptionsSource, [
        "guard try await viewModel.deleteSubscribe(subscribe: item) else", "showUnsubscribeFailure()",
        "showUnsubscribeFailure(error)", "private func showUnsubscribeFailure(",
        "notificationManager.show(", "message: APIError.failureText(error, fallback: SubscriptionCancelConfirmation.failureMessage)",
        "type: .error",
      ]))
    XCTAssertTrue(
      containsTokensInOrder(detailSource, [
        "guard await viewModel.cancelSubscription(confirmation: confirmation) else", "notificationManager.show(",
        "message: viewModel.unsubscribeFailureMessage", "?? SubscriptionCancelConfirmation.failureMessage", "type: .error",
      ]))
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
    let reorganizeSheetSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/ReorganizeSheet.swift")
    let reorganizeViewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/ReorganizeViewModel.swift")
    let addDownloadSheetSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/AddDownloadSheet.swift")
    let addDownloadViewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/AddDownloadViewModel.swift")
    let transferSource = try Self.source(at: "MoviePilot-TV/Views/Pages/TransferHistoryView.swift")
    let subscriptionModifierSource = try Self.source(at: "MoviePilot-TV/Views/Components/SubscriptionModifier.swift")
    let forkSource = try Self.source(at: "MoviePilot-TV/Views/Sheets/ForkSubscribeSheet.swift")

    XCTAssertFalse(sheetStyleSource.contains("struct SheetFeedbackView: View"))
    XCTAssertTrue(sheetStyleSource.contains("struct SheetActionButton: View"))
    XCTAssertTrue(sheetStyleSource.contains("guard !isLoading, !isWaiting else { return }"))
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
    XCTAssertTrue(forkSource.contains("SheetCompactPanel("))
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
    // 订阅保存的并发保护由 SubscribeSheetViewModelTests.testConcurrentSaveCallsSendOnlyOneMutationRequest 验证。
    XCTAssertTrue(reorganizeViewModelSource.contains("guard !isSubmitting else { return false }"))
    XCTAssertTrue(
      reorganizeViewModelSource.contains("guard !isPreviewing, !isSubmitting else { return .notGenerated }")
    )
    XCTAssertTrue(reorganizeSheetSource.contains("(await viewModel.preview()).shouldPresent"))
    XCTAssertTrue(addDownloadViewModelSource.contains("guard !isSubmitting else { return }"))
    XCTAssertTrue(forkSource.contains("guard !isForking, subscriptionHandler.forkSheetRequest?.id == share.id else { return }"))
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
    XCTAssertFalse(source.contains("@FocusState private var focusedPreviewIndex: Int?"))
    XCTAssertFalse(source.contains(".focusable()"))
    XCTAssertFalse(source.contains(".focused($focusedPreviewIndex, equals: index)"))
    XCTAssertTrue(source.contains(".buttonStyle(TextCardButtonStyle(emphasizesFocus: true, isFullWidthRow: true))"))
    XCTAssertFalse(source.contains(".scaleEffect(isFocused"))
    XCTAssertFalse(source.contains(".scrollClipDisabled()"))
    XCTAssertTrue(source.contains("Text(\"整理预览\")"))
    XCTAssertFalse(source.contains("Label(\"整理预览\""))
    XCTAssertFalse(source.contains("Button(\"关闭\")"))
    XCTAssertFalse(source.contains("确认整理前后的文件路径"))
    XCTAssertFalse(containsTrimmedLineSequence(source, ["Text(name)", ".font("]))
    XCTAssertFalse(
      containsTrimmedLineSequence(
        source,
        ["Image(systemName: AppSymbol.arrowRight)", ".font("]
      )
    )
    XCTAssertTrue(containsTrimmedLineSequence(source, ["Text(\"整理预览\")", ".font(.title3.bold())"]))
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
    XCTAssertFalse(source.contains(".scrollClipDisabled()"))
    XCTAssertEqual(
      source.components(separatedBy: ".padding(.horizontal, 56)").count - 1,
      2
    )
    XCTAssertFalse(source.contains(".padding(.horizontal, 40)"))
    XCTAssertTrue(source.contains(".sheetPanelFrame(width: 1148, height: 820)"))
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
    let viewModel = ManualMediaSearchViewModel(source: .themoviedb, apiService: APIService.isolatedTestingInstance())
    viewModel.items = [MediaInfo(tmdb_id: 42, title: "旧结果")]
    viewModel.keyword = "  "

    await viewModel.search()

    XCTAssertTrue(viewModel.items.isEmpty)
    XCTAssertFalse(viewModel.isLoading)
  }

  @MainActor
  func testManualMediaSearchDismissalKeepsResultsUntilTransitionCompletes() async throws {
    let viewModel = ManualMediaSearchViewModel(source: .themoviedb, apiService: APIService.isolatedTestingInstance())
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
    let viewModel = ManualMediaSearchViewModel(source: .themoviedb, apiService: APIService.isolatedTestingInstance())
    viewModel.items = [MediaInfo(tmdb_id: 42, title: "旧结果")]
    viewModel.isLoading = true

    viewModel.presentationDidDisappear(retention: .milliseconds(20))
    viewModel.presentationDidAppear()
    await settleAsyncWindow()

    XCTAssertEqual(viewModel.items.map(\.tmdb_id), [42])
    XCTAssertFalse(viewModel.isLoading)
  }

  func testHorizontalLoadMoreIndicatorsAlignToPosterArea() throws {
    let creditsSource = try Self.source(at: "MoviePilot-TV/Views/Components/DetailCreditsRow.swift")
    // 媒体卡片行（推荐 / 豆瓣推荐 / 类似）的加载尾巴在共用货架里；人物卡片行在演职员行里。
    let shelfSource = try Self.source(at: "MoviePilot-TV/Views/Components/DetailMediaShelf.swift")
    let searchSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SearchView.swift")

    XCTAssertTrue(shelfSource.contains("RowLoadingTail(height: 384)"))
    XCTAssertTrue(creditsSource.contains("RowLoadingTail(height: 315)"))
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
    let source = try Self.source(at: "MoviePilot-TV/Views/Components/DetailPageShell.swift")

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
    let source = try Self.source(at: "MoviePilot-TV/Views/Components/DetailPageShell.swift")

    XCTAssertTrue(source.contains("guard focused, !showsContentPage else { return }"))
  }

  func testMediaGridPinsTopRowsWithoutContainerFocusReset() throws {
    let source = try Self.source(at: "MoviePilot-TV/Views/Components/MediaGridView.swift")
    let windowSource = try Self.source(at: "MoviePilot-TV/Services/ImageLoadWindow.swift")

    XCTAssertTrue(
      containsTokensInOrder(
        source,
        ["card(item, index) { isFocused in", "handleFocus("]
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
    let shell = try Self.source(at: "MoviePilot-TV/Views/Components/DetailPageShell.swift")
    let hero = try Self.source(at: "MoviePilot-TV/Views/Components/DetailHero.swift")
    let background = try Self.source(at: "MoviePilot-TV/Views/Components/DetailPageBackground.swift")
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
    XCTAssertTrue(view.contains("contentLayout: { viewModel.hasAppliedFullDetail ? contentLayout : nil }"))
    XCTAssertTrue(view.contains("isHeaderLoading: isEntryLoading,"))
    XCTAssertTrue(view.contains("isContentLoading: isEntryLoading,"))
    XCTAssertTrue(shell.contains(".disabled(locksContentPage)"))
    XCTAssertTrue(shell.contains(".accessibilityHidden(locksContentPage)"))
    XCTAssertTrue(view.contains("guard pageRequestsAllowed, presentationStyle == .direct, let detail else { return }"))
    XCTAssertTrue(view.contains("viewModel.applyFullDetail(detail)"))
    // 可变槽位就地占位，行高对齐真实 caption；加载感用占位上的斜向高光扫过，不用加载图标。
    XCTAssertTrue(hero.contains("placeholderLine(width:"))
    XCTAssertTrue(hero.contains("UIFont.preferredFont(forTextStyle: .caption1).lineHeight"))
    XCTAssertTrue(hero.contains("PlaceholderShimmer"))
    XCTAssertTrue(hero.contains("TimelineView(.animation)"))
    XCTAssertTrue(hero.contains("timeline.date.timeIntervalSinceReferenceDate / 2.0"))
    XCTAssertTrue(hero.contains(".white.opacity(0.5)"))
    XCTAssertTrue(hero.contains(".fill(Color.white.opacity(0.18))"))
    // 入口压暗跟着背景占位/大图走：占位显示时 0.22，大图解码后撤掉，第二页不用这层。
    XCTAssertTrue(background.contains("MediaDetailBackgroundPresentation.dimOpacity("))
    XCTAssertTrue(background.contains("backdrop: backdropPresentation,"))
    XCTAssertFalse(view.contains(".opacity(isEntryLoading ? 0.22 : 0)"))
    XCTAssertTrue(hero.contains(".mask(content)"))
    XCTAssertTrue(hero.contains("accessibilityReduceMotion"))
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
    XCTAssertTrue(source.contains("guard apiService.accessPolicy.canReadRules else {"))
    XCTAssertTrue(source.contains("customFilterRules = rules"))
  }

  func testSystemViewScopesLocalFeatureSettingsByPermission() throws {
    let viewSource = try Self.source(at: "MoviePilot-TV/Views/Pages/SystemView.swift")
    let viewModelSource = try Self.source(at: "MoviePilot-TV/ViewModels/SystemViewModel.swift")

    XCTAssertTrue(viewSource.contains("@ObservedObject private var apiService: APIService"))
    XCTAssertTrue(viewSource.contains("apiService: APIService"))
    XCTAssertTrue(viewSource.contains("private var canConfigureSubscriptions: Bool"))
    XCTAssertTrue(viewSource.contains("private var canConfigureSearch: Bool"))
    XCTAssertTrue(viewSource.contains("private var canConfigureCustomFilters: Bool"))
    XCTAssertTrue(viewSource.contains("apiService.canRequestSuperUserEndpoints"))
    XCTAssertTrue(viewSource.contains("if canConfigureSubscriptions {"))
    XCTAssertTrue(viewSource.contains("if canConfigureSearch {"))
    XCTAssertTrue(viewSource.contains("if canConfigureCustomFilters {"))
    XCTAssertFalse(viewSource.contains("guard canConfigureSearch else { return }"))
    XCTAssertTrue(viewSource.contains("guard isSelected, canConfigureCustomFilters else { return }"))
    XCTAssertTrue(viewModelSource.contains("guard apiService.accessPolicy.canSearchResources else {"))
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
