import Combine
import Foundation
import SwiftUI

@MainActor
class HomeViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 媒体服务器最近播放/新增的项目
  @Published var latestMedia: [MediaServerPlayItem] = []
  /// 可选的媒体服务器（用于首页最近添加筛选）
  @Published var latestMediaServers: [String] = []
  /// 当前选中的媒体服务器
  @Published private var displayedLatestMediaServer = ""
  var selectedLatestMediaServer: String {
    get { displayedLatestMediaServer }
    set {
      displayedLatestMediaServer = newValue
      apiService.accountData.setString(newValue, for: .homeLatestMediaServer, policy: .userIntent)
      applyLatestMediaSelection()
    }
  }
  /// 当前选中服务器的「继续观看」条目（电影或单集，带已播放进度）
  @Published var continueWatching: [MediaServerPlayItem] = []
  /// 「继续观看」可选的媒体服务器
  @Published var continueWatchingServers: [String] = []
  /// 「继续观看」当前选中的媒体服务器，与「最近添加」各自记住
  @Published private var displayedContinueWatchingServer = ""
  var selectedContinueWatchingServer: String {
    get { displayedContinueWatchingServer }
    set {
      displayedContinueWatchingServer = newValue
      apiService.accountData.setString(newValue, for: .homeContinueWatchingServer, policy: .userIntent)
      applyContinueWatchingSelection()
    }
  }
  /// 最近播放加载失败标记（成功空视为有效结果；失败保留旧快照并置位）。整行级，含读不到服务器配置；
  /// 行里按服务器的提示看 `latestFailures`。
  @Published var latestLoadFailed = false
  /// 「继续观看」加载失败标记，与「最近添加」分开：一行失败不影响另一行的提示
  @Published var continueWatchingLoadFailed = false
  /// 「最近添加」各服务器没读到的原因，行里只提示选中的那台（见 `latestSelectedFailure`）。
  @Published private(set) var latestFailures: [String: RowFailure] = [:]
  /// 「继续观看」各服务器没读到的原因，行里只提示选中的那台（见 `continueWatchingSelectedFailure`）。
  @Published private(set) var continueWatchingFailures: [String: RowFailure] = [:]

  /// 一台服务器这一行没读到的原因，决定行里怎么提示、重试有没有用。
  nonisolated enum RowFailure: Equatable, Sendable {
    /// 当前 MoviePilot 账号绑定的媒体服务器账号已失效。MoviePilot v3.3.0 起「继续观看」严格使用个人绑定，
    /// 绑定失效时不再回退配置账号；重试没用，要到网页端重新绑定。
    case bindingInvalid
    case read(String)
    /// 没有更具体的失败原因。
    case other
  }

  @Published private(set) var catalogFailureReason: String?
  var latestSelectedFailure: RowFailure? { latestFailures[selectedLatestMediaServer] }
  var continueWatchingSelectedFailure: RowFailure? { continueWatchingFailures[selectedContinueWatchingServer] }
  /// 这个页面的首轮加载还没跑完。只在页面第一次加载时为 true：再次进入页面时在后台刷新，
  /// 保留已显示的内容（包括空态和失败提示），不再整页转圈。
  @Published private(set) var isLoading = true

  /// 整页转圈：首轮加载还没跑完，而且还没有任何一行可以显示。哪一行先读到就先显示，
  /// 不等其余的板块（比如某台服务器的「继续观看」很慢）。
  var showsLoadingPlaceholder: Bool {
    isLoading && continueWatching.isEmpty && continueWatchingServers.isEmpty && latestMediaServers.isEmpty
  }
  var canReadMediaRows: Bool { apiService.playbackAvailability.canReadMediaRows }
  var mediaRowScope: InAppPlaybackAvailability.HomeMediaRowScope {
    var scope = apiService.playbackAvailability.homeMediaRowScope
    scope.canReadContinueWatching = apiService.accountData.bool(for: .showContinueWatching)
    scope.canReadLatest = apiService.accessPolicy.canReadLatestMedia && apiService.accountData.bool(for: .showLatestMedia)
    scope.loadsCatalogOnly = !scope.canReadContinueWatching && !scope.canReadLatest
      && apiService.playbackAvailability.canBrowseLibraries
    scope.supportsLocalMediaServer = apiService.supportsLocalMediaServer
    scope.mediaServerSelection = apiService.accountData.mediaServerSelection
    return scope
  }
  /// 能列出库和库里内容的服务器，按配置顺序；MoviePilot 版本不够时为空。
  var mediaLibraryServers: [MediaLibraryServer] {
    guard apiService.playbackAvailability.canBrowseLibraries, let mediaCatalog else { return [] }
    return mediaCatalog.browsableServers
  }
  /// 收藏快照只可由当前目录中仍有权浏览的同一台服务器打开。
  func favoriteSource(for item: MediaFavorite) -> MediaLibraryServer? {
    guard apiService.canFavorite(item.target) else { return nil }
    return mediaLibraryServers.first { $0.name == item.target.server && apiService.canBrowseLibrary(on: $0) }
  }

  var noSelectedMediaServersAvailable: Bool {
    let selection = apiService.accountData.mediaServerSelection
    return selection == .disabled || (selection != .all && mediaCatalog?.readableServerNames.isEmpty == true)
  }

  /// 当前目录中能在应用内播放的媒体服务器名称。
  var inAppPlayableServers: Set<String> { mediaCatalog?.playableNames ?? [] }
  private let cardResolver: LibraryCardResolver
  private var loadingLinks: (items: [String: [MediaServerPlayItem]], task: Task<Void, Never>)?
  private func cancelLatestLinks() {
    loadingLinks?.task.cancel()
    loadingLinks = nil
  }
  #if TESTING
    func waitForLatestLinksForTesting() async { await loadingLinks?.task.value }
  #endif
  /// 「最近添加」里海报读不出来的条目改用的 TMDB 海报，键见 `itemKey`。
  private var posterFallbacks = ImageFallbackStore<PosterRequestIdentity>()
  /// 「继续观看」里剧照读不出来的条目改用的 TMDB 背景图（详情页同一张），键见 `itemKey`。
  private var continueWatchingPosterFallbacks = ImageFallbackStore<PosterRequestIdentity>()

  private let apiService: APIService
  /// 「继续观看」一行最多读多少条：横排一次只露 4 张，20 条够翻几屏。
  static let continueWatchingCount = 20
  private var latestMediaByServer: [String: [MediaServerPlayItem]] = [:]
  private var continueWatchingByServer: [String: [MediaServerPlayItem]] = [:]
  private var localDiscCards: [MediaServerPlayItem] = []
  /// 两行共享目录，但分别发布。轮询只在目录有变化或上次读配置失败时补读「继续观看」。
  @Published private var mediaCatalog: PlaybackServerCatalog?
  private var continueWatchingCatalog: PlaybackServerCatalog?
  private var continueWatchingConfigFailed = false
  /// 每行在读目录前就认领本轮刷新。两行共享一次目录读取，独立取消、独立发布。
  private struct RowLoad {
    let request: UUID
    var task: Task<Void, Never>?
  }
  private var rowLoads: [MediaServerItemRow: RowLoad] = [:]
  private var cancellables = Set<AnyCancellable>()

  init(apiService service: APIService) {
    self.apiService = service
    cardResolver = LibraryCardResolver(apiService: service)
    self.displayedLatestMediaServer = service.accountData.string(for: .homeLatestMediaServer) ?? ""
    self.displayedContinueWatchingServer = service.accountData.string(for: .homeContinueWatchingServer) ?? ""

    LibraryMoviePreferences.shared.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
    cardResolver.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
    cardResolver.linksChanged.sink { [weak self] server in self?.refreshPosterFallbacks(on: server) }.store(in: &cancellables)

    service.accountData.changes(for: [.showContinueWatching, .showLatestMedia])
      .sink { [weak self] _ in
        guard let self else { return }
        self.clearHiddenRows()
        self.objectWillChange.send()
      }
      .store(in: &cancellables)

    service.accountData.changes(for: [.homeLatestMediaServer, .homeContinueWatchingServer])
      .sink { [weak self] ids in
        guard let self else { return }
        let scope = self.apiService.accountData
        if ids.contains(.homeLatestMediaServer) {
          let selected = scope.string(for: .homeLatestMediaServer) ?? ""
          if self.displayedLatestMediaServer != selected {
            self.displayedLatestMediaServer = selected
            self.applyLatestMediaSelection()
          }
        }
        if ids.contains(.homeContinueWatchingServer) {
          let selected = scope.string(for: .homeContinueWatchingServer) ?? ""
          if self.displayedContinueWatchingServer != selected {
            self.displayedContinueWatchingServer = selected
            self.applyContinueWatchingSelection()
          }
        }
      }
      .store(in: &cancellables)

    // 跨越可用版本或播放能力门槛时让首页刷新目录。普通账号降级时即使页面不可见也要撤销在途刷新和旧卡片。
    service.backendVersionChanges
      .prepend(service.backendVersion)
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] _ in
        guard let self else { return }
        guard self.canReadMediaRows else { return self.clearMediaRows() }
        self.refreshLocalDiscs(keepingOrder: true)
        self.clearHiddenRows()
        self.objectWillChange.send()
      }
      .store(in: &cancellables)

    // 文件权限就绪、失效不一定跨越服务器版本门槛，只需重算当前账号的本地卡片。
    service.automaticWriteConditionsChanged
      .merge(with: service.objectWillChange.receive(on: DispatchQueue.main))
      .map { [weak service] _ in service?.canReadLocalDisc == true ? service?.discAccount : nil }
      .prepend(service.canReadLocalDisc ? service.discAccount : nil).removeDuplicates().dropFirst()
      .sink { [weak self] _ in self?.refreshLocalDiscs(keepingOrder: true) }
      .store(in: &cancellables)

    // 收藏页可能先于首页恢复服务器。新出现或同名换过目标的来源要立即用于卡片导航。
    service.sessionScope.playbackCoordinator.libraryCatalogChanges
      .sink { [weak self] in
        guard let self, let old = self.mediaCatalog,
          let current = self.apiService.sessionScope.playbackCoordinator.favoriteCatalog,
          !Set(current.browsableServers).isSubset(of: old.browsableServers) else { return }
        self.updateCatalog(current)
      }
      .store(in: &cancellables)

    service.mediaServerAvailabilityChanges
      .sink { [weak self] in self?.mediaServerAvailabilityChanged() }
      .store(in: &cancellables)

    // 设置里的应用内播放开关变了：重绘卡片的点击方式和长按菜单（是否能在应用内播放每次都现读）。
    NotificationCenter.default.publisher(for: PlaybackPreferences.inAppPlaybackDidChangeNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.refreshLocalDiscs(keepingOrder: true)
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)
    // 名称识别跳过去后核对出认错：按片名识别出这个编号的卡片链接作废，下次按下（和补海报）时重新识别。
    NotificationCenter.default.publisher(for: .nameRecognitionRejected)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] notification in
        guard let self,
          let check = NameRecognitionCheck(rejectionNotification: notification, from: self.apiService)
        else { return }
        self.discardRejectedRecognition(check)
      }
      .store(in: &cancellables)
  }

  /// 名称识别被证实认错：丢掉按片名识别、指向这个 TMDB 条目的卡片链接（条目自己带编号的不动），
  /// 用它补出来的海报和剧照也作废——重新识别没有别的结果时不能留着另一部作品的图。
  private func discardRejectedRecognition(_ check: NameRecognitionCheck) {
    // 首页卡片只有按片名记的来源；豆瓣、Bangumi 等按来源身份记的认错和这里无关。
    guard check.origin.isTitleBased else { return }
    let isRejected: (LibraryItemLink?) -> Bool = { link in
      guard case .detail(let id, let mediaType) = link else { return false }
      let kind = MediaTitleMatching.mediaKind(mediaType)
      return id == check.target.id && (kind == nil || kind == check.target.type)
    }
    // 按目标编号清、不逐张比来源：同一编号的其他卡片多清了，重新识别会拿回同样的结果；认错本身也很少。
    cardResolver.discardUnconfirmed(where: isRejected)
    // 海报：链接指向被拒的条目，或没读到链接、直接按这个来源的片名识别补的。先丢掉已经补上的图再重找：
    // 没读到链接的卡片重找时身份不变，不丢的话会当成已经找到、不再找。
    let affected = posterFallbacks.identities.filter { request in
      isRejected(request.link)
        || (request.link == nil
          && LibraryRecognitionInput(request.item).origin == check.origin)
    }
    var posters = posterFallbacks
    let isAffected: (PosterRequestIdentity) -> Bool = { identity in
      affected.contains { $0.server == identity.server && $0.item.id == identity.item.id }
    }
    if posters.forget(where: isAffected) {
      objectWillChange.send()
      posterFallbacks = posters
    }
    for request in affected {
      loadPosterFallback(for: request.item, server: request.server)
    }
    // 剧照：按这个来源的片名识别补的那些清掉，卡片再显示时重新补。
    var stills = continueWatchingPosterFallbacks
    if stills.forget(where: { LibraryRecognitionInput($0.item, resume: true).origin == check.origin }) {
      objectWillChange.send()
      continueWatchingPosterFallbacks = stills
    }
  }

  /// 页面成为当前 Tab 或普通账号刚取得可读版本时调用：两个板块各自刷新、各自发布。
  /// 每次进入都刷新，不设「已加载过」门闩。`isLoading` 只从 true 变成 false：首轮被切走打断时留给下一次进入的
  /// 那一轮关；之后再进入是后台刷新，不回到整页转圈。
  func loadData() async {
    await refreshData()

    guard !Task.isCancelled else { return }
    publishIfChanged(\.isLoading, false)
  }

  /// 刷新首页数据：两个板块并发、各自发布结果，互不阻塞。
  /// `includeContinueWatching` 为 false 时只刷「最近添加」（10 秒轮询用）：Jellyfin 后端会为每条
  /// 续播条目向媒体服务器探测一次封面（`_get_resume_image`），持续轮询会把这份开销压到媒体服务器上；
  /// Web 也只在页面激活时读。「继续观看」另由页面激活、手动重试和进度写回完成后触发。
  func refreshData(includeContinueWatching: Bool = true) async {
    if includeContinueWatching { apiService.sessionScope.playbackCoordinator.invalidateItemDetails() }
    await refreshMedia(includeContinueWatching ? .both : .latest)
  }

  /// 写回完成后刷新「继续观看」，保持已显示的顺序。只有目录变动时才补读「最近添加」。
  func refreshContinueWatching() async {
    await refreshMedia(.continueWatching)
  }

  private enum MediaRefresh {
    case both, latest, continueWatching

    var rows: Set<MediaServerItemRow> {
      switch self {
      case .both: [.latest, .continueWatching]
      case .latest: [.latest]
      case .continueWatching: [.continueWatching]
      }
    }
  }

  private func clearHiddenRows() {
    let scope = mediaRowScope
    if !scope.canReadLatest && !scope.canReadContinueWatching && !scope.loadsCatalogOnly {
      catalogFailureReason = nil
    }
    if !scope.canReadLatest {
      rowLoads.removeValue(forKey: .latest)?.task?.cancel()
      clearLatestMedia()
    }
    if !scope.canReadContinueWatching {
      rowLoads.removeValue(forKey: .continueWatching)?.task?.cancel()
      clearContinueWatching()
    }
  }

  private func cancelRowLoads() {
    for load in rowLoads.values { load.task?.cancel() }
    rowLoads.removeAll()
  }

  /// 即使首页藏在导航栈下，也不能继续展示已停用的服务器。可见时由 mediaRowScope 触发重读。
  private func mediaServerAvailabilityChanged() {
    cancelRowLoads()
    objectWillChange.send()
    guard let catalog = mediaCatalog else { return }
    var remaining = apiService.supportsLocalMediaServer ? catalog : catalog.excludingLocalMediaServer
    remaining = remaining.restricted(to: apiService.accountData.mediaServerSelection)
    guard remaining != catalog else { return }
    updateCatalog(remaining)
    if mediaRowScope.canReadLatest {
      applyLatestMedia(ServerItemsRead(), catalog: remaining, polling: false)
    }
    if mediaRowScope.canReadContinueWatching {
      applyContinueWatching(ServerItemsRead(), catalog: remaining, keepsShownOrder: false)
    }
  }

  private func clearMediaRows() {
    cancelRowLoads()
    mediaCatalog = nil
    catalogFailureReason = nil
    cardResolver.clear()
    clearLatestMedia()
    clearContinueWatching()
  }

  /// 首页各行和卡片菜单共用这个模型。轮询结果不变时，跳过仍会发出通知的 @Published 赋值。
  private func publishIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<HomeViewModel, Value>, _ value: Value) {
    if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
  }

  /// 一轮只取一次目录。单独刷新「继续观看」也必须同时更新可播放的服务器。
  private func refreshMedia(_ refresh: MediaRefresh) async {
    guard canReadMediaRows else {
      clearMediaRows()
      return
    }
    if refresh.rows.contains(.continueWatching) {
      refreshLocalDiscs(keepingOrder: refresh == .continueWatching)
    }
    let session = apiService.sessionSnapshot()
    let request = UUID()
    let previous = rowLoads.mapValues(\.request)
    func claim(_ row: MediaServerItemRow) {
      let scope = mediaRowScope
      guard row == .latest ? scope.canReadLatest : scope.canReadContinueWatching else { return }
      rowLoads[row]?.task?.cancel()
      rowLoads[row] = RowLoad(request: request)
    }
    for row in refresh.rows { claim(row) }
    // 两个汇总行都关闭时，整页刷新仍需读取目录，供下方的媒体库使用。
    func needsCatalog() -> Bool {
      if rowLoads.values.contains(where: { $0.request == request }) { return true }
      return refresh == .both && mediaRowScope.loadsCatalogOnly
    }
    guard needsCatalog() else { return }
    // 连接池可能在本次读取返回前就发布新目录，判断另一行是否需要补读要用请求前的目录。
    let previousCatalog = mediaCatalog
    let catalog: PlaybackServerCatalog?
    var failureReason: String?
    do {
      // 轮询只更新最近添加。沿用会话内 5 分钟固定有效期，仍经连接池核对当前服务器及个人绑定。
      // 进页、主动刷新、写回和配置失败恢复都立即重读。
      let force = refresh != .latest || mediaCatalog == nil || catalogFailureReason != nil
        || continueWatchingConfigFailed || apiService.playbackServerConfigNeedsRetry
      catalog = try await apiService.sessionScope.playbackCoordinator.playbackServerCatalog(
        forceRefresh: force, waitForConnections: false)
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      Logger.error("加载媒体服务器配置失败: \(error)")
      failureReason = APIError.listFailureReason(error, content: "媒体服务器列表") ?? "媒体服务器列表加载失败，请重试"
      catalog = nil
    }
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
    guard canReadMediaRows, needsCatalog() else { return }
    publishIfChanged(\.catalogFailureReason, failureReason)
    if let catalog {
      // 原请求没点名的另一行，只有在等待期间没有更新的请求认领它时，才可以随目录变化补读。
      let changed = previousCatalog != nil && previousCatalog != catalog
      let needsContinue = continueWatchingConfigFailed || (continueWatchingCatalog.map { $0 != catalog } ?? changed)
      if refresh == .latest, needsContinue, previous[.continueWatching] == rowLoads[.continueWatching]?.request {
        claim(.continueWatching)
      }
      if refresh == .continueWatching, changed, previous[.latest] == rowLoads[.latest]?.request {
        claim(.latest)
      }
      updateCatalog(catalog)
    }
    let rows = rowLoads.compactMap { $0.value.request == request ? $0.key : nil }
    let tasks = rows.map { row in
      let task = Task {
        await self.loadRow(row, catalog: catalog, session: session, refresh: refresh)
      }
      rowLoads[row]?.task = task
      return task
    }
    await withTaskCancellationHandler {
      for task in tasks { await task.value }
    } onCancel: {
      for task in tasks { task.cancel() }
    }
  }

  /// 连接变化时重查详情链接。只有条目归属变了，才丢弃该服务器的卡片和读取结果。
  private func updateCatalog(_ catalog: PlaybackServerCatalog) {
    guard mediaCatalog != catalog else { return }
    var changed = Set<String>()
    for old in mediaCatalog?.servers ?? [] {
      let current = catalog.server(named: old.name)
      guard current != old else { continue }
      changed.insert(old.name)
      guard current?.destination != old.destination else { continue }
      _ = posterFallbacks.forget { $0.server == old.name }
      _ = continueWatchingPosterFallbacks.forget { $0.server == old.name }
      latestMediaByServer[old.name] = nil
      continueWatchingByServer[old.name] = nil
      latestFailures[old.name] = nil
      continueWatchingFailures[old.name] = nil
    }
    mediaCatalog = catalog
    if !changed.isEmpty {
      cancelLatestLinks()
      cardResolver.clear(servers: changed)
      applyLatestMediaSelection()
      applyContinueWatchingSelection()
    }
  }

  private func loadRow(
    _ row: MediaServerItemRow, catalog: PlaybackServerCatalog?, session: APIServiceSessionSnapshot,
    refresh: MediaRefresh
  ) async {
    let keepsShownOrder = refresh != .both
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
    guard let catalog else {
      switch row {
      case .latest:
        publishIfChanged(\.latestLoadFailed, true)
        publishIfChanged(\.latestFailures, markingAllFailed(latestMediaServers))
      case .continueWatching:
        continueWatchingConfigFailed = true
        publishIfChanged(\.continueWatchingLoadFailed, true)
        publishIfChanged(\.continueWatchingFailures, markingAllFailed(continueWatchingServers))
      }
      return
    }
    let servers = catalog.readableServerNames
    var read = await readServerItems(catalog, row: row, session: session)
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: session), mediaCatalog == catalog else { return }
    if row == .continueWatching {
      let coordinator = apiService.sessionScope.playbackCoordinator
      // 首屏先显示服务器结果。刷新已有本机卡片时保留原行到核对结束，避免暂时删卡导致焦点移走。
      let pending = servers.filter { read.byServer[$0] != nil && coordinator.hasLocalDiscHistory(on: $0) }
      let hasLocalCards = pending.contains { name in
        continueWatchingByServer[name]?.contains { $0.localDisc != nil } == true
      }
      if !pending.isEmpty, !hasLocalCards {
        applyContinueWatching(read, catalog: catalog, keepsShownOrder: keepsShownOrder)
      }
      for name in pending {
        guard let server = catalog.server(named: name), let items = read.byServer[name] else { continue }
        let previous = continueWatchingCatalog?.server(named: name)?.identity == server.identity
          ? continueWatchingByServer[name] ?? [] : []
        let cards = await coordinator.includingLocalDiscs(items, on: server, previous: previous)
        guard !Task.isCancelled, apiService.isSessionUnchanged(from: session), mediaCatalog == catalog else { return }
        read.byServer[name] = cards
      }
      applyContinueWatching(read, catalog: catalog, keepsShownOrder: keepsShownOrder)
    }
    // 所有可读服务器都参与补全。按配置顺序拼接，保留各服务器的原始排名。
    let titles = servers.flatMap { read.byServer[$0]?.map(\.title) ?? [] }
    apiService.accountData.collectSearchNames(titles, tier: row == .continueWatching ? .personal : .discovery)
    if row == .latest { applyLatestMedia(read, catalog: catalog, polling: refresh == .latest) }
  }

  private func applyLatestMedia(
    _ read: ServerItemsRead, catalog: PlaybackServerCatalog, polling: Bool
  ) {
    let merged = Self.mergedRow(
      read, catalog: catalog, previous: latestMediaByServer,
      previousFailures: latestFailures,
      selected: apiService.accountData.string(for: .homeLatestMediaServer) ?? selectedLatestMediaServer)
    latestMediaByServer = merged.byServer
    publishIfChanged(\.latestLoadFailed, !merged.failures.isEmpty)
    publishIfChanged(\.latestFailures, merged.failures)
    loadLatestLinks(read.byServer, catalog: catalog, polling: polling)
    publishIfChanged(\.latestMediaServers, merged.servers)
    publishIfChanged(\.displayedLatestMediaServer, merged.selected)
    applyLatestMediaSelection()
  }

  private func applyContinueWatching(
    _ read: ServerItemsRead, catalog: PlaybackServerCatalog, keepsShownOrder: Bool
  ) {
    var items = read
    if keepsShownOrder {
      for (server, fresh) in items.byServer {
        items.byServer[server] = Self.keepingShownOrder(fresh, shown: continueWatchingByServer[server] ?? [])
      }
    }
    let merged = Self.mergedRow(
      items, catalog: catalog, previous: continueWatchingByServer,
      previousFailures: continueWatchingFailures,
      selected: apiService.accountData.string(for: .homeContinueWatchingServer) ?? selectedContinueWatchingServer)
    continueWatchingByServer = merged.byServer
    publishIfChanged(\.continueWatchingLoadFailed, !merged.failures.isEmpty)
    publishIfChanged(\.continueWatchingFailures, merged.failures)
    publishIfChanged(\.continueWatchingServers, merged.servers)
    continueWatchingCatalog = catalog
    if continueWatchingConfigFailed { continueWatchingConfigFailed = false }
    publishIfChanged(\.displayedContinueWatchingServer, merged.selected)
    applyContinueWatchingSelection(keepingOrder: keepsShownOrder)
  }

  /// 页面显示期间不挪动已显示的卡：服务器按最后播放时间排序，刚播的那条会排到第一位，照搬会让聚焦的卡
  /// 从第 5 位跳到第 1 位、悬在屏幕外（焦点没变，横向行不会跟着滚）。HIG：不要在用户没操作时改变焦点。
  /// 还在的条目留在原位、换成新数据（进度）；同一部剧换了一集的（旧的那集没了），新的那集占旧卡的位置；
  /// 没了的移除；其余新出现的接在末尾。下次进入页面再按服务器顺序排。
  nonisolated static func keepingShownOrder(
    _ fresh: [MediaServerPlayItem], shown: [MediaServerPlayItem]
  ) -> [MediaServerPlayItem] {
    let freshByID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let shownIDs = Set(shown.map(\.id))
    // 服务器顺序里越靠前越是最近播放的，同一部剧同时多出几集时由最近的那集占位。
    let arrivals = fresh.filter { !shownIDs.contains($0.id) }
    let replacements = MediaServerPlayItem.episodeReplacements(
      gone: shown.filter { !freshByID.keys.contains($0.id) }, arrivals: arrivals)
    let replacingIDs = Set(replacements.values.map(\.id))
    let ordered = shown.compactMap { freshByID[$0.id] ?? replacements[$0.id] }
    return ordered + arrivals.filter { !replacingIDs.contains($0.id) }
  }

  /// 两行共用的快照与选择规则：这一轮读成功的服务器覆盖旧快照，失败/取消的保留上一轮，停用的随新列表移除；
  /// 没有可选服务器时选择清空（这一行随之为空），否则保留仍有效的旧选择，无效时选第一个。
  /// 失败原因同理：读成功的去掉，失败的换成这次的原因，取消的保留上一轮，停用的移除。
  private static func mergedRow(
    _ read: ServerItemsRead, catalog: PlaybackServerCatalog,
    previous: [String: [MediaServerPlayItem]], previousFailures: [String: RowFailure], selected: String
  ) -> (
    byServer: [String: [MediaServerPlayItem]], failures: [String: RowFailure], servers: [String], selected: String
  ) {
    let enabledServers = catalog.readableServerNames
    let enabledServerNames = Set(enabledServers)
    var byServer = previous.filter { enabledServerNames.contains($0.key) }
    var failures = previousFailures.filter { enabledServerNames.contains($0.key) }
    for (serverName, var items) in read.byServer {
      guard let destination = catalog.server(named: serverName)?.destination else { continue }
      for index in items.indices { items[index].homeDestination = destination }
      byServer[serverName] = items
      failures[serverName] = nil
    }
    failures.merge(read.failures) { _, new in new }
    let selection = enabledServers.contains(selected) ? selected : (enabledServers.first ?? "")
    return (byServer, failures, enabledServers, selection)
  }

  /// 整行没读成（读不到服务器配置）：本轮根本没到各服务器核对，已显示的每台服务器都按本轮普通失败提示，
  /// 不保留上一轮的绑定失效（避免用户重新绑定后重试遇超时仍被要求重新绑定）。
  private func markingAllFailed(_ servers: [String]) -> [String: RowFailure] {
    let failure = catalogFailureReason.map(RowFailure.read) ?? .other
    return Dictionary(servers.map { ($0, failure) }, uniquingKeysWith: { first, _ in first })
  }

  /// 个人绑定严格生效、`/mediaserver/playing` 在绑定失效时回 403 的起始版本。这句文案从 v3.2.16 才有，
  /// 但 v3.3.0 之前只给 `/browse` 等端点用，这个端点不会这样回。本轮已确认的更低版本仍按普通失败提示。
  nonisolated static let bindingInvalidMinimumBackendVersion = EmbyAccountBinding.minimumVersion

  /// 本轮版本未确认时按普通失败提示，避免仅凭上次版本就要求用户重新绑定。
  nonisolated static func rowFailure(for error: Error, version: BackendVersion) -> RowFailure {
    guard version.confirmedSupports(bindingInvalidMinimumBackendVersion), MediaServerBindingEntry.isInvalidation(error)
    else { return APIError.readFailureReason(error).map(RowFailure.read) ?? .other }
    return .bindingInvalid
  }

  /// 媒体库页两行读的是同一个形状：按服务器并发读同一个列表。
  private nonisolated enum MediaServerItemRow: Hashable, Sendable {
    case latest
    case continueWatching

    nonisolated var logName: String {
      switch self {
      case .latest: "最新媒体"
      case .continueWatching: "继续观看"
      }
    }

    @MainActor func read(
      server: String, api: APIService, session: APIServiceSessionSnapshot
    ) async throws -> [MediaServerPlayItem] {
      try api.validateSessionSnapshot(session)
      switch self {
      case .latest:
        return try await api.fetchMediaServerLatest(server: server)
      case .continueWatching:
        return try await api.fetchMediaServerPlaying(server: server, count: HomeViewModel.continueWatchingCount)
      }
    }
  }

  private struct ServerItemsRead {
    var byServer: [String: [MediaServerPlayItem]] = [:]
    var failures: [String: RowFailure] = [:]
  }

  /// 并发读各台已启用服务器的同一个列表。只有成功结果（含成功空）进快照；失败记录原因，
  /// 取消不写入（合并时保留该服务器上一轮快照与失败原因）。
  private func readServerItems(
    _ catalog: PlaybackServerCatalog, row: MediaServerItemRow, session: APIServiceSessionSnapshot
  ) async -> ServerItemsRead {
    let started = ContinuousClock.now
    return await withTaskGroup(of: (String, ServerItemOutcome).self) { group in
      for server in catalog.readableServerNames {
        group.addTask {
          let label = row.logName
          do {
            let items = try await row.read(server: server, api: self.apiService, session: session)
            return (server, .success(items))
          } catch is CancellationError {
            return (server, .cancelled)
          } catch {
            Logger.error("加载服务器 \(server) \(label)失败: \(error)")
            return (server, .failed(error))
          }
        }
      }

      var read = ServerItemsRead()
      for await (serverName, outcome) in group {
        switch outcome {
        case .success(let items):
          read.byServer[serverName] = items
        case .failed(let error):
          read.failures[serverName] = Self.rowFailure(for: error, version: apiService.backendVersion)
        case .cancelled:
          continue
        }
        // 写回资格逐服生效，列表仍按配置顺序整行发布。
        guard row == .continueWatching, !Task.isCancelled, apiService.isSessionUnchanged(from: session),
          apiService.backendVersion.confirmedSupports(Self.bindingInvalidMinimumBackendVersion),
          let server = catalog.server(named: serverName),
          read.failures[serverName] == .bindingInvalid || read.byServer[serverName] != nil else { continue }
        apiService.sessionScope.playbackCoordinator.updateBindingInvalid(
          read.failures[serverName] == .bindingInvalid, for: server, observedAt: started)
      }
      return read
    }
  }

  private enum ServerItemOutcome {
    case success([MediaServerPlayItem])
    case failed(Error)
    case cancelled
  }

  /// 当前账号不能读取目录时清空两行，不算加载失败。
  private func clearLatestMedia() {
    cancelLatestLinks()
    latestMediaByServer = [:]
    latestMediaServers = []
    latestLoadFailed = false
    if !latestFailures.isEmpty { latestFailures = [:] }
    if displayedLatestMediaServer != "" { displayedLatestMediaServer = "" }
    if !latestMedia.isEmpty { latestMedia = [] }
    if !posterFallbacks.isEmpty {
      objectWillChange.send()
      posterFallbacks.clear()
    }
  }

  private func clearContinueWatching() {
    localDiscCards = []
    continueWatchingByServer = [:]
    continueWatchingServers = []
    continueWatchingCatalog = nil
    continueWatchingConfigFailed = false
    continueWatchingLoadFailed = false
    if !continueWatchingFailures.isEmpty { continueWatchingFailures = [:] }
    if displayedContinueWatchingServer != "" { displayedContinueWatchingServer = "" }
    if !continueWatching.isEmpty { continueWatching = [] }
    if !continueWatchingPosterFallbacks.isEmpty {
      objectWillChange.send()
      continueWatchingPosterFallbacks.clear()
    }
  }

  /// 这一行要显示的条目就是选中服务器的快照；没有选中服务器时这一行为空。
  private static func selectedItems(
    _ selected: String, byServer: [String: [MediaServerPlayItem]]
  ) -> [MediaServerPlayItem] {
    selected.isEmpty ? [] : (byServer[selected] ?? [])
  }

  private func applyLatestMediaSelection() {
    let newMedia = Self.selectedItems(selectedLatestMediaServer, byServer: latestMediaByServer)
    publishIfChanged(\.latestMedia, newMedia)
  }

  /// 纯 MP 原盘没有服务器归属。只在展示时追加，服务器的选择、排序、失败快照都保持独立。
  private func refreshLocalDiscs(keepingOrder: Bool) {
    let cards = mediaRowScope.canReadContinueWatching && apiService.isValid
      && apiService.playbackAvailability.isEnabled() && apiService.canReadLocalDisc
      ? apiService.sessionScope.playbackCoordinator.localDiscCards(limit: Self.continueWatchingCount) : []
    let next = keepingOrder ? Self.keepingShownOrder(cards, shown: localDiscCards) : cards
    guard localDiscCards != next else { return }
    localDiscCards = next
    applyContinueWatchingSelection(keepingOrder: keepingOrder)
  }

  func hideLocalDiscCard(_ card: DiscHomeCard) -> Bool {
    guard apiService.isValid, localDiscCards.contains(where: { $0.discHomeCard == card }) else { return false }
    let saved = apiService.sessionScope.playbackCoordinator.hideLocalDiscCard(card)
    refreshLocalDiscs(keepingOrder: true)
    return saved
  }

  /// 服务器只给顺序，不提供时间。一周内看过的最近一张蓝光原盘放在最前，其余接在服务器的条目后面。
  nonisolated static func merging(
    _ discs: [MediaServerPlayItem], into remote: [MediaServerPlayItem], now: Date = .now
  ) -> [MediaServerPlayItem] {
    let isRecent = discs.first?.discHomeCard?.watchedAt.map { now.timeIntervalSince($0) < 7 * 24 * 3600 } == true
    let leading = isRecent ? 1 : 0
    return discs.prefix(leading) + remote + discs.dropFirst(leading)
  }

  private func applyContinueWatchingSelection(keepingOrder: Bool = false) {
    let remote = Self.selectedItems(selectedContinueWatchingServer, byServer: continueWatchingByServer)
    let merged = Self.merging(localDiscCards, into: remote)
    let newItems = keepingOrder && !localDiscCards.isEmpty
      ? Self.keepingShownOrder(merged, shown: continueWatching) : merged
    publishIfChanged(\.continueWatching, newItems)
  }

  /// 指定服务器上这个条目能在应用内播放时的条目 ID；不能播放时为 nil。
  /// 服务器由调用方给：媒体库页两行各有自己的选择，条目 ID 只在它自己的服务器上有意义。
  func inAppPlaybackItemID(_ item: MediaServerPlayItem, server: String) -> String? {
    Self.inAppPlaybackItemID(
      item, server: server, playableServers: inAppPlayableServers, serverType: mediaCatalog?.server(named: server)?.type,
      canRequestSuperUserEndpoints: apiService.canRequestSuperUserEndpoints,
      backendVersion: apiService.backendVersion)
  }

  /// 识别详情和搜索也会按条目编号查服务器，不依赖应用内播放开关。
  func serverItemID(_ item: MediaServerPlayItem, server: String) -> String? {
    Self.serverItemID(item, serverType: mediaCatalog?.server(named: server)?.type)
  }

  private static func serverItemID(
    _ item: MediaServerPlayItem, serverType: String?, playbackVersion: BackendVersion? = nil
  ) -> String? {
    let configured = serverType.map { MediaServerType(rawValue: $0.lowercased()) }
    if let configured, let reported = item.serverType, configured != reported { return nil }
    let type = item.serverType ?? configured
    if let playbackVersion, let type, type != .emby {
      let minimum = type == .trimemedia
        ? InAppPlaybackAvailability.trimemediaStreamMinimumVersion : InAppPlaybackAvailability.moviePilotMinimumVersion
      guard playbackVersion.supportsReading(minimum) else { return nil }
    }
    return item.playbackItemID(for: type)
  }

  static func inAppPlaybackItemID(
    _ item: MediaServerPlayItem, server: String, playableServers: Set<String>, serverType: String? = nil,
    canRequestSuperUserEndpoints: Bool, backendVersion: BackendVersion
  ) -> String? {
    let availability = InAppPlaybackAvailability(
      canRequestSuperUserEndpoints: canRequestSuperUserEndpoints, backendVersion: backendVersion)
    guard playableServers.contains(server), item.playbackKind != nil, item.playbackKind != .season,
      item.playbackKind == .video ? availability.isEnabled() : availability.offers(mediaType: item.type)
    else { return nil }
    return serverItemID(item, serverType: serverType, playbackVersion: backendVersion)
  }

  /// 已有应用内播放入口但编号或类型不可信时保留详情入口。
  private func needsDetailFallback(_ item: MediaServerPlayItem, server: String) -> Bool {
    guard inAppPlayableServers.contains(server), apiService.playbackAvailability.offers(mediaType: item.type)
    else { return false }
    return item.playbackKind == .series || inAppPlaybackItemID(item, server: server) == nil
  }

  /// 只处理本轮成功读取的服务器。轮询按变化补查编号，进页和重试仍核实整行。
  private func loadLatestLinks(
    _ latestByServer: [String: [MediaServerPlayItem]], catalog: PlaybackServerCatalog, polling: Bool
  ) {
    // 慢连接的一次批查可能跨过下一轮轮询。相同列表沿用在途任务，避免每轮取消再重发。
    if polling, loadingLinks?.items == latestByServer { return }
    cancelLatestLinks()
    let task = Task { [weak self] in
      for (name, items) in latestByServer {
        guard let server = catalog.playableServer(named: name) else { continue }
        await self?.loadLibraryLinks(for: items, on: server, source: polling ? .poll : .refresh)
      }
      if !Task.isCancelled { self?.loadingLinks = nil }
    }
    loadingLinks = (latestByServer, task)
  }

  /// 这个库的服务器当前怎么连；不能在应用内播放，或同名配置已经改指别的服务器时为 nil。
  func playableServer(for server: MediaLibraryServer) -> PlaybackServer? {
    guard let current = mediaCatalog?.playableServer(named: server.name), current.destination == server.destination
    else { return nil }
    return current
  }

  func recognitionServer(for library: MediaLibrary) -> PlaybackServer? {
    allowsLibraryRecognition(in: library) ? playableServer(for: library.server) : nil
  }

  func allowsLibraryRecognition(in library: MediaLibrary?) -> Bool {
    guard let library else { return true }
    return LibraryMoviePreferences.shared.recognizes(library, baseURL: apiService.baseURL)
  }

  /// 列表只批量读取媒体服务器的元数据，不按标题搜索。
  @discardableResult
  func loadLibraryLinks(
    for items: [MediaServerPlayItem], on server: PlaybackServer, library: MediaLibrary? = nil,
    source: LibraryCardResolver.BatchSource = .library
  ) async -> Bool {
    guard !Task.isCancelled, apiService.accessPolicy.canViewDetails, allowsLibraryRecognition(in: library),
      mediaCatalog?.playableServer(named: server.name)?.destination == server.destination else { return false }
    let cards = items.compactMap { item -> (id: String, item: MediaServerPlayItem)? in
      guard item.playbackKind != .episode, item.playbackKind != .video,
        let id = inAppPlaybackItemID(item, server: server.name) else { return nil }
      return (id, item)
    }
    return await cardResolver.preload(cards, on: server, source: source)
  }

  /// SwiftUI 的卡片任务只取消自己提交的这一轮，避免旧卡失焦时取消新卡的工作。
  func focusCard(
    _ item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination?, resume: Bool = false,
    library: MediaLibrary? = nil
  ) async {
    guard !item.isCollection, item.playbackKind != .video, !Task.isCancelled, apiService.isValid,
      let destination = cardServer(for: item, named: server, origin: origin)?.destination else { return }
    let coordinator = apiService.sessionScope.playbackCoordinator
    guard coordinator.isCurrentDestination(destination) else { return }
    var target: PlaybackTarget?
    if resume, case .play(let playback) = continueWatchingAction(for: item, server: server) {
      target = playback
    }
    var recognize: LibraryCardFocusScheduler.OnDwell?
    if item.playbackKind != .season, cardResolver.canAutoRecognize(in: library) {
      recognize = { [weak self] media in
        guard let self else { return }
        if resume, media?.knownWorkID == nil, !self.needsResumeArtwork(item, server: server) { return }
        _ = try? await self.resolveCard(
          item, server: server, origin: destination, resume: resume, library: library, trigger: .focus(media))
      }
    }
    guard let task = coordinator.focusCard(target, onDwell: recognize) else { return }
    await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
  }

  /// 长按始终允许复查，且只更新这张卡的结果，不触发播放。
  func recognizeManually(
    _ item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination?, resume: Bool = false,
    attempt: MediaActionAttempt? = nil
  ) async throws -> Bool {
    try await resolveCard(
      item, server: server, origin: origin, resume: resume, trigger: .manual(attempt)).link.tmdbID != nil
  }

  private func resolveCard(
    _ item: MediaServerPlayItem, server name: String, origin: PlaybackServer.Destination?,
    resume: Bool = false, library: MediaLibrary? = nil, trigger: LibraryCardResolver.Trigger
  ) async throws -> LibraryCardResolver.Result {
    guard item.playbackKind != .video, let server = cardServer(for: item, named: name, origin: origin)
    else { throw CancellationError() }
    let usesServerIdentity = resume || item.isMovieOrSeries || item.needsSeriesTitle
      || (item.playbackKind == .episode && trigger.isExplicit)
    let id = usesServerIdentity ? serverItemID(item, server: name) : inAppPlaybackItemID(item, server: name)
    let result = try await cardResolver.resolve(item, on: server, itemID: id, resume: resume, library: library, trigger: trigger)
    if resume, needsResumeArtwork(item, server: name), let id = result.link.tmdbID {
      loadContinueWatchingPosterFallback(for: item, server: name, tmdbID: id)
    }
    return result
  }

  private func needsResumeArtwork(_ item: MediaServerPlayItem, server: String) -> Bool {
    item.image?.nilIfBlank == nil || continueWatchingPosterFallbacks.contains(Self.itemKey(server: server, itemID: item.id))
  }

  private static func itemKey(server: String, itemID: String) -> String { "\(server)|\(itemID)" }

  func hasConfirmedLink(for item: MediaServerPlayItem, server: String) -> Bool {
    guard let id = serverItemID(item, server: server) else { return false }
    return cardResolver.link(for: item, server: server, playableID: id)?.isConfirmedByItem == true
  }

  /// 这张卡对应的条目按下做什么；还没读到或不能在应用内播放时为 nil。
  func libraryLink(for item: MediaServerPlayItem, server: String) -> LibraryItemLink? {
    guard inAppPlaybackItemID(item, server: server) != nil else { return nil }
    return posterLink(for: item, server: server)
  }

  /// 「继续观看」卡片按下做什么。
  enum ContinueWatchingAction: Equatable {
    /// 在应用内从上次的位置接着播（起播位置由 `PlaybackResumePolicy` 决定）。
    case play(PlaybackTarget)
    case detail

    /// 剧照角标上的图标，标出按下会做什么：接着播是播放图标，
    /// 打开详情页不带图标（同 `MediaCard` 的约定）。
    var badgeIcon: String? {
      switch self {
      case .play: AppSymbol.play
      case .detail: nil
      }
    }

    /// 无障碍提示：说出按下会做什么。
    var accessibilityHint: String {
      switch self {
      case .play: "接着播放"
      case .detail: "打开详情"
      }
    }
  }

  /// 当前目录中的目标。首页行可能还没读到这个目录的条目。
  func mediaServerDestination(named server: String) -> PlaybackServer.Destination? {
    mediaCatalog?.server(named: server)?.destination
  }

  /// 首页卡片和菜单各自持有的来源都必须与当前目录一致。仅轮换密钥不改变条目归属。
  private func cardServer(
    for item: MediaServerPlayItem, named name: String, origin: PlaybackServer.Destination? = nil
  ) -> PlaybackServer? {
    guard let server = mediaCatalog?.server(named: name),
      item.homeDestination == nil || item.homeDestination == server.destination,
      origin == nil || origin == server.destination else { return nil }
    return server
  }

  /// 能在应用内播放就直接续播。不能续播时，点按和长按的「详情」走同一入口。
  func continueWatchingAction(for item: MediaServerPlayItem, server: String) -> ContinueWatchingAction {
    if let card = item.discHomeCard {
      guard apiService.isValid, apiService.playbackAvailability.isEnabled(), apiService.canReadLocalDisc,
        localDiscCards.contains(where: { $0.discHomeCard == card }),
        let target = card.inventory.target(card.episode) else { return .detail }
      return .play(target)
    }
    if needsDetailFallback(item, server: server) { return .detail }
    if let itemID = inAppPlaybackItemID(item, server: server),
      let destination = cardServer(for: item, named: server)?.destination
    {
      // 电视剧的续播条目是单集：走带剧集上下文的那条，起播前认出这一集就有选集和连播。
      return .play(
        item.type == "电视剧"
          ? .serverEpisode(serverName: server, itemID: itemID, destination: destination)
          : .serverItem(serverName: server, itemID: itemID, destination: destination, fileOnly: true))
    }
    return .detail
  }

  /// 优先使用服务器确认的作品身份，其次是服务器片名，最后才退回卡片片名。
  func mediaServerSearchInfo(
    for item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination? = nil, resume: Bool = true
  ) async -> MediaInfo? {
    let input = LibraryRecognitionInput(item, resume: resume)
    let byTitle = MediaInfo(title: input.title, type: input.type, year: input.year)
    let fallback = byTitle.hasResourceSearchTarget ? byTitle : nil
    guard let itemID = serverItemID(item, server: server),
      let destination = cardServer(for: item, named: server, origin: origin)?.destination
    else { return fallback }
    let snapshot = apiService.sessionSnapshot()
    let work = await apiService.sessionScope.playbackCoordinator.lookupServerWork(
      serverName: server, itemID: itemID, destination: destination)
    guard apiService.isSessionUnchanged(from: snapshot) else { return nil }
    if let identity = work?.identity { return identity }
    guard let work, let title = work.title else { return fallback }
    let year = title == byTitle.resourceSearchTitle && work.type == input.type ? input.year : nil
    return MediaInfo(title: title, type: work.type, year: year)
  }

  enum CardDestination {
    case detail(MediaInfo)
    case libraryMovie(LibraryMovie)
  }

  /// 竖卡和「继续观看」的详情共用详情分流。续播本身不经过这里。
  func cardDestination(
    for item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination? = nil, using handler: MediaActionHandler,
    source: MediaActionSource?, library: MediaLibrary? = nil, resume: Bool = false
  ) async -> CardDestination? {
    guard source?.isCurrent ?? true, !Task.isCancelled else { return nil }
    guard let destination = cardServer(for: item, named: server, origin: origin)?.destination else {
      // 无来源的普通卡片仍需提示详情权限。来源失效的旧卡和仅支持媒体库详情的视频直接退出。
      if origin == nil, item.homeDestination == nil, item.playbackKind != .video {
        _ = apiService.requireDetailAccess()
      }
      return nil
    }
    var movie: LibraryMovie?
    if item.playbackKind != nil {
      guard canReadMediaRows, apiService.sessionScope.playbackCoordinator.isCurrentDestination(destination) else { return nil }
      let entry = LibraryMovie(
        server: MediaLibraryServer(name: server, destination: destination),
        itemID: serverItemID(item, server: server), card: item.favoriteSnapshot(continuing: resume), library: library)
      if entry.isVideo || LibraryMoviePreferences.shared.opensLibraryDetail || !allowsLibraryRecognition(in: library)
        || !apiService.accessPolicy.canViewDetails {
        return .libraryMovie(entry)
      }
      movie = entry
    }
    guard apiService.requireDetailAccess() else { return nil }
    // 收藏的季名可能只有「第一季」。沿用父剧识别与选季提示，媒体库入口始终保留原始季。
    var lookup = item
    var season = item.browseSeason
    if item.playbackKind == .season, let movie {
      if let owner = item.browseSeriesID {
        lookup = MediaServerPlayItem(id: owner, title: item.title, type: "电视剧", server_type: item.serverType,
          item_id: FlexibleString(owner), item_type: "Series", server: server)
        lookup.needsSeriesTitle = item.needsSeriesTitle
      } else {
        let detail = try? await apiService.sessionScope.playbackCoordinator.libraryMovieDetail(movie)
        guard !Task.isCancelled, source?.isCurrent ?? true,
          apiService.sessionScope.playbackCoordinator.isCurrentDestination(movie.server.destination) else { return nil }
        guard let detail, let series = MediaServerPlayItem(seriesOf: detail) else { return .libraryMovie(movie) }
        lookup = series
        season = detail.season_number
      }
    }
    let playback = resume ? nil : libraryPlaybackTarget(for: lookup, server: server, destination: destination)
    let attempt = handler.beginRecognition(source: source)
    defer { handler.endRecognition(attempt) }
    let resolved: LibraryCardResolver.Result
    do {
      let trigger: LibraryCardResolver.Trigger = playback == nil ? .detail(attempt) : .press(attempt)
      resolved = try await resolveCard(
        lookup, server: server, origin: destination, resume: resume, library: movie?.library, trigger: trigger)
    } catch is CancellationError {
      return nil
    } catch {
      guard attempt.canPublish else { return nil }
      if let movie { return .libraryMovie(movie) }
      handler.reportRecognitionFailure(attempt)
      return nil
    }
    switch resolved.link {
    case .detail(let tmdbID, let mediaType):
      // 详情页核对出认错时按这里的片名和年份记，要和识别时用的一致。
      let input = LibraryRecognitionInput(lookup, resume: resume, seriesTitle: resolved.seriesTitle)
      let typed = resume && resolved.isConfirmedByItem
        ? MediaInfo(tmdb_id: tmdbID, source: "themoviedb", title: item.title, type: mediaType)
        : MediaInfo(title: input.title, type: mediaType, year: input.year)
      guard var target = await handler.getTMDBJumpTarget(
        for: typed, targetTmdbId: tmdbID, source: source, attempt: attempt) else { return nil }
      target.libraryCardServer = server
      target.libraryCardDestination = destination
      target.libraryMovie = movie
      // 单季和单集的编号都不能用来收藏整剧。
      if item.playbackKind == .season {
        target.tmdbSeasonHint = season
        target.librarySeriesHint = serverItemID(lookup, server: server).map { .confirmed($0) }
      } else if (resume && item.playbackKind != .movie) || item.playbackKind == .episode {
        target.librarySeriesHint = seriesHint(item, server: server, result: resolved)
      } else {
        if let file = playback?.serverFile {
          target.libraryItemHint = MediaServerItemRef(itemID: file.itemID, server: file.server, origin: .server(destination))
        }
        target.libraryJumpSnapshot = libraryJumpSnapshot(
          for: item, server: server, confirmedByNavigation: resolved.isConfirmedByItem)
      }
      if resolved.isConfirmedByItem { target.nameRecognitionCheck = nil }
      return .detail(target)
    case .libraryOnly:
      if let movie { return .libraryMovie(movie) }
      handler.showTMDBNotFoundAlert = true
      return nil
    }
  }

  private func seriesHint(
    _ item: MediaServerPlayItem, server: String, result: LibraryCardResolver.Result
  ) -> MediaInfo.LibrarySeriesHint? {
    if let id = result.seriesItemID?.nilIfBlank { return .confirmed(id) }
    return item.favoriteTarget(on: server).map { .child($0.itemID) }
  }

  func libraryPlaybackTarget(
    for item: MediaServerPlayItem, server: String, destination: PlaybackServer.Destination?
  ) -> PlaybackTarget? {
    guard let destination, let id = inAppPlaybackItemID(item, server: server) else { return nil }
    if item.playbackKind == .episode {
      return .serverEpisode(serverName: server, itemID: id, destination: destination)
    }
    return .serverItem(serverName: server, itemID: id, destination: destination, fileOnly: item.playbackKind == .movie)
  }

  /// 卡片跳转快照：编号优先 `item_id`，没有时用 Plex 的 `raw_id`。卡片链接只有能解析成条目深链时才算，
  /// 裸 `plex://` 只打开 App 首页，不能当成条目链接。
  func libraryJumpSnapshot(
    for item: MediaServerPlayItem, server: String, confirmedByNavigation: Bool
  ) -> LibraryJumpSnapshot? {
    guard canReadMediaRows, apiService.usesMediaServer(server),
      let itemID = item.playbackItemID ?? trimmedNonEmpty([item.item_id?.value, item.raw_id?.value])
    else { return nil }
    var appLink: URL?
    if case .url(let url) = MediaLibraryAppLink.resolve(
      serverType: item.serverType, link: item.link, itemID: item.item_id?.value,
      serverID: item.server_id?.value, rawID: item.raw_id?.value)
    {
      appLink = url
    }
    return LibraryJumpSnapshot(
      server: server, serverType: item.serverType, itemID: itemID,
      appLink: appLink, isConfirmedByNavigation: confirmedByNavigation)
  }

  func posterFallbackURL(for item: MediaServerPlayItem, server: String) -> URL? {
    posterFallbackSource(for: item, server: server)?.resolveURLs(using: apiService).first
  }

  /// 「最近添加」补图的可重算来源；配置切换后详情页按原始 TMDB 海报路径重算地址。
  func posterFallbackSource(for item: MediaServerPlayItem, server: String) -> MediaDetailEntryPosterSource? {
    guard item.playbackKind != .video else { return nil }
    let key = Self.itemKey(server: server, itemID: item.id)
    if let path = posterFallbacks.path(for: key) {
      return .mediaPoster(path)
    }
    return posterFallbacks.url(for: key).map { .fixed($0) }
  }

  /// 缺图只用已有编号或历史匹配。批量编号和聚焦识别发布后都会补齐待取的图。
  @discardableResult
  func loadPosterFallback(for item: MediaServerPlayItem, server: String) -> Task<Void, Never>? {
    guard item.playbackKind != .video else { return nil }
    let key = Self.itemKey(server: server, itemID: item.id)
    let link = posterLink(for: item, server: server)
    let identity = PosterRequestIdentity(item: item, server: server, link: link)
    guard let ticket = posterFallbacks.beginLoad(key: key, identity: identity) else { return nil }
    let snapshot = apiService.sessionSnapshot()
    return Task { [weak self] in
      guard let self else { return }
      let artwork = await self.artworkLink(for: identity, resume: false)
      let path = await self.tmdbPosterPath(for: item, link: artwork)
      guard self.apiService.isSessionUnchanged(from: snapshot) else { return }
      // 只有新路径能解析出有效海报地址时才替换；TMDb 编号还没读到（link 为 nil）时找失败，
      // 将之前按别的身份找到的路径和地址一起保留，避免混用无效路径与旧地址。
      let resolved: (url: URL?, path: String?)
      if let path, let url = self.apiService.getPosterImageUrl(posterPath: path) {
        resolved = (url, path)
      } else if link == nil {
        resolved = (self.posterFallbacks.url(for: key), self.posterFallbacks.path(for: key))
      } else {
        resolved = (nil, nil)
      }
      var updated = self.posterFallbacks
      if updated.apply(url: resolved.url, path: resolved.path, for: ticket) {
        self.objectWillChange.send()
        self.posterFallbacks = updated
      }
    }
  }

  /// 海报和剧照按服务器、条目和已有作品编号区分。
  /// 标题和年份影响历史匹配，单纯刷新播放进度不重找。
  private struct PosterRequestIdentity: Equatable {
    let item: MediaServerPlayItem
    let server: String
    let link: LibraryItemLink?

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.server == rhs.server && lhs.link == rhs.link && lhs.item.playbackItemID == rhs.item.playbackItemID
        && lhs.item.title == rhs.item.title && lhs.item.type == rhs.item.type && lhs.item.subtitle == rhs.item.subtitle
    }
  }

  private func posterLink(for item: MediaServerPlayItem, server: String, resume: Bool = false) -> LibraryItemLink? {
    cardResolver.link(for: item, server: server, playableID: serverItemID(item, server: server), resume: resume)?.link
  }

  private func artworkLink(for request: PosterRequestIdentity, resume: Bool) async -> LibraryItemLink? {
    if let link = request.link { return link }
    guard let server = cardServer(for: request.item, named: request.server) else { return nil }
    return await cardResolver.savedArtworkLink(for: request.item, on: server, resume: resume)
  }

  /// `server` 上的条目身份读到或变了以后，对报过缺图、当时身份不同的卡片按新身份重找海报。
  private func refreshPosterFallbacks(on server: String) {
    for request in posterFallbacks.identities where request.server == server {
      guard posterLink(for: request.item, server: server) != request.link else { continue }
      loadPosterFallback(for: request.item, server: server)
    }
    for request in continueWatchingPosterFallbacks.identities where request.server == server {
      guard let id = posterLink(for: request.item, server: server, resume: true)?.tmdbID,
        id != request.link?.tmdbID else { continue }
      loadContinueWatchingPosterFallback(for: request.item, server: server, tmdbID: id)
    }
  }

  private func tmdbPosterPath(for item: MediaServerPlayItem, link: LibraryItemLink?) async -> String? {
    guard case .detail(let tmdbID, let type) = link, !Task.isCancelled else { return nil }
    return try? await apiService.cachedTmdbPosterPath(tmdbID: tmdbID, type: type.nilIfBlank ?? item.type)
  }

  // MARK: - 「继续观看」的补图

  /// 「继续观看」卡片的剧照读不出来时改用的 TMDB 背景图（详情页同一张）；还没找到时为 nil。
  func continueWatchingPosterFallbackURL(for item: MediaServerPlayItem, server: String) -> URL? {
    continueWatchingPosterFallbackSource(for: item, server: server)?.resolveURLs(using: apiService).first
  }

  /// 「继续观看」补图的可重算来源；配置切换后详情页按原始 TMDB 背景路径重算地址。
  func continueWatchingPosterFallbackSource(
    for item: MediaServerPlayItem, server: String
  ) -> MediaDetailEntryPosterSource? {
    let key = Self.itemKey(server: server, itemID: item.id)
    if let path = continueWatchingPosterFallbacks.path(for: key) {
      return .backdrop(path)
    }
    return continueWatchingPosterFallbacks.url(for: key).map { .fixed($0) }
  }

  /// 剧照与普通海报共用已有作品编号和历史结果。单集编号不能作为整剧编号。
  func loadContinueWatchingPosterFallback(for item: MediaServerPlayItem, server: String, tmdbID: Int? = nil) {
    let key = Self.itemKey(server: server, itemID: item.id)
    let type = LibraryRecognitionInput(item, resume: true).type
    let link = tmdbID.map { LibraryItemLink.detail(tmdbID: $0, mediaType: type ?? "") }
      ?? posterLink(for: item, server: server, resume: true)
    if link == nil, continueWatchingPosterFallbacks.contains(key) { return }
    let identity = PosterRequestIdentity(item: item, server: server, link: link)
    guard let ticket = continueWatchingPosterFallbacks.beginLoad(key: key, identity: identity) else { return }
    let snapshot = apiService.sessionSnapshot()
    Task { [weak self] in
      guard let self, let id = await self.artworkLink(for: identity, resume: true)?.tmdbID else { return }
      let path = try? await self.apiService.cachedTmdbBackdropPath(tmdbID: id, type: type)
      guard self.apiService.isSessionUnchanged(from: snapshot) else { return }
      // 与详情页 Hero 用同一个 URL（original）：开启全局图片缓存时共用 MP 服务端缓存，否则两边都直连 TMDB；
      // 客户端由 DownsamplingImageProcessor 按卡片尺寸缩放。
      let url = path.flatMap { self.apiService.getBackdropImageUrl(backdropPath: $0) }
      var updated = self.continueWatchingPosterFallbacks
      if updated.apply(url: url, path: path, for: ticket) {
        self.objectWillChange.send()
        self.continueWatchingPosterFallbacks = updated
      }
    }
  }

  /// 该服务器类型是否已知支持在 tvOS 打开媒体库深链（静态能力，不依赖具体链接）
  static func supportsMediaLibraryDeepLink(serverType: MediaServerType?) -> Bool {
    MediaLibraryAppLink.isSupported(serverType: serverType)
  }

  func canOpenMediaLibrary(_ item: MediaServerPlayItem, server: String? = nil) -> Bool {
    canReadMediaRows && (server ?? item.server).map(apiService.usesMediaServer) != false
      && Self.supportsMediaLibraryDeepLink(serverType: item.serverType)
  }

  func openMediaItem(
    _ item: MediaServerPlayItem, server: String? = nil,
    using openURL: OpenURLAction,
    onFailure: @escaping (String) -> Void
  ) {
    guard canReadMediaRows, (server ?? item.server).map(apiService.usesMediaServer) != false else { return }
    let outcome = MediaLibraryAppLink.resolve(
      serverType: item.serverType, link: item.link, itemID: item.item_id?.value,
      serverID: item.server_id?.value, rawID: item.raw_id?.value)
    switch outcome {
    case .url(let url), .appOnly(let url):
      openURL(url) { accepted in
        if !accepted { onFailure(MediaLibraryAppLink.openFailureMessage) }
      }
    case .failure(let message):
      onFailure(message)
    }
  }
}

