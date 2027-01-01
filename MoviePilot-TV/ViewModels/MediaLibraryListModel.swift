import Combine
import Foundation

/// 各台媒体服务器上的全部库，以及用户选的开关和顺序。首页和设置页各持一个：读到的库在会话里共用，开关和顺序跟账号走。
@MainActor
final class MediaLibraryListModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 没读到库的一台服务器。
  struct Failure: Identifiable, Equatable {
    let server: String
    let reason: HomeViewModel.RowFailure
    var id: String { server }

    var message: String {
      switch reason {
      case .bindingInvalid: "\(server)的账号绑定已失效，请到 MoviePilot 网页端重新绑定"
      case .read(let reason): "\(server)的媒体库加载失败。\(reason)"
      case .other: "\(server)的媒体库加载失败"
      }
    }
  }

  /// 读到的库：服务器按配置顺序，库按服务器给的顺序。含已关掉的。
  @Published private(set) var libraries: [MediaLibrary] = []
  /// 这次没读到的服务器，按配置顺序。之前读到的库照常显示。
  @Published private(set) var failures: [Failure] = []
  /// 首轮读取还没跑完；之后再读不回到加载中。
  @Published private(set) var isLoading = true
  /// 可浏览的服务器不止一台，库名旁边要写上服务器名。
  @Published private(set) var hasMultipleServers = false
  /// 设置页读取库列表的进度和失败原因。
  @Published private(set) var settingsState: SourceCatalogState = .idle
  /// 打开设置、重试或内置库能力变化时，页面任务据此重新读取。
  @Published private(set) var editingSessionID = 0
  @Published private var visibility: [String: Bool] = [:]
  @Published private var order: [String] = []

  private let apiService: APIService
  private var servers: [MediaLibraryServer] = []
  private var librariesByServer: [MediaLibraryServer: [MediaLibrary]] = [:]
  private var failuresByServer: [MediaLibraryServer: HomeViewModel.RowFailure] = [:]
  private var forcesNextSettingsRefresh = false
  private var cancellables = Set<AnyCancellable>()

  init(apiService: APIService) {
    self.apiService = apiService
    loadPreferences()
    LibraryMoviePreferences.shared.objectWillChange
      .sink { [weak self] in self?.objectWillChange.send() }
      .store(in: &cancellables)
    apiService.mediaServerAvailabilityChanges
      .sink { [weak self] in
        guard let self else { return }
        self.updateServers(self.servers.filter { self.apiService.canBrowseLibrary(on: $0) })
        self.restartEditingSession()
      }
      .store(in: &cancellables)
    apiService.backendVersionChanges
      .map { [weak apiService] _ in apiService?.canUseFavorites == true }
      .prepend(apiService.canUseFavorites).removeDuplicates().dropFirst()
      .sink { [weak self] _ in self?.publish() }
      .store(in: &cancellables)
    apiService.accountData.changes(for: [.mediaLibraryVisibility, .mediaLibraryOrder])
      .sink { [weak self] _ in self?.loadPreferences() }
      .store(in: &cancellables)
  }

  // MARK: - 读取

  private func canPublish(_ session: APIServiceSessionSnapshot, editing: Int) -> Bool {
    !Task.isCancelled && editingSessionID == editing && apiService.isSessionUnchanged(from: session)
  }

  private func updateServers(_ servers: [MediaLibraryServer]) {
    self.servers = servers
    librariesByServer = librariesByServer.filter { servers.contains($0.key) }
    failuresByServer = failuresByServer.filter { servers.contains($0.key) }
    hasMultipleServers = servers.count > 1
    publish()
  }

  /// 并发读各台服务器的库，读到一台显示一台；没读到的保留之前的库并记下原因。
  func load(_ servers: [MediaLibraryServer], forceRefresh: Bool = false) async {
    let session = apiService.sessionSnapshot()
    let editing = editingSessionID
    guard !Task.isCancelled else { return }
    updateServers(servers)
    await withTaskGroup(of: (MediaLibraryServer, Result<[MediaServerLibrary], Error>).self) { group in
      for server in servers {
        group.addTask {
          do {
            return (
              server,
              .success(try await self.apiService.fetchMediaServerLibraries(server: server, forceRefresh: forceRefresh))
            )
          } catch {
            return (server, .failure(error))
          }
        }
      }
      for await (server, result) in group {
        guard canPublish(session, editing: editing) else { return }
        switch result {
        case .success(let libraries):
          librariesByServer[server] = libraries.map { MediaLibrary(server: server, info: $0) }
          failuresByServer[server] = nil
        case .failure(is CancellationError):
          continue
        case .failure(let error):
          Logger.error("加载服务器 \(server.name) 的媒体库列表失败: \(error)")
          failuresByServer[server] = HomeViewModel.rowFailure(for: error, version: apiService.backendVersion)
        }
        publish()
      }
    }
    guard canPublish(session, editing: editing) else { return }
    isLoading = false
  }

  /// 设置页自己读服务器目录，不等首页先打开过。点「重试」时强刷服务器目录与库缓存。
  func loadForSettings(forceRefresh: Bool? = nil) async {
    let shouldRefresh = forceRefresh ?? forcesNextSettingsRefresh
    forcesNextSettingsRefresh = false
    let session = apiService.sessionSnapshot()
    let editing = editingSessionID
    settingsState = .loading
    do {
      let catalog = try await apiService.sessionScope.playbackCoordinator
        .playbackServerCatalog(forceRefresh: shouldRefresh, waitForConnections: false)
      guard canPublish(session, editing: editing) else { return }
      await load(catalog.browsableServers, forceRefresh: shouldRefresh)
      guard canPublish(session, editing: editing) else { return }
      settingsState = failures.isEmpty ? .loaded : .failed(failures.map(\.message).joined(separator: "\n"))
    } catch {
      guard canPublish(session, editing: editing), !(error is CancellationError) else { return }
      Logger.error("设置页读取媒体服务器列表失败: \(error)")
      settingsState = .failed(APIError.readFailureReason(error) ?? "媒体服务器列表加载失败")
    }
  }

  func restartEditingSession(forceRefresh: Bool = false) {
    forcesNextSettingsRefresh = forceRefresh
    editingSessionID += 1
    settingsState = .idle
  }

  private func publish() {
    var libraries = servers.flatMap { librariesByServer[$0] ?? [] }
    // 「我的收藏」属于账号。借用一个可见服务器进入现有导航，具体卡片始终用各自的来源。
    if apiService.canUseFavorites, let first = servers.first,
      !librariesByServer.isEmpty || !failuresByServer.isEmpty {
      libraries.append(MediaLibrary(server: first, info: .favorites))
    }
    if self.libraries != libraries { self.libraries = libraries }
    let failures = servers.compactMap { server in
      failuresByServer[server].map { Failure(server: server.name, reason: $0) }
    }
    if self.failures != failures { self.failures = failures }
  }

  // MARK: - 开关和顺序

  /// 按用户保存的顺序排好的全部库，新出现的排在最后。
  var orderedLibraries: [MediaLibrary] {
    let byID = Dictionary(libraries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let videos = LibraryMoviePreferences.shared.showsIndependentVideos
    return ContentOrdering.orderedVisibleIDs(stored: order, current: libraries.map(\.id)).compactMap {
      byID[$0]?.includingIndependentVideos(videos)
    }
  }

  /// 首页要显示的库。
  var visibleLibraries: [MediaLibrary] { orderedLibraries.filter { isEnabled($0.id) } }

  var isDefaultOrder: Bool { ContentOrdering.isDefault(stored: order, current: libraries.map(\.id)) }

  /// 没动过开关的库（包括后来新建的）默认显示。
  func isEnabled(_ id: MediaLibrary.ID) -> Bool { visibility[id] ?? true }

  func setEnabled(_ enabled: Bool, for id: MediaLibrary.ID) {
    var updated = visibility
    updated[id] = enabled
    apiService.accountData.save(updated, for: .mediaLibraryVisibility)
  }

  /// 没列出来的库（服务器连不上时）留在原来的位置。
  func saveOrder(_ reordered: [MediaLibrary.ID]) {
    apiService.accountData.save(
      ContentOrdering.persistOrder(stored: order, reorderedVisible: reordered), for: .mediaLibraryOrder)
  }

  func resetOrder() {
    apiService.accountData.setData(nil, for: .mediaLibraryOrder)
  }

  private func loadPreferences() {
    visibility = apiService.accountData.decoded([String: Bool].self, for: .mediaLibraryVisibility) ?? [:]
    order = apiService.accountData.decoded([String].self, for: .mediaLibraryOrder) ?? []
  }
}

