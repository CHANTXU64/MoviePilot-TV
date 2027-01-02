import Combine
import Foundation

/// 播放协调器、连接池和单集解析共用的会话权限。
/// 只认创建时的所属 `APIService`：实例失效（换人、登出或有效权限变化）后作用域随之作废，同账号换票继续沿用。
@MainActor
final class PlaybackScope {
  let discPicker = DiscPicker()
  let discSearch = DiscSearchStore()
  private var recoveredSource: (connection: UUID, item: DiscItem, source: String, edition: String, date: Date)?

  /// 播放失败时给用户看的原因。需要重新查找、页面上又没有查找按钮时，写明去哪里打开。
  func failureMessage(for error: Error) -> String {
    let reason: String
    switch error as? DiscError {
    case .missing: reason = "没有找到对应的蓝光原盘"
    case .changed, .fileMismatch: reason = "蓝光原盘有变化"
    default: return PlaybackError.message(for: error)
    }
    guard let api = apiService, api.canOfferDiscSearch, !discSearch.offersSearch(api) else {
      return PlaybackError.message(for: error)
    }
    return reason + "。要手动查找，请到“设置 → 播放”，把“蓝光原盘查找按钮”改成“开”"
  }

  func rememberDiscRecovery(_ version: PlaybackVersion, on connection: any MediaServerConnection) {
    guard let source = version.uniqueSourceID, version.source.isBluRayFolder else { return }
    recoveredSource = (connection.cacheIdentity, discItem(version.item.id, on: connection), source,
      DiscMemory.editionKey(for: version.source, additionalIDs: [:]), now())
  }

  func prefersDisc(_ version: PlaybackVersion, on connection: any MediaServerConnection) -> Bool {
    guard let hit = recoveredSource, hit.connection == connection.cacheIdentity,
      hit.item == discItem(version.item.id, on: connection),
      hit.source == version.uniqueSourceID, now().timeIntervalSince(hit.date) < 600,
      hit.edition == DiscMemory.editionKey(for: version.source, additionalIDs: [:]) else { return false }
    return true
  }

  // 只保存本次会话里已确认播放的替代版本，手选、换人或片源变化时回到正常选版。
  private struct DiscItem: Hashable {
    let server: UUID
    let owner: PlaybackReportingIdentity
    let instance: String?
    let item: String
  }

  private func discItem(_ item: String, on connection: any MediaServerConnection) -> DiscItem {
    // 直连重探后连接对象会换新，目录目标、服务器和用户没有变化时继续沿用已出画的版本。
    let server = catalog?.server(named: connection.serverName)
    let identity = connection is EmbyServerConnection && server?.access == .embyDirect ? server?.identity : nil
    return DiscItem(server: identity ?? connection.cacheIdentity, owner: connection.reportingIdentity,
      instance: connection.serverID, item: item)
  }

  private struct DiscFallback {
    let failed, alternate: String
    let failedEdition, alternateEdition: String
  }
  private var discFallbacks: [DiscItem: DiscFallback] = [:]

  func confirmDiscFallback(_ playback: PreparedPlayback) {
    guard canContinue, !playback.isManualOnly, !playback.isAdditionalPart else { return }
    let version = playback.version
    let key = discItem(version.item.id, on: playback.connection)
    if version.choice.reason == .manual || discFallbacks[key]?.failed == version.source.id {
      discFallbacks[key] = nil
    }
    guard let failed = playback.transition.failedAutomaticDisc, let alternate = version.uniqueSourceID,
      let index = PlaybackVersionPolicy.UniqueIDs(version.sources)[failed],
      version.sources[index].isBluRayFolder, failed != alternate, !playback.isIndependentDisc else { return }
    discFallbacks[key] = DiscFallback(failed: failed, alternate: alternate,
      failedEdition: DiscMemory.editionKey(for: version.sources[index], additionalIDs: [:]),
      alternateEdition: DiscMemory.editionKey(for: version.source, additionalIDs: [:]))
  }

  func recentAlternative(for version: PlaybackVersion, in versions: PlaybackVersions,
    on connection: any MediaServerConnection) -> PlaybackSelection? {
    let key = discItem(version.item.id, on: connection)
    guard let hit = discFallbacks[key], hit.failed == version.uniqueSourceID,
      version.choice.reason != .remembered, version.choice.reason != .manual else { return nil }
    guard version.discAlternatives.contains(hit.alternate),
      hit.failedEdition == DiscMemory.editionKey(for: version.source, additionalIDs: [:]),
      let next = try? versions.select(.fallback(hit.alternate)),
      hit.alternateEdition == DiscMemory.editionKey(for: next.version.source, additionalIDs: [:]) else {
      discFallbacks[key] = nil
      return nil
    }
    return next
  }

  // 只保留小型播放列表和片段描述。上限 512 × 64 KiB，清单和视频始终重新取。
  let discMetadata = CoalescingCache<DiscMetadataKey, Data>(ttl: 1800, capacity: 512,
    renewsTTLOnAccess: false, cancelsAbandonedLoads: true)
  let discHints: CoalescingCache<String, (requestedAt: Date, records: [DiscSearchStore.Record], partial: Bool)>
  let discRecords: CoalescingCache<DiscWorkKey, (rows: [DiscHistory], partial: Bool)>
  let discInventories: CoalescingCache<DiscWork, (checkedAt: Date, result: DiscInventory)>

  /// 文件整理后，浏览提示、完整查找和盘内元数据都可能指向旧文件。手选目录与观看记录仍保留。
  func invalidateDiscReads() {
    discRecords.invalidateAll()
    discHints.invalidateAll()
    discMetadata.invalidateAll()
    discInventories.invalidateAll()
  }

  func libraryHints(for work: DiscWork) -> [DiscPath] {
    guard let api = apiService, let catalog else { return [] }
    return catalog.playable.flatMap { server -> [DiscPath] in
      let key = MediaLibraryServer(name: server.name, destination: server.destination)
      let libraries = api.sessionScope.mediaServerLibrariesCache.cachedValue(for: key) ?? []
      return libraries.filter { $0.type == work.type || $0.kind == .mixed }.flatMap(\.storageHints)
    }
  }

  /// 实例号只取本会话已见过的媒体库证据。不能把配置名、随机目录目标当成服务器实例号。
  func cachedLibraryInstances(for key: MediaLibraryServer) -> Set<String> {
    let libraries = apiService?.sessionScope.mediaServerLibrariesCache.cachedValue(for: key, allowExpired: true) ?? []
    let ids = Set(libraries.compactMap { $0.serverID?.nilIfBlank })
    return Set(ids.map { LibraryRecognitionHistory.digest([$0]) })
  }

  private weak var owningService: APIService?
  /// 创建时所属实例的快照。同一个客户端对象后来被装成新实例时，旧作用域也不能复活。
  private let snapshot: APIServiceSessionSnapshot

  let items: PlaybackItemCache
  let localStreams = LocalStreamRequests()
  let strmReachability = STRMReachability()
  let removedDestinations = PassthroughSubject<[MediaLibraryServer], Never>()
  let catalogChanges = PassthroughSubject<Void, Never>()
  let changedLibraryEpisodes = PassthroughSubject<LibraryQueuedEpisode, Never>()

  func libraryEpisodeChanged(_ entry: LibraryQueuedEpisode) {
    guard canContinue, let server = catalog?.server(named: entry.series.server.name),
      server.destination == entry.series.server.destination else { return }
    items.invalidateEpisode(entry.id, seriesID: entry.series.id, on: server)
    changedLibraryEpisodes.send(entry)
  }

  fileprivate(set) var catalog: PlaybackServerCatalog? {
    didSet {
      if oldValue != catalog { catalogChanges.send() }
      if let catalog { discSearch.updateServers(catalog.servers) }
      let current = Set(catalog?.servers.map(\.destination) ?? [])
      bindings = bindings.filter { current.contains($0.key) }
      let removed = (oldValue?.servers ?? []).filter { !current.contains($0.destination) }
      if !removed.isEmpty {
        let retired = Set(removed.map(\.identity))
        discFallbacks = discFallbacks.filter { !retired.contains($0.key.server) }
        if let hit = recoveredSource, retired.contains(hit.item.server) { recoveredSource = nil }
        removedDestinations.send(removed.map { MediaLibraryServer(name: $0.name, destination: $0.destination) })
      }
    }
  }

  /// 流持有取流时的绑定。明确失效后，即使用户重新绑定也不把旧流的进度写给新账号。
  @MainActor final class Binding {
    nonisolated deinit {}
    enum Loss { case invalid, changed }
    @Published fileprivate(set) var loss: Loss?
    fileprivate var account: EmbyAccountBinding?
    fileprivate var observedAt: ContinuousClock.Instant?
    fileprivate var accountReadAt: ContinuousClock.Instant?
    /// Vyo 只使用配置账号。MP 在全服绑定列表中用 unsupported 表示它不提供个人绑定。
    var allowsVyoSeasonMap: Bool {
      loss == nil && (account == nil || account?.status == .unsupported || account?.status == .builtin || account?.status == .unbound)
    }
    var hasPersonalBinding: Bool { account?.status == .bound && account?.isReadable == true && loss == nil }
    var hasKnownUser: Bool { account?.status.hasKnownUser == true && account?.isReadable == true && loss == nil }

