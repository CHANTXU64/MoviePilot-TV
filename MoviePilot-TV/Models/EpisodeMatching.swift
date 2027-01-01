import Foundation

// 单集对应：媒体服务器上的文件 ↔ MoviePilot 集列表里的集（TMDB 单集）。
// 各类媒体服务器的条目先转成 `ServerMediaItem`，这里不关心是哪一类服务器；要用的 MoviePilot 集列表和整理记录由
// `EpisodeMatchLoader` 按需读好再交给 `ServerEpisodeIndex`。
//
// 服务器上的季号集号来自整理时写进的文件名或 NFO：按默认顺序，或按订阅时选的剧集组，和详情页现在选的剧集组无关。
// 按可信程度依次对应：
// 1. 文件带 TMDB 单集编号：确定。一个文件包含多集、只记了第一集的编号时，按默认顺序核对后覆盖后几集。
// 2. 整理记录优先完整路径，再看后缀和季集号是否一致。仅后缀命中且编号矛盾时不能抢走本服的同号集。
// 3. 按整理时使用的编号找同季同集。单集资料不是从 TMDB 取的文件（见 `MediaLibraryProfile.independentFiles`），
//    外部编号在 TMDB 反查到这部剧的一集，或标题和 TMDB 某种语言里同季唯一的具体标题一致，就算确定；
//    其余候选在面板里说明日期等依据。
// 以编号为准：某一集有确定的文件时只用确定的；带 TMDB 单集编号的文件只按编号对应。
// 4. 经 MP 读到的正片在默认顺序里没有位置时，由 EpisodeGroupRecovery 按实际分季表补入候选。
// 没有季集号的文件不能通过分季推断。

// MARK: - MoviePilot 集列表与整理记录

/// 一份 MoviePilot 集列表：剧集组（nil 为默认顺序，季号就是 TMDB 季号）和组内季号。
nonisolated struct EpisodeListKey: Hashable, Comparable, Sendable {
  let episodeGroup: String?
  let season: Int

  init(episodeGroup: String?, season: Int) {
    self.episodeGroup = trimmedNonEmpty([episodeGroup])
    self.season = season
  }

  /// 失败说明里的称呼，如「第 2 季」「剧集组第 2 季」。
  var title: String { episodeGroup == nil ? "第 \(season) 季" : "剧集组第 \(season) 季" }

  static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.episodeGroup ?? "", lhs.season) < (rhs.episodeGroup ?? "", rhs.season)
  }
}

/// 一个文件在 MoviePilot 编号里的位置：哪份集列表、哪几集。
nonisolated struct EpisodePlacement: Equatable, Sendable {
  let list: EpisodeListKey
  let episodes: [Int]

  func agreesWithNumbering(of file: ServerMediaItem) -> Bool {
    guard let first = file.episodeNumber, first == episodes.first, file.seasonNumber == list.season else { return false }
    guard let end = file.episodeNumberEnd else { return true }
    return end == episodes.last && end - first == episodes.count - 1
  }
}

/// MoviePilot 记录里的季集文字：`S01`、`E05`、`E05-E06`、`E01,E03`。下载、整理记录共用。
nonisolated enum EpisodeNumberText {
  /// 每段一个区间；`single` 时只能有一段、一个数。格式不对时为 nil。
  static func ranges(in value: String, prefix: String, single: Bool) -> [ClosedRange<Int>]? {
    let parts = value.uppercased().split(
      omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == "、" })
    if single && parts.count != 1 { return nil }
    var ranges: [ClosedRange<Int>] = []
    for part in parts {
      let bounds = part.split(separator: "-", omittingEmptySubsequences: false)
      let numbers = bounds.compactMap { component -> Int? in
        let token = component.trimmingCharacters(in: .whitespaces)
        let digits = token.hasPrefix(prefix) ? String(token.dropFirst()) : token
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(digits)
      }
      guard numbers.count == bounds.count, let first = numbers.first, let last = numbers.last,
        first <= last, (1...2).contains(numbers.count), !single || numbers.count == 1
      else { return nil }
      ranges.append(first...last)
    }
    return ranges
  }
}

/// MoviePilot 整理记录（`GET /api/v1/history/transfer`）里单集对应用到的字段。只解码这些，单个字段坏掉只丢它。
nonisolated struct EpisodeTransferRecord: Codable, Equatable, Sendable {
  /// MoviePilot 的记录编号，增量读整理记录时用来认出读过的记录。
  let id: Int?
  let mediaSource: String?
  let mediaID: String?
  let type: String?
  /// `S01`
  let seasons: String?
  /// `E05`；一个文件包含多集时 `E05-E06`
  let episodes: String?
  /// 整理时用的剧集组；默认顺序为 nil。
  let episodeGroup: String?
  /// 整理后的文件路径（MoviePilot 看到的路径）：`dest_fileitem.path`，没有时用 `dest`。
  let path: String?
  let succeeded: Bool
  let date: String?

  /// 一个文件最多覆盖这么多集，超出的按格式不对处理。
  static let maximumEpisodesPerFile = 50

  init(
    id: Int? = nil, mediaSource: String? = "themoviedb", mediaID: String?, type: String? = "电视剧", seasons: String?,
    episodes: String?, episodeGroup: String? = nil, path: String?, succeeded: Bool = true, date: String? = nil
  ) {
    self.id = id
    self.mediaSource = mediaSource
    self.mediaID = mediaID
    self.type = type
    self.seasons = seasons
    self.episodes = episodes
    self.episodeGroup = episodeGroup
    self.path = path
    self.succeeded = succeeded
    self.date = date
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case mediaSource = "media_source"
    case mediaID = "media_id"
    case type, seasons, episodes
    case episodeGroup = "episode_group"
    case dest
    case destFileItem = "dest_fileitem"
    case status, date
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(id, forKey: .id)
    try container.encodeIfPresent(mediaSource, forKey: .mediaSource)
    try container.encodeIfPresent(mediaID, forKey: .mediaID)
    try container.encodeIfPresent(type, forKey: .type)
    try container.encodeIfPresent(seasons, forKey: .seasons)
    try container.encodeIfPresent(episodes, forKey: .episodes)
    try container.encodeIfPresent(episodeGroup, forKey: .episodeGroup)
    try container.encodeIfPresent(path, forKey: .dest)
    try container.encode(succeeded, forKey: .status)
    try container.encodeIfPresent(date, forKey: .date)
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try? container.decodeIfPresent(Int.self, forKey: .id)
    mediaSource = try? container.decodeIfPresent(String.self, forKey: .mediaSource)
    let numericID = try? container.decodeIfPresent(Int.self, forKey: .mediaID)
    mediaID = (try? container.decodeIfPresent(String.self, forKey: .mediaID)) ?? numericID.map { String($0) }
    type = try? container.decodeIfPresent(String.self, forKey: .type)
    seasons = try? container.decodeIfPresent(String.self, forKey: .seasons)
    episodes = try? container.decodeIfPresent(String.self, forKey: .episodes)
    episodeGroup = try? container.decodeIfPresent(String.self, forKey: .episodeGroup)
    let fileItem = try? container.decodeIfPresent(MoviePilotFileItem.self, forKey: .destFileItem)
    let dest = try? container.decodeIfPresent(String.self, forKey: .dest)
    path = trimmedNonEmpty([fileItem?.path, dest])
    let status = try? container.decodeIfPresent(FlexibleBool.self, forKey: .status)
    succeeded = status?.value == true
    date = try? container.decodeIfPresent(String.self, forKey: .date)
  }

  /// 这部剧（TMDB 编号）成功整理的电视剧记录。
  func belongs(toSeries tmdbID: Int) -> Bool {
    guard succeeded, type == nil || type == "电视剧",
      let identity = MediaIdentifier.resolve(source: mediaSource, mediaId: mediaID)
    else { return false }
    return identity == MediaIdentity(source: "themoviedb", mediaId: String(tmdbID))
  }

  /// 记录里这个文件的位置。季不是一个、集号认不出时为 nil。
  var placement: EpisodePlacement? {
    guard let seasonRanges = seasons.flatMap({ EpisodeNumberText.ranges(in: $0, prefix: "S", single: true) }),
      let season = seasonRanges.first?.lowerBound,
      let episodeRanges = episodes.flatMap({ EpisodeNumberText.ranges(in: $0, prefix: "E", single: false) }),
      episodeRanges.allSatisfy({ $0.upperBound - $0.lowerBound < Self.maximumEpisodesPerFile }),
      episodeRanges.reduce(0, { $0 + $1.count }) <= Self.maximumEpisodesPerFile
    else { return nil }
    let numbers = Array(Set(episodeRanges.flatMap { Array($0) })).sorted()
    guard !numbers.isEmpty else { return nil }
    return EpisodePlacement(list: EpisodeListKey(episodeGroup: episodeGroup, season: season), episodes: numbers)
  }
}

/// 整理路径和媒体库路径可能有不同挂载前缀，STRM 也可能改了扩展名。
nonisolated struct EpisodeFilePath: Sendable {
  let fullPath: String
  private let tail: [String]
  let stemPath: String

  var filename: String { tail[tail.count - 1] }
  fileprivate let basename: String
  private let season: Int?
  private let episode: Int?

  static func normalized(_ path: String) -> String {
    path.replacingOccurrences(of: "\\", with: "/")
  }

  init?(path: String?, season: Int? = nil, episode: Int? = nil) {
    guard let path else { return nil }
    let fullPath = Self.normalized(path)
    var components = fullPath.split(separator: "/").map(String.init)
    guard components.count >= 2 else { return nil }
    let file = components.removeLast()
    if let dot = file.lastIndex(of: "."), dot != file.startIndex, file.distance(from: dot, to: file.endIndex) <= 6 {
      components.append(String(file[..<dot]))
    } else {
      components.append(file)
    }
    self.season = season
    self.episode = episode
    basename = file.precomposedStringWithCanonicalMapping.lowercased()
    self.fullPath = fullPath
    stemPath = (fullPath.hasPrefix("/") ? "/" : "") + components.joined(separator: "/")
    tail = components.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
  }

  /// 完整路径优先，其余按从文件名往上连续对上的段数排序。
  func commonSuffixRank(with other: Self) -> Int {
    if fullPath == other.fullPath { return .max }
    return zip(tail.reversed(), other.tail.reversed()).prefix(while: { $0.0 == $0.1 }).count
  }

  struct Match: Equatable {
    enum Rank: Comparable {
      enum Name: Comparable { case stem, full }
      case suffix(Int, Name)
      case sibling
      case exact
    }
    let rank: Rank
    let placement: EpisodePlacement?
    /// STRM 对应同名合并视频，只有服务器自己标明了相同的起止集才算数。
    var needsDeclaredRange = false
    var sharedVersion = false

    var requiresCompleteHistory: Bool {
      rank != .exact && !needsDeclaredRange && (placement?.episodes.count ?? 0) > 1
    }
  }

  /// 先在完整历史中消歧，再检查这份副本能否共用结果。不能用副本的集号从矛盾记录中挑一条。
  func match(in matches: [String: Match]) -> Match? {
    guard let match = matches[fullPath] else { return nil }
    if match.sharedVersion, let placement = match.placement {
      if let season, season != placement.list.season { return nil }
      if let episode, episode != placement.episodes.first { return nil }
    }
    return match
  }

  /// 只比较同一台服务器上的文件。同一路径下集号或剧集组互相矛盾时不采信。
  static func matches(
    _ records: [EpisodeTransferRecord], paths: [Self], unresolvedPaths: Set<String> = []
  ) -> [String: Match] {
    let byName = Dictionary(grouping: paths, by: \.filename).mapValues { Dictionary(grouping: $0, by: \.stemPath) }
    var best: [String: Match] = [:]
    for record in records {
      guard let path = Self(path: record.path), let placement = record.placement,
        let copies = byName[path.filename] else { continue }
      let multi = placement.episodes.count > 1
      // 先排除不能认领合并记录的文件。同目录版本一起参与目录消歧，但精确路径只属于文件本身。
      let candidates = copies.mapValues { versions in
        versions.compactMap { file -> (file: Self, rank: Int)? in
          if multi, file.basename != path.basename, !file.basename.hasSuffix(".strm") { return nil }
          let rank = file.commonSuffixRank(with: path)
          return rank >= 2 ? (file, rank) : nil
        }
      }
      let ranks = candidates.compactMapValues { $0.map(\.rank).max() }
      guard let strongest = ranks.values.max() else { continue }
      let unique = ranks.values.count(where: { $0 == strongest }) == 1
      for (stem, versions) in candidates {
        let hasOriginal = !multi && versions.contains { $0.file.basename == path.basename }
        for (file, suffix) in versions {
          // 先按目录消歧。比较同一文件的多条记录时，后缀等长才优先采用扩展名也相同的记录。
          let sameName = file.basename == path.basename
          let rank: Match.Rank
          if suffix == .max { rank = .exact }
          else if ranks[stem] == .max { rank = .sibling }
          else { rank = .suffix(suffix, sameName ? .full : .stem) }
          let unresolved = unresolvedPaths.contains(path.fullPath) || unresolvedPaths.contains(file.fullPath)
          let uniquePath = ranks[stem] == strongest && unique
          let proposed = Match(
            rank: rank, placement: uniquePath && !unresolved ? placement : nil,
            needsDeclaredRange: multi && !sameName, sharedVersion: hasOriginal && !sameName)
          if let current = best[file.fullPath] {
            if current.rank > rank { continue }
            if current.rank == rank {
              if current.placement != proposed.placement || current.needsDeclaredRange != proposed.needsDeclaredRange {
                best[file.fullPath] = Match(rank: rank, placement: nil)
                continue
              }
              if !current.sharedVersion { continue }
            }
          }
          best[file.fullPath] = proposed
        }
      }
    }
    return best
  }
}

