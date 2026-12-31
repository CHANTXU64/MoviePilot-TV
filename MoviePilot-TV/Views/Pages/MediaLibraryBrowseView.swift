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
        apiService: apiService, viewModel: viewModel, searchText: $searchText, focusedControl: $focusedControl,
        onEnterGrid: { focusedItemID = $0 })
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
      library: library,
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
    case sort, direction, genre, year, watchState, reset, search
  }

  let apiService: APIService
  @ObservedObject var viewModel: MediaLibraryBrowseViewModel
  @Binding var searchText: String
  let focusedControl: FocusState<Control?>.Binding
  let onEnterGrid: (String) -> Void
  @State private var indexRequest: MediaLibraryIndexBar.Request?

  private typealias Options = MediaLibraryBrowseOptions

  static let posterRowWidth = DetailExpansionGridLayout.width(
    columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count)

  var body: some View {
    controlRow.zIndex(2)
    if let query = viewModel.indexQuery {
      MediaLibraryIndexBar(
        apiService: apiService, viewModel: viewModel, query: query,
        indexRequest: $indexRequest, onEnterGrid: onEnterGrid)
        .id(query)
        .zIndex(1)
    }
  }

  private var controlRow: some View {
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

        if let query = viewModel.indexQuery {
          let action = MediaLibraryIndexBar.action(for: query, request: indexRequest)
          Color.clear.frame(width: 44, height: 44)
            .overlay {
              if let indexLoadingLabel = action.loadingLabel {
                SizedProgressView(diameter: 36)
                  .accessibilityLabel(indexLoadingLabel)
              }
            }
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

/// 每个字母的位置固定。移动焦点只预览选项，确认后才改变下方列表。
struct MediaLibraryIndexBar: View {
  let apiService: APIService
  @ObservedObject var viewModel: MediaLibraryBrowseViewModel
  let query: MediaServerBrowseQuery
  @Binding var indexRequest: Request?
  let onEnterGrid: (String) -> Void

  struct Request {
    let query: MediaServerBrowseQuery
    let action: Action
  }

  /// 字母的位置只属于生成索引时的查询。新条件的第一次渲染就从读取索引开始。
  static func action(for query: MediaServerBrowseQuery, request: Request?) -> Action {
    guard let request, request.query == query else { return .load }
    return request.action
  }

  private var action: Action {
    get { Self.action(for: query, request: indexRequest) }
    nonmutating set {
      guard viewModel.indexQuery == query else { return }
      indexRequest = Request(query: query, action: newValue)
    }
  }

  enum Action: Equatable {
    case load, refresh, jump(MediaLibraryNameIndex.Entry), idle

    var loadingLabel: String? {
      switch self {
      case .load: "正在加载首字母索引"
      case .refresh: "正在重新读取首字母索引"
      case .jump(let entry): entry.letter == "#" ? "正在定位数字和其他字符" : "正在定位到 \(entry.letter)"
      case .idle: nil
      }
    }
  }

  private enum Failure {
    case indexChanged, retry(String)
  }

  @State private var failure: Failure?
  @State private var enterAfterJump = false
  @FocusState private var focusedKey: String?

  var body: some View {
    let request = action
    let entries = viewModel.nameIndex?.entries ?? []
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        Button("开头") {
          enterAfterJump = false
          if case .jump = action { action = .idle }
          if viewModel.nameIndex != nil { failure = nil }
          viewModel.browseFromBeginning()
        }
        .frame(width: 112)
        .buttonStyle(IndexButtonStyle(selected: viewModel.startingLetter == nil))
        .focused($focusedKey, equals: "开头")
        .accessibilityLabel("从头浏览")

        ForEach(MediaLibraryNameIndex.letters, id: \.self) { letter in
          let entry = entries.first { $0.letter == letter }
          Button(letter) {
            guard let entry, action != .jump(entry) else { return }
            enterAfterJump = false
            failure = nil
            action = .jump(entry)
          }
          .buttonStyle(IndexButtonStyle(selected: letter == viewModel.startingLetter))
          .disabled(entry == nil)
          .focused($focusedKey, equals: letter)
          .accessibilityLabel(letter == "#" ? "从数字和其他字符开始" : "从 \(letter) 开始")
        }
      }
      .padding(8)
      .background(Color.primary.opacity(0.08), in: Capsule())
      .focusSection()

      switch failure {
      case .retry(let message):
        HStack(spacing: 24) {
          Text(message)
          Button(action == .refresh ? "正在重新读取" : "重新读取索引") {
            guard action != .refresh else { return }
            action = .refresh
          }
          .focused($focusedKey, equals: "重试")
        }
        .padding(.top, 16)
      case .indexChanged:
        Text("媒体库内容已变更，已更新首字母列表，请重新选择。").padding(.top, 16)
      case nil:
        EmptyView()
      }

      FocusRedirector(isEnabled: canEnterGrid) {
        if case .jump(let entry) = action {
          // 等新海报挂载后再交接，不记录上一批的海报编号。
          enterAfterJump = true
          focusedKey = entry.letter
        } else if let first = viewModel.paginator.items.first {
          onEnterGrid(first.id)
        }
      }
    }
    .frame(width: MediaLibraryBrowseControls.posterRowWidth)
    .font(.caption)
    .onChange(of: viewModel.paginator.listIdentity) { _, _ in
      guard enterAfterJump else { return }
      enterAfterJump = false
      guard let letter = viewModel.startingLetter, focusedKey == letter,
        let first = viewModel.paginator.items.first else { return }
      onEnterGrid(first.id)
    }
    .task(id: request) { await perform(request) }
    .onReceive(apiService.navigationResets) { _ in
      enterAfterJump = false
      action = .idle
      failure = nil
    }
    .onDisappear {
      enterAfterJump = false
      if indexRequest?.query == query { indexRequest = nil }
    }
  }

  private var canEnterGrid: Bool {
    guard focusedKey != nil else { return false }
    if case .retry = failure { return false }
    if case .jump = action { return true }
    return !viewModel.paginator.items.isEmpty
  }

  private func perform(_ request: Action) async {
    guard request != .idle, action == request, !Task.isCancelled else { return }
    defer {
      if !Task.isCancelled, action == request { action = .idle }
    }
    do {
      switch request {
      case .load, .refresh:
        let index = try await viewModel.loadIndex(for: query, refresh: request == .refresh)
        guard action == request, !Task.isCancelled else { return }
        if focusedKey == "重试" {
          focusedKey = index.entries.first { $0.letter == viewModel.startingLetter }?.letter ?? "开头"
        }
        failure = nil
      case .jump(let entry):
        _ = try await viewModel.jump(to: entry, in: query, isCurrent: { action == request })
      case .idle: return
      }
    } catch {
      guard !Task.isCancelled, action == request else { return }
      enterAfterJump = false
      if error is CancellationError { return }
      if error is MediaLibraryBrowseViewModel.IndexChanged {
        failure = .indexChanged
      } else if case .jump(let entry) = request {
        failure = .retry(APIError.readFailureText(error, fallback: "无法从 \(entry.letter) 开始浏览，请稍后重试。"))
      } else {
        failure = .retry(APIError.readFailureText(error, fallback: "无法读取媒体库索引，请稍后重试。"))
      }
    }
  }

  private struct IndexButtonStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
      Key(configuration: configuration, selected: selected)
    }

    private struct Key: View {
      let configuration: ButtonStyleConfiguration
      let selected: Bool
      @Environment(\.isFocused) private var focused
      @Environment(\.isEnabled) private var enabled
      @Environment(\.accessibilityReduceMotion) private var reduceMotion

      var body: some View {
        configuration.label
          .font(.caption.bold())
          .lineLimit(1)
          .minimumScaleFactor(0.7)
          .padding(.vertical, 10)
          .frame(maxWidth: .infinity, minHeight: 56)
          .foregroundStyle(focused ? Color.black : Color.primary)
          .background {
            Capsule()
              .fill(focused ? Color.white : Color.primary.opacity(selected ? 0.2 : 0))
              .shadow(color: focused ? .black.opacity(0.28) : .clear, radius: 6, y: 3)
          }
          .overlay(alignment: .bottom) {
            if selected {
              Circle().frame(width: 6, height: 6).padding(.bottom, 3)
                .foregroundStyle(focused ? Color.black : Color.primary)
            }
          }
          .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.28)
          .scaleEffect(focused && !reduceMotion && !configuration.isPressed ? 1.05 : 1)
          .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: focused)
          .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
  }
}
