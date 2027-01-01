import Foundation

/// 一次播放判断内共享 MoviePilot 的读取结果。追更越过旧集表或季表集数不符时，各自只定向核对一次。其余成功、
/// 空列表、出错都留到这一次结束，详情页和各台集索引都从这里取，看到的必定是同一份（不会一处读到失败、另一处稍后读到
/// 恢复后的列表）。`forced`（按「播放」重试）时第一次读跳过会话缓存。下一次判断用新的一份，重新读。
/// 集列表按剧集组和季号区分，季列表按剧集组区分。调用方取消后不再发起新的读取；已发出的照常读完（会话缓存里共享）。
@MainActor
final class MoviePilotReads {
  private let scope: PlaybackScope
  private let context: EpisodePlaybackContext
  private let forced: Bool
  private let refreshingList: EpisodeListKey?
  /// 每次播放判断里，同一张表共享读取、覆盖范围和缓存观测。网络已查过的空缺本轮不再重试。
  @MainActor private final class Table<Row: Sendable & Equatable> {
    typealias Observation = CoalescingCache<String, [Row]>.Observation
    private enum Source { case cached, loaded, refreshed }
    private var current: (task: Task<Result<[Row], Error>, Never>, source: Source)?
    private(set) var observation: Observation?
    private(set) var rows: [Row]?
    var canCheckCoverage: Bool { current?.source == .cached }
    nonisolated deinit {}

    func value(
      scope: PlaybackScope, force: Bool, cached: [Row]?, recheck: Bool = false,
      covers: ([Row]) -> Bool, fetch: @escaping @MainActor (Bool) async throws -> [Row],
      observe: ([Row]) -> Observation?
    ) async throws -> [Row] {
      func start(_ source: Source, fallback: [Row]?) {
        observation = nil
        rows = nil
        current = (Task {
          do {
            let rows = try await fetch(source == .refreshed)
            return .success(rows.isEmpty ? fallback ?? rows : rows)
          } catch {
            if let fallback, !(error is CancellationError) { return .success(fallback) }
            return .failure(error)
          }
        }, source)
      }
      if current == nil {
        start(force ? .refreshed : (cached == nil ? .loaded : .cached), fallback: force ? cached : nil)
      }
      while let read = current {
        let result = await read.task.value
        try scope.check()
        guard current?.task == read.task else { continue }
        let rows = try result.get()
        // 追更可补查未覆盖新文件的旧表。季表与集表不同步时，即使刚读过季表也允许复核一次。
        if read.source != .refreshed && (recheck || (read.source == .cached && !covers(rows))) {
          start(.refreshed, fallback: rows)
          continue
        }
        if observation == nil { observation = observe(rows) }
        self.rows = rows
        return rows
      }
      throw CancellationError()
    }
  }

  private var lists: [EpisodeListKey: Table<TmdbEpisode>] = [:]
  private var catalogs: [String: Table<TmdbSeason>] = [:]
  private var groups: Task<Result<[EpisodeGroup], Error>, Never>?
  private var groupRead: CoalescingCache<String, [EpisodeGroup]>.Observation?
  private var emptyLists = Set<EpisodeListKey>()
  private var nativeCatalog: CoalescingCache<SessionScope.SeasonQuery, [TmdbSeason]>.Observation?
  private var requestedHistory = Set<String>()

  /// 所有缺集、所有服务器共用一个补查时限。只借用已经读到的表，补查失败不影响随后的原生查询。
  private lazy var absoluteDeadline = ContinuousClock.now.advanced(by: PlaybackMetadataLookup.timeout)
  var absoluteTimeRemaining: Duration { ContinuousClock.now.duration(to: absoluteDeadline) }

  private lazy var supplement = MoviePilotReads(scope: scope, context: context, forced: forced)

  func absoluteLookup() -> MoviePilotReads {
    supplement.lists.merge(lists) { _, current in current }
    supplement.catalogs.merge(catalogs) { _, current in current }
    if let nativeCatalog { supplement.nativeCatalog = nativeCatalog }
    supplement.groupRead = groupRead
    return supplement
  }

