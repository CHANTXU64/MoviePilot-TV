import Combine
import Foundation

/// 缓存里同时表示命中和未命中；不能直接用 `MediaMapping?`，否则未命中会被当成缓存缺失。
nonisolated enum MediaMappingCacheEntry: Equatable, Sendable {
  case mapping(MediaMapping)
  case miss
}

/// TMDB 条目的海报和背景图路径（没有的记为 nil）：首页海报和「继续观看」剧照读不出来时替用。
/// 同一次详情请求同时拿到两个路径，两个入口共用一个缓存。
nonisolated struct TmdbArtwork: Equatable, Sendable {
  let posterPath: String?
  let backdropPath: String?
  let confirmedEmpty: Bool

  init(_ detail: MediaInfo, id: Int) {
    let matches = detail.tmdb_id == nil || detail.tmdb_id == id
    posterPath = matches ? detail.poster_path?.nilIfBlank : nil
    backdropPath = matches ? detail.backdrop_path?.nilIfBlank : nil
    confirmedEmpty = posterPath == nil && backdropPath == nil && detail.tmdb_id == id && detail.title?.nilIfBlank != nil
  }

  var hasImage: Bool { posterPath != nil || backdropPath != nil }
}

/// 会话内接口缓存的时长。读取不续期的缓存在这里集中写一份，避免 TTL 和按值定的 TTL 分叉。
private enum SessionCacheLifetime {
  static let seasonCatalog: TimeInterval = 12 * 3600
  /// 后端查询失败和“本来就没有剧集组”都会回空列表：剧集组空表只短暂记住。
  static let emptyEpisodeGroups: TimeInterval = 3600
  static let settledSeasonEpisodes: TimeInterval = 7 * 24 * 3600
  static let liveSeasonEpisodes: TimeInterval = 6 * 3600
  static let mediaDetail: TimeInterval = 12 * 3600
  static let mappingMiss: TimeInterval = 3600
  static let mediaRecognitionHit: TimeInterval = 7 * 24 * 3600
  static let mediaRecognitionMiss: TimeInterval = 3600
}

/// 一次会话（服务器 + 账号 + 权限指纹）内共享的协作对象。
///
/// 由所属 `APIService` 持有。同账号换票沿用原作用域，换账号、有效权限变化或登出时整体拆除。
/// 因此作用域内的对象不需要各自监听会话变化再自清，生命周期本身保证它们不跨会话存活。
@MainActor
final class SessionScope {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let mediaPreloader: MediaPreloader
  let imageWarmer: MPImageWarmer
  let playbackCoordinator: PlaybackCoordinator
  let libraryRecognition = LibraryRecognitionHistory()
  let favorites: MediaFavorites
  let watchMarks: ManualWatchMarks
  private(set) var episodeTrial: EpisodeTrialService

