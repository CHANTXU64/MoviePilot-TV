import Foundation

/// 订阅页的日期都用后端的日期键 `YYYY-MM-DD`。
/// 日期键之间的加减与星期按无夏令时的公历计算；`Date` 换算「今天」和时分跟随设备当前时区，与 `EpisodeEntry.todayString` 一致。
nonisolated enum SubscriptionCalendarClock {
  /// 无夏令时的公历，只用于纯 `YYYY-MM-DD` 日期键的解析、加减与星期计算。
  private static let dateKeyCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
  }()

  private static func calendar(in timeZone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar
  }

  private static let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

  static func key(for date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
    let parts = calendar(in: timeZone).dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  static func date(fromKey key: String) -> Date? {
    let parts = key.split(separator: "-")
    guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
    else { return nil }
    return dateKeyCalendar.date(from: DateComponents(year: year, month: month, day: day))
  }

  static func key(byAdding days: Int, to key: String) -> String? {
    date(fromKey: key).flatMap { dateKeyCalendar.date(byAdding: .day, value: days, to: $0) }
      .map { self.key(for: $0, timeZone: dateKeyCalendar.timeZone) }
  }

  static func days(from start: String, to end: String) -> Int? {
    guard let start = date(fromKey: start), let end = date(fromKey: end) else { return nil }
    return dateKeyCalendar.dateComponents([.day], from: start, to: end).day
  }

  /// 今天及以后的叫法：四天内写今天到大后天，一周内写周几，再远写日期。
  static func upcomingText(_ key: String, today: String) -> String {
    guard let days = days(from: today, to: key), let date = date(fromKey: key) else { return key }
    switch days {
    case 0...3: return nearText(days) ?? key
    case 4...6: return weekdayText(date)
    default: return monthDayText(date)
    }
  }

  /// 日期条上的叫法：大前天到大后天写全，其他写周几。
  static func stripText(_ key: String, today: String) -> String {
    guard let days = days(from: today, to: key), let date = date(fromKey: key) else { return key }
    return nearText(days) ?? weekdayText(date)
  }

  /// 日历里一天的标题：「5 天后」和「12月29日 周二」；离今天超过 20 天时是「3月1日」和「周一」。
  static func dayTitle(_ key: String, today: String) -> (main: String, detail: String) {
    guard let days = days(from: today, to: key), let date = date(fromKey: key) else { return (key, "") }
    guard abs(days) <= 20 else { return (monthDayText(date), weekdayText(date)) }
    return (
      nearText(days) ?? (days < 0 ? "\(-days) 天前" : "\(days) 天后"), "\(monthDayText(date)) \(weekdayText(date))"
    )
  }

  private static func nearText(_ days: Int) -> String? {
    switch days {
    case -3: "大前天"
    case -2: "前天"
    case -1: "昨天"
    case 0: "今天"
    case 1: "明天"
    case 2: "后天"
    case 3: "大后天"
    default: nil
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

  /// 过去某天离现在多久：「今天」「3 天前」「上周」「2 个月前」「1 年前」。
  static func agoText(_ key: String, today: String) -> String {
    guard let days = days(from: key, to: today), days >= 0, let date = date(fromKey: key),
      let now = self.date(fromKey: today)
    else { return key }
    if days <= 2 { return nearText(-days) ?? key }
    if days < 7 { return "\(days) 天前" }
    let then = dateKeyCalendar.dateComponents([.year, .month], from: date)
    let current = dateKeyCalendar.dateComponents([.year, .month], from: now)
    let months = ((current.year ?? 0) - (then.year ?? 0)) * 12 + (current.month ?? 0) - (then.month ?? 0)
    if days < 30 || months == 0 {
      // 按周一开始的自然周数，满七天至少是上周。
      let weeks = (days + daysAfterMonday(date) - daysAfterMonday(now)) / 7
      return weeks == 1 ? "上周" : "\(weeks) 周前"
    }
    if months < 12 { return months == 1 ? "上个月" : "\(months) 个月前" }
    return "\(months / 12) 年前"
  }

  private static func daysAfterMonday(_ date: Date) -> Int { (dateKeyCalendar.component(.weekday, from: date) + 5) % 7 }

  static func timeText(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
    let parts = calendar(in: timeZone).dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
  }

  static func monthDayText(_ date: Date) -> String {
    let parts = dateKeyCalendar.dateComponents([.month, .day], from: date)
    return "\(parts.month ?? 1)月\(parts.day ?? 1)日"
  }

  private static func weekdayText(_ date: Date) -> String {
    weekdays[(dateKeyCalendar.component(.weekday, from: date) - 1) % 7]
  }
}

/// 一条订阅在某一天的更新：剧集是当天播出的集，电影没有集号。
nonisolated struct SubscriptionAiring: Equatable, Sendable {
  let date: String
  let episodes: [Int]
  /// 集名，没有的集不在里面。
  var titles: [Int: String] = [:]
}

/// 后端 `GET /subscribe/calendar` 的一条，只解码订阅页用到的字段。
nonisolated struct SubscriptionCalendarEvent: Decodable, Sendable {
  let subscriptionID: Int
  let airing: SubscriptionAiring

  private enum CodingKeys: String, CodingKey { case date, episodes, subscribe }
  private struct Owner: Decodable { let id: Int }
  private struct Episode: Decodable {
    let episode_number: Int
    let name: String?
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    subscriptionID = try container.decode(Owner.self, forKey: .subscribe).id
    let episodes = (try container.decodeIfPresent([LossyDecodable<Episode>].self, forKey: .episodes) ?? [])
      .compactMap(\.value)
    airing = SubscriptionAiring(
      date: try container.decode(String.self, forKey: .date),
      episodes: episodes.map(\.episode_number),
      titles: Dictionary(
        episodes.compactMap { episode in trimmedNonEmpty([episode.name]).map { (episode.episode_number, $0) } },
        uniquingKeysWith: { first, _ in first }))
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

/// 同一订阅可以改季、剧集组和媒体身份，日期和分集文件都属于修改时的那一版。
nonisolated struct SubscriptionCalendarTarget: Hashable, Sendable {
  let id: Int
  let type: String
  let identity: MediaIdentity?
  let season: Int?
  let episodeGroup: String?
}

nonisolated extension Subscribe {
  var calendarTarget: SubscriptionCalendarTarget? {
    id.map { SubscriptionCalendarTarget(id: $0, type: type, identity: identity, season: season, episodeGroup: episode_group) }
  }
}

nonisolated struct SubscriptionCalendarQuery: Hashable, Sendable {
  let start: String
  let end: String
  let targets: [Int: SubscriptionCalendarTarget]
  let movieDateIsDigitalRelease: Bool
}

/// 订阅页手上的更新日期。读不到和「没有更新」是两回事，分开记。
nonisolated enum SubscriptionAirings: Equatable, Sendable {
  /// MoviePilot 版本较旧，没有这个接口。
  case unavailable
  case loading
  case failed
  /// 查过的订阅都有一项，没有更新日期的是空数组。
  case loaded([SubscriptionCalendarTarget: [SubscriptionAiring]])

  init(events: [SubscriptionCalendarEvent], for targets: [Int: SubscriptionCalendarTarget]) {
    var airings = Dictionary(uniqueKeysWithValues: targets.values.map { ($0, [SubscriptionAiring]()) })
    for event in events {
      if let target = targets[event.subscriptionID] { airings[target]?.append(event.airing) }
    }
    self = .loaded(airings.mapValues { $0.sorted { $0.date < $1.date } })
  }
}

// MARK: - 日历

/// 日历里的一张卡：一条订阅在某一天的更新。
nonisolated struct SubscriptionCalendarItem: Identifiable, Equatable, Sendable {
  enum State: Hashable, Sendable, CaseIterable {
    case obtained
    /// 昨天或更早播出，还没下载到。
    case missing
    /// 今天或以后播出，还没下载到。
    case upcoming
  }

  let card: SubscriptionCardItem
  let date: String
  /// 升序；电影为空。
  let episodes: [Int]
  /// 当天还缺几集。只用于日历显示，推测值不参与订阅缺集判定。
  let missingCount: Int
  let isEstimated: Bool
  let episodeTitle: String?
  let state: State

  var id: String { "\(date)|\(card.id)" }

  /// 起始集之前的集不要，过滤后没有集的返回空。
  /// 低于 v3.3.6 的后端电影日期是院线首映日，过去日期不标「未下载」。
  init?(
    card: SubscriptionCardItem, airing: SubscriptionAiring, today: String,
    movieDateIsDigitalRelease: Bool = true
  ) {
    self.card = card
    date = airing.date
    if card.isMovie {
      isEstimated = false
      episodes = []
      episodeTitle = nil
      missingCount = card.subscribe.hasMovieVersion ? 0 : 1
      state = missingCount == 0 ? .obtained : (movieDateIsDigitalRelease && date < today) ? .missing : .upcoming
    } else {
      let progress = SubscriptionEpisodeProgress(card.subscribe, obtained: card.obtainedEpisodes)
      episodes = Set(airing.episodes.filter(progress.covers)).sorted()
      guard !episodes.isEmpty else { return nil }
      episodeTitle = episodes.count == 1 ? airing.titles[episodes[0]] : nil
      let unconfirmed = episodes.filter { !progress.has($0) }
      isEstimated = !unconfirmed.isEmpty && !progress.isExact
      let end = isEstimated ? progress.estimatedThrough : 0
      missingCount = unconfirmed.count { $0 > end }
      state = missingCount == 0 ? .obtained : date < today ? .missing : .upcoming
    }
  }

  /// 「第 1 季第 5 集」；电影写「上映」。
  var episodeText: String {
    guard !card.isMovie else { return "上映" }
    return (card.subscribe.season.map { "第 \($0) 季" } ?? "") + numbersText
  }

  /// 和「已下载」「缺 2 集」一起放不下时依次改用的短句：先去掉季号，几集的再只写数量。
  var shorterEpisodeTexts: [String] {
    guard !card.isMovie else { return [] }
    return episodes.count == 1 ? [numbersText] : [numbersText, "更新 \(episodes.count) 集"]
  }

  private var numbersText: String {
    "第 \(SubscriptionEpisodeText.ranges(episodes, separator: "-", shortest: 2).joined(separator: "、")) 集"
  }

  var statusText: String? {
    let prefix = isEstimated ? "推测" : ""
    switch state {
    case .obtained: return prefix + "已下载"
    case .missing: return prefix + (missingCount < episodes.count ? "缺 \(missingCount) 集" : "未下载")
    case .upcoming: return nil
    }
  }
}

nonisolated struct SubscriptionCalendarDay: Identifiable, Equatable, Sendable {
  let date: String
  let items: [SubscriptionCalendarItem]

  var id: String { date }

  /// 海报那一排里能停焦点的位置：每张卡；没有更新的今天是写着「今天没有更新」的那一块。不会是空的。
  var focusIDs: [String] { items.isEmpty ? [id] : items.map(\.id) }
}

/// 日历的全部内容：有更新的日子（今天没有更新也算一天），以及日期条怎么排。
nonisolated struct SubscriptionCalendarSchedule: Equatable, Sendable {
  enum StripElement: Identifiable, Equatable, Sendable {
    /// `hasUpdates` 为 false 的日子只显示，焦点跳过。
    case day(String, hasUpdates: Bool)
    /// 进入新的一个月。
    case month(Int, id: String)
    /// 连着好多天没有更新，收成一段。
    case gap(days: Int, id: String)

    var id: String {
      switch self {
      case .day(let date, _): date
      case .month(_, let id): "month-\(id)"
      case .gap(_, let id): "gap-\(id)"
      }
    }
  }

  /// 空这么多天就收成一段，再少的照样列出日期。
  private static let shortestGap = 4

  let today: String
  let days: [SubscriptionCalendarDay]
  let strip: [StripElement]

  var isEmpty: Bool { days.allSatisfy(\.items.isEmpty) }

  init(
    cards: [SubscriptionCardItem], airings: [SubscriptionCalendarTarget: [SubscriptionAiring]], today: String,
    movieDateIsDigitalRelease: Bool = true
  ) {
    var items: [String: [SubscriptionCalendarItem]] = [today: []]
    // 试看用的临时订阅不算订阅的更新。
    for card in cards where card.trial == nil {
      for airing in card.subscribe.calendarTarget.flatMap({ airings[$0] }) ?? [] {
        guard SubscriptionCalendarClock.date(fromKey: airing.date) != nil,
          let item = SubscriptionCalendarItem(
            card: card, airing: airing, today: today, movieDateIsDigitalRelease: movieDateIsDigitalRelease)
        else { continue }
        items[airing.date, default: []].append(item)
      }
    }
    self.today = today
    days = items.keys.sorted().map { SubscriptionCalendarDay(date: $0, items: items[$0] ?? []) }
    strip = Self.strip(days: days)
  }

  func index(of date: String) -> Int? { days.firstIndex { $0.date == date } }

  private static func strip(days: [SubscriptionCalendarDay]) -> [StripElement] {
    var elements: [StripElement] = []
    var month: Substring?
    func append(_ date: String, hasUpdates: Bool) {
      let ownMonth = date.dropLast(3)
      if let month, month != ownMonth, let number = Int(ownMonth.suffix(2)) {
        elements.append(.month(number, id: date))
      }
      month = ownMonth
      elements.append(.day(date, hasUpdates: hasUpdates))
    }
    var previous: String?
    for day in days {
      if let previous {
        let empty = (SubscriptionCalendarClock.days(from: previous, to: day.date) ?? 1) - 1
        if empty >= shortestGap {
          elements.append(.gap(days: empty, id: day.date))
        } else if empty > 0 {
          for offset in 1...empty {
            SubscriptionCalendarClock.key(byAdding: offset, to: previous).map { append($0, hasUpdates: false) }
          }
        }
      }
      append(day.date, hasUpdates: true)
      previous = day.date
    }
    return elements
  }
}

/// 日历页要显示什么。
nonisolated enum SubscriptionCalendarContent: Equatable, Sendable {
  case loading
  case failed
  case loaded(SubscriptionCalendarSchedule)
}
