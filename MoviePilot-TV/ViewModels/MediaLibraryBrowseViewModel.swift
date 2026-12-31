import Combine
import Foundation

/// 一个库（或库里一个合集）的浏览页：排序、筛选、搜索和分页。
@MainActor
final class MediaLibraryBrowseViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit { watchStateTask?.cancel() }

  /// 每页条数固定，只能按页码读的服务器（见 `MediaLibrary.readsWholePages`）才翻得对。
  static let pageSize = 48

  let request: MediaLibraryBrowseRequest
  let paginator: Paginator<MediaServerPlayItem>
  @Published private(set) var options: MediaLibraryBrowseOptions
  @Published private(set) var keyword = ""
  /// 本次浏览的起点。后面的条目沿用媒体服务器的排序，不按字母过滤。
  @Published private(set) var startingLetter: String?
  /// 仅在本页复用当前排序和筛选下的索引，换起点不影响它。
  @Published private(set) var nameIndex: MediaLibraryNameIndex?
  @Published private(set) var filters = MediaServerFilterOptions()
  @Published private var indexState: MediaServerLibrary.IndexState?
  /// 保留网格位置。从其他 App 回来没有播放编号时，也用它定位要重读的页。
  var lastFocusedItemID: String?

  private let apiService: APIService
  private let reader: PageReader
  private var hasLoaded = false
  private var hasLoadedFilters = false
  private var pendingWatchIDs = Set<String>()
  private var watchStateTask: Task<Void, Never>?
  private var watchStateSettle: SharedResult<Void>?
  /// 跳转位置独立于当前翻页游标。尚未加载的影片移出当前筛选也可能改变目标页的边界。
  private var watchFilterRevision = 0
  /// 已经提前读过编号的卡片，和读的时候服务器怎么连；连接方式变了全部重读。
  private var linkedCards: (server: PlaybackServer, ids: Set<String>)?
  private var cancellables = Set<AnyCancellable>()

  init(request: MediaLibraryBrowseRequest, apiService: APIService) {
    self.request = request
    self.apiService = apiService
    indexState = request.collectionID == nil ? request.library.indexState : nil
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
    var settleWatchState: (@MainActor () async -> Void)?
    paginator = Paginator<MediaServerPlayItem>(
      apiService: apiService,
      threshold: 24,
      cursorFetcher: { @MainActor cursor in
        try await reader.nextBatch(after: cursor.offset, using: apiService) {
          await settleWatchState?()
        }
      },
      processor: { @MainActor items, newItems in
        let unique = reader.unseenItems(newItems)
        items.append(contentsOf: unique)
        return !unique.isEmpty
      },
      imageWarmURLsProvider: { @MainActor [apiService] item in
        // 与卡片请求同一个地址，服务端才用得上。
        [apiService.getMediaServerPosterImageURL(
          image: item.image, useCookies: item.use_cookies?.value,
          cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth)].compactMap { $0 }
      },
      onReset: { @MainActor in reader.restart() },
      onPageLoaded: { @MainActor items in
        apiService.accountData.collectSearchNames(items.filter { $0.playbackKind != .video }.map(\.title), tier: .discovery)
      }
    )
    // 网格在错误终态后由分页器按冷却补一次恢复检查。
    paginator.scheduledAutoRetryEnabled = true
    settleWatchState = { [weak self] in await self?.waitForWatchState() }
    paginator.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    // 导航时的索引状态只在尚未读到内容时有效。切换筛选条件不能让旧提示重新生效。
    if indexState != nil {
      paginator.$items.first { !$0.isEmpty }
        .sink { [weak self] _ in self?.indexState = nil }
        .store(in: &cancellables)
    }
    paginator.$listIdentity.dropFirst()
      .sink { [weak self] _ in
        self?.startingLetter = nil
        self?.resetWatchState()
      }
      .store(in: &cancellables)
    let coordinator = apiService.sessionScope.playbackCoordinator
    coordinator.watchStateUpdates
      .sink { [weak self] change in self?.queueWatchStateRefresh(change) }
      .store(in: &cancellables)
    coordinator.destinationRemoved(request.library.server.destination)
      .merge(with: apiService.backendVersionChanges.map { _ in () },
        apiService.sessionInvalidationPublisher(for: apiService.sessionSnapshot()))
      .sink { [weak self] in self?.checkAvailability() }
      .store(in: &cancellables)
    checkAvailability()
  }

  private func checkAvailability() {
    guard !paginator.isRetired else { return }
    if apiService.canBrowseLibrary(on: request.library.server) {
      // 后端仍可浏览，但版本变化可能单独开启或关闭首字母入口。
      guard supportsFiltering, options.sort == .name else { return }
      if indexQuery == nil {
        if nameIndex != nil { nameIndex = nil }
        if startingLetter != nil { browseFromBeginning() }
      }
      objectWillChange.send()
      return
    }
    paginator.clear()
    paginator.retire()
    nameIndex = nil
    filters = MediaServerFilterOptions()
    linkedCards = nil
  }

  /// 库本身才能搜索、排序和筛选；合集里的内容少，直接列出来。
  var supportsFiltering: Bool { !paginator.isRetired && request.collectionID == nil && request.library.supportsFiltering }
  var isFiltering: Bool { options.hasFilter || !keyword.isEmpty }

  var emptyText: String {
    if paginator.isRetired { return "媒体库已变更或不可用，请返回后重新打开" }
    switch indexState {
    case .indexing: return "正在建立本地媒体库索引，请稍后返回并重新打开这个库"
    case .offline: return "媒体库目录离线，请在目录恢复后重新打开这个库"
    case nil: break
    }
    if isFiltering { return "没有符合条件的内容" }
    return request.collectionID == nil ? "这个库里还没有内容" : "这个合集里还没有内容"
  }

  /// 和刚打开、什么都没动过时不一样，可以重置。
  var canReset: Bool { !keyword.isEmpty || options != MediaLibraryBrowseOptions() }

  var indexQuery: MediaServerBrowseQuery? {
    guard supportsFiltering else { return nil }
    let query = Self.query(request, options: options, keyword: keyword)
    return apiService.canReadLibraryIndex(query) ? query : nil
  }

  func loadIndex(for query: MediaServerBrowseQuery, refresh: Bool = false) async throws -> MediaLibraryNameIndex {
    guard indexQuery == query, !Task.isCancelled else { throw CancellationError() }
    if !refresh, let nameIndex { return nameIndex }
    let index = try await apiService.fetchLibraryIndex(query, refresh: refresh)
    guard indexQuery == query, !Task.isCancelled else { throw CancellationError() }
    nameIndex = index
    return index
  }

  /// 服务器已经重算过索引，但没有可核实的目标。
  struct IndexChanged: Error {}

  /// 先核实索引指向的条目，成功后才替换当前列表。库内容变动时让 MP 重算一次位置。
  func jump(
    to entry: MediaLibraryNameIndex.Entry, in query: MediaServerBrowseQuery,
    isCurrent: () -> Bool = { true }
  ) async throws -> String {
    let list = paginator.listIdentity
    func checkCurrent() throws {
      try Task.checkCancellation()
      guard isCurrent(), list == paginator.listIdentity, query == indexQuery else { throw CancellationError() }
    }
    var target = entry
    for attempt in 0...1 {
      await waitForWatchState()
      try checkCurrent()
      let revision = watchFilterRevision
      var pageQuery = query
      let offset = target.offset
      pageQuery.startIndex = request.library.readsWholePages ? offset - offset % query.limit : offset
      let page = try await apiService.browseMediaServer(pageQuery)
      try checkCurrent()
      await waitForWatchState()
      try checkCurrent()
      // 即使旧回包仍以目标影片开头，写回后的下一页也可能已经前移。
      if revision == watchFilterRevision, let match = page.items.firstIndex(where: {
        $0.itemID == target.itemID && ($0.server == nil || $0.server == query.server.name)
      }),
        match == 0 || (request.library.readsWholePages && match < pageQuery.limit),
        let first = MediaServerPlayItem(page.items[match], in: request.library.info)
      {
        let items = [first] + page.items.dropFirst(match + 1).compactMap { MediaServerPlayItem($0, in: request.library.info) }
        paginator.startFromPage(items, hasMore: page.hasMore)
        reader.accept(items, on: page, startingAt: pageQuery.startIndex, skipping: match)
        startingLetter = target.letter
        return first.id
      }
      guard attempt == 0, let updated = try await loadIndex(for: query, refresh: true)
        .entries.first(where: { $0.letter == entry.letter }) else { break }
      target = updated
    }
    throw IndexChanged()
  }

  func browseFromBeginning() {
    guard !paginator.isRetired, startingLetter != nil else { return }
    paginator.startRefresh()
  }

  // MARK: - 读取

  /// 再次回到这一页时保留已加载的内容和位置。
  func loadInitialData() async {
    guard !paginator.isRetired else { return }
    if !hasLoaded {
      hasLoaded = true
      paginator.startRefresh()
    }
    await loadFilters()
  }

  /// 提前读好海报按下做什么（见 `HomeViewModel.loadLibraryLinks`），一次一页。列表变长时重新开始，先读用户正看着的最后一页。
  func loadLibraryLinks(using home: HomeViewModel, on server: PlaybackServer?) async {
    guard !paginator.isRetired, let server, server.destination == request.library.server.destination else { return }
    if linkedCards?.server != server { linkedCards = (server, []) }
    var unread = paginator.items.filter { linkedCards?.ids.contains($0.id) != true }
    while !unread.isEmpty {
      let page = Array(unread.suffix(Self.pageSize))
      unread.removeLast(page.count)
      guard await home.loadLibraryLinks(for: page, on: server, library: request.library),
        !Task.isCancelled, !paginator.isRetired, linkedCards?.server == server else { return }
      linkedCards?.ids.formUnion(page.map(\.id))
    }
  }

  /// 页面可见性：被详情页覆盖或出栈时关掉定时恢复检查。
  func setPageActive(_ active: Bool) {
    paginator.isAutoRetryWakeUpAllowed = active
  }

  private func resetWatchState() {
    watchStateTask?.cancel()
    watchStateTask = nil
    if let settle = watchStateSettle {
      watchStateSettle = nil
      settle.complete(with: .success(()))
    }
    pendingWatchIDs.removeAll()
    lastFocusedItemID = nil
  }

  /// 按观看状态筛选时，等正在写回或核对的观看状态完成，避免翻页在移位前用旧偏移跳过边界条目。
  private func waitForWatchState() async {
    guard options.watchState != nil else { return }
    let coordinator = apiService.sessionScope.playbackCoordinator
    while !Task.isCancelled {
      await coordinator.waitForPendingWatchState()
      guard !Task.isCancelled else { return }
      guard let settle = watchStateSettle else { return }
      _ = try? await settle.wait()
    }
  }

  /// 写回可能晚于焦点移动，连续播放还可能在同一轮收到多个条目的通知。
  private func queueWatchStateRefresh(_ change: WatchStateChange) {
    guard !paginator.isRetired, change.serverName == nil || change.serverName == request.library.server.name else { return }
    if options.watchState != nil { watchFilterRevision += 1 }
    if change == .unknown {
      if let lastFocusedItemID { pendingWatchIDs.insert(lastFocusedItemID) }
    } else {
      for item in paginator.items {
        if let id = item.playbackItemID, change.itemIDs.contains(id) { pendingWatchIDs.insert(item.id) }
      }
    }
    guard watchStateTask == nil, !pendingWatchIDs.isEmpty else { return }
    let settle = watchStateSettle ?? SharedResult<Void>()
    watchStateSettle = settle
    watchStateTask = Task { [weak self] in
      while !Task.isCancelled, let id = self?.pendingWatchIDs.popFirst() {
        await self?.refreshWatchState(for: id)
      }
      if !Task.isCancelled {
        self?.watchStateTask = nil
        if self?.watchStateSettle === settle { self?.watchStateSettle = nil }
      }
      settle.complete(with: .success(()))
    }
  }

  private func refreshWatchState(for id: String) async {
    let list = paginator.listIdentity
    do {
      guard let items = try await reader.reloadPage(containing: id, using: apiService),
        !Task.isCancelled, paginator.listIdentity == list
      else { return }
      let fresh = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      // 条目移出当前筛选时保留原来的焦点位置，下次打开再消失。
      let removed = options.watchState != nil && fresh[id] == nil
      reader.reconcileMembership(of: id, removed: removed)
      paginator.reviseItems { item in
        guard removed, item.id == id else { return fresh[item.id] ?? item }
        var item = item
        item.played = self.options.watchState == .unplayed
        item.watchText = item.played == true ? MediaServerBrowseItem.playedText : nil
        return item
      }
    } catch {
      guard !Task.isCancelled, paginator.listIdentity == list else { return }
      if options.watchState != nil { reader.allowForMissingItem(id) }
      guard !(error is CancellationError) else { return }
      Logger.warning("刷新媒体库 \(request.library.name) 的观看状态失败: \(error)")
    }
  }

  /// 读不到时不显示风格和年份，不影响海报墙；下次回到这一页再试。后端读不到媒体服务器时回的也是空表。
  private func loadFilters() async {
    guard supportsFiltering, !hasLoadedFilters else { return }
    let library = request.library
    do {
      let result = try await apiService.fetchMediaServerFilters(server: library.server, libraryID: library.info.id)
      guard !paginator.isRetired, !Task.isCancelled else { return }
      filters = result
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
    guard supportsFiltering else { return }
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text != keyword else { return }
    keyword = text
    reload()
  }

  func reset() {
    guard supportsFiltering, canReset else { return }
    keyword = ""
    options = MediaLibraryBrowseOptions()
    saveOptions()
    reload()
  }

  private func update(_ change: (inout MediaLibraryBrowseOptions) -> Void) {
    guard supportsFiltering else { return }
    var updated = options
    change(&updated)
    guard updated != options else { return }
    options = updated
    saveOptions()
    reload()
  }

  private func reload() {
    nameIndex = nil
    reader.query = Self.query(request, options: options, keyword: keyword)
    paginator.startRefresh()
  }

  private static func query(
    _ request: MediaLibraryBrowseRequest, options: MediaLibraryBrowseOptions, keyword: String
  ) -> MediaServerBrowseQuery {
    MediaServerBrowseQuery(
      server: request.library.server, libraryID: request.library.info.id, parentID: request.collectionID,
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

  /// 连续空页达到预算后交给用户决定是否继续。
  private static let maxPagesPerBatch = 6
  /// 后端一次最多给这么多条。
  private static let maxLimit = 100

  var query: MediaServerBrowseQuery
  private let library: MediaLibrary
  private var seenIDs = Set<String>()
  /// 每个条目所在的那一页从哪里开始。
  private var pageStarts: [String: Int] = [:]
  /// 筛选后仍保留在界面上的卡片可以原地撤销标记，第二次变更时必须能找回原页。
  private var excluded = Set<String>()

  init(query: MediaServerBrowseQuery, library: MediaLibrary) {
    self.query = query
    self.library = library
  }

  func restart() {
    query.startIndex = 0
    pageStarts = [:]
    excluded.removeAll()
    seenIDs.removeAll()
  }

  func unseenItems(_ items: [MediaServerPlayItem]) -> [MediaServerPlayItem] {
    items.filter { seenIDs.insert($0.id).inserted }
  }

  func accept(
    _ items: [MediaServerPlayItem], on page: MediaServerBrowsePage, startingAt start: Int, skipping prefixCount: Int = 0
  ) {
    // 筛选列表缩短时会按整页重读，跳转时略过的卡片也参与本轮去重。
    seenIDs.formUnion(page.items.prefix(prefixCount).compactMap { MediaServerPlayItem($0, in: library.info)?.id })
    if page.hasMore {
      let minimumNext = library.readsWholePages ? start + query.limit : start + 1
      if let next = page.nextStartIndex, next >= minimumNext {
        query.startIndex = next
      } else {
        query.startIndex = start + query.limit
      }
    }
    for item in items where pageStarts[item.id] == nil { pageStarts[item.id] = start }
  }

  /// 平时不核对服务器，免得每次打开和搜索都多等一个请求。读取失败或整库是空的才重读目录，不耽误先显示结果。
  /// 服务器确实换了，页面会收到 `destinationRemoved`，自己关掉这个库。
  private func recheckServer(using api: APIService) {
    let coordinator = api.sessionScope.playbackCoordinator
    Task { _ = try? await coordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false) }
  }

  /// 重读某个条目所在的那一页，不影响接着往后读的位置。
  func reloadPage(containing id: String, using api: APIService) async throws -> [MediaServerPlayItem]? {
    guard let start = pageStarts[id] else { return nil }
    var query = query
    query.startIndex = start
    if query.options.watchState != nil {
      // 找不到就算看完。服务器增减过别的条目时它会挪到邻页，前后都多读一些。
      if library.readsWholePages {
        query.limit = wholePageLimit(covering: start)
        query.startIndex = start / query.limit * query.limit
        let page = try await api.browseMediaServer(query)
        let windowStart = query.startIndex
        let windowEnd = windowStart + query.limit
        var items = page.items.compactMap { MediaServerPlayItem($0, in: library.info) }
        if !items.contains(where: { $0.id == id }) {
          // 某些页受每页 100 条限制，单页前向或后向余量较窄；仅在未命中时补读相邻一页。
          let minMargin = 16
          if page.hasMore, windowEnd - (start + self.query.limit) < minMargin {
            var next = self.query
            next.limit = wholePageLimit(covering: windowEnd)
            next.startIndex = windowEnd / next.limit * next.limit
            items.append(contentsOf: try await api.browseMediaServer(next).items.compactMap {
              MediaServerPlayItem($0, in: library.info)
            })
          }
          if !items.contains(where: { $0.id == id }), windowStart > 0, start - windowStart < minMargin {
            var prev = self.query
            let target = max(0, windowStart - self.query.limit)
            prev.limit = wholePageLimit(covering: target)
            prev.startIndex = target / prev.limit * prev.limit
            items.append(contentsOf: try await api.browseMediaServer(prev).items.compactMap {
              MediaServerPlayItem($0, in: library.info)
            })
          }
        }
        return items
      } else {
        query.startIndex = max(0, start - query.limit / 2)
        query.limit *= 2
      }
    }
    return try await api.browseMediaServer(query).items.compactMap { MediaServerPlayItem($0, in: library.info) }
  }

  /// 挑一个每页条数，让从 `start` 开始的这一页整个落在同一页里，前后多出来的尽量多。
  private func wholePageLimit(covering start: Int) -> Int {
    func margin(_ limit: Int) -> Int {
      let before = start % limit
      let after = limit - before - query.limit
      return before == start ? after : min(before, after)
    }
    return (query.limit...Self.maxLimit).max { margin($0) < margin($1) } ?? query.limit
  }

  /// 核对页失败时无法确定条目是否移出筛选。最多多读一项，由 seenIDs 去重，不能跳过边界项。
  func allowForMissingItem(_ id: String) {
    guard pageStarts[id] != nil else { return }
    if excluded.remove(id) == nil { query.startIndex = max(0, query.startIndex - 1) }
  }

  /// 移出筛选时后面的条目前移，撤销时还原。连续收到同一条目的更新只调整一次。
  func reconcileMembership(of id: String, removed: Bool) {
    guard let start = pageStarts[id], removed != excluded.contains(id) else { return }
    if removed { excluded.insert(id) } else { excluded.remove(id) }
    let offset = removed ? -1 : 1
    query.startIndex = max(0, query.startIndex + offset)
    pageStarts = pageStarts.mapValues { $0 > start ? $0 + offset : $0 }
  }

  /// `loadedCount` 是此前各批返回的条数，用来告诉分页器这一批之后已经到底。
  func nextBatch(
    after loadedCount: Int, using api: APIService, settleWatchState: @MainActor () async -> Void
  ) async throws -> PaginatedBatch<MediaServerPlayItem> {
    do {
      let batch = try await readBatch(after: loadedCount, using: api, settleWatchState: settleWatchState)
      if loadedCount == 0, batch.items.isEmpty, batch.hasMore != true,
        !query.options.hasFilter, query.keyword == nil
      {
        recheckServer(using: api)
      }
      return batch
    } catch {
      if !(error is CancellationError), !Task.isCancelled { recheckServer(using: api) }
      throw error
    }
  }

  private func readBatch(
    after loadedCount: Int, using api: APIService, settleWatchState: @MainActor () async -> Void
  ) async throws -> PaginatedBatch<MediaServerPlayItem> {
    var emptyPages = 0
    var shiftRetries = 0
    while emptyPages < Self.maxPagesPerBatch {
      await settleWatchState()
      try Task.checkCancellation()
      let position = query.startIndex
      var request = query
      // 看完的条目移出列表后，接着读的位置会落在一页中间，要从这一页的开头读；重复的由分页器去掉。
      if library.readsWholePages { request.startIndex -= position % query.limit }
      let start = request.startIndex
      guard start <= Int.max - query.limit else { throw APIError.invalidResponse("媒体库分页位置无效") }
      let page = try await api.browseMediaServer(request)
      // 条件变了以后，旧请求的结果不能推进新列表的位置。
      try Task.checkCancellation()
      // 翻页早于观看状态核对完成返回时，先等核对调整游标，避免用旧偏移跳过边界条目。
      await settleWatchState()
      try Task.checkCancellation()
      // 读这一页期间看完的条目移出了列表，后面的都往前挪了，从调整后的位置重读。
      if position != query.startIndex {
        shiftRetries += 1
        guard shiftRetries < Self.maxPagesPerBatch else { break }
        continue
      }
      let items = page.items.compactMap { MediaServerPlayItem($0, in: library.info) }
      accept(items, on: page, startingAt: start)
      if !page.hasMore { return PaginatedBatch(items: items, total: loadedCount + items.count) }
      if !items.isEmpty { return PaginatedBatch(items: items, hasMore: true) }
      emptyPages += 1
    }
    return PaginatedBatch(items: [], hasMore: true)
  }
}
