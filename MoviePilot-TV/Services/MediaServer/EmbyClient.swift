import Foundation

/// Emby 请求失败。错误里不带 URL：流地址和请求可能含密钥，不能经错误描述进入日志或提示。
nonisolated enum EmbyClientError: LocalizedError, Equatable {
  /// 连接失败；`transportSecurity` 表示被系统 ATS 拦截（http 域名地址）。
  case unreachable(transportSecurity: Bool)
  /// https 证书不受信任，或加密连接建立失败。
  case certificate
  case http(Int)
  case invalidResponse
  case untrustedRedirect(RedirectFailure)
  case invalidURL

  var errorDescription: String? {
    switch self {
    case .unreachable(true):
      return "系统不允许连接 http 域名地址，请为 Emby 配置 https 地址或内网 IP"
    case .unreachable(false):
      return "无法连接 Emby"
    case .certificate:
      return "Emby 的 https 证书不受信任或加密连接失败"
    case .http(let status):
      return "Emby 返回错误（HTTP \(status)）"
    case .invalidResponse:
      return "Emby 返回的数据无法识别"
    case .untrustedRedirect(let failure):
      return failure.message
    case .invalidURL:
      return "Emby 地址无效"
    }
  }

  /// 按接下来怎么处理分类，见 `MediaServerError.Reason`。
  var reason: MediaServerError.Reason {
    switch self {
    case .unreachable(true): .transportSecurity
    case .unreachable(false): .unreachable
    case .certificate: .certificate
    case .http(400): .badRequest
    case .http(401): .unauthorized
    case .http(403): .forbidden
    case .http(404): .notFound
    case .http(let status) where (500..<600).contains(status): .serverError(status)
    case .http(let status): .status(status)
    case .invalidResponse: .invalidResponse
    case .untrustedRedirect(let failure): .untrustedRedirect(failure)
    case .invalidURL: .invalidURL
    }
  }
}

/// 直接访问 Emby 的最小客户端，只供 Emby 适配器（`EmbyServerConnection`）使用。地址与密钥来自 MoviePilot 媒体服务器配置，
/// 和 MoviePilot 会话无关；实例创建后不再变化，播放结束时的上报沿用开播时的地址和密钥。
struct EmbyClient {
  let baseURL: URL
  let deviceID: String
  private let apiKey: String
  private let session: URLSession
  var panelRead: PlaybackPanelRead?
  /// 连接池按本次借用的服务器身份提供，逐次校验同一操作中的翻页、补查和重试。
  var validateRequest: (@MainActor @Sendable () throws -> Void)?
  /// 只给本次连接副本首次定位用，后续请求共享面板的剩余时间。
  @MainActor final class AddressProbe {
    nonisolated deinit {}

    private var checked = false
    func claim() -> Bool {
      defer { checked = true }
      return !checked
    }
  }
  var addressProbe: AddressProbe?

  private func lookupTimeout(_ requested: TimeInterval?) -> TimeInterval? {
    guard let panelRead else { return requested }
    return addressProbe?.claim() == true ? min(Self.quickTimeout, panelRead.requestTimeout) : panelRead.requestTimeout
  }

  init(
    baseURL: URL, apiKey: String, deviceID: String = PlaybackDevice.id,
    session: URLSession = MediaServerHTTP.sharedSession
  ) {
    self.baseURL = baseURL
    self.apiKey = apiKey
    self.deviceID = deviceID
    self.session = session
  }

  // MARK: - 地址

