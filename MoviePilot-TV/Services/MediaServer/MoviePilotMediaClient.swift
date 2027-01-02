import Foundation

/// MP 列表和详情共用的字段。列表没有用户最后观看时间和单集外部编号。
nonisolated struct MoviePilotMediaItem: Decodable, Sendable {
  private var isMoviePilotLocal = false
  /// MP 不返回结束集号，合并文件的范围由 `PlaybackItemCache.covering` 补上。
  private var lastEpisode: Int?
  private(set) var item_id, series_id, season_id: String?
  let server: String?
  private(set) var server_type: String?
  let item_type, title: String
  private let isExtra: Bool
  let series_name, overview, premiere_date, official_rating: String?
  let season_number, episode_number, part_count, child_count: Int?
  let rating, duration_ms: Double?
  private(set) var resume_position_ms: Double?
  private(set) var played, can_play: Bool?
  let discMetadata: BluRayMetadata
  let tmdb_id, tvdb_id, imdb_id, douban_id: String?
  private(set) var media_sources: [Source]?
  let poster, backdrop, thumb: String?
  let useCookies: Bool?
  let genres: [String]
  let people: [Credit]

  struct Credit: Decodable, Sendable {
    let name: String
    let type, role, image: String?
  }
  private(set) var chapters: [Chapter]?
  private(set) var parts: [Part]?

  private enum CodingKeys: String, CodingKey {
    case item_id, series_id, season_id, server, server_type, item_type, title, series_name, overview
    case original_title, year, media_source, media_id, extra_type, ExtraType
    case premiere_date, official_rating, season_number, episode_number, part_count, child_count, rating
    case duration_ms, resume_position_ms, played, can_play, tmdb_id, tvdb_id, imdb_id, douban_id
    case media_sources, chapters, parts, poster, backdrop, thumb, use_cookies, genres, people
  }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    // 身份、观看记录和可播性不能因坏值回退成另一条记录。可选展示字段逐项忽略。
    item_id = try fields.decodeIfPresent(String.self, forKey: .item_id)
    series_id = try fields.decodeIfPresent(String.self, forKey: .series_id)
    season_id = try fields.decodeIfPresent(String.self, forKey: .season_id)
    server = try fields.decodeIfPresent(String.self, forKey: .server)
    server_type = try fields.decodeIfPresent(String.self, forKey: .server_type)
    isExtra = [CodingKeys.extra_type, .ExtraType].contains {
      (try? fields.decode(String.self, forKey: $0))?.nilIfBlank != nil
    }
    item_type = fields.contains(.item_type) ? try fields.decode(String.self, forKey: .item_type) : "Movie"
    title = try fields.decode(String.self, forKey: .title)
    series_name = try? fields.decode(String.self, forKey: .series_name)
    overview = try? fields.decode(String.self, forKey: .overview)
    poster = try? fields.decode(String.self, forKey: .poster)
    backdrop = try? fields.decode(String.self, forKey: .backdrop)
    thumb = try? fields.decode(String.self, forKey: .thumb)
    useCookies = try? fields.decode(Bool.self, forKey: .use_cookies)
    genres = (try? fields.decode([LossyDecodable<String>].self, forKey: .genres))?.compactMap { $0.value?.nilIfBlank } ?? []
    people = (try? fields.decode([LossyDecodable<Credit>].self, forKey: .people))?.compactMap { $0.value } ?? []
    official_rating = try? fields.decode(String.self, forKey: .official_rating)
    rating = try? fields.decode(Double.self, forKey: .rating)
    premiere_date = try fields.decodeIfPresent(String.self, forKey: .premiere_date)
    child_count = try? fields.decodeIfPresent(Int.self, forKey: .child_count)
    season_number = try fields.decodeIfPresent(Int.self, forKey: .season_number)
    episode_number = try fields.decodeIfPresent(Int.self, forKey: .episode_number)
    duration_ms = try fields.decodeIfPresent(Double.self, forKey: .duration_ms)
    resume_position_ms = try fields.decodeIfPresent(Double.self, forKey: .resume_position_ms)
    played = try fields.decodeIfPresent(Bool.self, forKey: .played)
    can_play = try fields.decodeIfPresent(Bool.self, forKey: .can_play)
    discMetadata = BluRayMetadata(
      originalTitle: try? fields.decode(String.self, forKey: .original_title),
      year: (try? fields.decode(FlexibleString.self, forKey: .year))?.value,
      source: try? fields.decode(String.self, forKey: .media_source),
      mediaID: (try? fields.decode(FlexibleString.self, forKey: .media_id))?.value)
    tmdb_id = try fields.decodeIfPresent(String.self, forKey: .tmdb_id)
    tvdb_id = try fields.decodeIfPresent(String.self, forKey: .tvdb_id)
    imdb_id = try fields.decodeIfPresent(String.self, forKey: .imdb_id)
    douban_id = try fields.decodeIfPresent(String.self, forKey: .douban_id)
    media_sources = try fields.decodeIfPresent([Source].self, forKey: .media_sources)
    chapters = (try? fields.decode([LossyDecodable<Chapter>].self, forKey: .chapters))?.compactMap(\.value)

    let count = try fields.decodeIfPresent(Int.self, forKey: .part_count)
    let entries = try fields.decodeIfPresent([LossyDecodable<Part>].self, forKey: .parts)
    let valid = entries?.compactMap(\.value)
    // 一段损坏即放弃整份分卷表，保留多段证据，不能按单文件认定已看完。
    if let entries, entries.count != valid?.count {
      parts = nil
      part_count = max(count ?? 0, entries.count)
    } else {
      parts = valid
      part_count = count
    }
  }

  /// 整剧用剧的编号。季和单集上的外部编号不能用来排除整剧变更。
  var libraryWorkIDs: [String: String] {
    guard ["movie", "series", "show"].contains(item_type.lowercased()) else { return [:] }
    let ids = ["tmdb": tmdb_id, "douban": douban_id, "imdb": imdb_id, "tvdb": tvdb_id]
    return discMetadata.identities(ids.compactMapValues { $0 }) ?? [:]
  }

  /// 仅供展示。文件概览保留格式与轨道说明，不能把播放地址、分卷、进度或版本编号带进长期缓存。
  func presentationOnly() -> Self {
    var copy = self
    copy.played = nil
    copy.can_play = nil
    copy.resume_position_ms = nil
    copy.chapters = nil
    copy.parts = nil
    copy.media_sources = media_sources?.map { source in
      var summary = source
      summary.id = ""
      summary.direct_url = nil
      summary.chapters = nil
      return summary
    }
    return copy
  }

  struct Part: Decodable, Sendable {
    var item_id: String?
    let media_source_id: String?
    let index: Int?
    let duration_ms: Double?
  }

  struct Source: Decodable, Sendable {
    fileprivate(set) var id: String
    let name, container: String?
    fileprivate(set) var direct_url: String?
    let duration_ms: Double?
    let size: Int64?
    let streams: [Stream?]
    fileprivate(set) var chapters: [Chapter]?

    private enum CodingKeys: String, CodingKey { case id, name, container, direct_url, duration_ms, size, streams, chapters }

    init(from decoder: Decoder) throws {
      // 版本下标用于取流。损坏的元素保留原位，编号能读出时仍参与判重。
      let fields = try? decoder.container(keyedBy: CodingKeys.self)
      id = (try? fields?.decode(String.self, forKey: .id)) ?? ""
      name = try? fields?.decode(String.self, forKey: .name)
      container = try? fields?.decode(String.self, forKey: .container)
      direct_url = try? fields?.decode(String.self, forKey: .direct_url)
      duration_ms = try? fields?.decode(Double.self, forKey: .duration_ms)
      size = try? fields?.decode(Int64.self, forKey: .size)
      streams = (try? fields?.decode([LossyDecodable<Stream>].self, forKey: .streams))?.map(\.value) ?? []
      chapters = (try? fields?.decode([LossyDecodable<Chapter>].self, forKey: .chapters))?.compactMap(\.value)
    }
  }

  struct Stream: Decodable, Sendable {
    let index, channels, width, height, bitrate: Int?
    let type, codec, language, title, display_title, subtitle_id, video_range, channel_layout: String?
    let is_external, is_default, is_forced: Bool?

    private enum CodingKeys: String, CodingKey {
      case index, channels, width, height, bitrate, type, codec, language, title, display_title, subtitle_id
      case video_range, channel_layout
      case is_external, is_default, is_forced
    }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      type = try fields.decode(String.self, forKey: .type).lowercased()
      is_external = try fields.decodeIfPresent(Bool.self, forKey: .is_external)
      index = ServerStream.normalizedIndex(try fields.decodeIfPresent(Int.self, forKey: .index))
      channels = try? fields.decode(Int.self, forKey: .channels)
      width = try? fields.decode(Int.self, forKey: .width)
      height = try? fields.decode(Int.self, forKey: .height)
      bitrate = try? fields.decode(Int.self, forKey: .bitrate)
      channel_layout = try? fields.decode(String.self, forKey: .channel_layout)
      codec = try? fields.decode(String.self, forKey: .codec)
      language = try? fields.decode(String.self, forKey: .language)
      title = try? fields.decode(String.self, forKey: .title)
      display_title = try? fields.decode(String.self, forKey: .display_title)
      subtitle_id = try? fields.decode(String.self, forKey: .subtitle_id)
      video_range = try? fields.decode(String.self, forKey: .video_range)
      is_default = try? fields.decode(Bool.self, forKey: .is_default)
      is_forced = try? fields.decode(Bool.self, forKey: .is_forced)
    }
  }

  struct Chapter: Decodable, Sendable {
    let start_ms: Double
    let preview_only: Bool?
    let title, image_url: String?
  }

  func normalized(for server: PlaybackServer) -> Self {
    var copy = self
    copy.isMoviePilotLocal = server.isMoviePilotLocal
    copy.server_type = server_type ?? server.type
    copy.item_id = item_id.map(server.playbackItemID)
    copy.series_id = series_id.map(server.playbackItemID)
    copy.season_id = season_id.map(server.playbackItemID)?.nilIfBlank
    copy.parts = parts?.map { part in
      var part = part
      part.item_id = part.item_id.map(server.playbackItemID)
      return part
    }
    return copy
  }

  /// 起始集变了说明条目已经不是原来的文件，不沿用范围。
  func covering(_ episodes: ClosedRange<Int>?) -> Self {
    var copy = self
    copy.lastEpisode = episodes?.lowerBound == episode_number ? episodes?.upperBound : nil
    return copy
  }

  /// 季条目的编号用于分集列表、归属复核和按季补查。单集自己的 item_id 不能当作季编号。
  fileprivate var seasonItemID: String? { item_id?.nilIfBlank ?? season_id }

  func belongs(to server: PlaybackServer) -> Bool {
    (self.server == nil || self.server == server.name)
      && (server_type == nil || server_type?.lowercased() == server.type.lowercased())
  }

  func item(
    seriesID: String? = nil, season: Int? = nil, partSourceID: String? = nil, partSeconds: Double? = nil
  ) -> ServerMediaItem? {
    guard let id = item_id?.nilIfBlank else { return nil }
    // 飞牛未归类的单个视频在详情接口返回 Video 且允许直接播放；
    // 分卷点名的 Video 保留原有的分段身份。独立视频只能从明确的媒体库入口播放。
    let isStandaloneTrimemediaVideo =
      partSourceID == nil && item_type.lowercased() == "video"
      && server_type?.lowercased() == MediaServerType.trimemedia.rawValue
    let kind: ServerMediaItem.Kind = switch item_type.lowercased() {
    case "movie": .movie
    case "series": .series
    case "episode": .episode
    case "video" where isStandaloneTrimemediaVideo: .movie
    case "video" where partSourceID == nil && !isExtra && ["emby", "jellyfin"].contains(server_type?.lowercased() ?? ""): .video
    default: .other
    }
    // 预览、取流和原位重试都要核对同一片源，避免按另一剪辑的片长判断这段已完成。
    var seconds = duration_ms.flatMap { $0 > 0 ? $0 / 1000 : nil }
    if let partSourceID {
      let sources = media_sources ?? []
      guard let index = PlaybackVersionPolicy.UniqueIDs(ids: sources.map(\.id))[partSourceID] else { return nil }
      let source = sources[index]
      let image = ServerMediaSource.discImageFormat(source.container) != nil
      let listed = partSeconds ?? (sources.count == 1 && !image ? seconds : nil)
      seconds = PlaybackDuration.seconds(player: nil, source: source.duration_ms.map { $0 / 1000 }, item: listed)
    } else {
      seconds = seconds.flatMap(mainRuntime)
    }
    // Emby 的后续段可能是 Video。只有分卷列表点名的文件才可用它取流，不能作为独立正片。
    let partVideo = partSourceID != nil && item_type.lowercased() == "video"
    let ids = ["tmdb": tmdb_id, "tvdb": tvdb_id, "imdb": imdb_id, "douban": douban_id]
    let normalizedIDs = ExternalMediaID.normalizedTable(ids.compactMapValues { $0 })
    // Local 的整剧编号可能只在 media_source / media_id 里。分集不能继承这对作品编号。
    let workIDs = kind == .movie || (kind == .series && isMoviePilotLocal) ? discMetadata.identities(normalizedIDs) : nil
    var item = ServerMediaItem(
      id: id, kind: kind, name: title, seriesName: series_name, seasonNumber: season_number ?? season,
      episodeNumber: episode_number, episodeNumberEnd: lastEpisode, runtimeSeconds: seconds,
      resumePositionSeconds: max(0, resume_position_ms ?? 0) / 1000, played: played == true,
      hasFile: (kind == .movie || kind == .episode || kind == .video || partVideo) && can_play != false,
      externalIDs: workIDs ?? normalizedIDs,
      premiereDate: premiere_date, seriesID: series_id ?? seriesID, overview: overview,
      communityRating: rating, officialRating: official_rating)
    if let parts, parts.count > 1 {
      item.partCount = max(parts.count, part_count ?? 0)
    } else {
      item.partCount = part_count
    }
    item.resumePolicy = isMoviePilotLocal ? .moviePilotLocal : .standard
    item.partMediaSourceID = partSourceID
    if kind == .movie || kind == .series { item.discMetadata = discMetadata }
    if kind == .movie {
      let sources = media_sources ?? []
      item.discMetadata.hasOrdinarySource = sources.isEmpty || sources.contains {
        !BluRayHint(rawName: $0.name).matches(container: $0.container, remote: false)
      }
    }
    item.isEpisodeSummary = seriesID != nil
    item.episodeSeasonID = season_id
    return item
  }

  /// 列表不完整时保留 part_count，观看记录不能据首段推断整部看完。
  var orderedParts: [Part]? {
    guard let parts, parts.count > 1, parts.count == part_count, parts.first?.item_id == item_id else { return nil }
    var seen = Set<String>()
    for (offset, part) in parts.enumerated() {
      guard part.index == offset + 1, let id = part.item_id, id.nilIfBlank == id, seen.insert(id).inserted
      else { return nil }
    }
    return parts
  }
}

