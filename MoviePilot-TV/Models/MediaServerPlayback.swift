import Foundation

// 应用内播放与具体媒体服务器无关的部分：连接配置、入口条件，以及协调器、播放会话和播放界面使用的条目、片源模型。
// 各类服务器在各自的适配器里把接口数据转换成这里的类型，见 `MediaServerConnection`。

/// MoviePilot `MediaServers` 配置里的连接信息，只有超管读取 `/system/setting/MediaServers` 时才有。
///
/// Emby/Jellyfin 的键是 `host`、`play_host`、`apikey`、`username`（MoviePilot v3.0.4 至 v3.2.4 一致）。
/// 其他类型字段不同，缺失或类型不符的字段按未配置处理，不影响整条配置解码。
nonisolated struct MediaServerConnectionConfig: Decodable, Equatable, Sendable {
  /// 内网地址
  let host: String?
  /// 外网（反代）播放地址
  let playHost: String?
  let apiKey: String?
  /// MoviePilot 用来匹配媒体服务器用户的用户名
  let username: String?

  init(host: String?, playHost: String?, apiKey: String?, username: String?) {
    self.host = host
    self.playHost = playHost
    self.apiKey = apiKey
    self.username = username
  }

  private enum CodingKeys: String, CodingKey {
    case host, play_host, apikey, api_key, token, username
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    func text(_ key: CodingKeys) -> String? {
      guard let raw = try? container.decodeIfPresent(String.self, forKey: key) else { return nil }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    host = text(.host)
    playHost = text(.play_host)
    apiKey = text(.apikey) ?? text(.api_key) ?? text(.token)
    username = text(.username)
  }

  /// 按「内网优先、外网其次」排列的候选地址，已规范化并去重。
  var candidateBaseURLs: [URL] {
    var result: [URL] = []
    for raw in [host, playHost] {
      guard let url = MediaServerBaseURL.normalized(raw), !result.contains(url) else { continue }
      result.append(url)
    }
    return result
  }
}

extension MediaServerConnectionConfig: CustomStringConvertible, CustomDebugStringConvertible {
  /// 日志和调试输出不能带出密钥。
  var description: String {
    "MediaServerConnectionConfig(host: \(host ?? "nil"), playHost: \(playHost ?? "nil"), apiKey: \(apiKey == nil ? "nil" : "<redacted>"), username: \(username ?? "nil"))"
  }

  var debugDescription: String { description }
}

/// 媒体服务器根地址：补全协议、去掉结尾斜杠，保留反代路径前缀（与 MoviePilot `standardize_base_url` 一致，缺协议按 http）。
nonisolated enum MediaServerBaseURL {
  /// 反代路径和默认端口的写法不影响 TLS 连接所用的地址。
  struct Origin: Hashable, Sendable {
    let scheme: String?
    let host: String?
    let port: Int

    init(_ url: URL) {
      scheme = url.scheme?.lowercased()
      host = url.host?.lowercased()
      port = url.port ?? (scheme == "https" ? 443 : 80)
    }
  }

  static func httpURL(_ raw: String) -> URL? {
    guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme), url.host?.isEmpty == false else { return nil }
    return url
  }

  /// 使用配置地址的反代前缀。拒绝协议相对地址及去掉开头斜杠后会换主机的路径。
  static func resolve(_ path: String, under base: URL) -> URL? {
    let prefix = base.absoluteString
    guard !path.hasPrefix("//"), let root = URL(string: prefix.hasSuffix("/") ? prefix : prefix + "/"),
      let url = URL(string: path.hasPrefix("/") ? String(path.dropFirst()) : path, relativeTo: root)?.absoluteURL,
      Origin(url) == Origin(base) else { return nil }
    return url
  }

  /// MP 资源地址使用表单编码，先还原空格，保留 %2B 表示的加号。
  static func moviePilotResourceQuery(_ components: URLComponents) -> [URLQueryItem]? {
    var parts = components
    parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
    return parts.queryItems
  }

  /// 核对上游表单编码的全部参数，按本机配置的 MoviePilot 地址和反代前缀重建受保护资源。
  static func moviePilotResource(
    _ components: URLComponents, path: String, expected: [String: String], base: String
  ) -> URL? {
    guard let query = moviePilotResourceQuery(components), query.count == expected.count,
      Set(query.map(\.name)).count == expected.count, query.allSatisfy({ expected[$0.name] == $0.value && $0.value != nil }),
      let endpoint = try? relativeBackendEndpoint(path: "/mediaserver/" + path, params: expected),
      let root = URL(string: base), let result = resolve("/api/v1" + endpoint, under: root),
      isMoviePilotAPIURL(result, baseURL: base)
    else { return nil }
    return result
  }

  static func normalized(_ raw: String?) -> URL? {
    guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
      return nil
    }
    let lowercased = value.lowercased()
    if !lowercased.hasPrefix("http://") && !lowercased.hasPrefix("https://") {
      value = "http://" + value
    }
    guard var components = URLComponents(string: value),
      let host = components.host, !host.isEmpty
    else { return nil }
    components.query = nil
    components.fragment = nil
    var path = components.percentEncodedPath
    while path.hasSuffix("/") { path.removeLast() }
    components.percentEncodedPath = path
    return components.url
  }
}

/// 直连与代理上报共用本次安装的匿名设备编号，保留已安装版本的键。
nonisolated enum PlaybackDevice {
  static let id: String = {
    let key = "embyDeviceID"
    let defaults = UserDefaults.standard
    if let existing = defaults.string(forKey: key), !existing.isEmpty { return existing }
    let created = UUID().uuidString
    defaults.set(created, forKey: key)
    return created
  }()
}

/// 一轮播放面板的读取预算。只传给本轮使用的连接副本，不随通知、缓存连接或后台任务传给首屏。
nonisolated struct PlaybackPanelRead: Sendable {
  let flightGroup = UUID()
  let deadline: ContinuousClock.Instant
  init(timeout: Duration) { deadline = .now.advanced(by: timeout) }
  var remaining: Duration { max(.zero, ContinuousClock.now.duration(to: deadline)) }
  var requestTimeout: TimeInterval {
    let parts = remaining.components
    return max(0.001, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
  }
}

/// 直连媒体服务器共用的网络会话：不缓存、不存 Cookie，单个请求默认最多等 15 秒。
nonisolated enum MediaServerHTTP {
  /// 探测地址、用缓存连接发出的第一个请求所用的超时：地址失效时尽快改用其他地址，不等普通请求的 15 秒。
  static let quickTimeout: TimeInterval = 3

  /// 原站视频 401 的总等待上限，涵盖资源探测、会话重试和必要的重新登录。
  static let videoAuthorizationTimeout: TimeInterval = 20
  /// 内网、外网地址都连通时，排在前面的（内网）可以晚到这么久仍被选中（见 `PreferredReachability`）。
  static let preferredAddressGrace: Duration = .milliseconds(500)

  /// 证书和加密连接问题：地址是通的，换地址重试不会好，要换证书或改用别的地址。
  static let certificateErrors: Set<URLError.Code> = [
    .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
    .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
    .clientCertificateRequired,
  ]

  static let sharedSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.timeoutIntervalForRequest = 15
    return URLSession(configuration: configuration)
  }()
}

