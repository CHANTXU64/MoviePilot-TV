// 回看地址的两种拼法、占位符替换和可回看的时间范围改自 Plozz：Sources/CoreNetworking/M3UReplayTemplate.swift、
// Sources/CoreModels/LiveTVReplayAvailability.swift
// https://github.com/brandomoore/Plozz
// Copyright (c) 2026 Brandon Moore
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 增加国内列表的 `${(b)yyyyMMddHHmmss}`、`${(e)yyyyMMddHHmmss}`，以及 `shift` 拼法和 `{lutc}`。
// - 没写天数时按 7 天；回看地址可以不在直播地址那台服务器上。
// - 增加由服务器提供回看的频道。

import Foundation

/// 频道能回看多久以前的节目。播放列表还写了回看地址的拼法，把节目的起止时间填进去就能看。
nonisolated struct LiveTVReplay: Codable, Hashable, Sendable {
  private enum Mode: String, Codable {
    /// 模板是完整的地址。
    case `default`
    /// 模板接在直播地址后面。
    case append
    /// 没有模板，地址由来源自己拼。
    case server
  }

  static let maximumDays = 7

  private let mode: Mode
  private let template: String
  let days: Int

  /// `attributes` 是频道行的属性，频道没写的用文件头那一行的。不支持回看，或者有认不出的占位符时返回 nil。
  init?(attributes: [String: String]) {
    let source = attributes["catchup-source"] ?? ""
    switch (attributes["catchup"] ?? attributes["catchup-type"])?.lowercased() {
    case "default": (mode, template) = (source.hasPrefix("?") || source.hasPrefix("&") ? .append : .default, source)
    case "append": (mode, template) = (.append, source)
    case "shift", "timeshift": (mode, template) = (.append, "?utc={utc}&lutc={lutc}")
    default: return nil
    }
    days = min(Self.maximumDays, attributes["catchup-days"].flatMap(Int.init) ?? Self.maximumDays)
    // 一个时间都没有的模板填出来永远是同一个地址，不是回看。
    guard days > 0, let sample = Self.fill(template, start: .distantPast, end: .now, now: .now), sample != template
    else { return nil }
  }

  /// 服务器提供的回看。没给天数时和播放列表一样按最长的算。
  init(serverDays: Int?) {
    (mode, template) = (.server, "")
    days = serverDays.flatMap { $0 > 0 ? min(Self.maximumDays, $0) : nil } ?? Self.maximumDays
  }

  /// 由服务器提供。播过的节目不在节目单里，打开回看时再向它要。
  var isFromServer: Bool { mode == .server }

  /// 已经开始、还在保留天数内的节目。
  func covers(_ program: LiveTVProgram, at now: Date) -> Bool {
    program.start < now && now.timeIntervalSince(program.start) <= Double(days) * 86400
  }

  /// 正在播的节目只能看到现在。
  func url(for program: LiveTVProgram, liveURL: URL, now: Date = Date()) -> URL? {
    guard !isFromServer, covers(program, at: now),
      let text = Self.fill(template, start: program.start, end: min(program.end, now), now: now)
    else { return nil }
    guard mode == .append else { return URL(string: text, relativeTo: liveURL)?.absoluteURL }
    let live = liveURL.absoluteString
    guard text.hasPrefix("?") || text.hasPrefix("&") else { return URL(string: live + text) }
    let separator = !live.contains("?") ? "?" : live.hasSuffix("?") || live.hasSuffix("&") ? "" : "&"
    return URL(string: live + separator + text.dropFirst())
  }

  // MARK: 占位符

  /// 占位符写成 `{utc}` 或 `${utc}`。
  private static func fill(_ template: String, start: Date, end: Date, now: Date) -> String? {
    var result = "", rest = template[...]
    while let open = rest.firstIndex(of: "{") {
      guard let close = rest[open...].firstIndex(of: "}"),
        let value = value(of: rest[rest.index(after: open)..<close], start: start, end: end, now: now)
      else { return nil }
      result += rest[..<open]
      if result.last == "$" { result.removeLast() }
      result += value
      rest = rest[rest.index(after: close)...]
    }
    return result + rest
  }

  private static func value(of name: Substring, start: Date, end: Date, now: Date) -> String? {
    func seconds(_ date: Date) -> String { String(Int(date.timeIntervalSince1970)) }
    switch name {
    case "utc", "start": return seconds(start)
    case "utcend", "end": return seconds(end)
    case "lutc", "now", "timestamp": return seconds(now)
    case "duration": return String(Int(end.timeIntervalSince(start)))
    default:
      guard name.hasPrefix("(b)") || name.hasPrefix("(e)") else { return nil }
      let parts = name.dropFirst(3).split(separator: "|")
      guard let format = parts.first else { return nil }
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      // 只有国内的列表这样写，不带 `|UTC` 的都是北京时间，和 Apple TV 在哪个时区无关。
      formatter.timeZone = parts.dropFirst().last?.uppercased() == "UTC" ? .gmt : TimeZone(identifier: "Asia/Shanghai")
      formatter.dateFormat = String(format)
      return formatter.string(from: name.hasPrefix("(b)") ? start : end)
    }
  }
}

nonisolated extension LiveTVChannel {
  /// 第一条能回看的线路。
  var replay: (rule: LiveTVReplay, url: URL, headers: [String: String])? {
    for stream in streams {
      if let rule = stream.replay, let url = stream.url { return (rule, url, stream.headers) }
    }
    return nil
  }
}
