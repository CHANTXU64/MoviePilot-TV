import Foundation

/// 订阅日历里的一天，只有年月日。
///
/// TMDB 的播出日期是不带时区的 `yyyy-MM-dd`，按原样当作日期，不换算成某个时区的零点，
/// 否则跨时区时会差一天。日期加减和星期都按公历算，不跟设备日历设置走。
nonisolated struct SubscribeCalendarDay: Hashable, Comparable, Sendable {
  let year: Int
  let month: Int
  let day: Int

  /// 公历、当前时区：只用来判断「今天」和做日期加减。
  static var gregorian: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar
  }

  init?(year: Int, month: Int, day: Int) {
    let components = DateComponents(year: year, month: month, day: day)
    guard components.isValidDate(in: Self.gregorian) else { return nil }
    self.year = year
    self.month = month
    self.day = day
  }

  init(date: Date, calendar: Calendar = gregorian) {
    let components = calendar.dateComponents([.year, .month, .day], from: date)
    year = components.year ?? 1970
    month = components.month ?? 1
    day = components.day ?? 1
  }

  /// 严格解析 `yyyy-MM-dd`；空串、带时间或不存在的日期都返回 nil。
  init?(isoString: String?) {
    guard let parts = isoString?.split(separator: "-", omittingEmptySubsequences: false),
      parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
      parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
      let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
    else { return nil }
    self.init(year: year, month: month, day: day)
  }

  static func today(calendar: Calendar = gregorian, now: Date = Date()) -> SubscribeCalendarDay {
    SubscribeCalendarDay(date: now, calendar: calendar)
  }

  /// 当天中午：日期加减和取星期都从中午算，避开夏令时切换的那个小时。
  private var noon: Date {
    Self.gregorian.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? Date()
  }

  func adding(days: Int) -> SubscribeCalendarDay {
    let calendar = Self.gregorian
    let date = calendar.date(byAdding: .day, value: days, to: noon) ?? noon
    return SubscribeCalendarDay(date: date, calendar: calendar)
  }

  /// 从 `self` 到 `other` 相隔几天，`other` 在后为正。
  func days(to other: SubscribeCalendarDay) -> Int {
    Self.gregorian.dateComponents([.day], from: noon, to: other.noon).day ?? 0
  }

  /// 公历星期：1 是周日，7 是周六。
  var weekday: Int {
    Self.gregorian.component(.weekday, from: noon)
  }

  var weekdayText: String {
    ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][(weekday - 1) % 7]
  }

  /// 同一年只写月日，跨年加上年份。
  func dateText(relativeTo today: SubscribeCalendarDay) -> String {
    year == today.year ? "\(month)月\(day)日" : "\(year)年\(month)月\(day)日"
  }

  var monthText: String { "\(year)年\(month)月" }

  /// 今天、明天、昨天这类近距离的叫法；更远的返回 nil。
  func relativeText(to today: SubscribeCalendarDay) -> String? {
    switch today.days(to: self) {
    case 0: "今天"
    case 1: "明天"
    case -1: "昨天"
    default: nil
    }
  }

  static func < (lhs: SubscribeCalendarDay, rhs: SubscribeCalendarDay) -> Bool {
    (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
  }
}

/// 日历项对应的集是否已经入库。规则与 MoviePilot Web 订阅日历一致。
nonisolated enum SubscribeCalendarLibraryState: Equatable, Sendable {
  case none
  case partial
  case complete

  /// 后端给了具体已入库集号时逐集比对；没有明细时按「已入库集数」保守估算前几集。
  /// 电影和没有集号的日历项一律算未入库。
  static func resolve(
    episodeNumbers: [Int], libraryEpisodeCount: Int, libraryEpisodeNumbers: [Int]
  ) -> SubscribeCalendarLibraryState {
    let episodes = episodeNumbers.filter { $0 > 0 }
    guard !episodes.isEmpty, libraryEpisodeCount > 0 else { return .none }
    let library = Set(libraryEpisodeNumbers)
    let matched =
      library.isEmpty
      ? episodes.filter { $0 <= libraryEpisodeCount }.count
      : episodes.filter { library.contains($0) }.count
    guard matched > 0 else { return .none }
    return matched == episodes.count ? .complete : .partial
  }
}

