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

  func testDefaultDraftResetsDeprecatedFieldsOnContractChange() async throws {
    let old = DiscoverSourceDescriptor(
      name: "插件", mediaid_prefix: "plug", api_path: "plugin/discover/p",
      filter_params: ["sort": .string("new"), "category": .string("movie")], filter_ui: [], depends: nil)
    var saved = ExploreConfiguration(source: .custom(old))
    saved.pluginFilterValues = ["sort": .string("hot"), "category": .string("movie")]
    // 新版删除 category 字段。
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件","mediaid_prefix":"plug","api_path":"plugin/discover/p",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .defaultSettings)
    await draft.refreshSources()
    XCTAssertNil(draft.pluginFilterValues["category"], "编辑页合同变化应丢弃废弃字段")
    XCTAssertEqual(draft.pluginFilterValues["sort"], .string("new"))
    ExploreViewModel.saveDefaultConfiguration(draft.configuration)
    XCTAssertNil(ExploreViewModel.storedDefaultConfiguration()?.pluginFilterValues["category"])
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

  func testDraftRestoreDoesNotWriteStorage() async throws {
    let draft = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .defaultSettings)
    draft.restoreConfiguration(ExploreConfiguration(source: .anilist))
    XCTAssertNil(ExploreViewModel.storedDefaultConfiguration())
    XCTAssertFalse(UserDefaults.standard.bool(forKey: ExploreViewModel.defaultPendingKey))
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

  /// 隐藏的插件默认来源也要用过滤前的目录解析，避免编辑页沿用旧描述保存废弃字段。
  func testHiddenDefaultPluginSourceRefreshesDescriptorFromCatalog() async throws {
    let old = DiscoverSourceDescriptor(
      name: "插件旧名", mediaid_prefix: "plug", api_path: "plugin/discover/old",
      filter_params: ["sort": .string("hot")], filter_ui: [], depends: nil)
    var saved = ExploreConfiguration(source: .custom(old))
    saved.pluginFilterValues = ["sort": .string("hot")]
    // 用户隐藏该来源；插件随后升级：改名、换路径，filter_params 合同不变。
    let settings = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["custom:plug": false])
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件新名","mediaid_prefix":"plug","api_path":"plugin/discover/new",
        "filter_params":{"sort":"hot"},"filter_ui":[]}]
      """)

    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .defaultSettings)
    await draft.refreshSources()
    XCTAssertEqual(draft.selectedSource.title, "插件新名")
    XCTAssertEqual(draft.selectedSource.descriptor?.api_path, "plugin/discover/new")
    XCTAssertEqual(draft.pluginFilterValues["sort"], .string("hot"), "合同不变保留保存值")
    XCTAssertTrue(draft.buildApiPath().hasPrefix("plugin/discover/new"))
    XCTAssertEqual(draft.availableSources.first?.id, "custom:plug")
    XCTAssertEqual(draft.sourceVisibility["custom:plug"], false)
  }

  /// 目录确认插件已不存在时，草稿保留旧描述但必须标为不可用，不能当正常来源继续保存。
  func testUninstalledPluginSourceMarkedUnresolvedInDraft() async throws {
    let saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/gone")))
    ExploreVisibilityURLProtocol.setSources("[]")
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .defaultSettings)
    await draft.refreshSources()
    XCTAssertTrue(draft.unresolvedSourceIDs.contains("custom:plug"))
    XCTAssertEqual(draft.availableSources.first?.id, "custom:plug")
    XCTAssertTrue(draft.isPluginContractPending, "目录里已没有该插件，旧草稿不得放开保存")
    XCTAssertFalse(draft.canRetrySourceCatalog, "插件已卸载，重试目录没有意义")
  }

  /// 历史目录成功不能为本次进入背书：再次进入遇到 503，草稿必须重新收紧。
  func testLaterCatalogFailureDoesNotReuseEarlierSuccess() async throws {
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    let draft = ExploreViewModel(
      apiService: makeService(),
      configuration: ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug"))),
      loadsResults: false, sourcePolicy: .defaultSettings)
    await draft.refreshSources()
    XCTAssertFalse(draft.isPluginContractPending)

    draft.prepareDefaultDraftForEditing()
    XCTAssertTrue(draft.isPluginContractPending, "重新进入时合同还没确认")
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    await draft.refreshSources()
    XCTAssertTrue(draft.isPluginContractPending, "本次目录失败不得沿用上一次成功")
    XCTAssertTrue(draft.canRetrySourceCatalog)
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

  /// 标记必须随目录整体重算：改选来源或插件重新出现后都不能残留，否则会误标已安装的插件。
  func testUninstalledPluginMarkerClearsWhenPluginReturnsOrSelectionChanges() async throws {
    let saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/gone")))
    ExploreVisibilityURLProtocol.setSources("[]")
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .defaultSettings)
    await draft.refreshSources()
    XCTAssertTrue(draft.unresolvedSourceIDs.contains("custom:plug"))

    // 改选内置来源：旧插件不再出现在列表，标记随即清除。
    draft.restoreConfiguration(ExploreConfiguration(source: .themoviedb))
    XCTAssertFalse(draft.unresolvedSourceIDs.contains("custom:plug"))
    XCTAssertFalse(draft.availableSources.contains { $0.id == "custom:plug" })

    // 插件重新出现：同一份旧默认草稿刷新后不得残留标记，并换成最新描述。
    draft.restoreConfiguration(saved)
    ExploreVisibilityURLProtocol.setSources("""
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    await draft.refreshSources()
    XCTAssertFalse(draft.unresolvedSourceIDs.contains("custom:plug"))
    XCTAssertEqual(draft.selectedSource.descriptor?.api_path, "plugin/discover/plug")
  }

  /// 来源行文案：选中行也要能看到来源状态，否则「插件已卸载」永远显示不出来。
  func testSourceRowShowsSelectionAndStatusTogether() {
    XCTAssertEqual(
      ExploreConfigurationSourceListPage.rowValue(isSelected: true, note: "插件已卸载"),
      "已选择 · 插件已卸载")
    XCTAssertEqual(
      ExploreConfigurationSourceListPage.rowValue(isSelected: true, note: "已隐藏"), "已选择 · 已隐藏")
    XCTAssertEqual(ExploreConfigurationSourceListPage.rowValue(isSelected: true, note: nil), "已选择")
    XCTAssertEqual(
      ExploreConfigurationSourceListPage.rowValue(isSelected: false, note: "已隐藏"), "已隐藏")
    XCTAssertNil(ExploreConfigurationSourceListPage.rowValue(isSelected: false, note: nil))
  }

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

  /// 接线守卫：进入默认配置编辑页必须刷新插件目录，避免只打开过本页时用旧描述保存筛选。
  /// 统计源码只能证明接线，实际刷新时序、焦点与视觉仍须运行验收。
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

  /// 插件合同刷新完成前，编辑页必须视为合同不可用。
  func testPluginContractPendingWhileCatalogRefreshing() async throws {
    let saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug")))
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """, delayMilliseconds: 400)
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .defaultSettings)
    XCTAssertTrue(draft.isPluginContractPending, "首次进入还没确认合同")
    XCTAssertFalse(draft.canRetrySourceCatalog)
    let refresh = Task { await draft.refreshSources() }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(draft.isPluginContractPending)
    await refresh.value
    XCTAssertFalse(draft.isPluginContractPending)
  }

  /// 目录失败后合同仍未确认：编辑与保存保持收紧，并提供重试；成功后才放开。
  func testFailedCatalogKeepsPluginContractPendingForRetry() async throws {
    let saved = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug")))
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: saved, loadsResults: false, sourcePolicy: .defaultSettings)
    XCTAssertTrue(draft.isPluginContractPending)
    XCTAssertFalse(draft.canRetrySourceCatalog)

    await draft.refreshSources()
    XCTAssertTrue(draft.isPluginContractPending, "目录失败后合同仍未确认，不得放开保存")
    XCTAssertTrue(draft.canRetrySourceCatalog)

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """)
    await draft.refreshSources()
    XCTAssertFalse(draft.isPluginContractPending)
    XCTAssertFalse(draft.canRetrySourceCatalog)
  }

  /// 目录失败与当前来源无关：内置默认也要能重试，服务恢复后无需退出编辑页。
  func testBuiltInDraftOffersCatalogRetryAfterFailure() async throws {
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let draft = ExploreViewModel(
      apiService: makeService(), loadsResults: false, sourcePolicy: .defaultSettings)
    XCTAssertFalse(draft.canRetrySourceCatalog)
    await draft.refreshSources()
    XCTAssertTrue(draft.canRetrySourceCatalog, "内置来源遇到目录失败也应提供重试")
    XCTAssertFalse(draft.isPluginContractPending, "内置来源不受插件合同门禁影响")

    ExploreVisibilityURLProtocol.setSources("[]")
    await draft.refreshSources()
    XCTAssertFalse(draft.canRetrySourceCatalog)
  }

  /// 内置来源不依赖插件合同，编辑页不应被目录状态锁住。
  func testBuiltInDraftDoesNotRequirePluginContract() async throws {
    let draft = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .defaultSettings)
    XCTAssertFalse(draft.isPluginContractPending)
    XCTAssertFalse(draft.canRetrySourceCatalog)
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

  /// 接线守卫：编辑页区间内必须自己触发目录刷新，并接上合同刷新状态收紧保存；
  /// 只统计源码证明接线，实际时序、焦点与视觉仍须运行验收。
  func testDefaultConfigPageRefreshesCatalogOnEntryInSource() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("MoviePilot-TV/Views/Pages/SystemView.swift")
    let source = try String(contentsOf: url)
    guard let start = source.range(of: "private var exploreDefaultPage"),
      let end = source.range(of: "private var exploreDefaultSourcesPage"),
      start.upperBound < end.lowerBound
    else {
      XCTFail("未找到默认配置编辑页源码区间")
      return
    }
    let page = String(source[start.upperBound..<end.lowerBound])
    XCTAssertTrue(
      page.contains(".task(id: exploreDefaultDraft.editingSessionID)"),
      "编辑页必须按会话编号刷新目录，退场动画期间重开也能重新请求")
    XCTAssertTrue(page.contains("isPluginContractPending"), "编辑页应根据合同刷新状态收紧保存")
    XCTAssertTrue(page.contains("canRetrySourceCatalog"), "编辑页应提供目录刷新失败的重试入口")
    XCTAssertTrue(
      page.contains("exploreDefaultDraft.restartEditingSession()"),
      "重试入口应换会话编号交给 task(id:) 重新请求，而不是另起一次刷新")
    XCTAssertTrue(page.contains("sourceStatusNote: exploreDefaultDraft.selectedSourceStatusNote"))

    guard let topShelfStart = source.range(of: "private var topShelfExplorePage"),
      let topShelfEnd = source.range(of: "private var topShelfExploreSourcesPage")
    else {
      XCTFail("未找到主屏探索页源码区间")
      return
    }
    let topShelfPage = String(source[topShelfStart.upperBound..<topShelfEnd.lowerBound])
    XCTAssertFalse(
      topShelfPage.contains("sourceStatusNote"),
      "主屏探索页不套用探索页的显隐/默认配置说明")

    guard let sourcesStart = source.range(of: "private var exploreDefaultSourcesPage"),
      let sourcesEnd = source.range(of: "private func exploreDefaultFieldPage")
    else {
      XCTFail("未找到数据源子页源码区间")
      return
    }
    let sourcesPage = String(source[sourcesStart.upperBound..<sourcesEnd.lowerBound])
    XCTAssertFalse(
      sourcesPage.contains("refreshSources"),
      "数据源子页不得单独刷新目录，否则取消后会把父编辑页留在 loading")
  }

  /// 接线守卫：「内容与顺序」页也要按会话编号刷新，退场动画期间重开能重新拉来源。
  func testContentOrderingPageRefreshesPerSessionInSource() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("MoviePilot-TV/Views/Pages/SystemView.swift")
    let source = try String(contentsOf: url)
    XCTAssertTrue(source.contains("exploreContentSources.restartEditingSession()"))
    XCTAssertTrue(source.contains(".task(id: exploreContentSources.editingSessionID)"))
  }

  /// 每次进入编辑页都换会话编号，视图据此重新触发目录刷新。
  func testEditingSessionIDChangesOnEachOpen() async throws {
    let draft = ExploreViewModel(apiService: makeService(), loadsResults: false, sourcePolicy: .defaultSettings)
    let first = draft.editingSessionID
    draft.prepareDefaultDraftForEditing()
    let second = draft.editingSessionID
    XCTAssertNotEqual(second, first)
    draft.prepareDefaultDraftForEditing()
    XCTAssertNotEqual(draft.editingSessionID, second)
  }

  /// 关闭编辑页时在途的目录请求不得被下一次进入复用：新会话必须重新请求并看到新目录。
  func testReopeningEditorStartsFreshCatalogRequest() async throws {
    let descriptor = DiscoverSourceDescriptor(
      name: "插件探索", mediaid_prefix: "plug", api_path: "plugin/discover/plug",
      filter_params: [:], filter_ui: [], depends: nil)
    let draft = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .custom(descriptor)),
      loadsResults: false, sourcePolicy: .defaultSettings)

    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{},"filter_ui":[]}]
      """, delayMilliseconds: 300)
    let first = Task { await draft.refreshSources() }
    try await Task.sleep(for: .milliseconds(80))
    first.cancel()
    draft.prepareDefaultDraftForEditing()

    // 两次进入之间插件被卸载：新会话必须发新请求，并用新目录确认合同。
    ExploreVisibilityURLProtocol.setSources("[]")
    await draft.refreshSources()
    await first.value

    let catalogRequests = ExploreVisibilityURLProtocol.requests.filter {
      $0.url?.path == "/api/v1/discover/source"
    }
    XCTAssertGreaterThanOrEqual(catalogRequests.count, 2, "新会话必须重新请求目录")
    XCTAssertTrue(draft.isPluginContractPending, "旧回包不得确认已卸载的插件")
    XCTAssertTrue(draft.unresolvedSourceIDs.contains("custom:plug"))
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

  /// 编辑页数据源行要说明为什么不能保存、或保存后为什么不会生效。
  func testSelectedSourceStatusNoteExplainsLockAndHidden() async throws {
    let plugin = ExploreConfiguration(source: .custom(makeDescriptor(path: "plugin/discover/plug")))

    // 加载中
    ExploreVisibilityURLProtocol.setSources(
      """
      [{"name":"插件探索","mediaid_prefix":"plug","api_path":"plugin/discover/plug",
        "filter_params":{"sort":"new"},"filter_ui":[]}]
      """, delayMilliseconds: 300)
    let loading = ExploreViewModel(
      apiService: makeService(), configuration: plugin, loadsResults: false, sourcePolicy: .defaultSettings)
    let refresh = Task { await loading.refreshSources() }
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(loading.selectedSourceStatusNote, "插件信息加载中…")
    await refresh.value

    // 目录失败
    ExploreVisibilityURLProtocol.setSources("[]", statusCode: 503)
    let failed = ExploreViewModel(
      apiService: makeService(), configuration: plugin, loadsResults: false, sourcePolicy: .defaultSettings)
    await failed.refreshSources()
    XCTAssertEqual(failed.selectedSourceStatusNote, "插件信息加载失败，可重试")

    // 目录成功但插件已卸载
    ExploreVisibilityURLProtocol.setSources("[]")
    let gone = ExploreViewModel(
      apiService: makeService(), configuration: plugin, loadsResults: false, sourcePolicy: .defaultSettings)
    await gone.refreshSources()
    XCTAssertEqual(gone.selectedSourceStatusNote, "插件已卸载")

    // 内置来源被隐藏
    let settings = ExploreViewModel(
      apiService: makeService(), loadsResults: false, sourcePolicy: .contentSettings)
    settings.saveSourceVisibility(["douban": false])
    let builtin = ExploreViewModel(
      apiService: makeService(), configuration: ExploreConfiguration(source: .douban),
      loadsResults: false, sourcePolicy: .defaultSettings)
    await builtin.refreshSources()
    XCTAssertEqual(builtin.selectedSourceStatusNote, "已隐藏，启用后默认才会生效")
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