/// Local 每次生成清单都会替换同一成员、同一条目的播放会话。已发出的请求由播放作用域
/// 持有到结束，取消一次选版只让调用者离开，后续选版等它结束后再提交最后的选择。
@MainActor
final class LocalStreamRequests {
  nonisolated deinit {}
  private var active: [String: SharedAttempt<MoviePilotStreamInfo>] = [:]
  private var waiting: [String: SharedResult<Void>] = [:]

  func open(
    itemID: String, load: @escaping @MainActor (_ beforeSend: @MainActor () throws -> Void) async throws -> MoviePilotStreamInfo
  ) async throws -> MoviePilotStreamInfo {
    try Task.checkCancellation()
    let previous = waiting.removeValue(forKey: itemID)
    previous?.complete(with: .failure(CancellationError()))
    if active[itemID] != nil {
      let turn = SharedResult<Void>()
      waiting[itemID] = turn
      defer { if waiting[itemID] === turn { waiting[itemID] = nil } }
      try await turn.wait().get()
      guard waiting[itemID] === turn else { throw CancellationError() }
    }
    let request = SharedAttempt<MoviePilotStreamInfo> { [weak self] id in
      defer {
        if self?.active[itemID]?.id == id {
          self?.active[itemID] = nil
          self?.waiting[itemID]?.complete(with: .success(()))
        }
      }
      return try await load {
        guard let current = self?.active[itemID], current.id == id,
          current.completion.waiterCount > 0, self?.waiting[itemID] == nil else { throw CancellationError() }
      }
    }
    active[itemID] = request
    return try await request.value()
  }