// MARK: - 按季号集号对应的依据

/// 服务器和 MoviePilot 的播出日期比对结果。
nonisolated enum AirDateCheck: Equatable, Sendable {
  /// 相差不超过一天：服务器的日期多来自 TVDB 或按 UTC 存，和 TMDB 可能差一天。
  case matches
  case differs(server: String, moviePilot: String)
  /// 有一边没有日期，或格式认不出。
  case unknown

  static let toleranceDays = 1

  /// 两边都以 `yyyy-MM-dd` 开头时才比（服务器的日期带时间，只取日期部分）。
  static func compare(server: String?, moviePilot: String?) -> AirDateCheck {
    guard let serverDay = day(server), let moviePilotDay = day(moviePilot) else { return .unknown }
    if abs(serverDay.number - moviePilotDay.number) <= toleranceDays { return .matches }
    return .differs(server: serverDay.text, moviePilot: moviePilotDay.text)
  }

  /// 日期部分和它对应的天数，格式不对时为 nil。
  static func day(_ value: String?) -> (text: String, number: Int)? {
    guard let value else { return nil }
    let bytes = Array(value.utf8.prefix(10))
    guard bytes.count == 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
      bytes.enumerated().allSatisfy({ index, byte in index == 4 || index == 7 || (48...57).contains(byte) })
    else { return nil }
    let digits = bytes.map { Int($0) - 48 }
    let year = digits[0] * 1000 + digits[1] * 100 + digits[2] * 10 + digits[3]
    let month = digits[5] * 10 + digits[6]
    let day = digits[8] * 10 + digits[9]
    guard (1...12).contains(month), (1...31).contains(day) else { return nil }
    return (String(decoding: bytes, as: UTF8.self), daysFromCivil(year: year, month: month, day: day))
  }

  /// 公历日期到 1970-01-01 的天数（Howard Hinnant 的算法），只用来算两个日期相差几天。
  private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yearOfEra = y - era * 400
    let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097 + dayOfEra - 719_468
  }
}

nonisolated enum EpisodeTitle {
  // 常见占位名不提供身份信息，包括纯集号、数字与常见语言的「第 N 集」。
  private static let placeholder = #"^(?:(?:(?:season|s)\s*[0-9]+[\s:.-]*)?(?:episode|ep|e|part|chapter)\s*[. #:-]*[0-9]+(?:\s*[-–]\s*[0-9]+)?|[0-9零〇一二三四五六七八九十百]+\s*[集話话回章]|[0-9]+\s*(?:화|회))$"#
  private static let generic: Set<String> = ["tba", "tbd", "untitled", "special", "未命名", "特别篇", "特別編"]

  static func normalized(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let title = raw.precomposedStringWithCompatibilityMapping.lowercased()
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
      .trimmingCharacters(in: .punctuationCharacters)
    guard title.contains(where: \.isLetter), !generic.contains(title),
      !PlaybackTitles.isPlaceholderEpisodeName(title, episodeNumber: nil),
      title.range(of: placeholder, options: .regularExpression) == nil
    else { return nil }
    return title
  }

  /// 不同文字的译名可能正确；文字相同时，两个具体标题相异就保留日期提示。
  static func conflicts(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs = normalized(lhs), let rhs = normalized(rhs), lhs != rhs else { return false }
    func scripts(_ title: String) -> Set<Int> {
      Set(title.unicodeScalars.compactMap { scalar in
        switch scalar.value {
        case 0x61...0x7A, 0xC0...0x024F: 1
        case 0x3040...0x30FF, 0x31F0...0x31FF: 2
        case 0x3400...0x9FFF, 0x20000...0x323AF: 3
        case 0x1100...0x11FF, 0xAC00...0xD7AF: 4
        case 0x0400...0x052F: 5
        default: nil
        }
      })
    }
    let left = scripts(lhs), right = scripts(rhs)
    return left.isEmpty || right.isEmpty || !left.isDisjoint(with: right)
  }
}

/// 按季号集号对应（第 3 步）的依据，单集面板据此说明为什么可能不是这一集。
nonisolated struct UncertainEpisodeMatch: Equatable, Sendable {
  /// 服务器文件上的季号和这一集对上的集号
  let season: Int
  let episode: Int
  /// 按哪个剧集组的编号比的（这部剧整理记录里用过的）；默认顺序为 nil。
  let episodeGroup: String?
  var airDate: AirDateCheck
  var hasConsistentSeasonOffset = false
  /// 服务器上这个文件没有资料：没有任何外部编号，也没有首播日期。多半没刮削到，标题就是文件名。
  var serverHasNoMetadata = false
  /// 外部编号在 TMDB 指向别的剧。需要用户在面板中明确选择该文件。
  var identityConflict = false
  var numberingConflict = false
  var pathConflict = false
  /// 服务器上的集名和这一集同季唯一的具体标题相同，但不够确认（集名来源不清楚，或编号还没在 TMDB 查空）。只作参考，面板里不写，免得说明太长。
  var titleMatches = false

  var permitsNumberPlayback = false
  /// 原生编号对应的 TMDB 日期。展示顺序改变时仍按同一个单集 ID 核实。
  var nativeAirDate: String?
  var corroboratedByRecord = false
  var possibleCombined = false
  /// 补回的文件仍按号复核。编排唯一不等于媒体服务器给出了单集 ID。
  enum Recovery: Equatable, Sendable {
    case dated, numbered, ambiguous, conflict
  }
  var recovery: Recovery?
  var preferredByHistory = false

  /// 仅对当前候选适用，不能把同一集的其他副本一起放宽。
  var acceptsCardPlayback: Bool {
    (nativeAirDate != nil || recovery == .dated || corroboratedByRecord || (permitsNumberPlayback && episodeGroup == nil))
      && !requiresManualConfirmation
  }

  /// 只有实际依赖日期获得快捷播放资格的候选需要复核，原本就能按号播的中转文件保持原规则。
  var requiredCardDate: String? {
    guard !permitsNumberPlayback, !corroboratedByRecord, !requiresManualConfirmation else { return nil }
    return nativeAirDate
  }

  /// 仅在面板里明确选中这份文件后播放，不能以它自动接播或记住对应关系。
  var requiresManualConfirmation: Bool {
    identityConflict || pathConflict || possibleCombined || recovery == .ambiguous || recovery == .conflict
  }

  var hasNoContraryEvidence: Bool {
    if requiresManualConfirmation { return false }
    if case .differs = airDate { return false }
    return true
  }

  /// 同一集有几份时优先正常文件，再按日期、快捷播放资格和服务器顺序选择。
  var credibilityRank: Int {
    // 手选文件不能成为另一份可用文件的面板说明或起播许可。
    if requiresManualConfirmation { return recovery == nil ? 4 : 5 }
    if let recovery { return recovery == .dated ? 2 : 3 }
    if case .differs = airDate { return 1 }
    return acceptsCardPlayback ? -1 : 0
  }

  /// 给用户的说明，`server` 是这个文件所在的服务器。先说结论（可能不是这一集），再用一句话说按什么找到的、哪里对不上；
  /// 具体日期、集名这些细节写日志，不放进面板。
  func statusText(server: String, allowsSeasonDateOffset: Bool = false) -> StatusText {
    let found = "按第 \(season) 季第 \(episode) 集找到"
    if recovery == .ambiguous {
      return StatusText(headline: "可能不是这一集", detail: found + "，还不能确定使用了哪种分季顺序")
    }
    if recovery == .conflict {
      return StatusText(headline: "可能不是这一集", detail: found + "，分集资料不一致")
    }
    if identityConflict {
      return StatusText(headline: "很可能不是这一集", detail: "这个文件的编号在 TMDB 属于另一部剧")
    }
    if pathConflict {
      return StatusText(headline: "请确认这一集", detail: "服务器上另一集也指向同一文件，无法确认文件是否包含本集")
    }
    if possibleCombined {
      return StatusText(headline: "这个文件可能包含本集", detail: "整理记录显示合并了多集，媒体服务器未确认结束集")
    }
    if allowsSeasonDateOffset && hasConsistentSeasonOffset {
      return StatusText(headline: "可能不是这一集", detail: found + "，整季日期差两三天")
    }
    switch airDate {
    case .matches: return StatusText(headline: "可能不是这一集", detail: found + "，播出日期一致")
    case .differs: return StatusText(headline: "很可能不是这一集", detail: found + "，播出日期不同")
    case .unknown where serverHasNoMetadata:
      return StatusText(headline: "可能不是这一集", detail: "服务器上没有它的资料，刷新元数据后再检查")
    case .unknown: return StatusText(headline: "可能不是这一集", detail: found + "，无法核对播出日期")
    }
  }

  func queueConflictMessage(server: String) -> String {
    if recovery != nil { return "“\(server)”上的分集资料还需核对，请在单集面板中确认" }
    if pathConflict { return "“\(server)”上两个集号指向同一文件，请在单集面板中确认" }
    if possibleCombined { return "“\(server)”上的文件可能包含本集，请在单集面板中确认" }
    return EpisodeAvailability.identityConflictMessage(server: server)
  }

  func message(server: String, allowsSeasonDateOffset: Bool = false) -> String {
    statusText(server: server, allowsSeasonDateOffset: allowsSeasonDateOffset).joined
  }
}

// MARK: - 一台服务器上的对应表

/// 合并集的首集由集表顺序决定。用户点选的集和最小的 TMDB 编号都不一定是首集。
nonisolated struct EpisodeCoverage: Equatable, Sendable {
  var ids: Set<Int> = []
  var firstID: Int?
  /// 仅描述已选文件使用的编号，不改变哪些集可以起播或连播。
  struct Numbering: Equatable, Sendable {
    let fileID: String
    let list: EpisodeListKey
    let numbers: [Int: Int]  // TMDB 单集 ID → 文件所在编排的集号
    var matchingGroups = Set<String>()
  }
  var numbering: Numbering?
}

/// 起播前复核一份文件要的依据（见 `ServerEpisodeIndex.admit`）。
nonisolated struct EpisodeFileJudgement: Equatable, Sendable {
  /// 判断时这份文件的样子；只知道条目 ID（播放中换集）时为 nil。
  let file: ServerMediaItem?
  /// 当成哪一集播；对不到集列表、照常播这份时为 nil。
  let tmdbEpisodeID: Int?
  /// 对应表按外部编号反查或按标题核实它时的依据（见 `ServerEpisodeIndex.confirmedBy`）。
  var basis: EpisodeConfirmationBasis? = nil
  var coverage = EpisodeCoverage()
  var listedSeriesID: String?
  var recovery: EpisodeGroupRecovery.Evidence?
  var recoveryDates = EpisodeGroupRecovery.Dates()

  /// 已选定的原文件可以单独续播，尚未核实的分季推断只决定是否附加队列。
  var originalFile: Self {
    Self(file: file, tmdbEpisodeID: nil, basis: basis, coverage: coverage, listedSeriesID: listedSeriesID)
  }
}

