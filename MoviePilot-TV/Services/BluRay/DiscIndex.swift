import Combine
import Foundation

/// 只缓存盘根线索。真正的媒体库范围、身份和盘内结构一律在点播时复核。
@MainActor
final class DiscIndex: ObservableObject {
  nonisolated enum Mode: String, Codable, CaseIterable {
    case automatic = "自动"
    case show = "始终显示"
    case hide = "隐藏"
  }

  nonisolated struct Record: Codable, Sendable {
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
    var completed: Date?
    var records: [Record] = []
    var searches: [DiscInventory] = []
  }

  @Published private(set) var otherLibrary = false
  @Published private(set) var updating = false
  @Published private(set) var message: String?
  let changes = PassthroughSubject<Void, Never>()
  private var archive: Archive?
  private var update: Task<Void, Never>?
  private var attempted = false

  func updateServers(_ servers: [PlaybackServer]) {
    let other = servers.contains { $0.isEnabled && !$0.type.isEmpty && $0.type.lowercased() != "emby" }
    if otherLibrary != other {
      otherLibrary = other
      changes.send()
    }
  }

  func offersSearch(_ api: APIService) -> Bool {
    guard api.canReadLocalDisc else { return false }
    switch api.accountData.decoded(Mode.self, for: .discSearchMode) ?? .automatic {
    case .automatic: return otherLibrary
    case .show: return true
    case .hide: return false
    }
  }

  private func load(_ api: APIService) -> Archive? {
    guard api.canReadLocalDisc, let account = api.discAccount else { return nil }
    if archive?.account != account {
      let saved = api.accountData.decoded(Archive.self, for: .discIndex)
      archive = saved?.account == account ? saved : Archive(account: account)
    }
    return archive
  }

  func lastUpdate(_ api: APIService) -> Date? { load(api)?.completed }

  func candidates(_ work: DiscWork, api: APIService) -> DiscInventory? {
    guard let data = load(api) else { return nil }
    let manual = data.searches.last { $0.work == work }
    var entries = manual?.entries.map { DiscInventory.Entry(root: $0.root, range: $0.range, verified: false) } ?? []
    if api.accessPolicy.canViewHistory {
      for record in data.records {
        guard let entry = record.entry(for: work) else { continue }
        if let existing = entries.firstIndex(where: { $0.root == entry.root }) {
          if entries[existing].range != entry.range {
            entries[existing] = .init(root: entry.root, range: nil, verified: false)
          }
        } else { entries.append(entry) }
      }
    }
    return entries.isEmpty ? nil : DiscInventory(work: work, entries: entries,
      partial: manual?.partial == true,
      singleCandidate: !work.ids.isEmpty && entries.count == 1 && manual?.entries.first?.verified != false)
  }

  func remember(_ inventory: DiscInventory, api: APIService) {
    guard !inventory.entries.isEmpty, var data = load(api) else { return }
    data.searches.removeAll { $0.work == inventory.work }
    data.searches.append(inventory)
    data.searches = Array(data.searches.suffix(128))
    save(data, api: api)
  }

  @discardableResult
  private func save(_ data: Archive, api: APIService) -> Bool {
    guard api.discAccount == data.account, api.canReadLocalDisc,
      api.accountData.save(data, for: .discIndex, policy: .maintenance) else { return false }
    archive = data
    changes.send()
    return true
  }

  func cancel() {
    update?.cancel()
  }

  /// 首次为需要补充片源的媒体库建立索引。手动更新与自动建立共用任务，不按影片重复翻页。
  func refresh(_ scope: PlaybackScope, manual: Bool = false) {
    guard update == nil, let api = scope.apiService, api.accessPolicy.canViewHistory,
      let data = load(api), manual || (otherLibrary && !attempted && data.completed == nil) else { return }
    attempted = true
    updating = true
    message = nil
    update = Task(priority: .utility) { [weak scope] in
      defer { self.update = nil; self.updating = false }
      do {
        guard let scope else { return }
        let records = try await Self.read { page, count in
          try scope.check()
          guard api.canReadLocalDisc, api.accessPolicy.canViewHistory, api.discAccount == data.account else {
            throw CancellationError()
          }
          return try await api.transferHistoryPage(DiscHistory.Page.self, page: page, count: count, title: nil, status: true)
        }
        try scope.check()
        guard api.accessPolicy.canViewHistory, var next = self.load(api), next.account == data.account else { return }
        next.records = records
        next.completed = Date()
        self.message = self.save(next, api: api) ? "蓝光索引已更新" : "无法保存蓝光索引"
      } catch {
        if !Task.isCancelled { self.message = "索引更新未完成，已保留原有记录" }
      }
    }
  }

  static func read(pageSize: Int = 500, page: (Int, Int) async throws -> DiscHistory.Page) async throws -> [Record] {
    var records = [Record]()
    var seen = Set<Int>()
    var total: Int?
    var number = 1
    while true {
      try Task.checkCancellation()
      let batch = try await page(number, pageSize)
      try Task.checkCancellation()
      if let count = batch.total {
        guard count >= 0, total == nil || total == count else { throw DiscError.incompleteSearch }
        total = count
      }
      for row in batch.list {
        guard let id = row.id, seen.insert(id).inserted else { throw DiscError.incompleteSearch }
        if let record = Record(row), record.mediaID != nil { records.append(record) }
      }
      if let total {
        if seen.count == total { return records }
        guard seen.count < total, !batch.list.isEmpty else { throw DiscError.incompleteSearch }
      } else if batch.list.isEmpty { return records }
      number += 1
    }
  }
}
