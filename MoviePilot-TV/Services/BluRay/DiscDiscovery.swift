import Foundation

nonisolated struct DiscWorkKey: Hashable, Sendable {
  let ids: [String: String]
  let titles: [String]
  let type: String
}

/// 按一部电影或一季复用发现结果。单集 ID 只用于选择节目和续播，不能当整剧 ID 找目录。
nonisolated struct DiscWork: Codable, Hashable, Sendable {
  let ids: [String: String]
  let titles: [String]
  let year: String?
  let season: Int?
  let group: String?
  var type: String { season == nil ? "电影" : "电视剧" }

  @MainActor init?(_ media: MediaInfo, season: Int? = nil, group: String? = nil) {
    guard media.type == (season == nil ? "电影" : "电视剧") else { return nil }
    ids = LibraryItemExpectation(media: media).externalIDs
    titles = EpisodePlaybackContext.transferNames(for: media)
    year = media.year?.nilIfBlank ?? media.release_date.map { String($0.prefix(4)) }
    self.season = season
    self.group = group
    guard !titles.isEmpty, !ids.isEmpty || year?.count == 4 else { return nil }
  }

  @MainActor init?(series: ServerMediaItem, season: Int, group: String?) {
    guard series.kind == .series, let identifiers = series.discMetadata.identities(series.externalIDs),
      !identifiers.isEmpty else { return nil }
    ids = identifiers
    titles = [series.name, series.discMetadata.originalTitle].compactMap { $0?.nilIfBlank }
    year = series.discMetadata.year ?? series.premiereDate.map { String($0.prefix(4)) }
    self.season = season
    self.group = group
  }

  @MainActor init?(playing playback: PreparedPlayback) {
    guard !playback.isManualOnly, !playback.version.isExtra else { return nil }
    if let local = playback.connection as? DiscLibraryConnection, let work = local.inventory?.work {
      self = work
      return
    }
    if playback.item.kind == .episode {
      guard let queued = playback.episode else { return nil }
      let context = queued.context
      ids = context.expected.externalIDs
      titles = context.transferNames
      year = context.seriesYear
      season = queued.episode.seasonNumber
      group = context.episodeGroup
    } else {
      guard playback.item.kind == .movie,
        var known = playback.item.discMetadata.identities(playback.item.externalIDs) else { return nil }
      if let id = playback.workTMDBID {
        guard known["tmdb"] == nil || known["tmdb"] == String(id) else { return nil }
        known["tmdb"] = String(id)
      }
      ids = known
      titles = [playback.item.name, playback.item.discMetadata.originalTitle].compactMap { $0?.nilIfBlank }
      year = playback.item.discMetadata.year
      season = nil
      group = nil
    }
    guard !titles.isEmpty, !ids.isEmpty else { return nil }
  }

  var identity: String {
    let sources = ids.keys.sorted().flatMap { [$0, ids[$0] ?? ""] }
    return DiscMemory.digest([type] + (sources.isEmpty ? titles + [year ?? ""] : sources)).base64EncodedString()
  }

  func item(for episode: MoviePilotEpisode?) -> ServerMediaItem {
    var item: ServerMediaItem
    if let episode, let id = episode.tmdbEpisodeID {
      item = ServerMediaItem(id: "bdmv.\(identity).\(id)", kind: .episode, name: episode.name,
        seriesName: titles.first, seasonNumber: season, episodeNumber: episode.episodeNumber,
        externalIDs: ["tmdb": String(id)], seriesID: identity)
    } else {
      item = ServerMediaItem(id: "bdmv." + identity, kind: season == nil ? .movie : .series,
        name: titles.first, externalIDs: ids)
    }
    item.discMetadata = BluRayMetadata(originalTitle: titles.dropFirst().first, year: year)
    return item
  }
}

/// 原盘只声明盘号时没有集号范围。不能用盘号、每盘文件数或最长列表推算起始集。
nonisolated struct DiscEpisodeRange: Codable, Hashable, Sendable {
  let season: Int
  let numbers: [Int]

  init?(season: Int, numbers: [Int]) {
    guard season >= 0, !numbers.isEmpty, numbers.count <= EpisodeTransferRecord.maximumEpisodesPerFile,
      numbers.allSatisfy({ $0 > 0 }), numbers == numbers.sorted(), Set(numbers).count == numbers.count else { return nil }
    self.season = season
    self.numbers = numbers
  }

  static func parse(_ raw: String, season: Int) -> Self? {
    let markers = raw.uppercased().matches(of: /(?:^|[^A-Z0-9])S([0-9]{1,3})[ ._-]*E([0-9]{1,4})(?:[ ]*-[ ]*E?([0-9]{1,4}))?(?![A-Z0-9])/)
    guard markers.count == 1, let marker = markers.first, Int(marker.1) == season,
      let first = Int(marker.2), first > 0 else { return nil }
    let last = marker.3.flatMap { Int($0) } ?? first
    guard last >= first, last - first < EpisodeTransferRecord.maximumEpisodesPerFile else { return nil }
    return Self(season: season, numbers: Array(first...last))
  }

  static func forSource(_ item: ServerMediaItem, name: String?, path: DiscPath?, season: Int, grouped: Bool) -> Self? {
    guard !grouped, item.seasonNumber == season else { return nil }
    let explicit = [name, path?.name].compactMap { $0.flatMap { parse($0, season: season) } }
    var ranges = Set(explicit)
    if let first = item.episodeNumber, let last = item.episodeNumberEnd, first > 0, last >= first,
      last - first < EpisodeTransferRecord.maximumEpisodesPerFile,
      let declared = Self(season: season, numbers: Array(first...last)) { ranges.insert(declared) }
    guard ranges.count <= 1 else { return nil }
    return ranges.first
  }

  static func seasonNumber(_ raw: String) -> Int? {
    guard let token = raw.uppercased().firstMatch(of: /(?:^|[^A-Z0-9])(?:SEASON[ ._-]*|S|第)([0-9]{1,3})(?=季|E[0-9]|[^A-Z0-9]|$)/)
    else { return nil }
    return Int(token.1)
  }
}

