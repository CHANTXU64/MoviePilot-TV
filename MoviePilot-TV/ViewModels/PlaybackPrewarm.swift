import Foundation

/// 预热的结果。单集给剧集上下文和整剧的 MoviePilot 详情；电影给 MoviePilot 显示信息与作品 TMDB 编号。
/// 条目本身（含续播点）、播放信息、播放会话都不预热，起播时照旧现读。
nonisolated enum PlaybackPrewarmValue: Sendable {
  /// 单集的剧集上下文：选集面板和播完接下一集用它。
  struct EpisodeContext: Sendable {
    let queued: QueuedEpisode
    let detail: MediaInfo

    func matches(_ item: ServerMediaItem, file: ServerFileRef) -> Bool {
      guard queued.preferredFile == file, let seriesID = trimmedNonEmpty([item.seriesID]),
        queued.context.libraryItem == MediaServerItemRef(itemID: seriesID, server: file.server)
      else { return false }
      guard let freshID = item.tmdbEpisodeID else { return true }
      return freshID == queued.episode.tmdbEpisodeID
    }
  }

  case episode(EpisodeContext)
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
  let state: PlaybackPrewarmState
  let value: @MainActor @Sendable () async -> PlaybackPrewarmValue?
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

/// 首页「继续观看」聚焦后的起播预热：只查剧集上下文和 MoviePilot 显示信息，起播时复用。
/// 只预热有明确播放意图的那一张，不遍历整行；不请求播放信息、不建播放会话、不上报开始。
///
/// 缓存按会话隔离（`PlaybackCoordinator` 由 `SessionScope` 持有，换账号随协调器一起拆除）。同键合并在途、
/// 最后一个等待者离开也不取消加载都交给 `CoalescingCache`。播放写回、集索引刷新和回前台由协调器统一作废。
@MainActor
final class PlaybackPrewarmStore {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 缓存键是服务器配置名 + 条目 ID；最多约 20 条，10 分钟，读取不续期。
  private static let cacheTTL: TimeInterval = 600
  private static let cacheCapacity = 20

  private let scope: PlaybackScope
  private let serverPool: PlaybackServerPool
  private let timing: PlaybackPrewarmTiming
  private let cache: CoalescingCache<ServerFileRef, PlaybackPrewarmValue>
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

  func focus(_ key: ServerFileRef, canStart: @escaping @MainActor () -> Bool) {
    cancelFocus()
    focusTask = Task { [weak self] in
      guard let self else { return }
      // 旧任务取消后不能清掉新焦点刚装上的任务。
      defer { if !Task.isCancelled { self.focusTask = nil } }
      guard (try? await Task.sleep(for: timing.focusDelay)) != nil, !Task.isCancelled, canStart() else { return }
      _ = try? await cache.value(for: key, validate: scope.check) { try await self.load(key) }
    }
  }

  /// 移走焦点后即使再次聚焦同一张卡，作废时旧等待者也不能再重读。已发出的加载仍会写缓存。
  func cancelFocus() {
    focusTask?.cancel()
    focusTask = nil
  }

  func request(for target: PlaybackTarget, requested: ContinuousClock.Instant) -> PlaybackPrewarmRequest? {
    guard let key = target.serverFile else { return nil }
    if cache.cachedValue(for: key) != nil {
      // 真正使用时再读，期间作废或过期就走冷起播。
      return PlaybackPrewarmRequest(state: .hit) { [cache] in cache.cachedValue(for: key) }
    }
    guard let wait = cache.pendingLoad(for: key) else {
      return PlaybackPrewarmRequest(state: .cold) { nil }
    }
    let timeout: Duration
    if case .serverEpisode = target {
      timeout = timing.contextTimeout
    } else {
      timeout = timing.metadataTimeout
    }
    let deadline = requested.advanced(by: timeout)
    return PlaybackPrewarmRequest(state: .inFlight) { [self] in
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

  /// 读条目，按条目自己的类型决定预热什么。失败、条目不在或类型不认识时返回空值，由 `ttlForValue` 决定不缓存。
  private func load(_ key: ServerFileRef) async throws -> PlaybackPrewarmValue {
    try scope.check()
    let catalog = try await serverPool.catalog()
    guard let server = catalog.playableServer(named: key.server) else { return .unavailable }
    return try await serverPool.withConnection(to: server) { connection in
      try self.scope.check()
      guard let item = try await connection.item(id: key.itemID, timeout: MediaServerHTTP.quickTimeout),
        item.id == key.itemID
      else { return .unavailable }
      try self.scope.check()
      switch item.kind {
      case .episode:
        guard let context = await Self.episodeContext(for: item, on: connection, scope: self.scope)
        else { return .unavailable }
        return .episode(context)
      case .movie:
        guard let identity = PlaybackMetadataLookup.lookupMedia(externalIDs: item.externalIDs, type: "电影")?.identity,
          let result = await PlaybackMetadataLookup.movieResolution(for: item, scope: self.scope)
        else { return .unavailable }
        return .movie(identity, result)
      case .series, .other:
        return .unavailable
      }
    }
  }

  /// 单集条目对应的剧集上下文：整剧详情、这一季的集列表和这一集在列表里的位置。
  /// 「继续观看」的冷起播和聚焦预热共用，避免两处各写一遍。
  static func episodeContext(
    for item: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope
  ) async -> PlaybackPrewarmValue.EpisodeContext? {
    guard item.kind == .episode, let seriesID = trimmedNonEmpty([item.seriesID]) else { return nil }
    guard
      let detail = await PlaybackMetadataLookup.seriesDetail(
        for: item, media: nil, on: connection, scope: scope),
      let found = await PlaybackMetadataLookup.episodeInSeason(for: item, detail: detail, scope: scope)
    else { return nil }
    // 跨季的上一集/下一集按详情页那份季目录走；详情没给当前季时至少带上它。
    var seasons = MediaDetailEpisodeSeasons.selectable(detail.season_info ?? [])
      .compactMap(\.season_number)
    if !seasons.contains(found.season) { seasons.append(found.season) }
    guard
      let context = EpisodePlaybackContext(
        media: detail, episodeGroup: nil, seasons: seasons,
        libraryItem: MediaServerItemRef(itemID: seriesID, server: connection.serverName))
    else { return nil }
    // 按位置取，不按 TMDB 编号再找：几集都没有编号时会取到排在前面的另一集，播完就从那一集往下接。
    let episodes = MoviePilotEpisode.list(found.list, season: found.season)
    var queued = QueuedEpisode(context: context, episode: episodes[found.index], seasonEpisodes: episodes)
    // 起播的就是这份文件（续播点在它上面）；起播时按它核对是不是同一条，再挂上下文。
    queued.preferredFile = ServerFileRef(server: connection.serverName, itemID: item.id)
    return PlaybackPrewarmValue.EpisodeContext(queued: queued, detail: detail)
  }
}
