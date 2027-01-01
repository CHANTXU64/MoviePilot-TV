import Foundation
import Observation

nonisolated struct MediaPlayedRequest: Encodable {
  let server, item_id: String
  let played: Bool
}

extension ServerMediaSource {
  /// 中转版本可能共用主条目。已有独立版本但当前归属不明时，不能替用户选回主条目。
  func watchMarkItemID(primary: String, sources: [ServerMediaSource]) -> String? {
    if let id = itemID?.nilIfBlank { return id }
    return sources.allSatisfy { ($0.itemID?.nilIfBlank ?? primary) == primary } ? primary : nil
  }
}

extension EpisodeFileSelection {
  var watchMarkItemID: String? {
    source?.watchMarkItemID(primary: details.file.itemID, sources: details.sources)
  }
}

/// 单次操作只属于一个媒体库条目。多版本可共用一个条目，媒体源 ID 不能代替条目 ID。
nonisolated struct WatchMarkTarget: Equatable {
  typealias Kind = MediaServerPlayItem.PlaybackKind
  /// 首屏保留整剧身份。只有一季时，读取和保存前都要确认媒体库里的实际范围。
  enum SeriesScope: Equatable {
    case whole
    case single(Int)
    case lookup(SessionScope.SeasonQuery, expectsRegularSeason: Bool)
    /// 剧集栏按季号重查。首屏提供的编号仅供首次展示，写入目标由预览冻结。
    case librarySeason(number: Int, initialItemID: String)
  }
  var item: FavoriteTarget
  let kind: Kind
  var seriesScope = SeriesScope.whole
  var primaryItem: String?
  var parent: String?
  var season: Int?
  var episode: Int?
  var tmdbID: Int?
  var expectedWork: LibraryItemExpectation?
  var followsMoviePlayback = false
  var requiresEpisodeID = false
  var continuing = false
  var cardTitle: String?
  var cardYear: String?
  var fromCard = false

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.item.requestID == rhs.item.requestID && lhs.kind == rhs.kind && lhs.parent == rhs.parent
      && lhs.seriesScope == rhs.seriesScope && lhs.followsMoviePlayback == rhs.followsMoviePlayback
      && lhs.primaryItem == rhs.primaryItem && lhs.expectedWork == rhs.expectedWork
      && lhs.season == rhs.season && lhs.episode == rhs.episode && lhs.tmdbID == rhs.tmdbID
      && lhs.requiresEpisodeID == rhs.requiresEpisodeID && lhs.continuing == rhs.continuing
      && lhs.fromCard == rhs.fromCard && lhs.cardTitle == rhs.cardTitle && lhs.cardYear == rhs.cardYear
  }

  /// 两种详情页都按播放选择核对电影版本。播放面板已选定具体文件，按该文件标记。
  static func detail(_ item: FavoriteTarget, kind: Kind, media: MediaInfo) -> Self {
    Self(item: item, kind: kind, tmdbID: MediaIdentifier.validNumericIdentifier(media.tmdb_id),
      expectedWork: LibraryItemExpectation(media: media), followsMoviePlayback: kind == .movie)
  }

  static func file(
    _ ref: ServerFileRef, destination: PlaybackServer.Destination, versionItemID: String, media: MediaInfo
  ) -> Self? {
    guard let item = FavoriteTarget(server: ref.server, itemID: versionItemID,
      destination: destination) else { return nil }
    return Self(item: item, kind: .movie, primaryItem: ref.itemID, tmdbID: MediaIdentifier.validNumericIdentifier(media.tmdb_id),
      expectedWork: LibraryItemExpectation(media: media))
  }

  static func episode(_ file: EpisodeFileCandidate, versionItemID: String?) -> Self? {
    guard !file.isManualOnly, file.coverage.count <= 1,
      let owner = file.ownerID,
      let item = FavoriteTarget(server: file.id.server, itemID: versionItemID?.nilIfBlank ?? file.id.itemID,
        destination: file.destination) else { return nil }
    if !file.confirmed {
      guard let match = file.match, match.permitsNumberPlayback, match.episodeGroup == nil,
        match.hasNoContraryEvidence, !match.numberingConflict, match.season == file.item.seasonNumber,
        match.episode == file.item.episodeNumber else { return nil }
    }
    return episode(item, parent: owner, recorded: file.item, expectedID: file.episode, primaryItem: file.id.itemID)
  }

  /// 关闭内置播放时沿用季目录中核实的原条目，不能把第一次读取到的详情当成用户的选择。
  static func child(_ child: FavoriteChild, resolved: FavoriteChild.Resolved) -> Self? {
    guard let episode = child.episode else {
      if child.groupSeason != nil && resolved.librarySeason == nil { return nil }
      return Self(item: resolved.target, kind: .season, parent: child.series.itemID,
        season: resolved.librarySeason ?? child.season)
    }
    guard case .episode(let parent, let judgement) = resolved.target.childCheck,
      let recorded = judgement.file, let id = judgement.tmdbEpisodeID, judgement.coverage.ids.count <= 1,
      id == episode.id, resolved.target.server == child.series.server,
      parent == (resolved.target.serverType?.playbackItemID(child.series.itemID) ?? child.series.itemID)
    else { return nil }
    return Self.episode(resolved.target, parent: parent, recorded: recorded, expectedID: id)
  }

  static func libraryEpisode(_ item: FavoriteTarget, file: ServerMediaItem, versionItemID: String? = nil) -> Self? {
    guard file.id == item.itemID, file.kind == .episode else { return nil }
    // 独立版本不一定出现在集目录中。按目录文件核对集号，按选中版本读写观看状态。
    guard let selected = item.child(versionItemID ?? file.id) else { return nil }
    return episode(selected, parent: file.seriesID, recorded: file, expectedID: file.tmdbEpisodeID,
      primaryItem: versionItemID == nil ? nil : file.id)
  }

  private static func episode(
    _ item: FavoriteTarget, parent: String?, recorded: ServerMediaItem, expectedID: Int?, primaryItem: String? = nil
  ) -> Self? {
    // MP 详情缺少结束集号，无法确认合并文件仍覆盖所选的集。
    guard recorded.episodeNumberEnd == nil || recorded.episodeNumberEnd == recorded.episodeNumber,
      recorded.tmdbEpisodeID == nil || recorded.tmdbEpisodeID == expectedID,
      recorded.tmdbEpisodeID != nil || (recorded.seasonNumber != nil && recorded.episodeNumber != nil)
    else { return nil }
    return Self(item: item, kind: .episode, primaryItem: primaryItem, parent: parent, season: recorded.seasonNumber,
      episode: recorded.episodeNumber, tmdbID: expectedID, requiresEpisodeID: recorded.tmdbEpisodeID != nil)
  }

  @MainActor static func card(_ card: LibraryCardFocus, continuing: Bool) -> Self? {
    let row = card.item.favoriteSnapshot(continuing: continuing)
    guard let origin = card.origin, row.discHomeCard == nil, row.localDisc == nil,
      row.server == nil || row.server == card.server, let kind = row.playbackKind,
      let item = FavoriteTarget(server: card.server, itemID: row.playbackItemID, serverType: row.serverType,
        destination: origin) else { return nil }
    var target = Self(item: item, kind: kind, parent: row.browseSeriesID, season: row.browseSeason,
      episode: row.browseEpisode, continuing: continuing, cardTitle: row.title.nilIfBlank, fromCard: true)
    if kind == .movie || kind == .series || kind == .video { target.cardYear = row.favoriteYear }
    // Plex 最近添加把季集信息拼在剧名后；浏览接口直接给剧名和结构化编号。
    if row.serverType == .plex, !continuing, row.item_id == nil {
      if kind == .series {
        target.cardTitle = LibraryRecognitionInput(row).title.nilIfBlank
      } else if kind == .season, let match = row.title.wholeMatch(of: /(.+) 第([0-9]+)季/) {
        target.cardTitle = String(match.1)
        target.season = Int(match.2)
      } else if kind == .episode, let match = row.title.wholeMatch(of: /(.+) 第([0-9]+)季 第([0-9]+)集/) {
        target.cardTitle = String(match.1)
        target.season = Int(match.2)
        target.episode = Int(match.3)
      }
    }
    // 首页没有结构化集号。只认 MP 明确给出的 S02E03、S2:3 或 S2:E3，其他格式不推断季集号。
    if kind == .episode, target.season == nil, target.episode == nil,
      let numbers = row.subtitle?.firstMatch(of: /(?:^| · )S([0-9]+)(?:E|:E?)([0-9]+)(?:$| - )/) {
      target.season = Int(numbers.1)
      target.episode = Int(numbers.2)
    }
    return target
  }
}

