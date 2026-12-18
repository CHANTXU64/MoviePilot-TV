import XCTest

@testable import MoviePilot_TV

@MainActor
final class ExploreDefaultConfigurationTests: XCTestCase {
  override func setUp() {
    super.setUp()
    Self.clearDefaults()
    ExploreVisibilityURLProtocol.reset()
    XCTAssertTrue(APIService.installURLProtocolForTesting(ExploreVisibilityURLProtocol.self))
  }

  override func tearDown() {
    APIService.removeURLProtocolForTesting(ExploreVisibilityURLProtocol.self)
    Self.clearDefaults()
    super.tearDown()
  }

  nonisolated private static func clearDefaults() {
    for key in [
      ExploreViewModel.visibilityDefaultsKey, ExploreViewModel.orderDefaultsKey,
      ExploreViewModel.defaultConfigurationKey,
    ] {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  func testDefaultConfigurationRoundTripsWithPluginValues() throws {
    var config = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/old")))
    config.pluginFilterValues = ["sort": .string("hot"), "tags": .array([.string("a"), .string("b")])]
    config.selectedType = .tvs
    ExploreViewModel.saveDefaultConfiguration(config)
    XCTAssertEqual(ExploreViewModel.storedDefaultConfiguration(), config)
  }

  func testColdStartRestoresBuiltInDefaultWithTypeAndSort() async throws {
    var config = ExploreConfiguration()
    config.selectedType = .tvs
    config.tmdbSortBy = "vote_average.desc"
    config.tmdbVoteCount = 500
    ExploreViewModel.saveDefaultConfiguration(config)

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "themoviedb")
    XCTAssertEqual(viewModel.selectedType, .tvs)
    XCTAssertEqual(viewModel.tmdbSortBy, "vote_average.desc")
    XCTAssertTrue(viewModel.buildApiPath().hasPrefix("discover/tmdb_tvs?"))
    XCTAssertTrue(viewModel.buildApiPath().contains("sort_by=vote_average.desc"))
    XCTAssertTrue(viewModel.buildApiPath().contains("vote_count=500"))
  }

  func testPluginDefaultContractChangeResetsToNewDefaults() async throws {
    var saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/old")))
    saved.pluginFilterValues = ["sort": .string("hot")]
    ExploreViewModel.saveDefaultConfiguration(saved)
    // 插件升级：filter_params 合同变化（新增 lang）。对齐 Web ExtraSourceView：
    // 合同变化时清空旧值、用新默认重建，废弃字段不再发送。
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/new",
        "filter_params":{"sort":"new","lang":"zh"},"filter_ui":[]}]
      """)

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    // 首次来源加载完成前：不回退、保留保存值。
    XCTAssertEqual(viewModel.selectedSource.id, "custom:plug")
    XCTAssertEqual(viewModel.availableSources.first?.id, "custom:plug")
    XCTAssertEqual(viewModel.pluginFilterValues["sort"], .string("hot"))

    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "custom:plug")
    XCTAssertEqual(viewModel.selectedSource.descriptor?.api_path, "plugin/discover/new")
    XCTAssertEqual(viewModel.pluginFilterValues["sort"], .string("new"), "合同变化应重置为新默认")
    XCTAssertEqual(viewModel.pluginFilterValues["lang"], .string("zh"))
    XCTAssertTrue(viewModel.buildApiPath().hasPrefix("plugin/discover/new"))
    XCTAssertFalse(viewModel.buildApiPath().contains("sort=hot"), "废弃的保存值不得再发送")
    // 运行时解析不覆盖持久化默认。
    XCTAssertEqual(ExploreViewModel.storedDefaultConfiguration(), saved)
  }

  func testPluginDefaultContractUnchangedPreservesSavedValues() async throws {
    var saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/old")))
    saved.pluginFilterValues = ["sort": .string("hot")]
    ExploreViewModel.saveDefaultConfiguration(saved)
    // 仅 api_path 变化、filter_params 合同不变：保留用户保存值。
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/new",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.descriptor?.api_path, "plugin/discover/new")
    XCTAssertEqual(viewModel.pluginFilterValues["sort"], .string("hot"), "合同不变应保留保存值")
  }

  func testPluginDefaultConfirmedAbsentFallsBackWithoutOverwritingStore() async throws {
    let saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/gone")))
    ExploreViewModel.saveDefaultConfiguration(saved)
    ExploreVisibilityURLProtocol.setSources("[]")

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "themoviedb")
    XCTAssertEqual(ExploreViewModel.storedDefaultConfiguration(), saved)
  }

  func testHiddenDefaultSourceFallsBackWithoutOverwritingStore() async throws {
    let saved = ExploreConfiguration(source: .douban)
    ExploreViewModel.saveDefaultConfiguration(saved)
    let settings = ExploreViewModel(apiService: makeService(), sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["douban": false])

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "themoviedb")
    XCTAssertEqual(ExploreViewModel.storedDefaultConfiguration(), saved)
  }

  func testSavedDefaultAppliesOnCreationAndNotAgainOnRefresh() async throws {
    var saved = ExploreConfiguration(source: .douban)
    saved.doubanSort = "R"
    ExploreViewModel.saveDefaultConfiguration(saved)

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "douban")
    XCTAssertEqual(viewModel.doubanSort, "R")

    // 默认只在创建时读取：会话内修改后再次刷新不得重置。
    viewModel.selectedType = .tvs
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "douban")
    XCTAssertEqual(viewModel.selectedType, .tvs)
  }

  func testTopShelfDraftKeepsLegacyMergeBehavior() async throws {
    let old = DiscoverSourceDescriptor(
      name: "插件", mediaid_prefix: "plug", api_path: "plugin/discover/p",
      filter_params: ["sort": .string("new"), "category": .string("movie")], filter_ui: [], depends: nil)
    var saved = ExploreConfiguration(source: .custom(old))
    saved.pluginFilterValues = ["sort": .string("hot"), "category": .string("movie")]
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件","mediaid_prefix":"plug","api_path":"plugin/discover/p",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, sourcePolicy: .topShelf)
    await draft.refreshSources()
    XCTAssertEqual(draft.pluginFilterValues["category"], .string("movie"), "Top Shelf 保持原有合并行为")
    XCTAssertEqual(draft.pluginFilterValues["sort"], .string("hot"))
  }

  func testRestoreConfigurationPreservesTypeAndSort() async throws {
    let viewModel = ExploreViewModel(apiService: makeService())
    await viewModel.refreshSources()
    var saved = ExploreConfiguration(source: .douban)
    saved.doubanSort = "R"
    saved.selectedType = .tvs
    viewModel.restoreConfiguration(saved)
    XCTAssertEqual(viewModel.selectedSource.id, "douban")
    XCTAssertEqual(viewModel.doubanSort, "R")
    XCTAssertEqual(viewModel.selectedType, .tvs)
  }

  func testManualSelectSourceResetsFilters() async throws {
    let viewModel = ExploreViewModel(apiService: makeService())
    await viewModel.refreshSources()
    viewModel.tmdbSortBy = "vote_average.desc"
    viewModel.selectSource(.douban)
    XCTAssertEqual(viewModel.selectedSource.id, "douban")
    XCTAssertEqual(viewModel.doubanSort, "U", "手动切换来源应重置为新来源默认筛选")
  }

  func testHiddenPluginDefaultFallsBackBeforeFirstLoad() async throws {
    let saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug")))
    ExploreViewModel.saveDefaultConfiguration(saved)
    let settings = ExploreViewModel(apiService: makeService(), sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["custom:plug": false])
    // 不刷新来源（首次加载未完成）：已隐藏的插件默认不得保留，应回退第一个可用来源。
    let viewModel = ExploreViewModel(apiService: makeService(), configuration: saved)
    XCTAssertEqual(viewModel.selectedSource.id, "themoviedb")
    XCTAssertFalse(viewModel.availableSources.contains { $0.id == "custom:plug" })
  }

  /// 内置默认在创建时应用；目录请求失败不得把已保存的默认改回初始值。
  func testBuiltInSavedDefaultSurvivesSourceCatalogFailure() async throws {
    var saved = ExploreConfiguration(source: .douban)
    saved.selectedType = .tvs
    ExploreViewModel.saveDefaultConfiguration(saved)

    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let browse = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "douban")
    XCTAssertEqual(browse.selectedType, .tvs)
  }

  /// 慢目录回包不得覆盖用户在等待期间手动选择的来源。
  func testSlowCatalogDoesNotOverrideManualSelectionDuringRefresh() async throws {
    var saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug")))
    saved.pluginFilterValues = ["sort": .string("new")]
    ExploreViewModel.saveDefaultConfiguration(saved)

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """, delayMilliseconds: 400)
    let browse = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    browse.selectSource(.bangumi)
    XCTAssertEqual(browse.selectedSource.id, "bangumi")
    await refresh.value
    XCTAssertEqual(browse.selectedSource.id, "bangumi", "慢目录回包不得覆盖等待期间的选择")
  }

  /// 离页取消：旧目录请求只丢弃，不得把取消写成目录失败。
  func testCancelledRefreshDoesNotReportCatalogFailure() async throws {
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """, delayMilliseconds: 300)
    let browse = ExploreViewModel(apiService: makeService())
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(80))
    refresh.cancel()
    await refresh.value
    XCTAssertNil(browse.sourceCatalogState.failureMessage, "取消不是目录失败")
    XCTAssertFalse(browse.availableSources.contains { $0.id == "custom:plug" })
  }

  /// 目录里插件改名（接口与筛选合同不变）不应改变当前来源，也不重置已选筛选。
  func testCatalogRenameKeepsCurrentPluginSelectionAndFilters() async throws {
    let descriptor = makeDescriptor(path: "plugin/discover/plug")
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    var saved = ExploreConfiguration(source: .custom(descriptor))
    saved.pluginFilterValues = ["sort": .string("hot")]
    let browse = ExploreViewModel(apiService: makeService(), configuration: saved)
    await browse.refreshSources()

    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索改名","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "custom:plug")
    XCTAssertEqual(browse.selectedSource.title, "插件探索改名")
    XCTAssertEqual(browse.pluginFilterValues["sort"], .string("hot"))
  }

  /// 冷启动插件默认必须等目录确认后再请求；确认前不得直接打旧接口。
  func testColdStartPluginDefaultWaitsForCatalogConfirmation() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: [:], filter_ui: [], depends: nil)
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{},"filter_ui":[]}]
      """, delayMilliseconds: 300)
    let browse = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreConfiguration(source: .custom(descriptor)))
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(browse.paginator, "目录确认前不得为插件默认建分页器")
    XCTAssertTrue(pluginMediaRequests().isEmpty, "目录确认前不得请求插件旧接口")

    await refresh.value
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(browse.selectedSource.id, "custom:plug")
    XCTAssertFalse(pluginMediaRequests().isEmpty, "目录确认后应正常请求插件")
  }

  /// 冷启动插件默认遇到目录失败：停在插件上进入可重试的失败态，不请求旧接口、不允许存为默认；
  /// 重试成功后按保存的筛选正常取数。
  func testColdStartPluginDefaultWaitsThroughCatalogFailure() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    var saved = ExploreConfiguration(source: .custom(descriptor))
    saved.pluginFilterValues = ["sort": .string("new")]
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let browse = ExploreViewModel(apiService: makeService(), configuration: saved)
    await browse.refreshSources()
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(browse.selectedSource.id, "custom:plug")
    XCTAssertEqual(browse.sourceCatalogState, .failed("服务器暂时不可用，请稍后再试"), "页面据此显示失败与重试")
    XCTAssertNil(browse.paginator)
    XCTAssertTrue(pluginMediaRequests().isEmpty, "目录没确认就不该请求插件旧接口")
    XCTAssertFalse(browse.canSaveCurrentConfigurationAsDefault, "未确认的插件不得存为默认")

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)
    await browse.refreshSources()
    XCTAssertEqual(browse.sourceCatalogState, .loaded)
    XCTAssertEqual(browse.selectedSource.id, "custom:plug")
    XCTAssertEqual(browse.pluginFilterValues["sort"], .string("new"), "筛选定义不变，保留保存的筛选值")
    XCTAssertNotNil(browse.paginator, "目录确认后应为插件建分页器")
    XCTAssertTrue(browse.canSaveCurrentConfigurationAsDefault)
  }

  /// 内置来源全隐藏、默认又是插件时，目录失败要让页面进入可重试的失败态，而不是无限加载。
  func testUnconfirmedPluginWithAllBuiltInsHiddenReportsFailure() async throws {
    let settings = ExploreViewModel(
      apiService: makeService(), sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(
      Dictionary(uniqueKeysWithValues: DiscoverSource.allCases.map { ($0.id, false) }))

    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: [:], filter_ui: [], depends: nil)
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let browse = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .custom(descriptor)))
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "custom:plug")
    XCTAssertTrue(browse.availableSources.contains { $0.id == "custom:plug" })
    XCTAssertNil(browse.paginator)
    XCTAssertEqual(browse.sourceCatalogState, .failed("服务器暂时不可用，请稍后再试"), "页面据此显示失败与重试，而不是一直转圈")
    XCTAssertEqual(browse.sourceCatalogState.failureMessage, "服务器暂时不可用，请稍后再试")
  }

  private func pluginMediaRequests() -> [URLRequest] {
    ExploreVisibilityURLProtocol.requests.filter {
      $0.url?.path.contains("plugin/discover/plug") == true
    }
  }

  /// 「设为默认」保存当前正在看的配置，冷启动据此恢复。
  func testSaveCurrentConfigurationAsDefaultStoresForColdStart() async throws {
    ExploreVisibilityURLProtocol.setSources("[]")
    let browse = ExploreViewModel.makeBrowseViewModel(apiService: makeService())
    await browse.refreshSources()
    browse.selectedType = .tvs
    browse.tmdbSortBy = "vote_average.desc"

    browse.saveCurrentConfigurationAsDefault()

    let stored = try XCTUnwrap(ExploreViewModel.storedDefaultConfiguration())
    XCTAssertEqual(stored.selectedType, .tvs)
    XCTAssertEqual(stored.tmdbSortBy, "vote_average.desc")

    let coldStart = ExploreViewModel.makeBrowseViewModel(apiService: makeService())
    XCTAssertEqual(coldStart.selectedType, .tvs)
    XCTAssertEqual(coldStart.tmdbSortBy, "vote_average.desc")
  }

  /// 「设为默认」按钮的状态：没保存过时初始条件就是默认；改了筛选不是默认；保存后变成默认；
  /// 已保存的默认在别处被改写后，回到探索页重新读取。
  func testCurrentConfigurationDefaultStateFollowsSaveAndReset() async throws {
    ExploreVisibilityURLProtocol.setSources("[]")
    let browse = ExploreViewModel.makeBrowseViewModel(apiService: makeService())
    await browse.refreshSources()
    XCTAssertTrue(browse.isCurrentConfigurationDefault, "没保存过时按初始默认比较")

    browse.selectedType = .tvs
    XCTAssertFalse(browse.isCurrentConfigurationDefault)

    browse.saveCurrentConfigurationAsDefault()
    XCTAssertTrue(browse.isCurrentConfigurationDefault)

    browse.tmdbSortBy = "vote_average.desc"
    XCTAssertFalse(browse.isCurrentConfigurationDefault)

    ExploreViewModel.saveDefaultConfiguration(ExploreConfiguration())
    browse.reloadLocalConfig()
    browse.restoreConfiguration(ExploreConfiguration())
    XCTAssertTrue(browse.isCurrentConfigurationDefault, "重新读取后按新保存的默认比较")
  }

  /// 插件换了接口路径、筛选定义不变：冷启动按新路径恢复保存的默认后，按钮仍应显示「已是默认」。
  func testDefaultStateResolvesSavedPluginAgainstLatestCatalog() async throws {
    let saved = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/old",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    var config = ExploreConfiguration(source: .custom(saved))
    config.pluginFilterValues = ["sort": .string("new")]
    ExploreViewModel.saveDefaultConfiguration(config)
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/new",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)

    let browse = ExploreViewModel.makeBrowseViewModel(apiService: makeService())
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.descriptor?.api_path, "plugin/discover/new")
    XCTAssertEqual(browse.pluginFilterValues["sort"], .string("new"), "筛选定义不变，保留保存的筛选值")
    XCTAssertTrue(browse.isCurrentConfigurationDefault)

    browse.setPluginFilter("sort", value: .string("hot"))
    XCTAssertFalse(browse.isCurrentConfigurationDefault)
  }

  /// 两个插件共用请求路径和筛选时，「已是默认」要按来源区分，不能把 B 当成已保存的 A。
  func testDefaultStateDistinguishesPluginsSharingAPIPath() {
    let pluginA = DiscoverSourceDescriptor(
      name: "插件A", mediaid_prefix: "pa", api_path: "plugin/discover/shared",
      filter_params: [:], filter_ui: [], depends: nil)
    let pluginB = DiscoverSourceDescriptor(
      name: "插件B", mediaid_prefix: "pb", api_path: "plugin/discover/shared",
      filter_params: [:], filter_ui: [], depends: nil)
    let configA = ExploreConfiguration(source: .custom(pluginA))
    let configB = ExploreConfiguration(source: .custom(pluginB))
    XCTAssertEqual(configA.apiPath, configB.apiPath)

    ExploreViewModel.saveDefaultConfiguration(configA)
    let viewModel = ExploreViewModel(
      apiService: makeService(), sourcePolicy: .topShelf)
    viewModel.reloadLocalConfig()
    viewModel.restoreConfiguration(configB)
    XCTAssertFalse(viewModel.isCurrentConfigurationDefault)
    viewModel.restoreConfiguration(configA)
    XCTAssertTrue(viewModel.isCurrentConfigurationDefault)
  }

  /// 插件移到首位后下线：剩余来源恰好是默认顺序，仍要能恢复默认，清掉它的位置。
  func testDefaultSourceOrderCountsUninstalledPluginPosition() async throws {
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug","filter_params":{},"filter_ui":[]}]
      """)
    let content = ExploreViewModel(
      apiService: makeService(), sourcePolicy: .contentSettings)
    await content.refreshSources()
    let natural = content.availableSources.map(\.id)
    content.saveSourceOrder(ContentOrdering.moving(natural, from: natural.count - 1, to: 0))

    ExploreVisibilityURLProtocol.setSources("[]")
    await content.refreshSources()
    XCTAssertFalse(content.availableSources.contains { $0.id == "custom:plug" })
    XCTAssertFalse(content.isDefaultSourceOrder)

    content.resetSourceOrder()
    XCTAssertTrue(content.isDefaultSourceOrder)
  }

  /// 「恢复默认顺序」只在数据源顺序被改过时可按。
  func testDefaultSourceOrderStateFollowsMoves() async throws {
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug","filter_params":{},"filter_ui":[]}]
      """)
    let content = ExploreViewModel(
      apiService: makeService(), sourcePolicy: .contentSettings)
    await content.refreshSources()
    XCTAssertTrue(content.isDefaultSourceOrder)
    let natural = content.availableSources.map(\.id)
    XCTAssertEqual(natural.last, "custom:plug")

    content.saveSourceOrder(ContentOrdering.moving(natural, from: natural.count - 1, to: 0))
    XCTAssertFalse(content.isDefaultSourceOrder)
    XCTAssertEqual(content.availableSources.first?.id, "custom:plug")

    content.resetSourceOrder()
    XCTAssertTrue(content.isDefaultSourceOrder)
  }

  /// 来源编辑会话编号仍供数据源与顺序页、探索页重试使用。
  func testRestartEditingSessionChangesID() async throws {
    let viewModel = ExploreViewModel(
      apiService: makeService(), sourcePolicy: .contentSettings)
    let first = viewModel.editingSessionID
    viewModel.restartEditingSession()
    XCTAssertNotEqual(viewModel.editingSessionID, first)
    XCTAssertEqual(viewModel.sourceCatalogState, .idle)
  }

  /// 目录失败时用户手动切到内置来源，目录恢复后不得切回插件默认。
  func testManualSourceAfterCatalogFailureSurvivesRecovery() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    let browse = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .custom(descriptor)))

    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    await browse.refreshSources()
    browse.selectSource(.bangumi)

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "bangumi", "用户已改选，不得被插件默认覆盖")
  }

  /// 切回尚未确认的插件时，不能继续显示上一个来源的网格。
  func testSwitchingBackToUnconfirmedPluginClearsStaleGrid() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: [:], filter_ui: [], depends: nil)
    let browse = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .custom(descriptor)))

    browse.selectSource(.themoviedb)
    let deadline = Date().addingTimeInterval(3)
    while browse.paginator == nil, Date() < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertNotNil(browse.paginator, "内置来源应先建好分页器")

    browse.selectSource(.custom(descriptor))
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNil(browse.paginator, "未确认插件的旧网格应被清掉")
    XCTAssertTrue(pluginMediaRequests().isEmpty, "目录未确认前不得请求插件")
  }

  private func makeDescriptor(path: String) -> DiscoverSourceDescriptor {
    DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: path,
      filter_params: ["sort": .string("new")], filter_ui: [], depends: nil
    )
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "explore-default-test", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 504, user_name: "explore-default-test", avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "http://explore-visibility.local", token: user.access_token, currentUser: user
    )
    return service
  }
}
