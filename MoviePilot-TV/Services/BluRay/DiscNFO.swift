import Foundation

nonisolated struct DiscNFOQuery: Sendable {
  let ids: [String: String]
  let titles: Set<String>
  let year: String?
  let delegated: Bool
  var additionalIDs: [String: String] = [:]

  func matches(_ movie: LocalNFO) -> Bool { evidence(movie) == true }

  /// 编号缺失、只有标题等稀疏字段不作反证，也不为代读提供身份证明。
  func evidence(_ movie: LocalNFO) -> Bool? {
    if let year, let recorded = movie.year, recorded != year { return false }
    for (source, expected) in additionalIDs {
      if let actual = movie.ids[source], expected.caseInsensitiveCompare(actual) != .orderedSame { return false }
    }
    var same = false
    for (source, id) in ids {
      guard let actual = movie.ids[source] else { continue }
      guard id.caseInsensitiveCompare(actual) == .orderedSame else { return false }
      same = true
    }
    if !ids.isEmpty { return same ? true : nil }
    if !delegated, year?.count == 4, year == movie.year, !titles.isDisjoint(with: movie.names) { return true }
    return nil
  }

  var season: Int?

  /// nil 表示目录明示了冲突编号或年份。没有编号时只推荐给有本人读取权的用户确认。
  func directoryID(_ name: String) -> Bool? {
    let label = name.lowercased()
    var matches = false
    for marker in label.matches(of: /(?:^|[^a-z0-9])(tmdb|themoviedb|tvdb|douban|imdb)[\s=_\-:]+(tt)?([0-9]+)(?![a-z0-9])/) {
      let source = ExternalMediaID.normalizedSource(String(marker.1))
      guard let id = ids[source] ?? additionalIDs[source] else { continue }
      let value = (source == "imdb" ? "tt" : "") + marker.3
      guard id == value else { return nil }
      matches = matches || ids[source] != nil
    }
    if let year, let marker = label.firstMatch(of: /[\[(]((?:19|20)[0-9]{2})[)\]]/), year != marker.1 { return nil }
    return matches
  }

  /// 标题只用于缩小查找范围。
  @concurrent func ranked(_ folders: [DiscPath]) async throws -> (movies: [DiscPath], categories: [DiscPath]) {
    func normalized(_ name: String) -> String {
      String(name.lowercased().filter { $0.isLetter || $0.isNumber })
    }
    let names = titles.map(normalized).filter { !$0.isEmpty }
    var tagged = [DiscPath](), named = [DiscPath](), other = [DiscPath]()
    for folder in folders.sorted(by: { $0.value < $1.value }) {
      try Task.checkCancellation()
      let name = folder.name
      let key = normalized(name)
      let tag = name.lowercased().firstMatch(of: /(?:tmdb|themoviedb)[\s=_\-:]*([0-9]+)/)
      guard let identified = directoryID(name) else { continue }
      if identified {
        tagged.append(folder)
      } else if let tag, let tmdb = ids["tmdb"] {
        if tag.output.1 == tmdb { tagged.append(folder) }
      } else if let imdb = ids["imdb"], name.lowercased().contains(imdb.lowercased()) {
        tagged.append(folder)
      } else if names.contains(where: { title in
        guard title.count <= 3 else { return key.contains(title) }
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return key == title || words.contains(where: { $0 == title })
      }) {
        named.append(folder)
      } else if tag == nil, name.count <= 32, !name.contains(where: \.isNumber), !name.hasPrefix(".") {
        other.append(folder)
      }
    }
    return (tagged + named, other)
  }
}

/// 书签只记录相对位置，文件名来自重新枚举的清单。
nonisolated enum DiscNFOAnchor: String, Sendable, Codable {
  case root, parent, bdmv, nestedRoot, nestedBDMV, entered, history, mount, identifiedMount, tagged, named
}

@MainActor
final class DiscNFOFinder {
  nonisolated deinit {}
  struct Match {
    let root: DiscPath
    let anchor: DiscNFOAnchor
  }
  private let query: DiscNFOQuery
  private let children: (DiscPath) async throws -> [String: DiscFileItem]
  private let read: (DiscFileItem) async throws -> Data
  private var remaining = 48
  private var bytes = 2 * 1024 * 1024
  private var listings: [DiscPath: [String: DiscFileItem]] = [:]
  private(set) var partial = false
  private var denied = false

