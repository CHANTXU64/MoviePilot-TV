import Foundation

/// TV 按服务器和条目共享收藏状态。MP 可以为同一个 Plex 条目保存两种收藏编号。
nonisolated struct FavoriteTarget: Hashable, Codable, Sendable {
  let server: String
  let itemID: String
  let serverType: MediaServerType?
  /// MP 的收藏键只有配置名和条目编号。目录里的实例仅用于本次会话的归属核对。
  private(set) var destination: PlaybackServer.Destination?
  private enum CodingKeys: String, CodingKey { case server, itemID, serverType }

  /// 面板实际选中的季或文件，供新增收藏和标记观看状态前核对，不参与收藏键和持久化。
  indirect enum ChildCheck: Sendable {
    case season(series: String, number: Int)
    case episode(series: String, judgement: EpisodeFileJudgement)
  }
  var childCheck: ChildCheck?

  struct Key: Hashable, Sendable {
    let server: String
    let itemID: String
  }

  /// 服务器改指其他实例后，即使 MP 收藏键相同，也必须重新加载新实例的按钮。
  struct RequestID: Hashable, Sendable {
    let key: Key
    let destination: PlaybackServer.Destination?
    let type: MediaServerType?
  }

  var key: Key { Key(server: server, itemID: itemID) }
  var requestID: RequestID { RequestID(key: key, destination: destination, type: serverType) }
  static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
  func hash(into hasher: inout Hasher) { hasher.combine(key) }

  var gridID: String { "\(server.utf8.count):\(server)\(itemID)" }
  var isLocal: Bool { server == PlaybackServer.localName }

  /// MP 最近添加和续播用路径，浏览和详情用数字。收藏列表补齐详情后不再保留原始键。
  var plexFavoritePath: String? {
    guard serverType == .plex, let key = MediaServerType.plexRatingKey(itemID) else { return nil }
    return MediaServerType.plexMetadataKey(key)
  }

  /// 卡片只回填当前编号的状态，false 不能排除另一种编号已收藏。
  func cardFlag(_ value: Bool?) -> Bool? {
    value == false && plexFavoritePath != nil ? nil : value
  }

  init?(
    server: String?, itemID: String?, serverType: MediaServerType? = nil,
    destination: PlaybackServer.Destination? = nil
  ) {
    guard let server = server?.nilIfBlank, let id = itemID?.nilIfBlank else { return nil }
    if let serverType, (server == PlaybackServer.localName) != (serverType == .local) { return nil }
    self.server = server
    self.serverType = serverType
    self.destination = destination
    self.itemID = serverType?.playbackItemID(id) ?? id
  }

  init?(_ item: MediaServerItemRef?, in catalog: PlaybackServerCatalog?) {
    guard let item, let server = item.server else { return nil }
    let owner = catalog?.server(named: server)
    let destination: PlaybackServer.Destination?
    if case .server(let original) = item.origin { destination = original }
    else { destination = owner?.destination }
    self.init(server: server, itemID: item.itemID, serverType: owner.map { MediaServerType(rawValue: $0.type.lowercased()) },
      destination: destination)
  }

  func child(_ id: String?) -> FavoriteTarget? {
    FavoriteTarget(server: server, itemID: id, serverType: serverType, destination: destination)
  }

  func bound(to owner: PlaybackServer) -> Self? {
    guard owner.name == server, destination == nil || destination == owner.destination else { return nil }
    let type = MediaServerType(rawValue: owner.type.lowercased())
    guard serverType == nil || type == serverType else { return nil }
    return Self(server: server, itemID: itemID, serverType: type, destination: owner.destination)
  }
}

extension MediaServerPlayItem {
  var favoriteYear: String? {
    if let year = year?.nilIfBlank { return year }
    guard let text = subtitle?.nilIfBlank, text.utf8.count == 4, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return text
  }

  func favoriteTarget(on server: String) -> FavoriteTarget? {
    guard !isCollection, self.server == nil || self.server == server else { return nil }
    return FavoriteTarget(server: server, itemID: item_id?.value.nilIfBlank ?? raw_id?.value, serverType: serverType)
  }
}

