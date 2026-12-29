import Foundation

/// 单集对应按一种查法（剧名开头或包含剧名）读到的 MoviePilot 整理记录，下次接着增量读。
/// MoviePilot 按整理时间从新到旧分页返回，新整理的记录总在最前面。
nonisolated struct TransferRecordQuery: Codable, Equatable, Sendable {
  typealias Page = (records: [EpisodeTransferRecord], total: Int?)

  /// 这部剧的成功整理记录，按整理时间从新到旧。
  let records: [EpisodeTransferRecord]
  /// 含其他剧的编号，只用于分页对账。编号可能原地更新，不能替代对本剧记录的核对。
  let seenIDs: Set<Int>?
  /// MoviePilot 按这种查法数的总条数，增量读完用它核对中间有没有删掉或改掉的记录。读不到时为 nil，下次只能从头读。
  let total: Int?
  private(set) var complete = true

  // 混有无编号行时，仍能凭本轮见过的编号淘汰旧记录，但不能用它们提前结束下一次分页。
  private var mixedPageIDs: Set<Int>?
  private enum CodingKeys: String, CodingKey { case records, seenIDs, total, complete }

  private var observedIDs: Set<Int> {
    seenIDs ?? mixedPageIDs ?? Set(records.compactMap(\.id))
  }

  init(records: [EpisodeTransferRecord], seenIDs: Set<Int>?, total: Int?) {
    self.records = records
    self.seenIDs = seenIDs
    self.total = total
  }

  /// 读到的各页：留下这部剧的记录。读页之间有新整理的记录时分页会后移，同一条可能读到两次，只留第一次的。
  private init(rows: [EpisodeTransferRecord], tmdbID: Int, total: Int?) {
    let ids = rows.compactMap(\.id)
    var kept: Set<Int> = []
    self.init(
      records: rows.filter { $0.belongs(toSeries: tmdbID) && $0.id.map { kept.insert($0).inserted } ?? true },
      seenIDs: ids.count == rows.count ? Set(ids) : nil, total: total)
    if seenIDs == nil { mixedPageIDs = Set(ids) }
  }

  /// 缺页、截断或总数不符时，不能拿已读的编号当下一轮的停止条件。
  private struct Cursor {
    var previous: TransferRecordQuery?
    var rows: [EpisodeTransferRecord] = []
    var page = 1
    var total: Int?
    var completed = false

    mutating func consume(
      _ batch: Page, pageSize: Int, tmdbID: Int, targets: Set<Target>
    ) -> TransferRecordQuery {
      if page == 1 { total = batch.total }
      rows += batch.records
      let fresh = TransferRecordQuery(rows: rows, tmdbID: tmdbID, total: total)
      if let old = previous, old.complete, let seen = old.seenIDs, let oldTotal = old.total,
        batch.records.contains(where: { $0.id.map(seen.contains) == true }) {
        if let total, let ids = fresh.seenIDs, total >= oldTotal,
          total - oldTotal == ids.subtracting(seen).count {
          let unread = old.records.filter { $0.id.map(ids.contains) == false }
          if unread.isEmpty {
            completed = true
            return TransferRecordQuery(records: fresh.records, seenIDs: seen.union(ids), total: total)
          }
          // 后页可能仍有同编号、不同集号的记录。只有不涉及本轮待核对文件时才跳过。
          // 未核对的旧记录只留作预览和反证，不给旧快照续期。
          if Batch.canStop(after: fresh.records, targets: targets, unread: unread) {
            completed = true
            return fresh.partial
          }
        } else {
          // 中间发生了删除、替换或总数丢失，重读第一页也计入本轮预算。
          self = Cursor(previous: nil)
          return fresh.partial
        }
      }
      // 有些服务器按更小的每页上限返回。非空短页不能推翻已知总数。
      let last = batch.records.isEmpty || (total.map { rows.count >= $0 } ?? (batch.records.count < pageSize))
      page += 1
      completed = last
      if last, total == nil || total == (fresh.seenIDs?.count ?? rows.count) { return fresh }
      return fresh.partial
    }
  }

  private var partial: Self {
    var copy = self
    copy.complete = false
    return copy
  }

  struct Target: Hashable, Sendable {
    let server: String
    let itemID: String
    let path: String
    /// 已有单集编号的副本参与路径消歧，通常无需为它补查历史。
    var needsRecord = true
    var season: Int?
    var episode: Int?
    /// 只有首集 ID、没有结束集的媒体库文件。摘要只用于判定能否省略补查。
    var coverageKey: String?
    var filePath: EpisodeFilePath? { EpisodeFilePath(path: path, season: season, episode: episode) }
  }

  /// 同一轮的多个服务器、关键词和对账重读共用。
  actor Budget {
    private var remaining: Int

    init(_ limit: Int) { remaining = limit }

    func take() -> Bool {
      guard remaining > 0 else { return false }
      remaining -= 1
      return true
    }
  }

  struct Batch: Codable, Sendable {
    var queries: [String: TransferRecordQuery] = [:]
    var order: [String] = []
    var exhausted = false
    var failed = false
    /// 上次同一完整路径有不同的集号或剧集组。缺页时只保留反证，不用旧记录确认文件。
    private(set) var unresolvedPaths: Set<String>?
    var hasUnresolvedConflicts: Bool { unresolvedPaths?.isEmpty == false }
    var complete: Bool { !failed && !exhausted && queries.values.allSatisfy(\.complete) }

    /// 前缀已精确命中时，已读页可以完整，但仍有关键词没有查过。
    func searchedAll(_ names: [String]) -> Bool {
      complete && names.allSatisfy { queries[$0] != nil }
    }

    static func conflicts(in records: [EpisodeTransferRecord]) -> Set<String> {
      var first: [String: EpisodeTransferRecord] = [:]
      var conflicts = Set<String>()
      for row in records {
        guard let path = row.path else { continue }
        let key = EpisodeFilePath.normalized(path)
        guard let old = first[key] else { first[key] = row; continue }
        guard !conflicts.contains(key), row.id == nil || row.id != old.id else { continue }
        guard let oldPlacement = old.placement else { first[key] = row; continue }
        if let placement = row.placement, oldPlacement != placement { conflicts.insert(key) }
      }
      return conflicts
    }

    var conflictingPaths: Set<String> {
      Self.conflicts(in: records).union(unresolvedPaths ?? [])
    }

    /// 只有完整核对才能撤销已知冲突。普通查询和主动刷新读到一半失败时都要遵守。
    mutating func preserveConflicts(from previous: Batch?) {
      guard !complete else { return }
      var conflicts = Self.conflicts(in: records)
      if let previous { conflicts.formUnion(previous.conflictingPaths) }
      if !conflicts.isEmpty { unresolvedPaths = conflicts }
    }

    /// 旧记录只写入快照。单集和合并集都可否决较弱的匹配，只有单集可供卡片预览。
    /// 本轮已经替换的编号和已查完的关键词排除的路径不能从其他关键词复活。
    func retainingUncheckedRecords(from previous: Batch) -> Batch {
      guard !complete else { return self }
      var ids = Set(queries.values.flatMap(\.observedIDs))
      var paths = Set(records.compactMap(\.path))
      for name in previous.order where queries[name]?.complete == true {
        let removed = previous.queries[name]?.records ?? []
        ids.formUnion(removed.compactMap(\.id))
        paths.formUnion(removed.compactMap(\.path))
      }
      var result = self
      for name in previous.order where queries[name]?.complete != true {
        let kept = (previous.queries[name]?.records ?? []).filter {
          $0.placement != nil && $0.id.map(ids.contains) != true && $0.path.map(paths.contains) != true
        }
        guard !kept.isEmpty else { continue }
        if result.queries[name] == nil { result.order.append(name) }
        result.queries[name] = TransferRecordQuery(
          records: (queries[name]?.records ?? []) + kept, seenIDs: nil, total: nil).partial
      }
      return result
    }

    func covers(_ targets: Set<Target>, requiringExactPath: Bool = false) -> Bool {
      Self.covers(targets, records: records, requiringExactPath: requiringExactPath)
    }

    /// 仅用于判定能否省略后页或后续关键词，不扩大实际发起历史查询的服务器范围。
    /// 初次核对时媒体库的首集 ID 不能代替对结束集的检查。此后只需重验本服可能匹配的已知合并记录。
    static func stoppingTargets(
      _ targets: Set<Target>, previous: [String: TransferRecordQuery], checkedCoverage: Set<String>
    ) -> Set<Target> {
      guard !targets.isEmpty else { return [] }
      let old = previous.values.flatMap(\.records)
      guard conflicts(in: old).isEmpty else { return [] }
      let combined = old.filter { ($0.placement?.episodes.count ?? 0) > 1 }
      var required = Set<Target>()
      for files in serverFiles(targets) {
        // 跨挂载合并记录需要完整历史，跳过其他关键词的后页也会失去覆盖。
        if !combined.isEmpty, !EpisodeFilePath.matches(combined, paths: files.compactMap(\.filePath)).isEmpty {
          return []
        }
        for var file in files {
          if let key = file.coverageKey, !checkedCoverage.contains(key) { file.needsRecord = true }
          required.insert(file)
        }
      }
      return required
    }

    private static func serverFiles(_ targets: Set<Target>) -> [[Target]] {
      Dictionary(grouping: targets, by: \.server).values.filter { $0.contains(where: \.needsRecord) }
    }

    static func canStop(after records: [EpisodeTransferRecord], targets: Set<Target>, unread: [EpisodeTransferRecord] = []) -> Bool {
      covers(targets, records: records, requiringExactPath: true, unread: unread)
    }

    private static func covers(
      _ targets: Set<Target>, records: [EpisodeTransferRecord], requiringExactPath: Bool, unread: [EpisodeTransferRecord] = []
    ) -> Bool {
      // 同服所有副本参与消歧，只要求需要整理记录的条目命中。不同服务器共用分页预算。
      let groups = serverFiles(targets)
      return !groups.isEmpty && groups.allSatisfy { files in
        let paths = files.compactMap(\.filePath)
        guard paths.count == files.count else { return false }
        let matches = EpisodeFilePath.matches(records, paths: paths)
        let remaining = unread.isEmpty ? [:] : EpisodeFilePath.matches(unread, paths: paths)
        return zip(files, paths).allSatisfy { file, path in
          let match = path.match(in: matches)
          // 单集编号只核实首集。该文件还可能靠同一批记录覆盖后面的集。
          guard file.needsRecord else { return match?.requiresCompleteHistory != true }
          guard remaining[path.fullPath] == nil, let match, match.placement?.episodes.count == 1 else { return false }
          return !requiringExactPath || match.rank == .exact
        }
      }
    }

    var records: [EpisodeTransferRecord] {
      var seen = Set<Int>()
      return order.flatMap { queries[$0]?.records ?? [] }.filter { row in
        row.id.map { seen.insert($0).inserted } ?? true
      }
    }
  }

  /// 前缀已精确覆盖所有单集时停止。跨挂载后缀仍能用于播放，但其他关键词可能有更强的完整路径。
  /// 每个词独立对账。优先读完当前前缀，剩余额度再查原名和包含词。
  static func readBatch(
    queries: [String], tmdbID: Int, previous: [String: Self],
    pageSize: Int, budget: Budget, targets: Set<Target> = [], checkedCoverage: Set<String> = [],
    fetch: (String, Int) async throws -> Page
  ) async throws -> Batch {
    var batch = Batch()
    let stoppingTargets = Batch.stoppingTargets(targets, previous: previous, checkedCoverage: checkedCoverage)
    search: for query in queries where batch.queries[query] == nil {
      var cursor = Cursor(previous: previous[query])
      repeat {
        try Task.checkCancellation()
        guard await budget.take() else {
          batch.exhausted = true
          break search
        }
        let page: Page
        do {
          page = try await fetch(query, cursor.page)
        } catch {
          try Task.checkCancellation()
          guard !batch.queries.isEmpty else { throw error }
          switch error {
          case is CancellationError, URLError.cancelled, APIError.authenticationChallenge, APIError.confirmedForbidden,
            APIError.credentialsRejected, APIError.unauthorized, APIError.credentialsUnavailable,
            APIError.httpStatus(401, _, _), APIError.httpStatus(403, _, _), is AuthenticationRecoveryFailure:
            throw error
          default:
            batch.failed = true
          }
          break search
        }
        try Task.checkCancellation()
        if batch.queries[query] == nil { batch.order.append(query) }
        batch.queries[query] = cursor.consume(page, pageSize: pageSize, tmdbID: tmdbID, targets: stoppingTargets)
      } while !cursor.completed
      if !stoppingTargets.isEmpty, query.hasSuffix("*"), batch.complete,
        Batch.canStop(after: batch.records, targets: stoppingTargets) { break }
    }
    return batch
  }

  static func read(
    query: String, tmdbID: Int, previous: Self?, pageSize: Int, pageLimit: Int,
    fetch: (String, Int) async throws -> Page
  ) async throws -> Self {
    let batch = try await readBatch(
      queries: [query], tmdbID: tmdbID, previous: previous.map { [query: $0] } ?? [:],
      pageSize: pageSize, budget: Budget(pageLimit), fetch: fetch)
    return batch.queries[query] ?? Self(records: [], seenIDs: nil, total: nil).partial
  }
}