/// 播放相关日志去掉地址和密钥：播放器等组件的错误信息可能带出含密钥的流地址。
nonisolated enum PlaybackLog {
  static func redacted(_ text: String) -> String {
    text
      .replacingOccurrences(
        of: #"(?i)\b(?:https?|rtsp|rtmp|ftp|file)://[^\s]+"#, with: "<URL>", options: .regularExpression)
      .replacingOccurrences(
        of: #"(?i)api_key=[^&\s"']*"#, with: "api_key=<redacted>", options: .regularExpression)
  }
}

/// 选择在同一 MoviePilot 的账号间共用。只记录手动改动的名称，不从某个账号的可见列表反推其余服务器。
nonisolated enum MediaServerSelection: Equatable, Sendable {
  case excluding(Set<String>)
  case only(Set<String>)

  static let all = Self.excluding([])
  static let disabled = Self.only([])

  func contains(_ name: String) -> Bool {
    switch self {
    case .excluding(let names): !names.contains(name)
    case .only(let names): names.contains(name)
    }
  }

  func setting(_ name: String, enabled: Bool) -> Self {
    switch self {
    case .excluding(var names):
      if enabled { names.remove(name) } else { names.insert(name) }
      return .excluding(names)
    case .only(var names):
      if enabled { names.insert(name) } else { names.remove(name) }
      return .only(names)
    }
  }
}

/// 应用内播放入口的统一判断，首页和详情页共用；单台服务器能否播放只看服务器目录摘要（`PlaybackServerPool.catalog`）。
nonisolated struct InAppPlaybackAvailability {
  /// 直连需要季集列表的 TMDB 单集 ID 和入库条目所属的服务器。普通账号的入口与经 MoviePilot 播放使用同一版本门槛。
  static let directMinimumVersion = "v3.2.6"
  /// 从这个版本起可按普通账号的文件管理权限启用本地读盘。
  static let fileManagerDiscMinimumVersion = "v3.3.5"
  static let moviePilotMinimumVersion = "v3.3.2"
  /// 飞牛的详情早于原始流播放上线，旧版详情里的 can_play 不能证明可以取流。
  static let trimemediaStreamMinimumVersion = "v3.4.0"
  /// `/mediaserver/browse`、`/mediaserver/filters` 的起始版本。
  static let libraryBrowseMinimumVersion = "v3.2.10"

  let canRequestSuperUserEndpoints: Bool
  let backendVersion: BackendVersion
  let allowsLibraryAccess: Bool
  let isLibraryPermissionDenied: Bool

  init(
    canRequestSuperUserEndpoints: Bool,
    backendVersion: BackendVersion,
    allowsLibraryAccess: Bool = true,
    isLibraryPermissionDenied: Bool = false
  ) {
    self.canRequestSuperUserEndpoints = canRequestSuperUserEndpoints
    self.backendVersion = backendVersion
    self.allowsLibraryAccess = allowsLibraryAccess
    self.isLibraryPermissionDenied = isLibraryPermissionDenied
  }

  var minimumVersion: String {
    canRequestSuperUserEndpoints ? Self.directMinimumVersion : Self.moviePilotMinimumVersion
  }

  var isVersionSupported: Bool {
    BackendVersionGate.isAvailableForReading(since: minimumVersion, version: backendVersion)
  }

  var isSupported: Bool {
    allowsLibraryAccess && isVersionSupported
  }

  /// 首页两行加载与目录可用的门槛：可读两行、本角色支持播放、支持经 MoviePilot 播放。
  /// 跨越门槛时重新拉取目录，未跨门槛的小版本变化不重复刷新。
  struct HomeMediaRowScope: Equatable {
    let canReadMediaRows: Bool
    let isSupported: Bool
    let supportsMoviePilotPlayback: Bool
    var canReadContinueWatching = true
    var canReadLatest = true
    var loadsCatalogOnly = false
    var supportsLocalMediaServer = false
    var mediaServerSelection: MediaServerSelection = .all
  }

  /// 管理员在旧版也能浏览和跳转媒体库。浏览不受本机播放开关影响。
  var canReadMediaRows: Bool { allowsLibraryAccess && (canRequestSuperUserEndpoints || isVersionSupported) }

  /// 媒体库页能不能列出每个库和库里的内容。
  var canBrowseLibraries: Bool {
    canReadMediaRows
      && BackendVersionGate.isAvailableForReading(since: Self.libraryBrowseMinimumVersion, version: backendVersion)
  }

  var homeMediaRowScope: HomeMediaRowScope {
    HomeMediaRowScope(
      canReadMediaRows: canReadMediaRows,
      isSupported: isSupported,
      supportsMoviePilotPlayback: allowsLibraryAccess
        && BackendVersionGate.isAvailableForReading(
          since: Self.moviePilotMinimumVersion, version: backendVersion))
  }

  func isEnabled(userEnabled: Bool = PlaybackPreferences.isInAppPlaybackEnabled) -> Bool {
    userEnabled && isSupported
  }

  func offers(mediaType: String?, userEnabled: Bool = PlaybackPreferences.isInAppPlaybackEnabled) -> Bool {
    isEnabled(userEnabled: userEnabled) && (mediaType == "电影" || mediaType == "电视剧")
  }

  /// 版本流先于设置发布，不能用旧设置里的版本号替代会话版本。
  func versionRequirementText(rawVersion: String?) -> (summary: String, detail: String) {
    if isLibraryPermissionDenied {
      return ("缺少权限", "当前账号没有媒体库与播放权限，请联系 MoviePilot 管理员开启。")
    }
    if !allowsLibraryAccess && isVersionSupported {
      return ("正在确认版本", "正在确认 MoviePilot 版本和媒体库权限，请稍后重试。")
    }
    let requirement = "应用内播放需要 MoviePilot \(minimumVersion) 或更高版本。"
    if let version = backendVersion.readable {
      let label = backendVersion.confirmed == nil ? "上次确认的版本" : "当前版本"
      return ("需要 \(minimumVersion)", "\(label)为 \(version)。\(requirement)")
    }
    if let raw = rawVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty, MoviePilotVersion(raw) == nil {
      return ("无法识别后端版本", "无法识别 MoviePilot 版本“\(raw)”。\(requirement)")
    }
    return ("未读取到后端版本", "未读取到 MoviePilot 版本。\(requirement)")
  }
}

/// 播放相关的本机设置（只影响 TV 端），设置页「播放」读写。
nonisolated enum PlaybackPreferences {
  static let inAppPlaybackKey = "inAppPlaybackEnabled"
  static let defaultInAppPlaybackEnabled = true
  /// 应用内播放开关变化后发出，已打开的页面据此收起或补回播放入口。
  static let inAppPlaybackDidChangeNotification = Notification.Name("InAppPlaybackPreferenceDidChange")

  /// 应用内播放开关，默认开。是否可用还取决于当前账号和后端版本。
  static var isInAppPlaybackEnabled: Bool {
    bool(forKey: inAppPlaybackKey, default: defaultInAppPlaybackEnabled)
  }

  static func setInAppPlaybackEnabled(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: inAppPlaybackKey)
    NotificationCenter.default.post(name: inAppPlaybackDidChangeNotification, object: nil)
  }

  enum DiscSearchMode: String, CaseIterable {
    case show, hide, automatic

    func title(automaticIsOn: Bool) -> String {
      switch self {
      case .show: "开"
      case .hide: "关"
      case .automatic: "自动（\(automaticIsOn ? "开" : "关")）"
      }
    }
  }

  static let discSearchModeKey = "playback.discSearchMode"
  static var discSearchMode: DiscSearchMode {
    UserDefaults.standard.string(forKey: discSearchModeKey).flatMap(DiscSearchMode.init(rawValue:)) ?? .automatic
  }

  static let moviePilotOnlyKey = "moviePilotOnlyPlayback"

  /// 打开时跳过 Emby 专用连接，按 MoviePilot 下发的播放地址取流。默认关，存本机不随账号。
  /// 只在后端支持经 MP 播放时生效（见 `PlaybackServerPool.availability`）。
  static var moviePilotOnly: Bool {
    bool(forKey: moviePilotOnlyKey, default: false)
  }

  /// 访问方式变了，已打开的页面要和应用内播放开关一样重新判断播放入口，所以发同一个通知。
  static func setMoviePilotOnly(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: moviePilotOnlyKey)
    NotificationCenter.default.post(name: inAppPlaybackDidChangeNotification, object: nil)
  }

  #if MPTV_YOUTUBE_IN_APP
  static let forceYouTubeAppKey = "playback.forceYouTubeApp"
  static var forceYouTubeApp: Bool {
    bool(forKey: forceYouTubeAppKey, default: false)
  }
  #endif

  #if DEBUG || TESTING
  static let discScanDiagnosticsKey = "playback.discScanDiagnostics"
  static let nativeVideoFrameDiagnosticsKey = "playback.nativeVideoFrameDiagnostics"
  #endif

  static let losslessSurroundAudioKey = "losslessSurroundAudio"
  /// 无损环绕声默认关：引擎看不出音响接的是 eARC 还是老 ARC（开着「连续音频连接」时 tvOS 对所有 HDMI 设备都报 32 声道），
  /// 老 ARC 收不了多声道 PCM，开了反而只剩立体声；默认的 E-AC-3 5.1 在任何音响上都有环绕声。
  static let defaultLosslessSurroundAudio = false

  /// AVPlayer 不能直接播、要由引擎转码的多声道音轨（TrueHD、DTS-HD MA、DTS、多声道 PCM）用 FLAC 无损输出，最多 7.1
  /// （`LoadOptions.audioBridgeMode = .lossless`），FLAC 标不了的声道布局改用 PCM，7.1.4 / 9.1.6 的 PCM 保留原布局；
  /// 关闭时转 E-AC-3，最多 5.1。立体声及以下两种设置都用 FLAC；E-AC-3（含 JOC 全景声）、AC-3、AAC 等直接拷贝的音轨不受影响。
  /// TrueHD 全景声的对象和 DTS:X 的高度声道两种设置都保不住（要引擎的可选组件，本应用没开）。
  static var losslessSurroundAudio: Bool {
    bool(forKey: losslessSurroundAudioKey, default: defaultLosslessSurroundAudio)
  }

  static func setLosslessSurroundAudio(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: losslessSurroundAudioKey)
  }

  private static func bool(forKey key: String, default defaultValue: Bool) -> Bool {
    UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
  }
}

/// 引擎的上采样阶段只在 tvOS 26 及以后编入，模拟器上整个 `FrameUpscaler` 都不编译。
/// 这些设备上显示成一行只读设置，右侧写清缺什么，聚焦时说明原因。
nonisolated enum UpscaleAvailability {
  static var isSupported: Bool {
    #if targetEnvironment(simulator)
    // 引擎的放大阶段不给模拟器编译（`FrameUpscaler` 整文件被 `#if !targetEnvironment(simulator)` 包住），
    // 但路由判断仍会把它算成支持：开了开关只会切到软件解码，画面不会放大。模拟器上直接当作不支持。
    return false
    #else
    if #available(tvOS 26.0, *) { return true }
    return false
    #endif
  }

  /// 实际传给引擎的值：设备用不了这个阶段时，既往存下的 `true` 也不会传下去
  /// （引擎在这样的平台上仍会把它算成「要放大」并切到软件解码）。
  static func resolved(preference: Bool, isSupported: Bool = UpscaleAvailability.isSupported) -> Bool {
    isSupported && preference
  }
}

