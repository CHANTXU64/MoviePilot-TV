import Combine
import Foundation

/// 「我的收藏」：当前账号在各媒体库里收藏的影片、季、单集和音乐，按收藏时间倒序。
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
  private let details = CoalescingCache<FavoriteTarget, MoviePilotMediaItem>(
    ttl: MoviePilotMediaClient.detailTTL, capacity: 48, renewsTTLOnAccess: false, cancelsAbandonedLoads: true)
  private var initialLoad: Task<Void, Never>?
  private var refreshTask: Task<Void, Never>?
  private var needsRefresh = false
  private var cancellables = Set<AnyCancellable>()

  /// 接口只能按页码读。取消收藏后服务器上后面的条目会前移，下一页要按服务器上的位置算。
  @MainActor
  private final class Position {
    nonisolated deinit {}
    /// 已读过的条目在服务器列表里占到第几条。
    var consumed = 0
    var removals = 0
    /// 重新加载后，之前发出的读取不能再改位置。
    var generation = 0
    var seenIDs = Set<FavoriteTarget>()
    var requestedAt = ContinuousClock.now

    func restart() {
      consumed = 0
      generation += 1
      seenIDs.removeAll()
    }

    func remove() {
      consumed = max(0, consumed - 1)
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
      cursorFetcher: { @MainActor [weak apiService] cursor in
        guard let apiService else { throw CancellationError() }
        let generation = position.generation
        var page = position.consumed / Self.pageSize + 1
        while true {
          let removals = position.removals
          let batch = try await apiService.fetchFavorites(page: page, count: Self.pageSize)
          guard !Task.isCancelled, position.generation == generation else { throw CancellationError() }
          // 尚未上屏的条目也可能被取消。重读前移后的这一页，不能只过滤卡片而跳过下一条。
          let favorites = apiService.sessionScope.favorites
          if batch.items.contains(where: { favorites.conflictsWithList($0.target, listed: true, requestedAt: batch.requestedAt) }) {
            page = position.consumed / Self.pageSize + 1
            continue
          }
          // 切换发行版后可能整页都是已撤下的库，不能让过滤后的空页终止分页。
          if batch.isFull && batch.items.isEmpty {
            page += 1
            continue
          }
          position.requestedAt = batch.requestedAt
          position.consumed = max(0, page * Self.pageSize - (position.removals - removals))
          return PaginatedBatch(items: batch.items, total: batch.isFull ? nil : cursor.offset + batch.items.count)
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
    coordinator.libraryDestinationsRemoved.map { _ in () }
      .merge(with: apiService.backendVersionChanges.map { _ in () },
        apiService.localMediaServerAvailabilityChanges,
        apiService.sessionInvalidationPublisher(for: apiService.sessionSnapshot()))
      .sink { [weak self] in self?.checkAvailability() }
      .store(in: &cancellables)
    checkAvailability()
  }

  private func checkAvailability() {
    guard !paginator.isRetired else { return }
    details.invalidateAll()
    guard apiService.canUseFavorites, !apiService.sessionScope.playbackCoordinator.favoriteServers.isEmpty else {
      refreshTask?.cancel()
      focusAfterRemoval = nil
      paginator.clear()
      paginator.retire()
      return
    }
    // 服务器变更后立即丢掉无权再看的本地内容，其他服务器的收藏照常浏览。
    let kept = paginator.items.filter { apiService.canListFavorite($0.target) }
    if kept.count != paginator.items.count { replaceItems(with: kept) }
    refresh()
  }

  // MARK: - 读取

  func loadInitialData() {
    guard !paginator.isRetired, initialLoad == nil else { return }
    initialLoad = paginator.startRefresh()
  }

  /// 被其他页面盖住时不自动重试；回到这一页、回到前台都重读一次。
  func setPageActive(_ active: Bool) {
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
    let consumed = position.consumed
    // 某一页在别处取消收藏后，后续每页都会前移。只读第一页和聚焦页无法确定下一页的起点。
    let pages = max(1, (consumed + Self.pageSize - 1) / Self.pageSize)
    do {
      var fresh: [MediaFavorite] = []
      var seen: [FavoriteTarget: ContinuousClock.Instant] = [:]
      var hasMore = false
      var end = 0
      var page = 0
      repeat {
        page += 1
        let batch = try await apiService.fetchFavorites(page: page, count: Self.pageSize)
        guard !Task.isCancelled, !paginator.isRetired, paginator.listIdentity == list else { return }
        guard position.removals == removals, consumed == position.consumed else {
          needsRefresh = true
          return
        }
        for item in batch.items {
          if seen.updateValue(batch.requestedAt, forKey: item.target) == nil { fresh.append(item) }
        }
        end = page * Self.pageSize
        hasMore = batch.isFull
      } while hasMore && (page < pages || fresh.isEmpty)
      guard !needsRefresh else { return }
      let removed: Set<FavoriteTarget> = hasMore ? [] : Set(paginator.items.map(\.target)).subtracting(seen.keys)
      if seen.contains(where: { favorites.conflictsWithList($0.key, listed: true, requestedAt: $0.value) })
        || removed.contains(where: { favorites.conflictsWithList($0, listed: false, requestedAt: started) }) {
        needsRefresh = true
        return
      }
      favorites.reconcileRemoved(removed, requestedAt: started)
      for (target, requestedAt) in seen { favorites.markListed(target, requestedAt: requestedAt) }
      position.seenIDs = Set(seen.keys)
      position.consumed = end
      if fresh != paginator.items || hasMore != paginator.hasMore || paginator.hasError {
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
    position.remove()
    let items = paginator.items.filter { $0.target != target }
    replaceItems(with: items)
    if items.isEmpty, paginator.hasMore { initialLoad = paginator.startRefresh() }
  }

  // MARK: - 单季和单集

  /// 卡片和面板共享短期读取。换服后，旧页面即使还在导航栈里也不能沿用旧详情。
  func detail(of target: FavoriteTarget) async throws -> MoviePilotMediaItem {
    guard !paginator.isRetired, apiService.canFavorite(target),
      let server = apiService.sessionScope.playbackCoordinator.favoriteServers.first(where: { $0.name == target.server })
    else { throw CancellationError() }
    let detail = try await apiService.sessionCachedValue(details, key: target) { [weak self] in
      guard let self, !self.paginator.isRetired, self.apiService.canBrowseLibrary(on: server) else { throw CancellationError() }
      return try await self.apiService.fetchFavoriteDetail(target)
    }
    guard !paginator.isRetired, apiService.canBrowseLibrary(on: server) else { throw CancellationError() }
    return detail
  }
}

extension MediaServerPlayItem {
  init(_ favorite: MediaFavorite) {
    let type: String? = switch favorite.kind {
    case .movie: "电影"
    case .series, .season, .episode: "电视剧"
    case .other: favorite.mediaType
    }
    self.init(
      id: favorite.target.itemID, title: favorite.title, subtitle: favorite.kind == .episode ? favorite.subtitle : favorite.year,
      type: type, image: favorite.image, link: favorite.link, use_cookies: favorite.useCookies.map { FlexibleBool($0) },
      server_type: favorite.serverType, item_id: FlexibleString(favorite.target.itemID), item_type: favorite.itemType,
      watchText: favorite.watchText, favorite: true, year: favorite.year, server: favorite.target.server)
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
