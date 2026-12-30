import SwiftUI

/// 一个库的浏览页：搜索排序筛选一行、六列海报墙。打开合集时显示合集里的内容，没有控件行。
struct MediaLibraryBrowseView: View {
  @ObservedObject private var apiService: APIService
  @ObservedObject private var imageLifecycle: PageImageLifecycle
  @EnvironmentObject private var homeViewModel: HomeViewModel
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @StateObject private var viewModel: MediaLibraryBrowseViewModel

  @State private var searchText = ""
  @State private var presentsIndex = false
  @State private var focusAfterJump: String?
  @State private var focusOwnerID = UUID()
  /// 播放结束后等着写回起播那张卡的焦点。
  @State private var focusRestore = PlaybackFocusRestore<String>()
  /// 本页 body 不读这两个焦点值，焦点移动时不会让整面墙重新求值。
  @FocusState private var focusedItemID: String?
  @FocusState private var focusedControl: MediaLibraryBrowseControls.Control?

  init(apiService: APIService, request: MediaLibraryBrowseRequest, imageLifecycle: PageImageLifecycle) {
    self.apiService = apiService
    self.imageLifecycle = imageLifecycle
    _viewModel = StateObject(wrappedValue: MediaLibraryBrowseViewModel(request: request, apiService: apiService))
  }

  private var library: MediaLibrary { viewModel.request.library }

  var body: some View {
    let paginator = viewModel.paginator
    let itemIDs = paginator.items.map(\.id)
    let server = homeViewModel.playableServer(for: library.server)
    PosterGrid(
      imageLifecycle: imageLifecycle,
      listIdentity: paginator.listIdentity,
      items: paginator.items,
      isLoading: paginator.isFirstLoading,
      isLoadingMore: paginator.isLoadingMore,
      hasError: paginator.hasError,
      failureReason: paginator.loadFailureReason,
      emptyText: viewModel.emptyText,
      onRetry: { paginator.startRetryAfterError() },
      onLoadMore: { if !paginator.needsContinuation { paginator.startLoadMoreOrRetryAfterError($0) } },
      onContinueLoading: paginator.needsContinuation ? { _ = paginator.startLoadMoreOrRetryAfterError() } : nil,
      onFocused: { item, _ in viewModel.lastFocusedItemID = item.id },
      header: { header },
      card: { item, index, onFocus in
        MediaLibraryGridCard(
          viewModel: homeViewModel,
          item: item,
          library: library,
          listIdentity: paginator.listIdentity,
          itemIndex: index,
          itemCount: paginator.items.count,
          imageConfigurationIdentity: apiService.imageConfigurationIdentity,
          pagePhase: imageLifecycle.phase,
          onPlay: { play($0, from: item) },
          onOpenCollection: {
            navigationCoordinator.push(MediaLibraryBrowseRequest(library: library, collection: item))
          },
          onFocus: onFocus
        )
        .equatable()
        .focused($focusedItemID, equals: item.id)
      }
    )
    .background(GridPlaybackFocusReturn(
      restore: $focusRestore, focusedItemID: $focusedItemID, ownerID: focusOwnerID, itemIDs: itemIDs))
    .background {
      if !presentsIndex {
        GridCardFocusRequest(target: $focusAfterJump, focusedItemID: $focusedItemID)
      }
    }
    .modifier(MediaLibraryIndexPresentation(
      apiService: apiService, viewModel: viewModel, isPresented: $presentsIndex, focusAfterJump: $focusAfterJump))
    .task { await viewModel.loadInitialData() }
    .task(id: LinkLoad(server: server, itemIDs: itemIDs)) {
      await viewModel.loadLibraryLinks(using: homeViewModel, on: server)
    }
    .onAppear { viewModel.setPageActive(true) }
    .onDisappear { viewModel.setPageActive(false) }
  }

  private struct LinkLoad: Equatable {
    let server: PlaybackServer?
    let itemIDs: [String]
  }

  /// 不写库名和数量，首页的卡片上已经有。
  @ViewBuilder
  private var header: some View {
    if viewModel.supportsFiltering {
      MediaLibraryBrowseControls(
        viewModel: viewModel, searchText: $searchText, focusedControl: $focusedControl,
        showIndex: { presentsIndex = true })
        // 控件的光晕会进入下方海报，页头画在网格上面。
        .zIndex(1)
    }
  }

  // MARK: - 焦点

  /// 不经过详情页直接起播：播放器盖上之后退出时，焦点要回到这张卡。
  private func play(_ target: PlaybackTarget, from item: MediaServerPlayItem) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    playbackFocusHandoff.play(
      returningTo: .homeMedia(ownerID: focusOwnerID, itemID: item.id), on: coordinator
    ) {
      coordinator.play(target)
    }
  }
}

/// 起播后的焦点交接。单独成一个视图，焦点每移动一次只重新求值这里。
struct GridPlaybackFocusReturn: View {
  @Binding var restore: PlaybackFocusRestore<String>
  @FocusState.Binding var focusedItemID: String?
  let ownerID: UUID
  let itemIDs: [String]

