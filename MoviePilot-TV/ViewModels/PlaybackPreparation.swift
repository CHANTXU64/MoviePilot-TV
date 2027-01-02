import Foundation

/// 已确定条目、版本和剧集上下文，尚未为任何一段构造播放载荷。
struct PlaybackPlan: Sendable {
  let connection: any MediaServerConnection
  var selection: PlaybackSelection
  var recentAlternative: PlaybackSelection?
  var findDisc = false
  /// 只有详情页手动查找才允许枚举媒体库，自动读盘只核对已有线索。
  var searchLibrary = false
  /// 队列切集时不弹选盘。只有已绑定 discProgram 的分集必须沿用同一张盘。
  var fromDiscQueue = false
  var resumeDiscWithOriginal = false
  var resumeDirectory = false
  /// 在文件菜单里明确选了媒体库文件，不用曾与普通版本关联的原盘替换它。
  var selectedServerFile = false
  var discExpectation: LibraryItemExpectation?
  /// 已经查到的盘。有它就只在这批盘里打开，不重新扫库。
  var discInventory: DiscInventory?
  var episode: QueuedEpisode?
  var moviePilot: PlaybackMetadata?
  var workTMDBID: Int?
  /// 起播前在面板里改选的版本和轨道，跟着这次播放走。只对选中的那个版本有效，换集时不带过去。
  var pick: EpisodeFilePick?
  /// 只在本次起播前有效，已开始播放的会话和后续换版不再依赖这批目录。
  var groupEvidence: EpisodeGroupRecovery.Evidence?

  /// 换版和回切会在取流期间生成原盘书签，此时就需要同一条目的作品信息。
  fileprivate func continuing(_ original: PreparedPlayback) -> Self {
    guard connection.cacheIdentity == original.connection.cacheIdentity, selection.version.item.id == original.item.id
    else { return self }
    var plan = self
    plan.discExpectation = original.discExpectation
    plan.moviePilot = moviePilot ?? original.moviePilot
    plan.workTMDBID = workTMDBID ?? original.episode?.context.tmdbID ?? original.workTMDBID
    return plan
  }

