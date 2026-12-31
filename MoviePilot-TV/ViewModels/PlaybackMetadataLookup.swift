import Foundation

/// 播放界面的条目信息以 MoviePilot 的为准（见 `PlaybackMetadata`），这里负责从 MoviePilot 取：
/// 详情页集列表起播的那一集直接用集列表；其他入口（详情页的「播放」、首页最近入库）按服务器条目的外部编号查 MoviePilot 详情。
/// 用户手动下载、MoviePilot 认不出的资源查不到，返回 nil，界面用媒体服务器适配器给的信息。
@MainActor
enum PlaybackMetadataLookup {
  /// 查询最多等这么久。MoviePilot 慢或连不上时不拖慢起播，界面先用媒体服务器的信息。
  nonisolated static let timeout: Duration = .seconds(3)

  /// 详情页集列表里的一集：集名、简介、播出日期、评分和剧照来自集列表，剧名、海报和原始语言来自详情页。
  static func metadata(for queued: QueuedEpisode, api: APIService) -> PlaybackMetadata {
    metadata(
      for: queued.episode, seriesName: queued.context.seriesName, poster: queued.context.seriesPosterPath,
      originalLanguage: queued.context.originalLanguage(for: queued.intent.candidate), api: api)
  }

  static func metadata(
    for episode: MoviePilotEpisode, seriesName: String?, poster: String?, originalLanguage: String?, api: APIService
  ) -> PlaybackMetadata {
    var metadata = episode.playbackMetadata(
      seriesName: seriesName, stillURL: api.getSeasonPosterURL(posterPath: episode.stillPath, mediaPosterPath: nil))
    metadata.posterURL = api.getPosterImageUrl(posterPath: poster)
    metadata.originalLanguage = trimmedNonEmpty([originalLanguage])
    return metadata
  }

  /// 文件入口在查展示信息时已经读到了所属作品，选轨复用同一次读取。
  struct Resolution: Sendable {
    let metadata: PlaybackMetadata?
    let workTMDBID: Int?
    var episode: QueuedEpisode?
  }

  /// 按服务器条目查 MoviePilot。电影查详情；单集查所属剧的详情和这一季的集列表，再找到这一集（见 `episode(matching:in:)`）。
  /// `media` 是详情页已有的 MoviePilot 详情（从详情页起播时），类型对得上就直接用，不再查。
  /// 展示信息可以超时。已经认出的所属剧编号仍用于选轨，只有当前播放作用域可以取回结果。
  static func metadata(
    for item: ServerMediaItem, media: MediaInfo?, on connection: any MediaServerConnection, scope: PlaybackScope,
    deadline: ContinuousClock.Instant? = nil, includingQueue: Bool = false
  ) async -> Resolution? {
    guard scope.canContinue, let api = scope.apiService else { return nil }
    // 截止时间只限制额外查询。即使等待目录或写回已耗尽时间，也保留详情页已有的信息。
    if item.kind == .movie, let media, media.type == "电影" {
      return movieResolution(detail: media, api: api)
    }
    let series: Resolution?
    if item.kind == .episode, let media, media.type == "电视剧" {
      let id = MediaIdentifier.validNumericIdentifier(media.tmdb_id)
      let list = id.flatMap { id in item.seasonNumber.flatMap { api.cachedTmdbEpisodes(tmdbID: id, season: $0) } }
      let lookup = EpisodeLookup(detail: media, item: item, list: list)
      series = Resolution(metadata: lookup.metadata(api: api), workTMDBID: id)
      if list != nil, !includingQueue { return series }
    } else {
      series = nil
    }
    let remaining = deadline.map { ContinuousClock.now.duration(to: $0) } ?? timeout
    guard remaining > .zero else { return series }
    var seriesID: Int?
    let result = await withinTimeout(remaining) { () -> Resolution? in
      guard scope.canContinue else { return nil }
      switch item.kind {
      case .movie:
        return await movieMetadata(for: item, media: media, scope: scope)
      case .episode:
        guard let lookup = await episodeLookup(
          for: item, media: media, on: connection, scope: scope, foundTMDBID: { seriesID = seriesID ?? $0 }),
          let api = scope.apiService
        else { return nil }
        if includingQueue, let context = lookup.context(for: item, server: connection.serverName) {
          return context.resolution(api: api)
        }
        return Resolution(metadata: lookup.metadata(api: api), workTMDBID: seriesID)
      case .series, .video, .other:
        return nil
      }
    }
    guard scope.canContinue else { return nil }
    return result ?? series ?? seriesID.map { Resolution(metadata: nil, workTMDBID: $0) }
  }

