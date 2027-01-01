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
    async let replayable = replays(from: client)
    let channels: [DispatcharrChannel]
    do {
      channels = try await client.get(DispatcharrList<DispatcharrChannel>.self, "api/channels/channels/summary/").items
    } catch LiveTVSourceError.notFound {
      throw LiveTVSourceError.server("这个地址不是 Dispatcharr，或者版本太旧")
    }
    guard !channels.isEmpty else { throw LiveTVSourceError.server("Dispatcharr 里还没有频道，请先在它的网页上添加") }
    let groups = try await client.get(DispatcharrList<DispatcharrGroup>.self, "api/channels/groups/").items
    let replays = try await replayable
    let groupNames = Dictionary(groups.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

    let list = try channels.sorted { ($0.number ?? .infinity, $0.id) < ($1.number ?? .infinity, $1.id) }.compactMap { channel -> LiveTVChannel? in
      guard let streamID = encodeMediaIDPathSegment(channel.uuid), !["", ".", ".."].contains(streamID) else { return nil }
      return LiveTVChannel(
        id: String(channel.id), name: channel.name,
        groups: channel.groupID.flatMap { groupNames[$0]?.nilIfBlank }.map { [$0] } ?? [],
        logo: try channel.logoID.map { try client.url("api/channels/logos/\($0)/cache/") },
        guideID: channel.guideID.map(String.init), guideName: nil,
        // 播放不用登录。按设置它可能跳转到直播源，带着密钥会一起交给对方。
        streams: [LiveTVStream(
          url: try client.url("proxy/ts/stream/\(streamID)"), label: nil, headers: [:], replay: replays?[channel.id])])
    }
    guard !list.isEmpty else { throw LiveTVSourceError.emptyPlaylist }
    return LiveTVPlaylist(channels: list, guideURLs: [], isIncomplete: replays == nil)
  }

  /// 直播源是 Xtream 账号、服务商又留着录像的频道才能回看。没读到时返回 nil，照样能看直播，也不能让直播等太久。
  private func replays(from client: DispatcharrClient) async throws -> [Int: LiveTVReplay]? {
    do {
      let items = try await client.get(
        DispatcharrList<DispatcharrReplay>.self, "api/channels/channels/", query: ["only_catchup": "true"],
        timeout: 10).items
      return items.reduce(into: [:]) { if $1.isAvailable == true { $0[$1.id] = LiveTVReplay(serverDays: $1.days) } }
    } catch let error as LiveTVSourceError {
      Logger.warning("[直播] 没有读到 Dispatcharr 哪些频道能回看：\(error)")
      return nil
    }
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
      guard item.id?.hasPrefix("dummy-standard") == false, let channel = item.tvgID, let program = Self.program(item)
      else { continue }
      byGuideChannel[channel, default: []].append(program)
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

  private nonisolated static func program(_ item: DispatcharrProgram) -> LiveTVProgram? {
    guard let title = item.title?.nilIfBlank, let start = item.start.flatMap(XMLTVGuideParser.isoDate),
      let end = item.end.flatMap(XMLTVGuideParser.isoDate), end > start
    else { return nil }
    return LiveTVProgram(
      id: item.id, title: title, subtitle: item.subtitle?.nilIfBlank, overview: item.overview?.nilIfBlank,
      category: nil, start: start, end: end)
  }

  /// 节目单的接口只能一次要所有频道的，往前几天的太大，所以用节目搜索只查这一个频道。
  func replayPrograms(on channel: LiveTVChannel, now: Date) async throws -> [LiveTVProgram] {
    guard let rule = channel.replay?.rule else { return [] }
    let client = try client()
    var programs: [LiveTVProgram] = [], page = 1
    while true {
      let result = try await client.get(
        DispatcharrProgramPage.self, "api/epg/programs/search/",
        query: [
          "channel_id": channel.id, "start_after": now.addingTimeInterval(Double(-rule.days) * 86400).ISO8601Format(),
          "start_before": now.ISO8601Format(), "fields": "id,title,sub_title,description,start_time,end_time",
          "page": String(page), "page_size": "500",
        ])
      programs += result.results.items.compactMap(Self.program)
      guard result.next != nil, !result.results.items.isEmpty else { break }
      page += 1
    }
    return programs.sorted { $0.start < $1.start }
  }

  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
    guard let url = channel.streams[index].url else { throw LiveTVSourceError.invalidAddress }
    // 断开连接就算不看了，不用另外告诉服务器。
    return LiveTVLease(url: url)
  }

  func openReplay(of program: LiveTVProgram, on channel: LiveTVChannel, id: String) throws -> LiveTVFile {
    let client = try client(), now = Date()
    guard let replay = channel.replay, replay.rule.covers(program, at: now) else { throw LiveTVSourceError.notFound }
    // 正在播的节目只能看到现在。
    let minutes = Int((min(program.end, now).timeIntervalSince(program.start) / 60).rounded(.up))
    // 编号由这边定：拖动进度时服务器靠它认出是同一次观看；不带的话，按设置它可能跳转到直播源，把密钥一起交给对方。
    let url = try client.url(
      "proxy/catchup/\(replay.url.lastPathComponent)",
      query: [
        "start": program.start.ISO8601Format(), "duration": String(max(1, minutes)), "session_id": UUID().uuidString,
      ])
    let item = ServerMediaItem(id: id, kind: .movie, name: program.title, overview: program.overview)
    return LiveTVFile(
      connection: LiveTVFileConnection(
        serverName: "Dispatcharr", server: client.baseURL, file: item, url: url, headers: client.authorizationHeaders),
      item: item)
  }
}

