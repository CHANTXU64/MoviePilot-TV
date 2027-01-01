import Foundation

/// 内外网探测和 MP 绑定核对并行，只有直连 Users 能确定实际读写的用户 ID。
struct EmbyConnector: MediaServerConnector {
  let scope: PlaybackScope
  let previous: EmbyPlaybackAccount?
  let previousServerID: String?
  var authorization: DelegatedPlaybackAuthorization? = nil
  var verifiedBinding: EmbyAccountBinding? = nil

  @MainActor private func fetchBindings(server: String) async throws -> [EmbyAccountBinding] {
    if let verifiedBinding { return [verifiedBinding] }
    guard EmbyAccountBinding.support(in: scope.apiService?.backendVersion ?? .unknown) == .supported else {
      return []
    }
    do {
      let entries = try await scope.fetchMediaServerBindings(checking: server)
      return entries.filter { $0.server == server && $0.serverType == "emby" }.map(\.binding)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try scope.check()
      return []
    }
  }

  @MainActor func connect(
    server: MediaServerConf, config: MediaServerConnectionConfig, candidateBaseURLs: [URL],
    preferredUserName: String?, session: URLSession, validate: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> any MediaServerConnection {
    guard let apiKey = config.apiKey else { throw PlaybackError.noPlayableServer }
    async let bindings = fetchBindings(server: server.name)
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
    let users = try await EmbyServerConnection.perform(.listUsers, on: server.name) { try await client.users() }
    let fetched = try await bindings
    try validate()
    let moved = previousServerID != nil && serverID != nil && serverID != previousServerID
    let prior = moved ? nil : previous
    // 只有确认是旧版才能跳过绑定核对。版本待核实时沿用可信记录，没有记录则只读播放。
    let support = EmbyAccountBinding.support(in: scope.apiService?.backendVersion ?? .unknown)
    let effectiveBinding: EmbyAccountBinding?
    if authorization != nil {
      guard support == .supported, fetched.count == 1, let binding = fetched.first,
        binding.isReadable,
        binding.status == .unbound || (binding.isPersonal && users.filter({ $0.name == binding.remote_username }).count == 1),
        scope.latestBinding(for: server.name) == binding.retainingUpdateTime(from: scope.latestBinding(for: server.name))
      else { throw PlaybackError.noServerUser(server: server.name) }
      effectiveBinding = binding
    } else if support == .legacy {
      effectiveBinding = nil
    } else if fetched.count > 1 {
      // 重名不能授权回退用户。已经确认过的个人绑定仍须通过本轮 Users 核对。
      effectiveBinding = prior?.binding?.isPersonal == true ? prior?.binding : .unreadable
    } else if fetched.first?.status == .unreadable || (fetched.isEmpty && prior?.binding?.status == .unreadable) {
      effectiveBinding = .unreadable
    } else {
      // 等待 /Users 期间另一台服务器可能已拿到更新的全服绑定。查询失败或缺少本服记录不能证明未绑定。
      effectiveBinding = (moved ? nil : scope.directBinding(for: server.name)) ?? fetched.first ?? prior?.binding ?? .unreadable
    }
    guard let account = EmbyPlaybackAccount(
      users: users, preferredNames: [preferredUserName, config.username], binding: effectiveBinding, previous: prior)
    else { throw PlaybackError.noServerUser(server: server.name) }
    if authorization != nil, !account.usesUserData || account.confirmedID != account.userID {
      throw PlaybackError.noServerUser(server: server.name)
    }
    return EmbyServerConnection(
      serverName: server.name, client: client, userID: account.userID, serverID: serverID, account: account,
      delegatedAuthorization: authorization)
  }
}

/// 一台 Emby 上的连接：把 Emby 接口转换成 `MediaServerConnection`。
struct EmbyServerConnection: MediaServerConnection, MediaLibraryManaging {
  let cacheIdentity = UUID()
  let serverName: String
  var client: EmbyClient
  let userID: String
  private(set) var serverID: String? = nil
  private(set) var account: EmbyPlaybackAccount? = nil
  private(set) var delegatedAuthorization: DelegatedPlaybackAuthorization? = nil
  private var playingItem = false

