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
    isLoading && continueWatchingServers.isEmpty && latestMediaServers.isEmpty
  }
  var canReadMediaRows: Bool { apiService.playbackAvailability.canReadMediaRows }
  var mediaRowScope: InAppPlaybackAvailability.HomeMediaRowScope { apiService.playbackAvailability.homeMediaRowScope }
  /// 能列出库和库里内容的服务器，按配置顺序；MoviePilot 版本不够时为空。
  var mediaLibraryServers: [MediaLibraryServer] {
    guard apiService.playbackAvailability.canBrowseLibraries, let mediaCatalog else { return [] }
    return mediaCatalog.browsableServers
  }
  /// 当前目录中能在应用内播放的媒体服务器名称。
  var inAppPlayableServers: Set<String> { mediaCatalog?.playableNames ?? [] }
  /// 能在应用内播放的服务器上，「最近添加」和各个库的条目按下做什么（有没有 TMDB 编号），键见 `itemKey`。读列表时一起读（见 `loadLibraryLinks`）。
  @Published private(set) var libraryLinks: [String: ResolvedLibraryLink] = [:]
  /// 一张卡片按下做什么，连同这个结论的来历。两者来自同一次读取，一起写、一起换，不会一个新一个旧。
  nonisolated struct ResolvedLibraryLink: Equatable, Sendable {
    let link: LibraryItemLink
    /// TMDB 编号来自条目自己的外部编号（不是按片名识别）：详情页可以据此确认卡片链接指向当前作品。
    let isConfirmedByItem: Bool
  }
  private var libraryLinksTask: Task<Void, Never>?
  /// 批量读取的条目可能部分重叠。只有各条目最后一次发起的批次能发布，片名识别也沿用同一次归属。
  private var linkReaders: [String: UUID] = [:]
  /// 「最近添加」里海报读不出来的条目改用的 TMDB 海报，键见 `itemKey`。
  private var posterFallbacks = ImageFallbackStore<PosterRequestIdentity>()
  /// 「继续观看」里剧照读不出来的条目改用的 TMDB 背景图（详情页同一张），键见 `itemKey`。
  private var continueWatchingPosterFallbacks = ImageFallbackStore<ContinueWatchingPosterIdentity>()

  private let apiService: APIService
  /// 「继续观看」一行最多读多少条：横排一次只露 4 张，20 条够翻几屏。
  static let continueWatchingCount = 20
  private var latestMediaByServer: [String: [MediaServerPlayItem]] = [:]
  private var continueWatchingByServer: [String: [MediaServerPlayItem]] = [:]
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
    self.displayedLatestMediaServer = service.accountData.string(for: .homeLatestMediaServer) ?? ""
    self.displayedContinueWatchingServer = service.accountData.string(for: .homeContinueWatchingServer) ?? ""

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
      .map(\.readable)
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] _ in
        guard let self else { return }
        if self.canReadMediaRows { self.objectWillChange.send() } else { self.clearMediaRows() }
      }
      .store(in: &cancellables)

    // 设置里的应用内播放开关变了：重绘卡片的点击方式和长按菜单（是否能在应用内播放每次都现读）。
    NotificationCenter.default.publisher(for: PlaybackPreferences.inAppPlaybackDidChangeNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.objectWillChange.send() }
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
    // 还在识别的那批链接可能带着这个编号，发布后会把刚清掉的链接写回去：整批作废，等下一轮重读。
    // 还没有链接的卡片按下时现读，不受影响。
    libraryLinksTask?.cancel()
    libraryLinksTask = nil
    let isRejected: (LibraryItemLink?) -> Bool = { link in
      guard case .detail(let id, let mediaType) = link else { return false }
      return id == check.target.id && MediaTitleMatching.mediaKind(mediaType) == check.target.type
    }
    // 按目标编号清、不逐张比来源：同一编号的其他卡片多清了，重新识别会拿回同样的结果；认错本身也很少。
    let kept = libraryLinks.filter { _, resolved in resolved.isConfirmedByItem || !isRejected(resolved.link) }
    if kept.count != libraryLinks.count { libraryLinks = kept }
    // 海报：链接指向被拒的条目，或没读到链接、直接按这个来源的片名识别补的。先丢掉已经补上的图再重找：
    // 没读到链接的卡片重找时身份不变，不丢的话会当成已经找到、不再找。
    let affected = posterFallbacks.identities.filter { request in
      isRejected(request.link)
        || (request.link == nil
          && Self.recognitionOrigin(title: request.item.title, year: request.item.subtitle, type: request.item.type)
            == check.origin)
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
    if stills.forget(where: { Self.recognitionOrigin(title: $0.title, year: $0.year, type: $0.type) == check.origin }) {
      objectWillChange.send()
      continueWatchingPosterFallbacks = stills
    }
  }

  /// 媒体库条目没有来源身份，名称识别的反向缓存按片名、年份和类型记。
  private static func recognitionOrigin(title: String?, year: String?, type: String?) -> MediaRecognitionOrigin? {
    MediaRecognitionOrigin(identity: nil, title: title, year: year, type: type)
  }

  /// 页面成为当前 Tab 或普通账号刚取得可读版本时调用：两个板块各自刷新、各自发布。
  /// 每次进入都刷新，不设「已加载过」门闩。`isLoading` 只从 true 变成 false：首轮被切走打断时留给下一次进入的
  /// 那一轮关；之后再进入是后台刷新，不回到整页转圈。
  func loadData() async {
    await refreshData()

    guard !Task.isCancelled else { return }
    isLoading = false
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

  /// 一轮只取一次目录。单独刷新「继续观看」也必须同时更新可播放的服务器。
  private func clearMediaRows() {
    for load in rowLoads.values { load.task?.cancel() }
    rowLoads.removeAll()
    mediaCatalog = nil
    catalogFailureReason = nil
    libraryLinksTask?.cancel()
    libraryLinks = [:]
    clearLatestMedia()
    clearContinueWatching()
  }

  private func refreshMedia(_ refresh: MediaRefresh) async {
    guard canReadMediaRows else {
      clearMediaRows()
      return
    }
    let session = apiService.sessionSnapshot()
    let request = UUID()
    let previous = rowLoads.mapValues(\.request)
    func claim(_ row: MediaServerItemRow) {
      rowLoads[row]?.task?.cancel()
      rowLoads[row] = RowLoad(request: request)
    }
    for row in refresh.rows { claim(row) }
    let catalog: PlaybackServerCatalog?
    var failureReason: String?
    do {
      catalog = try await apiService.sessionScope.playbackCoordinator.playbackServerCatalog(forceRefresh: true, waitForConnections: false)
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
      Logger.error("加载媒体服务器配置失败: \(error)")
      failureReason = APIError.readFailureReason(error)
      catalog = nil
    }
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
    guard canReadMediaRows, rowLoads.values.contains(where: { $0.request == request }) else { return }
    catalogFailureReason = failureReason
    if let catalog {
      // 原请求没点名的另一行，只有在等待期间没有更新的请求认领它时，才可以随目录变化补读。
      let changed = mediaCatalog != nil && mediaCatalog != catalog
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
        await self.loadRow(row, catalog: catalog, session: session, keepsShownOrder: refresh != .both)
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
      latestMediaByServer[old.name] = nil
      continueWatchingByServer[old.name] = nil
      latestFailures[old.name] = nil
      continueWatchingFailures[old.name] = nil
    }
    mediaCatalog = catalog
    if !changed.isEmpty {
      libraryLinksTask?.cancel()
      libraryLinks = libraryLinks.filter { key, _ in !changed.contains { key.hasPrefix("\($0)|") } }
      applyLatestMediaSelection()
      applyContinueWatchingSelection()
    }
  }

  private func loadRow(
    _ row: MediaServerItemRow, catalog: PlaybackServerCatalog?, session: APIServiceSessionSnapshot,
    keepsShownOrder: Bool
  ) async {
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return }
    guard let catalog else {
      switch row {
      case .latest:
        latestLoadFailed = true
        latestFailures = markingAllFailed(latestMediaServers)
      case .continueWatching:
        continueWatchingConfigFailed = true
        continueWatchingLoadFailed = true
        continueWatchingFailures = markingAllFailed(continueWatchingServers)
      }
      return
    }
    let servers = catalog.readableServerNames
    let read = await readServerItems(catalog, row: row, session: session)
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: session), mediaCatalog == catalog else { return }
    // 所有可读服务器都参与补全。按配置顺序拼接，保留各服务器的原始排名。
    let titles = servers.flatMap { read.byServer[$0]?.map(\.title) ?? [] }
    apiService.accountData.collectSearchNames(titles, tier: row == .continueWatching ? .personal : .discovery)
    switch row {
    case .latest:
      applyLatestMedia(read, catalog: catalog, session: session)
    case .continueWatching:
      applyContinueWatching(read, catalog: catalog, keepsShownOrder: keepsShownOrder)
    }
  }

  private func applyLatestMedia(
    _ read: ServerItemsRead, catalog: PlaybackServerCatalog, session: APIServiceSessionSnapshot
  ) {
    let merged = Self.mergedRow(
      read, enabledServers: catalog.readableServerNames, previous: latestMediaByServer,
      previousFailures: latestFailures,
      selected: apiService.accountData.string(for: .homeLatestMediaServer) ?? selectedLatestMediaServer)
    latestMediaByServer = merged.byServer
    let hasFailure = !merged.failures.isEmpty
    if latestLoadFailed != hasFailure { latestLoadFailed = hasFailure }
    if latestFailures != merged.failures { latestFailures = merged.failures }
    loadLatestLinks(read.byServer, catalog: catalog)
    if latestMediaServers != merged.servers { latestMediaServers = merged.servers }
    displayedLatestMediaServer = merged.selected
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
      items, enabledServers: catalog.readableServerNames, previous: continueWatchingByServer,
      previousFailures: continueWatchingFailures,
      selected: apiService.accountData.string(for: .homeContinueWatchingServer) ?? selectedContinueWatchingServer)
    continueWatchingByServer = merged.byServer
    let hasFailure = !merged.failures.isEmpty
    if continueWatchingLoadFailed != hasFailure { continueWatchingLoadFailed = hasFailure }
    if continueWatchingFailures != merged.failures { continueWatchingFailures = merged.failures }
    if continueWatchingServers != merged.servers { continueWatchingServers = merged.servers }
    continueWatchingCatalog = catalog
    if continueWatchingConfigFailed { continueWatchingConfigFailed = false }
    displayedContinueWatchingServer = merged.selected
    applyContinueWatchingSelection()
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
    _ read: ServerItemsRead, enabledServers: [String],
    previous: [String: [MediaServerPlayItem]], previousFailures: [String: RowFailure], selected: String
  ) -> (
    byServer: [String: [MediaServerPlayItem]], failures: [String: RowFailure], servers: [String], selected: String
  ) {
    let enabledServerNames = Set(enabledServers)
    var byServer = previous.filter { enabledServerNames.contains($0.key) }
    var failures = previousFailures.filter { enabledServerNames.contains($0.key) }
    for (serverName, items) in read.byServer {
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
    if latestMedia != newMedia { latestMedia = newMedia }
  }

  private func applyContinueWatchingSelection() {
    let newItems = Self.selectedItems(
      selectedContinueWatchingServer, byServer: continueWatchingByServer)
    if continueWatching != newItems { continueWatching = newItems }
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
    if let playbackVersion, let type, type != .emby,
      !playbackVersion.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion) { return nil }
    return item.playbackItemID(for: type)
  }

  static func inAppPlaybackItemID(
    _ item: MediaServerPlayItem, server: String, playableServers: Set<String>, serverType: String? = nil,
    canRequestSuperUserEndpoints: Bool, backendVersion: BackendVersion
  ) -> String? {
    guard playableServers.contains(server), item.playbackKind != nil, item.playbackKind != .season,
      InAppPlaybackAvailability(
        canRequestSuperUserEndpoints: canRequestSuperUserEndpoints, backendVersion: backendVersion
      ).offers(mediaType: item.type)
    else { return nil }
    return serverItemID(item, serverType: serverType, playbackVersion: backendVersion)
  }

  /// 按下「最近添加」卡片是跳到媒体服务器 App（卡片左下角有跳转图标），还是打开详情页。卡片不直接播放：
  /// 播放在详情页里（电影按「播放」、剧按单集卡片）。能在应用内播放（含设置里开着「应用内播放」）时打开详情页；
  /// 否则这类服务器支持跳转就跳过去，不支持跳转（如 Jellyfin）的也打开详情页。
  static func opensMediaServerApp(canOpenMediaLibrary: Bool, canPlayInApp: Bool) -> Bool {
    canOpenMediaLibrary && !canPlayInApp
  }

  /// 已有应用内播放入口但编号或类型不可信时保留详情入口。关闭播放时仍按原规则跳转。
  private func needsDetailFallback(_ item: MediaServerPlayItem, server: String) -> Bool {
    guard inAppPlayableServers.contains(server), apiService.playbackAvailability.offers(mediaType: item.type)
    else { return false }
    return item.playbackKind == .series || inAppPlaybackItemID(item, server: server) == nil
  }

  func opensMediaServerApp(_ item: MediaServerPlayItem, server: String) -> Bool {
    if needsDetailFallback(item, server: server) { return false }
    return Self.opensMediaServerApp(
      canOpenMediaLibrary: canOpenMediaLibrary(item),
      canPlayInApp: inAppPlaybackItemID(item, server: server) != nil)
  }

  /// 「最近添加」每次读到列表后，各台服务器的卡片一起重读。
  private func loadLatestLinks(_ latestByServer: [String: [MediaServerPlayItem]], catalog: PlaybackServerCatalog) {
    libraryLinksTask?.cancel()
    libraryLinksTask = Task { [weak self] in
      for (name, items) in latestByServer {
        guard let server = catalog.playableServer(named: name) else { continue }
        await self?.loadLibraryLinks(for: items, on: server)
      }
    }
  }

  /// 这个库的服务器当前怎么连；不能在应用内播放，或同名配置已经改指别的服务器时为 nil。
  func playableServer(for server: MediaLibraryServer) -> PlaybackServer? {
    guard let current = mediaCatalog?.playableServer(named: server.name), current.destination == server.destination
    else { return nil }
    return current
  }

  /// 提前读好一批卡片按下打开详情页还是直接播放：一次读出条目自己的 TMDB 编号（见 `PlaybackCoordinator.libraryItemLinks`），
  /// 没有编号的再按标题、年份识别（见 `resolve`）。「最近添加」、每个库的行和浏览页读到列表后都走这里。
  /// 识别请求失败的不写，按下时现读；服务器读不到、不支持一次读多个条目时保留上一次的结果。
  func loadLibraryLinks(for items: [MediaServerPlayItem], on server: PlaybackServer) async {
    guard !Task.isCancelled, apiService.accessPolicy.canViewDetails,
      mediaCatalog?.playableServer(named: server.name) == server else { return }
    let cards = items.compactMap { item in
      inAppPlaybackItemID(item, server: server.name).map { (id: $0, item: item) }
    }
    guard !cards.isEmpty else { return }
    let batch = UUID()
    let keys = cards.map { Self.itemKey(server: server.name, itemID: $0.id) }
    for key in keys { linkReaders[key] = batch }
    defer {
      for key in keys where linkReaders[key] == batch { linkReaders[key] = nil }
    }
    let session = apiService.sessionSnapshot()
    let raw = await apiService.sessionScope.playbackCoordinator.libraryItemLinks(server: server, itemIDs: cards.map(\.id))
    guard let raw, canPublishLinks(from: server, session: session) else { return }
    var links = libraryLinks
    let current = cards.filter { linkReaders[Self.itemKey(server: server.name, itemID: $0.id)] == batch }
    for (id, _) in current where raw[id] != .libraryOnly {
      links[Self.itemKey(server: server.name, itemID: id)] = raw[id].map {
        ResolvedLibraryLink(link: $0, isConfirmedByItem: true)
      }
    }
    publishLinks(links, on: server.name)

    // 整页都没有编号时要逐个识别，一次只发几个，不和海报抢连接。
    var unnumbered = current.filter { raw[$0.id] == .libraryOnly }[...]
    await withTaskGroup(of: Void.self) { group in
      for (id, item) in unnumbered.prefix(4) {
        group.addTask { await self.loadRecognizedLink(for: item, itemID: id, on: server, session: session, batch: batch) }
      }
      unnumbered = unnumbered.dropFirst(4)
      while await group.next() != nil, !Task.isCancelled, let (id, item) = unnumbered.popFirst() {
        group.addTask { await self.loadRecognizedLink(for: item, itemID: id, on: server, session: session, batch: batch) }
      }
    }
  }

  /// 识别完立即写，不攒成一批：识别返回前已经按最新的认错记录核对过，等着的时候可能又有新的认错。
  private func loadRecognizedLink(
    for item: MediaServerPlayItem, itemID: String, on server: PlaybackServer, session: APIServiceSessionSnapshot,
    batch: UUID
  ) async {
    let key = Self.itemKey(server: server.name, itemID: itemID)
    guard linkReaders[key] == batch else { return }
    let link = await resolveLink(.libraryOnly, for: item)
    guard linkReaders[key] == batch, canPublishLinks(from: server, session: session) else { return }
    var links = libraryLinks
    links[key] = link
    publishLinks(links, on: server.name)
  }

  private func canPublishLinks(from server: PlaybackServer, session: APIServiceSessionSnapshot) -> Bool {
    !Task.isCancelled && apiService.isSessionUnchanged(from: session)
      && mediaCatalog?.playableServer(named: server.name) == server
      && apiService.sessionScope.playbackCoordinator.isCurrentDestination(server.destination)
  }

  private func publishLinks(_ links: [String: ResolvedLibraryLink], on server: String) {
    guard links != libraryLinks else { return }
    libraryLinks = links
    refreshPosterFallbacks(on: server)
  }

  /// 读到的条目链接连同来历：条目自己带 TMDB 编号的算已确认，按标题识别出来的不算。识别请求失败时为 nil。
  private func resolveLink(_ raw: LibraryItemLink, for item: MediaServerPlayItem) async -> ResolvedLibraryLink? {
    guard let link = await resolve(raw, for: item) else { return nil }
    // 条目自己带着 TMDB 编号才算确认；`.libraryOnly` 按同名识别出来的编号不算。
    if case .detail = raw { return ResolvedLibraryLink(link: link, isConfirmedByItem: true) }
    return ResolvedLibraryLink(link: link, isConfirmedByItem: false)
  }

  /// 条目上没有 TMDB 编号时按标题、年份识别（结果在会话里记住，见 `APIService.cachedRecognizedTmdbId`）：
  /// 识别出来就打开那部片的详情页，认不出才直接播放。识别请求失败时为 nil（不知道）。
  private func resolve(_ link: LibraryItemLink, for item: MediaServerPlayItem) async -> LibraryItemLink? {
    guard link == .libraryOnly else { return link }
    do {
      guard
        let tmdbID = try await apiService.cachedRecognizedTmdbId(
          title: item.title, year: item.subtitle, type: item.type,
          origin: Self.recognitionOrigin(title: item.title, year: item.subtitle, type: item.type))
      else { return .libraryOnly }
      return .detail(tmdbID: tmdbID, mediaType: item.type ?? "")
    } catch {
      return nil
    }
  }

  private static func itemKey(server: String, itemID: String) -> String { "\(server)|\(itemID)" }

  /// 这张卡对应的条目按下做什么；还没读到或不能在应用内播放时为 nil。
  func libraryLink(for item: MediaServerPlayItem, server: String) -> LibraryItemLink? {
    inAppPlaybackItemID(item, server: server).flatMap { libraryLinks[Self.itemKey(server: server, itemID: $0)]?.link }
  }

  /// 「最近添加」没有详情权限或认不出作品时，可播条目直接起播。
  func playsDirectly(_ item: MediaServerPlayItem, server: String) -> Bool {
    if !apiService.accessPolicy.canViewDetails { return inAppPlaybackItemID(item, server: server) != nil }
    return libraryLink(for: item, server: server) == .libraryOnly
  }

  /// 「继续观看」卡片按下做什么。
  enum ContinueWatchingAction: Equatable {
    /// 在应用内从上次的位置接着播（起播位置由 `PlaybackResumePolicy` 决定）。
    case play(PlaybackTarget)
    case openInServerApp
    case detail

    /// 剧照角标上的图标，标出按下会做什么：接着播是播放图标，离开本 App 是跳转图标，
    /// 打开详情页不带图标（同 `MediaCard` 的约定）。
    var badgeIcon: String? {
      switch self {
      case .play: AppSymbol.play
      case .openInServerApp: AppSymbol.openInLibrary
      case .detail: nil
      }
    }

    /// 无障碍提示：说出按下会做什么。
    var accessibilityHint: String {
      switch self {
      case .play: "接着播放"
      case .openInServerApp: "在媒体服务器 App 中打开"
      case .detail: "打开详情"
      }
    }
  }

  /// 首页行发布时的目标。连接池可能已因其他操作换过目录，旧卡不能根据服务器名重新绑定。
  func mediaServerDestination(named server: String) -> PlaybackServer.Destination? {
    mediaCatalog?.server(named: server)?.destination
  }

  /// 这一行就是接着看，所以能在应用内播放时直接续播，不经过详情页。不能应用内播放时，支持深链的服务器
  /// 跳到它自己的 App（同 Web），不支持深链的打开 MoviePilot 详情页。
  func continueWatchingAction(for item: MediaServerPlayItem, server: String) -> ContinueWatchingAction {
    if needsDetailFallback(item, server: server) { return .detail }
    if let itemID = inAppPlaybackItemID(item, server: server),
      let destination = mediaServerDestination(named: server)
    {
      // 电视剧的续播条目是单集：走带剧集上下文的那条，起播前认出这一集就有选集和连播。
      return .play(
        item.type == "电视剧"
          ? .serverEpisode(serverName: server, itemID: itemID, destination: destination)
          : .serverItem(serverName: server, itemID: itemID, destination: destination, fileOnly: true))
    }
    return canOpenMediaLibrary(item) ? .openInServerApp : .detail
  }

  /// 首页「继续观看」聚焦停留后预热这一张：只有按下会走应用内播放的卡片预热，其余停掉计时。
  func focusContinueWatchingPrewarm(_ item: MediaServerPlayItem, server: String) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    guard case .play(let target) = continueWatchingAction(for: item, server: server) else {
      coordinator.focusPrewarm(nil)
      return
    }
    coordinator.focusPrewarm(target)
  }

  /// 焦点移走、页面不可见或行消失：停掉还没到点的预热计时。
  func cancelContinueWatchingPrewarm() {
    apiService.sessionScope.playbackCoordinator.focusPrewarm(nil)
  }

  /// 「继续观看」条目识别用的媒体信息：优先按服务器上的外部编号认出是哪部片（电影用条目自己的，
  /// 单集用所属整剧的），读不到再按标题、年份识别——同名不同年的剧不会认错。
  /// 退回按标题时，剧集的副标题是季集和集名，不能当年份（见 `ContinueWatchingDisplay.mediaInfo`）。
  /// **期间换了账号返回 nil，调用方必须终止整个操作**：不能拿旧账号的媒体标题向新会话发识别请求。
  /// 身份读不到（服务器没配置、条目不在、认不出）才退回按标题，两者不是一回事。
  func continueWatchingMediaInfo(
    for item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination? = nil
  ) async -> MediaInfo? {
    let byTitle = ContinueWatchingDisplay.mediaInfo(
      title: item.title, type: item.type, subtitle: item.subtitle)
    guard let itemID = serverItemID(item, server: server),
      let destination = origin ?? mediaServerDestination(named: server)
    else { return byTitle }
    let snapshot = apiService.sessionSnapshot()
    let identified = await apiService.sessionScope.playbackCoordinator.resumeItemIdentity(
      serverName: server, itemID: itemID, destination: destination)
    guard apiService.isSessionUnchanged(from: snapshot) else { return nil }
    return identified ?? byTitle
  }

  /// 「继续观看」条目没有应用内播放、这台服务器也不支持跳转时，打开它的详情页。
  /// 读服务器身份和识别 TMDB 共用一次动作归属，避免旧动作在离开首页后继续提示。
  func continueWatchingDetailTarget(
    for item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination?, using handler: MediaActionHandler,
    source: MediaActionSource?
  ) async -> MediaInfo? {
    guard source?.isCurrent ?? true, apiService.requireDetailAccess() else { return nil }
    if serverItemID(item, server: server) == nil {
      let byTitle = ContinueWatchingDisplay.mediaInfo(
        title: item.title, type: item.type, subtitle: item.subtitle)
      return await handler.getTMDBJumpTarget(for: byTitle, source: source)
    }
    let attempt = handler.beginRecognition(source: source)
    defer { handler.endRecognition(attempt) }
    guard attempt.canPublish else { return nil }
    let info = await continueWatchingMediaInfo(for: item, server: server, origin: origin)
    guard let info, attempt.canPublish else { return nil }
    return await handler.getTMDBJumpTarget(for: info, source: source, attempt: attempt)
  }

  /// 「最近添加」卡片按下（没跳到媒体服务器 App 时）去哪里。
  enum CardDestination {
    case detail(MediaInfo)
    /// 没有 TMDB 编号、也识别不出：在应用内直接播放这个条目。
    case play(PlaybackTarget)
  }

  /// 按下卡片去哪里。能在应用内播放的服务器上按条目自己的 TMDB 编号（与这份文件一一对应）打开详情页，没有编号的按标题识别，
  /// 认不出才直接播放；读列表时没读到的现读一次（期间显示「正在识别」）。服务器读不到时按标题、年份识别（识别不出时
  /// `handler` 会提示）。
  func cardDestination(
    for item: MediaServerPlayItem, server: String, origin: PlaybackServer.Destination? = nil, using handler: MediaActionHandler,
    source: MediaActionSource?
  ) async -> CardDestination? {
    guard source?.isCurrent ?? true else { return nil }
    let destination = origin ?? mediaServerDestination(named: server)
    // 播放媒体库文件不依赖「探索」权限。没有详情入口时只使用原卡片的服务器和条目。
    if !apiService.accessPolicy.canViewDetails, let id = inAppPlaybackItemID(item, server: server), let destination {
      if item.playbackKind == .episode {
        return .play(.serverEpisode(serverName: server, itemID: id, destination: destination))
      }
      return .play(.serverItem(
        serverName: server, itemID: id, destination: destination, fileOnly: item.playbackKind == .movie))
    }
    guard apiService.requireDetailAccess() else { return nil }
    var ownedAttempt: MediaActionAttempt?
    defer {
      if let ownedAttempt { handler.endRecognition(ownedAttempt) }
    }
    let snapshot = apiService.sessionSnapshot()
    // 识别期间目录可能换服。播放线索始终属于原卡，单集编号不能拿来当整剧编号。
    let hint = item.playbackKind == .episode ? nil : inAppPlaybackItemID(item, server: server).map {
      MediaServerItemRef(itemID: $0, server: server, origin: destination.map(LibraryItemOrigin.server) ?? .unconfirmed)
    }
    if let itemID = hint?.itemID, destination == mediaServerDestination(named: server) {
      let key = Self.itemKey(server: server, itemID: itemID)
      var resolved = libraryLinks[key]
      if resolved == nil {
        ownedAttempt = handler.beginRecognition(source: source)
        guard let target = mediaCatalog?.playableServer(named: server) else { return nil }
        let coordinator = apiService.sessionScope.playbackCoordinator
        func canUseCard() -> Bool {
          !Task.isCancelled && ownedAttempt?.canPublish == true && apiService.isSessionUnchanged(from: snapshot)
            && mediaCatalog?.playableServer(named: server) == target && coordinator.isCurrentDestination(target.destination)
            && inAppPlaybackItemID(item, server: server) == itemID
        }
        guard canUseCard() else { return nil }
        let raw = await coordinator.libraryItemLink(server: target, itemID: itemID)
        guard canUseCard() else { return nil }
        if let raw, libraryLinks[key] == nil {
          let fresh = await resolveLink(raw, for: item)
          guard canUseCard() else { return nil }
          // 列表在等待期间已补到的结果优先。单条详情沿用连接自己的缓存，不能在页面上无限期复用。
          resolved = fresh ?? ResolvedLibraryLink(link: .libraryOnly, isConfirmedByItem: false)
        }
        resolved = libraryLinks[key] ?? resolved
      }
      switch resolved?.link {
      case .detail(let tmdbID, let mediaType):
        let typed = MediaInfo(title: item.title, type: mediaType, year: item.subtitle)
        var target = MediaActionHandler.tmdbJumpTarget(for: typed, tmdbId: tmdbID)
        // 只有 TMDB 编号来自条目自己的外部编号时，卡片链接才确认指向当前作品；
        // 按同名识别出来的编号要等详情页核对服务器和条目。
        target.libraryItemHint = hint
        target.libraryJumpSnapshot = libraryJumpSnapshot(
          for: item, server: server, confirmedByNavigation: resolved?.isConfirmedByItem == true)
        if resolved?.isConfirmedByItem != true {
          // 编号按片名识别出来：详情页按年份核对，明显不是同一部的记进反向缓存。
          // 片名写明了季号（「某剧 第二季」）时按那一季核对，和其他入口一致。
          target.nameRecognitionCheck = NameRecognitionCheck(
            origin: Self.recognitionOrigin(title: item.title, year: item.subtitle, type: mediaType),
            originYear: item.subtitle,
            originSeason: MediaTitleMatching.sourceSeason(
              title: item.title, season: nil, isTV: MediaTitleMatching.mediaKind(mediaType) == "tv",
              year: item.subtitle),
            tmdbID: tmdbID, tmdbType: mediaType)
        }
        return .detail(target)
      case .libraryOnly:
        guard let destination else { return nil }
        return .play(.serverItem(
          serverName: server, itemID: itemID, destination: destination, fileOnly: item.type == "电影"))
      case nil:
        break
      }
    }
    let info = MediaInfo(title: item.title, type: item.type, year: item.subtitle)
    guard var target = await handler.getTMDBJumpTarget(
      for: info, source: source, attempt: ownedAttempt)
    else {
      return nil
    }
    // 服务器暂时读不到时也带上这份文件：MoviePilot 还没同步到它、之后服务器恢复时，详情页仍能播放（起播前按编号核对）。
    // 这条目标可能是按同名识别出来的，卡片链接要等详情页核对服务器和条目后才能采用。
    target.libraryItemHint = hint
    target.libraryJumpSnapshot = libraryJumpSnapshot(for: item, server: server, confirmedByNavigation: false)
    return .detail(target)
  }

  /// 卡片跳转快照：编号优先 `item_id`，没有时用 Plex 的 `raw_id`。卡片链接只有能解析成条目深链时才算，
  /// 裸 `plex://` 只打开 App 首页，不能当成条目链接。
  func libraryJumpSnapshot(
    for item: MediaServerPlayItem, server: String, confirmedByNavigation: Bool
  ) -> LibraryJumpSnapshot? {
    guard canReadMediaRows,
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
    let key = Self.itemKey(server: server, itemID: item.id)
    if let path = posterFallbacks.path(for: key) {
      return .mediaPoster(path)
    }
    return posterFallbacks.url(for: key).map { .fixed($0) }
  }

  /// 海报读不出来（媒体服务器上没有封面，或者图片读不到）时改用这部片的 TMDB 海报：TMDB 编号按读列表时读到、识别到的
  /// （见 `libraryLinks`），不知道时按标题、年份识别；确认没有 TMDB 编号的不找。识别结果和海报路径都在会话里记住
  /// （`APIService.cachedRecognizedTmdbId`、`cachedTmdbPosterPath`），请求失败的下次再找。
  /// `server` 是卡片所在的服务器（建卡片时取），不用回调到达时选中的：条目 ID 只在它自己的服务器上有意义。
  @discardableResult
  func loadPosterFallback(for item: MediaServerPlayItem, server: String) -> Task<Void, Never>? {
    let key = Self.itemKey(server: server, itemID: item.id)
    let link = posterLink(for: item, server: server)
    let identity = PosterRequestIdentity(item: item, server: server, link: link)
    guard let ticket = posterFallbacks.beginLoad(key: key, identity: identity) else { return nil }
    let snapshot = apiService.sessionSnapshot()
    return Task { [weak self] in
      guard let self else { return }
      let path = await self.tmdbPosterPath(for: item, link: link)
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

  /// 「最近添加」补图请求的身份：条目所在服务器、条目本身和读到的 TMDB 编号或只能直接播放（nil 表示还没读到）。
  /// 只按服务器和编号比较：条目刷新（进度等字段变化）不算身份变化，不重找。
  private struct PosterRequestIdentity: Equatable {
    let item: MediaServerPlayItem
    let server: String
    let link: LibraryItemLink?

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.server == rhs.server && lhs.link == rhs.link
    }
  }

  /// 卡片对应条目在 `libraryLinks` 里的身份；不能在应用内播放或还没读到时为 nil。
  private func posterLink(for item: MediaServerPlayItem, server: String) -> LibraryItemLink? {
    libraryLink(for: item, server: server)
  }

  /// `server` 上的条目身份读到或变了以后，对报过缺图、当时身份不同的卡片按新身份重找海报。
  private func refreshPosterFallbacks(on server: String) {
    for request in posterFallbacks.identities where request.server == server {
      guard posterLink(for: request.item, server: server) != request.link else { continue }
      loadPosterFallback(for: request.item, server: server)
    }
  }

  private func tmdbPosterPath(for item: MediaServerPlayItem, link: LibraryItemLink?) async -> String? {
    let tmdbID: Int?
    var mediaType = item.type
    switch link {
    case .detail(let id, let type):
      tmdbID = id
      mediaType = type
    case .libraryOnly:
      return nil
    case nil:
      tmdbID = (try? await apiService.cachedRecognizedTmdbId(
        title: item.title, year: item.subtitle, type: item.type,
        origin: Self.recognitionOrigin(title: item.title, year: item.subtitle, type: item.type)))
        ?? nil
    }
    guard let tmdbID, !Task.isCancelled,
      let path = (try? await apiService.cachedTmdbPosterPath(tmdbID: tmdbID, type: mediaType)) ?? nil
    else { return nil }
    return path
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

  /// 剧照读不出来（媒体服务器上没有封面，或者图片读不到）时改用这部片在详情页顶部那张 TMDB 背景图
  /// （`backdrop_path`，16:9，与详情页 Hero 同一张）：识别输入与详情、搜索入口的标题兜底档相同
  /// （`ContinueWatchingDisplay.mediaInfo`，剧集的季集和集名不会当成年份）。识别结果和图片路径都在会话里记住
  /// （`APIService.cachedRecognizedTmdbId`、`cachedTmdbBackdropPath`），请求失败的下次再找。
  /// 按标题识别存在同名不同年的风险（只影响补的图，不影响播放），换来不必为每张卡读一次媒体服务器身份。
  /// `server` 是卡片所在的服务器（建卡片时取），不用回调到达时选中的：条目 ID 只在它自己的服务器上有意义。
  func loadContinueWatchingPosterFallback(for item: MediaServerPlayItem, server: String) {
    let key = Self.itemKey(server: server, itemID: item.id)
    let info = ContinueWatchingDisplay.mediaInfo(
      title: item.title, type: item.type, subtitle: item.subtitle)
    let identity = ContinueWatchingPosterIdentity(
      title: info.title ?? "", year: info.year, type: info.type)
    guard let ticket = continueWatchingPosterFallbacks.beginLoad(key: key, identity: identity) else { return }
    let snapshot = apiService.sessionSnapshot()
    Task { [weak self] in
      guard let self else { return }
      let path = await self.tmdbBackdropPath(for: identity)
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

  /// 「继续观看」补图用的识别输入。剧集的副标题是季集和集名，不能当年份。
  private struct ContinueWatchingPosterIdentity: Equatable {
    let title: String
    let year: String?
    let type: String?
  }

  private func tmdbBackdropPath(for identity: ContinueWatchingPosterIdentity) async -> String? {
    guard
      let tmdbID = (try? await apiService.cachedRecognizedTmdbId(
        title: identity.title, year: identity.year, type: identity.type,
        origin: Self.recognitionOrigin(title: identity.title, year: identity.year, type: identity.type)))
        ?? nil,
      !Task.isCancelled,
      let path = (try? await apiService.cachedTmdbBackdropPath(tmdbID: tmdbID, type: identity.type)) ?? nil
    else { return nil }
    return path
  }

  /// 该服务器类型是否已知支持在 tvOS 打开媒体库深链（静态能力，不依赖具体链接）
  static func supportsMediaLibraryDeepLink(serverType: MediaServerType?) -> Bool {
    MediaLibraryAppLink.isSupported(serverType: serverType)
  }

  func canOpenMediaLibrary(_ item: MediaServerPlayItem) -> Bool {
    canReadMediaRows && Self.supportsMediaLibraryDeepLink(serverType: item.serverType)
  }

  func openMediaItem(
    _ item: MediaServerPlayItem,
    using openURL: OpenURLAction,
    onFailure: @escaping (String) -> Void
  ) {
    guard canReadMediaRows else { return }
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
