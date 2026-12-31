import AetherEngine
import Foundation

nonisolated struct DiscAttempt: Sendable {
  let independent: Bool
  var fallbackReason: DiscError?
  var local: DiscWatchProgress?
  // 原流可以使用独立进度，此时仍有一次从原流恢复到目录的机会。
  var triedDirectory = true

  /// 回退时仍是媒体服务器文件，保留其版本、章节和格式。
  var readsDirectory: Bool { triedDirectory && fallbackReason == nil }
}

/// 这次播放里关联过的原盘。换到普通版本后留着，「版本」菜单还能切回来。
struct LinkedDisc: Sendable {
  let disc: BluRayDisc
  /// 打开原盘时所在的普通版本，切回时照旧关联它。
  let version: PlaybackVersion
}

extension PreparedPlayback {
  /// 正在播的原盘优先，其次是换版前播过的。盘已释放就不能再切回。
  var discForReturn: LinkedDisc? {
    let current = displayedVersionID == nil ? stream.primary.payload.disc.map { LinkedDisc(disc: $0, version: version) } : nil
    return (current ?? linkedDisc).flatMap { $0.disc.revoked ? nil : $0 }
  }

  var displayedVersionName: String? { displayedVersionID == nil ? displayedSource.name : versionSource.name }

  /// 普通文件可以关联一张原盘。原文件的编号仍用于复核和回切，不能在菜单里勾选它。
  var displayedVersionID: String? {
    if stream.discAttempt?.readsDirectory == true, !versionSource.isBluRayFolder { return nil }
    return versionSource.id
  }

  var displayedSource: ServerMediaSource {
    guard stream.discAttempt?.readsDirectory == true else { return stream.source }
    return ServerMediaSource(id: displayedVersionID ?? "", name: "蓝光原盘", container: "bluray")
  }
}

extension PlaybackVersion {
  /// 不同盘和不同剪辑可能共享服务器的主条目进度，不能把它当成所选盘的时间轴。
  var isSeparateDisc: Bool {
    Self.separateDisc(item: item, sources: sources)
  }

  static func separateDisc(item: ServerMediaItem, sources: [ServerMediaSource]) -> Bool {
    guard item.kind == .movie else { return false }
    if sources.isEmpty || item.hasMultipleParts { return true }
    if sources.count == 1 { return false }
    let labels = sources.map(\.discEdition)
    if labels.contains(where: { $0.number != nil || $0.conflict }) { return true }
    if Set(labels.map(\.cut)).count > 1 { return true }
    let seconds = sources.compactMap(\.runtimeSeconds).filter { $0.isFinite && $0 > 0 }
    if let min = seconds.min(), let max = seconds.max(), max > min * 1.05 { return true }
    return sources.contains(where: \.isBluRayFolder) && seconds.count != sources.count
  }
}

extension PlaybackVersion {
  /// 直连使用 Emby 原始会话。MP 允许普通流自建会话号，不能据此认领原盘进度。
  @MainActor func canReportDisc(using reporting: PlaybackReporting) -> Bool {
    guard uniqueSourceID != nil, source.isBluRayFolder, !isSeparateDisc,
      reporting.sessionID?.nilIfBlank != nil, reporting.capabilities.contains(.writesProgress) else { return false }
    switch reporting {
    case .independent: return true
    case .withProgress(let reports):
      return sources.count == 1 && (reports as? MoviePilotServerConnection.ProgressReports)?.hasServerSession == true
        && reports.writeAuthorization != nil
    }
  }
}

extension PreparedStream {
  @MainActor mutating func applyDiscFallback(_ attempt: DiscAttempt, on connection: any MediaServerConnection) {
    let separate = version.source.isBluRayFolder && version.isSeparateDisc && !version.item.hasMultipleParts
    discAttempt = DiscAttempt(independent: attempt.independent || separate || !connection.usesUserData, fallbackReason: attempt.fallbackReason,
      triedDirectory: attempt.triedDirectory)
  }
}