    func checked(since cutoff: ContinuousClock.Instant?) -> Bool {
      guard let accountReadAt else { return false }
      return cutoff.map { accountReadAt >= $0 } ?? true
    }

    func needsCheck(after cutoff: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> Bool {
      guard let accountReadAt, checked(since: cutoff) else { return true }
      return accountReadAt.duration(to: now) >= .seconds(PlaybackServerPool.connectionTTL)
    }
  }
  var returnedToForegroundAt: ContinuousClock.Instant?
  private var bindings: [PlaybackServer.Destination: Binding] = [:]
  fileprivate var replaceBindingTarget: ((PlaybackServer, EmbyAccountBinding?) -> PlaybackServer?)?

  func binding(for server: PlaybackServer) -> Binding {
    if let binding = bindings[server.destination] { return binding }
    let binding = Binding()
    bindings[server.destination] = binding
    return binding
  }

  /// 严格浏览成功只能解除失效，不能证明用户已经绑定。直连只采纳绑定接口的明确结果。
  func updateBindingInvalid(
    _ invalid: Bool, for server: PlaybackServer, observedAt: ContinuousClock.Instant = .now,
    account: EmbyAccountBinding? = nil
  ) {
    guard canContinue, server.access == .moviePilot, catalog?.servers.contains(server) == true else { return }
    let current = binding(for: server)
    // 后发的 /playing 成功只证明绑定没有失效，不能遮住 /account-bindings 里已经确认的换人。
    if let last = current.observedAt, observedAt < last {
      guard account != nil, !invalid, current.loss == nil,
        current.accountReadAt.map({ $0 < observedAt }) ?? true else { return }
    } else {
      current.observedAt = observedAt
    }
    if account != nil { current.accountReadAt = observedAt }
    let previous = current.account
    let next = account?.retainingUpdateTime(from: previous)
    let changed: Bool
    if let previous, let next {
      changed = next.isPersonal != previous.isPersonal
        || (next.isPersonal && (next.remote_username != previous.remote_username || next.isNewBinding(after: previous)))
    } else {
      changed = false
    }
    if changed || invalid {
      discFallbacks = discFallbacks.filter { $0.key.server != server.identity }
      if recoveredSource?.item.server == server.identity { recoveredSource = nil }
    }
    if changed || (current.loss != nil && !invalid) {
      // 旧流始终保留旧对象。只有已确认的用户变化才替换目录目标，恢复读取不复活旧流。
      if current.loss == nil { current.loss = invalid ? .invalid : .changed }
      // 失效时已清掉旧详情。恢复时保留刚刚确认成功的读取，避免让加载作废自身。
      if changed { items.invalidate(server: server.identity) }
      let target = changed ? replaceBindingTarget?(server, nil) ?? server : server
      let fresh = Binding()
      fresh.observedAt = current.observedAt
      fresh.accountReadAt = current.accountReadAt
      fresh.account = next
      fresh.loss = invalid ? .invalid : nil
      bindings[target.destination] = fresh
    } else {
      if let next { current.account = next }
      if invalid, current.loss == nil {
        current.loss = .invalid
        items.invalidate(server: server.identity)
      }
    }
  }

  func latestBinding(for name: String) -> EmbyAccountBinding? {
    guard let server = catalog?.server(named: name) else { return nil }
    return bindings[server.destination]?.account
  }

  fileprivate func resetBinding(for server: PlaybackServer, account: EmbyAccountBinding?) {
    let prior = bindings.removeValue(forKey: server.destination)
    prior?.loss = .changed
    if let account {
      let fresh = binding(for: server)
      fresh.account = account
      if prior?.account == account {
        fresh.accountReadAt = prior?.accountReadAt
        fresh.observedAt = prior?.observedAt
      }
      if server.access == .moviePilot, account.status == .invalid { fresh.loss = .invalid }
    }
  }

  func directBinding(for name: String) -> EmbyAccountBinding? {
    guard let server = catalog?.server(named: name), server.access == .embyDirect else { return nil }
    return bindings[server.destination]?.account
  }

  /// 只认可本次请求确认、且仍属于当前目录目标的个人身份。另一台服务器的全服查询可能先返回。
  func personalBindingStatus(for server: PlaybackServer) async -> EmbyAccountBinding.Status? {
    guard let entries = try? await fetchMediaServerBindings(checking: server.name),
      catalog?.servers.contains(server) == true else { return nil }
    let matches = entries.filter { $0.server == server.name && $0.serverType == server.type.lowercased() }
    guard matches.count == 1, let account = matches.first?.binding else { return nil }
    let current = binding(for: server)
    guard current.account == account else { return nil }
    if account.status == .bound { return current.hasPersonalBinding ? .bound : nil }
    return account.status
  }

  /// 绑定接口一次返回所有服务器。其他直连目标也可能已经建连，当前连接则由 /Users 核实后再发布。
  func fetchMediaServerBindings(checking name: String) async throws -> [MediaServerBindingEntry] {
    let targets = catalog?.servers ?? []
    let started = ContinuousClock.now
    let entries = try await withAPI { try await $0.fetchMediaServerBindings() }
    guard apiService?.backendVersion.confirmedSupports(EmbyAccountBinding.minimumVersion) == true else { return [] }
    for server in targets {
      let matches = entries.filter { $0.server == server.name && $0.serverType == server.type.lowercased() }
      guard matches.count == 1, let account = matches.first?.binding, account.status != .unreadable,
        catalog?.servers.contains(server) == true else { continue }
      if server.access == .embyDirect {
        let known = binding(for: server)
        if let last = known.accountReadAt, last > started { continue }
        let next = account.retainingUpdateTime(from: known.account)
        known.account = next
        known.accountReadAt = started
        if server.name != name, let replacement = replaceBindingTarget?(server, next) {
          bindings[replacement.destination] = known
        }
      } else {
        updateBindingInvalid(account.status == .invalid, for: server, observedAt: started, account: account)
      }
    }
    return entries
  }

  let now: () -> Date

  init(apiService: APIService, now: @escaping () -> Date = Date.init) {
    self.now = now
    // 展示名和原名独立刷新。浏览时可沿用上次命中，播放仍须重新验盘。
    discHints = CoalescingCache(ttl: 300, capacity: 96, renewsTTLOnAccess: false,
      retainsExpiredValues: true, cancelsAbandonedLoads: true,
      ttlForValue: { !$0.partial && !$0.records.isEmpty ? 3600 : 300 }, now: now)
    discRecords = CoalescingCache(ttl: 60, capacity: 16, renewsTTLOnAccess: false,
      cancelsAbandonedLoads: true, ttlForValue: { $0.partial ? nil : 60 }, now: now)
    discInventories = CoalescingCache(ttl: 60, capacity: 24, renewsTTLOnAccess: false, retainsExpiredValues: true,
      cancelsAbandonedLoads: true, ttlForValue: { $0.result.partial ? nil : 60 }, now: now)
    items = PlaybackItemCache(now: now)
    owningService = apiService
    snapshot = apiService.sessionSnapshot()
  }

  nonisolated deinit {}

  /// 所属实例仍有效时才有可用的 API 访问；失效后按会话已结束处理。
  var apiService: APIService? {
    guard let owningService, owningService.isSessionUnchanged(from: snapshot) else { return nil }
    return owningService
  }

  var versionStore: PlaybackVersionStore {
    apiService.map { PlaybackVersionStore(accountData: $0.accountData) } ?? .disabled
  }
  var isActive: Bool { apiService != nil }
  var canContinue: Bool { isActive && !Task.isCancelled }

  func check() throws {
    guard canContinue else { throw CancellationError() }
  }

  func withAPI<T>(_ body: (APIService) async throws -> T) async throws -> T {
    guard let apiService else { throw CancellationError() }
    return try await run { try await body(apiService) }
  }

  func run<T>(_ body: () async throws -> T) async throws -> T {
    try check()
    let result: T
    do {
      result = try await body()
    } catch {
      try check()
      throw error
    }
    try check()
    return result
  }
}

/// 池中只有当前连接可以发起新操作。播放器保留的副本可继续访问同一目标，不能沿用旧连接管理媒体库。
@MainActor
final class DelegatedPlaybackAuthorization {
  nonisolated deinit {}
  private weak var pool: PlaybackServerPool?
  private(set) var destination: PlaybackServer.Destination
  let revision: UUID?

  init(destination: PlaybackServer.Destination, revision: UUID?) {
    self.destination = destination
    self.revision = revision
  }

  fileprivate func install(in pool: PlaybackServerPool, for destination: PlaybackServer.Destination) {
    self.pool = pool
    self.destination = destination
  }

  var permitsNewPlayback: Bool { pool?.provides(self) == true }

  /// 仅保留正在核盘的直连身份。续期期间 provides 仍拒绝读请求，不授予已开播权限。
  private var discPreparations = 0
  fileprivate var preparingDisc: Bool { discPreparations > 0 }

  func duringDiscPreparation<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
    discPreparations += 1
    defer { discPreparations -= 1 }
    return try await operation()
  }

