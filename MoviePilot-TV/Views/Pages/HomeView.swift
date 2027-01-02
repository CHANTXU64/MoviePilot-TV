import Combine
import Kingfisher
import SwiftUI

@MainActor
struct HomeView: View {
  private let isSelected: Bool
  @StateObject private var viewModel: HomeViewModel
  @StateObject private var libraryList: MediaLibraryListModel
  @StateObject private var libraryRows: MediaLibraryRowsModel
  /// 每次按「重试」加一，库列表的页面任务据此重新读取，上一次没读完的由系统取消。
  @State private var libraryListRetries = 0
  @ObservedObject private var apiService: APIService
  @Environment(\.scenePhase) private var scenePhase

  /// 焦点在哪一行。本页 body 不读它，焦点移动时不会让整页重新求值。
  @FocusState private var focusedRow: HomeRow?
  @State private var rowScroll = FocusRowScroll()

  // 导航状态
  @StateObject private var navigationCoordinator: ImageNavigationCoordinator
  #if TESTING
    var pollingChangedForTesting: ((HomeViewModel, Bool) -> Void)?
    var librariesLoadedForTesting: ((ImageNavigationCoordinator, MediaLibraryListModel) -> Void)?
  #endif

  init(apiService: APIService, isSelected: Bool = true) {
    self.apiService = apiService
    _navigationCoordinator = StateObject(wrappedValue: ImageNavigationCoordinator(apiService: apiService))
    self.isSelected = isSelected
    _viewModel = StateObject(wrappedValue: HomeViewModel(apiService: apiService))
    _libraryList = StateObject(wrappedValue: MediaLibraryListModel(apiService: apiService))
    _libraryRows = StateObject(wrappedValue: MediaLibraryRowsModel(apiService: apiService))
  }

  var body: some View {
    NavigationStack(path: $navigationCoordinator.path) {
      ScrollViewReader { proxy in
        ScrollView {
          HomeScrollRows {
            if viewModel.showsLoadingPlaceholder {
              // 整页加载的转圈由 ScrollView 外层的 pageLoadingOverlay 居中显示。
              EmptyView()
            } else if !showsContinueWatchingRow && !showsLatestMediaRow && !showsLibraries {
              // 全页失败或空态不放进行容器：重试成功或轮询拿到第一行时直接挂载行容器，
              // 不走延迟淡入（避免整屏先闪空、焦点落到透明行），也不让「暂无内容」下移淡出。
              if viewModel.catalogFailureReason != nil || viewModel.latestLoadFailed || viewModel.continueWatchingLoadFailed {
                VStack(spacing: 12) {
                  Text(viewModel.catalogFailureReason ?? "加载失败，请重试")
                    .font(.headline)
                    .foregroundColor(.secondary)
                  Button("重试", action: retry)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
                // 整块撑满宽度当作焦点区域：上下按时不管从哪一列过来，都能进到唯一的「重试」。
                .focusSection()
              } else {
                Text(viewModel.noSelectedMediaServersAvailable
                  ? "没有可用的已选服务器，请到「设置 → 媒体库 → 媒体服务器」重新选择" : "暂无内容")
                  .font(.headline)
                  .foregroundColor(.secondary)
                  .frame(maxWidth: .infinity, minHeight: 200)
              }
            } else {
              // 行容器：至少已有一行时才挂载；两行在同一个子树里，后到的行插入和下方让位才会同时走动画。
              // 加载中、全页失败和空态时不挂载这里，首次出内容和重试成功都不会空等延迟淡入。
              VStack(alignment: .leading, spacing: 30) {
                // 读取失败的提示放在出问题的那一行里（见 `MediaSectionView` 的 `failure`），不在页顶汇总。
                // 第1节：继续观看。这一行没有条目时不把标签栏下来的焦点重定向到卡片，交给下面的行（条件见各行的 isFirstRow）；
                // 行里有失败提示时，它的「重试」在最上面，往下按会先落到它。
                if showsContinueWatchingRow {
                  MediaSectionView(
                    content: .continueWatching,
                    title: "继续观看",
                    items: viewModel.continueWatching,
                    servers: viewModel.continueWatchingServers,
                    selectedServer: $viewModel.selectedContinueWatchingServer,
                    failure: viewModel.continueWatchingSelectedFailure,
                    onRetry: retry,
                    isFirstRow: !viewModel.continueWatching.isEmpty,
                    isPageActive: isPageActive,
                    loadsPageImages: true,
                    viewModel: viewModel
                  )
                  .homeRow(.continueWatching, focusedRow: $focusedRow, scroll: rowScroll, centered: false)
                  .rowInsertion()
                }

                // 第2节：最近添加
                if showsLatestMediaRow {
                  MediaSectionView(
                    content: .latest,
                    title: "最近添加",
                    items: viewModel.latestMedia,
                    servers: viewModel.latestMediaServers,
                    selectedServer: $viewModel.selectedLatestMediaServer,
                    failure: viewModel.latestSelectedFailure,
                    onRetry: retry,
                    isFirstRow: viewModel.continueWatching.isEmpty && !viewModel.latestMedia.isEmpty,
                    isPageActive: isPageActive,
                    loadsPageImages: true,
                    viewModel: viewModel
                  )
                  .homeRow(.latest, focusedRow: $focusedRow, scroll: rowScroll, centered: showsContinueWatchingRow)
                  .rowInsertion()
                }
              }
              // 「继续观看」晚到时会插到「最近添加」上面：只按「哪几行在」带动画。
              .rowInsertionAnimation(rowInsertionKey)

              if !viewModel.mediaLibraryServers.isEmpty {
                let rows = libraryList.visibleLibraries.filter { !libraryRows.isHidden($0) }
                MediaLibraryCardsSection(
                  list: libraryList, rowScroll: rowScroll,
                  isPageActive: isPageActive,
                  focusedRow: $focusedRow,
                  onOpen: openLibrary,
                  onRetry: { libraryListRetries += 1 })
                HomeLibraryShelves(libraries: rows, focusedRow: $focusedRow) { library, nearby in
                  libraryRow(library, nearby: nearby)
                    .homeRow(.library(library.id), focusedRow: $focusedRow, scroll: rowScroll)
                }
              }
            }
          }
          .background(rowScroll.trackedContentMarker)
        }
        .homeScrollTarget(.current, scroll: rowScroll)
        .onScrollPhaseChange { _, phase in
          if isPageActive { rowScroll.phaseChanged(phase) }
        }
        .background {
          HomeRowScroller(
            focusedRow: $focusedRow, proxy: proxy, mode: .current,
            firstRow: firstRow,
            libraries: viewModel.mediaLibraryServers.isEmpty ? [] : libraryList.visibleLibraries,
            libraryRows: libraryRows, isPageActive: isPageActive, rowScroll: rowScroll)
        }
      }
      .pageLoadingOverlay(viewModel.showsLoadingPlaceholder)
      .task(id: isSelected ? viewModel.mediaRowScope : nil) {
        // 成为当前 Tab 或跨越播放版本门槛时加载：首屏完整加载，再次进入重刷一次（「继续观看」不跟轮询，见 `loadData`）。
        // 切走时任务取消，轮询不再在后台空转。
        guard isSelected else { return }
        libraryRows.setNeedsReload()
        await viewModel.loadData()

        guard !Task.isCancelled, viewModel.canReadMediaRows, viewModel.mediaRowScope.canReadLatest,
          viewModel.mediaRowScope.mediaServerSelection != .disabled else { return }
        #if TESTING
          pollingChangedForTesting?(viewModel, true)
          defer { pollingChangedForTesting?(viewModel, false) }
        #endif
        // 定期刷新数据（类似 Status 页面的下载器/整理信息）。「继续观看」不跟着轮询：
        // 后端会为每条续播条目向媒体服务器探测封面，持续轮询会把这份开销压到媒体服务器上。
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
          guard !Task.isCancelled else { break }
          await SessionOperation.$isBackground.withValue(true) {
            await viewModel.refreshData(includeContinueWatching: false)
          }
        }
      }
      // 停止上报和进度写回发完后才重读「继续观看」：播放器刚关时进度还没写回媒体服务器，
      // 那时读会拿到旧进度，而这一行不跟轮询，旧值会一直留着。焦点恢复仍走 `playbackEndedGeneration`。
      // 从后台回到前台时协调器也发这个信号（期间可能在媒体服务器自己的 App 里看过）。
      .onReceive(apiService.sessionScope.playbackCoordinator.watchStateUpdates) { change in
        guard isSelected else { return }
        libraryRows.setNeedsReload()
        Task {
          if change.isManualMark { await viewModel.refreshData() }
          else { await viewModel.refreshContinueWatching() }
        }
      }
      // 导航目的地
      .navigationDestination(for: ImageNavigationEntry.self) { entry in
        ImageNavigationDestination(entry: entry)
      }
    }
    .task(id: libraryListLoad) {
      // 返回栈顶时重新读取，仍由分库缓存决定是否请求服务器。库统计独立于上面两行。
      guard let load = libraryListLoad, !load.servers.isEmpty else { return }
      await libraryList.load(load.servers)
      #if TESTING
        librariesLoadedForTesting?(navigationCoordinator, libraryList)
      #endif
    }
    .environment(\.pageImageLifecycle, navigationCoordinator.rootLifecycle)
    .environmentObject(navigationCoordinator)
    // 推到上面的媒体库浏览页沿用首页卡片的按下、跳转和补图。
    .environmentObject(viewModel)
    .onAppear {
      updateStackForeground()
    }
    .onChange(of: isSelected) { _, _ in
      updateStackForeground()
    }
    .onChange(of: scenePhase) { _, _ in
      updateStackForeground()
    }
  }