  /// 同一轮可能跨服务器或连续跳过缺集，只有第一次需要发起编排线索查询。
  func claimHistory(for key: String) -> Bool {
    requestedHistory.insert(key).inserted
  }

  func nativeEvidence(for season: Int) -> EpisodeGroupRecovery.Native? {
    let key = EpisodeListKey(episodeGroup: nil, season: season)
    guard let list = lists[key]?.observation else { return nil }
    return .init(list: list, catalog: emptyLists.contains(key) ? nativeCatalog : nil)
  }

  func evidence(
    for season: Int, native: EpisodeGroupRecovery.Native?, manualGroup: String?,
    absoluteSeason: Int? = nil, catalog: [TmdbSeason] = []
  ) -> EpisodeGroupRecovery.Evidence? {
    guard let groupRead, let native else { return nil }
    var origin = native
    var observed = lists.compactMapValues(\.observation).filter {
      $0.key.episodeGroup != nil && $0.key.season == season
        && (manualGroup == nil || $0.key.episodeGroup == manualGroup)
    }
    if let absoluteSeason {
      let key = EpisodeListKey(episodeGroup: nil, season: absoluteSeason)
      guard let api = scope.apiService, let nativeCatalog, let target = lists[key]?.observation,
        !native.superseded, !native.fallback else { return nil }
      observed[key] = target
      // 偏移依赖前面每一季的集数。只核对手头已有的分集表，不为查一集重读整部剧。
      for row in catalog {
        guard let prior = row.subscriptionSeason, prior > 0, prior < absoluteSeason else { continue }
        let priorKey = EpisodeListKey(episodeGroup: nil, season: prior)
        guard let list = lists[priorKey]?.rows ?? api.cachedTmdbEpisodes(tmdbID: context.tmdbID, season: prior) else {
          if prior == season { return nil }
          continue
        }
        guard EpisodeGroupRecovery.AbsoluteSeason(list, season: prior, count: row.episode_count) != nil,
          let path = try? api.tmdbEpisodesEndpoint(tmdbID: context.tmdbID, season: prior, episodeGroup: nil) else { return nil }
        observed[priorKey] = lists[priorKey]?.observation ?? api.sessionScope.tmdbEpisodesCache.observe(list, for: path)
      }
      origin = .init(list: native.list, catalog: nativeCatalog)
    }
    return .init(
      native: origin, groups: groupRead,
      catalogs: catalogs.compactMapValues(\.observation).filter { manualGroup == nil || $0.key == manualGroup },
      lists: observed)
  }

  init(scope: PlaybackScope, context: EpisodePlaybackContext, forced: Bool, refreshingSeason: Int? = nil) {
    self.scope = scope
    self.context = context
    self.forced = forced
    refreshingList = refreshingSeason.map { EpisodeListKey(episodeGroup: context.episodeGroup, season: $0) }
  }

  nonisolated deinit {}

  /// 上一集、下一集一次可能跨过多个缺集。和季表一样，失败也只读一次。
  func episodeGroups() async throws -> [EpisodeGroup] {
    try scope.check()
    let read: Task<Result<[EpisodeGroup], Error>, Never>
    if let groups {
      read = groups
    } else {
      let scope = scope, tmdbID = context.tmdbID, forced = forced
      read = Task {
        do {
          return .success(try await scope.withAPI {
            try await $0.fetchEpisodeGroups(tmdbId: tmdbID, forceRefresh: forced)
          })
        } catch { return .failure(error) }
      }
      groups = read
    }
    let result = await read.value
    try scope.check()
    let value = try result.get()
    if groupRead == nil, let api = scope.apiService {
      groupRead = api.sessionScope.episodeGroupsCache.observe(value, for: "/media/groups/\(context.tmdbID)")
    }
    return value
  }

