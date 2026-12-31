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

  func matchesMovie(_ ids: [String: String]) -> Bool {
    season == nil && self.ids.contains { ids[$0.key] == $0.value }
      && self.ids.allSatisfy { ids[$0.key] == nil || ids[$0.key] == $0.value }
  }

  var historyKey: DiscWorkKey { DiscWorkKey(ids: ids, titles: titles, type: type) }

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

  /// 「第 1–12 集」。中间缺集时分段写，不让人以为都有。
  var text: String {
    var parts = [ClosedRange<Int>]()
    for number in numbers {
      if let last = parts.last, last.upperBound + 1 == number { parts[parts.count - 1] = last.lowerBound...number }
      else { parts.append(number...number) }
    }
    let list = parts.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)–\($0.upperBound)" }
    return "第 \(list.joined(separator: "、")) 集"
  }

  static func parse(_ raw: String, season: Int) -> Self? {
    let markers = raw.uppercased().matches(of: /(?:^|[^A-Z0-9])S([0-9]{1,3})[ ._-]*E([0-9]{1,4})(?:[ ]*-[ ]*E?([0-9]{1,4}))?(?![A-Z0-9])/)
    guard markers.count == 1, let marker = markers.first, Int(marker.1) == season,
      let first = Int(marker.2), first > 0 else { return nil }
    let last = marker.3.flatMap { Int($0) } ?? first
    guard last >= first, last - first < EpisodeTransferRecord.maximumEpisodesPerFile else { return nil }
    return Self(season: season, numbers: Array(first...last))
  }

  static func forSource(_ item: ServerMediaItem, name: String?, path: DiscPath?, season: Int) -> Self? {
    guard item.seasonNumber == season else { return nil }
    let explicit = [name, path?.name].compactMap { $0.flatMap { parse($0, season: season) } }
    var ranges = Set(explicit)
    if let first = item.episodeNumber, let last = item.episodeNumberEnd, first > 0, last >= first,
      last - first < EpisodeTransferRecord.maximumEpisodesPerFile,
      let declared = Self(season: season, numbers: Array(first...last)) { ranges.insert(declared) }
    guard ranges.count <= 1 else { return nil }
    return ranges.first
  }

  static func seasonNumber(_ raw: String) -> Int? {
    if let token = raw.firstMatch(of: /第\s*([0-9]{1,3})\s*季/) { return Int(token.1) }
    guard let token = raw.uppercased().firstMatch(of: /(?:^|[^A-Z0-9])(?:SEASON[ ._-]*|S)([0-9]{1,3})(?=季|E[0-9]|[^A-Z0-9]|$)/)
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
  /// 按本片或本集筛选后仅剩一个候选时可免选。不能代替读盘核验或开放连播。
  var singleCandidate = false
  /// 部分查找沿用的目录，只作提示。重新读盘时仍按当前文件核对。
  var uncheckedRoots: Set<DiscPath>?
  /// 用户在播放面板里点选了这张盘，打开时不再问，也不沿用上次的选择。
  private(set) var isChosen = false
  /// 仅本次起播手动选择本集标题。
  var asksAgain = false
  /// 只用于从本机继续观看卡打开该盘，不写入搜索缓存，也不传给下一集。
  var resume: DiscHomeBookmark.Selection?
  // 只来自本会话已经开过且节目范围明确的盘，不能从整理记录、持久化查找结果恢复。
  var confirmedDiscs: [DiscPath: String] = [:]

  func fillsGap(_ episode: MoviePilotEpisode, entry: EpisodeEntry, hasServer: Bool) -> Bool {
    guard !confirmedDiscs.isEmpty, !partial, !entry.offersPlayback, !entry.trial.isInProgress else { return false }
    if hasServer {
      guard !entry.isCheckingAvailability else { return false }
      switch entry.availability {
      case .notOnServer, .localIndexUnavailable: break
      default: return false
      }
    }
    let options = candidates(for: episode)
    return options.count == 1 && options[0].verified && options[0].range != nil && confirmedDiscs[options[0].root] != nil
  }

  private enum CodingKeys: String, CodingKey { case work, entries, partial, singleCandidate, uncheckedRoots }

  func uncheckedEntries(from previous: [Entry]) -> [Entry] {
    guard partial else { return [] }
    let checked = Set(entries.map(\.root))
    return previous.filter { !checked.contains($0.root) }.map { Entry(root: $0.root, range: $0.range, verified: false) }
  }

  /// 手动补查只更新输入的目录，其他目录沿用本轮查找的核实状态。
  func addingMovieFolder(to previous: Self?) -> Self {
    guard work.season == nil, let previous, previous.work == work, let entry = entries.first else { return self }
    var unchecked = previous.uncheckedRoots ?? []
    unchecked.remove(entry.root)
    return Self(work: work, entries: [entry] + previous.entries.filter { $0.root != entry.root },
      partial: true, uncheckedRoots: unchecked)
  }

  func candidates(for episode: MoviePilotEpisode?) -> [Entry] {
    guard let episode else { return work.season == nil ? entries : [] }
    guard episode.seasonNumber == work.season, let number = episode.episodeNumber,
      episode.tmdbEpisodeID != nil else { return [] }
    return candidates(number: number)
  }

  /// 只有一张，又已核对是同一部作品时，不用再请用户选。
  func soleCandidate(in entries: [Entry]) -> Entry? {
    guard entries.count == 1, let entry = entries.first, entry.verified || singleCandidate else { return nil }
    return entry
  }

  /// 只打开面板显示的那张。自动沿用时仍须核对上次播放的盘指纹。
  func selecting(_ entry: Entry, explicitly: Bool) -> DiscInventory {
    var inventory = DiscInventory(work: work, entries: [entry], partial: partial, singleCandidate: singleCandidate)
    inventory.isChosen = explicitly
    if !explicitly { inventory.confirmedDiscs[entry.root] = confirmedDiscs[entry.root] }
    return inventory
  }

  func candidates(number: Int) -> [Entry] {
    let known = entries.filter { $0.range?.numbers.contains(number) == true }
    return known.isEmpty ? entries.filter { $0.range == nil } : known
  }

  func adjacent(_ direction: EpisodeNavigator.Direction, from queued: QueuedEpisode,
    currentItemID: String) async throws -> EpisodeNavigator.Outcome {
    let result = try await EpisodeNavigator.adjacent(direction, from: queued, currentItemID: currentItemID,
      currentSeasonOnly: true, loadSeason: { _ in queued.seasonEpisodes }, status: { queueStatus($0) })
    // 本地队列只核实了当前这张盘，盘外的集可能在下一张盘上。
    if direction == .next, result == .missing { return .stop("这张盘已播完，请在详情页选择下一集") }
    return result
  }

  func queueStatus(_ episode: MoviePilotEpisode) -> EpisodeQueueStatus {
    let candidates = candidates(for: episode)
    if !partial, candidates.isEmpty, episode.tmdbEpisodeID != nil, episode.seasonNumber == work.season,
      let number = episode.episodeNumber, number > 0, !entries.isEmpty,
      entries.allSatisfy({ $0.verified && $0.range?.season == work.season }) { return .absent }
    guard !partial, candidates.count == 1, let disc = candidates.first, disc.verified, disc.range != nil else {
      return .unknown("没能确认下一集在盘里的位置，请在详情页选集")
    }
    return .playable(work.item(for: episode))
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
  let serverName = "MoviePilot 蓝光原盘"
  let capabilities: ConnectionCapabilities = []
  let additionalPartsCache: AdditionalPartsCachePolicy = .independent
  let filePreparation: PlaybackFilePreparation = .itemOnly
  let usesUserData = false
  private let scope: PlaybackScope

  let inventory: DiscInventory?
  private(set) var selected: DiscInventory.Entry?
  private(set) var source: String?
  private(set) var backdrop: String?
  private(set) var poster: String?
  private(set) var queue: (inventory: DiscInventory, discID: String)?

  /// 只把当前已按播放列表核实过的这张盘交给队列。下一集重新开盘时核对盘和节目范围。
  func confirm(_ entry: DiscInventory.Entry, discID: String, range: DiscEpisodeRange?, fromQueue: Bool) throws {
    guard let inventory, inventory.entries.contains(where: { $0.root == entry.root }) else { throw DiscError.changed }
    if !fromQueue {
      if entry.verified, let expected = inventory.confirmedDiscs[entry.root], expected != discID {
        if let api = scope.apiService { scope.discSearch.discard(expected, root: entry.root, work: inventory.work, api: api) }
        throw DiscError.changed
      }
      selected = entry
      if let range, range == entry.range, range.season == inventory.work.season, !inventory.partial {
        scope.discSearch.confirm(work: inventory.work, entry: entry, discID: discID)
      }
    }
    guard let range, range.numbers.count > 1, range == entry.range, range.season == inventory.work.season else {
      if fromQueue { throw DiscError.changed }
      return
    }
    let selected = DiscInventory.Entry(root: entry.root, range: range, verified: true)
    if fromQueue {
      guard queue?.discID == discID, queue?.inventory.entries == [selected] else { throw DiscError.changed }
    } else {
      queue = (DiscInventory(work: inventory.work, entries: [selected], partial: false), discID)
    }
  }

  /// 查找可以借用管理员登录。直接播放没有媒体服务器条目的盘，仍要本人有读盘权限。
  private let searching: Bool

  init(scope: PlaybackScope, inventory: DiscInventory? = nil, searching: Bool = false) throws {
    self.inventory = inventory
    self.searching = searching
    guard let api = scope.apiService, searching ? api.canReadDiscs : api.canReadLocalDisc, let url = URL(string: api.baseURL) else { throw DiscError.unavailable }
    self.scope = scope
    reportingIdentity = PlaybackReportingIdentity(server: url, userID: api.discAccount ?? "", namespace: "mp.local.bdmv")
  }

  func validateForReading() throws {
    try scope.check()
    guard let api = scope.apiService, (api.discAccount ?? "") == reportingIdentity.userID,
      api.discAuthorization == .valid || (searching && api.adminSessionProxy?.discAuthorization == .valid)
    else { throw DiscError.scope }
  }

  func plan(for episode: QueuedEpisode?, media: MediaInfo? = nil, fromQueue: Bool = false) async throws -> PlaybackPlan {
    try validateForReading()
    guard let api = scope.apiService, let inventory,
      !inventory.candidates(for: episode?.episode).isEmpty else { throw DiscError.unavailable }
    if !fromQueue {
      source = media?.identity?.source ?? episode?.context.expected.primarySource
      backdrop = media?.backdrop_path
      poster = media?.poster_path ?? episode?.context.seriesPosterPath
      if let resume = inventory.resume {
        guard let store = DiscWatchProgress.positions(on: self, scope: scope),
          store.server == resume.partition, let position = store.all[resume.key],
          DiscHomeBookmark.current(resume.bookmark, key: resume.key, position: position, in: store) != nil
        else { throw DiscError.changed }
      }
    }
    let item = inventory.work.item(for: episode?.episode)
    var plan = PlaybackPlan.discOnly(item, on: self)
    plan.fromDiscQueue = fromQueue
    plan.episode = episode
    plan.episode?.coverage = EpisodeCoverage()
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
