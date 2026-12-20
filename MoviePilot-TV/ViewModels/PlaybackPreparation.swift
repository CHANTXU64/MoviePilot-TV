import Foundation

/// 已确定条目、版本和剧集上下文，尚未为任何一段构造播放载荷。
struct PlaybackPlan: Sendable {
  let connection: any MediaServerConnection
  let selection: PlaybackSelection
  var episode: QueuedEpisode?
  var moviePilot: PlaybackMetadata?
  var workTMDBID: Int?
}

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
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, read: PlaybackProgressRead,
    target: PlaybackTarget, server: PlaybackServer, prewarm: PlaybackPrewarmRequest
  ) async throws -> (playback: PlaybackPlan, prewarm: PlaybackPrewarmState?) {
    let scope = read.scope
    // 服务器文件入口没有第二个候选。读回另一个 ID 时不能替用户播放那一份。
    if let file = target.serverFile, file.server != connection.serverName || file.itemID != requested.id {
      throw PlaybackError.notFound
    }
    // 首页续播保留原 ID。电影与单集互变时按现读类型冷查，变成整剧会另选文件，必须停止。
    if requested.kind == .series, target.requiresFile {
      throw PlaybackError.notFound
    }
    let type = requested.kind == .movie ? "电影" : "电视剧"
    let known = media?.type == type ? MediaIdentifier.validNumericIdentifier(media?.tmdb_id) : nil
    let seriesID = requested.kind == .series ? requested.externalIDs["tmdb"].flatMap(Int.init) : nil
    let knownWork = known ?? MediaIdentifier.validNumericIdentifier(seriesID)
    let item = try await scope.run {
      try await playableItem(requested, on: connection, read: read, workTMDBID: knownWork)
    }
    async let lookup = details(
      for: item, on: connection, media: media, scope: scope, target: target, server: server, prewarm: prewarm)
    let versions = try await connection.playbackVersions(for: item, isPlayback: true)
    let details = await lookup
    try scope.check()
    let workTMDBID: Int?
    if case .seriesFile(_, _, let tmdbID, _, _) = target {
      workTMDBID = tmdbID
    } else {
      workTMDBID = knownWork ?? details.resolution?.workTMDBID
    }
    let episode = details.resolution?.episode
    let selection = try selectVersion(
      from: versions, item: item, server: connection.serverName, scope: scope,
      workTMDBID: episode?.context.tmdbID ?? workTMDBID)
    let prepared = PlaybackPlan(
      connection: connection, selection: selection, episode: episode, moviePilot: details.resolution?.metadata,
      workTMDBID: workTMDBID)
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

  /// 沿用已核对的文件和剧集上下文，替代版本仍由连接按自动选版顺序选择。
  static func prepare(
    _ original: PreparedPlayback, recovering action: PlaybackSwitch.Recovery, reason: String, read: PlaybackProgressRead
  ) async throws -> (PreparedPlayback, PlaybackTransition) {
    let connection = original.connection
    let selection: PlaybackSelection
    let transition: PlaybackTransition
    let resume: Bool
    switch action {
    case .next(var tried, let resuming):
      let remaining = PlaybackVersionPolicy.playable(original.versionSources).contains {
        $0.role != .extra && $0.source.versionHint != .extra && !tried.contains($0.source.id)
      }
      guard remaining, let next = try await connection.selectFallbackVersion(for: original.item, excluding: tried),
        tried.insert(next.version.source.id).inserted
      else { throw PlaybackSwitch.Exhausted(reason: reason, count: tried.count) }
      selection = next
      // 只有普通续播换到另一份观看记录时才重选起播段。明确指定的位置始终落在首段。
      resume = resuming && next.streamItemID != original.stream.item.id
      transition = .retry(attempted: tried, resume: resume)
    case .previous(let id, _, let position):
      let versions = try await connection.playbackVersions(for: original.item, isPlayback: true)
      selection = try versions.select(.fallback(id))
      transition = .restore(position: position)
      resume = false
    }
    let plan = PlaybackPlan(connection: connection, selection: selection, episode: original.episode)
    return (try await plan.prepareStream(using: read, resume: resume), transition)
  }

  /// 按集播放（`episode` 不为 nil）时条目信息来自集列表；换版本时由调用方沿用原来的。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, read: PlaybackProgressRead,
    preferredSourceID: String? = nil, episode: QueuedEpisode? = nil
  ) async throws -> PlaybackPlan {
    let scope = read.scope
    let item = try await scope.run {
      try await playableItem(requested, on: connection, read: read, workTMDBID: episode?.context.tmdbID)
    }
    let versions = try await connection.playbackVersions(for: item, isPlayback: true)
    let selection = try selectVersion(
      from: versions, item: item, server: connection.serverName, scope: scope,
      workTMDBID: episode?.context.tmdbID, preferredSourceID: preferredSourceID)
    guard let api = scope.apiService else { throw CancellationError() }
    return PlaybackPlan(
      connection: connection, selection: selection, episode: episode,
      moviePilot: episode.map { PlaybackMetadataLookup.metadata(for: $0, api: api) })
  }

  /// 整剧已解析到实际单集，多个媒体库副本也已选定本次要试的条目。
  static func selectVersion(
    from versions: PlaybackVersions, item: ServerMediaItem, server: String, scope: PlaybackScope,
    workTMDBID: Int?, preferredSourceID: String? = nil
  ) throws -> PlaybackSelection {
    try scope.check()
    let file = ServerFileRef(server: server, itemID: item.id)
    let series = item.kind == .episode
      ? TrackMemoryStore.Identity(item: item, server: server, workTMDBID: workTMDBID) : nil
    let preference = preferredSourceID.map(PlaybackVersionPolicy.Preference.manual)
      ?? scope.versionStore.preference(for: file, series: series, in: versions.sources)
    return try versions.select(preference)
  }

  /// 电影、单集直接播；整部剧接着看到的那一集播（不带集列表上下文，没有上一集、下一集）。
  static func playableItem(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, read: PlaybackProgressRead, workTMDBID: Int?
  ) async throws -> ServerMediaItem {
    switch requested.kind {
    case .movie, .episode:
      return requested
    case .series:
      // 接着服务器上的观看记录播（见 `PlaybackEpisodeProgress.upNext`）；没看过或已看完时从第一集。
      let episodes = try await read.includingParts(
        connection.episodes(seriesID: requested.id), on: connection, workTMDBID: workTMDBID)
      guard let first = PlaybackEpisodeProgress.upNext(in: episodes)?.episode ?? PlaybackEpisodeOrder.firstEpisode(in: episodes)
      else { throw PlaybackError.noEpisodes }
      return first
    case .other:
      throw PlaybackError.unsupportedItemType
    }
  }
}