  /// MP 取流被拒和播放器首帧前被拒共用一次读盘机会。手动回切仍由持有原文件的调用方处理。
  func recoverDisc(using read: PlaybackProgressRead, for transition: PlaybackTransition, triedDirectory: Bool,
    fallback: PlaybackSwitch.Recovery, start: PlaybackStart) async throws -> PreparedPlayback {
    try read.scope.check()
    let version = selection.version
    guard !findDisc, version.canRecoverFirstFile, episode?.discProgram == nil, version.source.isBluRayFolder else {
      throw DiscError.missing
    }
    do {
      guard read.scope.apiService?.canOfferDiscSearch == true else { throw DiscError.unavailable }
      guard !triedDirectory, case .ready(var disc) = try await prepareDiscIfNeeded(using: read, for: transition, recovering: true)
      else { throw DiscError.missing }
      read.scope.rememberDiscRecovery(version, on: connection)
      disc.discExpectation = discExpectation
      return disc
    } catch is CancellationError { throw CancellationError() }
    catch {
      try read.scope.check()
      try connection.validateForReading()
      guard case .next(var tried) = fallback, DiscError.allowsServerFallback(error) else { throw error }
      tried.insert(version.source.id)
      guard let next = try await version.selectDiscFallback(on: connection, excluding: tried),
        tried.insert(next.version.source.id).inserted else { throw error }
      let plan = PlaybackPlan(connection: connection, selection: next, fromDiscQueue: fromDiscQueue, discExpectation: discExpectation,
        episode: episode, moviePilot: moviePilot, workTMDBID: workTMDBID, groupEvidence: groupEvidence)
      return try await plan.prepareStream(using: read, for: transition.retry(after: version, attempted: tried, start: start))
    }
  }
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
    target: PlaybackTarget, server: PlaybackServer, prewarm: PlaybackPrewarmRequest,
    localDisc context: LocalWatchPositions.Context? = nil
  ) async throws -> (playback: PlaybackPlan, prewarm: PlaybackPrewarmState?) {
    let scope = read.scope
    // 服务器文件入口没有第二个候选。读回另一个 ID 时不能替用户播放那一份。
    if let file = target.serverFile,
      file.server != connection.serverName || server.playbackItemID(file.itemID) != requested.id
    {
      throw PlaybackError.notFound
    }
    // 首页续播保留原 ID。电影与单集互变时按现读类型冷查，变成整剧会另选文件，必须停止。
    if requested.kind == .series, target.requiresFile {
      throw PlaybackError.notFound
    }
    var localDisc = context
    if localDisc == nil, requested.kind == .movie, target.serverFile != nil, media?.type == "电影" {
      localDisc = await DiscWatchProgress.latest(requested, on: connection, scope: scope)?.context
    }
    let current: ServerMediaItem
    var savedInventory: DiscInventory?
    if let localDisc {
      await DiscWatchProgress.checkBinding(on: connection, scope: scope)
      try scope.check()
      let automaticCopy: Bool
      if case .movieFile(_, .some) = target { automaticCopy = true } else { automaticCopy = false }
      current = try await VerifiedPlaybackTarget.fresh(requested, connection: connection, automaticCopy: automaticCopy)
      guard let store = DiscWatchProgress.positions(on: connection, scope: scope), store.server == localDisc.partition
      else { throw DiscError.changed }
      guard current.id == localDisc.itemID, DiscWatchProgress.identity(of: current) == localDisc.identity else {
        if automaticCopy { throw PlaybackError.notFound }
        throw DiscError.changed
      }
      if localDisc.discBookmark != nil, target.movieFile?.pick == nil {
        guard let saved = DiscHomeBookmark.movie(for: localDisc, in: store, positions: store.all)
        else { throw DiscError.changed }
        savedInventory = saved.inventory
      }
    } else { current = requested }
    let type = requested.kind == .movie ? "电影" : "电视剧"
    let known = media?.type == type ? MediaIdentifier.validNumericIdentifier(media?.tmdb_id) : nil
    // 只预热文件时，电影编号来自已核对的文件详情，独立于后续的展示查询。单集编号不代表所属剧。
    let fileMovie = requested.kind == .movie && target.prewarmsItemOnly(on: connection)
    let workID = requested.kind == .series || fileMovie ? requested.externalIDs["tmdb"].flatMap(Int.init) : nil
    let knownWork = known ?? MediaIdentifier.validNumericIdentifier(workID)
    let item = try await scope.run {
      try await playableItem(current, on: connection, read: read, workTMDBID: knownWork)
    }
    async let lookup = details(
      for: item, on: connection, media: media, scope: scope, target: target, server: server, prewarm: prewarm)
    let versions: PlaybackVersions
    let selectedFile: Bool
    if case .movieFile(_, nil) = target { selectedFile = localDisc == nil }
    else { selectedFile = false }
    let canTryDirectory = item.kind == .movie && target.movieFile?.pick == nil && scope.apiService?.canOfferDiscSearch == true
    let checkDirectory = (localDisc != nil && localDisc?.sourceID == nil || canTryDirectory)
      && (!item.hasFile || connection is EmbyServerConnection)
    if savedInventory != nil || checkDirectory {
      let available: PlaybackVersions?
      if savedInventory == nil, item.hasFile, let emby = connection as? EmbyServerConnection {
        available = try await emby.versionsAllowingDisc(for: item, discRequested: localDisc != nil)
      } else { available = nil }
      guard let available else {
        let details = await lookup
        try scope.check()
        var plan = PlaybackPlan.discOnly(item, on: connection)
        plan.discInventory = savedInventory
        plan.discExpectation = target.discExpectation(media: media)
        plan.moviePilot = details.resolution?.metadata
        plan.workTMDBID = knownWork ?? details.resolution?.workTMDBID
        return (plan, details.prewarm)
      }
      versions = available
    } else {
      versions = try await connection.playbackVersions(for: item, isPlayback: true)
    }
    let details = await lookup
    try scope.check()
    let workTMDBID: Int?
    if case .seriesFile(_, _, let tmdbID, _, _) = target {
      workTMDBID = tmdbID
    } else {
      workTMDBID = knownWork ?? details.resolution?.workTMDBID
    }
    let episode = details.resolution?.episode
    let pick = target.movieFile?.pick
    let selection = try await selectForPlayback(
      from: versions, item: item, on: connection, scope: scope,
      workTMDBID: episode?.context.tmdbID ?? workTMDBID,
      preferredSourceID: pick?.versionID(for: ServerFileRef(server: connection.serverName, itemID: item.id)),
      localDisc: localDisc)
    let version = selection.version
    let resumeDirectory = localDisc?.readsDirectory == true && pick == nil
      && version.uniqueSourceID != nil && localDisc?.directoryID(in: version.sources) == version.uniqueSourceID
    let resumeLookup = localDisc != nil && pick == nil && !resumeDirectory
      && (localDisc?.readsDirectory == true || version.choice.reason != .remembered)
      && scope.apiService?.canOfferDiscSearch == true
    let prepared = PlaybackPlan(
      connection: connection, selection: selection,
      recentAlternative: localDisc == nil && pick == nil
        ? scope.recentAlternative(for: selection.version, in: versions, on: connection) : nil,
      resumeDiscWithOriginal: resumeLookup,
      resumeDirectory: resumeDirectory,
      selectedServerFile: selectedFile,
      discExpectation: item.kind == .movie ? target.discExpectation(media: media) : nil,
      episode: episode, moviePilot: details.resolution?.metadata,
      workTMDBID: workTMDBID, pick: pick)
    return (prepared, details.prewarm)
  }

  private static func details(
    for item: ServerMediaItem, on connection: any MediaServerConnection, media: MediaInfo?, scope: PlaybackScope,
    target: PlaybackTarget, server: PlaybackServer, prewarm: PlaybackPrewarmRequest
  ) async -> Details {
    let file = ServerFileRef(server: connection.serverName, itemID: item.id)
    let isEpisodeEntry = item.kind == .episode && target.isServerEpisode && target.serverFile == file

    // 只预热文件时，单集在起播后补队列，电影仍用剩余时间查作品资料。
    let itemOnly = target.prewarmsItemOnly(on: connection)
    let state = prewarm.state.map { itemOnly && prewarm.serverIdentity == server.identity ? $0 : .cold }
    if itemOnly, item.kind == .episode { return Details(prewarm: state) }

    // 每轮目录和连接重试都重新核对。换身份后不再等旧请求，用剩余时间查新条目。
    if !itemOnly, prewarm.serverIdentity == server.identity {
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
        metadata: PlaybackMetadataLookup.metadata(
          for: episode, seriesName: media?.title, poster: media?.poster_path,
          originalLanguage: media?.original_language, api: api),
        workTMDBID: tmdbID))
    }
    let resolved = await PlaybackMetadataLookup.metadata(
      for: item, media: media, on: connection, scope: scope,
      deadline: prewarm.deadline, includingQueue: isEpisodeEntry)
    return Details(resolution: resolved, prewarm: state)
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
    case .disc(let fallback):
      guard original.versionSource.isBluRayFolder, original.stream.discAttempt?.triedDirectory != true else { throw DiscError.changed }
      // 保留失败版本，定位时重新核实条目和片源。此恢复路径不能再次打开相同的静态流。
      let discSelection = PlaybackSelection(version: original.version, discReporting: original.stream.reporting) {
        throw DiscError.missing
      }
      let plan = PlaybackPlan(connection: connection, selection: discSelection, episode: original.episode)
        .continuing(original)
      do {
        return try await plan.recoverDisc(using: read, for: original.transition, triedDirectory: false,
          fallback: fallback, start: original.isIndependentDisc ? .resume(.item) : original.transition.start)
      } catch {
        try read.scope.check()
        try connection.validateForReading()
        if case .previous = fallback {
          return try await prepare(origin, recovering: fallback, reason: reason, read: read)
        }
        if error is CancellationError || error is PlaybackSwitch.Exhausted { throw error }
        // 已经读过盘，不再提原流失败时的“转成 ISO”。网络等其他错误要补一句是在读蓝光原盘时发生的。
        throw PlaybackError.server(
          (error is DiscError ? "" : "蓝光原盘读取失败，") + read.scope.failureMessage(for: error))
      }
    case .next(var tried):
      // 同一轮恢复中，即便已经切到普通文件，也不能再改播下一张碟。
      let fromDisc = original.versionSource.isBluRayFolder || original.versionSources.contains {
        tried.contains($0.id) && $0.isBluRayFolder
      }
      let next: PlaybackSelection?
      if fromDisc {
        next = try await original.version.selectDiscFallback(on: connection, excluding: tried)
      } else {
        let remaining = PlaybackVersionPolicy.playable(original.versionSources).contains {
          $0.role != .extra && $0.source.versionHint != .extra && !tried.contains($0.source.id)
        }
        next = remaining ? try await connection.selectFallbackVersion(for: original.item, excluding: tried) : nil
      }
      guard let next, tried.insert(next.version.source.id).inserted else {
        throw PlaybackSwitch.Exhausted(reason: reason, count: tried.count)
      }
      selection = next
      // 保留起播请求。即便共用观看记录，另一版本的首段也可能已看完，需要重新选段。
      transition = original.transition.retry(after: original.version, attempted: tried,
        start: original.isIndependentDisc ? .resume(.item) : original.transition.start)
    case .previous(let target):
      if target.disc != nil, target.identity.sourceID.isEmpty {
        return try await PlaybackPlan.discOnly(target.item, on: connection).continuing(original)
          .prepareStream(using: read, for: .restore(target))
      }
      let versions = try await connection.playbackVersions(for: target.item, isPlayback: true)
      selection = try versions.reopen(target.identity)
      transition = .restore(target)
    }
    let plan = PlaybackPlan(connection: connection, selection: selection, episode: original.episode, pick: original.pick)
      .continuing(original)
    return try await plan.prepareStream(using: read, for: transition)
  }

  /// 按集播放（`episode` 不为 nil）时条目信息来自集列表；换版本时由调用方沿用原来的。
  static func prepare(
    _ requested: ServerMediaItem, on connection: any MediaServerConnection, read: PlaybackProgressRead,
    preferredSourceID: String? = nil, episode: QueuedEpisode? = nil, groupEvidence: EpisodeGroupRecovery.Evidence? = nil,
    findDisc: Bool = false
  ) async throws -> PlaybackPlan {
    try groupEvidence?.check()
    let scope = read.scope
    let item = try await scope.run {
      try await playableItem(requested, on: connection, read: read, workTMDBID: episode?.context.tmdbID)
    }
    let versions: PlaybackVersions?
    if findDisc, item.kind == .episode, let emby = connection as? EmbyServerConnection {
      versions = try await emby.versionsAllowingDisc(for: item, discRequested: true, isPlayback: false)
    } else {
      versions = try await connection.playbackVersions(for: item, isPlayback: true)
    }
    let selection: PlaybackSelection
    if let versions {
      selection = try await selectForPlayback(
        from: versions, item: item, on: connection, scope: scope,
        workTMDBID: episode?.context.tmdbID, preferredSourceID: preferredSourceID ?? episode?.discProgram?.sourceID,
        useMemory: episode?.isManualOnly != true)
    } else {
      guard preferredSourceID == nil, episode?.discProgram == nil else { throw DiscError.changed }
      selection = PlaybackPlan.discOnly(item, on: connection).selection
    }
    guard let api = scope.apiService else { throw CancellationError() }
    let manualTitle = episode?.pick?.manualDiscTitle == true
    if manualTitle {
      guard item.kind == .episode, !findDisc, let pick = episode?.pick,
        pick.file == ServerFileRef(server: connection.serverName, itemID: item.id),
        selection.version.uniqueSourceID == pick.sourceID, selection.version.source.isBluRayFolder,
        !selection.version.isExtra else { throw DiscError.changed }
    }
    return PlaybackPlan(
      connection: connection, selection: selection,
      recentAlternative: findDisc || episode?.isManualOnly == true || episode?.pick != nil
        ? nil : versions.flatMap { scope.recentAlternative(for: selection.version, in: $0, on: connection) },
      findDisc: findDisc || manualTitle, searchLibrary: findDisc,
      episode: episode, moviePilot: episode.map { PlaybackMetadataLookup.metadata(for: $0, api: api) }, pick: episode?.pick,
      groupEvidence: groupEvidence)
  }

  /// 手选和有效版本记忆优先。混合普通文件和蓝光时，只有明确的本机续播入口可以换到蓝光。
  static func selectForPlayback(
    from versions: PlaybackVersions, item: ServerMediaItem, on connection: any MediaServerConnection,
    scope: PlaybackScope, workTMDBID: Int?, preferredSourceID: String? = nil, useMemory: Bool = true,
    localDisc: LocalWatchPositions.Context? = nil
  ) async throws -> PlaybackSelection {
    let selected = try selectVersion(from: versions, item: item, server: connection.serverName,
      scope: scope, workTMDBID: workTMDBID, preferredSourceID: preferredSourceID, useMemory: useMemory)
    guard item.kind == .movie, useMemory, preferredSourceID == nil, localDisc != nil || selected.version.choice.reason != .remembered
    else { return selected }
    let context: LocalWatchPositions.Context?
    if let localDisc {
      context = localDisc
    } else {
      guard versions.sources.count > 1, versions.sources.allSatisfy(\.isBluRayFolder) else { return selected }
      context = await DiscWatchProgress.latest(item, on: connection, scope: scope)?.context
    }
    try scope.check()
    guard let context else { return selected }
    guard let id = context.directoryID(in: versions.sources),
      let index = PlaybackVersionPolicy.UniqueIDs(versions.sources)[id],
      versions.sources[index].isDirectlyPlayable, versions.sources[index].versionHint != .extra else {
      if localDisc != nil, let label = context.label, let actual = selected.version.source.discEdition.label,
        selected.version.source.isBluRayFolder, label != actual { throw DiscError.changed }
      return selected
    }
    return try versions.select(.remembered(id))
  }

  /// 整剧已解析到实际单集，多个媒体库副本也已选定本次要试的条目。
  static func selectVersion(
    from versions: PlaybackVersions, item: ServerMediaItem, server: String, scope: PlaybackScope,
    workTMDBID: Int?, preferredSourceID: String? = nil, useMemory: Bool = true
  ) throws -> PlaybackSelection {
    try scope.check()
    let file = ServerFileRef(server: server, itemID: item.id)
    let series = item.kind == .episode
      ? TrackMemoryStore.Identity(item: item, server: server, workTMDBID: workTMDBID) : nil
    let preference = preferredSourceID.map(PlaybackVersionPolicy.Preference.manual)
      ?? (useMemory ? scope.versionStore.preference(for: file, series: series, in: versions.sources) : .automatic)
    return try versions.select(preference)
  }

  /// 面板里一份文件的各个版本、不改选时会播的那个，以及选轨用的设置和记忆，与起播时同一套规则。
  static func fileDetails(
    of item: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope, workTMDBID: Int?,
    originalLanguage: String?,
    useMemory: Bool = true, candidate: EpisodeFileCandidate? = nil, localDisc: LocalWatchPositions.Context? = nil
  ) async throws -> EpisodeFileDetails {
    let server = connection.serverName
    let versions = try await connection.playbackVersions(for: item, isPlayback: false)
    // 中转列版本时已有详情。直连的 PlaybackInfo 只给片源，仅给依赖日期的候选补读单集。
    var detail = versions.detail
    if detail == nil, let candidate, !candidate.confirmed, !candidate.isManualOnly,
      candidate.match?.requiredCardDate != nil || candidate.recoveryDates.needsDetail {
      detail = try await connection.item(id: item.id, timeout: MediaServerHTTP.quickTimeout)
    }
    let reviewed = candidate?.reviewing(detail ?? item)
    let allowsMemory = useMemory && reviewed?.isManualOnly != true
    let selection = try await selectForPlayback(
      from: versions, item: item, on: connection, scope: scope, workTMDBID: workTMDBID, useMemory: allowsMemory,
      localDisc: localDisc)
    guard let api = scope.apiService else { throw CancellationError() }
    let store = TrackMemoryStore(accountData: api.accountData)
    let identity = TrackMemoryStore.Identity(item: item, server: server, workTMDBID: workTMDBID)
    return EpisodeFileDetails(
      file: ServerFileRef(server: server, itemID: item.id), sources: versions.sources,
      defaultChoice: selection.version.choice, settings: store.settings,
      memory: allowsMemory ? store.memory(for: identity?.key, serverKey: identity?.serverKey) : TrackMemory(),
      originalLanguage: trimmedNonEmpty([originalLanguage]), candidate: reviewed)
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
      let episodes = try await connection.episodes(seriesID: requested.id)
        .continuationItems(using: read, on: connection, workTMDBID: workTMDBID)
      guard let first = PlaybackEpisodeProgress.upNext(in: episodes)?.episode ?? PlaybackEpisodeOrder.firstEpisode(in: episodes)
      else { throw PlaybackError.noEpisodes }
      return first
    case .video, .other:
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

/// 目标段确定后的段内位置。取得实际片长后再裁剪。
enum PlaybackPosition {
  case resume(saved: Double, policy: PlaybackResumePolicy = .standard)
  case carryOver(requested: Double)
  case partSeek(target: Double)
  case interrupted(at: Double)

  /// 短版可能需要从头播放。只有用户确认了新位置，才能替换原来的正片落点。
  var requestedMainPosition: Double? {
    switch self {
    case .resume(let saved, let policy):
      PlaybackResumePolicy.resumePosition(positionSeconds: saved, durationSeconds: nil, policy: policy)
    case .carryOver(let time), .partSeek(let time), .interrupted(let time):
      time
    }
  }

  func position(for duration: Double?) -> Double {
    switch self {
    case .resume(let saved, let policy):
      return PlaybackResumePolicy.resumePosition(positionSeconds: saved, durationSeconds: duration, policy: policy) ?? 0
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
    case .resume(_, let policy):
      return PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration, policy: policy)
    case .carryOver, .partSeek, .interrupted: return position >= duration
    }
  }
}