  init(query: DiscNFOQuery, children: @escaping (DiscPath) async throws -> [String: DiscFileItem],
    read: @escaping (DiscFileItem) async throws -> Data) {
    self.query = query
    self.children = children
    self.read = read
  }

  private func list(_ path: DiscPath) async throws -> [String: DiscFileItem] {
    try Task.checkCancellation()
    if let known = listings[path] { return known }
    guard remaining > 0 else { partial = true; return [:] }
    remaining -= 1
    do {
      let result = try await children(path)
      listings[path] = result
      return result
    } catch {
      try Task.checkCancellation()
      switch DiscError.sanitized(error) {
      case .http(403):
        denied = true
        partial = true
        return [:]
      case .malformed, .http(404):
        partial = true
        return [:]
      default: throw error
      }
    }
  }

  private func folders(_ path: DiscPath) async throws -> [DiscPath] {
    let entries = try await list(path)
    return entries.values.compactMap { $0.type == "dir" ? DiscPath($0.path) : nil }
  }

  /// 没有可核对的旁车时保留独立证据。多个标准文件中任一个矛盾都不能继续认领。
  private func verify(in folder: DiscPath) async throws -> Bool? {
    let entries = try await list(folder)
    guard listings[folder] != nil else { return false }
    let names: Set<String> = query.season == nil
      ? ["movie.nfo", "index.nfo", folder.name.lowercased() + ".nfo"] : ["tvshow.nfo"]
    let files = entries.filter { names.contains($0.key) }.values
    guard !files.isEmpty else { return nil }
    var confirmed: Bool?
    for file in files {
      try Task.checkCancellation()
      guard file.isReadable, let size = file.size, size <= LocalNFO.limit, size <= bytes, remaining > 0 else {
        partial = true
        if query.delegated { return false }
        continue
      }
      bytes -= Int(size)
      remaining -= 1
      let data: Data
      do { data = try await read(file) }
      catch {
        try Task.checkCancellation()
        switch DiscError.sanitized(error) {
        case .http(403):
          denied = true
          partial = true
          return false
        case .malformed, .changed, .http(404), .fileMismatch(404), .http(500...599), .interrupted:
          if error is CancellationError { throw CancellationError() }
          partial = true
          if query.delegated { return false }
          continue
        default: throw error
        }
      }
      guard data.count == size, let nfo = await LocalNFO.decode(data, kind: query.season == nil ? .movie : .series)
      else {
        partial = true
        if query.delegated { return false }
        continue
      }
      if let evidence = query.evidence(nfo) {
        guard evidence else { return false }
        confirmed = true
      } else if query.delegated { return false }
    }
    return confirmed
  }

  private func match(_ root: DiscPath, parent: DiscPath? = nil, inherited: Bool? = nil) async throws -> Match? {
    guard let tag = query.directoryID((parent ?? root).name), query.directoryID(root.name) != nil else { return nil }
    let entries = try await list(root)
    guard let bdmv = entries["bdmv"], bdmv.type == "dir", let path = DiscPath(bdmv.path) else { return nil }
    let local = try await verify(in: root)
    guard local != false else { return nil }
    let index = try await verify(in: path)
    guard index != false, listings[path] != nil else { return nil }
    if parent != nil && inherited == true { return Match(root: root, anchor: .parent) }
    if local == true { return Match(root: root, anchor: parent == nil ? .root : .nestedRoot) }
    if index == true { return Match(root: root, anchor: parent == nil ? .bdmv : .nestedBDMV) }
    guard !query.delegated else { return nil }
    return Match(root: root, anchor: tag ? .tagged : .named)
  }

  enum Evidence { case identified, unmarked, rejected }

  /// 同名挂载只产生待检查的目录。没有旁车与旁车明确冲突必须区分，双盘还要检查父电影目录。
  func inspect(_ root: DiscPath, libraries: [DiscPath]) async throws -> Evidence {
    guard libraries.contains(where: { root.inside($0) }) else { return .rejected }
    let local = try await verify(in: root)
    if denied { throw DiscError.http(403) }
    guard local != false, let folder = listings[root]?["bdmv"], folder.type == "dir",
      let directory = DiscPath(folder.path) else { return .rejected }
    let index = try await verify(in: directory)
    if denied { throw DiscError.http(403) }
    guard index != false else { return .rejected }
    var parentMatch: Bool?
    if DiscEdition(root.name).number != nil, let parent = DiscPath((root.value as NSString).deletingLastPathComponent),
      libraries.contains(where: { parent.inside($0) }) {
      guard query.directoryID(parent.name) != nil else { return .rejected }
      parentMatch = try await verify(in: parent)
      if denied { throw DiscError.http(403) }
      guard parentMatch != false else { return .rejected }
    }
    return local == true || index == true || parentMatch == true ? .identified : .unmarked
  }

