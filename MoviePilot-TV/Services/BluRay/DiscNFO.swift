import Foundation

nonisolated struct DiscNFOQuery: Sendable {
  let ids: [String: String]
  let titles: Set<String>
  let year: String?
  var additionalIDs: [String: String] = [:]

  func matches(_ movie: LocalNFO) -> Bool { evidence(movie) == true }

  /// 编号缺失、只有标题等稀疏字段不作反证。
  func evidence(_ movie: LocalNFO, in folder: DiscPath? = nil) -> Bool? {
    let compareYear = folder.map { usesWorkYear($0.name) } ?? true
    if compareYear, let year, let recorded = movie.year, recorded != year { return false }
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
    if compareYear, year?.count == 4, year == movie.year, !titles.isDisjoint(with: movie.names) { return true }
    return nil
  }

  var season: Int?

  /// 首播年份属于整剧。季目录、分集范围和盘号旁的年份可以是当季播出或发行年份。
  private func usesWorkYear(_ name: String) -> Bool {
    season == nil || (DiscEpisodeRange.seasonNumber(name) == nil && DiscEdition(name).number == nil)
  }

  /// nil 表示明示冲突。紧连的 tmdb42 只用于查找排序，不作为作品证明。
  func directoryID(_ name: String) -> Bool? { directoryMatch(name)?.identified }

  private func directoryMatch(_ name: String) -> (identified: Bool, preferred: Bool)? {
    let label = name.lowercased()
    var identified = false
    var preferred = false
    for marker in label.matches(of: /(?:^|[^a-z0-9])(tmdb|themoviedb|tvdb|douban|imdb|bangumi|anilist)(?:id)?([\s=_\-:]*)(tt)?([0-9]+)(?![a-z0-9])/) {
      let source = ExternalMediaID.normalizedSource(String(marker.1))
      guard let expected = ids[source] ?? additionalIDs[source],
        marker.3 == nil || source == "imdb", marker.4.contains(where: { $0 != "0" }),
        let value = ExternalMediaID.valid((source == "imdb" ? "tt" : "") + marker.4, source: source) else { continue }
      if marker.2.isEmpty {
        if source == "tmdb", ids[source] == value { preferred = true }
        continue
      }
      guard expected == value else { return nil }
      if ids[source] != nil { identified = true }
    }
    if let year, let marker = label.firstMatch(of: /[\[(]((?:19|20)[0-9]{2})[)\]]/),
      year != marker.1, usesWorkYear(name) { return nil }
    return (identified, preferred)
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
      guard let tag = directoryMatch(name) else { continue }
      if tag.identified || tag.preferred {
        tagged.append(folder)
      } else if let imdb = ids["imdb"], name.lowercased().contains(imdb.lowercased()) {
        tagged.append(folder)
      } else if names.contains(where: { title in
        guard title.count <= 3 else { return key.contains(title) }
        if title.count >= 2, title.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }), key.hasPrefix(title) {
          let suffix = String(key.dropFirst(title.count))
          if ["4k", "8k", "uhd", "1080p", "2160p", "蓝光", "原盘", "第", "season"].contains(where: suffix.hasPrefix) {
            return true
          }
        }
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return key == title || words.contains(where: { $0 == title })
      }) {
        named.append(folder)
      } else if name.count <= 32, !name.hasPrefix("."),
        !name.contains(where: \.isNumber) || ["4k", "8k", "1080p", "2160p", "3d"].contains(key) {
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

extension DiscPath {
  /// 父目录必须还能位于某个库根之下，不能把库根本身当作电影目录。
  var possibleMovieParent: DiscPath? {
    guard DiscEdition(name).number != nil, value.split(separator: "/").count >= 3 else { return nil }
    return DiscPath((value as NSString).deletingLastPathComponent)
  }

  /// 仅沿盘根、季和整剧向上核对，不能枚举库根或同级作品。
  func episodeFolders(in libraries: [DiscPath]) -> [DiscPath] {
    guard libraries.contains(where: { inside($0) }) else { return [] }
    var result = [self]
    var folder = self
    while result.count < 3 {
      guard let parent = DiscPath((folder.value as NSString).deletingLastPathComponent),
        libraries.contains(where: { parent.inside($0) }) else { break }
      result.append(parent)
      if DiscEpisodeRange.seasonNumber(parent.name) == nil, DiscEdition(parent.name).number == nil { break }
      folder = parent
    }
    return result
  }

  func movieParent(in libraries: [DiscPath]) -> DiscPath? {
    guard let parent = possibleMovieParent, libraries.contains(where: { parent.inside($0) }) else { return nil }
    return parent
  }
}

@MainActor
final class DiscNFOFinder {
  enum Evidence { case identified, unmarked, rejected }
  nonisolated deinit {}
  struct Match {
    let root: DiscPath
    let anchor: DiscNFOAnchor
  }
  private let query: DiscNFOQuery
  private let layout: [DiscLibrary]
  private let children: (DiscPath) async throws -> [String: DiscFileItem]
  private let read: (DiscFileItem) async throws -> Data
  private var remaining = 48
  private var bytes = 2 * 1024 * 1024
  private var listings: [DiscPath: [String: DiscFileItem]] = [:]
  // 同一次查找中的多张盘共用父目录，重新确认选盘时另建 finder。
  private var evidence = [DiscPath: Evidence]()
  private(set) var partial = false
  private var denied = false

  init(query: DiscNFOQuery, layout: [DiscLibrary] = [], children: @escaping (DiscPath) async throws -> [String: DiscFileItem],
    read: @escaping (DiscFileItem) async throws -> Data) {
    self.query = query
    self.layout = layout
    self.children = children
    self.read = read
  }

  private func list(_ path: DiscPath, historyRoot: Bool = false) async throws -> [String: DiscFileItem] {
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
      case .http(404):
        if !historyRoot { partial = true }
        return [:]
      case .malformed:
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
  private func verify(in folder: DiscPath, auxiliary: Bool = false) async throws -> Evidence {
    guard query.directoryID(folder.name) != nil else { return .rejected }
    if let known = evidence[folder] { return known }
    let entries: [String: DiscFileItem]
    do { entries = try await list(folder) }
    catch {
      try Task.checkCancellation()
      switch DiscError.sanitized(error) {
      case .http(500...599), .interrupted:
        guard auxiliary, !(error is CancellationError) else { throw error }
        partial = true
        return .unmarked
      default: throw error
      }
    }
    guard listings[folder] != nil else { return auxiliary && !denied ? .unmarked : .rejected }
    let result = try await sidecars(in: folder, entries: entries)
    evidence[folder] = result
    return result
  }

  private func sidecars(in folder: DiscPath, entries: [String: DiscFileItem]) async throws -> Evidence {
    let names: Set<String> = query.season == nil
      ? ["movie.nfo", "index.nfo", folder.name.lowercased() + ".nfo"] : ["tvshow.nfo"]
    let files = entries.filter { names.contains($0.key) }.values
    var confirmed = Evidence.unmarked
    for file in files {
      try Task.checkCancellation()
      guard file.isReadable, let size = file.size, size <= LocalNFO.limit, size <= bytes, remaining > 0 else {
        partial = true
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
          return .rejected
        case .changed, .fileMismatch(404):
          partial = true
          continue
        case .malformed, .http(404), .http(429), .downloadRejected, .range, .http(500...599), .interrupted:
          if error is CancellationError { throw CancellationError() }
          partial = true
          continue
        default: throw error
        }
      }
      let decoded = data.count == size
        ? await LocalNFO.inspect(data, kind: query.season == nil ? .movie : .series) : .malformed
      switch decoded {
      case .conflictingIDs:
        return .rejected
      case .malformed:
        partial = true
      case .parsed(let nfo):
        guard let matched = query.evidence(nfo, in: folder) else { continue }
        guard matched else { return .rejected }
        confirmed = .identified
      }
    }
    return confirmed
  }

  /// 目录标记不能覆盖任一层的反证。
  private func movieAnchor(_ root: DiscPath, parent: DiscPath?, auxiliary: Bool = false) async throws -> DiscNFOAnchor? {
    denied = false
    let local = try await verify(in: root, auxiliary: auxiliary)
    guard local != .rejected, let bdmv = listings[root]?["bdmv"], bdmv.type == "dir",
      let path = DiscPath(bdmv.path) else { return nil }
    let index = try await verify(in: path, auxiliary: auxiliary)
    guard index != .rejected else { return nil }
    let inherited: Evidence
    if let parent {
      inherited = try await verify(in: parent, auxiliary: auxiliary)
      guard inherited != .rejected else { return nil }
    } else { inherited = .unmarked }
    if inherited == .identified { return .parent }
    if local == .identified { return parent == nil ? .root : .nestedRoot }
    if index == .identified { return parent == nil ? .bdmv : .nestedBDMV }
    return query.directoryID((parent ?? root).name) == true ? .tagged : .named
  }

  private func match(_ root: DiscPath, parent: DiscPath? = nil) async throws -> Match? {
    guard let anchor = try await movieAnchor(root, parent: parent) else { return nil }
    return Match(root: root, anchor: anchor)
  }

  /// 对已通过文件权限校验的路径复用盘面清单。向上查找只限媒体库内的电影目录。
  func inspect(_ root: DiscPath, libraries: [DiscPath], loaded: MoviePilotDiscDirectoryLoader? = nil) async throws -> Evidence {
    if let loaded, loaded.root == root {
      listings[root] = loaded.top
      listings[loaded.directory] = loaded.layout
    } else if !libraries.contains(where: { root.inside($0) }) { return .rejected }
    let parent = root.movieParent(in: libraries)
    let anchor = try await movieAnchor(root, parent: parent, auxiliary: loaded != nil)
    if denied { throw DiscError.http(403) }
    switch anchor {
    case nil: return .rejected
    case .tagged, .named: return .unmarked
    default: return .identified
    }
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
      let parent = root.movieParent(in: libraries)
      guard query.directoryID((parent ?? root).name) != nil else { return false }
      return try await match(root, parent: parent)?.anchor == anchor
    }
    if anchor == .entered || anchor == .mount || anchor == .identifiedMount {
      let result = try await inspect(root, libraries: libraries)
      return result == .identified || (anchor != .identifiedMount && result == .unmarked)
    }
    return try await match(root, parent: root.movieParent(in: libraries))?.anchor == anchor
  }

  func permitsEpisode(_ root: DiscPath, season: Int, libraries: [DiscPath]) async throws -> Bool {
    return try await checkEpisode(root.episodeFolders(in: libraries), season: season)
  }

  func checkEpisode(_ folders: [DiscPath], season: Int, top: [String: DiscFileItem]? = nil,
    auxiliary: Bool = false) async throws -> Bool {
    guard let root = folders.first, query.season == season else { return false }
    if let top { listings[root] = top }
    for folder in folders {
      if let marked = DiscEpisodeRange.seasonNumber(folder.name), marked != season { return false }
      if try await verify(in: folder, auxiliary: auxiliary) == .rejected { return false }
    }
    return true
  }

  /// 已经定位到作品的目录才检查结构。目录编号和 NFO 都是可选身份线索。
  func inventory(work: DiscWork, libraries: [DiscPath], history: [DiscInventory.Entry],
    hints: [DiscPath], search allowsSearch: Bool = true, serverNumbered: Bool = false,
    mapped: [DiscPath] = []) async throws -> DiscInventory {
    var results = [DiscInventory.Entry]()
    var seen = Set<DiscPath>()
    let groups = Dictionary(grouping: history, by: \.root)
    func inspectDisc(_ root: DiscPath, range: DiscEpisodeRange?, verified: Bool) async throws {
      guard remaining > 0, results.count < 16 else { partial = true; return }
      guard !seen.contains(root), libraries.contains(where: { root.inside($0) }) else { return }
      let top = try await list(root, historyRoot: groups[root] != nil)
      guard let folder = top["bdmv"], folder.type == "dir", let path = DiscPath(folder.path),
        try await MoviePilotDiscDirectoryLoader.validLayout(list(path)) else { return }
      var confirmed = verified
      if let season = work.season {
        guard try await permitsEpisode(root, season: season, libraries: libraries) else { return }
      } else {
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
    // 只采纳媒体库内、目录完整且没有作品冲突的映射。单个挂载离线不影响其他来源。
    for root in mapped {
      do { try await inspectDisc(root, range: nil, verified: true) }
      catch {
        try Task.checkCancellation()
        switch DiscError.sanitized(error) {
        case .http(500...599), .interrupted: partial = true
        default: throw error
        }
      }
    }
    for entry in history {
      let ranges = Set(groups[entry.root]?.compactMap(\.range) ?? [])
      try await inspectDisc(entry.root, range: ranges.count == 1 ? ranges.first : nil, verified: entry.verified)
    }
    if !allowsSearch { return DiscInventory(work: work, entries: results, partial: partial) }
    // 有已核实的服务器文件时，按其原生季号找目录。仅凭详情页的剧集组仍须有同组整理记录。
    if work.season == nil {
      let matches = try await search(libraries: libraries, explicit: true, hints: hints, hasOtherMatches: !results.isEmpty)
      for hit in matches where !seen.contains(hit.root) {
        guard let folder = listings[hit.root]?["bdmv"], let directory = DiscPath(folder.path),
          let layout = listings[directory], MoviePilotDiscDirectoryLoader.validLayout(layout) else { continue }
        results.append(.init(root: hit.root, range: nil, verified: hit.anchor != .named))
      }
    } else if work.group == nil || serverNumbered {
      let works = try await candidateFolders(libraries: libraries, deep: true, hints: hints)
      for folder in works {
        try Task.checkCancellation()
        guard remaining > 0, results.count < 16 else { partial = true; break }
        guard let tagged = query.directoryID(folder.name) else { continue }
        let sidecar = try await verify(in: folder)
        guard sidecar != .rejected else { continue }
        let verified = tagged || sidecar == .identified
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
    let type = query.season == nil ? "电影" : "电视剧"
    let rules = Dictionary(grouping: layout, by: \.root)
    func applicable(_ root: DiscPath) -> [DiscLibrary] {
      (rules[root] ?? []).filter { rule in
        guard let declared = rule.media_type?.nilIfBlank, ["电影", "电视剧"].contains(declared) else { return true }
        return declared == type
      }
    }
    let roots = Set(libraries).filter { rules[$0] == nil || !applicable($0).isEmpty }.sorted {
      (!preferred.contains($0.name) ? 1 : 0, $0.value) < (!preferred.contains($1.name) ? 1 : 0, $1.value)
    }
    if roots.count > 8 { partial = true }
    for root in roots.prefix(8) {
      let children = try await folders(root)
      let ranked = try await query.ranked(children)
      movies += ranked.movies
      guard deep else { continue }
      let relevant = applicable(root)
      if relevant.contains(where: { $0.library_type_folder == true }),
        let typed = children.first(where: { $0.name == type }) {
        let subjects = try await folders(typed)
        movies += try await query.ranked(subjects).movies
        if relevant.contains(where: { $0.library_type_folder == true && $0.library_category_folder == true }) {
          categories += subjects
        }
        if relevant.allSatisfy({ $0.library_type_folder == true }) { continue }
      }
      if relevant.contains(where: { $0.library_category_folder == true && $0.library_type_folder != true }) {
        categories += children
      } else {
        categories += ranked.categories.filter { !["电影", "电视剧"].contains($0.name) || $0.name == type }
      }
    }
    // 保留全程目录预算，按库配置进入类型层，不把数字分类（如 4K）当作电影目录排除。
    for category in Set(categories).sorted(by: { $0.value < $1.value }) {
      guard remaining > 2 else { partial = true; break }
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
        if let hit = try await match(movie, parent: movie.movieParent(in: libraries)) { results.append(hit) }
      } else {
        let discs = try await folders(movie).filter { DiscEdition($0.name).number != nil }.sorted { $0.value < $1.value }
        guard !discs.isEmpty else { continue }
        guard try await verify(in: movie) != .rejected else { continue }
        for disc in discs {
          guard remaining > 0, results.count < 16 else { partial = true; break }
          if let hit = try await match(disc, parent: movie) { results.append(hit) }
        }
      }
    }
    if results.isEmpty && denied && !hasOtherMatches { throw DiscError.http(403) }
    return results
  }
}