  /// 电影条目的显示信息与作品 TMDB 编号；起播预热用，不再套 `timeout`，等多久由起播那侧决定。
  static func movieResolution(for item: ServerMediaItem, scope: PlaybackScope) async -> Resolution? {
    await movieMetadata(for: item, media: nil, scope: scope)
  }

  /// 单集对应到 MoviePilot 集列表（TMDB 默认顺序）里的哪一集，身份规则与 `EpisodeMatching` 相同：服务器条目有 TMDB 单集编号时
  /// 只认编号，这一季的列表里没有它（比如服务器按剧集组分季）就不认，不再按集号凑；没有编号时才按集号，
  /// 两边都有播出日期又对不上（服务器按别的顺序编号）时也不认，免得显示别的集的简介。
  nonisolated static func episode(matching item: ServerMediaItem, in list: [TmdbEpisode]) -> TmdbEpisode? {
    episodeIndex(matching: item, in: list).map { list[$0] }
  }

  /// 同 `episode(matching:in:)`，给出它在列表里的位置。列表里的集可能没有 TMDB 编号，
  /// 要在列表里再找到这一集时用位置，不能按编号再找一遍（几集都没有编号时会找到排在前面的另一集）。
  nonisolated static func episodeIndex(matching item: ServerMediaItem, in list: [TmdbEpisode]) -> Int? {
    if let id = item.tmdbEpisodeID { return list.firstIndex { $0.id == id } }
    guard let number = item.episodeNumber, let index = list.firstIndex(where: { $0.episodeNumber == number }) else {
      return nil
    }
    if case .differs = AirDateCheck.compare(server: item.premiereDate, moviePilot: list[index].airDate) { return nil }
    return index
  }

  /// 按外部编号查 MoviePilot 详情时用的身份：TMDB 优先，其次豆瓣。服务器条目没有这两种编号时为 nil。
  nonisolated static func lookupMedia(externalIDs: [String: String], type: String) -> MediaInfo? {
    if let tmdb = externalIDs["tmdb"].flatMap(Int.init), let tmdbID = MediaIdentifier.validNumericIdentifier(tmdb) {
      return MediaInfo(tmdb_id: tmdbID, source: "themoviedb", type: type)
    }
    if let douban = trimmedNonEmpty([externalIDs["douban"]]) {
      return MediaInfo(douban_id: douban, source: "douban", type: type)
    }
    return nil
  }

  // MARK: - 电影、单集

  private static func movieMetadata(for item: ServerMediaItem, media: MediaInfo?, scope: PlaybackScope) async
    -> Resolution?
  {
    guard let detail = await detail(of: item, type: "电影", known: media, scope: scope),
      let api = scope.apiService else { return nil }
    return movieResolution(detail: detail, api: api)
  }

  private static func movieResolution(detail: MediaInfo, api: APIService) -> Resolution {
    let metadata = PlaybackMetadata(
      title: detail.title, overview: detail.overview, premiereDate: detail.release_date,
      communityRating: detail.vote_average, posterURL: api.getPosterImageUrl(posterPath: detail.poster_path),
      thumbnailURL: api.getBackdropImageUrl(backdropPath: detail.backdrop_path),
      originalLanguage: detail.original_language)
    return Resolution(metadata: metadata, workTMDBID: MediaIdentifier.validNumericIdentifier(detail.tmdb_id))
  }

  /// 单集自身的外部编号属于这一集。详情、识别和预热都要从所属整剧读取作品编号。
  static func seriesItem(
    for item: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope
  ) async -> ServerMediaItem? {
    guard scope.canContinue, let seriesID = item.seriesID,
      let series = try? await connection.item(id: seriesID, timeout: MediaServerHTTP.quickTimeout),
      scope.canContinue, series.id == seriesID, series.kind == .series else { return nil }
    return series
  }