/// 卡片缺图时的补图缓存：同一身份找到了就不再找，失败等下次 report 时再试。
/// 用值类型保存，避免 `HomeViewModel` 的 `nonisolated deinit` 释放引用类型时触发 tvOS 18 的
/// 隔离析构崩溃；异步取图、会话复核和写回通知由 `HomeViewModel` 在 MainActor 上完成。
struct ImageFallbackStore<Identity: Equatable> {
  /// 一次取图：卡片、身份和发起序号。写回时要是这张卡最新的一次，之后重新发起或被清掉的都写不回来——
  /// 清图后同一身份马上重找时，清图前发出的那次也不能把旧结果写回去。
  struct Ticket: Equatable {
    let key: String
    let identity: Identity
    fileprivate let serial: Int
  }

  private var requests: [String: Ticket] = [:]
  private var urls: [String: URL] = [:]
  private var paths: [String: String] = [:]
  private var nextSerial = 0

  func contains(_ key: String) -> Bool { requests[key] != nil }
  func url(for key: String) -> URL? { urls[key] }
  func path(for key: String) -> String? { paths[key] }

  var isEmpty: Bool { requests.isEmpty && urls.isEmpty }

  /// 报过缺图的身份（「最近添加」读到新编号后据此重找）。
  var identities: [Identity] { requests.values.map(\.identity) }