  // MARK: - 行的存在性

  private var showsLibraries: Bool {
    !viewModel.mediaLibraryServers.isEmpty &&
      (libraryList.isLoading || !libraryList.failures.isEmpty || !libraryList.visibleLibraries.isEmpty)
  }

  private var firstRow: HomeRow {
    if showsContinueWatchingRow { return .continueWatching }
    if showsLatestMediaRow { return .latest }
    return libraryList.visibleLibraries.first.map { .libraryCard($0.id) } ?? .libraryFailures
  }

  /// 两行是否存在。行自己的 `if` 和插入动画的键共用这一份判断。
  private var showsContinueWatchingRow: Bool { !viewModel.continueWatching.isEmpty || !viewModel.continueWatchingServers.isEmpty }
  private var showsLatestMediaRow: Bool { !viewModel.latestMediaServers.isEmpty }

  /// 首页当前可见（选中的标签页、App 在前台、没有推到详情页）：「继续观看」的聚焦预热只在这时启动。
  private var isPageActive: Bool {
    isSelected && scenePhase == .active && navigationCoordinator.path.isEmpty
  }

  /// 插入动画的键：只收「哪几行在」，行内条目变化、10 秒轮询刷新都不改变它。
  private var rowInsertionKey: RowInsertionKey {
    var key = RowInsertionKey()
    key.insert("continueWatching", if: showsContinueWatchingRow)
    key.insert("latest", if: showsLatestMediaRow)
    return key
  }

  // MARK: - 媒体库

  /// 行进入显示范围时复用预读结果，再按需补齐播放信息。
  private func libraryRow(_ library: MediaLibrary, nearby: Bool) -> some View {
    let row = libraryRows.row(for: library)
    let server = viewModel.recognitionServer(for: library)
    return MediaSectionView(
      content: .library(library),
      title: library.latestTitle,
      items: row.shownItems,
      servers: [library.server.name],
      selectedServer: .constant(library.server.name),
      failure: row.failure,
      onRetry: { libraryRows.retry(library) },
      isPageActive: isPageActive,
      loadsPageImages: nearby,
      serverLabel: libraryList.hasMultipleServers ? library.server.name : nil,
      isLoading: !row.isLoaded,
      moreItem: row.nextItem,
      moreDetail: library.info.itemCount.map { "共 \(library.countText($0))" },
      onMore: row.showsMore ? { openLibrary(library) } : nil,
      viewModel: viewModel
    )
    .task(id: nearby && isPageActive ? LibraryRowLoad(library: library, generation: libraryRows.generation, server: server) : nil) {
      guard nearby, isPageActive else { return }
      await libraryRows.load(library)
      guard let server else { return }
      await viewModel.loadLibraryLinks(for: libraryRows.row(for: library).shownItems, on: server, library: library)
    }
  }