nonisolated struct MediaFavorite: Decodable, Identifiable, Equatable, Sendable {
  enum Kind { case movie, video, series, season, episode, other }

  var target: FavoriteTarget
  var serverType: MediaServerType? { target.serverType }
  let useCookies: Bool?
  let link: String?
  private let rawItemType: String?
  var itemType: String? { MediaServerPlayItem.libraryItemType(rawItemType, server: serverType) }
  let mediaType: String?
  let title: String
  /// 本地单集通常给「剧名 · S01E02」，外部库可能只有季集号。
  let subtitle: String?
  let year: String?
  let image: String?
  let playedFlag: Bool?
  var played: Bool { playedFlag == true }
  let unplayedCount: Int?

  var id: String { target.gridID }

  var kind: Kind {
    switch itemType?.lowercased() {
    case "movie": .movie
    case "video" where serverType == .emby || serverType == .jellyfin: .video
    case "series", "show": .series
    case "season": .season
    case "episode": .episode
    default: .other
    }
  }

  private enum CodingKeys: String, CodingKey {
    case server, server_type, id, use_cookies, link, item_id, item_type, type, title, subtitle, year, image, played, unplayed_count
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let server = try container.decodeIfPresent(String.self, forKey: .server)
    let serverType = try container.decodeIfPresent(String.self, forKey: .server_type)?.nilIfBlank
      .map { MediaServerType(rawValue: $0.lowercased()) }
    let itemID = try container.decodeIfPresent(FlexibleString.self, forKey: .item_id)?.value.nilIfBlank
      ?? container.decodeIfPresent(FlexibleString.self, forKey: .id)?.value
    guard let target = FavoriteTarget(server: server, itemID: itemID, serverType: serverType) else {
      throw DecodingError.dataCorruptedError(forKey: .item_id, in: container, debugDescription: "收藏缺少有效的服务器或条目编号")
    }
    self.target = target
    useCookies = (try? container.decodeIfPresent(FlexibleBool.self, forKey: .use_cookies))?.value
    link = try? container.decodeIfPresent(String.self, forKey: .link)
    rawItemType = try container.decodeIfPresent(String.self, forKey: .item_type)
    mediaType = try container.decodeIfPresent(String.self, forKey: .type)
    title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    subtitle = (try? container.decodeIfPresent(String.self, forKey: .subtitle))?.nilIfBlank
    year = (try? container.decodeIfPresent(FlexibleString.self, forKey: .year))?.value.nilIfBlank
    image = (try? container.decodeIfPresent(String.self, forKey: .image))?.nilIfBlank
    // 观看状态只用来画角标，给不出时不画。
    playedFlag = (try? container.decodeIfPresent(FlexibleBool.self, forKey: .played))?.value
    unplayedCount = try? container.decodeIfPresent(Int.self, forKey: .unplayed_count)
  }

  var cardTitle: String {
    guard kind == .episode, let subtitle, subtitle != title else { return title }
    return [subtitle, title.nilIfBlank].compactMap { $0 }.joined(separator: " · ")
  }

  func seasonTitle(seriesName: String?) -> String {
    guard let name = seriesName?.nilIfBlank, !title.hasPrefix(name) else { return title }
    return [name, title.nilIfBlank].compactMap { $0 }.joined(separator: " ")
  }

  var watchText: String? { MediaServerBrowseItem.watchText(played: played, unplayedCount: unplayedCount) }
}

/// MP 汇总列表用 nil 作来源。分服读取时每台服务器独立翻页、结束和前移。
nonisolated struct MediaFavoriteCursor: Equatable, Sendable {
  private var consumed: [String?: Int] = [:]
  private(set) var pageSize: Int?
  private(set) var finished = Set<String?>()

  func page(for server: String?, count: Int) -> Int { consumed[server, default: 0] / count + 1 }

  /// 手动选择时，连空页也会记下已经查询的来源。
  func covers(_ servers: [MediaLibraryServer]) -> Bool {
    servers.allSatisfy { consumed[$0.name] != nil }
  }

  var pagesRead: Int {
    guard let pageSize else { return 1 }
    return max(1, ((consumed.values.max() ?? 0) + pageSize - 1) / pageSize)
  }

  mutating func advance(_ server: String?, count: Int, full: Bool) {
    pageSize = count
    consumed[server] = page(for: server, count: count) * count
    if !full { finished.insert(server) }
  }

  mutating func remove(from server: String?) {
    consumed[server] = max(0, consumed[server, default: 0] - 1)
  }
}

