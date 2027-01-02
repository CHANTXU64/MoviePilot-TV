import Foundation

/// 条目能否在 tvOS 打开媒体服务器 App 的结论。详情页「跳转媒体库」和播放失败弹窗共用这一份判断。
nonisolated enum MediaServerAppLinkResult: Equatable {
  /// 能定位到条目的深链。
  case ready(URL)
  /// 当前账号或后端版本不支持跳转。
  case unavailable
  /// 条目所在服务器的类型不支持跳转（或类型认不出）。
  case unsupportedServer
  /// 能打开 App，但给不出定位到条目的深链（如裸 `plex://`）。
  case noItemLink
  /// 读取服务器配置或播放地址失败，没有得出结论。
  case failed

  var url: URL? {
    if case .ready(let url) = self { return url }
    return nil
  }
}

/// 先按配置名和类型判断是否唯一。即使绑定内容损坏，这条记录也参与重名判断。
nonisolated struct MediaServerBindingEntry: Decodable, Sendable {
  let server: String
  let serverType: String
  let binding: EmbyAccountBinding

  /// 只认 MP 的绑定失效回包，普通权限和反代拒绝也可能是 403。
  static func isInvalidation(_ error: Error) -> Bool {
    guard case .confirmedForbidden(statusCode: 403, let message)? = error as? APIError else { return false }
    return message?.trimmingCharacters(in: .whitespacesAndNewlines) == "媒体服务器账号绑定已失效，请重新绑定"
  }

  private enum CodingKeys: String, CodingKey { case server, server_type }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    server = try fields.decode(String.self, forKey: .server)
    serverType = try fields.decode(String.self, forKey: .server_type).lowercased()
    binding = (try? EmbyAccountBinding(from: decoder)) ?? .unreadable
  }
}

/// 媒体服务器相关的 MoviePilot 接口：服务器配置、最新入库、继续观看、入库查询和跳转播放地址。
/// 接口方法只描述业务操作和认证方式；凭据选择、跳转、重登和重发由请求通道统一处理。
extension APIService {
  var playbackAvailability: InAppPlaybackAvailability {
    let policy = accessPolicy
    return InAppPlaybackAvailability(
      canRequestSuperUserEndpoints: canRequestSuperUserEndpoints,
      backendVersion: backendVersion,
      allowsLibraryAccess: policy.canAccessLibraryForReading,
      isLibraryPermissionDenied: policy.isLibraryPermissionDenied)
  }

  func usesMediaServer(_ name: String) -> Bool {
    accountData.mediaServerSelection.contains(name)
  }

  /// 标准版本地库卡片仅返回站内相对地址。-1/-2/-3 分别为海报、背景、缩略图，-4 为分库封面。
  func localMediaArtworkURL(_ path: String) -> URL? {
    guard supportsLocalMediaServer, path.hasPrefix("/api/v1/mediaserver/chapter-image?"),
      usesMediaServer(PlaybackServer.localName),
      let parts = URLComponents(string: path), parts.fragment == nil,
      let query = parts.queryItems,
      let id = query.first(where: { $0.name == "itemid" })?.value,
      id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      let index = query.first(where: { $0.name == "index" })?.value,
      ["-1", "-2", "-3", "-4"].contains(index)
    else { return nil }
    return MediaServerBaseURL.moviePilotResource(
      parts, path: "chapter-image", expected: ["server": PlaybackServer.localName, "itemid": id, "index": index],
      base: baseURL)
  }

  /// 本地库的封面和按文件授权的章节图每次都要重新鉴权。外部服务器的章节图沿用共享缓存。
  func isLocalMediaArtwork(_ url: URL) -> Bool {
    guard url.lastPathComponent == "chapter-image",
      moviePilotImageEndpointSegments(url, baseURL: baseURL) == ["mediaserver", "chapter-image"],
      let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let query = MediaServerBaseURL.moviePilotResourceQuery(parts) else { return false }
    return query.contains {
      ($0.name == "index" && $0.value?.hasPrefix("-") == true)
        || ($0.name == "server" && $0.value == PlaybackServer.localName)
    }
  }