  func validate(continuing: Bool = false) throws {
    if permitsNewPlayback { return }
    guard let pool, pool.isCurrent(destination),
      pool.scope.apiService?.adminSessionProxy?.allowsFinishingPlayback == true else {
      throw PlaybackServerPool.CatalogChange.staleItem
    }
    guard continuing else { throw PlaybackServerPool.CatalogChange.superseded }
  }
}

/// 播放用到的媒体服务器目录与连接缓存：哪些服务器能在应用内播放、按什么顺序试，以及同一服务器的连接复用和过期重连。
/// 只负责“找哪台服务器、拿哪条连接”，不关心单集对应和播放阶段；换账号或登出时随会话作用域拆除。
@MainActor
final class PlaybackServerPool {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 连接（地址和服务器用户）沿用的时长；到期重新探测、重选用户，服务器端删改用户后能自行恢复。
  static let connectionTTL: TimeInterval = 600

  private nonisolated struct ConnectionKey: Hashable, Sendable {
    let identity: UUID
    let restrictedAddresses: [URL]?
  }

  /// 凭据和选用户所需的信息只留在池内。配置或用户改变时换一份身份，缓存和在途建连一起隔离。
  private struct Target {
    let configuration: MediaServerConf
    let preferredUserName: String?
    /// 配置或选人规则变化时重建连接。建连时发现换人，保留刚建好的连接，换掉页面和预热所用的身份。
    let connectionID = UUID()
    let bindingSupport: EmbyAccountBinding.Support?
    var server: PlaybackServer
    var account: EmbyPlaybackAccount?
    /// 旧账号只供下次 /Users 防止同名新用户接管，不再用于起播或消费提醒。
    var retiredAccount: EmbyPlaybackAccount?
    var serverID: String?
    var didWarn = false
    var delegatedConnection: EmbyServerConnection?
    var nextCheckAt: Date?

    /// 版本暂时无法核实时，已确认过绑定状态的连接仍可用到原有过期时间。
    func acceptsBindingSupport(_ next: EmbyAccountBinding.Support?) -> Bool {
      bindingSupport == next || (next == .unconfirmed && bindingSupport == .supported && account?.binding?.isReadable == true)
    }

    /// 后备用户名只影响选人，不改变这台服务器上已核实的个人绑定。
    func canRetainAccount(
      for next: MediaServerConf, availability: PlaybackServer.Availability, user: String?
    ) -> Bool {
      server.name == next.name && server.type == next.type && server.availability == availability
        && configuration.config?.candidateBaseURLs == next.config?.candidateBaseURLs && preferredUserName == user
    }
  }

  let scope: PlaybackScope
  private let mediaServerSession: URLSession
  private var targets: [String: Target] = [:]
  private let now: () -> Date
  private var checkingConnections: [String: SharedAttempt<Void>] = [:]
  private var adminProxyChanges: AnyCancellable?
  var activeConnection: (() -> (any MediaServerConnection)?)?
  weak var reporter: PlaybackReporter?
  var onAccessChange: (() -> Void)?
  #if TESTING
    var moviePilotConnector = MoviePilotConnector()
  #else
    private let moviePilotConnector = MoviePilotConnector()
  #endif
  private let connections: CoalescingCache<ConnectionKey, any MediaServerConnection>

  #if TESTING
    /// 测试用：换掉真正的媒体服务器连接，验证只有连接层才知道的能力和写入语义。
    var connectionOverrideForTesting: (@MainActor (MediaServerConf) async throws -> any MediaServerConnection)?
  #endif

  init(
    apiService: APIService, mediaServerSession: URLSession = MediaServerHTTP.sharedSession,
    now: @escaping () -> Date = Date.init
  ) {
    scope = PlaybackScope(apiService: apiService, now: now)
    self.mediaServerSession = mediaServerSession
    self.now = now
    connections = CoalescingCache(
      ttl: Self.connectionTTL, capacity: 8, renewsTTLOnAccess: false, now: now)
    scope.replaceBindingTarget = { [weak self] in self?.replaceBindingTarget($0, directBinding: $1) }
  }

  private func replaceBindingTarget(_ server: PlaybackServer, directBinding: EmbyAccountBinding?) -> PlaybackServer? {
    guard var target = targets[server.name], target.server == server else { return nil }
    var destination = PlaybackServer.Destination()
    if let directBinding {
      guard let account = target.account else { return nil }
      let previous = account.binding
      guard directBinding.status != previous?.status || directBinding.remote_username != previous?.remote_username
        || directBinding.isNewBinding(after: previous) else { return nil }
      // 原绑定失效时保留首页条目的归属。是否仍能按原用户续播，交给 /Users 复核。
      if directBinding.status == .invalid, previous?.status == .bound,
        directBinding.remote_username == previous?.remote_username {
        destination = server.destination
      } else {
        target.retiredAccount = account
        target.account = nil
      }
      scope.items.invalidate(server: server.identity)
    }
    if target.delegatedConnection != nil {
      changeAccess(for: server, to: nil, destination: destination, binding: directBinding)
      return targets[server.name]?.server
    }
    replaceServer(server, in: &target, destination: destination)
    targets[server.name] = target
    return target.server
  }

  private func replaceServer(
    _ server: PlaybackServer, in target: inout Target, destination: PlaybackServer.Destination,
    keeping key: ConnectionKey? = nil
  ) {
    let replacement = PlaybackServer(
      destination: destination, name: server.name, type: server.type,
      isEnabled: server.isEnabled, availability: server.availability)
    target.server = replacement
    connections.invalidate { $0.identity == target.connectionID && $0 != key }
    scope.catalog = scope.catalog.map { catalog in
      catalog.replacing(server, with: replacement)
    }
  }

  /// 只清目标和连接缓存。作用域是否仍可用由所属 `APIService` 的实例有效性决定：
  /// 会话拆除时先 `APIService.invalidate()` 再调这里，单独调用本方法不会作废作用域。
  func tearDown() {
    adminProxyChanges = nil
    cancelConnectionChecks()
    scope.invalidateDiscReads()
    scope.items.invalidateAll()
    scope.localStreams.cancelAll()
    scope.strmReachability.reset()
    targets.removeAll()
    scope.catalog = nil
    connections.invalidateAll()
  }

  /// 按下播放时同步定位已有的预热，不发起读取。服务器的正式选择仍由本轮目录决定。
  func currentServer(named name: String, destination: PlaybackServer.Destination? = nil) -> PlaybackServer? {
    try? scope.catalog?.serverForDirectItem(named: name, destination: destination)
  }

  /// 同一配置改指别的地址或账号时，不复用旧服务器的识别记录。
  func recognitionNamespace(for server: MediaLibraryServer) -> String? {
    guard let target = targets[server.name], target.server.destination == server.destination else { return nil }
    let config = target.configuration.config
    return LibraryRecognitionHistory.digest(
      [server.name, target.server.type, config?.username ?? ""] + (config?.candidateBaseURLs.map(\.absoluteString) ?? []))
  }

  // MARK: 电影和单集的首选文件归属

  private func cachedLibraryInstances(for key: MediaLibraryServer) -> Set<String> {
    scope.cachedLibraryInstances(for: key)
  }

  func presentedInstance(for server: PlaybackServer) -> String? {
    guard server.access == .moviePilot else { return nil }
    let known = cachedLibraryInstances(for: .init(name: server.name, destination: server.destination))
    return known.count == 1 ? known.first : nil
  }

  func memoryUser(on connection: any MediaServerConnection) -> String? {
    guard connection.usesUserData else { return nil }
    return connection.userID.nilIfBlank
  }

  /// 只使用连接或本次取流已经核实的身份，不为写入播放记录增加网络请求。
  func playbackMemoryOwner(
    on connection: any MediaServerConnection, destination: PlaybackServer.Destination, since start: ContinuousClock.Instant
  ) -> FileMemoryOwner? {
    guard let server = currentServer(named: connection.serverName, destination: destination) else { return nil }
    if let mp = connection as? MoviePilotServerConnection, mp.client.requiresPersonalBinding {
      let binding = scope.binding(for: server)
      guard mp.client.server == server, binding.loss == nil, let checked = binding.accountReadAt, checked >= start else { return nil }
    }
    return knownMemoryOwner(for: server, on: connection)
  }

  private func knownMemoryOwner(for server: PlaybackServer, on connection: any MediaServerConnection) -> FileMemoryOwner? {
    guard let namespace = recognitionNamespace(for: .init(name: server.name, destination: server.destination)),
      let user = memoryUser(on: connection) else { return nil }
    var identity = [namespace, server.type, user, connection.serverID ?? ""]
    var instance: String?
    if let mp = connection as? MoviePilotServerConnection {
      identity.append("mp")
      if mp.client.requiresPersonalBinding {
        guard let binding = scope.latestBinding(for: server.name),
          binding.status.hasKnownUser
        else { return nil }
        identity += [binding.status.rawValue, binding.remote_username ?? "", String(binding.updated_at ?? 0)]
      }
      let key = MediaLibraryServer(name: server.name, destination: server.destination)
      let known = cachedLibraryInstances(for: key)
      guard known.count <= 1 else { return nil }
      instance = known.first
    } else {
      identity.append("direct")
    }
    return .init(key: LibraryRecognitionHistory.digest(identity), instance: instance)
  }

