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
      ExploreViewModel.defaultConfigurationKey, ExploreViewModel.defaultPendingKey,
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
    let settings = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["douban": false])

    let viewModel = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreViewModel.storedDefaultConfiguration() ?? ExploreConfiguration()
    )
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "themoviedb")
    XCTAssertEqual(ExploreViewModel.storedDefaultConfiguration(), saved)
  }

  func testPendingDefaultAppliesOnceOnTabEntry() async throws {
    var saved = ExploreConfiguration(source: .douban)
    saved.doubanSort = "R"
    ExploreViewModel.saveDefaultConfiguration(saved)

    let viewModel = ExploreViewModel(apiService: makeService())
    // 首次刷新成功即消费默认（VM 内部）。
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "douban")
    XCTAssertEqual(viewModel.doubanSort, "R")

    // 标志已消费：会话内修改后再次刷新不得重置。
    viewModel.selectedType = .tvs
    await viewModel.refreshSources()
    XCTAssertEqual(viewModel.selectedSource.id, "douban")
    XCTAssertEqual(viewModel.selectedType, .tvs)
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
  }

  func testNewPluginDefaultAppliesAfterRefreshOnTabEntry() async throws {
    // 探索页已打开，旧快照无新插件。
    ExploreVisibilityURLProtocol.setSources("[]")
    let service = makeService()
    let browse = ExploreViewModel(apiService: service)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "themoviedb")

    // 后端安装新插件；用户在设置选它做默认并保存筛选。
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"新插件","mediaid_prefix":"newplug","api_path":"plugin/discover/newplug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    var saved = ExploreConfiguration(source: .custom(DiscoverSourceDescriptor(
      name: "新插件", mediaid_prefix: "newplug", api_path: "plugin/discover/newplug",
      filter_params: ["sort": .string("new")], filter_ui: [], depends: nil)))
    saved.pluginFilterValues = ["sort": .string("hot")]
    ExploreViewModel.saveDefaultConfiguration(saved)

    // 回到探索页：刷新来源成功后由 VM 内部消费默认，新插件应生效。
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "custom:newplug")
    XCTAssertEqual(browse.pluginFilterValues["sort"], .string("hot"))
  }

  func testPendingDefaultRetainedOnSourceRefreshFailure() async throws {
    ExploreVisibilityURLProtocol.setSources("[]")
    let service = makeService()
    let browse = ExploreViewModel(apiService: service)
    await browse.refreshSources()

    // 安装新插件并设默认。
    let newPluginJSON = """
      [{"name":"新插件","mediaid_prefix":"newplug","api_path":"plugin/discover/newplug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """
    ExploreVisibilityURLProtocol.setSources(newPluginJSON)
    var saved = ExploreConfiguration(source: .custom(DiscoverSourceDescriptor(
      name: "新插件", mediaid_prefix: "newplug", api_path: "plugin/discover/newplug",
      filter_params: ["sort": .string("new")], filter_ui: [], depends: nil)))
    saved.pluginFilterValues = ["sort": .string("hot")]
    ExploreViewModel.saveDefaultConfiguration(saved)

    // 刷新失败：不得消费 pending，不得按旧快照回退丢失默认。
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    await browse.refreshSources()
    XCTAssertTrue(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
    XCTAssertNotEqual(browse.selectedSource.id, "custom:newplug")

    // 下次刷新成功：重新应用默认。
    ExploreVisibilityURLProtocol.setSources(newPluginJSON)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "custom:newplug")
    XCTAssertEqual(browse.pluginFilterValues["sort"], .string("hot"))
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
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
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .topShelf)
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

  func testPendingDefaultPreservesTypeAndSort() async throws {
    var saved = ExploreConfiguration(source: .douban)
    saved.doubanSort = "R"
    saved.selectedType = .tvs
    ExploreViewModel.saveDefaultConfiguration(saved)
    let viewModel = ExploreViewModel(apiService: makeService())
    await viewModel.refreshSources()
    viewModel.consumePendingDefaultIfNeeded()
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
    let settings = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["custom:plug": false])
    // 不刷新来源（首次加载未完成）：已隐藏的插件默认不得保留，应回退第一个可用来源。
    let viewModel = ExploreViewModel(apiService: makeService(), configuration: saved)
    XCTAssertEqual(viewModel.selectedSource.id, "themoviedb")
    XCTAssertFalse(viewModel.availableSources.contains { $0.id == "custom:plug" })
  }

  /// 接线守卫：探索页手动切换来源必须经 selectSource，不得用 onChange(of: selectedSource)
  /// 触发重置（否则程序化恢复/解析默认会被重置）。View 挂载后的焦点/运行时仍须真机验收。
  func testExploreViewRoutesManualSourceChangeThroughSelectSourceInSource() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("MoviePilot-TV/Views/Pages/ExploreView.swift")
    let source = try String(contentsOf: url)
    XCTAssertTrue(source.contains("viewModel.selectSource"))
    XCTAssertFalse(source.contains(".onChange(of: viewModel.selectedSource)"))
    XCTAssertTrue(
      source.contains("else if viewModel.sourceCatalogState == .failed"),
      "来源列表失败时页面要显示可重试的空状态，不能一直转圈")
    XCTAssertTrue(
      source.contains("ExploreLoadKey(isSelected: isSelected, session: viewModel.editingSessionID)"),
      "重试应换会话编号交给页面任务重新请求")
  }

  /// 目录同步只改当前插件名称时，不应被当成用户编辑而吞掉刚保存的插件默认。
  func testPluginCatalogRenameDoesNotMaskPendingDefault() async throws {
    let descriptorA = DiscoverSourceDescriptor(
      name: "插件A", mediaid_prefix: "a", api_path: "plugin/discover/a",
      filter_params: [:], filter_ui: [], depends: nil)
    let descriptorB = DiscoverSourceDescriptor(
      name: "插件B", mediaid_prefix: "b", api_path: "plugin/discover/b",
      filter_params: [:], filter_ui: [], depends: nil)
    ExploreViewModel.saveDefaultConfiguration(ExploreConfiguration(source: .custom(descriptorB)))
    ExploreVisibilityURLProtocol.setSources(
      """
      [
        {"name":"插件A改名","mediaid_prefix":"a","api_path":"plugin/discover/a","filter_params":{},"filter_ui":[]},
        {"name":"插件B","mediaid_prefix":"b","api_path":"plugin/discover/b","filter_params":{},"filter_ui":[]}
      ]
      """, delayMilliseconds: 300)

    let browse = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .custom(descriptorA)))
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "custom:b", "目录同步改名不得吞掉本次保存的默认")
  }

  /// 切走再切回也是用户选择，不能因为配置值相等就让迟到的插件默认覆盖。
  func testSwitchingAwayAndBackStillCountsAsManualChoice() async throws {
    ExploreViewModel.saveDefaultConfiguration(
      ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug"))))
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """, delayMilliseconds: 400)
    let browse = ExploreViewModel(apiService: makeService())
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    browse.selectSource(.bangumi)
    browse.selectSource(.themoviedb)
    await refresh.value
    XCTAssertEqual(browse.selectedSource.id, "themoviedb")
    XCTAssertTrue(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "用户切回原来源仍算本次选择，默认留到下次进入")
  }

  /// 来源行文案：选中行也要能看到来源状态，否则「插件已卸载」永远显示不出来。
  /// 内置默认不依赖插件目录：目录请求失败时仍应在进入探索页时应用。
  func testBuiltInPendingDefaultAppliesWhenSourceCatalogFails() async throws {
    var saved = ExploreConfiguration(source: .douban)
    saved.selectedType = .tvs
    ExploreViewModel.saveDefaultConfiguration(saved)

    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let browse = ExploreViewModel(apiService: makeService())
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "douban")
    XCTAssertEqual(browse.selectedType, .tvs)
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
  }

  /// 来源被隐藏时不能应用默认，也不能把 pending 丢掉。
  func testPendingDefaultRetainedWhileSourceHidden() async throws {
    ExploreViewModel.saveDefaultConfiguration(ExploreConfiguration(source: .douban))
    let settings = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["douban": false])

    let browse = ExploreViewModel(apiService: makeService())
    await browse.refreshSources()
    XCTAssertNotEqual(browse.selectedSource.id, "douban")
    XCTAssertTrue(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "来源被隐藏时保留 pending，等可用后再应用")

    settings.saveSourceVisibility(["douban": true])
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "douban")
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
  }

  /// 离页取消：旧刷新只丢弃结果，不得消费离开之后才保存的默认。
  func testCancelledRefreshDoesNotConsumeDefaultSavedAfterLeaving() async throws {
    ExploreVisibilityURLProtocol.setSources("[]", delayMilliseconds: 300)
    let browse = ExploreViewModel(apiService: makeService())
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(80))
    refresh.cancel()
    ExploreViewModel.saveDefaultConfiguration(ExploreConfiguration(source: .douban))
    await refresh.value
    XCTAssertNotEqual(browse.selectedSource.id, "douban", "已离开页面的旧刷新不得应用新保存的默认")
    XCTAssertTrue(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "默认应留给下一次仍有效的进入")
  }

  /// 内置默认不依赖目录：慢目录回包前就要生效，回包后也不能改回去。
  func testBuiltInPendingDefaultAppliesBeforeSlowCatalogReturns() async throws {
    var saved = ExploreConfiguration(source: .douban)
    saved.selectedType = .tvs
    ExploreViewModel.saveDefaultConfiguration(saved)

    ExploreVisibilityURLProtocol.setSources("[]", delayMilliseconds: 400)
    let browse = ExploreViewModel(apiService: makeService())
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(browse.selectedSource.id, "douban")
    XCTAssertEqual(browse.selectedType, .tvs)
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
    await refresh.value
    XCTAssertEqual(browse.selectedSource.id, "douban", "回包后不得改回旧来源")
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
    let browse = ExploreViewModel(apiService: makeService())
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    browse.selectSource(.bangumi)
    XCTAssertEqual(browse.selectedSource.id, "bangumi")
    await refresh.value
    XCTAssertEqual(browse.selectedSource.id, "bangumi", "慢目录回包不得覆盖等待期间的选择")
    XCTAssertTrue(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "未应用的插件默认保留给下次进入")
  }

  /// 等待插件目录期间手动改筛选，也属于本次浏览的选择，迟到的插件默认不得覆盖。
  func testSlowPluginDefaultDoesNotOverrideManualFilterEdits() async throws {
    var saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug")))
    saved.pluginFilterValues = ["sort": .string("new")]
    ExploreViewModel.saveDefaultConfiguration(saved)
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """, delayMilliseconds: 400)
    let browse = ExploreViewModel(apiService: makeService())
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    browse.tmdbSortBy = "vote_average.desc"
    await refresh.value
    XCTAssertEqual(browse.selectedSource.id, "themoviedb", "迟到的插件默认不得改动本次浏览来源")
    XCTAssertEqual(browse.tmdbSortBy, "vote_average.desc")
    XCTAssertTrue(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "未应用的插件默认保留给下次进入")
  }

  /// 显隐变化后不能用旧可用列表判断：保存豆瓣默认后再隐藏豆瓣，刷新不得把 pending 消耗掉。
  func testHiddenPendingDefaultIsNotConsumedAtRefreshStart() async throws {
    ExploreViewModel.saveDefaultConfiguration(ExploreConfiguration(source: .douban))
    let browse = ExploreViewModel(apiService: makeService())
    let settings = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["douban": false])

    await browse.refreshSources()
    XCTAssertNotEqual(browse.selectedSource.id, "douban")
    XCTAssertTrue(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "隐藏来源的默认不得被消耗")

    settings.saveSourceVisibility(["douban": true])
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "douban")
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
  }

  /// 接线守卫：「数据源与顺序」页也要按会话编号刷新，退场动画期间重开能重新拉来源。
  func testContentOrderingPageRefreshesPerSessionInSource() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("MoviePilot-TV/Views/Pages/SystemView.swift")
    let source = try String(contentsOf: url)
    XCTAssertTrue(source.contains("exploreContentSources.restartEditingSession()"))
    XCTAssertTrue(source.contains(".task(id: exploreContentSources.editingSessionID)"))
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

  /// 冷启动插件默认遇到目录失败：不应继续请求旧接口，回退到内置来源。
  func testColdStartPluginDefaultFallsBackWhenCatalogFails() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: [:], filter_ui: [], depends: nil)
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503, delayMilliseconds: 300)
    let browse = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreConfiguration(source: .custom(descriptor)))
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(browse.paginator)
    await refresh.value
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(browse.selectedSource.id, "themoviedb")
    XCTAssertTrue(pluginMediaRequests().isEmpty, "目录没确认就不该请求插件旧接口")
  }

  /// 内置来源全隐藏、默认又是插件时，目录失败要让页面进入可重试的失败态，而不是无限加载。
  func testUnconfirmedPluginWithAllBuiltInsHiddenReportsFailure() async throws {
    let settings = ExploreViewModel(
      apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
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
    XCTAssertEqual(browse.sourceCatalogState, .failed, "页面据此显示失败与重试，而不是一直转圈")
  }

  private func pluginMediaRequests() -> [URLRequest] {
    ExploreVisibilityURLProtocol.requests.filter {
      $0.url?.path.contains("plugin/discover/plug") == true
    }
  }

  /// 「设为默认」保存当前正在看的配置；当前页已生效，不再排队应用，并清掉旧的待应用标记。
  func testSaveCurrentConfigurationAsDefaultStoresWithoutPending() async throws {
    ExploreVisibilityURLProtocol.setSources("[]")
    let browse = ExploreViewModel.makeBrowseViewModel(apiService: makeService())
    await browse.refreshSources()
    browse.selectedType = .tvs
    browse.tmdbSortBy = "vote_average.desc"

    // 模拟已有一个待应用的默认：保存当前配置后不应再排队。
    ExploreViewModel.saveDefaultConfiguration(ExploreConfiguration(source: .douban))
    XCTAssertTrue(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
    browse.saveCurrentConfigurationAsDefault()

    let stored = try XCTUnwrap(ExploreViewModel.storedDefaultConfiguration())
    XCTAssertEqual(stored.selectedType, .tvs)
    XCTAssertEqual(stored.tmdbSortBy, "vote_average.desc")
    XCTAssertFalse(
      UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey),
      "当前页已经生效，不应再排队应用一次")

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
    ExploreViewModel.saveDefaultConfiguration(config, markPending: false)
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
      apiService: makeService(), loadsResults: false, sourcePolicy: .topShelf)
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
      apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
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
      apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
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
      apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    let first = viewModel.editingSessionID
    viewModel.restartEditingSession()
    XCTAssertNotEqual(viewModel.editingSessionID, first)
    XCTAssertEqual(viewModel.sourceCatalogState, .idle)
  }

  /// 接线守卫：按钮必须落在横向筛选条末尾；设置的探索页分组只剩「数据源与顺序」，不再有默认配置。
  func testDefaultConfigurationEntryPointsInSource() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
    let explore = try String(
      contentsOf: root.appendingPathComponent("MoviePilot-TV/Views/Pages/ExploreView.swift"))
    guard let filterStart = explore.range(of: "struct FilterPickersView"),
      let filterEnd = explore.range(of: "// MARK: - TheMovieDb 筛选器"),
      filterStart.upperBound < filterEnd.lowerBound
    else {
      XCTFail("未找到横向筛选条源码区间")
      return
    }
    let filterBar = String(explore[filterStart.upperBound..<filterEnd.lowerBound])
    XCTAssertTrue(filterBar.contains("Label(\"设为默认\""), "按钮应在横向筛选条里")
    XCTAssertTrue(filterBar.contains("saveCurrentConfigurationAsDefault()"), "按钮应保存当前配置")
    XCTAssertTrue(
      filterBar.contains(".disabled(!viewModel.canSaveCurrentConfigurationAsDefault)"),
      "插件目录未确认时应禁用保存")

    guard let headerStart = explore.range(of: "private var headerView"),
      let headerEnd = explore.range(of: "// MARK: - 数据源选择器")
    else {
      XCTFail("未找到探索页页头源码区间")
      return
    }
    let header = String(explore[headerStart.upperBound..<headerEnd.lowerBound])
    XCTAssertTrue(
      header.contains("Label(\"重试\"") && header.contains("restartEditingSession()"),
      "保留网格时也要有目录失败的重试入口")

    let system = try String(
      contentsOf: root.appendingPathComponent("MoviePilot-TV/Views/Pages/SystemView.swift"))
    guard let sectionStart = system.range(of: "section(\"探索页\")"),
      let sectionEnd = system.range(of: "section(\"聚合搜索\")"),
      sectionStart.upperBound < sectionEnd.lowerBound
    else {
      XCTFail("未找到设置页探索区间")
      return
    }
    let explorationSection = String(system[sectionStart.upperBound..<sectionEnd.lowerBound])
    XCTAssertTrue(explorationSection.contains("row(\"数据源与顺序\""))
    XCTAssertFalse(explorationSection.contains("默认配置"))
    XCTAssertFalse(explorationSection.contains("恢复初始默认"))
    XCTAssertFalse(system.contains("push(.exploreDefault)"))
    XCTAssertFalse(system.contains("exploreDefaultDraft"))
  }

  /// 目录未确认前，页面上的旧插件配置不得覆盖已有默认。
  func testSaveCurrentConfigurationBlockedUntilCatalogConfirmsPlugin() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)
    let browse = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .custom(descriptor)))
    await browse.refreshSources()
    XCTAssertTrue(browse.canSaveCurrentConfigurationAsDefault)

    // 已有一份有效的内置默认（不是待应用状态）。
    ExploreViewModel.saveDefaultConfiguration(
      ExploreConfiguration(source: .douban), markPending: false)
    XCTAssertEqual(
      ExploreViewModel.storedDefaultConfiguration()?.selectedSource.id, "douban")

    // 下一次目录刷新在途：页面仍显示上一份目录里的插件。
    ExploreVisibilityURLProtocol.setSources("[]", delayMilliseconds: 300)
    let refresh = Task { await browse.refreshSources() }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertFalse(
      browse.canSaveCurrentConfigurationAsDefault, "目录未确认前插件配置不得保存")
    browse.saveCurrentConfigurationAsDefault()
    XCTAssertEqual(
      ExploreViewModel.storedDefaultConfiguration()?.selectedSource.id, "douban",
      "不得用旧插件覆盖有效默认")
    await refresh.value
  }

  /// 冷启动回退到内置来源后，目录恢复且用户没动过筛选时应还原插件默认。
  func testColdStartFallbackRestoresPluginDefaultAfterCatalogRecovers() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    var saved = ExploreConfiguration(source: .custom(descriptor))
    saved.pluginFilterValues = ["sort": .string("hot")]
    let browse = ExploreViewModel(apiService: makeService(), configuration: saved)

    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "themoviedb")

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "custom:plug", "目录恢复后应回到插件默认")
    XCTAssertEqual(browse.pluginFilterValues["sort"], .string("hot"))
  }

  /// 回退后用户主动改选来源或筛选，则目录恢复时不再还原插件默认。
  func testColdStartFallbackDoesNotOverrideUserChoice() async throws {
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

  /// 保存当前（内置）配置后，目录恢复时不得再还原旧插件默认。
  func testSavingBuiltInDefaultCancelsPluginRestoration() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    var saved = ExploreConfiguration(source: .custom(descriptor))
    saved.pluginFilterValues = ["sort": .string("hot")]
    let browse = ExploreViewModel(apiService: makeService(), configuration: saved)

    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "themoviedb")
    XCTAssertTrue(browse.canSaveCurrentConfigurationAsDefault)
    browse.saveCurrentConfigurationAsDefault()

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)
    await browse.refreshSources()
    XCTAssertEqual(browse.selectedSource.id, "themoviedb", "保存新默认后不应再恢复旧插件")
    XCTAssertEqual(
      ExploreViewModel.storedDefaultConfiguration()?.selectedSource.id, "themoviedb")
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