  /// 获取媒体服务器配置
  /// - 对应前端: MoviePilot-Frontend/src/views/setting/AccountSettingSystem.vue, src/views/dashboard/MediaServerLatest.vue 等
  /// - 应用场景: 获取已配置的媒体服务器（Emby/Jellyfin/Plex）列表。该接口是首页仪表盘展示“最新入库”、“正在播放”及“媒体库统计”的基础数据源。
  func fetchMediaServers() async throws -> [MediaServerConf] {
    // API returns { data: { value: [...] } }；上游把 name/type 声明为可选，列表逐条容错。
    let data = try await bearerRequest(endpoint: "/system/setting/MediaServers", semantics: .freshRead)
    let config = try await decodeOrUnwrap(MediaServerConfigList.self, from: data)
    return config.value
  }

  /// 会话内缓存的媒体服务器配置，供首页、详情页判断能否应用内播放，以及播放时连接 Emby。
  /// 配置里有密钥，只保存在内存。`forceRefresh` 重新读取并写回缓存（首页加载、播放失败后核对配置）。
  func fetchCachedMediaServers(forceRefresh: Bool = false) async throws -> [MediaServerConf] {
    guard canRequestSuperUserEndpoints else { throw CancellationError() }
    return try await sessionCachedValue(
      mediaServerConfigCache, key: "MediaServers", forceRefresh: forceRefresh
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      return try await self.fetchMediaServers()
    }
  }

  /// 管理员读取内置库时，临时故障允许沿用旧列表，但下一轮轮询仍要核实。
  var playbackServerConfigNeedsRetry: Bool {
    (canRequestSuperUserEndpoints && mediaServerConfigCache.isRefreshFallback(for: "MediaServers"))
      || ((!canRequestSuperUserEndpoints || supportsLocalMediaServer) && mediaServerConfigCache.isRefreshFallback(for: "clients"))
  }

  /// 外部配置只从管理员配置接口取，内置库只从已确认的标准版客户端名单补齐。
  private func playbackServers(configured: [MediaServerConf], clients: [MediaServerConf]) -> [MediaServerConf] {
    func isLocal(_ server: MediaServerConf) -> Bool {
      PlaybackServer.isMoviePilotLocal(name: server.name, type: server.type)
    }
    if !canRequestSuperUserEndpoints { return supportsLocalMediaServer ? clients : clients.filter { !isLocal($0) } }
    return configured.filter { !isLocal($0) } + (supportsLocalMediaServer ? clients.filter(isLocal) : [])
  }

  /// 只复用当前会话仍有效的完整名单。选择变化时无需另存一份密钥或逐台建立连接。
  var cachedPlaybackServers: [MediaServerConf]? {
    guard isValid, playbackAvailability.canReadMediaRows else { return nil }
    let configured = mediaServerConfigCache.cachedValue(for: "MediaServers")
    let clients = mediaServerConfigCache.cachedValue(for: "clients")
    if canRequestSuperUserEndpoints && configured == nil { return nil }
    if (!canRequestSuperUserEndpoints || supportsLocalMediaServer) && clients == nil { return nil }
    return playbackServers(configured: configured ?? [], clients: clients ?? [])
  }

  /// 保留 MP 的完整配置，供设置页重新选择和核对同号条目。TV 的请求范围在连接池建立目标前应用。
  func playbackServers(forceRefresh: Bool = false, requireComplete: Bool = false) async throws -> [MediaServerConf] {
    guard playbackAvailability.canReadMediaRows else { return [] }
    if requireComplete, needsMediaServerEdition {
      // 未核实的旧版本也可能已经升级，不能按不完整的名单保存显式选择。
      _ = try await fetchSettings()
      guard !needsMediaServerEdition else { throw APIError.requestRejected("未能确认 MoviePilot 发行版，请重试") }
      guard playbackAvailability.canReadMediaRows else { return [] }
    }
    if !forceRefresh, let cachedPlaybackServers {
      try Task.checkCancellation()
      return cachedPlaybackServers
    }
    guard canRequestSuperUserEndpoints else {
      let clients = try await fetchMediaServerClients(forceRefresh: forceRefresh)
      return playbackServers(configured: [], clients: clients)
    }
    guard supportsLocalMediaServer else {
      let configured = try await fetchCachedMediaServers(forceRefresh: forceRefresh)
      return playbackServers(configured: configured, clients: [])
    }
    // 两份回包一起被强刷取代，避免旧配置等到新 /clients 后重新发布。
    let result = try await sessionCachedValue(
      sessionScope.playbackServerReads, key: "catalog", forceRefresh: forceRefresh
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      async let clients = self.localLibraryClients(forceRefresh: forceRefresh)
      let configured = try await self.fetchCachedMediaServers(forceRefresh: forceRefresh)
      let local = try await clients
      return (self.playbackServers(configured: configured, clients: local.servers), local.error)
    }
    // 设置和首页可能共用同一次读取。设置不能把不完整的目录保存成用户的选择。
    if requireComplete, let error = result.clientsError { throw error }
    return result.servers
  }

