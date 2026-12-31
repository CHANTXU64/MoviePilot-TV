import SwiftUI

/// 「我的收藏」：和媒体库浏览页一样的海报墙，没有排序和筛选。
/// 电影、整剧和单季打开详情页，单集弹出小面板，长按可以取消收藏。
struct MediaFavoritesView: View {
  @ObservedObject private var apiService: APIService
  @ObservedObject private var imageLifecycle: PageImageLifecycle
  @EnvironmentObject private var homeViewModel: HomeViewModel
  @EnvironmentObject private var mediaActionHandler: MediaActionHandler
  @EnvironmentObject private var notificationManager: NotificationManager
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var viewModel: MediaFavoritesViewModel

  @State private var focusOwnerID = UUID()
  /// 播放结束后等着写回起播那张卡的焦点。
  @State private var focusRestore = PlaybackFocusRestore<String>()
  @State private var episode: MediaFavorite?
  /// 单集面板关掉后再起播，播放界面不能盖在还没关掉的面板上。
  @State private var afterEpisodeDismiss: (() -> Void)?
  /// 本页 body 不读这个焦点值，焦点移动时不会让整面墙重新求值。
  @FocusState private var focusedItemID: String?

  init(apiService: APIService, imageLifecycle: PageImageLifecycle) {
    self.apiService = apiService
    self.imageLifecycle = imageLifecycle
    _viewModel = StateObject(wrappedValue: MediaFavoritesViewModel(apiService: apiService))
  }

  private func source(of item: MediaFavorite) -> MediaLibraryServer? {
    guard apiService.canFavorite(item.target) else { return nil }
    return homeViewModel.mediaLibraryServers.first { $0.name == item.target.server && apiService.canBrowseLibrary(on: $0) }
  }

