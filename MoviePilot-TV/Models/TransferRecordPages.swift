import Foundation

/// 整理历史按时间倒序、页码分页。用原始页核对是否读全，只把调用方需要的记录留在本轮结果里。
nonisolated struct TransferRecordPages<Record: Sendable> {
  typealias Page = (records: [Record], total: Int?)

  /// 续读只带走已核对的编号，不跨轮保留其他剧的记录。
  struct Prefix: Sendable {
    fileprivate let ids: [Int]
    fileprivate let total: Int?

    /// 只有新旧记录相接且总数的变化能由头部新增解释时，才可接上旧页。
    fileprivate func added(before head: [Int], total current: Int?) -> Int? {
      guard let first = ids.first, let added = head.firstIndex(of: first),
        ids.starts(with: head.dropFirst(added)) else { return nil }
      if let total, let current {
        guard current >= total, current - total == added else { return nil }
      } else if total != current { return nil }
      return added
    }
  }

  let pageSize: Int
  private var previous: Prefix?
  private var ids: [Int] = []
  private var rawCount = 0
  private var fetchedCount = 0
  /// 相对首页快照的新增条数。补读首页确认之前，编号和总数仍按原来的位置计算。
  private var growth = 0
  private(set) var page = 1
  private(set) var total: Int?
  /// 包括其他剧和未通过分页核对的页，已见编号都能淘汰旧快照中的同一条记录。
  private(set) var seenIDs = Set<Int>()
  private(set) var records: [Record] = []
  private(set) var consistent = true
  private(set) var hasMore = true
  var complete: Bool { consistent && !hasMore }

  init(pageSize: Int, resuming previous: Prefix? = nil) {
    self.pageSize = pageSize
    self.previous = previous
  }

  var identified: Bool { consistent && rawCount == ids.count }
  var needsHeadCheck: Bool { growth > 0 }
  var prefix: Prefix? {
    guard identified, !ids.isEmpty, hasMore else { return nil }
    return Prefix(ids: ids, total: total)
  }

  /// 读页期间新增的记录会把旧页末尾推到下一页开头。先核实重叠，再向后读，结束前补查新首页。
  mutating func consume(
    _ batch: Page, id: (Record) -> Int?, keeping: (Record) -> Bool,
    stopAfterPage: ([Record]) -> Bool = { _ in false }
  ) {
    let incoming = batch.records.compactMap(id)
    let count = batch.records.count
    let before = seenIDs.count
    seenIDs.formUnion(incoming)
    let added = seenIDs.count - before

    // 补查的同一编号可能换了路径、集号或归属。先撤销旧值，再按本次响应筛选。
    if added < incoming.count, !records.isEmpty {
      let refreshed = Set(incoming)
      records.removeAll { id($0).map(refreshed.contains) == true }
    }
    var kept = Set<Int>()
    let selected = batch.records.filter { row in
      keeping(row) && (id(row).map { kept.insert($0).inserted } ?? true)
    }
    if page == 1 && needsHeadCheck {
      records.insert(contentsOf: selected, at: 0)
      verifyHead(incoming, count: count, added: added, total: batch.total)
      hasMore = false
      return
    }
    records += selected
    fetchedCount += count
    if consistent {
      advance(incoming, count: count, added: added, total: batch.total, stop: stopAfterPage(records))
    }
    // 页间发生删除或乱序后，单集仍可在预算内找后页的匹配和冲突，但不能续期或确认查空。
    if !consistent {
      hasMore = count > 0 && ((batch.total ?? total).map { fetchedCount < $0 } ?? (count >= pageSize))
      page += 1
    }
  }

  private mutating func advance(_ incoming: [Int], count: Int, added: Int, total current: Int?, stop: Bool) {
    if page == 1 { total = current }
    if let total, let current {
      guard current >= total, current - total >= growth else { consistent = false; return }
      growth = current - total
    } else if total != current { consistent = false; return }

    // 普通顺序读取允许服务端限制每页条数。跨轮跳页或插入时必须能用编号核对偏移。
    var overlap = 0
    let offset = (page - 1) * pageSize - growth
    if needsHeadCheck || rawCount > offset {
      guard identified, incoming.count == count, growth < pageSize, offset >= 0, offset <= rawCount else {
        consistent = false
        return
      }
      let expected = ids[offset...].prefix(pageSize)
      guard incoming.starts(with: expected) else { consistent = false; return }
      overlap = expected.count
    }
    let unread = incoming.dropFirst(overlap)
    guard added == unread.count else { consistent = false; return }
    ids.append(contentsOf: unread)
    rawCount += count - overlap
    if let total, rawCount > total || (count == 0 && rawCount < total) {
      consistent = false
      return
    }
    // 命中回执后无需核对更早的尾页。按总数判空则必须读到旧边界末尾。
    let reachedEnd = rawCount <= offset + count && (total.map { rawCount == $0 } ?? (count < pageSize))
    if stop || reachedEnd {
      if needsHeadCheck { page = 1 } else { hasMore = false }
      return
    }

    // 跳过已核实的中间页，重读最后一整页和下一页开头，确认旧边界没有移动。
    if let previous, !needsHeadCheck, identified, rawCount == page * pageSize,
      let added = previous.added(before: ids, total: total), previous.ids.count > rawCount {
      self.previous = nil
      ids = Array(ids.prefix(added)) + previous.ids
      seenIDs = Set(ids)
      guard seenIDs.count == ids.count else { consistent = false; return }
      rawCount = ids.count
      page = rawCount / pageSize
    } else {
      page += 1
    }
  }

  private mutating func verifyHead(_ incoming: [Int], count: Int, added: Int, total current: Int?) {
    guard prefix?.added(before: incoming, total: current) == added, added >= growth, incoming.count == count
    else { consistent = false; return }
    ids.insert(contentsOf: incoming.prefix(added), at: 0)
    rawCount += added
    total = current
    growth = 0
  }
}
