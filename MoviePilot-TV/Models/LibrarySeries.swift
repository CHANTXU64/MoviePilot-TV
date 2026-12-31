import Foundation

/// 单部剧在当前会话中的确切归属。不能按片名或外部编号切换副本。
nonisolated struct LibrarySeries: Hashable, Sendable {
  let server: MediaLibraryServer
  let id: String
}

/// 详情和播放器共享同一次读取。条目编号用于定位，季集号只参与分组和排序。
nonisolated final class LibraryEpisodeDirectory: Equatable, Sendable {
  static func == (lhs: LibraryEpisodeDirectory, rhs: LibraryEpisodeDirectory) -> Bool { lhs === rhs }

  struct Season: Hashable, Sendable {
    let id: String?
    let number: Int?
  }

  struct Row: Identifiable, Sendable {
    enum Progress: Sendable { case unwatched, completed, resumable }
    let season: Season
    let copies: [ServerMediaItem]
    let item: ServerMediaItem
    let progress: Progress
    var id: String { copies[0].id }
  }

  struct Neighbor {
    let item: ServerMediaItem
    let recheck: Bool
  }

  let series: LibrarySeries
  let seasons: [Season]
  let titles: [Season: String]
  let rows: [Row]
  let continuation: ServerMediaItem?
  let gaps: [ServerEpisodeRead.Gap]
  let partial: Bool
  private let positions: [String: Int]

  init(series: LibrarySeries, read: ServerEpisodeRead, partial: Bool = false) {
    self.series = series
    self.partial = partial
    titles = read.seasonTitles
    var issues = read.gaps
    var ids = Set<String>()
    var files: [ServerMediaItem] = []
    for var file in read.items {
      guard file.kind == .episode, file.id.nilIfBlank != nil,
        file.seriesID == nil || file.seriesID == series.id, ids.insert(file.id).inserted else {
        issues.append(.init(season: file.seasonNumber, reason: "分集归属或编号冲突，请刷新剧集", kind: .conflictingIDs))
        continue
      }
      file.assignLibrarySeries(series.id)
      files.append(file)
    }
    gaps = issues
    var bySeason: [Season: [ServerMediaItem]] = [:]
    var order: [Season] = []
    // 空季也占据原列表中的位置，同号和未编号季沿用服务器顺序。
    for season in read.seasonOrder where bySeason[season] == nil {
      order.append(season)
      bySeason[season] = []
    }
    for file in files {
      let season = read.seasonOverrides[file.id] ?? Season(id: file.episodeSeasonID, number: file.seasonNumber)
      if bySeason[season] == nil { order.append(season) }
      bySeason[season, default: []].append(file)
    }
    func rank(_ number: Int?) -> Int {
      guard let number else { return Int.max - 1 }
      return number == 0 ? Int.max : number
    }
    order.sort { rank($0.number) < rank($1.number) }
    seasons = order
    var entries: [Row] = []
    var lookup: [String: Int] = [:]
    for season in order {
      var groups: [[ServerMediaItem]] = []
      var numbered: [Int: Int] = [:]
      let items = bySeason[season] ?? []
      for file in items {
        if let number = file.episodeNumber, let index = numbered[number] {
          groups[index].append(file)
        } else {
          if let number = file.episodeNumber { numbered[number] = groups.count }
          groups.append([file])
        }
      }
      if numbered.count == groups.count {
        groups.sort { ($0[0].episodeNumber ?? 0) < ($1[0].episodeNumber ?? 0) }
      }
      // 合并集只覆盖同一个原生季里的集号。保留日期，让新近重看的单集优先于已看完的合集。
      let completed = items.filter { $0.hasFile && $0.episodeNumberEnd != nil && $0.watchState.completed }
      for copies in groups {
        let playable = copies.filter(\.hasFile)
        var dates: [Date?] = []
        if let number = copies[0].episodeNumber {
          for file in completed {
            if let start = file.episodeNumber, let end = file.episodeNumberEnd, start < number, number <= end {
              dates.append(file.watchState.lastPlayedAt)
            }
          }
        }
        let reached = PlaybackEpisodeProgress.reachedCopy(in: playable, coveringDates: dates)
        let selected = reached?.file ?? playable.first ?? copies[0]
        let progress: Row.Progress = if let reached { reached.resumes ? .resumable : .completed }
          else { dates.isEmpty ? .unwatched : .completed }
        for file in copies { lookup[file.id] = entries.count }
        entries.append(Row(season: season, copies: copies, item: selected, progress: progress))
      }
    }
    rows = entries
    positions = lookup
    continuation = partial ? nil : Self.resume(in: Self.playable(entries), gaps: issues)
  }

  private static func playable(_ rows: [Row], season: Season? = nil) -> [Row] {
    if let season { return rows.filter { $0.season == season && $0.item.hasFile } }
    let regular = rows.filter { $0.season.number != 0 && $0.item.hasFile }
    return regular.isEmpty ? rows.filter { $0.item.hasFile } : regular
  }

  func matchingSeason(_ anchor: Season) -> Season? {
    if let id = anchor.id, seasons.contains(where: { $0.id != nil }) {
      return seasons.first { $0.id == id }
    }
    guard let number = anchor.number else { return nil }
    let matches = seasons.filter { $0.number == number }
    return matches.count == 1 ? matches.first : nil
  }

  /// 跳到下一集前，只核对最后看完的那一行和覆盖它的合并文件，避免把分卷首段当成整集。
  func lastWatchedCopies(in files: [ServerMediaItem], anchor: Season?) -> [Int] {
    let ordered = Self.playable(rows, season: anchor.flatMap(matchingSeason))
    guard let last = ordered.last(where: { $0.progress != .unwatched }), last.progress == .completed else { return [] }
    return files.indices.filter { i in
      let file = files[i]
      guard let row = row(containing: file.id), row.season == last.season, file.hasFile, file.watchState.completed
      else { return false }
      if row.id == last.id { return true }
      guard let number = last.item.episodeNumber, let start = file.episodeNumber, let end = file.episodeNumberEnd
      else { return false }
      return start < number && number <= end
    }
  }

  func continuation(in season: Season) -> ServerMediaItem? {
    guard !partial else { return nil }
    let relevant = gaps.filter { $0.kind == .conflictingIDs || $0.season == nil || $0.season == season.number }
    return Self.resume(in: Self.playable(rows, season: season), gaps: relevant)
  }

  /// 整剧和单季都按选集行的顺序推进。缺少原始季号的文件仍按所属季参与，起播时保留原始身份。
  private static func resume(in rows: [Row], gaps: [ServerEpisodeRead.Gap]) -> ServerMediaItem? {
    guard !gaps.contains(where: { $0.kind == .conflictingIDs }) else { return nil }
    let last = rows.lastIndex { $0.progress != .unwatched }
    if let last, rows[last].progress == .resumable { return rows[last].item }
    let start = last.map { rows.index(after: $0) } ?? rows.startIndex
    guard rows.indices.contains(start) else { return gaps.isEmpty ? rows.first?.item : nil }
    let next = rows[start]
    // 目录未读全时，不能跨过失败的季，也不能回到第一集。
    if !gaps.isEmpty {
      guard let end = next.season.number else { return nil }
      let from = last.flatMap { rows[$0].season.number } ?? 0
      if gaps.contains(where: { gap in
        guard let number = gap.season else { return true }
        return !(number == 0 && end > 0) && number >= from && number <= end
      }) { return nil }
    }
    return next.item
  }

  func row(containing itemID: String) -> Row? { positions[itemID].map { rows[$0] } }

  func file(_ id: String) -> ServerMediaItem? {
    row(containing: id)?.copies.first { $0.id == id }
  }

  func neighbor(_ direction: EpisodeNavigator.Direction, of id: String) throws -> Neighbor? {
    guard let index = positions[id], let current = file(id) else { throw PlaybackError.notFound }
    // 优先季还没核对合并范围。用户可以手选文件，但不能用它推断相邻集。
    guard !partial else { return nil }
    let season = rows[index].season
    var offset = index + direction.step
    while rows.indices.contains(offset) {
      let candidate = rows[offset]
      if (season.number == 0) != (candidate.season.number == 0) { break }
      if candidate.season == season {
        // 已经播过 E01–E03 时不把 E02/E03 的独立副本重复播一次。
        if direction == .next, let end = current.episodeNumberEnd,
          let number = candidate.item.episodeNumber, number <= end {
          offset += direction.step
          continue
        }
      }
      if let gap = gaps.first(where: { gap in
        guard let s = gap.season, let from = season.number, let to = candidate.season.number else { return true }
        return (min(from, to)...max(from, to)).contains(s) && (candidate.season != season || gap.kind != .possibleNextPage)
      }) { throw PlaybackError.episodeUnavailable(gap.reason) }
      guard candidate.item.hasFile else {
        throw PlaybackError.episodeUnavailable("这一集没有可播放的文件")
      }
      let end = current.episodeNumberEnd ?? current.episodeNumber
      let skipped = direction == .next && (candidate.season != season ||
        (end.flatMap { last in candidate.item.episodeNumber.map { $0 > last && $0 - 1 > last } } ?? false))
      return Neighbor(item: candidate.item, recheck: skipped)
    }
    if let gap = gaps.first(where: { gap in
      if direction == .previous, gap.kind == .possibleNextPage, let number = gap.season, number == season.number {
        return false
      }
      guard let first = season.number, let number = gap.season else { return true }
      if number == 0 || first == 0 { return number == first }
      return direction == .next ? number >= first : number <= first
    }) { throw PlaybackError.episodeUnavailable(gap.reason) }
    return nil
  }
}