/// 起点和操作分别决定选段与失败处理。例如从第二段手动换版时，按目标版本的记录续播，
/// 首帧前失败仍要按手动换版回切，不能当成一次新的自动起播。
struct PlaybackTransition {
  enum Operation {
    case item
    case part(PlaybackSwitch.PartStart)
    case version
    case retry(attempted: Set<String>)
    case restore(PlaybackSwitch.ReturnTarget)
    case restart(Restart)
  }

  enum Restart { case sameFile, version }

  let operation: Operation
  let start: PlaybackStart
  var failedAutomaticDisc: String?

  func retry(after version: PlaybackVersion, attempted: Set<String>, start: PlaybackStart) -> Self {
    var result = Self(operation: .retry(attempted: attempted), start: start)
    if case .retry = operation {
      result.failedAutomaticDisc = failedAutomaticDisc
    } else if version.source.isBluRayFolder, version.choice.reason != .manual {
      result.failedAutomaticDisc = version.uniqueSourceID
    }
    return result
  }

  static let resume = Self(operation: .item, start: .resume(.item))

  static func item(_ position: Double) -> Self {
    Self(operation: .item, start: .fixed(.carryOver(requested: position)))
  }

  /// 集列表可能没有分段数，切集时以选定的播放版本为准。
  static func switchingItem(to version: PlaybackVersion, position: Double) -> Self {
    version.item.hasMultipleParts ? .resume : .item(position)
  }