  private var needsMediaServerEdition: Bool {
    backendVersion.confirmed == nil
      || (loadedSettings == nil && backendVersion.confirmedSupports(Self.localMediaServerMinimumVersion))
  }

  private func localLibraryClients(forceRefresh: Bool) async throws -> (servers: [MediaServerConf], error: (any Error)?) {
    guard supportsLocalMediaServer else { return ([], nil) }
    // 强刷失败时沿用还没过期的上一份，偶发失败不把本地库从首页撤下。
    let previous = mediaServerConfigCache.cachedValue(for: "clients")
    do {
      return (try await fetchMediaServerClients(forceRefresh: forceRefresh), nil)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      Logger.warning("读取内置本地库失败: \(APIError.diagnosticCategory(error))")
      return ((error as? APIError)?.isTemporary == true ? previous ?? [] : [], error)
    }
  }

  /// /clients 只列启用的服务器。即使回包多给了配置字段，也不把它带入非管理员的目录。
  func fetchMediaServerClients(forceRefresh: Bool = false) async throws -> [MediaServerConf] {
    try await sessionCachedValue(
      mediaServerConfigCache, key: "clients", forceRefresh: forceRefresh
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.bearerRequest(semantics: .freshRead) {
        guard self.playbackAvailability.canReadMediaRows else { throw CancellationError() }
        return "/mediaserver/clients"
      }
      let entries = try await self.decodeOrUnwrap([LossyDecodable<MediaServerConf>].self, from: data)
      return try LossyDecodable.validValues(entries).map { client in
        MediaServerConf(name: client.name, type: client.type, enabled: client.enabled ?? FlexibleBool(true))
      }
    }
  }

  /// 保留所有同服记录。连接确认服务器身份后才能判断重名时有没有可沿用的个人绑定。
  func fetchMediaServerBindings() async throws -> [MediaServerBindingEntry] {
    let data = try await bearerRequest(timeoutInterval: MediaServerHTTP.quickTimeout) {
      guard self.accessPolicy.canAccessLibraryForReading else { throw CancellationError() }
      return "/mediaserver/account-bindings"
    }
    let entries = try await decodeOrUnwrap([LossyDecodable<MediaServerBindingEntry>].self, from: data)
    return try LossyDecodable.validValues(entries)
  }

  /// 获取媒体服务器最新入库
  /// - 对应前端: MoviePilot-Frontend/src/views/dashboard/MediaServerLatest.vue
  /// - 应用场景: 首页仪表盘展示最近添加的影片
  func fetchMediaServerLatest(server: String) async throws -> [MediaServerPlayItem] {
    let requestedAt = ContinuousClock.now
    let data = try await bearerRequest(semantics: .freshRead) {
      guard self.accessPolicy.canReadLatestMedia, self.usesMediaServer(server) else { throw CancellationError() }
      return try self.buildEndpoint(path: "/mediaserver/latest", params: ["server": server])
    }
    let rows = try await decodeOrUnwrap([MediaServerPlayItem].self, from: data)
    guard usesMediaServer(server) else { throw CancellationError() }
    reconcileFavorites(rows, server: server, requestedAt: requestedAt)
    return rows
  }