/// 写入前复核同一条目、观看状态和成员绑定。
nonisolated struct WatchMarkPreview: Equatable {
  struct Detail: Decodable, Equatable {
    let item_id, item_type, title: String
    let played: Bool?
    let server, server_type, series_id, season_id, series_name: String?
    let tmdb_id, imdb_id, douban_id, tvdb_id: String?
    let season_number, episode_number, episode_count, unplayed_count: Int?
    let resume_position_ms: Double?
    let year: FlexibleString?

    /// 同播放入口一样优先核对作品主身份。缺少主身份时仍须排除其他来源的反证。
    func matchesWork(_ expected: LibraryItemExpectation) -> Bool {
      let ids = ["tmdb": tmdb_id, "imdb": imdb_id, "douban": douban_id, "tvdb": tvdb_id]
      let item = ServerMediaItem(id: item_id, kind: kind == .movie ? .movie : .series,
        externalIDs: ExternalMediaID.normalizedTable(ids.compactMapValues { $0 }))
      return expected.accepts(item, strict: false)
    }

    func matchesCard(_ target: WatchMarkTarget) -> Bool {
      guard target.fromCard else { return true }
      if let expected = target.cardYear, let actual = year?.value.nilIfBlank, expected != actual { return false }
      guard let listed = target.cardTitle, listed != "None", let name = title.nilIfBlank else { return true }
      if kind == .movie || kind == .series || kind == .video { return name == listed }
      // 卡片可能显示剧名或单集名，缺少可比剧名时只核对结构化编号。
      guard let series = series_name?.nilIfBlank else { return true }
      return listed == name || listed == series
    }

    var kind: WatchMarkTarget.Kind? {
      switch item_type.lowercased() {
      case "movie": .movie
      case "video": .video
      case "series", "show": .series
      case "season": .season
      case "episode": .episode
      default: nil
      }
    }
  }

  let target: WatchMarkTarget
  /// 核对后的写入编号。电影的默认版本、剧集的唯一一季可能拥有独立条目。
  let itemID: String
  let detail: Detail
  let account: EmbyAccountBinding?
  var separateSeason: WatchMarkTarget?

  var change: WatchStateChange {
    let ids = [itemID, target.item.itemID, target.primaryItem, detail.series_id, detail.season_id, target.parent].compactMap { $0 }
    let workID = detail.kind == .movie || detail.kind == .series ? target.tmdbID : nil
    return WatchStateChange(tmdbID: workID, itemIDs: Set(ids.map { target.item.serverType?.playbackItemID($0) ?? $0 }),
      serverName: target.item.server)
  }
}