nonisolated struct ServerEpisodeIndex: Equatable, Sendable {
  /// 按季号集号对上的一个文件。
  struct UncertainFile: Equatable, Sendable {
    let item: ServerMediaItem
    let match: UncertainEpisodeMatch
  }

  /// 各步对上的文件数，写日志用。
  struct Summary: Equatable, Sendable {
    var byEpisodeID = 0
    var byTransferRecord = 0
    var byLookup = 0
    var byTitle = 0
    var bySeasonEpisode = 0
    var airDateMatches = 0
    var airDateDiffers = 0
    /// 有季号集号（或整理记录给了位置），但 MoviePilot 的集列表里没有那一集：这一季不在那套编号里，或集号超出了列表。
    var unplaced = 0
    /// 季号集号缺失或认不出，也没对上整理记录：不知道是哪一集。
    var unidentified = 0

    /// 有文件没带 TMDB 单集编号时的日志说明；都带编号时为 nil。不写路径和编号本身。
    var logText: String? {
      guard byTransferRecord + byLookup + byTitle + bySeasonEpisode + unplaced + unidentified > 0 else { return nil }
      let lookupMatches = byLookup > 0 ? "按外部编号在 TMDB 反查到 \(byLookup) 个，" : ""
      let titleMatches = byTitle > 0 ? "按单集标题核实 \(byTitle) 个，" : ""
      return "按 TMDB 单集编号对上 \(byEpisodeID) 个文件，按整理记录对上 \(byTransferRecord) 个，"
        + lookupMatches + titleMatches
        + "按季号集号对上 \(bySeasonEpisode) 个（播出日期对上 \(airDateMatches) 个、对不上 \(airDateDiffers) 个），"
        + "有季号集号但集列表里没有那一集 \(unplaced) 个，认不出是哪一集 \(unidentified) 个"
    }
  }

  let serverName: String
  /// 这台服务器上找到了这部剧
  let hasSeries: Bool
  /// 搜索未读全时，只有核对过的整剧副本才能直接复用这一索引。
  var copyCoverage = EpisodeCopyCoverage()
  /// 确定的对应：TMDB 单集 ID → 有文件的单集条目。带编号的按服务器返回的顺序在前（同一集在多个媒体库里各有一条），
  /// 接着是多集文件覆盖的、按整理记录对上的、按外部编号反查到的和按标题核实的。
  private(set) var confirmed: [Int: [ServerMediaItem]]
  /// 按外部编号反查或按标题核实的文件（服务器条目 ID → 依据），起播前按依据复核。
  let confirmedBy: [String: EpisodeConfirmationBasis]
  /// 仅存放能逐一确认的单集 ID，按文件归属，不因另有独立副本而丢掉后半集。
  private(set) var coverageByFile: [String: Set<Int>]
  /// 集表的起始集编号，不能从无序的覆盖集合反推。
  private let firstEpisodeByFile: [String: Int]
  private let mergedNumbering: [String: EpisodeCoverage.Numbering]
  private let disputedCoverage: Set<Int>
  private let uncertainGroupEpisodes: Set<Int>
  /// 按季号集号的对应，只留没有确定文件的集。
  private(set) var uncertain: [Int: [UncertainFile]]
  /// 本人的媒体库清单中，默认编号没有位置的正片。保留原始条目，不把组内序号写回服务器。
  private(set) var recoveryInputs: [EpisodeGroupRecovery.Input]
  var unplacedFiles: [ServerMediaItem] { recoveryInputs.map(\.item) }
  var nativeEvidence: [Int: EpisodeGroupRecovery.Native] = [:]
  var recoveryFailures = Set<Int>()
  /// 目录核对失败时保留已知的首集冲突和缺集保护，不能凭旧编号选集或播放。
  var previousRecoveryIDs: [String: EpisodeGroupRecovery.Previous.IDs] = [:]
  /// 部分剧集组未读到时，其他组给出的后续集编号只能用于暂缓新建试看。
  var possibleFollowerIDs: [String: Set<Int>] = [:]
  /// 仅找回的文件依赖剧集组。原生文件不受剧集组刷新影响。
  var recoveryEvidence: [String: EpisodeGroupRecovery.Evidence] = [:]
  var checkingGroups = false

  func needsRecovery(for ids: Set<Int>) -> Bool {
    !recoveryInputs.isEmpty && !ids.isSubset(of: episodeIDs)
  }

  /// 初次核对失败时，文件可能属于任意显示季。已找回过首集时，还要核对新发现的后续集。
  /// 只限制新建试看，不阻止队列跳过没有候选的集。
  func unresolvedTrialStatus(for episode: MoviePilotEpisode) -> EpisodeAvailability? {
    guard checkingGroups || !recoveryFailures.isEmpty,
      recoveryInputs.contains(where: { input in
        guard checkingGroups || recoveryFailures.contains(input.position.season) else { return false }
        let file = input.item
        guard let previous = previousRecoveryIDs[file.id] else { return true }
        guard let last = file.episodeNumberEnd, last - input.position.number > previous.following.count else { return false }
        guard let possible = possibleFollowerIDs[file.id], let id = episode.tmdbEpisodeID else { return true }
        return possible.contains(id)
      }) else { return nil }
    return groupCheckStatus
  }

  func recoveryStatus(for episode: MoviePilotEpisode) -> EpisodeAvailability? {
    guard checkingGroups || !recoveryFailures.isEmpty else { return nil }
    let affected = recoveryInputs.contains { input in
      let file = input.item
      guard let season = file.seasonNumber, checkingGroups || recoveryFailures.contains(season) else { return false }
      if let id = episode.tmdbEpisodeID, previousRecoveryIDs[file.id]?.contains(id) == true { return true }
      // 补查期间可按日期暂缓判缺。没有实际候选时，日期相近不足以阻断跨缺集接播。
      return (season == episode.seasonNumber && file.episodeNumber == episode.episodeNumber)
        || (checkingGroups && AirDateCheck.compare(server: file.premiereDate, moviePilot: episode.airDate) == .matches)
    }
    guard affected || (checkingGroups && displayGroup != nil && episode.seasonNumber > 0) else { return nil }
    return groupCheckStatus
  }

  private var groupCheckStatus: EpisodeAvailability {
    if checkingGroups { return .checking(server: serverName, files: recoveryInputs.count) }
    return .failed("暂时无法核实分季顺序，请重新核对")
  }
  private var displayGroup: String?
  /// 每个文件按季号集号对上的集（服务器条目 ID → TMDB 单集 ID → 依据），含因为那一集已有确定文件、不进 `uncertain` 的：
  /// 「这份文件是哪一集」（详情页的「继续播放」）要知道它对上过哪一集、有没有反证。多集文件对上几集。
  private(set) var numberMatches: [String: [Int: UncertainEpisodeMatch]]
  /// 外部编号在 TMDB 指向别的剧的文件（服务器条目 ID）：不管对没对上集，都是它不是这部剧这一集的反证。
  private(set) var conflictingFileIDs: Set<String>
  /// 按原生整剧副本与目录推断的文件编号，未使用剧集组的文件不在此表。
  let numberingGroups: [String: String]
  /// 按剧集组编号时，每个文件按它自己的季号集号在组内对到的那一集（服务器条目 ID → TMDB 单集 ID），不管有没有别的依据、
  /// 有没有反证：「这份文件有反证，它标着的那一集能不能从别的副本播」要用。只含读到了那一季组内列表的文件；多集文件取第一集。
  let numberedEpisodeIDs: [String: Int]
  /// 认不出是哪一集的文件数：没有 TMDB 单集编号，季号集号缺失或认不出，也没对上整理记录。这部剧没找到的集可能就是其中之一
  /// （见 `availability(of:)`）。有季集号但在默认集表没有位置的文件单独核实。
  let unidentifiedFileCount: Int
  /// 带着外部编号、还没能在 TMDB 确定是哪一集的文件数（没查、没查完或查出多集）。这部剧没找到的集可能就是其中之一：
  /// 补查进行中时先不下结论，查完仍没确定的按有认不出的文件处理（见 `availability(of:)`）。
  let unresolvedFileCount: Int
  /// 其中还没核对过的文件数（见 `EpisodeEvidence.checkingFiles`）：大于 0 时先不下结论。
  let checkingFileCount: Int
  /// 没查清的文件为什么没查清。
  let unverifiedReason: EpisodeAvailability.UnverifiedReason
  /// 没有读全时的失败说明（已写明服务器和操作）：这部剧在这台服务器上有几份（不同媒体库），有的读取失败；
  /// 或按外部编号查找、按 ID 补查、读 MoviePilot 集列表有一步失败。读到的照常用，找不到某一集时不能说这台上没有。
  private(set) var incompleteReason: String?
  /// 清单已无可用文件或同一条目指向不同身份，旧的整剧动作不能沿用。
  var blocksContinuation = false
  var hasPartialListing = false

  /// 从头播放时可继续查找最早的已知文件，但不能跳过有具体归属争议的那一集。
  func canStartPastGap(_ id: Int) -> Bool {
    hasPartialListing && !blocksContinuation && !disputedCoverage.contains(id) && !uncertainGroupEpisodes.contains(id)
  }

  var supplementalSeasons: [ServerEpisodeRead.Season] = []
  let usesHistoryPreview: Bool
  /// 仅供详情页显示上次匹配的集，不能成为文件候选或试看入库依据。
  let cachedEpisodeIDs: Set<Int>
  /// 直连整剧清单中唯一的所属副本。只用于分组和复核，不写进文件、队列或首选。
  let listedSeriesIDs: [String: String]
  private(set) var additionalCandidates: [Int: [UncertainFile]] = [:]
  /// 值是这条记忆在当前账号整剧记录中的顺序，跨服时采用最近确认且复核通过的那份。
  private(set) var rememberedOrder: [Int: Int] = [:]

  /// 当前整剧副本已经换成另一部剧。仅隔离这份的文件，保留其他库中已核实的集，
  /// 本轮没有替代文件时也不能据此开放试看。
  mutating func excludeSeriesCopy(_ copy: String) {
    recoveryInputs.removeAll { $0.item.seriesID == copy }
    for id in episodeIDs {
      let certain = confirmed[id] ?? []
      let possible = additionalCandidates[id] ?? uncertain[id] ?? []
      let removed = (certain + possible.map(\.item)).filter { $0.seriesID == copy }
      guard !removed.isEmpty else { continue }
      conflictingFileIDs.formUnion(removed.map(\.id))
      let kept = certain.filter { $0.seriesID != copy }
      let others = possible.filter { $0.item.seriesID != copy }
      confirmed[id] = kept.isEmpty ? nil : kept
      uncertain[id] = kept.isEmpty && !others.isEmpty ? others : nil
      additionalCandidates[id] = !kept.isEmpty && !others.isEmpty ? others : nil
      if certain.first?.seriesID == copy { rememberedOrder[id] = nil }
    }
    incompleteReason = "整剧编号已变化，请重新核对媒体库"
  }

  mutating func preferVerified(_ item: ServerMediaItem, for episodeID: Int, order: Int, recovered: Self? = nil) {
    if let recovered, let ids = recovered.coverageByFile[item.id], ids.contains(episodeID) {
      coverageByFile[item.id] = ids
      numberMatches[item.id] = recovered.numberMatches[item.id]
    }
    confirmed[episodeID] = [item] + (confirmed[episodeID] ?? []).filter { $0.id != item.id }
    rememberedOrder[episodeID] = order
    if let files = uncertain.removeValue(forKey: episodeID) { additionalCandidates[episodeID] = files }

    // 同一个未归位的单集可能在几套编排中有不同解释。确认后仅保留所选位置，不影响合并集和其他副本。
    guard coverageByFile[item.id] == nil, unplacedFiles.contains(where: { $0.id == item.id }) else { return }
    recoveryInputs.removeAll { $0.item.id == item.id }
    func withdrawAlternatives(from choices: inout [Int: [UncertainFile]]) {
      for (id, files) in choices where id != episodeID {
        guard files.contains(where: { $0.item.id == item.id && $0.match.recovery != nil }) else { continue }
        let kept = files.filter { $0.item.id != item.id || $0.match.recovery == nil }
        choices[id] = kept.isEmpty ? nil : kept
      }
    }
    withdrawAlternatives(from: &uncertain)
    withdrawAlternatives(from: &additionalCandidates)
    if let matches = numberMatches[item.id], matches[episodeID] == nil, matches.values.allSatisfy({ $0.recovery != nil }) {
      numberMatches[item.id] = nil
    }
  }
  let summary: Summary

  /// `lists` 是按 `requiredLists(for:records:)` 读到的 MoviePilot 集列表（读不到的不放），
  /// `records` 是这部剧成功的整理记录（已按 TMDB 编号筛过），`evidence` 是文件以外的依据。
  init(
    serverName: String, hasSeries: Bool, episodes: [ServerMediaItem], incompleteReason: String? = nil,
    lists: [EpisodeListKey: [TmdbEpisode]] = [:], records: [EpisodeTransferRecord] = [],
    history: EpisodeTransferEvidence? = nil, evidence: EpisodeEvidence = EpisodeEvidence(), permitsNumberPlayback: Bool = false,
    listedSeriesIDs: [String: String] = [:]
  ) {
    self.serverName = serverName
    self.hasSeries = hasSeries
    self.listedSeriesIDs = listedSeriesIDs
    usesHistoryPreview = history?.isPreview == true
    cachedEpisodeIDs = Set((history?.cachedSingles ?? []).compactMap { placement in
      guard let first = placement.episodes.first else { return nil }
      return Self.episodeID(number: first, in: lists[placement.list])
    })
    let seasonEvidence = lists.mapValues(SeasonEvidence.init)
    let transfers = history ?? .init(records: records)
    var plan = Plan(
      episodes: episodes, history: transfers, listedSeriesIDs: listedSeriesIDs, lists: seasonEvidence)
    self.incompleteReason = incompleteReason
    var confirmed: [Int: [ServerMediaItem]] = [:]
    var uncertain: [Int: [UncertainFile]] = [:]
    var lateMatches: [(file: ServerMediaItem, id: Int, basis: EpisodeConfirmationBasis)] = []
    var summary = Summary()
    var pending: [ServerMediaItem] = []
    func canRecover(_ file: ServerMediaItem, _ key: EpisodeListKey, _ range: ClosedRange<Int>) -> Bool {
      // 中转摘要的范围只描述服务器编号。先用起始集找回原文件，后续集由剧集组逐一核对。
      let single = range.count == 1 && (file.episodeNumberEnd == nil || file.episodeNumberEnd == file.episodeNumber)
      return key.episodeGroup == nil && key.season > 0 && (single || file.isEpisodeSummary)
        && file.seasonNumber == key.season && file.episodeNumber == range.lowerBound && range.lowerBound > 0
        && seasonEvidence[key]?.listedNumbers.contains(range.lowerBound) != true
        && (file.seriesID?.nilIfBlank ?? listedSeriesIDs[file.id]) != nil && !evidence.conflicts(file)
    }
    var firstEpisodes: [String: Int] = [:]
    func confirm(_ file: ServerMediaItem, as id: Int) {
      guard confirmed[id]?.contains(where: { $0.id == file.id }) != true else { return }
      confirmed[id, default: []].append(file)
    }

    for file in plan.files {
      guard let id = file.tmdbEpisodeID else { continue }
      confirm(file, as: id)
      summary.byEpisodeID += 1
    }
    var disputed = Set<Int>()
    for file in plan.files {
      guard let range = Self.coveredRange(of: file), let id = file.tmdbEpisodeID, let season = file.seasonNumber else { continue }
      // 中转详情只确认首集。默认表缺少起始集时，后续集交给剧集组核对，不能据此判为冲突。
      if file.isEpisodeSummary, case .numbered(let key, _) = plan.step(for: file), canRecover(file, key, range) {
        pending.append(file)
        continue
      }
      guard let list = lists[EpisodeListKey(episodeGroup: nil, season: season)] else { continue }
      guard let own = list.first(where: { $0.id == id }), own.episodeNumber == range.lowerBound,
        own.seasonNumber == nil || own.seasonNumber == season,
        range.lowerBound >= 0, range.upperBound - range.lowerBound < EpisodeTransferRecord.maximumEpisodesPerFile
      else {
        // 首集身份与文件范围矛盾，只拦住范围内尚未找到的集，不影响其他文件。
        disputed.formUnion(list.compactMap { row in
          guard let number = row.episodeNumber, range.contains(number) else { return nil }
          return row.id
        })
        continue
      }
      for covered in list {
        guard let number = covered.episodeNumber, number != range.lowerBound, range.contains(number),
          let coveredID = covered.id, coveredID != id
        else { continue }
        confirm(file, as: coveredID)
      }
    }
    // 有首集 ID 但媒体库未提供结束集时，精确记录可补足覆盖，不能从首集自行推算。
    for file in plan.files {
      guard let firstID = file.tmdbEpisodeID, file.episodeNumberEnd == nil,
        let placement = plan.placements[file.id], placement.episodes.count > 1,
        let list = lists[placement.list] else { continue }
      let ids = placement.episodes.compactMap { Self.episodeID(number: $0, in: list) }
      guard ids.first == firstID, Set(ids).count == placement.episodes.count else {
        disputed.formUnion(ids)
        continue
      }
      for id in ids.dropFirst() { confirm(file, as: id) }
    }
    // 首集和核实过的后续集已进入同一张表。后缀冲突裁决、起播和连播都以它为准。
    plan.resolveConflictingNumbers(confirmed: confirmed.keys, lists: seasonEvidence)
    disputedCoverage = disputed
    uncertainGroupEpisodes = plan.uncertainGroupEpisodes
    let translated = evidence.translatedSeasons.mapValues { $0.map(SeasonEvidence.init) }
    let filesBySeason = Dictionary(grouping: plan.files) { SeasonCopy($0, listedSeriesIDs: listedSeriesIDs) }
    let offsets = plan.seasonOffsets(using: seasonEvidence, filesBySeason: filesBySeason)
    let titlesBySeason = filesBySeason.mapValues { files in
      Dictionary(grouping: files.compactMap { file in
        EpisodeTitle.normalized(file.name).map { ($0, file.episodeNumber) }
      }, by: \.0).mapValues { Set($0.map(\.1)) }
    }
    var recorded: [(file: ServerMediaItem, ids: [Int])] = []
    for file in plan.files where file.tmdbEpisodeID == nil {
      switch plan.step(for: file) {
      case .recorded(let placement):
        let ids = placement.episodes.compactMap { Self.episodeID(number: $0, in: lists[placement.list]) }
        if ids.isEmpty {
          // 记录里的剧集组或集号已经不在 MoviePilot 的列表里：记录定位不了，外部编号反查到了就以它为准。
          if let found = evidence.lookedUp(file) {
            lateMatches.append((file, found.tmdbEpisodeID, .externalID(source: found.source, value: found.value)))
            summary.byLookup += 1
          } else {
            summary.unplaced += 1
          }
        } else {
          if ids.count > 1, let first = placement.episodes.first {
            firstEpisodes[file.id] = Self.episodeID(number: first, in: lists[placement.list])
          }
          recorded.append((file, ids))
          summary.byTransferRecord += 1
        }
      case .numbered(let key, let range):
        // 外部编号反查到的是 TMDB 自己的对应，两边季号集号不同也以它为准。
        if let found = evidence.lookedUp(file) {
          lateMatches.append((file, found.tmdbEpisodeID, .externalID(source: found.source, value: found.value)))
          summary.byLookup += 1
          continue
        }
        // 合并文件按起始集确定编排。仅后续集撞上默认编号时，整份文件仍要按剧集组核实。
        if canRecover(file, key, range) {
          pending.append(file)
          summary.unplaced += 1
          continue
        }
        guard let season = seasonEvidence[key] else {
          summary.unplaced += 1
          continue
        }
        let first = season.episodes[range.lowerBound]
        let copy = SeasonCopy(file, listedSeriesIDs: listedSeriesIDs)
        // 集名和 MoviePilot 的列表，或 TMDB 其他语言的列表（只有默认顺序）里这一集同季唯一的具体标题相同。
        var titleMatches = false
        if range.count == 1, let first, let id = first.id,
          let title = EpisodeTitle.normalized(file.name), title != EpisodeTitle.normalized(file.seriesName),
          titlesBySeason[copy]?[title] == [file.episodeNumber]
        {
          let others = key.episodeGroup == nil ? translated[key.season] ?? [] : []
          titleMatches = ([season] + others).contains { list in
            guard let candidate = list.episodes[range.lowerBound], candidate.id == id else { return false }
            return list.uniqueTitle(of: candidate) == title
          }
          if titleMatches, evidence.titleCanVerify(file) {
            lateMatches.append((file, id, .title(externalIDs: ExternalEvidenceRequest.lookupIDs(of: file))))
            summary.byTitle += 1
            continue
          }
        }
        // 文件的播出日期是它第一集的。
        let airDate = AirDateCheck.compare(server: file.premiereDate, moviePilot: first?.airDate)
        let hasOffset: Bool
        if case .differs = airDate, key.episodeGroup == nil, range.count == 1 {
          hasOffset = offsets.contains(copy)
        } else {
          hasOffset = false
        }
        let hasNoMetadata = file.externalIDs.isEmpty && AirDateCheck.day(file.premiereDate) == nil
        // 同剧原生编号和日期同时吻合时允许单集快捷播放，不改变文件归属和连播规则。
        let single = range.count == 1 && (file.episodeNumberEnd == nil || file.episodeNumberEnd == file.episodeNumber)
        let datedNative = single && airDate == .matches && key.episodeGroup == nil && copy.seriesID != nil
          && file.seasonNumber == key.season && file.episodeNumber == range.lowerBound
          && !plan.conflicts.contains(file.id) && evidence.permitsDateMatch(for: file)
        var matched = false
        for number in range {
          guard let id = season.episodes[number]?.id else { continue }
          let match = UncertainEpisodeMatch(
            season: key.season, episode: number, episodeGroup: key.episodeGroup, airDate: airDate,
            hasConsistentSeasonOffset: hasOffset, serverHasNoMetadata: hasNoMetadata,
            identityConflict: evidence.conflicts(file), numberingConflict: plan.conflicts.contains(file.id),
            titleMatches: titleMatches,
            permitsNumberPlayback: permitsNumberPlayback && file.seriesID != nil,
            nativeAirDate: datedNative ? first?.airDate : nil,
            corroboratedByRecord: plan.possibleCombinations[file.id] != nil && file.seriesID != nil)
          uncertain[id, default: []].append(UncertainFile(item: file, match: match))
          matched = true
        }
        guard matched else {
          summary.unplaced += 1
          continue
        }
        summary.bySeasonEpisode += 1
        switch airDate {
        case .matches: summary.airDateMatches += 1
        case .differs: summary.airDateDiffers += 1
        case .unknown: break
        }
      case .unidentified:
        // 认不出季号集号，但编号在 TMDB 反查到了这部剧的一集。
        if let found = evidence.lookedUp(file) {
          lateMatches.append((file, found.tmdbEpisodeID, .externalID(source: found.source, value: found.value)))
          summary.byLookup += 1
        } else {
          summary.unidentified += 1
        }
      }
    }
    // TMDB 单集 ID 和已核实的合并范围在前。同一档按媒体服务器的顺序保留所有版本。
    for (file, ids) in recorded.sorted(by: { plan.priority(of: $0.file) > plan.priority(of: $1.file) }) {
      ids.forEach { confirm(file, as: $0) }
    }
    for (file, id, _) in lateMatches { confirm(file, as: id) }
    confirmedBy = Dictionary(lateMatches.map { ($0.file.id, $0.basis) }, uniquingKeysWith: { first, _ in first })
    self.confirmed = confirmed
    // 同服不同条目指向同一文件时，单凭集号不能把已经确认的文件再当成另一集自动播放。
    var confirmedByPath: [String: Set<Int>] = [:]
    if !uncertain.isEmpty || !pending.isEmpty {
      for (id, files) in confirmed {
        for file in files {
          guard let path = file.path, path.nilIfBlank != nil else { continue }
          confirmedByPath[path, default: []].insert(id)
        }
      }
    }
    recoveryInputs = EpisodeGroupRecovery.Input.prepare(
      pending, evidence: evidence, transfers: transfers, files: plan.files,
      occupied: {
        var paths = Set(confirmedByPath.keys)
        for files in uncertain.values { paths.formUnion(files.compactMap(\.item.path)) }
        return paths
      })
    var numberMatches: [String: [Int: UncertainEpisodeMatch]] = [:]
    for (id, files) in uncertain {
      for (position, file) in files.enumerated() {
        var match = file.match
        if let path = file.item.path, let ids = confirmedByPath[path], !ids.contains(id),
          file.item.episodeNumberEnd == nil || file.item.episodeNumberEnd == file.item.episodeNumber {
          match.pathConflict = true
          uncertain[id]?[position] = UncertainFile(item: file.item, match: match)
        }
        numberMatches[file.item.id, default: [:]][id] = match
      }
    }
    var coverage: [String: Set<Int>] = [:]
    for (id, files) in confirmed {
      for file in files where file.episodeNumberEnd != nil || (plan.placements[file.id]?.episodes.count ?? 0) > 1 {
        coverage[file.id, default: []].insert(id)
      }
    }
    for (file, matches) in numberMatches where matches.count > 1 && !matches.values.contains(where: \.requiresManualConfirmation) {
      coverage[file] = Set(matches.keys)
    }
    firstEpisodeByFile = firstEpisodes
    coverageByFile = coverage.filter { $0.value.count > 1 }
    // 确认的合并文件不经过 numberMatches。按已核对的集表保留每一集的位置，不能按 ID 排序推算。
    var merged: [String: EpisodeCoverage.Numbering] = [:]
    for file in plan.files {
      guard let ids = coverageByFile[file.id], numberMatches[file.id] == nil,
        let first = file.episodeNumber else { continue }
      let placement: EpisodePlacement
      switch plan.step(for: file) {
      case .recorded(let record) where record.agreesWithNumbering(of: file):
        placement = record
      case .numbered(let key, let range) where key.episodeGroup == nil:
        placement = EpisodePlacement(list: key, episodes: Array(range))
      default: continue
      }
      guard let list = seasonEvidence[placement.list] else { continue }
      var numbers = [Int: Int]()
      for number in placement.episodes {
        guard let id = list.episodes[number]?.id, ids.contains(id) else { continue }
        if numbers.updateValue(number, forKey: id) != nil {
          numbers.removeAll()
          break
        }
      }
      guard numbers.count == ids.count, numbers.values.min() == first else { continue }
      merged[file.id] = .init(fileID: file.id, list: placement.list, numbers: numbers)
    }
    mergedNumbering = merged
    self.numberMatches = numberMatches
    conflictingFileIDs = Set(plan.files.filter { evidence.conflicts($0) }.map(\.id))
    numberingGroups = plan.groups
    var numberedEpisodeIDs: [String: Int] = [:]
    for file in plan.files where plan.groups[file.id] != nil {
      guard let season = file.seasonNumber, let number = file.episodeNumber,
        let id = lists[EpisodeListKey(episodeGroup: plan.groups[file.id], season: season)]?
          .first(where: { $0.episodeNumber == number })?.id
      else { continue }
      numberedEpisodeIDs[file.id] = id
    }
    self.numberedEpisodeIDs = numberedEpisodeIDs
    // 后续集仅供手选，不放入整剧续播的编号表或跳集所依据的多集范围。
    for file in plan.files {
      guard let hint = plan.possibleCombinations[file.id], let list = lists[hint.list],
        let first = hint.episodes.first, let firstID = Self.episodeID(number: first, in: list),
        !evidence.conflicts(file),
        confirmed[firstID]?.contains(where: { $0.id == file.id }) == true || numberMatches[file.id]?[firstID] != nil
      else { continue }
      for number in hint.episodes.dropFirst() {
        guard let id = Self.episodeID(number: number, in: list), id != firstID else { continue }
        let match = UncertainEpisodeMatch(season: hint.list.season, episode: number,
          episodeGroup: hint.list.episodeGroup, airDate: .unknown, possibleCombined: true)
        uncertain[id, default: []].append(UncertainFile(item: file, match: match))
      }
    }
    additionalCandidates = uncertain.filter { confirmed[$0.key] != nil }
    self.uncertain = uncertain.filter { confirmed[$0.key] == nil }.mapValues { files in
      files.filter { !$0.match.identityConflict } + files.filter(\.match.identityConflict)
    }
    unidentifiedFileCount = summary.unidentified
    let placed = Set(confirmed.values.flatMap { $0.map(\.id) })
    let unresolved = plan.files.filter { file in
      !placed.contains(file.id) && evidence.lookups[file.id]?.leavesFileUnplaced == true
    }
    unresolvedFileCount = unresolved.count
    // 都是查到了但对不上（歧义、身份冲突）时不承诺重试；有没查成的才是“稍后自动重试”。
    let stillUnanswered = unresolved.contains { evidence.lookups[$0.id] == .unresolved }
    checkingFileCount = unresolved.filter { evidence.checkingFiles.contains($0.id) }.count
    unverifiedReason =
      evidence.librarySettingsUnknown ? .librarySettingsUnreadable : stillUnanswered ? .lookupIncomplete : .idsDisagree
    self.summary = summary
  }

  /// 在原生索引的副本上合入本人已核实的目标，保留同集其他文件。
  func supplementing(_ target: MoviePilotEpisode, with file: ServerMediaItem) -> Self {
    guard let id = target.tmdbEpisodeID, let number = target.episodeNumber, !episodeIDs.contains(id) else { return self }
    // 已找到首页之外的文件，未补查的其他集也不能再仅凭这一页判缺。
    var result = unableToVerifySeason()
    if file.tmdbEpisodeID == id {
      result.confirmed[id] = [file]
    } else {
      let match = UncertainEpisodeMatch(
        season: target.seasonNumber, episode: number, episodeGroup: nil,
        airDate: AirDateCheck.compare(server: file.premiereDate, moviePilot: target.airDate),
        serverHasNoMetadata: file.externalIDs.isEmpty && AirDateCheck.day(file.premiereDate) == nil,
        permitsNumberPlayback: true)
      result.uncertain[id] = [UncertainFile(item: file, match: match)]
      result.numberMatches[file.id] = [id: match]
    }
    return result
  }

  func unableToVerifySeason() -> Self {
    var result = self
    result.incompleteReason = incompleteReason ?? "“\(serverName)”未能核实该季的集列表，请重新核对"
    return result
  }

  /// 切换剧集组只影响卡片的快捷播放许可，不必复制整剧的匹配表。
  func forDisplay(group: String?) -> Self {
    var result = self
    result.displayGroup = group
    return result
  }

  /// 查不到默认表和默认表明确没有本季是两件事。请求失败时不推断编号。
  mutating func keepUnplaced(in seasons: Set<Int>) {
    recoveryInputs.removeAll { !seasons.contains($0.position.season) }
  }

  mutating func addRecovered(
    _ files: [UncertainFile], for id: Int, evidence: [String: EpisodeGroupRecovery.Evidence]
  ) {
    guard !files.isEmpty, !disputedCoverage.contains(id), !uncertainGroupEpisodes.contains(id) else { return }
    // 续播需要知道每份文件的位置。只有本服还没有候选时，找回的文件才参与选片。
    let selectable = confirmed[id] == nil && uncertain[id] == nil
    if selectable { uncertain[id] = files }
    for file in files {
      let itemID = file.item.id
      if file.match.requiresManualConfirmation {
        guard selectable else { continue }
      } else if file.item.isEpisodeSummary, file.item.episodeNumberEnd != nil {
        numberMatches[itemID, default: [:]][id] = file.match
        if let matches = numberMatches[itemID], matches.count > 1 {
          coverageByFile[itemID] = Set(matches.keys)
        }
      } else {
        numberMatches[itemID] = [id: file.match]
      }
      if let proof = evidence[itemID] { recoveryEvidence[itemID] = proof }
    }
  }

  struct ListRequest: Sendable {
    let required: Set<EpisodeListKey>
    let comparisons: Set<EpisodeListKey>
    var all: Set<EpisodeListKey> { required.union(comparisons) }
  }

  /// 跨季推断的对照表读不到时仍可按原生编号匹配。
  static func listRequest(
    for episodes: [ServerMediaItem], records: [EpisodeTransferRecord] = [], history: EpisodeTransferEvidence? = nil,
    listedSeriesIDs: [String: String] = [:]
  ) -> ListRequest {
    let plan = Plan(episodes: episodes, history: history ?? .init(records: records), listedSeriesIDs: listedSeriesIDs)
    var keys = Set(
      plan.files.filter { coveredRange(of: $0) != nil }.compactMap(\.seasonNumber).map {
        EpisodeListKey(episodeGroup: nil, season: $0)
      })
    keys.formUnion(plan.possibleCombinations.values.map(\.list))
    for file in plan.files where file.tmdbEpisodeID != nil && file.episodeNumberEnd == nil {
      if let placement = plan.placements[file.id], placement.episodes.count > 1 { keys.insert(placement.list) }
    }
    let identified = Set(plan.files.filter { $0.tmdbEpisodeID != nil }.map { SeasonCopy($0, listedSeriesIDs: listedSeriesIDs) })
    for file in plan.files where file.tmdbEpisodeID == nil {
      switch plan.step(for: file) {
      case .recorded(let placement): keys.insert(placement.list)
      case .numbered(let key, _):
        keys.insert(key)
        // 推断的剧集组还要通过目录中已有的单集编号核对。
        if key.episodeGroup != nil, identified.contains(SeasonCopy(file, listedSeriesIDs: listedSeriesIDs)) {
          keys.insert(EpisodeListKey(episodeGroup: nil, season: key.season))
        }
      case .unidentified: break
      }
    }
    let optional = plan.comparisonLists.union((history?.cachedSingles ?? []).map(\.list))
    return ListRequest(required: keys, comparisons: optional.subtracting(keys))
  }

  private enum Step {
    case recorded(EpisodePlacement)
    case numbered(EpisodeListKey, ClosedRange<Int>)
    /// 季号或集号缺失，或集号范围大得不像一个文件：不知道是哪一集。
    case unidentified
  }

  private struct SeasonEvidence {
    let listedNumbers: Set<Int>
    let episodes: [Int: TmdbEpisode]
    let titleCounts: [String: Int]
    let minimumDateGap: Int?

    init(_ list: [TmdbEpisode]) {
      let numbered = list.compactMap { episode in episode.episodeNumber.map { ($0, episode) } }
      let groups = Dictionary(grouping: numbered, by: \.0)
      listedNumbers = Set(groups.keys)
      episodes = groups.compactMapValues { entries in entries.count == 1 ? entries.first?.1 : nil }
      titleCounts = Dictionary(grouping: list.compactMap { EpisodeTitle.normalized($0.name) }, by: { $0 }).mapValues(\.count)
      let dates = list.compactMap { AirDateCheck.day($0.airDate)?.number }.sorted()
      minimumDateGap = zip(dates, dates.dropFirst()).map { $1 - $0 }.min()
    }

    func uniqueTitle(of episode: TmdbEpisode) -> String? {
      guard let title = EpisodeTitle.normalized(episode.name), titleCounts[title] == 1 else { return nil }
      return title
    }
  }

  struct SeasonCopy: Hashable {
    let seriesID: String?
    let season: Int?

    init(_ file: ServerMediaItem, listedSeriesIDs: [String: String]) {
      seriesID = file.seriesID?.nilIfBlank ?? listedSeriesIDs[file.id]
      season = file.seasonNumber
    }
  }

  /// 每个没有编号的文件走哪一步。`requiredLists` 和建表共用，读的列表和用的列表一致。
  private struct Plan {
    let files: [ServerMediaItem]
    enum RecordPriority: Comparable {
      case conflicting, unnumbered, matchingNumber, exactPath
    }
    private var priorities: [String: RecordPriority] = [:]

    func priority(of file: ServerMediaItem) -> RecordPriority {
      priorities[file.id] ?? .unnumbered
    }

    /// 服务器条目 ID → 整理记录里的位置。
    private(set) var placements: [String: EpisodePlacement]
    private(set) var groups: [String: String]
    private var conflictingNumbers: [String: EpisodePlacement] = [:]
    var comparisonLists = Set<EpisodeListKey>()
    var uncertainGroupEpisodes = Set<Int>()
    let conflicts: Set<String>
    var possibleCombinations: [String: EpisodePlacement] = [:]

    private struct Directory: Hashable {
      let seriesID: String
      let season: Int
      let path: String

      init?(_ file: File) {
        guard let series = file.copy.seriesID, let season = file.copy.season else { return nil }
        self.seriesID = series
        self.season = season
        guard let slash = file.path.stemPath.lastIndex(of: "/") else { return nil }
        path = String(file.path.stemPath.prefix(through: slash))
      }
    }

    init(
      episodes: [ServerMediaItem], history: EpisodeTransferEvidence, listedSeriesIDs: [String: String],
      lists: [EpisodeListKey: SeasonEvidence]? = nil
    ) {
      files = episodes.filter(\.hasFile)
      if history.records.isEmpty {
        placements = [:]
        groups = [:]
        conflicts = []
        return
      }
      let paths = files.compactMap { file in
        EpisodeFilePath(path: file.path, season: file.seasonNumber, episode: file.episodeNumber).map {
          File(item: file, path: $0, copy: SeasonCopy(file, listedSeriesIDs: listedSeriesIDs))
        }
      }
      let local = paths.map(\.path)
      let matches = EpisodeFilePath.matches(history.records, paths: local, unresolvedPaths: history.unresolvedPaths)
      let prefixMatches = history.completePrefixRecords.isEmpty ? [:]
        : EpisodeFilePath.matches(history.completePrefixRecords, paths: local)
      var resolved: [String: EpisodePlacement] = [:]
      var conflicts = Set<String>()
      for file in paths {
        guard let match = file.path.match(in: matches) else { continue }
        guard let placement = match.placement else {
          if match.rank == .exact || file.item.tmdbEpisodeID == nil { conflicts.insert(file.item.id) }
          continue
        }
        let agrees = placement.agreesWithNumbering(of: file.item)
        let priority: RecordPriority
        if match.rank == .exact { priority = .exactPath }
        else if agrees { priority = .matchingNumber }
        else if file.item.seasonNumber == nil || file.item.episodeNumber == nil { priority = .unnumbered }
        else { priority = .conflicting }
        priorities[file.item.id] = priority
        if file.item.episodeNumberEnd != nil {
          // 原生范围优先，整理记录不能缩短、扩大或改写已声明的合并集。
          if agrees { resolved[file.item.id] = placement }
          else { conflicts.insert(file.item.id) }
        } else if priority == .conflicting, file.item.tmdbEpisodeID == nil {
          // 先让该文件按原生编号参与匹配。待对照各套集表后，才能判断是否有更可靠的同集文件。
          if history.complete && !match.needsDeclaredRange {
            conflictingNumbers[file.item.id] = placement
            comparisonLists.insert(placement.list)
          }
        } else if !match.needsDeclaredRange && (history.complete || !match.requiresCompleteHistory) {
          resolved[file.item.id] = placement
        } else if agrees {
          possibleCombinations[file.item.id] = placement
        } else if !match.needsDeclaredRange && file.item.tmdbEpisodeID == nil {
          conflicts.insert(file.item.id)
        }
      }
      var scopes: [Directory: Set<EpisodeListKey>] = [:]
      var prefixAnchors = Set<Directory>()
      var disputed = Set<Directory>()
      for file in paths {
        guard let directory = Directory(file) else { continue }
        if conflicts.contains(file.item.id) { disputed.insert(directory) }
        guard let placement = resolved[file.item.id], directory.season == placement.list.season,
          let number = file.item.episodeNumber, placement.episodes.first == number else { continue }
        scopes[directory, default: []].insert(placement.list)
        if file.path.match(in: prefixMatches)?.placement == placement { prefixAnchors.insert(directory) }
      }
      // 目录只提供编号顺序的线索。只要本目录任一已知单集与这种顺序不符，就不能推给其他文件。
      if let lists {
        for file in paths {
          guard let id = file.item.tmdbEpisodeID, let number = file.item.episodeNumber,
            let directory = Directory(file), let keys = scopes[directory], keys.count == 1, let key = keys.first
          else { continue }
          if lists[key]?.episodes[number]?.id != id { disputed.insert(directory) }
        }
      }
      var groups = resolved.compactMapValues(\.list.episodeGroup)
      for file in paths where resolved[file.item.id] == nil && file.item.tmdbEpisodeID == nil {
        guard let directory = Directory(file), let keys = scopes[directory] else { continue }
        // 同目录的实际记录可提示应查哪套集表。即使扩查未读全，也只据此按号匹配，不确认文件身份。
        guard keys.count == 1, !disputed.contains(directory), let group = keys.first?.episodeGroup else { continue }
        groups[file.item.id] = group
      }
      // 整季没有记录时，只参考同一整剧条目确实命中的其他正片季。默认顺序也参与比较。
      // 扩查未读完时，只允许已读完的前缀查询独立核实的副本提供剧集组，扩查中的反例仍然有效。
      if history.complete || !prefixAnchors.isEmpty {
        let byCopy = Dictionary(grouping: scopes.keys.filter { $0.season > 0 }, by: \.seriesID)
        let ambiguous = Set(disputed.map(\.seriesID))
        let seasons = Dictionary(grouping: files) { SeasonCopy($0, listedSeriesIDs: listedSeriesIDs) }
        for (copy, entries) in seasons {
          guard let series = copy.seriesID, let season = copy.season, season > 0,
            let directories = byCopy[series], !directories.contains(where: { $0.season == season }),
            history.complete || !prefixAnchors.isDisjoint(with: directories),
            entries.contains(where: { $0.tmdbEpisodeID == nil }),
            !entries.contains(where: { resolved[$0.id] != nil || conflicts.contains($0.id) }) else { continue }
          let anchors = Set(directories.flatMap { scopes[$0] ?? [] })
          let orders = Set(anchors.map(\.episodeGroup))
          let candidates = orders.compactMap { $0.map { EpisodeListKey(episodeGroup: $0, season: season) } }
          guard let candidate = candidates.first else { continue }
          comparisonLists.formUnion(candidates)
          comparisonLists.formUnion(anchors)
          guard let lists else { continue }
          // 有一集带可靠编号时，先核对目标季的集号确实符合这套顺序。
          let consistent = orders.count == 1 && !ambiguous.contains(series)
            && anchors.allSatisfy { lists[$0] != nil }
            && entries.allSatisfy { item in
              guard let id = item.tmdbEpisodeID, let number = item.episodeNumber else { return true }
              return lists[candidate]?.episodes[number]?.id == id
            }
          for item in entries where item.tmdbEpisodeID == nil {
            guard let number = item.episodeNumber else { continue }
            let ids = candidates.compactMap { lists[$0]?.episodes[number]?.id }
            if consistent, !ids.isEmpty {
              groups[item.id] = candidate.episodeGroup
            } else {
              uncertainGroupEpisodes.formUnion(ids)
            }
          }
        }
      }
      for (id, placement) in possibleCombinations { groups[id] = placement.list.episodeGroup }
      placements = resolved
      self.groups = groups
      self.conflicts = conflicts
    }

    /// 列表请求阶段只收集候选。等所有可靠来源都已展开到 TMDB 单集，才采用没有竞争对象的弱记录。
    mutating func resolveConflictingNumbers(confirmed: some Sequence<Int>, lists: [EpisodeListKey: SeasonEvidence]) {
      guard !conflictingNumbers.isEmpty else { return }
      var claimed = Set(confirmed)
      for file in files where file.tmdbEpisodeID == nil {
        switch step(for: file) {
        case .recorded(let placement):
          claimed.formUnion(placement.episodes.compactMap { lists[placement.list]?.episodes[$0]?.id })
        case .numbered(let key, let range):
          claimed.formUnion(range.compactMap { lists[key]?.episodes[$0]?.id })
        case .unidentified: break
        }
      }
      for (file, placement) in conflictingNumbers {
        let ids = placement.episodes.compactMap { lists[placement.list]?.episodes[$0]?.id }
        guard !ids.isEmpty, claimed.isDisjoint(with: ids) else { continue }
        placements[file] = placement
        groups[file] = placement.list.episodeGroup
      }
    }

    private struct File {
      let item: ServerMediaItem
      let path: EpisodeFilePath
      let copy: SeasonCopy
    }

    func step(for file: ServerMediaItem) -> Step {
      if let placement = placements[file.id] { return .recorded(placement) }
      return Self.numbering(of: file, group: groups[file.id])
    }

    private static func numbering(of file: ServerMediaItem, group: String?) -> Step {
      guard let season = file.seasonNumber, season >= 0, let first = file.episodeNumber, first >= 0 else { return .unidentified }
      let last = max(file.episodeNumberEnd ?? first, first)
      guard last - first < EpisodeTransferRecord.maximumEpisodesPerFile else { return .unidentified }
      return .numbered(EpisodeListKey(episodeGroup: group, season: season), first...last)
    }

    func seasonOffsets(
      using seasons: [EpisodeListKey: SeasonEvidence], filesBySeason: [SeasonCopy: [ServerMediaItem]]
    ) -> Set<SeasonCopy> {
      return Set(filesBySeason.compactMap { copy, entries in
        guard copy.seriesID != nil, let season = copy.season, season > 0,
          !entries.contains(where: { groups[$0.id] != nil }) else { return nil }
        let key = EpisodeListKey(episodeGroup: nil, season: season)
        guard let evidence = seasons[key], let gap = evidence.minimumDateGap, gap > 4 else { return nil }
        var datedEpisodes: Set<Int> = []
        var offsets: Set<Int> = []
        for file in entries {
          let date = AirDateCheck.day(file.premiereDate)
          guard let number = file.episodeNumber, let episode = evidence.episodes[number], let id = episode.id,
            file.episodeNumberEnd == nil || file.episodeNumberEnd == number
          else {
            if date != nil { return nil }
            continue
          }
          if let idOnFile = file.tmdbEpisodeID, idOnFile != id { return nil }
          if let placement = placements[file.id], placement.list != key || placement.episodes != [number] { return nil }
          if EpisodeTitle.conflicts(file.name, episode.name) { return nil }
          guard let date else { continue }
          guard let tmdbDate = AirDateCheck.day(episode.airDate) else { return nil }
          let delta = date.number - tmdbDate.number
          guard (2...3).contains(abs(delta)), 2 * abs(delta) < gap else { return nil }
          offsets.insert(delta)
          datedEpisodes.insert(number)
        }
        return offsets.count == 1 && datedEpisodes.count >= 3 ? copy : nil
      })
    }
  }

  private static func episodeID(number: Int, in list: [TmdbEpisode]?) -> Int? {
    list?.first { $0.episodeNumber == number }?.id
  }

  /// 带 TMDB 单集编号的文件包含的集号范围；只含一集、缺编号、季号或集号时为 nil。
  private static func coveredRange(of file: ServerMediaItem) -> ClosedRange<Int>? {
    guard file.tmdbEpisodeID != nil, file.seasonNumber != nil, let first = file.episodeNumber,
      let last = file.episodeNumberEnd, last > first
    else { return nil }
    return first...last
  }

  // MARK: 起播前核对

  enum Recheck: Equatable, Sendable {
    /// 还是对应表里记的那一集
    case same
    /// 条目变了（编号、外部编号、季号集号或文件路径不同），对应表要重读
    case changed
    case recoveryDateConflict
    /// 对应时带着 TMDB 单集编号，重新读取却没有了
    case lostEpisodeID
    /// 只知道条目 ID（播放中换集），条目上又没有编号，要按对应表核对
    case needsIndex
  }

  /// 摘要不能证实新出现的 TVDB / IMDb 编号，仍须由原剧、文件、季集范围和已知编号共同核对。
  static func matchesSummary(_ file: ServerMediaItem, _ fresh: ServerMediaItem) -> Bool {
    guard file.hasFile, file.kind == .episode, let series = file.seriesID?.nilIfBlank,
      fresh.hasFile, fresh.kind == .episode, fresh.id == file.id,
      fresh.episodeSeasonID == nil || file.episodeSeasonID == nil || fresh.episodeSeasonID == file.episodeSeasonID
    else { return false }
    if let owner = fresh.seriesID {
      guard owner == series else { return false }
    } else {
      guard file.hasEpisodeListing, let season = file.seasonNumber, season >= 0,
        let number = file.episodeNumber, number >= 0 else { return false }
    }
    return fresh.seasonNumber == file.seasonNumber
      && fresh.episodeNumber == file.episodeNumber && fresh.episodeNumberEnd == file.episodeNumberEnd
      && file.externalIDs.allSatisfy { fresh.externalIDs[$0.key] == $0.value }
  }

  /// 起播前重新读到的条目还是不是要播的这一集。`recorded` 是对应表里记的条目，只知道条目 ID 时为 nil。
  /// `basis` 是对应表按外部编号反查或按标题核实时的依据（见 `confirmedBy`），复核时它也不能变。
  static func recheck(
    _ fresh: ServerMediaItem, recorded: ServerMediaItem?, tmdbEpisodeID: Int, basis: EpisodeConfirmationBasis? = nil
  ) -> Recheck {
    if let recorded, recorded.isEpisodeSummary {
      guard matchesSummary(recorded, fresh) else { return .changed }
      return fresh.tmdbEpisodeID == nil || fresh.tmdbEpisodeID == tmdbEpisodeID ? .same : .changed
    }
    if recorded == nil, fresh.tmdbEpisodeID == tmdbEpisodeID, coveredRange(of: fresh) != nil { return .needsIndex }
    if fresh.tmdbEpisodeID == tmdbEpisodeID { return .same }
    guard let recorded else { return fresh.tmdbEpisodeID == nil ? .needsIndex : .changed }
    if let recordedID = recorded.tmdbEpisodeID {
      guard let freshID = fresh.tmdbEpisodeID else { return .lostEpisodeID }
      // 包含多集的文件：编号和集号范围都和对应表里记的一样（对应表按这些确认过它包含要播的这一集）。
      guard let range = coveredRange(of: recorded), recordedID == freshID,
        fresh.seasonNumber == recorded.seasonNumber, coveredRange(of: fresh) == range
      else { return .changed }
      return .same
    }
    switch basis {
    case .title(let externalIDs):
      guard fresh.hasFile, fresh.seriesID == recorded.seriesID,
        let title = EpisodeTitle.normalized(fresh.name), title == EpisodeTitle.normalized(recorded.name),
        ExternalEvidenceRequest.lookupIDs(of: fresh) == externalIDs
      else { return .changed }
    case .externalID(let source, let value):
      guard fresh.hasFile, fresh.seriesID == recorded.seriesID, fresh.externalIDs[source] == value else { return .changed }
    case nil:
      // 按整理记录或季号集号对应的：能反查的外部编号也不能变。补查按这些编号判断过它是不是这部剧的这一集
      // ，重新刮削换了编号要按新编号重建对应表。
      guard ExternalEvidenceRequest.lookupIDs(of: fresh) == ExternalEvidenceRequest.lookupIDs(of: recorded) else {
        return .changed
      }
    }
    return unnumberedFileUnchanged(fresh, recorded) ? .same : .changed
  }

  /// 详情直接打开的无编号文件，换版时可能只读到 UserData。已知归属不能冲突，缺字段不补造单集身份。
  static func matchesDirectFile(_ recorded: ServerMediaItem, _ fresh: ServerMediaItem, matchedEpisode: Bool) -> Bool {
    guard fresh.kind == .episode, fresh.hasFile, fresh.id == recorded.id else { return false }
    if matchedEpisode || recorded.tmdbEpisodeID != nil {
      return admit(fresh, as: EpisodeFileJudgement(file: recorded, tmdbEpisodeID: nil)) == .same
    }
    func agrees<T: Equatable>(_ old: T?, _ new: T?) -> Bool {
      guard let old, let new else { return true }
      return old == new
    }
    return sameSeries(fresh, recorded) && agrees(recorded.episodeSeasonID, fresh.episodeSeasonID)
      && agrees(recorded.seasonNumber, fresh.seasonNumber) && agrees(recorded.episodeNumber, fresh.episodeNumber)
      && agrees(recorded.episodeNumberEnd, fresh.episodeNumberEnd) && agrees(recorded.path, fresh.path)
      && recorded.externalIDs.allSatisfy { agrees($0.value, fresh.externalIDs[$0.key]) }
  }

  /// 还在同一部剧的条目下（两次都读到所属剧时要一致）：同一个条目被归到别的剧，之前的对应就不算数。
  private static func sameSeries(_ fresh: ServerMediaItem, _ recorded: ServerMediaItem) -> Bool {
    fresh.seriesID == nil || recorded.seriesID == nil || fresh.seriesID == recorded.seriesID
  }

  /// 没有 TMDB 单集编号的文件：仍然没有编号，还在同一部剧下，季号集号和文件路径都没变。
  private static func unnumberedFileUnchanged(_ fresh: ServerMediaItem, _ recorded: ServerMediaItem) -> Bool {
    fresh.tmdbEpisodeID == nil && sameSeries(fresh, recorded) && fresh.seasonNumber == recorded.seasonNumber
      && fresh.episodeNumber == recorded.episodeNumber && fresh.episodeNumberEnd == recorded.episodeNumberEnd
      && (fresh.path == nil || recorded.path == nil || fresh.path == recorded.path)
  }

  /// 起播前现读的条目还能不能按之前的判断播。按集起播（`EpisodeResolver.prepareFirstPlayable`）和详情页
  /// 「继续播放」按服务器上这份续播（`PlaybackTarget.seriesFile`）都按这一处：
  /// - 当成某一集播时复核条目仍对应目标单集。依赖日期自动选择的文件还要排除详情日期反证。
  /// - 对不到集列表的：按原文件播，复核同剧、季集范围和已有编号。摘要补出的编号没有指定的目标集要比对。
  static func admit(_ fresh: ServerMediaItem, as judgement: EpisodeFileJudgement) -> Recheck {
    if judgement.recoveryDates.conflict(with: fresh) != nil { return .recoveryDateConflict }
    if let owner = judgement.listedSeriesID, let current = fresh.seriesID, owner != current { return .changed }
    let coverage = judgement.coverage
    if !coverage.ids.isEmpty {
      guard let recorded = judgement.file, fresh.kind == .episode, fresh.hasFile, fresh.id == recorded.id,
        sameSeries(fresh, recorded), fresh.seasonNumber == recorded.seasonNumber,
        fresh.episodeNumber == recorded.episodeNumber, fresh.episodeNumberEnd == recorded.episodeNumberEnd,
        recorded.path == nil || recorded.path == fresh.path,
        judgement.tmdbEpisodeID.map(coverage.ids.contains) ?? true else { return .changed }
      if recorded.isEpisodeSummary, !matchesSummary(recorded, fresh) { return .changed }
      if let current = fresh.tmdbEpisodeID {
        // 包含后续集时，详情给出的是整份文件的首集编号。已有编号和原来核实过的归属仍须一致。
        guard current == coverage.firstID, coverage.ids.contains(current),
          recorded.tmdbEpisodeID == nil || recorded.tmdbEpisodeID == current else { return .changed }
        if recorded.tmdbEpisodeID == nil,
          !ExternalEvidenceRequest.lookupIDs(of: recorded).allSatisfy({ fresh.externalIDs[$0.key] == $0.value }) {
          return .changed
        }
        return .same
      }
      if recorded.tmdbEpisodeID != nil { return .lostEpisodeID }
    }
    guard let tmdbEpisodeID = judgement.tmdbEpisodeID else {
      guard let recorded = judgement.file else { return .changed }
      if recorded.isEpisodeSummary {
        return matchesSummary(recorded, fresh) ? .same : .changed
      }
      if let recordedID = recorded.tmdbEpisodeID {
        guard let freshID = fresh.tmdbEpisodeID else { return .lostEpisodeID }
        guard freshID == recordedID, sameSeries(fresh, recorded), fresh.seasonNumber == recorded.seasonNumber,
          fresh.episodeNumber == recorded.episodeNumber, fresh.episodeNumberEnd == recorded.episodeNumberEnd
        else { return .changed }
        return .same
      }
      guard ExternalEvidenceRequest.lookupIDs(of: fresh) == ExternalEvidenceRequest.lookupIDs(of: recorded),
        unnumberedFileUnchanged(fresh, recorded)
      else { return .changed }
      return .same
    }
    return recheck(fresh, recorded: judgement.file, tmdbEpisodeID: tmdbEpisodeID, basis: judgement.basis)
  }

  /// 判断「这份文件按哪一集播」时，起播前复核要用的依据（见 `admit`）。`tmdbEpisodeID` 为 nil：对不到集列表。
  func judgement(of file: ServerMediaItem, as tmdbEpisodeID: Int?, forCard: Bool = false) -> EpisodeFileJudgement {
    let proof = tmdbEpisodeID == nil ? nil : recoveryEvidence[file.id]
    var dates = proof?.dates ?? .init()
    if forCard, proof == nil, let id = tmdbEpisodeID,
      let expected = uncertainEpisodes(tmdbEpisodeID: id).first(where: { $0.item.id == file.id })?.match.requiredCardDate {
      dates = .init(values: [expected], alternatives: [])
    }
    return EpisodeFileJudgement(
      file: file, tmdbEpisodeID: tmdbEpisodeID, basis: confirmedBy[file.id],
      coverage: coverage(of: file), listedSeriesID: listedSeriesIDs[file.id],
      recovery: proof, recoveryDates: dates)
  }

  struct WatchedFile: Sendable {
    let file: ServerMediaItem
    let ids: Set<Int>
    let confirmed: Bool
  }

  /// 仅在观看记录用到了找回的编号时，按文件汇总同一轮清单的进度。候选优先级不影响文件归属。
  func mixedWatchHistory() -> [String: WatchedFile] {
    guard !recoveryEvidence.isEmpty else { return [:] }
    var history: [String: WatchedFile] = [:]
    func numbered(_ file: ServerMediaItem) {
      guard !conflictingFileIDs.contains(file.id), let matches = numberMatches[file.id],
        !matches.isEmpty, !matches.values.contains(where: \.requiresManualConfirmation),
        file.watchState.completed || file.watchState.resumes else { return }
      history[file.id] = WatchedFile(file: file, ids: Set(matches.keys), confirmed: false)
    }
    for input in recoveryInputs { numbered(input.item) }
    guard !history.isEmpty else { return [:] }
    for candidates in uncertain.values { for candidate in candidates { numbered(candidate.item) } }
    for candidates in additionalCandidates.values { for candidate in candidates { numbered(candidate.item) } }
    for (id, files) in confirmed {
      for file in files where file.watchState.completed || file.watchState.resumes {
        history[file.id] = WatchedFile(
          file: file, ids: coverageByFile[file.id] ?? [id], confirmed: !conflictingFileIDs.contains(file.id))
      }
    }
    // 与原生进度共用正片筛选，特别篇和无编号条目不能把正片进度拖入跨季补查。
    let pool = PlaybackEpisodeProgress.episodePool(history.values.map(\.file))
    let ids = Set(pool.map(\.id))
    return history.filter { ids.contains($0.key) }
  }

  /// 只给已在本服唯一落位的原文件补队列，不以另一份副本替换进度来源。
  func recoveredJudgement(for file: ServerMediaItem) -> EpisodeFileJudgement? {
    guard let matches = numberMatches[file.id],
      let (id, match) = matches.first(where: { $0.value.episode == file.episodeNumber }),
      match.recovery != nil, !match.requiresManualConfirmation,
      recoveryEvidence[file.id] != nil else { return nil }
    return judgement(of: file, as: id)
  }

  func coverage(of file: ServerMediaItem) -> EpisodeCoverage {
    var result = EpisodeCoverage()
    let matches = numberMatches[file.id]
    if let ids = coverageByFile[file.id] {
      result.ids = ids
      result.firstID = file.tmdbEpisodeID ?? firstEpisodeByFile[file.id]
        ?? matches?.first(where: { $0.value.episode == file.episodeNumber })?.key
    }
    if let matches, let first = matches.values.first, first.season == file.seasonNumber,
      matches.values.allSatisfy({ !$0.requiresManualConfirmation && $0.season == first.season && $0.episodeGroup == first.episodeGroup }) {
      let groups = recoveryEvidence[file.id]?.matchingGroups ?? []
      result.numbering = .init(fileID: file.id, list: .init(episodeGroup: groups.min() ?? first.episodeGroup, season: first.season),
        numbers: matches.mapValues(\.episode), matchingGroups: groups)
    } else if let merged = mergedNumbering[file.id] {
      result.numbering = merged
    } else if let group = numberingGroups[file.id], let season = file.seasonNumber, let number = file.episodeNumber,
      let id = numberedEpisodeIDs[file.id] {
      result.numbering = .init(fileID: file.id, list: .init(episodeGroup: group, season: season), numbers: [id: number])
    }
    return result
  }

  // MARK: 查询

  /// 这一集确定的文件，服务器返回的顺序。
  func confirmedEpisodes(tmdbEpisodeID: Int) -> [ServerMediaItem] {
    confirmed[tmdbEpisodeID] ?? []
  }

  /// 这一集按季号集号对上的文件；有确定的文件时为空。
  /// 按可信程度排（`UncertainEpisodeMatch.credibilityRank`：没有反证的在前，日期对不上的其次，编号冲突的最后），
  /// 同一档保持原顺序。面板说明的代表、集卡片的进度和时长、起播先试的文件都按这个顺序取，几处一致。
  func uncertainEpisodes(tmdbEpisodeID: Int) -> [UncertainFile] {
    orderedCandidates(uncertain[tmdbEpisodeID] ?? [])
  }

  func orderedCandidates(_ files: [UncertainFile]) -> [UncertainFile] {
    let candidates = displayGroup != nil ? files.map { file in
      var match = file.match
      match.permitsNumberPlayback = false
      if match.episodeGroup != displayGroup { match.corroboratedByRecord = false }
      return UncertainFile(item: file.item, match: match)
    } : files
    return candidates.enumerated().sorted { lhs, rhs in
      (lhs.element.match.credibilityRank, lhs.element.match.preferredByHistory ? 0 : 1, lhs.offset)
        < (rhs.element.match.credibilityRank, rhs.element.match.preferredByHistory ? 0 : 1, rhs.offset)
    }.map(\.element)
  }

  /// 起播时逐个试的条目（第一条不能直连就换下一条）：有确定的文件只用确定的，否则用按季号集号对上的。
  /// 上一集、下一集按可信度排序。日期不同的副本排在后面，编号冲突的文件不自动接播。
  func playableEpisodes(tmdbEpisodeID: Int, forQueue: Bool = false) -> [ServerMediaItem] {
    let confirmed = confirmedEpisodes(tmdbEpisodeID: tmdbEpisodeID)
    guard confirmed.isEmpty else { return confirmed }
    return uncertainEpisodes(tmdbEpisodeID: tmdbEpisodeID).filter { !forQueue || !$0.match.requiresManualConfirmation }.map(\.item)
  }

  /// 上一集、下一集使用排序靠前且允许连播的文件。
  func playableEpisode(tmdbEpisodeID: Int) -> ServerMediaItem? {
    playableEpisodes(tmdbEpisodeID: tmdbEpisodeID, forQueue: true).first
  }

  /// 这台服务器上有文件的集（确定的和按季号集号对上的）。
  var episodeIDs: Set<Int> { Set(confirmed.keys).union(uncertain.keys) }

  /// 这一集在这台服务器上的情况。确定的文件 → 能播；按季号集号对上 → 不确定；都没有时按原因分：
  /// - 没读全：有一步读取失败，不能说这台上没有（`failed`，说明是哪一步）。
  /// - 有带编号的文件还没核对过（第一次核对、刚入库）：这一集可能就是其中之一，先不下结论（`checking`，不能试看），核对完自动更新。
  /// - 有带编号的文件没核对成：这一集可能就是其中之一（`unverified`），试看前在面板里说明原因。
  /// - 有认不出是哪一集的文件：这一集可能就是其中之一（`unmatched`），试看前在面板里说明，可以刷新元数据。
  /// - 其他：确认没有（`notOnServer`）。有季号集号、只是集列表里没有那一集、编号在 TMDB 也明确查空的文件不影响别的集。
  func availability(of tmdbEpisodeID: Int) -> EpisodeAvailability {
    if !confirmedEpisodes(tmdbEpisodeID: tmdbEpisodeID).isEmpty { return .playable(server: serverName) }
    // 同一台上有几份时以最可信的为准（`uncertainEpisodes` 的顺序），和起播时先试的一致。
    if let file = uncertainEpisodes(tmdbEpisodeID: tmdbEpisodeID).first {
      return .uncertain(server: serverName, match: file.match)
    }
    if disputedCoverage.contains(tmdbEpisodeID) {
      return .failed("合并文件的首集编号与集列表不一致，无法确认是否包含这一集，请重新核对")
    }
    if uncertainGroupEpisodes.contains(tmdbEpisodeID) {
      return .failed("暂时无法核实剧集组的编号顺序，请重新核对这一集是否已入库")
    }
    if let incompleteReason { return .failed(incompleteReason) }
    if unresolvedFileCount > 0 {
      if checkingFileCount > 0 { return .checking(server: serverName, files: checkingFileCount) }
      return .unverified(server: serverName, reason: unverifiedReason)
    }
    if unidentifiedFileCount > 0 { return .unmatched(server: serverName) }
    return .notOnServer
  }
}