  /// 获取媒体服务器「继续观看」（后端叫正在播放）条目
  /// - 对应前端: MoviePilot-Frontend/src/views/dashboard/MediaServerPlaying.vue（`mediaserver/playing`）
  /// - 应用场景: 媒体库页「继续观看」行。条目是电影或单集，带 `percent` 已播放百分比；
  ///   剧集的 `title` 是剧名、`subtitle` 是「S2:5 - 集名」（Plex 为「S2:E5 - 集名」），不是年份。
  /// - 备注: 接口与字段自 v3.0.4 起未变，各台已启用服务器分别读取，由调用方按行选择服务器。
  func fetchMediaServerPlaying(server: String, count: Int) async throws -> [MediaServerPlayItem] {
    let requestedAt = ContinuousClock.now
    let data = try await bearerRequest {
      guard self.accessPolicy.canAccessLibraryForReading, self.usesMediaServer(server) else { throw CancellationError() }
      return try self.buildEndpoint(path: "/mediaserver/playing", params: ["server": server, "count": String(count)])
    }
    let rows = try await decodeOrUnwrap([MediaServerPlayItem].self, from: data)
    guard usesMediaServer(server) else { throw CancellationError() }
    reconcileFavorites(rows, server: server, requestedAt: requestedAt)
    return rows
  }

  private func reconcileFavorites(_ rows: [MediaServerPlayItem], server: String, requestedAt: ContinuousClock.Instant) {
    guard canUseFavorites, !Task.isCancelled else { return }
    let favorites = sessionScope.favorites
    for item in rows {
      let target = item.favoriteTarget(on: server)
      favorites.reconcileCard(item.favorite, for: target, requestedAt: requestedAt)
    }
  }

  /// v3.2.10 起可读条目详情。较早的直连播放版本还没有 MP 播放通道。
  func fetchLibraryMovie(on server: MediaLibraryServer, itemID: String, refresh: Bool) async throws -> MoviePilotMediaItem {
    let data = try await libraryData(
      on: server, path: "/mediaserver/detail", params: ["server": server.name, "itemid": itemID], forceRefresh: refresh)
    return try await decodeOrUnwrap(MoviePilotMediaItem.self, from: data)
  }

  func canBrowseLibrary(on server: MediaLibraryServer) -> Bool {
    isValid && playbackAvailability.canBrowseLibraries
      && sessionScope.playbackCoordinator.isCurrentDestination(server.destination)
  }

  /// MP 只用配置名寻址。重登重发和接收结果时，配置名仍须指向原来的服务器和用户。
  func libraryData(
    on server: MediaLibraryServer, path: String, params: [String: String?], forceRefresh: Bool = false
  ) async throws -> Data {
    let data = try await bearerRequest(semantics: forceRefresh ? .freshRead : .read) {
      guard self.canBrowseLibrary(on: server) else { throw CancellationError() }
      return try self.buildEndpoint(path: path, params: params)
    }
    guard canBrowseLibrary(on: server) else { throw CancellationError() }
    return data
  }

  /// 一台媒体服务器上的库，只取 MoviePilot 里设为同步的，不含音乐库和不能单独浏览的库。
  /// - 对应前端: MoviePilot-Frontend/src/views/dashboard/MediaServerLibrary.vue（`mediaserver/library`）
  /// - 应用场景: 媒体库页「我的媒体库」、下面每个库的行，以及设置里的「媒体库与顺序」
  /// - 备注: 后端每次都逐个库统计数量，比较慢，所以在会话里记住一会儿，不跟着首页轮询。
  func fetchMediaServerLibraries(server: MediaLibraryServer, forceRefresh: Bool = false) async throws -> [MediaServerLibrary] {
    guard canBrowseLibrary(on: server) else { throw CancellationError() }
    return try await sessionCachedValue(
      sessionScope.mediaServerLibrariesCache, key: server, forceRefresh: forceRefresh
    ) { [weak self] in
      guard let self else { throw CancellationError() }
      let data = try await self.libraryData(
        on: server, path: "/mediaserver/library", params: ["server": server.name, "hidden": "true"],
        forceRefresh: forceRefresh)
      let entries = try await self.decodeListResponse([LossyDecodable<MediaServerLibrary>].self, from: data)
      guard self.canBrowseLibrary(on: server) else { throw CancellationError() }
      return try LossyDecodable.validValues(entries).filter { $0.kind != nil && $0.canBrowse }
    }
  }