  static func part(_ origin: PlaybackSwitch.PartStart) -> Self {
    let start: PlaybackStart = switch origin {
    case .manual: .resume(.part)
    case .automatic: .fixed(.carryOver(requested: 0))
    case .seek(let time), .chapter(let time): .fixed(.partSeek(target: time.seconds))
    }
    return Self(operation: .part(origin), start: start)
  }

  static func reopen(_ position: PlaybackPosition) -> Self {
    Self(operation: .restart(.sameFile), start: .fixed(position))
  }

  static func restore(_ target: PlaybackSwitch.ReturnTarget) -> Self {
    Self(operation: .restore(target), start: .fixed(.carryOver(requested: target.position)))
  }

  /// 只裁剪交给当前文件的时间。保留原始落点，片长晚到或换回长版时仍能按同一意图决定起点。
  func resolve(in playback: PreparedPlayback) -> (intent: PlaybackPosition, seconds: Double) {
    switch start {
    case .resume:
      let intent = PlaybackPosition.resume(saved: playback.savedPosition, policy: playback.resumePolicy)
      return (intent, intent.position(for: playback.durationSeconds(playerSeconds: nil)))
    case .fixed(let intent):
      if case .restart(.sameFile) = operation { return (intent, intent.position(for: nil)) }
      return (intent, intent.position(for: playback.sourceDuration))
    }
  }
}

