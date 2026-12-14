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

  func mediaServers(forceRefresh: Bool = false) async throws -> [MediaServerConf] {
    try await withAPI { try await $0.fetchCachedMediaServers(forceRefresh: forceRefresh) }
  }

  /// 失败重试前强制重读媒体服务器配置：取消（含同账号令牌刷新）照常抛出，普通读取失败返回 nil 让调用方报原错。
  func mediaServersForRetry() async throws -> [MediaServerConf]? {
    do {
      return try await mediaServers(forceRefresh: true)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try check()
      return nil
    }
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
    let type: String
    let name: String
    let restrictedAddresses: [URL]?
  }

  let scope: PlaybackScope
  private let mediaServerSession: URLSession
  /// 同一服务器的连接可复用。限制地址的恢复请求只与同样限制的请求共用连接。
  private let connections: CoalescingCache<ConnectionKey, any MediaServerConnection>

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
    connections.invalidateAll()
  }

  /// 可在应用内播放的服务器，`preferring` 指定的排在最前，其余保持 MoviePilot 配置顺序。
  nonisolated static func playableServers(in servers: [MediaServerConf], preferring name: String?) -> [MediaServerConf] {
    let playable = servers.filter(\.supportsInAppPlayback)
    guard let name, let index = playable.firstIndex(where: { $0.name == name }) else { return playable }
    var ordered = playable
    ordered.insert(ordered.remove(at: index), at: 0)
    return ordered
  }

  /// 启用了多台服务器时，不知道属于哪台的条目 ID 可能来自任何一台、还会撞号，按 ID 找到的条目要外部编号对得上才算
  /// （见 `idFallbackStrictness`）。也是集索引缓存键的一部分，各处必须用同一个判断。
  nonisolated static func requiresStrictMatch(_ servers: [MediaServerConf]) -> Bool {
    servers.filter(\.isEnabled).count > 1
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
    to server: MediaServerConf, preferredUserName: String?, certificateFailures: inout [String: MediaServerError],
    _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    if let failure = certificateFailures[server.name] {
      let newAddresses = (server.config?.candidateBaseURLs ?? []).filter { address in
        !failure.certificateOrigins.contains(MediaServerBaseURL.Origin(address))
      }
      guard !newAddresses.isEmpty else { throw failure }
      let connection = try await connection(
        to: server, preferredUserName: preferredUserName, restrictedAddresses: newAddresses)
      return try await scope.run { try await body(connection) }
    }
    do {
      return try await withConnection(to: server, preferredUserName: preferredUserName, body)
    } catch let failure as MediaServerError where failure.reason == .certificate {
      certificateFailures[server.name] = failure
      throw failure
    }
  }

  /// 用缓存的连接执行，按失败原因（见 `MediaServerError.Reason`）各重试一次：
  /// - 连不上（如离开了内网）：重新探测地址再执行。
  /// - 密钥无效（HTTP 401）：密钥可能刚在 MoviePilot 里改过，重读一次服务器配置，变了就用新配置再执行，没变就照常报错。
  /// 其他失败（证书、权限、服务器报错等）不重试。
  func withConnection<T>(
    to server: MediaServerConf, preferredUserName: String?,
    _ body: (any MediaServerConnection) async throws -> T
  ) async throws -> T {
    func attempt(_ target: MediaServerConf, forceRefresh: Bool = false) async throws -> T {
      do {
        let connection = try await connection(
          to: target, preferredUserName: preferredUserName, forceRefresh: forceRefresh)
        return try await scope.run { try await body(connection) }
      } catch var failure as MediaServerError where failure.reason == .certificate {
        let addresses = (server.config?.candidateBaseURLs ?? []) + (target.config?.candidateBaseURLs ?? [])
        failure.certificateOrigins.formUnion(addresses.map(MediaServerBaseURL.Origin.init))
        throw failure
      }
    }
    do {
      return try await attempt(server)
    } catch let error as MediaServerError where error.reason == .unreachable {
      try scope.check()
      return try await attempt(server, forceRefresh: true)
    } catch let error as MediaServerError where error.reason == .unauthorized {
      guard let fresh = try await scope.mediaServersForRetry(),
        let updated = fresh.first(where: { $0.name == server.name }), updated.config != server.config
      else { throw error }
      return try await attempt(updated)
    }
  }

  /// 取缓存的连接；缓存是按旧配置或旧 MoviePilot 用户名建立的，就重新连接。
  /// 按服务器类型和名称缓存：同名服务器改了类型（比如 Emby 换成 Jellyfin）时换用新类型的适配器。
  private func connection(
    to server: MediaServerConf, preferredUserName: String?, forceRefresh: Bool = false, restrictedAddresses: [URL]? = nil
  ) async throws -> any MediaServerConnection {
    try await scope.run {
      guard let config = server.config, config.apiKey != nil,
        let connector = MediaServerAdapters.connector(for: server.type)
      else { throw PlaybackError.noPlayableServer }
      let session = mediaServerSession
      let scope = scope
      let load: @MainActor () async throws -> any MediaServerConnection = {
        try await scope.run {
          try await connector.connect(
            server: server, config: config, candidateBaseURLs: restrictedAddresses ?? config.candidateBaseURLs,
            preferredUserName: preferredUserName, session: session, validate: scope.check)
        }
      }
      let key = ConnectionKey(type: server.type.lowercased(), name: server.name, restrictedAddresses: restrictedAddresses)
      let cached = try await connections.value(
        for: key, forceRefresh: forceRefresh, validate: scope.check, load: load)
      guard !forceRefresh, cached.config != config || cached.preferredUserName != preferredUserName else {
        return cached
      }
      return try await connections.value(for: key, forceRefresh: true, validate: scope.check, load: load)
    }
  }
}
