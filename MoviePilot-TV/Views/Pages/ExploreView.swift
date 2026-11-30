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
  @Environment(\.scenePhase) private var scenePhase

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      Group {
        if allowsRequests {
          ExploreRootContent(isSelected: isSelected)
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
  @StateObject private var viewModel: ExploreViewModel
  @State private var subscriptionHandler = SubscriptionHandler()
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  init(isSelected: Bool) {
    self.isSelected = isSelected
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
              description: "前往 设置 → 探索页 → 内容与顺序 开启")
          }
        } else if viewModel.sourceCatalogState == .failed {
          // 来源列表里有未确认的插件默认、又没有可回退来源时，不能让页面一直转圈。
          catalogFailureView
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

      // 目录失败但结果还保留时，给一个原地重试入口。
      if viewModel.sourceCatalogState == .failed {
        Button {
          viewModel.restartEditingSession()
        } label: {
          Text("来源目录加载失败，按下重试")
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

          Button {
            viewModel.saveCurrentConfigurationAsDefault()
          } label: {
            Text("设为默认")
          }
          .disabled(!viewModel.canSaveCurrentConfigurationAsDefault)
          .focused($isSaveDefaultFocused)
        }
        .lineLimit(1)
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

  // MARK: - TheMovieDb 筛选器
  @ViewBuilder
  private var tmdbFilters: some View {
    // 类型
    Picker("类型", selection: $viewModel.selectedType) {
      ForEach(DiscoverMediaType.allCases) { type in
        Text("类型：" + type.rawValue).tag(type)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 0)

    // 排序
    Picker("排序", selection: $viewModel.tmdbSortBy) {
      // Text("排序：全部").tag("popularity.desc")
      ForEach(viewModel.currentSortDict, id: \.key) { item in
        Text("排序：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 1)

    // 风格
    Picker("风格", selection: $viewModel.tmdbGenre) {
      Text("风格：全部").tag("")
      ForEach(viewModel.currentGenreDict, id: \.key) { item in
        Text("风格：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 2)

    // 语言
    Picker("语言", selection: $viewModel.tmdbLanguage) {
      Text("语言：全部").tag("")
      ForEach(ExploreViewModel.tmdbLanguageDict, id: \.key) { item in
        Text("语言：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 3)

    // 评分
    Picker("评分", selection: $viewModel.tmdbVoteAverage) {
      Text("评分：不限").tag(0)
      ForEach(5...10, id: \.self) { rating in
        Text("评分：\(rating)分以上").tag(rating)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 4)

    Picker("评分人数", selection: $viewModel.tmdbVoteCount) {
      ForEach([10, 100, 500, 1_000, 5_000, 10_000], id: \.self) { count in
        Text("评分人数：\(count)人以上").tag(count)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 5)
  }

  // MARK: - 豆瓣筛选器
  @ViewBuilder
  private var doubanFilters: some View {
    // 类型
    Picker("类型", selection: $viewModel.selectedType) {
      ForEach(DiscoverMediaType.allCases) { type in
        Text("类型：" + type.rawValue).tag(type)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 0)

    // 排序
    Picker("排序", selection: $viewModel.doubanSort) {
      ForEach(ExploreViewModel.doubanSortDict, id: \.key) { item in
        Text("排序：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 1)

    // 风格
    Picker("风格", selection: $viewModel.doubanCategory) {
      Text("风格：全部").tag("")
      ForEach(ExploreViewModel.doubanCategoryDict, id: \.key) { item in
        Text("风格：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 2)

    // 地区
    Picker("地区", selection: $viewModel.doubanZone) {
      Text("地区：全部").tag("")
      ForEach(ExploreViewModel.doubanZoneDict, id: \.key) { item in
        Text("地区：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 3)

    // 年代
    Picker("年代", selection: $viewModel.doubanYear) {
      Text("年代：全部").tag("")
      ForEach(ExploreViewModel.doubanYearDict, id: \.key) { item in
        Text("年代：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 4)
  }

  // MARK: - Bangumi 筛选器
  @ViewBuilder
  private var bangumiFilters: some View {
    // 类别
    Picker("类别", selection: $viewModel.bangumiCat) {
      Text("类别：全部").tag("")
      ForEach(ExploreViewModel.bangumiCatDict, id: \.key) { item in
        Text("类别：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 0)

    // 排序
    Picker("排序", selection: $viewModel.bangumiSort) {
      ForEach(ExploreViewModel.bangumiSortDict, id: \.key) { item in
        Text("排序：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 1)

    // 年份
    Picker("年份", selection: $viewModel.bangumiYear) {
      Text("年份：全部").tag("")
      ForEach(ExploreViewModel.bangumiYearDict, id: \.key) { item in
        Text("年份：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 2)
  }

  // MARK: - AniList 筛选器
  @ViewBuilder
  private var anilistFilters: some View {
    Picker("排序", selection: $viewModel.anilistSort) {
      ForEach(ExploreViewModel.anilistSortDict, id: \.key) {
        Text("排序：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 0)

    Picker("形式", selection: $viewModel.anilistFormat) {
      Text("形式：全部").tag("")
      ForEach(ExploreViewModel.anilistFormatDict, id: \.key) {
        Text("形式：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 1)

    Picker("风格", selection: $viewModel.anilistGenre) {
      Text("风格：全部").tag("")
      ForEach(ExploreViewModel.anilistGenreDict, id: \.key) {
        Text("风格：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 2)

    Picker("季度", selection: $viewModel.anilistSeason) {
      Text("季度：全部").tag("")
      ForEach(ExploreViewModel.anilistSeasonDict, id: \.key) {
        Text("季度：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 3)

    Picker("年份", selection: $viewModel.anilistYear) {
      Text("年份：全部").tag(0)
      ForEach(ExploreViewModel.anilistYearDict, id: \.key) {
        Text("年份：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 4)

    Picker("状态", selection: $viewModel.anilistStatus) {
      Text("状态：全部").tag("")
      ForEach(ExploreViewModel.anilistStatusDict, id: \.key) {
        Text("状态：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 5)

    Picker("地区", selection: $viewModel.anilistCountry) {
      Text("地区：全部").tag("")
      ForEach(ExploreViewModel.anilistCountryDict, id: \.key) {
        Text("地区：" + $0.value).tag($0.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 6)
  }

  // MARK: - 插件筛选器
  @ViewBuilder
  private var pluginFilters: some View {
    ForEach(Array(viewModel.pluginFilterControls.enumerated()), id: \.element.id) {
      index, control in
      if control.isVisible(in: viewModel.pluginFilterValues) {
        switch control.kind {
        case .choice:
          Picker(
            control.label,
            selection: pluginBinding(for: control)
          ) {
            let selection = control.selectionValue(from: pluginBindingValue(control.field))
            if !control.options.contains(where: { $0.value == selection }) {
              Text("\(control.label)：默认").tag(selection)
            }
            ForEach(control.options) { option in
              Text("\(control.label)：\(option.title)").tag(option.value)
            }
          }
          .pickerStyle(.menu)
          .focused($focusedPickerIndex, equals: index)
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
      Text(multiSelectSummary(for: control))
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
    // 类型
    Picker("类型", selection: $viewModel.selectedType) {
      ForEach(DiscoverMediaType.allCases) { type in
        Text("类型：" + type.rawValue).tag(type)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 0)

    // 排序
    Picker("排序", selection: $viewModel.popularSortBy) {
      ForEach(viewModel.currentSortDict, id: \.key) { item in
        Text("排序：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 1)

    // 风格
    Picker("风格", selection: $viewModel.popularGenre) {
      Text("风格：全部").tag("")
      ForEach(viewModel.currentGenreDict, id: \.key) { item in
        Text("风格：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 2)

    // 评分
    Picker("评分", selection: $viewModel.popularMinRating) {
      Text("评分：不限").tag(0)
      ForEach(5...10, id: \.self) { rating in
        Text("评分：\(rating)分以上").tag(rating)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 3)
  }

  // MARK: - Share 筛选器
  @ViewBuilder
  private var shareFilters: some View {
    // 排序
    Picker("排序", selection: $viewModel.shareSortBy) {
      ForEach(viewModel.currentSortDict, id: \.key) { item in
        Text("排序：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 0)

    // 风格
    Picker("风格", selection: $viewModel.shareGenre) {
      Text("风格：全部").tag("")
      ForEach(viewModel.currentGenreDict, id: \.key) { item in
        Text("风格：" + item.value).tag(item.key)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 1)

    // 评分
    Picker("评分", selection: $viewModel.shareMinRating) {
      Text("评分：不限").tag(0)
      ForEach(5...10, id: \.self) { rating in
        Text("评分：\(rating)分以上").tag(rating)
      }
    }
    .pickerStyle(.menu)
    .focused($focusedPickerIndex, equals: 2)
  }
}