extension APIService {
  var canUseWatchMarks: Bool {
    isValid && backendVersion.confirmedSupports(ManualWatchMarks.minimumVersion) && playbackAvailability.canReadMediaRows
  }
}

/// 手动操作始终走 MP 的成员接口。服务器、账号或条目有变化时只能重新选择。
@MainActor @Observable
final class ManualWatchMarks {
  nonisolated deinit {}
  nonisolated static let minimumVersion = "v3.2.16"
  @ObservationIgnored private weak var api: APIService?
  @ObservationIgnored private let session: APIServiceSessionSnapshot
  private var pending = Set<FavoriteTarget.RequestID>()

  init(api: APIService) {
    self.api = api
    session = api.sessionSnapshot()
  }

  /// 服务器目录、版本确认和本地库权限由会话维护，面板可以独立观察它们。
  private var availableService: APIService? {
    access(keyPath: \.availableService)
    return api
  }

  func availabilityChanged() {
    withMutation(keyPath: \.availableService) {}
  }

  var coordinator: PlaybackCoordinator? {
    guard let api, api.isSessionUnchanged(from: session) else { return nil }
    return api.sessionScope.playbackCoordinator
  }

  func bound(_ target: WatchMarkTarget?) -> WatchMarkTarget? {
    // v3.3.0 之前 /playing 按 MP 用户名查续播，/played 却写绑定账号。
    guard let target, let api = availableService, api.canUseWatchMarks,
      !target.continuing || api.backendVersion.confirmedSupports("v3.3.0"),
      let catalog = coordinator?.favoriteCatalog, catalog.enabledServerNames.filter({ $0 == target.item.server }).count == 1,
      let server = catalog.server(named: target.item.server), server.isEnabled,
      let item = target.item.bound(to: server), let type = item.serverType,
      [.emby, .jellyfin, .plex, .local].contains(type),
      !item.isLocal || (api.supportsLocalMediaServer && api.backendVersion.confirmedSupports(APIService.localMediaServerMinimumVersion)),
      item.itemID.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil,
      type != .plex || MediaServerType.plexRatingKey(item.itemID) != nil
    else { return nil }
    var bound = target
    bound.item = item
    bound.parent = target.parent.map(server.playbackItemID)
    return bound
  }

