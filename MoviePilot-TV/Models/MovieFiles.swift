import Foundation

/// 详情页这部电影在某台服务器上的一份文件。编号已和详情页核对过，几个媒体库或几台服务器各有一份时逐份列出。
nonisolated struct MovieFile: Equatable, Sendable, Identifiable {
  let id: ServerFileRef
  /// 列出时所在的服务器。同名服务器换了地址或账号后，不能拿旧编号去新服务器上播。
  let destination: PlaybackServer.Destination
  let item: ServerMediaItem
  var memoryOwner: FileMemoryOwner?
  var isPreferred = false
  /// 只有原本靠入库条目 ID 找到、没有共同外部编号的文件，才允许继续只按 ID 复核。
  var requiresExternalMatch = false

  func matches(_ other: MovieFile) -> Bool {
    id == other.id && destination == other.destination && (!requiresExternalMatch || other.requiresExternalMatch)
  }

  func target(expected: LibraryItemExpectation, pick: EpisodeFilePick? = nil) -> MovieFileTarget {
    MovieFileTarget(file: id, destination: destination, expected: expected, requiresExternalMatch: requiresExternalMatch, pick: pick)
  }

  var watchState: PlaybackWatchState { item.watchState }

  var preference: MovieFilePreference? {
    memoryOwner.map { MovieFilePreference(file: id, owner: $0) }
  }

  /// 只合并同一服务器上已通过作品核对的文件。组间沿用服务器顺序，组内优先保留首选，否则用稳定的编号。
  static func copies(in items: [ServerMediaItem], preferredID: String?) -> [ServerMediaItem] {
    var byID: [String: ServerMediaItem] = [:]
    var links: [String: Set<String>] = [:]
    for item in items where item.kind == .movie && item.hasFile && item.id.nilIfBlank != nil {
      if byID[item.id] == nil { byID[item.id] = item }
      for other in item.linkedMovieIDs {
        links[item.id, default: []].insert(other)
        links[other, default: []].insert(item.id)
      }
    }
    return items.compactMap { item in
      guard var representative = byID.removeValue(forKey: item.id) else { return nil }
      var pending = [item.id]
      while let id = pending.popLast() {
        for linked in links[id] ?? [] {
          guard let copy = byID.removeValue(forKey: linked) else { continue }
          pending.append(linked)
          if linked == preferredID || (representative.id != preferredID && linked < representative.id) {
            representative = copy
          }
        }
      }
      return representative
    }
  }

  /// 首屏「播放」用哪一份：设过首选的，其次看到一半的，都没有时按列出的顺序取第一份。
  static func defaultIndex(in files: [MovieFile]) -> Int? {
    if let preferred = files.firstIndex(where: \.isPreferred) { return preferred }
    let finished = files.map(\.watchState).filter { $0.completed && !$0.resumes }
    /// 看到一半以后又看完了另一份，不接着播更早留下的续播点。缺少观看时间、比不出先后时为 nil。
    func isOutdated(_ index: Int) -> Bool? {
      let order = finished.map { other -> Bool? in
        guard let resumedAt = files[index].watchState.lastPlayedAt, let finishedAt = other.lastPlayedAt else { return nil }
        return finishedAt >= resumedAt
      }
      return order.contains(true) ? true : order.contains(nil) ? nil : false
    }
    let resuming = files.indices.filter { files[$0].watchState.resumes }
    let unfinished = resuming.filter { isOutdated($0) == false }
    let latest = unfinished.max { lhs, rhs in
      let (left, right) = (files[lhs].watchState, files[rhs].watchState)
      return (left.lastPlayedAt ?? .distantPast, left.watchedSeconds) < (right.lastPlayedAt ?? .distantPast, right.watchedSeconds)
    }
    // 比不出先后的不提前，也不跳过。
    return latest ?? files.indices.first { !resuming.contains($0) || isOutdated($0) != true }
  }
}

/// 起播时指定的一份电影文件，按下后在它所在的服务器上重新核对。
nonisolated struct MovieFileTarget: Equatable, Sendable {
  let file: ServerFileRef
  let destination: PlaybackServer.Destination
  let expected: LibraryItemExpectation
  var requiresExternalMatch = true
  /// 面板里改选的版本、音轨和字幕，没改过时为 nil。
  var pick: EpisodeFilePick?
}

/// 首屏「播放」的结论：播哪一份，和那一份的观看记录。
struct MoviePlayDecision: Equatable {
  let target: PlaybackTarget
  let watchState: PlaybackWatchState
}

/// 播放选项面板里的一份文件。读不到版本和轨道时 `details` 为 nil，仍可按默认设置播放。
nonisolated struct MovieFileOption: Equatable, Sendable, Identifiable {
  var file: MovieFile
  let details: EpisodeFileDetails?
  var playbackRestriction: String?
  var id: ServerFileRef { file.id }
}