  /// 开始一次取图；同一身份已经找到了就不再找（卡片滚回来会再报一次），返回 nil。
  mutating func beginLoad(key: String, identity: Identity) -> Ticket? {
    if requests[key]?.identity == identity, urls[key] != nil { return nil }
    nextSerial += 1
    let ticket = Ticket(key: key, identity: identity, serial: nextSerial)
    requests[key] = ticket
    return ticket
  }

  /// 写回结果；这次取图已经不是这张卡最新的一次、或结果没变时返回 false，调用方据此决定是否重绘。
  mutating func apply(url: URL?, path: String? = nil, for ticket: Ticket) -> Bool {
    let key = ticket.key
    let resolvedPath = (url != nil && path?.isEmpty == false) ? path : nil
    guard requests[key] == ticket, urls[key] != url || paths[key] != resolvedPath else { return false }
    urls[key] = url
    paths[key] = resolvedPath
    return true
  }

  /// 丢掉身份满足条件的结果（例如它依据的名称识别被证实认错），同一身份之后可以重找，
  /// 还没返回的取图也作废。有丢掉时返回 true。
  mutating func forget(where shouldForget: (Identity) -> Bool) -> Bool {
    let keys = requests.filter { shouldForget($0.value.identity) }.map(\.key)
    for key in keys {
      requests[key] = nil
      urls[key] = nil
      paths[key] = nil
    }
    return !keys.isEmpty
  }

  mutating func clear() {
    requests = [:]
    urls = [:]
    paths = [:]
  }
}
