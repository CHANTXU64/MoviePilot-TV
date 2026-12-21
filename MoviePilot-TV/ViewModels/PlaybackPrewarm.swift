import Foundation

/// 起播可复用的辅助信息。选版必需的条目详情由读取条目的连接独立缓存，不延长观看记录的有效期。
nonisolated enum PlaybackPrewarmValue: Sendable {
  case episode(PlaybackMetadataLookup.EpisodeContext)
  case movie(MediaIdentity, PlaybackMetadataLookup.Resolution)
  case unavailable

  var isEmpty: Bool {
    if case .unavailable = self { return true }
    return false
  }
}

/// 一次起播要看预热时的状态，写进起播耗时日志（见 `PlaybackStartup.prewarm`）。
nonisolated enum PlaybackPrewarmState: String, Sendable {
  /// 聚焦时预热的结果还在，直接用了。
  case hit = "预热命中"
  /// 聚焦预热还在进行，按下播放时等的是同一个加载。
  case inFlight = "预热在途"
  /// 没有可复用的预热（没到 300 毫秒、已经过期、之前失败或换过账号），按原流程现读。
  case cold = "冷起播"
}

/// 按下播放时就确定等哪一次加载。等写回或配置期间它可能已经结束，不能再按键发起加载。
nonisolated struct PlaybackPrewarmRequest: Sendable {
  /// 冷读、等待在途以及目录重算共享同一截止时间。
  let deadline: ContinuousClock.Instant
  /// 非预热入口不记预热日志，仍使用同一份等待时限。
  let state: PlaybackPrewarmState?
  var serverIdentity: UUID?
  var value: @MainActor @Sendable () async -> PlaybackPrewarmValue? = { nil }

  var pendingItem: (@MainActor @Sendable () async throws -> Void)?

  /// 等待按下时已经在读的必要详情，超时只结束本次准备，不取消共享加载。
  @MainActor func waitForRequiredItem(on server: PlaybackServer, scope: PlaybackScope) async throws {
    guard serverIdentity == server.identity, let wait = pendingItem else { return }
    let remaining = ContinuousClock.now.duration(to: deadline)
    let completed = await PlaybackMetadataLookup.withinTimeout(remaining) {
      // 预热失败或已作废时，起播仍然按需现读。
      try? await wait()
      return true
    }
    try scope.check()
    guard completed == true else { throw PlaybackError.server("读取媒体服务器详情超时，请重试") }
  }
}

/// 预热的时间参数。默认值即线上行为，测试注入更短的时长。
nonisolated struct PlaybackPrewarmTiming: Sendable {
  /// 聚焦停留多久后开始预热。
  var focusDelay: Duration = .milliseconds(300)
  /// 单集起播最多等剧集上下文这么久，与冷起播的 `serverEpisodeContextTimeout` 同一来源。
  var contextTimeout: Duration = PlaybackPreparation.serverEpisodeContextTimeout
  /// 电影起播最多等 MoviePilot 显示信息这么久，与 `PlaybackMetadataLookup.timeout` 同一来源。
  var metadataTimeout: Duration = PlaybackMetadataLookup.timeout
}

/// 首页「继续观看」聚焦后的起播预热：按连接的准备方式预读必要条目或辅助信息。
/// 只预热有明确播放意图的那一张，不遍历整行；不请求播放信息、不建播放会话、不上报开始。
///
/// 缓存按会话隔离（`PlaybackCoordinator` 由 `SessionScope` 持有，换账号随协调器一起拆除）。同键合并在途、
/// 最后一个等待者离开也不取消加载都交给 `CoalescingCache`。播放写回、集索引刷新和回前台由协调器统一作废。
@MainActor
final class PlaybackPrewarmStore {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 同名换配置时目录会分配新身份，旧身份的缓存和在途加载都不能复用。
  private typealias Key = PlaybackItemCache.Key

  /// 最多约 20 条，10 分钟，读取不续期。
  private static let cacheTTL: TimeInterval = 600
  private static let cacheCapacity = 20

  private let scope: PlaybackScope
  private let serverPool: PlaybackServerPool
  private let timing: PlaybackPrewarmTiming
  private let cache: CoalescingCache<Key, PlaybackPrewarmValue>
  /// 每轮聚焦拥有自己的计时和缓存等待者。共享加载由缓存独立持有。
  private var focusTask: Task<Void, Never>?

  init(
    scope: PlaybackScope, serverPool: PlaybackServerPool, timing: PlaybackPrewarmTiming,
    now: @escaping () -> Date = Date.init
  ) {
    self.scope = scope
    self.serverPool = serverPool
    self.timing = timing
    cache = CoalescingCache(
      ttl: Self.cacheTTL, capacity: Self.cacheCapacity, renewsTTLOnAccess: false,
      cancelsAbandonedLoads: false,
      ttlForValue: { $0.isEmpty ? nil : Self.cacheTTL }, now: now)
  }

