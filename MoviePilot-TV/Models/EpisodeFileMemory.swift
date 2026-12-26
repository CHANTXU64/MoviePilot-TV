import Foundation

/// 存在当前 MP 账号的偏好分区。只保留复核所需的标识和特征摘要。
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

    init?(_ candidate: EpisodeFileCandidate, owner: String, fresh: ServerMediaItem) {
      guard candidate.canRemember, let copy = candidate.item.seriesID,
        fresh.seriesID == copy, fresh.id == candidate.id.itemID,
        let season = fresh.seasonNumber, let number = fresh.episodeNumber else { return nil }
      series = candidate.series
      episode = candidate.episode
      server = candidate.id.server
      self.owner = owner
      self.copy = copy
      item = fresh.id
      let ids = fresh.externalIDs.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
      let features = [String(season), String(number), String(fresh.episodeNumberEnd ?? number),
                      fresh.episodeSeasonID ?? "", fresh.path ?? "", fresh.premiereDate ?? "", fresh.name ?? ""]
      fingerprint = LibraryRecognitionHistory.digest(features + ids + candidate.coverage.sorted().map(String.init))
    }
  }

  let data: AccountDataScope

  private func read() throws -> [Record] {
    guard let saved = try data.readData(for: .episodeFileMemory) else { return [] }
    return try JSONDecoder().decode([Record].self, from: saved)
  }

  func records(for series: Int) -> [Record] {
    (try? read())?.filter { $0.series == series } ?? []
  }

  /// 写入前重新取当前分区。撤销只能移除用户看到的那条，迟到的清理不能删除刚改过的选择。
  func remember(_ record: Record) -> Bool {
    guard var saved = try? read() else { return false }
    saved.removeAll {
      $0.series == record.series && $0.episode == record.episode && $0.owner == record.owner && $0.copy == record.copy
    }
    saved.append(record)
    return data.save(Array(saved.suffix(PlaybackMemoryCodec.entryLimit)), for: .episodeFileMemory, policy: .userIntent)
  }

  @discardableResult
  func remove(_ record: Record, policy: AccountPreferenceWritePolicy) -> Bool {
    guard var saved = try? read(), let index = saved.firstIndex(of: record) else { return false }
    saved.remove(at: index)
    return data.save(saved, for: .episodeFileMemory, policy: policy)
  }
}
