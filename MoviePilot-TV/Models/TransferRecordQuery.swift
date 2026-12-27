import Foundation

/// 单集对应按一种查法（剧名开头或包含剧名）读到的 MoviePilot 整理记录，下次接着增量读。
/// MoviePilot 按整理时间从新到旧分页返回，新整理的记录总在最前面。
nonisolated struct TransferRecordQuery: Codable, Equatable, Sendable {
  typealias Page = (records: [EpisodeTransferRecord], total: Int?)

  /// 这部剧的成功整理记录，按整理时间从新到旧。
  let records: [EpisodeTransferRecord]
  /// 这种查法读到过的记录编号（含别的剧的），增量读遇到读过的就停。有记录没带编号时为 nil，下次只能从头读。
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

    mutating func consume(_ batch: Page, pageSize: Int, tmdbID: Int) -> TransferRecordQuery {
      if page == 1 { total = batch.total }
      rows += batch.records
      let fresh = TransferRecordQuery(rows: rows, tmdbID: tmdbID, total: total)
      if let old = previous, old.complete, let seen = old.seenIDs, let oldTotal = old.total,
        batch.records.contains(where: { $0.id.map(seen.contains) == true }) {
        if let total, let ids = fresh.seenIDs, total >= oldTotal,
          total - oldTotal == ids.subtracting(seen).count {
          completed = true
          let kept = old.records.filter { $0.id.map(ids.contains) == false }
          return TransferRecordQuery(records: fresh.records + kept, seenIDs: seen.union(ids), total: total)
        }
        // 中间发生了删除、替换或总数丢失，重读第一页也计入本轮预算。
        self = Cursor(previous: nil)
        return fresh.partial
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
    var complete: Bool { !failed && !exhausted && queries.values.allSatisfy(\.complete) }

    /// 只补未查完的单集。一次完整查询排除的旧编号在别的关键词下也不能复活。
    func retainingSingles(from previous: Batch) -> Batch {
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
          $0.placement?.episodes.count == 1 && $0.id.map(ids.contains) != true && $0.path.map(paths.contains) != true
        }
        guard !kept.isEmpty else { continue }
        if result.queries[name] == nil { result.order.append(name) }
        result.queries[name] = TransferRecordQuery(
          records: (queries[name]?.records ?? []) + kept, seenIDs: nil, total: nil).partial
      }
      return result
    }

    func covers(_ targets: Set<Target>) -> Bool {
      let records = records
      // 同服所有副本参与消歧，只要求需要整理记录的条目命中。不同服务器共用分页预算。
      let groups = Dictionary(grouping: targets, by: \.server).values.filter { $0.contains(where: \.needsRecord) }
      return !groups.isEmpty && groups.allSatisfy { files in
        let paths = files.compactMap(\.filePath)
        guard paths.count == files.count else { return false }
        let matches = EpisodeFilePath.matches(records, paths: paths)
        return zip(files, paths).allSatisfy { file, path in
          !file.needsRecord || path.match(in: matches)?.placement?.episodes.count == 1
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

  /// 日常查询的前缀结果足以定位所有单集时停止。主动核对或有多集、歧义时继续查其他标题。
  /// 每个词独立对账。优先读完当前前缀，剩余额度再查原名和包含词。
  static func readBatch(
    queries: [String], tmdbID: Int, previous: [String: Self],
    pageSize: Int, budget: Budget, targets: Set<Target> = [],
    fetch: (String, Int) async throws -> Page
  ) async throws -> Batch {
    var batch = Batch()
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
        batch.queries[query] = cursor.consume(page, pageSize: pageSize, tmdbID: tmdbID)
      } while !cursor.completed
      if query.hasSuffix("*"), batch.complete, batch.covers(targets) { break }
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
