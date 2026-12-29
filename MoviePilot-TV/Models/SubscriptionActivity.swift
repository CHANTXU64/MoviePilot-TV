import Foundation

/// 后端记下的一条订阅活动（v3.1.5 起）：新建、修改、自动检查新资源、搜索、完成等。
nonisolated struct SubscriptionActivityEvent: Decodable, Identifiable, Equatable, Sendable {
  let id: String
  let kind: String
  let status: String
  let startedAt: Date
  let counts: [String: Int]
  let reason: String?
  let retryAt: Date?
  /// 订阅状态从什么变成什么。
  let stateChange: StateChange?

  struct StateChange: Equatable, Sendable {
    let before: String?
    let after: String?
  }

  private enum CodingKeys: String, CodingKey {
    case kind, status, counts, details
    case id = "event_id"
    case startedAt = "started_at"
  }
  private struct Details: Decodable {
    let reason: String?
    let retry_at: String?
    let changes: [LossyDecodable<Change>]?
  }
  private struct Change: Decodable {
    let field: String
    let before: JSONValue?
    let after: JSONValue?
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    kind = try container.decode(String.self, forKey: .kind)
    status = try container.decode(String.self, forKey: .status)
    let started = try container.decode(String.self, forKey: .startedAt)
    guard let date = Self.date(from: started) else {
      throw DecodingError.dataCorruptedError(forKey: .startedAt, in: container, debugDescription: "认不出的活动时间")
    }
    startedAt = date
    counts = (try? container.decodeIfPresent([String: Int].self, forKey: .counts)) ?? [:]
    let details = try? container.decodeIfPresent(Details.self, forKey: .details)
    reason = trimmedNonEmpty([details?.reason])
    retryAt = details?.retry_at.flatMap(Self.date(from:))
    stateChange = details?.changes?.lazy.compactMap(\.value).first { $0.field == "state" }.map {
      StateChange(before: $0.before?.queryString, after: $0.after?.queryString)
    }
  }

  /// 后端的 UTC 时间，秒后面可能带小数。
  static func date(from text: String) -> Date? {
    (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
      ?? (try? Date.ISO8601FormatStyle().parse(text))
  }

  func count(_ name: String) -> Int { counts[name] ?? 0 }
}

nonisolated struct SubscriptionActivityPage: Decodable, Sendable {
  let items: [SubscriptionActivityEvent]
  let nextCursor: String?

  private enum CodingKeys: String, CodingKey {
    case items
    case nextCursor = "next_cursor"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    items = try LossyDecodable.decodeArray(in: container, forKey: .items)
    nextCursor = trimmedNonEmpty([try container.decodeIfPresent(String.self, forKey: .nextCursor)])
  }
}

/// 状态面板「最近活动」里的一行。
nonisolated struct SubscriptionActivityRow: Identifiable, Equatable, Sendable {
  let id: String
  let time: String
  let text: String
  /// 下面的小字：为什么没下载。
  let notes: [String]
}

nonisolated struct SubscriptionActivityDay: Identifiable, Equatable, Sendable {
  /// 日期键。
  let id: String
  let title: String
  let rows: [SubscriptionActivityRow]

  /// 按天分组，新的在前。自动检查一天有很多次，没有添加下载的按结果合成一行，时间用最近一次的。
  static func days(
    from events: [SubscriptionActivityEvent], subscribedBy subscriber: String?, now: Date,
    timeZone: TimeZone = .autoupdatingCurrent
  ) -> [SubscriptionActivityDay] {
    let today = SubscriptionCalendarClock.key(for: now, timeZone: timeZone)
    var order: [String] = []
    var entries: [String: [Entry]] = [:]
    for event in events.sorted(by: { $0.startedAt > $1.startedAt }) {
      let day = SubscriptionCalendarClock.key(for: event.startedAt, timeZone: timeZone)
      if entries[day] == nil { order.append(day) }
      let check = QuietCheck(event)
      if let check, let index = entries[day]?.firstIndex(where: { $0.check == check }) {
        entries[day]?[index].count += 1
      } else {
        entries[day, default: []].append(Entry(event: event, check: check, count: 1))
      }
    }
    return order.compactMap { day in
      let rows = (entries[day] ?? []).compactMap { $0.row(subscribedBy: subscriber, timeZone: timeZone) }
      guard !rows.isEmpty else { return nil }
      return SubscriptionActivityDay(
        id: day, title: SubscriptionCalendarClock.pastDayTitle(day, today: today), rows: rows)
    }
  }

  /// 没有添加下载的自动检查。
  private enum QuietCheck: Equatable {
    case nothing, unsuitable, failed
    case notSubmitted(reason: String?)

    init?(_ event: SubscriptionActivityEvent) {
      guard event.kind == "refresh", event.count("submitted") == 0 else { return nil }
      switch event.status {
      case "failed": self = .failed
      case "not_submitted": self = .notSubmitted(reason: event.reason)
      case "empty", "completed": self = event.count("related") > 0 ? .unsuitable : .nothing
      default: return nil
      }
    }
  }

  private struct Entry {
    let event: SubscriptionActivityEvent
    let check: QuietCheck?
    var count: Int

    func row(subscribedBy subscriber: String?, timeZone: TimeZone) -> SubscriptionActivityRow? {
      guard let (text, notes) = content(subscribedBy: subscriber, timeZone: timeZone) else { return nil }
      return SubscriptionActivityRow(
        id: event.id, time: SubscriptionCalendarClock.timeText(event.startedAt, timeZone: timeZone), text: text,
        notes: notes)
    }

    private func content(subscribedBy subscriber: String?, timeZone: TimeZone) -> (String, [String])? {
      if let check {
        let checked = count > 1 ? "检查了 \(count) 次新资源" : "检查了新资源"
        switch check {
        case .notSubmitted: return (checked + "，没有添加下载", event.reasonNotes)
        case .nothing: return (checked + "，没有这部", [])
        case .unsuitable: return (checked + "，找到的都不合适", event.rejectionNotes)
        case .failed: return (count > 1 ? "\(count) 次检查新资源失败" : "检查新资源失败", event.reasonNotes)
        }
      }
      switch event.kind {
      case "created": return ((subscriber ?? "") + "新建订阅", [])
      case "updated": return ("修改了订阅设置", [])
      case "completed": return ("订阅完成，移到历史", [])
      case "status": return event.stateChangeText.map { ($0, []) }
      case "refresh":
        guard event.count("submitted") > 0 else { return nil }
        return ("检查新资源，添加了 \(event.count("submitted")) 个下载", [])
      case "search": return event.searchContent(timeZone: timeZone)
      default: return nil
      }
    }
  }
}

nonisolated extension SubscriptionActivityEvent {
  fileprivate var stateChangeText: String? {
    switch (stateChange?.before, stateChange?.after) {
    case (_, "S"): "暂停订阅"
    case ("S", _): "启用订阅"
    case (_, "P"): "转为待定"
    case ("P", _): "结束待定"
    default: nil
    }
  }

  fileprivate func searchContent(timeZone: TimeZone) -> (String, [String])? {
    let sites = max(count("requested_sites"), count("sites"))
    let searched = sites > 0 ? "搜索了 \(sites) 个站点" : "搜索"
    switch status {
    case "running": return ("正在搜索", [])
    case "waiting":
      guard let retryAt else { return ("等待搜索", reasonNotes) }
      return ("等待搜索，\(SubscriptionCalendarClock.timeText(retryAt, timeZone: timeZone)) 后继续", reasonNotes)
    case "failed": return ("搜索失败", reasonNotes)
    case "cancelled": return ("搜索已停止", [])
    default: break
    }
    let related = count("related")
    if count("submitted") > 0 { return ("\(searched)，添加了 \(count("submitted")) 个下载", []) }
    if related == 0 { return (searched + "，没有找到资源", reasonNotes) }
    if count("qualified") > 0 { return ("\(searched)，找到 \(related) 个资源，没有添加下载", reasonNotes) }
    return ("\(searched)，找到 \(related) 个资源，都不合适", rejectionNotes)
  }

  /// 找到过、但一个都不合适的资源数；不是这种结果时为空。
  var unsuitableCount: Int? {
    guard count("submitted") == 0, count("qualified") == 0, count("related") > 0,
      ["empty", "completed", "not_submitted"].contains(status)
    else { return nil }
    return count("related")
  }

  fileprivate var reasonNotes: [String] { reason.map { [$0] } ?? [] }

  /// 「匹配到 12 个相关资源，均未通过过滤条件：不符合优先级过滤规则（8）；…（4）」拆成每个原因一行。
  /// 格式对不上时原样显示。
  fileprivate var rejectionNotes: [String] {
    guard let reason else { return [] }
    guard let separator = reason.range(of: "过滤条件：") else { return [reason] }
    return reason[separator.upperBound...].split(separator: "；").map { part in
      guard let match = part.wholeMatch(of: #/(.+)（(\d+)）/#) else { return String(part) }
      return "\(match.output.1) \(match.output.2) 个"
    }
  }
}