  func forPlayback() -> Self {
    guard delegatedAuthorization?.permitsNewPlayback != false else { return self }
    var copy = self
    copy.client.validateRequest = nil
    copy.playingItem = true
    return copy
  }

  func validateForReading() throws {
    try delegatedAuthorization?.validate(continuing: playingItem)
  }

  var usesUserData: Bool { account?.usesUserData ?? true }

  static func bindingNotice(server: String, savesProgress: Bool) -> String {
    let progress = savesProgress ? "观看进度照常保存" : "本次不保存观看进度"
    return "「\(server)」账号绑定已失效，\(progress)。请在 MoviePilot 网页重新绑定"
  }

  private var progressNotice: String? {
    guard !usesUserData else { return nil }
    if account?.binding?.status == .invalid {
      return Self.bindingNotice(server: serverName, savesProgress: false)
    }
    return "无法确认 Emby 用户，本次不保存观看进度"
  }

  var reportingIdentity: PlaybackReportingIdentity { .init(server: client.baseURL, userID: userID) }
  var panelRead: PlaybackPanelRead? { client.panelRead }
  var additionalPartsCache: AdditionalPartsCachePolicy { .independent }
  var filePreparation: PlaybackFilePreparation { .withContext }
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
    let management = operation == .readLibraries || operation == .refreshLibrary
    try delegatedAuthorization?.validate(continuing: playingItem && !management)
    let result = try await Self.perform(operation, on: serverName, work)
    try delegatedAuthorization?.validate(continuing: playingItem && !management)
    return result
  }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? {
    try await perform(.readItem) { try await client.item(id: id, userID: userID, timeout: timeout) }?
      .serverItem(usesUserData: usesUserData, image: imageURL)
  }

  func trailerInfo(for itemID: String, expected: LibraryItemExpectation, strict: Bool) async throws -> EmbyItem? {
    guard let detail = try await perform(.readItem, {
      try await client.item(id: itemID, userID: userID, timeout: EmbyClient.quickTimeout)
    }), expected.accepts(detail.serverItem(), strict: strict), !detail.serverItem().discMetadata.denied else { return nil }
    return detail
  }

  func localTrailer(for itemID: String) async throws -> [PlaybackRoute]? {
    let trailers = try await perform(.readItem) {
      try await client.localTrailers(itemID: itemID, userID: userID)
    }
    // 成功查空才确认文件消失。下方的临时取流失败仍返回 nil，保留入口供重试。
    guard !trailers.isEmpty else { throw PlaybackError.notFound }
    for trailer in trailers.prefix(3) {
      try Task.checkCancellation()
      do {
        let stream = try await prepareStream(for: trailer.serverItem(usesUserData: false), version: .automatic)
        return stream.allRoutes
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
      }
    }
    return nil
  }

  func additionalParts(itemID: String, sourceID: String?) async throws -> [PlaybackPart] {
    try await perform(.readItem) {
      try await client.additionalParts(itemID: itemID, userID: userID)
    }.map { $0.part(usesUserData: usesUserData, image: chapterImageURL) }
  }

  private func embyItems(ids: [String], includingMediaSources: Bool) async throws -> [EmbyItem] {
    guard !ids.isEmpty else { return [] }
    return try await perform(.readItem) {
      try await client.items(
        ids: ids, userID: userID, includingMediaSources: includingMediaSources, timeout: EmbyClient.quickTimeout)
    }
  }

  func items(ids: [String], includingMediaSources: Bool) async throws -> [ServerMediaItem] {
    try await embyItems(ids: ids, includingMediaSources: includingMediaSources)
      .map { $0.serverItem(usesUserData: usesUserData, image: imageURL) }
  }

  func searchItems(
    matching expected: LibraryItemExpectation, includingMediaSources: Bool
  ) async throws -> ServerItemSearch {
    let keys = Self.providerSearchKeys(for: expected)
    guard !keys.isEmpty else { return .init() }
    let found = try await perform(.search) {
      try await client.items(
        withAnyProviderID: keys, type: Self.itemType(expected.kind), userID: userID,
        includingMediaSources: includingMediaSources, timeout: EmbyClient.quickTimeout)
    }
    return ServerItemSearch(
      items: found.items.map { $0.serverItem(usesUserData: usesUserData, image: imageURL) }, hasMore: found.hasMore)
  }