  var body: some View {
    Color.clear
      .playbackFocusReturn(
        $restore, focused: focusedItemID, focus: $focusedItemID,
        canRestore: { itemIDs.contains($0) },
        match: { target in
          guard case .homeMedia(let owner, let itemID) = target, owner == ownerID else { return nil }
          return itemID
        }
      )
  }
}

/// 网格重新求值时，内容和位置没变的卡片直接跳过。
struct MediaLibraryGridCard: View, Equatable {
  let viewModel: HomeViewModel
  let item: MediaServerPlayItem
  let library: MediaLibrary
  let listIdentity: GridListIdentity
  let itemIndex: Int
  let itemCount: Int
  let imageConfigurationIdentity: String
  let pagePhase: PageImagePhase
  let onPlay: (PlaybackTarget) -> Void
  var onOpenCollection: (() -> Void)? = nil
  /// 收藏页的卡片才有「取消收藏」。
  var onRemoveFavorite: (() -> Void)? = nil
  let onFocus: (Bool) -> Void

  static func == (lhs: MediaLibraryGridCard, rhs: MediaLibraryGridCard) -> Bool {
    lhs.listIdentity == rhs.listIdentity
      && lhs.item == rhs.item
      && lhs.library == rhs.library
      && lhs.itemIndex == rhs.itemIndex
      && lhs.itemCount == rhs.itemCount
      && lhs.imageConfigurationIdentity == rhs.imageConfigurationIdentity
      && lhs.pagePhase == rhs.pagePhase
  }

  var body: MediaServerPosterCard {
    MediaServerPosterCard(
      viewModel: viewModel,
      item: item,
      server: library.server.name,
      origin: library.server.destination,
      loadsImage: true,
      onPlay: onPlay,
      onOpenCollection: onOpenCollection,
      onRemoveFavorite: onRemoveFavorite,
      onFocus: onFocus,
      isPageActive: pagePhase == .active
    )
  }
}

/// 排序和筛选在左，搜索在最右，改了立即生效。打开页面时焦点落在最左边的「排序」上，内容读到后不移动。
struct MediaLibraryBrowseControls: View {
  enum Control: Hashable {
    case sort, direction, index, earlier, genre, year, watchState, reset, search
  }

  @ObservedObject var viewModel: MediaLibraryBrowseViewModel
  @Binding var searchText: String
  let focusedControl: FocusState<Control?>.Binding
  let showIndex: () -> Void

  private typealias Options = MediaLibraryBrowseOptions

  private static let posterRowWidth = DetailExpansionGridLayout.width(
    columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count)

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 20) {
        ShelfMenuPicker(
          title: "排序",
          selection: Binding(get: { viewModel.options.sort }, set: { viewModel.select(sort: $0) }),
          options: Options.Sort.allCases.map { PickerOption(title: $0.title, value: $0) }
        )
        .focused(focusedControl, equals: .sort)

        Button(action: viewModel.toggleDirection) {
          Label(
            viewModel.options.isAscending ? "升序" : "降序",
            systemImage: viewModel.options.isAscending ? AppSymbol.sortAscending : AppSymbol.sortDescending)
        }
        .focused(focusedControl, equals: .direction)

        if viewModel.indexQuery != nil {
          Button("首字母", action: showIndex)
            .focused(focusedControl, equals: .index)
        }
        if viewModel.canLoadEarlier {
          Menu {
            Button("上一页") { viewModel.loadEarlier() }
            Button("回到开头") { viewModel.loadEarlier(fromStart: true) }
          } label: {
            MenuButtonLabel(text: "向前浏览")
          }
          .menuStyle(.button)
          .focused(focusedControl, equals: .earlier)
        }

        if genreOptions.count > 1 || focusedControl.wrappedValue == .genre {
          ShelfMenuPicker(
            title: "风格",
            selection: Binding(get: { viewModel.options.genre }, set: { viewModel.select(genre: $0) }),
            options: genreOptions
          )
          .focused(focusedControl, equals: .genre)
        }

        if yearOptions.count > 1 || focusedControl.wrappedValue == .year {
          ShelfMenuPicker(
            title: "年份",
            selection: Binding(get: { viewModel.options.year }, set: { viewModel.select(year: $0) }),
            options: yearOptions
          )
          .focused(focusedControl, equals: .year)
        }

        ShelfMenuPicker(
          title: "观看状态",
          selection: Binding(get: { viewModel.options.watchState }, set: { viewModel.select(watchState: $0) }),
          options: [PickerOption(title: "已看和未看", value: nil)]
            + Options.WatchState.allCases.map { PickerOption(title: $0.title, value: Optional($0)) }
        )
        .focused(focusedControl, equals: .watchState)

        // 按下后按钮留到焦点移开再消失，焦点不会突然跳走。
        if viewModel.canReset || focusedControl.wrappedValue == .reset {
          Button {
            searchText = ""
            viewModel.reset()
          } label: {
            Label("重置", systemImage: AppSymbol.resetFilters)
          }
          .focused(focusedControl, equals: .reset)
        }

        Spacer(minLength: 0)

        TextField("搜索", text: $searchText)
          .frame(width: 300)
          .focused(focusedControl, equals: .search)
          .onSubmit { viewModel.search(searchText) }
      }
      // 与下方六列海报同宽，搜索框对齐最右一列；放不下时整行横向滚动。
      .frame(minWidth: Self.posterRowWidth)
      .lineLimit(1)
      .buttonBorderShape(.capsule)
    }
    .scrollClipDisabled()
    .focusSection()
    // 改了字没按完成就关掉键盘或离开搜索框时，也按框里的字搜，框里和下面的内容才对得上。
    .onChange(of: focusedControl.wrappedValue) { old, new in
      if old == .search || new == .search { viewModel.search(searchText) }
    }
  }

  /// 记住的风格、年份已经不在库里时也列出来，看得到当前按什么筛，也能换掉。
  private var genreOptions: [PickerOption<String?>] {
    let missing = viewModel.options.genre.map { viewModel.filters.genres.contains($0) ? [] : [$0] } ?? []
    return [PickerOption(title: "全部风格", value: nil)]
      + (missing + viewModel.filters.genres).map { PickerOption(title: $0, value: Optional($0)) }
  }

  private var yearOptions: [PickerOption<Int?>] {
    let missing = viewModel.options.year.map { viewModel.filters.years.contains($0) ? [] : [$0] } ?? []
    return [PickerOption(title: "全部年份", value: nil)]
      + (missing + viewModel.filters.years).map { PickerOption(title: String($0), value: Optional($0)) }
  }
}

