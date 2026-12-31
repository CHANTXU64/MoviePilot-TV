import Foundation

/// 详情页这部电影在某台服务器上的一份文件。编号已和详情页核对过，几个媒体库或几台服务器各有一份时逐份列出。
nonisolated struct MovieFile: Equatable, Sendable, Identifiable {
  let id: ServerFileRef
  /// 列出时所在的服务器。同名服务器换了地址或账号后，不能拿旧编号去新服务器上播。
  let destination: PlaybackServer.Destination
  var item: ServerMediaItem
  var memoryOwner: FileMemoryOwner?
  var isPreferred = false
  /// 只有原本靠入库条目 ID 找到、没有共同外部编号的文件，才允许继续只按 ID 复核。
  var requiresExternalMatch = false

  func matches(_ other: MovieFile) -> Bool {
    id == other.id && destination == other.destination && (!requiresExternalMatch || other.requiresExternalMatch)
  }

  func target(expected: LibraryItemExpectation, pick: EpisodeFilePick? = nil) -> MovieFileTarget {
    MovieFileTarget(file: id, destination: destination, expected: expected, requiresExternalMatch: requiresExternalMatch,
      pick: pick, localDisc: pick?.isVersionChosen == true ? nil : localWatchState?.localDisc)
  }

  var localWatchState: PlaybackWatchState?
  var watchState: PlaybackWatchState { localWatchState ?? item.watchState }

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

  /// 在同一台服务器的多份副本中优先接着看，忽略已被看完记录取代的续播点。
  static func defaultIndex(in files: [MovieFile]) -> Int? {
    if let preferred = files.firstIndex(where: \.isPreferred) { return preferred }
    return progressIndex(in: files)
  }

  /// 另一台更近的观看记录既可能是续播，也可能是看完。换到已看完的文件，起播时才不会读回旧续播点。
  func improvedResume(in files: [MovieFile]) -> MovieFile? {
    // 同服其他副本还在查分卷时，已选文件可能尚未进入整批结果。
    let candidates = files.contains { $0.id == id } ? files : files + [self]
    guard let index = Self.progressIndex(in: candidates, updating: watchState), candidates[index].id != id else { return nil }
    return candidates[index]
  }

  private static func progressIndex(in files: [MovieFile], updating current: PlaybackWatchState? = nil) -> Int? {
    let states = files.map(\.watchState)
    let finished = states.indices.filter { states[$0].completed && !states[$0].resumes }
    let lastFinished = finished.max { (states[$0].lastPlayedAt ?? .distantPast) < (states[$1].lastPlayedAt ?? .distantPast) }
    let allDated = finished.allSatisfy { states[$0].lastPlayedAt != nil }
    /// 看到一半以后又看完了另一份，不接着播更早留下的续播点。缺少观看时间、比不出先后时为 nil。
    func isOutdated(_ index: Int) -> Bool? {
      guard let lastFinished else { return false }
      guard let resumedAt = states[index].lastPlayedAt, let finishedAt = states[lastFinished].lastPlayedAt else { return nil }
      if finishedAt >= resumedAt { return true }
      return allDated ? false : nil
    }
    let resuming = states.indices.filter { states[$0].resumes }
    let unfinished = resuming.filter { isOutdated($0) == false }
    let latest = unfinished.max { lhs, rhs in
      let (left, right) = (states[lhs], states[rhs])
      return (left.lastPlayedAt ?? .distantPast, left.watchedSeconds) < (right.lastPlayedAt ?? .distantPast, right.watchedSeconds)
    }
    if let current {
      // 已经从头播时，只有有效续播点值得换文件。已有续播时，必须能确定新记录更晚。
      guard current.resumes else { return latest }
      guard let next = latest ?? lastFinished, let before = current.lastPlayedAt,
        let after = states[next].lastPlayedAt, after > before else { return nil }
      return next
    }
    // 比不出先后的不提前，也不跳过。
    return latest ?? states.indices.first { !states[$0].resumes || isOutdated($0) != true }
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
  var localDisc: LocalWatchPositions.Context?
}

/// 首屏「播放」的结论：播哪一份，和那一份的观看记录。
struct MoviePlayDecision: Equatable {
  let target: PlaybackTarget
  let watchState: PlaybackWatchState
}

/// 播放选项面板里的一份文件。读不到版本和轨道时 `details` 为 nil，仍可按默认设置播放。
nonisolated struct MovieFileOption: Equatable, Sendable, Identifiable {
  var file: MovieFile
  var details: EpisodeFileDetails?
  var isReadingDetails = false
  struct Bookmark: Equatable, Sendable {
    let root: DiscPath
    let key: String
    let state: PlaybackWatchState
  }
  /// 同一条目的普通版更新后，已核实的原盘仍可从菜单选择。
  var bookmarks: [Bookmark] = []
  var resumeRoot: DiscPath? {
    guard let data = file.localWatchState?.localDisc?.discBookmark else { return nil }
    return bookmarks.first { $0.state.localDisc?.discBookmark == data }?.root
  }
  var serverOption: Self {
    var selected = self
    selected.file.localWatchState = nil
    return selected
  }

  var id: ServerFileRef { file.id }
  var canChangePreference: Bool {
    file.memoryOwner != nil && (file.isPreferred || !isReadingDetails)
  }
}

/// 播放选项面板读到的文件，和这次没读到的服务器。
nonisolated struct MovieFileList: Equatable, Sendable {
  struct ServerRead: Equatable, Sendable {
    let name: String
    let destination: PlaybackServer.Destination
    var options: [MovieFileOption]
    /// 服务器没返回，或按外部编号搜索失败，只读到了入库 ID 对应的文件。
    let incomplete: Bool
    /// 清单不完整时也能逐项确认已删除或不再属于本作品的副本。
    var checkedIDs: Set<String> = []
    /// 分卷、归属或轨道超时不影响已核实的文件清单，不能因此补回已删除的旧文件。
    var incompleteDetails = false
  }

  var servers: [ServerRead]
  var preferred: MovieFilePreference?
  var lastPlayed: MovieFilePreference?
  var firstServer: String?
  var discOnly: MediaServerItemRef?
  var searching: Set<PlaybackServer.Destination> = []
  var verifying: Set<String> = []

  /// 首屏文件只能在原目标上复核。首选和上次播放另有归属要求，不允许用首屏提示绕过。
  private func headerOption(_ header: MovieFileTarget, in options: [MovieFileOption]) -> MovieFileOption? {
    guard header.file != preferred?.file, header.file != lastPlayed?.file else { return nil }
    return options.first {
      $0.id == header.file && $0.file.destination == header.destination && (!header.requiresExternalMatch || $0.file.requiresExternalMatch)
    }
  }

  func resumeFile(for header: MovieFileTarget) -> MovieFile? {
    guard let file = headerOption(header, in: options)?.file, file.watchState.resumes else { return nil }
    return file
  }

  /// 显示顺序沿用目录。没有已核实的记忆时，面板沿用首屏，初选从最先找到的那台上挑。
  func automatic(
    in options: [MovieFileOption], header: MovieFileTarget? = nil, retaining previous: MovieFile? = nil
  ) -> MovieFileOption? {
    // 按优先级逐项判断。已有低优先级文件也不能抢在待核实的目标之前成为默认项。
    func pending(_ record: MovieFilePreference?) -> Bool {
      guard let record, record.owner != nil,
        let server = servers.first(where: { $0.name == record.file.server }) else { return false }
      // 只看本轮已核实的文件。仍在补读同服的其他副本时，沿用的旧文件不能抢先命中。
      if server.options.contains(where: { record.matches($0.file) }) { return false }
      return searching.contains(server.destination)
        || (verifying.contains(server.name) && server.options.contains { $0.id == record.file })
    }
    if pending(preferred) { return nil }
    if let preferred = options.first(where: \.file.isPreferred) { return preferred }
    if pending(lastPlayed) { return nil }
    if let lastPlayed, let recent = options.first(where: { lastPlayed.matches($0.file) }) { return recent }
    if let previous, unreadServers.contains(previous.id.server),
      let retained = options.first(where: { previous.matches($0.file) }) { return retained }
    if let header, header.file != preferred?.file, header.file != lastPlayed?.file {
      if searching.contains(header.destination),
        let server = servers.first(where: { $0.destination == header.destination }),
        headerOption(header, in: server.options) == nil { return nil }
      if let current = headerOption(header, in: options) { return current }
    }
    let copies = firstServer.map { name in options.filter { $0.id.server == name } } ?? options
    return MovieFile.defaultIndex(in: copies.map(\.file)).map { copies[$0] }
  }
  var unreadServers: [String] { servers.filter { $0.incomplete && $0.options.isEmpty }.map(\.name) }
  var partialServers: [String] { servers.filter { ($0.incomplete || $0.incompleteDetails) && !$0.options.isEmpty }.map(\.name) }
  var options: [MovieFileOption] { keepingUnread(from: []) }

  /// 按目录顺序补回未能核对的文件。新读到的同号文件始终覆盖旧值，换地址或换账号后不沿用。
  func keepingUnread(from previous: [MovieFileOption]) -> [MovieFileOption] {
    servers.flatMap { server in
      var options = server.options
      if server.incomplete {
        let removed = server.checkedIDs.subtracting(server.options.map { $0.id.itemID })
        options = previous.filter {
          $0.id.server == server.name && $0.file.destination == server.destination && !removed.contains($0.id.itemID)
        }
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

/// 当前 MP 账号的显式首选和上次播放分别保存，共用作品与服务器的核对规则。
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

  private func read(_ key: AccountPreferenceID) throws -> [Record] {
    guard let saved = try data.readData(for: key) else { return [] }
    return (try? JSONDecoder().decode([Record].self, from: saved)) ?? []
  }

  func preferredFile(for movie: LibraryItemExpectation) -> MovieFilePreference? {
    file(for: movie, key: .movieFileMemory)
  }

  func lastPlayed(for movie: LibraryItemExpectation) -> MovieFilePreference? {
    file(for: movie, key: .lastPlayedMovieFiles)
  }

  private func file(for movie: LibraryItemExpectation, key: AccountPreferenceID) -> MovieFilePreference? {
    guard let saved = try? read(key) else { return nil }
    let found = matches(movie, in: saved)
    guard found.count == 1, let index = found.first else { return nil }
    return .init(file: saved[index].file, owner: saved[index].owner)
  }

  /// `file` 为 nil 时取消这部电影的首选。没有外部编号的电影认不出是哪一部，不保存。
  func setPreferred(_ file: MovieFilePreference?, for movie: LibraryItemExpectation) -> Bool {
    save(file, for: movie, key: .movieFileMemory, policy: .userIntent)
  }

  func recordPlayback(_ file: MovieFilePreference, for movie: LibraryItemExpectation) {
    _ = save(file, for: movie, key: .lastPlayedMovieFiles, policy: .maintenance)
  }

  private func save(
    _ file: MovieFilePreference?, for movie: LibraryItemExpectation, key: AccountPreferenceID, policy: AccountPreferenceWritePolicy
  ) -> Bool {
    guard !movie.externalIDs.isEmpty, var saved = try? read(key) else { return false }
    let found = matches(movie, in: saved)
    guard found.count <= 1 else { return false }
    let previous = found.first.map { saved.remove(at: $0) }
    if let file {
      guard let owner = file.owner else { return false }
      // 本次未读到库实例，不能把先前核实过的同一服务器记成只需匹配账号。
      if let known = previous?.owner, known.key == owner.key, known.instance != nil, owner.instance == nil { return false }
      var ids = previous?.ids ?? [:]
      for (source, value) in movie.externalIDs { ids[source] = value.lowercased() }
      saved.append(Record(
        file: file.file, owner: owner, primarySource: previous?.primarySource ?? movie.primarySource,
        works: Set(ids.map { "\($0.key)=\($0.value)" })))
    }
    // 没有记录时不留空文件，否则它被系统清理后会误报记忆丢失。
    guard !saved.isEmpty else { return data.setData(nil, for: key, policy: policy) }
    return data.save(Array(saved.suffix(PlaybackMemoryCodec.entryLimit)), for: key, policy: policy)
  }

  /// 显式清除也能删除损坏的记录。
  func clear() -> Bool {
    let history = data.setData(nil, for: .lastPlayedMovieFiles) && data.data(for: .lastPlayedMovieFiles) == nil
    return data.setData(nil, for: .movieFileMemory, clearLossHistory: true)
      && data.data(for: .movieFileMemory) == nil && history
  }
}