/// 外部编号（TMDB、IMDb、TVDB、豆瓣、Bangumi）的来源名与有效值，详情页和服务器条目两边按同一规则读取。
nonisolated enum ExternalMediaID {
  /// 来源名小写，`themoviedb` 记作 `tmdb`。
  static func normalizedSource(_ source: String) -> String {
    let source = source.lowercased()
    return source == "themoviedb" ? "tmdb" : source
  }

  /// `source` 须已经过 `normalizedSource`。去掉首尾空白；空值和 `0` 无效，数字来源只认正整数
  /// （同 `MediaIdentifier.validNumericIdentifier`）。无效时返回 nil，按没有这个编号处理，不拿去比对或搜索。
  static func valid(_ value: String?, source: String) -> String? {
    guard let value = MediaIdentifier.truthySourceIdentifier(value) else { return nil }
    guard numericSources.contains(source) else { return value }
    return MediaIdentifier.validNumericIdentifier(Int(value)).map(String.init)
  }

  /// 服务器条目的外部编号表（如 Emby 的 `ProviderIds`）转成「规范来源 → 有效编号」。键名不区分大小写，
  /// 也认 `tmdb_id` 这种写法（与 MoviePilot `MediaServerIdentityHelper` 读取 ProviderIds 的规则一致）；
  /// 同一来源两种写法都有时以不带 `_id` 的为准。无效编号不收。
  static func normalizedTable(_ raw: [String: String]?) -> [String: String] {
    var exact: [String: String] = [:]
    var suffixed: [String: String] = [:]
    for (key, value) in raw ?? [:] {
      let key = key.lowercased()
      if key.hasSuffix("_id") {
        let source = normalizedSource(String(key.dropLast(3)))
        if let value = valid(value, source: source) { suffixed[source] = value }
      } else {
        let source = normalizedSource(key)
        if let value = valid(value, source: source) { exact[source] = value }
      }
    }
    return suffixed.merging(exact) { _, exact in exact }
  }

  private static let numericSources: Set<String> = ["tmdb", "tvdb", "bangumi", "anilist"]
}

// MARK: - 服务器条目与片源

/// 媒体服务器上的一个条目。各类服务器的接口数据都转换成它，协调器和播放界面只认这个类型。
nonisolated struct ServerMediaItem: Equatable, Sendable {
  var discMetadata = BluRayMetadata()
  enum Kind: Equatable, Sendable {
    case movie, series, episode, video, other
  }

  /// 服务器自己的条目 ID
  let id: String
  /// 与这份电影合并为多版本的其他条目。只在列出已核对的电影文件时合并。
  var linkedMovieIDs: Set<String> = []
  /// 列表里只有一份明确的视频时供文件菜单预览，选版仍以播放信息为准。
  var movieResolution: PlaybackVersionPolicy.Resolution?
  /// 媒体服务器上的添加日期，不采用影片首映日期。
  var addedAt: Date?
  var partCount: Int?
  /// 分卷列表明确指定的该段媒体源；不参与整部作品的选版记忆。
  var partMediaSourceID: String?
  /// 季集摘要可能省略外部编号和分段数，起播详情可以补齐。
  var isEpisodeSummary = false
  var episodeSeasonID: String?
  var episodeListingReadAt: Date?
  var isActivePlaybackItem = false
  var hasEpisodeListing: Bool { episodeListingReadAt != nil }

  /// 起播时核对的目标随播放副本进入选版和换源，不写入共享详情。
  struct EpisodeTarget: Equatable, Sendable {
    enum Source: Equatable, Sendable {
      case summary
      case direct(seriesID: String?, path: String?)
    }
    let source: Source
    let id: Int
    let coverage: EpisodeCoverage
    let recoveryDates: EpisodeGroupRecovery.Dates
  }
  var episodeTarget: EpisodeTarget?
  /// 分段数量是服务器声明的事实，列表不可用时仍保留，不能据首段推断整部已看完。
  var partList: PlaybackPartList = .unresolved
  /// 选中独立首段时保留该文件的记录，不改写主条目的 UserData。
  var independentFirstPart: PlaybackPart?
  var firstFileID: String { independentFirstPart?.id ?? id }
  var parts: [PlaybackPart] {
    get {
      if case .loaded(let parts) = partList { return parts }
      return []
    }
    set {
      partList = newValue.isEmpty ? .unresolved : .loaded(newValue)
    }
  }
  let kind: Kind
  let name: String?
  /// 剧集所属剧名
  let seriesName: String?
  /// 服务器上的季号、集号（来自文件名或 NFO，不一定是 MoviePilot 详情页显示的编号）。
  /// 一个文件包含多集时，`episodeNumberEnd` 是其中最后一集。
  private(set) var seasonNumber: Int?
  private(set) var episodeNumber: Int?
  private(set) var episodeNumberEnd: Int?
  /// 片长（秒）；服务器还没分析出时为 nil。
  private(set) var runtimeSeconds: Double?
  /// 服务器记录的续播位置（秒），没有时为 0。
  private(set) var resumePositionSeconds: Double
  var resumePolicy: PlaybackResumePolicy = .standard
  /// 服务器上这个用户已看完（标记为已播放）。详情页「继续播放」据此找接着看的那一集，见 `PlaybackEpisodeProgress.upNext`。
  private(set) var played: Bool
  /// 这个用户最后一次播放它的时间；服务器没给或读不出时为 nil。同一集的两份文件一份看完、一份看到一半时，
  /// 据此分辨是重新在看还是旧续播点（见 `PlaybackEpisodeProgress`）。
  private(set) var lastPlayedAt: Date?
  /// 服务器上只有元数据、没有文件（缺失的集）时为 false。
  let hasFile: Bool
  /// 外部编号：规范来源（见 `ExternalMediaID.normalizedSource`）→ 有效编号。
  /// 剧集的单集条目上，`tmdb` 是 TMDB 单集 ID，不是剧的 ID。
  private(set) var externalIDs: [String: String]
  /// 服务器看到的文件路径；服务器没给（或这个用户看不到）时为 nil。单集对应拿它和 MoviePilot 的整理记录比。
  private(set) var path: String?
  /// 首播日期，服务器给的原样（如 `2025-01-05T00:00:00.0000000Z`）；单集对应按季号集号对上时用来核对。
  private(set) var premiereDate: String?
  /// 单集所属剧在这台服务器上的条目 ID；按剧的外部编号去 MoviePilot 取信息时用。
  private(set) var seriesID: String?
  /// 以下是服务器自己的展示信息。播放界面以 MoviePilot 的为准，MoviePilot 没有这个条目（如手动下载、认不出的资源）
  /// 或缺某一项时才用这里的（见 `PlaybackMetadata`）。
  let overview: String?
  /// 评分（0–10）
  let communityRating: Double?
  /// 分级（如 `PG-13`）
  let officialRating: String?
  /// 竖版海报；单集是所属剧的海报。图片地址不带密钥。
  let posterURL: URL?
  /// 横版图；单集是这一集的截图。
  var thumbnailURL: URL?

  mutating func assignLibrarySeries(_ id: String) {
    if kind == .episode && seriesID == nil { seriesID = id }
  }

  /// 等待本人清单时只展示分集资料。不能从上次读取继承进度、可播性或文件核验时间。
  func directoryPreview() -> Self {
    var preview = Self(
      id: id, kind: kind, name: name, seriesName: seriesName, seasonNumber: seasonNumber,
      episodeNumber: episodeNumber, runtimeSeconds: runtimeSeconds, hasFile: false,
      premiereDate: premiereDate, seriesID: seriesID, overview: overview,
      communityRating: communityRating, officialRating: officialRating, thumbnailURL: thumbnailURL)
    preview.episodeSeasonID = episodeSeasonID
    return preview
  }

  init(
    id: String, kind: Kind, name: String? = nil, seriesName: String? = nil, seasonNumber: Int? = nil,
    episodeNumber: Int? = nil, episodeNumberEnd: Int? = nil, runtimeSeconds: Double? = nil,
    resumePositionSeconds: Double = 0, played: Bool = false, lastPlayedAt: Date? = nil, hasFile: Bool = true,
    externalIDs: [String: String] = [:],
    path: String? = nil, premiereDate: String? = nil, seriesID: String? = nil, overview: String? = nil,
    communityRating: Double? = nil, officialRating: String? = nil, posterURL: URL? = nil, thumbnailURL: URL? = nil
  ) {
    self.id = id
    self.kind = kind
    self.name = name
    self.seriesName = seriesName
    self.seasonNumber = seasonNumber
    self.episodeNumber = episodeNumber
    self.episodeNumberEnd = episodeNumberEnd
    self.runtimeSeconds = runtimeSeconds
    self.resumePositionSeconds = resumePositionSeconds
    self.played = played
    self.lastPlayedAt = lastPlayedAt
    self.hasFile = hasFile
    self.externalIDs = externalIDs
    self.path = trimmedNonEmpty([path])
    self.premiereDate = trimmedNonEmpty([premiereDate])
    self.seriesID = trimmedNonEmpty([seriesID])
    self.overview = trimmedNonEmpty([overview])
    self.communityRating = communityRating.flatMap(PlaybackMetadata.validRating)
    self.officialRating = trimmedNonEmpty([officialRating])
    self.posterURL = posterURL
    self.thumbnailURL = thumbnailURL
  }

  func admitted(as judgement: EpisodeFileJudgement?) -> Self {
    guard let judgement else { return self }
    var result = usingListing(judgement.file)
    guard let id = judgement.tmdbEpisodeID else { return result }
    let source: EpisodeTarget.Source
    if let file = judgement.file, !file.isEpisodeSummary {
      guard judgement.recovery != nil else { return result }
      source = .direct(seriesID: file.seriesID ?? judgement.listedSeriesID ?? seriesID, path: file.path ?? path)
    } else {
      source = .summary
    }
    result.episodeTarget = EpisodeTarget(
      source: source, id: id, coverage: judgement.coverage, recoveryDates: judgement.recoveryDates)
    return result
  }

  /// 在选版、换源时沿用初次起播的单集判断，防止同条目重刮削后换到另一集。
  func admitsDetail(_ detail: Self) -> Bool {
    if kind == .video { return detail.kind == .video && detail.id == id && detail.hasFile }
    if isEpisodeSummary || hasEpisodeListing {
      guard ServerEpisodeIndex.matchesSummary(self, detail) else { return false }
    }
    guard let episodeTarget else { return true }
    // 直连详情即使缺整剧编号，仍有本人清单中的文件可复核。中转摘要不依赖路径。
    let recorded: Self?
    var owner: String?
    switch episodeTarget.source {
    case .direct(let seriesID, let path):
      guard detail.id == id, detail.kind == .episode, detail.hasFile,
        path == nil || detail.path == nil || detail.path == path else { return false }
      recorded = self
      owner = seriesID
    case .summary:
      var summary = self
      summary.isEpisodeSummary = seriesID != nil
      recorded = summary.isEpisodeSummary ? summary : nil
    }
    return ServerEpisodeIndex.admit(detail, as: EpisodeFileJudgement(
      file: recorded, tmdbEpisodeID: episodeTarget.id, coverage: episodeTarget.coverage,
      listedSeriesID: owner, recoveryDates: episodeTarget.recoveryDates)) == .same
  }

  /// 只在当前播放副本上传递已核实的季列表归属，详情缓存保持原样。
  func usingListing(_ listed: ServerMediaItem?) -> Self {
    guard let listed else { return self }
    var result = self
    result.episodeTarget = listed.episodeTarget
    guard listed.hasEpisodeListing, ServerEpisodeIndex.matchesSummary(listed, self) else { return result }
    result.seriesID = listed.seriesID
    result.episodeSeasonID = listed.episodeSeasonID ?? episodeSeasonID
    result.episodeListingReadAt = listed.episodeListingReadAt
    return result
  }

  /// 同条目换版可能只返回观看数据。已复核的归属仅保留在播放副本上，供下一次换版使用。
  mutating func keepEpisodeIdentity(from previous: Self) {
    guard kind == .episode, previous.kind == .episode, id == previous.id else { return }
    seriesID = seriesID ?? previous.seriesID
    episodeSeasonID = episodeSeasonID ?? previous.episodeSeasonID
    seasonNumber = seasonNumber ?? previous.seasonNumber
    episodeNumber = episodeNumber ?? previous.episodeNumber
    episodeNumberEnd = episodeNumberEnd ?? previous.episodeNumberEnd
    path = path ?? previous.path
    externalIDs.merge(previous.externalIDs) { current, _ in current }
  }

  /// 中转条目的结束集号来自按季映射，重新核对后可能补上，也可能撤掉。
  mutating func setLastEpisode(_ number: Int?) { episodeNumberEnd = number }

  /// 选中时还没认出合并、播放中才认出的，仍是同一个文件，复核时沿用选中时的集号。撤掉或改变已有范围照常算变化。
  func keepingEpisodes(of selected: Self) -> Self {
    guard id == selected.id, selected.episodeNumberEnd == nil, episodeNumberEnd != nil else { return self }
    var result = self
    result.episodeNumberEnd = nil
    return result
  }

  /// 只补齐同一集的判断依据，保留本轮读取和本机待写合并后的观看记录。
  mutating func supplementEpisode(from detail: ServerMediaItem) {
    guard isEpisodeSummary, ServerEpisodeIndex.matchesSummary(self, detail) else { return }
    externalIDs = detail.externalIDs
    premiereDate = detail.premiereDate ?? premiereDate
    // 详情按版本核对过正片时长。未知时也不能沿用摘要里可能属于花絮的片长来判定完播。
    runtimeSeconds = detail.runtimeSeconds
    partCount = detail.partCount
    partList = .unresolved
  }

  /// 取流断点比预热的详情新。清单没有已看标记，断点清零不能推断是否已经看完。
  mutating func applyManifestResume(_ seconds: Double) {
    resumePositionSeconds = seconds
    if seconds > 0 { played = false }
  }

  /// 只有实际写入主条目的位置才在版本间共享。分段列表中的首项编号可以与写入目标不同。
  mutating func record(_ progress: WatchProgress, measurement: PlaybackPart.Measurement?) {
    if progress.itemID == firstFileID {
      var first = parts.first ?? independentFirstPart ?? PlaybackPart(self)
      first.record(progress, measurement: measurement)
      if independentFirstPart != nil {
        independentFirstPart = first
      } else {
        resumePositionSeconds = first.position
        played = first.played
        lastPlayedAt = first.lastPlayedAt
      }
      if !parts.isEmpty { parts[0] = first }
    } else if let index = parts.indices.dropFirst().first(where: { parts[$0].id == progress.itemID }) {
      parts[index].record(progress, measurement: measurement)
    }
  }

  /// 服务器上的展示信息，MoviePilot 没有的项用它补（见 `PlaybackMetadata.filling(_:)`）。
  var metadata: PlaybackMetadata {
    PlaybackMetadata(
      title: name, seriesName: seriesName, seasonNumber: seasonNumber, episodeNumber: episodeNumber,
      overview: overview, premiereDate: premiereDate, communityRating: communityRating, officialRating: officialRating,
      posterURL: posterURL, thumbnailURL: thumbnailURL)
  }

  /// 指定来源的外部编号，没有或无效时为 nil。
  func externalID(for source: String) -> String? {
    externalIDs[ExternalMediaID.normalizedSource(source)]
  }

  /// 单集条目上的 TMDB 单集 ID。
  var tmdbEpisodeID: Int? {
    guard kind == .episode else { return nil }
    return externalIDs["tmdb"].flatMap(Int.init)
  }
}