  // MARK: - 短暂内存缓存 (提升二级页面和分季组件流畅度)
  /// 剧集组目录：大多数剧本来就没有，空列表也要存，但只存 1 小时。
  let episodeGroupsCache = CoalescingCache<String, [EpisodeGroup]>(
    ttl: SessionCacheLifetime.seasonCatalog, capacity: 20, renewsTTLOnAccess: false,
    ttlForValue: { $0.isEmpty ? SessionCacheLifetime.emptyEpisodeGroups : SessionCacheLifetime.seasonCatalog })
  /// 标准分季目录：12 小时，读取不续期。空列表可能是后端查询失败，不存、也不覆盖已有的非空值。
  nonisolated struct SeasonQuery: Hashable, Sendable {
    let identity: MediaIdentity
    let title: String?
    let year: String?
    let season: Int?

    // 请求保留标题和年份。只有缓存与观察者按明确的 TMDB 剧号共用同一张表。
    var cacheKey: Self {
      guard identity.source == "themoviedb",
        MediaIdentifier.positiveNumericSourceIdentifier(identity.mediaId) != nil else { return self }
      return Self(identity: identity, title: nil, year: nil, season: season)
    }
  }
  let mediaSeasonsCache = CoalescingCache<SeasonQuery, [TmdbSeason]>(
    ttl: SessionCacheLifetime.seasonCatalog, capacity: 20, renewsTTLOnAccess: false,
    ttlForValue: { $0.isEmpty ? nil : SessionCacheLifetime.seasonCatalog })
  let groupSeasonsCache = CoalescingCache<String, [TmdbSeason]>(
    ttl: SessionCacheLifetime.seasonCatalog, capacity: 20, renewsTTLOnAccess: false,
    ttlForValue: { $0.isEmpty ? nil : SessionCacheLifetime.seasonCatalog })
  /// 详情页集列表、播放队列与「继续播放」对集共用的季集列表。「继续播放」每次读一部剧的全部季，季多的剧也要放得下。
  /// 空列表可能是后端查询失败，不存、也不覆盖已有的非空值；已完结的季存 7 天，在播的季存 6 小时，读取不续期。
  let tmdbEpisodesCache = CoalescingCache<String, [TmdbEpisode]>(
    ttl: SessionCacheLifetime.liveSeasonEpisodes, capacity: 256, renewsTTLOnAccess: false,
    ttlForValue: { episodes in
      guard !episodes.isEmpty else { return nil }
      return TmdbSeasonSettlement.isSettled(episodes, now: Date())
        ? SessionCacheLifetime.settledSeasonEpisodes : SessionCacheLifetime.liveSeasonEpisodes
    })
  /// 入库状态是短期快照。浏览不续期，新入库的条目较快有机会重新命中。
  let mediaCardStatuses = CoalescingCache<MediaStatusQuery, MediaCardStatus>(
    ttl: 60, capacity: 1024, renewsTTLOnAccess: false,
    ttlForValue: { $0.item == nil ? 20 : 60 })
  let mediaStatusBatcher: MediaStatusBatcher
  let libraryContentChanges = PassthroughSubject<LibraryContentChange, Never>()
  let cardStatusInvalidations = PassthroughSubject<(identity: MediaIdentity, type: String)?, Never>()
  private var destinationChanges: AnyCancellable?
  private var watchMarkAvailability: AnyCancellable?

  /// /media/status 会用 MP 本机已知映射回查 TMDB。刚补齐关系时只重读此前未命中的来源。
  func mappingDidResolve(identity: MediaIdentity, type: String) {
    mediaCardStatuses.invalidate { key in
      key.matchesMapping(identity, type: type) && mediaCardStatuses.cachedValue(for: key)?.item == nil
    }
    // 批查失败时没有可清的缓存，但屏幕上的卡片和已打开的详情仍需要新映射。
    cardStatusInvalidations.send((identity, type))
  }

  func invalidateCardStatuses() {
    mediaCardStatuses.invalidateAll()
    mediaStatusBatcher.discardPending()
    playbackCoordinator.discardLibraryIDs()
  }

  /// 先让写入前的在途结果失效，再通知可见卡片和详情。不可见页面回到前台再查。
  func libraryContentChanged(_ change: LibraryContentChange) {
    switch change {
    case .files:
      invalidateCardStatuses()
      playbackCoordinator.invalidateLibraryReads()
    case .work:
      mediaCardStatuses.invalidate(where: change.concerns)
      playbackCoordinator.discardLibraryIDs(matching: change)
    }
    reads.existence.invalidate { change.concerns($0.query, tmdbID: $0.tmdbID) }
    reads.missing.invalidate { change.concerns($0.query, tmdbID: $0.tmdbID) }
    reads.statistics.invalidateAll()
    reads.space.invalidateAll()
    libraryContentChanges.send(change)
  }

  nonisolated struct SubscriptionQuery: Hashable, Sendable {
    let identity: MediaIdentity
    let type: String?
    let season: Int?
    let exact: Bool
    let title: String?
    let year: String?
  }
  let subscriptionStatusCache = CoalescingCache<SubscriptionQuery, Bool>(
    ttl: 120, capacity: 100, renewsTTLOnAccess: false)
  /// 长按菜单核实过的订阅。只用来显示下一次操作，不能用作删除目标。
  struct MenuSubscription: Hashable {
    let identity: MediaIdentity
    let type: String?
    let season: Int?

    init?(_ media: MediaInfo) {
      guard let identity = media.identity, media.canDirectlySubscribe else { return nil }
      self.identity = identity
      type = media.type
      season = media.season
    }
  }
  /// 记录号关联同一条订阅的原来源和 TMDB 卡片，便于同时恢复或移除显示状态。
  @Published var confirmedMenuSubscriptions: [MenuSubscription: Int] = [:]
  /// 按原编号重读后还没核对通过的订阅。页面上的旧记录再次写入前仍要重读，直到核对通过。
  var subscriptionsNeedingRecheck: Set<Int> = []