  func memoryOwner(
    for server: PlaybackServer, on connection: any MediaServerConnection,
    restoring records: [FileMemoryOwner] = [], presentedInstance: String? = nil
  ) async throws -> FileMemoryOwner? {
    guard memoryUser(on: connection) != nil else { return nil }
    if let mp = connection as? MoviePilotServerConnection, mp.client.requiresPersonalBinding {
      guard let status = await scope.personalBindingStatus(for: server), status.hasKnownUser else { return nil }
    }
    try scope.check()
    try checkDestination(server.destination)
    guard let owner = knownMemoryOwner(for: server, on: connection) else { return nil }
    // 只有面板或已有记忆核实过实例、且库列表已清空时才补读。正常过期不增加请求。
    if connection is MoviePilotServerConnection, owner.instance == nil,
      presentedInstance != nil || records.contains(where: { $0.key == owner.key && $0.instance != nil }),
      let api = scope.apiService {
      let key = MediaLibraryServer(name: server.name, destination: server.destination)
      if api.sessionScope.mediaServerLibrariesCache.cachedValue(for: key, allowExpired: true) == nil, api.canBrowseLibrary(on: key) {
        _ = await PlaybackMetadataLookup.withinTimeout(.seconds(MediaServerHTTP.quickTimeout)) {
          try? await api.fetchMediaServerLibraries(server: key)
        }
        try scope.check()
        try checkDestination(server.destination)
        return knownMemoryOwner(for: server, on: connection)
      }
    }
    return owner
  }

  func currentItem(
    _ id: String, on connection: any MediaServerConnection
  ) async throws -> ServerMediaItem? {
    if let mp = connection as? MoviePilotServerConnection {
      return try await mp.client.detail(id, forceRefresh: true)?.item()
    }
    return try await connection.item(id: id, timeout: MediaServerHTTP.quickTimeout)
  }

  // MARK: 服务器目录

  func isCurrent(_ destination: PlaybackServer.Destination) -> Bool {
    scope.catalog?.servers.contains { $0.destination == destination } == true
  }

  /// 旧目录仍可校验保留的目标，但扩大范围后，不能把缺少的服务器判成不可用。
  private var needsSelectionRefresh = false
  var selectedCatalog: PlaybackServerCatalog? {
    guard !needsSelectionRefresh, let catalog = scope.catalog else { return nil }
    // 之前暂不可用的选项只在名单仍有效时沿用。过期、切换发行版后允许按需重查。
    if let api = scope.apiService, case .only(let names) = api.accountData.mediaServerSelection,
      !names.isSubset(of: catalog.readableServerNames), api.cachedPlaybackServers == nil { return nil }
    return catalog
  }

  func applyMediaServerSelection(_ selection: MediaServerSelection) {
    guard let catalog = scope.catalog else { return }
    for server in catalog.servers where !selection.contains(server.name) {
      if server.isMoviePilotLocal { scope.localStreams.cancelAll() }
      checkingConnections.removeValue(forKey: server.name)?.task.cancel()
      if let target = targets.removeValue(forKey: server.name) {
        connections.invalidate { $0.identity == target.connectionID }
      }
      scope.items.invalidate(server: server.identity)
    }
    // 设置刚读到的名单可能比首页新。即使只关闭了一台，也要接纳同时恢复的其他服务器。
    if let servers = scope.apiService?.cachedPlaybackServers {
      _ = self.catalog(in: servers)
      return
    }
    switch selection {
    case .only(let names): needsSelectionRefresh = !names.isSubset(of: catalog.enabledServerNames)
    case .excluding: needsSelectionRefresh = catalog.hasExcludedServers
    }
    let remaining = catalog.restricted(to: selection)
    if remaining != catalog { scope.catalog = remaining }
  }

  /// 立即撤下内置库，保留外部服务器的连接、目录身份和个人绑定。
  func retireLocalMediaServer() -> PlaybackServer.Destination? {
    scope.localStreams.cancelAll()
    guard let catalog = scope.catalog, let local = catalog.servers.first(where: \.isMoviePilotLocal) else { return nil }
    if let target = targets[local.name], target.server == local {
      targets[local.name] = nil
      connections.invalidate { $0.identity == target.connectionID }
    }
    scope.items.invalidate(server: local.identity)
    scope.catalog = catalog.excludingLocalMediaServer
    return local.destination
  }

  /// 页面保留的本地编号和观看记录只能用于当时的目标。单纯换密钥时沿用原目标。
  func checkDestination(_ destination: PlaybackServer.Destination?) throws {
    if let destination, !isCurrent(destination) { throw CatalogChange.staleItem }
  }

  /// 配置只对管理员开放。普通账号的目录只接受 /clients 给出的名称和类型。
  func catalog(forceRefresh: Bool = false, waitForConnections: Bool = true) async throws -> PlaybackServerCatalog {
    var refresh = forceRefresh
    while true {
      try scope.check()
      let selection = scope.apiService?.accountData.mediaServerSelection
      if selection == .disabled { return catalog(in: []) }
      let result = try await loadCatalog(forceRefresh: refresh, waitForConnections: waitForConnections)
      try scope.check()
      // 等管理员直连核实期间也可能改选。新一轮复用刚读到的配置，只补新增服务器的检查。
      if selection == scope.apiService?.accountData.mediaServerSelection && !needsSelectionRefresh {
        return scope.catalog ?? result
      }
      refresh = false
    }
  }

  private func loadCatalog(forceRefresh: Bool, waitForConnections: Bool) async throws -> PlaybackServerCatalog {
    let servers = try await scope.withAPI { try await $0.playbackServers(forceRefresh: forceRefresh) }
    let initial = catalog(in: servers)
    guard initial.hasPlayableServer, !PlaybackPreferences.moviePilotOnly,
      let proxy = scope.apiService?.adminSessionProxy else { return initial }
    if forceRefresh && waitForConnections && proxy.status == .unavailable {
      await proxy.prepare(retry: true)
      try scope.check()
    }
    let catalog = scope.catalog ?? initial
    guard proxy.status == .checking || proxy.isReady else { return catalog }
    if adminProxyChanges == nil {
      adminProxyChanges = proxy.changes.sink { [weak self, weak proxy] status in
        guard let self else { return }
        if status == .ready {
          resetDelegatedConnectionChecks()
        } else if status == .unavailable, let proxy, proxy.isRenewingAdminCredential,
          targets.values.contains(where: { $0.delegatedConnection?.delegatedAuthorization?.preparingDisc == true }) {
          // 准备操作按整个目录核对结果。此时撤下其他服务器也会丢掉已经选好的盘。
          cancelConnectionChecks()
          Task { [weak self, weak proxy] in
            guard let proxy else { return }
            await proxy.waitForCurrentAdminRenewal()
            guard let self, scope.apiService?.adminSessionProxy === proxy,
              !proxy.isReady, !proxy.isRenewingAdminCredential else { return }
            withdrawConnections()
          }
        } else { withdrawConnections() }
      }
    }
    let checks = catalog.playable.compactMap { server -> SharedAttempt<Void>? in
      guard server.type.lowercased() == "emby", catalog.servers.filter({ $0.name == server.name }).count == 1 else {
        return nil
      }
      // 首页即使强制重读服务器列表，直连核实仍沿用连接有效期。
      return verifyConnection(server, proxy: proxy, forceRefresh: forceRefresh && waitForConnections)
    }
    if waitForConnections {
      for check in checks { _ = try? await check.value() }
      try scope.check()
    }
    return scope.catalog ?? catalog
  }

  func returnedToForeground() {
    scope.returnedToForegroundAt = .now
    guard adminProxyChanges != nil else { return }
    // 配置由所有服务器共用。先作废后台的核实，让本轮建连共用一次新读取。
    cancelConnectionChecks()
    scope.apiService?.adminSessionProxy?.resetPlaybackConfiguration()
    resetDelegatedConnectionChecks()
  }

  private func cancelConnectionChecks() {
    checkingConnections.values.forEach { $0.task.cancel() }
    checkingConnections.removeAll()
  }

  private func resetDelegatedConnectionChecks() {
    for name in targets.keys { targets[name]?.nextCheckAt = nil }
  }

  fileprivate func provides(_ access: DelegatedPlaybackAuthorization) -> Bool {
    scope.apiService?.adminSessionProxy?.isReady == true
      && targets.values.contains { $0.delegatedConnection?.delegatedAuthorization === access }
  }

  private func withdrawConnections() {
    cancelConnectionChecks()
    for target in targets.values where target.delegatedConnection != nil {
      changeAccess(for: target.server, to: nil, binding: target.account?.binding)
    }
    resetDelegatedConnectionChecks()
  }

  /// 直连会替换 MP 客户端和绑定。等当前播放和该目标的上报都结束后再切换。
  private func usesMoviePilotConnection(_ server: PlaybackServer) -> Bool {
    server.access == .moviePilot && (activeConnection?()?.reportingIdentity.destination == server.destination
      || reporter?.hasReports(for: server.destination) == true)
  }