/// 播放界面显示的条目信息：标题、季集号、简介、日期、评分和图片。
/// 以 MoviePilot 的为准（详情页、集列表，或按服务器条目的外部编号查到的 MoviePilot 详情）；MoviePilot 没有这个条目，
/// 或缺某一项时，用媒体服务器适配器给的（`ServerMediaItem.metadata`），不限于哪一类服务器。
nonisolated struct PlaybackMetadata: Equatable, Sendable {
  /// 电影是片名，单集是集名。
  var title: String?
  var seriesName: String?
  var seasonNumber: Int?
  var episodeNumber: Int?
  var overview: String?
  /// 电影的上映日期或单集的播出日期，以 `yyyy-MM-dd` 开头。
  var premiereDate: String?
  /// 评分（0–10）。
  var communityRating: Double?
  /// 分级，只有媒体服务器有。
  var officialRating: String?
  /// 竖版海报；单集是剧的海报。
  var posterURL: URL?
  /// 横版图；单集是这一集的剧照或截图。
  var thumbnailURL: URL?
  /// 电影或所属剧的原始语言，沿用 TMDB 的写法，只有 MoviePilot 有。界面不显示，选音轨用（见 `TrackSelectionPolicy`）。
  var originalLanguage: String?

  init(
    title: String? = nil, seriesName: String? = nil, seasonNumber: Int? = nil, episodeNumber: Int? = nil,
    overview: String? = nil, premiereDate: String? = nil, communityRating: Double? = nil,
    officialRating: String? = nil, posterURL: URL? = nil, thumbnailURL: URL? = nil, originalLanguage: String? = nil
  ) {
    self.title = trimmedNonEmpty([title])
    self.seriesName = trimmedNonEmpty([seriesName])
    self.seasonNumber = seasonNumber
    self.episodeNumber = episodeNumber
    self.overview = trimmedNonEmpty([overview])
    self.premiereDate = trimmedNonEmpty([premiereDate])
    self.communityRating = communityRating.flatMap(Self.validRating)
    self.officialRating = trimmedNonEmpty([officialRating])
    self.posterURL = posterURL
    self.thumbnailURL = thumbnailURL
    self.originalLanguage = trimmedNonEmpty([originalLanguage])
  }

  /// 0 分是“没有评分”（TMDB 没人打分时就是 0），不显示。
  static func validRating(_ value: Double) -> Double? {
    value.isFinite && value > 0 && value <= 10 ? value : nil
  }

  /// 逐项补齐：自己没有的项用 `fallback` 的。
  func filling(_ fallback: PlaybackMetadata) -> PlaybackMetadata {
    PlaybackMetadata(
      title: title ?? fallback.title, seriesName: seriesName ?? fallback.seriesName,
      seasonNumber: seasonNumber ?? fallback.seasonNumber, episodeNumber: episodeNumber ?? fallback.episodeNumber,
      overview: overview ?? fallback.overview, premiereDate: premiereDate ?? fallback.premiereDate,
      communityRating: communityRating ?? fallback.communityRating,
      officialRating: officialRating ?? fallback.officialRating, posterURL: posterURL ?? fallback.posterURL,
      thumbnailURL: thumbnailURL ?? fallback.thumbnailURL,
      originalLanguage: originalLanguage ?? fallback.originalLanguage)
  }

  /// 播放器标题：电影只有片名；剧集主标题是「第 N 季 第 M 集 · 集名」，副标题是剧名。
  func playerTitles(isEpisode: Bool) -> (primary: String, secondary: String?) {
    guard isEpisode else { return (title ?? "", nil) }
    let parts = episodeTitleParts
    return (PlaybackTitles.join([parts.numbers, parts.name]), parts.series)
  }

  /// 窄面板里让集名单独占一行，省略占位集名时则在季集号前换行。
  /// 剧名和集名本身也可能带「·」，按原始字段分行。
  var episodeTitleLines: (heading: String, detail: String)? {
    let parts = episodeTitleParts
    let heading = PlaybackTitles.join([parts.series, parts.name == nil ? nil : parts.numbers])
    guard !heading.isEmpty, let detail = parts.name ?? parts.numbers else { return nil }
    return (heading, detail)
  }

  private var episodeTitleParts: (series: String?, numbers: String?, name: String?) {
    let numbers = episodeNumber.map { episode in
      (seasonNumber.map { "第 \($0) 季 " } ?? "") + "第 \(episode) 集"
    }
    let name = trimmedNonEmpty([title]).flatMap { name in
      numbers != nil && PlaybackTitles.isPlaceholderEpisodeName(name, episodeNumber: episodeNumber) ? nil : name
    }
    return (trimmedNonEmpty([seriesName]), numbers, name)
  }
}

