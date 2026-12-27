// 读频道、分批读节目单、开流后用完归还的做法改自 Plozz：Sources/ProviderJellyfin/JellyfinLiveTV.swift
// https://github.com/brandomoore/Plozz
// Copyright (c) 2026 Brandon Moore
// 预约录制改自 Sodalite：Sodalite/Services/Jellyfin/JellyfinLiveTvService.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 两者都按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 用当前 MoviePilot 账号的 Emby 连接，不请求转码。
// - 直播源是 m3u8 时直接从直播源播放；录整部剧改成按剧名匹配。

import Foundation

/// 当前账号到这台 Emby 的连接。
@MainActor
protocol EmbyLiveTVAccess {
  /// `body` 只能是读取：地址变了会换地址重做一次。
  func withConnection<T>(_ body: (EmbyServerConnection) async throws -> T) async throws -> T
}

extension EmbyLiveTVAccess {
  func read<T>(
    _ operation: MediaServerError.Operation, _ body: (EmbyServerConnection) async throws -> T
  ) async throws -> T {
    try await withConnection { connection in
      try connection.validateForReading()
      let result = try await EmbyServerConnection.perform(operation, on: connection.serverName) {
        try await body(connection)
      }
      try connection.validateForReading()
      return result
    }
  }
}

/// 应用里实际使用的连接，每次都取当前登录账号的。
@MainActor
struct AccountEmbyLiveTVAccess: EmbyLiveTVAccess {
  let manager: SessionManager
  let serverName: String

  func withConnection<T>(_ body: (EmbyServerConnection) async throws -> T) async throws -> T {
    try await manager.current.sessionScope.playbackCoordinator.withLiveTVConnection(named: serverName, body)
  }
}

@MainActor
struct EmbyLiveTVProvider: LiveTVProvider {
  let access: any EmbyLiveTVAccess

  var isAccountBound: Bool { true }
  var recorder: (any LiveTVRecorder)? { EmbyLiveTVRecorder(access: access) }

  func channels() async throws -> LiveTVPlaylist {
    let channels = try await access.read(.readLiveTV) { connection in
      let client = connection.client
      guard try await client.liveTVPermissions(userID: connection.userID).canWatch else {
        throw LiveTVSourceError.server("当前 Emby 用户没有观看直播的权限")
      }
      return try await client.liveTVItems(
        "Channels",
        query: [
          "UserId": connection.userID, "Fields": "Tags", "SortBy": "DefaultChannelOrder", "EnableUserData": "false",
        ]
      ).map { item in
        LiveTVChannel(
          id: item.id, name: item.name ?? "", groups: (item.tags ?? []).compactMap { $0.name?.nilIfBlank },
          logo: item.imageTags?["Primary"].flatMap { client.imageURL(itemID: item.id, type: "Primary", tag: $0) },
          guideID: nil, guideName: nil, streams: [LiveTVStream(url: nil, label: nil, headers: [:])])
      }
    }
    guard !channels.isEmpty else {
      // 没有 Emby Premiere 时服务器也回正常的空列表，不说原因。
      throw LiveTVSourceError.server("Emby 里没有频道。请检查 Emby 的直播设置，直播和录制需要 Emby Premiere")
    }
    return LiveTVPlaylist(channels: channels, guideURLs: [])
  }