  /// 从订阅列表编辑时没有卡片回调。重新核实记录后，也要恢复换票前已知的原来源卡片。
  func restoreMenuSubscription(_ row: Subscribe, aliases: [MenuSubscription]) {
    let media = row.navigationMediaInfo()
    guard let id = row.id, let key = MenuSubscription(media) else { return }
    var restored = confirmedMenuSubscriptions
    var sources = Set<MediaIdentity>()
    for alias in aliases + [key] where alias.type == key.type && alias.season == key.season {
      guard restored[alias] == nil || restored[alias] == id else { continue }
      restored[alias] = id
      sources.insert(alias.identity)
    }
    mediaPreloader.markSubscribed(for: media, aliases: sources)
    if restored != confirmedMenuSubscriptions { confirmedMenuSubscriptions = restored }
  }

  enum RemovedSubscription {
    case record(Int)
    case media(MediaIdentity, season: Int?)
  }

  // 每次进入页面都刷新。只合并在途的站点查询，已加载的列表由页面按来源保留。
  let searchableSites = CoalescingCache<String, SearchSiteScope>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })

  let reads = SessionReadCaches()
  let mediaSourceCatalogCache = CoalescingCache<String, [MediaSourceInfo]>(
    ttl: 300, capacity: 1, renewsTTLOnAccess: false, ttlForValue: { $0.isEmpty ? nil : 300 })
  /// 只合并在途的播放目录读取。两份配置各自保留原来的缓存和有效期。
  let playbackServerReads = CoalescingCache<String, (servers: [MediaServerConf], clientsError: (any Error)?)>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })
  /// 各台媒体服务器上的库通常存 10 分钟，本地分库未就绪时缩短到 15 秒，便于重新进入时发现恢复。
  let mediaServerLibrariesCache = CoalescingCache<MediaLibraryServer, [MediaServerLibrary]>(
    // 列表仍按期刷新，单集记忆只取同一目标最近已核实的服务器标识。
    ttl: 600, capacity: 32, renewsTTLOnAccess: false, retainsExpiredValues: true,
    ttlForValue: { libraries in libraries.contains { $0.indexState != nil } ? 15 : 600 })
  /// 媒体库条目按标题、年份识别出的 TMDB 编号（认不出的记为 nil），首页「最近添加」每次刷新不再重新识别。
  /// 认出存 7 天，认不出存 1 小时；请求失败不写缓存。
  let libraryRecognitionCache = CoalescingCache<String, Int?>(
    ttl: SessionCacheLifetime.mediaRecognitionMiss, capacity: 4096, renewsTTLOnAccess: false,
    ttlForValue: {
      $0 == nil ? SessionCacheLifetime.mediaRecognitionMiss : SessionCacheLifetime.mediaRecognitionHit
    })
  /// 后端按片名识别出的豆瓣条目（认不出的记为 nil）。只按片名和季号查，同一查询不再重复请求后端。
  let doubanRecognitionCache = CoalescingCache<String, String?>(
    ttl: SessionCacheLifetime.mediaRecognitionMiss, capacity: 1024, renewsTTLOnAccess: false,
    ttlForValue: {
      $0 == nil ? SessionCacheLifetime.mediaRecognitionMiss : SessionCacheLifetime.mediaRecognitionHit
    })
  /// TMDB 条目的海报和背景图路径（没有的记为 nil），「最近添加」海报和「继续观看」剧照读不出来时替用。
  let tmdbArtworkCache = CoalescingCache<String, TmdbArtwork>(
    ttl: SessionCacheLifetime.mediaDetail, capacity: 4096, renewsTTLOnAccess: false,
    ttlForValue: { artwork in
      if artwork.hasImage { return SessionCacheLifetime.mediaDetail }
      return artwork.confirmedEmpty ? 3600 : nil
    })
  /// 订阅的更新日期。后端第一次要逐部查，存 10 分钟；订阅增减或换了季、剧集组时键会变，直接重读。
  let subscriptionCalendarCache = CoalescingCache<SubscriptionCalendarQuery, [SubscriptionCalendarEvent]>(
    ttl: 600, capacity: 2, renewsTTLOnAccess: false)
  /// 扫描媒体库较慢，日历和状态面板共享在途请求和最近的核对结果。
  let subscriptionFilesCache = CoalescingCache<SubscriptionEpisodeFilesTarget, Set<Int>>(
    ttl: 60, capacity: 128, renewsTTLOnAccess: false, cancelsAbandonedLoads: true)

  /// 同一会话的日历和面板共用两个扫描名额。缓存命中和跟随同一请求的调用者不排队。
  static let subscriptionFileLimit = 2
  private let subscriptionFileScans = SessionReadQueue<Never>(limit: subscriptionFileLimit)

  #if TESTING
    var queuedSubscriptionFileScans: Int { subscriptionFileScans.queuedCount }
  #endif

  func withSubscriptionFileScan(_ scan: @MainActor () async throws -> Set<Int>) async throws -> Set<Int> {
    try await subscriptionFileScans.run(background: SessionOperation.isBackground, scan)
  }

  /// 用户列表和已安装的插件，用来标出订阅是谁加的，存 10 分钟。
  let serverUsersCache = CoalescingCache<String, [ServerUser]>(ttl: 600, capacity: 1, renewsTTLOnAccess: false)
  let installedPluginsCache = CoalescingCache<String, [InstalledPlugin]>(
    ttl: 600, capacity: 1, renewsTTLOnAccess: false)
  /// 非 TMDB 来源到 TMDB 的共享映射未命中缓存：只记「查过、没查到」，避免每次打开详情都走后端查询。
  /// 确认到的关系存在 `APIService` 持有的 `MediaMappingStore` 里（30 天、按服务器隔离、写盘），不放这里。
  let mediaMappingCache = CoalescingCache<String, MediaMappingCacheEntry>(
    ttl: SessionCacheLifetime.mappingMiss, capacity: 1024, renewsTTLOnAccess: false,
    ttlForValue: { $0 == .miss ? SessionCacheLifetime.mappingMiss : nil })
  /// 完整媒体详情：12 小时，读取不续期。详情请求需要登录态，只在会话内存里，换账号随作用域拆除。
  /// 每条带整份原始回包（剧集详情可达几百 KB），容量只留 32 条：够重新进入最近看过的详情，不让内存跟着浏览量涨。
  /// 最后一个等待者离开时取消在途请求：预载被 Top Shelf 的本地完整详情接管后，不再为空请求占着连接。
  nonisolated struct DetailQuery: Hashable, Sendable {
    let identity: MediaIdentity
    let type: String?
    var fallbackTitle: String?
    var fallbackYear: String?
  }
  let mediaDetailCache = CoalescingCache<DetailQuery, MediaInfo>(
    ttl: SessionCacheLifetime.mediaDetail, capacity: 32, renewsTTLOnAccess: false,
    cancelsAbandonedLoads: true,
    ttlForValue: { $0.hasDisplayableDetail ? SessionCacheLifetime.mediaDetail : nil })

  init(apiService: APIService) {
    mediaStatusBatcher = MediaStatusBatcher(service: apiService)
    imageWarmer = MPImageWarmer(apiService: apiService)
    watchMarks = ManualWatchMarks(api: apiService)
    mediaPreloader = MediaPreloader(apiService: apiService)
    #if TESTING
      let playback = apiService.makePlaybackCoordinatorForTesting?(apiService) ?? PlaybackCoordinator(apiService: apiService)
    #else
      let playback = PlaybackCoordinator(apiService: apiService)
    #endif
    playbackCoordinator = playback
    favorites = MediaFavorites(apiService: apiService, display: playback.displayDetails)
    episodeTrial = Self.makeTrial(apiService, playback: playback)
    watchMarkAvailability = playback.libraryCatalogChanges
      .merge(with: apiService.mediaServerAvailabilityChanges)
      .sink { [weak watchMarks] in watchMarks?.availabilityChanged() }
    destinationChanges = playback.libraryDestinationsRemoved.sink { [weak self] removed in
      guard let self else { return }
      // 离线快照只有配置名，其他服务器的变更不能撤销这条记录的保存。
      self.reads.filters.invalidate { key in removed.contains { $0.destination == key.server.destination } }
      self.favorites.discard { target in
        removed.contains { server in
          if let owner = target.destination { return owner == server.destination }
          return target.server == server.name
        }
      }
      self.invalidateCardStatuses()
      self.cardStatusInvalidations.send(nil)
    }
  }

  func resetTrial(using apiService: APIService) {
    episodeTrial.tearDown()
    episodeTrial = Self.makeTrial(apiService, playback: playbackCoordinator)
    episodeTrial.activate()
  }

  private static func makeTrial(_ apiService: APIService, playback: PlaybackCoordinator) -> EpisodeTrialService {
    EpisodeTrialService(
      api: apiService, activateImmediately: false,
      libraryScan: { [weak playback] context, scope in
        await playback?.requestLibraryScan(context: context, scope: scope)
      }
    ) { [weak playback] request, fresh in
      await playback?.episodeAvailability(
        for: [request.episode], context: request.playbackContext, forceRefresh: fresh)?.first
    }
  }

  /// 开关、搜索和普通配置变更只更新接口快照。删除或改换身份时同步清除对应记录的所有菜单别名。
  func invalidateSubscriptionCaches(removing target: RemovedSubscription? = nil) {
    if let target, !confirmedMenuSubscriptions.isEmpty {
      let ids: Set<Int>
      switch target {
      case .record(let id):
        ids = [id]
      case .media(let identity, let season):
        ids = Set(confirmedMenuSubscriptions.compactMap { key, id in
          key.identity == identity && (season == nil || season == key.season) ? id : nil
        })
      }
      let kept = confirmedMenuSubscriptions.filter { !ids.contains($0.value) }
      if kept.count != confirmedMenuSubscriptions.count { confirmedMenuSubscriptions = kept }
    }
    subscriptionStatusCache.invalidateAll()
    subscriptionFilesCache.invalidateAll()
  }

  /// 换票重验媒体库绑定。同账号且权限未变的表单请求仍有效，切账号或角色由整个作用域拆除。
  func credentialChanged() {
    playbackCoordinator.invalidateLibraryReads(preservingPlaybackDetails: true)
    reads.filters.invalidateAll()
    mediaCardStatuses.invalidateInFlight()
    mediaStatusBatcher.discardPending()
    searchableSites.invalidateInFlight()
    subscriptionStatusCache.invalidateInFlight()
    mediaMappingCache.invalidateInFlight()
  }

  func mediaServerSelectionChanged(_ selection: MediaServerSelection) {
    playbackCoordinator.mediaServerSelectionChanged(selection)
    mediaServerLibrariesCache.invalidate { !selection.contains($0.name) }
    favorites.discard { !selection.contains($0.server) }
  }

  func retireLocalMediaServer() {
    favorites.discard { $0.isLocal }
    guard let destination = playbackCoordinator.retireLocalMediaServer() else { return }
    reads.filters.invalidate { $0.server.destination == destination }
    mediaServerLibrariesCache.invalidate { $0.destination == destination }
  }

  /// 站点来源、协议形状和各项能力分别决定缓存范围。只清受影响的结果，保留仍可复用的读取。
  func backendChanged(
    from old: BackendVersion, to new: BackendVersion, siteSourceChanged: Bool,
    libraryReadChanged: Bool = false, libraryCheckChanged: Bool = false
  ) {
    if old.confirmed != new.confirmed || libraryReadChanged { watchMarks.availabilityChanged() }
    if old.readable != new.readable || libraryReadChanged {
      if !new.supportsReading(APIService.favoritesMinimumVersion) || libraryReadChanged {
        favorites.removeAll()
      }
      favorites.availabilityChanged()
    }
    if old.readable != new.readable || libraryReadChanged || libraryCheckChanged {
      invalidateCardStatuses()
    }
    if libraryReadChanged || libraryCheckChanged {
      reads.existence.invalidateAll()
      reads.missing.invalidateAll()
    }
    if libraryReadChanged {
      reads.filters.invalidateAll()
      playbackServerReads.invalidateAll()
      mediaServerLibrariesCache.invalidateAll()
      playbackCoordinator.invalidateLibraryReads()
    }
    if siteSourceChanged { searchableSites.invalidateAll() }
    playbackCoordinator.backendChanged(from: old, to: new)
    let protocolChanged = type(of: old.endpoints) != type(of: new.endpoints)
    if !protocolChanged && (old.readable != new.readable || siteSourceChanged) { reads.invalidateAccountOptions() }
    if protocolChanged {
      reads.invalidateAll()
      mediaDetailCache.invalidateAll()
      mediaSeasonsCache.invalidateAll()
      mediaSourceCatalogCache.invalidateAll()
      mediaServerLibrariesCache.invalidateAll()
      subscriptionStatusCache.invalidateAll()
      libraryRecognitionCache.invalidateAll()
      doubanRecognitionCache.invalidateAll()
      tmdbArtworkCache.invalidateAll()
    }
    // 季集列表从支持应用内播放的版本起才返回单集 ID。
    let episodeIDs = InAppPlaybackAvailability.directMinimumVersion
    if old.supportsReading(episodeIDs) != new.supportsReading(episodeIDs) {
      tmdbEpisodesCache.invalidateAll()
    }
    if [APIService.sharedMediaMappingMinimumVersion, APIService.mediaMappingMatchMinimumVersion].contains(where: {
      old.supportsReading($0) != new.supportsReading($0)
    }) {
      mediaMappingCache.invalidateAll()
    }
  }

  /// 仅在会话拆除时清空全部接口缓存。
  func invalidateAllCaches() {
    reads.invalidateAll()
    if !confirmedMenuSubscriptions.isEmpty { confirmedMenuSubscriptions.removeAll() }
    invalidateSubscriptionCaches()
    searchableSites.invalidateAll()
    invalidateCardStatuses()
    episodeGroupsCache.invalidateAll()
    mediaSeasonsCache.invalidateAll()
    groupSeasonsCache.invalidateAll()
    tmdbEpisodesCache.invalidateAll()
    mediaSourceCatalogCache.invalidateAll()
    playbackServerReads.invalidateAll()
    mediaServerLibrariesCache.invalidateAll()
    libraryRecognitionCache.invalidateAll()
    doubanRecognitionCache.invalidateAll()
    tmdbArtworkCache.invalidateAll()
    subscriptionCalendarCache.invalidateAll()
    serverUsersCache.invalidateAll()
    installedPluginsCache.invalidateAll()
    mediaMappingCache.invalidateAll()
    mediaDetailCache.invalidateAll()
    favorites.removeAll()
  }

  /// 会话结束时同步拆除：取消在途任务、清空缓存与订阅，旧作用域不再响应任何事件。
  func tearDown() {
    destinationChanges = nil
    watchMarkAvailability = nil
    watchMarks.availabilityChanged()
    invalidateAllCaches()
    imageWarmer.tearDown()
    mediaPreloader.tearDown()
    playbackCoordinator.tearDown()
    episodeTrial.tearDown()
  }
}