// MARK: - 读取

nonisolated struct EpisodeTransferEvidence: Sendable {
  var records: [EpisodeTransferRecord] = []
  var complete = true
  var unresolvedPaths = Set<String>()
  var priorConflicts = Set<String>()
  var completePrefixRecords: [EpisodeTransferRecord] = []
  var isPreview = false
  var cachedSingles: [EpisodePlacement] = []
}

extension EpisodeTransferEvidence {
  /// 同一路径的互斥历史只能限制找回，不能拿来给文件指定集号。即使本轮没有读到那一页也要独立核对。
  /// 完整路径优先；跨挂载仅接受本服同名、同扩展名且目录后缀唯一的文件。
  nonisolated func conflictingFiles(in files: [ServerMediaItem]) -> Set<String> {
    let paths = priorConflicts.union(TransferRecordQuery.Batch.conflicts(in: records))
    guard !paths.isEmpty else { return [] }
    let local = Set(files.compactMap { $0.path.map(EpisodeFilePath.normalized) })
    let byName = Dictionary(grouping: local.compactMap { EpisodeFilePath(path: $0) }, by: \.basename)
    var conflicts = paths.intersection(local)
    for path in paths.subtracting(local) {
      guard let target = EpisodeFilePath(path: path), let candidates = byName[target.basename] else { continue }
      let ranks = candidates.map { ($0.fullPath, $0.commonSuffixRank(with: target)) }
      guard let best = ranks.max(by: { $0.1 < $1.1 }), best.1 >= 2,
        ranks.count(where: { $0.1 == best.1 }) == 1 else { continue }
      conflicts.insert(best.0)
    }
    return conflicts
  }