/// 剧集标题的拼法，服务器条目和 MoviePilot 集列表共用。
nonisolated enum PlaybackTitles {
  static func singleLine(_ titles: (primary: String, secondary: String?)) -> String {
    join([titles.secondary, titles.primary])
  }

  static func join(_ parts: [String?]) -> String {
    parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  /// 「第1集」「第一集」「第 1 话」「Episode 1」「EP01」「E1」这类没有信息量的集名。
  /// 纯数字只在等于本集集号时算占位（如第 3 集叫「3」「03」），「1984」这类真实集名保留。
  static func isPlaceholderEpisodeName(_ name: String, episodeNumber: Int?) -> Bool {
    let compact = name.replacingOccurrences(of: " ", with: "")
    if compact.allSatisfy(\.isASCII), compact.allSatisfy(\.isNumber), !compact.isEmpty {
      return episodeNumber != nil && Int(compact) == episodeNumber
    }
    let patterns = [
      #"^第[0-9一二三四五六七八九十百零〇两]+[集话話]$"#,
      #"^(?i)(episode|ep|e)\.?0*[0-9]+$"#,
    ]
    return patterns.contains { compact.range(of: $0, options: .regularExpression) != nil }
  }
}

/// 不能直连原文件的原因。
nonisolated enum PlaybackUnsupported: Error, Equatable, Sendable {
  case noSource
  case ambiguousSource
  case unsupportedFormat

  var message: String {
    switch self {
    case .noSource:
      return "媒体服务器没有返回可播放的文件"
    case .ambiguousSource:
      return "媒体服务器返回了重复的版本编号，无法确定播放文件"
    case .unsupportedFormat:
      return "所选版本的格式不支持播放"
    }
  }
}

/// 片源里的一条音轨或字幕轨。播放界面仍以播放器读到的轨道为准；这里保留服务器的说法，
/// 供以后按剧记忆选轨和上报选轨序号。
nonisolated struct ServerTrack: Equatable, Sendable, Identifiable {
  enum Kind: Equatable, Sendable {
    case audio, subtitle

    fileprivate var identifier: String {
      switch self {
      case .audio: "audio"
      case .subtitle: "subtitle"
      }
    }
  }

  /// 同一次片源轨道列表里的稳定标识：有服务器流序号时用它，没有时用在这份列表里的位置。
  /// 只用于区分轨道；上报选轨用 `serverStreamIndex`。
  let id: String
  /// 这条轨在服务器上的流序号（Emby `MediaStream.Index`）。上报选轨用；服务器没给时为 nil。
  /// 没有序号的内嵌轨也保留：播放器本来就会列出它们，对默认轨时不能因为缺字段少一条。
  let serverStreamIndex: Int?
  var subtitleID: String? = nil
  let kind: Kind
  /// 编码名，如 `eac3`、`subrip`、`pgssub`。
  let codec: String?
  let language: String?
  /// 轨道标题：只用片源写的 `Title`；服务器拼的 `DisplayTitle` 不当标题，没写时为 nil。
  let title: String?
  let channels: Int?
  /// 以下三项只供起播前显示，服务器没给时为 nil。编码档次如 `DTS-HD MA`，全景声也只写在这里。
  let profile: String?
  /// 声道布局，如 `5.1(side)`。
  let channelLayout: String?
  /// 码率（比特每秒）。
  let bitrate: Int?
  /// 文件里的默认标记（Emby `MediaStream.IsDefault`）。服务器按用户算出的默认轨另存
  /// （`ServerMediaSource.defaultAudioStreamIndex` / `defaultSubtitleStreamIndex`），两者不是一回事。
  let isDefault: Bool
  /// 未提供标记时保留 nil，核对候选序号时只排斥明确冲突。
  let isForced: Bool?
  let isHearingImpaired: Bool?
  /// 外挂字幕文件（Emby `IsExternal` 且有可播放的交付地址）。内嵌轨恒为 false。
  let isExternal: Bool

  /// `position` 是这条轨在服务器轨道列表里的位置，只在没有流序号时用来生成稳定标识。
  init(
    kind: Kind, serverStreamIndex: Int?, position: Int, codec: String? = nil, language: String? = nil,
    title: String? = nil, channels: Int? = nil, isDefault: Bool = false, isForced: Bool? = nil,
    isHearingImpaired: Bool? = nil, isExternal: Bool = false, profile: String? = nil,
    channelLayout: String? = nil, bitrate: Int? = nil
  ) {
    self.id =
      serverStreamIndex.map { "\(kind.identifier):\($0)" } ?? "\(kind.identifier):pos\(position)"
    self.serverStreamIndex = serverStreamIndex
    self.kind = kind
    self.codec = codec
    self.language = language
    self.title = title
    self.channels = channels
    self.profile = profile
    self.channelLayout = channelLayout
    self.bitrate = bitrate
    self.isDefault = isDefault
    self.isForced = isForced
    self.isHearingImpaired = isHearingImpaired
    self.isExternal = isExternal
  }
}

/// 服务器检测出的片头、片尾位置。供播放器跳过片头或在片尾播放下一集。
nonisolated struct PlaybackMarker: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case intro, credits
  }

  let kind: Kind
  let startSeconds: Double
  /// 片头的终点。只有起点、或片尾标记没有终点时为 nil。
  let endSeconds: Double?
}

/// 服务器编号时包含的所有流。外挂音轨和不能交付的字幕也占用服务器序号。
nonisolated struct ServerStream: Equatable, Sendable {
  let index: Int?
  let type: String?
  let isExternal: Bool

  /// 流序号从 0 开始。负值可表示无默认轨，不能作为实际轨道上报。
  static func normalizedIndex(_ index: Int?) -> Int? {
    guard let index, index >= 0 else { return nil }
    return index
  }
}