  /// 建连和已连接后的读取共用故障分类。临时故障稍后重探，明确的配置问题等回前台或配置变化。
  private func nextConnectionCheck(
    for name: String, after failure: Error?, staleConfiguration: APIError? = nil
  ) -> Date {
    let checkedAt = now()
    // 使用旧配置重探 Emby 时仍遵守 MP 返回的 Retry-After。
    let retry = max(checkedAt.addingTimeInterval(30), staleConfiguration?.retryAfter ?? .distantPast)
    let regular = staleConfiguration == nil ? checkedAt.addingTimeInterval(Self.connectionTTL) : retry
    guard let failure else { return regular }
    switch failure {
    case let error as APIError where error.isTemporary:
      return max(retry, error.retryAfter ?? .distantPast)
    case PlaybackError.unreachable(_, false):
      return retry
    case PlaybackError.unreachable(_, true):
      break
    case let error as MediaServerError:
      switch error.reason {
      case .unreachable, .serverError, .status(408), .status(429): return retry
      case .unauthorized, .forbidden, .certificate, .transportSecurity, .invalidURL, .untrustedRedirect: break
      default: return regular
      }
    default: return regular
    }
    scope.apiService?.adminSessionProxy?.rejectConfiguration(named: name)
    return regular
  }

  private func verifyConnection(
    _ server: PlaybackServer, proxy: AdminSessionProxy, forceRefresh: Bool
  ) -> SharedAttempt<Void>? {
    let name = server.name
    if let pending = checkingConnections[name] { return pending }
    guard let target = targets[name], target.server == server, !usesMoviePilotConnection(server) else { return nil }
    if !forceRefresh, let next = target.nextCheckAt, now() < next {
      return nil
    }
    let attempt = SharedAttempt<Void> { [weak self] id in
      guard let self else { return }
      defer { if checkingConnections[name]?.id == id { checkingConnections[name] = nil } }
      let validate: @MainActor @Sendable () throws -> Void = { [weak self] in
        guard let self, checkingConnections[name]?.id == id, proxy.isReady, !usesMoviePilotConnection(server),
          !PlaybackPreferences.moviePilotOnly else { throw CancellationError() }
        _ = try self.target(for: server)
      }
      let connection: EmbyServerConnection?
      var staleConfiguration: APIError?
      var failure: Error?
      var lostUser = false
      do {
        connection = try await proxy.connect(
          server: server, scope: scope, previous: target.account ?? target.retiredAccount,
          previousServerID: target.serverID, session: mediaServerSession, forceRefresh: forceRefresh,
          onStaleConfiguration: { staleConfiguration = $0 }, validate: validate)
      } catch PlaybackError.noServerUser {
        lostUser = target.account != nil
        connection = nil
      } catch {
        failure = error
        connection = nil
      }
      try validate()
      let binding = scope.latestBinding(for: name)
      let previous = target.account
      let moved = connection?.serverID != nil && target.serverID != nil && connection?.serverID != target.serverID
      let rebound = previous.map { old in
        guard let binding, binding.isReadable else { return false }
        // 没绑定时用户由名单选出，只有选出的人变了才算换人。
        if !binding.isPersonal, old.binding?.isPersonal != true {
          return connection?.account.map { $0.userID != old.userID } ?? false
        }
        return !binding.isPersonal || binding.remote_username != old.confirmedName || binding.isNewBinding(after: old.binding)
      } ?? false
      let destination = moved || rebound || lostUser ? PlaybackServer.Destination() : server.destination
      changeAccess(for: server, to: connection, destination: destination, binding: binding)
      targets[name]?.nextCheckAt = nextConnectionCheck(for: name, after: failure, staleConfiguration: staleConfiguration)
    }
    checkingConnections[name] = attempt
    return attempt
  }

  /// 只变访问方式时，卡片的服务器归属不变。连接、预热、详情和旧流的绑定对象各自失效。
  private func changeAccess(
    for server: PlaybackServer, to connection: EmbyServerConnection?,
    destination proposed: PlaybackServer.Destination? = nil, binding: EmbyAccountBinding?
  ) {
    guard var target = targets[server.name], target.server == server else { return }
    let destination = proposed ?? server.destination
    if destination != server.destination {
      target.didWarn = false
    } else if target.delegatedConnection?.account == connection?.account,
      target.delegatedConnection?.delegatedAuthorization?.revision == connection?.delegatedAuthorization?.revision,
      target.delegatedConnection?.serverID == connection?.serverID,
      target.delegatedConnection?.client.baseURL == connection?.client.baseURL { return }
    if connection?.account?.binding?.status == .bound { target.didWarn = false }
    connection?.delegatedAuthorization?.install(in: self, for: destination)
    target.delegatedConnection = connection
    target.retiredAccount = connection == nil ? target.account ?? target.retiredAccount : nil
    target.account = connection?.account
    target.serverID = connection?.serverID ?? target.serverID
    let replacement = PlaybackServer(destination: destination, name: server.name, type: server.type,
      isEnabled: server.isEnabled, availability: .available(connection == nil ? .moviePilot : .embyDirect))
    target.server = replacement
    targets[server.name] = target
    connections.invalidate { $0.identity == target.connectionID }
    scope.items.invalidate(server: server.identity)
    scope.catalog = scope.catalog.map { $0.replacing(server, with: replacement) }
    scope.resetBinding(for: replacement, account: binding)
    onAccessChange?()
  }

  /// 失败重试前强制重读服务器目录：取消照常抛出，普通读取失败返回 nil 让调用方报原来的错。
  private func catalogForRetry() async throws -> PlaybackServerCatalog? {
    do {
      return try await catalog(forceRefresh: true)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try scope.check()
      return nil
    }
  }

  /// 同一份配置反复读取时保留身份。停用、删除后重新加入的同名服务器也不能接管旧请求。
  func catalog(in servers: [MediaServerConf]) -> PlaybackServerCatalog {
    let user = scope.apiService?.currentUserName
    let version = scope.apiService?.backendVersion ?? .unknown
    var next: [String: Target] = [:]
    var entries: [PlaybackServer] = []
    let selection = scope.apiService?.accountData.mediaServerSelection ?? .all
    for configuration in servers {
      let name = configuration.name
      guard selection.contains(name) else { continue }
      let old = targets[name]
      let availability = Self.availability(
        for: configuration, version: version, moviePilotOnly: PlaybackPreferences.moviePilotOnly)
      let bindingSupport = availability.access == .embyDirect ? EmbyAccountBinding.support(in: version) : nil
      let target: Target
      if let old, old.delegatedConnection != nil, old.configuration == configuration, old.preferredUserName == user,
        availability == .available(.moviePilot),
        servers.filter({ $0.name == name }).count == 1 {
        target = old
      } else if let old, old.configuration == configuration, old.preferredUserName == user,
        old.server.availability == availability, old.acceptsBindingSupport(bindingSupport) {
        target = old
      } else {
        let retained = old.flatMap { target in
          target.canRetainAccount(for: configuration, availability: availability, user: user) ? target : nil
        }
        // 版本核实状态变化时，未核对过绑定的选人结果只供 /Users 保护旧 ID，不能继续用于卡片和续播。
        let reselect = retained.map { target in
          target.bindingSupport != bindingSupport && target.account != nil && target.account?.binding?.isReadable != true
        } ?? false
        let destination = retained.flatMap { target in
          !reselect && target.configuration.config?.username == configuration.config?.username ? target.server.destination : nil
        }
        target = Target(
          configuration: configuration, preferredUserName: user, bindingSupport: bindingSupport,
          server: PlaybackServer(
            destination: destination ?? .init(), name: name, type: configuration.type,
            isEnabled: configuration.isEnabled, availability: availability),
          account: reselect ? nil : retained?.account,
          retiredAccount: reselect ? retained?.account : retained?.retiredAccount,
          serverID: retained?.serverID, didWarn: retained?.didWarn ?? false)
      }
      next[name] = target
      entries.append(target.server)
    }
    for (name, old) in targets where next[name]?.server.identity != old.server.identity {
      checkingConnections.removeValue(forKey: name)?.task.cancel()
      scope.items.invalidate(server: old.server.identity)
    }
    targets = next
    // MP 的入库记录仍来自全部启用的服务器，不能把筛剩的一台当作旧编号的唯一来源。
    let enabled = servers.filter(\.isEnabled)
    let catalog = PlaybackServerCatalog(servers: entries,
      requiresStrictMatch: enabled.filter { !PlaybackServer.isMoviePilotLocal(name: $0.name, type: $0.type) }.count > 1,
      hasExcludedServers: selection == .disabled || enabled.contains { !selection.contains($0.name) })
    needsSelectionRefresh = false
    scope.catalog = catalog
    return catalog
  }

  /// 草稿里还未选中的服务器也能判断接入方式，不用先改动播放目录。
  static func configuredAccess(for server: MediaServerConf, version: BackendVersion) -> PlaybackServer.Access? {
    availability(for: server, version: version, moviePilotOnly: PlaybackPreferences.moviePilotOnly).access
  }