  /// 按排序、筛选和搜索词分页读取一个库（或库里的一个合集）的内容。
  /// - 对应前端: MoviePilot-App 的媒体库浏览页（`mediaserver/browse`），Web 没有这个页面
  /// - 应用场景: 媒体库页每个库的行、库和合集的浏览页
  /// - 备注: v3.2.10 起才有，入口由 `InAppPlaybackAvailability.canBrowseLibraries` 控制。
  func browseMediaServer(_ query: MediaServerBrowseQuery) async throws -> MediaServerBrowsePage {
    let requestedAt = ContinuousClock.now
    let data = try await libraryData(on: query.server, path: "/mediaserver/browse", params: query.params)
    let page = try await decodeListResponse(MediaServerBrowsePage.self, from: data)
    guard canBrowseLibrary(on: query.server) else { throw CancellationError() }
    if canUseFavorites, !Task.isCancelled {
      for row in page.items where row.server == nil || row.server == query.server.name {
        let target = FavoriteTarget(server: query.server.name, itemID: row.itemID, serverType: row.serverType,
          destination: query.server.destination)
        sessionScope.favorites.reconcileCard(row.favorite, for: target, requestedAt: requestedAt)
      }
    }
    return page
  }

  /// v3.3.6 起提供当前账号和筛选范围下的全库索引。合集没有对应的 parent_id 参数。
  func canReadLibraryIndex(_ query: MediaServerBrowseQuery) -> Bool {
    query.parentID == nil && query.options.sort == .name
      && backendVersion.supportsReading(MediaLibraryNameIndex.minimumVersion) && canBrowseLibrary(on: query.server)
  }

  func fetchLibraryIndex(_ query: MediaServerBrowseQuery, refresh: Bool = false) async throws -> MediaLibraryNameIndex {
    let data = try await bearerRequest(semantics: .freshRead) {
      guard self.canReadLibraryIndex(query) else { throw CancellationError() }
      return try self.buildEndpoint(path: "/mediaserver/browse/index", params: query.indexParams(refresh: refresh))
    }
    let index = try await decodeOrUnwrap(MediaLibraryNameIndex.self, from: data)
    guard canReadLibraryIndex(query) else { throw CancellationError() }
    return index
  }

  /// 一个库能筛选的风格和年份。
  /// - 对应前端: 同 `browseMediaServer`（`mediaserver/filters`）
  /// - 备注: v3.2.10 起才有；后端读不到媒体服务器时也回空列表。
  func fetchMediaServerFilters(server: MediaLibraryServer, libraryID: String) async throws -> MediaServerFilterOptions {
    guard canBrowseLibrary(on: server) else { throw CancellationError() }
    let result = try await sessionCachedValue(
      sessionScope.reads.filters, key: .init(server: server, libraryID: libraryID)
    ) {
      let data = try await self.libraryData(
        on: server, path: "/mediaserver/filters", params: ["server": server.name, "library_id": libraryID])
      return try await self.decodeOrUnwrap(MediaServerFilterOptions.self, from: data)
    }
    guard canBrowseLibrary(on: server) else { throw CancellationError() }
    return result
  }

  /// 查询媒体是否已入库，返回媒体服务器中的条目（MoviePilot 媒体库同步表），未入库为 nil。
  /// - 对应前端: MoviePilot-Frontend/src/components/cards/MediaCard.vue (handleCheckExists)、
  ///   MoviePilot-Frontend/src/views/discover/MediaDetailView.vue（`existsItemId`，用于“播放”按钮）
  /// - 应用场景: 电影详情页订阅按钮展示入库状态；应用内播放入口和媒体库跳转
  /// - 备注: v3.0.1 起该接口的 `success` 恒为 `true`，命中与否只体现在 `data.item`
  ///   （Web 读 `result.item?.id`）；v2 才把命中结果放在 `success` 上。两者都以 `data.item.id` 为准。
  ///   v3.2.6 起 `data.item.server` 是条目所属服务器的配置名称，与 ID 取自同一条记录；更早的版本或旧缓存没有这个键，
  ///   这时配置多台服务器需要调用方逐台确认归属。服务器名称只是候选，不代替逐台查找。
  func fetchMediaServerItemRef(media: MediaInfo, sourceSeason: Int? = nil) async throws -> MediaServerItemRef? {
    guard accessPolicy.canCheckLibraryExists else { return nil }
    let spec = backendEndpoints.mediaServerExistsEndpoint(identity: media.identity, media: media)
    var params = spec.params
    if let sourceSeason { params["season"] = String(sourceSeason) }
    let endpoint = try buildEndpoint(path: spec.path, params: params)
    return try await sessionCachedValue(sessionScope.reads.existence, key: .init(endpoint, media: media)) {
      try await self.readMediaServerItemRef(media: media, sourceSeason: sourceSeason)
    }
  }