// MARK: - 录制

@MainActor
struct DispatcharrLiveTVRecorder: LiveTVRecorder {
  let client: DispatcharrClient
  let accountData: @MainActor () -> AccountDataScope

  /// Dispatcharr 没有地方按人记看到哪里，所以按 MoviePilot 账号存在本机。
  private var watchPositions: LocalWatchPositions {
    LocalWatchPositions(
      account: accountData(), server: client.baseURL.absoluteString, storage: .liveTVRecordingPositions)
  }

  func recordings() async throws -> [LiveTVRecording] { try await loadRecordings().map(\.recording) }

  private func loadRecordings() async throws -> [(details: DispatcharrRecording.Details?, recording: LiveTVRecording)] {
    let items = try await client.get(DispatcharrList<DispatcharrRecording>.self, "api/channels/recordings/").items
    let now = Date()
    let watched = watchPositions.all
    return items.map { item in
      let program = item.details?.program
      let end = item.end.flatMap(XMLTVGuideParser.isoDate)
      let status: LiveTVRecording.Status = switch item.details?.status {
      case "recording": .recording
      case "completed", "stopped":
        if item.details?.hasFile == false { .failed }
        else if item.details?.hasFile == nil && item.details?.workingDirectory != nil { .processing }
        else { .completed }
      // 中途断了，录下的部分还能看。
      case "interrupted" where item.details?.hasFile == true: .completed
      // 还没开始的没有状态。时间已经过了还没有，就是没录成。
      case nil:
        if let end, end > now, let start = item.start.flatMap(XMLTVGuideParser.isoDate) {
          start <= now ? .recording : .scheduled
        } else { .failed }
      default: .failed
      }
      // 服务器每次更新节目单都会换掉节目编号，不能用来认节目。
      return (item.details, LiveTVRecording(
        id: String(item.id), status: status, title: program?.title ?? "", subtitle: program?.subtitle?.nilIfBlank,
        overview: program?.overview?.nilIfBlank, channelID: item.channel.map(String.init), channelName: nil,
        start: item.start.flatMap(XMLTVGuideParser.isoDate), end: end,
        watchedFraction: watched[String(item.id)]?.fraction,
        programStart: program?.start.flatMap(XMLTVGuideParser.isoDate),
        programEnd: program?.end.flatMap(XMLTVGuideParser.isoDate)))
    }
  }

