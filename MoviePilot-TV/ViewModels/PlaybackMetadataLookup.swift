import Foundation

/// 播放界面的条目信息以 MoviePilot 的为准（见 `PlaybackMetadata`），这里负责从 MoviePilot 取：
/// 详情页集列表起播的那一集直接用集列表；其他入口（详情页的「播放」、首页最近入库）按服务器条目的外部编号查 MoviePilot 详情。
/// 用户手动下载、MoviePilot 认不出的资源查不到，返回 nil，界面用媒体服务器适配器给的信息。
@MainActor
enum PlaybackMetadataLookup {
  /// 查询最多等这么久。MoviePilot 慢或连不上时不拖慢起播，界面先用媒体服务器的信息。
  nonisolated static let timeout: Duration = .seconds(3)

  /// 详情页集列表里的一集：集名、简介、播出日期、评分和剧照来自集列表，剧名和海报来自详情页。
  static func metadata(for queued: QueuedEpisode) -> PlaybackMetadata {
    var metadata = queued.episode.playbackMetadata(
      seriesName: queued.context.seriesName,
      stillURL: APIService.shared.getSeasonPosterURL(posterPath: queued.episode.stillPath, mediaPosterPath: nil))
    metadata.posterURL = APIService.shared.getPosterImageUrl(posterPath: queued.context.seriesPosterPath)
    return metadata
  }

  /// 文件入口在查展示信息时已经读到了所属作品，选轨复用同一次读取。
  struct Resolution: Sendable {
    let metadata: PlaybackMetadata?
    let workTMDBID: Int?
  }

  /// 按服务器条目查 MoviePilot。电影查详情；单集查所属剧的详情和这一季的集列表，再找到这一集（见 `episode(matching:in:)`）。
  /// `media` 是详情页已有的 MoviePilot 详情（从详情页起播时），类型对得上就直接用，不再查。
  /// 展示信息可以超时。已经认出的所属剧编号仍用于选轨，只有当前播放作用域可以取回结果。
  static func metadata(
    for item: ServerMediaItem, media: MediaInfo?, on connection: any MediaServerConnection, scope: PlaybackScope
  ) async -> Resolution? {
    var seriesID: Int?
    let result = await withinTimeout { () -> Resolution? in
      guard scope.canContinue else { return nil }
      switch item.kind {
      case .movie:
        return await movieMetadata(for: item, media: media, scope: scope)
      case .episode:
        guard let detail = await seriesDetail(
          for: item, media: media, on: connection, scope: scope, foundTMDBID: { seriesID = $0 })
        else { return nil }
        if seriesID == nil { seriesID = MediaIdentifier.validNumericIdentifier(detail.tmdb_id) }
        let metadata = await episodeMetadata(for: item, detail: detail, scope: scope)
        return Resolution(metadata: metadata, workTMDBID: seriesID)
      case .series, .other:
        return nil
      }
    }
    guard scope.canContinue else { return nil }
    return result ?? seriesID.map { Resolution(metadata: nil, workTMDBID: $0) }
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
    let metadata = PlaybackMetadata(
      title: detail.title, overview: detail.overview, premiereDate: detail.release_date,
      communityRating: detail.vote_average, posterURL: api.getPosterImageUrl(posterPath: detail.poster_path),
      thumbnailURL: api.getBackdropImageUrl(backdropPath: detail.backdrop_path))
    return Resolution(metadata: metadata, workTMDBID: MediaIdentifier.validNumericIdentifier(detail.tmdb_id))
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
      guard let seriesID = item.seriesID,
        let found = try? await connection.item(id: seriesID, timeout: MediaServerHTTP.quickTimeout)
      else { return nil }
      guard scope.canContinue, found.id == seriesID, found.kind == .series else { return nil }
      series = found
      if let id = MediaIdentifier.validNumericIdentifier(found.externalIDs["tmdb"].flatMap(Int.init)) {
        foundTMDBID(id)
      }
    }
    return await detail(of: series, type: "电视剧", known: media, scope: scope)
  }

  /// 这一集的季号、这一季的 TMDB 集列表（默认顺序），以及这一集在列表里的位置。
  /// 身份规则见 `episode(matching:in:)`；季号缺失、列表读不到或对应不上时 nil。
  static func episodeInSeason(
    for item: ServerMediaItem, detail: MediaInfo, scope: PlaybackScope
  ) async -> (season: Int, list: [TmdbEpisode], index: Int)? {
    guard let tmdbID = MediaIdentifier.validNumericIdentifier(detail.tmdb_id), let season = item.seasonNumber,
      let list = try? await scope.withAPI({ try await $0.fetchTmdbEpisodes(tmdbID: tmdbID, season: season, episodeGroup: nil) }),
      let index = episodeIndex(matching: item, in: list)
    else { return nil }
    return (season, list, index)
  }

  private static func episodeMetadata(
    for item: ServerMediaItem, detail: MediaInfo, scope: PlaybackScope
  ) async -> PlaybackMetadata? {
    guard let api = scope.apiService else { return nil }
    var metadata = PlaybackMetadata(
      seriesName: detail.title, posterURL: api.getPosterImageUrl(posterPath: detail.poster_path))
    let found = await episodeInSeason(for: item, detail: detail, scope: scope)
    guard scope.canContinue else { return nil }
    guard let found else { return metadata }
    let episode = found.list[found.index]
    let still = api.getSeasonPosterURL(posterPath: episode.stillPath, mediaPosterPath: nil)
    metadata = MoviePilotEpisode(episode, season: found.season, index: 0)
      .playbackMetadata(seriesName: metadata.seriesName, stillURL: still)
      .filling(metadata)
    return metadata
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
    guard let item, let query = lookupMedia(externalIDs: item.externalIDs, type: type),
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