enum PlaybackSwitch {
  case item(String, sourceID: String?, position: Double, episode: QueuedEpisode?,
            skippingCredits: Bool = false, libraryEpisode: LibraryQueuedEpisode? = nil)
  case part(String, PartStart)
  /// 从普通版本切回这次播放里播过的蓝光原盘。
  case disc(LinkedDisc)
  case recovery(Recovery, reason: String)
  /// 中断后由用户发起。nil 重取当前文件，指定版本时按手动选版处理。
  case restart(versionID: String?)

  var skipsCredits: Bool {
    if case .item(_, _, _, _, true, _) = self { return true }
    return false
  }

  /// 顺序连播不能跳过下一段的片头，菜单选段沿用该段的续播点，跨段拖动只采用指定的段内时间。
  enum PartStart: Equatable {
    case automatic
    case manual
    /// 拖动和自动生成的时间点只指定段内位置。真实章节还要求片源一致。
    case seek(Duration)
    case chapter(Duration)
  }

  /// 最后一次出画的版本。连续手选还没出画时，位置和实测片长一起保留。
  struct ReturnTarget {
    let item: ServerMediaItem
    let identity: PlaybackVersion.Identity
    let partIndex: Int
    let file: PlaybackVersion.Identity
    let name: String?
    /// 回切恢复原文件的画面，离开花絮时另用正片位置。
    let position: Double
    let mainPosition: Double
    let measurement: PlaybackPart.Measurement?
    var disc: BluRayDisc?
    var discAttempt: DiscAttempt?
  }

