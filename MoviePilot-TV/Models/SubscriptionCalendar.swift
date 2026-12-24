import Foundation

/// 订阅页的日期都用后端的日期键 `YYYY-MM-DD`，按 Asia/Shanghai 算哪天是今天，和 App 其他日期一致。
/// 日期键可以直接按字符串比较先后。
nonisolated enum SubscriptionCalendarClock {
  static let timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!

  static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar
  }()

  private static let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

  static func key(for date: Date) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  static func date(fromKey key: String) -> Date? {
    let parts = key.split(separator: "-")
    guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
    else { return nil }
    return calendar.date(from: DateComponents(year: year, month: month, day: day))
  }

  static func key(byAdding days: Int, to key: String) -> String? {
    date(fromKey: key).flatMap { calendar.date(byAdding: .day, value: days, to: $0) }.map(self.key(for:))
  }

  static func days(from start: String, to end: String) -> Int? {
    guard let start = date(fromKey: start), let end = date(fromKey: end) else { return nil }
    return calendar.dateComponents([.day], from: start, to: end).day
  }

  /// 今天及以后的叫法：四天内写今天到大后天，一周内写周几，再远写日期。
  static func upcomingText(_ key: String, today: String) -> String {
    guard let days = days(from: today, to: key), let date = date(fromKey: key) else { return key }
    switch days {
    case 0: return "今天"
    case 1: return "明天"
    case 2: return "后天"
    case 3: return "大后天"
    case 4...6: return weekdayText(date)
    default: return monthDayText(date)
    }
  }

  /// 过去某天的标题：「今天」「昨天」，更早写「12月21日 周一」。
  static func pastDayTitle(_ key: String, today: String) -> String {
    guard let days = days(from: today, to: key), let date = date(fromKey: key) else { return key }
    switch days {
    case 0: return "今天"
    case -1: return "昨天"
    default: return "\(monthDayText(date)) \(weekdayText(date))"
    }
  }

  /// 过去某天写在句子里的叫法：「今天」「昨天」「12月21日」，不是今年的带上年份。
  static func pastDayText(_ key: String, today: String) -> String {
    guard let days = days(from: today, to: key), let date = date(fromKey: key) else { return key }
    if days == 0 { return "今天" }
    if days == -1 { return "昨天" }
    let year = key.prefix(4)
    return (year == today.prefix(4) ? "" : "\(year)年") + monthDayText(date)
  }

  static func timeText(_ date: Date) -> String {
    let parts = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
  }

  static func monthDayText(_ date: Date) -> String {
    let parts = calendar.dateComponents([.month, .day], from: date)
    return "\(parts.month ?? 1)月\(parts.day ?? 1)日"
  }

  private static func weekdayText(_ date: Date) -> String {
    weekdays[(calendar.component(.weekday, from: date) - 1) % 7]
  }
}

/// 一条订阅在某一天的更新：剧集是当天播出的集，电影没有集号。
nonisolated struct SubscriptionAiring: Equatable, Sendable {
  let date: String
  let episodes: [Int]
}

/// 后端 `GET /subscribe/calendar` 的一条，只解码订阅页用到的字段。
nonisolated struct SubscriptionCalendarEvent: Decodable, Sendable {
  let subscriptionID: Int
  let airing: SubscriptionAiring

  private enum CodingKeys: String, CodingKey { case date, episodes, subscribe }
  private struct Owner: Decodable { let id: Int }
  private struct Episode: Decodable { let episode_number: Int }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    subscriptionID = try container.decode(Owner.self, forKey: .subscribe).id
    let episodes = try container.decodeIfPresent([LossyDecodable<Episode>].self, forKey: .episodes) ?? []
    airing = SubscriptionAiring(
      date: try container.decode(String.self, forKey: .date),
      episodes: episodes.compactMap { $0.value?.episode_number })
  }
}

nonisolated struct SubscriptionCalendarPage: Decodable, Sendable {
  let items: [SubscriptionCalendarEvent]
  /// 这一页的原始条数，包含解码失败而丢掉的，翻页按它判断还有没有下一页。
  let receivedCount: Int
  let total: Int

  private enum CodingKeys: String, CodingKey { case items, total }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let entries = try container.decode([LossyDecodable<SubscriptionCalendarEvent>].self, forKey: .items)
    items = try LossyDecodable.validValues(entries)
    receivedCount = entries.count
    total = try container.decode(Int.self, forKey: .total)
  }
}

/// 订阅页手上的更新日期。读不到和「没有更新」是两回事，分开记。
nonisolated enum SubscriptionAirings: Equatable, Sendable {
  /// MoviePilot 版本较旧，没有这个接口。
  case unavailable
  case loading
  case failed
  /// 查过的订阅都有一项，没有更新日期的是空数组。
  case loaded([Int: [SubscriptionAiring]])

  init(events: [SubscriptionCalendarEvent], for subscriptionIDs: some Sequence<Int>) {
    var airings = Dictionary(subscriptionIDs.map { ($0, [SubscriptionAiring]()) }, uniquingKeysWith: { first, _ in first })
    for event in events { airings[event.subscriptionID]?.append(event.airing) }
    self = .loaded(airings.mapValues { $0.sorted { $0.date < $1.date } })
  }
}
