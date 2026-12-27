import Foundation

nonisolated struct DiscNFOQuery: Sendable {
  let ids: [String: String]
  let titles: Set<String>
  let year: String?
  let delegated: Bool
  var additionalIDs: [String: String] = [:]

  func matches(_ movie: LocalNFO) -> Bool {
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
    if !ids.isEmpty { return same }
    return !delegated && year?.count == 4 && year == movie.year && !titles.isDisjoint(with: movie.names)
  }

  /// 先看文件夹名筛小访问范围，最终归属必须从同一电影目录内的 NFO 核实。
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
      if let tag, let tmdb = ids["tmdb"] {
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
  case root, parent, bdmv, nestedRoot, nestedBDMV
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

  /// nil 表示没有标准旁车文件。多个标准文件中任一个矛盾都不能继续认领。
  private func verify(in folder: DiscPath) async throws -> Bool? {
    let entries = try await list(folder)
    guard listings[folder] != nil else { return false }
    let names: Set<String> = ["movie.nfo", "index.nfo", folder.name.lowercased() + ".nfo"]
    let files = entries.filter { names.contains($0.key) }.values
    guard !files.isEmpty else { return nil }
    for file in files {
      try Task.checkCancellation()
      guard file.isReadable, let size = file.size, size <= LocalNFO.limit, size <= bytes, remaining > 0 else {
        partial = true
        return false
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
        case .malformed, .changed, .http(404), .fileMismatch(404):
          partial = true
          return false
        default: throw error
        }
      }
      guard data.count == size, let nfo = await LocalNFO.decode(data), query.matches(nfo) else { return false }
    }
    return true
  }

  private func match(_ root: DiscPath, parent: DiscPath? = nil, inherited: Bool? = nil) async throws -> Match? {
    let entries = try await list(root)
    guard let bdmv = entries["bdmv"], bdmv.type == "dir", let path = DiscPath(bdmv.path) else { return nil }
    let local = try await verify(in: root)
    guard local != false else { return nil }
    let index = try await verify(in: path)
    guard index != false, listings[path] != nil else { return nil }
    if parent != nil && inherited == true { return Match(root: root, anchor: .parent) }
    if local == true { return Match(root: root, anchor: parent == nil ? .root : .nestedRoot) }
    if index == true { return Match(root: root, anchor: parent == nil ? .bdmv : .nestedBDMV) }
    return nil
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
    if anchor == .parent || anchor == .nestedRoot || anchor == .nestedBDMV {
      guard let parent = DiscPath((root.value as NSString).deletingLastPathComponent),
        libraries.contains(where: { parent.inside($0) }), DiscEdition(root.name).number != nil else { return false }
      let inherited = try await verify(in: parent)
      guard inherited != false else { return false }
      return try await match(root, parent: parent, inherited: inherited)?.anchor == anchor
    }
    return try await match(root)?.anchor == anchor
  }

  func search(libraries: [DiscPath], explicit: Bool) async throws -> [Match] {
    guard !query.titles.isEmpty || !query.ids.isEmpty else { return [] }
    var movies = [DiscPath](), categories = [DiscPath]()
    let roots = Set(libraries).sorted { $0.value < $1.value }
    if roots.count > 8 { partial = true }
    for root in roots.prefix(8) {
      let ranked = try await query.ranked(folders(root))
      movies += ranked.movies
      if explicit { categories += ranked.categories }
    }
    if categories.count > 8 { partial = true }
    for category in categories.prefix(8) {
      movies += try await query.ranked(folders(category)).movies
    }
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
    if results.isEmpty && denied { throw DiscError.http(403) }
    return results
  }
}