  enum Recovery {
    case next(attempted: Set<String>)
    case previous(ReturnTarget)
    indirect case disc(then: Recovery)
    case stop

    /// 后续段禁止自动试其他版本。手动换版失败后恢复原文件由 previous 独立决定。
    static func automatic(for playback: PreparedPlayback, attempted: Set<String> = []) -> Self {
      guard !playback.isAdditionalPart,
        playback.stream.discAttempt == nil || (playback.versionSource.isBluRayFolder && !playback.version.discAlternatives.isSubset(of: attempted))
      else { return .stop }
      // 首段章节也只属于选定的剪辑，不能把章节起点带到备用版本。
      if case .part(.chapter) = playback.transition.operation { return .stop }
      return .next(attempted: attempted.union([playback.versionSource.id]))
    }
  }

  /// 请求发出时冻结起播依据，旧文件最终写回的进度仍在交接时取得。
  struct Origin {
    let playback: PreparedPlayback
    let position: Double
    let retained: Double?
    let restartPosition: PlaybackPosition
    let interruptedAt: Double

    func manualStart(for version: PlaybackVersion, requested: Double) -> PlaybackStart {
      if playback.displayedVersionID == nil, version.identity == playback.version.identity, !version.source.isBluRayFolder {
        return .resume(.item)
      }
      if playback.stream.discAttempt?.independent == true || version.isSeparateDisc && version.source.isBluRayFolder {
        return .resume(.item)
      }
      if playback.isAdditionalPart { return .resume(.item) }
      return .fixed(.carryOver(requested: retained ?? (version.isExtra ? position : requested)))
    }
  }

  struct Exhausted: Error {
    let reason: String
    let count: Int
  }