  func isSaving(_ target: WatchMarkTarget) -> Bool { pending.contains(target.item.requestID) }

  private func account(_ item: FavoriteTarget, api: APIService) async throws -> EmbyAccountBinding? {
    guard !item.isLocal else { return nil }
    let rows = try await api.fetchMediaServerBindings().filter { $0.server == item.server }
    guard rows.count == 1, let row = rows.first, row.serverType == item.serverType?.rawValue,
      row.binding.status == .bound, row.binding.isReadable else {
      throw APIError.requestRejected("请先在 MoviePilot 中绑定或重新绑定“\(item.server)”的个人账号")
    }
    return row.binding
  }

  /// 旧版 MP 无收藏接口。停用播放后，只为打开的单集读取当前季，不能替用户在多份文件中任选。
  func resolveWithoutFavorites(_ child: FavoriteChild) async -> FavoriteChild.Resolved? {
    guard let episode = child.episode else { return await seasonWithoutFavorites(child) }
    guard let api, !api.canUseFavorites, child.season >= 0, episode.groupID == nil, episode.file == nil,
      let order = episode.order, order.filter({ $0.id == episode.id }).count == 1,
      let series = bound(.init(item: child.series, kind: .series)),
      let server = coordinator?.favoriteCatalog?.server(named: series.item.server),
      let files = try? await api.libraryEpisodes(series.item, season: child.season, on: server,
        allowed: { self.bound(series) == series }), !Task.isCancelled, bound(series) == series
    else { return nil }
    let candidates = FavoriteChild.Episode.candidates(in: files, season: child.season, order: order,
      episodeIDs: [episode.id], seriesID: episode.seriesID, server: server)
    guard candidates.count == 1, let file = candidates.first, WatchMarkTarget.episode(file, versionItemID: nil) != nil,
      var target = series.item.child(file.id.itemID) else { return nil }
    target.childCheck = .episode(series: series.item.itemID, judgement: .init(file: file.item, tmdbEpisodeID: episode.id))
    return .init(target: target)
  }

  func resolveSeason(_ child: FavoriteChild) async -> WatchMarkTarget? {
    guard let api, child.episode == nil, bound(.init(item: child.series, kind: .series)) != nil else { return nil }
    let favorites = api.sessionScope.favorites
    let result = favorites.canPresent(child.series) ? await favorites.resolve(child) : await seasonWithoutFavorites(child)
    guard let result, !Task.isCancelled else { return nil }
    return bound(.child(child, resolved: result))
  }

