import Foundation

/// Dispatcharr：把用户的直播源、节目单和录制都放在自己的服务器上。
@MainActor
struct DispatcharrLiveTVProvider: LiveTVProvider {
  let server: DispatcharrServer
  /// 当前登录账号的本机数据。
  let accountData: @MainActor () -> AccountDataScope
  var session: URLSession = MediaServerHTTP.sharedSession

  private func client() throws -> DispatcharrClient {
    guard let baseURL = server.baseURL else { throw LiveTVSourceError.invalidAddress }
    return DispatcharrClient(baseURL: baseURL, apiKey: server.apiKey, session: session)
  }

  var recorder: (any LiveTVRecorder)? {
    (try? client()).map { DispatcharrLiveTVRecorder(client: $0, accountData: accountData) }
  }

  func channels() async throws -> LiveTVPlaylist {
    let client = try client()
    let channels: [DispatcharrChannel]
    do {
      channels = try await client.get(DispatcharrList<DispatcharrChannel>.self, "api/channels/channels/summary/").items
    } catch LiveTVSourceError.notFound {
      throw LiveTVSourceError.server("这个地址不是 Dispatcharr，或者版本太旧")
    }
    guard !channels.isEmpty else { throw LiveTVSourceError.server("Dispatcharr 里还没有频道，请先在它的网页上添加") }
    let groups = try await client.get(DispatcharrList<DispatcharrGroup>.self, "api/channels/groups/").items
    let groupNames = Dictionary(groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

    let list = try channels.sorted { ($0.number ?? .infinity, $0.id) < ($1.number ?? .infinity, $1.id) }.map { channel in
      LiveTVChannel(
        id: String(channel.id), name: channel.name,
        groups: channel.groupID.flatMap { groupNames[$0]?.nilIfBlank }.map { [$0] } ?? [],
        logo: try channel.logoID.map { try client.url("api/channels/logos/\($0)/cache/") },
        guideID: channel.guideID.map(String.init), guideName: nil,
        // 播放不用登录。按设置它可能跳转到直播源，带着密钥会一起交给对方。
        streams: [LiveTVStream(url: try client.url("proxy/ts/stream/\(channel.uuid)"), label: nil, headers: [:])])
    }
    return LiveTVPlaylist(channels: list, guideURLs: [])
  }

  func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]? {
    guard playlist.channels.contains(where: { $0.guideID != nil }) else { return nil }
    let client = try client()
    let window = LiveTVGuideWindow.range(at: now)
    let guideChannels = try await client.get(DispatcharrList<DispatcharrGuideChannel>.self, "api/epg/epgdata/").items
    let guide = try await client.get(
      DispatcharrGuide.self, "api/epg/grid/",
      query: ["start": window.lowerBound.ISO8601Format(), "end": window.upperBound.ISO8601Format()])
    return await Self.programs(in: guide, guideChannels: guideChannels, for: playlist.channels)
  }

  @concurrent
  private nonisolated static func programs(
    in guide: DispatcharrGuide, guideChannels: [DispatcharrGuideChannel], for channels: [LiveTVChannel]
  ) async -> [String: [LiveTVProgram]] {
    var byGuideChannel: [String: [LiveTVProgram]] = [:]
    for item in guide.data.items {
      // 没有节目单的频道，服务器会补上编出来的节目，不要。
      guard let id = item.id, !id.hasPrefix("dummy-standard"), let channel = item.tvgID,
        let title = item.title?.nilIfBlank, let start = item.start.flatMap(XMLTVGuideParser.isoDate),
        let end = item.end.flatMap(XMLTVGuideParser.isoDate), end > start
      else { continue }
      byGuideChannel[channel, default: []].append(LiveTVProgram(
        id: id, title: title, subtitle: item.subtitle?.nilIfBlank, overview: item.overview?.nilIfBlank,
        category: nil, start: start, end: end))
    }
    let tvgIDs = Dictionary(
      guideChannels.compactMap { channel in channel.tvgID.map { (String(channel.id), $0) } },
      uniquingKeysWith: { first, _ in first })
    var result: [String: [LiveTVProgram]] = [:]
    for channel in channels {
      // 按频道名生成的自定义节目单，用频道自己的编号认，也就是播放地址的最后一段。
      guard let programs = channel.guideID.flatMap({ tvgIDs[$0] }).flatMap({ byGuideChannel[$0] })
        ?? channel.streams.first?.url.flatMap({ byGuideChannel[$0.lastPathComponent] })
      else { continue }
      result[channel.id] = programs.sorted { $0.start < $1.start }
    }
    return result
  }

  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
    guard let url = channel.streams[index].url else { throw LiveTVSourceError.invalidAddress }
    // 断开连接就算不看了，不用另外告诉服务器。
    return LiveTVLease(url: url)
  }
}

// MARK: - 录制

@MainActor
struct DispatcharrLiveTVRecorder: LiveTVRecorder {
  let client: DispatcharrClient
  let accountData: @MainActor () -> AccountDataScope

  private var watchPositions: DispatcharrWatchPositions {
    DispatcharrWatchPositions(account: accountData(), server: client.baseURL.absoluteString)
  }

