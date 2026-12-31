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
    let season: Season
    let copies: [ServerMediaItem]
    let item: ServerMediaItem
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
      for copies in groups {
        let playable = copies.filter(\.hasFile)
        let selected = PlaybackEpisodeProgress.reachedCopy(in: playable, coveringDates: [])?.file
          ?? playable.first ?? copies[0]
        for file in copies { lookup[file.id] = entries.count }
        entries.append(Row(season: season, copies: copies, item: selected))
      }
    }
    rows = entries
    positions = lookup
    let next = PlaybackEpisodeProgress.upNext(in: files)
    let start = next?.episode ?? PlaybackEpisodeOrder.firstEpisode(in: files)
    let last = PlaybackEpisodeProgress.lastWatched(in: files)
    // 未读全时只采用能从这份清单确定的续播点，不能从失败的季跳到后面或误回第一集。
    if partial || issues.contains(where: { $0.kind == .conflictingIDs }) {
      continuation = nil
    } else if next?.resumes == true || issues.isEmpty {
      continuation = start
    } else if let end = start?.seasonNumber, (last == nil || next != nil),
      !issues.contains(where: { gap in
        guard let number = gap.season else { return true }
        if number == 0 && end > 0 { return false }
        return number >= (last?.seasonNumber ?? 0) && number <= end
      }) {
      continuation = start
    } else {
      continuation = nil
    }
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
