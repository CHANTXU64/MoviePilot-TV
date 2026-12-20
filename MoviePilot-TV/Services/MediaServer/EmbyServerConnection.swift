import Foundation

/// Emby：同时探测内网和外网地址（内网优先），再按 MoviePilot `Emby.get_user` 的规则选 Emby 用户。
struct EmbyConnector: MediaServerConnector {
  @MainActor func connect(
    server: MediaServerConf, config: MediaServerConnectionConfig, candidateBaseURLs: [URL],
    preferredUserName: String?, session: URLSession, validate: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> any MediaServerConnection {
    guard let apiKey = config.apiKey else { throw PlaybackError.noPlayableServer }
    let clients = candidateBaseURLs.map {
      EmbyClient(baseURL: $0, apiKey: apiKey, session: session)
    }
    let probe = await PreferredReachability.first(of: clients, grace: MediaServerHTTP.preferredAddressGrace) { client in
      try await validate()
      let info = try await client.publicSystemInfo()
      return (client, info.id?.nilIfBlank)
    }
    let client: EmbyClient
    let serverID: String?
    switch probe {
    case .success(let reachable):
      (client, serverID) = reachable
    case .failure(let failures):
      // 有地址连上了、但证书、回包或状态码不对时报这个原因，比“连不上”更能说明问题；都只是连不上（或被系统拦截）时报连不上。
      let reasons = failures.errors.compactMap { ($0 as? EmbyClientError)?.reason }
      if let reason = reasons.first(where: { $0 != .unreachable && $0 != .transportSecurity }) {
        throw MediaServerError(server: server.name, operation: .connect, reason: reason)
      }
      for error in failures.errors where !(error is EmbyClientError) {
        Logger.warning("[Playback] 探测 \(server.name) 地址失败: \(error.localizedDescription)")
      }
      throw PlaybackError.unreachable(server: server.name, transportSecurity: reasons.contains(.transportSecurity))
    }
    try validate()
    // 候选顺序与 MoviePilot 首页的继续观看、最近添加相同：先当前登录的 MoviePilot 用户名，再服务器配置里的用户名。
    // 播放读写的续播点、已看状态因此和首页显示的是同一个 Emby 用户。
    let users = try await EmbyServerConnection.perform(.listUsers, on: server.name) { try await client.users() }
    try validate()
    guard let user = EmbyUser.select(from: users, preferredNames: [preferredUserName, config.username]) else {
      throw PlaybackError.noServerUser(server: server.name)
    }
    return EmbyServerConnection(serverName: server.name, client: client, userID: user.id, serverID: serverID)
  }
}

/// 一台 Emby 上的连接：把 Emby 接口转换成 `MediaServerConnection`。
struct EmbyServerConnection: MediaServerConnection, MediaLibraryManaging {
  let cacheIdentity = UUID()
  let serverName: String
  let client: EmbyClient
  let userID: String
  private(set) var serverID: String? = nil

  var reportingServer: URL { client.baseURL }
  /// Emby 直连的能力全开。
  var capabilities: ConnectionCapabilities { .all }

  /// Emby 的错误转成 `MediaServerError`，带上服务器名和这一步。取消等其他错误照常抛出。
  static func perform<T>(
    _ operation: MediaServerError.Operation, on server: String, _ work: () async throws -> T
  ) async throws -> T {
    do {
      return try await work()
    } catch let error as EmbyClientError {
      throw MediaServerError(server: server, operation: operation, reason: error.reason)
    }
  }

  private func perform<T>(_ operation: MediaServerError.Operation, _ work: () async throws -> T) async throws -> T {
    try await Self.perform(operation, on: serverName, work)
  }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? {
    try await perform(.readItem) { try await client.item(id: id, userID: userID, timeout: timeout) }?
      .serverItem(image: imageURL)
  }

  func additionalParts(itemID: String) async throws -> [PlaybackPart] {
    try await perform(.readItem) {
      try await client.additionalParts(itemID: itemID, userID: userID)
    }.map { PlaybackPart($0.serverItem()) }
  }

  func items(ids: [String]) async throws -> [ServerMediaItem] {
    guard !ids.isEmpty else { return [] }
    return try await perform(.readItem) {
      try await client.items(ids: ids, userID: userID, timeout: EmbyClient.quickTimeout)
    }.map { $0.serverItem(image: imageURL) }
  }

  func items(
    matching expected: LibraryItemExpectation, includingMediaSources: Bool
  ) async throws -> [ServerMediaItem] {
    let keys = Self.providerSearchKeys(for: expected)
    guard !keys.isEmpty else { return [] }
    return try await perform(.search) {
      try await client.items(
        withAnyProviderID: keys, type: Self.itemType(expected.kind), userID: userID,
        includingMediaSources: includingMediaSources, timeout: EmbyClient.quickTimeout)
    }.map { $0.serverItem(image: imageURL) }
  }