/// 媒体库页各库最近添加的内容，按当前行和相邻行加载。
@MainActor
final class MediaLibraryRowsModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 比一行放得下的多取一些：夹着文件夹和音乐的库，去掉它们以后也凑得满一行。
  static let itemCount = 20
  /// 连续这么多页都没有影片时停止扫描，避免无限翻页。
  private static let maxPages = 6
  /// 一行放六张卡，与浏览页的六列海报墙对齐，正好一屏宽。
  static let cardsPerRow = MediaCard.defaultGridColumns.count

  struct Row: Equatable {
    var items: [MediaServerPlayItem] = []
    /// 服务器上还有没取回来的内容。
    var hasMore = false
    var failure: HomeViewModel.RowFailure?
    /// 读到过结果（含成功空）。
    var isLoaded = false
    /// 上次读取时这个库有多少内容。
    var libraryCount: Int?

    /// 一行放不下全部内容时，最后一张换成「更多」。
    var showsMore: Bool { hasMore || items.count > cardsPerRow }
    var shownItems: [MediaServerPlayItem] {
      showsMore ? Array(items.prefix(cardsPerRow - 1)) : items
    }
    /// 没列出来的下一部，海报垫在「更多」后面。
    var nextItem: MediaServerPlayItem? {
      showsMore ? items.dropFirst(cardsPerRow - 1).first : nil
    }
  }

  private struct Key: Hashable {
    let server: MediaLibraryServer
    let libraryID: String
    let includesVideos: Bool

    init(_ library: MediaLibrary) {
      server = library.server
      libraryID = library.info.id
      includesVideos = library.info.includesVideos
    }
  }

  private struct InFlightLoad {
    let generation: Int
    let libraryCount: Int?
    let startedByPrefetch: Bool
    let attempt: SharedAttempt<Void>
  }

  /// 每次进入页面、看完一部后加一：屏幕上的行立即重读，其余等滚到时再读。
  @Published private(set) var generation = 0
  @Published private var rows: [Key: Row] = [:]
  private var loadedGenerations: [Key: Int] = [:]
  private var inFlight: [Key: InFlightLoad] = [:]
  private let apiService: APIService
  private var removedServers: AnyCancellable?

  init(apiService: APIService) {
    self.apiService = apiService
    removedServers = apiService.sessionScope.playbackCoordinator.libraryDestinationsRemoved
      .sink { [weak self] removed in
        guard let self else { return }
        let retired = Set(removed)
        for key in self.inFlight.keys where retired.contains(key.server) {
          self.inFlight.removeValue(forKey: key)?.attempt.task.cancel()
        }
        self.loadedGenerations = self.loadedGenerations.filter { !retired.contains($0.key.server) }
        self.rows = self.rows.filter { !retired.contains($0.key.server) }
      }
  }

  func row(for library: MediaLibrary) -> Row { rows[Key(library)] ?? Row() }

  /// 未就绪的本地库和「我的收藏」只显示卡片。空库有数量时等数量变化再试，无数量时等新一轮再试。
  func isHidden(_ library: MediaLibrary) -> Bool {
    if library.isFavorites || library.indexState != nil || library.info.itemCount == 0 { return true }
    let row = row(for: library)
    guard row.isLoaded, row.items.isEmpty, row.failure == nil, !row.hasMore else { return false }
    if let count = library.info.itemCount { return row.libraryCount == count }
    return loadedGenerations[Key(library)] == generation
  }

  func setNeedsReload() {
    generation += 1
    for entry in inFlight.values { entry.attempt.task.cancel() }
    inFlight.removeAll()
  }

  /// 读这个库最近添加的内容；这一轮已经读过、库里的数量也没变就不再读。
  /// 同库同轮同数量的并发读取合并复用在途请求；被新一轮、数量变化或重试取代的旧结果不再写回。
  func load(_ library: MediaLibrary) async {
    await load(library, isPrefetch: false)
  }

  private func load(_ library: MediaLibrary, isPrefetch: Bool) async {
    guard !Task.isCancelled else { return }
    let key = Key(library)
    let generation = generation
    let targetCount = library.info.itemCount
    guard loadedGenerations[key] != generation || row(for: library).libraryCount != targetCount else { return }
    if let existing = inFlight[key], existing.generation == generation, existing.libraryCount == targetCount {
      await wait(for: existing, key: key)
      return
    }
    inFlight[key]?.attempt.task.cancel()
    let session = apiService.sessionSnapshot()
    let attempt = SharedAttempt<Void> { [weak self] attemptID in
      guard let self else { return }
      defer {
        if self.inFlight[key]?.attempt.id == attemptID { self.inFlight[key] = nil }
      }
      let result: Result<(items: [MediaServerPlayItem], hasMore: Bool), Error>
      do {
        var start = 0
        var items: [MediaServerPlayItem] = []
        var hasMore = false
        for _ in 0..<Self.maxPages {
          let requestStart = library.readsWholePages ? start - (start % Self.itemCount) : start
          let page = try await self.apiService.browseMediaServer(MediaServerBrowseQuery(
            server: library.server, libraryID: library.info.id, itemTypes: library.itemTypes,
            startIndex: requestStart, limit: Self.itemCount))
          try Task.checkCancellation()
          items = MediaServerPlayItem.unique(page.items.compactMap { MediaServerPlayItem($0, in: library.info) })
          hasMore = page.hasMore
          if !items.isEmpty || !page.hasMore { break }
          guard requestStart <= Int.max - Self.itemCount else { break }
          let minimumNext = library.readsWholePages ? requestStart + Self.itemCount : requestStart + 1
          if let next = page.nextStartIndex, next >= minimumNext {
            start = next
          } else {
            start = requestStart + Self.itemCount
          }
        }
        result = .success((items, hasMore))
      } catch {
        result = .failure(error)
      }
      guard !Task.isCancelled, generation == self.generation, self.inFlight[key]?.attempt.id == attemptID,
        self.apiService.isSessionUnchanged(from: session)
      else { return }
      var row = self.row(for: library)
      switch result {
      case .success(let loaded):
        row.items = loaded.items
        row.hasMore = loaded.hasMore
        row.failure = nil
        row.isLoaded = true
      case .failure(is CancellationError):
        return
      case .failure(let error):
        Logger.error("加载媒体库 \(library.name) 失败: \(error)")
        row.failure = HomeViewModel.rowFailure(for: error, version: self.apiService.backendVersion)
      }
      self.loadedGenerations[key] = generation
      row.libraryCount = targetCount
      if row.failure == nil {
        self.apiService.accountData.collectSearchNames(row.items.filter { $0.playbackKind != .video }.map(\.title), tier: .discovery)
      }
      if self.rows[key] != row { self.rows[key] = row }
    }
    let entry = InFlightLoad(
      generation: generation, libraryCount: targetCount, startedByPrefetch: isPrefetch, attempt: attempt)
    inFlight[key] = entry
    await wait(for: entry, key: key)
  }

  /// 预读和显示行可以共用请求。最后一个等待者离开才撤销预读，显示或重试发起的加载仍可完成。
  private func wait(for entry: InFlightLoad, key: Key) async {
    _ = try? await entry.attempt.value()
    guard Task.isCancelled, entry.startedByPrefetch, entry.attempt.completion.waiterCount == 0,
      inFlight[key]?.attempt === entry.attempt
    else { return }
    inFlight[key] = nil
    entry.attempt.task.cancel()
  }

  #if TESTING
    func waitingForRow(_ library: MediaLibrary) -> Int {
      inFlight[Key(library)]?.attempt.completion.waiterCount ?? 0
    }
  #endif

  /// 为连续换行同时准备数据和可聚焦的卡片。
  static let prefetchCount = 2

  struct PrefetchWindow: Equatable {
    let generation: Int
    let libraries: [MediaLibrary]
  }

  /// 在库网格及其上方先准备前两行，进入横排后准备下两行。已加载的行也占位，
  /// 避免每次请求完成都把窗口推进一行，最终把所有库读完。
  func prefetchWindow(in libraries: [MediaLibrary], after current: MediaLibrary.ID?) -> PrefetchWindow {
    let start: Int
    if let current {
      start = libraries.firstIndex { $0.id == current }.map { $0 + 1 } ?? libraries.endIndex
    } else {
      start = libraries.startIndex
    }
    let next = libraries[start...].lazy.filter { !self.isHidden($0) }.prefix(Self.prefetchCount)
    return PrefetchWindow(generation: generation, libraries: Array(next))
  }

  func prefetch(_ window: PrefetchWindow) async {
    await withTaskGroup(of: Void.self) { group in
      for library in window.libraries {
        group.addTask { await self.prefetch(library, generation: window.generation) }
      }
    }
  }

  /// 只补还没读到过的内容。读过的行由显示任务按 `generation` 重读。
  func prefetch(_ library: MediaLibrary, generation expected: Int? = nil) async {
    guard !Task.isCancelled, expected == nil || expected == generation,
      !isHidden(library), !row(for: library).isLoaded else { return }
    await load(library, isPrefetch: true)
  }

  func retry(_ library: MediaLibrary) {
    let key = Key(library)
    loadedGenerations[key] = nil
    rows[key]?.failure = nil
    inFlight.removeValue(forKey: key)?.attempt.task.cancel()
    Task { await load(library) }
  }
}