  func cancelAll() {
    for turn in waiting.values { turn.complete(with: .failure(CancellationError())) }
    waiting.removeAll()
    for request in active.values { request.task.cancel() }
    active.removeAll()
  }
}

@MainActor
struct MoviePilotMediaClient: Sendable {
  // 详情含远端观看记录，只覆盖聚焦到按下播放这一小段时间，不因反复聚焦而续期。
  static let detailTTL: TimeInterval = 15
  static let seasonConcurrency = 4
  var panelRead: PlaybackPanelRead?
  let server: PlaybackServer
  let scope: PlaybackScope
  let validate: @MainActor @Sendable () throws -> Void

  /// 这些服务器使用当前 MP 用户绑定的个人凭据。其他内建会话没有独立的绑定账号。
  var requiresPersonalBinding: Bool {
    ["emby", "jellyfin", "plex"].contains(server.type.lowercased())
  }

  func check() throws {
    if server.isMoviePilotLocal, scope.apiService?.backendEdition == .lite { throw PlaybackError.notFound }
    try validate()
    guard let api = scope.apiService else { throw CancellationError() }
    if api.playbackAvailability.isLibraryPermissionDenied { throw PlaybackError.libraryAccessDenied }
    guard api.playbackAvailability.allowsLibraryAccess else { throw PlaybackError.libraryAccessUnconfirmed }
    if server.isMoviePilotLocal, !api.supportsLocalMediaServer {
      throw PlaybackError.moviePilotTooOld(server.name)
    }
    guard api.backendVersion.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion)
    else { throw PlaybackError.moviePilotTooOld(server.name) }
  }

  func downloadSubtitle(_ track: ExternalSubtitle, limit: Int) async throws -> BoundedFileDownload.File {
    try await scope.withAPI { api in
      let file = try await api.playbackSubtitle(limit: limit) {
        try check()
        return track.url
      }
      try check()
      return file
    }
  }

  func streamInfo(for version: PlaybackVersion) async throws -> MoviePilotStreamInfo {
    let itemID = version.firstFileID
    let params = ["media_source_id": version.uniqueSourceID]
    guard server.isMoviePilotLocal else {
      return try await read("/mediaserver/stream-info", itemID: itemID, params: params, semantics: .freshRead)
    }
    try check()
    return try await scope.localStreams.open(itemID: itemID) { beforeSend in
      try await read("/mediaserver/stream-info", itemID: itemID, params: params,
        timeout: 20, semantics: .openPlaybackSession, beforeSend: beforeSend)
    }
  }

  private func read<T: Decodable & Sendable>(
    _ path: String, itemID: String, params: [String: String?] = [:], timeout: TimeInterval? = nil,
    semantics: RequestSemantics = .read, beforeSend: @MainActor () throws -> Void = {}
  ) async throws -> T {
    guard itemID.nilIfBlank == itemID, server.name.nilIfBlank != nil else { throw PlaybackError.notFound }
    let endpoint = try relativeBackendEndpoint(
      path: path, params: params.merging(["server": server.name, "itemid": itemID]) { _, value in value })
    return try await scope.withAPI { api in
      let data = try await api.bearerRequest(semantics: semantics, timeoutInterval: panelRead?.requestTimeout ?? timeout) {
        try check()
        try beforeSend()
        return endpoint
      }
      try check()
      let result = try await api.decodeOrUnwrap(T.self, from: data)
      try check()
      return result
    }
  }

  /// 仅这三类浏览读取和继续观看使用严格个人绑定。收到明确拒绝后再作废缓存，
  /// 避免在共享加载内部作废自身、让等待者重新请求已被拒绝的条目。
  private func browse<T>(cached: Bool = false, _ body: () async throws -> T) async throws -> T {
    let started = ContinuousClock.now
    do {
      let value = try await body()
      if !cached { confirmedBrowse(started) }
      return value
    } catch {
      try check()
      if MediaServerBindingEntry.isInvalidation(error),
        scope.apiService?.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion) == true {
        scope.updateBindingInvalid(true, for: server, observedAt: started)
      }
      throw error
    }
  }

  private func confirmedBrowse(_ started: ContinuousClock.Instant) {
    guard scope.apiService?.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion) == true
    else { return }
    scope.updateBindingInvalid(false, for: server, observedAt: started)
  }

  /// 没有批量条目接口时，只核实已有本地续播点的少量电影。一个条目失效不能清空整行。
  func localResumeItems(_ ids: [String]) async -> (items: [ServerMediaItem], pending: Set<String>) {
    await withTaskGroup(of: (ServerMediaItem?, String?).self) { group in
      var items: [ServerMediaItem] = []
      var pending = Set<String>()
      func append(_ result: (ServerMediaItem?, String?)) {
        if let item = result.0 { items.append(item) }
        if let id = result.1 { pending.insert(id) }
      }
      for (index, id) in ids.enumerated() {
        if index >= Self.seasonConcurrency, let result = await group.next() { append(result) }
        guard !Task.isCancelled, (try? check()) != nil else { group.cancelAll(); return ([], []) }
        group.addTask {
          do { return (try await self.detail(id, timeout: MediaServerHTTP.quickTimeout, forceRefresh: true)?.item(), nil) }
          catch { return (nil, MoviePilotDiscLocator.temporaryCheckFailure(error) ? id : nil) }
        }
      }
      for await result in group { append(result) }
      return (items, pending)
    }
  }

  func detail(
    _ id: String, timeout: TimeInterval? = nil, forceRefresh: Bool = false, forDisplay: Bool = false
  ) async throws -> MoviePilotMediaItem? {
    let key = PlaybackItemCache.Key(server: server, itemID: id)
    do {
      let detail = try await browse(cached: true) {
        try await scope.items.moviePilotDetails.value(
          for: key, forceRefresh: forceRefresh, flightGroup: panelRead?.flightGroup,
          acceptsCachedValue: { !forDisplay || !scope.items.needsTransferCheck($0) }, validate: check
        ) {
          let started = ContinuousClock.now
          let response: MoviePilotMediaItem = try await read(
            "/mediaserver/detail", itemID: key.itemID, timeout: timeout, semantics: forceRefresh || forDisplay ? .freshRead : .read)
          let detail = response.normalized(for: server)
          guard detail.item_id == key.itemID, detail.belongs(to: server) else {
            throw MediaServerError(server: server.name, operation: .readItem, reason: .invalidResponse)
          }
          confirmedBrowse(started)
          return detail
        }
      }
      return scope.items.covering(detail, on: server)
    } catch APIError.httpStatus(404, _, _) {
      try check()
      return nil
    }
  }

  private var invalidEpisodes: MediaServerError {
    MediaServerError(server: server.name, operation: .readEpisodes, reason: .invalidResponse)
  }

  /// 详情缺归属时，过期的列表或旧片源失效前的列表不能给当前条目补归属。
  func verifiedDetail(_ detail: ServerMediaItem, for item: ServerMediaItem, refreshing: Bool) async throws -> ServerMediaItem {
    let detail = detail.keepingEpisodes(of: item)
    guard item.admitsDetail(detail) else { throw PlaybackError.notFound }
    var result = detail.usingListing(item)
    guard let readAt = item.episodeListingReadAt, let series = item.seriesID,
      detail.seriesID == nil || (detail.episodeSeasonID == nil && item.episodeSeasonID != nil),
      refreshing || (!item.isActivePlaybackItem && scope.now().timeIntervalSince(readAt) >= EpisodeResolver.episodeIndexTTL)
    else { return result }

    let seasons: [MoviePilotMediaItem] = try await browse {
      try await read("/mediaserver/seasons", itemID: series, semantics: .freshRead)
    }
    let matching = seasons.map { $0.normalized(for: server) }.filter { season in
      if let id = item.episodeSeasonID { return season.seasonItemID == id }
      return item.seasonNumber != nil && season.season_number == item.seasonNumber
    }
    guard matching.count == 1, let season = matching.first else { throw PlaybackError.notFound }
    let entries = try await episodes(season, seriesID: series, semantics: .freshRead).filter { $0.id == item.id }
    guard entries.count == 1, let current = entries.first?.keepingEpisodes(of: item), ServerEpisodeIndex.matchesSummary(current, detail)
    else { throw PlaybackError.notFound }
    result.episodeListingReadAt = current.episodeListingReadAt
    return result
  }

  /// 未开启应用内播放时只使用媒体库浏览权限。旧版 MP 不提供播放连接。
  private func checkListing(_ browseOnly: Bool) throws {
    if !browseOnly { return try check() }
    try scope.check()
    try validate()
    guard scope.apiService?.canBrowseLibrary(on: .init(name: server.name, destination: server.destination)) == true
    else { throw CancellationError() }
  }

  private func listing(
    _ path: String, seriesID: String, params: [String: String?] = [:],
    semantics: RequestSemantics, browseOnly: Bool
  ) async throws -> [MoviePilotMediaItem] {
    if browseOnly {
      try checkListing(true)
      return try await scope.withAPI { api in
        var query = params
        query["server"] = server.name
        query["itemid"] = seriesID
        let data = try await api.libraryData(on: .init(name: server.name, destination: server.destination),
          path: path, params: query, forceRefresh: true)
        return try await api.decodeOrUnwrap([MoviePilotMediaItem].self, from: data)
      }
    }
    return try await browse { try await read(path, itemID: seriesID, params: params, semantics: semantics) }
  }

  private func episodes(
    _ season: MoviePilotMediaItem, seriesID: String, semantics: RequestSemantics = .read, browseOnly: Bool = false
  ) async throws -> [ServerMediaItem] {
    let id = season.seasonItemID
    let number = season.season_number
    guard season.belongs(to: server), season.item_type.lowercased() == "season",
      season.series_id == nil || season.series_id == seriesID,
      id != nil || (number ?? -1) >= 0 else { throw invalidEpisodes }
    let params = id.map { ["season_id": $0] } ?? ["season": number.map(String.init)]
    let list = try await listing("/mediaserver/season-episodes", seriesID: seriesID, params: params,
      semantics: semantics, browseOnly: browseOnly)
    let readAt = scope.now()
    return try list.map { response in
      let entry = scope.items.covering(response.normalized(for: server), on: server)
      guard entry.belongs(to: server), var file = entry.item(seriesID: seriesID, season: number),
        file.kind == .episode, file.seriesID == seriesID,
        number == nil || file.seasonNumber == number, id == nil || entry.season_id == nil || entry.season_id == id
      else { throw invalidEpisodes }
      file.episodeSeasonID = entry.season_id ?? id
      file.episodeListingReadAt = readAt
      if let image = entry.thumb?.nilIfBlank ?? entry.poster?.nilIfBlank {
        file.thumbnailURL = scope.apiService?.getMediaServerPosterImageURL(image: image, useCookies: entry.useCookies)
      }
      return file
    }
  }

  private func gap(_ season: Int?, _ reason: String, kind: ServerEpisodeRead.Gap.Kind = .incomplete) -> ServerEpisodeRead.Gap {
    let region = season.map { "第\($0)季" } ?? "剧集"
    return .init(season: season, reason: "“\(server.name)”的\(region)未读全，\(reason)。请重新核对或手动选集", kind: kind)
  }

  private func directorySeasonKey(
    _ season: MoviePilotMediaItem, in key: PlaybackItemCache.DirectoryKey
  ) throws -> PlaybackItemCache.DirectorySeason {
    guard season.belongs(to: server), season.item_type.lowercased() == "season",
      season.series_id == nil || season.series_id == key.series.itemID else { throw invalidEpisodes }
    return .init(directory: key, id: season.seasonItemID, number: season.season_number,
      count: season.child_count, title: season.title)
  }

  private func directorySeason(
    _ season: MoviePilotMediaItem, key: PlaybackItemCache.DirectoryKey, hasOtherSeasons: Bool, refresh: Bool
  ) async throws -> ServerEpisodeRead {
    let cache = scope.items.directorySeasons
    let entry = try directorySeasonKey(season, in: key)
    // 空季或读取失败后不再预览上次的文件。普通重进可以合并并发请求，显式刷新仍取代旧请求。
    cache.removeCachedValue(forKey: entry)
    return try await cache.value(for: entry, forceRefresh: refresh, validate: { try checkListing(key.browseOnly) }) {
      try await readSeason(season, seriesID: key.series.itemID, hasOtherSeasons: hasOtherSeasons,
        refresh: true, browseOnly: key.browseOnly)
    }
  }

  private func readSeason(
    _ season: MoviePilotMediaItem, seriesID: String, hasOtherSeasons: Bool, refresh: Bool, browseOnly: Bool
  ) async throws -> ServerEpisodeRead {
    let unread = ServerEpisodeRead.UnreadSeason(id: season.seasonItemID, number: season.season_number)
    do {
      let files = try await episodes(season, seriesID: seriesID, semantics: refresh ? .freshRead : .read, browseOnly: browseOnly)
      var result = ServerEpisodeRead(items: files)
      // 季统计可能包含缺失集、合并集或特别篇，不能和返回条目数作等值比较。
      if files.isEmpty, let count = season.child_count, count > 0 {
        result.unreadSeasons.insert(unread)
        result.gaps = [gap(season.season_number, "有季统计但集列表为空")]
      } else if capped(files.count), season.child_count == nil {
        result.gaps = [gap(season.season_number, "集列表可能还有下一页", kind: .possibleNextPage)]
      }
      return result
    } catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      try Task.checkCancellation()
      try checkListing(browseOnly)
      // 账号和权限错误中止整轮。单季数据异常时也保留其他季，唯一一季无法读取则保留原错误。
      guard hasOtherSeasons, Self.isUnreadListing(error) else { throw error }
      let failure = gap(season.season_number, PlaybackError.message(for: error))
      return ServerEpisodeRead(items: [], unreadSeasons: [unread], gaps: [failure])
    }
  }

  private static func isUnreadListing(_ error: Error) -> Bool {
    switch error as? APIError {
    case .httpStatus(500...599, _, _), .httpStatus(404, _, _), .httpStatus(408, _, _), .httpStatus(429, _, _),
      .networkError, .decodingError, .invalidResponse: return true
    default: return (error as? MediaServerError)?.reason == .invalidResponse
    }
  }

  // Vyo v3.2.10 起季集浏览与分页映射均使用同一配置实例，不接受个人凭据，映射里的条目可以直接补进清单。
  // 经 MP 的其他媒体库浏览时用本人的用户、映射用配置的用户，只能核对清单里已有的文件，见 `combining`。
  private var usesConfiguredSeasonMap: Bool {
    server.access == .moviePilot && MediaServerType(rawValue: server.type.lowercased()) == .vyo
      && !requiresPersonalBinding && scope.binding(for: server).allowsVyoSeasonMap
      && scope.apiService?.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion) == true
  }

  private func checkSeasonMapAccess() throws {
    try check()
    guard usesConfiguredSeasonMap else { throw invalidEpisodes }
  }

  /// 直连的 Emby、Jellyfin 会给出合并文件的结束集号。中转没有这项，但按季映射会把文件包含的每一集都指到同一条目。
  private var readsCombinedEpisodes: Bool {
    server.access == .moviePilot && [.emby, .jellyfin].contains(MediaServerType(rawValue: server.type.lowercased()))
  }

  private nonisolated struct SeasonFiles: Hashable {
    let series: String
    let number: Int
  }

  /// 给本人清单里的合并文件补上结束集号。映射按服务器配置的用户读取，可能列出本人看不到的条目，所以其他条目一律不用。
  /// `needs` 判断缺少的后续集是否值得查一次映射，读不到映射时清单保持原样。
  func combining(
    _ files: [ServerMediaItem], forceRefresh: Bool = false,
    needs: @escaping @MainActor @Sendable (_ season: Int, _ followers: Set<Int>) async throws -> Bool
  ) async throws -> [ServerMediaItem] {
    guard readsCombinedEpisodes else { return files }
    var seasons: [SeasonFiles: [ServerMediaItem]] = [:]
    for file in files where file.kind == .episode && file.hasFile {
      // 特别篇本来就常有缺集，不为它们逐部查询。
      guard let series = file.seriesID, let season = file.seasonNumber, season > 0, file.episodeNumber != nil else { continue }
      seasons[SeasonFiles(series: series, number: season), default: []].append(file)
    }
    var ranges: [String: ClosedRange<Int>] = [:]
    try await withThrowingTaskGroup(of: [String: ClosedRange<Int>].self) { group in
      var waiting = Array(seasons)[...]
      func enqueue() {
        guard let (season, files) = waiting.popFirst() else { return }
        group.addTask { try await combinedRanges(of: files, in: season, forceRefresh: forceRefresh, needs: needs) }
      }
      for _ in 0..<Self.seasonConcurrency { enqueue() }
      for try await found in group {
        ranges.merge(found) { current, _ in current }
        enqueue()
      }
    }
    try Task.checkCancellation()
    try check()
    return files.map { file in
      guard file.kind == .episode, file.episodeNumberEnd != ranges[file.id]?.upperBound else { return file }
      var file = file
      file.setLastEpisode(ranges[file.id]?.upperBound)
      return file
    }
  }

  private func combinedRanges(
    of files: [ServerMediaItem], in season: SeasonFiles, forceRefresh: Bool,
    needs: @MainActor @Sendable (_ season: Int, _ followers: Set<Int>) async throws -> Bool
  ) async throws -> [String: ClosedRange<Int>] {
    let numbers = Dictionary(files.compactMap { file in file.episodeNumber.map { (file.id, $0) } }, uniquingKeysWith: { first, _ in first })
    let listed = Set(numbers.values)
    // 清单里已有单独文件的集不算进合并范围，旧范围也按这一条重新核对。
    func covers(_ range: ClosedRange<Int>) -> Bool { !listed.contains { $0 > range.lowerBound && range.contains($0) } }
    var ranges: [String: ClosedRange<Int>] = [:]
    for file in files {
      if let first = file.episodeNumber, let last = file.episodeNumberEnd, last > first, covers(first...last) { ranges[file.id] = first...last }
    }
    // 没有读映射时只撤掉被单独文件取代的范围。更早读到的清单不带范围，不能抹掉同时进行的查询刚认出的结果。
    let split = files.filter { $0.episodeNumberEnd != nil && ranges[$0.id] == nil }.map(\.id)
    scope.items.setCombined([:], of: split, on: server)
    let followers = Set(listed.map { $0 + 1 }).subtracting(listed)
    guard try await needs(season.number, followers) else { return ranges }
    let map: PlaybackItemCache.SeasonMap
    do {
      map = try await episodeIDs(
        in: .init(seriesID: season.series, id: files.first?.episodeSeasonID, number: season.number, listed: numbers),
        forceRefresh: forceRefresh, timeout: MediaServerHTTP.quickTimeout)
    } catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      try check()
      Logger.info("[Playback] “\(server.name)”第 \(season.number) 季的合并文件未能核对：\(PlaybackError.message(for: error))")
      return ranges
    }
    // 映射每集只列一个版本。只有起始集指向本人这份文件，才能据此更新或撤销它的范围。
    let checked = numbers.filter { map.entries[$0.value] == $0.key }
    guard !checked.isEmpty else { return ranges }
    let covered = map.numbersByItem
    for (id, first) in checked {
      guard let episodes = covered[id], episodes.count > 1, episodes.count <= EpisodeTransferRecord.maximumEpisodesPerFile,
        episodes.min() == first, let last = episodes.max(), last - first == episodes.count - 1, covers(first...last)
      else {
        ranges[id] = nil
        continue
      }
      ranges[id] = first...last
    }
    scope.items.setCombined(ranges, of: checked.keys, on: server)
    return ranges
  }

  private func mapKey(_ season: ServerEpisodeRead.Season) -> PlaybackItemCache.SeasonKey {
    .init(series: .init(server: server, itemID: season.seriesID), season: season)
  }

  func invalidateMaps(seriesID: String) {
    let series = PlaybackItemCache.Key(server: server, itemID: seriesID)
    scope.items.episodeMaps.invalidate { $0.series == series }
  }

  private func episodeIDs(
    in season: ServerEpisodeRead.Season, forceRefresh: Bool, timeout: TimeInterval? = nil
  ) async throws -> PlaybackItemCache.SeasonMap {
    let key = mapKey(season)
    func validate() throws {
      if readsCombinedEpisodes { try check() } else { try checkSeasonMapAccess() }
    }
    return try await scope.items.episodeMaps.value(
      for: key, forceRefresh: forceRefresh, flightGroup: panelRead?.flightGroup, validate: validate
    ) {
      guard let number = season.number else { throw invalidEpisodes }
      return try await scope.withAPI { api in
        try await api.libraryEpisodeMap(series: key.series.itemID, season: number, on: server,
          timeout: panelRead?.requestTimeout ?? timeout, validate: validate)
      }
    }
  }

  /// 补查不写回原生列表。普通读只合入本次配置、原生季和首页清单一致的已核实条目。
  func supplemented(
    _ index: ServerEpisodeIndex, checking target: MoviePilotEpisode?, context: EpisodePlaybackContext,
    forceRefresh: Bool, onGap: () -> Void
  ) async throws -> ServerEpisodeIndex {
    let seasons = index.supplementalSeasons
    guard !seasons.isEmpty else { return index }
    var result = index
    // 剧集组的季集号不能拿去查原生映射，已有清单的完整度仍由实际读取结果决定。
    if context.episodeGroup == nil, let target, let id = target.tmdbEpisodeID, !index.episodeIDs.contains(id) {
      do {
        _ = try await verifiedSupplement(
          target, series: context.tmdbID, in: seasons, refreshMap: forceRefresh, refreshDetail: forceRefresh,
          onUnread: { result.copyCoverage.unreadSupplements.append($0) }, onGap: onGap)
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        try check()
        result = result.unableToVerifySeason()
      }
    }
    guard usesConfiguredSeasonMap else { return result }
    for season in seasons {
      guard let map = scope.items.episodeMaps.cachedValue(for: mapKey(season)) else { continue }
      if map.compare(to: season) != .same { result = result.unableToVerifySeason() }
      for entry in map.verified.values where entry.series == context.tmdbID {
        if context.episodeGroup == nil || entry.file.tmdbEpisodeID != nil {
          result = result.supplementing(entry.target, with: entry.file)
        }
      }
    }
    return result
  }

  /// 续播只接收本轮核实的那一集。同季可复用映射，各集仍分别核对详情和观看状态。
  func verifiedSupplement(
    _ target: MoviePilotEpisode, series: Int, in seasons: [ServerEpisodeRead.Season],
    refreshMap: Bool, refreshDetail: Bool,
    onUnread: (EpisodeCopyCoverage.UnreadSupplement) -> Void = { _ in }, onGap: () -> Void
  ) async throws -> ServerMediaItem? {
    try checkSeasonMapAccess()
    guard let number = target.episodeNumber, number >= 0, let id = target.tmdbEpisodeID else { throw invalidEpisodes }
    let candidates = seasons.filter { $0.number == target.seasonNumber }
    guard candidates.count <= 3, Set(candidates.map(\.seriesID)).count == candidates.count else { throw invalidEpisodes }
    // 其他季的缺口只能阻止判缺，不能否定在目标季查到的文件。
    var unresolved = seasons.contains { $0.number == nil }
    for season in candidates {
      func unread(_ itemID: String? = nil) {
        onUnread(.init(season: season, episodeID: id, number: number, itemID: itemID))
      }
      let snapshot: PlaybackItemCache.SeasonMap
      do {
        snapshot = try await episodeIDs(in: season, forceRefresh: refreshMap)
      } catch {
        if Self.isUnreadListing(error) { unread() }
        throw error
      }
      // 增量映射不会推翻已列出的文件。已有条目发生冲突才撤销旧的整剧动作。
      let comparison = snapshot.compare(to: season)
      switch comparison {
      case .conflictingIDs:
        if snapshot.notifiedSeries.insert(series).inserted { onGap() }
        throw invalidEpisodes
      case .incomplete:
        unread(snapshot.entries[number])
        throw invalidEpisodes
      case .same, .additional: break
      }
      let map = snapshot.entries
      guard let itemID = map[number] else {
        if map.isEmpty || capped(map.count) || comparison == .additional {
          unread()
          unresolved = true
        }
        continue
      }
      // 详情比季映射更早过期。新核对失败时不能再用旧的文件归属。
      snapshot.verified[number] = nil
      // 同一 ID 映射到多集时，不能只凭一份起始集详情推断其余内容。
      guard !seasons.contains(where: { $0.listed[itemID] != nil }),
        map.values.filter({ $0 == itemID }).count == 1 else { throw invalidEpisodes }
      let response: MoviePilotMediaItem?
      do {
        response = try await detail(itemID, forceRefresh: refreshDetail)
      } catch {
        if Self.isUnreadListing(error) { unread(itemID) }
        throw error
      }
      guard let detail = response, detail.can_play == true,
        var file = detail.item(), file.kind == .episode, file.hasFile, file.id == itemID,
        file.seriesID == season.seriesID, file.seasonNumber == season.number, file.episodeNumber == number,
        file.episodeSeasonID == nil || season.id == nil || file.episodeSeasonID == season.id,
        file.tmdbEpisodeID == nil || file.tmdbEpisodeID == id else { throw invalidEpisodes }
      try checkSeasonMapAccess()
      guard scope.items.episodeMaps.cachedValue(for: mapKey(season)) === snapshot else { throw invalidEpisodes }
      file.isEpisodeSummary = true
      snapshot.verified[number] = (series, target, file)
      return file
    }
    if unresolved { throw invalidEpisodes }
    return nil
  }

  // Vyo 只返回第一页。行数可能因过滤而减少，不能从 TMDB 最大集号推断库存。
  private func capped(_ count: Int) -> Bool {
    MediaServerType(rawValue: server.type.lowercased()) == .vyo && count >= 100
  }

  /// 季列表和分集列表可能只在一边返回季编号或季号。只用本次按季查询的结果补齐分组。
  private func recordSeason(_ season: MoviePilotMediaItem, files: [ServerMediaItem], in read: inout ServerEpisodeRead) {
    typealias Season = LibraryEpisodeDirectory.Season
    func record(_ key: Season) {
      read.seasonOrder.append(key)
      if season.belongs(to: server) { read.seasonTitles[key] = season.title.nilIfBlank }
    }
    let id = season.seasonItemID
    let number = season.season_number
    guard !files.isEmpty, id == nil || number == nil else {
      record(Season(id: id, number: number))
      return
    }
    // 只有本批分集一致时才能用其中一集补全另一集。不同原生编号的同号季仍然分开。
    let ids = Set(files.compactMap(\.episodeSeasonID))
    let numbers = Set(files.compactMap(\.seasonNumber))
    var seen = Set<Season>()
    for file in files {
      let key = Season(id: file.episodeSeasonID ?? (ids.count == 1 ? ids.first : nil),
        number: file.seasonNumber ?? (numbers.count == 1 ? numbers.first : nil))
      if seen.insert(key).inserted { record(key) }
      if file.episodeSeasonID != key.id || file.seasonNumber != key.number { read.seasonOverrides[file.id] = key }
    }
  }

  func episodes(
    seriesID: String, refresh: Bool = false, browseOnly: Bool = false, directory: Bool = false,
    preferredSeason: Int? = nil, preview: (@MainActor (ServerEpisodeRead) -> Void)? = nil
  ) async throws -> ServerEpisodeRead {
    let seriesID = server.playbackItemID(seriesID)
    let key = PlaybackItemCache.DirectoryKey(series: .init(server: server, itemID: seriesID), browseOnly: browseOnly)
    let seasons: [MoviePilotMediaItem]
    if directory {
      seasons = try await scope.items.seasonLists.value(for: key, forceRefresh: refresh,
        validate: { try checkListing(browseOnly) }
      ) {
        try await listing("/mediaserver/seasons", seriesID: seriesID, semantics: .freshRead, browseOnly: browseOnly)
      }
    } else {
      seasons = try await listing("/mediaserver/seasons", seriesID: seriesID,
        semantics: refresh ? .freshRead : .read, browseOnly: browseOnly)
    }
    let normalizedSeasons = seasons.map { $0.normalized(for: server) }
    let hasOtherSeasons = seasons.count > 1
    var lists = Array(repeating: ServerEpisodeRead(items: []), count: seasons.count)
    try await withThrowingTaskGroup(of: (Int, ServerEpisodeRead).self) { group in
      var order = Array(seasons.indices)
      let first = preferredSeason.flatMap { number in seasons.firstIndex { $0.season_number == number } }
        ?? seasons.firstIndex { $0.season_number != 0 } ?? order.first
      if preview != nil, let first { order.remove(at: first); order.insert(first, at: 0) }
      if directory, !refresh, let first, let preview {
        let season = normalizedSeasons[first]
        let entry = try directorySeasonKey(season, in: key)
        if var cached = scope.items.directorySeasons.cachedValue(for: entry) {
          try checkListing(browseOnly)
          recordSeason(season, files: cached.items, in: &cached)
          preview(cached)
        }
      }
      @MainActor func accept(_ index: Int, _ read: ServerEpisodeRead) throws {
        try checkListing(browseOnly)
        lists[index] = read
        if index == first, hasOtherSeasons, let preview, !read.items.isEmpty {
          var early = read
          recordSeason(normalizedSeasons[index], files: read.items, in: &early)
          preview(early)
        }
      }
      for (offset, index) in order.enumerated() {
        if offset >= Self.seasonConcurrency, let (index, read) = try await group.next() { try accept(index, read) }
        try checkListing(browseOnly)
        let normalized = normalizedSeasons[index]
        group.addTask {
          if directory {
            return (index, try await directorySeason(normalized, key: key, hasOtherSeasons: hasOtherSeasons, refresh: refresh))
          }
          return (index, try await readSeason(normalized, seriesID: seriesID, hasOtherSeasons: hasOtherSeasons,
            refresh: refresh, browseOnly: browseOnly))
        }
      }
      for try await (index, read) in group { try accept(index, read) }
    }
    try Task.checkCancellation()
    try checkListing(browseOnly)
    let files = lists.flatMap(\.items)
    var gaps = lists.flatMap(\.gaps)
    if capped(seasons.count) { gaps.append(gap(nil, "季列表可能还有下一页", kind: .possibleNextPage)) }
    var seen = Set<String>()
    let duplicates = Set(files.compactMap { seen.insert($0.id).inserted ? nil : $0.id })
    if !duplicates.isEmpty { gaps.append(gap(nil, "单集编号重复", kind: .conflictingIDs)) }
    var unique = files.filter { !duplicates.contains($0.id) }
    for index in unique.indices {
      let key = PlaybackItemCache.Key(server: server, itemID: unique[index].id)
      if let detail = scope.items.cachedDetail(for: key), detail.tmdbEpisodeID != nil {
        unique[index].supplementEpisode(from: detail)
      }
    }
    var result = ServerEpisodeRead(items: unique, unreadSeasons: Set(lists.flatMap(\.unreadSeasons)), gaps: gaps)
    for (season, list) in zip(normalizedSeasons, lists) {
      recordSeason(season, files: list.items, in: &result)
    }
    if MediaServerType(rawValue: server.type.lowercased()) == .vyo, duplicates.isEmpty {
      result.supplementalSeasons = zip(normalizedSeasons, lists).compactMap { season, read in
        guard season.belongs(to: server), season.item_type.lowercased() == "season",
          season.series_id == nil || season.series_id == seriesID,
          !read.items.isEmpty || read.gaps.isEmpty else { return nil }
        let listed = Dictionary(uniqueKeysWithValues: read.items.compactMap { item in
          item.episodeNumber.map { (item.id, $0) }
        })
        let number = listed.count == read.items.count ? season.season_number.flatMap { $0 >= 0 ? $0 : nil } : nil
        return .init(seriesID: seriesID, id: season.seasonItemID, number: number, listed: listed)
      }
      // 整剧续播和直接播放整剧不会经过单集索引，也必须看见已核实的缺口。
      if usesConfiguredSeasonMap {
        for season in result.supplementalSeasons {
          guard let map = scope.items.episodeMaps.cachedValue(for: mapKey(season)) else { continue }
          let kind: ServerEpisodeRead.Gap.Kind
          switch map.compare(to: season) {
          case .same, .incomplete: continue
          case .additional: kind = .possibleNextPage
          case .conflictingIDs: kind = .conflictingIDs
          }
          result.gaps.append(gap(season.number, "分集清单与按季查询结果不一致", kind: kind))
        }
      }
    }
    return result
  }
}
