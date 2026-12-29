import Foundation

/// 一次播放判断（详情页「继续播放」的一次读取、集列表行的一次重试）里读 MoviePilot 的结果：每个查询只读一次，成功、
/// 空列表、出错都留到这一次结束，详情页和各台集索引都从这里取，看到的必定是同一份（不会一处读到失败、另一处稍后读到
/// 恢复后的列表）。`forced`（按「播放」重试）时第一次读跳过会话缓存。下一次判断用新的一份，重新读。
/// 集列表按剧集组和季号区分，季列表按剧集组区分。调用方取消后不再发起新的读取；已发出的照常读完（会话缓存里共享）。
@MainActor
final class MoviePilotReads {
  private let scope: PlaybackScope
  private let context: EpisodePlaybackContext
  private let forced: Bool
  private let refreshingList: EpisodeListKey?
  private var lists: [EpisodeListKey: Task<Result<[TmdbEpisode], Error>, Never>] = [:]
  private var groups: Task<Result<[EpisodeGroup], Error>, Never>?
  private var catalogs: [String: Task<Result<[TmdbSeason], Error>, Never>] = [:]

  private var groupRead: CoalescingCache<String, [EpisodeGroup]>.Observation?
  private var catalogReads: [String: CoalescingCache<String, [TmdbSeason]>.Observation] = [:]
  private var listReads: [EpisodeListKey: CoalescingCache<String, [TmdbEpisode]>.Observation] = [:]
  private var emptyLists = Set<EpisodeListKey>()
  private var nativeCatalog: CoalescingCache<SessionScope.SeasonQuery, [TmdbSeason]>.Observation?
  private var history: [String: Task<Void, Never>] = [:]

  /// 线索只调整尚未派发的组和同档候选的次序。整轮最多发起一次，选集不等历史读完。
  func startHistory(for key: String, load: @escaping @MainActor () async -> Void) {
    guard history[key] == nil else { return }
    history[key] = Task { await load() }
  }

  func nativeEvidence(for season: Int) -> EpisodeGroupRecovery.Native? {
    let key = EpisodeListKey(episodeGroup: nil, season: season)
    guard let list = listReads[key] else { return nil }
    return .init(list: list, catalog: emptyLists.contains(key) ? nativeCatalog : nil)
  }

  func evidence(
    for season: Int, native: EpisodeGroupRecovery.Native?, manualGroup: String?
  ) -> EpisodeGroupRecovery.Evidence? {
    guard let groupRead, let native else { return nil }
    return .init(
      native: native, groups: groupRead,
      catalogs: catalogReads.filter { manualGroup == nil || $0.key == manualGroup },
      lists: listReads.filter {
        $0.key.season == season && $0.key.episodeGroup != nil
          && (manualGroup == nil || $0.key.episodeGroup == manualGroup)
      })
  }

  init(scope: PlaybackScope, context: EpisodePlaybackContext, forced: Bool, refreshingSeason: Int? = nil) {
    self.scope = scope
    self.context = context
    self.forced = forced
    refreshingList = refreshingSeason.map { EpisodeListKey(episodeGroup: context.episodeGroup, season: $0) }
  }

  nonisolated deinit {
    for task in history.values { task.cancel() }
  }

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

  /// 一份集列表（`key.episodeGroup` 为 nil 是默认顺序）。
  func seasonList(_ key: EpisodeListKey) async throws -> [TmdbEpisode] {
    try scope.check()
    let read: Task<Result<[TmdbEpisode], Error>, Never>
    if let existing = lists[key] {
      read = existing
    } else {
      let scope = scope, tmdbID = context.tmdbID, forced = forced
      let refreshing = key == refreshingList
      read = Task {
        do {
          return .success(try await scope.withAPI { api in
            // 播完只重读当前季。失败时仍让已知的原生文件使用缓存。
            let endpoint = try api.tmdbEpisodesEndpoint(tmdbID: tmdbID, season: key.season, episodeGroup: key.episodeGroup)
            let prior = refreshing ? api.sessionScope.tmdbEpisodesCache.cachedValue(for: endpoint) : nil
            do {
              let list = try await api.fetchTmdbEpisodes(
                tmdbID: tmdbID, season: key.season, episodeGroup: key.episodeGroup, forceRefresh: forced || refreshing)
              return list.isEmpty ? prior ?? list : list
            } catch {
              guard let prior, !(error is CancellationError) else { throw error }
              return prior
            }
          })
        } catch {
          return .failure(error)
        }
      }
      lists[key] = read
    }
    let result = await read.value
    try scope.check()
    let value = try result.get()
    if listReads[key] == nil, let api = scope.apiService, key.episodeGroup == nil || !value.isEmpty {
      let endpoint = try api.tmdbEpisodesEndpoint(tmdbID: context.tmdbID, season: key.season, episodeGroup: key.episodeGroup)
      if value.isEmpty { emptyLists.insert(key) }
      listReads[key] = api.sessionScope.tmdbEpisodesCache.observe(value, for: endpoint, allowUncached: value.isEmpty)
    }
    return value
  }

  /// 一套编号有哪几季：`episodeGroup` 为 nil 是 MoviePilot 给的全部季（默认顺序，含特别篇第 0 季）。
  func seasons(episodeGroup: String?) async throws -> [TmdbSeason] {
    let key = episodeGroup ?? ""
    try scope.check()
    let read: Task<Result<[TmdbSeason], Error>, Never>
    if let existing = catalogs[key] {
      read = existing
    } else {
      let scope = scope, context = context, forced = forced
      read = Task {
        do {
          return .success(try await scope.withAPI {
            try await Self.seasons(of: context, episodeGroup: episodeGroup, apiService: $0, forceRefresh: forced)
          })
        } catch {
          return .failure(error)
        }
      }
      catalogs[key] = read
    }
    let result = await read.value
    try scope.check()
    let value = try result.get()
    if let episodeGroup, !value.isEmpty, catalogReads[episodeGroup] == nil, let api = scope.apiService {
      catalogReads[episodeGroup] = api.sessionScope.groupSeasonsCache.observe(value, for: "/media/group/seasons/\(episodeGroup)")
    } else if episodeGroup == nil, nativeCatalog == nil, !value.isEmpty, let api = scope.apiService {
      let media = Self.series(context)
      if let identity = media.identity {
        let query = SessionScope.SeasonQuery(identity: identity, title: media.title, year: media.year, season: nil)
        nativeCatalog = api.sessionScope.mediaSeasonsCache.observe(value, for: query)
      }
    }
    return value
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