  nonisolated init(batch: TransferRecordQuery.Batch, prefixes: Set<String>) {
    self.init(records: batch.records, complete: batch.complete)
    guard !complete else { return }
    priorConflicts = batch.unresolvedPaths ?? []
    unresolvedPaths = priorConflicts
    completePrefixRecords = batch.order.filter { prefixes.contains($0) }.flatMap { name -> [EpisodeTransferRecord] in
      guard let query = batch.queries[name], query.complete else { return [] }
      return query.records
    }
  }
}

/// 建对应表要用的 MoviePilot 数据，按需读取。
struct EpisodeMatchingSources {
  /// 一份 MoviePilot 集列表
  let seasonList: @MainActor (EpisodeListKey) async throws -> [TmdbEpisode]
  /// 一套编号有哪几季：`episodeGroup` 为 nil 是默认顺序（TMDB 季号），否则是那个剧集组（组内季号）。
  /// MoviePilot 读 TMDB 失败时返回空列表。
  let seasons: (_ episodeGroup: String?) async throws -> [Int]
  let permitsNumberPlayback: Bool
  /// 已有精确多集记录不因其余文件补齐编号而失效。主动复核时重新读相关路径。
  var knownCombinedHistory = EpisodeTransferEvidence()
  var checkingPaths: Set<String> = []
  /// 这部剧成功的整理记录（已按 TMDB 编号筛过）。出现上次读时没有的文件时要重读。
  let transferRecords: (_ files: [ServerMediaItem]) async throws -> EpisodeTransferEvidence
  /// 文件以外的依据（见 `EpisodeEvidence`）：`local` 是只用本地数据建的对应表。只给本机已有的，马上返回，不等任何外部请求；
  /// 缺的由提供方在后台补，补完自己通知刷新。
  var evidence: ((_ episodes: [ServerMediaItem], _ local: ServerEpisodeIndex) async -> EpisodeEvidence)?