  /// 这一份剧已经删了（HTTP 404）时当作没有集；其他错误照常抛出。
  func episodes(seriesID: String) async throws -> [ServerMediaItem] {
    do {
      return try await perform(.readEpisodes) { try await client.episodes(seriesID: seriesID, userID: userID) }
        .map { $0.serverItem(defaultKind: .episode, image: imageURL) }
    } catch let error as MediaServerError where error.reason == .notFound {
      return []
    }
  }

  private var imageURL: (String, String, String) -> URL? {
    { [client] itemID, type, tag in client.imageURL(itemID: itemID, type: type, tag: tag) }
  }

  private var chapterImageURL: (String, Int, String) -> URL? {
    { [client] itemID, index, tag in client.chapterImageURL(itemID: itemID, index: index, tag: tag) }
  }

  private func playbackInfo(for item: ServerMediaItem, isPlayback: Bool = true) async throws -> EmbyPlaybackInfo {
    let info = try await perform(.readPlaybackInfo) {
      try await client.playbackInfo(itemID: item.id, userID: userID, isPlayback: isPlayback)
    }
    if let code = info.errorCode, !code.isEmpty, info.mediaSources.isEmpty {
      throw PlaybackError.server("媒体服务器“\(serverName)”拒绝播放：\(code)")
    }
    return info
  }

  private func sources(in info: EmbyPlaybackInfo, for item: ServerMediaItem) -> [ServerMediaSource] {
    let fallbackItemID = info.mediaSources.count == 1 ? item.id : nil
    return info.mediaSources.map { source in
      let positions = Set(resolvedExternalSubtitles(of: source).map { $0.position })
      return source.serverSource(
        fallbackItemID: fallbackItemID, chapterImage: chapterImageURL,
        playableExternalSubtitlePositions: positions)
    }
  }

  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions {
    let info = try await playbackInfo(for: item, isPlayback: isPlayback)
    let sources = sources(in: info, for: item)
    return PlaybackVersions(sources: sources) { version in
      let selection = try selectVersion(version, in: info)
      return try await preparedStream(for: item, info: info, sources: sources, selection: selection, version: version)
    }
  }

  private func selectVersion(
    _ version: PlaybackVersionPolicy.Preference, in info: EmbyPlaybackInfo
  ) throws -> EmbyDirectPlay.Selection {
    let result: Result<EmbyDirectPlay.Selection, PlaybackUnsupported>
    switch version {
    case .manual(let id), .fallback(let id):
      let matches = info.mediaSources.filter { $0.id == id }
      guard matches.count == 1, let requested = matches.first else {
        throw PlaybackError.server("所选版本已不可用，请重新选择版本")
      }
      result = EmbyDirectPlay.evaluate(requested)
    case .remembered(let id):
      result = EmbyDirectPlay.select(from: info.mediaSources, rememberedSourceID: id)
    case .automatic:
      result = EmbyDirectPlay.select(from: info.mediaSources)
    }
    switch result {
    case .success(let value): return value
    case .failure(let reason): throw PlaybackError.unsupported(reason)
    }
  }

  /// 首帧前失败后按自动选版顺序准备下一个可播正片版本；没有剩余版本时返回 nil。
  /// `excluding` 是本次起播已经试过的版本，每个版本只试一次。
  func prepareFallbackStream(
    for item: ServerMediaItem, excluding: Set<String>
  ) async throws -> PreparedStream? {
    let info = try await playbackInfo(for: item)
    // 自动换版只试正片；明确标为花絮的版本留在菜单里手选。
    let featureSources = info.mediaSources.filter { $0.versionHint != .extra }
    guard let selection = try? EmbyDirectPlay.select(from: featureSources, excluding: excluding).get()
    else { return nil }
    return try await preparedStream(
      for: item, info: info, sources: sources(in: info, for: item), selection: selection,
      version: .fallback(selection.source.id))
  }