  /// 单集所属整剧的 MoviePilot 详情：按 `SeriesId` 取服务器上的整剧条目，再按它的外部编号查详情。
  /// `media` 是详情页已有的详情，类型对得上就直接用。认不出整剧时 nil。
  /// 播放界面信息和「继续观看」的队列上下文共用这一跳。
  static func seriesDetail(
    for item: ServerMediaItem, media: MediaInfo?, on connection: any MediaServerConnection, scope: PlaybackScope,
    foundTMDBID: (Int) -> Void = { _ in }
  ) async -> MediaInfo? {
    guard scope.canContinue else { return nil }
    let series: ServerMediaItem?
    if media?.type == "电视剧" {
      series = nil
    } else {
      guard let found = await seriesItem(for: item, on: connection, scope: scope) else { return nil }
      series = found
      if let id = MediaIdentifier.validNumericIdentifier(found.externalIDs["tmdb"].flatMap(Int.init)) {
        foundTMDBID(id)
      }
    }
    return await detail(of: series, type: "电视剧", known: media, scope: scope)
  }

  /// 单集的剧集上下文：选集面板和播完接下一集用它。
  struct EpisodeContext: Sendable {
    let queued: QueuedEpisode
    let detail: MediaInfo
    let fileAtLookup: ServerMediaItem

    @MainActor func resolution(api: APIService) -> Resolution {
      Resolution(
        metadata: PlaybackMetadataLookup.metadata(for: queued, api: api), workTMDBID: detail.tmdb_id,
        episode: queued)
    }

    func matches(_ item: ServerMediaItem, file: ServerFileRef) -> Bool {
      guard queued.preferredFile == file, let seriesID = trimmedNonEmpty([item.seriesID]),
        queued.context.libraryItem == MediaServerItemRef(itemID: seriesID, server: file.server)
      else { return false }
      let episode = queued.episode
      if item.episodeNumberEnd != nil || fileAtLookup.episodeNumberEnd != nil {
        guard item.episodeNumberEnd == fileAtLookup.episodeNumberEnd,
          item.episodeNumber == fileAtLookup.episodeNumber, item.seasonNumber == fileAtLookup.seasonNumber,
          item.tmdbEpisodeID == fileAtLookup.tmdbEpisodeID, item.path == fileAtLookup.path else { return false }
      }
      if let freshID = item.tmdbEpisodeID { return freshID == episode.tmdbEpisodeID }
      // 没有单集编号时，与冷读一样按当前季集和播出日期判断。
      guard item.seasonNumber == episode.seasonNumber, let number = item.episodeNumber,
        number == episode.episodeNumber else { return false }
      if case .differs = AirDateCheck.compare(server: item.premiereDate, moviePilot: episode.airDate) { return false }
      return true
    }
  }

  /// 整剧和季集列表只查一次。没有匹配的单集时仍可沿用剧名、海报和选轨身份。
  struct EpisodeLookup: Sendable {
    let detail: MediaInfo
    let found: (season: Int, list: [TmdbEpisode], index: Int)?

    init(detail: MediaInfo, item: ServerMediaItem, list: [TmdbEpisode]? = nil) {
      self.detail = detail
      if let list, let season = item.seasonNumber, let index = PlaybackMetadataLookup.episodeIndex(matching: item, in: list) {
        found = (season, list, index)
      } else {
        found = nil
      }
    }

    @MainActor func context(for item: ServerMediaItem, server: String) -> EpisodeContext? {
      guard let found, let seriesID = trimmedNonEmpty([item.seriesID]) else { return nil }
      // 跨季的上一集/下一集按详情页那份季目录走；详情没给当前季时至少带上它。
      var seasons = MediaDetailEpisodeSeasons.selectable(detail.season_info ?? [])
        .compactMap(\.season_number)
      if !seasons.contains(found.season) { seasons.append(found.season) }
      guard
        let context = EpisodePlaybackContext(
          media: detail, episodeGroup: nil, seasons: seasons,
          libraryItem: MediaServerItemRef(itemID: seriesID, server: server))
      else { return nil }
      // 按位置取，不按 TMDB 编号再找：几集都没有编号时会取到排在前面的另一集，播完就从那一集往下接。
      let episodes = MoviePilotEpisode.list(found.list, season: found.season)
      var queued = QueuedEpisode(context: context, episode: episodes[found.index], seasonEpisodes: episodes)
      // 起播的就是这份文件（续播点在它上面）；起播时按它核对是不是同一条，再挂上下文。
      queued.preferredFile = ServerFileRef(server: server, itemID: item.id)
      if item.episodeNumberEnd != nil {
        let key = EpisodeListKey(episodeGroup: nil, season: found.season)
        let index = ServerEpisodeIndex(serverName: server, hasSeries: true, episodes: [item], lists: [key: found.list])
        queued.coverage = index.coverage(of: item)
      }
      return EpisodeContext(queued: queued, detail: detail, fileAtLookup: item)
    }