  private func readMediaServerItemRef(media: MediaInfo, sourceSeason: Int?) async throws -> MediaServerItemRef? {
    struct MediaServerExistsData: Decodable {
      let item: [String: String]?
    }
    let identity = media.identity
    var endpoints = backendEndpoints
    let data = try await bearerRequest {
      guard self.accessPolicy.canCheckLibraryExists else { throw CancellationError() }
      endpoints = backendEndpoints
      let spec = endpoints.mediaServerExistsEndpoint(identity: identity, media: media)
      var params = spec.params
      if let sourceSeason { params["season"] = String(sourceSeason) }
      return try buildEndpoint(path: spec.path, params: params)
    }
    let result: MediaServerExistsData
    guard type(of: endpoints) == type(of: backendEndpoints) else { throw CancellationError() }
    if endpoints.mediaServerExistsHitIsSuccessFlag {
      // v2 用 success 表示是否入库，未入库不是错误；v3 的 success 恒为 true，走原解包。
      let response = try JSONDecoder().decode(ApiResponse<MediaServerExistsData>.self, from: data)
      if response.success == false {
        Logger.debug("[MediaServerExists] success=false，按未入库处理（v2 语义）")
        return nil
      }
      guard let unwrapped = response.data else { return nil }
      result = unwrapped
    } else {
      result = try await decodeOrUnwrap(MediaServerExistsData.self, from: data)
    }
    guard let itemID = trimmedNonEmpty([result.item?["id"]]) else { return nil }
    return MediaServerItemRef(itemID: itemID, server: trimmedNonEmpty([result.item?["server"]]))
  }

  /// 换票后要等当前凭据确认发行版，不能沿用上一份凭据的按名查询能力。
  private var supportsNamedPlayLink: Bool {
    supportsLocalMediaServer && backendVersion.supportsReadScope(since: "v3.4.0")
  }

  /// 媒体服务器上这个条目的播放页面地址和服务器类型，详情页生成「跳转媒体库」深链用。
  /// - 对应前端: MoviePilot-Frontend/src/views/discover/MediaDetailView.vue（`playMediaServerItem`，`mediaserver/play/{itemid}`）
  /// 标准版 v3.4.0 起按来源定位。Lite 仍只接收条目号并逐台查找。
  func fetchMediaServerPlayLink(itemID: String, server: String? = nil) async throws -> MediaServerPlayLink {
    guard let encoded = encodeMediaIDPathSegment(itemID), !encoded.isEmpty else { throw APIError.invalidURL }
    // 重登后若已切到 Lite，不能把指定来源的查询重发成逐台查找。
    let scopedServer = supportsNamedPlayLink ? server : nil
    let selection = accountData.mediaServerSelection
    let data = try await bearerRequest {
      guard self.accessPolicy.canAccessLibraryForReading,
        selection == self.accountData.mediaServerSelection, server.map(self.usesMediaServer) != false,
        scopedServer == nil || self.supportsNamedPlayLink else { throw CancellationError() }
      return try self.buildEndpoint(path: "/mediaserver/play/\(encoded)", params: ["server": scopedServer])
    }
    return try await decodeOrUnwrap(MediaServerPlayLink.self, from: data)
  }

