import CryptoKit
import Foundation

/// 把实际选中的 MP 目录和节目随已确认的进度保存。关联电影的书签只在原服务器分区恢复。
nonisolated struct DiscHomeBookmark: Codable, Sendable {
  struct Selection: Equatable, Sendable {
    let partition, key, playlist, timeline: String
    let bookmark: Data
  }

  private struct Episode: Codable, Sendable {
    let id, number: Int
    let name, still: String?
    let runtime: Int?

    init?(_ episode: MoviePilotEpisode) {
      guard let id = episode.tmdbEpisodeID, let number = episode.episodeNumber else { return nil }
      self.id = id
      self.number = number
      name = episode.name
      still = episode.stillPath
      runtime = episode.runtimeMinutes
    }

    var detail: TmdbEpisode {
      TmdbEpisode(id: id, episodeNumber: number, name: name, stillPath: still, runtime: runtime)
    }
  }

  private let work: DiscWork
  private let entry: DiscInventory.Entry
  private let playlist, timeline: String
  private let source, poster, backdrop: String?
  private(set) var originalLanguage: String?
  private let episodeID: Int?
  private let episodes: [Episode]

  init(work: DiscWork, entry: DiscInventory.Entry, playlist: String, timeline: String,
    source: String?, poster: String?, backdrop: String?, originalLanguage: String?,
    queued: QueuedEpisode?, verifiedRange: DiscEpisodeRange?) {
    self.work = work
    self.entry = entry
    self.playlist = playlist
    self.timeline = timeline
    self.source = source
    self.poster = poster
    self.backdrop = backdrop
    self.originalLanguage = TrackSelectionPolicy.originalAudioLanguage(originalLanguage)
    episodeID = queued?.episode.tmdbEpisodeID
    // 只保留已核实的同盘分集。手选节目只还原这一集，不据此猜测下一集。
    if let queued, let range = verifiedRange, range == entry.range, range.season == work.season {
      let list = queued.seasonEpisodes.filter { $0.seasonNumber == range.season }.compactMap(Episode.init)
        .filter { range.numbers.contains($0.number) }
      if list.map(\.number) == range.numbers, Set(list.map(\.id)).count == list.count,
        list.contains(where: { $0.id == queued.episode.tmdbEpisodeID && $0.number == queued.episode.episodeNumber }) {
        episodes = list
        return
      }
    }
    episodes = queued.flatMap { Episode($0.episode) }.map { [$0] } ?? []
  }

  private static func binding(_ partition: String, _ key: String) -> Data {
    DiscMemory.digest(["local-playback", partition, key])
  }

  @MainActor func sealed(in store: LocalWatchPositions, key: String) throws -> Data {
    let secret = try DiscMemory.bookmarkSecret(in: store.account)
    guard secret.count == 32 else { throw DiscError.memory }
    let bytes = try JSONEncoder().encode(self)
    let box = try AES.GCM.seal(bytes, using: SymmetricKey(data: secret), authenticating: Self.binding(store.server, key))
    guard let data = box.combined else { throw DiscError.memory }
    return data
  }

  private static func decode(_ data: Data, secret: Data, partition: String, key: String) throws -> Self {
    let box = try AES.GCM.SealedBox(combined: data)
    let bytes = try AES.GCM.open(box, using: SymmetricKey(data: secret), authenticating: binding(partition, key))
    return try JSONDecoder().decode(Self.self, from: bytes)
  }

  private func sameProgram(as other: Self) -> Bool {
    work.identity == other.work.identity && episodeID == other.episodeID && entry.root == other.entry.root
      && playlist == other.playlist && timeline == other.timeline
  }

  /// 仅补同一节目缺失的原始语言。目录、节目范围和本次展示信息仍用新核实的值。
  @MainActor mutating func restoreLanguage(from position: LocalWatchPositions.Position?, key: String,
    in store: LocalWatchPositions) {
    guard originalLanguage == nil, let position, let data = position.context?.discBookmark,
      let saved = Self.current(data, key: key, position: position, in: store), sameProgram(as: saved) else { return }
    originalLanguage = TrackSelectionPolicy.originalAudioLanguage(saved.originalLanguage)
  }

  /// 同一节目每次保存的密文都可能不同。旧卡和现存书签必须在同一分区、同一进度键下指向同一节目。
  @MainActor static func current(_ bookmark: Data, key: String, position: LocalWatchPositions.Position,
    in store: LocalWatchPositions) -> Self? {
    guard let context = position.context, context.partition == store.server, position.fraction != nil,
      let data = context.discBookmark, let secret = store.account.decoded(Data.self, for: .bluRayBookmarkKey),
      secret.count == 32, let record = try? decode(data, secret: secret, partition: store.server, key: key),
      LibraryRecognitionHistory.digest([context.identity, "playlist", record.timeline]) == key else { return nil }
    if data != bookmark {
      guard let prior = try? decode(bookmark, secret: secret, partition: store.server, key: key),
        prior.sameProgram(as: record)
      else { return nil }
    }
    return record
  }

  var movieRoot: DiscPath? { work.season == nil && episodeID == nil ? entry.root : nil }

  @MainActor static func movie(for context: LocalWatchPositions.Context, in store: LocalWatchPositions,
    positions: [String: LocalWatchPositions.Position]) -> (inventory: DiscInventory, position: LocalWatchPositions.Position)? {
    guard let bookmark = context.discBookmark, context.partition == store.server else { return nil }
    for (key, position) in positions {
      guard let saved = position.context, saved.itemID == context.itemID, saved.identity == context.identity,
        let data = saved.discBookmark, let record = current(bookmark, key: key, position: position, in: store),
        record.movieRoot != nil else { continue }
      return (record.inventory(partition: store.server, key: key, data: data), position)
    }
    return nil
  }

  @MainActor static func cards(in store: LocalWatchPositions, limit: Int) -> [MediaServerPlayItem] {
    readCards(in: store, limit: limit, newestOnly: true)
  }

  /// 每部剧只显示最近一集。移除时同时隐藏这部剧较早的入口，保留各集和各盘的实际进度。
  @MainActor static func hide(_ card: DiscHomeCard, in store: LocalWatchPositions) -> Bool {
    guard card.inventory.resume?.partition == store.server else { return false }
    let matching = readCards(in: store, limit: .max, newestOnly: false)
      .compactMap(\.discHomeCard).filter { $0.id == card.id }
    guard matching.first == card else { return false }
    return store.hideBookmarks(matching.compactMap { $0.inventory.resume?.key })
  }

  @MainActor private static func readCards(in store: LocalWatchPositions, limit: Int, newestOnly: Bool) -> [MediaServerPlayItem] {
    guard let secret = store.account.decoded(Data.self, for: .bluRayBookmarkKey), secret.count == 32 else { return [] }
    let positions = store.all.sorted {
      let lhs = $0.value.updatedAt ?? .distantPast, rhs = $1.value.updatedAt ?? .distantPast
      return lhs == rhs ? $0.key < $1.key : lhs > rhs
    }
    var items = [MediaServerPlayItem]()
    var seen = Set<String>()
    for (key, position) in positions {
      guard items.count < limit else { break }
      guard let context = position.context, context.partition == store.server, context.independent == true,
        let fraction = position.fraction, let data = context.discBookmark,
        let record = try? decode(data, secret: secret, partition: store.server, key: key),
        let card = record.card(context: context, key: key, data: data, watchedAt: position.updatedAt), !newestOnly || seen.insert(card.id).inserted else { continue }
      items.append(MediaServerPlayItem(disc: card, percent: fraction * 100))
    }
    return items
  }

  private func inventory(partition: String, key: String, data: Data) -> DiscInventory {
    var inventory = DiscInventory(work: work, entries: [entry], partial: false, singleCandidate: true)
    inventory.resume = Selection(partition: partition, key: key, playlist: playlist, timeline: timeline, bookmark: data)
    return inventory
  }

  @MainActor private func card(context: LocalWatchPositions.Context, key: String, data: Data, watchedAt: Date?) -> DiscHomeCard? {
    guard let partition = context.partition, let title = work.titles.first, !playlist.isEmpty,
      LibraryRecognitionHistory.digest([context.identity, "playlist", timeline]) == key else { return nil }
    let media = MediaInfo(tmdb_id: work.ids["tmdb"].flatMap(Int.init), douban_id: work.ids["douban"],
      bangumi_id: work.ids["bangumi"].flatMap(Int.init), anilist_id: work.ids["anilist"].flatMap(Int.init),
      imdb_id: work.ids["imdb"], tvdb_id: work.ids["tvdb"].flatMap(Int.init),
      source: source, media_id: source.flatMap { work.ids[ExternalMediaID.normalizedSource($0)] },
      title: title, original_title: work.titles.dropFirst().first, type: work.type, year: work.year,
      poster_path: poster, backdrop_path: backdrop, episode_group: work.group, original_language: originalLanguage)
    guard DiscWork(media, season: work.season, group: work.group) == work else { return nil }
    let queued: QueuedEpisode?
    if let season = work.season {
      let list = MoviePilotEpisode.list(episodes.map(\.detail), season: season)
      guard let episodeID, let episode = list.first(where: { $0.tmdbEpisodeID == episodeID }),
        let context = EpisodePlaybackContext(media: media, episodeGroup: work.group, seasons: [season], libraryItem: nil)
      else { return nil }
      queued = QueuedEpisode(context: context, episode: episode, seasonEpisodes: list)
    } else {
      guard episodeID == nil else { return nil }
      queued = nil
    }
    let item = work.item(for: queued?.episode)
    guard item.id == context.itemID, DiscWatchProgress.identity(of: item) == context.identity else { return nil }
    let inventory = inventory(partition: partition, key: key, data: data)
    guard inventory.target(queued) != nil else { return nil }
    // 每部剧显示最近未看完的一集。不同电影盘、不同正片保留各自的位置。
    let id = "local-bdmv-" + LibraryRecognitionHistory.digest([partition, queued == nil ? key : work.identity])
    let label = queued?.episode.episodeNumber.map { "蓝光原盘 · 第 \(work.season ?? 0) 季第 \($0) 集" }
      ?? DiscEdition.title(forSaved: context.label)
    return DiscHomeCard(id: id, title: title, label: label, media: media, inventory: inventory, episode: queued,
      watchedAt: watchedAt)
  }
}

/// 只在首页继续观看行使用，不参与服务器的条目解析、预热和跳转。
nonisolated final class DiscHomeCard: Equatable, Sendable {
  let id, title, label: String
  let media: MediaInfo
  let inventory: DiscInventory
  let episode: QueuedEpisode?
  let watchedAt: Date?

  init(id: String, title: String, label: String, media: MediaInfo, inventory: DiscInventory, episode: QueuedEpisode?,
    watchedAt: Date?) {
    self.id = id
    self.title = title
    self.label = label
    self.media = media
    self.inventory = inventory
    self.episode = episode
    self.watchedAt = watchedAt
  }

  static func == (lhs: DiscHomeCard, rhs: DiscHomeCard) -> Bool {
    lhs.id == rhs.id && lhs.inventory.resume == rhs.inventory.resume
  }
}
