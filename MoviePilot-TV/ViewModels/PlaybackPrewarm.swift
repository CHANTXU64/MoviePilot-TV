import Foundation

/// 首页「继续观看」聚焦预热的缓存键：服务器配置名 + 服务器条目 ID。
/// 条目 ID 只在它自己的服务器上有意义，所以不能省掉服务器。
nonisolated struct PlaybackPrewarmKey: Hashable, Sendable {
  let server: String
  let itemID: String

  init?(target: PlaybackTarget) {
    switch target {
    case .serverEpisode(let server, let itemID), .serverItem(let server, let itemID):
      self.server = server
      self.itemID = itemID
    case .libraryItem, .seriesFile, .episode:
      return nil
    }
  }
}

/// 预热的结果。单集给剧集上下文和整剧的 MoviePilot 详情；电影给 MoviePilot 显示信息与作品 TMDB 编号。
/// 条目本身（含续播点）、播放信息、播放会话都不预热，起播时照旧现读。
nonisolated struct PlaybackPrewarmValue: Sendable {
  /// 单集的剧集上下文：选集面板和播完接下一集用它。
  struct EpisodeContext: Sendable {
    let queued: QueuedEpisode
    let detail: MediaInfo
  }

  var episode: EpisodeContext?
  var movie: PlaybackMetadataLookup.Resolution?

  /// 什么都没查到（条目不在、认不出、不是电影或单集）：不写缓存，下次聚焦重新预热。
  var isEmpty: Bool { episode == nil && movie == nil }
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

/// 「继续观看」起播要看的预热：键和这次等待的上限。上限从按下播放算起，不放进共享加载内部，
/// 这样预热跑了 4.8 秒时按下播放只等剩下的 0.2 秒。
nonisolated struct PlaybackPrewarmRequest: Sendable {
  let key: PlaybackPrewarmKey
  let deadline: ContinuousClock.Instant
}

/// 预热的时间参数。默认值即线上行为，测试注入更短的时长。
nonisolated struct PlaybackPrewarmTiming: Sendable {
  /// 聚焦停留多久后开始预热。
  var focusDelay: Duration = .milliseconds(300)
  /// 单集起播最多等剧集上下文这么久，与冷起播的 `serverEpisodeContextTimeout` 同一来源。
  var contextTimeout: Duration = PlaybackCoordinator.serverEpisodeContextTimeout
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
  private let cache: CoalescingCache<PlaybackPrewarmKey, PlaybackPrewarmValue>
  /// 还没到点的聚焦计时。焦点移走、页面消失、开始播放和拆除时取消。
  private var focusTask: Task<Void, Never>?
  /// 当前聚焦的卡；焦点移走后清空。作废时用来看在途加载是否还值得为它重读（见 `checkFocused`）。
  private var focusedKey: PlaybackPrewarmKey?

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

  /// 现在有没有可复用的预热结果：命中、在途或都没有。只看缓存，不发起请求。
  func state(for key: PlaybackPrewarmKey) -> PlaybackPrewarmState {
    if cache.cachedValue(for: key) != nil { return .hit }
    return cache.isLoadingValue(for: key) ? .inFlight : .cold
  }

  /// 聚焦停留后预热这一张。同一张卡再聚焦（页面重新可见、焦点绕回）会重置计时；加载本身靠缓存合并，
  /// 命中或在途都不会重复请求，所以不另建“已预热”集合。
  /// `canStart` 在计时到点时检查：已经在播放、播放已不可用或作用域已拆除就不预热。
  func focus(_ key: PlaybackPrewarmKey, canStart: @escaping @MainActor () -> Bool) {
    cancelFocus()
    focusedKey = key
    focusTask = Task { [weak self] in
      guard let self else { return }
      guard (try? await Task.sleep(for: timing.focusDelay)) != nil else { return }
      // 先看取消再清引用：旧计时被取消后才恢复时，不能把用户刚装上的新计时清掉，
      // 否则之后焦点移走时 `cancelFocus()` 取消不到新计时，它仍会在到点后预热。
      guard !Task.isCancelled else { return }
      self.focusTask = nil
      guard canStart() else { return }
      _ = try? await self.cache.value(
        for: key, validate: { try self.scope.check(); try self.checkFocused(key) },
        load: { try await self.load(key) })
    }
  }

  /// 焦点移走、页面消失、开始播放和拆除时停掉还没到点的计时。已经发出的加载不取消，结果照常保存；
  /// 同时记下焦点已不在这张卡上，作废后在途加载完成时不会再为它重读一遍（见 `checkFocused`）。
  func cancelFocus() {
    focusTask?.cancel()
    focusTask = nil
    focusedKey = nil
  }

  /// 这张卡还是当前焦点。作废后在途加载完成时若焦点已经移走，等待者直接结束，不再发起第二次加载；
  /// 加载本身不取消，成功结果仍由 `CoalescingCache` 按代际决定写不写缓存。
  private func checkFocused(_ key: PlaybackPrewarmKey) throws {
    guard focusedKey == key else { throw CancellationError() }
  }

  /// 起播前取预热：命中直接返回；在途就在 `request.deadline` 前等同一个加载；没有预热过返回 `.cold`，
  /// 调用方按原流程现读。等待超时且加载仍在途时返回 `.inFlight` + nil（放行、不补冷读，也不取消共享加载）；
  /// 加载已经跑完却没有可用结果（失败、取消或查不到）时返回 `.cold`，让起播再按原流程读一次。
  func resolve(_ request: PlaybackPrewarmRequest) async
    -> (state: PlaybackPrewarmState, value: PlaybackPrewarmValue?)
  {
    if let cached = cache.cachedValue(for: request.key) { return (.hit, cached) }
    guard cache.isLoadingValue(for: request.key) else { return (.cold, nil) }
    let remaining = max(.zero, ContinuousClock.now.duration(to: request.deadline))
    guard remaining > .zero else { return (.inFlight, nil) }
    let wait: @MainActor @Sendable () async -> PlaybackPrewarmValue? = { [weak self] in
      guard let self else { return nil }
      return try? await self.cache.value(
        for: request.key, validate: { try self.scope.check() }, load: { try await self.load(request.key) })
    }
    #if TESTING
      resolvingWaitersForTesting += 1
    #endif
    let value = await PlaybackMetadataLookup.withinTimeout(remaining, wait)
    #if TESTING
      resolvingWaitersForTesting -= 1
    #endif
    if let value { return (.inFlight, value) }
    // 等到 nil 后加载可能已经跑完：有结果按命中算；失败、取消或跑完没结果按未命中算，让起播按原流程再读；
    // 仍在途才是真的超时，放行且不补冷读。
    if let cached = cache.cachedValue(for: request.key) { return (.hit, cached) }
    return cache.isLoadingValue(for: request.key) ? (.inFlight, nil) : (.cold, nil)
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
    /// 还有没到点的聚焦计时。测试用来确认计时已经走完，而不是靠固定等待。
    var hasPendingFocusForTesting: Bool { focusTask != nil }
    /// 正在 `resolve` 里等共享加载的调用方数：测试用来确认按下播放已经进入等待。
    private(set) var resolvingWaitersForTesting = 0
  #endif

  /// 读条目，按条目自己的类型决定预热什么。失败、条目不在或类型不认识时返回空值，由 `ttlForValue` 决定不缓存。
  private func load(_ key: PlaybackPrewarmKey) async throws -> PlaybackPrewarmValue {
    try scope.check()
    let catalog = try await serverPool.catalog()
    guard let server = catalog.playableServer(named: key.server) else { return PlaybackPrewarmValue() }
    var value = PlaybackPrewarmValue()
    try await serverPool.withConnection(to: server) { connection in
      try self.scope.check()
      guard let item = try await connection.item(id: key.itemID, timeout: MediaServerHTTP.quickTimeout)
      else { return }
      try self.scope.check()
      switch item.kind {
      case .episode:
        value.episode = await Self.episodeContext(
          for: item, serverName: key.server, on: connection, scope: self.scope)
      case .movie:
        // 电影还是剧集按读回来的条目判断，不按首页卡片的类型假设。只保存显示信息和作品编号，条目用完就丢。
        value.movie = await PlaybackMetadataLookup.movieResolution(for: item, scope: self.scope)
      case .series, .other:
        break
      }
    }
    try scope.check()
    return value
  }

  /// 单集条目对应的剧集上下文：整剧详情、这一季的集列表和这一集在列表里的位置。
  /// 「继续观看」的冷起播和聚焦预热共用，避免两处各写一遍。
  static func episodeContext(
    for item: ServerMediaItem, serverName: String, on connection: any MediaServerConnection,
    scope: PlaybackScope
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
        libraryItem: MediaServerItemRef(itemID: seriesID, server: serverName))
    else { return nil }
    // 按位置取，不按 TMDB 编号再找：几集都没有编号时会取到排在前面的另一集，播完就从那一集往下接。
    let episodes = MoviePilotEpisode.list(found.list, season: found.season)
    var queued = QueuedEpisode(context: context, episode: episodes[found.index], seasonEpisodes: episodes)
    // 起播的就是这份文件（续播点在它上面）；起播时按它核对是不是同一条，再挂上下文。
    queued.preferredFile = ServerFileRef(server: serverName, itemID: item.id)
    return PlaybackPrewarmValue.EpisodeContext(queued: queued, detail: detail)
  }
}