  /// 这一份剧已经删了（HTTP 404）时当作没有集；其他错误照常抛出。
  func episodes(seriesID: String) async throws -> ServerEpisodeRead {
    do {
      let items = try await perform(.readEpisodes) { try await client.episodes(seriesID: seriesID, userID: userID) }
        .map { $0.serverItem(defaultKind: .episode, usesUserData: usesUserData, image: imageURL) }
      return ServerEpisodeRead(items: items)
    } catch let error as MediaServerError where error.reason == .notFound {
      return ServerEpisodeRead(items: [])
    }
  }

  private var imageURL: (String, String, String) -> URL? {
    { [client] itemID, type, tag in client.imageURL(itemID: itemID, type: type, tag: tag) }
  }

  private var chapterImageURL: (String, Int, String) -> URL? {
    { [client] itemID, index, tag in client.chapterImageURL(itemID: itemID, index: index, tag: tag) }
  }

  private func requestPlaybackInfo(for item: ServerMediaItem, isPlayback: Bool) async throws -> EmbyPlaybackInfo {
    try await perform(.readPlaybackInfo) {
      try await client.playbackInfo(itemID: item.id, userID: userID, isPlayback: isPlayback)
    }
  }

  /// 主动找盘可在没有兼容单流时继续。已有路径也必须服从服务器对当前用户的播放限制。
  func movieDiscRoots(for item: ServerMediaItem) async throws -> Set<DiscPath> {
    let info: EmbyPlaybackInfo
    do { info = try await requestPlaybackInfo(for: item, isPlayback: false) }
    catch let error as MediaServerError where error.reason == .notFound || error.reason == .serverError(501) {
      // 老服务端没有此单流接口时，仍可使用本人刚核实的电影详情。
      return item.discMetadata.movieRoots
    }
    if let code = info.errorCode?.nilIfBlank, code.caseInsensitiveCompare("NoCompatibleStream") != .orderedSame {
      throw DiscError.playbackDenied
    }
    return item.discMetadata.movieRoots.union(info.mediaSources.compactMap(\.discFolder))
  }

  private func playbackInfo(for item: ServerMediaItem, isPlayback: Bool = true) async throws -> EmbyPlaybackInfo {
    let info = try await requestPlaybackInfo(for: item, isPlayback: isPlayback)
    if let code = info.errorCode, !code.isEmpty, info.mediaSources.isEmpty {
      throw PlaybackError.server("媒体服务器“\(serverName)”拒绝播放：\(code)")
    }
    return info
  }

  private func sources(in info: EmbyPlaybackInfo, for item: ServerMediaItem) -> [ServerMediaSource] {
    let fallbackItemID = info.hasSingleSource ? item.id : nil
    return info.mediaSources.map { source in
      let positions = Set(resolvedExternalSubtitles(of: source).map { $0.position })
      return source.serverSource(
        fallbackItemID: fallbackItemID, chapterImage: chapterImageURL,
        playableExternalSubtitlePositions: positions, usesUserData: usesUserData)
    }
  }

  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions {
    versions(for: item, info: try await playbackInfo(for: item, isPlayback: isPlayback))
  }

  enum MovieMarkSource {
    case selectable(ServerMediaItem, PlaybackVersions)
    case solePrimary(sourceID: String)
  }

  /// 无兼容流只说明当前设备不能直放。条目清单须另行证明唯一版本归属，播放权限仍由服务器决定。
  func movieMarkSource(id: String, expected: LibraryItemExpectation) async throws -> MovieMarkSource {
    let rows = try await embyItems(ids: [id], includingMediaSources: true)
    guard rows.count == 1, let row = rows.first, row.id == id else { throw PlaybackError.notFound }
    let item = row.serverItem(usesUserData: usesUserData)
    guard item.kind == .movie, item.hasFile, expected.accepts(item, strict: false) else { throw PlaybackError.notFound }
    guard !item.discMetadata.denied else { throw APIError.requestRejected("当前媒体服务器账号无权访问这部电影") }
    let info = try await requestPlaybackInfo(for: item, isPlayback: false)
    if let code = info.errorCode?.nilIfBlank {
      guard code.caseInsensitiveCompare("NoCompatibleStream") == .orderedSame else {
        throw APIError.requestRejected("媒体服务器拒绝读取播放信息，无法核对电影版本")
      }
      guard info.explicitlyEmptySources, let source = row.solePrimarySourceID else {
        throw APIError.requestRejected("无法确认不可直放的电影版本，请从媒体库选择具体条目")
      }
      return .solePrimary(sourceID: source)
    }
    return .selectable(item, versions(for: item, info: info))
  }