/// 收藏列表的一页。接口不给总数，读满一页就可能还有下一页。
nonisolated struct MediaFavoritePage: Sendable {
  let next: MediaFavoriteCursor
  let items: [MediaFavorite]
  let isFull: Bool
  let requestedAt: ContinuousClock.Instant
}

/// 面板里的单集跟随播放选中的文件。只有没有播放入口时，才用当前季目录单独匹配。
nonisolated struct FavoriteChild: Equatable, Sendable {
  struct Episode: Equatable, Sendable {
    let seriesID: Int
    let id: Int
    let listing: [MoviePilotEpisode]?
    var groupID: String?
    var file: EpisodeFileCandidate?

    var order: [TmdbEpisode]? {
      listing?.map { TmdbEpisode(id: $0.tmdbEpisodeID, episodeNumber: $0.episodeNumber,
        seasonNumber: $0.seasonNumber, name: $0.name, airDate: $0.airDate) }
    }

    @MainActor static func candidates(
      in files: [ServerMediaItem], season: Int, order: [TmdbEpisode], episodeIDs: Set<Int>,
      seriesID: Int, server: PlaybackServer
    ) -> [EpisodeFileCandidate] {
      let index = ServerEpisodeIndex(serverName: server.name, hasSeries: true, episodes: files,
        lists: [.init(episodeGroup: nil, season: season): order], permitsNumberPlayback: true)
      return episodeIDs.sorted().flatMap { index.candidates(for: $0, series: seriesID, on: server) }
    }
  }

  struct GroupSeason: Equatable, Sendable {
    let context: EpisodePlaybackContext
    let count: Int?
  }

  struct Resolved {
    let target: FavoriteTarget
    /// 自定义分季下标明实际收藏的媒体库季，多个分组可以共用一个条目。
    var librarySeason: Int?
  }

  let series: FavoriteTarget
  let season: Int
  var episode: Episode?
  var groupSeason: GroupSeason?

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.series.requestID == rhs.series.requestID && lhs.season == rhs.season
      && lhs.episode == rhs.episode && lhs.groupSeason == rhs.groupSeason
  }

  /// 季面板和剧集栏共用分季映射。剧集组中的序号不能直接当成媒体库季号。
  static func season(
    _ season: TmdbSeason, series: FavoriteTarget?, media: MediaInfo, group: String?, seasons: [TmdbSeason]
  ) -> Self? {
    guard let series, let number = season.subscriptionSeason else { return nil }
    guard let group = group?.nilIfBlank else { return Self(series: series, season: number) }
    let ref = MediaServerItemRef(itemID: series.itemID, server: series.server,
      origin: series.destination.map(LibraryItemOrigin.server) ?? .current)
    guard let context = EpisodePlaybackContext(media: media, episodeGroup: group,
      seasons: seasons.compactMap(\.subscriptionSeason), libraryItem: ref) else { return nil }
    return Self(series: series, season: number, groupSeason: .init(context: context, count: season.episode_count))
  }

  func selecting(_ file: EpisodeFileCandidate?) -> Self {
    var child = self
    child.episode?.file = file
    return child
  }

  /// 重读清单会换掉读取时间、观看进度和核对依据。还是同一份文件时，先留着上次查到的结果，重查完再换。
  func keepsResult(of previous: Self) -> Bool {
    guard let old = previous.episode?.file, let new = episode?.file else { return previous == self }
    return previous.selecting(new) == self && old.sharesTrackDraft(with: new)
  }
}

extension APIService {
  /// v3.4.0 起卡片返回收藏状态。Lite 可以收藏外部条目，内置库仍受标准版门禁控制。
  nonisolated static let favoritesMinimumVersion = "v3.4.0"