/// 订阅日历的一项：某个订阅在某一天播出的一集或几集，电影则是上映日。
nonisolated struct SubscribeCalendarEvent: Identifiable, Equatable, Sendable {
  let id: String
  let subscribeID: Int
  let title: String
  /// MoviePilot 的中文媒体类型：`电影`、`电视剧`。
  let mediaType: String
  let season: Int?
  /// 同一天播出的集号，升序；电影为空。
  let episodeNumbers: [Int]
  /// 只有一集或每集都有标题时才有值。
  let episodeTitle: String?
  let airDay: SubscribeCalendarDay
  /// 订阅海报的原始地址，显示时再交给 `APIService` 换成可加载的地址。
  let posterPath: String?
  let libraryState: SubscribeCalendarLibraryState

  var isMovie: Bool { mediaType == "电影" }

  /// 卡片左下角的季集文字，沿用 App 统一的「1季 5集」「1季 1-3、5集」写法。
  @MainActor var episodeText: String? {
    if isMovie { return "上映" }
    let ranges = Self.compressedRanges(episodeNumbers)
    guard !ranges.isEmpty else { return season.map { "\($0)季" } }
    let episodes = ranges.map { $0.count == 1 ? "E\($0.lowerBound)" : "E\($0.lowerBound)-E\($0.upperBound)" }
      .joined(separator: "、")
    return (season.map { "S\($0) " } ?? "").appending(episodes).formattedSeasonEpisode()
  }

  /// 入库状态文字。还没播出的不显示，电影没有逐集入库信息也不显示。
  func libraryText(today: SubscribeCalendarDay) -> String? {
    guard !isMovie, !episodeNumbers.isEmpty, airDay <= today || libraryState != .none else { return nil }
    switch libraryState {
    case .complete: return "已入库"
    case .partial: return "部分入库"
    case .none: return "未入库"
    }
  }

  /// 把升序去重后的集号合并成连续区间：`[1, 2, 3, 5]` → `[1...3, 5...5]`。
  static func compressedRanges(_ numbers: [Int]) -> [ClosedRange<Int>] {
    var ranges: [ClosedRange<Int>] = []
    for number in Set(numbers.filter { $0 > 0 }).sorted() {
      if let last = ranges.last, last.upperBound + 1 == number {
        ranges[ranges.count - 1] = last.lowerBound...number
      } else {
        ranges.append(number...number)
      }
    }
    return ranges
  }
}

/// 日历要显示的日期范围和每天的日历项。
nonisolated struct SubscribeCalendarSchedule: Equatable, Sendable {
  /// 往前最多看这么多天，与 Web 移动端订阅日历的历史窗口一致。
  static let historyDays = 30
  /// 往后至少留这么多天，没有更新的日子也显示出来，方便看出间隔。
  static let minimumFutureDays = 30

  let today: SubscribeCalendarDay
  /// 从早到晚、连续不断的每一天。
  let days: [SubscribeCalendarDay]
  private let eventsByDay: [SubscribeCalendarDay: [SubscribeCalendarEvent]]

  init(events: [SubscribeCalendarEvent], today: SubscribeCalendarDay) {
    self.today = today
    let start = today.adding(days: -Self.historyDays)
    let lastEventDay = events.map(\.airDay).max() ?? today
    let end = max(today.adding(days: Self.minimumFutureDays), lastEventDay)
    days = (0...max(start.days(to: end), 0)).map { start.adding(days: $0) }

    var grouped: [SubscribeCalendarDay: [SubscribeCalendarEvent]] = [:]
    for event in events where event.airDay >= start {
      grouped[event.airDay, default: []].append(event)
    }
    eventsByDay = grouped.mapValues { dayEvents in
      dayEvents.sorted(by: Self.displayOrder)
    }
  }

  private static let titleCollation = Locale(identifier: "zh_CN")

  /// 同一天按标题排，中文按拼音（与 Web 订阅日历的 `localeCompare` 一致），同名再按 id 固定先后。
  private static func displayOrder(_ lhs: SubscribeCalendarEvent, _ rhs: SubscribeCalendarEvent) -> Bool {
    switch lhs.title.compare(rhs.title, locale: titleCollation) {
    case .orderedAscending: true
    case .orderedDescending: false
    case .orderedSame: lhs.id < rhs.id
    }
  }

  func events(on day: SubscribeCalendarDay) -> [SubscribeCalendarEvent] {
    eventsByDay[day] ?? []
  }
}