/// 同类请求共享并发名额。由调用方在缓存合并后进入队列。
@MainActor
final class SessionReadQueue<Key: Equatable> {
  nonisolated deinit {}
  private let limit: Int
  private var turns: [(key: Key?, ready: SharedResult<Void>)] = []
  var queuedCount: Int { max(0, turns.count - limit) }

  init(limit: Int) { self.limit = max(1, limit) }

  /// 用户操作跟随已经排队的同一次读取时，将它提前，不打断正在执行的请求。
  func prioritize(_ key: Key) {
    guard let index = turns.dropFirst(limit).firstIndex(where: { $0.key == key }), index > limit else { return }
    let pending = turns.remove(at: index)
    turns.insert(pending, at: limit)
  }

  func run<T>(key: Key? = nil, background: Bool, _ operation: @MainActor () async throws -> T) async throws -> T {
    let turn = SharedResult<Void>()
    // 用户打开的面板排在后台补查之前，不打断已开始的请求。
    let position = background ? turns.count : min(limit, turns.count)
    turns.insert((key, turn), at: position)
    defer {
      if let index = turns.firstIndex(where: { $0.ready === turn }) {
        turns.remove(at: index)
        if index < limit && turns.count >= limit {
          turns[limit - 1].ready.complete(with: .success(()))
        }
      }
    }
    if position >= limit { try await turn.wait().get() }
    try Task.checkCancellation()
    return try await operation()
  }
}
