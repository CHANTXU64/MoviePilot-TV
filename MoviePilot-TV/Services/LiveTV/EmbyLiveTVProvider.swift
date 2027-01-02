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

/// 配置名可以复用，已经展示的频道和录像编号只属于原服务器和用户。
@MainActor
final class AccountEmbyLiveTVAccess: EmbyLiveTVAccess {
  nonisolated deinit {}
  private let service: APIService
  private let serverName: String
  private var identity: PlaybackReportingIdentity?
  private var serverID: String?

  init(service: APIService, serverName: String) {
    self.service = service
    self.serverName = serverName
  }

  func withConnection<T>(_ body: (EmbyServerConnection) async throws -> T) async throws -> T {
    guard service.isValid else { throw CancellationError() }
    return try await service.sessionScope.playbackCoordinator.withLiveTVConnection(named: serverName) { connection in
      guard self.service.isValid else { throw CancellationError() }
      guard connection.usesUserData else { throw LiveTVSourceError.server("无法确认当前 Emby 用户，请检查账号绑定") }
      if let identity = self.identity {
        let sameServer: Bool
        if let original = self.serverID, let current = connection.serverID?.nilIfBlank {
          sameServer = original == current
        } else {
          sameServer = identity.server == connection.client.baseURL
        }
        guard sameServer, identity.userID == connection.userID else {
          throw LiveTVSourceError.server("Emby 服务器或用户已变化，请在直播源设置中重新连接")
        }
      }
      self.identity = connection.reportingIdentity
      self.serverID = self.serverID ?? connection.serverID?.nilIfBlank
      let result = try await body(connection)
      guard self.service.isValid else { throw CancellationError() }
      return result
    }
  }
}

@MainActor
final class EmbyLiveTVProvider: LiveTVProvider {
  nonisolated deinit {}

  let access: any EmbyLiveTVAccess
  private var returning: SharedAttempt<Void>?

  init(access: any EmbyLiveTVAccess) { self.access = access }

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
      guard try await connection.client.liveTVPermissions(userID: connection.userID).canWatch else {
        throw LiveTVSourceError.server("当前 Emby 用户没有观看直播的权限")
      }
      return (connection, try await connection.client.liveTVPlaybackInfo(channelID: channel.id, userID: connection.userID))
    }
    let client = connection.client
    if info.errorCode == "NotAllowed" { throw LiveTVSourceError.server("当前 Emby 用户没有观看直播的权限") }
    guard var source = info.sources?.first else { throw Self.unplayable }

    if source.requiresOpening == true, source.liveStreamID == nil {
      guard let token = source.openToken else { throw Self.unplayable }
      try await waitForPreviousTuner()
      try Task.checkCancellation()
      try connection.validateForReading()
      // 中途取消会丢掉服务器给的编号，调谐器就一直占着。等它打开，再马上归还。
      let opening = SharedAttempt<EmbyLiveTVSource> { _ in
        try await EmbyServerConnection.perform(.openLiveTV, on: connection.serverName) {
          try await client.openLiveStream(
            channelID: channel.id, userID: connection.userID, openToken: token, playSessionID: info.playSessionID)
        }
      }
      do {
        source = try await opening.value()
      } catch is CancellationError {
        // 退出或换台立即结束原调用。迟到的编号仍由原连接归还。
        returning = SharedAttempt<Void> { _ in
          if let opened = try? await opening.value(), let id = opened.liveStreamID?.nilIfBlank {
            await Self.release(id, using: client)
          }
        }
        throw CancellationError()
      }
    }

    let close: (@Sendable () async -> Void)? = source.liveStreamID?.nilIfBlank.map { id in
      { @Sendable in await Self.release(id, using: client) }
    }
    do {
      try Task.checkCancellation()
      try connection.validateForReading()
      if let url = source.upstreamURL {
        // 第三方只接收直播源指定的请求头，不带媒体服务器的认证信息。
        let headers = (source.headers ?? [:]).filter { name, _ in
          !name.lowercased().hasPrefix("x-emby-") && !["x-mediabrowser-token", "x-api-key"].contains(name.lowercased())
        }
        return LiveTVLease(url: url, headers: headers, onClose: close)
      }
      guard source.canDirectPlay else { throw Self.unplayable }
      return LiveTVLease(
        url: try client.liveStreamURL(channelID: channel.id, source: source), headers: client.streamHeaders, onClose: close)
    } catch {
      if let close { await Task { await close() }.value }
      throw error
    }
  }

  /// 优先腾出上一台的调谐器。只在下一台也需要调谐器时短暂等待，超时不取消后台归还。
  private func waitForPreviousTuner() async throws {
    guard let returning else { return }
    if returning.completion.result == nil {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await returning.value() }
        group.addTask { try await Task.sleep(for: .seconds(2)) }
        defer { group.cancelAll() }
        _ = try await group.next()
      }
    }
    if self.returning === returning { self.returning = nil }
  }

  private static func release(_ id: String, using client: EmbyClient) async {
    do { try await client.closeLiveStream(id: id) }
    catch { Logger.warning("[直播] Emby 频道没有归还：\(PlaybackLog.redacted(String(describing: error)))") }
  }

  private static let unplayable = LiveTVSourceError.server("Emby 没有提供能直接播放的地址")
}