  var isPartSeek: Bool {
    switch self {
    case .part(_, .seek), .part(_, .chapter): true
    default: false
    }
  }

  var isDiscRecovery: Bool {
    if case .recovery(.disc, _) = self { return true }
    return false
  }

  var isRestart: Bool {
    if case .restart = self { return true }
    return false
  }

  /// 当前段可能有独立的流编号。版本菜单和中断换版都以主条目的版本为准。
  static func alternatives(to playback: PreparedPlayback, excluding versionID: String? = nil) -> [ServerMediaSource] {
    let unique = PlaybackVersionPolicy.UniqueIDs(playback.versionSources)
    return playback.versionSources.filter {
      $0.isDirectlyPlayable && $0.versionHint != .extra && unique[$0.id] != nil
        && $0.id != (versionID ?? playback.displayedVersionID)
    }
  }

  func prepare(
    from origin: Origin, read: PlaybackProgressRead, resolver: EpisodeResolver
  ) async throws -> PreparedPlayback {
    let original = origin.playback
    let connection = original.connection
    do {
      if connection.delegatedAuthorization != nil, !continues(original) {
        return try await resolver.serverPool.withEpisodeConnection(from: connection, policy: .preparation) { _, current in
          try await prepare(from: origin, read: read, resolver: resolver, connection: current)
        }
      }
      return try await prepare(from: origin, read: read, resolver: resolver, connection: connection)
    } catch {
      guard case .item(_, nil, _, let episode?, let skipping, nil) = self,
        let fallback = episode.gapFallback, let context = original.episode?.context else { throw error }
      try PlaybackServerPool.rethrowIfInterrupted(error)
      try read.scope.check()
      let direction: EpisodeNavigator.Direction
      switch fallback {
      case .autoplay: direction = .next
      case .adjacent(let requested, _):
        // 遥控器手动切集时，连接失败和不支持的文件留在当前集，允许重试。
        guard error is EpisodeResolver.StaleQueueItem else { throw error }
        direction = requested
      }
      switch try await resolver.adjacentEpisode(
        direction, from: original, refresh: fallback == .autoplay, includeAbsolute: false) {
      case .play(let entry, _):
        return try await PlaybackSwitch.item(
          entry.item.id, sourceID: nil, position: 0, episode: entry.queued(in: context), skippingCredits: skipping
        ).prepare(from: origin, read: read, resolver: resolver)
      case .stop(let reason):
        throw PlaybackError.episodeUnavailable(reason)
      case .missing, .end:
        throw error
      }
    }
  }

  private func continues(_ original: PreparedPlayback) -> Bool {
    switch self {
    case .item(let id, let sourceID, _, _, _, _): sourceID != nil && id == original.item.id
    case .recovery(.previous(let target), _): target.item.id == original.item.id
    case .part, .disc, .restart, .recovery: true
    }
  }

  /// 正常播放和中断界面改选同一条目的版本，都先按起播时的归属复核最新详情。
  private func versionItem(
    for original: PreparedPlayback, on connection: any MediaServerConnection
  ) async throws -> ServerMediaItem {
    guard let detail = try await connection.item(id: original.item.id, timeout: nil) else { throw PlaybackError.notFound }
    var item = connection.playbackDetail(detail, matching: original.item)
    guard original.item.admitsDetail(item) else { throw PlaybackError.notFound }
    item = item.usingListing(original.item)
    // 同一会话的同一文件已经核对过季归属。换版仍检查最新详情，不重扫原生季。
    item.isActivePlaybackItem = true
    if let current = original.episode, !current.coverage.ids.isEmpty {
      let judgement = EpisodeFileJudgement(
        file: original.item, tmdbEpisodeID: current.episode.tmdbEpisodeID, coverage: current.coverage)
      guard ServerEpisodeIndex.admit(item, as: judgement) == .same else {
        throw PlaybackError.episodeUnavailable("合并文件的季集信息已变化，请回到详情页重新核对")
      }
    } else if original.item.kind == .episode, original.item.episodeTarget == nil, !original.item.hasEpisodeListing {
      guard ServerEpisodeIndex.matchesDirectFile(original.item, item, matchedEpisode: original.episode != nil)
      else { throw PlaybackError.notFound }
    }
    return item
  }

