import Foundation

/// 从媒体服务器条目准备一次播放：电影、单集直接播，整部剧接着看到的那一集播；按集播放时沿用集列表的 MoviePilot 信息。
/// 播放协调器和单集对应都要用，放在这里避免两者互相依赖。
@MainActor
enum PlaybackPreparation {
  nonisolated static let serverEpisodeContextTimeout: Duration = .seconds(5)

  /// 显示信息、选轨记忆和选集队列必须属于同一次条目识别。
  private struct Details: Sendable {
    var resolution: PlaybackMetadataLookup.Resolution?
    var prewarm: PlaybackPrewarmState?
  }

  /// 版本列表和显示信息并行读取。文件入口可能只有后者能确定剧编号，选版时复用查询结果。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, scope: PlaybackScope,
    target: PlaybackTarget, server: PlaybackServer, prewarm: PlaybackPrewarmRequest
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?) {
    // 服务器文件入口没有第二个候选。读回另一个 ID 时不能替用户播放那一份。
    if let file = target.serverFile, file.server != connection.serverName || file.itemID != requested.id {
      throw PlaybackError.notFound
    }
    // 首页续播保留原 ID。电影与单集互变时按现读类型冷查，变成整剧会另选文件，必须停止。
    if requested.kind == .series, target.requiresFile {
      throw PlaybackError.notFound
    }
    let item = try await scope.run { try await playableItem(requested, on: connection) }
    async let lookup = details(
      for: item, on: connection, media: media, scope: scope, target: target, server: server, prewarm: prewarm)
    let versions = try await connection.playbackVersions(for: item)
    let details = await lookup
    try scope.check()
    let type = item.kind == .movie ? "电影" : "电视剧"
    let known = media?.type == type ? MediaIdentifier.validNumericIdentifier(media?.tmdb_id) : nil
    let seriesID = requested.kind == .series ? requested.externalIDs["tmdb"].flatMap(Int.init) : nil
    let workTMDBID: Int?
    if case .seriesFile(_, _, let tmdbID, _, _) = target {
      workTMDBID = tmdbID
    } else {
      workTMDBID = known ?? MediaIdentifier.validNumericIdentifier(seriesID) ?? details.resolution?.workTMDBID
    }
    let episode = details.resolution?.episode
    let stream = try await selectStream(
      from: versions, item: item, server: connection.serverName, scope: scope,
      workTMDBID: episode?.context.tmdbID ?? workTMDBID)
    var prepared = PreparedPlayback(
      connection: connection, stream: stream, episode: episode, moviePilot: details.resolution?.metadata)
    prepared.workTMDBID = workTMDBID
    return (prepared, details.prewarm)
  }

  private static func details(
    for item: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, scope: PlaybackScope,
    target: PlaybackTarget, server: PlaybackServer, prewarm: PlaybackPrewarmRequest
  ) async -> Details {
    let file = ServerFileRef(server: connection.serverName, itemID: item.id)
    let isEpisodeEntry = item.kind == .episode && target.isServerEpisode && target.serverFile == file

    // 每轮目录和连接重试都重新核对。换身份后不再等旧请求，用剩余时间查新条目。
    if prewarm.serverIdentity == server.identity {
      let value = await prewarm.value()
      guard scope.canContinue else { return Details() }
      switch value {
      case .movie(let identity, let movie)
        where item.kind == .movie && !target.isServerEpisode && target.serverFile == file
          && PlaybackMetadataLookup.lookupMedia(externalIDs: item.externalIDs, type: "电影")?.identity == identity:
        return Details(resolution: movie, prewarm: prewarm.state)
      case .episode(let context) where isEpisodeEntry && context.matches(item, file: file):
        guard let api = scope.apiService else { return Details() }
        return Details(resolution: context.resolution(api: api), prewarm: prewarm.state)
      case nil where prewarm.state == .inFlight:
        // 本次等的加载失败、查不到或超时。立即放行，不再给同一请求一轮新的等待时间。
        return Details(prewarm: .inFlight)
      default:
        // 结果过期或与当前文件冲突，整份退回现查，不沿用其中任何字段。
        break
      }
    }

    // 这份文件已通过起播复核。使用判断时匹配的单集信息，不另建播放队列。
    if case .seriesFile(_, _, let tmdbID, _, let episode?) = target, let api = scope.apiService {
      return Details(resolution: .init(
        metadata: PlaybackMetadataLookup.metadata(for: episode, seriesName: media?.title, poster: media?.poster_path, api: api),
        workTMDBID: tmdbID))
    }
    let resolved = await PlaybackMetadataLookup.metadata(
      for: item, media: media, on: connection, scope: scope,
      deadline: prewarm.deadline, includingQueue: isEpisodeEntry)
    return Details(resolution: resolved, prewarm: prewarm.state == nil ? nil : .cold)
  }

  /// 按集播放（`episode` 不为 nil）时条目信息来自集列表；换版本时由调用方沿用原来的。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope,
    preferredSourceID: String? = nil, episode: QueuedEpisode? = nil
  ) async throws -> PreparedPlayback {
    let item = try await playableItem(requested, on: connection)
    try scope.check()
    let versions = try await connection.playbackVersions(for: item)
    let stream = try await selectStream(
      from: versions, item: item, server: connection.serverName, scope: scope,
      workTMDBID: episode?.context.tmdbID, preferredSourceID: preferredSourceID)
    guard let api = scope.apiService else { throw CancellationError() }
    return PreparedPlayback(
      connection: connection, stream: stream, episode: episode,
      moviePilot: episode.map { PlaybackMetadataLookup.metadata(for: $0, api: api) })
  }

  /// 整剧已解析到实际单集，多个媒体库副本也已选定本次要试的条目。
  private static func selectStream(
    from versions: PlaybackVersions, item: ServerMediaItem, server: String, scope: PlaybackScope,
    workTMDBID: Int?, preferredSourceID: String? = nil
  ) async throws -> PreparedStream {
    try scope.check()
    let file = ServerFileRef(server: server, itemID: item.id)
    let series = item.kind == .episode
      ? TrackMemoryStore.Identity(item: item, server: server, workTMDBID: workTMDBID) : nil
    let preference = preferredSourceID.map(PlaybackVersionPolicy.Preference.manual)
      ?? scope.versionStore.preference(for: file, series: series, in: versions.sources)
    return try await scope.run { try await versions.select(preference) }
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