  func recordings() async throws -> [LiveTVRecording] {
    let items = try await client.get(DispatcharrList<DispatcharrRecording>.self, "api/channels/recordings/").items
    let now = Date()
    watchPositions.removeAll(except: Set(items.map { String($0.id) }))
    let watched = watchPositions.all
    return items.map { item in
      let program = item.details?.program
      let end = item.end.flatMap(XMLTVGuideParser.isoDate)
      let status: LiveTVRecording.Status = switch item.details?.status {
      case "recording": .recording
      case "completed", "stopped": .completed
      // 中途断了，录下的部分还能看。
      case "interrupted" where item.details?.hasFile == true: .completed
      // 还没开始的没有状态。时间已经过了还没有，就是没录成。
      case nil: end.map { $0 > now } == true ? .scheduled : .failed
      default: .failed
      }
      return LiveTVRecording(
        id: String(item.id), status: status, title: program?.title ?? "", subtitle: program?.subtitle?.nilIfBlank,
        overview: program?.overview?.nilIfBlank, channelID: item.channel.map(String.init), channelName: nil,
        start: item.start.flatMap(XMLTVGuideParser.isoDate), end: end,
        watchedFraction: watched[String(item.id)]?.fraction)
    }
  }

  private func rules() async throws -> [DispatcharrSeriesRules.Rule] {
    try await client.get(DispatcharrSeriesRules.self, "api/channels/series-rules/").rules.items
  }

  func seriesRules() async throws -> [LiveTVSeriesRule] {
    try await rules().map { rule in
      LiveTVSeriesRule(
        id: Self.ruleID(tvgID: rule.tvgID, title: rule.title), title: rule.title ?? "",
        channelID: rule.channelID.map(String.init))
    }
  }

  /// 服务器不给规则编号，用节目单频道和剧名认。
  private static func ruleID(tvgID: String, title: String?) -> String { "\(tvgID)\u{1F}\(title ?? "")" }

  func record(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    guard let channelID = Int(channel.id) else { throw LiveTVSourceError.notFound }
    // 重复提交会录两份。
    if try await recordings().contains(where: { $0.covers(program, on: channel) }) { return }
    let start = JSONValue.string(program.start.ISO8601Format()), end = JSONValue.string(program.end.ISO8601Format())
    var details: [String: JSONValue] = ["title": .string(program.title), "start_time": start, "end_time": end]
    if let id = program.id { details["id"] = Int(id).map(JSONValue.int) ?? .string(id) }
    if let subtitle = program.subtitle { details["sub_title"] = .string(subtitle) }
    if let overview = program.overview { details["description"] = .string(overview) }
    try await client.send(
      "api/channels/recordings/", semantics: .mutation(method: "POST"),
      body: .object([
        "channel": .int(channelID), "start_time": start, "end_time": end,
        "custom_properties": .object(["program": .object(details)]),
      ]))
  }

  func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    guard let channelID = Int(channel.id), let guideID = channel.guideID.flatMap(Int.init),
      let tvgID = try await client.get(DispatcharrGuideChannel.self, "api/epg/epgdata/\(guideID)/").tvgID
    else { throw LiveTVSourceError.server("这个频道没有节目单，不能录制整部剧") }
    let title = LiveTVSeriesTitle.name(in: program.title)
    try await client.send(
      "api/channels/series-rules/", semantics: .mutation(method: "POST"),
      body: .object([
        "tvg_id": .string(tvgID), "mode": .string("all"), "title": .string(title), "title_mode": .string("contains"),
        "channel_id": .int(channelID),
      ]))
    do {
      try await client.send(
        "api/channels/series-rules/evaluate/", semantics: .mutation(method: "POST"),
        body: .object(["tvg_id": .string(tvgID)]))
    } catch {
      // 规则已经保存。没能马上排上，服务器下次更新节目单时也会排。
      Logger.warning("[直播] Dispatcharr 没有立即按新规则安排录制：\(error)")
    }
  }

  func open(_ recording: LiveTVRecording) async throws -> LiveTVFile {
    let positions = watchPositions
    let item = ServerMediaItem(
      id: recording.id, kind: .movie, name: [recording.title, recording.subtitle].compactMap { $0 }.joined(separator: " "),
      resumePositionSeconds: positions.all[recording.id]?.seconds ?? 0, overview: recording.overview)
    return LiveTVFile(
      connection: LiveTVFileConnection(
        serverName: "Dispatcharr", server: client.baseURL, file: item,
        url: try client.url("api/channels/recordings/\(recording.id)/file/"), headers: client.authorizationHeaders,
        container: "mkv", recordProgress: positions.record),
      item: item)
  }

  func cancel(_ recording: LiveTVRecording) async throws {
    guard recording.status == .recording else { return try await delete(recording) }
    try await remove("api/channels/recordings/\(recording.id)/stop/", method: "POST")
  }

  func delete(_ recording: LiveTVRecording) async throws {
    try await remove("api/channels/recordings/\(recording.id)/")
  }

  func cancelSeries(_ rule: LiveTVSeriesRule) async throws {
    guard let saved = try await rules().first(where: { Self.ruleID(tvgID: $0.tvgID, title: $0.title) == rule.id })
    else { return }
    try await remove("api/channels/series-rules/", query: ["tvg_id": saved.tvgID, "title": saved.title])
    // 服务器只撤掉名字和剧名完全一样的预约。国内每一集的名字都带集数，要另外撤。
    guard saved.titleMode == "contains", let title = saved.title?.nilIfBlank else { return }
    for recording in try await recordings()
    where recording.status == .scheduled && recording.title.localizedCaseInsensitiveContains(title)
      && (rule.channelID == nil || recording.channelID == rule.channelID)
    {
      try await delete(recording)
    }
  }

  /// 已经不在了也算删掉。
  private func remove(_ path: String, query: [String: String?] = [:], method: String = "DELETE") async throws {
    do {
      try await client.send(path, query: query, semantics: .mutation(method: method))
    } catch LiveTVSourceError.notFound {}
  }
}
