import Combine
import SwiftUI

/// 探索页刷新键：Tab 选中状态或编辑会话编号变化时重新拉来源。
private struct ExploreLoadKey: Equatable {
  let isSelected: Bool
  let session: Int
}

struct ExploreView: View {
  let isSelected: Bool
  @ObservedObject var navigationCoordinator: ImageNavigationCoordinator
  var allowsRequests = true
  var onReturnToRoot: (UUID) -> Void = { _ in }
  /// 空页面「打开设置」：跳到设置里的「数据源与顺序」。
  var onOpenSettings: () -> Void = {}
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      Group {
        if allowsRequests {
          ExploreRootContent(isSelected: isSelected, onOpenSettings: onOpenSettings)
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

private struct ExploreRootContent: View {
  let isSelected: Bool
  let onOpenSettings: () -> Void
  @StateObject private var viewModel: ExploreViewModel
  @State private var subscriptionHandler = SubscriptionHandler()
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  init(isSelected: Bool, onOpenSettings: @escaping () -> Void) {
    self.isSelected = isSelected
    self.onOpenSettings = onOpenSettings
    _viewModel = StateObject(wrappedValue: ExploreViewModel.makeBrowseViewModel())
  }

  var body: some View {
      Group {
        if let paginator = viewModel.paginator {
          // 主内容区：媒体网格
          MediaGridView(
            imageLifecycle: navigationCoordinator.rootLifecycle,
            listIdentity: paginator.listIdentity,
            items: paginator.items,
            isLoading: paginator.isFirstLoading,
            isLoadingMore: paginator.isLoadingMore,
            onLoadMore: { itemId in
              Task { await paginator.loadMore(itemId) }
            },
            header: { headerView },
            contextMenu: { item in
              MediaContextMenuItems(
                item: item,
                subscriptionHandler: subscriptionHandler
              )
            },
            onShareTapped: { share in
              guard APIService.shared.canAccess(.subscribe) else { return }
              subscriptionHandler.forkSheetRequest = share
            }
          )
        } else if viewModel.availableSources.isEmpty {
          switch viewModel.sourceCatalogState {
          case .idle, .loading:
            FirstLoadIndicator(minHeight: nil, maxHeight: .infinity)
          case .failed:
            catalogFailureView
          case .loaded:
            EmptyDataView(
              title: "没有已启用的探索数据源",
              systemImage: AppSymbol.tabExplore,
              description: "在 设置 → 探索页 → 数据源与顺序 里开启",
              actionTitle: "打开设置",
              action: onOpenSettings)
          }
        } else if viewModel.sourceCatalogState == .failed {
          // 目录失败、当前插件无法确认：不能一直转圈，也要保留选择器，内置来源仍可直接切回。
          VStack(alignment: .leading, spacing: 20) {
            sourcePicker
            catalogFailureView
              .frame(maxHeight: .infinity)
          }
        } else {
          // 目录确认前也露出数据源选择器：用户可以先切到内置来源，插件确认后再取数。
          VStack(alignment: .leading, spacing: 20) {
            sourcePicker
            FirstLoadIndicator(minHeight: nil, maxHeight: .infinity)
          }
        }
      }
    .onReceive(NotificationCenter.default.publisher(for: .imageNavigationPresentationWillReset, object: APIService.shared)) { _ in
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler()
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
    .mediaDetailPreparingOverlay(isPreparing: navigationCoordinator.isPreparingMediaDetail)
    .onAppear { viewModel.reloadLocalConfig() }
    .task(id: ExploreLoadKey(isSelected: isSelected, session: viewModel.editingSessionID)) {
      guard isSelected else { return }
      // 刷新来源：目录成功时消费插件默认，失败时仍应用不依赖插件描述的内置默认。
      await viewModel.refreshSources()
    }
  }

  /// 来源目录失败：整个页面统一走可重试的空状态，重试换会话编号交给页面任务重新请求。
  private var catalogFailureView: some View {
    EmptyDataView(
      title: "来源列表加载失败",
      systemImage: AppSymbol.tabExplore,
      description: "检查网络或 MoviePilot 服务后重试",
      actionTitle: "重试",
      action: { viewModel.restartEditingSession() })
  }

  private var sourcePicker: some View {
    // 手动切换经 selectSource 重置筛选；程序化恢复/解析默认不走 onChange，避免重置已恢复的配置。
    SourcePickerView(
      selectedSource: Binding(
        get: { viewModel.selectedSource },
        set: { viewModel.selectSource($0) }
      ),
      sources: viewModel.availableSources
    )
  }

  private var headerView: some View {
    VStack(alignment: .leading, spacing: 20) {
      sourcePicker

      // 第二行：筛选器（根据数据源动态显示）
      FilterPickersView(viewModel: viewModel)
        .onChange(of: viewModel.selectedType) { _, _ in
          viewModel.onTypeChanged()
        }

      // 目录失败但结果还保留时，给一个原地重试入口：说明写在旁边，按钮只写动作。
      if viewModel.sourceCatalogState == .failed {
        HStack(spacing: 24) {
          Text("来源列表没有加载出来")
            .foregroundStyle(.secondary)
          Button {
            viewModel.restartEditingSession()
          } label: {
            Label("重试", systemImage: AppSymbol.retry)
          }
          .buttonBorderShape(.capsule)
        }
      }
    }
    // 筛选行光晕会进入下方海报，页头画在网格上面。
    .zIndex(1)
  }

}

// MARK: - 数据源选择器
struct SourcePickerView: View {
  @Binding var selectedSource: DiscoverSource
  let sources: [DiscoverSource]

  var body: some View {
    Picker("数据源", selection: $selectedSource) {
      ForEach(sources) { source in
        Text(source.title).tag(source)
      }
    }
    .pickerStyle(.segmented)
  }
}

// MARK: - 筛选器视图
struct FilterPickersView: View {
  @ObservedObject var viewModel: ExploreViewModel

  // 记录上次聚焦的 Picker 索引（每个数据源独立）
  @State private var tmdbFocusedIndex: Int = 0
  @State private var doubanFocusedIndex: Int = 0
  @State private var bangumiFocusedIndex: Int = 0
  @State private var anilistFocusedIndex: Int = 0
  @State private var popularFocusedIndex: Int = 0
  @State private var shareFocusedIndex: Int = 0

  // Focus redirectors
  @FocusState private var focusedPickerIndex: Int?
  @FocusState private var isTopRedirectorFocused: Bool
  @FocusState private var isBottomRedirectorFocused: Bool
  @FocusState private var isSaveDefaultFocused: Bool

  private var hasFocusableFilters: Bool {
    if case .custom = viewModel.selectedSource {
      return !viewModel.pluginFilterControls.isEmpty
    }
    return true
  }

  private var currentFocusIndex: Int {
    switch viewModel.selectedSource {
    case .themoviedb: tmdbFocusedIndex
    case .douban: doubanFocusedIndex
    case .bangumi: bangumiFocusedIndex
    case .anilist: anilistFocusedIndex
    case .popular: popularFocusedIndex
    case .subscriptionShare: shareFocusedIndex
    case .custom: 0
    }
  }

  private func setCurrentFocusIndex(_ index: Int) {
    switch viewModel.selectedSource {
    case .themoviedb: tmdbFocusedIndex = index
    case .douban: doubanFocusedIndex = index
    case .bangumi: bangumiFocusedIndex = index
    case .anilist: anilistFocusedIndex = index
    case .popular: popularFocusedIndex = index
    case .subscriptionShare: shareFocusedIndex = index
    case .custom: break
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // 顶部焦点重定向器 - 捕获来自上方数据源选择器的焦点
      Color.clear
        .frame(height: 1)
        .focusable(hasFocusableFilters && focusedPickerIndex == nil && !isSaveDefaultFocused)
        .focused($isTopRedirectorFocused)
        .onChange(of: isTopRedirectorFocused) { _, isFocused in
          if isFocused {
            focusedPickerIndex = currentFocusIndex
            isTopRedirectorFocused = false
          }
        }

      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 20) {
          switch viewModel.selectedSource {
          case .themoviedb:
            tmdbFilters
              .foregroundColor(.primary)
          case .douban:
            doubanFilters
              .foregroundColor(.primary)
          case .bangumi:
            bangumiFilters
              .foregroundColor(.primary)
          case .anilist:
            anilistFilters
              .foregroundColor(.primary)
          case .popular:
            popularFilters
              .foregroundColor(.primary)
          case .subscriptionShare:
            shareFilters
              .foregroundColor(.primary)
          case .custom:
            pluginFilters
              .foregroundColor(.primary)
          }

          // 保存后按钮变成「已是默认」但仍可聚焦，焦点不会因为按钮禁用而跳走。
          Button {
            viewModel.saveCurrentConfigurationAsDefault()
          } label: {
            if viewModel.isCurrentConfigurationDefault {
              Label("已是默认", systemImage: AppSymbol.isDefault)
            } else {
              Label("设为默认", systemImage: AppSymbol.setDefault)
            }
          }
          .disabled(!viewModel.canSaveCurrentConfigurationAsDefault)
          .focused($isSaveDefaultFocused)
        }
        .lineLimit(1)
        // 和推荐页货架行头的胶囊按钮一致。
        .buttonBorderShape(.capsule)
      }
      .scrollClipDisabled()

      // 底部焦点重定向器 - 捕获来自下方媒体网格的焦点
      Color.clear
        .frame(height: 1)
        .focusable(hasFocusableFilters && focusedPickerIndex == nil && !isSaveDefaultFocused)
        .focused($isBottomRedirectorFocused)
        .onChange(of: isBottomRedirectorFocused) { _, isFocused in
          if isFocused {
            focusedPickerIndex = currentFocusIndex
            isBottomRedirectorFocused = false
          }
        }
    }
    .onChange(of: focusedPickerIndex) { _, newIndex in
      if let newIndex {
        setCurrentFocusIndex(newIndex)
      }
    }
    // 焦点光晕超出按钮，盖住上方数据源选择器。层级只抬这一行，不改按钮和焦点条的位置。
    .zIndex(1)
  }

  // MARK: - 下拉菜单

  /// 筛选下拉：按钮显示「名称：当前值」并带上下箭头，和其他下拉菜单同一个标记。
  private func filterMenu<Value: Hashable>(
    _ title: String, selection: Binding<Value>, options: [PickerOption<Value>], index: Int
  ) -> some View {
    ShelfMenuPicker(title: title, selection: selection, options: options) { "\(title)：\($0)" }
      .focused($focusedPickerIndex, equals: index)
  }

  /// 字典转菜单选项；传 `all` 时在最前面加一项「全部/不限」。
  private func options<Value: Hashable>(
    _ dict: [(key: Value, value: String)], all: (title: String, value: Value)? = nil
  ) -> [PickerOption<Value>] {
    (all.map { [PickerOption(title: $0.title, value: $0.value)] } ?? [])
      + dict.map { PickerOption(title: $0.value, value: $0.key) }
  }

  private var typeOptions: [PickerOption<DiscoverMediaType>] {
    DiscoverMediaType.allCases.map { PickerOption(title: $0.rawValue, value: $0) }
  }

  private var ratingOptions: [PickerOption<Int>] {
    [PickerOption(title: "不限", value: 0)]
      + (5...10).map { PickerOption(title: "\($0)分以上", value: $0) }
  }

  // MARK: - TheMovieDb 筛选器
  @ViewBuilder
  private var tmdbFilters: some View {
    filterMenu("类型", selection: $viewModel.selectedType, options: typeOptions, index: 0)
    filterMenu(
      "排序", selection: $viewModel.tmdbSortBy, options: options(viewModel.currentSortDict), index: 1)
    filterMenu(
      "风格", selection: $viewModel.tmdbGenre,
      options: options(viewModel.currentGenreDict, all: ("全部", "")), index: 2)
    filterMenu(
      "语言", selection: $viewModel.tmdbLanguage,
      options: options(ExploreViewModel.tmdbLanguageDict, all: ("全部", "")), index: 3)
    filterMenu("评分", selection: $viewModel.tmdbVoteAverage, options: ratingOptions, index: 4)
    filterMenu(
      "评分人数", selection: $viewModel.tmdbVoteCount,
      options: [10, 100, 500, 1_000, 5_000, 10_000].map { PickerOption(title: "\($0)人以上", value: $0) },
      index: 5)
  }

  // MARK: - 豆瓣筛选器
  @ViewBuilder
  private var doubanFilters: some View {
    filterMenu("类型", selection: $viewModel.selectedType, options: typeOptions, index: 0)
    filterMenu(
      "排序", selection: $viewModel.doubanSort, options: options(ExploreViewModel.doubanSortDict), index: 1)
    filterMenu(
      "风格", selection: $viewModel.doubanCategory,
      options: options(ExploreViewModel.doubanCategoryDict, all: ("全部", "")), index: 2)
    filterMenu(
      "地区", selection: $viewModel.doubanZone,
      options: options(ExploreViewModel.doubanZoneDict, all: ("全部", "")), index: 3)
    filterMenu(
      "年代", selection: $viewModel.doubanYear,
      options: options(ExploreViewModel.doubanYearDict, all: ("全部", "")), index: 4)
  }

  // MARK: - Bangumi 筛选器
  @ViewBuilder
  private var bangumiFilters: some View {
    filterMenu(
      "类别", selection: $viewModel.bangumiCat,
      options: options(ExploreViewModel.bangumiCatDict, all: ("全部", "")), index: 0)
    filterMenu(
      "排序", selection: $viewModel.bangumiSort, options: options(ExploreViewModel.bangumiSortDict), index: 1)
    filterMenu(
      "年份", selection: $viewModel.bangumiYear,
      options: options(ExploreViewModel.bangumiYearDict, all: ("全部", "")), index: 2)
  }

  // MARK: - AniList 筛选器
  @ViewBuilder
  private var anilistFilters: some View {
    filterMenu(
      "排序", selection: $viewModel.anilistSort, options: options(ExploreViewModel.anilistSortDict), index: 0)
    filterMenu(
      "形式", selection: $viewModel.anilistFormat,
      options: options(ExploreViewModel.anilistFormatDict, all: ("全部", "")), index: 1)
    filterMenu(
      "风格", selection: $viewModel.anilistGenre,
      options: options(ExploreViewModel.anilistGenreDict, all: ("全部", "")), index: 2)
    filterMenu(
      "季度", selection: $viewModel.anilistSeason,
      options: options(ExploreViewModel.anilistSeasonDict, all: ("全部", "")), index: 3)
    filterMenu(
      "年份", selection: $viewModel.anilistYear,
      options: options(ExploreViewModel.anilistYearDict, all: ("全部", 0)), index: 4)
    filterMenu(
      "状态", selection: $viewModel.anilistStatus,
      options: options(ExploreViewModel.anilistStatusDict, all: ("全部", "")), index: 5)
    filterMenu(
      "地区", selection: $viewModel.anilistCountry,
      options: options(ExploreViewModel.anilistCountryDict, all: ("全部", "")), index: 6)
  }

  // MARK: - 插件筛选器
  @ViewBuilder
  private var pluginFilters: some View {
    ForEach(Array(viewModel.pluginFilterControls.enumerated()), id: \.element.id) {
      index, control in
      if control.isVisible(in: viewModel.pluginFilterValues) {
        switch control.kind {
        case .choice:
          filterMenu(
            control.label, selection: pluginBinding(for: control),
            options: pluginChoiceOptions(for: control), index: index)
        case .multiChoice:
          multiSelectButton(for: control, index: index)
        case .text:
          TextField(control.label, text: pluginTextBinding(for: control.field))
            .frame(width: 260)
            .focused($focusedPickerIndex, equals: index)
        case .number:
          TextField(control.label, text: pluginNumberBinding(for: control.field))
            .frame(width: 180)
            .focused($focusedPickerIndex, equals: index)
        case .toggle:
          Toggle(control.label, isOn: pluginToggleBinding(for: control.field))
            .fixedSize()
            .focused($focusedPickerIndex, equals: index)
        }
      }
    }
  }

  /// 插件单选选项；当前值不在选项里时补一项「默认」，按钮仍能显示当前状态。
  private func pluginChoiceOptions(for control: PluginFilterControl) -> [PickerOption<JSONValue>] {
    let options = control.options.map { PickerOption(title: $0.title, value: $0.value) }
    let selection = control.selectionValue(from: pluginBindingValue(control.field))
    guard !control.options.contains(where: { $0.value == selection }) else { return options }
    return [PickerOption(title: "默认", value: selection)] + options
  }

  /// 插件多选筛选：系统菜单，菜单关闭时才提交一次，避免每勾一项都重新请求。
  @ViewBuilder
  private func multiSelectButton(for control: PluginFilterControl, index: Int) -> some View {
    DeferredMultiSelectionMenu(
      options: control.options,
      id: \.value,
      selected: Set(pluginBindingValue(control.field).arrayValue ?? []),
      label: { $0.title },
      emptySelectionTitle: "全部",
      onCommit: { selection in
        // 按选项顺序写回；不在选项里的旧值一并去掉。
        let selected = control.options
          .filter { selection.contains($0.value) }
          .map(\.value)
        viewModel.setPluginFilter(control.field, value: .array(selected))
      }
    ) {
      MenuButtonLabel(text: multiSelectSummary(for: control))
    }
    .focused($focusedPickerIndex, equals: index)
  }

  private func multiSelectSummary(for control: PluginFilterControl) -> String {
    let selected = pluginBindingValue(control.field).arrayValue ?? []
    guard !selected.isEmpty else { return "\(control.label)：全部" }
    let titles = control.options
      .filter { selected.contains($0.value) }
      .map(\.title)
    if !titles.isEmpty {
      return "\(control.label)：" + titles.joined(separator: "/")
    }
    return "\(control.label)：已选 \(selected.count) 项"
  }

  private func pluginToggleBinding(for field: String) -> Binding<Bool> {
    Binding(
      get: {
        if case .bool(let value) = pluginBindingValue(field) {
          return value
        }
        return false
      },
      set: { viewModel.setPluginFilter(field, value: .bool($0)) }
    )
  }

  private func pluginBindingValue(_ field: String) -> JSONValue {
    viewModel.pluginFilterValues[field] ?? .null
  }

  private func pluginBinding(for control: PluginFilterControl) -> Binding<JSONValue> {
    Binding(
      get: { control.selectionValue(from: pluginBindingValue(control.field)) },
      set: { viewModel.setPluginFilter(control.field, value: control.storedValue(for: $0)) }
    )
  }

  private func pluginTextBinding(for field: String) -> Binding<String> {
    Binding(
      get: { pluginBindingValue(field).queryString ?? "" },
      set: { viewModel.setPluginFilter(field, value: $0.isEmpty ? .null : .string($0)) }
    )
  }

  private func pluginNumberBinding(for field: String) -> Binding<String> {
    Binding(
      get: { pluginBindingValue(field).queryString ?? "" },
      set: {
        viewModel.setPluginFilter(
          field,
          value: $0.isEmpty ? .null : Int($0).map(JSONValue.int) ?? .string($0)
        )
      }
    )
  }

  // MARK: - Popular 筛选器
  @ViewBuilder
  private var popularFilters: some View {
    filterMenu("类型", selection: $viewModel.selectedType, options: typeOptions, index: 0)
    filterMenu(
      "排序", selection: $viewModel.popularSortBy, options: options(viewModel.currentSortDict), index: 1)
    filterMenu(
      "风格", selection: $viewModel.popularGenre,
      options: options(viewModel.currentGenreDict, all: ("全部", "")), index: 2)
    filterMenu("评分", selection: $viewModel.popularMinRating, options: ratingOptions, index: 3)
  }

  // MARK: - Share 筛选器
  @ViewBuilder
  private var shareFilters: some View {
    filterMenu(
      "排序", selection: $viewModel.shareSortBy, options: options(viewModel.currentSortDict), index: 0)
    filterMenu(
      "风格", selection: $viewModel.shareGenre,
      options: options(viewModel.currentGenreDict, all: ("全部", "")), index: 1)
    filterMenu("评分", selection: $viewModel.shareMinRating, options: ratingOptions, index: 2)
  }
}