/// 条目的一个版本（片源）。
nonisolated struct ServerMediaSource: Equatable, Sendable, Identifiable {
  var discHint = BluRayHint()
  /// 主视频流的参数，只供起播前显示。服务器没给的项为 nil。
  struct Video: Equatable, Sendable {
    var codec: String?
    var width: Int?
    var height: Int?
    var bitDepth: Int?
    var frameRate: Double?
    var bitrate: Int?
    var isInterlaced: Bool?
  }

  let id: String
  /// 该版本所属条目，用于读取其分段。与媒体源 ID 各自独立。
  let itemID: String?
  /// 版本名（如「4K HDR」「1080p」），播放设置里的版本选择用它。
  let name: String?
  let container: String?
  /// 版本标签不含菜单补出的格式说明，视频参数来自该版本的主视频流。
  let versionLabel: String?
  let videoWidth: Int?
  let dynamicRange: PlaybackVersionPolicy.DynamicRange?
  /// 片源没有视频流（未分析的文件）时为 nil。
  let video: Video?
  /// 不能直连原文件的原因；nil 表示可以直连。
  let unsupportedReason: PlaybackUnsupported?
  /// 服务器是否从远端取源、是否声明可以直放。只用于取流失败时区分提示。
  let isRemote: Bool
  let supportsDirectPlay: Bool?
  /// 这个版本的片长（秒）；服务器没给时为 nil。同一条目的各版本可能长短不一（如加长版）。
  let runtimeSeconds: Double?
  /// 文件大小（字节）；服务器没给时为 nil。只供播放界面的「媒体信息」显示。
  let fileSize: Int64?
  /// 用版本名和文件名识别明确标注的附加内容。菜单只展示版本标签。
  let versionHint: PlaybackVersionPolicy.Hint
  /// 这个版本的章节，服务器没有时为空。播放界面怎么用见 `PlaybackChapters`。
  var chapters: [ServerChapter]
  /// 服务器检测出的片头、片尾标记；没检测或服务器不提供时为空。
  let markers: [PlaybackMarker]
  /// 这个版本的音轨和字幕轨。内嵌字幕轨全部保留；外挂字幕只留引擎能播的。
  let streams: [ServerStream]
  let droppedMediaStreams: Bool
  var tracks: [ServerTrack]
  /// 服务器按当前用户算出的默认音轨（Emby 的 `DefaultAudioStreamIndex`）。和轨道上的文件默认标记是两回事；
  /// 服务器给负值（-1 表示没有默认轨）时当作 nil。
  let defaultAudioStreamIndex: Int?
  /// 服务器按当前用户算出的默认字幕轨（Emby 的 `DefaultSubtitleStreamIndex`）。和文件默认标记是两回事；
  /// 首选语言没有匹配的字幕时先用它、再用文件默认轨。三种状态：
  /// nil = 服务器没给（如以后的 MP），-1 = 服务器表示关闭字幕，>= 0 = 流序号。
  let defaultSubtitleStreamIndex: Int?

  init(
    id: String, itemID: String? = nil, name: String? = nil, container: String? = nil, unsupportedReason: PlaybackUnsupported? = nil,
    isRemote: Bool = false, supportsDirectPlay: Bool? = nil,
    runtimeSeconds: Double? = nil, fileSize: Int64? = nil, chapters: [ServerChapter] = [], markers: [PlaybackMarker] = [],
    streams: [ServerStream] = [], droppedMediaStreams: Bool = false, tracks: [ServerTrack] = [],
    defaultAudioStreamIndex: Int? = nil,
    defaultSubtitleStreamIndex: Int? = nil, versionHint: PlaybackVersionPolicy.Hint? = nil,
    versionLabel: String? = nil, videoWidth: Int? = nil, dynamicRange: PlaybackVersionPolicy.DynamicRange? = nil,
    video: Video? = nil
  ) {
    self.id = id
    self.name = name
    self.container = container
    self.itemID = itemID
    self.versionLabel = versionLabel
    self.videoWidth = videoWidth
    self.dynamicRange = dynamicRange
    self.video = video
    self.unsupportedReason = unsupportedReason
    self.isRemote = isRemote
    self.supportsDirectPlay = supportsDirectPlay
    self.runtimeSeconds = runtimeSeconds
    self.fileSize = fileSize
    self.versionHint = versionHint ?? .init(name: name, container: container)
    self.chapters = chapters
    self.markers = markers
    self.streams = streams
    self.droppedMediaStreams = droppedMediaStreams
    self.tracks = tracks
    self.defaultAudioStreamIndex = defaultAudioStreamIndex
    self.defaultSubtitleStreamIndex = defaultSubtitleStreamIndex
  }

  var isDirectlyPlayable: Bool { unsupportedReason == nil }

  /// 镜像与光盘文件夹都要保护片长，只有镜像需要引擎按原盘探测文件内容。
  var isOpticalDisc: Bool { Self.isOpticalDiscContainer(container) }

  static func discImageFormat(_ format: String?) -> String? {
    guard let value = format?.lowercased(), ["iso", "img", "udf"].contains(value) else { return nil }
    return value
  }

  static func discImageFormat(inPath path: String?) -> String? {
    guard let file = path?.prefix(while: { $0 != "?" && $0 != "#" }) else { return nil }
    return discImageFormat((String(file) as NSString).pathExtension)
  }

  static func isOpticalDiscContainer(_ container: String?) -> Bool {
    discImageFormat(container) != nil || ["bluray", "dvd"].contains(container?.lowercased() ?? "")
  }

  /// 服务器检测出的片尾起点（秒），由 `markers` 里的片尾标记派生；多个时取最早的（与检测出多个标记时的旧行为一致）。
  /// 看完判定见 `PlaybackResumePolicy`。
  var creditsStartSeconds: Double? {
    markers.filter { $0.kind == .credits }.map(\.startSeconds).min()
  }
}

/// 片源里的一个章节。
nonisolated struct ServerChapter: Equatable, Sendable {
  let name: String?
  /// 起点（秒）
  let startSeconds: Double
  /// 章节截图；服务器没生成时为 nil，播放界面显示占位图标。图片地址不带密钥。
  let imageURL: URL?

  /// 引擎按光盘标题内的章节编号校正跳转时间轴，普通文件直接按秒跳转。
  let discChapterID: Int?

  /// 自动补出的段首或时间点只按时间跳转。没有标题的真实章节仍属于原片源。
  let isGenerated: Bool

  /// 排序去重、补段首、焦点身份和引擎定位共用微秒精度。
  var navigationStart: Duration? {
    guard startSeconds >= 0, startSeconds < PlaybackChapters.maximumStartSeconds else { return nil }
    return .microseconds(Int64(startSeconds * 1_000_000))
  }

  func isNavigable(duration: Double?) -> Bool {
    navigationStart != nil && startSeconds < (PlaybackDuration.valid(duration) ?? .infinity)
      && !MediaSegment.isStrmAssistantMarker(self)
  }

  init(name: String?, startSeconds: Double, imageURL: URL? = nil, discChapterID: Int? = nil, isGenerated: Bool = false) {
    self.isGenerated = isGenerated
    self.discChapterID = discChapterID
    self.name = trimmedNonEmpty([name])
    self.startSeconds = startSeconds
    self.imageURL = imageURL
  }
}

/// 「最近添加」和各个库的卡片按下做什么（见 `LibraryCardResolver`）。
nonisolated enum LibraryItemLink: Equatable, Sendable {
  /// 刮到了 TMDB 编号：打开这部片的详情页。`mediaType` 是「电影」或「电视剧」。
  case detail(tmdbID: Int, mediaType: String)
  /// 没有 TMDB 编号，MoviePilot 没有它的详情：直接在应用内播放，播放界面用媒体服务器的信息。
  case libraryOnly

  /// 不是电影或整部剧时为 nil。
  init?(item: ServerMediaItem) {
    let mediaType: String
    switch item.kind {
    case .movie: mediaType = "电影"
    case .series: mediaType = "电视剧"
    case .episode, .video, .other: return nil
    }
    if let id = MediaIdentifier.validNumericIdentifier(item.externalID(for: "tmdb").flatMap { Int($0) }) {
      self = .detail(tmdbID: id, mediaType: mediaType)
    } else {
      self = .libraryOnly
    }
  }

  var tmdbID: Int? {
    guard case .detail(let id, _) = self else { return nil }
    return id
  }
}

/// 详情页条目在服务器上应有的样子：条目类型，以及详情里已知的外部编号（TMDB、IMDb、TVDB、豆瓣、Bangumi）。
/// 详情页只拿到 MoviePilot 入库表里的条目 ID，它可能来自别的服务器，不同服务器的数字 ID 还会撞号。
nonisolated struct LibraryItemExpectation: Hashable, Sendable {
  /// 条目类型（电影 / 剧集）；MoviePilot 媒体类型无法对应时为 nil，不比类型。
  let kind: ServerMediaItem.Kind?
  /// 来源（小写，`themoviedb` 记作 `tmdb`）→ 编号；0、负数等无效编号不收（见 `ExternalMediaID.valid`）。
  let externalIDs: [String: String]
  /// 详情页的主身份来源（规范写法，如 `tmdb`），`externalIDs` 里有它的有效编号时才有。
  let primarySource: String?

  init(mediaType: String?, externalIDs: [String: String], primarySource: String? = nil) {
    switch mediaType {
    case "电影": kind = .movie
    case "电视剧": kind = .series
    default: kind = nil
    }
    var normalized: [String: String] = [:]
    for (source, value) in externalIDs {
      let source = ExternalMediaID.normalizedSource(source)
      guard let value = ExternalMediaID.valid(value, source: source) else { continue }
      normalized[source] = value
    }
    self.externalIDs = normalized
    let primary = primarySource.map(ExternalMediaID.normalizedSource)
    self.primarySource = primary.flatMap { normalized[$0] == nil ? nil : $0 }
  }

  /// 详情页：详情里的各个外部编号，加上入库查询所用的主身份（两者不一致时以有效的主身份为准）。
  init(media: MediaInfo) {
    var ids: [String: String] = [:]
    ids["tmdb"] = media.tmdb_id.map(String.init)
    ids["imdb"] = media.imdb_id
    ids["tvdb"] = media.tvdb_id.map(String.init)
    ids["douban"] = media.douban_id
    ids["bangumi"] = media.bangumi_id.map(String.init)
    var primary: String?
    if let identity = media.identity {
      let source = ExternalMediaID.normalizedSource(identity.source)
      if ExternalMediaID.valid(identity.mediaId, source: source) != nil {
        ids[source] = identity.mediaId
        primary = source
      }
    }
    self.init(mediaType: media.type, externalIDs: ids, primarySource: primary)
  }

  /// 条目是不是要播的那一个。类型不符的不是。条目带着主身份来源的编号时只看它：服务器常把次要来源刮错
  /// （比如 TVDB 匹配到了别的条目，TMDB 和 IMDb 却是对的），MoviePilot 判断入库也只比主身份。
  /// 没带主身份时，带着同来源编号却对不上的都不是；`strict`（启用了多台服务器）时还须至少有一个外部编号对得上：
  /// 别的服务器上同号的条目常常没刮削、没有编号，只看类型会播错片。详情页本来就没有外部编号时只能比类型。
  func accepts(_ item: ServerMediaItem, strict: Bool) -> Bool {
    if let kind, item.kind != kind { return false }
    if let primarySource, let expected = externalIDs[primarySource], let id = item.externalID(for: primarySource) {
      return id.caseInsensitiveCompare(expected) == .orderedSame
    }
    var matched = false
    for (source, value) in externalIDs {
      guard let id = item.externalID(for: source) else { continue }
      guard id.caseInsensitiveCompare(value) == .orderedSame else { return false }
      matched = true
    }
    return matched || !strict || externalIDs.isEmpty
  }
}

