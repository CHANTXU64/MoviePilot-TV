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
  /// 设置页每次打开、每次按「重试」加一，页面任务据此重新读取。
  @Published private(set) var editingSessionID = 0
  @Published private var visibility: [String: Bool] = [:]
  @Published private var order: [String] = []

  private let apiService: APIService
  private var requestedServers: [MediaLibraryServer] = []
  private var librariesByServer: [MediaLibraryServer: [MediaLibrary]] = [:]
  private var failuresByServer: [MediaLibraryServer: HomeViewModel.RowFailure] = [:]
  private var cancellables = Set<AnyCancellable>()

  init(apiService: APIService) {
    self.apiService = apiService
    loadPreferences()
    apiService.accountData.changes(for: [.mediaLibraryVisibility, .mediaLibraryOrder])
      .sink { [weak self] _ in self?.loadPreferences() }
      .store(in: &cancellables)
  }

  // MARK: - 读取

  /// 首页和设置页各自通过页面任务取消过期加载；同一个模型只发布当前选定的服务器。
  private func canPublish(_ session: APIServiceSessionSnapshot, editing: Int) -> Bool {
    !Task.isCancelled && editing == editingSessionID && apiService.isSessionUnchanged(from: session)
      && apiService.playbackAvailability.canBrowseLibraries
  }

  /// 并发读各台服务器的库，读到一台显示一台；没读到的保留之前的库并记下原因。
  func load(_ servers: [MediaLibraryServer]) async {
    let session = apiService.sessionSnapshot()
    let editing = editingSessionID
    guard canPublish(session, editing: editing) else { return }
    requestedServers = servers
    librariesByServer = librariesByServer.filter { servers.contains($0.key) }
    failuresByServer = failuresByServer.filter { servers.contains($0.key) }
    publish(servers)
    await withTaskGroup(of: (MediaLibraryServer, Result<[MediaServerLibrary], Error>).self) { group in
      for server in servers {
        group.addTask {
          do {
            return (server, .success(try await self.apiService.fetchMediaServerLibraries(server: server)))
          } catch {
            return (server, .failure(error))
          }
        }
      }
      for await (server, result) in group {
        guard canPublish(session, editing: editing), requestedServers == servers else {
          group.cancelAll()
          return
        }
        guard apiService.canBrowseLibrary(on: server) else { continue }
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
        publish(servers)
      }
    }
    guard canPublish(session, editing: editing), requestedServers == servers else { return }
    publish(servers)
    isLoading = false
  }

  /// 设置页自己读服务器目录，不等首页先打开过。
  func loadForSettings() async {
    let session = apiService.sessionSnapshot()
    let editing = editingSessionID
    guard canPublish(session, editing: editing) else { return }
    settingsState = .loading
    do {
      let catalog = try await apiService.sessionScope.playbackCoordinator
        .playbackServerCatalog(waitForConnections: false)
      guard canPublish(session, editing: editing) else { return }
      let servers = catalog.browsableServers
      await load(servers)
      guard canPublish(session, editing: editing), requestedServers == servers else { return }
      settingsState = failures.isEmpty ? .loaded : .failed(failures.map(\.message).joined(separator: "\n"))
    } catch {
      guard canPublish(session, editing: editing), !(error is CancellationError) else { return }
      Logger.error("设置页读取媒体服务器列表失败: \(error)")
      settingsState = .failed(APIError.readFailureReason(error) ?? "媒体服务器列表加载失败")
    }
  }

  func restartEditingSession() {
    editingSessionID += 1
    settingsState = .idle
  }

  private func publish(_ requested: [MediaLibraryServer]) {
    let servers = requested.filter { apiService.canBrowseLibrary(on: $0) }
    let multiple = servers.count > 1
    if hasMultipleServers != multiple { hasMultipleServers = multiple }
    let libraries = servers.flatMap { librariesByServer[$0] ?? [] }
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
    return ContentOrdering.orderedVisibleIDs(stored: order, current: libraries.map(\.id)).compactMap { byID[$0] }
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

/// 媒体库页每个库那一行最近添加的内容，滚到哪一行读哪一行。
@MainActor
final class MediaLibraryRowsModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 比一行放得下的多取一些：夹着文件夹和音乐的库，去掉它们以后也凑得满一行。
  static let itemCount = 20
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
    /// 没有库总数时，本轮确实读到空结果才可隐藏。
    var emptyGeneration: Int?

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

  private nonisolated struct Key: Hashable, Sendable {
    let server: MediaLibraryServer
    let libraryID: String

    init(_ library: MediaLibrary) {
      server = library.server
      libraryID = library.info.id
    }
  }

  private struct Load: Equatable {
    let generation: Int
    let count: Int?
    let itemTypes: String?
  }

  /// 同一个库的预取和可见行共用一次请求，条件变了就让新请求取代旧请求。
  private let loads = CoalescingCache<Key, MediaServerBrowsePage>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })

  /// 每次进入页面、看完一部后加一：屏幕上的行立即重读，其余等滚到时再读。
  @Published private(set) var generation = 0
  @Published private var rows: [Key: Row] = [:]
  private var lastLoads: [Key: (request: Load, published: Bool)] = [:]
  private let apiService: APIService

  init(apiService: APIService) {
    self.apiService = apiService
  }

  func row(for library: MediaLibrary) -> Row { rows[Key(library)] ?? Row() }

  /// 数量未知的空库只在本轮隐藏。下一次进入页面或播放结束后重新探测。
  func isHidden(_ library: MediaLibrary) -> Bool {
    if library.info.itemCount == 0 { return true }
    let row = row(for: library)
    guard row.isLoaded, row.items.isEmpty, row.failure == nil else { return false }
    if let count = library.info.itemCount { return row.libraryCount == count }
    return row.emptyGeneration == generation
  }

  func setNeedsReload() { generation += 1 }

  /// 读这个库最近添加的内容；这一轮已经读过、库里的数量也没变就不再读。重读时保留已显示的内容。
  func load(_ library: MediaLibrary) async {
    guard !Task.isCancelled, apiService.canBrowseLibrary(on: library.server) else { return }
    let key = Key(library)
    let request = Load(generation: generation, count: library.info.itemCount, itemTypes: library.itemTypes)
    let replaces = lastLoads[key]?.request != request
    guard replaces || lastLoads[key]?.published != true else { return }
    lastLoads[key] = (request, false)
    var row = row(for: library)
    let session = apiService.sessionSnapshot()
    do {
      let page = try await apiService.sessionCachedValue(loads, key: key, forceRefresh: replaces) { [apiService] in
        try await apiService.browseMediaServer(MediaServerBrowseQuery(
          server: library.server, libraryID: library.info.id, itemTypes: library.itemTypes,
          limit: Self.itemCount))
      }
      row.items = MediaServerPlayItem.unique(page.items.compactMap { MediaServerPlayItem($0, in: library.info) })
      row.hasMore = page.hasMore
      row.failure = nil
      row.isLoaded = true
    } catch {
      if error is CancellationError { return }
      Logger.error("加载媒体库 \(library.name) 失败: \(error)")
      row.failure = HomeViewModel.rowFailure(for: error, version: apiService.backendVersion)
    }
    guard !Task.isCancelled, request.generation == generation, lastLoads[key]?.request == request,
      lastLoads[key]?.published == false, apiService.isSessionUnchanged(from: session),
      apiService.canBrowseLibrary(on: library.server) else { return }
    lastLoads[key]?.published = true
    row.libraryCount = library.info.itemCount
    row.emptyGeneration = row.libraryCount == nil && row.items.isEmpty && row.failure == nil ? generation : nil
    if row.failure == nil {
      apiService.accountData.collectSearchNames(row.items.map(\.title), tier: .discovery)
    }
    if rows[key] != row { rows[key] = row }
  }

  /// 首行没有可展示的内容时提前读，已有卡片由可见行重读。
  func prefetch(_ library: MediaLibrary) async {
    let row = row(for: library)
    guard row.items.isEmpty, row.failure == nil, !isHidden(library) else { return }
    await load(library)
  }

  func retry(_ library: MediaLibrary) {
    let key = Key(library)
    lastLoads[key] = nil
    rows[key]?.failure = nil
    Task { await load(library) }
  }
}