  var body: some View {
    let paginator = viewModel.paginator
    let itemIDs = paginator.items.map(\.id)
    let servers = homeViewModel.mediaLibraryServers.compactMap { homeViewModel.playableServer(for: $0) }
    PosterGrid(
      imageLifecycle: imageLifecycle,
      listIdentity: paginator.listIdentity,
      items: paginator.items,
      isLoading: paginator.isFirstLoading,
      isLoadingMore: paginator.isLoadingMore,
      hasError: paginator.hasError,
      failureReason: paginator.loadFailureReason,
      emptyText: paginator.isRetired ? "媒体库已变更或不可用，请返回后重新打开" : "暂无收藏",
      onRetry: { paginator.startRetryAfterError() },
      onLoadMore: { paginator.startLoadMoreOrRetryAfterError($0) },
      onFocused: { item, _ in viewModel.lastFocusedItemID = item.id },
      header: { EmptyView() },
      card: { item, index, onFocus in
        card(item, index: index, onFocus: onFocus)
          .focused($focusedItemID, equals: item.id)
      }
    )
    .background(GridPlaybackFocusReturn(
      restore: $focusRestore, focusedItemID: $focusedItemID, ownerID: focusOwnerID, itemIDs: itemIDs))
    .background {
      if episode == nil {
        GridCardFocusRequest(target: $viewModel.focusAfterRemoval, focusedItemID: $focusedItemID)
      }
    }
    .task(id: LinkLoad(servers: servers, itemIDs: itemIDs)) {
      let grouped = Dictionary(grouping: paginator.items.filter { $0.kind == .movie || $0.kind == .series }) { $0.target.server }
      for server in servers {
        guard !Task.isCancelled else { return }
        if let items = grouped[server.name] {
          let source = MediaLibraryServer(name: server.name, destination: server.destination)
          await homeViewModel.loadLibraryLinks(
            for: items.map { MediaServerPlayItem($0) }, on: server, library: MediaLibrary(server: source, info: .favorites))
        }
      }
    }
    .onAppear { viewModel.setPageActive(true) }
    .onDisappear { viewModel.setPageActive(false) }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active, imageLifecycle.phase == .active { viewModel.refresh() }
    }
    .onReceive(apiService.navigationResets) { _ in
      afterEpisodeDismiss = nil
      episode = nil
    }
    .onChange(of: homeViewModel.mediaLibraryServers) { _, _ in
      if let episode, source(of: episode) == nil {
        afterEpisodeDismiss = nil
        self.episode = nil
      }
    }
    .onChange(of: paginator.isRetired) { _, retired in
      guard retired else { return }
      afterEpisodeDismiss = nil
      episode = nil
    }
    .sheet(item: $episode, onDismiss: {
      let action = afterEpisodeDismiss
      afterEpisodeDismiss = nil
      action?()
    }) { item in
      let target = playbackTarget(of: item)
      FavoriteEpisodeSheet(
        viewModel: viewModel, favorites: apiService.sessionScope.favorites, favorite: item,
        watchMarks: apiService.sessionScope.watchMarks,
        onPlay: target.map { target in
          {
            afterEpisodeDismiss = { play(target, returningTo: item.id) }
            episode = nil
          }
        })
    }
  }

  private struct LinkLoad: Equatable {
    let servers: [PlaybackServer]
    let itemIDs: [String]
  }

  // MARK: - 卡片

  @ViewBuilder
  private func card(_ item: MediaFavorite, index: Int, onFocus: @escaping (Bool) -> Void) -> some View {
    if let server = source(of: item), item.kind == .movie || item.kind == .series {
      MediaLibraryGridCard(
        viewModel: homeViewModel,
        item: MediaServerPlayItem(item),
        library: MediaLibrary(server: server, info: .favorites),
        listIdentity: viewModel.paginator.listIdentity,
        itemIndex: index,
        itemCount: viewModel.paginator.items.count,
        imageConfigurationIdentity: apiService.imageConfigurationIdentity,
        pagePhase: imageLifecycle.phase,
        onPlay: { play($0, returningTo: item.id) },
        onRemoveFavorite: { removeFavorite(item) },
        onFocus: onFocus
      )
      .equatable()
    } else {
      FavoriteItemCard(
        viewModel: viewModel, item: item, showsServer: homeViewModel.mediaLibraryServers.count > 1,
        action: {
          guard source(of: item) != nil else {
            notificationManager.show(message: "媒体服务器「\(item.target.server)」不可用", type: .info)
            return
          }
          switch item.kind {
          case .season: openSeason(item)
          case .episode: episode = item
          default: notificationManager.show(message: "暂不支持在电视上打开这类内容", type: .info)
          }
        },
        onRemoveFavorite: { removeFavorite(item) },
        onFocus: onFocus)
    }
  }

  private func removeFavorite(_ item: MediaFavorite) {
    Task {
      guard let problem = await viewModel.removeFavorite(item) else { return }
      notificationManager.show(message: problem, type: .error)
    }
  }

  /// 打开整剧的详情页，剧集一行直接选到这一季。
  private func openSeason(_ item: MediaFavorite) {
    guard let server = source(of: item) else { return }
    let navigationSource = navigationCoordinator.sourceToken()
    let actionSource = MediaActionSource(coordinator: navigationCoordinator, token: navigationSource)
    Task {
      let season: MoviePilotMediaItem
      do {
        season = try await viewModel.detail(of: item.target, forNavigation: true)
      } catch is CancellationError {
        return
      } catch {
        guard navigationCoordinator.isCurrent(navigationSource) else { return }
        notificationManager.show(
          message: APIError.readFailureText(error, fallback: "读取这一季的信息失败，请稍后重试"), type: .error)
        return
      }
      guard source(of: item) == server, !viewModel.paginator.isRetired, navigationCoordinator.isCurrent(navigationSource) else { return }
      guard let series = MediaServerPlayItem(seriesOf: season) else {
        notificationManager.show(message: "没有找到这一季所属的剧集", type: .error)
        return
      }
      switch await homeViewModel.cardDestination(
        for: series, server: server.name, origin: server.destination,
        using: mediaActionHandler, source: actionSource)
      {
      case .detail(var target):
        guard !viewModel.paginator.isRetired, source(of: item) == server else { return }
        target.tmdbSeasonHint = season.season_number
        let poster = item.image.map {
          MediaDetailEntryPosterSource.mediaServer(
            image: $0, useCookies: item.useCookies, cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth)
        }
        navigationCoordinator.push(
          target, loadingPosterURL: poster?.resolveURLs(using: apiService).first,
          sourcePosterSources: [poster].compactMap { $0 }, ifCurrent: navigationSource)
      case .play, .libraryMovie:
        guard navigationCoordinator.isCurrent(navigationSource) else { return }
        // 整剧起播可能跳到别的季，不能代替用户点选的单季。
        notificationManager.show(message: "无法打开这一季的剧集详情", type: .info)
      case nil:
        break
      }
    }
  }

  // MARK: - 播放

  private func playbackTarget(of episode: MediaFavorite) -> PlaybackTarget? {
    guard let server = source(of: episode) else { return nil }
    return homeViewModel.libraryPlaybackTarget(
      for: MediaServerPlayItem(episode), server: server.name, destination: server.destination)
  }

  private func play(_ target: PlaybackTarget, returningTo itemID: String) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    guard !viewModel.paginator.isRetired, (try? coordinator.checkLibraryTarget(target)) != nil else { return }
    playbackFocusHandoff.play(returningTo: .homeMedia(ownerID: focusOwnerID, itemID: itemID), on: coordinator) {
      coordinator.play(target)
    }
  }
}

/// 列表变化或面板关闭后，把焦点交给指定海报。单独观察焦点，避免网格随焦点移动反复求值。
struct GridCardFocusRequest: View {
  @Binding var target: String?
  @FocusState.Binding var focusedItemID: String?

  var body: some View {
    Color.clear.background(PresentationReadyAction(
      isEnabled: target != nil,
      requiresNavigationTop: true,
      contentFocusMatches: target != nil && focusedItemID == target,
      onContentFocus: { target = nil },
      maximumAttempts: 30,
      onAttemptsExhausted: { target = nil }
    ) {
      guard let target else { return }
      // 值没变时 SwiftUI 不会重新请求焦点：先清空，下一帧再写回。
      focusedItemID = focusedItemID == target ? nil : target
    })
  }
}