/// 剧集“从头播放”选哪一集：跳过特别篇（第 0 季）和没有文件的缺失集，取季号、集号最小的一集。
nonisolated enum PlaybackEpisodeOrder {
  static func firstEpisode(in items: [ServerMediaItem]) -> ServerMediaItem? {
    let available = items.filter { $0.kind == .episode && $0.hasFile }
    let regular = available.filter { ($0.seasonNumber ?? 1) > 0 }
    let pool = regular.isEmpty ? available : regular
    return pool.enumerated().min { lhs, rhs in
      let left = (lhs.element.seasonNumber ?? Int.max, lhs.element.episodeNumber ?? Int.max, lhs.offset)
      let right = (rhs.element.seasonNumber ?? Int.max, rhs.element.episodeNumber ?? Int.max, rhs.offset)
      return left < right
    }?.element
  }
}

/// 一部剧接着看哪一集（详情页的「继续播放」和集列表默认停的位置）。
/// 只看有文件的正片集（全是特别篇时才看特别篇），按季号、集号排：
/// 最靠后的一集看过或看了一部分的为准：看了一部分（续播点有效，见 `PlaybackResumePolicy`）就接着看它，
/// 看完了就看它后面的一集。前面集上留着的续播点不算（比如整季看完后又回头看了几分钟）。
/// 一集都没看过、或最后一集已经看完时为 nil。
nonisolated enum PlaybackEpisodeProgress {
  struct UpNext: Equatable, Sendable {
    let episode: ServerMediaItem
    /// 接着看到一半的这一集（有续播点）；false 表示上一集看完了，这一集从头看。
    let resumes: Bool
  }

  static func upNext(in items: [ServerMediaItem]) -> UpNext? {
    let slots = orderedSlots(items)
    guard let last = slots.lastIndex(where: \.isReached) else { return nil }
    if slots[last].resumable { return UpNext(episode: slots[last].item, resumes: true) }
    let next = slots.index(after: last)
    return slots.indices.contains(next) ? UpNext(episode: slots[next].item, resumes: false) : nil
  }

  /// 看完了的最靠后一集（详情页按 MoviePilot 集列表找它紧接着的下一集，核对服务器上的 `upNext` 是不是它）。
  /// 它后面还有看过一部分的集时为 nil（那时 `upNext` 接着看那一集）。
  /// 只在真正看完的文件里取：几份看完的文件范围重叠时（E01–E05 和 E02–E03）取看完范围到得最远的那一份；
  /// 没看过、只是起始集被看完的合集覆盖的文件（看完 E01–E05 后的 E02–E07）不算，免得把看完的位置推远。
  static func lastWatched(in items: [ServerMediaItem]) -> ServerMediaItem? {
    let slots = orderedSlots(items)
    guard let last = slots.lastIndex(where: \.isReached), !slots[last].resumable else { return nil }
    let reached = position(slots[last].item)
    return episodePool(items).filter { $0.watchState.completed && position($0) <= reached }.max { lhs, rhs in
      (lhs.seasonNumber ?? 0, lastEpisode(lhs) ?? 0) < (rhs.seasonNumber ?? 0, lastEpisode(rhs) ?? 0)
    }
  }

  /// 任一份看完的副本都能让选集前进，决定是否跳集前必须核实同一集的全部完成记录。
  static func lastWatchedCopies(in items: [ServerMediaItem]) -> [Int] {
    guard let last = lastWatched(in: items) else { return [] }
    let key = slotKey(last)
    return items.indices.filter { index in
      let item = items[index]
      return item.kind == .episode && item.hasFile && item.watchState.completed
        && (item.id == last.id || (key != nil && slotKey(item) == key))
    }
  }

  private static func slotKey(_ item: ServerMediaItem) -> String? {
    guard let season = item.seasonNumber, let episode = item.episodeNumber else { return nil }
    return "\(season)|\(episode)"
  }

  /// 文件在剧里的位置（季号、起始集号），缺编号的排最后。
  private static func position(_ item: ServerMediaItem) -> (Int, Int) {
    (item.seasonNumber ?? Int.max, item.episodeNumber ?? Int.max)
  }

  /// 文件最后包含到第几集（一个文件含多集时是 `episodeNumberEnd`）。
  private static func lastEpisode(_ item: ServerMediaItem) -> Int? {
    item.episodeNumberEnd ?? item.episodeNumber
  }

  /// 服务器上有文件的正片集里最新的一季，集列表没看过时默认显示它。
  static func latestSeason(in items: [ServerMediaItem]) -> Int? {
    items.filter { $0.kind == .episode && $0.hasFile }.compactMap(\.seasonNumber).filter { $0 > 0 }.max()
  }

  /// 一集（同一季同一个起始集号的几份文件合成一份）。
  private struct Slot {
    /// 代表这一集的文件：看完了用看完的那份（含的集最多的）；没看完用有续播点、看得最远的那份；都没看过用第一份。
    let item: ServerMediaItem
    /// 有一份文件真正看完了。
    let watched: Bool
    /// 没有哪份看完，但起始集包含在别的看完的文件里（看完 E01–E02 后单独的 E02）：接着看时跳过它，
    /// 但它自己没看过，不能拿它的结束集号算看到了哪里（见 `lastWatched`）。
    let covered: Bool
    let resumable: Bool

    /// 已经看到这里（看完、被覆盖，或看到一半）。
    var isReached: Bool { watched || covered || resumable }
  }

  /// 有文件的正片集；有季号集号齐全的正片时只用这些：缺编号的排不进顺序，混进来会被当成最后一集，
  /// 看过它就以为整部看完了，没看过又会被当成最后一集的下一集。没有编号齐全的正片时退回不排除缺编号的，
  /// 再没有时用全部（只有特别篇）。
  static func episodePool(_ items: [ServerMediaItem]) -> [ServerMediaItem] {
    let available = items.filter { $0.kind == .episode && $0.hasFile }
    let numbered = available.filter { ($0.seasonNumber ?? 0) > 0 && $0.episodeNumber != nil }
    if !numbered.isEmpty { return numbered }
    let regular = available.filter { ($0.seasonNumber ?? 1) > 0 }
    return regular.isEmpty ? available : regular
  }

  /// 媒体库可同时返回已看标记和旧的续播点，必须保留副本比较后的结论。
  struct Reached: Equatable, Sendable {
    let file: ServerMediaItem
    let resumes: Bool

    /// 多份已看文件拼出的进度不一定等于任何一份文件本身的覆盖范围。跨季补读会改变下标，只传单集 ID。
    struct Completion: Equatable, Sendable {
      let throughID: Int
      let laterIDs: Set<Int>
    }
    var completion: Completion?
  }

  /// 原生顺序和剧集组顺序只决定哪些文件对应同一集。两者用相同规则判断副本是否正在重看。
  static func reachedCopy(in copies: [ServerMediaItem], coveringDates: [Date?]) -> Reached? {
    let isCovered = !coveringDates.isEmpty
    let resumable = copies.filter { $0.watchState.resumes }
    // 重新在看：看到一半的那份比每一份看完的都播得晚（时间都读得到）。
    let rewatched = resumable.filter { copy in
      guard let resumedAt = copy.watchState.lastPlayedAt,
        isCovered || copies.contains(where: \.watchState.completed)
      else { return false }
      return coveringDates.allSatisfy { $0.map { resumedAt > $0 } ?? false }
        && copies.filter(\.watchState.completed).allSatisfy { $0.watchState.lastPlayedAt.map { resumedAt > $0 } ?? false }
    }
    if let latest = rewatched.max(by: {
      ($0.watchState.lastPlayedAt ?? .distantPast) < ($1.watchState.lastPlayedAt ?? .distantPast)
    }) {
      return Reached(file: latest, resumes: true)
    }
    if let watched = copies.filter(\.watchState.completed).max(by: { (lastEpisode($0) ?? 0) < (lastEpisode($1) ?? 0) }) {
      return Reached(file: watched, resumes: false)
    }
    if isCovered { return nil }
    return resumable.max(by: { $0.watchState.watchedSeconds < $1.watchState.watchedSeconds }).map { Reached(file: $0, resumes: true) }
  }

  /// 有文件的正片集按季号集号排好。先把看完的文件包含的集都记下来，再逐集判断看完、看到一半，
  /// 不让同一集的另一份文件（单独的 E02 带着旧续播点、单独的 E01 排在合集前面）盖掉合集已看完的范围。
  /// 例外是重新在看：看到一半的那份比看完的（同一集的另一份、包含这一集的合集）都播得晚，这一集算看到一半，接着播它；
  /// 读不到最后播放时间时以看完为准（另一份常带着更早的续播点）。
  private static func orderedSlots(_ items: [ServerMediaItem]) -> [Slot] {
    let pool = episodePool(items)
    // 按季记看完的集号区间（和最后播放时间），不逐集展开：服务器给的结束集号异常大时也不会卡住。
    var covered: [Int: [(range: ClosedRange<Int>, playedAt: Date?)]] = [:]
    for item in pool where item.watchState.completed {
      guard let season = item.seasonNumber, let first = item.episodeNumber, let last = lastEpisode(item), last >= first
      else { continue }
      covered[season, default: []].append((first...last, item.watchState.lastPlayedAt))
    }
    var keys: [String: Int] = [:]
    var groups: [[ServerMediaItem]] = []
    for item in pool {
      guard let key = slotKey(item) else {
        groups.append([item])
        continue
      }
      if let index = keys[key] {
        groups[index].append(item)
      } else {
        keys[key] = groups.count
        groups.append([item])
      }
    }
    let slots = groups.map { copies -> Slot in
      let first = copies[0]
      // 看完的文件里包含这一集的（同一集看完的那份也在内）。
      let coveringWatched = first.seasonNumber.flatMap { season in
        first.episodeNumber.map { episode in covered[season]?.filter { $0.range.contains(episode) } ?? [] }
      } ?? []
      guard let reached = reachedCopy(in: copies, coveringDates: coveringWatched.map(\.playedAt)) else {
        return Slot(item: first, watched: false, covered: !coveringWatched.isEmpty, resumable: false)
      }
      return Slot(item: reached.file, watched: !reached.resumes, covered: false, resumable: reached.resumes)
    }
    return slots.enumerated().sorted { lhs, rhs in
      let left = (lhs.element.item.seasonNumber ?? Int.max, lhs.element.item.episodeNumber ?? Int.max, lhs.offset)
      let right = (rhs.element.item.seasonNumber ?? Int.max, rhs.element.item.episodeNumber ?? Int.max, rhs.offset)
      return left < right
    }.map(\.element)
  }
}