  func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]? {
    let window = LiveTVGuideWindow.range(at: now)
    let ids = playlist.channels.map(\.id)
    let items = try await access.read(.readLiveTV) { connection in
      var items: [EmbyLiveTVItem] = []
      // 频道编号都写在地址里，分批免得地址太长。
      for start in stride(from: 0, to: ids.count, by: 80) {
        items += try await connection.client.liveTVItems(
          "Programs",
          query: [
            "UserId": connection.userID, "ChannelIds": ids[start..<min(ids.count, start + 80)].joined(separator: ","),
            // 按有没有重叠来取，正在播的也在内。
            "MinEndDate": window.lowerBound.ISO8601Format(), "MaxStartDate": window.upperBound.ISO8601Format(),
            "SortBy": "StartDate", "Fields": "Overview,Genres", "EnableUserData": "false",
          ])
      }
      return items
    }
    return await Self.programs(from: items)
  }

  @concurrent
  private nonisolated static func programs(from items: [EmbyLiveTVItem]) async -> [String: [LiveTVProgram]] {
    var result: [String: [LiveTVProgram]] = [:]
    for item in items {
      guard let channel = item.channelID, let title = item.name?.nilIfBlank,
        let start = item.startDate.flatMap(XMLTVGuideParser.isoDate),
        let end = item.endDate.flatMap(XMLTVGuideParser.isoDate), end > start
      else { continue }
      result[channel, default: []].append(LiveTVProgram(
        id: item.id, title: title, subtitle: item.episodeTitle?.nilIfBlank, overview: item.overview?.nilIfBlank,
        category: item.genres?.first, start: start, end: end))
    }
    return result.mapValues { $0.sorted { $0.start < $1.start } }
  }

  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
    let (connection, info) = try await access.read(.openLiveTV) { connection in
      (connection, try await connection.client.liveTVPlaybackInfo(channelID: channel.id, userID: connection.userID))
    }
    let client = connection.client
    if info.errorCode == "NotAllowed" { throw LiveTVSourceError.server("当前 Emby 用户没有观看直播的权限") }
    guard var source = info.sources?.first else { throw Self.unplayable }

    if source.requiresOpening == true, source.liveStreamID == nil {
      guard let token = source.openToken else { throw Self.unplayable }
      try Task.checkCancellation()
      // 中途取消会丢掉服务器给的编号，调谐器就一直占着。等它打开，再马上归还。
      let opening = Task {
        try await EmbyServerConnection.perform(.openLiveTV, on: connection.serverName) {
          try await client.openLiveStream(
            channelID: channel.id, userID: connection.userID, openToken: token, playSessionID: info.playSessionID)
        }
      }
      source = try await opening.value
    }

    // m3u8 直接从直播源播放，Emby 的密钥不能交给对方。
    var lease = LiveTVLease(
      url: try source.playlistURL ?? client.liveStreamURL(channelID: channel.id, source: source),
      headers: source.playlistURL == nil ? client.streamHeaders : source.headers ?? [:])
    if let id = source.liveStreamID {
      lease.onClose = {
        do { try await client.closeLiveStream(id: id) } catch { Logger.warning("[直播] Emby 频道没有归还：\(error)") }
      }
    }
    do {
      try Task.checkCancellation()
      guard source.supportsDirectPlay == true || source.supportsDirectStream == true else { throw Self.unplayable }
      return lease
    } catch {
      await lease.close()
      throw error
    }
  }

  private static let unplayable = LiveTVSourceError.server("Emby 没有提供能直接播放的地址")
}

// MARK: - 录制

@MainActor
struct EmbyLiveTVRecorder: LiveTVRecorder {
  let access: any EmbyLiveTVAccess

  func recordings() async throws -> [LiveTVRecording] {
    try await access.read(.readLiveTV) { connection in
      let timers = try await connection.client.liveTVItems("Timers")
      let files = try await connection.client.liveTVItems(
        "Recordings",
        query: [
          "UserId": connection.userID, "Fields": "Overview,DateCreated",
          "EnableUserData": connection.usesUserData ? "true" : "false",
        ])
      return timers.compactMap { item in
        Self.status(ofTimer: item.status).map { Self.recording(item, status: $0) }
      } + files.filter { $0.status != "InProgress" }.map { Self.recording($0, status: .completed) }
    }
  }

  /// 录完的看录像文件，取消的不用显示。
  private static func status(ofTimer status: String?) -> LiveTVRecording.Status? {
    switch status {
    case "InProgress": .recording
    case "Completed", "Cancelled": nil
    case "Error", "ConflictedNotOk": .failed
    default: .scheduled
    }
  }

  private static func recording(_ item: EmbyLiveTVItem, status: LiveTVRecording.Status) -> LiveTVRecording {
    LiveTVRecording(
      id: item.id, status: status, title: item.name ?? "", subtitle: item.episodeTitle?.nilIfBlank,
      overview: item.overview?.nilIfBlank, channelID: item.channelID, channelName: item.channelName,
      start: (item.startDate ?? item.dateCreated).flatMap(XMLTVGuideParser.isoDate),
      end: item.endDate.flatMap(XMLTVGuideParser.isoDate),
      watchedFraction: PlaybackResumePolicy.progressFraction(
        positionSeconds: EmbyTicks.seconds(item.userData?.positionTicks ?? 0),
        durationSeconds: item.runTimeTicks.map(EmbyTicks.seconds)))
  }

