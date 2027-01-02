import Foundation

nonisolated struct LiveTVGuide: Sendable {
  var channels: [LiveTVGuideChannel] = []
  /// 节目单频道编号 → 按开始时间排好的节目。
  var programs: [String: [LiveTVProgram]] = [:]
}

/// 边读边解析 XMLTV 节目单。完整节目单有几十万条，只留用得上的频道和时间范围。
nonisolated final class XMLTVGuideParser: NSObject, XMLParserDelegate {
  private struct Draft {
    let channel: String
    let start: Date
    let end: Date?
    var title = ""
    var titleIsChinese = false
    var subtitle = ""
    var overview = ""
    var category = ""
  }

  private let window: Range<Date>
  private let wants: (LiveTVGuideChannel) -> Bool

  private var channels: [LiveTVGuideChannel] = []
  private var decisions: [String: Bool] = [:]
  private var drafts: [String: [Draft]] = [:]
  // 节目单可能乱序。两端各保留一个相邻开播点，用来补足没有 stop 的节目。
  private var previous: [String: Draft] = [:]
  private var following: [String: Date] = [:]

  private var channelID: String?
  private var channelNames: [String] = []
  private var draft: Draft?
  private var textIsChinese = false
  private var text = ""
  private var collectsText = false

  private init(window: Range<Date>, wants: @escaping (LiveTVGuideChannel) -> Bool) {
    self.window = window
    self.wants = wants
  }

  static func parse(
    contentsOf url: URL, window: Range<Date>, wants: @escaping (LiveTVGuideChannel) -> Bool
  ) throws -> LiveTVGuide {
    guard let stream = InputStream(url: url) else { throw LiveTVSourceError.unreadableGuide }
    let handler = XMLTVGuideParser(window: window, wants: wants)
    let parser = XMLParser(stream: stream)
    parser.delegate = handler
    let succeeded = parser.parse()
    try Task.checkCancellation()
    // 有的节目单中途夹着没转义的符号。前面读到的照样能用，一条都没有才算读不出来。
    let guide = handler.result()
    guard succeeded || guide.programs.values.contains(where: { !$0.isEmpty }) else { throw LiveTVSourceError.unreadableGuide }
    return guide
  }

  private func result() -> LiveTVGuide {
    for (channel, first) in previous where first.end == nil && !first.title.isEmpty {
      drafts[channel, default: []].append(first)
    }
    let programs = drafts.mapValues { drafts in
      let sorted = drafts.sorted { $0.start < $1.start }
      return sorted.indices.compactMap { index -> LiveTVProgram? in
        let draft = sorted[index]
        // 没写结束时间的，到下一个节目开始为止。
        guard let end = draft.end ?? (index + 1 < sorted.count ? sorted[index + 1].start : following[draft.channel]),
          end > draft.start, end > window.lowerBound
        else { return nil }
        func optional(_ text: String) -> String? { text.isEmpty ? nil : text }
        return LiveTVProgram(
          title: draft.title, subtitle: optional(draft.subtitle), overview: optional(draft.overview),
          category: optional(draft.category), start: draft.start, end: end)
      }
    }
    return LiveTVGuide(channels: channels, programs: programs)
  }

  func parser(
    _ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
    attributes: [String: String] = [:]
  ) {
    switch element {
    case "channel":
      channelID = attributes["id"]
      channelNames = []
    case "programme":
      if Task.isCancelled { parser.abortParsing(); return }
      guard let channel = attributes["channel"], isWanted(channel),
        let start = attributes["start"].flatMap(Self.date)
      else { return }
      guard start < window.upperBound else {
        following[channel] = min(start, following[channel] ?? start)
        return
      }
      let end = attributes["stop"].flatMap(Self.date)
      if start < window.lowerBound {
        if start > (previous[channel]?.start ?? .distantPast) {
          previous[channel] = Draft(channel: channel, start: start, end: end)
        } else if end == nil { return }
        if let end, end <= window.lowerBound { return }
      }
      draft = Draft(channel: channel, start: start, end: end)
    case "display-name" where channelID != nil, "title" where draft != nil, "sub-title" where draft != nil,
      "desc" where draft != nil, "category" where draft != nil:
      collectsText = true
      text = ""
      textIsChinese = attributes["lang"]?.lowercased().hasPrefix("zh") == true
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    if collectsText { text += string }
  }

  func parser(
    _ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?
  ) {
    let value = collectsText ? text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    switch element {
    case "display-name":
      if !value.isEmpty { channelNames.append(value) }
    case "channel":
      if let id = channelID {
        let channel = LiveTVGuideChannel(id: id, names: channelNames)
        let isWanted = wants(channel)
        decisions[id] = isWanted
        if isWanted { channels.append(channel) }
      }
      channelID = nil
    case "title":
      // 同一个节目写了几种语言时用中文的。
      if !value.isEmpty, draft?.title.isEmpty == true || (textIsChinese && draft?.titleIsChinese == false) {
        draft?.title = value
        draft?.titleIsChinese = textIsChinese
      }
    case "sub-title":
      if draft?.subtitle.isEmpty == true { draft?.subtitle = value }
    case "desc":
      if draft?.overview.isEmpty == true { draft?.overview = value }
    case "category":
      if draft?.category.isEmpty == true { draft?.category = value }
    case "programme":
      if let draft, !draft.title.isEmpty {
        if draft.start < window.lowerBound && draft.end == nil {
          previous[draft.channel] = draft
        } else {
          drafts[draft.channel, default: []].append(draft)
        }
      }
      draft = nil
    default:
      break
    }
    collectsText = false
  }

  /// 有的节目单不写频道列表，这时把编号当名字认。
  private func isWanted(_ id: String) -> Bool {
    if let decision = decisions[id] { return decision }
    let channel = LiveTVGuideChannel(id: id, names: [])
    let isWanted = wants(channel)
    decisions[id] = isWanted
    if isWanted { channels.append(channel) }
    return isWanted
  }

  /// 媒体服务器给的 `2026-12-18T00:00:00.0000000Z`、`2026-12-18T00:00:00+08:00`。
  static func isoDate(_ text: String) -> Date? {
    let zone = text.dropFirst(19).drop { $0 == "." || $0.isNumber }
    return date(text.prefix(19).filter(\.isNumber) + " " + zone)
  }

  /// `20261218000000 +0800`；时区没写时按 XMLTV 规定算 UTC。几十万条时间用 DateFormatter 太慢，直接算。
  static func date(_ text: String) -> Date? {
    let bytes = Array(text.utf8)
    let digits = bytes.prefix { (48...57).contains($0) }.map { Int($0) - 48 }
    guard digits.count == 12 || digits.count == 14 else { return nil }
    func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
    let year = number(0..<4), month = number(4..<6), day = number(6..<8)
    let hour = number(8..<10), minute = number(10..<12), second = digits.count >= 14 ? number(12..<14) : 0
    guard year > 0, (1...12).contains(month), hour < 24, minute < 60, second < 60 else { return nil }
    let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
    let monthLengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard (1...monthLengths[month - 1]).contains(day) else { return nil }

    var offset = 0
    if let sign = bytes.dropFirst(digits.count).firstIndex(where: { $0 == 43 || $0 == 45 }) {
      let zone = bytes[(sign + 1)...].filter { (48...57).contains($0) }.map { Int($0) - 48 }
      guard zone.count == 2 || zone.count == 4 else { return nil }
      let hours = zone[0] * 10 + zone[1], minutes = zone.count == 4 ? zone[2] * 10 + zone[3] : 0
      guard hours < 24, minutes < 60 else { return nil }
      offset = (hours * 60 + minutes) * (bytes[sign] == 45 ? -60 : 60)
    }

    // 公历日期换算成 1970-01-01 起的天数（Howard Hinnant 的 days_from_civil）。
    let shiftedYear = month <= 2 ? year - 1 : year
    let era = shiftedYear / 400
    let yearOfEra = shiftedYear - era * 400
    let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    return Date(timeIntervalSince1970: TimeInterval(
      days * 86400 + hour * 3600 + minute * 60 + second - offset))
  }
}