/// 单季、单集和音乐的收藏卡片。它们不是独立的影片，不按标题识别。
private struct FavoriteItemCard: View {
  @EnvironmentObject private var apiService: APIService
  let viewModel: MediaFavoritesViewModel
  let item: MediaFavorite
  let showsServer: Bool
  let action: () -> Void
  let onRemoveFavorite: () -> Void
  let onFocus: (Bool) -> Void

  /// 列表里的单季只有季名，剧名要另外读。
  @State private var seriesName: String?

  private var title: String {
    switch item.kind {
    case .season: item.seasonTitle(seriesName: seriesName)
    case .episode: item.cardTitle
    default: item.title
    }
  }

  var body: some View {
    MediaCard(
      title: title,
      posterUrl: apiService.getMediaServerPosterImageURL(
        image: item.image, useCookies: item.useCookies, cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth),
      typeText: item.mediaType,
      bottomLeftText: item.watchText,
      bottomLeftSecondaryText: showsServer ? item.target.server : nil,
      action: action,
      onFocus: onFocus
    )
    .task(id: item.target.requestID) {
      guard item.kind == .season else { return }
      let name = try? await viewModel.detail(of: item.target).series_name?.nilIfBlank
      if !Task.isCancelled { seriesName = name }
    }
    .accessibilityValue(item.watchText ?? "")
    .compositingGroup()
    .contextMenu { RemoveFavoriteButton(action: onRemoveFavorite) }
  }
}

/// 收藏页卡片长按菜单里的「取消收藏」。
struct RemoveFavoriteButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label("取消收藏", systemImage: AppSymbol.unfavorite)
    }
  }
}

/// 收藏的单集：左栏是剧名、季集号、时长和播出日期，下面是播放和收藏；右栏是简介。
struct FavoriteEpisodeSheet: View {
  @Environment(\.dismiss) private var dismiss
  let viewModel: MediaFavoritesViewModel
  let favorites: MediaFavorites
  let favorite: MediaFavorite
  var watchMarks: ManualWatchMarks?
  /// 不能在应用内播放时为 nil，没有播放按钮。
  let onPlay: (() -> Void)?

  @State private var detail: MoviePilotMediaItem?
  @State private var failed = false
  @FocusState private var focusesPlay: Bool
  @FocusState private var focusesFavorite: Bool

  private var canPlay: Bool { onPlay != nil && favorites.status(of: favorite.target) != .missing }

  var body: some View {
    ReadingSheet(
      title: favorite.title.nilIfBlank ?? favorite.subtitle, blocks: blocks, focusesBodyByDefault: false, size: .compact
    ) {
      sidebar
    }
    .defaultFocus(canPlay ? $focusesPlay : $focusesFavorite, true)
    .onChange(of: canPlay) { _, playable in
      if !playable { focusesFavorite = true }
    }
    .onChange(of: favorites.status(of: favorite.target)) { previous, current in
      if previous == .missing, current == .known(false) { dismiss() }
    }
    .task {
      do {
        let item = try await viewModel.detail(of: favorite.target)
        guard item.item_type.lowercased() == "episode" else { throw APIError.invalidResponse("收藏条目不是单集") }
        detail = item
      } catch {
        if !(error is CancellationError) { failed = true }
      }
    }
  }

  private var blocks: [ReadingBlock] {
    guard let detail else {
      return [ReadingBlock(failed ? "简介加载失败" : "正在读取简介", style: .secondary)]
    }
    guard let overview = detail.overview?.nilIfBlank else { return [ReadingBlock("暂无简介", style: .secondary)] }
    return ReadingSheetLayout.paragraphs(AttributedString(overview)).map { ReadingBlock($0) }
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 24) {
        if let title = detail?.series_name?.nilIfBlank ?? favorite.subtitle {
          Text(title)
            .font(.headline)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
        if let detail { info(detail) }
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 24)
      VStack(spacing: 20) {
        if let onPlay, canPlay {
          SheetActionButton(
            title: "播放", systemImage: AppSymbol.play, loadingTitle: "", isLoading: false, focus: $focusesPlay,
            action: onPlay)
        }
        SheetFavoriteButton(
          favorites: favorites, itemID: favorite.target, target: "这一集", allowsRemovingMissing: true,
          focus: $focusesFavorite)
        if let watchMarks, let detail, favorites.status(of: favorite.target) != .missing,
          let target = WatchMarkTarget.favoriteEpisode(favorite.target, detail: detail) {
          WatchMarkButton(marks: watchMarks, target: target)
        }
      }
    }
  }

  private func info(_ detail: MoviePilotMediaItem) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      if let season = detail.season_number, let episode = detail.episode_number {
        SheetInfoTag(systemImage: AppSymbol.season, text: "第 \(season) 季第 \(episode) 集")
      }
      if let date = detail.premiere_date?.nilIfBlank {
        SheetInfoTag(systemImage: AppSymbol.time, text: String(date.prefix(10)))
      }
      if let duration = detail.duration_ms, duration >= 60_000, duration < Double(Int.max) {
        SheetInfoTag(systemImage: AppSymbol.duration, text: "\(Int((duration / 60_000).rounded())) 分钟")
      }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .monospacedDigit()
  }
}