extension DiscError {
  /// 自动换版本和换电影副本沿用同一判断。读盘失败可以尝试原有片源，授权和目标失效则停止。
  nonisolated static func allowsServerFallback(_ error: Error) -> Bool {
    if let reason = error as? DiscError {
      switch reason {
      case .scope, .changed, .seriesUnavailable, .playbackDenied, .fileMismatch, .http(401): return false
      default: return true
      }
    }
    if case APIError.httpStatus(let code, _, _) = error { return code != 401 && code != 403 }
    return transientNetwork(error)
  }
}

extension PlaybackVersion {
  /// 没有兼容流时，只有本人单集详情里唯一的蓝光路径可以替代所选片源。
  var episodeDiscPath: DiscPath? {
    guard item.kind == .episode else { return nil }
    if sources.isEmpty { return item.discMetadata.movieRoots.count == 1 ? item.discMetadata.movieRoots.first : nil }
    return source.isBluRayFolder ? DiscPath.root(source.discHint.path, directory: true) : nil
  }

  /// 分段电影只有首段代表所选版本。分段剧集仍按原文件播放，不能据此推断盘内集号。
  var canRecoverFirstFile: Bool { !item.hasMultipleParts || item.kind == .movie }

  /// 偏好中的旧编号可能已经失效，只有实际命中用户选择才放宽等待时间。
  func boundsDiscLookup(for transition: PlaybackTransition = .resume) -> Bool {
    guard source.isBluRayFolder, choice.reason != .manual, choice.reason != .remembered else { return false }
    if case .retry(let tried) = transition.operation { return !discAlternatives.isSubset(of: tried) }
    return !discAlternatives.isEmpty
  }

  func selectDiscFallback(on connection: any MediaServerConnection, excluding attempted: Set<String>) async throws -> PlaybackSelection? {
    let tried = attempted.union([source.id])
    let editions = sources.filter { tried.contains($0.id) && $0.isBluRayFolder }.map(\.discEdition)
    let choices = discCandidates(matching: editions)
    for allowed in [choices.preferred, choices.all.subtracting(choices.preferred)] where !allowed.isSubset(of: tried) {
      let excluded = tried.union(sources.map(\.id).filter { !allowed.contains($0) })
      guard let next = try await connection.selectFallbackVersion(for: item, excluding: excluded) else { continue }
      let id = next.version.source.id
      guard allowed.contains(id), !tried.contains(id),
        next.version.discCandidates(matching: editions).all.contains(id) else { continue }
      return next
    }
    return nil
  }

  var discAlternatives: Set<String> {
    source.isBluRayFolder ? discCandidates(matching: [source.discEdition]).all.subtracting([source.id]) : []
  }

  /// 盘号限制可用范围。片名里的分卷词和剪辑标记只影响优先级，两个层级都沿用连接的选版顺序。
  private func discCandidates(matching editions: [DiscEdition]) -> (preferred: Set<String>, all: Set<String>) {
    var preferred = Set<String>(), all = Set<String>()
    guard canRecoverFirstFile, !editions.isEmpty else { return (preferred, all) }
    let unique = PlaybackVersionPolicy.UniqueIDs(sources)
    for (_, other, role) in PlaybackVersionPolicy.playable(sources) {
      guard role != .extra, other.versionHint != .extra, unique[other.id] != nil else { continue }
      let edition = other.discEdition
      if let number = edition.number {
        guard !edition.conflict, editions.allSatisfy({ !$0.conflict && $0.number == number }) else { continue }
      }
      let disc = other.isBluRayFolder || ServerMediaSource.discImageFormat(other.container) != nil
      let hint = PlaybackVersionPolicy.Hint(name: other.discHint.rawName ?? other.name, container: other.container,
        path: other.discHint.path, ignoringDisc: disc)
      guard hint != .extra else { continue }
      all.insert(other.id)
      if role == .regular, hint == .ordinary, disc || (!other.isOpticalDisc && other.versionHint == .ordinary),
        !edition.conflict, editions.allSatisfy({ !$0.conflict && $0.cut == edition.cut }) {
        preferred.insert(other.id)
      }
    }
    return (preferred, all)
  }
}