  private func prepare(
    from origin: Origin, read: PlaybackProgressRead, resolver: EpisodeResolver, connection: any MediaServerConnection
  ) async throws -> PreparedPlayback {
    let original = origin.playback
    if original.isManualOnly, !continues(original) { throw PlaybackError.notFound }
    switch self {
    case .restart(let versionID):
      if let versionID {
        guard Self.alternatives(to: original).contains(where: { $0.id == versionID }) else {
          throw PlaybackError.notFound
        }
        let item = original.item.kind == .episode || original.item.kind == .video
          ? try await versionItem(for: original, on: connection) : original.item
        let versions = try await connection.playbackVersions(for: item, isPlayback: true)
        let selection = try versions.select(.manual(versionID))
        let version = selection.version
        guard version.source.id == versionID, version.source.versionHint != .extra, !version.isExtra
        else { throw PlaybackError.notFound }
        let plan = PlaybackPlan(connection: connection, selection: selection, episode: original.episode, pick: original.pick)
          .continuing(original)
        let start = origin.manualStart(for: version, requested: origin.interruptedAt)
        var next = try await plan.prepareStream(using: read, for: .init(operation: .restart(.version), start: start))
        next.item.keepEpisodeIdentity(from: original.item)
        return next
      }
      // 重新请求 PlaybackInfo，使用新的播放会话和地址。后续段必须按自己的文件和流编号取流。
      if let disc = original.stream.primary.payload.disc {
        try await disc.recheck()
        try read.scope.check()
        return PreparedPlayback(connection: connection, stream: original.stream, continuing: original,
          transition: .reopen(origin.restartPosition), read: read)
      }
      let previous = original.isAdditionalPart ? original.stream.version : original.version
      let item = original.isAdditionalPart ? original.stream.item : original.item
      let versions = try await connection.playbackVersions(for: item, isPlayback: true)
      let selection = try versions.reopen(previous.identity)
      let selected = selection.version
      let transition = PlaybackTransition.reopen(origin.restartPosition)
      var stream = try await read.scope.run {
        try await selection.prepareStream(reopening: original.stream.version.identity)
      }
      if let attempt = original.stream.discAttempt { stream.applyDiscFallback(attempt, on: connection) }
      var version = original.isAdditionalPart ? original.version : selected
      version.preference = original.version.preference
      return PreparedPlayback(
        connection: connection, stream: stream, episode: original.episode,
        continuing: original, mainVersion: version, partIndex: original.partIndex, transition: transition, read: read)
    case .recovery(let action, let reason):
      return try await PlaybackPreparation.prepare(origin, recovering: action, reason: reason, read: read)
    case .disc(let link):
      return try await PlaybackPlan.returning(to: link, from: original, using: read)
    case .part(let id, let start):
      return try await original.switchingPart(to: id, start: start, using: read)
    case .item(let id, let sourceID, let position, let episode, _, let library):
      if let library, sourceID == nil {
        guard library.id == id, original.libraryEpisode?.series == library.series else { throw PlaybackError.notFound }
        try resolver.serverPool.checkDestination(library.series.server.destination)
        return try await library.prepare(on: connection, read: read, switchPosition: position)
      }
      var queued = episode.flatMap { requested in
        original.episode.map {
          QueuedEpisode(context: $0.context, episode: requested.episode, seasonEpisodes: requested.seasonEpisodes,
                        discProgram: requested.discProgram, previouslyCovered: requested.previouslyCovered)
        }
      }
      var plan: PlaybackPlan
      if original.item.kind == .video {
        guard let sourceID, id == original.item.id else { throw PlaybackError.notFound }
        let item = try await versionItem(for: original, on: connection)
        plan = try await LibraryVideo.plan(for: item, on: connection, scope: read.scope, preferredSourceID: sourceID)
      } else if let queued, sourceID == nil {
        if let local = connection as? DiscLibraryConnection {
          guard let inventory = local.queue?.inventory, case .playable(let item) = inventory.queueStatus(queued.episode),
            item.id == id else { throw DiscError.changed }
          plan = try await local.plan(for: queued, fromQueue: true)
        } else {
          if let program = queued.discProgram {
            guard program == original.episode?.discProgram, program.itemID == id else { throw DiscError.changed }
          }
          plan = try await resolver.prepareSwitchedEpisode(id, queued, on: connection, gap: episode?.gapFallback)
          plan.fromDiscQueue = true
        }
      } else {
        let item: ServerMediaItem
        if sourceID != nil, id == original.item.id {
          item = try await versionItem(for: original, on: connection)
          queued = original.episode
        } else {
          guard let requested = try await connection.item(id: id, timeout: nil) else { throw PlaybackError.notFound }
          item = requested
        }
        plan = try await PlaybackPreparation.prepare(
          item, on: connection, read: read, preferredSourceID: sourceID, episode: queued)
      }
      let version = plan.selection.version
      let transition: PlaybackTransition
      if sourceID != nil, version.item.id == original.item.id {
        plan = plan.continuing(original)
        transition = .init(operation: .version, start: origin.manualStart(for: version, requested: position))
      } else {
        transition = .switchingItem(to: version, position: position)
      }
      var next = try await plan.prepareStream(using: read, for: transition)
      if case .version = transition.operation {
        next.item.keepEpisodeIdentity(from: original.item)
      }
      return next
    }
  }
}