  /// 条目在 tvOS 上能否打开媒体服务器 App，以及要打开的深链。详情页「跳转媒体库」按钮和播放失败弹窗都走这里：
  /// 账号可读媒体库、服务器类型支持、`/mediaserver/play` 给出能定位条目的深链，三者同时成立才算能跳。
  func resolveMediaServerAppURL(
    serverName: String?, itemID: String, serverID: String? = nil
  ) async -> MediaServerAppLinkResult {
    let selection = accountData.mediaServerSelection
    guard playbackAvailability.canReadMediaRows, serverName.map(usesMediaServer) != false else { return .unavailable }
    do {
      let servers = try await playbackServers()
      guard playbackAvailability.canReadMediaRows, selection == accountData.mediaServerSelection else { return .unavailable }
      // 老版和 Lite 的无来源跳转会在 MP 上逐台查询，不能借此访问 TV 已排除的服务器。
      if servers.contains(where: { $0.isEnabled && !selection.contains($0.name) }) {
        guard supportsNamedPlayLink, let name = serverName, name.nilIfBlank != nil else { return .noItemLink }
      }
      guard let serverType = MediaLibraryAppLink.serverType(named: serverName, in: servers),
        MediaLibraryAppLink.isSupported(serverType: serverType)
      else { return .unsupportedServer }
      if serverID != nil, serverType != .emby { return .noItemLink }
      // 无连接编号时，多台服务器间的同号条目只能用支持按名称限定来源的接口区分。
      let enabled = servers.filter(\.isEnabled)
      let requiresNamedServer = serverType == .emby && serverID == nil && enabled.count > 1
      if requiresNamedServer {
        guard supportsNamedPlayLink, let serverName, serverName.nilIfBlank != nil,
          enabled.filter({ $0.name == serverName }).count == 1
        else { return .noItemLink }
      }
      guard let url = try await fetchMediaServerPlayLink(itemID: itemID, server: serverName).appURL(serverType: serverType)
      else { return .noItemLink }
      guard selection == accountData.mediaServerSelection else { return .unavailable }
      if requiresNamedServer && !supportsNamedPlayLink { return .noItemLink }
      // 核对最终传给 App 的目标，包含从网页链接的片段补出的编号。
      if serverType == .emby {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        guard query?.first(where: { $0.name == "itemId" })?.value == itemID else { return .noItemLink }
        let linkedServer = query?.first(where: { $0.name == "serverId" })?.value
        if let serverID, linkedServer != serverID { return .noItemLink }
        // 配置名只用于 MP 查询。交给 Emby App 的链接也要能区分不同 Emby 上的同号条目。
        if linkedServer == nil, enabled.filter({ $0.type.lowercased() == "emby" }).count > 1 { return .noItemLink }
      }
      return playbackAvailability.canReadMediaRows ? .ready(url) : .unavailable
    } catch is CancellationError {
      return .unavailable
    } catch {
      Logger.warning("读取媒体服务器播放地址失败: \(error.localizedDescription)")
      return .failed
    }
  }
}

extension APIService {
  /// 同一份按季映射用于补全播放清单和检查手动标记范围。空结果不证明文件只含一集。
  func libraryEpisodeMap(
    series id: String, season: Int, on server: PlaybackServer, timeout: TimeInterval?, validate: () throws -> Void
  ) async throws -> PlaybackItemCache.SeasonMap {
    let invalid = MediaServerError(server: server.name, operation: .readEpisodes, reason: .invalidResponse)
    guard !id.isEmpty, id != ".", id != "..", let segment = encodeMediaIDPathSegment(id),
      season >= 0, server.name.nilIfBlank == server.name else { throw invalid }
    var parts = URLComponents()
    parts.percentEncodedPath = "/mediaserver/episodes/\(segment)/\(season)"
    appendPercentEncodedQueryParams(to: &parts, params: ["server": server.name])
    guard let endpoint = parts.string else { throw APIError.invalidURL }
    let data = try await bearerRequest(semantics: .freshRead, timeoutInterval: timeout) {
      guard self.accessPolicy.canAccessLibraryForReading else { throw CancellationError() }
      try validate()
      return endpoint
    }
    try validate()
    let raw = try await decodeOrUnwrap([String: String].self, from: data)
    try validate()
    var entries: [Int: String] = [:]
    for (key, value) in raw {
      guard let number = Int(key), number >= 0, String(number) == key, value.nilIfBlank == value else {
        throw invalid
      }
      entries[number] = server.playbackItemID(value)
    }
    return PlaybackItemCache.SeasonMap(entries)
  }
}
