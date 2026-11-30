import Foundation

/// 推荐货架与探索来源共用的顺序合并。
/// 顺序只存稳定 id；已消失 id 的槽位在保存时钉在原索引，来源恢复后回到原位置。
nonisolated enum ContentOrdering {
  /// 渲染顺序：当前存在的 id 按存储顺序排列，未登记的新 id 按默认顺序追加。
  static func orderedVisibleIDs(stored: [String], current: [String]) -> [String] {
    let currentIDs = Set(current)
    var seen = Set<String>()
    var result = stored.filter { currentIDs.contains($0) && seen.insert($0).inserted }
    result.append(contentsOf: current.filter { seen.insert($0).inserted })
    return result
  }

  /// 保存顺序：消失 id 钉在存储数组的原槽位，可见 id 按新顺序填入其余槽位，
  /// 装不下的（含全新 id）追加末尾。
  static func persistOrder(stored: [String], reorderedVisible: [String]) -> [String] {
    let visibleIDs = Set(reorderedVisible)
    var remaining = reorderedVisible.makeIterator()
    var result: [String] = []
    for id in stored {
      if visibleIDs.contains(id) {
        if let next = remaining.next() {
          result.append(next)
        }
      } else {
        result.append(id)
      }
    }
    while let next = remaining.next() {
      result.append(next)
    }
    return result
  }

  /// 拿起移动：把 `from` 位置的 id 移到 `to`，其余保持相对顺序；越界时原样返回。
  static func moving(_ ids: [String], from: Int, to: Int) -> [String] {
    guard ids.indices.contains(from), ids.indices.contains(to) else { return ids }
    var result = ids
    let id = result.remove(at: from)
    result.insert(id, at: to)
    return result
  }

  /// 「恢复默认顺序」是否无事可做：没保存过顺序，或保存的条目都还在、当前顺序与默认一致。
  /// 保存里还有已消失的条目（如卸载的插件）时，它的位置会在条目回来后生效，算作自定义顺序。
  static func isDefault(stored: [String], current: [String]) -> Bool {
    let currentIDs = Set(current)
    guard stored.allSatisfy(currentIDs.contains) else { return false }
    return orderedVisibleIDs(stored: stored, current: current) == current
  }
}
