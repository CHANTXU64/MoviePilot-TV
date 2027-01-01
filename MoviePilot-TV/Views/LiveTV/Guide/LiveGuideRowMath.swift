// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideRowMath.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 一行里的每一格都有时间范围，没有节目单的频道整行按小时补空格，不再单独处理。

import CoreGraphics
import Foundation

nonisolated struct LiveGuideRange: Equatable, Sendable {
  let start: Date
  let end: Date
}

/// 节目单一行里的一格；`program` 为 nil 表示这段时间没有节目信息。
nonisolated struct LiveGuideCell: Equatable, Sendable {
  let range: LiveGuideRange
  let program: LiveTVProgram?
}

nonisolated struct LiveGuideSpan: Equatable, Sendable {
  let x: CGFloat
  let width: CGFloat
  var maxX: CGFloat { x + width }
}

nonisolated enum LiveGuideRowMath {
  /// 没有节目信息的时间按这个长度切成一格一格。整段只放一格的话，左右键在这一行完全没反应。
  static let gapMinutes = 60

  /// 一个频道的整行。`programs` 按开始时间排好。
  static func cells(for programs: [LiveTVProgram], axis: LiveGuideAxis) -> [LiveGuideCell] {
    let visible = programs.filter { $0.end > axis.start && $0.start < axis.end }
    let kept = keptIndices(visible.map { LiveGuideRange(start: $0.start, end: $0.end) }).map { visible[$0] }
    return fillingGaps(kept, axis: axis)
  }

  /// 节目单里的节目可能互相重叠。被前一个完全盖住的去掉，否则焦点会落到看不见的格子上。
  static func keptIndices(_ ranges: [LiveGuideRange]) -> [Int] {
    var kept: [Int] = []
    var cursor = Date.distantPast
    for (index, range) in ranges.enumerated() where range.end > cursor {
      kept.append(index)
      cursor = range.end
    }
    return kept
  }

  /// 半小时以上没有节目信息的时间补成空格，上下移动时同一时间总有一格可以落。
  private static func fillingGaps(_ programs: [LiveTVProgram], axis: LiveGuideAxis) -> [LiveGuideCell] {
    let minimum = TimeInterval(LiveGuideAxis.slotMinutes) * 60
    let segment = TimeInterval(gapMinutes) * 60
    var result: [LiveGuideCell] = []
    var cursor = axis.start

    func fill(to end: Date) {
      guard end.timeIntervalSince(cursor) >= minimum else { return }
      var start = cursor
      while start < end {
        // 切在下一个整格上，不留窄条。
        let steps = ((start.timeIntervalSince(axis.start) + minimum) / segment).rounded(.up)
        var stop = axis.start.addingTimeInterval(steps * segment)
        if end.timeIntervalSince(stop) < minimum { stop = end }
        result.append(LiveGuideCell(range: LiveGuideRange(start: start, end: stop), program: nil))
        start = stop
      }
    }

    for program in programs {
      fill(to: min(program.start, axis.end))
      result.append(LiveGuideCell(
        range: LiveGuideRange(start: program.start, end: program.end), program: program))
      cursor = max(cursor, program.end)
    }
    fill(to: axis.end)
    return result
  }

  /// 每一格的位置。和前一个部分重叠时从前一个的末尾开始画，格子里写的时间仍是节目自己的。
  static func spans(_ cells: [LiveGuideCell], axis: LiveGuideAxis) -> [LiveGuideSpan] {
    var cursor: CGFloat = 0
    return cells.map { cell in
      let right = min(axis.totalWidth, axis.x(for: cell.range.end))
      let x = max(cursor, axis.x(for: cell.range.start))
      cursor = max(cursor, right)
      return LiveGuideSpan(x: x, width: max(0, right - x))
    }
  }

  // MARK: 按时间找格子

  /// 按分钟比较。节目单的时间常带秒，从横向位置换算回来的时间也会差零点几秒，
  /// 直接比会让刚好在这一分钟结束的节目排在刚好开始的前面。
  static func floorToMinute(_ date: Date) -> Date {
    Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
  }

  static func roundToMinute(_ date: Date) -> Date {
    Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded() * 60)
  }

  /// 正好覆盖这个时间的格子；落在没补的短空档里时取最近的一格。
  static func index(coveringOrNearest time: Date, in cells: [LiveGuideCell]) -> Int? {
    let minute = floorToMinute(time)
    let covering = cells.firstIndex {
      floorToMinute($0.range.start) <= minute && minute < floorToMinute($0.range.end)
    }
    return covering ?? cells.indices.min { distance(cells[$0], to: time) < distance(cells[$1], to: time) }
  }

  private static func distance(_ cell: LiveGuideCell, to time: Date) -> TimeInterval {
    time < cell.range.start
      ? cell.range.start.timeIntervalSince(time) : max(0, time.timeIntervalSince(cell.range.end))
  }

  // MARK: 滚动

  /// 离 `y` 最近的停靠位置：要么在最顶上，要么上面正好露出上一行的 `peek`。
  static func restingOffset(
    _ y: CGFloat, rowHeight: CGFloat, peek: CGFloat, contentHeight: CGFloat, viewport: CGFloat
  ) -> CGFloat {
    // 最顶上到第一个停靠位置不足一行，单独比较离哪边近。
    guard y > (rowHeight - peek) / 2 else { return 0 }
    let hiddenRows = max(1, ((y + peek) / rowHeight).rounded())
    let last = contentHeight + bottomInset(rowHeight: rowHeight, peek: peek, viewport: viewport) - viewport
    return min(max(0, hiddenRows * rowHeight - peek), max(0, last))
  }

  /// 底部多留一点，翻到最后也能停在上面那样的位置。
  static func bottomInset(rowHeight: CGFloat, peek: CGFloat, viewport: CGFloat) -> CGFloat {
    max(0, viewport - peek).truncatingRemainder(dividingBy: rowHeight)
  }

  /// 让聚焦的格子看得清需要滚到的位置；已经看得清时为 nil。
  /// 上下移动保持时间不变，焦点可能落在只露出一点边的长节目上，系统不会为它滚动。
  static func offsetToReveal(
    _ span: LiveGuideSpan, offset: CGFloat, viewport: CGFloat, minimumVisible: CGFloat, maxOffset: CGFloat
  ) -> CGFloat? {
    guard span.width > 0, viewport > 0 else { return nil }
    let visible = min(span.maxX, offset + viewport) - max(span.x, offset)
    guard visible < min(span.width, minimumVisible) else { return nil }
    let target = span.x < offset ? span.x - viewport * 0.08 : span.maxX - viewport * 0.92
    let clamped = min(max(0, target), maxOffset)
    return abs(clamped - offset) > 1 ? clamped : nil
  }
}