  /// 原盘续播和主动查找允许没有兼容单流，明确的访问限制仍然阻止读盘。
  func versionsAllowingDisc(for item: ServerMediaItem, discRequested: Bool, isPlayback: Bool = true) async throws -> PlaybackVersions? {
    let info = try await requestPlaybackInfo(for: item, isPlayback: isPlayback)
    if !discRequested, !info.mediaSources.isEmpty { return versions(for: item, info: info) }
    if let code = info.errorCode?.nilIfBlank, code.caseInsensitiveCompare("NoCompatibleStream") != .orderedSame {
      if discRequested { throw DiscError.playbackDenied }
      throw PlaybackError.server("媒体服务器“\(serverName)”拒绝播放：\(code)")
    }
    return info.mediaSources.isEmpty ? nil : versions(for: item, info: info)
  }

  private func versions(for item: ServerMediaItem, info: EmbyPlaybackInfo) -> PlaybackVersions {
    let sources = sources(in: info, for: item)
    return PlaybackVersions(sources: sources) { preference in
      let selection: EmbyDirectPlay.Selection
      let firstDiscID = PlaybackVersionPolicy.firstDiscID(for: item, in: sources)
      switch EmbyDirectPlay.select(from: info.mediaSources, preference: preference, firstDiscID: firstDiscID) {
      case .success(let value): selection = value
      case .failure(let reason):
        throw PlaybackVersions.selectionError(reason, for: preference, in: sources)
      }
      return selectedVersion(
        for: item, info: info, sources: sources, selection: selection, preference: preference)
    }
  }

  /// 首帧前的自动换版保留完整菜单和原始下标，已试过的版本只从自动选择中排除。
  func selectFallbackVersion(
    for item: ServerMediaItem, excluding: Set<String>
  ) async throws -> PlaybackSelection? {
    let info = try await playbackInfo(for: item)
    guard let selection = try? EmbyDirectPlay.select(from: info.mediaSources, excluding: excluding).get()
    else { return nil }
    return selectedVersion(
      for: item, info: info, sources: sources(in: info, for: item), selection: selection,
      preference: .fallback(selection.source.id))
  }