  init(
    seasonList: @escaping @MainActor (EpisodeListKey) async throws -> [TmdbEpisode],
    seasons: @escaping (_ episodeGroup: String?) async throws -> [Int],
    permitsNumberPlayback: Bool = false,
    transferRecords: @escaping (_ files: [ServerMediaItem]) async throws -> EpisodeTransferEvidence,
    evidence: ((_ episodes: [ServerMediaItem], _ local: ServerEpisodeIndex) async -> EpisodeEvidence)? = nil
  ) {
    self.seasonList = seasonList
    self.seasons = seasons
    self.permitsNumberPlayback = permitsNumberPlayback
    self.transferRecords = transferRecords
    self.evidence = evidence
  }
}

enum EpisodeMatchLoader {
  /// 一台服务器上这部剧的对应表。`episodes` 是从服务器读到的这部剧的全部集，`incompleteReason` 是读服务器时没读全的说明。
  /// 缺单集编号或复核可能的合并集时读整理记录。未确认的文件按季集号查找，用日期核对；再合上文件以外的依据（本机已有的
  /// 媒体库配置和 TMDB 补查结果，不等网络）重新建表。
  /// 集列表读不到时那一季的文件无法对应，记为没读全。集列表是空的有两种可能：MoviePilot 读 TMDB 失败（过一会儿可能就好），
  /// 或那套编号里根本没有这一季（比如 TMDB 没有第 0 季而服务器上有特别篇，或服务器按 TVDB 分季）。这时再读那套编号的季列表：
  /// 季列表里确实没有这一季，这一季的文件按集列表里没有那一集处理，不影响别的集；季列表里有这一季或也读不到，才算没读全。
  /// 集列表最多同时读 `concurrentListReads` 份。`describe` 把错误转成给用户看的说明。
  static func index(
    serverName: String, hasSeries: Bool, episodes: [ServerMediaItem], incompleteReason: String?,
    listedSeriesIDs: [String: String] = [:], sources: EpisodeMatchingSources, describe: (Error) -> String
  ) async throws -> ServerEpisodeIndex {
    var history = sources.knownCombinedHistory
    let filesWithPaths = episodes.filter {
      guard $0.hasFile, let path = $0.path, EpisodeFilePath(path: path) != nil else { return false }
      return $0.tmdbEpisodeID == nil || sources.checkingPaths.contains(path)
    }
    if !filesWithPaths.isEmpty {
      do {
        history = try await sources.transferRecords(filesWithPaths)
      } catch let error where !(error is CancellationError) {
        try Task.checkCancellation()
        history = EpisodeTransferEvidence(complete: false)
        Logger.warning("[Playback] 没能读取 MoviePilot 的整理记录，将尝试其他单集匹配依据: \(describe(error))")
      }
    }
    var lists: [EpisodeListKey: [TmdbEpisode]] = [:]
    var listFailure: String?
    var absentSeasons: [EpisodeListKey] = []
    /// 每套编号的季列表只读一次（键是剧集组，默认顺序为空串）；读不到记为空集合。
    var seasonCatalogs: [String: Set<Int>] = [:]
    let request = await listRequest(episodes: episodes, history: history, listedSeriesIDs: listedSeriesIDs)
    let reads = try await readLists(request.all.sorted(), using: sources.seasonList)
    for key in request.comparisons {
      if case .success(let list)? = reads[key], !list.isEmpty { lists[key] = list }
    }
    // 按季的顺序处理读到的结果：没读全的说明取最前面那一季的，空列表时每套编号的季列表只读一次。
    for key in request.required.sorted() {
      let list: [TmdbEpisode]
      switch reads[key] {
      case .success(let read)?:
        list = read
      case .failure(let error)?:
        listFailure = listFailure ?? "没能从 MoviePilot 读取\(key.title)的集列表，无法对应这一季的文件：\(describe(error))"
        continue
      case nil:
        continue
      }
      guard list.isEmpty else {
        lists[key] = list
        continue
      }
      let numbering = key.episodeGroup ?? ""
      if seasonCatalogs[numbering] == nil {
        do {
          seasonCatalogs[numbering] = Set(try await sources.seasons(key.episodeGroup))
        } catch let error where !(error is CancellationError) {
          Logger.warning("[Playback] 没能从 MoviePilot 读取季列表，分不清\(key.title)是不存在还是没读到: \(describe(error))")
          seasonCatalogs[numbering] = []
        }
      }
      if let seasons = seasonCatalogs[numbering], !seasons.isEmpty, !seasons.contains(key.season) {
        absentSeasons.append(key)
      } else {
        listFailure = listFailure ?? "MoviePilot 返回的\(key.title)集列表是空的，无法对应这一季的文件"
      }
    }
    if !absentSeasons.isEmpty {
      Logger.info(
        "[Playback] “\(serverName)”上有文件所在的季在 MoviePilot 的编号里没有（\(absentSeasons.map(\.title).joined(separator: "、"))），"
          + "这些文件按集列表里没有那一集处理")
    }
    if let listFailure {
      Logger.warning("[Playback] “\(serverName)”上这部剧没有读全: \(listFailure)")
    }
    try Task.checkCancellation()
    var index = await buildIndex(
      serverName: serverName, hasSeries: hasSeries, episodes: episodes,
      incompleteReason: incompleteReason ?? listFailure, lists: lists, history: history,
      listedSeriesIDs: listedSeriesIDs, permitsNumberPlayback: sources.permitsNumberPlayback, evidence: EpisodeEvidence())
    if let provide = sources.evidence, episodes.contains(where: { $0.hasFile && $0.tmdbEpisodeID == nil }) {
      let evidence = await provide(episodes, index)
      try Task.checkCancellation()
      if !evidence.isEmpty {
        index = await buildIndex(
          serverName: serverName, hasSeries: hasSeries, episodes: episodes,
          incompleteReason: incompleteReason ?? listFailure, lists: lists, history: history,
          listedSeriesIDs: listedSeriesIDs, permitsNumberPlayback: sources.permitsNumberPlayback, evidence: evidence)
      }
    }
    if !index.unplacedFiles.isEmpty {
      let verified = (Array(lists.keys) + absentSeasons).filter { $0.episodeGroup == nil }.map(\.season)
      index.keepUnplaced(in: Set(verified))
    }
    if let summary = index.summary.logText {
      Logger.info("[Playback] “\(serverName)”上这部剧（整理记录 \(history.records.count) 条）：\(summary)")
    }
    return index
  }

