import Foundation

/// 媒体服务器、访问方式和用户的稳定摘要。已核实过实例的记忆需要同一实例才能复用。
nonisolated struct FileMemoryOwner: Codable, Equatable, Sendable {
  let key: String
  let instance: String?

  func matches(_ current: Self?) -> Bool {
    guard let current else { return false }
    return key == current.key && (instance == nil || instance == current.instance)
  }
}

/// 按当前 MP 账号存成文件。只保留复核所需的标识和特征摘要。
@MainActor
struct EpisodeFileMemory {
  struct Record: Codable, Equatable {
    let series: Int
    let episode: Int
    let server: String
    let owner: String
    let copy: String
    let item: String
    let fingerprint: String
    // 可选证据只用于复核，不参与记忆定位。未读到保存时的证据不能推断用户换过文件。
    let instance: String?
    let coverage: Set<Int>?
    let evidence: Set<String>?

    var memoryOwner: FileMemoryOwner { .init(key: owner, instance: instance) }

    func belongs(to scope: FileMemoryOwner) -> Bool { memoryOwner.matches(scope) }

    func verifies(_ saved: Record) -> Bool {
      fingerprint == saved.fingerprint && coverage == saved.coverage
        && (saved.evidence ?? []).isSubset(of: evidence ?? [])
    }

    init?(_ candidate: EpisodeFileCandidate, owner: FileMemoryOwner, fresh: ServerMediaItem) {
      guard candidate.canRemember, let copy = candidate.item.seriesID,
        fresh.seriesID == copy, fresh.id == candidate.id.itemID,
        let season = fresh.seasonNumber, let number = fresh.episodeNumber else { return nil }
      series = candidate.series
      episode = candidate.episode
      server = candidate.id.server
      self.copy = copy
      self.owner = owner.key
      instance = owner.instance
      item = fresh.id
      coverage = candidate.coverage.isEmpty ? nil : candidate.coverage
      fingerprint = LibraryRecognitionHistory.digest([
        String(season), String(number), String(fresh.episodeNumberEnd ?? number), fresh.path ?? ""
      ])
      var checks = Set(fresh.externalIDs.map { LibraryRecognitionHistory.digest(["id", $0.key, $0.value]) })
      if let id = fresh.episodeSeasonID { checks.insert(LibraryRecognitionHistory.digest(["season", id])) }
      if fresh.path == nil, let name = fresh.name {
        checks.insert(LibraryRecognitionHistory.digest(["name", name]))
      }
      evidence = checks
    }
  }

  let data: AccountDataScope

  /// 同一部剧下一集的文件会变。只记实际播放的服务器，集号和续播点始终重读。
  struct LastServer: Codable, Equatable {
    let series: Int
    let server: String
    let owner: FileMemoryOwner
  }

  private func serverHistory() throws -> [LastServer] {
    guard let raw = try data.readData(for: .lastPlayedSeriesServers) else { return [] }
    return (try? JSONDecoder().decode([LastServer].self, from: raw)) ?? []
  }

  func lastServer(for series: Int) -> LastServer? {
    try? serverHistory().first { $0.series == series }
  }

  func recordPlayback(series: Int, server: String, owner: FileMemoryOwner) {
    guard series > 0, var history = try? serverHistory() else { return }
    if let previous = history.first(where: { $0.series == series }), previous.owner.key == owner.key,
      previous.owner.instance != nil, owner.instance == nil { return }
    history.removeAll { $0.series == series }
    history.append(LastServer(series: series, server: server, owner: owner))
    _ = data.save(Array(history.suffix(PlaybackMemoryCodec.entryLimit)), for: .lastPlayedSeriesServers, policy: .maintenance)
  }

  private func read() throws -> [Record] {
    guard let saved = try data.readData(for: .episodeFileMemory) else { return [] }
    // 读取失败仍抛出，不能覆盖读不到的文件。损坏的内容只在用户再次保存时被替换。
    return (try? JSONDecoder().decode([Record].self, from: saved)) ?? []
  }

  /// 没有记录时不留空文件，否则它被系统清理后会误报记忆丢失。
  @discardableResult
  private func write(_ records: [Record], policy: AccountPreferenceWritePolicy) -> Bool {
    guard !records.isEmpty else { return data.setData(nil, for: .episodeFileMemory, policy: policy) }
    return data.save(records, for: .episodeFileMemory, policy: policy)
  }

  func records(for series: Int) -> [Record] {
    (try? read())?.filter { $0.series == series } ?? []
  }

  /// 两类记忆独立清除。即使另一项失败，也要立即通知已清除的剧集，重试时这些编号已经不在存储里。
  func clear() -> (clearedSeries: Set<Int>, succeeded: Bool) {
    let saved = (try? read()) ?? []
    let history = (try? serverHistory()) ?? []
    let clearedHistory = data.setData(nil, for: .lastPlayedSeriesServers) && data.data(for: .lastPlayedSeriesServers) == nil
    let clearedFiles = data.setData(nil, for: .episodeFileMemory, clearLossHistory: true)
      && data.data(for: .episodeFileMemory) == nil
    var series = Set<Int>()
    if clearedHistory { series.formUnion(history.map(\.series)) }
    if clearedFiles { series.formUnion(saved.map(\.series)) }
    return (series, clearedHistory && clearedFiles)
  }

  /// 写入前重新取当前分区。撤销只能移除用户看到的那条，迟到的清理不能删除刚改过的选择。
  func remember(_ record: Record) -> Bool {
    guard var saved = try? read() else { return false }
    saved.removeAll {
      $0.series == record.series && $0.episode == record.episode && $0.owner == record.owner && $0.copy == record.copy
    }
    saved.append(record)
    return write(Array(saved.suffix(PlaybackMemoryCodec.entryLimit)), policy: .userIntent)
  }

  /// 首次核实到服务器 ID 后原位补充，不能改变同集不同副本的优先级。
  func strengthen(_ record: Record, with current: Record) {
    guard record.instance == nil, current.instance != nil,
      var saved = try? read(), let index = saved.firstIndex(of: record) else { return }
    saved[index] = current
    write(saved, policy: .maintenance)
  }

  @discardableResult
  func remove(_ record: Record, policy: AccountPreferenceWritePolicy) -> Bool {
    guard var saved = try? read(), let index = saved.firstIndex(of: record) else { return false }
    saved.remove(at: index)
    return write(saved, policy: policy)
  }
}