  var canUseFavorites: Bool {
    isValid && backendVersion.supportsReading(Self.favoritesMinimumVersion) && playbackAvailability.canBrowseLibraries
  }

  func canFavorite(_ target: FavoriteTarget) -> Bool {
    guard canUseFavorites, usesMediaServer(target.server), !target.isLocal || supportsLocalMediaServer else { return false }
    guard let destination = target.destination else { return true }
    return sessionScope.playbackCoordinator.favoriteCatalog?.server(named: target.server)?.destination == destination
  }

  /// 外部库暂不可用时 MP 仍可返回用户的收藏快照。本地库撤权后不再展示旧内容。
  func canListFavorite(_ target: FavoriteTarget) -> Bool {
    guard canFavorite(target) else { return false }
    return !target.isLocal || sessionScope.playbackCoordinator.favoriteServers.contains { $0.name == target.server }
  }

  private func favoriteData(
    _ path: String, target: FavoriteTarget? = nil, params: [String: String?], selection: MediaServerSelection = .all,
    refresh: Bool = false
  ) async throws -> Data {
    func allowed() -> Bool {
      if let target { return canFavorite(target) }
      return canUseFavorites && selection == accountData.mediaServerSelection
    }
    let data = try await bearerRequest(semantics: refresh ? .freshRead : .read) {
      guard allowed() else { throw CancellationError() }
      var query = params
      if let target { query["server"] = target.server }
      return try self.buildEndpoint(path: path, params: query)
    }
    guard allowed() else { throw CancellationError() }
    return data
  }

  /// 默认由 MP 按收藏时间汇总。手动选择时各服按配置顺序拼接，已读完的来源等下一轮刷新。
  func fetchFavorites(cursor: MediaFavoriteCursor = .init(), count pageSize: Int) async throws -> MediaFavoritePage {
    let coordinator = sessionScope.playbackCoordinator
    let selection = accountData.mediaServerSelection
    let catalog: PlaybackServerCatalog?
    if let current = coordinator.selectedServerCatalog {
      catalog = current
    } else if selection != .all || coordinator.favoriteCatalog != nil {
      catalog = try await coordinator.playbackServerCatalog(waitForConnections: false)
    } else {
      catalog = nil
    }
    let sources: [String?]
    if selection != .all {
      var seen = Set<String>()
      sources = (catalog?.readableServerNames ?? []).filter { selection.contains($0) && seen.insert($0).inserted }
    } else {
      sources = [nil]
    }
    guard selection == accountData.mediaServerSelection else { throw CancellationError() }
    // 按实际可读的来源分配每页条数。翻页中途有来源恢复时，沿用本轮页长，避免错位。
    let count = cursor.pageSize ?? max(1, pageSize / max(1, sources.count))
    let active = sources.filter { !cursor.finished.contains($0) }
    let requestedAt = ContinuousClock.now
    let pages = try await withThrowingTaskGroup(of: (Int, FavoriteBatch).self) { group in
      for (index, server) in active.enumerated() {
        group.addTask {
          let batch = try await self.favoritePage(page: cursor.page(for: server, count: count), count: count,
            server: server, selection: selection, catalog: catalog)
          return (index, batch)
        }
      }
      var batches: [(Int, FavoriteBatch)] = []
      for try await entry in group { batches.append(entry) }
      return batches.sorted { $0.0 < $1.0 }.map(\.1)
    }
    guard !Task.isCancelled, selection == accountData.mediaServerSelection else { throw CancellationError() }
    var next = cursor
    for (server, batch) in zip(active, pages) { next.advance(server, count: count, full: batch.isFull) }
    return MediaFavoritePage(next: next, items: pages.flatMap(\.items),
      isFull: pages.contains(where: \.isFull), requestedAt: requestedAt)
  }

  private typealias FavoriteBatch = (items: [MediaFavorite], isFull: Bool)