  func seasonList(_ key: EpisodeListKey, covering numbers: Set<Int> = []) async throws -> [TmdbEpisode] {
    try scope.check()
    guard let api = scope.apiService else { throw CancellationError() }
    let scope = scope, tmdbID = context.tmdbID
    let endpoint = try api.tmdbEpisodesEndpoint(tmdbID: tmdbID, season: key.season, episodeGroup: key.episodeGroup)
    let cache = api.sessionScope.tmdbEpisodesCache
    let refresh = key == refreshingList
    let cached = refreshingList != nil && (refresh || key.episodeGroup != nil) ? cache.cachedValue(for: endpoint) : nil
    let table = lists[key] ?? Table<TmdbEpisode>()
    lists[key] = table
    return try await table.value(
      scope: scope, force: forced || refresh, cached: cached,
      covers: { numbers.isEmpty || numbers.isSubset(of: $0.compactMap(\.episodeNumber)) },
      fetch: { force in
        try await scope.withAPI {
          try await $0.fetchTmdbEpisodes(
            tmdbID: tmdbID, season: key.season, episodeGroup: key.episodeGroup, forceRefresh: force)
        }
      },
      observe: { value in
        guard key.episodeGroup == nil || !value.isEmpty else { return nil }
        if value.isEmpty { emptyLists.insert(key) }
        return cache.observe(value, for: endpoint, allowUncached: value.isEmpty)
      })
  }

  /// 只允许追更时补查本轮复用的旧目录。新读到的目录和已经强刷过的目录均不重复请求。
  func canRefreshCatalog(_ group: String) -> Bool {
    catalogs[group]?.canCheckCoverage == true
  }

  /// 默认目录按媒体身份读取。剧集组目录在追更时还要覆盖本轮尚未找到的季集位置。
  func seasons(
    episodeGroup: String?, covering seasons: Set<Int> = [], rechecking: Bool = false
  ) async throws -> [TmdbSeason] {
    try scope.check()
    guard let api = scope.apiService else { throw CancellationError() }
    let key = episodeGroup ?? ""
    let scope = scope, context = context
    let cache = api.sessionScope.groupSeasonsCache
    let endpoint = "/media/group/seasons/\(key)"
    let cached = refreshingList != nil && episodeGroup != nil ? cache.cachedValue(for: endpoint) : nil
    let table = catalogs[key] ?? Table<TmdbSeason>()
    catalogs[key] = table
    return try await table.value(
      scope: scope, force: forced, cached: cached, recheck: rechecking,
      covers: { seasons.isEmpty || seasons.isSubset(of: $0.compactMap(\.season_number)) },
      fetch: { refresh in
        try await scope.withAPI {
          try await Self.seasons(of: context, episodeGroup: episodeGroup, apiService: $0, forceRefresh: refresh)
        }
      },
      observe: { value in
        guard !value.isEmpty else { return nil }
        if episodeGroup != nil { return cache.observe(value, for: endpoint) }
        let media = Self.series(context)
        if nativeCatalog == nil, let identity = media.identity {
          let query = SessionScope.SeasonQuery(identity: identity, title: media.title, year: media.year, season: nil)
          nativeCatalog = api.sessionScope.mediaSeasonsCache.observe(value, for: query.cacheKey)
        }
        return nil
      })
  }

  /// 按 TMDB 身份读季列表（MoviePilot 直接给 TMDB 的季列表，不按剧名识别）；`episodeGroup` 不为 nil 时读剧集组的季。
  static func seasons(
    of context: EpisodePlaybackContext, episodeGroup: String?, apiService: APIService, forceRefresh: Bool = false
  ) async throws -> [TmdbSeason] {
    if let episodeGroup { return try await apiService.getGroupSeasons(groupId: episodeGroup, forceRefresh: forceRefresh) }
    return try await apiService.getMediaSeasons(media: series(context), allSeasons: true, forceRefresh: forceRefresh)
  }

  private static func series(_ context: EpisodePlaybackContext) -> MediaInfo {
    MediaInfo(tmdb_id: context.tmdbID, source: "themoviedb", media_id: String(context.tmdbID),
      title: context.seriesName, type: "电视剧")
  }
}