  private struct LibraryRowLoad: Equatable {
    let library: MediaLibrary
    let generation: Int
    /// 刚打开时可能还没连上 Emby，连上后才能提前读卡片的编号。
    let server: PlaybackServer?
  }

  private func openLibrary(_ library: MediaLibrary) {
    navigationCoordinator.push(MediaLibraryBrowseRequest(library: library))
  }

  private struct LibraryListLoad: Equatable {
    let servers: [MediaLibraryServer]
    let retries: Int
    let editingSessionID: Int
  }

  private var libraryListLoad: LibraryListLoad? {
    isSelected && navigationCoordinator.path.isEmpty ? LibraryListLoad(
      servers: viewModel.mediaLibraryServers, retries: libraryListRetries, editingSessionID: libraryList.editingSessionID) : nil
  }

  // MARK: - 动作

  /// 手动重试：两行一起重读（与进入页面相同）。
  private func retry() {
    Task {
      if !PlaybackPreferences.moviePilotOnly { await apiService.adminSessionProxy?.prepare(retry: true) }
      await viewModel.refreshData()
    }
  }

  private func updateStackForeground() {
    navigationCoordinator.setStackPresentation(isSelected: isSelected, scenePhase: scenePhase)
  }
}

/// 媒体库页横向行里，聚焦的卡被刷掉时焦点交给谁。
enum HomeRowFocus {
  /// `followsEpisodes`（「继续观看」同一台服务器的刷新）时，被刷掉的卡换成了同一部剧的另一集
  /// （看完一集，换成下一集）就交给新的那集，在用户看来还是同一张卡；整张卡没了时找相邻卡，
  /// 被下一集接替的旧位置也算还有卡。配对和排序用同一个 `episodeReplacements`，交给的就是占了那个位置的那集。
  /// 其余情况按 `neighbor(of:from:in:)` 交给相邻卡。
  static func target(
    of removed: String?, from old: [MediaServerPlayItem], in new: [MediaServerPlayItem],
    followsEpisodes: Bool
  ) -> String? {
    let oldIDs = old.map(\.id)
    let newIDs = new.map(\.id)
    guard followsEpisodes, let removed, !newIDs.contains(removed),
      let index = oldIDs.firstIndex(of: removed)
    else {
      return neighbor(of: removed, from: oldIDs, in: newIDs)
    }
    let oldIDSet = Set(oldIDs)
    let newIDSet = Set(newIDs)
    // 排序把接替的集放在旧卡原位、其余新条目接在末尾，所以新列表顺序里的配对与排序时一致。
    let replacements = MediaServerPlayItem.episodeReplacements(
      gone: old.filter { !newIDSet.contains($0.id) },
      arrivals: new.filter { !oldIDSet.contains($0.id) })
    if let replacement = replacements[removed] { return replacement.id }
    // 旧列表的每个位置现在由谁占着：原卡还在就是原卡，被下一集接替的就是那集。
    let slots = oldIDs.map { newIDSet.contains($0) ? $0 : replacements[$0]?.id }
    return nearest(to: index, in: slots)
  }

  /// `removed` 不在新列表里时，按旧列表找它后面第一张还在的卡，后面没有就找前面最近的一张。
  /// `removed` 为 nil 或还在新列表里时返回 nil（不用换）。
  static func neighbor(of removed: String?, from oldIDs: [String], in newIDs: [String]) -> String? {
    guard let removed, !newIDs.contains(removed), let index = oldIDs.firstIndex(of: removed) else {
      return nil
    }
    let remaining = Set(newIDs)
    return nearest(to: index, in: oldIDs.map { remaining.contains($0) ? $0 : nil })
  }

  /// 旧列表各位置现在的卡（nil 为空位）：取 `index` 后面第一张，后面没有就取前面最近的一张。
  private static func nearest(to index: Int, in slots: [String?]) -> String? {
    slots[(index + 1)...].lazy.compactMap { $0 }.first
      ?? slots[..<index].reversed().lazy.compactMap { $0 }.first
  }
}

// MARK: - 换行滚动

/// 整页用实际行高布局。连续按上下时，焦点可以比屏幕多走几行。
struct HomeScrollRows<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 30) { content }
  }
}

/// 预读到的相邻行先给焦点引擎提供按钮，图片和播放信息等滚近再读。
struct HomeLibraryShelves<Shelf: View>: View {
  let libraries: [MediaLibrary]
  @FocusState.Binding var focusedRow: HomeRow?
  @ViewBuilder let shelf: (MediaLibrary, Bool) -> Shelf
  @State private var lastRow: HomeRow?

  private var anchor: Int {
    guard case .library(let id) = focusedRow ?? lastRow else { return -1 }
    return libraries.firstIndex { $0.id == id } ?? -1
  }

  var body: some View {
    let index = anchor
    ForEach(Array(libraries.enumerated()), id: \.element.id) { offset, library in
      HomeShelfSlot(nearFocus: abs(offset - index) <= MediaLibraryRowsModel.prefetchCount) { nearby in
        shelf(library, nearby || offset == index)
      }
    }
    .onChange(of: focusedRow, initial: true) { _, row in
      // 进入详情、播放器或菜单时保留原卡片和焦点恢复的 owner。
      if let row { lastRow = row }
    }
  }
}

private struct HomeShelfSlot<Content: View>: View {
  let nearFocus: Bool
  @ViewBuilder let content: (Bool) -> Content
  @State private var height: CGFloat?

  var body: some View {
    HomeRowProximity { nearby in
      if nearFocus || nearby {
        content(nearby)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
      } else {
        // 移除远处的卡片，保留实测行高，防止上面的行收起时下面整页跳动。
        Color.clear
          .frame(height: height ?? MediaCard.defaultPosterSize.height + ShelfTailMetrics.titleFooterHeight + 55)
          .accessibilityHidden(true)
      }
    }
  }
}

/// 大卡片和海报在距可见区半屏时开始加载图片。
private struct HomeRowProximity<Content: View>: View {
  @ViewBuilder let content: (Bool) -> Content
  @State private var nearby = false

  var body: some View {
    content(nearby)
      .onGeometryChange(for: Bool.self) { geometry in
        guard let viewport = geometry.bounds(of: .scrollView(axis: .vertical)) else { return false }
        let margin = viewport.height / 2
        return viewport.maxY > -margin && viewport.minY < geometry.size.height + margin
      } action: { nearby = $0 }
  }
}