  private func preparedStream(
    for item: ServerMediaItem, info: EmbyPlaybackInfo, sources: [ServerMediaSource],
    selection: EmbyDirectPlay.Selection, version: PlaybackVersionPolicy.Preference
  ) async throws -> PreparedStream {
    if selection.source.isUnresolvedSTRM {
      Logger.info("[Playback] Emby 尚未读到 STRM 的媒体信息，尝试由服务器取流")
    }
    let streamURL = try await perform(.readPlaybackInfo) {
      try client.directStreamURL(itemID: item.id, selection: selection, playSessionID: info.playSessionID)
    }
    let fallbackItemID = info.mediaSources.count == 1 ? item.id : nil
    // 与版本列表共用外挂字幕准入规则，保证轨道表和播放载荷一致。
    let selectedSubtitles = resolvedExternalSubtitles(of: selection.source)
    logSkippedExternalSubtitles(
      in: selection.source, resolvedPositions: Set(selectedSubtitles.map { $0.position }))
    return PreparedStream(
      item: item,
      source: selection.source.serverSource(
        fallbackItemID: fallbackItemID, chapterImage: chapterImageURL,
        playableExternalSubtitlePositions: Set(selectedSubtitles.map { $0.position })),
      sources: sources,
      playSessionID: info.playSessionID,
      primary: PlaybackRoute(
        kind: .embyDirect,
        payload: PlaybackPayload(
          media: .url(streamURL), externalSubtitles: externalSubtitles(selectedSubtitles))),
      fallbacks: [], versionPreference: version, capabilities: .all)
  }

  /// 外挂字幕在服务器流列表里的位置、流本身和已经解析好的交付地址。
  private typealias ResolvedExternalSubtitle = (position: Int, stream: EmbyMediaStream, url: URL)

  /// 解析一个版本的外挂字幕：格式、交付方式和交付地址一次判定。拿不到可播地址的那条直接跳过。
  private func resolvedExternalSubtitles(of source: EmbyMediaSource) -> [ResolvedExternalSubtitle] {
    source.mediaStreams.enumerated().compactMap { position, stream in
      guard stream.isExternalSubtitle, stream.isPlayableExternalSubtitle,
        let deliveryURL = trimmedNonEmpty([stream.deliveryURL]),
        let url = client.subtitleURL(deliveryURL: deliveryURL)
      else { return nil }
      return (position, stream, url)
    }
  }

  /// 把已解析的外挂字幕转成播放器的外挂字幕。`headers` 留 nil：地址和视频同源，
  /// 引擎按同源规则继承视频请求头（Emby 视频请求没有请求头，密钥在地址里）。
  private func externalSubtitles(_ resolved: [ResolvedExternalSubtitle]) -> [ExternalSubtitle] {
    resolved.compactMap { entry in
      guard let deliveryURL = trimmedNonEmpty([entry.stream.deliveryURL]),
        let formatHint = EmbySubtitleFormat.hint(codec: entry.stream.codec, deliveryURL: deliveryURL)
      else { return nil }
      return ExternalSubtitle(
        url: entry.url, title: trimmedNonEmpty([entry.stream.title]), language: entry.stream.language,
        isForced: entry.stream.isForced ?? false, isHearingImpaired: entry.stream.isHearingImpaired ?? false,
        isDefault: entry.stream.isDefault ?? false, headers: nil, formatHint: formatHint,
        serverStreamIndex: entry.stream.index)
    }
  }

  /// 外挂字幕没出现在播放器里时，日志要能看出是被格式、交付方式或交付地址挡住了，而不是服务器没有。
  /// 只记序号和编码，不记地址和密钥。
  private func logSkippedExternalSubtitles(in source: EmbyMediaSource, resolvedPositions: Set<Int>) {
    let skipped = source.mediaStreams.enumerated().filter { position, stream in
      stream.isExternalSubtitle && !resolvedPositions.contains(position)
    }
    guard !skipped.isEmpty else { return }
    let details = skipped.map { _, stream in
      "序号 \(stream.index.map { String($0) } ?? "无")，编码 \(stream.codec ?? "无")"
    }
    Logger.info(
      "[Playback] 跳过 \(skipped.count) 条外挂字幕（格式不支持、交付方式不符或地址不可用）：\(details.joined(separator: "；"))")
  }

  func report(
    _ event: PlaybackReportEvent, for stream: PreparedStream, positionSeconds: Double, isPaused: Bool,
    tracks: PlaybackTrackIndices
  ) async throws {
    var body: [String: JSONValue] = [
      "ItemId": .string(stream.item.id),
      "MediaSourceId": .string(stream.source.id),
      "PositionTicks": .int(EmbyTicks.from(seconds: positionSeconds)),
      "IsPaused": .bool(isPaused),
      "CanSeek": .bool(true),
      "PlayMethod": .string("DirectPlay"),
    ]
    if let playSessionID = stream.playSessionID {
      body["PlaySessionId"] = .string(playSessionID)
    }
    let endpoint: EmbyClient.PlaybackEvent
    switch event {
    case .start:
      endpoint = .start
    case .progress(let progress):
      endpoint = .progress
      // 省略时 Emby 一律按 TimeUpdate 处理，暂停、继续要明确告诉它。
      body["EventName"] = .string(Self.eventName(progress))
    case .stopped:
      endpoint = .stopped
    }
    if event != .start {
      if let audio = tracks.audio { body["AudioStreamIndex"] = .int(audio) }
      if let subtitle = tracks.subtitle { body["SubtitleStreamIndex"] = .int(subtitle) }
    }
    try await perform(.report) { try await client.report(endpoint, body: body) }
  }

