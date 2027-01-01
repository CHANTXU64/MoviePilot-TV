import Foundation

/// 季集号属于文件所在的编号体系。只用本人清单中默认顺序无法放置的文件查其他编排。
nonisolated struct EpisodeGroupRecovery: Sendable {
  struct Position: Hashable, Sendable {
    let season: Int
    let number: Int

    init(season: Int, number: Int) {
      self.season = season
      self.number = number
    }

    init?(_ file: ServerMediaItem) {
      guard let season = file.seasonNumber, let number = file.episodeNumber else { return nil }
      self.init(season: season, number: number)
    }
  }

  /// 原生归属检查只能收紧找回资格。编排一致、日期相符也不能消除同文件的反证。
  struct Input: Equatable, Sendable {
    enum Restriction: Sendable { case externalID, needsDate, records, sharedPath }
    let item: ServerMediaItem
    let position: Position
    let restriction: Restriction?

    static func prepare(
      _ pending: [ServerMediaItem], evidence: EpisodeEvidence, transfers: EpisodeTransferEvidence, files: [ServerMediaItem],
      occupied: () -> Set<String>
    ) -> [Self] {
      guard !pending.isEmpty else { return [] }
      var positions: [String: Set<Position>] = [:]
      for file in pending {
        guard let path = file.path, let position = Position(file) else { continue }
        positions[EpisodeFilePath.normalized(path), default: []].insert(position)
      }
      let placed = positions.isEmpty ? [] : Set(occupied().map(EpisodeFilePath.normalized))
      let conflicts = positions.isEmpty ? [] : transfers.conflictingFiles(in: files)
      return pending.compactMap { file in
        guard let position = Position(file) else { return nil }
        let restriction: Restriction?
        let path = file.path.map(EpisodeFilePath.normalized)
        if let path, placed.contains(path) { return nil }
        if let path, (positions[path]?.count ?? 0) > 1 {
          restriction = .sharedPath
        } else if let path, conflicts.contains(path) {
          restriction = .records
        } else if evidence.lookups[file.id]?.leavesFileUnplaced == true {
          restriction = evidence.permitsDateMatch(for: file) ? .needsDate : .externalID
        } else {
          restriction = nil
        }
        return Self(item: file, position: position, restriction: restriction)
      }
    }
  }

  /// 编排表按季共享，媒体库清单按副本核实。表覆盖了某季，不能说明所有副本的这一季都已读到。
  struct Scope {
    typealias Copy = ServerEpisodeIndex.SeasonCopy
    private(set) var numbers: [Int: Set<Int>] = [:]
    private var copies = Set<Copy>()
    private let targets: Set<Int>
    var seasons: Set<Int> { Set(numbers.keys) }

    init(_ index: ServerEpisodeIndex, seeking ids: Set<Int> = []) {
      targets = ids.isEmpty ? [] : ids.subtracting(index.episodeIDs)
      for input in index.recoveryInputs {
        let file = input.item, position = input.position
        let end = max(position.number, file.episodeNumberEnd ?? position.number)
        numbers[position.season, default: []].formUnion(position.number...end)
        let copy = Copy(file, listedSeriesIDs: index.listedSeriesIDs)
        guard let id = copy.seriesID, index.copyCoverage.covers(file, in: id) else { continue }
        copies.insert(copy)
      }
    }

    /// 只在本人实际有文件的位置核对目标。跨编排时显示季号无法限定原生季，目标只决定是否补查。
    func uncoveredSeasons(in directory: EpisodeGroupRecovery) -> Set<Int> {
      var missing = targets
      var gaps = Set<Int>()
      for (season, episodes) in numbers {
        for number in episodes {
          guard let mappings = directory.entries[Position(season: season, number: number)] else {
            gaps.insert(season)
            continue
          }
          if !missing.isEmpty { missing.subtract(mappings.keys) }
        }
      }
      return missing.isEmpty ? gaps : seasons
    }

    func verifiedCopies(excluding failed: Set<Int>) -> Set<Copy> {
      copies.filter { copy in copy.season.map { !failed.contains($0) } == true }
    }
  }

  /// 仅记录本次登录实际找回过的文件。展示顺序可变，文件和原生位置必须仍在本人清单中。
  struct Previous {
    let destination: PlaybackServer.Destination
    let series: Int
    private struct File: Hashable {
      let id: String
      let copy: Scope.Copy
      let path: String?
      let number: Int?

      init(_ item: ServerMediaItem, in index: ServerEpisodeIndex) {
        id = item.id
        copy = Scope.Copy(item, listedSeriesIDs: index.listedSeriesIDs)
        path = item.path
        number = item.episodeNumber
      }
    }
    /// 只有起始集的不同解释会相互冲突。判缺时还要保护同一文件曾覆盖的后续集。
    struct IDs: Equatable, Sendable {
      var first = Set<Int>()
      var following = Set<Int>()

      func contains(_ id: Int) -> Bool { first.contains(id) || following.contains(id) }
    }
    private var ids: [File: IDs] = [:]

    init(destination: PlaybackServer.Destination, series: Int) {
      self.destination = destination
      self.series = series
    }

    func apply(to index: inout ServerEpisodeIndex) {
      for file in index.unplacedFiles {
        index.previousRecoveryIDs[file.id] = ids[File(file, in: index)]
      }
    }

    var isEmpty: Bool { ids.isEmpty }

    mutating func update(from index: ServerEpisodeIndex, verified: Set<Scope.Copy>) {
      ids = ids.filter { !verified.contains($0.key.copy) }
      for (episode, candidates) in index.uncertain {
        for candidate in candidates where candidate.match.recovery != nil {
          let file = File(candidate.item, in: index)
          guard verified.contains(file.copy) else { continue }
          if candidate.match.episode == file.number {
            ids[file, default: IDs()].first.insert(episode)
          } else {
            ids[file, default: IDs()].following.insert(episode)
            // 详情补出首集编号后，首集可能已在 confirmed 中。
            if let first = index.coverage(of: candidate.item).firstID {
              ids[file, default: IDs()].first.insert(first)
            }
          }
        }
      }
    }
  }

  /// 记录只提供编排线索。任何一条记录都不能证明本人能看到这份文件。
  struct Hints: Sendable {
    private(set) var groups: Set<String> = []
    private var orders: [Position: Set<String>] = [:]

    init(records: [EpisodeTransferRecord] = [], complete: Bool = false) {
      for record in records {
        guard let path = record.path, !path.hasSuffix("/"), !path.hasSuffix("\\"),
          Self.videoExtensions.contains((path as NSString).pathExtension.lowercased()),
          let placement = record.placement else { continue }
        let group = placement.list.episodeGroup ?? ""
        if !group.isEmpty { groups.insert(group) }
        guard complete else { continue }
        for number in placement.episodes {
          let position = Position(season: placement.list.season, number: number)
          orders[position, default: []].insert(group)
        }
      }
    }

    func supports(_ group: String, at position: Position) -> Bool {
      orders[position] == [group]
    }

    private static let videoExtensions: Set<String> = [
      "mkv", "mp4", "m4v", "mov", "avi", "wmv", "flv", "webm", "mpg", "mpeg", "ts", "m2ts", "m2t",
      "mts", "vob", "iso", "strm", "rmvb", "asf", "divx", "ogm", "3gp"
    ]
  }

  private struct Entry: Sendable {
    let group: String
    let episode: TmdbEpisode
  }
  /// 默认编号缺位的依据。空集表还需要季目录证明没有这一季。
  struct Native: Equatable, Sendable {
    let list: CoalescingCache<String, [TmdbEpisode]>.Observation
    let catalog: CoalescingCache<SessionScope.SeasonQuery, [TmdbSeason]>.Observation?

    @MainActor var superseded: Bool { list.isSuperseded || catalog?.isSuperseded == true }
    @MainActor var fallback: Bool { list.isRefreshFallback || catalog?.isRefreshFallback == true }
  }

  /// 文件的日期依据随单集身份保留，目录的有效性只约束本次开流。
  struct Dates: Equatable, Sendable {
    var values: Set<String> = []
    /// 非 nil 表示这份文件必须有日期佐证。详情复核时也必须能排除其余编排。
    var alternatives: Set<String>?
    /// 同季其他集支持的编排允许本集缺日期，详情补回的日期却不能指向已排除的另一集。
    var seasonalAlternatives: Set<String> = []
    var needsDetail: Bool { !values.isEmpty || !seasonalAlternatives.isEmpty }

    static func rulesOut(_ airDate: String?, for date: String?) -> Bool {
      if case .differs = AirDateCheck.compare(server: date, moviePilot: airDate) { return true }
      return false
    }

    func comparison(with date: String?) -> AirDateCheck {
      var result = AirDateCheck.unknown
      for value in values.sorted() {
        let check = AirDateCheck.compare(server: date, moviePilot: value)
        if case .differs = check { return check }
        if check == .matches { result = .matches }
      }
      return result
    }

    func conflict(with detail: ServerMediaItem) -> AirDateCheck? {
      guard detail.tmdbEpisodeID == nil else { return nil }
      let check = comparison(with: detail.premiereDate)
      if case .differs = check { return check }
      if seasonalAlternatives.contains(where: {
        AirDateCheck.compare(server: detail.premiereDate, moviePilot: $0) == .matches
      }) { return .unknown }
      if let alternatives {
        guard check == .matches, alternatives.allSatisfy({ Self.rulesOut($0, for: detail.premiereDate) })
        else { return .unknown }
      }
      return nil
    }
  }

  /// 默认编号缺位和其他编排的对应关系共同决定本季是否允许自动播放。
  struct Evidence: Equatable, Sendable {
    let native: Native
    var dates = Dates()
    /// 仅在本文件的这个季集位置指向同一单集 ID，不代表整季编排相同。
    var matchingGroups = Set<String>()
    let groups: CoalescingCache<String, [EpisodeGroup]>.Observation
    let catalogs: [String: CoalescingCache<String, [TmdbSeason]>.Observation]
    let lists: [EpisodeListKey: CoalescingCache<String, [TmdbEpisode]>.Observation]

    @MainActor var superseded: Bool {
      native.superseded || groups.isSuperseded || catalogs.values.contains(where: { $0.isSuperseded })
        || lists.values.contains(where: { $0.isSuperseded })
    }

    /// 旧表只可供展示。保留它的观测，后续有新表替换时仍要重新判断竞争关系。
    var excludedGroups = Set<String>()

    @MainActor var fallbackGroups: Set<String> {
      var failed = Set(catalogs.compactMap { $0.value.isRefreshFallback ? $0.key : nil })
      failed.formUnion(lists.compactMap { $0.value.isRefreshFallback ? $0.key.episodeGroup : nil })
      return failed
    }

    @MainActor var verified: Bool {
      !superseded && !native.fallback && !groups.isRefreshFallback && fallbackGroups.isSubset(of: excludedGroups)
        && !lists.contains { $0.key.episodeGroup == nil && $0.value.isRefreshFallback }
    }

    @MainActor func check() throws {
      guard verified else { throw PlaybackError.episodeUnavailable("分季顺序已变化或暂时无法核实，请重新核对") }
    }
  }
  private var entries: [Position: [Int: [Entry]]] = [:]
  /// 整个目录未就绪时不能提前决定编号。单组失败仍影响判缺，但不否定另一组独立核实的日期。
  private var incomplete = Set<Int>()
  private var failedGroups: [Int: Set<String>] = [:]
  var failedSeasons: Set<Int> { incomplete.union(failedGroups.keys) }

  mutating func include(group: String, season: Int, list: [TmdbEpisode], count: Int?) {
    var numbers: Set<Int> = []
    var ids: Set<Int> = []
    for episode in list {
      guard let number = episode.episodeNumber, number > 0, let id = episode.id, id > 0 else {
        failedGroups[season, default: []].insert(group)
        continue
      }
      if !numbers.insert(number).inserted || !ids.insert(id).inserted { failedGroups[season, default: []].insert(group) }
      let position = Position(season: season, number: number)
      entries[position, default: [:]][id, default: []].append(Entry(group: group, episode: episode))
    }
    // 集数来自同一组同一季的分集数组，缩短和增长都表示两份资料尚未对齐。
    if list.isEmpty || (count.map { $0 != list.count } ?? false) { failedGroups[season, default: []].insert(group) }
  }

  /// 按单集 ID 比较。一个 ID 可由多组支持，只有每个仍成立的来源都明确错期时才能排除它。
  private func uniqueMatch(
    in possible: [Int: [Entry]], excluding rejected: Set<String>, failed: Set<String>, date: String
  ) -> (id: Int, sources: [Entry], alternatives: Set<String>)? {
    var winner: (id: Int, sources: [Entry])?
    var alternatives = Set<String>()
    for (id, sources) in possible {
      let remaining = sources.filter { !rejected.contains($0.group) }
      let active = remaining.filter { !failed.contains($0.group) }
      if active.allSatisfy({ Dates.rulesOut($0.episode.airDate, for: date) }) {
        // 失败组不能胜出。若旧表已经给出另一个日期同样吻合的单集，仍须本人确认。
        if remaining.contains(where: {
          failed.contains($0.group) && AirDateCheck.compare(server: date, moviePilot: $0.episode.airDate) == .matches
        }) { return nil }
        alternatives.formUnion(active.compactMap(\.episode.airDate))
      } else {
        let values = Set(active.compactMap(\.episode.airDate))
        guard winner == nil, Dates(values: values).comparison(with: date) == .matches else { return nil }
        winner = (id, active)
      }
    }
    guard let winner else { return nil }
    return (winner.id, winner.sources, alternatives)
  }

  /// 按同副本同季的不同集号计票。多版本不增加票数，同日上线的一批集也不能构成日期序列。
  private struct SeasonDates {
    var serverDays: [Int: Set<Int>] = [:]
    var matches: [String: [Int: Int]] = [:]
    var conflicts: [String: Set<Int>] = [:]

    mutating func include(_ position: Position, date: String, sources: [Int: [Entry]]) {
      guard let day = AirDateCheck.day(date)?.number else { return }
      serverDays[position.number, default: []].insert(day)
      for entry in sources.values.joined() {
        switch AirDateCheck.compare(server: date, moviePilot: entry.episode.airDate) {
        case .matches:
          matches[entry.group, default: [:]][position.number] = AirDateCheck.day(entry.episode.airDate)?.number
        case .differs:
          conflicts[entry.group, default: []].insert(position.number)
        case .unknown: break
        }
      }
    }

    /// 至少三个不同播出日、过半有日期的位置吻合，并且没有反证。
    /// 只排除在同一批位置上明确错期的竞争组，缺少资料仍算未知。
    func resolve(_ possible: [Int: [Entry]], excluding rejected: Set<String>) -> (Int, [Entry])? {
      for (id, entries) in possible {
        let rivals = possible.filter { $0.key != id }.values.joined().map(\.group)
        let winners = entries.filter { source in
          guard !rejected.contains(source.group), conflicts[source.group] == nil,
            let rows = matches[source.group]?.filter({ serverDays[$0.key]?.count == 1 }),
            rows.count * 2 > serverDays.count, Set(rows.values).count >= 3,
            Set(rows.keys.compactMap { serverDays[$0]?.first }).count >= 3
          else { return false }
          return rivals.allSatisfy { rejected.contains($0) || conflicts[$0]?.isDisjoint(with: rows.keys) == false }
        }
        if !winners.isEmpty { return (id, winners) }
      }
      return nil
    }
  }

  /// 文件首集相同的编排仍可能在后续集分叉。只有每个位置都得到相同的单集编号，才采用整段范围。
  private func combinedFollowers(of input: Input, groups: Set<String>) -> [(id: Int, number: Int)] {
    let position = input.position
    guard input.item.isEpisodeSummary, let last = input.item.episodeNumberEnd,
      last > position.number, !groups.isEmpty else { return [] }
    var result: [(Int, Int)] = []
    for number in (position.number + 1)...last {
      guard let options = entries[Position(season: position.season, number: number)],
        let id = options.first(where: { groups.isSubset(of: $0.value.map(\.group)) })?.key else { return [] }
      result.append((id, number))
    }
    return result
  }

  /// 先收齐同一个文件在各套编号中的解释，再过滤本服已有的集。否则已命中集会把二选一误变成唯一。
  func applying(
    to original: ServerEpisodeIndex, hints: Hints, manual: Bool = false, unverified: Set<Int> = [],
    superseded: Set<Int> = [], evidence: [Int: Evidence] = [:]
  ) -> ServerEpisodeIndex {
    var result = original
    result.checkingGroups = false
    var failures = failedGroups
    for (season, proof) in evidence where !proof.excludedGroups.isEmpty {
      failures[season, default: []].formUnion(proof.excludedGroups)
    }
    let unavailable = incomplete.union(unverified).union(superseded)
    result.recoveryFailures = unavailable.union(failures.keys)
    // 同一副本同一季已核实的单集可以反驳编排。合并文件只用首集，不能用覆盖到的后续集反驳首集。
    var contradicted: [ServerEpisodeIndex.SeasonCopy: Set<String>] = [:]
    var placed = Set<String>()
    for (id, files) in original.confirmed {
      for file in files {
        placed.insert(file.id)
        guard let position = Position(file), let alternatives = entries[position],
          file.tmdbEpisodeID.map({ $0 == id }) ?? (original.coverageByFile[file.id] == nil) else { continue }
        let copy = ServerEpisodeIndex.SeasonCopy(file, listedSeriesIDs: original.listedSeriesIDs)
        for (other, sources) in alternatives where other != id {
          contradicted[copy, default: []].formUnion(sources.map(\.group))
        }
      }
    }
    var seasons: [ServerEpisodeIndex.SeasonCopy: SeasonDates] = [:]
    if !manual {
      for input in original.recoveryInputs where input.restriction == nil && !placed.contains(input.item.id) {
        guard !result.recoveryFailures.contains(input.position.season),
          let date = input.item.premiereDate, AirDateCheck.day(date) != nil,
          let sources = entries[input.position] else { continue }
        let copy = ServerEpisodeIndex.SeasonCopy(input.item, listedSeriesIDs: original.listedSeriesIDs)
        guard copy.seriesID != nil else { continue }
        seasons[copy, default: .init()].include(input.position, date: date, sources: sources)
      }
    }
    var candidates: [Int: [ServerEpisodeIndex.UncertainFile]] = [:]
    var proofs: [String: Evidence] = [:]
    for input in original.recoveryInputs {
      let file = input.item, position = input.position
      if result.recoveryFailures.contains(position.season), !superseded.contains(position.season),
        let last = file.episodeNumberEnd, last > position.number {
        let followers = (position.number + 1)...last
        let options = followers.compactMap { entries[Position(season: position.season, number: $0)] }
        if options.count == followers.count {
          result.possibleFollowerIDs[file.id] = Set(options.flatMap(\.keys))
        }
      }
      guard !superseded.contains(position.season), var possible = entries[position] else { continue }
      if let known = file.tmdbEpisodeID {
        guard let sources = possible[known] else { continue }
        possible = [known: sources]
      } else if placed.contains(file.id) { continue }
      let copy = ServerEpisodeIndex.SeasonCopy(file, listedSeriesIDs: original.listedSeriesIDs)
      let rejected = contradicted[copy] ?? []
      let blocked = manual || unavailable.contains(position.season)
      let failed = failures[position.season] ?? []
      let needsDate = input.restriction == .needsDate
      let canResolve = !blocked && (input.restriction == nil || needsDate)
      var bySeason = false
      var alternatives: Set<String>?
      var seasonalAlternatives = Set<String>()
      if canResolve, possible.count > 1 || !failed.isEmpty, let date = file.premiereDate?.nilIfBlank {
        // 仅按本文件判断。未读到其他组的分集表时，仍保留上一次核实过的不同归属。
        if let winner = uniqueMatch(in: possible, excluding: rejected, failed: failed, date: date),
          failed.isEmpty || (original.previousRecoveryIDs[file.id]?.first.isSubset(of: [winner.id]) ?? true) {
          possible = [winner.id: winner.sources]
          alternatives = winner.alternatives
        }
      } else if canResolve, !needsDate, failed.isEmpty, file.premiereDate?.nilIfBlank == nil,
        let (id, sources) = seasons[copy]?.resolve(possible, excluding: rejected) {
        let rivals = possible.filter { $0.key != id }.values.joined()
        seasonalAlternatives = Set(rivals.filter { !rejected.contains($0.group) }.compactMap(\.episode.airDate))
        possible = [id: sources]
        bySeason = true
      }
      for (id, sources) in possible {
        guard let entry = sources.min(by: { $0.group < $1.group }) else { continue }
        let dates = Dates(
          values: Set(sources.compactMap(\.episode.airDate)), alternatives: alternatives,
          seasonalAlternatives: seasonalAlternatives)
        let date = dates.comparison(with: file.premiereDate)
        // MP 与媒体库可能使用不同译名或繁简版本，标题差异本身不能推翻唯一的编号对应。
        let needsConfirmation = (!failed.isEmpty && alternatives == nil) || (needsDate && date != .matches)
        let state: UncertainEpisodeMatch.Recovery
        if input.restriction == .records || input.restriction == .sharedPath {
          state = .conflict
        } else if input.restriction == .externalID || blocked || needsConfirmation || possible.count != 1 {
          state = .ambiguous
        } else if case .differs = date {
          state = .conflict
        } else if sources.allSatisfy({ rejected.contains($0.group) }) {
          state = .conflict
        } else {
          state = date == .matches || bySeason ? .dated : .numbered
        }
        let match = UncertainEpisodeMatch(
          season: position.season, episode: position.number, episodeGroup: entry.group, airDate: date,
          serverHasNoMetadata: file.externalIDs.isEmpty && file.premiereDate == nil,
          numberingConflict: input.restriction == .records, pathConflict: input.restriction == .sharedPath,
          recovery: state, preferredByHistory: state != .conflict && sources.contains { hints.supports($0.group, at: position) })
        let active = Set(sources.map(\.group)).subtracting(rejected).subtracting(failed)
        let followers = !match.requiresManualConfirmation && failed.isEmpty
          ? combinedFollowers(of: input, groups: active) : []
        if file.tmdbEpisodeID != nil && followers.isEmpty { continue }
        if var proof = evidence[position.season] {
          // 只给自动落位的文件保留日期依据，转为本集首选后仍随同一份文件复核。
          if !match.requiresManualConfirmation {
            proof.dates = dates
            proof.matchingGroups = active
            for next in followers {
              let follower = UncertainEpisodeMatch(
                season: position.season, episode: next.number, episodeGroup: entry.group, airDate: date,
                serverHasNoMetadata: match.serverHasNoMetadata, recovery: state, preferredByHistory: match.preferredByHistory)
              candidates[next.id, default: []].append(.init(item: file, match: follower))
            }
          } else {
            proof.excludedGroups.removeAll()
          }
          proofs[file.id] = proof
        }
        candidates[id, default: []].append(.init(item: file, match: match))
      }
    }
    for (id, files) in candidates { result.addRecovered(files, for: id, evidence: proofs) }
    return result
  }

  struct AbsoluteSeason {
    let episodes: [Int: TmdbEpisode]
    private let airDays: [Int?: [TmdbEpisode]]

    init?(_ list: [TmdbEpisode], season: Int, count: Int?) {
      guard list.count == count, !list.isEmpty else { return nil }
      var rows: [Int: TmdbEpisode] = [:]
      var ids = Set<Int>()
      for row in list {
        guard row.seasonNumber == season, let id = row.id, id > 0, ids.insert(id).inserted,
          let number = row.episodeNumber, (1...list.count).contains(number), rows[number] == nil else { return nil }
        rows[number] = row
      }
      episodes = rows
      airDays = Dictionary(grouping: list) { AirDateCheck.day($0.airDate)?.number }
    }

    /// 详情可能给出与清单不同的日期。只保留日期容差范围会重叠的竞争集，避免每份文件遍历整季。
    func dates(for episode: TmdbEpisode, matching file: ServerMediaItem) -> Dates? {
      guard airDays[nil] == nil, let date = episode.airDate, let day = AirDateCheck.day(date)?.number,
        AirDateCheck.compare(server: file.premiereDate, moviePilot: date) == .matches else { return nil }
      let margin = AirDateCheck.toleranceDays * 2
      var rivals = Set<String>()
      for nearby in (day - margin)...(day + margin) {
        for other in airDays[nearby] ?? [] where other.id != episode.id {
          guard let value = other.airDate, Dates.rulesOut(value, for: file.premiereDate) else { return nil }
          rivals.insert(value)
        }
      }
      return .init(values: [date], alternatives: rivals)
    }
  }

  /// 只处理原生编号缺位、且其他剧集组也没有解释的单集。文件可能全放在第一季，
  /// 也可能已按季存放但仍使用从第 1 季起算的连续集号。
  @MainActor
  func addingAbsoluteEpisodes(
    to index: ServerEpisodeIndex, reads: MoviePilotReads, seeking ids: Set<Int>, targets: [MoviePilotEpisode]
  ) async throws -> ServerEpisodeIndex {
    let positions = Set(targets.compactMap { episode in
      episode.episodeNumber.map { Position(season: episode.seasonNumber, number: $0) }
    })
    guard targets.isEmpty || positions.contains(where: { $0.season > 1 }) else { return index }
    let pending = index.recoveryInputs.filter { input in
      let file = input.item
      return (input.restriction == nil || input.restriction == .needsDate) && file.tmdbEpisodeID == nil
        && input.position.season > 0 && input.position.number > 1
        && ServerEpisodeIndex.SeasonCopy(file, listedSeriesIDs: index.listedSeriesIDs).seriesID != nil
        && (file.episodeNumberEnd == nil || file.episodeNumberEnd == file.episodeNumber)
        && AirDateCheck.day(file.premiereDate) != nil && entries[input.position] == nil
        && index.nativeEvidence[input.position.season] != nil
        && !index.recoveryFailures.contains(input.position.season)
    }
    guard !pending.isEmpty else { return index }
    let catalog: [TmdbSeason]
    do { catalog = try await reads.seasons(episodeGroup: nil) }
    catch {
      try Task.checkCancellation()
      return index
    }
    let candidates = Self.absolutePositions(pending, catalog: catalog).filter {
      positions.isEmpty || positions.contains(Position(season: $0.season, number: $0.number))
    }
    guard !candidates.isEmpty else { return index }
    let seasons = Set(candidates.map(\.season))
    let keys = seasons.sorted().map { EpisodeListKey(episodeGroup: nil, season: $0) }
    let tables = try await EpisodeMatchLoader.readBatch(keys) { try await reads.seasonList($0) }
    var verified: [Int: AbsoluteSeason] = [:]
    for (key, value) in tables {
      guard let list = try? value.get() else { continue }
      let count = catalog.first { $0.season_number == key.season }?.episode_count
      verified[key.season] = AbsoluteSeason(list, season: key.season, count: count)
    }
    var files: [Int: [ServerEpisodeIndex.UncertainFile]] = [:]
    var proofs: [String: Evidence] = [:]
    var evidence: [Int: [Int: Evidence]] = [:]
    for candidate in candidates {
      let source = candidate.input.position
      let file = candidate.input.item
      guard let count = catalog.first(where: { $0.season_number == source.season })?.episode_count, source.number > count,
        let target = verified[candidate.season], let episode = target.episodes[candidate.number],
        let id = episode.id, ids.contains(id), let dates = target.dates(for: episode, matching: file)
      else { continue }
      if evidence[source.season]?[candidate.season] == nil {
        evidence[source.season, default: [:]][candidate.season] = reads.evidence(
          for: source.season, native: index.nativeEvidence[source.season], manualGroup: nil,
          absoluteSeason: candidate.season, catalog: catalog)
      }
      guard var proof = evidence[source.season]?[candidate.season], proof.verified else { continue }
      proof.dates = dates
      proofs[file.id] = proof
      let match = UncertainEpisodeMatch(
        season: source.season, episode: source.number, episodeGroup: nil, airDate: .matches, recovery: .dated)
      files[id, default: []].append(.init(item: file, match: match))
    }
    var result = index
    for (id, choices) in files { result.addRecovered(choices, for: id, evidence: proofs) }
    return result
  }

  private static func absolutePositions(
    _ inputs: [Input], catalog: [TmdbSeason]
  ) -> [(input: Input, season: Int, number: Int)] {
    guard catalog.allSatisfy({ $0.subscriptionSeason != nil }) else { return [] }
    let regular = catalog.compactMap { row in row.season_number.map { (season: $0, count: row.episode_count) } }
      .filter { $0.season > 0 }.sorted { $0.season < $1.season }
    guard regular.count > 1, Set(regular.map(\.season)).count == regular.count else { return [] }
    var result: [(Input, Int, Int)] = []
    var offset = 0
    for (index, row) in regular.enumerated() {
      guard row.season == index + 1, let count = row.count, count > 0, count <= Int.max - offset else { break }
      if offset > 0 {
        for input in inputs where input.position.season == 1 || input.position.season == row.season {
          let local = input.position.number - offset
          if local > 0, local <= count { result.append((input, row.season, local)) }
        }
      }
      offset += count
    }
    return result
  }

  /// 每个任务依次读一组的季表和相关分集表。组内季号取季表的 order，不能用单集原季号。
  @MainActor
  static func read(
    _ request: Scope, groups: [EpisodeGroup], preferred: @MainActor () -> Set<String>, reads: MoviePilotReads,
    onPartial: @MainActor (Self) async throws -> Void
  ) async throws -> Self {
    var result = Self()
    let seasons = request.seasons
    var seen: Set<String> = []
    let ids = groups.compactMap { group -> String? in
      guard group.episode_count != 0 else { return nil }
      guard let id = group.id.nilIfBlank, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
      else { result.incomplete = seasons; return nil }
      return seen.insert(id).inserted ? id : nil
    }
    let base = result
    var responses: [String: GroupRead] = [:]
    try await readGroups(ids, request: request, covering: [], preferred: preferred, reads: reads) { id, group, remaining in
      responses[id] = group
      result.merge(group.value, group: id)
      if remaining > 0, !group.value.entries.isEmpty {
        var interim = result
        interim.incomplete = seasons
        try await onPartial(interim)
      }
    }

    let uncovered = request.uncoveredSeasons(in: result)
    let retry = ids.filter { id in
      guard let group = responses[id], !group.absent.isDisjoint(with: uncovered) else { return false }
      return reads.canRefreshCatalog(id)
    }
    guard !retry.isEmpty else { return result }
    try await readGroups(retry, request: request, covering: uncovered, preferred: preferred, reads: reads) { id, group, _ in
      responses[id] = group
    }
    // 复核可能同时撤销旧目录里的位置。每组只使用最新的一份，保留其他组已经核实的结果。
    result = base
    for id in ids {
      if let group = responses[id] { result.merge(group.value, group: id) }
    }
    return result
  }

  private mutating func merge(_ other: Self, group: String) {
    for season in other.failedSeasons { failedGroups[season, default: []].insert(group) }
    for (position, byID) in other.entries {
      for (id, sources) in byID {
        entries[position, default: [:]][id, default: []].append(contentsOf: sources)
      }
    }
  }

  private struct GroupRead: Sendable {
    let value: EpisodeGroupRecovery
    var absent: Set<Int> = []
  }

  @MainActor
  private static func readGroups(
    _ ids: [String], request: Scope, covering seasons: Set<Int>, preferred: @MainActor () -> Set<String>,
    reads: MoviePilotReads, receive: @MainActor (String, GroupRead, Int) async throws -> Void
  ) async throws {
    try await withThrowingTaskGroup(of: (String, GroupRead).self) { tasks in
      var waiting = ids[...]
      var remaining = ids.count
      // 本人历史可能晚于首批季表请求返回，只调整还没派发的组。
      func submitNext(_ priority: Set<String>) {
        let index = waiting.firstIndex(where: priority.contains) ?? waiting.startIndex
        let id = waiting.remove(at: index)
        tasks.addTask { (id, try await readGroup(id, request: request, covering: seasons, reads: reads)) }
      }
      let initial = preferred()
      for _ in 0..<min(ids.count, EpisodeMatchLoader.concurrentListReads) { submitNext(initial) }
      while let (id, group) = try await tasks.next() {
        try Task.checkCancellation()
        remaining -= 1
        if !waiting.isEmpty { submitNext(preferred()) }
        try await receive(id, group, remaining)
      }
    }
  }

  @MainActor
  private static func readGroup(
    _ id: String, request: Scope, covering required: Set<Int>, reads: MoviePilotReads
  ) async throws -> GroupRead {
    let seasons = request.seasons
    let catalog: [TmdbSeason]
    do {
      catalog = try await reads.seasons(episodeGroup: id, covering: required)
    } catch {
      try Task.checkCancellation()
      return GroupRead(value: .unavailable(seasons))
    }
    guard !catalog.isEmpty else { return GroupRead(value: .unavailable(seasons)) }
    let initial = try await readLists(id, numbers: request.numbers, catalog: catalog, reads: reads)
    guard initial.mismatch else {
      return GroupRead(value: initial.result, absent: seasons.subtracting(catalog.compactMap(\.season_number)))
    }

    // 追更时分集表可能先更新。整组共用一次季表复核，按最新目录重新判断哪些季存在，分集表沿用本轮快照。
    let latest: [TmdbSeason]
    do {
      latest = try await reads.seasons(episodeGroup: id, rechecking: true)
    } catch {
      try Task.checkCancellation()
      return GroupRead(value: .unavailable(seasons))
    }
    guard !latest.isEmpty else { return GroupRead(value: .unavailable(seasons)) }
    guard latest != catalog else { return GroupRead(value: initial.result) }
    let updated = try await readLists(id, numbers: request.numbers, catalog: latest, reads: reads)
    return GroupRead(value: updated.result)
  }

  @MainActor
  private static func readLists(
    _ id: String, numbers: [Int: Set<Int>], catalog: [TmdbSeason], reads: MoviePilotReads
  ) async throws -> (result: Self, mismatch: Bool) {
    var result = Self()
    var mismatch = false
    var found: Set<Int> = []
    for entry in catalog {
      guard let season = entry.season_number, season >= 0 else { result.incomplete = Set(numbers.keys); continue }
      guard let required = numbers[season] else { continue }
      guard found.insert(season).inserted else { result.incomplete.insert(season); continue }
      do {
        let key = EpisodeListKey(episodeGroup: id, season: season)
        let list = try await reads.seasonList(key, covering: required)
        if let count = entry.episode_count, count != list.count { mismatch = true }
        result.include(group: id, season: season, list: list, count: entry.episode_count)
      } catch {
        try Task.checkCancellation()
        result.incomplete.insert(season)
      }
    }
    return (result, mismatch)
  }

  static func unavailable(_ seasons: Set<Int>) -> Self {
    var result = Self()
    result.incomplete = seasons
    return result
  }
}