  /// 同时读几份集列表。服务器上季很多时不一份读完再读下一份（几十次往返排队），也不一下子全部发出去。
  static let concurrentListReads = 4

  /// 读这些集列表，最多同时读 `concurrentListReads` 份。读失败的记下错误（取消照常抛出），不影响别的。
  /// 被取消时不再派发还没开始的。
  static func readLists(
    _ keys: [EpisodeListKey], using seasonList: @escaping @MainActor (EpisodeListKey) async throws -> [TmdbEpisode]
  ) async throws -> [EpisodeListKey: Result<[TmdbEpisode], any Error>] {
    typealias Read = (key: EpisodeListKey, result: Result<[TmdbEpisode], any Error>)
    let read: @Sendable @MainActor (EpisodeListKey) async throws -> Read = { key in
      do {
        return (key, .success(try await seasonList(key)))
      } catch let error where !(error is CancellationError) {
        return (key, .failure(error))
      }
    }
    return try await withThrowingTaskGroup(of: Read.self) { group in
      var waiting = keys[...]
      for _ in 0..<concurrentListReads {
        guard let key = waiting.popFirst() else { break }
        group.addTask { try await read(key) }
      }
      var reads: [EpisodeListKey: Result<[TmdbEpisode], any Error>] = [:]
      while let finished = try await group.next() {
        reads[finished.key] = finished.result
        // 被取消（离开了页面）：不再派发下一份，已发出的照常收尾。
        try Task.checkCancellation()
        if let key = waiting.popFirst() { group.addTask { try await read(key) } }
      }
      return reads
    }
  }