  func confirm(_ root: DiscPath, anchor: DiscNFOAnchor, libraries: [DiscPath]) async throws -> Bool {
    guard libraries.contains(where: { root.inside($0) }) else { return false }
    // 查找时允许跳过其他无权访问的库，确认已选目录时保留这一次的拒绝原因。
    denied = false
    let valid = try await recheck(root, anchor: anchor, libraries: libraries)
    if denied { throw DiscError.http(403) }
    return valid
  }

  private func recheck(_ root: DiscPath, anchor: DiscNFOAnchor, libraries: [DiscPath]) async throws -> Bool {
    if anchor == .tagged || anchor == .named {
      guard !query.delegated else { return false }
      return try await search(libraries: libraries, explicit: true).contains { $0.root == root && $0.anchor == anchor }
    }
    if anchor == .entered || anchor == .mount || anchor == .identifiedMount {
      guard anchor != .entered || !query.delegated else { return false }
      let result = try await inspect(root, libraries: libraries)
      return result == .identified || (anchor != .identifiedMount && result == .unmarked)
    }
    if anchor == .parent || anchor == .nestedRoot || anchor == .nestedBDMV {
      guard let parent = DiscPath((root.value as NSString).deletingLastPathComponent),
        libraries.contains(where: { parent.inside($0) }), DiscEdition(root.name).number != nil else { return false }
      let inherited = try await verify(in: parent)
      guard inherited != false else { return false }
      return try await match(root, parent: parent, inherited: inherited)?.anchor == anchor
    }
    return try await match(root)?.anchor == anchor
  }

  /// 只有当前账号自己能读取的剧集目录才可尝试挂载推导。目录和整剧旁车的明示冲突均优先排除。
  func permitsEpisode(_ root: DiscPath, season: Int, libraries: [DiscPath]) async throws -> Bool {
    guard !query.delegated, query.season == season, libraries.contains(where: { root.inside($0) }) else { return false }
    var folder = root
    for _ in 0..<3 {
      guard query.directoryID(folder.name) != nil else { return false }
      let marked = DiscEpisodeRange.seasonNumber(folder.name)
      if let marked, marked != season { return false }
      if try await verify(in: folder) == false { return false }
      if folder != root, marked == nil, DiscEdition(folder.name).number == nil { break }
      guard let parent = DiscPath((folder.value as NSString).deletingLastPathComponent),
        libraries.contains(where: { parent.inside($0) }) else { break }
      folder = parent
    }
    return true
  }

