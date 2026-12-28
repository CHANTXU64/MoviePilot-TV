import Foundation

/// 详情页这部电影在某台服务器上的一份文件。编号已和详情页核对过，几个媒体库或几台服务器各有一份时逐份列出。
nonisolated struct MovieFile: Equatable, Sendable, Identifiable {
  let id: ServerFileRef
  /// 列出时所在的服务器。同名服务器换了地址或账号后，不能拿旧编号去新服务器上播。
  let destination: PlaybackServer.Destination
  let item: ServerMediaItem
  var isPreferred = false

  var watchState: PlaybackWatchState { item.watchState }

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
  var id: ServerFileRef { file.id }
}

/// 播放选项面板读到的文件，和这次没读到的服务器。
nonisolated struct MovieFileList: Equatable, Sendable {
  var options: [MovieFileOption]
  let unreadServers: [String]

  /// 重新读取时，这次没读到的服务器沿用上次列出的文件，选中的那份不会因此换成别的。
  func keepingUnread(from previous: [MovieFileOption]) -> Self {
    var list = self
    list.options += previous.filter { unreadServers.contains($0.id.server) }
    return list
  }
}

/// 电影的首选文件，存在当前 MP 账号的偏好分区，每部电影最多一份。
/// 只记服务器和条目编号：起播前总会按外部编号重新核对，编号被别的片占用时对不上，不会播错。
@MainActor
struct MovieFileMemory {
  struct Record: Codable, Equatable {
    let file: ServerFileRef
    /// 设为首选时详情页的外部编号（`来源=编号`）。从豆瓣页和 TMDB 页打开同一部电影，有一个相同就算同一部。
    let works: Set<String>
  }

  let data: AccountDataScope

  private static func works(of movie: LibraryItemExpectation) -> Set<String> {
    Set(movie.externalIDs.map { "\($0.key)=\($0.value.lowercased())" })
  }

  private func read() throws -> [Record] {
    guard let saved = try data.readData(for: .movieFileMemory) else { return [] }
    return (try? JSONDecoder().decode([Record].self, from: saved)) ?? []
  }

  func preferredFile(for movie: LibraryItemExpectation) -> ServerFileRef? {
    let works = Self.works(of: movie)
    return (try? read())?.last { !$0.works.isDisjoint(with: works) }?.file
  }

  /// `file` 为 nil 时取消这部电影的首选。没有外部编号的电影认不出是哪一部，不保存。
  func setPreferred(_ file: ServerFileRef?, for movie: LibraryItemExpectation) -> Bool {
    let works = Self.works(of: movie)
    // 读取失败时不写，不能覆盖读不到的偏好。
    guard !works.isEmpty, var saved = try? read() else { return false }
    saved.removeAll { !$0.works.isDisjoint(with: works) }
    if let file { saved.append(Record(file: file, works: works)) }
    return data.save(Array(saved.suffix(PlaybackMemoryCodec.entryLimit)), for: .movieFileMemory, policy: .userIntent)
  }

  /// 显式清除也能删除损坏的偏好。
  func clear() -> Bool {
    data.setData(nil, for: .movieFileMemory) && data.data(for: .movieFileMemory) == nil
  }
}