  private func favoritePage(
    page: Int, count: Int, server: String?, selection: MediaServerSelection, catalog: PlaybackServerCatalog?
  ) async throws -> FavoriteBatch {
    let data = try await favoriteData("/mediaserver/favorites",
      params: ["page": String(page), "count": String(count), "server": server], selection: selection)
    let entries = try await decodeOrUnwrap([LossyDecodable<MediaFavorite>].self, from: data)
    var seen = Set<FavoriteTarget>()
    let items = try LossyDecodable.validValues(entries).compactMap { entry -> MediaFavorite? in
      guard server == nil || server == entry.target.server else { return nil }
      var item = entry
      if let server = catalog?.server(named: entry.target.server) {
        guard let bound = entry.target.bound(to: server) else { return nil }
        item.target = bound
      }
      return canListFavorite(item.target) && seen.insert(item.target).inserted ? item : nil
    }
    return (items, entries.count >= count)
  }

  func fetchFavoriteStatus(_ target: FavoriteTarget) async throws -> Bool {
    if try await favoriteStatus(target, itemID: target.itemID) { return true }
    guard let path = target.plexFavoritePath else { return false }
    return try await favoriteStatus(target, itemID: path)
  }

  private func favoriteStatus(_ target: FavoriteTarget, itemID: String) async throws -> Bool {
    let data = try await favoriteData(
      "/mediaserver/favorites/status", target: target, params: ["item_id": itemID])
    return try await decodeOrUnwrap(Bool.self, from: data)
  }

  func setFavorite(
    _ favorite: Bool, for target: FavoriteTarget, card: MediaServerPlayItem? = nil,
    beforeWrite: () async throws -> Void
  ) async throws {
    try await withVerifiedMutation(requiring: .mediaFavorite) {
      guard canFavorite(target) else { throw BackendChanged.server }
      var ids = [target.itemID]
      if let path = target.plexFavoritePath {
        // 新增统一用数字，已有路径收藏时不重复添加。取消前先查实两种键，逐个核对写入回执。
        let hasPath = try await favoriteStatus(target, itemID: path)
        if favorite {
          if hasPath {
            // 不新增重复记录，仍须确认面板上选中的季或文件没有变化。
            try await beforeWrite()
            return
          }
        } else {
          let hasNumber = try await favoriteStatus(target, itemID: target.itemID)
          ids = hasNumber ? [target.itemID] : []
          if hasPath { ids.append(path) }
        }
      }
      for id in ids {
        try await beforeWrite()
        try Task.checkCancellation()
        guard canFavorite(target) else { throw BackendChanged.server }
        try await writeFavorite(favorite, for: target, itemID: id, card: card)
      }
    }
  }

  private func writeFavorite(
    _ favorite: Bool, for target: FavoriteTarget, itemID: String, card: MediaServerPlayItem?
  ) async throws {
    struct Request: Encodable {
      let server: String
      let item_id: String
      let favorite: Bool
      let title, server_type, item_type, media_type, year: String?
      let use_cookies: Bool?
    }
    // 卡片已知的标题和类型供外部服务器离线时展示。详情页只传目标，由 MP 补全。
    let snapshot = favorite && !target.isLocal ? card : nil
    func field(_ value: String?, limit: Int) -> String? {
      guard let text = value?.nilIfBlank, text.unicodeScalars.count <= limit else { return nil }
      return text
    }
    let body = try JSONEncoder().encode(Request(
      server: target.server, item_id: itemID, favorite: favorite,
      title: field(snapshot?.title, limit: 500), server_type: field(snapshot?.serverType?.rawValue, limit: 40),
      item_type: field(snapshot?.item_type, limit: 40), media_type: snapshot?.playbackKind == .video ? nil : field(snapshot?.type, limit: 40),
      year: field(snapshot?.favoriteYear, limit: 16), use_cookies: snapshot?.use_cookies?.value))
    let data = try await bearerRequest(
      endpoint: "/mediaserver/favorite", semantics: .mutation(method: "POST"), body: body,
      requiring: .mediaFavorite)
    let response = try JSONDecoder().decode(ApiResponse<Bool>.self, from: data)
    if response.success == false {
      throw APIError.serverMessage(response.localizedMessage ?? (favorite ? "收藏失败" : "取消收藏失败"))
    }
    guard response.success == true, response.data == favorite else {
      throw APIError.invalidResponse("收藏操作的回执无法确认")
    }
  }