/// 默认换行居中，首行置顶。Debug 可用 -SystemHomeRows 对照系统滚动。
enum HomeScrollMode {
  case system, centered

  #if DEBUG && !TESTING
    static let current: Self = ProcessInfo.processInfo.arguments.contains("-SystemHomeRows") ? .system : .centered
  #else
    static let current = Self.centered
  #endif
}

/// 首页的一行。「我的媒体库」可能有好几排卡片，按卡片记，同一排的算一行。
enum HomeRow: Hashable {
  case continueWatching
  case latest
  case libraryCard(MediaLibrary.ID)
  case libraryFailures
  case library(MediaLibrary.ID)
}

extension View {
  @ViewBuilder
  func homeScrollTarget(_ mode: HomeScrollMode, scroll: FocusRowScroll) -> some View {
    switch mode {
    case .system: self
    case .centered: scrollTargetBehavior(scroll.behavior)
    }
  }

  /// 登记焦点所属的行，并放一个和行等大的滚动定位点。
  fileprivate func homeRow(
    _ row: HomeRow, focusedRow: FocusState<HomeRow?>.Binding, scroll: FocusRowScroll, centered: Bool = true
  ) -> some View {
    focused(focusedRow, equals: row)
      .background { scroll.rowMarker(row, centered: centered) }
  }
}

/// 回到首行时连同标题和标签栏一起置顶。其余行由系统滚动，或在居中模式下对齐整行。
/// 单独成一个视图，焦点每移动一次只重新求值这里。
struct HomeRowScroller: View {
  @FocusState.Binding var focusedRow: HomeRow?
  let proxy: ScrollViewProxy
  let mode: HomeScrollMode
  let firstRow: HomeRow
  let libraries: [MediaLibrary]
  @ObservedObject var libraryRows: MediaLibraryRowsModel
  let isPageActive: Bool

  /// 焦点最后停过的行。去标签栏、详情页或播放器再回来，还是这一行就不滚。
  @State private var lastRow: HomeRow?
  let rowScroll: FocusRowScroll
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  // 预读跟着焦点走，图片和播放信息仍由接近视口的行加载。
  private var window: MediaLibraryRowsModel.PrefetchWindow? {
    guard isPageActive, !libraries.isEmpty else { return nil }
    let current: MediaLibrary.ID? = if case .library(let id) = focusedRow ?? lastRow { id } else { nil }
    return libraryRows.prefetchWindow(in: libraries, after: current)
  }

  var body: some View {
    let window = window
    Color.clear
      .task(id: window) {
        if let window { await libraryRows.prefetch(window) }
      }
      .onChange(of: isPageActive ? scrollRow : nil) { old, row in
        guard let row else {
          rowScroll.cancel()
          return
        }
        // 恢复到原来的行也要替换等待中的首行请求，停稳后才能重新对齐这一行。
        guard mode == .centered || row == firstRow,
          let previous = lastRow, rowScroll.isWaitingForIdle || previous != row
        else {
          rowScroll.cancel()
          lastRow = row
          return
        }
        // 短暂失焦后系统可能先把首行当作默认焦点，不要立刻把还在下滑的页面拉回顶部。
        rowScroll.schedule(waitForIdle: old == nil && row == firstRow) {
          guard scrollRow == row else { return }
          lastRow = row
          rowScroll.move(proxy, to: row, anchor: row == firstRow ? .top : .center, reduceMotion: reduceMotion)
        }
      }
      .onChange(of: isPageActive) { _, active in if !active { rowScroll.reset() } }
      .onDisappear { rowScroll.reset() }
  }

  /// 单卡保留各自的焦点，纵向定位只认整排的第一张卡。
  private var scrollRow: HomeRow? {
    guard case .libraryCard(let id) = focusedRow,
      let index = libraries.firstIndex(where: { $0.id == id })
    else { return focusedRow }
    return .libraryCard(libraries[index - index % MediaLibraryCard.columnCount].id)
  }
}

// MARK: - 子视图

/// 大卡片始终参与焦点布局，只有封面按距离加载。末排缺卡时焦点区域仍铺满三列。
struct MediaLibraryCardRows<Card: View>: View {
  let libraries: [MediaLibrary]
  let rowScroll: FocusRowScroll
  @ViewBuilder let card: (MediaLibrary, Bool) -> Card

  var body: some View {
    let spacing = DetailExpansionGridLayout.columnSpacing
    let width = DetailExpansionGridLayout.width(
      columnWidth: MediaLibraryCard.size.width, columnCount: MediaLibraryCard.columnCount)
    let rows = DetailPageRanges.ranges(count: libraries.count, size: MediaLibraryCard.columnCount)
    VStack(alignment: .leading, spacing: spacing) {
      ForEach(rows, id: \.lowerBound) { row in
        HomeRowProximity { nearby in
          HStack(alignment: .top, spacing: spacing) {
            ForEach(libraries[row]) { library in card(library, nearby) }
          }
          .frame(width: width, alignment: .leading)
          .background { rowScroll.rowMarker(HomeRow.libraryCard(libraries[row.lowerBound].id)) }
          .focusSection()
        }
      }
    }
  }
}

/// 「我的媒体库」：各台服务器的库放在一起，一个库一张卡，一行三张。
private struct MediaLibraryCardsSection: View {
  @ObservedObject var list: MediaLibraryListModel
  let rowScroll: FocusRowScroll
  let isPageActive: Bool
  let focusedRow: FocusState<HomeRow?>.Binding
  let onOpen: (MediaLibrary) -> Void
  let onRetry: () -> Void

