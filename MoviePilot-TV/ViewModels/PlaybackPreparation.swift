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
    _ origin: PlaybackSwitch.Origin, recovering action: PlaybackSwitch.Recovery, reason: String, read: PlaybackProgressRead
  ) async throws -> PreparedPlayback {
    let original = origin.playback
    let connection = original.connection
    let selection: PlaybackSelection
    let transition: PlaybackTransition
    switch action {
    case .stop:
      throw PlaybackError.server(reason)
    case .next(var tried):
      let remaining = PlaybackVersionPolicy.playable(original.versionSources).contains {
        $0.role != .extra && $0.source.versionHint != .extra && !tried.contains($0.source.id)
      }
      guard remaining, let next = try await connection.selectFallbackVersion(for: original.item, excluding: tried),
        tried.insert(next.version.source.id).inserted
      else { throw PlaybackSwitch.Exhausted(reason: reason, count: tried.count) }
      selection = next
      transition = .retry(attempted: tried, start: origin.fallbackStart(for: next.version))
    case .previous(let target):
      let versions = try await connection.playbackVersions(for: original.item, isPlayback: true)
      selection = try versions.reopen(target.identity)
      transition = .restore(target)
    }
    let plan = PlaybackPlan(connection: connection, selection: selection, episode: original.episode)
    return try await plan.prepareStream(using: read, for: transition)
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

/// 整部续播可以改选未看完的段，手选分段只读目标段自己的位置。
enum PlaybackStart {
  enum ResumeScope { case item, part }
  case resume(ResumeScope)
  case fixed(PlaybackPosition)
}

/// 取流前只确定位置的来源。取得实际片长后再裁剪，保留原始落点供首帧前恢复。
enum PlaybackPosition {
  case resume(PlaybackStart.ResumeScope, saved: Double)
  case carryOver(requested: Double)
  case partSeek(target: Double)
  case interrupted(at: Double)

  func position(for duration: Double?) -> Double {
    switch self {
    case .resume(_, let saved):
      return PlaybackResumePolicy.resumePosition(positionSeconds: saved, durationSeconds: duration) ?? 0
    case .carryOver(let requested), .partSeek(let requested):
      if let duration, restarts(from: requested, duration: duration) { return 0 }
      return requested
    case .interrupted(let position):
      return position
    }
  }

  func restarts(from position: Double, duration: Double) -> Bool {
    guard position > 0, duration > 0 else { return false }
    switch self {
    case .resume: return PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration)
    case .carryOver, .partSeek, .interrupted: return position >= duration
    }
  }
}

/// 一次切换只选择一次起点。准备阶段据此选段，交接时仍按同一意图决定落点和保护期。
enum PlaybackTransition {
  case item(Double)
  case version(Double)
  case resume
  case part(PlaybackSwitch.PartStart)
  case retry(attempted: Set<String>, start: PlaybackStart)
  case restore(PlaybackSwitch.ReturnTarget)
  case restart(Restart)

  enum Restart {
    case sameFile(PlaybackPosition)
    case version(PlaybackStart)

    var sameSource: Bool {
      if case .sameFile = self { return true }
      return false
    }
  }

  var start: PlaybackStart {
    switch self {
    case .resume: .resume(.item)
    case .part(.manual): .resume(.part)
    case .item(let time), .version(let time): .fixed(.carryOver(requested: time))
    case .part(.automatic): .fixed(.carryOver(requested: 0))
    case .part(.seek(let time)): .fixed(.partSeek(target: time.seconds))
    case .restore(let target): .fixed(.carryOver(requested: target.position))
    case .restart(.sameFile(let position)): .fixed(position)
    case .retry(_, let start), .restart(.version(let start)): start
    }
  }

  var measuredDuration: Double? {
    if case .restore(let target) = self { return target.duration }
    return nil
  }