extension PlaybackPlan {
  static func discOnly(_ item: ServerMediaItem, on connection: any MediaServerConnection) -> Self {
    let version = PlaybackVersion(discOnly: item)
    let selection = PlaybackSelection(version: version) { throw DiscError.missing }
    return Self(connection: connection, selection: selection, findDisc: true)
  }

  /// 切回这次播放里播过的原盘，从它自己的进度继续。
  static func returning(to link: LinkedDisc, from original: PreparedPlayback, using read: PlaybackProgressRead) async throws -> PreparedPlayback {
    try await link.disc.recheck()
    let plan = Self(connection: original.connection, selection: PlaybackSelection(version: link.version) { throw DiscError.missing },
      discExpectation: original.discExpectation, episode: original.episode, moviePilot: original.moviePilot,
      workTMDBID: original.workTMDBID)
    var next = try await plan.open(link.disc, read: read, transition: .init(operation: .version, start: .resume(.item)),
      forceIndependent: true)
    next.item.keepEpisodeIdentity(from: original.item)
    return next
  }

  private func reports(for disc: BluRayDisc, version: PlaybackVersion) async throws -> PlaybackReporting? {
    guard !disc.independent, connection.usesUserData, version.uniqueSourceID != nil,
      version.source.isBluRayFolder, !version.isSeparateDisc else { return nil }
    if let seconds = version.source.runtimeSeconds, seconds > 0,
      abs(seconds - disc.main.durationSeconds) > max(10, seconds * 0.02) { return nil }
    if let mp = connection as? MoviePilotServerConnection {
      guard version.sources.count == 1, let api = mp.client.scope.apiService else { return nil }
      do {
        let info = try await mp.client.streamInfo(for: version)
        try mp.client.check()
        return try await MoviePilotServerConnection.Stream(info: info, version: version, client: mp.client, base: api.baseURL)
          .discReporting()
      } catch APIError.httpStatus(501, _, _) {
        return nil
      } catch APIError.httpStatus(404, _, _) {
        // 单流不可用与版本消失都可能是 404，复核本人条目和版本后才允许独立观看。
        try await disc.recheck()
        return nil
      }
    }
    guard let reporting = selection.discReporting, version.canReportDisc(using: reporting) else { return nil }
    return reporting
  }

  /// 读盘失败只决定是否允许回退。服务器文件要在确定续播分段后才能打开。
  enum DiscPreparation {
    case ready(PreparedPlayback)
    case server(DiscAttempt?)
  }

  var resumesLocalDisc: Bool { resumeDirectory || resumeDiscWithOriginal }

