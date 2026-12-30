import Combine
import Foundation

/// 只缓存盘根线索。真正的媒体库范围、身份和盘内结构一律在点播时复核。
@MainActor
final class DiscSearchStore {
  nonisolated struct Record: Sendable {
    let root: DiscPath
    let source, mediaID: String?
    let season: Int?
    let group: String?
    let range: DiscEpisodeRange?

    init?(_ row: DiscHistory) {
      guard let root = row.root else { return nil }
      var range: DiscEpisodeRange?
      var season: Int?
      if row.type == "电视剧" {
        let placement = row.episode?.placement
        let fromPath = DiscEpisodeRange.seasonNumber(root.editionLabel)
        let declared = row.episode?.seasons.flatMap { EpisodeNumberText.ranges(in: $0, prefix: "S", single: true)?.first?.lowerBound }
        let seasons = [fromPath, declared, placement?.list.season].compactMap { $0 }
        guard let number = seasons.first, seasons.allSatisfy({ $0 == number }) else { return nil }
        season = number
        let path = DiscEpisodeRange.parse(root.name, season: number)
        let source = row.original.flatMap { DiscEpisodeRange.parse($0, season: number) }
        let recorded = placement.flatMap { DiscEpisodeRange(season: number, numbers: $0.episodes) }
        let known = Set([path, source, recorded].compactMap { $0 })
        guard known.count <= 1, row.episode?.episodeGroup?.nilIfBlank == nil || recorded != nil else { return nil }
        range = known.first
      }
      self.root = root
      source = row.mediaSource.map { ExternalMediaID.normalizedSource($0) }
      mediaID = source.flatMap { ExternalMediaID.valid(row.mediaID, source: $0) }
      self.season = season
      self.range = range
      group = row.episode?.episodeGroup?.nilIfBlank
    }

    func entry(for work: DiscWork) -> DiscInventory.Entry? {
      guard let source, let mediaID, work.ids[source] == mediaID,
        season == work.season, group == work.group else { return nil }
      return .init(root: root, range: range, verified: false)
    }
  }

  private struct Archive: Codable {
    let account: String
    var searches: [DiscInventory] = []
  }

  private(set) var otherLibrary = false
  let changes = PassthroughSubject<Void, Never>()
  private var archive: Archive?
  private var latestDisc: (work: DiscWork, entry: DiscInventory.Entry, id: String)?

  func confirm(work: DiscWork, entry: DiscInventory.Entry, discID: String) {
    guard entry.range != nil, entry.range?.season == work.season else { return }
    latestDisc = (work, entry, discID)
    changes.send()
  }

  func updateServers(_ servers: [PlaybackServer]) {
    let other = servers.contains { $0.isEnabled && !$0.type.isEmpty && $0.type.lowercased() != "emby" }
    if otherLibrary != other {
      otherLibrary = other
      changes.send()
    }
  }

  func offersSearch(_ api: APIService) -> Bool {
    guard api.canReadLocalDisc else { return false }
    switch PlaybackPreferences.discSearchMode {
    case .automatic: return otherLibrary
    case .show: return true
    case .hide: return false
    }
  }

  private func load(_ api: APIService) -> Archive? {
    guard api.canReadLocalDisc, let account = api.discAccount else { return nil }
    if archive?.account != account {
      let saved = api.accountData.decoded(Archive.self, for: .discSearchResults)
      archive = saved?.account == account ? saved : Archive(account: account)
    }
    return archive
  }

  func candidates(_ work: DiscWork, api: APIService, hints: [Record]) -> DiscInventory? {
    guard let data = load(api) else { return nil }
    let manual = data.searches.last { $0.work == work }
    var entries = manual?.entries.map { DiscInventory.Entry(root: $0.root, range: $0.range, verified: false) } ?? []
    if otherLibrary, api.accessPolicy.canViewHistory {
      for record in hints {
        guard let entry = record.entry(for: work) else { continue }
        if let existing = entries.firstIndex(where: { $0.root == entry.root }) {
          if entries[existing].range != entry.range {
            entries[existing] = .init(root: entry.root, range: nil, verified: false)
          }
        } else { entries.append(entry) }
      }
    }
    guard !entries.isEmpty else { return nil }
    // 按标题查询只提供线索。只有完整查找核实过同一批目录和集号时，才能免去重复确认。
    let confirmed = manual.map { saved in
      !saved.partial && !work.ids.isEmpty && saved.entries.count == entries.count &&
        zip(saved.entries, entries).allSatisfy { $0.verified && $0.root == $1.root && $0.range == $1.range }
    } ?? false
    var result = DiscInventory(work: work, entries: entries, partial: manual?.partial == true, singleCandidate: confirmed)
    if let latestDisc, work == latestDisc.work, !result.partial,
      let index = entries.firstIndex(where: { $0.root == latestDisc.entry.root && $0.range == latestDisc.entry.range }) {
      entries[index] = .init(root: entries[index].root, range: entries[index].range, verified: true)
      result = DiscInventory(work: work, entries: entries, partial: false, singleCandidate: confirmed,
        confirmedDiscID: latestDisc.id)
    }
    return result
  }

  func remember(_ inventory: DiscInventory, api: APIService) {
    guard !inventory.partial || !inventory.entries.isEmpty, var data = load(api) else { return }
    if latestDisc?.work == inventory.work { latestDisc = nil }
    var entries = inventory.entries
    if inventory.partial, let previous = data.searches.last(where: { $0.work == inventory.work }) {
      let checked = Set(entries.map(\.root))
      entries += previous.entries.filter { !checked.contains($0.root) }
    }
    data.searches.removeAll { $0.work == inventory.work }
    if !entries.isEmpty {
      data.searches.append(DiscInventory(work: inventory.work, entries: Array(entries.prefix(16)), partial: inventory.partial))
      data.searches = Array(data.searches.suffix(128))
    }
    archive = data
    api.accountData.save(data, for: .discSearchResults, policy: .maintenance)
    changes.send()
  }
}