  /// 在根地址（含反代前缀）后追加路径段；每段按不透明 ID 编码一次。
  func url(_ segments: [String], query: [String: String?] = [:]) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw EmbyClientError.invalidURL
    }
    var path = components.percentEncodedPath
    while path.hasSuffix("/") { path.removeLast() }
    for segment in segments {
      guard let encoded = encodeMediaIDPathSegment(segment), !encoded.isEmpty else {
        throw EmbyClientError.invalidURL
      }
      path += "/" + encoded
    }
    components.percentEncodedPath = path
    components.percentEncodedQuery = nil
    appendPercentEncodedQueryParams(to: &components, params: query)
    guard let url = components.url else { throw EmbyClientError.invalidURL }
    return url
  }

  /// 条目图片地址。Emby 的图片接口不需要登录，地址里不带密钥；`tag` 是图片版本，换图后地址跟着变，缓存不会用到旧图。
  func imageURL(itemID: String, type: String, tag: String) -> URL? {
    try? url(["Items", itemID, "Images", type], query: ["tag": tag, "maxWidth": "1280", "quality": "90"])
  }

  /// 章节截图地址，规则同 `imageURL`。
  func chapterImageURL(itemID: String, index: Int, tag: String) -> URL? {
    try? url(["Items", itemID, "Images", "Chapter", String(index)], query: ["tag": tag, "maxWidth": "640", "quality": "90"])
  }

  /// 只取本次已选版本的目标地址。服务器密钥既不能附加，也不能由片源带去第三方。
  func strmURL(for version: PlaybackVersion, source: EmbyMediaSource) -> Result<URL, STRMOmission>? {
    let hasSTRMPath = version.item.path?.lowercased().hasSuffix(".strm") == true
    guard source.isUnresolvedSTRM || (version.source.itemID == version.item.id && hasSTRMPath)
    else { return source.isRemote || hasSTRMPath ? .failure(.notIdentified) : nil }
    guard version.uniqueSourceID == source.id else { return .failure(.ambiguousVersion) }
    guard case .success(let url) = source.directSTRMCandidate else { return source.directSTRMCandidate }
    // 原生 HLS 不提供逐跳校验，已知播放列表直接交给 Emby 取流。
    guard !PlaybackPayload.isPlaylist(container: source.container, url: url) else { return .failure(.playlist) }
    guard !apiKey.isEmpty, url.absoluteString.range(of: apiKey, options: .caseInsensitive) == nil,
      let decoded = url.absoluteString.removingPercentEncoding,
      decoded.range(of: apiKey, options: .caseInsensitive) == nil
    else { return .failure(.credentials) }
    return .success(url)
  }

  /// 直接播放原文件的流地址。密钥放在 query 里，此地址不得写入日志。
  func directStreamURL(
    itemID: String, selection: EmbyDirectPlay.Selection, playSessionID: String?
  ) throws -> URL {
    try url(
      ["Videos", itemID, selection.fileExtension.map { "stream.\($0)" } ?? "stream"],
      query: [
        "Static": "true",
        "MediaSourceId": selection.source.id,
        "PlaySessionId": playSessionID,
        "DeviceId": deviceID,
        "api_key": apiKey,
      ])
  }

  /// 外挂字幕流在 `MediaStreams` 里给的交付地址（`DeliveryUrl`）。
  ///
  /// Emby 实测给的是带真实 `api_key` 的相对路径（如
  /// `/Videos/400105/mediasource_400105/Subtitles/5/0/Stream.srt?api_key=...`）：
  /// 相对地址接在配置地址（含反代前缀）后面，去掉所有 `api_key` / `apikey`，只补一个本机密钥；
  /// 绝对地址原样使用，不改路径和 query，也不带本机密钥（不能把凭据发给别的主机）。
  /// 地址不合法时返回 nil，调用方跳过这一条字幕，不影响播放。
  func subtitleURL(deliveryURL: String) -> URL? {
    let raw = deliveryURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return nil }

    // 绝对地址只接受 http(s) 且主机非空，原样使用（不改路径和 query，也不带本机密钥）。
    // `URL(string:)` 对非法字符会编码或返回 nil，不会像 percentEncodedPath 的 setter 那样 trap。
    if URL(string: raw)?.scheme != nil { return MediaServerBaseURL.httpURL(raw) }
    guard let resolved = MediaServerBaseURL.resolve(raw, under: baseURL) else { return nil }
    guard var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false) else {
      return nil
    }
    components.fragment = nil
    var items = (components.queryItems ?? []).filter {
      let name = $0.name.lowercased()
      return name != "api_key" && name != "apikey"
    }
    items.append(URLQueryItem(name: "api_key", value: apiKey))
    guard let query = Self.percentEncodedQuery(items) else { return nil }
    components.percentEncodedQuery = query
    return components.url
  }

  /// 把 query 项编码成 percent-encoded 字符串：`+`、`&`、`=` 都要转义，避免被当成空格或参数分隔符。
  private static func percentEncodedQuery(_ items: [URLQueryItem]) -> String? {
    var pairs: [String] = []
    for item in items {
      guard let name = encodeURIComponent(item.name), let value = encodeURIComponent(item.value ?? "") else {
        return nil
      }
      pairs.append("\(name)=\(value)")
    }
    return pairs.joined(separator: "&")
  }

  /// 直接请求视频流时要带的密钥，不拼进地址。
  var streamHeaders: [String: String] { ["X-Emby-Token": apiKey] }

  // MARK: - 接口

  static let quickTimeout: TimeInterval = MediaServerHTTP.quickTimeout

  func publicSystemInfo(timeout: TimeInterval = quickTimeout) async throws -> EmbyPublicSystemInfo {
    let data = try await send(url(["System", "Info", "Public"]), timeout: timeout)
    return try await Self.decode(EmbyPublicSystemInfo.self, from: data)
  }

  func users() async throws -> [EmbyUser] {
    let data = try await send(url(["Users"]))
    return try await Self.decode([EmbyUser].self, from: data)
  }

  /// 404 或返回了其他条目时，所请求的条目不可用。播放和进度写回都不能借用其他条目的数据。
  func item(id: String, userID: String, timeout: TimeInterval? = nil) async throws -> EmbyItem? {
    do {
      return try await checkedItem(id: id, userID: userID, timeout: timeout)
    } catch EmbyClientError.http(404) {
      return nil
    }
  }

  /// 进度写回需区分 HTTP 404、响应条目不符和缺少用户数据。
  func checkedItem(id: String, userID: String, timeout: TimeInterval? = nil) async throws -> EmbyItem? {
    let data = try await send(url(["Users", userID, "Items", id]), timeout: lookupTimeout(timeout))
    let item = try await Self.decode(EmbyItem.self, from: data)
    return item.id == id ? item : nil
  }

  func localTrailers(itemID: String, userID: String) async throws -> [EmbyItem] {
    let data = try await send(url(["Users", userID, "Items", itemID, "LocalTrailers"]), timeout: Self.quickTimeout)
    let trailers = try await Self.decode([LossyDecodable<EmbyItem>].self, from: data)
    return try LossyDecodable.validValues(trailers).filter {
      $0.type == "Trailer" && $0.id.nilIfBlank != nil && $0.id != itemID && $0.locationType?.lowercased() != "virtual"
    }
  }

  /// 分段列表必须完整，跳过无法解码的项会改变后续段的位置。
  func additionalParts(itemID: String, userID: String) async throws -> [EmbyAdditionalPart] {
    let data = try await send(
      url(["Videos", itemID, "AdditionalParts"], query: ["UserId": userID, "Fields": "Chapters"]),
      timeout: panelRead?.requestTimeout ?? Self.quickTimeout)
    return try await Self.decode(AdditionalParts.self, from: data).items
  }

  nonisolated private struct AdditionalParts: Decodable, Sendable {
    let items: [EmbyAdditionalPart]
    enum CodingKeys: String, CodingKey { case items = "Items" }
  }

  /// 批量补查清单外的副本。电影需要和外部编号查询一致的版本、分卷及进度字段。
  func items(
    ids: [String], userID: String, includingMediaSources: Bool = false, timeout: TimeInterval? = nil
  ) async throws -> [EmbyItem] {
    let fields = includingMediaSources ? Self.searchFields(true) : "ProviderIds,DateCreated"
    let data = try await send(
      url(["Users", userID, "Items"], query: ["Ids": ids.joined(separator: ","), "Fields": fields]),
      timeout: panelRead?.requestTimeout ?? timeout)
    return try await Self.decode(EmbyItemsPage.self, from: data).items
  }

  private static func searchFields(_ includingMediaSources: Bool) -> String {
    "ProviderIds,Overview,PremiereDate,PartCount,Path" + (includingMediaSources ? ",MediaSources,UserDataLastPlayedDate" : "")
  }

  /// 按外部编号找条目（`AnyProviderIdEquals`，如 `tmdb.12345`），返回的是这台服务器自己的条目 ID。
  /// 不认识这个参数的服务器会返回不相干的条目，调用方须再核对返回条目的类型和编号。
  /// 带上简介和首播日期，MoviePilot 缺展示信息时用。
  /// 起播需要条目路径来识别已经解析出真实容器的 STRM。电影详情页额外读取版本列表和最后播放时间，
  /// 用正片片长计算进度，合并同一文件的多个版本，并从几份文件中选出最近看的那份。
  func items(
    withAnyProviderID keys: [String], type: String?, userID: String, includingMediaSources: Bool = false,
    timeout: TimeInterval? = nil
  ) async throws -> (items: [EmbyItem], hasMore: Bool) {
    let fields = Self.searchFields(includingMediaSources)
    let matches = Set(keys.map { $0.lowercased() })
    let limit = 20
    @MainActor @Sendable
    func fetch(_ start: Int) async throws -> EmbyItemsPage {
      let data = try await send(
        url(["Users", userID, "Items"], query: [
          "Recursive": "true", "AnyProviderIdEquals": keys.joined(separator: ","),
          "IncludeItemTypes": type, "Fields": fields, "Limit": String(limit),
          "StartIndex": start == 0 ? nil : String(start),
        ]), timeout: start == 0 ? lookupTimeout(timeout) : panelRead?.requestTimeout)
      return try await Self.decode(EmbyItemsPage.self, from: data)
    }
    var seen = Set<String>()
    var result: [EmbyItem] = []
    var offset = 0
    var incomplete = false
    var page = try await fetch(0)
    while true {
      try Task.checkCancellation()
      let new = page.items.filter { seen.insert($0.id).inserted }
      result += new
      offset += page.rawCount
      if panelRead != nil, new.count < page.rawCount { incomplete = true }
      let more = page.total.map { offset < $0 } ?? (page.rawCount == limit)
      guard more else { return (result, incomplete) }
      // 有的服务忽略编号过滤或分页。只在这一页确实返回新命中时继续。
      guard let panelRead, new.contains(where: { item in
        ExternalMediaID.normalizedTable(item.providerIDs).contains { matches.contains("\($0.key).\($0.value)".lowercased()) }
      }) else { return (result, true) }
      // 后页不能耗尽首批文件建立集索引和发布的时间，预留本轮剩余时间的一成，最多一秒。
      let remaining = panelRead.remaining
      guard remaining > .zero else { return (result, true) }
      let next: Result<EmbyItemsPage, Error>? = await PlaybackMetadataLookup.withinTimeout(
        remaining - min(.seconds(1), remaining / 10)
      ) { [offset] in
        do { return .success(try await fetch(offset)) } catch { return .failure(error) }
      }
      try Task.checkCancellation()
      guard let next else { return (result, true) }
      do {
        page = try next.get()
      } catch let error as EmbyClientError {
        switch error {
        case .http(401), .http(403): throw error
        case .unreachable(false), .invalidResponse, .http: return (result, true)
        default: throw error
        }
      }
    }
  }

  /// 剧集的全部集（按 Emby 顺序，带用户观看数据、外部编号、文件路径和首播日期），不含缺失的集。
  /// 单集对应（见 `EpisodeMatching.swift`）先看 `ProviderIds.Tmdb`（TMDB 单集 ID），没有时拿路径对整理记录、按季号集号和首播日期对。
  /// 列表里的用户数据默认没有最后播放时间，要在 `Fields` 里点名 `UserDataLastPlayedDate` 才给：同一集一份看完、
  /// 一份看到一半时靠它分辨是不是重新在看（见 `PlaybackEpisodeProgress`），不为此逐集另发请求。
  func episodes(seriesID: String, userID: String) async throws -> [EmbyItem] {
    let data = try await send(
      url(
        ["Shows", seriesID, "Episodes"],
        query: [
          "UserId": userID, "IsMissing": "false",
          "Fields": "ProviderIds,Path,PremiereDate,Overview,UserDataLastPlayedDate,PartCount",
        ]), timeout: panelRead?.requestTimeout)
    return try await Self.decode(EmbyItemsPage.self, from: data).items
  }

  /// 声明这些类型的内容都可以直接播放。直播和点播共用。
  static func deviceProfile(directPlay types: [String] = ["Video"]) -> JSONValue {
    .object([
      "Name": .string("MoviePilot-TV"),
      "MaxStreamingBitrate": .int(200_000_000),
      "MaxStaticBitrate": .int(200_000_000),
      "DirectPlayProfiles": .array(types.map { .object(["Type": .string($0)]) }),
      "TranscodingProfiles": .array([]),
      "ContainerProfiles": .array([]),
      "CodecProfiles": .array([]),
      "SubtitleProfiles": .array([
        .object(["Format": .string("srt"), "Method": .string("Embed")]),
        // Emby 把内嵌 SRT 的 Codec 报成 subrip；只声明 srt 时它会把内嵌流按外挂交付。
        .object(["Format": .string("subrip"), "Method": .string("Embed")]),
        .object(["Format": .string("ass"), "Method": .string("Embed")]),
        .object(["Format": .string("ssa"), "Method": .string("Embed")]),
        .object(["Format": .string("pgssub"), "Method": .string("Embed")]),
        .object(["Format": .string("mov_text"), "Method": .string("Embed")]),
        // 外挂字幕文件按播放器能读的原格式交付，Emby 才会在 `MediaStreams` 里给 `DeliveryUrl`。
        // 只声明引擎能播的格式；VobSub（`.idx` + `.sub`）引擎只支持本地文件，不声明。
        .object(["Format": .string("srt"), "Method": .string("External")]),
        .object(["Format": .string("subrip"), "Method": .string("External")]),
        .object(["Format": .string("ass"), "Method": .string("External")]),
        .object(["Format": .string("ssa"), "Method": .string("External")]),
        .object(["Format": .string("vtt"), "Method": .string("External")]),
        .object(["Format": .string("pgssub"), "Method": .string("External")]),
      ]),
    ])
  }

  /// 声明任何视频都可以直接播放（播放器直连原文件），并关闭重新封装和转码，
  /// Emby 不会为此启动转码任务。
  func playbackInfo(itemID: String, userID: String, isPlayback: Bool = true) async throws -> EmbyPlaybackInfo {
    let bitrate = "200000000"
    let target = try url(
      ["Items", itemID, "PlaybackInfo"],
      query: [
        "UserId": userID,
        "IsPlayback": isPlayback ? "true" : "false",
        "AutoOpenLiveStream": "false",
        "MaxStreamingBitrate": bitrate,
        "EnableDirectPlay": "true",
        "EnableDirectStream": "false",
        "EnableTranscoding": "false",
      ])
    let data = try await send(
      target, semantics: .queryPost, body: .object(["DeviceProfile": Self.deviceProfile()]),
      timeout: panelRead?.requestTimeout)
    return try await Self.decode(EmbyPlaybackInfo.self, from: data)
  }

  enum PlaybackEvent {
    case start, progress, stopped

    var pathSegments: [String] {
      switch self {
      case .start: return ["Sessions", "Playing"]
      case .progress: return ["Sessions", "Playing", "Progress"]
      case .stopped: return ["Sessions", "Playing", "Stopped"]
      }
    }
  }

  /// 播放状态上报，让 Emby 后台显示“正在播放”。
  func report(_ event: PlaybackEvent, body: [String: JSONValue]) async throws {
    _ = try await send(url(event.pathSegments), semantics: .mutation(method: "POST"), body: .object(body))
  }

  /// 直接写入用户观看数据（续播点、已看完）。系统密钥上报的播放状态可能不归属任何用户，续播点以此为准。
  func updateUserData(userID: String, itemID: String, userData: [String: JSONValue]) async throws {
    _ = try await send(
      url(["Users", userID, "Items", itemID, "UserData"]), semantics: .mutation(method: "POST"), body: .object(userData),
      forProgress: true)
  }

  /// 可选的媒体库和各自的文件夹（MoviePilot 叫 Emby 刷新时也按它找媒体库）。
  func mediaFolders() async throws -> [EmbyMediaFolder] {
    let data = try await send(url(["Library", "SelectableMediaFolders"]))
    return try await Self.decode(EmbyMediaFolderList.self, from: data).folders
  }

  /// 各媒体库的文件夹和元数据来源配置（要管理员权限的密钥）。和 MoviePilot 一样读 `Library/VirtualFolders/Query`
  /// （回包的 `Items`）；没有这个接口（404）的旧版 Emby 退回 `Library/VirtualFolders`（顶层数组）。
  func virtualFolders() async throws -> [MediaLibraryProfile] {
    let data: Data
    do {
      data = try await send(url(["Library", "VirtualFolders", "Query"]))
    } catch EmbyClientError.http(404) {
      data = try await send(url(["Library", "VirtualFolders"]))
    }
    return try await Self.decode(EmbyVirtualFolderList.self, from: data).profiles
  }

  /// 重新扫描一个条目（一部剧或一个媒体库）下面的文件，参数同 MoviePilot。Emby 受理后在后台扫描。
  func refreshItem(id: String) async throws {
    _ = try await send(url(["Items", id, "Refresh"], query: ["Recursive": "true"]), semantics: .mutation(method: "POST"))
  }

  /// 扫描整个库（所有媒体库）。
  func refreshAllLibraries() async throws {
    _ = try await send(url(["Library", "Refresh"]), semantics: .mutation(method: "POST"))
  }

  // MARK: - 传输

  private static let encoder = JSONEncoder()

  private static let clientVersion = AppVersionInfo.currentAppVersion()
    .trimmingCharacters(in: CharacterSet(charactersIn: "v"))

  private var authorizationHeader: String {
    "MediaBrowser Client=\"MoviePilot-TV\", Device=\"Apple TV\", DeviceId=\"\(deviceID)\", Version=\"\(Self.clientVersion)\", Token=\"\(apiKey)\""
  }

  func send(
    _ url: URL, semantics: RequestSemantics = .read, body: JSONValue? = nil, timeout: TimeInterval? = nil,
    forProgress: Bool = false
  ) async throws -> Data {
    var request = URLRequest(url: url)
    request.httpMethod = semantics.httpMethod
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(apiKey, forHTTPHeaderField: "X-Emby-Token")
    request.setValue(authorizationHeader, forHTTPHeaderField: "X-Emby-Authorization")
    if let timeout { request.timeoutInterval = timeout }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try Self.encoder.encode(body)
    }

    // 只在同一台服务器、配置的反代前缀内跟随跳转。
    // 写请求还会按 `RequestRedirectPolicy` 的方法规则处理。密钥放在请求头里，不靠系统的跳转默认。
    let redirect = RequestRedirectDelegate(
      template: request,
      semantics: semantics,
      boundary: .mediaServer(baseURL: baseURL),
      credentials: { [apiKey = apiKey, authorization = authorizationHeader] _ in
        ["X-Emby-Token": apiKey, "X-Emby-Authorization": authorization]
      }
    )

    let data: Data
    let response: URLResponse
    do {
      try validateRequest?()
      (data, response) = try await session.data(for: request, delegate: redirect)
    } catch let error as URLError {
      if error.code == .cancelled { throw CancellationError() }
      if let failure = redirect.failure(on: error) { throw EmbyClientError.untrustedRedirect(failure) }
      if forProgress, APIError.failedBeforeSending(error) { throw APIError.networkError(URLError(error.code)) }
      if MediaServerHTTP.certificateErrors.contains(error.code) { throw EmbyClientError.certificate }
      throw EmbyClientError.unreachable(
        transportSecurity: error.code == .appTransportSecurityRequiresSecureConnection)
    }
    try Task.checkCancellation()
    if let failure = redirect.failure(for: response) { throw EmbyClientError.untrustedRedirect(failure) }
    guard let http = response as? HTTPURLResponse else { throw EmbyClientError.invalidResponse }
    guard (200..<300).contains(http.statusCode) else { throw EmbyClientError.http(http.statusCode) }
    return data
  }

  /// 解码放到后台：一部长篇剧的全部集可能有上千条，播完每一集都要重读一次，在主线程解析会卡界面。
  @concurrent
  nonisolated static func decode<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
    do {
      return try JSONDecoder().decode(type, from: data)
    } catch {
      throw EmbyClientError.invalidResponse
    }
  }
}