// MARK: - 录制

@MainActor
struct EmbyLiveTVRecorder: LiveTVRecorder {
  let access: any EmbyLiveTVAccess

  // 与播放使用同一 Emby 用户，包括未绑定时的回退用户。管理权限由该用户的直播策略决定。
  static func canManage(_ connection: EmbyServerConnection, _ permissions: EmbyLiveTVPermissions) -> Bool {
    connection.usesUserData && permissions.canRecord
  }

  func recordings() async throws -> [LiveTVRecording] {
    try await access.read(.readLiveTV) { connection in
      let permissions = try await connection.client.liveTVPermissions(userID: connection.userID)
      guard permissions.canWatch else { throw LiveTVSourceError.server("当前 Emby 用户没有观看直播的权限") }
      let canManage = Self.canManage(connection, permissions)
      let timers = canManage ? try await connection.client.liveTVItems("Timers") : []
      let files = try await connection.client.liveTVItems(
        "Recordings",
        query: [
          "UserId": connection.userID, "Fields": "Overview,DateCreated",
          "EnableUserData": connection.usesUserData ? "true" : "false",
        ])
      var result = timers.compactMap { item in
        Self.status(ofTimer: item.status).map { Self.recording(item, status: $0) }
      }
      let finished = files.filter { $0.status != "InProgress" }
      if finished.isEmpty {
        do {
          let library = try await connection.client.libraryRecordings(userID: connection.userID)
          result += library.filter { $0.status != "InProgress" }.map {
            Self.recording($0, status: .completed, canDelete: false)
          }
        } catch EmbyClientError.http(404) {
          // 不支持用户视图的服务器只使用直播接口。
        }
      } else {
        result += finished.map { Self.recording($0, status: .completed, canDelete: canManage) }
      }
      return result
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

  private static func recording(_ item: EmbyLiveTVItem, status: LiveTVRecording.Status, canDelete: Bool = true) -> LiveTVRecording {
    LiveTVRecording(
      id: item.id, status: status, title: item.name ?? "", subtitle: item.episodeTitle?.nilIfBlank,
      overview: item.overview?.nilIfBlank, channelID: item.channelID, channelName: item.channelName,
      start: (item.startDate ?? item.dateCreated).flatMap(XMLTVGuideParser.isoDate),
      end: item.endDate.flatMap(XMLTVGuideParser.isoDate),
      watchedFraction: PlaybackResumePolicy.progressFraction(
        positionSeconds: EmbyTicks.seconds(item.userData?.positionTicks ?? 0),
        durationSeconds: item.runTimeTicks.map(EmbyTicks.seconds)), canDelete: canDelete, programID: item.programID)
  }

  func seriesRules() async throws -> [LiveTVSeriesRule] {
    try await access.read(.readLiveTV) { connection in
      let permissions = try await connection.client.liveTVPermissions(userID: connection.userID)
      guard Self.canManage(connection, permissions) else { return [] }
      return try await Self.rules(on: connection)
    }
  }

  private static func rules(on connection: EmbyServerConnection) async throws -> [LiveTVSeriesRule] {
    try await connection.client.liveTVItems("SeriesTimers").map { item in
      LiveTVSeriesRule(
        id: item.id, title: item.name ?? "",
        channelID: item.recordsAnyChannel == true || (item.channelIDs?.count ?? 0) > 1
          ? nil : item.channelIDs?.first ?? item.channelID)
    }
  }

  func record(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    try await change(preparing: { connection -> [String: JSONValue]? in
      let timers = try await connection.client.liveTVItems("Timers")
      if timers.contains(where: { item in
        guard let status = Self.status(ofTimer: item.status) else { return false }
        return Self.recording(item, status: status).covers(program, on: channel)
      }) { return nil }
      return try await Self.defaults(for: program, on: channel, connection)
    }) { connection, defaults in
      if let defaults { try await connection.client.createTimer(defaults, series: false) }
    }
  }

  func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    let title = LiveTVSeriesTitle.name(in: program.title)
    try await change(preparing: { connection -> [String: JSONValue]? in
      if try await Self.rules(on: connection).contains(where: { $0.title == title && $0.channelID == channel.id }) {
        return nil
      }
      return try await Self.defaults(for: program, on: channel, connection)
    }) { connection, defaults in
      guard let defaults else { return }
      let rule: [String: JSONValue] = [
        "Name": .string(title), "TimerType": .string("Keyword"),
        "Keywords": .array([.object(["KeywordType": .string("Name"), "Keyword": .string(title)])]),
        "ChannelIds": .array([.string(channel.id)]), "RecordAnyChannel": .bool(false),
        "RecordAnyTime": .bool(true),
        // 节目单不写是不是首播、第几集，开着这两项会一集都不录。
        "RecordNewOnly": .bool(false), "SkipEpisodesInLibrary": .bool(false),
      ]
      // 默认值中的单集标识会让 Emby 将关键词规则改成只匹配原节目。
      var fields = defaults.merging(rule) { _, new in new }
      for key in ["ProgramId", "SeriesId", "SeriesTimerId", "Id", "ChannelId", "ChannelName"] { fields[key] = nil }
      try await connection.client.createTimer(fields, series: true)
    }
  }

  func open(_ recording: LiveTVRecording) async throws -> LiveTVFile {
    try await access.read(.readItem) { connection in
      guard try await connection.client.liveTVPermissions(userID: connection.userID).canWatch else {
        throw LiveTVSourceError.server("当前 Emby 用户没有观看直播的权限")
      }
      guard let item = try await connection.item(id: recording.id, timeout: nil) else { throw LiveTVSourceError.notFound }
      return LiveTVFile(connection: connection, item: item)
    }
  }

  func cancel(_ recording: LiveTVRecording) async throws {
    try await remove(check: { connection in
      let timers = try await connection.client.liveTVItems("Timers")
      guard let item = timers.first(where: { $0.id == recording.id }) else { return false }
      guard let status = Self.status(ofTimer: item.status),
        Self.recording(item, status: status).matchesTarget(recording),
        status != .scheduled || (recording.start ?? .distantPast).timeIntervalSinceNow > 5
      else { throw LiveTVSourceError.recordingChanged }
      return true
    }) { try await $0.deleteTimer(id: recording.id, series: false) }
  }

  func delete(_ recording: LiveTVRecording) async throws {
    guard recording.canDelete else { throw LiveTVSourceError.server("请到 Emby 媒体库管理这份录像") }
    // 没录成的只有预约，没有文件。
    guard recording.status == .completed else { return try await cancel(recording) }
    try await remove { try await $0.deleteLiveRecording(id: recording.id) }
  }

  func cancelSeries(_ rule: LiveTVSeriesRule) async throws {
    try await remove(check: { connection in
      guard let current = try await Self.rules(on: connection).first(where: { $0.id == rule.id }) else { return false }
      guard current == rule else { throw LiveTVSourceError.recordingChanged }
      return true
    }) { try await $0.deleteTimer(id: rule.id, series: true) }
  }

  private static func defaults(
    for program: LiveTVProgram, on channel: LiveTVChannel, _ connection: EmbyServerConnection
  ) async throws -> [String: JSONValue] {
    guard let id = program.id else { throw LiveTVSourceError.server("Emby 里没有这个节目，请更新节目单后重试") }
    let fields = try await connection.client.timerDefaults(programID: id)
    guard fields["ProgramId"] == .string(id), fields["ChannelId"] == .string(channel.id) else {
      throw LiveTVSourceError.server("Emby 的节目或频道已变化，请更新节目单")
    }
    return fields
  }

  /// 已经不在了也算删掉。
  private func remove(
    check: (EmbyServerConnection) async throws -> Bool = { _ in true },
    _ body: (EmbyClient) async throws -> Void
  ) async throws {
    try await change(preparing: check) { connection, exists in
      guard exists else { return }
      do { try await body(connection.client) } catch EmbyClientError.http(404) {}
    }
  }

  /// 先核对权限、读好要用的，再改。改动只发一次，不放进会重做的读取里。
  private func change<T>(
    preparing prepare: (EmbyServerConnection) async throws -> T,
    _ body: (EmbyServerConnection, T) async throws -> Void
  ) async throws {
    let (connection, prepared) = try await access.read(.changeRecording) { connection in
      let permissions = try await connection.client.liveTVPermissions(userID: connection.userID)
      guard Self.canManage(connection, permissions) else {
        throw LiveTVSourceError.server("当前 Emby 用户没有管理录制的权限")
      }
      return (connection, try await prepare(connection))
    }
    try Task.checkCancellation()
    try connection.validateForReading()
    do {
      try await EmbyServerConnection.perform(.changeRecording, on: connection.serverName) {
        try await body(connection, prepared)
      }
    } catch let error as MediaServerError where error.reason == .unreachable {
      throw LiveTVSourceError.unconfirmed
    }
  }
}