  private func rules() async throws -> [DispatcharrSeriesRules.Rule] {
    try await client.get(DispatcharrSeriesRules.self, "api/channels/series-rules/").rules.items
  }

  func seriesRules() async throws -> [LiveTVSeriesRule] {
    try await rules().map { rule in
      LiveTVSeriesRule(
        id: Self.ruleID(rule), title: rule.title ?? "",
        channelID: rule.channelID.map(String.init))
    }
  }

  /// 服务器不给规则编号，用节目单频道和剧名认。
  private static func ruleID(_ rule: DispatcharrSeriesRules.Rule) -> String {
    [rule.tvgID, rule.title ?? "", rule.guideSourceID.map(String.init) ?? "", rule.channelID.map(String.init) ?? ""]
      .joined(separator: "\u{1F}")
  }

  func record(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    guard let channelID = Int(channel.id) else { throw LiveTVSourceError.notFound }
    // 重复提交会录两份。
    if try await recordings().contains(where: { $0.covers(program, on: channel) }) { return }
    let start = JSONValue.string(program.start.ISO8601Format()), end = JSONValue.string(program.end.ISO8601Format())
    // 之后录整部剧时，服务器按节目单频道和起止时间认这一集约过没有，时间按文字比，写法要和它一样。
    func serverText(_ date: Date) -> JSONValue { .string(date.ISO8601Format().replacing("Z", with: "+00:00")) }
    var details: [String: JSONValue] = [
      "title": .string(program.title), "start_time": serverText(program.start), "end_time": serverText(program.end),
    ]
    if let guideID = channel.guideID,
      let tvgID = try? await client.get(DispatcharrGuideChannel.self, "api/epg/epgdata/\(guideID)/").tvgID
    {
      details["tvg_id"] = .string(tvgID)
    }
    if let id = program.id { details["id"] = Int(id).map(JSONValue.int) ?? .string(id) }
    if let subtitle = program.subtitle { details["sub_title"] = .string(subtitle) }
    if let overview = program.overview { details["description"] = .string(overview) }
    let data = try await client.send(
      "api/channels/recordings/", semantics: .mutation(method: "POST"),
      body: .object([
        "channel": .int(channelID), "start_time": start, "end_time": end,
        "custom_properties": .object(["program": .object(details), "tv_single": .bool(true)]),
      ]))
    guard let created = try? JSONDecoder().decode(DispatcharrRecording.self, from: data),
      created.id > 0, created.channel == channelID
    else { throw LiveTVSourceError.unconfirmed }
  }