  func prepareDiscIfNeeded(using read: PlaybackProgressRead, for transition: PlaybackTransition, recovering: Bool = false) async throws -> DiscPreparation {
    let version = selection.version
    if let local = connection as? DiscLibraryConnection, case .item = transition.operation {
      guard let inventory = fromDiscQueue ? local.queue?.inventory : local.inventory else { throw DiscError.changed }
      let disc = try await read.scope.discPicker.whileReading {
        try await MoviePilotDiscLocator.open(inventory, episode: episode, connection: local, scope: read.scope, fromQueue: fromDiscQueue)
      }
      return .ready(try await open(disc, read: read, transition: transition, forceIndependent: true))
    }
    guard version.item.kind == .movie || version.item.kind == .episode else { return .server(nil) }
    if case .restore(let previous) = transition.operation {
      // 原来播的是普通文件或已回退的同版流，不能趁回切重新找盘。
      guard let disc = previous.disc else { return .server(previous.discAttempt) }
      try await disc.recheck()
      return .ready(try await open(disc, read: read, transition: transition, forceIndependent: previous.discAttempt?.independent == true))
    }
    // 用户明确选回普通文件时只打开这份文件。下次从详情页正常播放仍可使用选盘记忆。
    if !findDisc, !version.source.isBluRayFolder, !fromDiscQueue {
      if selectedServerFile { return .server(nil) }
      if case .manual = version.preference { return .server(nil) }
    }
    let host: DiscPicker.Host = switch transition.operation {
    case .restart: .interruption
    default: .player
    }
    let laterEpisode = episode.map { queued in
      if let first = queued.coverage.firstID, queued.coverage.ids.count > 1 {
        return first != queued.episode.tmdbEpisodeID
      }
      return queued.episode.seasonNumber == version.item.seasonNumber && version.item.episodeNumberEnd != nil
        && queued.episode.episodeNumber != version.item.episodeNumber
    } ?? false
    // 原流优先与进度是否按盘隔离无关。之前已确认的整盘续播仍须打开原时间轴。
    let automatic = !findDisc && !resumesLocalDisc && !laterEpisode && episode?.discProgram == nil
    if !recovering, automatic, version.source.isBluRayFolder, version.source.isDirectlyPlayable,
      version.source.supportsDirectPlay != false, version.item.hasFile {
      if version.isSeparateDisc, !version.item.hasMultipleParts {
        await DiscWatchProgress.checkBinding(on: connection, scope: read.scope)
        try read.scope.check()
      }
      guard read.scope.prefersDisc(version, on: connection) else { return .server(nil) }
    }
    let bounded = automatic && version.boundsDiscLookup(for: transition)
    let mode: DiscInteraction = bounded || fromDiscQueue ? .silent : recovering ? .afterFailure : .normal
    do {
      let load = { @MainActor in
        try await DiscInteraction.$current.withValue(mode) {
          try await self.resolveDisc(version, using: read, for: transition, host: host, recovering: recovering)
        }
      }
      guard version.source.isBluRayFolder || findDisc || resumeDiscWithOriginal else {
        return try await load().map(DiscPreparation.ready) ?? .server(nil)
      }
      let prepared = try await read.scope.discPicker.whileReading {
        guard bounded else { return try await load() }
        let result: Result<PreparedPlayback?, Error>? = await PlaybackMetadataLookup.withinTimeout(.seconds(5)) {
          do { return .success(try await load()) }
          catch { return .failure(error) }
        }
        try read.scope.check()
        guard let result else { throw DiscError.probeTimeout }
        return try result.get()
      }
      return prepared.map(DiscPreparation.ready) ?? .server(nil)
    } catch is CancellationError { throw CancellationError() }
    catch {
      try read.scope.check()
      try connection.validateForReading()
      guard !recovering, !findDisc, episode?.discProgram == nil,
        version.canRecoverFirstFile, version.source.isDirectlyPlayable,
        DiscError.allowsServerFallback(error) else { throw error }
      guard version.source.isBluRayFolder else { return .server(nil) }
      return .server(DiscAttempt(independent: false, fallbackReason: DiscError.sanitized(error)))
    }
  }

