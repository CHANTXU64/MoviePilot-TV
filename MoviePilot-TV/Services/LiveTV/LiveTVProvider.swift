// 接口的分法（读频道、读节目单、开流后用完归还）改自 Plozz：Sources/CoreModels/ServerLiveTVProvider.swift
// https://github.com/brandomoore/Plozz
// Copyright (c) 2026 Brandon Moore
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 自己填的播放列表和媒体服务器用同一个接口；去掉缓存、预热、权限探测等 Plozz 自己的流程。
// - 增加录制。

import Foundation

/// 一种直播来源。直播页和播放器只认这个接口，不关心频道是从播放列表还是从媒体服务器来的。
@MainActor
protocol LiveTVProvider {
  /// 频道跟着 MoviePilot 账号走。换账号要重新读，也不存到本地，免得下一个人看到。
  var isAccountBound: Bool { get }
  /// 不能录制时为 nil。
  var recorder: (any LiveTVRecorder)? { get }

  func channels() async throws -> LiveTVPlaylist
  /// 频道 → 节目，按开始时间排好。没有节目单可读时返回 nil。
  func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]?
  /// 打开一条线路。服务器可能为它占着调谐器，用完要 `close`；取消时由实现自己归还。
  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease
  /// 由服务器提供回看的频道，播过的和正在播的节目，按开始时间排好。
  func replayPrograms(on channel: LiveTVChannel, now: Date) async throws -> [LiveTVProgram]
  /// 打开能回看的频道播过的节目，交给点播播放器。
  func openReplay(of program: LiveTVProgram, on channel: LiveTVChannel, id: String) throws -> LiveTVFile
}

extension LiveTVProvider {
  var isAccountBound: Bool { false }
  var recorder: (any LiveTVRecorder)? { nil }
  func replayPrograms(on channel: LiveTVChannel, now: Date) async throws -> [LiveTVProgram] { [] }
  func openReplay(of program: LiveTVProgram, on channel: LiveTVChannel, id: String) throws -> LiveTVFile {
    try .replay(of: program, on: channel, id: id)
  }
}

nonisolated enum LiveTVGuideWindow {
  /// 节目单页面能看到两天后。多留几个小时，到下次更新之前往后翻不会缺一截。
  /// 能回看的频道，播过的节目要留够回看的天数。
  static func range(at now: Date, replayDays: Int = 0) -> Range<Date> {
    now.addingTimeInterval(replayDays > 0 ? Double(-replayDays) * 86400 : -2 * 3600)..<now.addingTimeInterval(LiveGuideAxis.span + 8 * 3600)
  }
}

/// 打开的一路直播，直接交给播放器。
nonisolated struct LiveTVLease: Sendable {
  let url: URL
  var headers: [String: String] = [:]
  /// 告诉服务器不看了。播放列表里的地址没有这一步。
  var onClose: (@Sendable () async -> Void)?

  /// 换台时常常在已经取消的任务里归还，请求要放到自己的任务里才发得出去。
  func close() async {
    guard let onClose else { return }
    await Task { await onClose() }.value
  }
}

// MARK: - 录制

/// 能录制的直播服务器。录制在服务器上进行，Apple TV 只负责预约和查看。
@MainActor
protocol LiveTVRecorder: Sendable {
  /// 预约的、正在录的和录好的，不分先后。
  func recordings() async throws -> [LiveTVRecording]
  /// 正在生效的「录整部剧」。
  func seriesRules() async throws -> [LiveTVSeriesRule]

  /// 录这一个节目，已经开播的从现在录起。
  func record(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws
  /// 录这部剧以后在这个频道播出的每一集。
  func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws

  /// 打开录好的节目，交给点播播放器。
  func open(_ recording: LiveTVRecording) async throws -> LiveTVFile

  /// 取消预约，或停止正在录的。已经录下的部分保留。
  func cancel(_ recording: LiveTVRecording) async throws
  /// 删除录好的文件。
  func delete(_ recording: LiveTVRecording) async throws
  /// 不再录这部剧，已经录好的保留。
  func cancelSeries(_ rule: LiveTVSeriesRule) async throws
}

nonisolated struct LiveTVRecording: Hashable, Identifiable, Sendable {
  enum Status: Hashable, Sendable {
    case scheduled, recording, processing, completed
    /// 没有录成，或只录到一部分。
    case failed
  }

  /// 服务器上的编号。没录完的是预约的编号，录好的是文件的编号。
  let id: String
  var status: Status
  let title: String
  let subtitle: String?
  let overview: String?
  let channelID: String?
  let channelName: String?
  let start: Date?
  let end: Date?
  /// 当前账号看到了哪里（0…1）。没有能接着看的位置时为 nil。
  var watchedFraction: Double? = nil
  var canDelete = true
  var programID: String? = nil
  /// 节目原定的起止时间。`start`、`end` 会按服务器的设置提前和推迟。
  var programStart: Date? = nil
  var programEnd: Date? = nil

  func matchesTarget(_ other: Self) -> Bool {
    id == other.id && status == other.status && channelID == other.channelID && title == other.title
      && start == other.start && end == other.end && programID == other.programID
      && programStart == other.programStart && programEnd == other.programEnd
  }

  /// 正在录或等着录这个节目。
  func covers(_ program: LiveTVProgram, on channel: LiveTVChannel) -> Bool {
    guard status == .scheduled || status == .recording, channelID == channel.id,
      let start = programStart ?? start, let end = programEnd ?? end
    else { return false }
    if let programID, programID == program.id, start < program.end, end > program.start { return true }
    // 更新节目单后编号可能会变，再按时间和名字认。手工预约可能跨越多个节目，起止都要对得上。
    guard abs(start.timeIntervalSince(program.start)) <= 300, abs(end.timeIntervalSince(program.end)) <= 300,
      title.nilIfBlank == nil || title == program.title else { return false }
    let middle = program.start.addingTimeInterval(program.end.timeIntervalSince(program.start) / 2)
    return start <= middle && middle < end
  }
}

/// 交给点播播放器的一个文件。
struct LiveTVFile {
  let connection: any MediaServerConnection
  let item: ServerMediaItem
}

nonisolated struct LiveTVSeriesRule: Hashable, Identifiable, Sendable {
  let id: String
  let title: String
  /// 只录这个频道；nil 表示不限频道。
  let channelID: String?
}