/// 起播资格、续播点和失败去向在新文件交接时一起确定。
enum PlaybackTransition {
  /// 目标位置由队列或当前播放时钟指定。
  case item(Double)
  /// 按目标文件的观看记录续播，保留按版本片长重判的资格。
  case resume
  case part(PlaybackSwitch.PartStart)
  case retry(attempted: Set<String>, resume: Bool)
  case restore(position: Double)
  case restart(sameSource: Bool)
}

enum PlaybackSwitch {
  case item(String, sourceID: String?, position: Double, episode: QueuedEpisode?)
  case part(String, PartStart)
  case recovery(Recovery, reason: String)
  /// 中断后由用户发起。nil 重取当前文件，指定版本时按手动选版处理。
  case restart(versionID: String?)

  /// 顺序连播不能跳过下一段的片头，菜单选段沿用该段的续播点，跨段拖动只采用指定的段内时间。
  enum PartStart {
    case automatic
    case manual
    case seek(Duration)
  }

  enum Recovery {
    case next(attempted: Set<String>, resuming: Bool)
    case previous(sourceID: String, name: String?, position: Double)
  }

  struct Exhausted: Error {
    let reason: String
    let count: Int
  }

  var isPartSeek: Bool {
    if case .part(_, .seek) = self { return true }
    return false
  }