  /// 媒体库把一季拆成多季，或确实没有对应季时，按整剧标记。目录读取失败不能扩大范围。
  private func resolveScope(
    _ series: WatchMarkTarget, api: APIService, purpose: ReadPurpose
  ) async throws -> (target: WatchMarkTarget, separateSeason: WatchMarkTarget?) {
    func season(_ number: Int, _ id: String) throws -> WatchMarkTarget {
      guard let item = series.item.child(id),
        let target = bound(.init(item: item, kind: .season, parent: series.item.itemID, season: number))
      else { throw APIError.requestRejected("无法核对媒体库季编号，请重新选择") }
      return target
    }
    let number: Int
    switch series.seriesScope {
    case .whole: return (series, nil)
    case .librarySeason(let selected, let initialItemID):
      if purpose == .initialPreview { return (try season(selected, initialItemID), nil) }
      number = selected
    case .single(let season): number = season
    case .lookup(let query, let expectsRegularSeason):
      let catalog = try await api.getMediaSeasons(query: query, forceRefresh: purpose == .retry)
      let seasons = MediaDetailEpisodeSeasons.selectable(catalog)
      guard let first = seasons.first?.subscriptionSeason,
        !expectsRegularSeason || seasons.contains(where: { ($0.season_number ?? 0) > 0 })
      else {
        throw APIError.requestRejected("分季信息不完整，无法确认标记范围")
      }
      guard seasons.count == 1 else { return (series, nil) }
      number = first
    }
    let ids = try await api.librarySeasonIDs(series.item, requiresCompleteCatalog: true) { self.bound(series) == series }
    try Task.checkCancellation()
    guard bound(series) == series else { throw CancellationError() }
    if case .librarySeason = series.seriesScope {
      guard let id = ids[number] else { throw APIError.requestRejected("媒体库分季已变化，请重新选择") }
      return (try season(number, id), nil)
    }
    guard let id = ids[number] else { return (series, nil) }
    if ids.keys.contains(where: { $0 != number && $0 != 0 }) {
      var separate = series
      separate.seriesScope = .librarySeason(number: number, initialItemID: id)
      return (series, separate)
    }
    return (try season(number, id), nil)
  }

  /// 能读分季、尚无收藏入口的 MP 版本也能标记普通季。自定义分季须等完整匹配结果。
  func seasonWithoutFavorites(_ child: FavoriteChild) async -> FavoriteChild.Resolved? {
    guard let api, !api.canUseFavorites, child.episode == nil, child.groupSeason == nil, child.season >= 0,
      let series = bound(.init(item: child.series, kind: .series)) else { return nil }
    let ids = try? await api.librarySeasonIDs(series.item) { self.bound(series) == series }
    guard let item = series.item.child(ids?[child.season]) else { return nil }
    return .init(target: item)
  }

  enum ReadPurpose { case initialPreview, preview, retry, verify }

  func read(_ target: WatchMarkTarget, for purpose: ReadPurpose = .preview) async throws -> WatchMarkPreview {
    guard let api, let target = bound(target), let destination = target.item.destination,
      let coordinator else { throw CancellationError() }
    let item = target.item
    await coordinator.waitForReports(beforeMarking: destination)
    try Task.checkCancellation()
    guard bound(target) == target else { throw CancellationError() }
    // 打开面板时先核对账号；写入前先读条目，最后再核对绑定，避免等待详情期间发生换绑。
    var binding = purpose == .verify ? nil : try await account(item, api: api)
    guard let server = coordinator.favoriteCatalog?.server(named: item.server), bound(target) == target
    else { throw CancellationError() }
    let (resolved, separateSeason) = try await resolveScope(target, api: api, purpose: purpose)
    // 季的外部编号和整剧不同，预览、重试和写入都用父剧详情核对作品身份。
    if target.kind == .series, resolved.kind == .season {
      _ = try await checkedDetail(target, itemID: item.itemID, api: api)
    }
    let itemID: String
    if target.followsMoviePlayback, let work = target.expectedWork {
      itemID = try await coordinator.movieWatchMarkID(item.itemID, on: server, expected: work, tmdbID: target.tmdbID)
      var selected = target
      guard let version = item.child(itemID) else { throw APIError.invalidResponse("未能确认电影版本") }
      selected.item = version
      guard bound(selected) == selected else { throw APIError.requestRejected("无法核对当前电影版本，请重新选择") }
    } else {
      itemID = resolved.item.itemID
    }
    let detail = try await checkedDetail(resolved, itemID: itemID, api: api)
    if detail.kind == .episode, item.serverType == .emby || item.serverType == .jellyfin {
      guard let series = detail.series_id?.nilIfBlank, let season = detail.season_number, season >= 0,
        let number = detail.episode_number, number >= 0 else {
        throw APIError.requestRejected("媒体库缺少剧集或季集编号，无法单独标记")
      }
      try await coordinator.verifySingleEpisode(itemID, on: server, series: series, season: season, number: number,
        allowed: { self.bound(target) == target })
      guard bound(target) == target else { throw CancellationError() }
    }
    if purpose == .verify {
      binding = try await account(item, api: api)
      guard bound(target) == target else { throw CancellationError() }
    }
    return WatchMarkPreview(target: target, itemID: itemID, detail: detail, account: binding, separateSeason: separateSeason)
  }