  /// 开关只决定由谁提供播放信息。经 MP 接入后，所有服务器共用同一套播放地址选择规则。
  private static func availability(
    for server: MediaServerConf, version: BackendVersion, moviePilotOnly: Bool
  ) -> PlaybackServer.Availability {
    guard server.isEnabled else { return .unavailable(.disabled) }
    guard server.type.nilIfBlank != nil else { return .unavailable(.unsupportedType) }
    let direct = MediaServerAdapters.supportsDirectConnection(type: server.type)
    let viaMoviePilot = version.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion)
    if viaMoviePilot && moviePilotOnly { return .available(.moviePilot) }
    if direct, let config = server.config, config.apiKey != nil,
      !config.candidateBaseURLs.isEmpty {
      return .available(.embyDirect)
    }
    if viaMoviePilot {
      return .available(.moviePilot)
    }
    if direct { return .unavailable(.incompleteConfiguration) }
    return .unavailable(version.readable == nil ? .unsupportedType : .requiresNewerMoviePilot)
  }

  /// 只接受连接缓存选出的结果。换人后让 withCatalog 用新目录重算，旧卡片不能接管同名服务器。
  private func accept(_ connection: any MediaServerConnection, for server: PlaybackServer, key: ConnectionKey) throws {
    guard let account = (connection as? EmbyServerConnection)?.account else { return }
    var target = try target(for: server)
    let previous = target.account
    let moved = target.serverID != nil && connection.serverID != nil && target.serverID != connection.serverID
    if moved || (account.binding?.status == .bound && account.usesUserData) { target.didWarn = false }
    target.serverID = connection.serverID ?? target.serverID
    target.account = account
    target.retiredAccount = nil
    defer { targets[server.name] = target }
    guard let previous else { return }
    // 即使借用的是同一用户，不能沿用按其观看记录选出的集。
    let changedUser = previous.userID != account.userID || previous.confirmedName != account.confirmedName
      || previous.usesUserData != account.usesUserData
    guard moved || changedUser || previous.binding?.status != account.binding?.status else { return }
    replaceServer(server, in: &target, destination: moved || changedUser ? .init() : server.destination, keeping: key)
    throw CatalogChange.superseded
  }

  /// 只有最终选定的直连用户才消费提醒。预热和浏览可以建立连接，但不展示也不消耗提醒。
  func takeBindingWarning(for connection: any MediaServerConnection) -> PlaybackServer? {
    guard scope.apiService?.backendVersion.confirmedSupports(EmbyAccountBinding.minimumVersion) == true,
      let target = targets[connection.serverName], !target.didWarn,
      let account = (connection as? EmbyServerConnection)?.account,
      account.binding?.status == .invalid, target.account == account
    else { return nil }
    targets[connection.serverName]?.didWarn = true
    return target.server
  }

  func isCurrent(_ server: PlaybackServer) -> Bool { (try? target(for: server)) != nil }

  enum CatalogChange: LocalizedError {
    case superseded
    case reloadedAfterUnauthorized
    case staleItem

    var errorDescription: String? {
      if case .staleItem = self { return "媒体服务器配置已变化，请重新进入页面后播放" }
      return "媒体服务器配置已变化，请重试"
    }
  }

  enum ReadPolicy {
    case lookup
    case preparation
  }

  /// 目录决定候选顺序、ID 核对规则和每台服务器的连接。它变了就丢弃整轮读取，最多用新目录再算一次。
  /// 此处只接受读取和准备工作，媒体库刷新等写操作不给整轮重放。
  func withCatalog<T>(
    startingAt initial: PlaybackServerCatalog? = nil, policy: ReadPolicy = .lookup, panel: PlaybackPanelRead? = nil,
    _ read: (PlaybackServerCatalog) async throws -> T
  ) async throws -> T {
    let first: PlaybackServerCatalog
    if let initial {
      first = initial
    } else if let panel {
      let result: Result<PlaybackServerCatalog, Error>? = await PlaybackMetadataLookup.withinTimeout(panel.remaining) {
        do { return .success(try await self.catalog()) } catch { return .failure(error) }
      }
      try scope.check()
      guard let result else { throw PlaybackError.episodeUnavailable("读取媒体服务器超时，请重新读取") }
      first = try result.get()
    } else {
      first = try await catalog()
    }
    let user = scope.apiService?.currentUserName
    func attempt(_ catalog: PlaybackServerCatalog, recheckIDs: Bool = false) async throws -> T {
      try checkCatalogUnchanged(catalog)
      var decision = catalog
      // 无归属的旧 ID 可能来自刚移除的服务器。同一次读取里，目录缩小不能消除已经存在的歧义。
      decision.requiresStrictMatch = first.requiresStrictMatch || catalog.requiresStrictMatch
      if recheckIDs {
        // 只在本次重算时收紧旧 ID 的使用。密钥轮换保留原目标，换址、换用户或新增服务器必须核对作品。
        for server in catalog.playable where first.server(named: server.name)?.destination != server.destination {
          decision.newDestinations.insert(server.name)
        }
      }
      let result = try await scope.run { try await read(decision) }
      try checkCatalogUnchanged(catalog)
      return result
    }
    do {
      return try await attempt(first)
    } catch {
      try scope.check()
      guard !(error is CancellationError) else { throw error }
      if case CatalogChange.staleItem = error { throw error }
      let fresh: PlaybackServerCatalog?
      let concurrentChange = scope.catalog != first
      if concurrentChange {
        fresh = scope.catalog
      } else if case .preparation = policy, (error as? MediaServerError)?.reason != .unauthorized {
        fresh = try await catalogForRetry()
      } else {
        throw error
      }
      guard let fresh, fresh != first else { throw error }
      guard user == scope.apiService?.currentUserName else { throw CancellationError() }
      // 原地址实际连接失败后主动重读配置仍允许换址恢复。并发改配和 401 换配置时要重新核对 ID。
      return try await attempt(fresh, recheckIDs: concurrentChange)
    }
  }

  /// 读取前后都核对目录。实例失效由 `scope.run` 自己兜住，这里只负责目录是否已被替换。
  func checkCatalogUnchanged(_ catalog: PlaybackServerCatalog) throws {
    guard scope.catalog == catalog else { throw CatalogChange.superseded }
  }

  /// 候选级容错不能吞掉整轮读取的失效或取消。
  static func rethrowIfInterrupted(_ error: Error) throws {
    if error is CancellationError || error is CatalogChange { throw error }
  }

  private func target(for server: PlaybackServer) throws -> Target {
    try scope.check()
    guard server.isPlayable else { throw PlaybackError.noPlayableServer }
    guard let target = targets[server.name], target.server.identity == server.identity else {
      throw CatalogChange.superseded
    }
    guard target.preferredUserName == scope.apiService?.currentUserName else { throw CancellationError() }
    return target
  }

  /// 普通账号拿到的客户端清单没有密钥。直连补查只使用本次目录内当前账号自己的配置。
  func trailerAdapter(for client: MoviePilotMediaClient) throws -> ServerTrailerAdapter? {
    guard !PlaybackPreferences.moviePilotOnly, scope.apiService?.canRequestSuperUserEndpoints == true,
      let config = try target(for: client.server).configuration.config, config.apiKey != nil,
      !config.candidateBaseURLs.isEmpty else { return nil }
    return ServerTrailerAdapter(client: client, config: config, session: mediaServerSession)
  }

  /// 按 MoviePilot 给的条目 ID 在一台服务器上兜底时，找到的条目要不要外部编号对上；nil 表示不在这台上按 ID 找。
  /// 条目 ID 只在所属服务器内有意义，不同服务器的数字 ID 会撞号：
  /// - 知道所属服务器（入库查询给的）：只在它上面按 ID 找，不要求外部编号对上（服务器没刮到编号也能认）；
  ///   其他服务器上同号的条目是别的片，只按外部编号找。
  /// - 不知道所属服务器（旧缓存）：`strict`（启用了多台服务器）时要外部编号对上；只启用了一台时 ID 只可能来自它，只比类型。
  nonisolated static func idFallbackStrictness(on server: String, owner: String?, strict: Bool) -> Bool? {
    guard let owner else { return strict }
    return owner == server ? false : nil
  }

  /// 可恢复的失败交给调用方记下、接着试别的（另一份副本、按 ID 补查）：服务器报错、回包无法识别、条目读取被拒等。
  /// 影响整台服务器的失败（连不上、证书、密钥无效等，见 `MediaServerError.Reason.isServerWide`）和取消照常抛出，
  /// 由 `withConnection` 换地址或重读配置后重试，或者直接报给用户。
  func recovering<T>(_ work: () async throws -> T) async throws -> Result<T, Error> {
    do {
      return .success(try await scope.run(work))
    } catch let error where error is CancellationError || (error as? MediaServerError)?.reason.isServerWide == true {
      throw error
    } catch {
      return .failure(error)
    }
  }

  /// 证书失败后只尝试不在原候选地址中的新地址，即使原地址仍保留在配置中。
  func withPreparationConnection<T>(
    to server: PlaybackServer, certificateFailures: inout [String: MediaServerError],
    _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    if let failure = certificateFailures[server.name] {
      let target = try target(for: server)
      let newAddresses = (target.configuration.config?.candidateBaseURLs ?? []).filter { address in
        !failure.certificateOrigins.contains(MediaServerBaseURL.Origin(address))
      }
      guard !newAddresses.isEmpty else { throw failure }
      return try await execute(on: target, restrictedAddresses: newAddresses, body)
    }
    do {
      return try await withConnection(to: server, body)
    } catch let failure as MediaServerError where failure.reason == .certificate {
      certificateFailures[server.name] = failure
      throw failure
    }
  }

  /// 单台服务器只在原身份内重探地址。401 发现目录已变时，由目录读取者重建整个决策。
  func withConnection<T>(
    to server: PlaybackServer, panel: PlaybackPanelRead? = nil,
    _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    let original = try target(for: server)
    let snapshot = scope.catalog
    // 连接池里始终是普通连接。只有缓存地址确实有备用地址时才缩短首次定位，重探后用本轮剩余时间。
    func attempt(forceRefresh: Bool = false) async throws -> T {
      let key = ConnectionKey(identity: original.connectionID, restrictedAddresses: nil)
      let checkAddress = panel != nil && !forceRefresh && original.delegatedConnection == nil
        && (original.configuration.config?.candidateBaseURLs.count ?? 0) > 1
        && connections.cachedValue(for: key) != nil
      return try await execute(on: original, forceRefresh: forceRefresh) { connection in
        guard let panel else { return try await body(connection) }
        if var direct = connection as? EmbyServerConnection {
          direct.client.panelRead = panel
          direct.client.addressProbe = checkAddress ? EmbyClient.AddressProbe() : nil
          return try await body(direct)
        }
        if var proxy = connection as? MoviePilotServerConnection {
          proxy.client.panelRead = panel
          return try await body(proxy)
        }
        return try await body(connection)
      }
    }
    if original.delegatedConnection != nil {
      do {
        return try await attempt()
      } catch let error as MediaServerError where error.reason.isServerWide || error.reason == .forbidden {
        guard isCurrent(server) else { throw CatalogChange.superseded }
        targets[server.name]?.nextCheckAt = nextConnectionCheck(for: server.name, after: error)
        changeAccess(for: server, to: nil, binding: original.account?.binding)
        throw CatalogChange.superseded
      }
    }
    do {
      do {
        return try await attempt()
      } catch let error as MediaServerError where error.reason == .unreachable {
        return try await attempt(forceRefresh: true)
      }
    } catch var failure as MediaServerError where failure.reason == .certificate {
      let addresses = original.configuration.config?.candidateBaseURLs ?? []
      failure.certificateOrigins.formUnion(addresses.map(MediaServerBaseURL.Origin.init))
      throw failure
    } catch let error as MediaServerError where error.reason == .unauthorized {
      guard scope.catalog == snapshot else { throw CatalogChange.superseded }
      guard let fresh = try await catalogForRetry(), fresh != snapshot else { throw error }
      throw CatalogChange.reloadedAfterUnauthorized
    }
  }

  /// 已点中的服务器条目只在原服务器上有意义。单台按 ID 读取可以跟随密钥更新，不能跟随换服。
  func withNamedConnection<T>(
    to server: PlaybackServer, _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    if scope.apiService?.canRequestSuperUserEndpoints != true {
      _ = try? await checkingConnections[server.name]?.value()
    }
    // 卡片持有的是目标归属。等待直连或重读配置后，每次都从当前目录取得连接。
    try checkDestination(server.destination)
    return try await withCatalog(startingAt: scope.catalog) { catalog in
      let current = try catalog.serverForDirectItem(named: server.name, destination: server.destination)
      return try await self.withConnection(to: current, body)
    }
  }

  /// 队列和换集按当前目录取连接。新连接必须仍指向原服务器和个人绑定。
  func withEpisodeConnection<T>(
    from original: any MediaServerConnection, policy: ReadPolicy = .lookup,
    _ body: (PlaybackServerCatalog, any MediaServerConnection) async throws -> T
  ) async throws -> T {
    try await withCatalog(policy: policy) { catalog in
      guard let access = original.delegatedAuthorization else { return try await body(catalog, original) }
      let server = try catalog.serverForDirectItem(named: original.serverName, destination: access.destination)
      return try await self.withConnection(to: server) { try await body(catalog, $0) }
    }
  }

  /// 入库定位只允许在开始时已有的目标上重算。严格匹配取完整目录，不能因过滤了换址的目标而降级。
  func withLibraryTargets<T>(
    preferring name: String?, _ plan: ([PlaybackServer], PlaybackServerCatalog, _ complete: Bool) async throws -> T
  ) async throws -> T {
    let initial = try await catalog()
    return try await withCatalog(startingAt: initial) { catalog in
      let eligible = catalog.playable(preferring: name).filter { !catalog.newDestinations.contains($0.name) }
      let complete = eligible.count == initial.playable.count && eligible.count == catalog.playable.count
      return try await plan(eligible, catalog, complete)
    }
  }

  /// 定位时冻结目标。前一项重连可能同时更新多台密钥，后续各项仍须核对各自的地址和用户。
  struct LibraryRefresh {
    let serverName: String
    let request: MediaLibraryRefreshScope
    let perform: @MainActor () async throws -> Bool
  }

  func libraryRefresh(
    _ request: MediaLibraryRefreshScope, on server: PlaybackServer, selectedBy connection: (any MediaServerConnection)? = nil
  ) throws -> LibraryRefresh {
    _ = try target(for: server)
    let selected = connection?.reportingIdentity
    return LibraryRefresh(serverName: server.name, request: request) { [self] in
      var destination = selected
      var submitted = false
      @MainActor func send() async throws -> Bool {
        guard let current = targets[server.name], server.destination == current.server.destination else {
          throw CatalogChange.superseded
        }
        let library = try await execute(on: current) { connection -> (any MediaLibraryManaging)? in
          guard let library = connection as? any MediaLibraryManaging else { return nil }
          if let destination, destination != connection.reportingIdentity { throw CatalogChange.superseded }
          destination = connection.reportingIdentity
          return library
        }
        guard let library else { return false }
        // 提交前核对目录。发出后回执属于这次扫描，密钥轮换不能把已受理或结果未确认改成“请重试”。
        _ = try target(for: current.server)
        submitted = true
        try await scope.run { try await library.refreshLibrary(request) }
        return true
      }
      // 建连期间换密钥时还没有发出请求。交给服务器后，只有明确拒绝认证才允许再发一次。
      let attempted = targets[server.name]?.server
      do {
        return try await send()
      } catch {
        try scope.check()
        if (error as? MediaServerError)?.reason == .unauthorized {
          if targets[server.name]?.server == attempted { _ = try await catalogForRetry() }
        } else if submitted || !(error is CatalogChange) {
          throw error
        }
        guard let updated = targets[server.name]?.server, updated != attempted else { throw error }
        return try await send()
      }
    }
  }

  private func execute<T>(
    on target: Target, forceRefresh: Bool = false, restrictedAddresses: [URL]? = nil,
    _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    let server = target.server
    let validate: @MainActor @Sendable () throws -> Void = { [weak self] in
      guard let self else { throw CancellationError() }
      _ = try self.target(for: server)
    }
    if let direct = target.delegatedConnection {
      try validate()
      try direct.validateForReading()
      var borrowed = direct
      borrowed.client.validateRequest = {
        try validate()
        try direct.validateForReading()
      }
      let result = try await body(borrowed)
      try validate()
      return result
    }
    let key = ConnectionKey(identity: target.connectionID, restrictedAddresses: restrictedAddresses)
    do {
      let connection = try await connections.value(
        for: key, forceRefresh: forceRefresh, validate: validate
      ) { [self] in
        // 重探地址时，沿用上一次建连已经核实的用户和服务器 ID。
        let target = try self.target(for: server)
        #if TESTING
          if let override = connectionOverrideForTesting { return try await override(target.configuration) }
        #endif
        if server.access == .moviePilot {
          return try moviePilotConnector.connect(server: server, scope: scope, validate: validate)
        }
        guard server.access == .embyDirect, let config = target.configuration.config else {
          throw PlaybackError.noPlayableServer
        }
        guard let connector = MediaServerAdapters.connector(
          for: server.type, scope: scope, previous: target.account ?? target.retiredAccount, serverID: target.serverID)
        else { throw PlaybackError.noPlayableServer }
        return try await connector.connect(
          server: target.configuration, config: config,
          candidateBaseURLs: restrictedAddresses ?? config.candidateBaseURLs,
          preferredUserName: target.preferredUserName, session: mediaServerSession, validate: validate)
      }
      try validate()
      try accept(connection, for: server, key: key)
      // 缓存的连接可能沿用到新目录。只给本次借出的副本绑定当前目标。
      let result: T
      if var emby = connection as? EmbyServerConnection {
        emby.client.validateRequest = validate
        result = try await body(emby)
      } else {
        result = try await body(connection)
      }
      try validate()
      return result
    } catch {
      try scope.check()
      // 已经发出的请求有明确结果时，保留认证拒绝和证书失败。后续仍由各操作按目标校验重试范围。
      if let failure = error as? MediaServerError, failure.reason == .unauthorized || failure.reason == .certificate {
        throw failure
      }
      try validate()
      throw error
    }
  }
}

