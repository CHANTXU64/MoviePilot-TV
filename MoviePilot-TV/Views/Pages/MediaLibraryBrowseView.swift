import SwiftUI

/// 一个库的浏览页：标题、搜索排序筛选一行、六列海报墙。打开合集时显示合集里的内容，没有控件行。
struct MediaLibraryBrowseView: View {
  @ObservedObject private var apiService: APIService
  @ObservedObject private var imageLifecycle: PageImageLifecycle
  @EnvironmentObject private var homeViewModel: HomeViewModel
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @StateObject private var viewModel: MediaLibraryBrowseViewModel

  @State private var searchText = ""
  @State private var focusOwnerID = UUID()
  /// 等着写到某张卡上的焦点：播放结束后起播的那一张，或看完被去掉的那张后面一张。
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

  private var subtitle: String {
    [library.server.name, viewModel.countText.map { "共 \($0)" }].compactMap { $0 }.joined(separator: " · ")
  }

  private var emptyText: String {
    if viewModel.paginator.isRetired { return "媒体库已变更或不可用，请返回后重新打开" }
    if viewModel.isFiltering { return "没有符合条件的内容" }
    return viewModel.request.collectionID == nil ? "这个库里还没有内容" : "这个合集里还没有内容"
  }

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
      emptyText: emptyText,
      onRetry: { paginator.startRetryAfterError() },
      onLoadMore: { if !paginator.needsContinuation { paginator.startLoadMoreOrRetryAfterError($0) } },
      onContinue: paginator.needsContinuation ? { paginator.startLoadMoreOrRetryAfterError() } : nil,
      retainedFocusID: viewModel.lastFocusedItemID,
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
    .task { await viewModel.loadInitialData() }
    .task(id: LinkLoad(server: server, itemIDs: itemIDs)) {
      await viewModel.loadLibraryLinks(using: homeViewModel, on: server)
    }
    .onReceive(viewModel.focusHandovers) { handover in
      // 用户已经移到别处时不抢焦点。
      guard focusedControl == nil, focusedItemID == nil || focusedItemID == handover.removed else { return }
      moveFocus(to: handover.next)
    }
    .onAppear { viewModel.setPageActive(true) }
    .onDisappear { viewModel.setPageActive(false) }
  }

  private struct LinkLoad: Equatable {
    let server: PlaybackServer?
    let itemIDs: [String]
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack(alignment: .firstTextBaseline, spacing: 20) {
        Text(viewModel.request.title)
          .font(.title2.bold())
          .foregroundStyle(.secondary)
          .accessibilityAddTraits(.isHeader)
        Text(subtitle)
          .font(.callout)
          .foregroundStyle(.tertiary)
      }
      .lineLimit(1)
      .padding(.horizontal, 8)

      if viewModel.supportsFiltering {
        MediaLibraryBrowseControls(viewModel: viewModel, searchText: $searchText, focusedControl: $focusedControl)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // 控件的光晕会进入下方海报，页头画在网格上面。
    .zIndex(1)
  }

  // MARK: - 焦点

  private func moveFocus(to id: String) {
    focusRestore.pending = id
    Task {
      // 一直写不进去（页面已经被盖住）就放弃，不留到回来时再抢焦点。
      try? await Task.sleep(for: .seconds(3))
      if focusRestore.pending == id { focusRestore.pending = nil }
    }
  }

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

/// 起播和看完后的焦点交接。单独成一个视图，焦点每移动一次只重新求值这里。
private struct GridPlaybackFocusReturn: View {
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
  let onOpenCollection: () -> Void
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
      onFocus: onFocus,
      isPageActive: pagePhase == .active
    )
  }
}

/// 排序和筛选在左，搜索在最右，改了立即生效。打开页面时焦点落在最左边的「排序」上，内容读到后不移动。
struct MediaLibraryBrowseControls: View {
  enum Control: Hashable {
    case sort, direction, genre, year, watchState, reset, search
  }

  @ObservedObject var viewModel: MediaLibraryBrowseViewModel
  @Binding var searchText: String
  let focusedControl: FocusState<Control?>.Binding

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

        if genreOptions.count > 1 {
          ShelfMenuPicker(
            title: "风格",
            selection: Binding(get: { viewModel.options.genre }, set: { viewModel.select(genre: $0) }),
            options: genreOptions
          )
          .focused(focusedControl, equals: .genre)
        }

        if yearOptions.count > 1 {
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