/// 播放选项面板读到的文件，和这次没读到的服务器。
nonisolated struct MovieFileList: Equatable, Sendable {
  struct ServerRead: Equatable, Sendable {
    let name: String
    let destination: PlaybackServer.Destination
    var options: [MovieFileOption]
    /// 服务器没返回，或按外部编号搜索失败，只读到了入库 ID 对应的文件。
    let incomplete: Bool
  }

  let servers: [ServerRead]
  let preferred: MovieFilePreference?
  var unreadServers: [String] { servers.filter { $0.incomplete && $0.options.isEmpty }.map(\.name) }
  var partialServers: [String] { servers.filter { $0.incomplete && !$0.options.isEmpty }.map(\.name) }
  var options: [MovieFileOption] { keepingUnread(from: []) }

  /// 按目录顺序补回未能核对的文件。新读到的同号文件始终覆盖旧值，换地址或换账号后不沿用。
  func keepingUnread(from previous: [MovieFileOption]) -> [MovieFileOption] {
    servers.flatMap { server in
      var options = server.options
      if server.incomplete {
        options = previous.filter { $0.id.server == server.name && $0.file.destination == server.destination }
        for fresh in server.options {
          if let index = options.firstIndex(where: { $0.id == fresh.id }) {
            options[index] = fresh
          } else {
            options.append(fresh)
          }
        }
      }
      for index in options.indices {
        options[index].file.isPreferred = preferred?.matches(options[index].file) == true
      }
      return options
    }
  }
}

nonisolated struct MovieFilePreference: Equatable, Sendable {
  let file: ServerFileRef
  /// 旧记录缺少服务器归属，只允许用户清除或重新指定。
  let owner: FileMemoryOwner?

  func matches(_ candidate: MovieFile) -> Bool {
    file == candidate.id && owner?.matches(candidate.memoryOwner) == true
  }
}

/// 电影的首选文件，存在当前 MP 账号的偏好分区，每部电影最多一份。
@MainActor
struct MovieFileMemory {
  private struct Record: Codable {
    let file: ServerFileRef
    let owner: FileMemoryOwner?
    let primarySource: String?
    /// 沿用本地存储格式 `来源=编号`。
    let works: Set<String>

    var ids: [String: String] {
      var result: [String: String] = [:]
      for work in works {
        let pair = work.split(separator: "=", maxSplits: 1)
        if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
      }
      return result
    }
  }

  let data: AccountDataScope

  /// 相同主身份优先。跨来源需要有共同编号且所有可比来源一致，单个别名指向多部作品时不代选。
  private func matches(_ movie: LibraryItemExpectation, in saved: [Record]) -> [Int] {
    let ids = movie.externalIDs.mapValues { $0.lowercased() }
    var primary: [Int] = []
    var aliases: [Int] = []
    for (index, record) in saved.enumerated() {
      let known = record.ids
      if let source = movie.primarySource, source == record.primarySource, known[source] == ids[source] {
        primary.append(index)
      } else {
        let common = ids.keys.filter { known[$0] != nil }
        if !common.isEmpty, common.allSatisfy({ ids[$0] == known[$0] }) { aliases.append(index) }
      }
    }
    return primary.isEmpty ? aliases : primary
  }

  private func read() throws -> [Record] {
    guard let saved = try data.readData(for: .movieFileMemory) else { return [] }
    return (try? JSONDecoder().decode([Record].self, from: saved)) ?? []
  }

  func preferredFile(for movie: LibraryItemExpectation) -> MovieFilePreference? {
    guard let saved = try? read() else { return nil }
    let found = matches(movie, in: saved)
    guard found.count == 1, let index = found.first else { return nil }
    return .init(file: saved[index].file, owner: saved[index].owner)
  }

  /// `file` 为 nil 时取消这部电影的首选。没有外部编号的电影认不出是哪一部，不保存。
  func setPreferred(_ file: MovieFilePreference?, for movie: LibraryItemExpectation) -> Bool {
    guard !movie.externalIDs.isEmpty, var saved = try? read() else { return false }
    let found = matches(movie, in: saved)
    guard found.count <= 1 else { return false }
    let previous = found.first.map { saved.remove(at: $0) }
    if let file {
      guard let owner = file.owner else { return false }
      var ids = previous?.ids ?? [:]
      for (source, value) in movie.externalIDs { ids[source] = value.lowercased() }
      saved.append(Record(
        file: file.file, owner: owner, primarySource: previous?.primarySource ?? movie.primarySource,
        works: Set(ids.map { "\($0.key)=\($0.value)" })))
    }
    return data.save(Array(saved.suffix(PlaybackMemoryCodec.entryLimit)), for: .movieFileMemory, policy: .userIntent)
  }

  /// 显式清除也能删除损坏的偏好。
  func clear() -> Bool {
    data.setData(nil, for: .movieFileMemory) && data.data(for: .movieFileMemory) == nil
  }
}