  var isRestart: Bool {
    if case .restart = self { return true }
    return false
  }

  /// 当前段可能有独立的流编号。版本菜单和中断换版都以主条目的版本为准。
  static func alternatives(to playback: PreparedPlayback, excluding versionID: String? = nil) -> [ServerMediaSource] {
    let counts = Dictionary(grouping: playback.versionSources, by: \.id)
    return playback.versionSources.filter {
      $0.isDirectlyPlayable && $0.versionHint != .extra && !$0.id.isEmpty
        && $0.id != (versionID ?? playback.versionSource.id) && counts[$0.id]?.count == 1
    }
  }

  func prepare(
    from original: PreparedPlayback, read: PlaybackProgressRead, resolver: EpisodeResolver
  ) async throws -> (PreparedPlayback, PlaybackTransition) {
    switch self {
    case .restart(let versionID):
      let connection = original.connection
      if let versionID {
        guard Self.alternatives(to: original).contains(where: { $0.id == versionID }) else {
          throw PlaybackError.notFound
        }
        let versions = try await connection.playbackVersions(for: original.item, isPlayback: true)
        let selection = try versions.select(.manual(versionID))
        let version = selection.version
        guard version.source.id == versionID, version.source.versionHint != .extra, !version.isExtra
        else { throw PlaybackError.notFound }
        let plan = PlaybackPlan(connection: connection, selection: selection, episode: original.episode)
        let next = try await plan.prepareStream(using: read, resume: original.isAdditionalPart)
        return (next, .restart(sameSource: false))
      }
      // 重新请求 PlaybackInfo，使用新的播放会话和地址。后续段必须按自己的文件和流编号取流。
      let previous = original.isAdditionalPart ? original.stream.version : original.version
      let item = original.isAdditionalPart ? original.stream.item : original.item
      let versions = try await connection.playbackVersions(for: item, isPlayback: true)
      let selection = try versions.select(.fallback(previous.source.id))
      let selected = selection.version
      guard selected.item.id == item.id, selected.source.id == previous.source.id,
        (selected.source.itemID ?? item.id) == (previous.source.itemID ?? item.id),
        original.isAdditionalPart || selected.isExtra == original.isExtraVersion
      else { throw PlaybackError.notFound }
      let stream = try await read.scope.run { try await selection.prepareStream() }
      guard stream.item.id == original.stream.item.id, stream.source.id == original.stream.source.id
      else { throw PlaybackError.notFound }
      var version = original.isAdditionalPart ? original.version : selected
      version.preference = original.version.preference
      let next = PreparedPlayback(
        connection: connection, stream: stream, episode: original.episode,
        continuing: original, mainVersion: version, partIndex: original.partIndex)
      return (next, .restart(sameSource: true))
    case .recovery(let action, let reason):
      return try await PlaybackPreparation.prepare(original, recovering: action, reason: reason, read: read)
    case .part(let id, let start):
      let next = try await original.switchingPart(to: id, in: read.scope)
      return (next, .part(start))
    case .item(let id, let sourceID, let position, let episode):
      let connection = original.connection
      let queued = episode.flatMap { requested in
        original.episode.map {
          QueuedEpisode(context: $0.context, episode: requested.episode, seasonEpisodes: requested.seasonEpisodes)
        }
      }
      let plan: PlaybackPlan
      if let queued, sourceID == nil {
        plan = try await resolver.prepareSwitchedEpisode(id, queued, on: connection)
      } else {
        guard let item = try await connection.item(id: id, timeout: nil) else { throw PlaybackError.notFound }
        plan = try await PlaybackPreparation.prepare(
          item, on: connection, read: read, preferredSourceID: sourceID, episode: queued)
      }
      // 在后续段换版本时不能把本段的时间直接当成新版本第一段的位置。
      let resume = plan.selection.version.item.hasMultipleParts && (sourceID == nil || original.isAdditionalPart)
      let next = try await plan.prepareStream(using: read, resume: resume)
      return (next, resume ? .resume : .item(position))
    }
  }
}
