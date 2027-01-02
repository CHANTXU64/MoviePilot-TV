import Combine
import Foundation

/// 只缓存盘根线索。真正的媒体库范围、身份和盘内结构一律在点播时复核。
@MainActor
final class DiscSearchStore {
  nonisolated deinit {}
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

  /// 只在当前候选中还原选择。不能凭记忆增加路径、授予读取权或开启连播。
  private struct Choice: Codable {
    let work: DiscWork
    let episode: Int?
    let entry: DiscInventory.Entry
    let discID: String
  }

  private struct Archive: Codable {
    let account: String
    var searches: [DiscInventory] = []
    var choices: [Choice]?
  }

  private(set) var hasMoviePilotLibrary = false
  let changes = PassthroughSubject<Void, Never>()
  private var archive: Archive?
  private var confirmed: [(work: DiscWork, entry: DiscInventory.Entry, id: String)] = []

  func confirm(work: DiscWork, entry: DiscInventory.Entry, discID: String) {
    guard entry.range != nil, entry.range?.season == work.season else { return }
    confirmed.removeAll { $0.work == work && $0.entry.root == entry.root }
    confirmed.append((work, entry, discID))
    if confirmed.count > 64 { confirmed.removeFirst() }
    changes.send()
  }

  /// 旧播放请求不能撤销同一路径已经重新确认的新盘。
  func discard(_ discID: String, root: DiscPath, work: DiscWork, api: APIService) {
    guard var data = load(api) else { return }
    confirmed.removeAll { $0.work == work && $0.entry.root == root && $0.id == discID }
    let count = data.choices?.count
    data.choices?.removeAll { $0.work == work && $0.entry.root == root && $0.discID == discID }
    if data.choices?.count != count {
      archive = data
      api.accountData.save(data, for: .discSearchResults, policy: .maintenance)
    }
    changes.send()
  }

  func updateServers(_ servers: [PlaybackServer]) {
    let usesMoviePilot = servers.contains { $0.isEnabled && $0.access == .moviePilot }
    if hasMoviePilotLibrary != usesMoviePilot {
      hasMoviePilotLibrary = usesMoviePilot
      changes.send()
    }
  }

  func offersSearch(_ api: APIService) -> Bool {
    guard api.canOfferDiscSearch else { return false }
    switch PlaybackPreferences.discSearchMode {
    case .automatic: return hasMoviePilotLibrary
    case .show: return true
    case .hide: return false
    }
  }

  private func load(_ api: APIService) -> Archive? {
    guard api.canOfferDiscSearch, let account = api.discAccount else { return nil }
    if archive?.account != account {
      if archive != nil { confirmed.removeAll() }
      let saved: Archive?
      do { saved = try api.accountData.readDecoded(Archive.self, for: .discSearchResults) }
      catch { return nil }
      archive = saved?.account == account ? saved : Archive(account: account)
    }
    return archive
  }

  /// 清除本机选择不依赖当前读盘权限。保留查找结果和继续观看使用的书签。
  func clearChoices(_ api: APIService) -> Bool {
    let account = api.accountData
    let folders = account.setData(nil, for: .bluRayMemory)
    let playlists = account.setData(nil, for: .bluRayPlaylists)
    defer {
      archive = nil
      confirmed.removeAll()
      changes.send()
    }
    do {
      if var data = try account.readDecoded(Archive.self, for: .discSearchResults), data.choices?.isEmpty == false {
        data.choices = nil
        guard account.save(data, for: .discSearchResults) else { return false }
      }
    } catch { return false }
    return folders && playlists
  }

  func preferred(in inventory: DiscInventory, episode: MoviePilotEpisode?, api: APIService)
    -> (entry: DiscInventory.Entry, discID: String)? {
    guard let choice = load(api)?.choices?.last(where: {
      $0.work == inventory.work && $0.episode == episode?.tmdbEpisodeID
    }), let entry = inventory.candidates(for: episode).first(where: {
      $0.root == choice.entry.root && $0.range == choice.entry.range
    }) else { return nil }
    return (entry, choice.discID)
  }

  /// 盘打开后收尾：沿用的选择要还是原来那张盘，用户新选的记下来。
  func settle(_ disc: BluRayDisc, in inventory: DiscInventory, episode: MoviePilotEpisode?, entry: DiscInventory.Entry,
    expected: String?, picked: Bool, api: APIService, confirm: () throws -> Void = {}) throws {
    if let expected, expected != disc.discID {
      discard(expected, root: entry.root, work: inventory.work, api: api)
      throw DiscError.changed
    }
    try confirm()
    // 按别的编排编号的集不进这一季的记忆，不算保存失败。
    if picked, !inventory.work.ids.isEmpty, inventory.candidates(for: episode).contains(entry),
      !saveChoice(in: inventory, episode: episode, entry: entry, discID: disc.discID, api: api) {
      disc.selectionNotSaved()
    }
  }

