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
  var range: DiscEpisodeRange?
  let runtime: Double?
  var fromQueue = false
  /// 本次由用户选标题，跳过自动识别和已有选择。
  var asksAgain = false
  var displayNumber: Int?
  var sameOrder = true
  var unresolvedOrder = false
  var matchingGroups = Set<String>()
  var runtimes = [Int: Double]()

  /// 只按已对齐的季集号或本文件核实过的编号取片长，跨编排时不按显示顺序推算。
  mutating func includeRuntimes(_ queued: QueuedEpisode?, native: [Int: Int]? = nil) {
    guard let queued else { return }
    for episode in queued.seasonEpisodes {
      let mapped = episode.tmdbEpisodeID.flatMap { native?[$0] }
      guard let number = mapped ?? (sameOrder ? episode.episodeNumber : nil),
        let minutes = episode.runtimeMinutes, minutes > 0 else { continue }
      runtimes[number] = Double(minutes) * 60
    }
  }

  func matchesOtherGroup(_ record: DiscSearchStore.Record) -> Bool {
    guard let group = record.group, matchingGroups.contains(group) else { return false }
    return record.range?.numbers.contains(number) == true
  }

  private var requiresChoice: Bool { unresolvedOrder && range?.numbers.count != 1 }
  var queueRange: DiscEpisodeRange? { sameOrder ? range : nil }

  /// 先沿用这份文件按单集 ID 核实的位置。合并条目的起始集号只能定位盘，不能替代后续集。
  static func server(_ item: ServerMediaItem, name: String?, path: DiscPath?, queued: QueuedEpisode?,
    fromQueue: Bool) -> (list: EpisodeListKey, selector: Self)? {
    let display = queued?.episode
    let native = item.seasonNumber != nil && (item.episodeNumber ?? 0) > 0
    guard let season = native ? item.seasonNumber : display?.seasonNumber, season >= 0,
      let first = native ? item.episodeNumber : display?.episodeNumber, first > 0 else { return nil }
    let id = display?.tmdbEpisodeID
    let coverage = queued?.coverage
    let numbering = coverage?.numbering
    let matched = numbering.flatMap { source -> Int? in
      guard native, source.fileID == item.id, source.list.season == season, let id else { return nil }
      return source.numbers[id]
    }
    let group = native ? (matched != nil ? numbering?.list.episodeGroup : nil) : queued?.context.episodeGroup
    let list = EpisodeListKey(episodeGroup: group, season: season)
    let range = native ? DiscEpisodeRange.forSource(item, name: name, path: path, season: season) : nil
    let aligned = display == nil || (display?.seasonNumber == season && queued?.context.episodeGroup == group)
    let knownFirst = id != nil && (id == coverage?.firstID || id == item.tmdbEpisodeID)
    let combined = (coverage?.ids.count ?? 0) > 1 || (range?.numbers.count ?? 0) > 1
    let displayed = display?.episodeNumber
    let number = matched ?? (combined && aligned && !knownFirst ? displayed : nil) ?? first
    guard number > 0, range?.numbers.contains(number) != false else { return nil }
    // MP 详情有时只给起始集号，找到目录后才知道它是合盘。
    let unresolved = matched == nil && !knownFirst && display != nil && (!aligned || displayed == nil)
    let sameOrder = aligned && (display == nil || displayed == number) && !unresolved
    var selector = Self(number: number, range: range, runtime: display?.runtimeMinutes.map { Double($0) * 60 },
      fromQueue: fromQueue, displayNumber: displayed, sameOrder: sameOrder, unresolvedOrder: unresolved,
      matchingGroups: matched == nil ? [] : numbering?.matchingGroups ?? [])
    selector.includeRuntimes(queued, native: matched == nil ? nil : numbering?.numbers)
    return (list, selector)
  }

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
    guard !requiresChoice, complete, let numbers = range?.numbers, let index = numbers.firstIndex(of: number),
      !titles.isEmpty, titles.count <= 256 else { return nil }
    let valid = titles.filter { $0.durationSeconds.isFinite && $0.durationSeconds > 0 && $0.playlist != nil }
    guard valid.count == titles.count else { return nil }
    if numbers.count == 1 {
      let candidates = valid.filter { fits($0, runtime: runtime) }
      guard candidates.count == 1, let title = candidates.first,
        !valid.contains(where: { $0.durationSeconds > title.durationSeconds }) else { return nil }
      return title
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
      // 连续片段也可能只是片头和正片。逐集检查，缺片长时只接受组内长度相近的节目。
      var known = [Double]()
      var unknown = [Double]()
      for (episode, slot) in zip(numbers, order) {
        let expected = runtimes[episode] ?? (episode == number ? runtime : nil)
        let title = valid[slot]
        guard fits(title, runtime: expected) else { return nil }
        if (expected ?? 0) > 0 { known.append(title.durationSeconds) }
        else { unknown.append(title.durationSeconds) }
      }
      if !unknown.isEmpty {
        let lengths = (known.isEmpty ? unknown : known).sorted()
        let reference = lengths[lengths.count / 2]
        guard unknown.allSatisfy({ (reference * 0.5 ... reference * 2).contains($0) }) else { return nil }
      }
      return valid[order[index]]
    }
    return nil
  }

  private func fits(_ title: TitleInfo, runtime: Double?) -> Bool {
    guard let runtime, runtime > 0 else { return true }
    return abs(runtime - title.durationSeconds) <= max(90, runtime * 0.2)
  }

  struct Choice: Sendable {
    let title: TitleInfo
    var remember: String?

    @MainActor func save(using access: DiscAccess) async throws {
      guard let key = remember, let name = title.playlist else { return }
      try await access.checkAuthorization()
      guard let account = access.target.scope.apiService?.accountData else { throw DiscError.scope }
      guard var saved = try? (account.readDecoded([String: String].self, for: .bluRayPlaylists) ?? [:]) else {
        throw DiscError.memory
      }
      if saved.count >= 128, let old = saved.keys.first { saved[old] = nil }
      saved[key] = name
      guard account.save(saved, for: .bluRayPlaylists) else { throw DiscError.memory }
    }
  }

  func ranked(_ titles: [TitleInfo]) -> [TitleInfo] {
    let choices = titles.filter { $0.durationSeconds.isFinite && $0.durationSeconds > 0 && $0.playlist != nil }
    guard let runtime, runtime.isFinite, runtime > 0 else { return choices }
    return choices.sorted { abs($0.durationSeconds - runtime) < abs($1.durationSeconds - runtime) }
  }

  @MainActor func choose(_ titles: [TitleInfo], access: DiscAccess, fingerprint: Data,
    root: DiscPath?, automatic: TitleInfo? = nil) async throws -> Choice {
    let target = access.target
    try target.scope.check()
    let choices = ranked(titles)
    guard !choices.isEmpty else { throw DiscError.invalidTitle }
    var key: String?
    if !requiresChoice, let root, let identity = DiscWatchProgress.identity(of: target.item),
      let store = DiscWatchProgress.positions(on: target.connection, scope: target.scope) {
      let fields = [store.server, identity, target.version.uniqueSourceID ?? "", target.work?.group ?? "",
        String(target.work?.season ?? target.item.seasonNumber ?? -1), String(number), root.value, fingerprint.base64EncodedString()]
      let candidate = LibraryRecognitionHistory.digest(fields)
      key = candidate
      if !asksAgain, let saved = store.account.decoded([String: String].self, for: .bluRayPlaylists)?[candidate] {
        let matches = choices.filter { $0.playlist == saved }
        if matches.count == 1, let title = matches.first {
          guard !fromQueue || title.id == automatic?.id else { throw DiscError.changed }
          return Choice(title: title)
        }
      }
    }
    if !asksAgain, let automatic { return Choice(title: automatic) }
    guard !fromQueue else { throw PlaybackError.episodeUnavailable("没能确认下一集在盘里的位置，请在详情页选集") }
    return try await Self.prompt(choices, for: displayNumber ?? number, closest: closest(in: choices), access: access, key: key)
  }

  /// 片长明显最接近本集的标题。还有别的标题片长也对得上时不标，免得误导。
  func closest(in choices: [TitleInfo]) -> TitleInfo? {
    guard let runtime, runtime > 0 else { return nil }
    let matches = choices.filter { fits($0, runtime: runtime) }
    return matches.count == 1 ? matches.first : nil
  }

  @MainActor static func prompt(_ choices: [TitleInfo], for number: Int?, closest: TitleInfo? = nil, access: DiscAccess,
    key: String? = nil, incomplete: Bool = false) async throws -> Choice {
    let target = access.target
    guard !choices.isEmpty else { throw DiscError.invalidTitle }
    let counts = Dictionary(grouping: choices, by: \.playlist).mapValues(\.count)
    let options = choices.map { entry in
      let length = Duration.seconds(entry.durationSeconds).formatted(.runtime)
      return DiscPicker.Option(title: "标题 \(entry.id + 1) · \(length)",
        detail: [entry.id == closest?.id ? "片长最接近" : nil, entry.playlist ?? entry.name]
          .compactMap { $0 }.joined(separator: " · "),
        remembers: key != nil && counts[entry.playlist] == 1)
    }
    let decision = try await target.scope.discPicker.choose(options, work: target.item.seriesName ?? target.item.name,
      partial: false, host: target.pickerHost, canUseOriginal: target.offersOriginal,
      feedback: incomplete ? "有些标题没读出来。可以先选上面的，或退出后重试。" : nil,
      episodeNumber: number, playlist: true)
    if decision.original { throw DiscLookupMiss(reason: .missing) }
    guard let index = options.firstIndex(where: { $0.id == decision.id }) else { throw CancellationError() }
    try await access.revalidate()
    return Choice(title: choices[index], remember: options[index].remembers ? key : nil)
  }
}
