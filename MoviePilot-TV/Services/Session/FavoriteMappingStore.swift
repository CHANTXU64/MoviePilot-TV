import Foundation

/// 只保存查实的媒体库编号。文件随账号清理，媒体服务器地址和账号只参与生成 namespace。
@MainActor
final class FavoriteMappingStore {
  nonisolated deinit {}

  nonisolated struct Series: Codable, Hashable, Sendable {
    let namespace: String
    let itemID: String
  }

  /// 使用实际查过的媒体库季号，避免自定义剧集组的显示集号指向别的文件。
  nonisolated struct Episode: Codable, Hashable, Sendable {
    let series: Series
    let season: Int
    let tmdbSeries: Int
    let tmdbEpisode: Int
  }

  private nonisolated struct Record<Value: Codable & Sendable>: Codable, Sendable {
    let value: Value
    let saved: Date

    func valid(at now: Date) -> Bool {
      let age = now.timeIntervalSince(saved)
      return age >= 0 && age < 30 * 86400
    }
  }

  private nonisolated struct Snapshot: Codable, Sendable {
    static let seasonLimit = 4096
    static let episodeLimit = 20_000
    var seasons: [Series: Record<[Int: String]>] = [:]
    var episodes: [Episode: Record<String>] = [:]

    private static func trim<Key: Hashable, Value: Codable & Sendable>(
      _ rows: inout [Key: Record<Value>], limit: Int, at now: Date
    ) {
      rows = rows.filter { $0.value.valid(at: now) }
      let excess = rows.count - limit
      guard excess > 0 else { return }
      if excess == 1, let oldest = rows.min(by: { $0.value.saved < $1.value.saved }) {
        rows[oldest.key] = nil
      } else {
        for entry in rows.sorted(by: { $0.value.saved < $1.value.saved }).prefix(excess) { rows[entry.key] = nil }
      }
    }

    mutating func trim(at now: Date) {
      Self.trim(&seasons, limit: Self.seasonLimit, at: now)
      Self.trim(&episodes, limit: Self.episodeLimit, at: now)
    }
  }

  private nonisolated static let io = DispatchQueue(label: "org.chantxu.MoviePilot-TV.favorite-mappings", qos: .utility)
  private var loading: Task<Snapshot, Never>?
  private var data = Snapshot()
  private weak var account: AccountDataScope?
  let file: URL?
  private let now: () -> Date

  init(account: AccountDataScope, now: @escaping () -> Date = Date.init) {
    self.account = account
    self.now = now
    file = account.favoriteMappingFile
    guard let file else { return }
    let date = now()
    loading = Task {
      await withCheckedContinuation { continuation in
        Self.io.async {
          var snapshot = (try? JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))) ?? Snapshot()
          snapshot.trim(at: date)
          continuation.resume(returning: snapshot)
        }
      }
    }
  }

  func prepare() async {
    guard let loading else { return }
    let snapshot = await loading.value
    guard self.loading != nil else { return }
    data = snapshot
    self.loading = nil
  }

  func seasons(for series: Series, needsFullCatalog: Bool) -> [Int: String]? {
    let date = now()
    guard let record = data.seasons[series], record.valid(at: date),
      !needsFullCatalog || date.timeIntervalSince(record.saved) < 600 else { return nil }
    return record.value
  }

  func episode(for key: Episode) -> String? {
    guard let record = data.episodes[key], record.valid(at: now()) else { return nil }
    return record.value
  }

  func record(_ ids: [Int: String], for series: Series) {
    guard !ids.isEmpty || data.seasons[series] != nil else { return }
    let date = now()
    if let old = data.seasons[series]?.value, old != ids {
      data.episodes = data.episodes.filter {
        $0.key.series != series || old[$0.key.season] == ids[$0.key.season]
      }
    }
    data.seasons[series] = ids.isEmpty ? nil : Record(value: ids, saved: date)
    if data.seasons.count > Snapshot.seasonLimit { data.trim(at: date) }
    save()
  }

  func record(_ id: String, for key: Episode) {
    let date = now()
    data.episodes[key] = Record(value: id, saved: date)
    if data.episodes.count > Snapshot.episodeLimit { data.trim(at: date) }
    save()
  }

  func forget(_ key: Episode) {
    if data.episodes.removeValue(forKey: key) != nil { save() }
  }

  /// 新清单里消失的文件或新增的同集多版本，会使旧的单文件对应关系失效。
  func reconcile(_ files: [ServerMediaItem], for series: Series, season: Int) {
    guard !data.episodes.isEmpty else { return }
    let groups = Dictionary(grouping: files, by: \.episodeNumber)
    let uniqueIDs = Set(groups.values.compactMap { $0.count == 1 ? $0.first?.id : nil })
    let byTMDB = Dictionary(grouping: files.compactMap(\.tmdbEpisodeID), by: { $0 })
    let stale: [Episode] = data.episodes.compactMap { key, record in
      guard key.series == series, key.season == season else { return nil }
      let duplicate = (byTMDB[key.tmdbEpisode]?.count ?? 0) > 1
      return duplicate || !uniqueIDs.contains(record.value) ? key : nil
    }
    guard !stale.isEmpty else { return }
    for key in stale { data.episodes[key] = nil }
    save()
  }

  /// 404 可能指向整剧、某一季或某个文件。清掉对应的关系，保留同号的其他服务器条目。
  func remove(itemID: String, namespace: String) -> Set<Series> {
    let parent = Series(namespace: namespace, itemID: itemID)
    let oldCount = data.seasons.count + data.episodes.count
    let affected = Set(data.seasons.compactMap { key, row in
      key.namespace == namespace && row.value.values.contains(itemID) ? key : nil
    })
    data.seasons[parent] = nil
    for key in affected { data.seasons[key] = nil }
    data.episodes = data.episodes.filter { key, row in
      key.series.namespace != namespace || (key.series != parent && !affected.contains(key.series) && row.value != itemID)
    }
    if oldCount != data.seasons.count + data.episodes.count { save() }
    return affected
  }

  private func save() {
    guard let file, account?.favoriteMappingFile == file else { return }
    Self.io.async { [data] in
      do {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(data).write(to: file, options: .atomic)
      } catch {
        Logger.warning("收藏季集编号缓存写入失败")
      }
    }
  }

  /// 账号目录删除前排空已提交的写入。
  nonisolated static func finishWrites() { io.sync {} }
}
