import Foundation

/// 播放协调器、连接池和单集解析共用的会话权限。换账号时同步失效，同账号刷新继续沿用。
@MainActor
final class PlaybackScope {
  private(set) weak var apiService: APIService?

  init(apiService: APIService) {
    self.apiService = apiService
  }

  nonisolated deinit {}

  var versionStore: PlaybackVersionStore { PlaybackVersionStore(profile: apiService?.profileKey) }
  var isActive: Bool { apiService != nil }
  var canContinue: Bool { isActive && !Task.isCancelled }

  func invalidate() { apiService = nil }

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
    let server: PlaybackServer
  }

  let scope: PlaybackScope
  private let mediaServerSession: URLSession
  private var targets: [String: Target] = [:]
  private let connections: CoalescingCache<ConnectionKey, any MediaServerConnection>

  #if TESTING
    /// 测试用：换掉真正的媒体服务器连接，验证只有连接层才知道的能力和写入语义。
    var connectionOverrideForTesting: (@MainActor (MediaServerConf) async throws -> any MediaServerConnection)?
  #endif

  init(
    apiService: APIService, mediaServerSession: URLSession = MediaServerHTTP.sharedSession,
    now: @escaping () -> Date = Date.init
  ) {
    scope = PlaybackScope(apiService: apiService)
    self.mediaServerSession = mediaServerSession
    connections = CoalescingCache(
      ttl: Self.connectionTTL, capacity: 8, renewsTTLOnAccess: false, now: now)
  }

  func tearDown() {
    scope.invalidate()
    targets.removeAll()
    connections.invalidateAll()
  }

  /// 读播放用的服务器目录。服务器列表从哪来由这里统一决定（管理员读 MoviePilot 的服务器配置），
  /// 消费方只读返回的摘要，不再自己读 `MediaServerConf`。
  /// `forceRefresh` 时重新读配置。
  func catalog(forceRefresh: Bool = false) async throws -> PlaybackServerCatalog {
    let servers = try await scope.withAPI { try await $0.fetchCachedMediaServers(forceRefresh: forceRefresh) }
    return catalog(in: servers)
  }

  /// 失败重试前强制重读服务器目录：取消照常抛出，普通读取失败返回 nil 让调用方报原来的错。
  func catalogForRetry() async throws -> PlaybackServerCatalog? {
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
    let user = scope.apiService?.currentOrStoredUserName
    var next: [String: Target] = [:]
    var entries: [PlaybackServer] = []
    for configuration in servers {
      let name = configuration.name
      let target: Target
      if let old = targets[name], old.configuration == configuration, old.preferredUserName == user {
        target = old
      } else {
        target = Target(
          configuration: configuration, preferredUserName: user,
          server: PlaybackServer(
            name: name, type: configuration.type, isEnabled: configuration.isEnabled,
            availability: Self.availability(for: configuration)))
      }
      next[name] = target
      entries.append(target.server)
    }
    targets = next
    return PlaybackServerCatalog(servers: entries)
  }

  private static func availability(for server: MediaServerConf) -> PlaybackServer.Availability {
    guard server.isEnabled else { return .unavailable(.disabled) }
    guard MediaServerAdapters.supportsInAppPlayback(type: server.type) else { return .unavailable(.unsupportedType) }
    guard let config = server.config, config.apiKey != nil, !config.candidateBaseURLs.isEmpty else {
      return .unavailable(.incompleteConfiguration)
    }
    return .available(.embyDirect)
  }

  private func target(for server: PlaybackServer) throws -> Target {
    try scope.check()
    guard server.isPlayable else { throw PlaybackError.noPlayableServer }
    guard let target = targets[server.name], target.server.identity == server.identity,
      target.preferredUserName == scope.apiService?.currentOrStoredUserName
    else { throw CancellationError() }
    return target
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

  func withConnection<T>(
    to server: PlaybackServer, _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    try await withResolvedConnection(to: server) { _, connection in try await body(connection) }
  }

  /// 多步操作要把实际取得结果的服务器身份传给下一步。401 换密钥后，原来的摘要已失效。
  func withResolvedConnection<T>(
    to server: PlaybackServer, _ body: (PlaybackServer, any MediaServerConnection) async throws -> T
  ) async throws -> T {
    let original = try target(for: server)
    func attempt(_ target: Target, forceRefresh: Bool = false) async throws -> T {
      do {
        return try await execute(on: target, forceRefresh: forceRefresh) { try await body(target.server, $0) }
      } catch var failure as MediaServerError where failure.reason == .certificate {
        let addresses = (original.configuration.config?.candidateBaseURLs ?? [])
          + (target.configuration.config?.candidateBaseURLs ?? [])
        failure.certificateOrigins.formUnion(addresses.map(MediaServerBaseURL.Origin.init))
        throw failure
      }
    }
    do {
      return try await attempt(original)
    } catch let error as MediaServerError where error.reason == .unreachable {
      return try await attempt(original, forceRefresh: true)
    } catch let error as MediaServerError where error.reason == .unauthorized {
      guard let fresh = try await catalogForRetry(),
        let updated = fresh.playableServer(named: server.name),
        updated.access == server.access, updated.identity != server.identity
      else { throw error }
      let replacement = try target(for: updated)
      guard replacement.preferredUserName == original.preferredUserName else { throw CancellationError() }
      return try await attempt(replacement)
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
    let key = ConnectionKey(identity: server.identity, restrictedAddresses: restrictedAddresses)
    do {
      let connection = try await connections.value(
        for: key, forceRefresh: forceRefresh, validate: validate
      ) { [self] in
        try validate()
        #if TESTING
          if let override = connectionOverrideForTesting { return try await override(target.configuration) }
        #endif
        guard let config = target.configuration.config,
          let connector = MediaServerAdapters.connector(for: server.type)
        else { throw PlaybackError.noPlayableServer }
        return try await connector.connect(
          server: target.configuration, config: config,
          candidateBaseURLs: restrictedAddresses ?? config.candidateBaseURLs,
          preferredUserName: target.preferredUserName, session: mediaServerSession, validate: validate)
      }
      try validate()
      let result = try await body(connection)
      try validate()
      return result
    } catch {
      try validate()
      throw error
    }
  }
}

/// 目录只暴露访问决策和不透明身份，不携带地址、用户或密钥。
nonisolated struct PlaybackServer: Equatable, Sendable {
  nonisolated enum Access: Equatable, Sendable {
    case embyDirect
  }

  nonisolated enum UnavailableReason: Equatable, Sendable {
    case disabled, unsupportedType, incompleteConfiguration
  }

  fileprivate nonisolated enum Availability: Equatable, Sendable {
    case available(Access)
    case unavailable(UnavailableReason)
  }

  let identity = UUID()
  let name: String
  let type: String
  let isEnabled: Bool
  fileprivate let availability: Availability

  var access: Access? {
    if case .available(let access) = availability { return access }
    return nil
  }

  var unavailableReason: UnavailableReason? {
    if case .unavailable(let reason) = availability { return reason }
    return nil
  }

  var isPlayable: Bool { access != nil }
}

/// 一次读取的播放服务器目录：哪些服务器能在应用内播放、按什么顺序试、按条目 ID 兜底要不要外部编号对上。
/// 由 `PlaybackServerPool.catalog(forceRefresh:)` 统一读取并构造（列表从哪来只由连接池决定），
/// 播放层只读这里的摘要，不自己读 `MediaServerConf`。
nonisolated struct PlaybackServerCatalog: Equatable, Sendable {
  /// 全部服务器（含停用和不能播的），保持 MoviePilot 配置顺序。
  let servers: [PlaybackServer]
  /// 启用的服务器名称，保持配置顺序。
  let enabledServerNames: [String]
  let playableNames: Set<String>

  fileprivate init(servers: [PlaybackServer]) {
    self.servers = servers
    enabledServerNames = servers.filter(\.isEnabled).map(\.name)
    playableNames = Set(servers.filter(\.isPlayable).map(\.name))
  }

  /// 可播放的服务器，保持 MoviePilot 配置顺序。
  nonisolated var playable: [PlaybackServer] { servers.filter(\.isPlayable) }

  nonisolated var hasPlayableServer: Bool { !playableNames.isEmpty }

  /// 启用了多台服务器时，不知道属于哪台的条目 ID 可能撞号，按 ID 兜底的条目要外部编号对上才算。
  /// 也是集索引缓存键的一部分：各处必须用同一份目录算出的结果。
  nonisolated var requiresStrictMatch: Bool { enabledServerNames.count > 1 }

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