  var body: some View {
    let libraries = list.visibleLibraries
    if !libraries.isEmpty || !list.failures.isEmpty || list.isLoading {
      VStack(alignment: .leading, spacing: 0) {
        Text("我的媒体库")
          .font(.callout)
          .bold()
          .foregroundStyle(.secondary)
          .padding(.horizontal, 8)
          .accessibilityAddTraits(.isHeader)

        if !libraries.isEmpty {
          MediaLibraryCardRows(libraries: libraries, rowScroll: rowScroll) { library, nearby in
            MediaLibraryCard(
              library: library, showsServerName: list.hasMultipleServers, loadsImage: nearby,
              isPageActive: isPageActive
            ) {
              onOpen(library)
            }
            .focused(focusedRow, equals: .libraryCard(library.id))
          }
          .padding(.vertical, 25)
          .focusSection()

          LastLibraryRedirector(focusedRow: focusedRow, libraryIDs: libraries.map(\.id))
        } else if list.isLoading {
          FirstLoadIndicator(minHeight: MediaLibraryCard.size.height + 50)
        }

        // 读不到的服务器只说自己的，不影响其他服务器的库。
        if !list.failures.isEmpty {
          VStack(spacing: 12) {
            ForEach(list.failures) { failure in
              Text(failure.message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
            Button("重试", action: onRetry)
          }
          .frame(maxWidth: .infinity, minHeight: 120)
          .padding(.vertical, 25)
          .focusSection()
          .homeRow(.libraryFailures, focusedRow: focusedRow, scroll: rowScroll)
        }
      }
    }
  }
}

/// 最后一排没排满时，从上一排空位上方往下按，正下方没有卡片，焦点会越过这一排。接住后交给最后一张。
private struct LastLibraryRedirector: View {
  @FocusState.Binding var focusedRow: HomeRow?
  let libraryIDs: [MediaLibrary.ID]

  /// 只在焦点停在上面几排时接，焦点已在最后一排或从下面上来时放行。
  private var isAboveLastLine: Bool {
    guard case .libraryCard(let id) = focusedRow, let index = libraryIDs.firstIndex(of: id) else { return false }
    return index / MediaLibraryCard.columnCount < (libraryIDs.count - 1) / MediaLibraryCard.columnCount
  }

  var body: some View {
    FocusRedirector(isEnabled: isAboveLastLine) {
      if let last = libraryIDs.last { focusedRow = .libraryCard(last) }
    }
  }
}

/// 控件常驻，图片到达预载范围才开始请求。关闭内存优化时，同一服务器上看过的图继续保留。
struct HomeCardImageWindow<Content: View>: View {
  let nearby: Bool
  let retain: Bool
  let server: String
  @ViewBuilder let content: (Bool) -> Content
  @State private var retainedServer: String?

  var body: some View {
    content(nearby || (retain && retainedServer == server))
      .onChange(of: retain && nearby ? server : nil, initial: true) { _, current in
        if let current { retainedServer = current }
      }
      .onChange(of: retain) { _, enabled in
        if !enabled { retainedServer = nil }
      }
  }
}

/// 滚动位置和图片锚点属于同一台服务器。暂时离开横排时保留两者，切换服务器时一起重置。
private struct HomeServerShelf<Content: View>: View {
  let focusedID: String?
  @ViewBuilder let content: (String?) -> Content
  @State private var anchor: String?

  var body: some View {
    // 行头刚接住焦点时，父视图还可能带着上一台服务器的焦点编号。
    FocusedCardScrollView { content(anchor) }
      .onChange(of: focusedID) { _, id in
        if let id { anchor = id }
      }
  }
}

/// 媒体库页的一行媒体服务器条目。各行共用行头、图片加载窗口和起播焦点交接，
/// 只有行头控件、卡片样子和按下去做什么不同。
struct MediaSectionView: View {
  @EnvironmentObject private var apiService: APIService

  /// 这一行放的是什么。
  enum Content: Equatable {
    /// 海报卡；能在应用内播放时按下打开详情页，否则跳到媒体服务器 App。
    case latest
    /// 剧照卡（播放图标、进度、季集）；按下接着看。
    case continueWatching
    /// 一个库最近添加的内容，卡片同「最近添加」；放不下时行尾是「更多」。
    case library(MediaLibrary)
  }

  /// 这一行当前显示的是哪台服务器的哪些条目，刷新前后一起比较。
  private struct RowContents: Equatable {
    let server: String
    let items: [MediaServerPlayItem]
  }

  private var memoryOptimization = MemoryOptimizationSettings()
  let content: Content
  let title: String
  let items: [MediaServerPlayItem]
  let servers: [String]
  @Binding var selectedServer: String
  /// 选中的服务器这次没读到的原因；nil 为读到了（含成功空）或正在读。
  let failure: HomeViewModel.RowFailure?
  let onRetry: () -> Void
  var isFirstRow: Bool = false
  /// 首页可见（选中的标签页、App 在前台）：「继续观看」的聚焦预热只在这时启动。
  let isPageActive: Bool
  let loadsPageImages: Bool
  /// 写在标题旁边的服务器名；行头已经有服务器选择器时不传。
  var serverLabel: String? = nil
  /// 还没读到过内容。
  var isLoading: Bool = false
  /// 没列出来的下一部，海报垫在行尾的「更多」后面。
  var moreItem: MediaServerPlayItem? = nil
  /// 「更多」下面的小字：这个库一共有多少部。
  var moreDetail: String? = nil
  /// 行尾的「更多」，打开完整内容；已经全部列出时不传。
  var onMore: (() -> Void)? = nil
  @ObservedObject var viewModel: HomeViewModel

  @Environment(\.openURL) private var openURL
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var notificationManager: NotificationManager
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @FocusState private var focusedItemId: String?
  @State private var hasRedirectedFocus: Bool = false
  /// 这一行的实例身份，焦点只交回起播的那一个。
  @State private var focusOwnerID = UUID()
  /// 播放结束后等着补写焦点的媒体卡（见 `playbackFocusReturn`）。
  @State private var focusRestore = PlaybackFocusRestore<String>()

  private var cardImageSize: CGSize {
    content == .continueWatching ? ContinueWatchingCard.stillSize : MediaCard.defaultPosterSize
  }

  private var cardKind: ImageLoadWindow.HorizontalCardKind {
    content == .continueWatching ? .episode : .media
  }

  /// 服务器选择器和「重试」不上移，聚焦的卡片长高后靠这段留白隔开；只有文字标题时标题自己上移，不用补。
  private var headerControlClearance: CGFloat {
    guard servers.count > 1 || showsHeaderRetry else { return 0 }
    return PosterCardFocus.extraTopClearance(forImageSize: cardImageSize, existingInset: 25)
  }

  private var emptyText: String {
    switch content {
    case .latest: "该服务器暂无最近内容"
    case .continueWatching: "该服务器暂无继续观看内容"
    case .library: "这个库里还没有内容"
    }
  }

  /// 有之前读到的卡片但这次没刷新：卡片照常显示，行标题旁说明并给「重试」。
  private var showsHeaderRetry: Bool { failure != nil && !items.isEmpty }

  private var staleHint: String {
    switch failure {
    case .bindingInvalid: "账号绑定已失效，请到 MoviePilot 网页端重新绑定"
    case .read(let reason): "显示的是之前的内容。" + reason
    default: "刷新失败，显示的是之前的内容"
    }
  }

  /// 没有卡片可显示时的失败说明，占「暂无内容」的位置；字号沿用行内正文，不另设一套层级。
  @ViewBuilder
  private func failureState(_ failure: HomeViewModel.RowFailure) -> some View {
    VStack(spacing: 12) {
      switch failure {
      case .bindingInvalid:
        Text("媒体服务器账号绑定已失效")
          .font(.body)
          .foregroundStyle(.secondary)
        Text("请在 MoviePilot 网页端打开「个人信息」，点「绑定媒体服务器账号」重新绑定 \(selectedServer)，然后重试。")
          .font(.caption)
          .foregroundStyle(.tertiary)
          .multilineTextAlignment(.center)
      case .read(let reason):
        Text(reason)
          .font(.body)
          .foregroundStyle(.secondary)
      case .other:
        Text("\(title)加载失败")
          .font(.body)
          .foregroundStyle(.secondary)
      }
      Button("重试", action: onRetry)
    }
    .frame(maxWidth: .infinity, minHeight: 120)
    .padding(.top, 25)
    // 整块撑满宽度当作焦点区域：从上下哪一列按过来都能进到「重试」，不必正好在按钮正上方或正下方。
    .focusSection()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        HStack(spacing: 16) {
          Text(title)
            .font(.callout)
            .bold()
          if let serverLabel {
            Text(serverLabel)
              .font(.caption)
              .foregroundStyle(.tertiary)
          }
          if showsHeaderRetry {
            Text(staleHint)
              .font(.caption)
          }
        }
        .foregroundStyle(.secondary)
        // 有紧邻的「重试」按钮时已由 `headerControlClearance` 补足静态留白；关掉文字上移，避免与按钮垂直错位。
        .focusLiftHeaderPart(isEnabled: !showsHeaderRetry)

        if showsHeaderRetry {
          Button("重试", action: onRetry)
            // 退场必须瞬时：重试成功时焦点还停在「重试」上，跟着动画淡出会把焦点按在正在消失的视图里。
            .transition(.identity)
        }

        Spacer()

        if servers.count > 1 {
          Picker("服务器", selection: $selectedServer) {
            ForEach(servers, id: \.self) { server in
              Text(server).tag(server)
            }
          }
          .pickerStyle(.menu)
        }
      }
      .padding(.horizontal, 8)
      .focusSection()
      .padding(.bottom, headerControlClearance)

      if isFirstRow {
        // 顶部焦点重定向器：确保在首次加载时来自标签栏的焦点进入第一个项目，然后禁用自身。
        FocusRedirector(isEnabled: !hasRedirectedFocus && !items.isEmpty) {
          focusedItemId = items.first?.id
          hasRedirectedFocus = true
        }
      }

      if items.isEmpty, let failure {
        failureState(failure)
          .transition(.identity)
      } else if items.isEmpty, isLoading {
        // 与读到后的卡片同高，内容到达时下面的行不跳。
        FirstLoadIndicator(minHeight: cardImageSize.height + ShelfTailMetrics.titleFooterHeight)
          .padding(.top, 25)
          .padding(.bottom, 30)
      } else if items.isEmpty, onMore == nil {
        Text(emptyText)
          .font(.body)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 120)
          .padding(.top, 25)
      } else {
        let retain = !memoryOptimization.isEnabled(using: apiService)
        HomeServerShelf(focusedID: focusedItemId) { anchor in
          // 这几行只展示一批卡片。连续按左右时，下一张即使还在屏幕外也要能接住焦点。
          HStack(spacing: 40) {
            let index = items.firstIndex { $0.id == anchor }
            ForEach(Array(items.enumerated()), id: \.element.id) { entry in
              let item = entry.element
              let nearby = ImageLoadWindow.containsHorizontalItem(
                at: entry.offset, itemCount: items.count, anchorIndex: index, cardKind: cardKind, usesFocusWindow: true)
              HomeCardImageWindow(nearby: nearby, retain: retain, server: selectedServer) { active in
                if content == .continueWatching, let card = item.discHomeCard {
                  localDiscCard(item, card: card, loadsImage: loadsPageImages && active)
                    .focused($focusedItemId, equals: item.id)
                } else if content == .continueWatching {
                  continueWatchingCard(item, loadsImage: loadsPageImages && active)
                    .focused($focusedItemId, equals: item.id)
                } else {
                  posterCard(item, loadsImage: loadsPageImages && active)
                    .focused($focusedItemId, equals: item.id)
                }
              }
            }
            if let onMore {
              MoreCard(
                titleText: "更多", detailText: moreDetail, posterUrl: moreItem.flatMap(posterURL),
                loadsImage: loadsPageImages, action: onMore)
            }
          }
          .padding(.top, 25)
          .padding(.bottom, 30)
          .onChange(of: focusedItemId) { _, newId in
            // 首次从下方进入时，下一次上移应能离开这一行。
            if isFirstRow, newId != nil { hasRedirectedFocus = true }
          }
        }
        .environment(\.cardImageRetention, servers.count > 1 && retain ? .shared : .transient)
        .id(selectedServer)
        .scrollClipDisabled()
        .focusSection()
      }
    }
    .focusLiftRow(cardImageSize: cardImageSize)
    // 播放结束或取消后回到起播的卡，卡被刷掉就交给系统。
    .playbackFocusReturn(
      $focusRestore, focused: focusedItemId, focus: $focusedItemId,
      canRestore: { id in items.contains(where: { $0.id == id }) },
      match: { target in
        guard case .homeMedia(let owner, let itemID) = target, owner == focusOwnerID else { return nil }
        return itemID
      }
    )
    // 聚焦（或正等着还原焦点）的卡被刷掉了：「继续观看」同一台服务器里看完一集、换成下一集的交给新的那集；
    // 其余交给它原位置的相邻卡，不让系统随便挑一个（HIG：聚焦项消失时把焦点移到一步之内的剩余项）。
    // 服务器和条目一起看：换了服务器（选择器或原服务器被停用）时，新服务器上的同名剧不算同一张卡。
    // 两个都要换：播放器收起的转场会吞掉立即写入，等着还原的目标也换掉，转场后由 `PresentationReadyAction` 补写。
    .onChange(of: RowContents(server: selectedServer, items: items)) { old, new in
      let followsEpisodes = content == .continueWatching && old.server == new.server
      if let pending = focusRestore.pending, !new.items.contains(where: { $0.id == pending }) {
        focusRestore.pending = HomeRowFocus.target(
          of: pending, from: old.items, in: new.items, followsEpisodes: followsEpisodes)
      }
      if let target = HomeRowFocus.target(
        of: focusedItemId, from: old.items, in: new.items, followsEpisodes: followsEpisodes)
      {
        focusedItemId = target
      }
    }
  }

  private func posterURL(_ item: MediaServerPlayItem) -> URL? {
    item.image?.nilIfBlank.flatMap {
      MediaDetailEntryPosterSource.mediaServer(
        image: $0, useCookies: item.use_cookies?.value,
        cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth
      ).resolveURLs(using: apiService).first
    }
  }

  /// 「最近添加」和各个库的海报卡。
  private func posterCard(_ item: MediaServerPlayItem, loadsImage: Bool) -> some View {
    var library: MediaLibrary?
    if case .library(let value) = content { library = value }
    return MediaServerPosterCard(
      viewModel: viewModel,
      item: item,
      server: selectedServer,
      origin: library?.server.destination ?? item.homeDestination,
      loadsImage: loadsImage,
      library: library,
      onOpenCollection: library.map { library in
        { navigationCoordinator.push(MediaLibraryBrowseRequest(library: library, collection: item)) }
      },
      isPageActive: isPageActive
    )
  }

  /// 本地卡只看书签中的作品与节目。聚焦时不查媒体服务器，也不打开盘目录。
  private func localDiscCard(_ item: MediaServerPlayItem, card: DiscHomeCard, loadsImage: Bool) -> some View {
    let still = card.episode?.episode.stillPath ?? card.media.backdrop_path
    return ContinueWatchingCard(
      title: card.title, stillURL: apiService.getBackdropImageUrl(backdropPath: still),
      fallbackURL: apiService.getPosterImageUrl(card.media), icon: AppSymbol.play, episodeText: card.label,
      progress: ContinueWatchingDisplay.progress(percent: item.percent), loadsImage: loadsImage
    ) {
      let coordinator = apiService.sessionScope.playbackCoordinator
      guard case .play(let target) = viewModel.continueWatchingAction(for: item, server: selectedServer) else {
        coordinator.inform("观看记录有变化，请到详情页播放")
        return
      }
      playbackFocusHandoff.play(returningTo: .homeMedia(ownerID: focusOwnerID, itemID: item.id), on: coordinator) {
        coordinator.play(target, media: card.media)
      }
    }
    .accessibilityHint("接着播放蓝光原盘")
    .compositingGroup()
    .contextMenu {
      if navigationCoordinator.canViewDetails, card.media.identity != nil {
        Button {
          navigationCoordinator.push(card.media, loadingPosterURL: apiService.getPosterImageUrl(card.media),
            ifCurrent: navigationCoordinator.sourceToken())
        } label: {
          Label("详情", systemImage: AppSymbol.details)
        }
      }
      Button {
        if !viewModel.hideLocalDiscCard(card) {
          notificationManager.show(message: "没能移除，请刷新首页后重试", type: .error)
        }
      } label: {
        Label("从继续观看移除", systemImage: AppSymbol.removeFromContinueWatching)
      }
    }
  }

  /// 「继续观看」的剧照卡：按下接着看，长按给详情、跳转媒体库和搜索。
  @ViewBuilder
  private func continueWatchingCard(_ item: MediaServerPlayItem, loadsImage: Bool) -> some View {
    // 卡片所在的服务器（建卡片时取，不用动作到达时选中的）：条目 ID 只在它自己的服务器上有意义。
    let server = selectedServer
    let origin = item.homeDestination
    let action = viewModel.continueWatchingAction(for: item, server: server)
    let images = cardImageURLs(for: item, server: server)
    let focus = isPageActive && navigationCoordinator.isStackInteractive && focusedItemId == item.id
      ? LibraryCardFocus(item: item, server: server, origin: origin) : nil
    ContinueWatchingCard(
      title: item.title,
      stillURL: images.primary,
      // 媒体服务器上没有剧照或读不到时，改用详情页顶部那张 TMDB 背景图。
      fallbackURL: images.fallback,
      icon: action.badgeIcon,
      episodeText: item.localDiscLabel ?? ContinueWatchingDisplay.episodeText(type: item.type, subtitle: item.subtitle),
      progress: ContinueWatchingDisplay.progress(percent: item.percent),
      loadsImage: loadsImage,
      action: {
        switch action {
        case .play(let target):
          play(target, from: item, prewarm: true)
        case .detail:
          openDetail(item, server: server, origin: origin)
        }
      },
      onImageUnavailable: {
        viewModel.loadContinueWatchingPosterFallback(for: item, server: server)
      }
    )
    .prepareFocusedFavorite(focus, using: apiService)
    .task(id: focus) {
      guard let focus else { return }
      await viewModel.focusCard(focus.item, server: focus.server, origin: focus.origin, resume: true)
    }
    .accessibilityHint(action.accessibilityHint)
    .compositingGroup()
    .watchMarkMenu(LibraryCardFocus(item: item, server: server, origin: origin), api: apiService,
      active: isPageActive && navigationCoordinator.isStackInteractive, continuing: true) {
      MediaFavoriteMenuButton(card: LibraryCardFocus(item: item, server: server, origin: origin), continuing: true)
      // 按下做的那一种不再重复列出。
      if action != .detail && viewModel.canReadMediaRows {
        Button {
          openDetail(item, server: server, origin: origin)
        } label: {
          Label("详情", systemImage: AppSymbol.details)
        }
      }
      if viewModel.canOpenMediaLibrary(item, server: server) {
        Button {
          openMediaItem(item, server: server)
        } label: {
          Label("跳转媒体库", systemImage: AppSymbol.openInLibrary)
        }
      }
      if navigationCoordinator.canViewDetails {
        LibraryRecognitionButton(viewModel: viewModel, item: item, server: server, origin: origin, resume: true)
      }
      MediaServerSearchMenuItems(
        viewModel: viewModel, item: item, server: server, origin: origin, resume: true)
    }
  }

  /// 卡片显示和进详情占位共用同一份图片来源定义，避免两处各写一遍后漂移。
  private func cardImageSources(
    for item: MediaServerPlayItem, server: String
  ) -> (primary: MediaDetailEntryPosterSource?, fallback: MediaDetailEntryPosterSource?) {
    let image = item.image?.isEmpty == false ? item.image : nil
    return (
      image.map { .mediaServer(image: $0, useCookies: item.use_cookies?.value, cardPosterPixelWidth: nil) },
      viewModel.continueWatchingPosterFallbackSource(for: item, server: server)
    )
  }

  private func cardImageURLs(for item: MediaServerPlayItem, server: String) -> (primary: URL?, fallback: URL?) {
    let sources = cardImageSources(for: item, server: server)
    return (
      sources.primary?.resolveURLs(using: apiService).first,
      sources.fallback?.resolveURLs(using: apiService).first
    )
  }

  private func cardPosterSources(
    for item: MediaServerPlayItem, server: String
  ) -> [MediaDetailEntryPosterSource] {
    let sources = cardImageSources(for: item, server: server)
    return [sources.primary, sources.fallback].compactMap { $0 }
  }

  /// 打开「继续观看」条目的详情页；接着播由卡片按下直接做，不经过这里。
  /// `server` 是卡片所在的服务器（建卡片时取）：条目 ID 只在它自己的服务器上有意义。
  /// 期间页面变了（已经进了别的页）就不再推入。
  private func openDetail(
    _ item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination? = nil
  ) {
    let navigationSource = navigationCoordinator.sourceToken()
    let actionSource = MediaActionSource(
      coordinator: navigationCoordinator, token: navigationSource)
    let loadingPosterURL = item.imageURLs(using: apiService).image
    Task {
      switch await viewModel.cardDestination(
        for: item, server: server, origin: origin, using: mediaActionHandler, source: actionSource, resume: true)
      {
      case .libraryMovie(let movie):
        guard navigationCoordinator.isCurrent(navigationSource) else { return }
        navigationCoordinator.push(movie)
      case .detail(let target):
        let sourcePosterSources = cardPosterSources(for: item, server: server)
        navigationCoordinator.push(
          target, loadingPosterURL: loadingPosterURL, sourcePosterSources: sourcePosterSources,
          ifCurrent: navigationSource)
      case nil: break
      }
    }
  }

  /// 不经过详情页直接起播：播放器盖上之后退出时，焦点要回到这张卡。
  /// `prewarm`：「继续观看」卡片按下时为 true，起播复用聚焦预热的结果。
  private func play(_ target: PlaybackTarget, from item: MediaServerPlayItem, prewarm: Bool = false) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    playbackFocusHandoff.play(
      returningTo: .homeMedia(ownerID: focusOwnerID, itemID: item.id), on: coordinator
    ) {
      coordinator.play(target, prewarm: prewarm, localDisc: item.localDisc)
    }
  }

  private func openMediaItem(_ item: MediaServerPlayItem, server: String) {
    viewModel.openMediaItem(item, server: server, using: openURL) { message in
      notificationManager.show(message: message, type: .error)
    }
  }
}

