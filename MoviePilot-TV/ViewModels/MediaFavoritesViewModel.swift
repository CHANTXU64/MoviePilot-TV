import Combine
import Foundation

/// 「我的收藏」：当前账号在所选媒体库里收藏的影片、季、单集和音乐。
@MainActor
final class MediaFavoritesViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit { refreshTask?.cancel() }

  static let pageSize = 48

  let paginator: Paginator<MediaFavorite>
  /// 焦点所在的卡片被移走时，接着聚焦的那一张。
  @Published var focusAfterRemoval: String?
  var lastFocusedItemID: String?

  private let apiService: APIService
  private let favorites: MediaFavorites
  private let position: Position
  private var initialLoad: Task<Void, Never>?
  private var refreshTask: Task<Void, Never>?
  private var needsRefresh = false
  private var pageActive = true
  private var cancellables = Set<AnyCancellable>()

  /// 接口只能按页码读。取消收藏后服务器上后面的条目会前移，下一页要按服务器上的位置算。
  @MainActor
  private final class Position {
    nonisolated deinit {}
    var cursor = MediaFavoriteCursor()
    var selection: Set<String>?
    var pageSize: Int {
      max(1, MediaFavoritesViewModel.pageSize / max(1, selection?.count ?? 1))
    }
    var removals = 0
    /// 重新加载后，之前发出的读取不能再改位置。
    var generation = 0
    var seenIDs = Set<FavoriteTarget>()
    var requestedAt = ContinuousClock.now

    func restart() {
      cursor = MediaFavoriteCursor()
      generation += 1
      seenIDs.removeAll()
    }

    // 正在请求时目录可能新增来源，回包时再核对，避免把缺少新来源的一页当作末页。
    func missedSource(in batch: MediaFavoritePage, api: APIService) -> Bool {
      selection != nil && !batch.next.covers(api.sessionScope.playbackCoordinator.favoriteServers)
    }

    func remove(_ target: FavoriteTarget) {
      cursor.remove(from: selection == nil ? nil : target.server)
      removals += 1
    }
  }

  init(apiService: APIService) {
    self.apiService = apiService
    favorites = apiService.sessionScope.favorites
    let position = Position()
    self.position = position
    paginator = Paginator<MediaFavorite>(
      apiService: apiService,
      threshold: 24,
      cursorFetcher: { @MainActor [weak apiService] _ in
        guard let apiService else { throw CancellationError() }
        let generation = position.generation
        var next = position.cursor
        while true {
          let removals = position.removals
          let batch = try await apiService.fetchFavorites(cursor: next, count: position.pageSize)
          guard !Task.isCancelled, position.generation == generation else { throw CancellationError() }
          // 删除已显示的条目可能让下一张卡移到上一页。无法确定服务端在删除前还是删除后取数，
          // 位置变化或回包与较新的收藏状态冲突时，都从当前已消费的位置重新取。
          let favorites = apiService.sessionScope.favorites
          if position.removals != removals || position.missedSource(in: batch, api: apiService) || batch.items.contains(where: {
            favorites.conflictsWithList($0.target, listed: true, requestedAt: batch.requestedAt)
          }) {
            next = position.cursor
            continue
          }
          // 切换发行版后可能整页都是已撤下的库，不能让过滤后的空页终止分页。
          next = batch.next
          if batch.isFull && batch.items.isEmpty { continue }
          position.requestedAt = batch.requestedAt
          position.cursor = next
          return PaginatedBatch(items: batch.items, hasMore: batch.isFull)
        }
      },
      processor: { @MainActor items, newItems in
        let unique = newItems.filter { position.seenIDs.insert($0.target).inserted }
        items.append(contentsOf: unique)
        return !unique.isEmpty
      },
      imageWarmURLsProvider: { @MainActor [weak apiService] item in
        [apiService?.getMediaServerPosterImageURL(
          image: item.image, useCookies: item.useCookies, cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth)]
          .compactMap { $0 }
      },
      onReset: { @MainActor in position.restart() },
      onPageLoaded: { @MainActor [weak apiService] items in
        guard let favorites = apiService?.sessionScope.favorites else { return }
        for item in items { favorites.markListed(item.target, requestedAt: position.requestedAt) }
      }
    )
    paginator.scheduledAutoRetryEnabled = true
    paginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    favorites.changes
      .sink { [weak self] change in
        guard let self else { return }
        if change.isFavorite {
          self.refresh()
        } else {
          self.remove(change.target)
        }
      }
      .store(in: &cancellables)
    let coordinator = apiService.sessionScope.playbackCoordinator
    coordinator.watchStateUpdates
      .sink { [weak self] _ in self?.refresh() }
      .store(in: &cancellables)
    // 部分服务器恢复时列表始终非空。只处理新增来源，移除和选择变更走下面的通知。
    var previousServers = Set(coordinator.favoriteServers)
    coordinator.libraryCatalogChanges
      .sink { [weak self, weak coordinator] in
        guard let self, let coordinator else { return }
        let current = Set(coordinator.favoriteServers)
        defer { previousServers = current }
        guard !current.isSubset(of: previousServers), self.pageActive, self.position.selection != nil,
          self.position.selection == self.apiService.accountData.selectedMediaServers,
          !self.paginator.isFirstLoading, self.refreshTask == nil else { return }
        self.refresh()
      }
      .store(in: &cancellables)
    coordinator.libraryDestinationsRemoved
      // 选择变更先撤下目标，随后统一发可用性通知。只在这里处理仍被选择的服务器变更。
      .filter { [weak apiService] removed in removed.contains { apiService?.usesMediaServer($0.name) == true } }
      .map { _ in () }
      .merge(with: apiService.backendVersionChanges.map { _ in () },
        apiService.mediaServerAvailabilityChanges,
        apiService.sessionInvalidationPublisher(for: apiService.sessionSnapshot()))
      .sink { [weak self] in self?.checkAvailability() }
      .store(in: &cancellables)
    checkAvailability()
  }

  private func checkAvailability() {
    guard !paginator.isRetired else { return }
    let selection = apiService.accountData.selectedMediaServers
    // 只有失去收藏能力才永久结束。手动全关、已选服务器暂不可用都可以在当前页面恢复。
    guard apiService.canUseFavorites else {
      refreshTask?.cancel()
      focusAfterRemoval = nil
      paginator.clear()
      paginator.retire()
      return
    }
    // 选择改变后，跨库汇总与分服务器读取不能沿用彼此的页码。
    if position.selection != selection {
      position.selection = selection
      if initialLoad != nil {
        refreshTask?.cancel()
        refreshTask = nil
        needsRefresh = false
        focusAfterRemoval = nil
        if pageActive {
          initialLoad = paginator.startRefresh()
        } else {
          paginator.clear()
          initialLoad = nil
        }
      }
      return
    }
    // 服务器变更后立即丢掉无权再看的本地内容，其他服务器的收藏照常浏览。
    let kept = paginator.items.filter { apiService.canListFavorite($0.target) }
    if kept.count != paginator.items.count { replaceItems(with: kept) }
    refresh()
  }

  #if TESTING
    func waitForRefreshForTesting() async {
      await initialLoad?.value
      await refreshTask?.value
    }
  #endif

  // MARK: - 读取

  func loadInitialData() {
    guard !paginator.isRetired, initialLoad == nil else { return }
    initialLoad = paginator.startRefresh()
  }

  /// 被其他页面盖住时不自动重试；回到这一页、回到前台都重读一次。
  func setPageActive(_ active: Bool) {
    pageActive = active
    paginator.isAutoRetryWakeUpAllowed = active
    guard active else { return }
    if initialLoad == nil { loadInitialData() } else { refresh() }
  }

  /// 列表没变时只更新观看状态，不打断浏览。
  func refresh() {
    guard initialLoad != nil, !paginator.isRetired else { return }
    needsRefresh = true
    guard refreshTask == nil else { return }
    refreshTask = Task { [weak self] in
      await self?.initialLoad?.value
      while !Task.isCancelled, self?.needsRefresh == true {
        self?.needsRefresh = false
        await self?.reloadShownPages()
      }
      if !Task.isCancelled { self?.refreshTask = nil }
    }
  }

  private func reloadShownPages() async {
    guard !paginator.isRetired, !paginator.isFirstLoading, !paginator.hasError || !paginator.items.isEmpty else { return }
    let list = paginator.listIdentity
    // 存在以各页发出时间为准，缺失要从整轮开始算。
    let started = ContinuousClock.now
    let removals = position.removals
    let original = position.cursor
    // 某一页在别处取消收藏后，后续每页都会前移。只读第一页和聚焦页无法确定下一页的起点。
    let pages = original.pagesRead(count: position.pageSize)
    do {
      var fresh: [MediaFavorite] = []
      var seen: [FavoriteTarget: ContinuousClock.Instant] = [:]
      var hasMore = false
      var next = MediaFavoriteCursor()
      var page = 0
      repeat {
        page += 1
        let batch = try await apiService.fetchFavorites(cursor: next, count: position.pageSize)
        guard !Task.isCancelled, !paginator.isRetired, paginator.listIdentity == list else { return }
        guard position.removals == removals, original == position.cursor,
          !position.missedSource(in: batch, api: apiService) else {
          needsRefresh = true
          return
        }
        for item in batch.items {
          if seen.updateValue(batch.requestedAt, forKey: item.target) == nil { fresh.append(item) }
        }
        next = batch.next
        hasMore = batch.isFull
      } while hasMore && (page < pages || fresh.isEmpty)
      guard !needsRefresh else { return }
      // 每台读完的服务器都能独立确认哪些收藏已被移除。
      let removed = Set(paginator.items.map(\.target).filter {
        next.finished.contains(position.selection == nil ? nil : $0.server) && seen[$0] == nil
      })
      if seen.contains(where: { favorites.conflictsWithList($0.key, listed: true, requestedAt: $0.value) })
        || removed.contains(where: { favorites.conflictsWithList($0, listed: false, requestedAt: started) }) {
        needsRefresh = true
        return
      }
      favorites.reconcileRemoved(removed, requestedAt: started)
      for (target, requestedAt) in seen { favorites.markListed(target, requestedAt: requestedAt) }
      position.seenIDs = Set(seen.keys)
      position.cursor = next
      let unchanged = fresh.elementsEqual(paginator.items) { $0 == $1 && $0.target.requestID == $1.target.requestID }
      if !unchanged || hasMore != paginator.hasMore || paginator.hasError {
        replaceItems(with: fresh, hasMore: hasMore)
      }
    } catch is CancellationError {
      return
    } catch {
      Logger.warning("刷新收藏失败: \(APIError.diagnosticCategory(error))")
    }
  }

  private func replaceItems(with items: [MediaFavorite], hasMore: Bool? = nil) {
    let old = paginator.items.map(\.id)
    let next = HomeRowFocus.neighbor(of: lastFocusedItemID, from: old, in: items.map(\.id))
    paginator.replaceItems(with: items, hasMore: hasMore)
    if let next { focusAfterRemoval = next }
  }

  // MARK: - 取消收藏

  /// 返回要提示的失败原因。成功后由 `changes` 移走卡片。
  func removeFavorite(_ item: MediaFavorite) async -> String? {
    guard !paginator.isRetired, apiService.canFavorite(item.target) else { return nil }
    do {
      try await favorites.set(false, for: item.target)
      return nil
    } catch is CancellationError {
      return nil
    } catch {
      return MediaFavorites.failureText(error, isFavorite: false)
    }
  }

  private func remove(_ target: FavoriteTarget) {
    // 编号仍留在 `seenIDs`：取消之前发出的读取可能还带着它，不能重新加回来。
    guard paginator.items.contains(where: { $0.target == target }) else { return }
    position.remove(target)
    let items = paginator.items.filter { $0.target != target }
    replaceItems(with: items)
    if items.isEmpty, paginator.hasMore { initialLoad = paginator.startRefresh() }
  }

  // MARK: - 单季和单集

  func detail(of target: FavoriteTarget, forNavigation: Bool = false) async throws -> MoviePilotMediaItem {
    guard !paginator.isRetired else { throw CancellationError() }
    let detail = try await favorites.detail(of: target, forNavigation: forNavigation)
    guard !paginator.isRetired else { throw CancellationError() }
    return detail
  }
}

