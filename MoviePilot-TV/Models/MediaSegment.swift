//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/MediaPlayerManager/MediaSegment.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：按实际播放文件的服务器标记或具名章节确定片头区间和片尾起点。
//

import Foundation

nonisolated enum PlaybackSkipMode: String, CaseIterable, Codable {
  case off, manual, afterFirst

  var title: String {
    switch self {
    case .off: "关闭"
    case .manual: "手动"
    case .afterFirst: "首集手动、后续自动"
    }
  }
}

nonisolated enum PlaybackSkipKind: Hashable, CaseIterable {
  case intro, credits

  var preference: AccountPreferenceID {
    self == .intro ? .skipIntro : .playNextAtCredits
  }

  var settingTitle: String { self == .intro ? "跳过片头预设" : "片尾播放下一集预设" }
  var actionTitle: String { self == .intro ? "跳过片头" : "播放下一集" }

  @MainActor func mode(in account: AccountDataScope) -> PlaybackSkipMode {
    guard account.hasPreferenceAccount else { return .manual }
    guard let value = account.string(for: preference), value != "automatic" else {
      return self == .intro ? .afterFirst : .manual
    }
    return PlaybackSkipMode(rawValue: value) ?? .manual
  }
}

/// 使用当前文件时间。片尾只有起点，切集不依赖当前文件是否支持跳转。
nonisolated enum MediaSegment: Equatable {
  case intro(start: Double, end: Double)
  case credits(start: Double)

  var kind: PlaybackSkipKind {
    switch self {
    case .intro: .intro
    case .credits: .credits
    }
  }

  var start: Double {
    switch self {
    case .intro(let start, _), .credits(let start): start
    }
  }

  func contains(_ seconds: Double, duration: Double) -> Bool {
    guard seconds >= start, seconds < duration else { return false }
    switch self {
    case .intro(_, let end): return seconds < end && end < duration
    case .credits: return start >= duration / 2
    }
  }

  /// 片头的提示和落点均提前两秒，片尾沿用原始起点。
  private static let introLead: Double = 2

  /// 保留片头末尾两秒，避免解码落点稍晚时错过剧名和正片开头。
  var introSkipTarget: Double? {
    guard case .intro(_, let end) = self else { return nil }
    return end - Self.introLead
  }

  func offersAction(at seconds: Double, duration: Double) -> Bool {
    guard let target = introSkipTarget else { return contains(seconds, duration: duration) }
    return seconds >= max(0, start - Self.introLead) && target > start && seconds < target
      && contains(max(seconds, start), duration: duration)
  }

  /// 只解析当前文件的服务器数据，展示用的等分章节不参与识别。
  static func resolve(source: ServerMediaSource, duration: Double) -> [Self] {
    guard duration.isFinite, duration > 0 else { return [] }
    var intros = Set<Range<Double>>()
    var credits: Double?
    for marker in source.markers {
      let start = marker.startSeconds
      guard start >= 0, start < duration else { continue }
      switch marker.kind {
      case .intro:
        if let end = marker.endSeconds, end - introLead > start, end < duration { intros.insert(start..<end) }
      case .credits:
        if start >= duration / 2 { credits = min(credits ?? start, start) }
      }
    }
    let markedIntro = intros.count == 1
    let markedCredits = credits != nil
    if !markedIntro || !markedCredits {
      let named = namedChapters(source.chapters, duration: duration)
      if !markedIntro { intros = named.intros }
      if !markedCredits { credits = named.credits }
    }
    var intro = intros.count == 1 ? intros.first : nil
    if let end = intro?.upperBound, let start = credits, end > start {
      if !markedIntro || markedCredits { intro = nil }
      if !markedCredits || markedIntro { credits = nil }
    }
    var result: [Self] = []
    if let intro { result.append(.intro(start: intro.lowerBound, end: intro.upperBound)) }
    if let credits { result.append(.credits(start: credits)) }
    return result
  }

  private static let openings: Set<String> = [
    "op", "intro", "opening", "opening theme", "opening credits", "片头", "片头曲", "オープニング",
  ]
  private static let endings: Set<String> = [
    "ed", "outro", "ending", "ending theme", "credits", "end credits", "creditsstart", "credits start",
    "片尾", "片尾曲", "エンディング",
  ]

  private enum ChapterRole: Hashable {
    case opening, introStart, introEnd, credits, unnamed, other(String)

    /// 普通标题不与插件标记冲突，OP 和明确的片头起点也可以重合。
    func isCompatible(with marker: Self) -> Bool {
      switch self {
      case .other, .unnamed: true
      case .opening: marker == .introStart
      default: self == marker
      }
    }
  }

  private static func normalizedName(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let name = raw.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
      .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
      .replacing(/\s+/, with: " ")
      .replacing(/^\d+(?:\s*[-.:\]\)]\s*|\s+)/, with: "")
    // MP 不保留 MarkerType。空名、时间码、自动分章都不能证明前一个 Intro 在这里结束。
    guard name.contains(where: \.isLetter),
      name.wholeMatch(of: /(?:chapter|章节|章節)[\s#._-]*\d*/) == nil,
      name.wholeMatch(of: /第\s*\d+\s*[章节節]/) == nil else { return nil }
    return name
  }

  private static let strmAssistantRoles: [String: ChapterRole] = [
    "introstart#sa": .introStart, "introend#sa": .introEnd, "creditsstart#sa": .credits,
  ]

  /// 章节导航与跳过识别共用同一组完整名称，普通标题可以包含 #SA。
  static func isStrmAssistantMarker(_ chapter: ServerChapter) -> Bool {
    guard let raw = chapter.name, raw.contains("#") || raw.contains("＃"),
      let name = normalizedName(raw) else { return false }
    return strmAssistantRoles[name] != nil
  }

  private static func ordinaryRole(_ name: String) -> ChapterRole {
    let base = name.replacing(/\s*\d+$/, with: "")
    if openings.contains(base) { return .opening }
    if endings.contains(base) { return .credits }
    if name == "introstart" || name == "intro start" { return .introStart }
    if name == "introend" || name == "intro end" { return .introEnd }
    return .other(name)
  }

  private static func mergedRole(_ roles: Set<ChapterRole>) -> ChapterRole? {
    var roles = roles
    roles.remove(.unnamed)
    if roles.contains(.introStart) { roles.remove(.opening) }
    if roles.count == 2, roles.remove(.introEnd) != nil {
      guard case .other = roles.first else { return nil }
      return .introEnd
    }
    return roles.count == 1 ? roles.first : nil
  }

  /// 每个来源只与自身的上一个起点配对。普通 OP 可以用下一章定位终点，明确的起点必须有明确终点。
  private struct ChapterCandidates {
    private(set) var intros = Set<Range<Double>>()
    private(set) var credits: Double?
    private var intro: (start: Double, role: ChapterRole)?

    mutating func read(_ role: ChapterRole?, at time: Double, duration: Double) {
      let previous = intro
      intro = nil
      let role = role ?? .unnamed
      switch role {
      case .opening, .introStart:
        intro = (time, role)
      case .credits:
        if time >= duration / 2, credits == nil { credits = time }
      case .unnamed: break
      case .introEnd, .other:
        guard let previous, previous.role == .opening || role == .introEnd,
          time <= duration / 2, (5...300).contains(time - previous.start) else { return }
        intros.insert(previous.start..<time)
      }
    }
  }

  private static func namedChapters(
    _ chapters: [ServerChapter], duration: Double
  ) -> (intros: Set<Range<Double>>, credits: Double?) {
    let groups = Dictionary(grouping: chapters.filter { $0.startSeconds >= 0 && $0.startSeconds < duration },
      by: \.startSeconds)
    var assistant = ChapterCandidates()
    var ordinary = ChapterCandidates()
    for time in groups.keys.sorted() {
      var markers = Set<ChapterRole>()
      var names = Set<ChapterRole>()
      for chapter in groups[time] ?? [] {
        guard let name = normalizedName(chapter.name) else {
          names.insert(.unnamed)
          continue
        }
        if let marker = strmAssistantRoles[name] {
          markers.insert(marker)
        } else {
          names.insert(ordinaryRole(name))
        }
      }

      // MP 将 StrmAssistant 标记和原文件章节混排。同一时刻角色互斥时放弃该点，其余时间独立配对。
      if let marker = markers.first {
        guard markers.count == 1, names.allSatisfy({ $0.isCompatible(with: marker) }) else {
          assistant.read(nil, at: time, duration: duration)
          ordinary.read(nil, at: time, duration: duration)
          continue
        }
        if marker != .credits || time >= duration / 2 {
          assistant.read(marker, at: time, duration: duration)
        }
        if names.isEmpty { continue }
      }
      ordinary.read(mergedRole(names), at: time, duration: duration)
    }
    return (assistant.intros.count == 1 ? assistant.intros : ordinary.intros, assistant.credits ?? ordinary.credits)
  }
}
