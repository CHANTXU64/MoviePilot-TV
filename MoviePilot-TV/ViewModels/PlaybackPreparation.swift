import Foundation

/// 从媒体服务器条目准备一次播放：电影、单集直接播，整部剧接着看到的那一集播；按集播放时沿用集列表的 MoviePilot 信息。
/// 播放协调器和单集对应都要用，放在这里避免两者互相依赖。
@MainActor
enum PlaybackPreparation {
  /// MoviePilot 条目信息的来源：现查，或者用首页「继续观看」聚焦预热已经拿到的结果。
  nonisolated enum MetadataSource {
    /// 现查，最多等 `PlaybackMetadataLookup.timeout`。
    case lookup
    /// 预热已经给出结果；nil 表示预热在途超时，起播先放行、不再补查（界面用媒体服务器的信息）。
    /// 预热跑完但没查到或失败时不会用这个分支，调用方仍传 `.lookup` 按原流程现读。
    case prefetched(PlaybackMetadataLookup.Resolution?)
  }

  /// 不是从详情页集列表起播（详情页的「播放」、首页最近入库）：播放信息和 MoviePilot 的条目信息同时取，
  /// 后者最多等 `PlaybackMetadataLookup.timeout`，取不到就用媒体服务器的。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, scope: PlaybackScope,
    metadata: MetadataSource = .lookup
  ) async throws -> PreparedPlayback {
    let item = try await scope.run { try await playableItem(requested, on: connection) }
    let stream: PreparedStream
    let resolved: PlaybackMetadataLookup.Resolution?
    switch metadata {
    case .prefetched(let prefetched):
      stream = try await prepareStream(for: item, on: connection, scope: scope)
      resolved = prefetched
    case .lookup:
      async let moviePilot = PlaybackMetadataLookup.metadata(for: item, media: media, on: connection, scope: scope)
      stream = try await prepareStream(for: item, on: connection, scope: scope)
      resolved = await moviePilot
    }
    var prepared = PreparedPlayback(connection: connection, stream: stream, moviePilot: resolved?.metadata)
    let type = item.kind == .movie ? "电影" : "电视剧"
    let known = media?.type == type ? MediaIdentifier.validNumericIdentifier(media?.tmdb_id) : nil
    let seriesID = requested.kind == .series ? requested.externalIDs["tmdb"].flatMap(Int.init) : nil
    prepared.workTMDBID = known ?? MediaIdentifier.validNumericIdentifier(seriesID) ?? resolved?.workTMDBID
    return prepared
  }

  /// 按集播放（`episode` 不为 nil）时条目信息来自集列表；换版本时由调用方沿用原来的。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope,
    preferredSourceID: String? = nil, episode: QueuedEpisode? = nil
  ) async throws -> PreparedPlayback {
    let item = try await playableItem(requested, on: connection)
    let stream = try await prepareStream(for: item, on: connection, scope: scope, preferredSourceID: preferredSourceID)
    return PreparedPlayback(
      connection: connection, stream: stream, episode: episode,
      moviePilot: episode.map(PlaybackMetadataLookup.metadata(for:)))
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
