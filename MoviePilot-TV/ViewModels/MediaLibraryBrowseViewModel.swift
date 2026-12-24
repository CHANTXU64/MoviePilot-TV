import Combine
import Foundation

/// 一个库（或库里一个合集）的浏览页：排序、筛选、搜索和分页。
@MainActor
final class MediaLibraryBrowseViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 飞牛按「起点 ÷ 每页条数」算页码，每页条数固定，起点才总是它的整数倍。
  static let pageSize = 48

  let request: MediaLibraryBrowseRequest
  let paginator: Paginator<MediaServerPlayItem>
  @Published private(set) var options: MediaLibraryBrowseOptions
  @Published private(set) var keyword = ""
  @Published private(set) var filters = MediaServerFilterOptions()
  /// 最后聚焦的那张卡。看完回来时从它所在的那一页重读观看状态。
  var lastFocusedItemID: String?
  /// 看完的条目不再符合筛选、从列表里去掉之前发出：焦点从 `removed` 交给 `next`。
  let focusHandovers = PassthroughSubject<(removed: String, next: String), Never>()

  private let apiService: APIService
  private let reader: PageReader
  private var hasLoaded = false
  private var hasLoadedFilters = false
  private var isPageActive = false
  /// 已经不符合筛选的条目。页面被详情页盖着时先留着，回到这一页再去掉，焦点才交得出去。
  private var finishedItemID: String?
  private var watchStateTask: Task<Void, Never>?
  /// 已经提前读过编号的卡片，和读的时候服务器怎么连；连接方式变了全部重读。
  private var linkedCards: (server: PlaybackServer, ids: Set<String>)?
  private var cancellables = Set<AnyCancellable>()

  init(request: MediaLibraryBrowseRequest, apiService: APIService) {
    self.request = request
    self.apiService = apiService
    var options = MediaLibraryBrowseOptions()
    if request.collectionID != nil {
      // 合集里按上映先后排，系列电影从第一部开始。
      options.select(.releaseDate)
      options.isAscending = true
    } else if request.library.supportsFiltering {
      options = Self.savedOptions(apiService)[request.library.id] ?? options
    }
    self.options = options

    let reader = PageReader(query: Self.query(request, options: options, keyword: ""), library: request.library)
    self.reader = reader
    var seenIDs = Set<String>()
    paginator = Paginator<MediaServerPlayItem>(
      apiService: apiService,
      threshold: 24,
      cursorFetcher: { @MainActor cursor in try await reader.nextBatch(after: cursor.offset, using: apiService) },
      processor: { @MainActor items, newItems in
        let unique = newItems.filter { seenIDs.insert($0.id).inserted }
        items.append(contentsOf: unique)
        return !unique.isEmpty
      },
      imageWarmURLsProvider: { @MainActor [apiService] item in
        // 与卡片请求同一个地址，服务端才用得上。
        [apiService.getMediaServerPosterImageURL(
          image: item.image, useCookies: item.use_cookies?.value,
          cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth)].compactMap { $0 }
      },
      onReset: { @MainActor in
        seenIDs.removeAll()
        reader.restart()
      },
      onPageLoaded: { @MainActor items in
        apiService.accountData.collectSearchNames(items.map(\.title), tier: .discovery)
      }
    )
    // 网格在错误终态后由分页器按冷却补一次恢复检查。
    paginator.scheduledAutoRetryEnabled = true
    paginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    // 停止上报和进度写回发完后才发，从媒体服务器 App 回到前台时也发（见 `PlaybackCoordinator.watchStateUpdates`）。
    apiService.sessionScope.playbackCoordinator.watchStateUpdates
      .sink { [weak self] _ in
        guard let self else { return }
        watchStateTask?.cancel()
        watchStateTask = Task { [weak self] in await self?.refreshWatchState() }
      }
      .store(in: &cancellables)
  }

  /// 库本身才能搜索、排序和筛选；合集里的内容少，直接列出来。
  var supportsFiltering: Bool { request.collectionID == nil && request.library.supportsFiltering }
  var isFiltering: Bool { options.hasFilter || !keyword.isEmpty }
  /// 和刚打开、什么都没动过时不一样，可以重置。
  var canReset: Bool { !keyword.isEmpty || options != MediaLibraryBrowseOptions() }

  /// 「共 N 部」。Plex 筛选或搜索后给不出准确数量，不显示。
  var countText: String? {
    let library = request.library
    if isFiltering {
      guard library.reportsFilteredCount, !paginator.isFirstLoading else { return nil }
      return reader.totalCount.map(library.countText)
    }
    if request.collectionID != nil {
      return !paginator.hasMore && !paginator.hasError ? "\(paginator.items.count) 部" : nil
    }
    return library.info.itemCount.map(library.countText)
  }

  // MARK: - 读取

  /// 再次回到这一页时保留已加载的内容和位置。
  func loadInitialData() async {
    if !hasLoaded {
      hasLoaded = true
      paginator.startRefresh()
    }
    await loadFilters()
  }

  /// 提前读好海报按下做什么（见 `HomeViewModel.loadLibraryLinks`），一次一页。列表变长时重新开始，先读用户正看着的最后一页。
  func loadLibraryLinks(using home: HomeViewModel, on server: PlaybackServer?) async {
    guard let server else { return }
    if linkedCards?.server != server { linkedCards = (server, []) }
    var unread = paginator.items.filter { linkedCards?.ids.contains($0.id) != true }
    while !unread.isEmpty {
      let page = Array(unread.suffix(Self.pageSize))
      unread.removeLast(page.count)
      await home.loadLibraryLinks(for: page, on: server)
      guard !Task.isCancelled else { return }
      linkedCards?.ids.formUnion(page.map(\.id))
    }
  }

  /// 页面可见性：被详情页覆盖或出栈时关掉定时恢复检查。
  func setPageActive(_ active: Bool) {
    isPageActive = active
    paginator.isAutoRetryWakeUpAllowed = active
    removeFinishedItem()
  }

  /// 看完回来只重读最后聚焦的那张卡所在的一页，就地换掉角标，不动位置；读不到时保留原样。
  private func refreshWatchState() async {
    guard let id = lastFocusedItemID else { return }
    let list = paginator.listIdentity
    do {
      guard let page = try await reader.reloadPage(containing: id, using: apiService),
        !Task.isCancelled, paginator.listIdentity == list
      else { return }
      reader.totalCount = page.totalCount
      let fresh = Dictionary(
        page.items.compactMap { MediaServerPlayItem($0, in: request.library.info) }.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first })
      paginator.reviseItems { fresh[$0.id] ?? $0 }
      if options.watchState != nil, fresh[id] == nil {
        finishedItemID = id
        removeFinishedItem()
      }
    } catch is CancellationError {
      return
    } catch {
      Logger.warning("刷新媒体库 \(request.library.name) 的观看状态失败: \(error)")
    }
  }

  private func removeFinishedItem() {
    guard isPageActive, let id = finishedItemID else { return }
    finishedItemID = nil
    let ids = paginator.items.map(\.id)
    guard ids.contains(id) else { return }
    if let next = HomeRowFocus.neighbor(of: id, from: ids, in: ids.filter { $0 != id }) {
      focusHandovers.send((removed: id, next: next))
    }
    reader.itemRemoved(id)
    paginator.reviseItems { $0.id == id ? nil : $0 }
  }

  /// 读不到时不显示风格和年份，不影响海报墙；下次回到这一页再试。后端读不到媒体服务器时回的也是空表。
  private func loadFilters() async {
    guard supportsFiltering, !hasLoadedFilters else { return }
    let library = request.library
    do {
      filters = try await apiService.fetchMediaServerFilters(server: library.server.name, libraryID: library.info.id)
      hasLoadedFilters = filters != MediaServerFilterOptions()
    } catch is CancellationError {
      return
    } catch {
      Logger.warning("读取媒体库 \(library.name) 的筛选项失败: \(error)")
    }
  }

  // MARK: - 条件

  func select(sort: MediaLibraryBrowseOptions.Sort) { update { $0.select(sort) } }
  func toggleDirection() { update { $0.isAscending.toggle() } }
  func select(genre: String?) { update { $0.genre = genre } }
  func select(year: Int?) { update { $0.year = year } }
  func select(watchState: MediaLibraryBrowseOptions.WatchState?) { update { $0.watchState = watchState } }

  func search(_ text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text != keyword else { return }
    keyword = text
    reload()
  }

  func reset() {
    guard canReset else { return }
    keyword = ""
    options = MediaLibraryBrowseOptions()
    saveOptions()
    reload()
  }

  private func update(_ change: (inout MediaLibraryBrowseOptions) -> Void) {
    var updated = options
    change(&updated)
    guard updated != options else { return }
    options = updated
    saveOptions()
    reload()
  }

  private func reload() {
    reader.query = Self.query(request, options: options, keyword: keyword)
    paginator.startRefresh()
  }

  private static func query(
    _ request: MediaLibraryBrowseRequest, options: MediaLibraryBrowseOptions, keyword: String
  ) -> MediaServerBrowseQuery {
    MediaServerBrowseQuery(
      server: request.library.server.name, libraryID: request.library.info.id, parentID: request.collectionID,
      itemTypes: request.collectionID == nil ? request.library.itemTypes : nil,
      options: options, keyword: keyword.nilIfBlank, limit: pageSize)
  }

  // MARK: - 记住条件

  private static func savedOptions(_ apiService: APIService) -> [String: MediaLibraryBrowseOptions] {
    apiService.accountData.decoded([String: MediaLibraryBrowseOptions].self, for: .mediaLibraryBrowse) ?? [:]
  }

  private func saveOptions() {
    var saved = Self.savedOptions(apiService)
    saved[request.library.id] = options == MediaLibraryBrowseOptions() ? nil : options
    apiService.accountData.save(saved, for: .mediaLibraryBrowse)
  }
}