    @MainActor func metadata(api: APIService) -> PlaybackMetadata {
      guard let found else {
        return PlaybackMetadata(
          seriesName: detail.title, posterURL: api.getPosterImageUrl(posterPath: detail.poster_path),
          originalLanguage: detail.original_language)
      }
      let episode = MoviePilotEpisode(found.list[found.index], season: found.season, index: found.index)
      return PlaybackMetadataLookup.metadata(
        for: episode, seriesName: detail.title, poster: detail.poster_path,
        originalLanguage: detail.original_language, api: api)
    }
  }

  static func episodeLookup(
    for item: ServerMediaItem, media: MediaInfo?, on connection: any MediaServerConnection, scope: PlaybackScope,
    foundTMDBID: (Int) -> Void = { _ in }
  ) async -> EpisodeLookup? {
    guard let detail = await seriesDetail(
      for: item, media: media, on: connection, scope: scope, foundTMDBID: foundTMDBID)
    else { return nil }
    guard let tmdbID = MediaIdentifier.validNumericIdentifier(detail.tmdb_id) else {
      return EpisodeLookup(detail: detail, item: item)
    }
    foundTMDBID(tmdbID)
    guard let season = item.seasonNumber, scope.apiService?.accessPolicy.canReadEpisodeSchedule == true
    else { return EpisodeLookup(detail: detail, item: item) }
    let list = try? await scope.withAPI { try await $0.fetchTmdbEpisodes(tmdbID: tmdbID, season: season, episodeGroup: nil) }
    return EpisodeLookup(detail: detail, item: item, list: list)
  }

  /// 服务器条目自己（电影、整剧）的 MoviePilot 详情：按条目的外部编号查（TMDB 优先，其次豆瓣）。认不出时 nil。
  static func mediaDetail(of item: ServerMediaItem, type: String, scope: PlaybackScope) async -> MediaInfo? {
    await detail(of: item, type: type, known: nil, scope: scope)
  }

  /// MoviePilot 详情：详情页给的类型对得上就用它；否则按服务器条目的外部编号查。查到的详情没有标题时当作认不出。
  private static func detail(
    of item: ServerMediaItem?, type: String, known: MediaInfo?, scope: PlaybackScope
  ) async -> MediaInfo? {
    guard scope.canContinue else { return nil }
    if let known, known.type == type { return known }
    guard scope.apiService?.accessPolicy.canReadMediaMetadata == true,
      let item, let query = lookupMedia(externalIDs: item.externalIDs, type: type),
      let detail = try? await scope.withAPI({ try await $0.fetchMediaDetail(media: query) }), trimmedNonEmpty([detail.title]) != nil
    else { return nil }
    return detail
  }

  /// 在 `limit` 内等 `work` 的结果，超时返回 nil 并取消它。调用方被取消时（比如读播放信息先失败了）也立即返回 nil。
  /// 两种情况都不等被取消的查询真正停下（任务组会等），免得某个请求不及时响应取消时拖住起播或失败提示。
  /// 等待的写法与 `PlaybackReporter`、`CoalescingCache` 相同：状态只在主线程上改，取消回调切回主线程收尾，
  /// 开始等待时已经取消就直接返回。测试也直接调用。
  static func withinTimeout<T: Sendable>(
    _ limit: Duration = timeout, _ work: @escaping @MainActor @Sendable () async -> T?
  ) async -> T? {
    let first = FirstResult<T>()
    let query = Task { @MainActor in await work() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else {
          query.cancel()
          continuation.resume(returning: nil)
          return
        }
        first.continuation = continuation
        first.timer = Task { @MainActor in
          guard (try? await Task.sleep(for: limit)) != nil else { return }
          query.cancel()
          first.finish(nil)
        }
        Task { @MainActor in first.finish(await query.value) }
      }
    } onCancel: {
      query.cancel()
      Task { @MainActor in first.finish(nil) }
    }
  }

  /// 只认先到的一个结果，交出后停掉计时。
  @MainActor
  private final class FirstResult<T: Sendable> {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var continuation: CheckedContinuation<T?, Never>?
    var timer: Task<Void, Never>?

    func finish(_ value: T?) {
      timer?.cancel()
      timer = nil
      continuation?.resume(returning: value)
      continuation = nil
    }
  }
}
