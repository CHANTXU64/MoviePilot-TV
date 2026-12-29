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
  private typealias ListRead = Task<Result<[TmdbEpisode], Error>, Never>
  private var lists: [EpisodeListKey: (task: ListRead, fromCache: Bool)] = [:]
  private var groups: Task<Result<[EpisodeGroup], Error>, Never>?
  private typealias CatalogRead = Task<Result<[TmdbSeason], Error>, Never>
  private var catalogs: [String: (task: CatalogRead, refreshed: Bool)] = [:]

  private var groupRead: CoalescingCache<String, [EpisodeGroup]>.Observation?
  private var catalogReads: [String: CoalescingCache<String, [TmdbSeason]>.Observation] = [:]
  private var listReads: [EpisodeListKey: CoalescingCache<String, [TmdbEpisode]>.Observation] = [:]
  private var emptyLists = Set<EpisodeListKey>()
  private var nativeCatalog: CoalescingCache<SessionScope.SeasonQuery, [TmdbSeason]>.Observation?
  private var requestedHistory = Set<String>()

  /// 同一轮可能跨服务器或连续跳过缺集，只有第一次需要发起编排线索查询。
  func claimHistory(for key: String) -> Bool {
    requestedHistory.insert(key).inserted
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

  /// 本轮先按整理记录读到的缓存，后来也可能需要覆盖新入库的文件。仅缓存命中允许升级为网络读取。
  func seasonList(_ key: EpisodeListKey, through lastNumber: Int? = nil) async throws -> [TmdbEpisode] {
    try scope.check()
    guard let api = scope.apiService else { throw CancellationError() }
    let endpoint = try api.tmdbEpisodesEndpoint(tmdbID: context.tmdbID, season: key.season, episodeGroup: key.episodeGroup)
    let cache = api.sessionScope.tmdbEpisodesCache
    if lists[key] == nil {
      let refresh = key == refreshingList
      let prior = refreshingList != nil && (refresh || key.episodeGroup != nil) ? cache.cachedValue(for: endpoint) : nil
      let read = readList(key, refresh: forced || refresh, fallback: refresh ? prior : nil)
      lists[key] = (read, !forced && !refresh && prior != nil)
    }
    while let read = lists[key] {
      let result = await read.task.value
      try scope.check()
      // 同轮并行的调用者可能已按更新的集号升级读取，所有等待者共用该次核对。
      guard lists[key]?.task == read.task else { continue }
      let value = try result.get()
      if read.fromCache, let lastNumber, !value.contains(where: { ($0.episodeNumber ?? 0) >= lastNumber }) {
        lists[key] = (readList(key, refresh: true, fallback: value), false)
        listReads[key] = nil
        continue
      }
      if listReads[key] == nil, key.episodeGroup == nil || !value.isEmpty {
        if value.isEmpty { emptyLists.insert(key) }
        listReads[key] = cache.observe(value, for: endpoint, allowUncached: value.isEmpty)
      }
      return value
    }
    throw CancellationError()
  }

  private func readList(_ key: EpisodeListKey, refresh: Bool, fallback: [TmdbEpisode]?) -> ListRead {
    let scope = scope, tmdbID = context.tmdbID
    return Task {
      do {
        let list = try await scope.withAPI { api in
          try await api.fetchTmdbEpisodes(
            tmdbID: tmdbID, season: key.season, episodeGroup: key.episodeGroup, forceRefresh: refresh)
        }
        return .success(list.isEmpty ? fallback ?? list : list)
      } catch {
        if let fallback, !(error is CancellationError) { return .success(fallback) }
        return .failure(error)
      }
    }
  }

  /// 一套编号有哪几季：`episodeGroup` 为 nil 是 MoviePilot 给的全部季（默认顺序，含特别篇第 0 季）。
  func seasons(episodeGroup: String?, rechecking previous: [TmdbSeason]? = nil) async throws -> [TmdbSeason] {
    let key = episodeGroup ?? ""
    try scope.check()
    let read: CatalogRead
    if let existing = catalogs[key], previous == nil || existing.refreshed {
      read = existing.task
    } else {
      let scope = scope, context = context, refresh = forced || previous != nil
      read = Task {
        do {
          let catalog = try await scope.withAPI {
            try await Self.seasons(of: context, episodeGroup: episodeGroup, apiService: $0, forceRefresh: refresh)
          }
          return .success(catalog.isEmpty ? previous ?? catalog : catalog)
        } catch {
          // 补查失败时保留原先可手选的文件，失败的强刷不能恢复自动播放资格。
          if let previous, !(error is CancellationError) { return .success(previous) }
          return .failure(error)
        }
      }
      catalogs[key] = (read, refresh)
      catalogReads[key] = nil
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
