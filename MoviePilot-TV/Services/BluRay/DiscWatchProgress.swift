import AetherEngine
import Foundation

extension LocalWatchPositions.Context {
  /// 片源编号可能在重新入库后复用。碟标明确冲突时，只能按唯一碟标找回原盘。
  @MainActor func directoryID(in sources: [ServerMediaSource]) -> String? {
    let ids = PlaybackVersionPolicy.UniqueIDs(sources)
    if let sourceID, let index = ids[sourceID], sources[index].isBluRayFolder,
      label == nil || sources[index].discEdition.label == nil || sources[index].discEdition.label == label {
      return sourceID
    }
    guard let label else { return nil }
    let matching = sources.filter { $0.isBluRayFolder && $0.discEdition.label == label }
    guard matching.count == 1, let source = matching.first, ids[source.id] != nil else { return nil }
    return source.id
  }
}

/// 服务器条目只用于在首页找回入口。最终起点始终由本次重新核实的盘和正片时间轴决定。
nonisolated struct DiscWatchProgress: Sendable {
  let server: String
  let key: String
  let context: LocalWatchPositions.Context
  let bookmarkLanguage: String?
  let resume: Double?
  let updatedAt: Date?
  private var previous: (server: String, key: String)?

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
          binding.status.hasKnownUser else { return nil }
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
    await history(item, on: connection, scope: scope, includeBookmarks: false).latest
  }

  @MainActor static func history(_ item: ServerMediaItem, on connection: any MediaServerConnection,
    scope: PlaybackScope, includeBookmarks: Bool) async -> (latest: LocalWatchPositions.Position?, bookmarks: [MovieFileOption.Bookmark]) {
    guard let identity = identity(of: item), hasHistory(server: connection.serverName, scope: scope) else { return (nil, []) }
    await checkBinding(on: connection, scope: scope)
    guard scope.canContinue, (try? connection.validateForReading()) != nil,
      let store = positions(on: connection, scope: scope) else { return (nil, []) }
    let matches = store.matching(item.id, identity: identity)
    let canRead = scope.apiService?.canOfferDiscSearch == true
    let latest = matches.values.max { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }
    let displayed = latest.flatMap { position in
      (position.context?.discBookmark == nil || canRead) && shouldDisplay(position, for: item) ? position : nil
    }
    guard includeBookmarks, canRead, item.kind == .movie else { return (displayed, []) }
    let bookmarks = matches.compactMap { key, position -> MovieFileOption.Bookmark? in
      guard let data = position.context?.discBookmark,
        let root = DiscHomeBookmark.current(data, key: key, position: position, in: store)?.movieRoot else { return nil }
      return .init(root: root, key: key, state: .init(local: position))
    }
    return (displayed, bookmarks)
  }

  /// 独立盘不能套用电影的共享时钟。同步单盘仅在服务器没有更权威的位置时补本机记录。
  static func shouldDisplay(_ position: LocalWatchPositions.Position, for item: ServerMediaItem) -> Bool {
    if position.context?.independent == true {
      // 同一条目下另一个版本有更新的观看或完播记录时，只让出默认入口，不删除分盘的时间轴。
      let remote = item.watchState
      guard remote.resumes || remote.completed else { return true }
      // MP 中转可能没有观看时间。普通版有进度或已看完时让出默认入口，多碟共享的状态不代表每一盘。
      guard let date = remote.lastPlayedAt else { return !item.discMetadata.hasOrdinarySource }
      return date < (position.updatedAt ?? .distantPast)
    }
    return !item.played && item.resumePositionSeconds == 0
      && (item.lastPlayedAt ?? .distantPast) < (position.updatedAt ?? .distantPast)
  }

  @MainActor static func cards(remote: [MediaServerPlayItem], verified: [ServerMediaItem],
    positions: [LocalWatchPositions.Position], server: String, type: MediaServerType) -> [MediaServerPlayItem] {
    var result = remote
    var used = Set<String>()
    for position in positions {
      guard let context = position.context, context.partition == server, position.fraction != nil,
        let item = verified.first(where: { $0.kind == .movie && $0.id == context.itemID && identity(of: $0) == context.identity }),
        let title = item.name?.nilIfBlank, shouldDisplay(position, for: item), used.insert(item.id).inserted else { continue }
      merge(position, into: &result, type: type, preferRemote: item.lastPlayedAt == nil && item.discMetadata.hasOrdinarySource,
        fallback: MediaServerPlayItem(id: item.id, title: title, type: "电影", server_type: type,
          item_id: FlexibleString(item.id), item_type: "Movie"))
    }
    return result
  }

  /// 已有卡片保留服务器返回的字段、顺序和焦点身份。进度同步的版本始终优先用服务器的续播点。
  @MainActor static func merge(_ position: LocalWatchPositions.Position, into cards: inout [MediaServerPlayItem],
    type: MediaServerType, preferRemote: Bool = false, fallback: @autoclosure () -> MediaServerPlayItem) {
    guard let context = position.context, let fraction = position.fraction else { return }
    let index = cards.firstIndex { $0.playbackItemID(for: type) == context.itemID }
    var card = index.map { cards[$0] } ?? fallback()
    guard card.playbackKind == .movie else { return }
    if index != nil, card.localDisc != nil || ((card.percent ?? 0) > 0 && (context.independent != true || preferRemote)) {
      return
    }
    card.percent = fraction * 100
    card.localDisc = context
    if let index { cards[index] = card }
    else if !cards.contains(where: { $0.id == card.id }) { cards.append(card) }
  }

  @MainActor static func make(for stream: PreparedStream, on connection: any MediaServerConnection,
    scope: PlaybackScope, episode: QueuedEpisode?, originalLanguage: String?) -> Self? {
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
    var position = store.all[key]
    var bookmark: DiscHomeBookmark?
    var migration: (store: LocalWatchPositions, key: String, position: LocalWatchPositions.Position)?
    if let local = connection as? DiscLibraryConnection, let disc = stream.primary.payload.disc,
      let work = local.inventory?.work, let entry = local.selected, let playlist = disc.main.playlist?.nilIfBlank {
      bookmark = DiscHomeBookmark(work: work, entry: entry, playlist: playlist, timeline: disc.timeline,
        source: local.source, poster: local.poster, backdrop: local.backdrop, originalLanguage: originalLanguage,
        queued: episode, verifiedRange: disc.episodeRange)
    } else if let disc = stream.primary.payload.disc, let (work, entry) = disc.selectedMovie,
      let playlist = disc.main.playlist?.nilIfBlank {
      bookmark = DiscHomeBookmark(work: work, entry: entry, playlist: playlist, timeline: disc.timeline,
        source: nil, poster: nil, backdrop: nil, originalLanguage: originalLanguage, queued: nil, verifiedRange: nil)
      // 旧版本按纯本地原盘保存。仅认同一作品、同一盘指纹及播放列表，首次成功写入时一并迁移。
      if let local = try? DiscLibraryConnection(scope: scope),
        let prior = positions(on: local, scope: scope), let identity = Self.identity(of: work.item(for: nil)) {
        let oldKey = LibraryRecognitionHistory.digest([identity, "playlist", disc.timeline])
        if let old = prior.all[oldKey], old.context?.identity == identity {
          migration = (prior, oldKey, old)
        }
      }
    }
    bookmark?.restoreLanguage(from: position, key: key, in: store)
    if let migration {
      bookmark?.restoreLanguage(from: migration.position, key: migration.key, in: migration.store)
    }
    context.discBookmark = try? bookmark?.sealed(in: store, key: key)
    var previous: (server: String, key: String)?
    if context.discBookmark != nil, let migration {
      previous = (migration.store.server, migration.key)
      if position == nil || (migration.position.updatedAt ?? .distantPast) > (position?.updatedAt ?? .distantPast) {
        position = migration.position
      }
    }
    return Self(server: store.server, key: key, context: context, bookmarkLanguage: bookmark?.originalLanguage,
      resume: position?.seconds, updatedAt: position?.updatedAt, previous: previous)
  }

  @MainActor func save(_ position: Double, duration: Double?, on connection: any MediaServerConnection, scope: PlaybackScope) {
    guard scope.canContinue, (try? connection.validateForReading()) != nil,
      let store = Self.positions(on: connection, scope: scope), store.server == server else { return }
    let progress = WatchProgress(itemID: key,
      completed: PlaybackResumePolicy.isCompleted(positionSeconds: position, durationSeconds: duration),
      positionSeconds: position, durationSeconds: duration, playedAt: Date())
    if !store.record(progress, context: context, replacing: previous) { Logger.warning("[Playback] 本机未能保存蓝光续播位置") }
  }
}