extension MediaServerPlayItem {
  init(_ favorite: MediaFavorite) {
    let type: String? = switch favorite.kind {
    case .movie: "电影"
    case .video: "视频"
    case .series, .season, .episode: "电视剧"
    case .other: favorite.mediaType
    }
    self.init(
      id: favorite.target.itemID, title: favorite.title, subtitle: favorite.kind == .episode ? favorite.subtitle : favorite.year,
      type: type, image: favorite.image, link: favorite.link, use_cookies: favorite.useCookies.map { FlexibleBool($0) },
      server_type: favorite.serverType, item_id: FlexibleString(favorite.target.itemID), item_type: favorite.itemType,
      watchText: favorite.watchText, favorite: true, year: favorite.year, server: favorite.target.server)
    played = favorite.playedFlag
    needsSeriesTitle = favorite.kind == .episode || favorite.kind == .season
  }

  /// 收藏的单季所属的整剧。
  init?(seriesOf season: MoviePilotMediaItem) {
    guard season.item_type.lowercased() == "season", let number = season.season_number, number >= 0,
      let id = season.series_id?.nilIfBlank, let title = season.series_name?.nilIfBlank else { return nil }
    self.init(
      id: id, title: title, type: "电视剧", server_type: season.server_type.map { MediaServerType(rawValue: $0.lowercased()) },
      item_id: FlexibleString(id), item_type: "Series", server: season.server)
  }
}