  func fetchFavoriteSeasons(_ target: FavoriteTarget) async throws -> [Int: String] {
    try await librarySeasonIDs(target) { self.canFavorite(target) }
  }

  /// 收藏和标记整季都必须拿到同一部剧下唯一的季条目。
  func librarySeasonIDs(
    _ target: FavoriteTarget, requiresCompleteCatalog: Bool = false, allowed: () -> Bool
  ) async throws -> [Int: String] {
    struct Season: Decodable {
      let item_id: String
      let season_number: Int
      let item_type, series_id, server, server_type: String?
    }
    let seasonData = try await bearerRequest(semantics: requiresCompleteCatalog ? .freshRead : .read) {
      guard allowed() else { throw CancellationError() }
      return try self.buildEndpoint(path: "/mediaserver/seasons", params: ["server": target.server, "itemid": target.itemID])
    }
    guard allowed() else { throw CancellationError() }
    let rows = try await decodeOrUnwrap([LossyDecodable<Season>].self, from: seasonData)
    let seasons = try LossyDecodable.validValues(rows).filter { row in
      row.season_number >= 0 && row.item_id.nilIfBlank != nil
        && (row.item_type == nil || row.item_type?.lowercased() == "season")
        && (row.server == nil || row.server == target.server)
        && (row.server_type == nil || row.server_type?.lowercased() == target.serverType?.rawValue)
        && (row.series_id == nil || target.child(row.series_id) == target)
    }
    let grouped = Dictionary(grouping: seasons, by: \.season_number)
    let ids = grouped.compactMapValues { rows in
      let ids = Set(rows.compactMap { target.child($0.item_id)?.itemID })
      return ids.count == 1 ? ids.first : nil
    }
    // 查某一季可以忽略其他坏项。决定是否标记整剧时，缺项和冲突都不能当成该季不存在。
    if requiresCompleteCatalog {
      guard seasons.count == rows.count, ids.count == grouped.count,
        Set(ids.values).count == ids.count, !ids.values.contains(target.itemID)
      else { throw APIError.requestRejected("媒体库分季信息不完整或有冲突，无法确认标记范围") }
    }
    return ids
  }

  func fetchFavoriteEpisodes(
    _ series: FavoriteTarget, season: Int, on server: PlaybackServer
  ) async throws -> [ServerMediaItem] {
    try await libraryEpisodes(series, season: season, on: server) { self.canFavorite(series) }
  }

  func libraryEpisodes(
    _ series: FavoriteTarget, season: Int, on server: PlaybackServer, allowed: () -> Bool
  ) async throws -> [ServerMediaItem] {
    let data = try await bearerRequest {
      guard allowed() else { throw CancellationError() }
      return try self.buildEndpoint(path: "/mediaserver/season-episodes",
        params: ["server": series.server, "itemid": series.itemID, "season": String(season)])
    }
    guard allowed() else { throw CancellationError() }
    let rows = try await decodeOrUnwrap([MoviePilotMediaItem].self, from: data)
    return try rows.map { row in
      let entry = row.normalized(for: server)
      guard entry.belongs(to: server), var item = entry.item(seriesID: series.itemID, season: season),
        item.kind == .episode, item.seriesID == series.itemID, item.seasonNumber == season
      else { throw APIError.invalidResponse("单集与媒体库剧集不符") }
      item.episodeListingReadAt = Date()
      return item
    }
  }

  /// 收藏的单季、单集在媒体库里的详情，用来找到它属于哪部剧。
  func fetchFavoriteDetail(_ target: FavoriteTarget) async throws -> MoviePilotMediaItem {
    guard let server = sessionScope.playbackCoordinator.favoriteCatalog?.server(named: target.server),
      let bound = target.bound(to: server), canListFavorite(bound) else { throw CancellationError() }
    let item = try await decodeOrUnwrap(
      MoviePilotMediaItem.self, from: favoriteData("/mediaserver/detail", target: bound, params: ["itemid": bound.itemID], refresh: true)
    ).normalized(for: server)
    guard item.belongs(to: server), item.item_id == bound.itemID
    else { throw APIError.invalidResponse("媒体库条目与收藏不符") }
    return item
  }
}
