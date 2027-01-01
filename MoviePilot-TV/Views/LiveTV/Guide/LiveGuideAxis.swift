// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideMetrics.swift、GuideAxis.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 只留 tvOS 的尺寸，加上左侧的分类列；去掉「今晚黄金档」跳转。
// - 完全没有节目单时时间轴只到眼前几小时。

import CoreGraphics
import Foundation

nonisolated enum LiveGuideMetrics {
  static let rulerHeight: CGFloat = 44
  static let rowHeight: CGFloat = 96
  /// 往下翻以后，最上面露出上一行的这么多，看得出上面还有。
  static let rowPeek: CGFloat = 56
  /// 上下边缘渐隐的高度，和设置页切换页面时的一样。
  static let edgeFade: CGFloat = 44
  static let categoryColumnWidth: CGFloat = 250
  static let categoryRowHeight: CGFloat = 72
  static let columnGap: CGFloat = 24
  static let channelColumnWidth: CGFloat = 330
  static let pointsPerMinute: CGFloat = 8
  static let slotWidth = CGFloat(LiveGuideAxis.slotMinutes) * pointsPerMinute
}

/// 节目单的时间轴：时间和横向位置的换算都在这里，网格、时间尺和焦点用同一套。
nonisolated struct LiveGuideAxis: Equatable, Sendable {
  /// 左边缘：当前时间往前取到整点或半点。
  let start: Date
  let end: Date

  /// 晚上打开也能翻到第二天晚上。
  static let span: TimeInterval = 48 * 3600
  /// 一格半小时，时间尺和网格线都按它排。
  static let slotMinutes = 30
  /// 一条节目都没有时的长度，占满一屏就够。
  private static let emptySpan: TimeInterval = 3 * 3600

  /// `guideEnd` 是节目单里最晚的结束时间；节目单比两天短时不留一大片空白。
  init(now: Date, guideEnd: Date?, calendar: Calendar = .current) {
    start = Self.floorToSlot(now, calendar: calendar)
    let limit = start.addingTimeInterval(Self.span)
    let shortest = start.addingTimeInterval(Self.emptySpan)
    let wanted = max(shortest, min(limit, guideEnd ?? shortest))
    // 长度取整格，时间尺和网格的总宽一样，横向位置可以直接照搬。
    end = Self.ceilToSlot(wanted, calendar: calendar)
  }

  static func floorToSlot(_ date: Date, calendar: Calendar = .current) -> Date {
    var parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    parts.minute = (parts.minute ?? 0) < slotMinutes ? 0 : slotMinutes
    return calendar.date(from: parts) ?? date
  }

  static func ceilToSlot(_ date: Date, calendar: Calendar = .current) -> Date {
    let floored = floorToSlot(date, calendar: calendar)
    return floored == date ? date : floored.addingTimeInterval(TimeInterval(slotMinutes) * 60)
  }

  var totalWidth: CGFloat { x(for: end) }

  func x(for date: Date) -> CGFloat {
    CGFloat(date.timeIntervalSince(start) / 60) * LiveGuideMetrics.pointsPerMinute
  }

  func date(atX x: CGFloat) -> Date {
    start.addingTimeInterval(Double(x / LiveGuideMetrics.pointsPerMinute) * 60)
  }

  /// 时间尺的每一格，也是网格的竖线。
  var slots: [Date] {
    let step = TimeInterval(Self.slotMinutes) * 60
    return (0..<Int((end.timeIntervalSince(start) / step).rounded())).map { start.addingTimeInterval(Double($0) * step) }
  }
}

/// 上下移动时瞄准的时间。没有选过时间就跟着当前时间走，选过的停在那里直到再次左右移动。
nonisolated enum LiveGuideAnchor: Equatable, Sendable {
  case live
  case at(Date)

  /// 选的时间已经过去就等于回到直播。
  func resolved(now: Date) -> Date {
    switch self {
    case .live: now
    case .at(let date): max(date, now)
    }
  }

  /// 左右移动到一个节目上时选中的时间：取节目开头，长节目不会把时间拖到几小时后；
  /// 从屏幕左侧伸进来的节目取屏幕左边缘。
  static func focused(start: Date, visibleStart: Date, now: Date) -> LiveGuideAnchor {
    start <= now ? .live : .at(LiveGuideRowMath.roundToMinute(max(start, visibleStart)))
  }
}