nonisolated struct DiscInventory: Codable, Equatable, Sendable {
  struct Entry: Codable, Equatable, Sendable {
    let root: DiscPath
    let range: DiscEpisodeRange?
    let verified: Bool
  }
  let work: DiscWork
  let entries: [Entry]
  let partial: Bool
  /// 面板已选定唯一候选。只省掉重复选盘，不能代替读盘核验或开放连播。
  var singleCandidate = false

  func candidates(for episode: MoviePilotEpisode?) -> [Entry] {
    guard let episode else { return work.season == nil ? entries : [] }
    guard episode.seasonNumber == work.season, let number = episode.episodeNumber,
      episode.tmdbEpisodeID != nil else { return [] }
    let known = entries.filter { $0.range?.numbers.contains(number) == true }
    return known.isEmpty ? entries.filter { $0.range == nil } : known
  }

  func queueStatus(_ episode: MoviePilotEpisode) -> EpisodeQueueStatus {
    let candidates = candidates(for: episode)
    guard !partial, candidates.count == 1, let disc = candidates.first, disc.verified, disc.range != nil else {
      return .unknown("无法确定下一集的蓝光节目，请在详情页选集")
    }
    return .playable(work.item(for: episode))
  }

  func covers(_ episode: MoviePilotEpisode) -> Bool {
    candidates(for: episode).contains { $0.verified && $0.range != nil }
  }

  /// 普通文件和不确定但允许起播的文件仍优先。范围未知的盘只出现在单集选项里。
  func fillsMissing(_ episode: MoviePilotEpisode, availability: EpisodeAvailability?, hasServer: Bool) -> Bool {
    guard covers(episode) else { return false }
    if !hasServer { return true }
    switch availability {
    case .notOnServer, .unmatched: return true
    default: return false
    }
  }

  @MainActor func target(_ queued: QueuedEpisode? = nil) -> PlaybackTarget? {
    guard !candidates(for: queued?.episode).isEmpty else { return nil }
    return .localDisc(self, queued)
  }
}

/// 仅表示 MP 账号自己的存储。没有媒体服务器条目时，播放器不能向任一同名服务器报告状态。
@MainActor
final class DiscLibraryConnection: MediaServerConnection {
  nonisolated deinit {}
  let cacheIdentity = UUID()
  let reportingIdentity: PlaybackReportingIdentity
  let serverName = "MoviePilot 本地原盘"
  let capabilities: ConnectionCapabilities = []
  let additionalPartsCache: AdditionalPartsCachePolicy = .independent
  let filePreparation: PlaybackFilePreparation = .itemOnly
  let usesUserData = false
  private let scope: PlaybackScope

  let inventory: DiscInventory?

  init(scope: PlaybackScope, inventory: DiscInventory? = nil) throws {
    self.inventory = inventory
    guard let api = scope.apiService, api.canReadLocalDisc, let url = URL(string: api.baseURL) else { throw DiscError.unavailable }
    self.scope = scope
    reportingIdentity = PlaybackReportingIdentity(server: url, userID: api.discAccount ?? "", namespace: "mp.local.bdmv")
  }

  func validateForReading() throws {
    try scope.check()
    guard let api = scope.apiService, api.canReadLocalDisc, (api.discAccount ?? "") == reportingIdentity.userID
    else { throw DiscError.scope }
  }

  func plan(for episode: QueuedEpisode?, media: MediaInfo? = nil, fromQueue: Bool = false) async throws -> PlaybackPlan {
    try validateForReading()
    guard let api = scope.apiService, let inventory,
      !inventory.candidates(for: episode?.episode).isEmpty else { throw DiscError.unavailable }
    let item = inventory.work.item(for: episode?.episode)
    var plan = PlaybackPlan.discOnly(item, on: self)
    plan.fromDiscQueue = fromQueue
    plan.episode = episode
    plan.workTMDBID = inventory.work.ids["tmdb"].flatMap(Int.init)
    if let episode {
      plan.moviePilot = PlaybackMetadataLookup.metadata(for: episode, api: api)
    } else if let media {
      guard DiscWork(media) == inventory.work else { throw DiscError.changed }
      plan.moviePilot = await PlaybackMetadataLookup.metadata(for: item, media: media, on: self, scope: scope)?.metadata
    }
    return plan
  }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? { nil }
  func items(ids: [String], includingMediaSources: Bool) async throws -> [ServerMediaItem] { [] }
  func searchItems(matching expected: LibraryItemExpectation, includingMediaSources: Bool) async throws -> ServerItemSearch {
    ServerItemSearch()
  }
  func episodes(seriesID: String) async throws -> ServerEpisodeRead { throw PlaybackError.notFound }
  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions { throw PlaybackError.notFound }
  func report(_ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices) async throws {}
  func finish(_ ending: PlaybackEnd) async {}
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {}
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
}