/// 目录只暴露访问决策和不透明身份，不携带地址、用户或密钥。
nonisolated struct PlaybackServer: Equatable, Sendable {
  nonisolated enum Access: Equatable, Sendable {
    case embyDirect, moviePilot
  }

  nonisolated enum UnavailableReason: Equatable, Sendable {
    case disabled, unsupportedType, incompleteConfiguration, requiresNewerMoviePilot
  }

  fileprivate nonisolated enum Availability: Equatable, Sendable {
    case available(Access)
    case unavailable(UnavailableReason)

    var access: Access? {
      if case .available(let access) = self { return access }
      return nil
    }
  }

  /// 仅在本会话内标记条目 ID 的归属。不向页面传递配置、地址或密钥。
  nonisolated struct Destination: Hashable, Sendable {
    fileprivate let id = UUID()
  }

  /// 连接和预热随配置变化而失效。仅换密钥时，卡片上的条目 ID 仍属于原目标。
  let identity = UUID()
  let destination: Destination
  let name: String
  let type: String
  let isEnabled: Bool
  fileprivate let availability: Availability

  var access: Access? { availability.access }
  static let localName = "MoviePilot Local"
  static func isMoviePilotLocal(name: String, type: String) -> Bool {
    name == localName && type.lowercased() == "local"
  }
  var isMoviePilotLocal: Bool { Self.isMoviePilotLocal(name: name, type: type) }

  /// 编号格式由媒体服务器类型决定，和连接方式无关。
  func playbackItemID(_ id: String) -> String {
    MediaServerType(rawValue: type.lowercased()).playbackItemID(id)
  }

  var unavailableReason: UnavailableReason? {
    if case .unavailable(let reason) = availability { return reason }
    return nil
  }

  var isPlayable: Bool { access != nil }
}

