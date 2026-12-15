import Foundation

/// 从媒体服务器条目准备一次播放：电影、单集直接播，整部剧接着看到的那一集播；按集播放时沿用集列表的 MoviePilot 信息。
/// 播放协调器和单集对应都要用，放在这里避免两者互相依赖。
@MainActor
enum PlaybackPreparation {
  nonisolated static let serverEpisodeContextTimeout: Duration = .seconds(5)

  /// 显示信息、选轨记忆和选集队列必须属于同一次条目识别。
  private struct Details: Sendable {
    var resolution: PlaybackMetadataLookup.Resolution?
    var episode: QueuedEpisode?
    var prewarm: PlaybackPrewarmState?
  }

  /// 正式取流与显示信息并行。两边都用写回完成后现读的条目，在交给播放器前确定有无队列。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, scope: PlaybackScope,
    target: PlaybackTarget, prewarm: PlaybackPrewarmRequest?
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?) {
    // 服务器文件入口没有第二个候选。读回另一个 ID 时不能替用户播放那一份。
    if let file = target.serverFile, file.server != connection.serverName || file.itemID != requested.id {
      throw PlaybackError.notFound
    }
    let item = try await scope.run { try await playableItem(requested, on: connection) }
    async let lookup = details(for: item, on: connection, media: media, scope: scope, target: target, prewarm: prewarm)
    let stream = try await prepareStream(for: item, on: connection, scope: scope)
    let details = await lookup
    try scope.check()
    var prepared = PreparedPlayback(
      connection: connection, stream: stream, episode: details.episode, moviePilot: details.resolution?.metadata)
    let type = item.kind == .movie ? "电影" : "电视剧"
    let known = media?.type == type ? MediaIdentifier.validNumericIdentifier(media?.tmdb_id) : nil
    let seriesID = requested.kind == .series ? requested.externalIDs["tmdb"].flatMap(Int.init) : nil
    prepared.workTMDBID = known ?? MediaIdentifier.validNumericIdentifier(seriesID) ?? details.resolution?.workTMDBID
    return (prepared, details.prewarm)
  }

  private static func details(
    for item: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, scope: PlaybackScope,
    target: PlaybackTarget, prewarm: PlaybackPrewarmRequest?
  ) async -> Details {
    let server = connection.serverName
    let file = ServerFileRef(server: server, itemID: item.id)
    let isEpisodeEntry = item.kind == .episode && target == .serverEpisode(serverName: server, itemID: item.id)

    if let prewarm, prewarm.state != .cold {
      let value = await prewarm.value()
      guard scope.canContinue else { return Details() }
      switch value {
      case .movie(let identity, let movie)
        where item.kind == .movie && target == .serverItem(serverName: server, itemID: item.id)
          && PlaybackMetadataLookup.lookupMedia(externalIDs: item.externalIDs, type: "电影")?.identity == identity:
        return Details(resolution: movie, prewarm: prewarm.state)
      case .episode(let context) where isEpisodeEntry && context.matches(item, file: file):
        return episodeDetails(context, state: prewarm.state, scope: scope)
      case nil where prewarm.state == .inFlight:
        // 本次等的加载失败、查不到或超时。立即放行，不再给同一请求一轮新的等待时间。
        return Details(prewarm: .inFlight)
      default:
        // 结果过期或与当前文件冲突，整份退回现查，不沿用其中任何字段。
        break
      }
    }

    let state: PlaybackPrewarmState? = prewarm == nil ? nil : .cold
    if isEpisodeEntry,
      let context = await PlaybackMetadataLookup.withinTimeout(serverEpisodeContextTimeout, {
        await PlaybackPrewarmStore.episodeContext(for: item, on: connection, scope: scope)
      })
    {
      return episodeDetails(context, state: state, scope: scope)
    }
    let resolved = await PlaybackMetadataLookup.metadata(for: item, media: media, on: connection, scope: scope)
    return Details(resolution: resolved, prewarm: state)
  }

  /// 识别这一集时已读过集列表。直接用同一份数据，避免显示信息与队列来自两次查询。
  private static func episodeDetails(
    _ context: PlaybackPrewarmValue.EpisodeContext, state: PlaybackPrewarmState?, scope: PlaybackScope
  ) -> Details {
    guard let api = scope.apiService else { return Details() }
    let resolution = PlaybackMetadataLookup.Resolution(
      metadata: PlaybackMetadataLookup.metadata(for: context.queued, api: api), workTMDBID: context.detail.tmdb_id)
    return Details(resolution: resolution, episode: context.queued, prewarm: state)
  }

  /// 按集播放（`episode` 不为 nil）时条目信息来自集列表；换版本时由调用方沿用原来的。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope,
    preferredSourceID: String? = nil, episode: QueuedEpisode? = nil
  ) async throws -> PreparedPlayback {
    let item = try await playableItem(requested, on: connection)
    let stream = try await prepareStream(for: item, on: connection, scope: scope, preferredSourceID: preferredSourceID)
    guard let api = scope.apiService else { throw CancellationError() }
    return PreparedPlayback(
      connection: connection, stream: stream, episode: episode,
      moviePilot: episode.map { PlaybackMetadataLookup.metadata(for: $0, api: api) })
  }

  /// 整剧已解析到实际单集，多个媒体库副本也已选定本次要试的条目。
  private static func prepareStream(
    for item: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope,
    preferredSourceID: String? = nil
  ) async throws -> PreparedStream {
    try scope.check()
    let file = ServerFileRef(server: connection.serverName, itemID: item.id)
    let version = preferredSourceID.map(PlaybackVersionPolicy.Preference.manual) ?? scope.versionStore.preference(for: file)
    return try await connection.prepareStream(for: item, version: version)
  }

  /// 电影、单集直接播；整部剧接着看到的那一集播（不带集列表上下文，没有上一集、下一集）。
  static func playableItem(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection
  ) async throws -> ServerMediaItem {
    switch requested.kind {
    case .movie, .episode:
      return requested
    case .series:
      // 接着服务器上的观看记录播（见 `PlaybackEpisodeProgress.upNext`）；没看过或已看完时从第一集。
      let episodes = try await connection.episodes(seriesID: requested.id)
      guard let first = PlaybackEpisodeProgress.upNext(in: episodes)?.episode ?? PlaybackEpisodeOrder.firstEpisode(in: episodes)
      else { throw PlaybackError.noEpisodes }
      return first
    case .other:
      throw PlaybackError.unsupportedItemType
    }
  }
}