  /// Stopped 表示当前流的实际停止位置。只有独立的用户进度才写 UserData，首帧前失败不写。
  /// 系统 API Key 的 Emby 样本中，分别上报 0、74、115 秒后，用户续播点均保持 74 秒。
  /// 其他认证方式可能关联用户，有进度时仍按先停止、后写回的顺序发送。
  func finish(_ ending: PlaybackEnd) async {
    if ending.stream.capabilities.contains(.reportsSession) {
      do {
        try await report(
          .stopped, for: ending.stream, positionSeconds: ending.positionSeconds, isPaused: true, tracks: ending.tracks)
      } catch {
        Logger.warning("[Playback] 播放状态上报：\(error.localizedDescription)")
      }
    }
    if let progress = ending.progress {
      await saveProgress(ending.stream, progress: progress)
    }
  }

  func saveProgress(_ stream: PreparedStream, progress: WatchProgress) async {
    guard stream.capabilities.contains(.writesProgress) else { return }
    do {
      try await writeProgress(progress)
    } catch {
      Logger.warning("[Playback] 保存观看进度：\(error.localizedDescription)")
    }
  }

  /// 写回前重新读取单条条目的用户数据，只改续播位置、已看完和最后播放时间：开播时的条目可能来自剧集列表，
  /// Emby 列表里的 `PlayCount` 恒为 0（最后播放时间也要点名才给），整份写回会把真实播放次数改成 0。
  /// 读不到用户数据就不写，不用残缺对象覆盖收藏等字段。
  private func writeProgress(_ progress: WatchProgress) async throws {
    try await perform(.saveProgress) {
      guard let item = try await client.item(id: progress.itemID, userID: userID),
        var userData = item.userData
      else {
        Logger.warning("[Playback] 读不到条目的用户数据，未保存观看进度")
        return
      }
      userData["PlaybackPositionTicks"] = .int(
        progress.completed ? 0 : EmbyTicks.from(seconds: progress.positionSeconds))
      if progress.completed { userData["Played"] = .bool(true) }
      userData["LastPlayedDate"] = .string(ISO8601DateFormatter().string(from: progress.playedAt))
      try await client.updateUserData(userID: userID, itemID: progress.itemID, userData: userData)
    }
  }

  /// Emby 没有 Jellyfin 的 trickplay 图集；若日后接入 Emby 的 BIF 缩略图，在这里返回图集地址。
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? {
    nil
  }

  func libraryFolders() async throws -> [MediaLibraryFolder] {
    try await perform(.readLibraries) { try await client.mediaFolders() }
      .map { MediaLibraryFolder(id: $0.id, paths: $0.paths) }
  }

  func libraryProfiles() async throws -> [MediaLibraryProfile] {
    try await perform(.readLibraries) { try await client.virtualFolders() }
  }

  /// 一部剧和一个媒体库在 Emby 上都是条目，按条目重新扫描；整个库另有接口。
  func refreshLibrary(_ scope: MediaLibraryRefreshScope) async throws {
    try await perform(.refreshLibrary) {
      switch scope {
      case .series(let id), .library(let id): try await client.refreshItem(id: id)
      case .all: try await client.refreshAllLibraries()
      }
    }
  }

  /// 按外部编号搜索用的参数（Emby `AnyProviderIdEquals`，如 `tmdb.12345`），只取 Emby 自带刮削器会写的来源。
  nonisolated static func providerSearchKeys(for expected: LibraryItemExpectation) -> [String] {
    ["tmdb", "imdb", "tvdb"].compactMap { source in expected.externalIDs[source].map { "\(source).\($0)" } }
  }

  private static func itemType(_ kind: ServerMediaItem.Kind?) -> String? {
    switch kind {
    case .movie: "Movie"
    case .series: "Series"
    case .episode: "Episode"
    case .other, nil: nil
    }
  }

  private static func eventName(_ progress: PlaybackReportEvent.Progress) -> String {
    switch progress {
    case .timeUpdate: "TimeUpdate"
    case .pause: "Pause"
    case .unpause: "Unpause"
    case .audioTrackChange: "AudioTrackChange"
    case .subtitleTrackChange: "SubtitleTrackChange"
    }
  }
}