/// 按服务端给的位置一页页往后读。服务端会去掉一部分条目，不能按已显示的条数推算下一页。
@MainActor
private final class PageReader {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 一次最多连续跳过几页没有影片的内容，防止服务端一直说还有下一页。
  private static let maxPagesPerBatch = 5

  var query: MediaServerBrowseQuery
  private let library: MediaLibrary
  var totalCount: Int?
  /// 每个条目所在的那一页从哪里开始。
  private var pageStarts: [String: Int] = [:]

  init(query: MediaServerBrowseQuery, library: MediaLibrary) {
    self.query = query
    self.library = library
  }

  func restart() {
    query.startIndex = 0
    totalCount = nil
    pageStarts = [:]
  }

  /// 重读某个条目所在的那一页，不影响接着往后读的位置。
  func reloadPage(containing id: String, using api: APIService) async throws -> MediaServerBrowsePage? {
    guard let start = pageStarts[id] else { return nil }
    var query = query
    query.startIndex = start
    return try await api.browseMediaServer(query)
  }

  /// 服务器的列表里少了一个条目，后面的整体前移一位；不跟着退，下一页会漏掉一个。
  func itemRemoved(_ id: String) {
    guard let start = pageStarts.removeValue(forKey: id) else { return }
    query.startIndex = max(0, query.startIndex - 1)
    pageStarts = pageStarts.mapValues { $0 > start ? $0 - 1 : $0 }
  }

  /// `loadedCount` 是此前各批返回的条数，用来告诉分页器这一批之后已经到底。
  func nextBatch(after loadedCount: Int, using api: APIService) async throws -> PaginatedBatch<MediaServerPlayItem> {
    for _ in 0..<Self.maxPagesPerBatch {
      let start = query.startIndex
      let page = try await api.browseMediaServer(query)
      // 条件变了以后，旧请求的结果不能推进新列表的位置。
      try Task.checkCancellation()
      totalCount = page.totalCount
      query.startIndex = max(page.nextStartIndex ?? 0, query.startIndex + query.limit)
      let items = page.items.compactMap { MediaServerPlayItem($0, in: library.info) }
      for item in items where pageStarts[item.id] == nil { pageStarts[item.id] = start }
      if !page.hasMore { return PaginatedBatch(items: items, total: loadedCount + items.count) }
      // 整页都不是影片时接着往后读，空批会被当成到底。
      if !items.isEmpty { return PaginatedBatch(items: items) }
    }
    return PaginatedBatch(items: [])
  }
}