/// 外部导航接管时一并取消定位和焦点交接，避免 Top Shelf 等待面板关闭。
struct MediaLibraryIndexPresentation: ViewModifier {
  let apiService: APIService
  @ObservedObject var viewModel: MediaLibraryBrowseViewModel
  @Binding var isPresented: Bool
  @Binding var focusAfterJump: String?

  func body(content: Content) -> some View {
    content
      .sheet(isPresented: $isPresented) {
        if let query = viewModel.indexQuery {
          MediaLibraryIndexSheet(viewModel: viewModel, query: query, isPresented: $isPresented) { id in
            focusAfterJump = id
            isPresented = false
          }
        }
      }
      .onChange(of: viewModel.indexQuery) { _, _ in reset() }
      .onReceive(apiService.navigationResets) { _ in reset() }
  }

  private func reset() {
    isPresented = false
    focusAfterJump = nil
  }
}

/// 只有点开时才请求全库索引，关闭面板即取消等待，不拖慢平时的分页浏览。
private struct MediaLibraryIndexSheet: View {
  let viewModel: MediaLibraryBrowseViewModel
  let query: MediaServerBrowseQuery
  @Binding var isPresented: Bool
  let onJump: (String) -> Void

  private enum Action: Equatable {
    case load, refresh, jump(MediaLibraryNameIndex.Entry), idle
  }

  @State private var action = Action.load
  @State private var entries: [MediaLibraryNameIndex.Entry] = []
  @State private var failure: String?
  @FocusState private var focusedLetter: String?

  var body: some View {
    SheetCompactPanel(width: 1060) {
      Text("按首字母跳转").font(.title2.bold())
      Text(viewModel.request.library.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      VStack(spacing: 28) {
        if !entries.isEmpty {
          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 7), spacing: 24) {
            ForEach(entries) { entry in
              Button {
                guard action == .idle else { return }
                action = .jump(entry)
              } label: {
                Text(entry.letter).frame(maxWidth: .infinity)
              }
              .focused($focusedLetter, equals: entry.letter)
              .accessibilityLabel(entry.letter == "#" ? "数字和其他" : entry.letter)
            }
          }
          .focusSection()
        }
        if let failure {
          SheetMessageBlock(message: failure, retry: { action = .refresh })
        } else if action != .idle {
          ProgressView(entries.isEmpty ? "正在读取索引" : "正在定位")
        } else if entries.isEmpty {
          Text("当前列表没有可跳转的首字母").foregroundStyle(.secondary)
        }
        Button("关闭") { isPresented = false }
      }
      .frame(maxWidth: .infinity)
      .padding(.top, 32)
    }
    .task(id: action) {
      guard action != .idle else { return }
      failure = nil
      do {
        switch action {
        case .load, .refresh:
          entries = try await viewModel.loadIndex(for: query, refresh: action == .refresh).entries
          focusedLetter = entries.first?.letter
        case .jump(let entry):
          let id = try await viewModel.jump(to: entry, in: query, isPresented: { isPresented })
          onJump(id)
          return
        case .idle: return
        }
      } catch {
        guard !Task.isCancelled else { return }
        failure = APIError.readFailureText(error, fallback: "无法读取媒体库索引，请稍后重试。")
      }
      action = .idle
    }
  }
}