/// 本轮现读的条目沿用目录规则。详情页留存的编号要记住当时能否确认归属。
nonisolated enum LibraryItemOrigin: Hashable, Sendable {
  case current
  case unconfirmed
  case server(PlaybackServer.Destination)
}

/// 一次读取的播放服务器目录：哪些服务器能在应用内播放、按什么顺序试、按条目 ID 兜底要不要外部编号对上。
/// 由 `PlaybackServerPool.catalog(forceRefresh:)` 统一读取并构造（列表从哪来只由连接池决定），
/// 播放层只读这里的摘要，不自己读 `MediaServerConf`。
nonisolated struct PlaybackServerCatalog: Equatable, Sendable {
  /// TV 选择范围内的服务器（含 MP 停用和不能播的），保持 MoviePilot 配置顺序。
  let servers: [PlaybackServer]
  /// 启用的服务器名称，保持配置顺序。
  let enabledServerNames: [String]
  let playableNames: Set<String>

  /// 首页 `/mediaserver/latest|playing` 的读取集合。后端按名称取媒体服务器模块实例，
  /// 类型为空白值的配置没有实例，请求会 502；它们仍留在 `enabledServerNames` 里参与
  /// 条目 ID 严格匹配，但不能进入首页读取。
  nonisolated var readableServerNames: [String] {
    servers.filter {
      $0.isEnabled && !$0.type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }.map(\.name)
  }

  /// 媒体库页能浏览的服务器，和首页读取集合一致。
  var browsableServers: [MediaLibraryServer] {
    readableServerNames.compactMap { name in
      server(named: name).map { MediaLibraryServer(name: name, destination: $0.destination) }
    }
  }

  /// 只在一次读取中途换目录时使用，不写回连接池当前目录。
  fileprivate var newDestinations: Set<String> = []

  /// 只限制按本地编号补查。按作品外部编号搜索始终可用。
  nonisolated enum ItemIDPolicy: String, Sendable {
    case single, multiple, requireMatch, externalOnly

    func strictness(on server: String, owner: String?, expected: LibraryItemExpectation) -> Bool? {
      guard self != .externalOnly else { return nil }
      guard let strict = PlaybackServerPool.idFallbackStrictness(on: server, owner: owner, strict: self == .multiple)
      else { return nil }
      if self == .requireMatch { return expected.externalIDs.isEmpty ? nil : true }
      return strict
    }
  }

  /// 目录可推断直连服务器上的旧编号。经代理取得的本地编号必须由入库记录指明所属服务器。
  func itemIDPolicy(on name: String, owner: String? = nil, origin: LibraryItemOrigin = .current) -> ItemIDPolicy {
    let server = server(named: name)
    if owner == nil, server?.access == .moviePilot { return .externalOnly }
    if case .server(let destination) = origin, server?.destination != destination { return .externalOnly }
    if origin == .unconfirmed || newDestinations.contains(name) { return .requireMatch }
    return requiresStrictMatch ? .multiple : .single
  }

  func itemIDPolicy(on name: String, for context: EpisodePlaybackContext) -> ItemIDPolicy {
    itemIDPolicy(on: name, owner: context.libraryItem?.server, origin: context.origin)
  }

  func origin(forOwner owner: String?) -> LibraryItemOrigin {
    let source: PlaybackServer?
    if let owner { source = server(named: owner) }
    else if playable.count == 1, let only = playable.first, itemIDPolicy(on: only.name) == .single { source = only }
    else { source = nil }
    return source.map { .server($0.destination) } ?? .unconfirmed
  }

  let hasExcludedServers: Bool

  var excludingLocalMediaServer: Self {
    Self(servers: servers.filter { !$0.isMoviePilotLocal },
      requiresStrictMatch: requiresStrictMatch, hasExcludedServers: hasExcludedServers)
  }

  func restricted(to selection: MediaServerSelection) -> Self {
    Self(servers: servers.filter { selection.contains($0.name) }, requiresStrictMatch: requiresStrictMatch,
      hasExcludedServers: hasExcludedServers || servers.contains { $0.isEnabled && !selection.contains($0.name) })
  }

  fileprivate func replacing(_ server: PlaybackServer, with replacement: PlaybackServer) -> Self {
    Self(servers: servers.map { $0 == server ? replacement : $0 },
      requiresStrictMatch: requiresStrictMatch, hasExcludedServers: hasExcludedServers)
  }

  fileprivate init(servers: [PlaybackServer], requiresStrictMatch: Bool, hasExcludedServers: Bool) {
    self.servers = servers
    self.requiresStrictMatch = requiresStrictMatch
    self.hasExcludedServers = hasExcludedServers
    enabledServerNames = servers.filter(\.isEnabled).map(\.name)
    playableNames = Set(servers.filter(\.isPlayable).map(\.name))
  }

  /// 可播放的服务器，保持 MoviePilot 配置顺序。
  nonisolated var playable: [PlaybackServer] { servers.filter(\.isPlayable) }

  nonisolated var hasPlayableServer: Bool { !playableNames.isEmpty }

  /// 只认实际按原编号核对过的服务器。无归属的旧记录需要排除每个可能的来源。
  func rejectsLibraryItem(owner: String?, origin: LibraryItemOrigin, rejectedBy: Set<PlaybackServer.Destination>) -> Bool {
    guard !rejectedBy.isEmpty else { return false }
    guard let owner else {
      return !hasExcludedServers && servers.allSatisfy { !$0.isEnabled || rejectedBy.contains($0.destination) }
    }
    guard let server = server(named: owner), rejectedBy.contains(server.destination) else { return false }
    if case .server(let destination) = origin { return server.destination == destination }
    return true
  }

  /// 本轮用过的目录中只要有一份启用了多台服务器，无归属的条目 ID 就可能撞号。
  /// 由此得出的每台服务器的核对规则也是集索引缓存键的一部分。
  fileprivate(set) var requiresStrictMatch: Bool

  /// 直接按文件 ID 读条目或起播时没有作品编号可核对。不要把旧 ID 发到另一台服务器。
  func serverForDirectItem(
    named name: String, destination: PlaybackServer.Destination? = nil
  ) throws -> PlaybackServer {
    let current = server(named: name)
    if let destination, current?.destination != destination { throw PlaybackServerPool.CatalogChange.superseded }
    guard let server = current else { throw PlaybackError.noPlayableServer }
    guard server.isPlayable else {
      if server.unavailableReason == .requiresNewerMoviePilot { throw PlaybackError.moviePilotTooOld(name) }
      if server.unavailableReason == .incompleteConfiguration {
        throw PlaybackError.server("请检查媒体服务器“\(name)”的地址和 API 密钥")
      }
      throw server.unavailableReason == .unsupportedType
        ? PlaybackError.serverNotSupported(name) : PlaybackError.noPlayableServer
    }
    guard !newDestinations.contains(name) else { throw PlaybackServerPool.CatalogChange.superseded }
    return server
  }

  /// 目录里的一台（含不能播的，用来区分不能播的原因）；没有这台时为 nil。
  nonisolated func server(named name: String) -> PlaybackServer? {
    servers.first { $0.name == name }
  }

  /// 目录里能播的某一台；不存在或不能播时为 nil。
  nonisolated func playableServer(named name: String) -> PlaybackServer? {
    guard let server = server(named: name), server.isPlayable else { return nil }
    return server
  }

  /// 可播放的服务器，`preferring` 指定的排在最前，其余保持 MoviePilot 配置顺序。
  nonisolated func playable(preferring name: String?) -> [PlaybackServer] {
    let playable = self.playable
    guard let name, let index = playable.firstIndex(where: { $0.name == name }) else { return playable }
    var ordered = playable
    ordered.insert(ordered.remove(at: index), at: 0)
    return ordered
  }
}