/// 正在播放的那个文件有多长。续播点、进度条、跳转上限、跳过片头片尾、信息面板和看完判定都用它，不各取各的。
nonisolated enum PlaybackDuration {
  static func valid(_ seconds: Double?) -> Double? {
    guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
    return seconds
  }

  /// 依次取播放器读到的时长、所选片源的时长、条目的时长，跳过 nil、0、负数和非有限值；都没有时为 nil。
  /// 起播后播放器读到的就是正在播的文件，最准：服务器的记录可能过时（文件被洗版换成更长的版本、还没重新分析）。
  /// 起播前（算续播点时）还没有实测值，用片源的；条目的时长只对应其中一个版本，选了长短不同的版本时不准，排最后。
  static func seconds(player: Double?, source: Double?, item: Double?) -> Double? {
    valid(player) ?? valid(source) ?? valid(item)
  }
}

/// 播放界面的章节，依次取：
/// 1. 光盘标题使用引擎给的章节。普通文件优先用媒体服务器给所播片源的章节；
/// 2. 播放器读到的内嵌章节。等待读取时，整片时间轴先显示已有章节和各段入口，单文件列表显示「正在读取」；
/// 3. 都没有时按片长每 10 分钟分一段，名字和 Emby 自动分段的一样（「章节 N」），没有截图。几个小时的片子只靠进度条很难定位。
/// 片长取 `PlaybackDuration`：起播后以播放器读到的为准，章节随之重算。
nonisolated enum PlaybackChapters {
  enum Resolution: Equatable {
    /// 只显示当前文件时，服务器章节不足以分章，播放器还没读完。
    case waitingForPlayer
    /// 空表示不显示章节。
    case chapters([ServerChapter])
  }

  static let generatedInterval: Double = 600
  /// 最后一段不足这么长时并进前一段，免得片尾多出一个只有几秒的章节。
  static let minimumGeneratedLength: Double = 60
  /// 片长异常（文件损坏）时分出的段数没有意义，超过就不分。500 段对应 83 小时。
  static let maximumGeneratedCount = 500
  /// 起点超过这个值（约 3 年）的章节当作坏数据，片长未知时也能挡住。
  static let maximumStartSeconds: Double = 100_000_000

  /// 只有跳过标记、坏起点的响应不能覆盖同一文件已有的章节。
  static func preferredServerList(
    _ chapters: [ServerChapter], duration: Double?, fallback: () -> [ServerChapter]
  ) -> [ServerChapter] {
    chapters.contains { $0.isNavigable(duration: duration) } ? chapters : fallback()
  }

  enum Scope: Equatable {
    case file
    case localPart
    case timeline(numberOffset: Int)
  }

  /// `embedded` 为 nil 表示播放器还没读完文件。
  static func resolve(
    server: [ServerChapter], embedded: [ServerChapter]?, durationSeconds: Double?, scope: Scope = .file
  ) -> Resolution {
    let numberOffset: Int? = if case .timeline(let offset) = scope { offset } else { nil }
    let duration = PlaybackDuration.valid(durationSeconds)
    let remote = usable(server, duration: duration)
    var chapters: [ServerChapter]
    if remote.count > 1, embedded?.first?.discChapterID == nil {
      chapters = remote
    } else if let embedded {
      let local = usable(embedded, duration: duration)
      if local.count > 1 {
        chapters = local
      } else if remote.count > 1 {
        chapters = remote
      } else if scope != .file, let only = remote.first ?? local.first {
        chapters = only.navigationStart == .zero ? generated(duration: duration) : []
        if chapters.isEmpty {
          chapters = [only]
        } else {
          // 段首可沿用标题和截图，定位仍和其余自动分段一样按时间跳转。
          chapters[0] = ServerChapter(name: only.name, startSeconds: 0, imageURL: only.imageURL, isGenerated: true)
        }
      } else {
        chapters = generated(duration: duration)
      }
    } else if case .timeline = scope {
      // 当前段还在读取，先保留真实章节，按片长分章要等引擎确认。
      chapters = remote
    } else {
      return .waitingForPlayer
    }
    // 整片列表需要每段的入口。只显示本段时，有章节才补段首。
    if scope != .file, numberOffset != nil || !chapters.isEmpty, chapters.first?.navigationStart != .zero {
      chapters.insert(ServerChapter(name: nil, startSeconds: 0, isGenerated: true), at: 0)
    }
    return .chapters(chapters.enumerated().map { index, chapter in
      let number = numberOffset.map { $0 + index + 1 }
      let localized = chapter.name.map { TranslationHelper.translateChapter(for: $0, numberOverride: number) } ?? ""
      return ServerChapter(
        name: localized.isEmpty ? TranslationHelper.chapterName(number ?? index + 1) : localized,
        startSeconds: chapter.startSeconds, imageURL: chapter.imageURL, discChapterID: chapter.discChapterID,
        isGenerated: chapter.isGenerated)
    })
  }

  /// 按起点排序，去掉片尾之后的、重复的和仅供自动跳过识别的标记。
  private static func usable(_ chapters: [ServerChapter], duration: Double?) -> [ServerChapter] {
    let valid = chapters.filter { $0.isNavigable(duration: duration) }
    var result: [ServerChapter] = []
    for chapter in valid.sorted(by: { $0.startSeconds < $1.startSeconds })
    where chapter.navigationStart != result.last?.navigationStart {
      result.append(chapter)
    }
    return result
  }

  private static func generated(duration: Double?) -> [ServerChapter] {
    guard let duration else { return [] }
    // 起点离片尾至少还有 `minimumGeneratedLength` 才成段。
    let lastStart = duration - minimumGeneratedLength
    guard lastStart >= 0 else { return [] }
    // 先按浮点数算段数：片长大到离谱时再逐段生成会卡住主线程。
    let count = (lastStart / generatedInterval).rounded(.down) + 1
    guard count > 1, count <= Double(maximumGeneratedCount) else { return [] }
    return stride(from: 0, through: lastStart, by: generatedInterval).map {
      ServerChapter(name: nil, startSeconds: $0, isGenerated: true)
    }
  }
}

/// 已保存的续播点按原有进度规则解释。片尾标记仅用于判断正在观看的条目是否看完。
nonisolated enum PlaybackResumePolicy: Sendable {
  case standard, moviePilotLocal

  static let minimumSeconds: Double = 60
  static let maximumProgress: Double = 0.9

  /// 有效的片尾标记可以把看完提前到片尾起点。没有时长就无法判断看完。
  static func completionSeconds(
    durationSeconds: Double?, creditsStartSeconds: Double? = nil, policy: Self = .standard
  ) -> Double? {
    guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else { return nil }
    // Local 已完播时 MP 会清空断点。暂停或中断留下的正数断点即使在片尾也应恢复。
    if policy == .moviePilotLocal { return durationSeconds }
    let fallback = durationSeconds * maximumProgress
    guard let credits = creditsStartSeconds, credits.isFinite, credits >= durationSeconds / 2,
      credits < durationSeconds
    else { return fallback }
    return min(credits, fallback)
  }

  static func resumePosition(positionSeconds: Double, durationSeconds: Double?, policy: Self = .standard) -> Double? {
    guard positionSeconds.isFinite, positionSeconds > 0,
      policy == .moviePilotLocal || positionSeconds >= minimumSeconds else { return nil }
    if isCompleted(positionSeconds: positionSeconds, durationSeconds: durationSeconds, policy: policy) {
      return nil
    }
    return positionSeconds
  }

  /// 看到了哪里（0…1），画已播放进度条用：只在有有效续播点（见 `resumePosition`）且知道时长时给出，
  /// 和起播时接着播的条件一致——画了进度条的，按下就从这里接着播。
  static func progressFraction(positionSeconds: Double, durationSeconds: Double?, policy: Self = .standard) -> Double? {
    guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0,
      let position = resumePosition(positionSeconds: positionSeconds, durationSeconds: durationSeconds, policy: policy)
    else { return nil }
    return min(1, max(0, position / durationSeconds))
  }

  /// 播放结束位置到了看完的位置（见 `completionSeconds`）视为看完；没有时长就不算看完。
  static func isCompleted(
    positionSeconds: Double, durationSeconds: Double?, creditsStartSeconds: Double? = nil, policy: Self = .standard
  ) -> Bool {
    guard
      let completion = completionSeconds(durationSeconds: durationSeconds, creditsStartSeconds: creditsStartSeconds, policy: policy)
    else { return false }
    return positionSeconds >= completion
  }
}