/// 媒体服务器条目（「最近添加」「继续观看」和各个库里的）长按菜单里的「搜索资源」「搜索字幕」。
struct MediaServerSearchMenuItems: View {
  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  let info: MediaInfo
  let resolveIdentity: (@MainActor () async -> MediaInfo?)?
  var canAttemptSearch: Bool { info.hasResourceSearchTarget || resolveIdentity != nil }

  init(
    viewModel: HomeViewModel, item: MediaServerPlayItem, server: String,
    origin: PlaybackServer.Destination?, resume: Bool = false
  ) {
    let input = LibraryRecognitionInput(item, resume: resume)
    info = MediaInfo(title: input.title, type: input.type, year: input.year)
    // 继续观看优先核对服务器身份；其他卡片只在缺片名时补查。
    if (resume || !info.hasResourceSearchTarget), !item.isCollection, item.playbackKind != .season,
      let destination = origin ?? viewModel.mediaServerDestination(named: server),
      viewModel.playableServer(for: MediaLibraryServer(name: server, destination: destination)) != nil,
      viewModel.serverItemID(item, server: server) != nil
    {
      resolveIdentity = {
        await viewModel.mediaServerSearchInfo(for: item, server: server, origin: destination, resume: resume)
      }
    } else {
      resolveIdentity = nil
    }
  }

