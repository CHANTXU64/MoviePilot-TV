import AetherEngine
import Foundation

extension LocalWatchPositions.Context {
  /// 无片源编号的旧书签只能用唯一碟标恢复。普通文件的关联原盘由选盘记忆核实。
  @MainActor func matchesDirectory(_ version: PlaybackVersion) -> Bool {
    guard version.source.isBluRayFolder else { return false }
    if let sourceID { return version.uniqueSourceID == sourceID }
    guard let label, version.source.discEdition.label == label else { return false }
    return version.sources.filter { $0.isBluRayFolder && $0.discEdition.label == label }.count == 1
  }
}

/// 服务器条目只用于在首页找回入口。最终起点始终由本次重新核实的盘和正片时间轴决定。
nonisolated struct DiscWatchProgress: Sendable {
  let server: String
  let key: String
  let context: LocalWatchPositions.Context
  let resume: Double?
  let updatedAt: Date?

  @MainActor private static func prefix(_ name: String) -> String {
    "bdmv." + LibraryRecognitionHistory.digest([name]) + "."
  }

  @MainActor static func hasHistory(server: String, scope: PlaybackScope) -> Bool {
    guard let account = scope.apiService?.accountData else { return false }
    return LocalWatchPositions.contains(serverPrefix: prefix(server), account: account)
  }

  @MainActor static func checkBinding(on connection: any MediaServerConnection, scope: PlaybackScope) async {
    guard let mp = connection as? MoviePilotServerConnection, mp.client.requiresPersonalBinding,
      scope.binding(for: mp.client.server).needsCheck(after: scope.returnedToForegroundAt) else { return }
    _ = await scope.personalBindingStatus(for: mp.client.server)
  }

  @MainActor static func positions(on connection: any MediaServerConnection, scope: PlaybackScope) -> LocalWatchPositions? {
    guard let api = scope.apiService, let account = api.discAccount else { return nil }
    let identity = connection.reportingIdentity
    let instance = connection.serverID?.nilIfBlank.map { "id." + $0 } ?? "url." + identity.server.absoluteString
    var fields = ["bdmv", account, connection.serverName, instance, identity.userID]
    if let mp = connection as? MoviePilotServerConnection {
      fields += ["mp", mp.client.server.type.lowercased()]
      if mp.client.requiresPersonalBinding {
        let state = scope.binding(for: mp.client.server)
        guard state.checked(since: scope.returnedToForegroundAt), state.loss == nil,
          let binding = scope.latestBinding(for: connection.serverName), binding.isReadable,
          binding.status == .bound || binding.status == .unbound else { return nil }
        fields += [binding.status.rawValue, binding.remote_username ?? "", String(binding.updated_at ?? 0)]
      }
    }
    return LocalWatchPositions(account: api.accountData, server: prefix(connection.serverName) + LibraryRecognitionHistory.digest(fields))
  }

  @MainActor static func identity(of item: ServerMediaItem) -> String? {
    if item.kind == .episode, let series = item.seriesID?.nilIfBlank {
      if let id = item.externalID(for: "tmdb") {
        return LibraryRecognitionHistory.digest(["episode", series, item.id, id])
      }
      guard let season = item.seasonNumber, let number = item.episodeNumber, !item.id.isEmpty else { return nil }
      return LibraryRecognitionHistory.digest(["episode", series, item.id, "number", String(season), String(number)])
    }
    guard item.kind == .movie, !item.discMetadata.denied, let ids = item.discMetadata.identities(item.externalIDs) else { return nil }
    var fields = [item.id]
    for key in ids.keys.sorted() { fields += [key, ids[key] ?? ""] }
    if ids.isEmpty { fields += [item.name ?? "", item.discMetadata.year ?? ""] }
    return LibraryRecognitionHistory.digest(fields)
  }

  @MainActor static func latest(_ item: ServerMediaItem, on connection: any MediaServerConnection,
    scope: PlaybackScope) async -> LocalWatchPositions.Position? {
    guard let identity = identity(of: item), hasHistory(server: connection.serverName, scope: scope) else { return nil }
    await checkBinding(on: connection, scope: scope)
    guard scope.canContinue, (try? connection.validateForReading()) != nil else { return nil }
    guard let position = positions(on: connection, scope: scope)?.latest(for: item.id, identity: identity),
      shouldDisplay(position, for: item), !undatedOrdinaryResume(item) else { return nil }
    return position
  }

  private static func undatedOrdinaryResume(_ item: ServerMediaItem) -> Bool {
    item.discMetadata.hasOrdinarySource && item.watchState.lastPlayedAt == nil && item.watchState.resumes
  }

  /// 独立盘不能套用电影的共享时钟。同步单盘仅在服务器没有更权威的位置时补本机记录。
  static func shouldDisplay(_ position: LocalWatchPositions.Position, for item: ServerMediaItem) -> Bool {
    if position.context?.independent == true {
      // 同一条目下另一个版本有更新的观看或完播记录时，只让出默认入口，不删除分盘的时间轴。
      let remote = item.watchState
      if remote.resumes || remote.completed, let date = remote.lastPlayedAt, date >= (position.updatedAt ?? .distantPast) {
        return false
      }
      return true
    }
    return !item.played && item.resumePositionSeconds == 0
      && (item.lastPlayedAt ?? .distantPast) < (position.updatedAt ?? .distantPast)
  }

  @MainActor static func cards(remote: [MediaServerPlayItem], verified: [ServerMediaItem],
    positions: [LocalWatchPositions.Position], server: String, type: MediaServerType) -> [MediaServerPlayItem] {
    var result = remote
    var used = Set<String>()
    for position in positions {
      guard let context = position.context, context.partition == server, let fraction = position.fraction,
        let item = verified.first(where: { $0.kind == .movie && $0.id == context.itemID && identity(of: $0) == context.identity }),
        let title = item.name?.nilIfBlank, shouldDisplay(position, for: item), used.insert(item.id).inserted else { continue }
      let index = result.firstIndex { $0.playbackKind == .movie && $0.playbackItemID(for: type) == item.id }
      let original = index.map { result[$0] }
      if let original, original.localDisc == nil {
        if undatedOrdinaryResume(item) { continue }
        if (original.percent ?? 0) > 0, context.independent != true || item.lastPlayedAt == nil { continue }
      }
      var card = MediaServerPlayItem(id: original?.raw_id?.value ?? item.id, title: title,
        subtitle: original?.subtitle, type: "电影", image: original?.image, link: original?.link,
        use_cookies: original?.use_cookies, server_type: type, percent: fraction * 100,
        item_id: FlexibleString(item.id), item_type: "Movie", server_id: original?.server_id)
      card.localDisc = context
      if let index { result[index] = card }
      else if !result.contains(where: { $0.id == card.id }) { result.append(card) }
    }
    return result
  }

  @MainActor static func make(for stream: PreparedStream, on connection: any MediaServerConnection,
    scope: PlaybackScope, episode: QueuedEpisode? = nil) -> Self? {
    guard let attempt = stream.discAttempt, !stream.isExtra, let identity = identity(of: stream.item),
      let store = positions(on: connection, scope: scope) else { return nil }
    let key: String
    let label: String?
    if let disc = stream.primary.payload.disc {
      key = LibraryRecognitionHistory.digest([identity, "playlist", disc.timeline])
      label = disc.edition.label
    } else {
      // 原通道可能只是其中一段。片源回退的时间轴绝不和整盘合并。
      guard !attempt.readsDirectory, attempt.independent, let sourceID = stream.version.uniqueSourceID,
        stream.source.isBluRayFolder else { return nil }
      key = LibraryRecognitionHistory.digest([identity, "file", sourceID,
        DiscMemory.editionKey(for: stream.source, additionalIDs: [:])])
      label = stream.source.discEdition.label
    }
    let source = stream.version.source.isBluRayFolder ? stream.version.uniqueSourceID : nil
    var context = LocalWatchPositions.Context(itemID: stream.item.id, identity: identity,
      sourceID: source, label: label ?? stream.source.discEdition.label, title: stream.item.name,
      partition: store.server, independent: attempt.independent, readsDirectory: attempt.readsDirectory)
    if let local = connection as? DiscLibraryConnection, let disc = stream.primary.payload.disc,
      let work = local.inventory?.work, let entry = local.selected, let playlist = disc.main.playlist?.nilIfBlank {
      let bookmark = DiscHomeBookmark(work: work, entry: entry, playlist: playlist, timeline: disc.timeline,
        source: local.source, poster: local.poster, backdrop: local.backdrop, queued: episode,
        verifiedRange: disc.episodeRange)
      context.discBookmark = try? bookmark.sealed(in: store, key: key)
    }
    let position = store.all[key]
    return Self(server: store.server, key: key, context: context, resume: position?.seconds, updatedAt: position?.updatedAt)
  }

  @MainActor func save(_ position: Double, duration: Double?, on connection: any MediaServerConnection, scope: PlaybackScope) {
    guard scope.canContinue, (try? connection.validateForReading()) != nil,
      let store = Self.positions(on: connection, scope: scope), store.server == server else { return }
    let progress = WatchProgress(itemID: key,
      completed: PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration),
      positionSeconds: position, durationSeconds: duration, playedAt: Date())
    if !store.record(progress, context: context) { Logger.warning("[Playback] 本机未能保存蓝光续播位置") }
  }
}