  @discardableResult
  func saveChoice(in inventory: DiscInventory, episode: MoviePilotEpisode?, entry: DiscInventory.Entry,
    discID: String?, api: APIService) -> Bool {
    guard !inventory.work.ids.isEmpty, var data = load(api),
      inventory.candidates(for: episode).contains(entry) else { return false }
    var choices = data.choices ?? []
    choices.removeAll { $0.work == inventory.work && $0.episode == episode?.tmdbEpisodeID }
    if let discID {
      choices.append(Choice(work: inventory.work, episode: episode?.tmdbEpisodeID, entry: entry, discID: discID))
    }
    data.choices = Array(choices.suffix(128))
    guard api.accountData.save(data, for: .discSearchResults) else { return false }
    archive = data
    return true
  }

  func candidates(_ work: DiscWork, api: APIService, hints: [Record], incomplete: Bool = false) -> DiscInventory? {
    guard let data = load(api) else { return nil }
    let manual = data.searches.last { $0.work == work }
    var entries = manual?.entries.map { DiscInventory.Entry(root: $0.root, range: $0.range, verified: false) } ?? []
    if hasMoviePilotLibrary, api.canReadTransferHistory {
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
    // 不完整的整理记录不能证明唯一。手查核对过同一批目录时仍沿用手查结果。
    let confirmed = manual.map { saved in
      !work.ids.isEmpty && saved.entries.count == entries.count &&
        zip(saved.entries, entries).allSatisfy { $0.verified && $0.root == $1.root && $0.range == $1.range }
    } ?? false
    let partial = manual?.partial == true || (!confirmed && !hints.isEmpty && incomplete)
    // 电影按整部判断，剧集由打开时按本集过滤。任何一张盘范围未知时，不能证明本集只有一个候选。
    let complete = !partial && manual == nil && !work.ids.isEmpty && entries.allSatisfy { entry in
      let edition = DiscEdition(entry.root.editionLabel)
      guard !edition.conflict else { return false }
      if let season = work.season { return entry.range?.season == season }
      return entries.count == 1 && edition.number == nil
    }
    let skipPicker = confirmed || complete
    var discs: [DiscPath: String] = [:]
    for disc in self.confirmed where !partial && work == disc.work {
      guard let index = entries.firstIndex(where: { $0.root == disc.entry.root && $0.range == disc.entry.range }) else { continue }
      entries[index] = .init(root: disc.entry.root, range: disc.entry.range, verified: true)
      discs[disc.entry.root] = disc.id
    }
    return DiscInventory(work: work, entries: entries, partial: partial, singleCandidate: skipPicker,
      uncheckedRoots: manual?.uncheckedRoots, confirmedDiscs: discs)
  }

  func remember(_ result: DiscInventory, api: APIService, addingFolder: Bool = false) {
    guard var data = load(api) else { return }
    let previous = data.searches.last { $0.work == result.work }
    let inventory = addingFolder ? result.addingMovieFolder(to: previous) : result
    if inventory.partial, inventory.entries.isEmpty, previous == nil { return }
    if !inventory.partial {
      confirmed.removeAll { disc in
        disc.work == inventory.work && !inventory.entries.contains { $0.root == disc.entry.root && $0.range == disc.entry.range }
      }
      data.choices?.removeAll { choice in
        choice.work == inventory.work && !inventory.entries.contains {
          $0.root == choice.entry.root && $0.range == choice.entry.range
        }
      }
    }
    let old = inventory.uncheckedEntries(from: previous?.entries ?? []).prefix(max(0, 16 - inventory.entries.count))
    let entries = Array(inventory.entries.prefix(16)) + Array(old)
    let unchecked = (inventory.uncheckedRoots ?? []).union(old.map(\.root)).intersection(entries.map(\.root))
    data.searches.removeAll { $0.work == inventory.work }
    if !entries.isEmpty {
      data.searches.append(DiscInventory(work: inventory.work, entries: entries, partial: inventory.partial,
        uncheckedRoots: unchecked.isEmpty ? nil : unchecked))
      data.searches = Array(data.searches.suffix(128))
    }
    archive = data
    api.accountData.save(data, for: .discSearchResults, policy: .maintenance)
    changes.send()
  }
}