  /// 目标文件已有的续播点在首次确认前受保护。跨段拖动还要经过连续播放观察期。
  var requiresConfirmation: Bool {
    if case .retry(_, .resume) = self { return true }
    if case .fixed(.partSeek) = start { return true }
    return false
  }

  /// 从记录选段时可以用该条目的估算片长。确定文件后恢复已有落点，只采信本文件片长。
  func resolve(in playback: PreparedPlayback) -> (intent: PlaybackPosition, seconds: Double) {
    switch start {
    case .resume(let scope):
      let intent = PlaybackPosition.resume(scope, saved: playback.savedPosition)
      return (intent, intent.position(for: playback.durationSeconds(playerSeconds: nil)))
    case .fixed(let intent):
      // 重试来自正在播放的时钟，可能已超过服务器记录的旧片长。
      if case .restart(.sameFile) = self { return (intent, intent.position(for: nil)) }
      return (intent, intent.position(for: playback.sourceDuration))
    }
  }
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

  /// 最后一次出画的版本。连续手选还没出画时，位置和实测片长一起保留。
  struct ReturnTarget {
    let identity: PlaybackVersion.Identity
    let name: String?
    /// 回切恢复原文件的画面，离开花絮时另用正片位置。
    let position: Double
    let mainPosition: Double
    let duration: Double?
  }

  enum Recovery {
    case next(attempted: Set<String>)
    case previous(ReturnTarget)
    case stop
  }

  /// 请求发出时冻结起播依据，旧文件最终写回的进度仍在交接时取得。
  struct Origin {
    let playback: PreparedPlayback
    let intent: PlaybackPosition
    let position: Double
    let retained: Double?
    let restartPosition: PlaybackPosition
    let interruptedAt: Double

    func fallbackStart(for version: PlaybackVersion) -> PlaybackStart {
      if case .resume(let scope, _) = intent, version.firstFileID != playback.stream.item.id { return .resume(scope) }
      return .fixed(intent)
    }

    func manualChange(to version: PlaybackVersion, requested: Double) -> PlaybackTransition {
      if playback.isAdditionalPart { return .resume }
      return .version(retained ?? (version.isExtra ? position : requested))
    }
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
    from origin: Origin, read: PlaybackProgressRead, resolver: EpisodeResolver
  ) async throws -> PreparedPlayback {
    let original = origin.playback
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
        let start = origin.manualChange(to: version, requested: origin.interruptedAt).start
        return try await plan.prepareStream(using: read, for: .restart(.version(start)))
      }
      // 重新请求 PlaybackInfo，使用新的播放会话和地址。后续段必须按自己的文件和流编号取流。
      let previous = original.isAdditionalPart ? original.stream.version : original.version
      let item = original.isAdditionalPart ? original.stream.item : original.item
      let versions = try await connection.playbackVersions(for: item, isPlayback: true)
      let selection = try versions.reopen(previous.identity)
      let selected = selection.version
      let transition = PlaybackTransition.restart(.sameFile(origin.restartPosition))
      let stream = try await read.scope.run { try await selection.prepareStream() }
      guard stream.item.id == original.stream.item.id, stream.source.id == original.stream.source.id
      else { throw PlaybackError.notFound }
      var version = original.isAdditionalPart ? original.version : selected
      version.preference = original.version.preference
      return PreparedPlayback(
        connection: connection, stream: stream, episode: original.episode,
        continuing: original, mainVersion: version, partIndex: original.partIndex, transition: transition)
    case .recovery(let action, let reason):
      return try await PlaybackPreparation.prepare(origin, recovering: action, reason: reason, read: read)
    case .part(let id, let start):
      return try await original.switchingPart(to: id, start: start, in: read.scope)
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
      let version = plan.selection.version
      let transition: PlaybackTransition
      if sourceID != nil, version.item.id == original.item.id {
        transition = origin.manualChange(to: version, requested: position)
      } else {
        transition = version.item.hasMultipleParts ? .resume : .item(position)
      }
      return try await plan.prepareStream(using: read, for: transition)
    }
  }
}
