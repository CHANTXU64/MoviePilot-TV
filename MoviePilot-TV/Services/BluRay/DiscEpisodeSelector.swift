import AetherEngine
import Foundation

/// 同一服务器条目可以对应多张独立分集表。仅在核实分集后区分队列条目，网络请求仍用原条目 ID。
nonisolated struct DiscEpisodeProgram: Equatable, Sendable {
  let itemID: String
  let sourceID: String?
  let discID: String
  let range: DiscEpisodeRange

  func includes(_ episode: MoviePilotEpisode, item: ServerMediaItem) -> Bool {
    item.id == itemID && episode.seasonNumber == range.season && episode.tmdbEpisodeID != nil
      && episode.episodeNumber.map(range.numbers.contains) == true
  }

  func queueID(_ episode: MoviePilotEpisode) -> String {
    "bdmv.program.\(discID).\(episode.tmdbEpisodeID ?? 0)"
  }
}

/// 一条播放列表只对应整集时才可自动选中。合并集没有可靠结束边界时只提供整表选择。
nonisolated struct DiscEpisodeSelector: Sendable {
  let number: Int
  let range: DiscEpisodeRange?
  let runtime: Double?
  var fromQueue = false

  private struct Clip: Hashable {
    let id: String
    let start, end: UInt64
    let clock: Int
    init(_ clip: DiscClipInfo) {
      id = clip.clipID
      start = clip.inTicks
      end = clip.outTicks
      clock = clip.stcID
    }
  }

  func automatic(_ titles: [TitleInfo], complete: Bool) -> TitleInfo? {
    guard complete, let numbers = range?.numbers, let index = numbers.firstIndex(of: number),
      !titles.isEmpty, titles.count <= 256 else { return nil }
    let valid = titles.filter { $0.durationSeconds.isFinite && $0.durationSeconds > 0 && $0.playlist != nil }
    guard valid.count == titles.count else { return nil }
    if numbers.count == 1 {
      let candidates = valid.filter { fits($0) }
      return candidates.count == 1 ? candidates.first : nil
    }
    // 参考 Kodi 的 Play All 匹配。用片段及其裁剪区间反推顺序，忽略合集把首段接入时的连接标记。
    let clips = valid.map { $0.clips.map(Clip.init) }
    guard clips.allSatisfy({ !$0.isEmpty && $0.count <= 256 }) else { return nil }
    var orders = Set<[Int]>()
    for all in clips.indices where clips[all].count >= numbers.count {
      var order = [Int]()
      var offset = 0
      while offset < clips[all].count, order.count < numbers.count {
        let remaining = clips[all].dropFirst(offset)
        let matches = clips.indices.filter { $0 != all && remaining.starts(with: clips[$0]) }
        guard matches.count == 1, let next = matches.first, !order.contains(next) else { break }
        order.append(next)
        offset += clips[next].count
      }
      if offset == clips[all].count, order.count == numbers.count { orders.insert(order) }
    }
    if orders.count == 1, let order = orders.first {
      let title = valid[order[index]]
      return fits(title) ? title : nil
    }
    // 没有合集时只信数量吻合、编号连续、时长符合正片的唯一一组。不同剪辑或重复表不猜。
    guard orders.isEmpty, runtime != nil else { return nil }
    let group = valid.indices.filter { fits(valid[$0]) }.sorted { (valid[$0].playlist ?? "") < (valid[$1].playlist ?? "") }
    let ids = group.compactMap { valid[$0].playlist.flatMap { Int($0.prefix(5)) } }
    guard group.count == numbers.count, ids.count == group.count,
      zip(ids, ids.dropFirst()).allSatisfy({ $1 == $0 + 1 }),
      Set(group.map { clips[$0] }).count == group.count else { return nil }
    return valid[group[index]]
  }

  private func fits(_ title: TitleInfo) -> Bool {
    guard let runtime, runtime > 0 else { return true }
    return abs(runtime - title.durationSeconds) <= max(90, runtime * 0.2)
  }

  @MainActor func choose(_ titles: [TitleInfo], target: VerifiedPlaybackTarget) async throws -> TitleInfo {
    try target.scope.check()
    guard !fromQueue else { throw PlaybackError.episodeUnavailable("无法确认蓝光分集，请在详情页选择节目") }
    let choices = titles.filter { $0.durationSeconds.isFinite && $0.durationSeconds > 0 && $0.playlist != nil }
    guard !choices.isEmpty else { throw DiscError.invalidTitle }
    let options = choices.map { entry in
      let seconds = Int(min(999999, entry.durationSeconds))
      return DiscPicker.Option(id: UUID(), label: "\(entry.playlist ?? entry.name) · \(seconds / 60) 分 \(seconds % 60) 秒",
        canRemember: false)
    }
    let decision = try await target.scope.discPicker.choose(options, partial: false, host: target.pickerHost,
      canUseOriginal: target.offersOriginal, episodeNumber: number)
    if decision.original { throw DiscLookupMiss(reason: .missing) }
    guard let index = options.firstIndex(where: { $0.id == decision.id }) else { throw CancellationError() }
    try await target.revalidate()
    return choices[index]
  }
}