  private var canSearchResources: Bool {
    apiService.accessPolicy.canSearchResources
  }

  var body: some View {
    if canSearchResources {
      Button {
        let navigationSource = navigationCoordinator.sourceToken()
        let actionSource = MediaActionSource(
          coordinator: navigationCoordinator, token: navigationSource)
        Task {
          if let request = await mediaActionHandler.searchResourcesTargetUsingDefaultSites(
            for: info, recognizeIfNeeded: true, resolveIdentity: resolveIdentity, source: actionSource)
          {
            navigationCoordinator.push(request, ifCurrent: navigationSource)
          }
        }
      } label: {
        Label("搜索资源", systemImage: AppSymbol.search)
      }
      .disabled(!canAttemptSearch)
      if SubtitleSearchRequest.supportsSubtitleSearch(info) {
        Button {
          let navigationSource = navigationCoordinator.sourceToken()
          let actionSource = MediaActionSource(
            coordinator: navigationCoordinator, token: navigationSource)
          Task {
            if let request = await mediaActionHandler.subtitleSearchRequestUsingDefaultSites(
              for: info, recognizeIfNeeded: true,
              resolveIdentity: resolveIdentity,
              source: actionSource
            ) {
              navigationCoordinator.push(request, ifCurrent: navigationSource)
            }
          }
        } label: {
          Label("搜索字幕", systemImage: AppSymbol.searchSubtitles)
        }
        .disabled(!canAttemptSearch)
      }
    }
  }
}