  private func resolveDisc(_ version: PlaybackVersion, using read: PlaybackProgressRead,
    for transition: PlaybackTransition, host: DiscPicker.Host, recovering: Bool) async throws -> PreparedPlayback? {
    if version.item.kind == .episode {
      let program = fromDiscQueue ? episode?.discProgram : nil
      if let program, program.itemID != version.item.id || program.sourceID != version.uniqueSourceID
        || !version.source.isBluRayFolder { throw DiscError.changed }
      guard version.source.isBluRayFolder || searchLibrary else { return nil }
      let selected: BluRayDisc?
      do {
        selected = try await VerifiedPlaybackTarget.episodeDisc(version, connection: connection, scope: read.scope,
          queued: episode, host: host, fromQueue: fromDiscQueue, searchLibrary: searchLibrary, inventory: discInventory,
          manualTitle: findDisc && pick?.manualDiscTitle == true)
      } catch is CancellationError { throw CancellationError() }
      catch let miss as DiscLookupMiss {
        if findDisc { throw miss.reason }
        selected = nil
      }
      catch {
        try read.scope.check()
        try connection.validateForReading()
        if recovering || program != nil || findDisc || (error as? DiscError).map({ [.scope, .changed, .seriesUnavailable, .playbackDenied].contains($0) }) == true { throw error }
        if case .episodeUnavailable? = error as? PlaybackError { throw error }
        if case .manual = version.preference { throw DiscError.sanitized(error) }
        return nil
      }
      if let program, selected?.program(for: version) != program { throw DiscError.changed }
      guard let selected else {
        if findDisc { throw DiscError.missing }
        return nil
      }
      return try await open(selected, read: read, transition: transition, forceIndependent: true)
    }
    let disc: BluRayDisc
    do {
      // 普通文件可能关联过用户确认的原盘，先按原片源复核这份书签。
      if resumeDiscWithOriginal, !version.source.isBluRayFolder,
        let remembered = try await VerifiedPlaybackTarget.resolve(version, connection: connection, scope: read.scope,
          explicit: false, pickerHost: host, expected: discExpectation) {
        return try await open(remembered, read: read, transition: transition)
      }
      guard let found = try await VerifiedPlaybackTarget.resolve(
        resumeDiscWithOriginal ? PlaybackVersion(discOnly: version.item) : version,
        connection: connection, scope: read.scope, explicit: findDisc || resumeDiscWithOriginal,
        pickerHost: host, expected: discExpectation, offersOriginal: resumeDiscWithOriginal, searchLibrary: searchLibrary,
        inventory: discInventory)
      else {
        if findDisc { throw DiscError.unavailable }
        if resumeDiscWithOriginal, version.source.isBluRayFolder { throw DiscLookupMiss(reason: .missing) }
        return nil
      }
      disc = found
    } catch let miss as DiscLookupMiss {
      try read.scope.check()
      try connection.validateForReading()
      if recovering, miss.confirmedAbsent, version.choice.reason == .remembered, let id = version.uniqueSourceID {
        read.scope.versionStore.forget(id, for: ServerFileRef(server: connection.serverName, itemID: version.item.id))
      }
      throw miss.reason
    }
    if resumeDiscWithOriginal, version.source.isBluRayFolder {
      // 在电影级重新选过盘，不能挂到原先猜测的版本或其共享进度上。
      var plan = Self.discOnly(version.item, on: connection)
      plan.moviePilot = moviePilot
      plan.workTMDBID = workTMDBID
      return try await plan.open(disc, read: read, transition: transition, forceIndependent: true)
    }
    return try await open(disc, read: read, transition: transition)
  }

  private func open(_ disc: BluRayDisc, read: PlaybackProgressRead, transition: PlaybackTransition,
    forceIndependent: Bool = false) async throws -> PreparedPlayback {
    let version = selection.version
    let reporting = forceIndependent ? nil : try await reports(for: disc, version: version)
    try read.scope.check()
    try connection.validateForReading()
    let stream = PreparedStream(
      discAttempt: DiscAttempt(independent: reporting == nil), version: version,
      reporting: reporting ?? .independent(sessionID: nil, capabilities: []),
      primary: PlaybackRoute(payload: PlaybackPayload(media: .discDirectory(disc)), sourceDescription: "MoviePilot 蓝光原盘"),
      fallbacks: [], progressNotice: reporting == nil ? "本次不保存观看进度" : nil)
    return discPlayback(stream, read: read, transition: transition)
  }

  private func discPlayback(_ stream: PreparedStream, read: PlaybackProgressRead, transition: PlaybackTransition) -> PreparedPlayback {
    var result = PreparedPlayback(connection: connection, stream: stream, episode: episode, moviePilot: moviePilot,
      transition: transition, read: read)
    result.workTMDBID = workTMDBID
    if !result.isTemporary, case .resume = transition.start {
      result.item = read.applying(to: result.item, on: connection, versionItemID: stream.source.itemID)
    }
    return result
  }
}