  private func selectedVersion(
    for item: ServerMediaItem, info: EmbyPlaybackInfo, sources: [ServerMediaSource],
    selection: EmbyDirectPlay.Selection, preference: PlaybackVersionPolicy.Preference
  ) -> PlaybackSelection {
    let version = PlaybackVersion(
      item: item, sources: sources, choice: selection.choice, preference: preference, firstFile: .primary,
      hasSingleSource: info.hasSingleSource)
    let playSessionID = info.playSessionID
    let reporting = PlaybackReporting.independent(sessionID: playSessionID, capabilities: usesUserData ? .all : [])
    return PlaybackSelection(version: version, discReporting: reporting) {
      let streamURL = try await perform(.readPlaybackInfo) {
        try client.directStreamURL(itemID: item.id, selection: selection, playSessionID: playSessionID)
      }
      let subtitles = resolvedExternalSubtitles(of: selection.source)
      logSkippedExternalSubtitles(in: selection.source, resolvedPositions: Set(subtitles.map { $0.position }))
      // 选源时可兼容缺少 Protocol 的旧回包，省略附件读取则需要明确的本地文件声明。
      let localFile = selection.source.protocol?.nilIfBlank?.lowercased() == "file" && !selection.source.isRemote
      let sidecars = externalSubtitles(subtitles)
      let server = PlaybackRoute(
        payload: PlaybackPayload(
          media: .url(streamURL, verifiedMediaSourceID: localFile ? version.uniqueSourceID : nil),
          firstByteTimeout: selection.source.isRemote ? 10 : nil, externalSubtitles: sidecars),
        sourceDescription: "直连 Emby")
      let direct: PlaybackRoute?
      var omission: STRMOmission?
      switch client.strmURL(for: version, source: selection.source) {
      case .success(let url):
        direct = PlaybackRoute(
          kind: .strmDirect,
          payload: PlaybackPayload(
            media: .url(url), firstByteTimeout: 3, sizeProbeTimeout: 2, checksSTRMRedirects: true,
            externalSubtitles: sidecars),
          sourceDescription: "STRM 直链")
      case .failure(let reason):
        omission = reason
        direct = nil
      case nil:
        direct = nil
      }
      return PreparedStream(
        version: version, reporting: reporting,
        primary: direct ?? server, fallbacks: direct == nil ? [] : [server],
        routePolicy: direct == nil ? .ordered : .directSTRMWithServerFallback,
        strmOmission: omission, progressNotice: progressNotice)
    }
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
    _ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices
  ) async throws {
    guard usesUserData, stream.capabilities.contains(.reportsSession) else { return }
    var body: [String: JSONValue] = [
      "ItemId": .string(stream.item.id),
      "MediaSourceId": .string(stream.source.id),
      "PositionTicks": .int(EmbyTicks.from(seconds: position.seconds)),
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
      body["EventName"] = .string(progress.rawValue)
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
          .stopped, for: ending.stream, position: .clock(ending.positionSeconds), isPaused: true, tracks: ending.tracks)
      } catch {
        Logger.warning("[Playback] 播放状态上报：\(error.localizedDescription)")
      }
    }
    if let progress = ending.progress {
      await save(ending.stream, progress: progress, ending: ending)
    }
  }

  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices = .init()) async {
    await save(stream, progress: progress, ending: nil)
  }

  /// 列表中的 PlayCount 可能恒为 0，写回时从单条详情保留真实播放次数和收藏等字段。
  private func save(_ stream: PreparedStream, progress: WatchProgress, ending: PlaybackEnd?) async {
    guard usesUserData, stream.capabilities.contains(.writesProgress) else { return }
    do {
      try await perform(.saveProgress) {
        // 首次读取失败时没有可比较的基准。只有写请求未建连，才重读并核对观看状态。
        func snapshot() async throws -> (EmbyItem, [String: JSONValue])? {
          guard let item = try await client.checkedItem(id: progress.itemID, userID: userID) else {
            Logger.warning("[Playback] Emby 返回的条目编号不符，未保存观看进度")
            return nil
          }
          guard let data = item.userData else {
            Logger.warning("[Playback] Emby 条目缺少用户数据，未保存观看进度")
            return nil
          }
          return (item, data)
        }
        guard let (_, original) = try await snapshot() else { return }
        try await PlaybackEnd.write(ending: ending) { retry in
          var data = original
          if retry {
            try validateForReading()
            guard let (item, latest) = try await snapshot() else { return }
            try ending?.checkRetry()
            guard item.lastPlayedAt.map({ $0 <= progress.playedAt }) ?? true,
              ["PlaybackPositionTicks", "Played", "LastPlayedDate", "PlayCount"].allSatisfy({ original[$0] == latest[$0] })
            else {
              Logger.info("[Playback] Emby 观看状态已更新，跳过进度补发")
              return
            }
            data = latest
          }
          try Task.checkCancellation()
          data["PlaybackPositionTicks"] = .int(progress.completed ? 0 : EmbyTicks.from(seconds: progress.positionSeconds))
          if progress.completed { data["Played"] = .bool(true) }
          data["LastPlayedDate"] = .string(ISO8601DateFormatter().string(from: progress.playedAt))
          try validateForReading()
          try await client.updateUserData(userID: userID, itemID: progress.itemID, userData: data)
        }
      }
    } catch is CancellationError {
      return
    } catch {
      let reason: String
      if let failure = error as? MediaServerError {
        switch failure.reason {
        case .unauthorized: reason = "认证失败（HTTP 401）"
        case .untrustedRedirect: reason = "重定向已拒绝"
        default: reason = failure.reason.text
        }
      } else {
        reason = APIError.diagnosticCategory(error)
      }
      Logger.warning("[Playback] Emby 观看进度保存未确认（\(reason)）")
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
    case .video, .other, nil: nil
    }
  }

}