  func focus(
    _ key: ServerFileRef, destination: PlaybackServer.Destination?, canStart: @escaping @MainActor () -> Bool
  ) {
    cancelFocus()
    focusTask = Task { [weak self] in
      guard let self else { return }
      // 旧任务取消后不能清掉新焦点刚装上的任务。
      defer { if !Task.isCancelled { self.focusTask = nil } }
      guard (try? await Task.sleep(for: timing.focusDelay)) != nil, !Task.isCancelled, canStart() else { return }
      await SessionOperation.$isBackground.withValue(true) {
        try? await load(key, destination: destination)
      }
    }
  }

  /// 移走焦点后即使再次聚焦同一张卡，作废时旧等待者也不能再重读。已发出的加载仍会写缓存。
  func cancelFocus() {
    focusTask?.cancel()
    focusTask = nil
  }

  func request(
    for target: PlaybackTarget, requested: ContinuousClock.Instant, enabled: Bool = true
  ) -> PlaybackPrewarmRequest {
    let timeout: Duration
    if target.isServerEpisode {
      timeout = timing.contextTimeout
    } else {
      timeout = timing.metadataTimeout
    }
    let deadline = requested.advanced(by: timeout)
    guard enabled, let file = target.serverFile else {
      return PlaybackPrewarmRequest(deadline: deadline, state: nil)
    }
    let cold = PlaybackPrewarmRequest(deadline: deadline, state: .cold)
    guard let server = serverPool.currentServer(named: file.server, destination: target.destination) else { return cold }
    let identity = server.identity
    let key = Key(server: server, itemID: file.itemID)
    if let item = scope.items.prewarmedItem(for: key, deadline: deadline) { return item }
    if cache.cachedValue(for: key) != nil {
      // 真正使用时再读，期间作废或过期就走冷起播。
      return PlaybackPrewarmRequest(deadline: deadline, state: .hit, serverIdentity: identity) { [cache] in
        cache.cachedValue(for: key)
      }
    }
    guard let wait = cache.pendingLoad(for: key) else { return cold }
    return PlaybackPrewarmRequest(deadline: deadline, state: .inFlight, serverIdentity: identity) { [self] in
      if let value = cache.cachedValue(for: key) { return value }
      let remaining = ContinuousClock.now.duration(to: deadline)
      guard remaining > .zero, scope.canContinue else { return nil }
      #if TESTING
        resolvingWaitersForTesting += 1
        defer { resolvingWaitersForTesting -= 1 }
      #endif
      return await PlaybackMetadataLookup.withinTimeout(remaining) { [self] in
        guard (try? await wait()) != nil, scope.canContinue else { return nil }
        return cache.cachedValue(for: key)
      }
    }
  }

  /// 作废全部预热结果：播放写回、集索引刷新、回前台后，续播点和上下文都可能是旧的。
  /// 不动还没到点的计时：作废可能和回前台的重新聚焦同时发生，取消计时会让这张卡一直停在冷状态。
  func invalidate() {
    cache.invalidateAll()
  }

  /// 会话拆除：停掉计时并作废缓存，不再为旧账号发请求。
  func tearDown() {
    cancelFocus()
    invalidate()
  }

  #if TESTING
    /// 当前焦点还在计时或者等待结果。
    var hasPendingFocusForTesting: Bool { focusTask != nil }
    /// 已按下播放并在等待共享加载的调用方数。
    private(set) var resolvingWaitersForTesting = 0
  #endif

  /// 先从目录取得身份，再合并同一服务器上的同一条目。连接池在加载返回时也会复核身份。
  private func load(_ file: ServerFileRef, destination: PlaybackServer.Destination?) async throws {
    let catalog = try await serverPool.catalog()
    let server = try catalog.serverForDirectItem(named: file.server, destination: destination)
    let key = Key(server: server, itemID: file.itemID)
    guard cache.cachedValue(for: key) == nil else { return }
    try await serverPool.withConnection(to: server) { connection in
      let read: @MainActor () async throws -> ServerMediaItem? = {
        try await connection.item(id: key.itemID, timeout: MediaServerHTTP.quickTimeout)
      }
      // 必需详情由连接的缓存合并。再套一层共享加载会让焦点离开后仍有等待者在强刷时重读。
      if case .itemOnly = connection.filePreparation {
        _ = try await read()
        return
      }
      _ = try await cache.value(for: key, validate: self.scope.check) { [scope = self.scope] in
        guard let item = try await read(), item.id == key.itemID else { return .unavailable }
        try scope.check()
        switch item.kind {
        case .episode:
          guard let episode = await PlaybackMetadataLookup.episodeLookup(
            for: item, media: nil, on: connection, scope: scope),
            let context = episode.context(for: item, server: connection.serverName)
          else { return .unavailable }
          return .episode(context)
        case .movie:
          guard let identity = PlaybackMetadataLookup.lookupMedia(externalIDs: item.externalIDs, type: "电影")?.identity,
            let result = await PlaybackMetadataLookup.movieResolution(for: item, scope: scope)
          else { return .unavailable }
          return .movie(identity, result)
        case .series, .other:
          return .unavailable
        }
      }
    }
  }
}
