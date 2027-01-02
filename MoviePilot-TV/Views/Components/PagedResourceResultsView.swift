import SwiftUI

struct PagedResourceResultsView<Header: View>: View {
  @EnvironmentObject private var apiService: APIService
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject var search: ResourceSearchSession
  var overrideMediaInfo: MediaInfo? = nil
  var onCancel: () -> Void
  /// 加载中也把标题放进滚动区，和有结果时同一个位置（搜索页用，见 `SubtitleResultsBody`）。
  var headerScrollsWithContent = false
  @ViewBuilder var header: () -> Header
  @State private var disabledFilterOptions: [String: Set<String>] = [:]
  @State private var downloadPresented = false

  var body: some View {
    Group {
      if search.isBusy { loadingContent }
      else { resultsContent }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    // 「已被其他条件筛选」按全部已收集资源计算：每次整理结果（筛选、继续搜索、重新应用规则）后重算。
    .task(id: DisabledOptionsKey(filters: search.filterForm, revision: search.projectionRevision)) {
      var disabled: [String: Set<String>] = [:]
      for key in search.filterOptions.keys {
        disabled[key] = await search.disabledOptions(for: key)
      }
      guard !Task.isCancelled else { return }
      disabledFilterOptions = disabled
    }
    .onAppear { search.refreshRuleAvailability() }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { search.deactivate() }
      else { search.refreshRuleAvailability() }
    }
    .onReceive(apiService.navigationResets) { _ in
      search.deactivate()
    }
  }

  private var loadingDetails: some View {
    VStack(spacing: 20) {
      ProgressView(search.progressText)
      if search.isCollecting && search.progress > 0 {
        ProgressView(value: search.progress, total: 100)
          .progressViewStyle(.linear)
          .frame(width: 360)
      }
      Text("已保留 \(search.retainedCount) 条 · 本次新增 \(search.newCount) 条")
        .font(.caption).foregroundColor(.secondary)
      Button(loadingAction.title) { loadingAction.perform() }
        .claimsInitialFocus()
    }
  }

  @ViewBuilder
  private var loadingContent: some View {
    if headerScrollsWithContent {
      ScrollView(.vertical) {
        VStack(spacing: 20) {
          header()
          loadingDetails
            .padding(.top, 40)
            .frame(maxWidth: .infinity)
            .focusSection()
        }
      }
    } else {
      VStack(spacing: 20) {
        header()
        // 焦点区域不含标题，从偏离中线的搜索类型按钮下移也能进入。
        VStack(spacing: 20) {
          Spacer()
          loadingDetails
          Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
      }
    }
  }

  var loadingAction: (title: String, perform: () -> Void) {
    if search.canStopAndView { return ("停止并查看", { search.stop() }) }
    if !search.isCollecting && search.rulePending {
      return ("查看已有结果（本次搜索不应用 TV 过滤）", { search.bypassPendingRules() })
    }
    return ("取消", onCancel)
  }

  private var hasSearchAction: Bool { search.canContinue || search.canRestart }

  private var resultsContent: some View {
    ScrollView(.vertical) {
      VStack(spacing: 24) {
        header()
        if search.retainedCount > 0 || hasSearchAction { controls }
        if search.retainedCount > 0 { filterBar }
        if let notice = search.ruleNotice { Text(notice).font(.caption).foregroundColor(.orange) }
        if let error = search.resultErrorMessage, !search.rows.isEmpty {
          Text(error).font(.caption).foregroundColor(.orange)
        }
        if search.rows.isEmpty {
          EmptyDataView(
            title: search.emptyTitle, systemImage: AppSymbol.search, description: search.emptyDescription,
            providesFocusFallback: !hasSearchAction && search.retainedCount == 0
          )
          .padding(.top, 50)
        } else { resourceGrid }
      }
    }
    .focusSection()
  }

  private var controls: some View {
    HStack(spacing: 24) {
      if !search.hasFailed { TorrentResultCount(count: search.rows.count) }
      if search.canContinue {
        Button(action: continueSearch) { Label(search.continueTitle, systemImage: AppSymbol.search) }
          .disabled(downloadPresented)
          .claimsInitialFocus()
      } else if search.canRestart {
        Button("重新搜索") { search.restart() }.disabled(downloadPresented)
          .claimsInitialFocus()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .focusSection()
  }

  private var filterBar: some View {
    TorrentFilterBar(
      filterOptions: search.filterOptions, filterForm: $search.filterForm,
      sortField: $search.sortField, sortType: $search.sortType,
      disabledOptions: disabledFilterOptions,
      onFilterChange: { search.updateProjection() },
      onReapplyRules: search.canReapplyRules ? { search.reapplyRules() } : nil,
      claimsSortFocus: !hasSearchAction
    )
    .disabled(downloadPresented)
  }

  private var resourceGrid: some View {
    VStack {
      TorrentResultsGrid(items: search.rows, alignment: .top) { row in card(row) }
    }
  }

  private func card(_ row: ResourceSearchRow) -> some View {
    TorrentCard(context: row.context, overrideMediaInfo: row.downloadMedia(override: overrideMediaInfo),
      isCandidate: row.isCandidate,
      onDownloadPresentationChange: { downloadPresented = $0 })
  }

  private func continueSearch() {
    guard !downloadPresented else { return }
    search.continueSearch()
  }
}

private struct DisabledOptionsKey: Equatable {
  let filters: [String: Set<String>]
  let revision: Int
}
