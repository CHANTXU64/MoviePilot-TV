import Foundation

/// 一次播放判断（详情页「继续播放」的一次读取、集列表行的一次重试）里读 MoviePilot 的结果：每个查询只读一次，成功、
/// 空列表、出错都留到这一次结束，详情页和各台集索引都从这里取，看到的必定是同一份（不会一处读到失败、另一处稍后读到
/// 恢复后的列表）。`forced`（按「播放」重试）时第一次读跳过会话缓存。下一次判断用新的一份，重新读。
/// 集列表按剧集组和季号区分，季列表按剧集组区分。调用方取消后不再发起新的读取；已发出的照常读完（会话缓存里共享）。
@MainActor
final class MoviePilotReads {
  private let apiService: APIService
  private let context: EpisodePlaybackContext
  private let forced: Bool
  private var lists: [EpisodeListKey: Task<Result<[TmdbEpisode], Error>, Never>] = [:]
  private var catalogs: [String: Task<Result<[TmdbSeason], Error>, Never>] = [:]

  init(apiService: APIService, context: EpisodePlaybackContext, forced: Bool) {
    self.apiService = apiService
    self.context = context
    self.forced = forced
  }

  nonisolated deinit {}

  /// 一份集列表（`key.episodeGroup` 为 nil 是默认顺序）。
  func seasonList(_ key: EpisodeListKey) async throws -> [TmdbEpisode] {
    let read: Task<Result<[TmdbEpisode], Error>, Never>
    if let existing = lists[key] {
      read = existing
    } else {
      // 调用方已取消（离开了页面）：不再发起新的读取。
      try Task.checkCancellation()
      let apiService = apiService, tmdbID = context.tmdbID, forced = forced
      read = Task {
        do {
          return .success(
            try await apiService.fetchTmdbEpisodes(
              tmdbID: tmdbID, season: key.season, episodeGroup: key.episodeGroup, forceRefresh: forced))
        } catch {
          return .failure(error)
        }
      }
      lists[key] = read
    }
    let result = await read.value
    try Task.checkCancellation()
    return try result.get()
  }

  /// 一套编号有哪几季：`episodeGroup` 为 nil 是 MoviePilot 给的全部季（默认顺序，含特别篇第 0 季）。
  func seasons(episodeGroup: String?) async throws -> [TmdbSeason] {
    let key = episodeGroup ?? ""
    let read: Task<Result<[TmdbSeason], Error>, Never>
    if let existing = catalogs[key] {
      read = existing
    } else {
      try Task.checkCancellation()
      let apiService = apiService, context = context, forced = forced
      read = Task {
        do {
          return .success(
            try await Self.seasons(of: context, episodeGroup: episodeGroup, apiService: apiService, forceRefresh: forced))
        } catch {
          return .failure(error)
        }
      }
      catalogs[key] = read
    }
    let result = await read.value
    try Task.checkCancellation()
    return try result.get()
  }

  /// 按 TMDB 身份读季列表（MoviePilot 直接给 TMDB 的季列表，不按剧名识别）；`episodeGroup` 不为 nil 时读剧集组的季。
  static func seasons(
    of context: EpisodePlaybackContext, episodeGroup: String?, apiService: APIService, forceRefresh: Bool = false
  ) async throws -> [TmdbSeason] {
    if let episodeGroup { return try await apiService.getGroupSeasons(groupId: episodeGroup, forceRefresh: forceRefresh) }
    let media = MediaInfo(
      tmdb_id: context.tmdbID, source: "themoviedb", media_id: String(context.tmdbID), title: context.seriesName,
      type: "电视剧")
    return try await apiService.getMediaSeasons(media: media, allSeasons: true, forceRefresh: forceRefresh)
  }
}
