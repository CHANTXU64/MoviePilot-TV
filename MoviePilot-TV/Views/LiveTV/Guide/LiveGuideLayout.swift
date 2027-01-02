// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideGridLayout.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 格子的位置按需要现算。大的播放列表有上万个频道，一次排好所有格子太慢。

import UIKit

@MainActor
protocol LiveGuideLayoutDataSource: AnyObject {
  var guideRowCount: Int { get }
  /// 一行里每一格的位置，从左到右。
  func guideSpans(in row: Int) -> [LiveGuideSpan]
}

/// 节目格子的排版。频道列和时间尺是旁边独立的视图，这里不需要固定头部，滚动时也不用重排。
final class LiveGuideLayout: UICollectionViewLayout {
  nonisolated deinit {}

  static let nowLineKind = "LiveGuideNowLine"
  static let slotLineKind = "LiveGuideSlotLine"

  weak var dataSource: LiveGuideLayoutDataSource?
  var totalWidth: CGFloat = 0
  var nowX: CGFloat = 0

  private let rowHeight = LiveGuideMetrics.rowHeight
  private var rowCount: Int { dataSource?.guideRowCount ?? 0 }
  private var contentHeight: CGFloat { CGFloat(rowCount) * rowHeight }

  override var collectionViewContentSize: CGSize {
    CGSize(width: max(totalWidth, 1), height: contentHeight)
  }

  override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
    guard let dataSource, indexPath.section < rowCount else { return nil }
    let spans = dataSource.guideSpans(in: indexPath.section)
    return indexPath.item < spans.count ? attributes(for: spans[indexPath.item], at: indexPath) : nil
  }

  override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
    guard let dataSource, rowCount > 0 else { return [] }
    var result: [UICollectionViewLayoutAttributes] = []
    let firstRow = max(0, Int(rect.minY / rowHeight))
    let lastRow = min(rowCount - 1, Int(rect.maxY / rowHeight))
    if firstRow <= lastRow {
      for row in firstRow...lastRow {
        let spans = dataSource.guideSpans(in: row)
        var item = spans.partitionIndex { $0.maxX > rect.minX }
        while item < spans.count, spans[item].x < rect.maxX {
          result.append(attributes(for: spans[item], at: IndexPath(item: item, section: row)))
          item += 1
        }
      }
    }
    let slotWidth = LiveGuideMetrics.slotWidth
    let firstSlot = max(0, Int((rect.minX / slotWidth).rounded(.up)))
    let lastSlot = Int(min(rect.maxX, totalWidth) / slotWidth)
    if firstSlot <= lastSlot {
      result += (firstSlot...lastSlot).map(slotLine)
    }
    if let now = nowLine, now.frame.intersects(rect) { result.append(now) }
    return result
  }

  override func layoutAttributesForDecorationView(
    ofKind kind: String, at indexPath: IndexPath
  ) -> UICollectionViewLayoutAttributes? {
    kind == Self.nowLineKind ? nowLine : slotLine(indexPath.item)
  }

  private func attributes(for span: LiveGuideSpan, at indexPath: IndexPath) -> UICollectionViewLayoutAttributes {
    let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
    attributes.frame = CGRect(
      x: span.x, y: CGFloat(indexPath.section) * rowHeight, width: max(span.width, 1), height: rowHeight)
    return attributes
  }

  private func slotLine(_ slot: Int) -> UICollectionViewLayoutAttributes {
    let attributes = UICollectionViewLayoutAttributes(
      forDecorationViewOfKind: Self.slotLineKind, with: IndexPath(item: slot, section: 0))
    attributes.frame = CGRect(
      x: CGFloat(slot) * LiveGuideMetrics.slotWidth, y: 0, width: 1, height: contentHeight)
    attributes.zIndex = -2
    return attributes
  }

  private var nowLine: UICollectionViewLayoutAttributes? {
    guard contentHeight > 0, nowX >= 0, nowX <= totalWidth else { return nil }
    let attributes = UICollectionViewLayoutAttributes(
      forDecorationViewOfKind: Self.nowLineKind, with: IndexPath(item: 0, section: 0))
    attributes.frame = CGRect(x: nowX - 1, y: 0, width: 2, height: contentHeight)
    // 放在格子后面，不压住节目名。
    attributes.zIndex = -1
    return attributes
  }
}

nonisolated extension Array {
  /// 已按条件排好（先不满足、后满足）的数组里，第一个满足条件的位置。
  fileprivate func partitionIndex(where predicate: (Element) -> Bool) -> Int {
    var low = 0
    var high = count
    while low < high {
      let middle = (low + high) / 2
      if predicate(self[middle]) { high = middle } else { low = middle + 1 }
    }
    return low
  }
}