  /// 已经定位到作品的目录才检查结构。目录编号和 NFO 都是可选身份线索。
  func inventory(work: DiscWork, libraries: [DiscPath], history: [DiscInventory.Entry],
    hints: [DiscPath]) async throws -> DiscInventory {
    var results = [DiscInventory.Entry]()
    var seen = Set<DiscPath>()
    let groups = Dictionary(grouping: history, by: \.root)
    func inspectDisc(_ root: DiscPath, range: DiscEpisodeRange?, verified: Bool) async throws {
      guard remaining > 0, results.count < 16 else { partial = true; return }
      guard !seen.contains(root), libraries.contains(where: { root.inside($0) }) else { return }
      let top = try await list(root)
      guard let folder = top["bdmv"], folder.type == "dir", let path = DiscPath(folder.path),
        try await MoviePilotDiscDirectoryLoader.validLayout(list(path)) else { return }
      var confirmed = verified
      guard query.directoryID(root.name) != nil else { return }
      if work.season == nil {
        do {
          denied = false
          let evidence = try await inspect(root, libraries: libraries)
          guard evidence != .rejected else { return }
          confirmed = confirmed || evidence == .identified
        } catch DiscError.http(403) {
          partial = true
          return
        }
      }
      seen.insert(root)
      results.append(.init(root: root, range: range, verified: confirmed))
    }
    for entry in history {
      if let season = work.season, try await !permitsEpisode(entry.root, season: season, libraries: libraries) { continue }
      let ranges = Set(groups[entry.root]?.compactMap(\.range) ?? [])
      try await inspectDisc(entry.root, range: ranges.count == 1 ? ranges.first : nil, verified: entry.verified)
    }
    // 剧集组的编号不一定与盘面一致，只有整理记录明确给出同组对应关系才能使用。
    if work.season == nil {
      let matches = try await search(libraries: libraries, explicit: true, hints: hints, hasOtherMatches: !results.isEmpty)
      for hit in matches where !seen.contains(hit.root) {
        guard let folder = listings[hit.root]?["bdmv"], let directory = DiscPath(folder.path),
          let layout = listings[directory], MoviePilotDiscDirectoryLoader.validLayout(layout) else { continue }
        results.append(.init(root: hit.root, range: nil, verified: hit.anchor != .named))
      }
    } else if work.group == nil {
      let works = try await candidateFolders(libraries: libraries, deep: true, hints: hints)
      for folder in works {
        try Task.checkCancellation()
        guard remaining > 0, results.count < 16 else { partial = true; break }
        guard let tagged = query.directoryID(folder.name) else { continue }
        let sidecar = try await verify(in: folder)
        guard sidecar != false else { continue }
        let verified = tagged || sidecar == true
        guard let season = work.season else { continue }
        var parents = try await folders(folder).filter { DiscEpisodeRange.seasonNumber($0.name) == season }
        if DiscEpisodeRange.seasonNumber(folder.name) == season { parents.append(folder) }
        for parent in parents.sorted(by: { $0.value < $1.value }) {
          let range = DiscEpisodeRange.parse(parent.name, season: season)
          try await inspectDisc(parent, range: range, verified: verified)
          let children = try await folders(parent)
          for disc in children.sorted(by: { $0.value < $1.value }) {
            let label = DiscEdition(disc.name)
            let episodes = DiscEpisodeRange.parse(disc.name, season: season)
            guard label.number != nil || episodes != nil, !label.conflict else { continue }
            if let marked = DiscEpisodeRange.seasonNumber(disc.name), marked != season { continue }
            try await inspectDisc(disc, range: episodes, verified: verified)
          }
        }
      }
    }
    return DiscInventory(work: work, entries: results, partial: partial)
  }

  private func candidateFolders(libraries: [DiscPath], deep: Bool, hints: [DiscPath]) async throws -> [DiscPath] {
    guard !query.titles.isEmpty || !query.ids.isEmpty else { return [] }
    var movies = [DiscPath](), categories = [DiscPath]()
    let preferred = Set(hints.map(\.name))
    let roots = Set(libraries).sorted {
      (!preferred.contains($0.name) ? 1 : 0, $0.value) < (!preferred.contains($1.name) ? 1 : 0, $1.value)
    }
    if roots.count > 8 { partial = true }
    for root in roots.prefix(8) {
      let ranked = try await query.ranked(folders(root))
      movies += ranked.movies
      if deep { categories += ranked.categories }
    }
    if categories.count > 8 { partial = true }
    for category in categories.prefix(8) {
      movies += try await query.ranked(folders(category)).movies
    }
    return movies
  }

  func search(libraries: [DiscPath], explicit: Bool, hints: [DiscPath] = [], hasOtherMatches: Bool = false) async throws -> [Match] {
    let movies = try await candidateFolders(libraries: libraries, deep: explicit, hints: hints)
    var results = [Match]()
    var seen = Set<DiscPath>()
    for movie in movies where seen.insert(movie).inserted {
      try Task.checkCancellation()
      guard remaining > 0, results.count < 16 else { partial = true; break }
      let layout = try await list(movie)
      if layout["bdmv"] != nil {
        if let hit = try await match(movie) { results.append(hit) }
      } else {
        let discs = try await folders(movie).filter { DiscEdition($0.name).number != nil }.sorted { $0.value < $1.value }
        guard !discs.isEmpty else { continue }
        let parent = try await verify(in: movie)
        guard parent != false else { continue }
        for disc in discs {
          guard remaining > 0, results.count < 16 else { partial = true; break }
          if let hit = try await match(disc, parent: movie, inherited: parent) { results.append(hit) }
        }
      }
    }
    if results.isEmpty && denied && !hasOtherMatches { throw DiscError.http(403) }
    return results
  }
}