  func seriesRules() async throws -> [LiveTVSeriesRule] {
    try await access.read(.readLiveTV) { try await $0.client.liveTVItems("SeriesTimers") }.map { item in
      LiveTVSeriesRule(
        id: item.id, title: item.name ?? "",
        channelID: item.recordsAnyChannel == true ? nil : item.channelIDs?.first ?? item.channelID)
    }
  }

  func record(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    if try await recordings().contains(where: { $0.covers(program, on: channel) }) { return }
    try await change(preparing: { try await Self.defaults(for: program, $0) }) { connection, defaults in
      try await connection.client.createTimer(defaults, series: false)
    }
  }

  func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    let title = LiveTVSeriesTitle.name(in: program.title)
    if try await seriesRules().contains(where: { $0.title == title && $0.channelID == channel.id }) { return }
    try await change(preparing: { try await Self.defaults(for: program, $0) }) { connection, defaults in
      let rule: [String: JSONValue] = [
        "Name": .string(title), "TimerType": .string("Keyword"),
        "Keywords": .array([.object(["KeywordType": .string("Name"), "Keyword": .string(title)])]),
        "ChannelId": .null, "ChannelIds": .array([.string(channel.id)]), "RecordAnyChannel": .bool(false),
        "RecordAnyTime": .bool(true),
        // 节目单不写是不是首播、第几集，开着这两项会一集都不录。
        "RecordNewOnly": .bool(false), "SkipEpisodesInLibrary": .bool(false),
      ]
      try await connection.client.createTimer(defaults.merging(rule) { _, new in new }, series: true)
    }
  }

  func open(_ recording: LiveTVRecording) async throws -> LiveTVRecordingFile {
    try await access.read(.readItem) { connection in
      guard let item = try await connection.item(id: recording.id, timeout: nil) else { throw LiveTVSourceError.notFound }
      return LiveTVRecordingFile(connection: connection, item: item.kind == .other ? Self.video(item) : item)
    }
  }

  /// 节目单没写明是电影还是剧集的录像，在 Emby 里是没有分类的普通视频，当作一部单独的影片播放。
  private static func video(_ item: ServerMediaItem) -> ServerMediaItem {
    ServerMediaItem(
      id: item.id, kind: .movie, name: item.name, runtimeSeconds: item.runtimeSeconds,
      resumePositionSeconds: item.resumePositionSeconds, played: item.played, lastPlayedAt: item.lastPlayedAt,
      overview: item.overview, posterURL: item.posterURL, thumbnailURL: item.thumbnailURL)
  }

  func cancel(_ recording: LiveTVRecording) async throws {
    try await remove { try await $0.deleteTimer(id: recording.id, series: false) }
  }

  func delete(_ recording: LiveTVRecording) async throws {
    // 没录成的只有预约，没有文件。
    guard recording.status == .completed else { return try await cancel(recording) }
    try await remove { try await $0.deleteLiveRecording(id: recording.id) }
  }

  func cancelSeries(_ rule: LiveTVSeriesRule) async throws {
    try await remove { try await $0.deleteTimer(id: rule.id, series: true) }
  }

  private static func defaults(
    for program: LiveTVProgram, _ connection: EmbyServerConnection
  ) async throws -> [String: JSONValue] {
    guard let id = program.id else { throw LiveTVSourceError.server("Emby 里没有这个节目，请更新节目单后重试") }
    return try await connection.client.timerDefaults(programID: id)
  }

  /// 已经不在了也算删掉。
  private func remove(_ body: (EmbyClient) async throws -> Void) async throws {
    try await change(preparing: { _ in }) { connection, _ in
      do { try await body(connection.client) } catch EmbyClientError.http(404) {}
    }
  }

  /// 先核对权限、读好要用的，再改。改动只发一次，不放进会重做的读取里。
  private func change<T>(
    preparing prepare: (EmbyServerConnection) async throws -> T,
    _ body: (EmbyServerConnection, T) async throws -> Void
  ) async throws {
    let (connection, prepared) = try await access.read(.changeRecording) { connection in
      guard try await connection.client.liveTVPermissions(userID: connection.userID).canRecord else {
        throw LiveTVSourceError.server("当前 Emby 用户没有管理录制的权限")
      }
      return (connection, try await prepare(connection))
    }
    do {
      try await EmbyServerConnection.perform(.changeRecording, on: connection.serverName) {
        try await body(connection, prepared)
      }
    } catch let error as MediaServerError where error.reason == .unreachable {
      throw LiveTVSourceError.unconfirmed
    }
  }
}