  func recordSeries(_ program: LiveTVProgram, on channel: LiveTVChannel) async throws {
    let missingGuide = LiveTVSourceError.server("这个频道没有节目单，不能录制整部剧")
    guard let channelID = Int(channel.id), let guideID = channel.guideID.flatMap(Int.init) else { throw missingGuide }
    let guide = try await client.get(DispatcharrGuideChannel.self, "api/epg/epgdata/\(guideID)/")
    guard guide.id == guideID, let tvgID = guide.tvgID?.nilIfBlank else { throw missingGuide }
    let title = LiveTVSeriesTitle.name(in: program.title)
    // Dispatcharr 用节目单来源、tvg_id 和剧名更新已有规则，频道编号不参与判重。
    let matches = try await rules().filter {
      $0.tvgID == tvgID && $0.title == title
        && (guide.sourceID == nil || $0.guideSourceID == nil || $0.guideSourceID == guide.sourceID)
    }
    if !matches.isEmpty {
      guard matches.count == 1, matches.first?.channelID == channelID else {
        throw LiveTVSourceError.server("相同节目单已有同名规则，请在 Dispatcharr 中查看录制范围")
      }
      return
    }
    var fields: [String: JSONValue] = [
      "tvg_id": .string(tvgID), "mode": .string("all"), "title": .string(title), "title_mode": .string("contains"),
      "channel_id": .int(channelID),
    ]
    if let sourceID = guide.sourceID { fields["epg_source_id"] = .int(sourceID) }
    try await confirm("api/channels/series-rules/", semantics: .mutation(method: "POST"), body: .object(fields))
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
        container: "mkv", recordProgress: { positions.record($0) }),
      item: item)
  }

  func cancel(_ recording: LiveTVRecording) async throws {
    switch recording.status {
    case .recording:
      try await confirm("api/channels/recordings/\(recording.id)/stop/", semantics: .mutation(method: "POST"))
    case .scheduled:
      try await cancelSchedule(recording)
    default: throw LiveTVSourceError.notFound
    }
  }

  func delete(_ recording: LiveTVRecording) async throws {
    guard recording.status == .completed || recording.status == .failed else { throw LiveTVSourceError.notFound }
    try await deleteFileOrSchedule(recording)
    watchPositions.remove(recording.id)
  }

  func cancelSeries(_ rule: LiveTVSeriesRule) async throws {
    let current = try await rules()
    guard let saved = current.first(where: { Self.ruleID($0) == rule.id }) else { return }
    // 不传来源编号时 Dispatcharr 会删掉所有来源的同名规则。
    guard saved.title?.nilIfBlank != nil,
      saved.guideSourceID != nil || current.filter({ $0.tvgID == saved.tvgID && $0.title == saved.title }).count == 1
    else { throw LiveTVSourceError.server("这条规则需要在 Dispatcharr 中管理") }
    try await confirm(
      "api/channels/series-rules/",
      query: ["tvg_id": saved.tvgID, "title": saved.title, "epg_source_id": saved.guideSourceID.map(String.init)],
      semantics: .mutation(method: "DELETE"))
    // 服务器只撤掉名字和剧名完全一样的预约。国内每一集的名字都带集数，要另外撤。
    // 在电视上单独预约的留着。
    guard saved.titleMode == "contains", let title = saved.title?.nilIfBlank else { return }
    for (details, recording) in try await loadRecordings()
    where recording.status == .scheduled && details?.isSingle != true && details?.program?.tvgID == saved.tvgID
      && recording.title.localizedCaseInsensitiveContains(title)
      && (saved.channelID == nil || recording.channelID == saved.channelID.map(String.init))
      && (saved.guideSourceID == nil || [nil, saved.guideSourceID].contains(details?.program?.guideSourceID))
    {
      try await deleteFileOrSchedule(recording)
    }
  }

  /// 预约与录像共用 DELETE，只有仍未开录的原预约才可以取消。
  private func cancelSchedule(_ recording: LiveTVRecording) async throws {
    guard let current = try await recordings().first(where: { $0.id == recording.id }) else { return }
    guard current.status == .scheduled, current.channelID == recording.channelID, current.start == recording.start,
      current.end == recording.end, let start = current.start, start.timeIntervalSinceNow > 5
    else { throw LiveTVSourceError.server("预约已变化或即将开录，请刷新后查看") }
    try await deleteFileOrSchedule(current)
  }

  private func deleteFileOrSchedule(_ recording: LiveTVRecording) async throws {
    do {
      let data = try await client.send(
        "api/channels/recordings/\(recording.id)/", semantics: .mutation(method: "DELETE"))
      guard data.isEmpty else { throw LiveTVSourceError.unconfirmed }
    } catch LiveTVSourceError.notFound {}
  }

  private func confirm(
    _ path: String, query: [String: String?] = [:], semantics: RequestSemantics, body: JSONValue? = nil
  ) async throws {
    let data = try await client.send(path, query: query, semantics: semantics, body: body)
    guard let response = try? JSONDecoder().decode([String: JSONValue].self, from: data), response["success"] == .bool(true)
    else { throw LiveTVSourceError.unconfirmed }
  }
}