  @concurrent
  private static func listRequest(
    episodes: [ServerMediaItem], history: EpisodeTransferEvidence, listedSeriesIDs: [String: String]
  ) async -> ServerEpisodeIndex.ListRequest {
    ServerEpisodeIndex.listRequest(for: episodes, history: history, listedSeriesIDs: listedSeriesIDs)
  }

  @concurrent
  private static func buildIndex(
    serverName: String, hasSeries: Bool, episodes: [ServerMediaItem], incompleteReason: String?,
    lists: [EpisodeListKey: [TmdbEpisode]], history: EpisodeTransferEvidence, listedSeriesIDs: [String: String],
    permitsNumberPlayback: Bool, evidence: EpisodeEvidence
  ) async -> ServerEpisodeIndex {
    ServerEpisodeIndex(
      serverName: serverName, hasSeries: hasSeries, episodes: episodes, incompleteReason: incompleteReason,
      lists: lists, history: history, evidence: evidence, permitsNumberPlayback: permitsNumberPlayback, listedSeriesIDs: listedSeriesIDs)
  }
}

/// MoviePilot 记录里的文件（`dest_fileitem` 等），只取路径。路径读不出时为 nil，不影响记录的其他字段。
nonisolated struct MoviePilotFileItem: Decodable, Sendable {
  let path: String?

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    path = try? container.decodeIfPresent(String.self, forKey: .path)
  }

  private enum CodingKeys: String, CodingKey { case path }
}