  private func checkedDetail(
    _ target: WatchMarkTarget, itemID: String, api: APIService
  ) async throws -> WatchMarkPreview.Detail {
    let item = target.item
    let data = try await api.bearerRequest(semantics: .freshRead) {
      guard self.bound(target) == target else { throw CancellationError() }
      return try api.buildEndpoint(path: "/mediaserver/detail", params: ["server": item.server, "itemid": itemID])
    }
    let detail = try await api.decodeOrUnwrap(WatchMarkPreview.Detail.self, from: data)
    try Task.checkCancellation()
    guard bound(target) == target else { throw CancellationError() }
    guard let type = item.serverType, type.playbackItemID(detail.item_id) == itemID,
      detail.server == nil || detail.server == item.server,
      detail.server_type == nil || detail.server_type?.lowercased() == type.rawValue,
      let kind = detail.kind, kind == target.kind || (target.kind == .unspecifiedTV && [.series, .season, .episode].contains(kind)),
      detail.matchesCard(target),
      target.expectedWork.map({ detail.matchesWork($0) }) ?? true,
      target.expectedWork != nil || target.tmdbID == nil || (!target.requiresEpisodeID && detail.tmdb_id?.nilIfBlank == nil)
        || detail.tmdb_id.flatMap(Int.init) == target.tmdbID,
      target.parent == nil || detail.series_id.map(type.playbackItemID) == target.parent,
      target.season == nil || detail.season_number == target.season,
      target.episode == nil || detail.episode_number == target.episode
    else { throw APIError.requestRejected("媒体库条目已变化，请重新选择") }
    return detail
  }

  /// 一次明确的操作只发一次 POST。服务器回执中的 false 表示成功取消已看。
  func save(_ preview: WatchMarkPreview, played: Bool, willSend: @MainActor () throws -> Void = {}) async throws {
    let target = preview.target
    let item = target.item
    guard let api, let coordinator, let destination = item.destination,
      bound(target) == target else { throw CancellationError() }
    // 整剧、整季和单集即使 ID 不同，也会改写同一批集。核对和写入期间不并发修改同一媒体库。
    guard !pending.contains(where: { $0.key.server == item.server }) else {
      throw APIError.requestRejected("该媒体库正在保存观看状态，请稍后再操作")
    }
    pending.insert(item.requestID)
    defer { pending.remove(item.requestID) }
    let requirement = MutationRequirement.watchMark(local: item.isLocal)
    try await api.withVerifiedMutation(requiring: requirement) {
      let fresh = try await self.read(target, for: .verify)
      guard fresh == preview else { throw APIError.requestRejected("账号、条目或观看状态已变化，请重新操作") }
      let body = try JSONEncoder().encode(MediaPlayedRequest(server: item.server, item_id: preview.itemID, played: played))
      var write: UUID?
      defer { if let write { coordinator.finishWatchMark(write) } }
      let data = try await api.bearerRequest(
        semantics: .mutation(method: "POST"), body: body, timeoutInterval: 20, requiring: requirement
      ) {
        guard self.bound(target) == target else { throw CancellationError() }
        guard write == nil else { throw CancellationError() }
        try Task.checkCancellation()
        try willSend()
        write = try coordinator.beginWatchMark(preview.change, on: destination)
        return "/mediaserver/played"
      }
      let result = try JSONDecoder().decode(ApiResponse<Bool>.self, from: data)
      guard result.success == true, result.data == played else {
        throw APIError.invalidResponse("观看状态写入未获确认")
      }
    }
  }
}
